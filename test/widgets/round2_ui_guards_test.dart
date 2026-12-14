import 'package:drift/drift.dart'
    show BooleanExpressionOperators, Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/debt/debt_service.dart';
import 'package:tallyisle/data/deposit/fixed_deposit_service.dart';
import 'package:tallyisle/data/installment/installment_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/savings/savings_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart' show RateTable;
import 'package:tallyisle/domain/rules/currency_rates.dart';
import 'package:tallyisle/domain/rules/debt_rules.dart';
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/domain/rules/installment_rules.dart';
import 'package:tallyisle/domain/rules/receipt_diy_rules.dart';
import 'package:tallyisle/domain/rules/savings_plan.dart';
import 'package:tallyisle/features/assets/asset_detail_page.dart';
import 'package:tallyisle/features/assets/asset_editor_page.dart';
import 'package:tallyisle/features/calendar/calendar_page.dart';
import 'package:tallyisle/features/common/tally_form_fields.dart';
import 'package:tallyisle/features/home/home_page.dart';
import 'package:tallyisle/features/receipt/record_receipt_dialog.dart';
import 'package:tallyisle/features/records/record_detail_page.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Widget buildApp(Widget child, AppDatabase db) => ProviderScope(
    retry: (_, _) => null,
    overrides: [databaseProvider.overrideWith((ref) async => db)],
    child: MaterialApp(home: child),
  );

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets(
    'P2-5: AssetDetailPage (/assets/:id) on debt account hides adjust balance, routes settle to DebtService.settleDebt (manualSettled), and displays non-zero principal in recon mode',
    (tester) async {
      final nowMs = DateTime(2026, 7, 15, 10, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);

      late int debtId;
      await tester.runAsync(() async {
        final cashId = await ledger.createAsset(
          commandId: 'mk-cash',
          name: '现金户',
          initial: Money.parse('1000.00'),
        );
        debtId = await debtSvc.createDebt(
          commandId: 'mk-debt',
          subType: AssetType.debtBorrow,
          name: '张三借款',
          principal: Money.parse('600.00'),
          fundingAssetId: cashId,
          bookId: defaultBookId,
          startDate: nowMs,
        );
        await debtSvc.recordRepayment(
          commandId: 'repay-debt-1',
          debtId: debtId,
          principal: Money.parse('200.00'),
          fundingAssetId: cashId,
          bookId: defaultBookId,
          operateDate: nowMs + 60000,
        );
      });

      await tester.pumpWidget(buildApp(AssetDetailPage(assetId: debtId), db));
      await settle(tester);

      // Enable reconciliation mode and verify non-zero principal running balance & header
      await tester.tap(find.byKey(const Key('reconciliation-switch')));
      await settle(tester);
      expect(find.text('本金增加 600.00  本金归还 200.00'), findsOneWidget);
      expect(find.text('剩余本金：400.00'), findsOneWidget);
      expect(find.text('剩余本金：600.00'), findsOneWidget);

      // Open top-right menu: '调整余额' (menu-adjust) must be absent on debt!
      await tester.tap(find.byKey(const Key('asset-menu')));
      await settle(tester);
      expect(find.byKey(const Key('menu-adjust')), findsNothing);
      expect(find.text('标记为已结清'), findsOneWidget);

      await tester.tap(find.text('标记为已结清'));
      await settle(tester);

      // Verify DebtService.settleDebt ran: status == settled AND LoanInfo.manualSettled == true!
      await tester.runAsync(() async {
        final row = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(debtId))).getSingle();
        expect(row.status, AssetStatus.settled);
        expect(row.balanceMinor, BigInt.zero);
        final loanInfo = LoanInfo.parse(row.loanInfo);
        expect(loanInfo.manualSettled, isTrue);
      });

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'P3-2 & P3-5: AssetEditorPage filters debt/inactive from default repayment picker, and CalendarPage scopes repayment badge to current book',
    (tester) async {
      final now = DateTime.now();
      final nowMs = now.millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);
      final catSvc = CatalogService(db);

      late int creditBook2Id;
      await tester.runAsync(() async {
        final activeBankId = await ledger.createAsset(
          commandId: 'mk-active-bank',
          name: '正常储蓄卡',
          initial: Money.parse('5000.00'),
        );
        final settledBankId = await ledger.createAsset(
          commandId: 'mk-settled-bank',
          name: '已结清旧卡',
          initial: Money.parse('0.00'),
        );
        await ledger.setAssetStatus(
          commandId: 'settle-old-bank',
          assetId: settledBankId,
          status: AssetStatus.settled,
        );
        await debtSvc.createDebt(
          commandId: 'mk-debt-filter',
          subType: AssetType.debtLend,
          name: '李四借出',
          principal: Money.parse('300.00'),
          fundingAssetId: activeBankId,
          bookId: defaultBookId,
          startDate: nowMs,
        );

        final book2Id = await catSvc.createBook(
          commandId: 'mk-book-2',
          name: '专属副账本',
        );
        creditBook2Id = await ledger.createAsset(
          commandId: 'mk-credit-b2',
          name: '副账本信用卡',
          type: AssetType.credit,
          initial: Money.zero(),
          limit: Money.parse('20000.00'),
          creditInfo:
              (CreditInfo()
                    ..billDay = 1
                    ..repaymentDay = 15)
                  .encode(),
        );
        await db
            .into(db.assetBooks)
            .insert(
              AssetBooksCompanion.insert(
                assetId: creditBook2Id,
                bookId: book2Id,
              ),
            );
      });

      // 1. P3-2: Edit credit card -> default repayment picker only lists active non-debt funding accounts
      await tester.pumpWidget(
        buildApp(AssetEditorPage(assetId: creditBook2Id), db),
      );
      await settle(tester);

      final repaySelectFinder = find.byWidgetPredicate(
        (w) => w is TallySelectField<int> && w.label == '默认还款账户（可选）',
      );
      expect(repaySelectFinder, findsOneWidget);
      final selectWidget = tester.widget<TallySelectField<int>>(
        repaySelectFinder,
      );
      final optionLabels = selectWidget.options.map((o) => o.label).toList();
      expect(optionLabels, contains('正常储蓄卡'));
      expect(optionLabels, isNot(contains('已结清旧卡')));
      expect(optionLabels, isNot(contains('李四借出')));

      // 2. P3-5: CalendarPage on defaultBookId (Book 1) must NOT show '还' badge from Book 2 exclusive credit card!
      await tester.pumpWidget(buildApp(const CalendarPage(), db));
      await settle(tester);
      expect(find.text('还'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'P1-5 & P1-6: RecordDetailPage hides Key(delete) on early-settled installment bill and savings check-in transfer',
    (tester) async {
      final nowMs = DateTime(2026, 8, 10, 10, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final ledger = LedgerService(db);
      final instSvc = InstallmentService(db);
      final savSvc = SavingsService(db);

      late String earlySettledRecId;
      late String savingsTransferRecId;
      await tester.runAsync(() async {
        final cashId = await ledger.createAsset(
          commandId: 'mk-cash-rd',
          name: '储蓄户',
          initial: Money.parse('10000.00'),
        );
        final creditId = await ledger.createAsset(
          commandId: 'mk-credit-rd',
          name: '分期卡',
          type: AssetType.credit,
          initial: Money.zero(),
          limit: Money.parse('30000.00'),
          creditInfo:
              (CreditInfo()
                    ..billDay = 5
                    ..repaymentDay = 20)
                  .encode(),
        );
        final foodCat = (await (db.select(
          db.recordCategories,
        )..where((t) => t.name.equals('餐饮'))).get()).first;

        final instId = await instSvc.createInstallment(
          commandId: 'mk-inst-rd',
          draft: InstallmentDraft(
            name: '测试分期',
            catId: foodCat.id,
            principal: Money.parse('600.00'),
            periods: 6,
            charge: Money.zero(),
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.lastPeriod,
            startDateMs: DateTime(2026, 8, 1, 9, 0).millisecondsSinceEpoch,
            assetId: creditId,
            bookId: defaultBookId,
            principalCounted: true,
            interestCounted: false,
          ),
        );
        await instSvc.postPeriod(
          commandId: 'post-inst-rd-1',
          installmentId: instId,
          period: 1,
        );
        final settledIds = await instSvc.settleEarly(
          commandId: 'settle-inst-rd',
          installmentId: instId,
          settlementFee: Money.zero(),
        );
        earlySettledRecId = settledIds.single;

        final goalAssetId = await ledger.createAsset(
          commandId: 'mk-goal-rd',
          name: '心愿金',
          initial: Money.zero(),
        );
        final planId = await savSvc.savePlan(
          commandId: 'mk-sav-rd',
          draft: SavingsPlanDraft(
            name: '存钱测试',
            planType: SavingsPlanType.free,
            cycleType: SavingsCycleType.free,
            startDateMs: DateTime(2026, 8, 1).millisecondsSinceEpoch,
            endDateMs: DateTime(2026, 12, 31).millisecondsSinceEpoch,
            customPlanMoneyMinor: BigInt.from(100000),
            fromAssetId: cashId,
            toAssetId: goalAssetId,
            bookId: defaultBookId,
          ),
        );
        final savRecRowId = await savSvc.checkIn(
          commandId: 'dep-sav-rd',
          planId: planId,
          amountMinor: BigInt.from(10000),
          recordDateMs: nowMs,
        );
        final savPlanRec = await (db.select(
          db.moneySavePlanRecords,
        )..where((t) => t.id.equals(savRecRowId))).getSingle();
        savingsTransferRecId = savPlanRec.recordId!;
      });

      await tester.pumpWidget(
        buildApp(RecordDetailPage(recordId: earlySettledRecId), db),
      );
      await settle(tester);
      expect(find.byKey(const Key('delete')), findsNothing);

      await tester.pumpWidget(
        buildApp(RecordDetailPage(recordId: savingsTransferRecId), db),
      );
      await settle(tester);
      expect(find.byKey(const Key('delete')), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'P1-3: TallyIsleApp evicts pushed imperative dangling detail routes while preserving /workspace shell, and falls back to router.go beyond 8 stacked pops',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final nowMs = DateTime(2026, 9, 1, 10, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester);

      GoRouter currentRouter() =>
          GoRouter.of(tester.element(find.byType(Navigator).first));

      // 1. Navigate to `/workspace?target=%2Fdebts` and push a dangling `/debts/999999`
      currentRouter().go('/workspace?target=%2Fdebts');
      await settle(tester);
      // ignore: unawaited_futures
      currentRouter().push('/debts/999999');
      await settle(tester);
      expect(currentRouter().canPop(), isTrue);

      db.notifyDatabaseReplaced(isFullReplace: true);
      await settle(tester);

      // Imperative route was popped, keeping underlying `/workspace?target=%2Fdebts` intact!
      expect(currentRouter().canPop(), isFalse);
      expect(
        currentRouter().routeInformationProvider.value.uri.toString(),
        '/workspace?target=%2Fdebts',
      );

      // 2. Stack 9 dangling imperative `/record/ghost-i` routes (> maxPopAttempts = 8)
      for (var i = 1; i <= 9; i++) {
        // ignore: unawaited_futures
        currentRouter().push('/record/ghost-$i');
        await tester.pump(const Duration(milliseconds: 20));
      }
      await settle(tester);
      expect(currentRouter().canPop(), isTrue);

      db.notifyDatabaseReplaced(isFullReplace: true);
      await settle(tester);

      // After 8 pops, fallback `router.go('/')` resets cleanly with zero dangling routes left!
      expect(currentRouter().canPop(), isFalse);
      expect(currentRouter().routeInformationProvider.value.uri.path, '/');

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    },
  );

  testWidgets(
    'P1-5 & P1-6: Desktop HomePage context menu disables delete on early-settled (incl. legacy null settledPeriod), savings check-in, FD bills, and deduction-settled deposit principals while keeping deduction & normal bills deletable',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final now = DateTime.now();
      final anchorMs = DateTime(
        now.year,
        now.month,
        now.day,
        12,
        0,
      ).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => anchorMs);
      final ledger = LedgerService(db);
      final instSvc = InstallmentService(db);
      final savSvc = SavingsService(db);
      final fdSvc = FixedDepositService(db);
      final debtSvc = DebtService(db);

      late String earlySettledRecId;
      late String legacyEarlyInstRecId;
      late String savingsTransferRecId;
      late String fdTransferRecId;
      late int depositDebtId;
      late String depositPayRecId;
      late String depositRefundRecId;
      late String depositDeductionRecId;
      late String normalExpenseRecId;

      await tester.runAsync(() async {
        final cashId = await ledger.createAsset(
          commandId: 'hm-cash',
          name: '现金储蓄卡',
          initial: Money.parse('20000.00'),
        );
        final creditId = await ledger.createAsset(
          commandId: 'hm-credit',
          name: '分期信用卡',
          type: AssetType.credit,
          initial: Money.zero(),
          limit: Money.parse('30000.00'),
        );
        final goalId = await ledger.createAsset(
          commandId: 'hm-goal',
          name: '旅行基金',
          initial: Money.zero(),
        );
        final fdHostId = await ledger.createAsset(
          commandId: 'hm-fd-host',
          name: '定期存款户',
          initial: Money.zero(),
        );
        final foodCat = (await (db.select(
          db.recordCategories,
        )..where((t) => t.name.equals('餐饮'))).get()).first;

        // 1. Early-settled installment with settledPeriod
        final inst1 = await instSvc.createInstallment(
          commandId: 'hm-inst-1',
          draft: InstallmentDraft(
            name: '耳机分期',
            catId: foodCat.id,
            principal: Money.parse('600.00'),
            periods: 6,
            charge: Money.zero(),
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.lastPeriod,
            startDateMs: anchorMs - 5000,
            assetId: creditId,
            bookId: defaultBookId,
          ),
        );
        await instSvc.postPeriod(
          commandId: 'hm-inst-1-p1',
          installmentId: inst1,
          period: 1,
        );
        earlySettledRecId = (await instSvc.settleEarly(
          commandId: 'hm-inst-1-settle',
          installmentId: inst1,
          settlementFee: Money.zero(),
        )).single;

        // 2. Legacy settled_early == true WITHOUT settled_period -> all periods locked!
        final inst2 = await instSvc.createInstallment(
          commandId: 'hm-inst-2',
          draft: InstallmentDraft(
            name: '旧版早结分期',
            catId: foodCat.id,
            principal: Money.parse('300.00'),
            periods: 3,
            charge: Money.zero(),
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.lastPeriod,
            startDateMs: anchorMs - 4000,
            assetId: creditId,
            bookId: defaultBookId,
          ),
        );
        legacyEarlyInstRecId = (await instSvc.postPeriod(
          commandId: 'hm-inst-2-p1',
          installmentId: inst2,
          period: 1,
        )).single;
        final legacyExi = (InstallmentExtra()..settledEarly = true).encode();
        await (db.update(db.installments)..where((t) => t.id.equals(inst2)))
            .write(InstallmentsCompanion(exi: Value(legacyExi)));

        // 3. Savings check-in transfer
        final savPlanId = await savSvc.savePlan(
          commandId: 'hm-sav-plan',
          draft: SavingsPlanDraft(
            name: '桌面存钱',
            planType: SavingsPlanType.free,
            cycleType: SavingsCycleType.free,
            startDateMs: DateTime(
              now.year,
              now.month,
              1,
            ).millisecondsSinceEpoch,
            endDateMs: DateTime(
              now.year + 1,
              now.month,
              1,
            ).millisecondsSinceEpoch,
            customPlanMoneyMinor: BigInt.from(100000),
            fromAssetId: cashId,
            toAssetId: goalId,
            bookId: defaultBookId,
          ),
        );
        final savRowId = await savSvc.checkIn(
          commandId: 'hm-sav-checkin',
          planId: savPlanId,
          amountMinor: BigInt.from(10000),
          recordDateMs: anchorMs - 2000,
        );
        savingsTransferRecId = (await (db.select(
          db.moneySavePlanRecords,
        )..where((t) => t.id.equals(savRowId))).getSingle()).recordId!;

        // 4. Fixed deposit Mode A transfer bill
        await fdSvc.createDeposit(
          commandId: 'hm-fd-create',
          draft: FixedDepositDraft(
            targetAssetId: fdHostId,
            principal: Money.parse('2000.00'),
            fromAssetId: cashId,
            annualRate: percentToAnnualRate('2.5'),
            periodUnit: DepositPeriodUnit.year,
            periodCount: 1,
            depositDate: anchorMs - 1000,
            bookId: defaultBookId,
            remark: '一年期定存',
          ),
        );
        final fdHostRow = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(fdHostId))).getSingle();
        fdTransferRecId = decodeFixedDepositList(
          fdHostRow.fixedDepositInfo,
        ).single.transferRecordId!;

        // 5. Deduction-settled deposit: principal records (`交押金` / `退押金`) locked,
        // deduction expense record (`ded_rid`) deletable!
        depositDebtId = await debtSvc.createDebt(
          commandId: 'hm-dep-create',
          subType: AssetType.debtLend,
          name: '桌面租房押金',
          principal: Money.parse('2000.00'),
          bookId: defaultBookId,
          startDate: anchorMs - 800,
          fundingAssetId: cashId,
          countedInNetWorth: false,
          isDeposit: true,
        );
        depositDeductionRecId = await debtSvc.settleDeposit(
          commandId: 'hm-dep-settle',
          debtId: depositDebtId,
          refundPrincipal: Money.parse('1800.00'),
          operateDate: anchorMs - 500,
          bookId: defaultBookId,
          fundingAssetId: cashId,
          recordDiffAsExpense: true,
          expenseCategoryId: foodCat.id,
          remark: '退租水电扣损',
        );
        final depPrincipals =
            await (db.select(db.records)..where(
                  (t) =>
                      t.fromAssetId.equals(depositDebtId) |
                      t.toAssetId.equals(depositDebtId),
                ))
                .get();
        depositPayRecId = depPrincipals
            .singleWhere((r) => r.type == RecordType.lendOut)
            .recordId;
        depositRefundRecId = depPrincipals
            .singleWhere((r) => r.type == RecordType.collect)
            .recordId;

        // 6. Normal deletable expense bill
        normalExpenseRecId = await ledger.saveRecord(
          commandId: 'hm-normal-exp',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('38.00'),
            bookId: defaultBookId,
            recordTime: anchorMs,
            categoryId: foodCat.id,
            assetId: cashId,
            remark: '普通午餐',
          ),
        );
      });

      final router = GoRouter(
        initialLocation: '/',
        routes: [GoRoute(path: '/', builder: (_, _) => const HomePage())],
      );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp.router(routerConfig: router),
          ),
        ),
      );
      await settle(tester);

      Future<bool> checkDeleteMenuEnabled(String recordId) async {
        final rowFinder = find.byKey(Key('record-$recordId'));
        await tester.ensureVisible(rowFinder);
        await settle(tester);
        await tester.tap(rowFinder, buttons: kSecondaryMouseButton);
        await settle(tester);
        final item = tester.widget<PopupMenuItem<Object?>>(
          find.ancestor(
            of: find.text('删除').last,
            matching: find.byWidgetPredicate((w) => w is PopupMenuItem),
          ),
        );
        final enabled = item.enabled;
        Navigator.of(tester.element(rowFinder)).pop();
        await settle(tester);
        return enabled;
      }

      expect(await checkDeleteMenuEnabled(earlySettledRecId), isFalse);
      expect(await checkDeleteMenuEnabled(legacyEarlyInstRecId), isFalse);
      expect(await checkDeleteMenuEnabled(savingsTransferRecId), isFalse);
      expect(await checkDeleteMenuEnabled(fdTransferRecId), isFalse);
      expect(await checkDeleteMenuEnabled(depositPayRecId), isFalse);
      expect(await checkDeleteMenuEnabled(depositRefundRecId), isFalse);
      expect(await checkDeleteMenuEnabled(depositDeductionRecId), isTrue);
      expect(await checkDeleteMenuEnabled(normalExpenseRecId), isTrue);

      // Reopening the deposit removes the deduction bill and unlocks principal deletion!
      await tester.runAsync(
        () => debtSvc.reopenDebt(
          commandId: 'hm-dep-reopen',
          debtId: depositDebtId,
        ),
      );
      await settle(tester);
      expect(await checkDeleteMenuEnabled(depositPayRecId), isTrue);
      expect(await checkDeleteMenuEnabled(depositRefundRecId), isTrue);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      router.dispose();
      await tester.runAsync(db.close);
    },
  );

  testWidgets(
    'P2-1 Receipt completeness: cross-currency transfer arrival & target currency line, foreign-currency debt {5,6,7,8,10} currency/symbol, and account-less type=10 interest account line',
    (tester) async {
      final nowMs = DateTime(2026, 9, 10, 14, 30).millisecondsSinceEpoch;

      // 1. Pure buildReceiptViewModel checks for cross-currency transfer (custom arrival & discounted EUR->USD)
      final fxRates = RateTable.usable([
        (code: 'USD', rateToAnchor: rateToAnchorFromPrice('7.20')),
        (code: 'EUR', rateToAnchor: rateToAnchorFromPrice('8.00')),
      ]);
      final cnyToUsdSnap = transferSnapshot(
        source: 'CNY',
        actualOutMinor: BigInt.from(72000),
        target: 'USD',
        targetInMinor: BigInt.from(12000), // custom $120.00 arrival
        rates: fxRates,
        strict: true,
      )!;
      final cnyToUsdVm = buildReceiptViewModel(
        recordId: 'tr-cny-usd-1',
        type: RecordType.transfer,
        subType: RecordDirection.none,
        moneyMinor: BigInt.from(72000),
        recordTimeMs: nowMs,
        bookName: '日常账本',
        categoryLabel: '',
        accountLabel: '人民币卡 → 美元卡',
        currencyCode: 'CNY',
        targetCurrencyCode: 'USD',
        extra: RecordExtra()..currency = cnyToUsdSnap,
      );
      expect(cnyToUsdVm.currencyCode, 'CNY');
      expect(cnyToUsdVm.amountText, '720.00');
      expect(
        cnyToUsdVm.lines.any(
          (l) => l.label == '转入到账' && l.value == 'USD 120.00',
        ),
        isTrue,
      );
      expect(cnyToUsdVm.lines.any((l) => l.label == '外币原额'), isFalse);

      final eurToUsdDiscSnap = transferSnapshot(
        source: 'EUR',
        actualOutMinor: BigInt.from(9000),
        target: 'USD',
        targetInMinor: BigInt.from(11000),
        discountMinor: BigInt.from(1000),
        rates: fxRates,
        strict: true,
      )!;
      final eurToUsdVm = buildReceiptViewModel(
        recordId: 'tr-eur-usd-disc',
        type: RecordType.transfer,
        subType: RecordDirection.none,
        moneyMinor: BigInt.from(9000),
        discountMinor: BigInt.from(1000),
        recordTimeMs: nowMs,
        bookName: '日常账本',
        categoryLabel: '',
        accountLabel: '欧元卡 → 美元卡',
        currencyCode: 'EUR',
        targetCurrencyCode: 'USD',
        extra: RecordExtra()..currency = eurToUsdDiscSnap,
      );
      expect(eurToUsdVm.currencyCode, 'EUR');
      expect(
        eurToUsdVm.lines.any(
          (l) => l.label == '应付 / 优惠' && l.value == '100.00 / -10.00',
        ),
        isTrue,
      );
      expect(
        eurToUsdVm.lines.any(
          (l) => l.label == '转入到账' && l.value == 'USD 110.00',
        ),
        isTrue,
      );

      // 2. End-to-end RecordReceiptDialog widget checks on real DB records:
      //    cross-currency transfer + foreign-currency debt {5,6,7,8,10} + account-less type=10
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final ledger = LedgerService(db);
      final ccySvc = CurrencyService(db);
      final debtSvc = DebtService(db);

      late String trRecId;
      late String borrowRecId;
      late String lendRecId;
      late String repayRecId;
      late String collectRecId;
      late String fundedIntRecId;
      late String debtOnlyIntRecId;
      late String bareNoAccountIntRecId;
      late String depPayRecId;
      late String depRefundRecId;

      await tester.runAsync(() async {
        await ccySvc.saveCurrency(
          commandId: 'rc-ccy-usd',
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        await ccySvc.saveCurrency(
          commandId: 'rc-ccy-eur',
          code: 'EUR',
          name: '欧元',
          symbol: '€',
          price: '8.00',
        );
        await ccySvc.saveCurrency(
          commandId: 'rc-ccy-gbp',
          code: 'GBP',
          name: '英镑',
          symbol: '£',
          price: '9.00',
        );
        final cnyAcc = await ledger.createAsset(
          commandId: 'rc-cny',
          name: '人民币主卡',
          initial: Money.parse('10000.00'),
        );
        final usdAcc = await ledger.createAsset(
          commandId: 'rc-usd',
          name: '美元储蓄卡',
          currency: 'USD',
          initial: Money.parse('500.00', currency: 'USD'),
        );
        final eurAcc = await ledger.createAsset(
          commandId: 'rc-eur',
          name: '欧元卡',
          currency: 'EUR',
          initial: Money.parse('1000.00', currency: 'EUR'),
        );
        final gbpAcc = await ledger.createAsset(
          commandId: 'rc-gbp',
          name: '英镑卡',
          currency: 'GBP',
          initial: Money.parse('1000.00', currency: 'GBP'),
        );

        // (a) Cross-currency transfer CNY -> USD
        trRecId = await ledger.saveRecord(
          commandId: 'rc-tr-fx',
          draft: RecordDraft(
            type: RecordType.transfer,
            money: Money.parse('720.00'),
            bookId: defaultBookId,
            recordTime: nowMs,
            fromAssetId: cnyAcc,
            toAssetId: usdAcc,
            extra: RecordExtra()..currency = cnyToUsdSnap,
          ),
        );

        // (b) Foreign-currency debt bills: {5, 6, 7, 8, 10}
        final usdBorrowDebtId = await debtSvc.createDebt(
          commandId: 'rc-debt-borrow',
          subType: AssetType.debtBorrow,
          name: '美元借款',
          currency: 'USD',
          principal: Money.parse('100.00', currency: 'USD'),
          fundingAssetId: eurAcc,
          fundingAmount: Money.parse('90.00', currency: 'EUR'),
          bookId: defaultBookId,
          startDate: nowMs - 10000,
        );
        borrowRecId =
            (await (db.select(db.records)
                      ..where((t) => t.type.equals(RecordType.borrowIn)))
                    .getSingle())
                .recordId;

        repayRecId = await debtSvc.recordRepayment(
          commandId: 'rc-debt-repay',
          debtId: usdBorrowDebtId,
          principal: Money.parse('50.00', currency: 'USD'),
          fundingAssetId: eurAcc,
          fundingPrincipalAmount: Money.parse('45.00', currency: 'EUR'),
          discount: Money.parse('5.00', currency: 'EUR'),
          interest: Money.parse('5.00', currency: 'USD'),
          fundingInterestAmount: Money.parse('4.50', currency: 'EUR'),
          bookId: defaultBookId,
          operateDate: nowMs - 8000,
        );
        fundedIntRecId =
            (await (db.select(db.records)..where(
                      (t) =>
                          t.type.equals(RecordType.debtInterest) &
                          t.fromAssetId.equals(eurAcc),
                    ))
                    .getSingle())
                .recordId;

        final usdLendDebtId = await debtSvc.createDebt(
          commandId: 'rc-debt-lend',
          subType: AssetType.debtLend,
          name: '美元借出',
          currency: 'USD',
          principal: Money.parse('100.00', currency: 'USD'),
          fundingAssetId: gbpAcc,
          fundingAmount: Money.parse('80.00', currency: 'GBP'),
          bookId: defaultBookId,
          startDate: nowMs - 6000,
        );
        lendRecId =
            (await (db.select(
                  db.records,
                )..where((t) => t.type.equals(RecordType.lendOut))).getSingle())
                .recordId;

        collectRecId = await debtSvc.recordRepayment(
          commandId: 'rc-debt-collect',
          debtId: usdLendDebtId,
          principal: Money.parse('50.00', currency: 'USD'),
          fundingAssetId: eurAcc,
          fundingPrincipalAmount: Money.parse('45.00', currency: 'EUR'),
          bookId: defaultBookId,
          operateDate: nowMs - 4000,
        );

        // Account-less type=10 interest linked only to USD debt (`fromAssetId = -1, toAssetId = usdBorrowDebtId`)
        // AND legacy null-snapshot variant
        debtOnlyIntRecId = 'rc-int-debt-only';
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: debtOnlyIntRecId,
                type: RecordType.debtInterest,
                subType: const Value(RecordDirection.expense),
                moneyMinor: BigInt.from(1234),
                recordTime: nowMs - 2000,
                fromAssetId: const Value(noRef),
                toAssetId: Value(usdBorrowDebtId),
                accountBookId: defaultBookId,
              ),
            );

        // Completely account-less type=10 interest (`from = -1, to = -1, asset = -1`)
        bareNoAccountIntRecId = 'rc-int-bare';
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: bareNoAccountIntRecId,
                type: RecordType.debtInterest,
                subType: const Value(RecordDirection.income),
                moneyMinor: BigInt.from(567),
                recordTime: nowMs - 1000,
                fromAssetId: const Value(noRef),
                toAssetId: const Value(noRef),
                assetId: const Value(noRef),
                accountBookId: defaultBookId,
                extraInfo: Value(
                  (RecordExtra()
                        ..currency = CurrencySnapshot(
                          sourceCode: 'USD',
                          sourceGross: BigInt.from(567),
                          assetCode: 'USD',
                          assetNet: BigInt.from(567),
                          baseCode: 'CNY',
                          baseAmount: BigInt.from(4082),
                        ))
                      .encode(),
                ),
              ),
            );

        final cnyCard = await ledger.createAsset(
          commandId: 'rcpt-dep-bank',
          name: '押金储蓄卡',
          initial: Money.parse('5000.00'),
        );
        final depId = await debtSvc.createDebt(
          commandId: 'rcpt-dep-create',
          subType: AssetType.debtLend,
          name: '长租公寓押金',
          principal: Money.parse('2000.00'),
          bookId: defaultBookId,
          startDate: nowMs,
          fundingAssetId: cnyCard,
          isDeposit: true,
        );
        depRefundRecId = await debtSvc.recordRepayment(
          commandId: 'rcpt-dep-refund',
          debtId: depId,
          principal: Money.parse('500.00'),
          operateDate: nowMs + 60000,
          bookId: defaultBookId,
          fundingAssetId: cnyCard,
        );
        final depRows =
            await (db.select(db.records)..where(
                  (t) =>
                      t.fromAssetId.equals(depId) | t.toAssetId.equals(depId),
                ))
                .get();
        depPayRecId = depRows
            .singleWhere((r) => r.type == RecordType.lendOut)
            .recordId;
      });

      Future<void> pumpReceipt(String id) async {
        await tester.pumpWidget(
          buildApp(Scaffold(body: RecordReceiptDialog(recordId: id)), db),
        );
        await settle(tester);
      }

      // Verify (a): cross-currency transfer receipt
      await pumpReceipt(trRecId);
      expect(find.text('CNY'), findsOneWidget);
      expect(find.text('720.00'), findsOneWidget);
      expect(find.text('转入到账'), findsOneWidget);
      expect(find.text('USD 120.00'), findsOneWidget);
      expect(find.text('外币原额'), findsNothing);

      // Verify (b.1): type=5 borrowIn (EUR funding for USD debt)
      await pumpReceipt(borrowRecId);
      expect(find.text('EUR'), findsOneWidget);
      expect(find.text('90.00'), findsOneWidget);
      expect(find.text('借贷本金'), findsOneWidget);
      expect(find.text('USD 100.00'), findsOneWidget);

      // Verify (b.2): type=6 lendOut (GBP funding for USD debt)
      await pumpReceipt(lendRecId);
      expect(find.text('GBP'), findsOneWidget);
      expect(find.text('80.00'), findsOneWidget);
      expect(find.text('借贷本金'), findsOneWidget);
      expect(find.text('USD 100.00'), findsOneWidget);

      // Verify (b.3): type=7 repay with discount (EUR funding for USD debt)
      await pumpReceipt(repayRecId);
      expect(find.text('EUR'), findsOneWidget);
      expect(find.text('40.00'), findsOneWidget);
      expect(find.text('45.00 / -5.00'), findsOneWidget);
      expect(find.text('冲抵本金'), findsOneWidget);
      expect(find.text('USD 50.00'), findsOneWidget);

      // Verify (b.4): type=8 collect (EUR funding for USD debt)
      await pumpReceipt(collectRecId);
      expect(find.text('EUR'), findsOneWidget);
      expect(find.text('45.00'), findsOneWidget);
      expect(find.text('冲抵本金'), findsOneWidget);
      expect(find.text('USD 50.00'), findsOneWidget);

      // Verify (b.5): type=10 funded debtInterest (EUR funding -> USD debt)
      await pumpReceipt(fundedIntRecId);
      expect(find.text('EUR'), findsOneWidget);
      expect(find.text('-4.50'), findsOneWidget);
      expect(find.text('欧元卡 → 美元借款'), findsOneWidget);

      // Verify (b.6): type=10 account-less funding (only USD debt ref, null curr)
      await pumpReceipt(debtOnlyIntRecId);
      expect(find.text('USD'), findsOneWidget);
      expect(find.text('-12.34'), findsOneWidget);
      expect(find.text('账户'), findsOneWidget);
      expect(find.text('美元借款'), findsOneWidget);

      // Verify (b.7): type=10 completely account-less -> omits '账户' line cleanly
      await pumpReceipt(bareNoAccountIntRecId);
      expect(find.text('USD'), findsOneWidget);
      expect(find.text('+5.67'), findsOneWidget);
      expect(find.text('账户'), findsNothing);

      // Verify (b.8): Deposit principal records render `交押金小票` / `退押金小票`
      await pumpReceipt(depPayRecId);
      expect(find.text('交押金小票'), findsOneWidget);
      await pumpReceipt(depRefundRecId);
      expect(find.text('退押金小票'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    },
  );

  testWidgets(
    'AssetDetailPage omits hide-account action on debt/deposit projects, preserves principal delete lock on legacy hidden deduction-settled deposits, and routes unhide through reopenDebt',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);

      late int depId;
      late String depPayRecId;
      late String dedRecId;

      await tester.runAsync(() async {
        final bankId = await ledger.createAsset(
          commandId: 'adp-dep-bank',
          name: '招商储蓄卡',
          initial: Money.parse('5000.00'),
        );
        final expCat =
            (await (db.select(db.recordCategories)..where(
                      (c) =>
                          c.accountBookId.equals(defaultBookId) &
                          c.type.equals(RecordType.expense),
                    ))
                    .get())
                .first;
        final tStart = DateTime(2026, 10, 12, 9, 0).millisecondsSinceEpoch;
        depId = await debtSvc.createDebt(
          commandId: 'adp-dep-create',
          subType: AssetType.debtLend,
          name: '园区门禁押金',
          principal: Money.parse('500.00'),
          bookId: defaultBookId,
          startDate: tStart,
          fundingAssetId: bankId,
          isDeposit: true,
        );
        dedRecId = await debtSvc.settleDeposit(
          commandId: 'adp-dep-settle',
          debtId: depId,
          refundPrincipal: Money.parse('400.00'),
          operateDate: tStart + 86400000,
          bookId: defaultBookId,
          fundingAssetId: bankId,
          recordDiffAsExpense: true,
          expenseCategoryId: expCat.id,
          remark: '门禁卡补办扣损',
        );
        final rows =
            await (db.select(db.records)..where(
                  (t) =>
                      t.fromAssetId.equals(depId) | t.toAssetId.equals(depId),
                ))
                .get();
        depPayRecId = rows
            .singleWhere((r) => r.type == RecordType.lendOut)
            .recordId;
      });

      await tester.pumpWidget(buildApp(AssetDetailPage(assetId: depId), db));
      await settle(tester);

      // 1. Opening AssetDetailPage popup menu on a debt/deposit MUST NOT offer '隐藏账户'
      await tester.tap(find.byIcon(Icons.more_vert));
      await settle(tester);
      expect(find.text('隐藏账户'), findsNothing);
      expect(find.text('恢复为正常'), findsOneWidget);
      Navigator.of(tester.element(find.byType(AssetDetailPage))).pop();
      await settle(tester);

      // 2. Even if a legacy/external DB row set `status = AssetStatus.hidden` on the
      // deduction-settled deposit, principal records stay delete-locked and tapping
      // '取消隐藏' routes through `DebtService.reopenDebt` (restoring remaining 100.00
      // principal and cascade-removing `dedRecId`)!
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      Object? blockedErr;
      await tester.runAsync(() async {
        await (db.update(db.assets)..where((t) => t.id.equals(depId))).write(
          const AssetsCompanion(status: Value(AssetStatus.hidden)),
        );
        try {
          await ledger.deleteRecord(
            commandId: 'adp-blocked-del',
            recordId: depPayRecId,
          );
        } catch (e) {
          blockedErr = e;
        }
      });
      expect(blockedErr, isNotNull);

      await tester.pumpWidget(buildApp(AssetDetailPage(assetId: depId), db));
      await settle(tester);

      await tester.tap(find.byIcon(Icons.more_vert));
      await settle(tester);
      expect(find.text('取消隐藏'), findsOneWidget);
      await tester.tap(find.text('取消隐藏'));
      await settle(tester);

      final restoredDep = await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((t) => t.id.equals(depId))).getSingle(),
      );
      expect(restoredDep!.status, AssetStatus.active);
      expect(restoredDep.balanceMinor, BigInt.from(10000));
      expect(LoanInfo.parse(restoredDep.loanInfo).deductionRecordId, isNull);
      expect(
        await tester.runAsync(
          () => (db.select(
            db.records,
          )..where((t) => t.recordId.equals(dedRecId))).getSingleOrNull(),
        ),
        isNull,
      );

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    },
  );
}
