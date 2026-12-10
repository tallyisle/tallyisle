import 'dart:convert';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/automation/auto_bill_service.dart';
import 'package:tallyisle/data/automation/mcp_tool_dispatcher.dart';
import 'package:tallyisle/data/automation/url_scheme_service.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/debt/debt_service.dart';
import 'package:tallyisle/data/deposit/fixed_deposit_service.dart';
import 'package:tallyisle/data/installment/installment_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/repo/annual_report_queries.dart';
import 'package:tallyisle/data/repo/category_stats_queries.dart'
    show categoryMetaOf, categoryStatEntryOf;
import 'package:tallyisle/data/repo/ledger_queries.dart' show statEntryOf;
import 'package:tallyisle/data/savings/savings_service.dart';
import 'package:tallyisle/data/settings/data_health_service.dart';
import 'package:tallyisle/data/tools/batch_record_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/annual_report.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/asset_trend.dart';
import 'package:tallyisle/domain/rules/auto_map_rules.dart';
import 'package:tallyisle/domain/rules/billing_period.dart';
import 'package:tallyisle/domain/rules/budget_rules.dart';
import 'package:tallyisle/domain/rules/category_stats.dart';
import 'package:tallyisle/domain/rules/currency_rates.dart';
import 'package:tallyisle/domain/rules/data_health_rules.dart';
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/domain/rules/income_expense.dart';
import 'package:tallyisle/domain/rules/installment_rules.dart';
import 'package:tallyisle/domain/rules/mcp_rules.dart';
import 'package:tallyisle/domain/rules/receipt_diy_rules.dart';
import 'package:tallyisle/domain/rules/reconciliation.dart';
import 'package:tallyisle/domain/rules/savings_plan.dart';
import 'package:tallyisle/domain/rules/tag_stats.dart';
import 'package:tallyisle/domain/rules/url_scheme_rules.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('Round-2 Core Ledger, Plan Guards, MCP/URL Discount & Trend Audit', () {
    late AppDatabase db;
    late LedgerService ledger;
    var seq = 0;
    String cmd() => 'r2-core-${seq++}';
    final fixedNowMs = DateTime(2026, 6, 15, 10, 0).millisecondsSinceEpoch;

    setUp(() {
      db = AppDatabase(NativeDatabase.memory(), nowMs: () => fixedNowMs);
      ledger = LedgerService(db);
    });

    tearDown(() async {
      await db.close();
    });

    test(
      'P1-4: FX refund & reimbursement anchor to historical base rate with 100% tail cap (zero FX drift & zero multi-step rounding residue)',
      () async {
        // Pure golden-vector check on computeAnchoredLinkedBaseMinor:
        // 0.04 USD with historical bm = 2 fen refunded in four 0.01 USD steps
        // clamps <100% so sum never overshoots 2 fen!
        final step1 = computeAnchoredLinkedBaseMinor(
          childAssetMinor: BigInt.one,
          originAssetNet: BigInt.from(4),
          originBaseNet: BigInt.from(2),
          prevSettledAssetMinor: BigInt.zero,
          prevSettledBaseMinor: BigInt.zero,
        );
        final step2 = computeAnchoredLinkedBaseMinor(
          childAssetMinor: BigInt.one,
          originAssetNet: BigInt.from(4),
          originBaseNet: BigInt.from(2),
          prevSettledAssetMinor: BigInt.one,
          prevSettledBaseMinor: step1,
        );
        final step3 = computeAnchoredLinkedBaseMinor(
          childAssetMinor: BigInt.one,
          originAssetNet: BigInt.from(4),
          originBaseNet: BigInt.from(2),
          prevSettledAssetMinor: BigInt.from(2),
          prevSettledBaseMinor: step1 + step2,
        );
        final step4 = computeAnchoredLinkedBaseMinor(
          childAssetMinor: BigInt.one,
          originAssetNet: BigInt.from(4),
          originBaseNet: BigInt.from(2),
          prevSettledAssetMinor: BigInt.from(3),
          prevSettledBaseMinor: step1 + step2 + step3,
        );
        expect(
          [step1, step2, step3, step4],
          [BigInt.one, BigInt.one, BigInt.zero, BigInt.zero],
        );
        expect(step1 + step2 + step3 + step4, BigInt.from(2));

        // 1. Live FX drift test: 100.00 USD at 7.20 (bm = 72000), rate rises to 7.50,
        //    full 100.00 USD refund -> net CNY expense & income are BOTH exact 0!
        final ccySvc = CurrencyService(db);
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        final usdCard = await ledger.createAsset(
          commandId: cmd(),
          name: '美金卡',
          currency: 'USD',
          initial: Money.parse('500.00', currency: 'USD'),
        );
        final foodCat = (await (db.select(
          db.recordCategories,
        )..where((t) => t.name.equals('餐饮'))).get()).first;

        final expId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('100.00', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs - 86400000,
            categoryId: foodCat.id,
            assetId: usdCard,
          ),
        );

        // Mutate USD rate from 7.20 -> 7.50
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.50',
        );
        await ledger.addRefund(
          commandId: cmd(),
          originId: expId,
          amount: Money.parse('100.00', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs,
        );

        // 2. Multi-step rounding residue test: 0.03 USD at 7.25 (bm = 22 fen),
        //    three 0.01 USD refunds -> 7 + 7 + 8 = 22 fen!
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.25',
        );
        final tinyExpId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('0.03', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs,
            categoryId: foodCat.id,
            assetId: usdCard,
          ),
        );
        for (var i = 0; i < 3; i++) {
          await ledger.addRefund(
            commandId: cmd(),
            originId: tinyExpId,
            amount: Money.parse('0.01', currency: 'USD'),
            assetId: usdCard,
            recordTime: fixedNowMs + i + 1,
          );
        }
        final tinyUpdated = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(tinyExpId))).getSingle();
        final tinyChildren = RecordRelations.parse(
          tinyUpdated.relInfo,
        ).refunds!.children;
        expect(tinyChildren.map((c) => c.baseAmount).toList(), [
          BigInt.from(7),
          BigInt.from(7),
          BigInt.from(8),
        ]);

        // 3. Mixed refund + reimbursement on 0.03 USD reimbursable at 7.25 (bm = 22 fen)
        final tinyReimId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.reimbursable,
            money: Money.parse('0.03', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs,
            categoryId: foodCat.id,
            fromAssetId: usdCard,
          ),
        );
        await ledger.addRefund(
          commandId: cmd(),
          originId: tinyReimId,
          amount: Money.parse('0.01', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs + 10,
        );
        await ledger.addReimbursement(
          commandId: cmd(),
          originId: tinyReimId,
          amount: Money.parse('0.01', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs + 20,
        );
        await ledger.addReimbursement(
          commandId: cmd(),
          originId: tinyReimId,
          amount: Money.parse('0.01', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs + 30,
        );

        final allRows = await db.select(db.records).get();
        final ie = aggregateIncomeExpense(allRows.map(statEntryOf));
        expect(ie.expense, BigInt.zero);
        expect(ie.income, BigInt.zero);
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(usdCard))).getSingle()).balanceMinor,
          BigInt.from(50000),
        );
      },
    );

    test(
      'P1-5 & P1-6: blocks deleting early-settled installment, savings check-in, and FD bills across single/batch/MCP, and checks/reposts settledPeriod',
      () async {
        final batchSvc = BatchRecordService(db);
        final instSvc = InstallmentService(db);
        final savSvc = SavingsService(db);
        final fdSvc = FixedDepositService(db);
        final mcp = McpToolDispatcher(db, shortDedupWindowMs: 0);

        final creditCard = await ledger.createAsset(
          commandId: cmd(),
          name: '招行信用卡',
          type: AssetType.credit,
          initial: Money.zero(),
          limit: Money.parse('50000.00'),
        );
        final cash = await ledger.createAsset(
          commandId: cmd(),
          name: '现金账户',
          initial: Money.parse('20000.00'),
        );
        final piggy = await ledger.createAsset(
          commandId: cmd(),
          name: '存钱罐',
          initial: Money.zero(),
        );
        final shopCat = (await (db.select(
          db.recordCategories,
        )..where((t) => t.name.equals('购物'))).get()).first;

        // 1. 12-period ¥1,200 installment, post periods 1..3, then settleEarly at period 4 with fee = 0
        final instId = await instSvc.createInstallment(
          commandId: cmd(),
          draft: InstallmentDraft(
            name: '电脑分期',
            catId: shopCat.id,
            principal: Money.parse('1200.00'),
            periods: 12,
            charge: Money.parse('120.00'),
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.lastPeriod,
            startDateMs: DateTime(2026, 6, 1).millisecondsSinceEpoch,
            assetId: creditCard,
            bookId: defaultBookId,
            principalCounted: true,
            interestCounted: false,
          ),
        );
        for (var p = 1; p <= 3; p++) {
          await instSvc.postPeriod(
            commandId: cmd(),
            installmentId: instId,
            period: p,
          );
        }
        final settledIds = await instSvc.settleEarly(
          commandId: cmd(),
          installmentId: instId,
          settlementFee: Money.zero(),
        );
        expect(settledIds, hasLength(1));
        final earlySettleRecId = settledIds.single;

        // Single delete, batch delete, and MCP delete MUST all reject earlySettleRecId!
        await expectLater(
          ledger.deleteRecord(commandId: cmd(), recordId: earlySettleRecId),
          throwsA(isA<Failure>()),
        );
        await expectLater(
          batchSvc.batchDelete(commandId: cmd(), recordIds: [earlySettleRecId]),
          throwsA(isA<Failure>()),
        );
        final mcpDelInst = await mcp.dispatchDecoded(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'delete_record',
            'arguments': <String, Object?>{'record_id': earlySettleRecId},
          },
        }, permissionTier: McpPermissionTier.fullAccess);
        expect((mcpDelInst!['result']! as Map)['isError'], isTrue);

        // Simulate a legacy DB where earlySettleRecId was missing:
        // - DataHealthService flags both brokenRelationLink AND creditInstallmentDrift (¥900)!
        // - postPeriod(period: 5) is rejected, while postPeriod(period: 4) reposts full ¥900!
        await (db.delete(
          db.records,
        )..where((t) => t.recordId.equals(earlySettleRecId))).go();
        await (db.update(db.assets)..where((t) => t.id.equals(creditCard)))
            .write(AssetsCompanion(balanceMinor: Value(BigInt.from(-33000))));

        final health = await DataHealthService(db).checkHealth();
        expect(
          health.issues.any(
            (i) =>
                i.kind == DataHealthIssueKind.brokenRelationLink &&
                i.title.contains('提前结清分期'),
          ),
          isTrue,
        );
        expect(
          health.issues.any(
            (i) => i.kind == DataHealthIssueKind.creditInstallmentDrift,
          ),
          isTrue,
        );

        await expectLater(
          instSvc.postPeriod(
            commandId: cmd(),
            installmentId: instId,
            period: 5,
          ),
          throwsA(isA<Failure>()),
        );
        final repostedIds = await instSvc.postPeriod(
          commandId: cmd(),
          installmentId: instId,
          period: 4,
        );
        final repostedRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(repostedIds.single))).getSingle();
        expect(
          repostedRow.moneyMinor,
          BigInt.from(90000),
        ); // Full ¥900, NOT ¥100!

        // 2. Savings check-in transfer & Fixed-Deposit linked bills blocked in single & batch delete
        final planId = await savSvc.savePlan(
          commandId: cmd(),
          draft: SavingsPlanDraft(
            name: '旅行基金',
            planType: SavingsPlanType.free,
            cycleType: SavingsCycleType.free,
            startDateMs: DateTime(2026, 6, 1).millisecondsSinceEpoch,
            endDateMs: DateTime(2026, 12, 31).millisecondsSinceEpoch,
            customPlanMoneyMinor: BigInt.from(500000),
            fromAssetId: cash,
            toAssetId: piggy,
            bookId: defaultBookId,
          ),
        );
        final savRecRowId = await savSvc.checkIn(
          commandId: cmd(),
          planId: planId,
          amountMinor: BigInt.from(20000),
          recordDateMs: fixedNowMs,
        );
        final savPlanRec = await (db.select(
          db.moneySavePlanRecords,
        )..where((t) => t.id.equals(savRecRowId))).getSingle();
        await expectLater(
          ledger.deleteRecord(commandId: cmd(), recordId: savPlanRec.recordId!),
          throwsA(isA<Failure>()),
        );
        await expectLater(
          batchSvc.batchDelete(
            commandId: cmd(),
            recordIds: [savPlanRec.recordId!],
          ),
          throwsA(isA<Failure>()),
        );

        await fdSvc.createDeposit(
          commandId: cmd(),
          draft: FixedDepositDraft(
            targetAssetId: piggy,
            principal: Money.parse('1000.00'),
            annualRate: percentToAnnualRate('2.0'),
            periodUnit: DepositPeriodUnit.month,
            periodCount: 3,
            depositDate: DateTime(2026, 1, 1).millisecondsSinceEpoch,
            fromAssetId: cash,
            remark: '测试定存',
          ),
        );
        await fdSvc.settleDueDeposits(nowMs: fixedNowMs);
        final fdItem = decodeFixedDepositList(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(piggy))).getSingle()).fixedDepositInfo,
        ).single;
        for (final fdBillId in [
          fdItem.transferRecordId!,
          fdItem.incomeRecordId!,
        ]) {
          await expectLater(
            ledger.deleteRecord(commandId: cmd(), recordId: fdBillId),
            throwsA(isA<Failure>()),
          );
          await expectLater(
            batchSvc.batchDelete(commandId: cmd(), recordIds: [fdBillId]),
            throwsA(isA<Failure>()),
          );
        }
      },
    );

    test(
      'P1-1, P1-2, P2-2 & A-01: MCP & URL Scheme transfer/repay discount (including 0.00 full-waiver) & cross-currency debt funding currency',
      () async {
        final ccySvc = CurrencyService(db);
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'EUR',
          name: '欧元',
          symbol: '€',
          price: '8.00',
        );

        final cnyBank = await ledger.createAsset(
          commandId: cmd(),
          name: '储蓄卡',
          initial: Money.parse('5000.00'),
        );
        final cnyCredit = await ledger.createAsset(
          commandId: cmd(),
          name: '信用卡',
          type: AssetType.credit,
          initial: Money.parse('-1000.00'),
          limit: Money.parse('20000.00'),
        );
        final usdBank = await ledger.createAsset(
          commandId: cmd(),
          name: '美元储蓄',
          currency: 'USD',
          initial: Money.parse('1000.00', currency: 'USD'),
        );
        final usdCredit = await ledger.createAsset(
          commandId: cmd(),
          name: '美元信用卡',
          type: AssetType.credit,
          currency: 'USD',
          initial: Money.parse('-200.00', currency: 'USD'),
          limit: Money.parse('5000.00', currency: 'USD'),
        );
        final eurBank = await ledger.createAsset(
          commandId: cmd(),
          name: '欧元储蓄',
          currency: 'EUR',
          initial: Money.zero('EUR'),
        );

        final mcp = McpToolDispatcher(db, shortDedupWindowMs: 0);
        Future<Map<String, Object?>> callOk(
          String name,
          Map<String, Object?> args,
        ) async {
          final resp = await mcp.dispatchDecoded(<String, Object?>{
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'tools/call',
            'params': <String, Object?>{'name': name, 'arguments': args},
          }, permissionTier: McpPermissionTier.fullAccess);
          final res = resp!['result']! as Map<String, Object?>;
          expect(res['isError'], isFalse, reason: '$res');
          return jsonDecode(
                ((res['content']! as List).first as Map)['text']! as String,
              )
              as Map<String, Object?>;
        }

        // 1. MCP create_record CNY -> CNY credit repayment with discount (95 + 5 = 100)
        //    followed by remark-only update_record: MUST NOT wipe discount or curr!
        final cnyRepay = await callOk('create_record', <String, Object?>{
          'type': 'transfer',
          'amount': '95.00',
          'discount': '5.00',
          'from_asset': '储蓄卡',
          'to_asset': '信用卡',
          'remark': '首笔立减还款',
        });
        expect(cnyRepay['discount_decimal'], '5.00');
        expect(cnyRepay['target_money_decimal'], '100.00');
        final cnyRepayId = cnyRepay['record_id']! as String;

        await callOk('update_record', <String, Object?>{
          'record_id': cnyRepayId,
          'remark': '仅改备注不丢立减',
        });
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyBank))).getSingle()).balanceMinor,
          BigInt.from(490500), // 5000 - 95 = 4905.00
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyCredit))).getSingle()).balanceMinor,
          BigInt.from(-90000), // -1000 + 100 = -900.00 (NOT -905!)
        );

        // 2. MCP USD -> USD full-waiver transfer (`amount: "0.00", discount: "50.00"`) + remark edit!
        final usdWaiver = await callOk('create_record', <String, Object?>{
          'type': 'transfer',
          'amount': '0.00',
          'discount': '50.00',
          'from_asset': '美元储蓄',
          'to_asset': '美元信用卡',
        });
        final usdWaiverId = usdWaiver['record_id']! as String;
        await callOk('update_record', <String, Object?>{
          'record_id': usdWaiverId,
          'remark': '全免还款金改备注',
        });
        final usdWaiverRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(usdWaiverId))).getSingle();
        expect(usdWaiverRow.moneyMinor, BigInt.zero);
        expect(usdWaiverRow.discountMinor, BigInt.from(5000));
        expect(
          RecordExtra.parse(usdWaiverRow.extraInfo).currency?.assetNet,
          BigInt.from(5000),
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(usdBank))).getSingle()).balanceMinor,
          BigInt.from(100000),
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(usdCredit))).getSingle()).balanceMinor,
          BigInt.from(-15000), // -200 + 50 = -150.00 USD
        );

        // 3. MCP create_record_draft transfer with discount -> confirmDraft conserves balances!
        final draftRes = await callOk('create_record_draft', <String, Object?>{
          'type': 'transfer',
          'amount': '90.00',
          'discount': '10.00',
          'asset': '美元储蓄',
          'to_asset': '欧元储蓄',
        });
        final draftId = draftRes['draft_id']! as int;
        await AutoBillService(
          db,
        ).confirmDraft(commandId: cmd(), draftId: draftId);
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(usdBank))).getSingle()).balanceMinor,
          BigInt.from(91000), // 1000 - 90 = 910 USD
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(eurBank))).getSingle()).balanceMinor,
          BigInt.from(9000), // (90 + 10 = 100 USD) * 7.20 / 8.00 = 90.00 EUR
        );

        // 4. Cross-currency debt repayment (USD card pays 90 USD + 10 USD discount on 720 CNY debt):
        //    MCP query_records MUST report currency == 'USD' (NOT 'CNY'!)
        final debtSvc = DebtService(db);
        final cnyDebtId = await debtSvc.createDebt(
          commandId: cmd(),
          subType: AssetType.debtBorrow,
          name: '张三',
          principal: Money.parse('720.00'),
          bookId: defaultBookId,
          startDate: fixedNowMs - 100000,
        );
        final repayRecId = await debtSvc.recordRepayment(
          commandId: cmd(),
          debtId: cnyDebtId,
          principal: Money.parse('720.00'),
          operateDate: fixedNowMs,
          bookId: defaultBookId,
          fundingAssetId: usdBank,
          fundingPrincipalAmount: Money.parse('100.00', currency: 'USD'),
          discount: Money.parse('10.00', currency: 'USD'),
        );
        final queried = await callOk('query_records', <String, Object?>{
          'limit': 20,
        });
        final items = (queried['records']! as List)
            .cast<Map<String, Object?>>();
        final repaySummary = items.firstWhere(
          (m) => m['record_id'] == repayRecId,
        );
        expect(repaySummary['currency'], 'USD');
        expect(repaySummary['money_decimal'], '90.00');
        expect(repaySummary['discount_decimal'], '10.00');
        expect(repaySummary.containsKey('discount_currency'), isFalse);

        final cnyRepaySummary = items.firstWhere(
          (m) => m['record_id'] == cnyRepayId,
        );
        expect(cnyRepaySummary['target_currency'], 'CNY');
        expect(cnyRepaySummary['target_money_decimal'], '100.00');

        // 5. URL Scheme addbill transfer discount (partial + 100% waiver) & validation guards
        final urlSvc = UrlSchemeService(db, ledgerService: ledger);
        await urlSvc.executeUri(
          'tallyisle://addbill?type=2&money=200.00&discount=15.00&asset1=储蓄卡&asset2=信用卡',
          commandId: cmd(),
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyBank))).getSingle()).balanceMinor,
          BigInt.from(472000), // 4905 - 185 = 4720.00
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyCredit))).getSingle()).balanceMinor,
          BigInt.from(-70000), // -900 + 200 = -700.00
        );

        await urlSvc.executeUri(
          'tallyisle://addbill?type=2&money=100.00&discount=100.00&asset1=储蓄卡&asset2=信用卡',
          commandId: cmd(),
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyBank))).getSingle()).balanceMinor,
          BigInt.from(472000), // unchanged!
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyCredit))).getSingle()).balanceMinor,
          BigInt.from(-60000), // -700 + 100 = -600.00
        );

        expect(
          () =>
              parseUrlScheme('tallyisle://newbill?type=0&money=0&discount=10'),
          throwsA(isA<Failure>()),
        );
        expect(
          () =>
              parseUrlScheme('tallyisle://addbill?type=3&money=100&discount=5'),
          throwsA(isA<Failure>()),
        );
        expect(
          () => parseUrlScheme('tallyisle://addbill?type=0&money=100&fee=2'),
          throwsA(isA<Failure>()),
        );
        final sheetCmd = parseUrlScheme(
          'tallyisle://addbill?showsheet=1&type=2&money=100&discount=10&fee=1.50&feefromtarget=1&exbudget=1&exstat=1&tags=A,B&datetime=2026-06-15%2009:30',
        );
        final sheetUri = Uri.parse(sheetCmd.targetRoute!);
        expect(sheetUri.queryParameters['discount'], '10.00');
        expect(sheetUri.queryParameters['fee'], '1.50');
        expect(sheetUri.queryParameters['feefromtarget'], '1');
        expect(sheetUri.queryParameters['exbudget'], '1');
        expect(sheetUri.queryParameters['exstat'], '1');
        expect(sheetUri.queryParameters['tags'], 'A,B');
      },
    );

    test(
      'P1-3, P2-1, P2-4, P2-5 & P3-1: AssetTrend FX transfer/debt-repay, Receipt 5 cases, deleteBook exclusive asset/debt guard, Debt recon, and deleteAsset reference cleanup',
      () async {
        final ccySvc = CurrencyService(db);
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'EUR',
          name: '欧元',
          symbol: '€',
          price: '8.00',
        );
        final rates = RateTable.usable([
          (code: 'USD', rateToAnchor: rateToAnchorFromPrice('7.20')),
          (code: 'EUR', rateToAnchor: rateToAnchorFromPrice('8.00')),
        ]);

        // 1. P1-3 AssetTrend backward walk:
        //    (a) USD -> USD full-coupon transfer (+100 USD = +¥720 CNY on target account)
        //    (b) USD funding card repaying ¥720 CNY debt with 90 USD net + 10 USD discount (outflow = ¥648 CNY, NOT ¥710 CNY!)
        final trSnap = transferSnapshot(
          source: 'USD',
          actualOutMinor: BigInt.zero,
          target: 'USD',
          targetInMinor: BigInt.from(10000),
          discountMinor: BigInt.from(10000),
          rates: rates,
          strict: true,
        )!;
        final trendTarget = computeAssetTrend(
          accounts: [
            TrendAccount(
              id: 2,
              name: 'USD收款卡',
              type: AssetType.normal,
              balanceMinor: BigInt.from(
                15000,
              ), // $50 Jan + $100 Feb = $150 (¥1080)
              currency: 'USD',
              isEffectiveAsset: 1,
            ),
          ],
          records: [
            TrendRecord(
              id: 'tr-init',
              type: RecordType.income,
              moneyMinor: BigInt.from(5000),
              recordTime: DateTime(2026, 1, 5).millisecondsSinceEpoch,
              assetId: 2,
              currency: CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(5000),
                assetCode: 'USD',
                assetNet: BigInt.from(5000),
                baseCode: 'CNY',
                baseAmount: BigInt.from(36000),
              ),
            ),
            TrendRecord(
              id: 'tr-waiver',
              type: RecordType.transfer,
              moneyMinor: BigInt.zero,
              discountMinor: BigInt.from(10000),
              recordTime: DateTime(2026, 2, 10).millisecondsSinceEpoch,
              fromAssetId: 1,
              toAssetId: 2,
              currency: trSnap,
            ),
          ],
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(2),
          useOriginalCurrency: false,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 2, 28),
        );
        expect(trendTarget.chartPoints[1].inflowMinor, BigInt.from(72000));
        expect(trendTarget.chartPoints[0].balanceMinor, BigInt.from(36000));

        final repaySnap = CurrencySnapshot(
          sourceCode: 'CNY',
          sourceGross: BigInt.from(72000),
          assetCode: 'USD',
          assetNet: BigInt.from(9000),
          baseCode: 'CNY',
          baseAmount: BigInt.from(64800),
          assetDiscount: BigInt.from(1000),
          baseDiscount: BigInt.from(7200),
        );
        final trendDebtRepay = computeAssetTrend(
          accounts: [
            TrendAccount(
              id: 3,
              name: 'USD还款卡',
              type: AssetType.normal,
              balanceMinor: BigInt.from(1000), // $100 Jan - $90 Feb = $10 (¥72)
              currency: 'USD',
              isEffectiveAsset: 1,
            ),
          ],
          records: [
            TrendRecord(
              id: 'repay-init',
              type: RecordType.income,
              moneyMinor: BigInt.from(10000),
              recordTime: DateTime(2026, 1, 5).millisecondsSinceEpoch,
              assetId: 3,
              currency: CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(10000),
                assetCode: 'USD',
                assetNet: BigInt.from(10000),
                baseCode: 'CNY',
                baseAmount: BigInt.from(72000),
              ),
            ),
            TrendRecord(
              id: 'repay-fx-disc',
              type: RecordType.repay,
              moneyMinor: BigInt.from(9000),
              discountMinor: BigInt.from(1000),
              recordTime: DateTime(2026, 2, 15).millisecondsSinceEpoch,
              fromAssetId: 3,
              toAssetId: 99,
              currency: repaySnap,
            ),
          ],
          rates: rates,
          filter: const AssetTrendFilter.singleAsset(3),
          useOriginalCurrency: false,
          selectedYear: 2026,
          referenceDate: DateTime(2026, 2, 28),
        );
        expect(trendDebtRepay.chartPoints[1].outflowMinor, BigInt.from(64800));
        expect(trendDebtRepay.chartPoints[0].balanceMinor, BigInt.from(72000));

        // 2. P2-1 Receipt 5 cases:
        final negInstReceipt = buildReceiptViewModel(
          recordId: 'inst-tail-neg',
          type: RecordType.expense,
          subType: RecordDirection.none,
          moneyMinor: BigInt.from(-2),
          recordTimeMs: fixedNowMs,
          bookName: '日常账本',
          categoryLabel: '数码',
          accountLabel: '信用卡',
          installment: '7-12',
        );
        expect(negInstReceipt.typeTitle, isNot('支出退款'));

        final fullWaiverReceipt = buildReceiptViewModel(
          recordId: 'waiver-tr',
          type: RecordType.transfer,
          subType: RecordDirection.none,
          moneyMinor: BigInt.zero,
          discountMinor: BigInt.from(10000),
          recordTimeMs: fixedNowMs,
          bookName: '日常账本',
          categoryLabel: '',
          accountLabel: '储蓄卡 → 信用卡',
          currencyCode: 'CNY',
          targetCurrencyCode: 'CNY',
        );
        expect(
          fullWaiverReceipt.lines.any(
            (l) => l.label == '实际到账' && l.value == 'CNY 100.00',
          ),
          isTrue,
        );

        final debtRepayReceipt = buildReceiptViewModel(
          recordId: 'repay-fx',
          type: RecordType.repay,
          subType: RecordDirection.none,
          moneyMinor: BigInt.from(9000),
          discountMinor: BigInt.from(1000),
          recordTimeMs: fixedNowMs,
          bookName: '日常账本',
          categoryLabel: '',
          accountLabel: '美元卡 → 张三',
          currencyCode: 'USD',
          extra: RecordExtra()..currency = repaySnap,
        );
        expect(
          debtRepayReceipt.lines.any(
            (l) => l.label == '应付 / 优惠' && l.value == '100.00 / -10.00',
          ),
          isTrue,
        );
        expect(
          debtRepayReceipt.lines.any(
            (l) => l.label == '冲抵本金' && l.value == 'CNY 720.00',
          ),
          isTrue,
        );

        // 3. P2-5 Debt reconciliation balances (active & manually settled)
        final debtRecon = computeReconciliationBalances(
          currentBalance: BigInt.zero, // manually settled write-off!
          accountId: 50,
          accountCurrency: 'CNY',
          isDebtAccount: true,
          records: [
            ReconRecord(
              id: 'r2',
              type: RecordType.repay,
              subType: RecordDirection.none,
              moneyMinor: BigInt.from(30000),
              recordTime: 2000,
              fromAssetId: 10,
              toAssetId: 50,
            ),
            ReconRecord(
              id: 'r1',
              type: RecordType.borrowIn,
              subType: RecordDirection.none,
              moneyMinor: BigInt.from(100000),
              recordTime: 1000,
              fromAssetId: 50,
              toAssetId: 10,
            ),
          ],
        );
        expect(debtRecon['r1'], BigInt.from(100000));
        expect(debtRecon['r2'], BigInt.from(70000));

        // 4. P2-4 deleteBook blocks re-bound debt & exclusive Mode B2 account
        final catalog = CatalogService(db);
        final debtSvc = DebtService(db);
        final book2 = await catalog.createBook(commandId: cmd(), name: '副账本');
        final debtId = await debtSvc.createDebt(
          commandId: cmd(),
          subType: AssetType.debtBorrow,
          name: '李四',
          principal: Money.parse('500.00'),
          bookId: defaultBookId, // initial record is in book 1!
          startDate: fixedNowMs,
        );
        await debtSvc.updateDebt(
          commandId: cmd(),
          debtId: debtId,
          name: '李四',
          countedInNetWorth: true,
          bookId: book2, // re-bound to book 2 (0 records in book 2!)
        );
        await expectLater(
          catalog.deleteBook(commandId: cmd(), bookId: book2),
          throwsA(isA<Failure>()),
        );
        await debtSvc.deleteDebt(commandId: cmd(), debtId: debtId);

        final exclusiveAcc = await ledger.createAsset(
          commandId: cmd(),
          name: '副账本专属户',
          initial: Money.parse('100.00'),
        );
        await db
            .into(db.assetBooks)
            .insert(
              AssetBooksCompanion.insert(assetId: exclusiveAcc, bookId: book2),
            );
        await expectLater(
          catalog.deleteBook(commandId: cmd(), bookId: book2),
          throwsA(isA<Failure>()),
        );

        // 5. P3-1 deleteAsset cleans bank_card, record_template, auto_map, repay_asset, share_amt_asset & hiddenAmountAssetIds
        final cardId = await db
            .into(db.bankCards)
            .insert(
              BankCardsCompanion.insert(
                cardType: 0,
                cardName: '招行储蓄',
                cardNo: '622588001234',
                cardOwner: '测试',
                createDate: fixedNowMs,
                cardAssetId: Value(exclusiveAcc),
              ),
            );
        final keepAcc = await ledger.createAsset(
          commandId: cmd(),
          name: '保留账户',
          initial: Money.zero(),
        );
        const tplId = 777;
        await db
            .into(db.recordTemplates)
            .insert(
              RecordTemplatesCompanion.insert(
                id: const Value(tplId),
                type: RecordType.transfer,
                moneyMinor: BigInt.from(5000),
                assetId: Value(exclusiveAcc),
                assetId2: Value(keepAcc),
                autoSave: const Value(true),
                bookId: defaultBookId,
                createDate: fixedNowMs,
              ),
            );
        // Write-side validation rejects binding `share_amt_asset` to a non-credit account.
        await expectLater(
          () => ledger.createAsset(
            commandId: cmd(),
            name: '非法附属卡',
            type: AssetType.credit,
            initial: Money.zero(),
            limit: Money.parse('10000.00'),
            creditInfo: (CreditInfo()..sharedLimitAssetId = exclusiveAcc)
                .encode(),
          ),
          throwsA(isA<Failure>()),
        );
        final otherCredit = await ledger.createAsset(
          commandId: cmd(),
          name: '附属信用卡',
          type: AssetType.credit,
          initial: Money.zero(),
          limit: Money.parse('10000.00'),
          extraInfo: (AssetExtra()..repayAssetId = exclusiveAcc).encode(),
          creditInfo: CreditInfo().encode(),
        );
        // Simulate legacy/imported dirty `share_amt_asset` pointing to `exclusiveAcc`
        // to verify `deleteAsset` still scrubs dangling `share_amt_asset` references.
        await (db.update(
          db.assets,
        )..where((t) => t.id.equals(otherCredit))).write(
          AssetsCompanion(
            creditInfo: Value(
              (CreditInfo()..sharedLimitAssetId = exclusiveAcc).encode(),
            ),
          ),
        );
        final onlyAssetRuleId = await db
            .into(db.autoMaps)
            .insert(
              AutoMapsCompanion.insert(
                key: '仅账户规则',
                mapInfo: Value(AutoMapInfo(mapAssetId: exclusiveAcc).encode()),
              ),
            );
        final draftAutoId = await db
            .into(db.autoMaps)
            .insert(
              AutoMapsCompanion.insert(
                key: autoMapDraftKey,
                draft: Value(
                  jsonEncode(<String, Object?>{
                    'moneyMinor': '1000',
                    'assetId': exclusiveAcc,
                    'toAssetId': keepAcc,
                  }),
                ),
              ),
            );
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs(
                  hiddenAmountAssetIds: {exclusiveAcc, keepAcc},
                ).encode(),
              ),
            );

        await ledger.deleteAsset(commandId: cmd(), assetId: exclusiveAcc);

        expect(
          (await (db.select(
            db.bankCards,
          )..where((t) => t.id.equals(cardId))).getSingle()).cardAssetId,
          noRef,
        );
        final cleanedTpl = await (db.select(
          db.recordTemplates,
        )..where((t) => t.id.equals(tplId))).getSingle();
        expect(cleanedTpl.assetId, noRef);
        expect(cleanedTpl.autoSave, isFalse);
        expect(
          await (db.select(
            db.autoMaps,
          )..where((t) => t.id.equals(onlyAssetRuleId))).getSingleOrNull(),
          isNull,
        );
        final cleanedDraftRow = await (db.select(
          db.autoMaps,
        )..where((t) => t.id.equals(draftAutoId))).getSingle();
        expect(
          (jsonDecode(cleanedDraftRow.draft!) as Map).containsKey('assetId'),
          isFalse,
        );
        final cleanedCredit = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(otherCredit))).getSingle();
        expect(AssetExtra.parse(cleanedCredit.extraInfo).repayAssetId, isNull);
        expect(
          CreditInfo.parse(cleanedCredit.creditInfo).sharedLimitAssetId,
          isNull,
        );
        final cleanedPrefs = AssetListDisplayPrefs.parse(
          (await (db.select(db.preferences)
                    ..where((t) => t.key.equals(prefKeyAssetListDisplayPrefs)))
                  .getSingle())
              .value,
        );
        expect(cleanedPrefs.hiddenAmountAssetIds, {keepAcc});

        // Now book2 has no exclusive assets left -> deleteBook succeeds!
        await catalog.deleteBook(commandId: cmd(), bookId: book2);
      },
    );

    test(
      'P1-4 parent edit re-anchoring: editing foreign-currency parent bill re-anchors linked refund & reimbursement baseAmount chronologically and keeps 100% tail cap exact',
      () async {
        final ccySvc = CurrencyService(db);
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        final usdCard = await ledger.createAsset(
          commandId: cmd(),
          name: '美金卡',
          currency: 'USD',
          initial: Money.parse('500.00', currency: 'USD'),
        );
        final foodCat = (await (db.select(
          db.recordCategories,
        )..where((t) => t.name.equals('餐饮'))).get()).first;

        // 1. 100.00 USD expense at 7.20 (bm = 72000) -> partial refund 40.00 USD (bm = 28800)
        final expId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('100.00', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs - 100000,
            categoryId: foodCat.id,
            assetId: usdCard,
          ),
        );
        final rf1Id = await ledger.addRefund(
          commandId: cmd(),
          originId: expId,
          amount: Money.parse('40.00', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs - 50000,
        );

        // Rate rises to 7.50, user edits parent expense down to 80.00 USD (new bm = 60000):
        // existing 40.00 USD child MUST re-anchor from 28800 -> 30000 (-30000 on child curr)!
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.50',
        );
        await ledger.saveRecord(
          commandId: cmd(),
          recordId: expId,
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('80.00', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs - 100000,
            categoryId: foodCat.id,
            assetId: usdCard,
          ),
        );

        final updatedOrigin = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(expId))).getSingle();
        final reanchoredLink = RecordRelations.parse(
          updatedOrigin.relInfo,
        ).refunds!.children.single;
        expect(reanchoredLink.baseAmount, BigInt.from(30000));
        final updatedChild = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(rf1Id))).getSingle();
        expect(
          RecordExtra.parse(updatedChild.extraInfo).currency?.baseAmount,
          BigInt.from(-30000),
        );

        // Rate rises again to 7.80, user refunds remaining 40.00 USD -> tail cap = 30000!
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.80',
        );
        await ledger.addRefund(
          commandId: cmd(),
          originId: expId,
          amount: Money.parse('40.00', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs - 40000,
        );

        // 2. Reimbursable 0.04 USD at 7.25 (bm = 29) with mixed refund + reimbursement,
        //    edited down to 0.03 USD (bm = 22), then settled with final 0.01 USD -> exact 0!
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.25',
        );
        final reimbId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.reimbursable,
            money: Money.parse('0.04', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs - 30000,
            categoryId: foodCat.id,
            fromAssetId: usdCard,
          ),
        );
        await ledger.addRefund(
          commandId: cmd(),
          originId: reimbId,
          amount: Money.parse('0.01', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs - 20000,
        );
        await ledger.addReimbursement(
          commandId: cmd(),
          originId: reimbId,
          amount: Money.parse('0.01', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs - 15000,
        );
        await ledger.saveRecord(
          commandId: cmd(),
          recordId: reimbId,
          draft: RecordDraft(
            type: RecordType.reimbursable,
            money: Money.parse('0.03', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs - 30000,
            categoryId: foodCat.id,
            fromAssetId: usdCard,
          ),
        );
        await ledger.addReimbursement(
          commandId: cmd(),
          originId: reimbId,
          amount: Money.parse('0.01', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs - 10000,
        );

        final allRows = await db.select(db.records).get();
        final agg = aggregateIncomeExpense([
          for (final r in allRows) statEntryOf(r),
        ]);
        expect(agg.expense, BigInt.zero);
        expect(agg.income, BigInt.zero);
      },
    );

    test(
      'P2-5 & P3-3: reconciliation debt/transfer discount fallbacks and AutoBill/UrlScheme cross-FX transferSnapshot bm parity',
      () async {
        // 1. Pure reconciliation edge cases: debt repay with discount on ac/bc & null curr,
        //    and transfer target side with null/partial curr
        final debtRepayWithFxDisc = ReconRecord(
          id: 'repay-fx-disc',
          type: RecordType.repay,
          moneyMinor: BigInt.from(9000), // 90 USD actual out
          discountMinor: BigInt.from(1000), // 10 USD discount
          fromAssetId: 10,
          toAssetId: 99,
          currency: CurrencySnapshot(
            sourceCode: 'EUR',
            sourceGross: BigInt.from(8800),
            assetCode: 'USD',
            assetNet: BigInt.from(9000),
            baseCode: 'CNY',
            baseAmount: BigInt.from(64800),
            assetDiscount: BigInt.from(1000),
            baseDiscount: BigInt.from(7200),
          ),
        );
        expect(
          selectReconAmount(
            record: debtRepayWithFxDisc,
            accountId: 99,
            accountCurrency: 'USD',
            isDebtAccount: true,
          ),
          BigInt.from(10000), // 9000 + 1000 gross principal in ac
        );
        expect(
          selectReconAmount(
            record: debtRepayWithFxDisc,
            accountId: 99,
            accountCurrency: 'CNY',
            isDebtAccount: true,
          ),
          BigInt.from(72000), // 64800 + 7200 gross principal in bc
        );
        expect(
          selectReconAmount(
            record: debtRepayWithFxDisc,
            accountId: 10,
            accountCurrency: 'USD',
            isDebtAccount: false,
          ),
          BigInt.from(9000), // funding side deducts actual net 9000 only
        );

        final noSnapRepay = ReconRecord(
          id: 'repay-nosnap',
          type: RecordType.repay,
          moneyMinor: BigInt.from(9500),
          discountMinor: BigInt.from(500),
          fromAssetId: 10,
          toAssetId: 99,
        );
        expect(
          selectReconAmount(
            record: noSnapRepay,
            accountId: 99,
            accountCurrency: 'CNY',
            isDebtAccount: true,
          ),
          BigInt.from(10000),
        );
        expect(
          selectReconAmount(
            record: noSnapRepay,
            accountId: 10,
            accountCurrency: 'CNY',
            isDebtAccount: false,
          ),
          BigInt.from(9500),
        );

        final noSnapTransfer = ReconRecord(
          id: 'tr-nosnap',
          type: RecordType.transfer,
          moneyMinor: BigInt.zero,
          discountMinor: BigInt.from(5000),
          fromAssetId: 10,
          toAssetId: 20,
        );
        expect(
          selectReconAmount(
            record: noSnapTransfer,
            accountId: 20,
            accountCurrency: 'CNY',
          ),
          BigInt.from(5000),
        );

        // 2. EUR (7.91) -> USD (7.23) cross-currency transfer via UrlScheme & AutoBill:
        //    100.00 EUR -> round(10000 * 7.91 / 7.23) = 10941 USD (where 10941 * 7.23 = 79103 != 79100).
        //    `transferSnapshot` MUST anchor `curr.bm` to outgoing EUR = 79100!
        final ccySvc = CurrencyService(db);
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'EUR',
          name: '欧元',
          symbol: '€',
          price: '7.91',
        );
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.23',
        );
        final eurAcc = await ledger.createAsset(
          commandId: cmd(),
          name: '欧元卡',
          currency: 'EUR',
          initial: Money.parse('500.00', currency: 'EUR'),
        );
        final usdAcc = await ledger.createAsset(
          commandId: cmd(),
          name: '美元卡',
          currency: 'USD',
          initial: Money.zero('USD'),
        );

        final urlRes = await UrlSchemeService(db, ledgerService: ledger)
            .executeUri(
              'tallyisle://addbill?type=2&money=100.00&asset1=欧元卡&asset2=美元卡',
              commandId: cmd(),
            );
        final urlRow =
            await (db.select(db.records)
                  ..where((t) => t.recordId.equals(urlRes.createdRecordId!)))
                .getSingle();
        final urlSnap = RecordExtra.parse(urlRow.extraInfo).currency!;
        expect(urlSnap.assetNet, BigInt.from(10941));
        expect(urlSnap.baseAmount, BigInt.from(79100));

        final mcp = McpToolDispatcher(db, shortDedupWindowMs: 0);
        final draftResp = await mcp.dispatchDecoded(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 99,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'create_record_draft',
            'arguments': <String, Object?>{
              'type': 'transfer',
              'amount': '100.00',
              'asset': '欧元卡',
              'to_asset': '美元卡',
            },
          },
        }, permissionTier: McpPermissionTier.fullAccess);
        final draftData =
            jsonDecode(
                  (((draftResp!['result']! as Map)['content']! as List).first
                          as Map)['text']!
                      as String,
                )
                as Map<String, Object?>;
        final draftId = draftData['draft_id']! as int;
        final autoRecId = await AutoBillService(
          db,
        ).confirmDraft(commandId: cmd(), draftId: draftId);
        final autoRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(autoRecId))).getSingle();
        final autoSnap = RecordExtra.parse(autoRow.extraInfo).currency!;
        expect(autoSnap.assetNet, BigInt.from(10941));
        expect(autoSnap.baseAmount, BigInt.from(79100));
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(eurAcc))).getSingle()).balanceMinor,
          BigInt.from(30000),
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(usdAcc))).getSingle()).balanceMinor,
          BigInt.from(21882),
        );
      },
    );

    test(
      'Review regressions: tiny JPY transfer bm==0 + preservedOld, MCP remark edit on over-refunded bill, mixed FX refund+reimburse edit boundary & child deletion tail cap',
      () async {
        final ccyService = CurrencyService(db);
        await ccyService.saveCurrency(
          commandId: cmd(),
          code: 'JPY',
          name: '日元',
          symbol: '¥',
          price: '0.045',
        );
        await ccyService.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        final jpy1 = await ledger.createAsset(
          commandId: cmd(),
          name: '日元主卡',
          currency: 'JPY',
          initial: Money.parse('100.00', currency: 'JPY'),
        );
        final jpy2 = await ledger.createAsset(
          commandId: cmd(),
          name: '日元副卡',
          currency: 'JPY',
          initial: Money.parse('0.00', currency: 'JPY'),
        );
        final usdCard = await ledger.createAsset(
          commandId: cmd(),
          name: '美元卡',
          currency: 'USD',
          initial: Money.parse('1000.00', currency: 'USD'),
        );
        final cnyCard = await ledger.createAsset(
          commandId: cmd(),
          name: '人民币卡',
          initial: Money.parse('1000.00'),
        );
        final expCat = (await (db.select(
          db.recordCategories,
        )..where((t) => t.type.equals(RecordType.expense))).get()).first;

        // 1. Tiny JPY transfer (0.01 JPY -> bm == 0) with pre-built transferSnapshot
        //    must succeed AND preserve old snapshot when editing remark (`preservedOld`).
        final currencyRows = await db.select(db.currencies).get();
        final rates = RateTable.usable([
          for (final c in currencyRows)
            (code: c.code, rateToAnchor: c.rateToAnchor),
        ]);
        final tinySnap = transferSnapshot(
          source: 'JPY',
          actualOutMinor: BigInt.one,
          target: 'JPY',
          targetInMinor: BigInt.one,
          rates: rates,
          strict: true,
        )!;
        expect(tinySnap.baseAmount, BigInt.zero);
        final tinyTrId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.transfer,
            money: Money.minor(BigInt.one, 'JPY'),
            bookId: defaultBookId,
            recordTime: fixedNowMs,
            fromAssetId: jpy1,
            toAssetId: jpy2,
            remark: '极小日元转账',
            extra: RecordExtra()..currency = tinySnap,
          ),
        );
        await ledger.saveRecord(
          commandId: cmd(),
          recordId: tinyTrId,
          draft: RecordDraft(
            type: RecordType.transfer,
            money: Money.minor(BigInt.one, 'JPY'),
            bookId: defaultBookId,
            recordTime: fixedNowMs,
            fromAssetId: jpy1,
            toAssetId: jpy2,
            remark: '极小日元转账-改备注',
            extra: RecordExtra()..currency = tinySnap,
          ),
        );
        final tinySaved = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(tinyTrId))).getSingle();
        expect(tinySaved.remark, '极小日元转账-改备注');
        expect(
          RecordExtra.parse(tinySaved.extraInfo).currency?.baseAmount,
          BigInt.zero,
        );

        // 2. MCP update_record editing remark on an in-app over-refunded expense must succeed.
        final overExpId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('100.00'),
            bookId: defaultBookId,
            recordTime: fixedNowMs,
            categoryId: expCat.id,
            assetId: cnyCard,
            remark: '原消费',
          ),
        );
        await ledger.addRefund(
          commandId: cmd(),
          originId: overExpId,
          amount: Money.parse('120.00'),
          assetId: cnyCard,
          recordTime: fixedNowMs + 1000,
          remark: '赔付超退',
        );
        final mcp = McpToolDispatcher(db, shortDedupWindowMs: 0);
        final mcpEditResp = await mcp.dispatchDecoded(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 201,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'update_record',
            'arguments': <String, Object?>{
              'record_id': overExpId,
              'remark': '原消费-MCP补备注',
            },
          },
        }, permissionTier: McpPermissionTier.fullAccess);
        expect((mcpEditResp!['result']! as Map)['isError'], isNot(true));
        final editedOver = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(overExpId))).getSingle();
        expect(editedOver.remark, '原消费-MCP补备注');

        // 3. Mixed partial refund + partial reimbursement on FX parent bill:
        //    editing net down to exact 100% sum succeeds & re-anchors children to exact 0 net base,
        //    while editing below sum is rejected by docs/modules/core-ledger-flow.md R3..R6.
        final reimbId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.reimbursable,
            money: Money.parse('100.00', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs,
            categoryId: expCat.id,
            fromAssetId: usdCard,
            remark: '出差外币垫付',
          ),
        );
        await ledger.addRefund(
          commandId: cmd(),
          originId: reimbId,
          amount: Money.parse('30.00', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs + 2000,
          remark: '部分退款',
        );
        await ledger.addReimbursement(
          commandId: cmd(),
          originId: reimbId,
          amount: Money.parse('50.00', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs + 3000,
          remark: '部分报销',
        );
        // Below sum (79 < 30 + 50 = 80) must be rejected by docs/modules/core-ledger-flow.md R3..R6.
        await expectLater(
          ledger.saveRecord(
            commandId: cmd(),
            recordId: reimbId,
            draft: RecordDraft(
              type: RecordType.reimbursable,
              money: Money.parse('79.00', currency: 'USD'),
              bookId: defaultBookId,
              recordTime: fixedNowMs,
              categoryId: expCat.id,
              fromAssetId: usdCard,
              remark: '低于已退已报',
            ),
          ),
          throwsA(isA<Failure>()),
        );
        // Change live rate to 7.50, then edit parent to exact 80.00 USD (= 30 + 50) -> net base == 0!
        await ccyService.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.50',
        );
        await ledger.saveRecord(
          commandId: cmd(),
          recordId: reimbId,
          draft: RecordDraft(
            type: RecordType.reimbursable,
            money: Money.parse('80.00', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs,
            categoryId: expCat.id,
            fromAssetId: usdCard,
            remark: '恰好100%边界',
          ),
        );
        final reimbRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(reimbId))).getSingle();
        final aggExact = aggregateIncomeExpense([statEntryOf(reimbRow)]);
        expect(aggExact.expense, BigInt.zero);
        expect(aggExact.income, BigInt.zero);

        // 4. Deleting a partial FX refund child while another remains, then adding
        //    a final tail refund to 100%, still closes net base to exact 0.
        await ccyService.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.25',
        );
        final smallExpId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('0.03', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs + 5000,
            categoryId: expCat.id,
            assetId: usdCard,
            remark: '三分美元',
          ),
        );
        final rf1 = await ledger.addRefund(
          commandId: cmd(),
          originId: smallExpId,
          amount: Money.parse('0.01', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs + 6000,
        );
        await ledger.addRefund(
          commandId: cmd(),
          originId: smallExpId,
          amount: Money.parse('0.01', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs + 7000,
        );
        await ledger.addRefund(
          commandId: cmd(),
          originId: smallExpId,
          amount: Money.parse('0.01', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs + 8000,
        );
        await ledger.deleteRecord(commandId: cmd(), recordId: rf1);
        await ledger.addRefund(
          commandId: cmd(),
          originId: smallExpId,
          amount: Money.parse('0.01', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs + 9000,
        );
        final smallRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(smallExpId))).getSingle();
        final aggSmall = aggregateIncomeExpense([statEntryOf(smallRow)]);
        expect(aggSmall.expense, BigInt.zero);
        expect(aggSmall.income, BigInt.zero);
      },
    );

    test(
      'P1-4 across all 5 base-currency stats views: 100% settled FX expense & reimbursable via partial refund + reimbursement under fluctuating live rates close to exact 0 in income_expense, category_stats, tag_stats, budget_rules, and annual_report',
      () async {
        final ccySvc = CurrencyService(db);
        final catSvc = CatalogService(db);
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        final usdCard = await ledger.createAsset(
          commandId: cmd(),
          name: '外币结算卡',
          currency: 'USD',
          initial: Money.parse('1000.00', currency: 'USD'),
        );
        final allCats = await (db.select(
          db.recordCategories,
        )..where((t) => t.accountBookId.equals(defaultBookId))).get();
        final foodCat = allCats.firstWhere((c) => c.name == '餐饮');
        final bizTagId = await catSvc.createTag(commandId: cmd(), name: '外币差旅');

        // 1. Regular FX expense 100.00 USD @ 7.20 (bm = 72000), settled with:
        //    - partial refund 40.00 USD when live rate is 7.50
        //    - tail refund 60.00 USD when live rate is 7.80
        final expId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('100.00', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs - 100000,
            categoryId: foodCat.id,
            assetId: usdCard,
            tagIds: [bizTagId],
          ),
        );

        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.50',
        );
        await ledger.addRefund(
          commandId: cmd(),
          originId: expId,
          amount: Money.parse('40.00', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs - 80000,
        );

        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.80',
        );
        await ledger.addRefund(
          commandId: cmd(),
          originId: expId,
          amount: Money.parse('60.00', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs - 60000,
        );

        // 2. FX reimbursable 0.03 USD @ 7.25 (bm = 22 fen), settled 100% via:
        //    - partial refund 0.01 USD when live rate is 7.55
        //    - partial reimbursement 0.01 USD when live rate is 7.75
        //    - tail reimbursement 0.01 USD when live rate is 7.95
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.25',
        );
        final reimbId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.reimbursable,
            money: Money.parse('0.03', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs - 50000,
            categoryId: foodCat.id,
            fromAssetId: usdCard,
            tagIds: [bizTagId],
          ),
        );
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.55',
        );
        await ledger.addRefund(
          commandId: cmd(),
          originId: reimbId,
          amount: Money.parse('0.01', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs - 40000,
        );
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.75',
        );
        await ledger.addReimbursement(
          commandId: cmd(),
          originId: reimbId,
          amount: Money.parse('0.01', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs - 30000,
        );
        await ccySvc.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.95',
        );
        await ledger.addReimbursement(
          commandId: cmd(),
          originId: reimbId,
          amount: Money.parse('0.01', currency: 'USD'),
          assetId: usdCard,
          recordTime: fixedNowMs - 20000,
        );

        final allRows = await db.select(db.records).get();
        final allTags = await db.select(db.tags).get();
        final allTagLinks = await db.select(db.tagRecords).get();
        final recordTagIds = <String, List<String>>{};
        for (final link in allTagLinks) {
          recordTagIds
              .putIfAbsent(link.recordId, () => <String>[])
              .add(link.tagId);
        }
        final catMetaMap = <int, CategoryMeta>{
          for (final c in allCats) c.id: categoryMetaOf(c),
        };
        final catEntries = [
          for (final r in allRows)
            categoryStatEntryOf(
              r,
              tagIds: recordTagIds[r.recordId] ?? const <String>[],
            ),
        ];
        final tagMetas = [
          for (final t in allTags)
            TagStatMeta(
              tagId: t.tagId,
              name: t.name,
              parentId: t.parentTagId,
              isGroup: t.parent == 1,
              color: t.color,
              sort: t.sort,
              hidden: t.hidden,
            ),
        ];
        final nowDt = DateTime.fromMillisecondsSinceEpoch(fixedNowMs);
        final monthPeriod = BillingPeriod.containing(nowDt, 1);

        // View 1: income_expense.dart (Home / Calendar)
        final ie = aggregateIncomeExpense(
          allRows.map(statEntryOf),
          target: 'CNY',
        );
        expect(ie.expense, BigInt.zero);
        expect(ie.income, BigInt.zero);

        // View 2: category_stats.dart
        final catExp = aggregateCategoryStats(
          entries: catEntries,
          categories: catMetaMap,
          period: monthPeriod,
          dimension: StatDimension.expense,
          now: nowDt,
          targetCurrency: 'CNY',
        );
        final catInc = aggregateCategoryStats(
          entries: catEntries,
          categories: catMetaMap,
          period: monthPeriod,
          dimension: StatDimension.income,
          now: nowDt,
          targetCurrency: 'CNY',
        );
        expect(catExp.headerTotalMinor, BigInt.zero);
        expect(catInc.headerTotalMinor, BigInt.zero);
        expect(
          catExp.firstLevelRows.fold(
            BigInt.zero,
            (sum, r) => sum + r.moneyMinor,
          ),
          BigInt.zero,
        );
        expect(catInc.firstLevelRows, isEmpty);

        // View 3: tag_stats.dart (rankings + single tag detail)
        final tagRankExp = computeTagRankings(
          entries: catEntries,
          recordTagIds: recordTagIds,
          tags: tagMetas,
          bucket: StatBucket.expense,
          targetCurrency: 'CNY',
        );
        final tagRankInc = computeTagRankings(
          entries: catEntries,
          recordTagIds: recordTagIds,
          tags: tagMetas,
          bucket: StatBucket.income,
          targetCurrency: 'CNY',
        );
        final singleTag = computeSingleTagStats(
          targetTagId: bizTagId,
          entries: catEntries,
          recordTagIds: recordTagIds,
          tags: tagMetas,
          categories: catMetaMap,
          targetCurrency: 'CNY',
        );
        expect(tagRankExp.totalMinor, BigInt.zero);
        expect(tagRankInc.totalMinor, BigInt.zero);
        expect(singleTag.totalExpense, BigInt.zero);
        expect(singleTag.totalIncome, BigInt.zero);
        expect(singleTag.netBalance, BigInt.zero);

        // View 4: budget_rules.dart (total budget + category budget)
        final budgetInputs = [
          for (final r in allRows)
            BudgetRecordInput(
              recordId: r.recordId,
              recordCatId: r.recordCatId,
              entry: statEntryOf(r),
            ),
        ];
        final totalBudgetUsage = computeTotalBudgetUsage(
          amountMinor: BigInt.from(100000),
          records: budgetInputs,
          target: 'CNY',
        );
        final catBudgetUsage = computeCategoryBudgetUsage(
          category: BudgetCategoryNode(
            id: foodCat.id,
            name: foodCat.name,
            type: foodCat.type,
            parentCatId: foodCat.parentCatId,
          ),
          allCategories: [
            for (final c in allCats)
              BudgetCategoryNode(
                id: c.id,
                name: c.name,
                type: c.type,
                parentCatId: c.parentCatId,
              ),
          ],
          amountMinor: BigInt.from(100000),
          budgetType: BudgetTypeCode.expenseCategory,
          records: budgetInputs,
          target: 'CNY',
        );
        expect(totalBudgetUsage.rawUsedMinor, BigInt.zero);
        expect(totalBudgetUsage.displayUsedMinor, BigInt.zero);
        expect(catBudgetUsage.rawUsedMinor, BigInt.zero);
        expect(catBudgetUsage.displayUsedMinor, BigInt.zero);

        // View 5: annual_report.dart & AnnualReportQueries
        final annualViaQuery = await AnnualReportQueries(db)
            .watchAnnualReport(
              year: 2026,
              startDay: 1,
              bookId: defaultBookId,
              baseCurrency: 'CNY',
            )
            .first;
        expect(annualViaQuery.totalExpense, BigInt.zero);
        expect(annualViaQuery.totalIncome, BigInt.zero);
        expect(annualViaQuery.topExpenseCategories, isEmpty);
        expect(annualViaQuery.topIncomeCategories, isEmpty);

        final annualPure = computeAnnualReport(
          year: 2026,
          startDay: 1,
          baseCurrency: 'CNY',
          records: [
            for (final r in allRows)
              if (r.type != RecordType.reimburseReceipt)
                AnnualRecordItem(
                  id: r.recordId,
                  type: r.type,
                  subType: r.subType,
                  moneyMinor: r.moneyMinor,
                  discountMinor: r.discountMinor,
                  currency: RecordExtra.parse(r.extraInfo).currency,
                  relations: RecordRelations.parse(r.relInfo),
                  installment: r.installment,
                  excludeExIn: r.excludeExIn,
                  excludeBudget: r.excludeBudget,
                  recordTime: r.recordTime,
                  bookId: r.accountBookId,
                  categoryId: r.recordCatId,
                  categoryName: foodCat.name,
                  assetId: usdCard,
                  assetName: '外币结算卡',
                ),
          ],
        );
        expect(annualPure.totalExpense, BigInt.zero);
        expect(annualPure.totalIncome, BigInt.zero);
      },
    );
  });
}
