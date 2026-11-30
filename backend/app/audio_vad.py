"""메모리 전용 16kHz PCM16LE 적응형 VAD 세그멘터 및 인메모리 WAV 인코더.

- 디스크 임시 파일을 쓰지 않고 20ms 프레임 단위로 음성 활동(VAD)을 감지합니다.
- 발화 시작 직전 300ms 프리롤(pre-roll)을 유지해 첫 음절 잘림을 방지합니다.
- 말하는 중 주기적으로 부분(partial) WAV를, 침묵·최대 길이 도달 시 확정(final) WAV를 내보냅니다.
"""

from __future__ import annotations

import struct
from collections import deque
from dataclasses import dataclass

import numpy as np

MIN_SAMPLE_RATE = 8000
MAX_SAMPLE_RATE = 48000
MAX_WS_AUDIO_CHUNK_BYTES = 262_144  # 256 KiB per WS binary frame


def pcm16_to_wav_bytes(pcm_bytes: bytes, sample_rate: int = 16000, channels: int = 1) -> bytes:
    """Raw 16-bit little-endian PCM 바이트에 44바이트 RIFF/WAV 헤더를 메모리에서 즉시 붙입니다."""
    sr = max(MIN_SAMPLE_RATE, min(MAX_SAMPLE_RATE, int(sample_rate)))
    ch = 2 if int(channels) == 2 else 1
    bits_per_sample = 16
    block_align = ch * (bits_per_sample // 8)
    byte_rate = sr * block_align
    usable = len(pcm_bytes) - (len(pcm_bytes) % block_align)
    data = pcm_bytes[:usable]
    data_size = len(data)
    header = struct.pack(
        "<4sI4s4sIHHIIHH4sI",
        b"RIFF",
        36 + data_size,
        b"WAVE",
        b"fmt ",
        16,
        1,  # PCM
        ch,
        sr,
        byte_rate,
        block_align,
        bits_per_sample,
        b"data",
        data_size,
    )
    return header + data


def pcm16_rms(pcm_bytes: bytes) -> float:
    """16-bit signed little-endian PCM 조각의 정규화 RMS 에너지(0.0~1.0)를 계산합니다."""
    usable = len(pcm_bytes) - (len(pcm_bytes) % 2)
    if usable <= 0:
        return 0.0
    samples = np.frombuffer(pcm_bytes[:usable], dtype="<i2").astype(np.float32) / 32768.0
    if samples.size == 0:
        return 0.0
    return float(np.sqrt(np.mean(samples * samples)))


@dataclass(frozen=True)
class VadSegment:
    """실시간 스트림에서 잘라낸 STT 입력 단위(부분 스냅샷 또는 확정 발화)."""

    utterance_id: str
    wav_bytes: bytes
    is_final: bool
    duration_ms: int


class RealtimeAudioSegmenter:
    """연속 PCM16LE 오디오 스트림을 적응형 에너지 VAD로 부분/확정 발화 WAV로 분할합니다."""

    def __init__(
        self,
        *,
        sample_rate: int = 16000,
        channels: int = 1,
        frame_ms: int = 20,
        pre_roll_ms: int = 300,
        partial_interval_ms: int = 1000,
        min_speech_ms: int = 450,
        silence_ms: int = 550,
        max_utterance_ms: int = 5500,
        vad_rms_threshold: float = 0.012,
    ) -> None:
        self.sample_rate = max(MIN_SAMPLE_RATE, min(MAX_SAMPLE_RATE, int(sample_rate)))
        self.channels = 2 if int(channels) == 2 else 1
        self.frame_ms = max(10, min(50, int(frame_ms)))
        self.pre_roll_ms = max(100, int(pre_roll_ms))
        self.partial_interval_ms = max(300, int(partial_interval_ms))
        self.min_speech_ms = max(160, int(min_speech_ms))
        self.silence_ms = max(200, int(silence_ms))
        self.max_utterance_ms = max(self.partial_interval_ms + 500, int(max_utterance_ms))
        self.vad_rms_threshold = max(0.002, float(vad_rms_threshold))

        self.bytes_per_sample = 2 * self.channels
        self.frame_bytes = (self.sample_rate * self.frame_ms // 1000) * self.bytes_per_sample
        self._pre_roll_frames = max(1, self.pre_roll_ms // self.frame_ms)
        self._overlap_frames = max(1, 240 // self.frame_ms)
        self._trailing_pad_bytes = (self.sample_rate * 160 // 1000) * self.bytes_per_sample

        self._carry = bytearray()
        self._pre_roll: deque[bytes] = deque(maxlen=self._pre_roll_frames)
        self._utterance = bytearray()
        self._in_speech = False
        self._speech_ms = 0
        self._utterance_ms = 0
        self._silence_ms = 0
        self._ms_since_last_partial = 0
        self._onset_frames = 0
        self._noise_floor = self.vad_rms_threshold * 0.4
        self._utterance_seq = 0
        self._current_utterance_id = ""

    @property
    def in_speech(self) -> bool:
        return self._in_speech

    def feed(self, pcm_chunk: bytes) -> list[VadSegment]:
        """임의 크기의 PCM16LE 바이트를 받아 준비된 부분·확정 발화 목록을 돌려줍니다."""
        if not pcm_chunk:
            return []
        self._carry.extend(pcm_chunk)
        segments: list[VadSegment] = []
        fb = self.frame_bytes
        offset = 0
        total = len(self._carry)
        while offset + fb <= total:
            frame = bytes(self._carry[offset : offset + fb])
            offset += fb
            seg = self._process_frame(frame)
            if seg is not None:
                segments.append(seg)
        if offset > 0:
            del self._carry[:offset]
        return segments

    def flush(self) -> VadSegment | None:
        """진행 중인 발화가 충분한 음성 길이를 가지면 확정 세그먼트로 내보내고 버퍼를 비웁니다."""
        seg: VadSegment | None = None
        if self._in_speech and self._speech_ms >= self.min_speech_ms and self._utterance:
            wav = pcm16_to_wav_bytes(bytes(self._utterance), self.sample_rate, self.channels)
            seg = VadSegment(
                utterance_id=self._current_utterance_id,
                wav_bytes=wav,
                is_final=True,
                duration_ms=self._utterance_ms,
            )
        self.clear()
        return seg

    def clear(self) -> None:
        """모든 메모리 내 오디오 버퍼를 즉시 삭제합니다."""
        self._carry.clear()
        self._pre_roll.clear()
        self._utterance.clear()
        self._in_speech = False
        self._speech_ms = 0
        self._utterance_ms = 0
        self._silence_ms = 0
        self._ms_since_last_partial = 0
        self._onset_frames = 0
        self._current_utterance_id = ""

    def _reset_utterance(self, *, keep_overlap: bool) -> None:
        overlap_frames: list[bytes] = []
        if keep_overlap and self._utterance:
            fb = self.frame_bytes
            tail_bytes = self._overlap_frames * fb
            tail = bytes(self._utterance[-tail_bytes:])
            for i in range(0, len(tail) - (len(tail) % fb), fb):
                overlap_frames.append(tail[i : i + fb])
        self._utterance.clear()
        self._pre_roll.clear()
        for f in overlap_frames:
            self._pre_roll.append(f)
        self._in_speech = False
        self._speech_ms = 0
        self._utterance_ms = 0
        self._silence_ms = 0
        self._ms_since_last_partial = 0
        self._onset_frames = 0
        self._current_utterance_id = ""

    def _finalize_current(self, *, trim_trailing_silence: bool, keep_overlap: bool) -> VadSegment | None:
        seg: VadSegment | None = None
        if self._speech_ms >= self.min_speech_ms and self._utterance:
            pcm = bytes(self._utterance)
            if trim_trailing_silence and self._silence_ms > 180:
                excess_ms = self._silence_ms - 160
                trim_bytes = (self.sample_rate * excess_ms // 1000) * self.bytes_per_sample
                if 0 < trim_bytes < len(pcm) - self._trailing_pad_bytes:
                    pcm = pcm[:-trim_bytes]
            wav = pcm16_to_wav_bytes(pcm, self.sample_rate, self.channels)
            seg = VadSegment(
                utterance_id=self._current_utterance_id,
                wav_bytes=wav,
                is_final=True,
                duration_ms=self._utterance_ms,
            )
        self._reset_utterance(keep_overlap=keep_overlap)
        return seg

    def _process_frame(self, frame: bytes) -> VadSegment | None:
        rms = pcm16_rms(frame)
        onset_threshold = max(self.vad_rms_threshold, self._noise_floor * 2.4)
        sustain_threshold = max(self.vad_rms_threshold * 0.72, self._noise_floor * 1.7)
        is_voiced = rms >= (sustain_threshold if self._in_speech else onset_threshold)

        if not self._in_speech:
            if is_voiced:
                self._onset_frames += 1
                if self._onset_frames >= 2:
                    self._utterance_seq += 1
                    self._current_utterance_id = f"utt-{self._utterance_seq}"
                    self._utterance.clear()
                    for pre in self._pre_roll:
                        self._utterance.extend(pre)
                    self._utterance.extend(frame)
                    self._pre_roll.clear()
                    self._in_speech = True
                    self._speech_ms = self.frame_ms * 2
                    self._utterance_ms = self.frame_ms * 2
                    self._silence_ms = 0
                    self._ms_since_last_partial = self.frame_ms * 2
                else:
                    self._pre_roll.append(frame)
            else:
                self._onset_frames = 0
                self._noise_floor = min(
                    self.vad_rms_threshold * 2.5,
                    max(0.001, self._noise_floor * 0.95 + rms * 0.05),
                )
                self._pre_roll.append(frame)
            return None

        self._utterance.extend(frame)
        self._utterance_ms += self.frame_ms
        self._ms_since_last_partial += self.frame_ms

        if is_voiced:
            self._speech_ms += self.frame_ms
            self._silence_ms = 0
        else:
            self._silence_ms += self.frame_ms
            if self._silence_ms >= 200:
                self._noise_floor = min(
                    self.vad_rms_threshold * 2.5,
                    max(0.001, self._noise_floor * 0.98 + rms * 0.02),
                )

        if self._silence_ms >= self.silence_ms:
            return self._finalize_current(trim_trailing_silence=True, keep_overlap=False)

        soft_split_ms = max(self.min_speech_ms + 1000, self.max_utterance_ms - 1200)
        if self._utterance_ms >= self.max_utterance_ms or (
            self._utterance_ms >= soft_split_ms and self._silence_ms >= 220
        ):
            return self._finalize_current(trim_trailing_silence=False, keep_overlap=True)

        if self._speech_ms >= self.min_speech_ms and self._ms_since_last_partial >= self.partial_interval_ms:
            self._ms_since_last_partial = 0
            wav = pcm16_to_wav_bytes(bytes(self._utterance), self.sample_rate, self.channels)
            return VadSegment(
                utterance_id=self._current_utterance_id,
                wav_bytes=wav,
                is_final=False,
                duration_ms=self._utterance_ms,
            )

        return None


__all__ = [
    "MAX_SAMPLE_RATE",
    "MAX_WS_AUDIO_CHUNK_BYTES",
    "MIN_SAMPLE_RATE",
    "RealtimeAudioSegmenter",
    "VadSegment",
    "pcm16_rms",
    "pcm16_to_wav_bytes",
]
