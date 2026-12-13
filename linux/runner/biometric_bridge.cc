#include "biometric_bridge.h"

#include <gio/gio.h>
#include <glib.h>
#include <string.h>

namespace {

constexpr const gchar* kBiometricChannelName = "com.tallyisle/biometrics";
constexpr const gchar* kFprintService = "net.reactivated.Fprint";
constexpr const gchar* kFprintManagerPath = "/net/reactivated/Fprint/Manager";
constexpr const gchar* kFprintManagerIface = "net.reactivated.Fprint.Manager";
constexpr const gchar* kFprintDeviceIface = "net.reactivated.Fprint.Device";
constexpr const gchar* kDbusService = "org.freedesktop.DBus";
constexpr const gchar* kDbusPath = "/org/freedesktop/DBus";
constexpr const gchar* kDbusIface = "org.freedesktop.DBus";
constexpr gint kDbusCallTimeoutMs = 4000;
constexpr guint kVerifyTimeoutSeconds = 30;

struct AuthSession;
struct AvailabilityTask;

struct BridgeCore {
  gint ref_count;
  gboolean alive;
  gint pending_releases;
  gint draining_hw_calls;
  AuthSession* active_session;
  GSList* availability_tasks;
};

struct AvailabilityTask {
  BridgeCore* core;
  FlMethodCall* method_call;
  GCancellable* cancellable;
  GDBusConnection* bus;
  gchar* device_path;
  gboolean tried_empty_username;
  gboolean completed;
};

struct AuthSession {
  gint ref_count;
  BridgeCore* core;
  FlMethodCall* method_call;
  GCancellable* cancellable;
  GDBusConnection* bus;
  gchar* service_owner;
  gchar* device_path;
  guint verify_signal_id;
  guint timeout_source_id;
  gboolean waiting_for_prior_release;
  gboolean claim_in_flight;
  gboolean device_claimed;
  gboolean verify_start_in_flight;
  gboolean verify_started;
  gboolean release_dispatched;
  gboolean counted_in_draining;
  gboolean finished;
};

struct ReleaseTask {
  BridgeCore* core;
  GDBusConnection* bus;
  gchar* device_path;
};

void BeginAuthSessionDbusFlow(AuthSession* session);
void FinishAuthSession(AuthSession* session,
                       const gchar* outcome,
                       const gchar* message);

BridgeCore* bridge_core_new() {
  auto* core = g_new0(BridgeCore, 1);
  core->ref_count = 1;
  core->alive = TRUE;
  core->pending_releases = 0;
  core->draining_hw_calls = 0;
  core->active_session = nullptr;
  core->availability_tasks = nullptr;
  return core;
}

BridgeCore* bridge_core_ref(BridgeCore* core) {
  if (core != nullptr) {
    g_atomic_int_inc(&core->ref_count);
  }
  return core;
}

void bridge_core_unref(BridgeCore* core) {
  if (core != nullptr && g_atomic_int_dec_and_test(&core->ref_count)) {
    g_free(core);
  }
}

AuthSession* auth_session_ref(AuthSession* session) {
  if (session != nullptr) {
    g_atomic_int_inc(&session->ref_count);
  }
  return session;
}

void auth_session_unref(AuthSession* session) {
  if (session == nullptr || !g_atomic_int_dec_and_test(&session->ref_count)) {
    return;
  }
  if (session->timeout_source_id != 0) {
    g_source_remove(session->timeout_source_id);
    session->timeout_source_id = 0;
  }
  if (session->verify_signal_id != 0 && session->bus != nullptr) {
    g_dbus_connection_signal_unsubscribe(session->bus,
                                         session->verify_signal_id);
    session->verify_signal_id = 0;
  }
  g_clear_object(&session->method_call);
  g_clear_object(&session->cancellable);
  g_clear_object(&session->bus);
  g_free(session->service_owner);
  g_free(session->device_path);
  bridge_core_unref(session->core);
  g_free(session);
}

void RespondToMethodCall(FlMethodCall* method_call,
                         FlMethodResponse* response) {
  if (method_call == nullptr || response == nullptr) {
    return;
  }
  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to respond on biometrics channel: %s",
              error != nullptr ? error->message : "unknown");
  }
}

FlMethodResponse* BuildAvailabilityResponse(const gchar* status,
                                            const gchar* reason,
                                            gboolean device_secure) {
  g_autoptr(FlValue) map = fl_value_new_map();
  fl_value_set_string_take(
      map, "status",
      fl_value_new_string(status != nullptr ? status : "noHardware"));
  fl_value_set_string_take(
      map, "reason", fl_value_new_string(reason != nullptr ? reason : ""));
  fl_value_set_string_take(map, "deviceSecure",
                           fl_value_new_bool(device_secure));
  return FL_METHOD_RESPONSE(fl_method_success_response_new(map));
}

FlMethodResponse* BuildAuthOutcomeResponse(const gchar* outcome,
                                           const gchar* message) {
  g_autoptr(FlValue) map = fl_value_new_map();
  fl_value_set_string_take(
      map, "outcome",
      fl_value_new_string(outcome != nullptr ? outcome : "failed"));
  fl_value_set_string_take(
      map, "message", fl_value_new_string(message != nullptr ? message : ""));
  return FL_METHOD_RESPONSE(fl_method_success_response_new(map));
}

gboolean RemoteErrorContains(GError* error, const gchar* needle) {
  if (error == nullptr || needle == nullptr) {
    return FALSE;
  }
  g_autofree gchar* remote = g_dbus_error_get_remote_error(error);
  if (remote != nullptr && strstr(remote, needle) != nullptr) {
    return TRUE;
  }
  if (error->message != nullptr && strstr(error->message, needle) != nullptr) {
    return TRUE;
  }
  return FALSE;
}

// ---------------------------------------------------------------------------
// Async `checkAvailability` flow
// ---------------------------------------------------------------------------

void FreeAvailabilityTask(AvailabilityTask* task) {
  if (task == nullptr) {
    return;
  }
  g_clear_object(&task->method_call);
  g_clear_object(&task->cancellable);
  g_clear_object(&task->bus);
  g_free(task->device_path);
  bridge_core_unref(task->core);
  g_free(task);
}

void CompleteAvailabilityTask(AvailabilityTask* task,
                              const gchar* status,
                              const gchar* reason,
                              gboolean device_secure) {
  if (task->completed) {
    return;
  }
  task->completed = TRUE;
  if (task->core != nullptr) {
    task->core->availability_tasks =
        g_slist_remove(task->core->availability_tasks, task);
  }
  if (task->method_call != nullptr) {
    g_autoptr(FlMethodResponse) response =
        BuildAvailabilityResponse(status, reason, device_secure);
    RespondToMethodCall(task->method_call, response);
    g_clear_object(&task->method_call);
  }
}

void OnAvailListEnrolledReady(GObject* source_object,
                              GAsyncResult* res,
                              gpointer user_data) {
  auto* task = static_cast<AvailabilityTask*>(user_data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source_object), res, &error);

  if (task->completed || !task->core->alive) {
    FreeAvailabilityTask(task);
    return;
  }

  if (reply == nullptr) {
    if (RemoteErrorContains(error, "NoEnrolledPrints")) {
      CompleteAvailabilityTask(
          task, "notEnrolled",
          "检测到指纹识别器，请先在系统设置中录入指纹", FALSE);
      FreeAvailabilityTask(task);
      return;
    }
    if (!task->tried_empty_username &&
        !g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED) &&
        RemoteErrorContains(error, "Invalid")) {
      task->tried_empty_username = TRUE;
      g_dbus_connection_call(
          task->bus, kFprintService, task->device_path, kFprintDeviceIface,
          "ListEnrolledFingers", g_variant_new("(s)", ""),
          G_VARIANT_TYPE("(as)"), G_DBUS_CALL_FLAGS_NONE, kDbusCallTimeoutMs,
          task->cancellable, OnAvailListEnrolledReady, task);
      return;
    }
    CompleteAvailabilityTask(task, "noHardware",
                             "当前设备未检测到可用的指纹识别器", FALSE);
    FreeAvailabilityTask(task);
    return;
  }

  GVariant* fingers_arr = g_variant_get_child_value(reply, 0);
  const gsize n_fingers =
      fingers_arr != nullptr ? g_variant_n_children(fingers_arr) : 0;
  if (fingers_arr != nullptr) {
    g_variant_unref(fingers_arr);
  }

  if (n_fingers > 0) {
    CompleteAvailabilityTask(task, "available", "可使用系统指纹识别解锁", TRUE);
  } else {
    CompleteAvailabilityTask(
        task, "notEnrolled", "检测到指纹识别器，请先在系统设置中录入指纹",
        FALSE);
  }
  FreeAvailabilityTask(task);
}

void OnAvailGetDefaultDeviceReady(GObject* source_object,
                                  GAsyncResult* res,
                                  gpointer user_data) {
  auto* task = static_cast<AvailabilityTask*>(user_data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source_object), res, &error);

  if (task->completed || !task->core->alive) {
    FreeAvailabilityTask(task);
    return;
  }

  if (reply == nullptr) {
    CompleteAvailabilityTask(task, "noHardware",
                             "当前设备未检测到可用的指纹识别器", FALSE);
    FreeAvailabilityTask(task);
    return;
  }

  const gchar* dev_path = nullptr;
  g_variant_get(reply, "(&o)", &dev_path);
  if (dev_path == nullptr || dev_path[0] == '\0') {
    CompleteAvailabilityTask(task, "noHardware",
                             "当前设备未检测到可用的指纹识别器", FALSE);
    FreeAvailabilityTask(task);
    return;
  }

  task->device_path = g_strdup(dev_path);
  const gchar* raw_user = g_get_user_name();
  const gchar* username = raw_user != nullptr ? raw_user : "";
  if (username[0] == '\0') {
    task->tried_empty_username = TRUE;
  }

  g_dbus_connection_call(
      task->bus, kFprintService, task->device_path, kFprintDeviceIface,
      "ListEnrolledFingers", g_variant_new("(s)", username),
      G_VARIANT_TYPE("(as)"), G_DBUS_CALL_FLAGS_NONE, kDbusCallTimeoutMs,
      task->cancellable, OnAvailListEnrolledReady, task);
}

void OnAvailBusReady(GObject* source_object,
                     GAsyncResult* res,
                     gpointer user_data) {
  (void)source_object;
  auto* task = static_cast<AvailabilityTask*>(user_data);
  g_autoptr(GError) error = nullptr;
  GDBusConnection* bus = g_bus_get_finish(res, &error);

  if (task->completed || !task->core->alive) {
    g_clear_object(&bus);
    FreeAvailabilityTask(task);
    return;
  }

  if (bus == nullptr) {
    CompleteAvailabilityTask(task, "noHardware",
                             "当前设备未检测到可用的指纹识别器", FALSE);
    FreeAvailabilityTask(task);
    return;
  }

  task->bus = bus;
  g_dbus_connection_call(
      task->bus, kFprintService, kFprintManagerPath, kFprintManagerIface,
      "GetDefaultDevice", nullptr, G_VARIANT_TYPE("(o)"),
      G_DBUS_CALL_FLAGS_NONE, kDbusCallTimeoutMs, task->cancellable,
      OnAvailGetDefaultDeviceReady, task);
}

void StartCheckAvailability(BridgeCore* core, FlMethodCall* method_call) {
  auto* task = g_new0(AvailabilityTask, 1);
  task->core = bridge_core_ref(core);
  task->method_call = FL_METHOD_CALL(g_object_ref(method_call));
  task->cancellable = g_cancellable_new();
  core->availability_tasks = g_slist_prepend(core->availability_tasks, task);
  g_bus_get(G_BUS_TYPE_SYSTEM, task->cancellable, OnAvailBusReady, task);
}

// ---------------------------------------------------------------------------
// Async `VerifyStop` + `Release` hardware cleanup chain
// ---------------------------------------------------------------------------

void MaybeResumeWaitingAuthSession(BridgeCore* core) {
  if (core != nullptr && core->pending_releases == 0 &&
      core->draining_hw_calls == 0 && core->alive &&
      core->active_session != nullptr &&
      core->active_session->waiting_for_prior_release &&
      !core->active_session->finished) {
    core->active_session->waiting_for_prior_release = FALSE;
    BeginAuthSessionDbusFlow(core->active_session);
  }
}

void ReleaseDrainingHwSlotIfCounted(AuthSession* session) {
  if (session != nullptr && session->counted_in_draining) {
    session->counted_in_draining = FALSE;
    if (session->core != nullptr && session->core->draining_hw_calls > 0) {
      session->core->draining_hw_calls -= 1;
    }
  }
}

void FreeReleaseTask(ReleaseTask* rel_task) {
  if (rel_task == nullptr) {
    return;
  }
  g_clear_object(&rel_task->bus);
  g_free(rel_task->device_path);
  bridge_core_unref(rel_task->core);
  g_free(rel_task);
}

void OnDeviceReleaseReady(GObject* source_object,
                          GAsyncResult* res,
                          gpointer user_data) {
  auto* rel_task = static_cast<ReleaseTask*>(user_data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source_object), res, &error);

  BridgeCore* core = rel_task->core;
  if (core->pending_releases > 0) {
    core->pending_releases -= 1;
  }
  MaybeResumeWaitingAuthSession(core);
  FreeReleaseTask(rel_task);
}

void OnVerifyStopBeforeReleaseReady(GObject* source_object,
                                    GAsyncResult* res,
                                    gpointer user_data) {
  auto* rel_task = static_cast<ReleaseTask*>(user_data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source_object), res, &error);

  g_dbus_connection_call(
      rel_task->bus, kFprintService, rel_task->device_path, kFprintDeviceIface,
      "Release", nullptr, nullptr, G_DBUS_CALL_FLAGS_NONE, kDbusCallTimeoutMs,
      nullptr, OnDeviceReleaseReady, rel_task);
}

void DispatchAsyncStopAndRelease(BridgeCore* core,
                                 GDBusConnection* bus,
                                 const gchar* device_path,
                                 gboolean need_stop) {
  if (core == nullptr || bus == nullptr || device_path == nullptr ||
      device_path[0] == '\0') {
    return;
  }
  core->pending_releases += 1;
  auto* rel_task = g_new0(ReleaseTask, 1);
  rel_task->core = bridge_core_ref(core);
  rel_task->bus = G_DBUS_CONNECTION(g_object_ref(bus));
  rel_task->device_path = g_strdup(device_path);

  if (need_stop) {
    g_dbus_connection_call(
        rel_task->bus, kFprintService, rel_task->device_path,
        kFprintDeviceIface, "VerifyStop", nullptr, nullptr,
        G_DBUS_CALL_FLAGS_NONE, kDbusCallTimeoutMs, nullptr,
        OnVerifyStopBeforeReleaseReady, rel_task);
  } else {
    g_dbus_connection_call(
        rel_task->bus, kFprintService, rel_task->device_path,
        kFprintDeviceIface, "Release", nullptr, nullptr,
        G_DBUS_CALL_FLAGS_NONE, kDbusCallTimeoutMs, nullptr,
        OnDeviceReleaseReady, rel_task);
  }
}

void EnsureSessionDeviceReleased(AuthSession* session) {
  if (session == nullptr || session->release_dispatched ||
      !session->device_claimed || session->verify_start_in_flight) {
    return;
  }
  session->release_dispatched = TRUE;
  session->device_claimed = FALSE;
  const gboolean need_stop = session->verify_started;
  session->verify_started = FALSE;
  DispatchAsyncStopAndRelease(session->core, session->bus, session->device_path,
                              need_stop);
}

// ---------------------------------------------------------------------------
// Async `authenticate` session state machine
// ---------------------------------------------------------------------------

gboolean OnAuthVerifyTimeout(gpointer user_data) {
  auto* session = static_cast<AuthSession*>(user_data);
  session->timeout_source_id = 0;
  FinishAuthSession(session, "cancelled", "指纹验证超时，请输入数字密码");
  return G_SOURCE_REMOVE;
}

void OnVerifyStatusSignal(GDBusConnection* connection,
                          const gchar* sender_name,
                          const gchar* object_path,
                          const gchar* interface_name,
                          const gchar* signal_name,
                          GVariant* parameters,
                          gpointer user_data) {
  (void)connection;
  (void)sender_name;
  (void)object_path;
  (void)interface_name;
  (void)signal_name;
  auto* session = static_cast<AuthSession*>(user_data);
  if (session->finished || !session->core->alive || parameters == nullptr ||
      !g_variant_is_of_type(parameters, G_VARIANT_TYPE("(sb)"))) {
    return;
  }

  const gchar* result_str = nullptr;
  gboolean done = FALSE;
  g_variant_get(parameters, "(&sb)", &result_str, &done);
  if (result_str == nullptr) {
    return;
  }

  if (g_strcmp0(result_str, "verify-match") == 0) {
    FinishAuthSession(session, "authenticated", "生物识别验证通过");
    return;
  }

  if (g_strcmp0(result_str, "verify-no-match") == 0) {
    FinishAuthSession(session, "failed",
                      "指纹未匹配，请重试或输入数字密码");
    return;
  }

  if (g_strcmp0(result_str, "verify-retry-scan") == 0 ||
      g_strcmp0(result_str, "verify-swipe-too-short") == 0 ||
      g_strcmp0(result_str, "verify-finger-not-centered") == 0 ||
      g_strcmp0(result_str, "verify-remove-and-retry") == 0) {
    if (done) {
      FinishAuthSession(session, "failed",
                        "未能清晰识别指纹，请重试或输入数字密码");
    }
    return;
  }

  if (g_strcmp0(result_str, "verify-disconnected") == 0) {
    FinishAuthSession(session, "unavailable",
                      "指纹识别器已断开连接，请使用数字密码解锁");
    return;
  }

  if (done) {
    FinishAuthSession(session, "failed",
                      "指纹验证未通过，请重试或输入数字密码");
  }
}

void OnAuthVerifyStartReady(GObject* source_object,
                            GAsyncResult* res,
                            gpointer user_data) {
  auto* session = static_cast<AuthSession*>(user_data);
  session->verify_start_in_flight = FALSE;

  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source_object), res, &error);

  if (reply != nullptr) {
    session->verify_started = TRUE;
  }

  if (session->finished || !session->core->alive) {
    EnsureSessionDeviceReleased(session);
    ReleaseDrainingHwSlotIfCounted(session);
    MaybeResumeWaitingAuthSession(session->core);
    auth_session_unref(session);
    return;
  }

  if (reply == nullptr) {
    if (RemoteErrorContains(error, "NoEnrolledPrints")) {
      FinishAuthSession(session, "unavailable",
                        "检测到指纹识别器，请先在系统设置中录入指纹");
    } else {
      FinishAuthSession(session, "unavailable",
                        "无法启动指纹识别，请使用数字密码解锁");
    }
    auth_session_unref(session);
    return;
  }

  auth_session_unref(session);
}

void OnAuthClaimReady(GObject* source_object,
                      GAsyncResult* res,
                      gpointer user_data) {
  auto* session = static_cast<AuthSession*>(user_data);
  session->claim_in_flight = FALSE;

  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source_object), res, &error);

  if (reply != nullptr) {
    session->device_claimed = TRUE;
  }

  if (session->finished || !session->core->alive) {
    EnsureSessionDeviceReleased(session);
    ReleaseDrainingHwSlotIfCounted(session);
    MaybeResumeWaitingAuthSession(session->core);
    auth_session_unref(session);
    return;
  }

  if (reply == nullptr) {
    if (RemoteErrorContains(error, "AlreadyInUse")) {
      FinishAuthSession(session, "unavailable",
                        "指纹识别器正被其他程序占用，请使用数字密码解锁");
    } else {
      FinishAuthSession(session, "unavailable",
                        "指纹识别器当前不可用，请使用数字密码解锁");
    }
    auth_session_unref(session);
    return;
  }

  const gchar* sender_filter =
      (session->service_owner != nullptr && session->service_owner[0] != '\0')
          ? session->service_owner
          : kFprintService;
  session->verify_signal_id = g_dbus_connection_signal_subscribe(
      session->bus, sender_filter, kFprintDeviceIface, "VerifyStatus",
      session->device_path, nullptr, G_DBUS_SIGNAL_FLAGS_NONE,
      OnVerifyStatusSignal, auth_session_ref(session),
      reinterpret_cast<GDestroyNotify>(auth_session_unref));

  session->verify_start_in_flight = TRUE;
  g_dbus_connection_call(
      session->bus, kFprintService, session->device_path, kFprintDeviceIface,
      "VerifyStart", g_variant_new("(s)", "any"), nullptr,
      G_DBUS_CALL_FLAGS_NONE, kDbusCallTimeoutMs, nullptr,
      OnAuthVerifyStartReady, auth_session_ref(session));
  auth_session_unref(session);
}

void StartAuthClaimCall(AuthSession* session) {
  const gchar* raw_user = g_get_user_name();
  const gchar* username = raw_user != nullptr ? raw_user : "";
  session->claim_in_flight = TRUE;
  g_dbus_connection_call(
      session->bus, kFprintService, session->device_path, kFprintDeviceIface,
      "Claim", g_variant_new("(s)", username), nullptr, G_DBUS_CALL_FLAGS_NONE,
      kDbusCallTimeoutMs, nullptr, OnAuthClaimReady, auth_session_ref(session));
}

void OnAuthGetNameOwnerReady(GObject* source_object,
                             GAsyncResult* res,
                             gpointer user_data) {
  auto* session = static_cast<AuthSession*>(user_data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source_object), res, &error);

  if (session->finished || !session->core->alive) {
    auth_session_unref(session);
    return;
  }

  if (reply != nullptr) {
    const gchar* owner = nullptr;
    g_variant_get(reply, "(&s)", &owner);
    if (owner != nullptr && owner[0] != '\0') {
      g_free(session->service_owner);
      session->service_owner = g_strdup(owner);
    }
  }

  StartAuthClaimCall(session);
  auth_session_unref(session);
}

void OnAuthGetDefaultDeviceReady(GObject* source_object,
                                 GAsyncResult* res,
                                 gpointer user_data) {
  auto* session = static_cast<AuthSession*>(user_data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source_object), res, &error);

  if (session->finished || !session->core->alive) {
    auth_session_unref(session);
    return;
  }

  if (reply == nullptr) {
    FinishAuthSession(session, "unavailable",
                      "当前设备未检测到可用的指纹识别器，请使用数字密码解锁");
    auth_session_unref(session);
    return;
  }

  const gchar* dev_path = nullptr;
  g_variant_get(reply, "(&o)", &dev_path);
  if (dev_path == nullptr || dev_path[0] == '\0') {
    FinishAuthSession(session, "unavailable",
                      "当前设备未检测到可用的指纹识别器，请使用数字密码解锁");
    auth_session_unref(session);
    return;
  }

  session->device_path = g_strdup(dev_path);
  // Resolve unique name owner of `fprintd` now that `GetDefaultDevice` has
  // guaranteed D-Bus service activation, preventing signal spoofing and
  // eliminating GIO's internal async `NameOwnerChanged` setup race.
  g_dbus_connection_call(
      session->bus, kDbusService, kDbusPath, kDbusIface, "GetNameOwner",
      g_variant_new("(s)", kFprintService), G_VARIANT_TYPE("(s)"),
      G_DBUS_CALL_FLAGS_NONE, kDbusCallTimeoutMs, session->cancellable,
      OnAuthGetNameOwnerReady, auth_session_ref(session));
  auth_session_unref(session);
}

void OnAuthBusReady(GObject* source_object,
                    GAsyncResult* res,
                    gpointer user_data) {
  (void)source_object;
  auto* session = static_cast<AuthSession*>(user_data);
  g_autoptr(GError) error = nullptr;
  GDBusConnection* bus = g_bus_get_finish(res, &error);

  if (session->finished || !session->core->alive) {
    g_clear_object(&bus);
    auth_session_unref(session);
    return;
  }

  if (bus == nullptr) {
    FinishAuthSession(session, "unavailable",
                      "系统指纹服务不可用，请使用数字密码解锁");
    auth_session_unref(session);
    return;
  }

  session->bus = bus;
  g_dbus_connection_call(
      session->bus, kFprintService, kFprintManagerPath, kFprintManagerIface,
      "GetDefaultDevice", nullptr, G_VARIANT_TYPE("(o)"),
      G_DBUS_CALL_FLAGS_NONE, kDbusCallTimeoutMs, session->cancellable,
      OnAuthGetDefaultDeviceReady, auth_session_ref(session));
  auth_session_unref(session);
}

void BeginAuthSessionDbusFlow(AuthSession* session) {
  if (session == nullptr || session->finished || !session->core->alive) {
    return;
  }
  g_bus_get(G_BUS_TYPE_SYSTEM, session->cancellable, OnAuthBusReady,
            auth_session_ref(session));
}

void FinishAuthSession(AuthSession* session,
                       const gchar* outcome,
                       const gchar* message) {
  if (session == nullptr || session->finished) {
    return;
  }
  auth_session_ref(session);
  session->finished = TRUE;
  session->waiting_for_prior_release = FALSE;

  if (session->core != nullptr && session->core->active_session == session) {
    session->core->active_session = nullptr;
    auth_session_unref(session);
  }

  if (session->cancellable != nullptr) {
    g_cancellable_cancel(session->cancellable);
  }
  if (session->timeout_source_id != 0) {
    g_source_remove(session->timeout_source_id);
    session->timeout_source_id = 0;
  }
  if (session->verify_signal_id != 0 && session->bus != nullptr) {
    g_dbus_connection_signal_unsubscribe(session->bus,
                                         session->verify_signal_id);
    session->verify_signal_id = 0;
  }

  if ((session->claim_in_flight || session->verify_start_in_flight) &&
      !session->counted_in_draining && session->core != nullptr) {
    session->counted_in_draining = TRUE;
    session->core->draining_hw_calls += 1;
  }
  EnsureSessionDeviceReleased(session);

  if (session->method_call != nullptr) {
    g_autoptr(FlMethodResponse) response =
        BuildAuthOutcomeResponse(outcome, message);
    RespondToMethodCall(session->method_call, response);
    g_clear_object(&session->method_call);
  }
  auth_session_unref(session);
}

void CancelActiveAuthSession(BridgeCore* core, const gchar* reason) {
  if (core == nullptr || core->active_session == nullptr) {
    return;
  }
  FinishAuthSession(core->active_session, "cancelled", reason);
}

void StartAuthenticateSession(BridgeCore* core, FlMethodCall* method_call) {
  CancelActiveAuthSession(core, "已开启新的生物识别请求");

  auto* session = g_new0(AuthSession, 1);
  session->ref_count = 1;
  session->core = bridge_core_ref(core);
  session->method_call = FL_METHOD_CALL(g_object_ref(method_call));
  session->cancellable = g_cancellable_new();
  session->timeout_source_id =
      g_timeout_add_seconds(kVerifyTimeoutSeconds, OnAuthVerifyTimeout, session);

  core->active_session = session;
  if (core->pending_releases > 0 || core->draining_hw_calls > 0) {
    session->waiting_for_prior_release = TRUE;
  } else {
    BeginAuthSessionDbusFlow(session);
  }
}

}  // namespace

struct _BiometricBridge {
  FlMethodChannel* channel;
  GtkWindow* window;
  gulong window_state_handler_id;
  BridgeCore* core;
};

namespace {

gboolean OnWindowStateEvent(GtkWidget* widget,
                            GdkEventWindowState* event,
                            gpointer user_data) {
  (void)widget;
  auto* self = static_cast<BiometricBridge*>(user_data);
  if (self != nullptr && self->core != nullptr && event != nullptr &&
      (event->new_window_state & GDK_WINDOW_STATE_ICONIFIED) != 0) {
    CancelActiveAuthSession(self->core, "窗口已最小化，已取消指纹验证");
  }
  return FALSE;
}

void OnMethodCall(FlMethodChannel* channel,
                  FlMethodCall* method_call,
                  gpointer user_data) {
  (void)channel;
  auto* self = static_cast<BiometricBridge*>(user_data);
  if (self == nullptr || self->core == nullptr || !self->core->alive) {
    g_autoptr(FlMethodResponse) fallback =
        FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
    RespondToMethodCall(method_call, fallback);
    return;
  }

  const gchar* method = fl_method_call_get_name(method_call);
  if (g_strcmp0(method, "checkAvailability") == 0) {
    StartCheckAvailability(self->core, method_call);
    return;
  }
  if (g_strcmp0(method, "authenticate") == 0) {
    StartAuthenticateSession(self->core, method_call);
    return;
  }
  if (g_strcmp0(method, "cancelAuthentication") == 0) {
    CancelActiveAuthSession(self->core, "已取消生物识别验证");
    g_autoptr(FlMethodResponse) ok =
        FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    RespondToMethodCall(method_call, ok);
    return;
  }

  g_autoptr(FlMethodResponse) not_impl =
      FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  RespondToMethodCall(method_call, not_impl);
}

}  // namespace

BiometricBridge* biometric_bridge_new(FlBinaryMessenger* messenger,
                                      GtkWindow* window) {
  if (messenger == nullptr) {
    return nullptr;
  }
  auto* self = g_new0(BiometricBridge, 1);
  self->core = bridge_core_new();

  if (window != nullptr) {
    self->window = window;
    g_object_add_weak_pointer(G_OBJECT(window),
                              reinterpret_cast<gpointer*>(&self->window));
    self->window_state_handler_id = g_signal_connect(
        window, "window-state-event", G_CALLBACK(OnWindowStateEvent), self);
  }

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->channel = fl_method_channel_new(messenger, kBiometricChannelName,
                                        FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->channel, OnMethodCall, self,
                                            nullptr);
  return self;
}

void biometric_bridge_free(BiometricBridge* self) {
  if (self == nullptr) {
    return;
  }

  if (self->window != nullptr) {
    if (self->window_state_handler_id != 0) {
      g_signal_handler_disconnect(self->window, self->window_state_handler_id);
      self->window_state_handler_id = 0;
    }
    g_object_remove_weak_pointer(G_OBJECT(self->window),
                                 reinterpret_cast<gpointer*>(&self->window));
    self->window = nullptr;
  }

  if (self->core != nullptr) {
    CancelActiveAuthSession(self->core, "已取消生物识别验证");
    while (self->core->availability_tasks != nullptr) {
      auto* task =
          static_cast<AvailabilityTask*>(self->core->availability_tasks->data);
      if (task->cancellable != nullptr) {
        g_cancellable_cancel(task->cancellable);
      }
      CompleteAvailabilityTask(task, "noHardware",
                               "当前设备未检测到可用的指纹识别器", FALSE);
    }
    self->core->alive = FALSE;
  }

  if (self->channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->channel, nullptr, nullptr,
                                              nullptr);
    g_clear_object(&self->channel);
  }

  if (self->core != nullptr) {
    bridge_core_unref(self->core);
    self->core = nullptr;
  }
  g_free(self);
}
