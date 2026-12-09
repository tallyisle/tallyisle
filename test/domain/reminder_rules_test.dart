import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/debt_rules.dart';
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/domain/rules/periodic_records.dart';
import 'package:tallyisle/domain/rules/reminder_rules.dart';

void main() {
  group('ReminderTime & docs/modules/reminder.md R1 normalization', () {
    test('validates hour and minute boundaries', () {
      expect(ReminderTime(0, 0).minuteOfDay, 0);
      expect(ReminderTime(0, 0).dailyLabel, '每天 00:00');
      expect(ReminderTime(23, 59).minuteOfDay, 1439);
      expect(ReminderTime(23, 59).dailyLabel, '每天 23:59');
      expect(ReminderTime.fromMinuteOfDay(750), ReminderTime(12, 30));

      expect(
        () => ReminderTime(-1, 0),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );
      expect(() => ReminderTime(24, 0), throwsA(isA<Failure>()));
      expect(() => ReminderTime(10, 60), throwsA(isA<Failure>()));
      expect(() => ReminderTime.fromMinuteOfDay(1440), throwsA(isA<Failure>()));
    });

    test(
      'normalizes minuteOfDay (0..1439) and legacy epoch-ms timestamps across arbitrary base dates (docs/modules/reminder.md R1)',
      () {
        expect(ReminderTime.normalizeStored(480), ReminderTime(8, 0));
        expect(normalizeReminderMinuteOfDay(1200), 1200);

        final legacy2020 = DateTime(2020, 12, 19, 20, 0).millisecondsSinceEpoch;
        expect(legacy2020, greaterThanOrEqualTo(1440));
        final norm2020 = ReminderTime.normalizeStored(legacy2020);
        expect(norm2020, ReminderTime(20, 0));
        expect(norm2020.minuteOfDay, 1200);
        expect(norm2020.dailyLabel, '每天 20:00');

        final legacy2025 = DateTime(
          2025,
          7,
          4,
          8,
          5,
          32,
          123,
        ).millisecondsSinceEpoch;
        final norm2025 = ReminderTime.normalizeStored(legacy2025);
        expect(norm2025, ReminderTime(8, 5));
        expect(norm2025.minuteOfDay, 485);
      },
    );
  });

  group('Golden vectors: duplicate check, sorting, and neutral copy', () {
    test(
      'docs/modules/reminder.md R1: rejects duplicate (hour, minute) and allows editing tip of same ID',
      () {
        final legacy2000 = DateTime(2020, 12, 19, 20, 0).millisecondsSinceEpoch;
        final existing = [
          ReminderItem.fromStored(
            id: 1,
            rawReminderTime: legacy2000,
            rawReminderTip: '',
          ),
          ReminderItem(id: 2, time: ReminderTime(8, 30), customTip: '早饭'),
        ];

        expect(
          () => validateNoDuplicateReminderTime(existing, ReminderTime(20, 0)),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.validation)
                .having((f) => f.message, 'message', '不能重复创建提醒时间'),
          ),
        );

        expect(
          () => validateNoDuplicateReminderTime(
            existing,
            ReminderTime(20, 0),
            excludingId: 1,
          ),
          returnsNormally,
        );

        expect(
          () => validateNoDuplicateReminderTime(
            existing,
            ReminderTime(8, 30),
            excludingId: 1,
          ),
          throwsA(
            isA<Failure>().having((f) => f.message, 'message', '不能重复创建提醒时间'),
          ),
        );
      },
    );

    test(
      'docs/modules/reminder.md R1: sorts 22:15, 08:00, 12:30 ascending to 08:00 -> 12:30 -> 22:15 even with mixed legacy timestamps',
      () {
        final items = [
          ReminderItem.fromStored(
            id: 10,
            rawReminderTime: DateTime(
              2020,
              12,
              19,
              22,
              15,
            ).millisecondsSinceEpoch,
          ),
          ReminderItem.fromStored(
            id: 11,
            rawReminderTime: DateTime(2026, 3, 15, 8, 0).millisecondsSinceEpoch,
          ),
          ReminderItem(id: 12, time: ReminderTime(12, 30)),
        ];

        final sorted = sortReminderItems(items);
        expect(sorted.map((e) => e.displayTime).toList(), [
          '每天 08:00',
          '每天 12:30',
          '每天 22:15',
        ]);
        expect(sorted.map((e) => e.id).toList(), [11, 12, 10]);
      },
    );

    test(
      'docs/modules/reminder.md R1..R3 & BRAND-001: preserves blank tip as empty and displays neutral copy without original brand',
      () {
        final nullTipItem = ReminderItem.fromStored(
          id: 1,
          rawReminderTime: 20 * 60,
          rawReminderTip: null,
        );
        final blankTipItem = ReminderItem(
          id: 2,
          time: ReminderTime(20, 0),
          customTip: '   \t  ',
        );
        final customTipItem = ReminderItem(
          id: 3,
          time: ReminderTime(21, 0),
          customTip: '  睡前核对今日开销  ',
        );

        expect(nullTipItem.customTip, isEmpty);
        expect(nullTipItem.displayTime, '每天 20:00');
        expect(nullTipItem.displayTip, '是时候来记账啦！');
        expect(nullTipItem.notificationTitle, '是时候来记账啦！');
        expect(nullTipItem.notificationTitle.contains('一羽记账'), isFalse);
        expect(nullTipItem.notificationBody.contains('一羽记账'), isFalse);

        expect(blankTipItem.customTip, isEmpty);
        expect(blankTipItem.displayTip, '是时候来记账啦！');

        expect(customTipItem.customTip, '睡前核对今日开销');
        expect(customTipItem.displayTip, '睡前核对今日开销');
        expect(customTipItem.notificationTitle, '睡前核对今日开销');
      },
    );
  });

  group('docs/modules/reminder.md R3 daily fire calculation', () {
    test('schedules later today when before target time, else tomorrow', () {
      final target = ReminderTime(20, 0);

      final before = DateTime(2026, 11, 11, 19, 59, 30);
      expect(
        computeNextReminderFireTime(target, before),
        DateTime(2026, 11, 11, 20, 0),
      );

      final exact = DateTime(2026, 11, 11, 20, 0, 0);
      expect(
        computeNextReminderFireTime(target, exact),
        DateTime(2026, 11, 12, 20, 0),
      );

      final lateNight = ReminderTime(23, 55);
      final afterMidnightWake = DateTime(2026, 11, 12, 0, 4, 0);
      expect(
        computeNextReminderFireTime(lateNight, afterMidnightWake),
        DateTime(2026, 11, 12, 23, 55),
      );
    });
  });

  group('DueReminderSettings & ScheduledReminder codec', () {
    test(
      'defaults, JSON round-trip, corrupt fallback, and validation boundaries',
      () {
        expect(prefKeyDueReminderSettings, 'due_reminder_settings');
        const defaults = DueReminderSettings.defaults;
        expect(defaults.creditRepayEnabled, isTrue);
        expect(defaults.fixedDepositEnabled, isTrue);
        expect(defaults.debtDueEnabled, isTrue);
        expect(defaults.periodicEnabled, isFalse);
        expect(defaults.remindMinuteOfDay, 540);
        expect(defaults.advanceDaysMode, 3);
        expect(defaults.advanceDayOffsets, const <int>[3, 0]);
        expect(defaults.scheduleSummaryLabel, '提前 3 天 · 09:00');

        final custom = defaults
            .copyWith(
              periodicEnabled: true,
              remindMinuteOfDay: 8 * 60 + 30,
              advanceDaysMode: 1,
            )
            .validated();
        expect(custom.advanceDayOffsets, const <int>[1, 0]);
        expect(custom.scheduleSummaryLabel, '提前 1 天 · 08:30');
        expect(DueReminderSettings.parse(custom.encode()), custom);

        expect(
          custom.copyWith(advanceDaysMode: 0).advanceDayOffsets,
          const <int>[0],
        );
        expect(
          custom.copyWith(advanceDaysMode: 0).scheduleSummaryLabel,
          '当天 · 08:30',
        );
        expect(DueReminderSettings.parse(null), defaults);
        expect(DueReminderSettings.parse('  '), defaults);
        expect(DueReminderSettings.parse('{invalid json'), defaults);

        expect(
          () => const DueReminderSettings(advanceDaysMode: 2).validated(),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );
        expect(
          () => const DueReminderSettings(remindMinuteOfDay: 1440).validated(),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );
      },
    );

    test('ScheduledReminder preserves legacy daily map and once fields', () {
      final legacy = ScheduledReminder.fromMap(const <Object?, Object?>{
        'id': 3,
        'hour': 20,
        'minute': 15,
        'title': '记账',
        'body': '点击记一笔',
      });
      expect(legacy.kind, 'daily');
      expect(legacy.isDaily, isTrue);
      expect(legacy.route, '/record/new');
      expect(legacy.year, isNull);

      final once = ScheduledReminder.once(
        id: 1000042,
        year: 2026,
        month: 12,
        day: 20,
        hour: 9,
        minute: 0,
        title: '招行信用卡 还款提醒',
        body: '待还 ¥1200.00',
        route: '/assets/5',
      );
      expect(once.isOnce, isTrue);
      expect(once.kindEnum, ScheduledReminderKind.once);
      expect(ScheduledReminder.fromMap(once.toMap()), once);
    });
  });

  group('computeDueScheduledReminders golden vectors', () {
    final now = DateTime(2026, 12, 12, 10, 0);

    test(
      'credit repayment uses range start-day strict rule and auto-clears once billed statement is repaid',
      () {
        final creditInfo = CreditInfo()
          ..billDay = 10
          ..repaymentDay = 20
          ..repaymentDayEnd = 25
          ..billDayCounted = true;

        final billedSpend = DueReminderRecordInput(
          id: 'r-billed',
          recordTime: DateTime(2026, 12, 5, 14, 0).millisecondsSinceEpoch,
          type: RecordType.expense,
          moneyMinor: BigInt.from(150000),
          assetId: 8,
        );
        final unbilledSpend = DueReminderRecordInput(
          id: 'r-unbilled',
          recordTime: DateTime(2026, 12, 11, 18, 0).millisecondsSinceEpoch,
          type: RecordType.expense,
          moneyMinor: BigInt.from(40000),
          assetId: 8,
        );

        final unpaidCard = DueReminderAssetInput(
          id: 8,
          name: '招行信用卡',
          type: AssetType.credit,
          balanceMinor: BigInt.from(-190000),
          creditInfo: creditInfo.encode(),
        );

        final pending = computeDueScheduledReminders(
          settings: DueReminderSettings.defaults,
          assets: [unpaidCard],
          records: [billedSpend, unbilledSpend],
          periodicRules: const [],
          now: now,
        );

        // Range 20~25 uses start day 12-20 -> advance 3 days (12-17 09:00) + due day (12-20 09:00)
        expect(pending, hasLength(2));
        expect(
          pending.every((r) => r.id >= dueReminderMinId && r.isOnce),
          isTrue,
        );
        expect(pending[0].day, 17);
        expect(pending[0].route, '/assets/8');
        expect(pending[0].body, contains('¥1500.00'));
        expect(pending[1].day, 20);
        expect(pending[1].title, '招行信用卡 今日到期还款');

        // Repay the 1500.00 billed statement; 400.00 unbilled spend remains on card
        final repayRec = DueReminderRecordInput(
          id: 'r-repay',
          recordTime: DateTime(2026, 12, 12, 9, 0).millisecondsSinceEpoch,
          type: RecordType.transfer,
          moneyMinor: BigInt.from(150000),
          fromAssetId: 1,
          toAssetId: 8,
        );
        final repaidCard = DueReminderAssetInput(
          id: 8,
          name: '招行信用卡',
          type: AssetType.credit,
          balanceMinor: BigInt.from(-40000),
          creditInfo: creditInfo.encode(),
        );

        final afterRepay = computeDueScheduledReminders(
          settings: DueReminderSettings.defaults,
          assets: [repaidCard],
          records: [billedSpend, unbilledSpend, repayRec],
          periodicRules: const [],
          now: now,
        );
        expect(afterRepay, isEmpty);
      },
    );

    test(
      'fixed deposit, debt maturity, and periodic execution (with exi.rt override) schedule within 60-day window and auto-clear on settlement',
      () {
        final runningDeposit = FixedDepositItem(
          moneyMinor: BigInt.from(5000000),
          annualRate: DecimalValue.parse('0.021'),
          depositDate: DateTime(2025, 12, 18).millisecondsSinceEpoch,
          dueDate: DateTime(2026, 12, 18).millisecondsSinceEpoch,
          expectedIncomeMinor: BigInt.from(105000),
          status: FixedDepositStatus.running,
        );
        final settledDeposit = runningDeposit.copyWith(
          dueDate: DateTime(2026, 12, 19).millisecondsSinceEpoch,
          status: FixedDepositStatus.settled,
        );
        final farFutureDeposit = runningDeposit.copyWith(
          dueDate: DateTime(2027, 4, 1).millisecondsSinceEpoch,
        );

        final bankAsset = DueReminderAssetInput(
          id: 3,
          name: '工行储蓄卡',
          type: AssetType.normal,
          balanceMinor: BigInt.from(5000000),
          fixedDepositInfo: encodeFixedDepositList([
            runningDeposit,
            settledDeposit,
            farFutureDeposit,
          ]),
        );

        final activeLoan = LoanInfo(
          startDate: DateTime(2026, 1, 1).millisecondsSinceEpoch,
          endDate: DateTime(2026, 12, 14).millisecondsSinceEpoch,
          totalDebtMoneyMinor: BigInt.from(300000),
          manualSettled: false,
        );
        final debtAsset = DueReminderAssetInput(
          id: 12,
          name: '朋友小王',
          type: AssetType.debt,
          subType: AssetType.debtLend,
          balanceMinor: BigInt.from(200000),
          loanInfo: activeLoan.encode(),
        );
        final settledDebt = DueReminderAssetInput(
          id: 13,
          name: '已结清借入',
          type: AssetType.debt,
          subType: AssetType.debtBorrow,
          balanceMinor: BigInt.from(100000),
          loanInfo: activeLoan.copyWith(manualSettled: true).encode(),
        );

        final extra = PeriodExtra()
          ..recordTimeEnabled = true
          ..recordTime = '08:30';
        final periodicRule = DueReminderPeriodicInput(
          id: 5,
          recordType: RecordType.expense,
          moneyMinor: BigInt.from(250000),
          remark: '房租',
          assetId: 3,
          state: PeriodState.active,
          periodType: PeriodType.monthly,
          periodTypeDate: '["15"]',
          periodStartDate: DateTime(2026, 1, 15).millisecondsSinceEpoch,
          periodEndDate: periodEndNever,
          lastAddDate: DateTime(2026, 11, 15).millisecondsSinceEpoch,
          exi: extra.encode(),
        );

        final settings = DueReminderSettings.defaults.copyWith(
          periodicEnabled: true,
        );
        final reminders = computeDueScheduledReminders(
          settings: settings,
          assets: [bankAsset, debtAsset, settledDebt],
          records: const [],
          periodicRules: [periodicRule],
          now: now,
        );

        // Expected:
        // - Debt due 12-14: advance-3 (12-11 09:00) is <= now (12-12 10:00), so ONLY 12-14 09:00!
        // - Periodic due 12-15 at exi.rt 08:30 -> 12-15 08:30!
        // - Running deposit due 12-18: 12-15 09:00 + 12-18 09:00!
        // (Settled deposit, >60-day deposit, and manualSettled debt are all excluded!)
        expect(
          reminders
              .map(
                (r) => '${r.month}-${r.day} ${r.hour}:${r.minute} ${r.route}',
              )
              .toList(),
          [
            '12-14 9:0 /debts/12',
            '12-15 8:30 /periodic',
            '12-15 9:0 /deposits?assetId=3',
            '12-18 9:0 /deposits?assetId=3',
          ],
        );

        // Deterministic IDs across repeated invocations
        final secondRun = computeDueScheduledReminders(
          settings: settings,
          assets: [bankAsset, debtAsset, settledDebt],
          records: const [],
          periodicRules: [periodicRule],
          now: now,
        );
        expect(
          reminders.map((r) => r.id).toList(),
          secondRun.map((r) => r.id).toList(),
        );
      },
    );

    test(
      'privacy masking hides exact amounts under global hideAssetMoney or per-account hiddenAmountAssetIds',
      () {
        final dep = FixedDepositItem(
          moneyMinor: BigInt.from(888800),
          annualRate: DecimalValue.parse('0.025'),
          depositDate: DateTime(2026, 6, 1).millisecondsSinceEpoch,
          dueDate: DateTime(2026, 12, 20).millisecondsSinceEpoch,
          expectedIncomeMinor: BigInt.from(11110),
        );
        final hiddenBank = DueReminderAssetInput(
          id: 21,
          name: '私房钱卡',
          type: AssetType.normal,
          balanceMinor: BigInt.from(888800),
          fixedDepositInfo: encodeFixedDepositList([dep]),
        );
        final visibleBank = DueReminderAssetInput(
          id: 22,
          name: '日常工资卡',
          type: AssetType.normal,
          balanceMinor: BigInt.from(888800),
          fixedDepositInfo: encodeFixedDepositList([dep]),
        );

        final perAccountMasked = computeDueScheduledReminders(
          settings: const DueReminderSettings(advanceDaysMode: 0),
          assets: [hiddenBank, visibleBank],
          records: const [],
          periodicRules: const [],
          now: now,
          hiddenAmountAssetIds: const <int>{21},
        );
        final hiddenReminder = perAccountMasked.singleWhere(
          (r) => r.route == '/deposits?assetId=21',
        );
        final visibleReminder = perAccountMasked.singleWhere(
          (r) => r.route == '/deposits?assetId=22',
        );
        expect(hiddenReminder.body, isNot(contains('8888')));
        expect(visibleReminder.body, contains('¥8888.00'));

        final globalMasked = computeDueScheduledReminders(
          settings: const DueReminderSettings(advanceDaysMode: 0),
          assets: [hiddenBank, visibleBank],
          records: const [],
          periodicRules: const [],
          now: now,
          hideAssetMoney: true,
        );
        for (final r in globalMasked) {
          expect(r.body, isNot(contains('8888')));
        }
      },
    );

    test(
      'trimRemindersForPlatformQuota preserves daily reminders first and fills nearest once slots (64 Apple, 30 HarmonyOS)',
      () {
        expect(pendingQuotaForPlatformName('iOS'), 64);
        expect(pendingQuotaForPlatformName('macOS'), 64);
        expect(pendingQuotaForPlatformName('ohos'), 30);
        expect(pendingQuotaForPlatformName('android'), isNull);
        expect(pendingQuotaForPlatformName('windows'), isNull);
        expect(pendingQuotaForPlatformName('linux'), isNull);

        final daily = <ScheduledReminder>[
          ScheduledReminder.fromItem(
            ReminderItem(id: 2, time: ReminderTime(21, 0)),
          ),
          ScheduledReminder.fromItem(
            ReminderItem(id: 1, time: ReminderTime(8, 0)),
          ),
          ScheduledReminder.fromItem(
            ReminderItem(id: 3, time: ReminderTime(12, 30)),
          ),
        ];

        final onceReversed = <ScheduledReminder>[
          for (var i = 75; i >= 1; i--)
            ScheduledReminder.once(
              id: 1000000 + i,
              year: 2026,
              month: 12,
              day: 13,
              hour: 9,
              minute: 0,
              fireAtEpochMs: now.millisecondsSinceEpoch + i * 3600 * 1000,
              title: 'Due #$i',
              body: 'Body #$i',
              route: '/periodic',
            ),
        ];

        final ohosTrimmed = trimRemindersForPlatformQuota(
          [...onceReversed, ...daily],
          maxPendingCount: ohosPendingReminderQuota,
          now: now,
        );
        expect(ohosTrimmed, hasLength(30));
        expect(ohosTrimmed.take(3).map((r) => r.id).toList(), [1, 3, 2]);
        expect(ohosTrimmed.skip(3).map((r) => r.id).toList(), [
          for (var i = 1; i <= 27; i++) 1000000 + i,
        ]);

        final appleTrimmed = trimRemindersForPlatformQuota(
          [...onceReversed, ...daily],
          maxPendingCount: applePendingNotificationQuota,
          now: now,
        );
        expect(appleTrimmed, hasLength(64));
        expect(appleTrimmed.take(3).map((r) => r.id).toList(), [1, 3, 2]);
        expect(appleTrimmed.skip(3).map((r) => r.id).toList(), [
          for (var i = 1; i <= 61; i++) 1000000 + i,
        ]);
      },
    );

    test(
      'periodic due reminder uses unified remindTime when exi.rte is absent or false even if legacy time is 00:00 (P3-4)',
      () {
        final now = DateTime(2026, 12, 12, 10, 0);
        final legacyRuleNullExi = DueReminderPeriodicInput(
          id: 91,
          recordType: RecordType.expense,
          moneyMinor: BigInt.from(3000),
          remark: '历史导入周期单',
          state: PeriodState.active,
          periodType: PeriodType.monthly,
          periodTypeDate: '["15"]',
          periodStartDate: DateTime(2026, 1, 15).millisecondsSinceEpoch,
          periodEndDate: periodEndNever,
          lastAddDate: DateTime(2026, 11, 15).millisecondsSinceEpoch,
          time: '00:00',
        );
        final settings = DueReminderSettings.defaults.copyWith(
          periodicEnabled: true,
          remindMinuteOfDay: 9 * 60 + 15,
          advanceDaysMode: 0,
        );
        final items = computeDueScheduledReminders(
          settings: settings,
          assets: const [],
          records: const [],
          periodicRules: [legacyRuleNullExi],
          now: now,
        );
        expect(items, hasLength(1));
        expect(items.single.hour, 9);
        expect(items.single.minute, 15);
      },
    );
  });
}
