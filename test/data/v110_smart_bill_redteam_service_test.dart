import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart'
    show BooleanExpressionOperators, Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/automation/auto_bill_service.dart';
import 'package:tallyisle/data/automation/ocr_service.dart';
import 'package:tallyisle/data/automation/url_scheme_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/auto_map_rules.dart';
import 'package:tallyisle/domain/rules/ocr_bill_rules.dart';
import 'package:tallyisle/domain/rules/smart_bill_nlp_rules.dart';
import 'package:tallyisle/domain/rules/template_card_rules.dart'
    show BankCardType;
import 'package:tallyisle/features/automation/automation_providers.dart';
import 'package:tallyisle/features/backup/post_restore_refresh.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    HttpOverrides.global = null;
  });

  late AppDatabase db;
  late LedgerService ledger;
  var seq = 0;
  String cmd() => 'rt-cmd-${++seq}';

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    ledger = LedgerService(db);
    await db.select(db.accountBooks).get();
  });

  tearDown(() async {
    await db.close();
  });

  test(
    'P1-3.1: 4-digit tail "0002" never hits asset.id=2, duplicate tail stays null, and tail never auto-confirms',
    () async {
      // Create asset id=1 (微信零钱), asset id=2 (现金), asset id=3 (农商行储蓄卡)
      final wechatId = await ledger.createAsset(
        commandId: cmd(),
        name: '微信零钱',
        type: AssetType.normal,
        initial: Money.minor(BigInt.from(50000)),
      );
      final cashId = await ledger.createAsset(
        commandId: cmd(),
        name: '现金',
        type: AssetType.normal,
        initial: Money.minor(BigInt.from(20000)),
      );
      expect(cashId, 2);
      final ruralBankAssetId = await ledger.createAsset(
        commandId: cmd(),
        name: '农商行储蓄卡',
        type: AssetType.normal,
        initial: Money.minor(BigInt.from(100000)),
      );
      await db
          .into(db.bankCards)
          .insert(
            BankCardsCompanion.insert(
              cardType: BankCardType.debit,
              cardName: '农商银行',
              cardNo: '622888000002',
              cardOwner: '本人',
              createDate: 1762845000000,
              cardAssetId: Value(ruralBankAssetId),
            ),
          );

      final cats =
          await (db.select(db.recordCategories)..where(
                (t) =>
                    t.accountBookId.equals(1) &
                    t.type.equals(RecordType.expense),
              ))
              .get();
      final foodCat = cats.first;

      final bridge = InMemoryAutoBillBridge();
      addTearDown(bridge.dispose);
      final service = AutoBillService(
        db,
        ledgerService: ledger,
        bridge: bridge,
      );
      await service.saveSettings(
        commandId: cmd(),
        settings: const AutoBillSettings(autoConfirmMatchedRules: true),
      );
      await service.saveCustomRegexRules(
        commandId: cmd(),
        rules: const [
          CustomRegexExtractRule(
            id: 'rural_sms',
            name: '农商行短信',
            pattern:
                r'您的账户(?<account>\d{4})于(?<time>\d{1,2}月\d{1,2}日)在(?<merchant>[^消]+)消费(?<amount>\d+\.\d{2})元',
            fixedRecordType: 'expense',
          ),
        ],
      );
      // Category-only rule with allowAutoConfirm=true
      await service.saveRule(
        commandId: cmd(),
        key: '老乡鸡',
        info: AutoMapInfo(mapCategoryId: foodCat.id, allowAutoConfirm: true),
      );

      final out = await service.ingestPaymentTextWithOutcome(
        commandId: cmd(),
        rawText: '【农商银行】您的账户0002于12月05日在老乡鸡消费35.00元',
        packageName: 'com.android.mms',
        capturedAtMs: DateTime(2026, 12, 5, 12, 30).millisecondsSinceEpoch,
        channel: captureChannelNotification,
        dispatchPrompt: false,
      );
      // Must claim ruralBankAssetId (3), NOT cashId (2), and MUST stay draftQueued!
      expect(out.kind, AutoBillIngestKind.draftQueued);
      expect(out.assetId, ruralBankAssetId);
      expect(out.assetId, isNot(cashId));
      expect(await db.select(db.records).get(), isEmpty);

      // WeChat bare card line `招商银行信用卡(8821)` must not be masked by `微信零钱`
      final cmbCreditId = await ledger.createAsset(
        commandId: cmd(),
        name: '招商银行信用卡(8821)',
        type: AssetType.credit,
        initial: Money.zero(),
      );
      final wechatCardOut = await service.ingestPaymentTextWithOutcome(
        commandId: cmd(),
        rawText: '微信支付\n老乡鸡\n-¥18.50\n招商银行信用卡(8821)',
        packageName: 'com.tencent.mm',
        capturedAtMs: DateTime(2026, 12, 5, 12, 35).millisecondsSinceEpoch,
        channel: captureChannelNotification,
        dispatchPrompt: false,
      );
      expect(wechatCardOut.kind, AutoBillIngestKind.draftQueued);
      expect(wechatCardOut.assetId, cmbCreditId);
      expect(wechatCardOut.assetId, isNot(wechatId));

      // Duplicate tail 9911 across two assets -> matchFundingAssetByHint returns null
      await ledger.createAsset(
        commandId: cmd(),
        name: '招行卡(9911)',
        type: AssetType.normal,
        initial: Money.zero(),
      );
      await ledger.createAsset(
        commandId: cmd(),
        name: '工行卡(9911)',
        type: AssetType.normal,
        initial: Money.zero(),
      );
      final allAssets = await db.select(db.assets).get();
      expect(
        matchFundingAssetByHint(
          assets: allAssets,
          links: const [],
          bookId: 1,
          rawHint: '9911',
        ),
        isNull,
      );
    },
  );

  test(
    'P1-2 & P2-3.2: 90s detail-page gross+discount enrichment, cross-store non-swallow, and 云闪付 gateway separation',
    () async {
      final wechatId = await ledger.createAsset(
        commandId: cmd(),
        name: '微信零钱',
        type: AssetType.normal,
        initial: Money.minor(BigInt.from(50000)),
      );
      final cmbId = await ledger.createAsset(
        commandId: cmd(),
        name: '招商银行信用卡(8821)',
        type: AssetType.credit,
        initial: Money.zero(),
      );
      final bridge = InMemoryAutoBillBridge();
      addTearDown(bridge.dispose);
      final service = AutoBillService(
        db,
        ledgerService: ledger,
        bridge: bridge,
      );

      final baseMs = DateTime(2026, 12, 5, 10, 0, 0).millisecondsSinceEpoch;
      // 1. Bare WeChat notification (-¥15.00, no discount, generic 微信零钱 fallback)
      final bareOut = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n-¥15.00',
          capturedAtMs: baseMs,
          channel: captureChannelNotification,
          captureId: 'cap_bare_15',
        ),
      );
      expect(bareOut.kind, AutoBillIngestKind.draftQueued);
      expect(bareOut.assetId, wechatId);

      // 2. 25s later, user opens WeChat 账单详情 showing 原价 18.00 + 优惠 3.00 + 实付 15.00 + 瑞幸咖啡 + 招行(8821)
      final detailOut = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText:
              '账单详情\n当前状态：支付成功\n商户全称：瑞幸咖啡\n商品金额：¥18.00\n优惠：¥3.00\n支付金额：¥15.00\n支付方式：招商银行信用卡(8821)\n支付时间：2026-12-05 10:00:10\n交易单号：420099',
          capturedAtMs: baseMs + 25000,
          channel: captureChannelAccessibility,
          captureId: 'cap_detail_18_3',
        ),
      );
      expect(detailOut.kind, AutoBillIngestKind.duplicate);
      final drafts = await service.listDrafts();
      expect(drafts, hasLength(1));
      expect(drafts.single.money.storageMinor, BigInt.from(1800));
      expect(drafts.single.discount?.storageMinor, BigInt.from(300));
      expect(drafts.single.netMoney.storageMinor, BigInt.from(1500));
      expect(drafts.single.primaryRemark, '瑞幸咖啡');
      expect(drafts.single.assetId, cmbId);

      // 3. WeChat ¥3.00 water booked -> 60s later Alipay ¥3.00 subway cashier MUST NOT be swallowed!
      final cats =
          await (db.select(db.recordCategories)..where(
                (t) =>
                    t.accountBookId.equals(1) &
                    t.type.equals(RecordType.expense),
              ))
              .get();
      final waterMs = DateTime(2026, 12, 5, 11, 0, 0).millisecondsSinceEpoch;
      await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.minor(BigInt.from(300)),
          bookId: 1,
          recordTime: waterMs,
          categoryId: cats.first.id,
          assetId: wechatId,
          remark: '全家便利店',
        ),
      );
      final subwayOut = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.eg.android.AlipayGphone',
          rawText: '支付宝\n付款成功\n收款方：上海地铁\n¥3.00',
          capturedAtMs: waterMs + 60000,
          channel: captureChannelAccessibility,
        ),
      );
      expect(subwayOut.kind, AutoBillIngestKind.draftQueued);

      // 4. P2-3.2: WeChat ¥5.00 + UnionPay (云闪付) ¥5.00 within 5s must NOT merge!
      final twinMs = DateTime(2026, 12, 5, 14, 0, 0).millisecondsSinceEpoch;
      final wx5 = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n-¥5.00',
          capturedAtMs: twinMs,
          channel: captureChannelNotification,
        ),
      );
      final up5 = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.unionpay',
          rawText: '云闪付\n付款成功\n¥5.00',
          capturedAtMs: twinMs + 4000,
          channel: captureChannelAccessibility,
        ),
      );
      expect(wx5.kind, AutoBillIngestKind.draftQueued);
      expect(up5.kind, AutoBillIngestKind.draftQueued);
      expect(up5.draftId, isNot(wx5.draftId));
    },
  );

  test(
    'P1-4.1 & P1-5: unlisted enterprise canteen app custom regex & 15s cold-start notification tap fusion',
    () async {
      final cmbDebitId = await ledger.createAsset(
        commandId: cmd(),
        name: '招商银行储蓄卡',
        type: AssetType.normal,
        initial: Money.minor(BigInt.from(100000)),
      );
      final cats =
          await (db.select(db.recordCategories)..where(
                (t) =>
                    t.accountBookId.equals(1) &
                    t.type.equals(RecordType.expense),
              ))
              .get();

      final bridge = InMemoryAutoBillBridge(
        initialCapturedEvents: const [
          CapturedPaymentEvent(
            packageName: 'com.company.canteen',
            rawText: '智慧餐卡通知：档口：二楼川湘小炒，消费金额：¥20.00，餐补优惠：¥5.00',
            capturedAtMs: 1764900000000,
            channel: captureChannelNotification,
            captureId: 'cap_canteen_1',
          ),
          CapturedPaymentEvent(
            packageName: 'cmb.pb',
            rawText: '招商银行\n动账通知\n您账户消费人民币32.00元',
            capturedAtMs: 1764900100000,
            channel: captureChannelNotification,
            captureId: 'cap_bank_32',
          ),
          CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText: '微信支付\n星巴克\n-¥32.00',
            capturedAtMs: 1764900103000,
            channel: captureChannelNotification,
            captureId: 'cap_wechat_32',
          ),
        ],
      );
      addTearDown(bridge.dispose);
      final service = AutoBillService(
        db,
        ledgerService: ledger,
        bridge: bridge,
      );
      await service.saveSettings(
        commandId: cmd(),
        settings: const AutoBillSettings(autoConfirmMatchedRules: true),
      );
      // Bank keyword rule with allowAutoConfirm=true (would have auto-confirmed cap_bank_32 without merchant!)
      await service.saveRule(
        commandId: cmd(),
        key: '招商银行',
        info: AutoMapInfo(
          mapCategoryId: cats.first.id,
          mapAssetId: cmbDebitId,
          allowAutoConfirm: true,
        ),
      );
      await service.saveCustomRegexRules(
        commandId: cmd(),
        rules: const [
          CustomRegexExtractRule(
            id: 'canteen_tpl',
            name: '园区餐卡',
            sourceFilter: '智慧餐卡',
            pattern:
                r'档口：(?<merchant>[^，,]+)，消费金额：¥(?<amount>\d+\.\d{2})，餐补优惠：¥(?<discount>\d+\.\d{2})',
            fixedRecordType: 'expense',
          ),
        ],
      );

      // User tapped cap_wechat_32 notification to launch app
      final outcomes = await service.ingestCapturedEventsWithOutcomes(
        suppressNotificationCaptureIds: const {'cap_wechat_32'},
      );
      expect(outcomes[0].kind, AutoBillIngestKind.draftQueued);
      expect(outcomes[0].merchant, '二楼川湘小炒');
      expect(outcomes[0].money?.storageMinor, BigInt.from(2000));

      // cap_bank_32 was suppressed & kept as draft alongside cap_wechat_32, enriched with 星巴克!
      expect(outcomes[1].kind, AutoBillIngestKind.draftQueued);
      expect(outcomes[2].kind, AutoBillIngestKind.duplicate);
      // Only cap_canteen_1 dispatched a prompt; ZERO duplicate prompts for the clicked 32.00 pair!
      expect(bridge.prompts.length, 1);
      expect(bridge.prompts.single.merchant, '二楼川湘小炒');

      final resolvedDraftId = await service.resolveDraftIdForCaptureId(
        'cap_wechat_32',
      );
      expect(resolvedDraftId, outcomes[1].draftId);
      final fusedDraft = (await service.listDrafts()).firstWhere(
        (d) => d.id == resolvedDraftId,
      );
      expect(fusedDraft.primaryRemark, '星巴克');
      expect(fusedDraft.assetId, cmbDebitId);
    },
  );

  test(
    'P1-7 & P2-2: HTTP 200 error probe rejection, Gemini thought/o3 payload, BMP/TIFF MIME, zero secret in ti_write_command, and post-restore syncNativeConfig',
    () async {
      // 1. BMP & TIFF magic bytes
      expect(
        detectImageMimeType(Uint8List.fromList([0x42, 0x4D, 0x00, 0x00])),
        'image/bmp',
      );
      expect(
        detectImageMimeType(Uint8List.fromList([0x49, 0x49, 0x2A, 0x00])),
        'image/tiff',
      );
      expect(
        detectImageMimeType(Uint8List.fromList([0x4D, 0x4D, 0x00, 0x2A])),
        'image/tiff',
      );

      // 2. Loopback HTTP server simulating HTTP 200 business errors, o3 reasoning, and Gemini 2.5 thought parts
      Map<String, Object?>? lastOpenAiBody;
      Map<String, Object?>? lastGeminiBody;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final reqBytes = await req.fold<List<int>>(
          <int>[],
          (acc, chunk) => acc..addAll(chunk),
        );
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        final path = req.uri.path;
        if (path == '/ocr-bad-token') {
          req.response.write(
            '{"error_code":110,"error_msg":"Access token invalid"}',
          );
        } else if (path == '/ocr-unrelated') {
          req.response.write('{"slideshow":{"author":"Yours Truly"}}');
        } else if (path == '/speech-bad/audio/transcriptions') {
          req.response.write('{"code":401,"msg":"invalid api key"}');
        } else if (path.endsWith('/chat/completions')) {
          final rawReq = utf8.decode(reqBytes, allowMalformed: true);
          lastOpenAiBody = (jsonDecode(rawReq) as Map).cast<String, Object?>();
          req.response.write(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'content': [
                      {'type': 'thinking', 'text': 'internal reasoning'},
                      {'type': 'text', 'text': 'OK'},
                    ],
                  },
                },
              ],
            }),
          );
        } else if (path.contains(':generateContent')) {
          final rawReq = utf8.decode(reqBytes, allowMalformed: true);
          lastGeminiBody = (jsonDecode(rawReq) as Map).cast<String, Object?>();
          req.response.write(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'thought': true, 'text': 'Let me think first...'},
                      {'text': 'OK'},
                    ],
                  },
                },
              ],
            }),
          );
        }
        await req.response.close();
      });

      final ocrSvc = OcrService(db);
      await expectLater(
        () => ocrSvc.testHttpEndpoint(
          OcrEndpointConfig(
            mode: OcrModePreference.customHttp,
            endpointUrl: 'http://127.0.0.1:${server.port}/ocr-bad-token',
          ),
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
        () => ocrSvc.testHttpEndpoint(
          OcrEndpointConfig(
            mode: OcrModePreference.customHttp,
            endpointUrl: 'http://127.0.0.1:${server.port}/ocr-unrelated',
          ),
        ),
        throwsA(isA<Failure>()),
      );

      final speechClient = CustomHttpSpeechTranscriber();
      await expectLater(
        () => speechClient.testConnection(
          SpeechEngineConfig(
            mode: SpeechEngineMode.customHttp,
            endpointUrl: 'http://127.0.0.1:${server.port}/speech-bad',
            model: 'whisper-1',
          ),
        ),
        throwsA(
          isA<Failure>().having(
            (f) => f.code,
            'code',
            FailureCode.authRequired,
          ),
        ),
      );

      final aiClient = OpenAiCompatibleBillParserClient();
      final o3Msg = await aiClient.testConnection(
        AiBillParserConfig(
          enabled: true,
          protocol: AiApiProtocol.openaiCompatible,
          baseUrl: 'http://127.0.0.1:${server.port}/v1?api-version=2025-01-01',
          model: 'o3-mini',
        ),
      );
      expect(o3Msg, contains('连接正常'));
      expect(lastOpenAiBody!.containsKey('temperature'), isFalse);
      expect(
        lastOpenAiBody!['max_completion_tokens'],
        greaterThanOrEqualTo(1024),
      );

      final geminiMsg = await aiClient.testConnection(
        AiBillParserConfig(
          enabled: true,
          protocol: AiApiProtocol.geminiGenerateContent,
          baseUrl: 'http://127.0.0.1:${server.port}/v1beta',
          model: 'gemini-2.5-flash',
        ),
      );
      expect(geminiMsg, contains('连接正常'));
      final genCfg =
          lastGeminiBody!['generationConfig'] as Map<String, Object?>;
      expect(genCfg['maxOutputTokens'], greaterThanOrEqualTo(512));

      // 3. P2-2.1: Zero plaintext apiKey / customHeaders in ti_write_command
      final secretBridge = InMemoryAutoBillBridge();
      addTearDown(secretBridge.dispose);
      final autoSvc = AutoBillService(
        db,
        ledgerService: ledger,
        bridge: secretBridge,
      );
      await autoSvc.saveAiParserConfig(
        commandId: 'save-ai-secret-1',
        config: const AiBillParserConfig(
          enabled: true,
          baseUrl: 'https://api.example.com/v1',
          apiKey: 'sk-super-secret-ai-key',
          model: 'gpt-4o-mini',
          customHeaders: {'X-Secret-Auth': 'bearer-ai-hdr-token'},
        ),
      );
      await ocrSvc.saveConfig(
        commandId: 'save-ocr-secret-1',
        config: const OcrEndpointConfig(
          mode: OcrModePreference.customHttp,
          endpointUrl: 'https://ocr.example.com/v1',
          apiKey: 'sk-super-secret-ocr-key',
          customHeaders: {'X-Ocr-Token': 'ocr-hdr-secret'},
        ),
      );
      await ocrSvc.saveSpeechConfig(
        commandId: 'save-speech-secret-1',
        config: const SpeechEngineConfig(
          mode: SpeechEngineMode.customHttp,
          endpointUrl: 'https://speech.example.com/v1',
          apiKey: 'sk-super-secret-speech-key',
          model: 'whisper-1',
          customHeaders: {'X-Speech-Token': 'speech-hdr-secret'},
        ),
      );
      // Clear all 3
      await autoSvc.saveAiParserConfig(
        commandId: cmd(),
        config: const AiBillParserConfig(),
      );
      await ocrSvc.clearConfig(commandId: cmd());
      await ocrSvc.clearSpeechConfig(commandId: cmd());

      final cmdRows = await db.select(db.writeCommands).get();
      for (final row in cmdRows) {
        expect(row.resultId.contains('sk-super-secret'), isFalse);
        expect(row.resultId.contains('hdr-token'), isFalse);
        expect(row.resultId.contains('hdr-secret'), isFalse);
      }

      // 4. Post-restore refresh syncs native AutoBill config even if autoBillServiceProvider was cold
      final bridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWith((ref) async => db),
          autoBillBridgeProvider.overrideWithValue(bridge),
          appWidgetBridgeProvider.overrideWithValue(widgetBridge),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await bridge.dispose();
        await widgetBridge.dispose();
      });
      await container.read(databaseProvider.future);
      expect(bridge.lastSyncedConfig, isNull);
      await invalidateAllAfterDatabaseReplaceForContainer(
        container,
        syncPlatformWidgets: false,
      );
      expect(bridge.lastSyncedConfig, isNotNull);
    },
  );

  test(
    'Native source & manifest static guards for P0/P1/P2 fixes across Android, iOS, macOS, OHOS, Linux, and Windows',
    () {
      final manifest = File(
        'android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();
      expect(manifest, contains('android:allowBackup="false"'));
      expect(
        manifest,
        contains('android:fullBackupContent="@xml/backup_rules"'),
      );
      expect(
        manifest,
        contains('android:dataExtractionRules="@xml/data_extraction_rules"'),
      );
      expect(
        File('android/app/src/main/res/xml/backup_rules.xml').existsSync(),
        isTrue,
      );
      expect(
        File(
          'android/app/src/main/res/xml/data_extraction_rules.xml',
        ).existsSync(),
        isTrue,
      );

      final iosDelegate = File(
        'ios/Runner/AppDelegate.swift',
      ).readAsStringSync();
      expect(iosDelegate, contains('isExcludedFromBackup = true'));

      final iosSpeech = File(
        'ios/Runner/SpeechBridge.swift',
      ).readAsStringSync();
      expect(iosSpeech, contains('recordingFormat.sampleRate > 0'));
      expect(iosSpeech, contains('let localRequest = request'));
      expect(iosSpeech, contains('hasMeaningfulWavPcmData'));
      expect(iosSpeech, contains('tapInstalled'));

      final androidSpeech = File(
        'android/app/src/main/kotlin/com/tallyisle/app/SpeechBridge.kt',
      ).readAsStringSync();
      expect(androidSpeech, contains('GET_DEVICES_INPUTS'));
      expect(androidSpeech, contains('MIN_VALID_PCM_BYTES = 3200'));

      final macDelegate = File(
        'macos/Runner/AppDelegate.swift',
      ).readAsStringSync();
      expect(macDelegate, contains('applicationWillTerminate'));
      expect(macDelegate, contains('SpeechBridge.shared.detach()'));

      final a11yKt = File(
        'android/app/src/main/kotlin/com/tallyisle/app/AutoBillAccessibilityService.kt',
      ).readAsStringSync();
      expect(a11yKt.contains('LinkedHashSet<String>()'), isFalse);
      expect(a11yKt, contains('收单机构'));

      final inboxKt = File(
        'android/app/src/main/kotlin/com/tallyisle/app/AutoBillNativeInbox.kt',
      ).readAsStringSync();
      expect(inboxKt, contains('MAX_CUSTOM_REGEX_INPUT_LEN = 2000'));
      expect(inboxKt, contains('compiledPattern'));
      expect(inboxKt, contains('cachedConfigSnapshot'));
      expect(inboxKt, contains('canInspectUnlistedPackage'));

      final promptKt = File(
        'android/app/src/main/kotlin/com/tallyisle/app/AutoBillPromptNotifier.kt',
      ).readAsStringSync();
      expect(promptKt, contains('notificationIdToCancel'));

      final ohosSpeech = File(
        'ohos/entry/src/main/ets/plugins/SpeechBridge.ets',
      ).readAsStringSync();
      expect(ohosSpeech, contains('sessionGen'));

      final linuxSpeech = File(
        'linux/runner/speech_bridge.cc',
      ).readAsStringSync();
      expect(linuxSpeech, contains('g_mkdtemp_full'));
      expect(linuxSpeech, contains('0600'));
      expect(linuxSpeech, contains('g_timeout_add_seconds(60'));

      final winSpeech = File(
        'windows/runner/speech_bridge.cpp',
      ).readAsStringSync();
      expect(winSpeech, contains('NonPackaged'));
      expect(winSpeech, contains('WAVERR_BADFORMAT'));
    },
  );

  test(
    'Round-2 P1-2 & P1-5: net vs gross mismatch never swallows/corrupts ¥15->¥12, manual blank remark stays untouched, and item-only detail fuses both ways',
    () async {
      await ledger.createAsset(
        commandId: cmd(),
        name: '微信零钱',
        type: AssetType.normal,
        initial: Money.minor(BigInt.from(50000)),
      );
      final cats =
          await (db.select(db.recordCategories)..where(
                (t) =>
                    t.accountBookId.equals(1) &
                    t.type.equals(RecordType.expense),
              ))
              .get();
      final foodCat = cats.first;

      final bridge = InMemoryAutoBillBridge();
      addTearDown(bridge.dispose);
      final service = AutoBillService(
        db,
        ledgerService: ledger,
        bridge: bridge,
      );

      final t0 = DateTime(2026, 12, 5, 13, 0, 0).millisecondsSinceEpoch;

      // 1. First bill: undiscounted ¥15.00 draft
      final firstOut = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n瑞幸咖啡\n-¥15.00',
          capturedAtMs: t0,
          channel: captureChannelNotification,
          captureId: 'cap_first_15_nodisc',
        ),
      );
      expect(firstOut.kind, AutoBillIngestKind.draftQueued);

      // 2. 20s later: DIFFERENT consumption with gross ¥15.00, discount ¥3.00, net ¥12.00!
      //    Must NOT be swallowed, and first draft MUST stay net ¥15.00 (never mutated to ¥12.00)!
      final secondOut = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText:
              '账单详情\n当前状态：支付成功\n商户全称：瑞幸咖啡\n商品金额：¥15.00\n优惠：¥3.00\n支付金额：¥12.00\n支付时间：2026-12-05 13:00:20\n交易单号：420101',
          capturedAtMs: t0 + 20000,
          channel: captureChannelAccessibility,
          captureId: 'cap_second_15_disc3_net12',
        ),
      );
      expect(secondOut.kind, AutoBillIngestKind.draftQueued);
      final twoDrafts = await service.listDrafts();
      expect(twoDrafts, hasLength(2));
      final d1 = twoDrafts.firstWhere((d) => d.id == firstOut.draftId);
      final d2 = twoDrafts.firstWhere((d) => d.id == secondOut.draftId);
      expect(d1.money.storageMinor, BigInt.from(1500));
      expect(d1.discount, isNull);
      expect(d1.netMoney.storageMinor, BigInt.from(1500));
      expect(d2.money.storageMinor, BigInt.from(1500));
      expect(d2.discount?.storageMinor, BigInt.from(300));
      expect(d2.netMoney.storageMinor, BigInt.from(1200));

      // Clear those two drafts before testing manual record remark & batch twin fusion:
      await service.clearDrafts(commandId: cmd());

      // 3. Manual record with intentionally empty remark ('') at t1:
      final t1 = DateTime(2026, 12, 5, 14, 0, 0).millisecondsSinceEpoch;
      final manualRecId = await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.minor(BigInt.from(2800)),
          bookId: 1,
          recordTime: t1,
          categoryId: foodCat.id,
          remark: '',
        ),
      );
      // 30s later: accessibility detail for ¥28.00 arrives -> deduped, remark stays ''!
      final dupManual = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText:
              '账单详情\n当前状态：支付成功\n商户全称：全家便利店\n支付金额：¥28.00\n支付时间：2026-12-05 14:00:30\n交易单号：420202',
          capturedAtMs: t1 + 30000,
          channel: captureChannelAccessibility,
        ),
      );
      expect(dupManual.kind, AutoBillIngestKind.duplicate);
      final manualRecAfter = await (db.select(
        db.records,
      )..where((t) => t.recordId.equals(manualRecId))).getSingle();
      expect(manualRecAfter.remark, '');

      // Whereas a separate consumption at t1 + 40s with gross ¥28.00, discount ¥5.00, net ¥23.00 is NOT swallowed by manualRecId!
      final diffFromManual = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText:
              '账单详情\n当前状态：支付成功\n商户全称：全家便利店\n商品金额：¥28.00\n优惠：¥5.00\n支付金额：¥23.00\n支付时间：2026-12-05 14:00:40\n交易单号：420203',
          capturedAtMs: t1 + 40000,
          channel: captureChannelAccessibility,
        ),
      );
      expect(diffFromManual.kind, AutoBillIngestKind.draftQueued);
      await service.clearDrafts(commandId: cmd());

      // 4. Cold-background batch [rich item-only a11y detail -> store notification] with notification clicked:
      //    Zero duplicate prompt, 1 fused draft with gross ¥25.00 / discount ¥3.00 AND store remark '霸王茶姬'!
      final t2 = DateTime(2026, 12, 5, 15, 0, 0).millisecondsSinceEpoch;
      final coldBridge = InMemoryAutoBillBridge(
        initialCapturedEvents: [
          CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText:
                '账单详情\n当前状态：支付成功\n商品说明：伯牙绝弦\n商品金额：¥25.00\n优惠：¥3.00\n支付金额：¥22.00\n支付时间：2026-12-05 15:00:00\n交易单号：420303',
            capturedAtMs: t2,
            channel: captureChannelAccessibility,
            captureId: 'cap_a11y_milk_tea',
          ),
          CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText: '微信支付\n霸王茶姬\n-¥22.00',
            capturedAtMs: t2 + 2000,
            channel: captureChannelNotification,
            captureId: 'cap_notif_milk_tea',
          ),
        ],
      );
      addTearDown(coldBridge.dispose);
      final coldService = AutoBillService(
        db,
        ledgerService: ledger,
        bridge: coldBridge,
      );
      final batchOutcomes = await coldService.ingestCapturedEventsWithOutcomes(
        suppressNotificationCaptureIds: const {'cap_notif_milk_tea'},
      );
      expect(batchOutcomes, hasLength(2));
      expect(coldBridge.prompts, isEmpty);
      final fusedDrafts = await coldService.listDrafts();
      expect(fusedDrafts, hasLength(1));
      expect(fusedDrafts.single.money.storageMinor, BigInt.from(2500));
      expect(fusedDrafts.single.discount?.storageMinor, BigInt.from(300));
      expect(fusedDrafts.single.netMoney.storageMinor, BigInt.from(2200));
      expect(fusedDrafts.single.primaryRemark, '霸王茶姬');
      expect(
        await service.resolveDraftIdForCaptureId('cap_notif_milk_tea'),
        fusedDrafts.single.id,
      );
      expect(
        await service.resolveDraftIdForCaptureId('cap_a11y_milk_tea'),
        fusedDrafts.single.id,
      );
    },
  );

  test(
    'Reviewer Round-3: preserves net ¥12 (gross ¥15 - discount ¥3) within 8s of undiscounted ¥15, blocks cross-table duplicate tail fallback, and upgrades auto-confirmed SMS category on 15s twin',
    () async {
      final cats = await (db.select(
        db.recordCategories,
      )..where((t) => t.accountBookId.equals(1))).get();
      final foodCat = cats.firstWhere((c) => c.type == RecordType.expense);
      final altCat = cats
          .where((c) => c.type == RecordType.expense && c.id != foodCat.id)
          .first;

      // Cross-table duplicate tail `8821`:
      // Asset 1 ('工资卡') has bank_card tail 8821; Asset 2 ('工行卡(8821)') has tail 8821 in Asset.name!
      final salaryCardAssetId = await ledger.createAsset(
        commandId: cmd(),
        name: '工资卡',
        type: AssetType.normal,
        initial: Money.parse('1000.00'),
      );
      await db
          .into(db.bankCards)
          .insert(
            BankCardsCompanion.insert(
              cardType: 1,
              cardName: '招商银行储蓄卡',
              cardNo: '621483008821',
              cardOwner: '测试',
              createDate: 1765000000000,
              cardAssetId: Value(salaryCardAssetId),
            ),
          );
      final icbcAssetId = await ledger.createAsset(
        commandId: cmd(),
        name: '工行卡(8821)',
        type: AssetType.normal,
        initial: Money.parse('1000.00'),
      );
      expect(icbcAssetId, isNot(salaryCardAssetId));

      final bridge = InMemoryAutoBillBridge();
      addTearDown(bridge.dispose);
      final service = AutoBillService(
        db,
        ledgerService: ledger,
        bridge: bridge,
      );

      // 1. Ambiguous bare tail `8821` SMS MUST leave draft.assetId == null (never falling back to icbcAssetId!)
      final ambOut = await service.ingestCapturedEvent(
        const CapturedPaymentEvent(
          packageName: 'com.android.mms',
          rawText: '【银行通知】尾号8821的储蓄卡于12月05日消费35.00元',
          capturedAtMs: 1765001000000,
          channel: captureChannelNotification,
          captureId: 'cap_amb_tail_8821',
        ),
      );
      expect(ambOut.kind, AutoBillIngestKind.draftQueued);
      expect(ambOut.assetId, isNull);
      final ambDraft = (await service.listDrafts()).single;
      expect(ambDraft.assetId, isNull);
      // Confirming without explicit assetId must also keep assetId == noRef (-1) rather than blindly charging icbcAssetId:
      final ambRecId = await service.confirmDraft(
        commandId: cmd(),
        draftId: ambDraft.id!,
      );
      final ambRec = await (db.select(
        db.records,
      )..where((t) => t.recordId.equals(ambRecId))).getSingle();
      expect(ambRec.assetId, noRef);

      // 2. Within 8s (INSIDE 15s window!): undiscounted ¥15.00 followed 8s later by gross ¥15.00 / discount ¥3.00 / net ¥12.00!
      //    Test BOTH cross-channel (notification -> accessibility) AND same-channel (notification -> notification)!
      final t8 = DateTime(2026, 12, 5, 16, 0, 0).millisecondsSinceEpoch;
      final p1 = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n瑞幸咖啡\n-¥15.00',
          capturedAtMs: t8,
          channel: captureChannelNotification,
          captureId: 'cap_15s_p1',
        ),
      );
      final p2Cross = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText:
              '账单详情\n当前状态：支付成功\n商户全称：瑞幸咖啡\n商品金额：¥15.00\n优惠：¥3.00\n支付金额：¥12.00\n支付时间：2026-12-05 16:00:08\n交易单号：420501',
          capturedAtMs: t8 + 8000,
          channel: captureChannelAccessibility,
          captureId: 'cap_15s_p2_cross',
        ),
      );
      expect(p1.kind, AutoBillIngestKind.draftQueued);
      expect(p2Cross.kind, AutoBillIngestKind.draftQueued);
      expect(await service.listDrafts(), hasLength(2));
      await service.clearDrafts(commandId: cmd());

      // Same-channel within the same 15s timeBucket (fresh bucket after cleared p1):
      final bucketAlignedT = (t8 ~/ 15000 + 2) * 15000 + 1000;
      final s1 = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n瑞幸咖啡\n-¥15.00',
          capturedAtMs: bucketAlignedT,
          channel: captureChannelNotification,
        ),
      );
      final s2SameBucket = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n商户：瑞幸咖啡\n订单金额：¥15.00\n优惠：¥3.00\n实付：¥12.00',
          capturedAtMs: bucketAlignedT + 4000,
          channel: captureChannelNotification,
        ),
      );
      expect(s1.kind, AutoBillIngestKind.draftQueued);
      expect(s2SameBucket.kind, AutoBillIngestKind.draftQueued);
      await service.clearDrafts(commandId: cmd());

      // 3. Auto-confirmed bare bank SMS (foodCat) followed 5s later by WeChat twin ('星巴克' -> altCat rule):
      //    Upgrades BOTH remark ('星巴克') AND recordCatId (altCat.id) on the booked record!
      final uniqCardId = await ledger.createAsset(
        commandId: cmd(),
        name: '平安银行信用卡(9912)',
        type: AssetType.credit,
        initial: Money.zero(),
      );
      await service.saveSettings(
        commandId: cmd(),
        settings: const AutoBillSettings(autoConfirmMatchedRules: true),
      );
      await service.saveRule(
        commandId: cmd(),
        key: '平安银行(9912)',
        info: AutoMapInfo(
          mapCategoryId: foodCat.id,
          mapAssetId: uniqCardId,
          allowAutoConfirm: true,
        ),
      );
      await service.saveRule(
        commandId: cmd(),
        key: '星巴克臻选',
        info: AutoMapInfo(mapCategoryId: altCat.id, allowAutoConfirm: true),
      );
      final tTwin = DateTime(2026, 12, 5, 17, 0, 0).millisecondsSinceEpoch;
      final smsAuto = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.android.mms',
          rawText: '【平安银行】您尾号9912信用卡消费人民币38.00元',
          capturedAtMs: tTwin,
          channel: captureChannelNotification,
        ),
      );
      expect(smsAuto.kind, AutoBillIngestKind.autoConfirmed);
      final wxTwin = await service.ingestCapturedEvent(
        CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n星巴克臻选\n-¥38.00\n支付方式：平安银行信用卡(9912)',
          capturedAtMs: tTwin + 5000,
          channel: captureChannelNotification,
        ),
      );
      expect(wxTwin.kind, AutoBillIngestKind.duplicate);
      final upgradedRec = await (db.select(
        db.records,
      )..where((t) => t.recordId.equals(smsAuto.recordId!))).getSingle();
      expect(upgradedRec.remark, '星巴克臻选');
      expect(upgradedRec.recordCatId, altCat.id);
    },
  );
}
