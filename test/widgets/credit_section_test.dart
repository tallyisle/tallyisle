import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart'
    show AssetListDisplayPrefs, prefKeyAssetListDisplayPrefs;
import 'package:tallyisle/domain/rules/credit_cycle.dart';
import 'package:tallyisle/features/assets/asset_detail_page.dart';
import 'package:tallyisle/features/assets/asset_editor_page.dart';
import 'package:tallyisle/features/assets/credit_providers.dart';
import 'package:tallyisle/features/calendar/calendar_page.dart';
import 'package:tallyisle/features/common/catalog_icons.dart';
import 'package:tallyisle/features/common/tally_form_fields.dart';

void main() {
  testWidgets(
    'credit account annual accordion defaults to expanding active cycle only, toggles other cycles in-place, folds future empty periods, and preserves exact recon balances',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );

      final ledger = await container.read(ledgerServiceProvider.future);
      final now = DateTime.now();
      final info = CreditInfo()
        ..billDay = 10
        ..repaymentDay = 28
        ..billDayCounted = true;

      final cardId = await ledger.createAsset(
        commandId: 'cmd-create-card',
        name: '招行经典白',
        type: AssetType.credit,
        limit: Money.parse('20000.00'),
        initial: -Money.parse('1500.00'),
        creditInfo: info.encode(),
      );

      final activePeriod = currentCreditPeriodForToday(
        creditInfo: info,
        today: now,
      );
      final prevPeriod = adjacentCreditPeriod(
        current: activePeriod,
        creditInfo: info,
        delta: -1,
      );

      final recentTime = DateTime(
        activePeriod.start.year,
        activePeriod.start.month,
        activePeriod.start.day,
        12,
      ).millisecondsSinceEpoch;
      final olderTime = DateTime(
        prevPeriod.start.year,
        prevPeriod.start.month,
        prevPeriod.start.day,
        10,
      ).millisecondsSinceEpoch;

      // Save older record (-180.00) and active-period record (-400.00).
      // Final card balance = -1500 - 180 - 400 = -2080.00.
      // After older record = -1680.00; after recent record = -2080.00.
      await ledger.saveRecord(
        commandId: 'cmd-expense-older',
        draft: RecordDraft(
          bookId: 1,
          type: RecordType.expense,
          money: Money.parse('180.00'),
          assetId: cardId,
          recordTime: olderTime,
          categoryId: 1,
          remark: '上期聚餐',
        ),
      );
      await ledger.saveRecord(
        commandId: 'cmd-expense-recent',
        draft: RecordDraft(
          bookId: 1,
          type: RecordType.expense,
          money: Money.parse('400.00'),
          assetId: cardId,
          recordTime: recentTime,
          categoryId: 1,
          remark: '测试消费',
        ),
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const TallyIsleApp(),
        ),
      );

      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
      }

      await settle();

      // Navigate to Assets page and open credit card detail.
      await tester.tap(find.text('资产'));
      await settle();

      expect(find.text('招行经典白'), findsOneWidget);
      await tester.tap(find.text('招行经典白'));
      await settle();

      // 1. Unified dual-metric header + permanent sticky year switcher + recon switch (no dual tabs, zero expand arrows!)
      expect(find.text('信用账户'), findsOneWidget);
      expect(find.byKey(const Key('credit-current-debt')), findsOneWidget);
      expect(find.byKey(const Key('credit-usable-limit')), findsOneWidget);
      expect(find.byKey(const Key('asset-sticky-control-bar')), findsOneWidget);
      expect(find.byKey(const Key('statement-year-label')), findsOneWidget);
      expect(find.byKey(const Key('reconciliation-switch')), findsOneWidget);
      expect(find.byKey(const Key('credit-tab-flows')), findsNothing);
      expect(find.byKey(const Key('credit-tab-statements')), findsNothing);
      expect(find.byIcon(Icons.expand_less_rounded), findsNothing);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);

      // If activePeriod belongs to next calendar year (e.g. late Dec), step year if needed
      if (activePeriod.year != now.year) {
        await tester.tap(find.byKey(const Key('statement-year-next')));
        await settle();
      } else {
        expect(find.text('${now.year}年'), findsOneWidget);
        final activeCardKey = Key(
          'credit-statement-card-${activePeriod.year}-${activePeriod.periodIndex}',
        );
        // Active period is expanded by default (metrics & '测试消费' visible), while older period is collapsed (metrics & '上期聚餐' hidden)!
        expect(
          find.descendant(
            of: find.byKey(activeCardKey),
            matching: find.text('账单金额'),
          ),
          findsOneWidget,
        );
        expect(find.textContaining('测试消费'), findsOneWidget);
        expect(find.byType(RecordTypeIconAvatar), findsWidgets);
        expect(find.textContaining('招行经典白 · 测试消费'), findsNothing);
        expect(find.textContaining('上期聚餐'), findsNothing);
        if (prevPeriod.year == now.year) {
          final prevCardKey = Key(
            'credit-statement-card-${prevPeriod.year}-${prevPeriod.periodIndex}',
          );
          expect(
            find.descendant(
              of: find.byKey(prevCardKey),
              matching: find.text('账单金额'),
            ),
            findsNothing,
          );
        }
      }

      // 2. Enable reconciliation mode -> active period record shows '欠款 2080.00'
      await tester.tap(find.byKey(const Key('reconciliation-switch')));
      await settle();
      if (activePeriod.year == now.year) {
        expect(find.text('欠款 2080.00'), findsWidgets);
      }

      // 3. Expand previous period header in-place -> reveals metrics, '上期聚餐' and exact '欠款 1680.00'!
      if (prevPeriod.year != container.read(creditSelectedYearProvider)) {
        await tester.tap(find.byKey(const Key('statement-year-prev')));
        await settle();
      }
      final prevCardKey = Key(
        'credit-statement-card-${prevPeriod.year}-${prevPeriod.periodIndex}',
      );
      final prevToggle = find.byKey(
        Key(
          'credit-period-toggle-${prevPeriod.year}-${prevPeriod.periodIndex}',
        ),
      );
      await tester.ensureVisible(prevToggle);
      await settle();
      await tester.tap(prevToggle);
      await settle();
      expect(
        find.descendant(
          of: find.byKey(prevCardKey),
          matching: find.text('账单金额'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('上期聚餐'), findsOneWidget);
      expect(find.text('欠款 1680.00'), findsOneWidget);

      // Issued unpaid period capsule shows soft dot when showBadgeDots == true, hides when false!
      final dotKey = Key(
        'credit-period-pending-dot-${prevPeriod.year}-${prevPeriod.periodIndex}',
      );
      expect(find.byKey(dotKey), findsOneWidget);
      await AppSettingsService(db).saveSettings(
        commandId: 'hide-crd-dots',
        settings: AppSettings.defaults.copyWith(showBadgeDots: false),
      );
      await settle();
      expect(find.byKey(dotKey), findsNothing);

      // Tap prevToggle again -> collapses previous period in-place (hiding metrics & records)!
      await tester.tap(prevToggle);
      await settle();
      expect(find.textContaining('上期聚餐'), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(prevCardKey),
          matching: find.text('账单金额'),
        ),
        findsNothing,
      );

      // 4. Future unstarted empty periods are folded behind '查看全年 12 期' button (with zero expand arrows)
      if (container.read(creditSelectedYearProvider) != now.year) {
        await tester.tap(find.byKey(const Key('statement-year-reset')));
        await settle();
      }
      final futureToggle = find.byKey(
        const Key('credit-toggle-future-periods'),
      );
      if (futureToggle.evaluate().isNotEmpty) {
        expect(find.textContaining('查看全年 12 期'), findsOneWidget);
        expect(find.byIcon(Icons.expand_less_rounded), findsNothing);
        expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
        final foldedCount = find.textContaining('期账单').evaluate().length;
        expect(foldedCount, lessThan(12));
        await tester.ensureVisible(futureToggle);
        await settle();
        await tester.tap(futureToggle);
        await settle();
        expect(find.byIcon(Icons.expand_less_rounded), findsNothing);
        expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
        expect(
          find.textContaining('期账单').evaluate().length,
          greaterThan(foldedCount),
        );
      }

      // 5. Switch to previous year -> all periods collapsed by default + reset pill appears
      await tester.tap(find.byKey(const Key('statement-year-prev')));
      await settle();
      expect(find.text('${now.year - 1}年'), findsOneWidget);
      expect(find.byKey(const Key('statement-year-reset')), findsOneWidget);
      await tester.tap(find.byKey(const Key('statement-year-reset')));
      await settle();
      expect(find.text('${now.year}年'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    '360x640 @ 1.2x text scale: zero overflow on Fund & Credit annual accordions, sticky year switcher (with reset pill), and reconciliation mode',
    (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );
      final ledger = await container.read(ledgerServiceProvider.future);
      final now = DateTime.now();

      final fundId = await ledger.createAsset(
        commandId: 'stress-fund',
        name: '招商储蓄卡',
        initial: Money.parse('8800.00'),
      );
      final creditInfo = CreditInfo()
        ..billDay = 10
        ..repaymentDay = 28
        ..billDayCounted = true;
      final creditId = await ledger.createAsset(
        commandId: 'stress-credit',
        name: '招商经典白',
        type: AssetType.credit,
        limit: Money.parse('20000.00'),
        initial: -Money.parse('680.00'),
        creditInfo: creditInfo.encode(),
      );

      await ledger.saveRecord(
        commandId: 'stress-fund-rec',
        draft: RecordDraft(
          bookId: 1,
          type: RecordType.expense,
          money: Money.parse('66.00'),
          assetId: fundId,
          recordTime: DateTime(
            now.year,
            now.month,
            5,
            12,
          ).millisecondsSinceEpoch,
          categoryId: 1,
        ),
      );
      await ledger.saveRecord(
        commandId: 'stress-credit-rec',
        draft: RecordDraft(
          bookId: 1,
          type: RecordType.expense,
          money: Money.parse('128.00'),
          assetId: creditId,
          recordTime: DateTime(
            now.year,
            now.month,
            now.day,
            12,
          ).millisecondsSinceEpoch,
          categoryId: 1,
        ),
      );

      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
      }

      Widget wrap(Widget home) => UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: ThemeData(
            colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
            useMaterial3: true,
          ),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(1.2)),
            child: child ?? const SizedBox.shrink(),
          ),
          home: home,
        ),
      );

      // 1. Fund account @ 360x640 1.2x (sticky year + reset pill + recon switch!)
      await tester.pumpWidget(wrap(AssetDetailPage(assetId: fundId)));
      await settle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('reconciliation-switch')));
      await settle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('statement-year-prev')));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('statement-year-reset')), findsOneWidget);
      expect(find.text('今年'), findsOneWidget);

      await tester.tap(find.byKey(const Key('statement-year-reset')));
      await settle();
      expect(tester.takeException(), isNull);

      // 2. Credit account @ 360x640 1.2x (sticky year + reset pill + recon switch!)
      await tester.pumpWidget(wrap(AssetDetailPage(assetId: creditId)));
      await settle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('reconciliation-switch')));
      await settle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('statement-year-prev')));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('statement-year-reset')), findsOneWidget);

      await tester.tap(find.byKey(const Key('statement-year-label')));
      await settle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(Key('y-picker-year-${now.year}')));
      await settle();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'AssetEditorPage supports 1..30 day picker and all 5 repayment modes, and AssetDetailPage / CreditSection render range & unset modes accurately',
    (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );

      Future<void> settle() async {
        for (var i = 0; i < 8; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
      }

      Widget wrap(Widget home) => UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: ThemeData(
            colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
            useMaterial3: true,
          ),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(1.2)),
            child: child ?? const SizedBox.shrink(),
          ),
          home: home,
        ),
      );

      // 1. Create a credit account in AssetEditorPage with billDay=30 & fixedRange 20..23
      await tester.pumpWidget(
        wrap(const AssetEditorPage(initialType: AssetType.credit)),
      );
      await settle();
      expect(tester.takeException(), isNull);

      await tester.enterText(find.byKey(const Key('asset-name')), '测试范围卡');
      await settle();

      await tester.drag(find.byType(ListView), const Offset(0, -320));
      await settle();
      final billDayField = find.byKey(const Key('bill-day'));
      await tester.ensureVisible(billDayField);
      await settle();
      await tester.tap(billDayField);
      await settle();
      expect(find.byKey(const Key('credit-day-option-29')), findsOneWidget);
      expect(find.byKey(const Key('credit-day-option-30')), findsOneWidget);
      expect(find.byKey(const Key('credit-day-option-end')), findsOneWidget);
      await tester.tap(find.byKey(const Key('credit-day-option-30')));
      await settle();
      expect(
        tester.widget<TallySelectField<int>>(billDayField).displayText,
        '每月 30 日',
      );

      final modeField = find.byKey(const Key('repay-mode'));
      await tester.ensureVisible(modeField);
      await settle();
      await tester.tap(modeField);
      await settle();
      await tester.tap(find.byKey(const Key('repay-mode-fixedRange')));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('repay-day')), findsOneWidget);
      expect(find.byKey(const Key('repay-day-end')), findsOneWidget);
      expect(find.textContaining('每月 20～23 日'), findsOneWidget);

      await tester.tap(modeField);
      await settle();
      await tester.tap(find.byKey(const Key('repay-mode-afterBillRange')));
      await settle();
      expect(tester.takeException(), isNull);
      final afterStartField = find.byKey(const Key('repay-after-days'));
      final afterEndField = find.byKey(const Key('repay-after-days-end'));
      await tester.ensureVisible(afterStartField);
      await settle();
      await tester.enterText(afterStartField, '25');
      await tester.enterText(afterEndField, '18');
      await tester.tap(find.byKey(const Key('asset-save')));
      await settle();
      await tester.drag(find.byType(ListView), const Offset(0, -450));
      await settle();
      expect(find.byKey(const Key('asset-error')), findsOneWidget);
      expect(find.textContaining('结束天数不能小于起始天数'), findsOneWidget);

      await tester.drag(find.byType(ListView), const Offset(0, 350));
      await settle();
      await tester.ensureVisible(modeField);
      await settle();
      await tester.tap(modeField);
      await settle();
      await tester.tap(find.byKey(const Key('repay-mode-fixedRange')));
      await settle();
      await tester.tap(find.byKey(const Key('asset-save')));
      await settle();

      final savedAssets = await tester.runAsync(
        () => db.select(db.assets).get(),
      );
      final rangeCard = savedAssets!.firstWhere((a) => a.name == '测试范围卡');
      final savedInfo = CreditInfo.parse(rangeCard.creditInfo);
      expect(savedInfo.billDay, 30);
      expect(savedInfo.repaymentDay, 20);
      expect(savedInfo.repaymentDayEnd, 23);
      expect(savedInfo.repaymentMode, CreditRepaymentMode.fixedRange);

      // 2. Render AssetDetailPage & CreditSection accordion directly on first screen!
      await tester.pumpWidget(wrap(AssetDetailPage(assetId: rangeCard.id)));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('每月 30 日'), findsOneWidget);
      expect(find.textContaining('每月 20～23 日'), findsOneWidget);
      expect(find.textContaining('天免息期'), findsOneWidget);
      expect(find.textContaining('还款 '), findsWidgets);
      expect(find.textContaining('~'), findsWidgets);

      // 3. Create an unset-repayment credit card and verify overview + statement card + no interest-free pill
      final unsetCardId = await tester.runAsync(
        () => LedgerService(db).createAsset(
          commandId: 'cmd-unset-card',
          name: '无固定还款日卡',
          type: AssetType.credit,
          limit: Money.parse('10000.00'),
          initial: -Money.parse('300.00'),
          creditInfo:
              (CreditInfo()
                    ..billDay = 10
                    ..repaymentDay = unsetDay
                    ..billDayCounted = true)
                  .encode(),
        ),
      );
      await tester.pumpWidget(wrap(AssetDetailPage(assetId: unsetCardId!)));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('还款日 未设置'), findsOneWidget);
      expect(find.textContaining('天免息期'), findsNothing);
      expect(find.textContaining('· 还款 '), findsNothing);

      // 4. Reload fixedRange card in AssetEditorPage -> restores fixedRange mode & fields
      await tester.pumpWidget(wrap(AssetEditorPage(assetId: rangeCard.id)));
      await settle();
      expect(tester.takeException(), isNull);
      await tester.drag(find.byType(ListView), const Offset(0, -450));
      await settle();
      expect(
        tester
            .widget<TallySelectField<CreditRepaymentMode>>(
              find.byKey(const Key('repay-mode')),
            )
            .value,
        CreditRepaymentMode.fixedRange,
      );
      expect(find.byKey(const Key('repay-day-end')), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'credit accordion auto-expands latest non-empty earlier cycle when active cycle is empty, keeps collapsed cards compact, and renders zero expand arrows',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );

      final ledger = await container.read(ledgerServiceProvider.future);
      final now = DateTime.now();
      final info = CreditInfo()
        ..billDay = 10
        ..repaymentDay = 28
        ..billDayCounted = true;

      final cardId = await ledger.createAsset(
        commandId: 'cmd-smart-credit-card',
        name: '交行优逸白',
        type: AssetType.credit,
        limit: Money.parse('15000.00'),
        initial: Money.zero(),
        creditInfo: info.encode(),
      );

      final activePeriod = currentCreditPeriodForToday(
        creditInfo: info,
        today: now,
      );
      final prevPeriod = adjacentCreditPeriod(
        current: activePeriod,
        creditInfo: info,
        delta: -1,
      );

      final canTestSameYearAutoExpand =
          activePeriod.year == now.year && prevPeriod.year == now.year;
      if (canTestSameYearAutoExpand) {
        await ledger.saveRecord(
          commandId: 'cmd-smart-credit-prev',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('260.00'),
            assetId: cardId,
            recordTime: DateTime(
              prevPeriod.start.year,
              prevPeriod.start.month,
              prevPeriod.start.day,
              11,
            ).millisecondsSinceEpoch,
            categoryId: 1,
            remark: '上期航空里程',
          ),
        );
      }

      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
      }

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: ThemeData(
              colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
              useMaterial3: true,
            ),
            home: AssetDetailPage(assetId: cardId),
          ),
        ),
      );
      await settle();

      expect(tester.takeException(), isNull);
      expect(find.byIcon(Icons.expand_less_rounded), findsNothing);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);

      if (canTestSameYearAutoExpand) {
        final activeCardKey = Key(
          'credit-statement-card-${activePeriod.year}-${activePeriod.periodIndex}',
        );
        final activeToggleKey = Key(
          'credit-period-toggle-${activePeriod.year}-${activePeriod.periodIndex}',
        );
        final prevCardKey = Key(
          'credit-statement-card-${prevPeriod.year}-${prevPeriod.periodIndex}',
        );
        final prevToggleKey = Key(
          'credit-period-toggle-${prevPeriod.year}-${prevPeriod.periodIndex}',
        );

        // Active empty cycle stays collapsed with compact amount summary on the right
        expect(find.byKey(activeCardKey), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(activeCardKey),
            matching: find.text('账单金额'),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byKey(activeCardKey),
            matching: find.text('0.00'),
          ),
          findsOneWidget,
        );
        expect(find.text('本期暂无账单明细'), findsNothing);

        // Earlier non-empty cycle auto-expands immediately with metrics and record
        expect(find.byKey(prevCardKey), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(prevCardKey),
            matching: find.text('账单金额'),
          ),
          findsOneWidget,
        );
        expect(find.textContaining('上期航空里程'), findsOneWidget);

        // Tapping active cycle expands it in-place while keeping earlier cycle open
        await tester.tap(find.byKey(activeToggleKey));
        await settle();
        expect(
          find.descendant(
            of: find.byKey(activeCardKey),
            matching: find.text('账单金额'),
          ),
          findsOneWidget,
        );
        expect(find.text('本期暂无账单明细'), findsOneWidget);
        expect(find.textContaining('上期航空里程'), findsOneWidget);

        // Tapping earlier cycle collapses it
        await tester.ensureVisible(find.byKey(prevToggleKey));
        await settle();
        await tester.tap(find.byKey(prevToggleKey));
        await settle();
        expect(find.textContaining('上期航空里程'), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(prevCardKey),
            matching: find.text('账单金额'),
          ),
          findsNothing,
        );
      }

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'credit statement accordion folds contiguous >= 2 reimburse receipts at 360x640 @ 1.2x with exact recon debt label, privacy masking, and flat expand/collapse without arrows or dividers',
    (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );

      final ledger = await container.read(ledgerServiceProvider.future);
      final now = DateTime.now();
      final info = CreditInfo()
        ..billDay = 10
        ..repaymentDay = 28
        ..billDayCounted = true;

      final cardId = await ledger.createAsset(
        commandId: 'cmd-crd-reimb-fold',
        name: '招行差旅白',
        type: AssetType.credit,
        limit: Money.parse('20000.00'),
        initial: -Money.parse('500.00'),
        creditInfo: info.encode(),
      );
      final payerId = await ledger.createAsset(
        commandId: 'cmd-crd-reimb-payer',
        name: '垫付储蓄卡',
        initial: Money.parse('5000.00'),
      );

      final activePeriod = currentCreditPeriodForToday(
        creditInfo: info,
        today: now,
      );
      final tExp = DateTime(
        activePeriod.start.year,
        activePeriod.start.month,
        activePeriod.start.day,
        10,
        0,
      ).millisecondsSinceEpoch;
      final tBatch = DateTime(
        activePeriod.start.year,
        activePeriod.start.month,
        activePeriod.start.day,
        14,
        30,
      ).millisecondsSinceEpoch;

      final orig1 = await ledger.saveRecord(
        commandId: 'crd-reimb-orig-1',
        draft: RecordDraft(
          bookId: 1,
          type: RecordType.reimbursable,
          money: Money.parse('120.00'),
          fromAssetId: payerId,
          recordTime: tExp - 2000,
          categoryId: 1,
          remark: '差旅机票',
        ),
      );
      final orig2 = await ledger.saveRecord(
        commandId: 'crd-reimb-orig-2',
        draft: RecordDraft(
          bookId: 1,
          type: RecordType.reimbursable,
          money: Money.parse('80.00'),
          fromAssetId: payerId,
          recordTime: tExp - 1000,
          categoryId: 1,
          remark: '差旅打车',
        ),
      );

      // Active credit cycle: -200.00 expense (balance -700.00), then +120.00 & +80.00 reimburse receipts (balance -500.00)
      await ledger.saveRecord(
        commandId: 'crd-fold-exp',
        draft: RecordDraft(
          bookId: 1,
          type: RecordType.expense,
          money: Money.parse('200.00'),
          assetId: cardId,
          recordTime: tExp,
          categoryId: 1,
          remark: '本期日常消费',
        ),
      );
      final batchReceiptIds = await ledger.addReimbursementsBatch(
        commandId: 'crd-fold-reimb-batch',
        items: [
          (originId: orig1, amount: Money.parse('120.00')),
          (originId: orig2, amount: Money.parse('80.00')),
        ],
        assetId: cardId,
        recordTime: tBatch,
        remark: '出差报销',
      );
      final sortedBatchIds = List<String>.from(batchReceiptIds)
        ..sort((a, b) => b.compareTo(a));
      final newestBatchId = sortedBatchIds.first;

      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
      }

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: ThemeData(
              colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
              useMaterial3: true,
            ),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(1.2)),
              child: child ?? const SizedBox.shrink(),
            ),
            home: AssetDetailPage(assetId: cardId),
          ),
        ),
      );
      await settle();

      if (activePeriod.year != now.year) {
        await tester.tap(find.byKey(const Key('statement-year-next')));
        await settle();
      }

      expect(tester.takeException(), isNull);
      expect(find.byType(Divider), findsNothing);
      expect(find.byIcon(Icons.expand_less), findsNothing);
      expect(find.byIcon(Icons.expand_less_rounded), findsNothing);
      expect(find.byIcon(Icons.expand_more), findsNothing);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);

      final collapsedKey = Key('reimb-fold-collapsed-$newestBatchId');
      final expandedKey = Key('reimb-fold-expanded-$newestBatchId');
      await tester.ensureVisible(find.byKey(collapsedKey));
      await settle();
      expect(find.byKey(collapsedKey), findsOneWidget);
      expect(find.byKey(expandedKey), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(collapsedKey),
          matching: find.text('2 笔'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(collapsedKey),
          matching: find.text('+200.00'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(collapsedKey),
          matching: find.textContaining('出差报销'),
        ),
        findsOneWidget,
      );

      // Enable reconciliation mode -> collapsed tile shows credit debt '欠款 500.00'
      await tester.tap(find.byKey(const Key('reconciliation-switch')));
      await settle();
      expect(tester.takeException(), isNull);
      expect(
        find.descendant(
          of: find.byKey(collapsedKey),
          matching: find.text('欠款 500.00'),
        ),
        findsOneWidget,
      );

      // Privacy hiding masks collapsed credit running balance to '***'
      await AppSettingsService(db).saveSettings(
        commandId: 'crd-fold-hide-money',
        settings: AppSettings.defaults.copyWith(hideAssetMoney: true),
      );
      await settle();
      expect(
        find.descendant(
          of: find.byKey(collapsedKey),
          matching: find.text('***'),
        ),
        findsOneWidget,
      );
      await AppSettingsService(db).saveSettings(
        commandId: 'crd-fold-show-money',
        settings: AppSettings.defaults.copyWith(hideAssetMoney: false),
      );
      await settle();
      expect(
        find.descendant(
          of: find.byKey(collapsedKey),
          matching: find.text('欠款 500.00'),
        ),
        findsOneWidget,
      );

      // Tap collapsed row -> expands flat in-place without arrows or dividers
      await tester.ensureVisible(find.byKey(collapsedKey));
      await settle();
      await tester.tap(find.byKey(collapsedKey));
      await settle();

      expect(tester.takeException(), isNull);
      expect(find.byType(Divider), findsNothing);
      expect(find.byIcon(Icons.expand_less), findsNothing);
      expect(find.byIcon(Icons.expand_less_rounded), findsNothing);
      expect(find.byIcon(Icons.expand_more), findsNothing);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
      expect(find.byKey(collapsedKey), findsNothing);
      expect(find.byKey(expandedKey), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(expandedKey),
          matching: find.text('收起 2 笔'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(expandedKey),
          matching: find.text('合计 +200.00'),
        ),
        findsOneWidget,
      );
      for (final id in sortedBatchIds) {
        expect(find.byKey(Key('flow-record-$id')), findsOneWidget);
      }

      // Tap expanded header -> collapses back
      await tester.ensureVisible(find.byKey(expandedKey));
      await settle();
      await tester.tap(find.byKey(expandedKey));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(collapsedKey), findsOneWidget);
      expect(find.byKey(expandedKey), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'shared limit setup, FX member sheet, pool *** transitive masking, FIFO mode, and annual fee card zero-render & 0.0 hidden progress bar pass at 360x640@1.35x and 1280x800',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      var closed = false;
      Future<void> closeDb() async {
        if (closed) return;
        closed = true;
        await tester.runAsync(db.close);
      }

      addTearDown(closeDb);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );
      addTearDown(container.dispose);

      Future<void> settle() async {
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
      }

      Widget wrap(Widget child, {double textScale = 1.0}) =>
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: ThemeData(
                colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
                useMaterial3: true,
              ),
              builder: (context, inner) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: TextScaler.linear(textScale)),
                child: inner!,
              ),
              home: child,
            ),
          );

      final ledger = LedgerService(db);
      final currencySvc = CurrencyService(db);
      final settingsSvc = AppSettingsService(db);

      await tester.runAsync(
        () => currencySvc.saveCurrency(
          commandId: 'cmd-save-usd-8',
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '8.00',
        ),
      );

      // 1. Create CNY primary card (50,000 limit, unconfigured annual fee)
      final primaryInfo = CreditInfo()
        ..billDay = 10
        ..repaymentDay = 25
        ..billDayCounted = true;
      final primaryId = (await tester.runAsync(
        () => ledger.createAsset(
          commandId: 'cmd-primary-cny',
          name: '招行经典白主卡',
          type: AssetType.credit,
          limit: Money.parse('50000.00'),
          initial: Money.zero(),
          creditInfo: primaryInfo.encode(),
        ),
      ))!;

      // Unconfigured annual fee & single unshared card -> zero annual fee card, zero shared pool trigger
      await tester.pumpWidget(wrap(AssetDetailPage(assetId: primaryId)));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('credit-annual-fee-card')), findsNothing);
      expect(find.byKey(const Key('credit-shared-pool-trigger')), findsNothing);

      // 2. Create USD supplementary card in AssetEditorPage with shared limit + FIFO + custom Feb-29 either annual fee
      await tester.pumpWidget(
        wrap(const AssetEditorPage(initialType: AssetType.credit)),
      );
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.byType(DropdownButton), findsNothing);
      expect(find.byType(CalendarDatePicker), findsNothing);

      await tester.enterText(find.byKey(const Key('asset-name')), '招行全币种附属卡');
      await settle();

      // Switch currency to USD
      final currField = find.byKey(const Key('asset-currency'));
      await tester.ensureVisible(currField);
      await settle();
      await tester.tap(currField);
      await settle();
      await tester.tap(find.text('美元（USD）'));
      await settle();

      // Independent mode shows credit-limit; switching to shared primary hides credit-limit immediately!
      await tester.drag(find.byType(ListView), const Offset(0, -320));
      await settle();
      expect(find.byKey(const Key('credit-limit')), findsOneWidget);
      final limitModeField = find.byKey(const Key('credit-limit-mode'));
      await tester.ensureVisible(limitModeField);
      await settle();
      await tester.tap(limitModeField);
      await settle();
      await tester.tap(find.byKey(Key('credit-limit-mode-primary-$primaryId')));
      await settle();
      expect(find.byKey(const Key('credit-limit')), findsNothing);

      // Switch allocation mode to FIFO
      final allocField = find.byKey(const Key('credit-alloc-mode'));
      await tester.ensureVisible(allocField);
      await settle();
      await tester.tap(allocField);
      await settle();
      await tester.tap(find.byKey(const Key('credit-alloc-mode-fifo')));
      await settle();

      // Configure 5-state annual fee policy: either (6 swipes or 5000.00, fee 300.00, custom 02-29)
      await tester.drag(find.byType(ListView), const Offset(0, -450));
      await settle();
      final feeModeField = find.byKey(const Key('credit-annual-fee-mode'));
      await tester.ensureVisible(feeModeField);
      await settle();
      await tester.tap(feeModeField);
      await settle();
      await tester.tap(find.byKey(const Key('credit-annual-fee-mode-either')));
      await settle();

      expect(find.byKey(const Key('credit-annual-fee-count')), findsOneWidget);
      expect(
        find.byKey(const Key('credit-annual-fee-target-amount')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('credit-annual-fee-amount')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('credit-annual-fee-count')),
        '6',
      );
      await tester.enterText(
        find.byKey(const Key('credit-annual-fee-target-amount')),
        '5000.00',
      );
      await tester.enterText(
        find.byKey(const Key('credit-annual-fee-amount')),
        '300.00',
      );
      await settle();

      final feeCycleField = find.byKey(
        const Key('credit-annual-fee-cycle-mode'),
      );
      await tester.ensureVisible(feeCycleField);
      await settle();
      await tester.tap(feeCycleField);
      await settle();
      await tester.tap(find.byKey(const Key('credit-annual-fee-cycle-custom')));
      await settle();

      final feeDayField = find.byKey(const Key('credit-annual-fee-cycle-day'));
      await tester.ensureVisible(feeDayField);
      await settle();
      await tester.tap(feeDayField);
      await settle();
      expect(find.byType(CalendarDatePicker), findsNothing);
      await tester.tap(find.byKey(const Key('annual-fee-month-2')));
      await settle();
      await tester.tap(find.byKey(const Key('annual-fee-day-29')));
      await settle();
      await tester.tap(find.byKey(const Key('annual-fee-cycle-day-confirm')));
      await settle();
      expect(find.text('每年 02-29 起'), findsOneWidget);

      await tester.tap(find.byKey(const Key('asset-save')));
      await settle();
      expect(tester.takeException(), isNull);

      final allAssets = (await tester.runAsync(
        () => db.select(db.assets).get(),
      ))!;
      final subCard = allAssets.firstWhere((a) => a.name == '招行全币种附属卡');
      final savedSubCi = CreditInfo.parse(subCard.creditInfo);
      final savedSubEx = AssetExtra.parse(subCard.extraInfo);
      expect(savedSubCi.sharedLimitAssetId, primaryId);
      expect(savedSubCi.allocationMode, CreditDebtAllocationMode.fifo);
      expect(savedSubEx.annualFee, isNotNull);
      expect(savedSubEx.annualFee!.rule, AnnualFeeWaiverRule.either);
      expect(savedSubEx.annualFee!.cycleMonth, 2);
      expect(savedSubEx.annualFee!.cycleDay, 29);

      // 3. Re-opening primary card in AssetEditorPage locks credit-limit-mode while supplementary card exists
      await tester.pumpWidget(wrap(AssetEditorPage(assetId: primaryId)));
      await settle();
      await tester.drag(find.byType(ListView), const Offset(0, -320));
      await settle();
      final primaryLimitMode = tester.widget<TallySelectField<int>>(
        find.byKey(const Key('credit-limit-mode')),
      );
      expect(primaryLimitMode.enabled, isFalse);
      expect(primaryLimitMode.displayText, contains('含 1 张附属卡'));

      // 4. Record USD 500.00 swipe (= 4,000.00 CNY) on USD supplementary card
      await tester.runAsync(
        () => ledger.saveRecord(
          commandId: 'cmd-usd-swipe-500',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('500.00'),
            assetId: subCard.id,
            recordTime: DateTime.now().millisecondsSinceEpoch,
            categoryId: 1,
            remark: '海外酒店',
          ),
        ),
      );

      // Verify narrow 360x640 @ 1.35x and desktop 1280x800 zero overflow + converted USD limit + member sheet
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        wrap(AssetDetailPage(assetId: subCard.id), textScale: 1.35),
      );
      await settle();
      expect(tester.takeException(), isNull);
      // 50,000 CNY / 8 = 6,250.00 USD total; (50,000 - 4,000) / 8 = 5,750.00 USD usable!
      expect(find.textContaining('5750.00'), findsOneWidget);
      expect(find.textContaining('6250.00'), findsOneWidget);
      expect(find.byKey(const Key('credit-annual-fee-card')), findsOneWidget);
      final barBeforeHide = tester.widget<LinearProgressIndicator>(
        find.byKey(const Key('credit-annual-fee-progress-bar')),
      );
      expect(barBeforeHide.value, greaterThan(0.0));

      // Open shared pool member sheet
      final poolTrigger = find.byKey(const Key('credit-shared-pool-trigger'));
      await tester.ensureVisible(poolTrigger);
      await settle();
      await tester.tap(poolTrigger);
      await settle();
      expect(tester.takeException(), isNull);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('shared-pool-total-limit')))
            .data,
        '50000.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('shared-pool-usable-limit')))
            .data,
        '46000.00',
      );
      expect(find.text('折合 CNY 4000.00'), findsOneWidget);

      // 5. While shared pool sheet is STILL MOUNTED, hide ONLY primary card amount ->
      // sheet header totals & FX subtitle immediately mask to *** without needing reopen!
      await tester.runAsync(
        () => db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs(
                  hiddenAmountAssetIds: [primaryId],
                ).encode(),
              ),
            ),
      );
      await settle();
      expect(tester.takeException(), isNull);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('shared-pool-total-limit')))
            .data,
        '***',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('shared-pool-usable-limit')))
            .data,
        '***',
      );
      expect(find.text('折合 CNY 4000.00'), findsNothing);

      // Dismiss sheet and verify underlying AssetDetailPage also masked
      Navigator.of(
        tester.element(find.byKey(const Key('shared-pool-total-limit'))),
      ).pop();
      await settle();
      expect(find.textContaining('5750.00'), findsNothing);
      expect(find.textContaining('6250.00'), findsNothing);

      // Reopen sheet to verify opened-already-masked path also renders ***
      await tester.tap(poolTrigger);
      await settle();
      expect(
        tester
            .widget<Text>(find.byKey(const Key('shared-pool-total-limit')))
            .data,
        '***',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('shared-pool-usable-limit')))
            .data,
        '***',
      );
      expect(find.text('折合 CNY 4000.00'), findsNothing);
      Navigator.of(
        tester.element(find.byKey(const Key('shared-pool-total-limit'))),
      ).pop();
      await settle();

      // 6. Enable global hideAssetAmounts at 1280x800 desktop -> annual fee amounts all *** AND progress bar forced to 0.0!
      tester.view.physicalSize = const Size(1280, 800);
      await tester.runAsync(
        () => settingsSvc.saveSettings(
          commandId: 'cmd-global-hide-on',
          settings: AppSettings.defaults.copyWith(hideAssetMoney: true),
        ),
      );
      await tester.pumpWidget(wrap(AssetDetailPage(assetId: subCard.id)));
      await settle();
      expect(tester.takeException(), isNull);
      final feeCardFinder = find.byKey(const Key('credit-annual-fee-card'));
      expect(feeCardFinder, findsOneWidget);
      expect(
        find.descendant(
          of: feeCardFinder,
          matching: find.textContaining('5000.00'),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: feeCardFinder,
          matching: find.textContaining('300.00'),
        ),
        findsNothing,
      );
      expect(
        find.descendant(of: feeCardFinder, matching: find.text('年费 ***')),
        findsOneWidget,
      );
      final barAfterHide = tester.widget<LinearProgressIndicator>(
        find.byKey(const Key('credit-annual-fee-progress-bar')),
      );
      expect(barAfterHide.value, 0.0);

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'switching overpaid card (balance > 0) from FIFO back to newestFirst under per-account hiddenAmountAssetIds hides pending banner, clears calendar badge, and zeroes annual fee amount bar without leaking surplus',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      var closed = false;
      Future<void> closeDb() async {
        if (closed) return;
        closed = true;
        await tester.runAsync(db.close);
      }

      addTearDown(closeDb);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );
      addTearDown(container.dispose);

      Future<void> settle() async {
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
      }

      Widget wrap(Widget child) => UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: ThemeData(
            colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
            useMaterial3: true,
          ),
          home: child,
        ),
      );

      final ledger = LedgerService(db);
      final now = DateTime.now();
      final cashId = (await tester.runAsync(
        () => ledger.createAsset(
          commandId: 'cmd-surplus-cash',
          name: '还款储蓄卡',
          initial: Money.parse('20000.00'),
        ),
      ))!;

      final fifoInfo = CreditInfo()
        ..billDay = 10
        ..repaymentDay = 25
        ..billDayCounted = true
        ..allocationMode = CreditDebtAllocationMode.fifo;
      final feeExtra = AssetExtra()
        ..annualFee = AnnualFeeConfig(
          rule: AnnualFeeWaiverRule.amount,
          feeMinor: BigInt.from(20000),
          targetAmountMinor: BigInt.from(100000),
        );
      final cardId = (await tester.runAsync(
        () => ledger.createAsset(
          commandId: 'cmd-surplus-card',
          name: '溢存切换卡',
          type: AssetType.credit,
          limit: Money.parse('20000.00'),
          initial: Money.zero(),
          creditInfo: fifoInfo.encode(),
          extraInfo: feeExtra.encode(),
        ),
      ))!;

      // Swipe 1200.00 (> 1000.00 annual fee waiver target!) then over-repay 1500.00 -> balance = +300.00 (> 0)
      await tester.runAsync(() async {
        await ledger.saveRecord(
          commandId: 'cmd-surplus-swipe',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('1200.00'),
            assetId: cardId,
            categoryId: 1,
            recordTime: DateTime(
              now.year,
              now.month,
              1,
              10,
            ).millisecondsSinceEpoch,
            remark: '达标刷卡',
          ),
        );
        await ledger.saveRecord(
          commandId: 'cmd-surplus-overrepay',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.transfer,
            money: Money.parse('1500.00'),
            fromAssetId: cashId,
            toAssetId: cardId,
            recordTime: DateTime(
              now.year,
              now.month,
              2,
              10,
            ).millisecondsSinceEpoch,
            remark: '溢存多还',
          ),
        );
        // Enable per-account hiddenAmountAssetIds ONLY on cardId (global hide is OFF)
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs(
                  hiddenAmountAssetIds: [cardId],
                ).encode(),
              ),
            );
      });

      // Switch cardId from FIFO back to newestFirst via updateAsset
      final defaultInfo = CreditInfo.parse(fifoInfo.encode())
        ..allocationMode = CreditDebtAllocationMode.newestFirst;
      await tester.runAsync(
        () => ledger.updateAsset(
          commandId: 'cmd-surplus-switch-default',
          assetId: cardId,
          name: '溢存切换卡',
          countedInNetWorth: true,
          creditInfo: defaultInfo.encode(),
          extraInfo: feeExtra.encode(),
        ),
      );

      final updatedCard = (await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((t) => t.id.equals(cardId))).getSingle(),
      ))!;
      expect(updatedCard.balanceMinor, BigInt.from(30000));
      expect(
        CreditInfo.parse(updatedCard.creditInfo).allocationMode,
        CreditDebtAllocationMode.newestFirst,
      );

      // 1. AssetDetailPage: under per-account hiddenAmountAssetIds, does NOT reveal '当前溢存款' or '已达标免年费' or non-zero bar!
      await tester.pumpWidget(wrap(AssetDetailPage(assetId: cardId)));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.text('当前溢存款'), findsNothing);
      expect(find.text('当前欠款'), findsOneWidget);
      expect(find.byKey(const Key('credit-pending-banner')), findsNothing);
      final feeCard = find.byKey(const Key('credit-annual-fee-card'));
      expect(feeCard, findsOneWidget);
      expect(
        find.descendant(of: feeCard, matching: find.text('已达标免年费')),
        findsNothing,
      );
      expect(
        find.descendant(of: feeCard, matching: find.text('已免除本期年费')),
        findsNothing,
      );
      final bar = tester.widget<LinearProgressIndicator>(
        find.byKey(const Key('credit-annual-fee-progress-bar')),
      );
      expect(bar.value, 0.0);

      // 2. CalendarPage: zero pending repayment badge ('还') for overpaid card
      await tester.pumpWidget(wrap(const CalendarPage()));
      await settle();
      expect(tester.takeException(), isNull);
      expect(
        container.read(
          calendarPendingRepaymentDaysProvider((
            year: now.year,
            month: now.month,
          )),
        ),
        isEmpty,
      );
      expect(find.text('还'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'Decision 0 + 1B + 2A: shorthand alloc labels, settlement currency helper, bidirectional shared-limit editor preview/unlock, segmented usage bar with privacy zeroing, and pool member management pass at 360x640@1.35x and 1280x800',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      var closed = false;
      Future<void> closeDb() async {
        if (closed) return;
        closed = true;
        await tester.runAsync(db.close);
      }

      addTearDown(closeDb);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );
      addTearDown(container.dispose);

      Future<void> settle() async {
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
      }

      Widget wrap(Widget child, {double textScale = 1.0}) =>
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: ThemeData(
                colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
                useMaterial3: true,
              ),
              builder: (context, inner) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: TextScaler.linear(textScale)),
                child: inner!,
              ),
              home: child,
            ),
          );

      final ledger = LedgerService(db);
      final currencySvc = CurrencyService(db);

      await tester.runAsync(
        () => currencySvc.saveCurrency(
          commandId: 'cmd-2a-usd',
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '8.00',
        ),
      );

      final ci = CreditInfo()
        ..billDay = 10
        ..repaymentDay = 25
        ..billDayCounted = true;

      final primaryId = (await tester.runAsync(
        () => ledger.createAsset(
          commandId: 'cmd-2a-primary',
          name: '招行主卡',
          type: AssetType.credit,
          limit: Money.parse('20000.00'),
          initial: -Money.parse('4000.00'),
          color: '#E53935',
          creditInfo: ci.encode(),
        ),
      ))!;
      final subUsdId = (await tester.runAsync(
        () => ledger.createAsset(
          commandId: 'cmd-2a-sub-usd',
          name: '招行全币卡',
          type: AssetType.credit,
          currency: 'USD',
          limit: Money.parse('5000.00'),
          initial: -Money.parse('500.00'), // 4000 CNY
          color: '#E53935', // same brand color -> tests lightness step
          creditInfo: ci.encode(),
        ),
      ))!;
      final standaloneId = (await tester.runAsync(
        () => ledger.createAsset(
          commandId: 'cmd-2a-standalone',
          name: '浦发独立卡',
          type: AssetType.credit,
          limit: Money.parse('15000.00'),
          initial: -Money.parse('2000.00'),
          color: '#1677FF',
          creditInfo: ci.encode(),
        ),
      ))!;

      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;

      // 1. AssetEditorPage on normal account keeps '币种' with null helperText
      await tester.pumpWidget(
        wrap(const AssetEditorPage(initialType: AssetType.normal)),
      );
      await settle();
      final normalCurrField = tester.widget<TallySelectField<String>>(
        find.byKey(const Key('asset-currency')),
      );
      expect(normalCurrField.label, '币种');
      expect(normalCurrField.helperText, isNull);

      // 2. AssetEditorPage on credit account (360x640 @ 1.35x):
      // - Settlement currency label & helperText (1B)
      // - Shorthand debt allocation mode labels (0)
      // - Supplementary mode shows primary subtitle & cross-currency preview block (2A)
      await tester.pumpWidget(
        wrap(AssetEditorPage(assetId: subUsdId), textScale: 1.35),
      );
      await settle();
      expect(tester.takeException(), isNull);
      final creditCurrField = tester.widget<TallySelectField<String>>(
        find.byKey(const Key('asset-currency')),
      );
      expect(creditCurrField.label, '结算币种');
      expect(
        creditCurrField.helperText,
        '账单入账与还款币种；刷其他外币记账时切换币种即可自动折算入账（分币种独立出账可另建对应结算币种卡并绑定共享额度）',
      );

      // Verify shorthand alloc labels
      final allocField = find.byKey(const Key('credit-alloc-mode'));
      await tester.drag(find.byType(ListView), const Offset(0, -520));
      await settle();
      await tester.ensureVisible(allocField);
      await settle();
      await tester.tap(allocField);
      await settle();
      expect(find.text('最新期留存欠款'), findsWidgets);
      expect(find.text('优先冲抵最早未清'), findsOneWidget);
      expect(find.text('默认（最新期留存欠款）'), findsNothing);
      expect(find.text('先进先出（优先冲抵最早未清）'), findsNothing);
      await tester.tap(find.byKey(const Key('credit-alloc-mode-default')));
      await settle();

      // Scroll back up to credit-limit-mode, open options -> see primary currency/limit subtitle
      await tester.drag(find.byType(ListView), const Offset(0, 420));
      await settle();
      final limitModeField = find.byKey(const Key('credit-limit-mode'));
      await tester.ensureVisible(limitModeField);
      await settle();
      await tester.tap(limitModeField);
      await settle();
      expect(find.textContaining('CNY · 总额度 20000.00'), findsOneWidget);
      await tester.tap(find.byKey(Key('credit-limit-mode-primary-$primaryId')));
      await settle();
      expect(tester.takeException(), isNull);

      // Preview block shows pool total (20000.00), remaining (16000.00), and USD converted reference (2500.00 / 2000.00)
      final previewFinder = find.byKey(
        const Key('credit-shared-limit-preview'),
      );
      expect(previewFinder, findsOneWidget);
      expect(
        find.descendant(of: previewFinder, matching: find.text('20000.00')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: previewFinder, matching: find.text('16000.00')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: previewFinder,
          matching: find.textContaining('折合本卡（USD）总额度 2500.00 · 剩余 2000.00'),
        ),
        findsOneWidget,
      );

      // 3. Primary card editor: bind subUsdId via TallyMultiSelectField, verify credit-limit-mode locks & unlocks on clear
      await tester.pumpWidget(
        wrap(AssetEditorPage(assetId: primaryId), textScale: 1.35),
      );
      await settle();
      expect(tester.takeException(), isNull);
      await tester.drag(find.byType(ListView), const Offset(0, -340));
      await settle();
      final membersField = find.byKey(const Key('credit-shared-members-field'));
      final membersInkWell = find.descendant(
        of: membersField,
        matching: find.byType(InkWell),
      );
      await tester.ensureVisible(membersField);
      await settle();
      expect(membersField, findsOneWidget);
      await tester.tap(membersInkWell);
      await settle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(Key('credit-shared-member-opt-$subUsdId')));
      await settle();
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await settle();
      expect(
        tester
            .widget<TallySelectField<int>>(
              find.byKey(const Key('credit-limit-mode')),
            )
            .enabled,
        isFalse,
      );

      // Clear all members -> credit-limit-mode unlocks!
      await tester.ensureVisible(membersField);
      await settle();
      await tester.tap(membersInkWell);
      await settle();
      await tester.tap(find.byKey(const Key('tally-multiselect-clear-btn')));
      await settle();
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await settle();
      expect(
        tester
            .widget<TallySelectField<int>>(
              find.byKey(const Key('credit-limit-mode')),
            )
            .enabled,
        isTrue,
      );

      // Re-select subUsdId & save
      await tester.ensureVisible(membersField);
      await settle();
      await tester.tap(membersInkWell);
      await settle();
      await tester.tap(find.byKey(Key('credit-shared-member-opt-$subUsdId')));
      await settle();
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await settle();
      await tester.tap(find.byKey(const Key('asset-save')));
      await settle();
      expect(tester.takeException(), isNull);

      // 4. Open AssetDetailPage -> _SharedCreditPoolSheet @ 360x640 1.35x:
      // Primary owes 4000 (20%), subUsd owes $500 = 4000 CNY (20%) out of 20000 limit
      await tester.pumpWidget(
        wrap(AssetDetailPage(assetId: primaryId), textScale: 1.35),
      );
      await settle();
      expect(tester.takeException(), isNull);

      final poolTrigger = find.byKey(const Key('credit-shared-pool-trigger'));
      await tester.ensureVisible(poolTrigger);
      await settle();
      await tester.tap(poolTrigger);
      await settle();
      expect(tester.takeException(), isNull);

      expect(find.byKey(const Key('shared-pool-usage-bar')), findsOneWidget);
      expect(
        find.byKey(Key('shared-pool-usage-segment-$primaryId')),
        findsOneWidget,
      );
      expect(
        find.byKey(Key('shared-pool-usage-segment-$subUsdId')),
        findsOneWidget,
      );
      expect(find.textContaining('招行主卡 20%'), findsOneWidget);
      expect(find.textContaining('招行全币卡 20%'), findsOneWidget);
      expect(
        find.byKey(const Key('shared-pool-over-limit-badge')),
        findsNothing,
      );

      // Privacy anti-deduction: hiding primary forces bar segments to 0 & hides legend percentages!
      await tester.runAsync(
        () => db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs(
                  hiddenAmountAssetIds: [primaryId],
                ).encode(),
              ),
            ),
      );
      await settle();
      expect(find.byKey(const Key('shared-pool-usage-bar')), findsOneWidget);
      expect(
        find.byKey(Key('shared-pool-usage-segment-$primaryId')),
        findsNothing,
      );
      expect(
        find.byKey(Key('shared-pool-usage-segment-$subUsdId')),
        findsNothing,
      );
      expect(find.textContaining('20%'), findsNothing);

      // Restore visibility
      await tester.runAsync(
        () => db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs().encode(),
              ),
            ),
      );
      await settle();
      expect(
        find.byKey(Key('shared-pool-usage-segment-$primaryId')),
        findsOneWidget,
      );

      // 5. Manage members in _SharedCreditPoolSheet: add standaloneId (2000 CNY = 10%) -> live refresh!
      await tester.tap(find.byKey(const Key('shared-pool-manage-members-btn')));
      await settle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(Key('shared-pool-manage-opt-$standaloneId')));
      await settle();
      await tester.tap(find.byKey(const Key('shared-pool-manage-save-btn')));
      await settle();
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(Key('shared-pool-usage-segment-$standaloneId')),
        findsOneWidget,
      );
      expect(find.textContaining('浦发独立卡 10%'), findsOneWidget);

      // 6. Desktop 1280x800: clear all members -> sheet closes smoothly as pool dissolves
      tester.view.physicalSize = const Size(1280, 800);
      await settle();
      await tester.tap(find.byKey(const Key('shared-pool-manage-members-btn')));
      await settle();
      await tester.tap(find.byKey(const Key('shared-pool-manage-clear-btn')));
      await settle();
      await tester.tap(find.byKey(const Key('shared-pool-manage-save-btn')));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('credit-shared-pool-sheet')), findsNothing);
      expect(find.byKey(const Key('credit-shared-pool-trigger')), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'AssetEditorPage pins TallyEditorBottomBar error banner, highlights missing/invalid fields, auto-scrolls below-the-fold annual fee field, and clears immediately on edit',
    (tester) async {
      tester.view.physicalSize = const Size(390, 680);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      var closed = false;
      Future<void> closeDb() async {
        if (closed) return;
        closed = true;
        await tester.runAsync(db.close);
      }

      addTearDown(closeDb);

      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
      }

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(
            home: AssetEditorPage(initialType: AssetType.credit),
          ),
        ),
      );
      await settle();

      // 1. Tap Save immediately at top of page without entering account name
      await tester.tap(find.byKey(const Key('asset-save')));
      await tester.pumpAndSettle();

      // Pinned TallyEditorBottomBar error banner is immediately visible without scrolling
      expect(find.byType(TallyEditorBottomBar), findsOneWidget);
      expect(find.byKey(const Key('asset-error')), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const Key('asset-error'))).data,
        '账户名称须为 1–50 字',
      );
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('asset-name')))
            .decoration
            ?.errorText,
        '必填项',
      );

      // Typing into account name clears both inline errorText and bottom banner immediately
      await tester.enterText(find.byKey(const Key('asset-name')), '测试白金卡');
      await tester.pump();
      expect(find.byKey(const Key('asset-error')), findsNothing);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('asset-name')))
            .decoration
            ?.errorText,
        isNull,
      );

      // 2. Enable annual fee amount policy with empty target amount, scroll back to top, and tap Save
      final annualModeFinder = find.byKey(const Key('credit-annual-fee-mode'));
      await tester.scrollUntilVisible(
        annualModeFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await settle();
      await tester.tap(annualModeFinder);
      await settle();
      await tester.tap(find.byKey(const Key('credit-annual-fee-mode-amount')));
      await settle();

      // Scroll back to top (pixels == 0) before tapping Save
      final scrollable = tester.state<ScrollableState>(
        find.byType(Scrollable).first,
      );
      scrollable.position.jumpTo(0);
      await tester.pump();
      expect(scrollable.position.pixels, 0.0);

      await tester.tap(find.byKey(const Key('asset-save')));
      await tester.pumpAndSettle();

      // Bottom banner shows immediately AND scrollToFirstFormError auto-scrolled down to annual fee target field
      expect(find.byKey(const Key('asset-error')), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const Key('asset-error'))).data,
        '达标消费金额须大于 0',
      );
      expect(scrollable.position.pixels, greaterThan(0.0));
      final targetField = find.byKey(
        const Key('credit-annual-fee-target-amount'),
      );
      expect(
        tester.widget<TextField>(targetField).decoration?.errorText,
        '须大于 0',
      );

      // Editing target amount clears error immediately
      await tester.enterText(targetField, '50000');
      await tester.pump();
      expect(find.byKey(const Key('asset-error')), findsNothing);
      expect(
        tester.widget<TextField>(targetField).decoration?.errorText,
        isNull,
      );

      await tester.pumpWidget(const SizedBox());
      await settle();
      await closeDb();
    },
  );

  testWidgets(
    'AssetEditorPage masks read-only balance under hiddenAmountAssetIds and creditSharedLimitProvider survives malformed peer JSON',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      var closed = false;
      Future<void> closeDb() async {
        if (closed) return;
        closed = true;
        await tester.runAsync(db.close);
      }

      addTearDown(closeDb);

      late final int primaryId;
      await tester.runAsync(() async {
        final ledger = LedgerService(db);
        primaryId = await ledger.createAsset(
          commandId: 'cmd-ro-mask-primary',
          name: '招行主卡',
          type: AssetType.credit,
          limit: Money.parse('30000.00'),
          initial: -Money.parse('2468.50'),
          creditInfo:
              (CreditInfo()
                    ..billDay = 10
                    ..repaymentDay = 28)
                  .encode(),
        );
        final corruptPeerId = await ledger.createAsset(
          commandId: 'cmd-ro-mask-peer',
          name: '异常附属卡',
          type: AssetType.credit,
          limit: Money.parse('10000.00'),
          initial: -Money.parse('500.00'),
        );
        await (db.update(
          db.assets,
        )..where((t) => t.id.equals(corruptPeerId))).write(
          const AssetsCompanion(
            creditInfo: Value('{not-valid-json'),
            extraInfo: Value('{corrupt-extra'),
          ),
        );
      });

      Future<void> settle() async {
        await tester.pump();
        for (var i = 0; i < 8; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
      }

      // 1. AssetDetailPage watches creditSharedLimitProvider: survives malformed peer JSON without error
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(home: AssetDetailPage(assetId: primaryId)),
        ),
      );
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('30000.00'), findsWidgets);

      // 2. Enable per-account `***` privacy on `primaryId` and open AssetEditorPage
      await tester.runAsync(() async {
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs.defaults
                    .copyWith(hiddenAmountAssetIds: <int>{primaryId})
                    .encode(),
              ),
            );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(home: AssetEditorPage(assetId: primaryId)),
        ),
      );
      await settle();

      final roBalance = find.byKey(const Key('asset-readonly-balance'));
      expect(roBalance, findsOneWidget);
      expect(tester.widget<Text>(roBalance).data, '***');
      expect(find.text('-2468.50'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle();
      await closeDb();
    },
  );
}
