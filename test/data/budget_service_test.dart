import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/data/automation/mcp_tool_dispatcher.dart';
import 'package:tallyisle/data/automation/widget_snapshot_service.dart';
import 'package:tallyisle/data/budget/budget_service.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/repo/budget_queries.dart';
import 'package:tallyisle/data/tools/category_transfer_service.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/billing_period.dart';
import 'package:tallyisle/domain/rules/budget_rules.dart';
import 'package:tallyisle/domain/rules/mcp_rules.dart';

void main() {
  late AppDatabase db;
  late BudgetService budgetService;
  late BudgetQueries budgetQueries;
  var n = 0;
  String cmd() => 'budget-cmd-${n++}';

  BigInt y(num yuan) => BigInt.from((yuan * 100).round());

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    budgetService = BudgetService(db);
    budgetQueries = BudgetQueries(db);
    for (final (id, name, type) in const [
      (100, '测试支出100', RecordType.expense),
      (101, '测试支出101', RecordType.expense),
      (300, '测试支出300', RecordType.expense),
      (400, '测试储蓄400', RecordType.income),
    ]) {
      await db
          .into(db.recordCategories)
          .insert(
            RecordCategoriesCompanion.insert(
              id: Value(id),
              name: name,
              icon: const Value('food'),
              type: type,
              sort: Value(id),
              accountBookId: 1,
            ),
          );
    }
  });

  tearDown(() => db.close());

  group(
    'BudgetService & BudgetQueries (docs/modules/budget.md R1, R4, R6..R8, ADR-009, R7)',
    () {
      test(
        'budget mode defaults to monthly and updates idempotently',
        () async {
          final initialMode = await budgetQueries.getBudgetMode(1);
          expect(initialMode, BudgetMode.monthly);

          // Set to yearly
          final cId = cmd();
          await budgetService.setBudgetMode(
            commandId: cId,
            bookId: 1,
            mode: BudgetMode.yearly,
          );
          expect(await budgetQueries.getBudgetMode(1), BudgetMode.yearly);

          // Idempotent retry with same commandId
          await budgetService.setBudgetMode(
            commandId: cId,
            bookId: 1,
            mode: BudgetMode.yearly,
          );
          expect(await budgetQueries.getBudgetMode(1), BudgetMode.yearly);

          // Conflict failure if same commandId has different payload
          expect(
            () => budgetService.setBudgetMode(
              commandId: cId,
              bookId: 1,
              mode: BudgetMode.monthly,
            ),
            throwsA(isA<Failure>()),
          );
        },
      );

      test(
        'upsertTotalBudget creates with id=MAX+1 and updates existing',
        () async {
          final id1 = await budgetService.upsertTotalBudget(
            commandId: cmd(),
            bookId: 1,
            section: '2026-3',
            amountMinor: y(3000),
            autoCopy: true,
            forward: true,
          );
          expect(id1, isPositive);

          final budgets = await budgetQueries.getBudgets(1, '2026-3');
          expect(budgets, hasLength(1));
          expect(budgets.first.id, id1);
          expect(budgets.first.amountMinor, y(3000));
          expect(budgets.first.recordCatId, -1);
          expect(budgets.first.budgetType, BudgetTypeCode.total);

          final extra = BudgetExtra.fromJson(budgets.first.extraInfo);
          expect(extra.autoCopy, isTrue);
          expect(extra.forward, isTrue);
          expect(extra.baseMinor, y(3000));

          // Update existing
          final id1Updated = await budgetService.upsertTotalBudget(
            commandId: cmd(),
            bookId: 1,
            section: '2026-3',
            amountMinor: y(3500),
            autoCopy: false,
            forward: false,
          );
          expect(id1Updated, id1);

          final budgetsUpdated = await budgetQueries.getBudgets(1, '2026-3');
          expect(budgetsUpdated, hasLength(1));
          expect(budgetsUpdated.first.amountMinor, y(3500));
          final extraUpdated = BudgetExtra.fromJson(
            budgetsUpdated.first.extraInfo,
          );
          expect(extraUpdated.autoCopy, isFalse);
        },
      );

      test('upsertCategoryBudget and R7 auto-upscale total budget', () async {
        // 1. Initially set a total budget of 1800 yuan
        await budgetService.upsertTotalBudget(
          commandId: cmd(),
          bookId: 1,
          section: '2026-11',
          amountMinor: y(1800),
          autoCopy: true,
        );

        // 2. Add expense category 100 with budget 1000 yuan
        await budgetService.upsertCategoryBudget(
          commandId: cmd(),
          bookId: 1,
          section: '2026-11',
          categoryId: 100,
          budgetType: BudgetTypeCode.expenseCategory,
          amountMinor: y(1000),
        );

        // Total budget is still 1800 because 1000 <= 1800
        var currentBudgets = await budgetQueries.getBudgets(1, '2026-11');
        var total = currentBudgets.firstWhere(
          (b) => b.budgetType == BudgetTypeCode.total,
        );
        expect(total.amountMinor, y(1800));

        // 3. Add expense category 101 with budget 600 yuan (sum = 1600 <= 1800)
        await budgetService.upsertCategoryBudget(
          commandId: cmd(),
          bookId: 1,
          section: '2026-11',
          categoryId: 101,
          budgetType: BudgetTypeCode.expenseCategory,
          amountMinor: y(600),
        );
        currentBudgets = await budgetQueries.getBudgets(1, '2026-11');
        total = currentBudgets.firstWhere(
          (b) => b.budgetType == BudgetTypeCode.total,
        );
        expect(total.amountMinor, y(1800));

        // 4. Add saving category 400 with 2000 yuan (sum of expense is still 1600, saving does not count)
        await budgetService.upsertCategoryBudget(
          commandId: cmd(),
          bookId: 1,
          section: '2026-11',
          categoryId: 400,
          budgetType: BudgetTypeCode.savingCategory,
          amountMinor: y(2000),
        );
        currentBudgets = await budgetQueries.getBudgets(1, '2026-11');
        total = currentBudgets.firstWhere(
          (b) => b.budgetType == BudgetTypeCode.total,
        );
        expect(total.amountMinor, y(1800));

        // 5. Add expense category 300 with 500 yuan -> expense sum becomes 1000 + 600 + 500 = 2100 > 1800!
        // R7 triggers: total budget automatically upscaled to 2100 in the same transaction!
        await budgetService.upsertCategoryBudget(
          commandId: cmd(),
          bookId: 1,
          section: '2026-11',
          categoryId: 300,
          budgetType: BudgetTypeCode.expenseCategory,
          amountMinor: y(500),
        );

        currentBudgets = await budgetQueries.getBudgets(1, '2026-11');
        total = currentBudgets.firstWhere(
          (b) => b.budgetType == BudgetTypeCode.total,
        );
        expect(total.amountMinor, y(2100));
        final totalExtra = BudgetExtra.fromJson(total.extraInfo);
        expect(totalExtra.baseMinor, y(2100));
        expect(
          totalExtra.autoCopy,
          isTrue,
        ); // preserves previous autoCopy setting
      });

      test('deleteBudget removes budget row', () async {
        final id = await budgetService.upsertTotalBudget(
          commandId: cmd(),
          bookId: 1,
          section: '2026-5',
          amountMinor: y(2000),
        );
        expect(await budgetQueries.getBudgets(1, '2026-5'), hasLength(1));

        await budgetService.deleteBudget(commandId: cmd(), budgetId: id);
        expect(await budgetQueries.getBudgets(1, '2026-5'), isEmpty);
      });

      test(
        'ensureAutoCarryoverIfNeeded handles multiple acopy category budgets without singleOrNull bug',
        () async {
          final periodPrev = BillingPeriod.starting(2026, 3, 1);
          final periodCurr = BillingPeriod.starting(2026, 4, 1);

          // 1. In prev period (2026-3), create total budget and 2 category budgets, all with acopy=true
          await budgetService.upsertTotalBudget(
            commandId: cmd(),
            bookId: 1,
            section: '2026-3',
            amountMinor: y(3000),
            autoCopy: true,
            forward: true,
          );
          await budgetService.upsertCategoryBudget(
            commandId: cmd(),
            bookId: 1,
            section: '2026-3',
            categoryId: 100,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: y(1000),
            autoCopy: true,
            forward: false,
          );
          await budgetService.upsertCategoryBudget(
            commandId: cmd(),
            bookId: 1,
            section: '2026-3',
            categoryId: 101,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: y(600),
            autoCopy: true,
            forward: false,
          );

          // Add a standalone negative bill of -25 in prev period
          await db
              .into(db.records)
              .insert(
                RecordsCompanion.insert(
                  recordId: 'r_prev_neg',
                  type: RecordType.expense,
                  moneyMinor: y(-25),
                  recordTime: periodPrev.startMs + 1000,
                  accountBookId: 1,
                  recordCatId: const Value(100),
                ),
              );

          // 2. In current period (2026-4), there are currently no budgets
          expect(await budgetQueries.getBudgets(1, '2026-4'), isEmpty);

          // 3. Trigger auto carryover
          final copied = await budgetService.ensureAutoCarryoverIfNeeded(
            commandId: cmd(),
            bookId: 1,
            mode: BudgetMode.monthly,
            currentPeriod: periodCurr,
            startDay: 1,
          );
          expect(copied, 3); // 1 total + 2 categories copied!

          final newBudgets = await budgetQueries.getBudgets(1, '2026-4');
          expect(newBudgets, hasLength(3));

          // Total budget had forward=true: base 3000, rawPrevUsed -25 => 6025
          final newTotal = newBudgets.firstWhere(
            (b) => b.budgetType == BudgetTypeCode.total,
          );
          expect(newTotal.amountMinor, y(6025));

          // Categories had forward=false: copied baseMinor
          final newCat100 = newBudgets.firstWhere((b) => b.recordCatId == 100);
          expect(newCat100.amountMinor, y(1000));
          final newCat101 = newBudgets.firstWhere((b) => b.recordCatId == 101);
          expect(newCat101.amountMinor, y(600));

          // Calling again when current period already has budgets does nothing
          final copiedAgain = await budgetService.ensureAutoCarryoverIfNeeded(
            commandId: cmd(),
            bookId: 1,
            mode: BudgetMode.monthly,
            currentPeriod: periodCurr,
            startDay: 1,
          );
          expect(copiedAgain, 0);
        },
      );

      test(
        'Drilldown includes reimbursable type 3 and fee type 12 (docs/modules/budget.md R3 fixed)',
        () async {
          final period = BillingPeriod.starting(2026, 11, 1);

          // Insert R12 (type 3 reimbursable with 50 self-borne)
          final r12Rel = RecordRelations()
            ..reimbursements = BillLinks(
              children: [LinkedBill(billId: 'b1', amount: BigInt.from(10000))],
            );

          await db
              .into(db.records)
              .insert(
                RecordsCompanion.insert(
                  recordId: 'R12',
                  type: RecordType.reimbursable,
                  moneyMinor: y(150),
                  recordTime: period.startMs + 5000,
                  accountBookId: 1,
                  recordCatId: const Value(300),
                  relInfo: Value(r12Rel.encode()),
                ),
              );

          // Insert R16 (type 12 fee 5 yuan)
          await db
              .into(db.records)
              .insert(
                RecordsCompanion.insert(
                  recordId: 'R16',
                  type: RecordType.fee,
                  moneyMinor: y(5),
                  recordTime: period.endMs - 1000,
                  accountBookId: 1,
                  recordCatId: const Value(300),
                ),
              );

          final periodRecords = await budgetQueries.getBudgetPeriodRecords(
            1,
            period.startMs,
            period.endMs,
          );
          expect(periodRecords, hasLength(2));
          expect(
            periodRecords.map((r) => r.recordId),
            containsAll(['R12', 'R16']),
          );
        },
      );

      test(
        'upsertSpecialBudget validates inputs, stays strictly isolated from R7 and auto-carryover/WidgetSnapshotService, cascades category migration, guards tag deletion, and exposes MCP special_budgets',
        () async {
          final catalogService = CatalogService(db);
          final transferService = CategoryTransferService(db);

          final tagTripId = await catalogService.createTag(
            commandId: cmd(),
            name: '日本旅行',
          );
          final book2Id = await catalogService.createBook(
            commandId: cmd(),
            name: '副账本',
          );
          final book2Cat = (await (db.select(
            db.recordCategories,
          )..where((t) => t.accountBookId.equals(book2Id))).get()).first;

          // Validation checks
          expect(
            () => budgetService.upsertSpecialBudget(
              commandId: cmd(),
              bookId: 1,
              name: '   ',
              amountMinor: y(1000),
              startDate: '2026-05-01',
            ),
            throwsA(isA<Failure>()),
          );
          expect(
            () => budgetService.upsertSpecialBudget(
              commandId: cmd(),
              bookId: 1,
              name: 'A' * 41,
              amountMinor: y(1000),
              startDate: '2026-05-01',
            ),
            throwsA(isA<Failure>()),
          );
          expect(
            () => budgetService.upsertSpecialBudget(
              commandId: cmd(),
              bookId: 1,
              name: '旅行',
              amountMinor: BigInt.zero,
              startDate: '2026-05-01',
            ),
            throwsA(isA<Failure>()),
          );
          expect(
            () => budgetService.upsertSpecialBudget(
              commandId: cmd(),
              bookId: 1,
              name: '旅行',
              amountMinor: y(1000),
              startDate: '2026-05-10',
              endDate: '2026-05-01',
            ),
            throwsA(isA<Failure>()),
          );
          // Income category (400) rejected
          expect(
            () => budgetService.upsertSpecialBudget(
              commandId: cmd(),
              bookId: 1,
              name: '旅行',
              amountMinor: y(1000),
              startDate: '2026-05-01',
              categoryIds: const [400],
            ),
            throwsA(isA<Failure>()),
          );
          // Category belonging to another book rejected
          expect(
            () => budgetService.upsertSpecialBudget(
              commandId: cmd(),
              bookId: 1,
              name: '旅行',
              amountMinor: y(1000),
              startDate: '2026-05-01',
              categoryIds: [book2Cat.id],
            ),
            throwsA(isA<Failure>()),
          );
          // Non-existent tag rejected
          expect(
            () => budgetService.upsertSpecialBudget(
              commandId: cmd(),
              bookId: 1,
              name: '旅行',
              amountMinor: y(1000),
              startDate: '2026-05-01',
              tagIds: const ['no-such-tag'],
            ),
            throwsA(isA<Failure>()),
          );

          // Set a regular May 2026 total budget of 2,000.00 (acopy = true)
          await budgetService.upsertTotalBudget(
            commandId: cmd(),
            bookId: 1,
            section: '2026-5',
            amountMinor: y(2000),
            autoCopy: true,
          );

          // Create a 30,000.00 special budget -> MUST NOT trigger R7 total upscale!
          final createCmd = cmd();
          final spId = await budgetService.upsertSpecialBudget(
            commandId: createCmd,
            bookId: 1,
            name: '五一关西行',
            amountMinor: y(30000),
            startDate: '2026-05-01',
            endDate: '2026-05-05',
            categoryIds: const [100, 101],
            tagIds: [tagTripId],
            remark: '机酒与餐饮',
          );
          // Idempotent retry returns same ID
          expect(
            await budgetService.upsertSpecialBudget(
              commandId: createCmd,
              bookId: 1,
              name: '五一关西行',
              amountMinor: y(30000),
              startDate: '2026-05-01',
              endDate: '2026-05-05',
              categoryIds: const [100, 101],
              tagIds: [tagTripId],
              remark: '机酒与餐饮',
            ),
            spId,
          );

          final mayRegular = await budgetQueries.getBudgets(1, '2026-5');
          expect(mayRegular, hasLength(1));
          expect(mayRegular.single.amountMinor, y(2000));

          final specials = await budgetQueries.getSpecialBudgets(1);
          expect(specials, hasLength(1));
          final origSection = specials.single.section;
          expect(origSection, matches(RegExp(r'^sp_[0-9a-f]{12}$')));

          // Update preserves immutable `sp_<12hex>` section
          await budgetService.upsertSpecialBudget(
            commandId: cmd(),
            bookId: 1,
            budgetId: spId,
            name: '五一关西深度游',
            amountMinor: y(32000),
            startDate: '2026-05-01',
            endDate: '2026-05-06',
            categoryIds: const [100, 101],
            tagIds: [tagTripId],
            remark: '增加一日京都',
          );
          final updatedSp = (await budgetQueries.getSpecialBudgets(1)).single;
          expect(updatedSp.section, origSection);
          expect(updatedSp.amountMinor, y(32000));

          // Even if a legacy imported `budget_type == 3` row has `section == '2026-6'`,
          // it must NOT appear in `getBudgets(1, '2026-6')` and must NOT block June auto-carryover or WidgetSnapshotService!
          await db
              .into(db.budgets)
              .insert(
                BudgetsCompanion.insert(
                  id: const Value(999),
                  budgetType: BudgetTypeCode.special,
                  recordCatId: -1,
                  amountMinor: y(8800),
                  bookId: 1,
                  section: '2026-6',
                  createDate: 1000,
                  remark: const Value('旧版导入专项'),
                ),
              );
          expect(await budgetQueries.getBudgets(1, '2026-6'), isEmpty);

          final widgetSnap = await WidgetSnapshotService(
            db,
          ).computeCurrentSnapshot(now: DateTime(2026, 6, 2, 10));
          expect(widgetSnap.budgetRemainingMinor, y(2000));
          expect(await budgetQueries.getBudgets(1, '2026-6'), hasLength(1));
          await budgetService.deleteBudget(commandId: cmd(), budgetId: 999);

          // Category migration cascade:
          // 1) CategoryTransferService.migrateCategoryBills migrates 101 -> 300 and deduplicates
          await transferService.migrateCategoryBills(
            commandId: cmd(),
            sourceCategoryId: 101,
            targetCategoryId: 300,
          );
          var spMeta = SpecialBudgetMeta.fromBudgetRow(
            extraInfo: (await budgetQueries.getSpecialBudgets(
              1,
            )).single.extraInfo,
          );
          expect(spMeta.categoryIds, [100, 300]);

          // 2) CatalogService.deleteCategory on category 100 (which has ZERO bills and ZERO regular budgets, ONLY special budget cat_ids!)
          // MUST require targetCategoryId, and when migrating 100 -> 300 deduplicates [100, 300] -> [300]!
          expect(
            () => catalogService.deleteCategory(
              commandId: cmd(),
              categoryId: 100,
            ),
            throwsA(isA<Failure>()),
          );
          await catalogService.deleteCategory(
            commandId: cmd(),
            categoryId: 100,
            targetCategoryId: 300,
          );
          spMeta = SpecialBudgetMeta.fromBudgetRow(
            extraInfo: (await budgetQueries.getSpecialBudgets(
              1,
            )).single.extraInfo,
          );
          expect(spMeta.categoryIds, [300]);

          // Insert one tagged bill (500.00) and one untagged bill (900.00) in range
          final may2Ms = DateTime(2026, 5, 2, 12).millisecondsSinceEpoch;
          await db
              .into(db.records)
              .insert(
                RecordsCompanion.insert(
                  recordId: 'rec_tagged_trip',
                  type: RecordType.expense,
                  moneyMinor: y(500),
                  recordTime: may2Ms,
                  accountBookId: 1,
                  recordCatId: const Value(300),
                ),
              );
          await db
              .into(db.tagRecords)
              .insert(
                TagRecordsCompanion.insert(
                  tagId: tagTripId,
                  recordId: 'rec_tagged_trip',
                ),
              );
          await db
              .into(db.records)
              .insert(
                RecordsCompanion.insert(
                  recordId: 'rec_untagged_daily',
                  type: RecordType.expense,
                  moneyMinor: y(900),
                  recordTime: may2Ms + 1000,
                  accountBookId: 1,
                  recordCatId: const Value(300),
                ),
              );

          // MCP get_budgets returns `special_budgets` summary with used = 500.00 (1 bill)
          final mcp = McpToolDispatcher(db);
          Future<Map<String, Object?>> callGetBudgets() async {
            final rpcRes = await mcp.dispatchDecoded(<String, Object?>{
              'jsonrpc': '2.0',
              'id': 1,
              'method': 'tools/call',
              'params': <String, Object?>{
                'name': 'get_budgets',
                'arguments': const <String, Object?>{'section': '2026-5'},
              },
            }, permissionTier: McpPermissionTier.readOnly);
            final result = rpcRes!['result'] as Map<String, Object?>;
            expect(result['isError'], isFalse);
            final content = result['content'] as List<Object?>;
            final text =
                (content.single as Map<String, Object?>)['text'] as String;
            return jsonDecode(text) as Map<String, Object?>;
          }

          final mcpResBeforeDel = await callGetBudgets();
          final mcpSpecials =
              mcpResBeforeDel['special_budgets'] as List<Object?>;
          expect(mcpSpecials, hasLength(1));
          final mcpSp0 = mcpSpecials.single as Map<String, Object?>;
          expect(mcpSp0['name'], '五一关西深度游');
          expect(mcpSp0['used_minor'], y(500).toString());
          expect(mcpSp0['bill_count'], 1);

          // Deleting tagTripId must NOT wipe `tag_ids` to `[]` (must match 0 bills, NOT 900+500!)
          await catalogService.deleteTag(commandId: cmd(), tagId: tagTripId);
          final mcpResAfterTagDel = await callGetBudgets();
          final mcpSpAfter =
              (mcpResAfterTagDel['special_budgets'] as List<Object?>).single
                  as Map<String, Object?>;
          expect(mcpSpAfter['tag_ids'], [tagTripId]);
          expect(mcpSpAfter['used_minor'], '0');
          expect(mcpSpAfter['bill_count'], 0);
          expect(mcpSpAfter['scope_summary'].toString(), contains('原关联标签已删除'));

          // Archiving works cleanly even when old tag was deleted
          await budgetService.setSpecialBudgetArchived(
            commandId: cmd(),
            budgetId: spId,
            archived: true,
          );
          expect(
            SpecialBudgetMeta.fromBudgetRow(
              extraInfo: (await budgetQueries.getSpecialBudgets(
                1,
              )).single.extraInfo,
            ).archived,
            isTrue,
          );

          // Accountless legacy USD debtInterest expense (fromAssetId == -1, toAssetId == usdDebtId, extraInfo == null)
          // must resolve bookedCurrency = USD (via toAssetId) instead of CNY 1:1 in MCP get_budgets!
          await db
              .into(db.currencies)
              .insert(
                CurrenciesCompanion.insert(
                  code: 'USD',
                  name: '美元',
                  symbol: r'$',
                  rateToAnchor: '0.125', // 1 USD = 8.00 CNY
                  anchorCode: 'CNY',
                ),
              );
          const usdDebtId = 777;
          await db
              .into(db.assets)
              .insert(
                AssetsCompanion.insert(
                  id: const Value(usdDebtId),
                  name: '美元外债',
                  type: AssetType.debt,
                  subType: const Value(AssetType.debtBorrow),
                  balanceMinor: BigInt.from(10000),
                  initMoneyMinor: BigInt.zero,
                  createDate: 1700000000000,
                  currency: const Value('USD'),
                ),
              );
          await budgetService.upsertSpecialBudget(
            commandId: cmd(),
            bookId: 1,
            name: '六月外币利息专项',
            amountMinor: y(1000),
            startDate: '2026-06-01',
            endDate: '2026-06-30',
          );
          await db
              .into(db.records)
              .insert(
                RecordsCompanion.insert(
                  recordId: 'rec_accountless_usd_interest',
                  type: RecordType.debtInterest,
                  subType: const Value(RecordDirection.expense),
                  moneyMinor: BigInt.from(1000), // 10.00 USD -> 80.00 CNY
                  recordTime: DateTime(2026, 6, 10, 12).millisecondsSinceEpoch,
                  accountBookId: 1,
                  assetId: const Value(noRef),
                  fromAssetId: const Value(noRef),
                  toAssetId: const Value(usdDebtId),
                ),
              );
          final mcpJuneRes = await callGetBudgets();
          final juneSp = (mcpJuneRes['special_budgets'] as List<Object?>)
              .cast<Map<String, Object?>>()
              .singleWhere((m) => m['name'] == '六月外币利息专项');
          expect(juneSp['used_minor'], y(80).toString());
          expect(juneSp['bill_count'], 1);

          // Also verify MCP `query_records` resolves `fromAssetId` currency ('USD') on
          // legacy `RecordType.debtInterest` with `subType == RecordDirection.none` (-1),
          // matching `resolveRecordPrimaryAssetId` and `recordLabel`.
          const usdFundingId = 778;
          const cnyDebtId = 779;
          await db
              .into(db.assets)
              .insert(
                AssetsCompanion.insert(
                  id: const Value(usdFundingId),
                  name: '美元资金卡',
                  type: AssetType.normal,
                  balanceMinor: BigInt.from(50000),
                  initMoneyMinor: BigInt.from(50000),
                  createDate: 1700000000000,
                  currency: const Value('USD'),
                ),
              );
          await db
              .into(db.assets)
              .insert(
                AssetsCompanion.insert(
                  id: const Value(cnyDebtId),
                  name: '人民币债务户',
                  type: AssetType.debt,
                  subType: const Value(AssetType.debtBorrow),
                  balanceMinor: BigInt.from(10000),
                  initMoneyMinor: BigInt.zero,
                  createDate: 1700000000000,
                  currency: const Value('CNY'),
                ),
              );
          await db
              .into(db.records)
              .insert(
                RecordsCompanion.insert(
                  recordId: 'rec_legacy_none_subtype_interest',
                  type: RecordType.debtInterest,
                  subType: const Value(RecordDirection.none),
                  moneyMinor: BigInt.from(1500),
                  recordTime: DateTime(2026, 6, 15, 9).millisecondsSinceEpoch,
                  accountBookId: 1,
                  assetId: const Value(noRef),
                  fromAssetId: const Value(usdFundingId),
                  toAssetId: const Value(cnyDebtId),
                  remark: const Value('无方向标记外币利息'),
                ),
              );
          final qRpc = await mcp.dispatchDecoded(<String, Object?>{
            'jsonrpc': '2.0',
            'id': 2,
            'method': 'tools/call',
            'params': <String, Object?>{
              'name': 'query_records',
              'arguments': const <String, Object?>{'keyword': '无方向标记外币利息'},
            },
          }, permissionTier: McpPermissionTier.readOnly);
          final qResult = qRpc!['result'] as Map<String, Object?>;
          expect(qResult['isError'], isFalse);
          final qDecoded =
              jsonDecode(
                    ((qResult['content'] as List<Object?>).single
                            as Map<String, Object?>)['text']
                        as String,
                  )
                  as Map<String, Object?>;
          final qRecords = (qDecoded['records'] as List<Object?>)
              .cast<Map<String, Object?>>();
          expect(qRecords, hasLength(1));
          expect(qRecords.single['currency'], 'USD');
          expect(qRecords.single['decimal'], '15.00');
        },
      );
    },
  );
}
