import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/domain/rules/reminder_rules.dart';
import 'package:tallyisle/features/common/tally_form_fields.dart';
import 'package:tallyisle/features/common/tally_settings_ui.dart';
import 'package:tallyisle/features/reminder/reminder_page.dart';
import 'package:tallyisle/features/reminder/reminder_providers.dart';
import 'package:tallyisle/platform/notifications.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Widget buildApp({
    required AppDatabase db,
    required ReminderScheduler scheduler,
    bool? isDesktopOverride,
  }) => ProviderScope(
    key: UniqueKey(),
    retry: (_, _) => null,
    overrides: [
      databaseProvider.overrideWith((ref) async => db),
      reminderSchedulerProvider.overrideWithValue(scheduler),
      desktopModeOverrideProvider.overrideWithValue(isDesktopOverride),
    ],
    child: MaterialApp(
      builder: (context, child) => isDesktopOverride == null
          ? (child ?? const SizedBox.shrink())
          : DesktopAdaptiveScope(
              isDesktop: isDesktopOverride,
              child: child ?? const SizedBox.shrink(),
            ),
      home: const ReminderPage(),
    ),
  );

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 35));
    }
  }

  Future<void> pickInlineTimeViaWheel(
    WidgetTester tester, {
    required Key triggerRowKey,
    required int hour,
    required int minute,
  }) async {
    await tester.ensureVisible(find.byKey(triggerRowKey));
    await tester.pump();
    await tester.tap(find.byKey(triggerRowKey));
    await settle(tester);

    final hourWheel = tester.widget<ListWheelScrollView>(
      find.byKey(const Key('datetime-wheel-hour')),
    );
    final minuteWheel = tester.widget<ListWheelScrollView>(
      find.byKey(const Key('datetime-wheel-minute')),
    );
    (hourWheel.controller! as FixedExtentScrollController).jumpToItem(hour);
    (minuteWheel.controller! as FixedExtentScrollController).jumpToItem(minute);
    await tester.pump();

    final confirmBtn = find.byKey(const Key('datetime-confirm-btn'));
    await tester.ensureVisible(confirmBtn);
    await tester.pump();
    await tester.tap(confirmBtn);
    await settle(tester);
  }

  Future<void> pickInlineTimeViaKeyboard(
    WidgetTester tester, {
    required Key triggerRowKey,
    required int hour,
    required int minute,
  }) async {
    await tester.ensureVisible(find.byKey(triggerRowKey));
    await tester.pump();
    await tester.tap(find.byKey(triggerRowKey));
    await settle(tester);

    // Switch 2-col wheel -> 24h dial -> inline keyboard direct input
    final toggleStyleBtn = find.byKey(const Key('datetime-toggle-style-btn'));
    await tester.ensureVisible(toggleStyleBtn);
    await tester.pump();
    await tester.tap(toggleStyleBtn);
    await settle(tester);

    final inputToggleBtn = find.byKey(const Key('datetime-dial-input-toggle'));
    await tester.ensureVisible(inputToggleBtn);
    await tester.pump();
    await tester.tap(inputToggleBtn);
    await settle(tester);

    await tester.enterText(
      find.byKey(const Key('datetime-hour-input')),
      hour.toString().padLeft(2, '0'),
    );
    await tester.enterText(
      find.byKey(const Key('datetime-minute-input')),
      minute.toString().padLeft(2, '0'),
    );
    await tester.pump();

    final confirmBtn = find.byKey(const Key('datetime-confirm-btn'));
    await tester.ensureVisible(confirmBtn);
    await tester.pump();
    await tester.tap(confirmBtn);
    await settle(tester);
  }

  testWidgets(
    'R4 permission banner is non-blocking, opens settings or grants permission without force-exiting page',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final scheduler = InMemoryReminderScheduler(
        notificationsEnabled: false,
        permissionGrantResult: false,
      );

      await tester.pumpWidget(buildApp(db: db, scheduler: scheduler));
      await settle(tester);

      expect(find.byKey(const Key('reminder_page')), findsOneWidget);
      expect(
        find.byKey(const Key('reminder_permission_banner')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('reminder_permission_action')));
      await settle(tester);
      expect(scheduler.requestPermissionCount, 1);
      expect(scheduler.openSettingsCount, 1);
      expect(find.byKey(const Key('reminder_page')), findsOneWidget);

      scheduler.permissionGrantResult = true;
      await tester.tap(find.byKey(const Key('reminder_permission_action')));
      await settle(tester);
      expect(find.byKey(const Key('reminder_permission_banner')), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'ReminderPage flow: unified TallyFormCards, zero mobile FAB, compact tap-to-create empty state, create, sort, reject duplicate, edit blank tip safely, and confirm before delete (docs/modules/reminder.md §1, R1..R3)',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final scheduler = InMemoryReminderScheduler();

      await tester.pumpWidget(buildApp(db: db, scheduler: scheduler));
      await settle(tester);

      // Both daily and due sections render as flat TallySettingsSections without
      // nested TallyFormCard / TallyFormTile boxes or floating FAB occlusion.
      expect(find.byType(FloatingActionButton), findsNothing);
      expect(find.byType(TallyFormCard), findsNothing);
      expect(find.byType(TallyFormTile), findsNothing);
      expect(find.byKey(const Key('daily_reminder_card')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('daily_reminder_card')),
          matching: find.byType(TallySettingsCard),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('due_reminder_card')), findsOneWidget);
      // Redundant static caption under '账务到期提醒' must be absent
      expect(find.textContaining('退回后台或关闭窗口后仍由系统准点提醒'), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const Key('daily_reminder_card')),
          matching: find.byKey(const Key('add_reminder_fab')),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('reminder_empty_state')), findsOneWidget);
      expect(find.text('定时记账提醒'), findsOneWidget);
      expect(find.text('暂未添加定时记账提醒'), findsOneWidget);
      expect(find.text('暂无记账提醒'), findsNothing);

      final dailyRect = tester.getRect(
        find.byKey(const Key('daily_reminder_card')),
      );
      final dueRect = tester.getRect(
        find.byKey(const Key('due_reminder_card')),
      );
      expect(dailyRect.top, greaterThanOrEqualTo(0));
      expect(dueRect.top, greaterThan(dailyRect.bottom));
      expect(dueRect.bottom, lessThanOrEqualTo(844));

      // 1. Tap compact empty state row directly to create 22:15 with blank tip
      await tester.tap(find.byKey(const Key('reminder_empty_state')));
      await settle(tester);

      // Verify reminder_time_row fills the entire 16dp TallySettingsCard width with zero trailing void
      expect(find.byKey(const Key('reminder_hour_input')), findsNothing);
      expect(find.byKey(const Key('reminder_minute_input')), findsNothing);
      expect(
        find.byKey(const Key('reminder_clock_picker_button')),
        findsNothing,
      );
      final timeRowFinder = find.byKey(const Key('reminder_time_row'));
      expect(timeRowFinder, findsOneWidget);
      final timeCardFinder = find.ancestor(
        of: timeRowFinder,
        matching: find.byType(TallySettingsCard),
      );
      final timeCardRect = tester.getRect(timeCardFinder.first);
      final timeRowRect = tester.getRect(timeRowFinder);
      expect(timeRowRect.width, closeTo(timeCardRect.width, 0.5));
      final reminderChevronRect = tester.getRect(
        find.descendant(
          of: timeRowFinder,
          matching: find.byIcon(Icons.chevron_right_rounded),
        ),
      );
      expect(
        timeCardRect.right - reminderChevronRect.right,
        lessThanOrEqualTo(16.0),
      );

      await pickInlineTimeViaWheel(
        tester,
        triggerRowKey: const Key('reminder_time_row'),
        hour: 22,
        minute: 15,
      );
      // Mobile sheet never stacked a centered Dialog when picking time inline
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.byType(Dialog), findsNothing);
      expect(find.text('22:15'), findsOneWidget);
      expect(find.byKey(const Key('reminder_cycle_row')), findsOneWidget);
      expect(find.text('每天'), findsOneWidget);

      await tester.tap(find.byKey(const Key('save_reminder_button')));
      await settle(tester);
      expect(find.byKey(const Key('reminder_empty_state')), findsNothing);

      // 2. Create 08:00 with custom tip via card header `+ 新建提醒` button (using inline keyboard time input)
      await tester.tap(find.byKey(const Key('add_reminder_fab')));
      await settle(tester);
      await pickInlineTimeViaKeyboard(
        tester,
        triggerRowKey: const Key('reminder_time_row'),
        hour: 8,
        minute: 0,
      );
      await tester.enterText(
        find.byKey(const Key('reminder_tip_input')),
        '早安记一笔',
      );
      await tester.tap(find.byKey(const Key('save_reminder_button')));
      await settle(tester);

      // 3. Create 12:30 with blank tip
      await tester.tap(find.byKey(const Key('add_reminder_fab')));
      await settle(tester);
      await pickInlineTimeViaWheel(
        tester,
        triggerRowKey: const Key('reminder_time_row'),
        hour: 12,
        minute: 30,
      );
      await tester.tap(find.byKey(const Key('save_reminder_button')));
      await settle(tester);

      final y0800 = tester.getTopLeft(find.text('每天 08:00')).dy;
      final y1230 = tester.getTopLeft(find.text('每天 12:30')).dy;
      final y2215 = tester.getTopLeft(find.text('每天 22:15')).dy;
      expect(y0800, lessThan(y1230));
      expect(y1230, lessThan(y2215));

      expect(find.text('是时候来记账啦！'), findsNWidgets(2));
      expect(find.text('早安记一笔'), findsOneWidget);
      expect(find.textContaining('一羽记账'), findsNothing);

      // 4. Duplicate 12:30 is rejected with '不能重复创建提醒时间' (docs/modules/reminder.md R1)
      await tester.tap(find.byKey(const Key('add_reminder_fab')));
      await settle(tester);
      await pickInlineTimeViaWheel(
        tester,
        triggerRowKey: const Key('reminder_time_row'),
        hour: 12,
        minute: 30,
      );
      await tester.tap(find.byKey(const Key('save_reminder_button')));
      await settle(tester);
      expect(find.text('不能重复创建提醒时间'), findsOneWidget);

      await tester.tap(find.byKey(const Key('cancel_reminder_button')));
      await settle(tester);

      // 5. Edit 12:30 (blank tip): tip input must be empty, NOT prefilled with default copy (docs/modules/reminder.md R1..R3)
      await tester.tap(find.text('每天 12:30'));
      await settle(tester);
      final tipField = tester.widget<TextField>(
        find.byKey(const Key('reminder_tip_input')),
      );
      expect(tipField.controller!.text, isEmpty);

      await pickInlineTimeViaWheel(
        tester,
        triggerRowKey: const Key('reminder_time_row'),
        hour: 12,
        minute: 45,
      );
      await tester.tap(find.byKey(const Key('save_reminder_button')));
      await settle(tester);

      expect(find.text('每天 12:45'), findsOneWidget);
      expect(find.text('每天 12:30'), findsNothing);
      final rawRows = await tester.runAsync(
        () => db.select(db.reminderEvents).get(),
      );
      final row1245 = rawRows!.firstWhere(
        (r) => r.reminderTime == 12 * 60 + 45,
      );
      expect(row1245.reminderTip, '');

      // 6. Delete confirmation dialog '确认删除此提醒？' (R5)
      await tester.tap(find.byKey(Key('delete_reminder_${row1245.id}')));
      await settle(tester);
      expect(find.text('确认删除此提醒？'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await settle(tester);
      expect(find.text('每天 12:45'), findsOneWidget);
      expect(scheduler.scheduledById.containsKey(row1245.id), isTrue);

      await tester.tap(find.byKey(Key('delete_reminder_${row1245.id}')));
      await settle(tester);
      expect(find.text('确认删除此提醒？'), findsOneWidget);
      await tester.tap(find.text('删除'));
      await settle(tester);

      expect(find.text('每天 12:45'), findsNothing);
      expect(scheduler.scheduledById.containsKey(row1245.id), isFalse);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'Due reminder section: split switch & choice TallySettingsCards, dynamic counts, adaptive schedule sheet, and switch toggles',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final scheduler = InMemoryReminderScheduler();

      final dueMs = DateTime.now()
          .add(const Duration(days: 10))
          .millisecondsSinceEpoch;
      final deposit = FixedDepositItem(
        moneyMinor: BigInt.from(200000),
        annualRate: DecimalValue.parse('0.022'),
        depositDate: DateTime(2026, 1, 1).millisecondsSinceEpoch,
        dueDate: dueMs,
        expectedIncomeMinor: BigInt.from(4400),
      );
      await tester.runAsync(
        () => db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '招行定存户',
                balanceMinor: BigInt.from(200000),
                type: AssetType.normal,
                createDate: DateTime(2026, 1, 1).millisecondsSinceEpoch,
                initMoneyMinor: BigInt.from(200000),
                fixedDepositInfo: Value(encodeFixedDepositList([deposit])),
              ),
            ),
      );

      await tester.pumpWidget(buildApp(db: db, scheduler: scheduler));
      await settle(tester);

      final dueSection = find.byKey(const Key('due_reminder_card'));
      expect(dueSection, findsOneWidget);
      expect(
        find.descendant(
          of: dueSection,
          matching: find.byType(TallySettingsCard),
        ),
        findsNWidgets(2),
      );
      expect(
        find.descendant(of: dueSection, matching: find.byType(TallyFormTile)),
        findsNothing,
      );
      expect(find.text('提前 3 天 · 09:00'), findsOneWidget);
      expect(find.text('当前 1 笔定期存款进行中'), findsOneWidget);
      expect(find.textContaining('退回后台或关闭窗口后仍由系统准点提醒'), findsNothing);

      // Open due schedule adaptive sheet, verify cancel button closes without saving
      await tester.ensureVisible(
        find.byKey(const Key('due_reminder_schedule_tile')),
      );
      await tester.tap(find.byKey(const Key('due_reminder_schedule_tile')));
      await settle(tester);
      expect(find.byKey(const Key('due_schedule_sheet')), findsOneWidget);

      // Verify due_time_row fills the entire 16dp TallySettingsCard width with zero trailing void
      expect(find.byKey(const Key('due_hour_input')), findsNothing);
      expect(find.byKey(const Key('due_minute_input')), findsNothing);
      expect(find.byKey(const Key('due_clock_picker_button')), findsNothing);
      final dueTimeRow = find.byKey(const Key('due_time_row'));
      expect(dueTimeRow, findsOneWidget);
      final dueTimeCard = find.ancestor(
        of: dueTimeRow,
        matching: find.byType(TallySettingsCard),
      );
      final dueTimeCardRect = tester.getRect(dueTimeCard.first);
      final dueTimeRowRect = tester.getRect(dueTimeRow);
      expect(dueTimeRowRect.width, closeTo(dueTimeCardRect.width, 0.5));
      final dueChevronRect = tester.getRect(
        find.descendant(
          of: dueTimeRow,
          matching: find.byIcon(Icons.chevron_right_rounded),
        ),
      );
      expect(
        dueTimeCardRect.right - dueChevronRect.right,
        lessThanOrEqualTo(16.0),
      );

      await tester.tap(find.byKey(const Key('cancel_due_schedule_button')));
      await settle(tester);
      expect(find.byKey(const Key('due_schedule_sheet')), findsNothing);
      expect(find.byKey(const Key('reminder_page')), findsOneWidget);

      // Re-open due schedule adaptive sheet, switch to 提前 1 天与当天 and 08:30 via inline time picker, then save
      await tester.ensureVisible(
        find.byKey(const Key('due_reminder_schedule_tile')),
      );
      await tester.tap(find.byKey(const Key('due_reminder_schedule_tile')));
      await settle(tester);
      expect(find.byKey(const Key('due_schedule_sheet')), findsOneWidget);

      await tester.tap(find.text('提前 1 天与当天'));
      await tester.pump();
      await tester.ensureVisible(dueTimeRow);
      await pickInlineTimeViaWheel(
        tester,
        triggerRowKey: const Key('due_time_row'),
        hour: 8,
        minute: 30,
      );
      expect(find.text('08:30'), findsOneWidget);
      await tester.tap(find.byKey(const Key('save_due_schedule_button')));
      await settle(tester);

      expect(find.byKey(const Key('due_schedule_sheet')), findsNothing);
      expect(find.text('提前 1 天 · 08:30'), findsOneWidget);
      expect(scheduler.scheduledList.where((r) => r.isOnce), hasLength(2));

      // Toggle periodic reminder switch ON
      final periodicSwitch = find.byKey(const Key('due_periodic_switch'));
      await tester.ensureVisible(periodicSwitch);
      await tester.tap(periodicSwitch);
      await settle(tester);

      final savedPref = await tester.runAsync(
        () =>
            (db.select(db.preferences)
                  ..where((t) => t.key.equals(prefKeyDueReminderSettings)))
                .getSingleOrNull(),
      );
      final parsed = DueReminderSettings.parse(savedPref?.value);
      expect(parsed.periodicEnabled, isTrue);
      expect(parsed.advanceDaysMode, 1);
      expect(parsed.remindMinuteOfDay, 8 * 60 + 30);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'Android delivery protection card & honest desktop/sandboxed notices',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final scheduler = InMemoryReminderScheduler(
        exactAlarmGranted: false,
        ignoringBatteryOptimizations: false,
        canOpenOemAutostart: true,
      );

      await tester.pumpWidget(buildApp(db: db, scheduler: scheduler));
      await settle(tester);

      expect(
        find.byKey(const Key('reminder_android_protection_card')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('reminder_exact_alarm_action')));
      await settle(tester);
      expect(scheduler.openExactAlarmSettingsCount, 1);

      await tester.tap(find.byKey(const Key('reminder_battery_opt_action')));
      await settle(tester);
      expect(scheduler.openBatteryOptimizationSettingsCount, 1);

      await tester.tap(find.byKey(const Key('reminder_autostart_action')));
      await settle(tester);
      expect(scheduler.openAutostartSettingsCount, 1);

      // Healthy Android mobile with OEM autostart does NOT show redundant "已就绪" banner
      final healthyMobileScheduler = InMemoryReminderScheduler(
        exactAlarmGranted: true,
        ignoringBatteryOptimizations: true,
        canOpenOemAutostart: true,
      );
      await tester.pumpWidget(
        buildApp(
          db: db,
          scheduler: healthyMobileScheduler,
          isDesktopOverride: false,
        ),
      );
      await settle(tester);
      expect(
        find.byKey(const Key('reminder_android_protection_card')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('reminder_android_autostart_compact_tile')),
        findsNothing,
      );
      expect(find.text('后台送达保护已就绪'), findsNothing);

      // Healthy desktop environment shows no blanket disclaimer banner, and shows
      // limited-environment notice ONLY when sandboxed/agent-denied.
      final desktopScheduler = InMemoryReminderScheduler();
      await tester.pumpWidget(
        buildApp(db: db, scheduler: desktopScheduler, isDesktopOverride: true),
      );
      await settle(tester);
      expect(
        find.byKey(const Key('reminder_desktop_sync_banner')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('reminder_limited_env_banner')),
        findsNothing,
      );

      final sandboxScheduler = InMemoryReminderScheduler(
        isSandboxedLinux: true,
      );
      await tester.pumpWidget(
        buildApp(db: db, scheduler: sandboxScheduler, isDesktopOverride: true),
      );
      await settle(tester);
      expect(
        find.byKey(const Key('reminder_limited_env_banner')),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'ReminderPage ultra-narrow 320px + 1.8x textScaler renders empty & populated cards without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final scheduler = InMemoryReminderScheduler();

      Widget buildScaled() => MediaQuery(
        data: const MediaQueryData(
          size: Size(320, 640),
          textScaler: TextScaler.linear(1.8),
        ),
        child: buildApp(db: db, scheduler: scheduler),
      );

      await tester.pumpWidget(buildScaled());
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('daily_reminder_card')), findsOneWidget);
      expect(find.byKey(const Key('reminder_empty_state')), findsOneWidget);

      await tester.tap(find.byKey(const Key('add_reminder_fab')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      await pickInlineTimeViaWheel(
        tester,
        triggerRowKey: const Key('reminder_time_row'),
        hour: 21,
        minute: 30,
      );
      expect(tester.takeException(), isNull);
      await tester.enterText(
        find.byKey(const Key('reminder_tip_input')),
        '超长文案大字号窄屏不溢出验证测试提醒备注',
      );
      await tester.tap(find.byKey(const Key('save_reminder_button')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('每天 21:30'), findsOneWidget);

      // Scroll to due schedule row and open adaptive schedule sheet under 320px @ 1.8x
      await tester.scrollUntilVisible(
        find.byKey(const Key('due_reminder_schedule_tile')),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('due_reminder_schedule_tile')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('due_schedule_sheet')), findsOneWidget);

      await tester.tap(find.byKey(const Key('cancel_due_schedule_button')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('due_schedule_sheet')), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'Repeat cycle inline picker: workdays, disjoint weekend at same HH:mm, custom Mon/Wed/Fri, overlap rejection, and zero stacked dialogs',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final scheduler = InMemoryReminderScheduler();

      await tester.pumpWidget(buildApp(db: db, scheduler: scheduler));
      await settle(tester);

      // 1. Create 工作日 08:30 via inline preset (auto-pops back to root)
      await tester.tap(find.byKey(const Key('add_reminder_fab')));
      await settle(tester);
      await pickInlineTimeViaWheel(
        tester,
        triggerRowKey: const Key('reminder_time_row'),
        hour: 8,
        minute: 30,
      );
      await tester.tap(find.byKey(const Key('reminder_cycle_row')));
      await settle(tester);
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.byType(Dialog), findsNothing);
      expect(find.byKey(const Key('reminder_cycle_everyday')), findsOneWidget);
      expect(find.byKey(const Key('reminder_cycle_workdays')), findsOneWidget);
      expect(find.byKey(const Key('reminder_cycle_custom')), findsOneWidget);

      await tester.tap(find.byKey(const Key('reminder_cycle_workdays')));
      await settle(tester);
      // Auto-popped back to editor root showing '工作日'
      expect(find.byKey(const Key('save_reminder_button')), findsOneWidget);
      expect(find.text('工作日'), findsOneWidget);

      await tester.tap(find.byKey(const Key('save_reminder_button')));
      await settle(tester);
      expect(find.text('工作日 08:30'), findsOneWidget);
      expect(scheduler.scheduledList.single.weekdays, [1, 2, 3, 4, 5]);

      // 2. Create disjoint 周六、周日 08:30 at the SAME time via custom weekday picker
      await tester.tap(find.byKey(const Key('add_reminder_fab')));
      await settle(tester);
      await pickInlineTimeViaWheel(
        tester,
        triggerRowKey: const Key('reminder_time_row'),
        hour: 8,
        minute: 30,
      );
      await tester.tap(find.byKey(const Key('reminder_cycle_row')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('reminder_cycle_custom')));
      await settle(tester);
      // Uncheck Mon..Fri (days 1..5), keeping Sat(6) & Sun(7)
      for (var day = 1; day <= 5; day++) {
        await tester.ensureVisible(find.byKey(Key('reminder_weekday_$day')));
        await tester.tap(find.byKey(Key('reminder_weekday_$day')));
        await tester.pump();
      }
      await settle(tester);
      expect(find.byType(Dialog), findsNothing);

      // Pop back to editor root via inline back button
      await tester.tap(find.byKey(kTallyInlineBackButtonKey));
      await settle(tester);
      expect(find.text('周六、周日'), findsOneWidget);

      await tester.tap(find.byKey(const Key('save_reminder_button')));
      await settle(tester);
      expect(find.text('工作日 08:30'), findsOneWidget);
      expect(find.text('周六、周日 08:30'), findsOneWidget);

      // 3. Overlapping Monday 08:30 is rejected with overlap message
      await tester.tap(find.byKey(const Key('add_reminder_fab')));
      await settle(tester);
      await pickInlineTimeViaWheel(
        tester,
        triggerRowKey: const Key('reminder_time_row'),
        hour: 8,
        minute: 30,
      );
      await tester.tap(find.byKey(const Key('reminder_cycle_row')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('reminder_cycle_custom')));
      await settle(tester);
      // Uncheck Tue..Sun (days 2..7), leaving only Mon(1); then tapping Mon(1) again must NOT clear it
      for (var day = 2; day <= 7; day++) {
        await tester.ensureVisible(find.byKey(Key('reminder_weekday_$day')));
        await tester.tap(find.byKey(Key('reminder_weekday_$day')));
        await tester.pump();
      }
      await tester.ensureVisible(find.byKey(const Key('reminder_weekday_1')));
      await tester.tap(find.byKey(const Key('reminder_weekday_1')));
      await settle(tester);

      await tester.tap(find.byKey(kTallyInlineBackButtonKey));
      await settle(tester);
      expect(find.text('周一'), findsOneWidget);

      await tester.tap(find.byKey(const Key('save_reminder_button')));
      await settle(tester);
      expect(find.text('该时间在所选星期已存在提醒'), findsOneWidget);

      // Change time to 20:00 and select Mon/Wed/Fri -> '周一、三、五 20:00'
      await pickInlineTimeViaWheel(
        tester,
        triggerRowKey: const Key('reminder_time_row'),
        hour: 20,
        minute: 0,
      );
      await tester.tap(find.byKey(const Key('reminder_cycle_row')));
      await settle(tester);
      // Custom is already expanded because current mask is Monday-only
      await tester.ensureVisible(find.byKey(const Key('reminder_weekday_3')));
      await tester.tap(find.byKey(const Key('reminder_weekday_3')));
      await tester.ensureVisible(find.byKey(const Key('reminder_weekday_5')));
      await tester.tap(find.byKey(const Key('reminder_weekday_5')));
      await settle(tester);
      await tester.tap(find.byKey(kTallyInlineBackButtonKey));
      await settle(tester);
      expect(find.text('周一、三、五'), findsOneWidget);

      await tester.tap(find.byKey(const Key('save_reminder_button')));
      await settle(tester);
      expect(find.text('周一、三、五 20:00'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );
}
