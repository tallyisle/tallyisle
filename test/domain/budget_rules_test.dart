import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart' show RateTable;
import 'package:tallyisle/domain/rules/billing_period.dart';
import 'package:tallyisle/domain/rules/budget_rules.dart';
import 'package:tallyisle/domain/rules/income_expense.dart';

void main() {
  BigInt y(num yuan) => BigInt.from((yuan * 100).round());

  BudgetRecordInput bill(
    String id,
    int catId,
    int type,
    num yuan, {
    int sub = -1,
    RecordRelations? rel,
    bool excludeBudget = false,
    bool excludeExIn = false,
  }) => BudgetRecordInput(
    recordId: id,
    recordCatId: catId,
    entry: StatEntry(
      type: type,
      subType: sub,
      moneyMinor: y(yuan),
      relations: rel,
      excludeBudget: excludeBudget,
      excludeExIn: excludeExIn,
    ),
  );

  RecordRelations refunds(List<num> amounts) =>
      RecordRelations()
        ..refunds = BillLinks(
          children: [
            for (final (i, a) in amounts.indexed)
              LinkedBill(billId: 'ref_$i', amount: y(a)),
          ],
        );

  RecordRelations reimbursed(List<num> amounts) =>
      RecordRelations()
        ..reimbursements = BillLinks(
          children: [
            for (final (i, a) in amounts.indexed)
              LinkedBill(billId: 'rmb_$i', amount: y(a)),
          ],
        );

  final cat100 = const BudgetCategoryNode(
    id: 100,
    name: '餐饮',
    type: 0,
    parentCatId: -1,
  );
  final cat101 = const BudgetCategoryNode(
    id: 101,
    name: '正餐',
    type: 0,
    parentCatId: 100,
  );
  final cat102 = const BudgetCategoryNode(
    id: 102,
    name: '咖啡',
    type: 0,
    parentCatId: 100,
  );
  // cat 103 is deleted, not in activeCategories
  final cat200 = const BudgetCategoryNode(
    id: 200,
    name: '数码',
    type: 0,
    parentCatId: -1,
  );
  final cat300 = const BudgetCategoryNode(
    id: 300,
    name: '办公报销',
    type: 0,
    parentCatId: -1,
  );
  final cat400 = const BudgetCategoryNode(
    id: 400,
    name: '工资储蓄',
    type: 1,
    parentCatId: -1,
  );

  final activeCategories = [cat100, cat101, cat102, cat200, cat300, cat400];

  group('Budget Golden Vectors (docs/modules/budget.md §4)', () {
    // 23 bills from docs/modules/budget.md §4 Scenario A
    final r01 = bill('R01', 101, RecordType.expense, 100);
    final r02 = bill('R02', 101, RecordType.expense, 100, excludeBudget: true);
    final r03 = bill('R03', 101, RecordType.expense, 100, excludeExIn: true);
    final r04 = bill('R04', 102, RecordType.expense, 200, rel: refunds([60]));
    final r05 = bill(
      'R05',
      102,
      RecordType.expense,
      -60,
      rel: RecordRelations()..refunds = const BillLinks(originId: 'R04'),
    );
    final r06 = bill('R06', 100, RecordType.expense, 80, rel: refunds([80]));
    final r07 = bill('R07', 100, RecordType.expense, 50, rel: refunds([80]));
    final r08 = bill('R08', 100, RecordType.expense, -25);
    final r09 = bill('R09', 200, RecordType.expense, 40);
    final r09b = bill('R09B', 103, RecordType.expense, 30);
    final r10 = bill('R10', 300, RecordType.reimbursable, 120);
    final r11 = bill(
      'R11',
      300,
      RecordType.reimbursable,
      90,
      rel: reimbursed([90]),
    );
    final r12 = bill(
      'R12',
      300,
      RecordType.reimbursable,
      150,
      rel: reimbursed([100]),
    );
    final r13 = bill(
      'R13',
      300,
      RecordType.reimbursable,
      100,
      rel: reimbursed([130]),
    );
    final r14 = bill('R14', 300, RecordType.reimburseReceipt, 320);
    final r15Skipped = bill('R15', 300, RecordType.advanceIncome, 70, sub: -1);
    final r16 = bill('R16', 300, RecordType.fee, 5, sub: 0);
    final r20 = bill('R20', 100, RecordType.expense, 88, excludeBudget: true);
    final r22 = bill('R22', 400, RecordType.income, 500);

    final smallLedgerRecords = [
      r01,
      r02,
      r03,
      r04,
      r05,
      r06,
      r07,
      r08,
      r09,
      r09b,
      r10,
      r11,
      r12,
      r13,
      r14,
      r15Skipped,
      r16,
      // r17 is from other book so would not be queried in book 1
      r20,
      r22,
    ];

    test(
      'Scenario A: total budget usage 3000 yuan -> used 440, rem 2560, 9 bills',
      () {
        final usage = computeTotalBudgetUsage(
          amountMinor: y(3000),
          budgetId: 1,
          records: smallLedgerRecords,
        );

        expect(usage.rawUsedMinor, y(440));
        expect(usage.displayUsedMinor, y(440));
        expect(usage.remainingMinor, y(2560));
        expect(usage.billCount, 9);
        expect(usage.isOverspent, isFalse);
        expect(usage.matchedRecordIds, [
          'R01',
          'R03',
          'R04',
          'R06',
          'R08',
          'R09',
          'R09B',
          'R12',
          'R16',
        ]);
      },
    );

    test(
      'Scenario A: primary catering cat 100 -> used 315, rem 685, 5 bills',
      () {
        final usage = computeCategoryBudgetUsage(
          category: cat100,
          allCategories: activeCategories,
          amountMinor: y(1000),
          budgetId: 2,
          budgetType: BudgetTypeCode.expenseCategory,
          records: smallLedgerRecords,
        );

        expect(usage.rawUsedMinor, y(315));
        expect(usage.displayUsedMinor, y(315));
        expect(usage.remainingMinor, y(685));
        expect(usage.billCount, 5);
        expect(usage.matchedRecordIds, ['R01', 'R03', 'R04', 'R06', 'R08']);
        // Note: R09B (cat 103) is NOT in cat 100 because cat 103 is not in activeCategories
      },
    );

    test(
      'Scenario A: secondary meals cat 101 -> used 200, rem 400, 2 bills',
      () {
        final usage = computeCategoryBudgetUsage(
          category: cat101,
          allCategories: activeCategories,
          amountMinor: y(600),
          budgetId: 3,
          budgetType: BudgetTypeCode.expenseCategory,
          records: smallLedgerRecords,
        );

        expect(usage.rawUsedMinor, y(200));
        expect(usage.displayUsedMinor, y(200));
        expect(usage.remainingMinor, y(400));
        expect(usage.billCount, 2);
        expect(usage.matchedRecordIds, ['R01', 'R03']);
      },
    );

    test(
      'Scenario A: office reimbursement cat 300 -> used 55, rem 445, 2 bills (docs/modules/budget.md R3 fixed)',
      () {
        final usage = computeCategoryBudgetUsage(
          category: cat300,
          allCategories: activeCategories,
          amountMinor: y(500),
          budgetId: 4,
          budgetType: BudgetTypeCode.expenseCategory,
          records: smallLedgerRecords,
        );

        expect(usage.rawUsedMinor, y(55));
        expect(usage.displayUsedMinor, y(55));
        expect(usage.remainingMinor, y(445));
        expect(usage.billCount, 2);
        expect(usage.matchedRecordIds, ['R12', 'R16']);
      },
    );

    test(
      'Scenario A: saving budget cat 400 -> used(saved) 500, to save 1500, 1 bill',
      () {
        final usage = computeCategoryBudgetUsage(
          category: cat400,
          allCategories: activeCategories,
          amountMinor: y(2000),
          budgetId: 5,
          budgetType: BudgetTypeCode.savingCategory,
          records: smallLedgerRecords,
        );

        expect(usage.rawUsedMinor, y(500));
        expect(usage.displayUsedMinor, y(500));
        expect(usage.remainingMinor, y(1500));
        expect(usage.billCount, 1);
        expect(usage.matchedRecordIds, ['R22']);
      },
    );

    test(
      'docs/modules/budget.md R3: type 9 prepaid with subType=0 counts 70 towards expense budget',
      () {
        final r15Active = bill(
          'R15',
          300,
          RecordType.advanceIncome,
          70,
          sub: RecordDirection.expense,
        );
        final usage = computeTotalBudgetUsage(
          amountMinor: y(3000),
          records: [r15Active],
        );
        expect(usage.rawUsedMinor, y(70));
        expect(usage.billCount, 1);
        expect(usage.matchedRecordIds, ['R15']);
      },
    );

    test('Scenario B: negative used clamp and carryover', () {
      // Only R08 (-25 yuan)
      final usage = computeTotalBudgetUsage(
        amountMinor: y(3000),
        records: [r08],
      );

      expect(usage.rawUsedMinor, y(-25));
      expect(usage.displayUsedMinor, BigInt.zero);
      expect(usage.remainingMinor, y(3000));
      expect(usage.isOverspent, isFalse);

      // Carryover with forward == true
      final next = computeNextPeriodCarryover(
        baseAmountMinor: y(3000),
        prevAmountMinor: y(3000),
        rawPrevUsedMinor: usage.rawUsedMinor,
        forward: true,
      );
      expect(next, y(6025));

      // Without forward
      final nextNoForward = computeNextPeriodCarryover(
        baseAmountMinor: y(3000),
        prevAmountMinor: y(3000),
        rawPrevUsedMinor: usage.rawUsedMinor,
        forward: false,
      );
      expect(nextNoForward, y(3000));

      // Severe overspent fallback (nextMoney <= 0)
      final fallbackNext = computeNextPeriodCarryover(
        baseAmountMinor: y(3000),
        prevAmountMinor: y(3000),
        rawPrevUsedMinor: y(6200),
        forward: true,
      );
      expect(fallbackNext, y(3000)); // retains prevAmountMinor
    });

    test(
      'Scenario E: R7 category save automatically upscales total budget',
      () {
        // Expense categories: 1000 + 600 + 500 = 2100.
        final expenseBudgets = [y(1000), y(600), y(500)];

        // Old total is 1800 -> upscales to 2100
        expect(
          upscaledTotalBudget(
            expenseCategoryBudgets: expenseBudgets,
            currentTotalMinor: y(1800),
          ),
          y(2100),
        );

        // Old total is 3000 -> remains 3000
        expect(
          upscaledTotalBudget(
            expenseCategoryBudgets: expenseBudgets,
            currentTotalMinor: y(3000),
          ),
          y(3000),
        );

        // No current total budget -> returns 2100
        expect(
          upscaledTotalBudget(
            expenseCategoryBudgets: expenseBudgets,
            currentTotalMinor: null,
          ),
          y(2100),
        );
      },
    );

    test('3-level hint fallback resolution', () {
      final categoryMap = {for (final c in activeCategories) c.id: c};
      final usage101 = BudgetUsage(
        budgetType: 1,
        categoryId: 101,
        amountMinor: y(600),
        rawUsedMinor: y(200),
        billCount: 2,
        matchedRecordIds: const ['R01', 'R03'],
      );
      final usage100 = BudgetUsage(
        budgetType: 1,
        categoryId: 100,
        amountMinor: y(1000),
        rawUsedMinor: y(315),
        billCount: 5,
        matchedRecordIds: const ['R01', 'R03', 'R04', 'R06', 'R08'],
      );
      final usageTotal = BudgetUsage(
        budgetType: 0,
        categoryId: -1,
        amountMinor: y(3000),
        rawUsedMinor: y(440),
        billCount: 9,
        matchedRecordIds: const [],
      );

      // Level 1: Subcategory 101 has direct budget
      final hint101 = resolveRecordBudgetHint(
        selectedCatId: 101,
        categoryMap: categoryMap,
        categoryBudgets: {101: usage101, 100: usage100},
        totalBudget: usageTotal,
      );
      expect(hint101?.categoryId, 101);

      // Level 2: Subcategory 102 has no budget, falls back to parent 100
      final hint102 = resolveRecordBudgetHint(
        selectedCatId: 102,
        categoryMap: categoryMap,
        categoryBudgets: {101: usage101, 100: usage100},
        totalBudget: usageTotal,
      );
      expect(hint102?.categoryId, 100);

      // Level 3: Category 200 has no budget, parent is -1, falls back to total
      final hint200 = resolveRecordBudgetHint(
        selectedCatId: 200,
        categoryMap: categoryMap,
        categoryBudgets: {101: usage101, 100: usage100},
        totalBudget: usageTotal,
      );
      expect(hint200?.budgetType, BudgetTypeCode.total);

      // Level 4: No total budget returns null
      final hintNone = resolveRecordBudgetHint(
        selectedCatId: 200,
        categoryMap: categoryMap,
        categoryBudgets: {101: usage101, 100: usage100},
        totalBudget: null,
      );
      expect(hintNone, isNull);

      // Income category (400, type=1) without saving budget does NOT fall back to expense total budget
      final hintIncomeNoSaving = resolveRecordBudgetHint(
        selectedCatId: 400,
        categoryMap: categoryMap,
        categoryBudgets: {101: usage101, 100: usage100},
        totalBudget: usageTotal,
      );
      expect(hintIncomeNoSaving, isNull);

      // Unselected category (noRef / 0): expense-side falls back to total budget; income-side returns null
      final hintUnselectedExpense = resolveRecordBudgetHint(
        selectedCatId: noRef,
        categoryMap: categoryMap,
        categoryBudgets: {101: usage101, 100: usage100},
        totalBudget: usageTotal,
        recordDirection: RecordDirection.expense,
      );
      expect(hintUnselectedExpense?.budgetType, BudgetTypeCode.total);

      final hintZeroExpenseDefault = resolveRecordBudgetHint(
        selectedCatId: 0,
        categoryMap: categoryMap,
        categoryBudgets: {101: usage101, 100: usage100},
        totalBudget: usageTotal,
      );
      expect(hintZeroExpenseDefault?.budgetType, BudgetTypeCode.total);

      final hintUnselectedExpenseNoTotal = resolveRecordBudgetHint(
        selectedCatId: noRef,
        categoryMap: categoryMap,
        categoryBudgets: {101: usage101, 100: usage100},
        totalBudget: null,
        recordDirection: RecordDirection.expense,
      );
      expect(hintUnselectedExpenseNoTotal, isNull);

      final hintUnselectedIncome = resolveRecordBudgetHint(
        selectedCatId: noRef,
        categoryMap: categoryMap,
        categoryBudgets: {101: usage101, 100: usage100},
        totalBudget: usageTotal,
        recordDirection: RecordDirection.income,
      );
      expect(hintUnselectedIncome, isNull);

      final hintUnknownCatIncome = resolveRecordBudgetHint(
        selectedCatId: 9999,
        categoryMap: categoryMap,
        categoryBudgets: {101: usage101, 100: usage100},
        totalBudget: usageTotal,
        recordDirection: RecordDirection.income,
      );
      expect(hintUnknownCatIncome, isNull);
    });

    test(
      'BudgetExtra JSON parsing preserves unknown keys while emitting exact 3 keys for regular budgets',
      () {
        final extra = BudgetExtra(
          autoCopy: true,
          forward: true,
          baseMinor: BigInt.from(300000),
        );
        final jsonStr = extra.toJsonString();
        final decodedRegular = jsonDecode(jsonStr) as Map<String, Object?>;
        expect(decodedRegular.keys.toList(), ['acopy', 'forward', 'base']);

        final parsed = BudgetExtra.fromJson(jsonStr);
        expect(parsed.autoCopy, isTrue);
        expect(parsed.forward, isTrue);
        expect(parsed.baseMinor, BigInt.from(300000));
        expect(
          (jsonDecode(parsed.toJsonString()) as Map<String, Object?>).keys
              .toList(),
          ['acopy', 'forward', 'base'],
        );

        // Unknown keys in raw JSON survive round-trip and copyWith
        const rawWithUnknown =
            '{"acopy":false,"forward":true,"base":"50000","ext_flag":1,"vendor":"legacy"}';
        final parsedUnknown = BudgetExtra.fromJson(rawWithUnknown);
        final updatedUnknown = parsedUnknown.copyWith(
          baseMinor: BigInt.from(80000),
        );
        final roundTripped =
            jsonDecode(updatedUnknown.toJsonString()) as Map<String, Object?>;
        expect(roundTripped['acopy'], isFalse);
        expect(roundTripped['forward'], isTrue);
        expect(roundTripped['base'], '80000');
        expect(roundTripped['ext_flag'], 1);
        expect(roundTripped['vendor'], 'legacy');

        final fallback = BudgetExtra.fromJson(
          null,
          fallbackAmountMinor: BigInt.from(12300),
        );
        expect(fallback.autoCopy, isFalse);
        expect(fallback.forward, isFalse);
        expect(fallback.baseMinor, BigInt.from(12300));
      },
    );

    test('BudgetMode monthly and yearly sections', () {
      final period = BillingPeriod.starting(2026, 3, 1);
      expect(BudgetMode.monthly.sectionFor(period), '2026-3');
      expect(BudgetMode.yearly.sectionFor(period), '2026');

      final periodNov = BillingPeriod.starting(2026, 11, 1);
      expect(BudgetMode.monthly.sectionFor(periodNov), '2026-11');
      expect(BudgetMode.yearly.sectionFor(periodNov), '2026');
    });
  });

  group('Special Budget Meta & Accounting (budget_type = 3)', () {
    SpecialBudgetRecordInput spBill(
      String id, {
      required DateTime time,
      required int catId,
      required int type,
      required num yuan,
      int sub = -1,
      Set<String> tags = const <String>{},
      RecordRelations? rel,
      CurrencySnapshot? curr,
      String? bookedCurrency,
      bool excludeBudget = false,
      bool excludeExIn = false,
    }) => SpecialBudgetRecordInput(
      recordId: id,
      recordTimeMs: time.millisecondsSinceEpoch,
      recordCatId: catId,
      tagIds: tags,
      bookedCurrency: bookedCurrency,
      entry: StatEntry(
        type: type,
        subType: sub,
        moneyMinor: y(yuan),
        currency: curr,
        relations: rel,
        excludeBudget: excludeBudget,
        excludeExIn: excludeExIn,
      ),
    );

    test(
      'SpecialBudgetMeta codec omits empty/false optional keys, preserves unknown raw keys, and handles legacy fallbacks',
      () {
        final meta = SpecialBudgetMeta(
          name: '  五一日本旅行  ',
          startDate: '2026-5-1',
          endDate: null,
          categoryIds: [200, 100, 200],
          tagIds: const <String>[],
          archived: false,
        );
        expect(meta.name, '五一日本旅行');
        expect(meta.startDate, '2026-05-01');
        expect(meta.endDate, isNull);
        expect(meta.categoryIds, [100, 200]);
        expect(meta.tagIds, isEmpty);

        final mapActive = meta.toJsonMap();
        expect(mapActive.containsKey('edate'), isFalse);
        expect(mapActive.containsKey('tag_ids'), isFalse);
        expect(mapActive.containsKey('archived'), isFalse);
        expect(mapActive['cat_ids'], [100, 200]);

        final archivedMeta = SpecialBudgetMeta.fromBudgetRow(
          extraInfo:
              '{"name":"客厅装修","sdate":"2026-03-01","edate":"2026-06-30","cat_ids":[200,101],"tag_ids":["t_home","t_home"],"archived":true,"custom_ext":"keep_me"}',
          section: 'sp_a1b2c3d4e5f6',
        );
        expect(archivedMeta.archived, isTrue);
        expect(archivedMeta.categoryIds, [101, 200]);
        expect(archivedMeta.tagIds, ['t_home']);
        final archivedOut =
            jsonDecode(archivedMeta.toJsonString()) as Map<String, Object?>;
        expect(archivedOut['archived'], isTrue);
        expect(archivedOut['custom_ext'], 'keep_me');

        // Legacy fallbacks: missing extra_info falls back to remark -> '专项预算' and legacy section
        final legacyFromRemark = SpecialBudgetMeta.fromBudgetRow(
          extraInfo: null,
          remark: '旧版装修专项',
          section: '2026-2',
        );
        expect(legacyFromRemark.name, '旧版装修专项');
        expect(legacyFromRemark.startDate, '2026-02-01');
        expect(legacyFromRemark.endDate, '2026-02-28');

        final legacyDefault = SpecialBudgetMeta.fromBudgetRow(
          extraInfo: '{}',
          remark: '  ',
          section: 'sp_legacy000001',
        );
        expect(legacyDefault.name, '专项预算');
        expect(legacyDefault.startDate, isNull);
        expect(legacyDefault.endDate, isNull);

        // Category migration deduplicates and sorts
        final migrated = archivedMeta.migrateCategories({101, 200}, 300);
        expect(migrated, isNotNull);
        expect(migrated!.categoryIds, [300]);
        expect(archivedMeta.migrateCategories({999}, 300), isNull);
      },
    );

    test(
      'computeSpecialBudgetUsage enforces closed local date range, primary category tree expansion, parent tag group expansion, deleted-tag zero-match guard, FX conversion, and StatScope.budget rules',
      () {
        final tags = const <BudgetTagNode>[
          BudgetTagNode(tagId: 'g_trip', name: '旅行组', isGroup: true),
          BudgetTagNode(tagId: 't_tokyo', name: '东京', parentTagId: 'g_trip'),
          BudgetTagNode(tagId: 't_osaka', name: '大阪', parentTagId: 'g_trip'),
          BudgetTagNode(tagId: 't_daily', name: '日常'),
        ];

        // 1 CNY = 0.125 USD -> 1 USD = 8.00 CNY (50 USD -> 400.00 CNY)
        final rates = RateTable.usable(const [
          (code: 'CNY', rateToAnchor: '1'),
          (code: 'USD', rateToAnchor: '0.125'),
        ]);

        final records = <SpecialBudgetRecordInput>[
          // Before start boundary (2026-04-30 23:59:59.999) -> excluded
          spBill(
            'SP_BEFORE',
            time: DateTime(2026, 4, 30, 23, 59, 59, 999),
            catId: 101,
            type: RecordType.expense,
            yuan: 500,
            tags: const {'t_tokyo'},
          ),
          // Exact start boundary (2026-05-01 00:00:00.000), subcategory 101 of 100, child tag t_tokyo of g_trip, excludeExIn=true -> INCLUDED (100.00)
          spBill(
            'SP_START',
            time: DateTime(2026, 5, 1, 0, 0, 0, 0),
            catId: 101,
            type: RecordType.expense,
            yuan: 100,
            tags: const {'t_tokyo'},
            excludeExIn: true,
          ),
          // excludeBudget=true -> excluded
          spBill(
            'SP_EX_BG',
            time: DateTime(2026, 5, 2, 12),
            catId: 101,
            type: RecordType.expense,
            yuan: 300,
            tags: const {'t_tokyo'},
            excludeBudget: true,
          ),
          // Partial refund: 200 - 60 = 140.00 (1 bill)
          spBill(
            'SP_PART_REF',
            time: DateTime(2026, 5, 2, 15),
            catId: 102,
            type: RecordType.expense,
            yuan: 200,
            tags: const {'t_osaka'},
            rel: refunds([60]),
          ),
          // Full refund: 80 - 80 = 0.00 (still 1 matched bill!)
          spBill(
            'SP_FULL_REF',
            time: DateTime(2026, 5, 3, 10),
            catId: 100,
            type: RecordType.expense,
            yuan: 80,
            tags: const {'g_trip'},
            rel: refunds([80]),
          ),
          // Partial reimbursable self-borne: 150 - 100 = 50.00
          spBill(
            'SP_RMB',
            time: DateTime(2026, 5, 4, 9),
            catId: 300,
            type: RecordType.reimbursable,
            yuan: 150,
            tags: const {'t_tokyo'},
            rel: reimbursed([100]),
          ),
          // Positive transfer fee (type 12): 10.00
          spBill(
            'SP_FEE',
            time: DateTime(2026, 5, 4, 11),
            catId: 300,
            type: RecordType.fee,
            yuan: 10,
            tags: const {'t_tokyo'},
          ),
          // Foreign USD 50.00 without base snapshot -> converted via RateTable (50 / 0.125 = 400.00)
          spBill(
            'SP_USD',
            time: DateTime(2026, 5, 5, 23, 59, 59, 999),
            catId: 101,
            type: RecordType.expense,
            yuan: 50,
            tags: const {'t_osaka'},
            bookedCurrency: 'USD',
          ),
          // After end boundary (2026-05-06 00:00:00.000) -> excluded
          spBill(
            'SP_AFTER',
            time: DateTime(2026, 5, 6, 0, 0, 0, 0),
            catId: 101,
            type: RecordType.expense,
            yuan: 999,
            tags: const {'t_tokyo'},
          ),
          // Different tag (t_daily) -> excluded when filtering by g_trip
          spBill(
            'SP_OTHER_TAG',
            time: DateTime(2026, 5, 3, 12),
            catId: 101,
            type: RecordType.expense,
            yuan: 88,
            tags: const {'t_daily'},
          ),
        ];

        // 1. Scoped to primary category 100 (expands to 100, 101, 102) + parent tag group g_trip (expands to g_trip, t_tokyo, t_osaka):
        // Matched: SP_START (100) + SP_PART_REF (140) + SP_FULL_REF (0, +1 count) + SP_USD (400) = 640.00, 4 bills!
        final scopedUsage = computeSpecialBudgetUsage(
          amountMinor: y(2000),
          budgetId: 99,
          startDate: '2026-05-01',
          endDate: '2026-05-05',
          categoryIds: const [100],
          tagIds: const ['g_trip'],
          allCategories: activeCategories,
          allTags: tags,
          records: records,
          rates: rates,
        );
        expect(scopedUsage.rawUsedMinor, y(640));
        expect(scopedUsage.displayUsedMinor, y(640));
        expect(scopedUsage.remainingMinor, y(1360));
        expect(scopedUsage.billCount, 4);
        expect(scopedUsage.matchedRecordIds, [
          'SP_START',
          'SP_PART_REF',
          'SP_FULL_REF',
          'SP_USD',
        ]);

        // 2. Open-ended (edate == null) & unrestricted categories (catIds == []):
        // Includes SP_RMB (50), SP_FEE (10), and SP_AFTER (999) -> 640 + 50 + 10 + 999 = 1699.00, 7 bills
        final openEndedUsage = computeSpecialBudgetUsage(
          amountMinor: y(1500),
          startDate: '2026-05-01',
          endDate: null,
          categoryIds: const [],
          tagIds: const ['g_trip'],
          allCategories: activeCategories,
          allTags: tags,
          records: records,
          rates: rates,
        );
        expect(openEndedUsage.displayUsedMinor, y(1699));
        expect(openEndedUsage.isOverspent, isTrue);
        expect(openEndedUsage.remainingMinor, y(-199));
        expect(openEndedUsage.billCount, 7);

        // 3. Deleted tag guard: when configured tag was deleted from allTags, MUST match 0 bills (never widen!)
        final deletedTagUsage = computeSpecialBudgetUsage(
          amountMinor: y(2000),
          startDate: '2026-05-01',
          endDate: '2026-05-05',
          tagIds: const ['t_deleted_trip'],
          allCategories: activeCategories,
          allTags: tags,
          records: records,
          rates: rates,
        );
        expect(deletedTagUsage.rawUsedMinor, BigInt.zero);
        expect(deletedTagUsage.billCount, 0);
        expect(deletedTagUsage.matchedRecordIds, isEmpty);

        final deletedMeta = SpecialBudgetMeta(
          name: '北海道旅行',
          startDate: '2026-05-01',
          endDate: '2026-05-05',
          tagIds: const ['t_deleted_trip'],
        );
        expect(
          areAllSpecialBudgetTagsDeleted(deletedMeta.tagIds, tags),
          isTrue,
        );
        expect(
          formatSpecialBudgetScopeSummary(
            meta: deletedMeta,
            categoryNamesById: const {100: '餐饮'},
            allTags: tags,
          ),
          '2026-05-01 ~ 2026-05-05 · 原关联标签已删除',
        );
        expect(
          formatSpecialBudgetScopeSummary(
            meta: SpecialBudgetMeta(
              name: '黄金周全部支出',
              startDate: '2026-05-01',
              endDate: '2026-05-05',
            ),
            categoryNamesById: const {},
            allTags: tags,
          ),
          '2026-05-01 ~ 2026-05-05 · 全部支出',
        );
        expect(
          isSpecialBudgetEnded(deletedMeta, todayDateKey: '2026-05-05'),
          isFalse,
        );
        expect(
          isSpecialBudgetEnded(deletedMeta, todayDateKey: '2026-05-06'),
          isTrue,
        );

        // 4. R6 negative clamp on standalone negative expense
        final negUsage = computeSpecialBudgetUsage(
          amountMinor: y(1000),
          startDate: '2026-05-01',
          endDate: '2026-05-05',
          allCategories: activeCategories,
          allTags: tags,
          records: [
            spBill(
              'SP_NEG',
              time: DateTime(2026, 5, 2, 10),
              catId: 100,
              type: RecordType.expense,
              yuan: -35,
            ),
          ],
        );
        expect(negUsage.rawUsedMinor, y(-35));
        expect(negUsage.displayUsedMinor, BigInt.zero);
        expect(negUsage.remainingMinor, y(1000));
      },
    );
  });
}
