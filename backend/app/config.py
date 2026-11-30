"""환경변수 기반 설정. 값은 FINGERBELL_ 접두어와 OPENROUTER_API_KEY, OPENAI_API_KEY를 씁니다.

backend/.env(저장소에 올리지 않음)에 `이름=값`을 적어 두면 서버가 켜질 때 읽습니다. 이미 설정된 환경변수가 우선합니다.
"""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path

# 기본 DB는 실행 위치와 상관없이 backend/fingerbell.db
DEFAULT_DATABASE_URL = f"sqlite:///{(Path(__file__).resolve().parents[1] / 'fingerbell.db').as_posix()}"
DEFAULT_RAG_INDEX_PATH = (Path(__file__).resolve().parents[1] / "data" / "index" / "phishing_rag_index.joblib").as_posix()
DEFAULT_LLM_MODEL = "google/gemini-3.8-flash"
DEFAULT_LLM_REASONING = "low"
DEFAULT_CALL_SCREENER_MODEL = "google/gemini-3.8-flash"
DEFAULT_CALL_SCREENER_REASONING = "low"
DEFAULT_CALL_MAIN_MODEL = "gpt-6.2-sol"
DEFAULT_CALL_MAIN_REASONING = "low"
DEFAULT_OPENAI_CHAT_URL = "https://api.openai.com/v1/chat/completions"
DEFAULT_STT_MODEL = "gpt-live-transcribe"
DEFAULT_STT_API_URL = "wss://api.openai.com/v1/realtime?intent=transcription"
ENV_FILE = Path(__file__).resolve().parents[1] / ".env"


def _load_env_file() -> None:
    if not ENV_FILE.is_file():
        return
    for line in ENV_FILE.read_text(encoding="utf-8-sig").splitlines():
        name, sep, value = line.partition("=")
        name = name.strip()
        if sep and name and not name.startswith("#"):
            os.environ.setdefault(name, value.strip().strip("\"'"))


def _int(name: str, default: int) -> int:
    raw = os.getenv(name)
    if raw is None or raw.strip() == "":
        return default
    try:
        return int(raw)
    except ValueError as exc:
        raise ValueError(f"{name} 값은 정수여야 합니다: {raw!r}") from exc


def _bool(name: str, default: bool) -> bool:
    raw = os.getenv(name)
    if raw is None or raw.strip() == "":
        return default
    return raw.strip().lower() in ("1", "true", "yes", "on")


def _float(name: str, default: float) -> float:
    raw = os.getenv(name)
    if raw is None or raw.strip() == "":
        return default
    try:
        return float(raw)
    except ValueError as exc:
        raise ValueError(f"{name} 값은 실수여야 합니다: {raw!r}") from exc


@dataclass(frozen=True)
class Settings:
    database_url: str = DEFAULT_DATABASE_URL
    # 거래 보류 유지 시간 (기획서 5.7: 기본 30분 = 1800초)
    hold_seconds: int = 1800
    # 보류 후 본인 재확인 대기 시간 (기획서 5.7: 기본 24시간 = 86400초)
    reconfirm_seconds: int = 86400
    # 결제·모드 완화 요청의 보호자 승인 대기 시간 (기획서 5.7: 기본 3분 = 180초)
    approval_timeout_seconds: int = 180
    # 주의 모드 유지 시간 (기획서 5.1: 기본 24시간)
    caution_mode_hours: int = 24
    # SOS 동결 유지 시간 (기획서 5.9: 기본 24시간)
    freeze_hours: int = 24
    # 보호자 연결 QR/코드 유효 시간 (기획서 5.8: 기본 5분 = 300초)
    pairing_code_seconds: int = 300
    # 백그라운드 점검(타이머 만료) 주기
    tick_seconds: float = 1.0
    # OpenRouter LLM · 음성인식(STT) 설정 (기획서 5.5, 6절). 키가 없으면 모의 게이트웨이로 동작합니다.
    openrouter_api_key: str = ""
    llm_model: str = DEFAULT_LLM_MODEL
    llm_reasoning: str = DEFAULT_LLM_REASONING
    llm_timeout_seconds: float = 10.0
    # 1차 통화 위험 단어·표현 AI+RAG 스크리너 (OpenRouter google/gemini-3.8-flash, reasoning=low)
    call_screener_model: str = DEFAULT_CALL_SCREENER_MODEL
    call_screener_reasoning: str = DEFAULT_CALL_SCREENER_REASONING
    call_screener_timeout_seconds: float = 12.0
    # 2차 통화 전체 내역 정밀 판정 메인 AI+RAG (OpenAI 직접 API gpt-6.2-sol, reasoning=low)
    openai_api_key: str = ""
    openai_chat_url: str = DEFAULT_OPENAI_CHAT_URL
    call_main_model: str = DEFAULT_CALL_MAIN_MODEL
    call_main_reasoning: str = DEFAULT_CALL_MAIN_REASONING
    call_main_timeout_seconds: float = 20.0
    stt_model: str = DEFAULT_STT_MODEL
    stt_api_url: str = DEFAULT_STT_API_URL
    stt_api_key: str = ""
    stt_timeout_seconds: float = 5.0
    # 실시간 음성 스트리밍 분석(WebSocket PCM16 + VAD) 파라미터
    stt_stream_sample_rate: int = 16000
    stt_stream_partial_interval_ms: int = 1000
    stt_stream_min_speech_ms: int = 450
    stt_stream_silence_ms: int = 550
    stt_stream_max_utterance_ms: int = 5500
    stt_stream_vad_rms_threshold: float = 0.012
    # 보이스피싱·스미싱 LLM RAG 지식베이스 설정
    rag_enabled: bool = True
    rag_index_path: str = DEFAULT_RAG_INDEX_PATH
    rag_top_k: int = 5
    cors_origins: list[str] = field(default_factory=lambda: ["*"])
    # Asterisk ARI 주소 (예: http://127.0.0.1:8088/ari). 주면 SOS 문자를 보호자 앱으로 보내고, 없으면 모의 문자.
    asterisk_ari_url: str | None = None
    # asterisk/conf/ari.conf의 시연용 계정과 같아야 합니다.
    asterisk_ari_user: str = "fingerbell"
    asterisk_ari_password: str = "fingerbell-demo"

    @classmethod
    def from_env(cls) -> "Settings":
        _load_env_file()
        origins = os.getenv("FINGERBELL_CORS_ORIGINS", "*")
        model = (os.getenv("FINGERBELL_LLM_MODEL") or "").strip() or cls.llm_model
        llm_reasoning = (os.getenv("FINGERBELL_LLM_REASONING") or "").strip() or cls.llm_reasoning
        screener_model = (os.getenv("FINGERBELL_CALL_SCREENER_MODEL") or "").strip() or cls.call_screener_model
        screener_reasoning = (
            os.getenv("FINGERBELL_CALL_SCREENER_REASONING") or ""
        ).strip() or cls.call_screener_reasoning
        openai_chat_url = (os.getenv("FINGERBELL_OPENAI_CHAT_URL") or "").strip() or cls.openai_chat_url
        main_model = (os.getenv("FINGERBELL_CALL_MAIN_MODEL") or "").strip() or cls.call_main_model
        main_reasoning = (os.getenv("FINGERBELL_CALL_MAIN_REASONING") or "").strip() or cls.call_main_reasoning
        stt_model = (os.getenv("FINGERBELL_STT_MODEL") or "").strip() or cls.stt_model
        stt_api_url = (os.getenv("FINGERBELL_STT_API_URL") or "").strip() or cls.stt_api_url
        stt_api_key = (os.getenv("FINGERBELL_STT_API_KEY") or "").strip()
        rag_path = (os.getenv("FINGERBELL_RAG_INDEX_PATH") or "").strip() or cls.rag_index_path
        return cls(
            database_url=os.getenv("FINGERBELL_DATABASE_URL", cls.database_url),
            hold_seconds=_int("FINGERBELL_HOLD_SECONDS", cls.hold_seconds),
            reconfirm_seconds=_int("FINGERBELL_RECONFIRM_SECONDS", cls.reconfirm_seconds),
            approval_timeout_seconds=_int("FINGERBELL_APPROVAL_TIMEOUT", cls.approval_timeout_seconds),
            caution_mode_hours=_int("FINGERBELL_CAUTION_MODE_HOURS", cls.caution_mode_hours),
            freeze_hours=_int("FINGERBELL_FREEZE_HOURS", cls.freeze_hours),
            pairing_code_seconds=_int("FINGERBELL_PAIRING_CODE_SECONDS", cls.pairing_code_seconds),
            openrouter_api_key=(os.getenv("OPENROUTER_API_KEY") or "").strip(),
            llm_model=model,
            llm_reasoning=llm_reasoning,
            llm_timeout_seconds=_float("FINGERBELL_LLM_TIMEOUT_SECONDS", cls.llm_timeout_seconds),
            call_screener_model=screener_model,
            call_screener_reasoning=screener_reasoning,
            call_screener_timeout_seconds=_float(
                "FINGERBELL_CALL_SCREENER_TIMEOUT_SECONDS", cls.call_screener_timeout_seconds
            ),
            openai_api_key=(os.getenv("OPENAI_API_KEY") or "").strip(),
            openai_chat_url=openai_chat_url,
            call_main_model=main_model,
            call_main_reasoning=main_reasoning,
            call_main_timeout_seconds=_float(
                "FINGERBELL_CALL_MAIN_TIMEOUT_SECONDS", cls.call_main_timeout_seconds
            ),
            stt_model=stt_model,
            stt_api_url=stt_api_url,
            stt_api_key=stt_api_key,
            stt_timeout_seconds=_float("FINGERBELL_STT_TIMEOUT_SECONDS", cls.stt_timeout_seconds),
            stt_stream_sample_rate=_int("FINGERBELL_STT_STREAM_SAMPLE_RATE", cls.stt_stream_sample_rate),
            stt_stream_partial_interval_ms=_int(
                "FINGERBELL_STT_STREAM_PARTIAL_INTERVAL_MS", cls.stt_stream_partial_interval_ms
            ),
            stt_stream_min_speech_ms=_int("FINGERBELL_STT_STREAM_MIN_SPEECH_MS", cls.stt_stream_min_speech_ms),
            stt_stream_silence_ms=_int("FINGERBELL_STT_STREAM_SILENCE_MS", cls.stt_stream_silence_ms),
            stt_stream_max_utterance_ms=_int(
                "FINGERBELL_STT_STREAM_MAX_UTTERANCE_MS", cls.stt_stream_max_utterance_ms
            ),
            stt_stream_vad_rms_threshold=_float(
                "FINGERBELL_STT_STREAM_VAD_RMS_THRESHOLD", cls.stt_stream_vad_rms_threshold
            ),
            rag_enabled=_bool("FINGERBELL_RAG_ENABLED", cls.rag_enabled),
            rag_index_path=rag_path,
            rag_top_k=_int("FINGERBELL_RAG_TOP_K", cls.rag_top_k),
            cors_origins=[o.strip() for o in origins.split(",") if o.strip()],
            asterisk_ari_url=os.getenv("FINGERBELL_ASTERISK_ARI") or None,
            asterisk_ari_user=os.getenv("FINGERBELL_ASTERISK_ARI_USER", cls.asterisk_ari_user),
            asterisk_ari_password=os.getenv("FINGERBELL_ASTERISK_ARI_PASSWORD", cls.asterisk_ari_password),
        )
