import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/zip_archive.dart';
import 'package:tallyisle/data/backup/tally_backup_service.dart';
import 'package:tallyisle/data/backup/webdav_client.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/reminder/reminder_service.dart';
import 'package:tallyisle/data/repo/ledger_queries.dart';
import 'package:tallyisle/domain/rules/cloud_sync_rules.dart';
import 'package:tallyisle/domain/rules/tally_backup.dart';
import 'package:tallyisle/domain/rules/tally_backup_crypto.dart';
import 'package:tallyisle/platform/files.dart';
import 'package:tallyisle/platform/notifications.dart';

/// Real loopback HTTP/WebDAV server for end-to-end WebDAV protocol verification.
final class _LoopbackWebDavServer {
  _LoopbackWebDavServer._(this._server);

  final HttpServer _server;
  final Map<String, Uint8List> files = <String, Uint8List>{};
  final Map<String, DateTime> modifiedTimes = <String, DateTime>{};
  final Set<String> collections = <String>{'/dav'};
  final List<String> requestLog = <String>[];
  int _clockTick = 0;

  String expectedUser = 'tally_user';
  String expectedPass = 'secret_token_123';
  bool rejectMoveWith405 = false;
  int? overrideHeadContentLength;
  int? truncateStoredBytesTo;

  String get baseUrl => 'http://127.0.0.1:${_server.port}/dav';

  static Future<_LoopbackWebDavServer> start() async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final dav = _LoopbackWebDavServer._(http);
    http.listen(dav._handleRequest);
    return dav;
  }

  Future<void> close() => _server.close(force: true);

  bool _checkBasicAuth(HttpRequest req) {
    final header = req.headers.value(HttpHeaders.authorizationHeader);
    if (header == null || !header.startsWith('Basic ')) return false;
    final expected = base64Encode(utf8.encode('$expectedUser:$expectedPass'));
    return header.substring('Basic '.length).trim() == expected;
  }

  static String _normPath(String rawPath) {
    final decoded = Uri.decodeFull(rawPath);
    if (decoded.length > 1 && decoded.endsWith('/')) {
      return decoded.substring(0, decoded.length - 1);
    }
    return decoded;
  }

  Future<void> _handleRequest(HttpRequest req) async {
    final path = _normPath(req.uri.path);
    requestLog.add('${req.method} $path');

    if (!_checkBasicAuth(req)) {
      req.response.statusCode = HttpStatus.unauthorized;
      req.response.headers.set(
        HttpHeaders.wwwAuthenticateHeader,
        'Basic realm="TallyIsleTest"',
      );
      await req.drain<void>();
      await req.response.close();
      return;
    }

    switch (req.method) {
      case 'MKCOL':
        await req.drain<void>();
        final parent = p.posix.dirname(path);
        if (!collections.contains(parent)) {
          req.response.statusCode = HttpStatus.conflict;
        } else if (collections.contains(path)) {
          req.response.statusCode = HttpStatus.methodNotAllowed;
        } else {
          collections.add(path);
          req.response.statusCode = HttpStatus.created;
        }
        await req.response.close();

      case 'PROPFIND':
        await req.drain<void>();
        final depth = req.headers.value('Depth') ?? '1';
        if (!collections.contains(path) && !files.containsKey(path)) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        final buf = StringBuffer()
          ..write('<?xml version="1.0" encoding="utf-8"?>')
          ..write('<D:multistatus xmlns:D="DAV:">');
        if (collections.contains(path)) {
          buf.write(
            '<D:response>'
            '<D:href>${Uri.encodeFull('$path/')}</D:href>'
            '<D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>'
            '<D:status>HTTP/1.1 200 OK</D:status></D:propstat>'
            '</D:response>',
          );
          if (depth != '0') {
            final prefix = '$path/';
            for (final entry in files.entries) {
              if (!entry.key.startsWith(prefix)) continue;
              final rest = entry.key.substring(prefix.length);
              if (rest.contains('/')) continue;
              final modDate = HttpDate.format(
                modifiedTimes[entry.key] ?? DateTime.utc(2026, 11, 1, 0, 0, 0),
              );
              buf.write(
                '<D:response>'
                '<D:href>${Uri.encodeFull(entry.key)}</D:href>'
                '<D:propstat><D:prop>'
                '<D:displayname>$rest</D:displayname>'
                '<D:getcontentlength>${entry.value.length}</D:getcontentlength>'
                '<D:getlastmodified>$modDate</D:getlastmodified>'
                '<D:resourcetype/>'
                '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>'
                '</D:response>',
              );
            }
          }
        }
        buf.write('</D:multistatus>');
        req.response.statusCode = 207;
        req.response.headers.contentType = ContentType('application', 'xml');
        req.response.write(buf.toString());
        await req.response.close();

      case 'PUT':
        final builder = BytesBuilder(copy: false);
        await for (final chunk in req) {
          builder.add(chunk);
        }
        final parent = p.posix.dirname(path);
        if (!collections.contains(parent)) {
          req.response.statusCode = HttpStatus.conflict;
        } else {
          final existed = files.containsKey(path);
          final rawBytes = builder.takeBytes();
          final limit = truncateStoredBytesTo;
          files[path] = limit != null && rawBytes.length > limit
              ? Uint8List.sublistView(rawBytes, 0, limit)
              : rawBytes;
          modifiedTimes[path] = DateTime.utc(2026, 11, 1, 0, 0, ++_clockTick);
          req.response.statusCode = existed
              ? HttpStatus.noContent
              : HttpStatus.created;
        }
        await req.response.close();

      case 'MOVE':
        await req.drain<void>();
        if (rejectMoveWith405) {
          req.response.statusCode = HttpStatus.methodNotAllowed;
          await req.response.close();
          return;
        }
        final destHeader = req.headers.value('Destination');
        if (destHeader == null || !files.containsKey(path)) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        final destPath = _normPath(Uri.parse(destHeader).path);
        final existed = files.containsKey(destPath);
        files[destPath] = files.remove(path)!;
        modifiedTimes[destPath] =
            modifiedTimes.remove(path) ??
            DateTime.utc(2026, 11, 1, 0, 0, ++_clockTick);
        req.response.statusCode = existed
            ? HttpStatus.noContent
            : HttpStatus.created;
        await req.response.close();

      case 'HEAD':
        await req.drain<void>();
        final content = files[path];
        if (content == null) {
          req.response.statusCode = HttpStatus.notFound;
        } else {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(
            HttpHeaders.contentLengthHeader,
            '${overrideHeadContentLength ?? content.length}',
          );
        }
        await req.response.close();

      case 'GET':
        await req.drain<void>();
        final content = files[path];
        if (content == null) {
          req.response.statusCode = HttpStatus.notFound;
        } else {
          req.response.statusCode = HttpStatus.ok;
          req.response.contentLength = content.length;
          req.response.add(content);
        }
        await req.response.close();

      case 'DELETE':
        await req.drain<void>();
        modifiedTimes.remove(path);
        final removed = files.remove(path);
        req.response.statusCode = removed == null
            ? HttpStatus.notFound
            : HttpStatus.noContent;
        await req.response.close();

      default:
        await req.drain<void>();
        req.response.statusCode = HttpStatus.methodNotAllowed;
        await req.response.close();
    }
  }
}

Future<void> _seedAll22Tables(AppDatabase db) async {
  // account_book (book 1 is already seeded by onCreate; add book 2)
  await db
      .into(db.accountBooks)
      .insert(
        AccountBooksCompanion.insert(
          id: const Value(2),
          name: '旅行账本',
          startDay: const Value(5),
          createDate: 1700000000000,
        ),
      );

  // currency (CNY seeded; add 2 foreign currencies per golden vector §4)
  await db
      .into(db.currencies)
      .insert(
        CurrenciesCompanion.insert(
          code: 'USD',
          name: '美元',
          symbol: r'$',
          rateToAnchor: '7.2345',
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
          rateToAnchor: '0.0485',
          anchorCode: 'CNY',
        ),
      );

  // asset
  await db
      .into(db.assets)
      .insert(
        AssetsCompanion.insert(
          id: const Value(10),
          name: '招商储蓄卡',
          balanceMinor: BigInt.parse(
            '9007199254740999',
          ), // > JS MAX_SAFE_INTEGER!
          type: 0,
          createDate: 1700000000000,
          initMoneyMinor: BigInt.from(500000),
        ),
      );

  // asset_book
  await db
      .into(db.assetBooks)
      .insert(AssetBooksCompanion.insert(assetId: 10, bookId: 1));

  // bank_card
  await db
      .into(db.bankCards)
      .insert(
        BankCardsCompanion.insert(
          id: const Value(1),
          cardType: 0,
          cardName: '招商银行',
          cardNo: '622588001234',
          cardOwner: '张三',
          createDate: 1700000000000,
          cardAssetId: const Value(10),
        ),
      );

  // budget
  await db
      .into(db.budgets)
      .insert(
        BudgetsCompanion.insert(
          id: const Value(1),
          budgetType: 0,
          recordCatId: -1,
          amountMinor: BigInt.from(300000),
          bookId: 1,
          section: '2026-11',
          createDate: 1700000000000,
        ),
      );

  // import_platform
  await db
      .into(db.importPlatforms)
      .insert(
        ImportPlatformsCompanion.insert(
          id: const Value(1),
          platform: 'WeChat',
          importRecordCount: 5,
          importCategoryCount: 2,
          importTime: 1700000000000,
        ),
      );

  // record (100.50 yuan -> 10050 minor units per golden vector §4)
  await db
      .into(db.records)
      .insert(
        RecordsCompanion.insert(
          recordId: 'rec_10050',
          type: 0,
          moneyMinor: BigInt.from(10050),
          remark: const Value('午餐便当'),
          recordTime: 1700000100000,
          recordCatId: const Value(1),
          assetId: const Value(10),
          accountBookId: 1,
          images: const Value('7a8b9c0d1e2f.jpg,nested/e3f1a2b4c5d6.png'),
          discountMinor: Value(BigInt.from(250)),
        ),
      );

  // tag & tag_record
  await db
      .into(db.tags)
      .insert(TagsCompanion.insert(tagId: 'tag_work', name: '工作餐'));
  await db
      .into(db.tagRecords)
      .insert(
        TagRecordsCompanion.insert(tagId: 'tag_work', recordId: 'rec_10050'),
      );

  // remark
  await db
      .into(db.remarks)
      .insert(
        RemarksCompanion.insert(
          id: const Value(1),
          content: '常点套餐',
          recordCatId: 1,
          usedTimes: const Value(3),
        ),
      );

  // record_template
  await db
      .into(db.recordTemplates)
      .insert(
        RecordTemplatesCompanion.insert(
          id: const Value(1),
          type: 0,
          remark: const Value('地铁通勤'),
          moneyMinor: BigInt.from(400),
          bookId: 1,
          createDate: 1700000000000,
        ),
      );

  // wish
  await db
      .into(db.wishes)
      .insert(
        WishesCompanion.insert(
          id: 'wish_1',
          content: '降噪耳机',
          valueMinor: BigInt.from(199900),
          createDate: 1700000000000,
        ),
      );

  // record_period
  await db
      .into(db.recordPeriods)
      .insert(
        RecordPeriodsCompanion.insert(
          id: const Value(1),
          recordType: 0,
          moneyMinor: BigInt.from(2500),
          bookId: 1,
          periodType: 2,
          periodTypeDate: '["1"]',
          periodStartDate: 1700000000000,
          periodEndDate: -1,
          createTime: 1700000000000,
        ),
      );

  // reminder_event
  await db
      .into(db.reminderEvents)
      .insert(
        ReminderEventsCompanion.insert(
          id: const Value(1),
          reminderTime: 20 * 60 + 30,
          reminderTip: const Value('晚上记一笔'),
        ),
      );

  // installment
  await db
      .into(db.installments)
      .insert(
        InstallmentsCompanion.insert(
          id: const Value(1),
          name: '笔记本分期',
          principalMinor: BigInt.from(600000),
          periods: 12,
          chargeMinor: BigInt.from(1200),
          chargeWay: 0,
          remainderIn: 0,
          calWay: 0,
          startDate: 1700000000000,
          assetId: 10,
          nextPeriod: 1,
          nextPeriodDate: 1702592000000,
          bookId: 1,
          createDate: 1700000000000,
        ),
      );

  // note (3 notes per golden vector §4)
  for (var i = 1; i <= 3; i++) {
    await db
        .into(db.notes)
        .insert(
          NotesCompanion.insert(
            id: Value(i),
            title: Value('便签标题 $i'),
            content: '便签正文内容 $i',
            createTime: 1700000000000 + i,
            updateTime: 1700000010000 + i,
          ),
        );
  }

  // money_save_plan & money_save_plan_record
  await db
      .into(db.moneySavePlans)
      .insert(
        MoneySavePlansCompanion.insert(
          id: const Value(1),
          name: '52周存钱',
          planType: 2,
          cycleType: 1,
          startDate: 1700000000000,
          endDate: 1731536000000,
          planMoneyMinor: BigInt.from(1378000),
          savedMoneyMinor: BigInt.from(1000),
          startMoneyMinor: BigInt.from(1000),
          incrementalMinor: BigInt.from(1000),
          createDate: 1700000000000,
          nextSaveDate: 1700604800000,
        ),
      );
  await db
      .into(db.moneySavePlanRecords)
      .insert(
        MoneySavePlanRecordsCompanion.insert(
          id: const Value(1),
          planId: 1,
          recordDate: 1700000000000,
          recordMoneyMinor: BigInt.from(1000),
        ),
      );

  // stat_story
  await db
      .into(db.statStories)
      .insert(
        StatStoriesCompanion.insert(
          id: 'story_2026',
          story: '年度账单故事',
          bookId: 1,
          sdate: 1700000000000,
          edate: 1730000000000,
        ),
      );

  // auto_map
  await db
      .into(db.autoMaps)
      .insert(
        AutoMapsCompanion.insert(
          id: const Value(1),
          key: '星巴克',
          mapInfo: const Value('{"catId":1}'),
        ),
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  setUp(() {
    HttpOverrides.global = null;
  });

  group('TallyBackupService 22-table round-trip & 3-stage atomic restore', () {
    test(
      'exports all 22 tables + attachments and restores atomically with reminder resync',
      () async {
        final tempRoot = await Directory.systemTemp.createTemp(
          'tally_bk_test_',
        );
        addTearDown(() async {
          if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
        });

        var now = 1793952000000;
        final sourceDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(sourceDb.close);

        final targetDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(targetDb.close);

        await _seedAll22Tables(sourceDb);

        final srcAttDir = Directory(p.join(tempRoot.path, 'src_att'));
        await srcAttDir.create(recursive: true);
        final jpgBytes = Uint8List.fromList(<int>[
          0xFF,
          0xD8,
          0xFF,
          10,
          20,
          30,
        ]);
        final pngBytes = Uint8List.fromList(<int>[
          0x89,
          0x50,
          0x4E,
          0x47,
          40,
          50,
        ]);
        await File(
          p.join(srcAttDir.path, '7a8b9c0d1e2f.jpg'),
        ).writeAsBytes(jpgBytes);
        await File(p.join(srcAttDir.path, 'nested', 'e3f1a2b4c5d6.png'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(pngBytes);

        final srcScheduler = InMemoryReminderScheduler();
        final srcService = TallyBackupService(
          sourceDb,
          reminderService: ReminderService(sourceDb, scheduler: srcScheduler),
          localBackupsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'local_bk')),
          attachmentsDirectoryProvider: () async => srcAttDir,
        );

        final createdMeta = await srcService.createLocalBackup();
        expect(createdMeta.manifest, isNotNull);
        expect(createdMeta.manifest!.noteCount, 3);
        expect(createdMeta.manifest!.currencyCount, 3); // CNY + USD + JPY
        expect(createdMeta.manifest!.attachmentCount, 2);

        // Verify exported JSON strips uid/sync_time/sstatus and preserves int64
        final archiveBytes = await srcService.localTarget.readBackup(
          createdMeta.fileName,
        );
        final zip = ZipArchive.decode(archiveBytes);
        final dbJsonText = utf8.decode(zip['database.json']!.bytes);
        expect(dbJsonText, isNot(contains('"uid"')));
        expect(dbJsonText, isNot(contains('"sync_time"')));
        expect(dbJsonText, isNot(contains('"sstatus"')));
        expect(dbJsonText, contains('"money_minor":10050'));
        expect(dbJsonText, contains('"9007199254740999"'));

        // Put stale current_book_id=999 and stale attachment in target before restore
        await LedgerQueries(targetDb).setCurrentBook(999);
        final dstAttDir = Directory(p.join(tempRoot.path, 'dst_att'));
        await dstAttDir.create(recursive: true);
        await File(
          p.join(dstAttDir.path, 'stale_old.jpg'),
        ).writeAsBytes(<int>[1]);

        final dstScheduler = InMemoryReminderScheduler();
        final dstService = TallyBackupService(
          targetDb,
          reminderService: ReminderService(targetDb, scheduler: dstScheduler),
          localBackupsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'local_bk')),
          attachmentsDirectoryProvider: () async => dstAttDir,
        );

        final restoredManifest = await dstService.restoreLocalBackup(
          createdMeta.fileName,
        );
        expect(restoredManifest.totalRows, createdMeta.manifest!.totalRows);

        // Verify all key business tables & BigInt precision
        final notes = await targetDb.select(targetDb.notes).get();
        expect(notes, hasLength(3));
        final currencies = await targetDb.select(targetDb.currencies).get();
        expect(currencies.map((c) => c.code).toSet(), <String>{
          'CNY',
          'USD',
          'JPY',
        });

        final rec = await (targetDb.select(
          targetDb.records,
        )..where((r) => r.recordId.equals('rec_10050'))).getSingle();
        expect(rec.moneyMinor, BigInt.from(10050));
        expect(rec.discountMinor, BigInt.from(250));

        final asset = await (targetDb.select(
          targetDb.assets,
        )..where((a) => a.id.equals(10))).getSingle();
        expect(asset.balanceMinor, BigInt.parse('9007199254740999'));

        expect(await targetDb.select(targetDb.bankCards).get(), hasLength(1));
        expect(await targetDb.select(targetDb.budgets).get(), hasLength(1));
        expect(
          await targetDb.select(targetDb.importPlatforms).get(),
          hasLength(1),
        );
        expect(await targetDb.select(targetDb.tags).get(), hasLength(1));
        expect(await targetDb.select(targetDb.tagRecords).get(), hasLength(1));
        expect(await targetDb.select(targetDb.remarks).get(), hasLength(1));
        expect(
          await targetDb.select(targetDb.recordTemplates).get(),
          hasLength(1),
        );
        expect(await targetDb.select(targetDb.wishes).get(), hasLength(1));
        expect(
          await targetDb.select(targetDb.recordPeriods).get(),
          hasLength(1),
        );
        expect(
          await targetDb.select(targetDb.installments).get(),
          hasLength(1),
        );
        expect(
          await targetDb.select(targetDb.moneySavePlans).get(),
          hasLength(1),
        );
        expect(
          await targetDb.select(targetDb.moneySavePlanRecords).get(),
          hasLength(1),
        );
        expect(await targetDb.select(targetDb.assetBooks).get(), hasLength(1));
        expect(await targetDb.select(targetDb.statStories).get(), hasLength(1));
        expect(await targetDb.select(targetDb.autoMaps).get(), hasLength(1));

        // Verify current_book_id reset to valid book 1
        final activeBookId = await LedgerQueries(
          targetDb,
        ).watchCurrentBookId().first;
        expect(activeBookId, 1);

        // Verify attachments replaced cleanly
        expect(
          await File(p.join(dstAttDir.path, 'stale_old.jpg')).exists(),
          isFalse,
        );
        expect(
          await File(p.join(dstAttDir.path, '7a8b9c0d1e2f.jpg')).readAsBytes(),
          jpgBytes,
        );
        expect(
          await File(
            p.join(dstAttDir.path, 'nested', 'e3f1a2b4c5d6.png'),
          ).readAsBytes(),
          pngBytes,
        );

        // Verify ReminderService.resyncAll() ran
        expect(dstScheduler.scheduledList, hasLength(1));
        expect(dstScheduler.scheduledList.single.hour, 20);
        expect(dstScheduler.scheduledList.single.minute, 30);
      },
    );

    test(
      'resets current_book_id to first book when book 1 is absent in backup',
      () async {
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);

        await LedgerQueries(db).setCurrentBook(1);
        final service = TallyBackupService(
          db,
          reminderService: ReminderService(
            db,
            scheduler: InMemoryReminderScheduler(),
          ),
        );

        final customArchive = packTallyArchive(
          tables: <String, List<Map<String, Object?>>>{
            'account_book': <Map<String, Object?>>[
              <String, Object?>{
                'id': 42,
                'name': '专属账本',
                'sort': 1,
                'create_date': 1700000000000,
              },
            ],
            'currency': <Map<String, Object?>>[
              <String, Object?>{
                'code': 'CNY',
                'name': '人民币',
                'symbol': '¥',
                'rate_to_anchor': '1',
                'anchor_code': 'CNY',
              },
            ],
          },
          createdAtMs: 1793952000000,
        );

        await service.restoreFromBytes(customArchive.bytes);
        expect(await LedgerQueries(db).watchCurrentBookId().first, 42);
      },
    );

    test(
      'tampered database/attachment OR mid-transaction failure leaves DB & attachments 100% untouched (R5)',
      () async {
        final tempRoot = await Directory.systemTemp.createTemp(
          'tally_rollback_',
        );
        addTearDown(() async {
          if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
        });

        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);

        // Seed sentinel note & attachment that MUST survive failed restores
        await db
            .into(db.notes)
            .insert(
              NotesCompanion.insert(
                id: const Value(77),
                title: const Value('原始便签'),
                content: '绝不能丢失的数据',
                createTime: 100,
                updateTime: 100,
              ),
            );
        final attDir = Directory(p.join(tempRoot.path, 'att'))
          ..createSync(recursive: true);
        final sentinelFile = File(p.join(attDir.path, 'keep_me.jpg'))
          ..writeAsBytesSync(<int>[9, 9, 9]);

        final service = TallyBackupService(
          db,
          reminderService: ReminderService(
            db,
            scheduler: InMemoryReminderScheduler(),
          ),
          attachmentsDirectoryProvider: () async => attDir,
        );

        final validBackup = packTallyArchive(
          tables: <String, List<Map<String, Object?>>>{
            'account_book': <Map<String, Object?>>[
              <String, Object?>{'id': 1, 'name': '新账本', 'create_date': 1000},
            ],
            'currency': <Map<String, Object?>>[
              <String, Object?>{
                'code': 'CNY',
                'name': '人民币',
                'symbol': '¥',
                'rate_to_anchor': '1',
                'anchor_code': 'CNY',
              },
            ],
          },
          attachments: <String, Uint8List>{
            'new_pic.jpg': Uint8List.fromList(<int>[1, 2, 3]),
          },
          createdAtMs: 1793952000000,
        );
        final origZip = ZipArchive.decode(validBackup.bytes);

        // 1. Tamper database.json
        final badDbZip = ZipArchive.encode(<ZipEntry>[
          origZip['manifest.json']!,
          ZipEntry(
            name: 'database.json',
            bytes: utf8.encode(
              utf8
                  .decode(origZip['database.json']!.bytes)
                  .replaceFirst('新账本', '篡改本'),
            ),
          ),
          origZip['attachments/new_pic.jpg']!,
        ]);
        await expectLater(
          service.restoreFromBytes(badDbZip),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.corruptData,
            ),
          ),
        );

        // 2. Tamper attachment bytes
        final badAttZip = ZipArchive.encode(<ZipEntry>[
          origZip['manifest.json']!,
          origZip['database.json']!,
          ZipEntry(
            name: 'attachments/new_pic.jpg',
            bytes: Uint8List.fromList(<int>[1, 2, 99]),
          ),
        ]);
        await expectLater(
          service.restoreFromBytes(badAttZip),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.corruptData,
            ),
          ),
        );

        // 3. Simulate exception inside Stage-3 SQLite transaction AFTER tables were cleared
        await expectLater(
          service.restoreFromBytes(
            validBackup.bytes,
            beforeTransactionCommitForTest: () {
              throw const Failure(FailureCode.storageFull, '模拟磁盘满导致事务中断');
            },
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.storageFull,
            ),
          ),
        );

        // Verify sentinel note and sentinel attachment survived all 3 failures untouched!
        final survivingNotes = await db.select(db.notes).get();
        expect(survivingNotes, hasLength(1));
        expect(survivingNotes.single.content, '绝不能丢失的数据');
        expect(await sentinelFile.readAsBytes(), <int>[9, 9, 9]);
        expect(
          await File(p.join(attDir.path, 'new_pic.jpg')).exists(),
          isFalse,
        );
      },
    );
  });

  group('WebDAV end-to-end against real loopback HttpServer (R4, R6, R7, ADR-017)', () {
    test('unconfigured WebDavConfig reports 未配置 capability', () {
      const cfg = WebDavConfig.unconfigured();
      expect(cfg.isConfigured, isFalse);
      expect(cfg.capability.state, CapabilityState.unconfigured);
      expect(cfg.capability.reason, '未配置');
    });

    test(
      'Basic Auth, MKCOL, two-phase .tmp -> MOVE, 405 fallback, pruning & R7 auto-backup',
      () async {
        final server = await _LoopbackWebDavServer.start();
        addTearDown(server.close);

        var now = 1793952000000;
        final db = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(db.close);

        final service = TallyBackupService(
          db,
          reminderService: ReminderService(
            db,
            scheduler: InMemoryReminderScheduler(),
          ),
        );

        // 1. Wrong password fails with authRequired and never leaks password
        final badCfg = WebDavConfig(
          serverUrl: server.baseUrl,
          username: server.expectedUser,
          password: 'wrong_secret_value',
          remoteDirectory: '/TallyIsle/backups',
        );
        await expectLater(
          service.testWebDavConnection(badCfg),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.authRequired)
                .having(
                  (f) => f.message.contains('wrong_secret_value'),
                  'leaksPassword',
                  isFalse,
                ),
          ),
        );

        // 2. Valid configuration & testConnection (creates nested MKCOL + write probe)
        final validCfg = WebDavConfig(
          serverUrl: server.baseUrl,
          username: server.expectedUser,
          password: server.expectedPass,
          remoteDirectory: '/TallyIsle/backups',
          keepCount: 3,
          autoBackupEnabled: true,
        );
        await service.testWebDavConnection(validCfg);
        await service.saveWebDavConfig(validCfg);
        expect(server.collections, contains('/dav/TallyIsle/backups'));

        // 3. Golden Vector (§4): upload `YiYu_20261106.tally` uses PUT .tally.tmp -> MOVE
        server.requestLog.clear();
        final progressEvents = <(int, int)>[];
        final uploaded = await service.uploadBackupToWebDav(
          customFileName: 'YiYu_20261106.tally',
          onProgress: (sent, total) => progressEvents.add((sent, total)),
        );
        expect(uploaded.fileName, 'YiYu_20261106.tally');
        expect(progressEvents, isNotEmpty);
        expect(progressEvents.last.$1, progressEvents.last.$2);
        expect(
          server.requestLog,
          containsAllInOrder(<String>[
            'PUT /dav/TallyIsle/backups/YiYu_20261106.tally.tmp',
            'MOVE /dav/TallyIsle/backups/YiYu_20261106.tally.tmp',
          ]),
        );
        expect(
          server.files.containsKey(
            '/dav/TallyIsle/backups/YiYu_20261106.tally.tmp',
          ),
          isFalse,
        );
        expect(
          server.files.containsKey(
            '/dav/TallyIsle/backups/YiYu_20261106.tally',
          ),
          isTrue,
        );

        // 4. Fallback when server returns 405 on MOVE -> direct PUT + HEAD Content-Length check
        server.rejectMoveWith405 = true;
        server.requestLog.clear();
        await service.uploadBackupToWebDav(customFileName: 'Fallback_01.tally');
        expect(
          server.requestLog,
          containsAllInOrder(<String>[
            'PUT /dav/TallyIsle/backups/Fallback_01.tally.tmp',
            'MOVE /dav/TallyIsle/backups/Fallback_01.tally.tmp',
            'DELETE /dav/TallyIsle/backups/Fallback_01.tally.tmp',
            'PUT /dav/TallyIsle/backups/Fallback_01.tally',
            'HEAD /dav/TallyIsle/backups/Fallback_01.tally',
          ]),
        );

        // Stale HEAD Content-Length on an intact small upload recovers via
        // no-cache GET byte verification instead of false-failing.
        server.overrideHeadContentLength = 7;
        server.requestLog.clear();
        await service.uploadBackupToWebDav(customFileName: 'Stale_Head.tally');
        expect(
          server.requestLog,
          containsAllInOrder(<String>[
            'HEAD /dav/TallyIsle/backups/Stale_Head.tally',
            'GET /dav/TallyIsle/backups/Stale_Head.tally',
          ]),
        );
        server.overrideHeadContentLength = null;
        await service.deleteWebDavBackup('Stale_Head.tally');

        // If the remote file is genuinely truncated, both HEAD and no-cache GET
        // verification fail with remoteUnavailable.
        server.truncateStoredBytesTo = 7;
        await expectLater(
          service.uploadBackupToWebDav(customFileName: 'Corrupt_Len.tally'),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.remoteUnavailable,
            ),
          ),
        );
        server.truncateStoredBytesTo = null;
        server.rejectMoveWith405 = false;
        await service.deleteWebDavBackup('Corrupt_Len.tally');

        // 5. Retention pruning (keepCount = 3): upload 4 timestamped backups -> oldest pruned
        for (final name in <String>[
          'backup_20261101_120000.tally',
          'backup_20261102_120000.tally',
          'backup_20261103_120000.tally',
          'backup_20261104_120000.tally',
        ]) {
          await service.uploadBackupToWebDav(customFileName: name);
        }
        final listed = await service.listWebDavBackups();
        expect(listed.map((e) => e.fileName).toList(), <String>[
          'backup_20261104_120000.tally',
          'backup_20261103_120000.tally',
          'backup_20261102_120000.tally',
        ]);

        // 6. R7 Silent Auto-Backup:
        // Immediately after backup -> throttled (elapsed < 24h)
        expect(await service.runSilentAutoBackupIfNeeded(), isNull);

        // Advance 25 hours WITHOUT local data mutation -> skipped (localDataChanged == false)
        now += 25 * 60 * 60 * 1000;
        expect(await service.hasLocalDataChanged(), isFalse);
        expect(await service.runSilentAutoBackupIfNeeded(), isNull);

        // Mutate local DB (insert a Note) -> localDataChanged == true & >= 24h -> auto-uploads!
        await db
            .into(db.notes)
            .insert(
              NotesCompanion.insert(
                title: const Value('新增便签'),
                content: '触发静默备份',
                createTime: now,
                updateTime: now,
              ),
            );
        expect(await service.hasLocalDataChanged(), isTrue);
        final autoUploaded = await service.runSilentAutoBackupIfNeeded();
        expect(autoUploaded, isNotNull);

        // 7. Download & restore from WebDAV after wiping local notes
        await db.delete(db.notes).go();
        expect(await db.select(db.notes).get(), isEmpty);

        await service.restoreWebDavBackup(autoUploaded!.fileName);
        final restoredNotes = await db.select(db.notes).get();
        expect(restoredNotes, hasLength(1));
        expect(restoredNotes.single.content, '触发静默备份');
      },
    );
  });

  group('Android FileAccess native MethodChannel bridge', () {
    test(
      'routes saveBytes and shareBytes over com.tallyisle/files on Android and maps CANCELLED',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);

        const channel = MethodChannel(fileBridgeChannelName);
        final calls = <MethodCall>[];
        var cancelNextSave = false;

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              calls.add(call);
              if (call.method == 'saveBytes' && cancelNextSave) {
                throw PlatformException(code: 'CANCELLED', message: '已取消保存');
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
        });

        const access = FileAccess(channel: channel);
        expect(access.saveLocationCapability.state, CapabilityState.available);
        expect(access.shareCapability.state, CapabilityState.available);

        final sample = Uint8List.fromList(<int>[1, 2, 3, 4]);
        await access.saveBytes('backup_test.tally', sample);
        await access.shareBytes('backup_test.tally', sample, subject: '帐屿备份分享');

        expect(calls.map((c) => c.method).toList(), <String>[
          'saveBytes',
          'shareBytes',
        ]);

        cancelNextSave = true;
        await expectLater(
          access.saveBytes('backup_cancel.tally', sample),
          throwsA(
            isA<Failure>().having((f) => f.code, 'code', FailureCode.cancelled),
          ),
        );
      },
    );
  });

  group(
    'External backup directory binding, migration, reinstall recovery, and fallback',
    () {
      test(
        'migrates sandbox .tally/conflict files on bind, writes auto/conflict backups & prunes routine only, survives reinstall, and falls back to sandbox on unplugged drive',
        () async {
          final tempRoot = await Directory.systemTemp.createTemp(
            'tally_ext_service_',
          );
          final server = await _LoopbackWebDavServer.start();
          var now = 1764000000000;
          final db1 = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
          addTearDown(() async {
            await server.close();
            await db1.close();
            if (await tempRoot.exists()) {
              await tempRoot.delete(recursive: true);
            }
          });

          await _seedAll22Tables(db1);
          final sandboxDir1 = Directory(p.join(tempRoot.path, 'sandbox_1'));
          final attDir1 = Directory(p.join(tempRoot.path, 'att_1'));
          final externalDir1 = Directory(p.join(tempRoot.path, 'external_1'));
          final externalDir2 = Directory(p.join(tempRoot.path, 'external_2'));
          await externalDir1.create(recursive: true);
          await externalDir2.create(recursive: true);

          var cancelPicker = false;
          var currentPickedDir = externalDir1;
          final fileAccess = FileAccess(
            onPickBackupDirectory: (_) async {
              if (cancelPicker) {
                throw const Failure(FailureCode.cancelled, '已取消选择备份目录');
              }
              return ExternalBackupDirBinding(
                mode: ExternalBackupDirMode.path,
                locator: currentPickedDir.path,
                displayPath: currentPickedDir.path,
                boundAtMs: now,
              );
            },
          );

          final service1 = TallyBackupService(
            db1,
            reminderService: ReminderService(
              db1,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async => sandboxDir1,
            attachmentsDirectoryProvider: () async => attDir1,
            fileAccess: fileAccess,
          );
          expect(service1.hasCustomLocalDirOverride, isTrue);

          // 1. Pre-populate legacy sandbox with 1 routine backup + 1 conflict archive
          await service1.createLocalBackup(
            customFileName: 'backup_20261120_080000.tally',
          );
          await service1.createLocalBackup(
            customFileName: 'conflict_olddev_20261120_090000.tally',
          );
          expect(
            await File(
              p.join(sandboxDir1.path, 'backup_20261120_080000.tally'),
            ).exists(),
            isTrue,
          );

          // 2. Cancelling picker throws FailureCode.cancelled and leaves binding null
          cancelPicker = true;
          await expectLater(
            service1.bindExternalBackupDirectory(),
            throwsA(
              isA<Failure>().having(
                (f) => f.code,
                'code',
                FailureCode.cancelled,
              ),
            ),
          );
          expect(await service1.getExternalBackupDirBinding(), isNull);
          cancelPicker = false;

          // 3. Binding externalDir1 migrates both sandbox .tally files into externalDir1!
          final bound = await service1.bindExternalBackupDirectory();
          expect(bound.locator, externalDir1.path);
          expect(await service1.getExternalBackupNeedsRebind(), isFalse);
          expect(
            await File(
              p.join(externalDir1.path, 'backup_20261120_080000.tally'),
            ).exists(),
            isTrue,
          );
          expect(
            await File(
              p.join(
                externalDir1.path,
                'conflict_olddev_20261120_090000.tally',
              ),
            ).exists(),
            isTrue,
          );

          // 4. Configure keepCount = 2 + all 4 triggers; verify auto-backups & pruning
          // target externalDir1 while NEVER deleting conflict_*.tally!
          await service1.saveLocalAutoBackupPolicy(
            const LocalAutoBackupPolicy(
              keepCount: 2,
              backupOnStartup: true,
              backupOnExit: true,
              backupOnIdle: true,
              backupOnSchedule: true,
              scheduleIntervalMinutes: 30,
            ),
          );

          for (final (idx, trigger)
              in AutoTriggerSource.values
                  .where((t) => t != AutoTriggerSource.schedule)
                  .indexed) {
            now += 60 * 1000;
            await db1
                .into(db1.notes)
                .insert(
                  NotesCompanion.insert(
                    title: Value('触发便签 $idx'),
                    content: '内容 $idx',
                    createTime: now,
                    updateTime: now,
                  ),
                );
            final autoSaved = await service1.runLocalAutoBackupForTrigger(
              trigger,
            );
            expect(autoSaved, isNotNull);
          }

          final listedInExt1 = await service1.listLocalBackups();
          final ext1Routine = listedInExt1
              .where((e) => !isConflictBackupFileName(e.fileName))
              .toList();
          final ext1Conflicts = listedInExt1
              .where((e) => isConflictBackupFileName(e.fileName))
              .toList();
          expect(ext1Routine, hasLength(2)); // pruned to keepCount = 2
          expect(ext1Conflicts, hasLength(1)); // conflict_* preserved!

          // 5. Simulate Cloud Sync conflict -> conflict_*.tally written into externalDir1!
          final davCfg = WebDavConfig(
            serverUrl: server.baseUrl,
            username: server.expectedUser,
            password: server.expectedPass,
            remoteDirectory: '/TallySyncExt',
          );
          await service1.saveWebDavConfig(davCfg);
          await service1.setCloudBackend(CloudBackendType.webdav);
          await service1.syncNow(); // push r1

          // Another device pushes r2 directly to remote store
          final dbOther = AppDatabase(
            NativeDatabase.memory(),
            nowMs: () => now + 5000,
          );
          addTearDown(dbOther.close);
          await dbOther
              .into(dbOther.notes)
              .insert(
                NotesCompanion.insert(
                  title: const Value('远端并发改动'),
                  content: 'Device B',
                  createTime: now + 5000,
                  updateTime: now + 5000,
                ),
              );
          final serviceOther = TallyBackupService(
            dbOther,
            reminderService: ReminderService(
              dbOther,
              scheduler: InMemoryReminderScheduler(),
            ),
          );
          await serviceOther.saveWebDavConfig(davCfg);
          await serviceOther.saveCloudSyncSettings(
            const CloudSyncSettings(
              backend: CloudBackendType.webdav,
              explicitBackend: true,
              deviceId: 'devB',
              deviceName: 'Device B',
            ),
          );
          await serviceOther.syncNow(
            resolution: SyncConflictResolution.useLocal,
          );

          // Mutate db1 locally as well -> syncNow triggers conflict!
          now += 10000;
          await db1
              .into(db1.notes)
              .insert(
                NotesCompanion.insert(
                  title: const Value('本机并发改动'),
                  content: 'Device A',
                  createTime: now,
                  updateTime: now,
                ),
              );
          final conflictOutcome = await service1.syncNow();
          expect(conflictOutcome.status, CloudSyncStatus.conflict);
          expect(conflictOutcome.conflictBackupFileName, isNotNull);
          expect(
            await File(
              p.join(
                externalDir1.path,
                conflictOutcome.conflictBackupFileName!,
              ),
            ).exists(),
            isTrue,
          );

          // 6. Simulate App UNINSTALL + REINSTALL (brand-new empty DB & empty sandbox)
          // Re-selecting externalDir1 immediately discovers all historical .tally files
          // with parsed manifest row counts and restores 100% of user data!
          final dbReinstalled = AppDatabase(
            NativeDatabase.memory(),
            nowMs: () => now + 20000,
          );
          addTearDown(dbReinstalled.close);
          final freshSandbox = Directory(
            p.join(tempRoot.path, 'fresh_reinstall_sandbox'),
          );
          final serviceReinstalled = TallyBackupService(
            dbReinstalled,
            reminderService: ReminderService(
              dbReinstalled,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async => freshSandbox,
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'fresh_att')),
            fileAccess: fileAccess,
          );
          expect(
            await dbReinstalled.select(dbReinstalled.notes).get(),
            isEmpty,
          );

          await serviceReinstalled.bindExternalBackupDirectory();
          final recoveredList = await serviceReinstalled.listLocalBackups();
          expect(recoveredList.length, greaterThanOrEqualTo(4));
          expect(recoveredList.first.manifest, isNotNull);
          expect(recoveredList.first.manifest!.totalRows, greaterThan(0));

          await serviceReinstalled.restoreLocalBackup(
            conflictOutcome.conflictBackupFileName!,
          );
          final restoredNotes = await dbReinstalled
              .select(dbReinstalled.notes)
              .get();
          expect(restoredNotes.any((n) => n.title == '本机并发改动'), isTrue);

          // 7. Unplugged drive / inaccessible externalDir1 -> background auto-backup
          // falls back cleanly to sandbox and sets needsRebind = true (ZERO data loss!),
          // and re-binding externalDir2 migrates fallback files & clears needsRebind!
          await externalDir1.delete(recursive: true);
          now += 40 * 60 * 1000;
          await db1
              .into(db1.notes)
              .insert(
                NotesCompanion.insert(
                  title: const Value('拔盘后便签'),
                  content: '沙盒兜底不丢数据',
                  createTime: now,
                  updateTime: now,
                ),
              );
          final fallbackSaved = await service1.runLocalAutoBackupForTrigger(
            AutoTriggerSource.schedule,
          );
          expect(fallbackSaved, isNotNull);
          expect(await service1.getExternalBackupNeedsRebind(), isTrue);
          expect(
            await File(
              p.join(sandboxDir1.path, fallbackSaved!.fileName),
            ).exists(),
            isTrue,
          );

          currentPickedDir = externalDir2;
          await service1.bindExternalBackupDirectory();
          expect(await service1.getExternalBackupNeedsRebind(), isFalse);
          expect(
            await File(
              p.join(externalDir2.path, fallbackSaved.fileName),
            ).exists(),
            isTrue,
          );
        },
      );
    },
  );

  group('Optional .tally passphrase encryption & 4-channel boundary isolation (R7)', () {
    test(
      'enforces encrypted manual/export/share/auto/cloud-archive channels, O(1) header listing, throttle digest reset, raw exportExistingBackup, and plainconverter backward compatibility',
      () async {
        final tempRoot = await Directory.systemTemp.createTemp(
          'tally_enc_service_',
        );
        final server = await _LoopbackWebDavServer.start();
        var now = 1796900000000;
        final db = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(() async {
          await server.close();
          await db.close();
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });

        await _seedAll22Tables(db);
        final sandboxDir = Directory(p.join(tempRoot.path, 'sandbox_bk'));
        final extDir = Directory(p.join(tempRoot.path, 'ext_bk'))
          ..createSync(recursive: true);
        final attDir = Directory(p.join(tempRoot.path, 'att'))
          ..createSync(recursive: true);
        final jpgBytes = Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 1, 2, 3]);
        final pngBytes = Uint8List.fromList(<int>[
          0x89,
          0x50,
          0x4E,
          0x47,
          4,
          5,
        ]);
        await File(
          p.join(attDir.path, '7a8b9c0d1e2f.jpg'),
        ).writeAsBytes(jpgBytes);
        await File(p.join(attDir.path, 'nested', 'e3f1a2b4c5d6.png'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(pngBytes);

        final savedExports = <String, Uint8List>{};
        final sharedExports = <String, Uint8List>{};
        final fileAccess = FileAccess(
          onSaveBytes: (name, bytes, _) async {
            savedExports[name] = Uint8List.fromList(bytes);
          },
          onShareBytes: (name, bytes, _, _) async {
            sharedExports[name] = Uint8List.fromList(bytes);
          },
          onPickBackupDirectory: (_) async => ExternalBackupDirBinding(
            mode: ExternalBackupDirMode.path,
            locator: extDir.path,
            displayPath: extDir.path,
            boundAtMs: now,
          ),
        );

        final service = TallyBackupService(
          db,
          reminderService: ReminderService(
            db,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async => sandboxDir,
          attachmentsDirectoryProvider: () async => attDir,
          fileAccess: fileAccess,
        );

        await service.saveWebDavConfig(
          WebDavConfig(
            serverUrl: server.baseUrl,
            username: server.expectedUser,
            password: server.expectedPass,
            remoteDirectory: '/TallyEncArchive',
            keepCount: 10,
            autoBackupEnabled: true,
          ),
        );
        await service.setCloudBackend(CloudBackendType.webdav);
        await service.saveLocalAutoBackupPolicy(
          const LocalAutoBackupPolicy(backupOnStartup: true, keepCount: 10),
        );

        // 1. Default disabled policy: all channels produce standard unencrypted v1 ZIP .tally
        final initialStatus = await service.watchBackupEncryptionStatus().first;
        expect(initialStatus.enabled, isFalse);
        expect((await service.getBackupEncryptionConfig()).enabled, isFalse);

        final plainAuto = await service.runLocalAutoBackupForTrigger(
          AutoTriggerSource.startup,
        );
        expect(plainAuto, isNotNull);
        expect(plainAuto!.isEncrypted, isFalse);

        now += 1000;
        final plainLocal = await service.createLocalBackup(
          customFileName: 'backup_20261201_080000.tally',
        );
        expect(plainLocal.isEncrypted, isFalse);
        expect(plainLocal.manifest, isNotNull);
        final plainLocalBytes = await service.readLocalBackupBytes(
          plainLocal.fileName,
        );
        expect(isEncryptedTallyBytes(plainLocalBytes), isFalse);
        expect(ZipArchive.decode(plainLocalBytes)['manifest.json'], isNotNull);

        final plainExportName = await service.exportBackupToSaveLocation(
          fileAccess: fileAccess,
        );
        final plainShareName = await service.shareBackup(
          fileAccess: fileAccess,
        );
        expect(isEncryptedTallyBytes(savedExports[plainExportName]!), isFalse);
        expect(isEncryptedTallyBytes(sharedExports[plainShareName]!), isFalse);

        final plainCloud = await service.uploadBackupToWebDav(
          customFileName: 'backup_20261201_080100.tally',
        );
        expect(plainCloud.isEncrypted, isFalse);
        expect(
          isEncryptedTallyBytes(
            server.files['/dav/TallyEncArchive/backup_20261201_080100.tally']!,
          ),
          isFalse,
        );

        // Both local & cloud throttle digests now report NO data change
        expect(await service.hasLocalDataChangedForLocalBackup(), isFalse);
        expect(await service.hasLocalDataChanged(), isFalse);

        // 2. Enable passphrase encryption -> atomically clears both throttle digests!
        const pass1 = '岛屿安全口令-2026!';
        now += 60000;
        await service.enableOrUpdateBackupEncryption(pass1);
        expect(
          (await service.watchBackupEncryptionStatus().first).enabled,
          isTrue,
        );
        expect(await service.hasLocalDataChangedForLocalBackup(), isTrue);
        expect(await service.hasLocalDataChanged(), isTrue);

        // Bind external directory (migrates existing plain files)
        await service.bindExternalBackupDirectory();

        // Auto local backup & 24h silent cloud auto-backup immediately emit encrypted archives without new ledger writes!
        now += 60000;
        final encAutoLocal = await service.runLocalAutoBackupForTrigger(
          AutoTriggerSource.startup,
        );
        expect(encAutoLocal, isNotNull);
        expect(encAutoLocal!.isEncrypted, isTrue);
        expect(
          isEncryptedTallyBytes(
            await service.readLocalBackupBytes(encAutoLocal.fileName),
          ),
          isTrue,
        );

        now += 25 * 60 * 60 * 1000;
        final encAutoCloud = await service.runSilentAutoBackupIfNeeded();
        expect(encAutoCloud, isNotNull);
        expect(encAutoCloud!.isEncrypted, isTrue);
        final encAutoCloudBytes =
            server.files['/dav/TallyEncArchive/${encAutoCloud.fileName}']!;
        expect(isEncryptedTallyBytes(encAutoCloudBytes), isTrue);

        // Manual local backup, Save-As export, and OS share also emit TALLYENC archives
        now += 60000;
        final encManualTs = now;
        final encLocal = await service.createLocalBackup(
          customFileName: 'backup_20261201_090000.tally',
        );
        expect(encLocal.isEncrypted, isTrue);
        expect(encLocal.manifest, isNull);
        expect(encLocal.modifiedAtMs, encManualTs);
        final encLocalBytes = await service.readLocalBackupBytes(
          encLocal.fileName,
        );
        expect(isEncryptedTallyBytes(encLocalBytes), isTrue);
        expect(() => ZipArchive.decode(encLocalBytes), throwsA(isA<Failure>()));

        final encExportName = await service.exportBackupToSaveLocation(
          fileAccess: fileAccess,
        );
        final encShareName = await service.shareBackup(fileAccess: fileAccess);
        expect(isEncryptedTallyBytes(savedExports[encExportName]!), isTrue);
        expect(isEncryptedTallyBytes(sharedExports[encShareName]!), isTrue);

        // O(1) external path directory listing distinguishes encrypted vs plain archives accurately
        final listedExt = await service.listLocalBackups();
        final listedEncItem = listedExt.firstWhere(
          (e) => e.fileName == 'backup_20261201_090000.tally',
        );
        expect(listedEncItem.isEncrypted, isTrue);
        expect(listedEncItem.manifest, isNull);
        expect(listedEncItem.modifiedAtMs, encManualTs);

        final listedPlainItem = listedExt.firstWhere(
          (e) => e.fileName == 'backup_20261201_080000.tally',
        );
        expect(listedPlainItem.isEncrypted, isFalse);
        expect(listedPlainItem.manifest, isNotNull);

        // exportExistingBackup outputs exact raw bytes as-is (no double-encryption on encrypted, no encryption added to plain)
        await service.exportExistingBackup(
          fileName: 'backup_20261201_090000.tally',
          isCloud: false,
          fileAccess: fileAccess,
        );
        expect(
          savedExports['backup_20261201_090000.tally'],
          equals(encLocalBytes),
        );
        await service.exportExistingBackup(
          fileName: 'backup_20261201_080000.tally',
          isCloud: false,
          fileAccess: fileAccess,
        );
        expect(
          savedExports['backup_20261201_080000.tally'],
          equals(plainLocalBytes),
        );

        // Updating passphrase resets throttle digests again
        expect(await service.hasLocalDataChangedForLocalBackup(), isFalse);
        await service.enableOrUpdateBackupEncryption('NewPassphrase-7788');
        expect(await service.hasLocalDataChangedForLocalBackup(), isTrue);

        // Disabling passphrase strips `"passphrase"` completely from ti_preference JSON
        await service.disableBackupEncryption();
        expect(
          (await service.watchBackupEncryptionStatus().first).enabled,
          isFalse,
        );
        final prefRow =
            await (db.select(db.preferences)
                  ..where((t) => t.key.equals(prefKeyBackupEncryptionConfig)))
                .getSingle();
        expect(prefRow.value.contains('passphrase'), isFalse);
        expect(prefRow.value.contains('NewPassphrase'), isFalse);
        expect(prefRow.value.contains(pass1), isFalse);

        // Subsequent backups revert to plain v1 ZIP, and converter-style plain v1 archive still restores seamlessly
        final postDisable = await service.createLocalBackup(
          customFileName: 'backup_20261203_100000.tally',
        );
        expect(postDisable.isEncrypted, isFalse);
        expect(
          isEncryptedTallyBytes(
            await service.readLocalBackupBytes(postDisable.fileName),
          ),
          isFalse,
        );

        final restoredPlain = await service.restoreFromBytes(plainLocalBytes);
        expect(restoredPlain.noteCount, 3);
      },
    );

    test(
      'keeps sync/revisions/*, .sync_base/*, sync conflict_*.tally, and pre-restore conflict_*.tally strictly unencrypted while encrypting 24h sync auto-archive backup_*.tally, and guarantees zero DB/conflict side-effects on wrong passphrase or tampered ciphertext',
      () async {
        final tempRoot = await Directory.systemTemp.createTemp(
          'tally_enc_4channel_',
        );
        final server = await _LoopbackWebDavServer.start();
        var now = 1797000000000;
        final dbA = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        final dbB = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(() async {
          await server.close();
          await dbA.close();
          await dbB.close();
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });

        await _seedAll22Tables(dbA);
        final bkDirA = Directory(p.join(tempRoot.path, 'bk_a'));
        final attDirA = Directory(p.join(tempRoot.path, 'att_a'))
          ..createSync(recursive: true);
        final bkDirB = Directory(p.join(tempRoot.path, 'bk_b'));
        final attDirB = Directory(p.join(tempRoot.path, 'att_b'))
          ..createSync(recursive: true);

        await File(
          p.join(attDirA.path, '7a8b9c0d1e2f.jpg'),
        ).writeAsBytes(<int>[0xFF, 0xD8, 0xFF, 9]);
        await File(p.join(attDirA.path, 'nested', 'e3f1a2b4c5d6.png'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(<int>[0x89, 0x50, 0x4E, 0x47, 8]);

        final svcA = TallyBackupService(
          dbA,
          reminderService: ReminderService(
            dbA,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async => bkDirA,
          attachmentsDirectoryProvider: () async => attDirA,
        );
        final svcB = TallyBackupService(
          dbB,
          reminderService: ReminderService(
            dbB,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async => bkDirB,
          attachmentsDirectoryProvider: () async => attDirB,
        );

        final davCfg = WebDavConfig(
          serverUrl: server.baseUrl,
          username: server.expectedUser,
          password: server.expectedPass,
          remoteDirectory: '/TallySyncBoundary',
          autoBackupEnabled: true,
        );
        await svcA.saveWebDavConfig(davCfg);
        await svcB.saveWebDavConfig(davCfg);
        await svcA.saveCloudSyncSettings(
          const CloudSyncSettings(
            backend: CloudBackendType.webdav,
            explicitBackend: true,
            deviceId: 'devA',
            deviceName: 'Device A',
            autoArchiveBackupEnabled: true,
          ),
        );
        await svcB.saveCloudSyncSettings(
          const CloudSyncSettings(
            backend: CloudBackendType.webdav,
            explicitBackend: true,
            deviceId: 'devB',
            deviceName: 'Device B',
            autoArchiveBackupEnabled: false,
          ),
        );

        // Device A enables passphrase A; Device B enables a DIFFERENT passphrase B!
        const passA = 'DeviceA-Pass-2026';
        const passB = 'CompletelyDifferent-DeviceB';
        await svcA.enableOrUpdateBackupEncryption(passA);
        await svcB.enableOrUpdateBackupEncryption(passB);

        // 1. Device A pushes r1 with autoArchiveBackupEnabled = true:
        // - sync/revisions/db_r1_*.tally MUST be plain unencrypted ZIP!
        // - local .sync_base/*.tally MUST be plain unencrypted ZIP!
        // - 24h auto-archive backup_*.tally in cloud root MUST be encrypted TALLYENC!
        final pushA = await svcA.syncNow();
        expect(pushA.status, CloudSyncStatus.pushed);
        expect(pushA.revision, 1);

        final syncRevPaths = server.files.keys
            .where(
              (k) =>
                  k.startsWith('/dav/TallySyncBoundary/sync/revisions/db_r1'),
            )
            .toList();
        expect(syncRevPaths, hasLength(1));
        final syncRevBytes = server.files[syncRevPaths.single]!;
        expect(isEncryptedTallyBytes(syncRevBytes), isFalse);
        expect(ZipArchive.decode(syncRevBytes)['database.json'], isNotNull);

        final syncBaseDirA = Directory('${attDirA.path}.sync_base');
        expect(await syncBaseDirA.exists(), isTrue);
        final baseTallyFiles = syncBaseDirA
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.tally'))
            .toList();
        expect(baseTallyFiles, isNotEmpty);
        for (final bf in baseTallyFiles) {
          expect(isEncryptedTallyBytes(bf.readAsBytesSync()), isFalse);
        }

        final cloudArchivePaths = server.files.keys
            .where((k) => p.posix.basename(k).startsWith('backup_'))
            .toList();
        expect(cloudArchivePaths, hasLength(1));
        expect(
          isEncryptedTallyBytes(server.files[cloudArchivePaths.single]!),
          isTrue,
        );

        // 2. Device B pulls r1 seamlessly despite having a completely different backup passphrase!
        final pullB = await svcB.syncNow();
        expect(pullB.status, CloudSyncStatus.pulled);
        expect(pullB.revision, 1);
        expect(await dbB.select(dbB.notes).get(), hasLength(3));

        // 3. Device A & Device B modify the SAME note Row ID=1 concurrently -> sync conflict:
        // Both local and remote `conflict_*.tally` MUST be plain unencrypted v1 .tally!
        now += 10000;
        await (dbB.update(dbB.notes)..where((n) => n.id.equals(1))).write(
          NotesCompanion(
            content: const Value('Device B 修改便签 1'),
            updateTime: Value(now),
          ),
        );
        expect((await svcB.syncNow()).revision, 2);

        now += 5000;
        await (dbA.update(dbA.notes)..where((n) => n.id.equals(1))).write(
          NotesCompanion(
            content: const Value('Device A 并发冲突修改便签 1'),
            updateTime: Value(now),
          ),
        );
        final conflictRes = await svcA.syncNow();
        expect(conflictRes.status, CloudSyncStatus.conflict);
        expect(conflictRes.conflictBackupFileName, isNotNull);

        final localConflictBytes = await svcA.readLocalBackupBytes(
          conflictRes.conflictBackupFileName!,
        );
        expect(isEncryptedTallyBytes(localConflictBytes), isFalse);
        expect(
          ZipArchive.decode(localConflictBytes)['manifest.json'],
          isNotNull,
        );

        final remoteConflictPaths = server.files.keys
            .where((k) => p.posix.basename(k).startsWith('conflict_'))
            .toList();
        expect(remoteConflictPaths, isNotEmpty);
        for (final rcp in remoteConflictPaths) {
          expect(isEncryptedTallyBytes(server.files[rcp]!), isFalse);
        }

        // 4. Create an encrypted backup on Device A, then test zero-side-effect errors + atomic restore on Device B
        final encMetaA = await svcA.createLocalBackup(
          customFileName: 'backup_20261205_120000.tally',
        );
        final encBytesA = await svcA.readLocalBackupBytes(encMetaA.fileName);
        expect(isEncryptedTallyBytes(encBytesA), isTrue);

        // Add unbacked-up sentinel note on Device B so any premature pre-restore protection archiving would be caught
        now += 20000;
        await dbB
            .into(dbB.notes)
            .insert(
              NotesCompanion.insert(
                id: const Value(999),
                title: const Value('B 未备份哨兵便签'),
                content: '密码错误或篡改时绝不能被清库或生成垃圾冲突包',
                createTime: now,
                updateTime: now,
              ),
            );
        expect(await svcB.listLocalBackups(), isEmpty);

        // (a) Calling restoreFromBytes without passphrase -> authRequired, 0 DB changes, 0 conflict_*.tally
        await expectLater(
          svcB.restoreFromBytes(encBytesA),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.authRequired,
            ),
          ),
        );
        expect(await dbB.select(dbB.notes).get(), hasLength(4));
        expect(await svcB.listLocalBackups(), isEmpty);

        // (b) Wrong passphrase -> authRequired, 0 DB changes, 0 conflict_*.tally
        await expectLater(
          svcB.decryptAndVerifyBackupBytes(
            encBytesA,
            passphrase: 'Wrong-Passphrase-000',
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.authRequired,
            ),
          ),
        );
        await expectLater(
          svcB.restoreFromBytes(encBytesA, passphrase: 'Wrong-Passphrase-000'),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.authRequired,
            ),
          ),
        );
        expect(await dbB.select(dbB.notes).get(), hasLength(4));
        expect(await svcB.listLocalBackups(), isEmpty);

        // (c) Tampered ciphertext with RIGHT passphrase -> corruptData, 0 DB changes, 0 conflict_*.tally
        final tamperedEnc = Uint8List.fromList(encBytesA);
        tamperedEnc[tamperedEnc.length - 25] ^= 0x01;
        await expectLater(
          svcB.decryptAndVerifyBackupBytes(tamperedEnc, passphrase: passA),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.corruptData,
            ),
          ),
        );
        await expectLater(
          svcB.restoreFromBytes(tamperedEnc, passphrase: passA),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.corruptData,
            ),
          ),
        );
        expect(await dbB.select(dbB.notes).get(), hasLength(4));
        expect(await svcB.listLocalBackups(), isEmpty);

        // (d) Valid passphrase via pre-decrypt -> restoreFromBytes:
        // - Pre-restore protection archive `conflict_*.tally` saved on Device B MUST be plain unencrypted v1 .tally!
        // - All 22 tables (including > 2^53 BigInt asset balance) & attachments restore intact!
        // - Device B's local `backup_encryption_config` (`passB`) in `ti_preference` is preserved untouched!
        final preVerifiedPlain = await svcB.decryptAndVerifyBackupBytes(
          encBytesA,
          passphrase: passA,
        );
        expect(isEncryptedTallyBytes(preVerifiedPlain), isFalse);
        await svcB.restoreFromBytes(
          preVerifiedPlain,
          sourceFileName: encMetaA.fileName,
        );

        final bLocalBackupsAfterRestore = await svcB.listLocalBackups();
        expect(bLocalBackupsAfterRestore, hasLength(1));
        expect(
          bLocalBackupsAfterRestore.single.fileName,
          startsWith('conflict_'),
        );
        expect(bLocalBackupsAfterRestore.single.isEncrypted, isFalse);
        final bProtectionBytes = await svcB.readLocalBackupBytes(
          bLocalBackupsAfterRestore.single.fileName,
        );
        expect(isEncryptedTallyBytes(bProtectionBytes), isFalse);

        final notesAfterRestore = await dbB.select(dbB.notes).get();
        expect(notesAfterRestore, hasLength(3));
        expect(
          notesAfterRestore.firstWhere((n) => n.id == 1).content,
          'Device A 并发冲突修改便签 1',
        );
        final asset10 = await (dbB.select(
          dbB.assets,
        )..where((a) => a.id.equals(10))).getSingle();
        expect(asset10.balanceMinor, BigInt.parse('9007199254740999'));
        expect(
          await File(p.join(attDirB.path, '7a8b9c0d1e2f.jpg')).exists(),
          isTrue,
        );
        expect((await svcB.getBackupEncryptionConfig()).passphrase, passB);
      },
    );

    test(
      'retains isEncrypted badge across SAF external directory & WebDAV listings, prunes deleted keys, and flags truncated 8..15B TALLYENC prefixes consistently',
      () async {
        final tempRoot = await Directory.systemTemp.createTemp(
          'tally_enc_saf_cloud_list_',
        );
        final server = await _LoopbackWebDavServer.start();
        var now = 1797200000000;
        final db = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(() async {
          await server.close();
          await db.close();
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });

        await _seedAll22Tables(db);
        final sandboxDir = Directory(p.join(tempRoot.path, 'sandbox'))
          ..createSync(recursive: true);
        final attDir = Directory(p.join(tempRoot.path, 'att'))
          ..createSync(recursive: true);
        await File(
          p.join(attDir.path, '7a8b9c0d1e2f.jpg'),
        ).writeAsBytes(<int>[0xFF, 0xD8, 0xFF, 1]);
        await File(p.join(attDir.path, 'nested', 'e3f1a2b4c5d6.png'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(<int>[0x89, 0x50, 0x4E, 0x47, 2]);

        // 1. Truncated 10-byte "TALLYENC\x01\x00" file in local directory is flagged isEncrypted: true
        await File(
          p.join(sandboxDir.path, 'backup_truncated.tally'),
        ).writeAsBytes(<int>[...ascii.encode(tallyEncryptedMagic), 0x01, 0x00]);

        final safStore = <String, Uint8List>{};
        final safFileAccess = FileAccess(
          onPickBackupDirectory: (_) async => ExternalBackupDirBinding(
            mode: ExternalBackupDirMode.androidSafTree,
            locator: 'content://com.android.externalstorage/tree/primary:Tally',
            displayPath: '内部存储/Tally',
            boundAtMs: now,
          ),
          onCheckDirectoryAccessible: (_) async => true,
          onListDirectoryFiles: (_) async => <ExternalBackupFileEntry>[
            for (final e in safStore.entries)
              ExternalBackupFileEntry(
                fileName: e.key,
                sizeBytes: e.value.length,
                modifiedAtMs: now,
              ),
          ],
          onWriteDirectoryFile: (_, name, bytes) async {
            safStore[name] = Uint8List.fromList(bytes);
          },
          onReadDirectoryFile: (_, name) async {
            final data = safStore[name];
            if (data == null) {
              throw const Failure(FailureCode.storageUnavailable, 'SAF 文件不存在');
            }
            return Uint8List.fromList(data);
          },
          onDeleteDirectoryFile: (_, name) async {
            safStore.remove(name);
          },
        );

        final svc = TallyBackupService(
          db,
          reminderService: ReminderService(
            db,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async => sandboxDir,
          attachmentsDirectoryProvider: () async => attDir,
          fileAccess: safFileAccess,
        );

        final sandboxListed = await svc.listLocalBackups();
        expect(
          sandboxListed
              .firstWhere((e) => e.fileName == 'backup_truncated.tally')
              .isEncrypted,
          isTrue,
        );
        await svc.deleteLocalBackup('backup_truncated.tally');

        await svc.saveWebDavConfig(
          WebDavConfig(
            serverUrl: server.baseUrl,
            username: server.expectedUser,
            password: server.expectedPass,
            remoteDirectory: '/SafCloudEnc',
          ),
        );
        await svc.setCloudBackend(CloudBackendType.webdav);
        await svc.enableOrUpdateBackupEncryption('SafCloudPass2026!');
        await svc.bindExternalBackupDirectory();

        final safEnc = await svc.createLocalBackup(
          customFileName: 'backup_20261209_100000.tally',
        );
        final davEnc = await svc.uploadBackupToWebDav(
          customFileName: 'backup_20261209_100500.tally',
        );
        expect(safEnc.isEncrypted, isTrue);
        expect(davEnc.isEncrypted, isTrue);

        // Even after disabling encryption (which omits passphrase), SAF & WebDAV listings still identify historical encrypted archives!
        await svc.disableBackupEncryption();
        final plainSaf = await svc.createLocalBackup(
          customFileName: 'backup_20261209_110000.tally',
        );
        expect(plainSaf.isEncrypted, isFalse);

        final listedSaf = await svc.listLocalBackups();
        expect(
          listedSaf
              .firstWhere((e) => e.fileName == 'backup_20261209_100000.tally')
              .isEncrypted,
          isTrue,
        );
        expect(
          listedSaf
              .firstWhere((e) => e.fileName == 'backup_20261209_110000.tally')
              .isEncrypted,
          isFalse,
        );

        final listedDav = await svc.listWebDavBackups();
        expect(
          listedDav
              .firstWhere((e) => e.fileName == 'backup_20261209_100500.tally')
              .isEncrypted,
          isTrue,
        );

        // Deleting removes keys cleanly from knownEncryptedFiles
        await svc.deleteLocalBackup('backup_20261209_100000.tally');
        await svc.deleteWebDavBackup('backup_20261209_100500.tally');
        expect(
          (await svc.getBackupEncryptionConfig()).knownEncryptedFiles,
          isEmpty,
        );
      },
    );
  });
}
