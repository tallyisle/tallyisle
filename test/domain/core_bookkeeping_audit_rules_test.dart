import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/ledger/effects.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/annual_report.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/asset_trend.dart';
import 'package:tallyisle/domain/rules/auto_map_rules.dart';
import 'package:tallyisle/domain/rules/batch_edit_rules.dart';
import 'package:tallyisle/domain/rules/budget_rules.dart';
import 'package:tallyisle/domain/rules/calendar.dart';
import 'package:tallyisle/domain/rules/category_stats.dart';
import 'package:tallyisle/domain/rules/category_transfer_rules.dart';
import 'package:tallyisle/domain/rules/cloud_sync_merge_rules.dart';
import 'package:tallyisle/domain/rules/credit_cycle.dart';
import 'package:tallyisle/domain/rules/currency_rates.dart';
import 'package:tallyisle/domain/rules/data_health_rules.dart';
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/domain/rules/income_expense.dart';
import 'package:tallyisle/domain/rules/receipt_diy_rules.dart';
import 'package:tallyisle/domain/rules/reconciliation.dart';
import 'package:tallyisle/domain/rules/record_keypad_calc.dart';
import 'package:tallyisle/domain/rules/tally_backup.dart';
import 'package:tallyisle/features/records/record_labels.dart';

void main() {
  // 1 USD = 7.20 CNY; 1 EUR = 7.80 CNY; 1 JPY = 0.05 CNY
  final rates = RateTable({
    'CNY': '1',
    'USD': rateToAnchorFromPrice('7.20'),
    'EUR': rateToAnchorFromPrice('7.80'),
    'JPY': rateToAnchorFromPrice('0.05'),
  });

  group('C-02 & P-11.3: Foreign discount snapshot (dam/dbm) & receipt rules', () {
    test(
      'billSnapshot populates assetDiscount (dam) & baseDiscount (dbm) across USD->USD, USD->CNY, CNY->USD, EUR->USD',
      () {
        // 1) USD -> USD: gross $100, discount $20, net $80 => dam = 2000, dbm = 14400
        final s1 = billSnapshot(
          source: 'USD',
          sourceMinor: BigInt.from(10000),
          account: 'USD',
          assetMinor: BigInt.from(8000),
          discountMinor: BigInt.from(2000),
          rates: rates,
          strict: true,
        )!;
        expect(s1.assetDiscount, BigInt.from(2000));
        expect(s1.baseDiscount, BigInt.from(14400));

        // 2) USD -> CNY: gross $100, discount $5, net ¥684.00 => dam = 3600, dbm = 3600
        final s2 = billSnapshot(
          source: 'USD',
          sourceMinor: BigInt.from(10000),
          account: 'CNY',
          assetMinor: BigInt.from(68400),
          discountMinor: BigInt.from(500),
          rates: rates,
          strict: true,
        )!;
        expect(s2.assetDiscount, BigInt.from(3600));
        expect(s2.baseDiscount, BigInt.from(3600));

        // 3) CNY -> USD: gross ¥720, discount ¥72, net $90 => dam = 1000 ($10), dbm = 7200 (¥72)
        final s3 = billSnapshot(
          source: 'CNY',
          sourceMinor: BigInt.from(72000),
          account: 'USD',
          assetMinor: BigInt.from(9000),
          discountMinor: BigInt.from(7200),
          rates: rates,
          strict: true,
        )!;
        expect(s3.assetDiscount, BigInt.from(1000));
        expect(s3.baseDiscount, BigInt.from(7200));

        // 4) EUR -> USD: gross €100, discount €10, net $97.50 => dam = $10.83 (1083), dbm = ¥78.00 (7800)
        final s4 = billSnapshot(
          source: 'EUR',
          sourceMinor: BigInt.from(10000),
          account: 'USD',
          assetMinor: BigInt.from(9750),
          discountMinor: BigInt.from(1000),
          rates: rates,
          strict: true,
        )!;
        expect(
          s4.assetDiscount,
          rates.convert(BigInt.from(1000), 'EUR', 'USD'),
        );
        expect(s4.baseDiscount, BigInt.from(7800));
      },
    );

    test(
      'discountIn converts foreign discounts accurately in category_stats & annual_report',
      () {
        final snap = billSnapshot(
          source: 'USD',
          sourceMinor: BigInt.from(10000),
          account: 'USD',
          assetMinor: BigInt.from(8000),
          discountMinor: BigInt.from(2000),
          rates: rates,
        )!;

        final bill = processCategoryEntry(
          CategoryStatEntry(
            recordId: 'fx-disc-1',
            accountBookId: 1,
            recordTime: DateTime(2026, 5, 10, 12).millisecondsSinceEpoch,
            type: RecordType.expense,
            subType: RecordDirection.none,
            moneyMinor: BigInt.from(8000),
            discountMinor: BigInt.from(2000),
            recordCatId: 10,
            assetId: 1,
            fromAssetId: noRef,
            toAssetId: noRef,
            currency: snap,
            excludeExIn: false,
            excludeBudget: false,
            remark: '海外购物',
            tagIds: const [],
          ),
          targetCurrency: 'CNY',
        )!;
        expect(bill.netMinor, BigInt.from(57600));
        expect(bill.discountMinor, BigInt.from(14400));

        final annual = computeAnnualReport(
          year: 2026,
          startDay: 1,
          records: [
            AnnualRecordItem(
              id: 'fx-disc-1',
              type: RecordType.expense,
              moneyMinor: BigInt.from(8000),
              discountMinor: BigInt.from(2000),
              currency: snap,
              recordTime: DateTime(2026, 5, 10, 12).millisecondsSinceEpoch,
              categoryId: 10,
              categoryName: '购物',
              assetId: 1,
              assetName: '全币种卡',
            ),
          ],
        );
        expect(annual.totalExpense, BigInt.from(57600));
        expect(annual.totalDiscount, BigInt.from(14400));
      },
    );

    test(
      'buildReceiptViewModel avoids CNY+USD cross-currency addition and requiredCategoryTypeFromReceipt maps income to 1',
      () {
        // Legacy pre-C-02 cross-currency bill without dam: falls back to source-currency display
        final legacyExtra = RecordExtra()
          ..currency = CurrencySnapshot(
            sourceCode: 'USD',
            sourceGross: BigInt.from(1000),
            assetCode: 'CNY',
          );
        final legacyVm = buildReceiptViewModel(
          recordId: 'legacy-fx-12345678',
          type: RecordType.expense,
          subType: RecordDirection.none,
          moneyMinor: BigInt.from(6840),
          discountMinor: BigInt.from(50),
          recordTimeMs: DateTime(2026, 6, 1, 10).millisecondsSinceEpoch,
          bookName: '日常账本',
          categoryLabel: '购物',
          accountLabel: '储蓄卡',
          currencyCode: 'CNY',
          remark: '',
          excludeBudget: false,
          excludeExIn: false,
          tagNames: const [],
          extra: legacyExtra,
          attachmentCount: 0,
        );
        final byLabel = {for (final l in legacyVm.lines) l.label: l.value};
        expect(byLabel['原价 / 优惠'], 'USD 10.00 / -USD 0.50');
        expect(byLabel['外币原额'], 'USD 10.00');

        expect(requiredCategoryTypeFromReceipt(RecordType.expense), 0);
        expect(requiredCategoryTypeFromReceipt(RecordType.reimbursable), 0);
        expect(requiredCategoryTypeFromReceipt(RecordType.advanceExpense), 0);
        expect(requiredCategoryTypeFromReceipt(RecordType.income), 1);
        expect(requiredCategoryTypeFromReceipt(RecordType.advanceIncome), 1);
        expect(requiredCategoryTypeFromReceipt(RecordType.transfer), isNull);
      },
    );
  });

  group('C-03.2, C-04, C-05, C-07, C-08.1 & Blind-Spot 3 domain rules', () {
    test(
      'C-03.2: RecordExtra.advance = null strips legacy flat root advance keys',
      () {
        final extra = RecordExtra.parse(
          jsonEncode({
            'advanceIncomeDate': 1700000000000,
            'advanceMoney': '5000',
            'advanceDiffMoney': '200',
            'partialInclude': true,
            'customKey': 'keep-me',
          }),
        );
        expect(extra.advance, isNotNull);
        extra.advance = null;
        expect(extra.advance, isNull);
        final roundtripped = RecordExtra.parse(extra.encode());
        expect(roundtripped.advance, isNull);
        expect(roundtripped.raw['customKey'], 'keep-me');
      },
    );

    test(
      'C-04: type=3 reimbursable with fromAssetId == -1 falls back to assetId across effects & reconciliation',
      () {
        expect(effectiveReimburseAssetId(noRef, 42), 42);
        expect(effectiveReimburseAssetId(7, 42), 7);

        final deltas = balanceEffects(
          EntryFacts(
            type: RecordType.reimbursable,
            moneyMinor: BigInt.from(12500),
            assetId: 42,
            fromAssetId: noRef,
          ),
        );
        expect(deltas, [AssetDelta(42, BigInt.from(-12500))]);

        final reconDelta = recordForwardDelta(
          record: ReconRecord(
            id: 'mig-reimb-1',
            type: RecordType.reimbursable,
            moneyMinor: BigInt.from(12500),
            assetId: 42,
            fromAssetId: noRef,
          ),
          accountId: 42,
        );
        expect(reconDelta, BigInt.from(-12500));
      },
    );

    test(
      'C-05: negative installment remainder (type=12/0/14) reduces expense in income_expense, category_stats, annual_report, and formats +0.02 without double minus',
      () {
        // 3 periods: +33.34, +33.34, -0.02 installment fee adjustment => net fee = 66.66;
        // corrupt non-installment negative fee (`installment == null`) contributes 0!
        final ie = aggregateIncomeExpense([
          StatEntry(
            type: RecordType.fee,
            moneyMinor: BigInt.from(3334),
            installment: '1-1',
          ),
          StatEntry(
            type: RecordType.fee,
            moneyMinor: BigInt.from(3334),
            installment: '1-2',
          ),
          StatEntry(
            type: RecordType.fee,
            moneyMinor: BigInt.from(-2),
            installment: '1-3',
          ),
          StatEntry(type: RecordType.fee, moneyMinor: BigInt.from(-99)),
        ]);
        expect(ie.expense, BigInt.from(6666));

        expect(
          processCategoryEntry(
            CategoryStatEntry(
              recordId: 'non-inst-neg-fee',
              accountBookId: 1,
              recordTime: 1750000000000,
              type: RecordType.fee,
              subType: RecordDirection.none,
              moneyMinor: BigInt.from(-99),
              recordCatId: noRef,
              assetId: 1,
              fromAssetId: noRef,
              toAssetId: noRef,
              excludeExIn: false,
              excludeBudget: false,
              remark: '',
              tagIds: const [],
            ),
          ),
          isNull,
        );

        final catBill = processCategoryEntry(
          CategoryStatEntry(
            recordId: 'inst-neg-fee',
            accountBookId: 1,
            recordTime: 1750000000000,
            type: RecordType.fee,
            subType: RecordDirection.none,
            moneyMinor: BigInt.from(-2),
            recordCatId: noRef,
            assetId: 1,
            fromAssetId: noRef,
            toAssetId: noRef,
            installment: '1-3',
            excludeExIn: false,
            excludeBudget: false,
            remark: '',
            tagIds: const [],
          ),
        )!;
        expect(catBill.dimension, StatDimension.expense);
        expect(catBill.netMinor, BigInt.from(-2));

        final annual = computeAnnualReport(
          year: 2026,
          startDay: 1,
          records: [
            AnnualRecordItem(
              id: 'inst-p1',
              type: RecordType.expense,
              moneyMinor: BigInt.from(10000),
              recordTime: DateTime(2026, 3, 1, 10).millisecondsSinceEpoch,
              categoryId: 5,
              categoryName: '数码',
              assetId: 1,
              assetName: '信用卡',
            ),
            AnnualRecordItem(
              id: 'inst-p3-neg',
              type: RecordType.expense,
              moneyMinor: BigInt.from(-2),
              recordTime: DateTime(2026, 5, 1, 10).millisecondsSinceEpoch,
              categoryId: 5,
              categoryName: '数码',
              assetId: 1,
              assetName: '信用卡',
            ),
          ],
        );
        expect(annual.totalExpense, BigInt.from(9998));
        expect(annual.topExpenseCategories.single.amount, BigInt.from(9998));

        // C-08.1 + C-05.4: recordLabel formatting
        final usdAsset = Asset(
          id: 9,
          name: '美金卡',
          icon: 'bank_card',
          type: AssetType.normal,
          subType: noRef,
          balanceMinor: BigInt.from(50000),
          initMoneyMinor: BigInt.from(50000),
          currency: 'USD',
          sort: 0,
          status: AssetStatus.active,
          isDefault: false,
          isEffectiveAsset: 1,
          usedTimes: 0,
          createDate: 1000,
        );
        final cat = RecordCategory(
          id: 5,
          name: '数码',
          icon: 'digital',
          type: 0,
          parentCatId: noRef,
          platformId: noRef,
          accountBookId: 1,
          isHide: false,
          sort: 0,
        );
        final sameFxSnap = billSnapshot(
          source: 'USD',
          sourceMinor: BigInt.from(10000),
          account: 'USD',
          assetMinor: BigInt.from(10000),
          rates: rates,
        )!;
        final usdRow = LedgerRecord(
          recordId: 'r-usd-same',
          type: RecordType.expense,
          subType: RecordDirection.none,
          moneyMinor: BigInt.from(10000),
          remark: '',
          recordTime: 1000,
          recordCatId: 5,
          assetId: 9,
          fromAssetId: noRef,
          toAssetId: noRef,
          accountBookId: 1,
          excludeBudget: false,
          excludeExIn: false,
          platformId: noRef,
          periodId: noRef,
          extraInfo: (RecordExtra()..currency = sameFxSnap).encode(),
          createDate: 1000,
        );
        final lblUsd = recordLabel(usdRow, [cat], [usdAsset]);
        expect(lblUsd.amount, '-USD 100.00');

        final negInstRow = LedgerRecord(
          recordId: 'r-inst-neg',
          type: RecordType.expense,
          subType: RecordDirection.none,
          moneyMinor: BigInt.from(-2),
          remark: '',
          recordTime: 1000,
          recordCatId: 5,
          assetId: noRef,
          fromAssetId: noRef,
          toAssetId: noRef,
          accountBookId: 1,
          installment: '3-3',
          excludeBudget: false,
          excludeExIn: false,
          platformId: noRef,
          periodId: noRef,
          createDate: 1000,
        );
        final lblNegInst = recordLabel(negInstRow, [cat], const []);
        expect(lblNegInst.title, '数码');
        expect(lblNegInst.amount, '+0.02');

        final negFeeRow = LedgerRecord(
          recordId: 'r-fee-neg',
          type: RecordType.fee,
          subType: RecordDirection.none,
          moneyMinor: BigInt.from(-2),
          remark: '',
          recordTime: 1000,
          recordCatId: noRef,
          assetId: noRef,
          fromAssetId: noRef,
          toAssetId: noRef,
          accountBookId: 1,
          installment: '3-3',
          excludeBudget: false,
          excludeExIn: false,
          platformId: noRef,
          periodId: noRef,
          createDate: 1000,
        );
        expect(recordLabel(negFeeRow, const [], const []).amount, '+0.02');
      },
    );

    test(
      'C-07 & Blind-Spot 3: confirmKeypadAmount rejects division by zero, RateTable.convertStrict rejects missing/<=0 rates & zero rounded conversions, detectExplicitPaymentCurrency parses currency tokens',
      () {
        expect(() => confirmKeypadAmount('10÷0'), throwsA(isA<Failure>()));
        expect(() => confirmKeypadAmount('100/0.00'), throwsA(isA<Failure>()));

        final partialRates = RateTable.usable([
          (code: 'CNY', rateToAnchor: '1'),
          (code: 'USD', rateToAnchor: rateToAnchorFromPrice('7.20')),
          (code: 'JPY', rateToAnchor: rateToAnchorFromPrice('0.05')),
          (code: 'GBP', rateToAnchor: '0'),
        ]);
        expect(partialRates.hasValidPositiveRate('USD'), isTrue);
        expect(partialRates.hasValidPositiveRate('GBP'), isFalse);
        expect(partialRates.hasValidPositiveRate('CAD'), isFalse);
        expect(
          () => partialRates.convertStrict(BigInt.from(100), 'CAD', 'CNY'),
          throwsA(isA<Failure>()),
        );
        expect(
          () => partialRates.convertStrict(BigInt.from(100), 'GBP', 'CNY'),
          throwsA(isA<Failure>()),
        );
        // 1 minor JPY (0.01 JPY) -> USD rounds to 0.00 USD => rejected!
        expect(
          () => partialRates.convertStrict(BigInt.one, 'JPY', 'USD'),
          throwsA(isA<Failure>()),
        );

        expect(detectExplicitPaymentCurrency('微信支付 ¥36.50'), 'CNY');
        expect(detectExplicitPaymentCurrency('Apple Bill USD 9.99'), 'USD');
        expect(detectExplicitPaymentCurrency('消费 36.50'), isNull);
      },
    );
  });

  group(
    'P-01, P-02, P-03, P-09, P-10, P-11: Credit cycle, trend, FD Mode B1 & health',
    () {
      test(
        'P-01: recordless Mode B1 fixed deposit principal is conserved in evaluateDataHealth and 3-way cloud sync merge',
        () {
          final fdJson = encodeFixedDepositList([
            FixedDepositItem(
              remark: '三年定存',
              moneyMinor: BigInt.from(500000),
              annualRate: DecimalValue.parse('2.60'),
              periodUnit: DepositPeriodUnit.year,
              periodCount: 3,
              depositDate: DateTime(2026, 1, 1).millisecondsSinceEpoch,
              dueDate: DateTime(2029, 1, 1).millisecondsSinceEpoch,
              expectedIncomeMinor: BigInt.from(39000),
              status: FixedDepositStatus.running,
              fromAssetId: noRef,
              updateAssetBalance: true,
              adjustRecordId: null,
            ),
          ]);

          // Initial 1000.00 + Mode B1 recordless principal 5000.00 = 6000.00 (600000 minor)
          final health = evaluateDataHealth(
            assets: [
              HealthAssetRow(
                id: 1,
                name: '工行储蓄',
                type: AssetType.normal,
                subType: noRef,
                status: AssetStatus.active,
                balanceMinor: BigInt.from(600000),
                initMoneyMinor: BigInt.from(100000),
                fixedDepositInfo: fdJson,
              ),
            ],
            records: const [],
            books: const [HealthBookRow(id: 1, name: '日常')],
            categories: const [],
            tags: const [],
            tagRecords: const [],
            rates: rates,
            nowMs: DateTime(2026, 6, 1).millisecondsSinceEpoch,
          );
          expect(health.isHealthy, isTrue);
          expect(health.ordinaryRepairs, isEmpty);

          // Verify 3-way merge preserves the 5000.00 recordless FD principal when merging new expenses!
          Map<String, List<Map<String, Object?>>> makeSyncTables({
            required List<Map<String, Object?>> records,
            required int balMinor,
          }) => {
            for (final t in tallyBusinessTables) t: <Map<String, Object?>>[],
            'account_book': [
              {
                'id': 1,
                'name': '日常',
                'start_day': 1,
                'sort': 0,
                'create_date': 1,
              },
            ],
            'currency': [
              {
                'id': 1,
                'code': 'CNY',
                'name': '人民币',
                'symbol': '¥',
                'rate_to_anchor': '1',
                'enable': true,
                'sort': 0,
              },
            ],
            'asset': [
              {
                'id': 1,
                'name': '工行储蓄',
                'type': AssetType.normal,
                'sub_type': noRef,
                'balance_minor': '$balMinor',
                'init_money_minor': '100000',
                'currency': 'CNY',
                'sort': 0,
                'status': AssetStatus.active,
                'is_default': true,
                'is_effective_asset': 1,
                'used_times': 0,
                'fixed_deposit_info': fdJson,
                'create_date': 1,
              },
            ],
            'record': records,
          };

          final base = makeSyncTables(records: const [], balMinor: 600000);
          final local = makeSyncTables(
            records: [
              {
                'record_id': 'exp-local-100',
                'type': RecordType.expense,
                'sub_type': RecordDirection.none,
                'money_minor': '10000',
                'record_time': 1750000000000,
                'record_cat_id': noRef,
                'asset_id': 1,
                'from_asset_id': noRef,
                'to_asset_id': noRef,
                'account_book_id': 1,
                'exclude_budget': false,
                'exclude_ex_in': false,
                'create_date': 1750000000000,
              },
            ],
            balMinor: 590000,
          );
          final remote = makeSyncTables(
            records: [
              {
                'record_id': 'exp-remote-200',
                'type': RecordType.expense,
                'sub_type': RecordDirection.none,
                'money_minor': '20000',
                'record_time': 1750000100000,
                'record_cat_id': noRef,
                'asset_id': 1,
                'from_asset_id': noRef,
                'to_asset_id': noRef,
                'account_book_id': 1,
                'exclude_budget': false,
                'exclude_ex_in': false,
                'create_date': 1750000100000,
              },
            ],
            balMinor: 580000,
          );

          final merged = tryThreeWayMergeSyncSnapshots(
            baseLocalDiff: buildBaseLocalDiffRepresentation(
              baseTables: base,
              localTables: local,
            ),
            localTables: local,
            remoteTables: remote,
            nowMs: 1750000200000,
          );
          expect(merged.merged, isTrue, reason: merged.abortReason);
          // 1000 + 5000 (Mode B1 FD) - 100 - 200 = 5700.00 (570000 minor)
          expect(
            merged.mergedTables!['asset']!.single['balance_minor'],
            570000,
          );
        },
      );

      test(
        'P-02 & P-09 & C-05.3: credit_cycle fixes all 5 statement bugs + parseRepaymentDays supports repayment_day_after_bd',
        () {
          final period = computePeriod(
            year: 2026,
            month: 5,
            billDay: 20,
            repaymentDay: 15,
            repaymentAfterBillDay: true,
            billDayCounted: true,
          );
          // 2026-05-20 + 15 days = 2026-06-04
          expect(period.dueDate, DateTime(2026, 6, 4));
          final tIn = DateTime(2026, 5, 10, 12).millisecondsSinceEpoch;

          // 1) exclude_ex_in income cashback (-100 debt) vs expense (+300 debt) => net 200
          // 2) cross-period income refund child (-50 on type=1 with rfobid) => +50 debt => 250
          // 3) type=13 billInstallment (+120) + native installment expense (+100) + negative installmentPrincipal (-2) => +218 => 468
          // 4) unsettled advance (9/16) skipped from billCount; borrowIn (5) into card offsets debt (-68) => 400
          final recs = <CreditCardRecord>[
            CreditCardRecord(
              id: 'exp-300',
              recordTime: tIn,
              type: RecordType.expense,
              moneyMinor: BigInt.from(30000),
              assetId: 1,
              excludeExIn: true,
            ),
            CreditCardRecord(
              id: 'cashback-100',
              recordTime: tIn,
              type: RecordType.income,
              moneyMinor: BigInt.from(10000),
              assetId: 1,
              excludeExIn: true,
            ),
            CreditCardRecord(
              id: 'inc-rf-child-50',
              recordTime: tIn,
              type: RecordType.income,
              moneyMinor: BigInt.from(-5000),
              assetId: 1,
              relations: RecordRelations()
                ..refunds = const BillLinks(originId: 'old-cycle-inc'),
            ),
            CreditCardRecord(
              id: 'bill-inst-120',
              recordTime: tIn,
              type: RecordType.billInstallment,
              moneyMinor: BigInt.from(12000),
              assetId: 1,
            ),
            CreditCardRecord(
              id: 'native-inst-100',
              recordTime: tIn,
              type: RecordType.expense,
              moneyMinor: BigInt.from(10000),
              assetId: 1,
              installment: '7-1',
            ),
            CreditCardRecord(
              id: 'inst-prin-neg-2',
              recordTime: tIn,
              type: RecordType.installmentPrincipal,
              moneyMinor: BigInt.from(-200),
              assetId: 1,
              installment: '7-3',
            ),
            CreditCardRecord(
              id: 'adv-memo',
              recordTime: tIn,
              type: RecordType.advanceExpense,
              moneyMinor: BigInt.from(99900),
              assetId: 1,
            ),
            CreditCardRecord(
              id: 'borrow-in-68',
              recordTime: tIn,
              type: RecordType.borrowIn,
              moneyMinor: BigInt.from(6800),
              toAssetId: 1,
            ),
          ];
          final stmt = calculatePeriodStatement(
            period: period,
            recordsInWindow: recs,
            recordsById: {for (final r in recs) r.id: r},
            cardId: 1,
          );
          expect(stmt.statementAmount, BigInt.from(28000));
          // installmentAmount = 120 (type=13 marker) + 100 (native inst) - 2 (neg instPrincipal) = 218.00
          expect(stmt.installmentAmount, BigInt.from(21800));
          expect(stmt.normalAmount, BigInt.from(6200));
          // 7 effective records (adv-memo excluded!)
          expect(stmt.billCount, 7);

          // P-09: Calendar repayment days with repayment_day_after_bd == true
          final creditJson =
              (CreditInfo()
                    ..billDay = 20
                    ..repaymentDay = 15
                    ..repaymentAfterBillDay = true)
                  .encode();
          expect(parseRepaymentDays(creditJson, 2026, 6), [4]);
        },
      );

      test(
        'P-03: single-account debtBorrow backward walk & historical FX record without snapshot',
        () {
          // Borrowed 1000 in Jan, repaid 400 in Feb => current remaining liability = +600.
          // Backward walk must yield: Feb = 600, Jan = 1000 (NOT 200!).
          final borrowAcct = TrendAccount(
            id: 10,
            name: '向朋友借入',
            type: AssetType.debt,
            subType: AssetType.debtBorrow,
            balanceMinor: BigInt.from(60000),
            isEffectiveAsset: 0,
          );
          final res = computeAssetTrend(
            accounts: [borrowAcct],
            records: [
              TrendRecord(
                id: 'b-jan',
                type: RecordType.borrowIn,
                moneyMinor: BigInt.from(100000),
                recordTime: DateTime(2026, 1, 15, 12).millisecondsSinceEpoch,
                fromAssetId: 10,
                toAssetId: 1,
              ),
              TrendRecord(
                id: 'r-feb',
                type: RecordType.repay,
                moneyMinor: BigInt.from(40000),
                recordTime: DateTime(2026, 2, 15, 12).millisecondsSinceEpoch,
                fromAssetId: 1,
                toAssetId: 10,
              ),
              // Zero-effect type=13 record must not distort balances
              TrendRecord(
                id: 'bi-feb',
                type: RecordType.billInstallment,
                moneyMinor: BigInt.from(99900),
                recordTime: DateTime(2026, 2, 16, 12).millisecondsSinceEpoch,
                assetId: 10,
              ),
            ],
            rates: rates,
            filter: const AssetTrendFilter.singleAsset(10),
            selectedYear: 2026,
            referenceDate: DateTime(2026, 2, 20),
          );
          final byMonth = {
            for (final r in res.tableRows) r.yearMonth: r.balanceMinor,
          };
          expect(byMonth['2026-02'], BigInt.from(60000));
          expect(byMonth['2026-01'], BigInt.from(100000));

          // Historical foreign expense without `curr` snapshot converts from account currency (USD -> CNY)
          final usdCard = TrendAccount(
            id: 20,
            name: '美元储蓄',
            type: AssetType.normal,
            balanceMinor: BigInt.from(9000), // $90 = ¥648.00
            isEffectiveAsset: 1,
            currency: 'USD',
          );
          final fxRes = computeAssetTrend(
            accounts: [usdCard],
            records: [
              TrendRecord(
                id: 'legacy-usd-exp',
                type: RecordType.expense,
                moneyMinor: BigInt.from(
                  1000,
                ), // $10 without curr snapshot = ¥72.00
                recordTime: DateTime(2026, 2, 10, 12).millisecondsSinceEpoch,
                assetId: 20,
              ),
              TrendRecord(
                id: 'jan-marker',
                type: RecordType.income,
                moneyMinor: BigInt.zero,
                recordTime: DateTime(2026, 1, 10, 12).millisecondsSinceEpoch,
                assetId: 20,
              ),
            ],
            rates: rates,
            filter: const AssetTrendFilter.singleAsset(20),
            useOriginalCurrency: false,
            selectedYear: 2026,
            referenceDate: DateTime(2026, 2, 20),
          );
          final fxByMonth = {
            for (final r in fxRes.tableRows) r.yearMonth: r.balanceMinor,
          };
          expect(fxByMonth['2026-02'], BigInt.from(64800));
          expect(fxByMonth['2026-01'], BigInt.from(72000));
        },
      );

      test(
        'P-10, P-11 & Blind-Spot 2: sumCategoryTreeBudgets max(parent, sum(children)), annual report non-IE filtering, batch edit locks & expanded data health checks',
        () {
          // Parent 100 = 1000, children 101 = 400 + 102 = 300 (sum=700 < 1000 => 1000)
          // Parent 200 = 500, children 201 = 400 + 202 = 450 (sum=850 > 500 => 850)
          // Standalone 300 = 200 => Total = 1000 + 850 + 200 = 2050
          final treeTotal = sumCategoryTreeBudgets(
            budgetsByCategoryId: {
              100: BigInt.from(100000),
              101: BigInt.from(40000),
              102: BigInt.from(30000),
              200: BigInt.from(50000),
              201: BigInt.from(40000),
              202: BigInt.from(45000),
              300: BigInt.from(20000),
            },
            parentByCategoryId: {
              100: noRef,
              101: 100,
              102: 100,
              200: noRef,
              201: 200,
              202: 200,
              300: noRef,
            },
          );
          expect(treeTotal, BigInt.from(205000));

          // P-11.1: Annual report ignores balanceAdjust & borrowIn for activeDays & mostUsedAsset
          final annual = computeAnnualReport(
            year: 2026,
            startDay: 1,
            records: [
              AnnualRecordItem(
                id: 'adj-1',
                type: RecordType.balanceAdjust,
                moneyMinor: BigInt.from(50000),
                recordTime: DateTime(2026, 1, 5, 10).millisecondsSinceEpoch,
                assetId: 99,
                assetName: '平账户',
              ),
              AnnualRecordItem(
                id: 'borrow-1',
                type: RecordType.borrowIn,
                moneyMinor: BigInt.from(50000),
                recordTime: DateTime(2026, 1, 6, 10).millisecondsSinceEpoch,
                assetId: 88,
                assetName: '张三（债主）',
              ),
              AnnualRecordItem(
                id: 'real-exp',
                type: RecordType.expense,
                moneyMinor: BigInt.from(3500),
                recordTime: DateTime(2026, 2, 1, 12).millisecondsSinceEpoch,
                categoryId: 1,
                categoryName: '餐饮',
                assetId: 1,
                assetName: '招商储蓄卡',
              ),
            ],
          );
          expect(annual.activeDays, 1);
          expect(annual.mostUsedAsset?.assetName, '招商储蓄卡');

          // Blind-Spot 2: validateRecordEditableInBatch locks all 4 plan-linked kinds
          expect(
            () => validateRecordEditableInBatch(
              type: RecordType.expense,
              relations: RecordRelations(),
              extra: RecordExtra(),
              installment: '1-1',
            ),
            throwsA(isA<Failure>()),
          );
          expect(
            () => validateRecordEditableInBatch(
              type: RecordType.transfer,
              relations: RecordRelations(),
              extra: RecordExtra(),
              isSavingsPlanRecord: true,
            ),
            throwsA(isA<Failure>()),
          );
          expect(
            () => validateRecordEditableInBatch(
              type: RecordType.depositInterest,
              relations: RecordRelations(),
              extra: RecordExtra(),
              isFixedDepositRecord: true,
            ),
            throwsA(isA<Failure>()),
          );
          expect(
            () => validateRecordEditableInBatch(
              type: RecordType.expense,
              relations: RecordRelations(),
              extra: RecordExtra.parse('{"adbi_origin_id":"orig-1"}'),
            ),
            throwsA(isA<Failure>()),
          );

          // P-11.4: Expanded DataHealth checks
          final health = evaluateDataHealth(
            assets: [
              HealthAssetRow(
                id: 1,
                name: '信用卡',
                type: AssetType.credit,
                subType: noRef,
                status: AssetStatus.active,
                balanceMinor: BigInt.zero,
                initMoneyMinor: BigInt.from(100000),
                creditInfo:
                    (CreditInfo()
                          ..billDay = 10
                          ..repaymentDay = 25)
                        .encode(),
              ),
            ],
            records: [
              HealthRecordRow(
                recordId: 'broken-adbi-child',
                type: RecordType.expense,
                subType: RecordDirection.none,
                moneyMinor: BigInt.from(1000),
                recordTime: 1000,
                recordCatId: noRef,
                assetId: noRef,
                fromAssetId: noRef,
                toAssetId: noRef,
                accountBookId: 1,
                extraInfo: '{"adbi_origin_id":"missing-origin"}',
              ),
            ],
            books: const [HealthBookRow(id: 1, name: '日常')],
            categories: const [],
            tags: const [],
            tagRecords: const [],
            savingsPlans: [
              HealthSavingsPlanRow(
                id: 1,
                name: '存钱',
                savedMoneyMinor: BigInt.from(99900),
              ),
            ],
            savingsPlanRecords: [
              HealthSavingsPlanRecordRow(
                id: 1,
                planId: 1,
                recordMoneyMinor: BigInt.from(10000),
              ),
            ],
            installments: [
              HealthInstallmentRow(
                id: 5,
                name: '手机分期',
                assetId: 1,
                principalMinor: BigInt.from(300000),
                chargeMinor: BigInt.zero,
                periods: 3,
                chargeWay: 1,
                calWay: 0,
                remainderIn: 0,
                startDate: DateTime(2026, 1, 1).millisecondsSinceEpoch,
                nextPeriod: 1,
                credited: '[]',
              ),
            ],
            orphanAttachmentNames: const ['orphan_pic.png'],
            rates: rates,
            nowMs: 2000,
          );
          expect(
            health.issues.any(
              (i) => i.kind == DataHealthIssueKind.brokenRelationLink,
            ),
            isTrue,
          );
          expect(health.savingsRepairs, hasLength(1));
          expect(
            health.savingsRepairs.single.expectedSavedMinor,
            BigInt.from(10000),
          );
          expect(health.creditInstallmentRepairs, hasLength(1));
          expect(health.orphanAttachmentRepairs, ['orphan_pic.png']);

          // Strict billSnapshot cap: converted assetMinor > 88888888888.00 is rejected
          expect(
            () => billSnapshot(
              source: 'USD',
              sourceMinor: BigInt.from(2000000000000), // $20B <= $88.8B
              account: 'CNY',
              assetMinor: BigInt.from(14400000000000), // ¥144B > ¥88.8B
              rates: rates,
              strict: true,
            ),
            throwsA(isA<Failure>()),
          );

          // P-03: Debt principal side uses `sm` while funding side uses `am`
          final usdDebt = TrendAccount(
            id: 30,
            name: '美元借款人',
            type: AssetType.debt,
            subType: AssetType.debtLend,
            balanceMinor: BigInt.from(6000), // $100 lent - $40 collected = $60
            isEffectiveAsset: 0,
            currency: 'USD',
          );
          final usdFund = TrendAccount(
            id: 31,
            name: '美元银行卡',
            type: AssetType.normal,
            balanceMinor: BigInt.from(4050), // $100 - $99.50 + $40 = $40.50
            isEffectiveAsset: 1,
            currency: 'USD',
          );
          final lendSnap = CurrencySnapshot(
            sourceCode: 'USD',
            sourceGross: BigInt.from(10000),
            assetCode: 'USD',
            assetNet: BigInt.from(9950),
            baseCode: 'CNY',
            baseAmount: BigInt.from(72000),
          );
          final collectSnap = CurrencySnapshot(
            sourceCode: 'USD',
            sourceGross: BigInt.from(4000),
            assetCode: 'USD',
            assetNet: BigInt.from(4000),
            baseCode: 'CNY',
            baseAmount: BigInt.from(28800),
          );
          final debtTrend = computeAssetTrend(
            accounts: [usdDebt, usdFund],
            records: [
              TrendRecord(
                id: 'lend-jan',
                type: RecordType.lendOut,
                moneyMinor: BigInt.from(9950),
                recordTime: DateTime(2026, 1, 10, 12).millisecondsSinceEpoch,
                fromAssetId: 31,
                toAssetId: 30,
                currency: lendSnap,
              ),
              TrendRecord(
                id: 'col-feb',
                type: RecordType.collect,
                moneyMinor: BigInt.from(4000),
                recordTime: DateTime(2026, 2, 10, 12).millisecondsSinceEpoch,
                fromAssetId: 30,
                toAssetId: 31,
                currency: collectSnap,
              ),
            ],
            rates: rates,
            filter: const AssetTrendFilter.singleAsset(30),
            useOriginalCurrency: true,
            selectedYear: 2026,
            referenceDate: DateTime(2026, 2, 20),
          );
          final debtByMonth = {
            for (final r in debtTrend.tableRows) r.yearMonth: r.balanceMinor,
          };
          expect(debtByMonth['2026-02'], BigInt.from(6000));
          expect(debtByMonth['2026-01'], BigInt.from(10000));

          final fundTrend = computeAssetTrend(
            accounts: [usdDebt, usdFund],
            records: [
              TrendRecord(
                id: 'lend-jan',
                type: RecordType.lendOut,
                moneyMinor: BigInt.from(9950),
                recordTime: DateTime(2026, 1, 10, 12).millisecondsSinceEpoch,
                fromAssetId: 31,
                toAssetId: 30,
                currency: lendSnap,
              ),
              TrendRecord(
                id: 'col-feb',
                type: RecordType.collect,
                moneyMinor: BigInt.from(4000),
                recordTime: DateTime(2026, 2, 10, 12).millisecondsSinceEpoch,
                fromAssetId: 30,
                toAssetId: 31,
                currency: collectSnap,
              ),
            ],
            rates: rates,
            filter: const AssetTrendFilter.singleAsset(31),
            useOriginalCurrency: true,
            selectedYear: 2026,
            referenceDate: DateTime(2026, 2, 20),
          );
          final fundByMonth = {
            for (final r in fundTrend.tableRows) r.yearMonth: r.balanceMinor,
          };
          expect(fundByMonth['2026-02'], BigInt.from(4050));
          expect(fundByMonth['2026-01'], BigInt.from(50));
        },
      );

      test(
        'P-04 / P-10: computeMergedCategoryTargetBudget conserves tree budgets in Scenario A & B and validateIntraBookMigration blocks orphan subs',
        () {
          // Scenario A: Primary parent 餐饮 (id=1) has NO independent budget row (0),
          // children 外卖=400 (id=2, carryover 450/base 400) & 堂食=300 (id=3, carryover 320/base 300).
          // Merging 外卖 into its OWN parent 餐饮 must produce 餐饮 = 770 (base 700),
          // NOT shrink to 450 (base 400)!
          final scenA = computeMergedCategoryTargetBudget(
            sourceCategoryId: 2,
            sourceParentCatId: 1,
            targetCategoryId: 1,
            targetParentCatId: -1,
            subtreeAmountMinor: BigInt.from(45000),
            subtreeBaseMinor: BigInt.from(40000),
            oldTargetAmountMinor: BigInt.zero,
            oldTargetBaseMinor: BigInt.zero,
            survivingChildAmountMinor: BigInt.from(32000),
            survivingChildBaseMinor: BigInt.from(30000),
          );
          expect(scenA.amountMinor, BigInt.from(77000));
          expect(scenA.baseMinor, BigInt.from(70000));
          expect(
            sumCategoryTreeBudgets(
              budgetsByCategoryId: {
                1: scenA.amountMinor,
                3: BigInt.from(32000),
              },
              parentByCategoryId: const {1: -1, 3: 1},
            ),
            BigInt.from(77000),
          );

          // Scenario B1: Primary target 餐饮 (id=1) has NO row (0) and child 堂食=300 (id=3).
          // External primary category 零食=200 (id=9) merged into 餐饮 must produce
          // 餐饮 = 500 (so tree effective = max(500, 300) = 500, NOT swallowed to 300!).
          final scenB1 = computeMergedCategoryTargetBudget(
            sourceCategoryId: 9,
            sourceParentCatId: -1,
            targetCategoryId: 1,
            targetParentCatId: -1,
            subtreeAmountMinor: BigInt.from(20000),
            subtreeBaseMinor: BigInt.from(20000),
            oldTargetAmountMinor: BigInt.zero,
            oldTargetBaseMinor: BigInt.zero,
            survivingChildAmountMinor: BigInt.from(30000),
            survivingChildBaseMinor: BigInt.from(30000),
          );
          expect(scenB1.amountMinor, BigInt.from(50000));
          expect(scenB1.baseMinor, BigInt.from(50000));

          // Scenario B2: Primary target 餐饮 has own row = 100 (< child 堂食=300),
          // external 零食=200 merged into 餐饮 -> 餐饮 = max(100, 300) + 200 = 500!
          final scenB2 = computeMergedCategoryTargetBudget(
            sourceCategoryId: 9,
            sourceParentCatId: -1,
            targetCategoryId: 1,
            targetParentCatId: -1,
            subtreeAmountMinor: BigInt.from(20000),
            subtreeBaseMinor: BigInt.from(18000),
            oldTargetAmountMinor: BigInt.from(10000),
            oldTargetBaseMinor: BigInt.from(10000),
            survivingChildAmountMinor: BigInt.from(30000),
            survivingChildBaseMinor: BigInt.from(28000),
          );
          expect(scenB2.amountMinor, BigInt.from(50000));
          expect(scenB2.baseMinor, BigInt.from(46000));

          // Sibling subcategory into sibling subcategory: 外卖=400 -> 堂食=300 under 餐饮=1000
          final sib = computeMergedCategoryTargetBudget(
            sourceCategoryId: 2,
            sourceParentCatId: 1,
            targetCategoryId: 3,
            targetParentCatId: 1,
            subtreeAmountMinor: BigInt.from(40000),
            subtreeBaseMinor: BigInt.from(40000),
            oldTargetAmountMinor: BigInt.from(30000),
            oldTargetBaseMinor: BigInt.from(30000),
            survivingChildAmountMinor: BigInt.zero,
            survivingChildBaseMinor: BigInt.zero,
          );
          expect(sib.amountMinor, BigInt.from(70000));
          expect(
            sumCategoryTreeBudgets(
              budgetsByCategoryId: {1: BigInt.from(100000), 3: sib.amountMinor},
              parentByCategoryId: const {1: -1, 3: 1},
            ),
            BigInt.from(100000),
          );

          // Deleting a primary category that has subcategories while includeSubcategories == false is rejected!
          const topCat = ExistingCategorySnapshot(
            id: 1,
            name: '餐饮',
            type: 0,
            parentCatId: -1,
            accountBookId: 1,
          );
          const subCat = ExistingCategorySnapshot(
            id: 2,
            name: '外卖',
            type: 0,
            parentCatId: 1,
            accountBookId: 1,
          );
          const otherTop = ExistingCategorySnapshot(
            id: 5,
            name: '购物',
            type: 0,
            parentCatId: -1,
            accountBookId: 1,
          );
          expect(
            () => validateIntraBookMigration(
              source: topCat,
              target: otherTop,
              allBookCategories: const [topCat, subCat, otherTop],
              includeSubcategories: false,
              deleteSourceAfterMigrate: true,
            ),
            throwsA(
              isA<Failure>().having(
                (f) => f.code,
                'code',
                FailureCode.validation,
              ),
            ),
          );
        },
      );

      test(
        'Blind-Spot 3: tryThreeWayMergeSyncSnapshots tolerates legacy disabled/corrupt currency rows via RateTable.usable',
        () {
          Map<String, List<Map<String, Object?>>> makeTables({
            required List<Map<String, Object?>> records,
            required int balMinor,
          }) => {
            for (final t in tallyBusinessTables) t: <Map<String, Object?>>[],
            'account_book': [
              {
                'id': 1,
                'name': '日常',
                'start_day': 1,
                'sort': 0,
                'create_date': 1,
              },
            ],
            'currency': [
              {
                'id': 1,
                'code': 'CNY',
                'name': '人民币',
                'symbol': '¥',
                'rate_to_anchor': '1',
                'enable': true,
                'sort': 0,
              },
              {
                'id': 2,
                'code': 'TRY',
                'name': '里拉',
                'symbol': '₺',
                'rate_to_anchor': '',
                'enable': false,
                'sort': 1,
              },
              {
                'id': 3,
                'code': 'ARS',
                'name': '比索',
                'symbol': r'$',
                'rate_to_anchor': 'corrupt_rate',
                'enable': false,
                'sort': 2,
              },
              {
                'id': 4,
                'code': 'RUB',
                'name': '卢布',
                'symbol': '₽',
                'rate_to_anchor': '0',
                'enable': false,
                'sort': 3,
              },
            ],
            'asset': [
              {
                'id': 1,
                'name': '现金',
                'type': AssetType.normal,
                'sub_type': noRef,
                'balance_minor': '$balMinor',
                'init_money_minor': '50000',
                'currency': 'CNY',
                'sort': 0,
                'status': AssetStatus.active,
                'is_default': true,
                'is_effective_asset': 1,
                'used_times': 0,
                'create_date': 1,
              },
            ],
            'record': records,
          };

          final base = makeTables(records: const [], balMinor: 50000);
          final local = makeTables(
            records: [
              {
                'record_id': 'loc-1',
                'type': RecordType.expense,
                'sub_type': RecordDirection.none,
                'money_minor': '3000',
                'record_time': 1750000000000,
                'record_cat_id': noRef,
                'asset_id': 1,
                'from_asset_id': noRef,
                'to_asset_id': noRef,
                'account_book_id': 1,
                'exclude_budget': false,
                'exclude_ex_in': false,
                'create_date': 1750000000000,
              },
            ],
            balMinor: 47000,
          );
          final remote = makeTables(
            records: [
              {
                'record_id': 'rem-1',
                'type': RecordType.expense,
                'sub_type': RecordDirection.none,
                'money_minor': '2000',
                'record_time': 1750000100000,
                'record_cat_id': noRef,
                'asset_id': 1,
                'from_asset_id': noRef,
                'to_asset_id': noRef,
                'account_book_id': 1,
                'exclude_budget': false,
                'exclude_ex_in': false,
                'create_date': 1750000100000,
              },
            ],
            balMinor: 48000,
          );

          final merged = tryThreeWayMergeSyncSnapshots(
            baseLocalDiff: buildBaseLocalDiffRepresentation(
              baseTables: base,
              localTables: local,
            ),
            localTables: local,
            remoteTables: remote,
            nowMs: 1750000200000,
          );
          expect(merged.merged, isTrue, reason: merged.abortReason);
          expect(merged.mergedTables!['asset']!.single['balance_minor'], 45000);
        },
      );
    },
  );
}
