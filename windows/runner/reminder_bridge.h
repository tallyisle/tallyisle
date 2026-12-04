#ifndef RUNNER_REMINDER_BRIDGE_H_
#define RUNNER_REMINDER_BRIDGE_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <memory>
#include <string>

namespace tallyisle {

// Native Windows `com.tallyisle/reminders` bridge backed by WinRT
// `ScheduledToastNotification` (`WpnUserService`).
//
// Strictly complies with `_HAS_EXCEPTIONS=0` and `/W4 /WX` (zero C++
// exceptions, zero `std::sto*`, zero `std::filesystem`).
class ReminderBridge {
 public:
  ReminderBridge() noexcept;
  ~ReminderBridge() noexcept;

  ReminderBridge(const ReminderBridge&) = delete;
  ReminderBridge& operator=(const ReminderBridge&) = delete;

  // Attaches the `com.tallyisle/reminders` MethodChannel to `messenger` and
  // ensures user-scoped AUMID / protocol registration in `HKCU`.
  void Attach(flutter::BinaryMessenger* messenger) noexcept;

  // Detaches any active MethodChannel handler.
  void Detach() noexcept;

  // Ensures `HKCU\Software\Classes\AppUserModelId\com.tallyisle.app` and
  // portable `HKCU\Software\Classes\tallyisle` fallback exist.
  static void EnsureSystemRegistration() noexcept;

 private:
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
          result) noexcept;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::string pending_launch_route_;
};

}  // namespace tallyisle

#endif  // RUNNER_REMINDER_BRIDGE_H_
