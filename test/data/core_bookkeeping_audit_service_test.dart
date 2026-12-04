import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/automation/auto_bill_service.dart';
import 'package:tallyisle/data/automation/mcp_tool_dispatcher.dart';
import 'package:tallyisle/data/automation/ocr_service.dart';
import 'package:tallyisle/data/automation/url_scheme_service.dart';
import 'package:tallyisle/data/automation/widget_snapshot_service.dart';
import 'package:tallyisle/data/budget/budget_service.dart';
import 'package:tallyisle/data/catalog/catalog_queries.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/csv_import/csv_excel_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/debt/debt_service.dart';
import 'package:tallyisle/data/deposit/fixed_deposit_service.dart';
import 'package:tallyisle/data/installment/installment_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/periodic/periodic_service.dart';
import 'package:tallyisle/data/repo/installment_queries.dart';
import 'package:tallyisle/data/repo/search_queries.dart';
import 'package:tallyisle/data/savings/savings_service.dart';
import 'package:tallyisle/data/settings/data_health_service.dart';
import 'package:tallyisle/data/tools/batch_record_service.dart';
import 'package:tallyisle/data/tools/bill_attachment_service.dart';
import 'package:tallyisle/data/tools/category_transfer_service.dart';
import 'package:tallyisle/data/tools/template_remark_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/auto_map_rules.dart';
import 'package:tallyisle/domain/rules/billing_period.dart';
import 'package:tallyisle/domain/rules/budget_rules.dart';
import 'package:tallyisle/domain/rules/csv_excel_codec.dart';
import 'package:tallyisle/domain/rules/csv_excel_rules.dart';
import 'package:tallyisle/domain/rules/currency_rates.dart';
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/domain/rules/mcp_rules.dart';
import 'package:tallyisle/domain/rules/ocr_bill_rules.dart';
import 'package:tallyisle/domain/rules/periodic_records.dart';
import 'package:tallyisle/domain/rules/savings_plan.dart';
import 'package:tallyisle/domain/rules/smart_bill_nlp_rules.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';

Money m(String s, [String code = 'CNY']) => Money.parse(s, currency: code);

Matcher _fails([FailureCode code = FailureCode.validation]) =>
    throwsA(isA<Failure>().having((f) => f.code, 'code', code));

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase db;
  late Directory tempDir;
  late LedgerService ledger;
  late CatalogService catalog;
  late CatalogQueries catQueries;
  late CurrencyService currencies;
  late BatchRecordService batchSvc;
  var seq = 0;
  String cmd() => 'audit-svc-${seq++}';

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    tempDir = await Directory.systemTemp.createTemp('tally_audit_svc_');
    ledger = LedgerService(db);
    catalog = CatalogService(db);
    catQueries = CatalogQueries(db);
    currencies = CurrencyService(db);
    batchSvc = BatchRecordService(db);
  });

  tearDown(() async {
    await db.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<Asset> assetOf(int id) =>
      (db.select(db.assets)..where((t) => t.id.equals(id))).getSingle();

  Future<LedgerRecord?> recordOf(String id) => (db.select(
    db.records,
  )..where((t) => t.recordId.equals(id))).getSingleOrNull();

  Future<(int expCatId, int incCatId)> seedCats([
    int bookId = defaultBookId,
  ]) async {
    final cats = await catQueries.getCategories(bookId);
    return (
      cats.firstWhere((c) => c.type == 0).id,
      cats.firstWhere((c) => c.type == 1).id,
    );
  }

  group('C-01: Account currency immutability when referenced', () {
    test(
      'allows changing currency on unreferenced account, but blocks once referenced by record, savings, or fixed deposit',
      () async {
        await currencies.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        final (expCatId, _) = await seedCats();

        // 1) Unreferenced account can change CNY -> USD -> CNY
        final acc = await ledger.createAsset(
          commandId: cmd(),
          name: '测试卡',
          initial: m('1000.00'),
        );
        expect(await findAssetReferenceReason(db, acc), isNull);
        await ledger.updateAsset(
          commandId: cmd(),
          assetId: acc,
          name: '测试卡',
          currency: 'USD',
          countedInNetWorth: true,
        );
        expect((await assetOf(acc)).currency, 'USD');
        await ledger.updateAsset(
          commandId: cmd(),
          assetId: acc,
          name: '测试卡',
          currency: 'CNY',
          countedInNetWorth: true,
        );

        // 2) Referenced by record -> blocks currency edit
        await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: m('10.00'),
            bookId: defaultBookId,
            recordTime: 1750000000000,
            categoryId: expCatId,
            assetId: acc,
          ),
        );
        expect(await findAssetReferenceReason(db, acc), isNotNull);
        await expectLater(
          ledger.updateAsset(
            commandId: cmd(),
            assetId: acc,
            name: '测试卡',
            currency: 'USD',
            countedInNetWorth: true,
          ),
          _fails(),
        );

        // 3) Referenced only by savings plan -> blocks currency edit
        final saveAcc = await ledger.createAsset(
          commandId: cmd(),
          name: '存钱专户',
          initial: m('0.00'),
        );
        await SavingsService(db).savePlan(
          commandId: cmd(),
          draft: SavingsPlanDraft(
            name: '旅行基金',
            planType: SavingsPlanType.free,
            startDateMs: DateTime(2026, 1, 1).millisecondsSinceEpoch,
            customPlanMoneyMinor: BigInt.from(50000),
            toAssetId: saveAcc,
          ),
        );
        expect(await findAssetReferenceReason(db, saveAcc), isNotNull);
        await expectLater(
          ledger.updateAsset(
            commandId: cmd(),
            assetId: saveAcc,
            name: '存钱专户',
            currency: 'USD',
            countedInNetWorth: true,
          ),
          _fails(),
        );

        // 4) Referenced only by Mode B2 fixed deposit -> blocks currency edit
        final fdAcc = await ledger.createAsset(
          commandId: cmd(),
          name: '定存卡',
          initial: m('5000.00'),
        );
        await FixedDepositService(db).createDeposit(
          commandId: cmd(),
          draft: FixedDepositDraft(
            targetAssetId: fdAcc,
            principal: m('2000.00'),
            annualRate: DecimalValue.parse('2.10'),
            periodUnit: DepositPeriodUnit.year,
            periodCount: 1,
            depositDate: DateTime(2026, 1, 1).millisecondsSinceEpoch,
            updateAssetBalance: false,
          ),
        );
        expect(await findAssetReferenceReason(db, fdAcc), isNotNull);
        await expectLater(
          ledger.updateAsset(
            commandId: cmd(),
            assetId: fdAcc,
            name: '定存卡',
            currency: 'USD',
            countedInNetWorth: true,
          ),
          _fails(),
        );
      },
    );
  });

  group(
    'Blind-Spot 2 & C-03: Plan-linked anti-tampering, advance settlement & FD fee cleanup',
    () {
      test(
        'locks installment, advance child, savings transfer, and FD records against saveRecord/batchEdit/addRefund, blocks half-period installment delete, and resyncs credit_info on whole-period delete',
        () async {
          final (expCatId, _) = await seedCats();
          final cash = await ledger.createAsset(
            commandId: cmd(),
            name: '储蓄卡',
            initial: m('10000.00'),
          );
          final saveTarget = await ledger.createAsset(
            commandId: cmd(),
            name: '小金库',
            initial: m('0.00'),
          );
          final cardId = await db
              .into(db.assets)
              .insert(
                AssetsCompanion.insert(
                  name: '信用卡',
                  type: AssetType.credit,
                  balanceMinor: BigInt.zero,
                  initMoneyMinor: BigInt.from(2000000),
                  creditInfo: Value(
                    (CreditInfo()
                          ..billDay = 10
                          ..repaymentDay = 25)
                        .encode(),
                  ),
                  createDate: 1000,
                ),
              );

          // A) Installment with principal + fee (2 records in period 1)
          final instSvc = InstallmentService(db);
          final instId = await instSvc.createInstallment(
            commandId: cmd(),
            draft: InstallmentDraft(
              name: '笔记本分期',
              catId: expCatId,
              principal: m('3000.00'),
              periods: 3,
              charge: m('30.00'),
              startDateMs: DateTime(2026, 2, 1).millisecondsSinceEpoch,
              assetId: cardId,
              bookId: defaultBookId,
            ),
          );
          final p1Ids = await instSvc.postPeriod(
            commandId: cmd(),
            installmentId: instId,
          );
          expect(p1Ids, hasLength(2));
          final instPrincipalRow = (await recordOf(p1Ids.first))!;

          // Direct edit, batchEdit, addRefund, and half-period single/batch delete MUST fail!
          await expectLater(
            ledger.saveRecord(
              commandId: cmd(),
              recordId: instPrincipalRow.recordId,
              draft: RecordDraft(
                type: RecordType.expense,
                money: m('999.00'),
                bookId: defaultBookId,
                recordTime: instPrincipalRow.recordTime,
                categoryId: expCatId,
                assetId: cardId,
              ),
            ),
            _fails(),
          );
          await expectLater(
            ledger.addRefund(
              commandId: cmd(),
              originId: instPrincipalRow.recordId,
              amount: m('100.00'),
              assetId: cardId,
              recordTime: instPrincipalRow.recordTime + 1000,
            ),
            _fails(),
          );
          await expectLater(
            ledger.deleteRecord(
              commandId: cmd(),
              recordId: instPrincipalRow.recordId,
            ),
            _fails(),
          );
          await expectLater(
            batchSvc.batchDelete(
              commandId: cmd(),
              recordIds: [instPrincipalRow.recordId],
            ),
            _fails(),
          );

          // Deleting BOTH records of period 1 in batchDelete succeeds AND resyncs credit_info.inst!
          await batchSvc.batchDelete(commandId: cmd(), recordIds: p1Ids);
          final cardAfterWholeDel = await assetOf(cardId);
          expect(cardAfterWholeDel.balanceMinor, BigInt.zero);
          expect(
            uncreditedInstallment(cardAfterWholeDel.creditInfo),
            BigInt.from(303000),
          ); // 3000 + 30 = 3030.00 restored!

          // B) Savings check-in transfer record locked against direct edit & batchEdit
          final savSvc = SavingsService(db);
          final planId = await savSvc.savePlan(
            commandId: cmd(),
            draft: SavingsPlanDraft(
              name: '存钱打卡',
              planType: SavingsPlanType.free,
              startDateMs: DateTime(2026, 1, 1).millisecondsSinceEpoch,
              customPlanMoneyMinor: BigInt.from(100000),
              fromAssetId: cash,
              toAssetId: saveTarget,
              bookId: defaultBookId,
            ),
          );
          await savSvc.checkIn(
            commandId: cmd(),
            planId: planId,
            amountMinor: BigInt.from(20000),
            fromAssetId: cash,
            toAssetId: saveTarget,
            recordDateMs: DateTime(2026, 2, 10, 12).millisecondsSinceEpoch,
          );
          final savRecRow =
              (await db.select(db.moneySavePlanRecords).get()).single;
          final savLedgerId = savRecRow.recordId!;
          await expectLater(
            ledger.saveRecord(
              commandId: cmd(),
              recordId: savLedgerId,
              draft: RecordDraft(
                type: RecordType.transfer,
                money: m('50.00'),
                bookId: defaultBookId,
                recordTime: 1750000000000,
                fromAssetId: cash,
                toAssetId: saveTarget,
              ),
            ),
            _fails(),
          );
          await expectLater(
            batchSvc.batchEdit(
              commandId: cmd(),
              recordIds: [savLedgerId],
              patch: BatchEditPatch(excludeBudget: true),
            ),
            _fails(),
          );

          // C) Fixed deposit Mode A transfer with manually attached fee child -> deleteDeposit cleans fee child too!
          final fdSvc = FixedDepositService(db);
          final fdIdx = await fdSvc.createDeposit(
            commandId: cmd(),
            draft: FixedDepositDraft(
              targetAssetId: saveTarget,
              fromAssetId: cash,
              principal: m('1000.00'),
              annualRate: DecimalValue.parse('2.50'),
              periodUnit: DepositPeriodUnit.year,
              periodCount: 1,
              depositDate: DateTime(2026, 2, 15).millisecondsSinceEpoch,
              bookId: defaultBookId,
            ),
          );
          final targetItems = decodeFixedDepositList(
            (await assetOf(saveTarget)).fixedDepositInfo,
          );
          final fdTransferId = targetItems[fdIdx].transferRecordId!;
          await expectLater(
            batchSvc.batchEdit(
              commandId: cmd(),
              recordIds: [fdTransferId],
              patch: BatchEditPatch(excludeBudget: true),
            ),
            _fails(),
          );
          const feeId = 'fd-transfer-fee-child';
          await db
              .into(db.records)
              .insert(
                RecordsCompanion.insert(
                  recordId: feeId,
                  type: RecordType.fee,
                  subType: const Value(RecordDirection.expense),
                  moneyMinor: BigInt.from(500),
                  recordTime: DateTime(2026, 2, 15).millisecondsSinceEpoch + 1,
                  assetId: Value(cash),
                  accountBookId: defaultBookId,
                  relInfo: Value(
                    (RecordRelations()
                          ..transferFee = const TransferFeeLink(
                            feeFromTarget: false,
                            parentId: 'placeholder',
                          ))
                        .encode()!
                        .replaceAll('placeholder', fdTransferId),
                  ),
                  createDate: const Value(1000),
                ),
              );
          await (db.update(db.assets)..where((t) => t.id.equals(cash))).write(
            AssetsCompanion(
              balanceMinor: Value(
                (await assetOf(cash)).balanceMinor - BigInt.from(500),
              ),
            ),
          );
          await fdSvc.deleteDeposit(
            commandId: cmd(),
            assetId: saveTarget,
            index: fdIdx,
          );
          expect(await recordOf(fdTransferId), isNull);
          expect(await recordOf(feeId), isNull);
          // Cash: 10000 - 200 (savings) = 9800.00 (both 1000 FD transfer and 5.00 fee restored!)
          expect((await assetOf(cash)).balanceMinor, BigInt.from(980000));
        },
      );

      test(
        'C-03: partial advance settlement -> final settlement -> deleting early partial child preserves principal; legacy subType normalized; batchDelete reopens advance',
        () async {
          final (expCatId, _) = await seedCats();
          final cash = await ledger.createAsset(
            commandId: cmd(),
            name: '现金',
            initial: m('1000.00'),
          );

          final advId = await ledger.saveRecord(
            commandId: cmd(),
            draft: RecordDraft(
              type: RecordType.advanceExpense,
              money: m('100.00'),
              bookId: defaultBookId,
              recordTime: DateTime(2026, 3, 1, 10).millisecondsSinceEpoch,
              categoryId: expCatId,
              assetId: cash,
            ),
          );
          await (db.update(
            db.records,
          )..where((t) => t.recordId.equals(advId))).write(
            const RecordsCompanion(subType: Value(RecordDirection.expense)),
          );

          // Step 1: Partial settle 30.00 (finish: false) -> remaining origin moneyMinor becomes 70.00
          final partialChildId = await ledger.settleAdvance(
            commandId: cmd(),
            originId: advId,
            amount: m('30.00'),
            assetId: cash,
            recordTime: DateTime(2026, 3, 2, 10).millisecondsSinceEpoch,
            finish: false,
          );
          expect((await recordOf(advId))!.moneyMinor, BigInt.from(7000));

          await expectLater(
            ledger.saveRecord(
              commandId: cmd(),
              recordId: advId,
              draft: RecordDraft(
                type: RecordType.advanceExpense,
                money: m('50.00'),
                bookId: defaultBookId,
                recordTime: DateTime(2026, 3, 1, 10).millisecondsSinceEpoch,
                categoryId: expCatId,
                assetId: cash,
              ),
            ),
            _fails(),
          );

          // Step 2: Final settle remaining 70.00 with actual 65.00 (finish: true)
          final finalChildId = await ledger.settleAdvance(
            commandId: cmd(),
            originId: advId,
            amount: m('65.00'),
            assetId: cash,
            recordTime: DateTime(2026, 3, 3, 10).millisecondsSinceEpoch,
            finish: true,
          );
          final settledOrigin = (await recordOf(advId))!;
          expect(settledOrigin.subType, RecordDirection.none);
          expect(RecordExtra.parse(settledOrigin.extraInfo).advance, isNotNull);

          final finalChild = (await recordOf(finalChildId))!;
          final finalChildAdv = RecordExtra.parse(
            finalChild.extraInfo,
          ).advance!;
          expect(finalChildAdv.partialInclude, isFalse);
          expect(finalChildAdv.advanceDiffMoney, BigInt.from(-500));
          expect(
            RecordExtra.parse(finalChild.extraInfo).raw['adbi_origin_id'],
            advId,
          );

          // Step 3 (C-03.1): Delete EARLY partial child FIRST while origin is already finished!
          await ledger.deleteRecord(commandId: cmd(), recordId: partialChildId);
          final afterDelPartial = (await recordOf(advId))!;
          expect(RecordExtra.parse(afterDelPartial.extraInfo).advance, isNull);
          expect(afterDelPartial.moneyMinor, BigInt.from(3000));

          // Re-finish the remaining 30.00, then verify batchDelete on final child reopens origin!
          final reFinalId = await ledger.settleAdvance(
            commandId: cmd(),
            originId: advId,
            amount: m('30.00'),
            assetId: cash,
            recordTime: DateTime(2026, 3, 4, 10).millisecondsSinceEpoch,
            finish: true,
          );
          expect(
            RecordExtra.parse((await recordOf(advId))!.extraInfo).advance,
            isNotNull,
          );
          await batchSvc.batchDelete(commandId: cmd(), recordIds: [reFinalId]);
          final reopenedByBatch = (await recordOf(advId))!;
          expect(RecordExtra.parse(reopenedByBatch.extraInfo).advance, isNull);
          expect(reopenedByBatch.moneyMinor, BigInt.from(3000));
        },
      );
    },
  );

  group(
    'Blind-Spot 3: Non-keypad FX / active-account / book-visibility / cap alignment',
    () {
      test(
        'rejects missing/<=0 FX rates, <=0 cross-currency rounding, hidden/settled/other-book accounts across Template, URL Scheme, AutoBill, OCR, MCP, and honors enable==false positive rates',
        () async {
          final (expCatId, _) = await seedCats();
          final book2 = await catalog.createBook(commandId: cmd(), name: '副账本');
          final (book2ExpCatId, _) = await seedCats(book2);

          final cnyCash = await ledger.createAsset(
            commandId: cmd(),
            name: '人民币钱包',
            initial: m('5000.00'),
          );
          // Bind cnyCash ONLY to book2 -> invisible in defaultBookId!
          await db
              .into(db.assetBooks)
              .insert(
                AssetBooksCompanion.insert(assetId: cnyCash, bookId: book2),
              );
          final book1Cash = await ledger.createAsset(
            commandId: cmd(),
            name: '主账本卡',
            initial: m('5000.00'),
          );

          final usdCard = await ledger.createAsset(
            commandId: cmd(),
            name: '美金卡',
            initial: m('500.00', 'USD'),
            currency: 'USD',
          );

          // 1) LedgerService rejects booking on USD account without USD rate
          await expectLater(
            ledger.saveRecord(
              commandId: cmd(),
              draft: RecordDraft(
                type: RecordType.expense,
                money: m('10.00'),
                bookId: defaultBookId,
                recordTime: 1750000000000,
                categoryId: expCatId,
                assetId: usdCard,
              ),
            ),
            _fails(),
          );

          // 2) LedgerService & URL Scheme reject cnyCash in defaultBookId / missing USD rate
          await expectLater(
            ledger.saveRecord(
              commandId: cmd(),
              draft: RecordDraft(
                type: RecordType.expense,
                money: m('10.00'),
                bookId: defaultBookId,
                recordTime: 1750000000000,
                categoryId: expCatId,
                assetId: cnyCash,
              ),
            ),
            _fails(),
          );
          final urlSvc = UrlSchemeService(db);
          await expectLater(
            urlSvc.executeUri(
              'tallyisle://addbill?type=expense&amount=10.00&cat=餐饮&asset=美金卡',
              commandId: cmd(),
            ),
            _fails(),
          );

          // 3) OCR rejects USD account without rate
          final ocrSvc = OcrService(db);
          await expectLater(
            ocrSvc.confirmCandidates(
              commandId: cmd(),
              bookId: defaultBookId,
              candidates: [
                OcrBillCandidate(
                  index: 0,
                  type: RecordType.expense,
                  money: m('12.00'),
                  recordTimeMs: 1750000000000,
                  merchant: '便利店',
                  remark: '海外小票',
                  categoryId: expCatId,
                  assetId: usdCard,
                ),
              ],
            ),
            _fails(),
          );

          // 4) Configure JPY=0.05 & USD=7.20 (with enable=false to verify historical disabled-currency usability!)
          await currencies.saveCurrency(
            commandId: cmd(),
            code: 'USD',
            name: '美元',
            symbol: r'$',
            price: '7.20',
          );
          await (db.update(db.currencies)..where((t) => t.code.equals('USD')))
              .write(const CurrenciesCompanion(enable: Value(false)));
          await currencies.saveCurrency(
            commandId: cmd(),
            code: 'JPY',
            name: '日元',
            symbol: '¥',
            price: '0.05',
          );

          // Periodic catch-up on `enable == false` USD currency with positive rate SUCCEEDS!
          final perSvc = PeriodicService(db);
          final pId = await perSvc.savePeriod(
            commandId: cmd(),
            draft: PeriodicDraft(
              recordType: RecordType.expense,
              money: m('10.00'),
              bookId: defaultBookId,
              categoryId: expCatId,
              assetId: usdCard,
              periodType: PeriodType.daily,
              frequency: 1,
              periodStartDate: const CalendarDate(2020, 1, 1).startOfDayMs,
              periodEndDate: 1,
            ),
          );
          final cuRes = await perSvc.runCatchUp(
            nowMs: DateTime(2026, 6, 1, 10).millisecondsSinceEpoch,
          );
          expect(cuRes.generatedCount, 1);
          expect(cuRes.endedRuleIds, [pId]);

          // Cross-currency tiny amount rounding to 0.00 (0.01 JPY -> 0.00 USD) rejected by Template!
          final tplSvc = TemplateRemarkService(db);
          final tinyTplId = await tplSvc.saveTemplate(
            commandId: cmd(),
            draft: TemplateDraft(
              type: RecordType.expense,
              money: m('0.01'),
              sourceCurrency: 'JPY',
              bookId: defaultBookId,
              categoryId: expCatId,
              assetId: usdCard,
              autoSave: true,
            ),
          );
          await expectLater(
            tplSvc.applyTemplateInstant(
              commandId: cmd(),
              templateId: tinyTplId,
            ),
            _fails(),
          );

          // AutoBill: explicit CNY text `¥36.00` matched onto `usdCard` converts ¥36.00 -> $5.00 USD,
          // and undoAutoConfirmedRecord restores gross in source currency!
          final autoBridge = InMemoryAutoBillBridge();
          final autoSvc = AutoBillService(db, bridge: autoBridge);
          await autoSvc.saveSettings(
            commandId: cmd(),
            settings: const AutoBillSettings(autoConfirmMatchedRules: true),
          );
          await autoSvc.saveRule(
            commandId: cmd(),
            key: '星巴克',
            info: AutoMapInfo(
              bookId: defaultBookId,
              mapCategoryId: expCatId,
              mapAssetId: usdCard,
              allowAutoConfirm: true,
            ),
          );
          final autoOutcome = await autoSvc.ingestPaymentTextWithOutcome(
            commandId: cmd(),
            rawText: '微信支付 星巴克 付款 ¥36.00',
            capturedAtMs: DateTime(2026, 6, 2, 9).millisecondsSinceEpoch,
            dispatchPrompt: false,
          );
          expect(autoOutcome.recordId, isNotNull);
          final autoRec = (await recordOf(autoOutcome.recordId!))!;
          expect(autoRec.moneyMinor, BigInt.from(500));
          final autoSnap = RecordExtra.parse(autoRec.extraInfo).currency!;
          expect(autoSnap.sourceCode, 'CNY');
          expect(autoSnap.sourceGross, BigInt.from(3600));
          expect(autoSnap.assetCode, 'USD');
          expect(autoSnap.assetNet, BigInt.from(500));

          final restoredDraftId = await autoSvc.undoAutoConfirmedRecord(
            commandId: cmd(),
            recordId: autoRec.recordId,
          );
          final drafts = await autoSvc.watchDrafts().first;
          final restored = drafts.singleWhere((d) => d.id == restoredDraftId);
          expect(restored.money.storageMinor, BigInt.from(3600));

          // MCP `create_record_draft` aligns net amount + discount so confirming draft books net 85.00!
          final mcp = McpToolDispatcher(db);
          final mcpDraftRes = await mcp.dispatchDecoded({
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'tools/call',
            'params': {
              'name': 'create_record_draft',
              'arguments': {
                'type': 'expense',
                'amount': '85.00',
                'discount': '15.00',
                'book': '$book2',
                'category': '$book2ExpCatId',
                'asset': '$cnyCash',
                'remark': 'MCP优惠草稿',
              },
            },
          }, permissionTier: McpPermissionTier.fullAccess);
          final mcpText =
              (((mcpDraftRes!['result'] as Map)['content'] as List).first
                      as Map)['text']
                  as String;
          final createdDraftId =
              (jsonDecode(mcpText) as Map)['draft_id'] as int;
          final confirmedFromMcp = await autoSvc.confirmDraft(
            commandId: cmd(),
            draftId: createdDraftId,
          );
          final confirmedRow = (await recordOf(confirmedFromMcp))!;
          expect(confirmedRow.moneyMinor, BigInt.from(8500));
          expect(confirmedRow.discountMinor, BigInt.from(1500));

          // Hidden account rejected by MCP `create_record`
          await ledger.setAssetStatus(
            commandId: cmd(),
            assetId: book1Cash,
            status: AssetStatus.hidden,
          );
          final mcpHiddenRes = await mcp.dispatchDecoded({
            'jsonrpc': '2.0',
            'id': 2,
            'method': 'tools/call',
            'params': {
              'name': 'create_record',
              'arguments': {
                'type': 'expense',
                'amount': '20.00',
                'category': '$expCatId',
                'asset': '$book1Cash',
              },
            },
          }, permissionTier: McpPermissionTier.fullAccess);
          final isMcpError =
              mcpHiddenRes!['error'] != null ||
              ((mcpHiddenRes['result'] as Map?)?['isError'] == true);
          expect(isMcpError, isTrue);
        },
      );
    },
  );

  group(
    'C-04, C-06, P-04..P-08, P-10, P-11: Catalog, Budgets, Search, Reimburse, CSV & Health',
    () {
      test(
        'C-04 & P-07: migrated type=3 reimbursable (from_asset_id == -1, asset_id != -1) conserves balance on edit/reimburse/batchEdit, and addReimbursementsBatch is atomic',
        () async {
          final (expCatId, _) = await seedCats();
          final cardA = await ledger.createAsset(
            commandId: cmd(),
            name: '垫付卡A',
            initial: m('1000.00'),
          );
          final cardB = await ledger.createAsset(
            commandId: cmd(),
            name: '垫付卡B',
            initial: m('1000.00'),
          );

          const migId = 'legacy-mig-reimb-100';
          await db
              .into(db.records)
              .insert(
                RecordsCompanion.insert(
                  recordId: migId,
                  type: RecordType.reimbursable,
                  moneyMinor: BigInt.from(10000),
                  recordTime: DateTime(2026, 4, 1, 10).millisecondsSinceEpoch,
                  recordCatId: Value(expCatId),
                  assetId: Value(cardA),
                  fromAssetId: const Value(noRef),
                  accountBookId: defaultBookId,
                  createDate: const Value(1000),
                ),
              );
          await (db.update(db.assets)..where((t) => t.id.equals(cardA))).write(
            AssetsCompanion(balanceMinor: Value(BigInt.from(90000))),
          );

          final healthBefore = await DataHealthService(db).checkHealth();
          expect(healthBefore.isHealthy, isTrue);

          await batchSvc.batchEdit(
            commandId: cmd(),
            recordIds: const [migId],
            patch: BatchEditPatch(targetAssetId: cardB),
          );
          expect((await assetOf(cardA)).balanceMinor, BigInt.from(100000));
          expect((await assetOf(cardB)).balanceMinor, BigInt.from(90000));
          final movedRow = (await recordOf(migId))!;
          expect(movedRow.fromAssetId, cardB);
          expect(movedRow.assetId, noRef);

          // P-07: addReimbursementsBatch rolls back ALL items if the 2nd item is invalid
          await expectLater(
            ledger.addReimbursementsBatch(
              commandId: cmd(),
              items: [
                (originId: migId, amount: m('100.00')),
                (originId: 'non-existent-origin', amount: m('50.00')),
              ],
              assetId: cardA,
              recordTime: DateTime(2026, 4, 5, 10).millisecondsSinceEpoch,
            ),
            throwsA(isA<Failure>()),
          );
          expect((await assetOf(cardA)).balanceMinor, BigInt.from(100000));
          expect(
            RecordRelations.parse(
              (await recordOf(migId))!.relInfo,
            ).reimbursements,
            isNull,
          );

          final receiptIds = await ledger.addReimbursementsBatch(
            commandId: cmd(),
            items: [(originId: migId, amount: m('100.00'))],
            assetId: cardA,
            recordTime: DateTime(2026, 4, 5, 10).millisecondsSinceEpoch,
          );
          expect(receiptIds, hasLength(1));
          expect((await assetOf(cardA)).balanceMinor, BigInt.from(110000));
        },
      );

      test(
        'C-06: clearing transfer fee cleans fee tag_record, deleteTag cleans installment/periodic/template tags, and parent==1 tag groups are rejected',
        () async {
          final (expCatId, _) = await seedCats();
          final a1 = await ledger.createAsset(
            commandId: cmd(),
            name: '卡1',
            initial: m('1000.00'),
          );
          final a2 = await ledger.createAsset(
            commandId: cmd(),
            name: '卡2',
            initial: m('1000.00'),
          );
          final grpId = await catalog.createTag(
            commandId: cmd(),
            name: '标签组',
            isGroup: true,
          );
          final leafTag = await catalog.createTag(
            commandId: cmd(),
            name: '差旅',
            parentTagId: grpId,
          );

          await expectLater(
            ledger.saveRecord(
              commandId: cmd(),
              draft: RecordDraft(
                type: RecordType.expense,
                money: m('10.00'),
                bookId: defaultBookId,
                recordTime: 1750000000000,
                categoryId: expCatId,
                assetId: a1,
                tagIds: [grpId],
              ),
            ),
            _fails(),
          );

          final trId = await ledger.saveRecord(
            commandId: cmd(),
            draft: RecordDraft(
              type: RecordType.transfer,
              money: m('100.00'),
              fee: m('2.00'),
              bookId: defaultBookId,
              recordTime: 1750000000000,
              fromAssetId: a1,
              toAssetId: a2,
              tagIds: [leafTag],
            ),
          );
          expect(await db.select(db.tagRecords).get(), hasLength(2));
          await ledger.saveRecord(
            commandId: cmd(),
            recordId: trId,
            draft: RecordDraft(
              type: RecordType.transfer,
              money: m('100.00'),
              bookId: defaultBookId,
              recordTime: 1750000000000,
              fromAssetId: a1,
              toAssetId: a2,
              tagIds: [leafTag],
            ),
          );
          final remainingTr = await db.select(db.tagRecords).get();
          expect(remainingTr, hasLength(1));
          expect(remainingTr.single.recordId, trId);
          expect((await DataHealthService(db).checkHealth()).isHealthy, isTrue);

          final instId = await InstallmentService(db).createInstallment(
            commandId: cmd(),
            draft: InstallmentDraft(
              name: '带标分期',
              catId: expCatId,
              principal: m('200.00'),
              periods: 2,
              charge: Money.zero(),
              startDateMs: DateTime(2026, 5, 1).millisecondsSinceEpoch,
              assetId: a1,
              bookId: defaultBookId,
              tagIds: [leafTag],
            ),
          );
          final perId = await PeriodicService(db).savePeriod(
            commandId: cmd(),
            draft: PeriodicDraft(
              recordType: RecordType.expense,
              money: m('20.00'),
              bookId: defaultBookId,
              categoryId: expCatId,
              assetId: a1,
              periodType: PeriodType.monthly,
              periodTypeDates: const ['1'],
              frequency: 1,
              periodStartDate: const CalendarDate(2026, 5, 1).startOfDayMs,
              periodEndDate: periodEndNever,
              tagIds: [leafTag],
            ),
          );
          final tplId = await TemplateRemarkService(db).saveTemplate(
            commandId: cmd(),
            draft: TemplateDraft(
              type: RecordType.expense,
              money: m('15.00'),
              bookId: defaultBookId,
              categoryId: expCatId,
              assetId: a1,
              tagIds: [leafTag],
            ),
          );

          await catalog.deleteTag(commandId: cmd(), tagId: leafTag);
          final instAfter = await (db.select(
            db.installments,
          )..where((t) => t.id.equals(instId))).getSingle();
          final perAfter = await (db.select(
            db.recordPeriods,
          )..where((t) => t.id.equals(perId))).getSingle();
          final tplAfter = await (db.select(
            db.recordTemplates,
          )..where((t) => t.id.equals(tplId))).getSingle();
          expect(instAfter.tags ?? '', isEmpty);
          expect(perAfter.tags ?? '', isEmpty);
          expect(tplAfter.tags ?? '', isEmpty);
        },
      );

      test(
        'P-04, P-05, P-06, P-08, P-10, P-11: book/category deletion guards, savings autoPlan & cursor, FX installment totals, search subcats & FX abs filter, budget R7/carryover/widget, FX adjustBalance & CSV midnight fee',
        () async {
          await currencies.saveCurrency(
            commandId: cmd(),
            code: 'USD',
            name: '美元',
            symbol: r'$',
            price: '7.20',
          );
          final book2 = await catalog.createBook(
            commandId: cmd(),
            name: '专项账本',
          );
          final cats2 = await catQueries.getCategories(book2);
          final parentCat = cats2.firstWhere(
            (c) => c.type == 0 && c.name == '餐饮',
          );
          final targetCat = cats2.firstWhere(
            (c) => c.type == 0 && c.name == '购物',
          );
          final subCatId = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: book2,
            name: '外卖',
            type: 0,
            parentCatId: parentCat.id,
          );

          final cnyAcc = await ledger.createAsset(
            commandId: cmd(),
            name: '主卡',
            initial: m('5000.00'),
          );
          final targetSavAcc = await ledger.createAsset(
            commandId: cmd(),
            name: '定投目标卡',
            initial: m('0.00'),
          );
          final usdAcc = await ledger.createAsset(
            commandId: cmd(),
            name: '美元卡',
            initial: m('1000.00', 'USD'),
            currency: 'USD',
          );

          // P-10: Budget R7 uses max(parent=1000, child=400) = 1000 (NOT 1400!),
          // and ensureAutoCarryoverIfNeeded preserves totalBudget.extraInfo.base!
          final budgetSvc = BudgetService(db);
          await budgetSvc.upsertCategoryBudget(
            commandId: cmd(),
            bookId: book2,
            section: '2026-4',
            categoryId: parentCat.id,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: BigInt.from(100000),
            autoCopy: true,
            forward: true,
          );
          await budgetSvc.upsertCategoryBudget(
            commandId: cmd(),
            bookId: book2,
            section: '2026-4',
            categoryId: subCatId,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: BigInt.from(40000),
          );
          final incCat2 = cats2.firstWhere((c) => c.type == 1);
          await expectLater(
            budgetSvc.upsertCategoryBudget(
              commandId: cmd(),
              bookId: book2,
              section: '2026-4',
              categoryId: incCat2.id,
              budgetType: BudgetTypeCode.expenseCategory,
              amountMinor: BigInt.from(10000),
            ),
            _fails(),
          );

          final aprTotal =
              await (db.select(db.budgets)..where(
                    (t) =>
                        t.bookId.equals(book2) &
                        t.section.equals('2026-4') &
                        t.budgetType.equals(BudgetTypeCode.total),
                  ))
                  .getSingle();
          expect(aprTotal.amountMinor, BigInt.from(100000));
          await budgetSvc.upsertTotalBudget(
            commandId: cmd(),
            bookId: book2,
            section: '2026-4',
            amountMinor: BigInt.from(100000),
            autoCopy: true,
            forward: false,
          );

          await budgetSvc.ensureAutoCarryoverIfNeeded(
            commandId: cmd(),
            bookId: book2,
            mode: BudgetMode.monthly,
            currentPeriod: BillingPeriod.containing(
              DateTime(2026, 5, 2, 10),
              1,
            ),
            startDay: 1,
          );
          final mayTotal =
              await (db.select(db.budgets)..where(
                    (t) =>
                        t.bookId.equals(book2) &
                        t.section.equals('2026-5') &
                        t.budgetType.equals(BudgetTypeCode.total),
                  ))
                  .getSingle();
          expect(mayTotal.amountMinor, BigInt.from(200000));
          expect(
            BudgetExtra.fromJson(
              mayTotal.extraInfo,
              fallbackAmountMinor: BigInt.zero,
            ).baseMinor,
            BigInt.from(100000),
          );

          // WidgetSnapshotService respects yearly budget mode!
          await budgetSvc.setBudgetMode(
            commandId: cmd(),
            bookId: book2,
            mode: BudgetMode.yearly,
          );
          await budgetSvc.upsertTotalBudget(
            commandId: cmd(),
            bookId: book2,
            section: '2026',
            amountMinor: BigInt.from(1200000),
          );
          await catalog.setCurrentBook(commandId: cmd(), bookId: book2);
          final snap = await WidgetSnapshotService(
            db,
          ).computeCurrentSnapshot(now: DateTime(2026, 5, 10, 12));
          expect(snap.budgetRemainingMinor, BigInt.from(1200000));

          // P-04.2: deleteCategory migrates remark & auto_map and merges budgets without parent+child inflation
          await TemplateRemarkService(db).createRemark(
            commandId: cmd(),
            content: '少辣加醋',
            recordCatId: parentCat.id,
          );
          await AutoBillService(db, bridge: InMemoryAutoBillBridge()).saveRule(
            commandId: cmd(),
            key: '美团外卖',
            info: AutoMapInfo(bookId: book2, mapCategoryId: parentCat.id),
          );
          await catalog.deleteCategory(
            commandId: cmd(),
            categoryId: parentCat.id,
            targetCategoryId: targetCat.id,
          );
          final migratedRemarks = await TemplateRemarkService(
            db,
          ).getRemarksForCategory(targetCat.id);
          expect(migratedRemarks.any((r) => r.content == '少辣加醋'), isTrue);
          final rulesAfterCatDel = await AutoBillService(
            db,
            bridge: InMemoryAutoBillBridge(),
          ).listRules();
          expect(rulesAfterCatDel.single.info.mapCategoryId, targetCat.id);
          final aprTargetBudget =
              await (db.select(db.budgets)..where(
                    (t) =>
                        t.bookId.equals(book2) &
                        t.section.equals('2026-4') &
                        t.recordCatId.equals(targetCat.id),
                  ))
                  .getSingle();
          expect(aprTargetBudget.amountMinor, BigInt.from(100000));

          // P-04.1: deleteBook blocks when an installment references book2, then cleans budgets/prefs once removed
          final book2Inst = await InstallmentService(db).createInstallment(
            commandId: cmd(),
            draft: InstallmentDraft(
              name: '副账本分期',
              catId: targetCat.id,
              principal: m('200.00'),
              periods: 2,
              charge: Money.zero(),
              startDateMs: DateTime(2026, 6, 1).millisecondsSinceEpoch,
              assetId: cnyAcc,
              bookId: book2,
            ),
          );
          await expectLater(
            catalog.deleteBook(commandId: cmd(), bookId: book2),
            _fails(),
          );
          await InstallmentService(
            db,
          ).deleteInstallment(commandId: cmd(), installmentId: book2Inst);
          await catalog.deleteBook(commandId: cmd(), bookId: book2);
          expect(
            await (db.select(
              db.budgets,
            )..where((t) => t.bookId.equals(book2))).get(),
            isEmpty,
          );

          // P-05: Savings cancelDeposit preserves autoPlan == true, and savePlan edit preserves cursor
          final savSvc = SavingsService(db);
          final savId = await savSvc.savePlan(
            commandId: cmd(),
            draft: SavingsPlanDraft(
              name: '每周定投',
              planType: SavingsPlanType.fixed,
              cycleType: SavingsCycleType.weekly,
              startDateMs: DateTime(2026, 1, 1).millisecondsSinceEpoch,
              endDateMs: DateTime(2026, 3, 1).millisecondsSinceEpoch,
              startMoneyMinor: BigInt.from(10000),
              autoPlan: true,
              fromAssetId: cnyAcc,
              toAssetId: targetSavAcc,
              bookId: defaultBookId,
            ),
          );
          await savSvc.checkIn(
            commandId: cmd(),
            planId: savId,
            amountMinor: BigInt.from(10000),
            fromAssetId: cnyAcc,
            toAssetId: targetSavAcc,
            recordDateMs: DateTime(2026, 1, 1, 10).millisecondsSinceEpoch,
          );
          final depRow = (await (db.select(
            db.moneySavePlanRecords,
          )..where((t) => t.planId.equals(savId))).get()).single;
          await savSvc.cancelDeposit(commandId: cmd(), planRecordId: depRow.id);
          final afterCancel = await (db.select(
            db.moneySavePlans,
          )..where((t) => t.id.equals(savId))).getSingle();
          expect(afterCancel.autoPlan, isTrue);

          final feb1Ms = const CalendarDate(2026, 2, 1).startOfDayMs;
          await (db.update(db.moneySavePlans)..where((t) => t.id.equals(savId)))
              .write(MoneySavePlansCompanion(nextSaveDate: Value(feb1Ms)));
          await savSvc.savePlan(
            commandId: cmd(),
            planId: savId,
            draft: SavingsPlanDraft(
              name: '每周定投-改名',
              planType: SavingsPlanType.fixed,
              cycleType: SavingsCycleType.weekly,
              startDateMs: DateTime(2026, 1, 1).millisecondsSinceEpoch,
              endDateMs: DateTime(2026, 3, 1).millisecondsSinceEpoch,
              startMoneyMinor: BigInt.from(10000),
              autoPlan: true,
              fromAssetId: cnyAcc,
              toAssetId: targetSavAcc,
              bookId: defaultBookId,
            ),
          );
          final afterEdit = await (db.select(
            db.moneySavePlans,
          )..where((t) => t.id.equals(savId))).getSingle();
          expect(afterEdit.nextSaveDate >= feb1Ms, isTrue);

          // P-06: Foreign installment summary converts $100 USD -> ¥720 CNY in InstallmentTabTotals
          await InstallmentService(db).createInstallment(
            commandId: cmd(),
            draft: InstallmentDraft(
              name: '美元分期',
              catId: (await seedCats()).$1,
              principal: m('100.00'),
              periods: 2,
              charge: Money.zero(),
              startDateMs: DateTime(2026, 6, 1).millisecondsSinceEpoch,
              assetId: usdAcc,
              bookId: defaultBookId,
            ),
          );
          final activeInstItems = await InstallmentQueries(
            db,
          ).watchActiveInstallments(bookId: defaultBookId).first;
          final currRows = await db.select(db.currencies).get();
          final tabTotals = InstallmentTabTotals.fromItems(
            activeInstItems,
            assetCurrenciesById: {usdAcc: 'USD'},
            rates: RateTable.usable([
              for (final c in currRows)
                (code: c.code, rateToAnchor: c.rateToAnchor),
            ]),
          );
          expect(tabTotals.totalPrincipalMinor, BigInt.from(72000));

          // P-08 & P-11.2: Foreign adjustBalance writes curr snapshot; SearchQueries expands subcategories & converts FX / abs amount
          final (b1ParentCat, _) = await seedCats();
          final b1SubCat = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: defaultBookId,
            name: '咖啡子项',
            type: 0,
            parentCatId: b1ParentCat,
          );
          final subRecId = await ledger.saveRecord(
            commandId: cmd(),
            draft: RecordDraft(
              type: RecordType.expense,
              money: m('10.00'),
              bookId: defaultBookId,
              recordTime: DateTime(2026, 6, 5, 10).millisecondsSinceEpoch,
              categoryId: b1SubCat,
              assetId: usdAcc,
              remark: '精品手冲',
            ),
          );
          final adjId = await ledger.adjustBalance(
            commandId: cmd(),
            assetId: usdAcc,
            target: m('1050.00', 'USD'),
            bookId: defaultBookId,
            recordTime: DateTime(2026, 6, 6, 10).millisecondsSinceEpoch,
          );
          final adjSnap = RecordExtra.parse(
            (await recordOf(adjId!))!.extraInfo,
          ).currency;
          expect(adjSnap, isNotNull);
          expect(adjSnap!.baseAmount, BigInt.from(43200));

          await ledger.adjustBalance(
            commandId: cmd(),
            assetId: cnyAcc,
            target: m('4800.00'),
            bookId: defaultBookId,
            recordTime: DateTime(2026, 6, 6, 11).millisecondsSinceEpoch,
          );
          final sq = SearchQueries(db);
          final subSearch = await sq.searchRecords(
            SearchFilter(bookId: defaultBookId, categoryIds: {b1ParentCat}),
          );
          expect(subSearch.map((r) => r.recordId), contains(subRecId));

          final amtSearch = await sq.searchRecords(
            SearchFilter(
              bookId: defaultBookId,
              minMoneyMinor: BigInt.from(6000),
              maxMoneyMinor: BigInt.from(8000),
            ),
          );
          expect(amtSearch.map((r) => r.recordId).toList(), [subRecId]);

          // P-11.3: CSV transfer with fee at 23:59:59.999 shifts parent by -1ms so fee stays on same calendar day!
          final csvSvc = CsvExcelService(db);
          final csvBytes = encodeCsvBytes([
            csvExportHeader15,
            [
              '2026-06-30 23:59:59',
              '转账',
              '日常账本',
              '',
              '',
              '100.00',
              'CNY',
              '主卡',
              '定投目标卡',
              '月末压线转账',
              '',
              '1.00',
              '',
              '否',
              '否',
            ],
          ]);
          final preview = await csvSvc.previewImport(
            fileName: 'midnight.csv',
            bytes: csvBytes,
            targetBookId: defaultBookId,
          );
          final midnightEndMs = DateTime(
            2026,
            6,
            30,
            23,
            59,
            59,
            999,
          ).millisecondsSinceEpoch;
          final origRow = preview.validRows.single;
          final adjustedPreview = CsvImportPreview(
            fileName: preview.fileName,
            possibleDuplicateCount: 0,
            analysis: SpreadsheetImportAnalysis(
              platformName: preview.analysis.platformName,
              hasBookColumn: preview.analysis.hasBookColumn,
              hasCurrencyColumn: preview.analysis.hasCurrencyColumn,
              validRows: [
                ValidImportRow(
                  sheetNo: origRow.sheetNo,
                  rowNo: origRow.rowNo,
                  recordTime: midnightEndMs,
                  type: origRow.type,
                  subType: origRow.subType,
                  moneyMinor: origRow.moneyMinor,
                  parentCategoryName: origRow.parentCategoryName,
                  subCategoryName: origRow.subCategoryName,
                  assetName: origRow.assetName,
                  toAssetName: origRow.toAssetName,
                  resolvedFromAssetId: origRow.resolvedFromAssetId,
                  resolvedToAssetId: origRow.resolvedToAssetId,
                  bookName: origRow.bookName,
                  currencyCode: origRow.currencyCode,
                  remark: origRow.remark,
                  feeMinor: origRow.feeMinor,
                ),
              ],
              failRows: preview.failRows,
              emptyRowCount: preview.emptyRowCount,
              unknownAssets: preview.unknownAssets,
              lockedDateFormats: preview.analysis.lockedDateFormats,
              textEncoding: preview.analysis.textEncoding,
              defaultAutoCreateAccounts:
                  preview.analysis.defaultAutoCreateAccounts,
            ),
          );
          final committed = await csvSvc.commitImport(
            commandId: cmd(),
            preview: adjustedPreview,
            selectedBookId: defaultBookId,
          );
          final batchRows = await (db.select(
            db.records,
          )..where((t) => t.platformId.equals(committed.batchId))).get();
          expect(batchRows, hasLength(2));
          final trParent = batchRows.firstWhere(
            (r) => r.type == RecordType.transfer,
          );
          final trFee = batchRows.firstWhere((r) => r.type == RecordType.fee);
          expect(trParent.recordTime, midnightEndMs - 1);
          expect(trFee.recordTime, midnightEndMs);
          expect(
            DateTime.fromMillisecondsSinceEpoch(trFee.recordTime).month,
            6,
          );

          // Orphan attachment repair in DataHealthService
          final attDir = Directory(p.join(tempDir.path, 'attachments'));
          await attDir.create(recursive: true);
          File(
            p.join(attDir.path, 'stale_orphan.png'),
          ).writeAsBytesSync([1, 2, 3]);
          final attSvc = BillAttachmentService(
            db,
            attachmentsDirectoryProvider: () async => attDir,
          );
          final dhSvc = DataHealthService(db, attachmentService: attSvc);
          final dhReport = await dhSvc.checkHealth();
          expect(dhReport.orphanAttachmentRepairs, ['stale_orphan.png']);
          final repaired = await dhSvc.repairDataHealth(commandId: cmd());
          expect(repaired.removedOrphanAttachmentCount, 1);
          expect(
            File(p.join(attDir.path, 'stale_orphan.png')).existsSync(),
            isFalse,
          );
        },
      );

      test(
        'Reviewer regression: Savings autoBeforeArchive unarchive + book visibility, legacy advance out-of-order & simultaneous FX batchDelete/CSV undoBatch, AutoBill USD undo, DebtService strict FX',
        () async {
          final (expCatId, incCatId) = await seedCats();
          await currencies.saveCurrency(
            commandId: cmd(),
            code: 'USD',
            name: '美元',
            symbol: r'$',
            price: '7.20',
          );
          await currencies.saveCurrency(
            commandId: cmd(),
            code: 'JPY',
            name: '日元',
            symbol: '¥',
            price: '0.05',
          );

          final cnyAcc = await ledger.createAsset(
            commandId: cmd(),
            name: '人民币主卡',
            initial: m('10000.00'),
          );
          final cnyTarget = await ledger.createAsset(
            commandId: cmd(),
            name: '存钱目标卡',
            initial: m('0.00'),
          );
          final usdAcc = await ledger.createAsset(
            commandId: cmd(),
            name: '美元账户',
            currency: 'USD',
            initial: m('1000.00', 'USD'),
          );
          final book2 = await catalog.createBook(
            commandId: cmd(),
            name: '隔离账本',
          );
          final book2OnlyAcc = await ledger.createAsset(
            commandId: cmd(),
            name: '隔离专户',
            initial: m('500.00'),
          );
          await db
              .into(db.assetBooks)
              .insert(
                AssetBooksCompanion.insert(
                  assetId: book2OnlyAcc,
                  bookId: book2,
                ),
              );

          // 1) SavingsService: auto-archive via runAutoSave preserves autoBeforeArchive
          //    and cancelDeposit restores autoPlan == true + nextSaveDate; explicit
          //    fromAssetId outside plan.bookId is rejected!
          final savSvc = SavingsService(db);
          final autoPlanId = await savSvc.savePlan(
            commandId: cmd(),
            draft: SavingsPlanDraft(
              name: '双日自动存',
              planType: SavingsPlanType.fixed,
              cycleType: SavingsCycleType.daily,
              startDateMs: DateTime(2026, 5, 1).millisecondsSinceEpoch,
              endDateMs: DateTime(2026, 5, 2).millisecondsSinceEpoch,
              startMoneyMinor: BigInt.from(10000),
              autoPlan: true,
              fromAssetId: cnyAcc,
              toAssetId: cnyTarget,
              bookId: defaultBookId,
            ),
          );
          await expectLater(
            savSvc.checkIn(
              commandId: cmd(),
              planId: autoPlanId,
              amountMinor: BigInt.from(10000),
              fromAssetId: book2OnlyAcc,
              toAssetId: cnyTarget,
              recordDateMs: DateTime(2026, 5, 1, 9).millisecondsSinceEpoch,
            ),
            _fails(),
          );
          final autoRes = await savSvc.runAutoSave(
            DateTime(2026, 5, 2, 12).millisecondsSinceEpoch,
          );
          expect(autoRes.createdRecordCount, 2);
          expect(autoRes.archivedPlanIds, contains(autoPlanId));
          final archivedPlan = await (db.select(
            db.moneySavePlans,
          )..where((t) => t.id.equals(autoPlanId))).getSingle();
          expect(archivedPlan.status, SavingsPlanStatus.archived);
          expect(archivedPlan.autoPlan, isFalse);

          final planRecs =
              await (db.select(db.moneySavePlanRecords)
                    ..where((t) => t.planId.equals(autoPlanId))
                    ..orderBy([(t) => OrderingTerm.asc(t.recordDate)]))
                  .get();
          await savSvc.cancelDeposit(
            commandId: cmd(),
            planRecordId: planRecs.last.id,
          );
          final unarchivedPlan = await (db.select(
            db.moneySavePlans,
          )..where((t) => t.id.equals(autoPlanId))).getSingle();
          expect(unarchivedPlan.status, SavingsPlanStatus.active);
          expect(unarchivedPlan.autoPlan, isTrue);
          expect(
            unarchivedPlan.nextSaveDate,
            const LocalCalendarDate(2026, 5, 2).startOfDayMs,
          );

          // 2) Legacy settled advance WITHOUT `adbi_settled_id`: deleting early partial
          //    child promotes surviving final child and preserves full principal!
          final legOriginId = await ledger.saveRecord(
            commandId: cmd(),
            draft: RecordDraft(
              type: RecordType.advanceExpense,
              money: m('100.00'),
              bookId: defaultBookId,
              recordTime: DateTime(2026, 4, 1, 10).millisecondsSinceEpoch,
              categoryId: expCatId,
              assetId: cnyAcc,
            ),
          );
          final legPartId = await ledger.settleAdvance(
            commandId: cmd(),
            originId: legOriginId,
            amount: m('30.00'),
            assetId: cnyAcc,
            recordTime: DateTime(2026, 4, 2, 10).millisecondsSinceEpoch,
            finish: false,
          );
          final legFinalId = await ledger.settleAdvance(
            commandId: cmd(),
            originId: legOriginId,
            amount: m('70.00'),
            assetId: cnyAcc,
            recordTime: DateTime(2026, 4, 3, 10).millisecondsSinceEpoch,
            finish: true,
          );
          // Simulate pre-26dc25d row by stripping `adbi_settled_id` from origin.extraInfo
          final legOriginRow = (await recordOf(legOriginId))!;
          final strippedExtra = RecordExtra.parse(legOriginRow.extraInfo)
            ..raw.remove('adbi_settled_id');
          await (db.update(
            db.records,
          )..where((t) => t.recordId.equals(legOriginId))).write(
            RecordsCompanion(extraInfo: Value(strippedExtra.encode())),
          );

          await ledger.deleteRecord(commandId: cmd(), recordId: legPartId);
          var reopenedLeg = (await recordOf(legOriginId))!;
          expect(reopenedLeg.moneyMinor, BigInt.from(3000));
          expect(RecordExtra.parse(reopenedLeg.extraInfo).advance, isNull);

          await ledger.deleteRecord(commandId: cmd(), recordId: legFinalId);
          reopenedLeg = (await recordOf(legOriginId))!;
          expect(reopenedLeg.moneyMinor, BigInt.from(10000));

          // 3) Simultaneous BatchRecordService.batchDelete of partial + final settlement
          //    children on a cross-currency (USD -> CNY) advance bill + CSV undoBatch!
          final usdSnap = billSnapshot(
            source: 'USD',
            sourceMinor: BigInt.from(10000),
            account: 'USD',
            assetMinor: BigInt.from(10000),
            rates: RateTable.usable(const [
              (code: 'USD', rateToAnchor: '0.138888888889'),
            ]),
            strict: true,
          );
          final fxAdvId = await ledger.saveRecord(
            commandId: cmd(),
            draft: RecordDraft(
              type: RecordType.advanceExpense,
              money: m('100.00', 'USD'),
              bookId: defaultBookId,
              recordTime: DateTime(2026, 4, 5, 10).millisecondsSinceEpoch,
              categoryId: expCatId,
              assetId: usdAcc,
              extra: RecordExtra()..currency = usdSnap,
            ),
          );
          final fxPartId = await ledger.settleAdvance(
            commandId: cmd(),
            originId: fxAdvId,
            amount: m('40.00', 'USD'),
            assetId: usdAcc,
            recordTime: DateTime(2026, 4, 6, 10).millisecondsSinceEpoch,
            finish: false,
          );
          final fxFinalId = await ledger.settleAdvance(
            commandId: cmd(),
            originId: fxAdvId,
            amount: m('60.00', 'USD'),
            assetId: usdAcc,
            recordTime: DateTime(2026, 4, 7, 10).millisecondsSinceEpoch,
            finish: true,
          );
          await BatchRecordService(
            db,
          ).batchDelete(commandId: cmd(), recordIds: [fxPartId, fxFinalId]);
          final fxRestored = (await recordOf(fxAdvId))!;
          expect(fxRestored.moneyMinor, BigInt.from(10000));
          final fxRestoredExtra = RecordExtra.parse(fxRestored.extraInfo);
          expect(fxRestoredExtra.advance, isNull);
          expect(fxRestoredExtra.currency!.sourceGross, BigInt.from(10000));
          expect(fxRestoredExtra.currency!.assetNet, BigInt.from(10000));
          expect(fxRestoredExtra.currency!.baseAmount, BigInt.from(72000));

          // Settle again and attach children to a CSV batch -> undoBatch reopens fxAdvId!
          final fxPart2 = await ledger.settleAdvance(
            commandId: cmd(),
            originId: fxAdvId,
            amount: m('25.00', 'USD'),
            assetId: usdAcc,
            recordTime: DateTime(2026, 4, 8, 10).millisecondsSinceEpoch,
            finish: false,
          );
          final fxFinal2 = await ledger.settleAdvance(
            commandId: cmd(),
            originId: fxAdvId,
            amount: m('75.00', 'USD'),
            assetId: usdAcc,
            recordTime: DateTime(2026, 4, 9, 10).millisecondsSinceEpoch,
            finish: true,
          );
          final fakeBatchId = await db
              .into(db.importPlatforms)
              .insert(
                ImportPlatformsCompanion.insert(
                  platform: 'CSV',
                  importRecordCount: 2,
                  importCategoryCount: 0,
                  importTime: 1750000000000,
                  hidden: const Value(false),
                ),
              );
          await (db.update(db.records)
                ..where((t) => t.recordId.isIn([fxPart2, fxFinal2])))
              .write(RecordsCompanion(platformId: Value(fakeBatchId)));
          await CsvExcelService(
            db,
          ).undoBatch(commandId: cmd(), batchId: fakeBatchId);
          final fxAfterUndo = (await recordOf(fxAdvId))!;
          expect(fxAfterUndo.moneyMinor, BigInt.from(10000));
          expect(
            RecordExtra.parse(fxAfterUndo.extraInfo).currency!.baseAmount,
            BigInt.from(72000),
          );

          // 4) AutoBillService: undoAutoConfirmedRecord on USD bill booked on USD card
          //    retains `sourceCurrency: USD` so re-confirming onto CNY card converts $10 -> ¥72!
          final autoBridge = InMemoryAutoBillBridge();
          final autoSvc = AutoBillService(
            db,
            ledgerService: ledger,
            bridge: autoBridge,
          );
          final usdDraftId = await db
              .into(db.autoMaps)
              .insert(
                AutoMapsCompanion.insert(
                  key: autoMapDraftKey,
                  draft: Value(
                    AutoBillDraft(
                      recordType: RecordType.expense,
                      money: m('10.00'),
                      recordTimeMs: DateTime(
                        2026,
                        5,
                        5,
                        12,
                      ).millisecondsSinceEpoch,
                      sourceApp: 'Stripe',
                      remarks: const ['AWS 账单'],
                      bookId: defaultBookId,
                      categoryId: expCatId,
                      assetId: usdAcc,
                      raw: const {'sourceCurrency': 'USD'},
                    ).encode(),
                  ),
                ),
              );
          final usdAutoRecId = await autoSvc.confirmDraft(
            commandId: cmd(),
            draftId: usdDraftId,
            assetId: usdAcc,
            categoryId: expCatId,
          );
          final undoneDraftId = await autoSvc.undoAutoConfirmedRecord(
            commandId: cmd(),
            recordId: usdAutoRecId,
          );
          final rebookedOnCnyId = await autoSvc.confirmDraft(
            commandId: cmd(),
            draftId: undoneDraftId,
            assetId: cnyAcc,
            categoryId: expCatId,
          );
          final rebookedRow = (await recordOf(rebookedOnCnyId))!;
          expect(
            rebookedRow.moneyMinor,
            BigInt.from(7200),
          ); // $10 * 7.20 = ¥72.00

          // 5) DebtService: tiny foreign debt (0.01 JPY -> 0.00 CNY) rejected even without fundingAssetId
          final debtSvc = DebtService(db);
          await expectLater(
            debtSvc.createDebt(
              commandId: cmd(),
              name: '日元朋友',
              subType: AssetType.debtBorrow,
              currency: 'JPY',
              principal: m('0.01', 'JPY'),
              fundingAssetId: noRef,
              bookId: defaultBookId,
              startDate: DateTime(2026, 5, 6, 10).millisecondsSinceEpoch,
            ),
            _fails(),
          );
          // Unused variable guard
          expect(incCatId, greaterThan(0));
        },
      );

      test(
        'P-04 / P-10 & Blind-Spot 3: CatalogService & CategoryTransferService conserve Scenario A/B tree budgets, and DataHealth/MCP survive corrupt currency rates',
        () async {
          final budgetSvc = BudgetService(db);
          final transferSvc = CategoryTransferService(db);

          // 1) Scenario A via CatalogService.deleteCategory:
          //    Primary `餐饮A` has NO budget row, children `外卖A = 400` (base 380) & `堂食A = 300` (base 300),
          //    totalBudget = 650 (base 650). Deleting `外卖A` into `餐饮A` must yield `餐饮A = 700` (base 680)
          //    and upscale `totalBudget` to 700 (base 680)!
          final bookA = await catalog.createBook(
            commandId: cmd(),
            name: '预算树账本A',
          );
          final foodA = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookA,
            name: '餐饮A',
            type: RecordDirection.expense,
          );
          final takeoutA = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookA,
            name: '外卖A',
            type: RecordDirection.expense,
            parentCatId: foodA,
          );
          final dineInA = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookA,
            name: '堂食A',
            type: RecordDirection.expense,
            parentCatId: foodA,
          );
          await db
              .into(db.budgets)
              .insert(
                BudgetsCompanion.insert(
                  id: const Value(9101),
                  budgetType: BudgetTypeCode.total,
                  recordCatId: noRef,
                  amountMinor: BigInt.from(65000),
                  bookId: bookA,
                  section: '2026-11',
                  createDate: 1,
                  extraInfo: Value(
                    BudgetExtra(
                      autoCopy: true,
                      forward: true,
                      baseMinor: BigInt.from(65000),
                    ).toJsonString(),
                  ),
                ),
              );
          await db
              .into(db.budgets)
              .insert(
                BudgetsCompanion.insert(
                  id: const Value(9102),
                  budgetType: BudgetTypeCode.expenseCategory,
                  recordCatId: takeoutA,
                  amountMinor: BigInt.from(40000),
                  bookId: bookA,
                  section: '2026-11',
                  createDate: 1,
                  extraInfo: Value(
                    BudgetExtra(
                      autoCopy: true,
                      forward: true,
                      baseMinor: BigInt.from(38000),
                    ).toJsonString(),
                  ),
                ),
              );
          await db
              .into(db.budgets)
              .insert(
                BudgetsCompanion.insert(
                  id: const Value(9103),
                  budgetType: BudgetTypeCode.expenseCategory,
                  recordCatId: dineInA,
                  amountMinor: BigInt.from(30000),
                  bookId: bookA,
                  section: '2026-11',
                  createDate: 1,
                  extraInfo: Value(
                    BudgetExtra(
                      autoCopy: false,
                      forward: true,
                      baseMinor: BigInt.from(30000),
                    ).toJsonString(),
                  ),
                ),
              );

          await catalog.deleteCategory(
            commandId: cmd(),
            categoryId: takeoutA,
            targetCategoryId: foodA,
          );
          final budgetsA = await (db.select(
            db.budgets,
          )..where((t) => t.bookId.equals(bookA))).get();
          final foodBudgetA = budgetsA.singleWhere(
            (b) => b.recordCatId == foodA,
          );
          final totalBudgetA = budgetsA.singleWhere(
            (b) => b.budgetType == BudgetTypeCode.total,
          );
          expect(foodBudgetA.amountMinor, BigInt.from(70000));
          expect(
            BudgetExtra.fromJson(
              foodBudgetA.extraInfo,
              fallbackAmountMinor: foodBudgetA.amountMinor,
            ).baseMinor,
            BigInt.from(68000),
          );
          expect(totalBudgetA.amountMinor, BigInt.from(70000));
          expect(
            BudgetExtra.fromJson(
              totalBudgetA.extraInfo,
              fallbackAmountMinor: totalBudgetA.amountMinor,
            ).baseMinor,
            BigInt.from(68000),
          );

          // 2) Scenario B via CategoryTransferService.migrateCategoryBills (both `existingTarget == null` and `existingTarget = 100`):
          final bookB = await catalog.createBook(
            commandId: cmd(),
            name: '预算树账本B',
          );
          final foodB = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookB,
            name: '餐饮B',
            type: RecordDirection.expense,
          );
          final dineInB = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookB,
            name: '堂食B',
            type: RecordDirection.expense,
            parentCatId: foodB,
          );
          final snackB = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookB,
            name: '零食B',
            type: RecordDirection.expense,
          );
          final drinkB = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookB,
            name: '饮品B',
            type: RecordDirection.expense,
          );
          await budgetSvc.upsertCategoryBudget(
            commandId: cmd(),
            bookId: bookB,
            section: '2026-11',
            categoryId: dineInB,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: BigInt.from(30000),
          );
          await budgetSvc.upsertCategoryBudget(
            commandId: cmd(),
            bookId: bookB,
            section: '2026-11',
            categoryId: snackB,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: BigInt.from(20000),
          );
          // B1: `餐饮B` has NO row yet; migrating `零食B (200)` -> `餐饮B` (whose child `堂食B = 300`)
          // must produce `餐饮B = 500`!
          await transferSvc.migrateCategoryBills(
            commandId: cmd(),
            sourceCategoryId: snackB,
            targetCategoryId: foodB,
            includeSubcategories: true,
            deleteSourceAfterMigrate: true,
          );
          var foodBudgetB =
              await (db.select(db.budgets)..where(
                    (t) => t.bookId.equals(bookB) & t.recordCatId.equals(foodB),
                  ))
                  .getSingle();
          expect(foodBudgetB.amountMinor, BigInt.from(50000));

          // B2: Lower `餐饮B` row manually to 100 (< surviving `堂食B = 300`), set `饮品B = 150`,
          // then delete `饮品B` into `餐饮B` via CatalogService -> `餐饮B = max(100, 300) + 150 = 450`!
          await (db.update(
            db.budgets,
          )..where((t) => t.id.equals(foodBudgetB.id))).write(
            BudgetsCompanion(
              amountMinor: Value(BigInt.from(10000)),
              extraInfo: Value(
                BudgetExtra(baseMinor: BigInt.from(10000)).toJsonString(),
              ),
            ),
          );
          await budgetSvc.upsertCategoryBudget(
            commandId: cmd(),
            bookId: bookB,
            section: '2026-11',
            categoryId: drinkB,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: BigInt.from(15000),
          );
          await catalog.deleteCategory(
            commandId: cmd(),
            categoryId: drinkB,
            targetCategoryId: foodB,
          );
          foodBudgetB = await (db.select(
            db.budgets,
          )..where((t) => t.id.equals(foodBudgetB.id))).getSingle();
          expect(foodBudgetB.amountMinor, BigInt.from(45000));

          // Also Scenario A via CategoryTransferService: `堂食B (300)` + sibling `外卖B (250)` under a fresh parent `交通B` (no row)
          final travelB = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookB,
            name: '交通B',
            type: RecordDirection.expense,
          );
          final taxiB = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookB,
            name: '打车B',
            type: RecordDirection.expense,
            parentCatId: travelB,
          );
          final metroB = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookB,
            name: '地铁B',
            type: RecordDirection.expense,
            parentCatId: travelB,
          );
          await budgetSvc.upsertCategoryBudget(
            commandId: cmd(),
            bookId: bookB,
            section: '2026-11',
            categoryId: taxiB,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: BigInt.from(40000),
          );
          await budgetSvc.upsertCategoryBudget(
            commandId: cmd(),
            bookId: bookB,
            section: '2026-11',
            categoryId: metroB,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: BigInt.from(30000),
          );
          // Reject deleting `交通B` without including subcategories
          await expectLater(
            transferSvc.migrateCategoryBills(
              commandId: cmd(),
              sourceCategoryId: travelB,
              targetCategoryId: foodB,
              includeSubcategories: false,
              deleteSourceAfterMigrate: true,
            ),
            _fails(),
          );
          await transferSvc.migrateCategoryBills(
            commandId: cmd(),
            sourceCategoryId: taxiB,
            targetCategoryId: travelB,
            includeSubcategories: true,
            deleteSourceAfterMigrate: true,
          );
          final travelBudgetB =
              await (db.select(db.budgets)..where(
                    (t) =>
                        t.bookId.equals(bookB) & t.recordCatId.equals(travelB),
                  ))
                  .getSingle();
          expect(travelBudgetB.amountMinor, BigInt.from(70000));

          // 3) Corrupt / empty / zero disabled currency rows do NOT crash DataHealthService or MCP get_overview!
          await db
              .into(db.currencies)
              .insert(
                CurrenciesCompanion.insert(
                  code: 'TRY',
                  name: '里拉',
                  symbol: '₺',
                  rateToAnchor: '',
                  anchorCode: 'CNY',
                  enable: const Value(false),
                ),
              );
          await db
              .into(db.currencies)
              .insert(
                CurrenciesCompanion.insert(
                  code: 'ARS',
                  name: '比索',
                  symbol: r'$',
                  rateToAnchor: 'not_a_decimal',
                  anchorCode: 'CNY',
                  enable: const Value(false),
                ),
              );
          await db
              .into(db.currencies)
              .insert(
                CurrenciesCompanion.insert(
                  code: 'RUB',
                  name: '卢布',
                  symbol: '₽',
                  rateToAnchor: '0',
                  anchorCode: 'CNY',
                  enable: const Value(false),
                ),
              );

          final healthReport = await DataHealthService(db).checkHealth();
          expect(healthReport.errorCount, 0);

          final mcp = McpToolDispatcher(db);
          final overviewResp = await mcp.dispatchDecoded({
            'jsonrpc': '2.0',
            'id': 88,
            'method': 'tools/call',
            'params': {
              'name': 'get_overview',
              'arguments': <String, Object?>{},
            },
          }, permissionTier: McpPermissionTier.readOnly);
          expect(overviewResp, isNotNull);
          final resultObj = overviewResp!['result'] as Map<String, Object?>;
          expect(resultObj['isError'], isNot(true));

          // 4) Zero-excess intra-book migration (`includeSubcategories: false` when staying
          //    subcategories already exceed parent direct budget) must NOT fabricate 0.00 or
          //    phantom parent budget rows on target, AND carryover-elevated totalBudget
          //    (`amountMinor > sumMinor` while `baseMinor < sumBaseMinor`) upscales `baseMinor`!
          final bookC = await catalog.createBook(
            commandId: cmd(),
            name: '零净额与结转基数账本C',
          );
          final parentC = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookC,
            name: '餐饮C',
            type: RecordDirection.expense,
          );
          final stayingSubC = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookC,
            name: '外卖C',
            type: RecordDirection.expense,
            parentCatId: parentC,
          );
          final emptySubC = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookC,
            name: '堂食C',
            type: RecordDirection.expense,
            parentCatId: parentC,
          );
          final extEmptyC = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookC,
            name: '日常C',
            type: RecordDirection.expense,
          );
          final extWithSubC = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookC,
            name: '居家C',
            type: RecordDirection.expense,
          );
          final extSubChildC = await catalog.createCategory(
            commandId: cmd(),
            accountBookId: bookC,
            name: '水电C',
            type: RecordDirection.expense,
            parentCatId: extWithSubC,
          );

          await budgetSvc.upsertCategoryBudget(
            commandId: cmd(),
            bookId: bookC,
            section: '2026-11',
            categoryId: parentC,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: BigInt.from(30000),
            autoCopy: true,
          );
          await budgetSvc.upsertCategoryBudget(
            commandId: cmd(),
            bookId: bookC,
            section: '2026-11',
            categoryId: stayingSubC,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: BigInt.from(50000),
          );
          await budgetSvc.upsertCategoryBudget(
            commandId: cmd(),
            bookId: bookC,
            section: '2026-11',
            categoryId: extSubChildC,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: BigInt.from(20000),
          );

          // 4a) Migrate `餐饮C (300)` (`includeSubcategories: false`) -> `日常C` (no budget, no subs):
          //     `外卖C = 500` stays on `餐饮C`, so net outgoing quota is 0 -> `日常C` must NOT get a 0.00 row!
          await transferSvc.migrateCategoryBills(
            commandId: cmd(),
            sourceCategoryId: parentC,
            targetCategoryId: extEmptyC,
            includeSubcategories: false,
            deleteSourceAfterMigrate: false,
          );
          expect(
            await (db.select(db.budgets)..where(
                  (t) =>
                      t.bookId.equals(bookC) & t.recordCatId.equals(extEmptyC),
                ))
                .getSingleOrNull(),
            isNull,
          );

          // 4b) Re-seed `餐饮C = 300` and migrate (`includeSubcategories: false`) -> `居家C` (no direct row, child `水电C = 200`):
          //     must NOT fabricate a redundant `居家C = 200` parent row!
          await budgetSvc.upsertCategoryBudget(
            commandId: cmd(),
            bookId: bookC,
            section: '2026-11',
            categoryId: parentC,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: BigInt.from(30000),
          );
          await transferSvc.migrateCategoryBills(
            commandId: cmd(),
            sourceCategoryId: parentC,
            targetCategoryId: extWithSubC,
            includeSubcategories: false,
            deleteSourceAfterMigrate: false,
          );
          expect(
            await (db.select(db.budgets)..where(
                  (t) =>
                      t.bookId.equals(bookC) &
                      t.recordCatId.equals(extWithSubC),
                ))
                .getSingleOrNull(),
            isNull,
          );

          // 4c) Re-seed `餐饮C = 300` and migrate (`includeSubcategories: false`) -> own child `堂食C` (no row):
          //     since sibling `外卖C = 500 > 300`, `堂食C` must NOT get a 0.00 row!
          await budgetSvc.upsertCategoryBudget(
            commandId: cmd(),
            bookId: bookC,
            section: '2026-11',
            categoryId: parentC,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: BigInt.from(30000),
          );
          await transferSvc.migrateCategoryBills(
            commandId: cmd(),
            sourceCategoryId: parentC,
            targetCategoryId: emptySubC,
            includeSubcategories: false,
            deleteSourceAfterMigrate: false,
          );
          expect(
            await (db.select(db.budgets)..where(
                  (t) =>
                      t.bookId.equals(bookC) & t.recordCatId.equals(emptySubC),
                ))
                .getSingleOrNull(),
            isNull,
          );

          // 4d) Carryover-elevated `totalBudget` (`amountMinor = 1500`, `baseMinor = 600`):
          //     upserting `日常C = 400` brings recurring category base sum to `500 + 200 + 400 = 1100`
          //     (`<= 1500` current total, `> 600` base) -> `amountMinor` stays `1500` while `baseMinor` upscales to `1100`!
          final totalC =
              await (db.select(db.budgets)..where(
                    (t) =>
                        t.bookId.equals(bookC) &
                        t.section.equals('2026-11') &
                        t.budgetType.equals(BudgetTypeCode.total),
                  ))
                  .getSingle();
          await (db.update(
            db.budgets,
          )..where((t) => t.id.equals(totalC.id))).write(
            BudgetsCompanion(
              amountMinor: Value(BigInt.from(150000)),
              extraInfo: Value(
                BudgetExtra(
                  autoCopy: true,
                  forward: true,
                  baseMinor: BigInt.from(60000),
                ).toJsonString(),
              ),
            ),
          );
          await budgetSvc.upsertCategoryBudget(
            commandId: cmd(),
            bookId: bookC,
            section: '2026-11',
            categoryId: extEmptyC,
            budgetType: BudgetTypeCode.expenseCategory,
            amountMinor: BigInt.from(40000),
            autoCopy: true,
          );
          final updatedTotalC = await (db.select(
            db.budgets,
          )..where((t) => t.id.equals(totalC.id))).getSingle();
          expect(updatedTotalC.amountMinor, BigInt.from(150000));
          expect(
            BudgetExtra.fromJson(
              updatedTotalC.extraInfo,
              fallbackAmountMinor: updatedTotalC.amountMinor,
            ).baseMinor,
            BigInt.from(110000),
          );
        },
      );
    },
  );

  group('Wave 1A Audit: P1-NEW-01 & P3-01', () {
    test(
      'P1-NEW-01: unlinked negative offset bills reject addRefund, saveRecord edit, and MCP record_refund/update_record while remaining deletable',
      () async {
        final (expCatId, _) = await seedCats();
        final cashId = await ledger.createAsset(
          commandId: cmd(),
          name: '负额测试现金',
          initial: m('1000.00'),
        );
        const negId = 'csv-unlinked-neg-expense-1';
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: negId,
                type: RecordType.expense,
                moneyMinor: BigInt.from(-5000),
                recordTime: DateTime(2026, 6, 1, 10).millisecondsSinceEpoch,
                recordCatId: Value(expCatId),
                assetId: Value(cashId),
                accountBookId: defaultBookId,
                remark: const Value('导入负额冲减'),
                createDate: const Value(1000),
              ),
            );
        await (db.update(db.assets)..where((t) => t.id.equals(cashId))).write(
          AssetsCompanion(balanceMinor: Value(BigInt.from(105000))),
        );

        await expectLater(
          ledger.addRefund(
            commandId: cmd(),
            originId: negId,
            amount: m('10.00'),
            assetId: cashId,
            recordTime: DateTime(2026, 6, 2, 10).millisecondsSinceEpoch,
          ),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.validation)
                .having((f) => f.message, 'message', '负额冲减账单不支持添加退款'),
          ),
        );

        await expectLater(
          ledger.saveRecord(
            commandId: cmd(),
            recordId: negId,
            draft: RecordDraft(
              type: RecordType.expense,
              money: m('50.00'),
              bookId: defaultBookId,
              categoryId: expCatId,
              assetId: cashId,
              recordTime: DateTime(2026, 6, 1, 10).millisecondsSinceEpoch,
              remark: '试图编辑负额单',
            ),
          ),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.validation)
                .having((f) => f.message, 'message', '导入的负额冲减账单不支持编辑，请删除后重记'),
          ),
        );

        final mcp = McpToolDispatcher(db);
        final mcpRefundRes = await mcp.dispatchDecoded({
          'jsonrpc': '2.0',
          'id': 101,
          'method': 'tools/call',
          'params': {
            'name': 'record_refund',
            'arguments': {
              'origin_id': negId,
              'amount': '10.00',
              'asset': '$cashId',
            },
          },
        }, permissionTier: McpPermissionTier.fullAccess);
        expect(
          mcpRefundRes!['error'] != null ||
              ((mcpRefundRes['result'] as Map?)?['isError'] == true),
          isTrue,
        );

        final mcpUpdateRes = await mcp.dispatchDecoded({
          'jsonrpc': '2.0',
          'id': 102,
          'method': 'tools/call',
          'params': {
            'name': 'update_record',
            'arguments': {'record_id': negId, 'remark': 'MCP 试图修改负额单'},
          },
        }, permissionTier: McpPermissionTier.fullAccess);
        expect(
          mcpUpdateRes!['error'] != null ||
              ((mcpUpdateRes['result'] as Map?)?['isError'] == true),
          isTrue,
        );

        // Deleting the unlinked negative record remains supported and restores balance.
        await ledger.deleteRecord(commandId: cmd(), recordId: negId);
        expect(await recordOf(negId), isNull);
        expect((await assetOf(cashId)).balanceMinor, BigInt.from(100000));
      },
    );

    test(
      'P3-01: deleting a capped middle FX refund child re-anchors surviving children with 0 rounding drift',
      () async {
        await currencies.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.2033',
        );
        final (expCatId, _) = await seedCats();
        final usdCard = await ledger.createAsset(
          commandId: cmd(),
          name: '美元卡',
          initial: m('100.00', 'USD'),
          currency: 'USD',
        );

        // Parent: $3.00 USD with historical baseAmount = 2161 (¥21.61).
        final t0 = DateTime(2026, 6, 1, 10).millisecondsSinceEpoch;
        final parentId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: m('3.00', 'USD'),
            bookId: defaultBookId,
            categoryId: expCatId,
            assetId: usdCard,
            recordTime: t0,
            extra: RecordExtra()
              ..currency = CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(300),
                assetCode: 'USD',
                assetNet: BigInt.from(300),
                baseCode: 'CNY',
                baseAmount: BigInt.from(2161),
              ),
          ),
        );

        // 4 chronological $1.00 refunds -> #1=720, #2=720, #3=721 (100% cap), #4=720 (over-refund).
        final r1 = await ledger.addRefund(
          commandId: cmd(),
          originId: parentId,
          amount: m('1.00', 'USD'),
          assetId: usdCard,
          recordTime: t0 + 1000,
        );
        final r2 = await ledger.addRefund(
          commandId: cmd(),
          originId: parentId,
          amount: m('1.00', 'USD'),
          assetId: usdCard,
          recordTime: t0 + 2000,
        );
        final r3 = await ledger.addRefund(
          commandId: cmd(),
          originId: parentId,
          amount: m('1.00', 'USD'),
          assetId: usdCard,
          recordTime: t0 + 3000,
        );
        final r4 = await ledger.addRefund(
          commandId: cmd(),
          originId: parentId,
          amount: m('1.00', 'USD'),
          assetId: usdCard,
          recordTime: t0 + 4000,
        );

        final relBefore = RecordRelations.parse(
          (await recordOf(parentId))!.relInfo,
        );
        expect(relBefore.refunds!.children.map((c) => c.baseAmount).toList(), [
          BigInt.from(720),
          BigInt.from(720),
          BigInt.from(721),
          BigInt.from(720),
        ]);

        // Delete capped middle child r3 -> surviving r1 + r2 + r4 total $3.00 (exact 100%).
        // Without re-anchoring, r1(720) + r2(720) + r4(720) = 2160 (1 cent drift!).
        await ledger.deleteRecord(commandId: cmd(), recordId: r3);

        final relAfter = RecordRelations.parse(
          (await recordOf(parentId))!.relInfo,
        );
        final surviving = relAfter.refunds!.children;
        expect(surviving.map((c) => c.billId).toList(), [r1, r2, r4]);
        expect(surviving.map((c) => c.baseAmount).toList(), [
          BigInt.from(720),
          BigInt.from(720),
          BigInt.from(721),
        ]);
        final sumBase = surviving.fold<BigInt>(
          BigInt.zero,
          (acc, c) => acc + (c.baseAmount ?? BigInt.zero),
        );
        expect(sumBase, BigInt.from(2161));

        // Surviving child #4's own `extraInfo.currency.baseAmount` is also updated to -721.
        final r4Snap = RecordExtra.parse(
          (await recordOf(r4))!.extraInfo,
        ).currency;
        expect(r4Snap?.baseAmount, BigInt.from(-721));
      },
    );
  });
}
