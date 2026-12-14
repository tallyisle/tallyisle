import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_trend.dart';
import 'package:tallyisle/domain/rules/debt_rules.dart' show LoanInfo;
import 'package:tallyisle/features/common/catalog_icons.dart';
import 'package:tallyisle/features/stats/asset_trend_page.dart';
import 'package:tallyisle/features/stats/asset_trend_providers.dart';

void main() {
  late AppDatabase db;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());

    // Update account book 1 with startDay = 5
    await db
        .into(db.accountBooks)
        .insertOnConflictUpdate(
          AccountBooksCompanion.insert(
            id: const drift.Value(1),
            name: '默认账本',
            createDate: 1700000000,
            startDay: const drift.Value(5),
          ),
        );

    // Seed currency USD
    await db
        .into(db.currencies)
        .insertOnConflictUpdate(
          CurrenciesCompanion.insert(
            code: 'USD',
            name: '美元',
            symbol: r'$',
            rateToAnchor: '0.14',
            anchorCode: 'CNY',
            enable: const drift.Value(true),
          ),
        );

    // 101: 招行储蓄卡, 1000 CNY
    await db
        .into(db.assets)
        .insert(
          AssetsCompanion.insert(
            id: const drift.Value(101),
            name: '招行储蓄卡',
            balanceMinor: BigInt.from(100000),
            initMoneyMinor: BigInt.from(50000),
            type: AssetType.normal,
            createDate: 1700000000,
          ),
        );

    // 102: 共享现金, 300 CNY
    await db
        .into(db.assets)
        .insert(
          AssetsCompanion.insert(
            id: const drift.Value(102),
            name: '现金',
            balanceMinor: BigInt.from(30000),
            initMoneyMinor: BigInt.zero,
            type: AssetType.normal,
            createDate: 1700000000,
          ),
        );

    // 103: 美元储蓄, 100 USD (@ 0.14 = 714.29 CNY)
    await db
        .into(db.assets)
        .insert(
          AssetsCompanion.insert(
            id: const drift.Value(103),
            name: '美元储蓄',
            balanceMinor: BigInt.from(10000),
            initMoneyMinor: BigInt.zero,
            type: AssetType.normal,
            currency: const drift.Value('USD'),
            createDate: 1700000000,
          ),
        );

    // 104: 招行信用卡, -200 CNY (debt)
    await db
        .into(db.assets)
        .insert(
          AssetsCompanion.insert(
            id: const drift.Value(104),
            name: '招行信用卡',
            balanceMinor: BigInt.from(-20000),
            initMoneyMinor: BigInt.zero,
            type: AssetType.credit,
            createDate: 1700000000,
          ),
        );

    // Records in 2026-03
    await db
        .into(db.records)
        .insert(
          RecordsCompanion.insert(
            recordId: 'R01',
            type: RecordType.expense,
            moneyMinor: BigInt.from(5000),
            recordTime: DateTime(2026, 3, 10).millisecondsSinceEpoch,
            assetId: const drift.Value(101),
            accountBookId: 1,
            createDate: const drift.Value(1700000000),
          ),
        );

    await db
        .into(db.records)
        .insert(
          RecordsCompanion.insert(
            recordId: 'R02',
            type: RecordType.income,
            moneyMinor: BigInt.from(20000),
            recordTime: DateTime(2026, 3, 15).millisecondsSinceEpoch,
            assetId: const drift.Value(101),
            accountBookId: 1,
            createDate: const drift.Value(1700000000),
          ),
        );

    // Record on USD account 103
    await db
        .into(db.records)
        .insert(
          RecordsCompanion.insert(
            recordId: 'R03_USD',
            type: RecordType.income,
            moneyMinor: BigInt.from(10000),
            recordTime: DateTime(2026, 3, 1).millisecondsSinceEpoch,
            assetId: const drift.Value(103),
            accountBookId: 1,
            createDate: const drift.Value(1700000000),
          ),
        );

    // Record on credit card 104
    await db
        .into(db.records)
        .insert(
          RecordsCompanion.insert(
            recordId: 'R04_CREDIT',
            type: RecordType.expense,
            moneyMinor: BigInt.from(20000),
            recordTime: DateTime(2026, 3, 5).millisecondsSinceEpoch,
            assetId: const drift.Value(104),
            accountBookId: 1,
            createDate: const drift.Value(1700000000),
          ),
        );
  });

  tearDown(() => db.close());

  Widget buildApp({int? initialAssetId}) {
    return ProviderScope(
      retry: (_, _) => null,
      overrides: [databaseProvider.overrideWith((ref) async => db)],
      child: MaterialApp(home: AssetTrendPage(initialAssetId: initialAssetId)),
    );
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 15; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
  }

  Future<void> cleanUp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('AssetTrendPage renders 3 cards', (tester) async {
    await tester.pumpWidget(buildApp());
    await settle(tester);

    // Verify AppBar title
    expect(find.text('资产趋势'), findsOneWidget);

    // Card 1: 资产状况
    expect(find.byKey(const Key('trend-card-distribution')), findsOneWidget);
    expect(find.text('资产状况'), findsOneWidget);
    expect(find.text('招行储蓄卡'), findsWidgets);

    // Card 2: 趋势图
    expect(find.byKey(const Key('trend-card-chart')), findsOneWidget);
    expect(find.text('净资产趋势'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('trend-card-chart')),
        matching: find.text('按已入账流水逆推期末余额，不含未入账分期'),
      ),
      findsOneWidget,
    );

    // Dynamic year selector does not hardcode back to 2008
    expect(find.byKey(const Key('trend-year-all')), findsOneWidget);
    expect(find.byKey(const Key('trend-year-2008')), findsNothing);

    // Scope picker uses concise labels and AssetIconAvatar for individual accounts
    await tester.tap(find.byKey(const Key('trend-filter-button')));
    await settle(tester);
    expect(find.text('全部有效资产'), findsOneWidget);
    expect(find.text('全部有效净资产 (默认)'), findsNothing);
    expect(find.text('资金账户'), findsOneWidget);
    expect(find.text('普通资金账户'), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const Key('trend-scope-picker-dialog')),
        matching: find.byType(AssetIconAvatar),
      ),
      findsWidgets,
    );
    await tester.tap(find.text('全部有效资产'));
    await settle(tester);

    // Card 3: 资产流水
    expect(find.byKey(const Key('trend-card-flow')), findsOneWidget);
    expect(find.text('资产流水'), findsOneWidget);

    await cleanUp(tester);
  });

  testWidgets(
    'AssetTrendPage methodology hint wraps cleanly at 360px narrow width without overflow',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
      });

      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.2;

      await tester.pumpWidget(buildApp());
      await settle(tester);

      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('trend-chart-methodology-hint')),
        findsOneWidget,
      );
      expect(find.text('按已入账流水逆推期末余额，不含未入账分期'), findsOneWidget);

      await cleanUp(tester);
    },
  );

  testWidgets(
    'Perspective switching: net worth, total asset, total liability',
    (tester) async {
      await tester.pumpWidget(buildApp());
      await settle(tester);

      // Default: 净资产趋势
      expect(find.text('净资产趋势'), findsOneWidget);

      // Tap 总资产
      await tester.tap(find.byKey(const Key('trend-perspective-totalAsset')));
      await settle(tester);
      expect(find.text('总资产趋势'), findsOneWidget);

      // Tap 总负债
      await tester.tap(
        find.byKey(const Key('trend-perspective-totalLiability')),
      );
      await settle(tester);
      expect(find.text('总负债趋势'), findsOneWidget);

      // Tap 净资产
      await tester.tap(find.byKey(const Key('trend-perspective-netWorth')));
      await settle(tester);
      expect(find.text('净资产趋势'), findsOneWidget);

      await cleanUp(tester);
    },
  );

  testWidgets(
    'Single credit card mode:欠款趋势 and no double negative (docs/modules/asset-trend.md R6)',
    (tester) async {
      await tester.pumpWidget(buildApp(initialAssetId: 104));
      await settle(tester);

      expect(find.text('招行信用卡 趋势'), findsOneWidget);
      expect(find.text('欠款趋势'), findsOneWidget);

      // Single-account mode hides Card 1 distribution donut & other accounts
      expect(find.byKey(const Key('trend-card-distribution')), findsNothing);
      expect(find.text('资产状况'), findsNothing);
      expect(find.text('招行储蓄卡'), findsNothing);
      expect(find.text('现金'), findsNothing);

      // Arrears should be rendered without double negative: 欠款：¥200.00
      expect(find.text('欠款：¥200.00'), findsWidgets);
      expect(find.textContaining('欠款：-¥'), findsNothing);

      await cleanUp(tester);
    },
  );

  testWidgets(
    'Foreign currency single account: switch between base and original currency',
    (tester) async {
      await tester.pumpWidget(buildApp(initialAssetId: 103));
      await settle(tester);

      expect(find.text('美元储蓄 趋势'), findsOneWidget);
      expect(find.byKey(const Key('trend-currency-switch')), findsOneWidget);

      // By default: base currency CNY ¥
      expect(find.textContaining('¥714.29'), findsWidgets);

      // Switch to original currency USD $
      await tester.tap(find.byKey(const Key('trend-currency-original')));
      await settle(tester);

      // In original currency mode: shows $100.00
      expect(find.textContaining(r'$100.00'), findsWidgets);

      // Switch back to base currency CNY ¥
      await tester.tap(find.byKey(const Key('trend-currency-base')));
      await settle(tester);
      expect(find.textContaining('¥714.29'), findsWidgets);

      await cleanUp(tester);
    },
  );

  testWidgets('Year selection: switch to 所有时间', (tester) async {
    await tester.pumpWidget(buildApp());
    await settle(tester);

    expect(find.byKey(const Key('trend-year-all')), findsOneWidget);
    await tester.tap(find.byKey(const Key('trend-year-all')));
    await settle(tester);

    // Card 3 flow list still present and responsive
    expect(find.byKey(const Key('trend-card-flow')), findsOneWidget);

    await cleanUp(tester);
  });

  testWidgets('AssetTrendOverviewCard displays summary and handles tap', (
    tester,
  ) async {
    var tapped = false;
    await tester.pumpWidget(
      ProviderScope(
        retry: (_, _) => null,
        overrides: [databaseProvider.overrideWith((ref) async => db)],
        child: MaterialApp(
          home: Scaffold(
            body: AssetTrendOverviewCard(onTap: () => tapped = true),
          ),
        ),
      ),
    );
    await settle(tester);

    expect(find.byKey(const Key('trend-overview-card')), findsOneWidget);
    expect(find.text('总净资产'), findsOneWidget);
    expect(find.textContaining('总资产'), findsOneWidget);

    await tester.tap(find.byKey(const Key('trend-overview-card')));
    await settle(tester);
    expect(tapped, true);

    await cleanUp(tester);
  });

  testWidgets(
    'Single-account mode hides Card 1 on desktop split pane, resets filter on re-entry without initialAssetId, and keeps AssetTrendOverviewCard global',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );
      addTearDown(container.dispose);

      // 1. Open single-account trend page (credit card 104) on desktop split pane
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: AssetTrendPage(initialAssetId: 104)),
        ),
      );
      await settle(tester);

      expect(
        find.byKey(const Key('asset-trend-desktop-split')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('trend-card-distribution')), findsNothing);
      expect(find.byKey(const Key('trend-card-chart')), findsOneWidget);
      expect(find.byKey(const Key('trend-card-flow')), findsOneWidget);
      expect(
        container.read(trendFilterProvider),
        const AssetTrendFilter.singleAsset(104),
      );

      // Global overview distribution stays unfiltered while trendFilterProvider is singleAsset(104)
      final globalDist = container.read(allEffectiveAssetDistributionProvider);
      expect(globalDist, isNotNull);
      expect(globalDist!.positiveItems.length, greaterThanOrEqualTo(3));

      // 2. Re-enter AssetTrendPage with initialAssetId == null (as from StatsPage):
      // filter must reset back to allEffective without leaking singleAsset(104)!
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: AssetTrendPage()),
        ),
      );
      await settle(tester);

      expect(find.text('资产趋势'), findsOneWidget);
      expect(find.byKey(const Key('trend-card-distribution')), findsOneWidget);
      expect(
        container.read(trendFilterProvider),
        const AssetTrendFilter.allEffective(),
      );

      await cleanUp(tester);
    },
  );

  testWidgets(
    'Built-in scope picker separates 借出债权 from 押金 and updates page title & Card 1 distribution',
    (tester) async {
      await db
          .into(db.assets)
          .insert(
            AssetsCompanion.insert(
              id: const drift.Value(201),
              name: '同事周转借出',
              balanceMinor: BigInt.from(60000),
              initMoneyMinor: BigInt.zero,
              type: AssetType.debt,
              subType: const drift.Value(AssetType.debtLend),
              isEffectiveAsset: const drift.Value(0),
              createDate: 1700000000,
              loanInfo: drift.Value(
                LoanInfo(startDate: 1700000000000).encode(),
              ),
            ),
          );
      await db
          .into(db.assets)
          .insert(
            AssetsCompanion.insert(
              id: const drift.Value(202),
              name: '长租公寓押金',
              balanceMinor: BigInt.from(35000),
              initMoneyMinor: BigInt.zero,
              type: AssetType.debt,
              subType: const drift.Value(AssetType.debtLend),
              isEffectiveAsset: const drift.Value(0),
              createDate: 1700000000,
              loanInfo: drift.Value(
                LoanInfo(startDate: 1700000000000, isDeposit: true).encode(),
              ),
            ),
          );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: AssetTrendPage()),
        ),
      );
      await settle(tester);

      // 1. Filter by '借出债权' -> must include '同事周转借出' and exclude '长租公寓押金'
      await tester.tap(find.byKey(const Key('trend-filter-button')));
      await settle(tester);
      await tester.tap(find.text('借出债权'));
      await settle(tester);

      expect(find.text('借出债权趋势'), findsOneWidget);
      expect(find.text('同事周转借出'), findsOneWidget);
      expect(find.text('长租公寓押金'), findsNothing);

      // 2. Filter by '押金' -> must include '长租公寓押金' and exclude '同事周转借出'
      await tester.tap(find.byKey(const Key('trend-filter-button')));
      await settle(tester);
      final depTile = find.byKey(const Key('trend-scope-category-deposit'));
      await tester.ensureVisible(depTile);
      await settle(tester);
      await tester.tap(depTile);
      await settle(tester);

      expect(find.text('押金趋势'), findsOneWidget);
      expect(find.text('长租公寓押金'), findsOneWidget);
      expect(find.text('同事周转借出'), findsNothing);

      await cleanUp(tester);
    },
  );
}
