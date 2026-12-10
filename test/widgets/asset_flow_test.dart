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
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/features/common/catalog_icons.dart';

void main() {
  testWidgets(
    'account detail flow: unified header month flows, annual accordion current-month expansion, collapsed balance pill, and reconciliation mode',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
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

      // 1. Add an account "招行储蓄卡" with initial balance 1000.00
      await tester.tap(find.text('资产'));
      await settle();
      await tester.tap(find.byKey(const Key('add-asset')));
      await settle();
      await tester.enterText(find.byKey(const Key('asset-name')), '招行储蓄卡');
      await tester.enterText(find.byKey(const Key('asset-balance')), '1000');
      await tester.tap(find.byKey(const Key('asset-save')));
      await settle();
      expect(find.text('招行储蓄卡'), findsOneWidget);

      // 2. Tap account to open detail page (/assets/:id)
      await tester.tap(find.text('招行储蓄卡'));
      await settle();

      final now = DateTime.now();
      // Dual tabs are gone: sticky control bar permanently shows year switcher + reconciliation switch!
      expect(find.byKey(const Key('asset-detail-balance')), findsOneWidget);
      expect(find.byKey(const Key('asset-detail-month-flow')), findsOneWidget);
      expect(find.byKey(const Key('fund-tab-flows')), findsNothing);
      expect(find.byKey(const Key('fund-tab-statements')), findsNothing);
      expect(find.byKey(const Key('statement-year-label')), findsOneWidget);
      expect(find.text('${now.year}年'), findsOneWidget);
      expect(find.text('累计 0 笔流水'), findsOneWidget);
      expect(find.text('对账模式'), findsOneWidget);
      // Current month card is expanded by default and shows gentle empty state
      expect(
        find.byKey(Key('fund-statement-card-${now.year}-${now.month}')),
        findsOneWidget,
      );
      expect(find.text('暂无账单明细'), findsOneWidget);
      expect(
        find.byKey(const Key('asset-collapsed-balance-pill')),
        findsNothing,
      );
      expect(find.byKey(const Key('asset-collapsed-new-record')), findsNothing);

      // 3. Record an expense from this account via primary "记一笔" button
      await tester.tap(find.text('记一笔'));
      await settle();
      await tester.enterText(find.byKey(const Key('amount')), '50');
      await tester.tap(find.byKey(const Key('cat-餐饮')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('save')));
      await settle();

      // Current month accordion shows the record immediately with category avatar!
      expect(find.text('累计 1 笔流水'), findsOneWidget);
      expect(find.text('餐饮'), findsOneWidget);
      expect(find.byType(RecordTypeIconAvatar), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('asset-detail-month-flow')),
          matching: find.text('-50.00'),
        ),
        findsOneWidget,
      );

      // 4. Toggle reconciliation mode on
      final reconSwitch = find.byKey(const Key('reconciliation-switch'));
      expect(reconSwitch, findsOneWidget);
      await tester.tap(reconSwitch);
      await settle();

      // In reconciliation mode, row shows after-balance: 1000 - 50 = 950.00
      expect(find.text('余额：950.00'), findsOneWidget);

      // 5. Add an income + a transfer + extra records to verify month flows,
      //    preserved transfer counterpart, and scroll-linked AppBar balance pill!
      final service = LedgerService(db);
      final assetRow = await (db.select(
        db.assets,
      )..where((t) => t.name.equals('招行储蓄卡'))).getSingle();
      final cashId = await service.createAsset(
        commandId: 'cmd-cash-peer',
        name: '随身现金',
        initial: Money.zero(),
      );
      final bookId = await (db.select(
        db.accountBooks,
      )..limit(1)).getSingle().then((b) => b.id);
      final incomeCat =
          await (db.select(db.recordCategories)
                ..where((t) => t.type.equals(RecordType.income)))
              .get()
              .then((l) => l.first);
      final expenseCat =
          await (db.select(db.recordCategories)
                ..where((t) => t.type.equals(RecordType.expense)))
              .get()
              .then((l) => l.first);

      final firstSaved = (await db.select(db.records).get()).single;
      final nowMs = firstSaved.recordTime + 1000;
      await service.saveRecord(
        commandId: 'cmd-inc-1',
        draft: RecordDraft(
          type: RecordType.income,
          money: Money.minor(BigInt.from(20000)),
          assetId: assetRow.id,
          recordTime: nowMs,
          categoryId: incomeCat.id,
          bookId: bookId,
          remark: '兼职稿费',
        ),
      );
      await service.saveRecord(
        commandId: 'cmd-trf-1',
        draft: RecordDraft(
          type: RecordType.transfer,
          money: Money.minor(BigInt.from(3000)),
          fromAssetId: assetRow.id,
          toAssetId: cashId,
          recordTime: nowMs + 1000,
          bookId: bookId,
          remark: '取现备用',
        ),
      );
      await settle();

      // Single-account income omits redundant "招行储蓄卡", while transfer keeps "招行储蓄卡 → 随身现金"!
      expect(find.textContaining('兼职稿费'), findsOneWidget);
      expect(find.textContaining('招行储蓄卡 · 兼职稿费'), findsNothing);
      expect(find.textContaining('招行储蓄卡 → 随身现金 · 取现备用'), findsOneWidget);

      // Should now have 3 records; balance is 1000 - 50 + 200 - 30 = 1120.00
      expect(find.text('累计 3 笔流水'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('asset-detail-month-flow')),
          matching: find.text('+200.00'),
        ),
        findsOneWidget,
      );
      expect(find.text('余额：1120.00'), findsOneWidget);
      expect(find.text('余额：1150.00'), findsOneWidget);
      expect(find.text('余额：950.00'), findsOneWidget);

      // 6. Tap a record row to navigate to record detail page
      await tester.ensureVisible(find.text('餐饮'));
      await settle();
      await tester.tap(find.text('餐饮'));
      await settle();
      expect(find.text('账单详情'), findsOneWidget);
      expect(find.byKey(const Key('detail-amount')), findsOneWidget);

      // Go back to account detail
      await tester.tap(find.byType(BackButton));
      await settle();

      // 7. Adjust account balance via adaptive menu sheet/dialog -> updates running balances!
      await tester.drag(
        find.byType(CustomScrollView).last,
        const Offset(0, 220),
      );
      await settle();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byKey(const Key('asset-menu')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byKey(const Key('menu-adjust')));
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }
      await tester.enterText(find.byKey(const Key('adjust-amount')), '1200.00');
      await tester.tap(find.byKey(const Key('adjust-save')));
      for (var i = 0; i < 14; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }

      expect((await db.select(db.records).get()), hasLength(4));
      expect(find.text('累计 4 笔流水'), findsOneWidget);
      expect(find.text('余额：1200.00'), findsOneWidget);

      // Add historical records inside the current month to scroll past header card
      for (var i = 0; i < 14; i++) {
        await service.saveRecord(
          commandId: 'cmd-scroll-seed-$i',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.minor(BigInt.from(100)),
            assetId: assetRow.id,
            recordTime:
                DateTime(now.year, now.month, 1, 10).millisecondsSinceEpoch +
                i * 1000,
            categoryId: expenseCat.id,
            bookId: bookId,
            remark: '历史流水$i',
          ),
        );
      }
      await settle();

      await tester.drag(
        find.byType(CustomScrollView).last,
        const Offset(0, -320),
      );
      await settle();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.byKey(const Key('asset-collapsed-balance-pill')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('asset-collapsed-new-record')).hitTestable(),
        findsOneWidget,
      );
      expect(find.widgetWithText(FloatingActionButton, '记一笔'), findsOneWidget);
      expect(
        find.byKey(const Key('reconciliation-switch')).hitTestable(),
        findsOneWidget,
      );

      // Backfill a bill directly from the floating "记一笔" FAB while scrolled down
      await tester.tap(find.byKey(const Key('asset-collapsed-new-record')));
      await settle();
      await tester.enterText(find.byKey(const Key('amount')), '20');
      await tester.tap(find.byKey(const Key('cat-餐饮')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('save')));
      await settle();

      // Still scrolled down in reconciliation mode, with updated balance (1200 - 14 - 20 = 1166.00)!
      expect(
        find.descendant(
          of: find.byKey(const Key('asset-collapsed-balance-pill')),
          matching: find.text('余额 1166.00'),
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Switch>(find.byKey(const Key('reconciliation-switch')))
            .value,
        isTrue,
      );

      // Toggle reconciliation mode off while scrolled down
      await tester.tap(find.byKey(const Key('reconciliation-switch')));
      await settle();
      expect(find.textContaining('余额：'), findsNothing);

      // Scroll back to top -> floating FAB & collapsed pill automatically hide!
      await tester.drag(
        find.byType(CustomScrollView).last,
        const Offset(0, 600),
      );
      await settle();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.byKey(const Key('asset-collapsed-balance-pill')),
        findsNothing,
      );
      expect(find.byKey(const Key('asset-collapsed-new-record')), findsNothing);
      expect(
        find.byKey(const Key('asset-detail-new-record')).hitTestable(),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'unconfigured credit card shows setup prompt and falls back to natural-month accordion with immediate reconciliation mode (R4)',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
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

      // 1. Add unconfigured credit card (creditInfo: null -> !info.configured)
      final service = LedgerService(db);
      final creditAssetId = await tester.runAsync(
        () => service.createAsset(
          commandId: 'cmd-unconf-card',
          name: '招行信用卡',
          type: AssetType.credit,
          initial: Money.zero(),
          limit: Money.parse('10000.00'),
        ),
      );
      await tester.tap(find.text('资产'));
      await settle();

      final creditAsset = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(creditAssetId!))).getSingle();
      final bookId = await (db.select(
        db.accountBooks,
      )..limit(1)).getSingle().then((b) => b.id);
      final expenseCat =
          await (db.select(db.recordCategories)
                ..where((t) => t.type.equals(RecordType.expense)))
              .get()
              .then((l) => l.first);

      await service.saveRecord(
        commandId: 'cmd-card-exp',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.minor(BigInt.from(32000)),
          assetId: creditAsset.id,
          recordTime: DateTime.now().millisecondsSinceEpoch,
          categoryId: expenseCat.id,
          bookId: bookId,
        ),
      );
      await settle();

      // Open credit card detail: gentle setup guide + natural-month accordion
      // with current month expanded so -320.00 is visible without hiding bills!
      await tester.tap(find.text('招行信用卡'));
      await settle();

      expect(find.byKey(const Key('credit-configure-btn')), findsOneWidget);
      expect(
        find.byKey(const Key('reconciliation-switch')).hitTestable(),
        findsOneWidget,
      );
      expect(find.text('-320.00'), findsWidgets);

      await tester.tap(find.byKey(const Key('reconciliation-switch')));
      await settle();

      // Must display "欠款 320.00", never double minus "欠款 -320.00"
      expect(find.text('欠款 320.00'), findsWidgets);
      expect(find.textContaining('欠款 -'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'fund account annual accordion: current month expanded by default, other months collapsed, in-place toggle, empty-month folding, past-year all-collapsed default & exact recon balances',
    (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );

      final service = await container.read(ledgerServiceProvider.future);
      final assetId = await service.createAsset(
        commandId: 'fund-stmt-asset',
        name: '工资活期卡',
        initial: Money.parse('1000.00'),
      );
      final bookId = await (db.select(
        db.accountBooks,
      )..limit(1)).getSingle().then((b) => b.id);
      final expCat = (await (db.select(
        db.recordCategories,
      )..where((t) => t.type.equals(RecordType.expense))).get()).first;
      final incCat = (await (db.select(
        db.recordCategories,
      )..where((t) => t.type.equals(RecordType.income))).get()).first;

      final now = DateTime.now();
      final prevMonthYear = now.month == 1 ? now.year - 1 : now.year;
      final prevMonth = now.month == 1 ? 12 : now.month - 1;

      // Previous year record (2025-06-15): income +200 -> balance after = 1200.00
      await service.saveRecord(
        commandId: 'fund-stmt-last-year',
        draft: RecordDraft(
          type: RecordType.income,
          money: Money.parse('200.00'),
          assetId: assetId,
          recordTime: DateTime(now.year - 1, 6, 15, 10).millisecondsSinceEpoch,
          categoryId: incCat.id,
          bookId: bookId,
          remark: '去年年中奖',
        ),
      );
      // Previous month: income +300 -> balance after prev month record = 1500.00
      await service.saveRecord(
        commandId: 'fund-stmt-prev',
        draft: RecordDraft(
          type: RecordType.income,
          money: Money.parse('300.00'),
          assetId: assetId,
          recordTime: DateTime(
            prevMonthYear,
            prevMonth,
            10,
            10,
          ).millisecondsSinceEpoch,
          categoryId: incCat.id,
          bookId: bookId,
          remark: '上月奖金',
        ),
      );
      // Current month: expense -120 -> current balance = 1380.00
      await service.saveRecord(
        commandId: 'fund-stmt-curr',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('120.00'),
          assetId: assetId,
          recordTime: DateTime(
            now.year,
            now.month,
            now.day,
            12,
          ).millisecondsSinceEpoch,
          categoryId: expCat.id,
          bookId: bookId,
          remark: '本月采购',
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

      await tester.tap(find.text('资产'));
      await settle();
      await tester.tap(find.text('工资活期卡'));
      await settle();
      expect(tester.takeException(), isNull);

      // 1. Sticky year switcher + recon switch both permanent on sticky control bar
      expect(find.byKey(const Key('statement-year-label')), findsOneWidget);
      expect(find.byKey(const Key('reconciliation-switch')), findsOneWidget);
      expect(find.text('${now.year}年'), findsOneWidget);
      expect(find.byIcon(Icons.arrow_drop_down), findsNothing);
      expect(find.byIcon(Icons.expand_less_rounded), findsNothing);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
      expect(find.byKey(const Key('statement-year-reset')), findsNothing);

      // 2. Current month card is expanded by default ('本月采购' & 3-column metrics visible),
      //    while previous month card (if in same year) is collapsed by default (metrics & '上月奖金' hidden)!
      final currCardKey = Key('fund-statement-card-${now.year}-${now.month}');
      final currToggleKey = Key('fund-month-toggle-${now.year}-${now.month}');
      expect(find.byKey(currCardKey), findsOneWidget);
      expect(find.text('本月'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(currCardKey),
          matching: find.text('1 笔'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(currCardKey),
          matching: find.textContaining(' 至 '),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(currCardKey),
          matching: find.text('本月流入'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('本月采购'), findsOneWidget);
      expect(find.textContaining('上月奖金'), findsNothing);

      // Enable reconMode -> current month row shows 1380.00
      await tester.tap(find.byKey(const Key('reconciliation-switch')));
      await settle();
      expect(find.text('余额：1380.00'), findsOneWidget);

      if (prevMonthYear == now.year) {
        final prevCardKey = Key('fund-statement-card-${now.year}-$prevMonth');
        final prevToggleKey = Key('fund-month-toggle-${now.year}-$prevMonth');
        // Collapsed previous month hides 3-column metrics until tapped
        expect(
          find.descendant(
            of: find.byKey(prevCardKey),
            matching: find.text('本月流入'),
          ),
          findsNothing,
        );
        await tester.ensureVisible(find.byKey(prevToggleKey));
        await settle();
        // Tap previous month header -> expands in-place with metrics & exact historical balance 1500.00!
        await tester.tap(find.byKey(prevToggleKey));
        await settle();
        expect(
          find.descendant(
            of: find.byKey(prevCardKey),
            matching: find.text('本月流入'),
          ),
          findsOneWidget,
        );
        expect(find.textContaining('上月奖金'), findsOneWidget);
        expect(find.text('余额：1500.00'), findsOneWidget);
      }

      // Tap current month header -> collapses current month in-place (hiding metrics & records)!
      await tester.ensureVisible(find.byKey(currToggleKey));
      await settle();
      await tester.tap(find.byKey(currToggleKey));
      await settle();
      expect(find.textContaining('本月采购'), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(currCardKey),
          matching: find.text('本月流入'),
        ),
        findsNothing,
      );

      // Empty months are folded by default; toggling expands all 12 months (with zero expand arrows).
      final toggleBtn = find.byKey(const Key('fund-toggle-empty-months'));
      expect(toggleBtn, findsOneWidget);
      expect(find.byIcon(Icons.expand_less_rounded), findsNothing);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
      await tester.ensureVisible(toggleBtn);
      await settle();
      await tester.tap(toggleBtn);
      await settle();
      expect(find.text('收起无流水月份'), findsOneWidget);
      expect(find.byIcon(Icons.expand_less_rounded), findsNothing);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
      if (now.month < 12) {
        final futureCardKey = Key('fund-statement-card-${now.year}-12');
        final futureToggleKey = Key('fund-month-toggle-${now.year}-12');
        expect(find.byKey(futureCardKey), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(futureCardKey),
            matching: find.text('—'),
          ),
          findsNothing,
        );
        await tester.ensureVisible(find.byKey(futureToggleKey));
        await settle();
        await tester.tap(find.byKey(futureToggleKey));
        await settle();
        expect(
          find.descendant(
            of: find.byKey(futureCardKey),
            matching: find.text('—'),
          ),
          findsOneWidget,
        );
      }

      // 3. Switch to previous year -> defaults to ALL months collapsed ('去年年中奖' hidden until tapped)!
      await tester.tap(find.byKey(const Key('statement-year-prev')));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.text('${now.year - 1}年'), findsOneWidget);
      expect(find.byKey(const Key('statement-year-reset')), findsOneWidget);
      expect(
        find.byKey(Key('fund-statement-card-${now.year - 1}-6')),
        findsOneWidget,
      );
      expect(find.textContaining('去年年中奖'), findsNothing);

      // Tap June of previous year -> expands in-place with exact historical balance 1200.00!
      await tester.tap(find.byKey(Key('fund-month-toggle-${now.year - 1}-6')));
      await settle();
      expect(find.textContaining('去年年中奖'), findsOneWidget);
      expect(find.text('余额：1200.00'), findsOneWidget);

      // Tap year label -> opens adaptive year-only picker, then tap reset pill -> returns to current year
      await tester.tap(find.byKey(const Key('statement-year-reset')));
      await settle();
      expect(find.text('${now.year}年'), findsOneWidget);
      expect(find.byKey(const Key('statement-year-reset')), findsNothing);
      expect(find.textContaining('本月采购'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'credit account scrolled-down floating "记一笔" FAB backfills into credit card and auto-hides when switching year shrinks scroll extent',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final service = LedgerService(db);
      final bookId = await tester.runAsync(
        () => (db.select(
          db.accountBooks,
        )..limit(1)).getSingle().then((b) => b.id),
      );
      final expCatId = await tester.runAsync(
        () =>
            (db.select(db.recordCategories)
                  ..where((t) => t.type.equals(RecordType.expense)))
                .get()
                .then((l) => l.first.id),
      );
      final creditId = await tester.runAsync(
        () => service.createAsset(
          commandId: 'cmd-crd-scroll',
          name: '民生信用卡',
          type: AssetType.credit,
          initial: Money.zero(),
          limit: Money.minor(BigInt.from(2000000)),
        ),
      );
      final now = DateTime.now();
      final baseMs = DateTime(
        now.year,
        now.month,
        now.day,
        12,
      ).millisecondsSinceEpoch;
      await tester.runAsync(() async {
        for (var i = 0; i < 16; i++) {
          await service.saveRecord(
            commandId: 'cmd-crd-item-$i',
            draft: RecordDraft(
              type: RecordType.expense,
              money: Money.minor(BigInt.from(1000)),
              assetId: creditId!,
              recordTime: baseMs - i * 60000,
              categoryId: expCatId!,
              bookId: bookId!,
              remark: '刷卡明细$i',
            ),
          );
        }
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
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
      await tester.tap(find.text('资产'));
      await settle();
      await tester.tap(find.text('民生信用卡'));
      await settle();

      expect(find.byKey(const Key('asset-collapsed-new-record')), findsNothing);

      await tester.drag(
        find.byType(CustomScrollView).last,
        const Offset(0, -340),
      );
      await settle();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.byKey(const Key('asset-collapsed-new-record')).hitTestable(),
        findsOneWidget,
      );

      // Tap floating "记一笔" on credit card -> backfills onto "民生信用卡" (-160.00 -> -195.00)!
      await tester.tap(find.byKey(const Key('asset-collapsed-new-record')));
      await settle();
      await tester.enterText(find.byKey(const Key('amount')), '35');
      await tester.tap(find.byKey(const Key('cat-餐饮')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('save')));
      await settle();

      expect(
        find.descendant(
          of: find.byKey(const Key('asset-collapsed-balance-pill')),
          matching: find.text('欠款 195.00'),
        ),
        findsOneWidget,
      );

      // Switch to an empty past year via sticky year switcher while scrolled down:
      // scroll extent shrinks and header card comes back on screen -> floating FAB auto-hides!
      await tester.tap(find.byKey(const Key('statement-year-prev')));
      await settle();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byKey(const Key('asset-collapsed-new-record')), findsNothing);
      expect(
        find.byKey(const Key('asset-collapsed-balance-pill')),
        findsNothing,
      );

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    },
  );

  testWidgets(
    'fund monthly accordion auto-expands latest non-empty earlier month when current month has 0 records, keeping current month compact and collapsed',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );

      final service = await container.read(ledgerServiceProvider.future);
      final assetId = await service.createAsset(
        commandId: 'fund-smart-expand-asset',
        name: '零花钱账户',
        initial: Money.parse('500.00'),
      );
      final bookId = await (db.select(
        db.accountBooks,
      )..limit(1)).getSingle().then((b) => b.id);
      final expCat = (await (db.select(
        db.recordCategories,
      )..where((t) => t.type.equals(RecordType.expense))).get()).first;

      final now = DateTime.now();
      final hasEarlierMonthInYear = now.month > 1;
      if (hasEarlierMonthInYear) {
        final earlierMonth = now.month - 1;
        await service.saveRecord(
          commandId: 'fund-smart-earlier-rec',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('88.00'),
            assetId: assetId,
            recordTime: DateTime(
              now.year,
              earlierMonth,
              15,
              12,
            ).millisecondsSinceEpoch,
            categoryId: expCat.id,
            bookId: bookId,
            remark: '上月超市采购',
          ),
        );
      }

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
      await tester.tap(find.text('资产'));
      await settle();
      await tester.tap(find.text('零花钱账户'));
      await settle();

      expect(find.byIcon(Icons.expand_less_rounded), findsNothing);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);

      final currCardKey = Key('fund-statement-card-${now.year}-${now.month}');
      final currToggleKey = Key('fund-month-toggle-${now.year}-${now.month}');
      expect(find.byKey(currCardKey), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(currCardKey),
          matching: find.text('0 笔'),
        ),
        findsOneWidget,
      );

      if (hasEarlierMonthInYear) {
        final earlierMonth = now.month - 1;
        final earlierCardKey = Key(
          'fund-statement-card-${now.year}-$earlierMonth',
        );
        final earlierToggleKey = Key(
          'fund-month-toggle-${now.year}-$earlierMonth',
        );
        // Current month stays collapsed (no 3-column metrics, no empty-state row)
        expect(
          find.descendant(
            of: find.byKey(currCardKey),
            matching: find.text('本月流入'),
          ),
          findsNothing,
        );
        expect(find.text('暂无账单明细'), findsNothing);

        // Earlier non-empty month auto-expands immediately with metrics + real record
        expect(find.byKey(earlierCardKey), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(earlierCardKey),
            matching: find.text('本月流入'),
          ),
          findsOneWidget,
        );
        expect(find.textContaining('上月超市采购'), findsOneWidget);

        // Manually tapping current month expands it while preserving earlier month
        await tester.tap(find.byKey(currToggleKey));
        await settle();
        expect(
          find.descendant(
            of: find.byKey(currCardKey),
            matching: find.text('本月流入'),
          ),
          findsOneWidget,
        );
        expect(find.text('暂无账单明细'), findsOneWidget);
        expect(find.textContaining('上月超市采购'), findsOneWidget);

        // Manually tapping earlier month collapses it
        await tester.ensureVisible(find.byKey(earlierToggleKey));
        await settle();
        await tester.tap(find.byKey(earlierToggleKey));
        await settle();
        expect(find.textContaining('上月超市采购'), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(earlierCardKey),
            matching: find.text('本月流入'),
          ),
          findsNothing,
        );
      } else {
        // Brand-new / all-empty year keeps current month expanded with gentle empty text
        expect(find.text('暂无账单明细'), findsOneWidget);
      }

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'fund monthly accordion folds contiguous >= 2 reimburse receipts, keeps isolated single receipt unfolded, preserves recon running balance & privacy masking, expands flat in-place without arrows or dividers',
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

      final service = await container.read(ledgerServiceProvider.future);
      final fundId = await service.createAsset(
        commandId: 'reimb-fold-fund',
        name: '差旅收款卡',
        initial: Money.parse('1000.00'),
      );
      final payerId = await service.createAsset(
        commandId: 'reimb-fold-payer',
        name: '垫付备付卡',
        initial: Money.parse('5000.00'),
      );
      final bookId = await (db.select(
        db.accountBooks,
      )..limit(1)).getSingle().then((b) => b.id);
      final expCat = (await (db.select(
        db.recordCategories,
      )..where((t) => t.type.equals(RecordType.expense))).get()).first;

      final now = DateTime.now();
      final day1 = DateTime(now.year, now.month, 1);
      final tOld = DateTime(
        day1.year,
        day1.month,
        day1.day,
        9,
        15,
      ).millisecondsSinceEpoch;
      final tBatch = DateTime(
        day1.year,
        day1.month,
        day1.day,
        18,
        0,
      ).millisecondsSinceEpoch;
      final tNew = DateTime(
        day1.year,
        day1.month,
        day1.day,
        20,
        0,
      ).millisecondsSinceEpoch;
      final tSolo = DateTime(
        day1.year,
        day1.month,
        day1.day,
        21,
        0,
      ).millisecondsSinceEpoch;

      // 1. Create 4 reimbursable origins paid by payerId (keeps fundId timeline clean)
      final orig1 = await service.saveRecord(
        commandId: 'reimb-orig-1',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('50.00'),
          fromAssetId: payerId,
          recordTime: tOld - 4000,
          categoryId: expCat.id,
          bookId: bookId,
          remark: '高铁票',
        ),
      );
      final orig2 = await service.saveRecord(
        commandId: 'reimb-orig-2',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('80.00'),
          fromAssetId: payerId,
          recordTime: tOld - 3000,
          categoryId: expCat.id,
          bookId: bookId,
          remark: '打车费',
        ),
      );
      final orig3 = await service.saveRecord(
        commandId: 'reimb-orig-3',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('120.00'),
          fromAssetId: payerId,
          recordTime: tOld - 2000,
          categoryId: expCat.id,
          bookId: bookId,
          remark: '酒店住宿',
        ),
      );
      final origSolo = await service.saveRecord(
        commandId: 'reimb-orig-solo',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('40.00'),
          fromAssetId: payerId,
          recordTime: tOld - 1000,
          categoryId: expCat.id,
          bookId: bookId,
          remark: '单笔补贴',
        ),
      );

      // 2. Fund account timeline:
      //    tOld:  expense -50.00 -> 950.00
      //    tBatch: 3 contiguous reimburse receipts (+50, +80, +120 = +250.00) -> 1200.00
      //    tNew:  expense -30.00 -> 1170.00
      //    tSolo: isolated single reimburse receipt (+40.00) -> 1210.00
      await service.saveRecord(
        commandId: 'fund-exp-old',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('50.00'),
          assetId: fundId,
          recordTime: tOld,
          categoryId: expCat.id,
          bookId: bookId,
          remark: '地铁出行',
        ),
      );
      final batchReceiptIds = await service.addReimbursementsBatch(
        commandId: 'fund-reimb-batch',
        items: [
          (originId: orig1, amount: Money.parse('50.00')),
          (originId: orig2, amount: Money.parse('80.00')),
          (originId: orig3, amount: Money.parse('120.00')),
        ],
        assetId: fundId,
        recordTime: tBatch,
        remark: '上海差旅',
      );
      await service.saveRecord(
        commandId: 'fund-exp-new',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('30.00'),
          assetId: fundId,
          recordTime: tNew,
          categoryId: expCat.id,
          bookId: bookId,
          remark: '工作午餐',
        ),
      );
      final soloReceiptId = await service.addReimbursement(
        commandId: 'fund-reimb-solo',
        originId: origSolo,
        amount: Money.parse('40.00'),
        assetId: fundId,
        recordTime: tSolo,
        remark: '单笔餐补',
      );

      // Determine newest batch receipt ID under (record_time DESC, record_id DESC)
      final sortedBatchIds = List<String>.from(batchReceiptIds)
        ..sort((a, b) => b.compareTo(a));
      final newestBatchId = sortedBatchIds.first;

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
      await tester.tap(find.text('资产'));
      await settle();
      await tester.tap(find.text('差旅收款卡'));
      await settle();

      // Visual guards: zero overflow, zero Divider, zero expand arrows
      expect(tester.takeException(), isNull);
      expect(find.byType(Divider), findsNothing);
      expect(find.byIcon(Icons.expand_less), findsNothing);
      expect(find.byIcon(Icons.expand_less_rounded), findsNothing);
      expect(find.byIcon(Icons.expand_more), findsNothing);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);

      // Isolated single type=15 receipt stays unfolded with its normal tile key
      expect(find.byKey(Key('flow-record-$soloReceiptId')), findsOneWidget);

      // Contiguous 3-receipt batch is collapsed by default
      final collapsedKey = Key('reimb-fold-collapsed-$newestBatchId');
      final expandedKey = Key('reimb-fold-expanded-$newestBatchId');
      await tester.ensureVisible(find.byKey(collapsedKey));
      await settle();
      expect(find.byKey(collapsedKey), findsOneWidget);
      expect(find.byKey(expandedKey), findsNothing);
      for (final id in sortedBatchIds) {
        expect(find.byKey(Key('flow-record-$id')), findsNothing);
      }
      expect(
        find.descendant(
          of: find.byKey(collapsedKey),
          matching: find.text('3 笔'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(collapsedKey),
          matching: find.text('+250.00'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(collapsedKey),
          matching: find.textContaining('上海差旅'),
        ),
        findsOneWidget,
      );

      // Enable reconciliation mode -> collapsed row shows exact post-group balance 1200.00!
      await tester.tap(find.byKey(const Key('reconciliation-switch')));
      await settle();
      expect(tester.takeException(), isNull);
      expect(
        find.descendant(
          of: find.byKey(collapsedKey),
          matching: find.text('余额：1200.00'),
        ),
        findsOneWidget,
      );

      // Privacy hiding masks collapsed running balance to 余额：***
      await AppSettingsService(db).saveSettings(
        commandId: 'reimb-fold-hide-money',
        settings: AppSettings.defaults.copyWith(hideAssetMoney: true),
      );
      await settle();
      expect(
        find.descendant(
          of: find.byKey(collapsedKey),
          matching: find.text('余额：***'),
        ),
        findsOneWidget,
      );
      await AppSettingsService(db).saveSettings(
        commandId: 'reimb-fold-show-money',
        settings: AppSettings.defaults.copyWith(hideAssetMoney: false),
      );
      await settle();
      expect(
        find.descendant(
          of: find.byKey(collapsedKey),
          matching: find.text('余额：1200.00'),
        ),
        findsOneWidget,
      );

      // Tap collapsed row -> expands flat in-place with clickable header + 3 child tiles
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
          matching: find.text('收起 3 笔'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(expandedKey),
          matching: find.text('合计 +250.00'),
        ),
        findsOneWidget,
      );
      for (final id in sortedBatchIds) {
        expect(find.byKey(Key('flow-record-$id')), findsOneWidget);
      }

      // Tap a child receipt row -> navigates to record detail page (/record/:id)
      final firstChild = find.byKey(Key('flow-record-$newestBatchId'));
      await tester.ensureVisible(firstChild);
      await settle();
      await tester.tap(firstChild);
      await settle();
      expect(find.text('账单详情'), findsOneWidget);
      expect(find.byKey(const Key('detail-amount')), findsOneWidget);

      // Navigate back -> tap expanded header -> collapses back to summary row
      await tester.tap(find.byType(BackButton));
      await settle();
      await tester.ensureVisible(find.byKey(expandedKey));
      await settle();
      await tester.tap(find.byKey(expandedKey));
      await settle();
      expect(find.byKey(collapsedKey), findsOneWidget);
      expect(find.byKey(expandedKey), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );
}
