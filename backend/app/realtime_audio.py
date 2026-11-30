"""실시간 통화 음성 WebSocket(`/api/v1/calls/{call_id}/audio/stream`) 스트림 세션 실행기.

- 연속 PCM16LE 바이트를 `RealtimeAudioSegmenter`로 분할해 `openai/whisper-large-v3-turbo`로 전사합니다.
- 말하는 중에는 부분 자막(`partial=True`)과 규칙+RAG 초고속 위험 경고를 즉시 브로드캐스트합니다.
- 발화 완료 시 확정 자막(`partial=False`)을 먼저 내보내고, LLM+RAG 정밀 판정을 비동기로 보강합니다.
- 통화 종료 또는 연결 해제 시 메모리 내 모든 오디오 버퍼를 즉시 비워 원문을 남기지 않습니다(기획서 5.1).
"""

from __future__ import annotations

import asyncio
import base64
import json
import logging
from collections import deque
from typing import TYPE_CHECKING, Any

from fastapi import WebSocket, WebSocketDisconnect

from .audio_vad import (
    MAX_WS_AUDIO_CHUNK_BYTES,
    RealtimeAudioSegmenter,
    VadSegment,
    pcm16_rms,
    pcm16_to_wav_bytes,
)

if TYPE_CHECKING:
    from sqlalchemy.orm import sessionmaker

    from .config import Settings
    from .domain.fds import FdsEngine
    from .events import EventHub
    from .integrations import Gateways

log = logging.getLogger("fingerbell.realtime_audio")


async def run_call_audio_stream(
    ws: WebSocket,
    call_id: str,
    *,
    sessions: sessionmaker,
    settings: Settings,
    fds: FdsEngine,
    gateways: Gateways,
    hub: EventHub,
    client_id: str | None = None,
    sample_rate: int | None = None,
    channels: int = 1,
) -> None:
    """WebSocket(`/api/v1/calls/{call_id}/audio/stream`) 실시간 음성 분석 세션 실행기."""
    from .service import DomainError, FamilyService

    await ws.accept()
    raw_origin = client_id or ws.headers.get("x-fingerbell-client") or ""
    origin = raw_origin.strip()[:40] or None

    async def safe_send(payload: dict[str, Any]) -> None:
        try:
            await ws.send_json(payload)
        except Exception:
            pass

    def _prepare() -> dict[str, Any]:
        with sessions() as s:
            svc = FamilyService(s, settings, fds, gateways, hub, origin=origin)
            result = svc.prepare_call_audio_stream(call_id)
            svc.commit()
            return result

    try:
        prep = await asyncio.to_thread(_prepare)
    except DomainError as exc:
        await safe_send({"type": "error", "code": exc.code, "message": exc.message})
        await ws.close(code=1008 if exc.status == 404 else 1000)
        return

    resolved_call_id: str = prep["call_id"]
    if not prep.get("analyzed"):
        await safe_send({"type": "ignored", "call_id": resolved_call_id, "analyzed": False})
        await ws.close(code=1000)
        return

    segmenter = RealtimeAudioSegmenter(
        sample_rate=sample_rate or settings.stt_stream_sample_rate,
        channels=channels,
        partial_interval_ms=settings.stt_stream_partial_interval_ms,
        min_speech_ms=settings.stt_stream_min_speech_ms,
        silence_ms=settings.stt_stream_silence_ms,
        max_utterance_ms=settings.stt_stream_max_utterance_ms,
        vad_rms_threshold=settings.stt_stream_vad_rms_threshold,
    )

    await safe_send(
        {
            "type": "ready",
            "call_id": resolved_call_id,
            "stt_model": settings.stt_model,
            "sample_rate": segmenter.sample_rate,
            "channels": segmenter.channels,
            "mode": "realtime",
        }
    )

    final_queue: deque[VadSegment] = deque()
    latest_partial: VadSegment | None = None
    work_event = asyncio.Event()
    last_partial_state: dict[str, tuple[int, str]] = {}
    llm_tasks: set[asyncio.Task[None]] = set()
    llm_lock = asyncio.Lock()
    muted = False
    stopping = False
    aborted = False

    def _transcribe_wav(wav_bytes: bytes):
        b64 = base64.b64encode(wav_bytes).decode("ascii")
        return gateways.stt.transcribe(b64, "wav")

    def _record_empty_stt(stt_rec) -> None:
        with sessions() as s:
            svc = FamilyService(s, settings, fds, gateways, hub, origin=origin)
            svc.record_stt_integration(stt_rec)
            svc.commit()

    def _process_caption(text: str, utterance_id: str, is_final: bool, stt_rec) -> dict[str, Any]:
        with sessions() as s:
            svc = FamilyService(s, settings, fds, gateways, hub, origin=origin)
            result = svc.process_call_stream_caption(
                resolved_call_id,
                text=text,
                utterance_id=utterance_id,
                is_final=is_final,
                stt_rec=stt_rec,
            )
            svc.commit()
            return result

    def _refine_llm(rolling_text: str, utterance_id: str) -> dict[str, Any]:
        with sessions() as s:
            svc = FamilyService(s, settings, fds, gateways, hub, origin=origin)
            result = svc.refine_call_stream_with_llm(
                resolved_call_id,
                rolling_text=rolling_text,
                utterance_id=utterance_id,
            )
            svc.commit()
            return result

    async def _run_llm_refine(rolling_text: str, utterance_id: str) -> None:
        try:
            async with llm_lock:
                if aborted:
                    return
                res = await asyncio.to_thread(_refine_llm, rolling_text, utterance_id)
            if not aborted and res.get("status") == "refined":
                await safe_send(
                    {
                        "type": "verdict",
                        "call_id": resolved_call_id,
                        "utterance_id": utterance_id,
                        "level": res["level"],
                    }
                )
        except Exception:
            log.exception("realtime call llm refinement failed")

    def _enqueue_segments(segments: list[VadSegment]) -> None:
        nonlocal latest_partial
        for seg in segments:
            if seg.is_final:
                if latest_partial is not None and latest_partial.utterance_id == seg.utterance_id:
                    latest_partial = None
                final_queue.append(seg)
            else:
                latest_partial = seg
        if final_queue or latest_partial is not None:
            work_event.set()

    async def _stt_worker() -> None:
        nonlocal latest_partial, aborted
        while True:
            if aborted:
                break
            if not final_queue and latest_partial is None:
                if stopping:
                    break
                work_event.clear()
                await work_event.wait()
                continue

            if final_queue:
                seg = final_queue.popleft()
                if latest_partial is not None and latest_partial.utterance_id == seg.utterance_id:
                    latest_partial = None
            else:
                if stopping:
                    latest_partial = None
                    continue
                seg = latest_partial
                latest_partial = None
                assert seg is not None

            try:
                prev = last_partial_state.get(seg.utterance_id)
                if seg.is_final and prev is not None and prev[0] == len(seg.wav_bytes) and prev[1]:
                    text, stt_rec = prev[1], None
                else:
                    text, stt_rec = await asyncio.to_thread(_transcribe_wav, seg.wav_bytes)

                if aborted:
                    break

                clean_text = (text or "").strip()
                if seg.is_final:
                    last_partial_state.pop(seg.utterance_id, None)
                    if not clean_text:
                        if stt_rec is not None:
                            await asyncio.to_thread(_record_empty_stt, stt_rec)
                        continue
                    res = await asyncio.to_thread(_process_caption, clean_text, seg.utterance_id, True, stt_rec)
                else:
                    if not clean_text:
                        continue
                    if prev is not None and prev[1] == clean_text:
                        last_partial_state[seg.utterance_id] = (len(seg.wav_bytes), clean_text)
                        continue
                    last_partial_state[seg.utterance_id] = (len(seg.wav_bytes), clean_text)
                    res = await asyncio.to_thread(_process_caption, clean_text, seg.utterance_id, False, stt_rec)

                if res.get("status") in ("ended", "ignored"):
                    aborted = True
                    await safe_send({"type": res["status"], "call_id": resolved_call_id})
                    break

                if res.get("status") == "analyzed":
                    await safe_send(
                        {
                            "type": "transcript",
                            "call_id": resolved_call_id,
                            "utterance_id": seg.utterance_id,
                            "partial": not seg.is_final,
                            "level": res["level"],
                        }
                    )
                    if res.get("needs_llm") and res.get("rolling_text"):
                        task = asyncio.create_task(_run_llm_refine(res["rolling_text"], seg.utterance_id))
                        llm_tasks.add(task)
                        task.add_done_callback(llm_tasks.discard)
            except Exception:
                log.exception("realtime call stt worker error")

    worker_task = asyncio.create_task(_stt_worker())

    try:
        while not aborted:
            message = await ws.receive()
            if message.get("type") == "websocket.disconnect":
                aborted = True
                break

            raw_bytes = message.get("bytes")
            if raw_bytes is not None:
                if muted or not raw_bytes:
                    continue
                if len(raw_bytes) > MAX_WS_AUDIO_CHUNK_BYTES:
                    raw_bytes = raw_bytes[:MAX_WS_AUDIO_CHUNK_BYTES]
                segs = segmenter.feed(raw_bytes)
                if segs:
                    _enqueue_segments(segs)
                continue

            raw_text = message.get("text")
            if not raw_text:
                continue
            trimmed = raw_text.strip()
            if trimmed == "ping":
                await safe_send({"type": "pong"})
                continue
            try:
                ctrl = json.loads(trimmed)
            except Exception:
                continue
            if not isinstance(ctrl, dict):
                continue

            ctrl_type = ctrl.get("type")
            if ctrl_type == "ping":
                await safe_send({"type": "pong"})
            elif ctrl_type == "mute":
                next_muted = bool(ctrl.get("muted"))
                if next_muted and not muted:
                    flushed = segmenter.flush()
                    if flushed is not None:
                        _enqueue_segments([flushed])
                muted = next_muted
            elif ctrl_type == "flush":
                flushed = segmenter.flush()
                if flushed is not None:
                    _enqueue_segments([flushed])
            elif ctrl_type == "stop":
                flushed = segmenter.flush()
                if flushed is not None:
                    _enqueue_segments([flushed])
                stopping = True
                work_event.set()
                try:
                    await asyncio.wait_for(worker_task, timeout=8.0)
                except asyncio.TimeoutError:
                    pass
                if llm_tasks:
                    try:
                        await asyncio.wait_for(asyncio.gather(*list(llm_tasks), return_exceptions=True), timeout=6.0)
                    except asyncio.TimeoutError:
                        pass
                await safe_send({"type": "stopped", "call_id": resolved_call_id})
                await ws.close(code=1000)
                return
    except WebSocketDisconnect:
        aborted = True
    finally:
        segmenter.clear()
        last_partial_state.clear()
        final_queue.clear()
        latest_partial = None
        stopping = True
        work_event.set()
        if not worker_task.done():
            aborted = True
            worker_task.cancel()
            try:
                await worker_task
            except (asyncio.CancelledError, Exception):
                pass
        for t in list(llm_tasks):
            if not t.done():
                t.cancel()
        if llm_tasks:
            await asyncio.gather(*list(llm_tasks), return_exceptions=True)


__all__ = [
    "MAX_WS_AUDIO_CHUNK_BYTES",
    "RealtimeAudioSegmenter",
    "VadSegment",
    "pcm16_rms",
    "pcm16_to_wav_bytes",
    "run_call_audio_stream",
]
