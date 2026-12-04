package com.tallyisle.app

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioFormat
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
            "startListening" -> {
                val locale = call.argument<String>("locale")?.trim()
                    ?.takeIf { it.isNotEmpty() } ?: "zh-CN"
                startListening(locale, result)
            }
            "stopListening" -> {
                mainHandler.post {
                    speechRecognizer?.stopListening()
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
                val supported = minBuf > 0
                val granted = hasAudioPermission()
                result.success(
                    mapOf(
                        "supported" to supported,
                        "permissionGranted" to granted,
                        "statusLabel" to when {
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
        ensureAudioPermission { granted ->
            if (!granted) {
                result.error("PERMISSION_DENIED", "未获得麦克风录音权限，请在系统设置中开启", null)
                return@ensureAudioPermission
            }
            mainHandler.post {
                cancelWavInternal()
                destroyRecognizerOnMain()
                lastPartialText = ""
                sttActive = true
                val recognizer = SpeechRecognizer.createSpeechRecognizer(activity)
                speechRecognizer = recognizer
                recognizer.setRecognitionListener(object : RecognitionListener {
                    override fun onReadyForSpeech(params: Bundle?) {}
                    override fun onBeginningOfSpeech() {}
                    override fun onRmsChanged(rmsdB: Float) {}
                    override fun onBufferReceived(buffer: ByteArray?) {}
                    override fun onEndOfSpeech() {}
                    override fun onEvent(eventType: Int, params: Bundle?) {}

                    override fun onPartialResults(partialResults: Bundle?) {
                        if (!sttActive) return
                        val list = partialResults
                            ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        val text = list?.firstOrNull()?.trim().orEmpty()
                        if (text.isNotEmpty()) {
                            lastPartialText = text
                            channel?.invokeMethod("onSpeechPartial", mapOf("text" to text))
                        }
                    }

                    override fun onResults(results: Bundle?) {
                        if (!sttActive) return
                        sttActive = false
                        val list = results
                            ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        val text = list?.firstOrNull()?.trim()
                            ?.takeIf { it.isNotEmpty() } ?: lastPartialText
                        channel?.invokeMethod("onSpeechFinal", mapOf("text" to text))
                    }

                    override fun onError(error: Int) {
                        if (!sttActive) return
                        sttActive = false
                        if ((error == SpeechRecognizer.ERROR_NO_MATCH ||
                                error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT) &&
                            lastPartialText.isNotEmpty()
                        ) {
                            channel?.invokeMethod(
                                "onSpeechFinal",
                                mapOf("text" to lastPartialText),
                            )
                            return
                        }
                        val message = when (error) {
                            SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS ->
                                "未获得麦克风权限，请在系统设置中授权"
                            SpeechRecognizer.ERROR_AUDIO ->
                                "麦克风采音异常，请检查录音设备"
                            SpeechRecognizer.ERROR_NO_MATCH,
                            SpeechRecognizer.ERROR_SPEECH_TIMEOUT ->
                                "未听到清晰语音，请靠近麦克风再试一次"
                            SpeechRecognizer.ERROR_NETWORK,
                            SpeechRecognizer.ERROR_NETWORK_TIMEOUT ->
                                "系统语音服务需要网络或离线语音包支持"
                            else -> "语音识别未完成，请重试"
                        }
                        channel?.invokeMethod(
                            "onSpeechError",
                            mapOf("code" to "ERROR_$error", "message" to message),
                        )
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
            }
        }
    }

    private fun cancelSpeechInternal() {
        mainHandler.post {
            sttActive = false
            lastPartialText = ""
            destroyRecognizerOnMain()
        }
    }

    private fun destroyRecognizerOnMain() {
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
        ensureAudioPermission { granted ->
            if (!granted) {
                result.error("PERMISSION_DENIED", "未获得麦克风录音权限，请在系统设置中开启", null)
                return@ensureAudioPermission
            }
            cancelSpeechInternal()
            cancelWavInternal()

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
        val worker = wavThread
        wavThread = null
        try {
            worker?.join(800)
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
        if (pcmBytes.isEmpty()) {
            result.error("EMPTY_AUDIO", "未采集到有效语音，请按住说话稍长一些", null)
            return
        }
        result.success(wrapPcm16MonoWav(pcmBytes))
    }

    private fun cancelWavInternal() {
        wavRecording.set(false)
        val worker = wavThread
        wavThread = null
        try {
            worker?.join(300)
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
        private const val SAMPLE_RATE_HZ = 16000
        private const val MAX_PCM_BYTES = SAMPLE_RATE_HZ * 2 * 60
    }
}
