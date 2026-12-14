import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/budget_rules.dart';
import 'package:tallyisle/domain/rules/cloud_sync_merge_rules.dart';
import 'package:tallyisle/domain/rules/debt_rules.dart';
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/domain/rules/installment_rules.dart';
import 'package:tallyisle/domain/rules/periodic_records.dart';
import 'package:tallyisle/domain/rules/savings_plan.dart';
import 'package:tallyisle/domain/rules/tally_backup.dart';

Map<String, List<Map<String, Object?>>> _seedTables({
  List<Map<String, Object?>>? assets,
  List<Map<String, Object?>>? categories,
  List<Map<String, Object?>>? records,
  List<Map<String, Object?>>? budgets,
  List<Map<String, Object?>>? tags,
  List<Map<String, Object?>>? tagRecords,
  List<Map<String, Object?>>? installments,
  List<Map<String, Object?>>? recordPeriods,
  List<Map<String, Object?>>? wishes,
  List<Map<String, Object?>>? remarks,
  List<Map<String, Object?>>? moneySavePlans,
  List<Map<String, Object?>>? moneySavePlanRecords,
  List<Map<String, Object?>>? assetBooks,
  List<Map<String, Object?>>? statStories,
  List<Map<String, Object?>>? notes,
  List<Map<String, Object?>>? currencies,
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
  map['currency'] =
      currencies ??
      <Map<String, Object?>>[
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
  map['record_category'] =
      categories ??
      <Map<String, Object?>>[
        <String, Object?>{
          'id': 1,
          'name': '餐饮',
          'icon': 'food',
          'type': 0,
          'sort': 1,
          'parent_cat_id': noRef,
          'color_fill': null,
          'platform_id': noRef,
          'account_book_id': 1,
          'is_hide': false,
          'extra_info': null,
        },
        <String, Object?>{
          'id': 2,
          'name': '工资',
          'icon': 'salary',
          'type': 1,
          'sort': 2,
          'parent_cat_id': noRef,
          'color_fill': null,
          'platform_id': noRef,
          'account_book_id': 1,
          'is_hide': false,
          'extra_info': null,
        },
      ];
  map['asset'] =
      assets ??
      <Map<String, Object?>>[
        _ordinaryAsset(id: 1, name: '现金', initMinor: 100000, balMinor: 100000),
      ];
  if (records != null) map['record'] = records;
  if (budgets != null) map['budget'] = budgets;
  if (tags != null) map['tag'] = tags;
  if (tagRecords != null) map['tag_record'] = tagRecords;
  if (installments != null) map['installment'] = installments;
  if (recordPeriods != null) map['record_period'] = recordPeriods;
  if (wishes != null) map['wish'] = wishes;
  if (remarks != null) map['remark'] = remarks;
  if (moneySavePlans != null) map['money_save_plan'] = moneySavePlans;
  if (moneySavePlanRecords != null) {
    map['money_save_plan_record'] = moneySavePlanRecords;
  }
  if (assetBooks != null) map['asset_book'] = assetBooks;
  if (statStories != null) map['stat_story'] = statStories;
  if (notes != null) map['note'] = notes;
  return map;
}

Map<String, Object?> _ordinaryAsset({
  required int id,
  required String name,
  required int initMinor,
  required int balMinor,
  int usedTimes = 0,
  bool isDefault = false,
  String? color,
  String? fixedDepositInfo,
}) => <String, Object?>{
  'id': id,
  'name': name,
  'balance_minor': encodeMinorJson(BigInt.from(balMinor)),
  'type': AssetType.normal,
  'sub_type': -1,
  'create_date': 1000,
  'sort': id,
  'icon': 'wallet',
  'remark': null,
  'init_money_minor': encodeMinorJson(BigInt.from(initMinor)),
  'is_default': isDefault,
  'is_effective_asset': 1,
  'used_times': usedTimes,
  'color': color,
  'status': AssetStatus.active,
  'extra_info': null,
  'loan_info': null,
  'credit_info': null,
  'fixed_deposit_info': fixedDepositInfo,
  'group_name': null,
  'currency': 'CNY',
};

Map<String, Object?> _record({
  required String id,
  int type = RecordType.expense,
  int subType = RecordDirection.none,
  required int moneyMinor,
  int recordTime = 1700000000000,
  int catId = 1,
  int assetId = 1,
  int fromAssetId = noRef,
  int toAssetId = noRef,
  int bookId = 1,
  int periodId = noRef,
  String? installment,
  String? images,
  String? relInfo,
  String? extraInfo,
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
  'from_asset_id': fromAssetId,
  'to_asset_id': toAssetId,
  'account_book_id': bookId,
  'exclude_budget': false,
  'exclude_ex_in': false,
  'platform_id': noRef,
  'period_id': periodId,
  'installment': installment,
  'images': images,
  'rel_info': relInfo,
  'discount_minor': null,
  'extra_info': extraInfo,
  'create_date': recordTime,
};

void main() {
  group('Three-Way Accounting-Conserving Merge Pure Rules', () {
    test(
      'merges independent bills across devices and conserves ordinary, credit-card (ADR-012) & debt balances',
      () {
        final creditAssetBase = <String, Object?>{
          'id': 2,
          'name': '招行信用卡',
          'balance_minor': '-20000',
          'type': AssetType.credit,
          'sub_type': -1,
          'create_date': 1000,
          'sort': 2,
          'icon': 'card',
          'remark': null,
          'init_money_minor':
              '5000000', // 50,000.00 credit limit, NEVER balance!
          'is_default': false,
          'is_effective_asset': 1,
          'used_times': 1,
          'color': '#FF5500',
          'status': AssetStatus.active,
          'extra_info': null,
          'loan_info': null,
          'credit_info':
              (CreditInfo()
                    ..billDay = 5
                    ..repaymentDay = 23)
                  .encode(),
          'fixed_deposit_info': null,
          'group_name': null,
          'currency': 'CNY',
        };
        final debtAssetBase = <String, Object?>{
          'id': 3,
          'name': '借给小王',
          'balance_minor': '100000',
          'type': AssetType.debt,
          'sub_type': AssetType.debtLend,
          'create_date': 1000,
          'sort': 3,
          'icon': 'debt',
          'remark': null,
          'init_money_minor': '0',
          'is_default': false,
          'is_effective_asset': 1,
          'used_times': 1,
          'color': null,
          'status': AssetStatus.active,
          'extra_info': null,
          'loan_info': LoanInfo(
            totalDebtMoneyMinor: BigInt.from(100000),
          ).encode(),
          'credit_info': null,
          'fixed_deposit_info': null,
          'group_name': null,
          'currency': 'CNY',
        };

        final baseLendRec = _record(
          id: 'rec-lend-base',
          type: RecordType.lendOut,
          moneyMinor: 100000,
          catId: noRef,
          assetId: noRef,
          fromAssetId: 1,
          toAssetId: 3,
          recordTime: 1700000001000,
        );
        final baseCreditRec = _record(
          id: 'rec-credit-base',
          type: RecordType.expense,
          moneyMinor: 20000,
          assetId: 2,
          recordTime: 1700000002000,
        );

        final base = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '现金',
              initMinor: 200000,
              balMinor: 100000,
              usedTimes: 1,
            ),
            creditAssetBase,
            debtAssetBase,
          ],
          records: <Map<String, Object?>>[baseLendRec, baseCreditRec],
        );

        // Local: spends 30.00 cash, spends 100.00 credit, collects 300.00 debt into cash,
        // AND creates a brand-new credit card (id=4) with -300.00 initial debt offset!
        final newCardLocal = <String, Object?>{
          ...creditAssetBase,
          'id': 4,
          'name': '新白金卡',
          'init_money_minor': '8000000',
          'balance_minor': '-35000', // -300.00 initial offset + -50.00 bill
        };
        final local = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '现金（随身）', // renames ordinary account!
              initMinor: 200000,
              balMinor: 127000, // 1000 - 30 + 300 = 1270.00
              usedTimes: 3,
              color: '#112233',
            ),
            <String, Object?>{
              ...creditAssetBase,
              'balance_minor': '-30000',
              'used_times': 2,
            },
            <String, Object?>{...debtAssetBase, 'balance_minor': '70000'},
            newCardLocal,
          ],
          records: <Map<String, Object?>>[
            baseLendRec,
            baseCreditRec,
            _record(id: 'rec-local-cash', moneyMinor: 3000, assetId: 1),
            _record(id: 'rec-local-cc', moneyMinor: 10000, assetId: 2),
            _record(
              id: 'rec-local-collect',
              type: RecordType.collect,
              moneyMinor: 30000,
              catId: noRef,
              assetId: noRef,
              fromAssetId: 3,
              toAssetId: 1,
              recordTime: 1700000010000,
            ),
            _record(id: 'rec-local-newcc', moneyMinor: 5000, assetId: 4),
          ],
        );

        // Remote: spends 50.00 cash, spends 150.00 credit, collects remaining 700.00 debt!
        final remote = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '现金',
              initMinor: 200000,
              balMinor: 165000, // 1000 - 50 + 700 = 1650.00
              usedTimes: 3,
            ),
            <String, Object?>{
              ...creditAssetBase,
              'balance_minor': '-35000',
              'used_times': 2,
            },
            <String, Object?>{...debtAssetBase, 'balance_minor': '30000'},
          ],
          records: <Map<String, Object?>>[
            baseLendRec,
            baseCreditRec,
            _record(id: 'rec-remote-cash', moneyMinor: 5000, assetId: 1),
            _record(id: 'rec-remote-cc', moneyMinor: 15000, assetId: 2),
            _record(
              id: 'rec-remote-collect',
              type: RecordType.collect,
              moneyMinor: 70000,
              catId: noRef,
              assetId: noRef,
              fromAssetId: 3,
              toAssetId: 1,
              recordTime: 1700000020000,
            ),
          ],
        );

        final diff = buildBaseLocalDiffRepresentation(
          baseTables: base,
          localTables: local,
        );
        final res = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: diff,
          localTables: local,
          remoteTables: remote,
          nowMs: 1700000099000,
        );
        expect(res.merged, isTrue, reason: res.abortReason);

        final mergedAssets = {
          for (final a in res.mergedTables!['asset']!) a['id'] as int: a,
        };
        // Cash: 1000 - 30 - 50 + 300 + 700 = 1920.00 (192000 minor), name & color kept!
        expect(mergedAssets[1]!['name'], '现金（随身）');
        expect(mergedAssets[1]!['color'], '#112233');
        expect(mergedAssets[1]!['balance_minor'], 192000);
        expect(mergedAssets[1]!['used_times'], 5);

        // Credit card (ADR-012): -200 - 100 - 150 = -450.00 (-45000 minor), limit untouched!
        expect(mergedAssets[2]!['balance_minor'], -45000);
        expect(
          decodeMinorJson(mergedAssets[2]!['init_money_minor'], field: 'limit'),
          BigInt.from(5000000),
        );

        // New credit card (id=4): preserves -300.00 initial offset -> -350.00 (-35000)!
        expect(mergedAssets[4]!['balance_minor'], -35000);

        // Debt (id=3): 1000 - 300 - 700 = 0 -> auto-settled (`status == settled`)!
        expect(mergedAssets[3]!['balance_minor'], 0);
        expect(mergedAssets[3]!['status'], AssetStatus.settled);
      },
    );

    test(
      'aborts on concurrent RecordType.balanceAdjust (type=4) on same account, but allows isolated balanceAdjust on untouched account',
      () {
        final base = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '账户A',
              initMinor: 10000,
              balMinor: 10000,
            ),
            _ordinaryAsset(
              id: 2,
              name: '账户B',
              initMinor: 20000,
              balMinor: 20000,
            ),
          ],
        );

        // Conflict case: Local posts balanceAdjust +50 on Account 1, Remote spends -30 on Account 1.
        final localConflict = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '账户A',
              initMinor: 10000,
              balMinor: 15000,
            ),
            _ordinaryAsset(
              id: 2,
              name: '账户B',
              initMinor: 20000,
              balMinor: 20000,
            ),
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'adj-1',
              type: RecordType.balanceAdjust,
              subType: RecordDirection.income,
              moneyMinor: 5000,
              catId: noRef,
              assetId: 1,
            ),
          ],
        );
        final remoteConflict = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '账户A',
              initMinor: 10000,
              balMinor: 7000,
            ),
            _ordinaryAsset(
              id: 2,
              name: '账户B',
              initMinor: 20000,
              balMinor: 20000,
            ),
          ],
          records: <Map<String, Object?>>[
            _record(id: 'exp-1', moneyMinor: 3000, assetId: 1),
          ],
        );

        final conflictRes = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: localConflict,
          ),
          localTables: localConflict,
          remoteTables: remoteConflict,
          nowMs: 1700000050000,
        );
        expect(conflictRes.merged, isFalse);

        // Safe case: Local posts balanceAdjust on Account 2 while Remote spends on Account 1.
        final localIsolated = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '账户A',
              initMinor: 10000,
              balMinor: 10000,
            ),
            _ordinaryAsset(
              id: 2,
              name: '账户B',
              initMinor: 20000,
              balMinor: 25000,
            ),
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'adj-2',
              type: RecordType.balanceAdjust,
              subType: RecordDirection.income,
              moneyMinor: 5000,
              catId: noRef,
              assetId: 2,
            ),
          ],
        );
        final okRes = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: localIsolated,
          ),
          localTables: localIsolated,
          remoteTables: remoteConflict,
          nowMs: 1700000050000,
        );
        expect(okRes.merged, isTrue, reason: okRes.abortReason);
      },
    );

    test(
      'deduplicates periodic natural-day catch-up bundles (primary + fee child + tag_record) and detects auto-derived-only diff',
      () {
        final periodDef = <String, Object?>{
          'id': 10,
          'record_type': RecordType.transfer,
          'money_minor': '10000',
          'fee_minor': '200',
          'remark': '房租自动转账',
          'cat_id': noRef,
          'asset_id': 1,
          'asset_id2': 2,
          'book_id': 1,
          'images': null,
          'state': 0,
          'time': null,
          'exclude_budget': false,
          'exclude_ex_in': false,
          'period_type': 2,
          'period_type_date': '1',
          'period_start_date': 1700000000000,
          'period_end_date': -1,
          'frequency': 1,
          'last_add_date': -1,
          'period_add_times': 0,
          'create_time': 1000,
          'tags': '["t1"]',
          'exi': null,
        };
        final tagRow = <String, Object?>{
          'tag_id': 't1',
          'name': '固定支出',
          'sort': 1,
          'hidden': false,
          'parent_tag_id': null,
          'parent': 0,
          'color': null,
          'extra_info': null,
        };
        final base = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '卡A',
              initMinor: 50000,
              balMinor: 50000,
            ),
            _ordinaryAsset(id: 2, name: '卡B', initMinor: 0, balMinor: 0),
          ],
          tags: <Map<String, Object?>>[tagRow],
          recordPeriods: <Map<String, Object?>>[periodDef],
        );

        final dayMs = DateTime(2026, 8, 1, 9, 0).millisecondsSinceEpoch;
        final local = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '卡A',
              initMinor: 50000,
              balMinor: 39800,
            ),
            _ordinaryAsset(id: 2, name: '卡B', initMinor: 0, balMinor: 10000),
          ],
          tags: <Map<String, Object?>>[tagRow],
          recordPeriods: <Map<String, Object?>>[
            <String, Object?>{
              ...periodDef,
              'last_add_date': dayMs,
              'period_add_times': 1,
            },
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'local-per-main',
              type: RecordType.transfer,
              moneyMinor: 10000,
              catId: noRef,
              assetId: noRef,
              fromAssetId: 1,
              toAssetId: 2,
              periodId: 10,
              recordTime: dayMs,
            ),
            _record(
              id: 'local-per-fee',
              type: RecordType.fee,
              subType: RecordDirection.expense,
              moneyMinor: 200,
              catId: noRef,
              assetId: 1,
              recordTime: dayMs,
              relInfo:
                  (RecordRelations()
                        ..transferFee = const TransferFeeLink(
                          feeFromTarget: false,
                          parentId: 'local-per-main',
                        ))
                      .encode(),
            ),
          ],
          tagRecords: <Map<String, Object?>>[
            <String, Object?>{'tag_id': 't1', 'record_id': 'local-per-main'},
          ],
        );

        final remote = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '卡A',
              initMinor: 50000,
              balMinor: 39800,
            ),
            _ordinaryAsset(id: 2, name: '卡B', initMinor: 0, balMinor: 10000),
          ],
          tags: <Map<String, Object?>>[tagRow],
          recordPeriods: <Map<String, Object?>>[
            <String, Object?>{
              ...periodDef,
              'last_add_date': dayMs + 60000,
              'period_add_times': 1,
            },
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'remote-per-main',
              type: RecordType.transfer,
              moneyMinor: 10000,
              catId: noRef,
              assetId: noRef,
              fromAssetId: 1,
              toAssetId: 2,
              periodId: 10,
              recordTime: dayMs + 60000,
            ),
            _record(
              id: 'remote-per-fee',
              type: RecordType.fee,
              subType: RecordDirection.expense,
              moneyMinor: 200,
              catId: noRef,
              assetId: 1,
              recordTime: dayMs + 60000,
              relInfo:
                  (RecordRelations()
                        ..transferFee = const TransferFeeLink(
                          feeFromTarget: false,
                          parentId: 'remote-per-main',
                        ))
                      .encode(),
            ),
          ],
          tagRecords: <Map<String, Object?>>[
            <String, Object?>{'tag_id': 't1', 'record_id': 'remote-per-main'},
          ],
        );

        final diff = buildBaseLocalDiffRepresentation(
          baseTables: base,
          localTables: local,
        );
        expect(
          isLocalDiffAutoDerivedOnly(baseLocalDiff: diff, localTables: local),
          isTrue,
        );

        final res = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: diff,
          localTables: local,
          remoteTables: remote,
          nowMs: dayMs + 120000,
        );
        expect(res.merged, isTrue, reason: res.abortReason);
        expect(res.mergedTables!['record'], hasLength(2));
        expect(res.mergedTables!['tag_record'], hasLength(1));
        expect(
          res.mergedTables!['tag_record']!.single['record_id'],
          'remote-per-main',
        );
        expect(
          res.tableDeltas!['record']!.deletedKeys,
          containsAll(<String>['local-per-main', 'local-per-fee']),
        );
        final assets = {
          for (final a in res.mergedTables!['asset']!) a['id'] as int: a,
        };
        expect(assets[1]!['balance_minor'], 39800);
        expect(assets[2]!['balance_minor'], 10000);
      },
    );

    test(
      'deduplicates installment catch-up & rebuilds credit_info.inst[], while aborting on settleEarly vs normal period mismatch',
      () {
        final startMs = DateTime(2026, 6, 10).millisecondsSinceEpoch;
        final instBase = <String, Object?>{
          'id': 5,
          'name': '笔记本分期',
          'cat_id': 1,
          'principal_minor': '30000',
          'periods': 3,
          'charge_minor': '300',
          'charge_way': InstallmentChargeWay.perPeriod,
          'remainder_in': InstallmentRemainderIn.firstPeriod,
          'cal_way': InstallmentCalWay.halfUp2,
          'start_date': startMs,
          'asset_id': 2,
          'next_period': 1,
          'next_period_date': startMs,
          'credited': '[]',
          'book_id': 1,
          'exclude_budget': false,
          'exclude_ex_in': false,
          'create_date': startMs,
          'tags': null,
          'images': null,
          'exi':
              (InstallmentExtra()
                    ..principalCounted = true
                    ..interestCounted = false)
                  .encode(),
        };
        final ccBase = <String, Object?>{
          'id': 2,
          'name': '信用卡',
          'balance_minor': '0',
          'type': AssetType.credit,
          'sub_type': -1,
          'create_date': 1000,
          'sort': 2,
          'icon': 'card',
          'remark': null,
          'init_money_minor': '1000000',
          'is_default': false,
          'is_effective_asset': 1,
          'used_times': 0,
          'color': null,
          'status': AssetStatus.active,
          'extra_info': null,
          'loan_info': null,
          'credit_info':
              (CreditInfo()
                    ..billDay = 1
                    ..repaymentDay = 20)
                  .encode(),
          'fixed_deposit_info': null,
          'group_name': null,
          'currency': 'CNY',
        };
        final base = _seedTables(
          assets: <Map<String, Object?>>[ccBase],
          installments: <Map<String, Object?>>[instBase],
        );

        final localSamePeriod = _seedTables(
          assets: <Map<String, Object?>>[
            <String, Object?>{...ccBase, 'balance_minor': '-10100'},
          ],
          installments: <Map<String, Object?>>[
            <String, Object?>{...instBase, 'next_period': 2, 'credited': '[1]'},
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'inst-l-p1',
              moneyMinor: 10000,
              assetId: 2,
              installment: formatInstallmentRecordKey(5, 1),
            ),
            _record(
              id: 'inst-l-f1',
              type: RecordType.fee,
              subType: RecordDirection.expense,
              moneyMinor: 100,
              catId: noRef,
              assetId: 2,
              installment: formatInstallmentRecordKey(5, 1),
            ),
          ],
        );
        final remoteSamePeriod = _seedTables(
          assets: <Map<String, Object?>>[
            <String, Object?>{...ccBase, 'balance_minor': -10100},
          ],
          installments: <Map<String, Object?>>[
            <String, Object?>{...instBase, 'next_period': 2, 'credited': '[1]'},
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'inst-r-p1',
              moneyMinor: 10000,
              assetId: 2,
              installment: formatInstallmentRecordKey(5, 1),
            ),
            _record(
              id: 'inst-r-f1',
              type: RecordType.fee,
              subType: RecordDirection.expense,
              moneyMinor: 100,
              catId: noRef,
              assetId: 2,
              installment: formatInstallmentRecordKey(5, 1),
            ),
          ],
        );

        final ok = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: localSamePeriod,
          ),
          localTables: localSamePeriod,
          remoteTables: remoteSamePeriod,
          nowMs: startMs + 5000,
        );
        expect(ok.merged, isTrue, reason: ok.abortReason);
        expect(ok.mergedTables!['record'], hasLength(2));
        final mergedCc = ok.mergedTables!['asset']!.single;
        expect(mergedCc['balance_minor'], -10100);
        final parsedCi = CreditInfo.parse(mergedCc['credit_info'] as String?);
        expect(parsedCi.installments, isNotNull);
        expect(parsedCi.installments!.single.principal, BigInt.from(20000));

        // SettleEarly mismatch -> aborts!
        final localEarly = _seedTables(
          assets: <Map<String, Object?>>[
            <String, Object?>{...ccBase, 'balance_minor': -30000},
          ],
          installments: <Map<String, Object?>>[
            <String, Object?>{
              ...instBase,
              'exi':
                  (InstallmentExtra()
                        ..principalCounted = true
                        ..settledEarly = true)
                      .encode(),
            },
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'inst-l-se',
              moneyMinor: 30000,
              assetId: 2,
              installment: formatInstallmentRecordKey(5, 1),
            ),
          ],
        );
        final aborted = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: localEarly,
          ),
          localTables: localEarly,
          remoteTables: remoteSamePeriod,
          nowMs: startMs + 5000,
        );
        expect(aborted.merged, isFalse);
      },
    );

    test(
      'preserves both manual deposits on free savings plan while deduplicating scheduled auto-savings check-ins and fixed-deposit maturity',
      () {
        final fdItemBase = FixedDepositItem(
          moneyMinor: BigInt.from(100000),
          fromAssetId: 1,
          updateAssetBalance: true,
          annualRate: DecimalValue.parse('0.025'),
          periodUnit: DepositPeriodUnit.year,
          periodCount: 1,
          depositDate: DateTime(2025, 1, 1).millisecondsSinceEpoch,
          dueDate: DateTime(2026, 1, 1).millisecondsSinceEpoch,
          expectedIncomeMinor: BigInt.from(2500),
          currency: 'CNY',
          assetCurrency: 'CNY',
          assetMoneyMinor: BigInt.from(100000),
          baseCurrency: 'CNY',
          baseMoneyMinor: BigInt.from(100000),
          remark: '一年定存',
          status: FixedDepositStatus.running,
        );
        final freePlanBase = <String, Object?>{
          'id': 1,
          'name': '自由旅行金',
          'remark': '',
          'plan_type': SavingsPlanType.free,
          'cycle_type': SavingsCycleType.free,
          'start_date': 1700000000000,
          'end_date': -1,
          'plan_money_minor': '50000',
          'saved_money_minor': '0',
          'auto_plan': false,
          'from_asset_id': 1,
          'to_asset_id': 2,
          'book_id': 1,
          'start_money_minor': '0',
          'incremental_minor': '0',
          'status': SavingsPlanStatus.active,
          'create_date': 1000,
          'sort': 1,
          'next_save_date': -1,
          'bbz_daily_times': 0,
          'icon': null,
          'extra_info': null,
        };
        final base = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '活期卡',
              initMinor: 100000,
              balMinor: 100000,
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                fdItemBase,
              ]),
            ),
            _ordinaryAsset(id: 2, name: '心愿金', initMinor: 0, balMinor: 0),
          ],
          moneySavePlans: <Map<String, Object?>>[freePlanBase],
        );

        final dayMs = DateTime(2026, 2, 1, 10).millisecondsSinceEpoch;
        final local = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '活期卡',
              initMinor: 100000,
              balMinor: 92500, // -10000 deposit + 2500 FD interest
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                fdItemBase.copyWith(
                  status: FixedDepositStatus.settled,
                  incomeRecordId: 'fd-int-local',
                ),
              ]),
            ),
            _ordinaryAsset(id: 2, name: '心愿金', initMinor: 0, balMinor: 10000),
          ],
          moneySavePlans: <Map<String, Object?>>[
            <String, Object?>{...freePlanBase, 'saved_money_minor': '10000'},
          ],
          moneySavePlanRecords: <Map<String, Object?>>[
            <String, Object?>{
              'id': 1, // Same auto-increment id=1 on both devices!
              'plan_id': 1,
              'remark': '手机存入',
              'from_asset_id': 1,
              'to_asset_id': 2,
              'record_date': dayMs,
              'record_money_minor': '10000',
              'record_id': 'save-rec-local',
            },
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'save-rec-local',
              type: RecordType.transfer,
              moneyMinor: 10000,
              catId: noRef,
              assetId: noRef,
              fromAssetId: 1,
              toAssetId: 2,
              recordTime: dayMs,
            ),
            _record(
              id: 'fd-int-local',
              type: RecordType.depositInterest,
              subType: RecordDirection.income,
              moneyMinor: 2500,
              catId: noRef,
              assetId: 1,
              recordTime: dayMs,
            ),
          ],
        );

        final remote = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '活期卡',
              initMinor: 100000,
              balMinor: 82500, // -20000 deposit + 2500 FD interest
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                fdItemBase.copyWith(
                  status: FixedDepositStatus.settled,
                  incomeRecordId: 'fd-int-remote',
                ),
              ]),
            ),
            _ordinaryAsset(id: 2, name: '心愿金', initMinor: 0, balMinor: 20000),
          ],
          moneySavePlans: <Map<String, Object?>>[
            <String, Object?>{...freePlanBase, 'saved_money_minor': '20000'},
          ],
          moneySavePlanRecords: <Map<String, Object?>>[
            <String, Object?>{
              'id': 1, // Colliding id=1!
              'plan_id': 1,
              'remark': '电脑存入',
              'from_asset_id': 1,
              'to_asset_id': 2,
              'record_date': dayMs + 1000,
              'record_money_minor': '20000',
              'record_id': 'save-rec-remote',
            },
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'save-rec-remote',
              type: RecordType.transfer,
              moneyMinor: 20000,
              catId: noRef,
              assetId: noRef,
              fromAssetId: 1,
              toAssetId: 2,
              recordTime: dayMs + 1000,
            ),
            _record(
              id: 'fd-int-remote',
              type: RecordType.depositInterest,
              subType: RecordDirection.income,
              moneyMinor: 2500,
              catId: noRef,
              assetId: 1,
              recordTime: dayMs + 1000,
            ),
          ],
        );

        final res = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: local,
          ),
          localTables: local,
          remoteTables: remote,
          nowMs: dayMs + 5000,
        );
        expect(res.merged, isTrue, reason: res.abortReason);

        // Both manual free-plan deposits kept (id=1 and re-keyed id=2), total saved = 300.00!
        expect(res.mergedTables!['money_save_plan_record'], hasLength(2));
        expect(
          res.mergedTables!['money_save_plan']!.single['saved_money_minor'],
          30000,
        );
        // FD maturity interest deduplicated to 1 (`fd-int-remote`) -> total 3 records!
        expect(res.mergedTables!['record'], hasLength(3));
        final assets = {
          for (final a in res.mergedTables!['asset']!) a['id'] as int: a,
        };
        // 100000 - 10000 - 20000 + 2500 = 72500!
        expect(assets[1]!['balance_minor'], 72500);
        expect(assets[2]!['balance_minor'], 30000);
      },
    );

    test(
      'deduplicates day-1 auto-copied budgets, recomputes cross-month forward carryover, and enforces R7 total upscale',
      () {
        final prevBudget = <String, Object?>{
          'id': 1,
          'budget_type': BudgetTypeCode.expenseCategory,
          'record_cat_id': 1,
          'amount_minor': '50000',
          'book_id': 1,
          'section': '2026-07',
          'sort': 1,
          'create_date': 1000,
          'remark': null,
          'extra_info': BudgetExtra(
            autoCopy: true,
            forward: true,
            baseMinor: BigInt.from(50000),
          ).toJsonString(),
        };
        final prevTotal = <String, Object?>{
          'id': 2,
          'budget_type': BudgetTypeCode.total,
          'record_cat_id': noRef,
          'amount_minor': '50000',
          'book_id': 1,
          'section': '2026-07',
          'sort': 0,
          'create_date': 1000,
          'remark': null,
          'extra_info': BudgetExtra(
            autoCopy: true,
            forward: false,
            baseMinor: BigInt.from(50000),
          ).toJsonString(),
        };
        final base = _seedTables(
          budgets: <Map<String, Object?>>[prevBudget, prevTotal],
        );

        // Local added a 2026-07 expense of 120.00 AND auto-copied 2026-08 budgets;
        // Remote ALSO auto-copied 2026-08 budgets BEFORE seeing that 120.00 expense!
        final julyMs = DateTime(2026, 7, 28, 12).millisecondsSinceEpoch;
        final local = _seedTables(
          budgets: <Map<String, Object?>>[
            prevBudget,
            prevTotal,
            <String, Object?>{
              'id': 3,
              'budget_type': BudgetTypeCode.expenseCategory,
              'record_cat_id': 1,
              'amount_minor': '88000', // 500 + (500 - 120)
              'book_id': 1,
              'section': '2026-08',
              'sort': 1,
              'create_date': 2000,
              'remark': null,
              'extra_info': BudgetExtra(
                autoCopy: true,
                forward: true,
                baseMinor: BigInt.from(50000),
              ).toJsonString(),
            },
            <String, Object?>{
              'id': 4,
              'budget_type': BudgetTypeCode.total,
              'record_cat_id': noRef,
              'amount_minor': '88000',
              'book_id': 1,
              'section': '2026-08',
              'sort': 0,
              'create_date': 2000,
              'remark': null,
              'extra_info': BudgetExtra(
                autoCopy: true,
                forward: false,
                baseMinor: BigInt.from(50000),
              ).toJsonString(),
            },
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'july-exp-120',
              moneyMinor: 12000,
              catId: 1,
              recordTime: julyMs,
            ),
          ],
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '现金',
              initMinor: 100000,
              balMinor: 88000,
            ),
          ],
        );

        final remote = _seedTables(
          budgets: <Map<String, Object?>>[
            prevBudget,
            prevTotal,
            <String, Object?>{
              'id': 10,
              'budget_type': BudgetTypeCode.expenseCategory,
              'record_cat_id': 1,
              'amount_minor':
                  '100000', // 500 + 500 (did not have july-exp-120 yet!)
              'book_id': 1,
              'section': '2026-08',
              'sort': 1,
              'create_date': 2100,
              'remark': null,
              'extra_info': BudgetExtra(
                autoCopy: true,
                forward: true,
                baseMinor: BigInt.from(50000),
              ).toJsonString(),
            },
            <String, Object?>{
              'id': 11,
              'budget_type': BudgetTypeCode.total,
              'record_cat_id': noRef,
              'amount_minor': '50000',
              'book_id': 1,
              'section': '2026-08',
              'sort': 0,
              'create_date': 2100,
              'remark': null,
              'extra_info': BudgetExtra(
                autoCopy: true,
                forward: false,
                baseMinor: BigInt.from(50000),
              ).toJsonString(),
            },
          ],
        );

        final res = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: local,
          ),
          localTables: local,
          remoteTables: remote,
          nowMs: DateTime(2026, 8, 2).millisecondsSinceEpoch,
        );
        expect(res.merged, isTrue, reason: res.abortReason);

        final augBudgets = res.mergedTables!['budget']!
            .where((b) => b['section'] == '2026-08')
            .toList();
        expect(augBudgets, hasLength(2));
        final augCat = augBudgets.singleWhere((b) => b['record_cat_id'] == 1);
        final augTot = augBudgets.singleWhere(
          (b) => b['budget_type'] == BudgetTypeCode.total,
        );
        // Recomputed with july-exp-120: 500 + (500 - 120) = 880.00, AND R7 upscales total to 880.00
        // while preserving totalBudget.extraInfo.base at 500.00 (P-10)!
        expect(augCat['amount_minor'], 88000);
        expect(augTot['amount_minor'], 88000);
        expect(
          BudgetExtra.fromJson(
            augTot['extra_info'] as String?,
            fallbackAmountMinor: BigInt.zero,
          ).baseMinor,
          BigInt.from(50000),
        );
      },
    );

    test(
      'handles wish/stat_story UUID PKs, protects live referenced attachments, and aborts via evaluateDataHealth when peer references deleted category',
      () {
        final shaPic = 'a' * 64;
        final base = _seedTables(
          wishes: <Map<String, Object?>>[
            <String, Object?>{
              'id': 'wish-uuid-1',
              'content': '降噪耳机',
              'value_minor': '199900',
              'create_date': 1000,
              'is_realized': false,
              'realized_date': 0,
              'sort': 1,
              'icon': null,
              'target_date': 0,
            },
          ],
          statStories: <Map<String, Object?>>[
            <String, Object?>{
              'id': 'story-uuid-1',
              'story': '七月总结',
              'book_id': 1,
              'sdate': 1000,
              'edate': 2000,
              'dsection': '2026-07',
            },
          ],
        );

        // Local deletes `attachments/receipt.jpg` (had no local reference), adds wish-uuid-2;
        // Remote adds a bill referencing `receipt.jpg` -> merged attachments MUST retain `receipt.jpg`!
        final local = _seedTables(
          wishes: <Map<String, Object?>>[
            ...base['wish']!,
            <String, Object?>{
              'id': 'wish-uuid-2',
              'content': '显示器',
              'value_minor': '299900',
              'create_date': 2000,
              'is_realized': false,
              'realized_date': 0,
              'sort': 2,
              'icon': null,
              'target_date': 0,
            },
          ],
          statStories: base['stat_story'],
        );
        final remote = _seedTables(
          wishes: base['wish'],
          statStories: <Map<String, Object?>>[
            ...base['stat_story']!,
            <String, Object?>{
              'id': 'story-uuid-2',
              'story': '八月总结',
              'book_id': 1,
              'sdate': 3000,
              'edate': 4000,
              'dsection': '2026-08',
            },
          ],
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '现金',
              initMinor: 100000,
              balMinor: 99000,
            ),
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'rec-with-img',
              moneyMinor: 1000,
              images: jsonEncode(<String>['receipt.jpg']),
            ),
          ],
        );

        final res = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: local,
            baseAttachmentChecksums: <String, String>{
              'attachments/receipt.jpg': shaPic,
            },
            localAttachmentChecksums: const <String, String>{},
          ),
          localTables: local,
          remoteTables: remote,
          remoteAttachmentChecksums: <String, String>{
            'attachments/receipt.jpg': shaPic,
          },
          nowMs: 5000,
        );
        expect(res.merged, isTrue, reason: res.abortReason);
        expect(res.mergedTables!['wish'], hasLength(2));
        expect(res.mergedTables!['stat_story'], hasLength(2));
        expect(
          res.mergedAttachments!.containsKey('attachments/receipt.jpg'),
          isTrue,
        );

        // Now Local deletes category id=1 while Remote adds a bill referencing catId=1 -> health gate aborts!
        final localDeletedCat = _seedTables(
          categories: <Map<String, Object?>>[base['record_category']![1]],
        );
        final healthAbort = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: localDeletedCat,
          ),
          localTables: localDeletedCat,
          remoteTables: remote,
          nowMs: 5000,
        );
        expect(healthAbort.merged, isFalse);
      },
    );

    test(
      'Extreme Scale (100,000 bills): BaseLocalDiffRepresentation deduplicates 100k unchanged rows and produces minimal 5-row SyncTableDelta',
      () {
        const count = 100000;
        final baseRecords = List<Map<String, Object?>>.generate(
          count,
          (i) => _record(
            id: 'r-${i.toString().padLeft(6, '0')}',
            moneyMinor: 100, // 1.00 each -> -100,000.00 total
            recordTime: 1700000000000 + i,
          ),
        );
        const initMinor = 20000000; // 200,000.00
        const baseBal = initMinor - (count * 100); // 100,000.00

        final base = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '主卡',
              initMinor: initMinor,
              balMinor: baseBal,
            ),
          ],
          records: baseRecords,
        );

        final localNew = List<Map<String, Object?>>.generate(
          5,
          (i) => _record(
            id: 'local-new-$i',
            moneyMinor: 200,
            recordTime: 1700900000000 + i,
          ),
        );
        final remoteNew = List<Map<String, Object?>>.generate(
          5,
          (i) => _record(
            id: 'remote-new-$i',
            moneyMinor: 300,
            recordTime: 1700950000000 + i,
          ),
        );

        final local = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '主卡',
              initMinor: initMinor,
              balMinor: baseBal - 1000,
            ),
          ],
          records: <Map<String, Object?>>[...baseRecords, ...localNew],
        );
        final remote = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '主卡',
              initMinor: initMinor,
              balMinor: baseBal - 1500,
            ),
          ],
          records: <Map<String, Object?>>[...baseRecords, ...remoteNew],
        );

        final sw = Stopwatch()..start();
        final diff = buildBaseLocalDiffRepresentation(
          baseTables: base,
          localTables: local,
        );
        expect(diff.tables['record']!.unchangedBaseKeys, hasLength(count));
        expect(diff.tables['record']!.modifiedBaseRows, isEmpty);
        expect(diff.tables['record']!.deletedBaseRows, isEmpty);

        final res = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: diff,
          localTables: local,
          remoteTables: remote,
          nowMs: 1701000000000,
        );
        sw.stop();

        expect(res.merged, isTrue, reason: res.abortReason);
        expect(res.mergedTables!['record'], hasLength(count + 10));
        expect(
          res.mergedTables!['asset']!.single['balance_minor'],
          baseBal - 2500,
        );
        // Delta upserts ONLY the 5 remote records (not 100,010 rows)!
        expect(res.tableDeltas!['record']!.upserts, hasLength(5));
        expect(res.tableDeltas!['record']!.deletedKeys, isEmpty);
        expect(sw.elapsedMilliseconds, lessThan(15000));
      },
    );

    test(
      'preserves exact decimal String encoding for int64 minor magnitudes exceeding 2^53 - 1',
      () {
        final hugeInit = BigInt.parse('9007199254741500'); // > 2^53 - 1
        final hugeAsset = <String, Object?>{
          ..._ordinaryAsset(id: 1, name: '巨额资产', initMinor: 0, balMinor: 0),
          'init_money_minor': encodeMinorJson(hugeInit),
          'balance_minor': encodeMinorJson(hugeInit),
        };
        final base = _seedTables(assets: <Map<String, Object?>>[hugeAsset]);
        final local = _seedTables(
          assets: <Map<String, Object?>>[
            <String, Object?>{
              ...hugeAsset,
              'balance_minor': encodeMinorJson(hugeInit - BigInt.from(200)),
            },
          ],
          records: <Map<String, Object?>>[
            _record(id: 'l-1', moneyMinor: 200, assetId: 1),
          ],
        );
        final remote = _seedTables(
          assets: <Map<String, Object?>>[
            <String, Object?>{
              ...hugeAsset,
              'balance_minor': encodeMinorJson(hugeInit - BigInt.from(300)),
            },
          ],
          records: <Map<String, Object?>>[
            _record(id: 'r-1', moneyMinor: 300, assetId: 1),
          ],
        );
        final res = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: local,
          ),
          localTables: local,
          remoteTables: remote,
          nowMs: 1700000100000,
        );
        expect(res.merged, isTrue, reason: res.abortReason);
        expect(
          res.mergedTables!['asset']!.single['balance_minor'],
          (hugeInit - BigInt.from(500)).toString(),
        );
      },
    );

    test(
      'preserves manual debt settlement & loan dates (3a) and aborts on concurrent manual settle vs principal repayment',
      () {
        final baseLoan = LoanInfo(
          schemaVersion: 2,
          startDate: 1700000000000,
          endDate: -1,
          totalDebtMoneyMinor: BigInt.from(50000),
          manualSettled: false,
          currencyPositions: <LoanCurrencyPosition>[
            LoanCurrencyPosition(
              currencyCode: 'CNY',
              principalBalanceMinor: BigInt.from(50000),
              totalPrincipalMinor: BigInt.from(50000),
            ),
          ],
        );
        final debtBase = <String, Object?>{
          'id': 9,
          'name': '朋友借款',
          'balance_minor': '50000',
          'type': AssetType.debt,
          'sub_type': AssetType.debtLend,
          'create_date': 1000,
          'sort': 9,
          'icon': 'debt',
          'remark': '',
          'init_money_minor': '0',
          'is_default': false,
          'is_effective_asset': 0,
          'used_times': 1,
          'color': null,
          'status': AssetStatus.active,
          'extra_info': null,
          'loan_info': baseLoan.encode(),
          'credit_info': null,
          'fixed_deposit_info': null,
          'group_name': null,
          'currency': 'CNY',
        };
        final lendRec = _record(
          id: 'lend-base-1',
          type: RecordType.lendOut,
          moneyMinor: 50000,
          catId: noRef,
          assetId: noRef,
          fromAssetId: 1,
          toAssetId: 9,
          recordTime: 1700000000001,
        );
        final base = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '现金',
              initMinor: 100000,
              balMinor: 50000,
            ),
            debtBase,
          ],
          records: <Map<String, Object?>>[lendRec],
        );

        // Local manually settles (forgives) the 500.00 debt & sets endDate.
        final settledLoan = baseLoan.copyWith(
          endDate: 1700500000000,
          manualSettled: true,
          settledSnapshotMinor: BigInt.from(50000),
          settledCurrencyCode: 'CNY',
          settledAtMs: 1700100000000,
        );
        final localSettled = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '现金',
              initMinor: 100000,
              balMinor: 50000,
            ),
            <String, Object?>{
              ...debtBase,
              'balance_minor': '0',
              'status': AssetStatus.settled,
              'loan_info': settledLoan.encode(),
            },
          ],
          records: <Map<String, Object?>>[lendRec],
        );
        final diffSettled = buildBaseLocalDiffRepresentation(
          baseTables: base,
          localTables: localSettled,
        );
        expect(
          isLocalDiffAutoDerivedOnly(
            baseLocalDiff: diffSettled,
            localTables: localSettled,
          ),
          isFalse,
        );

        // Remote adds an unrelated cash expense (-20.00).
        final remoteUnrelated = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '现金',
              initMinor: 100000,
              balMinor: 48000,
            ),
            debtBase,
          ],
          records: <Map<String, Object?>>[
            lendRec,
            _record(id: 'r-cash', moneyMinor: 2000, assetId: 1),
          ],
        );
        final ok = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: diffSettled,
          localTables: localSettled,
          remoteTables: remoteUnrelated,
          nowMs: 1700200000000,
        );
        expect(ok.merged, isTrue, reason: ok.abortReason);
        final mergedDebt = ok.mergedTables!['asset']!.singleWhere(
          (a) => a['id'] == 9,
        );
        expect(mergedDebt['status'], AssetStatus.settled);
        expect(mergedDebt['balance_minor'], 0);
        final mergedLoan = LoanInfo.parse(mergedDebt['loan_info'] as String?);
        expect(mergedLoan.manualSettled, isTrue);
        expect(mergedLoan.endDate, 1700500000000);

        // Remote adds a collect repayment (+100.00) on the SAME debt -> must abort!
        final remoteCollect = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '现金',
              initMinor: 100000,
              balMinor: 60000,
            ),
            <String, Object?>{...debtBase, 'balance_minor': '40000'},
          ],
          records: <Map<String, Object?>>[
            lendRec,
            _record(
              id: 'r-collect',
              type: RecordType.collect,
              moneyMinor: 10000,
              catId: noRef,
              assetId: noRef,
              fromAssetId: 9,
              toAssetId: 1,
              recordTime: 1700150000001,
            ),
          ],
        );
        final conflict = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: diffSettled,
          localTables: localSettled,
          remoteTables: remoteCollect,
          nowMs: 1700200000000,
        );
        expect(conflict.merged, isFalse);
      },
    );

    test(
      'preserves one-sided asset.is_default switch (3b), savings auto_plan/unarchive toggles (3c), periodic resume/extension (3d), and cross-length FD maturity (3e)',
      () {
        final fd1Running = FixedDepositItem(
          moneyMinor: BigInt.from(100000),
          fromAssetId: 1,
          updateAssetBalance: true,
          annualRate: DecimalValue.parse('0.025'),
          periodUnit: DepositPeriodUnit.year,
          periodCount: 1,
          depositDate: DateTime(2025, 1, 1).millisecondsSinceEpoch,
          dueDate: DateTime(2026, 1, 1).millisecondsSinceEpoch,
          expectedIncomeMinor: BigInt.from(2500),
          currency: 'CNY',
          assetCurrency: 'CNY',
          assetMoneyMinor: BigInt.from(100000),
          baseCurrency: 'CNY',
          baseMoneyMinor: BigInt.from(100000),
          remark: '首笔定存',
          status: FixedDepositStatus.running,
        );
        final fd2Running = FixedDepositItem(
          moneyMinor: BigInt.from(200000),
          fromAssetId: 1,
          updateAssetBalance: true,
          annualRate: DecimalValue.parse('0.028'),
          periodUnit: DepositPeriodUnit.year,
          periodCount: 1,
          depositDate: DateTime(2026, 1, 2).millisecondsSinceEpoch,
          dueDate: DateTime(2027, 1, 2).millisecondsSinceEpoch,
          expectedIncomeMinor: BigInt.from(5600),
          currency: 'CNY',
          assetCurrency: 'CNY',
          assetMoneyMinor: BigInt.from(200000),
          baseCurrency: 'CNY',
          baseMoneyMinor: BigInt.from(200000),
          remark: '新增二号定存',
          status: FixedDepositStatus.running,
        );
        final startDayMs = DateTime(2026, 1, 1).millisecondsSinceEpoch;
        final endDayMs = DateTime(2026, 12, 31).millisecondsSinceEpoch;

        final pausedPeriod = <String, Object?>{
          'id': 1,
          'record_type': RecordType.expense,
          'money_minor': '3000',
          'fee_minor': '0',
          'remark': '月卡会员',
          'cat_id': 1,
          'asset_id': 1,
          'asset_id2': noRef,
          'book_id': 1,
          'images': null,
          'state': PeriodState.paused,
          'time': null,
          'exclude_budget': false,
          'exclude_ex_in': false,
          'period_type': PeriodType.daily,
          'period_type_date': '[]',
          'period_start_date': startDayMs,
          'period_end_date': periodEndNever,
          'frequency': 1,
          'last_add_date': startDayMs,
          'period_add_times': 1,
          'create_time': 1000,
          'tags': null,
          'exi': null,
        };
        final endedCountPeriod = <String, Object?>{
          ...pausedPeriod,
          'id': 2,
          'remark': '五次定投',
          'state': PeriodState.ended,
          'period_end_date': 5,
          'period_add_times': 5,
        };
        final schedPlanBase = <String, Object?>{
          'id': 10,
          'name': '定额存钱',
          'remark': '',
          'plan_type': SavingsPlanType.fixed,
          'cycle_type': SavingsCycleType.monthly,
          'start_date': startDayMs,
          'end_date': endDayMs,
          'plan_money_minor': '120000',
          'saved_money_minor': '0',
          'auto_plan': false,
          'from_asset_id': 1,
          'to_asset_id': 2,
          'book_id': 1,
          'start_money_minor': '10000',
          'incremental_minor': '0',
          'status': SavingsPlanStatus.active,
          'create_date': 1000,
          'sort': 1,
          'next_save_date': startDayMs,
          'bbz_daily_times': 0,
          'icon': null,
          'extra_info': null,
        };
        final archivedPlanBase = <String, Object?>{
          ...schedPlanBase,
          'id': 11,
          'name': '已归档计划',
          'saved_money_minor': '120000',
          'status': SavingsPlanStatus.archived,
          'next_save_date': -1,
        };

        final base = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '招行一卡通',
              initMinor: 500000,
              balMinor: 500000,
              isDefault: true,
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                fd1Running,
              ]),
            ),
            _ordinaryAsset(
              id: 2,
              name: '零钱通',
              initMinor: 10000,
              balMinor: 10000,
              isDefault: false,
            ),
          ],
          recordPeriods: <Map<String, Object?>>[pausedPeriod, endedCountPeriod],
          moneySavePlans: <Map<String, Object?>>[
            schedPlanBase,
            archivedPlanBase,
          ],
        );

        // Local:
        // - Switches default account from 1 -> 2, and adds FD2 on Asset 1
        // - Enables `auto_plan = true` on plan 10, and manually unarchives plan 11
        // - Resumes period 1 (`paused -> active`) & extends period 2 (`5 -> 10`, `ended -> active`)
        final local = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '招行一卡通',
              initMinor: 500000,
              balMinor: 500000,
              isDefault: false,
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                fd1Running,
                fd2Running,
              ]),
            ),
            _ordinaryAsset(
              id: 2,
              name: '零钱通',
              initMinor: 10000,
              balMinor: 10000,
              isDefault: true,
            ),
          ],
          recordPeriods: <Map<String, Object?>>[
            <String, Object?>{...pausedPeriod, 'state': PeriodState.active},
            <String, Object?>{
              ...endedCountPeriod,
              'period_end_date': 10,
              'state': PeriodState.active,
            },
          ],
          moneySavePlans: <Map<String, Object?>>[
            <String, Object?>{...schedPlanBase, 'auto_plan': true},
            <String, Object?>{
              ...archivedPlanBase,
              'status': SavingsPlanStatus.active,
            },
          ],
        );

        final localOnlyDefaultDiff = buildBaseLocalDiffRepresentation(
          baseTables: base,
          localTables: _seedTables(
            assets: <Map<String, Object?>>[
              _ordinaryAsset(
                id: 1,
                name: '招行一卡通',
                initMinor: 500000,
                balMinor: 500000,
                isDefault: false,
                fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                  fd1Running,
                ]),
              ),
              _ordinaryAsset(
                id: 2,
                name: '零钱通',
                initMinor: 10000,
                balMinor: 10000,
                isDefault: true,
              ),
            ],
            recordPeriods: <Map<String, Object?>>[
              pausedPeriod,
              endedCountPeriod,
            ],
            moneySavePlans: <Map<String, Object?>>[
              schedPlanBase,
              archivedPlanBase,
            ],
          ),
        );
        expect(
          isLocalDiffAutoDerivedOnly(
            baseLocalDiff: localOnlyDefaultDiff,
            localTables: _seedTables(
              assets: <Map<String, Object?>>[
                _ordinaryAsset(
                  id: 1,
                  name: '招行一卡通',
                  initMinor: 500000,
                  balMinor: 500000,
                  isDefault: false,
                  fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                    fd1Running,
                  ]),
                ),
                _ordinaryAsset(
                  id: 2,
                  name: '零钱通',
                  initMinor: 10000,
                  balMinor: 10000,
                  isDefault: true,
                ),
              ],
              recordPeriods: <Map<String, Object?>>[
                pausedPeriod,
                endedCountPeriod,
              ],
              moneySavePlans: <Map<String, Object?>>[
                schedPlanBase,
                archivedPlanBase,
              ],
            ),
          ),
          isFalse,
        );

        // Remote auto-settles FD1 (+25.00 interest) while leaving Asset 1 `isDefault: true` from Base!
        final remote = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '招行一卡通',
              initMinor: 500000,
              balMinor: 502500,
              isDefault: true,
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                fd1Running.copyWith(
                  status: FixedDepositStatus.settled,
                  incomeRecordId: 'fd1-int-remote',
                ),
              ]),
            ),
            _ordinaryAsset(
              id: 2,
              name: '零钱通',
              initMinor: 10000,
              balMinor: 10000,
              isDefault: false,
            ),
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'fd1-int-remote',
              type: RecordType.depositInterest,
              subType: RecordDirection.income,
              moneyMinor: 2500,
              catId: noRef,
              assetId: 1,
            ),
          ],
          recordPeriods: <Map<String, Object?>>[pausedPeriod, endedCountPeriod],
          moneySavePlans: <Map<String, Object?>>[
            schedPlanBase,
            archivedPlanBase,
          ],
        );

        final merged = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: local,
          ),
          localTables: local,
          remoteTables: remote,
          nowMs: startDayMs + 86400000,
        );
        expect(merged.merged, isTrue, reason: merged.abortReason);

        final mergedAssets = merged.mergedTables!['asset']!;
        final mA1 = mergedAssets.singleWhere((a) => a['id'] == 1);
        final mA2 = mergedAssets.singleWhere((a) => a['id'] == 2);
        expect(mA1['is_default'], isFalse);
        expect(mA2['is_default'], isTrue); // 3b preserved!
        expect(mA1['balance_minor'], 502500);

        final mFds = decodeFixedDepositList(
          mA1['fixed_deposit_info'] as String,
        );
        expect(mFds, hasLength(2));
        expect(mFds[0].status, FixedDepositStatus.settled); // 3e preserved!
        expect(mFds[0].incomeRecordId, 'fd1-int-remote');
        expect(mFds[1].status, FixedDepositStatus.running);
        expect(mFds[1].remark, '新增二号定存');

        final mPeriods = merged.mergedTables!['record_period']!;
        expect(
          mPeriods.singleWhere((p) => p['id'] == 1)['state'],
          PeriodState.active,
        ); // 3d resume preserved!
        expect(
          mPeriods.singleWhere((p) => p['id'] == 2)['state'],
          PeriodState.active,
        ); // 3d extension preserved!

        final mPlans = merged.mergedTables!['money_save_plan']!;
        expect(
          mPlans.singleWhere((p) => p['id'] == 10)['auto_plan'],
          isTrue,
        ); // 3c auto_plan preserved!
        expect(
          mPlans.singleWhere((p) => p['id'] == 11)['status'],
          SavingsPlanStatus.active,
        ); // 3c manual unarchive preserved!

        // Deleting FD1 on Local while Remote auto-settles FD1 must abort cleanly!
        final localDeletedFd = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '招行一卡通',
              initMinor: 500000,
              balMinor: 500000,
              isDefault: true,
              fixedDepositInfo: null,
            ),
            _ordinaryAsset(
              id: 2,
              name: '零钱通',
              initMinor: 10000,
              balMinor: 10000,
              isDefault: false,
            ),
          ],
          recordPeriods: <Map<String, Object?>>[pausedPeriod, endedCountPeriod],
          moneySavePlans: <Map<String, Object?>>[
            schedPlanBase,
            archivedPlanBase,
          ],
        );
        final delVsSettle = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: localDeletedFd,
          ),
          localTables: localDeletedFd,
          remoteTables: remote,
          nowMs: startDayMs + 86400000,
        );
        expect(delVsSettle.merged, isFalse);
      },
    );

    test(
      'auto-rollover fixed deposits: auto-derived detection, dual offline 1-hop & multi-hop deduplication, duplicate root (#0/#1) isolation, single-sided rollover + manual new deposit conservation, and edit/delete conflict guard',
      () {
        final cnyRates = RateTable({'CNY': '1'});
        final depStartMs = DateTime(2025, 1, 1, 10).millisecondsSinceEpoch;
        final due0Ms = calculateDueDate(
          depositDateMs: depStartMs,
          periodUnit: DepositPeriodUnit.month,
          periodCount: 6,
        );
        final d0 = FixedDepositItem(
          moneyMinor: BigInt.from(100000), // 1000.00
          fromAssetId: noRef,
          updateAssetBalance: false,
          annualRate: DecimalValue.parse('0.024'), // 2.4% -> 12.00 per 6m
          periodUnit: DepositPeriodUnit.month,
          periodCount: 6,
          depositDate: depStartMs,
          dueDate: due0Ms,
          expectedIncomeMinor: BigInt.from(1200), // 12.00
          currency: 'CNY',
          assetCurrency: 'CNY',
          assetMoneyMinor: BigInt.from(100000),
          baseCurrency: 'CNY',
          baseMoneyMinor: BigInt.from(100000),
          remark: '半年滚存',
          rolloverMode: FixedDepositRolloverMode.principalAndInterest,
          status: FixedDepositStatus.running,
        );
        final d0Id = computeFixedDepositLineageIdentities([d0]).single;
        final d1 = tryBuildRolloverChildDeposit(
          parent: d0,
          parentIdentity: d0Id,
          hostAssetCurrency: 'CNY',
          rates: cnyRates,
        )!;
        // d1: 1012.00 @ 2.4% for 6 months -> expectedIncome = 12.14 (1214 minor)
        expect(d1.moneyMinor, BigInt.from(101200));
        expect(d1.expectedIncomeMinor, BigInt.from(1214));

        final d2 = tryBuildRolloverChildDeposit(
          parent: d1,
          parentIdentity: d1.rolloverParentKey!,
          hostAssetCurrency: 'CNY',
          rates: cnyRates,
        )!;
        // d2: 1024.14 (102414 minor)
        expect(d2.moneyMinor, BigInt.from(102414));

        final base = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '定存卡',
              initMinor: 100000,
              balMinor: 100000,
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[d0]),
            ),
          ],
        );

        // 1. 1-hop & 2-hop pure auto-rollover recognized by isLocalDiffAutoDerivedOnly
        final local1Hop = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '定存卡',
              initMinor: 100000,
              balMinor: 101200,
              usedTimes: 1,
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                d0.copyWith(
                  status: FixedDepositStatus.settled,
                  incomeRecordId: 'inc-l-0',
                ),
                d1,
              ]),
            ),
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'inc-l-0',
              type: RecordType.depositInterest,
              subType: RecordDirection.income,
              moneyMinor: 1200,
              catId: noRef,
              assetId: 1,
              recordTime: due0Ms,
            ),
          ],
        );
        expect(
          isLocalDiffAutoDerivedOnly(
            baseLocalDiff: buildBaseLocalDiffRepresentation(
              baseTables: base,
              localTables: local1Hop,
            ),
            localTables: local1Hop,
          ),
          isTrue,
        );

        final local2Hop = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '定存卡',
              initMinor: 100000,
              balMinor: 102414,
              usedTimes: 2,
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                d0.copyWith(
                  status: FixedDepositStatus.settled,
                  incomeRecordId: 'inc-l-0',
                ),
                d1.copyWith(
                  status: FixedDepositStatus.settled,
                  incomeRecordId: 'inc-l-1',
                ),
                d2,
              ]),
            ),
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'inc-l-0',
              type: RecordType.depositInterest,
              subType: RecordDirection.income,
              moneyMinor: 1200,
              catId: noRef,
              assetId: 1,
              recordTime: due0Ms,
            ),
            _record(
              id: 'inc-l-1',
              type: RecordType.depositInterest,
              subType: RecordDirection.income,
              moneyMinor: 1214,
              catId: noRef,
              assetId: 1,
              recordTime: d1.dueDate,
            ),
          ],
        );
        expect(
          isLocalDiffAutoDerivedOnly(
            baseLocalDiff: buildBaseLocalDiffRepresentation(
              baseTables: base,
              localTables: local2Hop,
            ),
            localTables: local2Hop,
          ),
          isTrue,
        );

        // Manual edit to rolloverMode is NOT auto-derived
        final localEditedRollover = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '定存卡',
              initMinor: 100000,
              balMinor: 100000,
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                d0.copyWith(rolloverMode: FixedDepositRolloverMode.none),
              ]),
            ),
          ],
        );
        expect(
          isLocalDiffAutoDerivedOnly(
            baseLocalDiff: buildBaseLocalDiffRepresentation(
              baseTables: base,
              localTables: localEditedRollover,
            ),
            localTables: localEditedRollover,
          ),
          isFalse,
        );

        // 2. Dual offline asymmetric rollover: Local chained D0 -> D1 -> D2, Remote settled D0 -> D1
        final remote1Hop = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '定存卡',
              initMinor: 100000,
              balMinor: 101200,
              usedTimes: 1,
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                d0.copyWith(
                  status: FixedDepositStatus.settled,
                  incomeRecordId: 'inc-r-0',
                ),
                d1,
              ]),
            ),
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'inc-r-0',
              type: RecordType.depositInterest,
              subType: RecordDirection.income,
              moneyMinor: 1200,
              catId: noRef,
              assetId: 1,
              recordTime: due0Ms,
            ),
          ],
        );

        final mergedAsym = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: local2Hop,
          ),
          localTables: local2Hop,
          remoteTables: remote1Hop,
          nowMs: d1.dueDate + 10000,
        );
        expect(mergedAsym.merged, isTrue, reason: mergedAsym.abortReason);
        expect(mergedAsym.mergedTables!['record'], hasLength(2));
        final asymRecIds = {
          for (final r in mergedAsym.mergedTables!['record']!)
            r['record_id'] as String,
        };
        expect(asymRecIds, equals({'inc-r-0', 'inc-l-1'}));

        final asymAsset = mergedAsym.mergedTables!['asset']!.single;
        expect(asymAsset['balance_minor'], 102414);
        final asymFds = decodeFixedDepositList(
          asymAsset['fixed_deposit_info'] as String,
        );
        expect(asymFds, hasLength(3));
        expect(asymFds[0].status, FixedDepositStatus.settled);
        expect(asymFds[0].incomeRecordId, 'inc-r-0');
        expect(asymFds[1].status, FixedDepositStatus.settled);
        expect(asymFds[1].incomeRecordId, 'inc-l-1');
        expect(asymFds[1].rolloverParentKey, d1.rolloverParentKey);
        expect(asymFds[2].status, FixedDepositStatus.running);
        expect(asymFds[2].moneyMinor, BigInt.from(102414));
        expect(asymFds[2].rolloverParentKey, d2.rolloverParentKey);

        // Reverse asymmetric direction: Local 1-hop, Remote 2-hop
        final remote2Hop = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '定存卡',
              initMinor: 100000,
              balMinor: 102414,
              usedTimes: 2,
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                d0.copyWith(
                  status: FixedDepositStatus.settled,
                  incomeRecordId: 'inc-r-0',
                ),
                d1.copyWith(
                  status: FixedDepositStatus.settled,
                  incomeRecordId: 'inc-r-1',
                ),
                d2,
              ]),
            ),
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'inc-r-0',
              type: RecordType.depositInterest,
              subType: RecordDirection.income,
              moneyMinor: 1200,
              catId: noRef,
              assetId: 1,
              recordTime: due0Ms,
            ),
            _record(
              id: 'inc-r-1',
              type: RecordType.depositInterest,
              subType: RecordDirection.income,
              moneyMinor: 1214,
              catId: noRef,
              assetId: 1,
              recordTime: d1.dueDate,
            ),
          ],
        );
        final mergedRevAsym = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: local1Hop,
          ),
          localTables: local1Hop,
          remoteTables: remote2Hop,
          nowMs: d1.dueDate + 10000,
        );
        expect(mergedRevAsym.merged, isTrue, reason: mergedRevAsym.abortReason);
        expect(mergedRevAsym.mergedTables!['record'], hasLength(2));
        expect(
          mergedRevAsym.mergedTables!['asset']!.single['balance_minor'],
          102414,
        );

        // 3. Single-sided rollover on Local + manual new deposit AND ordinary expense on Remote on same asset!
        final manualNewFd = FixedDepositItem(
          moneyMinor: BigInt.from(50000),
          fromAssetId: noRef,
          updateAssetBalance: true, // recordless Mode B1 (+500.00)
          annualRate: DecimalValue.parse('0.02'),
          periodUnit: DepositPeriodUnit.year,
          periodCount: 1,
          depositDate: due0Ms + 5000,
          dueDate: due0Ms + 31536000000,
          expectedIncomeMinor: BigInt.from(1000),
          currency: 'CNY',
          assetCurrency: 'CNY',
          assetMoneyMinor: BigInt.from(50000),
          baseCurrency: 'CNY',
          baseMoneyMinor: BigInt.from(50000),
          remark: '远端新建定存',
          rolloverMode: FixedDepositRolloverMode.principalOnly,
          status: FixedDepositStatus.running,
        );
        final remoteNewFdAndExpense = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '定存卡（已改名）',
              initMinor: 100000,
              balMinor: 147000, // 1000.00 + 500.00 (Mode B1) - 30.00 (expense)
              usedTimes: 1,
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                d0,
                manualNewFd,
              ]),
            ),
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'remote-coffee',
              moneyMinor: 3000,
              assetId: 1,
              recordTime: due0Ms + 6000,
            ),
          ],
        );
        final mergedSingleSide = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: local1Hop,
          ),
          localTables: local1Hop,
          remoteTables: remoteNewFdAndExpense,
          nowMs: due0Ms + 20000,
        );
        expect(
          mergedSingleSide.merged,
          isTrue,
          reason: mergedSingleSide.abortReason,
        );
        final singleAsset = mergedSingleSide.mergedTables!['asset']!.single;
        expect(singleAsset['name'], '定存卡（已改名）');
        // Exact conservation: 1000.00 + 12.00 (rollover interest) + 500.00 (manualNewFd) - 30.00 (expense) = 1482.00 (148200)!
        // d1 (`updateAssetBalance == false`) contributes 0 to recordlessDepositMinor!
        expect(singleAsset['balance_minor'], 148200);
        final singleFds = decodeFixedDepositList(
          singleAsset['fixed_deposit_info'] as String,
        );
        expect(singleFds, hasLength(3));
        expect(singleFds[0].status, FixedDepositStatus.settled);
        expect(singleFds[0].incomeRecordId, 'inc-l-0');
        expect(singleFds[1].remark, '远端新建定存');
        expect(singleFds[2].rolloverParentKey, d1.rolloverParentKey);
        expect(singleFds[2].moneyMinor, BigInt.from(101200));

        // 4. Duplicate identical root deposits (#0 and #1) rolling over offline on both devices
        final dupBaseList = <FixedDepositItem>[d0, d0.copyWith()];
        final dupIds = computeFixedDepositLineageIdentities(dupBaseList);
        final dupChild0 = tryBuildRolloverChildDeposit(
          parent: dupBaseList[0],
          parentIdentity: dupIds[0],
          hostAssetCurrency: 'CNY',
          rates: cnyRates,
        )!;
        final dupChild1 = tryBuildRolloverChildDeposit(
          parent: dupBaseList[1],
          parentIdentity: dupIds[1],
          hostAssetCurrency: 'CNY',
          rates: cnyRates,
        )!;
        final dupBase = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '双单卡',
              initMinor: 200000,
              balMinor: 200000,
              fixedDepositInfo: encodeFixedDepositList(dupBaseList),
            ),
          ],
        );
        final dupLocal = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '双单卡',
              initMinor: 200000,
              balMinor: 202400,
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                dupBaseList[0].copyWith(
                  status: FixedDepositStatus.settled,
                  incomeRecordId: 'dup-l-0',
                ),
                dupBaseList[1].copyWith(
                  status: FixedDepositStatus.settled,
                  incomeRecordId: 'dup-l-1',
                ),
                dupChild0,
                dupChild1,
              ]),
            ),
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'dup-l-0',
              type: RecordType.depositInterest,
              subType: RecordDirection.income,
              moneyMinor: 1200,
              catId: noRef,
              assetId: 1,
              recordTime: due0Ms,
            ),
            _record(
              id: 'dup-l-1',
              type: RecordType.depositInterest,
              subType: RecordDirection.income,
              moneyMinor: 1200,
              catId: noRef,
              assetId: 1,
              recordTime: due0Ms,
            ),
          ],
        );
        final dupRemote = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '双单卡',
              initMinor: 200000,
              balMinor: 202400,
              fixedDepositInfo: encodeFixedDepositList(<FixedDepositItem>[
                dupBaseList[0].copyWith(
                  status: FixedDepositStatus.settled,
                  incomeRecordId: 'dup-r-0',
                ),
                dupBaseList[1].copyWith(
                  status: FixedDepositStatus.settled,
                  incomeRecordId: 'dup-r-1',
                ),
                dupChild0,
                dupChild1,
              ]),
            ),
          ],
          records: <Map<String, Object?>>[
            _record(
              id: 'dup-r-0',
              type: RecordType.depositInterest,
              subType: RecordDirection.income,
              moneyMinor: 1200,
              catId: noRef,
              assetId: 1,
              recordTime: due0Ms,
            ),
            _record(
              id: 'dup-r-1',
              type: RecordType.depositInterest,
              subType: RecordDirection.income,
              moneyMinor: 1200,
              catId: noRef,
              assetId: 1,
              recordTime: due0Ms,
            ),
          ],
        );
        final mergedDup = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: dupBase,
            localTables: dupLocal,
          ),
          localTables: dupLocal,
          remoteTables: dupRemote,
          nowMs: due0Ms + 1000,
        );
        expect(mergedDup.merged, isTrue, reason: mergedDup.abortReason);
        expect(mergedDup.mergedTables!['record'], hasLength(2));
        expect(
          mergedDup.mergedTables!['asset']!.single['balance_minor'],
          202400,
        );
        expect(
          decodeFixedDepositList(
            mergedDup.mergedTables!['asset']!.single['fixed_deposit_info']
                as String,
          ),
          hasLength(4),
        );

        // 5. Conflict protection when Local modified D0.rolloverMode while Remote auto-rolled over
        final editVsRollover = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: localEditedRollover,
          ),
          localTables: localEditedRollover,
          remoteTables: remote1Hop,
          nowMs: due0Ms + 5000,
        );
        expect(editVsRollover.merged, isFalse);
      },
    );

    test(
      'merges concurrent offline special budgets (budget_type = 3) with colliding auto-increment PKs without false slot conflict or R7 total upscale',
      () {
        final regularTotal = <String, Object?>{
          'id': 1,
          'budget_type': BudgetTypeCode.total,
          'record_cat_id': noRef,
          'amount_minor': '200000', // 2000.00
          'book_id': 1,
          'section': '2026-05',
          'sort': 0,
          'create_date': 1000,
          'remark': null,
          'extra_info': BudgetExtra(
            autoCopy: true,
            forward: false,
            baseMinor: BigInt.from(200000),
          ).toJsonString(),
        };
        final existingSpecial = <String, Object?>{
          'id': 2,
          'budget_type': BudgetTypeCode.special,
          'record_cat_id': noRef,
          'amount_minor': '100000',
          'book_id': 1,
          'section': 'sp_000011112222',
          'sort': 0,
          'create_date': 1100,
          'remark': '备婚专项',
          'extra_info': SpecialBudgetMeta(
            name: '备婚',
            startDate: '2026-01-01',
            endDate: '2026-10-01',
            categoryIds: const [1],
          ).toJsonString(),
        };

        final base = _seedTables(
          budgets: <Map<String, Object?>>[regularTotal, existingSpecial],
        );

        // Local archives existingSpecial (id=2) AND creates a new special budget (id=3, 50000.00)
        final localNewSpecial = <String, Object?>{
          'id': 3,
          'budget_type': BudgetTypeCode.special,
          'record_cat_id': noRef,
          'amount_minor': '5000000', // 50,000.00 (>> regularTotal 2,000.00)
          'book_id': 1,
          'section': 'sp_aaaa1111bbbb',
          'sort': 0,
          'create_date': 2000,
          'remark': '关西五日游',
          'extra_info': SpecialBudgetMeta(
            name: '日本旅行',
            startDate: '2026-05-01',
            endDate: '2026-05-05',
            categoryIds: const [1],
            tagIds: const ['deleted-tag-ok'],
          ).toJsonString(),
        };
        final local = _seedTables(
          budgets: <Map<String, Object?>>[
            regularTotal,
            <String, Object?>{
              ...existingSpecial,
              'extra_info': SpecialBudgetMeta(
                name: '备婚',
                startDate: '2026-01-01',
                endDate: '2026-10-01',
                categoryIds: const [1],
                archived: true,
              ).toJsonString(),
            },
            localNewSpecial,
          ],
        );

        // Verify adding a special budget is NEVER dismissed as pure auto-evolution
        final onlyAddedSpecialLocal = _seedTables(
          budgets: <Map<String, Object?>>[
            regularTotal,
            existingSpecial,
            localNewSpecial,
          ],
        );
        expect(
          isLocalDiffAutoDerivedOnly(
            baseLocalDiff: buildBaseLocalDiffRepresentation(
              baseTables: base,
              localTables: onlyAddedSpecialLocal,
            ),
            localTables: onlyAddedSpecialLocal,
          ),
          isFalse,
        );

        // Remote concurrently creates a DIFFERENT special budget with colliding PK id=3!
        final remoteNewSpecial = <String, Object?>{
          'id': 3,
          'budget_type': BudgetTypeCode.special,
          'record_cat_id': noRef,
          'amount_minor': '8000000', // 80,000.00
          'book_id': 1,
          'section': 'sp_cccc2222dddd',
          'sort': 0,
          'create_date': 2050,
          'remark': '硬装预算',
          'extra_info': SpecialBudgetMeta(
            name: '客厅装修',
            startDate: '2026-05-01',
          ).toJsonString(),
        };
        final remote = _seedTables(
          budgets: <Map<String, Object?>>[
            regularTotal,
            existingSpecial,
            remoteNewSpecial,
          ],
        );

        final res = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: local,
          ),
          localTables: local,
          remoteTables: remote,
          nowMs: DateTime(2026, 5, 2).millisecondsSinceEpoch,
        );
        expect(res.merged, isTrue, reason: res.abortReason);

        final mergedBudgets = res.mergedTables!['budget']!;
        expect(mergedBudgets, hasLength(4));

        // Regular total budget MUST stay 2,000.00 (zero R7 upscale from 50k/80k special budgets!)
        final mergedTotal = mergedBudgets.singleWhere(
          (b) => b['budget_type'] == BudgetTypeCode.total,
        );
        expect('${mergedTotal['amount_minor']}', '200000');

        // Both concurrent special budgets survive with distinct primary keys, plus archived edit on id=2!
        final specials = mergedBudgets
            .where((b) => b['budget_type'] == BudgetTypeCode.special)
            .toList();
        expect(specials, hasLength(3));
        expect(specials.map((b) => b['id']).toSet(), hasLength(3));
        expect(specials.map((b) => b['section']).toSet(), {
          'sp_000011112222',
          'sp_aaaa1111bbbb',
          'sp_cccc2222dddd',
        });
        final mergedArchived = specials.singleWhere(
          (b) => b['section'] == 'sp_000011112222',
        );
        expect(
          SpecialBudgetMeta.fromBudgetRow(
            extraInfo: mergedArchived['extra_info'] as String?,
          ).archived,
          isTrue,
        );
      },
    );

    test(
      'Step D5 deterministically sanitizes concurrent shared-limit mutual cycles, 2-level chains, deleted primaries, and dangling repay_asset while passing Step F health gate',
      () {
        Map<String, Object?> creditCardRow({
          required int id,
          required String name,
          int? sharedLimitAssetId,
          int? repayAssetId,
        }) {
          final ci = CreditInfo()
            ..billDay = 10
            ..repaymentDay = 25
            ..billDayCounted = true
            ..sharedLimitAssetId = sharedLimitAssetId;
          final ex = AssetExtra()..repayAssetId = repayAssetId;
          return <String, Object?>{
            'id': id,
            'name': name,
            'balance_minor': '0',
            'type': AssetType.credit,
            'sub_type': 0,
            'create_date': 1000,
            'sort': id,
            'icon': 'credit_card',
            'remark': null,
            'init_money_minor': '2000000',
            'is_default': false,
            'is_effective_asset': 1,
            'used_times': 0,
            'color': null,
            'status': AssetStatus.active,
            'extra_info': repayAssetId == null ? null : ex.encode(),
            'loan_info': null,
            'credit_info': ci.encode(),
            'fixed_deposit_info': null,
            'group_name': null,
            'currency': 'CNY',
          };
        }

        // Base snapshot:
        // - Normal bank account 2 (will be deleted on Remote)
        // - Credit cards 10, 20 (will form offline mutual cycle 10 -> 20 on Local, 20 -> 10 on Remote)
        // - Credit cards 30, 40, 50 (Local binds 50 -> 40; Remote binds 40 -> 30 -> concurrent 2-level chain 50 -> 40 -> 30)
        // - Credit cards 60, 70 (70 bound to primary 60 and repay_asset=2; Remote deletes 60 and 2!)
        final baseAssets = <Map<String, Object?>>[
          _ordinaryAsset(
            id: 1,
            name: '现金',
            initMinor: 100000,
            balMinor: 100000,
          ),
          _ordinaryAsset(
            id: 2,
            name: '待删储蓄卡',
            initMinor: 50000,
            balMinor: 50000,
          ),
          creditCardRow(id: 10, name: '互绑卡A'),
          creditCardRow(id: 20, name: '互绑卡B'),
          creditCardRow(id: 30, name: '主卡C'),
          creditCardRow(id: 40, name: '中间卡D'),
          creditCardRow(id: 50, name: '叶卡E'),
          creditCardRow(id: 60, name: '待删主卡F'),
          creditCardRow(
            id: 70,
            name: '附属卡G',
            sharedLimitAssetId: 60,
            repayAssetId: 2,
          ),
        ];
        final base = _seedTables(assets: baseAssets);

        // Local edits: 10 -> 20, and 50 -> 40
        final local = _seedTables(
          assets: <Map<String, Object?>>[
            baseAssets[0],
            baseAssets[1],
            creditCardRow(id: 10, name: '互绑卡A', sharedLimitAssetId: 20),
            baseAssets[3],
            baseAssets[4],
            baseAssets[5],
            creditCardRow(id: 50, name: '叶卡E', sharedLimitAssetId: 40),
            baseAssets[7],
            baseAssets[8],
          ],
        );

        // Remote edits: 20 -> 10, 40 -> 30, and deletes bank 2 + primary 60!
        final remote = _seedTables(
          assets: <Map<String, Object?>>[
            baseAssets[0],
            // id: 2 deleted!
            baseAssets[2],
            creditCardRow(id: 20, name: '互绑卡B', sharedLimitAssetId: 10),
            baseAssets[4],
            creditCardRow(id: 40, name: '中间卡D', sharedLimitAssetId: 30),
            baseAssets[6],
            // id: 60 deleted!
            baseAssets[8],
          ],
        );

        final res = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: local,
          ),
          localTables: local,
          remoteTables: remote,
          nowMs: DateTime(2026, 6, 1).millisecondsSinceEpoch,
        );
        expect(res.merged, isTrue, reason: res.abortReason);

        final mergedAssets = {
          for (final a in res.mergedTables!['asset']!) a['id'] as int: a,
        };
        int? sharedOf(int id) => CreditInfo.parse(
          mergedAssets[id]!['credit_info'] as String?,
        ).sharedLimitAssetId;

        // 1. Mutual cycle {10, 20} elects min(10, 20) = 10 as root primary: 10 -> null, 20 -> 10
        expect(sharedOf(10), isNull);
        expect(sharedOf(20), 10);

        // 2. Concurrent 2-level chain 50 -> 40 -> 30 keeps 40 -> 30 and detaches 50 -> null
        expect(sharedOf(30), isNull);
        expect(sharedOf(40), 30);
        expect(sharedOf(50), isNull);

        // 3. Deleted primary 60 & deleted bank 2 clean up 70's share_amt_asset & repay_asset
        expect(mergedAssets.containsKey(60), isFalse);
        expect(mergedAssets.containsKey(2), isFalse);
        expect(sharedOf(70), isNull);
        expect(
          AssetExtra.parse(
            mergedAssets[70]!['extra_info'] as String?,
          ).repayAssetId,
          isNull,
        );
      },
    );

    test(
      'installment exi.ov overrides & standalone balanceAdjust (type=4) edits: non-overlapping 3-way merge conservation vs concurrent conflict guards',
      () {
        final startMs = DateTime(2026, 3, 15).millisecondsSinceEpoch;
        final p1DateMs = startMs;
        final p2DateMs = DateTime(2026, 4, 15).millisecondsSinceEpoch;
        final p3OverrideDateMs = DateTime(2026, 5, 22).millisecondsSinceEpoch;

        final baseExtra = InstallmentExtra()
          ..principalCounted = true
          ..interestCounted = true;
        final instBase = <String, Object?>{
          'id': 8,
          'name': '相机6期分期',
          'cat_id': 1,
          'principal_minor': '60000', // 600.00 -> 100.00 * 6
          'periods': 6,
          'charge_minor': '3000', // 30.00 -> 5.00 * 6
          'charge_way': InstallmentChargeWay.perPeriod,
          'remainder_in': InstallmentRemainderIn.lastPeriod,
          'cal_way': InstallmentCalWay.halfUp2,
          'start_date': startMs,
          'asset_id': 2,
          'next_period': 2,
          'next_period_date': p2DateMs,
          'credited': '[1]',
          'book_id': 1,
          'exclude_budget': false,
          'exclude_ex_in': false,
          'create_date': startMs,
          'tags': null,
          'images': null,
          'exi': baseExtra.encode(),
        };
        final ccBaseInfo = syncCreditInfoInstallment(
          currentCreditInfoJson:
              (CreditInfo()
                    ..billDay = 10
                    ..repaymentDay = 28)
                  .encode(),
          installmentId: 8,
          remainingPrincipalMinor: BigInt.from(50000),
          remainingFeeMinor: BigInt.from(2500),
          isFinished: false,
          principalCounted: true,
          interestCounted: true,
        );
        final ccBase = <String, Object?>{
          'id': 2,
          'name': '招行信用卡',
          'balance_minor': '-10500', // period 1 posted (-100 - 5)
          'type': AssetType.credit,
          'sub_type': 0,
          'create_date': 1000,
          'sort': 2,
          'icon': 'credit_card',
          'remark': null,
          'init_money_minor': '3000000',
          'is_default': false,
          'is_effective_asset': 1,
          'used_times': 2,
          'color': null,
          'status': AssetStatus.active,
          'extra_info': null,
          'loan_info': null,
          'credit_info': ccBaseInfo,
          'fixed_deposit_info': null,
          'group_name': null,
          'currency': 'CNY',
        };
        final p1Recs = <Map<String, Object?>>[
          _record(
            id: 'inst8-p1',
            moneyMinor: 10000,
            assetId: 2,
            recordTime: p1DateMs,
            installment: formatInstallmentRecordKey(8, 1),
          ),
          _record(
            id: 'inst8-f1',
            type: RecordType.fee,
            subType: RecordDirection.expense,
            moneyMinor: 500,
            catId: noRef,
            assetId: 2,
            recordTime: p1DateMs,
            installment: formatInstallmentRecordKey(8, 1),
          ),
        ];

        final base = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 100000,
              balMinor: 105000, // 1000.00 + 50.00 legacy adj
            ),
            ccBase,
          ],
          installments: <Map<String, Object?>>[instBase],
          records: <Map<String, Object?>>[
            ...p1Recs,
            // Legacy balanceAdjust on asset 1 with from_asset_id == noRef, asset_id == 1
            _record(
              id: 'legacy-adj-1',
              type: RecordType.balanceAdjust,
              subType: RecordDirection.none,
              moneyMinor: 5000,
              catId: noRef,
              assetId: 1,
              fromAssetId: noRef,
              recordTime: startMs,
            ),
          ],
        );

        // 1. Local overrides period 5 (+2000 principal -> 12000, period 6 -> 8000) & period 3 date,
        //    AND edits standalone balanceAdjust on asset 1 from +50.00 to +120.00 (normalizing from_asset_id=1, asset_id=-1).
        var ovRes = applyInstallmentPeriodOverride(
          installmentId: 8,
          principalMinor: BigInt.from(60000),
          periods: 6,
          chargeMinor: BigInt.from(3000),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[1],
          livePeriods: const <int>{1},
          extra: baseExtra,
          period: 5,
          newPrincipalMinor: BigInt.from(12000),
          newFeeMinor: BigInt.from(500),
          newPlannedDateMs: DateTime(2026, 7, 15).millisecondsSinceEpoch,
          currentNextPeriod: 2,
        );
        ovRes = applyInstallmentPeriodOverride(
          installmentId: 8,
          principalMinor: BigInt.from(60000),
          periods: 6,
          chargeMinor: BigInt.from(3000),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[1],
          livePeriods: const <int>{1},
          extra: ovRes.extra,
          period: 3,
          newPrincipalMinor: BigInt.from(10000),
          newFeeMinor: BigInt.from(500),
          newPlannedDateMs: p3OverrideDateMs,
          currentNextPeriod: 2,
        );

        final localNonOverlap = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 100000,
              balMinor: 112000, // 1000.00 + 120.00 edited adj
            ),
            ccBase,
          ],
          installments: <Map<String, Object?>>[
            <String, Object?>{...instBase, 'exi': ovRes.extra.encode()},
          ],
          records: <Map<String, Object?>>[
            ...p1Recs,
            _record(
              id: 'legacy-adj-1',
              type: RecordType.balanceAdjust,
              subType: RecordDirection.none,
              moneyMinor: 12000,
              catId: noRef,
              assetId: noRef,
              fromAssetId: 1,
              recordTime: startMs + 500,
              remark: '编辑后平账',
            ),
          ],
        );

        // Manual override of exi.ov is NOT auto-derived!
        expect(
          isLocalDiffAutoDerivedOnly(
            baseLocalDiff: buildBaseLocalDiffRepresentation(
              baseTables: base,
              localTables: localNonOverlap,
            ),
            localTables: localNonOverlap,
          ),
          isFalse,
        );

        // Remote posts untouched period 2 on credit card 2 (does NOT touch asset 1!)
        final remotePostedP2 = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 100000,
              balMinor: 105000,
            ),
            <String, Object?>{
              ...ccBase,
              'balance_minor': '-21000',
              'credit_info': syncCreditInfoInstallment(
                currentCreditInfoJson: ccBaseInfo,
                installmentId: 8,
                remainingPrincipalMinor: BigInt.from(40000),
                remainingFeeMinor: BigInt.from(2000),
                isFinished: false,
                principalCounted: true,
                interestCounted: true,
              ),
            },
          ],
          installments: <Map<String, Object?>>[
            <String, Object?>{
              ...instBase,
              'credited': '[1,2]',
              'next_period': 3,
              'next_period_date': DateTime(2026, 5, 15).millisecondsSinceEpoch,
            },
          ],
          records: <Map<String, Object?>>[
            ...p1Recs,
            _record(
              id: 'legacy-adj-1',
              type: RecordType.balanceAdjust,
              subType: RecordDirection.none,
              moneyMinor: 5000,
              catId: noRef,
              assetId: 1,
              fromAssetId: noRef,
              recordTime: startMs,
            ),
            _record(
              id: 'inst8-p2',
              moneyMinor: 10000,
              assetId: 2,
              recordTime: p2DateMs,
              installment: formatInstallmentRecordKey(8, 2),
            ),
            _record(
              id: 'inst8-f2',
              type: RecordType.fee,
              subType: RecordDirection.expense,
              moneyMinor: 500,
              catId: noRef,
              assetId: 2,
              recordTime: p2DateMs,
              installment: formatInstallmentRecordKey(8, 2),
            ),
          ],
        );

        final mergedClean = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: localNonOverlap,
          ),
          localTables: localNonOverlap,
          remoteTables: remotePostedP2,
          nowMs: p2DateMs + 10000,
        );
        expect(mergedClean.merged, isTrue, reason: mergedClean.abortReason);

        final mergedAssets = {
          for (final a in mergedClean.mergedTables!['asset']!)
            a['id'] as int: a,
        };
        // Asset 1 has edited +120.00 balanceAdjust -> 1120.00 (112000 minor)!
        expect(mergedAssets[1]!['balance_minor'], 112000);
        // Credit card 2 has periods 1 & 2 posted (-210.00) and remaining uncredited 400.00 + 20.00 = 420.00!
        expect(mergedAssets[2]!['balance_minor'], -21000);
        final mergedCi = CreditInfo.parse(
          mergedAssets[2]!['credit_info'] as String?,
        );
        expect(mergedCi.installments!.single.principal, BigInt.from(40000));
        expect(mergedCi.installments!.single.interest, BigInt.from(2000));

        // Step D3 recomputed next_period_date using Local's period 3 date override!
        final mergedInst = mergedClean.mergedTables!['installment']!.single;
        expect(mergedInst['credited'], '[1,2]');
        expect(mergedInst['next_period'], 3);
        expect(mergedInst['next_period_date'], p3OverrideDateMs);
        final mergedOv = InstallmentExtra.parse(
          mergedInst['exi'] as String?,
        ).periodOverrides;
        expect(mergedOv[5]!.principalMinor, BigInt.from(12000));
        expect(mergedOv[6]!.principalMinor, BigInt.from(8000));

        // 2. Concurrent conflict A: Local overrides period 2 amount while Remote posts period 2 -> ABORTS!
        final ovP2Amt = applyInstallmentPeriodOverride(
          installmentId: 8,
          principalMinor: BigInt.from(60000),
          periods: 6,
          chargeMinor: BigInt.from(3000),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[1],
          livePeriods: const <int>{1},
          extra: baseExtra,
          period: 2,
          newPrincipalMinor: BigInt.from(15000),
          newFeeMinor: BigInt.from(500),
          newPlannedDateMs: p2DateMs,
          currentNextPeriod: 2,
        );
        final localOvP2Amt = _seedTables(
          assets: base['asset'],
          installments: <Map<String, Object?>>[
            <String, Object?>{...instBase, 'exi': ovP2Amt.extra.encode()},
          ],
          records: base['record'],
        );
        final abortAmt = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: localOvP2Amt,
          ),
          localTables: localOvP2Amt,
          remoteTables: remotePostedP2,
          nowMs: p2DateMs + 10000,
        );
        expect(abortAmt.merged, isFalse);

        // 3. Concurrent conflict B: Local overrides ONLY period 2 planned date while Remote posts period 2 -> ABORTS!
        final ovP2Date = applyInstallmentPeriodOverride(
          installmentId: 8,
          principalMinor: BigInt.from(60000),
          periods: 6,
          chargeMinor: BigInt.from(3000),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[1],
          livePeriods: const <int>{1},
          extra: baseExtra,
          period: 2,
          newPrincipalMinor: BigInt.from(10000),
          newFeeMinor: BigInt.from(500),
          newPlannedDateMs: DateTime(2026, 4, 25).millisecondsSinceEpoch,
          currentNextPeriod: 2,
        );
        final localOvP2Date = _seedTables(
          assets: base['asset'],
          installments: <Map<String, Object?>>[
            <String, Object?>{
              ...instBase,
              'next_period_date': DateTime(2026, 4, 25).millisecondsSinceEpoch,
              'exi': ovP2Date.extra.encode(),
            },
          ],
          records: base['record'],
        );
        final abortDate = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: localOvP2Date,
          ),
          localTables: localOvP2Date,
          remoteTables: remotePostedP2,
          nowMs: p2DateMs + 10000,
        );
        expect(abortDate.merged, isFalse);

        // Reverse direction (Local posted P2, Remote overrode P2 date) -> ALSO ABORTS!
        final abortRev = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: remotePostedP2,
          ),
          localTables: remotePostedP2,
          remoteTables: localOvP2Date,
          nowMs: p2DateMs + 10000,
        );
        expect(abortRev.merged, isFalse);

        // 4. Concurrent conflict C: Local edits standalone balanceAdjust on asset 1 while Remote spends on asset 1 -> ABORTS!
        final remoteSpendAsset1 = _seedTables(
          assets: <Map<String, Object?>>[
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 100000,
              balMinor: 102000,
            ),
            ccBase,
          ],
          installments: base['installment'],
          records: <Map<String, Object?>>[
            ...base['record']!,
            _record(
              id: 'r-spend-1',
              moneyMinor: 3000,
              assetId: 1,
              recordTime: p2DateMs,
            ),
          ],
        );
        final abortAdjSameAsset = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: localNonOverlap,
          ),
          localTables: localNonOverlap,
          remoteTables: remoteSpendAsset1,
          nowMs: p2DateMs + 10000,
        );
        expect(abortAdjSameAsset.merged, isFalse);

        // 5. Identical exi.ov on BOTH sides (Period 3 = 120.00, Period 6 = 80.00) while Local posts
        //    Period 3 (120.00 + 5.00) and Remote posts Period 2 (100.00 + 5.00) -> MERGES CLEANLY!
        final agreedOv = applyInstallmentPeriodOverride(
          installmentId: 8,
          principalMinor: BigInt.from(60000),
          periods: 6,
          chargeMinor: BigInt.from(3000),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[1],
          livePeriods: const <int>{1},
          extra: baseExtra,
          period: 3,
          newPrincipalMinor: BigInt.from(12000),
          newFeeMinor: BigInt.from(500),
          newPlannedDateMs: DateTime(2026, 5, 15).millisecondsSinceEpoch,
          currentNextPeriod: 2,
        );
        final p3DateMs = DateTime(2026, 5, 15).millisecondsSinceEpoch;
        final localAgreedPostP3 = _seedTables(
          assets: <Map<String, Object?>>[
            base['asset']!.first,
            <String, Object?>{
              ...ccBase,
              'balance_minor': '-23000', // -105.00 - 125.00
              'credit_info': syncCreditInfoInstallment(
                currentCreditInfoJson: ccBaseInfo,
                installmentId: 8,
                remainingPrincipalMinor: BigInt.from(38000),
                remainingFeeMinor: BigInt.from(2000),
                isFinished: false,
                principalCounted: true,
                interestCounted: true,
              ),
            },
          ],
          installments: <Map<String, Object?>>[
            <String, Object?>{
              ...instBase,
              'credited': '[1,3]',
              'exi': agreedOv.extra.encode(),
            },
          ],
          records: <Map<String, Object?>>[
            ...base['record']!,
            _record(
              id: 'inst8-p3',
              moneyMinor: 12000,
              assetId: 2,
              recordTime: p3DateMs,
              installment: formatInstallmentRecordKey(8, 3),
            ),
            _record(
              id: 'inst8-f3',
              type: RecordType.fee,
              subType: RecordDirection.expense,
              moneyMinor: 500,
              catId: noRef,
              assetId: 2,
              recordTime: p3DateMs,
              installment: formatInstallmentRecordKey(8, 3),
            ),
          ],
        );
        final remoteAgreedPostP2 = _seedTables(
          assets: remotePostedP2['asset'],
          installments: <Map<String, Object?>>[
            <String, Object?>{
              ...remotePostedP2['installment']!.single,
              'exi': agreedOv.extra.encode(),
            },
          ],
          records: remotePostedP2['record'],
        );
        final mergedAgreed = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base,
            localTables: localAgreedPostP3,
          ),
          localTables: localAgreedPostP3,
          remoteTables: remoteAgreedPostP2,
          nowMs: p3DateMs + 10000,
        );
        expect(mergedAgreed.merged, isTrue, reason: mergedAgreed.abortReason);
        final agreedCc = mergedAgreed.mergedTables!['asset']!.firstWhere(
          (a) => a['id'] == 2,
        );
        // Posted P1 (105) + P2 (105) + P3 (125) = -335.00; remaining P4 (105) + P5 (105) + P6 (85) = 295.00 -> total 630.00!
        expect(agreedCc['balance_minor'], -33500);
        final agreedCi = CreditInfo.parse(agreedCc['credit_info'] as String?);
        expect(agreedCi.installments!.single.principal, BigInt.from(28000));
        expect(agreedCi.installments!.single.interest, BigInt.from(1500));
      },
    );

    test(
      '3-way merge preserves deposit settlement deduction fields and Step D5 strips dangling ded_rid/ded_m when peer deletes deduction expense bill',
      () {
        const t0 = 1700000000000;
        const tSettle = 1705000000000;

        Map<String, Object?> depositAsset({
          required int status,
          required int balMinor,
          required LoanInfo loanInfo,
          String? remark,
        }) => <String, Object?>{
          'id': 10,
          'name': '租房押金',
          'balance_minor': encodeMinorJson(BigInt.from(balMinor)),
          'type': AssetType.debt,
          'sub_type': AssetType.debtLend,
          'create_date': t0,
          'sort': -1,
          'icon': '',
          'remark': remark,
          'init_money_minor': encodeMinorJson(BigInt.from(500000)),
          'is_default': false,
          'is_effective_asset': 0,
          'used_times': 1,
          'color': null,
          'status': status,
          'extra_info': null,
          'loan_info': loanInfo.encode(),
          'credit_info': null,
          'fixed_deposit_info': null,
          'group_name': null,
          'currency': null,
        };

        final activeLoanInfo = LoanInfo(
          schemaVersion: 2,
          startDate: t0,
          endDate: tSettle,
          totalDebtMoneyMinor: BigInt.from(500000),
          isDeposit: true,
          currencyPositions: [
            LoanCurrencyPosition(
              currencyCode: 'CNY',
              principalBalanceMinor: BigInt.from(500000),
              totalPrincipalMinor: BigInt.from(500000),
            ),
          ],
        );
        final lendRec = _record(
          id: 'dep-out-1',
          type: RecordType.lendOut,
          moneyMinor: 500000,
          catId: noRef,
          assetId: noRef,
          fromAssetId: 1,
          toAssetId: 10,
          recordTime: t0 + 1,
        );

        // Phase 1: Base has active deposit 5000 (bank 10000 -> 5000).
        // Local settles deposit (refund 4800 -> bank 9800, deduct 200 as expense `ded-exp-1`);
        // Remote records an unrelated 100 expense on bank (5000 -> 4900).
        final base1 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 500000,
            ),
            depositAsset(
              status: AssetStatus.active,
              balMinor: 500000,
              loanInfo: activeLoanInfo,
            ),
          ],
          assetBooks: [
            const <String, Object?>{'asset_id': 10, 'book_id': 1},
          ],
          records: [lendRec],
        );

        final settledLoanInfo = LoanInfo(
          schemaVersion: 2,
          startDate: t0,
          endDate: tSettle,
          totalDebtMoneyMinor: BigInt.from(500000),
          manualSettled: true,
          settledSnapshotMinor: BigInt.from(20000),
          settledCurrencyCode: 'CNY',
          settledAtMs: tSettle,
          isDeposit: true,
          deductionRecordId: 'ded-exp-1',
          deductionMinor: BigInt.from(20000),
          currencyPositions: [
            LoanCurrencyPosition(
              currencyCode: 'CNY',
              principalBalanceMinor: BigInt.from(20000),
              totalPrincipalMinor: BigInt.from(500000),
            ),
          ],
        );
        final refundRec = _record(
          id: 'dep-ref-1',
          type: RecordType.collect,
          moneyMinor: 480000,
          catId: noRef,
          assetId: noRef,
          fromAssetId: 10,
          toAssetId: 1,
          recordTime: tSettle + 1,
        );
        final dedExpRec = _record(
          id: 'ded-exp-1',
          type: RecordType.expense,
          moneyMinor: 20000,
          catId: 1,
          assetId: noRef,
          recordTime: tSettle + 2,
          remark: '租房押金押金扣损',
        );

        final local1 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 980000,
            ),
            depositAsset(
              status: AssetStatus.settled,
              balMinor: 0,
              loanInfo: settledLoanInfo,
            ),
          ],
          assetBooks: base1['asset_book'],
          records: [lendRec, refundRec, dedExpRec],
        );
        final remote1 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 490000,
            ),
            depositAsset(
              status: AssetStatus.active,
              balMinor: 500000,
              loanInfo: activeLoanInfo,
            ),
          ],
          assetBooks: base1['asset_book'],
          records: [
            lendRec,
            _record(
              id: 'other-exp-1',
              type: RecordType.expense,
              moneyMinor: 10000,
              catId: 1,
              assetId: 1,
              recordTime: tSettle + 100,
            ),
          ],
        );

        final merge1 = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base1,
            localTables: local1,
          ),
          localTables: local1,
          remoteTables: remote1,
          nowMs: tSettle + 1000,
        );
        expect(merge1.merged, isTrue, reason: merge1.abortReason);
        final m1Assets = {
          for (final a in merge1.mergedTables!['asset']!) a['id'] as int: a,
        };
        // Bank: 10000 - 5000 + 4800 - 100 = 9700.00!
        expect(m1Assets[1]!['balance_minor'], 970000);
        expect(m1Assets[10]!['status'], AssetStatus.settled);
        expect(m1Assets[10]!['balance_minor'], 0);
        final m1Info = LoanInfo.parse(m1Assets[10]!['loan_info'] as String?);
        expect(m1Info.isDeposit, isTrue);
        expect(m1Info.manualSettled, isTrue);
        expect(m1Info.deductionRecordId, 'ded-exp-1');
        expect(m1Info.deductionMinor, BigInt.from(20000));

        // Phase 2 (Step D5): Starting from `local1` as Base, Local edits deposit
        // remark while Remote deletes `ded-exp-1` (and strips ded_rid/ded_m).
        final local2 = _seedTables(
          assets: [
            local1['asset']![0],
            depositAsset(
              status: AssetStatus.settled,
              balMinor: 0,
              loanInfo: settledLoanInfo,
              remark: '已退租存档',
            ),
          ],
          assetBooks: local1['asset_book'],
          records: local1['record'],
        );
        final remote2 = _seedTables(
          assets: [
            local1['asset']![0],
            depositAsset(
              status: AssetStatus.settled,
              balMinor: 0,
              loanInfo: settledLoanInfo.copyWith(clearDeduction: true),
            ),
          ],
          assetBooks: local1['asset_book'],
          records: [lendRec, refundRec],
        );

        final merge2 = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: local1,
            localTables: local2,
          ),
          localTables: local2,
          remoteTables: remote2,
          nowMs: tSettle + 5000,
        );
        expect(merge2.merged, isTrue, reason: merge2.abortReason);
        final m2Dep = merge2.mergedTables!['asset']!.firstWhere(
          (a) => a['id'] == 10,
        );
        expect(m2Dep['remark'], '已退租存档');
        expect(m2Dep['status'], AssetStatus.settled);
        expect(m2Dep['balance_minor'], 0);
        final m2Info = LoanInfo.parse(m2Dep['loan_info'] as String?);
        expect(m2Info.isDeposit, isTrue);
        expect(m2Info.manualSettled, isTrue);
        expect(m2Info.deductionRecordId, isNull);
        expect(m2Info.deductionMinor, isNull);

        // Phase 3: Reopen -> re-settle cycle on Local (`settled -> settled` with new
        // settledAtMs & new ded_rid) vs concurrent principal modification on Remote
        // MUST abort into conflict protection (`hasDebtManualSettleCollision`), AND
        // computeSyncConflictComparison links `ded_rid` to host deposit 10 for privacy masking!
        final resettledInfo = settledLoanInfo.copyWith(
          settledAtMs: tSettle + 9000,
          settledSnapshotMinor: BigInt.from(10000),
          deductionRecordId: 'ded-exp-2',
          deductionMinor: BigInt.from(10000),
        );
        final dedExpRec2 = _record(
          id: 'ded-exp-2',
          type: RecordType.expense,
          moneyMinor: 10000,
          catId: 1,
          assetId: noRef,
          recordTime: tSettle + 9002,
          remark: '二次结算扣损',
        );
        final refundRecExtra = _record(
          id: 'dep-ref-2',
          type: RecordType.collect,
          moneyMinor: 10000,
          catId: noRef,
          assetId: noRef,
          fromAssetId: 10,
          toAssetId: 1,
          recordTime: tSettle + 9001,
        );
        final local3 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 990000,
            ),
            depositAsset(
              status: AssetStatus.settled,
              balMinor: 0,
              loanInfo: resettledInfo,
            ),
          ],
          assetBooks: local1['asset_book'],
          records: [lendRec, refundRec, refundRecExtra, dedExpRec2],
        );
        final editedLendRec = Map<String, Object?>.of(lendRec)
          ..['money_minor'] = 600000;
        final remote3 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 880000,
            ),
            depositAsset(
              status: AssetStatus.settled,
              balMinor: 0,
              loanInfo: settledLoanInfo.copyWith(
                totalDebtMoneyMinor: BigInt.from(600000),
              ),
            ),
          ],
          assetBooks: local1['asset_book'],
          records: [editedLendRec, refundRec, dedExpRec],
        );
        final merge3 = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: local1,
            localTables: local3,
          ),
          localTables: local3,
          remoteTables: remote3,
          nowMs: tSettle + 10000,
        );
        expect(merge3.merged, isFalse);

        final cmp = computeSyncConflictComparison(
          localDeviceName: '本机',
          localTables: local3,
          remoteTables: remote3,
        );
        final dedSample = cmp.localSampleBills.firstWhere(
          (b) => b.recordId == 'ded-exp-2',
        );
        expect(dedSample.assetId, 10);

        // Phase 4: Two offline devices concurrently running full-deduction
        // `settleDeposit(refund = 0)` (`ded-A` vs `ded-B`, zero `type = 8` principal
        // records on either side) MUST abort into conflict protection instead of
        // silently keeping two duplicate deduction expense bills!
        final fullDedLoanA = activeLoanInfo.copyWith(
          manualSettled: true,
          settledSnapshotMinor: BigInt.from(500000),
          settledCurrencyCode: 'CNY',
          settledAtMs: tSettle,
          deductionRecordId: 'ded-full-a',
          deductionMinor: BigInt.from(500000),
        );
        final fullDedLoanB = activeLoanInfo.copyWith(
          manualSettled: true,
          settledSnapshotMinor: BigInt.from(500000),
          settledCurrencyCode: 'CNY',
          settledAtMs: tSettle,
          deductionRecordId: 'ded-full-b',
          deductionMinor: BigInt.from(500000),
        );
        final local4 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 500000,
            ),
            depositAsset(
              status: AssetStatus.settled,
              balMinor: 0,
              loanInfo: fullDedLoanA,
            ),
          ],
          assetBooks: base1['asset_book'],
          records: [
            lendRec,
            _record(
              id: 'ded-full-a',
              type: RecordType.expense,
              moneyMinor: 500000,
              catId: 1,
              assetId: noRef,
              recordTime: tSettle + 2,
              remark: '本机全额扣损',
            ),
          ],
        );
        final remote4 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 500000,
            ),
            depositAsset(
              status: AssetStatus.settled,
              balMinor: 0,
              loanInfo: fullDedLoanB,
            ),
          ],
          assetBooks: base1['asset_book'],
          records: [
            lendRec,
            _record(
              id: 'ded-full-b',
              type: RecordType.expense,
              moneyMinor: 500000,
              catId: 1,
              assetId: noRef,
              recordTime: tSettle + 2,
              remark: '远端全额扣损',
            ),
          ],
        );
        final merge4 = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base1,
            localTables: local4,
          ),
          localTables: local4,
          remoteTables: remote4,
          nowMs: tSettle + 1000,
        );
        expect(merge4.merged, isFalse);

        // Phase 5: Two offline devices concurrently converting partial `ded_list`
        // amounts within total principal (`2000.00` + `1500.00` on `5000.00`)
        // converge cleanly to `1500.00` remaining and sync edited `record_time`.
        final expA = _record(
          id: 'ded-list-a',
          type: RecordType.expense,
          moneyMinor: 200000,
          catId: 1,
          assetId: noRef,
          recordTime: tSettle + 5000,
          remark: '本机部分抵扣',
        );
        final expB = _record(
          id: 'ded-list-b',
          type: RecordType.expense,
          moneyMinor: 150000,
          catId: 1,
          assetId: noRef,
          recordTime: tSettle + 8000,
          remark: '远端部分抵扣',
        );
        final loanPartA = activeLoanInfo.copyWith(
          expenseEntries: [
            DepositExpenseEntry(
              recordId: 'ded-list-a',
              amountMinor: BigInt.from(200000),
              timeMs: tSettle,
            ),
          ],
        );
        final loanPartB = activeLoanInfo.copyWith(
          expenseEntries: [
            DepositExpenseEntry(
              recordId: 'ded-list-b',
              amountMinor: BigInt.from(150000),
              timeMs: tSettle + 8000,
            ),
          ],
        );
        final local5 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 500000,
            ),
            depositAsset(
              status: AssetStatus.active,
              balMinor: 300000,
              loanInfo: loanPartA,
            ),
          ],
          assetBooks: base1['asset_book'],
          records: [lendRec, expA],
        );
        final remote5 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 500000,
            ),
            depositAsset(
              status: AssetStatus.active,
              balMinor: 350000,
              loanInfo: loanPartB,
            ),
          ],
          assetBooks: base1['asset_book'],
          records: [lendRec, expB],
        );
        final merge5 = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base1,
            localTables: local5,
          ),
          localTables: local5,
          remoteTables: remote5,
          nowMs: tSettle + 9000,
        );
        expect(merge5.merged, isTrue);
        final mergedDep5 = merge5.mergedTables!['asset']!.firstWhere(
          (a) => a['id'] == 10,
        );
        expect(mergedDep5['status'], AssetStatus.active);
        expect(mergedDep5['balance_minor'], 150000);
        final mergedInfo5 = LoanInfo.parse(mergedDep5['loan_info'] as String?);
        expect(mergedInfo5.allDeductionRecordIds, {'ded-list-a', 'ded-list-b'});
        expect(
          mergedInfo5.expenseEntries
              .firstWhere((e) => e.recordId == 'ded-list-a')
              .timeMs,
          tSettle + 5000,
        );

        // Phase 6: Concurrent direct manual settle (`s = true`, no `ded_rid`) on Local
        // vs partial `ded_list` conversion on Remote MUST abort into conflict protection!
        final directManualSettleLoan = activeLoanInfo.copyWith(
          manualSettled: true,
          settledSnapshotMinor: BigInt.from(500000),
          settledCurrencyCode: 'CNY',
          settledAtMs: tSettle,
        );
        final local6 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 500000,
            ),
            depositAsset(
              status: AssetStatus.settled,
              balMinor: 0,
              loanInfo: directManualSettleLoan,
            ),
          ],
          assetBooks: base1['asset_book'],
          records: [lendRec],
        );
        final merge6 = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base1,
            localTables: local6,
          ),
          localTables: local6,
          remoteTables: remote5,
          nowMs: tSettle + 9000,
        );
        expect(merge6.merged, isFalse);
        final cmp6 = computeSyncConflictComparison(
          localDeviceName: '本机',
          localTables: local6,
          remoteTables: remote5,
        );
        expect(
          cmp6.remoteSampleBills
              .firstWhere((b) => b.recordId == 'ded-list-b')
              .assetId,
          10,
        );

        // Phase 7: Base already has `ded-list-a` (`2000.00`); Device A edits
        // `ded-list-a` (`record_time` + switches `expense -> reimbursable`),
        // while Device B adds a second partial conversion `ded-list-b` (`1500.00`).
        final base7 = local5;
        final expAReimbEdited = _record(
          id: 'ded-list-a',
          type: RecordType.reimbursable,
          subType: RecordDirection.expense,
          moneyMinor: 200000,
          catId: 1,
          assetId: noRef,
          recordTime: tSettle + 12000,
          remark: '本机部分抵扣（改报销垫付）',
        );
        final local7 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 500000,
            ),
            depositAsset(
              status: AssetStatus.active,
              balMinor: 300000,
              loanInfo: loanPartA.withUpdatedExpenseEntryTime(
                'ded-list-a',
                tSettle + 12000,
              )!,
            ),
          ],
          assetBooks: base1['asset_book'],
          records: [lendRec, expAReimbEdited],
        );
        final remote7 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 500000,
            ),
            depositAsset(
              status: AssetStatus.active,
              balMinor: 150000,
              loanInfo: activeLoanInfo.copyWith(
                expenseEntries: [
                  ...loanPartA.expenseEntries,
                  ...loanPartB.expenseEntries,
                ],
              ),
            ),
          ],
          assetBooks: base1['asset_book'],
          records: [lendRec, expA, expB],
        );
        final merge7 = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base7,
            localTables: local7,
          ),
          localTables: local7,
          remoteTables: remote7,
          nowMs: tSettle + 15000,
        );
        expect(merge7.merged, isTrue);
        final mergedRecA7 = merge7.mergedTables!['record']!.firstWhere(
          (r) => r['record_id'] == 'ded-list-a',
        );
        expect(mergedRecA7['type'], RecordType.reimbursable);
        expect(mergedRecA7['record_time'], tSettle + 12000);
        final mergedDep7 = merge7.mergedTables!['asset']!.firstWhere(
          (a) => a['id'] == 10,
        );
        expect(mergedDep7['balance_minor'], 150000);
        final mergedInfo7 = LoanInfo.parse(mergedDep7['loan_info'] as String?);
        expect(mergedInfo7.allDeductionRecordIds, {'ded-list-a', 'ded-list-b'});
        expect(
          mergedInfo7.expenseEntries
              .firstWhere((e) => e.recordId == 'ded-list-a')
              .timeMs,
          tSettle + 12000,
        );

        // Phase 8: Base settled via `ded_list + settleDeposit (ded_rid)`:
        // Device A deletes `ded_rid` (keeping `s = true` per R6) while Device B
        // deletes `ded_list` (promoting `ded_rid` & setting `s = false`) ->
        // MUST abort into conflict protection, AND multi-host deposit sample
        // bills propagate `touchesHiddenAsset` & `relatedAssetIds`!
        final finalDedRec = _record(
          id: 'ded-final-r2',
          type: RecordType.expense,
          moneyMinor: 300000,
          catId: 1,
          assetId: noRef,
          recordTime: tSettle + 9002,
          remark: '尾款扣损',
        );
        final mixedBaseLoan = loanPartA.copyWith(
          manualSettled: true,
          settledSnapshotMinor: BigInt.from(300000),
          settledCurrencyCode: 'CNY',
          settledAtMs: tSettle + 9000,
          deductionRecordId: 'ded-final-r2',
          deductionMinor: BigInt.from(300000),
        );
        final base8 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 500000,
            ),
            depositAsset(
              status: AssetStatus.settled,
              balMinor: 0,
              loanInfo: mixedBaseLoan,
            ),
          ],
          assetBooks: base1['asset_book'],
          records: [lendRec, expA, finalDedRec],
        );
        final strippedLocal8 = stripDeletedDeductionRecordsDetailed(
          mixedBaseLoan.encode(),
          {'ded-final-r2'},
        )!;
        final local8 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 500000,
            ),
            depositAsset(
              status: AssetStatus.settled,
              balMinor: 0,
              loanInfo: LoanInfo.parse(strippedLocal8.encodedLoanInfo),
            ),
          ],
          assetBooks: base1['asset_book'],
          records: [lendRec, expA],
        );
        final strippedRemote8 = stripDeletedDeductionRecordsDetailed(
          mixedBaseLoan.encode(),
          {'ded-list-a'},
          liveRecordTimesById: {'ded-final-r2': tSettle + 9002},
        )!;
        final remote8 = _seedTables(
          assets: [
            _ordinaryAsset(
              id: 1,
              name: '储蓄卡',
              initMinor: 1000000,
              balMinor: 500000,
            ),
            depositAsset(
              status: AssetStatus.active,
              balMinor: 200000,
              loanInfo: LoanInfo.parse(strippedRemote8.encodedLoanInfo),
            ),
            <String, Object?>{
              ...depositAsset(
                status: AssetStatus.hidden,
                balMinor: 0,
                loanInfo: LoanInfo(
                  startDate: activeLoanInfo.startDate,
                  isDeposit: true,
                  expenseEntries: [
                    DepositExpenseEntry(
                      recordId: 'ded-final-r2',
                      amountMinor: BigInt.from(300000),
                      timeMs: tSettle + 9000,
                    ),
                  ],
                ),
              ),
              'id': 11,
              'name': '隐藏押金副本',
            },
          ],
          assetBooks: base1['asset_book'],
          records: [lendRec, finalDedRec],
        );
        final merge8 = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: base8,
            localTables: local8,
          ),
          localTables: local8,
          remoteTables: remote8,
          nowMs: tSettle + 20000,
        );
        expect(merge8.merged, isFalse);
        final cmp8 = computeSyncConflictComparison(
          localDeviceName: '本机',
          localTables: local8,
          remoteTables: remote8,
        );
        final multiHostSample = cmp8.remoteSampleBills.firstWhere(
          (b) => b.recordId == 'ded-final-r2',
        );
        expect(multiHostSample.touchesHiddenAsset, isTrue);
        expect(multiHostSample.relatedAssetIds, containsAll(<int>[10, 11]));
      },
    );
  });
}
