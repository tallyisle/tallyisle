import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/domain/ledger/effects.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/debt_rules.dart';
import 'package:tallyisle/domain/rules/income_expense.dart';
import 'package:tallyisle/domain/rules/reconciliation.dart';

void main() {
  group('docs/modules/debt.md R1 polarity contract', () {
    test(
      'countedInNetWorth maps to inverted DB flag matching OverviewAccount',
      () {
        final effCounted = debtEffectiveAssetFlag(countedInNetWorth: true);
        final effExcluded = debtEffectiveAssetFlag(countedInNetWorth: false);

        expect(effCounted, 0);
        expect(effExcluded, 1);
        expect(isDebtCountedInNetWorth(effCounted), isTrue);
        expect(isDebtCountedInNetWorth(effExcluded), isFalse);

        final countedOverview = OverviewAccount(
          id: 1,
          type: AssetType.debt,
          subType: AssetType.debtLend,
          balanceMinor: BigInt.from(50000),
          isEffectiveAsset: effCounted,
        );
        final excludedOverview = OverviewAccount(
          id: 2,
          type: AssetType.debt,
          subType: AssetType.debtLend,
          balanceMinor: BigInt.from(50000),
          isEffectiveAsset: effExcluded,
        );
        expect(countedOverview.counted, isTrue);
        expect(excludedOverview.counted, isFalse);
      },
    );
  });

  group('docs/modules/debt.md R1 book isolation', () {
    test('bound debts only show in bound books or all-books view', () {
      expect(isDebtVisibleInBook(boundBookIds: {1}, queryBookId: 1), isTrue);
      expect(isDebtVisibleInBook(boundBookIds: {1}, queryBookId: 2), isFalse);
      expect(isDebtVisibleInBook(boundBookIds: {1}, queryBookId: null), isTrue);
    });

    test(
      'unbound legacy debts show only in default book or all-books view',
      () {
        expect(
          isDebtVisibleInBook(boundBookIds: const {}, queryBookId: 1),
          isTrue,
        );
        expect(
          isDebtVisibleInBook(boundBookIds: const {}, queryBookId: 2),
          isFalse,
        );
        expect(
          isDebtVisibleInBook(boundBookIds: const {}, queryBookId: null),
          isTrue,
        );
      },
    );
  });

  group('R2 record specs and timestamps', () {
    test('timestamps preserve +1ms principal and +2ms interest ordering', () {
      const baseMs = 1700000000000;
      expect(principalRecordTimestamp(baseMs), baseMs + 1);
      expect(interestRecordTimestamp(baseMs), baseMs + 2);
      expect(
        interestRecordTimestamp(baseMs),
        greaterThan(principalRecordTimestamp(baseMs)),
      );
    });

    test(
      'record directions align with effects.dart funding account deltas',
      () {
        const debtId = 201;
        const bankId = 101;
        final amount = BigInt.from(10000);

        // 5: 借入 (funding receives +amount)
        final borrowSpec = buildPrincipalRecordSpec(
          debtSubType: AssetType.debtBorrow,
          debtId: debtId,
          fundingAssetId: bankId,
          isRepayment: false,
        );
        expect(borrowSpec.type, RecordType.borrowIn);
        expect(borrowSpec.fromAssetId, debtId);
        expect(borrowSpec.toAssetId, bankId);
        expect(
          balanceEffects(
            EntryFacts(
              type: borrowSpec.type,
              subType: borrowSpec.subType,
              moneyMinor: amount,
              fromAssetId: borrowSpec.fromAssetId,
              toAssetId: borrowSpec.toAssetId,
            ),
          ),
          [AssetDelta(bankId, amount)],
        );

        // 7: 还款 (funding pays -amount)
        final repaySpec = buildPrincipalRecordSpec(
          debtSubType: AssetType.debtBorrow,
          debtId: debtId,
          fundingAssetId: bankId,
          isRepayment: true,
        );
        expect(repaySpec.type, RecordType.repay);
        expect(repaySpec.fromAssetId, bankId);
        expect(repaySpec.toAssetId, debtId);
        expect(
          balanceEffects(
            EntryFacts(
              type: repaySpec.type,
              subType: repaySpec.subType,
              moneyMinor: amount,
              fromAssetId: repaySpec.fromAssetId,
              toAssetId: repaySpec.toAssetId,
            ),
          ),
          [AssetDelta(bankId, -amount)],
        );

        // 6: 借出 (funding pays -amount)
        final lendSpec = buildPrincipalRecordSpec(
          debtSubType: AssetType.debtLend,
          debtId: debtId,
          fundingAssetId: bankId,
          isRepayment: false,
        );
        expect(lendSpec.type, RecordType.lendOut);
        expect(lendSpec.fromAssetId, bankId);
        expect(lendSpec.toAssetId, debtId);
        expect(
          balanceEffects(
            EntryFacts(
              type: lendSpec.type,
              subType: lendSpec.subType,
              moneyMinor: amount,
              fromAssetId: lendSpec.fromAssetId,
              toAssetId: lendSpec.toAssetId,
            ),
          ),
          [AssetDelta(bankId, -amount)],
        );

        // 8: 收款 (funding receives +amount)
        final collectSpec = buildPrincipalRecordSpec(
          debtSubType: AssetType.debtLend,
          debtId: debtId,
          fundingAssetId: bankId,
          isRepayment: true,
        );
        expect(collectSpec.type, RecordType.collect);
        expect(collectSpec.fromAssetId, debtId);
        expect(collectSpec.toAssetId, bankId);
        expect(
          balanceEffects(
            EntryFacts(
              type: collectSpec.type,
              subType: collectSpec.subType,
              moneyMinor: amount,
              fromAssetId: collectSpec.fromAssetId,
              toAssetId: collectSpec.toAssetId,
            ),
          ),
          [AssetDelta(bankId, amount)],
        );

        // 10 sub 0: 利息支出 (funding pays -amount)
        final expIntSpec = buildInterestRecordSpec(
          debtSubType: AssetType.debtBorrow,
          debtId: debtId,
          fundingAssetId: bankId,
          interestExcludeBudget: true,
        );
        expect(expIntSpec.type, RecordType.debtInterest);
        expect(expIntSpec.subType, RecordDirection.expense);
        expect(expIntSpec.fromAssetId, bankId);
        expect(expIntSpec.toAssetId, debtId);
        expect(expIntSpec.excludeBudget, isTrue);
        expect(
          balanceEffects(
            EntryFacts(
              type: expIntSpec.type,
              subType: expIntSpec.subType,
              moneyMinor: amount,
              fromAssetId: expIntSpec.fromAssetId,
              toAssetId: expIntSpec.toAssetId,
            ),
          ),
          [AssetDelta(bankId, -amount)],
        );

        // 10 sub 1: 利息收入 (funding receives +amount, excludeBudget forced false)
        final incIntSpec = buildInterestRecordSpec(
          debtSubType: AssetType.debtLend,
          debtId: debtId,
          fundingAssetId: bankId,
          interestExcludeBudget: true,
        );
        expect(incIntSpec.type, RecordType.debtInterest);
        expect(incIntSpec.subType, RecordDirection.income);
        expect(incIntSpec.fromAssetId, debtId);
        expect(incIntSpec.toAssetId, bankId);
        expect(incIntSpec.excludeBudget, isFalse);
        expect(
          balanceEffects(
            EntryFacts(
              type: incIntSpec.type,
              subType: incIntSpec.subType,
              moneyMinor: amount,
              fromAssetId: incIntSpec.fromAssetId,
              toAssetId: incIntSpec.toAssetId,
            ),
          ),
          [AssetDelta(bankId, amount)],
        );
      },
    );
  });

  group('Golden vectors: docs/modules/debt.md R2..R4', () {
    test(
      'docs/modules/debt.md R3: lending 1000 -> collect 300 (30.0%) -> collect 700 auto-settles (100.0%)',
      () {
        final info0 = LoanInfo(startDate: 1000, endDate: -1);
        final step1 = recomputeDebtPrincipal(
          debtSubType: AssetType.debtLend,
          currentStatus: AssetStatus.active,
          currentLoanInfo: info0,
          records: [
            DebtRecordEntry(
              recordId: 'r1',
              type: RecordType.lendOut,
              moneyMinor: BigInt.from(100000),
              recordTime: 1001,
            ),
            DebtRecordEntry(
              recordId: 'r2',
              type: RecordType.collect,
              moneyMinor: BigInt.from(30000),
              recordTime: 2001,
            ),
          ],
        );

        expect(step1.status, AssetStatus.active);
        expect(step1.balanceMinor, BigInt.from(70000));
        expect(step1.totalPrincipalMinor, BigInt.from(100000));
        expect(step1.totalRepaidMinor, BigInt.from(30000));
        expect(
          formatDebtProgress(
            status: step1.status,
            totalPrincipalMinor: step1.totalPrincipalMinor,
            repaidPrincipalMinor: step1.totalRepaidMinor,
          ),
          '30.0%',
        );

        final step2 = recomputeDebtPrincipal(
          debtSubType: AssetType.debtLend,
          currentStatus: step1.status,
          currentLoanInfo: step1.loanInfo,
          records: [
            DebtRecordEntry(
              recordId: 'r1',
              type: RecordType.lendOut,
              moneyMinor: BigInt.from(100000),
              recordTime: 1001,
            ),
            DebtRecordEntry(
              recordId: 'r2',
              type: RecordType.collect,
              moneyMinor: BigInt.from(30000),
              recordTime: 2001,
            ),
            DebtRecordEntry(
              recordId: 'r3',
              type: RecordType.collect,
              moneyMinor: BigInt.from(70000),
              recordTime: 3001,
            ),
          ],
        );

        expect(step2.status, AssetStatus.settled);
        expect(step2.balanceMinor, BigInt.zero);
        expect(step2.loanInfo.manualSettled, isFalse);
        expect(
          formatDebtProgress(
            status: step2.status,
            totalPrincipalMinor: step2.totalPrincipalMinor,
            repaidPrincipalMinor: step2.totalRepaidMinor,
          ),
          '100.0%',
        );

        // Removing the second collection from an auto-settled debt reopens it cleanly.
        final reopenedFromAuto = recomputeDebtPrincipal(
          debtSubType: AssetType.debtLend,
          currentStatus: step2.status,
          currentLoanInfo: step2.loanInfo,
          records: [
            DebtRecordEntry(
              recordId: 'r1',
              type: RecordType.lendOut,
              moneyMinor: BigInt.from(100000),
              recordTime: 1001,
            ),
            DebtRecordEntry(
              recordId: 'r2',
              type: RecordType.collect,
              moneyMinor: BigInt.from(30000),
              recordTime: 2001,
            ),
          ],
        );
        expect(reopenedFromAuto.status, AssetStatus.active);
        expect(reopenedFromAuto.balanceMinor, BigInt.from(70000));
      },
    );

    test(
      'docs/modules/debt.md R4: exact BigInt 1-decimal HALF_UP progress formatting (100/300 -> 33.3%)',
      () {
        expect(
          formatDebtProgress(
            status: AssetStatus.active,
            totalPrincipalMinor: BigInt.from(30000),
            repaidPrincipalMinor: BigInt.from(10000),
          ),
          '33.3%',
        );
        expect(
          formatDebtProgress(
            status: AssetStatus.active,
            totalPrincipalMinor: BigInt.from(30000),
            repaidPrincipalMinor: BigInt.from(20000),
          ),
          '66.7%',
        );
        expect(
          formatDebtProgress(
            status: AssetStatus.settled,
            totalPrincipalMinor: BigInt.from(30000),
            repaidPrincipalMinor: BigInt.from(10000),
          ),
          '100.0%',
        );
        expect(
          formatDebtProgress(
            status: AssetStatus.active,
            totalPrincipalMinor: BigInt.zero,
            repaidPrincipalMinor: BigInt.zero,
          ),
          '0.0%',
        );
      },
    );

    test(
      'docs/modules/debt.md R2: type=10 interest records do not affect principal recomputation and sum into totalInterest',
      () {
        final records = [
          DebtRecordEntry(
            recordId: 'p1',
            type: RecordType.borrowIn,
            moneyMinor: BigInt.from(60000),
            recordTime: 1001,
          ),
          DebtRecordEntry(
            recordId: 'i1',
            type: RecordType.debtInterest,
            subType: RecordDirection.expense,
            moneyMinor: BigInt.from(5000),
            recordTime: 2002,
          ),
          DebtRecordEntry(
            recordId: 'i2',
            type: RecordType.debtInterest,
            subType: RecordDirection.expense,
            moneyMinor: BigInt.from(1500),
            recordTime: 3002,
          ),
        ];

        final res = recomputeDebtPrincipal(
          debtSubType: AssetType.debtBorrow,
          currentStatus: AssetStatus.active,
          currentLoanInfo: LoanInfo(startDate: 1000),
          records: records,
        );
        expect(res.totalPrincipalMinor, BigInt.from(60000));
        expect(res.remainingPrincipalMinor, BigInt.from(60000));
        expect(res.balanceMinor, BigInt.from(60000));
        expect(computeDebtTotalInterest(records), BigInt.from(6500));
      },
    );

    test(
      'docs/modules/debt.md R3: manually settled debt stays status=2 on recalibration/edit until explicit reopen',
      () {
        final manualLoanInfo = LoanInfo(
          schemaVersion: 2,
          startDate: 1000,
          totalDebtMoneyMinor: BigInt.from(100000),
          manualSettled: true,
          settledSnapshotMinor: BigInt.from(60000),
        );
        final records = [
          DebtRecordEntry(
            recordId: 'b1',
            type: RecordType.borrowIn,
            moneyMinor: BigInt.from(100000),
            recordTime: 1001,
          ),
          DebtRecordEntry(
            recordId: 'p1',
            type: RecordType.repay,
            moneyMinor: BigInt.from(40000),
            recordTime: 2001,
          ),
        ];

        final recalibrated = recomputeDebtPrincipal(
          debtSubType: AssetType.debtBorrow,
          currentStatus: AssetStatus.settled,
          currentLoanInfo: manualLoanInfo,
          records: records,
        );
        expect(recalibrated.status, AssetStatus.settled);
        expect(recalibrated.balanceMinor, BigInt.zero);
        expect(recalibrated.loanInfo.manualSettled, isTrue);

        final reopened = recomputeDebtPrincipal(
          debtSubType: AssetType.debtBorrow,
          currentStatus: AssetStatus.settled,
          currentLoanInfo: manualLoanInfo,
          records: records,
          allowReopen: true,
        );
        expect(reopened.status, AssetStatus.active);
        expect(reopened.balanceMinor, BigInt.from(60000));
        expect(reopened.loanInfo.manualSettled, isFalse);
      },
    );

    test(
      'docs/modules/debt.md R3: FX appreciation with positive foreign position keeps proportional cost instead of settling',
      () {
        // Lend 100 USD @ 7.50 = 750.00 CNY; collect 95 USD @ 8.00 = 760.00 CNY.
        // Remaining 5 USD > 0 -> proportional cost 750 * (5 / 100) = 37.50 CNY.
        final res = recomputeDebtPrincipal(
          debtSubType: AssetType.debtLend,
          currentStatus: AssetStatus.active,
          currentLoanInfo: LoanInfo(startDate: 1000),
          debtCurrency: 'CNY',
          records: [
            DebtRecordEntry(
              recordId: 'l1',
              type: RecordType.lendOut,
              moneyMinor: BigInt.from(75000),
              recordTime: 1001,
              currency: CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(10000),
                assetCode: 'CNY',
                assetNet: BigInt.from(75000),
                baseCode: 'CNY',
                baseAmount: BigInt.from(75000),
              ),
            ),
            DebtRecordEntry(
              recordId: 'c1',
              type: RecordType.collect,
              moneyMinor: BigInt.from(76000),
              recordTime: 2001,
              currency: CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(9500),
                assetCode: 'CNY',
                assetNet: BigInt.from(76000),
                baseCode: 'CNY',
                baseAmount: BigInt.from(76000),
              ),
            ),
          ],
        );

        expect(res.status, AssetStatus.active);
        expect(res.balanceMinor, BigInt.from(3750));
        expect(res.loanInfo.currencyPositions.single.currencyCode, 'USD');
        expect(
          res.loanInfo.currencyPositions.single.principalBalanceMinor,
          BigInt.from(500),
        );
      },
    );
  });

  group('LoanInfo JSON and DebtOverviewSummary', () {
    test('LoanInfo preserves unknown keys and rejects corrupt JSON', () {
      final parsed = LoanInfo.parse(
        '{"sv":2,"startDate":100,"endDate":200,"totalDebtMoney":"50000",'
        '"s":true,"sb":"12000","cp":[{"cc":"usd","pb":"12000","tp":"50000"}],'
        '"customKey":"keepMe"}',
      );
      expect(parsed.schemaVersion, 2);
      expect(parsed.totalDebtMoneyMinor, BigInt.from(50000));
      expect(parsed.manualSettled, isTrue);
      expect(parsed.settledSnapshotMinor, BigInt.from(12000));
      expect(parsed.currencyPositions.single.currencyCode, 'USD');

      final reencoded = LoanInfo.parse(parsed.encode());
      expect(reencoded.toJson()['customKey'], 'keepMe');

      expect(
        () => LoanInfo.parse('{bad json'),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.corruptData),
        ),
      );
    });

    test(
      'computeDebtOverview filters settled/excluded debts and converts FX',
      () {
        final rates = RateTable({'CNY': '1', 'USD': '0.125'}); // 1 USD = 8 CNY
        final summary = computeDebtOverview([
          DebtSummaryInput(
            subType: AssetType.debtLend,
            status: AssetStatus.active,
            balanceMinor: BigInt.from(20000), // 200 CNY
            isEffectiveAsset: 0, // counted
          ),
          DebtSummaryInput(
            subType: AssetType.debtLend,
            status: AssetStatus.active,
            balanceMinor: BigInt.from(5000), // 50 USD -> 400 CNY
            isEffectiveAsset: 0, // counted
            currency: 'USD',
          ),
          DebtSummaryInput(
            subType: AssetType.debtBorrow,
            status: AssetStatus.active,
            balanceMinor: BigInt.from(60000), // 600 CNY
            isEffectiveAsset: 0, // counted
          ),
          DebtSummaryInput(
            subType: AssetType.debtBorrow,
            status: AssetStatus.active,
            balanceMinor: BigInt.from(50000), // excluded!
            isEffectiveAsset: 1,
          ),
          DebtSummaryInput(
            subType: AssetType.debtLend,
            status: AssetStatus.settled, // settled!
            balanceMinor: BigInt.from(30000),
            isEffectiveAsset: 0,
          ),
        ], rates);

        expect(summary.totalReceivableMinor, BigInt.from(60000)); // 200 + 400
        expect(summary.totalPayableMinor, BigInt.from(60000)); // 600
        expect(summary.netReceivableMinor, BigInt.zero);
      },
    );
  });

  group('Borrowing repayment discount conservation (type=7)', () {
    test(
      'partial discount deducts full sourceGross principal while funding/recon deduct only actualFunding and stats stay neutral',
      () {
        const debtId = 301;
        const bankId = 101;
        final snap = CurrencySnapshot(
          sourceCode: 'CNY',
          sourceGross: BigInt.from(100000), // 1000.00 principal repaid
          assetCode: 'CNY',
          assetNet: BigInt.from(98000), // 980.00 actual deducted
          baseCode: 'CNY',
          baseAmount: BigInt.from(98000),
          assetDiscount: BigInt.from(2000), // 20.00 discount
          baseDiscount: BigInt.from(2000),
        );

        final recomputed = recomputeDebtPrincipal(
          debtSubType: AssetType.debtBorrow,
          currentStatus: AssetStatus.active,
          currentLoanInfo: LoanInfo(startDate: 1000),
          debtCurrency: 'CNY',
          records: [
            DebtRecordEntry(
              recordId: 'b1',
              type: RecordType.borrowIn,
              moneyMinor: BigInt.from(100000),
              recordTime: 1001,
            ),
            DebtRecordEntry(
              recordId: 'p1',
              type: RecordType.repay,
              moneyMinor: BigInt.from(98000),
              recordTime: 2001,
              currency: snap,
            ),
          ],
        );

        expect(recomputed.totalPrincipalMinor, BigInt.from(100000));
        expect(recomputed.totalRepaidMinor, BigInt.from(100000));
        expect(recomputed.remainingPrincipalMinor, BigInt.zero);
        expect(recomputed.balanceMinor, BigInt.zero);
        expect(recomputed.status, AssetStatus.settled);

        // Funding account delta is -actualFunding (-980.00), not -1000.00.
        expect(
          balanceEffects(
            EntryFacts(
              type: RecordType.repay,
              moneyMinor: BigInt.from(98000),
              fromAssetId: bankId,
              toAssetId: debtId,
              currency: snap,
            ),
          ),
          [AssetDelta(bankId, BigInt.from(-98000))],
        );

        // Reconciliation forward delta matches -actualFunding (-980.00).
        expect(
          recordForwardDelta(
            record: ReconRecord(
              id: 'p1',
              type: RecordType.repay,
              moneyMinor: BigInt.from(98000),
              discountMinor: BigInt.from(2000),
              fromAssetId: bankId,
              toAssetId: debtId,
              currency: snap,
            ),
            accountId: bankId,
            accountCurrency: 'CNY',
          ),
          BigInt.from(-98000),
        );

        // Income/expense stats stay strictly neutral (0 income, 0 expense).
        final stats = aggregateIncomeExpense([
          StatEntry(
            type: RecordType.repay,
            moneyMinor: BigInt.from(98000),
            discountMinor: BigInt.from(2000),
            currency: snap,
          ),
        ]);
        expect(stats.income, BigInt.zero);
        expect(stats.expense, BigInt.zero);
        expect(stats.incomeCount, 0);
        expect(stats.expenseCount, 0);
      },
    );

    test(
      'full discount coupon (actualFunding == 0, sourceGross > 0) auto-settles debt with zero funding delta',
      () {
        const debtId = 302;
        const bankId = 102;
        final fullCouponSnap = CurrencySnapshot(
          sourceCode: 'CNY',
          sourceGross: BigInt.from(50000),
          assetCode: 'CNY',
          assetNet: BigInt.zero,
          baseCode: 'CNY',
          baseAmount: BigInt.zero,
          assetDiscount: BigInt.from(50000),
          baseDiscount: BigInt.from(50000),
        );

        final recomputed = recomputeDebtPrincipal(
          debtSubType: AssetType.debtBorrow,
          currentStatus: AssetStatus.active,
          currentLoanInfo: LoanInfo(startDate: 1000),
          debtCurrency: 'CNY',
          records: [
            DebtRecordEntry(
              recordId: 'b1',
              type: RecordType.borrowIn,
              moneyMinor: BigInt.from(50000),
              recordTime: 1001,
            ),
            DebtRecordEntry(
              recordId: 'p1',
              type: RecordType.repay,
              moneyMinor: BigInt.zero,
              recordTime: 2001,
              currency: fullCouponSnap,
            ),
          ],
        );

        expect(recomputed.totalRepaidMinor, BigInt.from(50000));
        expect(recomputed.remainingPrincipalMinor, BigInt.zero);
        expect(recomputed.balanceMinor, BigInt.zero);
        expect(recomputed.status, AssetStatus.settled);

        expect(
          balanceEffects(
            EntryFacts(
              type: RecordType.repay,
              moneyMinor: BigInt.zero,
              fromAssetId: bankId,
              toAssetId: debtId,
              currency: fullCouponSnap,
            ),
          ),
          isEmpty,
        );
        expect(
          recordForwardDelta(
            record: ReconRecord(
              id: 'p1',
              type: RecordType.repay,
              moneyMinor: BigInt.zero,
              discountMinor: BigInt.from(50000),
              fromAssetId: bankId,
              toAssetId: debtId,
              currency: fullCouponSnap,
            ),
            accountId: bankId,
            accountCurrency: 'CNY',
          ),
          BigInt.zero,
        );
      },
    );

    test(
      'cross-currency repayment with discount reads full sourceGross principal and adds back assetDiscount when source differs from debt currency',
      () {
        final usdDebtSnap = CurrencySnapshot(
          sourceCode: 'USD',
          sourceGross: BigInt.from(10000), // 100.00 USD repaid
          assetCode: 'CNY',
          assetNet: BigInt.from(75000), // 750.00 CNY paid
          baseCode: 'CNY',
          baseAmount: BigInt.from(75000),
          assetDiscount: BigInt.from(5000), // 50.00 CNY discount
          baseDiscount: BigInt.from(5000),
        );

        final usdDebtRes = recomputeDebtPrincipal(
          debtSubType: AssetType.debtBorrow,
          currentStatus: AssetStatus.active,
          currentLoanInfo: LoanInfo(startDate: 1000),
          debtCurrency: 'USD',
          records: [
            DebtRecordEntry(
              recordId: 'b1',
              type: RecordType.borrowIn,
              moneyMinor: BigInt.from(10000),
              recordTime: 1001,
            ),
            DebtRecordEntry(
              recordId: 'p1',
              type: RecordType.repay,
              moneyMinor: BigInt.from(75000),
              recordTime: 2001,
              currency: usdDebtSnap,
            ),
          ],
        );
        expect(usdDebtRes.status, AssetStatus.settled);
        expect(usdDebtRes.balanceMinor, BigInt.zero);

        // Foreign-source USD repayment recorded against a CNY-denominated debt:
        // ac == CNY adds back assetDiscount (750 + 50 = 800 CNY).
        final cnyDebtRes = recomputeDebtPrincipal(
          debtSubType: AssetType.debtBorrow,
          currentStatus: AssetStatus.active,
          currentLoanInfo: LoanInfo(startDate: 1000),
          debtCurrency: 'CNY',
          records: [
            DebtRecordEntry(
              recordId: 'b1',
              type: RecordType.borrowIn,
              moneyMinor: BigInt.from(80000),
              recordTime: 1001,
              currency: CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(10000),
                assetCode: 'CNY',
                assetNet: BigInt.from(80000),
                baseCode: 'CNY',
                baseAmount: BigInt.from(80000),
              ),
            ),
            DebtRecordEntry(
              recordId: 'p1',
              type: RecordType.repay,
              moneyMinor: BigInt.from(75000),
              recordTime: 2001,
              currency: usdDebtSnap,
            ),
          ],
        );
        expect(cnyDebtRes.status, AssetStatus.settled);
        expect(cnyDebtRes.totalRepaidMinor, BigInt.from(80000));
        expect(cnyDebtRes.balanceMinor, BigInt.zero);
      },
    );
  });

  group('Deposit LoanInfo extensions & pure helpers (Decision 3A)', () {
    test(
      'normal borrow/lend LoanInfo (isDeposit == false) produces byte-for-byte identical sv:2 JSON without dep/ded_rid/ded_m',
      () {
        final normal = LoanInfo(
          schemaVersion: 2,
          startDate: 1700000000000,
          endDate: noRef,
          totalDebtMoneyMinor: BigInt.from(50000),
          manualSettled: false,
          isDeposit: false,
        );
        expect(
          normal.encode(),
          '{"sv":2,"startDate":1700000000000,"endDate":-1,"totalDebtMoney":"50000","s":false,"cp":[]}',
        );

        final parsedExplicitFalse = LoanInfo.fromRaw(
          '{"sv":2,"startDate":100,"endDate":-1,"totalDebtMoney":"50000","s":false,"cp":[],"dep":false,"ded_rid":"  ","ded_m":"0"}',
        );
        expect(parsedExplicitFalse.isDeposit, isFalse);
        expect(parsedExplicitFalse.deductionRecordId, isNull);
        expect(parsedExplicitFalse.deductionMinor, isNull);
        expect(parsedExplicitFalse.toJson().containsKey('dep'), isFalse);
        expect(parsedExplicitFalse.toJson().containsKey('ded_rid'), isFalse);
        expect(parsedExplicitFalse.toJson().containsKey('ded_m'), isFalse);
      },
    );

    test(
      'deposit LoanInfo round-trips dep/ded_rid/ded_m, supports copyWith clearing, and rejects corrupt types',
      () {
        final dep = LoanInfo(
          schemaVersion: 2,
          startDate: 1000,
          endDate: 2000,
          totalDebtMoneyMinor: BigInt.from(500000),
          manualSettled: true,
          settledSnapshotMinor: BigInt.from(20000),
          settledCurrencyCode: 'CNY',
          settledAtMs: 3000,
          isDeposit: true,
          deductionRecordId: 'rec-ded-001',
          deductionMinor: BigInt.from(20000),
        );
        final json = dep.toJson();
        expect(json['dep'], isTrue);
        expect(json['ded_rid'], 'rec-ded-001');
        expect(json['ded_m'], '20000');

        final reparsed = LoanInfo.parse(dep.encode());
        expect(reparsed.isDeposit, isTrue);
        expect(reparsed.deductionRecordId, 'rec-ded-001');
        expect(reparsed.deductionMinor, BigInt.from(20000));

        final cleared = reparsed.copyWith(clearDeduction: true);
        expect(cleared.isDeposit, isTrue);
        expect(cleared.manualSettled, isTrue);
        expect(cleared.deductionRecordId, isNull);
        expect(cleared.deductionMinor, isNull);
        expect(cleared.toJson().containsKey('ded_rid'), isFalse);
        expect(cleared.toJson().containsKey('ded_m'), isFalse);

        expect(
          () => LoanInfo.parse('{"sv":2,"dep":"yes"}'),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.corruptData,
            ),
          ),
        );
        expect(
          () => LoanInfo.parse('{"sv":2,"ded_rid":123}'),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.corruptData,
            ),
          ),
        );
        expect(
          () => LoanInfo.parse('{"sv":2,"ded_m":"-1"}'),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.corruptData,
            ),
          ),
        );
      },
    );

    test(
      'recomputeDebtPrincipal preserves isDeposit, keeps deduction fields while locked, and clears them on reopen',
      () {
        final records = [
          DebtRecordEntry(
            recordId: 'l1',
            type: RecordType.lendOut,
            moneyMinor: BigInt.from(500000),
            recordTime: 1001,
          ),
          DebtRecordEntry(
            recordId: 'c1',
            type: RecordType.collect,
            moneyMinor: BigInt.from(480000),
            recordTime: 2001,
          ),
        ];
        final settledDepositInfo = LoanInfo(
          schemaVersion: 2,
          startDate: 1000,
          totalDebtMoneyMinor: BigInt.from(500000),
          manualSettled: true,
          settledSnapshotMinor: BigInt.from(20000),
          settledCurrencyCode: 'CNY',
          settledAtMs: 2500,
          isDeposit: true,
          deductionRecordId: 'exp-ded-200',
          deductionMinor: BigInt.from(20000),
        );

        final locked = recomputeDebtPrincipal(
          debtSubType: AssetType.debtLend,
          currentStatus: AssetStatus.settled,
          currentLoanInfo: settledDepositInfo,
          records: records,
          allowReopen: false,
        );
        expect(locked.status, AssetStatus.settled);
        expect(locked.balanceMinor, BigInt.zero);
        expect(locked.loanInfo.isDeposit, isTrue);
        expect(locked.loanInfo.manualSettled, isTrue);
        expect(locked.loanInfo.deductionRecordId, 'exp-ded-200');
        expect(locked.loanInfo.deductionMinor, BigInt.from(20000));

        final reopened = recomputeDebtPrincipal(
          debtSubType: AssetType.debtLend,
          currentStatus: AssetStatus.settled,
          currentLoanInfo: locked.loanInfo,
          records: records,
          allowReopen: true,
        );
        expect(reopened.status, AssetStatus.active);
        expect(reopened.balanceMinor, BigInt.from(20000));
        expect(reopened.loanInfo.isDeposit, isTrue);
        expect(reopened.loanInfo.manualSettled, isFalse);
        expect(reopened.loanInfo.deductionRecordId, isNull);
        expect(reopened.loanInfo.deductionMinor, isNull);
        expect(reopened.loanInfo.toJson().containsKey('ded_rid'), isFalse);
        expect(reopened.loanInfo.toJson().containsKey('ded_m'), isFalse);
      },
    );

    test(
      'stripDeletedDeductionRecordsFromLoanInfoRaw clears matching ded_rid & ded_m while preserving manual settle lock and computeDebtDetailMetrics refunded amount',
      () {
        final raw = LoanInfo(
          schemaVersion: 2,
          startDate: 1000,
          totalDebtMoneyMinor: BigInt.from(500000),
          manualSettled: true,
          settledSnapshotMinor: BigInt.from(20000),
          settledCurrencyCode: 'CNY',
          settledAtMs: 2500,
          isDeposit: true,
          deductionRecordId: 'exp-ded-200',
          deductionMinor: BigInt.from(20000),
          preservedRaw: const {'ext_flag': 'keep'},
        ).encode();

        expect(
          stripDeletedDeductionRecordsFromLoanInfoRaw(null, {'a'}),
          isNull,
        );
        expect(stripDeletedDeductionRecordsFromLoanInfoRaw('', {'a'}), isNull);
        expect(
          stripDeletedDeductionRecordsFromLoanInfoRaw('{corrupt', {'a'}),
          isNull,
        );
        expect(
          stripDeletedDeductionRecordsFromLoanInfoRaw(raw, const {}),
          isNull,
        );
        expect(
          stripDeletedDeductionRecordsFromLoanInfoRaw(raw, {'other-id'}),
          isNull,
        );

        final metricsBeforeStrip = computeDebtDetailMetrics(
          status: AssetStatus.settled,
          balanceMinor: BigInt.zero,
          isEffectiveAsset: 0,
          loanInfoJson: raw,
          records: const [],
        );
        expect(metricsBeforeStrip.totalPrincipalMinor, BigInt.from(500000));
        expect(metricsBeforeStrip.repaidPrincipalMinor, BigInt.from(480000));
        expect(metricsBeforeStrip.remainingPrincipalMinor, BigInt.zero);
        expect(metricsBeforeStrip.progressLabel, '100.0%');

        final stripped = stripDeletedDeductionRecordsFromLoanInfoRaw(raw, {
          'exp-ded-200',
        });
        expect(stripped, isNotNull);
        final parsed = LoanInfo.parse(stripped);
        expect(parsed.isDeposit, isTrue);
        expect(parsed.manualSettled, isTrue);
        expect(parsed.settledSnapshotMinor, BigInt.from(20000));
        expect(parsed.deductionRecordId, isNull);
        expect(parsed.deductionMinor, isNull);
        expect(parsed.toJson()['ext_flag'], 'keep');

        final metricsAfterStrip = computeDebtDetailMetrics(
          status: AssetStatus.settled,
          balanceMinor: BigInt.zero,
          isEffectiveAsset: 0,
          loanInfoJson: stripped,
          records: const [],
        );
        expect(metricsAfterStrip.repaidPrincipalMinor, BigInt.from(480000));
      },
    );

    test(
      'multi-step deposit-to-expense (ded_list) golden vector: partial conversion, full forfeiture auto-settle, single-bill strip restoration, and computeDepositOverview separation',
      () {
        final principalRecords = [
          DebtRecordEntry(
            recordId: 'dep-init-1000',
            type: RecordType.lendOut,
            moneyMinor: BigInt.from(100000),
            recordTime: 1000,
          ),
        ];

        // Step 1: Convert 300.00 to expense -> remaining 700.00 (active), progress 30.0%
        final infoStep1 = LoanInfo(
          schemaVersion: 2,
          startDate: 1000,
          totalDebtMoneyMinor: BigInt.from(100000),
          isDeposit: true,
          expenseEntries: [
            DepositExpenseEntry(
              recordId: 'exp-1',
              amountMinor: BigInt.from(30000),
              timeMs: 2000,
            ),
          ],
        );
        final res1 = recomputeDebtPrincipal(
          debtSubType: AssetType.debtLend,
          currentStatus: AssetStatus.active,
          currentLoanInfo: infoStep1,
          records: principalRecords,
        );
        expect(res1.status, AssetStatus.active);
        expect(res1.balanceMinor, BigInt.from(70000));
        expect(res1.remainingPrincipalMinor, BigInt.from(70000));
        expect(res1.loanInfo.totalConvertedMinor, BigInt.from(30000));

        final m1 = computeDebtDetailMetrics(
          status: res1.status,
          balanceMinor: res1.balanceMinor,
          isEffectiveAsset: 0,
          loanInfoJson: res1.loanInfo.encode(),
          records: principalRecords,
        );
        expect(m1.remainingPrincipalMinor, BigInt.from(70000));
        expect(m1.repaidPrincipalMinor, BigInt.zero);
        expect(m1.convertedExpenseMinor, BigInt.from(30000));
        expect(m1.progressLabel, '30.0%');

        // Step 2: Convert remaining 700.00 to expense -> remaining 0.00, auto-settled!
        final infoStep2 = res1.loanInfo.copyWith(
          expenseEntries: [
            ...res1.loanInfo.expenseEntries,
            DepositExpenseEntry(
              recordId: 'exp-2',
              amountMinor: BigInt.from(70000),
              timeMs: 3000,
            ),
          ],
        );
        final res2 = recomputeDebtPrincipal(
          debtSubType: AssetType.debtLend,
          currentStatus: res1.status,
          currentLoanInfo: infoStep2,
          records: principalRecords,
        );
        expect(res2.status, AssetStatus.settled);
        expect(res2.balanceMinor, BigInt.zero);
        expect(res2.loanInfo.manualSettled, isFalse);
        expect(res2.loanInfo.totalConvertedMinor, BigInt.from(100000));
        expect(res2.loanInfo.allDeductionRecordIds, {'exp-1', 'exp-2'});

        // Step 3: Deleting exp-2 strips it from ded_list and restores 700.00 active balance!
        final stripped2 = stripDeletedDeductionRecordsDetailed(
          res2.loanInfo.encode(),
          {'exp-2'},
        );
        expect(stripped2, isNotNull);
        expect(stripped2!.strippedFromExpenseList, isTrue);
        final res3 = recomputeDebtPrincipal(
          debtSubType: AssetType.debtLend,
          currentStatus: res2.status,
          currentLoanInfo: LoanInfo.parse(stripped2.encodedLoanInfo),
          records: principalRecords,
        );
        expect(res3.status, AssetStatus.active);
        expect(res3.balanceMinor, BigInt.from(70000));

        // Step 4: computeDebtOverview excludes deposits while computeDepositOverview partitions 待退 / 已退 / 已转支出
        final rates = RateTable.usable([]);
        final mixedInputs = [
          DebtSummaryInput(
            subType: AssetType.debtLend,
            status: AssetStatus.active,
            balanceMinor: BigInt.zero,
            isEffectiveAsset: 0,
          ),
          DebtSummaryInput(
            subType: AssetType.debtLend,
            status: AssetStatus.active,
            balanceMinor: BigInt.from(80000),
            isEffectiveAsset: 0,
          ),
          DebtSummaryInput(
            subType: AssetType.debtLend,
            status: res3.status,
            balanceMinor: res3.balanceMinor,
            isEffectiveAsset: 0,
            isDeposit: true,
            loanInfoJson: res3.loanInfo.encode(),
          ),
          DebtSummaryInput(
            subType: AssetType.debtLend,
            status: AssetStatus.settled,
            balanceMinor: BigInt.zero,
            isEffectiveAsset: 0,
            isDeposit: true,
            loanInfoJson: LoanInfo(
              schemaVersion: 2,
              totalDebtMoneyMinor: BigInt.from(50000),
              manualSettled: true,
              settledSnapshotMinor: BigInt.from(10000),
              isDeposit: true,
              deductionRecordId: 'ded-final',
              deductionMinor: BigInt.from(10000),
            ).encode(),
          ),
        ];
        final loanSummary = computeDebtOverview(mixedInputs, rates);
        expect(loanSummary.totalReceivableMinor, BigInt.from(80000));

        final depSummary = computeDepositOverview(mixedInputs, rates);
        expect(depSummary.pendingRefundMinor, BigInt.from(70000));
        expect(depSummary.refundedMinor, BigInt.from(40000));
        expect(depSummary.convertedExpenseMinor, BigInt.from(40000));
      },
    );

    test(
      'mixed ded_list + settleDeposit / manual write-off conservation, duplicate rid guard, and timestamp sync',
      () {
        // 1. LoanInfo.parse rejects duplicate record_id shared between ded_rid and ded_list
        expect(
          () => LoanInfo.parse(
            '{"sv":2,"dep":true,"ded_rid":"dup-1","ded_m":"10000",'
            '"ded_list":[{"rid":"dup-1","m":"10000"}]}',
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.corruptData,
            ),
          ),
        );

        // 2. withUpdatedExpenseEntryTime ignores +2ms offset and updates edited timestamps
        final infoWithTime = LoanInfo(
          schemaVersion: 2,
          isDeposit: true,
          expenseEntries: [
            DepositExpenseEntry(
              recordId: 'exp-a',
              amountMinor: BigInt.from(15000),
              timeMs: 10000,
            ),
          ],
        );
        expect(
          infoWithTime.withUpdatedExpenseEntryTime('exp-a', 10002),
          isNull,
        );
        final shifted = infoWithTime.withUpdatedExpenseEntryTime(
          'exp-a',
          90000,
        );
        expect(shifted, isNotNull);
        expect(shifted!.expenseEntries.single.timeMs, 90000);

        // 3. Mixed ded_list (300) + settleDeposit (refund 300 + ded_rid 400):
        //    deleting ded_list item promotes surviving ded_rid (400) to ded_list and reopens 300 active!
        final records = [
          DebtRecordEntry(
            recordId: 'dep-pay-1000',
            type: RecordType.lendOut,
            moneyMinor: BigInt.from(100000),
            recordTime: 1001,
          ),
          DebtRecordEntry(
            recordId: 'dep-ref-300',
            type: RecordType.collect,
            moneyMinor: BigInt.from(30000),
            recordTime: 3001,
          ),
        ];
        final settledMixed = LoanInfo(
          schemaVersion: 2,
          startDate: 1000,
          totalDebtMoneyMinor: BigInt.from(100000),
          manualSettled: true,
          settledSnapshotMinor: BigInt.from(40000),
          settledCurrencyCode: 'CNY',
          settledAtMs: 3000,
          isDeposit: true,
          deductionRecordId: 'exp-final-400',
          deductionMinor: BigInt.from(40000),
          expenseEntries: [
            DepositExpenseEntry(
              recordId: 'exp-part-300',
              amountMinor: BigInt.from(30000),
              timeMs: 2000,
            ),
          ],
          currencyPositions: [
            LoanCurrencyPosition(
              currencyCode: 'CNY',
              principalBalanceMinor: BigInt.from(40000),
              totalPrincipalMinor: BigInt.from(100000),
            ),
          ],
        );
        final strippedPart = stripDeletedDeductionRecordsDetailed(
          settledMixed.encode(),
          {'exp-part-300'},
        );
        expect(strippedPart, isNotNull);
        expect(strippedPart!.strippedFromExpenseList, isTrue);
        final recomputedAfterPartDel = recomputeDebtPrincipal(
          debtSubType: AssetType.debtLend,
          currentStatus: AssetStatus.settled,
          currentLoanInfo: LoanInfo.parse(strippedPart.encodedLoanInfo),
          records: records,
        );
        expect(recomputedAfterPartDel.status, AssetStatus.active);
        expect(recomputedAfterPartDel.balanceMinor, BigInt.from(30000));
        expect(recomputedAfterPartDel.loanInfo.manualSettled, isFalse);
        expect(recomputedAfterPartDel.loanInfo.deductionRecordId, isNull);
        expect(
          recomputedAfterPartDel.loanInfo.expenseEntries.single.recordId,
          'exp-final-400',
        );

        // 4. Direct manual write-off (pay 1000, refund 200, ded_list 300, manual waive 500):
        //    deleting ded_list (300) keeps manual settle AND preserves 已退金额 == 200.00!
        final waiveRecords = [
          DebtRecordEntry(
            recordId: 'w-pay-1000',
            type: RecordType.lendOut,
            moneyMinor: BigInt.from(100000),
            recordTime: 1001,
          ),
          DebtRecordEntry(
            recordId: 'w-ref-200',
            type: RecordType.collect,
            moneyMinor: BigInt.from(20000),
            recordTime: 2001,
          ),
        ];
        final waivedInfo = LoanInfo(
          schemaVersion: 2,
          startDate: 1000,
          totalDebtMoneyMinor: BigInt.from(100000),
          manualSettled: true,
          settledSnapshotMinor: BigInt.from(50000),
          settledCurrencyCode: 'CNY',
          settledAtMs: 4000,
          isDeposit: true,
          expenseEntries: [
            DepositExpenseEntry(
              recordId: 'w-exp-300',
              amountMinor: BigInt.from(30000),
              timeMs: 3000,
            ),
          ],
          currencyPositions: [
            LoanCurrencyPosition(
              currencyCode: 'CNY',
              principalBalanceMinor: BigInt.from(50000),
              totalPrincipalMinor: BigInt.from(100000),
            ),
          ],
        );
        final strippedWaive = stripDeletedDeductionRecordsDetailed(
          waivedInfo.encode(),
          {'w-exp-300'},
        )!;
        final recomputedWaive = recomputeDebtPrincipal(
          debtSubType: AssetType.debtLend,
          currentStatus: AssetStatus.settled,
          currentLoanInfo: LoanInfo.parse(strippedWaive.encodedLoanInfo),
          records: waiveRecords,
        );
        expect(recomputedWaive.status, AssetStatus.settled);
        expect(recomputedWaive.loanInfo.manualSettled, isTrue);

        final listViewMetrics = computeDebtDetailMetrics(
          status: recomputedWaive.status,
          balanceMinor: recomputedWaive.balanceMinor,
          isEffectiveAsset: 0,
          loanInfoJson: recomputedWaive.loanInfo.encode(),
          records: const [],
        );
        final detailMetrics = computeDebtDetailMetrics(
          status: recomputedWaive.status,
          balanceMinor: recomputedWaive.balanceMinor,
          isEffectiveAsset: 0,
          loanInfoJson: recomputedWaive.loanInfo.encode(),
          records: waiveRecords,
        );
        expect(listViewMetrics.repaidPrincipalMinor, BigInt.from(20000));
        expect(detailMetrics.repaidPrincipalMinor, BigInt.from(20000));
        expect(listViewMetrics.convertedExpenseMinor, BigInt.zero);

        // Backdated settleDeposit promotion: liveRecordTimesById normalizes +2ms
        // deduction timestamp instead of stamping wall-clock settledAtMs.
        const tBackdatedOct = 1760486400000;
        const tWallClockDec = 1765670400000;
        final backdatedMixed = LoanInfo(
          schemaVersion: 2,
          startDate: 1750000000000,
          totalDebtMoneyMinor: BigInt.from(100000),
          manualSettled: true,
          settledSnapshotMinor: BigInt.from(20000),
          settledCurrencyCode: 'CNY',
          settledAtMs: tWallClockDec,
          isDeposit: true,
          deductionRecordId: 'backdated-final-ded',
          deductionMinor: BigInt.from(20000),
          expenseEntries: [
            DepositExpenseEntry(
              recordId: 'earlier-part-ded',
              amountMinor: BigInt.from(30000),
              timeMs: 1755000000000,
            ),
          ],
        );
        final strippedBackdated = stripDeletedDeductionRecordsDetailed(
          backdatedMixed.encode(),
          {'earlier-part-ded'},
          liveRecordTimesById: {
            'backdated-final-ded': tBackdatedOct + depositDeductionOffsetMs,
          },
        )!;
        final promotedInfo = LoanInfo.parse(strippedBackdated.encodedLoanInfo);
        expect(promotedInfo.manualSettled, isFalse);
        expect(promotedInfo.deductionRecordId, isNull);
        expect(
          promotedInfo.expenseEntries.single.recordId,
          'backdated-final-ded',
        );
        expect(promotedInfo.expenseEntries.single.timeMs, tBackdatedOct);
      },
    );
  });
}
