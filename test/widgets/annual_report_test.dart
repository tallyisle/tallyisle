import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/repo/annual_report_queries.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/annual_report.dart';
import 'package:tallyisle/features/common/tally_card.dart';
import 'package:tallyisle/features/receipt/receipt_diy_providers.dart';
import 'package:tallyisle/features/stats/annual_report_page.dart';
import 'package:tallyisle/features/stats/annual_report_poster_dialog.dart';
import 'package:tallyisle/platform/files.dart';

void main() {
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
  }

  testWidgets('AnnualReportOverviewCard renders and triggers onTap callback', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(() => db.close());

    // Insert an asset and a record in the current year
    final now = DateTime.now();
    final year = now.year;

    await db
        .into(db.assets)
        .insert(
          AssetsCompanion.insert(
            id: const Value(1),
            name: '招商银行',
            balanceMinor: BigInt.from(100000),
            initMoneyMinor: BigInt.from(100000),
            type: 1,
            createDate: 1700000000000,
          ),
        );

    await db
        .into(db.records)
        .insert(
          RecordsCompanion.insert(
            recordId: 'rec-test-1',
            type: 0, // expense
            moneyMinor: BigInt.from(8800), // 88.00 CNY
            accountBookId: 1,
            assetId: const Value(1),
            recordCatId: const Value(1),
            recordTime: DateTime(year, 2, 10, 12, 0).millisecondsSinceEpoch,
          ),
        );

    var tapped = false;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [databaseProvider.overrideWith((ref) async => db)],
        child: MaterialApp(
          home: Scaffold(
            body: AnnualReportOverviewCard(
              onTap: () {
                tapped = true;
              },
            ),
          ),
        ),
      ),
    );

    await settle(tester);

    expect(
      find.byKey(const Key('annual-report-overview-card')),
      findsOneWidget,
    );
    expect(find.text('$year年度统计'), findsOneWidget);
    expect(find.text('-¥88.00'), findsNWidgets(2));
    expect(find.text('查看年度账单与报告 >'), findsOneWidget);

    await tester.tap(find.byKey(const Key('annual-report-overview-card')));
    await settle(tester);

    expect(tapped, isTrue);

    // Cleanup tree so drift stream queries cancel
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets(
    'AnnualReportPage renders bill table, toggles tabs, switches years and triggers record tap',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(() => db.close());

      // Insert asset
      await db
          .into(db.assets)
          .insert(
            AssetsCompanion.insert(
              id: const Value(10),
              name: '微信钱包',
              balanceMinor: BigInt.from(500000),
              initMoneyMinor: BigInt.from(500000),
              type: 1,
              createDate: 1700000000000,
            ),
          );

      // Insert records for 2026:
      // 1. May 15: 120.00 CNY expense (12000 minor)
      await db
          .into(db.records)
          .insert(
            RecordsCompanion.insert(
              recordId: 'rec-2026-may',
              type: 0,
              moneyMinor: BigInt.from(12000),
              accountBookId: 1,
              assetId: const Value(10),
              recordCatId: const Value(1), // 餐饮
              recordTime: DateTime(2026, 5, 15, 12, 0).millisecondsSinceEpoch,
              discountMinor: Value(BigInt.from(500)), // 5.00 CNY discount
            ),
          );

      // 2. May 20: 300.00 CNY expense (30000 minor) - will be max expense
      await db
          .into(db.records)
          .insert(
            RecordsCompanion.insert(
              recordId: 'rec-2026-max-exp',
              type: 0,
              moneyMinor: BigInt.from(30000),
              accountBookId: 1,
              assetId: const Value(10),
              recordCatId: const Value(1), // 餐饮
              recordTime: DateTime(2026, 5, 20, 18, 0).millisecondsSinceEpoch,
            ),
          );

      // 3. June 1: 500.00 CNY income (50000 minor)
      await db
          .into(db.records)
          .insert(
            RecordsCompanion.insert(
              recordId: 'rec-2026-inc',
              type: 1,
              moneyMinor: BigInt.from(50000),
              accountBookId: 1,
              assetId: const Value(10),
              recordCatId: const Value(13), // 工资
              recordTime: DateTime(2026, 6, 1, 9, 0).millisecondsSinceEpoch,
            ),
          );

      String? tappedRecordId;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(
            home: AnnualReportPage(
              initialYear: 2026,
              onRecordTap: (id) {
                tappedRecordId = id;
              },
            ),
          ),
        ),
      );

      await settle(tester);

      // 1. Default Tab: 年度账单
      expect(find.byKey(const Key('annual-report-bill-view')), findsOneWidget);
      expect(find.text('2026年'), findsOneWidget);
      expect(find.text('总结余'), findsOneWidget);
      expect(find.text('总支出'), findsOneWidget);
      expect(find.text('总收入'), findsOneWidget);

      // Total expense = 120 + 300 = 420.00
      // Total income = 500.00
      // Total balance = 80.00
      expect(find.text('¥420.00'), findsOneWidget);
      expect(find.text('¥500.00'), findsOneWidget);
      expect(find.text('¥80.00'), findsOneWidget);

      // 12 months table rows present
      expect(find.text('5月'), findsOneWidget);
      expect(find.text('6月'), findsOneWidget);
      expect(find.text('-¥420.00'), findsNWidgets(2)); // June expense & balance
      expect(find.text('+¥500.00'), findsNWidgets(2)); // June income & balance

      // Test sort toggle (1月至12月 <-> 12月至1月)
      expect(
        find.byKey(const Key('annual-report-toggle-sort-button')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('annual-report-toggle-sort-button')),
      );
      await settle(tester);
      expect(find.text('12月至1月'), findsOneWidget);

      // 2. Switch to Tab: 年度报告
      await tester.tap(find.text('年度报告'));
      await settle(tester);

      expect(
        find.byKey(const Key('annual-report-highlight-view')),
        findsOneWidget,
      );
      expect(find.text('2026 年度记账回顾'), findsOneWidget);
      expect(find.text('收支之最'), findsOneWidget);
      expect(find.text('单笔最高支出'), findsOneWidget);
      expect(find.text('-¥300.00'), findsOneWidget);
      expect(find.text('单笔最高收入'), findsOneWidget);
      expect(find.text('+¥500.00'), findsOneWidget);

      // Tap single max expense record tile
      expect(
        find.byKey(const Key('annual-report-max-expense-record-tile')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('annual-report-max-expense-record-tile')),
      );
      await settle(tester);
      expect(tappedRecordId, 'rec-2026-max-exp');

      // 3. Year switching: Previous Year -> 2025
      await tester.tap(find.byKey(const Key('annual-report-prev-year-button')));
      await settle(tester);
      expect(find.text('2025年'), findsOneWidget);

      // Next Year -> 2026
      await tester.tap(find.byKey(const Key('annual-report-next-year-button')));
      await settle(tester);
      expect(find.text('2026年'), findsOneWidget);

      // 4. Book filter toggle (unified TallyTopBarPill)
      final bookPillFinder = find.byKey(
        const Key('annual-report-book-filter-chip'),
      );
      expect(bookPillFinder, findsOneWidget);
      expect(tester.widget(bookPillFinder), isA<TallyTopBarPill>());
      expect(find.byType(FilterChip), findsNothing);
      await tester.tap(bookPillFinder);
      await settle(tester);
      expect(find.text('全部账本'), findsOneWidget);

      // Cleanup tree so drift stream queries cancel
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  test(
    'AnnualReportQueries rolls secondary category expenses up to primary category (R6)',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      // Insert primary category 500 ('餐饮美食') and child subcategory 501 ('火锅', parentCatId=500)
      await db
          .into(db.recordCategories)
          .insert(
            RecordCategoriesCompanion.insert(
              id: const Value(500),
              name: '餐饮美食',
              icon: const Value('food'),
              type: RecordDirection.expense,
              accountBookId: 1,
              parentCatId: const Value(-1),
              sort: const Value(1),
            ),
          );
      await db
          .into(db.recordCategories)
          .insert(
            RecordCategoriesCompanion.insert(
              id: const Value(501),
              name: '火锅',
              icon: const Value('hotpot'),
              type: RecordDirection.expense,
              accountBookId: 1,
              parentCatId: const Value(500),
              sort: const Value(2),
            ),
          );

      await db
          .into(db.records)
          .insert(
            RecordsCompanion.insert(
              recordId: 'rec-subcat-1',
              type: RecordType.expense,
              moneyMinor: BigInt.from(18800),
              recordTime: DateTime(2026, 4, 12, 19, 0).millisecondsSinceEpoch,
              accountBookId: 1,
              recordCatId: const Value(501),
            ),
          );

      final report = await AnnualReportQueries(
        db,
      ).watchAnnualReport(year: 2026, startDay: 1, bookId: 1).first;

      expect(report.topExpenseCategories, hasLength(1));
      expect(report.topExpenseCategories.first.categoryId, 500);
      expect(report.topExpenseCategories.first.categoryName, '餐饮美食');
      expect(report.topExpenseCategories.first.amount, BigInt.from(18800));
    },
  );

  testWidgets(
    'AnnualReportPage: year-only picker supports any year (2000..2100), shows 回本年 pill, and has zero overflow at 360x640 @ 1.2x',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
      });

      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.2;

      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(() => db.close());

      final currentYear = DateTime.now().year;
      final arbitraryEmptyYear = currentYear - 3;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: AnnualReportPage()),
        ),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('$currentYear年'), findsOneWidget);
      expect(find.byKey(const Key('annual-report-year-reset')), findsNothing);

      // Tap year title -> opens Year-Only picker supporting any year even with zero records
      await tester.tap(
        find.byKey(const Key('annual-report-year-picker-trigger')),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('y-picker-jump-current')), findsNothing);
      final targetTile = find.byKey(Key('y-picker-year-$arbitraryEmptyYear'));
      await tester.scrollUntilVisible(
        targetTile,
        -120,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.tap(targetTile);
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('$arbitraryEmptyYear年'), findsOneWidget);
      expect(find.byKey(const Key('annual-report-year-reset')), findsOneWidget);
      expect(find.text('回本年'), findsOneWidget);

      // Re-open picker while off current year -> `本年` shortcut appears and jumps back!
      await tester.tap(
        find.byKey(const Key('annual-report-year-picker-trigger')),
      );
      await settle(tester);
      expect(find.byKey(const Key('y-picker-jump-current')), findsOneWidget);
      await tester.tap(find.byKey(const Key('y-picker-jump-current')));
      await settle(tester);
      expect(find.text('$currentYear年'), findsOneWidget);
      expect(find.byKey(const Key('annual-report-year-reset')), findsNothing);

      // Step to previous year and reset via `回本年` pill
      await tester.tap(find.byKey(const Key('annual-report-prev-year-button')));
      await settle(tester);
      expect(find.byKey(const Key('annual-report-year-reset')), findsOneWidget);
      await tester.tap(find.byKey(const Key('annual-report-year-reset')));
      await settle(tester);
      expect(find.text('$currentYear年'), findsOneWidget);
      expect(find.byKey(const Key('annual-report-year-reset')), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'AnnualReportPoster: mobile 360x640 @ 1.2x zero overflow, 380dp capture width, Light/Dark toggle, saveBytes & shareBytes',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
      });

      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.2;

      final db = AppDatabase(NativeDatabase.memory());
      var dbClosed = false;
      Future<void> disposeDb() async {
        if (dbClosed) return;
        dbClosed = true;
        await tester.pumpWidget(const SizedBox());
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(db.close);
      }

      addTearDown(disposeDb);

      await db
          .into(db.assets)
          .insert(
            AssetsCompanion.insert(
              id: const Value(21),
              name: '招商储蓄卡',
              balanceMinor: BigInt.from(800000),
              initMoneyMinor: BigInt.from(800000),
              type: 1,
              createDate: 1700000000000,
            ),
          );
      await db
          .into(db.records)
          .insert(
            RecordsCompanion.insert(
              recordId: 'poster-exp-1',
              type: RecordType.expense,
              moneyMinor: BigInt.from(25600),
              discountMinor: Value(BigInt.from(1250)),
              accountBookId: 1,
              assetId: const Value(21),
              recordCatId: const Value(1), // 餐饮
              recordTime: DateTime(2026, 3, 18, 12, 30).millisecondsSinceEpoch,
            ),
          );
      await db
          .into(db.records)
          .insert(
            RecordsCompanion.insert(
              recordId: 'poster-inc-1',
              type: RecordType.income,
              moneyMinor: BigInt.from(98000),
              accountBookId: 1,
              assetId: const Value(21),
              recordCatId: const Value(13), // 工资
              recordTime: DateTime(2026, 3, 25, 9, 0).millisecondsSinceEpoch,
            ),
          );

      final fakePng = Uint8List.fromList(<int>[0x89, 0x50, 0x4E, 0x47]);
      double? capturedBoundaryWidth;
      String? savedName;
      String? savedMime;
      Uint8List? savedBytes;
      String? sharedName;
      String? sharedMime;
      String? sharedSubject;
      Uint8List? sharedBytes;

      final fileAccess = FileAccess(
        onSaveBytes: (name, bytes, mime) async {
          savedName = name;
          savedBytes = bytes;
          savedMime = mime;
        },
        onShareBytes: (name, bytes, mime, subject) async {
          sharedName = name;
          sharedBytes = bytes;
          sharedMime = mime;
          sharedSubject = subject;
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            receiptFileAccessProvider.overrideWithValue(fileAccess),
            annualPosterPngCapturerProvider.overrideWithValue((
              boundaryKey,
            ) async {
              final ro = boundaryKey.currentContext?.findRenderObject();
              expect(ro, isA<RenderRepaintBoundary>());
              capturedBoundaryWidth = (ro! as RenderRepaintBoundary).size.width;
              return fakePng;
            }),
          ],
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: MaterialApp(
              theme: ThemeData(
                colorScheme: ColorScheme.fromSeed(
                  seedColor: const Color(0xFF138EAA),
                  brightness: Brightness.light,
                ),
                useMaterial3: true,
              ),
              home: const AnnualReportPage(initialYear: 2026),
            ),
          ),
        ),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);

      final pill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('annual-report-book-filter-chip')),
      );
      expect(pill.maxWidth, 132.0);

      final exportBtn = find.byKey(
        const Key('annual-report-export-poster-button'),
      );
      expect(exportBtn, findsOneWidget);
      await tester.tap(exportBtn);
      await settle(tester);
      expect(tester.takeException(), isNull);

      expect(find.byType(AnnualReportPosterDialog), findsOneWidget);
      expect(find.byType(AnnualReportPosterCard), findsOneWidget);
      expect(find.text('2026 年度财务报告'), findsOneWidget);
      expect(find.text('2026.01.01 - 2026.12.31'), findsOneWidget);
      expect(
        find.byKey(const Key('annual-poster-brand-stamp')),
        findsOneWidget,
      );
      expect(find.text('帐屿 · TallyIsle'), findsOneWidget);
      expect(find.byType(Divider), findsNothing);

      // Default theme follows ambient Light brightness (#FAF9F5).
      BoxDecoration posterDecoration() =>
          tester
                  .widget<Container>(
                    find.byKey(const Key('annual-poster-card-root')),
                  )
                  .decoration!
              as BoxDecoration;
      expect(
        posterDecoration().color,
        AnnualReportPosterCard.lightBackgroundColor,
      );

      // Switch to Dark appearance (#121518).
      final themeToggle = find.byKey(const Key('annual-poster-theme-toggle'));
      expect(themeToggle, findsOneWidget);
      await tester.tap(
        find.descendant(of: themeToggle, matching: find.text('深色')),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        posterDecoration().color,
        AnnualReportPosterCard.darkBackgroundColor,
      );

      // Save poster PNG: captures exact 380dp logical RepaintBoundary width.
      await tester.tap(find.byKey(const Key('annual-poster-save-btn')));
      await settle(tester);
      expect(capturedBoundaryWidth, kAnnualPosterLogicalWidth);
      expect(savedName, 'tallyisle_annual_report_2026.png');
      expect(savedMime, 'image/png');
      expect(savedBytes, fakePng);
      expect(
        find.byKey(const Key('annual-poster-feedback-text')),
        findsOneWidget,
      );
      expect(
        find.text('年度长图已保存：tallyisle_annual_report_2026.png'),
        findsOneWidget,
      );

      // Share poster PNG on mobile.
      expect(find.byKey(const Key('annual-poster-share-btn')), findsOneWidget);
      await tester.tap(find.byKey(const Key('annual-poster-share-btn')));
      await settle(tester);
      expect(sharedName, 'tallyisle_annual_report_2026.png');
      expect(sharedMime, 'image/png');
      expect(sharedSubject, '帐屿 2026 年度财务报告');
      expect(sharedBytes, fakePng);
      expect(find.text('已调起系统分享'), findsOneWidget);

      await tester.tap(find.byKey(const Key('annual-poster-close-btn')));
      await settle(tester);
      expect(find.byType(AnnualReportPosterDialog), findsNothing);

      await disposeDb();
    },
  );

  testWidgets(
    'AnnualReportPoster: desktop 1280x800 @ 1.2x hides unavailable share button, supports Esc close and silent FailureCode.cancelled',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
      });

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.2;

      final db = AppDatabase(NativeDatabase.memory());
      var dbClosed = false;
      Future<void> disposeDb() async {
        if (dbClosed) return;
        dbClosed = true;
        await tester.pumpWidget(const SizedBox());
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(db.close);
      }

      addTearDown(disposeDb);

      try {
        final desktopFileAccess = FileAccess(
          onSaveBytes: (_, _, _) async {
            throw const Failure(FailureCode.cancelled, '已取消保存');
          },
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWith((ref) async => db),
              receiptFileAccessProvider.overrideWithValue(desktopFileAccess),
              annualPosterPngCapturerProvider.overrideWithValue(
                (_) async => Uint8List.fromList(<int>[1, 2, 3, 4]),
              ),
            ],
            child: DesktopAdaptiveScope(
              isDesktop: true,
              child: MaterialApp(
                theme: ThemeData(
                  colorScheme: ColorScheme.fromSeed(
                    seedColor: const Color(0xFF138EAA),
                    brightness: Brightness.dark,
                  ),
                  useMaterial3: true,
                ),
                home: const AnnualReportPage(initialYear: 2026),
              ),
            ),
          ),
        );
        await settle(tester);
        expect(tester.takeException(), isNull);

        final pill = tester.widget<TallyTopBarPill>(
          find.byKey(const Key('annual-report-book-filter-chip')),
        );
        expect(pill.maxWidth, 148.0);

        await tester.tap(
          find.byKey(const Key('annual-report-export-poster-button')),
        );
        await settle(tester);
        expect(tester.takeException(), isNull);
        expect(find.byType(AnnualReportPosterDialog), findsOneWidget);

        // Default brightness follows ambient Dark theme.
        final decoration =
            tester
                    .widget<Container>(
                      find.byKey(const Key('annual-poster-card-root')),
                    )
                    .decoration!
                as BoxDecoration;
        expect(decoration.color, AnnualReportPosterCard.darkBackgroundColor);

        // Desktop hides share button when share capability is unavailable.
        expect(find.byKey(const Key('annual-poster-save-btn')), findsOneWidget);
        expect(find.byKey(const Key('annual-poster-share-btn')), findsNothing);

        // Empty book report renders gracefully with zero fake data & hides Account/Discount card.
        expect(find.text('本年度暂无有效收支记录'), findsOneWidget);
        expect(find.text('暂无支出分类数据'), findsOneWidget);
        expect(find.text('账户与优惠'), findsNothing);

        // User cancels save -> FailureCode.cancelled handled silently (no error or fake success).
        await tester.tap(find.byKey(const Key('annual-poster-save-btn')));
        await settle(tester);
        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const Key('annual-poster-feedback-text')),
          findsNothing,
        );

        // Escape key closes the poster preview dialog cleanly.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle(tester);
        expect(find.byType(AnnualReportPosterDialog), findsNothing);

        await disposeDb();
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'AnnualReportPosterCard renders custom startDay period, empty state and desktop CJK fallback cleanly',
    (tester) async {
      final emptyCustom = AnnualReportResult.empty(year: 2026, startDay: 15);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: kAnnualPosterLogicalWidth,
                child: AnnualReportPosterCard(
                  data: emptyCustom,
                  scopeLabel: '全部账本',
                  brightness: Brightness.light,
                  seedColor: const Color(0xFF138EAA),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('2026 年度财务报告'), findsOneWidget);
      expect(find.text('全部账本'), findsOneWidget);
      expect(find.text('2026.01.15 - 2027.01.14'), findsOneWidget);
      expect(find.text('本年度暂无有效收支记录'), findsOneWidget);
      expect(find.text('帐屿 · TallyIsle'), findsOneWidget);
      expect(find.text('账户与优惠'), findsNothing);

      final stampStyle = tester
          .widget<Text>(find.byKey(const Key('annual-poster-brand-stamp')))
          .style;
      expect(stampStyle?.fontFamilyFallback, desktopCjkFontFallback);
    },
  );
}
