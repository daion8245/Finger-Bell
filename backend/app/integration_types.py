"""외부 연동 공통 타입과 RAG 메타데이터 결합 유틸리티."""

from __future__ import annotations

from dataclasses import dataclass, field, replace
from typing import Any

from .domain.rag import RagRetrievalResult
from .domain.sms import SmsVerdict

OPENROUTER_CHAT_URL = "https://openrouter.ai/api/v1/chat/completions"
OPENROUTER_STT_URL = "https://openrouter.ai/api/v1/audio/transcriptions"
OPENAI_CHAT_URL = "https://api.openai.com/v1/chat/completions"

_LEVEL_RANK: dict[str, int] = {"low": 0, "caution": 1, "danger": 2}


@dataclass(frozen=True)
class IntegrationRecord:
    channel: str  # OPEN_BANKING / FCM / SMS / LLM / STT
    action: str
    target: str
    message: str
    payload: dict[str, Any] = field(default_factory=dict)


def attach_rag_metadata(
    verdict: SmsVerdict,
    rag: RagRetrievalResult | None,
    *,
    channel: str,
    upgrade_level: bool = False,
    elevated_source: str | None = None,
) -> SmsVerdict:
    """RAG 검색 근거를 판정 결과에 연결하고, 필요 시 규칙 미탐 사기를 상향 보완합니다."""
    if rag is None or not rag.index_ready:
        return verdict

    compact_matches = [
        {
            "doc_id": m.doc_id,
            "category": m.category,
            "category_label": m.category_label,
            "source": m.source,
            "title": m.title,
            "excerpt": m.excerpt[:180],
            "similarity": round(m.similarity, 4),
        }
        for m in rag.matched_cases[:3]
    ]
    compact_stats = [
        {
            "doc_id": s.doc_id,
            "title": s.title,
            "source": s.source,
            "excerpt": s.excerpt[:180],
        }
        for s in rag.matched_stats[:2]
    ]

    level = verdict.level
    reasons = list(verdict.reasons)
    explanation = verdict.explanation
    source = verdict.source

    if upgrade_level and _LEVEL_RANK.get(rag.rag_level, 0) > _LEVEL_RANK.get(level, 0):
        level = rag.rag_level
        sim_pct = int(round(rag.phishing_similarity * 100))
        rag_reason = f"실제 보이스피싱·스미싱 사례({rag.predicted_category_label})와 유사한 수법이 감지됐어요 (유사도 {sim_pct}%)"
        if rag_reason not in reasons:
            reasons.append(rag_reason)
        if channel == "call":
            if level == "danger":
                explanation = (
                    f"실제 금융감독원 보이스피싱 사례({rag.predicted_category_label})와 매우 유사한 통화예요. "
                    "지금 바로 통화를 끊고 가족이나 112에 확인하세요."
                )
            else:
                explanation = (
                    f"보이스피싱 의심 수법({rag.predicted_category_label})과 비슷한 표현이 있어요. "
                    "개인정보나 송금을 요구하면 바로 통화를 끊으세요."
                )
        else:
            if level == "danger":
                explanation = (
                    f"실제 스미싱·보이스피싱 사례({rag.predicted_category_label})와 매우 유사한 문자예요. "
                    "링크를 누르거나 적힌 번호로 전화하지 마세요."
                )
            else:
                explanation = (
                    f"사기 의심 수법({rag.predicted_category_label})과 비슷한 문자예요. "
                    "출처가 확실한지 보호자와 먼저 확인해 주세요."
                )
        if elevated_source:
            source = elevated_source

    return replace(
        verdict,
        level=level,
        reasons=reasons,
        explanation=explanation,
        source=source,
        phishing_type=rag.predicted_category if level != "low" else "normal",
        rag_score=rag.rag_score,
        rag_matches=compact_matches if level != "low" else [],
        rag_stats=compact_stats if level != "low" else [],
    )
