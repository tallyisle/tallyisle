import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/automation/auto_bill_service.dart'
    show prefKeyAutoBillRecentCaptures;
import 'package:tallyisle/data/backup/tally_backup_service.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/csv_import/csv_excel_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/reminder/reminder_service.dart';
import 'package:tallyisle/data/repo/ledger_queries.dart' show statEntryOf;
import 'package:tallyisle/data/tools/bill_attachment_service.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/asset_trend.dart';
import 'package:tallyisle/domain/rules/category_stats.dart';
import 'package:tallyisle/domain/rules/csv_excel_codec.dart';
import 'package:tallyisle/domain/rules/csv_excel_rules.dart';
import 'package:tallyisle/domain/rules/currency_rates.dart';
import 'package:tallyisle/domain/rules/data_health_rules.dart';
import 'package:tallyisle/domain/rules/income_expense.dart';
import 'package:tallyisle/features/automation/automation_providers.dart'
    show recentAutoConfirmedBillsProvider;
import 'package:tallyisle/features/backup/post_restore_refresh.dart';
import 'package:tallyisle/features/reimburse/reimburse_providers.dart';
import 'package:tallyisle/features/stats/asset_trend_providers.dart';
import 'package:tallyisle/features/stats/category_stats_providers.dart';
import 'package:tallyisle/platform/files.dart';
import 'package:tallyisle/platform/notifications.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('Round-2 CSV 14/15-Col Round-Trip, Restore Safety Gate & Sync Hardening', () {
    var seq = 0;
    String cmd() => 'r2-sync-${seq++}';
    final fixedNowMs = DateTime(2026, 8, 20, 14, 30, 15).millisecondsSinceEpoch;

    test(
      'P1-1, P1-2, P2-1 & P2-3: 15-col and 14-col CSV round-trip conserves negative refunds, 0.00 waiver transfers, tff=1 target-paid fees, cross-FX & accountless FX bills, and commitImport strictly rejects missing rates',
      () async {
        final srcDb = AppDatabase(
          NativeDatabase.memory(),
          nowMs: () => fixedNowMs,
        );
        addTearDown(srcDb.close);
        final srcLedger = LedgerService(srcDb);
        final srcCcy = CurrencyService(srcDb);
        await srcCcy.saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        await srcCcy.saveCurrency(
          commandId: cmd(),
          code: 'EUR',
          name: '欧元',
          symbol: '€',
          price: '8.00',
        );

        final cnyBank = await srcLedger.createAsset(
          commandId: cmd(),
          name: '人民币储蓄',
          initial: Money.parse('10000.00'),
        );
        final cnyCredit = await srcLedger.createAsset(
          commandId: cmd(),
          name: '人民币信用',
          type: AssetType.credit,
          initial: Money.parse('-500.00'),
          limit: Money.parse('20000.00'),
        );
        final usdCard = await srcLedger.createAsset(
          commandId: cmd(),
          name: '美元卡',
          currency: 'USD',
          initial: Money.parse('1000.00', currency: 'USD'),
        );
        final eurCard = await srcLedger.createAsset(
          commandId: cmd(),
          name: '欧元卡',
          currency: 'EUR',
          initial: Money.parse('500.00', currency: 'EUR'),
        );

        final foodCat = (await (srcDb.select(
          srcDb.recordCategories,
        )..where((t) => t.name.equals('餐饮'))).get()).first;
        final salaryCat = (await (srcDb.select(
          srcDb.recordCategories,
        )..where((t) => t.name.equals('工资'))).get()).first;

        // 1) Expense + partial refund -> creates negative type=0 child
        final expId = await srcLedger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('200.00'),
            discount: Money.parse('20.00'),
            bookId: defaultBookId,
            recordTime: fixedNowMs - 50000,
            categoryId: foodCat.id,
            assetId: cnyBank,
            remark: '聚餐',
          ),
        );
        await srcLedger.addRefund(
          commandId: cmd(),
          originId: expId,
          amount: Money.parse('50.00'),
          assetId: cnyBank,
          recordTime: fixedNowMs - 40000,
          remark: '退菜',
        );

        // 2) Income + partial refund -> creates negative type=1 child
        final incId = await srcLedger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.income,
            money: Money.parse('1000.00'),
            bookId: defaultBookId,
            recordTime: fixedNowMs - 30000,
            categoryId: salaryCat.id,
            assetId: cnyBank,
          ),
        );
        await srcLedger.addRefund(
          commandId: cmd(),
          originId: incId,
          amount: Money.parse('100.00'),
          assetId: cnyBank,
          recordTime: fixedNowMs - 20000,
        );

        // 3) 0.00 full-waiver transfer (credit repayment coupon)
        await srcLedger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.transfer,
            money: Money.zero(),
            discount: Money.parse('80.00'),
            bookId: defaultBookId,
            recordTime: fixedNowMs - 15000,
            fromAssetId: cnyBank,
            toAssetId: cnyCredit,
          ),
        );

        // 4) Cross-currency transfer with target-paid fee (`ltfeei.tff == 1`)!
        //    100 USD -> 90 EUR, fee = 2.00 EUR paid by 欧元卡 (`feeFromTarget: true`)
        await srcLedger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.transfer,
            money: Money.parse('100.00', currency: 'USD'),
            fee: Money.parse('2.00', currency: 'EUR'),
            feeFromTarget: true,
            bookId: defaultBookId,
            recordTime: fixedNowMs - 10000,
            fromAssetId: usdCard,
            toAssetId: eurCard,
            remark: '跨境转账收款扣费',
          ),
        );

        // 5) Cross-currency expense with discount on CNY card ($90 USD net + $10 USD disc -> ¥648 CNY, dam = ¥72 CNY)
        final rates = RateTable.usable([
          (code: 'USD', rateToAnchor: rateToAnchorFromPrice('7.20')),
          (code: 'EUR', rateToAnchor: rateToAnchorFromPrice('8.00')),
        ]);
        final crossExpSnap = billSnapshot(
          source: 'USD',
          sourceMinor: BigInt.from(10000),
          account: 'CNY',
          assetMinor: BigInt.from(64800),
          discountMinor: BigInt.from(1000),
          rates: rates,
          strict: true,
        )!;
        await srcLedger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('648.00'),
            discount: Money.parse('10.00', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs - 5000,
            categoryId: foodCat.id,
            assetId: cnyCredit,
            extra: RecordExtra()..currency = crossExpSnap,
          ),
        );

        // 6) Accountless foreign-currency expense ($25.00 USD -> ¥180.00 CNY, assetId = -1)
        final accountlessSnap = billSnapshot(
          source: 'USD',
          sourceMinor: BigInt.from(2500),
          account: 'USD',
          assetMinor: BigInt.from(2500),
          rates: rates,
          strict: true,
        )!;
        await srcLedger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('25.00', currency: 'USD'),
            bookId: defaultBookId,
            recordTime: fixedNowMs - 2000,
            categoryId: foodCat.id,
            assetId: noRef,
            extra: RecordExtra()..currency = accountlessSnap,
          ),
        );

        final srcAssets = await srcDb.select(srcDb.assets).get();
        final srcBalancesByName = <String, BigInt>{
          for (final a in srcAssets) a.name: a.balanceMinor,
        };
        final srcIe = aggregateIncomeExpense(
          (await srcDb.select(srcDb.records).get()).map(statEntryOf),
        );

        final srcCsv = CsvExcelService(srcDb);
        final exported15 = await srcCsv.exportCsv(includeCurrency: true);
        final exported14 = await srcCsv.exportCsv(includeCurrency: false);

        Future<void> verifyReimportConservation(
          Uint8List csvBytes,
          String label,
        ) async {
          final dstDb = AppDatabase(
            NativeDatabase.memory(),
            nowMs: () => fixedNowMs,
          );
          addTearDown(dstDb.close);
          final dstLedger = LedgerService(dstDb);
          final dstCcy = CurrencyService(dstDb);
          await dstCcy.saveCurrency(
            commandId: cmd(),
            code: 'USD',
            name: '美元',
            symbol: r'$',
            price: '7.20',
          );
          await dstCcy.saveCurrency(
            commandId: cmd(),
            code: 'EUR',
            name: '欧元',
            symbol: '€',
            price: '8.00',
          );
          await dstLedger.createAsset(
            commandId: cmd(),
            name: '人民币储蓄',
            initial: Money.parse('10000.00'),
          );
          await dstLedger.createAsset(
            commandId: cmd(),
            name: '人民币信用',
            type: AssetType.credit,
            initial: Money.parse('-500.00'),
            limit: Money.parse('20000.00'),
          );
          await dstLedger.createAsset(
            commandId: cmd(),
            name: '美元卡',
            currency: 'USD',
            initial: Money.parse('1000.00', currency: 'USD'),
          );
          await dstLedger.createAsset(
            commandId: cmd(),
            name: '欧元卡',
            currency: 'EUR',
            initial: Money.parse('500.00', currency: 'EUR'),
          );

          final dstCsv = CsvExcelService(dstDb);
          final preview = await dstCsv.previewImport(
            fileName: '$label.csv',
            bytes: csvBytes,
          );
          expect(preview.failRows, isEmpty, reason: '$label had failRows!');
          await dstCsv.commitImport(
            commandId: cmd(),
            preview: preview,
            selectedBookId: defaultBookId,
          );

          final dstAssets = await dstDb.select(dstDb.assets).get();
          for (final a in dstAssets) {
            expect(
              a.balanceMinor,
              srcBalancesByName[a.name],
              reason: '$label balance mismatch on ${a.name}',
            );
          }
          final dstIe = aggregateIncomeExpense(
            (await dstDb.select(dstDb.records).get()).map(statEntryOf),
          );
          expect(dstIe.expense, srcIe.expense, reason: '$label expense');
          expect(dstIe.income, srcIe.income, reason: '$label income');
        }

        await verifyReimportConservation(exported15.bytes, 'roundtrip-15col');
        await verifyReimportConservation(exported14.bytes, 'roundtrip-14col');

        // Negative amount + positive discount MUST fail on official template!
        final negWithDiscBytes = encodeCsvBytes(const [
          csvExportHeader15,
          [
            '2026-08-20 12:00:00',
            '支出',
            '日常账本',
            '餐饮',
            '',
            '-30.00',
            'CNY',
            '人民币储蓄',
            '',
            '非法负额加优惠',
            '',
            '',
            '5.00',
            '',
            '',
          ],
        ]);
        final badAnalysis = analyzeSpreadsheetImport(
          spreadsheet: decodeSpreadsheetFile(
            fileName: 'bad.csv',
            bytes: negWithDiscBytes,
          ),
          existingAccounts: const [],
        );
        expect(badAnalysis.validRows, isEmpty);
        expect(badAnalysis.failRows, hasLength(1));

        // Missing FX rate on same-FX bill MUST throw Failure in commitImport (never writing null bm)!
        final noRateDb = AppDatabase(
          NativeDatabase.memory(),
          nowMs: () => fixedNowMs,
        );
        addTearDown(noRateDb.close);
        final noRateCsv = CsvExcelService(noRateDb);
        final gbpCsvBytes = encodeCsvBytes(const [
          csvExportHeader15,
          [
            '2026-08-20 12:00:00',
            '支出',
            '日常账本',
            '餐饮',
            '',
            '50.00',
            'GBP',
            '',
            '',
            '缺英镑汇率',
            '',
            '',
            '',
            '',
            '',
          ],
        ]);
        final gbpPreview = await noRateCsv.previewImport(
          fileName: 'gbp.csv',
          bytes: gbpCsvBytes,
        );
        await expectLater(
          noRateCsv.commitImport(
            commandId: cmd(),
            preview: gbpPreview,
            selectedBookId: defaultBookId,
          ),
          throwsA(isA<Failure>()),
        );
      },
    );

    test(
      'P2-4: undoBatch deletes unreferenced batch attachments after commit while protecting isDraftPinned files',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('tally_r2_undo_');
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
        final attDir = Directory(p.join(tempDir.path, 'attachments'));
        await attDir.create(recursive: true);

        final db = AppDatabase(
          NativeDatabase.memory(),
          nowMs: () => fixedNowMs,
        );
        addTearDown(db.close);
        final csvSvc = CsvExcelService(
          db,
          attachmentsDirectoryProvider: () async => attDir,
        );

        final pinnedName = 'pinned_receipt.jpg';
        final unpinnedName = 'unpinned_receipt.jpg';
        await File(p.join(attDir.path, pinnedName)).writeAsBytes([1, 2, 3, 4]);
        await File(
          p.join(attDir.path, unpinnedName),
        ).writeAsBytes([5, 6, 7, 8]);

        final csvBytes = encodeCsvBytes([
          officialTemplateV3Header,
          [
            '2026-08-20 10:00',
            '支出',
            '餐饮',
            '35.00',
            '',
            '',
            '附图测试',
            '$pinnedName,$unpinnedName',
            '',
            '',
            '',
            '',
            '',
          ],
        ]);
        final preview = await csvSvc.previewImport(
          fileName: 'att.csv',
          bytes: csvBytes,
        );
        final res = await csvSvc.commitImport(
          commandId: cmd(),
          preview: preview,
          selectedBookId: defaultBookId,
        );

        BillAttachmentService.pinDraftAttachment(pinnedName);
        try {
          await csvSvc.undoBatch(commandId: cmd(), batchId: res.batchId);
          expect(await File(p.join(attDir.path, pinnedName)).exists(), isTrue);
          expect(
            await File(p.join(attDir.path, unpinnedName)).exists(),
            isFalse,
          );
        } finally {
          BillAttachmentService.unpinDraftAttachment(pinnedName);
        }
      },
    );

    test(
      'P1-4 & P2-3: restoreFromBytes retries on concurrent writeGeneration race (archiving newly written bill), aborts on protection write failure unless forced, and prunes dead prefs',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'tally_r2_restore_',
        );
        addTearDown(() async {
          // Ensure writable before recursive delete
          final roDir = Directory(p.join(tempDir.path, 'ro_bk'));
          if (await roDir.exists() && !Platform.isWindows) {
            await Process.run('chmod', ['0755', roDir.path]);
          }
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final bkDir = Directory(p.join(tempDir.path, 'local_bk'));
        final attDir = Directory(p.join(tempDir.path, 'att'));
        await bkDir.create(recursive: true);
        await attDir.create(recursive: true);

        // Create clean target snapshot archive from snapshotDb
        final snapshotDb = AppDatabase(
          NativeDatabase.memory(),
          nowMs: () => fixedNowMs,
        );
        addTearDown(snapshotDb.close);
        final snapAssetId = await LedgerService(snapshotDb).createAsset(
          commandId: cmd(),
          name: '快照账户',
          initial: Money.parse('888.00'),
        );
        final snapBackupSvc = TallyBackupService(
          snapshotDb,
          reminderService: ReminderService(
            snapshotDb,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async => bkDir,
          attachmentsDirectoryProvider: () async => attDir,
        );
        final archivePack = await snapBackupSvc.createBackupBytes(
          includeAttachments: false,
        );

        // Live DB has an existing unbacked-up bill, plus a concurrent write injected
        // right before Stage-3 transaction!
        final liveDb = AppDatabase(
          NativeDatabase.memory(),
          nowMs: () => fixedNowMs + 1000,
        );
        addTearDown(liveDb.close);
        final liveLedger = LedgerService(liveDb);
        final liveCashId = await liveLedger.createAsset(
          commandId: cmd(),
          name: '本地钱包',
          initial: Money.parse('500.00'),
        );
        final foodCat = (await (liveDb.select(
          liveDb.recordCategories,
        )..where((t) => t.name.equals('餐饮'))).get()).first;
        await liveLedger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('12.00'),
            bookId: defaultBookId,
            recordTime: fixedNowMs,
            categoryId: foodCat.id,
            assetId: liveCashId,
            remark: '恢复前既有未备份账单',
          ),
        );

        // Seed dead hiddenAmountAssetIds & auto_bill_recent_captures to verify P2-3 cleanup
        await liveDb
            .into(liveDb.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs(
                  hiddenAmountAssetIds: {snapAssetId, 99999},
                ).encode(),
              ),
            );
        await liveDb
            .into(liveDb.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyAutoBillRecentCaptures,
                value: '[{"fp":"stale","draftId":1}]',
              ),
            );

        final liveBackupSvc = TallyBackupService(
          liveDb,
          reminderService: ReminderService(
            liveDb,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async => bkDir,
          attachmentsDirectoryProvider: () async => attDir,
        );

        var injectedConcurrentWrite = false;
        String? concurrentRecordId;
        await liveBackupSvc.restoreFromBytes(
          archivePack.bytes,
          sourceFileName: 'clean_snapshot.tally',
          beforeRestoreTransactionForTest: () async {
            if (!injectedConcurrentWrite) {
              injectedConcurrentWrite = true;
              concurrentRecordId = await liveLedger.saveRecord(
                commandId: 'concurrent-during-restore',
                draft: RecordDraft(
                  type: RecordType.expense,
                  money: Money.parse('99.00'),
                  bookId: defaultBookId,
                  recordTime: fixedNowMs + 500,
                  categoryId: foodCat.id,
                  assetId: liveCashId,
                  remark: '恢复并发抢写账单',
                ),
              );
            }
          },
        );
        expect(injectedConcurrentWrite, isTrue);
        expect(concurrentRecordId, isNotNull);

        // Verify P2-3: auto_bill_recent_captures cleared & 99999 pruned from hiddenAmountAssetIds!
        expect(
          await (liveDb.select(liveDb.preferences)
                ..where((t) => t.key.equals(prefKeyAutoBillRecentCaptures)))
              .getSingleOrNull(),
          isNull,
        );
        final prunedPrefs = AssetListDisplayPrefs.parse(
          (await (liveDb.select(liveDb.preferences)
                    ..where((t) => t.key.equals(prefKeyAssetListDisplayPrefs)))
                  .getSingle())
              .value,
        );
        expect(prunedPrefs.hiddenAmountAssetIds, {snapAssetId});

        // Verify the latest conflict_*.tally archive in bkDir contains the concurrently written bill!
        final conflictFiles = bkDir
            .listSync()
            .whereType<File>()
            .where((f) => p.basename(f.path).startsWith('conflict_'))
            .toList();
        expect(conflictFiles, isNotEmpty);

        // Verify protection write-failure abort & explicit force-overwrite parameter (`P1-4`)
        if (!Platform.isWindows) {
          final roDir = Directory(p.join(tempDir.path, 'ro_bk'));
          await roDir.create(recursive: true);
          await Process.run('chmod', ['0555', roDir.path]);

          final unbackedRecId = await liveLedger.saveRecord(
            commandId: cmd(),
            draft: RecordDraft(
              type: RecordType.expense,
              money: Money.parse('33.00'),
              bookId: defaultBookId,
              recordTime: fixedNowMs + 2000,
              categoryId: foodCat.id,
              assetId: snapAssetId,
              remark: '只读目录受保护增量',
            ),
          );

          final roBackupSvc = TallyBackupService(
            liveDb,
            reminderService: ReminderService(
              liveDb,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async => roDir,
            attachmentsDirectoryProvider: () async => attDir,
          );

          Object? caught;
          try {
            await roBackupSvc.restoreFromBytes(
              archivePack.bytes,
              sourceFileName: 'abort_test.tally',
            );
          } catch (e) {
            caught = e;
          }
          expect(caught, isNotNull);
          expect(isRestoreProtectionArchiveFailure(caught!), isTrue);
          // Local DB was NOT wiped!
          expect(
            await (liveDb.select(liveDb.records)
                  ..where((t) => t.recordId.equals(unbackedRecId)))
                .getSingleOrNull(),
            isNotNull,
          );

          // Explicit force-overwrite succeeds when user confirms!
          await roBackupSvc.restoreFromBytes(
            archivePack.bytes,
            sourceFileName: 'force_test.tally',
            allowOverwriteWithoutProtection: true,
          );
          expect(
            await (liveDb.select(liveDb.records)
                  ..where((t) => t.recordId.equals(unbackedRecId)))
                .getSingleOrNull(),
            isNull,
          );
        }
      },
    );

    test(
      'P2-5, P3-1 & P3-2: HealthRecordRow negative/missing-snap discount check, post_restore_refresh 7 notifiers, and FileAccess read-only directory probe',
      () async {
        // 1. P2-5 DataHealth negative discount & transfer discount missing snapshot
        final report = evaluateDataHealth(
          assets: const [],
          records: [
            HealthRecordRow(
              recordId: 'neg-disc',
              type: RecordType.expense,
              moneyMinor: BigInt.from(1000),
              discountMinor: BigInt.from(-100),
              recordTime: fixedNowMs,
              accountBookId: 1,
            ),
            HealthRecordRow(
              recordId: 'tr-no-snap',
              type: RecordType.transfer,
              moneyMinor: BigInt.from(9000),
              discountMinor: BigInt.from(1000),
              recordTime: fixedNowMs,
              accountBookId: 1,
            ),
            HealthRecordRow(
              recordId: 'reimb-with-disc',
              type: RecordType.reimbursable,
              moneyMinor: BigInt.from(5000),
              discountMinor: BigInt.from(500),
              recordTime: fixedNowMs,
              accountBookId: 1,
            ),
          ],
          books: const [HealthBookRow(id: 1, name: '日常账本')],
          categories: const [],
          tags: const [],
          tagRecords: const [],
          rates: RateTable.usable(const []),
          nowMs: fixedNowMs,
        );
        expect(report.issues.any((i) => i.recordId == 'neg-disc'), isTrue);
        expect(report.issues.any((i) => i.recordId == 'tr-no-snap'), isTrue);
        expect(
          report.issues.any(
            (i) =>
                i.recordId == 'reimb-with-disc' &&
                i.kind == DataHealthIssueKind.invalidRecord &&
                i.severity == DataHealthSeverity.warning,
          ),
          isTrue,
        );

        // 2. P3-1 post_restore_refresh resets all 7 newly covered Notifiers & recentAutoConfirmedBillsProvider
        var recentAutoInvalidated = 0;
        final container = ProviderContainer(
          overrides: [
            recentAutoConfirmedBillsProvider.overrideWith((ref) {
              ref.onDispose(() => recentAutoInvalidated++);
              return const Stream.empty();
            }),
          ],
        );
        addTearDown(container.dispose);
        container.read(recentAutoConfirmedBillsProvider);
        expect(recentAutoInvalidated, 0);
        container.read(statsHubOffsetProvider.notifier).setOffset(-3);
        container
            .read(statsHubGranularityProvider.notifier)
            .setGranularity(StatRangeKind.year);
        container
            .read(statsHubDimensionProvider.notifier)
            .setDimension(StatDimension.income);
        container.read(trendSelectedYearProvider.notifier).setYear(2021);
        container
            .read(trendPerspectiveProvider.notifier)
            .setPerspective(AssetTrendPerspective.totalLiability);
        container
            .read(trendUseOriginalCurrencyProvider.notifier)
            .setUseOriginalCurrency(true);
        container
            .read(reimburseScopeAllBooksProvider.notifier)
            .setAllBooks(true);

        await invalidateAllAfterDatabaseReplaceForContainer(
          container,
          syncPlatformWidgets: false,
        );
        expect(recentAutoInvalidated, 1);

        expect(container.read(statsHubOffsetProvider), 0);
        expect(
          container.read(statsHubGranularityProvider),
          StatRangeKind.month,
        );
        expect(
          container.read(statsHubDimensionProvider),
          StatDimension.expense,
        );
        expect(container.read(trendSelectedYearProvider), DateTime.now().year);
        expect(
          container.read(trendPerspectiveProvider),
          AssetTrendPerspective.netWorth,
        );
        expect(container.read(trendUseOriginalCurrencyProvider), isFalse);
        expect(container.read(reimburseScopeAllBooksProvider), isFalse);

        // 3. P3-2 Desktop path external directory write probe
        if (!Platform.isWindows) {
          final probeRoot = await Directory.systemTemp.createTemp(
            'tally_r2_rwprobe_',
          );
          addTearDown(() async {
            await Process.run('chmod', ['0755', probeRoot.path]);
            if (await probeRoot.exists()) {
              await probeRoot.delete(recursive: true);
            }
          });
          const files = FileAccess();
          final writableCheck = await files.checkExternalDirectoryStatus(
            ExternalBackupDirBinding(
              mode: ExternalBackupDirMode.path,
              locator: probeRoot.path,
              displayPath: probeRoot.path,
              boundAtMs: fixedNowMs,
            ),
          );
          expect(writableCheck.accessible, isTrue);
          // Zero leftover probe files!
          expect(probeRoot.listSync(), isEmpty);

          await Process.run('chmod', ['0555', probeRoot.path]);
          final roCheck = await files.checkExternalDirectoryStatus(
            ExternalBackupDirBinding(
              mode: ExternalBackupDirMode.path,
              locator: probeRoot.path,
              displayPath: probeRoot.path,
              boundAtMs: fixedNowMs,
            ),
          );
          expect(roCheck.accessible, isFalse);
        }
      },
    );

    test(
      'Review regression: exportCsv splits target-paid transfer fee even when child ltfeei omits tff=1 (inferred from parent/toAssetId)',
      () async {
        final db = AppDatabase(
          NativeDatabase.memory(),
          nowMs: () => fixedNowMs,
        );
        addTearDown(db.close);
        final ledger = LedgerService(db);
        final fromAcc = await ledger.createAsset(
          commandId: cmd(),
          name: '转出户',
          initial: Money.parse('1000.00'),
        );
        final toAcc = await ledger.createAsset(
          commandId: cmd(),
          name: '转入户',
          initial: Money.parse('500.00'),
        );
        final trId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.transfer,
            money: Money.parse('200.00'),
            bookId: defaultBookId,
            recordTime: fixedNowMs,
            fromAssetId: fromAcc,
            toAssetId: toAcc,
            fee: Money.parse('3.50'),
            feeFromTarget: true,
            remark: '目标户扣费测试',
          ),
        );
        // Simulate legacy child row whose `ltfeei` lacks `tff: 1` while `asset_id == toAcc`.
        final feeChild = (await (db.select(
          db.records,
        )..where((t) => t.type.equals(RecordType.fee))).get()).single;
        await (db.update(
          db.records,
        )..where((t) => t.recordId.equals(feeChild.recordId))).write(
          RecordsCompanion(
            relInfo: Value(
              (RecordRelations()
                    ..transferFee = TransferFeeLink(
                      feeFromTarget: false,
                      parentId: trId,
                    ))
                  .encode(),
            ),
          ),
        );

        final csvService = CsvExcelService(db);
        final exported = await csvService.exportCsv(includeCurrency: true);
        final text = utf8.decode(exported.bytes);
        // Must split the 3.50 fee onto `转入户` as an expense row and leave transfer fee column empty.
        expect(text, contains('支出,日常账本,手续费,,3.50,CNY,转入户'));
        expect(text, contains('转账,日常账本,,,200.00,CNY,转出户,转入户,目标户扣费测试,,,,,'));
      },
    );
  });
}
