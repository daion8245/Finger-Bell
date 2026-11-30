package kr.fingersnap.fingerbell

import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.lang.reflect.Method
import java.lang.reflect.Proxy
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean

/**
 * WebRTC 통화 중 마이크 충돌 없이 원격 상대 음성(playback)과 로컬 마이크 음성(record)을
 * 16kHz 모노 PCM16LE(64ms = 2048바이트)로 직접 추출해 온디바이스 STT 엔진에 공급합니다.
 *
 * `flutter_webrtc`의 내부 `io.github.webrtc-sdk` 의존성이 `implementation` 범위이므로
 * 컴파일 타임 의존성 없이 런타임 리플렉션 프록시로 콜백 어댑터에 안전하게 연결합니다.
 */
class WebRtcAudioTap(
    private val context: Context,
    messenger: BinaryMessenger,
) : EventChannel.StreamHandler, MethodChannel.MethodCallHandler {

    private val mainHandler = Handler(Looper.getMainLooper())
    private val methodChannel = MethodChannel(messenger, CTRL_CHANNEL_NAME)
    private val eventChannel = EventChannel(messenger, STREAM_CHANNEL_NAME)

    @Volatile private var eventSink: EventChannel.EventSink? = null
    private val running = AtomicBoolean(false)
    private val muted = AtomicBoolean(false)
    private val receivedWebRtcRecord = AtomicBoolean(false)
    private val loggedFirstRemote = AtomicBoolean(false)
    private val loggedFirstLocal = AtomicBoolean(false)

    @Volatile private var includeRemote = true
    @Volatile private var includeLocal = true
    private var recordAttachment: AdapterAttachment? = null
    private var playbackAttachment: AdapterAttachment? = null
    private var attachAttempts = 0
    @Volatile private var audioSamplesAccessors: AudioSamplesAccessors? = null

    private val remoteBatcher = PcmFrameBatcher(TARGET_CHUNK_BYTES)
    private val localBatcher = PcmFrameBatcher(TARGET_CHUNK_BYTES)
    @Volatile private var fallbackRecord: AudioRecord? = null
    @Volatile private var fallbackThread: Thread? = null

    private data class AdapterAttachment(
        val adapter: Any,
        val removeMethod: Method,
        val proxy: Any,
    )

    private data class AudioSamplesAccessors(
        val getAudioFormat: Method,
        val getSampleRate: Method,
        val getChannelCount: Method,
        val getData: Method,
    )

    private val attachRetryRunnable = object : Runnable {
        override fun run() {
            if (!running.get()) return
            tryAttachWebRtcCallbacks()
            attachAttempts += 1
            if ((recordAttachment == null || playbackAttachment == null) && attachAttempts < MAX_ATTACH_ATTEMPTS) {
                mainHandler.postDelayed(this, ATTACH_RETRY_MS)
            } else if (!receivedWebRtcRecord.get() && includeLocal && running.get()) {
                startStandaloneMicFallbackIfNeeded()
            }
        }
    }

    private val fallbackCheckRunnable = Runnable {
        if (running.get() && includeLocal && !receivedWebRtcRecord.get()) {
            startStandaloneMicFallbackIfNeeded()
        }
    }

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> {
                includeRemote = call.argument<Boolean>("includeRemote") ?: true
                includeLocal = call.argument<Boolean>("includeLocal") ?: true
                muted.set(call.argument<Boolean>("muted") ?: false)
                startTap()
                result.success(true)
            }
            "setMuted" -> {
                val next = call.argument<Boolean>("muted") ?: false
                muted.set(next)
                if (next) localBatcher.clear()
                result.success(true)
            }
            "stop" -> {
                stopTap()
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun startTap() {
        stopTap()
        running.set(true)
        receivedWebRtcRecord.set(false)
        loggedFirstRemote.set(false)
        loggedFirstLocal.set(false)
        attachAttempts = 0
        remoteBatcher.clear()
        localBatcher.clear()
        tryAttachWebRtcCallbacks()
        if (recordAttachment == null || playbackAttachment == null) {
            mainHandler.postDelayed(attachRetryRunnable, ATTACH_RETRY_MS)
        }
        mainHandler.postDelayed(fallbackCheckRunnable, FALLBACK_DELAY_MS)
    }

    private fun stopTap() {
        running.set(false)
        mainHandler.removeCallbacks(attachRetryRunnable)
        mainHandler.removeCallbacks(fallbackCheckRunnable)
        stopStandaloneMicFallback()

        detachAttachment(recordAttachment)
        recordAttachment = null
        detachAttachment(playbackAttachment)
        playbackAttachment = null

        remoteBatcher.clear()
        localBatcher.clear()
    }

    private fun detachAttachment(attachment: AdapterAttachment?) {
        if (attachment == null) return
        try {
            attachment.removeMethod.invoke(attachment.adapter, attachment.proxy)
        } catch (_: Exception) {
        }
    }

    fun dispose() {
        stopTap()
        eventSink = null
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
    }

    private fun tryAttachWebRtcCallbacks() {
        try {
            val pluginClass = Class.forName("com.cloudwebrtc.webrtc.FlutterWebRTCPlugin")
            val plugin = pluginClass.getField("sharedSingleton").get(null) ?: return
            val handlerField = pluginClass.getDeclaredField("methodCallHandler")
            handlerField.isAccessible = true
            val handler = handlerField.get(plugin) ?: return

            if (recordAttachment == null) {
                recordAttachment = attachAdapter(
                    handler = handler,
                    fieldName = "recordSamplesReadyCallbackAdapter",
                    callbackMethodName = "onWebRtcAudioRecordSamplesReady",
                    source = "local",
                )
                if (recordAttachment != null) {
                    Log.i(TAG, "Attached WebRTC record audio tap")
                }
            }
            if (playbackAttachment == null) {
                playbackAttachment = attachAdapter(
                    handler = handler,
                    fieldName = "playbackSamplesReadyCallbackAdapter",
                    callbackMethodName = "onWebRtcAudioTrackSamplesReady",
                    source = "remote",
                )
                if (playbackAttachment != null) {
                    Log.i(TAG, "Attached WebRTC playback audio tap")
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "WebRTC audio tap attach deferred: ${e.message}")
        }
    }

    private fun attachAdapter(
        handler: Any,
        fieldName: String,
        callbackMethodName: String,
        source: String,
    ): AdapterAttachment? {
        val adapter = handler.javaClass.getField(fieldName).get(handler) ?: return null
        val addMethod = adapter.javaClass.methods.firstOrNull {
            it.name == "addCallback" && it.parameterTypes.size == 1
        } ?: return null
        val removeMethod = adapter.javaClass.methods.firstOrNull {
            it.name == "removeCallback" && it.parameterTypes.size == 1
        } ?: return null
        val callbackInterface = addMethod.parameterTypes[0]
        val batcher = if (source == "local") localBatcher else remoteBatcher

        val proxy = Proxy.newProxyInstance(
            callbackInterface.classLoader,
            arrayOf(callbackInterface),
        ) { proxyObj, method, args ->
            when (method.name) {
                "equals" -> proxyObj === args?.firstOrNull()
                "hashCode" -> System.identityHashCode(proxyObj)
                "toString" -> "WebRtcAudioTap($source)"
                callbackMethodName -> {
                    val samples = args?.firstOrNull()
                    if (samples != null) {
                        onWebRtcAudioSamples(source, samples, batcher)
                    }
                    null
                }
                else -> null
            }
        }
        addMethod.invoke(adapter, proxy)
        return AdapterAttachment(adapter = adapter, removeMethod = removeMethod, proxy = proxy)
    }

    private fun resolveAccessors(samples: Any): AudioSamplesAccessors {
        audioSamplesAccessors?.let { return it }
        val cls = samples.javaClass
        val resolved = AudioSamplesAccessors(
            getAudioFormat = cls.getMethod("getAudioFormat"),
            getSampleRate = cls.getMethod("getSampleRate"),
            getChannelCount = cls.getMethod("getChannelCount"),
            getData = cls.getMethod("getData"),
        )
        audioSamplesAccessors = resolved
        return resolved
    }

    private fun onWebRtcAudioSamples(
        source: String,
        samples: Any,
        batcher: PcmFrameBatcher,
    ) {
        if (!running.get()) return
        if (source == "local") {
            if (!includeLocal) return
            receivedWebRtcRecord.set(true)
            if (muted.get()) {
                localBatcher.clear()
                return
            }
        } else if (!includeRemote) {
            return
        }

        val acc = try {
            resolveAccessors(samples)
        } catch (e: Exception) {
            Log.w(TAG, "AudioSamples accessor error ($source): ${e.message}")
            return
        }
        val audioFormat = (acc.getAudioFormat.invoke(samples) as? Int) ?: return
        val raw = (acc.getData.invoke(samples) as? ByteArray) ?: return
        if (raw.isEmpty()) return
        val sampleRate = (acc.getSampleRate.invoke(samples) as? Int) ?: TARGET_SAMPLE_RATE
        val channelCount = (acc.getChannelCount.invoke(samples) as? Int) ?: 1
        val flag = if (source == "local") loggedFirstLocal else loggedFirstRemote
        if (flag.compareAndSet(false, true)) {
            Log.i(
                TAG,
                "First $source WebRTC frame: rate=$sampleRate ch=$channelCount fmt=$audioFormat bytes=${raw.size} sink=${eventSink != null}",
            )
        }
        if (audioFormat != AudioFormat.ENCODING_PCM_16BIT) return

        val pcm16k = resampleTo16kMonoPcm16(
            pcmBytes = raw,
            sampleRate = sampleRate,
            channelCount = channelCount,
        )
        if (pcm16k.isEmpty()) return
        if (source == "local" && fallbackThread != null) {
            stopStandaloneMicFallback()
        }
        val readyChunks = batcher.append(pcm16k)
        if (readyChunks.isEmpty()) return
        mainHandler.post {
            val sink = eventSink ?: return@post
            if (!running.get()) return@post
            for (chunk in readyChunks) {
                sink.success(mapOf("source" to source, "pcm" to chunk))
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun startStandaloneMicFallbackIfNeeded() {
        if (!running.get() || fallbackThread != null) return
        if (ContextCompat.checkSelfPermission(context, android.Manifest.permission.RECORD_AUDIO)
            != PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        val minBuf = AudioRecord.getMinBufferSize(
            TARGET_SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuf <= 0) return
        val record = try {
            AudioRecord(
                MediaRecorder.AudioSource.VOICE_RECOGNITION,
                TARGET_SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                maxOf(minBuf * 2, TARGET_CHUNK_BYTES * 2),
            )
        } catch (e: Exception) {
            Log.w(TAG, "Standalone AudioRecord fallback unavailable: ${e.message}")
            return
        }
        if (record.state != AudioRecord.STATE_INITIALIZED) {
            record.release()
            return
        }
        try {
            record.startRecording()
        } catch (e: Exception) {
            Log.w(TAG, "Standalone AudioRecord start failed: ${e.message}")
            record.release()
            return
        }
        fallbackRecord = record
        Log.i(TAG, "Started standalone 16kHz AudioRecord fallback")
        val thread = Thread({
            val buf = ByteArray(TARGET_CHUNK_BYTES)
            while (running.get() && !receivedWebRtcRecord.get()) {
                val read = try {
                    record.read(buf, 0, buf.size)
                } catch (_: Exception) {
                    -1
                }
                if (read <= 0) break
                if (muted.get()) continue
                val copy = buf.copyOf(read)
                val readyChunks = localBatcher.append(copy)
                if (readyChunks.isNotEmpty()) {
                    mainHandler.post {
                        val sink = eventSink ?: return@post
                        if (!running.get()) return@post
                        for (chunk in readyChunks) {
                            sink.success(mapOf("source" to "local", "pcm" to chunk))
                        }
                    }
                }
            }
        }, "FingerBellLocalAudioFallback").apply {
            isDaemon = true
            start()
        }
        fallbackThread = thread
    }

    private fun stopStandaloneMicFallback() {
        val rec = fallbackRecord
        fallbackRecord = null
        fallbackThread = null
        if (rec != null) {
            try {
                if (rec.recordingState == AudioRecord.RECORDSTATE_RECORDING) {
                    rec.stop()
                }
            } catch (_: Exception) {
            }
            try {
                rec.release()
            } catch (_: Exception) {
            }
        }
    }

    private class PcmFrameBatcher(private val frameBytes: Int) {
        private val out = ByteArrayOutputStream(frameBytes * 2)

        @Synchronized
        fun append(bytes: ByteArray): List<ByteArray> {
            out.write(bytes)
            if (out.size() < frameBytes) return emptyList()
            val all = out.toByteArray()
            out.reset()
            val frames = ArrayList<ByteArray>(all.size / frameBytes)
            var offset = 0
            while (offset + frameBytes <= all.size) {
                frames.add(all.copyOfRange(offset, offset + frameBytes))
                offset += frameBytes
            }
            if (offset < all.size) {
                out.write(all, offset, all.size - offset)
            }
            return frames
        }

        @Synchronized
        fun clear() {
            out.reset()
        }
    }

    companion object {
        private const val TAG = "WebRtcAudioTap"
        private const val CTRL_CHANNEL_NAME = "kr.fingersnap.fingerbell/webrtc_audio_tap_ctrl"
        private const val STREAM_CHANNEL_NAME = "kr.fingersnap.fingerbell/webrtc_audio_tap"
        private const val TARGET_SAMPLE_RATE = 16000
        // 64ms @ 16kHz mono 16-bit = 1024 samples = 2048 bytes (exact 2x Silero VAD 512-sample window)
        private const val TARGET_CHUNK_BYTES = 2048
        private const val ATTACH_RETRY_MS = 120L
        private const val MAX_ATTACH_ATTEMPTS = 50
        private const val FALLBACK_DELAY_MS = 2200L

        internal fun resampleTo16kMonoPcm16(
            pcmBytes: ByteArray,
            sampleRate: Int,
            channelCount: Int,
        ): ByteArray {
            val ch = if (channelCount >= 2) 2 else 1
            val totalShorts = pcmBytes.size / 2
            val frameCount = totalShorts / ch
            if (frameCount <= 0) return ByteArray(0)

            val srcBuf = ByteBuffer.wrap(pcmBytes).order(ByteOrder.LITTLE_ENDIAN)
            val mono = ShortArray(frameCount)
            if (ch == 1) {
                for (i in 0 until frameCount) {
                    mono[i] = srcBuf.short
                }
            } else {
                for (i in 0 until frameCount) {
                    val l = srcBuf.short.toInt()
                    val r = srcBuf.short.toInt()
                    mono[i] = ((l + r) / 2).toShort()
                }
            }

            if (sampleRate == TARGET_SAMPLE_RATE || sampleRate <= 0) {
                val out = ByteBuffer.allocate(frameCount * 2).order(ByteOrder.LITTLE_ENDIAN)
                for (s in mono) out.putShort(s)
                return out.array()
            }

            // 48kHz -> 16kHz는 정확히 3:1 평균 데시메이션으로 안티앨리어싱 처리합니다.
            if (sampleRate == 48000) {
                val outLen = frameCount / 3
                if (outLen <= 0) return ByteArray(0)
                val out = ByteBuffer.allocate(outLen * 2).order(ByteOrder.LITTLE_ENDIAN)
                for (i in 0 until outLen) {
                    val base = i * 3
                    val avg = (mono[base].toInt() + mono[base + 1].toInt() + mono[base + 2].toInt()) / 3
                    out.putShort(avg.coerceIn(-32768, 32767).toShort())
                }
                return out.array()
            }

            // 기타 샘플레이트(44.1kHz, 32kHz, 24kHz, 8kHz 등)는 선형 보간으로 16kHz 변환합니다.
            val ratio = sampleRate.toDouble() / TARGET_SAMPLE_RATE.toDouble()
            val outLen = (frameCount / ratio).toInt().coerceAtLeast(1)
            val out = ByteBuffer.allocate(outLen * 2).order(ByteOrder.LITTLE_ENDIAN)
            for (i in 0 until outLen) {
                val srcPos = i * ratio
                val idx = srcPos.toInt().coerceIn(0, frameCount - 1)
                val nextIdx = (idx + 1).coerceAtMost(frameCount - 1)
                val frac = srcPos - idx
                val v = mono[idx] + (mono[nextIdx] - mono[idx]) * frac
                out.putShort(v.toInt().coerceIn(-32768, 32767).toShort())
            }
            return out.array()
        }
    }
}
