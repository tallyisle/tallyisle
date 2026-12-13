#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>
#include <string>

#include "biometric_bridge.h"
#include "reminder_bridge.h"
#include "speech_bridge.h"
#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project,
                         std::string initial_deep_link = std::string());
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void DispatchIncomingDeepLink(HWND hwnd, const std::string& uri);

  // The project to run.
  flutter::DartProject project_;

  // Pending external `tallyisle://` URI awaiting Dart consumption or AppLock
  // unlock acknowledgement.
  std::string pending_deep_link_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Persistent platform channels bound to the Flutter engine messenger.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      files_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      automation_channel_;
  tallyisle::BiometricBridge biometric_bridge_;
  tallyisle::ReminderBridge reminder_bridge_;
  SpeechBridge speech_bridge_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
