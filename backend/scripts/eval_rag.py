"""보이스피싱·스미싱 LLM RAG 시스템 정량 성능 평가 스크립트.

1) KorCCVi 공식 hold-out test 분할(142건: 실제 금감원 보이스피싱 71건 + AI Hub 정상 통화 71건)에 대해
   데이터 누수 없는 인덱스(`phishing_rag_index_notest.joblib`)로 규칙 단독 vs 규칙+RAG 성능을 비교합니다.
2) 핑거벨 도메인 가상 검증 코퍼스(사기/정상 문자·통화)의 탐지율과 오탐률(0% 목표)을 검증합니다.
3) `--llm` 옵션을 주면 실제 `OPENROUTER_API_KEY`로 LLM RAG 종단 탐지 품질도 평가합니다.

실행 예:
    cd backend
    .\\.venv\\Scripts\\python.exe scripts/eval_rag.py
    .\\.venv\\Scripts\\python.exe scripts/eval_rag.py --llm --llm-limit 12
"""

from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path

BACKEND_ROOT = Path(__file__).resolve().parents[1]
if str(BACKEND_ROOT) not in sys.path:
    sys.path.insert(0, str(BACKEND_ROOT))

from app.config import Settings  # noqa: E402
from app.domain.call import NORMAL_CALL_SAMPLES, SCAM_CALL_SAMPLES, assess_call_rules  # noqa: E402
from app.domain.rag import DEFAULT_INDEX_PATH, PhishingRagEngine, normalize_korean_text  # noqa: E402
from app.domain.rag_stats import read_csv_auto  # noqa: E402
from app.domain.sms import NORMAL_SMS_SAMPLES, SCAM_SMS_SAMPLES, assess_sms_rules  # noqa: E402
from app.integrations import OpenRouterLlmGateway  # noqa: E402

NOTEST_INDEX_PATH = BACKEND_ROOT / "data" / "index" / "phishing_rag_index_notest.joblib"
MULTIMODAL_CSV = BACKEND_ROOT / "data" / "raw" / "korccvi" / "KorCCVi_v2_multimodal_calls.csv"


def _metrics(tp: int, fp: int, tn: int, fn: int) -> dict[str, float]:
    total = tp + fp + tn + fn
    acc = (tp + tn) / total if total else 0.0
    prec = tp / (tp + fp) if (tp + fp) else 0.0
    rec = tp / (tp + fn) if (tp + fn) else 0.0
    f1 = 2 * prec * rec / (prec + rec) if (prec + rec) else 0.0
    fpr = fp / (fp + tn) if (fp + tn) else 0.0
    return {"acc": acc * 100, "prec": prec * 100, "rec": rec * 100, "f1": f1 * 100, "fpr": fpr * 100}


def _merge_level(rule_level: str, rag_level: str) -> str:
    order = {"low": 0, "caution": 1, "danger": 2}
    return rule_level if order[rule_level] >= order[rag_level] else rag_level


def eval_korccvi_holdout(engine: PhishingRagEngine) -> tuple[list[dict], list[dict]]:
    rows = read_csv_auto(MULTIMODAL_CSV)
    test_rows = [r for r in rows if (r.get("split") or "").strip() == "test"]
    pos_rows = [r for r in test_rows if (r.get("label") or "").strip() == "1"]
    neg_rows = [r for r in test_rows if (r.get("label") or "").strip() == "0"]

    r_tp = r_fp = r_tn = r_fn = 0
    h_tp = h_fp = h_tn = h_fn = 0
    s_tp = s_fp = s_tn = s_fn = 0
    latencies: list[float] = []
    missed_by_rules_caught_by_rag = 0

    for row in test_rows:
        y = 1 if (row.get("label") or "").strip() == "1" else 0
        text = normalize_korean_text(row.get("transcript") or "")
        rule_v = assess_call_rules(text)
        rag_r = engine.retrieve_and_assess(text, channel="call", exclude_splits=("test",))
        latencies.append(rag_r.latency_ms)

        rule_pred = 1 if rule_v.level in ("caution", "danger") else 0
        hybrid_pred = 1 if _merge_level(rule_v.level, rag_r.rag_level) in ("caution", "danger") else 0
        rag_only_pred = 1 if rag_r.rag_level in ("caution", "danger") else 0

        if y == 1 and rule_pred == 0 and hybrid_pred == 1:
            missed_by_rules_caught_by_rag += 1

        if y == 1:
            r_tp += rule_pred
            r_fn += 1 - rule_pred
            h_tp += hybrid_pred
            h_fn += 1 - hybrid_pred
            s_tp += rag_only_pred
            s_fn += 1 - rag_only_pred
        else:
            r_fp += rule_pred
            r_tn += 1 - rule_pred
            h_fp += hybrid_pred
            h_tn += 1 - hybrid_pred
            s_fp += rag_only_pred
            s_tn += 1 - rag_only_pred

    rm = _metrics(r_tp, r_fp, r_tn, r_fn)
    sm = _metrics(s_tp, s_fp, s_tn, s_fn)
    hm = _metrics(h_tp, h_fp, h_tn, h_fn)
    avg_ms = sum(latencies) / len(latencies) if latencies else 0.0

    print("\n[1] KorCCVi 공식 Hold-out Test 분할 평가 (누수 차단: 사기 71건 / 정상 71건)")
    print(
        f"  - 규칙 단독 (assess_call_rules): "
        f"Acc={rm['acc']:.1f}% | Prec={rm['prec']:.1f}% | Rec={rm['rec']:.1f}% | F1={rm['f1']:.1f}% | FPR={rm['fpr']:.1f}% "
        f"(TP={r_tp}, FP={r_fp}, TN={r_tn}, FN={r_fn})"
    )
    print(
        f"  - 하이브리드 RAG 단독          : "
        f"Acc={sm['acc']:.1f}% | Prec={sm['prec']:.1f}% | Rec={sm['rec']:.1f}% | F1={sm['f1']:.1f}% | FPR={sm['fpr']:.1f}% "
        f"(TP={s_tp}, FP={s_fp}, TN={s_tn}, FN={s_fn})"
    )
    print(
        f"  - 규칙 + 하이브리드 RAG 결합   : "
        f"Acc={hm['acc']:.1f}% | Prec={hm['prec']:.1f}% | Rec={hm['rec']:.1f}% | F1={hm['f1']:.1f}% | FPR={hm['fpr']:.1f}% "
        f"(TP={h_tp}, FP={h_fp}, TN={h_tn}, FN={h_fn})"
    )
    print(
        f"  -> 규칙이 놓친 실제 보이스피싱을 RAG가 추가 탐지: +{missed_by_rules_caught_by_rag}건 | 평균 검색 지연: {avg_ms:.2f} ms"
    )
    return pos_rows, neg_rows


def eval_fingerbell_corpus(engine: PhishingRagEngine) -> None:
    print("\n[2] 핑거벨 도메인 검증 코퍼스 (문자·통화 사기 탐지율 & 정상 오탐률)")
    sms_scam_hit = 0
    for phone, body in SCAM_SMS_SAMPLES:
        rv = assess_sms_rules(phone, body)
        rr = engine.retrieve_and_assess(body, channel="sms", sender_phone=phone)
        if _merge_level(rv.level, rr.rag_level) in ("caution", "danger"):
            sms_scam_hit += 1

    sms_normal_fp = []
    for phone, body in NORMAL_SMS_SAMPLES:
        rv = assess_sms_rules(phone, body)
        rr = engine.retrieve_and_assess(body, channel="sms", sender_phone=phone)
        lvl = _merge_level(rv.level, rr.rag_level)
        if lvl != "low":
            sms_normal_fp.append((body[:45], lvl, rr.rag_score, rr.ml_probability, rr.phishing_similarity))

    call_scam_hit = 0
    for text in SCAM_CALL_SAMPLES:
        rv = assess_call_rules(text)
        rr = engine.retrieve_and_assess(text, channel="call")
        if _merge_level(rv.level, rr.rag_level) in ("caution", "danger"):
            call_scam_hit += 1

    call_normal_fp = []
    for text in NORMAL_CALL_SAMPLES:
        rv = assess_call_rules(text)
        rr = engine.retrieve_and_assess(text, channel="call")
        lvl = _merge_level(rv.level, rr.rag_level)
        if lvl != "low":
            call_normal_fp.append((text[:45], lvl, rr.rag_score, rr.ml_probability, rr.phishing_similarity))

    print(
        f"  - 문자(스미싱): 사기 탐지 {sms_scam_hit}/{len(SCAM_SMS_SAMPLES)} | "
        f"정상 오탐 {len(sms_normal_fp)}/{len(NORMAL_SMS_SAMPLES)}"
    )
    for item in sms_normal_fp:
        print("    [SMS FP]", item)
    print(
        f"  - 통화(보이스피싱): 사기 탐지 {call_scam_hit}/{len(SCAM_CALL_SAMPLES)} | "
        f"정상 오탐 {len(call_normal_fp)}/{len(NORMAL_CALL_SAMPLES)}"
    )
    for item in call_normal_fp:
        print("    [CALL FP]", item)


def eval_live_llm_rag(engine: PhishingRagEngine, pos_rows: list[dict], neg_rows: list[dict], limit_each: int = 8) -> None:
    settings = Settings.from_env()
    if not settings.openrouter_api_key:
        print("\n[3] OPENROUTER_API_KEY가 없어 라이브 LLM RAG 평가를 건너뜁니다.")
        return

    print(f"\n[3] 라이브 OpenRouter LLM RAG 평가 (model={settings.llm_model}, 사기 {limit_each}건 + 정상 {limit_each}건 + 스미싱/정상 문자 6건)")
    gw = OpenRouterLlmGateway(
        api_key=settings.openrouter_api_key,
        model=settings.llm_model,
        timeout_seconds=max(settings.llm_timeout_seconds, 10.0),
        rag_engine=engine,
    )

    # 규칙이 놓친 어려운 보이스피싱 사례를 우선 선별해 LLM RAG의 실질적 개선 효과 확인
    hard_pos = [r for r in pos_rows if assess_call_rules(normalize_korean_text(r["transcript"])).level == "low"]
    easy_pos = [r for r in pos_rows if r not in hard_pos]
    selected_pos = (hard_pos + easy_pos)[:limit_each]
    selected_neg = neg_rows[:limit_each]

    tp = fp = tn = fn = fb = 0
    t0 = time.perf_counter()
    for r in selected_pos:
        text = normalize_korean_text(r["transcript"])[:800]
        first = assess_call_rules(text)
        verdict, _ = gw.judge_call(text, first)
        if verdict.source == "rule_fallback":
            fb += 1
        if verdict.level in ("caution", "danger"):
            tp += 1
        else:
            fn += 1
    for r in selected_neg:
        text = normalize_korean_text(r["transcript"])[:800]
        first = assess_call_rules(text)
        verdict, _ = gw.judge_call(text, first)
        if verdict.source == "rule_fallback":
            fb += 1
        if verdict.level in ("caution", "danger"):
            fp += 1
        else:
            tn += 1

    m = _metrics(tp, fp, tn, fn)
    print(
        f"  - 실제 KorCCVi 미학습 통화 LLM RAG: Acc={m['acc']:.1f}% | Prec={m['prec']:.1f}% | Rec={m['rec']:.1f}% | "
        f"F1={m['f1']:.1f}% | FPR={m['fpr']:.1f}% (TP={tp}, FP={fp}, TN={tn}, FN={fn}, fallback={fb}, "
        f"총 {time.perf_counter() - t0:.1f}s)"
    )

    sms_tp = sms_fp = sms_tn = sms_fn = 0
    for phone, body in SCAM_SMS_SAMPLES[:3]:
        v, _ = gw.judge_sms(phone, body, assess_sms_rules(phone, body))
        if v.level in ("caution", "danger"):
            sms_tp += 1
        else:
            sms_fn += 1
    for phone, body in NORMAL_SMS_SAMPLES[:3]:
        v, _ = gw.judge_sms(phone, body, assess_sms_rules(phone, body))
        if v.level in ("caution", "danger"):
            sms_fp += 1
        else:
            sms_tn += 1
    print(f"  - 스미싱/정상 문자 LLM RAG (6건): 사기 탐지 {sms_tp}/3 | 정상 오탐 {sms_fp}/3")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--llm", action="store_true", help="Run live OpenRouter LLM RAG benchmark")
    parser.add_argument("--llm-limit", type=int, default=8, help="Number of pos/neg hold-out calls for live LLM eval")
    args = parser.parse_args()

    idx_path = NOTEST_INDEX_PATH if NOTEST_INDEX_PATH.is_file() else DEFAULT_INDEX_PATH
    print(f"RAG 평가 인덱스 로드: {idx_path}")
    engine = PhishingRagEngine.from_file(idx_path)
    pos_rows, neg_rows = eval_korccvi_holdout(engine)
    eval_fingerbell_corpus(engine)
    if args.llm:
        eval_live_llm_rag(engine, pos_rows, neg_rows, limit_each=args.llm_limit)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
