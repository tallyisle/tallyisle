import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;

import '../../core/failure.dart';
import '../../core/money.dart';
import '../../domain/ledger/record_extra.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart'
    show RateTable, normalizeCurrency;
import '../../domain/rules/auto_map_rules.dart';
import '../../domain/rules/currency_rates.dart' show baseCurrency, billSnapshot;
import '../../domain/rules/ocr_bill_rules.dart';
import '../../domain/rules/record_keypad_calc.dart' show maxKeypadAmountMinor;
import '../../domain/rules/smart_bill_nlp_rules.dart';
import '../../platform/auto_bill_bridge.dart';
import '../../platform/files.dart';
import '../db/database.dart';
import '../db/failures.dart';
import '../ledger/ledger_service.dart';
import 'url_scheme_service.dart'
    show filterVisibleCategories, matchCategoryByRef, matchFundingAssetByHint;

/// Detects the actual MIME type of [bytes] from binary magic numbers first,
/// falling back to [fileName] extension only when no signature matches (`F-15`).
String detectImageMimeType(Uint8List bytes, {String? fileName}) {
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return 'image/jpeg';
  }
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A) {
    return 'image/png';
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return 'image/webp';
  }
  if (bytes.length >= 6 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x38) {
    return 'image/gif';
  }
  if (bytes.length >= 12 &&
      bytes[4] == 0x66 &&
      bytes[5] == 0x74 &&
      bytes[6] == 0x79 &&
      bytes[7] == 0x70) {
    final brand = String.fromCharCodes(bytes.sublist(8, 12)).toLowerCase();
    if (const {'heic', 'heix', 'hevc', 'hevx'}.contains(brand)) {
      return 'image/heic';
    }
    if (const {'mif1', 'msf1', 'heif'}.contains(brand)) {
      return 'image/heif';
    }
    if (const {'avif', 'avis'}.contains(brand)) {
      return 'image/avif';
    }
  }
  final lower = (fileName ?? '').trim().toLowerCase();
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
  if (lower.endsWith('.webp')) return 'image/webp';
  if (lower.endsWith('.gif')) return 'image/gif';
  if (lower.endsWith('.heic')) return 'image/heic';
  if (lower.endsWith('.heif')) return 'image/heif';
  if (lower.endsWith('.avif')) return 'image/avif';
  return 'image/png';
}

(int, int)? _probeRasterDimensions(Uint8List bytes, String mime) {
  if (mime == 'image/png' && bytes.length >= 24) {
    final w =
        (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19];
    final h =
        (bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23];
    if (w > 0 && h > 0) return (w, h);
  }
  if (mime == 'image/jpeg' && bytes.length >= 4) {
    var offset = 2;
    while (offset + 8 < bytes.length) {
      if (bytes[offset] != 0xFF) {
        offset++;
        continue;
      }
      final marker = bytes[offset + 1];
      if (marker == 0xFF) {
        offset++;
        continue;
      }
      if (marker == 0xD8 || marker == 0xD9) {
        offset += 2;
        continue;
      }
      final segLen = (bytes[offset + 2] << 8) | bytes[offset + 3];
      if (segLen < 2 || offset + 2 + segLen > bytes.length) break;
      final isSof =
          (marker >= 0xC0 && marker <= 0xC3) ||
          (marker >= 0xC5 && marker <= 0xC7) ||
          (marker >= 0xC9 && marker <= 0xCB) ||
          (marker >= 0xCD && marker <= 0xCF);
      if (isSof && segLen >= 7) {
        final h = (bytes[offset + 5] << 8) | bytes[offset + 6];
        final w = (bytes[offset + 7] << 8) | bytes[offset + 8];
        if (w > 0 && h > 0) return (w, h);
      }
      offset += 2 + segLen;
    }
  }
  return null;
}

/// Downscales oversized screenshots (`> maxDimension` or `> byteThreshold`) and
/// transcodes `HEIC` / `HEIF` / `AVIF` inputs to `image/png` when supported by
/// the platform codec so OpenAI-compatible vision endpoints avoid `400` / `413`
/// rejections (`F-15`).
Future<({Uint8List bytes, String mime})> prepareAiVisionImagePayload(
  Uint8List imageBytes, {
  String? fileName,
  int maxDimension = 1920,
  int byteThreshold = 1536 * 1024,
}) async {
  final mime = detectImageMimeType(imageBytes, fileName: fileName);
  final needsFormatTranscode =
      mime == 'image/heic' || mime == 'image/heif' || mime == 'image/avif';
  final dims = _probeRasterDimensions(imageBytes, mime);
  final exceedsDims =
      dims != null && (dims.$1 > maxDimension || dims.$2 > maxDimension);
  if (!needsFormatTranscode &&
      !exceedsDims &&
      imageBytes.length <= byteThreshold) {
    return (bytes: imageBytes, mime: mime);
  }

  try {
    int? targetWidth;
    int? targetHeight;
    if (dims != null && (dims.$1 > maxDimension || dims.$2 > maxDimension)) {
      if (dims.$1 >= dims.$2) {
        targetWidth = maxDimension;
      } else {
        targetHeight = maxDimension;
      }
    } else if (imageBytes.length > byteThreshold) {
      targetWidth = maxDimension;
    }
    final codec = await ui.instantiateImageCodec(
      imageBytes,
      targetWidth: targetWidth,
      targetHeight: targetHeight,
    );
    try {
      final frame = await codec.getNextFrame();
      try {
        final data = await frame.image.toByteData(
          format: ui.ImageByteFormat.png,
        );
        if (data != null) {
          final encoded = data.buffer.asUint8List();
          if (needsFormatTranscode ||
              exceedsDims ||
              encoded.length < imageBytes.length) {
            return (bytes: encoded, mime: 'image/png');
          }
        }
      } finally {
        frame.image.dispose();
      }
    } finally {
      codec.dispose();
    }
  } catch (_) {
    // Fall back to original bytes when running in headless Dart VM tests or
    // when the host OS lacks a decoder for the input container.
  }
  return (bytes: imageBytes, mime: mime);
}

/// Pluggable OCR provider contract (`F-021`, `ADR-017`).
///
/// Must explicitly surface `'未配置'` when unconfigured and NEVER fake image recognition.
abstract interface class OcrProvider {
  String get id;
  String get label;
  bool get isConfigured;

  /// Returns `'未配置'` when unconfigured or `'已配置'` when ready (`ADR-017`).
  String get statusLabel;
  Capability get capability;

  /// Recognizes plain text lines from [imageBytes], or throws `Failure(unsupportedCapability)`
  /// when unconfigured.
  Future<String> recognizeImage(Uint8List imageBytes, {String? fileName});
}

/// Default honest unconfigured provider (`ADR-017`).
final class UnconfiguredOcrProvider implements OcrProvider {
  const UnconfiguredOcrProvider({this.hint = ocrUnconfiguredStatusLabel});

  /// Human-readable reason shown in [capability] (e.g. desktop hint).
  final String hint;

  @override
  String get id => 'unconfigured';

  @override
  String get label => '自定义 HTTP OCR 接口';

  @override
  bool get isConfigured => false;

  @override
  String get statusLabel => ocrUnconfiguredStatusLabel;

  @override
  Capability get capability => Capability(CapabilityState.unconfigured, hint);

  @override
  Future<String> recognizeImage(Uint8List imageBytes, {String? fileName}) {
    throw const Failure(
      FailureCode.unsupportedCapability,
      'OCR 服务未配置：请先配置 HTTP OCR 接口地址，或直接粘贴账单文本进行解析',
    );
  }
}

/// Built-in on-device OCR (Android ML Kit Chinese / iOS Vision / HarmonyOS
/// CoreVisionKit) via `AutoBillBridge.recognizeImageOffline`. Zero network.
final class NativeOfflineOcrProvider implements OcrProvider {
  const NativeOfflineOcrProvider(this.bridge);

  final AutoBillBridge bridge;

  @override
  String get id => 'native_offline';

  @override
  String get label => '本机离线识图';

  @override
  bool get isConfigured => true;

  @override
  String get statusLabel => ocrNativeOfflineReadyLabel;

  @override
  Capability get capability =>
      const Capability(CapabilityState.available, ocrNativeOfflineReadyLabel);

  @override
  Future<String> recognizeImage(
    Uint8List imageBytes, {
    String? fileName,
  }) async {
    if (imageBytes.isEmpty) {
      throw const Failure(FailureCode.validation, '所选图片内容为空');
    }
    final result = await bridge.recognizeImageOffline(
      imageBytes,
      fileName: fileName,
    );
    if (!result.supported) {
      throw const Failure(
        FailureCode.unsupportedCapability,
        '当前设备不支持本机离线识图，请改用自定义接口或直接粘贴账单文本',
      );
    }
    if (result.text.trim().isEmpty) {
      throw const Failure(FailureCode.validation, '未在图片中识别到文字，请换一张更清晰的截图');
    }
    return result.text;
  }
}

/// Optional OpenAI-compatible AI client (text parsing & image transcription).
abstract interface class AiBillParserClient {
  /// Parses free text into validated bills (`parseAiBillJsonResponse`).
  Future<List<SmartBillParseResult>> parseText(
    String text, {
    required AiBillParserConfig config,
    required int nowMs,
    List<String> categoryNames = const [],
    List<String> assetNames = const [],
  });

  /// Transcribes all visible text lines in an image (multimodal models).
  Future<String> transcribeImage(
    Uint8List imageBytes, {
    required AiBillParserConfig config,
    String? fileName,
  });
}

/// `dart:io` `HttpClient` implementation of an OpenAI-compatible
/// `/chat/completions` client (DeepSeek / 通义千问 / OpenAI …). Zero third-party
/// packages; only used when the user explicitly enables it (`P-03`).
final class OpenAiCompatibleBillParserClient implements AiBillParserClient {
  OpenAiCompatibleBillParserClient({HttpClient Function()? httpClientFactory})
    : _httpClientFactory = httpClientFactory ?? HttpClient.new;

  final HttpClient Function() _httpClientFactory;

  static const int _maxResponseBytes = 4 * 1024 * 1024;

  @override
  Future<List<SmartBillParseResult>> parseText(
    String text, {
    required AiBillParserConfig config,
    required int nowMs,
    List<String> categoryNames = const [],
    List<String> assetNames = const [],
  }) async {
    if (text.trim().isEmpty) {
      throw const Failure(FailureCode.validation, '待识别文本为空');
    }
    final content = await _chat(config, [
      for (final m in buildAiBillParserMessages(
        text,
        nowMs: nowMs,
        categoryNames: categoryNames,
        assetNames: assetNames,
      ))
        m,
    ]);
    return parseAiBillJsonResponse(content, nowMs: nowMs);
  }

  @override
  Future<String> transcribeImage(
    Uint8List imageBytes, {
    required AiBillParserConfig config,
    String? fileName,
  }) async {
    if (imageBytes.isEmpty) {
      throw const Failure(FailureCode.validation, '所选图片内容为空');
    }
    final prepared = await prepareAiVisionImagePayload(
      imageBytes,
      fileName: fileName,
    );
    final text = await _chat(config, [
      {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': '请逐行原样输出这张账单图片中的全部文字，不要解释、不要总结。'},
          {
            'type': 'image_url',
            'image_url': {
              'url':
                  'data:${prepared.mime};base64,${base64Encode(prepared.bytes)}',
            },
          },
        ],
      },
    ]);
    if (text.trim().isEmpty) {
      throw const Failure(FailureCode.validation, 'AI 未识别到图片文字');
    }
    return text.trim();
  }

  Future<String> _chat(
    AiBillParserConfig config,
    List<Map<String, Object>> messages,
  ) async {
    if (!config.isConfigured) {
      throw const Failure(
        FailureCode.unsupportedCapability,
        'AI 识账未配置：请先填写接口地址与模型名称并启用',
      );
    }
    final uri = config.chatCompletionsUri;
    final timeout = Duration(seconds: config.timeoutSeconds.clamp(5, 120));
    final client = _httpClientFactory()..connectionTimeout = timeout;
    try {
      final request = await client.postUrl(uri).timeout(timeout);
      request.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/json; charset=utf-8',
      );
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final token = config.apiKey.trim();
      if (token.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      request.add(
        utf8.encode(
          jsonEncode({
            'model': config.model.trim(),
            'messages': messages,
            'temperature': 0,
            'stream': false,
          }),
        ),
      );
      final response = await request.close().timeout(timeout);
      final chunks = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(timeout)) {
        if (chunks.length + chunk.length > _maxResponseBytes) {
          throw const Failure(FailureCode.validation, 'AI 接口响应体积超出限制');
        }
        chunks.add(chunk);
      }
      if (response.statusCode == 401 || response.statusCode == 403) {
        throw Failure(
          FailureCode.authRequired,
          'AI 接口鉴权未通过（HTTP ${response.statusCode}），请检查 API Key',
        );
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Failure(
          FailureCode.remoteUnavailable,
          'AI 接口请求失败（HTTP ${response.statusCode}）',
        );
      }
      final body = utf8.decode(chunks.takeBytes(), allowMalformed: true);
      final Object? decoded;
      try {
        decoded = jsonDecode(body);
      } on FormatException {
        throw const Failure(FailureCode.validation, 'AI 接口返回的不是有效 JSON');
      }
      if (decoded is Map) {
        final choices = decoded['choices'];
        if (choices is List && choices.isNotEmpty && choices.first is Map) {
          final first = choices.first as Map;
          final message = first['message'];
          if (message is Map && message['content'] is String) {
            return message['content'] as String;
          }
          if (first['text'] is String) return first['text'] as String;
        }
      }
      throw const Failure(
        FailureCode.validation,
        'AI 接口响应缺少 choices[0].message.content',
      );
    } on Failure {
      rethrow;
    } on TimeoutException {
      throw const Failure(
        FailureCode.remoteUnavailable,
        'AI 接口请求超时，请检查网络或服务状态',
      );
    } on SocketException catch (e) {
      throw Failure(FailureCode.remoteUnavailable, '无法连接 AI 接口：${e.message}');
    } on HttpException catch (e) {
      throw Failure(FailureCode.remoteUnavailable, 'AI 接口通信异常：${e.message}');
    } catch (_) {
      throw const Failure(FailureCode.remoteUnavailable, 'AI 识账请求未完成，请检查接口配置');
    } finally {
      client.close(force: true);
    }
  }
}

/// Multimodal AI image transcription provider (`OcrModePreference.aiVision`).
final class AiVisionOcrProvider implements OcrProvider {
  const AiVisionOcrProvider(this.config, this.client);

  final AiBillParserConfig config;
  final AiBillParserClient client;

  @override
  String get id => 'ai_vision';

  @override
  String get label => '自定义 AI 大模型识图';

  @override
  bool get isConfigured => config.isConfigured && config.useForImages;

  @override
  String get statusLabel =>
      isConfigured ? ocrConfiguredStatusLabel : ocrUnconfiguredStatusLabel;

  @override
  Capability get capability => isConfigured
      ? Capability(
          CapabilityState.available,
          '已连接至 ${config.chatCompletionsUri.host}',
        )
      : const Capability(
          CapabilityState.unconfigured,
          ocrUnconfiguredStatusLabel,
        );

  @override
  Future<String> recognizeImage(Uint8List imageBytes, {String? fileName}) {
    if (!isConfigured) {
      throw const Failure(
        FailureCode.unsupportedCapability,
        'AI 识图未配置：请在 AI 识账设置中启用并允许用于图片',
      );
    }
    return client.transcribeImage(
      imageBytes,
      config: config,
      fileName: fileName,
    );
  }
}

/// User-configured HTTP OCR provider backed by `dart:io` `HttpClient` (`ADR-017`, `P-03`).
final class ConfigurableHttpOcrProvider implements OcrProvider {
  ConfigurableHttpOcrProvider(
    this.config, {
    HttpClient Function()? httpClientFactory,
  }) : _httpClientFactory = httpClientFactory ?? HttpClient.new;

  final OcrEndpointConfig config;
  final HttpClient Function() _httpClientFactory;

  static const int _maxResponseBytes = 4 * 1024 * 1024;

  @override
  String get id => 'configurable_http';

  @override
  String get label => '自定义 HTTP OCR 接口';

  @override
  bool get isConfigured => config.isConfigured;

  @override
  String get statusLabel => config.statusLabel;

  @override
  Capability get capability => config.isConfigured
      ? Capability(
          CapabilityState.available,
          '已连接至 ${Uri.parse(config.endpointUrl.trim()).host}',
        )
      : const Capability(
          CapabilityState.unconfigured,
          ocrUnconfiguredStatusLabel,
        );

  @override
  Future<String> recognizeImage(
    Uint8List imageBytes, {
    String? fileName,
  }) async {
    if (!config.isConfigured) {
      throw const Failure(
        FailureCode.unsupportedCapability,
        'OCR 服务未配置：请先配置 HTTP OCR 接口地址，或直接粘贴账单文本进行解析',
      );
    }
    if (imageBytes.isEmpty) {
      throw const Failure(FailureCode.validation, '所选图片内容为空');
    }

    final uri = Uri.parse(config.endpointUrl.trim());
    final timeout = Duration(seconds: config.timeoutSeconds.clamp(5, 120));
    final client = _httpClientFactory()..connectionTimeout = timeout;

    try {
      final request = await client.postUrl(uri).timeout(timeout);
      request.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/json; charset=utf-8',
      );
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final token = config.apiKey.trim();
      if (token.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }

      final requestPayload = jsonEncode({
        'image_base64': base64Encode(imageBytes),
        if (fileName != null && fileName.trim().isNotEmpty)
          'file_name': fileName.trim(),
      });
      request.add(utf8.encode(requestPayload));

      final response = await request.close().timeout(timeout);
      final chunks = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(timeout)) {
        if (chunks.length + chunk.length > _maxResponseBytes) {
          throw const Failure(FailureCode.validation, 'OCR 接口响应体积超出限制');
        }
        chunks.add(chunk);
      }

      if (response.statusCode == 401 || response.statusCode == 403) {
        throw Failure(
          FailureCode.authRequired,
          'OCR 接口鉴权未通过（HTTP ${response.statusCode}），请检查 API Key',
        );
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Failure(
          FailureCode.remoteUnavailable,
          'OCR 接口请求失败（HTTP ${response.statusCode}）',
        );
      }

      final bodyText = utf8.decode(chunks.takeBytes(), allowMalformed: true);
      return extractTextFromOcrJsonResponse(bodyText);
    } on Failure {
      rethrow;
    } on TimeoutException {
      throw const Failure(
        FailureCode.remoteUnavailable,
        'OCR 接口请求超时，请检查网络或服务状态',
      );
    } on SocketException catch (e) {
      throw Failure(FailureCode.remoteUnavailable, '无法连接 OCR 接口：${e.message}');
    } on HttpException catch (e) {
      throw Failure(FailureCode.remoteUnavailable, 'OCR 接口通信异常：${e.message}');
    } catch (_) {
      throw const Failure(FailureCode.remoteUnavailable, 'OCR 识别请求未完成，请检查接口配置');
    } finally {
      client.close(force: true);
    }
  }
}

/// Coordinates `OcrProvider` configuration in `ti_preference`, OCR image/text
/// parsing, rule pre-matching, and atomic batch confirmation into `LedgerService` (`F-021`).
final class OcrService {
  OcrService(
    this.db, {
    LedgerService? ledgerService,
    HttpClient Function()? httpClientFactory,
    AutoBillBridge? bridge,
    AiBillParserClient? aiClient,
    bool? nativeOfflineSupported,
  }) : _ledger = ledgerService ?? LedgerService(db),
       _httpClientFactory = httpClientFactory,
       _bridge = bridge,
       _aiClient = aiClient,
       _nativeOfflineSupported = nativeOfflineSupported;

  final AppDatabase db;
  final LedgerService _ledger;
  final HttpClient Function()? _httpClientFactory;
  final AutoBillBridge? _bridge;
  final AiBillParserClient? _aiClient;
  final bool? _nativeOfflineSupported;

  /// Whether the built-in on-device engine can be used (Android / iOS /
  /// HarmonyOS with a bridge). Desktop & tests without a bridge: `false`.
  bool get nativeOfflineAvailable {
    if (_bridge == null) return false;
    final override = _nativeOfflineSupported;
    if (override != null) return override;
    if (kIsWeb) return false;
    final p = defaultTargetPlatform;
    return p == TargetPlatform.android ||
        p == TargetPlatform.iOS ||
        p.name == 'ohos';
  }

  /// Watches `OcrEndpointConfig` stored in `ti_preference` (`ocr_provider_config`).
  Stream<OcrEndpointConfig> watchConfig() =>
      (db.select(db.preferences)
            ..where((t) => t.key.equals(ocrProviderPreferenceKey)))
          .watchSingleOrNull()
          .map((row) => OcrEndpointConfig.parse(row?.value));

  /// Reads current `OcrEndpointConfig` once.
  Future<OcrEndpointConfig> getConfig() => guardDatabase(() async {
    final row = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(ocrProviderPreferenceKey))).getSingleOrNull();
    return OcrEndpointConfig.parse(row?.value);
  });

  /// Watches the active [OcrProvider] (reacts to OCR and AI config rows).
  Stream<OcrProvider> watchProvider() =>
      (db.select(db.preferences)..where(
            (t) => t.key.isIn(const [
              ocrProviderPreferenceKey,
              aiBillParserConfigPreferenceKey,
            ]),
          ))
          .watch()
          .map(_providerForRows);

  /// Builds the active [OcrProvider] once.
  Future<OcrProvider> getProvider() => guardDatabase(() async {
    final rows =
        await (db.select(db.preferences)..where(
              (t) => t.key.isIn(const [
                ocrProviderPreferenceKey,
                aiBillParserConfigPreferenceKey,
              ]),
            ))
            .get();
    return _providerForRows(rows);
  });

  OcrProvider _providerForRows(List<Preference> rows) {
    String? valueOf(String key) =>
        rows.where((r) => r.key == key).firstOrNull?.value;
    return _providerForConfig(
      OcrEndpointConfig.parse(valueOf(ocrProviderPreferenceKey)),
      AiBillParserConfig.parse(valueOf(aiBillParserConfigPreferenceKey)),
    );
  }

  /// Provider resolution:
  /// - `customHttp` (or `nativeOffline` with a configured endpoint override)
  ///   → [ConfigurableHttpOcrProvider];
  /// - `aiVision` with an enabled AI config allowing images → [AiVisionOcrProvider];
  /// - `nativeOffline` on Android / iOS / HarmonyOS → [NativeOfflineOcrProvider];
  /// - otherwise an honest [UnconfiguredOcrProvider] (`'未配置'`).
  OcrProvider _providerForConfig(
    OcrEndpointConfig config, [
    AiBillParserConfig ai = const AiBillParserConfig(),
  ]) {
    switch (config.effectiveMode) {
      case OcrModePreference.customHttp:
        if (!config.isConfigured) return const UnconfiguredOcrProvider();
        return ConfigurableHttpOcrProvider(
          config,
          httpClientFactory: _httpClientFactory,
        );
      case OcrModePreference.aiVision:
        final client = _aiClient;
        if (client != null && ai.isConfigured && ai.useForImages) {
          return AiVisionOcrProvider(ai, client);
        }
        return const UnconfiguredOcrProvider(hint: 'AI 识图未配置：请启用 AI 识账并允许用于图片');
      case OcrModePreference.nativeOffline:
        final bridge = _bridge;
        if (bridge != null && nativeOfflineAvailable) {
          return NativeOfflineOcrProvider(bridge);
        }
        return const UnconfiguredOcrProvider(hint: ocrDesktopUnconfiguredHint);
    }
  }

  Future<T> _command<T>(
    String commandId,
    List<Object?> payload,
    Future<String> Function() body,
    T Function(String resultId) decodeResult,
  ) async {
    if (commandId.isEmpty || commandId.length > 128) {
      throw const Failure(FailureCode.validation, '提交标识无效');
    }
    final hash = sha256.convert(utf8.encode(jsonEncode(payload))).toString();
    return guardDatabase(
      () => db.transaction(() async {
        final prev = await (db.select(
          db.writeCommands,
        )..where((t) => t.commandId.equals(commandId))).getSingleOrNull();
        if (prev != null) {
          if (prev.payloadHash != hash) {
            throw const Failure(FailureCode.conflict, '同一提交标识的内容发生变化');
          }
          return decodeResult(prev.resultId);
        }
        final resultId = await body();
        await db
            .into(db.writeCommands)
            .insert(
              WriteCommandsCompanion.insert(
                commandId: commandId,
                payloadHash: hash,
                resultId: resultId,
                committedAt: db.nowMs(),
              ),
            );
        return decodeResult(resultId);
      }),
    );
  }

  /// Validates and persists `OcrEndpointConfig` in `ti_preference` (`ADR-017`).
  Future<OcrEndpointConfig> saveConfig({
    required String commandId,
    required OcrEndpointConfig config,
  }) => _command(commandId, ['ocr-save-config-v1', config.encode()], () async {
    final validated = config.validated();
    if (validated.isDefault) {
      await (db.delete(
        db.preferences,
      )..where((t) => t.key.equals(ocrProviderPreferenceKey))).go();
    } else {
      await db
          .into(db.preferences)
          .insertOnConflictUpdate(
            PreferencesCompanion.insert(
              key: ocrProviderPreferenceKey,
              value: validated.encode(),
            ),
          );
    }
    return validated.encode();
  }, OcrEndpointConfig.parse);

  /// Resets `OcrProvider` back to `'未配置'`.
  Future<void> clearConfig({required String commandId}) =>
      _command(commandId, const ['ocr-clear-config-v1'], () async {
        await (db.delete(
          db.preferences,
        )..where((t) => t.key.equals(ocrProviderPreferenceKey))).go();
        return 'cleared';
      }, (_) {});

  /// Calls the active [OcrProvider] to recognize [imageBytes] and parses candidates.
  /// Throws `Failure(FailureCode.unsupportedCapability)` when unconfigured (`ADR-017`).
  Future<(String, List<OcrBillCandidate>)> recognizeImageToCandidates(
    Uint8List imageBytes, {
    String? fileName,
    int? bookId,
    DateTime? now,
  }) async {
    final provider = await getProvider();
    final recognizedText = await provider.recognizeImage(
      imageBytes,
      fileName: fileName,
    );
    final candidates = await parseTextToCandidates(
      recognizedText,
      bookId: bookId,
      now: now,
    );
    return (recognizedText, candidates);
  }

  /// Parses pasted or OCR-recognized ledger/receipt text and enriches each candidate
  /// with `auto_map` rule matches and book category/account pre-selections.
  Future<List<OcrBillCandidate>> parseTextToCandidates(
    String rawText, {
    int? bookId,
    DateTime? now,
  }) => guardDatabase(() async {
    final moment = (now ?? DateTime.fromMillisecondsSinceEpoch(db.nowMs()))
        .toLocal();
    var rawCandidates = parseOcrBillCandidates(
      rawText,
      defaultYear: moment.year,
      fallbackTimeMs: moment.millisecondsSinceEpoch,
    );

    final book = await _resolveBook(bookId);
    final categories =
        await (db.select(db.recordCategories)
              ..where((t) => t.accountBookId.equals(book.id))
              ..orderBy([
                (t) => OrderingTerm.asc(t.sort),
                (t) => OrderingTerm.asc(t.id),
              ]))
            .get();
    final assets =
        await (db.select(db.assets)..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.id),
            ]))
            .get();
    final links = await db.select(db.assetBooks).get();
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    bool visibleInBook(Asset a) =>
        boundBooks[a.id] == null || boundBooks[a.id]!.contains(book.id);

    if (rawCandidates.isEmpty &&
        _aiClient != null &&
        rawText.trim().isNotEmpty &&
        !isExplicitlyRejectedPaymentNoise(rawText)) {
      final aiPref =
          await (db.select(db.preferences)
                ..where((t) => t.key.equals(aiBillParserConfigPreferenceKey)))
              .getSingleOrNull();
      final aiConfig = AiBillParserConfig.parse(aiPref?.value);
      if (aiConfig.isConfigured) {
        try {
          final visibleAllCats = filterVisibleCategories(categories);
          final aiBills = await _aiClient.parseText(
            rawText,
            config: aiConfig,
            nowMs: moment.millisecondsSinceEpoch,
            categoryNames: [for (final c in visibleAllCats) c.name],
            assetNames: [
              for (final a in assets)
                if (a.type != AssetType.debt &&
                    a.status == AssetStatus.active &&
                    visibleInBook(a))
                  a.name,
            ],
          );
          rawCandidates = [
            for (var i = 0; i < aiBills.length; i++)
              if (aiBills[i].recordType == RecordType.expense ||
                  aiBills[i].recordType == RecordType.income)
                OcrBillCandidate(
                  index: i,
                  type: aiBills[i].recordType,
                  money: aiBills[i].money,
                  discount: aiBills[i].discount,
                  sourceCurrency: detectExplicitPaymentCurrency(
                    aiBills[i].rawText,
                  ),
                  recordTimeMs: aiBills[i].recordTimeMs,
                  merchant: aiBills[i].remark,
                  remark: aiBills[i].remark,
                  categoryHint: aiBills[i].categoryHint,
                  accountHint: aiBills[i].assetHint,
                ),
          ];
        } on Failure {
          // Keep offline result when AI fallback is unreachable.
        }
      }
    }

    if (rawCandidates.isEmpty) return const [];

    final autoRows = await db.select(db.autoMaps).get();
    final rules = [
      for (final row in autoRows)
        if (isAutoMapRuleKey(row.key))
          AutoMapRule(
            id: row.id,
            key: row.key,
            info: AutoMapInfo.parse(row.mapInfo),
          ),
    ];

    final enriched = <OcrBillCandidate>[];
    for (final item in rawCandidates) {
      final matched = matchAutoMapRules(rules, [
        item.merchant,
        item.remark,
        ?item.categoryHint,
        ?item.accountHint,
      ]);
      final effectiveType =
          (matched.recordType == RecordType.income ||
              matched.recordType == RecordType.expense)
          ? matched.recordType!
          : item.type;
      final wantCatType = effectiveType == RecordType.income
          ? RecordType.income
          : RecordType.expense;
      final dirCategories = categories
          .where((c) => c.type == wantCatType)
          .toList(growable: false);
      final visibleDirCategories = filterVisibleCategories(
        categories,
        type: wantCatType,
      );

      int? catId;
      if (matched.categoryId != null) {
        catId = visibleDirCategories
            .where((c) => c.id == matched.categoryId)
            .firstOrNull
            ?.id;
      }
      if (catId == null && item.categoryHint != null) {
        catId = matchCategoryByRef(
          visibleDirCategories,
          item.categoryHint!,
          includeHidden: false,
        )?.id;
      }
      catId ??=
          (visibleDirCategories.firstOrNull ?? dirCategories.firstOrNull)?.id;

      int? resolvedAssetId;
      if (matched.assetId != null) {
        resolvedAssetId = assets
            .where(
              (a) =>
                  a.id == matched.assetId &&
                  a.type != AssetType.debt &&
                  a.status == AssetStatus.active &&
                  visibleInBook(a),
            )
            .firstOrNull
            ?.id;
      }
      resolvedAssetId ??= matchFundingAssetByHint(
        assets: assets,
        links: links,
        bookId: book.id,
        rawHint: item.accountHint,
      )?.id;

      enriched.add(
        item.copyWith(
          type: effectiveType,
          remark: matched.remark ?? item.remark,
          categoryId: catId,
          assetId: resolvedAssetId,
        ),
      );
    }
    return enriched;
  });

  /// Atomically confirms all `selected` [OcrBillCandidate]s into `LedgerService` (`ADR-009`).
  Future<List<String>> confirmCandidates({
    required String commandId,
    int? bookId,
    required List<OcrBillCandidate> candidates,
    int? defaultAssetId,
  }) async {
    final selected = candidates
        .where((c) => c.selected)
        .toList(growable: false);
    if (selected.isEmpty) {
      throw const Failure(FailureCode.validation, '请至少勾选一条需要入账的识别记录');
    }

    final payloadItems = [
      for (final c in selected)
        [
          c.index,
          c.type,
          c.money.toJson(),
          c.discount?.toJson(),
          c.recordTimeMs,
          c.remark,
          c.categoryId,
          c.assetId,
          if (c.sourceCurrency != null) c.sourceCurrency,
        ],
    ];

    return _command<List<String>>(
      commandId,
      ['ocr-confirm-batch-v1', bookId, defaultAssetId, payloadItems],
      () async {
        final book = await _resolveBook(bookId);
        final categories =
            await (db.select(db.recordCategories)
                  ..where((t) => t.accountBookId.equals(book.id))
                  ..orderBy([
                    (t) => OrderingTerm.asc(t.sort),
                    (t) => OrderingTerm.asc(t.id),
                  ]))
                .get();
        final assets = await db.select(db.assets).get();
        final links = await db.select(db.assetBooks).get();
        final boundBooks = <int, Set<int>>{};
        for (final l in links) {
          boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
        }
        bool visibleInBook(Asset a) =>
            boundBooks[a.id] == null || boundBooks[a.id]!.contains(book.id);
        final currencyRows = await db.select(db.currencies).get();
        final rates = RateTable.usable([
          for (final r in currencyRows)
            (code: r.code, rateToAnchor: r.rateToAnchor),
        ]);

        final createdIds = <String>[];
        for (var i = 0; i < selected.length; i++) {
          final item = selected[i];
          if (item.money.units <= BigInt.zero) {
            throw Failure(FailureCode.validation, '第 ${i + 1} 条记录金额须大于 0');
          }
          if (item.money.storageMinor > maxKeypadAmountMinor) {
            throw Failure(
              FailureCode.validation,
              '第 ${i + 1} 条记录金额不能超过 88888888888.00',
            );
          }
          final type = item.type == RecordType.income
              ? RecordType.income
              : RecordType.expense;
          final dirCats = categories
              .where((c) => c.type == type)
              .toList(growable: false);
          final visibleDirCats = filterVisibleCategories(
            categories,
            type: type,
          );

          final cat = item.categoryId != null
              ? (visibleDirCats
                        .where((c) => c.id == item.categoryId)
                        .firstOrNull ??
                    visibleDirCats.firstOrNull ??
                    dirCats.where((c) => c.id == item.categoryId).firstOrNull)
              : (visibleDirCats.firstOrNull ?? dirCats.firstOrNull);
          if (cat == null) {
            throw Failure(
              FailureCode.validation,
              '第 ${i + 1} 条记录缺少有效${type == RecordType.income ? '收入' : '支出'}分类',
            );
          }

          final effectiveAssetId = item.assetId ?? defaultAssetId ?? noRef;
          Asset? asset;
          if (effectiveAssetId != noRef) {
            asset = assets
                .where(
                  (a) =>
                      a.id == effectiveAssetId &&
                      a.type != AssetType.debt &&
                      a.status == AssetStatus.active &&
                      visibleInBook(a),
                )
                .firstOrNull;
            if (asset == null) {
              throw Failure(
                FailureCode.validation,
                '第 ${i + 1} 条记录所选账户不可用或未绑定到当前账本',
              );
            }
          }

          final discount = item.discount;
          if (discount != null && discount.units > item.money.units) {
            throw Failure(FailureCode.validation, '第 ${i + 1} 条记录优惠金额不能大于账单金额');
          }
          final hasDiscount = discount != null && !discount.isZero;
          final netMoney = hasDiscount ? item.money - discount : item.money;

          final extra = RecordExtra();
          final ac = normalizeCurrency(asset?.currency) ?? baseCurrency;
          final sc =
              normalizeCurrency(
                item.sourceCurrency ??
                    detectExplicitPaymentCurrency(item.remark),
              ) ??
              ac;
          final Money bookedMoney;
          final Money? bookedDiscount = hasDiscount
              ? Money.minor(discount.storageMinor, sc)
              : null;
          if (sc != baseCurrency || ac != baseCurrency) {
            final assetNetMinor = sc == ac
                ? netMoney.storageMinor
                : (netMoney.storageMinor == BigInt.zero
                      ? BigInt.zero
                      : rates.convertStrict(netMoney.storageMinor, sc, ac));
            if (assetNetMinor > maxKeypadAmountMinor) {
              throw Failure(FailureCode.validation, '第 ${i + 1} 条记录折算后金额超出上限');
            }
            extra.currency = billSnapshot(
              source: sc,
              sourceMinor: item.money.storageMinor,
              account: ac,
              assetMinor: assetNetMinor,
              discountMinor: hasDiscount ? discount.storageMinor : null,
              rates: rates,
              strict: true,
            );
            bookedMoney = Money.minor(assetNetMinor, ac);
          } else {
            bookedMoney = Money.minor(netMoney.storageMinor, ac);
          }

          final draft = RecordDraft(
            type: type,
            money: bookedMoney,
            bookId: book.id,
            recordTime: item.recordTimeMs,
            categoryId: cat.id,
            assetId: effectiveAssetId,
            remark: item.remark.trim(),
            discount: bookedDiscount,
            extra: extra,
          );

          final innerCmdId =
              'ocr-rec:${sha256.convert(utf8.encode('$commandId:$i')).toString()}';
          final recId = await _ledger.saveRecord(
            commandId: innerCmdId,
            draft: draft,
          );
          createdIds.add(recId);
        }

        return jsonEncode(createdIds);
      },
      (jsonList) => [for (final id in jsonDecode(jsonList) as List) '$id'],
    );
  }

  Future<AccountBook> _resolveBook(int? preferredBookId) async {
    if (preferredBookId != null) {
      final found = await (db.select(
        db.accountBooks,
      )..where((t) => t.id.equals(preferredBookId))).getSingleOrNull();
      if (found != null) return found;
    }
    final pref = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(prefKeyCurrentBookId))).getSingleOrNull();
    final currentId = int.tryParse(pref?.value ?? '') ?? 1;
    final current = await (db.select(
      db.accountBooks,
    )..where((t) => t.id.equals(currentId))).getSingleOrNull();
    if (current != null) return current;

    final first =
        await (db.select(db.accountBooks)
              ..orderBy([(t) => OrderingTerm.asc(t.id)])
              ..limit(1))
            .getSingleOrNull();
    if (first == null) {
      throw const Failure(FailureCode.validation, '当前尚无可用账本');
    }
    return first;
  }
}
