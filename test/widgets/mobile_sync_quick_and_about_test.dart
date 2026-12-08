import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/domain/rules/cloud_sync_rules.dart';
import 'package:tallyisle/features/backup/backup_page.dart';
import 'package:tallyisle/features/backup/backup_providers.dart';
import 'package:tallyisle/features/common/common.dart';
import 'package:tallyisle/features/settings/about_help_page.dart';

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 14; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
  await tester.pump(const Duration(milliseconds: 400));
}

Future<List<File>> _waitForBackups(
  WidgetTester tester,
  Directory tempDir,
  int minCount,
) async {
  var files = <File>[];
  for (var i = 0; i < 30; i++) {
    files = (await tester.runAsync(
      () async => tempDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.tally'))
          .toList(),
    ))!;
    await tester.pump(const Duration(milliseconds: 60));
    if (files.length >= minCount) break;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
  }
  await _settle(tester);
  return files;
}

Future<void> _disposeApp(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await _settle(tester);
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  testWidgets(
    'BackupPage strategy sheet omits removed bottom footnote with aligned single-line rows and AboutHelpPage shows multi-platform Cloud Sync FAQ',
    (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final tempDir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('sync_notice_test_'),
      ))!;
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final db = AppDatabase(NativeDatabase.memory());

      // 1. BackupPage clean main view + single-line strategy sheet without bottom footnote
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => tempDir,
            ),
            desktopModeOverrideProvider.overrideWithValue(false),
          ],
          child: const MaterialApp(home: BackupPage()),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('backup_status_strip')), findsOneWidget);
      expect(
        find.byKey(const Key('cloud_sync_go_configure_button')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('cloud_sync_single_device_notice')),
        findsNothing,
      );

      await tester.tap(
        find.byKey(const Key('backup_open_strategy_sheet_button')),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('backup_strategy_sheet')), findsOneWidget);
      expect(
        find.byKey(const Key('cloud_sync_single_device_notice')),
        findsNothing,
      );
      expect(find.textContaining('建议单设备主力记账'), findsNothing);
      expect(find.textContaining('conflict_*.tally'), findsNothing);
      expect(find.textContaining('22 张业务表'), findsNothing);
      expect(find.text('云同步配置'), findsOneWidget);
      expect(find.text('云端自动同步'), findsOneWidget);
      expect(find.text('云端自动备份'), findsOneWidget);
      expect(find.byKey(const Key('auto_cloud_sync_switch')), findsNothing);
      expect(
        find.byKey(const Key('cloud_backup_keep_count_selector')),
        findsOneWidget,
      );
      for (final el in find.byType(TallySwitchRow).evaluate()) {
        expect((el.widget as TallySwitchRow).subtitle, isNull);
      }
      for (final el in find.byType(TallyValueNavRow).evaluate()) {
        expect((el.widget as TallyValueNavRow).subtitle, isNull);
      }

      // 2. AboutHelpPage 6-platform HarmonyOS & Cloud Sync FAQ
      await tester.pumpWidget(const MaterialApp(home: AboutHelpPage()));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.text(
          '基于 Flutter 构建 · 支持 Android / iOS / HarmonyOS / Windows / Linux / macOS 全平台',
        ),
        findsOneWidget,
      );

      await tester.scrollUntilVisible(
        find.byKey(const Key('faq_cloud_sync_usage_tile')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('faq_cloud_sync_usage_tile')));
      await _settle(tester);
      expect(find.textContaining('整库快照版本接力'), findsOneWidget);
      expect(find.textContaining('冲突自动留档'), findsOneWidget);
      expect(find.textContaining('conflict_*.tally'), findsOneWidget);
      expect(find.textContaining('零丢数'), findsNothing);
      expect(find.textContaining('绝不'), findsNothing);

      await _disposeApp(tester);
      await db.close();
    },
  );

  test(
    'CloudSyncSettings defaults quick entries to hidden and round-trips JSON safely',
    () {
      final defaults = resolveEffectiveCloudSyncSettings(
        rawJson: null,
        isWebDavConfigured: false,
        fallbackDeviceId: 'dev-1',
      );
      expect(defaults.showHomeQuickEntry, isFalse);
      expect(defaults.showMeQuickEntry, isFalse);

      final emptyJson = resolveEffectiveCloudSyncSettings(
        rawJson: '   ',
        isWebDavConfigured: true,
        fallbackDeviceId: 'dev-1',
      );
      expect(emptyJson.showHomeQuickEntry, isFalse);
      expect(emptyJson.showMeQuickEntry, isFalse);
      expect(emptyJson.backend, CloudBackendType.webdav);

      final legacyDecoded = CloudSyncSettings.fromJson(const <String, Object?>{
        'backend': 'none',
        'device_id': 'dev-1',
      }, fallbackDeviceId: 'dev-1');
      expect(legacyDecoded.showHomeQuickEntry, isFalse);
      expect(legacyDecoded.showMeQuickEntry, isFalse);

      final updated = defaults.copyWith(
        showHomeQuickEntry: true,
        showMeQuickEntry: true,
      );
      final encoded = updated.toJson();
      expect(encoded['show_home_quick_entry'], isTrue);
      expect(encoded['show_me_quick_entry'], isTrue);

      final roundTripped = resolveEffectiveCloudSyncSettings(
        rawJson: jsonEncode(encoded),
        isWebDavConfigured: false,
        fallbackDeviceId: 'dev-1',
      );
      expect(roundTripped, equals(updated));
      expect(roundTripped.showHomeQuickEntry, isTrue);
      expect(roundTripped.showMeQuickEntry, isTrue);
    },
  );

  testWidgets(
    'BackupPage quick_entry_visibility_card renders cleanly at 360x640 with 1.2x text scale in Light & Dark themes and hides on Desktop',
    (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final tempDir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('quick_vis_layout_'),
      ))!;
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final db = AppDatabase(NativeDatabase.memory());

      for (final brightness in [Brightness.light, Brightness.dark]) {
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => db),
              backupLocalDirectoryOverrideProvider.overrideWithValue(
                () async => tempDir,
              ),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: MaterialApp(
              theme: ThemeData(brightness: brightness, useMaterial3: true),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(1.2)),
                child: child!,
              ),
              home: const DesktopAdaptiveScope(
                isDesktop: false,
                child: BackupPage(),
              ),
            ),
          ),
        );
        await _settle(tester);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('backup_status_strip')), findsOneWidget);
        expect(find.byKey(const Key('cloud_sync_card')), findsOneWidget);
        expect(find.text('云端历史备份'), findsNothing);
        expect(find.byKey(const Key('cloud_backend_selector')), findsNothing);
        expect(
          find.byKey(const Key('open_webdav_config_button')),
          findsNothing,
        );
        expect(find.byKey(const Key('open_s3_config_button')), findsNothing);
        expect(find.byKey(const Key('cloud_sync_now_button')), findsNothing);
        expect(
          find.byKey(const Key('cloud_sync_go_configure_button')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('quick_entry_visibility_card')),
          findsNothing,
        );

        await tester.tap(
          find.byKey(const Key('backup_open_strategy_sheet_button')),
        );
        await _settle(tester);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('backup_strategy_sheet')), findsOneWidget);
        expect(
          find.byKey(const Key('cloud_sync_single_device_notice')),
          findsNothing,
        );
        // Eliminates old nested dark quick_entry_visibility_card; switches live flat in Section 1
        expect(
          find.byKey(const Key('quick_entry_visibility_card')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('backup_show_home_quick_entry_switch')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('backup_show_me_quick_entry_switch')),
          findsOneWidget,
        );
        // Switch cloud backend inline (WebDAV -> WebDAV form -> S3 -> S3 form -> 未启用) at 360x640 @ 1.2x with zero overflow
        await tester.tap(find.byKey(const Key('cloud_backend_selector')));
        await _settle(tester);
        expect(tester.takeException(), isNull);
        await tester.tap(find.byKey(const Key('cloud_backend_option_webdav')));
        await _settle(tester);
        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const Key('open_webdav_config_button')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('open_s3_config_button')), findsNothing);
        await tester.tap(find.byKey(const Key('open_webdav_config_button')));
        await _settle(tester);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('webdav_config_page')), findsOneWidget);
        expect(find.byType(BottomSheet), findsOneWidget);
        await tester.tap(find.byKey(kTallyInlineBackButtonKey));
        await _settle(tester);

        await tester.tap(find.byKey(const Key('cloud_backend_selector')));
        await _settle(tester);
        await tester.tap(find.byKey(const Key('cloud_backend_option_s3')));
        await _settle(tester);
        expect(find.byKey(const Key('open_s3_config_button')), findsOneWidget);
        expect(
          find.byKey(const Key('open_webdav_config_button')),
          findsNothing,
        );
        await tester.tap(find.byKey(const Key('open_s3_config_button')));
        await _settle(tester);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('s3_config_page')), findsOneWidget);
        expect(find.byType(BottomSheet), findsOneWidget);
        await tester.tap(find.byKey(kTallyInlineBackButtonKey));
        await _settle(tester);

        await tester.tap(find.byKey(const Key('cloud_backend_selector')));
        await _settle(tester);
        await tester.tap(find.byKey(const Key('cloud_backend_option_none')));
        await _settle(tester);
        expect(
          find.byKey(const Key('open_webdav_config_button')),
          findsNothing,
        );
        expect(find.byKey(const Key('open_s3_config_button')), findsNothing);

        // Unconfigured cloud state disables all 4 flat 云端自动同步 triggers & 云端自动备份 switch and shows caption, while device rename stays active
        expect(find.text('云同步配置'), findsOneWidget);
        expect(find.text('云端自动同步'), findsOneWidget);
        expect(find.byKey(const Key('auto_cloud_sync_switch')), findsNothing);
        expect(find.text('配置并启用 WebDAV 或 S3 后可开启自动云同步'), findsOneWidget);
        for (final keyName in <String>[
          'cloud_sync_trigger_startup',
          'cloud_sync_trigger_exit',
          'auto_backup_switch',
        ]) {
          final sw = tester.widget<Switch>(find.byKey(Key(keyName)));
          expect(
            sw.value,
            isFalse,
            reason: '$keyName must be false when unconfigured',
          );
          expect(
            sw.onChanged,
            isNull,
            reason: '$keyName must be disabled when unconfigured',
          );
        }
        for (final keyName in <String>[
          'cloud_sync_idle_minutes_selector',
          'cloud_sync_schedule_interval_selector',
        ]) {
          final rowFinder = find.byKey(Key(keyName));
          expect(rowFinder, findsOneWidget);
          expect(
            find.descendant(of: rowFinder, matching: find.text('已关闭')),
            findsOneWidget,
          );
          expect(tester.widget<InkWell>(rowFinder).onTap, isNull);
        }

        // Device rename row remains active and pushes inline without stacking sheets
        final renameRow = find.byKey(const Key('edit_sync_device_name_button'));
        await tester.ensureVisible(renameRow);
        await _settle(tester);
        await tester.tap(renameRow);
        await _settle(tester);
        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const Key('rename_sync_device_dialog')),
          findsOneWidget,
        );
        expect(find.byType(BottomSheet), findsOneWidget);
        await tester.tap(find.byKey(kTallyInlineBackButtonKey));
        await _settle(tester);
        expect(find.byKey(const Key('backup_strategy_sheet')), findsOneWidget);
        expect(
          find.byKey(const Key('rename_sync_device_dialog')),
          findsNothing,
        );

        expect(
          find.byKey(const Key('backup_strategy_sheet_done_button')),
          findsNothing,
        );
        expect(find.byType(CloseButton), findsNothing);
        Navigator.of(
          tester.element(find.byKey(const Key('backup_strategy_sheet'))),
        ).pop();
        await _settle(tester);
      }

      // Desktop mode hides quick entry switches both on main view and inside adaptive strategy dialog
      tester.view.physicalSize = const Size(1280, 800);
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => tempDir,
            ),
            desktopModeOverrideProvider.overrideWithValue(true),
          ],
          child: const MaterialApp(
            home: DesktopAdaptiveScope(isDesktop: true, child: BackupPage()),
          ),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('backup_status_strip')), findsOneWidget);
      expect(
        find.byKey(const Key('quick_entry_visibility_card')),
        findsNothing,
      );

      await tester.tap(
        find.byKey(const Key('backup_open_strategy_sheet_button')),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('backup_strategy_sheet')), findsOneWidget);
      expect(find.byType(Dialog), findsOneWidget);
      expect(
        find.byKey(const Key('include_attachments_switch')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('quick_entry_visibility_card')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('backup_show_home_quick_entry_switch')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('backup_show_me_quick_entry_switch')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('backup_strategy_sheet_done_button')),
        findsNothing,
      );

      // Push inline sub-page on Desktop 1280x800 and verify Esc pops sub-page without closing Dialog
      final keepCountRow = find.byKey(
        const Key('local_backup_keep_count_selector'),
      );
      await tester.ensureVisible(keepCountRow);
      await _settle(tester);
      await tester.tap(keepCountRow);
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byType(Dialog), findsOneWidget);
      expect(find.byKey(kTallyInlineBackButtonKey), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(find.byKey(const Key('backup_strategy_sheet')), findsOneWidget);
      expect(find.byKey(kTallyInlineBackButtonKey), findsNothing);

      await tester.tap(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.byType(CloseButton),
        ),
      );
      await _settle(tester);

      await _disposeApp(tester);
      await db.close();
    },
  );

  testWidgets(
    'Mobile HomePage & MePage quick entries default to hidden, persist when toggled ON in BackupPage, execute 1-tap backup, and stay hidden on Desktop',
    (tester) async {
      final tempDir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('mobile_quick_sync_'),
      ))!;
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());

      // Mobile viewport (360x640)
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => tempDir,
            ),
            desktopModeOverrideProvider.overrideWithValue(false),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);

      // 1. Default hidden on Mobile HomePage & MePage
      expect(find.byKey(const Key('home-sync-backup-button')), findsNothing);
      await tester.tap(find.text('更多'));
      await _settle(tester);
      expect(find.byKey(const Key('me-mobile-sync-quick-card')), findsNothing);
      await tester.scrollUntilVisible(
        find.byKey(const Key('me-url-scheme')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await _settle(tester);
      expect(find.text('外部联动与组件'), findsOneWidget);
      expect(find.text('外部快捷链接 (URL Scheme)'), findsNothing);
      expect(find.text('MCP 服务 (AI Agents)'), findsNothing);

      // 2. Navigate to BackupPage via MePage -> 云同步与备份, open strategy sheet, toggle both ON
      await tester.scrollUntilVisible(
        find.byKey(const Key('me-backup')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('me-backup')));
      await _settle(tester);
      expect(find.byKey(const Key('backup_page')), findsOneWidget);

      await tester.tap(
        find.byKey(const Key('backup_open_strategy_sheet_button')),
      );
      await _settle(tester);
      expect(find.byKey(const Key('backup_strategy_sheet')), findsOneWidget);

      final homeQuickSwitch = find.byKey(
        const Key('backup_show_home_quick_entry_switch'),
      );
      await tester.ensureVisible(homeQuickSwitch);
      await _settle(tester);
      await tester.tap(homeQuickSwitch);
      await _settle(tester);
      final meQuickSwitch = find.byKey(
        const Key('backup_show_me_quick_entry_switch'),
      );
      await tester.ensureVisible(meQuickSwitch);
      await _settle(tester);
      await tester.tap(meQuickSwitch);
      await _settle(tester);

      expect(
        find.byKey(const Key('backup_strategy_sheet_done_button')),
        findsNothing,
      );
      Navigator.of(
        tester.element(find.byKey(const Key('backup_strategy_sheet'))),
      ).pop();
      await _settle(tester);

      // Verify persisted in ti_preference even with CloudBackendType.none
      final prefRow = await tester.runAsync(
        () =>
            (db.select(db.preferences)
                  ..where((t) => t.key.equals(prefKeyCloudSyncSettings)))
                .getSingleOrNull(),
      );
      expect(prefRow, isNotNull);
      final persisted = resolveEffectiveCloudSyncSettings(
        rawJson: prefRow!.value,
        isWebDavConfigured: false,
        fallbackDeviceId: 'test',
      );
      expect(persisted.backend, CloudBackendType.none);
      expect(persisted.showHomeQuickEntry, isTrue);
      expect(persisted.showMeQuickEntry, isTrue);

      final backupContainer = ProviderScope.containerOf(
        tester.element(find.byKey(const Key('backup_page'))),
      );
      final loaded = await tester.runAsync(() async {
        final service = await backupContainer.read(
          tallyBackupServiceProvider.future,
        );
        return service.getCloudSyncSettings();
      });
      expect(loaded!.showHomeQuickEntry, isTrue);
      expect(loaded.showMeQuickEntry, isTrue);

      // Return to MePage -> top pinned quick card is now visible, runs 1-tap backup & taps into BackupPage
      await tester.tap(find.byType(BackButton));
      await _settle(tester);
      expect(find.byKey(const Key('backup_page')), findsNothing);
      await tester.ensureVisible(
        find.byKey(const Key('me-mobile-sync-quick-card')),
      );
      await _settle(tester);

      expect(
        find.byKey(const Key('me-mobile-sync-quick-card')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('me-mobile-sync-quick-action')));
      var files = await _waitForBackups(tester, tempDir, 1);
      expect(files, hasLength(1));

      await tester.tap(find.byKey(const Key('me-mobile-sync-quick-card')));
      await _settle(tester);
      expect(find.byKey(const Key('backup_page')), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      // 3. Switch back to '明细' (HomePage) -> home-sync-backup-button is now visible -> opens quick sheet -> 1-tap backup
      await tester.tap(find.text('明细'));
      await _settle(tester);
      expect(find.byKey(const Key('home-sync-backup-button')), findsOneWidget);
      await tester.tap(find.byKey(const Key('home-sync-backup-button')));
      await _settle(tester);
      expect(
        find.byKey(const Key('mobile_sync_backup_quick_sheet')),
        findsOneWidget,
      );
      expect(find.text('建议单设备主力记账，换设备前先同步接力。'), findsNothing);
      await tester.tap(
        find.byKey(const Key('quick_sheet_local_backup_button')),
      );
      files = await _waitForBackups(tester, tempDir, 2);
      expect(files, hasLength(2));

      // Re-open quick sheet -> tap '完整设置' -> navigates to BackupPage
      await tester.tap(find.byKey(const Key('home-sync-backup-button')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('quick_sheet_open_backup_page')));
      await _settle(tester);
      expect(find.byKey(const Key('backup_page')), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      // 4. Desktop mode (1280x800): mobile-only quick buttons/cards stay cleanly hidden even when enabled
      tester.view.physicalSize = const Size(1280, 800);
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => tempDir,
            ),
            desktopModeOverrideProvider.overrideWithValue(true),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester);
      expect(find.byKey(const Key('home-sync-backup-button')), findsNothing);
      await tester.tap(find.text('更多').first);
      await _settle(tester);
      expect(find.byKey(const Key('me-mobile-sync-quick-card')), findsNothing);

      await _disposeApp(tester);
      await db.close();
    },
  );
}
