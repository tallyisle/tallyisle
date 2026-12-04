import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/core/zip_archive.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/annual_report.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/asset_trend.dart';
import 'package:tallyisle/domain/rules/billing_period.dart';
import 'package:tallyisle/domain/rules/budget_rules.dart';
import 'package:tallyisle/domain/rules/category_stats.dart';
import 'package:tallyisle/domain/rules/cloud_sync_merge_rules.dart';
import 'package:tallyisle/domain/rules/csv_excel_codec.dart';
import 'package:tallyisle/domain/rules/data_health_rules.dart';
import 'package:tallyisle/domain/rules/debt_rules.dart';
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/domain/rules/income_expense.dart';
import 'package:tallyisle/domain/rules/installment_rules.dart';
import 'package:tallyisle/domain/rules/mcp_rules.dart';
import 'package:tallyisle/domain/rules/periodic_records.dart';
import 'package:tallyisle/domain/rules/receipt_diy_rules.dart';
import 'package:tallyisle/domain/rules/reconciliation.dart';
import 'package:tallyisle/domain/rules/reminder_rules.dart';
import 'package:tallyisle/domain/rules/tag_stats.dart';
import 'package:tallyisle/domain/rules/tally_backup.dart';

Map<String, List<Map<String, Object?>>> _seedMergeTables({
  required List<Map<String, Object?>> assets,
  List<Map<String, Object?>> records = const [],
  List<Map<String, Object?>> installments = const [],
}) {
  final map = <String, List<Map<String, Object?>>>{
    for (final t in tallyBusinessTables) t: <Map<String, Object?>>[],
  };
  map['account_book'] = <Map<String, Object?>>[
    <String, Object?>{
      'id': 1,
      'type': 1,
      'name': '默认账本',
      'cover': '',
      'sort': 1,
      'status': 0,
      'start_day': 1,
      'create_date': 1000,
      'display_way': 0,
      'extra_info': null,
    },
  ];
  map['currency'] = <Map<String, Object?>>[
    <String, Object?>{
      'code': 'CNY',
      'name': '人民币',
      'symbol': '¥',
      'type': 0,
      'rate_to_anchor': '1',
      'anchor_code': 'CNY',
      'rate_refresh_time': 0,
      'icon': '',
      'enable': true,
    },
  ];
  map['record_category'] = <Map<String, Object?>>[
    <String, Object?>{
      'id': 1,
      'name': '数码',
      'icon': 'digital',
      'type': 0,
      'sort': 1,
      'parent_cat_id': noRef,
      'color_fill': null,
      'platform_id': noRef,
      'account_book_id': 1,
      'is_hide': false,
      'extra_info': null,
    },
  ];
  map['asset'] = assets;
  map['record'] = records;
  map['installment'] = installments;
  return map;
}

Map<String, Object?> _creditCardRow({
  required int id,
  required int balanceMinor,
  required String creditInfo,
}) => <String, Object?>{
  'id': id,
  'name': '招行信用卡',
  'balance_minor': encodeMinorJson(BigInt.from(balanceMinor)),
  'type': AssetType.credit,
  'sub_type': -1,
  'create_date': 1000,
  'sort': id,
  'icon': 'credit',
  'remark': null,
  'init_money_minor': encodeMinorJson(BigInt.zero),
  'is_default': false,
  'is_effective_asset': 1,
  'used_times': 0,
  'color': null,
  'status': AssetStatus.active,
  'extra_info': null,
  'loan_info': null,
  'credit_info': creditInfo,
  'fixed_deposit_info': null,
  'group_name': null,
  'currency': 'CNY',
};

Map<String, Object?> _cashRow({
  required int id,
  required int balanceMinor,
  int status = AssetStatus.active,
}) => <String, Object?>{
  'id': id,
  'name': status == AssetStatus.hidden ? '私房钱户' : '零钱包',
  'balance_minor': encodeMinorJson(BigInt.from(balanceMinor)),
  'type': AssetType.normal,
  'sub_type': -1,
  'create_date': 1000,
  'sort': id,
  'icon': 'wallet',
  'remark': null,
  'init_money_minor': encodeMinorJson(BigInt.zero),
  'is_default': false,
  'is_effective_asset': 1,
  'used_times': 0,
  'color': null,
  'status': status,
  'extra_info': null,
  'loan_info': null,
  'credit_info': null,
  'fixed_deposit_info': null,
  'group_name': null,
  'currency': 'CNY',
};

Map<String, Object?> _recRow({
  required String id,
  int type = RecordType.expense,
  int subType = RecordDirection.none,
  required int moneyMinor,
  required int recordTime,
  int catId = 1,
  int assetId = 1,
  String? installment,
  String remark = '',
}) => <String, Object?>{
  'record_id': id,
  'type': type,
  'sub_type': subType,
  'money_minor': encodeMinorJson(BigInt.from(moneyMinor)),
  'remark': remark,
  'record_time': recordTime,
  'record_cat_id': catId,
  'asset_id': assetId,
  'from_asset_id': noRef,
  'to_asset_id': noRef,
  'account_book_id': 1,
  'period_id': noRef,
  'installment': installment,
  'images': null,
  'discount_minor': encodeMinorJson(BigInt.zero),
  'exclude_budget': false,
  'exclude_ex_in': false,
  'rel_info': null,
  'extra_info': null,
  'create_date': recordTime,
  'platform_id': noRef,
};

void main() {
  group('Red-Team Round-3 Pure Domain Golden Vectors', () {
    test(
      '[P0-02 & P1-09.6] Cloud sync 3-way merge preserves deleted installment period cursor (no resurrection) and aligns credit_info.inst with livePeriods (no Step F deadlock)',
      () {
        final startMs = DateTime(2026, 1, 10, 9).millisecondsSinceEpoch;
        String buildCreditInfo(int instRemMinor) =>
            (CreditInfo()
                  ..installments = <UncreditedInstallment>[
                    if (instRemMinor > 0)
                      UncreditedInstallment(
                        id: '1',
                        principal: BigInt.from(instRemMinor),
                        interest: BigInt.zero,
                        principalCounted: true,
                        interestCounted: false,
                      ),
                  ])
                .encode()!;

        Map<String, Object?> instRow({
          required String credited,
          required int nextPeriod,
        }) => <String, Object?>{
          'id': 1,
          'name': 'MacBook分期',
          'book_id': 1,
          'cat_id': 1,
          'asset_id': 1,
          'principal_minor': '300000',
          'periods': 3,
          'charge_way': InstallmentChargeWay.perPeriod,
          'charge_minor': '0',
          'cal_way': InstallmentCalWay.floor2,
          'remainder_in': InstallmentRemainderIn.lastPeriod,
          'start_date': startMs,
          'next_period': nextPeriod,
          'next_period_date': installmentPeriodDateMs(startMs, nextPeriod),
          'credited': credited,
          'tags': null,
          'create_time': startMs,
          'exi':
              (InstallmentExtra()
                    ..principalCounted = true
                    ..interestCounted = false)
                  .encode(),
        };

        // Scenario A: Pre-Base deletion of period 1 (livePeriods = {}, credited = "[1]", inst = 300000)
        // Concurrent unrelated bills on Device A and Device B MUST merge cleanly without Step F creditInstallmentDrift!
        final basePreDel = _seedMergeTables(
          assets: <Map<String, Object?>>[
            _creditCardRow(
              id: 1,
              balanceMinor: 0,
              creditInfo: buildCreditInfo(300000),
            ),
            _cashRow(id: 2, balanceMinor: 50000),
          ],
          installments: <Map<String, Object?>>[
            instRow(credited: '[1]', nextPeriod: 2),
          ],
        );
        final localPreDel = _seedMergeTables(
          assets: <Map<String, Object?>>[
            _creditCardRow(
              id: 1,
              balanceMinor: 0,
              creditInfo: buildCreditInfo(300000),
            ),
            _cashRow(id: 2, balanceMinor: 48000),
          ],
          installments: <Map<String, Object?>>[
            instRow(credited: '[1]', nextPeriod: 2),
          ],
          records: <Map<String, Object?>>[
            _recRow(
              id: 'loc-coffee',
              moneyMinor: 2000,
              recordTime: startMs + 5000,
              assetId: 2,
              remark: '咖啡',
            ),
          ],
        );
        final remotePreDel = _seedMergeTables(
          assets: <Map<String, Object?>>[
            _creditCardRow(
              id: 1,
              balanceMinor: 0,
              creditInfo: buildCreditInfo(300000),
            ),
            _cashRow(id: 2, balanceMinor: 47000),
          ],
          installments: <Map<String, Object?>>[
            instRow(credited: '[1]', nextPeriod: 2),
          ],
          records: <Map<String, Object?>>[
            _recRow(
              id: 'rem-lunch',
              moneyMinor: 3000,
              recordTime: startMs + 6000,
              assetId: 2,
              remark: '午餐',
            ),
          ],
        );
        final resPreDel = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: basePreDel,
            localTables: localPreDel,
          ),
          localTables: localPreDel,
          remoteTables: remotePreDel,
          nowMs: startMs + 10000,
        );
        expect(resPreDel.merged, isTrue, reason: resPreDel.abortReason);
        final mergedInstA = resPreDel.mergedTables!['installment']!.single;
        expect(mergedInstA['credited'], '[1]');
        expect(mergedInstA['next_period'], 2);
        final mergedCardA = resPreDel.mergedTables!['asset']!.firstWhere(
          (a) => a['id'] == 1,
        );
        expect(
          uncreditedInstallment(mergedCardA['credit_info'] as String?),
          BigInt.from(300000),
        );

        // Scenario B: Post-Base deletion of period 1 on Local while Remote records a coffee!
        final basePostDel = _seedMergeTables(
          assets: <Map<String, Object?>>[
            _creditCardRow(
              id: 1,
              balanceMinor: -100000,
              creditInfo: buildCreditInfo(200000),
            ),
            _cashRow(id: 2, balanceMinor: 50000),
          ],
          installments: <Map<String, Object?>>[
            instRow(credited: '[1]', nextPeriod: 2),
          ],
          records: <Map<String, Object?>>[
            _recRow(
              id: 'inst-1-p1',
              type: RecordType.installmentPrincipal,
              subType: RecordDirection.expense,
              moneyMinor: 100000,
              recordTime: startMs,
              assetId: 1,
              installment: '1-1',
            ),
          ],
        );
        final localPostDel = _seedMergeTables(
          assets: <Map<String, Object?>>[
            _creditCardRow(
              id: 1,
              balanceMinor: 0,
              creditInfo: buildCreditInfo(300000),
            ),
            _cashRow(id: 2, balanceMinor: 50000),
          ],
          installments: <Map<String, Object?>>[
            instRow(credited: '[1]', nextPeriod: 2),
          ],
        );
        final remotePostDel = _seedMergeTables(
          assets: <Map<String, Object?>>[
            _creditCardRow(
              id: 1,
              balanceMinor: -100000,
              creditInfo: buildCreditInfo(200000),
            ),
            _cashRow(id: 2, balanceMinor: 48000),
          ],
          installments: <Map<String, Object?>>[
            instRow(credited: '[1]', nextPeriod: 2),
          ],
          records: <Map<String, Object?>>[
            _recRow(
              id: 'inst-1-p1',
              type: RecordType.installmentPrincipal,
              subType: RecordDirection.expense,
              moneyMinor: 100000,
              recordTime: startMs,
              assetId: 1,
              installment: '1-1',
            ),
            _recRow(
              id: 'rem-coffee',
              moneyMinor: 2000,
              recordTime: startMs + 8000,
              assetId: 2,
              remark: '咖啡',
            ),
          ],
        );
        final resPostDel = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: basePostDel,
            localTables: localPostDel,
          ),
          localTables: localPostDel,
          remoteTables: remotePostDel,
          nowMs: startMs + 20000,
        );
        expect(resPostDel.merged, isTrue, reason: resPostDel.abortReason);
        final mergedInstB = resPostDel.mergedTables!['installment']!.single;
        // CRITICAL: period 1 MUST stay in `credited` and `next_period` MUST stay 2!
        expect(mergedInstB['credited'], '[1]');
        expect(mergedInstB['next_period'], 2);
        final mergedCardB = resPostDel.mergedTables!['asset']!.firstWhere(
          (a) => a['id'] == 1,
        );
        expect(mergedCardB['balance_minor'], encodeMinorJson(BigInt.zero));
        expect(
          uncreditedInstallment(mergedCardB['credit_info'] as String?),
          BigInt.from(300000),
        );

        // [P1-09.6] Conflict sample bills carry `touchesHiddenAsset` & `assetId` metadata:
        final hiddenLocal = _seedMergeTables(
          assets: <Map<String, Object?>>[
            _cashRow(id: 9, balanceMinor: 88800, status: AssetStatus.hidden),
          ],
          records: <Map<String, Object?>>[
            _recRow(
              id: 'secret-adj',
              type: RecordType.balanceAdjust,
              moneyMinor: 88800,
              recordTime: startMs + 9000,
              assetId: 9,
            ),
          ],
        );
        final cmp = computeSyncConflictComparison(
          localDeviceName: '本机',
          localTables: hiddenLocal,
          remoteTables: _seedMergeTables(assets: const []),
          remoteHead: null,
        );
        expect(cmp.localSampleBills.single.hasAssetMeta, isTrue);
        expect(cmp.localSampleBills.single.touchesHiddenAsset, isTrue);
        expect(cmp.localSampleBills.single.assetId, 9);
      },
    );

    test(
      '[P1-05 & P2-07.2] Reimbursable over-refund without reimbursement receipt preserves net income across all 5 statistical/budget/annual engines and ignores currency case in _linkedTotal',
      () {
        final overRefundRels = RecordRelations()
          ..refunds = BillLinks(
            children: <LinkedBill>[
              LinkedBill(
                billId: 'ref-1',
                amount: BigInt.from(12000), // $120.00
                assetCode: 'usd',
                assetAmount: BigInt.from(12000),
                baseCode: 'cny',
                baseAmount: BigInt.from(84000), // ¥840.00 (lowercase 'cny'!)
              ),
            ],
          );
        final fxSnap = CurrencySnapshot(
          sourceCode: 'USD',
          sourceGross: BigInt.from(10000),
          assetCode: 'USD',
          assetNet: BigInt.from(10000),
          baseCode: 'CNY',
          baseAmount: BigInt.from(70000), // ¥700.00
        );

        // 1. IncomeExpense (`¥700.00` reimbursable with `¥840.00` refund -> `+¥140.00` income)
        final stat = StatEntry(
          type: RecordType.reimbursable,
          moneyMinor: BigInt.from(10000),
          currency: fxSnap,
          relations: overRefundRels,
        );
        final ie = aggregateIncomeExpense([stat], target: 'CNY');
        expect(ie.income, BigInt.from(14000));
        expect(ie.incomeCount, 1);
        expect(ie.expense, BigInt.zero);

        // Boundary guards: exact full refund (net == 0) -> 0/0; partial refund (net > 0, unreimbursed) -> 0/0!
        final exactFullRel = RecordRelations()
          ..refunds = BillLinks(
            children: <LinkedBill>[
              LinkedBill(billId: 'r-eq', amount: BigInt.from(10000)),
            ],
          );
        final partialRel = RecordRelations()
          ..refunds = BillLinks(
            children: <LinkedBill>[
              LinkedBill(billId: 'r-part', amount: BigInt.from(3000)),
            ],
          );
        expect(
          aggregateIncomeExpense([
            StatEntry(
              type: RecordType.reimbursable,
              moneyMinor: BigInt.from(10000),
              relations: exactFullRel,
            ),
            StatEntry(
              type: RecordType.reimbursable,
              moneyMinor: BigInt.from(10000),
              relations: partialRel,
            ),
          ]).income,
          BigInt.zero,
        );

        // 2. CategoryStats & 3. TagStats
        final ts = DateTime(2026, 5, 10, 12).millisecondsSinceEpoch;
        final catEntry = CategoryStatEntry(
          recordId: 'reimb-over-1',
          accountBookId: 1,
          recordTime: ts,
          type: RecordType.reimbursable,
          moneyMinor: BigInt.from(10000),
          recordCatId: 10,
          currency: fxSnap,
          relations: overRefundRels,
        );
        final cats = <int, CategoryMeta>{
          10: const CategoryMeta(id: 10, name: '差旅', type: 0),
        };
        final catRes = aggregateCategoryStats(
          entries: <CategoryStatEntry>[catEntry],
          categories: cats,
          period: BillingPeriod.starting(2026, 5, 1),
          dimension: StatDimension.income,
          now: DateTime(2026, 5, 20),
        );
        expect(catRes.headerTotalMinor, BigInt.from(14000));
        expect(catRes.firstLevelRows.single.moneyMinor, BigInt.from(14000));

        final tagRes = computeTagRankings(
          entries: <CategoryStatEntry>[catEntry],
          recordTagIds: const <String, List<String>>{
            'reimb-over-1': <String>['t-trip'],
          },
          tags: const <TagStatMeta>[TagStatMeta(tagId: 't-trip', name: '出差')],
          bucket: StatBucket.income,
        );
        expect(tagRes.totalMinor, BigInt.from(14000));

        // 4. Saving Category Budget
        final savingUsage = computeCategoryBudgetUsage(
          category: const BudgetCategoryNode(id: 10, name: '差旅', type: 1),
          allCategories: const <BudgetCategoryNode>[
            BudgetCategoryNode(id: 10, name: '差旅', type: 1),
          ],
          amountMinor: BigInt.from(50000),
          budgetType: BudgetTypeCode.savingCategory,
          records: <BudgetRecordInput>[
            BudgetRecordInput(
              recordId: 'reimb-over-1',
              recordCatId: 10,
              entry: stat,
            ),
          ],
        );
        expect(savingUsage.rawUsedMinor, BigInt.from(14000));
        expect(savingUsage.billCount, 1);

        // 5. AnnualReport
        final annual = computeAnnualReport(
          year: 2026,
          startDay: 1,
          records: <AnnualRecordItem>[
            AnnualRecordItem(
              id: 'reimb-over-1',
              recordTime: ts,
              type: RecordType.reimbursable,
              moneyMinor: BigInt.from(10000),
              categoryId: 10,
              categoryName: '差旅',
              currency: fxSnap,
              relations: overRefundRels,
            ),
          ],
        );
        expect(annual.totalIncome, BigInt.from(14000));
        expect(annual.topIncomeCategories.single.amount, BigInt.from(14000));
      },
    );

    test(
      '[P1-06 & P2-06] computeAssetTrend multi-book startDay monotonicity, Mode B1 recordless fixed deposits (recon + trend), and manual debt settlement backward walk',
      () {
        final rates = RateTable({'CNY': '1.0', 'USD': '0.14'});

        // 1. [P1-06]: Shared card A (initial ¥0, +¥10,000 at 03-10 09:00 in Book 1 start_day=1,
        // -¥3,000 at 03-10 12:00 in Book 2 start_day=15, current balance +¥7,000).
        final sharedCard = TrendAccount(
          id: 1,
          name: '共享储蓄卡',
          type: AssetType.normal,
          balanceMinor: BigInt.from(700000),
          isEffectiveAsset: 1,
        );
        final multiBookRecords = <TrendRecord>[
          TrendRecord(
            id: 'b1-inc',
            type: RecordType.income,
            moneyMinor: BigInt.from(1000000),
            recordTime: DateTime(2026, 3, 10, 9).millisecondsSinceEpoch,
            assetId: 1,
            accountBookId: 1,
          ),
          TrendRecord(
            id: 'b2-exp',
            type: RecordType.expense,
            moneyMinor: BigInt.from(300000),
            recordTime: DateTime(2026, 3, 10, 12).millisecondsSinceEpoch,
            assetId: 1,
            accountBookId: 2,
          ),
        ];
        for (final activeBook in <int?>[null, 1, 2]) {
          final res = computeAssetTrend(
            accounts: <TrendAccount>[sharedCard],
            records: multiBookRecords,
            rates: rates,
            filter: const AssetTrendFilter.singleAsset(1),
            bookStartDays: const <int, int>{1: 1, 2: 15},
            activeBookId: activeBook,
            selectedYear: 2026,
            referenceDate: DateTime(2026, 3, 31),
          );
          for (final p in res.chartPoints) {
            expect(
              p.balanceMinor >= BigInt.zero,
              isTrue,
              reason:
                  'activeBook=$activeBook month=${p.yearMonth} had negative balance ${p.balanceMinor}',
            );
          }
        }

        // 2. [P2-06]: Mode B1 recordless fixed deposit (`updateAssetBalance: true, adjustRecordId: null`)
        // Jan income +¥1,000, Feb 15 recordless Mode B1 deposit +¥500, current balance ¥1,500.
        final febDepMs = DateTime(2026, 2, 15, 10).millisecondsSinceEpoch;
        final fdJson = encodeFixedDepositList(<FixedDepositItem>[
          FixedDepositItem(
            moneyMinor: BigInt.from(50000),
            fromAssetId: noRef,
            updateAssetBalance: true,
            annualRate: DecimalValue.parse('0.025'),
            depositDate: febDepMs,
            dueDate: DateTime(2027, 2, 15, 10).millisecondsSinceEpoch,
            expectedIncomeMinor: BigInt.from(1250),
            adjustRecordId: null,
          ),
        ]);
        final janIncMs = DateTime(2026, 1, 10, 9).millisecondsSinceEpoch;
        final reconMap = computeReconciliationBalances(
          currentBalance: BigInt.from(150000),
          accountId: 5,
          accountCurrency: 'CNY',
          fixedDepositInfo: fdJson,
          records: <ReconRecord>[
            ReconRecord(
              id: 'jan-inc',
              type: RecordType.income,
              moneyMinor: BigInt.from(100000),
              recordTime: janIncMs,
              assetId: 5,
            ),
          ],
        );
        // Before Feb 15 deposit existed, balance right after Jan 10 income MUST be ¥1,000.00 (not ¥1,500.00)!
        expect(reconMap['jan-inc'], BigInt.from(100000));

        final stmts = calculateFundMonthlyStatements(
          currentBalance: BigInt.from(150000),
          accountId: 5,
          accountCurrency: 'CNY',
          fixedDepositInfo: fdJson,
          records: <ReconRecord>[
            ReconRecord(
              id: 'jan-inc',
              type: RecordType.income,
              moneyMinor: BigInt.from(100000),
              recordTime: janIncMs,
              assetId: 5,
            ),
          ],
          selectedYear: 2026,
          today: DateTime(2026, 3, 20),
        );
        final stmtByMonth = <int, BigInt?>{
          for (final s in stmts) s.period.month: s.endingBalance,
        };
        expect(stmtByMonth[2], BigInt.from(150000));
        expect(stmtByMonth[1], BigInt.from(100000));

        final fdTrend = computeAssetTrend(
          accounts: <TrendAccount>[
            TrendAccount(
              id: 5,
              name: '定存宿主卡',
              type: AssetType.normal,
              balanceMinor: BigInt.from(150000),
              isEffectiveAsset: 1,
              fixedDepositInfo: fdJson,
            ),
          ],
          records: <TrendRecord>[
            TrendRecord(
              id: 'jan-inc',
              type: RecordType.income,
              moneyMinor: BigInt.from(100000),
              recordTime: janIncMs,
              assetId: 5,
            ),
          ],
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(5),
          selectedYear: 2026,
          referenceDate: DateTime(2026, 3, 20),
        );
        final fdPts = <String, BigInt>{
          for (final p in fdTrend.chartPoints) p.yearMonth: p.balanceMinor,
        };
        expect(fdPts['2026-01'], BigInt.from(100000));
        expect(fdPts['2026-02'], BigInt.from(150000));

        // 3. [P2-06]: Manually settled debtBorrow & debtLend single-asset trend
        final marSettleMs = DateTime(2026, 3, 5, 14).millisecondsSinceEpoch;
        final settledBorrow = TrendAccount(
          id: 40,
          name: '朋友借款',
          type: AssetType.debt,
          subType: AssetType.debtBorrow,
          status: AssetStatus.settled,
          balanceMinor: BigInt.zero,
          isEffectiveAsset: 0,
          loanInfo: LoanInfo(
            manualSettled: true,
            settledSnapshotMinor: BigInt.from(6000),
            settledCurrencyCode: 'CNY',
            settledAtMs: marSettleMs,
          ).encode(),
        );
        final borrowTrend = computeAssetTrend(
          accounts: <TrendAccount>[settledBorrow],
          records: <TrendRecord>[
            TrendRecord(
              id: 'b-jan',
              type: RecordType.borrowIn,
              moneyMinor: BigInt.from(10000),
              recordTime: DateTime(2026, 1, 10).millisecondsSinceEpoch,
              fromAssetId: 40,
              toAssetId: 1,
            ),
            TrendRecord(
              id: 'r-feb',
              type: RecordType.repay,
              moneyMinor: BigInt.from(4000),
              recordTime: DateTime(2026, 2, 10).millisecondsSinceEpoch,
              fromAssetId: 1,
              toAssetId: 40,
            ),
          ],
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(40),
          selectedYear: 2026,
          referenceDate: DateTime(2026, 3, 25),
        );
        final borrowPts = <String, BigInt>{
          for (final p in borrowTrend.chartPoints) p.yearMonth: p.balanceMinor,
        };
        expect(borrowPts['2026-01'], BigInt.from(10000));
        expect(borrowPts['2026-02'], BigInt.from(6000));
        expect(borrowPts['2026-03'], BigInt.zero);
      },
    );

    test(
      '[P1-09.4, P2-03, P2-04, P2-09 & .xlsx rowOffset] Periodic reminder non-active skip, JSON depth guard, negative installment tail ratios, receipt fee/refund net, and top-blank-row .xlsx image anchor',
      () {
        // 1. [P1-09.4]: Periodic reminder skips hidden/settled/missing accounts (including transfer assetId2)
        final now = DateTime(2026, 12, 12, 10, 0);
        final activeBank = DueReminderAssetInput(
          id: 1,
          name: '日常卡',
          type: AssetType.normal,
          status: AssetStatus.active,
          balanceMinor: BigInt.zero,
        );
        final hiddenVault = DueReminderAssetInput(
          id: 2,
          name: '私房钱',
          type: AssetType.normal,
          status: AssetStatus.hidden,
          balanceMinor: BigInt.from(999900),
        );
        final dueReminders = computeDueScheduledReminders(
          settings: DueReminderSettings.defaults.copyWith(
            periodicEnabled: true,
          ),
          assets: <DueReminderAssetInput>[activeBank, hiddenVault],
          records: const [],
          periodicRules: <DueReminderPeriodicInput>[
            DueReminderPeriodicInput(
              id: 101,
              recordType: RecordType.expense,
              moneyMinor: BigInt.from(88800),
              remark: '私密扣款',
              assetId: 2,
              state: PeriodState.active,
              periodType: PeriodType.monthly,
              periodTypeDate: '["15"]',
              periodStartDate: DateTime(2026, 1, 15).millisecondsSinceEpoch,
              periodEndDate: periodEndNever,
              lastAddDate: DateTime(2026, 11, 15).millisecondsSinceEpoch,
            ),
            DueReminderPeriodicInput(
              id: 102,
              recordType: RecordType.transfer,
              moneyMinor: BigInt.from(50000),
              remark: '转入私房钱',
              assetId: 1,
              assetId2: 2,
              state: PeriodState.active,
              periodType: PeriodType.monthly,
              periodTypeDate: '["15"]',
              periodStartDate: DateTime(2026, 1, 15).millisecondsSinceEpoch,
              periodEndDate: periodEndNever,
              lastAddDate: DateTime(2026, 11, 15).millisecondsSinceEpoch,
            ),
            DueReminderPeriodicInput(
              id: 103,
              recordType: RecordType.expense,
              moneyMinor: BigInt.from(3000),
              remark: '正常视频会员',
              assetId: 1,
              state: PeriodState.active,
              periodType: PeriodType.monthly,
              periodTypeDate: '["15"]',
              periodStartDate: DateTime(2026, 1, 15).millisecondsSinceEpoch,
              periodEndDate: periodEndNever,
              lastAddDate: DateTime(2026, 11, 15).millisecondsSinceEpoch,
            ),
          ],
          now: now,
        );
        expect(dueReminders, hasLength(1));
        expect(dueReminders.single.title, contains('正常视频会员'));
        expect(dueReminders.single.body, isNot(contains('888')));

        // 2. [P2-03]: JSON nesting depth guard (`<= 64` passes, `> 64` throws validation Failure, brackets in strings ignored)
        final exact64 = '${'[' * 64}0${']' * 64}';
        expect(() => validateMcpJsonNestingDepth(exact64), returnsNormally);
        final stringWithBrackets = jsonEncode(<String, Object?>{
          'remark': '[' * 300,
        });
        expect(
          () => validateMcpJsonNestingDepth(stringWithBrackets),
          returnsNormally,
        );
        final deep200 = '${'[' * 200}0${']' * 200}';
        expect(
          () => validateMcpJsonNestingDepth(deep200),
          throwsA(isA<FormatException>()),
        );

        // 3. [P2-04]: Installment negative tail remainder (+¥1.00 dining + -¥2.00 shopping -> header -¥1.00)
        // Dining MUST be 100.00% (10000 bp) and Shopping MUST be 0.00% (0 bp), NEVER -100% / +200%!
        final ts = DateTime(2026, 6, 10).millisecondsSinceEpoch;
        final cats = <int, CategoryMeta>{
          1: const CategoryMeta(id: 1, name: '餐饮', type: 0),
          2: const CategoryMeta(id: 2, name: '购物', type: 0),
        };
        final tailEntries = <CategoryStatEntry>[
          CategoryStatEntry(
            recordId: 'din-1',
            accountBookId: 1,
            recordTime: ts,
            type: RecordType.expense,
            moneyMinor: BigInt.from(100), // +¥1.00
            recordCatId: 1,
          ),
          CategoryStatEntry(
            recordId: 'inst-tail-36',
            accountBookId: 1,
            recordTime: ts + 100,
            type: RecordType.installmentPrincipal,
            subType: RecordDirection.expense,
            moneyMinor: BigInt.from(-200), // -¥2.00
            installment: '9-36',
            recordCatId: 2,
          ),
        ];
        final tailStats = aggregateCategoryStats(
          entries: tailEntries,
          categories: cats,
          period: BillingPeriod.starting(2026, 6, 1),
          dimension: StatDimension.expense,
          now: DateTime(2026, 6, 20),
        );
        expect(tailStats.headerTotalMinor, BigInt.from(-100));
        final dinRow = tailStats.firstLevelRows.singleWhere(
          (r) => r.categoryId == 1,
        );
        final shopRow = tailStats.firstLevelRows.singleWhere(
          (r) => r.categoryId == 2,
        );
        expect(dinRow.ratioBasisPoints, 10000);
        expect(shopRow.ratioBasisPoints, 0);

        final tailTagRank = computeTagRankings(
          entries: tailEntries,
          recordTagIds: const <String, List<String>>{
            'din-1': <String>['t-din'],
            'inst-tail-36': <String>['t-shop'],
          },
          tags: const <TagStatMeta>[
            TagStatMeta(tagId: 't-din', name: '吃喝'),
            TagStatMeta(tagId: 't-shop', name: '分期尾差'),
          ],
          bucket: StatBucket.expense,
        );
        expect(
          tailTagRank.items
              .singleWhere((i) => i.tagId == 't-din')
              .ratioBasisPoints,
          10000,
        );
        expect(
          tailTagRank.items
              .singleWhere((i) => i.tagId == 't-shop')
              .ratioBasisPoints,
          0,
        );
        // Positive ranked bills with negative installment tail (`4.00 + 2.00 - 3.00 = 3.00` header)
        // measure against positive sum (`6.00`), never summing >100%!
        final posPlusTailStats = aggregateCategoryStats(
          entries: <CategoryStatEntry>[
            CategoryStatEntry(
              recordId: 'pos-4',
              accountBookId: 1,
              recordTime: ts,
              type: RecordType.expense,
              moneyMinor: BigInt.from(400),
              recordCatId: 1,
            ),
            CategoryStatEntry(
              recordId: 'pos-2',
              accountBookId: 1,
              recordTime: ts + 1,
              type: RecordType.expense,
              moneyMinor: BigInt.from(200),
              recordCatId: 1,
            ),
            CategoryStatEntry(
              recordId: 'neg-tail-3',
              accountBookId: 1,
              recordTime: ts + 2,
              type: RecordType.expense,
              moneyMinor: BigInt.from(-300),
              recordCatId: 2,
              installment: '9-36',
            ),
          ],
          categories: cats,
          period: BillingPeriod.starting(2026, 6, 1),
          dimension: StatDimension.expense,
          now: DateTime(2026, 6, 20),
        );
        final topRanked = rankTopPeriodBills(
          posPlusTailStats.bills,
          headerTotalMinor: posPlusTailStats.headerTotalMinor,
        );
        expect(topRanked[0].ratioBasisPoints, 6667);
        expect(topRanked[1].ratioBasisPoints, 3333);

        // 4. [P2-09]: Receipt view model includes transfer fee (`type = 12`) & refund/reimburse net
        final trReceipt = buildReceiptViewModel(
          recordId: 'tr-fee-1',
          type: RecordType.transfer,
          subType: RecordDirection.none,
          moneyMinor: BigInt.from(50000),
          recordTimeMs: ts,
          bookName: '日常账本',
          categoryLabel: '',
          accountLabel: '储蓄卡 → 美元卡',
          currencyCode: 'CNY',
          targetCurrencyCode: 'USD',
          extra: RecordExtra()
            ..currency = CurrencySnapshot(
              sourceCode: 'CNY',
              sourceGross: BigInt.from(50000),
              assetCode: 'USD',
              assetNet: BigInt.from(7000),
            ),
          transferFeeMinor: BigInt.from(200),
          transferFeeCurrencyCode: 'USD',
          transferFeeFromTarget: true,
        );
        expect(
          trReceipt.lines.any(
            (l) => l.label == '手续费' && l.value == 'USD 2.00（转入方承担）',
          ),
          isTrue,
        );

        final reimbReceipt = buildReceiptViewModel(
          recordId: 'reimb-net-1',
          type: RecordType.reimbursable,
          subType: RecordDirection.none,
          moneyMinor: BigInt.from(20000), // ¥200.00
          recordTimeMs: ts,
          bookName: '日常账本',
          categoryLabel: '办公',
          accountLabel: '招行卡',
          currencyCode: 'CNY',
          relations: RecordRelations()
            ..refunds = BillLinks(
              children: <LinkedBill>[
                LinkedBill(billId: 'rf1', amount: BigInt.from(3000)),
              ],
            )
            ..reimbursements = BillLinks(
              children: <LinkedBill>[
                LinkedBill(billId: 'rb1', amount: BigInt.from(12000)),
              ],
            ),
        );
        expect(
          reimbReceipt.lines.any(
            (l) => l.label == '已退款' && l.value == 'CNY 30.00',
          ),
          isTrue,
        );
        expect(
          reimbReceipt.lines.any(
            (l) => l.label == '已报销' && l.value == 'CNY 120.00',
          ),
          isTrue,
        );
        expect(
          reimbReceipt.lines.any(
            (l) => l.label == '实付净额' && l.value == 'CNY 50.00',
          ),
          isTrue,
        );
        // Cross-currency bill ($100 USD -> ¥710 CNY) with legacy `LinkedBill` (`assetCode == null`,
        // `amount = 35500` in account currency CNY) MUST settle in `CNY`, NEVER `USD 355.00`!
        final fxLegacyRefundReceipt = buildReceiptViewModel(
          recordId: 'fx-legacy-rf',
          type: RecordType.expense,
          subType: RecordDirection.none,
          moneyMinor: BigInt.from(71000),
          recordTimeMs: ts,
          bookName: '日常账本',
          categoryLabel: '购物',
          accountLabel: '人民币卡',
          currencyCode: 'CNY',
          extra: RecordExtra()
            ..currency = CurrencySnapshot(
              sourceCode: 'USD',
              sourceGross: BigInt.from(10000),
              assetCode: 'CNY',
              assetNet: BigInt.from(71000),
              baseCode: 'CNY',
              baseAmount: BigInt.from(71000),
            ),
          relations: RecordRelations()
            ..refunds = BillLinks(
              children: <LinkedBill>[
                LinkedBill(billId: 'rf-legacy-cny', amount: BigInt.from(35500)),
              ],
            ),
        );
        expect(
          fxLegacyRefundReceipt.lines.any(
            (l) => l.label == '已退款' && l.value == 'CNY 355.00',
          ),
          isTrue,
        );
        expect(
          fxLegacyRefundReceipt.lines.any(
            (l) => l.label == '实付净额' && l.value == 'CNY 355.00',
          ),
          isTrue,
        );
        expect(
          fxLegacyRefundReceipt.lines.any((l) => l.value.contains('USD 355')),
          isFalse,
        );

        // 5. `.xlsx` top blank rows (`minRow = 4`, `rowOffset = 3`) align inline drawing `<xdr:row>` anchors!
        final fakePng = Uint8List.fromList(<int>[
          0x89,
          0x50,
          0x4E,
          0x47,
          0x0D,
          0x0A,
          0x1A,
          0x0A,
          0x00,
          0x00,
          0x00,
          0x00,
        ]);
        final xlsxBytes = ZipArchive.encode(<ZipEntry>[
          ZipEntry(
            name: 'xl/workbook.xml',
            bytes: Uint8List.fromList(
              utf8.encode(
                '<?xml version="1.0" encoding="UTF-8"?>'
                '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
                'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
                '<sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets>'
                '</workbook>',
              ),
            ),
          ),
          ZipEntry(
            name: 'xl/_rels/workbook.xml.rels',
            bytes: Uint8List.fromList(
              utf8.encode(
                '<?xml version="1.0" encoding="UTF-8"?>'
                '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
                '</Relationships>',
              ),
            ),
          ),
          ZipEntry(
            name: 'xl/worksheets/sheet1.xml',
            bytes: Uint8List.fromList(
              utf8.encode(
                '<?xml version="1.0" encoding="UTF-8"?>'
                '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
                'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
                '<sheetData>'
                '<row r="4"><c r="A4" t="inlineStr"><is><t>日期</t></is></c><c r="B4" t="inlineStr"><is><t>金额</t></is></c></row>'
                '<row r="5"><c r="A5" t="inlineStr"><is><t>2026-03-01</t></is></c><c r="B5" t="inlineStr"><is><t>10.00</t></is></c></row>'
                '<row r="6"><c r="A6" t="inlineStr"><is><t>2026-03-02</t></is></c><c r="B6" t="inlineStr"><is><t>20.00</t></is></c></row>'
                '</sheetData>'
                '<drawing r:id="rIdDraw1"/>'
                '</worksheet>',
              ),
            ),
          ),
          ZipEntry(
            name: 'xl/worksheets/_rels/sheet1.xml.rels',
            bytes: Uint8List.fromList(
              utf8.encode(
                '<?xml version="1.0" encoding="UTF-8"?>'
                '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                '<Relationship Id="rIdDraw1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing" Target="../drawings/drawing1.xml"/>'
                '</Relationships>',
              ),
            ),
          ),
          ZipEntry(
            name: 'xl/drawings/drawing1.xml',
            bytes: Uint8List.fromList(
              utf8.encode(
                '<?xml version="1.0" encoding="UTF-8"?>'
                '<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" '
                'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" '
                'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
                '<xdr:twoCellAnchor>'
                '<xdr:from><xdr:col>2</xdr:col><xdr:row>5</xdr:row></xdr:from>'
                '<xdr:pic><xdr:blipFill><a:blip r:embed="rIdImg1"/></xdr:blipFill></xdr:pic>'
                '</xdr:twoCellAnchor>'
                '</xdr:wsDr>',
              ),
            ),
          ),
          ZipEntry(
            name: 'xl/drawings/_rels/drawing1.xml.rels',
            bytes: Uint8List.fromList(
              utf8.encode(
                '<?xml version="1.0" encoding="UTF-8"?>'
                '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                '<Relationship Id="rIdImg1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="../media/image1.png"/>'
                '</Relationships>',
              ),
            ),
          ),
          ZipEntry(name: 'xl/media/image1.png', bytes: fakePng),
        ]);
        final sheet = decodeSpreadsheetFile(
          fileName: 'offset_rows.xlsx',
          bytes: xlsxBytes,
        );
        final imgBySheet = extractXlsxEmbeddedImagesBySheetAndRow(xlsxBytes);
        // Excel row 6 (`<xdr:row>5</xdr:row>` 0-based) with `minRow = 4` (`rowOffset = 3`)
        // MUST map to `rows[2]` (`2026-03-02`), NOT `rows[5]` out-of-bounds!
        expect(sheet.sheets.single.rows, hasLength(3));
        expect(imgBySheet[1]!.keys.toList(), <int>[2]);
        expect(imgBySheet[1]![2]!.single, fakePng);
      },
    );

    test(
      '[P1-09.2] evaluateDataHealth binds assetId/relatedAssetIds and formats discount_minor as currency decimal for masking',
      () {
        final report = evaluateDataHealth(
          assets: <HealthAssetRow>[
            HealthAssetRow(
              id: 10,
              name: '美元消费卡',
              type: AssetType.credit,
              balanceMinor: BigInt.from(-10000),
              initMoneyMinor: BigInt.from(500000),
              currency: 'USD',
            ),
            HealthAssetRow(
              id: 20,
              name: '人民币储蓄卡',
              type: AssetType.normal,
              balanceMinor: BigInt.zero,
              initMoneyMinor: BigInt.zero,
              currency: 'CNY',
            ),
            HealthAssetRow(
              id: 30,
              name: '异常币种卡',
              type: AssetType.normal,
              balanceMinor: BigInt.from(100),
              initMoneyMinor: BigInt.zero,
              currency: 'BAD!',
            ),
          ],
          records: <HealthRecordRow>[
            HealthRecordRow(
              recordId: 'r-neg-disc',
              type: RecordType.expense,
              moneyMinor: BigInt.from(10000),
              discountMinor: BigInt.from(-567),
              recordTime: 1700000000000,
              assetId: 10,
              accountBookId: 1,
            ),
            HealthRecordRow(
              recordId: 'r-reimb-pos-disc',
              type: RecordType.reimbursable,
              moneyMinor: BigInt.from(2000),
              discountMinor: BigInt.from(890),
              recordTime: 1700000001000,
              fromAssetId: 20,
              accountBookId: 1,
            ),
            HealthRecordRow(
              recordId: 'r-tr-missing-snap',
              type: RecordType.transfer,
              moneyMinor: BigInt.from(5000),
              discountMinor: BigInt.from(500),
              recordTime: 1700000002000,
              fromAssetId: 20,
              toAssetId: 10,
              accountBookId: 1,
            ),
          ],
          books: const <HealthBookRow>[HealthBookRow(id: 1, name: '默认账本')],
          categories: const <HealthCategoryRow>[],
          tags: const <HealthTagRow>[],
          tagRecords: const <HealthTagRecordRow>[],
          nowMs: 1700000005000,
        );

        final negDisc = report.issues.singleWhere(
          (i) => i.recordId == 'r-neg-disc',
        );
        expect(negDisc.assetId, 10);
        expect(negDisc.relatedAssetIds, <int>[10]);
        expect(negDisc.description, contains('USD -5.67'));
        expect(negDisc.description.contains('(-567)'), isFalse);

        final reimbDisc = report.issues.singleWhere(
          (i) => i.recordId == 'r-reimb-pos-disc',
        );
        expect(reimbDisc.assetId, 20);
        expect(reimbDisc.relatedAssetIds, <int>[20]);
        expect(reimbDisc.description, contains('CNY 8.90'));
        expect(reimbDisc.description.contains('(890)'), isFalse);

        final trMissingSnap = report.issues.singleWhere(
          (i) => i.recordId == 'r-tr-missing-snap',
        );
        expect(trMissingSnap.assetId, 20);
        expect(trMissingSnap.relatedAssetIds, <int>[20, 10]);

        final badCurrDrift = report.issues.singleWhere((i) => i.assetId == 30);
        expect(badCurrDrift.description, contains('CNY 1.00'));
      },
    );

    test(
      '[P1-09.1/2/6] propagateSharedCreditPoolMaskedAssetIds handles multi-hop & cyclic pools, evaluateDataHealth links accountless child records & deposit drift, and computeSyncConflictComparison propagates parent hidden/masked accounts onto accountless children',
      () {
        // 1. Multi-hop (`4 -> 3 -> 2 -> 1`) + 2-cycle (`11 <-> 12`) + self-loop (`13 -> 13`) + corrupt JSON (`14`)
        final poolMasked = propagateSharedCreditPoolMaskedAssetIds(
          baseMaskedAssetIds: const <int>{4},
          accounts: <({int id, int type, int status, String? creditInfo})>[
            (
              id: 1,
              type: AssetType.credit,
              status: AssetStatus.active,
              creditInfo: CreditInfo().encode(),
            ),
            (
              id: 2,
              type: AssetType.credit,
              status: AssetStatus.active,
              creditInfo: (CreditInfo()..sharedLimitAssetId = 1).encode(),
            ),
            (
              id: 3,
              type: AssetType.credit,
              status: AssetStatus.active,
              creditInfo: (CreditInfo()..sharedLimitAssetId = 2).encode(),
            ),
            (
              id: 4,
              type: AssetType.credit,
              status: AssetStatus.active,
              creditInfo: (CreditInfo()..sharedLimitAssetId = 3).encode(),
            ),
            // Cyclic component with hidden member 12 (`11 <-> 12`)
            (
              id: 11,
              type: AssetType.credit,
              status: AssetStatus.active,
              creditInfo: (CreditInfo()..sharedLimitAssetId = 12).encode(),
            ),
            (
              id: 12,
              type: AssetType.credit,
              status: AssetStatus.hidden,
              creditInfo: (CreditInfo()..sharedLimitAssetId = 11).encode(),
            ),
            // Unmasked self-loop + corrupt credit_info MUST NOT throw or get falsely masked
            (
              id: 13,
              type: AssetType.credit,
              status: AssetStatus.active,
              creditInfo: (CreditInfo()..sharedLimitAssetId = 13).encode(),
            ),
            (
              id: 14,
              type: AssetType.credit,
              status: AssetStatus.active,
              creditInfo: '{corrupt_json',
            ),
          ],
        );
        expect(poolMasked, containsAll(<int>[1, 2, 3, 4, 11, 12]));
        expect(poolMasked.contains(13), isFalse);
        expect(poolMasked.contains(14), isFalse);

        // 2. Accountless refund child with negative `discount_minor` inherits parent's `assetId` (`10`)
        //    and Mode B1 recordless fixed deposit drift includes `+ 定存本金 CNY 50.00`!
        final depositJson = encodeFixedDepositList(<FixedDepositItem>[
          FixedDepositItem(
            moneyMinor: BigInt.from(5000),
            fromAssetId: noRef,
            updateAssetBalance: true,
            annualRate: DecimalValue.parse('0.02'),
            depositDate: 1700000000000,
            dueDate: 1731536000000,
            expectedIncomeMinor: BigInt.from(100),
            adjustRecordId: null,
          ),
        ]);
        final health = evaluateDataHealth(
          assets: <HealthAssetRow>[
            HealthAssetRow(
              id: 10,
              name: '打码储蓄卡',
              type: AssetType.normal,
              balanceMinor: BigInt.zero,
              initMoneyMinor: BigInt.zero,
              fixedDepositInfo: depositJson,
              currency: 'CNY',
            ),
          ],
          records: <HealthRecordRow>[
            HealthRecordRow(
              recordId: 'parent-exp',
              type: RecordType.expense,
              moneyMinor: BigInt.from(10000),
              recordTime: 1700000000000,
              assetId: 10,
              accountBookId: 1,
            ),
            HealthRecordRow(
              recordId: 'child-accountless-rf',
              type: RecordType.expense,
              moneyMinor: BigInt.from(-2000),
              discountMinor: BigInt.from(-123),
              recordTime: 1700000001000,
              assetId: noRef,
              relInfo:
                  (RecordRelations()
                        ..refunds = const BillLinks(originId: 'parent-exp'))
                      .encode(),
              accountBookId: 1,
            ),
          ],
          books: const <HealthBookRow>[HealthBookRow(id: 1, name: '默认账本')],
          categories: const <HealthCategoryRow>[],
          tags: const <HealthTagRow>[],
          tagRecords: const <HealthTagRecordRow>[],
          nowMs: 1700000005000,
        );
        final childIssue = health.issues.singleWhere(
          (i) => i.recordId == 'child-accountless-rf',
        );
        expect(childIssue.assetId, 10);
        expect(childIssue.relatedAssetIds, <int>[10]);
        final depDrift = health.issues.singleWhere(
          (i) => i.kind == DataHealthIssueKind.ordinaryBalanceDrift,
        );
        expect(depDrift.description, contains('定存本金 CNY 50.00'));

        // 3. `computeSyncConflictComparison`: accountless refund child of hidden/masked parent
        //    propagates `touchesHiddenAsset` & `assetId` onto `SyncConflictSampleBill`!
        final localTbls = _seedMergeTables(
          assets: <Map<String, Object?>>[
            _cashRow(id: 9, balanceMinor: 50000, status: AssetStatus.hidden),
          ],
          records: <Map<String, Object?>>[
            <String, Object?>{
              'record_id': 'hid-parent',
              'type': RecordType.expense,
              'sub_type': 0,
              'money_minor': 10000,
              'record_time': 1700000000000,
              'record_cat_id': 1,
              'asset_id': 9,
              'from_asset_id': noRef,
              'to_asset_id': noRef,
              'account_book_id': 1,
              'remark': '隐藏母单',
            },
            <String, Object?>{
              'record_id': 'accountless-rf-child',
              'type': RecordType.expense,
              'sub_type': 0,
              'money_minor': -3000,
              'record_time': 1700000002000,
              'record_cat_id': 1,
              'asset_id': noRef,
              'from_asset_id': noRef,
              'to_asset_id': noRef,
              'account_book_id': 1,
              'remark': '无户退款子单',
              'rel_info':
                  (RecordRelations()
                        ..refunds = const BillLinks(originId: 'hid-parent'))
                      .encode(),
            },
          ],
        );
        final remoteTbls = _seedMergeTables(
          assets: <Map<String, Object?>>[
            _cashRow(id: 9, balanceMinor: 50000, status: AssetStatus.hidden),
          ],
          records: <Map<String, Object?>>[localTbls['record']!.first],
        );
        final cmp = computeSyncConflictComparison(
          localDeviceName: '本机',
          localTables: localTbls,
          remoteTables: remoteTbls,
          remoteHead: null,
        );
        final childSample = cmp.localSampleBills.singleWhere(
          (b) => b.recordId == 'accountless-rf-child',
        );
        expect(childSample.touchesHiddenAsset, isTrue);
        expect(childSample.assetId, 9);
      },
    );
  });
}
