import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/features/automation/automation_providers.dart'
    show autoBillDraftCountProvider;
import 'package:tallyisle/features/budget/budget_page.dart';
import 'package:tallyisle/features/calendar/calendar_page.dart';
import 'package:tallyisle/features/common/common.dart';
import 'package:tallyisle/features/reminder/reminder_providers.dart';
import 'package:tallyisle/features/stats/annual_report_page.dart';
import 'package:tallyisle/features/stats/category_stats_page.dart';
import 'package:tallyisle/features/stats/tag_stats_page.dart';
import 'package:tallyisle/platform/notifications.dart';

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  for (var i = 0; i < 12; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 30));
  }
}

void _expectNoDropdownArrowInside(Finder triggerFinder) {
  expect(triggerFinder, findsOneWidget);
  for (final icon in const <IconData>[
    Icons.arrow_drop_down,
    Icons.arrow_drop_down_rounded,
    Icons.arrow_drop_up_rounded,
    Icons.keyboard_arrow_down,
    Icons.keyboard_arrow_down_rounded,
  ]) {
    expect(
      find.descendant(of: triggerFinder, matching: find.byIcon(icon)),
      findsNothing,
    );
  }
}

void _expectTitleFont20W600(WidgetTester tester, Finder textFinder) {
  expect(textFinder, findsOneWidget);
  final textWidget = tester.widget<Text>(textFinder);
  final style =
      textWidget.style ?? DefaultTextStyle.of(tester.element(textFinder)).style;
  expect(style.fontSize, 20.0);
  expect(style.fontWeight, FontWeight.w600);
}

void _expectCapsuleFreePeriodButton(WidgetTester tester, Finder triggerFinder) {
  expect(triggerFinder, findsOneWidget);
  expect(tester.widget(triggerFinder), isA<TallyTopBarPeriodButton>());
  final material = tester.widget<Material>(
    find.descendant(of: triggerFinder, matching: find.byType(Material)).first,
  );
  expect(material.color, Colors.transparent);
}

Future<void> _verifyYearMonthPickerOpensAndToggles(
  WidgetTester tester,
  Finder triggerFinder,
) async {
  _expectNoDropdownArrowInside(triggerFinder);

  await tester.tap(triggerFinder);
  await _settle(tester);
  expect(tester.takeException(), isNull);

  final toggleFinder = find.byKey(const Key('ym-picker-toggle-year-grid'));
  _expectNoDropdownArrowInside(toggleFinder);

  final nowYear = DateTime.now().year;
  await tester.tap(toggleFinder);
  await _settle(tester);
  expect(find.byKey(Key('ym-picker-year-$nowYear')), findsOneWidget);
  _expectNoDropdownArrowInside(toggleFinder);

  await tester.tap(toggleFinder);
  await _settle(tester);
  expect(find.byKey(const Key('ym-picker-month-1')), findsOneWidget);

  // Close dialog by picking month 1.
  await tester.tap(find.byKey(const Key('ym-picker-month-1')));
  await _settle(tester);
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  testWidgets(
    'Home & Stats top-bar book/period switchers (mobile, medium desktop, expanded desktop) and YearMonthPickerDialog have zero dropdown/chevron arrows, capsule-free period buttons, and 20sp w600 titles',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final reminderScheduler = InMemoryReminderScheduler();
      addTearDown(() async {
        await tester.runAsync(reminderScheduler.dispose);
        await tester.runAsync(db.close);
      });
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      var forceDesktop = false;
      late StateSetter setMode;

      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          StatefulBuilder(
            builder: (context, setState) {
              setMode = setState;
              return ProviderScope(
                key: ValueKey(forceDesktop),
                retry: (_, _) => null,
                overrides: [
                  databaseProvider.overrideWith((ref) async => db),
                  reminderSchedulerProvider.overrideWithValue(
                    reminderScheduler,
                  ),
                  desktopModeOverrideProvider.overrideWith(
                    (ref) => forceDesktop,
                  ),
                ],
                child: const TallyIsleApp(),
              );
            },
          ),
        );
        await _settle(tester);

        // 1. Mobile HomePage: book-picker & home-period-picker-trigger have ZERO dropdown/chevron arrows, capsule-free period button, 20sp w600 title.
        final bookPicker = find.byKey(const Key('book-picker'));
        _expectNoDropdownArrowInside(bookPicker);
        _expectTitleFont20W600(
          tester,
          find.descendant(of: bookPicker, matching: find.byType(Text)),
        );
        _expectCapsuleFreePeriodButton(
          tester,
          find.byKey(const Key('home-period-picker-trigger')),
        );
        await _verifyYearMonthPickerOpensAndToggles(
          tester,
          find.byKey(const Key('home-period-picker-trigger')),
        );

        // 2. Mobile StatsPage: stats-book-switcher & stats-period-picker-trigger have ZERO dropdown/chevron arrows, capsule-free period button, 20sp w600 title.
        await tester.tap(find.text('统计'));
        await _settle(tester);
        final statsBookSwitcher = find.byKey(const Key('stats-book-switcher'));
        _expectNoDropdownArrowInside(statsBookSwitcher);
        _expectTitleFont20W600(
          tester,
          find.descendant(of: statsBookSwitcher, matching: find.byType(Text)),
        );
        _expectCapsuleFreePeriodButton(
          tester,
          find.byKey(const Key('stats-period-picker-trigger')),
        );
        await _verifyYearMonthPickerOpensAndToggles(
          tester,
          find.byKey(const Key('stats-period-picker-trigger')),
        );
        await tester.tap(find.text('明细'));
        await _settle(tester);

        // 3. Desktop medium (_DesktopHomeBody non-expanded).
        tester.view.physicalSize = const Size(900, 700);
        setMode(() => forceDesktop = true);
        await _settle(tester);
        _expectNoDropdownArrowInside(find.byKey(const Key('book-picker')));
        _expectTitleFont20W600(
          tester,
          find.descendant(
            of: find.byKey(const Key('book-picker')),
            matching: find.byType(Text),
          ),
        );
        _expectCapsuleFreePeriodButton(
          tester,
          find.byKey(const Key('home-period-picker-trigger')),
        );
        await _verifyYearMonthPickerOpensAndToggles(
          tester,
          find.byKey(const Key('home-period-picker-trigger')),
        );

        // 4. Desktop expanded (HomePage & StatsPage).
        tester.view.physicalSize = const Size(1280, 800);
        await _settle(tester);
        _expectTitleFont20W600(
          tester,
          find.descendant(of: find.byType(AppBar), matching: find.text('账单明细')),
        );
        await _verifyYearMonthPickerOpensAndToggles(
          tester,
          find.byKey(const Key('home-period-picker-trigger')),
        );

        await tester.tap(find.byKey(const Key('nav-slot-stats')));
        await _settle(tester);
        _expectTitleFont20W600(
          tester,
          find.descendant(of: find.byType(AppBar), matching: find.text('统计总览')),
        );
        await _verifyYearMonthPickerOpensAndToggles(
          tester,
          find.byKey(const Key('stats-period-picker-trigger')),
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));
      }
    },
  );

  testWidgets(
    'Calendar, Budget, CategoryStats, TagStats, and AnnualReport switchers have no dropdown arrows and still open pickers',
    (tester) async {
      tester.view.physicalSize = const Size(420, 840);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(() async {
        await tester.runAsync(db.close);
      });

      Future<void> pumpPage(Widget page) async {
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => db),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: DesktopAdaptiveScope(
              isDesktop: false,
              child: MaterialApp(home: page),
            ),
          ),
        );
        await _settle(tester);
      }

      try {
        // 4. CalendarPage
        await pumpPage(const CalendarPage());
        await _verifyYearMonthPickerOpensAndToggles(
          tester,
          find.byKey(const Key('calendar-period-picker-trigger')),
        );

        // 5. BudgetPage
        await pumpPage(const BudgetPage());
        await _verifyYearMonthPickerOpensAndToggles(
          tester,
          find.byKey(const Key('budget-period-picker-trigger')),
        );

        // 6. CategoryStatsPage
        await pumpPage(const CategoryStatsPage());
        await _verifyYearMonthPickerOpensAndToggles(
          tester,
          find.byKey(const Key('category-stats-period-picker-trigger')),
        );

        // 7. TagRankingsPage (tag_stats_page.dart)
        await pumpPage(const TagRankingsPage());
        await tester.tap(find.byKey(const Key('tag-rankings-mode-month')));
        await _settle(tester);
        await _verifyYearMonthPickerOpensAndToggles(
          tester,
          find.byKey(const Key('tag-stats-period-picker-trigger')),
        );

        // 8. AnnualReportPage
        await pumpPage(const AnnualReportPage());
        final yearTrigger = find.byKey(
          const Key('annual-report-year-picker-trigger'),
        );
        _expectNoDropdownArrowInside(yearTrigger);
        await tester.tap(yearTrigger);
        await _settle(tester);
        expect(tester.takeException(), isNull);
        final nowYear = DateTime.now().year;
        expect(find.byKey(Key('y-picker-year-$nowYear')), findsOneWidget);
        await tester.tap(find.byKey(Key('y-picker-year-$nowYear')));
        await _settle(tester);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));
      }
    },
  );

  testWidgets(
    'HomePage places HomePendingDraftsBanner as first sliver above asset summary banner and keeps full liability amount readable on 360x800 @ 1.2x',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.2;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final reminderScheduler = InMemoryReminderScheduler();
      addTearDown(() async {
        await tester.runAsync(reminderScheduler.dispose);
        await tester.runAsync(db.close);
      });

      await tester.runAsync(() async {
        final ledger = LedgerService(db);
        await ledger.createAsset(
          commandId: 'seed-big-asset',
          name: '储蓄卡',
          initial: Money.parse('987654.32'),
        );
        await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '信用卡',
                balanceMinor: BigInt.from(-1234567),
                initMoneyMinor: BigInt.zero,
                type: AssetType.credit,
                createDate: DateTime.now().millisecondsSinceEpoch,
              ),
            );
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => db),
              reminderSchedulerProvider.overrideWithValue(reminderScheduler),
              desktopModeOverrideProvider.overrideWithValue(false),
              autoBillDraftCountProvider.overrideWithValue(3),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _settle(tester);
        expect(tester.takeException(), isNull);

        final draftBanner = find.byKey(const Key('home_pending_drafts_banner'));
        final assetBanner = find.byKey(const Key('home-asset-summary-banner'));
        expect(draftBanner, findsOneWidget);
        expect(assetBanner, findsOneWidget);
        expect(
          tester.getRect(draftBanner).top,
          lessThan(tester.getRect(assetBanner).top),
        );

        final rightSummaryText = find.descendant(
          of: assetBanner,
          matching: find.text('资产 ¥987654.32 · 负债 ¥12345.67'),
        );
        expect(rightSummaryText, findsOneWidget);
        final textWidget = tester.widget<Text>(rightSummaryText);
        expect(textWidget.overflow, isNot(TextOverflow.ellipsis));
        expect(
          find.ancestor(of: rightSummaryText, matching: find.byType(FittedBox)),
          findsWidgets,
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));
      }
    },
  );
}
