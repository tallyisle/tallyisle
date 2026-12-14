import 'dart:async' show Completer, unawaited;
import 'dart:io'
    show
        Directory,
        HttpOverrides,
        HttpRequest,
        HttpServer,
        HttpStatus,
        InternetAddress;

import 'package:drift/drift.dart'
    show
        BooleanExpressionOperators,
        TableUpdateQuery,
        Value,
        driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/automation/auto_bill_service.dart';
import 'package:tallyisle/data/automation/ocr_service.dart';
import 'package:tallyisle/data/backup/tally_backup_service.dart';
import 'package:tallyisle/data/backup/webdav_client.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/reminder/reminder_service.dart';
import 'package:tallyisle/data/settings/app_lock_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart'
    show AppSettings, appSettingsPreferenceKey;
import 'package:tallyisle/domain/rules/asset_overview.dart'
    show AssetListDisplayPrefs, prefKeyAssetListDisplayPrefs;
import 'package:tallyisle/domain/rules/auto_map_rules.dart';
import 'package:tallyisle/domain/rules/cloud_sync_rules.dart';
import 'package:tallyisle/domain/rules/ocr_bill_rules.dart';
import 'package:tallyisle/domain/rules/smart_bill_nlp_rules.dart';
import 'package:tallyisle/features/assets/assets_page.dart' show AssetsPage;
import 'package:tallyisle/features/automation/auto_bill_page.dart';
import 'package:tallyisle/features/automation/automation_providers.dart';
import 'package:tallyisle/features/automation/desktop_widgets_page.dart';
import 'package:tallyisle/features/automation/ocr_ai_settings_page.dart';
import 'package:tallyisle/features/automation/ocr_bill_page.dart';
import 'package:tallyisle/features/automation/url_scheme_page.dart';
import 'package:tallyisle/features/backup/backup_providers.dart';
import 'package:tallyisle/features/common/catalog_icons.dart';
import 'package:tallyisle/features/common/common.dart';
import 'package:tallyisle/features/home/home_page.dart';
import 'package:tallyisle/features/records/record_editor_page.dart';
import 'package:tallyisle/features/reminder/reminder_providers.dart';
import 'package:tallyisle/features/security/app_lock_providers.dart';
import 'package:tallyisle/domain/rules/reminder_rules.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';
import 'package:tallyisle/platform/biometrics.dart';
import 'package:tallyisle/platform/files.dart';
import 'package:tallyisle/platform/notifications.dart';
import 'package:tallyisle/platform/speech_bridge.dart';

final class _FakeImageFileAccess extends FileAccess {
  const _FakeImageFileAccess(this._bytes);

  final Uint8List _bytes;

  @override
  Future<SelectedBytes> pickBytes({List<String>? allowedExtensions}) async =>
      SelectedBytes('receipt.png', _bytes);
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<void> settle(WidgetTester tester, [int ticks = 12]) async {
    for (var i = 0; i < ticks; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  Future<void> tearDownWidgetDb(
    WidgetTester tester,
    AppDatabase db, {
    AutoBillBridge? autoBridge,
    AppWidgetBridge? widgetBridge,
  }) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
    await tester.pump(const Duration(seconds: 1));
    await tester.runAsync(() async {
      await autoBridge?.dispose();
      await widgetBridge?.dispose();
      await db.close();
    });
  }

  testWidgets(
    'UrlSchemePage (docs/modules/url-scheme-widgets.md R1..R3): executes live tallyisle://addbill, smartbill draft, rejects yyjz://, and renders zero yyjz copy',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      String? navigatedRoute;

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: MaterialApp(
            home: UrlSchemePage(onNavigateRoute: (r) => navigatedRoute = r),
          ),
        ),
      );
      await settle(tester);

      expect(find.byKey(const Key('url_scheme_page')), findsOneWidget);
      expect(find.text('快捷链接'), findsOneWidget);
      expect(find.text('URL Scheme 外部调用'), findsNothing);
      expect(find.byKey(const Key('url_scheme_platform_badge')), findsNothing);
      expect(find.text('系统级协议已接入'), findsNothing);
      expect(find.text('在线调试与协议解析'), findsNothing);
      expect(find.text('打开账单明细'), findsOneWidget);
      expect(find.text('打开首页明细'), findsNothing);
      expect(find.textContaining('yyjz'), findsNothing);
      expect(find.textContaining('双协议'), findsNothing);
      expect(find.text('复制 yyjz://'), findsNothing);
      expect(find.byKey(const Key('url_template_copy_legacy_0')), findsNothing);
      expect(find.byKey(const Key('url_template_copy_0')), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('url_scheme_test_input')),
        'tallyisle://addbill?type=0&money=26.80&category=餐饮&remark=测试快捷早餐',
      );
      await tester.tap(find.byKey(const Key('url_scheme_execute_button')));
      await settle(tester);

      expect(
        find.byKey(const Key('url_scheme_result_success')),
        findsOneWidget,
      );
      expect(find.text('已成功记入账单'), findsOneWidget);
      expect(find.textContaining('生效账本 ID'), findsNothing);
      final rows = await tester.runAsync(() => db.select(db.records).get());
      expect(rows, hasLength(1));
      expect(rows!.single.moneyMinor, BigInt.from(2680));
      expect(rows.single.remark, '测试快捷早餐');

      // smartbill?mode=draft queues pending draft and links to inbox
      await tester.enterText(
        find.byKey(const Key('url_scheme_test_input')),
        'tallyisle://smartbill?text=早饭包子8.5微信&mode=draft',
      );
      await tester.tap(find.byKey(const Key('url_scheme_execute_button')));
      await settle(tester);
      expect(
        find.byKey(const Key('url_scheme_result_success')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('url_scheme_open_route_button')));
      await tester.pump();
      expect(navigatedRoute, '/automation/auto-bill?tab=drafts');

      // tallyisle://drafts also opens the drafts tab
      navigatedRoute = null;
      await tester.enterText(
        find.byKey(const Key('url_scheme_test_input')),
        'tallyisle://drafts',
      );
      await tester.tap(find.byKey(const Key('url_scheme_execute_button')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('url_scheme_open_route_button')));
      await tester.pump();
      expect(navigatedRoute, '/automation/auto-bill?tab=drafts');

      // Legacy yyjz:// scheme is rejected with validation error
      await tester.enterText(
        find.byKey(const Key('url_scheme_test_input')),
        'yyjz://addbill?type=0&money=12.00',
      );
      await tester.tap(find.byKey(const Key('url_scheme_execute_button')));
      await settle(tester);
      expect(find.byKey(const Key('url_scheme_result_error')), findsOneWidget);
      expect(find.textContaining('仅支持 tallyisle://'), findsOneWidget);

      // Test navigation URI as well
      await tester.enterText(
        find.byKey(const Key('url_scheme_test_input')),
        'tallyisle://calendar',
      );
      await tester.tap(find.byKey(const Key('url_scheme_execute_button')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('url_scheme_open_route_button')));
      await tester.pump();
      expect(navigatedRoute, '/calendar');

      await tearDownWidgetDb(
        tester,
        db,
        autoBridge: autoBridge,
        widgetBridge: widgetBridge,
      );
    },
  );

  testWidgets(
    'DesktopWidgetsPage (docs/modules/url-scheme-widgets.md R4, R5): renders all 4 live previews including smartQuick with pending draft badge and pins widget',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final autoBridge = InMemoryAutoBillBridge();
      final autoService = AutoBillService(db, bridge: autoBridge);
      final widgetBridge = InMemoryAppWidgetBridge();

      final cats = await tester.runAsync(
        () => db.select(db.recordCategories).get(),
      );
      final foodId = cats!.firstWhere((c) => c.name == '餐饮').id;
      final salaryId = cats.firstWhere((c) => c.name == '工资').id;
      await tester.runAsync(() async {
        await ledger.saveRecord(
          commandId: 'seed-exp-1',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.minor(BigInt.from(6650)),
            bookId: 1,
            recordTime: DateTime.now().millisecondsSinceEpoch,
            categoryId: foodId,
            remark: '午餐',
          ),
        );
        await ledger.saveRecord(
          commandId: 'seed-inc-1',
          draft: RecordDraft(
            type: RecordType.income,
            money: Money.minor(BigInt.from(20000)),
            bookId: 1,
            recordTime: DateTime.now().millisecondsSinceEpoch,
            categoryId: salaryId,
            remark: '补贴',
          ),
        );
        await autoService.ingestPaymentText(
          commandId: 'seed-draft-1',
          rawText: '微信支付收款 15.00 元 早餐店',
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: const MaterialApp(home: DesktopWidgetsPage()),
        ),
      );
      await settle(tester);

      expect(find.byKey(const Key('widget_stage_quick_add')), findsOneWidget);
      expect(find.byKey(const Key('widget_preview_quick_add')), findsOneWidget);
      expect(
        find.byKey(const Key('widget_stage_month_summary')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('widget_preview_month_summary')),
        findsOneWidget,
      );
      expect(find.text('1×1'), findsOneWidget);
      expect(find.text('2×2'), findsOneWidget);
      expect(find.textContaining('¥66.50'), findsWidgets);
      expect(find.textContaining('¥200.00'), findsWidgets);

      await tester.tap(find.byKey(const Key('widget_pin_quick_add')));
      await settle(tester);
      expect(widgetBridge.pinRequests, [DesktopWidgetKind.quickAdd]);
      expect(widgetBridge.lastSnapshot?.expenseMinor, BigInt.from(6650));
      expect(find.text('已添加 1'), findsOneWidget);

      final scrollable = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.byKey(const Key('widget_preview_month_bar')),
        200,
        scrollable: scrollable,
      );
      expect(find.byKey(const Key('widget_stage_month_bar')), findsOneWidget);
      expect(find.byKey(const Key('widget_preview_month_bar')), findsOneWidget);

      await tester.scrollUntilVisible(
        find.byKey(const Key('widget_section_smart_quick')),
        200,
        scrollable: scrollable,
      );
      expect(find.byKey(const Key('widget_stage_smart_quick')), findsOneWidget);
      expect(
        find.byKey(const Key('widget_preview_smart_quick')),
        findsOneWidget,
      );
      expect(find.text('待确认 1'), findsOneWidget);
      expect(find.text('口语粘贴'), findsOneWidget);
      expect(find.text('识图'), findsOneWidget);

      await tester.tap(find.byKey(const Key('widget_pin_smart_quick')));
      await settle(tester);
      expect(widgetBridge.pinRequests.last, DesktopWidgetKind.smartQuick);
      expect(find.byKey(const Key('widget_add_guide_card')), findsNothing);
      expect(find.byKey(const Key('widget_ohos_guide_card')), findsNothing);

      await tearDownWidgetDb(
        tester,
        db,
        autoBridge: autoBridge,
        widgetBridge: widgetBridge,
      );
    },
  );

  testWidgets(
    'DesktopWidgetsPage: zero overflow at 320x640 when platform is unsupported',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge(
        capability: const Capability(
          CapabilityState.unsupported,
          '当前系统不支持桌面小组件。',
        ),
        pinSupported: false,
      );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: const MaterialApp(home: DesktopWidgetsPage()),
        ),
      );
      await settle(tester);

      expect(find.byKey(const Key('widget_capability_banner')), findsOneWidget);
      expect(find.text('当前平台不支持'), findsAtLeastNWidgets(1));
      expect(find.textContaining('仅支持 Android'), findsNothing);

      final scrollable = find.byType(Scrollable).first;
      for (final kind in DesktopWidgetKind.values) {
        await tester.scrollUntilVisible(
          find.byKey(Key('widget_stage_${kind.wireKey}')),
          180,
          scrollable: scrollable,
        );
        expect(
          find.byKey(Key('widget_preview_${kind.wireKey}')),
          findsOneWidget,
        );
      }

      await tearDownWidgetDb(
        tester,
        db,
        autoBridge: autoBridge,
        widgetBridge: widgetBridge,
      );
    },
  );

  testWidgets(
    'AutoBillPage (docs/modules/auto-bill-ocr.md R1, R2): dual-channel badges, prompt mode & auto-confirm settings, rule creation, learn-rule confirm, and batch confirm',
    (tester) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final assetId = await tester.runAsync(
        () => ledger.createAsset(
          commandId: 'seed-card-1',
          name: '招商卡',
          initial: Money.minor(BigInt.from(50000)),
        ),
      );
      final autoBridge = InMemoryAutoBillBridge(
        status: const AccessibilityBridgeStatus.android(enabled: false),
        notificationListenerStatus:
            const AutoBillPermissionStatus.notificationListener(enabled: true),
        overlayStatus: const AutoBillPermissionStatus.overlay(granted: false),
      );
      final widgetBridge = InMemoryAppWidgetBridge();

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: const MaterialApp(home: AutoBillPage()),
        ),
      );
      await settle(tester);

      // With 0 drafts, AutoBillPage opens on Tab 0 (智能识账) cleanly with unified '智能记账' title
      expect(find.text('智能记账'), findsOneWidget);
      expect(find.text('智能识账与自动记账'), findsNothing);
      expect(find.byKey(const Key('ocr_provider_status_card')), findsOneWidget);
      expect(find.byKey(const Key('smart_quick_text_input')), findsOneWidget);
      expect(
        find.byKey(const Key('auto_bill_paste_parse_button')),
        findsNothing,
      );

      // Switch to Tab 1 (自动记账) for dual-channel status badges + settings
      expect(
        find.descendant(
          of: find.byKey(const Key('auto_bill_tab_drafts')),
          matching: find.text('自动记账'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('auto_bill_tab_drafts')));
      await settle(tester);

      expect(
        find.byKey(const Key('auto_bill_paste_parse_button')),
        findsNothing,
      );
      expect(find.byKey(const Key('auto_bill_drafts_empty')), findsOneWidget);
      expect(find.text('暂无待确认账单'), findsOneWidget);
      expect(
        find.byKey(const Key('auto_bill_notif_status_badge')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('auto_bill_status_badge')), findsOneWidget);
      expect(find.text('已开启'), findsOneWidget);
      expect(find.text('未开启'), findsOneWidget);

      // Open Strategy & Permissions adaptive sheet
      await tester.tap(
        find.byKey(const Key('auto_bill_open_strategy_sheet_button')),
      );
      await settle(tester);
      expect(find.byKey(const Key('auto_bill_strategy_sheet')), findsOneWidget);

      await tester.tap(
        find.byKey(const Key('auto_bill_open_notif_settings_button')),
      );
      await settle(tester);
      expect(autoBridge.openNotificationSettingsCount, 1);

      await tester.tap(find.byKey(const Key('auto_bill_open_settings_button')));
      await settle(tester);
      expect(autoBridge.openSettingsCount, 1);

      // Switch Android prompt mode to overlay via inline sub-page -> auto-pops and shows live overlay permission warning inside sheet
      await tester.tap(find.byKey(const Key('auto_bill_prompt_mode_segment')));
      await settle(tester);
      await tester.tap(find.text('底部悬浮窗'));
      await settle(tester);
      expect(find.byKey(const Key('auto_bill_strategy_sheet')), findsOneWidget);
      expect(
        find.byKey(const Key('auto_bill_sheet_overlay_warning')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('auto_bill_sheet_open_overlay_settings_button')),
      );
      await settle(tester);
      expect(autoBridge.openOverlaySettingsCount, 1);

      // Capture strictness inline sub-page lists all 3 impact descriptions and updates native config live
      expect(
        find.byKey(const Key('auto_bill_strictness_segment')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('auto_bill_strictness_segment')));
      await settle(tester);
      expect(
        find.text(AutoBillCaptureStrictness.strict.impactDescription),
        findsOneWidget,
      );
      expect(
        find.text(AutoBillCaptureStrictness.balanced.impactDescription),
        findsOneWidget,
      );
      expect(
        find.text(AutoBillCaptureStrictness.relaxed.impactDescription),
        findsOneWidget,
      );
      await tester.tap(find.text('标准均衡'));
      await settle(tester);
      expect(autoBridge.lastSyncedConfig?.captureStrictness, 'balanced');
      expect(
        find.descendant(
          of: find.byKey(const Key('auto_bill_strictness_segment')),
          matching: find.text('标准均衡'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('auto_bill_strictness_segment')));
      await settle(tester);
      await tester.tap(find.text('宽松防漏'));
      await settle(tester);
      expect(autoBridge.lastSyncedConfig?.captureStrictness, 'relaxed');
      await tester.tap(find.byKey(const Key('auto_bill_strictness_segment')));
      await settle(tester);
      await tester.tap(find.text('严格防扰'));
      await settle(tester);
      expect(autoBridge.lastSyncedConfig?.captureStrictness, 'strict');

      // Custom excluded keywords inline sub-page: add chip, sync to native, block matching capture, delete chip, then back button returns to root
      final excludedRow = find.byKey(
        const Key('auto_bill_excluded_keywords_row'),
      );
      await tester.ensureVisible(excludedRow);
      await settle(tester);
      await tester.tap(excludedRow);
      await settle(tester);

      final excludeInput = find.byKey(
        const Key('auto_bill_exclude_keyword_input'),
      );
      final addExcludeBtn = find.byKey(
        const Key('auto_bill_add_exclude_keyword_button'),
      );
      await tester.ensureVisible(excludeInput);
      await settle(tester);
      final excludeInputRect = tester.getRect(excludeInput);
      final addExcludeBtnRect = tester.getRect(addExcludeBtn);
      expect(
        (excludeInputRect.height - addExcludeBtnRect.height).abs(),
        lessThanOrEqualTo(1.5),
      );
      expect(
        (excludeInputRect.center.dy - addExcludeBtnRect.center.dy).abs(),
        lessThanOrEqualTo(1.5),
      );
      await tester.enterText(excludeInput, ' 收款分析 ');
      await tester.tap(addExcludeBtn);
      await settle(tester);
      expect(
        find.byKey(const Key('auto_bill_exclude_chip_收款分析')),
        findsOneWidget,
      );
      expect(autoBridge.lastSyncedConfig?.excludedKeywords, ['收款分析']);

      await tester.enterText(excludeInput, '内测跳过词');
      await tester.tap(addExcludeBtn);
      await settle(tester);
      expect(
        find.byKey(const Key('auto_bill_exclude_chip_内测跳过词')),
        findsOneWidget,
      );
      expect(autoBridge.lastSyncedConfig?.excludedKeywords, ['收款分析', '内测跳过词']);

      // Simulate a live capture matching '内测跳过词' -> must be skipped (0 drafts)
      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n内测跳过词咖啡店\n付款 ¥28.00',
          capturedAtMs: 1762860500000,
        ),
      );
      await settle(tester);
      expect(
        await tester.runAsync(
          () => AutoBillService(db, bridge: autoBridge).listDrafts(),
        ),
        isEmpty,
      );

      // Remove '内测跳过词' via InputChip delete callback
      final chipWidget = tester.widget<InputChip>(
        find.byKey(const Key('auto_bill_exclude_chip_内测跳过词')),
      );
      chipWidget.onDeleted!();
      await settle(tester);
      expect(
        find.byKey(const Key('auto_bill_exclude_chip_内测跳过词')),
        findsNothing,
      );
      expect(autoBridge.lastSyncedConfig?.excludedKeywords, ['收款分析']);

      // Inline back button pops sub-page back to root without closing the strategy sheet
      await tester.tap(find.byKey(kTallyInlineBackButtonKey));
      await settle(tester);
      expect(find.byKey(const Key('auto_bill_strategy_sheet')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('auto_bill_excluded_keywords_row')),
          matching: find.text('1 个'),
        ),
        findsOneWidget,
      );

      // Monitored apps inline sub-page: 4 categories (ecommerce 0/5 off by default), flat transparent rows (zero nested boxes or 展开/收起 pills), expand bank to toggle `cmb.pb`, then reset
      final strategySheet = find.byKey(const Key('auto_bill_strategy_sheet'));
      expect(
        find.descendant(
          of: strategySheet,
          matching: find.byType(TallyFormTile),
        ),
        findsNothing,
      );
      expect(
        find.descendant(of: strategySheet, matching: find.text('展开')),
        findsNothing,
      );
      expect(
        find.descendant(of: strategySheet, matching: find.text('收起')),
        findsNothing,
      );
      final sheetScheme = Theme.of(tester.element(strategySheet)).colorScheme;
      final nestedColor = tallyNestedSurfaceColor(sheetScheme);
      final nestedMaterials = tester
          .widgetList<Material>(
            find.descendant(of: strategySheet, matching: find.byType(Material)),
          )
          .where((m) => m.color == nestedColor);
      expect(nestedMaterials, isEmpty);

      final monitoredAppsRow = find.byKey(
        const Key('auto_bill_monitored_apps_section'),
      );
      expect(monitoredAppsRow, findsOneWidget);
      await tester.ensureVisible(monitoredAppsRow);
      await settle(tester);
      await tester.tap(monitoredAppsRow);
      await settle(tester);

      expect(
        tester
            .widget<Text>(
              find.descendant(
                of: find.byKey(const Key('auto_bill_app_category_badge_bank')),
                matching: find.byType(Text),
              ),
            )
            .data,
        '18/18',
      );
      expect(
        tester
            .widget<Text>(
              find.descendant(
                of: find.byKey(
                  const Key('auto_bill_app_category_badge_ecommerce'),
                ),
                matching: find.byType(Text),
              ),
            )
            .data,
        '0/5',
      );

      final bankCategoryRow = find.byKey(
        const Key('auto_bill_app_category_bank'),
      );
      await tester.ensureVisible(bankCategoryRow);
      await settle(tester);
      await tester.tap(bankCategoryRow);
      await settle(tester);

      final cmbToggle = find.byKey(const Key('auto_bill_app_toggle_cmb.pb'));
      await tester.ensureVisible(cmbToggle);
      await settle(tester);
      expect(tester.widget<FilterChip>(cmbToggle).selected, isTrue);
      expect(tester.widget<FilterChip>(cmbToggle).showCheckmark, isFalse);
      final widthBeforeToggle = tester.getSize(cmbToggle).width;
      await tester.tap(cmbToggle);
      await settle(tester);
      expect(tester.widget<FilterChip>(cmbToggle).selected, isFalse);
      expect(
        (tester.getSize(cmbToggle).width - widthBeforeToggle).abs(),
        lessThan(1.0),
      );
      expect(
        tester
            .widget<FilterChip>(
              find.byKey(
                const Key(
                  'auto_bill_app_toggle_com.cmbchina.ccd.pluto.cmbActivity',
                ),
              ),
            )
            .selected,
        isTrue,
      );
      expect(
        autoBridge.lastSyncedConfig?.monitoredPackages,
        isNot(contains('cmb.pb')),
      );

      // Reset monitored apps back to default via live header button so subsequent `cmb.pb` test capture proceeds
      final resetAppsBtn = find.byKey(
        const Key('auto_bill_monitored_apps_reset_button'),
      );
      expect(resetAppsBtn, findsOneWidget);
      await tester.tap(resetAppsBtn);
      await settle(tester);
      expect(
        autoBridge.lastSyncedConfig?.monitoredPackages,
        contains('cmb.pb'),
      );
      expect(
        find.byKey(const Key('auto_bill_monitored_apps_reset_button')),
        findsNothing,
      );

      // Esc pops monitored-apps sub-page back to root without closing strategy sheet
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byKey(const Key('auto_bill_strategy_sheet')), findsOneWidget);
      expect(find.byKey(kTallyInlineBackButtonKey), findsNothing);

      // Switches update live in-place without closing the sheet
      expect(find.text('明细显示待确认提醒横条'), findsOneWidget);
      expect(find.text('首页显示待确认提醒横条'), findsNothing);
      expect(find.textContaining('15 秒内跨通道自动合并防重'), findsNothing);
      final autoConfirmSwitch = find.byKey(
        const Key('auto_bill_auto_confirm_switch'),
      );
      await tester.ensureVisible(autoConfirmSwitch);
      await settle(tester);
      expect(tester.widget<Switch>(autoConfirmSwitch).value, isFalse);
      await tester.tap(autoConfirmSwitch);
      await settle(tester);
      expect(tester.widget<Switch>(autoConfirmSwitch).value, isTrue);
      await tester.tap(autoConfirmSwitch);
      await settle(tester);
      expect(tester.widget<Switch>(autoConfirmSwitch).value, isFalse);

      // Close strategy sheet (no bottom '完成' button; default 800x600 renders centered Dialog with top-right CloseButton) -> overlay warning is visible on status card
      expect(
        find.byKey(const Key('auto_bill_strategy_sheet_done_button')),
        findsNothing,
      );
      expect(find.byType(CloseButton), findsOneWidget);
      Navigator.of(
        tester.element(find.byKey(const Key('auto_bill_strategy_sheet'))),
      ).pop();
      await settle(tester);
      expect(find.byKey(const Key('auto_bill_strategy_sheet')), findsNothing);
      expect(
        find.byKey(const Key('auto_bill_overlay_warning')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('auto_bill_open_overlay_settings_button')),
      );
      await settle(tester);
      expect(autoBridge.openOverlaySettingsCount, 2);

      // Switch to rules tab and add a keyword rule mapping "瑞幸咖啡" -> 招商卡
      await tester.tap(find.byKey(const Key('auto_bill_tab_rules')));
      await settle(tester);
      expect(find.byKey(const Key('auto_bill_rules_empty')), findsOneWidget);
      await tester.tap(find.byKey(const Key('auto_bill_add_rule_button')));
      await settle(tester);

      expect(
        find.byKey(const Key('auto_rule_allow_auto_confirm_switch')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const Key('auto_bill_rule_key_input')),
        '瑞幸咖啡',
      );
      final assetDropdown = find.byKey(
        const Key('auto_bill_rule_asset_dropdown'),
      );
      await tester.ensureVisible(assetDropdown);
      await settle(tester);
      await tester.tap(assetDropdown);
      await settle(tester);
      await tester.tap(find.text('招商卡').last);
      await settle(tester);

      await tester.tap(find.byKey(const Key('auto_bill_rule_save_button')));
      await settle(tester);
      expect(find.text('瑞幸咖啡'), findsOneWidget);
      expect(find.text('待补全目标'), findsOneWidget);

      // Tapping rule card itself opens RuleEditorPanel
      await tester.tap(find.text('瑞幸咖啡'));
      await settle(tester);
      expect(find.byKey(const Key('auto_bill_rule_dialog')), findsOneWidget);
      await tester.tap(find.text('取消'));
      await settle(tester);

      // Ingest a payment event into drafts (maps to 招商卡 via rule), switch to drafts tab, and batch-confirm all
      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          packageName: 'cmb.pb',
          rawText: '【招商银行】您账户于11月11日09:30消费人民币18.50元，商户：瑞幸咖啡',
          capturedAtMs: 1762860600000,
        ),
      );
      await settle(tester);

      await tester.tap(find.byKey(const Key('auto_bill_tab_drafts')));
      await settle(tester);

      expect(find.text('¥18.50'), findsOneWidget);
      expect(
        find.byKey(const Key('auto_bill_confirm_all_drafts_button')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('auto_bill_confirm_all_drafts_button')),
      );
      await settle(tester);

      final records = await tester.runAsync(() => db.select(db.records).get());
      expect(records, hasLength(1));
      expect(records!.single.moneyMinor, BigInt.from(1850));
      expect(records.single.assetId, assetId);

      final updatedCard = await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((t) => t.id.equals(assetId!))).getSingle(),
      );
      expect(updatedCard!.balanceMinor, BigInt.from(48150)); // 500.00 - 18.50

      // ConfirmDraftPanel learn-rule checkbox defaults to false (unchecked),
      // and manually checking it pre-fills the merchant keyword and saves the rule.
      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          packageName: 'com.unionpay',
          rawText: '支付助手：付款成功\n您尾号为2700的银行卡于30日09时46分消费1.00元',
          capturedAtMs: 1762860700000,
        ),
      );
      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n全家便利店\n-¥12.00',
          capturedAtMs: 1762860800000,
        ),
      );
      await settle(tester);
      final pendingDrafts = await tester.runAsync(
        () => AutoBillService(db, bridge: autoBridge).listDrafts(),
      );
      expect(pendingDrafts, hasLength(2));
      final familyDraft = pendingDrafts!.firstWhere(
        (d) => d.primaryRemark == '全家便利店',
      );
      final unionDraft = pendingDrafts.firstWhere(
        (d) => d.accountHint1 == '尾号2700',
      );
      expect(unionDraft.primaryRemark, '');

      // Open edit-confirm dialog by tapping the draft card directly: checkbox defaults to false
      final editFamilyBtn = find.byKey(
        Key('auto_bill_edit_confirm_${familyDraft.id}'),
      );
      await tester.ensureVisible(editFamilyBtn);
      await settle(tester);
      await tester.tap(editFamilyBtn);
      await settle(tester);
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsOneWidget,
      );
      final draftLearnCheckbox = find.byKey(
        const Key('confirm_draft_learn_rule_checkbox'),
      );
      expect(
        tester.widget<CheckboxListTile>(draftLearnCheckbox).value,
        isFalse,
      );
      expect(
        find.byKey(const Key('confirm_draft_rule_keyword_input')),
        findsNothing,
      );
      // Manually check -> reveals keyword input pre-filled with '全家便利店'
      await tester.tap(draftLearnCheckbox);
      await settle(tester);
      expect(tester.widget<CheckboxListTile>(draftLearnCheckbox).value, isTrue);
      expect(
        tester
            .widget<TextField>(
              find.byKey(const Key('confirm_draft_rule_keyword_input')),
            )
            .controller
            ?.text,
        '全家便利店',
      );
      await tester.tap(find.byKey(const Key('confirm_draft_submit_button')));
      await settle(tester);

      final allRules = await tester.runAsync(
        () => AutoBillService(db, bridge: autoBridge).listRules(),
      );
      expect(allRules!.map((r) => r.key), containsAll(['瑞幸咖啡', '全家便利店']));

      await tearDownWidgetDb(
        tester,
        db,
        autoBridge: autoBridge,
        widgetBridge: widgetBridge,
      );
    },
  );

  testWidgets(
    'OcrBillPage (docs/modules/auto-bill-ocr.md R3, R4, ADR-017): mobile defaults to native offline OCR ready; desktop unconfigured shows explicit 未配置',
    (tester) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // Part A: Mobile default -> NativeOfflineOcrProvider ready & offline image recognition
      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge(
        offlineOcrText:
            '2026年11月\n11月10日 09:15\n星巴克\n-32.00\n11月11日 12:10\n麦当劳\n-28.50',
      );
      final widgetBridge = InMemoryAppWidgetBridge();
      final fakeFiles = _FakeImageFileAccess(Uint8List.fromList([1, 2, 3, 4]));

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
            ocrFileAccessProvider.overrideWithValue(fakeFiles),
          ],
          child: const MaterialApp(home: OcrBillPage()),
        ),
      );
      await settle(tester);

      expect(
        find.byKey(const Key('ocr_provider_status_badge')),
        findsOneWidget,
      );
      expect(find.text('本机离线引擎（免费就绪）'), findsOneWidget);

      await tester.tap(find.byKey(const Key('ocr_pick_image_button')));
      await settle(tester);
      expect(autoBridge.offlineOcrCalls, 1);
      expect(find.byKey(const Key('ocr_candidate_0')), findsOneWidget);
      expect(find.byKey(const Key('ocr_candidate_1')), findsOneWidget);

      // Edit first candidate via adaptive candidate editor
      await tester.tap(find.byKey(const Key('ocr_candidate_edit_0')));
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('ocr_edit_amount_input')),
        '35.00',
      );
      await tester.enterText(
        find.byKey(const Key('ocr_edit_remark_input')),
        '星巴克手冲',
      );
      await tester.tap(find.byKey(const Key('ocr_edit_save_button')));
      await settle(tester);

      await tester.tap(find.byKey(const Key('ocr_confirm_batch_button')));
      await settle(tester);

      final records = await tester.runAsync(() => db.select(db.records).get());
      expect(records, hasLength(2));
      expect(records!.map((r) => r.moneyMinor).toSet(), {
        BigInt.from(3500),
        BigInt.from(2850),
      });

      // Part B: Desktop without HTTP/AI config -> explicit ADR-017 "未配置" status badge
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      try {
        final desktopDb = AppDatabase(NativeDatabase.memory());
        final desktopAutoBridge = InMemoryAutoBillBridge();
        final desktopWidgetBridge = InMemoryAppWidgetBridge();
        await tester.pumpWidget(
          ProviderScope(
            key: const ValueKey('desktop-ocr-scope'),
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => desktopDb),
              autoBillBridgeProvider.overrideWithValue(desktopAutoBridge),
              appWidgetBridgeProvider.overrideWithValue(desktopWidgetBridge),
            ],
            child: MaterialApp(
              theme: ThemeData(
                platform: TargetPlatform.linux,
                useMaterial3: true,
              ),
              home: const OcrBillPage(),
            ),
          ),
        );
        await settle(tester);
        expect(find.text('未配置'), findsOneWidget);
        await tester.tap(find.byKey(const Key('ocr_pick_image_button')));
        await settle(tester);
        expect(find.byKey(const Key('ocr_error_banner')), findsOneWidget);
        expect(find.textContaining('OCR 服务未配置'), findsOneWidget);

        await tearDownWidgetDb(
          tester,
          desktopDb,
          autoBridge: desktopAutoBridge,
          widgetBridge: desktopWidgetBridge,
        );
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }

      await autoBridge.dispose();
      await widgetBridge.dispose();
      await tester.runAsync(db.close);
    },
  );

  testWidgets(
    'RecordEditorPage + SmartQuickSheet: colloquial prefill in-place, explicit-only clipboard read, and rule self-learning',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var clipboardReadCalls = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.getData') {
            clipboardReadCalls++;
            return const <String, Object?>{'text': '午饭牛肉面支付宝花了22元'};
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final wechatId = await tester.runAsync(
        () => ledger.createAsset(
          commandId: 'seed-wechat',
          name: '微信零钱',
          initial: Money.parse('200.00'),
        ),
      );
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: const MaterialApp(
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: [Locale('zh'), Locale('en')],
            locale: Locale('zh'),
            home: RecordEditorPage(),
          ),
        ),
      );
      await settle(tester);

      // Zero automatic clipboard reads on RecordEditorPage startup
      expect(clipboardReadCalls, 0);

      final smartBtn = find.byKey(const Key('record_editor_smart_fill_button'));
      expect(smartBtn, findsOneWidget);
      await tester.tap(smartBtn);
      await settle(tester);

      // Still zero clipboard reads on opening SmartQuickSheet
      expect(clipboardReadCalls, 0);
      expect(find.byKey(const Key('smart_quick_sheet')), findsOneWidget);

      // SmartQuickSheet renders input directly without outer Card nesting, and all 3 buttons sit on 1 row
      expect(
        find.ancestor(
          of: find.byKey(const Key('smart_quick_text_input')),
          matching: find.byType(Card),
        ),
        findsNothing,
      );
      final pickRect = tester.getRect(
        find.byKey(const Key('smart_quick_pick_image_button')),
      );
      final pasteRect = tester.getRect(
        find.byKey(const Key('smart_quick_paste_button')),
      );
      final parseRect = tester.getRect(
        find.byKey(const Key('smart_quick_parse_button')),
      );
      expect((pickRect.top - pasteRect.top).abs(), lessThan(2.0));
      expect((pasteRect.top - parseRect.top).abs(), lessThan(2.0));
      expect(find.text('选图识账'), findsOneWidget);
      expect(find.text('粘贴识别'), findsOneWidget);
      expect(find.text('智能识别'), findsOneWidget);
      // Empty input -> TallySoftButton; non-empty input -> accented FilledButton
      expect(
        tester.widget(find.byKey(const Key('smart_quick_parse_button'))),
        isA<TallySoftButton>(),
      );

      await tester.enterText(
        find.byKey(const Key('smart_quick_text_input')),
        '早饭买煎饼微信花了9块5',
      );
      await tester.pump();
      expect(
        tester.widget(find.byKey(const Key('smart_quick_parse_button'))),
        isA<FilledButton>(),
      );
      await tester.tap(find.byKey(const Key('smart_quick_parse_button')));
      await settle(tester);

      expect(find.byKey(const Key('smart_quick_single_card')), findsOneWidget);
      final learnCheck = tester.widget<CheckboxListTile>(
        find.byKey(const Key('smart_quick_learn_rule_toggle')),
      );
      expect(learnCheck.value, isFalse);

      final confirmBtn = find.byKey(const Key('smart_quick_confirm_button'));
      await tester.ensureVisible(confirmBtn);
      await settle(tester);
      await tester.tap(confirmBtn);
      await settle(tester);

      // Default unchecked -> no auto_map rule was created involuntarily
      final autoSvc = AutoBillService(db, bridge: autoBridge);
      expect(await tester.runAsync(autoSvc.listRules), isEmpty);

      // Sheet closed, RecordEditorPage populated in-place with 9.50 & 买煎饼 & 微信零钱
      expect(find.byKey(const Key('smart_quick_sheet')), findsNothing);
      expect(find.text('9.50'), findsWidgets);

      // Save the prefilled record from RecordEditorPage
      await tester.tap(find.byKey(const Key('editor-quick-save-btn')));
      await settle(tester);

      final savedRecords = await tester.runAsync(
        () => db.select(db.records).get(),
      );
      expect(savedRecords, hasLength(1));
      expect(savedRecords!.single.moneyMinor, BigInt.from(950));
      expect(savedRecords.single.assetId, wechatId);
      expect(savedRecords.single.remark, contains('煎饼'));

      // Verify explicit paste button reads clipboard once, learn toggle defaults to false,
      // and manually checking it persists the learned mapping rule on confirm.
      await tester.tap(smartBtn);
      await settle(tester);
      expect(clipboardReadCalls, 0);
      await tester.tap(find.byKey(const Key('smart_quick_paste_button')));
      await settle(tester);
      expect(clipboardReadCalls, 1);
      expect(find.text('22.00'), findsWidgets);
      final pasteLearnCheck = tester.widget<CheckboxListTile>(
        find.byKey(const Key('smart_quick_learn_rule_toggle')),
      );
      expect(pasteLearnCheck.value, isFalse);
      final learnToggleFinder = find.byKey(
        const Key('smart_quick_learn_rule_toggle'),
      );
      await tester.ensureVisible(learnToggleFinder);
      await settle(tester);
      await tester.tap(learnToggleFinder);
      await settle(tester);
      expect(tester.widget<CheckboxListTile>(learnToggleFinder).value, isTrue);
      final confirmBtn2 = find.byKey(const Key('smart_quick_confirm_button'));
      await tester.ensureVisible(confirmBtn2);
      await settle(tester);
      await tester.tap(confirmBtn2);
      await settle(tester);
      final learnedRules = await tester.runAsync(autoSvc.listRules);
      expect(learnedRules, hasLength(1));
      expect(learnedRules!.single.key, contains('牛肉面'));

      await tearDownWidgetDb(
        tester,
        db,
        autoBridge: autoBridge,
        widgetBridge: widgetBridge,
      );
    },
  );

  testWidgets(
    'AutoBillPage on iOS shows Apple Shortcuts card and 3-step guide dialog',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: MaterialApp(
            theme: ThemeData(platform: TargetPlatform.iOS, useMaterial3: true),
            home: const AutoBillPage(initialTab: 'drafts'),
          ),
        ),
      );
      await settle(tester);
      expect(
        find.byKey(const Key('auto_bill_ios_shortcuts_card')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('auto_bill_open_strategy_sheet_button')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('auto_bill_ios_guide_button')));
      await settle(tester);
      expect(
        find.byKey(const Key('auto_bill_ios_guide_dialog')),
        findsOneWidget,
      );
      await tester.tap(find.text('我知道了'));
      await settle(tester);

      // iOS users can also open the strategy settings sheet
      await tester.tap(
        find.byKey(const Key('auto_bill_open_strategy_sheet_button')),
      );
      await settle(tester);
      expect(find.byKey(const Key('auto_bill_strategy_sheet')), findsOneWidget);
      expect(
        find.byKey(const Key('auto_bill_strictness_segment')),
        findsOneWidget,
      );
      Navigator.of(
        tester.element(find.byKey(const Key('auto_bill_strategy_sheet'))),
      ).pop();
      await settle(tester);

      await tearDownWidgetDb(
        tester,
        db,
        autoBridge: autoBridge,
        widgetBridge: widgetBridge,
      );
    },
  );

  testWidgets(
    'HomePage pending drafts banner and TallyIsleApp shared payload / prompt action wiring',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      var closed = false;
      Future<void> closeCleanly() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(() async {
          await autoBridge.dispose();
          await widgetBridge.dispose();
          await db.close();
        });
      }

      addTearDown(closeCleanly);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester, 20);
      expect(find.byType(HomePage), findsOneWidget);
      expect(find.byKey(const Key('home_pending_drafts_banner')), findsNothing);

      // Queue 1 draft via live bridge -> banner appears on HomePage
      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          packageName: 'com.eg.android.AlipayGphone',
          rawText: '支付宝付款 16.80 元 全家便利店',
          capturedAtMs: 1762860000000,
        ),
      );
      await settle(tester, 16);
      expect(
        find.byKey(const Key('home_pending_drafts_banner')),
        findsOneWidget,
      );
      expect(find.text('有 1 笔智能识别账单待确认'), findsOneWidget);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(Scaffold).first),
      );
      final drafts = container.read(autoBillDraftsProvider).value ?? const [];
      expect(drafts, hasLength(1));
      final draftId = drafts.single.id!;

      // Toggling showHomeDraftBanner false hides HomePendingDraftsBanner
      final autoService = container.read(autoBillServiceProvider).requireValue;
      // Run in widget test zone so Drift stream re-queries and follow-up reads advance together.
      // ignore: unawaited_futures
      autoService.saveSettings(
        commandId: 'hide-banner-1',
        settings: const AutoBillSettings(showHomeDraftBanner: false),
      );
      await settle(tester);
      expect(find.byKey(const Key('home_pending_drafts_banner')), findsNothing);

      // Prompt action confirm_draft executes live via TallyIsleApp listener
      autoBridge.simulatePromptAction(
        AutoBillPromptActionEvent(
          action: AutoBillPromptActionKind.confirmDraft,
          draftId: draftId,
          actionAtMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await settle(tester, 16);
      final recordsAfterPrompt = await tester.runAsync(
        () => db.select(db.records).get(),
      );
      expect(recordsAfterPrompt, hasLength(1));
      expect(recordsAfterPrompt!.single.moneyMinor, BigInt.from(1680));

      // Shared text payload routes to /automation/smart-bill and parses automatically
      autoBridge.simulateSharedPayload(
        AutoBillSharedPayload(
          kind: AutoBillSharedPayloadKind.text,
          text: '打车花了26元微信',
          source: 'share',
          receivedAtMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await settle(tester, 16);
      expect(find.byKey(const Key('smart_quick_bill_page')), findsOneWidget);
      expect(find.byKey(const Key('smart_quick_single_card')), findsOneWidget);
      expect(find.text('26.00'), findsWidgets);

      debugPrint('TRACE: before closeCleanly');
      await closeCleanly();
      debugPrint('TRACE: after closeCleanly');
    },
  );

  testWidgets(
    'AutoBillPage 3-Tab Hub: default tab selection (0 empty, 1 with drafts, explicit initialTab, desktop jump, and multi-candidate edit)',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      final autoService = AutoBillService(db, bridge: autoBridge);

      Widget buildApp(
        Widget home, {
        required String scopeKey,
        bool isDesktop = false,
      }) => ProviderScope(
        key: ValueKey(scopeKey),
        retry: (_, _) => null,
        overrides: [
          databaseProvider.overrideWith((ref) async => db),
          autoBillBridgeProvider.overrideWithValue(autoBridge),
          appWidgetBridgeProvider.overrideWithValue(widgetBridge),
        ],
        child: DesktopAdaptiveScope(
          isDesktop: isDesktop,
          child: MaterialApp(home: home),
        ),
      );

      // 1) No drafts -> defaults to index 0 (智能识账)
      await tester.pumpWidget(
        buildApp(const AutoBillPage(), scopeKey: 'tab-empty'),
      );
      await settle(tester);
      expect(find.byKey(const Key('smart_quick_text_input')), findsOneWidget);
      expect(find.byKey(const Key('auto_bill_drafts_empty')), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const Key('auto_bill_tab_drafts')),
          matching: find.text('自动记账'),
        ),
        findsOneWidget,
      );

      // Multi-candidate edit button works inside Tab 0 SmartQuickContent
      await tester.enterText(
        find.byKey(const Key('smart_quick_text_input')),
        '2026年11月\n11月10日 09:15\n星巴克\n-32.00\n11月11日 12:10\n麦当劳\n-28.50',
      );
      await tester.tap(find.byKey(const Key('smart_quick_parse_button')));
      await settle(tester);
      expect(find.byKey(const Key('smart_quick_candidate_0')), findsOneWidget);
      expect(
        find.byKey(const Key('smart_quick_candidate_edit_0')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('smart_quick_candidate_edit_0')));
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('ocr_edit_amount_input')),
        '39.90',
      );
      await tester.tap(find.byKey(const Key('ocr_edit_save_button')));
      await settle(tester);
      expect(find.text('¥39.90'), findsOneWidget);

      // 2) Seed a draft -> fresh AutoBillPage() with no initialTab switches to index 1 (自动记账 (1))
      final seededDraftId = await tester.runAsync(() async {
        final out = await autoService.ingestPaymentTextWithOutcome(
          commandId: 'seed-hub-draft-1',
          rawText: '微信支付收款 23.50 元 便利蜂',
          dispatchPrompt: false,
        );
        return out.draftId!;
      });
      await tester.pumpWidget(
        buildApp(const AutoBillPage(), scopeKey: 'tab-has-drafts'),
      );
      await settle(tester);
      expect(
        find.descendant(
          of: find.byKey(const Key('auto_bill_tab_drafts')),
          matching: find.text('自动记账 (1)'),
        ),
        findsOneWidget,
      );
      expect(find.text('待确认账单（1）'), findsOneWidget);
      expect(find.text('清空全部'), findsOneWidget);
      expect(find.text('¥23.50'), findsOneWidget);
      expect(
        find.byKey(const Key('auto_bill_confirm_all_drafts_button')),
        findsOneWidget,
      );
      // Inbox-first: pending draft card must appear above the fold (dy < 300 on 390x844)
      final draftCardTopLeft = tester.getTopLeft(
        find.byKey(Key('auto_bill_draft_$seededDraftId')),
      );
      expect(draftCardTopLeft.dy, lessThan(300));

      // 3) Explicit initialTab overrides default: 'smart', 'drafts', 'rules'
      await tester.pumpWidget(
        buildApp(
          const AutoBillPage(initialTab: 'smart'),
          scopeKey: 'tab-explicit-smart',
        ),
      );
      await settle(tester);
      expect(find.byKey(const Key('smart_quick_text_input')), findsOneWidget);

      await tester.pumpWidget(
        buildApp(
          const AutoBillPage(initialTab: 'rules'),
          scopeKey: 'tab-explicit-rules',
        ),
      );
      await settle(tester);
      expect(
        find.byKey(const Key('auto_bill_add_rule_button')),
        findsOneWidget,
      );

      // 4) Desktop Tab 1 omits _DesktopAutoBillBanner and exposes strategy settings in AppBar actions
      tester.view.physicalSize = const Size(1280, 800);
      await tester.pumpWidget(
        buildApp(
          const AutoBillPage(initialTab: 'drafts'),
          scopeKey: 'tab-desktop-drafts',
          isDesktop: true,
        ),
      );
      await settle(tester);
      expect(find.byKey(const Key('auto_bill_desktop_banner')), findsNothing);
      expect(
        find.byKey(const Key('auto_bill_desktop_paste_button')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('auto_bill_open_strategy_sheet_button')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('auto_bill_open_strategy_sheet_button')),
      );
      await settle(tester);
      expect(find.byKey(const Key('auto_bill_strategy_sheet')), findsOneWidget);
      Navigator.of(
        tester.element(find.byKey(const Key('auto_bill_strategy_sheet'))),
      ).pop();
      await settle(tester);

      await tearDownWidgetDb(
        tester,
        db,
        autoBridge: autoBridge,
        widgetBridge: widgetBridge,
      );
    },
  );

  testWidgets(
    'AutoBillPage live refreshes notification, accessibility, and overlay permission statuses on AppLifecycleState.resumed',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge(
        status: const AccessibilityBridgeStatus.android(enabled: false),
        notificationListenerStatus:
            const AutoBillPermissionStatus.notificationListener(enabled: false),
        overlayStatus: const AutoBillPermissionStatus.overlay(granted: false),
      );
      final widgetBridge = InMemoryAppWidgetBridge();

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: const MaterialApp(home: AutoBillPage(initialTab: 'drafts')),
        ),
      );
      await settle(tester);

      // Enable overlay prompt mode via inline sub-page in strategy sheet, then close sheet to verify status card warning
      await tester.tap(
        find.byKey(const Key('auto_bill_open_strategy_sheet_button')),
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('auto_bill_prompt_mode_segment')));
      await settle(tester);
      await tester.tap(find.text('底部悬浮窗'));
      await settle(tester);
      Navigator.of(
        tester.element(find.byKey(const Key('auto_bill_strategy_sheet'))),
      ).pop();
      await settle(tester);

      expect(
        find.descendant(
          of: find.byKey(const Key('auto_bill_notif_status_badge')),
          matching: find.text('未开启'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('auto_bill_status_badge')),
          matching: find.text('未开启'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('auto_bill_overlay_warning')),
        findsOneWidget,
      );

      // Simulate user granting all 3 permissions in system settings and returning to app
      autoBridge.notificationListenerStatus =
          const AutoBillPermissionStatus.notificationListener(enabled: true);
      autoBridge.status = const AccessibilityBridgeStatus.android(
        enabled: true,
      );
      autoBridge.overlayStatus = const AutoBillPermissionStatus.overlay(
        granted: true,
      );

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester);

      expect(
        find.descendant(
          of: find.byKey(const Key('auto_bill_notif_status_badge')),
          matching: find.text('已开启'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('auto_bill_status_badge')),
          matching: find.text('已开启'),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('auto_bill_overlay_warning')), findsNothing);

      await tearDownWidgetDb(
        tester,
        db,
        autoBridge: autoBridge,
        widgetBridge: widgetBridge,
      );
    },
  );

  testWidgets(
    'Zero RenderBox overflow and zero label truncation at 360x640 (1.2x text scale) and 1280x800 across AutoBillPage, OcrAiSettingsPage, draft confirm, and rule editor',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      ThemeData buildGuardTheme({required bool isDesktop}) {
        final scheme = ColorScheme.fromSeed(seedColor: const Color(0xFF2E7D6B));
        return ThemeData(
          colorScheme: scheme,
          useMaterial3: true,
          platform: isDesktop ? TargetPlatform.linux : TargetPlatform.android,
          cardTheme: tallyCardTheme(scheme),
          inputDecorationTheme: tallyInputDecorationTheme(
            scheme,
            isDesktop: isDesktop,
          ),
          chipTheme: tallyChipTheme(scheme, isDesktop: isDesktop),
          segmentedButtonTheme: tallySegmentedButtonTheme(
            scheme,
            isDesktop: isDesktop,
          ),
          filledButtonTheme: tallyPrimaryButtonTheme(
            scheme,
            isDesktop: isDesktop,
          ),
          outlinedButtonTheme: tallySoftOutlinedButtonTheme(
            scheme,
            isDesktop: isDesktop,
          ),
          textButtonTheme: tallyTextButtonTheme(scheme),
        );
      }

      void expectZeroOverflowAndZeroTruncation(String scene) {
        expect(tester.takeException(), isNull, reason: '$scene exception');

        // 1. Every TextField's labelText / label widget must fit without truncation
        for (final tfElement in find.byType(TextField).evaluate()) {
          final tf = tfElement.widget as TextField;
          final tfRect = tester.getRect(find.byWidget(tf));
          final labelText = tf.decoration?.labelText;
          if (labelText != null && labelText.isNotEmpty) {
            final labelFinder = find.descendant(
              of: find.byWidget(tf),
              matching: find.text(labelText),
            );
            for (final textEl in labelFinder.evaluate()) {
              final ro = textEl.renderObject;
              if (ro is RenderParagraph) {
                expect(
                  ro.didExceedMaxLines,
                  isFalse,
                  reason: '$scene TextField label "$labelText" truncated',
                );
              }
            }
          }
          final labelWidget = tf.decoration?.label;
          if (labelWidget != null) {
            final labelTexts = find.descendant(
              of: find.byWidget(labelWidget),
              matching: find.byType(Text),
            );
            for (final textEl in labelTexts.evaluate()) {
              final ro = textEl.renderObject;
              if (ro is RenderParagraph) {
                expect(
                  ro.didExceedMaxLines,
                  isFalse,
                  reason:
                      '$scene TextField custom label "${(textEl.widget as Text).data}" truncated',
                );
              }
              final r = tester.getRect(find.byWidget(textEl.widget));
              expect(
                r.right,
                lessThanOrEqualTo(tfRect.right + 0.5),
                reason: '$scene TextField custom label exceeds field right',
              );
            }
          }
        }

        // 2. Every TallySelectField's label must fit without truncation
        final selectFinder = find.byWidgetPredicate(
          (w) => w.runtimeType.toString().startsWith('TallySelectField'),
        );
        for (final sfElement in selectFinder.evaluate()) {
          final dynamic sf = sfElement.widget;
          final String? label = sf.label as String?;
          if (label == null || label.isEmpty) continue;
          final labelFinder = find.descendant(
            of: find.byWidget(sfElement.widget),
            matching: find.text(label),
          );
          for (final textEl in labelFinder.evaluate()) {
            final ro = textEl.renderObject;
            if (ro is RenderParagraph) {
              expect(
                ro.didExceedMaxLines,
                isFalse,
                reason: '$scene TallySelectField label "$label" truncated',
              );
            }
          }
        }

        // 3. Every Tab, SegmentedButton, FilledButton, TallySoftButton, and AppBar text must not truncate
        final chromeRoots = <Finder>[
          find.byType(AppBar),
          find.byType(TabBar),
          find.byWidgetPredicate(
            (w) => w.runtimeType.toString().startsWith('SegmentedButton'),
          ),
          find.byType(FilledButton),
          find.byType(TallySoftButton),
        ];
        for (final root in chromeRoots) {
          final texts = find.descendant(of: root, matching: find.byType(Text));
          for (final textEl in texts.evaluate()) {
            final ro = textEl.renderObject;
            if (ro is RenderParagraph) {
              expect(
                ro.didExceedMaxLines,
                isFalse,
                reason:
                    '$scene control label "${(textEl.widget as Text).data}" truncated',
              );
            }
          }
        }
      }

      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final autoBridge = InMemoryAutoBillBridge(
        status: const AccessibilityBridgeStatus.android(enabled: false),
        notificationListenerStatus:
            const AutoBillPermissionStatus.notificationListener(enabled: true),
        overlayStatus: const AutoBillPermissionStatus.overlay(granted: false),
      );
      final widgetBridge = InMemoryAppWidgetBridge();
      final autoService = AutoBillService(db, bridge: autoBridge);

      late final int draftId;
      await tester.runAsync(() async {
        await ledger.createAsset(
          commandId: 'geo-asset-1',
          name: '招商银行储蓄卡',
          initial: Money.parse('3000.00'),
        );
        await autoService.saveSettings(
          commandId: 'geo-settings-1',
          settings: const AutoBillSettings(
            promptMode: AutoBillPromptMode.overlay,
          ),
        );
        final out = await autoService.ingestPaymentTextWithOutcome(
          commandId: 'geo-draft-1',
          rawText: '微信支付收款 18.50 元 瑞幸咖啡',
          dispatchPrompt: false,
        );
        draftId = out.draftId!;
      });

      const viewports = <(String, Size, double, bool)>[
        ('mobile-360x640-1.2x', Size(360, 640), 1.2, false),
        ('desktop-1280x800-1.0x', Size(1280, 800), 1.0, true),
      ];

      for (final (vpName, vpSize, textScale, isDesktop) in viewports) {
        tester.view.physicalSize = vpSize;
        tester.view.devicePixelRatio = 1.0;

        Widget mountScene(Widget child, String name) => ProviderScope(
          key: ValueKey('$vpName-$name'),
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: DesktopAdaptiveScope(
            isDesktop: isDesktop,
            child: MaterialApp(
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              supportedLocales: const [Locale('zh'), Locale('en')],
              locale: const Locale('zh'),
              theme: buildGuardTheme(isDesktop: isDesktop),
              builder: (context, appChild) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: TextScaler.linear(textScale)),
                child: appChild!,
              ),
              home: child,
            ),
          ),
        );

        // A) OcrAiSettingsPage with HTTP OCR + AI fields expanded + custom config
        await tester.pumpWidget(
          mountScene(
            const OcrAiSettingsPage(
              initialOcr: OcrEndpointConfig(
                mode: OcrModePreference.customHttp,
                endpointUrl: 'https://ocr.example.com/v1/recognize',
              ),
              initialAi: AiBillParserConfig(
                enabled: true,
                baseUrl: 'https://api.deepseek.com/v1',
                model: 'deepseek-chat',
              ),
            ),
            'ocr-settings',
          ),
        );
        await settle(tester);
        expectZeroOverflowAndZeroTruncation('$vpName OcrAiSettingsPage');

        // B) AutoBillPage Tab 0 (single candidate + multi-candidate responsive layout)
        await tester.pumpWidget(
          mountScene(const AutoBillPage(initialTab: 'smart'), 'hub-smart'),
        );
        await settle(tester);
        expectZeroOverflowAndZeroTruncation('$vpName AutoBillPage(smart)');
        // Single-line compact OcrProviderStatusCard strip + single-row 3-button bar
        final statusCardRect = tester.getRect(
          find.byKey(const Key('ocr_provider_status_card')),
        );
        expect(statusCardRect.height, lessThanOrEqualTo(64.0));
        expect(find.textContaining('本机离线识图引擎开箱即用'), findsNothing);
        final hubPickRect = tester.getRect(
          find.byKey(const Key('smart_quick_pick_image_button')),
        );
        final hubPasteRect = tester.getRect(
          find.byKey(const Key('smart_quick_paste_button')),
        );
        final hubParseRect = tester.getRect(
          find.byKey(const Key('smart_quick_parse_button')),
        );
        expect((hubPickRect.top - hubPasteRect.top).abs(), lessThan(2.0));
        expect((hubPasteRect.top - hubParseRect.top).abs(), lessThan(2.0));

        await tester.enterText(
          find.byKey(const Key('smart_quick_text_input')),
          '早饭买煎饼微信花了9块5',
        );
        await tester.tap(find.byKey(const Key('smart_quick_parse_button')));
        await settle(tester);
        expectZeroOverflowAndZeroTruncation(
          '$vpName AutoBillPage(smart-single)',
        );

        final catBox = tester.getRect(
          find.byKey(const Key('smart_quick_category_dropdown')),
        );
        final assetBox = tester.getRect(
          find.byKey(const Key('smart_quick_asset_dropdown')),
        );
        if (!isDesktop) {
          // On 360dp (< 440), selectors stack vertically in a Column
          expect(assetBox.top, greaterThanOrEqualTo(catBox.bottom));
        } else {
          // On 1280dp (>= 440), selectors sit side-by-side in a Row
          expect((assetBox.top - catBox.top).abs(), lessThan(4.0));
          expect(assetBox.left, greaterThan(catBox.right));
        }

        await tester.enterText(
          find.byKey(const Key('smart_quick_text_input')),
          '2026年11月\n11月10日 09:15\n星巴克\n-32.00\n11月11日 12:10\n麦当劳\n-28.50',
        );
        await tester.tap(find.byKey(const Key('smart_quick_parse_button')));
        await settle(tester);
        expectZeroOverflowAndZeroTruncation(
          '$vpName AutoBillPage(smart-multi)',
        );

        // C) AutoBillPage Tab 1 + StrategySettings adaptive sheet/dialog + ConfirmDraft adaptive sheet/dialog
        await tester.tap(find.byKey(const Key('auto_bill_tab_drafts')));
        await settle(tester);
        expectZeroOverflowAndZeroTruncation('$vpName AutoBillPage(drafts)');

        await tester.tap(
          find.byKey(const Key('auto_bill_open_strategy_sheet_button')),
        );
        await settle(tester);
        expect(
          find.byKey(const Key('auto_bill_strategy_sheet')),
          findsOneWidget,
        );
        if (isDesktop) {
          expect(find.byType(Dialog), findsOneWidget);
          expect(find.byType(BottomSheet), findsNothing);
          final dialogCenter = tester.getCenter(find.byType(Dialog));
          final closeCenter = tester.getCenter(
            find.descendant(
              of: find.byType(Dialog),
              matching: find.byType(CloseButton),
            ),
          );
          expect(closeCenter.dx, greaterThan(dialogCenter.dx));
        } else {
          expect(find.byType(BottomSheet), findsOneWidget);
          expect(find.byType(CloseButton), findsNothing);
        }
        expectZeroOverflowAndZeroTruncation('$vpName StrategySettingsSheet');
        // Verify inline sub-page renders with zero overflow and pops back via back button without closing modal
        await tester.tap(find.byKey(const Key('auto_bill_strictness_segment')));
        await settle(tester);
        expectZeroOverflowAndZeroTruncation(
          '$vpName StrategySettingsSheet(strictness)',
        );
        await tester.tap(find.byKey(kTallyInlineBackButtonKey));
        await settle(tester);
        expect(
          find.byKey(const Key('auto_bill_strategy_sheet')),
          findsOneWidget,
        );
        Navigator.of(
          tester.element(find.byKey(const Key('auto_bill_strategy_sheet'))),
        ).pop();
        await settle(tester);

        final editDraftBtn = find.byKey(Key('auto_bill_edit_confirm_$draftId'));
        final draftsListScrollable = find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          editDraftBtn,
          160,
          scrollable: draftsListScrollable,
        );
        await settle(tester);
        await tester.tap(editDraftBtn);
        await settle(tester);
        expect(
          find.byKey(const Key('auto_bill_confirm_draft_dialog')),
          findsOneWidget,
        );
        if (isDesktop) {
          expect(find.byType(Dialog), findsOneWidget);
          expect(find.byType(BottomSheet), findsNothing);
        } else {
          expect(find.byType(BottomSheet), findsOneWidget);
        }
        expectZeroOverflowAndZeroTruncation('$vpName ConfirmDraftPanel');
        await tester.tap(find.text('取消'));
        await settle(tester);

        // D) AutoBillPage Tab 2 + RuleEditor adaptive sheet/dialog
        await tester.tap(find.byKey(const Key('auto_bill_tab_rules')));
        await settle(tester);
        expectZeroOverflowAndZeroTruncation('$vpName AutoBillPage(rules)');

        await tester.tap(find.byKey(const Key('auto_bill_add_rule_button')));
        await settle(tester);
        expect(find.byKey(const Key('auto_bill_rule_dialog')), findsOneWidget);
        if (isDesktop) {
          expect(find.byType(Dialog), findsOneWidget);
          expect(find.byType(BottomSheet), findsNothing);
        } else {
          expect(find.byType(BottomSheet), findsOneWidget);
        }
        expectZeroOverflowAndZeroTruncation('$vpName RuleEditorPanel');
        await tester.tap(find.text('取消'));
        await settle(tester);

        // E) CustomRegexRulesPanel + editor + live sandbox tester
        await tester.tap(
          find.byKey(const Key('auto_bill_custom_regex_button')),
        );
        await settle(tester);
        expect(
          find.byKey(const Key('custom_regex_rules_sheet')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('custom_regex_template_0')));
        await settle(tester);
        await tester.enterText(
          find.byKey(const Key('custom_regex_sample_input')),
          '【鄞州银行】您尾号8899卡于12月04日消费36.50元，商户：老娘舅',
        );
        await settle(tester);
        expectZeroOverflowAndZeroTruncation('$vpName CustomRegexRulesSheet');
        final cancelRegexEditBtn = find.byKey(
          const Key('custom_regex_cancel_edit_button'),
        );
        await tester.ensureVisible(cancelRegexEditBtn);
        await settle(tester);
        await tester.tap(cancelRegexEditBtn);
        await settle(tester);
        expect(
          find.byKey(const Key('custom_regex_sheet_done_button')),
          findsNothing,
        );
        Navigator.of(
          tester.element(find.byKey(const Key('custom_regex_rules_sheet'))),
        ).pop();
        await settle(tester);
      }

      await tearDownWidgetDb(
        tester,
        db,
        autoBridge: autoBridge,
        widgetBridge: widgetBridge,
      );
    },
  );

  testWidgets(
    'AutoBill & SmartQuick pickers: unified RecordEditorPage account picker (AssetIconAvatar, subtitle, picker-account-row) and CategoryIconAvatar in fields & sheets',
    (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      final autoService = AutoBillService(db, bridge: autoBridge);

      late final int cardId;
      late final int creditId;
      late final int draftId;
      await tester.runAsync(() async {
        cardId = await ledger.createAsset(
          commandId: 'picker-test-card',
          name: '招商储蓄卡',
          initial: Money.parse('1200.50'),
        );
        creditId = await ledger.createAsset(
          commandId: 'picker-test-credit',
          name: '花呗信用',
          type: AssetType.credit,
          initial: Money.parse('-88.00'),
          limit: Money.parse('5000.00'),
        );
        final out = await autoService.ingestPaymentTextWithOutcome(
          commandId: 'picker-test-draft',
          rawText: '微信支付付款 25.00 元 瑞幸咖啡',
          dispatchPrompt: false,
        );
        draftId = out.draftId!;
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: const MaterialApp(
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: [Locale('zh'), Locale('en')],
            locale: Locale('zh'),
            home: AutoBillPage(initialTab: 'smart'),
          ),
        ),
      );
      await settle(tester);

      // 1) SmartQuickContent: CategoryIconAvatar + unified account picker
      await tester.enterText(
        find.byKey(const Key('smart_quick_text_input')),
        '早饭买煎饼花了9块5',
      );
      await tester.tap(find.byKey(const Key('smart_quick_parse_button')));
      await settle(tester);

      final smartCatField = find.byKey(
        const Key('smart_quick_category_dropdown'),
      );
      expect(smartCatField, findsOneWidget);
      expect(
        find.descendant(
          of: smartCatField,
          matching: find.byType(CategoryIconAvatar),
        ),
        findsOneWidget,
      );

      await tester.ensureVisible(smartCatField);
      await settle(tester);
      await tester.tap(smartCatField);
      await settle(tester);
      expect(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(CategoryIconAvatar),
        ),
        findsWidgets,
      );
      await tester.tap(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('购物'),
        ),
      );
      await settle(tester);
      expect(
        find.descendant(of: smartCatField, matching: find.text('购物')),
        findsOneWidget,
      );

      final smartAssetField = find.byKey(
        const Key('smart_quick_asset_dropdown'),
      );
      await tester.ensureVisible(smartAssetField);
      await settle(tester);
      await tester.tap(smartAssetField);
      await settle(tester);

      final smartPickerSheet = find.byType(BottomSheet);
      expect(smartPickerSheet, findsOneWidget);
      expect(
        find.descendant(
          of: smartPickerSheet,
          matching: find.byType(AssetIconAvatar),
        ),
        findsNWidgets(2),
      );
      expect(
        find.byKey(ValueKey('picker-account-row-$cardId')),
        findsOneWidget,
      );
      expect(
        find.byKey(ValueKey('picker-account-row-$creditId')),
        findsOneWidget,
      );
      expect(find.text('CNY · 1200.50'), findsOneWidget);
      expect(find.text('信用账户 · CNY · -88.00'), findsOneWidget);

      await tester.tap(find.byKey(ValueKey('picker-account-row-$cardId')));
      await settle(tester);
      expect(
        find.descendant(of: smartAssetField, matching: find.text('招商储蓄卡')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: smartAssetField,
          matching: find.byType(AssetIconAvatar),
        ),
        findsOneWidget,
      );

      // 2) _ConfirmDraftPanel: CategoryIconAvatar + unified account picker
      await tester.tap(find.byKey(const Key('auto_bill_tab_drafts')));
      await settle(tester);
      final editDraftBtn = find.byKey(Key('auto_bill_edit_confirm_$draftId'));
      await tester.ensureVisible(editDraftBtn);
      await settle(tester);
      await tester.tap(editDraftBtn);
      await settle(tester);

      final confirmPanel = find.byKey(
        const Key('auto_bill_confirm_draft_dialog'),
      );
      expect(confirmPanel, findsOneWidget);
      final confirmCatField = find.descendant(
        of: confirmPanel,
        matching: find.byType(TallySelectField<int>),
      );
      expect(
        find.descendant(
          of: confirmCatField,
          matching: find.byType(CategoryIconAvatar),
        ),
        findsOneWidget,
      );
      await tester.ensureVisible(confirmCatField);
      await settle(tester);
      await tester.tap(confirmCatField);
      await settle(tester);
      final catSheet = find.byType(BottomSheet).last;
      expect(
        find.descendant(
          of: catSheet,
          matching: find.byType(CategoryIconAvatar),
        ),
        findsWidgets,
      );
      await tester.tap(
        find.descendant(of: catSheet, matching: find.text('餐饮')),
      );
      await settle(tester);

      final confirmAssetField = find.descendant(
        of: confirmPanel,
        matching: find.byType(TallyAccountSelectField),
      );
      await tester.ensureVisible(confirmAssetField);
      await settle(tester);
      await tester.tap(confirmAssetField);
      await settle(tester);

      final confirmPickerSheet = find.byType(BottomSheet).last;
      expect(
        find.descendant(
          of: confirmPickerSheet,
          matching: find.byType(AssetIconAvatar),
        ),
        findsNWidgets(2),
      );
      expect(
        find.byKey(ValueKey('picker-account-row-$creditId')),
        findsOneWidget,
      );
      expect(find.text('信用账户 · CNY · -88.00'), findsOneWidget);
      expect(
        find.descendant(of: confirmPickerSheet, matching: find.text('不选账户')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(ValueKey('picker-account-row-$creditId')));
      await settle(tester);
      expect(
        find.descendant(of: confirmAssetField, matching: find.text('花呗信用')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: confirmAssetField,
          matching: find.byType(AssetIconAvatar),
        ),
        findsOneWidget,
      );

      await tester.tap(
        find.descendant(of: confirmPanel, matching: find.text('取消')),
      );
      await settle(tester);

      // 3) _RuleEditorPanel: CategoryIconAvatar + unified account picker
      await tester.tap(find.byKey(const Key('auto_bill_tab_rules')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('auto_bill_add_rule_button')));
      await settle(tester);

      final rulePanel = find.byKey(const Key('auto_bill_rule_dialog'));
      expect(rulePanel, findsOneWidget);

      final ruleCatField = find.byKey(
        const Key('auto_bill_rule_category_dropdown'),
      );
      await tester.ensureVisible(ruleCatField);
      await settle(tester);
      await tester.tap(ruleCatField);
      await settle(tester);
      final ruleCatSheet = find.byType(BottomSheet).last;
      expect(
        find.descendant(
          of: ruleCatSheet,
          matching: find.byType(CategoryIconAvatar),
        ),
        findsWidgets,
      );
      expect(
        find.descendant(of: ruleCatSheet, matching: find.text('不指定分类')),
        findsOneWidget,
      );
      await tester.tap(
        find.descendant(of: ruleCatSheet, matching: find.text('餐饮')),
      );
      await settle(tester);
      expect(
        find.descendant(
          of: ruleCatField,
          matching: find.byType(CategoryIconAvatar),
        ),
        findsOneWidget,
      );

      final ruleAssetField = find.byKey(
        const Key('auto_bill_rule_asset_dropdown'),
      );
      await tester.ensureVisible(ruleAssetField);
      await settle(tester);
      await tester.tap(ruleAssetField);
      await settle(tester);

      final rulePickerSheet = find.byType(BottomSheet).last;
      expect(
        find.descendant(
          of: rulePickerSheet,
          matching: find.byType(AssetIconAvatar),
        ),
        findsNWidgets(2),
      );
      expect(
        find.byKey(ValueKey('picker-account-row-$cardId')),
        findsOneWidget,
      );
      expect(find.text('CNY · 1200.50'), findsOneWidget);
      expect(
        find.descendant(of: rulePickerSheet, matching: find.text('不指定账户')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(ValueKey('picker-account-row-$cardId')));
      await settle(tester);
      expect(
        find.descendant(of: ruleAssetField, matching: find.text('招商储蓄卡')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: ruleAssetField,
          matching: find.byType(AssetIconAvatar),
        ),
        findsOneWidget,
      );

      await tester.tap(
        find.descendant(of: rulePanel, matching: find.text('取消')),
      );
      await settle(tester);

      await tearDownWidgetDb(
        tester,
        db,
        autoBridge: autoBridge,
        widgetBridge: widgetBridge,
      );
    },
  );

  testWidgets(
    'Audit fixes F-03, F-04, F-10, F-11, F-14, F-16: root lifecycle dedup, transfer/cross-book rule editor, draft discount clear, in-app undo, picker privacy masks & modal manager navigation, and cascading parent isHide',
    (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      final autoService = AutoBillService(
        db,
        ledgerService: ledger,
        bridge: autoBridge,
      );

      late final int walletId;
      late final int bankId;
      late final int hiddenSingleId;
      late final int book2Id;
      late final int transferRuleId;
      late final int discountDraftId;
      late final String autoRecId;
      await tester.runAsync(() async {
        walletId = await ledger.createAsset(
          commandId: 'f-wallet',
          name: '微信零钱',
          initial: Money.parse('500.00'),
        );
        bankId = await ledger.createAsset(
          commandId: 'f-bank',
          name: '招行储蓄卡',
          initial: Money.parse('2000.00'),
        );
        hiddenSingleId = await ledger.createAsset(
          commandId: 'f-secret',
          name: '私房钱账户',
          initial: Money.parse('8888.88'),
        );
        book2Id = await db
            .into(db.accountBooks)
            .insert(
              AccountBooksCompanion.insert(
                id: const Value(2),
                name: '副业账本',
                sort: const Value(2),
                createDate: 1762845000000,
              ),
            );

        // F-11: Hide single account `hiddenSingleId` in AssetListDisplayPrefs
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs(
                  hiddenAmountAssetIds: {hiddenSingleId},
                ).encode(),
              ),
            );

        // F-14: Hidden top-level category with unhidden child
        final hiddenParent = await db
            .into(db.recordCategories)
            .insert(
              RecordCategoriesCompanion.insert(
                accountBookId: 1,
                name: '归档大类',
                type: RecordType.expense,
                isHide: const Value(true),
              ),
            );
        await db
            .into(db.recordCategories)
            .insert(
              RecordCategoriesCompanion.insert(
                accountBookId: 1,
                parentCatId: Value(hiddenParent),
                name: '泄漏子类',
                type: RecordType.expense,
                isHide: const Value(false),
              ),
            );

        // F-04: Transfer rule belonging to Book 2
        transferRuleId = await autoService.saveRule(
          commandId: 'f-transfer-rule',
          key: '零钱提现工行',
          info: AutoMapInfo(
            recordType: RecordType.transfer,
            mapAssetId: walletId,
            toAssetId: bankId,
            bookId: book2Id,
            allowAutoConfirm: true,
          ),
        );

        // F-16: Auto-confirmed bill for in-app undo section
        final cats = await (db.select(
          db.recordCategories,
        )..where((t) => t.accountBookId.equals(1))).get();
        final expCat = filterVisibleCategories(
          cats,
          type: RecordType.expense,
        ).first;
        await autoService.saveSettings(
          commandId: 'f-settings',
          settings: const AutoBillSettings(autoConfirmMatchedRules: true),
        );
        await autoService.saveRule(
          commandId: 'f-coffee-rule',
          key: 'Manner咖啡',
          info: AutoMapInfo(
            recordType: RecordType.expense,
            mapCategoryId: expCat.id,
            mapAssetId: walletId,
            bookId: 1,
            allowAutoConfirm: true,
          ),
        );
        final autoOut = await autoService.ingestPaymentTextWithOutcome(
          commandId: 'f-auto-confirm',
          rawText: '微信支付\nManner咖啡\n-¥20.00',
          packageName: 'com.tencent.mm',
          channel: 'notification',
          dispatchPrompt: false,
        );
        autoRecId = autoOut.recordId!;

        // F-10: Pending draft with discount
        final discOut = await autoService.ingestPaymentTextWithOutcome(
          commandId: 'f-disc-draft',
          rawText: '微信支付\n付款成功\n收款方：面包新语\n订单金额：¥30.00\n立减：¥5.00\n实付金额：¥25.00',
          packageName: 'com.tencent.mm',
          allowAutoConfirm: false,
          dispatchPrompt: false,
        );
        discountDraftId = discOut.draftId!;
      });

      // F-14 check on buildCategorySelectOptions
      final book1Cats = await tester.runAsync(
        () => (db.select(
          db.recordCategories,
        )..where((t) => t.accountBookId.equals(1))).get(),
      );
      final opts = buildCategorySelectOptions(book1Cats!);
      expect(opts.map((o) => o.label), isNot(contains(contains('泄漏子类'))));

      // Mount AutoBillPage inside TallyRootAutoBillLifecycleScope (F-03)
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWith((_) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: const TallyRootAutoBillLifecycleScope(
            child: MaterialApp(
              locale: Locale('zh'),
              supportedLocales: [Locale('zh'), Locale('en')],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              home: AutoBillPage(initialTab: 'drafts'),
            ),
          ),
        ),
      );
      await settle(tester);

      // F-03: Because TallyRootAutoBillLifecycleScope is active, AutoBillPage itself
      // must NOT subscribe a duplicate live listener on `autoBridge`.
      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n不应该由子页重复消费\n-¥11.00',
          capturedAtMs: 1762846999000,
          channel: 'notification',
        ),
      );
      await settle(tester);
      expect(find.textContaining('不应该由子页重复消费'), findsNothing);

      // F-10: Open ConfirmDraftPanel on discountDraftId -> clear discount & set net amount 25.00
      final editDraftFinder = find.byKey(
        Key('auto_bill_edit_confirm_$discountDraftId'),
      );
      final draftsScroll = find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        editDraftFinder,
        150,
        scrollable: draftsScroll,
      );
      await settle(tester);
      await tester.tap(editDraftFinder);
      await settle(tester);
      expect(
        find.byKey(const Key('confirm_draft_discount_input')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const Key('confirm_draft_amount_input')),
        '25.00',
      );
      await tester.enterText(
        find.byKey(const Key('confirm_draft_discount_input')),
        '',
      );

      // F-11: Open account picker inside ConfirmDraftPanel modal sheet -> verify single-account `***` mask
      await tester.tap(find.text('资金账户'));
      await settle(tester);
      expect(
        find.text('CNY · 500.00'),
        findsNothing,
      ); // Manner咖啡 took 20 -> 480.00
      expect(find.text('CNY · 480.00'), findsOneWidget);
      expect(find.text('CNY · ***'), findsOneWidget);
      expect(find.textContaining('8888.88'), findsNothing);

      // F-11: Tap '管理账户' inside modal sheet -> AssetsPage(standaloneManagement: true) opens ON TOP
      await tester.tap(find.byKey(const Key('manage-assets-sheet-btn')));
      await settle(tester);
      expect(find.byType(AssetsPage), findsOneWidget);
      Navigator.of(tester.element(find.byType(AssetsPage))).pop();
      await settle(tester);

      // Enable global hideAssetMoney -> all accounts in picker show `***`
      await tester.runAsync(() async {
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: appSettingsPreferenceKey,
                value: AppSettings.defaults
                    .copyWith(hideAssetMoney: true)
                    .encode(),
              ),
            );
      });
      await settle(tester);
      await tester.tap(find.text('资金账户'));
      await settle(tester);
      expect(find.text('CNY · 480.00'), findsNothing);
      expect(find.text('CNY · 2000.00'), findsNothing);
      expect(find.text('CNY · ***'), findsWidgets);
      await tester.tap(find.byKey(ValueKey('picker-account-row-$bankId')));
      await settle(tester);

      // Submit draft confirmation -> booked at exact 25.00 (no double discount subtraction!)
      await tester.tap(find.byKey(const Key('confirm_draft_submit_button')));
      await settle(tester);
      final bankAfter = await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((t) => t.id.equals(bankId))).getSingle(),
      );
      expect(bankAfter!.balanceMinor, BigInt.from(197500));

      // F-16: In-app undo of recent auto-confirmed bill restores it to pending drafts!
      final undoBtn = find.byKey(Key('auto_bill_undo_record_$autoRecId'));
      await tester.scrollUntilVisible(undoBtn, 150, scrollable: draftsScroll);
      await settle(tester);
      await tester.tap(undoBtn);
      await settle(tester);
      expect(find.textContaining('Manner咖啡'), findsOneWidget);

      // F-04: Switch to Rules tab and open transfer rule editor (recordType == 2, bookId == book2Id)
      await tester.tap(find.byKey(const Key('auto_bill_tab_rules')));
      await settle(tester);
      await tester.tap(find.byKey(Key('auto_bill_edit_rule_$transferRuleId')));
      await settle(tester);
      expect(find.byKey(const Key('auto_bill_rule_dialog')), findsOneWidget);
      expect(
        find.byKey(const Key('auto_bill_rule_to_asset_dropdown')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('auto_bill_rule_save_button')));
      await settle(tester);

      final rulesAfter = await tester.runAsync(() => autoService.listRules());
      final savedTransferRule = rulesAfter!.firstWhere(
        (r) => r.id == transferRuleId,
      );
      expect(savedTransferRule.info.recordType, RecordType.transfer);
      expect(savedTransferRule.info.mapAssetId, walletId);
      expect(savedTransferRule.info.toAssetId, bankId);
      expect(savedTransferRule.info.bookId, book2Id);

      await tearDownWidgetDb(
        tester,
        db,
        autoBridge: autoBridge,
        widgetBridge: widgetBridge,
      );
    },
  );

  testWidgets(
    'URL newbill with gross money + discount + curr=CNY opens RecordEditorPage without double-adding discount and books exact net amount',
    (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();

      late final int walletId;
      await tester.runAsync(() async {
        walletId = await ledger.createAsset(
          commandId: 'nb-wallet',
          name: '微信钱包',
          initial: Money.parse('100.00'),
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((_) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester);

      // Trigger tallyisle://newbill with gross money=30.00 & discount=4.50 & curr=CNY
      autoBridge.simulateDeepLink(
        'tallyisle://newbill?type=0&money=30.00&discount=4.50&curr=CNY&category=%E9%A4%90%E9%A5%AE&asset1=%E5%BE%AE%E4%BF%A1%E9%92%B1%E5%8C%85&remark=%E5%8D%88%E9%A4%90%E7%AB%8B%E5%87%8F',
      );
      await settle(tester);

      expect(find.byType(RecordEditorPage), findsOneWidget);
      // Save directly from keypad ('保存')
      await tester.tap(find.text('保存').last);
      await settle(tester);

      final records = await tester.runAsync(() => db.select(db.records).get());
      expect(records, hasLength(1));
      expect(records!.single.moneyMinor, BigInt.from(2550));
      expect(records.single.discountMinor, BigInt.from(450));
      final updatedWallet = await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((t) => t.id.equals(walletId))).getSingle(),
      );
      expect(updatedWallet!.balanceMinor, BigInt.from(7450));

      await tearDownWidgetDb(
        tester,
        db,
        autoBridge: autoBridge,
        widgetBridge: widgetBridge,
      );
    },
  );

  testWidgets(
    'Notification tap (cold captureId & live draftId) auto-pops ConfirmDraftPanel without duplicate prompt or duplicate route stacking, and debounced due-reminder resync disposes cleanly',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final autoBridge = InMemoryAutoBillBridge(
        notificationListenerStatus:
            const AutoBillPermissionStatus.notificationListener(enabled: true),
      );
      final widgetBridge = InMemoryAppWidgetBridge();
      final reminderScheduler = InMemoryReminderScheduler();

      // Queue cold-start captured event matching an auto-confirm rule AND notification tap launch route BEFORE app mounts.
      // Even with autoConfirmMatchedRules == true + allowAutoConfirm rule, tapping "核对入账" (?captureId=...)
      // must keep it as a pending draft (0 booked records) and open _ConfirmDraftPanel!
      await tester.runAsync(() async {
        final walletId = await ledger.createAsset(
          commandId: 'cold-tap-wallet',
          name: '微信零钱',
          initial: Money.parse('300.00'),
        );
        final cats = await (db.select(
          db.recordCategories,
        )..where((t) => t.accountBookId.equals(1))).get();
        final expCat = filterVisibleCategories(
          cats,
          type: RecordType.expense,
        ).first;
        final svc = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: autoBridge,
        );
        await svc.saveSettings(
          commandId: 'cold-tap-autoconfirm-on',
          settings: const AutoBillSettings(autoConfirmMatchedRules: true),
        );
        await svc.saveRule(
          commandId: 'cold-tap-heytea-rule',
          key: '喜茶门店',
          info: AutoMapInfo(
            recordType: RecordType.expense,
            mapCategoryId: expCat.id,
            mapAssetId: walletId,
            bookId: 1,
            allowAutoConfirm: true,
          ),
        );
      });

      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          captureId: 'cap-cold-101',
          packageName: 'com.tencent.mm',
          rawText: '微信支付收款 42.00 元 喜茶门店',
          capturedAtMs: 1762870000000,
          channel: 'notification',
        ),
      );
      reminderScheduler.simulateNotificationTap(
        route: '/automation/auto-bill?captureId=cap-cold-101',
      );

      var closed = false;
      Future<void> closeCleanly() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(() async {
          await reminderScheduler.dispose();
          await autoBridge.dispose();
          await widgetBridge.dispose();
          await db.close();
        });
      }

      addTearDown(closeCleanly);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester, 24);
      expect(tester.takeException(), isNull);

      // 1) Cold-start ingestion suppressed duplicate notification AND suppressed silent auto-confirm
      //    so 0 records were booked and ConfirmDraftPanel opened for user review!
      expect(autoBridge.prompts, isEmpty);
      final bookedOnColdTap = await db.select(db.records).get();
      expect(bookedOnColdTap, isEmpty);
      expect(find.byType(AutoBillPage), findsOneWidget);
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsOneWidget,
      );
      expect(find.text('42.00'), findsWidgets);
      expect(find.textContaining('喜茶门店'), findsWidgets);

      // Dismiss first dialog
      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('auto_bill_confirm_draft_dialog')),
          matching: find.text('取消'),
        ),
      );
      await settle(tester);
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsNothing,
      );

      // 2) Simulate live event & live notification tap while ALREADY on /automation/auto-bill
      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          captureId: 'cap-live-202',
          packageName: 'com.eg.android.AlipayGphone',
          rawText: '支付宝付款 68.50 元 山姆会员店',
          capturedAtMs: 1762870120000,
          channel: 'notification',
        ),
      );
      await settle(tester, 16);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(Scaffold).first),
      );
      final liveDrafts =
          container.read(autoBillDraftsProvider).value ?? const [];
      final secondDraftId = liveDrafts
          .firstWhere((d) => d.captureId == 'cap-live-202')
          .id!;

      reminderScheduler.simulateNotificationTap(
        route: '/automation/auto-bill?draftId=$secondDraftId',
      );
      await settle(tester, 16);

      // Reused active AutoBillPage (single instance) and immediately auto-popped ConfirmDraftPanel for 68.50!
      expect(find.byType(AutoBillPage), findsOneWidget);
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsOneWidget,
      );
      expect(find.text('68.50'), findsWidgets);
      expect(find.textContaining('山姆会员店'), findsWidgets);

      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('auto_bill_confirm_draft_dialog')),
          matching: find.text('取消'),
        ),
      );
      await settle(tester);

      // 3) Verify 800ms debounced due-reminder resync fires on DB changes and cancels cleanly in dispose()
      final syncCountBefore = reminderScheduler.syncHistory.length;
      // Run in widget test zone so Drift tableUpdates streams advance cleanly without zone deadlock.
      unawaited(
        db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyDueReminderSettings,
                value: const DueReminderSettings(
                  creditRepayEnabled: true,
                  remindMinuteOfDay: 540,
                ).encode(),
              ),
            ),
      );
      unawaited(
        ledger.createAsset(
          commandId: 'due-resync-card',
          name: '招行信用卡',
          type: AssetType.credit,
          initial: Money.parse('-500.00'),
          limit: Money.parse('10000.00'),
        ),
      );
      await settle(tester, 6);
      await tester.pump(const Duration(milliseconds: 900));
      await settle(tester, 12);
      expect(
        reminderScheduler.syncHistory.length,
        greaterThan(syncCountBefore),
      );

      await closeCleanly();
    },
  );

  testWidgets(
    'Custom regex rules sheet (starter templates, live sandbox tester, CRUD) & mobile bottom bar long-press + VoiceRecordSheet',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      final reminderScheduler = InMemoryReminderScheduler();
      final speechBridge = InMemorySpeechBridge(
        sttCapability: const SpeechSttCapability(
          supported: true,
          permissionGranted: true,
          offlineAvailable: true,
          statusLabel: '系统语音识别就绪',
        ),
      );

      var closed = false;
      Future<void> closeCleanly() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(() async {
          await speechBridge.dispose();
          await reminderScheduler.dispose();
          await autoBridge.dispose();
          await widgetBridge.dispose();
          await db.close();
        });
      }

      addTearDown(closeCleanly);

      // Part A: Mobile bottom bar long-press Key('add-record') opens VoiceRecordSheet
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
            speechBridgeProvider.overrideWithValue(speechBridge),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester, 18);

      // Part A: By default voiceLongPressQuickRecord is false (opt-in), so holding does NOT open VoiceRecordSheet until enabled
      final initialHold = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('add-record'))),
      );
      await tester.pump(const Duration(milliseconds: 600));
      await settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);
      await initialHold.cancel();
      await settle(tester);

      final initAutoSvc = AutoBillService(db, bridge: autoBridge);
      // ignore: unawaited_futures
      initAutoSvc.saveSettings(
        commandId: 'enable-lp-part-a',
        settings: const AutoBillSettings(voiceLongPressQuickRecord: true),
      );
      await settle(tester);

      await tester.longPress(find.byKey(const Key('add-record')));
      await settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
      Navigator.of(
        tester.element(find.byKey(const Key('voice_record_sheet'))),
      ).pop();
      await settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);

      // Reset back to default (false) before Part B tests the strategy sheet switch
      // ignore: unawaited_futures
      initAutoSvc.saveSettings(
        commandId: 'reset-lp-part-a',
        settings: const AutoBillSettings(voiceLongPressQuickRecord: false),
      );
      await settle(tester);

      // Part B: Navigate to AutoBillPage, toggle voice settings & test CustomRegexRulesPanel
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('regex-and-voice-scope'),
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
            speechBridgeProvider.overrideWithValue(speechBridge),
          ],
          child: const MaterialApp(
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: [Locale('zh'), Locale('en')],
            locale: Locale('zh'),
            home: AutoBillPage(initialTab: 'rules'),
          ),
        ),
      );
      await settle(tester);

      // Open CustomRegexRulesPanel from Tab 2
      await tester.tap(find.byKey(const Key('auto_bill_custom_regex_button')));
      await settle(tester);
      expect(find.byKey(const Key('custom_regex_rules_sheet')), findsOneWidget);

      // Apply starter template 0 ('地方银行消费短信') & run live sample sandbox
      await tester.tap(find.byKey(const Key('custom_regex_template_0')));
      await settle(tester);
      final sampleInput = find.byKey(const Key('custom_regex_sample_input'));
      await tester.ensureVisible(sampleInput);
      await settle(tester);
      await tester.enterText(
        sampleInput,
        '【鄞州银行】您的账户8899于12月04日18:15在老娘舅消费36.50元',
      );
      await settle(tester);

      final sandboxResult = find.byKey(
        const Key('custom_regex_sandbox_result'),
      );
      expect(sandboxResult, findsOneWidget);
      expect(
        find.descendant(of: sandboxResult, matching: find.text('试跑匹配成功')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: sandboxResult,
          matching: find.textContaining('36.50'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: sandboxResult,
          matching: find.textContaining('老娘舅'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: sandboxResult,
          matching: find.textContaining('8899'),
        ),
        findsOneWidget,
      );

      final saveBtn = find.byKey(const Key('custom_regex_save_button'));
      await tester.ensureVisible(saveBtn);
      await settle(tester);
      await tester.tap(saveBtn);
      await settle(tester);

      final scopeContainer = ProviderScope.containerOf(
        tester.element(find.byType(AutoBillPage)),
      );
      final savedRegexRules =
          scopeContainer.read(customRegexRulesProvider).value ?? const [];
      expect(savedRegexRules, hasLength(1));
      expect(savedRegexRules.single.name, '地方银行消费短信');
      expect(savedRegexRules.single.enabled, isTrue);

      // Close CustomRegexRulesPanel (no redundant bottom '完成' button)
      expect(
        find.byKey(const Key('custom_regex_sheet_done_button')),
        findsNothing,
      );
      Navigator.of(
        tester.element(find.byKey(const Key('custom_regex_rules_sheet'))),
      ).pop();
      await settle(tester);
      expect(find.byKey(const Key('custom_regex_rules_sheet')), findsNothing);

      // Verify strategy settings sheet renders merged voice long-press single choice row & inline custom regex navigation
      await tester.tap(find.byKey(const Key('auto_bill_tab_drafts')));
      await settle(tester);
      await tester.tap(
        find.byKey(const Key('auto_bill_open_strategy_sheet_button')),
      );
      await settle(tester);
      // Custom regex flat row displays rule count + chevron without TallyFormTile
      expect(
        find.descendant(
          of: find.byKey(const Key('auto_bill_strategy_custom_regex_button')),
          matching: find.text('1 条'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('auto_bill_strategy_custom_regex_button')),
          matching: find.byIcon(Icons.chevron_right_rounded),
        ),
        findsOneWidget,
      );

      // Push Custom Regex inline (level 1) + editor (level 2) with zero stacked Dialog/BottomSheet, then Esc pops back step by step
      await tester.tap(
        find.byKey(const Key('auto_bill_strategy_custom_regex_button')),
      );
      await settle(tester);
      expect(
        find.byType(Dialog).evaluate().length +
            find.byType(BottomSheet).evaluate().length,
        1,
      );
      expect(find.byKey(const Key('custom_regex_add_button')), findsOneWidget);
      await tester.tap(find.byKey(const Key('custom_regex_add_button')));
      await settle(tester);
      expect(
        find.byType(Dialog).evaluate().length +
            find.byType(BottomSheet).evaluate().length,
        1,
      );
      expect(find.byKey(const Key('custom_regex_name_input')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byKey(const Key('custom_regex_add_button')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byKey(const Key('auto_bill_strategy_sheet')), findsOneWidget);
      expect(find.byKey(kTallyInlineBackButtonKey), findsNothing);

      // Merged voice long-press single choice row
      final lpRow = find.byKey(const Key('auto_bill_voice_long_press_switch'));
      await tester.ensureVisible(lpRow);
      await settle(tester);
      expect(lpRow, findsOneWidget);
      expect(
        find.descendant(of: lpRow, matching: find.text('已关闭')),
        findsOneWidget,
      );

      await tester.tap(lpRow);
      await settle(tester);
      expect(find.textContaining('立即开麦录音'), findsOneWidget);
      expect(find.textContaining('不自动开麦'), findsOneWidget);

      // Select 按住直接录音 -> enables voiceLongPressQuickRecord + holdToTalk & auto-pops
      await tester.tap(find.text('按住直接录音'));
      await settle(tester);
      var updatedSettings = scopeContainer
          .read(autoBillSettingsProvider)
          .value!;
      expect(updatedSettings.voiceLongPressQuickRecord, isTrue);
      expect(updatedSettings.voiceLongPressMode, VoiceLongPressMode.holdToTalk);
      expect(
        find.descendant(of: lpRow, matching: find.text('按住直接录音')),
        findsOneWidget,
      );

      // Switch to 弹出面板再录 -> persists VoiceLongPressMode.openSheetFirst
      await tester.tap(lpRow);
      await settle(tester);
      await tester.tap(find.text('弹出面板再录'));
      await settle(tester);
      updatedSettings = scopeContainer.read(autoBillSettingsProvider).value!;
      expect(updatedSettings.voiceLongPressQuickRecord, isTrue);
      expect(
        updatedSettings.voiceLongPressMode,
        VoiceLongPressMode.openSheetFirst,
      );
      expect(
        find.descendant(of: lpRow, matching: find.text('弹出面板再录')),
        findsOneWidget,
      );

      // Switch back to 已关闭 -> disables voiceLongPressQuickRecord
      await tester.tap(lpRow);
      await settle(tester);
      await tester.tap(find.text('已关闭'));
      await settle(tester);
      updatedSettings = scopeContainer.read(autoBillSettingsProvider).value!;
      expect(updatedSettings.voiceLongPressQuickRecord, isFalse);
      expect(
        find.descendant(of: lpRow, matching: find.text('已关闭')),
        findsOneWidget,
      );

      await closeCleanly();
    },
  );

  testWidgets(
    'Offstage AutoBillPage in StatefulShellRoute.indexedStack does not stack duplicate ConfirmDraftPanel when notification tap pushes foreground AutoBillPage',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      final reminderScheduler = InMemoryReminderScheduler();
      late final int draftId;

      await tester.runAsync(() async {
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: appSettingsPreferenceKey,
                value: AppSettings.defaults
                    .copyWith(
                      sidebarPinnedRoutes: const [
                        '/automation/auto-bill',
                        '/budget',
                      ],
                    )
                    .encode(),
              ),
            );
        final svc = AutoBillService(db, bridge: autoBridge);
        final out = await svc.ingestPaymentTextWithOutcome(
          commandId: 'offstage-dup-guard-draft',
          rawText: '支付宝付款 38.00 元 霸王茶姬',
          dispatchPrompt: false,
        );
        draftId = out.draftId!;
      });

      var closed = false;
      Future<void> closeCleanly() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(() async {
          await reminderScheduler.dispose();
          await autoBridge.dispose();
          await widgetBridge.dispose();
          await db.close();
        });
      }

      addTearDown(closeCleanly);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester, 20);

      // Visit pinned /automation/auto-bill in Branch 4 so StatefulShellRoute keeps it alive in Offstage,
      // then switch back to Home (Branch 0).
      await tester.tap(
        find.byKey(const Key('nav-pinned-/automation/auto-bill')),
      );
      await settle(tester, 12);
      expect(find.byType(AutoBillPage), findsOneWidget);

      await tester.tap(find.byKey(const Key('nav-slot-home')));
      await settle(tester, 12);
      expect(find.byType(HomePage), findsOneWidget);

      // Simulate notification tap pushing foreground /automation/auto-bill?draftId=...
      reminderScheduler.simulateNotificationTap(
        route: '/automation/auto-bill?draftId=$draftId',
      );
      await settle(tester, 16);

      // Exactly ONE ConfirmDraftPanel modal is mounted; tapping 取消 once closes it completely!
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsOneWidget,
      );
      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('auto_bill_confirm_draft_dialog')),
          matching: find.text('取消'),
        ),
      );
      await settle(tester);
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsNothing,
      );

      await closeCleanly();
    },
  );

  testWidgets(
    'Decision 7A: notification tap (?captureId=) fast-tracks local KEY_DRAFT and pops ConfirmDraftPanel in <300ms while slow WebDAV cloud sync is blocked, and stays undisturbed when cloud sync completes',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final previousHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousHttpOverrides);

      final cloudSyncStarted = Completer<void>();
      final cloudSyncRelease = Completer<void>();
      final storedObjects = <String, List<int>>{};
      late final HttpServer davServer;
      late final Directory tempRoot;

      await tester.runAsync(() async {
        tempRoot = await Directory.systemTemp.createTemp(
          'tallyisle_fasttrack_test_',
        );
        davServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        davServer.listen((HttpRequest req) async {
          final bodyBytes = <int>[];
          await for (final chunk in req) {
            bodyBytes.addAll(chunk);
          }
          if (!cloudSyncStarted.isCompleted) {
            cloudSyncStarted.complete();
          }
          // Hold the initial WebDAV sync open until the test explicitly releases it.
          await cloudSyncRelease.future;

          final key = req.uri.path;
          switch (req.method.toUpperCase()) {
            case 'MKCOL':
              req.response.statusCode = HttpStatus.created;
            case 'PROPFIND':
              req.response.statusCode = 207;
              req.response.headers.set('content-type', 'application/xml');
              req.response.write(
                '<?xml version="1.0" encoding="utf-8"?>'
                '<d:multistatus xmlns:d="DAV:"></d:multistatus>',
              );
            case 'PUT':
              storedObjects[key] = bodyBytes;
              req.response.statusCode = HttpStatus.created;
            case 'GET':
              final bytes = storedObjects[key];
              if (bytes == null) {
                req.response.statusCode = HttpStatus.notFound;
              } else {
                req.response.statusCode = HttpStatus.ok;
                req.response.add(bytes);
              }
            case 'HEAD':
              final bytes = storedObjects[key];
              if (bytes == null) {
                req.response.statusCode = HttpStatus.notFound;
              } else {
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentLength = bytes.length;
              }
            case 'DELETE':
              storedObjects.remove(key);
              req.response.statusCode = HttpStatus.noContent;
            default:
              req.response.statusCode = HttpStatus.ok;
          }
          await req.response.close();
        });
      });

      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge(
        notificationListenerStatus:
            const AutoBillPermissionStatus.notificationListener(enabled: true),
      );
      final widgetBridge = InMemoryAppWidgetBridge();
      final reminderScheduler = InMemoryReminderScheduler();
      final localDir = Directory('${tempRoot.path}/backups');
      final attDir = Directory('${tempRoot.path}/attachments');

      await tester.runAsync(() async {
        await localDir.create(recursive: true);
        await attDir.create(recursive: true);
        final backupSvc = TallyBackupService(
          db,
          reminderService: ReminderService(db, scheduler: reminderScheduler),
          localBackupsDirectoryProvider: () async => localDir,
          attachmentsDirectoryProvider: () async => attDir,
        );
        await backupSvc.saveWebDavConfig(
          WebDavConfig(
            serverUrl: 'http://127.0.0.1:${davServer.port}/dav',
            username: 'tester',
            password: 'secret',
            remoteDirectory: '/TallyIsle',
          ),
        );
        await backupSvc.saveCloudSyncSettings(
          const CloudSyncSettings(
            deviceId: 'fasttrack-dev-1',
            deviceName: 'FastTrackPhone',
            backend: CloudBackendType.webdav,
            syncOnStartup: true,
          ),
        );
      });

      // Queue an older backlog event BEFORE the tapped notification event so we also verify
      // prioritizeCaptureId brings the clicked event to the front.
      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          captureId: 'cap-slow-backlog',
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n老积压早餐\n-¥12.00',
          capturedAtMs: 1762871000000,
          channel: 'notification',
        ),
      );
      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          captureId: 'cap-slow-clicked',
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n秒开测试奶茶\n-¥29.90',
          capturedAtMs: 1762871005000,
          channel: 'notification',
        ),
      );
      reminderScheduler.simulateNotificationTap(
        route: '/automation/auto-bill?captureId=cap-slow-clicked',
      );

      var closed = false;
      Future<void> closeCleanly() async {
        if (closed) return;
        closed = true;
        if (!cloudSyncRelease.isCompleted) {
          cloudSyncRelease.complete();
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(() async {
          await davServer.close(force: true);
          await reminderScheduler.dispose();
          await autoBridge.dispose();
          await widgetBridge.dispose();
          await db.close();
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      }

      addTearDown(closeCleanly);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => localDir,
            ),
            backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
              () async => attDir,
            ),
          ],
          child: const TallyIsleApp(),
        ),
      );

      // Pump < 300ms total frame time while WebDAV cloud sync is blocked on cloudSyncRelease.
      for (var i = 0; i < 8; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      await tester.runAsync(
        () => cloudSyncStarted.future.timeout(const Duration(seconds: 3)),
      );
      expect(tester.takeException(), isNull);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(TallyIsleApp)),
      );

      // Cloud sync Step ① is STILL blocked, yet ConfirmDraftPanel is ALREADY open!
      expect(cloudSyncRelease.isCompleted, isFalse);
      expect(container.read(initialStartupSyncPendingProvider), isTrue);
      expect(find.byType(AutoBillPage), findsOneWidget);
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsOneWidget,
      );
      expect(find.text('29.90'), findsWidgets);
      expect(find.textContaining('秒开测试奶茶'), findsWidgets);
      expect(
        autoBridge.prompts.any((p) => p.merchant.contains('秒开测试奶茶')),
        isFalse,
      );
      expect(await tester.runAsync(() => db.select(db.records).get()), isEmpty);

      // Now release slow cloud sync and allow Step ① + ② + ③ to finish in the background.
      cloudSyncRelease.complete();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
        if (!container.read(initialStartupSyncPendingProvider)) {
          break;
        }
      }
      await settle(tester, 8);
      expect(tester.takeException(), isNull);
      expect(container.read(initialStartupSyncPendingProvider), isFalse);

      // ConfirmDraftPanel stays undisturbed (single instance, never dismissed or re-stacked).
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsOneWidget,
      );
      expect(find.text('29.90'), findsWidgets);
      expect(find.textContaining('秒开测试奶茶'), findsWidgets);

      // Single tap on 取消 closes it completely (zero duplicate modal stack).
      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('auto_bill_confirm_draft_dialog')),
          matching: find.text('取消'),
        ),
      );
      await settle(tester);
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsNothing,
      );

      // Both captured drafts are persisted cleanly with zero duplicates from Step ③.
      final allDrafts = await tester.runAsync(
        () => AutoBillService(db, bridge: autoBridge).listDrafts(),
      );
      expect(allDrafts, hasLength(2));
      expect(allDrafts!.map((d) => d.captureId).toSet(), const {
        'cap-slow-clicked',
        'cap-slow-backlog',
      });

      await closeCleanly();
    },
  );

  testWidgets(
    'Unlocking App Lock with deferred ?captureId= notification tap awaits fast-track forceDraftOnly ingest before general auto-confirm catch-up',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final tempRoot = await tester.runAsync(
        () => Directory.systemTemp.createTemp('ti_unlock_ft_'),
      );
      final localDir = Directory('${tempRoot!.path}/backups');
      final attDir = Directory('${tempRoot.path}/attachments');
      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge(
        notificationListenerStatus:
            const AutoBillPermissionStatus.notificationListener(enabled: true),
      );
      final widgetBridge = InMemoryAppWidgetBridge();
      final reminderScheduler = InMemoryReminderScheduler();
      final bio = InMemoryBiometricAuthenticator();

      var closed = false;
      Future<void> closeUnlockCleanly() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(() async {
          await reminderScheduler.dispose();
          await autoBridge.dispose();
          await widgetBridge.dispose();
          await db.close();
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      }

      addTearDown(closeUnlockCleanly);

      await tester.runAsync(() async {
        await localDir.create(recursive: true);
        await attDir.create(recursive: true);
        final ledger = LedgerService(db);
        final walletId = await ledger.createAsset(
          commandId: 'unlock-ft-wallet',
          name: '微信零钱',
          initial: Money.parse('1000.00'),
        );
        final foodCat =
            (await (db.select(db.recordCategories)..where(
                      (c) =>
                          c.accountBookId.equals(1) &
                          c.type.equals(RecordType.expense),
                    ))
                    .get())
                .first;
        final autoSvc = AutoBillService(db, bridge: autoBridge);
        await autoSvc.saveSettings(
          commandId: 'unlock-ft-settings',
          settings: const AutoBillSettings(autoConfirmMatchedRules: true),
        );
        await autoSvc.saveRule(
          commandId: 'unlock-ft-rule',
          key: '解锁秒开咖啡',
          info: AutoMapInfo(
            recordType: RecordType.expense,
            mapCategoryId: foodCat.id,
            mapAssetId: walletId,
            bookId: 1,
            allowAutoConfirm: true,
          ),
        );
        await autoSvc.saveRule(
          commandId: 'unlock-ft-other-rule',
          key: '自动入账午餐',
          info: AutoMapInfo(
            recordType: RecordType.expense,
            mapCategoryId: foodCat.id,
            mapAssetId: walletId,
            bookId: 1,
            allowAutoConfirm: true,
          ),
        );
        await AppLockService(db, authenticator: bio).enableAppLock(
          commandId: 'unlock-ft-pin',
          pin: '2580',
          biometricEnabled: false,
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
            biometricAuthenticatorProvider.overrideWithValue(bio),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => localDir,
            ),
            backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
              () async => attDir,
            ),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester);

      // While App Lock is locked, queue an unclicked auto-confirm event FIRST
      // plus the clicked ?captureId= event SECOND + live notification tap
      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          captureId: 'cap-unlock-other',
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n自动入账午餐\n-¥25.00',
          capturedAtMs: 1762871990000,
          channel: 'notification',
        ),
      );
      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          captureId: 'cap-unlock-draft',
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n解锁秒开咖啡\n-¥32.00',
          capturedAtMs: 1762872000000,
          channel: 'notification',
        ),
      );
      reminderScheduler.simulateNotificationTap(
        route: '/automation/auto-bill?captureId=cap-unlock-draft',
      );
      await settle(tester, 4);
      expect(await tester.runAsync(() => db.select(db.records).get()), isEmpty);

      // Enter 4-digit PIN 2580 to unlock
      for (final ch in '2580'.split('')) {
        await tester.tap(find.byKey(Key('app_lock_key_$ch')));
        await settle(tester, 6);
      }
      await settle(tester, 12);
      expect(tester.takeException(), isNull);

      // Clicked `cap-unlock-draft` was prioritized with `forceDraftOnly: true`
      // into KEY_DRAFT (`_ConfirmDraftPanel` is open!), while unclicked
      // `cap-unlock-other` auto-confirmed cleanly into `record`!
      final bookedRecords = await tester.runAsync(
        () => db.select(db.records).get(),
      );
      expect(bookedRecords, hasLength(1));
      expect(bookedRecords!.single.moneyMinor, BigInt.from(2500));
      expect(find.byType(AutoBillPage), findsOneWidget);
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsOneWidget,
      );
      expect(find.textContaining('解锁秒开咖啡'), findsWidgets);

      await closeUnlockCleanly();
    },
  );

  testWidgets(
    'Live foreground notification tap (?captureId=) forces KEY_DRAFT without auto-confirming on both liveCapturedEventHandler and onCapturedEvent stream, and consumes suppressed captureId',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final tempRoot = await tester.runAsync(
        () => Directory.systemTemp.createTemp('ti_live_fg_ft_'),
      );
      final localDir = Directory('${tempRoot!.path}/backups');
      final attDir = Directory('${tempRoot.path}/attachments');
      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge(
        notificationListenerStatus:
            const AutoBillPermissionStatus.notificationListener(enabled: true),
      );
      final widgetBridge = InMemoryAppWidgetBridge();
      final reminderScheduler = InMemoryReminderScheduler();
      final spyAi = _SpyAiBillParserClient();

      var closed = false;
      Future<void> closeLiveFgCleanly() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(() async {
          await reminderScheduler.dispose();
          await autoBridge.dispose();
          await widgetBridge.dispose();
          await db.close();
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      }

      addTearDown(closeLiveFgCleanly);

      await tester.runAsync(() async {
        await localDir.create(recursive: true);
        await attDir.create(recursive: true);
        final ledger = LedgerService(db);
        final walletId = await ledger.createAsset(
          commandId: 'live-fg-wallet',
          name: '微信零钱',
          initial: Money.parse('1000.00'),
        );
        final foodCat =
            (await (db.select(db.recordCategories)..where(
                      (c) =>
                          c.accountBookId.equals(1) &
                          c.type.equals(RecordType.expense),
                    ))
                    .get())
                .first;
        final autoSvc = AutoBillService(db, bridge: autoBridge);
        await autoSvc.saveSettings(
          commandId: 'live-fg-settings',
          settings: const AutoBillSettings(
            autoConfirmMatchedRules: true,
            captureStrictness: AutoBillCaptureStrictness.relaxed,
          ),
        );
        await autoSvc.saveAiParserConfig(
          commandId: 'live-fg-ai-cfg',
          config: const AiBillParserConfig(
            enabled: true,
            baseUrl: 'https://api.example.com/v1',
            apiKey: 'sk-live-fg-test',
            model: 'gpt-test',
            fallbackOnly: true,
          ),
        );
        await autoSvc.saveRule(
          commandId: 'live-fg-rule',
          key: '前台熟店奶茶',
          info: AutoMapInfo(
            recordType: RecordType.expense,
            mapCategoryId: foodCat.id,
            mapAssetId: walletId,
            bookId: 1,
            allowAutoConfirm: true,
          ),
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            aiBillParserClientProvider.overrideWithValue(spyAi),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => localDir,
            ),
            backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
              () async => attDir,
            ),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester, 12);
      expect(tester.takeException(), isNull);
      expect(autoBridge.liveCapturedEventHandler, isNotNull);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(TallyIsleApp)),
      );
      final backupSvcFuture = container.read(tallyBackupServiceProvider.future);
      await settle(tester, 2);
      final backupSvc = await backupSvcFuture;
      var sawBackgroundScopeDuringLiveDraftWrite = false;
      final autoMapSub = db
          .tableUpdates(TableUpdateQuery.onTable(db.autoMaps))
          .listen((_) {
            if (backupSvc.isInBackgroundCaptureScope) {
              sawBackgroundScopeDuringLiveDraftWrite = true;
            }
          });
      addTearDown(autoMapSub.cancel);

      // 1. Live foreground MethodChannel `liveCapturedEventHandler` path:
      // Tapping `?captureId=cap-live-handler` followed by live `onCapturedEvent`
      // MUST queue `KEY_DRAFT` (`forceDraftOnly: true, allowAiFallback: false`)
      // inside `runInBackgroundCaptureScope` and open `_ConfirmDraftPanel`
      // instead of auto-confirming into `record`!
      reminderScheduler.simulateNotificationTap(
        route: '/automation/auto-bill?captureId=cap-live-handler',
      );
      await settle(tester, 6);

      final handledLiveFuture = autoBridge.liveCapturedEventHandler!(
        const CapturedPaymentEvent(
          captureId: 'cap-live-handler',
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n前台熟店奶茶\n-¥19.00',
          capturedAtMs: 1762881000000,
          channel: 'notification',
        ),
      );
      await settle(tester, 8);
      expect(await handledLiveFuture, isTrue);

      expect(await tester.runAsync(() => db.select(db.records).get()), isEmpty);
      expect(autoBridge.prompts, isEmpty);
      expect(sawBackgroundScopeDuringLiveDraftWrite, isTrue);
      expect(spyAi.calls, 0);
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsOneWidget,
      );
      expect(find.text('19.00'), findsWidgets);

      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('auto_bill_confirm_draft_dialog')),
          matching: find.text('取消'),
        ),
      );
      await settle(tester);

      // Clicked live notification with unparseable fallback text MUST respect
      // `allowAiFallback: false` (0 external AI calls):
      reminderScheduler.simulateNotificationTap(
        route: '/automation/auto-bill?captureId=cap-live-no-ai',
      );
      await settle(tester, 4);
      final noAiHandledFuture = autoBridge.liveCapturedEventHandler!(
        const CapturedPaymentEvent(
          captureId: 'cap-live-no-ai',
          packageName: 'com.tencent.mm',
          rawText: '服务通知\n普通文本不含金额无离线解析结果',
          capturedAtMs: 1762881030000,
          channel: 'notification',
        ),
      );
      await settle(tester, 6);
      expect(await noAiHandledFuture, isTrue);
      expect(spyAi.calls, 0);

      // 2. Foreground `onCapturedEvent` stream (`_handleCapturedEvent` outside
      // `_consumeUnlockedExternalInputs`): queues `KEY_DRAFT`, opens
      // `_ConfirmDraftPanel`, AND consumes `cap-stream-fg` from
      // `_suppressedNotificationCaptureIds`!
      reminderScheduler.simulateNotificationTap(
        route: '/automation/auto-bill?captureId=cap-stream-fg',
      );
      await settle(tester, 6);

      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          captureId: 'cap-stream-fg',
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n前台熟店奶茶\n-¥23.50',
          capturedAtMs: 1762881060000,
          channel: 'notification',
        ),
      );
      await settle(tester, 10);

      expect(await tester.runAsync(() => db.select(db.records).get()), isEmpty);
      expect(autoBridge.prompts, isEmpty);
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsOneWidget,
      );
      expect(find.text('23.50'), findsWidgets);

      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('auto_bill_confirm_draft_dialog')),
          matching: find.text('取消'),
        ),
      );
      await settle(tester);

      // Verify both `cap-live-handler` and `cap-stream-fg` were consumed from
      // `_suppressedNotificationCaptureIds`: later unrelated captures (>60s
      // outside the 15s dedup window) reusing those IDs auto-confirm normally!
      final secondLiveFuture = autoBridge.liveCapturedEventHandler!(
        const CapturedPaymentEvent(
          captureId: 'cap-live-handler',
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n前台熟店奶茶\n-¥31.00',
          capturedAtMs: 1762881200000,
          channel: 'notification',
        ),
      );
      await settle(tester, 8);
      expect(await secondLiveFuture, isTrue);
      autoBridge.simulateCapturedEvent(
        const CapturedPaymentEvent(
          captureId: 'cap-stream-fg',
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n前台熟店奶茶\n-¥42.00',
          capturedAtMs: 1762881300000,
          channel: 'notification',
        ),
      );
      await settle(tester, 10);

      final autoConfirmedRecords = await tester.runAsync(
        () => db.select(db.records).get(),
      );
      expect(
        autoConfirmedRecords!.map((r) => r.moneyMinor).toSet(),
        equals({BigInt.from(3100), BigInt.from(4200)}),
      );

      await closeLiveFgCleanly();
    },
  );

  testWidgets(
    'Notification shade tap (?captureId=) survives AppLifecycleState.resumed sync and >=1000ms live timeout fallback inside runInBackgroundCaptureScope without losing suppression',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final tempRoot = await tester.runAsync(
        () => Directory.systemTemp.createTemp('ti_shade_resume_ft_'),
      );
      final localDir = Directory('${tempRoot!.path}/backups');
      final attDir = Directory('${tempRoot.path}/attachments');
      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge(
        notificationListenerStatus:
            const AutoBillPermissionStatus.notificationListener(enabled: true),
      );
      final widgetBridge = InMemoryAppWidgetBridge();
      final reminderScheduler = InMemoryReminderScheduler();
      Completer<void>? throttledBackupLookupGate;
      TallyBackupService? cachedBackupSvc;

      var closed = false;
      Future<void> closeShadeCleanly() async {
        if (closed) return;
        closed = true;
        final pendingGate = throttledBackupLookupGate;
        if (pendingGate != null && !pendingGate.isCompleted) {
          pendingGate.complete();
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(() async {
          await reminderScheduler.dispose();
          await autoBridge.dispose();
          await widgetBridge.dispose();
          await db.close();
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      }

      addTearDown(closeShadeCleanly);

      await tester.runAsync(() async {
        await localDir.create(recursive: true);
        await attDir.create(recursive: true);
        final ledger = LedgerService(db);
        final walletId = await ledger.createAsset(
          commandId: 'shade-wallet',
          name: '微信零钱',
          initial: Money.parse('1000.00'),
        );
        final foodCat =
            (await (db.select(db.recordCategories)..where(
                      (c) =>
                          c.accountBookId.equals(1) &
                          c.type.equals(RecordType.expense),
                    ))
                    .get())
                .first;
        final autoSvc = AutoBillService(db, bridge: autoBridge);
        await autoSvc.saveSettings(
          commandId: 'shade-settings',
          settings: const AutoBillSettings(
            autoConfirmMatchedRules: true,
            captureStrictness: AutoBillCaptureStrictness.relaxed,
          ),
        );
        await autoSvc.saveRule(
          commandId: 'shade-rule',
          key: '通知栏熟店咖啡',
          info: AutoMapInfo(
            recordType: RecordType.expense,
            mapCategoryId: foodCat.id,
            mapAssetId: walletId,
            bookId: 1,
            allowAutoConfirm: true,
          ),
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
            tallyBackupServiceProvider.overrideWith((ref) async {
              final gate = throttledBackupLookupGate;
              if (gate != null) {
                await gate.future;
              }
              final remSvc = await ref.watch(reminderServiceProvider.future);
              return cachedBackupSvc ??= TallyBackupService(
                db,
                reminderService: remSvc,
                localBackupsDirectoryProvider: () async => localDir,
                attachmentsDirectoryProvider: () async => attDir,
              );
            }),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester, 12);
      expect(tester.takeException(), isNull);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(TallyIsleApp)),
      );
      final realBackupSvc = await container.read(
        tallyBackupServiceProvider.future,
      );
      var sawBackgroundScopeOnFallbackWrite = false;
      final autoMapSub = db
          .tableUpdates(TableUpdateQuery.onTable(db.autoMaps))
          .listen((_) {
            if (realBackupSvc.isInBackgroundCaptureScope) {
              sawBackgroundScopeOnFallbackWrite = true;
            }
          });
      addTearDown(autoMapSub.cancel);

      // 1. User pulls down notification shade (`inactive`), taps `?captureId=cap-throttled-fb`,
      // and returns to foreground (`resumed`) BEFORE the event arrives in `consumeCapturedEvents()`.
      // `_consumeUnlockedExternalInputs` MUST NOT wipe `cap-throttled-fb` from `_suppressedNotificationCaptureIds`!
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      reminderScheduler.simulateNotificationTap(
        route: '/automation/auto-bill?captureId=cap-throttled-fb',
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester, 10);

      // 2. Now arm >1000ms stopwatch delay on `tallyBackupServiceProvider.future` and deliver
      // `cap-throttled-fb` via `liveCapturedEventHandler`: it MUST return `false` on timeout
      // without dropping `cap-throttled-fb` from `_suppressedNotificationCaptureIds`!
      final lookupGate = Completer<void>();
      throttledBackupLookupGate = lookupGate;
      container.invalidate(tallyBackupServiceProvider);
      const throttledEvent = CapturedPaymentEvent(
        captureId: 'cap-throttled-fb',
        packageName: 'com.tencent.mm',
        rawText: '微信支付\n通知栏熟店咖啡\n-¥18.80',
        capturedAtMs: 1762882000000,
        channel: 'notification',
      );
      final timedOutLiveFuture = autoBridge.liveCapturedEventHandler!(
        throttledEvent,
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1080)),
      );
      lookupGate.complete();
      throttledBackupLookupGate = null;
      await settle(tester, 6);
      expect(await timedOutLiveFuture, isFalse);
      expect(await tester.runAsync(() => db.select(db.records).get()), isEmpty);

      // 3. Native falls back to persisted queue and foreground `resumed` drains it via
      // `_consumeUnlockedExternalInputs`: `cap-throttled-fb` is STILL suppressed, writes
      // `KEY_DRAFT` inside `runInBackgroundCaptureScope`, opens `_ConfirmDraftPanel`,
      // and is then consumed!
      sawBackgroundScopeOnFallbackWrite = false;
      autoBridge.enqueuePersistedCapturedEvent(throttledEvent);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester, 12);

      expect(await tester.runAsync(() => db.select(db.records).get()), isEmpty);
      expect(autoBridge.prompts, isEmpty);
      expect(sawBackgroundScopeOnFallbackWrite, isTrue);
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsOneWidget,
      );
      expect(find.text('18.80'), findsWidgets);

      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('auto_bill_confirm_draft_dialog')),
          matching: find.text('取消'),
        ),
      );
      await settle(tester);

      // Verify `cap-throttled-fb` was consumed once actually ingested: a subsequent
      // unrelated capture (>60s later) reusing that ID auto-confirms into `records`!
      final postConsumeFuture = autoBridge.liveCapturedEventHandler!(
        const CapturedPaymentEvent(
          captureId: 'cap-throttled-fb',
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n通知栏熟店咖啡\n-¥27.00',
          capturedAtMs: 1762882200000,
          channel: 'notification',
        ),
      );
      await settle(tester, 8);
      expect(await postConsumeFuture, isTrue);
      final finalRecords = await tester.runAsync(
        () => db.select(db.records).get(),
      );
      expect(finalRecords!.map((r) => r.moneyMinor), [BigInt.from(2700)]);

      await closeShadeCleanly();
    },
  );
}

final class _SpyAiBillParserClient implements AiBillParserClient {
  int calls = 0;

  @override
  Future<List<SmartBillParseResult>> parseText(
    String text, {
    required AiBillParserConfig config,
    required int nowMs,
    List<String> categoryNames = const [],
    List<String> assetNames = const [],
  }) async {
    calls++;
    return parseAiBillJsonResponse(
      '{"bills":[{"type":"expense","amount":"88.00","remark":"AI兜底"}]}',
      nowMs: nowMs,
    );
  }

  @override
  Future<String> transcribeImage(
    Uint8List imageBytes, {
    required AiBillParserConfig config,
    String? fileName,
  }) async => 'AI识图\n88.00';
}
