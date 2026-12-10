import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/repo/search_queries.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/currency_rates.dart'
    show rateToAnchorFromPrice;

Money m(String s) => Money.parse(s);

void main() {
  late AppDatabase db;
  late LedgerService ledger;
  late SearchQueries searchQueries;
  var cmdCounter = 0;
  String cmd() => 'cmd-search-${cmdCounter++}';

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    ledger = LedgerService(db);
    searchQueries = SearchQueries(db);
  });

  tearDown(() => db.close());

  Future<int> createAccount(String name, String balance) =>
      ledger.createAsset(commandId: cmd(), name: name, initial: m(balance));

  Future<int> getCategoryId(String name) async => (await (db.select(
    db.recordCategories,
  )..where((t) => t.name.equals(name))).getSingle()).id;

  test('Search filter: book isolation', () async {
    final cash = await createAccount('现金', '1000.00');
    final food = await getCategoryId('餐饮');
    final book2 = await CatalogService(
      db,
    ).createBook(commandId: cmd(), name: '第二账本');
    final food2 =
        (await (db.select(db.recordCategories)..where(
                  (t) => t.accountBookId.equals(book2) & t.name.equals('餐饮'),
                ))
                .getSingle())
            .id;

    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: m('20.00'),
        bookId: 1,
        recordTime: 1000,
        categoryId: food,
        assetId: cash,
      ),
    );
    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: m('30.00'),
        bookId: book2,
        recordTime: 1000,
        categoryId: food2,
        assetId: cash,
      ),
    );

    final resBook1 = await searchQueries.getRecords(
      const SearchFilter(bookId: 1),
    );
    expect(resBook1, hasLength(1));
    expect(resBook1.first.moneyMinor, BigInt.from(2000));

    final resBook2 = await searchQueries.getRecords(
      SearchFilter(bookId: book2),
    );
    expect(resBook2, hasLength(1));
    expect(resBook2.first.moneyMinor, BigInt.from(3000));
  });

  test('Search filter: time range [startMs, endMs]', () async {
    final cash = await createAccount('现金', '1000.00');
    final food = await getCategoryId('餐饮');

    for (final time in [1000, 2000, 3000, 4000]) {
      await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: m('10.00'),
          bookId: 1,
          recordTime: time,
          categoryId: food,
          assetId: cash,
        ),
      );
    }

    final res = await searchQueries.getRecords(
      const SearchFilter(bookId: 1, startMs: 2000, endMs: 3000),
    );
    expect(res, hasLength(2));
    expect(res.map((r) => r.recordTime), containsAllInOrder([3000, 2000]));
  });

  test('Search filter: type (Expense / Income / Transfer)', () async {
    final cash = await createAccount('现金', '1000.00');
    final card = await createAccount('银行卡', '1000.00');
    final food = await getCategoryId('餐饮');
    final salary = await getCategoryId('工资');

    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: m('15.00'),
        bookId: 1,
        recordTime: 1000,
        categoryId: food,
        assetId: cash,
      ),
    );
    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.income,
        money: m('200.00'),
        bookId: 1,
        recordTime: 2000,
        categoryId: salary,
        assetId: card,
      ),
    );
    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.transfer,
        money: m('50.00'),
        bookId: 1,
        recordTime: 3000,
        fromAssetId: cash,
        toAssetId: card,
      ),
    );

    final expenseOnly = await searchQueries.getRecords(
      const SearchFilter(bookId: 1, type: RecordType.expense),
    );
    expect(expenseOnly, hasLength(1));
    expect(expenseOnly.first.type, RecordType.expense);

    final incomeOnly = await searchQueries.getRecords(
      const SearchFilter(bookId: 1, type: RecordType.income),
    );
    expect(incomeOnly, hasLength(1));
    expect(incomeOnly.first.type, RecordType.income);

    final transferOnly = await searchQueries.getRecords(
      const SearchFilter(bookId: 1, type: RecordType.transfer),
    );
    expect(transferOnly, hasLength(1));
    expect(transferOnly.first.type, RecordType.transfer);

    final allTypes = await searchQueries.getRecords(
      const SearchFilter(bookId: 1),
    );
    expect(allTypes, hasLength(3));
  });

  test('Search filter: categoryIds', () async {
    final cash = await createAccount('现金', '1000.00');
    final food = await getCategoryId('餐饮');
    final traffic = await getCategoryId('交通');
    final salary = await getCategoryId('工资');

    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: m('10.00'),
        bookId: 1,
        recordTime: 1000,
        categoryId: food,
        assetId: cash,
      ),
    );
    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: m('20.00'),
        bookId: 1,
        recordTime: 2000,
        categoryId: traffic,
        assetId: cash,
      ),
    );
    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.income,
        money: m('100.00'),
        bookId: 1,
        recordTime: 3000,
        categoryId: salary,
        assetId: cash,
      ),
    );

    final res = await searchQueries.getRecords(
      SearchFilter(bookId: 1, categoryIds: {food, traffic}),
    );
    expect(res, hasLength(2));
    expect(res.map((r) => r.recordCatId), containsAll([food, traffic]));
  });

  test('Search filter: assetId (asset_id, from_asset_id, to_asset_id)', () async {
    final a1 = await createAccount('账户1', '1000.00');
    final a2 = await createAccount('账户2', '1000.00');
    final a3 = await createAccount('账户3', '1000.00');
    final food = await getCategoryId('餐饮');

    // Expense from a1
    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: m('10.00'),
        bookId: 1,
        recordTime: 1000,
        categoryId: food,
        assetId: a1,
      ),
    );
    // Transfer from a1 to a2
    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.transfer,
        money: m('20.00'),
        bookId: 1,
        recordTime: 2000,
        fromAssetId: a1,
        toAssetId: a2,
      ),
    );
    // Transfer from a2 to a3
    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.transfer,
        money: m('30.00'),
        bookId: 1,
        recordTime: 3000,
        fromAssetId: a2,
        toAssetId: a3,
      ),
    );

    // Filter by a1: matches expense (assetId=a1) and transfer a1->a2 (fromAssetId=a1)
    final resA1 = await searchQueries.getRecords(
      SearchFilter(bookId: 1, assetId: a1),
    );
    expect(resA1, hasLength(2));

    // Filter by a2: matches transfer a1->a2 (toAssetId=a2) and transfer a2->a3 (fromAssetId=a2)
    final resA2 = await searchQueries.getRecords(
      SearchFilter(bookId: 1, assetId: a2),
    );
    expect(resA2, hasLength(2));

    // Filter by a3: matches transfer a2->a3 (toAssetId=a3)
    final resA3 = await searchQueries.getRecords(
      SearchFilter(bookId: 1, assetId: a3),
    );
    expect(resA3, hasLength(1));
  });

  test('Search filter: keyword with LIKE escaping (%, _, \\)', () async {
    final cash = await createAccount('现金', '1000.00');
    final food = await getCategoryId('餐饮');

    // 1. Literal % test: "50% off" vs "500 off"
    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: m('10.00'),
        bookId: 1,
        recordTime: 1000,
        categoryId: food,
        assetId: cash,
        remark: '买咖啡 50% 折扣',
      ),
    );
    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: m('10.00'),
        bookId: 1,
        recordTime: 2000,
        categoryId: food,
        assetId: cash,
        remark: '买咖啡 500 折扣',
      ),
    );

    final resPercent = await searchQueries.getRecords(
      const SearchFilter(bookId: 1, keyword: '50%'),
    );
    expect(resPercent, hasLength(1));
    expect(resPercent.first.remark, contains('50%'));

    // 2. Literal _ test: "item_1" vs "itemX1"
    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: m('10.00'),
        bookId: 1,
        recordTime: 3000,
        categoryId: food,
        assetId: cash,
        remark: 'item_1',
      ),
    );
    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: m('10.00'),
        bookId: 1,
        recordTime: 4000,
        categoryId: food,
        assetId: cash,
        remark: 'itemX1',
      ),
    );

    final resUnderscore = await searchQueries.getRecords(
      const SearchFilter(bookId: 1, keyword: 'm_1'),
    );
    expect(resUnderscore, hasLength(1));
    expect(resUnderscore.first.remark, 'item_1');

    // 3. Literal \ test: "c:\\docs"
    await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: m('10.00'),
        bookId: 1,
        recordTime: 5000,
        categoryId: food,
        assetId: cash,
        remark: r'路径 c:\docs',
      ),
    );
    final resBackslash = await searchQueries.getRecords(
      const SearchFilter(bookId: 1, keyword: r'\docs'),
    );
    expect(resBackslash, hasLength(1));
    expect(resBackslash.first.remark, contains(r'\docs'));
  });

  test('Search filter: money range [minMoneyMinor, maxMoneyMinor]', () async {
    final cash = await createAccount('现金', '1000.00');
    final food = await getCategoryId('餐饮');

    for (final amt in ['30.00', '80.00', '120.00', '200.00']) {
      await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: m(amt),
          bookId: 1,
          recordTime: 1000,
          categoryId: food,
          assetId: cash,
        ),
      );
    }

    final res = await searchQueries.getRecords(
      SearchFilter(
        bookId: 1,
        minMoneyMinor: BigInt.from(5000), // 50.00
        maxMoneyMinor: BigInt.from(15000), // 150.00
      ),
    );
    expect(res, hasLength(2));
    expect(
      res.map((r) => r.moneyMinor),
      containsAll([BigInt.from(8000), BigInt.from(12000)]),
    );
  });

  test(
    'Search filter: pagination and stable ordering (record_time, create_date, record_id DESC)',
    () async {
      final cash = await createAccount('现金', '1000.00');
      final food = await getCategoryId('餐饮');

      // Insert 10 records with same record_time but different creation order
      for (var i = 0; i < 10; i++) {
        await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: m('${i + 1}.00'),
            bookId: 1,
            recordTime: 1000,
            categoryId: food,
            assetId: cash,
            remark: 'item-$i',
          ),
        );
      }

      // Page 1: 4 items
      final page1 = await searchQueries.getRecords(
        const SearchFilter(bookId: 1, limit: 4, offset: 0),
      );
      expect(page1, hasLength(4));

      // Page 2: 4 items
      final page2 = await searchQueries.getRecords(
        const SearchFilter(bookId: 1, limit: 4, offset: 4),
      );
      expect(page2, hasLength(4));

      // Page 3: 2 items
      final page3 = await searchQueries.getRecords(
        const SearchFilter(bookId: 1, limit: 4, offset: 8),
      );
      expect(page3, hasLength(2));

      // Verify all 10 distinct records without overlap
      final allIds = [
        ...page1.map((r) => r.recordId),
        ...page2.map((r) => r.recordId),
        ...page3.map((r) => r.recordId),
      ];
      expect(allIds.toSet(), hasLength(10));
    },
  );

  test(
    'Search queries summary: aggregateIncomeExpense of matching records',
    () async {
      final cash = await createAccount('现金', '1000.00');
      final food = await getCategoryId('餐饮');
      final salary = await getCategoryId('工资');

      await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: m('40.00'),
          bookId: 1,
          recordTime: 1000,
          categoryId: food,
          assetId: cash,
        ),
      );
      await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: m('60.00'),
          bookId: 1,
          recordTime: 2000,
          categoryId: food,
          assetId: cash,
        ),
      );
      await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.income,
          money: m('300.00'),
          bookId: 1,
          recordTime: 3000,
          categoryId: salary,
          assetId: cash,
        ),
      );

      final summary = await searchQueries
          .watchSummary(const SearchFilter(bookId: 1))
          .first;
      expect(summary.expense, BigInt.from(10000)); // 100.00
      expect(summary.income, BigInt.from(30000)); // 300.00
      expect(summary.balance, BigInt.from(20000)); // 200.00
    },
  );

  test(
    'Search filter: cross-book bookIds subset, all-books (null), empty bookIds, and SearchFilter equality/copyWith',
    () async {
      final catalog = CatalogService(db);
      final cash = await createAccount('现金', '5000.00');
      final book2 = await catalog.createBook(commandId: cmd(), name: '公司账本');
      final book3 = await catalog.createBook(commandId: cmd(), name: '旅行账本');

      Future<int> foodInBook(int bId) async =>
          (await (db.select(db.recordCategories)..where(
                    (t) => t.accountBookId.equals(bId) & t.name.equals('餐饮'),
                  ))
                  .getSingle())
              .id;

      final f1 = await foodInBook(1);
      final f2 = await foodInBook(book2);
      final f3 = await foodInBook(book3);

      // Add subcategory under book2's 餐饮
      final sub2 = await catalog.createCategory(
        commandId: cmd(),
        accountBookId: book2,
        name: '商务简餐',
        type: RecordType.expense,
        parentCatId: f2,
      );

      await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: m('10.00'),
          bookId: 1,
          recordTime: 1000,
          categoryId: f1,
          assetId: cash,
          remark: 'book1-food',
        ),
      );
      await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: m('20.00'),
          bookId: book2,
          recordTime: 2000,
          categoryId: sub2,
          assetId: cash,
          remark: 'book2-subfood',
        ),
      );
      await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: m('30.00'),
          bookId: book3,
          recordTime: 3000,
          categoryId: f3,
          assetId: cash,
          remark: 'book3-food',
        ),
      );

      // All books (bookId == null && bookIds == null)
      final allRes = await searchQueries.getRecords(const SearchFilter());
      expect(allRes, hasLength(3));

      // Subset {1, book2}
      final subsetRes = await searchQueries.getRecords(
        SearchFilter(bookIds: {1, book2}),
      );
      expect(
        subsetRes.map((r) => r.remark).toList(),
        equals(['book2-subfood', 'book1-food']),
      );

      // Empty bookIds matches nothing
      final emptyRes = await searchQueries.getRecords(
        const SearchFilter(bookIds: {}),
      );
      expect(emptyRes, isEmpty);

      // Cross-book merged parent categoryIds {f1, f2} matches book1 parent AND book2 subcategory!
      final mergedCatRes = await searchQueries.getRecords(
        SearchFilter(bookIds: {1, book2}, categoryIds: {f1, f2}),
      );
      expect(
        mergedCatRes.map((r) => r.remark).toList(),
        equals(['book2-subfood', 'book1-food']),
      );

      // SearchFilter == / hashCode (order-independent) & copyWith clear flags
      final eqA = SearchFilter(bookIds: {1, book2});
      final eqB = SearchFilter(bookIds: {book2, 1});
      expect(eqA, equals(eqB));
      expect(eqA.hashCode, equals(eqB.hashCode));
      final cleared = eqA.copyWith(clearBookIds: true);
      expect(cleared.bookIds, isNull);
      expect(cleared.bookId, isNull);
    },
  );

  test(
    'SearchQueries watchSummary converts legacy foreign-account records via RateTable HALF_UP and preserves historical curr.bm',
    () async {
      await db
          .into(db.currencies)
          .insertOnConflictUpdate(
            CurrenciesCompanion.insert(
              code: 'USD',
              name: '美元',
              symbol: r'$',
              rateToAnchor: rateToAnchorFromPrice('7.20'),
              anchorCode: 'CNY',
            ),
          );

      final cnyCash = await createAccount('人民币现金', '1000.00');
      final usdCard = await ledger.createAsset(
        commandId: cmd(),
        name: '招行美元卡',
        initial: Money.parse('500.00', currency: 'USD'),
        currency: 'USD',
      );
      final food = await getCategoryId('餐饮');

      // 1. CNY expense: 28.00 CNY
      await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: m('28.00'),
          bookId: 1,
          recordTime: 1000,
          categoryId: food,
          assetId: cnyCash,
          remark: 'cny-meal',
        ),
      );

      // 2. Legacy/imported USD expense WITHOUT extra_info.curr: 10.00 USD -> 72.00 CNY via live rate 7.20
      final legacyUsdId = await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('10.00', currency: 'USD'),
          bookId: 1,
          recordTime: 2000,
          categoryId: food,
          assetId: usdCard,
          remark: 'legacy-usd',
        ),
      );
      await (db.update(db.records)
            ..where((r) => r.recordId.equals(legacyUsdId)))
          .write(const RecordsCompanion(extraInfo: Value(null)));

      // 3. Historical USD expense WITH extra_info.curr (bm = 73.50 CNY at historical 7.35)
      final snapExtra = RecordExtra()
        ..currency = CurrencySnapshot(
          sourceCode: 'USD',
          sourceGross: BigInt.from(1000),
          assetCode: 'USD',
          assetNet: BigInt.from(1000),
          baseCode: 'CNY',
          baseAmount: BigInt.from(7350),
        );
      final histUsdId = await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('10.00', currency: 'USD'),
          bookId: 1,
          recordTime: 3000,
          categoryId: food,
          assetId: usdCard,
          remark: 'hist-usd',
        ),
      );
      await (db.update(db.records)..where((r) => r.recordId.equals(histUsdId)))
          .write(RecordsCompanion(extraInfo: Value(snapExtra.encode())));

      final summary = await searchQueries
          .watchSummary(const SearchFilter(bookId: 1))
          .first;
      // 28.00 + 72.00 + 73.50 = 173.50 CNY = 17350 minor
      expect(summary.expense, BigInt.from(17350));

      // Update USD rate to 7.50 -> legacy record updates to 75.00, historical stays 73.50 => 176.50
      await (db.update(
        db.currencies,
      )..where((c) => c.code.equals('USD'))).write(
        CurrenciesCompanion(rateToAnchor: Value(rateToAnchorFromPrice('7.50'))),
      );
      final updatedSummary = await searchQueries
          .watchSummary(const SearchFilter(bookId: 1))
          .first;
      expect(updatedSummary.expense, BigInt.from(17650));
    },
  );

  test(
    'SearchQueries getAllRecordTagsMap batches tags in sort order',
    () async {
      final catalog = CatalogService(db);
      final cash = await createAccount('现金', '1000.00');
      final food = await getCategoryId('餐饮');
      final t1 = await catalog.createTag(commandId: cmd(), name: '上海出差');
      final t2 = await catalog.createTag(commandId: cmd(), name: '客户接待');

      final r1 = await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: m('50.00'),
          bookId: 1,
          recordTime: 1000,
          categoryId: food,
          assetId: cash,
          tagIds: [t1, t2],
        ),
      );

      final map = await searchQueries.watchAllRecordTagsMap().first;
      expect(map[r1]?.map((t) => t.name).toList(), equals(['上海出差', '客户接待']));
    },
  );
}
