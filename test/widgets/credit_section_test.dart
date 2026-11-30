import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/domain/rules/credit_cycle.dart';
import 'package:tallyisle/features/assets/asset_detail_page.dart';
import 'package:tallyisle/features/assets/asset_editor_page.dart';
import 'package:tallyisle/features/assets/credit_providers.dart';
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

      // 1. Unified dual-metric header + permanent sticky year switcher + recon switch (no dual tabs!)
      expect(find.text('信用账户'), findsOneWidget);
      expect(find.byKey(const Key('credit-current-debt')), findsOneWidget);
      expect(find.byKey(const Key('credit-usable-limit')), findsOneWidget);
      expect(find.byKey(const Key('asset-sticky-control-bar')), findsOneWidget);
      expect(find.byKey(const Key('statement-year-label')), findsOneWidget);
      expect(find.byKey(const Key('reconciliation-switch')), findsOneWidget);
      expect(find.byKey(const Key('credit-tab-flows')), findsNothing);
      expect(find.byKey(const Key('credit-tab-statements')), findsNothing);

      // If activePeriod belongs to next calendar year (e.g. late Dec), step year if needed
      if (activePeriod.year != now.year) {
        await tester.tap(find.byKey(const Key('statement-year-next')));
        await settle();
      } else {
        expect(find.text('${now.year}年'), findsOneWidget);
        // Active period is expanded by default ('测试消费' visible), while older period is collapsed ('上期聚餐' hidden)!
        expect(find.textContaining('测试消费'), findsOneWidget);
        expect(find.byType(RecordTypeIconAvatar), findsWidgets);
        expect(find.textContaining('招行经典白 · 测试消费'), findsNothing);
        expect(find.textContaining('上期聚餐'), findsNothing);
      }

      // 2. Enable reconciliation mode -> active period record shows '欠款 2080.00'
      await tester.tap(find.byKey(const Key('reconciliation-switch')));
      await settle();
      if (activePeriod.year == now.year) {
        expect(find.text('欠款 2080.00'), findsWidgets);
      }

      // 3. Expand previous period header in-place -> reveals '上期聚餐' and exact '欠款 1680.00'!
      if (prevPeriod.year != container.read(creditSelectedYearProvider)) {
        await tester.tap(find.byKey(const Key('statement-year-prev')));
        await settle();
      }
      final prevToggle = find.byKey(
        Key(
          'credit-period-toggle-${prevPeriod.year}-${prevPeriod.periodIndex}',
        ),
      );
      await tester.ensureVisible(prevToggle);
      await settle();
      await tester.tap(prevToggle);
      await settle();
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

      // Tap prevToggle again -> collapses previous period in-place!
      await tester.tap(prevToggle);
      await settle();
      expect(find.textContaining('上期聚餐'), findsNothing);

      // 4. Future unstarted empty periods are folded behind '查看全年 12 期' button
      if (container.read(creditSelectedYearProvider) != now.year) {
        await tester.tap(find.byKey(const Key('statement-year-reset')));
        await settle();
      }
      final futureToggle = find.byKey(
        const Key('credit-toggle-future-periods'),
      );
      if (futureToggle.evaluate().isNotEmpty) {
        expect(find.textContaining('查看全年 12 期'), findsOneWidget);
        final foldedCount = find.textContaining('期账单').evaluate().length;
        expect(foldedCount, lessThan(12));
        await tester.ensureVisible(futureToggle);
        await settle();
        await tester.tap(futureToggle);
        await settle();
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
}
