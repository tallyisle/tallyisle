#ifndef RUNNER_BIOMETRIC_BRIDGE_H_
#define RUNNER_BIOMETRIC_BRIDGE_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>

namespace tallyisle {

// Windows native MethodChannel bridge (`com.tallyisle/biometrics`) backed by
// WinRT `Windows.Security.Credentials.UI.UserConsentVerifier` (Windows Hello
// IR face, fingerprint, and security key / Hello PIN).
//
// Strictly `_HAS_EXCEPTIONS=0` and `/W4 /WX` compliant:
// - Zero `try`/`catch`/`throw`, zero `std::sto*`, zero `std::filesystem`,
//   zero throwing C++/WinRT `<winrt/...>` projection headers.
// - Anchors the Windows Hello modal prompt to TallyIsle's `HWND` via
//   `IUserConsentVerifierInterop::RequestVerificationForWindowAsync`.
// - Marshals async WinRT COM completions back onto the Win32 UI thread via a
//   dedicated `HWND_MESSAGE` window and cancels active `IAsyncInfo` sessions on
//   minimize, system suspend, session end, or `Detach()`.
class BiometricBridge {
 public:
  BiometricBridge() noexcept;
  ~BiometricBridge() noexcept;

  BiometricBridge(const BiometricBridge&) = delete;
  BiometricBridge& operator=(const BiometricBridge&) = delete;

  void Attach(flutter::BinaryMessenger* messenger, HWND host_hwnd) noexcept;
  void Detach() noexcept;
  void HandleWindowMessage(HWND hwnd,
                           UINT message,
                           WPARAM wparam,
                           LPARAM lparam) noexcept;

 private:
  struct BridgeState;

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
          result) noexcept;
  void HandleCheckAvailability(
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
          result) noexcept;
  void HandleAuthenticate(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
          result) noexcept;
  void CancelActiveAuthentication(const char* reason) noexcept;

  static LRESULT CALLBACK MessageWindowProc(HWND hwnd,
                                            UINT message,
                                            WPARAM wparam,
                                            LPARAM lparam) noexcept;
  static void DrainPendingReplies(BridgeState* state) noexcept;

  std::shared_ptr<BridgeState> state_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  bool ro_should_uninit_ = false;
  bool ro_usable_ = false;
};

}  // namespace tallyisle

#endif  // RUNNER_BIOMETRIC_BRIDGE_H_
