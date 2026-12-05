#include "speech_bridge.h"

#include <flutter/standard_method_codec.h>

#include <cstring>
#include <utility>

#ifdef _MSC_VER
#pragma comment(lib, "winmm.lib")
#endif

namespace {

constexpr const char kSpeechChannelName[] = "com.tallyisle/speech";

void WriteU32LE(uint8_t* dst, uint32_t value) noexcept {
  dst[0] = static_cast<uint8_t>(value & 0xFFu);
  dst[1] = static_cast<uint8_t>((value >> 8) & 0xFFu);
  dst[2] = static_cast<uint8_t>((value >> 16) & 0xFFu);
  dst[3] = static_cast<uint8_t>((value >> 24) & 0xFFu);
}

void WriteU16LE(uint8_t* dst, uint16_t value) noexcept {
  dst[0] = static_cast<uint8_t>(value & 0xFFu);
  dst[1] = static_cast<uint8_t>((value >> 8) & 0xFFu);
}

std::vector<uint8_t> WrapPcm16MonoAsWav(const std::vector<uint8_t>& pcm,
                                        uint32_t sample_rate) noexcept {
  const auto data_len = static_cast<uint32_t>(pcm.size());
  std::vector<uint8_t> wav(44u + pcm.size(), 0u);
  std::memcpy(wav.data(), "RIFF", 4);
  WriteU32LE(wav.data() + 4, 36u + data_len);
  std::memcpy(wav.data() + 8, "WAVE", 4);
  std::memcpy(wav.data() + 12, "fmt ", 4);
  WriteU32LE(wav.data() + 16, 16u);
  WriteU16LE(wav.data() + 20, 1u);  // WAVE_FORMAT_PCM
  WriteU16LE(wav.data() + 22, 1u);  // Mono
  WriteU32LE(wav.data() + 24, sample_rate);
  WriteU32LE(wav.data() + 28, sample_rate * 2u);
  WriteU16LE(wav.data() + 32, 2u);
  WriteU16LE(wav.data() + 34, 16u);
  std::memcpy(wav.data() + 36, "data", 4);
  WriteU32LE(wav.data() + 40, data_len);
  if (!pcm.empty()) {
    std::memcpy(wav.data() + 44, pcm.data(), pcm.size());
  }
  return wav;
}

}  // namespace

SpeechBridge::SpeechBridge() noexcept = default;

SpeechBridge::~SpeechBridge() noexcept { Detach(); }

void SpeechBridge::Attach(flutter::BinaryMessenger* messenger) noexcept {
  Detach();
  if (messenger == nullptr) {
    return;
  }
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, kSpeechChannelName,
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });
}

void SpeechBridge::Detach() noexcept {
  if (channel_ != nullptr) {
    channel_->SetMethodCallHandler(nullptr);
    channel_.reset();
  }
  CancelWavRecording();
}

void SpeechBridge::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
        result) noexcept {
  const std::string& method = call.method_name();
  if (method == "getCapability") {
    flutter::EncodableMap map;
    map[flutter::EncodableValue("supported")] = flutter::EncodableValue(false);
    map[flutter::EncodableValue("permissionGranted")] =
        flutter::EncodableValue(false);
    map[flutter::EncodableValue("offlineAvailable")] =
        flutter::EncodableValue(false);
    map[flutter::EncodableValue("statusLabel")] =
        flutter::EncodableValue("当前平台支持配置自定义语音接口");
    result->Success(flutter::EncodableValue(map));
    return;
  }

  if (method == "startListening") {
    result->Error(
        "UNSUPPORTED",
        "Windows 请在智能识别引擎设置中配置自定义语音接口后使用语音记账");
    return;
  }

  if (method == "stopListening" || method == "cancelListening") {
    result->Success();
    return;
  }

  if (method == "getWavCaptureCapability") {
    const UINT num_devs = ::waveInGetNumDevs();
    const bool has_mic = num_devs > 0;
    bool privacy_allowed = true;
    if (has_mic) {
      wchar_t val[32] = {};
      DWORD val_bytes = sizeof(val);
      if (::RegGetValueW(
              HKEY_CURRENT_USER,
              L"Software\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\microphone\\NonPackaged",
              L"Value", RRF_RT_REG_SZ, nullptr, val,
              &val_bytes) == ERROR_SUCCESS &&
          ::_wcsicmp(val, L"Deny") == 0) {
        privacy_allowed = false;
      } else {
        val_bytes = sizeof(val);
        if (::RegGetValueW(
                HKEY_LOCAL_MACHINE,
                L"Software\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\microphone\\NonPackaged",
                L"Value", RRF_RT_REG_SZ, nullptr, val,
                &val_bytes) == ERROR_SUCCESS &&
            ::_wcsicmp(val, L"Deny") == 0) {
          privacy_allowed = false;
        }
      }
    }
    const bool granted = has_mic && privacy_allowed;
    const char* label = !has_mic
                            ? "未检测到可用的音频输入设备"
                            : (privacy_allowed
                                   ? "麦克风录音就绪"
                                   : "需要开启 Windows 麦克风隐私权限");
    flutter::EncodableMap map;
    map[flutter::EncodableValue("supported")] =
        flutter::EncodableValue(has_mic);
    map[flutter::EncodableValue("permissionGranted")] =
        flutter::EncodableValue(granted);
    map[flutter::EncodableValue("statusLabel")] =
        flutter::EncodableValue(label);
    result->Success(flutter::EncodableValue(map));
    return;
  }

  if (method == "startWavRecording") {
    const char* err_code = nullptr;
    const char* err_msg = nullptr;
    if (!StartWavRecording(&err_code, &err_msg)) {
      result->Error(err_code != nullptr ? err_code : "AUDIO_START_FAILED",
                    err_msg != nullptr ? err_msg : "无法启动麦克风录音");
      return;
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "stopWavRecording") {
    std::vector<uint8_t> wav = StopWavRecording();
    if (wav.size() <= 44u) {
      result->Error("EMPTY_AUDIO", "未采集到有效语音，请按住说话稍长一些");
      return;
    }
    result->Success(flutter::EncodableValue(std::move(wav)));
    return;
  }

  if (method == "cancelWavRecording") {
    CancelWavRecording();
    result->Success();
    return;
  }

  result->NotImplemented();
}

bool SpeechBridge::StartWavRecording(const char** error_code,
                                     const char** error_message) noexcept {
  CancelWavRecording();

  if (::waveInGetNumDevs() == 0) {
    *error_code = "NO_DEVICE";
    *error_message = "未检测到麦克风设备，请连接音频输入设备后重试";
    return false;
  }

  buffer_event_ = ::CreateEventW(nullptr, FALSE, FALSE, nullptr);
  if (buffer_event_ == nullptr) {
    *error_code = "AUDIO_INIT_FAILED";
    *error_message = "创建音频事件句柄失败";
    return false;
  }

  WAVEFORMATEX fmt{};
  fmt.wFormatTag = WAVE_FORMAT_PCM;
  fmt.nChannels = 1;
  fmt.nSamplesPerSec = kSampleRateHz;
  fmt.wBitsPerSample = 16;
  fmt.nBlockAlign = 2;
  fmt.nAvgBytesPerSec = kSampleRateHz * 2u;
  fmt.cbSize = 0;

  const MMRESULT open_res = ::waveInOpen(
      &wave_in_, WAVE_MAPPER, &fmt,
      reinterpret_cast<DWORD_PTR>(buffer_event_), 0, CALLBACK_EVENT);
  if (open_res != MMSYSERR_NOERROR || wave_in_ == nullptr) {
    ::CloseHandle(buffer_event_);
    buffer_event_ = nullptr;
    if (open_res == MMSYSERR_NODRIVER || open_res == MMSYSERR_BADDEVICEID) {
      *error_code = "NO_DEVICE";
      *error_message = "未检测到可用的麦克风驱动";
    } else if (open_res == WAVERR_BADFORMAT) {
      *error_code = "UNSUPPORTED";
      *error_message = "当前音频输入设备不支持 16kHz PCM 采样格式";
    } else if (open_res == MMSYSERR_ALLOCATED) {
      *error_code = "AUDIO_BUSY";
      *error_message = "麦克风正被其他独占应用占用，请关闭后重试";
    } else {
      *error_code = "PERMISSION_DENIED";
      *error_message = "无法打开麦克风，请在 Windows 隐私设置中允许桌面应用访问麦克风";
    }
    return false;
  }

  {
    std::lock_guard<std::mutex> lock(pcm_mutex_);
    pcm_bytes_.clear();
    pcm_bytes_.reserve(kSampleRateHz * 2u * 8u);
  }

  for (size_t i = 0; i < kNumBuffers; ++i) {
    raw_buffers_[i].assign(kBufferBytes, 0);
    std::memset(&headers_[i], 0, sizeof(WAVEHDR));
    headers_[i].lpData = raw_buffers_[i].data();
    headers_[i].dwBufferLength = static_cast<DWORD>(kBufferBytes);
    if (::waveInPrepareHeader(wave_in_, &headers_[i], sizeof(WAVEHDR)) !=
            MMSYSERR_NOERROR ||
        ::waveInAddBuffer(wave_in_, &headers_[i], sizeof(WAVEHDR)) !=
            MMSYSERR_NOERROR) {
      CancelWavRecording();
      *error_code = "AUDIO_INIT_FAILED";
      *error_message = "初始化音频采样缓冲区失败";
      return false;
    }
  }

  recording_.store(true);
  if (::waveInStart(wave_in_) != MMSYSERR_NOERROR) {
    recording_.store(false);
    CancelWavRecording();
    *error_code = "AUDIO_START_FAILED";
    *error_message = "启动麦克风采样失败";
    return false;
  }

  worker_ = std::thread(&SpeechBridge::CaptureThreadLoop, this);
  return true;
}

void SpeechBridge::CaptureThreadLoop() noexcept {
  while (recording_.load()) {
    if (buffer_event_ != nullptr) {
      ::WaitForSingleObject(buffer_event_, 40);
    }
    if (wave_in_ == nullptr) {
      break;
    }
    for (size_t i = 0; i < kNumBuffers; ++i) {
      WAVEHDR& hdr = headers_[i];
      if ((hdr.dwFlags & WHDR_DONE) == 0) {
        continue;
      }
      if (hdr.dwBytesRecorded > 0) {
        std::lock_guard<std::mutex> lock(pcm_mutex_);
        if (pcm_bytes_.size() + hdr.dwBytesRecorded <= kMaxPcmBytes) {
          const auto* src = reinterpret_cast<const uint8_t*>(hdr.lpData);
          pcm_bytes_.insert(pcm_bytes_.end(), src, src + hdr.dwBytesRecorded);
        } else {
          recording_.store(false);
        }
      }
      hdr.dwBytesRecorded = 0;
      hdr.dwFlags &= ~static_cast<DWORD>(WHDR_DONE);
      if (recording_.load()) {
        ::waveInAddBuffer(wave_in_, &hdr, sizeof(WAVEHDR));
      }
    }
  }
}

std::vector<uint8_t> SpeechBridge::StopWavRecording() noexcept {
  recording_.store(false);
  if (buffer_event_ != nullptr) {
    ::SetEvent(buffer_event_);
  }
  if (worker_.joinable()) {
    worker_.join();
  }

  if (wave_in_ != nullptr) {
    ::waveInStop(wave_in_);
    ::waveInReset(wave_in_);
    for (size_t i = 0; i < kNumBuffers; ++i) {
      if ((headers_[i].dwFlags & WHDR_DONE) != 0 &&
          headers_[i].dwBytesRecorded > 0) {
        std::lock_guard<std::mutex> lock(pcm_mutex_);
        if (pcm_bytes_.size() + headers_[i].dwBytesRecorded <= kMaxPcmBytes) {
          const auto* src =
              reinterpret_cast<const uint8_t*>(headers_[i].lpData);
          pcm_bytes_.insert(pcm_bytes_.end(), src,
                            src + headers_[i].dwBytesRecorded);
        }
      }
      if ((headers_[i].dwFlags & WHDR_PREPARED) != 0) {
        ::waveInUnprepareHeader(wave_in_, &headers_[i], sizeof(WAVEHDR));
      }
      std::memset(&headers_[i], 0, sizeof(WAVEHDR));
    }
    ::waveInClose(wave_in_);
    wave_in_ = nullptr;
  }

  if (buffer_event_ != nullptr) {
    ::CloseHandle(buffer_event_);
    buffer_event_ = nullptr;
  }

  std::vector<uint8_t> captured;
  {
    std::lock_guard<std::mutex> lock(pcm_mutex_);
    captured.swap(pcm_bytes_);
  }
  if (captured.size() < 3200u) {
    return {};
  }
  return WrapPcm16MonoAsWav(captured, kSampleRateHz);
}

void SpeechBridge::CancelWavRecording() noexcept {
  recording_.store(false);
  if (buffer_event_ != nullptr) {
    ::SetEvent(buffer_event_);
  }
  if (worker_.joinable()) {
    worker_.join();
  }
  if (wave_in_ != nullptr) {
    ::waveInReset(wave_in_);
    for (size_t i = 0; i < kNumBuffers; ++i) {
      if ((headers_[i].dwFlags & WHDR_PREPARED) != 0) {
        ::waveInUnprepareHeader(wave_in_, &headers_[i], sizeof(WAVEHDR));
      }
      std::memset(&headers_[i], 0, sizeof(WAVEHDR));
    }
    ::waveInClose(wave_in_);
    wave_in_ = nullptr;
  }
  if (buffer_event_ != nullptr) {
    ::CloseHandle(buffer_event_);
    buffer_event_ = nullptr;
  }
  std::lock_guard<std::mutex> lock(pcm_mutex_);
  pcm_bytes_.clear();
}
