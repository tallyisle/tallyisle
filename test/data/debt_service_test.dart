import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/csv_import/csv_excel_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/debt/debt_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/repo/debt_queries.dart';
import 'package:tallyisle/data/repo/ledger_queries.dart';
import 'package:tallyisle/data/settings/data_health_service.dart';
import 'package:tallyisle/data/tools/batch_record_service.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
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

  group('Deposit lifecycle & deduction-to-expense settlement (Decision 3A)', () {
    Future<DataHealthReport> assertZeroHealthIssues() async {
      final assets = await db.select(db.assets).get();
      final records = await db.select(db.records).get();
      final books = await db.select(db.accountBooks).get();
      final categories = await db.select(db.recordCategories).get();
      final tags = await db.select(db.tags).get();
      final tagRecords = await db.select(db.tagRecords).get();
      final currencies = await db.select(db.currencies).get();
      final report = evaluateDataHealth(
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
              discountMinor: r.discountMinor,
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
        nowMs: 1705000000000,
      );
      expect(report.errorCount, 0, reason: report.issues.toString());
      expect(report.warningCount, 0, reason: report.issues.toString());
      expect(report.isHealthy, isTrue);
      return report;
    }

    Future<int> firstExpenseCategoryId({int bookId = 1}) async {
      final cats =
          await (db.select(db.recordCategories)..where(
                (t) =>
                    t.accountBookId.equals(bookId) &
                    t.type.equals(RecordType.expense) &
                    t.isHide.equals(false),
              ))
              .get();
      return cats.first.id;
    }

    test(
      'rejects borrowing with isDeposit=true and conserves net worth & zero monthly expense on deposit creation, partial refund, and full refund',
      () async {
        await expectLater(
          debtService.createDebt(
            commandId: cmd(),
            subType: AssetType.debtBorrow,
            name: '非法应付押金',
            principal: m('1000.00'),
            bookId: 1,
            startDate: 1700000000000,
            isDeposit: true,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );

        final bank = await createCash('招行储蓄卡', '10000.00');
        const day1 = 1700000000000;
        const day2 = 1701000000000;
        const day3 = 1702000000000;

        final depId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtLend,
          name: '酒店押金',
          principal: m('2000.00'),
          bookId: 1,
          startDate: day1,
          endDate: day3,
          fundingAssetId: bank,
          isDeposit: true,
        );

        // Bank reduced by 2000 -> 8000; receivable deposit = 2000 -> totalAsset = 10000 (net worth preserved!)
        expect((await assetRow(bank)).balanceMinor, BigInt.from(800000));
        final depRow0 = await assetRow(depId);
        expect(depRow0.balanceMinor, BigInt.from(200000));
        expect(LoanInfo.parse(depRow0.loanInfo).isDeposit, isTrue);

        final allAssets0 = await db.select(db.assets).get();
        final overview0 = computeAssetOverview([
          for (final a in allAssets0)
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
        expect(overview0.totalAsset, BigInt.from(1000000));
        expect(overview0.netAsset, BigInt.from(1000000));

        // Monthly income/expense stays strictly 0
        final recs0 = await db.select(db.records).get();
        final stats0 = aggregateIncomeExpense(recs0.map(statEntryOf));
        expect(stats0.expense, BigInt.zero);
        expect(stats0.income, BigInt.zero);
        await assertZeroHealthIssues();

        // Partial refund 500.00 without converting diff to expense -> stays active (1500.00 remaining)
        await debtService.settleDeposit(
          commandId: cmd(),
          debtId: depId,
          refundPrincipal: m('500.00'),
          operateDate: day2,
          bookId: 1,
          fundingAssetId: bank,
          recordDiffAsExpense: false,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(850000));
        expect((await assetRow(depId)).status, AssetStatus.active);
        expect((await assetRow(depId)).balanceMinor, BigInt.from(150000));
        await assertZeroHealthIssues();

        // Full refund of remaining 1500.00 -> bank back to 10000.00, deposit auto-settled
        await debtService.settleDeposit(
          commandId: cmd(),
          debtId: depId,
          refundPrincipal: m('1500.00'),
          operateDate: day3,
          bookId: 1,
          fundingAssetId: bank,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(1000000));
        final settledDep = await assetRow(depId);
        expect(settledDep.status, AssetStatus.settled);
        expect(settledDep.balanceMinor, BigInt.zero);
        expect(LoanInfo.parse(settledDep.loanInfo).isDeposit, isTrue);
        await assertZeroHealthIssues();
      },
    );

    test(
      'partial refund + deduction (5000 -> refund 4800 + expense 200), full deduction (500 -> refund 0 + expense 500), reopen rollback, whole-delete cleanup, and batchDelete ded_rid stripping',
      () async {
        final bank = await createCash('工资卡', '10000.00');
        final expCatId = await firstExpenseCategoryId();
        const tCreate = 1700000000000;
        const tSettle = 1703000000000;

        // 1. Create 5000.00 rental deposit -> bank = 5000.00
        final rentDepId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtLend,
          name: '租房押金',
          principal: m('5000.00'),
          bookId: 1,
          startDate: tCreate,
          fundingAssetId: bank,
          isDeposit: true,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(500000));

        // Validation: refund=0 without recordDiffAsExpense rejected; missing category rejected
        await expectLater(
          debtService.settleDeposit(
            commandId: cmd(),
            debtId: rentDepId,
            refundPrincipal: m('0.00'),
            operateDate: tSettle,
            bookId: 1,
            recordDiffAsExpense: false,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );
        await expectLater(
          debtService.settleDeposit(
            commandId: cmd(),
            debtId: rentDepId,
            refundPrincipal: m('4800.00'),
            operateDate: tSettle,
            bookId: 1,
            fundingAssetId: bank,
            recordDiffAsExpense: true,
            expenseCategoryId: noRef,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );

        // 2. Settle: refund 4800.00 to bank, record 200.00 difference as expense (excluded from budget)
        final dedRecId = await debtService.settleDeposit(
          commandId: 'idem-settle-rent',
          debtId: rentDepId,
          refundPrincipal: m('4800.00'),
          operateDate: tSettle,
          bookId: 1,
          fundingAssetId: bank,
          recordDiffAsExpense: true,
          expenseCategoryId: expCatId,
          expenseExcludeBudget: true,
        );
        // Idempotent replay returns identical deduction record ID without double-crediting bank
        final dedRecIdReplay = await debtService.settleDeposit(
          commandId: 'idem-settle-rent',
          debtId: rentDepId,
          refundPrincipal: m('4800.00'),
          operateDate: tSettle,
          bookId: 1,
          fundingAssetId: bank,
          recordDiffAsExpense: true,
          expenseCategoryId: expCatId,
          expenseExcludeBudget: true,
        );
        expect(dedRecIdReplay, dedRecId);

        // Conservation invariant (P-02): Bank = 10000 - 5000 + 4800 = 9800.00 (NEVER double-deducted!)
        expect((await assetRow(bank)).balanceMinor, BigInt.from(980000));

        final settledDep = await assetRow(rentDepId);
        expect(settledDep.status, AssetStatus.settled);
        expect(settledDep.balanceMinor, BigInt.zero);
        final settledInfo = LoanInfo.parse(settledDep.loanInfo);
        expect(settledInfo.isDeposit, isTrue);
        expect(settledInfo.manualSettled, isTrue);
        expect(settledInfo.settledSnapshotMinor, BigInt.from(20000));
        expect(settledInfo.deductionRecordId, dedRecId);
        expect(settledInfo.deductionMinor, BigInt.from(20000));

        final dedRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(dedRecId))).getSingle();
        expect(dedRow.type, RecordType.expense);
        expect(dedRow.subType, RecordDirection.none);
        expect(dedRow.assetId, noRef);
        expect(dedRow.fromAssetId, noRef);
        expect(dedRow.toAssetId, noRef);
        expect(dedRow.recordCatId, expCatId);
        expect(dedRow.moneyMinor, BigInt.from(20000));
        expect(dedRow.excludeBudget, isTrue);
        expect(dedRow.remark, '租房押金押金扣损');
        expect(dedRow.recordTime, tSettle + 2);
        expect(dedRow.extraInfo, isNull);

        // Attach a tag to dedRow to verify tag_record cleanup on reopen/delete
        final tagId = await catalog.createTag(commandId: cmd(), name: '租房扣款');
        await db
            .into(db.tagRecords)
            .insert(
              TagRecordsCompanion.insert(tagId: tagId, recordId: dedRecId),
            );

        final allRecs1 = await db.select(db.records).get();
        final homeStats = aggregateIncomeExpense(
          allRecs1.map(statEntryOf),
          scope: StatScope.home,
        );
        final budgetStats = aggregateIncomeExpense(
          allRecs1.map(statEntryOf),
          scope: StatScope.budget,
        );
        expect(homeStats.expense, BigInt.from(20000));
        expect(budgetStats.expense, BigInt.zero);
        await assertZeroHealthIssues();

        // 3. Reopen deposit -> physically deletes dedRecId + its tag_record, restores 200.00 remaining
        await debtService.reopenDebt(commandId: cmd(), debtId: rentDepId);
        expect(
          await (db.select(
            db.records,
          )..where((t) => t.recordId.equals(dedRecId))).getSingleOrNull(),
          isNull,
        );
        expect(
          await (db.select(
            db.tagRecords,
          )..where((t) => t.recordId.equals(dedRecId))).get(),
          isEmpty,
        );
        final reopenedDep = await assetRow(rentDepId);
        expect(reopenedDep.status, AssetStatus.active);
        expect(reopenedDep.balanceMinor, BigInt.from(20000));
        final reopenedInfo = LoanInfo.parse(reopenedDep.loanInfo);
        expect(reopenedInfo.isDeposit, isTrue);
        expect(reopenedInfo.manualSettled, isFalse);
        expect(reopenedInfo.deductionRecordId, isNull);
        expect(reopenedInfo.deductionMinor, isNull);
        // Bank remains 9800.00 (initial -5000 + earlier +4800 refund still live)
        expect((await assetRow(bank)).balanceMinor, BigInt.from(980000));
        await assertZeroHealthIssues();

        // 4. Full deduction of remaining 200.00 (`refund = 0`) -> settles with 200.00 expense, bank untouched at 9800.00
        final fullDedRecId = await debtService.settleDeposit(
          commandId: cmd(),
          debtId: rentDepId,
          refundPrincipal: m('0.00'),
          operateDate: tSettle + 86400000,
          bookId: 1,
          recordDiffAsExpense: true,
          expenseCategoryId: expCatId,
          remark: '水电折旧全扣',
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(980000));
        expect((await assetRow(rentDepId)).status, AssetStatus.settled);
        final fullDedRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(fullDedRecId))).getSingle();
        expect(fullDedRow.moneyMinor, BigInt.from(20000));
        expect(fullDedRow.remark, '水电折旧全扣');
        await db
            .into(db.tagRecords)
            .insert(
              TagRecordsCompanion.insert(tagId: tagId, recordId: fullDedRecId),
            );
        await assertZeroHealthIssues();

        // 5. Whole-deposit delete -> deletes {6, 8} + fullDedRecId + tag_record, bank returns to 10000.00!
        await debtService.deleteDebt(commandId: cmd(), debtId: rentDepId);
        expect((await assetRow(bank)).balanceMinor, BigInt.from(1000000));
        expect(
          await (db.select(
            db.records,
          )..where((t) => t.recordId.equals(fullDedRecId))).getSingleOrNull(),
          isNull,
        );
        expect(
          await (db.select(
            db.tagRecords,
          )..where((t) => t.recordId.equals(fullDedRecId))).get(),
          isEmpty,
        );
        await assertZeroHealthIssues();

        // 6. Full 500.00 deduction from fresh deposit + user deletes expense via BatchRecordService.batchDelete
        final gymDepId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtLend,
          name: '健身柜押金',
          principal: m('500.00'),
          bookId: 1,
          startDate: tCreate,
          fundingAssetId: bank,
          isDeposit: true,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(950000));
        final gymDedId = await debtService.settleDeposit(
          commandId: cmd(),
          debtId: gymDepId,
          refundPrincipal: m('0.00'),
          operateDate: tSettle,
          bookId: 1,
          recordDiffAsExpense: true,
          expenseCategoryId: expCatId,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(950000));

        final batchService = BatchRecordService(db);
        await batchService.batchDelete(commandId: cmd(), recordIds: [gymDedId]);
        // Deposit stays settled (`s: true`), while dangling `ded_rid` & `ded_m` are stripped!
        final gymAfterBatchDel = await assetRow(gymDepId);
        expect(gymAfterBatchDel.status, AssetStatus.settled);
        expect(gymAfterBatchDel.balanceMinor, BigInt.zero);
        final gymInfoAfter = LoanInfo.parse(gymAfterBatchDel.loanInfo);
        expect(gymInfoAfter.isDeposit, isTrue);
        expect(gymInfoAfter.manualSettled, isTrue);
        expect(gymInfoAfter.deductionRecordId, isNull);
        expect(gymInfoAfter.deductionMinor, isNull);
        await assertZeroHealthIssues();

        // 7. Single-bill deletion via LedgerService.deleteRecord also strips ded_rid & ded_m while keeping deposit settled
        final keyDepId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtLend,
          name: '门禁卡押金',
          principal: m('100.00'),
          bookId: 1,
          startDate: tCreate,
          fundingAssetId: bank,
          isDeposit: true,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(940000));
        final keyDedId = await debtService.settleDeposit(
          commandId: cmd(),
          debtId: keyDepId,
          refundPrincipal: m('60.00'),
          operateDate: tSettle,
          bookId: 1,
          fundingAssetId: bank,
          recordDiffAsExpense: true,
          expenseCategoryId: expCatId,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(946000));
        expect(
          LoanInfo.parse((await assetRow(keyDepId)).loanInfo).deductionRecordId,
          keyDedId,
        );

        await ledger.deleteRecord(commandId: cmd(), recordId: keyDedId);
        final keyAfterSingleDel = await assetRow(keyDepId);
        expect(keyAfterSingleDel.status, AssetStatus.settled);
        expect(keyAfterSingleDel.balanceMinor, BigInt.zero);
        final keyInfoAfter = LoanInfo.parse(keyAfterSingleDel.loanInfo);
        expect(keyInfoAfter.isDeposit, isTrue);
        expect(keyInfoAfter.manualSettled, isTrue);
        expect(keyInfoAfter.deductionRecordId, isNull);
        expect(keyInfoAfter.deductionMinor, isNull);
        expect((await assetRow(bank)).balanceMinor, BigInt.from(946000));
        await assertZeroHealthIssues();
      },
    );

    test(
      'foreign-currency USD deposit deduction converts diff via RateTable + billSnapshot and passes evaluateDataHealth',
      () async {
        await currencyService.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '8', // 1 USD = 8 CNY
        );
        final usdWallet = await createCash('美元账户', '500.00', currency: 'USD');
        final expCatId = await firstExpenseCategoryId();

        // Pay 100.00 USD deposit -> usdWallet = 400.00 USD
        final usdDepId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtLend,
          name: '海外公寓押金',
          principal: m('100.00', 'USD'),
          bookId: 1,
          startDate: 1700000000000,
          fundingAssetId: usdWallet,
          currency: 'USD',
          isDeposit: true,
        );
        expect((await assetRow(usdWallet)).balanceMinor, BigInt.from(40000));

        // Refund 80.00 USD to usdWallet (400 + 80 = 480 USD), deduct 20.00 USD (= 160.00 CNY) as expense
        final usdDedRecId = await debtService.settleDeposit(
          commandId: cmd(),
          debtId: usdDepId,
          refundPrincipal: m('80.00', 'USD'),
          operateDate: 1703000000000,
          bookId: 1,
          fundingAssetId: usdWallet,
          recordDiffAsExpense: true,
          expenseCategoryId: expCatId,
        );

        expect((await assetRow(usdWallet)).balanceMinor, BigInt.from(48000));
        final usdDepRow = await assetRow(usdDepId);
        expect(usdDepRow.status, AssetStatus.settled);
        expect(usdDepRow.balanceMinor, BigInt.zero);
        final usdInfo = LoanInfo.parse(usdDepRow.loanInfo);
        expect(usdInfo.deductionMinor, BigInt.from(2000)); // 20.00 USD
        expect(usdInfo.deductionRecordId, usdDedRecId);

        final dedRec = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(usdDedRecId))).getSingle();
        expect(dedRec.type, RecordType.expense);
        expect(dedRec.assetId, noRef);
        expect(dedRec.moneyMinor, BigInt.from(16000)); // 160.00 CNY in base
        final snap = RecordExtra.parse(dedRec.extraInfo).currency!;
        expect(snap.sourceCode, 'USD');
        expect(snap.sourceGross, BigInt.from(2000));
        expect(snap.assetCode, 'CNY');
        expect(snap.assetNet, BigInt.from(16000));
        expect(snap.baseCode, 'CNY');
        expect(snap.baseAmount, BigInt.from(16000));

        final allRecs = await db.select(db.records).get();
        final stats = aggregateIncomeExpense(allRecs.map(statEntryOf));
        expect(stats.expense, BigInt.from(16000));
        await assertZeroHealthIssues();
      },
    );

    test(
      'reopenDebt and deleteDebt cascade linked refund and reimbursement children of deposit deduction record, restoring account balance and passing evaluateDataHealth 0/0',
      () async {
        final bank = await createCash('报销收款卡', '10000.00');
        final expCatId = await firstExpenseCategoryId();
        const tCreate = 1700000000000;
        const tSettle = 1703000000000;

        // 1. Create 5000.00 deposit (bank -> 5000.00), settle with 4800.00 refund + 200.00 deduction (bank -> 9800.00)
        final depId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtLend,
          name: '差旅酒店押金',
          principal: m('5000.00'),
          bookId: 1,
          startDate: tCreate,
          fundingAssetId: bank,
          isDeposit: true,
        );
        final dedId1 = await debtService.settleDeposit(
          commandId: cmd(),
          debtId: depId,
          refundPrincipal: m('4800.00'),
          operateDate: tSettle,
          bookId: 1,
          fundingAssetId: bank,
          recordDiffAsExpense: true,
          expenseCategoryId: expCatId,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(980000));

        // User marks deduction bill as reimbursable (still no funding account) and records 150.00 reimbursement into bank (-> 9950.00)
        await ledger.saveRecord(
          commandId: cmd(),
          recordId: dedId1,
          draft: RecordDraft(
            type: RecordType.reimbursable,
            money: m('200.00'),
            bookId: 1,
            recordTime: tSettle + 2,
            categoryId: expCatId,
            assetId: noRef,
            fromAssetId: noRef,
            remark: '差旅押金扣损报销',
          ),
        );
        final reimbChildId = await ledger.addReimbursement(
          commandId: cmd(),
          originId: dedId1,
          amount: m('150.00'),
          assetId: bank,
          recordTime: tSettle + 1000,
        );
        final tagId = await catalog.createTag(commandId: cmd(), name: '报销标签');
        await db
            .into(db.tagRecords)
            .insert(
              TagRecordsCompanion.insert(tagId: tagId, recordId: reimbChildId),
            );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(995000));
        await assertZeroHealthIssues();

        // Reopen deposit -> deletes BOTH dedId1 AND reimbChildId (+ tag_record), restoring bank to 9800.00!
        await debtService.reopenDebt(commandId: cmd(), debtId: depId);
        expect(
          await (db.select(
            db.records,
          )..where((t) => t.recordId.equals(dedId1))).getSingleOrNull(),
          isNull,
        );
        expect(
          await (db.select(
            db.records,
          )..where((t) => t.recordId.equals(reimbChildId))).getSingleOrNull(),
          isNull,
        );
        expect(
          await (db.select(
            db.tagRecords,
          )..where((t) => t.recordId.equals(reimbChildId))).get(),
          isEmpty,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(980000));
        expect((await assetRow(depId)).status, AssetStatus.active);
        expect((await assetRow(depId)).balanceMinor, BigInt.from(20000));
        await assertZeroHealthIssues();

        // 2. Re-settle remaining 200.00 (`refund = 0`), keep type = RecordType.expense (0),
        //    attach BOTH a refund child (+40.00) and a reimbursement child (+60.00) -> bank = 9900.00,
        //    then deleteDebt -> reverses everything cleanly back to initial 10000.00!
        final dedId2 = await debtService.settleDeposit(
          commandId: cmd(),
          debtId: depId,
          refundPrincipal: m('0.00'),
          operateDate: tSettle + 86400000,
          bookId: 1,
          recordDiffAsExpense: true,
          expenseCategoryId: expCatId,
        );
        final refundChildId = await ledger.addRefund(
          commandId: cmd(),
          originId: dedId2,
          amount: m('40.00'),
          assetId: bank,
          recordTime: tSettle + 90000000,
        );
        const directReimbId = 'direct-reimb-child-60';
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: directReimbId,
                type: RecordType.reimburseReceipt,
                subType: const Value(RecordDirection.income),
                moneyMinor: BigInt.from(6000),
                recordTime: tSettle + 90001000,
                recordCatId: Value(expCatId),
                assetId: Value(bank),
                accountBookId: 1,
                relInfo: Value(
                  (RecordRelations()
                        ..reimbursements = BillLinks(originId: dedId2))
                      .encode(),
                ),
                createDate: Value(tSettle + 90001000),
              ),
            );
        await (db.update(db.assets)..where((t) => t.id.equals(bank))).write(
          AssetsCompanion(balanceMinor: Value(BigInt.from(990000))),
        );
        final dedRow2 = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(dedId2))).getSingle();
        final updatedRel2 = RecordRelations.parse(dedRow2.relInfo)
          ..reimbursements = BillLinks(
            children: [
              LinkedBill(billId: directReimbId, amount: BigInt.from(6000)),
            ],
          );
        await (db.update(db.records)..where((t) => t.recordId.equals(dedId2)))
            .write(RecordsCompanion(relInfo: Value(updatedRel2.encode())));
        await assertZeroHealthIssues();

        await debtService.deleteDebt(commandId: cmd(), debtId: depId);
        expect(
          await (db.select(db.records)..where(
                (t) => t.recordId.isIn([dedId2, refundChildId, directReimbId]),
              ))
              .get(),
          isEmpty,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(1000000));
        await assertZeroHealthIssues();
      },
    );

    test(
      'initial principal record <-> loan_info.startDate two-way date-time sync, multi-record isolation, and FX snapshot preservation on date/remark edits (P-02)',
      () async {
        await currencyService.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        final creditCardId = await ledger.createAsset(
          commandId: cmd(),
          name: '工商银行信用卡',
          type: AssetType.credit,
          initial: m('0.00'),
        );
        final tNov06 = DateTime(2026, 11, 6).millisecondsSinceEpoch;
        final depId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtLend,
          name: 'Google Cloud 30美元押金',
          principal: m('30.00', 'USD'),
          currency: 'USD',
          bookId: 1,
          startDate: tNov06,
          fundingAssetId: creditCardId,
          fundingAmount: m('216.80'),
          countedInNetWorth: false,
          isDeposit: true,
        );

        expect(
          (await assetRow(creditCardId)).balanceMinor,
          BigInt.from(-21680),
        );
        var recs = await debtQueries.watchDebtRecords(depId).first;
        expect(recs, hasLength(1));
        final initialRecId = recs.single.recordId;
        expect(recs.single.recordTime, tNov06 + 1);
        expect(recs.single.moneyMinor, BigInt.from(21680));

        // 1. Editing startDate via updateDebt syncs the initial deposit record's recordTime
        final tNov10Morning = DateTime(
          2026,
          11,
          10,
          9,
          45,
        ).millisecondsSinceEpoch;
        await debtService.updateDebt(
          commandId: cmd(),
          debtId: depId,
          name: 'Google Cloud 30美元押金',
          startDate: tNov10Morning,
          countedInNetWorth: false,
        );
        expect(
          LoanInfo.parse((await assetRow(depId)).loanInfo).startDate,
          tNov10Morning,
        );
        recs = await debtQueries.watchDebtRecords(depId).first;
        expect(recs.single.recordTime, tNov10Morning + 1);

        // 2. FX rate changes from 7.20 to 7.35; editing ONLY date-time & remark via updateDebtRecord
        //    reverse-syncs loan_info.startDate AND preserves historical CNY 216.80 snapshot without drift!
        await currencyService.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.35',
        );
        final tNov11Afternoon = DateTime(
          2026,
          11,
          11,
          16,
          20,
        ).millisecondsSinceEpoch;
        await debtService.updateDebtRecord(
          commandId: cmd(),
          recordId: initialRecId,
          amount: m('30.00', 'USD'),
          operateDate: tNov11Afternoon,
          remark: '补改实际刷卡时间',
        );
        expect(
          LoanInfo.parse((await assetRow(depId)).loanInfo).startDate,
          tNov11Afternoon,
        );
        recs = await debtQueries.watchDebtRecords(depId).first;
        expect(recs.single.recordTime, tNov11Afternoon + 1);
        expect(recs.single.moneyMinor, BigInt.from(21680));
        expect(
          (await assetRow(creditCardId)).balanceMinor,
          BigInt.from(-21680),
        );

        // 3. Add a second principal record (追加押金); editing the second record's time
        //    does NOT overwrite loan_info.startDate, and updateDebt only moves the initial record.
        final tNov15 = DateTime(2026, 11, 15, 10, 0).millisecondsSinceEpoch;
        final addRecId = await debtService.addPrincipal(
          commandId: cmd(),
          debtId: depId,
          amount: m('10.00', 'USD'),
          operateDate: tNov15,
          bookId: 1,
          fundingAssetId: creditCardId,
        );
        final tNov16 = DateTime(2026, 11, 16, 11, 30).millisecondsSinceEpoch;
        await debtService.updateDebtRecord(
          commandId: cmd(),
          recordId: addRecId,
          amount: m('10.00', 'USD'),
          operateDate: tNov16,
        );
        expect(
          LoanInfo.parse((await assetRow(depId)).loanInfo).startDate,
          tNov11Afternoon,
        );

        final tNov12 = DateTime(2026, 11, 12, 8, 15).millisecondsSinceEpoch;
        await debtService.updateDebt(
          commandId: cmd(),
          debtId: depId,
          name: 'Google Cloud 30美元押金',
          startDate: tNov12,
          countedInNetWorth: false,
        );
        final byId = {
          for (final r in await debtQueries.watchDebtRecords(depId).first)
            r.recordId: r,
        };
        expect(byId[initialRecId]!.recordTime, tNov12 + 1);
        expect(byId[addRecId]!.recordTime, tNov16 + 1);
        await assertZeroHealthIssues();
      },
    );

    test(
      'deposit deduction bill account/amount guards, FX reimbursable toggle, CsvExcel undoBatch & DataHealth dangling ded_rid repair, and date/settled guards (P-02)',
      () async {
        await currencyService.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        final bank = await createCash('招商储蓄卡', '10000.00');
        final expCat =
            (await (db.select(db.recordCategories)..where(
                      (c) =>
                          c.accountBookId.equals(1) &
                          c.type.equals(RecordType.expense),
                    ))
                    .get())
                .first;

        // 1. Same-day full date-time startDate (14:35) + 00:00 endDate aligns cleanly
        final startAfternoon = DateTime(
          2026,
          11,
          12,
          14,
          35,
        ).millisecondsSinceEpoch;
        final sameDayMidnight = DateTime(2026, 11, 12).millisecondsSinceEpoch;
        final depId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtLend,
          name: '设备美元押金',
          principal: m('100.00', 'USD'),
          currency: 'USD',
          bookId: 1,
          startDate: startAfternoon,
          endDate: sameDayMidnight,
          fundingAssetId: bank,
          fundingAmount: m('720.00'),
          countedInNetWorth: false,
          isDeposit: true,
        );
        final createdInfo = LoanInfo.parse((await assetRow(depId)).loanInfo);
        expect(createdInfo.startDate, startAfternoon);
        expect(createdInfo.endDate, startAfternoon);

        // Same-day afternoon updateDebt (`endDate: null`) keeps previously aligned
        // same-day endDate aligned instead of falsely rejecting `14:35 < 16:20`!
        final startLateAfternoon = DateTime(
          2026,
          11,
          12,
          16,
          20,
        ).millisecondsSinceEpoch;
        await debtService.updateDebt(
          commandId: cmd(),
          debtId: depId,
          name: '设备美元押金',
          startDate: startLateAfternoon,
          countedInNetWorth: false,
        );
        final updatedSameDayInfo = LoanInfo.parse(
          (await assetRow(depId)).loanInfo,
        );
        expect(updatedSameDayInfo.startDate, startLateAfternoon);
        expect(updatedSameDayInfo.endDate, startLateAfternoon);

        // Moving initial principal record to a later calendar day past endDate throws validation Failure
        final initialRec =
            (await debtQueries.watchDebtRecords(depId).first).single;
        await expectLater(
          debtService.updateDebtRecord(
            commandId: cmd(),
            recordId: initialRec.recordId,
            amount: m('100.00', 'USD'),
            operateDate: DateTime(2026, 11, 15, 10, 0).millisecondsSinceEpoch,
          ),
          throwsA(isA<Failure>()),
        );

        // Widen endDate to Nov 30 and settle with 80 USD refund + 20 USD deduction (144.00 CNY)
        await debtService.updateDebt(
          commandId: cmd(),
          debtId: depId,
          name: '设备美元押金',
          startDate: startAfternoon,
          endDate: DateTime(2026, 11, 30).millisecondsSinceEpoch,
          countedInNetWorth: false,
        );
        final tSettle = DateTime(2026, 11, 20, 16, 0).millisecondsSinceEpoch;
        final dedId = await debtService.settleDeposit(
          commandId: cmd(),
          debtId: depId,
          refundPrincipal: m('80.00', 'USD'),
          operateDate: tSettle,
          bookId: 1,
          fundingAssetId: bank,
          fundingRefundAmount: m('576.00'),
          recordDiffAsExpense: true,
          expenseCategoryId: expCat.id,
          remark: '外壳划痕扣损',
        );
        // Bank: 10000 - 720 + 576 = 9856.00
        expect((await assetRow(bank)).balanceMinor, BigInt.from(985600));

        // 2. Settled deposit blocks principal amount drift and principal record deletion,
        //    while allowing date-time & remark edits on existing principal records.
        await expectLater(
          debtService.updateDebtRecord(
            commandId: cmd(),
            recordId: initialRec.recordId,
            amount: m('120.00', 'USD'),
            operateDate: startAfternoon,
          ),
          throwsA(isA<Failure>()),
        );
        await expectLater(
          debtService.deleteDebtRecord(
            commandId: cmd(),
            recordId: initialRec.recordId,
          ),
          throwsA(isA<Failure>()),
        );
        // LedgerService.deleteRecord, BatchRecordService.batchDelete, and CsvExcelService.undoBatch
        // ALSO strictly block deleting principal records of a deduction-settled deposit!
        await expectLater(
          ledger.deleteRecord(commandId: cmd(), recordId: initialRec.recordId),
          throwsA(isA<Failure>()),
        );
        await expectLater(
          BatchRecordService(
            db,
          ).batchDelete(commandId: cmd(), recordIds: [initialRec.recordId]),
          throwsA(isA<Failure>()),
        );
        final principalBatchId = await db
            .into(db.importPlatforms)
            .insert(
              ImportPlatformsCompanion.insert(
                platform: 'test-principal-lock-batch.csv',
                importTime: tSettle,
                importRecordCount: 1,
                importCategoryCount: 0,
              ),
            );
        await (db.update(db.records)
              ..where((t) => t.recordId.equals(initialRec.recordId)))
            .write(RecordsCompanion(platformId: Value(principalBatchId)));
        await expectLater(
          CsvExcelService(
            db,
          ).undoBatch(commandId: cmd(), batchId: principalBatchId),
          throwsA(isA<Failure>()),
        );
        await (db.update(db.records)
              ..where((t) => t.recordId.equals(initialRec.recordId)))
            .write(const RecordsCompanion(platformId: Value(noRef)));
        await (db.delete(
          db.importPlatforms,
        )..where((t) => t.id.equals(principalBatchId))).go();
        await debtService.updateDebtRecord(
          commandId: cmd(),
          recordId: initialRec.recordId,
          amount: m('100.00', 'USD'),
          operateDate: DateTime(2026, 11, 12, 15, 10).millisecondsSinceEpoch,
          remark: '修正交押金时间',
        );

        // 3. Deposit deduction bill (`dedId`) blocks account attachment (single & batch),
        //    blocks non-expense/reimbursable types, blocks discounts, and blocks amount drift.
        await expectLater(
          ledger.saveRecord(
            commandId: cmd(),
            recordId: dedId,
            draft: RecordDraft(
              bookId: 1,
              type: RecordType.expense,
              money: m('144.00'),
              recordTime: tSettle,
              categoryId: expCat.id,
              assetId: bank,
              remark: '试图绑定银行卡重复扣款',
            ),
          ),
          throwsA(isA<Failure>()),
        );
        await expectLater(
          BatchRecordService(db).batchEdit(
            commandId: cmd(),
            recordIds: [dedId],
            patch: BatchEditPatch(targetAssetId: bank),
          ),
          throwsA(isA<Failure>()),
        );
        await expectLater(
          ledger.saveRecord(
            commandId: cmd(),
            recordId: dedId,
            draft: RecordDraft(
              bookId: 1,
              type: RecordType.expense,
              money: m('200.00'),
              recordTime: tSettle,
              categoryId: expCat.id,
              assetId: noRef,
            ),
          ),
          throwsA(isA<Failure>()),
        );
        // Stripping FX `extra.currency` (`USD -> CNY` with same 144.00 CNY booked minor)
        // on a USD deposit deduction bill is rejected instead of silently swallowed!
        await expectLater(
          ledger.saveRecord(
            commandId: cmd(),
            recordId: dedId,
            draft: RecordDraft(
              bookId: 1,
              type: RecordType.expense,
              money: m('144.00'),
              recordTime: tSettle,
              categoryId: expCat.id,
              assetId: noRef,
            ),
          ),
          throwsA(isA<Failure>()),
        );

        // Live USD rate changes to 7.05; switching deduction bill expense -> reimbursable
        // with assetId = noRef preserves historical 20.00 USD / 144.00 CNY FX snapshot!
        await currencyService.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.05',
        );
        final dedBefore = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(dedId))).getSingle();
        await ledger.saveRecord(
          commandId: cmd(),
          recordId: dedId,
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.reimbursable,
            money: m('144.00'),
            recordTime: tSettle,
            categoryId: expCat.id,
            assetId: noRef,
            fromAssetId: noRef,
            remark: '转公司报销扣损',
            extra: RecordExtra.parse(dedBefore.extraInfo),
          ),
        );
        final dedAfter = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(dedId))).getSingle();
        expect(dedAfter.type, RecordType.reimbursable);
        expect(dedAfter.moneyMinor, BigInt.from(14400));
        expect(
          RecordExtra.parse(dedAfter.extraInfo).currency?.sourceGross,
          BigInt.from(2000),
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(985600));

        // 4. CsvExcelService.undoBatch containing `dedId` strips `loan_info.{ded_rid, ded_m}`
        final importBatchId = await db
            .into(db.importPlatforms)
            .insert(
              ImportPlatformsCompanion.insert(
                platform: 'test-ded-batch.csv',
                importTime: tSettle,
                importRecordCount: 1,
                importCategoryCount: 0,
              ),
            );
        await (db.update(db.records)..where((t) => t.recordId.equals(dedId)))
            .write(RecordsCompanion(platformId: Value(importBatchId)));
        await CsvExcelService(
          db,
        ).undoBatch(commandId: cmd(), batchId: importBatchId);
        final strippedInfo = LoanInfo.parse((await assetRow(depId)).loanInfo);
        expect(strippedInfo.deductionRecordId, isNull);
        expect(strippedInfo.deductionMinor, isNull);
        await assertZeroHealthIssues();

        // 5. DataHealthService detects & repairs dangling `ded_rid` and flags invalid `sub_type=100` deposit
        final danglingInfo = strippedInfo.copyWith(
          deductionRecordId: 'ghost-ded-rec',
          deductionMinor: BigInt.from(2000),
        );
        await (db.update(db.assets)..where((t) => t.id.equals(depId))).write(
          AssetsCompanion(loanInfo: Value(danglingInfo.encode())),
        );
        final healthSvc = DataHealthService(db);
        final report1 = await healthSvc.checkHealth();
        expect(
          report1.issues.any(
            (i) =>
                i.kind == DataHealthIssueKind.brokenRelationLink &&
                i.assetId == depId &&
                i.repairable,
          ),
          isTrue,
        );
        final repairRes = await healthSvc.repairDataHealth(commandId: cmd());
        expect(repairRes.repairedDebtCount, 1);
        final healedInfo = LoanInfo.parse((await assetRow(depId)).loanInfo);
        expect(healedInfo.deductionRecordId, isNull);
        expect(healedInfo.deductionMinor, isNull);
        expect((await healthSvc.checkHealth()).isHealthy, isTrue);

        // 5b. DataHealthService flags settled deposit `ded_m != remainingPrincipalMinor` drift
        //     and corrupted account-attached `ded_rid`!
        const corruptDedId = 'corrupt-ded-rec';
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: corruptDedId,
                type: RecordType.expense,
                moneyMinor: BigInt.from(14400),
                recordTime: tSettle,
                recordCatId: Value(expCat.id),
                assetId: Value(bank),
                accountBookId: 1,
                createDate: Value(tSettle),
              ),
            );
        await (db.update(db.assets)..where((t) => t.id.equals(bank))).write(
          AssetsCompanion(balanceMinor: Value(BigInt.from(985600 - 14400))),
        );
        final driftedDedInfo = healedInfo.copyWith(
          deductionRecordId: corruptDedId,
          deductionMinor: BigInt.from(1500), // drifted from 2000 USD remaining!
        );
        await (db.update(db.assets)..where((t) => t.id.equals(depId))).write(
          AssetsCompanion(loanInfo: Value(driftedDedInfo.encode())),
        );
        final driftedReport = await healthSvc.checkHealth();
        expect(
          driftedReport.issues.any(
            (i) =>
                i.kind == DataHealthIssueKind.brokenRelationLink &&
                i.severity == DataHealthSeverity.error &&
                i.assetId == depId &&
                !i.repairable,
          ),
          isTrue,
        );
        expect(
          driftedReport.issues.any(
            (i) =>
                i.kind == DataHealthIssueKind.debtPrincipalDrift &&
                i.assetId == depId &&
                !i.repairable,
          ),
          isTrue,
        );

        // Corrupt a debtBorrow (`sub_type = 100`) row with `dep: true` -> DataHealth error
        await (db.update(db.assets)..where((t) => t.id.equals(depId))).write(
          const AssetsCompanion(subType: Value(AssetType.debtBorrow)),
        );
        final badDirReport = await healthSvc.checkHealth();
        expect(
          badDirReport.issues.any(
            (i) =>
                i.kind == DataHealthIssueKind.malformedJson &&
                i.severity == DataHealthSeverity.error &&
                i.assetId == depId,
          ),
          isTrue,
        );
      },
    );

    test(
      'convertDepositToExpense supports partial multi-step conversion, full forfeiture auto-settle, single-bill delete balance restoration, reopen rollback, and whole-project cascade delete',
      () async {
        final bank = await createCash('储蓄卡', '5000.00');
        final expCatId = await firstExpenseCategoryId();
        await db
            .into(db.tags)
            .insert(TagsCompanion.insert(tagId: 'tag-rent-dep', name: '租房违约'));
        const tCreate = 1700000000000;
        const tStep1 = 1701000000000;
        const tStep2 = 1702000000000;

        // 1. Pay 1000.00 deposit -> bank = 4000.00, deposit = 1000.00 (active)
        final depId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtLend,
          name: '民宿预订押金',
          principal: m('1000.00'),
          bookId: 1,
          startDate: tCreate,
          fundingAssetId: bank,
          isDeposit: true,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(400000));
        expect((await assetRow(depId)).balanceMinor, BigInt.from(100000));

        // 2. Partial conversion: 300.00 -> deposit stays active at 700.00, bank untouched at 4000.00!
        final exp1Id = await debtService.convertDepositToExpense(
          commandId: cmd(),
          debtId: depId,
          amount: m('300.00'),
          operateDate: tStep1,
          bookId: 1,
          expenseCategoryId: expCatId,
          tagIds: const ['tag-rent-dep'],
          excludeBudget: true,
        );
        expect((await assetRow(bank)).balanceMinor, BigInt.from(400000));
        final depAfter1 = await assetRow(depId);
        expect(depAfter1.status, AssetStatus.active);
        expect(depAfter1.balanceMinor, BigInt.from(70000));
        final exp1Row = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(exp1Id))).getSingle();
        expect(exp1Row.assetId, noRef);
        expect(exp1Row.moneyMinor, BigInt.from(30000));
        expect(exp1Row.remark, '民宿预订押金转为支出');
        expect(exp1Row.excludeBudget, isTrue);
        final tagLinks = await (db.select(
          db.tagRecords,
        )..where((t) => t.recordId.equals(exp1Id))).get();
        expect(tagLinks.map((t) => t.tagId), ['tag-rent-dep']);
        await assertZeroHealthIssues();

        // Guard: reducing deposit principal below 300.00 already converted is rejected!
        final initRec = await (db.select(
          db.records,
        )..where((t) => t.toAssetId.equals(depId))).getSingle();
        await expectLater(
          debtService.updateDebtRecord(
            commandId: cmd(),
            recordId: initRec.recordId,
            amount: m('200.00'),
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );

        // 3. Convert remaining 700.00 -> deposit auto-settles to 0.00, bank still 4000.00!
        final exp2Id = await debtService.convertDepositToExpense(
          commandId: cmd(),
          debtId: depId,
          amount: m('700.00'),
          operateDate: tStep2,
          bookId: 1,
          expenseCategoryId: expCatId,
          excludeExIn: true,
          remark: '逾期违约不退',
        );
        final depAfter2 = await assetRow(depId);
        expect(depAfter2.status, AssetStatus.settled);
        expect(depAfter2.balanceMinor, BigInt.zero);
        expect((await assetRow(bank)).balanceMinor, BigInt.from(400000));
        await assertZeroHealthIssues();

        // 4. Deleting exp2Id via LedgerService.deleteRecord automatically restores deposit to active 700.00!
        await ledger.deleteRecord(commandId: cmd(), recordId: exp2Id);
        final depRestored = await assetRow(depId);
        expect(depRestored.status, AssetStatus.active);
        expect(depRestored.balanceMinor, BigInt.from(70000));
        await assertZeroHealthIssues();

        // 5. Re-convert 700.00 to settle again, then call reopenDebt -> withdraws ded_list bills & restores full 1000.00!
        await debtService.convertDepositToExpense(
          commandId: cmd(),
          debtId: depId,
          amount: m('700.00'),
          operateDate: tStep2,
          bookId: 1,
          expenseCategoryId: expCatId,
        );
        expect((await assetRow(depId)).status, AssetStatus.settled);
        await debtService.reopenDebt(commandId: cmd(), debtId: depId);
        final depReopened = await assetRow(depId);
        expect(depReopened.status, AssetStatus.active);
        expect(depReopened.balanceMinor, BigInt.from(100000));
        expect(LoanInfo.parse(depReopened.loanInfo).expenseEntries, isEmpty);
        await assertZeroHealthIssues();

        // 6. Convert 400.00 partially, then deleteDebt -> cascades expense bill and restores bank to 5000.00!
        final exp3Id = await debtService.convertDepositToExpense(
          commandId: cmd(),
          debtId: depId,
          amount: m('400.00'),
          operateDate: tStep2,
          bookId: 1,
          expenseCategoryId: expCatId,
        );
        await debtService.deleteDebt(commandId: cmd(), debtId: depId);
        expect((await assetRow(bank)).balanceMinor, BigInt.from(500000));
        final exp3Left = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(exp3Id))).getSingleOrNull();
        expect(exp3Left, isNull);
        await assertZeroHealthIssues();
      },
    );

    test(
      'mixed ded_list + settleDeposit partial bill delete reopens cleanly, saveRecord/batchEdit syncs ded_list.t, and DataHealth flags tampered ded_list drift',
      () async {
        final bank = await createCash('平安储蓄卡', '8000.00');
        final expCatId = await firstExpenseCategoryId();
        final tStart = DateTime(2026, 9, 1, 9, 0).millisecondsSinceEpoch;
        final tConv1 = DateTime(2026, 9, 10, 14, 0).millisecondsSinceEpoch;
        final tSettle = DateTime(2026, 9, 25, 16, 0).millisecondsSinceEpoch;

        final depId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtLend,
          name: '商铺押金',
          principal: m('1000.00'),
          bookId: 1,
          startDate: tStart,
          fundingAssetId: bank,
          isDeposit: true,
        );

        // 1. Convert 300.00 via ded_list -> remaining 700.00
        final r1Id = await debtService.convertDepositToExpense(
          commandId: cmd(),
          debtId: depId,
          amount: m('300.00'),
          operateDate: tConv1,
          bookId: 1,
          expenseCategoryId: expCatId,
        );

        // 2. Edit r1's timestamp via LedgerService.saveRecord and via BatchRecordService.batchEdit:
        //    verify `loan_info.ded_list[0].t` syncs in both paths!
        final r1Row = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(r1Id))).getSingle();
        final tEdited = DateTime(2026, 8, 20, 11, 30).millisecondsSinceEpoch;
        await ledger.saveRecord(
          commandId: cmd(),
          recordId: r1Id,
          draft: RecordDraft(
            type: r1Row.type,
            subType: r1Row.subType,
            money: m('300.00'),
            bookId: r1Row.accountBookId,
            recordTime: tEdited,
            categoryId: r1Row.recordCatId,
            assetId: noRef,
            remark: r1Row.remark,
          ),
        );
        expect(
          LoanInfo.parse(
            (await assetRow(depId)).loanInfo,
          ).expenseEntries.single.timeMs,
          tEdited,
        );

        final batchSvc = BatchRecordService(db);
        await batchSvc.batchEdit(
          commandId: cmd(),
          recordIds: [r1Id],
          patch: BatchEditPatch(shiftToDate: DateTime(2026, 9, 5)),
        );
        final r1Shifted = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(r1Id))).getSingle();
        expect(
          LoanInfo.parse(
            (await assetRow(depId)).loanInfo,
          ).expenseEntries.single.timeMs,
          r1Shifted.recordTime,
        );
        await assertZeroHealthIssues();

        // 3. Settle remaining 700.00 via settleDeposit (refund 300.00 + diff 400.00 -> ded_rid)
        final r2Id = await debtService.settleDeposit(
          commandId: cmd(),
          debtId: depId,
          refundPrincipal: m('300.00'),
          operateDate: tSettle,
          bookId: 1,
          fundingAssetId: bank,
          recordDiffAsExpense: true,
          expenseCategoryId: expCatId,
        );
        expect((await assetRow(depId)).status, AssetStatus.settled);
        await assertZeroHealthIssues();

        // 4. Delete r1 (300.00 partial ded_list bill) -> promotes r2 (400.00) to ded_list,
        //    reopens deposit with 300.00 pending balance, and keeps 0 DataHealth issues!
        await ledger.deleteRecord(commandId: cmd(), recordId: r1Id);
        final depAfterR1Del = await assetRow(depId);
        expect(depAfterR1Del.status, AssetStatus.active);
        expect(depAfterR1Del.balanceMinor, BigInt.from(30000));
        final infoAfterR1Del = LoanInfo.parse(depAfterR1Del.loanInfo);
        expect(infoAfterR1Del.manualSettled, isFalse);
        expect(infoAfterR1Del.deductionRecordId, isNull);
        expect(infoAfterR1Del.expenseEntries.single.recordId, r2Id);
        expect(
          infoAfterR1Del.expenseEntries.single.amountMinor,
          BigInt.from(40000),
        );
        await assertZeroHealthIssues();

        // 5. Tamper r2's money_minor in SQLite -> DataHealthService flags ded_list amount drift!
        await (db.update(db.records)..where((t) => t.recordId.equals(r2Id)))
            .write(RecordsCompanion(moneyMinor: Value(BigInt.from(12345))));
        final driftReport = await DataHealthService(db).checkHealth();
        expect(
          driftReport.issues.any(
            (i) => i.title.contains('转支出金额与账单不一致') && i.recordId == r2Id,
          ),
          isTrue,
        );
      },
    );

    test(
      'saveRecord blocks booked CNY amount tampering on FX/CNY deposit deduction bills, DataHealth safely repairs dangling ded_list with surviving ded_rid, and disabled USD + undoBatch over-settle guards hold',
      () async {
        final bank = await createCash('综合审计储蓄卡', '20000.00');
        final expCatId = await firstExpenseCategoryId();
        final tStart = DateTime(2026, 7, 1, 9, 0).millisecondsSinceEpoch;
        final tConv1 = DateTime(2026, 8, 1, 10, 0).millisecondsSinceEpoch;
        final tBackdatedOct = DateTime(
          2026,
          10,
          15,
          14,
          0,
        ).millisecondsSinceEpoch;

        // --- A. FX deposit deduction bill booked money_minor lock & disabled-USD batchDelete/undoBatch ---
        await currencyService.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '8.00',
        );
        final usdDepId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtLend,
          name: '海外机房押金',
          principal: m('100.00', 'USD'),
          currency: 'USD',
          bookId: 1,
          startDate: tStart,
          fundingAssetId: bank,
          fundingAmount: m('800.00'),
          isDeposit: true,
        );
        final fxDed1 = await debtService.convertDepositToExpense(
          commandId: cmd(),
          debtId: usdDepId,
          amount: m('30.00', 'USD'),
          operateDate: tConv1,
          bookId: 1,
          expenseCategoryId: expCatId,
        );
        final fxDed1Row = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(fxDed1))).getSingle();
        expect(
          fxDed1Row.moneyMinor,
          BigInt.from(24000),
        ); // 30 USD * 8 = 240 CNY

        // Change USD rate to 7.10: attempting to alter booked CNY moneyMinor (240 -> 500 or 213)
        // while keeping sourceCode='USD' & sourceGross=3000 MUST be rejected!
        await currencyService.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.10',
        );
        await expectLater(
          ledger.saveRecord(
            commandId: cmd(),
            recordId: fxDed1,
            draft: RecordDraft(
              type: RecordType.expense,
              money: m('500.00'),
              bookId: 1,
              recordTime: fxDed1Row.recordTime,
              categoryId: expCatId,
              assetId: noRef,
              remark: '篡改折算金额',
              extra: RecordExtra()
                ..currency = CurrencySnapshot(
                  sourceCode: 'USD',
                  sourceGross: BigInt.from(3000),
                  assetCode: 'CNY',
                  assetNet: BigInt.from(50000),
                ),
            ),
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );

        // Settle remaining 70.00 USD (refund 50.00 USD + ded_rid 20.00 USD) at the new 7.10 rate,
        // THEN disable USD (`enable = false`), switch fxDed1 `expense -> reimbursable` (keeping 240.00 CNY),
        // and delete fxDed1 via BatchRecordService.batchDelete while USD is disabled!
        final fxDed2 = await debtService.settleDeposit(
          commandId: cmd(),
          debtId: usdDepId,
          refundPrincipal: m('50.00', 'USD'),
          operateDate: tBackdatedOct,
          bookId: 1,
          fundingAssetId: bank,
          fundingRefundAmount: m('355.00'),
          recordDiffAsExpense: true,
          expenseCategoryId: expCatId,
        );
        expect((await assetRow(usdDepId)).status, AssetStatus.settled);

        await (db.update(db.currencies)..where((c) => c.code.equals('USD')))
            .write(const CurrenciesCompanion(enable: Value(false)));
        await ledger.saveRecord(
          commandId: cmd(),
          recordId: fxDed1,
          draft: RecordDraft(
            type: RecordType.reimbursable,
            subType: RecordDirection.expense,
            money: m('240.00'),
            bookId: 1,
            recordTime: fxDed1Row.recordTime,
            categoryId: expCatId,
            assetId: noRef,
            remark: '禁用外币后改报销垫付',
            extra: RecordExtra.parse(fxDed1Row.extraInfo),
          ),
        );

        await BatchRecordService(
          db,
        ).batchDelete(commandId: cmd(), recordIds: [fxDed1]);
        final usdDepReopened = await assetRow(usdDepId);
        expect(usdDepReopened.status, AssetStatus.active);
        expect(
          usdDepReopened.balanceMinor,
          BigInt.from(3000),
        ); // 30.00 USD restored!
        final usdInfoReopened = LoanInfo.parse(usdDepReopened.loanInfo);
        expect(usdInfoReopened.manualSettled, isFalse);
        expect(usdInfoReopened.deductionRecordId, isNull);
        expect(usdInfoReopened.expenseEntries.single.recordId, fxDed2);
        expect(
          usdInfoReopened.expenseEntries.single.amountMinor,
          BigInt.from(2000),
        );
        expect(usdInfoReopened.expenseEntries.single.timeMs, tBackdatedOct);
        await assertZeroHealthIssues();

        // --- B. DataHealthService.repairDataHealth on mixed ded_list + settleDeposit with dangling ded_list ---
        final cnyDepId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtLend,
          name: '写字楼租赁押金',
          principal: m('1000.00'),
          bookId: 1,
          startDate: tStart,
          fundingAssetId: bank,
          isDeposit: true,
        );
        final cnyDed1 = await debtService.convertDepositToExpense(
          commandId: cmd(),
          debtId: cnyDepId,
          amount: m('300.00'),
          operateDate: tConv1,
          bookId: 1,
          expenseCategoryId: expCatId,
        );
        final cnyDed2 = await debtService.settleDeposit(
          commandId: cmd(),
          debtId: cnyDepId,
          refundPrincipal: m('500.00'),
          operateDate: tBackdatedOct,
          bookId: 1,
          fundingAssetId: bank,
          recordDiffAsExpense: true,
          expenseCategoryId: expCatId,
        );

        // Directly delete cnyDed1 row from SQLite to simulate a dangling ded_list entry while ded_rid (cnyDed2) survives:
        await (db.delete(
          db.records,
        )..where((t) => t.recordId.equals(cnyDed1))).go();

        final preRepairHealth = await DataHealthService(db).checkHealth();
        expect(
          preRepairHealth.issues.any(
            (i) => i.title.contains('转支出账单断链') && i.repairable,
          ),
          isTrue,
        );
        expect(
          preRepairHealth.issues.any((i) => i.title.contains('扣损金额与未退本金不一致')),
          isFalse,
        );

        final repairRes = await DataHealthService(
          db,
        ).repairDataHealth(commandId: cmd());
        expect(repairRes.remainingManualIssueCount, 0);
        final repairedCnyDep = await assetRow(cnyDepId);
        expect(repairedCnyDep.status, AssetStatus.active);
        expect(repairedCnyDep.balanceMinor, BigInt.from(30000));
        final repairedCnyInfo = LoanInfo.parse(repairedCnyDep.loanInfo);
        expect(repairedCnyInfo.manualSettled, isFalse);
        expect(repairedCnyInfo.deductionRecordId, isNull);
        expect(repairedCnyInfo.expenseEntries.single.recordId, cnyDed2);
        expect(repairedCnyInfo.expenseEntries.single.timeMs, tBackdatedOct);
        await assertZeroHealthIssues();

        // --- C. CsvExcelService.undoBatch rejects over-settling an active deposit with ded_list ---
        final csvDepId = await debtService.createDebt(
          commandId: cmd(),
          subType: AssetType.debtLend,
          name: '会展展位押金',
          principal: m('500.00'),
          bookId: 1,
          startDate: tStart,
          fundingAssetId: bank,
          isDeposit: true,
        );
        final appendedRecId = await debtService.addPrincipal(
          commandId: cmd(),
          debtId: csvDepId,
          amount: m('500.00'),
          operateDate: tConv1,
          bookId: 1,
          fundingAssetId: bank,
        );
        final histBatchId = await db
            .into(db.importPlatforms)
            .insert(
              ImportPlatformsCompanion.insert(
                platform: '迁移导入批次',
                importRecordCount: 1,
                importCategoryCount: 0,
                importTime: tConv1,
              ),
            );
        await (db.update(db.records)
              ..where((t) => t.recordId.equals(appendedRecId)))
            .write(RecordsCompanion(platformId: Value(histBatchId)));
        expect((await assetRow(csvDepId)).balanceMinor, BigInt.from(100000));

        // Convert 600.00 to expense (`ded_list = [600.00]`, active balance 400.00 > 0)
        final csvConvId = await debtService.convertDepositToExpense(
          commandId: cmd(),
          debtId: csvDepId,
          amount: m('600.00'),
          operateDate: tBackdatedOct,
          bookId: 1,
          expenseCategoryId: expCatId,
        );
        expect((await assetRow(csvDepId)).status, AssetStatus.active);
        expect((await assetRow(csvDepId)).balanceMinor, BigInt.from(40000));

        final csvSvc = CsvExcelService(db);
        // Undoing the +500.00 batch while 600.00 is converted MUST be rejected!
        await expectLater(
          csvSvc.undoBatch(commandId: cmd(), batchId: histBatchId),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.validation)
                .having(
                  (f) => f.message,
                  'message',
                  contains('累计押金不能低于已退回与已转支出之和'),
                ),
          ),
        );
        // Deleting the 600.00 conversion bill first allows undoBatch to succeed cleanly!
        await ledger.deleteRecord(commandId: cmd(), recordId: csvConvId);
        await csvSvc.undoBatch(commandId: cmd(), batchId: histBatchId);
        expect((await assetRow(csvDepId)).balanceMinor, BigInt.from(50000));
        await assertZeroHealthIssues();
      },
    );
  });
}
