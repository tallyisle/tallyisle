import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/data/backup/s3_client.dart';
import 'package:tallyisle/data/backup/tally_backup_service.dart';
import 'package:tallyisle/data/backup/webdav_client.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/reminder/reminder_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/cloud_sync_rules.dart';
import 'package:tallyisle/domain/rules/receipt_diy_rules.dart';
import 'package:tallyisle/features/backup/backup_providers.dart';
import 'package:tallyisle/features/backup/mobile_sync_backup_quick_sheet.dart';
import 'package:tallyisle/features/common/catalog_icons.dart';
import 'package:tallyisle/features/common/desktop_modal_page.dart';
import 'package:tallyisle/features/csv_transfer/csv_export_page.dart';
import 'package:tallyisle/features/csv_transfer/csv_import_page.dart';
import 'package:tallyisle/features/csv_transfer/csv_transfer_providers.dart';
import 'package:tallyisle/features/csv_transfer/import_batches_page.dart';
import 'package:tallyisle/features/me/me_page.dart';
import 'package:tallyisle/platform/files.dart';
import 'package:tallyisle/platform/notifications.dart';

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
}

Future<void> _disposeApp(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await _settle(tester);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group(
    'docs/modules/cloud-sync-and-s3.md R5: Mobile Quick Sync Sheet target scoping & sync-in-progress lock',
    () {
      testWidgets(
        'scopes cursor to active targetFingerprint and blocks barrier/drag dismissal while syncing',
        (tester) async {
          final db = AppDatabase(NativeDatabase.memory());
          addTearDown(db.close);

          const davA = WebDavConfig(
            serverUrl: 'https://dav-a.example.com/dav',
            username: 'alice',
            password: 'pw',
            remoteDirectory: '/TallyIsle',
          );
          const s3New = S3Config(
            endpoint: 'https://s3.example.com',
            region: 'auto',
            bucket: 'new-bucket',
            accessKeyId: 'AKIA123',
            secretAccessKey: 'SECRET456',
            remotePrefix: 'TallyIsle',
          );
          final syncedOnDavACursor = LocalSyncCursor(
            lastSyncedRevision: 7,
            lastSyncedDataSha256: 'a' * 64,
            lastSyncedAtMs: DateTime(
              2026,
              11,
              18,
              9,
              30,
            ).millisecondsSinceEpoch,
            targetFingerprint: davA.targetFingerprint,
          );

          final inProgressCtrl = StreamController<bool>.broadcast();
          addTearDown(inProgressCtrl.close);

          // 1. Verify cursor.scopedToTarget prevents stale "已同步 r7" when switching to S3!
          await tester.pumpWidget(
            ProviderScope(
              retry: (_, _) => null,
              overrides: [
                databaseProvider.overrideWith((ref) async => db),
                webDavConfigProvider.overrideWith(
                  (ref) => Stream<WebDavConfig>.value(davA),
                ),
                s3ConfigProvider.overrideWith(
                  (ref) => Stream<S3Config>.value(s3New),
                ),
                cloudSyncSettingsProvider.overrideWith(
                  (ref) => Stream<CloudSyncSettings>.value(
                    const CloudSyncSettings(
                      backend: CloudBackendType.s3,
                      explicitBackend: true,
                      deviceId: 'dev-1',
                    ),
                  ),
                ),
                cloudSyncCursorProvider.overrideWith(
                  (ref) => Stream<LocalSyncCursor>.value(syncedOnDavACursor),
                ),
                cloudSyncInProgressProvider.overrideWith((ref) async* {
                  yield false;
                  yield* inProgressCtrl.stream;
                }),
              ],
              child: MaterialApp(
                home: Scaffold(
                  body: Consumer(
                    builder: (ctx, ref, _) {
                      ref.watch(databaseProvider);
                      return Column(
                        children: [
                          const MobileMeSyncQuickCard(cardColor: Colors.white),
                          FilledButton(
                            key: const Key('open_sheet_btn'),
                            onPressed: () =>
                                showMobileSyncBackupQuickSheet(ctx),
                            child: const Text('打开面板'),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ),
          );
          await _settle(tester);

          // S3 has a different targetFingerprint than davA -> never shows stale sync time or "已同步 r7"!
          expect(find.textContaining('已同步 r7'), findsNothing);
          expect(find.textContaining('已同步 · '), findsNothing);
          expect(find.text('S3 对象存储 已就绪 · 换设备前请先同步'), findsOneWidget);

          // 2. Broadcast syncInProgress = true -> MobileMeSyncQuickCard shows busy state
          inProgressCtrl.add(true);
          await _settle(tester);
          expect(
            find.byKey(const Key('me-mobile-sync-quick-status')),
            findsOneWidget,
          );
          expect(find.text('正在执行多端云同步…'), findsOneWidget);
          final cardActionBtn = tester.widget<FilledButton>(
            find.byKey(const Key('me-mobile-sync-quick-action')),
          );
          expect(cardActionBtn.onPressed, isNull);

          // 3. Open bottom sheet while syncing -> barrier tap & downward drag MUST NOT dismiss!
          await tester.tap(find.byKey(const Key('open_sheet_btn')));
          await _settle(tester);
          expect(
            find.byKey(const Key('mobile_sync_backup_quick_sheet')),
            findsOneWidget,
          );
          expect(find.text('建议单设备主力记账，换设备前先同步接力。'), findsNothing);
          expect(
            find.byKey(const Key('quick_sheet_busy_indicator')),
            findsOneWidget,
          );

          // Attempt barrier tap at top-left (10, 10) and downward fling on sheet:
          await tester.tapAt(const Offset(10, 10));
          await _settle(tester);
          expect(
            find.byKey(const Key('mobile_sync_backup_quick_sheet')),
            findsOneWidget,
          );

          await tester.fling(
            find.byKey(const Key('quick_sheet_status_text')),
            const Offset(0, 320),
            1200,
          );
          await _settle(tester);
          expect(
            find.byKey(const Key('mobile_sync_backup_quick_sheet')),
            findsOneWidget,
          );

          // 4. Finish sync -> barrier tap / downward fling now dismisses cleanly!
          inProgressCtrl.add(false);
          await _settle(tester);
          expect(
            find.byKey(const Key('quick_sheet_busy_indicator')),
            findsNothing,
          );
          await tester.tapAt(const Offset(10, 10));
          await _settle(tester);
          expect(
            find.byKey(const Key('mobile_sync_backup_quick_sheet')),
            findsNothing,
          );

          await _disposeApp(tester);
        },
      );
    },
  );

  group(
    'docs/modules/backup-webdav.md R1: Reset stale defaultAccountId on full-overwrite restore',
    () {
      test(
        'TallyBackupService clears stale defaultAccountId while preserving toolbar style preferences',
        () async {
          final tempDir = await Directory.systemTemp.createTemp('b08_tally_');
          final sourceDb = AppDatabase(NativeDatabase.memory());
          final targetDb = AppDatabase(NativeDatabase.memory());
          final srcScheduler = InMemoryReminderScheduler();
          final dstScheduler = InMemoryReminderScheduler();
          addTearDown(() async {
            await srcScheduler.dispose();
            await dstScheduler.dispose();
            await sourceDb.close();
            await targetDb.close();
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });

          await sourceDb.select(sourceDb.accountBooks).get();
          await targetDb.select(targetDb.accountBooks).get();

          final srcBackupSvc = TallyBackupService(
            sourceDb,
            reminderService: ReminderService(sourceDb, scheduler: srcScheduler),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempDir.path, 'src_bk')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempDir.path, 'src_att')),
          );
          final createdMeta = await srcBackupSvc.createLocalBackup(
            includeAttachments: false,
          );
          final backupBytes = await File(
            p.join(tempDir.path, 'src_bk', createdMeta.fileName),
          ).readAsBytes();

          // Seed a non-default DiyToolbarConfig on targetDb with stale defaultAccountId = 42
          final seededConfig = DiyToolbarConfig.defaults()
              .copyWithStyles(datePickerStyle: RecordDatePickerStyle.wheel)
              .copyWithDefaultAccount(
                autoSelectDefaultAccount: true,
                defaultAccountId: 42,
              );
          await targetDb
              .into(targetDb.preferences)
              .insertOnConflictUpdate(
                PreferencesCompanion.insert(
                  key: prefKeyRecordDiyToolbar,
                  value: seededConfig.encode(),
                ),
              );

          final dstBackupSvc = TallyBackupService(
            targetDb,
            reminderService: ReminderService(targetDb, scheduler: dstScheduler),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempDir.path, 'dst_bk')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempDir.path, 'dst_att')),
          );
          await dstBackupSvc.restoreFromBytes(backupBytes);

          final row = await (targetDb.select(
            targetDb.preferences,
          )..where((t) => t.key.equals(prefKeyRecordDiyToolbar))).getSingle();
          final afterRestore = DiyToolbarConfig.decode(row.value);
          expect(afterRestore.defaultAccountId, noRef);
          expect(afterRestore.autoSelectDefaultAccount, isFalse);
          expect(afterRestore.datePickerStyle, RecordDatePickerStyle.wheel);
        },
      );
    },
  );

  group(
    'docs/modules/books-categories-tags.md §1: Embedded /me scope vs desktop PopupRoute modal navigation',
    () {
      testWidgets(
        'CsvImportPage 3-tab hub switches cleanly inside MePage dual-pane, desktop PopupRoute modal, and mobile imperative route without mutating /me',
        (tester) async {
          tester.view.physicalSize = const Size(1280, 800);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final db = AppDatabase(NativeDatabase.memory());
          addTearDown(db.close);

          final router = GoRouter(
            initialLocation: '/me?section=%2Fimport%2Fcsv',
            routes: [
              GoRoute(path: '/me', builder: (_, _) => const MePage()),
              GoRoute(
                path: '/import/csv',
                builder: (_, _) => const CsvImportPage(),
              ),
              GoRoute(
                path: '/import/batches',
                builder: (_, _) => const ImportBatchesPage(),
              ),
              GoRoute(
                path: '/export/csv',
                builder: (_, _) => const CsvExportPage(),
              ),
            ],
          );

          const sampleStandardCsv =
              '日期,类型,账本,一级分类,二级分类,金额,账户,账户2,备注,标签,手续费,优惠,不计预算,不计收支\n'
              '2026-11-20 12:30,支出,默认账本,餐饮,,28.50,,,双栏测试午饭,,0,0,0,0\n';
          final fakeFiles = FileAccess(
            onPickBytes: (_) async => SelectedBytes(
              'dual_pane_standard.csv',
              Uint8List.fromList(utf8.encode(sampleStandardCsv)),
            ),
          );

          await tester.pumpWidget(
            ProviderScope(
              retry: (_, _) => null,
              overrides: [
                databaseProvider.overrideWith((ref) async => db),
                desktopModeOverrideProvider.overrideWithValue(true),
                csvFileAccessProvider.overrideWithValue(fakeFiles),
              ],
              child: DesktopAdaptiveScope(
                isDesktop: true,
                child: MaterialApp.router(routerConfig: router),
              ),
            ),
          );
          await _settle(tester);

          // 1. Inside genuine MePage dual-pane: CsvImportPage hosts all 3 tabs in-place without mutating /me section
          expect(find.byKey(const Key('csv_import_page')), findsOneWidget);
          expect(find.byKey(const Key('csv_tab_import')), findsOneWidget);
          expect(find.byKey(const Key('csv_tab_export')), findsOneWidget);
          expect(find.byKey(const Key('csv_tab_batches')), findsOneWidget);

          await tester.tap(find.byKey(const Key('csv_tab_export')));
          await _settle(tester);
          expect(
            find.byKey(const Key('confirm_csv_export_button')),
            findsOneWidget,
          );
          expect(
            router
                .routerDelegate
                .currentConfiguration
                .uri
                .queryParameters['section'],
            '/import/csv',
          );

          await tester.tap(find.byKey(const Key('csv_tab_batches')));
          await _settle(tester);
          expect(find.byKey(const Key('visible_batches_tab')), findsOneWidget);
          expect(find.byKey(const Key('hidden_batches_tab')), findsOneWidget);

          // 2. Open CsvImportPage inside a desktop PopupRoute modal over `/me?section=%2Fimport%2Fcsv`!
          final meCtx = tester.element(find.byType(MePage));
          unawaited(
            pushDesktopModalOrMaterialRoute<void>(
              meCtx,
              maxWidth: 780,
              maxHeight: 740,
              child: const CsvImportPage(),
            ),
          );
          await _settle(tester);

          final modalSurface = find.byKey(
            const Key('desktop-modal-dialog-surface'),
          );
          expect(modalSurface, findsOneWidget);
          expect(
            find.descendant(
              of: modalSurface,
              matching: find.byType(CloseButton),
            ),
            findsOneWidget,
          );

          final modalBatchesTab = find.descendant(
            of: modalSurface,
            matching: find.byKey(const Key('csv_tab_batches')),
          );
          expect(modalBatchesTab, findsOneWidget);
          await tester.tap(modalBatchesTab);
          await _settle(tester);

          expect(
            find.descendant(
              of: modalSurface,
              matching: find.byKey(const Key('hidden_batches_tab')),
            ),
            findsOneWidget,
          );
          expect(
            router
                .routerDelegate
                .currentConfiguration
                .uri
                .queryParameters['section'],
            '/import/csv',
          );

          // Close desktop modal via CloseButton
          await tester.tap(
            find.descendant(
              of: modalSurface,
              matching: find.byType(CloseButton),
            ),
          );
          await _settle(tester);
          expect(modalSurface, findsNothing);

          // 3. Push `CsvImportPage` via imperative `MaterialPageRoute` on mobile inside a `GoRouter` app:
          // switching to export and batches tabs stays cleanly inside the pushed route!
          tester.view.physicalSize = const Size(390, 760);
          await tester.pumpWidget(
            ProviderScope(
              retry: (_, _) => null,
              overrides: [
                databaseProvider.overrideWith((ref) async => db),
                desktopModeOverrideProvider.overrideWithValue(false),
                csvFileAccessProvider.overrideWithValue(fakeFiles),
              ],
              child: DesktopAdaptiveScope(
                isDesktop: false,
                child: MaterialApp.router(routerConfig: router),
              ),
            ),
          );
          await _settle(tester);

          final mobileMeCtx = tester.element(find.byType(MePage));
          unawaited(
            Navigator.of(mobileMeCtx).push(
              MaterialPageRoute<void>(builder: (_) => const CsvImportPage()),
            ),
          );
          await _settle(tester);

          await tester.tap(find.byKey(const Key('csv_tab_batches')));
          await _settle(tester);

          expect(router.routerDelegate.currentConfiguration.uri.path, '/me');
          expect(find.byKey(const Key('visible_batches_tab')), findsOneWidget);
          expect(find.byKey(const Key('hidden_batches_tab')), findsOneWidget);

          await _disposeApp(tester);
        },
      );
    },
  );

  group(
    'docs/modules/templates-and-cards.md R5; docs/modules/asset-overview.md R7; docs/modules/settings-and-health.md R6: Visual picker | guard, circular clip & Windows URL channel',
    () {
      testWidgets(
        'blocks `|` in BankCard/Asset visual picker text input, searches 5 corrected bank names, and clips csrcbank.svg cleanly',
        (tester) async {
          ({String icon, String colorHex})? pickedResult;
          ({String icon, String colorHex})? pickedAssetResult;
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: Column(
                  children: [
                    const AssetIconAvatar(
                      key: Key('csrc_avatar'),
                      iconKey: 'builtin:bank-icon.csrcbank',
                      name: '常熟农商',
                      assetType: AssetType.normal,
                      size: 40,
                    ),
                    Builder(
                      builder: (ctx) => FilledButton(
                        key: const Key('open_card_picker'),
                        onPressed: () async {
                          pickedResult = await showBankCardVisualPicker(
                            ctx,
                            initialColor: '#1565C0',
                            initialIcon: 'text:招|行',
                            cardType: 0,
                            previewName: '测试储蓄卡',
                          );
                        },
                        child: const Text('选卡图标'),
                      ),
                    ),
                    Builder(
                      builder: (ctx) => FilledButton(
                        key: const Key('open_asset_picker'),
                        onPressed: () async {
                          pickedAssetResult = await showAssetVisualPicker(
                            ctx,
                            initialIcon: 'text:工|商',
                            assetType: AssetType.normal,
                            previewName: '测试储蓄账户',
                          );
                        },
                        child: const Text('选账户图标'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
          await _settle(tester);

          // docs/modules/asset-overview.md R7: AnimatedContainer inside AssetIconAvatar uses Clip.antiAlias
          final avatarContainer = tester.widget<AnimatedContainer>(
            find.descendant(
              of: find.byKey(const Key('csrc_avatar')),
              matching: find.byType(AnimatedContainer),
            ),
          );
          expect(avatarContainer.clipBehavior, Clip.antiAlias);

          // docs/modules/templates-and-cards.md R5: Opening showBankCardVisualPicker with `text:招|行` does not crash,
          // and typing `A|B` strips `|` immediately!
          await tester.tap(find.byKey(const Key('open_card_picker')));
          await _settle(tester);
          expect(tester.takeException(), isNull);

          await tester.enterText(
            find.byKey(const Key('asset-picker-custom-text-input')),
            'A|B',
          );
          await _settle(tester);
          await tester.tap(find.byKey(const Key('visual-picker-confirm')));
          await _settle(tester);
          expect(pickedResult?.icon, 'text:AB');

          // docs/modules/templates-and-cards.md R5; docs/modules/asset-overview.md R7: Asset visual picker strips `|` and searches corrected bank names
          await tester.tap(find.byKey(const Key('open_asset_picker')));
          await _settle(tester);
          expect(tester.takeException(), isNull);

          await tester.enterText(
            find.byKey(const Key('asset-picker-custom-text-input')),
            '中|银',
          );
          await _settle(tester);

          // Switch to icon search tab and verify Standard Chartered / 渣打银行 & 兵器财务
          await tester.tap(find.byKey(const Key('asset-picker-mode-preset')));
          await _settle(tester);
          await tester.enterText(
            find.byKey(const Key('asset-picker-search-input')),
            'Standard Chartered',
          );
          await _settle(tester);
          expect(find.text('渣打银行'), findsWidgets);

          await tester.enterText(
            find.byKey(const Key('asset-picker-search-input')),
            '兵器财务',
          );
          await _settle(tester);
          expect(find.text('兵器财务'), findsWidgets);

          await tester.tap(find.byKey(const Key('asset-picker-mode-text')));
          await _settle(tester);
          await tester.tap(find.byKey(const Key('visual-picker-confirm')));
          await _settle(tester);
          expect(pickedAssetResult?.icon, 'text:中银');

          await _disposeApp(tester);
        },
      );

      test(
        'docs/modules/settings-and-health.md R6: Windows openExternalUrl invokes MethodChannel(com.tallyisle/files) and handles bool return values',
        () async {
          const channel = MethodChannel(fileBridgeChannelName);
          final calls = <MethodCall>[];
          var nextBoolResult = true;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, (call) async {
                calls.add(call);
                return nextBoolResult;
              });
          try {
            debugDefaultTargetPlatformOverride = TargetPlatform.windows;

            const access = FileAccess(channel: channel);
            await access.openExternalUrl(
              'https://github.com/tallyisle/tallyisle',
            );
            expect(calls, hasLength(1));
            expect(calls.single.method, 'openExternalUrl');
            expect(calls.single.arguments, <Object?, Object?>{
              'url': 'https://github.com/tallyisle/tallyisle',
            });

            nextBoolResult = false;
            await expectLater(
              access.openExternalUrl(
                'https://github.com/tallyisle/tallyisle/issues',
              ),
              throwsA(
                isA<Failure>().having(
                  (f) => f.code,
                  'code',
                  FailureCode.unsupportedCapability,
                ),
              ),
            );
          } finally {
            debugDefaultTargetPlatformOverride = null;
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                .setMockMethodCallHandler(channel, null);
          }
        },
      );
    },
  );
}
