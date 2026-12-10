import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/data/backup/tally_backup_service.dart';
import 'package:tallyisle/data/backup/webdav_client.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/reminder/reminder_service.dart';
import 'package:tallyisle/domain/rules/cloud_sync_rules.dart';
import 'package:tallyisle/domain/rules/tally_backup_crypto.dart';
import 'package:tallyisle/features/backup/backup_history_sheet.dart';
import 'package:tallyisle/features/backup/backup_page.dart';
import 'package:tallyisle/features/backup/backup_passphrase_sheet.dart';
import 'package:tallyisle/features/backup/backup_providers.dart';
import 'package:tallyisle/features/backup/mobile_sync_backup_quick_sheet.dart';
import 'package:tallyisle/features/backup/s3_config_page.dart';
import 'package:tallyisle/features/backup/webdav_config_page.dart';
import 'package:tallyisle/features/common/common.dart';
import 'package:tallyisle/features/reminder/reminder_providers.dart';
import 'package:tallyisle/platform/files.dart';
import 'package:tallyisle/platform/notifications.dart';

final class _WidgetTestWebDavServer {
  _WidgetTestWebDavServer._(this._server);

  final HttpServer _server;
  final Map<String, Uint8List> files = <String, Uint8List>{};
  final Map<String, int> getCountsByPath = <String, int>{};
  final Set<String> collections = <String>{'/dav'};

  String get baseUrl => 'http://127.0.0.1:${_server.port}/dav';

  static Future<_WidgetTestWebDavServer> start() async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final s = _WidgetTestWebDavServer._(http);
    http.listen(s._handle);
    return s;
  }

  Future<void> close() => _server.close(force: true);

  static String _norm(String raw) {
    final d = Uri.decodeFull(raw);
    return d.length > 1 && d.endsWith('/') ? d.substring(0, d.length - 1) : d;
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      await _handleInner(req);
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  Future<void> _handleInner(HttpRequest req) async {
    final path = _norm(req.uri.path);
    switch (req.method) {
      case 'MKCOL':
        await req.drain<void>();
        collections.add(path);
        req.response.statusCode = HttpStatus.created;
        await req.response.close();
      case 'PROPFIND':
        await req.drain<void>();
        if (!collections.contains(path)) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        final depth = req.headers.value('Depth') ?? '1';
        final xml = StringBuffer(
          '<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">'
          '<D:response><D:href>${Uri.encodeFull('$path/')}</D:href>'
          '<D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>'
          '<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>',
        );
        if (depth != '0') {
          final prefix = '$path/';
          for (final e in files.entries) {
            if (!e.key.startsWith(prefix)) continue;
            final name = e.key.substring(prefix.length);
            if (name.contains('/')) continue;
            xml.write(
              '<D:response><D:href>${Uri.encodeFull(e.key)}</D:href>'
              '<D:propstat><D:prop>'
              '<D:displayname>$name</D:displayname>'
              '<D:getcontentlength>${e.value.length}</D:getcontentlength>'
              '<D:getlastmodified>${HttpDate.format(DateTime.utc(2026, 11, 11, 8))}</D:getlastmodified>'
              '<D:resourcetype/>'
              '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>',
            );
          }
        }
        xml.write('</D:multistatus>');
        req.response.statusCode = 207;
        req.response.write(xml.toString());
        await req.response.close();
      case 'PUT':
        final b = BytesBuilder(copy: false);
        await for (final c in req) {
          b.add(c);
        }
        files[path] = b.takeBytes();
        req.response.statusCode = HttpStatus.created;
        await req.response.close();
      case 'MOVE':
        await req.drain<void>();
        final dest = _norm(Uri.parse(req.headers.value('Destination')!).path);
        files[dest] = files.remove(path)!;
        req.response.statusCode = HttpStatus.created;
        await req.response.close();
      case 'GET':
        await req.drain<void>();
        final data = files[path];
        if (data == null) {
          req.response.statusCode = HttpStatus.notFound;
        } else {
          getCountsByPath[path] = (getCountsByPath[path] ?? 0) + 1;
          req.response.statusCode = HttpStatus.ok;
          req.response.contentLength = data.length;
          req.response.add(data);
        }
        await req.response.close();
      case 'DELETE':
        await req.drain<void>();
        files.remove(path);
        req.response.statusCode = HttpStatus.noContent;
        await req.response.close();
      default:
        await req.drain<void>();
        req.response.statusCode = HttpStatus.ok;
        await req.response.close();
    }
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    for (var i = 0; i < 80; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 60));
      final busyBackup = find
          .byKey(const Key('webdav_transfer_progress'), skipOffstage: false)
          .evaluate()
          .isNotEmpty;
      final busyConfig = find
          .byKey(const Key('webdav_config_busy'), skipOffstage: false)
          .evaluate()
          .isNotEmpty;
      final busyLinear = find
          .byType(LinearProgressIndicator, skipOffstage: false)
          .evaluate()
          .isNotEmpty;
      final busyVerifying = find
          .text('校验中…', skipOffstage: false)
          .evaluate()
          .isNotEmpty;
      if (!busyBackup &&
          !busyConfig &&
          !busyLinear &&
          !busyVerifying &&
          i >= 6) {
        break;
      }
    }
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  Widget buildApp({
    required AppDatabase db,
    required Directory localDir,
    required Directory attDir,
    required FileAccess fileAccess,
    required ReminderScheduler scheduler,
  }) => ProviderScope(
    retry: (_, _) => null,
    overrides: [
      databaseProvider.overrideWith((ref) async => db),
      reminderSchedulerProvider.overrideWithValue(scheduler),
      backupFileAccessProvider.overrideWithValue(fileAccess),
      backupLocalDirectoryOverrideProvider.overrideWithValue(
        () async => localDir,
      ),
      backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
        () async => attDir,
      ),
    ],
    child: const MaterialApp(home: BackupPage()),
  );

  testWidgets(
    'BackupPage shows 未配置 initially, creates/exports/shares local .tally backup, and restores safely',
    (tester) async {
      HttpOverrides.global = null;
      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      final scheduler = InMemoryReminderScheduler();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await scheduler.dispose();
        await tester.runAsync(db.close);
      });

      final tempRoot = await tester.runAsync(
        () => Directory.systemTemp.createTemp('tally_widget_bk_1_'),
      );
      addTearDown(() async {
        await tester.runAsync(() async {
          if (tempRoot != null && await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      });

      await tester.runAsync(() async {
        await db
            .into(db.notes)
            .insert(
              NotesCompanion.insert(
                title: const Value('备份前便签'),
                content: '原始重要记录',
                createTime: 1000,
                updateTime: 1000,
              ),
            );
      });

      String? savedName;
      Uint8List? savedBytes;
      String? sharedName;

      final fakeFileAccess = FileAccess(
        onSaveBytes: (name, bytes, _) async {
          savedName = name;
          savedBytes = bytes;
        },
        onShareBytes: (name, bytes, _, _) async {
          sharedName = name;
        },
      );

      final localDir = Directory(p.join(tempRoot!.path, 'local'));
      final attDir = Directory(p.join(tempRoot.path, 'att'));

      await tester.pumpWidget(
        buildApp(
          db: db,
          localDir: localDir,
          attDir: attDir,
          fileAccess: fakeFileAccess,
          scheduler: scheduler,
        ),
      );
      await settle(tester);

      // 1. Default 未启用 hides cloud_backend_selector / config / sync buttons & Card 3 on level-1 BackupPage,
      // showing only a clean full-width 开启并配置云同步 button.
      expect(find.byKey(const Key('backup_page')), findsOneWidget);
      expect(find.byKey(const Key('backup_status_strip')), findsOneWidget);
      expect(find.text('云同步：未启用'), findsOneWidget);
      expect(find.text('含图片'), findsOneWidget);
      expect(find.byKey(const Key('include_attachments_switch')), findsNothing);
      expect(find.byKey(const Key('cloud_backend_selector')), findsNothing);
      expect(find.byKey(const Key('open_webdav_config_button')), findsNothing);
      expect(find.byKey(const Key('open_s3_config_button')), findsNothing);
      expect(find.byKey(const Key('cloud_sync_now_button')), findsNothing);
      expect(
        find.byKey(const Key('cloud_sync_go_configure_button')),
        findsOneWidget,
      );
      expect(find.text('开启并配置云同步'), findsOneWidget);
      expect(find.text('云端历史备份'), findsNothing);

      // Select WebDAV inside 同步与备份策略 -> 云同步 -> 云存储服务
      await tester.tap(find.byKey(const Key('cloud_sync_go_configure_button')));
      await settle(tester);
      expect(find.byKey(const Key('backup_strategy_sheet')), findsOneWidget);
      expect(find.text('云同步配置'), findsOneWidget);
      expect(find.text('云端自动同步'), findsOneWidget);
      expect(find.byKey(const Key('auto_cloud_sync_switch')), findsNothing);
      expect(
        find.byKey(const Key('cloud_sync_single_device_notice')),
        findsNothing,
      );
      // Verify single-line subtitle alignment (zero subtitles on any switch or nav row)
      for (final el in find.byType(TallySwitchRow).evaluate()) {
        expect((el.widget as TallySwitchRow).subtitle, isNull);
      }
      for (final el in find.byType(TallyValueNavRow).evaluate()) {
        expect((el.widget as TallyValueNavRow).subtitle, isNull);
      }

      await tester.tap(find.byKey(const Key('cloud_backend_selector')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('cloud_backend_option_webdav')));
      await settle(tester);
      expect(
        find.byKey(const Key('open_webdav_config_button')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('open_s3_config_button')), findsNothing);

      // Pop strategy sheet -> level-1 BackupPage shows 前往配置 WebDAV and Card 3 with updated hint
      Navigator.of(
        tester.element(find.byKey(const Key('backup_strategy_sheet'))),
      ).pop();
      await settle(tester);
      expect(find.byKey(const Key('open_webdav_config_button')), findsNothing);
      expect(find.byKey(const Key('cloud_sync_now_button')), findsNothing);
      expect(
        find.byKey(const Key('cloud_sync_go_configure_button')),
        findsOneWidget,
      );
      expect(find.text('前往配置 WebDAV'), findsOneWidget);
      expect(find.text('云端历史备份'), findsOneWidget);
      expect(find.text('未配置'), findsOneWidget);
      expect(find.text('WebDAV尚未完成配置，请在「同步与备份策略」中完成连接配置。'), findsOneWidget);
      final uploadBtn = tester.widget<FilledButton>(
        find.byKey(const Key('webdav_backup_now_button')),
      );
      expect(uploadBtn.onPressed, isNull);

      // Select S3 对象存储 inside strategy sheet -> level-1 shows 前往配置 S3 对象存储 & S3 hint
      await tester.tap(find.byKey(const Key('cloud_sync_go_configure_button')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('cloud_backend_selector')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('cloud_backend_option_s3')));
      await settle(tester);
      expect(find.byKey(const Key('open_s3_config_button')), findsOneWidget);
      expect(find.byKey(const Key('open_webdav_config_button')), findsNothing);
      Navigator.of(
        tester.element(find.byKey(const Key('backup_strategy_sheet'))),
      ).pop();
      await settle(tester);
      expect(find.text('前往配置 S3 对象存储'), findsOneWidget);
      expect(find.text('云端历史备份'), findsOneWidget);
      expect(find.text('S3 对象存储尚未完成配置，请在「同步与备份策略」中完成连接配置。'), findsOneWidget);

      // Switch back to 未启用 inside strategy sheet -> hides Card 3 again & toggle lightweight/full export switch
      await tester.tap(
        find.byKey(const Key('backup_open_strategy_sheet_button')),
      );
      await settle(tester);
      expect(find.byKey(const Key('backup_strategy_sheet')), findsOneWidget);
      await tester.tap(find.byKey(const Key('cloud_backend_selector')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('cloud_backend_option_none')));
      await settle(tester);
      expect(find.byKey(const Key('open_webdav_config_button')), findsNothing);
      expect(find.byKey(const Key('open_s3_config_button')), findsNothing);

      // 2. Toggle lightweight / full export switch (§6.3)
      await tester.tap(find.byKey(const Key('include_attachments_switch')));
      await settle(tester);
      expect(
        tester
            .widget<Switch>(find.byKey(const Key('include_attachments_switch')))
            .value,
        isFalse,
      );

      expect(
        find.byKey(const Key('backup_strategy_sheet_done_button')),
        findsNothing,
      );
      Navigator.of(
        tester.element(find.byKey(const Key('backup_strategy_sheet'))),
      ).pop();
      await settle(tester);
      expect(find.text('云端历史备份'), findsNothing);
      expect(find.text('开启并配置云同步'), findsOneWidget);
      expect(find.text('纯数据'), findsOneWidget);

      await tester.tap(
        find.byKey(const Key('backup_open_strategy_sheet_button')),
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('include_attachments_switch')));
      await settle(tester);
      Navigator.of(
        tester.element(find.byKey(const Key('backup_strategy_sheet'))),
      ).pop();
      await settle(tester);
      expect(find.text('含图片'), findsOneWidget);

      // 3. Create local backup, export via SAF/SaveAs, and share
      final createBtn = find.byKey(const Key('local_backup_create_button'));
      await tester.ensureVisible(createBtn);
      await settle(tester);
      await tester.tap(createBtn);
      await settle(tester);
      expect(find.byKey(const Key('local_backups_empty')), findsNothing);
      expect(find.textContaining('便签 1'), findsOneWidget);

      final exportBtn = find.byKey(const Key('local_backup_export_button'));
      await tester.ensureVisible(exportBtn);
      await settle(tester);
      await tester.tap(exportBtn);
      await settle(tester);
      expect(savedName, isNotNull);
      expect(savedBytes, isNotEmpty);

      final shareBtn = find.byKey(const Key('local_backup_share_button'));
      await tester.ensureVisible(shareBtn);
      await settle(tester);
      await tester.tap(shareBtn);
      await settle(tester);
      expect(sharedName, isNotNull);

      // 4. Delete all notes in DB, then restore from the local backup list item
      await tester.runAsync(() => db.delete(db.notes).go());
      expect(await tester.runAsync(() => db.select(db.notes).get()), isEmpty);

      final restoreBtnFinder = find.widgetWithText(TextButton, '恢复').first;
      await tester.ensureVisible(restoreBtnFinder);
      await settle(tester);
      await tester.tap(restoreBtnFinder);
      await settle(tester);
      expect(find.text('确认恢复此本地备份？'), findsOneWidget);

      await tester.tap(find.text('确认恢复'));
      await settle(tester);

      final restoredNotes = await tester.runAsync(
        () => db.select(db.notes).get(),
      );
      expect(restoredNotes, hasLength(1));
      expect(restoredNotes!.single.content, '原始重要记录');

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'WebDavConfigPage tests connection, saves config, uploads to WebDAV, restores, and deletes remote backup',
    (tester) async {
      HttpOverrides.global = null;
      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      final scheduler = InMemoryReminderScheduler();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await scheduler.dispose();
        await tester.runAsync(db.close);
      });

      final tempRoot = await tester.runAsync(
        () => Directory.systemTemp.createTemp('tally_widget_bk_2_'),
      );
      final server = await tester.runAsync(_WidgetTestWebDavServer.start);
      addTearDown(() async {
        await tester.runAsync(() async {
          await server?.close();
          if (tempRoot != null && await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      });

      await tester.runAsync(() async {
        await db
            .into(db.notes)
            .insert(
              NotesCompanion.insert(
                title: const Value('云端便签'),
                content: 'WebDAV 往返验证',
                createTime: 2000,
                updateTime: 2000,
              ),
            );
      });

      await tester.pumpWidget(
        buildApp(
          db: db,
          localDir: Directory(p.join(tempRoot!.path, 'local')),
          attDir: Directory(p.join(tempRoot.path, 'att')),
          fileAccess: const FileAccess(),
          scheduler: scheduler,
        ),
      );
      await settle(tester);

      // Open strategy sheet -> select WebDAV channel -> open inline WebDavConfigFormBody
      expect(find.byKey(const Key('open_webdav_config_button')), findsNothing);
      await tester.tap(find.byKey(const Key('cloud_sync_go_configure_button')));
      await settle(tester);
      expect(find.byKey(const Key('backup_strategy_sheet')), findsOneWidget);

      await tester.tap(find.byKey(const Key('cloud_backend_selector')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('cloud_backend_option_webdav')));
      await settle(tester);
      expect(find.byKey(const Key('open_s3_config_button')), findsNothing);

      final openConfigBtn = find.byKey(const Key('open_webdav_config_button'));
      await tester.ensureVisible(openConfigBtn);
      await settle(tester);
      await tester.tap(openConfigBtn);
      await settle(tester);

      expect(find.byKey(const Key('webdav_config_page')), findsOneWidget);
      expect(find.byType(WebDavConfigFormBody), findsOneWidget);
      // Inline push inside the same modal host — zero stacked Dialog/BottomSheet
      expect(
        find.byType(Dialog).evaluate().length +
            find.byType(BottomSheet).evaluate().length,
        1,
      );
      expect(find.byKey(const Key('webdav_clear_config_button')), findsNothing);

      await tester.enterText(
        find.byKey(const Key('webdav_url_input')),
        server!.baseUrl,
      );
      await tester.enterText(
        find.byKey(const Key('webdav_username_input')),
        'dav_user',
      );
      await tester.enterText(
        find.byKey(const Key('webdav_password_input')),
        'dav_secret_token',
      );
      await tester.enterText(
        find.byKey(const Key('webdav_remote_dir_input')),
        '/TallyIsleCloud',
      );

      // WebDAV connection form focuses strictly on credentials (no backup policy card)
      expect(find.byKey(const Key('webdav_keep_count_dropdown')), findsNothing);
      expect(find.byKey(const Key('webdav_auto_backup_switch')), findsNothing);

      // Test connection against real loopback server
      final testConnBtn = find.byKey(
        const Key('webdav_test_connection_button'),
      );
      await tester.ensureVisible(testConnBtn);
      await settle(tester);
      await tester.tap(testConnBtn);
      await settle(tester);
      expect(find.text('连接成功，远端目录读写权限验证通过'), findsOneWidget);

      // Save config -> pops back to strategy root showing "已配置" and toast
      final saveCfgBtn = find.byKey(const Key('webdav_save_config_button'));
      await tester.ensureVisible(saveCfgBtn);
      await settle(tester);
      await tester.tap(saveCfgBtn);
      await settle(tester);
      expect(find.byKey(const Key('backup_strategy_sheet')), findsOneWidget);
      expect(find.text('WebDAV 配置已更新'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('open_webdav_config_button')),
          matching: find.text('已配置'),
        ),
        findsOneWidget,
      );

      // Re-open inline WebDAV form -> exposes '清除配置' action in sub-page header, then go back
      await tester.tap(find.byKey(const Key('open_webdav_config_button')));
      await settle(tester);
      expect(
        find.byKey(const Key('webdav_clear_config_button')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(kTallyInlineBackButtonKey));
      await settle(tester);

      // Configure cloud backup retention count (20 份) in unified Strategy Sheet
      expect(find.text('云端自动备份'), findsOneWidget);
      final cloudKeepRow = find.byKey(
        const Key('cloud_backup_keep_count_selector'),
      );
      await tester.ensureVisible(cloudKeepRow);
      await settle(tester);
      await tester.tap(cloudKeepRow);
      await settle(tester);
      await tester.tap(find.text('20 份').last);
      await settle(tester);
      Navigator.of(
        tester.element(find.byKey(const Key('backup_strategy_sheet'))),
      ).pop();
      await settle(tester);
      expect(find.byKey(const Key('backup_page')), findsOneWidget);
      expect(find.byKey(const Key('cloud_sync_now_button')), findsOneWidget);
      expect(
        find.byKey(const Key('cloud_sync_go_configure_button')),
        findsNothing,
      );
      expect(find.text('已配置'), findsOneWidget);
      expect(find.textContaining('保留最近 20 份'), findsOneWidget);

      // Upload backup to WebDAV
      final cloudUploadBtn = find.byKey(const Key('webdav_backup_now_button'));
      await tester.ensureVisible(cloudUploadBtn);
      await settle(tester);
      await tester.tap(cloudUploadBtn);
      await settle(tester);

      expect(server.files, hasLength(1));
      final remoteFileName = p.posix.basename(server.files.keys.single);
      expect(
        find.byKey(Key('webdav_backup_item_$remoteFileName')),
        findsOneWidget,
      );

      // Wipe local notes, then restore from WebDAV item
      await tester.runAsync(() => db.delete(db.notes).go());
      expect(await tester.runAsync(() => db.select(db.notes).get()), isEmpty);

      final remoteRestoreBtn = find.byKey(
        Key('webdav_restore_$remoteFileName'),
      );
      await tester.ensureVisible(remoteRestoreBtn);
      await settle(tester);
      await tester.tap(remoteRestoreBtn);
      await settle(tester);
      expect(find.text('确认从 WebDAV 恢复？'), findsOneWidget);
      await tester.tap(find.text('确认恢复'));
      await settle(tester);

      final notesAfter = await tester.runAsync(() => db.select(db.notes).get());
      expect(notesAfter, hasLength(1));
      expect(notesAfter!.single.content, 'WebDAV 往返验证');

      // Delete remote backup item
      final remoteDeleteBtn = find.byKey(Key('webdav_delete_$remoteFileName'));
      await tester.ensureVisible(remoteDeleteBtn);
      await settle(tester);
      await tester.tap(remoteDeleteBtn);
      await settle(tester);
      expect(find.text('删除远端备份？'), findsOneWidget);
      await tester.tap(find.text('删除'));
      await settle(tester);

      expect(server.files, isEmpty);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'BackupPage folds inline local & cloud backups to latest 3 with 冲突保护 badges, and BackupHistoryManagementDialog filters, exports, and batch-deletes on 360x640 mobile and 1280x800 desktop without overflow',
    (tester) async {
      HttpOverrides.global = null;
      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      final scheduler = InMemoryReminderScheduler();
      final tempRoot = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('tally_widget_bk_fold_'),
      ))!;
      final server = (await tester.runAsync(_WidgetTestWebDavServer.start))!;

      addTearDown(() async {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        await tester.pumpWidget(const SizedBox());
        await scheduler.dispose();
        await tester.runAsync(server.close);
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      });

      final localDir = Directory(p.join(tempRoot.path, 'local'));
      final attDir = Directory(p.join(tempRoot.path, 'att'));
      late final TallyBackupService service;
      late final Uint8List validArchiveBytes;

      const fiveNamesNewestFirst = <String>[
        'conflict_dev1_20261124_100500.tally',
        'backup_20261124_100400.tally',
        'conflict_dev1_20261124_100300.tally',
        'backup_20261124_100200.tally',
        'backup_20261124_100100.tally',
      ];

      await tester.runAsync(() async {
        await db
            .into(db.notes)
            .insert(
              NotesCompanion.insert(
                title: const Value('折叠与批管验证'),
                content: '共五份备份测试',
                createTime: 3000,
                updateTime: 3000,
              ),
            );
        service = TallyBackupService(
          db,
          reminderService: ReminderService(db, scheduler: scheduler),
          localBackupsDirectoryProvider: () async => localDir,
          attachmentsDirectoryProvider: () async => attDir,
        );
        final davCfg = WebDavConfig(
          serverUrl: server.baseUrl,
          username: 'dav_user',
          password: 'dav_password',
          remoteDirectory: '/TallyFold',
          keepCount: 20,
        );
        await service.saveWebDavConfig(davCfg);
        validArchiveBytes = (await service.createBackupBytes()).bytes;

        await localDir.create(recursive: true);
        server.collections.add('/dav/TallyFold');
        for (var i = 0; i < fiveNamesNewestFirst.length; i++) {
          final name = fiveNamesNewestFirst[i];
          final ts = DateTime(2026, 11, 24, 10, 5 - i);
          final localFile = File(p.join(localDir.path, name));
          await localFile.writeAsBytes(validArchiveBytes, flush: true);
          await localFile.setLastModified(ts);
          server.files['/dav/TallyFold/$name'] = validArchiveBytes;
        }

        // Seed pending conflict cursor pointing to the newest local conflict archive
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyCloudSyncCursor,
                value: jsonEncode(
                  LocalSyncCursor(
                    lastSyncedRevision: 3,
                    lastSyncedDataSha256: 'a' * 64,
                    lastSyncedAtMs: DateTime(
                      2026,
                      11,
                      24,
                      9,
                    ).millisecondsSinceEpoch,
                    targetFingerprint: davCfg.targetFingerprint,
                    lastConflictFileName: 'conflict_dev1_20261124_100500.tally',
                    lastConflictSha256: 'b' * 64,
                  ).toJson(),
                ),
              ),
            );
      });

      String? exportedName;
      Uint8List? exportedBytes;
      final fakeFileAccess = FileAccess(
        onSaveBytes: (name, bytes, _) async {
          exportedName = name;
          exportedBytes = bytes;
        },
      );

      // 1. Render on narrow 360x640 mobile viewport with 1.2x text scale!
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('mobile_fold_scope'),
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            reminderSchedulerProvider.overrideWithValue(scheduler),
            backupFileAccessProvider.overrideWithValue(fakeFileAccess),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => localDir,
            ),
            backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
              () async => attDir,
            ),
          ],
          child: MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 640),
              textScaler: TextScaler.linear(1.2),
            ),
            child: const MaterialApp(home: BackupPage()),
          ),
        ),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);

      // Verify inline Local Backups shows ONLY the latest 3 items and hides the 2 older ones
      for (final visibleName in fiveNamesNewestFirst.take(3)) {
        expect(
          find.byKey(Key('local_backup_item_$visibleName')),
          findsOneWidget,
        );
      }
      for (final foldedName in fiveNamesNewestFirst.skip(3)) {
        expect(find.byKey(Key('local_backup_item_$foldedName')), findsNothing);
      }
      // Verify inline Cloud Backups also shows ONLY the latest 3 items
      for (final visibleName in fiveNamesNewestFirst.take(3)) {
        expect(
          find.byKey(Key('webdav_backup_item_$visibleName')),
          findsOneWidget,
        );
      }
      for (final foldedName in fiveNamesNewestFirst.skip(3)) {
        expect(find.byKey(Key('webdav_backup_item_$foldedName')), findsNothing);
      }
      expect(find.text('冲突保护'), findsWidgets);
      expect(find.text('查看全部（共 5 份）/ 批量管理'), findsNWidgets(2));

      // 2. Open Local BackupHistoryManagementDialog on 360x640 mobile
      final openLocalAllBtn = find.byKey(
        const Key('open_all_local_backups_button'),
      );
      await tester.ensureVisible(openLocalAllBtn);
      await settle(tester);
      await tester.tap(openLocalAllBtn);
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('backup_history_management_dialog')),
        findsOneWidget,
      );

      // Filter chips: 冲突保护包 -> shows only the 2 conflict items
      await tester.tap(find.byKey(const Key('backup_filter_conflict')));
      await settle(tester);
      expect(
        find.byKey(
          const Key('backup_history_row_conflict_dev1_20261124_100500.tally'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const Key('backup_history_row_backup_20261124_100400.tally'),
        ),
        findsNothing,
      );

      // Filter chips: 常规备份 -> shows routine items, then tap 选中全部冲突包 -> switches & selects all conflicts!
      await tester.tap(find.byKey(const Key('backup_filter_routine')));
      await settle(tester);
      await tester.tap(
        find.byKey(const Key('backup_history_select_conflicts_button')),
      );
      await settle(tester);
      expect(find.text('删除已选 (2)'), findsOneWidget);

      // Single-item export from BackupHistoryManagementDialog
      await tester.tap(
        find.byKey(
          const Key(
            'backup_history_export_conflict_dev1_20261124_100500.tally',
          ),
        ),
      );
      await settle(tester);
      expect(exportedName, 'conflict_dev1_20261124_100500.tally');
      expect(exportedBytes, equals(validArchiveBytes));

      // Test 全选 / 取消全选 on 全部 filter
      await tester.tap(find.byKey(const Key('backup_filter_all')));
      await settle(tester);
      await tester.tap(
        find.byKey(const Key('backup_history_select_all_button')),
      );
      await settle(tester);
      expect(find.text('删除已选 (5)'), findsOneWidget);
      await tester.tap(
        find.byKey(const Key('backup_history_select_all_button')),
      );
      await settle(tester);
      expect(find.text('删除已选 (0)'), findsOneWidget);

      // Select all conflict archives and execute confirmed batch delete!
      await tester.tap(
        find.byKey(const Key('backup_history_select_conflicts_button')),
      );
      await settle(tester);
      expect(find.text('删除已选 (2)'), findsOneWidget);
      await tester.tap(
        find.byKey(const Key('backup_history_batch_delete_button')),
      );
      await settle(tester);
      expect(
        find.byKey(const Key('backup_history_batch_delete_confirm_dialog')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('backup_history_confirm_batch_delete_button')),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);

      final remainingLocal = (await tester.runAsync(service.listLocalBackups))!;
      expect(remainingLocal, hasLength(3));
      expect(
        remainingLocal.any((e) => e.fileName.startsWith('conflict_')),
        isFalse,
      );
      // Deleting the local conflict archive cleared `lastConflictFileName`!
      final cursorAfterLocalClean = (await tester.runAsync(
        service.getSyncCursor,
      ))!;
      expect(cursorAfterLocalClean.lastConflictFileName, isNull);

      // Close mobile sheet (mobile bottom sheet has no × button)
      expect(
        find.byKey(const Key('backup_history_close_button')),
        findsNothing,
      );
      Navigator.of(
        tester.element(
          find.byKey(const Key('backup_history_management_dialog')),
        ),
      ).pop();
      await settle(tester);

      // 3. Switch to 1280x800 Desktop mode and batch-delete Cloud Backups via modal dialog
      tester.view.physicalSize = const Size(1280, 800);
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('desktop_fold_scope'),
          retry: (_, _) => null,
          overrides: [
            desktopModeOverrideProvider.overrideWithValue(true),
            databaseProvider.overrideWith((ref) async => db),
            reminderSchedulerProvider.overrideWithValue(scheduler),
            backupFileAccessProvider.overrideWithValue(fakeFileAccess),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => localDir,
            ),
            backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
              () async => attDir,
            ),
          ],
          child: const DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp(home: BackupPage()),
          ),
        ),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);

      final openCloudAllBtn = find.byKey(
        const Key('open_all_cloud_backups_button'),
      );
      await tester.ensureVisible(openCloudAllBtn);
      await settle(tester);
      await tester.tap(openCloudAllBtn);
      await settle(tester);
      expect(
        find.byKey(const Key('backup_history_management_dialog')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const Key('backup_history_select_conflicts_button')),
      );
      await settle(tester);
      await tester.tap(
        find.byKey(const Key('backup_history_batch_delete_button')),
      );
      await settle(tester);
      await tester.tap(
        find.byKey(const Key('backup_history_confirm_batch_delete_button')),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(server.files, hasLength(3));
      expect(server.files.keys.any((k) => k.contains('conflict_')), isFalse);

      await tester.tap(find.byKey(const Key('backup_history_close_button')));
      await settle(tester);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'External backup directory banner, first-tap bind UX (BackupPage + QuickSheet + MeQuickCard), needsRebind recovery, and responsive viewports have zero layout errors',
    (tester) async {
      HttpOverrides.global = null;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(360, 640);

      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      final scheduler = InMemoryReminderScheduler();
      final tempRoot = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('tally_widget_ext_dir_'),
      ))!;
      final extDir1 = Directory(p.join(tempRoot.path, 'ext_1'));
      final extDir2 = Directory(p.join(tempRoot.path, 'ext_2'));
      final supportRoot = Directory(p.join(tempRoot.path, 'headless_support'));
      final attDir = Directory(p.join(tempRoot.path, 'att'));
      TallyBackupService.setHeadlessSupportRootForTest(supportRoot);
      await tester.runAsync(() async {
        await extDir1.create(recursive: true);
        await extDir2.create(recursive: true);
        await supportRoot.create(recursive: true);
      });

      addTearDown(() async {
        TallyBackupService.setHeadlessSupportRootForTest(null);
        await tester.pumpWidget(const SizedBox());
        await scheduler.dispose();
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      });

      var cancelPicker = true;
      var activeExtDir = extDir1;
      String? openedDirLocator;

      final fakeFileAccess = FileAccess(
        onPickBackupDirectory: (_) async {
          if (cancelPicker) {
            throw const Failure(FailureCode.cancelled, '已取消选择备份目录');
          }
          return ExternalBackupDirBinding(
            mode: ExternalBackupDirMode.path,
            locator: activeExtDir.path,
            displayPath: '内部存储/Download/TallyBackups',
            boundAtMs: 1764000000000,
          );
        },
        onOpenBackupDirectory: (binding) async {
          openedDirLocator = binding.locator;
        },
      );

      // Note: Do NOT override backupLocalDirectoryOverrideProvider so
      // `!service.hasCustomLocalDirOverride` exercises real first-tap bind UX!
      Widget buildResponsiveBackupPage({
        required Size size,
        required bool isDesktop,
        double textScale = 1.0,
      }) {
        return ProviderScope(
          key: ValueKey<String>(
            'ext_scope_${size.width}x${size.height}_$isDesktop',
          ),
          retry: (_, _) => null,
          overrides: [
            desktopModeOverrideProvider.overrideWithValue(isDesktop),
            databaseProvider.overrideWith((ref) async => db),
            reminderSchedulerProvider.overrideWithValue(scheduler),
            backupFileAccessProvider.overrideWithValue(fakeFileAccess),
            backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
              () async => attDir,
            ),
          ],
          child: DesktopAdaptiveScope(
            isDesktop: isDesktop,
            child: MediaQuery(
              data: MediaQueryData(
                size: size,
                textScaler: TextScaler.linear(textScale),
              ),
              child: const MaterialApp(home: BackupPage()),
            ),
          ),
        );
      }

      // 1. Mobile 360x640 @ 1.2x text scale: unbound state + first-tap cancel -> clean no-op
      await tester.pumpWidget(
        buildResponsiveBackupPage(
          size: const Size(360, 640),
          isDesktop: false,
          textScale: 1.2,
        ),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('external_backup_dir_banner')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('bind_external_backup_dir_button')),
        findsOneWidget,
      );

      final createBtn = find.byKey(const Key('local_backup_create_button'));
      await tester.ensureVisible(createBtn);
      await settle(tester);
      await tester.tap(createBtn);
      await settle(tester);
      expect(tester.takeException(), isNull);
      // Cancelled picker: no error SnackBar and still unbound with 0 backups!
      expect(find.textContaining('取消'), findsNothing);
      expect(
        find.byKey(const Key('bind_external_backup_dir_button')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('local_backups_empty')), findsOneWidget);

      // 2. Confirming directory picker on first tap of `local_backup_create_button`
      // binds external folder AND immediately writes .tally into extDir1!
      cancelPicker = false;
      await tester.tap(createBtn);
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('外部安全目录：内部存储/Download/TallyBackups'), findsOneWidget);
      expect(find.textContaining('卸载 App 不丢失'), findsNothing);
      expect(
        find.byKey(const Key('change_external_backup_dir_button')),
        findsOneWidget,
      );
      final ext1Files = await tester.runAsync(
        () => extDir1.list().where((e) => e.path.endsWith('.tally')).length,
      );
      expect(ext1Files, 1);

      // 3. Enable startup/focus auto-backup via strategy sheet switch, unplug/delete extDir1,
      // and resume app -> auto-backup falls back to sandbox & sets needsRebind = true!
      final openStrategyBtn = find.byKey(
        const Key('backup_open_strategy_sheet_button'),
      );
      await tester.ensureVisible(openStrategyBtn);
      await settle(tester);
      await tester.tap(openStrategyBtn);
      await settle(tester);
      final startupSwitch = find.byKey(
        const Key('local_backup_trigger_startup'),
      );
      await tester.ensureVisible(startupSwitch);
      await settle(tester);
      await tester.tap(startupSwitch);
      await settle(tester);
      Navigator.of(
        tester.element(find.byKey(const Key('backup_strategy_sheet'))),
      ).pop();
      await settle(tester);

      await tester.runAsync(() async {
        await extDir1.delete(recursive: true);
        await db
            .into(db.notes)
            .insert(
              NotesCompanion.insert(
                title: const Value('沙盒回退便签'),
                content: '拔出存储后自动保护',
                createTime: 9000,
                updateTime: 9000,
              ),
            );
      });
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('rebind_external_backup_dir_button')),
        findsOneWidget,
      );

      // Rebind to extDir2 -> migrates sandbox fallback backup into extDir2 & clears error!
      activeExtDir = extDir2;
      final rebindBtn = find.byKey(
        const Key('rebind_external_backup_dir_button'),
      );
      await tester.ensureVisible(rebindBtn);
      await settle(tester);
      await tester.tap(rebindBtn);
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('rebind_external_backup_dir_button')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('change_external_backup_dir_button')),
        findsOneWidget,
      );
      final ext2Files = await tester.runAsync(
        () => extDir2.list().where((e) => e.path.endsWith('.tally')).length,
      );
      expect(ext2Files, greaterThanOrEqualTo(1));

      // 4. Verify all 4 desktop probe viewports (`1280x800`, `1080x700`, `900x700`, `520x600`)
      // render cleanly with zero RenderFlex overflows and `open_external_backup_dir_button` works!
      for (final desktopSize in const <Size>[
        Size(1280, 800),
        Size(1080, 700),
        Size(900, 700),
        Size(520, 600),
      ]) {
        tester.view.physicalSize = desktopSize;
        await tester.pumpWidget(
          buildResponsiveBackupPage(size: desktopSize, isDesktop: true),
        );
        await settle(tester);
        expect(
          tester.takeException(),
          isNull,
          reason: 'Expected zero layout exceptions at $desktopSize',
        );
        expect(
          find.byKey(const Key('open_external_backup_dir_button')),
          findsOneWidget,
        );
      }

      final openDirBtn = find.byKey(
        const Key('open_external_backup_dir_button'),
      );
      await tester.ensureVisible(openDirBtn);
      await settle(tester);
      await tester.tap(openDirBtn);
      await settle(tester);
      expect(openedDirLocator, extDir2.path);

      // 5. Verify QuickSheet (`quick_sheet_local_backup_button`) and `MobileMeSyncQuickCard`
      // (`me-mobile-sync-quick-action`) first-tap UX when unbound!
      final supportRootQuick = Directory(
        p.join(tempRoot.path, 'headless_support_quick'),
      );
      final extQuickDir = Directory(p.join(tempRoot.path, 'ext_quick'));
      late final AppDatabase dbQuick;
      await tester.runAsync(() async {
        await supportRootQuick.create(recursive: true);
        await extQuickDir.create(recursive: true);
        dbQuick = AppDatabase(NativeDatabase.memory());
      });
      TallyBackupService.setHeadlessSupportRootForTest(supportRootQuick);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(dbQuick.close);
      });
      activeExtDir = extQuickDir;

      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('quick_sheet_ext_scope'),
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => dbQuick),
            reminderSchedulerProvider.overrideWithValue(scheduler),
            backupFileAccessProvider.overrideWithValue(fakeFileAccess),
            backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
              () async => attDir,
            ),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Column(
                  children: [
                    MobileMeSyncQuickCard(cardColor: Colors.grey.shade100),
                    ElevatedButton(
                      key: const Key('open_quick_sheet_trigger'),
                      onPressed: () => showMobileSyncBackupQuickSheet(ctx),
                      child: const Text('打开面板'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);

      // Open QuickSheet -> first tap with cancelPicker = true stops cleanly without closing/error
      cancelPicker = true;
      await tester.tap(find.byKey(const Key('open_quick_sheet_trigger')));
      await settle(tester);
      await tester.tap(
        find.byKey(const Key('quick_sheet_local_backup_button')),
      );
      await settle(tester);
      expect(
        find.byKey(const Key('mobile_sync_backup_quick_sheet')),
        findsOneWidget,
      );

      // Confirm picker in QuickSheet -> binds extQuickDir and writes 1st .tally!
      cancelPicker = false;
      await tester.tap(
        find.byKey(const Key('quick_sheet_local_backup_button')),
      );
      await settle(tester);
      final quickFilesAfterSheet = await tester.runAsync(
        () => extQuickDir.list().where((e) => e.path.endsWith('.tally')).length,
      );
      expect(quickFilesAfterSheet, 1);

      // Tap `MobileMeSyncQuickCard` (`me-mobile-sync-quick-action`) -> writes 2nd .tally directly!
      await tester.tap(find.byKey(const Key('me-mobile-sync-quick-action')));
      await settle(tester);
      final quickFilesAfterCard = await tester.runAsync(
        () => extQuickDir.list().where((e) => e.path.endsWith('.tally')).length,
      );
      expect(quickFilesAfterCard, 2);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'Standalone WebDavConfigPage and S3ConfigPage routes render cleanly on mobile and desktop with TallySwitchRow',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      tester.view.devicePixelRatio = 1.0;

      for (final isDesktop in <bool>[false, true]) {
        final size = isDesktop ? const Size(1280, 800) : const Size(360, 640);
        tester.view.physicalSize = size;

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              desktopModeOverrideProvider.overrideWithValue(isDesktop),
            ],
            child: DesktopAdaptiveScope(
              isDesktop: isDesktop,
              child: const MaterialApp(
                home: WebDavConfigPage(
                  initialConfig: WebDavConfig(
                    serverUrl: 'https://dav.example.com/dav',
                    username: 'alice',
                    password: 'secret',
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('webdav_config_page')), findsOneWidget);
        expect(
          find.byKey(const Key('webdav_clear_config_button')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('webdav_test_connection_button')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('webdav_save_config_button')),
          findsOneWidget,
        );

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              desktopModeOverrideProvider.overrideWithValue(isDesktop),
            ],
            child: DesktopAdaptiveScope(
              isDesktop: isDesktop,
              child: const MaterialApp(home: S3ConfigPage()),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('s3_config_page')), findsOneWidget);
        expect(find.byType(SwitchListTile), findsNothing);
        expect(find.byKey(const Key('s3_path_style_switch')), findsOneWidget);
        expect(
          find.text('支持 R2 / AWS S3 / 阿里云 OSS / MinIO 端点地址'),
          findsNothing,
        );
      }

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'BackupEncryptionSubPage lifecycle, 口令加密 status pill, 已加密 badge, local/import/WebDAV single-GET passphrase retry restore, reset & disable',
    (tester) async {
      HttpOverrides.global = null;
      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      final scheduler = InMemoryReminderScheduler();
      final tempRoot = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('tally_widget_enc_flow_'),
      ))!;
      final server = (await tester.runAsync(_WidgetTestWebDavServer.start))!;

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await scheduler.dispose();
        await tester.runAsync(server.close);
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      });

      final localDir = Directory(p.join(tempRoot.path, 'local'));
      final attDir = Directory(p.join(tempRoot.path, 'att'));

      await tester.runAsync(() async {
        await db
            .into(db.notes)
            .insert(
              NotesCompanion.insert(
                title: const Value('口令加密便签'),
                content: '受保护的核心账本数据',
                createTime: 5000,
                updateTime: 5000,
              ),
            );
        final svc = TallyBackupService(
          db,
          reminderService: ReminderService(db, scheduler: scheduler),
          localBackupsDirectoryProvider: () async => localDir,
          attachmentsDirectoryProvider: () async => attDir,
        );
        await svc.saveWebDavConfig(
          WebDavConfig(
            serverUrl: server.baseUrl,
            username: 'dav_user',
            password: 'dav_password',
            remoteDirectory: '/TallyEnc',
            keepCount: 20,
          ),
        );
        await svc.setCloudBackend(CloudBackendType.webdav);
        server.collections.add('/dav/TallyEnc');
      });

      Uint8List? exportedBytes;
      Uint8List? pickedImportBytes;
      final fakeFileAccess = FileAccess(
        onSaveBytes: (_, bytes, _) async {
          exportedBytes = Uint8List.fromList(bytes);
        },
        onPickBytes: (_) async =>
            SelectedBytes('external_encrypted.tally', pickedImportBytes!),
      );

      await tester.pumpWidget(
        buildApp(
          db: db,
          localDir: localDir,
          attDir: attDir,
          fileAccess: fakeFileAccess,
          scheduler: scheduler,
        ),
      );
      await settle(tester);

      // 1. Default unencrypted state: no `口令加密` pill on backup_status_strip
      expect(
        find.byKey(const Key('backup_encryption_status_pill')),
        findsNothing,
      );

      // Open strategy sheet -> Section 1 has `backup_encryption_selector` (`已关闭`)
      await tester.tap(
        find.byKey(const Key('backup_open_strategy_sheet_button')),
      );
      await settle(tester);
      expect(find.byKey(const Key('backup_strategy_sheet')), findsOneWidget);
      expect(
        find.byKey(const Key('backup_encryption_selector')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('backup_encryption_selector')),
          matching: find.text('已关闭'),
        ),
        findsOneWidget,
      );

      // Push inline BackupEncryptionSubPage (zero stacked modals!)
      await tester.tap(find.byKey(const Key('backup_encryption_selector')));
      await settle(tester);
      expect(
        find.byKey(const Key('backup_encryption_form_subpage')),
        findsOneWidget,
      );
      expect(
        find.byType(Dialog).evaluate().length +
            find.byType(BottomSheet).evaluate().length,
        1,
      );

      // Save button is disabled before acknowledging local-only risk checkbox
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('backup_encryption_save_button')),
            )
            .onPressed,
        isNull,
      );

      await tester.tap(find.byKey(const Key('backup_encryption_ack_row')));
      await settle(tester);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('backup_encryption_save_button')),
            )
            .onPressed,
        isNotNull,
      );

      // Validation checks: < 6 chars, leading/trailing spaces, mismatch
      await tester.enterText(
        find.byKey(const Key('backup_passphrase_input')),
        '12345',
      );
      await tester.enterText(
        find.byKey(const Key('backup_passphrase_confirm_input')),
        '12345',
      );
      await tester.tap(find.byKey(const Key('backup_encryption_save_button')));
      await settle(tester);
      expect(find.text('口令长度需不少于 6 位'), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('backup_passphrase_input')),
        ' MySecret99! ',
      );
      await tester.enterText(
        find.byKey(const Key('backup_passphrase_confirm_input')),
        ' MySecret99! ',
      );
      await tester.tap(find.byKey(const Key('backup_encryption_save_button')));
      await settle(tester);
      expect(find.text('口令首尾请勿包含空格'), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('backup_passphrase_input')),
        'MySecret99!',
      );
      await tester.enterText(
        find.byKey(const Key('backup_passphrase_confirm_input')),
        'MySecret88!',
      );
      await tester.tap(find.byKey(const Key('backup_encryption_save_button')));
      await settle(tester);
      expect(find.text('两次输入的口令不一致'), findsOneWidget);

      // Valid matching passphrase -> saves & pops back to strategy root
      await tester.enterText(
        find.byKey(const Key('backup_passphrase_confirm_input')),
        'MySecret99!',
      );
      await tester.tap(find.byKey(const Key('backup_encryption_save_button')));
      await settle(tester);
      expect(
        find.byKey(const Key('backup_encryption_form_subpage')),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('backup_encryption_selector')),
          matching: find.text('已开启'),
        ),
        findsOneWidget,
      );

      // Re-enter BackupEncryptionSubPage -> summary state NEVER echoes passphrase!
      await tester.tap(find.byKey(const Key('backup_encryption_selector')));
      await settle(tester);
      expect(
        find.byKey(const Key('backup_encryption_summary_subpage')),
        findsOneWidget,
      );
      expect(find.textContaining('MySecret99!'), findsNothing);
      await tester.tap(find.byKey(kTallyInlineBackButtonKey));
      await settle(tester);

      // Close strategy sheet -> `口令加密` pill appears on backup_status_strip
      Navigator.of(
        tester.element(find.byKey(const Key('backup_strategy_sheet'))),
      ).pop();
      await settle(tester);
      expect(
        find.byKey(const Key('backup_encryption_status_pill')),
        findsOneWidget,
      );
      expect(find.text('口令加密'), findsOneWidget);

      // 2. Create local backup, export file, and upload WebDAV cloud backup -> all encrypted!
      final createLocalBtn = find.byKey(
        const Key('local_backup_create_button'),
      );
      await tester.ensureVisible(createLocalBtn);
      await settle(tester);
      await tester.tap(createLocalBtn);
      await settle(tester);
      expect(find.byType(EncryptedBackupBadge), findsOneWidget);
      expect(find.text('已加密'), findsOneWidget);

      final exportBtn = find.byKey(const Key('local_backup_export_button'));
      await tester.ensureVisible(exportBtn);
      await settle(tester);
      await tester.tap(exportBtn);
      await settle(tester);
      expect(exportedBytes, isNotNull);
      expect(isEncryptedTallyBytes(exportedBytes!), isTrue);
      pickedImportBytes = exportedBytes;

      final webdavUploadBtn = find.byKey(const Key('webdav_backup_now_button'));
      await tester.ensureVisible(webdavUploadBtn);
      await settle(tester);
      await tester.tap(webdavUploadBtn);
      await settle(tester);
      expect(server.files, hasLength(1));
      final remotePath = server.files.keys.single;
      final remoteFileName = p.posix.basename(remotePath);
      expect(isEncryptedTallyBytes(server.files[remotePath]!), isTrue);

      // 3. Reset passphrase directly without asking for old passphrase -> 'NewPass2027#'
      await tester.ensureVisible(
        find.byKey(const Key('backup_open_strategy_sheet_button')),
      );
      await settle(tester);
      await tester.tap(
        find.byKey(const Key('backup_open_strategy_sheet_button')),
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('backup_encryption_selector')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('backup_encryption_reset_row')));
      await settle(tester);
      expect(find.text('新备份口令'), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('backup_passphrase_input')),
        'NewPass2027#',
      );
      await tester.enterText(
        find.byKey(const Key('backup_passphrase_confirm_input')),
        'NewPass2027#',
      );
      await tester.tap(find.byKey(const Key('backup_encryption_ack_row')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('backup_encryption_save_button')));
      await settle(tester);
      Navigator.of(
        tester.element(find.byKey(const Key('backup_strategy_sheet'))),
      ).pop();
      await settle(tester);

      // 4. Wipe DB notes -> restore local encrypted item (created with 'MySecret99!'):
      // Entering new passphrase fails inline while keeping sheet open; original passphrase succeeds!
      await tester.runAsync(() => db.delete(db.notes).go());
      expect(await tester.runAsync(() => db.select(db.notes).get()), isEmpty);

      final localRestoreBtn = find.widgetWithText(TextButton, '恢复').first;
      await tester.ensureVisible(localRestoreBtn);
      await settle(tester);
      await tester.tap(localRestoreBtn);
      await settle(tester);

      expect(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        findsOneWidget,
      );
      expect(find.text('解锁并恢复备份'), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('restore_passphrase_input')),
        'NewPass2027#',
      );
      await tester.tap(
        find.byKey(const Key('restore_passphrase_submit_button')),
      );
      await settle(tester);
      // Sheet stays open with exact inline error and DB remains untouched
      expect(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        findsOneWidget,
      );
      expect(find.text('口令不正确，请检查后重试'), findsOneWidget);
      expect(await tester.runAsync(() => db.select(db.notes).get()), isEmpty);

      await tester.enterText(
        find.byKey(const Key('restore_passphrase_input')),
        'MySecret99!',
      );
      await tester.tap(
        find.byKey(const Key('restore_passphrase_submit_button')),
      );
      await settle(tester);
      while (db.isBackupOrExternalWriteInFlight) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      await settle(tester);
      expect(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        findsNothing,
      );
      final afterLocalRestore = await tester.runAsync(
        () => db.select(db.notes).get(),
      );
      expect(afterLocalRestore, hasLength(1));
      expect(afterLocalRestore!.single.content, '受保护的核心账本数据');

      // 5. External file import (`导入恢复`) with encrypted `.tally`
      await tester.runAsync(() => db.delete(db.notes).go());
      final importBtn = find.byKey(const Key('local_backup_import_button'));
      await tester.ensureVisible(importBtn);
      await settle(tester);
      await tester.tap(importBtn);
      await settle(tester);
      expect(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const Key('restore_passphrase_input')),
        'MySecret99!',
      );
      await tester.tap(
        find.byKey(const Key('restore_passphrase_submit_button')),
      );
      await settle(tester);
      expect(
        await tester.runAsync(() => db.select(db.notes).get()),
        hasLength(1),
      );

      // 6. WebDAV cloud encrypted restore: wrong passphrase -> inline retry -> right passphrase
      // MUST perform strictly ONE HTTP GET download!
      await tester.runAsync(() => db.delete(db.notes).go());
      server.getCountsByPath.clear();

      final cloudRestoreBtn = find.byKey(Key('webdav_restore_$remoteFileName'));
      await tester.ensureVisible(cloudRestoreBtn);
      await settle(tester);
      await tester.tap(cloudRestoreBtn);
      await settle(tester);
      expect(find.text('确认从 WebDAV 恢复？'), findsOneWidget);
      await tester.tap(find.text('确认恢复'));
      await settle(tester);

      expect(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        findsOneWidget,
      );
      expect(server.getCountsByPath[remotePath], 1);

      // Wrong attempt 1 -> zero extra HTTP GET!
      await tester.enterText(
        find.byKey(const Key('restore_passphrase_input')),
        'wrong-pass-attempt',
      );
      await tester.tap(
        find.byKey(const Key('restore_passphrase_submit_button')),
      );
      await settle(tester);
      expect(find.text('口令不正确，请检查后重试'), findsOneWidget);
      expect(server.getCountsByPath[remotePath], 1);

      // Correct attempt 2 -> restores without re-downloading!
      await tester.enterText(
        find.byKey(const Key('restore_passphrase_input')),
        'MySecret99!',
      );
      await tester.tap(
        find.byKey(const Key('restore_passphrase_submit_button')),
      );
      await settle(tester);
      expect(server.getCountsByPath[remotePath], 1);
      expect(
        await tester.runAsync(() => db.select(db.notes).get()),
        hasLength(1),
      );

      // 7. Confirmed disable removes status pill while keeping old encrypted archive restorable
      await tester.ensureVisible(
        find.byKey(const Key('backup_open_strategy_sheet_button')),
      );
      await settle(tester);
      await tester.tap(
        find.byKey(const Key('backup_open_strategy_sheet_button')),
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('backup_encryption_selector')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('backup_encryption_disable_row')));
      await settle(tester);
      expect(find.text('关闭备份口令加密？'), findsOneWidget);
      await tester.tap(find.text('确认关闭'));
      await settle(tester);
      Navigator.of(
        tester.element(find.byKey(const Key('backup_strategy_sheet'))),
      ).pop();
      await settle(tester);
      expect(
        find.byKey(const Key('backup_encryption_status_pill')),
        findsNothing,
      );
      // Both the local encrypted backup AND the WebDAV cloud encrypted backup retain their 已加密 badge!
      expect(find.byType(EncryptedBackupBadge), findsNWidgets(2));

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'BackupEncryptionSubPage and EncryptedBackupPassphraseSheet have zero overflow, zero Divider, and proper mobile/desktop chrome across 360x640 @ 1.2x/1.35x and 1280x800 / 420x600',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      tester.view.devicePixelRatio = 1.0;

      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      final scheduler = InMemoryReminderScheduler();
      final tempRoot = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('tally_widget_enc_geom_'),
      ))!;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await scheduler.dispose();
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      });

      final localDir = Directory(p.join(tempRoot.path, 'local'));
      final attDir = Directory(p.join(tempRoot.path, 'att'));
      await tester.runAsync(() async {
        final svc = TallyBackupService(
          db,
          reminderService: ReminderService(db, scheduler: scheduler),
          localBackupsDirectoryProvider: () async => localDir,
          attachmentsDirectoryProvider: () async => attDir,
        );
        await svc.enableOrUpdateBackupEncryption('GeomSecret2026!');
        await svc.createLocalBackup(
          customFileName: 'backup_20261210_180000.tally',
        );
      });

      final probes = <({Size size, bool isDesktop, double scale})>[
        (size: const Size(360, 640), isDesktop: false, scale: 1.2),
        (size: const Size(360, 640), isDesktop: false, scale: 1.35),
        (size: const Size(1280, 800), isDesktop: true, scale: 1.0),
        (size: const Size(420, 600), isDesktop: true, scale: 1.0),
      ];

      for (final probe in probes) {
        tester.view.physicalSize = probe.size;
        await tester.pumpWidget(
          ProviderScope(
            key: ValueKey<String>(
              'enc_geom_${probe.size.width}x${probe.size.height}_${probe.scale}_${probe.isDesktop}',
            ),
            retry: (_, _) => null,
            overrides: [
              desktopModeOverrideProvider.overrideWithValue(probe.isDesktop),
              databaseProvider.overrideWith((ref) async => db),
              reminderSchedulerProvider.overrideWithValue(scheduler),
              backupFileAccessProvider.overrideWithValue(const FileAccess()),
              backupLocalDirectoryOverrideProvider.overrideWithValue(
                () async => localDir,
              ),
              backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
                () async => attDir,
              ),
            ],
            child: DesktopAdaptiveScope(
              isDesktop: probe.isDesktop,
              child: MediaQuery(
                data: MediaQueryData(
                  size: probe.size,
                  textScaler: TextScaler.linear(probe.scale),
                ),
                child: const MaterialApp(home: BackupPage()),
              ),
            ),
          ),
        );
        await settle(tester);
        expect(tester.takeException(), isNull, reason: 'BackupPage @ $probe');
        expect(find.byType(Divider), findsNothing);

        // 1. Open strategy sheet -> BackupEncryptionSubPage (summary + reset form)
        await tester.tap(
          find.byKey(const Key('backup_open_strategy_sheet_button')),
        );
        await settle(tester);
        expect(
          tester.takeException(),
          isNull,
          reason: 'Strategy root @ $probe',
        );
        await tester.tap(find.byKey(const Key('backup_encryption_selector')));
        await settle(tester);
        expect(
          tester.takeException(),
          isNull,
          reason: 'Encryption summary @ $probe',
        );
        expect(find.byType(Divider), findsNothing);

        await tester.tap(find.byKey(const Key('backup_encryption_reset_row')));
        await settle(tester);
        expect(
          tester.takeException(),
          isNull,
          reason: 'Encryption reset form @ $probe',
        );
        expect(find.byType(Divider), findsNothing);
        Navigator.of(
          tester.element(find.byKey(const Key('backup_strategy_sheet'))),
        ).pop();
        await settle(tester);

        // 2. Open EncryptedBackupPassphraseSheet via local encrypted restore button
        final restoreBtn = find.widgetWithText(TextButton, '恢复').first;
        await tester.ensureVisible(restoreBtn);
        await settle(tester);
        await tester.tap(restoreBtn);
        await settle(tester);
        expect(
          tester.takeException(),
          isNull,
          reason: 'Passphrase sheet @ $probe',
        );
        expect(
          find.byKey(const Key('encrypted_backup_passphrase_sheet')),
          findsOneWidget,
        );
        expect(find.byType(Divider), findsNothing);

        if (probe.isDesktop) {
          expect(find.byType(CloseButton), findsOneWidget);
        } else {
          expect(find.byType(CloseButton), findsNothing);
        }

        await tester.tap(
          find.byKey(const Key('restore_passphrase_cancel_button')),
        );
        await settle(tester);
      }

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'blocks mobile swipe-down dismissal while 校验中…, handles SAF encrypted restore with concurrent mid-sheet DB write archiving conflict_*.tally, BackupHistoryManagementDialog restore, and corrupt TALLYENC headers without stuck busy state',
    (tester) async {
      HttpOverrides.global = null;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;

      // 1. Mobile swipe-down dismissal lock while `_verifying == true` ('校验中…')
      final verifyCompleter = Completer<Uint8List>();
      Uint8List? unlockOutcome = Uint8List(0);
      var unlockCompleted = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Column(
                children: [
                  FilledButton(
                    key: const Key('open_unlock_sheet_probe'),
                    onPressed: () async {
                      unlockOutcome = await showEncryptedBackupPassphraseSheet(
                        ctx,
                        fileName: 'backup_20261210_200000.tally',
                        onDecryptAndVerify: (_) => verifyCompleter.future,
                      );
                      unlockCompleted = true;
                    },
                    child: const Text('打开解锁'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      // Verify idle downward fling dismisses cleanly when NOT verifying
      await tester.tap(find.byKey(const Key('open_unlock_sheet_probe')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        findsOneWidget,
      );
      await tester.fling(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        const Offset(0, 320),
        1200,
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        findsNothing,
      );
      expect(unlockCompleted, isTrue);
      expect(unlockOutcome, isNull);

      // Re-open, trigger verification ('校验中…'), and attempt downward fling + popRoute -> MUST STAY OPEN!
      unlockCompleted = false;
      await tester.tap(find.byKey(const Key('open_unlock_sheet_probe')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('restore_passphrase_input')),
        'ValidPass123',
      );
      await tester.tap(
        find.byKey(const Key('restore_passphrase_submit_button')),
      );
      await tester.pump();
      expect(find.text('校验中…'), findsOneWidget);

      await tester.fling(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        const Offset(0, 360),
        1500,
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        findsOneWidget,
      );
      expect(unlockCompleted, isFalse);

      verifyCompleter.complete(Uint8List.fromList(const <int>[1, 2, 3, 4]));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        findsNothing,
      );
      expect(unlockCompleted, isTrue);
      expect(
        unlockOutcome,
        equals(Uint8List.fromList(const <int>[1, 2, 3, 4])),
      );

      // 2. SAF (`androidSafTree`) encrypted backup + concurrent mid-sheet DB write + BackupHistoryManagementDialog + corrupt header guards
      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      final scheduler = InMemoryReminderScheduler();
      final tempRoot = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('tally_widget_enc_saf_adv_'),
      ))!;
      final server = (await tester.runAsync(_WidgetTestWebDavServer.start))!;

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await scheduler.dispose();
        await tester.runAsync(server.close);
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      });

      final localDir = Directory(p.join(tempRoot.path, 'sandbox'));
      final attDir = Directory(p.join(tempRoot.path, 'att'));
      final safFiles = <String, Uint8List>{};
      Uint8List pickedCorruptBytes = Uint8List(0);

      final safFileAccess = FileAccess(
        onPickBytes: (_) async =>
            SelectedBytes('corrupt_external.tally', pickedCorruptBytes),
        onPickBackupDirectory: (_) async => const ExternalBackupDirBinding(
          mode: ExternalBackupDirMode.androidSafTree,
          locator: 'content://com.android.externalstorage/tree/primary:SafBk',
          displayPath: '内部存储/SafBk',
          boundAtMs: 1797000000000,
        ),
        onCheckDirectoryAccessible: (_) async => true,
        onListDirectoryFiles: (_) async => <ExternalBackupFileEntry>[
          for (final e in safFiles.entries)
            ExternalBackupFileEntry(
              fileName: e.key,
              sizeBytes: e.value.length,
              modifiedAtMs: 1797000000000,
            ),
        ],
        onWriteDirectoryFile: (_, name, bytes) async {
          safFiles[name] = Uint8List.fromList(bytes);
        },
        onReadDirectoryFile: (_, name) async =>
            Uint8List.fromList(safFiles[name]!),
        onDeleteDirectoryFile: (_, name) async {
          safFiles.remove(name);
        },
      );

      const safPass = 'SafSecret-2026!';
      await tester.runAsync(() async {
        await db
            .into(db.notes)
            .insert(
              NotesCompanion.insert(
                id: const Value(10),
                title: const Value('SAF 原始加密便签'),
                content: 'SAF 归档快照内容',
                createTime: 1000,
                updateTime: 1000,
              ),
            );
        final svc = TallyBackupService(
          db,
          reminderService: ReminderService(db, scheduler: scheduler),
          localBackupsDirectoryProvider: () async => localDir,
          attachmentsDirectoryProvider: () async => attDir,
          fileAccess: safFileAccess,
        );
        await svc.saveWebDavConfig(
          WebDavConfig(
            serverUrl: server.baseUrl,
            username: 'dav_user',
            password: 'dav_password',
            remoteDirectory: '/AdvEnc',
          ),
        );
        await svc.setCloudBackend(CloudBackendType.webdav);
        server.collections.add('/dav/AdvEnc');
        await svc.enableOrUpdateBackupEncryption(safPass);
        await svc.bindExternalBackupDirectory();
        await svc.createLocalBackup(
          customFileName: 'backup_20261210_190000.tally',
        );
      });

      await tester.pumpWidget(
        buildApp(
          db: db,
          localDir: localDir,
          attDir: attDir,
          fileAccess: safFileAccess,
          scheduler: scheduler,
        ),
      );
      await settle(tester);

      // SAF item renders `已加密` badge in BackupPage inline list!
      expect(find.byType(EncryptedBackupBadge), findsOneWidget);

      // Open unlock sheet for SAF encrypted backup, then perform a CONCURRENT DB write while sheet is open!
      final safRestoreBtn = find.byKey(
        const Key('local_restore_backup_20261210_190000.tally'),
      );
      await tester.ensureVisible(safRestoreBtn);
      await settle(tester);
      await tester.tap(safRestoreBtn);
      await settle(tester);
      expect(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        findsOneWidget,
      );

      await tester.runAsync(() async {
        await db
            .into(db.notes)
            .insert(
              NotesCompanion.insert(
                id: const Value(777),
                title: const Value('弹窗打开期间并发写入'),
                content: '必须被自动归档至免密 conflict_*.tally 保护包',
                createTime: 9000,
                updateTime: 9000,
              ),
            );
      });

      await tester.enterText(
        find.byKey(const Key('restore_passphrase_input')),
        safPass,
      );
      await tester.tap(
        find.byKey(const Key('restore_passphrase_submit_button')),
      );
      await settle(tester);
      while (db.isBackupOrExternalWriteInFlight) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      await settle(tester);
      expect(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        findsNothing,
      );

      // Concurrent delta was preserved in an UNENCRYPTED conflict_*.tally inside SAF directory, and DB restored cleanly!
      final conflictNames = safFiles.keys
          .where((k) => k.startsWith('conflict_'))
          .toList();
      expect(conflictNames, hasLength(1));
      expect(isEncryptedTallyBytes(safFiles[conflictNames.single]!), isFalse);
      final notesAfterConcurrentRestore = await tester.runAsync(
        () => db.select(db.notes).get(),
      );
      expect(notesAfterConcurrentRestore!.map((n) => n.id), equals(<int>[10]));

      // 3. BackupHistoryManagementDialog (`查看全部 / 批量管理`) restores encrypted SAF archive smoothly
      await tester.runAsync(() => db.delete(db.notes).go());
      final viewAllLocalBtn = find.byKey(
        const Key('open_all_local_backups_button'),
      );
      await tester.ensureVisible(viewAllLocalBtn);
      await settle(tester);
      await tester.tap(viewAllLocalBtn);
      await settle(tester);
      expect(
        find.byKey(const Key('backup_history_management_dialog')),
        findsOneWidget,
      );
      expect(find.byType(ConflictBackupBadge), findsWidgets);
      expect(find.byType(EncryptedBackupBadge), findsWidgets);

      await tester.tap(
        find.byKey(
          const Key('backup_history_restore_backup_20261210_190000.tally'),
        ),
      );
      await settle(tester);
      expect(
        find.byKey(const Key('encrypted_backup_passphrase_sheet')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const Key('restore_passphrase_input')),
        safPass,
      );
      await tester.tap(
        find.byKey(const Key('restore_passphrase_submit_button')),
      );
      await settle(tester);
      while (db.isBackupOrExternalWriteInFlight) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      await settle(tester);
      expect(
        find.byKey(const Key('backup_history_management_dialog')),
        findsNothing,
      );
      expect(
        await tester.runAsync(() => db.select(db.notes).get()),
        hasLength(1),
      );

      // 4. Corrupted / truncated / oversized / future-version TALLYENC headers via external import & cloud restore clean up busy state cleanly
      final corruptPayloads = <Uint8List>[
        // Truncated 12B "TALLYENC" header
        Uint8List.fromList(<int>[
          ...ascii.encode(tallyEncryptedMagic),
          0x01,
          0x00,
          0x00,
          0x00,
        ]),
        // Oversized header_length = 16385
        () {
          final b = Uint8List(64)
            ..setRange(0, 8, ascii.encode(tallyEncryptedMagic))
            ..[8] = 0x01;
          ByteData.sublistView(b, 12, 16).setUint32(0, 16385, Endian.big);
          return b;
        }(),
        // Future envelope_version = 2
        Uint8List(64)
          ..setRange(0, 8, ascii.encode(tallyEncryptedMagic))
          ..[8] = 0x02,
      ];

      final importBtn = find.byKey(const Key('local_backup_import_button'));
      await tester.ensureVisible(importBtn);
      await settle(tester);
      for (final badBytes in corruptPayloads) {
        pickedCorruptBytes = badBytes;
        await tester.tap(importBtn);
        await settle(tester);
        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const Key('encrypted_backup_passphrase_sheet')),
          findsNothing,
        );
        expect(find.byType(LinearProgressIndicator), findsNothing);
      }

      // Corrupted TALLYENC downloaded from WebDAV also cleans up progress indicator cleanly
      server.files['/dav/AdvEnc/backup_20261210_210000.tally'] =
          corruptPayloads[1];
      final refreshDavBtn = find.byKey(const Key('webdav_refresh_button'));
      if (refreshDavBtn.evaluate().isNotEmpty) {
        await tester.ensureVisible(refreshDavBtn);
        await settle(tester);
        await tester.tap(refreshDavBtn);
        await settle(tester);
      }
      final badCloudRestoreBtn = find.byKey(
        const Key('webdav_restore_backup_20261210_210000.tally'),
      );
      if (badCloudRestoreBtn.evaluate().isNotEmpty) {
        await tester.ensureVisible(badCloudRestoreBtn);
        await settle(tester);
        await tester.tap(badCloudRestoreBtn);
        await settle(tester);
        await tester.tap(find.text('确认恢复'));
        await settle(tester);
        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const Key('encrypted_backup_passphrase_sheet')),
          findsNothing,
        );
        expect(find.byType(LinearProgressIndicator), findsNothing);
      }

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );
}
