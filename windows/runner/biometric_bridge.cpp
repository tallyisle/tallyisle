#include "biometric_bridge.h"

#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <objidl.h>
#include <roapi.h>
#include <winstring.h>
#include <windows.foundation.h>
#include <windows.security.credentials.ui.h>
#include <userconsentverifierinterop.h>
#include <wrl/client.h>

#include <atomic>
#include <cctype>
#include <cstdint>
#include <mutex>
#include <new>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#ifdef _MSC_VER
#pragma comment(lib, "runtimeobject.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "user32.lib")
#endif

#ifndef PBT_APMSUSPEND
#define PBT_APMSUSPEND 0x0004
#endif

namespace tallyisle {
namespace {

using Microsoft::WRL::ComPtr;
using AvailEnum =
    ABI::Windows::Security::Credentials::UI::UserConsentVerifierAvailability;
using VerifyEnum =
    ABI::Windows::Security::Credentials::UI::UserConsentVerificationResult;
using AvailAsyncOp = ABI::Windows::Foundation::IAsyncOperation<AvailEnum>;
using VerifyAsyncOp = ABI::Windows::Foundation::IAsyncOperation<VerifyEnum>;
using WinRtAsyncStatus = ABI::Windows::Foundation::AsyncStatus;

constexpr const char kBiometricChannelName[] = "com.tallyisle/biometrics";
constexpr const wchar_t kMessageWindowClass[] =
    L"TALLYISLE_BIOMETRIC_MSG_WINDOW";
constexpr UINT kWmDrainBiometricReplies = WM_APP + 0x42;
constexpr size_t kMaxPromptUtf8Bytes = 600;

bool IsChineseUiLanguage() noexcept {
  return PRIMARYLANGID(::GetUserDefaultUILanguage()) == LANG_CHINESE;
}

class ScopedHString {
 public:
  explicit ScopedHString(const std::wstring& value) noexcept {
    if (value.empty()) {
      hr_ = ::WindowsCreateString(L"", 0, &hstr_);
      return;
    }
    hr_ = ::WindowsCreateString(value.c_str(),
                                static_cast<UINT32>(value.size()), &hstr_);
  }

  ~ScopedHString() noexcept {
    if (hstr_ != nullptr) {
      ::WindowsDeleteString(hstr_);
      hstr_ = nullptr;
    }
  }

  ScopedHString(const ScopedHString&) = delete;
  ScopedHString& operator=(const ScopedHString&) = delete;

  bool ok() const noexcept { return SUCCEEDED(hr_); }
  HSTRING get() const noexcept { return hstr_; }

 private:
  HSTRING hstr_ = nullptr;
  HRESULT hr_ = E_FAIL;
};

std::optional<std::wstring> Utf8ToWide(const std::string& utf8) noexcept {
  if (utf8.empty()) {
    return std::wstring();
  }
  const int needed = ::MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
      static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) {
    return std::nullopt;
  }
  std::wstring out(static_cast<size_t>(needed), L'\0');
  const int written = ::MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
      static_cast<int>(utf8.size()), out.data(), needed);
  if (written != needed) {
    return std::nullopt;
  }
  return out;
}

std::string TrimPromptText(const std::string& raw) noexcept {
  size_t start = 0;
  while (start < raw.size() &&
         std::isspace(static_cast<unsigned char>(raw[start])) != 0) {
    ++start;
  }
  size_t end = raw.size();
  while (end > start &&
         std::isspace(static_cast<unsigned char>(raw[end - 1])) != 0) {
    --end;
  }
  if (end <= start) {
    return std::string();
  }
  size_t len = end - start;
  if (len > kMaxPromptUtf8Bytes) {
    len = kMaxPromptUtf8Bytes;
    while (len > 0 &&
           (static_cast<unsigned char>(raw[start + len]) & 0xC0u) == 0x80u) {
      --len;
    }
  }
  return raw.substr(start, len);
}

std::string ExtractPromptFromArgs(const flutter::EncodableValue* args,
                                  bool is_zh) noexcept {
  const char* fallback = is_zh ? "验证身份以解锁帐屿"
                               : "Verify identity to unlock TallyIsle";
  const auto* map = std::get_if<flutter::EncodableMap>(args);
  if (map == nullptr) {
    return std::string(fallback);
  }
  const char* keys[] = {"title", "subtitle"};
  for (const char* key : keys) {
    const auto it = map->find(flutter::EncodableValue(key));
    if (it != map->end()) {
      if (const auto* s = std::get_if<std::string>(&it->second)) {
        const std::string trimmed = TrimPromptText(*s);
        if (!trimmed.empty()) {
          return trimmed;
        }
      }
    }
  }
  return std::string(fallback);
}

void RespondAvailability(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
    const char* status,
    const char* reason,
    bool device_secure) noexcept {
  if (result == nullptr) {
    return;
  }
  flutter::EncodableMap payload;
  payload[flutter::EncodableValue("status")] =
      flutter::EncodableValue(status != nullptr ? status : "noHardware");
  payload[flutter::EncodableValue("reason")] =
      flutter::EncodableValue(reason != nullptr ? reason : "");
  payload[flutter::EncodableValue("deviceSecure")] =
      flutter::EncodableValue(device_secure);
  result->Success(flutter::EncodableValue(payload));
}

void RespondAuthOutcome(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
    const char* outcome,
    const char* message) noexcept {
  if (result == nullptr) {
    return;
  }
  flutter::EncodableMap payload;
  payload[flutter::EncodableValue("outcome")] =
      flutter::EncodableValue(outcome != nullptr ? outcome : "failed");
  payload[flutter::EncodableValue("message")] =
      flutter::EncodableValue(message != nullptr ? message : "");
  result->Success(flutter::EncodableValue(payload));
}

ComPtr<ABI::Windows::Security::Credentials::UI::IUserConsentVerifierStatics>
AcquireVerifierStatics() noexcept {
  ScopedHString class_id(
      RuntimeClass_Windows_Security_Credentials_UI_UserConsentVerifier);
  if (!class_id.ok()) {
    return nullptr;
  }
  ComPtr<ABI::Windows::Security::Credentials::UI::IUserConsentVerifierStatics>
      statics;
  if (FAILED(::RoGetActivationFactory(class_id.get(),
                                      IID_PPV_ARGS(&statics))) ||
      statics == nullptr) {
    return nullptr;
  }
  return statics;
}

// Zero-exception agile COM completion handler for `IAsyncOperation<TResult>`.
template <typename TResult, typename TCallback>
class AsyncCompletedHandler final
    : public ABI::Windows::Foundation::IAsyncOperationCompletedHandler<TResult>,
      public IAgileObject {
 public:
  using HandlerInterface =
      ABI::Windows::Foundation::IAsyncOperationCompletedHandler<TResult>;
  using AsyncOpInterface = ABI::Windows::Foundation::IAsyncOperation<TResult>;

  explicit AsyncCompletedHandler(TCallback&& callback) noexcept
      : ref_count_(1), callback_(std::move(callback)) {}

  AsyncCompletedHandler(const AsyncCompletedHandler&) = delete;
  AsyncCompletedHandler& operator=(const AsyncCompletedHandler&) = delete;

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid,
                                           void** ppv) noexcept override {
    if (ppv == nullptr) {
      return E_POINTER;
    }
    if (riid == __uuidof(IUnknown) || riid == __uuidof(HandlerInterface)) {
      *ppv = static_cast<HandlerInterface*>(this);
      AddRef();
      return S_OK;
    }
    if (riid == __uuidof(IAgileObject)) {
      *ppv = static_cast<IAgileObject*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() noexcept override {
    return static_cast<ULONG>(::InterlockedIncrement(&ref_count_));
  }

  ULONG STDMETHODCALLTYPE Release() noexcept override {
    const ULONG remaining =
        static_cast<ULONG>(::InterlockedDecrement(&ref_count_));
    if (remaining == 0) {
      delete this;
    }
    return remaining;
  }

  HRESULT STDMETHODCALLTYPE Invoke(AsyncOpInterface* async_info,
                                   WinRtAsyncStatus status) noexcept override {
    callback_(async_info, status);
    return S_OK;
  }

 private:
  ~AsyncCompletedHandler() noexcept = default;

  volatile LONG ref_count_;
  TCallback callback_;
};

struct PendingReply {
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  const char* code = nullptr;
  const char* text = nullptr;
  bool is_availability = false;
  bool device_secure = false;
};

struct InFlightAvailability {
  uint64_t id = 0;
  ComPtr<ABI::Windows::Foundation::IAsyncInfo> async_info;
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
};

}  // namespace

struct BiometricBridge::BridgeState {
  std::atomic<bool> alive{true};
  HWND host_hwnd = nullptr;
  HWND message_hwnd = nullptr;

  std::mutex mutex;
  uint64_t next_id = 1;
  uint64_t active_session_id = 0;
  ComPtr<ABI::Windows::Foundation::IAsyncInfo> active_async_info;
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
      active_auth_result;
  std::vector<InFlightAvailability> in_flight_availability;
  std::vector<PendingReply> pending_replies;
};

BiometricBridge::BiometricBridge() noexcept = default;

BiometricBridge::~BiometricBridge() noexcept { Detach(); }

LRESULT CALLBACK BiometricBridge::MessageWindowProc(HWND hwnd,
                                                    UINT message,
                                                    WPARAM wparam,
                                                    LPARAM lparam) noexcept {
  if (message == WM_NCCREATE) {
    const auto* cs = reinterpret_cast<const CREATESTRUCTW*>(lparam);
    if (cs != nullptr && cs->lpCreateParams != nullptr) {
      ::SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                          reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
    }
    return TRUE;
  }
  if (message == kWmDrainBiometricReplies) {
    auto* state = reinterpret_cast<BridgeState*>(
        ::GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (state != nullptr && state->alive.load()) {
      DrainPendingReplies(state);
    }
    return 0;
  }
  return ::DefWindowProcW(hwnd, message, wparam, lparam);
}

void BiometricBridge::DrainPendingReplies(BridgeState* state) noexcept {
  if (state == nullptr) {
    return;
  }
  std::vector<PendingReply> batch;
  {
    std::lock_guard<std::mutex> lock(state->mutex);
    if (!state->alive.load() || state->pending_replies.empty()) {
      return;
    }
    batch.swap(state->pending_replies);
  }
  for (auto& item : batch) {
    if (item.is_availability) {
      RespondAvailability(std::move(item.result), item.code, item.text,
                          item.device_secure);
    } else {
      RespondAuthOutcome(std::move(item.result), item.code, item.text);
    }
  }
}

void BiometricBridge::Attach(flutter::BinaryMessenger* messenger,
                             HWND host_hwnd) noexcept {
  Detach();
  if (messenger == nullptr) {
    return;
  }

  const HRESULT ro_hr = ::RoInitialize(RO_INIT_SINGLETHREADED);
  ro_should_uninit_ = SUCCEEDED(ro_hr);
  ro_usable_ = SUCCEEDED(ro_hr) || ro_hr == RPC_E_CHANGED_MODE;

  auto* raw_state = new (std::nothrow) BridgeState();
  if (raw_state == nullptr) {
    if (ro_should_uninit_) {
      ::RoUninitialize();
      ro_should_uninit_ = false;
    }
    ro_usable_ = false;
    return;
  }
  state_ = std::shared_ptr<BridgeState>(raw_state);
  state_->host_hwnd = host_hwnd;

  const HINSTANCE hinst = ::GetModuleHandleW(nullptr);
  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(WNDCLASSEXW);
  wc.lpfnWndProc = MessageWindowProc;
  wc.hInstance = hinst;
  wc.lpszClassName = kMessageWindowClass;
  if (::RegisterClassExW(&wc) != 0 ||
      ::GetLastError() == ERROR_CLASS_ALREADY_EXISTS) {
    state_->message_hwnd = ::CreateWindowExW(
        0, kMessageWindowClass, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr,
        hinst, state_.get());
  }

  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, kBiometricChannelName,
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });
}

void BiometricBridge::Detach() noexcept {
  const bool is_zh = IsChineseUiLanguage();
  const char* cancel_reason =
      is_zh ? "已取消生物识别验证" : "Biometric verification cancelled";
  const char* no_hw_reason = is_zh
                                 ? "当前设备未启用或不支持 Windows Hello"
                                 : "Windows Hello is not available on this device";

  if (state_ != nullptr) {
    state_->alive.store(false);

    HWND msg_hwnd = nullptr;
    ComPtr<ABI::Windows::Foundation::IAsyncInfo> auth_async_to_cancel;
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
        auth_result_to_cancel;
    std::vector<InFlightAvailability> avail_to_cancel;
    std::vector<PendingReply> remaining_replies;

    {
      std::lock_guard<std::mutex> lock(state_->mutex);
      msg_hwnd = state_->message_hwnd;
      state_->message_hwnd = nullptr;
      state_->host_hwnd = nullptr;
      state_->active_session_id = 0;
      auth_async_to_cancel = std::move(state_->active_async_info);
      auth_result_to_cancel = std::move(state_->active_auth_result);
      avail_to_cancel.swap(state_->in_flight_availability);
      remaining_replies.swap(state_->pending_replies);
    }

    if (auth_async_to_cancel != nullptr) {
      (void)auth_async_to_cancel->Cancel();
    }
    for (auto& item : avail_to_cancel) {
      if (item.async_info != nullptr) {
        (void)item.async_info->Cancel();
      }
    }

    if (channel_ != nullptr) {
      for (auto& reply : remaining_replies) {
        if (reply.is_availability) {
          RespondAvailability(std::move(reply.result), reply.code, reply.text,
                              reply.device_secure);
        } else {
          RespondAuthOutcome(std::move(reply.result), reply.code, reply.text);
        }
      }
      if (auth_result_to_cancel != nullptr) {
        RespondAuthOutcome(std::move(auth_result_to_cancel), "cancelled",
                           cancel_reason);
      }
      for (auto& item : avail_to_cancel) {
        RespondAvailability(std::move(item.result), "noHardware", no_hw_reason,
                            false);
      }
    }

    if (msg_hwnd != nullptr) {
      ::SetWindowLongPtrW(msg_hwnd, GWLP_USERDATA, 0);
      ::DestroyWindow(msg_hwnd);
    }
    state_.reset();
  }

  if (channel_ != nullptr) {
    channel_->SetMethodCallHandler(nullptr);
    channel_.reset();
  }

  if (ro_should_uninit_) {
    ::RoUninitialize();
    ro_should_uninit_ = false;
  }
  ro_usable_ = false;
}

void BiometricBridge::HandleWindowMessage(HWND hwnd,
                                          UINT message,
                                          WPARAM wparam,
                                          LPARAM lparam) noexcept {
  (void)hwnd;
  (void)lparam;
  if (state_ == nullptr || !state_->alive.load()) {
    return;
  }
  // Never cancel on transient focus loss (`WM_ACTIVATE` / `WM_KILLFOCUS`)
  // because `CredentialUIBroker.exe` legitimately takes foreground focus while
  // presenting the Windows Hello dialog. Only cancel on true window minimize,
  // system suspend, or user session termination.
  const bool is_zh = IsChineseUiLanguage();
  if (message == WM_SIZE && wparam == SIZE_MINIMIZED) {
    CancelActiveAuthentication(
        is_zh ? "窗口已最小化，已取消 Windows Hello 验证"
              : "Window minimized; Windows Hello verification cancelled");
  } else if (message == WM_POWERBROADCAST && wparam == PBT_APMSUSPEND) {
    CancelActiveAuthentication(
        is_zh ? "系统进入休眠，已取消 Windows Hello 验证"
              : "System suspending; Windows Hello verification cancelled");
  } else if (message == WM_ENDSESSION) {
    CancelActiveAuthentication(
        is_zh ? "系统会话结束，已取消 Windows Hello 验证"
              : "Session ending; Windows Hello verification cancelled");
  }
}

void BiometricBridge::CancelActiveAuthentication(const char* reason) noexcept {
  if (state_ == nullptr) {
    return;
  }
  ComPtr<ABI::Windows::Foundation::IAsyncInfo> to_cancel;
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> pending_res;
  {
    std::lock_guard<std::mutex> lock(state_->mutex);
    state_->active_session_id = 0;
    to_cancel = std::move(state_->active_async_info);
    pending_res = std::move(state_->active_auth_result);
  }
  if (to_cancel != nullptr) {
    (void)to_cancel->Cancel();
  }
  if (pending_res != nullptr) {
    RespondAuthOutcome(std::move(pending_res), "cancelled", reason);
  }
}

void BiometricBridge::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
        result) noexcept {
  const std::string& method = call.method_name();
  if (method == "checkAvailability") {
    HandleCheckAvailability(std::move(result));
    return;
  }
  if (method == "authenticate") {
    HandleAuthenticate(call, std::move(result));
    return;
  }
  if (method == "cancelAuthentication") {
    const bool is_zh = IsChineseUiLanguage();
    CancelActiveAuthentication(
        is_zh ? "已取消生物识别验证" : "Biometric verification cancelled");
    result->Success();
    return;
  }
  result->NotImplemented();
}

void BiometricBridge::HandleCheckAvailability(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
        result) noexcept {
  const bool is_zh = IsChineseUiLanguage();
  const char* no_hw_reason = is_zh
                                 ? "当前设备未启用或不支持 Windows Hello"
                                 : "Windows Hello is not available on this device";

  if (!ro_usable_ || state_ == nullptr || !state_->alive.load() ||
      state_->message_hwnd == nullptr) {
    RespondAvailability(std::move(result), "noHardware", no_hw_reason, false);
    return;
  }

  auto statics = AcquireVerifierStatics();
  if (statics == nullptr) {
    RespondAvailability(std::move(result), "noHardware", no_hw_reason, false);
    return;
  }

  ComPtr<AvailAsyncOp> avail_op;
  if (FAILED(statics->CheckAvailabilityAsync(
          avail_op.ReleaseAndGetAddressOf())) ||
      avail_op == nullptr) {
    RespondAvailability(std::move(result), "noHardware", no_hw_reason, false);
    return;
  }

  ComPtr<ABI::Windows::Foundation::IAsyncInfo> async_info;
  (void)avail_op.As(&async_info);

  uint64_t req_id = 0;
  {
    std::lock_guard<std::mutex> lock(state_->mutex);
    req_id = state_->next_id++;
  }

  std::shared_ptr<BridgeState> shared_state = state_;
  auto callback = [shared_state, req_id, is_zh](
                      AvailAsyncOp* completed_op,
                      WinRtAsyncStatus async_status) noexcept {
    const char* status_code = "noHardware";
    const char* reason_text =
        is_zh ? "当前设备未启用或不支持 Windows Hello"
              : "Windows Hello is not available on this device";
    bool device_secure = false;

    if (async_status == WinRtAsyncStatus::Completed &&
        completed_op != nullptr) {
      AvailEnum avail_val =
          ABI::Windows::Security::Credentials::UI::
              UserConsentVerifierAvailability_DeviceNotPresent;
      if (SUCCEEDED(completed_op->GetResults(&avail_val))) {
        switch (avail_val) {
          case ABI::Windows::Security::Credentials::UI::
              UserConsentVerifierAvailability_Available:
            status_code = "available";
            reason_text = is_zh ? "可使用 Windows Hello 解锁"
                                : "Windows Hello is ready to unlock TallyIsle";
            device_secure = true;
            break;
          case ABI::Windows::Security::Credentials::UI::
              UserConsentVerifierAvailability_NotConfiguredForUser:
            status_code = "notEnrolled";
            reason_text =
                is_zh
                    ? "尚未配置 Windows Hello，请先在系统设置中设置面容、指纹或 PIN"
                    : "Windows Hello is not configured; please set up face, fingerprint, or PIN in Windows Settings";
            device_secure = false;
            break;
          case ABI::Windows::Security::Credentials::UI::
              UserConsentVerifierAvailability_DeviceBusy:
            status_code = "temporarilyUnavailable";
            reason_text =
                is_zh ? "Windows Hello 当前正忙，请稍后重试或使用数字密码"
                      : "Windows Hello is currently busy; please retry shortly or use PIN";
            device_secure = true;
            break;
          case ABI::Windows::Security::Credentials::UI::
              UserConsentVerifierAvailability_DeviceNotPresent:
          case ABI::Windows::Security::Credentials::UI::
              UserConsentVerifierAvailability_DisabledByPolicy:
          default:
            break;
        }
      }
    }

    HWND msg_hwnd = nullptr;
    {
      std::lock_guard<std::mutex> lock(shared_state->mutex);
      if (!shared_state->alive.load()) {
        return;
      }
      for (auto it = shared_state->in_flight_availability.begin();
           it != shared_state->in_flight_availability.end(); ++it) {
        if (it->id == req_id) {
          PendingReply reply;
          reply.result = std::move(it->result);
          reply.code = status_code;
          reply.text = reason_text;
          reply.is_availability = true;
          reply.device_secure = device_secure;
          shared_state->in_flight_availability.erase(it);
          shared_state->pending_replies.push_back(std::move(reply));
          msg_hwnd = shared_state->message_hwnd;
          break;
        }
      }
    }
    if (msg_hwnd != nullptr) {
      ::PostMessageW(msg_hwnd, kWmDrainBiometricReplies, 0, 0);
    }
  };

  auto* handler =
      new (std::nothrow) AsyncCompletedHandler<AvailEnum, decltype(callback)>(
          std::move(callback));
  if (handler == nullptr) {
    if (async_info != nullptr) {
      (void)async_info->Cancel();
    }
    RespondAvailability(std::move(result), "noHardware", no_hw_reason, false);
    return;
  }

  {
    std::lock_guard<std::mutex> lock(state_->mutex);
    InFlightAvailability entry;
    entry.id = req_id;
    entry.async_info = async_info;
    entry.result = std::move(result);
    state_->in_flight_availability.push_back(std::move(entry));
  }

  const HRESULT put_hr = avail_op->put_Completed(handler);
  handler->Release();
  if (FAILED(put_hr)) {
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> recovered;
    {
      std::lock_guard<std::mutex> lock(state_->mutex);
      for (auto it = state_->in_flight_availability.begin();
           it != state_->in_flight_availability.end(); ++it) {
        if (it->id == req_id) {
          recovered = std::move(it->result);
          state_->in_flight_availability.erase(it);
          break;
        }
      }
    }
    if (async_info != nullptr) {
      (void)async_info->Cancel();
    }
    if (recovered != nullptr) {
      RespondAvailability(std::move(recovered), "noHardware", no_hw_reason,
                          false);
    }
  }
}

void BiometricBridge::HandleAuthenticate(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
        result) noexcept {
  const bool is_zh = IsChineseUiLanguage();
  CancelActiveAuthentication(
      is_zh ? "已开启新的生物识别请求"
            : "Started a new biometric authentication request");

  const char* unavail_msg =
      is_zh ? "Windows Hello 当前不可用，请使用数字密码解锁"
            : "Windows Hello is currently unavailable; please unlock with PIN";

  if (!ro_usable_ || state_ == nullptr || !state_->alive.load() ||
      state_->message_hwnd == nullptr) {
    RespondAuthOutcome(std::move(result), "unavailable", unavail_msg);
    return;
  }

  const std::string prompt_utf8 = ExtractPromptFromArgs(call.arguments(), is_zh);
  const auto wide_prompt = Utf8ToWide(prompt_utf8);
  ScopedHString prompt_hstr(wide_prompt.has_value()
                                ? *wide_prompt
                                : (is_zh ? std::wstring(L"验证身份以解锁帐屿")
                                         : std::wstring(
                                               L"Verify identity to unlock TallyIsle")));
  if (!prompt_hstr.ok()) {
    RespondAuthOutcome(std::move(result), "unavailable", unavail_msg);
    return;
  }

  auto statics = AcquireVerifierStatics();
  if (statics == nullptr) {
    RespondAuthOutcome(std::move(result), "unavailable", unavail_msg);
    return;
  }

  ComPtr<VerifyAsyncOp> verify_op;
  HRESULT req_hr = E_FAIL;
  const HWND target_hwnd = state_->host_hwnd;
  ComPtr<IUserConsentVerifierInterop> interop;
  if (target_hwnd != nullptr && ::IsWindow(target_hwnd) &&
      SUCCEEDED(statics.As(&interop)) && interop != nullptr) {
    VerifyAsyncOp* raw_op = nullptr;
    req_hr = interop->RequestVerificationForWindowAsync(
        target_hwnd, prompt_hstr.get(),
        __uuidof(ABI::Windows::Foundation::IAsyncOperation<
                 ABI::Windows::Security::Credentials::UI::
                     UserConsentVerificationResult>),
        reinterpret_cast<void**>(&raw_op));
    if (SUCCEEDED(req_hr) && raw_op != nullptr) {
      verify_op.Attach(raw_op);
    }
  }
  if (FAILED(req_hr) || verify_op == nullptr) {
    req_hr = statics->RequestVerificationAsync(
        prompt_hstr.get(), verify_op.ReleaseAndGetAddressOf());
  }
  if (FAILED(req_hr) || verify_op == nullptr) {
    RespondAuthOutcome(std::move(result), "unavailable", unavail_msg);
    return;
  }

  ComPtr<ABI::Windows::Foundation::IAsyncInfo> async_info;
  (void)verify_op.As(&async_info);

  uint64_t session_id = 0;
  {
    std::lock_guard<std::mutex> lock(state_->mutex);
    session_id = state_->next_id++;
  }

  std::shared_ptr<BridgeState> shared_state = state_;
  auto callback = [shared_state, session_id, is_zh](
                      VerifyAsyncOp* completed_op,
                      WinRtAsyncStatus async_status) noexcept {
    const char* outcome_code = "unavailable";
    const char* message_text =
        is_zh ? "Windows Hello 当前不可用，请使用数字密码解锁"
              : "Windows Hello is currently unavailable; please unlock with PIN";

    if (async_status == WinRtAsyncStatus::Canceled) {
      outcome_code = "cancelled";
      message_text =
          is_zh ? "已取消生物识别，请输入数字密码"
                : "Windows Hello verification cancelled; please enter PIN";
    } else if (async_status == WinRtAsyncStatus::Completed &&
               completed_op != nullptr) {
      VerifyEnum verify_val =
          ABI::Windows::Security::Credentials::UI::
              UserConsentVerificationResult_Canceled;
      if (SUCCEEDED(completed_op->GetResults(&verify_val))) {
        switch (verify_val) {
          case ABI::Windows::Security::Credentials::UI::
              UserConsentVerificationResult_Verified:
            outcome_code = "authenticated";
            message_text = is_zh ? "生物识别验证通过"
                                 : "Windows Hello verification succeeded";
            break;
          case ABI::Windows::Security::Credentials::UI::
              UserConsentVerificationResult_Canceled:
            outcome_code = "cancelled";
            message_text = is_zh ? "已切换为数字密码验证"
                                 : "Switched to PIN verification";
            break;
          case ABI::Windows::Security::Credentials::UI::
              UserConsentVerificationResult_RetriesExhausted:
            outcome_code = "lockout";
            message_text =
                is_zh ? "生物识别尝试次数过多，请使用数字密码解锁"
                      : "Too many Windows Hello attempts; please unlock with PIN";
            break;
          case ABI::Windows::Security::Credentials::UI::
              UserConsentVerificationResult_DeviceNotPresent:
          case ABI::Windows::Security::Credentials::UI::
              UserConsentVerificationResult_NotConfiguredForUser:
          case ABI::Windows::Security::Credentials::UI::
              UserConsentVerificationResult_DisabledByPolicy:
          case ABI::Windows::Security::Credentials::UI::
              UserConsentVerificationResult_DeviceBusy:
          default:
            outcome_code = "unavailable";
            break;
        }
      }
    }

    HWND msg_hwnd = nullptr;
    {
      std::lock_guard<std::mutex> lock(shared_state->mutex);
      if (!shared_state->alive.load()) {
        return;
      }
      if (shared_state->active_session_id != session_id ||
          shared_state->active_auth_result == nullptr) {
        return;
      }
      PendingReply reply;
      reply.result = std::move(shared_state->active_auth_result);
      reply.code = outcome_code;
      reply.text = message_text;
      reply.is_availability = false;
      shared_state->active_async_info.Reset();
      shared_state->active_session_id = 0;
      shared_state->pending_replies.push_back(std::move(reply));
      msg_hwnd = shared_state->message_hwnd;
    }
    if (msg_hwnd != nullptr) {
      ::PostMessageW(msg_hwnd, kWmDrainBiometricReplies, 0, 0);
    }
  };

  auto* handler =
      new (std::nothrow) AsyncCompletedHandler<VerifyEnum, decltype(callback)>(
          std::move(callback));
  if (handler == nullptr) {
    if (async_info != nullptr) {
      (void)async_info->Cancel();
    }
    RespondAuthOutcome(std::move(result), "unavailable", unavail_msg);
    return;
  }

  {
    std::lock_guard<std::mutex> lock(state_->mutex);
    state_->active_session_id = session_id;
    state_->active_async_info = async_info;
    state_->active_auth_result = std::move(result);
  }

  const HRESULT put_hr = verify_op->put_Completed(handler);
  handler->Release();
  if (FAILED(put_hr)) {
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> recovered;
    {
      std::lock_guard<std::mutex> lock(state_->mutex);
      if (state_->active_session_id == session_id) {
        state_->active_session_id = 0;
        state_->active_async_info.Reset();
        recovered = std::move(state_->active_auth_result);
      }
    }
    if (async_info != nullptr) {
      (void)async_info->Cancel();
    }
    if (recovered != nullptr) {
      RespondAuthOutcome(std::move(recovered), "unavailable", unavail_msg);
    }
  }
}

}  // namespace tallyisle
