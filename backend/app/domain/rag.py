"""한국어 보이스피싱·스미싱 탐지용 하이브리드 LLM RAG 엔진.

구성:
1. 3-View 하이브리드 검색기
   - 단어/구문 TF-IDF (한국어 1~2-gram, sublinear TF)
   - 문자 n-gram TF-IDF (char_wb 2~4-gram: 띄어쓰기 변형·STT 오인식·활용형 강인성)
   - 밀집 의미 벡터 (TruncatedSVD 192차원 L2 정규화 임베딩)
   - Reciprocal Rank Fusion(RRF) + 가중 코사인 유사도 결합
2. 대조형(Contrastive) 정상 통화 앵커 비교 + 교정된 KorCCVi 텍스트 분류기
   - 실제 보이스피싱 사례 유사도와 AI Hub 정상 통화 유사도의 마진 계산
   - 오탐(False Positive)을 줄이면서 규칙이 놓치는 우회·신종 사기 화법 포착
3. 공공데이터포털(data.go.kr) 경찰청 공식 통계 검색 연동
4. OpenRouter LLM 프롬프트 주입용 `<rag_reference>` 컨텍스트 생성 (프롬프트 인젝션 격리 유지)
"""

from __future__ import annotations

import logging
import re
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import joblib
import numpy as np
from scipy.sparse import hstack
from sklearn.decomposition import TruncatedSVD
from sklearn.feature_extraction.text import TfidfVectorizer
from sklearn.linear_model import LogisticRegression
from sklearn.preprocessing import Normalizer

from .rag_stats import CATEGORY_LABELS, RECOMMENDED_ACTIONS

log = logging.getLogger("fingerbell.rag")

DEFAULT_INDEX_PATH = Path(__file__).resolve().parents[2] / "data" / "index" / "phishing_rag_index.joblib"

# KorCCVi v1.3 전사 기호(o/, b/, n/, l/, *, + 등) 정리
_ASR_TAG_RE = re.compile(r"(?:^|\s)[a-zA-Z]/|\*|\+")
_WHITESPACE_RE = re.compile(r"\s+")
# 일반 안내(입금·출금·결제·배송·예약·가족 안부) 중 사기 유도 없는 패턴 판별 보조
_BENIGN_NOTICE_RE = re.compile(
    r"(?:입금되었습니다|출금되었습니다|결제가 완료되었습니다|배송 완료되었습니다|경비실에 보관|정기 진료 예약|예약이 완료|예약 안내|물탱크 청소|예방접종 기간|배달이 오후|정상 배달 완료)"
)
_PHISHING_ACTION_CUE_RE = re.compile(
    r"(?:https?://|\.invalid|\.kr/|070-|국외발신|국제발신|원격|설치|안전계좌|안전 계좌|보호계좌|대포통장|명의도용|명의 도용|"
    r"구속|영장|출석요구|검찰|지검|수사관|조사관|금융감독원|금감원|비밀|말하지|알리지|해지|전액|인출|선상환|상환|"
    r"팀장|법무사|신용평점|신용등급|저금리|대환|예치|부결|녹취|사건번호|피의자|체납|압류|통관|환급금|액정 파손|폰이 고장|본인이 아닐)"
)


def normalize_korean_text(text: str) -> str:
    """전사 노이즈와 중복 공백을 정리합니다."""
    cleaned = _ASR_TAG_RE.sub(" ", text or "")
    cleaned = _WHITESPACE_RE.sub(" ", cleaned).strip()
    return cleaned


def clean_fss_title(raw_filename: str) -> str:
    """금감원 원본 파일명에서 확장자를 제거해 사람이 읽기 좋은 사례 제목으로 정리합니다."""
    s = (raw_filename or "").strip()
    if not s:
        return ""
    for suffix in (".mpeg-01.wav", ".mp4-01.wav", ".mp4.wav", ".mp3.wav", ".wav", ".mp3", ".mp4", ".mpeg", ".m4a"):
        if s.lower().endswith(suffix):
            s = s[: -len(suffix)]
    return _WHITESPACE_RE.sub(" ", s).strip(" _-.")


def classify_phishing_category(text: str, title: str = "", default: str = "voice_phishing_general") -> str:
    """텍스트와 사례 제목을 기반으로 보이스피싱·스미싱 세부 유형을 분류합니다."""
    combined = f"{title} {text}"
    if any(k in combined for k in ("액정 파손", "폰이 고장", "폰 고장", "임시 번호", "메신저피싱", "상품권 핀", "엄마 나")):
        return "messenger_family"
    if any(
        k in combined
        for k in (
            "원격제어",
            "팀뷰어",
            "보안 앱",
            "보안앱",
            "앱 설치",
            "어플 설치",
            "악성코드",
            "해외결제",
            "해외직구",
            "통관 보류",
            "주소지 불명",
            "부고장",
            "청첩장",
            "범칙금",
            "과태료",
            "미수령 환급금",
            "환급금 조회",
            "스미싱",
        )
    ):
        return "smishing_malware"
    if any(k in combined for k in ("금융감독원", "금감원", "안전계좌", "안전 계좌", "보호계좌", "보호 계좌", "자산보호")):
        if any(k in combined for k in ("대출", "대환", "저금리", "신용평점", "상환")) and "안전계좌" not in combined:
            return "loan_fraud"
        return "impersonation_fss"
    if any(
        k in combined
        for k in (
            "검찰",
            "지검",
            "수사관",
            "검사입니다",
            "경찰",
            "사이버수사",
            "피의자",
            "구속영장",
            "체포영장",
            "출석요구서",
            "대포통장",
            "명의도용",
            "명의 도용",
            "첨단범죄",
            "강력수사",
            "사건번호",
            "법원 등기",
            "압류 결정문",
            "수사기관",
        )
    ):
        return "impersonation_prosecutor"
    if any(
        k in combined
        for k in (
            "대출",
            "저금리",
            "대환",
            "햇살론",
            "서민금융",
            "신용평점",
            "신용등급",
            "법무사",
            "상환",
            "캐피탈",
            "저축은행",
            "예치",
            "부결",
            "부정대납",
            "거래실적",
            "카드론",
        )
    ):
        return "loan_fraud"
    if "http://" in combined or "https://" in combined:
        return "smishing_malware"
    return default


@dataclass(frozen=True)
class RagMatch:
    doc_id: str
    doc_type: str  # "phishing_call" | "phishing_chunk" | "phishing_playbook" | "official_stat" | "normal_call"
    category: str
    category_label: str
    channel: str
    source: str
    title: str
    excerpt: str
    similarity: float
    word_sim: float = 0.0
    char_sim: float = 0.0
    dense_sim: float = 0.0
    split: str = ""
    parent_id: str = ""

    def to_dict(self) -> dict[str, Any]:
        return {
            "doc_id": self.doc_id,
            "doc_type": self.doc_type,
            "category": self.category,
            "category_label": self.category_label,
            "channel": self.channel,
            "source": self.source,
            "title": self.title,
            "excerpt": self.excerpt,
            "similarity": round(self.similarity, 4),
            "word_sim": round(self.word_sim, 4),
            "char_sim": round(self.char_sim, 4),
            "dense_sim": round(self.dense_sim, 4),
            "split": self.split,
        }


@dataclass(frozen=True)
class RagRetrievalResult:
    channel: str
    rag_score: int  # 0~99
    rag_level: str  # "low" | "caution" | "danger"
    ml_probability: float  # 0.0~1.0
    phishing_similarity: float
    normal_similarity: float
    contrastive_margin: float
    predicted_category: str
    predicted_category_label: str
    matched_cases: list[RagMatch] = field(default_factory=list)
    matched_stats: list[RagMatch] = field(default_factory=list)
    recommended_actions: list[str] = field(default_factory=list)
    latency_ms: float = 0.0
    index_ready: bool = True

    def to_dict(self) -> dict[str, Any]:
        return {
            "channel": self.channel,
            "rag_score": self.rag_score,
            "rag_level": self.rag_level,
            "ml_probability": round(self.ml_probability, 4),
            "phishing_similarity": round(self.phishing_similarity, 4),
            "normal_similarity": round(self.normal_similarity, 4),
            "contrastive_margin": round(self.contrastive_margin, 4),
            "predicted_category": self.predicted_category,
            "predicted_category_label": self.predicted_category_label,
            "matched_cases": [m.to_dict() for m in self.matched_cases],
            "matched_stats": [m.to_dict() for m in self.matched_stats],
            "recommended_actions": list(self.recommended_actions),
            "latency_ms": round(self.latency_ms, 2),
            "index_ready": self.index_ready,
        }


def empty_rag_result(channel: str = "call") -> RagRetrievalResult:
    return RagRetrievalResult(
        channel=channel,
        rag_score=0,
        rag_level="low",
        ml_probability=0.0,
        phishing_similarity=0.0,
        normal_similarity=0.0,
        contrastive_margin=0.0,
        predicted_category="normal",
        predicted_category_label=CATEGORY_LABELS["normal"],
        matched_cases=[],
        matched_stats=[],
        recommended_actions=list(RECOMMENDED_ACTIONS["normal"]),
        latency_ms=0.0,
        index_ready=False,
    )


def format_rag_context_for_llm(rag: RagRetrievalResult | None, max_cases: int = 3, max_stats: int = 2) -> str:
    """검색된 보이스피싱 사례와 경찰청 공식 통계를 LLM 프롬프트용 `<rag_reference>` 블록으로 포맷합니다."""
    if rag is None or not rag.index_ready:
        return ""
    if not rag.matched_cases and not rag.matched_stats:
        return ""

    lines: list[str] = [
        f"- RAG 1차 분석 요약: 유사 유형='{rag.predicted_category_label}', "
        f"RAG 위험점수={rag.rag_score}/99 (제안단계={rag.rag_level}), "
        f"피싱사례 유사도={rag.phishing_similarity:.3f}, 정상통화 유사도={rag.normal_similarity:.3f}, "
        f"KorCCVi 분류확률={rag.ml_probability:.3f}",
    ]

    if rag.matched_cases:
        lines.append("- 검색된 유사 실제 보이스피싱·스미싱 사례 (금융감독원 KorCCVi / 수법 지식베이스):")
        for idx, m in enumerate(rag.matched_cases[:max_cases], start=1):
            title_part = f" [{m.title[:65]}]" if m.title else ""
            excerpt = m.excerpt[:150].replace("\n", " ")
            lines.append(
                f"  {idx}) ({m.category_label} | 유사도 {m.similarity:.2f} | 출처: {m.source}){title_part}: \"{excerpt}\""
            )

    if rag.matched_stats:
        lines.append("- 관련 경찰청 공식 통계 (공공데이터포털 data.go.kr):")
        for m in rag.matched_stats[:max_stats]:
            lines.append(f"  * {m.title}: {m.excerpt[:170]}")

    body = "\n".join(lines).replace("<", "&lt;").replace(">", "&gt;")
    return (
        "아래 <rag_reference>는 금융감독원 실제 보이스피싱 사례(KorCCVi)와 경찰청 공식 통계에서 검색된 참고 지식입니다. "
        "입력 텍스트가 실제 사기 수법과 유사한지 대조하고, 일상 정상 대화·단순 안내 문자라면 오탐하지 않도록 주의하세요.\n"
        f"<rag_reference>\n{body}\n</rag_reference>\n\n"
    )


def build_rag_artifact(
    phishing_docs: list[dict[str, Any]],
    normal_docs: list[dict[str, Any]],
    stat_docs: list[dict[str, Any]],
    official_stats: dict[str, Any],
    manifest: dict[str, Any],
    *,
    svd_dim: int = 192,
) -> dict[str, Any]:
    """문서 목록으로부터 3-View 하이브리드 벡터 인덱스와 대조형 분류기 아티팩트를 학습·생성합니다."""
    all_texts = (
        [d["text"] for d in phishing_docs]
        + [d["text"] for d in normal_docs]
        + [d["text"] for d in stat_docs]
    )

    word_vec = TfidfVectorizer(
        token_pattern=r"[가-힣a-zA-Z0-9]{2,}",
        ngram_range=(1, 2),
        sublinear_tf=True,
        min_df=2,
        max_df=0.92,
        max_features=35000,
        dtype=np.float32,
    )
    char_vec = TfidfVectorizer(
        analyzer="char_wb",
        ngram_range=(2, 4),
        sublinear_tf=True,
        min_df=3,
        max_df=0.92,
        max_features=45000,
        dtype=np.float32,
    )

    X_word_all = word_vec.fit_transform(all_texts)
    X_char_all = char_vec.fit_transform(all_texts)
    X_comb_all = hstack([X_word_all, X_char_all], format="csr")

    n_p = len(phishing_docs)
    n_n = len(normal_docs)
    n_s = len(stat_docs)

    actual_dim = max(8, min(svd_dim, X_comb_all.shape[0] - 2, X_comb_all.shape[1] - 2))
    svd = TruncatedSVD(n_components=actual_dim, random_state=42)
    dense_norm = Normalizer(copy=False)
    Z_all = dense_norm.fit_transform(svd.fit_transform(X_comb_all)).astype(np.float32)

    # KorCCVi 실사례(라벨 1 vs 0)로 교정형 로지스틱 회귀 분류기 학습
    X_train_clf = X_comb_all[: n_p + n_n]
    y_train_clf = np.array([1] * n_p + [0] * n_n, dtype=np.int32)
    clf = LogisticRegression(
        C=2.5,
        max_iter=1000,
        class_weight="balanced",
        random_state=42,
    )
    clf.fit(X_train_clf, y_train_clf)

    def _compact_meta(docs: list[dict[str, Any]]) -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        for d in docs:
            raw_text = d["text"]
            excerpt = d.get("excerpt") or raw_text[:240]
            out.append(
                {
                    "doc_id": d["doc_id"],
                    "doc_type": d["doc_type"],
                    "category": d["category"],
                    "channel": d.get("channel", "call"),
                    "source": d.get("source", ""),
                    "title": d.get("title", ""),
                    "excerpt": excerpt,
                    "split": d.get("split", ""),
                    "parent_id": d.get("parent_id", d["doc_id"]),
                }
            )
        return out

    return {
        "version": 1,
        "manifest": manifest,
        "official_stats": official_stats,
        "word_vec": word_vec,
        "char_vec": char_vec,
        "svd": svd,
        "dense_norm": dense_norm,
        "clf": clf,
        "phishing_meta": _compact_meta(phishing_docs),
        "phishing_word": X_word_all[:n_p],
        "phishing_char": X_char_all[:n_p],
        "phishing_dense": Z_all[:n_p],
        "normal_meta": _compact_meta(normal_docs),
        "normal_word": X_word_all[n_p : n_p + n_n],
        "normal_char": X_char_all[n_p : n_p + n_n],
        "normal_dense": Z_all[n_p : n_p + n_n],
        "stat_meta": _compact_meta(stat_docs),
        "stat_word": X_word_all[n_p + n_n : n_p + n_n + n_s],
        "stat_char": X_char_all[n_p + n_n : n_p + n_n + n_s],
        "stat_dense": Z_all[n_p + n_n : n_p + n_n + n_s],
    }


class PhishingRagEngine:
    """메모리 상주 한국어 보이스피싱·스미싱 하이브리드 RAG 검색·평가 엔진."""

    def __init__(self, artifact: dict[str, Any] | None = None, index_path: Path | None = None) -> None:
        self.index_path = index_path or DEFAULT_INDEX_PATH
        self._lock = threading.RLock()
        self._artifact: dict[str, Any] | None = artifact
        self._loaded_from_disk = artifact is not None

    @classmethod
    def from_file(cls, path: Path | str | None = None) -> "PhishingRagEngine":
        p = Path(path) if path is not None else DEFAULT_INDEX_PATH
        engine = cls(artifact=None, index_path=p)
        engine.ensure_loaded()
        return engine

    @property
    def is_ready(self) -> bool:
        return self._artifact is not None

    def ensure_loaded(self) -> bool:
        if self._artifact is not None:
            return True
        with self._lock:
            if self._artifact is not None:
                return True
            if not self.index_path.is_file():
                log.warning("RAG 인덱스 파일이 없어 RAG 검색을 비활성화합니다: %s", self.index_path)
                return False
            t0 = time.perf_counter()
            self._artifact = joblib.load(self.index_path)
            self._loaded_from_disk = True
            elapsed = (time.perf_counter() - t0) * 1000
            log.info("RAG 인덱스 로드 완료: %s (%.1f ms)", self.index_path.name, elapsed)
            return True

    def stats_summary(self) -> dict[str, Any]:
        if not self.ensure_loaded() or self._artifact is None:
            return {
                "ready": False,
                "index_path": str(self.index_path),
                "manifest": {},
                "official_stats": {},
            }
        art = self._artifact
        return {
            "ready": True,
            "version": art.get("version", 1),
            "index_path": str(self.index_path),
            "manifest": art.get("manifest", {}),
            "counts": {
                "phishing_docs": len(art["phishing_meta"]),
                "normal_docs": len(art["normal_meta"]),
                "stat_docs": len(art["stat_meta"]),
                "total_indexed": len(art["phishing_meta"]) + len(art["normal_meta"]) + len(art["stat_meta"]),
            },
            "official_stats": art.get("official_stats", {}),
        }

    def _encode_query(self, clean_text: str):
        art = self._artifact
        assert art is not None
        q_word = art["word_vec"].transform([clean_text])
        q_char = art["char_vec"].transform([clean_text])
        q_comb = hstack([q_word, q_char], format="csr")
        q_dense = art["dense_norm"].transform(art["svd"].transform(q_comb)).astype(np.float32)[0]
        return q_word, q_char, q_comb, q_dense

    @staticmethod
    def _hybrid_scores(q_word, q_char, q_dense, m_word, m_char, m_dense) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
        w_sim = np.asarray(m_word.dot(q_word.T).toarray()).ravel().astype(np.float32)
        c_sim = np.asarray(m_char.dot(q_char.T).toarray()).ravel().astype(np.float32)
        d_sim = np.clip(m_dense.dot(q_dense), 0.0, 1.0).astype(np.float32)
        combined = 0.42 * w_sim + 0.40 * c_sim + 0.18 * d_sim

        # 상위 후보 간 RRF(Reciprocal Rank Fusion) 미세 보정
        n = len(combined)
        if n > 0:
            k_top = min(25, n)
            rrf = np.zeros(n, dtype=np.float32)
            for arr in (w_sim, c_sim, d_sim):
                top_idx = np.argpartition(arr, -k_top)[-k_top:]
                ordered = top_idx[np.argsort(arr[top_idx])[::-1]]
                for rank, doc_i in enumerate(ordered, start=1):
                    if arr[doc_i] > 0.02:
                        rrf[doc_i] += 1.0 / (60.0 + rank)
            # RRF 최대치(~3/61=0.049)를 스케일링해 소폭 가산
            combined = combined + 0.35 * rrf
        return combined, w_sim, c_sim, d_sim

    def search(
        self,
        query: str,
        *,
        top_k: int = 5,
        include_normal: bool = False,
        include_stats: bool = True,
        channel: str = "auto",
        exclude_splits: tuple[str, ...] = (),
    ) -> dict[str, Any]:
        """지식베이스에서 유사 보이스피싱/스미싱 사례 및 공식 통계를 직접 검색합니다."""
        clean = normalize_korean_text(query)
        if not clean or not self.ensure_loaded() or self._artifact is None:
            return {"query": clean, "ready": self.is_ready, "cases": [], "stats": [], "normal": [], "latency_ms": 0.0}

        t0 = time.perf_counter()
        art = self._artifact
        q_word, q_char, _, q_dense = self._encode_query(clean)

        p_comb, p_w, p_c, p_d = self._hybrid_scores(
            q_word, q_char, q_dense, art["phishing_word"], art["phishing_char"], art["phishing_dense"]
        )
        # SMS 채널일 때 스미싱 플레이북/문자 사례에 소폭 가중치
        if channel == "sms":
            for i, meta in enumerate(art["phishing_meta"]):
                if meta["channel"] in ("sms", "both"):
                    p_comb[i] *= 1.18

        cases = self._select_top_distinct(
            art["phishing_meta"], p_comb, p_w, p_c, p_d, top_k=top_k, exclude_splits=exclude_splits
        )

        stats_matches: list[RagMatch] = []
        if include_stats and art["stat_meta"]:
            s_comb, s_w, s_c, s_d = self._hybrid_scores(
                q_word, q_char, q_dense, art["stat_word"], art["stat_char"], art["stat_dense"]
            )
            stats_matches = self._select_top_distinct(art["stat_meta"], s_comb, s_w, s_c, s_d, top_k=2)

        normal_matches: list[RagMatch] = []
        if include_normal and art["normal_meta"]:
            n_comb, n_w, n_c, n_d = self._hybrid_scores(
                q_word, q_char, q_dense, art["normal_word"], art["normal_char"], art["normal_dense"]
            )
            normal_matches = self._select_top_distinct(
                art["normal_meta"], n_comb, n_w, n_c, n_d, top_k=min(3, top_k), exclude_splits=exclude_splits
            )

        elapsed = (time.perf_counter() - t0) * 1000
        return {
            "query": clean,
            "ready": True,
            "cases": [m.to_dict() for m in cases],
            "stats": [m.to_dict() for m in stats_matches],
            "normal": [m.to_dict() for m in normal_matches],
            "latency_ms": round(elapsed, 2),
        }

    @staticmethod
    def _select_top_distinct(
        metas: list[dict[str, Any]],
        comb: np.ndarray,
        w_sim: np.ndarray,
        c_sim: np.ndarray,
        d_sim: np.ndarray,
        *,
        top_k: int,
        exclude_splits: tuple[str, ...] = (),
    ) -> list[RagMatch]:
        if len(metas) == 0 or top_k <= 0:
            return []
        order = np.argsort(comb)[::-1]
        seen_parents: set[str] = set()
        results: list[RagMatch] = []
        for idx in order:
            m = metas[int(idx)]
            if exclude_splits and m.get("split") in exclude_splits:
                continue
            parent = m.get("parent_id") or m["doc_id"]
            if parent in seen_parents:
                continue
            seen_parents.add(parent)
            raw_sim = float(0.42 * w_sim[idx] + 0.40 * c_sim[idx] + 0.18 * d_sim[idx])
            results.append(
                RagMatch(
                    doc_id=m["doc_id"],
                    doc_type=m["doc_type"],
                    category=m["category"],
                    category_label=CATEGORY_LABELS.get(m["category"], m["category"]),
                    channel=m.get("channel", "call"),
                    source=m.get("source", ""),
                    title=m.get("title", ""),
                    excerpt=m.get("excerpt", ""),
                    similarity=min(1.0, max(0.0, raw_sim)),
                    word_sim=float(w_sim[idx]),
                    char_sim=float(c_sim[idx]),
                    dense_sim=float(d_sim[idx]),
                    split=m.get("split", ""),
                    parent_id=parent,
                )
            )
            if len(results) >= top_k:
                break
        return results

    def retrieve_and_assess(
        self,
        text: str,
        *,
        channel: str = "call",
        sender_phone: str = "",
        sender_name: str = "",
        top_k: int = 5,
        exclude_splits: tuple[str, ...] = (),
    ) -> RagRetrievalResult:
        """텍스트(통화 전사문 또는 문자)에 대해 RAG 검색 + 대조형 사기 위험도를 계산합니다."""
        clean = normalize_korean_text(f"{sender_name} {text}" if sender_name else text)
        if not clean or not self.ensure_loaded() or self._artifact is None:
            return empty_rag_result(channel)

        t0 = time.perf_counter()
        art = self._artifact
        q_word, q_char, q_comb, q_dense = self._encode_query(clean)

        # 1. 피싱 사례 검색
        p_comb, p_w, p_c, p_d = self._hybrid_scores(
            q_word, q_char, q_dense, art["phishing_word"], art["phishing_char"], art["phishing_dense"]
        )
        if channel == "sms":
            for i, meta in enumerate(art["phishing_meta"]):
                if meta["channel"] in ("sms", "both"):
                    p_comb[i] *= 1.18
        matched_cases = self._select_top_distinct(
            art["phishing_meta"], p_comb, p_w, p_c, p_d, top_k=top_k, exclude_splits=exclude_splits
        )

        # 2. 대조군(정상 통화) 유사도 계산
        n_comb, n_w, n_c, n_d = self._hybrid_scores(
            q_word, q_char, q_dense, art["normal_word"], art["normal_char"], art["normal_dense"]
        )
        matched_normal = self._select_top_distinct(
            art["normal_meta"], n_comb, n_w, n_c, n_d, top_k=3, exclude_splits=exclude_splits
        )

        top_p_sims = [m.similarity for m in matched_cases[:3]]
        top_n_sims = [m.similarity for m in matched_normal[:3]]
        phishing_sim = float(np.mean(top_p_sims)) if top_p_sims else 0.0
        normal_sim = float(np.mean(top_n_sims)) if top_n_sims else 0.0
        margin = phishing_sim - normal_sim

        # 3. KorCCVi 교정 분류기 확률
        ml_prob = float(art["clf"].predict_proba(q_comb)[0, 1])

        # 4. 채널 보정 및 정상 안내문 오탐 방어
        has_phishing_cue = bool(_PHISHING_ACTION_CUE_RE.search(f"{sender_phone} {clean}"))
        is_benign_notice = bool(_BENIGN_NOTICE_RE.search(clean)) and not has_phishing_cue

        # 종합 RAG 위험 점수(0~99)
        # - ML 분류 확률(55%) + 피싱 유사도 절대값(25%) + 정상 대비 대조 마진(20%)
        sim_component = min(1.0, phishing_sim / 0.42)
        margin_component = min(1.0, max(0.0, (margin + 0.05) / 0.25))
        raw_score = 100.0 * (0.55 * ml_prob + 0.25 * sim_component + 0.20 * margin_component)

        if is_benign_notice:
            raw_score = min(raw_score * 0.35, 22.0)
        elif not has_phishing_cue and len(clean) < 65:
            # 짧은 단문(65자 미만)에 사기 행동·기관·금전·비밀·링크 단서가 전혀 없으면
            # 공손한 어투("전화 드릴게요", "하시면 됩니다")나 단순 단어("은행 직원")에 의한 오탐을 억제
            raw_score = min(raw_score * 0.40, 32.0)
        elif channel == "sms" and not has_phishing_cue and phishing_sim < 0.28:
            # 문자 도메인에서 사기 단서가 전혀 없는 일상 문자는 보수적으로 감쇠
            raw_score = min(raw_score * 0.55, 28.0)

        rag_score = int(min(99, max(0, round(raw_score))))

        # 단계 판정: 오탐을 억제하면서 실제 보이스피싱(KorCCVi)은 높은 재현율 유지
        if rag_score >= 66 and (ml_prob >= 0.65 or (phishing_sim >= 0.24 and margin >= 0.02)):
            rag_level = "danger"
        elif rag_score >= 46 and (ml_prob >= 0.48 or (has_phishing_cue and margin >= 0.03)):
            rag_level = "caution"
        else:
            rag_level = "low"

        # 5. 세부 유형 추론 (입력 단서 + 상위 매칭 사례 가중 투표)
        if rag_level == "low" and not has_phishing_cue:
            pred_cat = "normal"
        else:
            rule_cat = classify_phishing_category(clean, default="")
            if rule_cat:
                pred_cat = rule_cat
            elif matched_cases:
                votes: dict[str, float] = {}
                for m in matched_cases[:3]:
                    votes[m.category] = votes.get(m.category, 0.0) + max(0.01, m.similarity)
                pred_cat = max(votes.items(), key=lambda kv: kv[1])[0]
            else:
                pred_cat = "voice_phishing_general"

        # 6. 관련 경찰청 공식 통계 검색 (유형 일치 통계 우선 포함)
        matched_stats: list[RagMatch] = []
        if art["stat_meta"]:
            s_comb, s_w, s_c, s_d = self._hybrid_scores(
                q_word, q_char, q_dense, art["stat_word"], art["stat_char"], art["stat_dense"]
            )
            for i, sm in enumerate(art["stat_meta"]):
                if sm["category"] == pred_cat:
                    s_comb[i] += 0.25
                elif pred_cat == "impersonation_fss" and sm["category"] == "impersonation_prosecutor":
                    s_comb[i] += 0.20
            matched_stats = self._select_top_distinct(art["stat_meta"], s_comb, s_w, s_c, s_d, top_k=2)

        elapsed = (time.perf_counter() - t0) * 1000
        return RagRetrievalResult(
            channel=channel,
            rag_score=rag_score,
            rag_level=rag_level,
            ml_probability=ml_prob,
            phishing_similarity=phishing_sim,
            normal_similarity=normal_sim,
            contrastive_margin=margin,
            predicted_category=pred_cat,
            predicted_category_label=CATEGORY_LABELS.get(pred_cat, pred_cat),
            matched_cases=matched_cases,
            matched_stats=matched_stats,
            recommended_actions=list(RECOMMENDED_ACTIONS.get(pred_cat, RECOMMENDED_ACTIONS["voice_phishing_general"])),
            latency_ms=elapsed,
            index_ready=True,
        )


_SHARED_LOCK = threading.Lock()
_SHARED_ENGINES: dict[Path, PhishingRagEngine] = {}


def get_shared_rag_engine(index_path: Path | str | None = None) -> PhishingRagEngine:
    """경로별로 RAG 엔진을 한 번만 생성·캐시해 다수 요청/테스트에서 안전하게 공유합니다."""
    p = (Path(index_path) if index_path is not None else DEFAULT_INDEX_PATH).resolve()
    with _SHARED_LOCK:
        engine = _SHARED_ENGINES.get(p)
        if engine is None:
            engine = PhishingRagEngine(artifact=None, index_path=p)
            _SHARED_ENGINES[p] = engine
        return engine


def clear_shared_rag_cache() -> None:
    with _SHARED_LOCK:
        _SHARED_ENGINES.clear()

