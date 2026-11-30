"""실시간 통화 음성 스트리밍(WS PCM16LE + VAD + openai/whisper-large-v3-turbo) 검증 테스트."""

from __future__ import annotations

import math
import struct
from typing import Any

from fastapi.testclient import TestClient

from app.config import DEFAULT_STT_MODEL, Settings
from app.domain.sms import SmsVerdict
from app.integrations import (
    Gateways,
    IntegrationRecord,
    MockLlmGateway,
    OpenRouterSttGateway,
    clean_stt_transcript,
)
from app.main import create_app
from app.realtime_audio import RealtimeAudioSegmenter, pcm16_rms, pcm16_to_wav_bytes

from .conftest import member, state


def _tone_pcm(duration_ms: int, *, sample_rate: int = 16000, freq_hz: float = 440.0, amplitude: int = 12000) -> bytes:
    n = sample_rate * duration_ms // 1000
    return struct.pack(
        f"<{n}h",
        *(int(amplitude * math.sin(2.0 * math.pi * freq_hz * i / sample_rate)) for i in range(n)),
    )


def _silence_pcm(duration_ms: int, *, sample_rate: int = 16000) -> bytes:
    n = sample_rate * duration_ms // 1000
    return b"\x00\x00" * n


class _ScriptedSttGateway:
    def __init__(self, responses: list[str], model: str = DEFAULT_STT_MODEL) -> None:
        self.model = model
        self.responses = list(responses)
        self.calls: list[tuple[int, str]] = []

    def reset(self) -> None:
        pass

    def transcribe(self, audio_base64: str, audio_format: str = "wav") -> tuple[str, IntegrationRecord]:
        self.calls.append((len(audio_base64), audio_format))
        text = self.responses.pop(0) if self.responses else ""
        rec = IntegrationRecord(
            "STT",
            "POST /api/v1/audio/transcriptions (fake)",
            "call",
            "음성 조각 전사 완료" if text else "음성 조각 전사 완료 (무음)",
            {"model": self.model, "format": audio_format, "has_text": bool(text), "mode": "fake"},
        )
        return text, rec


class _UpgradingDangerLlmGateway(MockLlmGateway):
    """규칙이 놓치는 은밀한 사기 화법을 LLM 단계에서 danger로 판정하는 테스트용 게이트웨이."""

    def judge_call(self, transcript: str, first_pass: SmsVerdict, *, rag_result=None):
        if "현금 봉투를 퀵기사에게" in transcript:
            verdict = SmsVerdict(
                level="danger",
                reasons=["대면·퀵서비스 현금 전달 요구 수법이 감지됐어요"],
                explanation="현금을 퀵기사에게 전달하라는 전형적인 보이스피싱 수법이에요. 지금 바로 통화를 끊으세요.",
                rule_level=first_pass.level,
                source="llm",
            )
            rec = IntegrationRecord(
                "LLM",
                "POST /api/v1/chat/completions (fake)",
                "call",
                "통화 판정 danger (LLM)",
                {"model": self.model, "level": "danger", "mode": "fake"},
            )
            return verdict, rec
        return super().judge_call(transcript, first_pass, rag_result=rag_result)


def test_default_stt_model_is_whisper_large_v3_turbo_and_hallucination_filter_preserves_real_speech():
    assert DEFAULT_STT_MODEL == "openai/whisper-large-v3-turbo"
    gw = OpenRouterSttGateway(api_key="sk-or-test")
    assert gw.model == "openai/whisper-large-v3-turbo"
    req = gw.build_request_body("UklGRiQAAABXQVZF", "wav")
    assert req["model"] == "openai/whisper-large-v3-turbo"

    # Whisper 무음 환각 문구는 제거합니다.
    for artifact in (
        "MBC 뉴스 이덕영입니다.",
        "시청해주셔서 감사합니다.",
        "구독과 좋아요 부탁드립니다!",
        "[음악]",
        "(박수)",
        "...",
        "Thanks for watching!",
        "자막 제공",
    ):
        assert clean_stt_transcript(artifact) == ""

    # 실제 통화 발화는 그대로 유지합니다.
    for real in (
        "여기는 금융감독원 조사관입니다.",
        "감사합니다",
        "엄마, 오늘 점심 식사는 맛있게 드셨어요?",
    ):
        assert clean_stt_transcript(real) == real


def test_segmenter_ignores_silence_and_emits_partial_then_final_with_preroll():
    seg = RealtimeAudioSegmenter(
        sample_rate=16000,
        channels=1,
        pre_roll_ms=300,
        partial_interval_ms=800,
        min_speech_ms=400,
        silence_ms=500,
        max_utterance_ms=4000,
    )

    assert pcm16_rms(_silence_pcm(100)) == 0.0
    assert pcm16_rms(_tone_pcm(100)) > 0.2

    # 1. 침묵만 들어오면 세그먼트를 만들지 않습니다.
    assert seg.feed(_silence_pcm(600)) == []
    assert seg.in_speech is False

    # 2. 발화가 이어지면 말하는 중 partial 세그먼트를 먼저 내보냅니다.
    partial_segs = seg.feed(_tone_pcm(1000))
    assert len(partial_segs) == 1
    assert partial_segs[0].is_final is False
    assert partial_segs[0].utterance_id == "utt-1"
    assert partial_segs[0].wav_bytes[:4] == b"RIFF"
    assert partial_segs[0].wav_bytes[8:12] == b"WAVE"
    # 프리롤(300ms)이 포함되어 원본 발화 구간(800ms)보다 길어야 합니다.
    assert len(partial_segs[0].wav_bytes) > 44 + (16000 * 2 * 1000 // 1000)

    # 3. 500ms 이상 침묵이 오면 발화를 확정(final)합니다.
    final_segs = seg.feed(_silence_pcm(560))
    assert len(final_segs) == 1
    assert final_segs[0].is_final is True
    assert final_segs[0].utterance_id == "utt-1"
    assert seg.in_speech is False


def test_segmenter_splits_continuous_monologue_into_ordered_utterances():
    seg = RealtimeAudioSegmenter(
        sample_rate=16000,
        channels=1,
        partial_interval_ms=800,
        min_speech_ms=400,
        silence_ms=500,
        max_utterance_ms=2400,
    )
    out = seg.feed(_tone_pcm(3200))
    finals = [s for s in out if s.is_final]
    partials = [s for s in out if not s.is_final]
    assert len(finals) >= 1
    assert finals[0].utterance_id == "utt-1"
    assert len(partials) >= 1

    # 이어서 계속 말한 뒤 침묵이 오면 utt-2로 확정됩니다.
    out2 = seg.feed(_tone_pcm(700) + _silence_pcm(600))
    finals2 = [s for s in out2 if s.is_final]
    assert len(finals2) == 1
    assert finals2[0].utterance_id == "utt-2"


def test_ws_realtime_audio_stream_emits_live_partial_caption_and_immediate_warning_without_duplicates(tmp_path, at):
    secret_phrase = "고유식별_REALTIME_SECRET_77412"
    stt = _ScriptedSttGateway(
        [
            f"여기는 금융감독원 조사관입니다. {secret_phrase}",
            f"여기는 금융감독원 조사관입니다. {secret_phrase} 지금 당장 적금을 해지하고 안전계좌로 이체하세요.",
        ]
    )
    cfg = Settings(
        database_url=f"sqlite:///{tmp_path / 'rt_warn.db'}",
        stt_stream_partial_interval_ms=800,
        stt_stream_min_speech_ms=400,
        stt_stream_silence_ms=500,
        rag_enabled=False,
    )
    app = create_app(cfg, gateways=Gateways(llm=MockLlmGateway(), stt=stt, rag=None))

    with TestClient(app) as client:
        r_start = client.post("/api/v1/calls/start", json={"caller_id": "senior", "callee_id": "counterpart"})
        call_id = r_start.json()["call"]["id"]
        client.post(f"/api/v1/calls/{call_id}/answer")

        with (
            client.websocket_connect("/api/v1/ws") as ws_events,
            client.websocket_connect(
                f"/api/v1/calls/{call_id}/audio/stream?client_id=counterpart-dev&sample_rate=16000&channels=1"
            ) as ws_audio,
        ):
            assert ws_events.receive_json()["type"] == "hello"
            ready = ws_audio.receive_json()
            assert ready["type"] == "ready"
            assert ready["stt_model"] == "openai/whisper-large-v3-turbo"
            assert ready["mode"] == "realtime"

            # 1. 발화 도중(침묵 전)에도 부분 자막 + 즉시 위험 경고가 먼저 도착해야 합니다.
            ws_audio.send_bytes(_silence_pcm(300) + _tone_pcm(1000))
            ack_partial = ws_audio.receive_json()
            assert ack_partial["type"] == "transcript"
            assert ack_partial["partial"] is True
            assert ack_partial["utterance_id"] == "utt-1"
            assert ack_partial["level"] == "danger"

            early_events = [ws_events.receive_json(), ws_events.receive_json(), ws_events.receive_json()]
            early_types = {e["type"] for e in early_events}
            assert {"call_caption", "caution_mode", "call_warning"} == early_types
            partial_caption = next(e for e in early_events if e["type"] == "call_caption")
            assert partial_caption["partial"] is True
            assert partial_caption["utterance_id"] == "utt-1"
            assert partial_caption["origin"] == "counterpart-dev"
            assert "금융감독원" in partial_caption["message"]

            # 2. 침묵이 이어지면 같은 utterance_id로 확정 자막이 갱신되고, 중복 경고/알림은 만들지 않습니다.
            ws_audio.send_bytes(_silence_pcm(600))
            ack_final = ws_audio.receive_json()
            assert ack_final["type"] == "transcript"
            assert ack_final["partial"] is False
            assert ack_final["utterance_id"] == "utt-1"

            final_caption = ws_events.receive_json()
            assert final_caption["type"] == "call_caption"
            assert final_caption["partial"] is False
            assert final_caption["utterance_id"] == "utt-1"
            assert "안전계좌" in final_caption["message"]

            ws_audio.send_json({"type": "stop"})
            # LLM 정밀 판정 이벤트(verdict)와 종료 응답(stopped)을 순서대로 받습니다.
            tail_types: list[str] = []
            for _ in range(3):
                msg = ws_audio.receive_json()
                tail_types.append(msg["type"])
                if msg["type"] == "stopped":
                    break
            assert "stopped" in tail_types

        snap = state(client)
        senior = member(snap, "senior")
        assert senior["caution_mode"] is True
        danger_alerts = [a for a in snap["alerts"] if a["status"] == "danger" and "통화 경고" in a["title"]]
        assert len(danger_alerts) == 1

        # 개인정보 불변식: 원문 전사문은 어떤 저장소나 로그에도 남지 않습니다.
        for dumped in (
            client.get("/api/v1/state").text,
            client.get("/api/v1/calls").text,
            client.get("/api/v1/integrations/logs").text,
        ):
            assert secret_phrase not in dumped


def test_ws_realtime_audio_stream_upgrades_subtle_phishing_via_async_llm_on_final(tmp_path, at):
    stt = _ScriptedSttGateway(
        [
            "봉투에 준비해 두신 현금을",
            "준비하신 현금 봉투를 퀵기사에게 바로 전달해 주세요.",
        ]
    )
    cfg = Settings(
        database_url=f"sqlite:///{tmp_path / 'rt_llm.db'}",
        stt_stream_partial_interval_ms=800,
        stt_stream_min_speech_ms=400,
        stt_stream_silence_ms=500,
        rag_enabled=False,
    )
    app = create_app(cfg, gateways=Gateways(llm=_UpgradingDangerLlmGateway(), stt=stt, rag=None))

    with TestClient(app) as client:
        r_start = client.post("/api/v1/calls/start", json={"caller_id": "senior", "callee_id": "counterpart"})
        call_id = r_start.json()["call"]["id"]
        client.post(f"/api/v1/calls/{call_id}/answer")

        with (
            client.websocket_connect("/api/v1/ws") as ws_events,
            client.websocket_connect(f"/api/v1/calls/{call_id}/audio/stream?client_id=caller-1") as ws_audio,
        ):
            assert ws_events.receive_json()["type"] == "hello"
            assert ws_audio.receive_json()["type"] == "ready"

            ws_audio.send_bytes(_tone_pcm(1000))
            ack_partial = ws_audio.receive_json()
            assert ack_partial["partial"] is True
            assert ack_partial["level"] == "low"
            ev_partial = ws_events.receive_json()
            assert ev_partial["type"] == "call_caption"
            assert ev_partial["partial"] is True

            ws_audio.send_bytes(_silence_pcm(600))
            ws_audio.send_json({"type": "stop"})
            seen_audio_msgs: list[dict[str, Any]] = []
            for _ in range(4):
                msg = ws_audio.receive_json()
                seen_audio_msgs.append(msg)
                if msg["type"] == "stopped":
                    break
            assert any(m["type"] == "verdict" and m["level"] == "danger" for m in seen_audio_msgs)

            ws_final_events = [ws_events.receive_json(), ws_events.receive_json(), ws_events.receive_json()]
            ws_final_types = {e["type"] for e in ws_final_events}
            assert {"call_caption", "caution_mode", "call_warning"} == ws_final_types

        assert member(state(client), "senior")["caution_mode"] is True


def test_ws_realtime_audio_stream_ignores_guardian_call_and_never_invokes_stt(tmp_path, at):
    stt = _ScriptedSttGateway(["금융감독원 안전계좌"])
    cfg = Settings(database_url=f"sqlite:///{tmp_path / 'rt_family.db'}", rag_enabled=False)
    app = create_app(cfg, gateways=Gateways(llm=MockLlmGateway(), stt=stt, rag=None))

    with TestClient(app) as client:
        r_start = client.post("/api/v1/calls/start", json={"caller_id": "guardian", "callee_id": "senior"})
        call_id = r_start.json()["call"]["id"]
        with client.websocket_connect(f"/api/v1/calls/{call_id}/audio/stream") as ws_audio:
            msg = ws_audio.receive_json()
            assert msg["type"] == "ignored"
            assert msg["analyzed"] is False
    assert stt.calls == []


def test_ws_realtime_audio_stream_mute_flushes_and_suppresses_frames(tmp_path, at):
    stt = _ScriptedSttGateway(["엄마, 오늘 점심 식사 챙겨 드셨어요?"])
    cfg = Settings(
        database_url=f"sqlite:///{tmp_path / 'rt_mute.db'}",
        stt_stream_partial_interval_ms=2000,
        stt_stream_min_speech_ms=300,
        stt_stream_silence_ms=600,
        rag_enabled=False,
    )
    app = create_app(cfg, gateways=Gateways(llm=MockLlmGateway(), stt=stt, rag=None))

    with TestClient(app) as client:
        r_start = client.post("/api/v1/calls/start", json={"caller_id": "senior", "callee_id": "counterpart"})
        call_id = r_start.json()["call"]["id"]
        client.post(f"/api/v1/calls/{call_id}/answer")

        with client.websocket_connect(f"/api/v1/calls/{call_id}/audio/stream") as ws_audio:
            assert ws_audio.receive_json()["type"] == "ready"
            # 600ms 발화 후 음소거 -> 즉시 flush되어 1건 전사되고, 음소거 중 보낸 음성은 무시됩니다.
            ws_audio.send_bytes(_tone_pcm(600))
            ws_audio.send_json({"type": "mute", "muted": True})
            ws_audio.send_bytes(_tone_pcm(1500) + _silence_pcm(700))
            ws_audio.send_json({"type": "stop"})

            msgs = []
            for _ in range(4):
                m = ws_audio.receive_json()
                msgs.append(m)
                if m["type"] == "stopped":
                    break

        assert len(stt.calls) == 1
        assert any(m["type"] == "transcript" and m["partial"] is False and m["level"] == "low" for m in msgs)
        assert member(state(client), "senior")["caution_mode"] is False


def test_pcm16_to_wav_bytes_produces_valid_wav_header():
    pcm = _tone_pcm(100, sample_rate=16000)
    wav = pcm16_to_wav_bytes(pcm, sample_rate=16000, channels=1)
    assert wav[:4] == b"RIFF"
    assert wav[8:12] == b"WAVE"
    assert len(wav) == 44 + len(pcm)
