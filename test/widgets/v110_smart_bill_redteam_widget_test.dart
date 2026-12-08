import 'dart:async';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/automation/auto_bill_service.dart';
import 'package:tallyisle/data/automation/ocr_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/auto_map_rules.dart';
import 'package:tallyisle/domain/rules/ocr_bill_rules.dart';
import 'package:tallyisle/domain/rules/smart_bill_nlp_rules.dart';
import 'package:tallyisle/features/automation/auto_bill_page.dart';
import 'package:tallyisle/features/automation/automation_providers.dart';
import 'package:tallyisle/features/automation/ocr_ai_settings_page.dart';
import 'package:tallyisle/features/automation/voice_record_sheet.dart';
import 'package:tallyisle/features/common/tally_account_picker.dart';
import 'package:tallyisle/features/common/tally_button.dart';
import 'package:tallyisle/features/common/tally_card.dart';
import 'package:tallyisle/features/common/tally_form_fields.dart';
import 'package:tallyisle/features/receipt/receipt_diy_providers.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';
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

Future<void> _tearDownDb(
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

ThemeData _mobileTheme() {
  final scheme = ColorScheme.fromSeed(seedColor: const Color(0xFF2E7D6B));
  return ThemeData(
    colorScheme: scheme,
    useMaterial3: true,
    platform: TargetPlatform.android,
    cardTheme: tallyCardTheme(scheme),
    inputDecorationTheme: tallyInputDecorationTheme(scheme, isDesktop: false),
    chipTheme: tallyChipTheme(scheme, isDesktop: false),
    segmentedButtonTheme: tallySegmentedButtonTheme(scheme, isDesktop: false),
    filledButtonTheme: tallyPrimaryButtonTheme(scheme, isDesktop: false),
    outlinedButtonTheme: tallySoftOutlinedButtonTheme(scheme, isDesktop: false),
    textButtonTheme: tallyTextButtonTheme(scheme),
  );
}

final class _DelayedStartSpeechBridge implements SpeechBridge {
  Completer<bool>? startGate;
  int startListeningCalls = 0;
  int cancelListeningCalls = 0;
  int cancelWavCalls = 0;

  final StreamController<String> _partial =
      StreamController<String>.broadcast();
  final StreamController<String> _final = StreamController<String>.broadcast();
  final StreamController<SpeechErrorEvent> _err =
      StreamController<SpeechErrorEvent>.broadcast();

  void emitPartial(String t) => _partial.add(t);
  void emitError(String code, String msg) =>
      _err.add(SpeechErrorEvent(code: code, message: msg));

  @override
  Stream<String> get onSpeechPartial => _partial.stream;
  @override
  Stream<String> get onSpeechFinal => _final.stream;
  @override
  Stream<SpeechErrorEvent> get onSpeechError => _err.stream;

  @override
  Future<SpeechSttCapability> getCapability() async =>
      const SpeechSttCapability(
        supported: true,
        permissionGranted: true,
        offlineAvailable: true,
        statusLabel: '就绪',
      );

  @override
  Future<bool> requestMicrophonePermission() async => true;

  @override
  Future<WavCaptureCapability> getWavCaptureCapability() async =>
      const WavCaptureCapability(
        supported: true,
        permissionGranted: true,
        statusLabel: '就绪',
      );

  @override
  Future<bool> startListening({String locale = 'zh-CN'}) async {
    startListeningCalls++;
    final gate = startGate;
    if (gate != null) {
      return gate.future;
    }
    return true;
  }

  @override
  Future<void> stopListening() async {}

  @override
  Future<void> cancelListening() async {
    cancelListeningCalls++;
  }

  @override
  Future<bool> startWavRecording() async => true;

  @override
  Future<Uint8List> stopWavRecording() async => Uint8List(0);

  @override
  Future<void> cancelWavRecording() async {
    cancelWavCalls++;
  }

  @override
  Future<void> dispose() async {
    await _partial.close();
    await _final.close();
    await _err.close();
  }
}

void main() {
  setUpAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });

  testWidgets(
    'P0-2.1 & P2-1.4 & P2-1.5: quick sheet-close during async _startCapture cancels mic immediately, blocks re-entrant sheets, and ignores stale post-timeout error',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final speech = _DelayedStartSpeechBridge();
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            speechBridgeProvider.overrideWithValue(speech),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: MaterialApp(
              theme: _mobileTheme(),
              localizationsDelegates: const [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              supportedLocales: const [Locale('zh', 'CN')],
              home: Scaffold(
                body: Consumer(
                  builder: (ctx, ref, _) => ElevatedButton(
                    key: const Key('open_voice_btn'),
                    onPressed: () {
                      // Rapid double invoke must only open 1 VoiceRecordSheet (P2-1.5)
                      unawaited(showVoiceRecordSheet(ctx, ref));
                      unawaited(showVoiceRecordSheet(ctx, ref));
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await _settle(tester);

      speech.startGate = Completer<bool>();
      await tester.tap(find.byKey(const Key('open_voice_btn')));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);

      // Tap mic to begin async _startCapture (blocked on speech.startGate)
      await tester.tap(find.byKey(const Key('voice_record_hold_button')));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      expect(speech.startListeningCalls, 1);

      // Mobile bottom sheet has no × button; dismiss sheet BEFORE startGate completes!
      expect(find.byTooltip('关闭'), findsNothing);
      await tester.tapAt(const Offset(20, 10));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);
      expect(speech.cancelListeningCalls, greaterThanOrEqualTo(1));

      // Now complete native startListening -> stale session must immediately call cancelListening again!
      final cancelsBefore = speech.cancelListeningCalls;
      speech.startGate!.complete(true);
      await _settle(tester);
      expect(speech.cancelListeningCalls, greaterThan(cancelsBefore));

      // Reopen normally, finish via 900ms timeout fallback, then emit late onSpeechError at 1.2s
      speech.startGate = null;
      await tester.tap(find.byKey(const Key('open_voice_btn')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('voice_record_hold_button')));
      await _settle(tester);
      speech.emitPartial('早饭买包子花了8块');
      await tester.pump();
      await tester.tap(find.byKey(const Key('voice_record_finish_button')));
      await tester.pump(const Duration(milliseconds: 950));
      await _settle(tester);
      expect(find.byKey(const Key('voice_confirm_card')), findsOneWidget);

      // Late error after session finished must NOT slap error banner onto confirm card
      speech.emitError('ERROR_7', '迟到的底层识别超时');
      await _settle(tester);
      expect(find.byKey(const Key('voice_permission_banner')), findsNothing);
      expect(find.byKey(const Key('voice_confirm_card')), findsOneWidget);

      await _tearDownDb(
        tester,
        db,
        extraDisposers: [
          speech.dispose,
          autoBridge.dispose,
          widgetBridge.dispose,
        ],
      );
    },
  );

  testWidgets(
    'P0-3: VoiceRecordSheet never blind-guesses category or auto-books default/tail card, and Undo SnackBar reopens draft',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final speech = InMemorySpeechBridge();
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();

      late int wechatId;
      await tester.runAsync(() async {
        await db.select(db.accountBooks).get();
        wechatId = await ledger.createAsset(
          commandId: 'seed-wx',
          name: '微信零钱',
          type: AssetType.normal,
          initial: Money.minor(BigInt.from(20000)),
        );
        await ledger.createAsset(
          commandId: 'seed-card',
          name: '招行卡(8821)',
          type: AssetType.normal,
          initial: Money.minor(BigInt.from(50000)),
        );
        final autoSvc = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: autoBridge,
        );
        await autoSvc.saveSettings(
          commandId: 'cfg-voice-auto',
          settings: const AutoBillSettings(voiceAutoConfirmWhenComplete: true),
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            speechBridgeProvider.overrideWithValue(speech),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
            diyToolbarConfigProvider.overrideWith(
              (ref) => Stream.value(
                DiyToolbarConfig.normalize(
                  DiyToolbarConfig.defaults().items,
                  autoSelectDefaultAccount: true,
                  defaultAccountId: wechatId,
                ),
              ),
            ),
          ],
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: MaterialApp(
              theme: _mobileTheme(),
              localizationsDelegates: const [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              supportedLocales: const [Locale('zh', 'CN')],
              home: Scaffold(
                body: Consumer(
                  builder: (ctx, ref, _) => ElevatedButton(
                    key: const Key('open_voice_btn'),
                    onPressed: () => showVoiceRecordSheet(ctx, ref),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await _settle(tester);

      // 1. "花了100" has NO category cue -> must stay on confirm card with 待选分类, zero DB records!
      await tester.tap(find.byKey(const Key('open_voice_btn')));
      await _settle(tester);
      speech.autoFinalTranscriptOnStop = '花了100';
      await tester.tap(find.byKey(const Key('voice_record_hold_button')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('voice_record_finish_button')));
      await _settle(tester);

      expect(find.byKey(const Key('voice_confirm_card')), findsOneWidget);
      expect(find.text('待选分类'), findsOneWidget);
      expect(await tester.runAsync(() => db.select(db.records).get()), isEmpty);

      // Close mobile sheet via barrier tap
      await tester.tapAt(const Offset(20, 10));
      await _settle(tester);

      // 2. "早饭买豆浆尾号8821花了6块" has category cue, but 4-digit card tail must NOT auto-confirm!
      await tester.tap(find.byKey(const Key('open_voice_btn')));
      await _settle(tester);
      speech.autoFinalTranscriptOnStop = '早饭买豆浆尾号8821花了6块';
      await tester.tap(find.byKey(const Key('voice_record_hold_button')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('voice_record_finish_button')));
      await _settle(tester);

      expect(find.byKey(const Key('voice_confirm_card')), findsOneWidget);
      expect(await tester.runAsync(() => db.select(db.records).get()), isEmpty);
      await tester.tapAt(const Offset(20, 10));
      await _settle(tester);

      // 3. Explicit category + unambiguous account auto-confirms, and Undo reopens draft!
      await tester.tap(find.byKey(const Key('open_voice_btn')));
      await _settle(tester);
      speech.autoFinalTranscriptOnStop = '早饭买煎饼微信花了9块5';
      await tester.tap(find.byKey(const Key('voice_record_hold_button')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('voice_record_finish_button')));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);

      final snackAction = tester.widget<SnackBarAction>(
        find.byType(SnackBarAction),
      );
      snackAction.onPressed();
      await _settle(tester, 14);

      expect(await tester.runAsync(() => db.select(db.records).get()), isEmpty);
      // Restored editable draft sheet is back open!
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
      expect(find.byKey(const Key('voice_confirm_card')), findsOneWidget);
      final amtField = tester.widget<TextField>(
        find.byKey(const Key('voice_confirm_amount_input')),
      );
      expect(amtField.controller?.text, '9.50');

      await _tearDownDb(
        tester,
        db,
        extraDisposers: [
          speech.dispose,
          autoBridge.dispose,
          widgetBridge.dispose,
        ],
      );
    },
  );

  testWidgets(
    'P1-6.1 & P1-6.2 & P2-4.4 & P2-2.3 & P3-1: AutoBillPage dismisses child sheets/pickers on notification open, preserves currencyGroup, and masks customHeaders',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final autoBridge = InMemoryAutoBillBridge(
        status: const AccessibilityBridgeStatus.android(enabled: true),
        notificationListenerStatus:
            const AutoBillPermissionStatus.notificationListener(enabled: true),
      );
      final widgetBridge = InMemoryAppWidgetBridge();

      late int draftAId;
      late int draftBId;
      await tester.runAsync(() async {
        await db.select(db.accountBooks).get();
        await ledger.createAsset(
          commandId: 'seed-a1',
          name: '微信零钱',
          type: AssetType.normal,
          initial: Money.minor(BigInt.from(30000)),
        );
        final svc = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: autoBridge,
        );
        draftAId = (await svc.ingestPaymentText(
          commandId: 'mk-draft-a',
          rawText: '微信支付\n瑞幸咖啡\n-¥18.50',
          packageName: 'com.tencent.mm',
          capturedAtMs: 1764900000000,
        ))!;
        draftBId = (await svc.ingestPaymentText(
          commandId: 'mk-draft-b',
          rawText: '支付宝\n付款成功\n收款方：喜茶\n¥26.00',
          packageName: 'com.eg.android.AlipayGphone',
          capturedAtMs: 1764900060000,
        ))!;
        await svc.saveCustomRegexRules(
          commandId: 'seed-curr-grp',
          rules: const [
            CustomRegexExtractRule(
              id: 'fx_rule',
              name: '外币短信',
              sourceFilter: '短信',
              pattern: r'消费\s*(USD|EUR)\s*(\d+\.\d{2})',
              currencyGroup: 1,
              amountGroup: 2,
            ),
          ],
        );
      });

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWith((ref) async => db),
          autoBillBridgeProvider.overrideWithValue(autoBridge),
          appWidgetBridgeProvider.overrideWithValue(widgetBridge),
        ],
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: MaterialApp(
              theme: _mobileTheme(),
              localizationsDelegates: const [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              supportedLocales: const [Locale('zh', 'CN')],
              home: const AutoBillPage(initialTab: 'drafts'),
            ),
          ),
        ),
      );
      await _settle(tester);

      // Open Strategy Settings -> inline Custom Regex sub-page -> edit rule and verify currencyGroup preserved (P2-4.4)
      await tester.tap(
        find.byKey(const Key('auto_bill_open_strategy_sheet_button')),
      );
      await _settle(tester);
      await tester.ensureVisible(
        find.byKey(const Key('auto_bill_strategy_custom_regex_button')),
      );
      await _settle(tester);
      await tester.tap(
        find.byKey(const Key('auto_bill_strategy_custom_regex_button')),
      );
      await _settle(tester);
      expect(
        find.byType(Dialog).evaluate().length +
            find.byType(BottomSheet).evaluate().length,
        1,
      );
      expect(find.text('外币短信'), findsOneWidget);
      await tester.tap(find.byKey(const Key('custom_regex_edit_fx_rule')));
      await _settle(tester);
      expect(
        find.byType(Dialog).evaluate().length +
            find.byType(BottomSheet).evaluate().length,
        1,
      );
      if (find
          .byKey(const Key('custom_regex_currency_group_input'))
          .evaluate()
          .isEmpty) {
        await tester.ensureVisible(
          find.byKey(const Key('custom_regex_toggle_groups_button')),
        );
        await _settle(tester);
        await tester.tap(
          find.byKey(const Key('custom_regex_toggle_groups_button')),
        );
        await _settle(tester);
      }
      expect(
        find.byKey(const Key('custom_regex_currency_group_input')),
        findsOneWidget,
      );
      await tester.ensureVisible(
        find.byKey(const Key('custom_regex_save_button')),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('custom_regex_save_button')));
      await _settle(tester);

      final rulesAfterEdit = await tester.runAsync(() async {
        final svc = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: autoBridge,
        );
        return svc.getCustomRegexRules();
      });
      expect(rulesAfterEdit!.single.currencyGroup, 1);

      // P1-6.1: While Strategy + CustomRegex sheets are covering AutoBillPage, notification requests Draft A!
      container
          .read(pendingAutoBillDraftOpenProvider.notifier)
          .requestOpen(draftId: draftAId);
      await _settle(tester);
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsOneWidget,
      );
      expect(find.text('瑞幸咖啡'), findsWidgets);

      // P1-6.2: Open secondary Account Picker on top of Draft A's ConfirmDraftPanel, then request Draft B!
      await tester.tap(find.byType(TallyAccountSelectField));
      await _settle(tester);
      container
          .read(pendingAutoBillDraftOpenProvider.notifier)
          .requestOpen(draftId: draftBId);
      await _settle(tester);
      // Only ONE ConfirmDraftPanel exists (Draft B: 喜茶), zero stacked dialogs!
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsOneWidget,
      );
      final remarkField = tester.widget<TextField>(
        find.byKey(const Key('confirm_draft_remark_input')),
      );
      expect(remarkField.controller?.text, '喜茶');

      // Reviewer Round-3 (P1-6.2 same-draft re-tap): Open Account Picker on top of Draft B,
      // then tap Draft B's notification AGAIN (`draftBId`)! Must dismiss picker and keep Draft B's
      // ConfirmDraftPanel open (never leaving 0 dialogs due to pop-before-early-return race)!
      await tester.tap(find.byType(TallyAccountSelectField));
      await _settle(tester);
      container
          .read(pendingAutoBillDraftOpenProvider.notifier)
          .requestOpen(draftId: draftBId);
      await _settle(tester);
      expect(
        find.byKey(const Key('auto_bill_confirm_draft_dialog')),
        findsOneWidget,
      );
      final remarkFieldSameRetap = tester.widget<TextField>(
        find.byKey(const Key('confirm_draft_remark_input')),
      );
      expect(remarkFieldSameRetap.controller?.text, '喜茶');

      // P2-2.3 & P3-1: OcrAiSettingsPage customHeaders masking + customPrompt maxLength=1000
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: _mobileTheme(),
            localizationsDelegates: const [
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            supportedLocales: const [Locale('zh', 'CN')],
            home: const OcrAiSettingsPage(
              initialOcr: OcrEndpointConfig(
                mode: OcrModePreference.customHttp,
                endpointUrl: 'https://ocr.example.com/v1',
                customHeaders: {
                  'Authorization': 'Bearer secret',
                  'X-Tenant-Id': 'corp-42',
                },
              ),
              initialAi: AiBillParserConfig(
                enabled: true,
                baseUrl: 'https://api.example.com/v1',
                model: 'gpt-4o-mini',
                customHeaders: {'X-Api-Key': 'secret-2', 'X-Org': 'org-9'},
              ),
            ),
          ),
        ),
      );
      await _settle(tester);

      final ocrHdrField = tester.widget<TextField>(
        find.byKey(const Key('ocr_custom_headers_input')),
      );
      expect(ocrHdrField.obscureText, isTrue);

      await tester.tap(
        find.byKey(const Key('ocr_custom_headers_visibility_toggle')),
      );
      await _settle(tester);
      final ocrHdrUnmasked = tester.widget<TextField>(
        find.byKey(const Key('ocr_custom_headers_input')),
      );
      expect(ocrHdrUnmasked.obscureText, isFalse);
      expect(ocrHdrUnmasked.maxLines, 2);

      final aiPromptField = tester.widget<TextField>(
        find.byKey(const Key('ocr_ai_custom_prompt_input')),
      );
      expect(aiPromptField.maxLength, 1000);

      await _tearDownDb(
        tester,
        db,
        extraDisposers: [
          () async => container.dispose(),
          autoBridge.dispose,
          widgetBridge.dispose,
        ],
      );
    },
  );

  testWidgets(
    'Round-2 P3-2: VoiceRecordSheet preflights custom HTTP STT with missing microphone immediately upon opening',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      final noMicBridge = InMemorySpeechBridge(
        sttCapability: const SpeechSttCapability.unsupported(),
        wavCapability: const WavCaptureCapability.unsupported(
          '未检测到可用的音频输入设备，请连接麦克风后重试',
        ),
      );

      await tester.runAsync(() async {
        final ocrSvc = OcrService(db, bridge: autoBridge);
        await ocrSvc.saveSpeechConfig(
          commandId: 'cfg-custom-stt-nomic',
          config: const SpeechEngineConfig(
            mode: SpeechEngineMode.customHttp,
            endpointUrl: 'https://stt.example.com/v1',
            model: 'whisper-1',
          ),
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            speechBridgeProvider.overrideWithValue(noMicBridge),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp(
              theme: _mobileTheme(),
              localizationsDelegates: const [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              supportedLocales: const [Locale('zh', 'CN')],
              home: Scaffold(
                body: Consumer(
                  builder: (ctx, ref, _) => ElevatedButton(
                    key: const Key('open_nomic_voice_btn'),
                    onPressed: () => unawaited(showVoiceRecordSheet(ctx, ref)),
                    child: const Text('Open Voice'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await _settle(tester);

      await tester.tap(find.byKey(const Key('open_nomic_voice_btn')));
      await _settle(tester);

      // Without tapping the mic button, the unavailable warning & engine settings shortcut are shown upfront!
      expect(find.byKey(const Key('voice_permission_banner')), findsOneWidget);
      expect(find.textContaining('未检测到可用的音频输入设备'), findsOneWidget);
      expect(
        find.byKey(const Key('voice_open_engine_settings_button')),
        findsOneWidget,
      );

      await _tearDownDb(
        tester,
        db,
        extraDisposers: [
          noMicBridge.dispose,
          autoBridge.dispose,
          widgetBridge.dispose,
        ],
      );
    },
  );
}
