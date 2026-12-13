import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart' show RateTable;
import 'package:tallyisle/domain/rules/currency_rates.dart'
    show rateToAnchorFromPrice;
import 'package:tallyisle/domain/rules/income_expense.dart';
import 'package:tallyisle/domain/rules/search_filter_rules.dart';

void main() {
  group('buildMergedSearchCategoryGroups', () {
    final sampleCategories = <SearchCategoryInput>[
      // Book 1 (current book)
      const SearchCategoryInput(
        id: 1,
        bookId: 1,
        name: '餐饮',
        type: RecordType.expense,
        sort: 0,
        icon: 'restaurant',
        colorFill: '#FF7043',
      ),
      const SearchCategoryInput(
        id: 2,
        bookId: 1,
        name: '午餐',
        type: RecordType.expense,
        parentCatId: 1,
        sort: 0,
        icon: 'lunch',
      ),
      const SearchCategoryInput(
        id: 3,
        bookId: 1,
        name: '交通',
        type: RecordType.expense,
        sort: 1,
        icon: 'directions_car',
        colorFill: '#42A5F5',
      ),
      const SearchCategoryInput(
        id: 4,
        bookId: 1,
        name: '隐藏分类',
        type: RecordType.expense,
        sort: 2,
        isHide: true,
      ),
      const SearchCategoryInput(
        id: 5,
        bookId: 1,
        name: '隐藏子分类',
        type: RecordType.expense,
        parentCatId: 4,
        sort: 0,
      ),
      const SearchCategoryInput(
        id: 6,
        bookId: 1,
        name: '其他',
        type: RecordType.expense,
        sort: 3,
      ),
      const SearchCategoryInput(
        id: 7,
        bookId: 1,
        name: '其他',
        type: RecordType.income,
        sort: 0,
      ),
      const SearchCategoryInput(
        id: 8,
        bookId: 1,
        name: '工资',
        type: RecordType.income,
        sort: 1,
      ),
      // Book 2 (company book)
      const SearchCategoryInput(
        id: 21,
        bookId: 2,
        name: ' 餐饮 ',
        type: RecordType.expense,
        sort: 0,
        icon: 'fastfood',
        colorFill: '#00ACC1',
      ),
      const SearchCategoryInput(
        id: 22,
        bookId: 2,
        name: '午餐',
        type: RecordType.expense,
        parentCatId: 21,
        sort: 0,
        icon: 'ramen',
      ),
      const SearchCategoryInput(
        id: 23,
        bookId: 2,
        name: '咖啡',
        type: RecordType.expense,
        parentCatId: 21,
        sort: 1,
        icon: 'coffee',
      ),
      const SearchCategoryInput(
        id: 24,
        bookId: 2,
        name: '办公',
        type: RecordType.expense,
        sort: 1,
        icon: 'work',
        colorFill: '#5C6BC0',
      ),
      const SearchCategoryInput(
        id: 25,
        bookId: 2,
        name: '奖金',
        type: RecordType.income,
        sort: 0,
      ),
    ];

    const bookNames = <int, String>{1: '日常账本', 2: '公司账本'};

    test(
      'single-book mode preserves hierarchical tree order without subtitle',
      () {
        final options = buildMergedSearchCategoryGroups(
          categories: sampleCategories,
          activeBookIds: const {1},
          bookNamesById: bookNames,
          currentBookId: 1,
          orderedBookIds: const [1, 2],
        );

        expect(
          options.map((o) => o.label).toList(),
          equals(['餐饮', '餐饮 · 午餐', '交通', '其他', '其他', '工资']),
        );
        expect(options.every((o) => o.subtitle == null), isTrue);
        // Hidden parent and its child are excluded.
        expect(options.any((o) => o.label.contains('隐藏')), isFalse);
        // Subcategory inherits parent color when its own colorFill is null.
        final lunch = options.singleWhere((o) => o.label == '餐饮 · 午餐');
        expect(lunch.colorHex, '#FF7043');
        expect(lunch.parentIconKey, 'restaurant');
        expect(lunch.categoryIds, equals({2}));
      },
    );

    test(
      'selectedType filters expense vs income, while null/transfer keeps all',
      () {
        final expenseOnly = buildMergedSearchCategoryGroups(
          categories: sampleCategories,
          activeBookIds: const {1},
          bookNamesById: bookNames,
          selectedType: RecordType.expense,
        );
        expect(expenseOnly.every((o) => o.type == RecordType.expense), isTrue);
        expect(
          expenseOnly.map((o) => o.label).toList(),
          equals(['餐饮', '餐饮 · 午餐', '交通', '其他']),
        );

        final incomeOnly = buildMergedSearchCategoryGroups(
          categories: sampleCategories,
          activeBookIds: const {1},
          bookNamesById: bookNames,
          selectedType: RecordType.income,
        );
        expect(incomeOnly.every((o) => o.type == RecordType.income), isTrue);
        expect(incomeOnly.map((o) => o.label).toList(), equals(['其他', '工资']));

        final forTransfer = buildMergedSearchCategoryGroups(
          categories: sampleCategories,
          activeBookIds: const {1},
          bookNamesById: bookNames,
          selectedType: RecordType.transfer,
        );
        expect(forTransfer.length, expenseOnly.length + incomeOnly.length);
      },
    );

    test(
      'multi-book smart merge combines same (type, parent, child), prefers currentBook visuals, and subtitles book-unique entries',
      () {
        final options = buildMergedSearchCategoryGroups(
          categories: sampleCategories,
          activeBookIds: const {1, 2},
          bookNamesById: bookNames,
          currentBookId: 1,
          orderedBookIds: const [1, 2],
        );

        // Shared parent '餐饮' merges id 1 & id 21, omits subtitle, prefers book 1 visual.
        final food = options.singleWhere((o) => o.label == '餐饮');
        expect(food.categoryIds, equals({1, 21}));
        expect(food.bookIds, equals({1, 2}));
        expect(food.subtitle, isNull);
        expect(food.iconKey, 'restaurant');
        expect(food.colorHex, '#FF7043');

        // Shared child '餐饮 · 午餐' merges id 2 & id 22, omits subtitle, prefers book 1 icon.
        final lunch = options.singleWhere((o) => o.label == '餐饮 · 午餐');
        expect(lunch.categoryIds, equals({2, 22}));
        expect(lunch.subtitle, isNull);
        expect(lunch.iconKey, 'lunch');

        // Book-2-only child '餐饮 · 咖啡' under merged parent gets subtitle '公司账本'.
        final coffee = options.singleWhere((o) => o.label == '餐饮 · 咖啡');
        expect(coffee.categoryIds, equals({23}));
        expect(coffee.subtitle, '公司账本');
        expect(coffee.iconKey, 'coffee');
        expect(coffee.colorHex, '#00ACC1');

        // Book-2-only parent '办公' gets subtitle '公司账本'.
        final office = options.singleWhere((o) => o.label == '办公');
        expect(office.categoryIds, equals({24}));
        expect(office.subtitle, '公司账本');

        // Book-1-only parent '交通' gets subtitle '日常账本'.
        final traffic = options.singleWhere((o) => o.label == '交通');
        expect(traffic.categoryIds, equals({3}));
        expect(traffic.subtitle, '日常账本');

        // Same name '其他' with expense (0) vs income (1) NEVER merge.
        final others = options.where((o) => o.label == '其他').toList();
        expect(others, hasLength(2));
        expect(
          others.map((o) => o.type).toSet(),
          equals({RecordType.expense, RecordType.income}),
        );

        // Expand selected keys returns union of all constituent IDs.
        final expanded = resolveSelectedSearchCategoryIds(options, {
          food.key,
          office.key,
        });
        expect(expanded, equals({1, 21, 24}));
      },
    );

    test(
      'multi-book visual preference falls back to earliest sorted book when currentBook is not in group',
      () {
        final options = buildMergedSearchCategoryGroups(
          categories: sampleCategories,
          activeBookIds: const {1, 2},
          bookNamesById: bookNames,
          currentBookId: 99,
          orderedBookIds: const [2, 1],
        );

        final food = options.singleWhere((o) => o.label == '餐饮');
        expect(food.iconKey, 'fastfood');
        expect(food.colorHex, '#00ACC1');
      },
    );
  });

  group('Multi-currency display & StatEntry fallback unification', () {
    final rates = RateTable.usable([
      (code: 'CNY', rateToAnchor: '1'),
      (code: 'USD', rateToAnchor: rateToAnchorFromPrice('7.20')),
      // Exact rateToAnchor = 0.4 => 1 EUR = 2.5 CNY (exact .5 for HALF_UP check)
      (code: 'EUR', rateToAnchor: '0.4'),
    ]);

    test('base currency record stays single-line with exact baseMinor', () {
      final disp = resolveRecordSearchCurrencyDisplay(
        type: RecordType.expense,
        moneyMinor: BigInt.from(2800),
        assetId: 1,
        fromAssetId: noRef,
        toAssetId: noRef,
        assetCurrenciesById: const {1: 'CNY'},
        rates: rates,
      );
      expect(disp.bookedCurrency, 'CNY');
      expect(disp.baseCode, 'CNY');
      expect(disp.baseMinor, BigInt.from(2800));
      expect(disp.showBaseEquivalent, isFalse);
    });

    test(
      'foreign record with historical extra_info.curr prefers curr.bm over live rate',
      () {
        final extra = RecordExtra()
          ..currency = CurrencySnapshot(
            sourceCode: 'USD',
            sourceGross: BigInt.from(1000),
            assetCode: 'USD',
            assetNet: BigInt.from(1000),
            baseCode: 'CNY',
            baseAmount: BigInt.from(7350), // historical 7.35, not live 7.20
          );
        final encoded = extra.encode();

        final disp = resolveRecordSearchCurrencyDisplay(
          type: RecordType.expense,
          moneyMinor: BigInt.from(1000),
          extraInfo: encoded,
          assetId: 2,
          fromAssetId: noRef,
          toAssetId: noRef,
          assetCurrenciesById: const {2: 'USD'},
          rates: rates,
        );
        expect(disp.bookedCurrency, 'USD');
        expect(disp.baseMinor, BigInt.from(7350));
        expect(disp.showBaseEquivalent, isTrue);

        final entry = statEntryWithRateFallback(
          type: RecordType.expense,
          moneyMinor: BigInt.from(1000),
          extraInfo: encoded,
          assetId: 2,
          fromAssetId: noRef,
          toAssetId: noRef,
          assetCurrenciesById: const {2: 'USD'},
          rates: rates,
        );
        final sum = aggregateIncomeExpense([entry], target: 'CNY');
        expect(sum.expense, BigInt.from(7350));
      },
    );

    test(
      'foreign expense paid from CNY card keeps single-line booked currency CNY',
      () {
        final extra = RecordExtra()
          ..currency = CurrencySnapshot(
            sourceCode: 'USD',
            sourceGross: BigInt.from(1000),
            assetCode: 'CNY',
            assetNet: BigInt.from(7200),
            baseCode: 'CNY',
            baseAmount: BigInt.from(7200),
          );
        final disp = resolveRecordSearchCurrencyDisplay(
          type: RecordType.expense,
          moneyMinor: BigInt.from(7200),
          extraInfo: extra.encode(),
          assetId: 1,
          fromAssetId: noRef,
          toAssetId: noRef,
          assetCurrenciesById: const {1: 'CNY'},
          rates: rates,
        );
        expect(disp.bookedCurrency, 'CNY');
        expect(disp.baseMinor, BigInt.from(7200));
        expect(disp.showBaseEquivalent, isFalse);
      },
    );

    test(
      'legacy foreign-account record without extra_info.curr converts via RateTable HALF_UP consistently across row & summary',
      () {
        // 10.00 USD at 7.20 => 72.00 CNY (7200 minor)
        // 0.03 EUR at exact 2.5 CNY/EUR => 0.075 CNY (7.5 minor) => HALF_UP to 8 minor
        final usdDisp = resolveRecordSearchCurrencyDisplay(
          type: RecordType.expense,
          moneyMinor: BigInt.from(1000),
          extraInfo: null,
          assetId: 2,
          fromAssetId: noRef,
          toAssetId: noRef,
          assetCurrenciesById: const {2: 'USD'},
          rates: rates,
        );
        expect(usdDisp.bookedCurrency, 'USD');
        expect(usdDisp.baseMinor, BigInt.from(7200));
        expect(usdDisp.showBaseEquivalent, isTrue);

        final eurDisp = resolveRecordSearchCurrencyDisplay(
          type: RecordType.expense,
          moneyMinor: BigInt.from(3),
          extraInfo: 'not-valid-json',
          assetId: 3,
          fromAssetId: noRef,
          toAssetId: noRef,
          assetCurrenciesById: const {3: 'EUR'},
          rates: rates,
        );
        expect(eurDisp.bookedCurrency, 'EUR');
        expect(eurDisp.baseMinor, BigInt.from(8));
        expect(eurDisp.showBaseEquivalent, isTrue);

        final summary = aggregateIncomeExpense([
          statEntryWithRateFallback(
            type: RecordType.expense,
            moneyMinor: BigInt.from(1000),
            extraInfo: null,
            assetId: 2,
            fromAssetId: noRef,
            toAssetId: noRef,
            assetCurrenciesById: const {2: 'USD'},
            rates: rates,
          ),
          statEntryWithRateFallback(
            type: RecordType.expense,
            moneyMinor: BigInt.from(3),
            extraInfo: 'not-valid-json',
            assetId: 3,
            fromAssetId: noRef,
            toAssetId: noRef,
            assetCurrenciesById: const {3: 'EUR'},
            rates: rates,
          ),
          statEntryWithRateFallback(
            type: RecordType.expense,
            moneyMinor: BigInt.from(2800),
            extraInfo: null,
            assetId: 1,
            fromAssetId: noRef,
            toAssetId: noRef,
            assetCurrenciesById: const {1: 'CNY'},
            rates: rates,
          ),
        ], target: 'CNY');
        expect(summary.expense, BigInt.from(7200 + 8 + 2800)); // 100.08 CNY
      },
    );

    test(
      'legacy foreign-currency balance-adjust record (fromAssetId == -1, assetId > 0) resolves primary asset & USD rate fallback',
      () {
        expect(
          resolveRecordPrimaryAssetId(
            type: RecordType.balanceAdjust,
            assetId: 2,
            fromAssetId: noRef,
            toAssetId: noRef,
          ),
          2,
        );
        expect(
          resolveRecordPrimaryAssetId(
            type: RecordType.balanceAdjust,
            assetId: noRef,
            fromAssetId: 2,
            toAssetId: noRef,
          ),
          2,
        );

        final legacyAdjustDisp = resolveRecordSearchCurrencyDisplay(
          type: RecordType.balanceAdjust,
          moneyMinor: BigInt.from(-1000),
          extraInfo: null,
          assetId: 2,
          fromAssetId: noRef,
          toAssetId: noRef,
          assetCurrenciesById: const {2: 'USD'},
          rates: rates,
        );
        expect(legacyAdjustDisp.bookedCurrency, 'USD');
        expect(legacyAdjustDisp.baseMinor, BigInt.from(7200));
        expect(legacyAdjustDisp.showBaseEquivalent, isTrue);
      },
    );

    test(
      'legacy debt records without extra_info.curr resolve funding account currency (toAssetId for borrowIn/collect/income-interest, fromAssetId for lendOut/repay/expense-interest, debt fallback when accountless)',
      () {
        // Asset 10 = CNY debt, Asset 20 = USD funding account, Asset 30 = USD debt
        const assetCurrs = <int, String?>{10: 'CNY', 20: 'USD', 30: 'USD'};

        // borrowIn (5): fromAssetId = debt (10 CNY), toAssetId = funding (20 USD) -> funding 20 (USD)
        expect(
          resolveRecordPrimaryAssetId(
            type: RecordType.borrowIn,
            assetId: noRef,
            fromAssetId: 10,
            toAssetId: 20,
          ),
          20,
        );
        final borrowDisp = resolveRecordSearchCurrencyDisplay(
          type: RecordType.borrowIn,
          moneyMinor: BigInt.from(1000), // 10.00 USD
          extraInfo: null,
          assetId: noRef,
          fromAssetId: 10,
          toAssetId: 20,
          assetCurrenciesById: assetCurrs,
          rates: rates,
        );
        expect(borrowDisp.bookedCurrency, 'USD');
        expect(borrowDisp.baseMinor, BigInt.from(7200));

        // collect (8): fromAssetId = debt (10 CNY), toAssetId = funding (20 USD) -> funding 20 (USD)
        expect(
          resolveRecordPrimaryAssetId(
            type: RecordType.collect,
            assetId: noRef,
            fromAssetId: 10,
            toAssetId: 20,
          ),
          20,
        );

        // lendOut (6) & repay (7): fromAssetId = funding (20 USD), toAssetId = debt (10 CNY) -> funding 20 (USD)
        expect(
          resolveRecordPrimaryAssetId(
            type: RecordType.lendOut,
            assetId: noRef,
            fromAssetId: 20,
            toAssetId: 10,
          ),
          20,
        );
        expect(
          resolveRecordPrimaryAssetId(
            type: RecordType.repay,
            assetId: noRef,
            fromAssetId: 20,
            toAssetId: 10,
          ),
          20,
        );

        // debtInterest (10) income (subType == 1): fromAssetId = debt (10 CNY), toAssetId = funding (20 USD) -> 20 (USD)
        expect(
          resolveRecordPrimaryAssetId(
            type: RecordType.debtInterest,
            subType: RecordDirection.income,
            assetId: noRef,
            fromAssetId: 10,
            toAssetId: 20,
          ),
          20,
        );
        final incomeInterestEntry = statEntryWithRateFallback(
          type: RecordType.debtInterest,
          subType: RecordDirection.income,
          moneyMinor: BigInt.from(1000), // 10.00 USD
          extraInfo: null,
          assetId: noRef,
          fromAssetId: 10,
          toAssetId: 20,
          assetCurrenciesById: assetCurrs,
          rates: rates,
        );
        expect(incomeInterestEntry.currency?.baseAmount, BigInt.from(7200));

        // Accountless debtInterest (10) expense (subType == 0): fromAssetId = -1, toAssetId = USD debt (30) -> 30 (USD)
        expect(
          resolveRecordPrimaryAssetId(
            type: RecordType.debtInterest,
            subType: RecordDirection.expense,
            assetId: noRef,
            fromAssetId: noRef,
            toAssetId: 30,
          ),
          30,
        );
        final accountlessExpInterest = statEntryWithRateFallback(
          type: RecordType.debtInterest,
          subType: RecordDirection.expense,
          moneyMinor: BigInt.from(500), // 5.00 USD
          extraInfo: null,
          assetId: noRef,
          fromAssetId: noRef,
          toAssetId: 30,
          assetCurrenciesById: assetCurrs,
          rates: rates,
        );
        expect(accountlessExpInterest.currency?.baseAmount, BigInt.from(3600));

        // Legacy single-column debt records (`fromAssetId == -1, toAssetId == -1, assetId == 30`)
        // fall back to `assetId` across all 5 debt record types.
        for (final (t, sub) in const <(int, int)>[
          (RecordType.borrowIn, RecordDirection.none),
          (RecordType.collect, RecordDirection.none),
          (RecordType.lendOut, RecordDirection.none),
          (RecordType.repay, RecordDirection.none),
          (RecordType.debtInterest, RecordDirection.expense),
          (RecordType.debtInterest, RecordDirection.income),
        ]) {
          expect(
            resolveRecordPrimaryAssetId(
              type: t,
              subType: sub,
              assetId: 30,
              fromAssetId: noRef,
              toAssetId: noRef,
            ),
            30,
          );
          final disp = resolveRecordSearchCurrencyDisplay(
            type: t,
            subType: sub,
            moneyMinor: BigInt.from(1000),
            extraInfo: null,
            assetId: 30,
            fromAssetId: noRef,
            toAssetId: noRef,
            assetCurrenciesById: assetCurrs,
            rates: rates,
          );
          expect(disp.bookedCurrency, 'USD');
          expect(disp.baseMinor, BigInt.from(7200));
        }
      },
    );

    test('base currency code and symbol resolution', () {
      const rows = <SearchCurrencyMeta>[
        (code: 'USD', symbol: r'$', anchorCode: 'USD'),
        (code: 'EUR', symbol: '€', anchorCode: 'USD'),
      ];
      final base = resolveSearchBaseCurrencyCode(rows);
      expect(base, 'USD');
      expect(resolveSearchBaseCurrencySymbol(rows, base), r'$');
      expect(resolveSearchBaseCurrencyCode(const []), 'CNY');
      expect(resolveSearchBaseCurrencySymbol(const [], 'CNY'), '¥');
    });
  });
}
