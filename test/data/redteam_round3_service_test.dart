import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/automation/mcp_tool_dispatcher.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/csv_import/csv_excel_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/debt/debt_service.dart';
import 'package:tallyisle/data/installment/installment_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/repo/ledger_queries.dart' show statEntryOf;
import 'package:tallyisle/data/savings/savings_service.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/data/settings/data_health_service.dart';
import 'package:tallyisle/data/tools/batch_record_service.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/csv_excel_rules.dart';
import 'package:tallyisle/domain/rules/currency_rates.dart';
import 'package:tallyisle/domain/rules/data_health_rules.dart';
import 'package:tallyisle/domain/rules/income_expense.dart';
import 'package:tallyisle/domain/rules/mcp_rules.dart';
import 'package:tallyisle/domain/rules/savings_plan.dart';

Map<String, Object?> _decodeMcpResult(Map<String, Object?> rpcResponse) {
  final res = rpcResponse['result']! as Map<String, Object?>;
  final content =
      (res['content']! as List<Object?>).first! as Map<String, Object?>;
  return jsonDecode(content['text']! as String) as Map<String, Object?>;
}

Uint8List _encodeCsvRows(List<List<String>> rows) {
  final text = rows.map((r) => r.join(',')).join('\n');
  return Uint8List.fromList(<int>[0xEF, 0xBB, 0xBF, ...utf8.encode('$text\n')]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('Red-Team Round-3 Service, MCP, Installment & CSV/Batch Golden Vectors', () {
    test(
      '[P0-01 & P2-02] MCP update_record blocks cross-currency account/fee swaps without explicit amounts, preserves sc!=oldAc source snapshot on card swap, and locks settled accounts',
      () async {
        final nowMs = DateTime(2026, 7, 10, 10, 0).millisecondsSinceEpoch;
        final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
        addTearDown(db.close);
        await db.select(db.accountBooks).get();

        final ledger = LedgerService(db);
        final currSvc = CurrencyService(db);
        final dispatcher = McpToolDispatcher(db);

        await currSvc.saveCurrency(
          commandId: 'mk-krw',
          code: 'KRW',
          name: '韩元',
          symbol: '₩',
          price: '0.0052',
          rateToAnchorOverride: '192.30769231',
        );
        await currSvc.saveCurrency(
          commandId: 'mk-usd',
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.10',
          rateToAnchorOverride: '0.14084507',
        );
        await currSvc.saveCurrency(
          commandId: 'mk-eur',
          code: 'EUR',
          name: '欧元',
          symbol: '€',
          price: '7.80',
          rateToAnchorOverride: '0.12820513',
        );

        final krwCardId = await ledger.createAsset(
          commandId: 'mk-krw-card',
          name: '韩元卡',
          currency: 'KRW',
          initial: Money.parse('500000.00', currency: 'KRW'),
        );
        final usdCardId = await ledger.createAsset(
          commandId: 'mk-usd-card',
          name: '美元卡',
          currency: 'USD',
          initial: Money.parse('1000.00', currency: 'USD'),
        );
        final cnyCardId = await ledger.createAsset(
          commandId: 'mk-cny-card',
          name: '人民币卡',
          currency: 'CNY',
          initial: Money.parse('5000.00'),
        );
        final eurCardId = await ledger.createAsset(
          commandId: 'mk-eur-card',
          name: '欧元卡',
          currency: 'EUR',
          initial: Money.parse('1000.00', currency: 'EUR'),
        );

        Future<Map<String, Object?>> callRaw(
          String name,
          Map<String, Object?> args,
        ) async {
          final resp = await dispatcher.dispatchDecoded(<String, Object?>{
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'tools/call',
            'params': <String, Object?>{'name': name, 'arguments': args},
          }, permissionTier: McpPermissionTier.fullAccess);
          return resp!['result']! as Map<String, Object?>;
        }

        // 1. Same-currency KRW expense (100,000 KRW + 10,000 KRW discount):
        // Swapping `asset` to USD card WITHOUT `amount` & `discount` MUST fail!
        final createKrw = await callRaw('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '100000.00',
          'discount': '10000.00',
          'category': '餐饮',
          'asset': '韩元卡',
        });
        expect(createKrw['isError'], isFalse);
        final krwRecId =
            (jsonDecode(
                      ((createKrw['content']! as List).first as Map)['text']
                          as String,
                    )
                    as Map)['record_id']!
                as String;

        final blockedSwap1 = await callRaw('update_record', <String, Object?>{
          'record_id': krwRecId,
          'asset': '美元卡',
        });
        expect(blockedSwap1['isError'], isTrue);
        // Providing amount without discount when discountMinor > 0 also blocked!
        final blockedSwapDisc = await callRaw(
          'update_record',
          <String, Object?>{
            'record_id': krwRecId,
            'asset': '美元卡',
            'amount': '73.24',
          },
        );
        expect(blockedSwapDisc['isError'], isTrue);
        // USD card untouched ($1000.00)
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(usdCardId))).getSingle()).balanceMinor,
          BigInt.from(100000),
        );

        // Explicit amount + discount succeeds cleanly!
        final validSwap = await callRaw('update_record', <String, Object?>{
          'record_id': krwRecId,
          'asset': '美元卡',
          'amount': '73.00',
          'discount': '7.00',
        });
        expect(validSwap['isError'], isFalse);
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(krwCardId))).getSingle()).balanceMinor,
          BigInt.from(50000000),
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(usdCardId))).getSingle()).balanceMinor,
          BigInt.from(92700), // 1000.00 - 73.00 = 927.00 USD
        );

        // 2. Cross-currency transfer fee_from_target toggle without explicit fee MUST fail!
        final createTr = await callRaw('create_record', <String, Object?>{
          'type': 'transfer',
          'amount': '100000.00',
          'fee': '1000.00',
          'fee_from_target': false,
          'from_asset': '韩元卡',
          'to_asset': '美元卡',
        });
        expect(createTr['isError'], isFalse);
        final trId =
            (jsonDecode(
                      ((createTr['content']! as List).first as Map)['text']
                          as String,
                    )
                    as Map)['record_id']!
                as String;

        final blockedFeeToggle = await callRaw(
          'update_record',
          <String, Object?>{'record_id': trId, 'fee_from_target': true},
        );
        expect(blockedFeeToggle['isError'], isTrue);

        final validFeeToggle = await callRaw('update_record', <String, Object?>{
          'record_id': trId,
          'fee_from_target': true,
          'fee': '1.50',
        });
        expect(validFeeToggle['isError'], isFalse);

        // 3. Existing cross-currency source bill ($50 USD spent on CNY card: sc=USD != oldAc=CNY)
        // Swapping `asset` from CNY card -> EUR card WITHOUT `amount` preserves ($50 USD) source gross!
        final ratesP001 = RateTable(<String, String>{
          'CNY': '1',
          'USD': '0.14084507',
          'EUR': '0.12820513',
        });
        final usdOnCnyMinor = ratesP001.convert(
          BigInt.from(5000),
          'USD',
          'CNY',
        );
        final usdOnCnySnap = billSnapshot(
          source: 'USD',
          sourceMinor: BigInt.from(5000),
          account: 'CNY',
          assetMinor: usdOnCnyMinor,
          rates: ratesP001,
        )!;
        final fxExpId = await ledger.saveRecord(
          commandId: 'mk-fx-source-exp',
          draft: RecordDraft(
            bookId: defaultBookId,
            type: RecordType.expense,
            money: Money.minor(usdOnCnySnap.assetNet!, 'CNY'),
            recordTime: nowMs,
            categoryId: 1,
            assetId: cnyCardId,
            remark: '海淘美元消费',
            extra: RecordExtra()..currency = usdOnCnySnap,
          ),
        );
        final fxSwapToEur = await callRaw('update_record', <String, Object?>{
          'record_id': fxExpId,
          'asset': '欧元卡',
        });
        expect(fxSwapToEur['isError'], isFalse);
        final swappedRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(fxExpId))).getSingle();
        final swappedSnap = RecordExtra.parse(swappedRow.extraInfo).currency!;
        expect(swappedSnap.sourceCode, 'USD');
        expect(swappedSnap.sourceGross, BigInt.from(5000));
        expect(swappedSnap.assetCode, 'EUR');
        expect(swappedRow.assetId, eurCardId);

        // Simultaneously editing `discount` (or changing `type` away from expense/income
        // when `discountMinor > 0`) while swapping target card currency WITHOUT `amount`
        // MUST reject with INVALID_ARGUMENT instead of wiping `(sc, sm)`!
        final blockedFxCardPlusDisc = await callRaw(
          'update_record',
          <String, Object?>{
            'record_id': fxExpId,
            'asset': '人民币卡',
            'discount': '5.00',
          },
        );
        expect(blockedFxCardPlusDisc['isError'], isTrue);

        // 4. [P2-02]: AssetStatus.settled account blocks amount mutation on historical bill!
        final settledCardId = await ledger.createAsset(
          commandId: 'mk-settled-card',
          name: '已结清旧卡',
          initial: Money.parse('100.00'),
        );
        final settledBillId = await ledger.saveRecord(
          commandId: 'mk-settled-bill',
          draft: RecordDraft(
            bookId: defaultBookId,
            type: RecordType.expense,
            money: Money.parse('100.00'),
            recordTime: nowMs,
            categoryId: 1,
            assetId: settledCardId,
          ),
        );
        await ledger.setAssetStatus(
          commandId: 'set-settled-p202',
          assetId: settledCardId,
          status: AssetStatus.settled,
        );

        final settledMutateAmt = await callRaw(
          'update_record',
          <String, Object?>{'record_id': settledBillId, 'amount': '600.00'},
        );
        expect(settledMutateAmt['isError'], isTrue);
        expect(
          (await (db.select(
                db.assets,
              )..where((t) => t.id.equals(settledCardId))).getSingle())
              .balanceMinor,
          BigInt.zero,
        );
        // Remark-only edit on settled account remains allowed
        final settledRemarkOnly = await callRaw(
          'update_record',
          <String, Object?>{'record_id': settledBillId, 'remark': '归档备注补充'},
        );
        expect(settledRemarkOnly['isError'], isFalse);
      },
    );

    test(
      '[P0-02] Local InstallmentService (updateInstallment, runCatchUp, settleEarly) stays 100% conserved with DataHealth after deleting a credited child bill',
      () async {
        var nowMs = DateTime(2026, 1, 15, 10, 0).millisecondsSinceEpoch;
        final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
        addTearDown(db.close);
        await db.select(db.accountBooks).get();

        final ledger = LedgerService(db);
        final instSvc = InstallmentService(db);
        final healthSvc = DataHealthService(db);

        final creditId = await ledger.createAsset(
          commandId: 'mk-credit-p002',
          name: '招行白金卡',
          type: AssetType.credit,
          subType: 0,
          initial: Money.zero(),
          limit: Money.parse('20000.00'),
        );

        final instId = await instSvc.createInstallment(
          commandId: 'mk-inst-p002',
          draft: InstallmentDraft(
            name: 'iPhone分期',
            bookId: defaultBookId,
            catId: 1,
            assetId: creditId,
            principal: Money.parse('3000.00'),
            periods: 3,
            charge: Money.zero(),
            startDateMs: DateTime(2026, 1, 10, 9).millisecondsSinceEpoch,
            principalCounted: true,
            catchUpDueNow: true,
          ),
        );
        // Period 1 (`1000.00`) auto-posted because startDate <= nowMs
        final p1Row = (await db.select(db.records).get()).single;
        expect(p1Row.moneyMinor, BigInt.from(100000));

        // User deletes period 1 child bill!
        await ledger.deleteRecord(
          commandId: 'del-inst-p1',
          recordId: p1Row.recordId,
        );
        expect(
          (await healthSvc.checkHealth()).issues.where(
            (i) => i.kind == DataHealthIssueKind.creditInstallmentDrift,
          ),
          isEmpty,
        );

        // 1) Rename via `updateInstallment`: MUST NOT overwrite `credit_info.inst` back to 2000.00!
        await instSvc.updateInstallment(
          commandId: 'upd-inst-name',
          installmentId: instId,
          name: 'iPhone 17 Pro分期',
          catId: 1,
          bookId: defaultBookId,
          excludeBudget: false,
          excludeExIn: false,
        );
        expect(
          uncreditedInstallment(
            (await (db.select(
              db.assets,
            )..where((t) => t.id.equals(creditId))).getSingle()).creditInfo,
          ),
          BigInt.from(300000),
        );
        expect(
          (await healthSvc.checkHealth()).issues.where(
            (i) => i.kind == DataHealthIssueKind.creditInstallmentDrift,
          ),
          isEmpty,
        );

        // 2) Advance clock to Feb 12 and run `runCatchUp()` -> Period 1 MUST NOT resurrect,
        // Period 2 posts (`1000.00`), and `credit_info.inst` becomes `2000.00` (P1 + P3 unposted)!
        nowMs = DateTime(2026, 2, 12, 10, 0).millisecondsSinceEpoch;
        final catchUpRes = await instSvc.runCatchUp();
        expect(catchUpRes.postedPeriodsCount, 1);
        final liveAfterFeb = await db.select(db.records).get();
        expect(liveAfterFeb.map((r) => r.installment).toList(), <String?>[
          '$instId-2',
        ]);
        expect(
          uncreditedInstallment(
            (await (db.select(
              db.assets,
            )..where((t) => t.id.equals(creditId))).getSingle()).creditInfo,
          ),
          BigInt.from(200000),
        );
        expect(
          (await healthSvc.checkHealth()).issues.where(
            (i) => i.kind == DataHealthIssueKind.creditInstallmentDrift,
          ),
          isEmpty,
        );

        // 3) `settleEarly`: settles the full remaining live unposted principal (`2000.00` = P1 + P3)
        // at earliest missing period (`1`), leaving card total debt = `-3000.00` and 0 drift!
        await instSvc.settleEarly(
          commandId: 'settle-early-p002',
          installmentId: instId,
        );
        final cardFinal = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(creditId))).getSingle();
        expect(cardFinal.balanceMinor, BigInt.from(-300000));
        expect(uncreditedInstallment(cardFinal.creditInfo), BigInt.zero);
        expect(
          (await healthSvc.checkHealth()).issues.where(
            (i) => i.kind == DataHealthIssueKind.creditInstallmentDrift,
          ),
          isEmpty,
        );
      },
    );

    test(
      '[P0-03, P1-09.5, P2-01 & P2-03] MCP hidden-account bill exclusion, *** balance_adjust/filter anti-oracle, create_wish & replay privacy, historical savings check-in masking, FX advance floor & parent delete cleanup, and raw JSON depth rejection',
      () async {
        final nowMs = DateTime(2026, 8, 5, 10, 0).millisecondsSinceEpoch;
        final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
        addTearDown(db.close);
        await db.select(db.accountBooks).get();

        final ledger = LedgerService(db);
        final currSvc = CurrencyService(db);
        final savingsSvc = SavingsService(db);
        final settingsSvc = AppSettingsService(db);
        final dispatcher = McpToolDispatcher(db);

        Future<Map<String, Object?>> callRpc(
          String name, [
          Map<String, Object?> args = const <String, Object?>{},
        ]) async {
          final resp = await dispatcher.dispatchDecoded(<String, Object?>{
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'tools/call',
            'params': <String, Object?>{'name': name, 'arguments': args},
          }, permissionTier: McpPermissionTier.fullAccess);
          return resp!;
        }

        // 1. Hidden account (`status == 1`) & `***` account (`hiddenAmountAssetIds`)
        final secretId = await ledger.createAsset(
          commandId: 'mk-secret',
          name: '绝密金库',
          initial: Money.zero(),
        );
        final maskedCardId = await ledger.createAsset(
          commandId: 'mk-masked',
          name: '打码工资卡',
          initial: Money.zero(),
        );
        final targetPocketId = await ledger.createAsset(
          commandId: 'mk-pocket',
          name: '日常存钱袋',
          initial: Money.zero(),
        );
        await ledger.adjustBalance(
          commandId: 'adj-secret',
          assetId: secretId,
          target: Money.parse('500000.00'),
          bookId: defaultBookId,
        );
        await ledger.adjustBalance(
          commandId: 'adj-masked',
          assetId: maskedCardId,
          target: Money.parse('88888.00'),
          bookId: defaultBookId,
        );
        // Savings check-in from `maskedCardId`, then unbind `fromAssetId` on the plan!
        final planId = await savingsSvc.savePlan(
          commandId: 'mk-sav-hist',
          draft: SavingsPlanDraft(
            name: '旅行基金',
            planType: SavingsPlanType.free,
            cycleType: SavingsCycleType.free,
            startDateMs: nowMs,
            customPlanMoneyMinor: BigInt.from(10000000),
            fromAssetId: maskedCardId,
            toAssetId: targetPocketId,
            bookId: defaultBookId,
          ),
        );
        await savingsSvc.checkIn(
          commandId: 'chk-sav-1',
          planId: planId,
          amountMinor: BigInt.from(5000000),
          recordDateMs: nowMs,
          fromAssetId: maskedCardId,
          toAssetId: targetPocketId,
        );
        await (db.update(db.moneySavePlans)..where((t) => t.id.equals(planId)))
            .write(const MoneySavePlansCompanion(fromAssetId: Value(noRef)));

        // Record a normal visible bill on `secretId` BEFORE hiding `secretId` (to test cached replay!)
        final preHideWrite = _decodeMcpResult(
          await callRpc('create_record', <String, Object?>{
            'command_id': 'replay-after-hidden-cmd',
            'type': 'expense',
            'amount': '123.45',
            'category': '餐饮',
            'asset': '绝密金库',
          }),
        );
        expect(preHideWrite['money_hidden'], isNot(isTrue));
        final preHideRecId = preHideWrite['record_id']! as String;
        final preHideUpd = _decodeMcpResult(
          await callRpc('update_record', <String, Object?>{
            'command_id': 'replay-upd-after-hidden-cmd',
            'record_id': preHideRecId,
            'remark': '隐藏前改备注',
          }),
        );
        expect(preHideUpd['money_hidden'], isNot(isTrue));

        final maskedExpId = await ledger.saveRecord(
          commandId: 'mk-masked-exp-rf',
          draft: RecordDraft(
            bookId: defaultBookId,
            type: RecordType.expense,
            money: Money.parse('456.78'),
            recordTime: nowMs + 50,
            categoryId: 1,
            assetId: maskedCardId,
            remark: '打码消费可退测试',
          ),
        );

        // Now hide `secretId` (`status = hidden`) and mark `maskedCardId` as `***`!
        await ledger.setAssetStatus(
          commandId: 'hide-secret',
          assetId: secretId,
          status: AssetStatus.hidden,
        );
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              Preference(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs.defaults
                    .copyWith(hiddenAmountAssetIds: <int>{maskedCardId})
                    .encode(),
              ),
            );

        // `query_records` excludes `绝密金库` completely AND masks `打码工资卡` `type=4` delta!
        final qr = _decodeMcpResult(await callRpc('query_records'));
        final qrJson = jsonEncode(qr);
        expect(qrJson.contains('绝密金库'), isFalse);
        expect(qrJson.contains('500000'), isFalse);
        expect(qrJson.contains('88888'), isFalse);
        expect(qrJson.contains('38888'), isFalse);
        final maskedRows = (qr['records']! as List)
            .cast<Map<String, Object?>>()
            .where(
              (r) =>
                  r['from_asset_id'] == maskedCardId ||
                  r['asset_id'] == maskedCardId,
            )
            .toList();
        expect(maskedRows, isNotEmpty);
        for (final r in maskedRows) {
          expect(r['money_hidden'], isTrue);
          expect(r['money_minor'], isNull);
          expect(r['decimal'], '***');
        }

        // Binary-search probe via `min_amount` MUST skip masked records!
        final qrMinProbe = _decodeMcpResult(
          await callRpc('query_records', <String, Object?>{
            'min_amount': '10000.00',
          }),
        );
        expect(qrMinProbe['records']! as List, isEmpty);

        // Replay of `replay-after-hidden-cmd` after `secretId` became hidden sets `money_hidden: true`!
        final postHideReplay = _decodeMcpResult(
          await callRpc('create_record', <String, Object?>{
            'command_id': 'replay-after-hidden-cmd',
            'type': 'expense',
            'amount': '123.45',
            'category': '餐饮',
            'asset': '绝密金库',
          }),
        );
        expect(postHideReplay['money_hidden'], isTrue);
        expect(postHideReplay['asset_id'], isNull);
        expect(postHideReplay['asset_name'], isNull);
        expect(postHideReplay['money_minor'], isNull);
        expect(postHideReplay['money_decimal'], '***');

        // Replay of `update_record` after `secretId` became hidden ALSO masks money & sets `money_hidden: true`!
        final postHideUpdReplay = _decodeMcpResult(
          await callRpc('update_record', <String, Object?>{
            'command_id': 'replay-upd-after-hidden-cmd',
            'record_id': preHideRecId,
            'remark': '隐藏前改备注',
          }),
        );
        expect(postHideUpdReplay['money_hidden'], isTrue);
        expect(postHideUpdReplay['money_minor'], isNull);
        expect(postHideUpdReplay['money_decimal'], '***');

        // Over-limit `record_refund` on `***` bill MUST mask remaining refundable amount in error message!
        final overRefundMaskedErr =
            (await callRpc('record_refund', <String, Object?>{
                  'origin_id': maskedExpId,
                  'amount': '99999.00',
                }))['result']!
                as Map<String, Object?>;
        expect(overRefundMaskedErr['isError'], isTrue);
        expect(jsonEncode(overRefundMaskedErr).contains('456.78'), isFalse);

        // [P1-09.5]: `list_plans_and_notes` masks `旅行基金` via historical `money_save_plan_record`!
        final plansPayload = _decodeMcpResult(
          await callRpc('list_plans_and_notes'),
        );
        final savItem =
            (plansPayload['savings_plans']! as List).single
                as Map<String, Object?>;
        expect(savItem['saved_money_decimal'], '***');
        expect(savItem['saved_money_minor'], isNull);

        // [P0-03 & P1-09.5]: `list_plans_and_notes` pending reimbursements:
        // ① Excludes a pending reimbursable bill on an active account when a partial
        //    reimbursement receipt touched a `AssetStatus.hidden` account (`secretId`),
        // ② Masks a pending reimbursable bill on an active account when a partial
        //    reimbursement receipt touched a `***` account (`maskedCardId`), and
        // ③ Masks `update_record` return payload on an accountless refund child of `maskedExpId`!
        await ledger.setAssetStatus(
          commandId: 'tmp-unhide-secret-for-reimb',
          assetId: secretId,
          status: AssetStatus.active,
        );
        final reimbToHiddenOriginId = await ledger.saveRecord(
          commandId: 'mk-reimb-to-hidden-origin',
          draft: RecordDraft(
            bookId: defaultBookId,
            type: RecordType.reimbursable,
            money: Money.parse('1000.00'),
            recordTime: nowMs + 60,
            categoryId: 1,
            fromAssetId: targetPocketId,
            remark: '报销入私房钱垫付单',
          ),
        );
        await ledger.addReimbursement(
          commandId: 'mk-reimb-to-hidden-rcpt',
          originId: reimbToHiddenOriginId,
          amount: Money.parse('612.34'),
          assetId: secretId,
          recordTime: nowMs + 61,
        );
        await ledger.setAssetStatus(
          commandId: 'rehide-secret-after-reimb',
          assetId: secretId,
          status: AssetStatus.hidden,
        );

        final reimbToMaskedOriginId = await ledger.saveRecord(
          commandId: 'mk-reimb-to-masked-origin',
          draft: RecordDraft(
            bookId: defaultBookId,
            type: RecordType.reimbursable,
            money: Money.parse('900.00'),
            recordTime: nowMs + 62,
            categoryId: 1,
            fromAssetId: targetPocketId,
            remark: '报销入打码卡垫付单',
          ),
        );
        await ledger.addReimbursement(
          commandId: 'mk-reimb-to-masked-rcpt',
          originId: reimbToMaskedOriginId,
          amount: Money.parse('345.67'),
          assetId: maskedCardId,
          recordTime: nowMs + 63,
        );

        final plansWithLinkedReimb = _decodeMcpResult(
          await callRpc('list_plans_and_notes'),
        );
        final plansWithLinkedJson = jsonEncode(plansWithLinkedReimb);
        expect(plansWithLinkedJson.contains(reimbToHiddenOriginId), isFalse);
        expect(plansWithLinkedJson.contains('报销入私房钱垫付单'), isFalse);
        expect(plansWithLinkedJson.contains('612.34'), isFalse);
        expect(plansWithLinkedJson.contains('61234'), isFalse);
        expect(plansWithLinkedJson.contains('345.67'), isFalse);
        expect(plansWithLinkedJson.contains('34567'), isFalse);
        final pendingReimbMap =
            plansWithLinkedReimb['pending_reimbursements']!
                as Map<String, Object?>;
        expect(pendingReimbMap['money_hidden'], isTrue);
        expect(pendingReimbMap['pending_total_minor'], isNull);
        expect(pendingReimbMap['pending_total_decimal'], '***');
        final maskedReimbItem = (pendingReimbMap['items']! as List)
            .cast<Map<String, Object?>>()
            .singleWhere((i) => i['record_id'] == reimbToMaskedOriginId);
        expect(maskedReimbItem['money_hidden'], isTrue);
        expect(maskedReimbItem['reimbursed_minor'], isNull);
        expect(maskedReimbItem['reimbursed_decimal'], '***');

        final accountlessParentId = await ledger.saveRecord(
          commandId: 'mk-accountless-parent-for-masked-rf',
          draft: RecordDraft(
            bookId: defaultBookId,
            type: RecordType.expense,
            money: Money.parse('200.00'),
            recordTime: nowMs + 64,
            categoryId: 1,
            assetId: noRef,
            remark: '无账户原单但退入打码卡',
          ),
        );
        await ledger.addRefund(
          commandId: 'mk-masked-rf-on-accountless-parent',
          originId: accountlessParentId,
          amount: Money.parse('56.78'),
          assetId: maskedCardId,
          recordTime: nowMs + 65,
        );
        final updAccountlessMaskedParent = _decodeMcpResult(
          await callRpc('update_record', <String, Object?>{
            'command_id': 'upd-accountless-parent-remark',
            'record_id': accountlessParentId,
            'remark': '无户原单改备注不泄密',
          }),
        );
        expect(updAccountlessMaskedParent['money_hidden'], isTrue);
        expect(updAccountlessMaskedParent['money_minor'], isNull);
        expect(updAccountlessMaskedParent['money_decimal'], '***');

        // `create_wish` under `hideAssetMoney == true` masks `value_minor` & `value_decimal`!
        final curSettings = await settingsSvc.getSettings();
        await settingsSvc.saveSettings(
          commandId: 'hide-global-on',
          settings: curSettings.copyWith(hideAssetMoney: true),
        );
        final wishRes = _decodeMcpResult(
          await callRpc('create_wish', <String, Object?>{
            'command_id': 'mk-secret-wish',
            'content': '神秘礼物',
            'value': '9999.00',
          }),
        );
        expect(wishRes['money_hidden'], isTrue);
        expect(wishRes['value_minor'], isNull);
        expect(wishRes['value_decimal'], '***');

        // 2. [P2-01.1 & P2-01.2]: Foreign USD advance partial settle appreciation floor & MCP delete parent cleanup
        await settingsSvc.saveSettings(
          commandId: 'hide-global-off',
          settings: curSettings.copyWith(hideAssetMoney: false),
        );
        await currSvc.saveCurrency(
          commandId: 'mk-usd-650',
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '6.50',
          rateToAnchorOverride: '0.15384615',
        );
        final usdAcctId = await ledger.createAsset(
          commandId: 'mk-usd-adv',
          name: '美元账户',
          currency: 'USD',
          initial: Money.parse('500.00', currency: 'USD'),
        );
        final advParentId = await ledger.saveRecord(
          commandId: 'mk-adv-usd-100',
          draft: RecordDraft(
            bookId: defaultBookId,
            type: RecordType.advanceExpense,
            money: Money.parse('100.00', currency: 'USD'),
            recordTime: nowMs,
            categoryId: 1,
            assetId: usdAcctId,
            remark: '美元预支',
            extra: RecordExtra()
              ..currency = CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(10000),
                assetCode: 'USD',
                assetNet: BigInt.from(10000),
                baseCode: 'CNY',
                baseAmount: BigInt.from(65000),
              ),
          ),
        );
        // Appreciate USD to 7.20 CNY/USD (`1 / 7.20 = 0.13888889`), then settle $95.00 USD (`finish: false`)!
        await currSvc.saveCurrency(
          commandId: 'upd-usd-720',
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
          rateToAnchorOverride: '0.13888889',
        );
        final advChildId = await ledger.settleAdvance(
          commandId: 'settle-adv-95',
          originId: advParentId,
          amount: Money.parse('95.00', currency: 'USD'),
          assetId: usdAcctId,
          recordTime: nowMs + 500,
          finish: false,
        );
        final updatedParent = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(advParentId))).getSingle();
        expect(updatedParent.moneyMinor, BigInt.from(500)); // $5.00 remaining
        final remBase = RecordExtra.parse(
          updatedParent.extraInfo,
        ).currency!.baseAmount!;
        // Pro-rata floor guarantees remaining $5.00 USD has strictly positive CNY baseAmount (>= ¥32.50)!
        expect(remBase >= BigInt.from(3250), isTrue);

        // [P2-01.2]: MCP `delete_record` allows deleting advance parent and cleans `extra_info.adbi` on child!
        final delAdvResp = await callRpc('delete_record', <String, Object?>{
          'record_id': advParentId,
        });
        expect((delAdvResp['result']! as Map)['isError'], isFalse);
        final survivingChild = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(advChildId))).getSingle();
        final childExtra = RecordExtra.parse(survivingChild.extraInfo);
        expect(childExtra.advance, isNull);
        expect(childExtra.raw.containsKey('adbi_origin_id'), isFalse);

        // 3. [P2-03]: Raw JSON nesting depth > 64 returns standard JSON-RPC -32700 Parse Error without StackOverflowError
        final deepJson =
            '{"jsonrpc":"2.0","id":99,"method":"ping","params":${'[' * 120}0${']' * 120}}';
        final rawErr =
            (await dispatcher.dispatchRawJson(
                  deepJson,
                  permissionTier: McpPermissionTier.fullAccess,
                ))!
                as Map<String, Object?>;
        expect((rawErr['error']! as Map)['code'], -32700);
      },
    );

    test(
      '[P1-01..04 & P2-07.1] CSV/Excel accountless FX snapshot, FX transfer + fee import, 3-currency bm parity, batchDelete/undoBatch tail re-anchoring, and undoBatch plan/manual-settled debt guards',
      () async {
        final nowMs = DateTime(2026, 9, 10, 10, 0).millisecondsSinceEpoch;
        final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
        addTearDown(db.close);
        await db.select(db.accountBooks).get();

        final ledger = LedgerService(db);
        final currSvc = CurrencyService(db);
        final csvSvc = CsvExcelService(db);
        final batchSvc = BatchRecordService(db);
        final debtSvc = DebtService(db);
        final savingsSvc = SavingsService(db);

        await currSvc.saveCurrency(
          commandId: 'c-usd',
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.01',
          rateToAnchorOverride: '0.14265335',
        );
        await currSvc.saveCurrency(
          commandId: 'c-eur',
          code: 'EUR',
          name: '欧元',
          symbol: '€',
          price: '7.77',
          rateToAnchorOverride: '0.12870013',
        );

        final cnyCardId = await ledger.createAsset(
          commandId: 'mk-cny',
          name: '招行卡',
          currency: 'CNY',
          initial: Money.parse('10000.00'),
        );
        final usdCardId = await ledger.createAsset(
          commandId: 'mk-usd',
          name: '美元卡',
          currency: 'USD',
          initial: Money.parse('1000.00', currency: 'USD'),
        );
        final eurCardId = await ledger.createAsset(
          commandId: 'mk-eur',
          name: '欧元卡',
          currency: 'EUR',
          initial: Money.parse('1000.00', currency: 'EUR'),
        );

        // 1. [P1-01 & P1-02]: Import 15-col CSV with (a) accountless USD expense & (b) EUR transfer + EUR fee!
        final csv1 = _encodeCsvRows(const <List<String>>[
          csvExportHeader15,
          <String>[
            '2026-09-01 12:00',
            '支出',
            '日常账本',
            '餐饮',
            '',
            '10.00',
            'USD',
            '', // no account!
            '',
            '无账户美元午餐',
            '',
            '',
            '',
            '否',
            '否',
          ],
          <String>[
            '2026-09-02 12:00',
            '转账',
            '日常账本',
            '',
            '',
            '100.00',
            'EUR',
            '招行卡',
            '美元卡',
            '欧元定价跨币种转账',
            '',
            '2.00',
            '',
            '否',
            '否',
          ],
        ]);
        final prev1 = await csvSvc.previewImport(
          fileName: 'fx_cases.csv',
          bytes: csv1,
          targetBookId: defaultBookId,
        );
        expect(prev1.failRows, isEmpty);
        await csvSvc.commitImport(
          commandId: 'imp-fx-1',
          preview: prev1,
          selectedBookId: defaultBookId,
        );

        final allRecs1 = await db.select(db.records).get();
        final noAcctRow = allRecs1.singleWhere((r) => r.remark == '无账户美元午餐');
        final noAcctSnap = RecordExtra.parse(noAcctRow.extraInfo).currency!;
        expect(noAcctSnap.assetCode, 'USD');
        expect(noAcctSnap.assetNet, BigInt.from(1000));
        // Add $4.00 USD refund onto accountless USD bill -> net expense in CNY must be ~¥42.06 (NOT negative!)
        await ledger.addRefund(
          commandId: 'ref-noacct-usd',
          originId: noAcctRow.recordId,
          amount: Money.parse('4.00', currency: 'USD'),
          assetId: noRef,
          recordTime: nowMs + 200,
        );
        final afterRefRows = await db.select(db.records).get();
        final ieNoAcct = aggregateIncomeExpense(
          afterRefRows
              .where(
                (r) =>
                    r.recordId == noAcctRow.recordId ||
                    RecordRelations.parse(r.relInfo).refunds?.originId ==
                        noAcctRow.recordId,
              )
              .map(statEntryOf),
          target: 'CNY',
        );
        expect(ieNoAcct.expense > BigInt.from(4000), isTrue);
        expect(ieNoAcct.income, BigInt.zero);

        final eurTrRow = allRecs1.singleWhere(
          (r) => r.type == RecordType.transfer && r.remark == '欧元定价跨币种转账',
        );
        // €100.00 converted into CNY source account (~¥777.00, NOT ¥100.00!)
        expect(eurTrRow.moneyMinor > BigInt.from(75000), isTrue);
        final eurFeeChild = allRecs1.singleWhere(
          (r) => r.type == RecordType.fee,
        );
        // €2.00 fee converted into CNY source account (~¥15.54, NOT ¥2.00!)
        expect(eurFeeChild.moneyMinor > BigInt.from(1500), isTrue);

        // 2. [P2-07.1]: 3-currency (`1.00 USD` spent on `EUR` card, `CNY` base) 15-col CSV roundtrip exact `bm`!
        final triRates = RateTable(<String, String>{
          'CNY': '1',
          'USD': '0.14265335',
          'EUR': '0.12870013',
        });
        final triAssetMinor = triRates.convert(BigInt.from(100), 'USD', 'EUR');
        final triSnap = billSnapshot(
          source: 'USD',
          sourceMinor: BigInt.from(100),
          account: 'EUR',
          assetMinor: triAssetMinor,
          rates: triRates,
        )!;
        final triId = await ledger.saveRecord(
          commandId: 'mk-tri-fx',
          draft: RecordDraft(
            bookId: defaultBookId,
            type: RecordType.expense,
            money: Money.minor(triSnap.assetNet!, 'EUR'),
            recordTime: DateTime(2026, 9, 5, 8, 0).millisecondsSinceEpoch,
            categoryId: 1,
            assetId: eurCardId,
            remark: '三币种往返守恒',
            extra: RecordExtra()..currency = triSnap,
          ),
        );
        final origTri = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(triId))).getSingle();
        final origTriBm = RecordExtra.parse(
          origTri.extraInfo,
        ).currency!.baseAmount!;

        final exported = await csvSvc.exportCsv(
          bookId: defaultBookId,
          startMs: DateTime(2026, 9, 5, 0, 0).millisecondsSinceEpoch,
          endMs: DateTime(2026, 9, 5, 23, 59).millisecondsSinceEpoch,
        );
        await ledger.deleteRecord(commandId: 'del-tri-orig', recordId: triId);
        final prevTri = await csvSvc.previewImport(
          fileName: 'tri_roundtrip.csv',
          bytes: exported.bytes,
          targetBookId: defaultBookId,
        );
        await csvSvc.commitImport(
          commandId: 'imp-tri-roundtrip',
          preview: prevTri,
          selectedBookId: defaultBookId,
        );
        final reimpTri = (await db.select(db.records).get()).singleWhere(
          (r) => r.remark == '三币种往返守恒',
        );
        expect(
          RecordExtra.parse(reimpTri.extraInfo).currency!.baseAmount,
          origTriBm,
        );

        // 3. [P1-03]: Batch delete of 3rd $1.00 USD refund child re-anchors 4th child to absorb 1-fen tail!
        await currSvc.saveCurrency(
          commandId: 'c-usd-tail',
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '6.6733',
          rateToAnchorOverride: '0.14985015', // $3.00 -> 2002 fen
        );
        final tailOriginId = await ledger.saveRecord(
          commandId: 'mk-tail-3usd',
          draft: RecordDraft(
            bookId: defaultBookId,
            type: RecordType.expense,
            money: Money.parse('3.00', currency: 'USD'),
            recordTime: nowMs + 1000,
            categoryId: 1,
            assetId: usdCardId,
            remark: '三美元锁汇单',
            extra: RecordExtra()
              ..currency = CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(300),
                assetCode: 'USD',
                assetNet: BigInt.from(300),
                baseCode: 'CNY',
                baseAmount: BigInt.from(2002),
              ),
          ),
        );
        final originBm = RecordExtra.parse(
          (await (db.select(
                db.records,
              )..where((t) => t.recordId.equals(tailOriginId))).getSingle())
              .extraInfo,
        ).currency!.baseAmount!;
        final childIds = <String>[];
        for (var i = 0; i < 4; i++) {
          childIds.add(
            await ledger.addRefund(
              commandId: 'mk-tail-ref-$i',
              originId: tailOriginId,
              amount: Money.parse('1.00', currency: 'USD'),
              assetId: usdCardId,
              recordTime: nowMs + 2000 + i * 100,
            ),
          );
        }
        // Delete child #3 (`childIds[2]`, which held the 100% cap tail fen!) via BatchRecordService
        await batchSvc.batchDelete(
          commandId: 'batch-del-child3',
          recordIds: <String>[childIds[2]],
        );
        final reanchoredOrigin = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(tailOriginId))).getSingle();
        final remainingLinks = RecordRelations.parse(
          reanchoredOrigin.relInfo,
        ).refunds!.children;
        expect(remainingLinks, hasLength(3));
        final sumRemainingBm = remainingLinks.fold<BigInt>(
          BigInt.zero,
          (s, c) => s + (c.baseAmount ?? BigInt.zero),
        );
        // Exact 100% base-currency offset (`0` fen residual expense)!
        expect(sumRemainingBm, originBm);

        // 4. [P1-04]: `undoBatch` enforces plan-link delete gate AND preserves `manualSettled` lock on debt!
        await db
            .into(db.importPlatforms)
            .insert(
              ImportPlatformsCompanion.insert(
                id: const Value(777),
                platform: '迁移批次',
                importRecordCount: 2,
                importCategoryCount: 0,
                importTime: nowMs,
              ),
            );
        final pocketId2 = await ledger.createAsset(
          commandId: 'mk-pocket-p104',
          name: '存钱目标袋',
          initial: Money.zero(),
        );
        final savPlanId = await savingsSvc.savePlan(
          commandId: 'mk-sav-p104',
          draft: SavingsPlanDraft(
            name: '锁死存钱计划',
            planType: SavingsPlanType.free,
            cycleType: SavingsCycleType.free,
            startDateMs: nowMs,
            customPlanMoneyMinor: BigInt.from(100000),
            fromAssetId: cnyCardId,
            toAssetId: pocketId2,
            bookId: defaultBookId,
          ),
        );
        await savingsSvc.checkIn(
          commandId: 'chk-sav-p104',
          planId: savPlanId,
          amountMinor: BigInt.from(10000),
          recordDateMs: nowMs,
          fromAssetId: cnyCardId,
          toAssetId: pocketId2,
        );
        final savRecId =
            (await db.select(db.moneySavePlanRecords).get()).single.recordId!;
        await (db.update(db.records)..where((t) => t.recordId.equals(savRecId)))
            .write(const RecordsCompanion(platformId: Value(777)));
        await expectLater(
          () => csvSvc.undoBatch(commandId: 'undo-blocked-sav', batchId: 777),
          throwsA(isA<Failure>()),
        );
        // Untag savings record from batch 777 and attach a debt record on a manually settled debt instead!
        await (db.update(db.records)..where((t) => t.recordId.equals(savRecId)))
            .write(const RecordsCompanion(platformId: Value(noRef)));

        final debtId = await debtSvc.createDebt(
          commandId: 'mk-debt-p104',
          name: '坏账朋友',
          subType: AssetType.debtLend,
          fundingAssetId: cnyCardId,
          principal: Money.parse('800.00'),
          startDate: nowMs,
          bookId: defaultBookId,
        );
        final repayPartId = await debtSvc.recordRepayment(
          commandId: 'col-part-p104',
          debtId: debtId,
          fundingAssetId: cnyCardId,
          principal: Money.parse('200.00'),
          operateDate: nowMs + 1000,
          bookId: defaultBookId,
        );
        await (db.update(db.records)
              ..where((t) => t.recordId.equals(repayPartId)))
            .write(const RecordsCompanion(platformId: Value(777)));
        await debtSvc.settleDebt(
          commandId: 'manual-settle-p104',
          debtId: debtId,
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(debtId))).getSingle()).status,
          AssetStatus.settled,
        );

        await csvSvc.undoBatch(commandId: 'undo-debt-settled', batchId: 777);
        final debtAfterUndo = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(debtId))).getSingle();
        // MUST preserve manual-settled lock (`status == settled, balance == 0`), NEVER reopen!
        expect(debtAfterUndo.status, AssetStatus.settled);
        expect(debtAfterUndo.balanceMinor, BigInt.zero);
      },
    );
  });
}
