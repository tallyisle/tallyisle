import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/repo/savings_queries.dart';
import 'package:tallyisle/data/savings/savings_service.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/savings_plan.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase db;
  late LedgerService ledgerService;
  late SavingsService savingsService;
  late SavingsQueries savingsQueries;
  var seq = 0;
  String cmd() => 'savings-cmd-${seq++}';

  BigInt yuan(int whole, [int cents = 0]) => BigInt.from(whole * 100 + cents);

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    ledgerService = LedgerService(db);
    savingsService = SavingsService(db);
    savingsQueries = SavingsQueries(db);
  });

  tearDown(() => db.close());

  Future<int> createAccount(String name, int initialYuan, {String? currency}) =>
      ledgerService.createAsset(
        commandId: cmd(),
        name: name,
        initial: Money.minor(yuan(initialYuan), currency ?? 'CNY'),
        currency: currency,
      );

  Future<BigInt> balanceOf(int assetId) async {
    final row = await (db.select(
      db.assets,
    )..where((t) => t.id.equals(assetId))).getSingle();
    return row.balanceMinor;
  }

  group('PK allocation, idempotency, templates & currency locking', () {
    test(
      'allocates COALESCE(MAX(id), 0) + 1 for plans/records and enforces commandId idempotency',
      () async {
        const start = LocalCalendarDate(2026, 1, 1);
        final tpl365 = SavingsPlanTemplate.days365(start);
        final c1 = cmd();

        final draft365 = SavingsPlanDraft(
          name: tpl365.name,
          planType: tpl365.planType,
          cycleType: tpl365.cycleType,
          startDateMs: tpl365.startDate.startOfDayMs,
          endDateMs: tpl365.endDate.startOfDayMs,
          startMoneyMinor: tpl365.startMoneyMinor,
          incrementalMinor: tpl365.incrementalMinor,
        );

        final id1 = await savingsService.savePlan(
          commandId: c1,
          draft: draft365,
        );
        expect(id1, 1);

        // Idempotent retry returns same id without inserting a second row
        final id1Retry = await savingsService.savePlan(
          commandId: c1,
          draft: draft365,
        );
        expect(id1Retry, 1);
        expect(await savingsQueries.getPlans(), hasLength(1));

        // Same commandId with mutated payload throws FailureCode.conflict
        await expectLater(
          savingsService.savePlan(
            commandId: c1,
            draft: const SavingsPlanDraft(
              name: '不同名称',
              planType: SavingsPlanType.free,
              startDateMs: 0,
              customPlanMoneyMinor: null,
            ),
          ),
          throwsA(
            isA<Failure>().having((f) => f.code, 'code', FailureCode.conflict),
          ),
        );

        // Second plan gets id = 2 and top-of-list sort < first plan's sort
        final tpl52 = SavingsPlanTemplate.weeks52(start);
        final id2 = await savingsService.savePlan(
          commandId: cmd(),
          draft: SavingsPlanDraft(
            name: tpl52.name,
            planType: tpl52.planType,
            cycleType: tpl52.cycleType,
            startDateMs: tpl52.startDate.startOfDayMs,
            endDateMs: tpl52.endDate.startOfDayMs,
            startMoneyMinor: tpl52.startMoneyMinor,
            incrementalMinor: tpl52.incrementalMinor,
          ),
        );
        expect(id2, 2);

        final plans = await savingsQueries.getPlans(
          status: SavingsPlanStatus.active,
        );
        expect(plans.map((p) => p.id).toList(), [2, 1]);
        expect(plans[0].planMoneyMinor, yuan(13780));
        expect(plans[1].planMoneyMinor, yuan(66795));
      },
    );

    test(
      'free plan forbids autoPlan; editing locks currency against mismatched toAsset',
      () async {
        await expectLater(
          savingsService.savePlan(
            commandId: cmd(),
            draft: SavingsPlanDraft(
              name: '违规自动自由计划',
              planType: SavingsPlanType.free,
              startDateMs: const LocalCalendarDate(2026, 3, 1).startOfDayMs,
              customPlanMoneyMinor: yuan(1000),
              autoPlan: true,
            ),
          ),
          throwsA(isA<Failure>()),
        );

        await db
            .into(db.currencies)
            .insert(
              CurrenciesCompanion.insert(
                code: 'USD',
                name: '美元',
                symbol: r'$',
                rateToAnchor: '0.125',
                anchorCode: 'CNY',
              ),
            );
        final usdAsset = await createAccount('美元储蓄', 100, currency: 'USD');
        final cnyAsset = await createAccount('人民币储蓄', 1000);

        final planId = await savingsService.savePlan(
          commandId: cmd(),
          draft: SavingsPlanDraft(
            name: '美元旅行计划',
            planType: SavingsPlanType.free,
            startDateMs: const LocalCalendarDate(2026, 3, 1).startOfDayMs,
            customPlanMoneyMinor: yuan(500),
            toAssetId: usdAsset,
          ),
        );

        // Editing to switch `toAssetId` from USD to CNY must fail validation!
        await expectLater(
          savingsService.savePlan(
            commandId: cmd(),
            planId: planId,
            draft: SavingsPlanDraft(
              name: '美元旅行计划',
              planType: SavingsPlanType.free,
              startDateMs: const LocalCalendarDate(2026, 3, 1).startOfDayMs,
              customPlanMoneyMinor: yuan(500),
              toAssetId: cnyAsset,
            ),
          ),
          throwsA(isA<Failure>()),
        );
      },
    );
  });

  group(
    'docs/modules/savings-plan.md R1, R5: Transfer linkage, cumulative back-calc & FX snapshot',
    () {
      test(
        'manual check-in inserts transfer record in target book, updates balances, and docs/modules/savings-plan.md R1 back-calc works',
        () async {
          // Create Book 2 (旅行账本) to verify docs/modules/savings-plan.md §2, R5 global visibility + target book routing
          await db
              .into(db.accountBooks)
              .insert(
                AccountBooksCompanion.insert(
                  id: const Value(2),
                  name: '旅行账本',
                  createDate: 1700000000000,
                ),
              );

          final fromId = await createAccount('招行储蓄卡', 5000);
          final toId = await createAccount('心愿存钱罐', 1000);

          final planId = await savingsService.savePlan(
            commandId: cmd(),
            draft: SavingsPlanDraft(
              name: '海岛游',
              planType: SavingsPlanType.free,
              startDateMs: const LocalCalendarDate(2026, 3, 1).startOfDayMs,
              customPlanMoneyMinor: yuan(500),
              fromAssetId: fromId,
              toAssetId: toId,
              bookId: 2,
            ),
          );

          // Step 1: Direct deposit of 300.00
          final rec1Id = await savingsService.checkIn(
            commandId: cmd(),
            planId: planId,
            amountMinor: yuan(300),
            recordDateMs: DateTime(2026, 3, 1, 10, 0).millisecondsSinceEpoch,
            remark: '首笔存入',
          );
          expect(rec1Id, 1);
          expect(await balanceOf(fromId), yuan(4700));
          expect(await balanceOf(toId), yuan(1300));

          // Step 2: docs/modules/savings-plan.md R1 golden vector cumulative target 500.00 -> back-calculates 200.00
          // and auto-archives because saved (500) >= target (500)!
          final rec2Id = await savingsService.checkIn(
            commandId: cmd(),
            planId: planId,
            targetCumulativeMinor: yuan(500),
            recordDateMs: DateTime(2026, 3, 2, 11, 0).millisecondsSinceEpoch,
          );
          expect(rec2Id, 2);
          expect(await balanceOf(fromId), yuan(4500));
          expect(await balanceOf(toId), yuan(1500));

          final updatedPlan = await savingsQueries.getPlan(planId);
          expect(updatedPlan!.savedMoneyMinor, yuan(500));
          expect(updatedPlan.status, SavingsPlanStatus.archived);

          // Verify both generated Record(type=2) rows landed in Book 2 with remark '存钱 - 海岛游'
          final transfers = await (db.select(
            db.records,
          )..where((t) => t.type.equals(RecordType.transfer))).get();
          expect(transfers, hasLength(2));
          for (final tr in transfers) {
            expect(tr.accountBookId, 2);
            expect(tr.remark, '存钱 - 海岛游');
          }
        },
      );

      test(
        'degrades cleanly to plan-only record (recordId = null) when account is inactive or unbound (docs/modules/savings-plan.md R5)',
        () async {
          final fromId = await createAccount('工资卡', 2000);
          final toId = await createAccount('定存罐', 500);

          final planId = await savingsService.savePlan(
            commandId: cmd(),
            draft: SavingsPlanDraft(
              name: '零钱罐',
              planType: SavingsPlanType.fixed,
              cycleType: SavingsCycleType.daily,
              startDateMs: const LocalCalendarDate(2026, 3, 1).startOfDayMs,
              endDateMs: const LocalCalendarDate(2026, 3, 2).startOfDayMs,
              startMoneyMinor: yuan(50),
              fromAssetId: fromId,
              toAssetId: toId,
            ),
          );

          // Hide `toAsset` (status = 1) before check-in
          await ledgerService.setAssetStatus(
            commandId: cmd(),
            assetId: toId,
            status: AssetStatus.hidden,
          );

          await savingsService.checkIn(
            commandId: cmd(),
            planId: planId,
            amountMinor: yuan(50),
            recordDateMs: DateTime(2026, 3, 1, 9, 0).millisecondsSinceEpoch,
          );

          final records = await savingsQueries.getPlanRecords(planId);
          expect(records, hasLength(1));
          expect(records.first.recordId, isNull);
          expect(records.first.fromAssetId, noRef);
          expect(records.first.toAssetId, noRef);

          // Account balances stay untouched
          expect(await balanceOf(fromId), yuan(2000));
          expect(await balanceOf(toId), yuan(500));
        },
      );

      test(
        'docs/modules/savings-plan.md R5: multi-currency transfer updates exact balances & halts when rate <= 0',
        () async {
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
          await db
              .into(db.currencies)
              .insert(
                CurrenciesCompanion.insert(
                  code: 'JPY',
                  name: '日元',
                  symbol: '¥',
                  rateToAnchor: '0', // invalid rate <= 0
                  anchorCode: 'CNY',
                ),
              );

          final cnyFrom = await createAccount('招行CNY', 5000);
          final usdTo = await createAccount('美元定存户', 200, currency: 'USD');
          final jpyTo = await createAccount('日元信封', 1000, currency: 'JPY');

          final usdPlanId = await savingsService.savePlan(
            commandId: cmd(),
            draft: SavingsPlanDraft(
              name: '每周100刀',
              planType: SavingsPlanType.fixed,
              cycleType: SavingsCycleType.weekly,
              startDateMs: const LocalCalendarDate(2026, 3, 3).startOfDayMs,
              endDateMs: const LocalCalendarDate(2026, 3, 10).startOfDayMs,
              startMoneyMinor: yuan(100),
              autoPlan: true,
              fromAssetId: cnyFrom,
              toAssetId: usdTo,
            ),
          );

          final jpyPlanId = await savingsService.savePlan(
            commandId: cmd(),
            draft: SavingsPlanDraft(
              name: '日元储蓄',
              planType: SavingsPlanType.fixed,
              cycleType: SavingsCycleType.daily,
              startDateMs: const LocalCalendarDate(2026, 3, 3).startOfDayMs,
              endDateMs: const LocalCalendarDate(2026, 3, 4).startOfDayMs,
              startMoneyMinor: yuan(500),
              autoPlan: true,
              fromAssetId: cnyFrom,
              toAssetId: jpyTo,
            ),
          );

          // Manual check-in on JPY plan with 0 rate throws clean validation Failure
          await expectLater(
            savingsService.checkIn(
              commandId: cmd(),
              planId: jpyPlanId,
              amountMinor: yuan(500),
              recordDateMs: DateTime(2026, 3, 3, 10, 0).millisecondsSinceEpoch,
            ),
            throwsA(isA<Failure>()),
          );

          // runAutoSave on 2026-03-03 executes USD plan (A101 -800 CNY, A103 +100 USD)
          // and cleanly halts JPY plan without writing corrupt records!
          final result = await savingsService.runAutoSave(
            DateTime(2026, 3, 3, 15, 0).millisecondsSinceEpoch,
          );
          expect(result.createdRecordCount, 1);
          expect(result.haltedPlanIds, [jpyPlanId]);

          expect(await balanceOf(cnyFrom), yuan(4200));
          expect(await balanceOf(usdTo), yuan(300));
          expect(await balanceOf(jpyTo), yuan(1000));

          final usdRecords = await savingsQueries.getPlanRecords(usdPlanId);
          expect(usdRecords, hasLength(1));
          final tr =
              await (db.select(db.records)..where(
                    (t) => t.recordId.equals(usdRecords.first.recordId!),
                  ))
                  .getSingle();
          expect(tr.moneyMinor, yuan(800));
          final snap = RecordExtra.parse(tr.extraInfo).currency!;
          expect(snap.sourceCode, 'CNY');
          expect(snap.sourceGross, yuan(800));
          expect(snap.assetCode, 'USD');
          expect(snap.assetNet, yuan(100));

          final updatedUsdPlan = await savingsQueries.getPlan(usdPlanId);
          expect(
            updatedUsdPlan!.nextSaveDate,
            const LocalCalendarDate(2026, 3, 10).startOfDayMs,
          );
          expect(await savingsQueries.getPlanRecords(jpyPlanId), isEmpty);
        },
      );
    },
  );

  group(
    'R3 Natural-day idempotency, mutex serialization & docs/modules/savings-plan.md R6 cancel/unarchive',
    () {
      test(
        'docs/modules/savings-plan.md R3: manual wall-clock check-in + re-enabling autoPlan never double-deducts same day, even under concurrent runAutoSave',
        () async {
          final fromId = await createAccount('活期卡', 1000);
          final toId = await createAccount('存钱罐', 0);

          final planId = await savingsService.savePlan(
            commandId: cmd(),
            draft: SavingsPlanDraft(
              name: '三日挑战',
              planType: SavingsPlanType.incremental,
              cycleType: SavingsCycleType.daily,
              startDateMs: const LocalCalendarDate(2026, 3, 1).startOfDayMs,
              endDateMs: const LocalCalendarDate(2026, 3, 3).startOfDayMs,
              startMoneyMinor: yuan(10),
              incrementalMinor: yuan(5), // slots: 10, 15, 20 -> total 45
              autoPlan: false,
              fromAssetId: fromId,
              toAssetId: toId,
            ),
          );

          // User manually checks in slot 2026-03-02 at wall-clock 12:30:00.000 (not 00:00:00.000!)
          await savingsService.checkIn(
            commandId: cmd(),
            planId: planId,
            amountMinor: yuan(15),
            recordDateMs: DateTime(2026, 3, 2, 12, 30).millisecondsSinceEpoch,
          );
          expect(await balanceOf(fromId), yuan(985));
          expect(await balanceOf(toId), yuan(15));

          // User edits plan to turn autoPlan ON (nextSaveDate resets to 2026-03-01 00:00:00.000)
          await savingsService.savePlan(
            commandId: cmd(),
            planId: planId,
            draft: SavingsPlanDraft(
              name: '三日挑战',
              planType: SavingsPlanType.incremental,
              cycleType: SavingsCycleType.daily,
              startDateMs: const LocalCalendarDate(2026, 3, 1).startOfDayMs,
              endDateMs: const LocalCalendarDate(2026, 3, 3).startOfDayMs,
              startMoneyMinor: yuan(10),
              incrementalMinor: yuan(5),
              autoPlan: true,
              fromAssetId: fromId,
              toAssetId: toId,
            ),
          );

          // Fire 3 concurrent runAutoSave calls on 2026-03-03 across two service instances!
          final nowMs = DateTime(2026, 3, 3, 18, 0).millisecondsSinceEpoch;
          final secondService = SavingsService(db);
          final results = await Future.wait([
            savingsService.runAutoSave(nowMs),
            savingsService.runAutoSave(nowMs),
            secondService.runAutoSave(nowMs),
          ]);

          // Only 2026-03-01 (10) and 2026-03-03 (20) are auto-saved; 2026-03-02 (15) is NOT duplicated!
          final totalCreated = results.fold<int>(
            0,
            (sum, r) => sum + r.createdRecordCount,
          );
          expect(totalCreated, 2);

          final allPlanRecords = await savingsQueries.getPlanRecords(planId);
          expect(allPlanRecords, hasLength(3));
          expect(await balanceOf(fromId), yuan(955));
          expect(await balanceOf(toId), yuan(45));

          final finalPlan = await savingsQueries.getPlan(planId);
          expect(finalPlan!.savedMoneyMinor, yuan(45));
          expect(finalPlan.status, SavingsPlanStatus.archived);
        },
      );

      test(
        'docs/modules/savings-plan.md R6 golden vector: cancelDeposit reverses transfer balances and auto-unarchives status 1 -> 0',
        () async {
          final fromId = await createAccount('转出户', 2000);
          final toId = await createAccount('转入户', 0);

          final planId = await savingsService.savePlan(
            commandId: cmd(),
            draft: SavingsPlanDraft(
              name: '千元目标',
              planType: SavingsPlanType.free,
              startDateMs: const LocalCalendarDate(2026, 3, 1).startOfDayMs,
              customPlanMoneyMinor: yuan(1000),
              fromAssetId: fromId,
              toAssetId: toId,
            ),
          );

          await savingsService.checkIn(
            commandId: cmd(),
            planId: planId,
            amountMinor: yuan(800),
            recordDateMs: DateTime(2026, 3, 1, 10, 0).millisecondsSinceEpoch,
          );
          final rec200Id = await savingsService.checkIn(
            commandId: cmd(),
            planId: planId,
            amountMinor: yuan(200),
            recordDateMs: DateTime(2026, 3, 2, 10, 0).millisecondsSinceEpoch,
          );

          var plan = await savingsQueries.getPlan(planId);
          expect(plan!.savedMoneyMinor, yuan(1000));
          expect(plan.status, SavingsPlanStatus.archived);
          expect(await balanceOf(fromId), yuan(1000));
          expect(await balanceOf(toId), yuan(1000));

          // Cancel the 200.00 deposit -> saved becomes 800.00, status auto-restores to 0!
          await savingsService.cancelDeposit(
            commandId: cmd(),
            planRecordId: rec200Id,
          );

          plan = await savingsQueries.getPlan(planId);
          expect(plan!.savedMoneyMinor, yuan(800));
          expect(plan.status, SavingsPlanStatus.active);
          expect(await balanceOf(fromId), yuan(1200));
          expect(await balanceOf(toId), yuan(800));
          expect(
            await (db.select(
              db.records,
            )..where((t) => t.type.equals(RecordType.transfer))).get(),
            hasLength(1),
          );
        },
      );

      test(
        'docs/modules/savings-plan.md R6, R7, healSavedMoney, setPlanArchived, and deletePlan live-transfer check',
        () async {
          final fromId = await createAccount('钱包A', 1000);
          final toId = await createAccount('钱包B', 0);

          final planId = await savingsService.savePlan(
            commandId: cmd(),
            draft: SavingsPlanDraft(
              name: '测试删除与外部删单',
              planType: SavingsPlanType.free,
              startDateMs: const LocalCalendarDate(2026, 3, 1).startOfDayMs,
              customPlanMoneyMinor: yuan(500),
              fromAssetId: fromId,
              toAssetId: toId,
            ),
          );

          final r1 = await savingsService.checkIn(
            commandId: cmd(),
            planId: planId,
            amountMinor: yuan(100),
            recordDateMs: DateTime(2026, 3, 1, 10, 0).millisecondsSinceEpoch,
          );
          await savingsService.checkIn(
            commandId: cmd(),
            planId: planId,
            amountMinor: yuan(150),
            recordDateMs: DateTime(2026, 3, 2, 10, 0).millisecondsSinceEpoch,
          );
          expect(await balanceOf(fromId), yuan(750));
          expect(await balanceOf(toId), yuan(250));

          // P1-6: Direct LedgerService.deleteRecord on savings check-in transfer is blocked
          final recordsBefore = await savingsQueries.getPlanRecords(planId);
          final r1Row = recordsBefore.firstWhere((r) => r.id == r1);
          await expectLater(
            ledgerService.deleteRecord(
              commandId: cmd(),
              recordId: r1Row.recordId!,
            ),
            throwsA(isA<Failure>()),
          );

          // Simulate legacy/imported DB where r1's transfer row was already missing
          await (db.delete(
            db.records,
          )..where((t) => t.recordId.equals(r1Row.recordId!))).go();
          await (db.update(db.assets)..where((t) => t.id.equals(fromId))).write(
            AssetsCompanion(balanceMinor: Value(yuan(850))),
          );
          await (db.update(db.assets)..where((t) => t.id.equals(toId))).write(
            AssetsCompanion(balanceMinor: Value(yuan(150))),
          );
          expect(await balanceOf(fromId), yuan(850));
          expect(await balanceOf(toId), yuan(150));

          // Cancelling r1 in SavingsService must NOT double-reverse balances!
          await savingsService.cancelDeposit(
            commandId: cmd(),
            planRecordId: r1,
          );
          expect(await balanceOf(fromId), yuan(850));
          expect(await balanceOf(toId), yuan(150));

          // Corrupt saved_money_minor manually and verify healSavedMoney fixes it without changing status
          await savingsService.setPlanArchived(
            commandId: cmd(),
            planId: planId,
            archived: true,
          );
          await (db.update(
            db.moneySavePlans,
          )..where((t) => t.id.equals(planId))).write(
            MoneySavePlansCompanion(savedMoneyMinor: Value(yuan(120))),
          );
          final healed = await savingsService.healSavedMoney(planId);
          expect(healed, yuan(150));
          final healedPlan = await savingsQueries.getPlan(planId);
          expect(healedPlan!.savedMoneyMinor, yuan(150));
          expect(healedPlan.status, SavingsPlanStatus.archived);

          // Delete plan with deleteLinkedTransfers: true -> reverses remaining live 150 transfer!
          await savingsService.deletePlan(
            commandId: cmd(),
            planId: planId,
            deleteLinkedTransfers: true,
          );
          expect(await savingsQueries.getPlan(planId), isNull);
          expect(await savingsQueries.getPlanRecords(planId), isEmpty);
          expect(await balanceOf(fromId), yuan(1000));
          expect(await balanceOf(toId), BigInt.zero);
        },
      );
    },
  );

  group('Low-balance auto-save pause & automatic catch-up', () {
    test(
      'multi-slot runAutoSave tracks live transactional balance, pauses accurately without mutating extra_info, and resumes after top-up',
      () async {
        final fromId = await createAccount('零钱储蓄卡', 150);
        final toId = await createAccount('梦想存钱罐', 0);

        // Default autoPlan without pauseOnLowBalance omits `pause_low_bal`
        final normalPlanId = await savingsService.savePlan(
          commandId: cmd(),
          draft: SavingsPlanDraft(
            name: '普通计划',
            planType: SavingsPlanType.fixed,
            cycleType: SavingsCycleType.daily,
            startDateMs: const LocalCalendarDate(2026, 4, 10).startOfDayMs,
            endDateMs: const LocalCalendarDate(2026, 4, 12).startOfDayMs,
            startMoneyMinor: yuan(10),
            autoPlan: true,
          ),
        );
        final normalPlan = await savingsQueries.getPlan(normalPlanId);
        expect(normalPlan!.extraInfo, '{"curr":"CNY"}');

        // 3 due daily slots of 100.00 each (total 300.00), fromAsset has 150.00
        const day1 = LocalCalendarDate(2026, 3, 1);
        const day2 = LocalCalendarDate(2026, 3, 2);
        const day3 = LocalCalendarDate(2026, 3, 3);
        final planId = await savingsService.savePlan(
          commandId: cmd(),
          draft: SavingsPlanDraft(
            name: '三日定存',
            planType: SavingsPlanType.fixed,
            cycleType: SavingsCycleType.daily,
            startDateMs: day1.startOfDayMs,
            endDateMs: day3.startOfDayMs,
            startMoneyMinor: yuan(100),
            autoPlan: true,
            pauseOnLowBalance: true,
            fromAssetId: fromId,
            toAssetId: toId,
          ),
        );

        final planBefore = await savingsQueries.getPlan(planId);
        final extraBefore = planBefore!.extraInfo;
        expect(SavingsPlanExtra.parse(extraBefore).pauseOnLowBalance, isTrue);

        // Run auto-save on day 3: slot 1 deducts 100 (balance -> 50), slot 2 pauses!
        final run1 = await savingsService.runAutoSave(
          DateTime(2026, 3, 3, 12, 0).millisecondsSinceEpoch,
        );
        expect(run1.createdRecordCount, 1);
        expect(run1.archivedPlanIds, isEmpty);
        expect(run1.haltedPlanIds, isEmpty);
        expect(run1.pausedLowBalancePlanIds, [planId]);

        expect(await balanceOf(fromId), yuan(50));
        expect(await balanceOf(toId), yuan(100));

        final pausedPlan = await savingsQueries.getPlan(planId);
        expect(pausedPlan!.savedMoneyMinor, yuan(100));
        expect(pausedPlan.autoPlan, isTrue);
        expect(pausedPlan.status, SavingsPlanStatus.active);
        expect(pausedPlan.nextSaveDate, day2.startOfDayMs);
        // CRITICAL cloud-sync invariant: extra_info is NEVER mutated on pause!
        expect(pausedPlan.extraInfo, extraBefore);
        expect(await savingsQueries.getPlanRecords(planId), hasLength(1));

        // Repeated runAutoSave while still low balance makes zero new writes
        final run2 = await savingsService.runAutoSave(
          DateTime(2026, 3, 3, 18, 0).millisecondsSinceEpoch,
        );
        expect(run2.createdRecordCount, 0);
        expect(run2.pausedLowBalancePlanIds, [planId]);
        expect(await balanceOf(fromId), yuan(50));
        expect((await savingsQueries.getPlan(planId))!.extraInfo, extraBefore);

        // Top up fromAsset by +200.00 (balance becomes 250.00 >= 200.00 for slots 2 & 3)
        await (db.update(db.assets)..where((t) => t.id.equals(fromId))).write(
          AssetsCompanion(balanceMinor: Value(yuan(250))),
        );

        final run3 = await savingsService.runAutoSave(
          DateTime(2026, 3, 3, 20, 0).millisecondsSinceEpoch,
        );
        expect(run3.createdRecordCount, 2);
        expect(run3.pausedLowBalancePlanIds, isEmpty);
        expect(run3.archivedPlanIds, [planId]);

        expect(await balanceOf(fromId), yuan(50));
        expect(await balanceOf(toId), yuan(300));
        expect(await savingsQueries.getPlanRecords(planId), hasLength(3));
        final finished = await savingsQueries.getPlan(planId);
        expect(finished!.status, SavingsPlanStatus.archived);
        expect(finished.savedMoneyMinor, yuan(300));
      },
    );

    test(
      'cross-currency low-balance pause compares quoted fromMinor, and credit / unbound plans are never blocked',
      () async {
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

        final cnyLowFrom = await createAccount('人民币卡', 700);
        final usdTo = await createAccount('美元储蓄', 0, currency: 'USD');
        final creditFrom = await ledgerService.createAsset(
          commandId: cmd(),
          name: '信用卡',
          type: AssetType.credit,
          initial: Money.minor(-yuan(300)),
        );
        final cnyTo = await createAccount('人民币罐', 0);

        const day1 = LocalCalendarDate(2026, 3, 1);
        const day2 = LocalCalendarDate(2026, 3, 2);

        // 1. Cross-currency USD plan (100 USD = 800 CNY > 700 CNY balance -> pause)
        final usdPlanId = await savingsService.savePlan(
          commandId: cmd(),
          draft: SavingsPlanDraft(
            name: '美元定存',
            planType: SavingsPlanType.fixed,
            cycleType: SavingsCycleType.daily,
            startDateMs: day1.startOfDayMs,
            endDateMs: day2.startOfDayMs,
            startMoneyMinor: yuan(100),
            autoPlan: true,
            pauseOnLowBalance: true,
            fromAssetId: cnyLowFrom,
            toAssetId: usdTo,
          ),
        );

        // 2. Credit account fromAsset (negative balance -300 -> NOT blocked!)
        final creditPlanId = await savingsService.savePlan(
          commandId: cmd(),
          draft: SavingsPlanDraft(
            name: '信用划转计划',
            planType: SavingsPlanType.fixed,
            cycleType: SavingsCycleType.daily,
            startDateMs: day1.startOfDayMs,
            endDateMs: day1.startOfDayMs,
            startMoneyMinor: yuan(100),
            autoPlan: true,
            pauseOnLowBalance: true,
            fromAssetId: creditFrom,
            toAssetId: cnyTo,
          ),
        );

        // 3. Unbound pure check-in plan -> NOT blocked!
        final unboundPlanId = await savingsService.savePlan(
          commandId: cmd(),
          draft: SavingsPlanDraft(
            name: '纯打卡计划',
            planType: SavingsPlanType.fixed,
            cycleType: SavingsCycleType.daily,
            startDateMs: day1.startOfDayMs,
            endDateMs: day1.startOfDayMs,
            startMoneyMinor: yuan(50),
            autoPlan: true,
            pauseOnLowBalance: true,
          ),
        );

        final res = await savingsService.runAutoSave(
          DateTime(2026, 3, 1, 10, 0).millisecondsSinceEpoch,
        );
        expect(res.pausedLowBalancePlanIds, [usdPlanId]);
        expect(res.createdRecordCount, 2);
        expect(res.archivedPlanIds, containsAll([creditPlanId, unboundPlanId]));

        // USD plan untouched; credit & unbound succeeded
        expect(await balanceOf(cnyLowFrom), yuan(700));
        expect(await balanceOf(usdTo), BigInt.zero);
        expect(await balanceOf(creditFrom), -yuan(400));
        expect(await balanceOf(cnyTo), yuan(100));
        expect(
          (await savingsQueries.getPlan(unboundPlanId))!.savedMoneyMinor,
          yuan(50),
        );

        // Manual check-in on paused USD plan is still allowed at any time
        await savingsService.checkIn(
          commandId: cmd(),
          planId: usdPlanId,
          amountMinor: yuan(100),
          recordDateMs: DateTime(2026, 3, 1, 15, 0).millisecondsSinceEpoch,
        );
        expect(await balanceOf(cnyLowFrom), -yuan(100));
        expect(await balanceOf(usdTo), yuan(100));
        final afterManual = await savingsQueries.getPlan(usdPlanId);
        expect(afterManual!.nextSaveDate, day2.startOfDayMs);

        // Switching pauseOnLowBalance off removes pause_low_bal from extra_info
        await savingsService.savePlan(
          commandId: cmd(),
          planId: usdPlanId,
          draft: SavingsPlanDraft(
            name: '美元定存',
            planType: SavingsPlanType.fixed,
            cycleType: SavingsCycleType.daily,
            startDateMs: day1.startOfDayMs,
            endDateMs: day2.startOfDayMs,
            startMoneyMinor: yuan(100),
            autoPlan: true,
            pauseOnLowBalance: false,
            fromAssetId: cnyLowFrom,
            toAssetId: usdTo,
          ),
        );
        final afterEdit = await savingsQueries.getPlan(usdPlanId);
        expect(afterEdit!.extraInfo, '{"curr":"USD"}');
      },
    );
  });
}
