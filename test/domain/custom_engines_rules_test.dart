import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/data/automation/ocr_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/domain/rules/ocr_bill_rules.dart';
import 'package:tallyisle/domain/rules/smart_bill_nlp_rules.dart';
import 'package:tallyisle/platform/speech_bridge.dart';

Future<ByteData?> _sendNativeToFlutterSpeechCall(MethodCall call) {
  final encoded = const StandardMethodCodec().encodeMethodCall(call);
  final completer = Completer<ByteData?>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(speechChannelName, encoded, completer.complete);
  return completer.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Enhanced OcrEndpointConfig & JSON path extraction', () {
    test(
      'OcrEndpointConfig codec, field defaults, and header sanitization',
      () {
        const defaults = OcrEndpointConfig();
        expect(defaults.isDefault, isTrue);
        expect(defaults.payloadFormat, OcrHttpPayloadFormat.base64Json);
        expect(defaults.effectiveFileFieldName, 'image');

        const multipartDefault = OcrEndpointConfig(
          mode: OcrModePreference.customHttp,
          endpointUrl: 'https://ocr.example.com/upload',
          payloadFormat: OcrHttpPayloadFormat.multipartForm,
        );
        expect(multipartDefault.effectiveFileFieldName, 'file');
        expect(multipartDefault.isDefault, isFalse);

        final custom = OcrEndpointConfig(
          mode: OcrModePreference.customHttp,
          endpointUrl: 'https://ocr.example.com/v2/scan',
          apiKey: 'ocr-secret',
          payloadFormat: OcrHttpPayloadFormat.multipartForm,
          fileFieldName: 'upload_img',
          responseTextPath: 'data.blocks[].words',
          customHeaders: parseHttpCustomHeadersText(
            'X-App-Id: tallyisle\nX-Region: cn-east',
          ),
        );
        final parsed = OcrEndpointConfig.parse(custom.encode());
        expect(parsed, equals(custom.validated()));
        expect(parsed.effectiveFileFieldName, 'upload_img');
        expect(parsed.customHeaders['X-App-Id'], 'tallyisle');

        expect(
          () => parseHttpCustomHeadersText('MalformedLineWithoutColon'),
          throwsA(isA<Failure>()),
        );
      },
    );

    test('extractTextByJsonPath & multi-vendor OCR response formats', () {
      final sampleRoot = jsonDecode('''
      {
        "data": {
          "text": "第一行",
          "items": [
            {"words": "瑞幸咖啡"},
            {"words": "-18.50"}
          ]
        }
      }
      ''');
      expect(extractTextByJsonPath(sampleRoot, 'data.text'), '第一行');
      expect(
        extractTextByJsonPath(sampleRoot, 'data.items[].words'),
        '瑞幸咖啡\n-18.50',
      );
      expect(
        extractTextByJsonPath(sampleRoot, 'data.items[1].words'),
        '-18.50',
      );

      // Baidu OCR shape
      expect(
        extractTextFromOcrJsonResponse(
          '{"words_result":[{"words":"星巴克"},{"words":"-32.00"}]}',
        ),
        '星巴克\n-32.00',
      );

      // Tencent Cloud OCR shape (wrapped in Response.TextDetections[].DetectedText)
      expect(
        extractTextFromOcrJsonResponse(
          '{"Response":{"TextDetections":[{"DetectedText":"麦当劳"},{"DetectedText":"-28.50"}]}}',
        ),
        '麦当劳\n-28.50',
      );

      // PaddleOCR / Umi-OCR shapes
      expect(
        extractTextFromOcrJsonResponse(
          '{"code":100,"data":[{"text":"肯德基"},{"text":"-39.90"}]}',
        ),
        '肯德基\n-39.90',
      );
      expect(
        extractTextFromOcrJsonResponse(
          '{"result":[[[[0,0],[1,0],[1,1],[0,1]],["滴滴出行",0.99]],[[[0,2],[1,2],[1,3],[0,3]],["-24.00",0.98]]]}',
        ),
        '滴滴出行\n-24.00',
      );

      // Custom responseTextPath override
      expect(
        extractTextFromOcrJsonResponse(
          '{"payload":{"ocr_lines":[{"content":"山姆会员商店"},{"content":"-268.00"}]}}',
          responseTextPath: 'payload.ocr_lines[].content',
        ),
        '山姆会员商店\n-268.00',
      );
    });
  });

  group('SpeechEngineConfig & WAV container helpers', () {
    test('SpeechEngineConfig presets, transcriptionsUri, and codec', () {
      expect(speechProviderPresets, hasLength(4));
      const defaults = SpeechEngineConfig();
      expect(defaults.isDefault, isTrue);
      expect(defaults.isCustomHttpConfigured, isFalse);

      const sf = SpeechEngineConfig(
        mode: SpeechEngineMode.customHttp,
        endpointUrl: 'https://api.siliconflow.cn/v1/',
        apiKey: 'sf-key',
        model: 'FunAudioLLM/SenseVoiceSmall',
        prompt: '招商银行、零钱通、瑞幸咖啡',
        customHeaders: {'X-Client': 'TallyIsle'},
      );
      expect(sf.isCustomHttpConfigured, isTrue);
      expect(
        sf.transcriptionsUri.toString(),
        'https://api.siliconflow.cn/v1/audio/transcriptions',
      );
      expect(SpeechEngineConfig.parse(sf.encode()), equals(sf.validated()));

      // Bare host auto-expands /v1/audio/transcriptions; full path stays idempotent.
      expect(
        const SpeechEngineConfig(
          endpointUrl: 'https://api.openai.com',
        ).transcriptionsUri.toString(),
        'https://api.openai.com/v1/audio/transcriptions',
      );
      expect(
        const SpeechEngineConfig(
          endpointUrl: 'http://127.0.0.1:8000/v1/audio/transcriptions',
        ).transcriptionsUri.toString(),
        'http://127.0.0.1:8000/v1/audio/transcriptions',
      );

      final wav = buildSilentMono16kWavBytes(durationMs: 200);
      expect(wav.length, 44 + 6400);
      expect(ascii.decode(wav.sublist(0, 4)), 'RIFF');
      expect(ascii.decode(wav.sublist(8, 12)), 'WAVE');
      expect(ascii.decode(wav.sublist(12, 16)), 'fmt ');
      expect(ascii.decode(wav.sublist(36, 40)), 'data');
      final bd = ByteData.sublistView(wav);
      expect(bd.getUint16(20, Endian.little), 1); // PCM
      expect(bd.getUint16(22, Endian.little), 1); // Mono
      expect(bd.getUint32(24, Endian.little), 16000); // 16kHz
      expect(bd.getUint16(34, Endian.little), 16); // 16-bit
      expect(bd.getUint32(40, Endian.little), 6400);
    });
  });

  group('Loopback HTTP engine clients (4 AI protocols, HTTP OCR, Custom STT)', () {
    test(
      '4-protocol AiBillParserClient (OpenAI, Anthropic, Gemini, Ollama) + testConnection',
      () async {
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = previousOverrides);

        final capturedRequests =
            <({String path, HttpHeaders headers, Map<String, Object?> json})>[];

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          final bodyText = await utf8.decoder.bind(req).join();
          final json = (jsonDecode(bodyText) as Map).cast<String, Object?>();
          capturedRequests.add((
            path: req.uri.path,
            headers: req.headers,
            json: json,
          ));

          const billJson =
              '{"bills":[{"type":"expense","amount":"26.80","category":"餐饮","account":"微信零钱","remark":"喜茶"}]}';
          final String replyPayload;
          if (req.uri.path.endsWith('/v1/messages')) {
            replyPayload = jsonEncode({
              'content': [
                {'type': 'text', 'text': billJson},
              ],
            });
          } else if (req.uri.path.contains(':generateContent')) {
            replyPayload = jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': billJson},
                    ],
                  },
                },
              ],
            });
          } else if (req.uri.path.endsWith('/api/chat')) {
            replyPayload = jsonEncode({
              'message': {'role': 'assistant', 'content': billJson},
            });
          } else {
            replyPayload = jsonEncode({
              'choices': [
                {
                  'message': {'content': billJson},
                },
              ],
            });
          }
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(replyPayload);
          await req.response.close();
        });

        final base = 'http://127.0.0.1:${server.port}';
        final client = OpenAiCompatibleBillParserClient();
        final nowMs = DateTime(2026, 11, 12, 12, 30).millisecondsSinceEpoch;

        // 1. Anthropic Messages
        final claudeCfg = AiBillParserConfig(
          enabled: true,
          protocol: AiApiProtocol.anthropicMessages,
          baseUrl: base,
          apiKey: 'ant-secret',
          model: 'claude-3-5-haiku-latest',
          customPrompt: '奶茶归入餐饮',
          customHeaders: const {'X-Custom-Tenant': 't1'},
        );
        final claudeBills = await client.parseText(
          '喜茶花了26.8',
          config: claudeCfg,
          nowMs: nowMs,
        );
        expect(claudeBills.single.money.storageMinor, BigInt.from(2680));
        expect(capturedRequests.last.path, '/v1/messages');
        expect(capturedRequests.last.headers.value('x-api-key'), 'ant-secret');
        expect(
          capturedRequests.last.headers.value('anthropic-version'),
          '2023-06-01',
        );
        expect(capturedRequests.last.headers.value('X-Custom-Tenant'), 't1');
        expect(
          capturedRequests.last.json['system'].toString(),
          contains('奶茶归入餐饮'),
        );

        // 2. Google Gemini GenerateContent
        final geminiCfg = AiBillParserConfig(
          enabled: true,
          protocol: AiApiProtocol.geminiGenerateContent,
          baseUrl: base,
          apiKey: 'gemini-secret',
          model: 'gemini-2.0-flash',
        );
        final geminiBills = await client.parseText(
          '喜茶26.8',
          config: geminiCfg,
          nowMs: nowMs,
        );
        expect(geminiBills.single.money.storageMinor, BigInt.from(2680));
        expect(
          capturedRequests.last.path,
          '/v1beta/models/gemini-2.0-flash:generateContent',
        );
        expect(
          capturedRequests.last.headers.value('x-goog-api-key'),
          'gemini-secret',
        );

        // 3. Local Ollama Chat (no API key required + vision image list)
        final ollamaCfg = AiBillParserConfig(
          enabled: true,
          protocol: AiApiProtocol.ollamaChat,
          baseUrl: base,
          model: 'qwen2.5:7b',
          useForImages: true,
        );
        final ollamaVision = await client.transcribeImage(
          Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]),
          config: ollamaCfg,
          fileName: 'receipt.jpg',
        );
        expect(ollamaVision, contains('喜茶'));
        expect(capturedRequests.last.path, '/api/chat');
        final ollamaMessages = capturedRequests.last.json['messages']! as List;
        expect((ollamaMessages.last as Map)['images'], isA<List>());

        // 4. Connection probe
        final probeMsg = await client.testConnection(claudeCfg);
        expect(probeMsg, contains('连接正常'));
        expect(probeMsg, contains('claude-3-5-haiku-latest'));
      },
    );

    test(
      'ConfigurableHttpOcrProvider multipartForm + customHeaders + responseTextPath + testEndpoint',
      () async {
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = previousOverrides);

        String? seenContentType;
        String? seenHeader;
        String rawBody = '';

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          seenContentType = req.headers.value(HttpHeaders.contentTypeHeader);
          seenHeader = req.headers.value('x-ocr-token');
          final bytes = await req.fold<BytesBuilder>(
            BytesBuilder(copy: false),
            (b, chunk) => b..add(chunk),
          );
          rawBody = latin1.decode(bytes.takeBytes());
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'nested': {
                  'lines': [
                    {'words': '全家便利店'},
                    {'words': '-12.50'},
                  ],
                },
              }),
            );
          await req.response.close();
        });

        final cfg = OcrEndpointConfig(
          mode: OcrModePreference.customHttp,
          endpointUrl: 'http://127.0.0.1:${server.port}/ocr/multipart',
          payloadFormat: OcrHttpPayloadFormat.multipartForm,
          fileFieldName: 'img_file',
          responseTextPath: 'nested.lines[].words',
          customHeaders: const {'X-Ocr-Token': 'tok-99'},
        );
        final provider = ConfigurableHttpOcrProvider(cfg);
        final text = await provider.recognizeImage(
          Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
          fileName: 'familymart.png',
        );
        expect(text, '全家便利店\n-12.50');
        expect(seenContentType, startsWith('multipart/form-data; boundary='));
        expect(seenHeader, 'tok-99');
        expect(rawBody, contains('name="img_file"; filename="familymart.png"'));

        final probe = await provider.testEndpoint();
        expect(probe, contains('接口连通正常'));
      },
    );

    test(
      'CustomHttpSpeechTranscriber multipart WAV upload + silent 0.2s probe + OcrService speech persistence',
      () async {
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = previousOverrides);

        String? authHeader;
        String? multipartBody;

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          authHeader = req.headers.value(HttpHeaders.authorizationHeader);
          final builder = await req.fold<BytesBuilder>(
            BytesBuilder(copy: false),
            (b, chunk) => b..add(chunk),
          );
          final reqBytes = builder.takeBytes();
          multipartBody = utf8.decode(reqBytes, allowMalformed: true);
          final isProbe = multipartBody!.contains('filename="probe.wav"');
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'text': isProbe ? '' : '用招行储蓄卡还招行信用卡3500'}));
          await req.response.close();
        });

        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);
        final ocrSvc = OcrService(db);

        final speechCfg = SpeechEngineConfig(
          mode: SpeechEngineMode.customHttp,
          endpointUrl: 'http://127.0.0.1:${server.port}/v1',
          apiKey: 'stt-key-1',
          model: 'FunAudioLLM/SenseVoiceSmall',
          language: 'zh',
          prompt: '招商银行',
        );
        await ocrSvc.saveSpeechConfig(
          commandId: 'save-speech-1',
          config: speechCfg,
        );
        expect(await ocrSvc.getSpeechConfig(), equals(speechCfg));

        final transcriber = CustomHttpSpeechTranscriber();
        final probeStatus = await transcriber.testConnection(speechCfg);
        expect(probeStatus, contains('语音接口连通正常'));
        expect(authHeader, 'Bearer stt-key-1');
        expect(multipartBody, contains('RIFF'));

        final transcript = await transcriber.transcribeWav(
          buildSilentMono16kWavBytes(durationMs: 250),
          config: speechCfg,
        );
        expect(transcript, '用招行储蓄卡还招行信用卡3500');
        expect(multipartBody, contains('name="model"'));
        expect(multipartBody, contains('FunAudioLLM/SenseVoiceSmall'));
        expect(multipartBody, contains('name="response_format"'));

        await ocrSvc.clearSpeechConfig(commandId: 'clear-speech-1');
        expect((await ocrSvc.getSpeechConfig()).isDefault, isTrue);
      },
    );
  });

  group('MethodChannelSpeechBridge & Native SpeechBridge guards', () {
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel(speechChannelName),
            null,
          );
    });

    test(
      'MethodChannelSpeechBridge streaming callbacks & WAV capture',
      () async {
        const channel = MethodChannel(speechChannelName);
        final calls = <MethodCall>[];
        final expectedWav = buildSilentMono16kWavBytes(durationMs: 100);

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              calls.add(call);
              return switch (call.method) {
                'getCapability' => {
                  'supported': true,
                  'permissionGranted': true,
                  'offlineAvailable': true,
                  'statusLabel': '系统语音识别就绪',
                },
                'startListening' => true,
                'stopListening' => null,
                'cancelListening' => null,
                'getWavCaptureCapability' => {
                  'supported': true,
                  'permissionGranted': true,
                  'statusLabel': '麦克风录音就绪',
                },
                'startWavRecording' => true,
                'stopWavRecording' => expectedWav,
                'cancelWavRecording' => null,
                _ => null,
              };
            });

        final bridge = MethodChannelSpeechBridge();
        addTearDown(bridge.dispose);

        final partials = <String>[];
        final finals = <String>[];
        final errors = <SpeechErrorEvent>[];
        bridge.onSpeechPartial.listen(partials.add);
        bridge.onSpeechFinal.listen(finals.add);
        bridge.onSpeechError.listen(errors.add);

        final cap = await bridge.getCapability();
        expect(cap.supported, isTrue);
        expect(cap.permissionGranted, isTrue);

        expect(await bridge.startListening(locale: 'zh-CN'), isTrue);
        await _sendNativeToFlutterSpeechCall(
          const MethodCall('onSpeechPartial', {'text': '早饭买煎饼'}),
        );
        await _sendNativeToFlutterSpeechCall(
          const MethodCall('onSpeechFinal', {'text': '早饭买煎饼微信花了9块5'}),
        );
        await _sendNativeToFlutterSpeechCall(
          const MethodCall('onSpeechError', {
            'code': 'ERROR_7',
            'message': '未听到清晰语音',
          }),
        );
        await Future<void>.delayed(Duration.zero);

        expect(partials, ['早饭买煎饼']);
        expect(finals, ['早饭买煎饼微信花了9块5']);
        expect(errors.single.code, 'ERROR_7');

        expect(await bridge.startWavRecording(), isTrue);
        final wav = await bridge.stopWavRecording();
        expect(wav.length, expectedWav.length);
        expect(
          calls.map((c) => c.method),
          containsAll([
            'startListening',
            'startWavRecording',
            'stopWavRecording',
          ]),
        );
      },
    );

    test(
      'Native SpeechBridge files exist and obey Windows _HAS_EXCEPTIONS=0, Linux CLI WAV, and OHOS strict ArkTS rules',
      () {
        final winH = File('windows/runner/speech_bridge.h');
        final winCpp = File('windows/runner/speech_bridge.cpp');
        final linuxH = File('linux/runner/speech_bridge.h');
        final linuxCc = File('linux/runner/speech_bridge.cc');
        final ohosEts = File(
          'ohos/entry/src/main/ets/plugins/SpeechBridge.ets',
        );
        final androidKt = File(
          'android/app/src/main/kotlin/com/tallyisle/app/SpeechBridge.kt',
        );
        final iosSwift = File('ios/Runner/SpeechBridge.swift');
        final macSwift = File('macos/Runner/SpeechBridge.swift');

        for (final f in [
          winH,
          winCpp,
          linuxH,
          linuxCc,
          ohosEts,
          androidKt,
          iosSwift,
          macSwift,
        ]) {
          expect(f.existsSync(), isTrue, reason: 'Missing ${f.path}');
        }

        // Windows C++ redlines: zero exceptions, zero std::sto*, zero std::filesystem, links winmm.lib
        final winSrc =
            '${winH.readAsStringSync()}\n${winCpp.readAsStringSync()}';
        expect(winSrc, contains('#pragma comment(lib, "winmm.lib")'));
        expect(winSrc, contains('waveInOpen'));
        // Strip comments before scanning for C++ exception keywords.
        final winCodeOnly = winSrc
            .replaceAll(RegExp(r'//[^\n]*'), '')
            .replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
        expect(
          RegExp(r'\b(?:try|catch|throw)\b').hasMatch(winCodeOnly),
          isFalse,
        );
        expect(RegExp(r'\bstd::sto').hasMatch(winCodeOnly), isFalse);
        expect(winCodeOnly.contains('std::filesystem'), isFalse);

        // Linux C++: pw-record / parecord / arecord via g_spawn_async + g_unlink cleanup
        final linuxSrc = linuxCc.readAsStringSync();
        expect(linuxSrc, contains('pw-record'));
        expect(linuxSrc, contains('parecord'));
        expect(linuxSrc, contains('arecord'));
        expect(linuxSrc, contains('g_spawn_async'));
        expect(linuxSrc, contains('g_unlink'));

        // HarmonyOS ArkTS: zero implicit `: any` / `as any`
        final etsSrc = ohosEts.readAsStringSync();
        expect(etsSrc, contains('com.tallyisle/speech'));
        expect(RegExp(r':\s*any\b|\bas\s+any\b').hasMatch(etsSrc), isFalse);
      },
    );
  });
}
