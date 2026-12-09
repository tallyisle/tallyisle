import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/debt/debt_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/repo/debt_queries.dart';
import 'package:tallyisle/data/repo/ledger_queries.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/data_health_rules.dart';
import 'package:tallyisle/domain/rules/debt_rules.dart';
import 'package:tallyisle/domain/rules/income_expense.dart';
import 'package:tallyisle/domain/rules/reconciliation.dart';

Money m(String text, [String currency = 'CNY']) =>
    Money.parse(text, currency: currency);

void main() {
  late AppDatabase db;
  late LedgerService ledger;
  late DebtService debtService;
  late DebtQueries debtQueries;
  late CatalogService catalog;
  late CurrencyService currencyService;
  var seq = 0;
  String cmd() => 'debt-cmd-${seq++}';

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    ledger = LedgerService(db);
    debtService = DebtService(db);
    debtQueries = DebtQueries(db);
    catalog = CatalogService(db);
    currencyService = CurrencyService(db);
  });

  tearDown(() => db.close());

  Future<Asset> assetRow(int id) =>
      (db.select(db.assets)..where((t) => t.id.equals(id))).getSingle();

  Future<int> createCash(String name, String initial, {String? currency}) =>
      ledger.createAsset(
        commandId: cmd(),
        name: name,
        initial: m(initial, currency ?? 'CNY'),
        currency: currency,
      );

  test(
    'docs/modules/debt.md R1: countedInNetWorth stores inverted is_effective_asset and integrates with AssetOverview',
    () async {
      final lendCountedId = await debtService.createDebt(
        commandId: cmd(),
        subType: AssetType.debtLend,
        name: '张三应收',
        principal: m('400.00'),
        bookId: 1,
        startDate: 1700000000000,
        countedInNetWorth: true,
      );
      final borrowCountedId = await debtService.createDebt(
        commandId: cmd(),
        subType: AssetType.debtBorrow,
        name: '李四应付',
        principal: m('150.00'),
        bookId: 1,
        startDate: 1700000000000,
        countedInNetWorth: true,
      );
      final borrowExcludedId = await debtService.createDebt(
        commandId: cmd(),
        subType: AssetType.debtBorrow,
        name: '不计入借款',
        principal: m('999.00'),
        bookId: 1,
        startDate: 1700000000000,
        countedInNetWorth: false,
      );

      expect((await assetRow(lendCountedId)).isEffectiveAsset, 0);
      expect((await assetRow(borrowCountedId)).isEffectiveAsset, 0);
      expect((await assetRow(borrowExcludedId)).isEffectiveAsset, 1);

      final allAssets = await db.select(db.assets).get();
      final overview = computeAssetOverview([
        for (final a in allAssets)
          OverviewAccount(
            id: a.id,
            type: a.type,
            subType: a.subType,
            balanceMinor: a.balanceMinor,
            isEffectiveAsset: a.isEffectiveAsset,
            status: a.status,
            currency: a.currency,
          ),
      ], RateTable({'CNY': '1'}));

      expect(overview.totalAsset, BigInt.from(40000));
      expect(overview.totalLiabilities, BigInt.from(15000));
      expect(overview.netAsset, BigInt.from(25000));
    },
  );

  test(
    'docs/modules/debt.md R1: asset_book binding isolates single-book queries while legacy unbound debts show only in book 1 / all-books',
    () async {
      final book2 = await catalog.createBook(commandId: cmd(), name: '生意账本');

      final debtBook1 = await debtService.createDebt(
        commandId: cmd(),
        subType: AssetType.debtLend,
        name: '日常借出',
        principal: m('200.00'),
        bookId: 1,
        startDate: 1700000000000,
      );
      final debtBook2 = await debtService.createDebt(
        commandId: cmd(),
        subType: AssetType.debtBorrow,
        name: '生意借入',
        principal: m('500.00'),
        bookId: book2,
        startDate: 1700000000000,
      );

      // Insert a legacy unbound debt (no asset_book row).
      final legacyUnbound = await db
          .into(db.assets)
          .insert(
            AssetsCompanion.insert(
              name: '历史未绑借出',
              balanceMinor: BigInt.from(30000),
              initMoneyMinor: BigInt.from(30000),
              type: AssetType.debt,
              subType: const Value(AssetType.debtLend),
              createDate: 1700000000000,
              isEffectiveAsset: const Value(0),
            ),
          );

      final inBook1 = await debtQueries.watchDebts(bookId: 1).first;
      final inBook2 = await debtQueries.watchDebts(bookId: book2).first;
      final inAll = await debtQueries.watchDebts().first;

      expect(inBook1.map((d) => d.id).toSet(), {debtBook1, legacyUnbound});
      expect(inBook2.map((d) => d.id).toSet(), {debtBook2});
      expect(inAll.map((d) => d.id).toSet(), {
        debtBook1,
        debtBook2,
        legacyUnbound,
      });
    },
  );

  test(
    'docs/modules/debt.md R1, R2, R5: borrowing lifecycle, +1ms/+2ms ordering, funding balance, and income/expense/budget stats',
    () async {
      final bank = await createCash('招行储蓄', '5000.00');
      const day1 = 1700000000000;
      const day2 = 1700086400000;

      final debtId = await debtService.createDebt(
        commandId: cmd(),
        subType: AssetType.debtBorrow,
        name: '房东押金周转',
        principal: m('1000.00'),
        bookId: 1,
        startDate: day1,
        fundingAssetId: bank,
      );

      expect((await assetRow(bank)).balanceMinor, BigInt.from(600000));
      expect((await assetRow(debtId)).balanceMinor, BigInt.from(100000));

      // Repay 400 principal + 25 interest (counted in budget)
      await debtService.recordRepayment(
        commandId: cmd(),
        debtId: debtId,
        principal: m('400.00'),
        interest: m('25.00'),
        operateDate: day2,
        bookId: 1,
        fundingAssetId: bank,
        interestExcludeBudget: false,
      );

      // Bank: 6000 - 400 - 25 = 5575.00; Debt remaining: 600.00
      expect((await assetRow(bank)).balanceMinor, BigInt.from(557500));
      expect((await assetRow(debtId)).balanceMinor, BigInt.from(60000));

      // Pure interest 15.00 excluded from budget (docs/modules/debt.md R2)
      const day3 = day2 + 86400000;
      await debtService.recordRepayment(
        commandId: cmd(),
        debtId: debtId,
        principal: m('0.00'),
        interest: m('15.00'),
        operateDate: day3,
        bookId: 1,
        fundingAssetId: bank,
        interestExcludeBudget: true,
      );

      // Pure interest deducts bank to 5560.00 WITHOUT altering debt principal 600.00!
      expect((await assetRow(bank)).balanceMinor, BigInt.from(556000));
      expect((await assetRow(debtId)).balanceMinor, BigInt.from(60000));

      // Verify +2ms interest strictly precedes +1ms repayment of day2 in DESC order
      final recs = await debtQueries.watchDebtRecords(debtId).first;
      expect(recs, hasLength(4));
      expect(recs[0].type, RecordType.debtInterest); // day3 + 2ms
      expect(recs[0].recordTime, day3 + 2);
      expect(recs[1].type, RecordType.debtInterest); // day2 + 2ms
      expect(recs[1].recordTime, day2 + 2);
      expect(recs[2].type, RecordType.repay); // day2 + 1ms
      expect(recs[2].recordTime, day2 + 1);
      expect(recs[3].type, RecordType.borrowIn); // day1 + 1ms
      expect(recs[3].recordTime, day1 + 1);

      // Verify home stats (25 + 15 = 40 expense) vs budget stats (only 25)
      final homeStats = aggregateIncomeExpense(
        recs.map(statEntryOf),
        scope: StatScope.home,
      );
      final budgetStats = aggregateIncomeExpense(
        recs.map(statEntryOf),
        scope: StatScope.budget,
      );
      expect(homeStats.expense, BigInt.from(4000));
      expect(homeStats.income, BigInt.zero);
      expect(budgetStats.expense, BigInt.from(2500));
    },
  );

  test(
    'docs/modules/debt.md R3: manual settlement locks status=2 across recalibration and record edits until explicit reopen',
    () async {
      final cash = await createCash('现金', '2000.00');
      final debtId = await debtService.createDebt(
        commandId: cmd(),
        subType: AssetType.debtLend,
        name: '王五借款',
        principal: m('1000.00'),
        bookId: 1,
        startDate: 1700000000000,
        fundingAssetId: cash,
      );

      final collectId = await debtService.recordRepayment(
        commandId: cmd(),
        debtId: debtId,
        principal: m('300.00'),
        operateDate: 1700086400000,
        bookId: 1,
        fundingAssetId: cash,
      );
      expect((await assetRow(debtId)).balanceMinor, BigInt.from(70000));

      // Manually settle while 700.00 remains unpaid
      await debtService.settleDebt(commandId: cmd(), debtId: debtId);
      final settledRow = await assetRow(debtId);
      expect(settledRow.status, AssetStatus.settled);
      expect(settledRow.balanceMinor, BigInt.zero);
      expect(LoanInfo.parse(settledRow.loanInfo).manualSettled, isTrue);
      expect(
        LoanInfo.parse(settledRow.loanInfo).settledSnapshotMinor,
        BigInt.from(70000),
      );

      // Recalibrating MUST NOT reopen to status=0
      await debtService.recalibrateDebt(commandId: cmd(), debtId: debtId);
      expect((await assetRow(debtId)).status, AssetStatus.settled);
      expect((await assetRow(debtId)).balanceMinor, BigInt.zero);

      // Editing a historical record MUST NOT reopen to status=0
      await debtService.updateDebtRecord(
        commandId: cmd(),
        recordId: collectId,
        amount: m('400.00'),
      );
      expect((await assetRow(debtId)).status, AssetStatus.settled);
      expect((await assetRow(debtId)).balanceMinor, BigInt.zero);
      expect((await assetRow(cash)).balanceMinor, BigInt.from(140000));

      // Explicit reopen restores status=0 with updated remaining 600.00
      await debtService.reopenDebt(commandId: cmd(), debtId: debtId);
      final reopened = await assetRow(debtId);
      expect(reopened.status, AssetStatus.active);
      expect(reopened.balanceMinor, BigInt.from(60000));
      expect(LoanInfo.parse(reopened.loanInfo).manualSettled, isFalse);
    },
  );

  test(
    'docs/modules/debt.md R5: single-record delete, whole-debt delete, cross-currency rollback, and funding deletion guard',
    () async {
      await currencyService.saveCurrency(
        commandId: cmd(),
        code: 'USD',
        name: '美元',
        symbol: r'$',
        price: '8', // 1 USD = 8 CNY -> rateToAnchor = 0.125
      );

      final cnyBank = await createCash('人民币卡', '5000.00');
      final usdWallet = await createCash('美元钱包', '200.00', currency: 'USD');

      final debtId = await debtService.createDebt(
        commandId: cmd(),
        subType: AssetType.debtBorrow,
        name: '跨币种测试借入',
        principal: m('1000.00'),
        bookId: 1,
        startDate: 1700000000000,
        fundingAssetId: cnyBank,
      );
      expect((await assetRow(cnyBank)).balanceMinor, BigInt.from(600000));

      // Repay 400 CNY from USD wallet (auto converts to 50.00 USD)
      final repayId = await debtService.recordRepayment(
        commandId: cmd(),
        debtId: debtId,
        principal: m('400.00'),
        operateDate: 1700086400000,
        bookId: 1,
        fundingAssetId: usdWallet,
      );
      expect((await assetRow(usdWallet)).balanceMinor, BigInt.from(15000));
      expect((await assetRow(debtId)).balanceMinor, BigInt.from(60000));

      // docs/modules/debt.md R5: deleting funding account referenced by debt records is blocked
      await expectLater(
        ledger.deleteAsset(commandId: cmd(), assetId: usdWallet),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // Single-record delete reverses 50.00 USD back to 200.00 USD and restores debt to 1000.00 CNY
      await debtService.deleteDebtRecord(commandId: cmd(), recordId: repayId);
      expect((await assetRow(usdWallet)).balanceMinor, BigInt.from(20000));
      expect((await assetRow(debtId)).balanceMinor, BigInt.from(100000));

      // Re-record 400 CNY from USD wallet + 16 CNY interest (2.00 USD) -> 52.00 USD deducted
      await debtService.recordRepayment(
        commandId: cmd(),
        debtId: debtId,
        principal: m('400.00'),
        interest: m('16.00'),
        operateDate: 1700086400000,
        bookId: 1,
        fundingAssetId: usdWallet,
      );
      expect((await assetRow(usdWallet)).balanceMinor, BigInt.from(14800));

      // Whole-debt delete reverses BOTH cnyBank (-1000 CNY -> 5000 CNY) and usdWallet (+52 USD -> 200 USD)
      await debtService.deleteDebt(commandId: cmd(), debtId: debtId);
      expect((await assetRow(cnyBank)).balanceMinor, BigInt.from(500000));
      expect((await assetRow(usdWallet)).balanceMinor, BigInt.from(20000));
      expect(await debtQueries.watchDebt(debtId).first, isNull);
      expect(await debtQueries.watchDebtRecords(debtId).first, isEmpty);
    },
  );

  test('idempotency and validation errors', () async {
    final id1 = await debtService.createDebt(
      commandId: 'idem-create-1',
      subType: AssetType.debtLend,
      name: '幂等借出',
      principal: m('300.00'),
      bookId: 1,
      startDate: 1700000000000,
    );
    final id2 = await debtService.createDebt(
      commandId: 'idem-create-1',
      subType: AssetType.debtLend,
      name: '幂等借出',
      principal: m('300.00'),
      bookId: 1,
      startDate: 1700000000000,
    );
    expect(id1, id2);

    await expectLater(
      debtService.createDebt(
        commandId: 'idem-create-1',
        subType: AssetType.debtLend,
        name: '篡改名称',
        principal: m('300.00'),
        bookId: 1,
        startDate: 1700000000000,
      ),
      throwsA(
        isA<Failure>().having((f) => f.code, 'code', FailureCode.conflict),
      ),
    );

    // End date before start date rejected
    await expectLater(
      debtService.createDebt(
        commandId: cmd(),
        subType: AssetType.debtLend,
        name: '非法到期日',
        principal: m('100.00'),
        bookId: 1,
        startDate: 2000,
        endDate: 1000,
      ),
      throwsA(
        isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
      ),
    );
  });

  group('Borrowing repayment discount (type=7)', () {
    Future<DataHealthReport> runHealthCheck() async {
      final assets = await db.select(db.assets).get();
      final records = await db.select(db.records).get();
      final books = await db.select(db.accountBooks).get();
      final categories = await db.select(db.recordCategories).get();
      final tags = await db.select(db.tags).get();
      final tagRecords = await db.select(db.tagRecords).get();
      final currencies = await db.select(db.currencies).get();
      return evaluateDataHealth(
        assets: [
          for (final a in assets)
            HealthAssetRow(
              id: a.id,
              name: a.name,
              type: a.type,
              subType: a.subType,
              status: a.status,
              balanceMinor: a.balanceMinor,
              initMoneyMinor: a.initMoneyMinor,
              currency: a.currency,
              extraInfo: a.extraInfo,
              loanInfo: a.loanInfo,
              creditInfo: a.creditInfo,
              fixedDepositInfo: a.fixedDepositInfo,
            ),
        ],
        records: [
          for (final r in records)
            HealthRecordRow(
              recordId: r.recordId,
              type: r.type,
              subType: r.subType,
              moneyMinor: r.moneyMinor,
              recordTime: r.recordTime,
              createDate: r.createDate,
              recordCatId: r.recordCatId,
              assetId: r.assetId,
              fromAssetId: r.fromAssetId,
              toAssetId: r.toAssetId,
              accountBookId: r.accountBookId,
              installment: r.installment,
              relInfo: r.relInfo,
              extraInfo: r.extraInfo,
            ),
        ],
        books: [
          for (final b in books)
            HealthBookRow(id: b.id, name: b.name, extraInfo: b.extraInfo),
        ],
        categories: [
          for (final c in categories)
            HealthCategoryRow(
              id: c.id,
              name: c.name,
              accountBookId: c.accountBookId,
              parentCatId: c.parentCatId,
              extraInfo: c.extraInfo,
            ),
        ],
        tags: [
          for (final t in tags)
            HealthTagRow(tagId: t.tagId, name: t.name, extraInfo: t.extraInfo),
        ],
        tagRecords: [
          for (final tr in tagRecords)
            HealthTagRecordRow(tagId: tr.tagId, recordId: tr.recordId),
        ],
        rates: RateTable.usable([
          for (final c in currencies)
            (code: c.code, rateToAnchor: c.rateToAnchor),
        ]),
        nowMs: 1700300000000,
      );
    }

    test(
      'CNY->CNY partial discount, edit, clear, full coupon auto-settle, delete rollback, recon & data health',
      () async {
        final bank = await createCash('招行储蓄', '5000.00');
        const day1 = 1700000000000;
        const day2 = 1700086400000;
        const day3 = 1700172800000;

        final debtId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtBorrow,
          name: '花呗借入测试',
          principal: m('1000.00'),
          bookId: 1,
          startDate: day1,
          fundingAssetId: bank,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(600000));
        expect((await assetRow(debtId)).balanceMinor, BigInt.from(100000));

        // 1. Partial discount: repay 400.00 principal with 20.00 discount (+ 15.00 interest)
        final repayId = await debtService.recordRepayment(
          commandId: cmd(),
          debtId: debtId,
          principal: m('400.00'),
          interest: m('15.00'),
          discount: m('20.00'),
          operateDate: day2,
          bookId: 1,
          fundingAssetId: bank,
          remark: '满减券还款',
        );

        // Bank: 6000 - 380 (net principal) - 15 (interest) = 5605.00
        expect((await assetRow(bank)).balanceMinor, BigInt.from(560500));
        // Debt principal: 1000 - 400 = 600.00
        expect((await assetRow(debtId)).balanceMinor, BigInt.from(60000));
        expect((await assetRow(debtId)).status, AssetStatus.active);

        final repayRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(repayId))).getSingle();
        expect(repayRow.type, RecordType.repay);
        expect(repayRow.moneyMinor, BigInt.from(38000));
        expect(repayRow.discountMinor, BigInt.from(2000));
        final snap = RecordExtra.parse(repayRow.extraInfo).currency!;
        expect(snap.sourceCode, 'CNY');
        expect(snap.sourceGross, BigInt.from(40000));
        expect(snap.assetCode, 'CNY');
        expect(snap.assetNet, BigInt.from(38000));
        expect(snap.baseCode, 'CNY');
        expect(snap.baseAmount, BigInt.from(38000));
        expect(snap.assetDiscount, BigInt.from(2000));
        expect(snap.baseDiscount, BigInt.from(2000));

        // Stats: type=7 is strictly neutral, only interest 15.00 counts as expense
        final recsAfter1 = await debtQueries.watchDebtRecords(debtId).first;
        final stats1 = aggregateIncomeExpense(recsAfter1.map(statEntryOf));
        expect(stats1.income, BigInt.zero);
        expect(stats1.expense, BigInt.from(1500));

        // Reconciliation on bank walks back cleanly to 5000.00 initial balance
        final bankRecs =
            await (db.select(db.records)
                  ..where(
                    (t) =>
                        t.fromAssetId.equals(bank) |
                        t.toAssetId.equals(bank) |
                        t.assetId.equals(bank),
                  )
                  ..orderBy([
                    (t) => OrderingTerm.desc(t.recordTime),
                    (t) => OrderingTerm.desc(t.recordId),
                  ]))
                .get();
        final reconMap = computeReconciliationBalances(
          currentBalance: (await assetRow(bank)).balanceMinor,
          accountId: bank,
          accountCurrency: 'CNY',
          records: [
            for (final r in bankRecs)
              ReconRecord(
                id: r.recordId,
                type: r.type,
                subType: r.subType,
                moneyMinor: r.moneyMinor,
                discountMinor: r.discountMinor,
                recordTime: r.recordTime,
                assetId: r.assetId,
                fromAssetId: r.fromAssetId,
                toAssetId: r.toAssetId,
                currency: RecordExtra.parse(r.extraInfo).currency,
              ),
          ],
        );
        expect(
          reconMap[repayId],
          BigInt.from(562000),
        ); // 6000 - 380 before +2ms interest
        expect((await runHealthCheck()).isHealthy, isTrue);

        // 2. Edit discount: 20.00 -> 50.00 (bank refunded +30.00 -> 5635.00, debt still 600.00)
        await debtService.updateDebtRecord(
          commandId: cmd(),
          recordId: repayId,
          amount: m('400.00'),
          discount: m('50.00'),
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(563500));
        expect((await assetRow(debtId)).balanceMinor, BigInt.from(60000));
        final edited1 = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(repayId))).getSingle();
        expect(edited1.moneyMinor, BigInt.from(35000));
        expect(edited1.discountMinor, BigInt.from(5000));
        expect((await runHealthCheck()).isHealthy, isTrue);

        // 3. Full discount coupon for remaining 600.00 -> actualFunding == 0, auto-settles!
        final fullCouponId = await debtService.recordRepayment(
          commandId: cmd(),
          debtId: debtId,
          principal: m('600.00'),
          discount: m('600.00'),
          operateDate: day3,
          bookId: 1,
          fundingAssetId: bank,
          remark: '全额免单券',
        );
        // Bank balance completely untouched (5635.00), debt auto-settled!
        expect((await assetRow(bank)).balanceMinor, BigInt.from(563500));
        expect((await assetRow(debtId)).balanceMinor, BigInt.zero);
        expect((await assetRow(debtId)).status, AssetStatus.settled);
        final fullRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(fullCouponId))).getSingle();
        expect(fullRow.moneyMinor, BigInt.zero);
        expect(fullRow.discountMinor, BigInt.from(60000));
        final fullSnap = RecordExtra.parse(fullRow.extraInfo).currency!;
        expect(fullSnap.sourceGross, BigInt.from(60000));
        expect(fullSnap.assetNet, BigInt.zero);
        expect(fullSnap.baseAmount, BigInt.zero);
        expect(fullSnap.assetDiscount, BigInt.from(60000));
        expect(fullSnap.baseDiscount, BigInt.from(60000));
        expect((await runHealthCheck()).isHealthy, isTrue);

        // 4. Delete full-coupon repayment -> bank stays 5635.00, debt reopens to 600.00
        await debtService.deleteDebtRecord(
          commandId: cmd(),
          recordId: fullCouponId,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(563500));
        expect((await assetRow(debtId)).balanceMinor, BigInt.from(60000));
        expect((await assetRow(debtId)).status, AssetStatus.active);

        // 5. Clear discount via updateDebtRecord -> bank pays extra 50.00 (5585.00), discountMinor & extraInfo cleared
        await debtService.updateDebtRecord(
          commandId: cmd(),
          recordId: repayId,
          amount: m('400.00'),
          discount: m('0.00'),
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(558500));
        final cleared = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(repayId))).getSingle();
        expect(cleared.moneyMinor, BigInt.from(40000));
        expect(cleared.discountMinor, isNull);
        expect(cleared.extraInfo, isNull);
        expect((await runHealthCheck()).isHealthy, isTrue);

        // 6. Re-apply 25.00 discount then delete single record -> refunds exact 375.00
        await debtService.updateDebtRecord(
          commandId: cmd(),
          recordId: repayId,
          amount: m('400.00'),
          discount: m('25.00'),
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(561000));
        await debtService.deleteDebtRecord(commandId: cmd(), recordId: repayId);
        // Bank: 5610 + 375 = 5985.00 (6000 - 15 interest); Debt: 1000.00
        expect((await assetRow(bank)).balanceMinor, BigInt.from(598500));
        expect((await assetRow(debtId)).balanceMinor, BigInt.from(100000));
        expect((await runHealthCheck()).isHealthy, isTrue);
      },
    );

    test(
      'cross-currency repayments with discount (CNY debt<-USD wallet & USD debt<-CNY bank) conserve balances & health',
      () async {
        await currencyService.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '8', // 1 USD = 8 CNY
        );
        final cnyBank = await createCash('人民币卡', '5000.00');
        final usdWallet = await createCash('美元钱包', '200.00', currency: 'USD');

        // Case A: CNY debt (1000 CNY) repaid from USD wallet (400 CNY = 50 USD gross, 10 USD discount -> 40 USD net)
        final cnyDebtId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtBorrow,
          name: '人民币借入',
          principal: m('1000.00'),
          bookId: 1,
          startDate: 1700000000000,
        );
        final repayUsdId = await debtService.recordRepayment(
          commandId: cmd(),
          debtId: cnyDebtId,
          principal: m('400.00'),
          discount: m('10.00', 'USD'),
          operateDate: 1700086400000,
          bookId: 1,
          fundingAssetId: usdWallet,
        );
        expect(
          (await assetRow(usdWallet)).balanceMinor,
          BigInt.from(16000),
        ); // 200 - 40 USD
        expect(
          (await assetRow(cnyDebtId)).balanceMinor,
          BigInt.from(60000),
        ); // 1000 - 400 CNY
        final repayUsdRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(repayUsdId))).getSingle();
        expect(repayUsdRow.moneyMinor, BigInt.from(4000));
        expect(repayUsdRow.discountMinor, BigInt.from(1000));
        final snapA = RecordExtra.parse(repayUsdRow.extraInfo).currency!;
        expect(snapA.sourceCode, 'CNY');
        expect(snapA.sourceGross, BigInt.from(40000));
        expect(snapA.assetCode, 'USD');
        expect(snapA.assetNet, BigInt.from(4000));
        expect(snapA.baseCode, 'CNY');
        expect(snapA.baseAmount, BigInt.from(32000)); // 40 USD * 8
        expect(snapA.assetDiscount, BigInt.from(1000));
        expect(snapA.baseDiscount, BigInt.from(8000)); // 10 USD * 8

        // Case B: USD debt (100 USD) repaid from CNY bank (50 USD = 400 CNY gross, 50 CNY discount -> 350 CNY net)
        final usdDebtId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtBorrow,
          name: '美元借入',
          principal: m('100.00', 'USD'),
          bookId: 1,
          startDate: 1700000000000,
          currency: 'USD',
        );
        final repayCnyId = await debtService.recordRepayment(
          commandId: cmd(),
          debtId: usdDebtId,
          principal: m('50.00', 'USD'),
          discount: m('50.00', 'CNY'),
          operateDate: 1700086400000,
          bookId: 1,
          fundingAssetId: cnyBank,
        );
        expect(
          (await assetRow(cnyBank)).balanceMinor,
          BigInt.from(465000),
        ); // 5000 - 350 CNY
        expect(
          (await assetRow(usdDebtId)).balanceMinor,
          BigInt.from(5000),
        ); // 100 - 50 USD
        final repayCnyRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(repayCnyId))).getSingle();
        expect(repayCnyRow.moneyMinor, BigInt.from(35000));
        expect(repayCnyRow.discountMinor, BigInt.from(5000));
        final snapB = RecordExtra.parse(repayCnyRow.extraInfo).currency!;
        expect(snapB.sourceCode, 'USD');
        expect(snapB.sourceGross, BigInt.from(5000));
        expect(snapB.assetCode, 'CNY');
        expect(snapB.assetNet, BigInt.from(35000));
        expect(snapB.baseCode, 'CNY');
        expect(snapB.baseAmount, BigInt.from(35000));
        expect(snapB.assetDiscount, BigInt.from(5000));
        expect(snapB.baseDiscount, BigInt.from(5000));

        expect((await runHealthCheck()).isHealthy, isTrue);

        // Delete both records -> exact rollback
        await debtService.deleteDebtRecord(
          commandId: cmd(),
          recordId: repayUsdId,
        );
        await debtService.deleteDebtRecord(
          commandId: cmd(),
          recordId: repayCnyId,
        );
        expect((await assetRow(usdWallet)).balanceMinor, BigInt.from(20000));
        expect((await assetRow(cnyBank)).balanceMinor, BigInt.from(500000));
        expect((await assetRow(cnyDebtId)).balanceMinor, BigInt.from(100000));
        expect((await assetRow(usdDebtId)).balanceMinor, BigInt.from(10000));
        expect((await runHealthCheck()).isHealthy, isTrue);
      },
    );

    test('validation rejects invalid discount usages', () async {
      final bank = await createCash('校验卡', '5000.00');
      final borrowId = await debtService.createDebt(
        commandId: cmd(),
        subType: AssetType.debtBorrow,
        name: '借入项目',
        principal: m('500.00'),
        bookId: 1,
        startDate: 1700000000000,
        fundingAssetId: bank,
      );
      final lendId = await debtService.createDebt(
        commandId: cmd(),
        subType: AssetType.debtLend,
        name: '借出项目',
        principal: m('500.00'),
        bookId: 1,
        startDate: 1700000000000,
        fundingAssetId: bank,
      );

      // 1. Lending collection (type=8) cannot have discount > 0
      await expectLater(
        debtService.recordRepayment(
          commandId: cmd(),
          debtId: lendId,
          principal: m('100.00'),
          discount: m('10.00'),
          operateDate: 1700086400000,
          bookId: 1,
          fundingAssetId: bank,
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // 2. Pure interest (principal == 0) cannot have discount > 0
      await expectLater(
        debtService.recordRepayment(
          commandId: cmd(),
          debtId: borrowId,
          principal: m('0.00'),
          interest: m('20.00'),
          discount: m('5.00'),
          operateDate: 1700086400000,
          bookId: 1,
          fundingAssetId: bank,
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // 3. No funding account selected cannot have discount > 0
      await expectLater(
        debtService.recordRepayment(
          commandId: cmd(),
          debtId: borrowId,
          principal: m('100.00'),
          discount: m('5.00'),
          operateDate: 1700086400000,
          bookId: 1,
          fundingAssetId: noRef,
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // 4. Negative discount rejected
      await expectLater(
        debtService.recordRepayment(
          commandId: cmd(),
          debtId: borrowId,
          principal: m('100.00'),
          discount: m('-1.00'),
          operateDate: 1700086400000,
          bookId: 1,
          fundingAssetId: bank,
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // 5. discount > fundingGross rejected
      await expectLater(
        debtService.recordRepayment(
          commandId: cmd(),
          debtId: borrowId,
          principal: m('100.00'),
          discount: m('100.01'),
          operateDate: 1700086400000,
          bookId: 1,
          fundingAssetId: bank,
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // 6. updateDebtRecord rejects discount > 0 on borrowIn (type=5) and on repay with no funding or overflow
      final borrowRecs = await debtQueries.watchDebtRecords(borrowId).first;
      final borrowInId = borrowRecs.first.recordId;
      await expectLater(
        debtService.updateDebtRecord(
          commandId: cmd(),
          recordId: borrowInId,
          amount: m('500.00'),
          discount: m('10.00'),
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      final repayId = await debtService.recordRepayment(
        commandId: cmd(),
        debtId: borrowId,
        principal: m('100.00'),
        discount: m('10.00'),
        operateDate: 1700086400000,
        bookId: 1,
        fundingAssetId: bank,
      );
      await expectLater(
        debtService.updateDebtRecord(
          commandId: cmd(),
          recordId: repayId,
          amount: m('100.00'),
          fundingAssetId: noRef,
          discount: m('10.00'),
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );
      await expectLater(
        debtService.updateDebtRecord(
          commandId: cmd(),
          recordId: repayId,
          amount: m('100.00'),
          discount: m('120.00'),
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );
    });
  });
}
