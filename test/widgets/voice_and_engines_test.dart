import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodCall, SystemChannels;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/automation/auto_bill_service.dart';
import 'package:tallyisle/data/automation/ocr_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/ocr_bill_rules.dart';
import 'package:tallyisle/domain/rules/smart_bill_nlp_rules.dart';
import 'package:tallyisle/features/automation/automation_providers.dart';
import 'package:tallyisle/features/automation/ocr_ai_settings_page.dart';
import 'package:tallyisle/features/automation/smart_quick_sheet.dart';
import 'package:tallyisle/features/automation/voice_record_sheet.dart';
import 'package:tallyisle/features/common/tally_button.dart';
import 'package:tallyisle/features/common/tally_card.dart';
import 'package:tallyisle/features/common/tally_form_fields.dart';
import 'package:tallyisle/features/reminder/reminder_providers.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';
import 'package:tallyisle/platform/notifications.dart';
import 'package:tallyisle/platform/speech_bridge.dart';

Future<void> _settle(WidgetTester tester, [int ticks = 10]) async {
  await tester.pump();
  for (var i = 0; i < ticks; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 18)),
    );
    await tester.pump(const Duration(milliseconds: 45));
  }
}

Future<void> _tearDownWidgetDb(
  WidgetTester tester,
  AppDatabase db, {
  List<Future<void> Function()> extraDisposers = const [],
}) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await _settle(tester);
  await tester.pump(const Duration(seconds: 1));
  await tester.runAsync(() async {
    for (final d in extraDisposers) {
      await d();
    }
    await db.close();
  });
}

ThemeData _testTheme({required bool isDesktop}) {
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
    filledButtonTheme: tallyPrimaryButtonTheme(scheme, isDesktop: isDesktop),
    outlinedButtonTheme: tallySoftOutlinedButtonTheme(
      scheme,
      isDesktop: isDesktop,
    ),
    textButtonTheme: tallyTextButtonTheme(scheme),
  );
}

void main() {
  setUpAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });

  test('pendingAutoBillDraftOpenProvider increments seq monotonically', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(
      container.read(pendingAutoBillDraftOpenProvider),
      equals((seq: 0, draftId: null, captureId: null)),
    );

    final notifier = container.read(pendingAutoBillDraftOpenProvider.notifier);
    notifier.requestOpen(captureId: 'cap-101');
    expect(
      container.read(pendingAutoBillDraftOpenProvider),
      equals((seq: 1, draftId: null, captureId: 'cap-101')),
    );

    notifier.requestOpen(draftId: 42, captureId: 'cap-101');
    expect(
      container.read(pendingAutoBillDraftOpenProvider),
      equals((seq: 2, draftId: 42, captureId: 'cap-101')),
    );

    notifier.consume(seq: 2);
    expect(
      container.read(pendingAutoBillDraftOpenProvider),
      equals((seq: 2, draftId: null, captureId: null)),
    );
  });

  testWidgets(
    'VoiceRecordSheet: slide-up cancel, default confirm spoken transfer, and voiceAutoConfirmWhenComplete with Undo SnackBar',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      final speechBridge = InMemorySpeechBridge();

      late int cmbDebitId;
      late int cmbCreditId;
      late int wechatId;
      await tester.runAsync(() async {
        cmbDebitId = await ledger.createAsset(
          commandId: 'seed-cmb-debit',
          name: '招商银行储蓄卡',
          initial: Money.parse('5000.00'),
        );
        cmbCreditId = await ledger.createAsset(
          commandId: 'seed-cmb-credit',
          name: '招商银行信用卡',
          type: AssetType.credit,
          initial: Money.parse('-4000.00'),
          limit: Money.parse('20000.00'),
        );
        wechatId = await ledger.createAsset(
          commandId: 'seed-wechat',
          name: '微信零钱',
          initial: Money.parse('200.00'),
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
            speechBridgeProvider.overrideWithValue(speechBridge),
          ],
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: MaterialApp(
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              supportedLocales: const [Locale('zh'), Locale('en')],
              locale: const Locale('zh'),
              theme: _testTheme(isDesktop: false),
              home: Scaffold(
                body: Consumer(
                  builder: (ctx, ref, _) => Center(
                    child: FilledButton(
                      key: const Key('open_voice_sheet_btn'),
                      onPressed: () => showVoiceRecordSheet(ctx, ref),
                      child: const Text('语音记账'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await _settle(tester);

      // 1. Open VoiceRecordSheet and verify slide-up cancel
      await tester.tap(find.byKey(const Key('open_voice_sheet_btn')));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
      expect(find.textContaining('用招行储蓄卡还招行信用卡3500'), findsOneWidget);

      final holdFinder = find.byKey(const Key('voice_record_hold_button'));
      final center = tester.getCenter(holdFinder);
      final gesture = await tester.startGesture(center);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester);
      expect(speechBridge.isListening, isTrue);

      speechBridge.emitPartial('误触说话内容');
      await tester.pump();
      expect(find.text('误触说话内容'), findsOneWidget);

      // Drag upward > 36px from press origin to trigger slide-up cancel
      await gesture.moveBy(const Offset(0, -80));
      await tester.pump();
      expect(find.text('松开手指取消本次语音'), findsOneWidget);
      await gesture.up();
      await _settle(tester);
      expect(speechBridge.cancelListeningCount, greaterThanOrEqualTo(1));
      expect(find.byKey(const Key('voice_confirm_card')), findsNothing);

      // 2. Default mode: speak colloquial transfer "用招行储蓄卡还招行信用卡3500" -> expands confirm card -> save
      speechBridge.autoFinalTranscriptOnStop = '用招行储蓄卡还招行信用卡3500';
      await tester.tap(holdFinder);
      await _settle(tester);
      expect(speechBridge.isListening, isTrue);

      await tester.tap(find.byKey(const Key('voice_record_finish_button')));
      await _settle(tester);

      expect(find.byKey(const Key('voice_confirm_card')), findsOneWidget);
      final amtField = tester.widget<TextField>(
        find.byKey(const Key('voice_confirm_amount_input')),
      );
      expect(amtField.controller?.text, '3500.00');

      final saveBtn = find.byKey(const Key('voice_confirm_save_button'));
      await tester.ensureVisible(saveBtn);
      await _settle(tester);
      await tester.tap(saveBtn);
      await _settle(tester);

      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);
      final afterTransferAssets = await tester.runAsync(
        () => db.select(db.assets).get(),
      );
      final debitAfter = afterTransferAssets!.firstWhere(
        (a) => a.id == cmbDebitId,
      );
      final creditAfter = afterTransferAssets.firstWhere(
        (a) => a.id == cmbCreditId,
      );
      expect(
        debitAfter.balanceMinor,
        BigInt.from(150000),
      ); // 5000 - 3500 = 1500.00
      expect(
        creditAfter.balanceMinor,
        BigInt.from(-50000),
      ); // -4000 + 3500 = -500.00

      // 3. Enable voiceAutoConfirmWhenComplete + voiceKeepRawTranscriptRemark -> direct booking + Undo
      final autoSvc = AutoBillService(db, bridge: autoBridge);
      await tester.runAsync(
        () => autoSvc.saveSettings(
          commandId: 'enable-voice-auto',
          settings: const AutoBillSettings(
            voiceAutoConfirmWhenComplete: true,
            voiceKeepRawTranscriptRemark: true,
          ),
        ),
      );

      await tester.tap(find.byKey(const Key('open_voice_sheet_btn')));
      await _settle(tester);

      speechBridge.autoFinalTranscriptOnStop = '早饭买煎饼微信花了9块5';
      await tester.tap(find.byKey(const Key('voice_record_hold_button')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('voice_record_finish_button')));
      await _settle(tester);

      // Auto-confirmed & sheet closed immediately
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);
      expect(find.textContaining('语音已入账 ¥9.50'), findsOneWidget);
      expect(find.text('撤销'), findsOneWidget);

      final recordsBeforeUndo = await tester.runAsync(
        () => db.select(db.records).get(),
      );
      final bookedExpense = recordsBeforeUndo!.firstWhere(
        (r) => r.type == RecordType.expense,
      );
      expect(bookedExpense.moneyMinor, BigInt.from(950));
      expect(bookedExpense.remark, '早饭买煎饼微信花了9块5');
      final wechatBooked = (await tester.runAsync(
        () => db.select(db.assets).get(),
      ))!.firstWhere((a) => a.id == wechatId);
      expect(
        wechatBooked.balanceMinor,
        BigInt.from(19050),
      ); // 200.00 - 9.50 = 190.50

      // Tap Undo SnackBar action -> deletes record & restores exact balance
      final snackAction = tester.widget<SnackBarAction>(
        find.byType(SnackBarAction),
      );
      expect(snackAction.label, '撤销');
      snackAction.onPressed();
      await _settle(tester, 14);
      final wechatRestored = (await tester.runAsync(
        () => db.select(db.assets).get(),
      ))!.firstWhere((a) => a.id == wechatId);
      expect(wechatRestored.balanceMinor, BigInt.from(20000));

      await _tearDownWidgetDb(
        tester,
        db,
        extraDisposers: [
          speechBridge.dispose,
          autoBridge.dispose,
          widgetBridge.dispose,
        ],
      );
    },
  );

  testWidgets(
    'SmartQuickContent voice button responsive layout at 320px/420px and desktop Custom HTTP STT visibility',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      late AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
        await db.select(db.accountBooks).get();
      });
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      final desktopSpeechBridge = InMemorySpeechBridge(
        sttCapability: const SpeechSttCapability.unsupported(),
        wavCapability: const WavCaptureCapability(
          supported: true,
          permissionGranted: true,
          statusLabel: '麦克风录音就绪',
        ),
      );
      final ocrSvc = OcrService(db, bridge: autoBridge);

      Widget buildApp({required bool isDesktop, SpeechBridge? speechOverride}) {
        return ProviderScope(
          key: ValueKey('sq-$isDesktop-${speechOverride.hashCode}'),
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
            if (speechOverride != null)
              speechBridgeProvider.overrideWithValue(speechOverride),
          ],
          child: DesktopAdaptiveScope(
            isDesktop: isDesktop,
            child: MaterialApp(
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              supportedLocales: const [Locale('zh'), Locale('en')],
              locale: const Locale('zh'),
              theme: _testTheme(isDesktop: isDesktop),
              home: const SmartQuickBillPage(),
            ),
          ),
        );
      }

      final mobileSpeechBridge = InMemorySpeechBridge();
      // 1. Mobile 320px & 420px: voice button shown on same row, zero RenderBox overflow
      for (final width in const [320.0, 420.0]) {
        tester.view.physicalSize = Size(width, 640);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          buildApp(isDesktop: false, speechOverride: mobileSpeechBridge),
        );
        await _settle(tester);
        expect(tester.takeException(), isNull);

        final pickRect = tester.getRect(
          find.byKey(const Key('smart_quick_pick_image_button')),
        );
        final voiceRect = tester.getRect(
          find.byKey(const Key('smart_quick_voice_button')),
        );
        final pasteRect = tester.getRect(
          find.byKey(const Key('smart_quick_paste_button')),
        );
        final parseRect = tester.getRect(
          find.byKey(const Key('smart_quick_parse_button')),
        );
        expect((pickRect.top - voiceRect.top).abs(), lessThan(2.0));
        expect((voiceRect.top - pasteRect.top).abs(), lessThan(2.0));
        expect((pasteRect.top - parseRect.top).abs(), lessThan(2.0));
      }

      // 2. Desktop unconfigured native STT -> voice button hidden; configure Custom HTTP STT -> shown!
      tester.view.physicalSize = const Size(1024, 720);
      tester.view.devicePixelRatio = 1.0;
      await tester.pumpWidget(
        buildApp(isDesktop: true, speechOverride: desktopSpeechBridge),
      );
      await _settle(tester);
      expect(find.byKey(const Key('smart_quick_voice_button')), findsNothing);

      await tester.runAsync(
        () => ocrSvc.saveSpeechConfig(
          commandId: 'desk-speech-cfg',
          config: const SpeechEngineConfig(
            mode: SpeechEngineMode.customHttp,
            endpointUrl: 'http://127.0.0.1:8000/v1',
            model: 'Systran/faster-whisper-small',
          ),
        ),
      );
      await _settle(tester);
      expect(find.byKey(const Key('smart_quick_voice_button')), findsOneWidget);
      expect(tester.takeException(), isNull);

      await _tearDownWidgetDb(
        tester,
        db,
        extraDisposers: [
          mobileSpeechBridge.dispose,
          desktopSpeechBridge.dispose,
          autoBridge.dispose,
          widgetBridge.dispose,
        ],
      );
    },
  );

  testWidgets(
    'Unified OcrAiSettingsPage (智能识别引擎设置): backward-compatible keys, presets, connectivity tests, persistence, and zero overflow',
    (tester) async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() {
        HttpOverrides.global = previousOverrides;
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      late HttpServer server;
      late AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
        await db.select(db.accountBooks).get();
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          await req.drain<void>();
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'text': 'OK',
                'content': [
                  {'type': 'text', 'text': 'OK'},
                ],
                'choices': [
                  {
                    'message': {'content': 'OK'},
                  },
                ],
              }),
            );
          await req.response.close();
        });
      });

      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      final port = server.port;

      tester.view.physicalSize = const Size(420, 760);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp(
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              supportedLocales: const [Locale('zh'), Locale('en')],
              locale: const Locale('zh'),
              theme: _testTheme(isDesktop: true),
              home: OcrAiSettingsPage(
                initialOcr: OcrEndpointConfig(
                  mode: OcrModePreference.customHttp,
                  endpointUrl: 'http://127.0.0.1:$port/ocr',
                ),
                initialSpeech: SpeechEngineConfig(
                  mode: SpeechEngineMode.customHttp,
                  endpointUrl: 'http://127.0.0.1:$port/v1',
                  model: 'whisper-1',
                ),
                initialAi: AiBillParserConfig(
                  enabled: true,
                  protocol: AiApiProtocol.anthropicMessages,
                  baseUrl: 'http://127.0.0.1:$port',
                  model: 'claude-3-5-haiku-latest',
                ),
              ),
            ),
          ),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('ocr_config_dialog')), findsOneWidget);
      expect(find.text('智能识别引擎设置'), findsOneWidget);
      expect(find.byType(SwitchListTile), findsNothing);
      expect(find.byType(ActionChip), findsNothing);

      // Verify all legacy & new keys exist
      for (final keyName in const [
        'ocr_mode_segment',
        'ocr_endpoint_input',
        'ocr_apikey_input',
        'ocr_payload_format_segment',
        'ocr_file_field_input',
        'ocr_response_path_input',
        'ocr_custom_headers_input',
        'ocr_test_endpoint_button',
        'speech_mode_segment',
        'speech_preset_picker_button',
        'speech_endpoint_input',
        'speech_model_input',
        'speech_test_connection_button',
        'ocr_ai_enable_switch',
        'ocr_ai_preset_picker_button',
        'ocr_ai_protocol_select',
        'ocr_ai_baseurl_input',
        'ocr_ai_model_input',
        'ocr_ai_apikey_input',
        'ocr_ai_custom_prompt_input',
        'ocr_ai_vision_switch',
        'ocr_ai_fallback_switch',
        'ocr_ai_test_connection_button',
        'ocr_config_save_button',
        'ocr_config_clear_button',
      ]) {
        expect(
          find.byKey(Key(keyName)),
          findsOneWidget,
          reason: 'Expected Key($keyName)',
        );
      }

      // Open Speech & AI provider preset sheets and verify bottom-sheet/dialog selection
      await tester.ensureVisible(
        find.byKey(const Key('speech_preset_picker_button')),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('speech_preset_picker_button')));
      await _settle(tester);
      expect(find.text('选择语音服务商预设'), findsOneWidget);
      Navigator.of(tester.element(find.text('选择语音服务商预设'))).pop();
      await _settle(tester);

      await tester.ensureVisible(
        find.byKey(const Key('ocr_ai_preset_picker_button')),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('ocr_ai_preset_picker_button')));
      await _settle(tester);
      expect(find.text('选择 AI 服务商预设'), findsOneWidget);
      Navigator.of(tester.element(find.text('选择 AI 服务商预设'))).pop();
      await _settle(tester);

      // Test OCR endpoint button
      await tester.ensureVisible(
        find.byKey(const Key('ocr_test_endpoint_button')),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('ocr_test_endpoint_button')));
      await _settle(tester);
      expect(find.byKey(const Key('ocr_test_result_banner')), findsOneWidget);
      expect(find.textContaining('接口连通正常'), findsOneWidget);

      // Test Speech connection button
      await tester.ensureVisible(
        find.byKey(const Key('speech_test_connection_button')),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('speech_test_connection_button')));
      await _settle(tester);
      expect(
        find.byKey(const Key('speech_test_result_banner')),
        findsOneWidget,
      );
      expect(find.textContaining('语音接口连通正常'), findsOneWidget);

      // Enter customPrompt and test AI connection button
      await tester.ensureVisible(
        find.byKey(const Key('ocr_ai_custom_prompt_input')),
      );
      await _settle(tester);
      await tester.enterText(
        find.byKey(const Key('ocr_ai_custom_prompt_input')),
        '瑞幸咖啡归入餐饮，默认微信零钱',
      );
      await tester.ensureVisible(
        find.byKey(const Key('ocr_ai_test_connection_button')),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('ocr_ai_test_connection_button')));
      await _settle(tester);
      expect(
        find.byKey(const Key('ocr_ai_test_result_banner')),
        findsOneWidget,
      );
      expect(find.textContaining('连接正常'), findsOneWidget);

      // Save all 3 engine configurations to ti_preference
      await tester.tap(find.byKey(const Key('ocr_config_save_button')));
      await _settle(tester);

      final ocrSvc = OcrService(db, bridge: autoBridge);
      final autoSvc = AutoBillService(db, bridge: autoBridge);
      final savedSpeech = await tester.runAsync(ocrSvc.getSpeechConfig);
      final savedAi = await tester.runAsync(autoSvc.getAiParserConfig);
      expect(savedSpeech!.mode, SpeechEngineMode.customHttp);
      expect(savedSpeech.model, 'whisper-1');
      expect(savedAi!.protocol, AiApiProtocol.anthropicMessages);
      expect(savedAi.customPrompt, '瑞幸咖啡归入餐饮，默认微信零钱');

      await _tearDownWidgetDb(
        tester,
        db,
        extraDisposers: [
          () => server.close(force: true),
          autoBridge.dispose,
          widgetBridge.dispose,
        ],
      );
    },
  );

  testWidgets(
    'Mobile bottom bar Key("add-record") WeChat-style continuous Hold-to-Talk: default off, continuous hold opens sheet & starts mic without modal barrier onLongPressCancel, release parses, and slide-up cancels',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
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

      await tester.runAsync(() async {
        await db.select(db.accountBooks).get();
        await ledger.createAsset(
          commandId: 'seed-hold-wx',
          name: '微信零钱',
          type: AssetType.normal,
          initial: Money.parse('200.00'),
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
            speechBridgeProvider.overrideWithValue(speechBridge),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester, 16);

      // 1. Default voiceLongPressQuickRecord == false: holding '+' does NOT trigger voice recording
      final defaultHold = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('add-record'))),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);
      expect(speechBridge.isListening, isFalse);
      await defaultHold.cancel();
      await _settle(tester);

      // Normal tap still opens RecordEditorPage
      await tester.tap(find.byKey(const Key('add-record')));
      await _settle(tester);
      expect(find.byKey(const Key('editor-quick-save-btn')), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      // 2. Enable voiceLongPressQuickRecord -> continuous hold starts recording immediately across modal barrier!
      final autoSvc = AutoBillService(
        db,
        ledgerService: ledger,
        bridge: autoBridge,
      );
      // ignore: unawaited_futures
      autoSvc.saveSettings(
        commandId: 'enable-mobile-hold-voice',
        settings: const AutoBillSettings(voiceLongPressQuickRecord: true),
      );
      await _settle(tester);

      final addCenter = tester.getCenter(find.byKey(const Key('add-record')));
      final holdGesture = await tester.startGesture(addCenter);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester);

      // Concentric inline overlay is mounted at EXACT '+' coordinates (0px offset, no tutorial box, no CloseButton)!
      expect(
        find.byKey(const Key('voice_hold_inline_overlay')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
      expect(find.textContaining('支持一句话说出金额'), findsNothing);
      expect(find.byType(CloseButton), findsNothing);
      final orbCenter = tester.getCenter(
        find.byKey(const Key('voice_record_hold_button')),
      );
      expect((orbCenter - addCenter).distance, lessThan(0.5));
      expect(speechBridge.isListening, isTrue);
      expect(find.text('正在聆听… 松开识别，上滑取消'), findsOneWidget);
      expect(find.byKey(const Key('voice_record_finish_button')), findsNothing);

      speechBridge.autoFinalTranscriptOnStop = '早饭买包子微信花了8块';
      speechBridge.emitPartial('早饭买包子微信花了8块');
      await tester.pump();
      expect(find.byKey(const Key('voice_live_transcript')), findsOneWidget);
      expect(find.text('早饭买包子微信花了8块'), findsOneWidget);

      // Release finger -> automatically stops mic and parses into confirm card (and does NOT open RecordEditorPage!)
      await holdGesture.up();
      await _settle(tester);
      expect(speechBridge.isListening, isFalse);
      expect(find.byKey(const Key('voice_confirm_card')), findsOneWidget);
      expect(find.byKey(const Key('editor-quick-save-btn')), findsNothing);
      final amtField = tester.widget<TextField>(
        find.byKey(const Key('voice_confirm_amount_input')),
      );
      expect(amtField.controller?.text, '8.00');

      // Dismiss mobile sheet via barrier tap
      await tester.tapAt(const Offset(20, 10));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);

      // 3. Continuous hold + slide upward > 36dp -> shows cancel state, and release cancels & auto-closes sheet!
      final cancelsBefore = speechBridge.cancelListeningCount;
      final cancelGesture = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('add-record'))),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
      expect(speechBridge.isListening, isTrue);

      await cancelGesture.moveBy(const Offset(0, -64));
      await tester.pump();
      expect(find.text('松开手指取消本次语音'), findsOneWidget);

      await cancelGesture.up();
      await _settle(tester);
      expect(speechBridge.cancelListeningCount, greaterThan(cancelsBefore));
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);
      expect(find.byKey(const Key('editor-quick-save-btn')), findsNothing);

      // 3b. Hold-to-Talk with voiceAutoConfirmWhenComplete == true: directly books & shows Undo SnackBar with ZERO modal flash!
      // ignore: unawaited_futures
      autoSvc.saveSettings(
        commandId: 'enable-inline-auto-confirm',
        settings: const AutoBillSettings(
          voiceLongPressQuickRecord: true,
          voiceAutoConfirmWhenComplete: true,
        ),
      );
      await _settle(tester);

      speechBridge.autoFinalTranscriptOnStop = '早饭买煎饼微信花了9块5';
      final autoBookHold = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('add-record'))),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester);
      expect(
        find.byKey(const Key('voice_hold_inline_overlay')),
        findsOneWidget,
      );
      await autoBookHold.up();
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);
      expect(find.byKey(const Key('voice_confirm_card')), findsNothing);
      expect(find.textContaining('语音已入账 ¥9.50'), findsOneWidget);

      // Reset voiceAutoConfirmWhenComplete back to false for step 4
      // ignore: unawaited_futures
      autoSvc.saveSettings(
        commandId: 'reset-inline-auto-confirm',
        settings: const AutoBillSettings(
          voiceLongPressQuickRecord: true,
          voiceAutoConfirmWhenComplete: false,
        ),
      );
      await _settle(tester);

      // 4. Switch to VoiceLongPressMode.openSheetFirst:
      //    Long-press triggers mediumImpact haptic feedback and opens standby VoiceRecordSheet
      //    WITHOUT starting mic; short tap still opens RecordEditorPage!
      final haptics = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (
            MethodCall call,
          ) async {
            if (call.method == 'HapticFeedback.vibrate') {
              haptics.add('${call.arguments}');
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      // ignore: unawaited_futures
      autoSvc.saveSettings(
        commandId: 'switch-mobile-open-sheet-first',
        settings: const AutoBillSettings(
          voiceLongPressQuickRecord: true,
          voiceLongPressMode: VoiceLongPressMode.openSheetFirst,
        ),
      );
      await _settle(tester);

      // Short tap still opens regular /record/new
      await tester.tap(find.byKey(const Key('add-record')));
      await _settle(tester);
      expect(find.byKey(const Key('editor-quick-save-btn')), findsOneWidget);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      // Long-press opens standby sheet without opening mic, stays open on release, then tap panel mic button records
      haptics.clear();
      final standbyHold = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('add-record'))),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester);
      expect(haptics, contains('HapticFeedbackType.mediumImpact'));
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
      expect(speechBridge.isListening, isFalse);
      expect(speechBridge.isRecordingWav, isFalse);
      expect(find.text('按住说话，或轻点开始录音'), findsOneWidget);

      await standbyHold.up();
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
      expect(find.byKey(const Key('editor-quick-save-btn')), findsNothing);
      expect(speechBridge.isListening, isFalse);
      expect(find.text('说话时间过短，请按住麦克风说话后松开'), findsNothing);
      expect(find.text('未识别到有效语音内容，请靠近麦克风再试一次'), findsNothing);

      // Tap mic button inside the standby sheet to start recording
      speechBridge.autoFinalTranscriptOnStop = '晚饭吃面微信花了16块';
      await tester.tap(find.byKey(const Key('voice_record_hold_button')));
      await _settle(tester);
      expect(speechBridge.isListening, isTrue);
      await tester.tap(find.byKey(const Key('voice_record_finish_button')));
      await _settle(tester);
      expect(find.byKey(const Key('voice_confirm_card')), findsOneWidget);
      final standbyAmt = tester.widget<TextField>(
        find.byKey(const Key('voice_confirm_amount_input')),
      );
      expect(standbyAmt.controller?.text, '16.00');
      await tester.tapAt(const Offset(20, 10));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);

      await _tearDownWidgetDb(
        tester,
        db,
        extraDisposers: [
          speechBridge.dispose,
          reminderScheduler.dispose,
          autoBridge.dispose,
          widgetBridge.dispose,
        ],
      );
    },
  );

  testWidgets(
    'Hold-to-Talk red-team edge cases: silent empty transcript feedback, re-entrancy lock after promotion, Custom HTTP microtask failure, and mid-hold breakpoint resize (1180 -> 800 -> 390)',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      final reminderScheduler = InMemoryReminderScheduler();
      final speechBridge = InMemorySpeechBridge(
        wavCapability: const WavCaptureCapability(
          supported: true,
          permissionGranted: true,
          statusLabel: '麦克风录音就绪',
        ),
      );

      await tester.runAsync(() async {
        await ledger.createAsset(
          commandId: 'seed-edge-wechat',
          name: '微信零钱',
          initial: Money.parse('200.00'),
        );
        final autoSvc = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: autoBridge,
        );
        await autoSvc.saveSettings(
          commandId: 'enable-edge-hold-voice',
          settings: const AutoBillSettings(voiceLongPressQuickRecord: true),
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
            speechBridgeProvider.overrideWithValue(speechBridge),
            ocrHttpClientFactoryProvider.overrideWithValue(
              () => throw const Failure(
                FailureCode.remoteUnavailable,
                '自定义语音服务连接失败 (502)',
              ),
            ),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester, 16);

      // 1. Silent Hold-to-Talk release (empty final transcript) surfaces empty-speech guidance
      //    AND preserves _isVoiceRecordSheetOpen re-entrancy lock across route promotion!
      speechBridge.autoFinalTranscriptOnStop = '';
      final silentHold = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('add-record'))),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester);
      expect(speechBridge.isListening, isTrue);

      await silentHold.up();
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
      expect(find.text('未识别到有效语音内容，请靠近麦克风再试一次'), findsOneWidget);

      // Re-entrant call while promoted modal route is open must return null instead of stacking a 2nd sheet
      final openElement = tester.element(
        find.byKey(const Key('voice_record_sheet')),
      );
      final duplicateResult = await showVoiceRecordSheet(openElement);
      expect(duplicateResult, isNull);
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);

      Navigator.of(openElement).pop();
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);

      // 2. Permission denied mid-hold preserves error banner & engine shortcut upon finger release
      speechBridge.permissionDeniedMessage = '麦克风权限未授予';
      final deniedHold = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('add-record'))),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester);
      await deniedHold.up();
      await _settle(tester);
      expect(find.byKey(const Key('voice_permission_banner')), findsOneWidget);
      expect(find.text('麦克风权限未授予'), findsOneWidget);
      expect(
        find.byKey(const Key('voice_open_engine_settings_button')),
        findsOneWidget,
      );
      Navigator.of(
        tester.element(find.byKey(const Key('voice_record_sheet'))),
      ).pop();
      await _settle(tester);
      speechBridge.permissionDeniedMessage = null;

      // 2b. Domestic ROM SERVICE_UNAVAILABLE error surfaces engine settings shortcut button
      final serviceErrHold = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('add-record'))),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester);
      speechBridge.emitError(
        'SERVICE_UNAVAILABLE',
        '当前系统语音服务暂不可用或受系统限制，可在识别设置中配置自定义语音接口',
      );
      await serviceErrHold.up();
      await _settle(tester);
      expect(find.byKey(const Key('voice_permission_banner')), findsOneWidget);
      expect(
        find.byKey(const Key('voice_open_engine_settings_button')),
        findsOneWidget,
      );
      Navigator.of(
        tester.element(find.byKey(const Key('voice_record_sheet'))),
      ).pop();
      await _settle(tester);

      // 2c. System permission prompt (permissionGranted == false): suppresses AppLifecycleState.inactive during prompt!
      final permGate = Completer<bool>();
      speechBridge.sttCapability = const SpeechSttCapability(
        supported: true,
        permissionGranted: false,
        offlineAvailable: true,
        statusLabel: '需要授予麦克风权限',
      );
      speechBridge.onRequestPermission = () => permGate.future;
      final permPromptHold = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('add-record'))),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester, 4);
      expect(speechBridge.requestPermissionCount, 1);

      // Simulate Android system permission dialog putting Flutter into AppLifecycleState.inactive
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      // Must NOT kill the hold session while awaiting permission!
      expect(
        find.byKey(const Key('voice_hold_inline_overlay')),
        findsOneWidget,
      );

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      speechBridge.sttCapability = const SpeechSttCapability(
        supported: true,
        permissionGranted: true,
        offlineAvailable: true,
        statusLabel: '系统语音识别就绪',
      );
      speechBridge.onRequestPermission = null;
      speechBridge.autoFinalTranscriptOnStop = '早饭买豆浆微信花了5块';
      permGate.complete(true);
      await _settle(tester);
      expect(speechBridge.isListening, isTrue);
      await permPromptHold.up();
      await _settle(tester);
      expect(find.byKey(const Key('voice_confirm_card')), findsOneWidget);
      Navigator.of(
        tester.element(find.byKey(const Key('voice_record_sheet'))),
      ).pop();
      await _settle(tester);

      // 3. Custom HTTP STT failing immediately in a microtask on Hold-to-Talk release:
      //    zero unhandled Zone error, error banner rendered cleanly in promoted sheet!
      final ocrSvc = OcrService(db, bridge: autoBridge);
      // ignore: unawaited_futures
      ocrSvc.saveSpeechConfig(
        commandId: 'edge-custom-http-speech',
        config: const SpeechEngineConfig(
          mode: SpeechEngineMode.customHttp,
          endpointUrl: 'http://127.0.0.1:9/v1',
          model: 'whisper-1',
        ),
      );
      await _settle(tester);

      final httpFailHold = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('add-record'))),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester);
      expect(speechBridge.isRecordingWav, isTrue);

      await httpFailHold.up();
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(speechBridge.isRecordingWav, isFalse);
      expect(find.byKey(const Key('voice_permission_banner')), findsOneWidget);
      expect(find.text('自定义语音服务连接失败 (502)'), findsOneWidget);
      Navigator.of(
        tester.element(find.byKey(const Key('voice_record_sheet'))),
      ).pop();
      await _settle(tester);

      // Switch back to system native STT and test mid-hold breakpoint resizes (1180 -> 800 -> 390)
      // ignore: unawaited_futures
      ocrSvc.saveSpeechConfig(
        commandId: 'edge-native-speech',
        config: const SpeechEngineConfig(mode: SpeechEngineMode.nativeOffline),
      );
      tester.view.physicalSize = const Size(1180, 820);
      await _settle(tester);
      expect(find.byKey(const Key('desktop-sidebar')), findsOneWidget);

      final sidebarAddCenter = tester.getCenter(
        find.byKey(const Key('add-record')),
      );
      final resizeHold = await tester.startGesture(sidebarAddCenter);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
      expect(
        (tester.getCenter(find.byKey(const Key('voice_record_hold_button'))) -
                sidebarAddCenter)
            .distance,
        lessThan(0.5),
      );
      expect(speechBridge.isListening, isTrue);

      // Resize across 1080px (Expanded sidebar -> Compact rail) while finger is still held!
      tester.view.physicalSize = const Size(800, 1180);
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(speechBridge.isListening, isFalse);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);
      await resizeHold.up();
      await _settle(tester);
      expect(tester.takeException(), isNull);

      // Hold again on Compact rail (800x1180) and resize across 720px (Compact rail -> Mobile bottom bar)!
      final resizeHold720 = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('add-record'))),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
      expect(speechBridge.isListening, isTrue);

      tester.view.physicalSize = const Size(390, 844);
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(speechBridge.isListening, isFalse);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);
      await resizeHold720.up();
      await _settle(tester);
      expect(tester.takeException(), isNull);

      await _tearDownWidgetDb(
        tester,
        db,
        extraDisposers: [
          speechBridge.dispose,
          reminderScheduler.dispose,
          autoBridge.dispose,
          widgetBridge.dispose,
        ],
      );
    },
  );
}
