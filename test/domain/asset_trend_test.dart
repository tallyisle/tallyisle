import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/asset_trend.dart';
import 'package:tallyisle/domain/rules/currency_rates.dart';
import 'package:tallyisle/domain/rules/debt_rules.dart'
    show DepositExpenseEntry, LoanInfo;

BigInt y(num yuan) => BigInt.from((yuan * 100).round());

void main() {
  final rates = RateTable({
    'CNY': '1.0',
    'USD': '0.14', // 1 USD = 7.14285714 CNY
  });

  TrendAccount acc(
    int id,
    String name,
    num balance, {
    int type = AssetType.normal,
    int sub = -1,
    int? eff,
    int status = AssetStatus.active,
    String? currency = 'CNY',
    String? groupName,
    Object? credit,
  }) => TrendAccount(
    id: id,
    name: name,
    type: type,
    subType: sub,
    balanceMinor: y(balance),
    isEffectiveAsset: eff ?? (type == AssetType.debt ? 0 : 1),
    status: status,
    currency: currency,
    groupName: groupName,
    creditInfo: credit == null ? null : jsonEncode(credit),
  );

  group('Golden Vectors (docs/modules/asset-trend.md §4)', () {
    test(
      'docs/modules/asset-trend.md R2: Total asset vs net worth perspective口径',
      () {
        // 2026-03 Book 1 test accounts:
        final accounts = [
          acc(101, '招行储蓄卡', 1000), // +1000
          acc(102, '共享现金', 300), // +300
          acc(103, '美元储蓄', 100, currency: 'USD'), // +714.29
          acc(
            104,
            '招行信用卡',
            -200,
            type: AssetType.credit,
            credit: {
              'inst': [
                {'b': '20000', 'i': '1500', 'cb': true, 'ci': true},
                {'b': '7500', 'i': '1000', 'cb': false, 'ci': false},
              ],
            },
          ), // -200 bal, 300 uncredited inst
          acc(
            105,
            '朋友借入',
            400,
            type: AssetType.debt,
            sub: 100,
            eff: 0,
          ), // 400 debt
        ];

        // Total gross assets = 1000 + 300 + 714.29 = 2014.29
        final grossAnchor = computeTrendAnchor(
          accounts: accounts,
          rates: rates,
          filter: const AssetTrendFilter.allEffective(),
          perspective: AssetTrendPerspective.totalAsset,
        );
        expect(grossAnchor, y(2014.29));

        // Net worth with uncredited installment: 2014.29 - (200 + 400 + 300) = 1114.29
        final netWithInst = computeTrendAnchor(
          accounts: accounts,
          rates: rates,
          filter: const AssetTrendFilter.allEffective(),
          perspective: AssetTrendPerspective.netWorth,
          includeInstallment: true,
        );
        expect(netWithInst, y(1114.29));

        // Trend backward engine under net worth perspective with anchor 1114.29:
        final trend = computeAssetTrend(
          accounts: accounts,
          records: const [],
          rates: rates,
          filter: const AssetTrendFilter.allEffective(),
          perspective: AssetTrendPerspective.netWorth,
          explicitAnchorMinor: y(1114.29),
          selectedYear: 2026,
        );
        expect(trend.anchorMinor, y(1114.29));
        expect(trend.chartPoints.last.balanceMinor, y(1114.29));
      },
    );

    test(
      'docs/modules/asset-trend.md R4: Cross-boundary transfer & interest backward walk',
      () {
        final accounts = [
          acc(101, '储蓄卡', 1000),
          acc(102, '现金', 300),
          acc(103, '美元', 100, currency: 'USD'),
          acc(104, '信用卡', -200, type: AssetType.credit),
          acc(105, '借入', 400, type: AssetType.debt, sub: 100, eff: 0),
          acc(107, '理财（不计入）', 600, eff: 0), // outside S!
        ];

        // Records in 2026-03:
        // Inflow: 640 (R02 +500, R07 +140)
        // Outflow: 150 (R01 100, R03 50) + R06 (80 from 101 to 107 outside S) + R09 (15 interest expense) = 245
        // Net flow = 640 - 245 = +395
        // Backward walk from 1114.29: 1114.29 - 395 = 719.29
        final records = [
          // R02: income 500
          TrendRecord(
            id: 'R02',
            type: RecordType.income,
            moneyMinor: y(500),
            recordTime: DateTime(2026, 3, 10).millisecondsSinceEpoch,
            assetId: 101,
          ),
          // R07: 20 USD income with bm = 140 CNY
          TrendRecord(
            id: 'R07',
            type: RecordType.income,
            moneyMinor: y(20),
            recordTime: DateTime(2026, 3, 15).millisecondsSinceEpoch,
            assetId: 103,
            currency: CurrencySnapshot(
              sourceCode: 'USD',
              sourceGross: BigInt.from(2000),
              baseCode: 'CNY',
              baseAmount: BigInt.from(14000),
            ),
          ),
          // R01: expense 100 (sm 120, discount 20)
          TrendRecord(
            id: 'R01',
            type: RecordType.expense,
            moneyMinor: y(100),
            discountMinor: y(20),
            recordTime: DateTime(2026, 3, 5).millisecondsSinceEpoch,
            assetId: 101,
            currency: CurrencySnapshot(
              sourceCode: 'CNY',
              sourceGross: BigInt.from(12000),
            ),
          ),
          // R03: Book 2 expense 50 on shared account 102
          TrendRecord(
            id: 'R03',
            type: RecordType.expense,
            moneyMinor: y(50),
            recordTime: DateTime(2026, 3, 8).millisecondsSinceEpoch,
            assetId: 102,
            accountBookId: 2,
          ),
          // R06: cross-boundary transfer 80 from 101 (in S) to 107 (outside S)
          TrendRecord(
            id: 'R06',
            type: RecordType.transfer,
            moneyMinor: y(80),
            recordTime: DateTime(2026, 3, 12).millisecondsSinceEpoch,
            fromAssetId: 101,
            toAssetId: 107,
          ),
          // R09: debt interest payment 15 (type=14 or debtInterest sub=0)
          TrendRecord(
            id: 'R09',
            type: RecordType.installmentPrincipal, // type 14
            moneyMinor: y(15),
            recordTime: DateTime(2026, 3, 18).millisecondsSinceEpoch,
            assetId: 105,
          ),
          // Earlier record in 2026-01 establishing history baseline
          TrendRecord(
            id: 'R_EARLIER',
            type: RecordType.income,
            moneyMinor: y(100),
            recordTime: DateTime(2026, 1, 15).millisecondsSinceEpoch,
            assetId: 101,
          ),
        ];

        final trend = computeAssetTrend(
          accounts: accounts,
          records: records,
          rates: rates,
          filter: const AssetTrendFilter.allEffective(),
          perspective: AssetTrendPerspective.netWorth,
          explicitAnchorMinor: y(1114.29),
          selectedYear: 2026,
          referenceDate: DateTime(2026, 3, 31),
        );

        final p2026_03 = trend.chartPoints.firstWhere(
          (p) => p.yearMonth == '2026-03',
        );
        final p2026_02 = trend.chartPoints.firstWhere(
          (p) => p.yearMonth == '2026-02',
        );

        expect(p2026_03.inflowMinor, y(640));
        expect(p2026_03.outflowMinor, y(245));
        expect(p2026_03.balanceMinor, y(1114.29));

        // 2026-02 end-of-period net asset correctly backward walked to 719.29 (NOT original bug 624.29)
        expect(p2026_02.balanceMinor, y(719.29));
        expect(p2026_02.hasRecords, false);
        expect(p2026_02.isCarriedForward, true);
      },
    );

    test(
      'docs/modules/asset-trend.md R4: Deposit interest type=17 backward deduction',
      () {
        final accounts = [acc(101, '定存账户', 1000)];

        final records = [
          TrendRecord(
            id: 'R_DEPOSIT_INIT',
            type: RecordType.income,
            moneyMinor: y(940),
            recordTime: DateTime(2026, 1, 10).millisecondsSinceEpoch,
            assetId: 101,
          ),
          TrendRecord(
            id: 'R04',
            type: RecordType.depositInterest, // type 17
            moneyMinor: y(60),
            recordTime: DateTime(2026, 3, 20).millisecondsSinceEpoch,
            assetId: 101,
          ),
        ];

        final trend = computeAssetTrend(
          accounts: accounts,
          records: records,
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(101),
          explicitAnchorMinor: y(1000),
          selectedYear: 2026,
          referenceDate: DateTime(2026, 3, 31),
        );

        final p03 = trend.chartPoints.firstWhere(
          (p) => p.yearMonth == '2026-03',
        );
        final p02 = trend.chartPoints.firstWhere(
          (p) => p.yearMonth == '2026-02',
        );

        expect(p03.balanceMinor, y(1000));
        expect(p03.inflowMinor, y(60));
        // Prior month deducts the 60 deposit interest: 1000 - 60 = 940
        expect(p02.balanceMinor, y(940));
      },
    );

    test(
      'docs/modules/asset-trend.md R6: Credit card arrears without double negative',
      () {
        final accounts = [acc(104, '招行信用卡', -200, type: AssetType.credit)];

        final trend = computeAssetTrend(
          accounts: accounts,
          records: const [],
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(104),
          selectedYear: 2026,
        );

        expect(trend.isCredit, true);
        expect(trend.anchorMinor, y(-200));

        // Formatted text test:
        final textArrears = formatTrendBalance(y(-200), isCredit: true);
        expect(textArrears, '欠款：¥200.00'); // strictly NO "欠款：-¥200.00"

        final textZero = formatTrendBalance(BigInt.zero, isCredit: true);
        expect(textZero, '欠款：¥0.00');

        final textPositive = formatTrendBalance(y(150), isCredit: true);
        expect(textPositive, '溢存款：¥150.00');
      },
    );

    test(
      'docs/modules/asset-trend.md R5: Foreign currency single account symbol and value consistency',
      () {
        final accounts = [acc(103, '美元储蓄', 100, currency: 'USD')];

        // 1. Default: convert to base currency CNY
        final trendCny = computeAssetTrend(
          accounts: accounts,
          records: const [],
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(103),
          useOriginalCurrency: false,
          selectedYear: 2026,
        );
        expect(trendCny.currencySymbol, '¥');
        expect(trendCny.anchorMinor, y(714.29));
        expect(
          formatTrendBalance(
            trendCny.anchorMinor,
            isCredit: false,
            symbol: trendCny.currencySymbol,
          ),
          '余额：¥714.29',
        );

        // 2. Switched to original currency USD
        final trendUsd = computeAssetTrend(
          accounts: accounts,
          records: const [],
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(103),
          useOriginalCurrency: true,
          selectedYear: 2026,
        );
        expect(trendUsd.currencySymbol, r'$');
        expect(trendUsd.anchorMinor, y(100));
        expect(
          formatTrendBalance(
            trendUsd.anchorMinor,
            isCredit: false,
            symbol: trendUsd.currencySymbol,
          ),
          r'余额：$100.00',
        );
      },
    );

    test(
      'Historical year selection: generates full 12 months (docs/modules/asset-trend.md R4, R6)',
      () {
        final accounts = [acc(101, '储蓄卡', 500)];
        final records = [
          // One record in 2025-12
          TrendRecord(
            id: 'R2025',
            type: RecordType.income,
            moneyMinor: y(100),
            recordTime: DateTime(2025, 12, 10).millisecondsSinceEpoch,
            assetId: 101,
          ),
        ];

        final trend = computeAssetTrend(
          accounts: accounts,
          records: records,
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(101),
          explicitAnchorMinor: y(500),
          selectedYear: 2025,
        );

        expect(trend.chartPoints.length, 12);
        expect(trend.chartPoints.first.yearMonth, '2025-01');
        expect(trend.chartPoints.last.yearMonth, '2025-12');
        // Before first record (2025-01..11), balance is 0
        expect(trend.chartPoints.first.balanceMinor, BigInt.zero);
        expect(trend.chartPoints[10].balanceMinor, BigInt.zero); // 2025-11
        expect(trend.chartPoints[11].balanceMinor, y(500)); // 2025-12
        expect(trend.tableRows.length, 12);
        expect(trend.tableRows.first.yearMonth, '2025-12'); // descending
      },
    );

    test(
      '< 3 months in all-time mode: future extension padding in chartPoints and stripped in tableRows',
      () {
        final accounts = [acc(101, '储蓄卡', 500)];
        final records = [
          TrendRecord(
            id: 'R01',
            type: RecordType.income,
            moneyMinor: y(100),
            recordTime: DateTime(2026, 3, 10).millisecondsSinceEpoch,
            assetId: 101,
          ),
        ];

        final trend = computeAssetTrend(
          accounts: accounts,
          records: records,
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(101),
          explicitAnchorMinor: y(500),
          selectedYear: null, // "所有时间"
          referenceDate: DateTime(2026, 3, 31),
        );

        // chartPoints padded to 3 points: 2026-03, 2026-04, 2026-05
        expect(trend.chartPoints.length, 3);
        expect(trend.chartPoints[0].yearMonth, '2026-03');
        expect(trend.chartPoints[0].isFuturePadding, false);
        expect(trend.chartPoints[1].yearMonth, '2026-04');
        expect(trend.chartPoints[1].isFuturePadding, true);
        expect(trend.chartPoints[2].yearMonth, '2026-05');
        expect(trend.chartPoints[2].isFuturePadding, true);

        // tableRows strips future padding: only 2026-03
        expect(trend.tableRows.length, 1);
        expect(trend.tableRows[0].yearMonth, '2026-03');
      },
    );

    test(
      'Card 1: computeAssetDistribution excludes isEffectiveAsset=0 and hidden/archived accounts (docs/modules/asset-trend.md R3)',
      () {
        final accounts = [
          acc(101, '招行储蓄卡', 1000), // active, counted -> positive 1000
          acc(102, '现金', 300), // active, counted -> positive 300
          acc(
            104,
            '信用卡',
            -200,
            type: AssetType.credit,
          ), // active, counted -> liability 200
          acc(
            105,
            '朋友借入',
            400,
            type: AssetType.debt,
            sub: 100,
            eff: 0,
          ), // active, counted -> liability 400
          acc(
            106,
            '借给同事',
            250,
            type: AssetType.debt,
            sub: 99,
            eff: 1,
          ), // debt eff=1 -> NOT counted!
          acc(107, '理财（不计入）', 600, eff: 0), // eff=0 -> NOT counted!
          acc(
            108,
            '隐藏备用金',
            150,
            status: AssetStatus.hidden,
          ), // hidden -> excluded!
          acc(
            109,
            '归档备用金',
            50,
            status: AssetStatus.settled,
          ), // settled -> excluded!
        ];

        final dist = computeAssetDistribution(accounts, rates);

        // Positive total: 1000 + 300 = 1300
        expect(dist.positiveTotalMinor, y(1300));
        expect(dist.positiveItems.length, 2);
        expect(dist.positiveItems[0].name, '招行储蓄卡');
        expect(dist.positiveItems[0].amountMinor, y(1000));
        expect(dist.positiveItems[1].name, '现金');
        expect(dist.positiveItems[1].amountMinor, y(300));

        // Liability total: 200 + 400 = 600
        expect(dist.liabilityTotalMinor, y(600));
        expect(dist.liabilityItems.length, 2);
        expect(dist.liabilityItems[0].name, '朋友借入');
        expect(dist.liabilityItems[0].amountMinor, y(400));
        expect(dist.liabilityItems[1].name, '信用卡');
        expect(dist.liabilityItems[1].amountMinor, y(200));

        // 106, 107, 108, 109 are completely excluded!
        final allNames = [
          ...dist.positiveItems.map((e) => e.name),
          ...dist.liabilityItems.map((e) => e.name),
        ];
        expect(allNames.contains('借给同事'), false);
        expect(allNames.contains('理财（不计入）'), false);
        expect(allNames.contains('隐藏备用金'), false);
        expect(allNames.contains('归档备用金'), false);
      },
    );

    test(
      'Filter scope: built-in category & custom group filter active only, singleAsset includes hidden (docs/modules/asset-trend.md R3)',
      () {
        final accounts = [
          acc(101, '活期卡', 1000, groupName: '常用'),
          acc(108, '隐藏卡', 500, groupName: '常用', status: AssetStatus.hidden),
          acc(109, '归档卡', 200, groupName: '常用', status: AssetStatus.settled),
        ];

        // Custom group strictly filters active accounts
        const groupFilter = AssetTrendFilter.customGroup('常用');
        final groupMatches = accounts.where(groupFilter.matches).toList();
        expect(groupMatches.length, 1);
        expect(groupMatches.first.id, 101);

        // Single asset allows viewing hidden account
        const hiddenFilter = AssetTrendFilter.singleAsset(108);
        final hiddenMatches = accounts.where(hiddenFilter.matches).toList();
        expect(hiddenMatches.length, 1);
        expect(hiddenMatches.first.id, 108);
      },
    );

    test('Billing period startDay attribution (R4)', () {
      // Book 1 start_day = 5
      // 2026-01-03: day 3 < 5 -> belongs to 2025-12
      final k1 = getPeriodKey(
        DateTime(2026, 1, 3, 10, 0).millisecondsSinceEpoch,
        5,
      );
      expect(k1, '2025-12');

      // 2026-01-05: day 5 >= 5 -> belongs to 2026-01
      final k2 = getPeriodKey(
        DateTime(2026, 1, 5, 10, 0).millisecondsSinceEpoch,
        5,
      );
      expect(k2, '2026-01');

      // start_day = 1 (standard calendar month)
      final k3 = getPeriodKey(
        DateTime(2026, 1, 1, 10, 0).millisecondsSinceEpoch,
        1,
      );
      expect(k3, '2026-01');
    });

    test(
      'Perspective consistency: netWorth == totalAsset - totalLiability across historical backward walk & multi-currency balanceAdjust',
      () {
        // Bank 101: 1000 CNY; USD Savings 103: 100 USD (714.29 CNY); Credit 104: -200 CNY
        final accounts = [
          acc(101, '储蓄卡', 1000),
          acc(103, '美元储蓄', 100, currency: 'USD'),
          acc(104, '信用卡', -200, type: AssetType.credit),
        ];

        // In 2026-03:
        // - Swiped credit card 104 for 50 CNY expense (liability grew from 150 -> 200)
        // - Paid credit card 104 100 CNY from bank 101 (before that, 101 was 1100 and 104 was -250!)
        // - Balance adjust +10 USD (+71.43 CNY) on USD account 103
        final records = [
          TrendRecord(
            id: 'R_INIT',
            type: RecordType.income,
            moneyMinor: y(500),
            recordTime: DateTime(2026, 1, 10).millisecondsSinceEpoch,
            assetId: 101,
          ),
          TrendRecord(
            id: 'R_CC_EXP',
            type: RecordType.expense,
            moneyMinor: y(50),
            recordTime: DateTime(2026, 3, 5).millisecondsSinceEpoch,
            assetId: 104,
          ),
          TrendRecord(
            id: 'R_CC_REPAY',
            type: RecordType.transfer,
            moneyMinor: y(100),
            recordTime: DateTime(2026, 3, 10).millisecondsSinceEpoch,
            fromAssetId: 101,
            toAssetId: 104,
          ),
          TrendRecord(
            id: 'R_USD_ADJ',
            type: RecordType.balanceAdjust,
            moneyMinor: y(10), // +10 USD
            recordTime: DateTime(2026, 3, 15).millisecondsSinceEpoch,
            fromAssetId: 103,
          ),
        ];

        AssetTrendResult run(AssetTrendPerspective p) => computeAssetTrend(
          accounts: accounts,
          records: records,
          rates: rates,
          filter: const AssetTrendFilter.allEffective(),
          perspective: p,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 3, 31),
        );

        final netRes = run(AssetTrendPerspective.netWorth);
        final assetRes = run(AssetTrendPerspective.totalAsset);
        final liabRes = run(AssetTrendPerspective.totalLiability);

        // End of 2026-03: posAsset = 1000 + 714.29 = 1714.29, liab = 200, net = 1514.29
        expect(assetRes.chartPoints[2].balanceMinor, y(1714.29));
        expect(liabRes.chartPoints[2].balanceMinor, y(200));
        expect(netRes.chartPoints[2].balanceMinor, y(1514.29));

        // End of 2026-02 (before March records):
        // Bank 101 was 1000 + 100 = 1100
        // USD 103 was 714.29 - 71.43 (10 USD converted) = 642.86
        // Credit 104 was -200 + 50 (undo expense) - 100 (undo repayment) = -250 -> liab = 250!
        expect(liabRes.chartPoints[1].balanceMinor, y(250));
        expect(assetRes.chartPoints[1].balanceMinor, y(1742.86));
        expect(
          netRes.chartPoints[1].balanceMinor,
          assetRes.chartPoints[1].balanceMinor -
              liabRes.chartPoints[1].balanceMinor,
        );
      },
    );

    test(
      'docs/modules/asset-trend.md R4: Non-FX discounted expense is NOT double-discounted in backward walk',
      () {
        // Account started at 1000.00, spent 100.00 gross with 20.00 discount ->
        // net booked moneyMinor = 80.00, current balance = 920.00.
        final accounts = [acc(101, '招行卡', 920)];
        final records = [
          TrendRecord(
            id: 'R_INIT',
            type: RecordType.income,
            moneyMinor: y(1000),
            recordTime: DateTime(2026, 1, 5).millisecondsSinceEpoch,
            assetId: 101,
          ),
          TrendRecord(
            id: 'R_DISC',
            type: RecordType.expense,
            moneyMinor: y(80), // already net!
            discountMinor: y(20),
            recordTime: DateTime(2026, 2, 10).millisecondsSinceEpoch,
            assetId: 101,
          ),
        ];

        final res = computeAssetTrend(
          accounts: accounts,
          records: records,
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(101),
          selectedYear: 2026,
          referenceDate: DateTime(2026, 2, 28),
        );

        // Feb outflow must be 80.00 (NOT 60.00!), Jan balance must be 1000.00!
        expect(res.chartPoints[1].outflowMinor, y(80));
        expect(res.chartPoints[1].balanceMinor, y(920));
        expect(res.chartPoints[0].balanceMinor, y(1000));
      },
    );

    test(
      'docs/modules/asset-trend.md R4: Foreign-currency discounted expense matches effects in both original and base currency',
      () {
        // USD card started at $200.00, spent $100 gross with $20 discount ->
        // net $80.00 booked (bm = $80 / 0.14 = ¥571.43), current balance = $120.00.
        final accounts = [acc(103, '美元卡', 120, currency: 'USD')];
        final usdSnap = CurrencySnapshot(
          sourceCode: 'USD',
          sourceGross: y(100),
          assetCode: 'USD',
          assetNet: y(80),
          baseCode: 'CNY',
          baseAmount: y(571.43),
        );
        final records = [
          TrendRecord(
            id: 'R_USD_INIT',
            type: RecordType.income,
            moneyMinor: y(200),
            recordTime: DateTime(2026, 1, 5).millisecondsSinceEpoch,
            assetId: 103,
            currency: CurrencySnapshot(
              sourceCode: 'USD',
              sourceGross: y(200),
              assetCode: 'USD',
              assetNet: y(200),
              baseCode: 'CNY',
              baseAmount: y(1428.57),
            ),
          ),
          TrendRecord(
            id: 'R_USD_DISC',
            type: RecordType.expense,
            moneyMinor: y(80),
            discountMinor: y(20),
            recordTime: DateTime(2026, 2, 12).millisecondsSinceEpoch,
            assetId: 103,
            currency: usdSnap,
          ),
        ];

        final origRes = computeAssetTrend(
          accounts: accounts,
          records: records,
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(103),
          useOriginalCurrency: true,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 2, 28),
        );
        expect(origRes.chartPoints[1].outflowMinor, y(80));
        expect(origRes.chartPoints[1].balanceMinor, y(120));
        expect(origRes.chartPoints[0].balanceMinor, y(200));

        final baseRes = computeAssetTrend(
          accounts: accounts,
          records: records,
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(103),
          useOriginalCurrency: false,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 2, 28),
        );
        expect(baseRes.chartPoints[1].outflowMinor, y(571.43));
      },
    );

    test(
      'P1-3 / P2-2: Historical snapshot rate (7.20) vs live RateTable rate (7.50) across CNY->USD transfer, USD->USD discounted transfer, and custom cross-currency toAmount',
      () {
        final bookingRates = RateTable.usable([
          (code: 'USD', rateToAnchor: rateToAnchorFromPrice('7.20')),
        ]);
        final liveRates = RateTable.usable([
          (code: 'USD', rateToAnchor: rateToAnchorFromPrice('7.50')),
        ]);

        // (a) CNY -> USD transfer booked at 7.20 (¥720 -> $100), live rate moved to 7.50.
        //     Target USD account: sc != ac -> converts curr.assetNet ($100) via live rate (¥750).
        //     Source CNY account: isFromSide -> historical curr.sourceGross (¥720).
        final cnyToUsdSnap = transferSnapshot(
          source: 'CNY',
          actualOutMinor: y(720),
          target: 'USD',
          targetInMinor: y(100),
          rates: bookingRates,
          strict: true,
        )!;
        final cnyToUsdAccounts = [
          acc(201, '人民币卡', 280, currency: 'CNY'), // ¥1000 - ¥720 = ¥280
          acc(
            202,
            '美元卡',
            150,
            currency: 'USD',
          ), // $50 + $100 = $150 (¥1125 @ 7.50)
        ];
        final cnyToUsdRecords = [
          TrendRecord(
            id: 'init-cny',
            type: RecordType.income,
            moneyMinor: y(1000),
            recordTime: DateTime(2026, 1, 5).millisecondsSinceEpoch,
            assetId: 201,
          ),
          TrendRecord(
            id: 'init-usd',
            type: RecordType.income,
            moneyMinor: y(50),
            recordTime: DateTime(2026, 1, 5).millisecondsSinceEpoch,
            assetId: 202,
            currency: CurrencySnapshot(
              sourceCode: 'USD',
              sourceGross: y(50),
              assetCode: 'USD',
              assetNet: y(50),
              baseCode: 'CNY',
              baseAmount: y(360),
            ),
          ),
          TrendRecord(
            id: 'tr-cny-usd',
            type: RecordType.transfer,
            moneyMinor: y(720),
            recordTime: DateTime(2026, 2, 10).millisecondsSinceEpoch,
            fromAssetId: 201,
            toAssetId: 202,
            currency: cnyToUsdSnap,
          ),
        ];

        final usdTargetBase = computeAssetTrend(
          accounts: cnyToUsdAccounts,
          records: cnyToUsdRecords,
          rates: liveRates,
          filter: const AssetTrendFilter.singleAsset(202),
          useOriginalCurrency: false,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 2, 28),
        );
        expect(usdTargetBase.chartPoints[1].inflowMinor, y(750));
        expect(usdTargetBase.chartPoints[1].balanceMinor, y(1125));
        expect(usdTargetBase.chartPoints[0].balanceMinor, y(375));

        final usdTargetOrig = computeAssetTrend(
          accounts: cnyToUsdAccounts,
          records: cnyToUsdRecords,
          rates: liveRates,
          filter: const AssetTrendFilter.singleAsset(202),
          useOriginalCurrency: true,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 2, 28),
        );
        expect(usdTargetOrig.chartPoints[1].inflowMinor, y(100));
        expect(usdTargetOrig.chartPoints[0].balanceMinor, y(50));

        final cnySourceBase = computeAssetTrend(
          accounts: cnyToUsdAccounts,
          records: cnyToUsdRecords,
          rates: liveRates,
          filter: const AssetTrendFilter.singleAsset(201),
          useOriginalCurrency: false,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 2, 28),
        );
        expect(cnySourceBase.chartPoints[1].outflowMinor, y(720));
        expect(cnySourceBase.chartPoints[0].balanceMinor, y(1000));

        // (b) USD -> USD discounted transfer booked at 7.20 ($90 out + $10 disc = $100 in),
        //     live rate moved to 7.50.
        //     Same-currency FX transfer (sc == ac == USD) anchors both sides to historical
        //     snapshot bm (¥648 out) and bm + dbm (¥720 in), NOT live ¥675 / ¥750!
        final usdDiscSnap = transferSnapshot(
          source: 'USD',
          actualOutMinor: y(90),
          target: 'USD',
          targetInMinor: y(100),
          discountMinor: y(10),
          rates: bookingRates,
          strict: true,
        )!;
        final usdDiscAccounts = [
          acc(203, 'USD转出卡', 110, currency: 'USD'), // $200 - $90
          acc(
            204,
            'USD信用卡',
            0,
            type: AssetType.credit,
            currency: 'USD',
          ), // -$100 + $100
        ];
        final usdDiscRecords = [
          TrendRecord(
            id: 'init-203',
            type: RecordType.income,
            moneyMinor: y(200),
            recordTime: DateTime(2026, 1, 5).millisecondsSinceEpoch,
            assetId: 203,
            currency: CurrencySnapshot(
              sourceCode: 'USD',
              sourceGross: y(200),
              assetCode: 'USD',
              assetNet: y(200),
              baseCode: 'CNY',
              baseAmount: y(1440),
            ),
          ),
          TrendRecord(
            id: 'init-204',
            type: RecordType.expense,
            moneyMinor: y(100),
            recordTime: DateTime(2026, 1, 5).millisecondsSinceEpoch,
            assetId: 204,
            currency: CurrencySnapshot(
              sourceCode: 'USD',
              sourceGross: y(100),
              assetCode: 'USD',
              assetNet: y(100),
              baseCode: 'CNY',
              baseAmount: y(720),
            ),
          ),
          TrendRecord(
            id: 'tr-usd-disc',
            type: RecordType.transfer,
            moneyMinor: y(90),
            discountMinor: y(10),
            recordTime: DateTime(2026, 2, 12).millisecondsSinceEpoch,
            fromAssetId: 203,
            toAssetId: 204,
            currency: usdDiscSnap,
          ),
        ];

        final usdDiscInBase = computeAssetTrend(
          accounts: usdDiscAccounts,
          records: usdDiscRecords,
          rates: liveRates,
          filter: const AssetTrendFilter.singleAsset(204),
          useOriginalCurrency: false,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 2, 28),
        );
        expect(usdDiscInBase.chartPoints[1].inflowMinor, y(720));

        final usdDiscOutBase = computeAssetTrend(
          accounts: usdDiscAccounts,
          records: usdDiscRecords,
          rates: liveRates,
          filter: const AssetTrendFilter.singleAsset(203),
          useOriginalCurrency: false,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 2, 28),
        );
        expect(usdDiscOutBase.chartPoints[1].outflowMinor, y(648));

        // (c) Cross-currency transfer with custom toAmount: ¥720 CNY out -> custom $120 USD in,
        //     live rate 7.50. Target USD account converts custom curr.assetNet ($120 @ 7.50 = ¥900),
        //     NOT bm (¥720), and original currency view sees exact $120.
        final customToSnap = transferSnapshot(
          source: 'CNY',
          actualOutMinor: y(720),
          target: 'USD',
          targetInMinor: y(120),
          rates: bookingRates,
          strict: true,
        )!;
        final customAccounts = [
          acc(205, 'CNY汇出户', 280, currency: 'CNY'),
          acc(206, 'USD定制收款户', 120, currency: 'USD'),
        ];
        final customRecords = [
          TrendRecord(
            id: 'tr-custom-to',
            type: RecordType.transfer,
            moneyMinor: y(720),
            recordTime: DateTime(2026, 2, 18).millisecondsSinceEpoch,
            fromAssetId: 205,
            toAssetId: 206,
            currency: customToSnap,
          ),
        ];

        final customUsdBase = computeAssetTrend(
          accounts: customAccounts,
          records: customRecords,
          rates: liveRates,
          filter: const AssetTrendFilter.singleAsset(206),
          useOriginalCurrency: false,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 2, 28),
        );
        expect(customUsdBase.chartPoints[1].inflowMinor, y(900));
        expect(customUsdBase.chartPoints[1].balanceMinor, y(900));
        expect(customUsdBase.chartPoints[0].balanceMinor, BigInt.zero);

        final customUsdOrig = computeAssetTrend(
          accounts: customAccounts,
          records: customRecords,
          rates: liveRates,
          filter: const AssetTrendFilter.singleAsset(206),
          useOriginalCurrency: true,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 2, 28),
        );
        expect(customUsdOrig.chartPoints[1].inflowMinor, y(120));
        expect(customUsdOrig.chartPoints[0].balanceMinor, BigInt.zero);
      },
    );

    test(
      'deposit partial expense conversion (ded_list) deducts historical net worth in exact conversion month',
      () {
        final janMs = DateTime(2026, 1, 10).millisecondsSinceEpoch;
        final marMs = DateTime(2026, 3, 15).millisecondsSinceEpoch;
        final depLoanJson = LoanInfo(
          schemaVersion: 2,
          startDate: janMs,
          totalDebtMoneyMinor: y(5000),
          isDeposit: true,
          expenseEntries: [
            DepositExpenseEntry(
              recordId: 'dep-exp-mar',
              amountMinor: y(2000),
              timeMs: marMs,
            ),
          ],
        ).encode();
        final accounts = [
          acc(301, '招行储蓄卡', 5000, currency: 'CNY'),
          TrendAccount(
            id: 302,
            name: '租房押金',
            type: AssetType.debt,
            subType: AssetType.debtLend,
            balanceMinor: y(3000),
            isEffectiveAsset: 0,
            status: AssetStatus.active,
            loanInfo: depLoanJson,
          ),
        ];
        final records = [
          TrendRecord(
            id: 'init-bank',
            type: RecordType.income,
            moneyMinor: y(10000),
            recordTime: DateTime(2026, 1, 2).millisecondsSinceEpoch,
            assetId: 301,
          ),
          TrendRecord(
            id: 'pay-dep',
            type: RecordType.lendOut,
            moneyMinor: y(5000),
            recordTime: janMs,
            fromAssetId: 301,
            toAssetId: 302,
          ),
          TrendRecord(
            id: 'dep-exp-mar',
            type: RecordType.expense,
            moneyMinor: y(2000),
            recordTime: marMs,
            assetId: noRef,
          ),
        ];

        final netTrend = computeAssetTrend(
          accounts: accounts,
          records: records,
          rates: rates,
          filter: const AssetTrendFilter.allEffective(),
          perspective: AssetTrendPerspective.netWorth,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 4, 20),
        );
        // Jan: 10000 (bank 5000 + deposit 5000)
        // Feb: 10000 (carried forward)
        // Mar: 8000 (deposit converted 2000 -> expense)
        // Apr: 8000
        expect(netTrend.chartPoints[0].balanceMinor, y(10000));
        expect(netTrend.chartPoints[1].balanceMinor, y(10000));
        expect(netTrend.chartPoints[2].balanceMinor, y(8000));
        expect(netTrend.chartPoints[3].balanceMinor, y(8000));
      },
    );

    test(
      'backdated settleDeposit (ded_rid in Feb, settledAtMs in Apr) deducts net worth in Feb bill month',
      () {
        final janMs = DateTime(2026, 1, 10).millisecondsSinceEpoch;
        final febMs = DateTime(2026, 2, 18).millisecondsSinceEpoch;
        final aprNowMs = DateTime(2026, 4, 20).millisecondsSinceEpoch;
        final settledLoanJson = LoanInfo(
          schemaVersion: 2,
          startDate: janMs,
          totalDebtMoneyMinor: y(2000),
          manualSettled: true,
          settledSnapshotMinor: y(500),
          settledCurrencyCode: 'CNY',
          settledAtMs: aprNowMs,
          isDeposit: true,
          deductionRecordId: 'ded-feb-500',
          deductionMinor: y(500),
        ).encode();
        final accounts = [
          acc(401, '储蓄卡', 9500, currency: 'CNY'),
          TrendAccount(
            id: 402,
            name: '酒店押金',
            type: AssetType.debt,
            subType: AssetType.debtLend,
            balanceMinor: BigInt.zero,
            isEffectiveAsset: 0,
            status: AssetStatus.settled,
            loanInfo: settledLoanJson,
          ),
        ];
        final records = [
          TrendRecord(
            id: 'init-401',
            type: RecordType.income,
            moneyMinor: y(10000),
            recordTime: DateTime(2026, 1, 2).millisecondsSinceEpoch,
            assetId: 401,
          ),
          TrendRecord(
            id: 'pay-402',
            type: RecordType.lendOut,
            moneyMinor: y(2000),
            recordTime: janMs,
            fromAssetId: 401,
            toAssetId: 402,
          ),
          TrendRecord(
            id: 'ref-402',
            type: RecordType.collect,
            moneyMinor: y(1500),
            recordTime: febMs + 1,
            fromAssetId: 402,
            toAssetId: 401,
          ),
          TrendRecord(
            id: 'ded-feb-500',
            type: RecordType.expense,
            moneyMinor: y(500),
            recordTime: febMs + 2,
            assetId: noRef,
          ),
        ];

        final depTrend = computeAssetTrend(
          accounts: accounts,
          records: records,
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(402),
          selectedYear: 2026,
          referenceDate: DateTime(2026, 4, 20),
        );
        // Jan: 2000 (active deposit)
        // Feb: 0 (refund 1500 + ded_rid 500 deducted in Feb, not Apr!)
        // Mar: 0
        // Apr: 0
        expect(depTrend.chartPoints[0].balanceMinor, y(2000));
        expect(depTrend.chartPoints[1].balanceMinor, BigInt.zero);
        expect(depTrend.chartPoints[2].balanceMinor, BigInt.zero);
        expect(depTrend.chartPoints[3].balanceMinor, BigInt.zero);
      },
    );

    test(
      'AssetTrendFilterCategory separates 借出债权 (AssetType.debtLend) from 押金 (kAssetTrendDepositCategoryCode)',
      () {
        final janMs = DateTime(2026, 1, 10, 10).millisecondsSinceEpoch;
        final febMs = DateTime(2026, 2, 12, 10).millisecondsSinceEpoch;
        final activeDepositLoan = LoanInfo(
          startDate: janMs,
          isDeposit: true,
          expenseEntries: [
            DepositExpenseEntry(
              recordId: 'dep-conv-100',
              amountMinor: y(100),
              timeMs: febMs,
            ),
          ],
        ).encode();
        final settledDepositLoan = LoanInfo(
          startDate: janMs,
          isDeposit: true,
          manualSettled: true,
        ).encode();

        final lendLoan = TrendAccount(
          id: 501,
          name: '朋友周转借出',
          type: AssetType.debt,
          subType: AssetType.debtLend,
          balanceMinor: y(600),
          isEffectiveAsset: 0,
        );
        final activeDep = TrendAccount(
          id: 502,
          name: '租房押金',
          type: AssetType.debt,
          subType: AssetType.debtLend,
          balanceMinor: y(400),
          isEffectiveAsset: 0,
          loanInfo: activeDepositLoan,
        );
        final settledDep = TrendAccount(
          id: 503,
          name: '已退酒店押金',
          type: AssetType.debt,
          subType: AssetType.debtLend,
          balanceMinor: BigInt.zero,
          isEffectiveAsset: 0,
          status: AssetStatus.settled,
          loanInfo: settledDepositLoan,
        );
        final borrowLoan = TrendAccount(
          id: 504,
          name: '借入款',
          type: AssetType.debt,
          subType: AssetType.debtBorrow,
          balanceMinor: y(250),
          isEffectiveAsset: 0,
        );
        final all = [lendLoan, activeDep, settledDep, borrowLoan];

        const lendFilter = AssetTrendFilter.assetCategory(AssetType.debtLend);
        const depFilter = AssetTrendFilter.assetCategory(
          kAssetTrendDepositCategoryCode,
        );

        expect(all.where(lendFilter.matches).map((a) => a.id), [501]);
        expect(all.where(depFilter.matches).map((a) => a.id), [502]);

        final records = [
          TrendRecord(
            id: 'lend-501',
            type: RecordType.lendOut,
            moneyMinor: y(600),
            recordTime: janMs + 1,
            toAssetId: 501,
          ),
          TrendRecord(
            id: 'dep-502',
            type: RecordType.lendOut,
            moneyMinor: y(500),
            recordTime: janMs + 1,
            toAssetId: 502,
          ),
          TrendRecord(
            id: 'dep-conv-100',
            type: RecordType.expense,
            moneyMinor: y(100),
            recordTime: febMs + 2,
            assetId: noRef,
          ),
        ];

        final lendTrend = computeAssetTrend(
          accounts: all,
          records: records,
          rates: rates,
          filter: lendFilter,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 3, 1),
        );
        expect(lendTrend.anchorMinor, y(600));
        expect(lendTrend.chartPoints[0].balanceMinor, y(600));
        expect(lendTrend.chartPoints[1].balanceMinor, y(600));

        final depTrend = computeAssetTrend(
          accounts: all,
          records: records,
          rates: rates,
          filter: depFilter,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 3, 1),
        );
        expect(depTrend.anchorMinor, y(400));
        expect(
          depTrend.chartPoints[0].balanceMinor,
          y(500),
        ); // Jan before 100 conv
        expect(
          depTrend.chartPoints[1].balanceMinor,
          y(400),
        ); // Feb after 100 conv
      },
    );
  });
}
