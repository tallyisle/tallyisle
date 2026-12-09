import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/csv_import/csv_excel_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/repo/import_batch_queries.dart';
import 'package:tallyisle/data/settings/data_health_service.dart';
import 'package:tallyisle/data/tools/bill_attachment_service.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/csv_excel_codec.dart';
import 'package:tallyisle/domain/rules/csv_excel_rules.dart';
import 'package:tallyisle/domain/rules/debt_rules.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<(AppDatabase, LedgerService, CsvExcelService, ImportBatchQueries)>
  openTestEnv() async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    return (db, LedgerService(db), CsvExcelService(db), ImportBatchQueries(db));
  }

  Future<Asset> getAsset(AppDatabase db, int id) =>
      (db.select(db.assets)..where((t) => t.id.equals(id))).getSingle();

  test(
    'commits batch atomically, auto-creates 1/2-level categories & tags, handles unknown accounts, and is idempotent',
    () async {
      final (db, ledger, csvService, batchQueries) = await openTestEnv();
      final cashId = await ledger.createAsset(
        commandId: 'mk-cash',
        name: '现金',
        initial: Money.minor(BigInt.from(100000)), // 1000.00
      );

      final csvBytes = encodeCsvBytes(const [
        csvExportHeader15,
        [
          '2026-03-15 12:00',
          '支出',
          '日常账本',
          '宠物开销', // new parent category (+1)
          '猫粮', // new sub-category (+1)
          '120.50',
          'CNY',
          '现金',
          '',
          '进口猫粮',
          '猫咪, 刚需',
          '',
          '10.00',
          '否',
          '否',
        ],
        [
          '2026-03-15 13:00',
          '支出',
          '日常账本',
          '餐饮', // existing preset category (+0)
          '',
          '35.00',
          'CNY',
          '不存在的卡', // unknown account -> assetId = -1
          '',
          '午餐',
          '',
          '',
          '',
          '否',
          '否',
        ],
        [
          '',
          '',
          '',
          '',
          '',
          '',
          '',
          '',
          '',
          '',
          '',
          '',
          '',
          '',
          '',
        ], // empty row
        [
          '2026-03-15 14:00',
          '支出',
          '日常账本',
          '餐饮',
          '',
          'bad_money', // fail row (+1 in importRecordCount)
          'CNY',
          '现金',
          '',
          '',
          '',
          '',
          '',
          '',
          '',
        ],
      ]);

      final preview = await csvService.previewImport(
        fileName: 'pet_and_lunch.csv',
        bytes: csvBytes,
        targetBookId: defaultBookId,
      );
      expect(preview.validRows, hasLength(2));
      expect(preview.failRows, hasLength(1));
      expect(preview.emptyRowCount, 1);
      expect(preview.totalRecordCount, 3); // 2 valid + 1 fail (excludes empty)
      expect(preview.unknownAssets, ['不存在的卡']);

      final committed = await csvService.commitImport(
        commandId: 'cmd-import-1',
        preview: preview,
        selectedBookId: defaultBookId,
      );
      expect(committed.importedBillCount, 2);
      expect(committed.createdCategoryCount, 2); // 宠物开销 + 猫粮

      // Replay with identical commandId + payload is idempotent (ADR-009):
      final replayed = await csvService.commitImport(
        commandId: 'cmd-import-1',
        preview: preview,
        selectedBookId: defaultBookId,
      );
      expect(replayed.batchId, committed.batchId);

      // Cash deducted only by 120.50 (unknown account row has assetId = -1)
      final cash = await getAsset(db, cashId);
      expect(
        cash.balanceMinor,
        BigInt.from(87950),
      ); // 1000.00 - 120.50 = 879.50

      final batch = await batchQueries.getBatch(committed.batchId);
      expect(batch, isNotNull);
      expect(batch!.importRecordCount, 3);
      expect(batch.importCategoryCount, 2);

      final tags = await db.select(db.tags).get();
      expect(tags.map((t) => t.name), containsAll(['猫咪', '刚需']));
    },
  );

  test(
    'docs/modules/csv-excel.md R7: manually deleting an imported bill before undoBatch never double-refunds balance',
    () async {
      final (db, ledger, csvService, batchQueries) = await openTestEnv();
      final cashId = await ledger.createAsset(
        commandId: 'mk-cash-asym1',
        name: '现金',
        initial: Money.minor(BigInt.from(100000)), // 1000.00
      );

      final csvBytes = Uint8List.fromList(
        utf8.encode(
          '日期,类型,分类,金额,账户,账户2,备注\n'
          '2026-03-15 10:00,支出,餐饮,45.00,现金,,早餐\n'
          '2026-03-15 12:00,支出,餐饮,15.00,现金,,矿泉水\n',
        ),
      );
      final preview = await csvService.previewImport(
        fileName: 'asym01.csv',
        bytes: csvBytes,
      );
      final res = await csvService.commitImport(
        commandId: 'cmd-asym1-import',
        preview: preview,
        selectedBookId: defaultBookId,
      );
      expect((await getAsset(db, cashId)).balanceMinor, BigInt.from(94000));

      // Manually delete the 45.00 bill through LedgerService (refunds +45.00 -> 985.00)
      final records = await batchQueries.watchBatchRecords(res.batchId).first;
      final breakfast = records.firstWhere(
        (e) => e.record.moneyMinor == BigInt.from(4500),
      );
      await ledger.deleteRecord(
        commandId: 'del-breakfast',
        recordId: breakfast.record.recordId,
      );
      expect((await getAsset(db, cashId)).balanceMinor, BigInt.from(98500));

      final summaries = await batchQueries.watchBatches(hidden: false).first;
      expect(summaries.single.batch.importRecordCount, 2);
      expect(summaries.single.liveBillCount, 1);

      // Undo batch: ONLY the surviving 15.00 bill is reversed -> exact 1000.00!
      await csvService.undoBatch(
        commandId: 'cmd-asym1-undo',
        batchId: res.batchId,
      );
      expect((await getAsset(db, cashId)).balanceMinor, BigInt.from(100000));
      expect(await db.select(db.records).get(), isEmpty);
      expect(await db.select(db.importPlatforms).get(), isEmpty);
    },
  );

  test(
    'docs/modules/csv-excel.md R5, R7: 模板 v3 transfer fee child (type=12, parent+1ms) binds platformId and reverses symmetrically',
    () async {
      final (db, ledger, csvService, _) = await openTestEnv();
      final cardId = await ledger.createAsset(
        commandId: 'mk-card-asym2',
        name: '储蓄卡',
        initial: Money.minor(BigInt.from(200000)), // 2000.00
      );
      final cashId = await ledger.createAsset(
        commandId: 'mk-cash-asym2',
        name: '现金',
        initial: Money.minor(BigInt.from(50000)), // 500.00
      );

      final csvBytes = encodeCsvBytes(const [
        officialTemplateV3Header,
        [
          '2026-03-16 09:30',
          '转账',
          '',
          '300.00',
          '储蓄卡',
          '现金',
          '跨行取现',
          '',
          '',
          '2.50', // transfer fee!
          '',
          '',
          '',
        ],
      ]);

      final preview = await csvService.previewImport(
        fileName: 'asym02_v3.csv',
        bytes: csvBytes,
      );
      final res = await csvService.commitImport(
        commandId: 'cmd-asym2-import',
        preview: preview,
        selectedBookId: defaultBookId,
      );

      expect(
        (await getAsset(db, cardId)).balanceMinor,
        BigInt.from(169750),
      ); // 2000 - 302.50
      expect(
        (await getAsset(db, cashId)).balanceMinor,
        BigInt.from(80000),
      ); // 500 + 300.00

      final allRecords = await db.select(db.records).get();
      expect(allRecords, hasLength(2));
      final parent = allRecords.singleWhere(
        (r) => r.type == RecordType.transfer,
      );
      final feeChild = allRecords.singleWhere((r) => r.type == RecordType.fee);
      expect(parent.platformId, res.batchId);
      expect(feeChild.platformId, res.batchId);
      expect(feeChild.recordTime, parent.recordTime + 1);
      expect(feeChild.moneyMinor, BigInt.from(250));

      // Undo batch: restores full 302.50 on card, deducts 300.00 on cash, deletes fee child!
      await csvService.undoBatch(
        commandId: 'cmd-asym2-undo',
        batchId: res.batchId,
      );
      expect((await getAsset(db, cardId)).balanceMinor, BigInt.from(200000));
      expect((await getAsset(db, cashId)).balanceMinor, BigInt.from(50000));
      expect(await db.select(db.records).get(), isEmpty);
    },
  );

  test(
    'docs/modules/csv-excel.md R6, R7: cross-currency transfer & foreign-currency bill undo symmetrically using stored CurrencySnapshot',
    () async {
      final (db, ledger, csvService, _) = await openTestEnv();
      await db
          .into(db.currencies)
          .insert(
            CurrenciesCompanion.insert(
              code: 'USD',
              name: '美元',
              symbol: r'$',
              rateToAnchor: '0.125', // 1 CNY = 0.125 USD (1 USD = 8 CNY)
              anchorCode: 'CNY',
            ),
          );

      final cnyId = await ledger.createAsset(
        commandId: 'mk-cny',
        name: '人民币卡',
        initial: Money.minor(BigInt.from(100000)), // 1000.00 CNY
        currency: 'CNY',
      );
      final usdId = await ledger.createAsset(
        commandId: 'mk-usd',
        name: '美元卡',
        initial: Money.minor(BigInt.from(10000)), // 100.00 USD
        currency: 'USD',
      );

      final csvBytes = encodeCsvBytes(const [
        csvExportHeader15,
        [
          '2026-03-17 10:00',
          '转账',
          '日常账本',
          '',
          '',
          '800.00', // 800 CNY -> 100 USD at rateToAnchor 0.125
          'CNY',
          '人民币卡',
          '美元卡',
          '购汇',
          '',
          '',
          '',
          '',
          '',
        ],
        [
          '2026-03-17 11:00',
          '支出',
          '日常账本',
          '购物',
          '',
          '10.00', // 10 USD -> 80 CNY deducted from 人民币卡
          'USD',
          '人民币卡',
          '',
          '海外订阅',
          '',
          '',
          '',
          '',
          '',
        ],
      ]);

      final preview = await csvService.previewImport(
        fileName: 'asym03_fx.csv',
        bytes: csvBytes,
      );
      final res = await csvService.commitImport(
        commandId: 'cmd-asym3-import',
        preview: preview,
        selectedBookId: defaultBookId,
      );

      expect(
        (await getAsset(db, cnyId)).balanceMinor,
        BigInt.from(12000),
      ); // 1000 - 800 - 80 = 120 CNY
      expect(
        (await getAsset(db, usdId)).balanceMinor,
        BigInt.from(20000),
      ); // 100 + 100 = 200 USD

      // Mutate live exchange rate to 0.1 (1 USD = 10 CNY) before undo to prove CurrencySnapshot is used!
      await (db.update(db.currencies)..where((t) => t.code.equals('USD')))
          .write(const CurrenciesCompanion(rateToAnchor: Value('0.1')));

      await csvService.undoBatch(
        commandId: 'cmd-asym3-undo',
        batchId: res.batchId,
      );
      expect((await getAsset(db, cnyId)).balanceMinor, BigInt.from(100000));
      expect((await getAsset(db, usdId)).balanceMinor, BigInt.from(10000));
    },
  );

  test(
    'preserves manual twin bills (platform_id = -1), other batches, and created categories on undo, plus batch hiding',
    () async {
      final (db, ledger, csvService, batchQueries) = await openTestEnv();
      final cashId = await ledger.createAsset(
        commandId: 'mk-cash-twin',
        name: '现金',
        initial: Money.minor(BigInt.from(50000)), // 500.00
      );
      final foodCat = await (db.select(
        db.recordCategories,
      )..where((t) => t.name.equals('餐饮'))).getSingle();

      final sameTime = DateTime(2026, 3, 18, 12, 30).millisecondsSinceEpoch;
      final manualId = await ledger.saveRecord(
        commandId: 'manual-twin',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.minor(BigInt.from(2500)),
          bookId: defaultBookId,
          recordTime: sameTime,
          categoryId: foodCat.id,
          assetId: cashId,
          remark: '手动双胞胎账单',
        ),
      );

      final csvBytes = Uint8List.fromList(
        utf8.encode(
          '日期,类型,分类,金额,账户,账户2,备注\n'
          '2026-03-18 12:30,支出,导入专属分类,25.00,现金,,手动双胞胎账单\n',
        ),
      );
      final preview = await csvService.previewImport(
        fileName: 'twin.csv',
        bytes: csvBytes,
        targetBookId: defaultBookId,
      );
      // Duplicate hint detects same time + type + moneyMinor without blocking!
      expect(preview.possibleDuplicateCount, 1);

      final batch1 = await csvService.commitImport(
        commandId: 'cmd-twin-b1',
        preview: preview,
        selectedBookId: defaultBookId,
      );
      final batch2 = await csvService.commitImport(
        commandId: 'cmd-twin-b2',
        preview: preview,
        selectedBookId: defaultBookId,
      );
      expect(
        (await getAsset(db, cashId)).balanceMinor,
        BigInt.from(42500),
      ); // 500 - 25*3

      // Test hide / unhide
      await csvService.setBatchHidden(
        commandId: 'hide-b2',
        batchId: batch2.batchId,
        hidden: true,
      );
      expect(
        (await batchQueries.watchBatches(hidden: false).first),
        hasLength(1),
      );
      expect(
        (await batchQueries.watchBatches(hidden: true).first),
        hasLength(1),
      );

      // Undo batch 1: manual twin and batch 2 survive, auto-created category survives!
      await csvService.undoBatch(commandId: 'undo-b1', batchId: batch1.batchId);
      expect(
        (await getAsset(db, cashId)).balanceMinor,
        BigInt.from(45000),
      ); // 500 - 25*2

      final remainingRecords = await db.select(db.records).get();
      expect(remainingRecords, hasLength(2));
      expect(
        remainingRecords.any(
          (r) => r.recordId == manualId && r.platformId == noRef,
        ),
        isTrue,
      );
      expect(
        remainingRecords.any((r) => r.platformId == batch2.batchId),
        isTrue,
      );

      final customCat = await (db.select(
        db.recordCategories,
      )..where((t) => t.name.equals('导入专属分类'))).getSingleOrNull();
      expect(customCat, isNotNull);
    },
  );

  test(
    'exports 15-col UTF-8 & 14-col GBK CSV and round-trips with restoreFileBooks true vs false',
    () async {
      final (db1, ledger1, csv1, _) = await openTestEnv();
      final card1 = await ledger1.createAsset(
        commandId: 'c1',
        name: '储蓄卡',
        initial: Money.minor(BigInt.from(100000)),
      );
      final cash1 = await ledger1.createAsset(
        commandId: 'c2',
        name: '现金',
        initial: Money.minor(BigInt.zero),
      );

      // Create a second book in db1 via importing with restoreFileBooks: true
      final seedCsv = encodeCsvBytes(const [
        csvExportHeader15,
        [
          '2026-03-20 09:00',
          '支出',
          '旅行账本',
          '餐饮',
          '特色小吃',
          '68.00',
          'CNY',
          '储蓄卡',
          '',
          '第一行\n第二行',
          '旅行',
          '',
          '2.00',
          '是',
          '否',
        ],
        [
          '2026-03-20 10:00',
          '转账',
          '日常账本',
          '',
          '',
          '200.00',
          'CNY',
          '储蓄卡',
          '现金',
          '备用金',
          '',
          '1.00',
          '',
          '否',
          '否',
        ],
      ]);
      final seedPreview = await csv1.previewImport(
        fileName: 'seed.csv',
        bytes: seedCsv,
      );
      final seedRes = await csv1.commitImport(
        commandId: 'seed-commit',
        preview: seedPreview,
        selectedBookId: defaultBookId,
        restoreFileBooks: true,
      );
      expect(seedRes.createdBookCount, 1);

      // Export 15-col UTF-8+BOM & 14-col GBK
      final exp15 = await csv1.exportCsv(
        includeCurrency: true,
        utf8WithBom: true,
      );
      expect(exp15.exportedCount, 2);
      final exp14Gbk = await csv1.exportCsv(
        includeCurrency: false,
        utf8WithBom: false,
      );
      expect(decodeSmartText(exp14Gbk.bytes).encoding, CsvTextEncoding.gbk);

      // Round-trip into db2 with restoreFileBooks: true (auto-creates 旅行账本)
      final (db2, ledger2, csv2, _) = await openTestEnv();
      await ledger2.createAsset(
        commandId: 'c1',
        name: '储蓄卡',
        initial: Money.minor(BigInt.from(100000)),
      );
      await ledger2.createAsset(
        commandId: 'c2',
        name: '现金',
        initial: Money.minor(BigInt.zero),
      );
      final p2 = await csv2.previewImport(
        fileName: exp15.suggestedFileName,
        bytes: exp15.bytes,
      );
      final r2 = await csv2.commitImport(
        commandId: 'rt-restore-true',
        preview: p2,
        selectedBookId: defaultBookId,
        restoreFileBooks: true,
      );
      expect(r2.createdBookCount, 1);
      final books2 = await db2.select(db2.accountBooks).get();
      expect(books2.map((b) => b.name), containsAll(['日常账本', '旅行账本']));
      expect(
        (await getAsset(db2, card1)).balanceMinor,
        BigInt.from(73100),
      ); // 1000 - 68 - 200 - 1
      expect((await getAsset(db2, cash1)).balanceMinor, BigInt.from(20000));

      // Round-trip 14-col GBK into db3 with restoreFileBooks: false (all into 日常账本)
      final (db3, ledger3, csv3, _) = await openTestEnv();
      await ledger3.createAsset(
        commandId: 'c1',
        name: '储蓄卡',
        initial: Money.minor(BigInt.from(100000)),
      );
      await ledger3.createAsset(
        commandId: 'c2',
        name: '现金',
        initial: Money.minor(BigInt.zero),
      );
      final p3 = await csv3.previewImport(
        fileName: 'exp14_gbk.csv',
        bytes: exp14Gbk.bytes,
      );
      final r3 = await csv3.commitImport(
        commandId: 'rt-restore-false',
        preview: p3,
        selectedBookId: defaultBookId,
        restoreFileBooks: false,
      );
      expect(r3.createdBookCount, 0);
      final books3 = await db3.select(db3.accountBooks).get();
      expect(books3, hasLength(1));
      final recs3 = await db3.select(db3.records).get();
      final snackRec = recs3.singleWhere((r) => r.type == RecordType.expense);
      expect(snackRec.remark, '第一行\n第二行');
    },
  );

  test(
    'ZIP bundle + autoCreateMissingAccounts: creates bank/credit accounts, persists bundled images, and undoBatch cleans only unreferenced attachments',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      final tempDir = await Directory.systemTemp.createTemp('ti_csv_zip_test_');
      final attachDir = Directory(p.join(tempDir.path, 'attachments'));
      addTearDown(() async {
        await db.close();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      Future<Directory> dirProvider() async => attachDir;
      final csvService = CsvExcelService(
        db,
        attachmentsDirectoryProvider: dirProvider,
      );
      final attachService = BillAttachmentService(
        db,
        attachmentsDirectoryProvider: dirProvider,
      );

      final sharedPng = Uint8List.fromList(const [
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        0x11,
      ]);
      final batchOnlyPng = Uint8List.fromList(const [
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        0x22,
      ]);
      final sharedFileName = await attachService.saveImageBytes(
        bytes: sharedPng,
      );
      final cats = await db.select(db.recordCategories).get();
      final expCatId = cats.firstWhere((c) => c.type == 0).id;
      await db
          .into(db.records)
          .insert(
            RecordsCompanion.insert(
              recordId: 'manual-shared-img',
              type: RecordType.expense,
              moneyMinor: BigInt.from(1500),
              recordTime: DateTime(2026, 3, 1, 9).millisecondsSinceEpoch,
              recordCatId: Value(expCatId),
              accountBookId: defaultBookId,
              images: Value(sharedFileName),
            ),
          );

      final v3Csv = encodeCsvBytes(const [
        officialTemplateV3Header,
        [
          '2026-03-22 12:00',
          '支出',
          '餐饮',
          '100.00',
          '招商银行',
          '',
          '聚餐',
          'imgs/shared.png,imgs/batch_only.png',
          '聚餐',
          '',
          '',
          '',
          '',
        ],
        [
          '2026-03-22 18:00',
          '还款',
          '',
          '200.00',
          '招商银行',
          '招行信用卡',
          '信用卡还款',
          '',
          '',
          '2.00',
          '',
          '',
          '',
        ],
      ]);
      final zipBytes = _buildZipArchive({
        'bills.csv': v3Csv,
        'imgs/shared.png': sharedPng,
        'imgs/batch_only.png': batchOnlyPng,
      });

      final preview = await csvService.previewImport(
        fileName: 'bundle.zip',
        bytes: zipBytes,
        targetBookId: defaultBookId,
        autoCreateMissingAccounts: true,
      );
      expect(preview.platformName, '模板 v3');
      expect(preview.validRows, hasLength(2));
      expect(preview.failRows, isEmpty);

      final commit = await csvService.commitImport(
        commandId: 'cmd-zip-auto-acc',
        preview: preview,
        selectedBookId: defaultBookId,
        autoCreateMissingAccounts: true,
      );
      expect(commit.createdAccountCount, 2);

      final assets = await db.select(db.assets).get();
      final cmb = assets.singleWhere((a) => a.name == '招商银行');
      final cmbCredit = assets.singleWhere((a) => a.name == '招行信用卡');
      expect(cmb.type, AssetType.normal);
      expect(cmb.icon, 'builtin:bank.cmb');
      expect(cmbCredit.type, AssetType.credit);
      expect(cmbCredit.icon, 'builtin:bank.cmb');
      // -100.00 - 200.00 - 2.00 = -302.00
      expect(cmb.balanceMinor, BigInt.from(-30200));
      expect(cmbCredit.balanceMinor, BigInt.from(20000));

      final batchRecs = await (db.select(
        db.records,
      )..where((t) => t.platformId.equals(commit.batchId))).get();
      final expRec = batchRecs.singleWhere((r) => r.type == RecordType.expense);
      final imgNames = expRec.images!.split(',');
      expect(imgNames, hasLength(2));
      final batchOnlyFileName = imgNames.firstWhere((n) => n != sharedFileName);
      expect(
        await File(p.join(attachDir.path, batchOnlyFileName)).exists(),
        isTrue,
      );

      await csvService.undoBatch(
        commandId: 'cmd-zip-undo',
        batchId: commit.batchId,
      );
      expect((await getAsset(db, cmb.id)).balanceMinor, BigInt.zero);
      expect((await getAsset(db, cmbCredit.id)).balanceMinor, BigInt.zero);
      expect(
        await File(p.join(attachDir.path, batchOnlyFileName)).exists(),
        isFalse,
      );
      expect(
        await File(p.join(attachDir.path, sharedFileName)).exists(),
        isTrue,
      );

      // Rejects .json and legacy third-party backup extensions cleanly
      for (final badName in const [
        'bills.json',
        'backup.penny',
        'export.yi2a',
        'records.db',
      ]) {
        await expectLater(
          csvService.previewImport(
            fileName: badName,
            bytes: Uint8List.fromList(utf8.encode('{"a":1}')),
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.message,
              'message',
              '不支持的文件格式，仅支持 .csv、.xlsx、.xls、.zip',
            ),
          ),
        );
      }
    },
  );

  test(
    'historical batch undo compatibility: reverses type=3 reimbursable + type=15 receipt, negative refund children, transfer fees, and type=5..8/10 debt records to zero drift',
    () async {
      final (db, ledger, csvService, _) = await openTestEnv();
      final healthService = DataHealthService(db);

      final bankId = await ledger.createAsset(
        commandId: 'hist-mk-bank',
        name: '招商银行',
        initial: Money.minor(BigInt.from(500000)), // 5000.00
      );
      final cardId = await ledger.createAsset(
        commandId: 'hist-mk-card',
        name: '招行信用卡',
        type: AssetType.credit,
        initial: Money.zero(),
        limit: Money.minor(BigInt.from(2000000)),
      );
      final cats = await db.select(db.recordCategories).get();
      final expCatId = cats.firstWhere((c) => c.type == 0).id;
      final t0 = DateTime(2026, 2, 10, 10).millisecondsSinceEpoch;

      // Seed a surviving manual expense outside the historical batch (100.00 -> bank = 4900.00)
      final manualRecId = await ledger.saveRecord(
        commandId: 'hist-manual-exp',
        draft: RecordDraft(
          bookId: defaultBookId,
          type: RecordType.expense,
          money: Money.minor(BigInt.from(10000)),
          recordTime: t0 - 3600000,
          categoryId: expCatId,
          assetId: bankId,
          remark: '导入前手工支出',
        ),
      );

      // Seed a pre-existing debt account (`借出` 1000.00 collected 400.00 -> remaining 600.00)
      final debtLoanInfo = LoanInfo(
        schemaVersion: 2,
        startDate: t0,
        endDate: noRef,
        totalDebtMoneyMinor: BigInt.from(100000),
        manualSettled: false,
        positionsUpdatedAtMs: t0,
      );
      final debtId = await db
          .into(db.assets)
          .insert(
            AssetsCompanion.insert(
              name: '历史借出项目',
              balanceMinor: BigInt.from(60000),
              initMoneyMinor: BigInt.from(100000),
              type: AssetType.debt,
              subType: const Value(AssetType.debtLend),
              createDate: t0,
              status: const Value(AssetStatus.active),
              isEffectiveAsset: const Value(1),
              loanInfo: Value(debtLoanInfo.encode()),
            ),
          );

      // Seed historical batch header
      final histBatchId = await db
          .into(db.importPlatforms)
          .insert(
            ImportPlatformsCompanion.insert(
              platform: '历史导入批次',
              importRecordCount: 8,
              importCategoryCount: 0,
              importTime: t0,
            ),
          );

      // Historical batch rows on `bankId` & `cardId`:
      // 1. Expense 120.00 (-12000) + negative refund child -30.00 (+3000) => net -9000 on bank
      // 2. Reimbursable 200.00 (-20000 on fromAssetId=bank) + reimburseReceipt 80.00 (+8000 on bank) => net -12000 on bank
      // 3. Transfer 300.00 (-30000 bank, +30000 card) + fee 2.00 (-200 bank) => net -30200 bank, +30000 card
      // 4. Debt lendOut 1000.00 (-100000 bank), collect 400.00 (+40000 bank), debtInterest income 15.00 (+1500 bank) => net -58500 bank
      // Total batch delta on bank = -9000 - 12000 - 30200 - 58500 = -109700 => bank = 490000 - 109700 = 380300
      final expRel = RecordRelations()
        ..refunds = BillLinks(
          children: [
            LinkedBill(billId: 'hist-rf-1', amount: BigInt.from(3000)),
          ],
        );
      final rfRel = RecordRelations()
        ..refunds = const BillLinks(originId: 'hist-exp-1');
      final rbRel = RecordRelations()
        ..reimbursements = BillLinks(
          children: [
            LinkedBill(billId: 'hist-rr-1', amount: BigInt.from(8000)),
          ],
        );
      final rrRel = RecordRelations()
        ..reimbursements = const BillLinks(originId: 'hist-rb-1');
      final trRel = RecordRelations()
        ..transferFee = const TransferFeeLink(
          feeFromTarget: false,
          repay: true,
        );
      final feeRel = RecordRelations()
        ..transferFee = const TransferFeeLink(
          feeFromTarget: false,
          repay: true,
          parentId: 'hist-tr-1',
        );

      await db.batch((b) {
        b.insertAll(db.records, [
          RecordsCompanion.insert(
            recordId: 'hist-exp-1',
            type: RecordType.expense,
            moneyMinor: BigInt.from(12000),
            recordTime: t0 + 1000,
            recordCatId: Value(expCatId),
            assetId: Value(bankId),
            accountBookId: defaultBookId,
            platformId: Value(histBatchId),
            relInfo: Value(expRel.encode()),
          ),
          RecordsCompanion.insert(
            recordId: 'hist-rf-1',
            type: RecordType.expense,
            moneyMinor: BigInt.from(-3000),
            recordTime: t0 + 1001,
            recordCatId: Value(expCatId),
            assetId: Value(bankId),
            accountBookId: defaultBookId,
            platformId: Value(histBatchId),
            relInfo: Value(rfRel.encode()),
          ),
          RecordsCompanion.insert(
            recordId: 'hist-rb-1',
            type: RecordType.reimbursable,
            moneyMinor: BigInt.from(20000),
            recordTime: t0 + 2000,
            recordCatId: Value(expCatId),
            fromAssetId: Value(bankId),
            accountBookId: defaultBookId,
            platformId: Value(histBatchId),
            relInfo: Value(rbRel.encode()),
          ),
          RecordsCompanion.insert(
            recordId: 'hist-rr-1',
            type: RecordType.reimburseReceipt,
            subType: const Value(RecordDirection.income),
            moneyMinor: BigInt.from(8000),
            recordTime: t0 + 2001,
            recordCatId: Value(expCatId),
            assetId: Value(bankId),
            accountBookId: defaultBookId,
            platformId: Value(histBatchId),
            relInfo: Value(rrRel.encode()),
          ),
          RecordsCompanion.insert(
            recordId: 'hist-tr-1',
            type: RecordType.transfer,
            moneyMinor: BigInt.from(30000),
            recordTime: t0 + 3000,
            fromAssetId: Value(bankId),
            toAssetId: Value(cardId),
            accountBookId: defaultBookId,
            platformId: Value(histBatchId),
            relInfo: Value(trRel.encode()),
          ),
          RecordsCompanion.insert(
            recordId: 'hist-fee-1',
            type: RecordType.fee,
            subType: const Value(RecordDirection.expense),
            moneyMinor: BigInt.from(200),
            recordTime: t0 + 3001,
            assetId: Value(bankId),
            accountBookId: defaultBookId,
            platformId: Value(histBatchId),
            relInfo: Value(feeRel.encode()),
          ),
          RecordsCompanion.insert(
            recordId: 'hist-debt-lend',
            type: RecordType.lendOut,
            subType: const Value(RecordDirection.expense),
            moneyMinor: BigInt.from(100000),
            recordTime: t0 + 4000,
            fromAssetId: Value(bankId),
            toAssetId: Value(debtId),
            accountBookId: defaultBookId,
            platformId: Value(histBatchId),
          ),
          RecordsCompanion.insert(
            recordId: 'hist-debt-collect',
            type: RecordType.collect,
            subType: const Value(RecordDirection.income),
            moneyMinor: BigInt.from(40000),
            recordTime: t0 + 5000,
            fromAssetId: Value(debtId),
            toAssetId: Value(bankId),
            accountBookId: defaultBookId,
            platformId: Value(histBatchId),
          ),
          RecordsCompanion.insert(
            recordId: 'hist-debt-int',
            type: RecordType.debtInterest,
            subType: const Value(RecordDirection.income),
            moneyMinor: BigInt.from(1500),
            recordTime: t0 + 6000,
            fromAssetId: Value(debtId),
            toAssetId: Value(bankId),
            accountBookId: defaultBookId,
            platformId: Value(histBatchId),
          ),
        ]);
      });

      await (db.update(db.assets)..where((t) => t.id.equals(bankId))).write(
        AssetsCompanion(balanceMinor: Value(BigInt.from(380300))),
      );
      await (db.update(db.assets)..where((t) => t.id.equals(cardId))).write(
        AssetsCompanion(balanceMinor: Value(BigInt.from(30000))),
      );

      final preHealth = await healthService.checkHealth();
      expect(preHealth.errorCount, 0);
      expect(preHealth.warningCount, 0);

      // Undo the historical batch: balances & debt principal must return to exact pre-batch state!
      await csvService.undoBatch(
        commandId: 'cmd-undo-hist-batch',
        batchId: histBatchId,
      );

      expect((await getAsset(db, bankId)).balanceMinor, BigInt.from(490000));
      expect((await getAsset(db, cardId)).balanceMinor, BigInt.zero);
      expect((await getAsset(db, debtId)).balanceMinor, BigInt.zero);

      final postHealth = await healthService.checkHealth();
      expect(postHealth.errorCount, 0);
      expect(postHealth.warningCount, 0);

      final remainingRecs = await db.select(db.records).get();
      expect(remainingRecs.map((r) => r.recordId), [manualRecId]);
    },
  );

  test(
    '15-column CSV export, import, DataHealth check, and undoBatch round-trip discounted transfers & full-waiver coupons',
    () async {
      final (db, ledger, csvService, _) = await openTestEnv();
      final debitId = await ledger.createAsset(
        commandId: 'mk-debit-disc',
        name: '工资卡',
        initial: Money.parse('3000.00'),
      );
      final cardId = await ledger.createAsset(
        commandId: 'mk-card-disc',
        name: '白金信用卡',
        type: AssetType.credit,
        initial: Money.parse('-1100.00'),
        limit: Money.parse('20000.00'),
      );

      await ledger.saveRecord(
        commandId: 'seed-tx-partial',
        draft: RecordDraft(
          type: RecordType.transfer,
          money: Money.parse('998.00'),
          discount: Money.parse('2.00'),
          bookId: defaultBookId,
          recordTime: DateTime(2026, 5, 10, 12, 0).millisecondsSinceEpoch,
          fromAssetId: debitId,
          toAssetId: cardId,
          remark: '立减2元',
        ),
      );
      await ledger.saveRecord(
        commandId: 'seed-tx-free',
        draft: RecordDraft(
          type: RecordType.transfer,
          money: Money.parse('0.00'),
          discount: Money.parse('100.00'),
          bookId: defaultBookId,
          recordTime: DateTime(2026, 5, 11, 12, 0).millisecondsSinceEpoch,
          fromAssetId: debitId,
          toAssetId: cardId,
          remark: '免单券100元',
        ),
      );

      final exported = await csvService.exportCsv(bookId: defaultBookId);
      expect(exported.exportedCount, 2);

      // Re-import into a clean second DB with matching accounts
      final (db2, ledger2, csvService2, _) = await openTestEnv();
      final debit2 = await ledger2.createAsset(
        commandId: 'mk-debit-2',
        name: '工资卡',
        initial: Money.parse('3000.00'),
      );
      final card2 = await ledger2.createAsset(
        commandId: 'mk-card-2',
        name: '白金信用卡',
        type: AssetType.credit,
        initial: Money.parse('-1100.00'),
        limit: Money.parse('20000.00'),
      );

      final preview = await csvService2.previewImport(
        fileName: exported.suggestedFileName,
        bytes: exported.bytes,
        targetBookId: defaultBookId,
      );
      expect(preview.failRows, isEmpty);
      expect(preview.validRows, hasLength(2));

      final commit = await csvService2.commitImport(
        commandId: 'imp-tx-disc',
        preview: preview,
        selectedBookId: defaultBookId,
      );
      expect(commit.importedBillCount, 2);
      // 3000.00 - 998.00 - 0.00 = 2002.00; -1100.00 + 1000.00 + 100.00 = 0.00
      expect((await getAsset(db2, debit2)).balanceMinor, BigInt.from(200200));
      expect((await getAsset(db2, card2)).balanceMinor, BigInt.zero);

      final health = await DataHealthService(db2).checkHealth();
      expect(health.errorCount, 0);
      expect(health.warningCount, 0);

      await csvService2.undoBatch(
        commandId: 'undo-tx-disc',
        batchId: commit.batchId,
      );
      expect((await getAsset(db2, debit2)).balanceMinor, BigInt.from(300000));
      expect((await getAsset(db2, card2)).balanceMinor, BigInt.from(-110000));
    },
  );

  test(
    'P3-03: strong vs weak currency inference prevents transfer account2 weak fallback from overriding explicit HKD on split target-fee row',
    () async {
      final (db, _, csvService, _) = await openTestEnv();
      await CurrencyService(db).saveCurrency(
        commandId: 'seed-hkd-p3-03',
        code: 'HKD',
        name: '港币',
        symbol: r'HK$',
        price: '0.92',
      );
      await CurrencyService(db).saveCurrency(
        commandId: 'seed-usd-p3-03',
        code: 'USD',
        name: '美元',
        symbol: r'$',
        price: '7.20',
      );

      final csvText = [
        '日期,类型,账本,一级分类,二级分类,金额,币种,账户,账户2,备注,标签,手续费,优惠,不计预算,不计收支',
        '2026-06-01 10:00:00,转账,日常账本,,,1000.00,CNY,内地卡,香港卡,跨境汇款,,,0,否,否',
        '2026-06-01 10:00:01,支出,日常账本,其他,,20.00,HKD,香港卡,,入账手续费,,,0,否,否',
        '2026-06-02 10:00:00,转账,日常账本,,,100.00,USD,美金源户,美金目标户,美元互转,,,0,否,否',
      ].join('\n');

      final preview = await csvService.previewImport(
        fileName: 'p3_03_currency_priority.csv',
        bytes: Uint8List.fromList(utf8.encode(csvText)),
        targetBookId: defaultBookId,
        autoCreateMissingAccounts: true,
      );
      expect(preview.failRows, isEmpty);
      expect(preview.validRows, hasLength(3));

      final commit = await csvService.commitImport(
        commandId: 'imp-p3-03',
        preview: preview,
        selectedBookId: defaultBookId,
        autoCreateMissingAccounts: true,
      );
      expect(commit.importedBillCount, 3);

      final assets = await db.select(db.assets).get();
      final hkAcc = assets.singleWhere((a) => a.name == '香港卡');
      final cnAcc = assets.singleWhere((a) => a.name == '内地卡');
      final usdDstAcc = assets.singleWhere((a) => a.name == '美金目标户');
      expect(hkAcc.currency, 'HKD');
      expect(cnAcc.currency, isNull); // CNY default
      expect(
        usdDstAcc.currency,
        'USD',
      ); // weak fallback still works when no strong conflict
    },
  );
}

Uint8List _buildZipArchive(Map<String, Uint8List> files) {
  final localBuf = BytesBuilder(copy: false);
  final cdBuf = BytesBuilder(copy: false);
  final rawDeflate = ZLibCodec(raw: true);
  var count = 0;

  void u16(BytesBuilder b, int v) {
    b.addByte(v & 0xFF);
    b.addByte((v >> 8) & 0xFF);
  }

  void u32(BytesBuilder b, int v) {
    b.addByte(v & 0xFF);
    b.addByte((v >> 8) & 0xFF);
    b.addByte((v >> 16) & 0xFF);
    b.addByte((v >> 24) & 0xFF);
  }

  for (final entry in files.entries) {
    final nameBytes = Uint8List.fromList(utf8.encode(entry.key));
    final raw = entry.value;
    final comp = Uint8List.fromList(rawDeflate.encode(raw));
    final localOff = localBuf.length;

    u32(localBuf, 0x04034b50);
    u16(localBuf, 20);
    u16(localBuf, 0x0800);
    u16(localBuf, 8);
    u16(localBuf, 0);
    u16(localBuf, 0);
    u32(localBuf, 0);
    u32(localBuf, comp.length);
    u32(localBuf, raw.length);
    u16(localBuf, nameBytes.length);
    u16(localBuf, 0);
    localBuf.add(nameBytes);
    localBuf.add(comp);

    u32(cdBuf, 0x02014b50);
    u16(cdBuf, 20);
    u16(cdBuf, 20);
    u16(cdBuf, 0x0800);
    u16(cdBuf, 8);
    u16(cdBuf, 0);
    u16(cdBuf, 0);
    u32(cdBuf, 0);
    u32(cdBuf, comp.length);
    u32(cdBuf, raw.length);
    u16(cdBuf, nameBytes.length);
    u16(cdBuf, 0);
    u16(cdBuf, 0);
    u16(cdBuf, 0);
    u16(cdBuf, 0);
    u32(cdBuf, 0);
    u32(cdBuf, localOff);
    cdBuf.add(nameBytes);
    count++;
  }

  final cdOff = localBuf.length;
  final cdBytes = cdBuf.takeBytes();
  localBuf.add(cdBytes);

  u32(localBuf, 0x06054b50);
  u16(localBuf, 0);
  u16(localBuf, 0);
  u16(localBuf, count);
  u16(localBuf, count);
  u32(localBuf, cdBytes.length);
  u32(localBuf, cdOff);
  u16(localBuf, 0);
  return localBuf.takeBytes();
}
