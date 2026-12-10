#include "reminder_bridge.h"

#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <shellapi.h>
#include <winreg.h>
#include <roapi.h>
#include <winstring.h>
#include <wrl/client.h>
#include <windows.data.xml.dom.h>
#include <windows.foundation.collections.h>
#include <windows.foundation.h>
#include <windows.ui.notifications.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cwchar>
#include <optional>
#include <string>
#include <vector>

#ifdef _MSC_VER
#pragma comment(lib, "runtimeobject.lib")
#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "shell32.lib")
#endif

namespace tallyisle {
namespace {

using Microsoft::WRL::ComPtr;

constexpr const char kReminderChannelName[] = "com.tallyisle/reminders";
constexpr const wchar_t kAppUserModelId[] = L"com.tallyisle.app";
constexpr const wchar_t kAumidRegistrySubKey[] =
    L"Software\\Classes\\AppUserModelId\\com.tallyisle.app";
constexpr const wchar_t kProtocolCommandCheckKey[] =
    L"tallyisle\\shell\\open\\command";
constexpr const wchar_t kHkcuProtocolBaseKey[] =
    L"Software\\Classes\\tallyisle";
constexpr const wchar_t kHkcuProtocolCommandKey[] =
    L"Software\\Classes\\tallyisle\\shell\\open\\command";
constexpr const char kDefaultReminderTip[] =
    "\xE6\x98\xAF\xE6\x97\xB6\xE5\x80\x99\xE6\x9D\xA5\xE8\xAE\xB0\xE8\xB4\xA6"
    "\xE5\x95\xA6\xEF\xBC\x81";  // "是时候来记账啦！"
constexpr const char kDefaultLaunchRoute[] = "/record/new";

// 100-ns intervals between 1601-01-01T00:00:00Z and 1970-01-01T00:00:00Z.
constexpr int64_t kUnixEpochToFileTimeTicks = 116444736000000000LL;
constexpr int64_t kTicksPerMillisecond = 10000LL;
constexpr int64_t kMinFutureLeadTicks = 5000LL * kTicksPerMillisecond;
constexpr int kDailyRollingDays = 14;
constexpr int kDailyScanHorizonDays = 28;
constexpr uint8_t kAllWeekdaysMask = 0x7F;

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

class ScopedRoInit {
 public:
  ScopedRoInit() noexcept {
    hr_ = ::RoInitialize(RO_INIT_SINGLETHREADED);
    should_uninit_ = SUCCEEDED(hr_);
  }

  ~ScopedRoInit() noexcept {
    if (should_uninit_) {
      ::RoUninitialize();
    }
  }

  ScopedRoInit(const ScopedRoInit&) = delete;
  ScopedRoInit& operator=(const ScopedRoInit&) = delete;

  bool usable() const noexcept {
    return SUCCEEDED(hr_) || hr_ == RPC_E_CHANGED_MODE;
  }

 private:
  HRESULT hr_ = E_FAIL;
  bool should_uninit_ = false;
};

struct IncomingReminderSpec {
  int32_t id = 0;
  bool is_once = false;
  int hour = 20;
  int minute = 0;
  uint8_t weekdays_mask = kAllWeekdaysMask;
  int year = 0;
  int month = 0;
  int day = 0;
  int64_t fire_at_epoch_ms = 0;
  std::string title;
  std::string body;
  std::string route;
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

std::wstring XmlEscapeWide(const std::wstring& raw) noexcept {
  std::wstring out;
  out.reserve(raw.size() + 16);
  for (wchar_t ch : raw) {
    switch (ch) {
      case L'&':
        out.append(L"&amp;");
        break;
      case L'<':
        out.append(L"&lt;");
        break;
      case L'>':
        out.append(L"&gt;");
        break;
      case L'"':
        out.append(L"&quot;");
        break;
      case L'\'':
        out.append(L"&apos;");
        break;
      default:
        if (ch >= 0x20 || ch == L'\n' || ch == L'\r' || ch == L'\t') {
          out.push_back(ch);
        }
        break;
    }
  }
  return out;
}

std::string UrlEncodeComponent(const std::string& raw) noexcept {
  static constexpr const char kHex[] = "0123456789ABCDEF";
  std::string out;
  out.reserve(raw.size() * 3);
  for (unsigned char ch : raw) {
    const bool unreserved =
        (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') ||
        (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.' ||
        ch == '~';
    if (unreserved) {
      out.push_back(static_cast<char>(ch));
    } else {
      out.push_back('%');
      out.push_back(kHex[(ch >> 4) & 0x0F]);
      out.push_back(kHex[ch & 0x0F]);
    }
  }
  return out;
}

std::wstring FormatReminderGroupTag(int32_t id) noexcept {
  wchar_t buf[32] = {};
  const uint32_t positive = id < 0 ? 0U : static_cast<uint32_t>(id);
  std::swprintf(buf, sizeof(buf) / sizeof(buf[0]), L"ti_%u", positive);
  return std::wstring(buf);
}

bool WriteRegistrySz(HKEY root, const wchar_t* subkey, const wchar_t* name,
                     const std::wstring& value) noexcept {
  HKEY key = nullptr;
  const LSTATUS open_status = ::RegCreateKeyExW(
      root, subkey, 0, nullptr, REG_OPTION_NON_VOLATILE, KEY_SET_VALUE, nullptr,
      &key, nullptr);
  if (open_status != ERROR_SUCCESS || key == nullptr) {
    return false;
  }
  const DWORD byte_len =
      static_cast<DWORD>((value.size() + 1) * sizeof(wchar_t));
  const LSTATUS set_status = ::RegSetValueExW(
      key, name, 0, REG_SZ,
      static_cast<const BYTE*>(static_cast<const void*>(value.c_str())),
      byte_len);
  ::RegCloseKey(key);
  return set_status == ERROR_SUCCESS;
}

bool HasExistingProtocolRegistration() noexcept {
  HKEY key = nullptr;
  if (::RegOpenKeyExW(HKEY_CLASSES_ROOT, kProtocolCommandCheckKey, 0, KEY_READ,
                      &key) == ERROR_SUCCESS &&
      key != nullptr) {
    ::RegCloseKey(key);
    return true;
  }
  return false;
}

std::wstring GetCurrentExecutablePath() noexcept {
  std::wstring buffer(MAX_PATH, L'\0');
  for (int attempt = 0; attempt < 4; ++attempt) {
    const DWORD len = ::GetModuleFileNameW(nullptr, buffer.data(),
                                           static_cast<DWORD>(buffer.size()));
    if (len == 0) {
      return std::wstring();
    }
    if (len < buffer.size() - 1) {
      buffer.resize(len);
      return buffer;
    }
    buffer.resize(buffer.size() * 2);
  }
  return std::wstring();
}

int64_t CurrentUniversalTimeTicks() noexcept {
  FILETIME ft{};
  ::GetSystemTimeAsFileTime(&ft);
  ULARGE_INTEGER uli{};
  uli.LowPart = ft.dwLowDateTime;
  uli.HighPart = ft.dwHighDateTime;
  return static_cast<int64_t>(uli.QuadPart);
}

int DaysInCivilMonth(int year, int month) noexcept {
  switch (month) {
    case 1:
    case 3:
    case 5:
    case 7:
    case 8:
    case 10:
    case 12:
      return 31;
    case 4:
    case 6:
    case 9:
    case 11:
      return 30;
    case 2: {
      const bool leap =
          (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0);
      return leap ? 29 : 28;
    }
    default:
      return 30;
  }
}

void StepLocalDateOneDay(int* year, int* month, int* day) noexcept {
  const int max_day = DaysInCivilMonth(*year, *month);
  if (*day < max_day) {
    *day += 1;
    return;
  }
  *day = 1;
  if (*month < 12) {
    *month += 1;
  } else {
    *month = 1;
    *year += 1;
  }
}

std::optional<int64_t> LocalDateTimeToUniversalTicks(int year, int month,
                                                     int day, int hour,
                                                     int minute) noexcept {
  if (year < 1970 || year > 2100 || month < 1 || month > 12 || day < 1 ||
      day > DaysInCivilMonth(year, month)) {
    return std::nullopt;
  }
  SYSTEMTIME local_st{};
  local_st.wYear = static_cast<WORD>(year);
  local_st.wMonth = static_cast<WORD>(month);
  local_st.wDay = static_cast<WORD>(day);
  local_st.wHour = static_cast<WORD>(std::clamp(hour, 0, 23));
  local_st.wMinute = static_cast<WORD>(std::clamp(minute, 0, 59));
  local_st.wSecond = 0;
  local_st.wMilliseconds = 0;

  SYSTEMTIME utc_st{};
  if (!::TzSpecificLocalTimeToSystemTime(nullptr, &local_st, &utc_st)) {
    return std::nullopt;
  }
  FILETIME utc_ft{};
  if (!::SystemTimeToFileTime(&utc_st, &utc_ft)) {
    return std::nullopt;
  }
  ULARGE_INTEGER uli{};
  uli.LowPart = utc_ft.dwLowDateTime;
  uli.HighPart = utc_ft.dwHighDateTime;
  return static_cast<int64_t>(uli.QuadPart);
}

ComPtr<ABI::Windows::UI::Notifications::IToastNotifier> CreateAppToastNotifier()
    noexcept {
  ScopedHString mgr_class(
      RuntimeClass_Windows_UI_Notifications_ToastNotificationManager);
  ScopedHString aumid(kAppUserModelId);
  if (!mgr_class.ok() || !aumid.ok()) {
    return nullptr;
  }
  ComPtr<ABI::Windows::UI::Notifications::IToastNotificationManagerStatics>
      toast_mgr;
  if (FAILED(::RoGetActivationFactory(mgr_class.get(),
                                      IID_PPV_ARGS(&toast_mgr))) ||
      toast_mgr == nullptr) {
    return nullptr;
  }
  ComPtr<ABI::Windows::UI::Notifications::IToastNotifier> notifier;
  if (FAILED(toast_mgr->CreateToastNotifierWithId(aumid.get(), &notifier))) {
    return nullptr;
  }
  return notifier;
}

bool QueryWinRtNotificationsEnabled() noexcept {
  ScopedRoInit ro_init;
  if (!ro_init.usable()) {
    return true;
  }
  auto notifier = CreateAppToastNotifier();
  if (notifier == nullptr) {
    return true;
  }
  ABI::Windows::UI::Notifications::NotificationSetting setting =
      ABI::Windows::UI::Notifications::NotificationSetting_Enabled;
  if (FAILED(notifier->get_Setting(&setting))) {
    return true;
  }
  return setting ==
         ABI::Windows::UI::Notifications::NotificationSetting_Enabled;
}

void RemoveScheduledToasts(
    ABI::Windows::UI::Notifications::IToastNotifier* notifier,
    const std::wstring* only_matching_group) noexcept {
  if (notifier == nullptr) {
    return;
  }
  ComPtr<ABI::Windows::Foundation::Collections::IVectorView<
      ABI::Windows::UI::Notifications::ScheduledToastNotification*>>
      scheduled;
  if (FAILED(notifier->GetScheduledToastNotifications(&scheduled)) ||
      scheduled == nullptr) {
    return;
  }
  UINT32 count = 0;
  if (FAILED(scheduled->get_Size(&count)) || count == 0) {
    return;
  }

  std::vector<ComPtr<ABI::Windows::UI::Notifications::IScheduledToastNotification>>
      to_remove;
  to_remove.reserve(count);

  for (UINT32 i = 0; i < count; ++i) {
    ComPtr<ABI::Windows::UI::Notifications::IScheduledToastNotification> item;
    if (FAILED(scheduled->GetAt(i, &item)) || item == nullptr) {
      continue;
    }
    if (only_matching_group != nullptr) {
      HSTRING raw_group = nullptr;
      bool matches = false;
      ComPtr<ABI::Windows::UI::Notifications::IScheduledToastNotification2> item2;
      if (SUCCEEDED(item.As(&item2)) && item2 != nullptr &&
          SUCCEEDED(item2->get_Group(&raw_group)) && raw_group != nullptr) {
        UINT32 len = 0;
        const wchar_t* buf = ::WindowsGetStringRawBuffer(raw_group, &len);
        if (buf != nullptr &&
            only_matching_group->compare(0, only_matching_group->size(), buf,
                                         len) == 0) {
          matches = true;
        }
      }
      if (raw_group != nullptr) {
        ::WindowsDeleteString(raw_group);
      }
      if (!matches) {
        continue;
      }
    }
    to_remove.push_back(item);
  }

  for (const auto& item : to_remove) {
    notifier->RemoveFromSchedule(item.Get());
  }
}

std::wstring BuildToastXmlPayload(const IncomingReminderSpec& spec) noexcept {
  const std::string route =
      spec.route.empty() ? std::string(kDefaultLaunchRoute) : spec.route;
  const std::string launch_uri =
      "tallyisle://reminder-open?route=" + UrlEncodeComponent(route);

  const auto wide_launch = Utf8ToWide(launch_uri);
  const auto wide_title = Utf8ToWide(
      spec.title.empty() ? std::string(kDefaultReminderTip) : spec.title);
  const auto wide_body = Utf8ToWide(spec.body);
  if (!wide_launch.has_value() || !wide_title.has_value() ||
      !wide_body.has_value()) {
    return std::wstring();
  }

  std::wstring xml = L"<toast activationType=\"protocol\" launch=\"";
  xml.append(XmlEscapeWide(*wide_launch));
  xml.append(L"\"><visual><binding template=\"ToastGeneric\"><text>");
  xml.append(XmlEscapeWide(*wide_title));
  xml.append(L"</text>");
  if (!wide_body->empty()) {
    xml.append(L"<text>");
    xml.append(XmlEscapeWide(*wide_body));
    xml.append(L"</text>");
  }
  xml.append(L"</binding></visual></toast>");
  return xml;
}

ComPtr<ABI::Windows::Data::Xml::Dom::IXmlDocument> ParseWinRtXmlDocument(
    const std::wstring& xml_text) noexcept {
  if (xml_text.empty()) {
    return nullptr;
  }
  ScopedHString xml_class(RuntimeClass_Windows_Data_Xml_Dom_XmlDocument);
  ScopedHString xml_hstr(xml_text);
  if (!xml_class.ok() || !xml_hstr.ok()) {
    return nullptr;
  }
  ComPtr<IInspectable> inspectable;
  if (FAILED(::RoActivateInstance(xml_class.get(), &inspectable)) ||
      inspectable == nullptr) {
    return nullptr;
  }
  ComPtr<ABI::Windows::Data::Xml::Dom::IXmlDocument> xml_doc;
  if (FAILED(inspectable.As(&xml_doc)) || xml_doc == nullptr) {
    return nullptr;
  }
  ComPtr<ABI::Windows::Data::Xml::Dom::IXmlDocumentIO> xml_io;
  if (FAILED(inspectable.As(&xml_io)) || xml_io == nullptr) {
    return nullptr;
  }
  if (FAILED(xml_io->LoadXml(xml_hstr.get()))) {
    return nullptr;
  }
  return xml_doc;
}

void EnqueueSingleScheduledToast(
    ABI::Windows::UI::Notifications::IToastNotifier* notifier,
    ABI::Windows::UI::Notifications::IScheduledToastNotificationFactory*
        factory,
    ABI::Windows::Data::Xml::Dom::IXmlDocument* xml_doc,
    int64_t target_universal_ticks, int64_t now_universal_ticks,
    const ScopedHString& group_hstr) noexcept {
  if (target_universal_ticks <= now_universal_ticks) {
    return;
  }
  const int64_t safe_ticks =
      std::max(target_universal_ticks, now_universal_ticks + kMinFutureLeadTicks);
  ABI::Windows::Foundation::DateTime delivery_time{};
  delivery_time.UniversalTime = safe_ticks;

  ComPtr<ABI::Windows::UI::Notifications::IScheduledToastNotification> toast;
  if (FAILED(factory->CreateScheduledToastNotification(xml_doc, delivery_time,
                                                       &toast)) ||
      toast == nullptr) {
    return;
  }
  if (group_hstr.ok()) {
    ComPtr<ABI::Windows::UI::Notifications::IScheduledToastNotification2> toast2;
    if (SUCCEEDED(toast.As(&toast2)) && toast2 != nullptr) {
      toast2->put_Group(group_hstr.get());
    }
  }
  notifier->AddToSchedule(toast.Get());
}

std::optional<int64_t> ExtractEncodableInt64(
    const flutter::EncodableMap& map, const char* key) noexcept {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return std::nullopt;
  }
  if (const auto* i32 = std::get_if<int32_t>(&it->second)) {
    return static_cast<int64_t>(*i32);
  }
  if (const auto* i64 = std::get_if<int64_t>(&it->second)) {
    return *i64;
  }
  return std::nullopt;
}

std::string ExtractEncodableString(const flutter::EncodableMap& map,
                                   const char* key,
                                   const char* fallback) noexcept {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it != map.end()) {
    if (const auto* s = std::get_if<std::string>(&it->second)) {
      return *s;
    }
  }
  return std::string(fallback);
}

uint8_t ExtractWeekdaysMask(const flutter::EncodableMap& map) noexcept {
  const auto it = map.find(flutter::EncodableValue("weekdays"));
  if (it == map.end()) {
    return kAllWeekdaysMask;
  }
  const auto* list = std::get_if<flutter::EncodableList>(&it->second);
  if (list == nullptr || list->empty()) {
    return kAllWeekdaysMask;
  }
  uint8_t mask = 0;
  for (const auto& entry : *list) {
    int64_t val = 0;
    if (const auto* i32 = std::get_if<int32_t>(&entry)) {
      val = static_cast<int64_t>(*i32);
    } else if (const auto* i64 = std::get_if<int64_t>(&entry)) {
      val = *i64;
    } else {
      continue;
    }
    if (val >= 1 && val <= 7) {
      mask = static_cast<uint8_t>(mask | (1U << (val - 1)));
    }
  }
  return mask == 0 ? kAllWeekdaysMask : mask;
}

std::vector<IncomingReminderSpec> ParseReminderArguments(
    const flutter::EncodableValue* raw_args) noexcept {
  std::vector<IncomingReminderSpec> parsed;
  const auto* top_map = std::get_if<flutter::EncodableMap>(raw_args);
  if (top_map == nullptr) {
    return parsed;
  }
  const auto list_it = top_map->find(flutter::EncodableValue("reminders"));
  if (list_it == top_map->end()) {
    return parsed;
  }
  const auto* list = std::get_if<flutter::EncodableList>(&list_it->second);
  if (list == nullptr) {
    return parsed;
  }

  parsed.reserve(list->size());
  for (const auto& entry : *list) {
    const auto* item_map = std::get_if<flutter::EncodableMap>(&entry);
    if (item_map == nullptr) {
      continue;
    }
    const auto id_val = ExtractEncodableInt64(*item_map, "id");
    if (!id_val.has_value() || *id_val < 0) {
      continue;
    }

    IncomingReminderSpec spec;
    spec.id = static_cast<int32_t>(*id_val);
    const std::string kind = ExtractEncodableString(*item_map, "kind", "daily");
    spec.is_once = (kind == "once");
    spec.hour = static_cast<int>(
        std::clamp<int64_t>(ExtractEncodableInt64(*item_map, "hour").value_or(20),
                            0, 23));
    spec.minute = static_cast<int>(std::clamp<int64_t>(
        ExtractEncodableInt64(*item_map, "minute").value_or(0), 0, 59));
    spec.weekdays_mask = ExtractWeekdaysMask(*item_map);
    spec.year = static_cast<int>(
        ExtractEncodableInt64(*item_map, "year").value_or(0));
    spec.month = static_cast<int>(
        ExtractEncodableInt64(*item_map, "month").value_or(0));
    spec.day = static_cast<int>(
        ExtractEncodableInt64(*item_map, "day").value_or(0));
    spec.fire_at_epoch_ms =
        ExtractEncodableInt64(*item_map, "fireAtEpochMs").value_or(0);
    spec.title =
        ExtractEncodableString(*item_map, "title", kDefaultReminderTip);
    spec.body = ExtractEncodableString(*item_map, "body", "");
    spec.route =
        ExtractEncodableString(*item_map, "route", kDefaultLaunchRoute);
    parsed.push_back(std::move(spec));
  }
  return parsed;
}

void SyncScheduledToastsWinRt(
    const std::vector<IncomingReminderSpec>& reminders) noexcept {
  ReminderBridge::EnsureSystemRegistration();

  ScopedRoInit ro_init;
  if (!ro_init.usable()) {
    return;
  }
  auto notifier = CreateAppToastNotifier();
  if (notifier == nullptr) {
    return;
  }

  RemoveScheduledToasts(notifier.Get(), nullptr);
  if (reminders.empty()) {
    return;
  }

  ScopedHString sched_class(
      RuntimeClass_Windows_UI_Notifications_ScheduledToastNotification);
  if (!sched_class.ok()) {
    return;
  }
  ComPtr<ABI::Windows::UI::Notifications::IScheduledToastNotificationFactory>
      sched_factory;
  if (FAILED(::RoGetActivationFactory(sched_class.get(),
                                      IID_PPV_ARGS(&sched_factory))) ||
      sched_factory == nullptr) {
    return;
  }

  const int64_t now_ticks = CurrentUniversalTimeTicks();
  SYSTEMTIME local_now{};
  ::GetLocalTime(&local_now);

  for (const auto& spec : reminders) {
    const std::wstring xml_text = BuildToastXmlPayload(spec);
    auto xml_doc = ParseWinRtXmlDocument(xml_text);
    if (xml_doc == nullptr) {
      continue;
    }
    ScopedHString group_hstr(FormatReminderGroupTag(spec.id));

    if (spec.is_once) {
      int64_t target_ticks = 0;
      if (spec.fire_at_epoch_ms > 0) {
        target_ticks = spec.fire_at_epoch_ms * kTicksPerMillisecond +
                       kUnixEpochToFileTimeTicks;
      } else {
        const auto computed = LocalDateTimeToUniversalTicks(
            spec.year, spec.month, spec.day, spec.hour, spec.minute);
        if (!computed.has_value()) {
          continue;
        }
        target_ticks = *computed;
      }
      EnqueueSingleScheduledToast(notifier.Get(), sched_factory.Get(),
                                  xml_doc.Get(), target_ticks, now_ticks,
                                  group_hstr);
    } else {
      int cur_year = static_cast<int>(local_now.wYear);
      int cur_month = static_cast<int>(local_now.wMonth);
      int cur_day = static_cast<int>(local_now.wDay);
      int cur_iso_weekday = (local_now.wDayOfWeek == 0)
                                ? 7
                                : static_cast<int>(local_now.wDayOfWeek);
      const uint8_t mask =
          spec.weekdays_mask == 0 ? kAllWeekdaysMask : spec.weekdays_mask;

      int scheduled_days = 0;
      for (int step = 0;
           step <= kDailyScanHorizonDays && scheduled_days < kDailyRollingDays;
           ++step) {
        const uint8_t day_bit =
            static_cast<uint8_t>(1U << (cur_iso_weekday - 1));
        if ((mask & day_bit) != 0) {
          const auto day_ticks = LocalDateTimeToUniversalTicks(
              cur_year, cur_month, cur_day, spec.hour, spec.minute);
          if (day_ticks.has_value() && *day_ticks > now_ticks) {
            EnqueueSingleScheduledToast(notifier.Get(), sched_factory.Get(),
                                        xml_doc.Get(), *day_ticks, now_ticks,
                                        group_hstr);
            ++scheduled_days;
          }
        }
        StepLocalDateOneDay(&cur_year, &cur_month, &cur_day);
        cur_iso_weekday = (cur_iso_weekday % 7) + 1;
      }
    }
  }
}

void CancelSingleReminderWinRt(int32_t id) noexcept {
  ScopedRoInit ro_init;
  if (!ro_init.usable()) {
    return;
  }
  auto notifier = CreateAppToastNotifier();
  if (notifier == nullptr) {
    return;
  }
  const std::wstring group = FormatReminderGroupTag(id);
  RemoveScheduledToasts(notifier.Get(), &group);
}

void CancelAllRemindersWinRt() noexcept {
  ScopedRoInit ro_init;
  if (!ro_init.usable()) {
    return;
  }
  auto notifier = CreateAppToastNotifier();
  if (notifier == nullptr) {
    return;
  }
  RemoveScheduledToasts(notifier.Get(), nullptr);
}

}  // namespace

ReminderBridge::ReminderBridge() noexcept = default;

ReminderBridge::~ReminderBridge() noexcept { Detach(); }

void ReminderBridge::EnsureSystemRegistration() noexcept {
  const LANGID lang_id = ::GetUserDefaultUILanguage();
  const std::wstring display_name =
      (PRIMARYLANGID(lang_id) == LANG_CHINESE) ? L"\x5E10\x5C7F" : L"TallyIsle";
  WriteRegistrySz(HKEY_CURRENT_USER, kAumidRegistrySubKey, L"DisplayName",
                  display_name);

  const std::wstring exe_path = GetCurrentExecutablePath();
  if (!exe_path.empty()) {
    WriteRegistrySz(HKEY_CURRENT_USER, kAumidRegistrySubKey, L"IconUri",
                    exe_path);
    if (!HasExistingProtocolRegistration()) {
      WriteRegistrySz(HKEY_CURRENT_USER, kHkcuProtocolBaseKey, nullptr,
                      L"URL:TallyIsle Protocol");
      WriteRegistrySz(HKEY_CURRENT_USER, kHkcuProtocolBaseKey, L"URL Protocol",
                      L"");
      const std::wstring command = L"\"" + exe_path + L"\" \"%1\"";
      WriteRegistrySz(HKEY_CURRENT_USER, kHkcuProtocolCommandKey, nullptr,
                      command);
    }
  }
}

void ReminderBridge::Attach(flutter::BinaryMessenger* messenger) noexcept {
  Detach();
  if (messenger == nullptr) {
    return;
  }
  EnsureSystemRegistration();

  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, kReminderChannelName,
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });
}

void ReminderBridge::Detach() noexcept {
  if (channel_ != nullptr) {
    channel_->SetMethodCallHandler(nullptr);
    channel_.reset();
  }
}

void ReminderBridge::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
        result) noexcept {
  const std::string& method = call.method_name();

  if (method == "syncReminders") {
    const auto reminders = ParseReminderArguments(call.arguments());
    SyncScheduledToastsWinRt(reminders);
    result->Success();
    return;
  }

  if (method == "cancelReminder") {
    if (const auto* args =
            std::get_if<flutter::EncodableMap>(call.arguments())) {
      if (const auto id = ExtractEncodableInt64(*args, "id");
          id.has_value() && *id >= 0) {
        CancelSingleReminderWinRt(static_cast<int32_t>(*id));
      }
    }
    result->Success();
    return;
  }

  if (method == "cancelAll") {
    CancelAllRemindersWinRt();
    result->Success();
    return;
  }

  if (method == "areNotificationsEnabled") {
    result->Success(flutter::EncodableValue(QueryWinRtNotificationsEnabled()));
    return;
  }

  if (method == "requestPermission") {
    result->Success(flutter::EncodableValue(QueryWinRtNotificationsEnabled()));
    return;
  }

  if (method == "openNotificationSettings" ||
      method == "openExactAlarmSettings" ||
      method == "openBatteryOptimizationSettings" ||
      method == "openAutostartSettings") {
    ::ShellExecuteW(nullptr, L"open", L"ms-settings:notifications", nullptr,
                    nullptr, SW_SHOWNORMAL);
    result->Success();
    return;
  }

  if (method == "getDeliveryDiagnostics") {
    const bool enabled = QueryWinRtNotificationsEnabled();
    flutter::EncodableMap map;
    map[flutter::EncodableValue("notificationsEnabled")] =
        flutter::EncodableValue(enabled);
    map[flutter::EncodableValue("exactAlarmGranted")] =
        flutter::EncodableValue(true);
    map[flutter::EncodableValue("ignoringBatteryOptimizations")] =
        flutter::EncodableValue(true);
    map[flutter::EncodableValue("canOpenOemAutostart")] =
        flutter::EncodableValue(false);
    map[flutter::EncodableValue("isSandboxedLinux")] =
        flutter::EncodableValue(false);
    map[flutter::EncodableValue("agentReminderDenied")] =
        flutter::EncodableValue(false);
    result->Success(flutter::EncodableValue(map));
    return;
  }

  if (method == "consumePendingLaunchRoute") {
    if (pending_launch_route_.empty()) {
      result->Success();
    } else {
      const std::string route = pending_launch_route_;
      pending_launch_route_.clear();
      result->Success(flutter::EncodableValue(route));
    }
    return;
  }

  result->NotImplemented();
}

}  // namespace tallyisle
