import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/budget/budget_service.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/billing_period.dart';
import 'package:tallyisle/features/budget/budget_providers.dart';
import 'package:tallyisle/features/stats/category_stats_providers.dart';
import 'package:tallyisle/features/stats/tag_stats_providers.dart';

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
    'BudgetPage auto-resets to current month/year via Home & Me->Budget, while StatsPage is decoupled from budget',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final budgetSvc = BudgetService(db);
      final now = DateTime.now();
      final curMonth = BillingPeriod.containing(now, 1);
      final prevMonth = BillingPeriod.starting(
        curMonth.year,
        curMonth.month - 1,
        1,
      );
      final curYear = BillingPeriod.containingYear(now, 1);
      final prevYear = BillingPeriod.year(curYear.year - 1, 1);

      await budgetSvc.upsertTotalBudget(
        commandId: 'seed-cur-month-budget',
        bookId: 1,
        section: curMonth.monthlySection,
        amountMinor: BigInt.from(300000), // ¥3000.00
      );
      await budgetSvc.upsertTotalBudget(
        commandId: 'seed-prev-month-budget',
        bookId: 1,
        section: prevMonth.monthlySection,
        amountMinor: BigInt.from(150000), // ¥1500.00
      );
      await budgetSvc.upsertTotalBudget(
        commandId: 'seed-cur-year-budget',
        bookId: 1,
        section: curYear.yearlySection,
        amountMinor: BigInt.from(3600000), // ¥36000.00
      );
      await budgetSvc.upsertTotalBudget(
        commandId: 'seed-prev-year-budget',
        bookId: 1,
        section: prevYear.yearlySection,
        amountMinor: BigInt.from(2400000), // ¥24000.00
      );

      late ProviderContainer container;
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: Builder(
            builder: (context) {
              container = ProviderScope.containerOf(context);
              return const TallyIsleApp();
            },
          ),
        ),
      );
      await _settle(tester);

      // 1. Open BudgetPage from Home card -> step to previous month -> pop & re-open -> resets to 本月
      expect(find.text('¥3000.00'), findsOneWidget);
      await tester.tap(find.byKey(const Key('budget_summary_card')));
      await _settle(tester);
      expect(find.byKey(const Key('budget_page')), findsOneWidget);
      expect(
        find.text('${curMonth.year} 年 ${curMonth.month} 月'),
        findsOneWidget,
      );
      expect(find.text('¥3000.00'), findsOneWidget);

      await tester.tap(find.byKey(const Key('budget_period_prev')));
      await _settle(tester);
      expect(
        find.text('${prevMonth.year} 年 ${prevMonth.month} 月'),
        findsOneWidget,
      );
      expect(find.text('¥1500.00'), findsOneWidget);

      await tester.tap(find.byType(BackButton));
      await _settle(tester);
      expect(find.text('¥3000.00'), findsOneWidget);

      // Re-open BudgetPage from Home -> auto-resets to current month (本月)
      await tester.tap(find.byKey(const Key('budget_summary_card')));
      await _settle(tester);
      expect(
        find.text('${curMonth.year} 年 ${curMonth.month} 月'),
        findsOneWidget,
      );
      expect(find.text('¥3000.00'), findsOneWidget);

      // Step to -2, pop, verify switching to Stats tab does NOT show budget or mutate budgetOffsetProvider
      await tester.tap(find.byKey(const Key('budget_period_prev')));
      await tester.tap(find.byKey(const Key('budget_period_prev')));
      await _settle(tester);
      expect(container.read(budgetOffsetProvider), -2);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      await tester.tap(find.text('统计'));
      await _settle(tester);
      expect(find.byKey(const Key('stats-budget-action')), findsNothing);
      expect(find.byKey(const Key('budget_summary_card')), findsNothing);
      expect(container.read(budgetOffsetProvider), -2);

      // 2. Open BudgetPage from "更多 → 预算管理" -> auto-resets to current month (本月)
      await tester.tap(find.text('更多'));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('me-budget')));
      await _settle(tester);
      expect(find.byKey(const Key('budget_page')), findsOneWidget);
      expect(container.read(budgetOffsetProvider), 0);
      expect(find.text('¥3000.00'), findsOneWidget);

      // 3. Switch to Yearly mode (年预算) -> step to previous year -> pop & re-open from Me -> resets to 本年
      await tester.tap(find.text('年预算'));
      await _settle(tester);
      expect(find.text('${curYear.year} 年'), findsOneWidget);
      expect(find.text('¥36000.00'), findsOneWidget);

      await tester.tap(find.byKey(const Key('budget_period_prev')));
      await _settle(tester);
      expect(find.text('${prevYear.year} 年'), findsOneWidget);
      expect(find.text('¥24000.00'), findsOneWidget);

      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      await tester.tap(find.byKey(const Key('me-budget')));
      await _settle(tester);
      expect(find.text('${curYear.year} 年'), findsOneWidget);
      expect(find.text('¥36000.00'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    },
  );

  testWidgets(
    'StatsPage interactive period & dimension sync to CategoryStatsPage & TagRankingsPage while staying isolated from subpage mutations',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final catalog = CatalogService(db);

      final cats = await (db.select(
        db.recordCategories,
      )..where((c) => c.accountBookId.equals(1))).get();
      final diningCat = cats.firstWhere((c) => c.name == '餐饮');
      final trafficCat = cats.firstWhere((c) => c.name == '交通');

      final curTagId = await catalog.createTag(
        commandId: 'seed-tag-cur',
        name: '本月通勤',
        color: '#1E88E5',
      );
      final prevTagId = await catalog.createTag(
        commandId: 'seed-tag-prev',
        name: '上月差旅',
        color: '#E53935',
      );

      final now = DateTime.now();
      final curPeriod = BillingPeriod.containing(now, 1);
      final prevPeriod = BillingPeriod.starting(
        curPeriod.year,
        curPeriod.month - 1,
        1,
      );

      await ledger.saveRecord(
        commandId: 'seed-rec-cur',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('188.00'),
          bookId: 1,
          recordTime: DateTime(
            now.year,
            now.month,
            now.day,
            12,
          ).millisecondsSinceEpoch,
          categoryId: diningCat.id,
          remark: '当月午餐',
          tagIds: [curTagId],
        ),
      );
      await ledger.saveRecord(
        commandId: 'seed-rec-prev',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('666.00'),
          bookId: 1,
          recordTime: prevPeriod.start
              .add(const Duration(days: 2, hours: 12))
              .millisecondsSinceEpoch,
          categoryId: trafficCat.id,
          remark: '上月机票',
          tagIds: [prevTagId],
        ),
      );

      late ProviderContainer container;
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: Builder(
            builder: (context) {
              container = ProviderScope.containerOf(context);
              return const TallyIsleApp();
            },
          ),
        ),
      );
      await _settle(tester);

      // 1. Open StatsPage and verify current month data (餐饮 ¥188.00 & #本月通勤)
      await tester.tap(find.text('统计'));
      await _settle(tester);
      expect(find.byKey(Key('stats-cat-row-${diningCat.id}')), findsOneWidget);
      expect(find.byKey(Key('stats-cat-row-${trafficCat.id}')), findsNothing);

      // Pick previous month via StatsPage AppBar period capsule -> updates both category & tag cards
      await tester.tap(find.byKey(const Key('stats-period-picker-trigger')));
      await _settle(tester);
      if (prevPeriod.year < curPeriod.year) {
        await tester.tap(find.byKey(const Key('ym-picker-prev-year')));
        await _settle(tester);
      }
      await tester.tap(find.byKey(Key('ym-picker-month-${prevPeriod.month}')));
      await _settle(tester);
      await tester.scrollUntilVisible(
        find.byKey(Key('stats-cat-row-${trafficCat.id}')),
        200,
        scrollable: _statsScrollable(),
      );
      await _settle(tester);
      expect(find.byKey(Key('stats-cat-row-${trafficCat.id}')), findsOneWidget);

      // Tapping category row on previous month drills directly into previous month's bills (上月机票)!
      await tester.tap(find.byKey(Key('stats-cat-row-${trafficCat.id}')));
      await _settle(tester);
      expect(find.text('包含账单明细 (1 笔)'), findsOneWidget);
      expect(find.text('上月机票'), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      await tester.scrollUntilVisible(
        find.byKey(Key('stats-tag-row-$prevTagId')),
        220,
        scrollable: _statsScrollable(),
      );
      await _settle(tester);
      expect(find.byKey(Key('stats-tag-row-$prevTagId')), findsOneWidget);

      // Open TagRankingsPage -> syncs month mode while TagRankingsPage auto-resets offset to 0!
      await tester.tap(find.byKey(const Key('stats-tag-all-rankings-btn')));
      await _settle(tester);
      expect(find.byKey(const Key('tag-rankings-page')), findsOneWidget);
      expect(
        container.read(tagRankingsPeriodModeProvider),
        TagStatsPeriodMode.month,
      );
      expect(container.read(tagRankingsOffsetProvider), 0);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('tag-rankings-period-label')))
            .data,
        formatTagStatsPeriodLabel(TagStatsPeriodMode.month, curPeriod),
      );
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      // Reset StatsPage back to current month via picker reset button
      await tester.tap(find.byKey(const Key('stats-period-picker-trigger')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('picker-reset-current-btn')));
      await _settle(tester);

      // Scroll back up to category card -> tap 完整分析 -> opens CategoryStatsPage at offset 0
      await tester.scrollUntilVisible(
        find.byKey(const Key('stats-category-full-btn')),
        -240,
        scrollable: _statsScrollable(),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('stats-category-full-btn')));
      await _settle(tester);
      expect(
        find.text('${curPeriod.year}年${curPeriod.month}月'),
        findsOneWidget,
      );

      // Step CategoryStatsPage to previous month & apply custom filter
      await tester.tap(find.byKey(const Key('period-prev-button')));
      await _settle(tester);
      container
          .read(categoryStatsFilterConfigProvider.notifier)
          .update(
            FilterConfigState(
              selectedCategoryIds: {trafficCat.id},
              includeExcludeBudget: false,
            ),
          );
      await _settle(tester);

      // Pop back -> StatsPage remains on current month (isolated from subpage mutations)!
      await tester.tap(find.byType(BackButton));
      await _settle(tester);
      expect(container.read(categoryStatsOffsetProvider), -1);
      expect(container.read(statsHubOffsetProvider), 0);
      expect(find.byKey(Key('stats-cat-row-${diningCat.id}')), findsOneWidget);
      expect(find.byKey(Key('stats-cat-row-${trafficCat.id}')), findsNothing);

      // Tapping category row drills into current month (1 笔, 当月午餐)
      await tester.scrollUntilVisible(
        find.byKey(Key('stats-cat-row-${diningCat.id}')),
        200,
        scrollable: _statsScrollable(),
      );
      await _settle(tester);
      await tester.tap(find.byKey(Key('stats-cat-row-${diningCat.id}')));
      await _settle(tester);
      expect(find.text('包含账单明细 (1 笔)'), findsOneWidget);
      expect(find.text('当月午餐'), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    },
  );

  testWidgets(
    'Desktop widescreen /stats period shortcuts ([ / ] / T) drive statsHubOffsetProvider & 360x800 @ 1.2x renders cleanly without overflow',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
      });

      final db = AppDatabase(NativeDatabase.memory());

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      late ProviderContainer container;
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: Builder(
            builder: (context) {
              container = ProviderScope.containerOf(context);
              return const TallyIsleApp();
            },
          ),
        ),
      );
      await _settle(tester);

      expect(find.byKey(const Key('desktop-sidebar')), findsOneWidget);
      await tester.tap(find.byKey(const Key('nav-slot-stats')));
      await _settle(tester);
      expect(find.byKey(const Key('stats-desktop-grid')), findsOneWidget);
      expect(container.read(statsHubOffsetProvider), 0);

      // Press `[` -> previous period on /stats
      await tester.sendKeyEvent(LogicalKeyboardKey.bracketLeft);
      await _settle(tester);
      expect(container.read(statsHubOffsetProvider), -1);
      expect(find.byKey(const Key('stats-period-reset')), findsOneWidget);

      // Press `]` twice -> offset +1
      await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight);
      await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight);
      await _settle(tester);
      expect(container.read(statsHubOffsetProvider), 1);

      // Press `T` -> resets to offset 0
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await _settle(tester);
      expect(container.read(statsHubOffsetProvider), 0);
      expect(find.byKey(const Key('stats-period-reset')), findsNothing);
      expect(tester.takeException(), isNull);

      // Narrow 360x800 @ 1.2x text scale check
      tester.view.physicalSize = const Size(360, 800);
      tester.platformDispatcher.textScaleFactorTestValue = 1.2;
      await _settle(tester);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    },
  );
}
