import 'package:drift/drift.dart' show driftRuntimeOptions;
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
import 'package:tallyisle/domain/rules/billing_period.dart';

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 30));
  }
}

Finder _statsScrollable() => find.descendant(
  of: find.byKey(const Key('stats-hub-list')),
  matching: find.byType(Scrollable),
);

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  testWidgets(
    'Stats hub decoupled from budget, Me->Budget mobile flow, interactive dimension/top-bills/category/monthly-table/account/trend navigation',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final cashAssetId = await db
          .into(db.assets)
          .insert(
            AssetsCompanion.insert(
              name: '现金',
              type: AssetType.normal,
              balanceMinor: BigInt.from(100000),
              initMoneyMinor: BigInt.from(100000),
              createDate: DateTime.now().millisecondsSinceEpoch,
            ),
          );
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester);

      // 1. Open bottom "统计" Tab: verify budget button & card are GONE, new hub cards present
      await tester.tap(find.text('统计'));
      await _settle(tester);
      expect(find.byKey(const Key('stats-hub-page')), findsOneWidget);
      expect(find.byKey(const Key('stats-sticky-control-bar')), findsOneWidget);
      // Control bar lives inside the scrollable list (no pinned 2nd-row bar)
      expect(
        find.descendant(
          of: find.byKey(const Key('stats-hub-list')),
          matching: find.byKey(const Key('stats-sticky-control-bar')),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('stats-budget-action')), findsNothing);
      expect(find.byKey(const Key('budget_summary_card')), findsNothing);
      expect(find.byKey(const Key('stats-annual-action')), findsOneWidget);
      expect(find.byKey(const Key('stats-trend-action')), findsOneWidget);
      expect(
        find.byKey(const Key('stats-overview-trend-card')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('stats-category-overview-card')),
        findsOneWidget,
      );

      // 3. Navigate to BudgetPage (/budget) from "更多 → 计划与提醒 → 预算管理"
      await tester.tap(find.text('更多'));
      await _settle(tester);
      expect(find.byKey(const Key('me-budget')), findsOneWidget);
      await tester.tap(find.byKey(const Key('me-budget')));
      await _settle(tester);
      expect(find.byKey(const Key('budget_page')), findsOneWidget);

      await tester.tap(find.byKey(const Key('set_total_budget_button')));
      await _settle(tester);
      await tester.enterText(
        find.byKey(const Key('total_budget_amount_input')),
        '2000',
      );
      await tester.tap(find.byKey(const Key('save_total_budget_button')));
      await _settle(tester);
      expect(find.text('¥2000.00'), findsOneWidget);

      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      // 4. Switch to Home ("明细") Tab: BudgetSummaryCard shows ¥2000.00
      await tester.tap(find.text('明细'));
      await _settle(tester);
      expect(find.text('¥2000.00'), findsOneWidget);

      // 5. Seed expense (餐饮 ¥120 团队聚餐) & income (工资 ¥5000 本月工资) via LedgerService
      final ledger = LedgerService(db);
      final cats = await (db.select(
        db.recordCategories,
      )..where((c) => c.accountBookId.equals(1))).get();
      final diningCat = cats.firstWhere((c) => c.name == '餐饮');
      final salaryCat = cats.firstWhere((c) => c.type == RecordType.income);
      final nowMs = DateTime.now().millisecondsSinceEpoch;

      final expId = await ledger.saveRecord(
        commandId: 'hub-seed-exp',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('120.00'),
          bookId: 1,
          recordTime: nowMs,
          categoryId: diningCat.id,
          assetId: cashAssetId,
          remark: '团队聚餐',
        ),
      );
      final incId = await ledger.saveRecord(
        commandId: 'hub-seed-inc',
        draft: RecordDraft(
          type: RecordType.income,
          money: Money.parse('5000.00'),
          bookId: 1,
          recordTime: nowMs - 1000,
          categoryId: salaryCat.id,
          assetId: cashAssetId,
          remark: '本月工资',
        ),
      );
      await _settle(tester);

      // Home budget card reflects 120.00 used, 1880.00 remaining
      expect(find.text('已用: ¥120.00'), findsOneWidget);
      expect(find.text('剩余: ¥1880.00'), findsOneWidget);

      // 6. Switch to "统计" Tab and verify interactive cards
      await tester.tap(find.text('统计'));
      await _settle(tester);
      expect(find.text('¥120.00'), findsWidgets);
      expect(find.text('¥5000.00'), findsWidgets);
      expect(find.text('支出分类排行'), findsOneWidget);

      // Scroll to top single bills card and tap the expense bill -> opens RecordDetailPage
      await tester.scrollUntilVisible(
        find.byKey(Key('stats-top-bill-$expId')),
        220,
        scrollable: _statsScrollable(),
      );
      await _settle(tester);
      expect(find.text('当期单笔支出排行'), findsOneWidget);
      expect(find.text('团队聚餐'), findsOneWidget);
      await tester.tap(find.byKey(Key('stats-top-bill-$expId')));
      await _settle(tester);
      expect(find.text('团队聚餐'), findsWidgets);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      // Scroll back up to inline control bar -> switch to 收入 dimension -> updates category & top bills
      await tester.scrollUntilVisible(
        find.byKey(const Key('stats-dim-income')),
        -220,
        scrollable: _statsScrollable(),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('stats-dim-income')));
      await _settle(tester);
      await tester.scrollUntilVisible(
        find.byKey(Key('stats-top-bill-$incId')),
        220,
        scrollable: _statsScrollable(),
      );
      await _settle(tester);
      expect(find.text('当期单笔收入排行'), findsOneWidget);
      expect(find.byKey(Key('stats-top-bill-$incId')), findsOneWidget);
      expect(find.text('本月工资'), findsOneWidget);

      // Scroll up to overview card -> tap 总支出 directly on card to switch back to 支出 dimension
      await tester.scrollUntilVisible(
        find.byKey(const Key('stats-overview-tap-expense')),
        -220,
        scrollable: _statsScrollable(),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('stats-overview-tap-expense')));
      await _settle(tester);
      expect(find.text('支出分类排行'), findsOneWidget);

      // Tap 总收入 directly on overview card -> switches to 收入, then tap 总支出 back
      await tester.tap(find.byKey(const Key('stats-overview-tap-income')));
      await _settle(tester);
      expect(find.text('收入分类排行'), findsOneWidget);
      await tester.tap(find.byKey(const Key('stats-overview-tap-expense')));
      await _settle(tester);
      expect(find.text('支出分类排行'), findsOneWidget);

      // Scroll up to category card -> tap 完整分析 -> opens /stats/category
      await tester.scrollUntilVisible(
        find.byKey(const Key('stats-category-full-btn')),
        -220,
        scrollable: _statsScrollable(),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('stats-category-full-btn')));
      await _settle(tester);
      expect(find.text('分类统计'), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      // Tap category row -> opens /stats/category/:id
      await tester.tap(find.byKey(Key('stats-cat-row-${diningCat.id}')));
      await _settle(tester);
      expect(find.text('该分类总额'), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      // Scroll to Monthly Bills card -> tap 年度报告 -> opens /stats/annual
      await tester.scrollUntilVisible(
        find.byKey(const Key('stats-monthly-annual-btn')),
        240,
        scrollable: _statsScrollable(),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('stats-monthly-annual-btn')));
      await _settle(tester);
      expect(find.text('年度统计'), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      // Scroll to Account Ranking card -> tap 现金 -> opens AssetDetailPage
      await tester.scrollUntilVisible(
        find.byKey(Key('stats-account-row-$cashAssetId')),
        240,
        scrollable: _statsScrollable(),
      );
      await _settle(tester);
      await tester.tap(find.byKey(Key('stats-account-row-$cashAssetId')));
      await _settle(tester);
      expect(find.text('现金'), findsWidgets);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      // Tap AppBar trend button -> opens /stats/trend
      await tester.tap(find.byKey(const Key('stats-trend-action')));
      await _settle(tester);
      expect(find.text('资产趋势'), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      await _settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    },
  );

  testWidgets(
    'Stats hub period switching (month/year/monthly table jump), hideAssetMoney masking, 360x800 zero-overflow & 1280x800 desktop Me->Budget embedded pane',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final settingsSvc = AppSettingsService(db);

      final assetId = await db
          .into(db.assets)
          .insert(
            AssetsCompanion.insert(
              name: '招商储蓄',
              type: AssetType.normal,
              balanceMinor: BigInt.from(888800),
              initMoneyMinor: BigInt.from(888800),
              createDate: DateTime.now().millisecondsSinceEpoch,
            ),
          );
      final cats = await (db.select(
        db.recordCategories,
      )..where((c) => c.accountBookId.equals(1))).get();
      final diningCat = cats.firstWhere((c) => c.name == '餐饮');
      final trafficCat = cats.firstWhere((c) => c.name == '交通');

      final now = DateTime.now();
      final curMonth = BillingPeriod.containing(now, 1);
      final prevMonth = BillingPeriod.starting(
        curMonth.year,
        curMonth.month - 1,
        1,
      );

      await ledger.saveRecord(
        commandId: 'hub-cur-month-rec',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('260.00'),
          bookId: 1,
          recordTime: DateTime(
            now.year,
            now.month,
            now.day,
            10,
          ).millisecondsSinceEpoch,
          categoryId: diningCat.id,
          assetId: assetId,
          remark: '当月火锅',
        ),
      );
      await ledger.saveRecord(
        commandId: 'hub-prev-month-rec',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('450.00'),
          bookId: 1,
          recordTime: prevMonth.start
              .add(const Duration(days: 2, hours: 10))
              .millisecondsSinceEpoch,
          categoryId: trafficCat.id,
          assetId: assetId,
          remark: '上月差旅',
        ),
      );

      // Start at 360x800 narrow phone viewport @ 1.2x text scale
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.2;

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester);

      await tester.tap(find.text('统计'));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('stats-period-picker-trigger')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('stats-period-label')), findsOneWidget);
      expect(find.byKey(const Key('stats-period-prev')), findsNothing);
      expect(find.byKey(const Key('stats-period-next')), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const Key('stats-annual-action')),
          matching: find.byIcon(Icons.summarize_outlined),
        ),
        findsOneWidget,
      );
      expect(find.text('${curMonth.year}年${curMonth.month}月'), findsOneWidget);
      expect(find.text('¥260.00'), findsWidgets);

      // Pick previous month via AppBar capsule -> opens month picker, switches to 上月差旅 (¥450.00) with zero overflow at 360x800 @ 1.2x
      await tester.tap(find.byKey(const Key('stats-period-picker-trigger')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      if (prevMonth.year < curMonth.year) {
        await tester.tap(find.byKey(const Key('ym-picker-prev-year')));
        await _settle(tester);
      }
      await tester.tap(find.byKey(Key('ym-picker-month-${prevMonth.month}')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.text('${prevMonth.year}年${prevMonth.month}月'),
        findsOneWidget,
      );
      expect(find.text('¥450.00'), findsWidgets);

      // Re-open picker -> reset to current month via `picker-reset-current-btn` (`回到本月`)
      await tester.tap(find.byKey(const Key('stats-period-picker-trigger')));
      await _settle(tester);
      expect(find.byKey(const Key('picker-reset-current-btn')), findsOneWidget);
      expect(find.text('回到本月'), findsOneWidget);
      await tester.tap(find.byKey(const Key('picker-reset-current-btn')));
      await _settle(tester);
      expect(find.text('${curMonth.year}年${curMonth.month}月'), findsOneWidget);
      expect(find.text('¥260.00'), findsWidgets);

      // Switch to Year mode -> shows year label; tapping current month row in monthly table jumps to month mode
      await tester.tap(find.byKey(const Key('stats-granularity-year')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('${curMonth.year}年'), findsOneWidget);

      await tester.scrollUntilVisible(
        find.byKey(Key('stats-monthly-row-${curMonth.month}')),
        220,
        scrollable: _statsScrollable(),
      );
      await _settle(tester);
      await tester.tap(find.byKey(Key('stats-monthly-row-${curMonth.month}')));
      await _settle(tester);
      expect(find.text('${curMonth.year}年${curMonth.month}月'), findsOneWidget);

      // Enable hideAssetMoney -> AssetTrendOverviewCard masks values with '***'
      await settingsSvc.saveSettings(
        commandId: 'hub-hide-money',
        settings: const AppSettings(hideAssetMoney: true),
      );
      await _settle(tester);
      await tester.scrollUntilVisible(
        find.byKey(const Key('trend-overview-card')),
        260,
        scrollable: _statsScrollable(),
      );
      await _settle(tester);
      expect(
        find.descendant(
          of: find.byKey(const Key('trend-overview-card')),
          matching: find.text('***'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('trend-overview-card')),
          matching: find.text('总资产 ***'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      // Switch to Desktop widescreen (1280x800 @ 1.0x) and verify expanded AppBar period strip
      tester.view.physicalSize = const Size(1280, 800);
      tester.platformDispatcher.textScaleFactorTestValue = 1.0;
      await _settle(tester);
      expect(find.byKey(const Key('stats-desktop-grid')), findsOneWidget);
      expect(find.byKey(const Key('budget_summary_card')), findsNothing);
      expect(find.text('统计总览'), findsOneWidget);
      expect(find.byKey(const Key('stats-period-prev')), findsOneWidget);
      expect(find.byKey(const Key('stats-period-next')), findsOneWidget);
      expect(
        find.byKey(const Key('stats-period-picker-trigger')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('stats-period-prev')));
      await _settle(tester);
      expect(find.byKey(const Key('stats-period-reset')), findsOneWidget);
      expect(find.text('回本月'), findsOneWidget);
      expect(find.text('¥450.00'), findsWidgets);
      await tester.tap(find.byKey(const Key('stats-period-reset')));
      await _settle(tester);
      expect(find.byKey(const Key('stats-period-reset')), findsNothing);
      expect(find.text('¥260.00'), findsWidgets);
      expect(tester.takeException(), isNull);

      // Desktop: /budget is pinned to left sidebar and deduplicated from MePage;
      // tapping the pinned sidebar item opens BudgetPage full-width in /workspace.
      await tester.tap(find.byKey(const Key('nav-slot-more')));
      await _settle(tester);
      expect(find.byKey(const Key('me-desktop-directory')), findsOneWidget);
      expect(find.byKey(const Key('me-budget')), findsNothing);
      expect(find.byKey(const Key('nav-pinned-/budget')), findsOneWidget);
      await tester.tap(find.byKey(const Key('nav-pinned-/budget')));
      await _settle(tester);
      expect(find.byKey(const Key('me-desktop-directory')), findsNothing);
      expect(find.byKey(const Key('budget_page')), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      await _settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    },
  );
}
