#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <cctype>
#include <string>
#include <utility>
#include <vector>

#include "flutter_window.h"
#include "utils.h"
#include "win32_window.h"

namespace {

constexpr const wchar_t kSingleInstanceMutexName[] =
    L"Local\\TallyIsle_SingleInstance_Mutex";
constexpr const char kDeepLinkSchemePrefix[] = "tallyisle://";
constexpr size_t kDeepLinkSchemePrefixLen = sizeof(kDeepLinkSchemePrefix) - 1;

bool IsValidTallyIsleDeepLink(const std::string& raw) noexcept {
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

std::string ExtractInitialDeepLink(
    const std::vector<std::string>& args) noexcept {
  for (const std::string& raw : args) {
    size_t start = 0;
    while (start < raw.size() &&
           std::isspace(static_cast<unsigned char>(raw[start]))) {
      ++start;
    }
    size_t end = raw.size();
    while (end > start &&
           std::isspace(static_cast<unsigned char>(raw[end - 1]))) {
      --end;
    }
    if (end <= start) {
      continue;
    }
    const std::string trimmed = raw.substr(start, end - start);
    if (IsValidTallyIsleDeepLink(trimmed)) {
      return trimmed;
    }
  }
  return std::string();
}

void ForwardToExistingInstance(const std::string& deep_link) noexcept {
  HWND existing = ::FindWindowW(kTallyIsleWindowClassName, nullptr);
  for (int attempt = 0; existing == nullptr && attempt < 20; ++attempt) {
    ::Sleep(50);
    existing = ::FindWindowW(kTallyIsleWindowClassName, nullptr);
  }
  if (existing == nullptr) {
    return;
  }
  if (::IsIconic(existing)) {
    ::ShowWindow(existing, SW_RESTORE);
  }
  ::SetForegroundWindow(existing);

  if (deep_link.empty()) {
    return;
  }
  COPYDATASTRUCT cds{};
  cds.dwData = kTallyIsleCopyDataDeepLinkMagic;
  cds.cbData = static_cast<DWORD>(deep_link.size());
  cds.lpData = const_cast<char*>(deep_link.data());
  DWORD_PTR ignored_result = 0;
  ::SendMessageTimeoutW(existing, WM_COPYDATA, 0,
                        reinterpret_cast<LPARAM>(&cds), SMTO_ABORTIFHUNG, 2000,
                        &ignored_result);
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();
  const std::string initial_deep_link =
      ExtractInitialDeepLink(command_line_arguments);

  HANDLE instance_mutex =
      ::CreateMutexW(nullptr, FALSE, kSingleInstanceMutexName);
  if (instance_mutex != nullptr && ::GetLastError() == ERROR_ALREADY_EXISTS) {
    ForwardToExistingInstance(initial_deep_link);
    ::CloseHandle(instance_mutex);
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, initial_deep_link);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 800);
  const wchar_t* window_title =
      PRIMARYLANGID(::GetUserDefaultUILanguage()) == LANG_CHINESE
          ? L"帐屿"
          : L"TallyIsle";
  if (!window.Create(window_title, origin, size)) {
    ::CoUninitialize();
    if (instance_mutex != nullptr) {
      ::CloseHandle(instance_mutex);
    }
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  if (instance_mutex != nullptr) {
    ::CloseHandle(instance_mutex);
  }
  return EXIT_SUCCESS;
}
