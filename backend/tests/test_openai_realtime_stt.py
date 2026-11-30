from __future__ import annotations

import base64
import io
import json
import struct
import wave

from fastapi.testclient import TestClient

from app.config import DEFAULT_STT_API_URL, DEFAULT_STT_MODEL, Settings
from app.integrations import OpenAiRealtimeSttGateway, make_gateways
from app.main import create_app


def _make_wav_b64(sample_rate: int = 16000, samples: int = 1600) -> str:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(struct.pack("<" + "h" * samples, *([300] * samples)))
    return base64.b64encode(buf.getvalue()).decode("ascii")


class _FakeWebSocket:
    def __init__(self, responses: list[dict]) -> None:
        self.sent: list[dict] = []
        self._responses = [json.dumps(r) for r in responses]
        self.closed = False

    def send(self, data: str) -> None:
        self.sent.append(json.loads(data))

    def recv(self, timeout: float | None = None) -> str:
        if not self._responses:
            raise TimeoutError("no more messages")
        return self._responses.pop(0)

    def close(self) -> None:
        self.closed = True


def test_make_gateways_uses_openai_realtime_stt_with_openai_key():
    settings = Settings(openai_api_key="sk-proj-test", openrouter_api_key="")
    gw = make_gateways(settings)
    assert isinstance(gw.stt, OpenAiRealtimeSttGateway)
    assert gw.stt.model == DEFAULT_STT_MODEL == "gpt-live-transcribe"
    assert gw.stt.api_url == DEFAULT_STT_API_URL


def test_openai_realtime_stt_gateway_transcribes_and_resamples():
    fake_ws = _FakeWebSocket(
        [
            {"type": "session.updated"},
            {"type": "input_audio_buffer.committed", "item_id": "item_1"},
            {
                "type": "conversation.item.input_audio_transcription.completed",
                "item_id": "item_1",
                "transcript": "검찰청 수사관입니다",
            },
        ]
    )
    seen: dict = {}

    def factory(url: str, headers: dict[str, str], timeout: float):
        seen["url"] = url
        seen["headers"] = headers
        return fake_ws

    gw = OpenAiRealtimeSttGateway(api_key="sk-proj-test", ws_factory=factory)
    text, rec = gw.transcribe(_make_wav_b64(16000, 1600), "wav")

    assert text == "검찰청 수사관입니다"
    assert rec.payload["mode"] == "openai_realtime"
    assert rec.payload["has_text"] is True
    assert seen["headers"]["Authorization"] == "Bearer sk-proj-test"
    assert fake_ws.sent[0]["type"] == "session.update"
    assert fake_ws.sent[0]["session"]["audio"]["input"]["format"] == {"type": "audio/pcm", "rate": 24000}
    assert fake_ws.sent[0]["session"]["audio"]["input"]["transcription"]["model"] == "gpt-live-transcribe"
    assert fake_ws.sent[0]["session"]["audio"]["input"]["turn_detection"] is None
    assert any(m["type"] == "input_audio_buffer.append" for m in fake_ws.sent)
    assert fake_ws.sent[-1]["type"] == "input_audio_buffer.commit"


def test_openai_realtime_stt_gateway_falls_back_to_empty_on_error():
    fake_ws = _FakeWebSocket([{"type": "error", "error": {"message": "bad key"}}])
    gw = OpenAiRealtimeSttGateway(
        api_key="sk-bad",
        ws_factory=lambda url, headers, timeout: fake_ws,
    )
    text, rec = gw.transcribe(_make_wav_b64(), "wav")
    assert text == ""
    assert rec.payload["mode"] == "openai_realtime"
    assert "fallback" in rec.payload
    assert fake_ws.closed is True


def test_stt_client_config_returns_openai_realtime_and_openai_key():
    settings = Settings(
        openrouter_api_key="sk-or-wrong",
        openai_api_key="sk-proj-correct",
    )
    app = create_app(settings)
    client = TestClient(app)
    resp = client.get("/api/v1/stt/client-config")
    assert resp.status_code == 200
    data = resp.json()
    assert data["provider"] == "openai_realtime"
    assert data["model"] == "gpt-live-transcribe"
    assert data["endpoint"] == "wss://api.openai.com/v1/realtime?intent=transcription"
    assert data["api_key"] == "sk-proj-correct"
    assert data["api_ready"] is True
