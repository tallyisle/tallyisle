import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/failure.dart';
import '../domain/rules/reminder_rules.dart';
import '../domain/rules/url_scheme_rules.dart' show sanitizeExternalLaunchRoute;
import 'files.dart';

export '../domain/rules/reminder_rules.dart'
    show ScheduledReminder, ScheduledReminderKind;

/// Snapshot of OS-level background notification delivery health & environment gates.
final class ReminderDeliveryDiagnostics {
  const ReminderDeliveryDiagnostics({
    this.notificationsEnabled = true,
    this.exactAlarmGranted = true,
    this.ignoringBatteryOptimizations = true,
    this.canOpenOemAutostart = false,
    this.isSandboxedLinux = false,
    this.agentReminderDenied = false,
  });

  factory ReminderDeliveryDiagnostics.fromMap(Map<Object?, Object?> map) {
    bool readBool(String key, bool fallback) => switch (map[key]) {
      final bool b => b,
      final int n => n != 0,
      _ => fallback,
    };
    return ReminderDeliveryDiagnostics(
      notificationsEnabled: readBool('notificationsEnabled', true),
      exactAlarmGranted: readBool('exactAlarmGranted', true),
      ignoringBatteryOptimizations: readBool(
        'ignoringBatteryOptimizations',
        true,
      ),
      canOpenOemAutostart: readBool('canOpenOemAutostart', false),
      isSandboxedLinux: readBool('isSandboxedLinux', false),
      agentReminderDenied: readBool('agentReminderDenied', false),
    );
  }

  final bool notificationsEnabled;
  final bool exactAlarmGranted;
  final bool ignoringBatteryOptimizations;
  final bool canOpenOemAutostart;
  final bool isSandboxedLinux;
  final bool agentReminderDenied;

  /// True on Android when exact alarm or unrestricted battery optimization is missing.
  bool get needsAndroidDeliveryProtection =>
      !exactAlarmGranted || !ignoringBatteryOptimizations;

  /// True ONLY when running inside a real OS sandbox/agent restriction
  /// (e.g. Flatpak Linux without host systemd access or HarmonyOS `201` ACL).
  bool get hasLimitedDeliveryNotice => isSandboxedLinux || agentReminderDenied;

  ReminderDeliveryDiagnostics copyWith({
    bool? notificationsEnabled,
    bool? exactAlarmGranted,
    bool? ignoringBatteryOptimizations,
    bool? canOpenOemAutostart,
    bool? isSandboxedLinux,
    bool? agentReminderDenied,
  }) => ReminderDeliveryDiagnostics(
    notificationsEnabled: notificationsEnabled ?? this.notificationsEnabled,
    exactAlarmGranted: exactAlarmGranted ?? this.exactAlarmGranted,
    ignoringBatteryOptimizations:
        ignoringBatteryOptimizations ?? this.ignoringBatteryOptimizations,
    canOpenOemAutostart: canOpenOemAutostart ?? this.canOpenOemAutostart,
    isSandboxedLinux: isSandboxedLinux ?? this.isSandboxedLinux,
    agentReminderDenied: agentReminderDenied ?? this.agentReminderDenied,
  );

  Map<String, Object> toMap() => <String, Object>{
    'notificationsEnabled': notificationsEnabled,
    'exactAlarmGranted': exactAlarmGranted,
    'ignoringBatteryOptimizations': ignoringBatteryOptimizations,
    'canOpenOemAutostart': canOpenOemAutostart,
    'isSandboxedLinux': isSandboxedLinux,
    'agentReminderDenied': agentReminderDenied,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ReminderDeliveryDiagnostics &&
          notificationsEnabled == other.notificationsEnabled &&
          exactAlarmGranted == other.exactAlarmGranted &&
          ignoringBatteryOptimizations == other.ignoringBatteryOptimizations &&
          canOpenOemAutostart == other.canOpenOemAutostart &&
          isSandboxedLinux == other.isSandboxedLinux &&
          agentReminderDenied == other.agentReminderDenied;

  @override
  int get hashCode => Object.hash(
    notificationsEnabled,
    exactAlarmGranted,
    ignoringBatteryOptimizations,
    canOpenOemAutostart,
    isSandboxedLinux,
    agentReminderDenied,
  );
}

/// Platform boundary for local daily & one-shot bookkeeping notifications (ADR-008).
abstract interface class ReminderScheduler {
  Capability get capability;

  /// Idempotently synchronizes all active daily and one-shot reminders with OS scheduling.
  Future<void> syncReminders(List<ScheduledReminder> reminders);

  /// Cancels a single scheduled reminder by [id].
  Future<void> cancelReminder(int id);

  /// Cancels all scheduled reminders.
  Future<void> cancelAll();

  /// Checks whether system notifications are currently enabled for this app.
  Future<bool> areNotificationsEnabled();

  /// Requests runtime notification permission (Android 13+, iOS/macOS, HarmonyOS).
  Future<bool> requestPermission();

  /// Opens the OS notification settings page for this app.
  Future<void> openNotificationSettings();

  /// Consumes and clears any pending deep-link route triggered by tapping a
  /// reminder notification (e.g. `'/record/new'` or `'/assets/1'`).
  Future<String?> consumePendingLaunchRoute();

  /// Emits routes when a reminder notification is tapped while the app is alive.
  Stream<String> get onLaunchRoute;

  /// Releases stream resources owned by this scheduler instance.
  Future<void> dispose();
}

/// Extended delivery-protection and diagnostics interface implemented by
/// [MethodChannelReminderScheduler] and [InMemoryReminderScheduler].
abstract interface class ReminderDeliveryScheduler
    implements ReminderScheduler {
  Future<ReminderDeliveryDiagnostics> getDeliveryDiagnostics();

  Future<void> openExactAlarmSettings();

  Future<void> openBatteryOptimizationSettings();

  Future<void> openAutostartSettings();
}

/// Optional gate allowing [TallyIsleApp] to reject live `onLaunchRoute`
/// delivery while App Lock is locked so native hosts retain `pendingLaunchRoute`
/// in memory / SharedPreferences until unlock (`P1-6.4`).
abstract interface class LiveGatedReminderScheduler
    implements ReminderScheduler {
  void setLiveDeliveryGate(Future<bool> Function()? gate);
}

/// Convenience extension so any [ReminderScheduler] reference (including minimal
/// test wrappers implementing [ReminderScheduler]) exposes delivery diagnostics
/// and settings shortcuts seamlessly.
extension ReminderSchedulerDeliveryExtension on ReminderScheduler {
  Future<ReminderDeliveryDiagnostics> getDeliveryDiagnostics() async {
    final self = this;
    if (self is ReminderDeliveryScheduler) {
      return self.getDeliveryDiagnostics();
    }
    return ReminderDeliveryDiagnostics(
      notificationsEnabled: await areNotificationsEnabled(),
    );
  }

  Future<void> openExactAlarmSettings() async {
    final self = this;
    if (self is ReminderDeliveryScheduler) {
      await self.openExactAlarmSettings();
    }
  }

  Future<void> openBatteryOptimizationSettings() async {
    final self = this;
    if (self is ReminderDeliveryScheduler) {
      await self.openBatteryOptimizationSettings();
    }
  }

  Future<void> openAutostartSettings() async {
    final self = this;
    if (self is ReminderDeliveryScheduler) {
      await self.openAutostartSettings();
    }
  }
}

const String reminderChannelName = 'com.tallyisle/reminders';

/// Creates the platform-appropriate [ReminderScheduler] across all non-web
/// platforms (`Android`, `HarmonyOS`, `iOS`, `macOS`, `Windows`, `Linux`).
ReminderScheduler createReminderScheduler({bool? isOhosOverride}) {
  if (!kIsWeb) {
    final isOhos = isOhosOverride ?? (defaultTargetPlatform.name == 'ohos');
    if (isOhos ||
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux) {
      return MethodChannelReminderScheduler(isOhosOverride: isOhosOverride);
    }
  }
  return InMemoryReminderScheduler(
    capability: const Capability(CapabilityState.unsupported, '当前环境使用内存态提醒调度器'),
  );
}

/// Native implementation bridged via `MethodChannel('com.tallyisle/reminders')`
/// across Android, HarmonyOS, iOS, macOS, Windows, and Linux.
///
/// If invoked inside headless Flutter widget tests where no native host is
/// attached (`MissingPluginException`), degrades cleanly to an internal
/// [InMemoryReminderScheduler] while surfacing real `PlatformException`s.
final class MethodChannelReminderScheduler
    implements ReminderDeliveryScheduler, LiveGatedReminderScheduler {
  MethodChannelReminderScheduler({MethodChannel? channel, bool? isOhosOverride})
    : _channel = channel ?? const MethodChannel(reminderChannelName),
      _isOhosOverride = isOhosOverride {
    _channel.setMethodCallHandler(_handleNativeCallback);
  }

  final MethodChannel _channel;
  final bool? _isOhosOverride;
  final InMemoryReminderScheduler _fallback = InMemoryReminderScheduler();
  final StreamController<String> _launchRouteController =
      StreamController<String>.broadcast();
  Future<bool> Function()? _liveDeliveryGate;

  @override
  void setLiveDeliveryGate(Future<bool> Function()? gate) {
    _liveDeliveryGate = gate;
  }

  bool get _isOhos =>
      !kIsWeb && (_isOhosOverride ?? (defaultTargetPlatform.name == 'ohos'));

  String get _platformLabel {
    if (_isOhos) return 'HarmonyOS';
    return switch (defaultTargetPlatform) {
      TargetPlatform.android => 'Android',
      TargetPlatform.iOS => 'iOS',
      TargetPlatform.macOS => 'macOS',
      TargetPlatform.windows => 'Windows',
      TargetPlatform.linux => 'Linux',
      _ => '系统',
    };
  }

  @override
  Capability get capability =>
      Capability(CapabilityState.available, '$_platformLabel 原生定时提醒通知已接入');

  @override
  Stream<String> get onLaunchRoute => _launchRouteController.stream;

  Future<Object?> _handleNativeCallback(MethodCall call) async {
    if (call.method == 'onLaunchRoute') {
      final rawArg = call.arguments;
      final route = rawArg is String
          ? sanitizeExternalLaunchRoute(rawArg)
          : null;
      if (route != null &&
          !_launchRouteController.isClosed &&
          _launchRouteController.hasListener) {
        final gate = _liveDeliveryGate;
        if (gate != null && !await gate()) {
          return false;
        }
        if (_launchRouteController.isClosed ||
            !_launchRouteController.hasListener) {
          return false;
        }
        _launchRouteController.add(route);
        return true;
      }
      return false;
    }
    return null;
  }

  @override
  Future<void> syncReminders(List<ScheduledReminder> reminders) async {
    try {
      await _channel.invokeMethod<void>('syncReminders', {
        'reminders': [for (final r in reminders) r.toMap()],
      });
    } on MissingPluginException {
      await _fallback.syncReminders(reminders);
    } on PlatformException catch (e) {
      throw Failure(
        FailureCode.storageUnavailable,
        e.message ?? '同步系统提醒失败，请稍后重试',
      );
    }
  }

  @override
  Future<void> cancelReminder(int id) async {
    try {
      await _channel.invokeMethod<void>('cancelReminder', {'id': id});
    } on MissingPluginException {
      await _fallback.cancelReminder(id);
    } on PlatformException catch (e) {
      throw Failure(
        FailureCode.storageUnavailable,
        e.message ?? '取消系统提醒失败，请稍后重试',
      );
    }
  }

  @override
  Future<void> cancelAll() async {
    try {
      await _channel.invokeMethod<void>('cancelAll');
    } on MissingPluginException {
      await _fallback.cancelAll();
    } on PlatformException catch (e) {
      throw Failure(
        FailureCode.storageUnavailable,
        e.message ?? '清理系统提醒失败，请稍后重试',
      );
    }
  }

  @override
  Future<bool> areNotificationsEnabled() async {
    try {
      return (await _channel.invokeMethod<bool>('areNotificationsEnabled')) ??
          false;
    } on MissingPluginException {
      return _fallback.areNotificationsEnabled();
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> requestPermission() async {
    try {
      return (await _channel.invokeMethod<bool>('requestPermission')) ?? false;
    } on MissingPluginException {
      return _fallback.requestPermission();
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> openNotificationSettings() async {
    try {
      await _channel.invokeMethod<void>('openNotificationSettings');
    } on MissingPluginException {
      await _fallback.openNotificationSettings();
    } on PlatformException catch (e) {
      throw Failure(
        FailureCode.unsupportedCapability,
        e.message ?? '无法打开系统通知设置',
      );
    }
  }

  @override
  Future<ReminderDeliveryDiagnostics> getDeliveryDiagnostics() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'getDeliveryDiagnostics',
      );
      if (raw != null) {
        return ReminderDeliveryDiagnostics.fromMap(raw);
      }
      final enabled = await areNotificationsEnabled();
      return ReminderDeliveryDiagnostics(notificationsEnabled: enabled);
    } on MissingPluginException {
      return _fallback.getDeliveryDiagnostics();
    } on PlatformException {
      final enabled = await areNotificationsEnabled();
      return ReminderDeliveryDiagnostics(notificationsEnabled: enabled);
    }
  }

  @override
  Future<void> openExactAlarmSettings() async {
    try {
      await _channel.invokeMethod<void>('openExactAlarmSettings');
    } on MissingPluginException {
      await _fallback.openExactAlarmSettings();
    } on PlatformException catch (e) {
      throw Failure(
        FailureCode.unsupportedCapability,
        e.message ?? '无法打开精确闹钟设置',
      );
    }
  }

  @override
  Future<void> openBatteryOptimizationSettings() async {
    try {
      await _channel.invokeMethod<void>('openBatteryOptimizationSettings');
    } on MissingPluginException {
      await _fallback.openBatteryOptimizationSettings();
    } on PlatformException catch (e) {
      throw Failure(
        FailureCode.unsupportedCapability,
        e.message ?? '无法打开电池优化设置',
      );
    }
  }

  @override
  Future<void> openAutostartSettings() async {
    try {
      await _channel.invokeMethod<void>('openAutostartSettings');
    } on MissingPluginException {
      await _fallback.openAutostartSettings();
    } on PlatformException catch (e) {
      throw Failure(
        FailureCode.unsupportedCapability,
        e.message ?? '无法打开应用自启动设置',
      );
    }
  }

  @override
  Future<String?> consumePendingLaunchRoute() async {
    try {
      final raw = await _channel.invokeMethod<String>(
        'consumePendingLaunchRoute',
      );
      return sanitizeExternalLaunchRoute(raw);
    } on MissingPluginException {
      return sanitizeExternalLaunchRoute(
        await _fallback.consumePendingLaunchRoute(),
      );
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    await _fallback.dispose();
    await _launchRouteController.close();
  }
}

/// Clean deterministic in-memory implementation for headless widget tests and
/// non-native environments.
final class InMemoryReminderScheduler implements ReminderDeliveryScheduler {
  InMemoryReminderScheduler({
    this.capability = const Capability(CapabilityState.available, '内存提醒调度器'),
    this.notificationsEnabled = true,
    this.permissionGrantResult = true,
    this.exactAlarmGranted = true,
    this.ignoringBatteryOptimizations = true,
    this.canOpenOemAutostart = false,
    this.isSandboxedLinux = false,
    this.agentReminderDenied = false,
    String? initialPendingLaunchRoute,
  }) : _pendingLaunchRoute = initialPendingLaunchRoute;

  @override
  final Capability capability;

  bool notificationsEnabled;
  bool permissionGrantResult;
  bool exactAlarmGranted;
  bool ignoringBatteryOptimizations;
  bool canOpenOemAutostart;
  bool isSandboxedLinux;
  bool agentReminderDenied;

  final Map<int, ScheduledReminder> _scheduled = <int, ScheduledReminder>{};
  final List<List<ScheduledReminder>> _syncHistory =
      <List<ScheduledReminder>>[];
  final StreamController<String> _launchRouteController =
      StreamController<String>.broadcast();

  String? _pendingLaunchRoute;
  int requestPermissionCount = 0;
  int openSettingsCount = 0;
  int openExactAlarmSettingsCount = 0;
  int openBatteryOptimizationSettingsCount = 0;
  int openAutostartSettingsCount = 0;

  /// Active reminders currently registered in the scheduler, keyed by `reminder.id`.
  Map<int, ScheduledReminder> get scheduledById =>
      Map<int, ScheduledReminder>.unmodifiable(_scheduled);

  /// Active reminders sorted by `id` for assertions.
  List<ScheduledReminder> get scheduledList {
    final items = _scheduled.values.toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    return List<ScheduledReminder>.unmodifiable(items);
  }

  /// Recorded history of every `syncReminders` snapshot call.
  List<List<ScheduledReminder>> get syncHistory =>
      List<List<ScheduledReminder>>.unmodifiable(_syncHistory);

  @override
  Stream<String> get onLaunchRoute => _launchRouteController.stream;

  @override
  Future<void> syncReminders(List<ScheduledReminder> reminders) async {
    _scheduled
      ..clear()
      ..addEntries(reminders.map((r) => MapEntry(r.id, r)));
    _syncHistory.add(List<ScheduledReminder>.unmodifiable(reminders));
  }

  @override
  Future<void> cancelReminder(int id) async {
    _scheduled.remove(id);
  }

  @override
  Future<void> cancelAll() async {
    _scheduled.clear();
  }

  @override
  Future<bool> areNotificationsEnabled() async => notificationsEnabled;

  @override
  Future<bool> requestPermission() async {
    requestPermissionCount++;
    if (permissionGrantResult) {
      notificationsEnabled = true;
    }
    return notificationsEnabled;
  }

  @override
  Future<void> openNotificationSettings() async {
    openSettingsCount++;
  }

  @override
  Future<ReminderDeliveryDiagnostics> getDeliveryDiagnostics() async =>
      ReminderDeliveryDiagnostics(
        notificationsEnabled: notificationsEnabled,
        exactAlarmGranted: exactAlarmGranted,
        ignoringBatteryOptimizations: ignoringBatteryOptimizations,
        canOpenOemAutostart: canOpenOemAutostart,
        isSandboxedLinux: isSandboxedLinux,
        agentReminderDenied: agentReminderDenied,
      );

  @override
  Future<void> openExactAlarmSettings() async {
    openExactAlarmSettingsCount++;
  }

  @override
  Future<void> openBatteryOptimizationSettings() async {
    openBatteryOptimizationSettingsCount++;
  }

  @override
  Future<void> openAutostartSettings() async {
    openAutostartSettingsCount++;
  }

  @override
  Future<String?> consumePendingLaunchRoute() async {
    final route = _pendingLaunchRoute;
    _pendingLaunchRoute = null;
    return route;
  }

  /// Simulates a user tapping a fired notification.
  void simulateNotificationTap({String route = reminderLaunchRoute}) {
    if (!_launchRouteController.isClosed &&
        _launchRouteController.hasListener) {
      _launchRouteController.add(route);
    } else {
      _pendingLaunchRoute = route;
    }
  }

  @override
  Future<void> dispose() async {
    await _launchRouteController.close();
  }
}
