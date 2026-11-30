from __future__ import annotations

from pathlib import Path

from fastapi.testclient import TestClient

from app import stt_models
from app.config import Settings
from app.main import create_app

from .conftest import member, state


def test_stt_model_manifest_and_static_file_download_with_traversal_protection(client, tmp_path: Path, monkeypatch):
    model_dir = tmp_path / "sense-voice-2024"
    model_dir.mkdir()
    (model_dir / "silero_vad.int8.onnx").write_bytes(b"VAD-BYTES-123456")
    (model_dir / "model.int8.onnx").write_bytes(b"SENSEVOICE-2024-BYTES")
    (model_dir / "tokens.txt").write_text("0 <unk>\n1 안\n", encoding="utf-8")
    (tmp_path / "secret.txt").write_text("TOP_SECRET", encoding="utf-8")

    monkeypatch.setattr(stt_models, "DEFAULT_STT_MODELS_DIR", model_dir)

    r_manifest = client.get("/api/v1/stt/models/manifest")
    assert r_manifest.status_code == 200
    body = r_manifest.json()
    assert body["ready"] is True
    assert body["vad_ready"] is True
    assert body["fallback_ready"] is True
    assert body["engine"] == "silero_vad_with_sense_voice_2024_fallback"
    assert body["language"] == "ko"
    names = {item["name"] for item in body["files"]}
    assert names == {"silero_vad.int8.onnx", "model.int8.onnx", "tokens.txt"}
    for item in body["files"]:
        assert item["size"] > 0
        assert len(item["sha256"]) == 64

    r_file = client.get("/api/v1/stt/models/files/silero_vad.int8.onnx")
    assert r_file.status_code == 200
    assert r_file.content == b"VAD-BYTES-123456"

    # 허용되지 않은 파일과 경로 이탈(../) 시도는 모두 차단합니다.
    assert client.get("/api/v1/stt/models/files/unknown.onnx").status_code == 404
    assert client.get("/api/v1/stt/models/files/..%2Fsecret.txt").status_code == 404
    assert stt_models.resolve_model_file("../secret.txt", models_dir=model_dir) is None


def test_stt_client_config_returns_runtime_whisper_settings_without_logging_secret(tmp_path: Path, monkeypatch):
    model_dir = tmp_path / "sense-voice-2024"
    model_dir.mkdir()
    (model_dir / "silero_vad.int8.onnx").write_bytes(b"VAD-BYTES")
    (model_dir / "model.int8.onnx").write_bytes(b"SENSEVOICE-2024-BYTES")
    (model_dir / "tokens.txt").write_text("0 <unk>\n1 안\n", encoding="utf-8")
    monkeypatch.setattr(stt_models, "DEFAULT_STT_MODELS_DIR", model_dir)

    secret_key = "sk-proj-client-stt-test-secret-9988"
    cfg = Settings(
        database_url=f"sqlite:///{tmp_path / 'stt_cfg.db'}",
        openai_api_key=secret_key,
    )
    app = create_app(cfg)
    with TestClient(app) as c:
        r = c.get("/api/v1/stt/client-config")
        assert r.status_code == 200
        assert r.headers.get("cache-control") == "no-store"
        body = r.json()
        assert body["ready"] is True
        assert body["api_ready"] is True
        assert body["vad_ready"] is True
        assert body["fallback_ready"] is True
        assert body["provider"] == "openai_realtime"
        assert body["model"] == "gpt-live-transcribe"
        assert body["language"] == "ko"
        assert body["api_key"] == secret_key

        # 키는 상태·통화·연동 로그 어디에도 남지 않아야 합니다.
        for ep in ("/api/v1/state", "/api/v1/calls", "/api/v1/integrations/logs"):
            assert secret_key not in c.get(ep).text

    # API 키가 없어도 로컬 대체 모델이 준비돼 있으면 ready=True(api_ready=False, fallback_ready=True)로 동작합니다.
    cfg_no_key = Settings(database_url=f"sqlite:///{tmp_path / 'stt_nokey.db'}", openai_api_key="")
    with TestClient(create_app(cfg_no_key)) as c2:
        body2 = c2.get("/api/v1/stt/client-config").json()
        assert body2["ready"] is True
        assert body2["api_ready"] is False
        assert body2["fallback_ready"] is True
        assert body2["api_key"] == ""


def test_keyword_triggered_conversation_inspection_uses_context_suppresses_caption_and_persists_no_raw_text(client):
    r_start = client.post(
        "/api/v1/calls/start",
        json={"caller_id": "senior", "callee_id": "counterpart", "peer_phone": "02-0000-1332"},
    )
    call_id = r_start.json()["call"]["id"]
    client.post(f"/api/v1/calls/{call_id}/answer")

    secret_marker = "LOCAL_RAW_CONV_NEVER_PERSIST_7741"
    secret_turn2 = "고유대화문구_8821_노후적금을해지해서지정안전계좌로"
    conversation = [
        f"상대방: 여기는 금융감독원 김철수 조사관입니다. {secret_marker} 어르신 명의 대포통장이 개설되었습니다.",
        f"상대방: {secret_turn2} 전액 이체하세요.",
        "나: 지금 바로 해야 하나요?",
    ]

    with client.websocket_connect("/api/v1/ws") as ws:
        assert ws.receive_json()["type"] == "hello"
        # 마지막 단일 문장은 짧지만 conversation 전체 문맥으로 위험 판정이 내려져야 합니다.
        r_tx = client.post(
            f"/api/v1/calls/{call_id}/transcript",
            json={
                "text": "지금 바로 처리해 주세요.",
                "conversation": conversation,
                "matched_keywords": ["금융감독원", "적금", "안전계좌"],
                "utterance_id": "remote-utt-3",
                "emit_caption": False,
            },
        )
        assert r_tx.status_code == 200
        data = r_tx.json()
        assert data["status"] == "analyzed"
        assert data["verdict"]["level"] == "danger"
        assert data["caution_mode"] is True
        assert secret_marker not in r_tx.text

        # emit_caption=False이므로 call_caption 중복 이벤트 없이 call_warning과 caution_mode만 전송됩니다.
        ev1 = ws.receive_json()
        ev2 = ws.receive_json()
        ws_types = {ev1["type"], ev2["type"]}
        assert ws_types == {"call_warning", "caution_mode"}

    # 원문 대화 문맥은 /state, /calls, /integrations/logs 어디에도 저장되지 않습니다.
    snap = state(client)
    assert member(snap, "senior")["caution_mode"] is True
    assert any(a["status"] == "danger" and "통화 경고" in a["title"] for a in snap["alerts"])
    for endpoint in ("/api/v1/state", "/api/v1/calls", "/api/v1/integrations/logs"):
        dumped = client.get(endpoint).text
        assert secret_marker not in dumped
        assert secret_turn2 not in dumped


def test_keyword_triggered_conversation_inspection_ignored_for_guardian_call(client):
    r_start = client.post(
        "/api/v1/calls/start",
        json={"caller_id": "guardian", "callee_id": "senior"},
    )
    call_id = r_start.json()["call"]["id"]
    client.post(f"/api/v1/calls/{call_id}/answer")

    r_tx = client.post(
        f"/api/v1/calls/{call_id}/transcript",
        json={
            "text": "금융감독원 안전계좌로 적금 해지해서 보내라고 했어요?",
            "conversation": [
                "상대방: 금융감독원 안전계좌로 적금 해지해서 보내라고 했어요?",
            ],
            "matched_keywords": ["금융감독원", "안전계좌", "적금"],
            "utterance_id": "remote-utt-1",
            "emit_caption": False,
        },
    )
    assert r_tx.status_code == 200
    assert r_tx.json()["status"] == "ignored"
    assert r_tx.json()["analyzed"] is False
    assert r_tx.json()["verdict"]["level"] == "low"
    assert member(state(client), "senior")["caution_mode"] is False
