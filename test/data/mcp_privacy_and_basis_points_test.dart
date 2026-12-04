import 'dart:convert';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/automation/mcp_tool_dispatcher.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/debt/debt_service.dart';
import 'package:tallyisle/data/installment/installment_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/periodic/periodic_service.dart';
import 'package:tallyisle/data/savings/savings_service.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/data/tools/wish_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/mcp_rules.dart';
import 'package:tallyisle/domain/rules/periodic_records.dart';
import 'package:tallyisle/domain/rules/savings_plan.dart';

Map<String, Object?> _decodeToolResult(Map<String, Object?> response) {
  expect(response['error'], isNull, reason: 'Unexpected RPC error: $response');
  final result = response['result']! as Map<String, Object?>;
  expect(
    result['isError'],
    isNot(true),
    reason: 'Unexpected tool error: $result',
  );
  final content = result['content']! as List<Object?>;
  final text = (content.single! as Map<String, Object?>)['text']! as String;
  return jsonDecode(text) as Map<String, Object?>;
}

Map<String, Object?> _decodeResourceResult(Map<String, Object?> response) {
  expect(response['error'], isNull, reason: 'Unexpected RPC error: $response');
  final result = response['result']! as Map<String, Object?>;
  final contents = result['contents']! as List<Object?>;
  final text = (contents.single! as Map<String, Object?>)['text']! as String;
  return jsonDecode(text) as Map<String, Object?>;
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test(
    'A-03 & A-09 MCP privacy anti-deduction loop (hiddenAmountAssetIds, hideOverviewHeader, hideAssetMoney) across overview, assets, catalog, create_record replay, list_plans_and_notes, and negative get_budgets ratio',
    () async {
      final nowMs = DateTime(2026, 7, 15, 12, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      addTearDown(db.close);

      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);
      final instSvc = InstallmentService(db);
      final periodicSvc = PeriodicService(db);
      final savingsSvc = SavingsService(db);
      final wishSvc = WishService(db);
      final settingsSvc = AppSettingsService(db);
      final dispatcher = McpToolDispatcher(db);

      final cats = await db.select(db.recordCategories).get();
      final expCats = cats
          .where((c) => c.type == RecordDirection.expense)
          .toList();
      final expCatId = expCats[0].id;
      final expCat2Id = expCats[1].id;

      final bankId = await ledger.createAsset(
        commandId: 'mk-bank',
        name: '工资卡',
        initial: Money.parse('1000.00'),
      );
      final walletId = await ledger.createAsset(
        commandId: 'mk-wallet',
        name: '零钱包',
        initial: Money.parse('250.00'),
      );
      final creditId = await ledger.createAsset(
        commandId: 'mk-credit',
        name: '招行信用卡',
        type: AssetType.credit,
        subType: 0,
        initial: Money.minor(BigInt.zero),
        limit: Money.parse('20000.00'),
        creditInfo:
            (CreditInfo()
                  ..billDay = 10
                  ..repaymentDay = 28)
                .encode(),
      );
      final debtId = await debtSvc.createDebt(
        commandId: 'mk-debt',
        subType: AssetType.debtLend,
        name: '同事周转',
        principal: Money.parse('400.00'),
        fundingAssetId: bankId,
        bookId: defaultBookId,
        startDate: nowMs,
      );

      // Reimbursable expense on bankId -> pending_reimbursements
      await ledger.saveRecord(
        commandId: 'mk-reimb',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('80.00'),
          bookId: defaultBookId,
          recordTime: nowMs,
          categoryId: expCatId,
          assetId: bankId,
          remark: '出差打车',
        ),
      );

      // Installment on creditId
      await instSvc.createInstallment(
        commandId: 'mk-inst',
        draft: InstallmentDraft(
          name: '笔记本分期',
          catId: expCatId,
          principal: Money.parse('600.00'),
          periods: 6,
          charge: Money.parse('6.00'),
          startDateMs: nowMs,
          assetId: creditId,
          bookId: defaultBookId,
          catchUpDueNow: false,
        ),
      );

      // Periodic rule on bankId
      await periodicSvc.savePeriod(
        commandId: 'mk-period',
        draft: PeriodicDraft(
          recordType: RecordType.expense,
          money: Money.parse('30.00'),
          bookId: defaultBookId,
          periodType: PeriodType.monthly,
          periodTypeDates: const <String>['15'],
          periodStartDate: nowMs + 86400000,
          categoryId: expCatId,
          assetId: bankId,
          remark: '视频会员',
        ),
      );

      // Savings plan transferring from bankId -> walletId
      await savingsSvc.savePlan(
        commandId: 'mk-savings',
        draft: SavingsPlanDraft(
          name: '旅行基金',
          planType: SavingsPlanType.free,
          cycleType: SavingsCycleType.free,
          startDateMs: nowMs,
          customPlanMoneyMinor: BigInt.from(500000),
          fromAssetId: bankId,
          toAssetId: walletId,
          bookId: defaultBookId,
        ),
      );

      // Wish
      await wishSvc.createWish(
        commandId: 'mk-wish',
        content: '降噪耳机',
        value: Money.parse('1599.00'),
      );

      Future<Map<String, Object?>> callTool(
        String name, [
        Map<String, Object?> args = const <String, Object?>{},
      ]) async {
        final resp = await dispatcher.dispatchDecoded(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'tools/call',
          'params': <String, Object?>{'name': name, 'arguments': args},
        }, permissionTier: McpPermissionTier.fullAccess);
        return _decodeToolResult(resp!);
      }

      Future<Map<String, Object?>> readResource(String uri) async {
        final resp = await dispatcher.dispatchDecoded(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 2,
          'method': 'resources/read',
          'params': <String, Object?>{'uri': uri},
        }, permissionTier: McpPermissionTier.fullAccess);
        return _decodeResourceResult(resp!);
      }

      Future<void> setDisplayPrefs(AssetListDisplayPrefs prefs) async {
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              Preference(
                key: prefKeyAssetListDisplayPrefs,
                value: prefs.encode(),
              ),
            );
      }

      // 1. Baseline: no hiding -> overview and all accounts show real figures.
      final baseOverview = await callTool('get_overview');
      final baseAssetOverview =
          baseOverview['asset_overview']! as Map<String, Object?>;
      expect(baseAssetOverview['net_worth_decimal'], isNot('***'));
      expect(baseAssetOverview['net_worth_minor'], isNotNull);

      // 2. Single-account hide on `bankId` -> anti-deduction masks overview
      //    totals in both get_overview and tallyisle://overview, masks bankId
      //    while keeping walletId visible in list_catalog & tallyisle://assets,
      //    and masks plans linked to bankId in list_plans_and_notes!
      await setDisplayPrefs(
        AssetListDisplayPrefs.defaults.copyWith(
          hiddenAmountAssetIds: <int>{bankId, creditId, debtId},
        ),
      );

      final singleOverview = await callTool('get_overview');
      final singleAssetOverview =
          singleOverview['asset_overview']! as Map<String, Object?>;
      expect(singleOverview['money_hidden'], isTrue);
      expect(singleAssetOverview['net_worth_decimal'], '***');
      expect(singleAssetOverview['total_assets_decimal'], '***');
      expect(singleAssetOverview['total_liabilities_decimal'], '***');
      expect(singleAssetOverview['net_worth_minor'], isNull);

      final resOverview = await readResource('tallyisle://overview');
      final resAssetOverview =
          resOverview['asset_overview']! as Map<String, Object?>;
      expect(resAssetOverview['net_worth_decimal'], '***');

      final resAssets = await readResource('tallyisle://assets');
      final assetItems = (resAssets['accounts']! as List<Object?>)
          .cast<Map<String, Object?>>();
      final resAssetOverviewFromAssets =
          resAssets['overview']! as Map<String, Object?>;
      expect(resAssetOverviewFromAssets['net_worth_decimal'], '***');

      final bankRes = assetItems.singleWhere((a) => a['id'] == bankId);
      final walletRes = assetItems.singleWhere((a) => a['id'] == walletId);
      final creditRes = assetItems.singleWhere((a) => a['id'] == creditId);
      expect(bankRes['balance_decimal'], '***');
      expect(bankRes['balance_minor'], isNull);
      expect(walletRes['balance_decimal'], '250.00');
      expect(walletRes['balance_minor'], '25000');
      expect(creditRes['balance_decimal'], '***');
      expect(creditRes['credit_limit_decimal'], '***');
      expect(creditRes['uncredited_installment_decimal'], '***');

      final catalog = await callTool('list_catalog');
      final catAssets = (catalog['accounts']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(
        catAssets.singleWhere((a) => a['id'] == bankId)['balance_decimal'],
        '***',
      );
      expect(
        catAssets.singleWhere((a) => a['id'] == walletId)['balance_decimal'],
        '250.00',
      );

      final plans = await callTool('list_plans_and_notes');
      final reimbMap = plans['pending_reimbursements']! as Map<String, Object?>;
      expect(reimbMap['pending_total_decimal'], '***');
      expect(reimbMap['pending_total_minor'], isNull);
      final reimbItem =
          (reimbMap['items']! as List<Object?>).single! as Map<String, Object?>;
      expect(reimbItem['remaining_decimal'], '***');
      expect(reimbItem['remaining_minor'], isNull);

      final debtItem =
          (plans['debts']! as List<Object?>).single! as Map<String, Object?>;
      expect(debtItem['balance_decimal'], '***');
      expect(debtItem['balance_minor'], isNull);

      final instItem =
          (plans['installments']! as List<Object?>).single!
              as Map<String, Object?>;
      expect(instItem['principal_decimal'], '***');
      expect(instItem['charge_decimal'], '***');

      final periodItem =
          (plans['periodic_rules']! as List<Object?>).single!
              as Map<String, Object?>;
      expect(periodItem['money_decimal'], '***');
      expect(periodItem['money_minor'], isNull);

      final savingsItem =
          (plans['savings_plans']! as List<Object?>).single!
              as Map<String, Object?>;
      expect(savingsItem['plan_money_decimal'], '***');
      expect(savingsItem['saved_money_decimal'], '***');

      // Wish is not tied to an account -> visible until global hideAssetMoney is enabled!
      final wishBeforeGlobal =
          (plans['wishes']! as List<Object?>).single! as Map<String, Object?>;
      expect(wishBeforeGlobal['value_decimal'], '1599.00');

      // 3. create_record on visible walletId vs replay after hiding walletId.
      final createdVisible = await callTool('create_record', <String, Object?>{
        'command_id': 'mcp-wallet-exp-1',
        'type': 'expense',
        'amount': '10.00',
        'category': '$expCatId',
        'asset': '$walletId',
        'remark': '早餐',
      });
      expect(createdVisible['asset_balance_decimal'], '240.00');
      expect(createdVisible['asset_balance_minor'], '24000');

      await setDisplayPrefs(
        AssetListDisplayPrefs.defaults.copyWith(
          hiddenAmountAssetIds: <int>{walletId},
        ),
      );
      final replayedMasked = await callTool('create_record', <String, Object?>{
        'command_id': 'mcp-wallet-exp-1',
        'type': 'expense',
        'amount': '10.00',
        'category': '$expCatId',
        'asset': '$walletId',
        'remark': '早餐',
      });
      expect(replayedMasked['asset_balance_decimal'], '***');
      expect(replayedMasked['asset_balance_minor'], isNull);
      expect(replayedMasked['money_hidden'], isTrue);

      // 4. Global hideAssetMoney masks wishes as well.
      final curSettings = await settingsSvc.getSettings();
      await settingsSvc.saveSettings(
        commandId: 'enable-global-hide',
        settings: curSettings.copyWith(hideAssetMoney: true),
      );
      final plansGlobal = await callTool('list_plans_and_notes');
      final wishMasked =
          (plansGlobal['wishes']! as List<Object?>).single!
              as Map<String, Object?>;
      expect(wishMasked['value_decimal'], '***');
      expect(wishMasked['value_minor'], isNull);

      // 5. A-09: get_statistics with negative net category spend (-3.00 in expCatId + 1003.00 in expCat2Id -> total 1000.00, expCatId = -30 bp -> "-0.30%").
      await settingsSvc.saveSettings(
        commandId: 'disable-global-hide',
        settings: curSettings.copyWith(hideAssetMoney: false),
      );
      await db
          .into(db.records)
          .insert(
            RecordsCompanion.insert(
              recordId: 'cat2-pos-exp',
              recordTime: nowMs + 500,
              createDate: Value(nowMs + 500),
              type: RecordType.expense,
              moneyMinor: BigInt.from(100300),
              recordCatId: Value(expCat2Id),
              assetId: Value(walletId),
              accountBookId: defaultBookId,
            ),
          );
      await db
          .into(db.records)
          .insert(
            RecordsCompanion.insert(
              recordId: 'standalone-neg-refund',
              recordTime: nowMs + 1000,
              createDate: Value(nowMs + 1000),
              type: RecordType.expense,
              subType: const Value(-1),
              moneyMinor: BigInt.from(-1300),
              recordCatId: Value(expCatId),
              assetId: Value(walletId),
              accountBookId: defaultBookId,
            ),
          );
      final statsRes = await callTool('get_statistics', <String, Object?>{
        'start_date': '2026-07-01',
        'end_date': '2026-07-31',
      });
      final expRows =
          ((statsRes['category_stats']! as Map<String, Object?>)['expense']!
                  as List<Object?>)
              .cast<Map<String, Object?>>();
      final negCatRow = expRows.singleWhere(
        (r) => r['category_id'] == expCatId,
      );
      final posCatRow = expRows.singleWhere(
        (r) => r['category_id'] == expCat2Id,
      );
      // [P2-04]: Negative category net row gets 0 bp ("0.00%") and positive
      // category row measures against positive category sum (10000 bp / "100.00%", never >100%).
      expect(negCatRow['ratio_basis_points'], 0);
      expect(negCatRow['ratio_text'], '0.00%');
      expect(posCatRow['ratio_basis_points'], 10000);
      expect(posCatRow['ratio_text'], '100.00%');
    },
  );
}
