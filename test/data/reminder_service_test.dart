import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/reminder/reminder_service.dart';
import 'package:tallyisle/data/repo/reminder_queries.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/debt_rules.dart';
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/domain/rules/periodic_records.dart';
import 'package:tallyisle/domain/rules/reminder_rules.dart';
import 'package:tallyisle/platform/notifications.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late InMemoryReminderScheduler scheduler;
  late ReminderService service;
  late ReminderQueries queries;
  var seq = 0;
  String cmd() => 'rem-cmd-${seq++}';

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    scheduler = InMemoryReminderScheduler();
    service = ReminderService(db, scheduler: scheduler);
    queries = ReminderQueries(db);
  });

  tearDown(() async {
    await scheduler.dispose();
    await db.close();
  });

  group('ReminderService & ReminderQueries (docs/modules/reminder.md R1..R3)', () {
    test(
      'creates, sorts ascending, preserves blank tip in DB, and syncs independent notification IDs (docs/modules/reminder.md R1..R3)',
      () async {
        final id2215 = await service.createReminder(
          commandId: cmd(),
          hour: 22,
          minute: 15,
          tip: '   ',
        );
        final id0800 = await service.createReminder(
          commandId: cmd(),
          hour: 8,
          minute: 0,
          tip: '记得记早餐',
        );
        final id1230 = await service.createReminder(
          commandId: cmd(),
          hour: 12,
          minute: 30,
          tip: null,
        );

        final items = await queries.getReminders();
        expect(items.map((e) => e.displayTime).toList(), [
          '每天 08:00',
          '每天 12:30',
          '每天 22:15',
        ]);
        expect(items[0].customTip, '记得记早餐');
        expect(items[1].customTip, isEmpty);
        expect(items[1].displayTip, '是时候来记账啦！');

        final rawRows = await db.select(db.reminderEvents).get();
        final row2215 = rawRows.firstWhere((r) => r.id == id2215);
        expect(row2215.reminderTime, 22 * 60 + 15);
        expect(row2215.reminderTip, '');

        expect(
          scheduler.scheduledById.keys,
          containsAll([id2215, id0800, id1230]),
        );
        expect(scheduler.scheduledById[id2215]!.title, '是时候来记账啦！');
        expect(scheduler.scheduledById[id2215]!.route, '/record/new');
        expect(scheduler.scheduledById[id0800]!.title, '记得记早餐');
        expect(scheduler.scheduledById[id1230]!.hour, 12);
        expect(scheduler.scheduledById[id1230]!.minute, 30);
      },
    );

    test(
      'normalizes legacy imported epoch-ms timestamps for sorting, duplicate check, editing, and resyncAll (docs/modules/reminder.md R1, R3)',
      () async {
        final legacyEveningId = await db
            .into(db.reminderEvents)
            .insert(
              ReminderEventsCompanion.insert(
                reminderTime: DateTime(
                  2020,
                  12,
                  19,
                  20,
                  0,
                ).millisecondsSinceEpoch,
                reminderTip: const Value(null),
              ),
            );
        final legacyMorningId = await db
            .into(db.reminderEvents)
            .insert(
              ReminderEventsCompanion.insert(
                reminderTime: DateTime(
                  2024,
                  8,
                  10,
                  7,
                  45,
                ).millisecondsSinceEpoch,
                reminderTip: const Value('早安'),
              ),
            );

        await service.resyncAll();
        expect(scheduler.scheduledById[legacyMorningId]!.hour, 7);
        expect(scheduler.scheduledById[legacyMorningId]!.minute, 45);
        expect(scheduler.scheduledById[legacyEveningId]!.hour, 20);
        expect(scheduler.scheduledById[legacyEveningId]!.minute, 0);
        expect(scheduler.scheduledById[legacyEveningId]!.title, '是时候来记账啦！');

        final list = await queries.getReminders();
        expect(list.map((e) => e.displayTime).toList(), [
          '每天 07:45',
          '每天 20:00',
        ]);

        await expectLater(
          service.createReminder(commandId: cmd(), hour: 20, minute: 0),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.validation)
                .having((f) => f.message, 'message', '不能重复创建提醒时间'),
          ),
        );

        await service.updateReminder(
          commandId: cmd(),
          id: legacyEveningId,
          hour: 20,
          minute: 0,
          tip: '晚间复盘',
        );
        final upgradedRow = await (db.select(
          db.reminderEvents,
        )..where((t) => t.id.equals(legacyEveningId))).getSingle();
        expect(upgradedRow.reminderTime, 1200);
        expect(upgradedRow.reminderTip, '晚间复盘');
        expect(scheduler.scheduledById[legacyEveningId]!.title, '晚间复盘');
      },
    );

    test(
      'supports ADR-009 command idempotency, conflict rejection, and deletion alarm cleanup (docs/modules/reminder.md R1, R3)',
      () async {
        final createCmd = cmd();
        final id1 = await service.createReminder(
          commandId: createCmd,
          hour: 9,
          minute: 15,
          tip: '记账',
        );
        final idRetry = await service.createReminder(
          commandId: createCmd,
          hour: 9,
          minute: 15,
          tip: '记账',
        );
        expect(idRetry, id1);
        expect(await queries.getReminders(), hasLength(1));

        await expectLater(
          service.createReminder(
            commandId: createCmd,
            hour: 10,
            minute: 0,
            tip: '记账',
          ),
          throwsA(
            isA<Failure>().having((f) => f.code, 'code', FailureCode.conflict),
          ),
        );

        await service.deleteReminder(commandId: cmd(), id: id1);
        expect(await queries.getReminders(), isEmpty);
        expect(scheduler.scheduledById, isEmpty);
      },
    );

    test(
      'consumes pending launch route /record/new once and streams live taps',
      () async {
        expect(await service.consumePendingLaunchRoute(), isNull);

        scheduler.simulateNotificationTap();
        expect(await service.consumePendingLaunchRoute(), '/record/new');
        expect(await service.consumePendingLaunchRoute(), isNull);

        final received = <String>[];
        final sub = service.onLaunchRoute.listen(received.add);
        scheduler.simulateNotificationTap(route: '/assets/5');
        await Future<void>.delayed(Duration.zero);
        expect(received, ['/assets/5']);
        await sub.cancel();
      },
    );

    test(
      'supports weekday repeat cycles: disjoint same-time coexist, overlap rejected, encoded persistence, and Apple vs OHOS quota expansion',
      () async {
        const weekendMask = saturdayReminderMask | sundayReminderMask;
        final workdayId = await service.createReminder(
          commandId: cmd(),
          hour: 20,
          minute: 0,
          weekdayMask: workdaysReminderMask,
          tip: '工作日复盘',
        );
        final weekendId = await service.createReminder(
          commandId: cmd(),
          hour: 20,
          minute: 0,
          weekdayMask: weekendMask,
          tip: '周末汇总',
        );

        final items = await queries.getReminders();
        expect(items.map((e) => e.displayTime).toList(), [
          '工作日 20:00',
          '周六、周日 20:00',
        ]);
        expect(scheduler.scheduledById[workdayId]!.weekdays, [1, 2, 3, 4, 5]);
        expect(scheduler.scheduledById[weekendId]!.weekdays, [6, 7]);

        // Raw DB encoding uses mask * 1440 + minuteOfDay for non-everyday
        final rawRows = await db.select(db.reminderEvents).get();
        final workdayRow = rawRows.firstWhere((r) => r.id == workdayId);
        expect(workdayRow.reminderTime, workdaysReminderMask * 1440 + 1200);

        // Overlapping weekday at 20:00 rejected
        await expectLater(
          service.createReminder(
            commandId: cmd(),
            hour: 20,
            minute: 0,
            weekdayMask: mondayReminderMask,
          ),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.validation)
                .having((f) => f.message, 'message', '该时间在所选星期已存在提醒'),
          ),
        );

        // Updating weekend reminder to everyday after deleting workday reverts DB value to 0..1439
        await service.deleteReminder(commandId: cmd(), id: workdayId);
        await service.updateReminder(
          commandId: cmd(),
          id: weekendId,
          hour: 20,
          minute: 0,
          weekdayMask: allWeekdaysReminderMask,
          tip: '每天汇总',
        );
        final updatedRow = await (db.select(
          db.reminderEvents,
        )..where((t) => t.id.equals(weekendId))).getSingle();
        expect(updatedRow.reminderTime, 1200);
        expect(scheduler.scheduledById[weekendId]!.weekdays, [
          1,
          2,
          3,
          4,
          5,
          6,
          7,
        ]);

        // Verify iOS expands subset weekdays into Apple 64-slot quota while OHOS counts 1 per alarm
        final fixedNow = DateTime(2026, 12, 10, 10, 0);
        await service.createReminder(
          commandId: cmd(),
          hour: 8,
          minute: 30,
          weekdayMask: workdaysReminderMask,
        );
        await service.saveDueReminderSettings(
          commandId: cmd(),
          settings: const DueReminderSettings(
            periodicEnabled: true,
            advanceDaysMode: 0,
          ),
        );
        for (var i = 0; i < 65; i++) {
          await db
              .into(db.recordPeriods)
              .insert(
                RecordPeriodsCompanion.insert(
                  recordType: RecordType.expense,
                  moneyMinor: BigInt.from(1000),
                  remark: Value('周期-$i'),
                  bookId: 1,
                  periodType: PeriodType.monthly,
                  periodTypeDate: '["15"]',
                  periodStartDate: DateTime(2026, 1, 15).millisecondsSinceEpoch,
                  periodEndDate: periodEndNever,
                  lastAddDate: Value(
                    DateTime(2026, 11, 15).millisecondsSinceEpoch,
                  ),
                  createTime: fixedNow.millisecondsSinceEpoch,
                ),
              );
        }

        final iosScheduler = InMemoryReminderScheduler();
        addTearDown(iosScheduler.dispose);
        final iosService = ReminderService(
          db,
          scheduler: iosScheduler,
          platformNameOverride: 'iOS',
        );
        await iosService.resyncAll(now: fixedNow);
        // 1 everyday (1 slot) + 1 workday (5 slots) = 6 daily slots -> 58 once slots (64 OS requests)
        expect(
          iosScheduler.scheduledList.where((r) => r.isDaily),
          hasLength(2),
        );
        expect(
          iosScheduler.scheduledList.where((r) => r.isOnce),
          hasLength(58),
        );
      },
    );
  });

  group('DueReminderSettings & SQLite resyncAll integration', () {
    test(
      'saves due_reminder_settings idempotently, syncs 4 financial due types, auto-clears on repayment, masks hidden accounts, and trims OHOS 30 quota',
      () async {
        final fixedNow = DateTime(2026, 12, 10, 10, 0);

        final settingsCmd = cmd();
        const customSettings = DueReminderSettings(
          creditRepayEnabled: true,
          fixedDepositEnabled: true,
          debtDueEnabled: true,
          periodicEnabled: true,
          remindMinuteOfDay: 9 * 60 + 30,
          advanceDaysMode: 0,
        );
        await service.saveDueReminderSettings(
          commandId: settingsCmd,
          settings: customSettings,
        );
        await service.saveDueReminderSettings(
          commandId: settingsCmd,
          settings: customSettings,
        );
        expect(await service.getDueReminderSettings(), customSettings);

        await expectLater(
          service.saveDueReminderSettings(
            commandId: settingsCmd,
            settings: customSettings.copyWith(advanceDaysMode: 3),
          ),
          throwsA(
            isA<Failure>().having((f) => f.code, 'code', FailureCode.conflict),
          ),
        );

        // 1. Active credit card with issued unpaid statement due 2026-12-25
        final creditInfo = CreditInfo()
          ..billDay = 5
          ..repaymentDay = 25
          ..billDayCounted = true;
        final cardId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '招行信用卡',
                balanceMinor: BigInt.from(-68000),
                type: AssetType.credit,
                createDate: fixedNow.millisecondsSinceEpoch,
                initMoneyMinor: BigInt.from(2000000),
                creditInfo: Value(creditInfo.encode()),
              ),
            );
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: 'rec-card-1',
                type: RecordType.expense,
                moneyMinor: BigInt.from(68000),
                recordTime: DateTime(2026, 12, 1, 12, 0).millisecondsSinceEpoch,
                assetId: Value(cardId),
                accountBookId: 1,
              ),
            );

        // 2. Active funding account with running fixed deposit due 2026-12-18
        final deposit = FixedDepositItem(
          moneyMinor: BigInt.from(1000000),
          annualRate: DecimalValue.parse('0.02'),
          depositDate: DateTime(2025, 12, 18).millisecondsSinceEpoch,
          dueDate: DateTime(2026, 12, 18).millisecondsSinceEpoch,
          expectedIncomeMinor: BigInt.from(20000),
        );
        final fundId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '建行储蓄卡',
                balanceMinor: BigInt.from(1000000),
                type: AssetType.normal,
                createDate: fixedNow.millisecondsSinceEpoch,
                initMoneyMinor: BigInt.from(1000000),
                fixedDepositInfo: Value(encodeFixedDepositList([deposit])),
              ),
            );

        // 3. Active debt due 2026-12-20
        final loan = LoanInfo(
          startDate: DateTime(2026, 6, 1).millisecondsSinceEpoch,
          endDate: DateTime(2026, 12, 20).millisecondsSinceEpoch,
          totalDebtMoneyMinor: BigInt.from(50000),
        );
        final debtId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '借款给阿明',
                balanceMinor: BigInt.from(50000),
                type: AssetType.debt,
                subType: const Value(AssetType.debtLend),
                isEffectiveAsset: const Value(0),
                createDate: fixedNow.millisecondsSinceEpoch,
                initMoneyMinor: BigInt.zero,
                loanInfo: Value(loan.encode()),
              ),
            );

        // 4. Active periodic rule due 2026-12-15
        await db
            .into(db.recordPeriods)
            .insert(
              RecordPeriodsCompanion.insert(
                recordType: RecordType.expense,
                moneyMinor: BigInt.from(3900),
                remark: const Value('视频会员'),
                assetId: Value(fundId),
                bookId: 1,
                periodType: PeriodType.monthly,
                periodTypeDate: '["15"]',
                periodStartDate: DateTime(2026, 1, 15).millisecondsSinceEpoch,
                periodEndDate: periodEndNever,
                lastAddDate: Value(
                  DateTime(2026, 11, 15).millisecondsSinceEpoch,
                ),
                createTime: fixedNow.millisecondsSinceEpoch,
              ),
            );

        final counts = await service.getDueReminderCounts(now: fixedNow);
        expect(counts.pendingCreditAccountCount, 1);
        expect(counts.runningFixedDepositCount, 1);
        expect(counts.datedActiveDebtCount, 1);
        expect(counts.activePeriodicRuleCount, 1);

        await service.resyncAll(now: fixedNow);
        expect(scheduler.scheduledList, hasLength(4));
        expect(scheduler.scheduledList.map((r) => r.route).toSet(), {
          '/assets/$cardId',
          '/deposits?assetId=$fundId',
          '/debts/$debtId',
          '/periodic',
        });

        // Hide fundId amount in asset_list_display_prefs -> deposit & periodic amounts masked
        final displayPrefs = AssetListDisplayPrefs(
          hiddenAmountAssetIds: <int>[fundId],
        );
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyAssetListDisplayPrefs,
                value: displayPrefs.encode(),
              ),
            );
        await service.resyncAll(now: fixedNow);
        final maskedDep = scheduler.scheduledList.singleWhere(
          (r) => r.route == '/deposits?assetId=$fundId',
        );
        final unmaskedCard = scheduler.scheduledList.singleWhere(
          (r) => r.route == '/assets/$cardId',
        );
        expect(maskedDep.body, isNot(contains('10000')));
        expect(unmaskedCard.body, contains('¥680.00'));

        // Enable global hideAssetMoney -> card amount is also masked
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: appSettingsPreferenceKey,
                value: const AppSettings(hideAssetMoney: true).encode(),
              ),
            );
        await service.resyncAll(now: fixedNow);
        final globalMaskedCard = scheduler.scheduledList.singleWhere(
          (r) => r.route == '/assets/$cardId',
        );
        expect(globalMaskedCard.body, isNot(contains('680')));

        // Repay credit card -> card reminder auto-clears
        await (db.update(db.assets)..where((t) => t.id.equals(cardId))).write(
          AssetsCompanion(balanceMinor: Value(BigInt.zero)),
        );
        await service.resyncAll(now: fixedNow);
        expect(
          scheduler.scheduledList.any((r) => r.route == '/assets/$cardId'),
          isFalse,
        );

        // Verify OHOS 30-item quota trimming in ReminderService
        for (var i = 0; i < 35; i++) {
          await db
              .into(db.recordPeriods)
              .insert(
                RecordPeriodsCompanion.insert(
                  recordType: RecordType.expense,
                  moneyMinor: BigInt.from(1000),
                  remark: Value('订阅-$i'),
                  bookId: 1,
                  periodType: PeriodType.monthly,
                  periodTypeDate: '["16"]',
                  periodStartDate: DateTime(2026, 1, 16).millisecondsSinceEpoch,
                  periodEndDate: periodEndNever,
                  lastAddDate: Value(
                    DateTime(2026, 11, 16).millisecondsSinceEpoch,
                  ),
                  createTime: fixedNow.millisecondsSinceEpoch,
                ),
              );
        }
        await service.createReminder(commandId: cmd(), hour: 20, minute: 0);
        final ohosScheduler = InMemoryReminderScheduler();
        addTearDown(ohosScheduler.dispose);
        final ohosService = ReminderService(
          db,
          scheduler: ohosScheduler,
          platformNameOverride: 'ohos',
        );
        await ohosService.resyncAll(now: fixedNow);
        expect(ohosScheduler.scheduledList, hasLength(30));
        expect(
          ohosScheduler.scheduledList.where((r) => r.isDaily),
          hasLength(1),
        );
      },
    );
  });

  group('MethodChannelReminderScheduler wire protocol & native bridge guards', () {
    test(
      'invokes com.tallyisle/reminders native methods & diagnostics accurately',
      () async {
        const channel = MethodChannel('com.tallyisle/reminders_test');
        final calls = <MethodCall>[];
        var pendingRoute = '/record/new';

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              calls.add(call);
              switch (call.method) {
                case 'areNotificationsEnabled':
                  return false;
                case 'requestPermission':
                  return true;
                case 'getDeliveryDiagnostics':
                  return <String, Object>{
                    'notificationsEnabled': true,
                    'exactAlarmGranted': false,
                    'ignoringBatteryOptimizations': false,
                    'canOpenOemAutostart': true,
                    'isSandboxedLinux': false,
                    'agentReminderDenied': false,
                  };
                case 'consumePendingLaunchRoute':
                  final r = pendingRoute;
                  pendingRoute = '';
                  return r.isEmpty ? null : r;
                default:
                  return null;
              }
            });

        final mcScheduler = MethodChannelReminderScheduler(channel: channel);
        addTearDown(() async {
          await mcScheduler.dispose();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
        });

        await mcScheduler.syncReminders([
          const ScheduledReminder(
            id: 7,
            hour: 20,
            minute: 0,
            title: '是时候来记账啦！',
            body: '每天 20:00 · 点击记一笔',
          ),
          ScheduledReminder.once(
            id: 1000099,
            year: 2026,
            month: 12,
            day: 25,
            hour: 9,
            minute: 0,
            title: '招行信用卡 今日到期还款',
            body: '本期已出账单待还 ¥680.00',
            route: '/assets/8',
          ),
        ]);
        expect(await mcScheduler.areNotificationsEnabled(), isFalse);
        expect(await mcScheduler.requestPermission(), isTrue);
        await mcScheduler.openNotificationSettings();
        final diag = await mcScheduler.getDeliveryDiagnostics();
        expect(diag.needsAndroidDeliveryProtection, isTrue);
        expect(diag.canOpenOemAutostart, isTrue);
        await mcScheduler.openExactAlarmSettings();
        await mcScheduler.openBatteryOptimizationSettings();
        await mcScheduler.openAutostartSettings();
        expect(await mcScheduler.consumePendingLaunchRoute(), '/record/new');
        expect(await mcScheduler.consumePendingLaunchRoute(), isNull);
        await mcScheduler.cancelReminder(7);
        await mcScheduler.cancelAll();

        expect(calls.map((c) => c.method).toList(), [
          'syncReminders',
          'areNotificationsEnabled',
          'requestPermission',
          'openNotificationSettings',
          'getDeliveryDiagnostics',
          'openExactAlarmSettings',
          'openBatteryOptimizationSettings',
          'openAutostartSettings',
          'consumePendingLaunchRoute',
          'consumePendingLaunchRoute',
          'cancelReminder',
          'cancelAll',
        ]);
        final syncArg =
            (calls.first.arguments as Map<Object?, Object?>)['reminders']
                as List<Object?>;
        expect(syncArg, hasLength(2));
        final firstMap = syncArg[0] as Map<Object?, Object?>;
        expect(firstMap['id'], 7);
        expect(firstMap['kind'], 'daily');
        expect(firstMap['route'], '/record/new');
        expect(firstMap['weekdays'], const <int>[1, 2, 3, 4, 5, 6, 7]);
        final secondMap = syncArg[1] as Map<Object?, Object?>;
        expect(secondMap['id'], 1000099);
        expect(secondMap['kind'], 'once');
        expect(secondMap['year'], 2026);
        expect(secondMap['route'], '/assets/8');
      },
    );

    test(
      'createReminderScheduler enables MethodChannel across all 6 target platforms',
      () async {
        for (final platform in const <TargetPlatform>[
          TargetPlatform.android,
          TargetPlatform.iOS,
          TargetPlatform.macOS,
          TargetPlatform.windows,
          TargetPlatform.linux,
        ]) {
          debugDefaultTargetPlatformOverride = platform;
          final s = createReminderScheduler();
          expect(s, isA<MethodChannelReminderScheduler>());
          await s.dispose();
        }
        debugDefaultTargetPlatformOverride = null;
        final ohos = createReminderScheduler(isOhosOverride: true);
        expect(ohos, isA<MethodChannelReminderScheduler>());
        await ohos.dispose();
      },
    );

    test(
      'six-platform native reminder bridge files exist and obey strict compiler redlines',
      () {
        final androidKt = File(
          'android/app/src/main/kotlin/com/tallyisle/app/ReminderScheduler.kt',
        ).readAsStringSync();
        expect(androidKt, contains('ACTION_REQUEST_SCHEDULE_EXACT_ALARM'));
        expect(
          androidKt,
          contains('ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS'),
        );
        expect(androidKt, contains('AutoStartManagementActivity'));
        expect(androidKt, contains('normalizeWeekdays'));
        expect(androidKt, contains('calendarDayOfWeekToIso'));

        final ohosEts = File(
          'ohos/entry/src/main/ets/plugins/ReminderBridge.ets',
        ).readAsStringSync();
        expect(ohosEts, contains('REMINDER_TYPE_CALENDAR'));
        expect(ohosEts, contains('agentReminderDenied'));
        expect(
          ohosEts,
          contains('daysOfWeek: normalizeWeekdays(item.weekdays)'),
        );

        for (final applePath in const <String>[
          'ios/Runner/ReminderBridge.swift',
          'macos/Runner/ReminderBridge.swift',
        ]) {
          final swiftSrc = File(applePath).readAsStringSync();
          expect(swiftSrc, contains('Calendar(identifier: .gregorian)'));
          expect(swiftSrc, contains('(isoWeekday % 7) + 1'));
          expect(swiftSrc, contains('.w\\(isoWeekday)'));
          expect(swiftSrc, contains('weekdayPrefix'));
        }

        final winCpp = File(
          'windows/runner/reminder_bridge.cpp',
        ).readAsStringSync();
        expect(winCpp, contains('ScheduledToastNotification'));
        expect(winCpp, contains('runtimeobject.lib'));
        expect(winCpp, contains('kDailyScanHorizonDays = 28'));
        expect(winCpp, contains('ExtractWeekdaysMask'));
        expect(RegExp(r'\b(try|catch|throw)\b').hasMatch(winCpp), isFalse);
        expect(RegExp(r'\bstd::sto[a-z]+\b').hasMatch(winCpp), isFalse);
        expect(winCpp.contains('std::filesystem'), isFalse);

        final linuxCc = File(
          'linux/runner/reminder_bridge.cc',
        ).readAsStringSync();
        expect(linuxCc, contains('tallyisle_fire_due_reminders'));
        expect(linuxCc, contains('org.freedesktop.Notifications'));
        expect(linuxCc, contains('tallyisle-reminder.timer'));
        expect(linuxCc, contains('"weekdays_mask"'));
        expect(linuxCc, contains('g_date_time_get_day_of_week'));
        expect(linuxCc.contains('reinterpret_cast'), isFalse);
      },
    );

    test(
      'ReminderService SQLite resyncAll clears FIFO credit due alarm when discounted repayment + cross-period refund pay off issued statement',
      () async {
        final fixedNow = DateTime(2026, 3, 20, 10, 0);
        await service.saveDueReminderSettings(
          commandId: cmd(),
          settings: const DueReminderSettings(
            creditRepayEnabled: true,
            remindMinuteOfDay: 9 * 60 + 30,
            advanceDaysMode: 0,
          ),
        );

        final bankId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '招行储蓄卡',
                balanceMinor: BigInt.from(500000),
                type: AssetType.normal,
                createDate: DateTime(2026, 1, 1).millisecondsSinceEpoch,
                initMoneyMinor: BigInt.from(500000),
              ),
            );
        final fifoInfo = CreditInfo()
          ..billDay = 10
          ..repaymentDay = 25
          ..billDayCounted = true
          ..allocationMode = CreditDebtAllocationMode.fifo;
        final cardId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '中信i白金',
                balanceMinor: BigInt.from(-40000),
                type: AssetType.credit,
                createDate: DateTime(2026, 1, 1).millisecondsSinceEpoch,
                initMoneyMinor: BigInt.from(2000000),
                creditInfo: Value(fifoInfo.encode()),
              ),
            );

        // Issued P3 (2026-03-02, due 2026-03-25): 1000.00 expense
        // Unissued P4 (2026-03-16): 400.00 new expense
        // Plus partial repayment 590.00 + 10.00 discount = 600.00 gross -> P3 still owes 400.00? Wait:
        // If balance = -(1000 + 400 - 600) = -800.00 initially:
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: 'fifo-p3-exp',
                type: RecordType.expense,
                moneyMinor: BigInt.from(100000),
                recordTime: DateTime(2026, 3, 2, 12).millisecondsSinceEpoch,
                assetId: Value(cardId),
                accountBookId: 1,
              ),
            );
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: 'fifo-p4-new',
                type: RecordType.expense,
                moneyMinor: BigInt.from(40000),
                recordTime: DateTime(2026, 3, 16, 12).millisecondsSinceEpoch,
                assetId: Value(cardId),
                accountBookId: 1,
              ),
            );
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: 'fifo-p4-repay1',
                type: RecordType.transfer,
                moneyMinor: BigInt.from(59000),
                discountMinor: Value(BigInt.from(1000)),
                recordTime: DateTime(2026, 3, 17, 12).millisecondsSinceEpoch,
                fromAssetId: Value(bankId),
                toAssetId: Value(cardId),
                accountBookId: 1,
              ),
            );
        await (db.update(db.assets)..where((t) => t.id.equals(cardId))).write(
          AssetsCompanion(balanceMinor: Value(BigInt.from(-80000))),
        );

        await service.resyncAll(now: fixedNow);
        expect(scheduler.scheduledList, hasLength(1));
        expect(scheduler.scheduledList.single.body, contains('400.00'));

        // Now add a -400.00 cross-period refund on 2026-03-18 (balance -> -400.00):
        // Under FIFO, C = 600 + 400 = 1000 clears P3 completely -> alarm cancelled!
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: 'fifo-p4-refund',
                type: RecordType.expense,
                moneyMinor: BigInt.from(-40000),
                recordTime: DateTime(2026, 3, 18, 12).millisecondsSinceEpoch,
                assetId: Value(cardId),
                accountBookId: 1,
              ),
            );
        await (db.update(db.assets)..where((t) => t.id.equals(cardId))).write(
          AssetsCompanion(balanceMinor: Value(BigInt.from(-40000))),
        );

        await service.resyncAll(now: fixedNow);
        expect(scheduler.scheduledList, isEmpty);
        expect(
          (await service.getDueReminderCounts(
            now: fixedNow,
          )).pendingCreditAccountCount,
          0,
        );
      },
    );
  });
}
