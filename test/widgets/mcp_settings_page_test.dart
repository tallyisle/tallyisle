import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/automation/mcp_http_binding.dart';
import 'package:tallyisle/data/automation/mcp_server_service.dart';
import 'package:tallyisle/data/backup/tally_backup_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/reminder/reminder_service.dart';
import 'package:tallyisle/data/settings/app_lock_service.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/domain/rules/mcp_rules.dart';
import 'package:tallyisle/features/assets/assets_page.dart';
import 'package:tallyisle/features/automation/automation_providers.dart';
import 'package:tallyisle/features/automation/mcp_settings_page.dart';
import 'package:tallyisle/features/backup/backup_providers.dart';
import 'package:tallyisle/features/common/tally_button.dart';
import 'package:tallyisle/features/common/tally_card.dart';
import 'package:tallyisle/features/common/tally_form_fields.dart';
import 'package:tallyisle/features/common/tally_settings_ui.dart';
import 'package:tallyisle/features/reminder/reminder_providers.dart';
import 'package:tallyisle/features/security/app_lock_providers.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';
import 'package:tallyisle/platform/biometrics.dart';
import 'package:tallyisle/platform/files.dart';
import 'package:tallyisle/platform/notifications.dart';

final class _FakeBoundServer extends BoundMcpHttpServer {
  _FakeBoundServer({
    required this.host,
    required this.port,
    this.onDisconnected,
  });

  @override
  final String host;

  @override
  final int port;

  final void Function(String reason)? onDisconnected;
  bool closed = false;

  @override
  bool get isClosed => closed;

  @override
  Future<bool> probeAlive() async => !closed;

  void simulateDisconnect() {
    closed = true;
    onDisconnected?.call('本地监听连接异常中断');
  }

  @override
  Future<void> close({bool force = false}) async {
    closed = true;
  }
}

final class _FakeMcpHttpBinding implements McpHttpBinding {
  final List<_FakeBoundServer> boundServers = <_FakeBoundServer>[];
  List<String> lanIps = <String>['192.168.1.88', '10.0.1.25'];
  bool failNextBind = false;

  @override
  bool get isSupported => true;

  @override
  Future<BoundMcpHttpServer> bind({
    required String host,
    required int port,
    required Future<McpHttpResponseData> Function(McpHttpRequestContext request)
    onRequest,
    void Function(String reason)? onDisconnected,
  }) async {
    if (failNextBind) {
      failNextBind = false;
      throw const Failure(FailureCode.remoteUnavailable, '端口已被占用');
    }
    final server = _FakeBoundServer(
      host: host,
      port: port == 0 ? 39179 : port,
      onDisconnected: onDisconnected,
    );
    boundServers.add(server);
    return server;
  }

  @override
  Future<List<String>> listLocalIpv4Addresses() async => lanIps;
}

ThemeData _buildTestTheme(Brightness brightness) {
  final seedColor = Color(AppSettings.defaults.themeSeedArgb32);
  final scheme = ColorScheme.fromSeed(
    seedColor: seedColor,
    brightness: brightness,
  );
  return ThemeData(
    colorScheme: scheme,
    cardTheme: tallyCardTheme(scheme),
    inputDecorationTheme: tallyInputDecorationTheme(scheme, isDesktop: false),
    chipTheme: tallyChipTheme(scheme, isDesktop: false),
    segmentedButtonTheme: tallySegmentedButtonTheme(scheme, isDesktop: false),
    filledButtonTheme: tallyPrimaryButtonTheme(scheme, isDesktop: false),
    outlinedButtonTheme: tallySoftOutlinedButtonTheme(scheme, isDesktop: false),
    textButtonTheme: tallyTextButtonTheme(scheme),
    useMaterial3: true,
  );
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  Future<void> scrollToKey(WidgetTester tester, Key key) async {
    final target = find.byKey(key);
    final scrollable = find.byType(Scrollable).first;
    if (target.evaluate().isEmpty) {
      final offstageMatch = find.byKey(key, skipOffstage: false).evaluate();
      var scrollUp = false;
      if (offstageMatch.isNotEmpty) {
        final ro = offstageMatch.first.renderObject;
        if (ro is RenderBox && ro.hasSize) {
          scrollUp = ro.localToGlobal(Offset.zero).dy < 80;
        }
      }
      try {
        await tester.scrollUntilVisible(
          target,
          scrollUp ? -180 : 180,
          scrollable: scrollable,
        );
      } on StateError {
        await tester.scrollUntilVisible(
          target,
          scrollUp ? 180 : -180,
          scrollable: scrollable,
        );
      }
    } else {
      await tester.ensureVisible(target);
    }
    await settle(tester);
  }

  testWidgets(
    'McpSettingsPage (F-039): toggles listener, permission tiers, LAN IP switcher, client format selector (http/streamableHttp/streamable-http), port rollback & disconnect retry',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<Object?, Object?>;
              copiedText = args['text'] as String?;
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      late final AppDatabase db;
      late final McpServerService service;
      final fakeBinding = _FakeMcpHttpBinding();
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
        service = McpServerService(db, httpBinding: fakeBinding);
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            mcpServerServiceProvider.overrideWith((ref) async => service),
          ],
          child: MaterialApp(
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
            theme: _buildTestTheme(Brightness.light),
            home: const McpSettingsPage(),
          ),
        ),
      );
      await settle(tester);

      expect(find.byKey(const Key('mcp_settings_page')), findsOneWidget);
      expect(find.text('MCP 服务'), findsOneWidget);
      expect(find.text('MCP 服务 (AI Agents)'), findsNothing);
      expect(find.textContaining('256-bit CSPRNG'), findsNothing);
      expect(find.textContaining('(0.0.0.0)'), findsNothing);
      expect(find.textContaining('(JSON-RPC 2.0)'), findsNothing);
      expect(find.text('已停止'), findsOneWidget);

      // 1. Port conflict on initial enable: switch stays OFF, error banner appears!
      fakeBinding.failNextBind = true;
      await tester.tap(find.byKey(const Key('mcp_enable_switch')));
      await settle(tester);
      expect(find.text('已停止'), findsOneWidget);
      expect(find.byKey(const Key('mcp_error_banner')), findsOneWidget);
      expect((await tester.runAsync(service.getConfig))!.enabled, isFalse);

      // 2. Enable server cleanly -> status badge updates to 运行中
      await tester.tap(find.byKey(const Key('mcp_enable_switch')));
      await settle(tester);
      expect(find.text('运行中'), findsOneWidget);
      expect(service.currentStatus.isRunning, isTrue);

      // 3. Simulate unexpected socket disconnect -> status shows 已停止 + 重新启动监听 button!
      fakeBinding.boundServers.last.simulateDisconnect();
      await settle(tester);
      expect(find.text('已停止'), findsOneWidget);
      expect(find.byKey(const Key('mcp_retry_bind_button')), findsOneWidget);
      await tester.tap(find.byKey(const Key('mcp_retry_bind_button')));
      await settle(tester);
      expect(find.text('运行中'), findsOneWidget);
      expect(service.currentStatus.isRunning, isTrue);

      // 4. Switch permission tier to 完整读写 via inline option sub-page
      await scrollToKey(tester, const Key('mcp_permission_tier_segmented'));
      await tester.tap(find.byKey(const Key('mcp_permission_tier_segmented')));
      await settle(tester);
      expect(find.byKey(kTallyInlineBackButtonKey), findsOneWidget);
      await tester.tap(
        find.byKey(const Key('mcp_permission_tier_option_full_access')),
      );
      await settle(tester);
      expect(
        (await tester.runAsync(service.getConfig))!.permissionTier,
        McpPermissionTier.fullAccess,
      );
      expect(find.byKey(const Key('mcp_full_access_warning')), findsOneWidget);

      // 5. Enable LAN -> forces requireAuth switch locked ON and shows LAN IP selector
      await scrollToKey(tester, const Key('mcp_bind_lan_switch'));
      await tester.tap(find.byKey(const Key('mcp_bind_lan_switch')));
      await settle(tester);
      final authSwitch = tester.widget<Switch>(
        find.byKey(const Key('mcp_require_auth_switch')),
      );
      expect(authSwitch.value, isTrue);
      expect(authSwitch.onChanged, isNull);

      // Select second NIC ('10.0.1.25') via inline LAN IP sub-page
      await scrollToKey(tester, const Key('mcp_lan_ip_select'));
      await tester.tap(find.byKey(const Key('mcp_lan_ip_select')));
      await settle(tester);
      expect(
        find.byKey(const Key('mcp_refresh_lan_ips_button')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('mcp_lan_ip_option_10.0.1.25')));
      await settle(tester);

      // 6. Edit port via inline sub-page (first simulate port conflict -> rolls back to 39179 & stays running!)
      fakeBinding.failNextBind = true;
      await scrollToKey(tester, const Key('mcp_port_tile'));
      await tester.tap(find.byKey(const Key('mcp_port_tile')));
      await settle(tester);
      expect(find.byKey(kTallyInlineBackButtonKey), findsOneWidget);
      await tester.enterText(find.byKey(const Key('mcp_port_input')), '45120');
      await tester.tap(find.byKey(const Key('mcp_port_save_button')));
      await settle(tester);
      expect((await tester.runAsync(service.getConfig))!.port, 39179);
      expect(service.currentStatus.isRunning, isTrue);

      // Now change port to 45120 cleanly
      await scrollToKey(tester, const Key('mcp_port_tile'));
      await tester.tap(find.byKey(const Key('mcp_port_tile')));
      await settle(tester);
      await tester.enterText(find.byKey(const Key('mcp_port_input')), '45120');
      await tester.tap(find.byKey(const Key('mcp_port_save_button')));
      await settle(tester);
      expect((await tester.runAsync(service.getConfig))!.port, 45120);
      expect(service.currentStatus.port, 45120);

      // 7. Reveal & regenerate token
      final oldToken = (await tester.runAsync(service.getConfig))!.authToken;
      await scrollToKey(tester, const Key('mcp_token_visibility_button'));
      await tester.tap(find.byKey(const Key('mcp_token_visibility_button')));
      await settle(tester);
      expect(find.text(oldToken), findsAtLeastNWidgets(1));

      await scrollToKey(tester, const Key('mcp_token_regenerate_button'));
      await tester.tap(find.byKey(const Key('mcp_token_regenerate_button')));
      await settle(tester);
      await tester.tap(
        find.byKey(const Key('mcp_token_regenerate_confirm_button')),
      );
      await settle(tester);
      final newToken = (await tester.runAsync(service.getConfig))!.authToken;
      expect(newToken, isNot(equals(oldToken)));

      // 8. Copy default client config JSON ('http' + selected NIC '10.0.1.25')
      await scrollToKey(tester, const Key('mcp_copy_client_config_button'));
      await tester.tap(find.byKey(const Key('mcp_copy_client_config_button')));
      await settle(tester);
      expect(copiedText, isNotNull);
      final parsedDefault = jsonDecode(copiedText!) as Map<String, Object?>;
      final tallyDefault =
          (parsedDefault['mcpServers']! as Map<String, Object?>)['tallyisle']!
              as Map<String, Object?>;
      expect(tallyDefault['type'], 'http');
      expect(tallyDefault['url'], 'http://10.0.1.25:45120/mcp');
      expect(
        (tallyDefault['headers']! as Map)['Authorization'],
        'Bearer $newToken',
      );

      // Switch client format to Cherry Studio / Cline ('streamableHttp') and copy
      await scrollToKey(tester, const Key('mcp_client_format_select'));
      await tester.tap(find.byKey(const Key('mcp_client_format_select')));
      await settle(tester);
      await tester.tap(
        find.byKey(const Key('mcp_client_format_option_streamableHttp')),
      );
      await settle(tester);
      await scrollToKey(tester, const Key('mcp_copy_client_config_button'));
      await tester.tap(find.byKey(const Key('mcp_copy_client_config_button')));
      await settle(tester);
      final tallyCamel =
          ((jsonDecode(copiedText!) as Map<String, Object?>)['mcpServers']!
                  as Map<String, Object?>)['tallyisle']!
              as Map<String, Object?>;
      expect(tallyCamel['type'], 'streamableHttp');

      // 9. Scroll down to verify available tools summary card renders cleanly
      await scrollToKey(tester, const Key('mcp_tools_summary_card'));
      expect(find.byKey(const Key('mcp_tools_summary_card')), findsOneWidget);
      expect(find.textContaining('新增与待确认账单'), findsOneWidget);
      expect(find.textContaining('新增与草稿工具'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      await tester.runAsync(service.dispose);
      await tester.runAsync(db.close);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'McpSettingsPage responsive geometry check: zero overflow at 360x640 (1.2x text scale, Light & Dark, LAN enabled) and 960x800',
    (tester) async {
      late final AppDatabase db;
      late final McpServerService service;
      final fakeBinding = _FakeMcpHttpBinding();
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
        service = McpServerService(db, httpBinding: fakeBinding);
      });
      await tester.runAsync(() async {
        final cfg = await service.getConfig();
        await service.saveConfig(cfg.copyWith(enabled: true, bindLan: true));
      });

      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      for (final viewport in const <Size>[Size(360, 640), Size(960, 800)]) {
        for (final brightness in Brightness.values) {
          tester.view.physicalSize = viewport;
          tester.view.devicePixelRatio = 1.0;
          await tester.pumpWidget(
            ProviderScope(
              retry: (_, _) => null,
              overrides: [
                databaseProvider.overrideWith((ref) async => db),
                mcpServerServiceProvider.overrideWith((ref) async => service),
              ],
              child: MaterialApp(
                localizationsDelegates: GlobalMaterialLocalizations.delegates,
                supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
                theme: _buildTestTheme(brightness),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(textScaler: const TextScaler.linear(1.2)),
                  child: child!,
                ),
                home: const McpSettingsPage(),
              ),
            ),
          );
          await settle(tester);
          expect(tester.takeException(), isNull);

          final listFinder = find.byKey(const Key('mcp_settings_list'));
          for (var step = 0; step < 7; step++) {
            await tester.drag(listFinder, const Offset(0, -260));
            await tester.pump(const Duration(milliseconds: 50));
            expect(tester.takeException(), isNull);
          }
        }
      }

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      await tester.runAsync(service.dispose);
      await tester.runAsync(db.close);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'McpSettingsPage inline sub-pages: push + back button & Esc pop without dismissing outer route; ultra-narrow 320px @ 1.8x zero overflow',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      late final AppDatabase db;
      late final McpServerService service;
      final fakeBinding = _FakeMcpHttpBinding();
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
        service = McpServerService(db, httpBinding: fakeBinding);
        final cfg = await service.getConfig();
        await service.saveConfig(cfg.copyWith(enabled: true, bindLan: true));
      });

      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            mcpServerServiceProvider.overrideWith((ref) async => service),
          ],
          child: MaterialApp(
            navigatorKey: navKey,
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
            theme: _buildTestTheme(Brightness.light),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(1.8)),
              child: child!,
            ),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: TextButton(
                    key: const Key('open_mcp_page_btn'),
                    onPressed: () => Navigator.of(ctx).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const McpSettingsPage(),
                      ),
                    ),
                    child: const Text('打开'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);

      await tester.tap(find.byKey(const Key('open_mcp_page_btn')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('mcp_settings_page')), findsOneWidget);

      // Push permission tier sub-page -> pop via inline back button
      await scrollToKey(tester, const Key('mcp_permission_tier_segmented'));
      await tester.tap(find.byKey(const Key('mcp_permission_tier_segmented')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(kTallyInlineBackButtonKey), findsOneWidget);

      await tester.tap(find.byKey(kTallyInlineBackButtonKey));
      await settle(tester);
      expect(find.byKey(kTallyInlineBackButtonKey), findsNothing);
      expect(find.byKey(const Key('mcp_settings_page')), findsOneWidget);

      // Push port sub-page -> pop via Esc without closing McpSettingsPage route
      await scrollToKey(tester, const Key('mcp_port_tile'));
      await tester.tap(find.byKey(const Key('mcp_port_tile')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('mcp_port_input')), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byKey(const Key('mcp_port_input')), findsNothing);
      expect(find.byKey(const Key('mcp_settings_page')), findsOneWidget);
      expect(navKey.currentState!.canPop(), isTrue);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.runAsync(service.dispose);
      await tester.runAsync(db.close);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'Embedded McpSettingsBodyView (without outer TallyInlineStackScaffold) supports local inline sub-page push, selection, back button, Esc, and PopScope',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      late final AppDatabase db;
      late final McpServerService service;
      final fakeBinding = _FakeMcpHttpBinding();
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
        service = McpServerService(db, httpBinding: fakeBinding);
        final cfg = await service.getConfig();
        await service.saveConfig(cfg.copyWith(enabled: true, bindLan: true));
      });

      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            mcpServerServiceProvider.overrideWith((ref) async => service),
          ],
          child: MaterialApp(
            navigatorKey: navKey,
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
            theme: _buildTestTheme(Brightness.light),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: TextButton(
                    key: const Key('open_embedded_mcp_btn'),
                    onPressed: () => Navigator.of(ctx).push(
                      MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                          appBar: AppBar(title: const Text('外部联动与组件')),
                          body: const McpSettingsBodyView(),
                        ),
                      ),
                    ),
                    child: const Text('打开'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);

      await tester.tap(find.byKey(const Key('open_embedded_mcp_btn')));
      await settle(tester);
      expect(find.text('外部联动与组件'), findsOneWidget);
      expect(find.byKey(const Key('mcp_settings_page')), findsOneWidget);

      // 1. Push permission tier sub-page locally -> header shows inline back button + title, Esc pops sub-page only
      await scrollToKey(tester, const Key('mcp_permission_tier_segmented'));
      await tester.tap(find.byKey(const Key('mcp_permission_tier_segmented')));
      await settle(tester);
      expect(find.byKey(kTallyInlineBackButtonKey), findsOneWidget);
      expect(
        find.byKey(const Key('mcp_permission_tier_option_read_only')),
        findsOneWidget,
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byKey(kTallyInlineBackButtonKey), findsNothing);
      expect(find.byKey(const Key('mcp_settings_page')), findsOneWidget);
      expect(navKey.currentState!.canPop(), isTrue);

      // 2. Push client format sub-page locally -> system back (maybePop) pops local sub-page before dismissing outer route
      await scrollToKey(tester, const Key('mcp_client_format_select'));
      await tester.tap(find.byKey(const Key('mcp_client_format_select')));
      await settle(tester);
      expect(find.byKey(kTallyInlineBackButtonKey), findsOneWidget);

      await navKey.currentState!.maybePop();
      await settle(tester);
      expect(find.byKey(kTallyInlineBackButtonKey), findsNothing);
      expect(find.byKey(const Key('mcp_settings_page')), findsOneWidget);
      expect(navKey.currentState!.canPop(), isTrue);

      // 3. Push permission tier sub-page locally -> select 仅只读 saves and auto-pops
      await tester.scrollUntilVisible(
        find.byKey(const Key('mcp_permission_tier_segmented')),
        -180,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('mcp_permission_tier_segmented')));
      await settle(tester);
      await tester.tap(
        find.byKey(const Key('mcp_permission_tier_option_read_only')),
      );
      await settle(tester);
      expect(find.byKey(kTallyInlineBackButtonKey), findsNothing);
      expect(
        (await tester.runAsync(service.getConfig))!.permissionTier,
        McpPermissionTier.readOnly,
      );

      // 4. Push port sub-page locally -> back button returns cleanly
      await scrollToKey(tester, const Key('mcp_port_tile'));
      await tester.tap(find.byKey(const Key('mcp_port_tile')));
      await settle(tester);
      expect(find.byKey(const Key('mcp_port_input')), findsOneWidget);
      await tester.tap(find.byKey(kTallyInlineBackButtonKey));
      await settle(tester);
      expect(find.byKey(const Key('mcp_port_input')), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.runAsync(service.dispose);
      await tester.runAsync(db.close);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'Embedded McpSettingsBodyView inside TabBarView resets local inline sub-page on tab switch so system back pops route on first press',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      late final AppDatabase db;
      late final McpServerService service;
      final fakeBinding = _FakeMcpHttpBinding();
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
        service = McpServerService(db, httpBinding: fakeBinding);
      });

      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            mcpServerServiceProvider.overrideWith((ref) async => service),
          ],
          child: MaterialApp(
            navigatorKey: navKey,
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
            theme: _buildTestTheme(Brightness.light),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: TextButton(
                    key: const Key('open_hub_tabs_btn'),
                    onPressed: () => Navigator.of(ctx).push(
                      MaterialPageRoute<void>(
                        builder: (_) => DefaultTabController(
                          length: 2,
                          initialIndex: 1,
                          child: Scaffold(
                            appBar: AppBar(
                              title: const Text('外部联动与组件'),
                              bottom: const TabBar(
                                tabs: [
                                  Tab(
                                    key: Key('test_tab_url_scheme'),
                                    text: '快捷链接',
                                  ),
                                  Tab(key: Key('test_tab_mcp'), text: 'MCP 服务'),
                                ],
                              ),
                            ),
                            body: const TabBarView(
                              children: [
                                Center(child: Text('快捷链接内容')),
                                McpSettingsBodyView(),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    child: const Text('打开'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);

      await tester.tap(find.byKey(const Key('open_hub_tabs_btn')));
      await settle(tester);
      expect(find.byKey(const Key('mcp_settings_page')), findsOneWidget);

      // Push an MCP inline sub-page while on tab 1
      final mcpListScrollable = find.descendant(
        of: find.byKey(const Key('mcp_settings_list')),
        matching: find.byType(Scrollable),
      );
      await tester.scrollUntilVisible(
        find.byKey(const Key('mcp_permission_tier_segmented')),
        180,
        scrollable: mcpListScrollable,
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('mcp_permission_tier_segmented')));
      await settle(tester);
      expect(find.byKey(kTallyInlineBackButtonKey), findsOneWidget);

      // Switch to tab 0 -> off-screen MCP sub-page must reset to root so PopScope is unblocked
      await tester.tap(find.byKey(const Key('test_tab_url_scheme')));
      await settle(tester);
      expect(find.text('快捷链接内容'), findsOneWidget);
      expect(find.byKey(kTallyInlineBackButtonKey), findsNothing);

      // System back must pop the enclosing hub route immediately on the first press
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byKey(const Key('open_hub_tabs_btn')), findsOneWidget);
      expect(navKey.currentState!.canPop(), isFalse);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.runAsync(service.dispose);
      await tester.runAsync(db.close);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'AssetsPage persists hideAssetMoney eye toggle to AppSettings in ti_preference',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      late final AppDatabase db;
      final reminderScheduler = InMemoryReminderScheduler();
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
        final ledger = LedgerService(db);
        await ledger.createAsset(
          commandId: 'eye-seed-card',
          name: '工资储蓄卡',
          initial: Money.parse('1000.00'),
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
          ],
          child: MaterialApp(
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
            theme: _buildTestTheme(Brightness.light),
            home: const AssetsPage(),
          ),
        ),
      );
      await settle(tester);
      expect(find.byTooltip('隐藏金额'), findsOneWidget);
      await tester.tap(find.byTooltip('隐藏金额'));
      await settle(tester);
      expect(find.byTooltip('显示金额'), findsOneWidget);
      final persistedAfterHide = await tester.runAsync(
        () => AppSettingsService(db).getSettings(),
      );
      expect(persistedAfterHide!.hideAssetMoney, isTrue);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      await tester.runAsync(reminderScheduler.dispose);
      await tester.runAsync(db.close);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'TallyIsleApp blocks tallyisle://addbill deep link during AppLock background timeout race',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      var nowMs = DateTime(2026, 11, 28, 9, 0, 0).millisecondsSinceEpoch;
      late final AppDatabase db;
      late final McpServerService mcpService;
      final autoBridge = InMemoryAutoBillBridge();
      final reminderScheduler = InMemoryReminderScheduler();
      final fakeBinding = _FakeMcpHttpBinding();

      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
        mcpService = McpServerService(db, httpBinding: fakeBinding);
        final ledger = LedgerService(db);
        await ledger.createAsset(
          commandId: 'dl-seed-card',
          name: '工资储蓄卡',
          initial: Money.parse('1000.00'),
        );
        final lockSvc = AppLockService(
          db,
          authenticator: UnsupportedBiometricAuthenticator(),
        );
        await lockSvc.enableAppLock(
          commandId: 'dl-seed-lock',
          pin: '1357',
          timeoutSeconds: 30,
        );
      });

      final tempDir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('mcp_widget_app_test_'),
      );
      final backupService = TallyBackupService(
        db,
        reminderService: ReminderService(db, scheduler: reminderScheduler),
        localBackupsDirectoryProvider: () async => tempDir!,
        attachmentsDirectoryProvider: () async => tempDir!,
      );

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('full-app-deeplink-lock-test'),
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            biometricAuthenticatorProvider.overrideWithValue(
              UnsupportedBiometricAuthenticator(),
            ),
            appLockClockProvider.overrideWithValue(() => nowMs),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(
              InMemoryAppWidgetBridge(),
            ),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
            mcpServerServiceProvider.overrideWith((ref) async => mcpService),
            tallyBackupServiceProvider.overrideWith(
              (ref) async => backupService,
            ),
            backupFileAccessProvider.overrideWithValue(const FileAccess()),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester);

      // Cold start shows AppLock overlay; unlock with PIN '1357'
      expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);
      for (final d in const <String>['1', '3', '5', '7']) {
        await tester.tap(find.byKey(Key('app_lock_key_$d')));
        await settle(tester);
      }
      expect(find.byKey(const Key('app_lock_overlay')), findsNothing);

      // Transition app to paused, advance clock past 30s timeout (+35s), and emit
      // tallyisle://addbill BEFORE AppLifecycleState.resumed arrives!
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await settle(tester);
      nowMs += 35 * 1000;

      autoBridge.simulateDeepLink(
        'tallyisle://addbill?type=expense&amount=66.00&cat=%E9%A4%90%E9%A5%AE&account=%E5%B7%A5%E8%B5%84%E5%82%A8%E8%93%84%E5%8D%A1&remark=%E9%94%81%E5%B1%8F%E6%8B%A6%E6%88%AA%E6%B5%8B%E8%AF%95',
      );
      await settle(tester);

      // Must NOT have written the record while timed out in background!
      final recordsWhileLocked = await tester.runAsync(
        () => db.select(db.records).get(),
      );
      expect(recordsWhileLocked, isEmpty);

      // Resume to foreground -> AppLock overlay is shown; still zero records!
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);
      expect(await tester.runAsync(() => db.select(db.records).get()), isEmpty);

      // Unlock with PIN '1357' -> queued deep link is now safely executed!
      for (final d in const <String>['1', '3', '5', '7']) {
        await tester.tap(find.byKey(Key('app_lock_key_$d')));
        await settle(tester);
      }
      final recordsAfterUnlock = await tester.runAsync(
        () => db.select(db.records).get(),
      );
      expect(recordsAfterUnlock, hasLength(1));
      expect(recordsAfterUnlock!.single.moneyMinor, BigInt.from(6600));

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      await tester.runAsync(mcpService.dispose);
      await tester.runAsync(autoBridge.dispose);
      await tester.runAsync(reminderScheduler.dispose);
      await tester.runAsync(db.close);
      await tester.runAsync(() => tempDir!.delete(recursive: true));
      await tester.pump(const Duration(seconds: 1));
    },
  );
}
