"""클라이언트 로컬 VAD(`Silero VAD INT8`, 212 KB) + 오프라인 대체 한국어 STT(공식 FunAudioLLM SenseVoiceSmall INT8 `2024-07-17`) 모델 캐시 도우미.

- 기본 경로: 기기에서 로컬 `Silero VAD INT8`로 발화를 자른 뒤 `openai/whisper-large-v3-turbo` API 직접 호출
- 대체 경로: API 키 미설정·오프라인·네트워크 오류 시 기기 내 공식 `SenseVoice 2024-07-17` 모델로 자동 전환
"""

from __future__ import annotations

import hashlib
import logging
import tarfile
import threading
from pathlib import Path
from typing import Any

import httpx

log = logging.getLogger("fingerbell.stt_models")

LOCAL_STT_MODEL_ID = "sense-voice-int8-2024-07-17"
DEFAULT_STT_MODELS_DIR = Path(__file__).resolve().parents[1] / "data" / "stt_models" / "sense-voice-2024"

# 주의: 2025-09-09 패키지는 광둥어 파인튜닝(WSYue-ASR)이므로 반드시 공식 FunAudioLLM 2024-07-17 버전을 사용합니다.
SENSEVOICE_2024_TAR_URL = (
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/"
    "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17.tar.bz2"
)
SILERO_VAD_URL = (
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.int8.onnx"
)

ALLOWED_MODEL_FILES: tuple[str, ...] = (
    "silero_vad.int8.onnx",
    "model.int8.onnx",
    "tokens.txt",
)

_DOWNLOAD_LOCK = threading.Lock()
_SHA_CACHE: dict[tuple[str, int, int], str] = {}


def _file_sha256(path: Path) -> str:
    st = path.stat()
    key = (str(path), st.st_size, st.st_mtime_ns)
    cached = _SHA_CACHE.get(key)
    if cached is not None:
        return cached
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    digest = h.hexdigest()
    _SHA_CACHE[key] = digest
    return digest


def resolve_model_file(filename: str, models_dir: Path | None = None) -> Path | None:
    """허용된 온디바이스 VAD·대체 STT 모델 파일 경로만 안전하게 반환합니다(경로 이탈 차단)."""
    clean = (filename or "").strip()
    if clean not in ALLOWED_MODEL_FILES:
        return None
    root = (models_dir or DEFAULT_STT_MODELS_DIR).resolve()
    target = (root / clean).resolve()
    if target.parent != root or not target.is_file():
        return None
    return target


def ensure_local_stt_models(models_dir: Path | None = None, *, allow_download: bool = False) -> Path:
    """필요 시 `silero_vad.int8.onnx`와 공식 `SenseVoice 2024-07-17` 대체 모델 파일을 캐시합니다."""
    root = models_dir or DEFAULT_STT_MODELS_DIR
    if all((root / name).is_file() for name in ALLOWED_MODEL_FILES):
        return root
    if not allow_download:
        return root
    with _DOWNLOAD_LOCK:
        root.mkdir(parents=True, exist_ok=True)
        vad_path = root / "silero_vad.int8.onnx"
        if not vad_path.is_file():
            log.info("Downloading silero_vad.int8.onnx into %s", root)
            tmp = root / "silero_vad.int8.onnx.part"
            with httpx.stream("GET", SILERO_VAD_URL, follow_redirects=True, timeout=60.0) as resp:
                resp.raise_for_status()
                with tmp.open("wb") as f:
                    for chunk in resp.iter_bytes(256 * 1024):
                        f.write(chunk)
            tmp.replace(vad_path)

        needed = ("model.int8.onnx", "tokens.txt")
        if not all((root / name).is_file() for name in needed):
            log.info("Downloading official SenseVoice 2024-07-17 archive into %s", root)
            tar_path = root / "sensevoice_2024.tar.bz2.part"
            try:
                with httpx.stream("GET", SENSEVOICE_2024_TAR_URL, follow_redirects=True, timeout=300.0) as resp:
                    resp.raise_for_status()
                    with tar_path.open("wb") as f:
                        for chunk in resp.iter_bytes(256 * 1024):
                            f.write(chunk)
                with tarfile.open(tar_path, "r:bz2") as tf:
                    for member in tf.getmembers():
                        name = Path(member.name).name
                        if name in needed and member.isfile():
                            extracted = tf.extractfile(member)
                            if extracted is not None:
                                out = root / f"{name}.part"
                                with out.open("wb") as f:
                                    while True:
                                        buf = extracted.read(512 * 1024)
                                        if not buf:
                                            break
                                        f.write(buf)
                                out.replace(root / name)
            finally:
                tar_path.unlink(missing_ok=True)
    return root


def build_stt_model_manifest(models_dir: Path | None = None) -> dict[str, Any]:
    """휴대폰 로컬 VAD·대체 STT 모델 매니페스트를 생성합니다."""
    root = models_dir or DEFAULT_STT_MODELS_DIR
    files: list[dict[str, Any]] = []
    present: set[str] = set()
    for name in ALLOWED_MODEL_FILES:
        path = root / name
        if path.is_file():
            present.add(name)
            files.append(
                {
                    "name": name,
                    "size": path.stat().st_size,
                    "sha256": _file_sha256(path),
                    "path": f"/api/v1/stt/models/files/{name}",
                }
            )
    vad_ready = "silero_vad.int8.onnx" in present
    fallback_ready = "model.int8.onnx" in present and "tokens.txt" in present
    return {
        "model_id": LOCAL_STT_MODEL_ID,
        "engine": "silero_vad_with_sense_voice_2024_fallback",
        "language": "ko",
        "ready": vad_ready and fallback_ready,
        "vad_ready": vad_ready,
        "fallback_ready": fallback_ready,
        "files": files,
    }


__all__ = [
    "ALLOWED_MODEL_FILES",
    "DEFAULT_STT_MODELS_DIR",
    "LOCAL_STT_MODEL_ID",
    "build_stt_model_manifest",
    "ensure_local_stt_models",
    "resolve_model_file",
]
