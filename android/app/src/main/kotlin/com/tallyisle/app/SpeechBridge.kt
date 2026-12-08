package com.tallyisle.app

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Android native speech & 16kHz mono WAV capture bridge (`com.tallyisle/speech`).
 *
 * - Native STT: `SpeechRecognizer` executed strictly on the main looper.
 * - Custom HTTP STT: `AudioRecord` (`16000Hz`, `CHANNEL_IN_MONO`, `ENCODING_PCM_16BIT`)
 *   producing a standard 44-byte RIFF/WAVE payload.
 */
class SpeechBridge(private val activity: Activity) {
    private var channel: MethodChannel? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    private var speechRecognizer: SpeechRecognizer? = null
    private var lastPartialText: String = ""
    private var sttActive = false
    private var recognizerReady = false
    private var speechBegun = false
    private var stopSafetyRunnable: Runnable? = null
    private val sessionGen = AtomicLong(0L)

    private var pendingPermissionContinuation: ((Boolean) -> Unit)? = null

    private val wavRecording = AtomicBoolean(false)
    private var wavThread: Thread? = null
    private var audioRecord: AudioRecord? = null
    private val wavPcmStream = ByteArrayOutputStream()
    private val wavLock = Any()

    fun attach(messenger: BinaryMessenger) {
        val mc = MethodChannel(messenger, CHANNEL_NAME)
        mc.setMethodCallHandler(::handleMethodCall)
        channel = mc
    }

    fun detach() {
        channel?.setMethodCallHandler(null)
        channel = null
        cancelSpeechInternal()
        cancelWavInternal()
    }

    fun shutdown() {
        detach()
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        @Suppress("UNUSED_PARAMETER") permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != REQUEST_RECORD_AUDIO) return false
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        val cont = pendingPermissionContinuation
        pendingPermissionContinuation = null
        cont?.invoke(granted)
        return true
    }

    private fun hasAudioPermission(): Boolean =
        activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED

    private fun hasAudioInputDevice(): Boolean {
        val am = activity.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return true
        return try {
            am.getDevices(AudioManager.GET_DEVICES_INPUTS).isNotEmpty()
        } catch (_: Throwable) {
            true
        }
    }

    private fun ensureAudioPermission(onResolved: (Boolean) -> Unit) {
        if (hasAudioPermission()) {
            onResolved(true)
            return
        }
        pendingPermissionContinuation?.invoke(false)
        pendingPermissionContinuation = onResolved
        activity.requestPermissions(
            arrayOf(Manifest.permission.RECORD_AUDIO),
            REQUEST_RECORD_AUDIO,
        )
    }

    private fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getCapability" -> {
                val available = SpeechRecognizer.isRecognitionAvailable(activity)
                val granted = hasAudioPermission()
                result.success(
                    mapOf(
                        "supported" to available,
                        "permissionGranted" to granted,
                        "offlineAvailable" to available,
                        "statusLabel" to when {
                            !available -> "当前系统未安装语音识别服务，可配置自定义语音接口"
                            granted -> "系统语音识别就绪"
                            else -> "需要授予麦克风权限"
                        },
                    ),
                )
            }
            "requestPermission" -> {
                ensureAudioPermission { granted ->
                    result.success(granted)
                }
            }
            "startListening" -> {
                val locale = call.argument<String>("locale")?.trim()
                    ?.takeIf { it.isNotEmpty() } ?: "zh-CN"
                startListening(locale, result)
            }
            "stopListening" -> {
                val expectedGen = sessionGen.get()
                mainHandler.post {
                    clearStopSafetyRunnableOnMain()
                    if (sttActive && expectedGen == sessionGen.get()) {
                        if (!recognizerReady) {
                            sttActive = false
                            val finalText = lastPartialText
                            lastPartialText = ""
                            destroyRecognizerOnMain()
                            channel?.invokeMethod("onSpeechFinal", mapOf("text" to finalText))
                        } else {
                            try {
                                speechRecognizer?.stopListening()
                            } catch (_: Throwable) {
                            }
                            val safetyTask = Runnable {
                                stopSafetyRunnable = null
                                if (sttActive && expectedGen == sessionGen.get()) {
                                    sttActive = false
                                    val fallbackText = lastPartialText
                                    lastPartialText = ""
                                    destroyRecognizerOnMain()
                                    channel?.invokeMethod(
                                        "onSpeechFinal",
                                        mapOf("text" to fallbackText),
                                    )
                                }
                            }
                            stopSafetyRunnable = safetyTask
                            mainHandler.postDelayed(safetyTask, STOP_SAFETY_TIMEOUT_MS)
                        }
                    }
                    result.success(null)
                }
            }
            "cancelListening" -> {
                cancelSpeechInternal()
                result.success(null)
            }
            "getWavCaptureCapability" -> {
                val minBuf = AudioRecord.getMinBufferSize(
                    SAMPLE_RATE_HZ,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                )
                val hasInput = hasAudioInputDevice()
                val supported = minBuf > 0 && hasInput
                val granted = supported && hasAudioPermission()
                result.success(
                    mapOf(
                        "supported" to supported,
                        "permissionGranted" to granted,
                        "statusLabel" to when {
                            !hasInput -> "未检测到可用的音频输入设备"
                            !supported -> "当前设备不支持 16kHz 麦克风录音"
                            granted -> "麦克风录音就绪"
                            else -> "需要授予麦克风权限"
                        },
                    ),
                )
            }
            "startWavRecording" -> startWavRecording(result)
            "stopWavRecording" -> stopWavRecording(result)
            "cancelWavRecording" -> {
                cancelWavInternal()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun startListening(locale: String, result: MethodChannel.Result) {
        if (!SpeechRecognizer.isRecognitionAvailable(activity)) {
            result.error(
                "UNSUPPORTED",
                "当前设备缺少系统语音识别服务，请在识别设置中切换自定义语音接口",
                null,
            )
            return
        }
        val myGen = sessionGen.incrementAndGet()
        ensureAudioPermission { granted ->
            if (myGen != sessionGen.get()) {
                result.success(false)
                return@ensureAudioPermission
            }
            if (!granted) {
                result.error("PERMISSION_DENIED", "未获得麦克风录音权限，请在系统设置中开启", null)
                return@ensureAudioPermission
            }
            mainHandler.post {
                if (myGen != sessionGen.get()) {
                    result.success(false)
                    return@post
                }
                cancelWavInternal(bumpGen = false)
                destroyRecognizerOnMain()
                lastPartialText = ""
                recognizerReady = false
                speechBegun = false
                try {
                    val recognizer = SpeechRecognizer.createSpeechRecognizer(activity)
                    speechRecognizer = recognizer
                    sttActive = true
                    recognizer.setRecognitionListener(object : RecognitionListener {
                        override fun onReadyForSpeech(params: Bundle?) {
                            if (!sttActive || myGen != sessionGen.get()) return
                            recognizerReady = true
                        }

                        override fun onBeginningOfSpeech() {
                            if (!sttActive || myGen != sessionGen.get()) return
                            recognizerReady = true
                            speechBegun = true
                        }

                        override fun onRmsChanged(rmsdB: Float) {}
                        override fun onBufferReceived(buffer: ByteArray?) {}
                        override fun onEndOfSpeech() {}
                        override fun onEvent(eventType: Int, params: Bundle?) {}

                        override fun onPartialResults(partialResults: Bundle?) {
                            if (!sttActive || myGen != sessionGen.get()) return
                            recognizerReady = true
                            speechBegun = true
                            val list = partialResults
                                ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                            val text = list?.firstOrNull()?.trim().orEmpty()
                            if (text.isNotEmpty()) {
                                lastPartialText = text
                                channel?.invokeMethod("onSpeechPartial", mapOf("text" to text))
                            }
                        }

                        override fun onResults(results: Bundle?) {
                            if (!sttActive || myGen != sessionGen.get()) return
                            sttActive = false
                            clearStopSafetyRunnableOnMain()
                            val list = results
                                ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                            val text = list?.firstOrNull()?.trim()
                                ?.takeIf { it.isNotEmpty() } ?: lastPartialText
                            lastPartialText = ""
                            channel?.invokeMethod("onSpeechFinal", mapOf("text" to text))
                            destroyRecognizerOnMain()
                        }

                        override fun onError(error: Int) {
                            if (!sttActive || myGen != sessionGen.get()) return
                            sttActive = false
                            clearStopSafetyRunnableOnMain()
                            val partial = lastPartialText
                            lastPartialText = ""
                            if ((error == SpeechRecognizer.ERROR_NO_MATCH ||
                                    error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT ||
                                    (error == SpeechRecognizer.ERROR_CLIENT && speechBegun)) &&
                                partial.isNotEmpty()
                            ) {
                                channel?.invokeMethod(
                                    "onSpeechFinal",
                                    mapOf("text" to partial),
                                )
                                destroyRecognizerOnMain()
                                return
                            }
                            val (code, message) = mapSpeechError(error)
                            channel?.invokeMethod(
                                "onSpeechError",
                                mapOf("code" to code, "message" to message),
                            )
                            destroyRecognizerOnMain()
                        }
                    })
                    val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                        putExtra(
                            RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                            RecognizerIntent.LANGUAGE_MODEL_FREE_FORM,
                        )
                        putExtra(RecognizerIntent.EXTRA_LANGUAGE, locale)
                        putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
                        putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
                    }
                    recognizer.startListening(intent)
                    result.success(true)
                } catch (sec: SecurityException) {
                    sttActive = false
                    destroyRecognizerOnMain()
                    result.error(
                        "PERMISSION_DENIED",
                        "系统语音服务权限受限，请在识别设置中切换自定义语音接口",
                        null,
                    )
                } catch (t: Throwable) {
                    sttActive = false
                    destroyRecognizerOnMain()
                    result.error(
                        "SPEECH_START_FAILED",
                        "无法启动系统语音服务：${t.message ?: "服务不可用"}",
                        null,
                    )
                }
            }
        }
    }

    private fun clearStopSafetyRunnableOnMain() {
        val pending = stopSafetyRunnable ?: return
        stopSafetyRunnable = null
        mainHandler.removeCallbacks(pending)
    }

    private fun cancelSpeechInternal(bumpGen: Boolean = true) {
        if (bumpGen) {
            sessionGen.incrementAndGet()
        }
        mainHandler.post {
            sttActive = false
            lastPartialText = ""
            destroyRecognizerOnMain()
        }
    }

    private fun destroyRecognizerOnMain() {
        clearStopSafetyRunnableOnMain()
        recognizerReady = false
        speechBegun = false
        val rec = speechRecognizer ?: return
        speechRecognizer = null
        try {
            rec.cancel()
        } catch (_: Throwable) {
        }
        try {
            rec.destroy()
        } catch (_: Throwable) {
        }
    }

    private fun startWavRecording(result: MethodChannel.Result) {
        val myGen = sessionGen.incrementAndGet()
        ensureAudioPermission { granted ->
            if (myGen != sessionGen.get()) {
                result.success(false)
                return@ensureAudioPermission
            }
            if (!granted) {
                result.error("PERMISSION_DENIED", "未获得麦克风录音权限，请在系统设置中开启", null)
                return@ensureAudioPermission
            }
            cancelSpeechInternal(bumpGen = false)
            cancelWavInternal(bumpGen = false)

            if (!hasAudioInputDevice()) {
                result.error("NO_DEVICE", "未检测到可用的音频输入设备", null)
                return@ensureAudioPermission
            }
            val minBuf = AudioRecord.getMinBufferSize(
                SAMPLE_RATE_HZ,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
            )
            if (minBuf <= 0) {
                result.error("UNSUPPORTED", "当前设备不支持 16kHz 音频采集", null)
                return@ensureAudioPermission
            }
            val bufferSize = maxOf(minBuf * 2, 6400)
            val recorder = try {
                AudioRecord(
                    MediaRecorder.AudioSource.MIC,
                    SAMPLE_RATE_HZ,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    bufferSize,
                )
            } catch (_: SecurityException) {
                result.error("PERMISSION_DENIED", "未获得麦克风录音权限", null)
                return@ensureAudioPermission
            } catch (e: Throwable) {
                result.error("AUDIO_INIT_FAILED", "无法初始化麦克风：${e.message}", null)
                return@ensureAudioPermission
            }
            if (recorder.state != AudioRecord.STATE_INITIALIZED) {
                recorder.release()
                result.error("AUDIO_INIT_FAILED", "麦克风初始化未完成，请检查是否被其他应用占用", null)
                return@ensureAudioPermission
            }

            synchronized(wavLock) {
                wavPcmStream.reset()
                audioRecord = recorder
                wavRecording.set(true)
            }
            try {
                recorder.startRecording()
            } catch (e: Throwable) {
                synchronized(wavLock) {
                    wavRecording.set(false)
                    audioRecord = null
                }
                recorder.release()
                result.error("AUDIO_START_FAILED", "启动录音失败：${e.message}", null)
                return@ensureAudioPermission
            }

            val worker = Thread({
                val chunk = ByteArray(3200)
                while (wavRecording.get()) {
                    val read = recorder.read(chunk, 0, chunk.size)
                    if (read > 0) {
                        synchronized(wavLock) {
                            if (wavPcmStream.size() + read <= MAX_PCM_BYTES) {
                                wavPcmStream.write(chunk, 0, read)
                            } else {
                                wavRecording.set(false)
                            }
                        }
                    } else if (read < 0) {
                        break
                    }
                }
            }, "TallyIsleWavCapture")
            wavThread = worker
            worker.start()
            result.success(true)
        }
    }

    private fun stopWavRecording(result: MethodChannel.Result) {
        wavRecording.set(false)
        val recorderToStop: AudioRecord? = synchronized(wavLock) { audioRecord }
        if (recorderToStop != null) {
            try {
                recorderToStop.stop()
            } catch (_: Throwable) {
            }
        }
        val worker = wavThread
        wavThread = null
        try {
            worker?.join(400)
        } catch (_: InterruptedException) {
        }
        val pcmBytes: ByteArray
        val recorder: AudioRecord?
        synchronized(wavLock) {
            recorder = audioRecord
            audioRecord = null
            pcmBytes = wavPcmStream.toByteArray()
            wavPcmStream.reset()
        }
        if (recorder != null) {
            try {
                recorder.stop()
            } catch (_: Throwable) {
            }
            try {
                recorder.release()
            } catch (_: Throwable) {
            }
        }
        if (pcmBytes.size < MIN_VALID_PCM_BYTES) {
            result.error("EMPTY_AUDIO", "未采集到有效语音，请按住说话稍长一些", null)
            return
        }
        result.success(wrapPcm16MonoWav(pcmBytes))
    }

    private fun cancelWavInternal(bumpGen: Boolean = true) {
        if (bumpGen) {
            sessionGen.incrementAndGet()
        }
        wavRecording.set(false)
        val recorderToStop: AudioRecord? = synchronized(wavLock) { audioRecord }
        if (recorderToStop != null) {
            try {
                recorderToStop.stop()
            } catch (_: Throwable) {
            }
        }
        val worker = wavThread
        wavThread = null
        try {
            worker?.join(200)
        } catch (_: InterruptedException) {
        }
        val recorder: AudioRecord?
        synchronized(wavLock) {
            recorder = audioRecord
            audioRecord = null
            wavPcmStream.reset()
        }
        if (recorder != null) {
            try {
                recorder.stop()
            } catch (_: Throwable) {
            }
            try {
                recorder.release()
            } catch (_: Throwable) {
            }
        }
    }

    private fun wrapPcm16MonoWav(pcm: ByteArray): ByteArray {
        val totalDataLen = pcm.size
        val out = ByteArray(44 + totalDataLen)
        val header = ByteBuffer.wrap(out, 0, 44).order(ByteOrder.LITTLE_ENDIAN)
        header.put('R'.code.toByte())
        header.put('I'.code.toByte())
        header.put('F'.code.toByte())
        header.put('F'.code.toByte())
        header.putInt(36 + totalDataLen)
        header.put('W'.code.toByte())
        header.put('A'.code.toByte())
        header.put('V'.code.toByte())
        header.put('E'.code.toByte())
        header.put('f'.code.toByte())
        header.put('m'.code.toByte())
        header.put('t'.code.toByte())
        header.put(' '.code.toByte())
        header.putInt(16)
        header.putShort(1) // PCM
        header.putShort(1) // Mono
        header.putInt(SAMPLE_RATE_HZ)
        header.putInt(SAMPLE_RATE_HZ * 2)
        header.putShort(2)
        header.putShort(16)
        header.put('d'.code.toByte())
        header.put('a'.code.toByte())
        header.put('t'.code.toByte())
        header.put('a'.code.toByte())
        header.putInt(totalDataLen)
        System.arraycopy(pcm, 0, out, 44, totalDataLen)
        return out
    }

    companion object {
        const val CHANNEL_NAME = "com.tallyisle/speech"
        const val REQUEST_RECORD_AUDIO = 4102
        private const val STOP_SAFETY_TIMEOUT_MS = 1500L
        private const val SAMPLE_RATE_HZ = 16000
        private const val MIN_VALID_PCM_BYTES = 3200
        private const val MAX_PCM_BYTES = SAMPLE_RATE_HZ * 2 * 60

        private const val ERROR_TOO_MANY_REQUESTS = 10
        private const val ERROR_SERVER_DISCONNECTED = 11
        private const val ERROR_LANGUAGE_NOT_SUPPORTED = 12
        private const val ERROR_LANGUAGE_UNAVAILABLE = 13

        internal fun mapSpeechError(error: Int): Pair<String, String> = when (error) {
            SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS ->
                "PERMISSION_DENIED" to "未获得麦克风权限，请在系统设置中授权"
            SpeechRecognizer.ERROR_AUDIO ->
                "AUDIO_ERROR" to "麦克风采音异常，请检查录音设备"
            SpeechRecognizer.ERROR_NO_MATCH,
            SpeechRecognizer.ERROR_SPEECH_TIMEOUT ->
                "NO_SPEECH" to "未听到清晰语音，请靠近麦克风再试一次"
            SpeechRecognizer.ERROR_NETWORK,
            SpeechRecognizer.ERROR_NETWORK_TIMEOUT ->
                "NETWORK_REQUIRED" to "系统语音服务需要联网或离线语音包，也可在识别设置中切换自定义语音接口"
            SpeechRecognizer.ERROR_RECOGNIZER_BUSY,
            ERROR_TOO_MANY_REQUESTS ->
                "SERVICE_BUSY" to "系统语音服务正忙，请稍候重试或在识别设置中切换自定义语音接口"
            SpeechRecognizer.ERROR_CLIENT,
            SpeechRecognizer.ERROR_SERVER,
            ERROR_SERVER_DISCONNECTED,
            ERROR_LANGUAGE_NOT_SUPPORTED,
            ERROR_LANGUAGE_UNAVAILABLE ->
                "SERVICE_UNAVAILABLE" to "当前系统语音服务暂不可用或受系统限制，可在识别设置中配置自定义语音接口"
            else ->
                "SERVICE_UNAVAILABLE" to "当前系统语音服务暂不可用或受系统限制，可在识别设置中配置自定义语音接口"
        }
    }
}
