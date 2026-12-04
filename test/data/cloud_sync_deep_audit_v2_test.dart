import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/backup/backup_sync_scheduler.dart';
import 'package:tallyisle/data/backup/s3_client.dart';
import 'package:tallyisle/data/backup/tally_backup_service.dart';
import 'package:tallyisle/data/backup/webdav_client.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/reminder/reminder_service.dart';
import 'package:tallyisle/data/tools/bill_attachment_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/auto_map_rules.dart';
import 'package:tallyisle/domain/rules/budget_rules.dart';
import 'package:tallyisle/domain/rules/cloud_sync_merge_rules.dart';
import 'package:tallyisle/domain/rules/cloud_sync_rules.dart';
import 'package:tallyisle/domain/rules/tally_backup.dart';
import 'package:tallyisle/platform/files.dart';
import 'package:tallyisle/platform/notifications.dart';

final class _DeepAuditS3Server {
  _DeepAuditS3Server._(this._server);

  final HttpServer _server;
  final Map<String, Uint8List> objects = <String, Uint8List>{};
  final Map<String, DateTime> modifiedAt = <String, DateTime>{};
  final Map<String, String> etags = <String, String>{};
  final Map<String, int> putCountsByKey = <String, int>{};
  final List<String> ifMatchHeadersOnHead = <String>[];
  DateTime? simulatedServerDateUtc;
  int? failStatusOnPrefix;
  String? failPrefix;
  int? failPutBackupWithStatus;
  bool enforceIfMatch = true;
  bool redirectFirstRequestWithBucketRegion = false;
  bool _redirectedOnce = false;
  String? lastSignedRegion;

  static const String bucket = 'audit-v2-bucket';
  static const String accessKey = 'AKIA_AUDIT_V2';
  static const String secretKey = 'audit_v2_secret_key';

  String get endpoint => 'http://127.0.0.1:${_server.port}';

  S3Config buildConfig({
    String prefix = 'TallyIsle',
    String region = 'us-east-1',
  }) => S3Config(
    endpoint: endpoint,
    region: region,
    bucket: bucket,
    accessKeyId: accessKey,
    secretAccessKey: secretKey,
    remotePrefix: prefix,
    forcePathStyle: true,
  );

  static Future<_DeepAuditS3Server> start() async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final srv = _DeepAuditS3Server._(http);
    http.listen(srv._handle);
    return srv;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    try {
      final builder = BytesBuilder(copy: false);
      await for (final chunk in req) {
        builder.add(chunk);
      }
      final body = builder.takeBytes();

      if (simulatedServerDateUtc != null) {
        req.response.headers.set(
          HttpHeaders.dateHeader,
          HttpDate.format(simulatedServerDateUtc!),
        );
      }

      final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
      final credMatch = RegExp(
        r'Credential=[^/]+/\d+/([^/]+)/s3/',
      ).firstMatch(auth);
      if (credMatch != null) {
        lastSignedRegion = credMatch.group(1);
      }

      if (redirectFirstRequestWithBucketRegion && !_redirectedOnce) {
        _redirectedOnce = true;
        req.response.statusCode = HttpStatus.movedPermanently;
        req.response.headers.set('x-amz-bucket-region', 'eu-central-1');
        await req.response.close();
        return;
      }

      final segs = req.uri.pathSegments;
      if (segs.isEmpty || segs.first != bucket) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      final key = segs.skip(1).join('/');

      if (failPrefix != null &&
          failStatusOnPrefix != null &&
          (key.startsWith(failPrefix!) ||
              (req.uri.queryParameters['prefix'] ?? '').startsWith(
                failPrefix!,
              ))) {
        req.response.statusCode = failStatusOnPrefix!;
        await req.response.close();
        return;
      }

      if (req.method == 'GET' && req.uri.queryParameters['list-type'] == '2') {
        final prefix = req.uri.queryParameters['prefix'] ?? '';
        final delimiter = req.uri.queryParameters['delimiter'] ?? '';
        final matching =
            objects.keys.where((k) => k.startsWith(prefix)).toList()..sort();
        final sb = StringBuffer()
          ..write('<?xml version="1.0" encoding="UTF-8"?>')
          ..write('<ListBucketResult><IsTruncated>false</IsTruncated>');
        for (final k in matching) {
          final rest = k.substring(prefix.length);
          if (delimiter == '/' && rest.contains('/')) continue;
          final mod = (modifiedAt[k] ?? DateTime.now().toUtc())
              .toIso8601String();
          final sz = objects[k]!.length;
          sb.write(
            '<Contents><Key><![CDATA[$k]]></Key>'
            '<LastModified>$mod</LastModified>'
            '<Size>$sz</Size></Contents>',
          );
        }
        sb.write('</ListBucketResult>');
        final xmlBytes = utf8.encode(sb.toString());
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType('application', 'xml');
        req.response.contentLength = xmlBytes.length;
        req.response.add(xmlBytes);
        await req.response.close();
        return;
      }

      switch (req.method) {
        case 'PUT':
          if (onBeforePutKey != null) {
            await onBeforePutKey!(key);
          }
          if (failPutBackupWithStatus != null &&
              key.contains('/conflict_') &&
              key.endsWith('.tally')) {
            req.response.statusCode = failPutBackupWithStatus!;
            await req.response.close();
            return;
          }
          final ifMatch = req.headers.value(HttpHeaders.ifMatchHeader);
          if (key.endsWith('/sync/head.json') && ifMatch != null) {
            ifMatchHeadersOnHead.add(ifMatch);
          }
          if (enforceIfMatch && ifMatch != null) {
            final curEtag = etags[key];
            if (curEtag == null || curEtag != ifMatch) {
              req.response.statusCode = HttpStatus.preconditionFailed;
              await req.response.close();
              return;
            }
          }
          objects[key] = body;
          modifiedAt[key] = simulatedServerDateUtc ?? DateTime.now().toUtc();
          final newEtag = '"${sha256Hex(body).substring(0, 32)}"';
          etags[key] = newEtag;
          putCountsByKey[key] = (putCountsByKey[key] ?? 0) + 1;
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.etagHeader, newEtag);
          await req.response.close();
        case 'HEAD':
          final data = objects[key];
          if (data == null) {
            req.response.statusCode = HttpStatus.notFound;
          } else {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.set(
              HttpHeaders.contentLengthHeader,
              '${data.length}',
            );
            final etag = etags[key];
            if (etag != null) {
              req.response.headers.set(HttpHeaders.etagHeader, etag);
            }
          }
          await req.response.close();
        case 'GET':
          final data = objects[key];
          if (data == null) {
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
            return;
          }
          final etag = etags[key] ?? '"${sha256Hex(data).substring(0, 32)}"';
          if (req.headers.value(HttpHeaders.ifNoneMatchHeader) == etag) {
            req.response.statusCode = HttpStatus.notModified;
            req.response.headers.set(HttpHeaders.etagHeader, etag);
            await req.response.close();
            return;
          }
          if (onBeforeGetKey != null) {
            await onBeforeGetKey!(key);
          }
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.etagHeader, etag);
          req.response.contentLength = data.length;
          req.response.add(data);
          await req.response.close();
        case 'DELETE':
          modifiedAt.remove(key);
          etags.remove(key);
          final existed = objects.remove(key) != null;
          req.response.statusCode = existed
              ? HttpStatus.noContent
              : HttpStatus.notFound;
          await req.response.close();
        default:
          req.response.statusCode = HttpStatus.methodNotAllowed;
          await req.response.close();
      }
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  Future<void> Function(String key)? onBeforeGetKey;
  Future<void> Function(String key)? onBeforePutKey;
}

Map<String, List<Map<String, Object?>>> _buildBaseMergeTables({
  List<Map<String, Object?>>? accountBooks,
  List<Map<String, Object?>>? currencies,
  List<Map<String, Object?>>? assets,
  List<Map<String, Object?>>? categories,
  List<Map<String, Object?>>? records,
  List<Map<String, Object?>>? budgets,
  List<Map<String, Object?>>? assetBooks,
  List<Map<String, Object?>>? recordPeriods,
  List<Map<String, Object?>>? autoMaps,
  List<Map<String, Object?>>? notes,
  List<Map<String, Object?>>? bankCards,
  List<Map<String, Object?>>? reminderEvents,
  List<Map<String, Object?>>? recordTemplates,
}) {
  final m = <String, List<Map<String, Object?>>>{
    for (final t in tallyBusinessTables) t: <Map<String, Object?>>[],
  };
  m['account_book'] =
      accountBooks ??
      <Map<String, Object?>>[
        <String, Object?>{
          'id': 1,
          'type': 1,
          'name': '主账本',
          'cover': '',
          'sort': 1,
          'status': 0,
          'start_day': 1,
          'create_date': 1000,
          'display_way': 0,
          'extra_info': null,
        },
      ];
  m['currency'] =
      currencies ??
      <Map<String, Object?>>[
        <String, Object?>{
          'code': 'CNY',
          'name': '人民币',
          'symbol': '¥',
          'type': 0,
          'rate_to_anchor': '1',
          'anchor_code': 'CNY',
          'rate_refresh_time': 0,
          'icon': '',
          'enable': true,
        },
      ];
  m['record_category'] =
      categories ??
      <Map<String, Object?>>[
        <String, Object?>{
          'id': 1,
          'name': '餐饮',
          'icon': 'food',
          'type': 0,
          'sort': 1,
          'parent_cat_id': noRef,
          'color_fill': null,
          'platform_id': noRef,
          'account_book_id': 1,
          'is_hide': false,
          'extra_info': null,
        },
      ];
  m['asset'] =
      assets ??
      <Map<String, Object?>>[
        <String, Object?>{
          'id': 1,
          'name': '钱包',
          'balance_minor': '100000',
          'type': AssetType.normal,
          'sub_type': -1,
          'create_date': 1000,
          'sort': 1,
          'icon': 'wallet',
          'remark': null,
          'init_money_minor': '100000',
          'is_default': false,
          'is_effective_asset': 1,
          'used_times': 0,
          'color': null,
          'status': AssetStatus.active,
          'extra_info': null,
          'loan_info': null,
          'credit_info': null,
          'fixed_deposit_info': null,
          'group_name': null,
          'currency': 'CNY',
        },
      ];
  if (records != null) m['record'] = records;
  if (budgets != null) m['budget'] = budgets;
  if (assetBooks != null) m['asset_book'] = assetBooks;
  if (recordPeriods != null) m['record_period'] = recordPeriods;
  if (autoMaps != null) m['auto_map'] = autoMaps;
  if (notes != null) m['note'] = notes;
  if (bankCards != null) m['bank_card'] = bankCards;
  if (reminderEvents != null) m['reminder_event'] = reminderEvents;
  if (recordTemplates != null) m['record_template'] = recordTemplates;
  return m;
}

Map<String, List<Map<String, Object?>>> _deepCloneTables(
  Map<String, List<Map<String, Object?>>> src,
) => <String, List<Map<String, Object?>>>{
  for (final e in src.entries)
    e.key: <Map<String, Object?>>[
      for (final r in e.value) Map<String, Object?>.of(r),
    ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  setUp(() {
    HttpOverrides.global = null;
  });

  group(
    'Domain & Three-Way Merge Audit Fixes (P0-02, P0-05..07, P1-08, P2-02, P2-04)',
    () {
      test(
        'P0-02: decideSyncAction forces conflict when localFullReplaceSinceLastSync is true even if remote revision did not advance',
        () {
          final shaR1 = 'a' * 64;
          final shaRestored = 'b' * 64;
          final head = CloudSyncHead(
            format: currentCloudSyncHeadFormat,
            revision: 5,
            dataSha256: shaR1,
            databasePath: 'sync/revisions/db_r5_aaaaaaaaaaaaaaaa.tally',
            updatedAtMs: 1700000000000,
            deviceId: 'devA',
            deviceName: 'Phone',
            recordCount: 10,
            attachmentFiles: const <String>[],
          );
          final cursor = LocalSyncCursor(
            lastSyncedRevision: 5,
            lastSyncedDataSha256: shaR1,
            lastSyncedAtMs: 1700000000000,
            targetFingerprint: 'fp1',
            localFullReplaceSinceLastSync: true,
          );

          final decision = decideSyncAction(
            cursor: cursor,
            localDataSha256: shaRestored,
            isLocalFreshEmpty: false,
            remoteHead: head,
            hasRemoteOrphanLatestDb: false,
          );
          expect(decision.action, SyncActionType.conflict);

          // Explicit useLocal resolution still pushes cleanly
          final resolvedLocal = decideSyncAction(
            cursor: cursor,
            localDataSha256: shaRestored,
            isLocalFreshEmpty: false,
            remoteHead: head,
            hasRemoteOrphanLatestDb: false,
            resolution: SyncConflictResolution.useLocal,
          );
          expect(resolvedLocal.action, SyncActionType.pushLocal);
        },
      );

      test(
        'P0-05 & P2-02: HTTP Date parser, strong content ETag filter, and Fail-Closed ConflictAttachmentRefLock',
        () {
          expect(
            parseHttpDateHeaderMs('Wed, 25 Nov 2026 08:30:00 GMT'),
            DateTime.utc(2026, 11, 25, 8, 30, 0).millisecondsSinceEpoch,
          );
          expect(parseHttpDateHeaderMs('not-a-date'), isNull);

          // Rejects weak ETags and coarse Nginx/Apache mtime-size hex ETags!
          expect(isReliableStrongContentEtag('W/"abcdef0123456789"'), isFalse);
          expect(isReliableStrongContentEtag('"65f1a2b3-1c4"'), isFalse);
          expect(
            isReliableStrongContentEtag('"1a2b3c-4d5e-6f708192"'),
            isFalse,
          );
          expect(
            isReliableStrongContentEtag('"d41d8cd98f00b204e9800998ecf8427e"'),
            isTrue,
          );

          // ConflictAttachmentRefLock 30-day soft-delete retention & Fail-Closed manifest validation
          final lock = ConflictAttachmentRefLock(
            conflictFileName: 'conflict_abcd1234_20261125_120000.tally',
            createdAtMs: 1000,
            attachmentFiles: <String>['${'c' * 64}__bill.jpg'],
            attachmentManifest: <String, String>{
              'attachments/bill.jpg': 'c' * 64,
            },
          );
          expect(lock.isExpiredAt(1000 + 999 * 24 * 60 * 60 * 1000), isFalse);
          final softDeleted = lock.markCloudArchiveDeleted(5000);
          expect(
            softDeleted.isExpiredAt(5000 + defaultAttachmentGcGraceMs - 1),
            isFalse,
          );
          expect(
            softDeleted.isExpiredAt(5000 + defaultAttachmentGcGraceMs),
            isTrue,
          );

          expect(
            () => ConflictAttachmentRefLock.fromJson(<String, Object?>{
              'conflictFileName': 'conflict_abcd1234_20261125_120000.tally',
              'createdAtMs': 1000,
              'attachmentFiles': const <String>[],
              'attachmentManifest': <String, Object?>{
                'attachments/bad.jpg': 'not-hex-64',
              },
            }),
            throwsA(
              isA<Failure>().having(
                (f) => f.code,
                'code',
                FailureCode.corruptData,
              ),
            ),
          );
        },
      );

      test(
        'P0-06 & P0-07: Three-way merge aborts on empty account_book, orphan asset_book, and concurrent double debt repayment',
        () {
          // 1. P0-06: Device A deletes empty book #2, Device B deletes empty book #1 -> must abort!
          final twoBooksBase = _buildBaseMergeTables(
            accountBooks: <Map<String, Object?>>[
              <String, Object?>{
                'id': 1,
                'type': 1,
                'name': '账本1',
                'cover': '',
                'sort': 1,
                'status': 0,
                'start_day': 1,
                'create_date': 1000,
                'display_way': 0,
                'extra_info': null,
              },
              <String, Object?>{
                'id': 2,
                'type': 1,
                'name': '账本2',
                'cover': '',
                'sort': 2,
                'status': 0,
                'start_day': 1,
                'create_date': 1000,
                'display_way': 0,
                'extra_info': null,
              },
            ],
            categories: const <Map<String, Object?>>[],
          );
          final localDel2 = _deepCloneTables(twoBooksBase)
            ..['account_book']!.removeWhere((b) => b['id'] == 2);
          final remoteDel1 = _deepCloneTables(twoBooksBase)
            ..['account_book']!.removeWhere((b) => b['id'] == 1);

          final emptyBooksRes = tryThreeWayMergeSyncSnapshots(
            baseLocalDiff: buildBaseLocalDiffRepresentation(
              baseTables: twoBooksBase,
              localTables: localDel2,
            ),
            localTables: localDel2,
            remoteTables: remoteDel1,
            remoteAttachmentChecksums: const <String, String>{},
            nowMs: 1700000000000,
          );
          expect(emptyBooksRes.merged, isFalse);

          // 2. P0-07a: Device A deletes empty book #2 while Device B binds asset #1 to book #2 (`asset_book(1, 2)`) -> must abort!
          final remoteBindBook2 = _deepCloneTables(twoBooksBase)
            ..['asset_book'] = <Map<String, Object?>>[
              <String, Object?>{'asset_id': 1, 'book_id': 2},
            ];
          final orphanAssetBookRes = tryThreeWayMergeSyncSnapshots(
            baseLocalDiff: buildBaseLocalDiffRepresentation(
              baseTables: twoBooksBase,
              localTables: localDel2,
            ),
            localTables: localDel2,
            remoteTables: remoteBindBook2,
            remoteAttachmentChecksums: const <String, String>{},
            nowMs: 1700000000000,
          );
          expect(orphanAssetBookRes.merged, isFalse);

          // 3. P0-07b: Deleted category's orphan expense budget does NOT inflate R7 total budget
          final budgetBase = _buildBaseMergeTables(
            categories: <Map<String, Object?>>[
              <String, Object?>{
                'id': 1,
                'name': '餐饮',
                'icon': 'food',
                'type': 0,
                'sort': 1,
                'parent_cat_id': noRef,
                'color_fill': null,
                'platform_id': noRef,
                'account_book_id': 1,
                'is_hide': false,
                'extra_info': null,
              },
              <String, Object?>{
                'id': 2,
                'name': '可删分类',
                'icon': 'shop',
                'type': 0,
                'sort': 2,
                'parent_cat_id': noRef,
                'color_fill': null,
                'platform_id': noRef,
                'account_book_id': 1,
                'is_hide': false,
                'extra_info': null,
              },
            ],
            budgets: <Map<String, Object?>>[
              <String, Object?>{
                'id': 1,
                'budget_type': BudgetTypeCode.total,
                'record_cat_id': noRef,
                'amount_minor': '200000',
                'book_id': 1,
                'section': '2026-11',
                'create_date': 1000,
                'extra_info': BudgetExtra(
                  baseMinor: BigInt.from(200000),
                ).toJsonString(),
              },
              <String, Object?>{
                'id': 2,
                'budget_type': BudgetTypeCode.expenseCategory,
                'record_cat_id': 2,
                'amount_minor': '180000',
                'book_id': 1,
                'section': '2026-11',
                'create_date': 1000,
                'extra_info': BudgetExtra(
                  baseMinor: BigInt.from(180000),
                ).toJsonString(),
              },
            ],
          );
          // Device A deletes category #2 & its budget #2, and adds budget #3 (1500.00) on category #1
          final localCatDel = _deepCloneTables(budgetBase);
          localCatDel['record_category']!.removeWhere((c) => c['id'] == 2);
          localCatDel['budget']!.removeWhere((b) => b['id'] == 2);
          localCatDel['budget']!.add(<String, Object?>{
            'id': 3,
            'budget_type': BudgetTypeCode.expenseCategory,
            'record_cat_id': 1,
            'amount_minor': '150000',
            'book_id': 1,
            'section': '2026-11',
            'create_date': 1500,
            'extra_info': BudgetExtra(
              baseMinor: BigInt.from(150000),
            ).toJsonString(),
          });
          final remoteUnchangedBudget = _deepCloneTables(budgetBase);
          final budgetMerged = tryThreeWayMergeSyncSnapshots(
            baseLocalDiff: buildBaseLocalDiffRepresentation(
              baseTables: budgetBase,
              localTables: localCatDel,
            ),
            localTables: localCatDel,
            remoteTables: remoteUnchangedBudget,
            remoteAttachmentChecksums: const <String, String>{},
            nowMs: 1700000000000,
          );
          expect(budgetMerged.merged, isTrue);
          final mergedTotal = budgetMerged.mergedTables!['budget']!.singleWhere(
            (b) => b['record_cat_id'] == noRef,
          );
          expect(mergedTotal['amount_minor'], '200000');

          // 4. P0-07c: Concurrent double debt repayment (`1000.00` debt, both sides repay `1000.00`) -> aborts merge!
          final debtBase = _buildBaseMergeTables(
            assets: <Map<String, Object?>>[
              <String, Object?>{
                'id': 1,
                'name': '储蓄卡',
                'balance_minor': '500000',
                'type': AssetType.normal,
                'sub_type': -1,
                'create_date': 1000,
                'sort': 1,
                'icon': 'card',
                'remark': null,
                'init_money_minor': '500000',
                'is_default': false,
                'is_effective_asset': 1,
                'used_times': 0,
                'color': null,
                'status': AssetStatus.active,
                'extra_info': null,
                'loan_info': null,
                'credit_info': null,
                'fixed_deposit_info': null,
                'group_name': null,
                'currency': 'CNY',
              },
              <String, Object?>{
                'id': 2,
                'name': '李四借款',
                'balance_minor': '-100000',
                'type': AssetType.debt,
                'sub_type': AssetType.debtBorrow,
                'create_date': 1000,
                'sort': 2,
                'icon': 'debt',
                'remark': null,
                'init_money_minor': '0',
                'is_default': false,
                'is_effective_asset': 1,
                'used_times': 1,
                'color': null,
                'status': AssetStatus.active,
                'extra_info': null,
                'loan_info': '{"total_minor":100000}',
                'credit_info': null,
                'fixed_deposit_info': null,
                'group_name': null,
                'currency': 'CNY',
              },
            ],
            records: <Map<String, Object?>>[
              <String, Object?>{
                'record_id': 'borrow_init',
                'type': RecordType.borrowIn,
                'sub_type': RecordDirection.none,
                'money_minor': '100000',
                'remark': '借入',
                'record_time': 1000,
                'create_date': 1000,
                'record_cat_id': noRef,
                'asset_id': noRef,
                'from_asset_id': 2,
                'to_asset_id': 1,
                'account_book_id': 1,
                'period_id': noRef,
                'installment': null,
                'images': null,
                'platform_id': noRef,
                'discount_minor': '0',
                'exclude_budget': 0,
                'exclude_ex_in': 0,
                'rel_info': null,
                'extra_info': null,
              },
            ],
          );
          Map<String, List<Map<String, Object?>>> buildRepaySide(String recId) {
            final side = _deepCloneTables(debtBase);
            side['asset']![0]['balance_minor'] = '400000';
            side['asset']![1]['balance_minor'] = '0';
            side['asset']![1]['status'] = AssetStatus.settled;
            side['record']!.add(<String, Object?>{
              'record_id': recId,
              'type': RecordType.repay,
              'sub_type': RecordDirection.none,
              'money_minor': '100000',
              'remark': '还款',
              'record_time': 2000,
              'create_date': 2000,
              'record_cat_id': noRef,
              'asset_id': noRef,
              'from_asset_id': 1,
              'to_asset_id': 2,
              'account_book_id': 1,
              'period_id': noRef,
              'installment': null,
              'images': null,
              'platform_id': noRef,
              'discount_minor': '0',
              'exclude_budget': 0,
              'exclude_ex_in': 0,
              'rel_info': null,
              'extra_info': null,
            });
            return side;
          }

          final debtLocal = buildRepaySide('repay_a');
          final debtRemote = buildRepaySide('repay_b');
          final overRepaidRes = tryThreeWayMergeSyncSnapshots(
            baseLocalDiff: buildBaseLocalDiffRepresentation(
              baseTables: debtBase,
              localTables: debtLocal,
            ),
            localTables: debtLocal,
            remoteTables: debtRemote,
            remoteAttachmentChecksums: const <String, String>{},
            nowMs: 1700000000000,
          );
          expect(overRepaidRes.merged, isFalse);
        },
      );

      test(
        'P1-08 & P2-04: Re-keys colliding IDs on 5 leaf int-PK tables and deduplicates cross-TZ periodic catch-up with monotonic period_add_times',
        () {
          final base = _buildBaseMergeTables(
            recordPeriods: <Map<String, Object?>>[
              <String, Object?>{
                'id': 1,
                'record_type': 0,
                'sub_type': -1,
                'money_minor': '3500',
                'discount_minor': '0',
                'remark': '云存储月租',
                'record_cat_id': 1,
                'asset_id': 1,
                'from_asset_id': noRef,
                'to_asset_id': noRef,
                'book_id': 1,
                'period_type': 2,
                'period_type_date': '["15"]',
                'period_start_date': 1700000000000,
                'period_end_date': -1,
                'period_state': 0,
                'period_add_times': 5,
                'period_last_record_date': 1760486400000,
                'create_time': 1700000000000,
                'exclude_budget': 0,
                'exclude_ex_in': 0,
                'images': null,
                'tags': null,
                'extra_info': null,
              },
            ],
          );

          final local = _deepCloneTables(base);
          final remote = _deepCloneTables(base);

          // Colliding id = 1 added independently on BOTH devices across all 5 leaf int-PK tables!
          local['auto_map']!.add(<String, Object?>{
            'id': 1,
            'key': autoMapDraftKey,
            'map_info': '{"rawText":"星巴克 35.00"}',
          });
          remote['auto_map']!.add(<String, Object?>{
            'id': 1,
            'key': autoMapDraftKey,
            'map_info': '{"rawText":"麦当劳 28.00"}',
          });
          local['note']!.add(<String, Object?>{
            'id': 1,
            'title': 'A便签',
            'content': '内容A',
            'pinned': 0,
            'deleted_at': null,
            'create_time': 2000,
            'update_time': 2000,
          });
          remote['note']!.add(<String, Object?>{
            'id': 1,
            'title': 'B便签',
            'content': '内容B',
            'pinned': 0,
            'deleted_at': null,
            'create_time': 2100,
            'update_time': 2100,
          });
          local['bank_card']!.add(<String, Object?>{
            'id': 1,
            'card_type': 0,
            'card_name': '招行A',
            'card_no': '62250001',
            'card_owner': '甲',
            'valid_date': null,
            'cvv': null,
            'phone': null,
            'remark': null,
            'sort': 1,
            'create_date': 2000,
            'card_asset_id': 1,
            'extra_info': null,
          });
          remote['bank_card']!.add(<String, Object?>{
            'id': 1,
            'card_type': 0,
            'card_name': '工行B',
            'card_no': '62220002',
            'card_owner': '乙',
            'valid_date': null,
            'cvv': null,
            'phone': null,
            'remark': null,
            'sort': 1,
            'create_date': 2100,
            'card_asset_id': 1,
            'extra_info': null,
          });
          local['reminder_event']!.add(<String, Object?>{
            'id': 1,
            'reminder_time': 1200,
            'reminder_tip': '晚间记账A',
            'repeat_type': 0,
            'repeat_date': null,
            'enable': 1,
            'extra_info': null,
          });
          remote['reminder_event']!.add(<String, Object?>{
            'id': 1,
            'reminder_time': 540,
            'reminder_tip': '早间记账B',
            'repeat_type': 0,
            'repeat_date': null,
            'enable': 1,
            'extra_info': null,
          });
          local['record_template']!.add(<String, Object?>{
            'id': 1,
            'type': 0,
            'sub_type': -1,
            'remark': '模板A',
            'money_minor': '1500',
            'discount_minor': '0',
            'record_cat_id': 1,
            'asset_id': 1,
            'from_asset_id': noRef,
            'to_asset_id': noRef,
            'book_id': 1,
            'sort': 1,
            'auto_save': 0,
            'exclude_budget': 0,
            'exclude_ex_in': 0,
            'tags': null,
            'create_date': 2000,
            'extra_info': null,
          });
          remote['record_template']!.add(<String, Object?>{
            'id': 1,
            'type': 0,
            'sub_type': -1,
            'remark': '模板B',
            'money_minor': '2500',
            'discount_minor': '0',
            'record_cat_id': 1,
            'asset_id': 1,
            'from_asset_id': noRef,
            'to_asset_id': noRef,
            'book_id': 1,
            'sort': 1,
            'auto_save': 0,
            'exclude_budget': 0,
            'exclude_ex_in': 0,
            'tags': null,
            'create_date': 2100,
            'extra_info': null,
          });

          // P2-04: Cross-timezone periodic catch-up (UTC+8 midnight vs UTC-5 midnight = 13h apart, different local CalendarDate in UTC+8!)
          final utcPlus8Midnight = DateTime.utc(
            2026,
            11,
            14,
            16,
            0,
          ).millisecondsSinceEpoch;
          final utcMinus5Midnight = DateTime.utc(
            2026,
            11,
            15,
            5,
            0,
          ).millisecondsSinceEpoch;
          local['record']!.add(<String, Object?>{
            'record_id': 'per_tz_a',
            'type': 0,
            'sub_type': -1,
            'money_minor': '3500',
            'remark': '云存储月租',
            'record_time': utcPlus8Midnight,
            'create_date': utcPlus8Midnight,
            'record_cat_id': 1,
            'asset_id': 1,
            'from_asset_id': noRef,
            'to_asset_id': noRef,
            'account_book_id': 1,
            'period_id': 1,
            'installment': null,
            'images': null,
            'platform_id': noRef,
            'discount_minor': '0',
            'exclude_budget': 0,
            'exclude_ex_in': 0,
            'rel_info': null,
            'extra_info': null,
          });
          local['asset']![0]['balance_minor'] = '96500';
          // Suppose user on A previously deleted an old occurrence so base had 5 -> A has 6
          local['record_period']![0]['period_add_times'] = 6;
          local['record_period']![0]['period_last_record_date'] =
              utcPlus8Midnight;

          remote['record']!.add(<String, Object?>{
            'record_id': 'per_tz_b',
            'type': 0,
            'sub_type': -1,
            'money_minor': '3500',
            'remark': '云存储月租',
            'record_time': utcMinus5Midnight,
            'create_date': utcMinus5Midnight,
            'record_cat_id': 1,
            'asset_id': 1,
            'from_asset_id': noRef,
            'to_asset_id': noRef,
            'account_book_id': 1,
            'period_id': 1,
            'installment': null,
            'images': null,
            'platform_id': noRef,
            'discount_minor': '0',
            'exclude_budget': 0,
            'exclude_ex_in': 0,
            'rel_info': null,
            'extra_info': null,
          });
          remote['asset']![0]['balance_minor'] = '96500';
          remote['record_period']![0]['period_add_times'] = 6;
          remote['record_period']![0]['period_last_record_date'] =
              utcMinus5Midnight;

          final res = tryThreeWayMergeSyncSnapshots(
            baseLocalDiff: buildBaseLocalDiffRepresentation(
              baseTables: base,
              localTables: local,
            ),
            localTables: local,
            remoteTables: remote,
            remoteAttachmentChecksums: const <String, String>{},
            nowMs: 1763500000000,
          );
          expect(res.merged, isTrue);
          final mt = res.mergedTables!;
          expect(mt['auto_map']!.map((r) => r['id']).toSet(), <int>{1, 2});
          expect(mt['note']!.map((r) => r['id']).toSet(), <int>{1, 2});
          expect(mt['bank_card']!.map((r) => r['id']).toSet(), <int>{1, 2});
          expect(mt['reminder_event']!.map((r) => r['id']).toSet(), <int>{
            1,
            2,
          });
          expect(mt['record_template']!.map((r) => r['id']).toSet(), <int>{
            1,
            2,
          });
          // Cross-TZ periodic catch-up deduplicated to 1 bill & balance conserved at 965.00!
          expect(mt['record'], hasLength(1));
          expect('${mt['asset']![0]['balance_minor']}', '96500');
          expect(mt['record_period']![0]['period_add_times'], 6);
        },
      );
    },
  );

  group(
    'Service, Concurrency, GC & External Dir Audit Fixes (P0-01, P0-03..05, P1-01..08, P2-01..07)',
    () {
      test(
        'P0-01 & P1-08: writeGeneration isolates concurrent local writes during 3-way merge & pull, and mid-merge freshHead race auto-retries once',
        () async {
          final s3 = await _DeepAuditS3Server.start();
          final tempRoot = await Directory.systemTemp.createTemp('audit_p001_');
          var now = DateTime(2026, 11, 25, 10, 0).millisecondsSinceEpoch;
          final dbA = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
          final dbB = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
          final dbC = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
          addTearDown(() async {
            await dbA.close();
            await dbB.close();
            await dbC.close();
            await s3.close();
            if (await tempRoot.exists()) {
              await tempRoot.delete(recursive: true);
            }
          });

          await dbA.select(dbA.accountBooks).get();
          await dbB.select(dbB.accountBooks).get();
          await dbC.select(dbC.accountBooks).get();

          TallyBackupService buildSvc(AppDatabase db, String tag) =>
              TallyBackupService(
                db,
                reminderService: ReminderService(
                  db,
                  scheduler: InMemoryReminderScheduler(),
                ),
                localBackupsDirectoryProvider: () async =>
                    Directory(p.join(tempRoot.path, 'bk_$tag')),
                attachmentsDirectoryProvider: () async =>
                    Directory(p.join(tempRoot.path, 'att_$tag')),
              );

          final svcA = buildSvc(dbA, 'a');
          final svcB = buildSvc(dbB, 'b');
          final svcC = buildSvc(dbC, 'c');
          for (final s in <TallyBackupService>[svcA, svcB, svcC]) {
            await s.saveS3Config(s3.buildConfig());
            await s.setAutoArchiveBackupEnabled(false);
          }

          final ledgerA = LedgerService(dbA);
          final ledgerB = LedgerService(dbB);
          final ledgerC = LedgerService(dbC);
          final cardId = await ledgerA.createAsset(
            commandId: 'p001-card',
            name: '主账户',
            type: AssetType.normal,
            initial: Money.parse('100.00'),
          );
          expect((await svcA.syncNow()).revision, 1);
          expect((await svcB.syncNow()).revision, 1);
          expect((await svcC.syncNow()).revision, 1);

          // A records -20.00 -> pushes r2 (balance 80.00)
          now += 1000;
          await ledgerA.saveRecord(
            commandId: 'p001-a-20',
            draft: RecordDraft(
              bookId: 1,
              type: RecordType.expense,
              money: Money.parse('20.00'),
              recordTime: now,
              categoryId: 1,
              assetId: cardId,
              remark: 'A记20',
            ),
          );
          expect((await svcA.syncNow()).revision, 2);

          // B records -10.00 (L0 = 90.00), and MID-MERGE (beforePushCommitForTest)
          // foreground UI/MCP writes a new -5.00 record on B AND C pushes r3 (-15.00) on remote!
          now += 1000;
          await ledgerB.saveRecord(
            commandId: 'p001-b-10',
            draft: RecordDraft(
              bookId: 1,
              type: RecordType.expense,
              money: Money.parse('10.00'),
              recordTime: now,
              categoryId: 1,
              assetId: cardId,
              remark: 'B记10',
            ),
          );
          await ledgerC.saveRecord(
            commandId: 'p001-c-15',
            draft: RecordDraft(
              bookId: 1,
              type: RecordType.expense,
              money: Money.parse('15.00'),
              recordTime: now + 100,
              categoryId: 1,
              assetId: cardId,
              remark: 'C记15',
            ),
          );

          var injectedConcurrentWrite = false;
          final mergedB = await svcB.syncNow(
            beforePushCommitForTest: () async {
              if (injectedConcurrentWrite) return;
              injectedConcurrentWrite = true;
              // 1) Remote advances r2 -> r3 mid-merge (P1-08)
              expect((await svcC.syncNow()).revision, 3);
              // 2) Concurrent local write on dbB (-5.00) mid-merge (P0-01)
              await ledgerB.saveRecord(
                commandId: 'p001-b-concurrent-5',
                draft: RecordDraft(
                  bookId: 1,
                  type: RecordType.expense,
                  money: Money.parse('5.00'),
                  recordTime: now + 200,
                  categoryId: 1,
                  assetId: cardId,
                  remark: 'B并发记5',
                ),
              );
            },
          );
          expect(mergedB.status, CloudSyncStatus.pushed);
          expect(mergedB.didMerge, isTrue);
          expect(mergedB.revision, 4);
          expect(s3.ifMatchHeadersOnHead, isNotEmpty);

          // Exact conservation: 100.00 - 20.00 - 15.00 - 10.00 - 5.00 = 50.00 (5000 minor)!
          final bAsset = await (dbB.select(
            dbB.assets,
          )..where((t) => t.id.equals(cardId))).getSingle();
          expect(bAsset.balanceMinor, BigInt.from(5000));
          expect(await dbB.select(dbB.records).get(), hasLength(4));

          // Also test P0-01 pull race: while A downloads r4 during pull, A writes a new -3.00 record!
          var injectedDuringPull = false;
          s3.onBeforeGetKey = (key) async {
            if (!injectedDuringPull && key.contains('/sync/revisions/db_r4_')) {
              injectedDuringPull = true;
              await ledgerA.saveRecord(
                commandId: 'p001-a-during-pull-3',
                draft: RecordDraft(
                  bookId: 1,
                  type: RecordType.expense,
                  money: Money.parse('3.00'),
                  recordTime: now + 500,
                  categoryId: 1,
                  assetId: cardId,
                  remark: 'A拉取途中记3',
                ),
              );
            }
          };
          final outA = await svcA.syncNow();
          s3.onBeforeGetKey = null;
          expect(outA.didMerge, isTrue);
          expect(outA.revision, 5);
          final aAsset = await (dbA.select(
            dbA.assets,
          )..where((t) => t.id.equals(cardId))).getSingle();
          // 50.00 - 3.00 = 47.00 (4700 minor) — zero wiped bills!
          expect(aAsset.balanceMinor, BigInt.from(4700));
          expect(await dbA.select(dbA.records).get(), hasLength(5));
        },
      );

      test(
        'P0-03, P0-04 & P0-05: Remote ancestor SHA check prevents photo deletion on missing .sync_base, oversize conflict hydration survives cloud delete & partial 404, and GC is Fail-Closed + server-Date calibrated',
        () async {
          final s3 = await _DeepAuditS3Server.start();
          final tempRoot = await Directory.systemTemp.createTemp(
            'audit_p00345_',
          );
          var now = DateTime.utc(2026, 11, 1, 10, 0).millisecondsSinceEpoch;
          s3.simulatedServerDateUtc = DateTime.fromMillisecondsSinceEpoch(
            now,
            isUtc: true,
          );

          final dbA = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
          final dbB = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
          addTearDown(() async {
            await dbA.close();
            await dbB.close();
            await s3.close();
            if (await tempRoot.exists()) {
              await tempRoot.delete(recursive: true);
            }
          });
          await dbA.select(dbA.accountBooks).get();
          await dbB.select(dbB.accountBooks).get();

          final attA = Directory(p.join(tempRoot.path, 'att_a'))
            ..createSync(recursive: true);
          final attB = Directory(p.join(tempRoot.path, 'att_b'))
            ..createSync(recursive: true);

          final svcA = TallyBackupService(
            dbA,
            reminderService: ReminderService(
              dbA,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'bk_a')),
            attachmentsDirectoryProvider: () async => attA,
          );
          final svcB = TallyBackupService(
            dbB,
            reminderService: ReminderService(
              dbB,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'bk_b')),
            attachmentsDirectoryProvider: () async => attB,
          );
          await svcA.saveS3Config(s3.buildConfig());
          await svcB.saveS3Config(s3.buildConfig());
          await svcA.setAutoArchiveBackupEnabled(false);
          await svcB.setAutoArchiveBackupEnabled(false);

          final ledgerA = LedgerService(dbA);
          final recId = await ledgerA.saveRecord(
            commandId: 'p003-rec',
            draft: RecordDraft(
              bookId: 1,
              type: RecordType.expense,
              money: Money.parse('30.00'),
              recordTime: now,
              categoryId: 1,
              remark: '带图账单',
            ),
          );
          final v1Photo = Uint8List.fromList(
            utf8.encode('photo-version-1-bytes'),
          );
          await File(p.join(attA.path, 'invoice.jpg')).writeAsBytes(v1Photo);
          await (dbA.update(dbA.records)
                ..where((t) => t.recordId.equals(recId)))
              .write(const RecordsCompanion(images: Value('invoice.jpg')));

          expect((await svcA.syncNow()).revision, 1);
          expect((await svcB.syncNow()).revision, 1);

          // P0-03: Delete B's local `.sync_base` directory to force remote ancestor fallback!
          // A deletes `invoice.jpg` and pushes r2; B replaces `invoice.jpg` with `v2Photo`!
          final syncBaseB = Directory('${attB.path}.sync_base');
          if (await syncBaseB.exists()) {
            await syncBaseB.delete(recursive: true);
          }
          await (dbA.update(dbA.records)
                ..where((t) => t.recordId.equals(recId)))
              .write(const RecordsCompanion(images: Value(null)));
          await File(p.join(attA.path, 'invoice.jpg')).delete();
          expect((await svcA.syncNow()).revision, 2);

          final v2Photo = Uint8List.fromList(
            utf8.encode('photo-version-2-replaced-bytes-longer'),
          );
          final extraPhoto = Uint8List.fromList(
            utf8.encode('second-photo-partial-hydration-check'),
          );
          await File(p.join(attB.path, 'invoice.jpg')).writeAsBytes(v2Photo);
          await File(p.join(attB.path, 'extra.jpg')).writeAsBytes(extraPhoto);
          await (dbB.update(
            dbB.records,
          )..where((t) => t.recordId.equals(recId))).write(
            const RecordsCompanion(images: Value('invoice.jpg,extra.jpg')),
          );

          // Force oversize lightweight conflict archive on B (`P0-04`)
          svcB.maxInlineConflictAttachmentBytes = 5;
          final conflictOut = await svcB.syncNow();
          // MUST conflict rather than silently forging bSha = v2Photo and deleting v2Photo!
          expect(conflictOut.isConflict, isTrue);
          final conflictName = conflictOut.conflictBackupFileName!;

          // P0-04 #1: User deletes the CLOUD conflict backup to save cloud space ->
          // lock file is soft-deleted (marked with `cloudArchiveDeletedAtMs`), NOT deleted!
          await svcB.deleteActiveCloudBackup(conflictName);
          final lockKey =
              'TallyIsle/$cloudSyncConflictRefsDir/$conflictName.json';
          expect(s3.objects.containsKey(lockKey), isTrue);

          // P0-05 #1 & #2: Client clock on A jumps +35 days ahead while server HTTP Date
          // only advanced +2 days -> server Date prevents premature 30d GC!
          // And even if server Date advances +35 days, when `conflict_refs` returns 503,
          // Fail-Closed GC deletes ZERO attachments!
          final v1ObjKey =
              'TallyIsle/$cloudSyncAttachmentsDir/${sha256Hex(v1Photo)}__invoice.jpg';
          final v2ObjKey =
              'TallyIsle/$cloudSyncAttachmentsDir/${sha256Hex(v2Photo)}__invoice.jpg';
          final extraObjKey =
              'TallyIsle/$cloudSyncAttachmentsDir/${sha256Hex(extraPhoto)}__extra.jpg';

          now += const Duration(days: 35).inMilliseconds;
          s3.simulatedServerDateUtc = DateTime.utc(
            2026,
            11,
            3,
            10,
            0,
          ); // only +2d on server!
          await dbA
              .into(dbA.notes)
              .insert(
                NotesCompanion.insert(
                  title: const Value('触发GC1'),
                  content: '客户端快钟测试',
                  createTime: now,
                  updateTime: now,
                ),
              );
          expect((await svcA.syncNow()).revision, 3);
          expect(s3.objects.containsKey(v1ObjKey), isTrue);

          // Advance server Date +35d as well, but simulate 503 on `sync/conflict_refs/` -> Fail-Closed!
          now += const Duration(days: 2).inMilliseconds;
          s3.simulatedServerDateUtc = DateTime.utc(2026, 12, 10, 10, 0);
          s3.failPrefix = 'TallyIsle/$cloudSyncConflictRefsDir';
          s3.failStatusOnPrefix = HttpStatus.serviceUnavailable;
          // Seed enough revisions pushed so minRetainedRevision advances past r2
          for (var i = 0; i < 6; i++) {
            now += const Duration(hours: 25).inMilliseconds;
            s3.simulatedServerDateUtc = s3.simulatedServerDateUtc!.add(
              const Duration(hours: 25),
            );
            await dbA
                .into(dbA.notes)
                .insert(
                  NotesCompanion.insert(
                    title: Value('推进版本$i'),
                    content: 'c',
                    createTime: now,
                    updateTime: now,
                  ),
                );
            await svcA.syncNow();
          }
          // Fail-Closed preserved ALL attachments despite >35d server time!
          expect(s3.objects.containsKey(v1ObjKey), isTrue);
          expect(s3.objects.containsKey(v2ObjKey), isTrue);
          s3.failPrefix = null;
          s3.failStatusOnPrefix = null;

          // P0-04 #2 & #3: Copy local conflict archive bytes and simulate restoring via
          // external File Picker (`restoreFromBytes` with renamed file `imported_copy.tally`)
          // AFTER wiping local attachments AND deleting `extraObjKey` (partial 404 on remote)!
          final conflictBytes = await (await svcB.localTarget.readBackup(
            conflictName,
          ));
          await svcB.syncNow(resolution: SyncConflictResolution.useRemote);
          expect(
            await File(p.join(attB.path, 'invoice.jpg')).exists(),
            isFalse,
          );
          s3.objects.remove(extraObjKey);

          final hydratedManifest = await svcB.restoreFromBytes(
            conflictBytes,
            sourceFileName: 'imported_copy.tally',
          );
          // `invoice.jpg` hydrated via embedded `remote_attachment_manifest`, while missing `extra.jpg` is reported!
          expect(
            await File(p.join(attB.path, 'invoice.jpg')).readAsBytes(),
            equals(v2Photo),
          );
          expect(hydratedManifest.hydratedAttachmentCount, 1);
          expect(hydratedManifest.missingHydratedAttachmentCount, 1);

          // P0-05 #3: Reactivating an old unreferenced attachment (`v1Photo`) via `useLocal`
          // forces `putObject` re-upload so server `Last-Modified` refreshes!
          final putsBeforeReactivate = s3.putCountsByKey[v1ObjKey] ?? 0;
          await File(p.join(attB.path, 'invoice.jpg')).writeAsBytes(v1Photo);
          await (dbB.update(dbB.records)
                ..where((t) => t.recordId.equals(recId)))
              .write(const RecordsCompanion(images: Value('invoice.jpg')));
          await svcB.syncNow(resolution: SyncConflictResolution.useLocal);
          expect(
            s3.putCountsByKey[v1ObjKey],
            greaterThan(putsBeforeReactivate),
          );
        },
      );

      test(
        'P1-01..05, P1-07, P1-08 & P2-01: External dir reconnect merge, A->B rebind, bookmark renewal, 0B filter, draft photo protection, 507 dedup, and pre-restore delta protection',
        () async {
          final s3 = await _DeepAuditS3Server.start();
          final tempRoot = await Directory.systemTemp.createTemp('audit_ext_');
          var now = DateTime.utc(2026, 11, 26, 9, 0).millisecondsSinceEpoch;
          final db = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
          final dbRemote = AppDatabase(
            NativeDatabase.memory(),
            nowMs: () => now,
          );
          addTearDown(() async {
            await db.close();
            await dbRemote.close();
            await s3.close();
            if (await tempRoot.exists()) {
              await tempRoot.delete(recursive: true);
            }
          });
          await db.select(db.accountBooks).get();
          await dbRemote.select(dbRemote.accountBooks).get();

          final sandboxDir = Directory(p.join(tempRoot.path, 'sandbox_bk'));
          final extDirA = Directory(p.join(tempRoot.path, 'ext_a'))
            ..createSync(recursive: true);
          final extDirB = Directory(p.join(tempRoot.path, 'ext_b'))
            ..createSync(recursive: true);
          final attDir = Directory(p.join(tempRoot.path, 'att'))
            ..createSync(recursive: true);

          var extAccessible = true;
          var nextPickDir = extDirA;
          var renewedBookmarkOnce = false;

          const bookmarkChannel = MethodChannel('com.tallyisle/audit_bookmark');
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(bookmarkChannel, (call) async {
                if (call.method == 'checkDirectoryAccessible') {
                  final args = call.arguments as Map<Object?, Object?>;
                  final loc = args['locator'] as String?;
                  if (!extAccessible || loc == null) {
                    return <String, Object?>{'accessible': false};
                  }
                  final exists = await Directory(loc).exists();
                  if (exists && !renewedBookmarkOnce && loc == extDirA.path) {
                    renewedBookmarkOnce = true;
                    return <String, Object?>{
                      'accessible': true,
                      'refreshedLocator': extDirA.path,
                      'displayPath': '${extDirA.path} (renewed)',
                    };
                  }
                  return <String, Object?>{'accessible': exists};
                }
                return null;
              });
          addTearDown(() {
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                .setMockMethodCallHandler(bookmarkChannel, null);
          });

          final access = FileAccess(
            channel: bookmarkChannel,
            onPickBackupDirectory: (initialDirectory) async =>
                ExternalBackupDirBinding(
                  mode: ExternalBackupDirMode.appleBookmark,
                  locator: nextPickDir.path,
                  displayPath: nextPickDir.path,
                  boundAtMs: 1000,
                ),
            onListDirectoryFiles: (binding) async {
              final d = Directory(binding.locator);
              if (!extAccessible || !await d.exists()) {
                throw const Failure(FailureCode.storageUnavailable, '目录离线');
              }
              final out = <ExternalBackupFileEntry>[];
              await for (final ent in d.list()) {
                if (ent is! File) continue;
                final st = await ent.stat();
                out.add(
                  ExternalBackupFileEntry(
                    fileName: p.basename(ent.path),
                    sizeBytes: st.size,
                    modifiedAtMs: st.modified.millisecondsSinceEpoch,
                  ),
                );
              }
              return out;
            },
            onWriteDirectoryFile: (binding, fileName, bytes) async {
              if (!extAccessible) {
                throw const Failure(FailureCode.storageUnavailable, '目录离线');
              }
              await FileAccess.atomicWriteFile(
                File(p.join(binding.locator, fileName)),
                bytes,
              );
            },
            onReadDirectoryFile: (binding, fileName) async {
              if (!extAccessible) {
                throw const Failure(FailureCode.storageUnavailable, '目录离线');
              }
              return File(p.join(binding.locator, fileName)).readAsBytes();
            },
            onDeleteDirectoryFile: (binding, fileName) async {
              final f = File(p.join(binding.locator, fileName));
              if (await f.exists()) await f.delete();
            },
          );

          final svc = TallyBackupService(
            db,
            reminderService: ReminderService(
              db,
              scheduler: InMemoryReminderScheduler(),
            ),
            fileAccess: access,
            localBackupsDirectoryProvider: () async => sandboxDir,
            attachmentsDirectoryProvider: () async => attDir,
          );
          final svcRemote = TallyBackupService(
            dbRemote,
            reminderService: ReminderService(
              dbRemote,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'bk_r')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'att_r')),
          );
          await svc.saveS3Config(s3.buildConfig());
          await svcRemote.saveS3Config(s3.buildConfig());
          await svc.setAutoArchiveBackupEnabled(false);
          await svcRemote.setAutoArchiveBackupEnabled(false);
          await svc.saveLocalAutoBackupPolicy(
            const LocalAutoBackupPolicy(keepCount: 1),
          );

          // 1. Seed a 0-byte broken `.tally` file + valid backup in sandbox, then bind extDirA:
          // verifies sandbox source cleanup + bookmark renewal!
          await sandboxDir.create(recursive: true);
          await File(
            p.join(sandboxDir.path, 'backup_20261101_000000.tally'),
          ).writeAsBytes(const <int>[]); // 0-byte broken file!
          final initialBk = await svc.createLocalBackup();
          expect(await svc.listLocalBackups(), hasLength(1));

          final boundA = await svc.bindExternalBackupDirectory();
          expect(boundA.displayPath, contains('(renewed)'));
          // Sandbox copy cleaned up after migration (`P1-01` #2)!
          expect(
            await File(p.join(sandboxDir.path, initialBk.fileName)).exists(),
            isFalse,
          );
          expect(
            await File(p.join(extDirA.path, initialBk.fileName)).exists(),
            isTrue,
          );

          // 2. Simulate external drive unplug (`extAccessible = false`) + S3 `507` on conflict upload:
          // fallback conflict archive lands in sandbox AND retries do NOT duplicate local `conflict_*` (`P1-08` #3)!
          expect((await svc.syncNow()).revision, 1);
          expect((await svcRemote.syncNow()).revision, 1);
          await (dbRemote.update(dbRemote.accountBooks)
                ..where((t) => t.id.equals(1)))
              .write(const AccountBooksCompanion(name: Value('远端改名账本')));
          expect((await svcRemote.syncNow()).revision, 2);

          await (db.update(db.accountBooks)..where((t) => t.id.equals(1)))
              .write(const AccountBooksCompanion(name: Value('本机改名账本')));
          extAccessible = false;
          s3.failPutBackupWithStatus = HttpStatus.insufficientStorage; // 507!
          await expectLater(svc.syncNow(), throwsA(isA<Failure>()));
          // Retry reuses persisted local conflict without creating a 2nd local file and surfaces conflict cleanly!
          expect((await svc.syncNow()).status, CloudSyncStatus.conflict);
          s3.failPutBackupWithStatus = null;

          final sandboxConflicts = await sandboxDir
              .list()
              .where(
                (e) => e is File && p.basename(e.path).startsWith('conflict_'),
              )
              .toList();
          // Exactly ONE local conflict file despite two 507 retries!
          expect(sandboxConflicts, hasLength(1));
          final fallbackConflictName = p.basename(sandboxConflicts.single.path);

          // 3. Reconnect extDirA -> auto-merges fallback `conflict_*` into extDirA (`P1-01` #1)!
          extAccessible = true;
          final listedAfterReconnect = await svc.listLocalBackups();
          expect(
            listedAfterReconnect.map((e) => e.fileName),
            contains(fallbackConflictName),
          );
          expect(
            await File(p.join(extDirA.path, fallbackConflictName)).exists(),
            isTrue,
          );

          // 4. Rebind extDirA -> extDirB -> migrates all `.tally` & `conflict_*` from A to B (`P1-01` #3)!
          nextPickDir = extDirB;
          await svc.bindExternalBackupDirectory();
          expect(
            await File(p.join(extDirB.path, fallbackConflictName)).exists(),
            isTrue,
          );
          expect(
            await File(p.join(extDirB.path, initialBk.fileName)).exists(),
            isTrue,
          );

          // 5. P1-07: Unreferenced file excluded from backup, and pinned draft photo survives pure-data restore & orphan cleanup!
          await File(
            p.join(attDir.path, 'unreferenced_orphan.jpg'),
          ).writeAsBytes(<int>[1, 2, 3]);
          await File(
            p.join(attDir.path, 'active_editor_draft.jpg'),
          ).writeAsBytes(<int>[7, 8, 9]);
          BillAttachmentService.pinDraftAttachment('active_editor_draft.jpg');
          addTearDown(
            () => BillAttachmentService.unpinDraftAttachment(
              'active_editor_draft.jpg',
            ),
          );

          final packedCheck = await svc.createBackupBytes(
            includeAttachments: true,
          );
          expect(packedCheck.manifest.filesChecksum, isEmpty);

          final attSvc = BillAttachmentService(
            db,
            attachmentsDirectoryProvider: () async => attDir,
          );
          final cleaned = await attSvc.cleanupOrphanAttachments(
            commandId: 'clean-draft-check',
          );
          expect(cleaned.deletedFileNames, contains('unreferenced_orphan.jpg'));
          expect(
            cleaned.deletedFileNames,
            isNot(contains('active_editor_draft.jpg')),
          );
          expect(
            await File(p.join(attDir.path, 'active_editor_draft.jpg')).exists(),
            isTrue,
          );

          // 6. P2-01 & P1-07: Record an unbacked-up bill on `db`, then manually restore `initialBk` ->
          // auto-archives unbacked-up state into a new `conflict_*` file AND preserves pinned draft photo!
          now += 60000;
          await LedgerService(db).saveRecord(
            commandId: 'p201-unbacked-bill',
            draft: RecordDraft(
              bookId: 1,
              type: RecordType.expense,
              money: Money.parse('99.00'),
              recordTime: now,
              categoryId: 1,
              remark: '恢复前未备份新账单',
            ),
          );
          final conflictsBeforeRestore = (await svc.listLocalBackups())
              .where((b) => isConflictBackupFileName(b.fileName))
              .length;
          await svc.restoreLocalBackup(initialBk.fileName);
          final conflictsAfterRestore = (await svc.listLocalBackups())
              .where((b) => isConflictBackupFileName(b.fileName))
              .length;
          expect(conflictsAfterRestore, conflictsBeforeRestore + 1);
          expect(
            await File(p.join(attDir.path, 'active_editor_draft.jpg')).exists(),
            isTrue,
          );
        },
      );

      test(
        'P1-06, P2-02, P2-06, P2-07 & P3-02: Orphan multi-SHA guard, S3 region auto-discovery, WebDAV cross-origin redirect block + CDATA/direct-child XML, Windows comma dir channel, and exit critical write protection',
        () async {
          // 1. S3 301 `x-amz-bucket-region` auto-discovery (`P2-02`)
          final s3 = await _DeepAuditS3Server.start();
          s3.redirectFirstRequestWithBucketRegion = true;
          addTearDown(s3.close);
          final s3Client = S3Client(s3.buildConfig(region: 'auto'));
          await s3Client.putObject(
            'probe.txt',
            Uint8List.fromList(utf8.encode('ok')),
          );
          expect(s3.lastSignedRegion, 'eu-central-1');

          // 2. WebDAV cross-origin redirect rejected without leaking credentials & CDATA + direct-child PROPFIND (`P2-02`, `P3-02`)
          final evilRedirectDav = await HttpServer.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          addTearDown(() => evilRedirectDav.close(force: true));
          evilRedirectDav.listen((req) async {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              'http://evil.example.com/steal',
            );
            await req.response.close();
          });
          final davCrossOrigin = WebDavClient(
            WebDavConfig(
              serverUrl: 'http://127.0.0.1:${evilRedirectDav.port}/dav',
              username: 'u',
              password: 'secret',
              remoteDirectory: '/TallyIsle',
            ),
          );
          await expectLater(
            davCrossOrigin.listBackups(),
            throwsA(
              isA<Failure>().having(
                (f) => f.code,
                'code',
                FailureCode.remoteUnavailable,
              ),
            ),
          );

          final cdataXml = '''<?xml version="1.0" encoding="utf-8"?>
<d:multistatus xmlns:d="DAV:">
  <d:response>
    <d:href><![CDATA[/dav/TallyIsle/]]></d:href>
    <d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href><![CDATA[/dav/TallyIsle/backup_20261128_120000.tally]]></d:href>
    <d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><d:getcontentlength>512</d:getcontentlength></d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href><![CDATA[/dav/TallyIsle/subdir/backup_20261128_120001.tally]]></d:href>
    <d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><d:getcontentlength>512</d:getcontentlength></d:prop></d:propstat>
  </d:response>
</d:multistatus>''';
          final parsedEntries = WebDavClient.parsePropfindBackups(
            cdataXml,
            collectionPath: '/dav/TallyIsle/',
          );
          expect(parsedEntries.map((e) => e.fileName).toList(), <String>[
            'backup_20261128_120000.tally',
          ]);

          // 3. P1-06: Orphan remote snapshot with ambiguous multi-SHA same-basename attachments rejects instead of guessing
          final tempRoot = await Directory.systemTemp.createTemp(
            'audit_orphan_',
          );
          final dbEmpty = AppDatabase(NativeDatabase.memory());
          addTearDown(() async {
            await dbEmpty.close();
            if (await tempRoot.exists()) {
              await tempRoot.delete(recursive: true);
            }
          });
          await dbEmpty.select(dbEmpty.accountBooks).get();
          final orphanTables = _buildBaseMergeTables(
            records: <Map<String, Object?>>[
              <String, Object?>{
                'record_id': 'orphan_r1',
                'type': 0,
                'sub_type': -1,
                'money_minor': '1000',
                'remark': '孤立快照',
                'record_time': 1700000000000,
                'create_date': 1700000000000,
                'record_cat_id': 1,
                'asset_id': 1,
                'from_asset_id': noRef,
                'to_asset_id': noRef,
                'account_book_id': 1,
                'period_id': noRef,
                'installment': null,
                'images': 'dup.jpg',
                'platform_id': noRef,
                'discount_minor': '0',
                'exclude_budget': 0,
                'exclude_ex_in': 0,
                'rel_info': null,
                'extra_info': null,
              },
            ],
            assets: <Map<String, Object?>>[
              <String, Object?>{
                'id': 1,
                'name': '钱包',
                'balance_minor': '99000',
                'type': AssetType.normal,
                'sub_type': -1,
                'create_date': 1000,
                'sort': 1,
                'icon': 'wallet',
                'remark': null,
                'init_money_minor': '100000',
                'is_default': false,
                'is_effective_asset': 1,
                'used_times': 0,
                'color': null,
                'status': AssetStatus.active,
                'extra_info': null,
                'loan_info': null,
                'credit_info': null,
                'fixed_deposit_info': null,
                'group_name': null,
                'currency': 'CNY',
              },
            ],
          );
          final orphanPack = packTallyArchive(
            tables: orphanTables,
            createdAtMs: 1700000000000,
            includeAttachments: false,
          );
          final s3Orphan = await _DeepAuditS3Server.start();
          addTearDown(s3Orphan.close);
          final b1 = Uint8List.fromList(<int>[1, 1, 1]);
          final b2 = Uint8List.fromList(<int>[2, 2, 2]);
          s3Orphan.objects['TallyIsle/$cloudSyncRevisionsDir/db_r2_aaaaaaaaaaaaaaaa.tally'] =
              orphanPack.bytes;
          s3Orphan.objects['TallyIsle/$cloudSyncAttachmentsDir/${sha256Hex(b1)}__dup.jpg'] =
              b1;
          s3Orphan.objects['TallyIsle/$cloudSyncAttachmentsDir/${sha256Hex(b2)}__dup.jpg'] =
              b2;

          final svcOrphan = TallyBackupService(
            dbEmpty,
            reminderService: ReminderService(
              dbEmpty,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'bk')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'att')),
          );
          await svcOrphan.saveS3Config(s3Orphan.buildConfig());
          await expectLater(
            svcOrphan.syncNow(resolution: SyncConflictResolution.useRemote),
            throwsA(
              isA<Failure>().having(
                (f) => f.code,
                'code',
                FailureCode.conflict,
              ),
            ),
          );

          // 4. P2-06: Windows `openBackupDirectory` routes comma-containing directory path via native MethodChannel
          String? nativeOpenedDir;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
                const MethodChannel('com.tallyisle/files'),
                (call) async {
                  if (call.method == 'openBackupDirectory') {
                    final args = call.arguments as Map<Object?, Object?>;
                    nativeOpenedDir = args['locator'] as String?;
                    return true;
                  }
                  return null;
                },
              );
          addTearDown(() {
            debugDefaultTargetPlatformOverride = null;
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                .setMockMethodCallHandler(
                  const MethodChannel('com.tallyisle/files'),
                  null,
                );
          });
          debugDefaultTargetPlatformOverride = TargetPlatform.windows;
          await const FileAccess().openBackupDirectory(
            ExternalBackupDirBinding(
              mode: ExternalBackupDirMode.path,
              locator: r'D:\Backups\2026, Archive\Tally',
              displayPath: r'D:\Backups\2026, Archive\Tally',
              boundAtMs: 1000,
            ),
          );
          expect(nativeOpenedDir, r'D:\Backups\2026, Archive\Tally');
          debugDefaultTargetPlatformOverride = null;

          // 5. P2-07: `onDesktopExitRequested` waits for an in-flight local disk write even when exit timeout fires!
          final slowWriteStarted = Completer<void>();
          var slowWriteCompleted = false;
          final slowAccess = FileAccess(
            onPickBackupDirectory: (initialDirectory) async =>
                ExternalBackupDirBinding(
                  mode: ExternalBackupDirMode.appleBookmark,
                  locator: tempRoot.path,
                  displayPath: tempRoot.path,
                  boundAtMs: 1000,
                ),
            onCheckDirectoryAccessible: (_) async => true,
            onListDirectoryFiles: (_) async =>
                const <ExternalBackupFileEntry>[],
            onWriteDirectoryFile: (binding, fileName, bytes) async {
              if (!slowWriteStarted.isCompleted) {
                slowWriteStarted.complete();
              }
              await Future<void>.delayed(const Duration(milliseconds: 180));
              await FileAccess.atomicWriteFile(
                File(p.join(binding.locator, fileName)),
                bytes,
              );
              slowWriteCompleted = true;
            },
          );
          final dbExit = AppDatabase(NativeDatabase.memory());
          addTearDown(dbExit.close);
          await dbExit.select(dbExit.accountBooks).get();
          await dbExit
              .into(dbExit.notes)
              .insert(
                NotesCompanion.insert(
                  title: const Value('退出写盘保护'),
                  content: '完整落盘',
                  createTime: 1000,
                  updateTime: 1000,
                ),
              );
          final svcExit = TallyBackupService(
            dbExit,
            reminderService: ReminderService(
              dbExit,
              scheduler: InMemoryReminderScheduler(),
            ),
            fileAccess: slowAccess,
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'exit_bk')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'exit_att')),
          );
          await svcExit.bindExternalBackupDirectory();
          await svcExit.saveLocalAutoBackupPolicy(
            const LocalAutoBackupPolicy(backupOnExit: true),
          );
          final scheduler = BackupSyncScheduler(service: svcExit);
          addTearDown(scheduler.dispose);
          await scheduler.start();

          final exitFuture = scheduler.onDesktopExitRequested(
            timeout: const Duration(milliseconds: 40),
          );
          await slowWriteStarted.future;
          await exitFuture;
          expect(slowWriteCompleted, isTrue);
        },
      );
    },
  );

  group('Skeptical Reviewer Regression Suite', () {
    test(
      '1. Legacy JSON [{"fname":...}] bill attachments survive pack, restore, pure-data restore cleanup, cloud sync head, and 3-way merge',
      () async {
        final s3 = await _DeepAuditS3Server.start();
        final tempRoot = await Directory.systemTemp.createTemp('rev_legacy_');
        const now = 1764000000000;

        final dbA = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        final dbB = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(() async {
          await dbA.close();
          await dbB.close();
          await s3.close();
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
        await dbA.select(dbA.accountBooks).get();
        await dbB.select(dbB.accountBooks).get();

        final attA = Directory(p.join(tempRoot.path, 'att_a'))
          ..createSync(recursive: true);
        final attB = Directory(p.join(tempRoot.path, 'att_b'))
          ..createSync(recursive: true);

        final svcA = TallyBackupService(
          dbA,
          reminderService: ReminderService(
            dbA,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'bk_a')),
          attachmentsDirectoryProvider: () async => attA,
        );
        final svcB = TallyBackupService(
          dbB,
          reminderService: ReminderService(
            dbB,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'bk_b')),
          attachmentsDirectoryProvider: () async => attB,
        );
        await svcA.saveS3Config(s3.buildConfig());
        await svcB.saveS3Config(s3.buildConfig());
        await svcA.setAutoArchiveBackupEnabled(false);
        await svcB.setAutoArchiveBackupEnabled(false);

        final recId = await LedgerService(dbA).saveRecord(
          commandId: 'legacy-json-rec',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('66.00'),
            recordTime: now,
            categoryId: 1,
            remark: '旧版对象数组图片账单',
          ),
        );
        final legacyBytes = Uint8List.fromList(
          utf8.encode('legacy-json-object-photo-bytes'),
        );
        await File(
          p.join(attA.path, 'legacy_photo.jpg'),
        ).writeAsBytes(legacyBytes);
        await (dbA.update(
          dbA.records,
        )..where((t) => t.recordId.equals(recId))).write(
          const RecordsCompanion(
            images: Value('[{"fname":"legacy_photo.jpg","source":"legacy"}]'),
          ),
        );

        // 1a. Full `.tally` backup embeds `attachments/legacy_photo.jpg`
        final packed = await svcA.createBackupBytes(includeAttachments: true);
        expect(
          packed.manifest.filesChecksum.containsKey(
            'attachments/legacy_photo.jpg',
          ),
          isTrue,
        );

        // 1b. Pure-data `.tally` restore preserves `legacy_photo.jpg` while cleaning truly unreferenced files
        final purePacked = await svcA.createBackupBytes(
          includeAttachments: false,
        );
        await File(
          p.join(attA.path, 'unreferenced_stale.jpg'),
        ).writeAsBytes(Uint8List.fromList(utf8.encode('stale')));
        await svcA.restoreFromBytes(
          purePacked.bytes,
          protectUnbackedUpLocalDelta: false,
        );
        expect(
          await File(p.join(attA.path, 'legacy_photo.jpg')).exists(),
          isTrue,
        );
        expect(
          await File(p.join(attA.path, 'unreferenced_stale.jpg')).exists(),
          isFalse,
        );

        // 1c. Cloud sync push registers `legacy_photo.jpg` in `head.attachmentFiles` & pulls to B
        final pushOut = await svcA.syncNow();
        expect(pushOut.revision, 1);
        expect(
          pushOut.remoteHead!.attachmentManifest!.containsKey(
            'attachments/legacy_photo.jpg',
          ),
          isTrue,
        );
        final pullOut = await svcB.syncNow();
        expect(pullOut.revision, 1);
        expect(
          await File(p.join(attB.path, 'legacy_photo.jpg')).readAsBytes(),
          legacyBytes,
        );

        // 1d. Dual-side 3-way merge keeps `attachments/legacy_photo.jpg` intact!
        await dbA
            .into(dbA.notes)
            .insert(
              NotesCompanion.insert(
                title: const Value('A记事'),
                content: '1',
                createTime: now,
                updateTime: now,
              ),
            );
        await dbB
            .into(dbB.notes)
            .insert(
              NotesCompanion.insert(
                title: const Value('B记事'),
                content: '2',
                createTime: now,
                updateTime: now,
              ),
            );
        expect((await svcA.syncNow()).revision, 2);
        final mergeOut = await svcB.syncNow();
        expect(mergeOut.didMerge, isTrue);
        expect(
          mergeOut.remoteHead!.attachmentManifest!.containsKey(
            'attachments/legacy_photo.jpg',
          ),
          isTrue,
        );
        expect(
          await File(p.join(attB.path, 'legacy_photo.jpg')).exists(),
          isTrue,
        );
      },
    );

    test(
      '2. Pre-existing over-settled debt account (asset_id=-1, from/to_asset_id) allows unrelated 3-way merges, and twin local leaf rows are preserved on PK rekey',
      () {
        final preOverSettledBase = _buildBaseMergeTables(
          assets: <Map<String, Object?>>[
            <String, Object?>{
              'id': 1,
              'name': '储蓄卡',
              'balance_minor': '300000',
              'type': AssetType.normal,
              'sub_type': -1,
              'create_date': 1000,
              'sort': 1,
              'icon': 'card',
              'remark': null,
              'init_money_minor': '500000',
              'is_default': false,
              'is_effective_asset': 1,
              'used_times': 0,
              'color': null,
              'status': AssetStatus.active,
              'extra_info': null,
              'loan_info': null,
              'credit_info': null,
              'fixed_deposit_info': null,
              'group_name': null,
              'currency': 'CNY',
            },
            <String, Object?>{
              'id': 2,
              'name': '历史超额结清借款',
              'balance_minor': '100000',
              'type': AssetType.debt,
              'sub_type': AssetType.debtBorrow,
              'create_date': 1000,
              'sort': 2,
              'icon': 'debt',
              'remark': null,
              'init_money_minor': '0',
              'is_default': false,
              'is_effective_asset': 1,
              'used_times': 2,
              'color': null,
              'status': AssetStatus.settled,
              'extra_info': null,
              'loan_info': '{"total_minor":100000}',
              'credit_info': null,
              'fixed_deposit_info': null,
              'group_name': null,
              'currency': 'CNY',
            },
          ],
          records: <Map<String, Object?>>[
            <String, Object?>{
              'record_id': 'borrow_1',
              'type': RecordType.borrowIn,
              'sub_type': RecordDirection.none,
              'money_minor': '100000',
              'remark': '借入1000',
              'record_time': 1000,
              'create_date': 1000,
              'record_cat_id': noRef,
              'asset_id': noRef,
              'from_asset_id': 2,
              'to_asset_id': 1,
              'account_book_id': 1,
              'period_id': noRef,
              'installment': null,
              'images': null,
              'platform_id': noRef,
              'discount_minor': '0',
              'exclude_budget': 0,
              'exclude_ex_in': 0,
              'rel_info': null,
              'extra_info': null,
            },
            <String, Object?>{
              'record_id': 'repay_over_preexisting',
              'type': RecordType.repay,
              'sub_type': RecordDirection.none,
              'money_minor': '200000',
              'remark': '历史超还2000',
              'record_time': 1500,
              'create_date': 1500,
              'record_cat_id': noRef,
              'asset_id': noRef,
              'from_asset_id': 1,
              'to_asset_id': 2,
              'account_book_id': 1,
              'period_id': noRef,
              'installment': null,
              'images': null,
              'platform_id': noRef,
              'discount_minor': '0',
              'exclude_budget': 0,
              'exclude_ex_in': 0,
              'rel_info': null,
              'extra_info': null,
            },
          ],
        );

        // Local adds TWO identical twin notes (id=10, id=11); Remote adds one identical note (id=10) + an unrelated expense!
        final localSide = _deepCloneTables(preOverSettledBase);
        localSide['note'] = <Map<String, Object?>>[
          <String, Object?>{
            'id': 10,
            'title': '待办',
            'content': '相同内容草稿',
            'create_time': 2000,
            'update_time': 2000,
            'extra_info': null,
          },
          <String, Object?>{
            'id': 11,
            'title': '待办',
            'content': '相同内容草稿',
            'create_time': 2000,
            'update_time': 2000,
            'extra_info': null,
          },
        ];

        final remoteSide = _deepCloneTables(preOverSettledBase);
        remoteSide['asset']![0]['balance_minor'] = '295000';
        remoteSide['record']!.add(<String, Object?>{
          'record_id': 'remote_exp_50',
          'type': RecordType.expense,
          'sub_type': RecordDirection.expense,
          'money_minor': '5000',
          'remark': '午餐',
          'record_time': 2500,
          'create_date': 2500,
          'record_cat_id': 1,
          'asset_id': 1,
          'from_asset_id': noRef,
          'to_asset_id': noRef,
          'account_book_id': 1,
          'period_id': noRef,
          'installment': null,
          'images': null,
          'platform_id': noRef,
          'discount_minor': '0',
          'exclude_budget': 0,
          'exclude_ex_in': 0,
          'rel_info': null,
          'extra_info': null,
        });
        remoteSide['note'] = <Map<String, Object?>>[
          <String, Object?>{
            'id': 10,
            'title': '待办',
            'content': '相同内容草稿',
            'create_time': 2000,
            'update_time': 2000,
            'extra_info': null,
          },
        ];

        final res = tryThreeWayMergeSyncSnapshots(
          baseLocalDiff: buildBaseLocalDiffRepresentation(
            baseTables: preOverSettledBase,
            localTables: localSide,
          ),
          localTables: localSide,
          remoteTables: remoteSide,
          remoteAttachmentChecksums: const <String, String>{},
          nowMs: 1764000000000,
        );
        expect(res.merged, isTrue);
        // 1-to-1 dedup matches remote id=10 with ONE local twin and preserves the second local twin (id=11)!
        expect(res.mergedTables!['note'], hasLength(2));
      },
    );

    test(
      '3. External directory reconnect collision-renames divergent sandbox fallback archives, and A->B rebind survives an unreadable file in A',
      () async {
        final tempRoot = await Directory.systemTemp.createTemp('rev_extdir_');
        addTearDown(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
        final dirA = Directory(p.join(tempRoot.path, 'ext_a'))
          ..createSync(recursive: true);
        final dirB = Directory(p.join(tempRoot.path, 'ext_b'))
          ..createSync(recursive: true);
        final sandboxBk = Directory(p.join(tempRoot.path, 'sandbox_bk'))
          ..createSync(recursive: true);
        final attDir = Directory(p.join(tempRoot.path, 'att'))
          ..createSync(recursive: true);

        var targetDir = dirA;
        var dirAccessible = true;
        final access = FileAccess(
          onPickBackupDirectory: (_) async => ExternalBackupDirBinding(
            mode: ExternalBackupDirMode.appleBookmark,
            locator: targetDir.path,
            displayPath: targetDir.path,
            boundAtMs: 1000,
          ),
          onCheckDirectoryAccessible: (_) async => dirAccessible,
          onListDirectoryFiles: (binding) async {
            final d = Directory(binding.locator);
            final out = <ExternalBackupFileEntry>[];
            await for (final entity in d.list(followLinks: false)) {
              if (entity is! File) continue;
              final stat = await entity.stat();
              out.add(
                ExternalBackupFileEntry(
                  fileName: p.basename(entity.path),
                  sizeBytes: stat.size,
                  modifiedAtMs: stat.modified.millisecondsSinceEpoch,
                ),
              );
            }
            return out;
          },
          onReadDirectoryFile: (binding, fileName) async {
            if (fileName == 'backup_20261128_090000.tally') {
              throw const Failure(
                FailureCode.storageUnavailable,
                '模拟iCloud离线读取失败',
              );
            }
            return File(p.join(binding.locator, fileName)).readAsBytes();
          },
          onWriteDirectoryFile: (binding, fileName, bytes) =>
              FileAccess.atomicWriteFile(
                File(p.join(binding.locator, fileName)),
                bytes,
              ),
        );

        final db = AppDatabase(NativeDatabase.memory(), nowMs: () => 1000);
        addTearDown(db.close);
        await db.select(db.accountBooks).get();
        final svc = TallyBackupService(
          db,
          reminderService: ReminderService(
            db,
            scheduler: InMemoryReminderScheduler(),
          ),
          fileAccess: access,
          localBackupsDirectoryProvider: () async => sandboxBk,
          attachmentsDirectoryProvider: () async => attDir,
        );

        await svc.bindExternalBackupDirectory(fileAccess: access);

        // Seed `conflict_dev1_20261128_120000.tally` in external dirA with version-1 content,
        // AND while dirA is disconnected, sandbox fallback holds a DIFFERENT archive under the same name!
        final extBytesV1 = Uint8List.fromList(utf8.encode('ext-archive-v1'));
        final sandboxBytesV2 = Uint8List.fromList(
          utf8.encode('divergent-sandbox-fallback-archive-v2'),
        );
        await File(
          p.join(dirA.path, 'conflict_dev1_20261128_120000.tally'),
        ).writeAsBytes(extBytesV1);
        await File(
          p.join(sandboxBk.path, 'conflict_dev1_20261128_120000.tally'),
        ).writeAsBytes(sandboxBytesV2);

        // Reconnect triggers `_migrateSandboxBackupsIntoExternal` -> MUST keep v1 AND write v2 as `_2.tally`!
        final listedA = await svc.listLocalBackups();
        final namesA = listedA.map((e) => e.fileName).toSet();
        expect(namesA, contains('conflict_dev1_20261128_120000.tally'));
        expect(namesA, contains('conflict_dev1_20261128_120000_2.tally'));
        expect(
          await File(
            p.join(dirA.path, 'conflict_dev1_20261128_120000.tally'),
          ).readAsBytes(),
          extBytesV1,
        );
        expect(
          await File(
            p.join(dirA.path, 'conflict_dev1_20261128_120000_2.tally'),
          ).readAsBytes(),
          sandboxBytesV2,
        );

        // Add an unreadable file (`backup_20261128_090000.tally`) + a valid file (`backup_20261128_130000.tally`) in dirA,
        // then rebind A -> B: unreadable file MUST NOT abort migrating the valid archives into dirB!
        await File(
          p.join(dirA.path, 'backup_20261128_090000.tally'),
        ).writeAsBytes(Uint8List.fromList(utf8.encode('unreadable')));
        await File(
          p.join(dirA.path, 'backup_20261128_130000.tally'),
        ).writeAsBytes(Uint8List.fromList(utf8.encode('valid-later-backup')));

        targetDir = dirB;
        await svc.bindExternalBackupDirectory(fileAccess: access);
        final namesB = (await svc.listLocalBackups())
            .map((e) => e.fileName)
            .toSet();
        expect(namesB, contains('conflict_dev1_20261128_120000.tally'));
        expect(namesB, contains('conflict_dev1_20261128_120000_2.tally'));
        expect(namesB, contains('backup_20261128_130000.tally'));
      },
    );

    test(
      '4. Push If-Match 412 race recovers via 3-way merge instead of throwing, and headless orphan pull refreshes >30d reactivated attachment timestamp',
      () async {
        final s3 = await _DeepAuditS3Server.start();
        final tempRoot = await Directory.systemTemp.createTemp('rev_412_');
        var now = DateTime.utc(2026, 11, 1, 10).millisecondsSinceEpoch;
        s3.simulatedServerDateUtc = DateTime.fromMillisecondsSinceEpoch(
          now,
          isUtc: true,
        );

        final dbA = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        final dbB = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        final dbC = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(() async {
          await dbA.close();
          await dbB.close();
          await dbC.close();
          await s3.close();
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
        await dbA.select(dbA.accountBooks).get();
        await dbB.select(dbB.accountBooks).get();
        await dbC.select(dbC.accountBooks).get();

        final svcA = TallyBackupService(
          dbA,
          reminderService: ReminderService(
            dbA,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'bk_a')),
          attachmentsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'att_a')),
        );
        final svcB = TallyBackupService(
          dbB,
          reminderService: ReminderService(
            dbB,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'bk_b')),
          attachmentsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'att_b')),
        );
        await svcA.saveS3Config(s3.buildConfig());
        await svcB.saveS3Config(s3.buildConfig());
        await svcA.setAutoArchiveBackupEnabled(false);
        await svcB.setAutoArchiveBackupEnabled(false);

        await LedgerService(dbA).saveRecord(
          commandId: 'init-r1',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('10.00'),
            recordTime: now,
            categoryId: 1,
            remark: '基础账单',
          ),
        );
        expect((await svcA.syncNow()).revision, 1);
        expect((await svcB.syncNow()).revision, 1);

        now += 5000;
        await LedgerService(dbA).saveRecord(
          commandId: 'a-r2-race',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('12.00'),
            recordTime: now,
            categoryId: 1,
            remark: 'A并发推送账单',
          ),
        );
        await LedgerService(dbB).saveRecord(
          commandId: 'b-r2-winner',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('18.00'),
            recordTime: now + 100,
            categoryId: 1,
            remark: 'B抢先提交head账单',
          ),
        );

        // Right when A attempts to PUT `sync/head.json` (after A already passed `_inspectRemoteSyncState`!),
        // B commits r2 first, causing A's `If-Match` PUT to fail with HTTP 412!
        var triggered412 = false;
        s3.onBeforePutKey = (key) async {
          if (!triggered412 && key.endsWith('/sync/head.json')) {
            triggered412 = true;
            s3.onBeforePutKey = null;
            final bOut = await svcB.syncNow();
            expect(bOut.revision, 2);
          }
        };
        final aOut = await svcA.syncNow();
        expect(triggered412, isTrue);
        expect(aOut.didMerge, isTrue);
        expect(aOut.revision, 3);
        expect(await dbA.select(dbA.records).get(), hasLength(3));

        // 4b. Headless orphan snapshot (`sync/latest_db.tally`, no `head.json`) with a >30d stale attachment object
        // MUST re-upload the embedded attachment during self-heal so `Last-Modified` refreshes!
        final attA = Directory(p.join(tempRoot.path, 'att_a'))
          ..createSync(recursive: true);
        final orphanPhoto = Uint8List.fromList(utf8.encode('orphan-photo-35d'));
        await File(
          p.join(attA.path, 'orphan_pic.jpg'),
        ).writeAsBytes(orphanPhoto);
        final orphanRecId = await LedgerService(dbA).saveRecord(
          commandId: 'a-orphan-pic',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('9.00'),
            recordTime: now + 200,
            categoryId: 1,
            remark: '孤立快照带图',
          ),
        );
        await (dbA.update(dbA.records)
              ..where((t) => t.recordId.equals(orphanRecId)))
            .write(const RecordsCompanion(images: Value('orphan_pic.jpg')));
        final fullOrphanPack = await svcA.createBackupBytes(
          includeAttachments: true,
        );

        final s3Orphan = await _DeepAuditS3Server.start();
        addTearDown(s3Orphan.close);
        final staleTime = DateTime.utc(2026, 9, 1, 10);
        final healTime = DateTime.utc(2026, 11, 15, 10);
        final objName = '${sha256Hex(orphanPhoto)}__orphan_pic.jpg';
        final attObjKey = 'TallyIsle/$cloudSyncAttachmentsDir/$objName';
        s3Orphan.objects[attObjKey] = orphanPhoto;
        s3Orphan.modifiedAt[attObjKey] = staleTime;
        s3Orphan.objects['TallyIsle/$legacyCloudSyncLatestDbPath'] =
            fullOrphanPack.bytes;
        s3Orphan.modifiedAt['TallyIsle/$legacyCloudSyncLatestDbPath'] =
            healTime;
        s3Orphan.simulatedServerDateUtc = healTime;

        final svcC = TallyBackupService(
          dbC,
          reminderService: ReminderService(
            dbC,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'bk_c')),
          attachmentsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'att_c')),
        );
        await svcC.saveS3Config(s3Orphan.buildConfig());
        await svcC.setAutoArchiveBackupEnabled(false);

        expect((await svcC.syncNow()).status, CloudSyncStatus.conflict);
        final cPull = await svcC.syncNow(
          resolution: SyncConflictResolution.useRemote,
        );
        expect(cPull.status, CloudSyncStatus.pulled);
        expect(s3Orphan.putCountsByKey[attObjKey], 1);
        expect(s3Orphan.modifiedAt[attObjKey], healTime);
      },
    );

    test(
      '5. WebDavClient.parsePropfindBackups rejects rewritten-prefix grandchildren and unrelated collections while accepting rewritten direct children',
      () {
        const xml = '''<?xml version="1.0" encoding="utf-8"?>
<d:multistatus xmlns:d="DAV:">
  <d:response>
    <d:href>/internal/TallyIsle/</d:href>
    <d:propstat>
      <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
      <d:status>HTTP/1.1 200 OK</d:status>
    </d:propstat>
  </d:response>
  <d:response>
    <d:href>/internal/TallyIsle/backup_20261128_120000.tally</d:href>
    <d:propstat>
      <d:prop>
        <d:getcontentlength>4096</d:getcontentlength>
        <d:getlastmodified>Sat, 28 Nov 2026 12:00:00 GMT</d:getlastmodified>
      </d:prop>
      <d:status>HTTP/1.1 200 OK</d:status>
    </d:propstat>
  </d:response>
  <d:response>
    <d:href>/internal/TallyIsle/sync/revisions/db_r1_aaaa1111bbbb2222.tally</d:href>
    <d:propstat>
      <d:prop>
        <d:getcontentlength>2048</d:getcontentlength>
        <d:getlastmodified>Sat, 28 Nov 2026 12:01:00 GMT</d:getlastmodified>
      </d:prop>
      <d:status>HTTP/1.1 200 OK</d:status>
    </d:propstat>
  </d:response>
  <d:response>
    <d:href>/other_folder/backup_20261128_120500.tally</d:href>
    <d:propstat>
      <d:prop>
        <d:getcontentlength>4096</d:getcontentlength>
        <d:getlastmodified>Sat, 28 Nov 2026 12:05:00 GMT</d:getlastmodified>
      </d:prop>
      <d:status>HTTP/1.1 200 OK</d:status>
    </d:propstat>
  </d:response>
</d:multistatus>''';
        final parsed = WebDavClient.parsePropfindBackups(
          xml,
          collectionPath: '/dav/TallyIsle',
        );
        expect(parsed.map((e) => e.fileName).toList(), <String>[
          'backup_20261128_120000.tally',
        ]);
      },
    );

    test(
      '6. [P1-07 & P3-01] Offline restore of >120 MiB lightweight conflict archive followed by online useLocal push hydrates & preserves remote attachmentManifest, and concurrent listLocalBackups/deleteLocalBackups never resurrects deleted .tally',
      () async {
        final s3 = await _DeepAuditS3Server.start();
        final tempRoot = await Directory.systemTemp.createTemp('rt3_p107_');
        var now = DateTime.utc(2026, 11, 20, 10, 0).millisecondsSinceEpoch;
        s3.simulatedServerDateUtc = DateTime.fromMillisecondsSinceEpoch(
          now,
          isUtc: true,
        );

        final dbA = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        final dbB = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        final dbC = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(() async {
          await dbA.close();
          await dbB.close();
          await dbC.close();
          await s3.close();
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
        await dbA.select(dbA.accountBooks).get();
        await dbB.select(dbB.accountBooks).get();
        await dbC.select(dbC.accountBooks).get();

        final attA = Directory(p.join(tempRoot.path, 'att_a'))
          ..createSync(recursive: true);
        final attB = Directory(p.join(tempRoot.path, 'att_b'))
          ..createSync(recursive: true);
        final attC = Directory(p.join(tempRoot.path, 'att_c'))
          ..createSync(recursive: true);

        final svcA = TallyBackupService(
          dbA,
          reminderService: ReminderService(
            dbA,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'bk_a')),
          attachmentsDirectoryProvider: () async => attA,
        );
        final svcB = TallyBackupService(
          dbB,
          reminderService: ReminderService(
            dbB,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'bk_b')),
          attachmentsDirectoryProvider: () async => attB,
        );
        final svcC = TallyBackupService(
          dbC,
          reminderService: ReminderService(
            dbC,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'bk_c')),
          attachmentsDirectoryProvider: () async => attC,
        );
        await svcA.saveS3Config(s3.buildConfig());
        await svcB.saveS3Config(s3.buildConfig());
        await svcC.saveS3Config(s3.buildConfig());
        await svcA.setAutoArchiveBackupEnabled(false);
        await svcB.setAutoArchiveBackupEnabled(false);
        await svcC.setAutoArchiveBackupEnabled(false);

        final ledgerA = LedgerService(dbA);
        final recId = await ledgerA.saveRecord(
          commandId: 'p107-rec',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('68.00'),
            recordTime: now,
            categoryId: 1,
            remark: '轻量冲突离线恢复测试',
          ),
        );
        final v1Bytes = Uint8List.fromList(utf8.encode('p107-photo-v1-bytes'));
        await File(p.join(attA.path, 'r1.jpg')).writeAsBytes(v1Bytes);
        await (dbA.update(dbA.records)..where((t) => t.recordId.equals(recId)))
            .write(const RecordsCompanion(images: Value('r1.jpg')));

        expect((await svcA.syncNow()).revision, 1);
        expect((await svcB.syncNow()).revision, 1);

        // Device A removes r1.jpg and pushes r2 (`head.json` now has empty attachmentManifest)
        await (dbA.update(dbA.records)..where((t) => t.recordId.equals(recId)))
            .write(const RecordsCompanion(images: Value(null)));
        await File(p.join(attA.path, 'r1.jpg')).delete();
        expect((await svcA.syncNow()).revision, 2);

        // Device B replaces r1.jpg with v2Bytes and triggers oversize lightweight conflict pack
        final syncBaseB = Directory('${attB.path}.sync_base');
        if (await syncBaseB.exists()) {
          await syncBaseB.delete(recursive: true);
        }
        final v2Bytes = Uint8List.fromList(
          utf8.encode('p107-photo-v2-large-conflict-bytes'),
        );
        await File(p.join(attB.path, 'r1.jpg')).writeAsBytes(v2Bytes);
        svcB.maxInlineConflictAttachmentBytes = 5;
        final conflictOut = await svcB.syncNow();
        expect(conflictOut.isConflict, isTrue);
        final conflictName = conflictOut.conflictBackupFileName!;

        // Device B first pulls remote r2 (`useRemote`) so local `attB/r1.jpg` is wiped
        final pullR2 = await svcB.syncNow(
          resolution: SyncConflictResolution.useRemote,
        );
        expect(pullR2.status, CloudSyncStatus.pulled);
        expect(File(p.join(attB.path, 'r1.jpg')).existsSync(), isFalse);

        // Device B goes OFFLINE and restores the lightweight conflict archive!
        s3.failPrefix = 'TallyIsle/';
        s3.failStatusOnPrefix = HttpStatus.serviceUnavailable;
        final restoredManifest = await svcB.restoreLocalBackup(conflictName);
        expect(restoredManifest.missingHydratedAttachmentCount, 1);
        expect(File(p.join(attB.path, 'r1.jpg')).existsSync(), isFalse);

        // Device B reconnects ONLINE and resolves with `useLocal`!
        s3.failPrefix = null;
        s3.failStatusOnPrefix = null;
        final pushUseLocal = await svcB.syncNow(
          resolution: SyncConflictResolution.useLocal,
        );
        expect(pushUseLocal.status, CloudSyncStatus.pushed);
        expect(
          File(p.join(attB.path, 'r1.jpg')).readAsBytesSync(),
          equals(v2Bytes),
        );
        expect(
          pushUseLocal.remoteHead!.attachmentManifest!['attachments/r1.jpg'],
          sha256Hex(v2Bytes),
        );

        // Device C pulls r3 and receives r1.jpg intact!
        final pullC = await svcC.syncNow();
        expect(pullC.status, CloudSyncStatus.pulled);
        expect(
          File(p.join(attC.path, 'r1.jpg')).readAsBytesSync(),
          equals(v2Bytes),
        );

        // Multi-step offline conflict chain (`[P1-07]`):
        // (a) Trigger a real oversize lightweight conflict `.tally` on `svcB`
        //     containing TWO attachments (`r1.jpg` & `drop_me.jpg`), pull remote to
        //     wipe local disk, restore that conflict `.tally` OFFLINE (2 missing
        //     unhydrated attachments), delete `drop_me.jpg`'s record reference locally
        //     while keeping `r1.jpg` unhydrated, then push `useLocal` ONLINE ->
        //     `r1.jpg` is hydrated & preserved while deleted `drop_me.jpg` is omitted!
        final dropBytes = Uint8List.fromList(
          utf8.encode('p107-photo-drop-unhydrated-bytes'),
        );
        final ledgerB = LedgerService(dbB);
        final dropRecId = await ledgerB.saveRecord(
          commandId: 'p107-drop-rec',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('12.00'),
            recordTime: now + 50,
            categoryId: 1,
            remark: '待本地删除图片单',
          ),
        );
        await File(p.join(attB.path, 'drop_me.jpg')).writeAsBytes(dropBytes);
        await (dbB.update(dbB.records)
              ..where((t) => t.recordId.equals(dropRecId)))
            .write(const RecordsCompanion(images: Value('drop_me.jpg')));
        // Modify the SAME record `recId` differently on A and B so 3-way merge cannot auto-resolve!
        await (dbB.update(dbB.records)..where((t) => t.recordId.equals(recId)))
            .write(const RecordsCompanion(remark: Value('B端并发改备注')));
        expect((await svcA.syncNow()).status, CloudSyncStatus.pulled);
        await (dbA.update(
          dbA.records,
        )..where((t) => t.recordId.equals(recId))).write(
          const RecordsCompanion(remark: Value('A端并发改备注'), images: Value(null)),
        );
        await File(p.join(attA.path, 'r1.jpg')).delete();
        expect((await svcA.syncNow()).status, CloudSyncStatus.pushed);
        if (await syncBaseB.exists()) {
          await syncBaseB.delete(recursive: true);
        }
        final twoAttConflictOut = await svcB.syncNow();
        expect(twoAttConflictOut.isConflict, isTrue);
        final twoAttConflictName = twoAttConflictOut.conflictBackupFileName!;

        // Pull remote on B so both `r1.jpg` and `drop_me.jpg` are removed from local `attB`!
        expect(
          (await svcB.syncNow(
            resolution: SyncConflictResolution.useRemote,
          )).status,
          CloudSyncStatus.pulled,
        );
        expect(File(p.join(attB.path, 'r1.jpg')).existsSync(), isFalse);
        expect(File(p.join(attB.path, 'drop_me.jpg')).existsSync(), isFalse);

        // Restore `twoAttConflictName` OFFLINE -> 2 unhydrated attachments!
        s3.failPrefix = 'TallyIsle/';
        s3.failStatusOnPrefix = HttpStatus.serviceUnavailable;
        final twoAttRestore = await svcB.restoreLocalBackup(twoAttConflictName);
        expect(twoAttRestore.missingHydratedAttachmentCount, 2);

        // Delete `dropRecId` locally while offline, keeping `recId` (`r1.jpg`)!
        await ledgerB.deleteRecord(
          commandId: 'del-drop-rec-offline',
          recordId: dropRecId,
        );
        s3.failPrefix = null;
        s3.failStatusOnPrefix = null;
        final pushKeepOnly = await svcB.syncNow(
          resolution: SyncConflictResolution.useLocal,
        );
        expect(pushKeepOnly.status, CloudSyncStatus.pushed);
        expect(
          pushKeepOnly.remoteHead!.attachmentManifest!.keys.toList(),
          <String>['attachments/r1.jpg'],
        );
        expect(
          File(p.join(attB.path, 'r1.jpg')).readAsBytesSync(),
          equals(v2Bytes),
        );
        expect(File(p.join(attB.path, 'drop_me.jpg')).existsSync(), isFalse);

        // (b) Restoring lightweight conflict `.tally` #1 offline and then restoring
        //     a normal full `.tally` #2 offline MUST clear `prefKeyPendingRemoteAttachmentManifest` immediately!
        expect((await svcC.syncNow()).status, CloudSyncStatus.pulled);
        final fullCleanMetaOnC = await svcC.createLocalBackup();
        final fullCleanBytesOnC = await svcC.localTarget.readBackup(
          fullCleanMetaOnC.fileName,
        );
        await File(p.join(attB.path, 'r1.jpg')).delete();
        s3.failPrefix = 'TallyIsle/';
        s3.failStatusOnPrefix = HttpStatus.serviceUnavailable;
        await svcB.restoreLocalBackup(conflictName);
        final pendingAfterConflict1 =
            await (dbB.select(dbB.preferences)..where(
                  (t) => t.key.equals(prefKeyPendingRemoteAttachmentManifest),
                ))
                .getSingleOrNull();
        expect(pendingAfterConflict1, isNotNull);

        await svcB.restoreFromBytes(fullCleanBytesOnC);
        final pendingAfterFull2 =
            await (dbB.select(dbB.preferences)..where(
                  (t) => t.key.equals(prefKeyPendingRemoteAttachmentManifest),
                ))
                .getSingleOrNull();
        expect(pendingAfterFull2, isNull);
        s3.failPrefix = null;
        s3.failStatusOnPrefix = null;

        // [P3-01]: Concurrent `listLocalBackups()` sandbox migration + `deleteLocalBackups`
        final extDir = Directory(p.join(tempRoot.path, 'race_ext'))
          ..createSync(recursive: true);
        final sandboxDir = Directory(p.join(tempRoot.path, 'race_sandbox'))
          ..createSync(recursive: true);
        final migrationWriteStarted = Completer<void>();
        final slowRaceAccess = FileAccess(
          onPickBackupDirectory: (_) async => ExternalBackupDirBinding(
            mode: ExternalBackupDirMode.appleBookmark,
            locator: extDir.path,
            displayPath: extDir.path,
            boundAtMs: now,
          ),
          onCheckDirectoryAccessible: (_) async => true,
          onListDirectoryFiles: (binding) async {
            final d = Directory(binding.locator);
            if (!await d.exists()) return const <ExternalBackupFileEntry>[];
            final out = <ExternalBackupFileEntry>[];
            await for (final ent in d.list(followLinks: false)) {
              if (ent is! File) continue;
              final st = await ent.stat();
              out.add(
                ExternalBackupFileEntry(
                  fileName: p.basename(ent.path),
                  sizeBytes: st.size,
                  modifiedAtMs: st.modified.millisecondsSinceEpoch,
                ),
              );
            }
            return out;
          },
          onReadDirectoryFile: (binding, fileName) =>
              File(p.join(binding.locator, fileName)).readAsBytes(),
          onDeleteDirectoryFile: (binding, fileName) async {
            final f = File(p.join(binding.locator, fileName));
            if (await f.exists()) await f.delete();
          },
          onWriteDirectoryFile: (binding, fileName, bytes) async {
            if (fileName == 'race_target.tally' &&
                !migrationWriteStarted.isCompleted) {
              migrationWriteStarted.complete();
              await Future<void>.delayed(const Duration(milliseconds: 120));
            }
            await FileAccess.atomicWriteFile(
              File(p.join(binding.locator, fileName)),
              bytes,
            );
          },
        );
        final dbRace = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(dbRace.close);
        await dbRace.select(dbRace.accountBooks).get();
        final svcRace = TallyBackupService(
          dbRace,
          reminderService: ReminderService(
            dbRace,
            scheduler: InMemoryReminderScheduler(),
          ),
          fileAccess: slowRaceAccess,
          localBackupsDirectoryProvider: () async => sandboxDir,
          attachmentsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'race_att')),
        );
        await svcRace.bindExternalBackupDirectory();
        // Drop a fallback `.tally` into sandbox directly to simulate offline fallback file
        final samplePack = await svcB.localTarget.readBackup(conflictName);
        await File(
          p.join(sandboxDir.path, 'race_target.tally'),
        ).writeAsBytes(samplePack);

        final listFut = svcRace.listLocalBackups();
        await migrationWriteStarted.future;
        final delFut = svcRace.deleteLocalBackups(<String>[
          'race_target.tally',
        ]);
        await Future.wait<Object?>(<Future<Object?>>[listFut, delFut]);

        expect(
          File(p.join(extDir.path, 'race_target.tally')).existsSync(),
          isFalse,
        );
        expect(
          File(p.join(sandboxDir.path, 'race_target.tally')).existsSync(),
          isFalse,
        );
      },
    );
  });
}
