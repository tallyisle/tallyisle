#include "reminder_bridge.h"

#include <errno.h>
#include <fcntl.h>
#include <gio/gio.h>
#include <glib.h>
#include <glib/gstdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <string>
#include <vector>

struct _TallyIsleReminderBridge {
  FlMethodChannel* channel;
  gchar* pending_launch_route;
  guint in_process_timer_id;
};

namespace {

constexpr const gchar* kAppId = "com.tallyisle.app";
constexpr const gchar* kReminderChannelName = "com.tallyisle/reminders";
constexpr const gchar* kStoreFileName = "reminders_linux.ini";
constexpr const gchar* kMetaGroup = "meta";
constexpr const gchar* kServiceFileName = "tallyisle-reminder.service";
constexpr const gchar* kTimerFileName = "tallyisle-reminder.timer";
constexpr const gchar* kDefaultReminderTip = "是时候来记账啦！";
constexpr const gchar* kDefaultLaunchRoute = "/record/new";
constexpr gint64 kOnceGraceWindowMs = 24LL * 60LL * 60LL * 1000LL;
constexpr gint kAllWeekdaysMask = 0x7F;

struct LinuxReminderEntry {
  gint id = 0;
  bool is_once = false;
  gint hour = 20;
  gint minute = 0;
  gint weekdays_mask = kAllWeekdaysMask;
  gint year = 0;
  gint month = 0;
  gint day = 0;
  gint64 fire_at_ms = 0;
  gint64 next_fire_ms = 0;
  bool fired = false;
  std::string title;
  std::string body;
  std::string route;
};

gint normalize_weekdays_mask(gint raw_mask) {
  const gint masked = raw_mask & kAllWeekdaysMask;
  return masked == 0 ? kAllWeekdaysMask : masked;
}

gint64 current_epoch_ms() { return g_get_real_time() / 1000; }

gboolean is_sandboxed_linux() {
  if (g_file_test("/.flatpak-info", G_FILE_TEST_EXISTS)) {
    return TRUE;
  }
  const gchar* flatpak_id = g_getenv("FLATPAK_ID");
  if (flatpak_id != nullptr && flatpak_id[0] != '\0') {
    return TRUE;
  }
  const gchar* snap_dir = g_getenv("SNAP");
  if (snap_dir != nullptr && snap_dir[0] != '\0') {
    return TRUE;
  }
  const gchar* snap_name = g_getenv("SNAP_NAME");
  if (snap_name != nullptr && snap_name[0] != '\0') {
    return TRUE;
  }
  return FALSE;
}

const gchar* resolve_app_display_name() {
  const gchar* const* languages = g_get_language_names();
  if (languages != nullptr) {
    for (const gchar* const* it = languages; *it != nullptr; ++it) {
      const gchar* lang = *it;
      if (lang[0] == '\0') {
        continue;
      }
      if (g_ascii_strcasecmp(lang, "C") == 0 ||
          g_ascii_strcasecmp(lang, "POSIX") == 0) {
        break;
      }
      if (g_ascii_strncasecmp(lang, "zh", 2) == 0 &&
          (lang[2] == '\0' || lang[2] == '_' || lang[2] == '-' ||
           lang[2] == '.' || lang[2] == '@')) {
        return "帐屿";
      }
      break;
    }
  }
  return "TallyIsle";
}

gint64 compute_local_epoch_ms(gint year,
                              gint month,
                              gint day,
                              gint hour,
                              gint minute) {
  if (year < 1970 || year > 2100 || month < 1 || month > 12 || day < 1 ||
      day > 31) {
    return 0;
  }
  g_autoptr(GDateTime) dt = g_date_time_new_local(
      year, month, day, std::max(0, std::min(23, hour)),
      std::max(0, std::min(59, minute)), 0.0);
  if (dt == nullptr) {
    return 0;
  }
  return g_date_time_to_unix(dt) * 1000LL;
}

gint64 compute_next_daily_epoch_ms(gint hour,
                                   gint minute,
                                   gint weekdays_mask,
                                   gint64 now_ms) {
  g_autoptr(GDateTime) now_dt =
      g_date_time_new_from_unix_local(now_ms / 1000LL);
  if (now_dt == nullptr) {
    now_dt = g_date_time_new_now_local();
  }
  if (now_dt == nullptr) {
    return now_ms + 60000LL;
  }

  const gint clamped_hour = std::max(0, std::min(23, hour));
  const gint clamped_min = std::max(0, std::min(59, minute));
  const gint mask = normalize_weekdays_mask(weekdays_mask);

  for (gint offset = 0; offset <= 7; ++offset) {
    g_autoptr(GDateTime) day_dt =
        offset == 0 ? g_date_time_ref(now_dt)
                    : g_date_time_add_days(now_dt, offset);
    if (day_dt == nullptr) {
      continue;
    }
    g_autoptr(GDateTime) candidate = g_date_time_new_local(
        g_date_time_get_year(day_dt), g_date_time_get_month(day_dt),
        g_date_time_get_day_of_month(day_dt), clamped_hour, clamped_min, 0.0);
    if (candidate == nullptr) {
      continue;
    }
    const gint64 candidate_ms = g_date_time_to_unix(candidate) * 1000LL;
    if (candidate_ms <= now_ms) {
      continue;
    }
    const gint iso_weekday = g_date_time_get_day_of_week(candidate);
    if (iso_weekday >= 1 && iso_weekday <= 7 &&
        ((mask & (1 << (iso_weekday - 1))) != 0)) {
      return candidate_ms;
    }
  }
  return now_ms + 86400000LL;
}

gchar* build_store_file_path() {
  return g_build_filename(g_get_user_data_dir(), kAppId, kStoreFileName,
                          nullptr);
}

std::string group_name_for_id(gint id) {
  g_autofree gchar* formatted = g_strdup_printf("reminder_%d", id);
  return std::string(formatted != nullptr ? formatted : "reminder_0");
}

std::vector<LinuxReminderEntry> load_persisted_entries() {
  std::vector<LinuxReminderEntry> out;
  g_autofree gchar* path = build_store_file_path();
  g_autoptr(GKeyFile) key_file = g_key_file_new();
  if (!g_key_file_load_from_file(key_file, path, G_KEY_FILE_NONE, nullptr)) {
    return out;
  }

  gsize id_count = 0;
  GError* err = nullptr;
  g_autofree gint* ids =
      g_key_file_get_integer_list(key_file, kMetaGroup, "ids", &id_count, &err);
  g_clear_error(&err);
  if (ids == nullptr || id_count == 0) {
    return out;
  }

  out.reserve(id_count);
  for (gsize i = 0; i < id_count; ++i) {
    const gint id = ids[i];
    if (id < 0) {
      continue;
    }
    const std::string group = group_name_for_id(id);
    if (!g_key_file_has_group(key_file, group.c_str())) {
      continue;
    }

    LinuxReminderEntry entry;
    entry.id = id;

    g_autofree gchar* raw_kind =
        g_key_file_get_string(key_file, group.c_str(), "kind", nullptr);
    entry.is_once = (raw_kind != nullptr && g_strcmp0(raw_kind, "once") == 0);

    entry.hour = std::max(
        0, std::min(23, g_key_file_get_integer(key_file, group.c_str(), "hour",
                                               nullptr)));
    entry.minute = std::max(
        0, std::min(59, g_key_file_get_integer(key_file, group.c_str(),
                                               "minute", nullptr)));
    GError* mask_err = nullptr;
    const gint raw_mask = g_key_file_get_integer(key_file, group.c_str(),
                                                 "weekdays_mask", &mask_err);
    if (mask_err != nullptr) {
      g_clear_error(&mask_err);
      entry.weekdays_mask = kAllWeekdaysMask;
    } else {
      entry.weekdays_mask = normalize_weekdays_mask(raw_mask);
    }
    entry.year =
        g_key_file_get_integer(key_file, group.c_str(), "year", nullptr);
    entry.month =
        g_key_file_get_integer(key_file, group.c_str(), "month", nullptr);
    entry.day = g_key_file_get_integer(key_file, group.c_str(), "day", nullptr);
    entry.fire_at_ms =
        g_key_file_get_int64(key_file, group.c_str(), "fire_at_ms", nullptr);
    entry.next_fire_ms =
        g_key_file_get_int64(key_file, group.c_str(), "next_fire_ms", nullptr);
    entry.fired =
        g_key_file_get_boolean(key_file, group.c_str(), "fired", nullptr) ==
        TRUE;

    g_autofree gchar* raw_title =
        g_key_file_get_string(key_file, group.c_str(), "title", nullptr);
    entry.title =
        (raw_title != nullptr && raw_title[0] != '\0') ? raw_title
                                                       : kDefaultReminderTip;

    g_autofree gchar* raw_body =
        g_key_file_get_string(key_file, group.c_str(), "body", nullptr);
    entry.body = raw_body != nullptr ? raw_body : "";

    g_autofree gchar* raw_route =
        g_key_file_get_string(key_file, group.c_str(), "route", nullptr);
    entry.route =
        (raw_route != nullptr && raw_route[0] != '\0') ? raw_route
                                                       : kDefaultLaunchRoute;

    out.push_back(std::move(entry));
  }
  return out;
}

bool write_all_and_sync_fd(gint fd, const gchar* data, gsize length) {
  gsize written = 0;
  while (written < length) {
    const ssize_t n = write(fd, data + written, length - written);
    if (n < 0) {
      if (errno == EINTR) {
        continue;
      }
      return false;
    }
    if (n == 0) {
      return false;
    }
    written += static_cast<gsize>(n);
  }
  if (fchmod(fd, 0600) != 0) {
    return false;
  }
  if (fsync(fd) != 0) {
    return false;
  }
  return true;
}

void save_persisted_entries(const std::vector<LinuxReminderEntry>& entries) {
  g_autofree gchar* data_dir =
      g_build_filename(g_get_user_data_dir(), kAppId, nullptr);
  if (g_mkdir_with_parents(data_dir, 0700) != 0) {
    return;
  }
  (void)g_chmod(data_dir, 0700);

  g_autoptr(GKeyFile) key_file = g_key_file_new();
  std::vector<gint> ids;
  ids.reserve(entries.size());

  for (const auto& entry : entries) {
    ids.push_back(entry.id);
    const std::string group = group_name_for_id(entry.id);
    g_key_file_set_integer(key_file, group.c_str(), "id", entry.id);
    g_key_file_set_string(key_file, group.c_str(), "kind",
                          entry.is_once ? "once" : "daily");
    g_key_file_set_integer(key_file, group.c_str(), "hour", entry.hour);
    g_key_file_set_integer(key_file, group.c_str(), "minute", entry.minute);
    g_key_file_set_integer(key_file, group.c_str(), "weekdays_mask",
                           normalize_weekdays_mask(entry.weekdays_mask));
    g_key_file_set_integer(key_file, group.c_str(), "year", entry.year);
    g_key_file_set_integer(key_file, group.c_str(), "month", entry.month);
    g_key_file_set_integer(key_file, group.c_str(), "day", entry.day);
    g_key_file_set_int64(key_file, group.c_str(), "fire_at_ms",
                         entry.fire_at_ms);
    g_key_file_set_int64(key_file, group.c_str(), "next_fire_ms",
                         entry.next_fire_ms);
    g_key_file_set_boolean(key_file, group.c_str(), "fired",
                           entry.fired ? TRUE : FALSE);
    g_key_file_set_string(key_file, group.c_str(), "title",
                          entry.title.c_str());
    g_key_file_set_string(key_file, group.c_str(), "body", entry.body.c_str());
    g_key_file_set_string(key_file, group.c_str(), "route",
                          entry.route.c_str());
  }

  if (!ids.empty()) {
    g_key_file_set_integer_list(key_file, kMetaGroup, "ids", ids.data(),
                                ids.size());
  } else {
    g_key_file_set_string(key_file, kMetaGroup, "empty", "true");
  }

  gsize raw_len = 0;
  g_autofree gchar* raw_data = g_key_file_to_data(key_file, &raw_len, nullptr);
  if (raw_data == nullptr) {
    return;
  }

  g_autofree gchar* path = build_store_file_path();
  g_autofree gchar* tmp_path = g_strdup_printf("%s.tmp.XXXXXX", path);
  const gint tmp_fd =
      g_mkstemp_full(tmp_path, O_WRONLY | O_CREAT | O_EXCL, 0600);
  if (tmp_fd < 0) {
    return;
  }
  const bool wrote_ok = write_all_and_sync_fd(tmp_fd, raw_data, raw_len);
  const int close_rc = close(tmp_fd);
  if (!wrote_ok || close_rc != 0 || g_chmod(tmp_path, 0600) != 0 ||
      g_rename(tmp_path, path) != 0) {
    (void)g_unlink(tmp_path);
    return;
  }
  (void)g_chmod(path, 0600);
}

gint64 compute_earliest_pending_ms(
    const std::vector<LinuxReminderEntry>& entries,
    gint64 now_ms) {
  gint64 earliest = 0;
  for (const auto& entry : entries) {
    gint64 candidate = 0;
    if (entry.is_once) {
      if (entry.fired || entry.fire_at_ms <= 0) {
        continue;
      }
      candidate = entry.fire_at_ms;
    } else {
      candidate = entry.next_fire_ms > now_ms
                      ? entry.next_fire_ms
                      : compute_next_daily_epoch_ms(
                            entry.hour, entry.minute, entry.weekdays_mask,
                            now_ms);
    }
    if (candidate <= 0) {
      continue;
    }
    if (earliest == 0 || candidate < earliest) {
      earliest = candidate;
    }
  }
  return earliest;
}

bool has_unsafe_unit_chars(const gchar* s) {
  if (s == nullptr) {
    return true;
  }
  for (const gchar* p = s; *p != '\0'; ++p) {
    const unsigned char c = static_cast<unsigned char>(*p);
    if (c < 0x20U || c == 0x7fU) {
      return true;
    }
  }
  return false;
}

bool is_usable_executable_file(const gchar* candidate) {
  if (candidate == nullptr || candidate[0] == '\0' ||
      !g_path_is_absolute(candidate) || has_unsafe_unit_chars(candidate)) {
    return false;
  }
  return g_file_test(candidate, G_FILE_TEST_IS_REGULAR) &&
         g_file_test(candidate, G_FILE_TEST_IS_EXECUTABLE);
}

bool is_proc_exe_in_appimage_mount(const gchar* proc_exe,
                                   const gchar* appdir_env) {
  if (proc_exe == nullptr || proc_exe[0] == '\0') {
    return true;
  }
  if (appdir_env != nullptr && appdir_env[0] == '/') {
    gsize dir_len = strlen(appdir_env);
    while (dir_len > 1 && appdir_env[dir_len - 1] == '/') {
      --dir_len;
    }
    if (dir_len > 1 && strncmp(proc_exe, appdir_env, dir_len) == 0 &&
        proc_exe[dir_len] == '/') {
      return true;
    }
  }
  return strstr(proc_exe, "/.mount_") != nullptr ||
         strstr(proc_exe, "/appimage_extracted_") != nullptr ||
         strstr(proc_exe, "/squashfs-root/") != nullptr;
}

gchar* resolve_self_executable_path() {
  g_autofree gchar* proc_exe = g_file_read_link("/proc/self/exe", nullptr);
  const gchar* appimage_env = g_getenv("APPIMAGE");
  const gchar* appdir_env = g_getenv("APPDIR");
  if (is_proc_exe_in_appimage_mount(proc_exe, appdir_env) &&
      is_usable_executable_file(appimage_env)) {
    return g_strdup(appimage_env);
  }

  if (proc_exe == nullptr || proc_exe[0] == '\0') {
    return nullptr;
  }
  constexpr const gchar* kDeletedSuffix = " (deleted)";
  const gsize proc_len = strlen(proc_exe);
  const gsize suffix_len = strlen(kDeletedSuffix);
  if (proc_len > suffix_len &&
      g_strcmp0(proc_exe + proc_len - suffix_len, kDeletedSuffix) == 0) {
    g_autofree gchar* stripped = g_strndup(proc_exe, proc_len - suffix_len);
    if (is_usable_executable_file(stripped)) {
      return g_steal_pointer(&stripped);
    }
    return nullptr;
  }
  if (!is_usable_executable_file(proc_exe)) {
    return nullptr;
  }
  return g_steal_pointer(&proc_exe);
}

std::string escape_systemd_exec_path(const gchar* raw_path) {
  std::string escaped = "\"";
  for (const gchar* p = raw_path; p != nullptr && *p != '\0'; ++p) {
    if (*p == '%') {
      escaped.append("%%");
      continue;
    }
    if (*p == '\\' || *p == '"') {
      escaped.push_back('\\');
    }
    escaped.push_back(*p);
  }
  escaped.push_back('"');
  return escaped;
}

void run_subprocess_argv(const gchar* const* argv, bool wait_for_exit) {
  GSubprocessFlags flags = static_cast<GSubprocessFlags>(
      G_SUBPROCESS_FLAGS_STDOUT_SILENCE | G_SUBPROCESS_FLAGS_STDERR_SILENCE);
  g_autoptr(GError) err = nullptr;
  g_autoptr(GSubprocess) proc = g_subprocess_newv(argv, flags, &err);
  if (proc != nullptr && wait_for_exit) {
    g_subprocess_wait(proc, nullptr, nullptr);
  }
}

void run_systemctl_command(const gchar* subcmd,
                           const gchar* unit_or_null,
                           bool synchronous) {
  g_autofree gchar* systemctl_bin = g_find_program_in_path("systemctl");
  if (systemctl_bin == nullptr) {
    return;
  }

  const gchar* argv_two[] = {systemctl_bin, "--user", subcmd, nullptr};
  const gchar* argv_three[] = {systemctl_bin, "--user", subcmd, unit_or_null,
                               nullptr};
  const gchar* argv_enable_now[] = {systemctl_bin, "--user", "enable", "--now",
                                    unit_or_null,  nullptr};

  const gchar* const* chosen_argv = argv_two;
  if (g_strcmp0(subcmd, "enable-now") == 0 && unit_or_null != nullptr) {
    chosen_argv = argv_enable_now;
  } else if (unit_or_null != nullptr) {
    chosen_argv = argv_three;
  }

  run_subprocess_argv(chosen_argv, synchronous);
}

void run_systemctl_refresh_async(bool has_active_timer) {
  g_autofree gchar* sh_bin = g_find_program_in_path("sh");
  g_autofree gchar* systemctl_bin = g_find_program_in_path("systemctl");
  if (sh_bin == nullptr || systemctl_bin == nullptr) {
    return;
  }
  const gchar* script =
      has_active_timer
          ? "systemctl --user daemon-reload >/dev/null 2>&1 && "
            "systemctl --user enable --now tallyisle-reminder.timer >/dev/null "
            "2>&1 && "
            "systemctl --user restart tallyisle-reminder.timer >/dev/null 2>&1"
          : "systemctl --user disable --now tallyisle-reminder.timer "
            ">/dev/null 2>&1; "
            "systemctl --user daemon-reload >/dev/null 2>&1";
  const gchar* argv[] = {sh_bin, "-c", script, nullptr};
  run_subprocess_argv(argv, false);
}

void sync_systemd_user_timer(const std::vector<LinuxReminderEntry>& entries,
                             gint64 now_ms,
                             bool synchronous_systemctl) {
  if (is_sandboxed_linux()) {
    return;
  }
  g_autofree gchar* exe_path = resolve_self_executable_path();
  if (exe_path == nullptr || exe_path[0] == '\0') {
    return;
  }

  g_autofree gchar* systemd_dir =
      g_build_filename(g_get_user_config_dir(), "systemd", "user", nullptr);
  if (g_mkdir_with_parents(systemd_dir, 0700) != 0) {
    return;
  }

  g_autofree gchar* service_path =
      g_build_filename(systemd_dir, kServiceFileName, nullptr);
  g_autofree gchar* timer_path =
      g_build_filename(systemd_dir, kTimerFileName, nullptr);

  const gint64 earliest_ms = compute_earliest_pending_ms(entries, now_ms);
  if (earliest_ms <= 0) {
    if (synchronous_systemctl) {
      run_systemctl_command("disable", kTimerFileName, true);
      run_systemctl_command("stop", kTimerFileName, true);
      g_unlink(timer_path);
      run_systemctl_command("daemon-reload", nullptr, true);
    } else {
      g_unlink(timer_path);
      run_systemctl_refresh_async(false);
    }
    return;
  }

  const gint64 safe_target_ms = std::max<gint64>(earliest_ms, now_ms + 5000);
  g_autoptr(GDateTime) target_dt =
      g_date_time_new_from_unix_local(safe_target_ms / 1000LL);
  if (target_dt == nullptr) {
    return;
  }

  const std::string escaped_exe = escape_systemd_exec_path(exe_path);
  g_autofree gchar* service_contents = g_strdup_printf(
      "[Unit]\n"
      "Description=TallyIsle Offline Bookkeeping Reminder\n\n"
      "[Service]\n"
      "Type=oneshot\n"
      "ExecStart=%s --fire-due-reminders\n",
      escaped_exe.c_str());

  g_autofree gchar* on_calendar = g_strdup_printf(
      "%04d-%02d-%02d %02d:%02d:%02d", g_date_time_get_year(target_dt),
      g_date_time_get_month(target_dt), g_date_time_get_day_of_month(target_dt),
      g_date_time_get_hour(target_dt), g_date_time_get_minute(target_dt),
      g_date_time_get_second(target_dt));

  g_autofree gchar* timer_contents = g_strdup_printf(
      "[Unit]\n"
      "Description=TallyIsle Scheduled Reminder Timer\n\n"
      "[Timer]\n"
      "OnCalendar=%s\n"
      "Persistent=true\n"
      "AccuracySec=15s\n"
      "Unit=%s\n\n"
      "[Install]\n"
      "WantedBy=timers.target\n",
      on_calendar, kServiceFileName);

  if (!g_file_set_contents(service_path, service_contents, -1, nullptr) ||
      !g_file_set_contents(timer_path, timer_contents, -1, nullptr)) {
    return;
  }

  if (synchronous_systemctl) {
    run_systemctl_command("daemon-reload", nullptr, true);
    run_systemctl_command("enable-now", kTimerFileName, true);
    run_systemctl_command("restart", kTimerFileName, true);
  } else {
    run_systemctl_refresh_async(true);
  }
}

void send_dbus_notification(GDBusConnection* connection,
                            const LinuxReminderEntry& entry) {
  if (connection == nullptr) {
    return;
  }

  GVariantBuilder actions_builder;
  g_variant_builder_init(&actions_builder, G_VARIANT_TYPE("as"));

  GVariantBuilder hints_builder;
  g_variant_builder_init(&hints_builder, G_VARIANT_TYPE("a{sv}"));
  g_variant_builder_add(&hints_builder, "{sv}", "desktop-entry",
                        g_variant_new_string(kAppId));
  g_variant_builder_add(&hints_builder, "{sv}", "urgency",
                        g_variant_new_byte(1));
  g_variant_builder_add(&hints_builder, "{sv}", "category",
                        g_variant_new_string("reminder"));

  const guint32 replaces_id =
      entry.id > 0 ? static_cast<guint32>(entry.id) : 0U;
  const gchar* summary =
      entry.title.empty() ? kDefaultReminderTip : entry.title.c_str();
  const gchar* body = entry.body.c_str();

  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
      connection, "org.freedesktop.Notifications",
      "/org/freedesktop/Notifications", "org.freedesktop.Notifications",
      "Notify",
      g_variant_new("(susssasa{sv}i)", resolve_app_display_name(), replaces_id,
                    kAppId, summary, body, &actions_builder, &hints_builder,
                    -1),
      G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, 3000, nullptr, &error);
  (void)reply;
}

bool check_dbus_notifications_available() {
  g_autoptr(GError) error = nullptr;
  g_autoptr(GDBusConnection) conn =
      g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &error);
  if (conn == nullptr) {
    return false;
  }
  g_autoptr(GError) call_error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
      conn, "org.freedesktop.Notifications", "/org/freedesktop/Notifications",
      "org.freedesktop.Notifications", "GetServerInformation", nullptr,
      G_VARIANT_TYPE("(ssss)"), G_DBUS_CALL_FLAGS_NONE, 1500, nullptr,
      &call_error);
  return reply != nullptr && call_error == nullptr;
}

void process_and_deliver_due_reminders(bool synchronous_systemctl) {
  std::vector<LinuxReminderEntry> entries = load_persisted_entries();
  if (entries.empty()) {
    return;
  }

  const gint64 now_ms = current_epoch_ms();
  std::vector<LinuxReminderEntry> due_to_fire;
  std::vector<LinuxReminderEntry> updated_entries;
  updated_entries.reserve(entries.size());
  bool mutated = false;

  for (auto& entry : entries) {
    if (entry.is_once) {
      if (entry.fired || entry.fire_at_ms <= 0) {
        mutated = true;
        continue;
      }
      if (entry.fire_at_ms <= now_ms) {
        if (now_ms - entry.fire_at_ms <= kOnceGraceWindowMs) {
          due_to_fire.push_back(entry);
        }
        entry.fired = true;
        mutated = true;
        // Omit completed one-shot entries so the INI file stays compact.
        continue;
      }
      updated_entries.push_back(std::move(entry));
    } else {
      if (entry.next_fire_ms <= 0) {
        entry.next_fire_ms = compute_next_daily_epoch_ms(
            entry.hour, entry.minute, entry.weekdays_mask, now_ms);
        mutated = true;
      } else if (entry.next_fire_ms <= now_ms) {
        due_to_fire.push_back(entry);
        entry.next_fire_ms = compute_next_daily_epoch_ms(
            entry.hour, entry.minute, entry.weekdays_mask, now_ms);
        mutated = true;
      }
      updated_entries.push_back(std::move(entry));
    }
  }

  if (!due_to_fire.empty()) {
    g_autoptr(GError) bus_err = nullptr;
    g_autoptr(GDBusConnection) conn =
        g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &bus_err);
    if (conn != nullptr) {
      for (const auto& item : due_to_fire) {
        send_dbus_notification(conn, item);
      }
    }
  }

  if (mutated) {
    save_persisted_entries(updated_entries);
    sync_systemd_user_timer(updated_entries, now_ms, synchronous_systemctl);
  }
}

gint64 extract_fl_int64(FlValue* map, const gchar* key, gint64 fallback) {
  FlValue* val = fl_value_lookup_string(map, key);
  if (val != nullptr && fl_value_get_type(val) == FL_VALUE_TYPE_INT) {
    return fl_value_get_int(val);
  }
  return fallback;
}

std::string extract_fl_string(FlValue* map,
                              const gchar* key,
                              const gchar* fallback) {
  FlValue* val = fl_value_lookup_string(map, key);
  if (val != nullptr && fl_value_get_type(val) == FL_VALUE_TYPE_STRING) {
    const gchar* s = fl_value_get_string(val);
    if (s != nullptr) {
      return std::string(s);
    }
  }
  return std::string(fallback);
}

gint extract_fl_weekdays_mask(FlValue* map) {
  FlValue* val = fl_value_lookup_string(map, "weekdays");
  if (val == nullptr || fl_value_get_type(val) != FL_VALUE_TYPE_LIST) {
    return kAllWeekdaysMask;
  }
  const gsize len = fl_value_get_length(val);
  gint mask = 0;
  for (gsize i = 0; i < len; ++i) {
    FlValue* elem = fl_value_get_list_value(val, i);
    if (elem != nullptr && fl_value_get_type(elem) == FL_VALUE_TYPE_INT) {
      const gint64 day = fl_value_get_int(elem);
      if (day >= 1 && day <= 7) {
        mask |= (1 << static_cast<gint>(day - 1));
      }
    }
  }
  return normalize_weekdays_mask(mask);
}

std::vector<LinuxReminderEntry> parse_incoming_fl_reminders(FlValue* args,
                                                            gint64 now_ms) {
  std::vector<LinuxReminderEntry> parsed;
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return parsed;
  }
  FlValue* list = fl_value_lookup_string(args, "reminders");
  if (list == nullptr || fl_value_get_type(list) != FL_VALUE_TYPE_LIST) {
    return parsed;
  }

  const gsize len = fl_value_get_length(list);
  parsed.reserve(len);
  for (gsize i = 0; i < len; ++i) {
    FlValue* item = fl_value_get_list_value(list, i);
    if (item == nullptr || fl_value_get_type(item) != FL_VALUE_TYPE_MAP) {
      continue;
    }
    const gint64 id_val = extract_fl_int64(item, "id", -1);
    if (id_val < 0) {
      continue;
    }

    LinuxReminderEntry entry;
    entry.id = static_cast<gint>(id_val);
    const std::string kind = extract_fl_string(item, "kind", "daily");
    entry.is_once = (kind == "once");
    entry.hour = static_cast<gint>(
        std::max<gint64>(0, std::min<gint64>(23, extract_fl_int64(item, "hour", 20))));
    entry.minute = static_cast<gint>(
        std::max<gint64>(0, std::min<gint64>(59, extract_fl_int64(item, "minute", 0))));
    entry.weekdays_mask = extract_fl_weekdays_mask(item);
    entry.year = static_cast<gint>(extract_fl_int64(item, "year", 0));
    entry.month = static_cast<gint>(extract_fl_int64(item, "month", 0));
    entry.day = static_cast<gint>(extract_fl_int64(item, "day", 0));
    entry.fire_at_ms = extract_fl_int64(item, "fireAtEpochMs", 0);

    if (entry.is_once) {
      if (entry.fire_at_ms <= 0) {
        entry.fire_at_ms = compute_local_epoch_ms(entry.year, entry.month,
                                                  entry.day, entry.hour,
                                                  entry.minute);
      }
      if (entry.fire_at_ms <= now_ms) {
        continue;
      }
      entry.next_fire_ms = entry.fire_at_ms;
    } else {
      entry.next_fire_ms = compute_next_daily_epoch_ms(
          entry.hour, entry.minute, entry.weekdays_mask, now_ms);
    }

    entry.title = extract_fl_string(item, "title", kDefaultReminderTip);
    if (entry.title.empty()) {
      entry.title = kDefaultReminderTip;
    }
    entry.body = extract_fl_string(item, "body", "");
    entry.route = extract_fl_string(item, "route", kDefaultLaunchRoute);
    if (entry.route.empty()) {
      entry.route = kDefaultLaunchRoute;
    }
    parsed.push_back(std::move(entry));
  }
  return parsed;
}

void try_open_linux_notification_settings() {
  g_autofree gchar* gnome_bin = g_find_program_in_path("gnome-control-center");
  if (gnome_bin != nullptr) {
    const gchar* gnome_argv[] = {gnome_bin, "notifications", nullptr};
    run_subprocess_argv(gnome_argv, false);
    return;
  }
  g_autofree gchar* kde_bin = g_find_program_in_path("systemsettings");
  if (kde_bin != nullptr) {
    const gchar* kde_argv[] = {kde_bin, "kcm_notifications", nullptr};
    run_subprocess_argv(kde_argv, false);
  }
}

gboolean in_process_reminder_tick_cb(gpointer user_data) {
  (void)user_data;
  process_and_deliver_due_reminders(false);
  return G_SOURCE_CONTINUE;
}

void reminder_method_call_cb(FlMethodChannel* channel,
                             FlMethodCall* method_call,
                             gpointer user_data) {
  (void)channel;
  TallyIsleReminderBridge* self =
      static_cast<TallyIsleReminderBridge*>(user_data);
  const gchar* name = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;

  if (g_strcmp0(name, "syncReminders") == 0) {
    const gint64 now_ms = current_epoch_ms();
    std::vector<LinuxReminderEntry> incoming =
        parse_incoming_fl_reminders(args, now_ms);
    save_persisted_entries(incoming);
    sync_systemd_user_timer(incoming, now_ms, false);
    g_autoptr(FlValue) null_val = fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(null_val));
  } else if (g_strcmp0(name, "cancelReminder") == 0) {
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      const gint64 target_id = extract_fl_int64(args, "id", -1);
      if (target_id >= 0) {
        std::vector<LinuxReminderEntry> existing = load_persisted_entries();
        existing.erase(
            std::remove_if(existing.begin(), existing.end(),
                           [target_id](const LinuxReminderEntry& e) {
                             return e.id == static_cast<gint>(target_id);
                           }),
            existing.end());
        const gint64 now_ms = current_epoch_ms();
        save_persisted_entries(existing);
        sync_systemd_user_timer(existing, now_ms, false);
      }
    }
    g_autoptr(FlValue) null_val = fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(null_val));
  } else if (g_strcmp0(name, "cancelAll") == 0) {
    const std::vector<LinuxReminderEntry> empty_entries;
    save_persisted_entries(empty_entries);
    sync_systemd_user_timer(empty_entries, current_epoch_ms(), false);
    g_autoptr(FlValue) null_val = fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(null_val));
  } else if (g_strcmp0(name, "areNotificationsEnabled") == 0 ||
             g_strcmp0(name, "requestPermission") == 0) {
    const bool enabled = check_dbus_notifications_available();
    g_autoptr(FlValue) val = fl_value_new_bool(enabled ? TRUE : FALSE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(name, "openNotificationSettings") == 0 ||
             g_strcmp0(name, "openExactAlarmSettings") == 0 ||
             g_strcmp0(name, "openBatteryOptimizationSettings") == 0 ||
             g_strcmp0(name, "openAutostartSettings") == 0) {
    try_open_linux_notification_settings();
    g_autoptr(FlValue) null_val = fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(null_val));
  } else if (g_strcmp0(name, "getDeliveryDiagnostics") == 0) {
    const bool enabled = check_dbus_notifications_available();
    const gboolean sandboxed = is_sandboxed_linux();
    g_autoptr(FlValue) map = fl_value_new_map();
    fl_value_set_string_take(map, "notificationsEnabled",
                             fl_value_new_bool(enabled ? TRUE : FALSE));
    fl_value_set_string_take(map, "exactAlarmGranted", fl_value_new_bool(TRUE));
    fl_value_set_string_take(map, "ignoringBatteryOptimizations",
                             fl_value_new_bool(TRUE));
    fl_value_set_string_take(map, "canOpenOemAutostart",
                             fl_value_new_bool(FALSE));
    fl_value_set_string_take(map, "isSandboxedLinux",
                             fl_value_new_bool(sandboxed));
    fl_value_set_string_take(map, "agentReminderDenied",
                             fl_value_new_bool(FALSE));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(map));
  } else if (g_strcmp0(name, "consumePendingLaunchRoute") == 0) {
    g_autoptr(FlValue) val =
        self->pending_launch_route != nullptr
            ? fl_value_new_string(self->pending_launch_route)
            : fl_value_new_null();
    g_clear_pointer(&self->pending_launch_route, g_free);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to respond on reminder channel: %s",
              error != nullptr ? error->message : "unknown");
  }
}

}  // namespace

TallyIsleReminderBridge* tallyisle_reminder_bridge_new(
    FlBinaryMessenger* messenger) {
  if (messenger == nullptr) {
    return nullptr;
  }
  TallyIsleReminderBridge* bridge = g_new0(TallyIsleReminderBridge, 1);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  bridge->channel = fl_method_channel_new(messenger, kReminderChannelName,
                                           FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      bridge->channel, reminder_method_call_cb, bridge, nullptr);
  bridge->in_process_timer_id =
      g_timeout_add_seconds(30, in_process_reminder_tick_cb, bridge);
  return bridge;
}

void tallyisle_reminder_bridge_free(TallyIsleReminderBridge* bridge) {
  if (bridge == nullptr) {
    return;
  }
  if (bridge->in_process_timer_id != 0) {
    g_source_remove(bridge->in_process_timer_id);
    bridge->in_process_timer_id = 0;
  }
  if (bridge->channel != nullptr) {
    fl_method_channel_set_method_call_handler(bridge->channel, nullptr, nullptr,
                                              nullptr);
    g_clear_object(&bridge->channel);
  }
  g_clear_pointer(&bridge->pending_launch_route, g_free);
  g_free(bridge);
}

int tallyisle_fire_due_reminders() {
  process_and_deliver_due_reminders(true);
  return 0;
}
