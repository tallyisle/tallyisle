import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

import '../../core/failure.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/app_settings_rules.dart'
    show AppSettings, appSettingsPreferenceKey;
import '../../domain/rules/asset_overview.dart'
    show AssetListDisplayPrefs, prefKeyAssetListDisplayPrefs;
import '../../domain/rules/periodic_records.dart' show PeriodState;
import '../../domain/rules/reminder_rules.dart';
import '../../platform/notifications.dart';
import '../db/database.dart';
import '../db/failures.dart';
import '../repo/reminder_queries.dart';

/// Write & scheduler-synchronization service for daily bookkeeping reminders
/// and one-shot financial due reminders (docs/modules/reminder.md R1..R3, ADR-008, ADR-009).
final class ReminderService {
  ReminderService(
    this.db, {
    ReminderScheduler? scheduler,
    String? platformNameOverride,
  }) : scheduler = scheduler ?? createReminderScheduler(),
       _platformNameOverride = platformNameOverride,
       _queries = ReminderQueries(db);

  final AppDatabase db;
  final ReminderScheduler scheduler;
  final String? _platformNameOverride;
  final ReminderQueries _queries;

  Future<void> _syncChain = Future<void>.value();

  int _now() => db.nowMs();

  String get _effectivePlatformName =>
      _platformNameOverride ?? (kIsWeb ? 'web' : defaultTargetPlatform.name);

  Future<T> _command<T>(
    String commandId,
    List<Object?> payload,
    Future<String> Function() body,
    T Function(String resultId) result,
  ) async {
    if (commandId.isEmpty || commandId.length > 128) {
      throw const Failure(FailureCode.validation, '提交标识无效');
    }
    final hash = sha256.convert(utf8.encode(jsonEncode(payload))).toString();
    return guardDatabase(
      () => db.transaction(() async {
        final previous = await (db.select(
          db.writeCommands,
        )..where((t) => t.commandId.equals(commandId))).getSingleOrNull();
        if (previous != null) {
          if (previous.payloadHash != hash) {
            throw const Failure(FailureCode.conflict, '同一提交标识的内容发生变化');
          }
          return result(previous.resultId);
        }
        final id = await body();
        await db
            .into(db.writeCommands)
            .insert(
              WriteCommandsCompanion.insert(
                commandId: commandId,
                payloadHash: hash,
                resultId: id,
                committedAt: _now(),
              ),
            );
        return result(id);
      }),
    );
  }

  /// Creates a new scheduled reminder and synchronizes OS alarms (`docs/modules/reminder.md` R1..R3).
  Future<int> createReminder({
    required String commandId,
    required int hour,
    required int minute,
    int weekdayMask = allWeekdaysReminderMask,
    String? tip,
  }) async {
    final time = ReminderTime(hour, minute);
    final validMask = validateReminderWeekdayMask(weekdayMask);
    final storedSchedule = encodeStoredReminderSchedule(
      time,
      weekdayMask: validMask,
    );
    final cleanTip = normalizeReminderTip(tip);

    final createdId = await _command(
      commandId,
      ['reminder-create-v1', storedSchedule, cleanTip],
      () async {
        final existingRows = await db.select(db.reminderEvents).get();
        final existingItems = existingRows.map(reminderItemFromRow);
        validateNoDuplicateReminder(
          existingItems,
          time,
          weekdayMask: validMask,
        );

        final newId = await db
            .into(db.reminderEvents)
            .insert(
              ReminderEventsCompanion.insert(
                reminderTime: storedSchedule,
                reminderTip: Value(cleanTip),
              ),
            );
        return newId.toString();
      },
      int.parse,
    );

    await resyncAll();
    return createdId;
  }

  /// Updates an existing reminder's time, weekday cycle, and/or optional tip
  /// (`docs/modules/reminder.md` R1..R3).
  ///
  /// Blank/null [tip] is preserved as `''` in DB rather than being overwritten
  /// by default copy (`docs/modules/reminder.md` R1..R3). Legacy epoch-ms rows
  /// are cleanly upgraded to timezone-free encoded schedules upon edit.
  Future<void> updateReminder({
    required String commandId,
    required int id,
    required int hour,
    required int minute,
    int weekdayMask = allWeekdaysReminderMask,
    String? tip,
  }) async {
    final time = ReminderTime(hour, minute);
    final validMask = validateReminderWeekdayMask(weekdayMask);
    final storedSchedule = encodeStoredReminderSchedule(
      time,
      weekdayMask: validMask,
    );
    final cleanTip = normalizeReminderTip(tip);

    await _command(
      commandId,
      ['reminder-update-v1', id, storedSchedule, cleanTip],
      () async {
        final target = await (db.select(
          db.reminderEvents,
        )..where((t) => t.id.equals(id))).getSingleOrNull();
        if (target == null) {
          throw const Failure(FailureCode.validation, '提醒不存在');
        }

        final existingRows = await db.select(db.reminderEvents).get();
        final existingItems = existingRows.map(reminderItemFromRow);
        validateNoDuplicateReminder(
          existingItems,
          time,
          weekdayMask: validMask,
          excludingId: id,
        );

        await (db.update(
          db.reminderEvents,
        )..where((t) => t.id.equals(id))).write(
          ReminderEventsCompanion(
            reminderTime: Value(storedSchedule),
            reminderTip: Value(cleanTip),
          ),
        );
        return id.toString();
      },
      (_) {},
    );

    await resyncAll();
  }

  /// Deletes a reminder row and synchronizes OS alarms so removed reminders
  /// never fire again (`docs/modules/reminder.md` R1, R3).
  Future<void> deleteReminder({
    required String commandId,
    required int id,
  }) async {
    await _command(commandId, ['reminder-delete-v1', id], () async {
      await (db.delete(db.reminderEvents)..where((t) => t.id.equals(id))).go();
      return id.toString();
    }, (_) {});

    await resyncAll();
  }

  /// Reads device-local [DueReminderSettings] from `ti_preference`.
  Future<DueReminderSettings> getDueReminderSettings() =>
      guardDatabase(() async {
        final row =
            await (db.select(db.preferences)
                  ..where((t) => t.key.equals(prefKeyDueReminderSettings)))
                .getSingleOrNull();
        return DueReminderSettings.parse(row?.value);
      });

  /// Watches device-local [DueReminderSettings] from `ti_preference`.
  Stream<DueReminderSettings> watchDueReminderSettings() =>
      (db.select(db.preferences)
            ..where((t) => t.key.equals(prefKeyDueReminderSettings)))
          .watchSingleOrNull()
          .map((row) => DueReminderSettings.parse(row?.value));

  /// Saves device-local [DueReminderSettings] idempotently via `ti_write_command`
  /// and synchronizes OS alarms immediately.
  Future<void> saveDueReminderSettings({
    required String commandId,
    required DueReminderSettings settings,
  }) async {
    final valid = settings.validated();
    await _command(
      commandId,
      ['due-reminder-settings-v1', valid.toJson()],
      () async {
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyDueReminderSettings,
                value: valid.encode(),
              ),
            );
        return 'ok';
      },
      (_) {},
    );
    await resyncAll();
  }

  /// Computes live counts across the four financial reminder categories for UI subtitles.
  Future<DueReminderCounts> getDueReminderCounts({DateTime? now}) =>
      guardDatabase(() async {
        final effectiveNow = now ?? DateTime.fromMillisecondsSinceEpoch(_now());
        final inputs = await _loadLedgerReminderInputs(
          loadCreditRecords: true,
          loadPeriodicRules: true,
        );
        return computeDueReminderCounts(
          assets: inputs.assets,
          records: inputs.records,
          periodicRules: inputs.periodicRules,
          now: effectiveNow,
        );
      });

  /// Idempotently synchronizes the complete active reminder list (`daily` +
  /// quota-trimmed `once` financial due reminders) from SQLite to [scheduler]
  /// (`docs/modules/reminder.md` R1..R3).
  ///
  /// Call on cold start, after backup/sync restore, on ledger/privacy mutations,
  /// and on system timezone/time changes, in addition to automatic calls after
  /// reminder or due-setting edits.
  Future<void> resyncAll({DateTime? now}) {
    final next = _syncChain.then((_) => _performSync(nowOverride: now));
    _syncChain = next.catchError((Object _) {});
    return next;
  }

  Future<void> _performSync({DateTime? nowOverride}) async {
    final effectiveNow =
        nowOverride ?? DateTime.fromMillisecondsSinceEpoch(_now());

    final snapshot = await guardDatabase(() async {
      final dailyItems = await _queries.getReminders();
      final dailyScheduled = <ScheduledReminder>[
        for (final item in dailyItems) ScheduledReminder.fromItem(item),
      ];

      final duePrefRow =
          await (db.select(db.preferences)
                ..where((t) => t.key.equals(prefKeyDueReminderSettings)))
              .getSingleOrNull();
      final dueSettings = DueReminderSettings.parse(duePrefRow?.value);

      if (!dueSettings.hasAnyEnabled) {
        return dailyScheduled;
      }

      final inputs = await _loadLedgerReminderInputs(
        loadCreditRecords: dueSettings.creditRepayEnabled,
        loadPeriodicRules: dueSettings.periodicEnabled,
      );

      final privacyRows =
          await (db.select(db.preferences)..where(
                (t) => t.key.isIn(const <String>[
                  appSettingsPreferenceKey,
                  prefKeyAssetListDisplayPrefs,
                ]),
              ))
              .get();

      var hideAssetMoney = false;
      var hiddenAmountAssetIds = const <int>{};
      for (final row in privacyRows) {
        if (row.key == appSettingsPreferenceKey) {
          try {
            hideAssetMoney = AppSettings.parse(row.value).hideAssetMoney;
          } on Failure {
            hideAssetMoney = false;
          }
        } else if (row.key == prefKeyAssetListDisplayPrefs) {
          hiddenAmountAssetIds = AssetListDisplayPrefs.parse(
            row.value,
          ).hiddenAmountAssetIds;
        }
      }

      final dueScheduled = computeDueScheduledReminders(
        settings: dueSettings,
        assets: inputs.assets,
        records: inputs.records,
        periodicRules: inputs.periodicRules,
        now: effectiveNow,
        hideAssetMoney: hideAssetMoney,
        hiddenAmountAssetIds: hiddenAmountAssetIds,
      );

      return <ScheduledReminder>[...dailyScheduled, ...dueScheduled];
    });

    final platformName = _effectivePlatformName;
    final trimmed = trimRemindersForPlatformQuota(
      snapshot,
      maxPendingCount: pendingQuotaForPlatformName(platformName),
      now: effectiveNow,
      expandWeekdaysForQuota: platformExpandsWeekdaysForQuota(platformName),
    );
    await scheduler.syncReminders(trimmed);
  }

  Future<
    ({
      List<DueReminderAssetInput> assets,
      List<DueReminderRecordInput> records,
      List<DueReminderPeriodicInput> periodicRules,
    })
  >
  _loadLedgerReminderInputs({
    required bool loadCreditRecords,
    required bool loadPeriodicRules,
  }) async {
    final assetRows = await db.select(db.assets).get();
    final assets = <DueReminderAssetInput>[
      for (final a in assetRows)
        DueReminderAssetInput(
          id: a.id,
          name: a.name,
          type: a.type,
          subType: a.subType,
          status: a.status,
          balanceMinor: a.balanceMinor,
          createDate: a.createDate,
          currency: a.currency,
          creditInfo: a.creditInfo,
          fixedDepositInfo: a.fixedDepositInfo,
          loanInfo: a.loanInfo,
        ),
    ];

    var records = const <DueReminderRecordInput>[];
    if (loadCreditRecords) {
      final indebtedCreditIds = <int>[
        for (final a in assetRows)
          if (a.status == AssetStatus.active &&
              a.type == AssetType.credit &&
              a.balanceMinor.isNegative)
            a.id,
      ];
      if (indebtedCreditIds.isNotEmpty) {
        final recRows =
            await (db.select(db.records)..where(
                  (t) =>
                      t.assetId.isIn(indebtedCreditIds) |
                      t.fromAssetId.isIn(indebtedCreditIds) |
                      t.toAssetId.isIn(indebtedCreditIds),
                ))
                .get();
        records = <DueReminderRecordInput>[
          for (final r in recRows)
            DueReminderRecordInput(
              id: r.recordId,
              recordTime: r.recordTime,
              type: r.type,
              subType: r.subType,
              moneyMinor: r.moneyMinor,
              discountMinor: r.discountMinor,
              assetId: r.assetId,
              fromAssetId: r.fromAssetId,
              toAssetId: r.toAssetId,
              excludeBudget: r.excludeBudget,
              excludeExIn: r.excludeExIn,
              installment: r.installment,
              extraInfo: r.extraInfo,
              relInfo: r.relInfo,
            ),
        ];
      }
    }

    var periodicRules = const <DueReminderPeriodicInput>[];
    if (loadPeriodicRules) {
      final ruleRows = await (db.select(
        db.recordPeriods,
      )..where((t) => t.state.equals(PeriodState.active))).get();
      periodicRules = <DueReminderPeriodicInput>[
        for (final p in ruleRows)
          DueReminderPeriodicInput(
            id: p.id,
            recordType: p.recordType,
            moneyMinor: p.moneyMinor,
            remark: p.remark,
            assetId: p.assetId,
            assetId2: p.assetId2,
            state: p.state,
            time: p.time,
            periodType: p.periodType,
            periodTypeDate: p.periodTypeDate,
            periodStartDate: p.periodStartDate,
            periodEndDate: p.periodEndDate,
            frequency: p.frequency,
            lastAddDate: p.lastAddDate,
            periodAddTimes: p.periodAddTimes,
            exi: p.exi,
          ),
      ];
    }

    return (assets: assets, records: records, periodicRules: periodicRules);
  }

  /// Checks whether system notifications are currently enabled.
  Future<bool> areNotificationsEnabled() => scheduler.areNotificationsEnabled();

  /// Requests runtime notification permission.
  Future<bool> requestNotificationPermission() => scheduler.requestPermission();

  /// Opens the OS notification settings page for this app.
  Future<void> openNotificationSettings() =>
      scheduler.openNotificationSettings();

  /// Queries OS delivery protection & sandbox diagnostics.
  Future<ReminderDeliveryDiagnostics> getDeliveryDiagnostics() =>
      scheduler.getDeliveryDiagnostics();

  /// Opens Android exact-alarm settings when supported.
  Future<void> openExactAlarmSettings() => scheduler.openExactAlarmSettings();

  /// Opens Android battery optimization settings when supported.
  Future<void> openBatteryOptimizationSettings() =>
      scheduler.openBatteryOptimizationSettings();

  /// Opens OEM autostart management page (or app details fallback) on Android.
  Future<void> openAutostartSettings() => scheduler.openAutostartSettings();

  /// Consumes and clears any pending launch route (such as `'/record/new'` or
  /// `'/assets/1'`) when the app was opened by tapping a reminder notification.
  Future<String?> consumePendingLaunchRoute() =>
      scheduler.consumePendingLaunchRoute();

  /// Stream of launch routes emitted when a reminder notification is tapped
  /// while the app is already running.
  Stream<String> get onLaunchRoute => scheduler.onLaunchRoute;
}
