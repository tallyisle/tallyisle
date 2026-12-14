import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/domain/ledger/effects.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/debt_rules.dart'
    show DepositExpenseEntry, LoanInfo;
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/domain/rules/reconciliation.dart';
import 'package:tallyisle/features/assets/asset_detail_page.dart';

BigInt y(num yuan) => BigInt.from((yuan * 100).round());

void main() {
  const accountA = 1;
  const accountB = 2;

  group('Golden Vectors (reconciliation.md §4)', () {
    test(
      'R01–R09: standard 51-row test suite anchor walk (docs/modules/reconciliation.md §4)',
      () {
        final records = [
          // R01: 最新支出 50.00 元
          ReconRecord(
            id: 'R01',
            type: RecordType.expense,
            moneyMinor: y(50),
            assetId: accountA,
            recordTime: 10009,
          ),
          // R02: 收入 100.00 元
          ReconRecord(
            id: 'R02',
            type: RecordType.income,
            moneyMinor: y(100),
            assetId: accountA,
            recordTime: 10008,
          ),
          // R03: 转账转出 200.00 元
          ReconRecord(
            id: 'R03',
            type: RecordType.transfer,
            moneyMinor: y(200),
            fromAssetId: accountA,
            toAssetId: accountB,
            recordTime: 10007,
          ),
          // R04: 转账手续费 2.00 元
          ReconRecord(
            id: 'R04',
            type: RecordType.fee,
            moneyMinor: y(2),
            assetId: accountA,
            recordTime: 10006,
          ),
          // R05: 平账增加 +30.00 元
          ReconRecord(
            id: 'R05',
            type: RecordType.balanceAdjust,
            moneyMinor: y(30),
            fromAssetId: accountA,
            recordTime: 10005,
          ),
          // R06: 报销入账 80.00 元
          ReconRecord(
            id: 'R06',
            type: RecordType.reimburseReceipt,
            moneyMinor: y(80),
            assetId: accountA,
            recordTime: 10004,
          ),
          // R07: 定存收益 60.00 元
          ReconRecord(
            id: 'R07',
            type: RecordType.depositInterest,
            moneyMinor: y(60),
            assetId: accountA,
            recordTime: 10003,
          ),
          // R08: 信用还款单 500.00 元 (type=11, sub=1)
          ReconRecord(
            id: 'R08',
            type: RecordType.reimburseDiff,
            subType: RecordDirection.income,
            moneyMinor: y(500),
            assetId: accountA,
            recordTime: 10002,
          ),
          // R09: 代付收款 20.00 元 (type=9)
          ReconRecord(
            id: 'R09',
            type: RecordType.advanceIncome,
            moneyMinor: y(20),
            assetId: accountA,
            recordTime: 10001,
          ),
        ];

        final balances = computeReconciliationBalances(
          currentBalance: y(2000),
          accountId: accountA,
          accountCurrency: 'CNY',
          records: records,
        );

        expect(balances['R01'], y(2000), reason: 'R01 after-balance');
        expect(balances['R02'], y(2050), reason: 'R02 after-balance');
        expect(balances['R03'], y(1950), reason: 'R03 after-balance');
        expect(balances['R04'], y(2150), reason: 'R04 after-balance');
        expect(balances['R05'], y(2152), reason: 'R05 after-balance');
        expect(balances['R06'], y(2122), reason: 'R06 after-balance');
        expect(balances['R07'], y(2042), reason: 'R07 after-balance');
        expect(balances['R08'], y(1982), reason: 'R08 after-balance');
        expect(balances['R09'], y(1482), reason: 'R09 after-balance');
      },
    );

    test(
      'credit display formats correctly without double negative (docs/modules/reconciliation.md R4)',
      () {
        expect(creditBalanceLabel(-y(320)), '欠款 320.00');
        expect(creditBalanceLabel(y(50)), '溢存款 50.00');
        expect(creditBalanceLabel(BigInt.zero), '欠款 0.00');
      },
    );

    test(
      'dirty record (docs/modules/reconciliation.md R2: from/to both other accounts) keeps balance',
      () {
        final dirtyRecord = ReconRecord(
          id: 'dirty-1',
          type: RecordType.transfer,
          moneyMinor: y(100),
          fromAssetId: accountB,
          toAssetId: 99,
          assetId: accountA, // Hit only via asset_id query, neither from nor to
        );

        final balances = computeReconciliationBalances(
          currentBalance: y(1000),
          accountId: accountA,
          records: [dirtyRecord],
        );

        expect(balances['dirty-1'], y(1000));
        expect(
          recordForwardDelta(record: dirtyRecord, accountId: accountA),
          BigInt.zero,
        );
      },
    );

    test(
      'type 11 unknown sub_type keeps balance (docs/modules/reconciliation.md R2)',
      () {
        final record = ReconRecord(
          id: 'unknown-sub',
          type: RecordType.reimburseDiff,
          subType: 99,
          moneyMinor: y(100),
          assetId: accountA,
        );

        final balances = computeReconciliationBalances(
          currentBalance: y(500),
          accountId: accountA,
          records: [record],
        );

        expect(balances['unknown-sub'], y(500));
        expect(
          recordForwardDelta(record: record, accountId: accountA),
          BigInt.zero,
        );
      },
    );

    test('type 4 negative adjustment (balance decrease)', () {
      final record = ReconRecord(
        id: 'adj-neg',
        type: RecordType.balanceAdjust,
        moneyMinor: -y(30),
        fromAssetId: accountA,
      );

      final balances = computeReconciliationBalances(
        currentBalance: y(100),
        accountId: accountA,
        records: [record],
      );

      // Current balance is 100. Delta was -30. Before adj balance was 130.
      expect(balances['adj-neg'], y(100));
      expect(recordForwardDelta(record: record, accountId: accountA), -y(30));
    });
  });

  group('Currency snapshot amount selection (reconciliation.md R3)', () {
    test('transfer source side prefers sm -> bm -> am', () {
      // sm matches target USD
      final r1 = ReconRecord(
        id: 't1',
        type: RecordType.transfer,
        moneyMinor: y(100),
        fromAssetId: accountA,
        toAssetId: accountB,
        currency: CurrencySnapshot(
          sourceCode: 'USD',
          sourceGross: y(100),
          baseCode: 'CNY',
          baseAmount: y(720),
          assetCode: 'EUR',
          assetNet: y(92),
        ),
      );
      expect(
        selectReconAmount(
          record: r1,
          accountId: accountA,
          accountCurrency: 'USD',
        ),
        y(100),
      );

      // sm does not match, bm matches USD
      final r2 = ReconRecord(
        id: 't2',
        type: RecordType.transfer,
        moneyMinor: y(100),
        fromAssetId: accountA,
        toAssetId: accountB,
        currency: CurrencySnapshot(
          sourceCode: 'GBP',
          sourceGross: y(80),
          baseCode: 'USD',
          baseAmount: y(105),
          assetCode: 'EUR',
          assetNet: y(92),
        ),
      );
      expect(
        selectReconAmount(
          record: r2,
          accountId: accountA,
          accountCurrency: 'USD',
        ),
        y(105),
      );
    });

    test('expense/income prefers am -> bm -> (sm - discount)', () {
      final r1 = ReconRecord(
        id: 'e1',
        type: RecordType.expense,
        moneyMinor: y(100),
        assetId: accountA,
        discountMinor: y(5),
        currency: CurrencySnapshot(
          sourceCode: 'USD',
          sourceGross: y(15),
          baseCode: 'CNY',
          baseAmount: y(100),
          assetCode: 'CNY',
          assetNet: y(95),
        ),
      );
      // ac matches CNY -> am (95)
      expect(
        selectReconAmount(
          record: r1,
          accountId: accountA,
          accountCurrency: 'CNY',
        ),
        y(95),
      );

      // only sc matches USD -> sm - discount
      final r2 = ReconRecord(
        id: 'e2',
        type: RecordType.expense,
        moneyMinor: y(100),
        assetId: accountA,
        discountMinor: y(5),
        currency: CurrencySnapshot(
          sourceCode: 'USD',
          sourceGross: y(50),
          assetCode: 'EUR',
          assetNet: y(45),
        ),
      );
      expect(
        selectReconAmount(
          record: r2,
          accountId: accountA,
          accountCurrency: 'USD',
        ),
        y(45), // 50 - 5
      );
    });

    test(
      'discounted transfer & debt repayment select actualOut on source and full targetIn on target',
      () {
        // Same-currency discounted transfer: 998 out of A, 1000 into credit card B
        final sameCurrTx = ReconRecord(
          id: 'tx-disc-cny',
          type: RecordType.transfer,
          moneyMinor: y(998),
          discountMinor: y(2),
          fromAssetId: accountA,
          toAssetId: accountB,
          currency: CurrencySnapshot(
            sourceCode: 'CNY',
            sourceGross: y(998),
            assetCode: 'CNY',
            assetNet: y(1000),
            baseCode: 'CNY',
            baseAmount: y(998),
            assetDiscount: y(2),
            baseDiscount: y(2),
          ),
        );
        expect(
          recordForwardDelta(
            record: sameCurrTx,
            accountId: accountA,
            accountCurrency: 'CNY',
          ),
          -y(998),
        );
        expect(
          recordForwardDelta(
            record: sameCurrTx,
            accountId: accountB,
            accountCurrency: 'CNY',
          ),
          y(1000),
        );

        // Full-waiver coupon transfer: 0 out of A, 100 into B
        final fullWaiverTx = ReconRecord(
          id: 'tx-disc-free',
          type: RecordType.transfer,
          moneyMinor: BigInt.zero,
          discountMinor: y(100),
          fromAssetId: accountA,
          toAssetId: accountB,
          currency: CurrencySnapshot(
            sourceCode: 'CNY',
            sourceGross: BigInt.zero,
            assetCode: 'CNY',
            assetNet: y(100),
            baseCode: 'CNY',
            baseAmount: BigInt.zero,
            assetDiscount: y(100),
            baseDiscount: y(100),
          ),
        );
        expect(
          recordForwardDelta(
            record: fullWaiverTx,
            accountId: accountA,
            accountCurrency: 'CNY',
          ),
          BigInt.zero,
        );
        expect(
          recordForwardDelta(
            record: fullWaiverTx,
            accountId: accountB,
            accountCurrency: 'CNY',
          ),
          y(100),
        );

        // Backward walk on credit card B (started at -1100, +1000 then +100 -> 0)
        final cardWalk = computeReconciliationBalances(
          currentBalance: BigInt.zero,
          accountId: accountB,
          accountCurrency: 'CNY',
          records: [fullWaiverTx, sameCurrTx],
        );
        expect(cardWalk['tx-disc-free'], BigInt.zero);
        expect(cardWalk['tx-disc-cny'], -y(100));

        // Discounted debt repayment (type=7): principal 100, actual funding 98
        final debtRepay = ReconRecord(
          id: 'repay-disc',
          type: RecordType.repay,
          moneyMinor: y(98),
          discountMinor: y(2),
          fromAssetId: accountA,
          toAssetId: 99,
          currency: CurrencySnapshot(
            sourceCode: 'CNY',
            sourceGross: y(100),
            assetCode: 'CNY',
            assetNet: y(98),
            baseCode: 'CNY',
            baseAmount: y(98),
            assetDiscount: y(2),
            baseDiscount: y(2),
          ),
        );
        expect(
          recordForwardDelta(
            record: debtRepay,
            accountId: accountA,
            accountCurrency: 'CNY',
          ),
          -y(98),
        );
      },
    );
  });

  group('Forward balanceEffects inversion round-trip', () {
    final startBalance = y(1000);

    final testCases = <(String, ReconRecord, EntryFacts)>[
      (
        'type 0: expense',
        ReconRecord(
          id: '0',
          type: RecordType.expense,
          moneyMinor: y(45),
          assetId: accountA,
        ),
        EntryFacts(
          type: RecordType.expense,
          moneyMinor: y(45),
          assetId: accountA,
        ),
      ),
      (
        'type 1: income',
        ReconRecord(
          id: '1',
          type: RecordType.income,
          moneyMinor: y(80),
          assetId: accountA,
        ),
        EntryFacts(
          type: RecordType.income,
          moneyMinor: y(80),
          assetId: accountA,
        ),
      ),
      (
        'type 2: transfer out',
        ReconRecord(
          id: '2-out',
          type: RecordType.transfer,
          moneyMinor: y(120),
          fromAssetId: accountA,
          toAssetId: accountB,
        ),
        EntryFacts(
          type: RecordType.transfer,
          moneyMinor: y(120),
          fromAssetId: accountA,
          toAssetId: accountB,
        ),
      ),
      (
        'type 2: transfer in',
        ReconRecord(
          id: '2-in',
          type: RecordType.transfer,
          moneyMinor: y(120),
          fromAssetId: accountB,
          toAssetId: accountA,
        ),
        EntryFacts(
          type: RecordType.transfer,
          moneyMinor: y(120),
          fromAssetId: accountB,
          toAssetId: accountA,
        ),
      ),
      (
        'type 3: reimbursable (from_asset_id pays)',
        ReconRecord(
          id: '3',
          type: RecordType.reimbursable,
          moneyMinor: y(60),
          fromAssetId: accountA,
        ),
        EntryFacts(
          type: RecordType.reimbursable,
          moneyMinor: y(60),
          fromAssetId: accountA,
        ),
      ),
      (
        'type 4: balance adjust',
        ReconRecord(
          id: '4',
          type: RecordType.balanceAdjust,
          moneyMinor: y(25),
          fromAssetId: accountA,
        ),
        EntryFacts(
          type: RecordType.balanceAdjust,
          moneyMinor: y(25),
          fromAssetId: accountA,
        ),
      ),
      (
        'type 5: borrow in (funding account receives)',
        ReconRecord(
          id: '5',
          type: RecordType.borrowIn,
          moneyMinor: y(300),
          fromAssetId: 99,
          toAssetId: accountA,
        ),
        EntryFacts(
          type: RecordType.borrowIn,
          moneyMinor: y(300),
          fromAssetId: 99,
          toAssetId: accountA,
        ),
      ),
      (
        'type 6: lend out (funding account pays)',
        ReconRecord(
          id: '6',
          type: RecordType.lendOut,
          moneyMinor: y(300),
          fromAssetId: accountA,
          toAssetId: 99,
        ),
        EntryFacts(
          type: RecordType.lendOut,
          moneyMinor: y(300),
          fromAssetId: accountA,
          toAssetId: 99,
        ),
      ),
      (
        'type 7: repay (funding account pays)',
        ReconRecord(
          id: '7',
          type: RecordType.repay,
          moneyMinor: y(150),
          fromAssetId: accountA,
          toAssetId: 99,
        ),
        EntryFacts(
          type: RecordType.repay,
          moneyMinor: y(150),
          fromAssetId: accountA,
          toAssetId: 99,
        ),
      ),
      (
        'type 8: collect (funding account receives)',
        ReconRecord(
          id: '8',
          type: RecordType.collect,
          moneyMinor: y(150),
          fromAssetId: 99,
          toAssetId: accountA,
        ),
        EntryFacts(
          type: RecordType.collect,
          moneyMinor: y(150),
          fromAssetId: 99,
          toAssetId: accountA,
        ),
      ),
      (
        'type 9: advance income (no balance movement)',
        ReconRecord(
          id: '9',
          type: RecordType.advanceIncome,
          moneyMinor: y(100),
          assetId: accountA,
        ),
        EntryFacts(
          type: RecordType.advanceIncome,
          moneyMinor: y(100),
          assetId: accountA,
        ),
      ),
      (
        'type 10: debt interest expense',
        ReconRecord(
          id: '10-exp',
          type: RecordType.debtInterest,
          subType: RecordDirection.expense,
          moneyMinor: y(12),
          fromAssetId: accountA,
        ),
        EntryFacts(
          type: RecordType.debtInterest,
          subType: RecordDirection.expense,
          moneyMinor: y(12),
          fromAssetId: accountA,
        ),
      ),
      (
        'type 10: debt interest income',
        ReconRecord(
          id: '10-inc',
          type: RecordType.debtInterest,
          subType: RecordDirection.income,
          moneyMinor: y(15),
          toAssetId: accountA,
        ),
        EntryFacts(
          type: RecordType.debtInterest,
          subType: RecordDirection.income,
          moneyMinor: y(15),
          toAssetId: accountA,
        ),
      ),
      (
        'type 11: reimburse diff expense',
        ReconRecord(
          id: '11-exp',
          type: RecordType.reimburseDiff,
          subType: RecordDirection.expense,
          moneyMinor: y(8),
          assetId: accountA,
        ),
        EntryFacts(
          type: RecordType.reimburseDiff,
          subType: RecordDirection.expense,
          moneyMinor: y(8),
          assetId: accountA,
        ),
      ),
      (
        'type 11: reimburse diff income',
        ReconRecord(
          id: '11-inc',
          type: RecordType.reimburseDiff,
          subType: RecordDirection.income,
          moneyMinor: y(18),
          assetId: accountA,
        ),
        EntryFacts(
          type: RecordType.reimburseDiff,
          subType: RecordDirection.income,
          moneyMinor: y(18),
          assetId: accountA,
        ),
      ),
      (
        'type 12: fee',
        ReconRecord(
          id: '12',
          type: RecordType.fee,
          moneyMinor: y(3),
          assetId: accountA,
        ),
        EntryFacts(type: RecordType.fee, moneyMinor: y(3), assetId: accountA),
      ),
      (
        'type 14: installment principal',
        ReconRecord(
          id: '14',
          type: RecordType.installmentPrincipal,
          moneyMinor: y(88),
          assetId: accountA,
        ),
        EntryFacts(
          type: RecordType.installmentPrincipal,
          moneyMinor: y(88),
          assetId: accountA,
        ),
      ),
      (
        'type 15: reimburse receipt',
        ReconRecord(
          id: '15',
          type: RecordType.reimburseReceipt,
          moneyMinor: y(70),
          assetId: accountA,
        ),
        EntryFacts(
          type: RecordType.reimburseReceipt,
          moneyMinor: y(70),
          assetId: accountA,
        ),
      ),
      (
        'type 16: advance expense (no balance movement)',
        ReconRecord(
          id: '16',
          type: RecordType.advanceExpense,
          moneyMinor: y(50),
          assetId: accountA,
        ),
        EntryFacts(
          type: RecordType.advanceExpense,
          moneyMinor: y(50),
          assetId: accountA,
        ),
      ),
      (
        'type 17: deposit interest',
        ReconRecord(
          id: '17',
          type: RecordType.depositInterest,
          moneyMinor: y(42),
          assetId: accountA,
        ),
        EntryFacts(
          type: RecordType.depositInterest,
          moneyMinor: y(42),
          assetId: accountA,
        ),
      ),
    ];

    for (final (name, reconRecord, entryFacts) in testCases) {
      test(name, () {
        // Compute forward delta using the app's balanceEffects
        final deltas = balanceEffects(entryFacts);
        final forwardDelta = deltas
            .where((d) => d.assetId == accountA)
            .fold(BigInt.zero, (sum, d) => sum + d.minor);

        final endBalance = startBalance + forwardDelta;

        // Verify recordForwardDelta matches
        final ruleDelta = recordForwardDelta(
          record: reconRecord,
          accountId: accountA,
        );
        expect(ruleDelta, forwardDelta, reason: '$name delta mismatch');

        // Verify reverse walk recovers starting balance
        final balances = computeReconciliationBalances(
          currentBalance: endBalance,
          accountId: accountA,
          records: [reconRecord],
        );

        expect(balances[reconRecord.id], endBalance);
        final recoveredStart = endBalance - ruleDelta;
        expect(
          recoveredStart,
          startBalance,
          reason: '$name recovered start mismatch',
        );
      });
    }
  });

  group('Month grouping and inflow/outflow', () {
    test(
      'groups records by natural month and aggregates inflow and outflow',
      () {
        final records = [
          // 2026-03-15: expense 50
          ReconRecord(
            id: '1',
            type: RecordType.expense,
            moneyMinor: y(50),
            assetId: accountA,
            recordTime: DateTime(2026, 3, 15, 10).millisecondsSinceEpoch,
          ),
          // 2026-03-10: income 200
          ReconRecord(
            id: '2',
            type: RecordType.income,
            moneyMinor: y(200),
            assetId: accountA,
            recordTime: DateTime(2026, 3, 10, 10).millisecondsSinceEpoch,
          ),
          // 2026-02-20: expense 30
          ReconRecord(
            id: '3',
            type: RecordType.expense,
            moneyMinor: y(30),
            assetId: accountA,
            recordTime: DateTime(2026, 2, 20, 10).millisecondsSinceEpoch,
          ),
        ];

        final groups = groupRecordsByMonth(
          records: records,
          getRecordTime: (r) => r.recordTime,
          getDelta: (r) => recordForwardDelta(record: r, accountId: accountA),
        );

        expect(groups.length, 2);
        expect(groups[0].year, 2026);
        expect(groups[0].month, 3);
        expect(groups[0].items.length, 2);
        expect(groups[0].inflow, y(200));
        expect(groups[0].outflow, y(50));

        expect(groups[1].year, 2026);
        expect(groups[1].month, 2);
        expect(groups[1].items.length, 1);
        expect(groups[1].inflow, BigInt.zero);
        expect(groups[1].outflow, y(30));
      },
    );
  });

  group('NaturalMonthPeriod & Fund Monthly Statements', () {
    test(
      'NaturalMonthPeriod bounds, leap years, contains, and year crossings',
      () {
        const feb2024 = NaturalMonthPeriod(year: 2024, month: 2);
        expect(feb2024.start, DateTime(2024, 2, 1, 0, 0, 0, 0));
        expect(feb2024.end, DateTime(2024, 2, 29, 23, 59, 59, 999));
        expect(feb2024.contains(feb2024.startMs), isTrue);
        expect(feb2024.contains(feb2024.endMs), isTrue);
        expect(feb2024.contains(feb2024.startMs - 1), isFalse);
        expect(feb2024.contains(feb2024.endMs + 1), isFalse);

        const feb2026 = NaturalMonthPeriod(year: 2026, month: 2);
        expect(feb2026.end, DateTime(2026, 2, 28, 23, 59, 59, 999));

        const jan2026 = NaturalMonthPeriod(year: 2026, month: 1);
        expect(
          jan2026.previous(),
          const NaturalMonthPeriod(year: 2025, month: 12),
        );
        expect(jan2026.next(), const NaturalMonthPeriod(year: 2026, month: 2));

        const dec2026 = NaturalMonthPeriod(year: 2026, month: 12);
        expect(dec2026.next(), const NaturalMonthPeriod(year: 2027, month: 1));
        expect(
          dec2026.previous(),
          const NaturalMonthPeriod(year: 2026, month: 11),
        );
      },
    );

    test(
      'calculateFundMonthlyStatements walks backward across years, carries forward empty past months, and nulls unstarted future empty months',
      () {
        final today = DateTime(2026, 4, 20);
        // Sorted newest-first:
        // 2026-04-10: expense 50 (-50)
        // 2026-02-15: income 200 (+200)
        // 2025-11-10: income 300 (+300)
        final records = [
          ReconRecord(
            id: 'r-2026-04',
            type: RecordType.expense,
            moneyMinor: y(50),
            assetId: accountA,
            recordTime: DateTime(2026, 4, 10, 12).millisecondsSinceEpoch,
          ),
          ReconRecord(
            id: 'r-2026-02',
            type: RecordType.income,
            moneyMinor: y(200),
            assetId: accountA,
            recordTime: DateTime(2026, 2, 15, 12).millisecondsSinceEpoch,
          ),
          ReconRecord(
            id: 'r-2025-11',
            type: RecordType.income,
            moneyMinor: y(300),
            assetId: accountA,
            recordTime: DateTime(2025, 11, 10, 12).millisecondsSinceEpoch,
          ),
        ];

        final stmts2026 = calculateFundMonthlyStatements(
          currentBalance: y(1000),
          accountId: accountA,
          accountCurrency: 'CNY',
          records: records,
          selectedYear: 2026,
          today: today,
        );
        expect(stmts2026.length, 12);
        expect(stmts2026.map((s) => s.period.month).toList(), [
          12,
          11,
          10,
          9,
          8,
          7,
          6,
          5,
          4,
          3,
          2,
          1,
        ]);

        FundMonthlyStatementItem monthOf(
          List<FundMonthlyStatementItem> list,
          int m,
        ) => list.firstWhere((s) => s.period.month == m);

        // Future unstarted months (5..12) have null endingBalance.
        for (var m = 5; m <= 12; m++) {
          final item = monthOf(stmts2026, m);
          expect(item.isFutureUnstarted, isTrue);
          expect(item.isCurrentMonth, isFalse);
          expect(item.recordCount, 0);
          expect(item.endingBalance, isNull);
        }

        // Current month (4): inflow 0, outflow 50, net -50, endingBalance 1000.
        final m4 = monthOf(stmts2026, 4);
        expect(m4.isCurrentMonth, isTrue);
        expect(m4.isFutureUnstarted, isFalse);
        expect(m4.recordCount, 1);
        expect(m4.inflow, BigInt.zero);
        expect(m4.outflow, y(50));
        expect(m4.netDelta, -y(50));
        expect(m4.endingBalance, y(1000));

        // Empty past month (3): carries forward 1050.
        final m3 = monthOf(stmts2026, 3);
        expect(m3.recordCount, 0);
        expect(m3.endingBalance, y(1050));

        // Month 2: inflow 200, endingBalance 1050.
        final m2 = monthOf(stmts2026, 2);
        expect(m2.recordCount, 1);
        expect(m2.inflow, y(200));
        expect(m2.netDelta, y(200));
        expect(m2.endingBalance, y(1050));

        // Month 1: empty past month before Feb +200 -> 850.
        final m1 = monthOf(stmts2026, 1);
        expect(m1.recordCount, 0);
        expect(m1.endingBalance, y(850));

        // Previous year (2025): rolls back 2026 records (-50 + 200 = +150) -> Dec 2025 end = 850!
        final stmts2025 = calculateFundMonthlyStatements(
          currentBalance: y(1000),
          accountId: accountA,
          accountCurrency: 'CNY',
          records: records,
          selectedYear: 2025,
          today: today,
        );
        expect(monthOf(stmts2025, 12).endingBalance, y(850));
        expect(monthOf(stmts2025, 11).endingBalance, y(850));
        expect(monthOf(stmts2025, 11).inflow, y(300));
        expect(monthOf(stmts2025, 10).endingBalance, y(550));
        expect(monthOf(stmts2025, 1).endingBalance, y(550));
      },
    );

    test(
      'calculateFundMonthlyStatements handles pre-recorded future bills & multi-currency snapshots',
      () {
        final today = DateTime(2026, 4, 20);
        final records = [
          // Future pre-recorded USD transfer source (uses sm = 100 USD)
          ReconRecord(
            id: 'future-usd',
            type: RecordType.transfer,
            moneyMinor: y(720),
            fromAssetId: accountA,
            toAssetId: accountB,
            recordTime: DateTime(2026, 8, 5, 10).millisecondsSinceEpoch,
            currency: CurrencySnapshot(
              sourceCode: 'USD',
              sourceGross: y(100),
              baseCode: 'CNY',
              baseAmount: y(720),
              assetCode: 'CNY',
              assetNet: y(720),
            ),
          ),
          // Current-month expense in USD (uses am = 25 USD)
          ReconRecord(
            id: 'curr-usd',
            type: RecordType.expense,
            moneyMinor: y(180),
            assetId: accountA,
            recordTime: DateTime(2026, 4, 10, 10).millisecondsSinceEpoch,
            currency: CurrencySnapshot(
              sourceCode: 'EUR',
              sourceGross: y(23),
              baseCode: 'CNY',
              baseAmount: y(180),
              assetCode: 'USD',
              assetNet: y(25),
            ),
          ),
        ];

        final stmts = calculateFundMonthlyStatements(
          currentBalance: y(500),
          accountId: accountA,
          accountCurrency: 'USD',
          records: records,
          selectedYear: 2026,
          today: today,
        );

        FundMonthlyStatementItem m(int month) =>
            stmts.firstWhere((s) => s.period.month == month);

        // Months 9..12 have no records in or after them -> null.
        expect(m(12).endingBalance, isNull);
        expect(m(9).endingBalance, isNull);
        // Month 8 has future-usd (-100) -> endingBalance 500.
        expect(m(8).recordCount, 1);
        expect(m(8).outflow, y(100));
        expect(m(8).endingBalance, y(500));
        // Months 5..7 are empty future months BEFORE Month 8's future record -> carry forward 600!
        expect(m(7).endingBalance, y(600));
        expect(m(5).endingBalance, y(600));
        // Month 4 has curr-usd (-25) -> endingBalance 600, Month 3 endingBalance 625.
        expect(m(4).outflow, y(25));
        expect(m(4).endingBalance, y(600));
        expect(m(3).endingBalance, y(625));
      },
    );

    test(
      'filterVisibleFundMonthlyStatements always keeps current month even at 0 records and folds other empty months',
      () {
        final today = DateTime(2026, 4, 20);
        // Zero records in current year 2026:
        final emptyYearStmts = calculateFundMonthlyStatements(
          currentBalance: y(1000),
          accountId: accountA,
          records: const [],
          selectedYear: 2026,
          today: today,
        );

        final folded = filterVisibleFundMonthlyStatements(
          statements: emptyYearStmts,
          today: today,
        );
        expect(folded.hiddenEmptyCount, 11);
        expect(folded.visible.length, 1);
        expect(
          folded.visible.first.period,
          const NaturalMonthPeriod(year: 2026, month: 4),
        );
        expect(folded.visible.first.isCurrentMonth, isTrue);

        final expanded = filterVisibleFundMonthlyStatements(
          statements: emptyYearStmts,
          today: today,
          includeEmpty: true,
        );
        expect(expanded.hiddenEmptyCount, 11);
        expect(expanded.visible.length, 12);

        // Past year 2025 with zero records -> visible empty, hiddenEmptyCount = 12.
        final pastEmptyStmts = calculateFundMonthlyStatements(
          currentBalance: y(1000),
          accountId: accountA,
          records: const [],
          selectedYear: 2025,
          today: today,
        );
        final pastFolded = filterVisibleFundMonthlyStatements(
          statements: pastEmptyStmts,
          today: today,
        );
        expect(pastFolded.visible, isEmpty);
        expect(pastFolded.hiddenEmptyCount, 12);
      },
    );
  });

  group('Contiguous reimbursement receipt folding (reconciliation.md R5)', () {
    test('empty list returns empty entries', () {
      final entries = groupContiguousReimburseReceipts<ReconRecord>(
        records: const [],
        getId: (r) => r.id,
        getType: (r) => r.type,
        getRecordTime: (r) => r.recordTime,
        getForwardDelta: (r) =>
            recordForwardDelta(record: r, accountId: accountA),
      );
      expect(entries, isEmpty);
    });

    test('isolated single type=15 receipt stays unfolded as single entry', () {
      final t1 = DateTime(2026, 12, 5, 9, 15).millisecondsSinceEpoch;
      final t2 = DateTime(2026, 12, 8, 18, 0).millisecondsSinceEpoch;
      final t3 = DateTime(2026, 12, 9, 12, 30).millisecondsSinceEpoch;

      final records = [
        ReconRecord(
          id: 'exp-new',
          type: RecordType.expense,
          moneyMinor: y(30),
          assetId: accountA,
          recordTime: t3,
        ),
        ReconRecord(
          id: 'reimb-solo',
          type: RecordType.reimburseReceipt,
          moneyMinor: y(80),
          assetId: accountA,
          recordTime: t2,
        ),
        ReconRecord(
          id: 'exp-old',
          type: RecordType.expense,
          moneyMinor: y(50),
          assetId: accountA,
          recordTime: t1,
        ),
      ];

      final entries = groupContiguousReimburseReceipts<ReconRecord>(
        records: records,
        getId: (r) => r.id,
        getType: (r) => r.type,
        getRecordTime: (r) => r.recordTime,
        getForwardDelta: (r) =>
            recordForwardDelta(record: r, accountId: accountA),
      );

      expect(entries.length, 3);
      expect(entries[0], isA<AccountFlowSingleEntry<ReconRecord>>());
      expect(entries[1], isA<AccountFlowSingleEntry<ReconRecord>>());
      expect(entries[2], isA<AccountFlowSingleEntry<ReconRecord>>());
      expect(
        (entries[1] as AccountFlowSingleEntry<ReconRecord>).record.id,
        'reimb-solo',
      );
    });

    test(
      'contiguous >= 2 type=15 receipts fold with exact totalDeltaMinor and monotonic running balance closure',
      () {
        final tOld = DateTime(2026, 12, 5, 9, 15).millisecondsSinceEpoch;
        final tReimb1 = DateTime(2026, 12, 8, 18, 0).millisecondsSinceEpoch;
        final tReimb2 = DateTime(2026, 12, 8, 18, 0).millisecondsSinceEpoch;
        final tReimb3 = DateTime(2026, 12, 8, 18, 0).millisecondsSinceEpoch;
        final tNew = DateTime(2026, 12, 9, 12, 30).millisecondsSinceEpoch;

        // Ordered newest-first: record_time DESC, record_id DESC
        // Current balance = 1170.00
        // Before exp-new (-30): 1200.00
        // Before r3 (+120): 1080.00
        // Before r2 (+80): 1000.00
        // Before r1 (+50): 950.00 (== B_after of exp-old)
        final records = [
          ReconRecord(
            id: 'exp-new',
            type: RecordType.expense,
            moneyMinor: y(30),
            assetId: accountA,
            recordTime: tNew,
          ),
          ReconRecord(
            id: 'r3',
            type: RecordType.reimburseReceipt,
            moneyMinor: y(120),
            assetId: accountA,
            recordTime: tReimb3,
          ),
          ReconRecord(
            id: 'r2',
            type: RecordType.reimburseReceipt,
            moneyMinor: y(80),
            assetId: accountA,
            recordTime: tReimb2,
          ),
          ReconRecord(
            id: 'r1',
            type: RecordType.reimburseReceipt,
            moneyMinor: y(50),
            assetId: accountA,
            recordTime: tReimb1,
          ),
          ReconRecord(
            id: 'exp-old',
            type: RecordType.expense,
            moneyMinor: y(50),
            assetId: accountA,
            recordTime: tOld,
          ),
        ];

        final balances = computeReconciliationBalances(
          currentBalance: y(1170),
          accountId: accountA,
          accountCurrency: 'CNY',
          records: records,
        );

        final entries = groupContiguousReimburseReceipts<ReconRecord>(
          records: records,
          getId: (r) => r.id,
          getType: (r) => r.type,
          getRecordTime: (r) => r.recordTime,
          getForwardDelta: (r) => recordForwardDelta(
            record: r,
            accountId: accountA,
            accountCurrency: 'CNY',
          ),
        );

        expect(entries.length, 3);
        expect(entries[0], isA<AccountFlowSingleEntry<ReconRecord>>());
        expect(
          entries[1],
          isA<AccountFlowReimburseReceiptFoldGroup<ReconRecord>>(),
        );
        expect(entries[2], isA<AccountFlowSingleEntry<ReconRecord>>());

        final group =
            entries[1] as AccountFlowReimburseReceiptFoldGroup<ReconRecord>;
        expect(group.groupKey, 'reimb-fold-r3');
        expect(group.newestRecordId, 'r3');
        expect(group.records.map((r) => r.id).toList(), ['r3', 'r2', 'r1']);
        expect(group.totalDeltaMinor, y(250));
        expect(group.newestTimeMs, tReimb3);
        expect(group.oldestTimeMs, tReimb1);

        // Strict monotonic step closure:
        // B_after(exp-old) + group.totalDeltaMinor == B_after(group.newestRecordId)
        // B_after(group.newestRecordId) - 30 == B_after(exp-new)
        expect(balances['exp-old'], y(950));
        expect(balances[group.newestRecordId], y(1200));
        expect(balances['exp-new'], y(1170));
        expect(
          balances['exp-old']! + group.totalDeltaMinor,
          balances[group.newestRecordId],
        );
        expect(balances[group.newestRecordId]! - y(30), balances['exp-new']);
      },
    );

    test(
      'non-15 record breaks contiguous run into separate groups and never pulls across transactions',
      () {
        final base = DateTime(2026, 12, 10, 10).millisecondsSinceEpoch;
        final records = [
          ReconRecord(
            id: 'r-top-2',
            type: RecordType.reimburseReceipt,
            moneyMinor: y(40),
            assetId: accountA,
            recordTime: base + 5000,
          ),
          ReconRecord(
            id: 'r-top-1',
            type: RecordType.reimburseReceipt,
            moneyMinor: y(60),
            assetId: accountA,
            recordTime: base + 4000,
          ),
          ReconRecord(
            id: 'mid-exp',
            type: RecordType.expense,
            moneyMinor: y(25),
            assetId: accountA,
            recordTime: base + 3000,
          ),
          ReconRecord(
            id: 'r-bot-2',
            type: RecordType.reimburseReceipt,
            moneyMinor: y(70),
            assetId: accountA,
            recordTime: base + 2000,
          ),
          ReconRecord(
            id: 'r-bot-1',
            type: RecordType.reimburseReceipt,
            moneyMinor: y(30),
            assetId: accountA,
            recordTime: base + 1000,
          ),
        ];

        final entries = groupContiguousReimburseReceipts<ReconRecord>(
          records: records,
          getId: (r) => r.id,
          getType: (r) => r.type,
          getRecordTime: (r) => r.recordTime,
          getForwardDelta: (r) =>
              recordForwardDelta(record: r, accountId: accountA),
        );

        expect(entries.length, 3);
        final topGroup =
            entries[0] as AccountFlowReimburseReceiptFoldGroup<ReconRecord>;
        final midEntry = entries[1] as AccountFlowSingleEntry<ReconRecord>;
        final botGroup =
            entries[2] as AccountFlowReimburseReceiptFoldGroup<ReconRecord>;

        expect(topGroup.groupKey, 'reimb-fold-r-top-2');
        expect(topGroup.totalDeltaMinor, y(100));
        expect(topGroup.newestTimeMs, base + 5000);
        expect(topGroup.oldestTimeMs, base + 4000);
        expect(midEntry.record.id, 'mid-exp');
        expect(botGroup.groupKey, 'reimb-fold-r-bot-2');
        expect(botGroup.totalDeltaMinor, y(100));
        expect(botGroup.newestTimeMs, base + 2000);
        expect(botGroup.oldestTimeMs, base + 1000);
      },
    );

    test(
      'foreign-currency reimbursement receipts sum exact account-currency deltas via CurrencySnapshot',
      () {
        final t1 = DateTime(2026, 12, 1, 9, 0).millisecondsSinceEpoch;
        final t2 = DateTime(2026, 12, 3, 14, 0).millisecondsSinceEpoch;

        final records = [
          ReconRecord(
            id: 'usd-r2',
            type: RecordType.reimburseReceipt,
            moneyMinor: y(720),
            assetId: accountA,
            recordTime: t2,
            currency: CurrencySnapshot(
              sourceCode: 'CNY',
              sourceGross: y(720),
              baseCode: 'CNY',
              baseAmount: y(720),
              assetCode: 'USD',
              assetNet: y(100),
            ),
          ),
          ReconRecord(
            id: 'usd-r1',
            type: RecordType.reimburseReceipt,
            moneyMinor: y(360),
            assetId: accountA,
            recordTime: t1,
            currency: CurrencySnapshot(
              sourceCode: 'CNY',
              sourceGross: y(360),
              baseCode: 'CNY',
              baseAmount: y(360),
              assetCode: 'USD',
              assetNet: y(50),
            ),
          ),
        ];

        final entries = groupContiguousReimburseReceipts<ReconRecord>(
          records: records,
          getId: (r) => r.id,
          getType: (r) => r.type,
          getRecordTime: (r) => r.recordTime,
          getForwardDelta: (r) => recordForwardDelta(
            record: r,
            accountId: accountA,
            accountCurrency: 'USD',
          ),
        );

        expect(entries.length, 1);
        final group =
            entries.single as AccountFlowReimburseReceiptFoldGroup<ReconRecord>;
        expect(group.totalDeltaMinor, y(150));
        expect(group.newestRecordId, 'usd-r2');
        expect(group.newestTimeMs, t2);
        expect(group.oldestTimeMs, t1);
      },
    );
  });

  group('Standalone balance adjustment edit recalculation (core-ledger-flow.md R7)', () {
    List<ReconRecord> sortReconDesc(Iterable<ReconRecord> list) {
      final copy = [...list];
      copy.sort((a, b) {
        final tc = b.recordTime.compareTo(a.recordTime);
        return tc != 0 ? tc : b.id.compareTo(a.id);
      });
      return copy;
    }

    test(
      'effectiveBalanceAdjustAssetId aligns balanceEffects & recordForwardDelta for canonical and legacy asset_id rows',
      () {
        expect(effectiveBalanceAdjustAssetId(accountA, noRef), accountA);
        expect(effectiveBalanceAdjustAssetId(noRef, accountB), accountB);
        expect(effectiveBalanceAdjustAssetId(noRef, noRef), noRef);

        final legacyFacts = EntryFacts(
          type: RecordType.balanceAdjust,
          moneyMinor: y(125),
          fromAssetId: noRef,
          assetId: accountB,
        );
        final legacyRecon = ReconRecord(
          id: 'legacy-adj',
          type: RecordType.balanceAdjust,
          moneyMinor: y(125),
          fromAssetId: noRef,
          assetId: accountB,
        );
        final fxDeltas = balanceEffects(legacyFacts);
        expect(fxDeltas.single.assetId, accountB);
        expect(fxDeltas.single.minor, y(125));
        expect(
          recordForwardDelta(record: legacyRecon, accountId: accountB),
          y(125),
        );
      },
    );

    test(
      'Fund account golden vector: targetBalance & signedDelta edits in-place, moving across earlier/later bills, and same-ms record_id tie-breaker',
      () {
        // Timeline on accountA (starting balance 1000.00):
        // t=1000 ('r-exp-1'): expense -100.00 -> after = 900.00
        // t=2000 ('r-inc-1'): income +300.00  -> after = 1200.00
        // t=3000 ('r-adj'):   balanceAdjust +50.00 -> after = 1250.00
        // t=4000 ('r-exp-2'): expense -200.00 -> after = 1050.00
        // t=5000 ('r-inc-2'): income +80.00   -> current = 1130.00
        final rExp1 = ReconRecord(
          id: 'r-exp-1',
          type: RecordType.expense,
          moneyMinor: y(100),
          assetId: accountA,
          recordTime: 1000,
        );
        final rInc1 = ReconRecord(
          id: 'r-inc-1',
          type: RecordType.income,
          moneyMinor: y(300),
          assetId: accountA,
          recordTime: 2000,
        );
        final rAdj = ReconRecord(
          id: 'r-adj',
          type: RecordType.balanceAdjust,
          moneyMinor: y(50),
          fromAssetId: accountA,
          recordTime: 3000,
        );
        final rExp2 = ReconRecord(
          id: 'r-exp-2',
          type: RecordType.expense,
          moneyMinor: y(200),
          assetId: accountA,
          recordTime: 4000,
        );
        final rInc2 = ReconRecord(
          id: 'r-inc-2',
          type: RecordType.income,
          moneyMinor: y(80),
          assetId: accountA,
          recordTime: 5000,
        );
        final all = sortReconDesc([rExp1, rInc1, rAdj, rExp2, rInc2]);
        final initialCurrent = y(1130);

        final initialRecon = computeReconciliationBalances(
          currentBalance: initialCurrent,
          accountId: accountA,
          records: all,
        );
        expect(initialRecon['r-exp-1'], y(900));
        expect(initialRecon['r-inc-1'], y(1200));
        expect(initialRecon['r-adj'], y(1250));
        expect(initialRecon['r-exp-2'], y(1050));
        expect(initialRecon['r-inc-2'], y(1130));

        // 1. In-place targetBalance edit at t=3000: set target balance T = 1500.00
        // Before balance at t=3000 is 1200.00 -> newDiff = +300.00 (+250.00 shift)
        final editInPlace = evaluateBalanceAdjustEdit(
          accountId: accountA,
          currentAssetBalanceMinor: initialCurrent,
          editingRecordId: 'r-adj',
          oldDiffMinor: y(50),
          targetRecordTimeMs: 3000,
          accountRecords: all,
          mode: BalanceAdjustEditMode.targetBalance,
          targetBalanceMinor: y(1500),
        );
        expect(editInPlace.beforeBalanceAtTargetTimeMinor, y(1200));
        expect(editInPlace.newDiffMinor, y(300));
        expect(editInPlace.afterBalanceAtTargetTimeMinor, y(1500));
        expect(editInPlace.projectedCurrentBalanceMinor, y(1380));

        final afterInPlaceRecords = sortReconDesc([
          rExp1,
          rInc1,
          ReconRecord(
            id: 'r-adj',
            type: RecordType.balanceAdjust,
            moneyMinor: editInPlace.newDiffMinor,
            fromAssetId: accountA,
            recordTime: 3000,
          ),
          rExp2,
          rInc2,
        ]);
        final reconInPlace = computeReconciliationBalances(
          currentBalance: editInPlace.projectedCurrentBalanceMinor,
          accountId: accountA,
          records: afterInPlaceRecords,
        );
        // Pre-adjustment balances strictly invariant!
        expect(reconInPlace['r-exp-1'], y(900));
        expect(reconInPlace['r-inc-1'], y(1200));
        // Adjustment point equals exact target T = 1500.00; subsequent rows shift by +250.00!
        expect(reconInPlace['r-adj'], y(1500));
        expect(reconInPlace['r-exp-2'], y(1300));
        expect(reconInPlace['r-inc-2'], y(1380));

        // 2. Move timestamp EARLIER to t'=1500 (between r-exp-1 [900] and r-inc-1 [+300]) with targetBalance T = 1000.00:
        // Before balance at t'=1500 must be 900.00 -> newDiff = +100.00!
        final editMoveEarlier = evaluateBalanceAdjustEdit(
          accountId: accountA,
          currentAssetBalanceMinor: initialCurrent,
          editingRecordId: 'r-adj',
          oldDiffMinor: y(50),
          targetRecordTimeMs: 1500,
          accountRecords: all,
          mode: BalanceAdjustEditMode.targetBalance,
          targetBalanceMinor: y(1000),
        );
        expect(editMoveEarlier.beforeBalanceAtTargetTimeMinor, y(900));
        expect(editMoveEarlier.newDiffMinor, y(100));
        expect(editMoveEarlier.projectedCurrentBalanceMinor, y(1180));

        final reconMovedEarlier = computeReconciliationBalances(
          currentBalance: editMoveEarlier.projectedCurrentBalanceMinor,
          accountId: accountA,
          records: sortReconDesc([
            rExp1,
            rInc1,
            ReconRecord(
              id: 'r-adj',
              type: RecordType.balanceAdjust,
              moneyMinor: editMoveEarlier.newDiffMinor,
              fromAssetId: accountA,
              recordTime: 1500,
            ),
            rExp2,
            rInc2,
          ]),
        );
        expect(reconMovedEarlier['r-exp-1'], y(900)); // Pre-t' unchanged!
        expect(reconMovedEarlier['r-adj'], y(1000)); // Exact T!
        expect(reconMovedEarlier['r-inc-1'], y(1300));
        expect(reconMovedEarlier['r-exp-2'], y(1100));
        expect(reconMovedEarlier['r-inc-2'], y(1180));

        // 3. Same-millisecond tie-breaker (`record_time == 4000`):
        // 'r-adj' < 'r-exp-2' lexicographically, so in DESC order 'r-exp-2' is NEWER than 'r-adj'!
        // Therefore at t'=4000, r-exp-2 (-200) is STILL after r-adj, so beforeBalanceAtTarget == 1200.00!
        final tieOlderId = evaluateBalanceAdjustEdit(
          accountId: accountA,
          currentAssetBalanceMinor: initialCurrent,
          editingRecordId: 'r-adj',
          oldDiffMinor: y(50),
          targetRecordTimeMs: 4000,
          accountRecords: all,
          mode: BalanceAdjustEditMode.targetBalance,
          targetBalanceMinor: y(1200),
        );
        expect(tieOlderId.beforeBalanceAtTargetTimeMinor, y(1200));
        expect(tieOlderId.newDiffMinor, BigInt.zero);

        // Conversely, if editing record has id 'z-adj' > 'r-exp-2' at t'=4000, 'z-adj' is NEWER than 'r-exp-2',
        // so r-exp-2 (-200) is already included in beforeBalance (1200 - 200 = 1000.00)!
        final allWithZ = sortReconDesc([
          rExp1,
          rInc1,
          ReconRecord(
            id: 'z-adj',
            type: RecordType.balanceAdjust,
            moneyMinor: y(50),
            fromAssetId: accountA,
            recordTime: 3000,
          ),
          rExp2,
          rInc2,
        ]);
        final tieNewerId = evaluateBalanceAdjustEdit(
          accountId: accountA,
          currentAssetBalanceMinor: initialCurrent,
          editingRecordId: 'z-adj',
          oldDiffMinor: y(50),
          targetRecordTimeMs: 4000,
          accountRecords: allWithZ,
          mode: BalanceAdjustEditMode.signedDelta,
          signedDeltaMinor: -y(40),
        );
        expect(tieNewerId.beforeBalanceAtTargetTimeMinor, y(1000));
        expect(tieNewerId.afterBalanceAtTargetTimeMinor, y(960));
        expect(tieNewerId.projectedCurrentBalanceMinor, y(1040));
      },
    );

    test(
      'Credit card negative/surplus balances, foreign-currency USD transfers & recordless Mode B1 fixedDepositInfo parity',
      () {
        // A) Credit card: started at 0, expense -300 at t=1000, balanceAdjust -100 at t=2000 (after = -400),
        // repayment transfer +150 at t=3000 -> currentBalance = -250.00 (欠款 250.00).
        final ccExp = ReconRecord(
          id: 'cc-exp',
          type: RecordType.expense,
          moneyMinor: y(300),
          assetId: accountB,
          recordTime: 1000,
        );
        final ccAdj = ReconRecord(
          id: 'cc-adj',
          type: RecordType.balanceAdjust,
          moneyMinor: -y(100),
          fromAssetId: accountB,
          recordTime: 2000,
        );
        final ccRepay = ReconRecord(
          id: 'cc-repay',
          type: RecordType.transfer,
          moneyMinor: y(150),
          fromAssetId: accountA,
          toAssetId: accountB,
          recordTime: 3000,
        );
        final ccRecords = [ccRepay, ccAdj, ccExp];

        // Edit cc-adj target balance at t=2000 to debt 500.00 (`targetBalanceMinor = -500.00`):
        // beforeBalance at t=2000 is -300.00 -> newDiff = -200.00, current becomes -350.00!
        final ccRes = evaluateBalanceAdjustEdit(
          accountId: accountB,
          currentAssetBalanceMinor: -y(250),
          editingRecordId: 'cc-adj',
          oldDiffMinor: -y(100),
          targetRecordTimeMs: 2000,
          accountRecords: ccRecords,
          mode: BalanceAdjustEditMode.targetBalance,
          targetBalanceMinor: -y(500),
        );
        expect(ccRes.beforeBalanceAtTargetTimeMinor, -y(300));
        expect(ccRes.newDiffMinor, -y(200));
        expect(ccRes.afterBalanceAtTargetTimeMinor, -y(500));
        expect(ccRes.projectedCurrentBalanceMinor, -y(350));

        // B) USD account with later cross-currency transfer + recordless Mode B1 deposit anchor
        final usdAdj = ReconRecord(
          id: 'usd-adj',
          type: RecordType.balanceAdjust,
          moneyMinor: y(20),
          fromAssetId: accountA,
          recordTime: 1000,
        );
        final fxIn = ReconRecord(
          id: 'fx-in',
          type: RecordType.transfer,
          moneyMinor: y(720), // CNY source
          fromAssetId: accountB,
          toAssetId: accountA,
          recordTime: 2000,
          currency: CurrencySnapshot(
            sourceCode: 'CNY',
            sourceGross: y(720),
            baseCode: 'CNY',
            baseAmount: y(720),
            assetCode: 'USD',
            assetNet: y(100), // +100.00 USD on accountA
          ),
        );
        final recordlessFd = FixedDepositItem(
          moneyMinor: y(50),
          fromAssetId: noRef,
          updateAssetBalance:
              true, // legacy recordless Mode B1 (+50.00 USD at t=3000)
          annualRate: DecimalValue.parse('0.03'),
          periodUnit: DepositPeriodUnit.year,
          periodCount: 1,
          depositDate: 3000,
          dueDate: 31536003000,
          expectedIncomeMinor: y(1.5),
          currency: 'USD',
          assetCurrency: 'USD',
          assetMoneyMinor: y(50),
          baseCurrency: 'CNY',
          baseMoneyMinor: y(360),
          status: FixedDepositStatus.running,
        );
        final fdJson = encodeFixedDepositList([recordlessFd]);
        // Suppose initial USD balance was 200, +20 adj (220), +100 fxIn (320), +50 recordlessFd -> current = 370.00 USD
        final usdRes = evaluateBalanceAdjustEdit(
          accountId: accountA,
          accountCurrency: 'USD',
          fixedDepositInfo: fdJson,
          currentAssetBalanceMinor: y(370),
          editingRecordId: 'usd-adj',
          oldDiffMinor: y(20),
          targetRecordTimeMs: 1000,
          accountRecords: [fxIn, usdAdj],
          mode: BalanceAdjustEditMode.targetBalance,
          targetBalanceMinor: y(250),
        );
        expect(usdRes.beforeBalanceAtTargetTimeMinor, y(200));
        expect(usdRes.newDiffMinor, y(50));
        expect(usdRes.projectedCurrentBalanceMinor, y(400));

        final usdRecon = computeReconciliationBalances(
          currentBalance: usdRes.projectedCurrentBalanceMinor,
          accountId: accountA,
          accountCurrency: 'USD',
          fixedDepositInfo: fdJson,
          records: [
            fxIn,
            ReconRecord(
              id: 'usd-adj',
              type: RecordType.balanceAdjust,
              moneyMinor: usdRes.newDiffMinor,
              fromAssetId: accountA,
              recordTime: 1000,
            ),
          ],
        );
        expect(usdRecon['usd-adj'], y(250));
        expect(usdRecon['fx-in'], y(350)); // +50 recordlessFd at t=3000 -> 400!
      },
    );

    test(
      'Deposit reconciliation balances honor loan_info ded_list, same-minute +2ms ordering, backdated ded_list, and manual settlement anchors',
      () {
        const depId = 77;
        // 1) Deposit 1000 at t=1001, ded_list 300 at t=2000 (+2ms -> 2002), partial refund 200 at t=3001 -> current header 500
        final loanWithDedList = LoanInfo(
          startDate: 1000,
          isDeposit: true,
          expenseEntries: [
            DepositExpenseEntry(
              recordId: 'conv-1',
              amountMinor: y(300),
              timeMs: 2000,
            ),
          ],
        ).encode();

        final balances = computeReconciliationBalances(
          currentBalance: y(500),
          accountId: depId,
          accountCurrency: 'CNY',
          isDebtAccount: true,
          loanInfo: loanWithDedList,
          records: [
            ReconRecord(
              id: 'refund-200',
              type: RecordType.collect,
              moneyMinor: y(200),
              recordTime: 3001,
              fromAssetId: depId,
              toAssetId: accountA,
            ),
            ReconRecord(
              id: 'pay-1000',
              type: RecordType.lendOut,
              moneyMinor: y(1000),
              recordTime: 1001,
              fromAssetId: accountA,
              toAssetId: depId,
            ),
          ],
        );
        expect(balances['pay-1000'], y(1000));
        expect(balances['refund-200'], y(500));

        // 2) Same-minute conversion (`timeMs == 1000` -> 1002 > `pay` 1001) + backdated conversion (`timeMs == 500` -> 502 < `pay` 1001)
        final backdatedAndSameMinLoan = LoanInfo(
          startDate: 1000,
          isDeposit: true,
          expenseEntries: [
            DepositExpenseEntry(
              recordId: 'conv-early',
              amountMinor: y(150),
              timeMs: 500,
            ),
            DepositExpenseEntry(
              recordId: 'conv-same-min',
              amountMinor: y(250),
              timeMs: 1000,
            ),
          ],
        ).encode();
        final backdatedBalances = computeReconciliationBalances(
          currentBalance: y(500),
          accountId: depId,
          accountCurrency: 'CNY',
          isDebtAccount: true,
          loanInfo: backdatedAndSameMinLoan,
          records: [
            ReconRecord(
              id: 'refund-100',
              type: RecordType.collect,
              moneyMinor: y(100),
              recordTime: 2001,
              fromAssetId: depId,
              toAssetId: accountA,
            ),
            ReconRecord(
              id: 'pay-1000',
              type: RecordType.lendOut,
              moneyMinor: y(1000),
              recordTime: 1001,
              fromAssetId: accountA,
              toAssetId: depId,
            ),
          ],
        );
        // After pay-1000 (1001): 1000 - 150 (early) = 850 (conv-same-min at 1002 not yet applied)
        expect(backdatedBalances['pay-1000'], y(850));
        // After refund-100 (2001): 850 - 250 (1002) - 100 = 500 (matches currentBalance 500 without premature 0 clamp drift!)
        expect(backdatedBalances['refund-100'], y(500));

        // 3) Manually settled loan with post-settlement pure interest row (`type = 10`) zeroes running principal after `sa`
        final settledLoan = LoanInfo(
          startDate: 1000,
          manualSettled: true,
          settledSnapshotMinor: y(700),
          settledAtMs: 2500,
        ).encode();
        final postSettleInterest = computeReconciliationBalances(
          currentBalance: BigInt.zero,
          accountId: 88,
          accountCurrency: 'CNY',
          isDebtAccount: true,
          loanInfo: settledLoan,
          records: [
            ReconRecord(
              id: 'int-after',
              type: RecordType.debtInterest,
              subType: RecordDirection.expense,
              moneyMinor: y(20),
              recordTime: 3002,
              fromAssetId: accountA,
              toAssetId: 88,
            ),
            ReconRecord(
              id: 'repay-300',
              type: RecordType.repay,
              moneyMinor: y(300),
              recordTime: 2001,
              fromAssetId: accountA,
              toAssetId: 88,
            ),
            ReconRecord(
              id: 'borrow-1000',
              type: RecordType.borrowIn,
              moneyMinor: y(1000),
              recordTime: 1001,
              fromAssetId: 88,
              toAssetId: accountA,
            ),
          ],
        );
        expect(postSettleInterest['borrow-1000'], y(1000));
        expect(postSettleInterest['repay-300'], y(700));
        expect(postSettleInterest['int-after'], BigInt.zero);

        // 4) Backdated `settleDeposit` (`ded_rid` at 2002 before `add-500` at 3001, while wall-clock `sa` is 9000)
        //    anchors `ded_m` at `deductionRecordTimesById[ded_rid]` so the newest row matches header `0.00`!
        final backdatedSettleLoan = LoanInfo(
          startDate: 1000,
          isDeposit: true,
          manualSettled: true,
          settledSnapshotMinor: y(200),
          settledAtMs: 9000,
          deductionRecordId: 'ded-200',
          deductionMinor: y(200),
        ).encode();
        final backdatedSettleBalances = computeReconciliationBalances(
          currentBalance: BigInt.zero,
          accountId: depId,
          accountCurrency: 'CNY',
          isDebtAccount: true,
          loanInfo: backdatedSettleLoan,
          deductionRecordTimesById: const {'ded-200': 2002},
          records: [
            ReconRecord(
              id: 'add-500',
              type: RecordType.lendOut,
              moneyMinor: y(500),
              recordTime: 3001,
              fromAssetId: accountA,
              toAssetId: depId,
            ),
            ReconRecord(
              id: 'refund-800',
              type: RecordType.collect,
              moneyMinor: y(800),
              recordTime: 2001,
              fromAssetId: depId,
              toAssetId: accountA,
            ),
            ReconRecord(
              id: 'pay-500',
              type: RecordType.lendOut,
              moneyMinor: y(500),
              recordTime: 1001,
              fromAssetId: accountA,
              toAssetId: depId,
            ),
          ],
        );
        expect(backdatedSettleBalances['pay-500'], y(500));
        expect(backdatedSettleBalances['refund-800'], BigInt.zero);
        expect(backdatedSettleBalances['add-500'], BigInt.zero);

        // 5) Future-dated repayment (`3001`) + simultaneous `+2ms` interest (`3002`) settled today (`sa: 1500 < 3001`)
        //    keeps remaining principal `700` on BOTH `repay-300` and `int-same-op` (never falsely zeroing `int-same-op`).
        final futureDatedSettledToday = LoanInfo(
          startDate: 1000,
          manualSettled: true,
          settledSnapshotMinor: y(700),
          settledAtMs: 1500,
        ).encode();
        final futureDatedBalances = computeReconciliationBalances(
          currentBalance: BigInt.zero,
          accountId: 89,
          accountCurrency: 'CNY',
          isDebtAccount: true,
          loanInfo: futureDatedSettledToday,
          records: [
            ReconRecord(
              id: 'int-same-op',
              type: RecordType.debtInterest,
              subType: RecordDirection.expense,
              moneyMinor: y(20),
              recordTime: 3002,
              fromAssetId: accountA,
              toAssetId: 89,
            ),
            ReconRecord(
              id: 'repay-300',
              type: RecordType.repay,
              moneyMinor: y(300),
              recordTime: 3001,
              fromAssetId: accountA,
              toAssetId: 89,
            ),
            ReconRecord(
              id: 'borrow-1000',
              type: RecordType.borrowIn,
              moneyMinor: y(1000),
              recordTime: 1001,
              fromAssetId: 89,
              toAssetId: accountA,
            ),
          ],
        );
        expect(futureDatedBalances['borrow-1000'], y(1000));
        expect(futureDatedBalances['repay-300'], y(700));
        expect(futureDatedBalances['int-same-op'], y(700));
      },
    );
  });
}
