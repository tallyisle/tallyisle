#include "flutter_window.h"

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>
#include <shellapi.h>

#include <cctype>
#include <optional>
#include <string>
#include <utility>

#include "flutter/generated_plugin_registrant.h"

#ifdef _MSC_VER
#pragma comment(lib, "shell32.lib")
#endif

namespace {

constexpr const char kFilesChannelName[] = "com.tallyisle/files";
constexpr const char kAutomationChannelName[] = "com.tallyisle/automation";
constexpr const char kDeepLinkSchemePrefix[] = "tallyisle://";
constexpr size_t kDeepLinkSchemePrefixLen = sizeof(kDeepLinkSchemePrefix) - 1;

bool IsValidIncomingDeepLink(const std::string& raw) noexcept {
  if (raw.size() <= kDeepLinkSchemePrefixLen ||
      raw.size() > kTallyIsleMaxDeepLinkBytes) {
    return false;
  }
  for (size_t i = 0; i < kDeepLinkSchemePrefixLen; ++i) {
    const auto ch = static_cast<unsigned char>(raw[i]);
    if (std::tolower(ch) != kDeepLinkSchemePrefix[i]) {
      return false;
    }
  }
  for (unsigned char ch : raw) {
    if (ch <= 0x1F || ch == 0x7F) {
      return false;
    }
  }
  return true;
}

bool IsValidMailtoAddress(const std::string& addr) {
  if (addr.empty()) {
    return false;
  }
  const size_t at = addr.find('@');
  if (at == std::string::npos || at == 0 || at + 1 >= addr.size() ||
      addr.find('@', at + 1) != std::string::npos) {
    return false;
  }
  const std::string local = addr.substr(0, at);
  const std::string domain = addr.substr(at + 1);
  for (unsigned char ch : local) {
    if (!(std::isalnum(ch) || ch == '.' || ch == '_' || ch == '%' ||
          ch == '+' || ch == '-')) {
      return false;
    }
  }
  const size_t last_dot = domain.rfind('.');
  if (last_dot == std::string::npos || last_dot == 0 ||
      domain.size() - last_dot - 1 < 2) {
    return false;
  }
  for (unsigned char ch : domain) {
    if (!(std::isalnum(ch) || ch == '.' || ch == '-')) {
      return false;
    }
  }
  for (size_t i = last_dot + 1; i < domain.size(); ++i) {
    if (!std::isalpha(static_cast<unsigned char>(domain[i]))) {
      return false;
    }
  }
  return true;
}

bool HasAllowedExternalScheme(const std::string& url) {
  for (unsigned char ch : url) {
    if (ch <= 0x1F || ch == 0x7F) {
      return false;
    }
  }
  auto starts_with_ignore_case = [&](const char* prefix, size_t prefix_len) {
    if (url.size() <= prefix_len) {
      return false;
    }
    for (size_t i = 0; i < prefix_len; ++i) {
      const auto ch = static_cast<unsigned char>(url[i]);
      if (std::tolower(ch) != prefix[i]) {
        return false;
      }
    }
    return true;
  };
  if (starts_with_ignore_case("https://", 8)) {
    return url[8] != '/' && url[8] != ' ';
  }
  if (starts_with_ignore_case("http://", 7)) {
    return url[7] != '/' && url[7] != ' ';
  }
  if (starts_with_ignore_case("mailto:", 7)) {
    for (unsigned char ch : url) {
      if (std::isspace(ch) || ch == '"' || ch == '\'' || ch == '`' ||
          ch == '$' || ch == '|' || ch == '&' || ch == ';' || ch == '<' ||
          ch == '>' || ch == '\\' || ch == '?' || ch == '#') {
        return false;
      }
    }
    return IsValidMailtoAddress(url.substr(7));
  }
  return false;
}

std::optional<std::wstring> WideFromUtf8(const std::string& utf8) {
  if (utf8.empty()) {
    return std::wstring();
  }
  const int target_length = ::MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
      static_cast<int>(utf8.size()), nullptr, 0);
  if (target_length <= 0) {
    return std::nullopt;
  }
  std::wstring wide(static_cast<size_t>(target_length), L'\0');
  const int converted = ::MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
      static_cast<int>(utf8.size()), wide.data(), target_length);
  if (converted != target_length) {
    return std::nullopt;
  }
  return wide;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             std::string initial_deep_link)
    : project_(project), pending_deep_link_(std::move(initial_deep_link)) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  if (HWND hwnd = GetHandle(); hwnd != nullptr) {
    ::ChangeWindowMessageFilterEx(hwnd, WM_COPYDATA, MSGFLT_ALLOW, nullptr);
  }

  files_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kFilesChannelName,
          &flutter::StandardMethodCodec::GetInstance());
  files_channel_->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        if (call.method_name() == "openExternalUrl") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args == nullptr) {
            result->Error("INVALID_ARGS", "Expected map arguments");
            return;
          }
          const auto url_it = args->find(flutter::EncodableValue("url"));
          if (url_it == args->end()) {
            result->Error("INVALID_ARGS", "Missing url argument");
            return;
          }
          const auto* url = std::get_if<std::string>(&url_it->second);
          if (url == nullptr || !HasAllowedExternalScheme(*url)) {
            result->Error("INVALID_URL",
                          "Only HTTP/HTTPS or mailto URLs are allowed");
            return;
          }
          const auto wide_url = WideFromUtf8(*url);
          if (!wide_url.has_value() || wide_url->empty()) {
            result->Error("INVALID_URL", "Invalid UTF-8 URL");
            return;
          }
          HINSTANCE res = ::ShellExecuteW(
              nullptr, L"open", wide_url->c_str(), nullptr, nullptr,
              SW_SHOWNORMAL);
          const bool launched = reinterpret_cast<INT_PTR>(res) > 32;
          result->Success(flutter::EncodableValue(launched));
          return;
        }
        if (call.method_name() == "openBackupDirectory") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args == nullptr) {
            result->Error("INVALID_ARGS", "Expected map arguments");
            return;
          }
          std::string raw_dir;
          const auto loc_it = args->find(flutter::EncodableValue("locator"));
          if (loc_it != args->end()) {
            if (const auto* s = std::get_if<std::string>(&loc_it->second)) {
              raw_dir = *s;
            }
          }
          if (raw_dir.empty()) {
            const auto disp_it =
                args->find(flutter::EncodableValue("displayPath"));
            if (disp_it != args->end()) {
              if (const auto* s = std::get_if<std::string>(&disp_it->second)) {
                raw_dir = *s;
              }
            }
          }
          const auto wide_dir = WideFromUtf8(raw_dir);
          if (!wide_dir.has_value() || wide_dir->empty()) {
            result->Error("INVALID_ARGS", "Backup directory path is empty");
            return;
          }
          const DWORD attrs = ::GetFileAttributesW(wide_dir->c_str());
          if (attrs == INVALID_FILE_ATTRIBUTES ||
              (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
            result->Error("IO_ERROR", "外部备份目录不存在或不可访问");
            return;
          }
          HINSTANCE res = ::ShellExecuteW(
              nullptr, L"open", wide_dir->c_str(), nullptr, nullptr,
              SW_SHOWNORMAL);
          if (reinterpret_cast<INT_PTR>(res) <= 32) {
            result->Error("IO_ERROR", "无法在资源管理器中打开备份目录");
            return;
          }
          result->Success();
          return;
        }
        result->NotImplemented();
      });

  automation_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kAutomationChannelName,
          &flutter::StandardMethodCodec::GetInstance());
  automation_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "peekPendingDeepLink") {
          if (pending_deep_link_.empty()) {
            result->Success();
          } else {
            result->Success(flutter::EncodableValue(pending_deep_link_));
          }
          return;
        }
        if (call.method_name() == "consumePendingDeepLink") {
          if (pending_deep_link_.empty()) {
            result->Success();
          } else {
            const std::string uri = pending_deep_link_;
            pending_deep_link_.clear();
            result->Success(flutter::EncodableValue(uri));
          }
          return;
        }
        result->NotImplemented();
      });

  biometric_bridge_.Attach(flutter_controller_->engine()->messenger(),
                           GetHandle());
  reminder_bridge_.Attach(flutter_controller_->engine()->messenger());
  speech_bridge_.Attach(flutter_controller_->engine()->messenger());

  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  biometric_bridge_.Detach();
  speech_bridge_.Detach();
  reminder_bridge_.Detach();
  if (automation_channel_) {
    automation_channel_->SetMethodCallHandler(nullptr);
    automation_channel_ = nullptr;
  }
  if (files_channel_) {
    files_channel_->SetMethodCallHandler(nullptr);
    files_channel_ = nullptr;
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::DispatchIncomingDeepLink(HWND hwnd,
                                             const std::string& uri) {
  if (hwnd != nullptr) {
    if (::IsIconic(hwnd)) {
      ::ShowWindow(hwnd, SW_RESTORE);
    }
    ::SetForegroundWindow(hwnd);
  }
  pending_deep_link_ = uri;
  if (!automation_channel_) {
    return;
  }
  automation_channel_->InvokeMethod(
      "onDeepLink", std::make_unique<flutter::EncodableValue>(uri),
      std::make_unique<flutter::MethodResultFunctions<flutter::EncodableValue>>(
          [this, uri](const flutter::EncodableValue* reply) {
            if (reply != nullptr) {
              if (const auto* accepted = std::get_if<bool>(reply);
                  accepted != nullptr && *accepted &&
                  pending_deep_link_ == uri) {
                pending_deep_link_.clear();
              }
            }
          },
          nullptr, nullptr));
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  biometric_bridge_.HandleWindowMessage(hwnd, message, wparam, lparam);

  if (message == WM_COPYDATA && lparam != 0) {
    const auto* cds = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
    if (cds->dwData == kTallyIsleCopyDataDeepLinkMagic &&
        cds->lpData != nullptr && cds->cbData > 0 &&
        cds->cbData <= kTallyIsleMaxDeepLinkBytes) {
      const std::string raw(static_cast<const char*>(cds->lpData),
                            static_cast<size_t>(cds->cbData));
      if (IsValidIncomingDeepLink(raw)) {
        DispatchIncomingDeepLink(hwnd, raw);
        return TRUE;
      }
    }
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
