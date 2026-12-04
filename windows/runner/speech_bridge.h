#ifndef RUNNER_SPEECH_BRIDGE_H_
#define RUNNER_SPEECH_BRIDGE_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>
#include <mmsystem.h>

#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <thread>
#include <vector>

// Windows native MethodChannel bridge (`com.tallyisle/speech`).
//
// Strictly `_HAS_EXCEPTIONS=0` and `/W4 /WX` compliant:
// - Zero `try`/`catch`/`throw`, zero `std::sto*`, zero `std::filesystem`.
// - Captures `16000Hz` 16-bit mono PCM via Win32 `waveInOpen` (`winmm.lib`)
//   using an event-driven worker thread (`CALLBACK_EVENT`) to avoid callback
//   lock inversion, returning a standard 44-byte RIFF/WAVE payload.
class SpeechBridge {
 public:
  SpeechBridge() noexcept;
  ~SpeechBridge() noexcept;

  SpeechBridge(const SpeechBridge&) = delete;
  SpeechBridge& operator=(const SpeechBridge&) = delete;

  void Attach(flutter::BinaryMessenger* messenger) noexcept;
  void Detach() noexcept;

 private:
  static constexpr size_t kNumBuffers = 4;
  static constexpr size_t kBufferBytes = 6400;  // 200ms @ 16kHz 16-bit mono
  static constexpr uint32_t kSampleRateHz = 16000;
  static constexpr size_t kMaxPcmBytes = kSampleRateHz * 2 * 60;

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
          result) noexcept;

  bool StartWavRecording(const char** error_code,
                         const char** error_message) noexcept;
  std::vector<uint8_t> StopWavRecording() noexcept;
  void CancelWavRecording() noexcept;
  void CaptureThreadLoop() noexcept;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;

  HWAVEIN wave_in_ = nullptr;
  HANDLE buffer_event_ = nullptr;
  std::atomic<bool> recording_{false};
  std::thread worker_;
  WAVEHDR headers_[kNumBuffers]{};
  std::vector<char> raw_buffers_[kNumBuffers];

  std::mutex pcm_mutex_;
  std::vector<uint8_t> pcm_bytes_;
};

#endif  // RUNNER_SPEECH_BRIDGE_H_
