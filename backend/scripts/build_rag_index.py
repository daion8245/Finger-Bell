"""다운로드한 10개 보이스피싱·스미싱 데이터셋으로부터 하이브리드 RAG 인덱스를 구축합니다.

사용 예:
    cd backend
    .\\.venv\\Scripts\\python.exe scripts/build_rag_index.py
    .\\.venv\\Scripts\\python.exe scripts/build_rag_index.py --exclude-test --output data/index/phishing_rag_index_notest.joblib
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import sys
import time
from collections import Counter
from pathlib import Path
from typing import Any

import joblib

BACKEND_ROOT = Path(__file__).resolve().parents[1]
if str(BACKEND_ROOT) not in sys.path:
    sys.path.insert(0, str(BACKEND_ROOT))

from app.domain.rag import (  # noqa: E402
    DEFAULT_INDEX_PATH,
    build_rag_artifact,
    classify_phishing_category,
    clean_fss_title,
    normalize_korean_text,
)
from app.domain.rag_stats import (  # noqa: E402
    CATEGORY_LABELS,
    build_smishing_playbook_docs,
    load_official_statistics,
    read_csv_auto,
)

RAW_DIR = BACKEND_ROOT / "data" / "raw"
KORCCVI_DIR = RAW_DIR / "korccvi"
DATA_GO_KR_DIR = RAW_DIR / "data_go_kr"
INDEX_DIR = BACKEND_ROOT / "data" / "index"


def _text_fingerprint(text: str) -> str:
    compact = "".join(text.split())[:120]
    return hashlib.sha1(compact.encode("utf-8")).hexdigest()


def _extract_turn_chunks(
    json_path: Path,
    *,
    parent_id: str,
    label: int,
    category: str,
    title: str,
    split: str,
    source: str,
    max_chunks_per_call: int = 8,
) -> list[dict[str, Any]]:
    """Clova Speech 화자 분리 JSON에서 실시간 통화 청크 매칭용 슬라이딩 윈도우 문서를 추출합니다."""
    if not json_path.is_file():
        return []
    try:
        payload = json.loads(json_path.read_text(encoding="utf-8"))
    except Exception:
        return []
    segments = payload.get("segments")
    if not isinstance(segments, list) or not segments:
        return []

    utterances: list[str] = []
    for seg in segments:
        t = normalize_korean_text(str(seg.get("text") or ""))
        if len(t) >= 8:
            utterances.append(t)
    if len(utterances) < 2:
        return []

    chunks: list[dict[str, Any]] = []
    win_size = 3
    stride = 2
    idx = 0
    chunk_num = 0
    while idx < len(utterances) and chunk_num < max_chunks_per_call:
        joined = " ".join(utterances[idx : idx + win_size]).strip()
        if len(joined) >= 55:
            chunk_text = joined[:360]
            chunk_cat = classify_phishing_category(chunk_text, title=title, default=category) if label == 1 else "normal"
            chunks.append(
                {
                    "doc_id": f"{parent_id}_c{chunk_num}",
                    "parent_id": parent_id,
                    "doc_type": "phishing_chunk" if label == 1 else "normal_chunk",
                    "label": label,
                    "category": chunk_cat,
                    "channel": "call",
                    "source": source,
                    "split": split,
                    "title": title,
                    "text": chunk_text,
                    "excerpt": chunk_text[:220],
                }
            )
            chunk_num += 1
        idx += stride
    return chunks


def load_all_datasets(*, exclude_test: bool = False) -> tuple[
    list[dict[str, Any]],
    list[dict[str, Any]],
    list[dict[str, Any]],
    dict[str, Any],
    dict[str, Any],
    list[dict[str, Any]],
]:
    """다운로드된 10개 데이터셋을 로드·전처리·중복제거하여 인덱싱 문서 목록을 생성합니다."""
    phishing_docs: list[dict[str, Any]] = []
    normal_docs: list[dict[str, Any]] = []
    seen_fp: set[str] = set()
    dataset_inventory: list[dict[str, Any]] = []
    demo_samples: list[dict[str, Any]] = []

    # 1. fss_source_file_mapping.csv (#5)
    fss_map: dict[str, str] = {}
    fss_map_path = KORCCVI_DIR / "fss_source_file_mapping.csv"
    if fss_map_path.is_file():
        rows = read_csv_auto(fss_map_path)
        for r in rows:
            mf = (r.get("manifest_file") or "").strip()
            src = clean_fss_title(r.get("fss_source_file") or "")
            if mf and src:
                fss_map[mf] = src
        dataset_inventory.append({"no": 5, "file": fss_map_path.name, "rows": len(rows), "role": "금감원 원본 사례명 매핑"})

    # 2. KorCCVi_v2_multimodal_calls.csv (#1) + transcripts/*.json (#6)
    mm_path = KORCCVI_DIR / "KorCCVi_v2_multimodal_calls.csv"
    t_dir = KORCCVI_DIR / "transcripts"
    mm_added_p = 0
    mm_added_n = 0
    chunk_added_p = 0
    chunk_added_n = 0
    json_used = 0
    mm_test_vishing_texts: set[str] = set()
    mm_test_normal_texts: set[str] = set()

    if mm_path.is_file():
        rows = read_csv_auto(mm_path)
        for r in rows:
            call_id = (r.get("call_id") or "").strip()
            label = 1 if (r.get("label") or "").strip() == "1" else 0
            split = (r.get("split") or "train").strip()
            text = normalize_korean_text(r.get("transcript") or "")
            if len(text) < 20:
                continue

            audio_file = (r.get("audio_file") or "").strip()
            fss_title = clean_fss_title(r.get("fss_source_file") or "") or fss_map.get(audio_file, "")

            # 평가용 test 분할 텍스트 기록 (exclude_test 시 v2.1/v1.3 교차 누수 차단용)
            if split == "test":
                if label == 1:
                    mm_test_vishing_texts.add(text[:80])
                else:
                    mm_test_normal_texts.add(text[:80])
                # 웹 콘솔 시연용 실제 사례 샘플 수집 (test 분할에서 대표 사례 선별)
                if label == 1 and len([s for s in demo_samples if s["kind"] == "call_phishing"]) < 4 and len(text) >= 120:
                    cat = classify_phishing_category(text, title=fss_title)
                    demo_samples.append(
                        {
                            "id": f"korccvi_{call_id}",
                            "kind": "call_phishing",
                            "channel": "call",
                            "label": "사기 (KorCCVi 실제 금감원 사례)",
                            "category": CATEGORY_LABELS.get(cat, cat),
                            "title": fss_title[:65] if fss_title else f"실제 보이스피싱 사례 ({call_id})",
                            "text": text[:360],
                        }
                    )
                elif label == 0 and len([s for s in demo_samples if s["kind"] == "call_normal"]) < 2 and 80 <= len(text) <= 450:
                    demo_samples.append(
                        {
                            "id": f"korccvi_{call_id}",
                            "kind": "call_normal",
                            "channel": "call",
                            "label": "정상 (KorCCVi 실제 AI Hub 통화)",
                            "category": CATEGORY_LABELS["normal"],
                            "title": f"일반 일상 통화 ({call_id})",
                            "text": text[:300],
                        }
                    )

            if exclude_test and split == "test":
                continue

            fp = _text_fingerprint(text)
            seen_fp.add(fp)

            category = classify_phishing_category(text, title=fss_title) if label == 1 else "normal"
            src_label = "KorCCVi v2 (금융감독원)" if label == 1 else "KorCCVi v2 (AI Hub 정상)"
            # 전체 통화 문서 (검색 시 너무 긴 노이즈 방지를 위해 앞 1,200자 + 제목 결합)
            indexed_text = f"{fss_title}. {text[:1200]}" if (label == 1 and fss_title) else text[:1200]
            doc = {
                "doc_id": f"mm_{call_id}",
                "parent_id": f"mm_{call_id}",
                "doc_type": "phishing_call" if label == 1 else "normal_call",
                "label": label,
                "category": category,
                "channel": "call",
                "source": src_label,
                "split": split,
                "title": fss_title or f"보이스피싱 통화 사례 ({call_id})" if label == 1 else f"정상 통화 ({call_id})",
                "text": indexed_text,
                "excerpt": text[:230],
            }
            if label == 1:
                phishing_docs.append(doc)
                mm_added_p += 1
            else:
                normal_docs.append(doc)
                mm_added_n += 1

            # JSON 세그먼트 청크 추출 (#6)
            sub_folder = "vishing" if label == 1 else "non_vishing"
            json_path = t_dir / sub_folder / f"{call_id}.json"
            if json_path.is_file():
                json_used += 1
                chunks = _extract_turn_chunks(
                    json_path,
                    parent_id=f"mm_{call_id}",
                    label=label,
                    category=category,
                    title=doc["title"],
                    split=split,
                    source=f"{src_label} 구간전사",
                    max_chunks_per_call=7 if label == 1 else 3,
                )
                if label == 1:
                    phishing_docs.extend(chunks)
                    chunk_added_p += len(chunks)
                else:
                    normal_docs.extend(chunks)
                    chunk_added_n += len(chunks)

        dataset_inventory.append(
            {
                "no": 1,
                "file": mm_path.name,
                "rows": len(rows),
                "indexed_phishing": mm_added_p,
                "indexed_normal": mm_added_n,
                "role": "핵심 멀티모달 통화 전문 (금감원 사기 + AI Hub 정상)",
            }
        )
        dataset_inventory.append(
            {
                "no": 6,
                "file": "transcripts/{vishing,non_vishing}/*.json",
                "files": json_used,
                "indexed_phishing_chunks": chunk_added_p,
                "indexed_normal_chunks": chunk_added_n,
                "role": "구간별·화자별 전사 JSON 청크 (실시간 통화 매칭)",
            }
        )

    # 3. df_data_vishing.csv (#2) — exclude_test 시에는 v2.1/df_data_vishing의 사기 사례가 test와 겹칠 수 있으므로 건너뜀
    df_v_path = KORCCVI_DIR / "df_data_vishing.csv"
    df_v_added = 0
    if df_v_path.is_file():
        rows = read_csv_auto(df_v_path)
        if not exclude_test:
            for idx, r in enumerate(rows):
                text = normalize_korean_text(r.get("transcript") or "")
                if len(text) < 25:
                    continue
                fp = _text_fingerprint(text)
                if fp in seen_fp:
                    continue
                seen_fp.add(fp)
                cat = classify_phishing_category(text)
                phishing_docs.append(
                    {
                        "doc_id": f"dfv_{idx}",
                        "parent_id": f"dfv_{idx}",
                        "doc_type": "phishing_call",
                        "label": 1,
                        "category": cat,
                        "channel": "call",
                        "source": "KorCCVi df_data_vishing (금융감독원)",
                        "split": "supplement",
                        "title": f"금감원 보이스피싱 전사 변형 사례 #{idx}",
                        "text": text[:1000],
                        "excerpt": text[:230],
                    }
                )
                df_v_added += 1
        dataset_inventory.append(
            {
                "no": 2,
                "file": df_v_path.name,
                "rows": len(rows),
                "indexed_phishing": df_v_added,
                "role": "금감원 사기 통화 ASR 변형 코퍼스",
            }
        )

    # 4. KorCCVi_v2.1.csv (#3) — 풍부한 AI Hub 정상 대화(2,232건) + 보충 사기 사례
    v21_path = KORCCVI_DIR / "KorCCVi_v2.1.csv"
    v21_added_p = 0
    v21_added_n = 0
    if v21_path.is_file():
        rows = read_csv_auto(v21_path)
        for idx, r in enumerate(rows):
            label = 1 if (r.get("label") or "").strip() == "1" else 0
            if exclude_test and label == 1:
                continue  # v2.1 사기 통화는 multimodal test 분할과 원본 음성이 겹칠 수 있어 엄격 평가 시 제외
            text = normalize_korean_text(r.get("transcript") or "")
            if len(text) < 25:
                continue
            if exclude_test and text[:80] in mm_test_normal_texts:
                continue
            fp = _text_fingerprint(text)
            if fp in seen_fp:
                continue
            seen_fp.add(fp)
            if label == 1:
                cat = classify_phishing_category(text)
                phishing_docs.append(
                    {
                        "doc_id": f"v21_p_{idx}",
                        "parent_id": f"v21_p_{idx}",
                        "doc_type": "phishing_call",
                        "label": 1,
                        "category": cat,
                        "channel": "call",
                        "source": "KorCCVi v2.1 (금융감독원)",
                        "split": "supplement",
                        "title": f"KorCCVi v2.1 보이스피싱 사례 #{idx}",
                        "text": text[:1000],
                        "excerpt": text[:230],
                    }
                )
                v21_added_p += 1
            else:
                normal_docs.append(
                    {
                        "doc_id": f"v21_n_{idx}",
                        "parent_id": f"v21_n_{idx}",
                        "doc_type": "normal_call",
                        "label": 0,
                        "category": "normal",
                        "channel": "call",
                        "source": "KorCCVi v2.1 (AI Hub 정상)",
                        "split": "supplement",
                        "title": f"일상 대화 대조군 #{idx}",
                        "text": text[:900],
                        "excerpt": text[:220],
                    }
                )
                v21_added_n += 1
        dataset_inventory.append(
            {
                "no": 3,
                "file": v21_path.name,
                "rows": len(rows),
                "indexed_phishing": v21_added_p,
                "indexed_normal": v21_added_n,
                "role": "대규모 정상 대화 대조군 및 보충 사기 통화",
            }
        )

    # 5. KorCCViD_v1.3.csv (#4)
    v13_path = KORCCVI_DIR / "KorCCViD_v1.3.csv"
    v13_added_p = 0
    v13_added_n = 0
    if v13_path.is_file():
        rows = read_csv_auto(v13_path)
        for idx, r in enumerate(rows):
            label = 1 if (r.get("Label") or r.get("label") or "").strip() == "1" else 0
            if exclude_test and label == 1:
                continue
            text = normalize_korean_text(r.get("Transcript") or r.get("transcript") or "")
            if len(text) < 25:
                continue
            fp = _text_fingerprint(text)
            if fp in seen_fp:
                continue
            seen_fp.add(fp)
            if label == 1:
                cat = classify_phishing_category(text)
                phishing_docs.append(
                    {
                        "doc_id": f"v13_p_{idx}",
                        "parent_id": f"v13_p_{idx}",
                        "doc_type": "phishing_call",
                        "label": 1,
                        "category": cat,
                        "channel": "call",
                        "source": "KorCCViD v1.3 (금융감독원)",
                        "split": "supplement",
                        "title": f"KorCCViD v1.3 보이스피싱 사례 #{idx}",
                        "text": text[:900],
                        "excerpt": text[:220],
                    }
                )
                v13_added_p += 1
            else:
                normal_docs.append(
                    {
                        "doc_id": f"v13_n_{idx}",
                        "parent_id": f"v13_n_{idx}",
                        "doc_type": "normal_call",
                        "label": 0,
                        "category": "normal",
                        "channel": "call",
                        "source": "KorCCViD v1.3 (AI Hub 정상)",
                        "split": "supplement",
                        "title": f"일상 대화 대조군 v1.3 #{idx}",
                        "text": text[:900],
                        "excerpt": text[:220],
                    }
                )
                v13_added_n += 1
        dataset_inventory.append(
            {
                "no": 4,
                "file": v13_path.name,
                "rows": len(rows),
                "indexed_phishing": v13_added_p,
                "indexed_normal": v13_added_n,
                "role": "초기 공개판 코퍼스 (노이즈 태그 정제)",
            }
        )

    # 6. 스미싱·다채널 피싱 수법 지식 카드 추가
    playbooks = build_smishing_playbook_docs()
    phishing_docs.extend(playbooks)

    # 7. 공공데이터포털 경찰청 공식 통계 4종 (#7~#10)
    official_stats, stat_docs = load_official_statistics(DATA_GO_KR_DIR)
    for idx_s, src_info in enumerate(official_stats.get("sources", []), start=7):
        dataset_inventory.append(
            {
                "no": idx_s,
                "file": src_info["file"],
                "data_go_kr_id": src_info["id"],
                "name": src_info["name"],
                "rows": src_info["rows"],
                "role": "공공데이터포털 경찰청 공식 통계",
            }
        )

    # 스미싱 시연 샘플 추가
    demo_samples.extend(
        [
            {
                "id": "demo_sms_fss",
                "kind": "sms_phishing",
                "channel": "sms",
                "label": "스미싱 (금융감독원 사칭)",
                "category": CATEGORY_LABELS["impersonation_fss"],
                "title": "금감원 대포통장·적금 해지 사칭 문자",
                "sender_phone": "02-0000-1332",
                "text": "[금융감독원] 김순자님 명의 대포통장 개설 사건이 접수되었습니다. 즉시 본인 확인 바랍니다. 미확인 시 전 계좌 지급정지 및 만기 전 해지 보호조치가 진행됩니다. 사건 확인 http://fss-verify.invalid/case/8821 담당 조사관 02-0000-1332",
            },
            {
                "id": "demo_sms_overseas",
                "kind": "sms_phishing",
                "channel": "sms",
                "label": "스미싱 (해외결제·원격앱 유도)",
                "category": CATEGORY_LABELS["smishing_malware"],
                "title": "국외발신 해외결제 승인 사칭 문자",
                "sender_phone": "070-0000-9911",
                "text": "[국외발신] 해외직구 890,000원 결제 승인완료. 본인이 아닐 경우 즉시 신고 및 보안 점검 앱 설치 바랍니다 http://card-stop.invalid/7 고객센터 070-0000-9911",
            },
            {
                "id": "demo_sms_family",
                "kind": "sms_phishing",
                "channel": "sms",
                "label": "메신저·가족사칭 스미싱",
                "category": CATEGORY_LABELS["messenger_family"],
                "title": "자녀 사칭 액정 파손·원격 앱 유도",
                "sender_phone": "010-0000-8814",
                "text": "엄마 나 폰이 고장나서 액정 파손 수리 맡겼어. 보험 청구 때문에 급하게 본인 확인 원격 앱 설치 좀 부탁해 http://repair-app.invalid/13",
            },
            {
                "id": "demo_sms_normal",
                "kind": "sms_normal",
                "channel": "sms",
                "label": "정상 문자 (가족 안부)",
                "category": CATEGORY_LABELS["normal"],
                "title": "가족 주말 방문 안부 문자",
                "sender_phone": "010-0000-1024",
                "text": "엄마, 이번 주말에 민준이랑 좋아하는 반찬 가지고 갈게요. 날씨가 쌀쌀하니 따뜻한 옷 챙겨 입으세요!",
            },
        ]
    )

    cat_dist = Counter(d["category"] for d in phishing_docs)
    manifest: dict[str, Any] = {
        "built_at": time.strftime("%Y-%m-%dT%H:%M:%S"),
        "exclude_test": exclude_test,
        "datasets_count": len(dataset_inventory),
        "datasets": dataset_inventory,
        "phishing_docs_count": len(phishing_docs),
        "normal_docs_count": len(normal_docs),
        "stat_docs_count": len(stat_docs),
        "category_distribution": {
            cat: {"label": CATEGORY_LABELS.get(cat, cat), "count": cnt}
            for cat, cnt in cat_dist.most_common()
        },
    }
    return phishing_docs, normal_docs, stat_docs, official_stats, manifest, demo_samples


def main() -> int:
    parser = argparse.ArgumentParser(description="Build FingerBell Hybrid Korean Phishing RAG Index")
    parser.add_argument("--exclude-test", action="store_true", help="Exclude KorCCVi official test split for leakage-free eval")
    parser.add_argument("--output", type=Path, default=DEFAULT_INDEX_PATH, help="Output joblib index path")
    parser.add_argument("--svd-dim", type=int, default=192, help="Dense semantic SVD dimensions")
    args = parser.parse_args()

    t0 = time.perf_counter()
    print(f"[1/3] 10개 데이터셋 로드 및 전처리 중... (exclude_test={args.exclude_test})")
    phishing_docs, normal_docs, stat_docs, official_stats, manifest, demo_samples = load_all_datasets(
        exclude_test=args.exclude_test
    )
    print(
        f"  -> 피싱 문서/청크: {len(phishing_docs):,}개 | 정상 대조군: {len(normal_docs):,}개 | 공식 통계 문서: {len(stat_docs)}개"
    )
    for cat, info in manifest["category_distribution"].items():
        print(f"     - {info['label']}: {info['count']:,}개")

    print(f"[2/3] 3-View 하이브리드 벡터(Word TF-IDF + Char n-gram + SVD-{args.svd_dim}) 및 분류기 학습 중...")
    artifact = build_rag_artifact(
        phishing_docs,
        normal_docs,
        stat_docs,
        official_stats,
        manifest,
        svd_dim=args.svd_dim,
    )

    print(f"[3/3] 인덱스 저장 중: {args.output}")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    joblib.dump(artifact, args.output, compress=3)
    size_mb = args.output.stat().st_size / (1024 * 1024)

    if not args.exclude_test:
        manifest_path = INDEX_DIR / "index_manifest.json"
        manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
        samples_path = INDEX_DIR / "demo_samples.json"
        samples_path.write_text(json.dumps(demo_samples, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"  -> 매니페스트 저장: {manifest_path}")
        print(f"  -> 시연 샘플 저장: {samples_path} ({len(demo_samples)}건)")

    elapsed = time.perf_counter() - t0
    print(f"완료! 인덱스 크기: {size_mb:.2f} MB | 소요 시간: {elapsed:.1f}초")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
