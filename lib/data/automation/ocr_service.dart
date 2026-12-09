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
  if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
    return 'image/bmp';
  }
  if (bytes.length >= 4 &&
      ((bytes[0] == 0x49 &&
              bytes[1] == 0x49 &&
              bytes[2] == 0x2A &&
              bytes[3] == 0x00) ||
          (bytes[0] == 0x4D &&
              bytes[1] == 0x4D &&
              bytes[2] == 0x00 &&
              bytes[3] == 0x2A))) {
    return 'image/tiff';
  }
  final lower = (fileName ?? '').trim().toLowerCase();
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
  if (lower.endsWith('.webp')) return 'image/webp';
  if (lower.endsWith('.gif')) return 'image/gif';
  if (lower.endsWith('.bmp')) return 'image/bmp';
  if (lower.endsWith('.tif') || lower.endsWith('.tiff')) return 'image/tiff';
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

/// Maximum encoded upload size (`12 MB`) accepted after raster preparation so
/// Base64/multipart serialization never triggers mobile OOM spikes (`>200 MB`).
const int maxVisionUploadImageBytes = 12 * 1024 * 1024;

/// Downscales oversized screenshots (`> maxDimension` or `> byteThreshold`) while
/// preserving readable width on ultra-long scroll captures, and transcodes
/// `HEIC` / `HEIF` / `AVIF` / `BMP` / `TIFF` inputs to `image/png` when supported
/// by the platform codec (`F-15`).
Future<({Uint8List bytes, String mime})> prepareAiVisionImagePayload(
  Uint8List imageBytes, {
  String? fileName,
  int maxDimension = 1920,
  int byteThreshold = 1536 * 1024,
}) async {
  final mime = detectImageMimeType(imageBytes, fileName: fileName);
  final needsFormatTranscode =
      mime == 'image/heic' ||
      mime == 'image/heif' ||
      mime == 'image/avif' ||
      mime == 'image/bmp' ||
      mime == 'image/tiff';
  final dims = _probeRasterDimensions(imageBytes, mime);
  final targetDims = dims == null
      ? (null, null)
      : computeVisionTargetDimensions(
          dims.$1,
          dims.$2,
          maxDimension: maxDimension,
        );
  final exceedsDims = targetDims.$1 != null || targetDims.$2 != null;
  if (!needsFormatTranscode &&
      !exceedsDims &&
      imageBytes.length <= byteThreshold) {
    return (bytes: imageBytes, mime: mime);
  }

  try {
    int? targetWidth = targetDims.$1;
    int? targetHeight = targetDims.$2;
    if (targetWidth == null &&
        targetHeight == null &&
        imageBytes.length > byteThreshold) {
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

/// Pluggable OCR provider contract (`docs/modules/auto-bill-ocr.md` R3, R4, `ADR-017`).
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

/// Optional multi-protocol AI client (text parsing & image transcription).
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

extension AiBillParserClientConnectionExtension on AiBillParserClient {
  /// Probes endpoint reachability, authentication, and model availability.
  Future<String> testConnection(AiBillParserConfig config) async {
    final self = this;
    if (self is OpenAiCompatibleBillParserClient) {
      return self.testConnection(config);
    }
    final validated = config.copyWith(enabled: true).validated();
    final sw = Stopwatch()..start();
    await parseText(
      '午饭 15 元',
      config: validated,
      nowMs: DateTime.now().millisecondsSinceEpoch,
    );
    sw.stop();
    return '连接正常（${validated.protocol.label} · ${validated.model} · ${sw.elapsedMilliseconds}ms）';
  }
}

Uint8List _encodeMultipartFormData({
  required String boundary,
  Map<String, String> fields = const <String, String>{},
  required String fileFieldName,
  required String fileName,
  required String contentType,
  required Uint8List fileBytes,
}) {
  String esc(String s) =>
      s.replaceAll('"', '%22').replaceAll('\r', '').replaceAll('\n', '');
  final out = BytesBuilder(copy: false);
  for (final entry in fields.entries) {
    out.add(
      utf8.encode(
        '--$boundary\r\n'
        'Content-Disposition: form-data; name="${esc(entry.key)}"\r\n\r\n'
        '${entry.value}\r\n',
      ),
    );
  }
  out.add(
    utf8.encode(
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="${esc(fileFieldName)}"; filename="${esc(fileName)}"\r\n'
      'Content-Type: $contentType\r\n\r\n',
    ),
  );
  out.add(fileBytes);
  out.add(utf8.encode('\r\n--$boundary--\r\n'));
  return out.takeBytes();
}

void _applyCustomHeaders(HttpHeaders headers, Map<String, String> custom) {
  final normalized = normalizeHttpCustomHeaders(custom);
  for (final entry in normalized.entries) {
    headers.set(entry.key, entry.value);
  }
}

final Uint8List _probeOnePixelPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg==',
);

/// `dart:io` `HttpClient` implementation supporting all 4 LLM protocols
/// (`openaiCompatible`, `anthropicMessages`, `geminiGenerateContent`, `ollamaChat`).
/// Zero third-party packages; only used when the user explicitly enables it (`P-03`).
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
    final msgs = buildAiBillParserMessages(
      text,
      nowMs: nowMs,
      categoryNames: categoryNames,
      assetNames: assetNames,
      customPrompt: config.customPrompt,
    );
    final systemPrompt = msgs
        .where((m) => m['role'] == 'system')
        .map((m) => m['content'] ?? '')
        .join('\n')
        .trim();
    final userPrompt = msgs
        .where((m) => m['role'] != 'system')
        .map((m) => m['content'] ?? '')
        .join('\n')
        .trim();
    final content = await _dispatchChat(
      config,
      systemPrompt: systemPrompt,
      userText: userPrompt,
    );
    return parseAiBillJsonResponse(
      content,
      nowMs: nowMs,
      sourceInputText: text,
    );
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
    if (prepared.bytes.length > maxVisionUploadImageBytes) {
      throw const Failure(FailureCode.validation, '图片体积过大，请裁剪后重试');
    }
    final text = await _dispatchChat(
      config,
      userText: '请逐行原样输出这张账单图片中的全部文字，不要解释、不要总结。',
      imageBytes: prepared.bytes,
      imageMime: prepared.mime,
    );
    if (text.trim().isEmpty) {
      throw const Failure(FailureCode.validation, 'AI 未识别到图片文字');
    }
    return text.trim();
  }

  /// Validates endpoint reachability, authentication, and model availability.
  Future<String> testConnection(AiBillParserConfig config) async {
    final probeConfig = config.copyWith(enabled: true).validated();
    final sw = Stopwatch()..start();
    final reply = await _dispatchChat(
      probeConfig,
      userText: '请仅回复 OK',
      maxTokens: 256,
    );
    sw.stop();
    if (reply.trim().isEmpty) {
      throw const Failure(FailureCode.validation, 'AI 接口返回了空响应');
    }
    return '连接正常（${probeConfig.protocol.label} · ${probeConfig.model} · ${sw.elapsedMilliseconds}ms）';
  }

  Future<String> _dispatchChat(
    AiBillParserConfig config, {
    String systemPrompt = '',
    required String userText,
    Uint8List? imageBytes,
    String? imageMime,
    int maxTokens = 1024,
  }) async {
    if (!config.isConfigured) {
      throw const Failure(
        FailureCode.unsupportedCapability,
        'AI 识账未配置：请先填写接口地址与模型名称并启用',
      );
    }
    final uri = config.resolveEndpointUri();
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

      switch (config.protocol) {
        case AiApiProtocol.openaiCompatible:
          if (token.isNotEmpty) {
            request.headers.set(
              HttpHeaders.authorizationHeader,
              'Bearer $token',
            );
          }
        case AiApiProtocol.anthropicMessages:
          if (token.isNotEmpty) {
            request.headers.set('x-api-key', token);
          }
          request.headers.set('anthropic-version', '2023-06-01');
        case AiApiProtocol.geminiGenerateContent:
          if (token.isNotEmpty) {
            request.headers.set('x-goog-api-key', token);
          }
        case AiApiProtocol.ollamaChat:
          if (token.isNotEmpty) {
            request.headers.set(
              HttpHeaders.authorizationHeader,
              'Bearer $token',
            );
          }
      }
      _applyCustomHeaders(request.headers, config.customHeaders);

      final requestPayload = _buildProtocolPayload(
        config,
        systemPrompt: systemPrompt,
        userText: userText,
        imageBytes: imageBytes,
        imageMime: imageMime,
        maxTokens: maxTokens,
      );
      request.add(JsonUtf8Encoder().convert(requestPayload));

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
      throwIfHttpApiBusinessError(decoded, serviceLabel: 'AI 接口');
      return _extractProtocolReply(config.protocol, decoded);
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

  static bool _isOpenAiReasoningModel(String model) {
    final lower = model.trim().toLowerCase();
    final base = lower.contains('/') ? lower.split('/').last : lower;
    return base.startsWith('o1') ||
        base.startsWith('o3') ||
        base.startsWith('o4') ||
        base.startsWith('gpt-5') ||
        base.startsWith('codex-mini') ||
        base.contains('qwq') ||
        base.contains('deepseek-reasoner') ||
        base.contains('deepseek-r1');
  }

  Map<String, Object?> _buildProtocolPayload(
    AiBillParserConfig config, {
    required String systemPrompt,
    required String userText,
    required Uint8List? imageBytes,
    required String? imageMime,
    required int maxTokens,
  }) {
    final model = config.model.trim();
    final hasImage = imageBytes != null && imageMime != null;
    switch (config.protocol) {
      case AiApiProtocol.openaiCompatible:
        final isReasoning = _isOpenAiReasoningModel(model);
        final messages = <Map<String, Object>>[
          if (systemPrompt.isNotEmpty)
            {'role': 'system', 'content': systemPrompt},
          if (hasImage)
            {
              'role': 'user',
              'content': [
                {'type': 'text', 'text': userText},
                {
                  'type': 'image_url',
                  'image_url': {
                    'url': 'data:$imageMime;base64,${base64Encode(imageBytes)}',
                  },
                },
              ],
            }
          else
            {'role': 'user', 'content': userText},
        ];
        return {
          'model': model,
          'messages': messages,
          if (!isReasoning) 'temperature': 0,
          if (isReasoning)
            'max_completion_tokens': maxTokens < 1024 ? 1024 : maxTokens
          else
            'max_tokens': maxTokens,
          'stream': false,
        };

      case AiApiProtocol.anthropicMessages:
        final userContent = hasImage
            ? <Map<String, Object>>[
                {
                  'type': 'image',
                  'source': {
                    'type': 'base64',
                    'media_type': imageMime,
                    'data': base64Encode(imageBytes),
                  },
                },
                {'type': 'text', 'text': userText},
              ]
            : userText;
        return {
          'model': model,
          'max_tokens': maxTokens,
          'temperature': 0,
          if (systemPrompt.isNotEmpty) 'system': systemPrompt,
          'messages': [
            {'role': 'user', 'content': userContent},
          ],
        };

      case AiApiProtocol.geminiGenerateContent:
        final parts = <Map<String, Object>>[
          {'text': userText},
          if (hasImage)
            {
              'inline_data': {
                'mime_type': imageMime,
                'data': base64Encode(imageBytes),
              },
            },
        ];
        final geminiMaxTokens = maxTokens < 512 ? 512 : maxTokens;
        return {
          if (systemPrompt.isNotEmpty)
            'systemInstruction': {
              'parts': [
                {'text': systemPrompt},
              ],
            },
          'contents': [
            {'role': 'user', 'parts': parts},
          ],
          'generationConfig': {
            'temperature': 0,
            'maxOutputTokens': geminiMaxTokens,
          },
        };

      case AiApiProtocol.ollamaChat:
        final messages = <Map<String, Object>>[
          if (systemPrompt.isNotEmpty)
            {'role': 'system', 'content': systemPrompt},
          {
            'role': 'user',
            'content': userText,
            if (hasImage) 'images': [base64Encode(imageBytes)],
          },
        ];
        return {
          'model': model,
          'messages': messages,
          'stream': false,
          'options': {'temperature': 0, 'num_predict': maxTokens},
        };
    }
  }

  static String? _extractChatMessageContent(Object? rawContent) {
    if (rawContent is String) return rawContent;
    if (rawContent is List) {
      final texts = <String>[];
      for (final block in rawContent) {
        if (block is Map) {
          if (block['thought'] == true ||
              block['type'] == 'thinking' ||
              block['type'] == 'reasoning') {
            continue;
          }
          if (block['text'] is String) {
            texts.add(block['text'] as String);
          } else if (block['content'] is String) {
            texts.add(block['content'] as String);
          }
        } else if (block is String) {
          texts.add(block);
        }
      }
      if (texts.isNotEmpty) return texts.join('\n');
    }
    return null;
  }

  String _extractProtocolReply(AiApiProtocol protocol, Object? decoded) {
    if (decoded is! Map) {
      throw const Failure(FailureCode.validation, 'AI 接口响应结构不受支持');
    }
    switch (protocol) {
      case AiApiProtocol.openaiCompatible:
        final choices = decoded['choices'];
        if (choices is List && choices.isNotEmpty && choices.first is Map) {
          final first = choices.first as Map;
          final message = first['message'];
          if (message is Map) {
            final extracted = _extractChatMessageContent(message['content']);
            if (extracted != null) return extracted;
          }
          if (first['text'] is String) return first['text'] as String;
        }
        throw const Failure(
          FailureCode.validation,
          'AI 接口响应缺少 choices[0].message.content',
        );

      case AiApiProtocol.anthropicMessages:
        final content = decoded['content'];
        if (content is List) {
          final texts = <String>[];
          for (final block in content) {
            if (block is Map) {
              if (block['type'] == 'thinking' || block['thought'] == true) {
                continue;
              }
              if (block['text'] is String) {
                texts.add(block['text'] as String);
              }
            }
          }
          if (texts.isNotEmpty) return texts.join('\n');
        }
        throw const Failure(
          FailureCode.validation,
          'Anthropic 接口响应缺少 content[].text',
        );

      case AiApiProtocol.geminiGenerateContent:
        final candidates = decoded['candidates'];
        if (candidates is List &&
            candidates.isNotEmpty &&
            candidates.first is Map) {
          final content = (candidates.first as Map)['content'];
          if (content is Map && content['parts'] is List) {
            final texts = <String>[];
            for (final part in content['parts'] as List) {
              if (part is Map) {
                if (part['thought'] == true) continue;
                if (part['text'] is String) {
                  texts.add(part['text'] as String);
                }
              }
            }
            if (texts.isNotEmpty) return texts.join('\n');
          }
        }
        throw const Failure(
          FailureCode.validation,
          'Gemini 接口响应缺少 candidates[0].content.parts',
        );

      case AiApiProtocol.ollamaChat:
        final msg = decoded['message'];
        if (msg is Map) {
          final extracted = _extractChatMessageContent(msg['content']);
          if (extracted != null) return extracted;
        }
        if (decoded['response'] is String) {
          return decoded['response'] as String;
        }
        final choices = decoded['choices'];
        if (choices is List && choices.isNotEmpty && choices.first is Map) {
          final first = choices.first as Map;
          final message = first['message'];
          if (message is Map) {
            final extracted = _extractChatMessageContent(message['content']);
            if (extracted != null) return extracted;
          }
        }
        throw const Failure(
          FailureCode.validation,
          'Ollama 接口响应缺少 message.content',
        );
    }
  }
}

typedef MultiProtocolAiBillParserClient = OpenAiCompatibleBillParserClient;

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
/// Supports both `base64Json` and `multipart/form-data`, custom headers, and `responseTextPath`.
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
    final prepared = await prepareAiVisionImagePayload(
      imageBytes,
      fileName: fileName,
    );
    if (prepared.bytes.length > maxVisionUploadImageBytes) {
      throw const Failure(FailureCode.validation, '图片体积过大，请裁剪后重试');
    }
    final (bodyText, _) = await _sendOcrHttpRequest(
      config,
      prepared.bytes,
      fileName: fileName,
      overrideMime: prepared.mime,
    );
    return extractTextFromOcrJsonResponse(
      bodyText,
      responseTextPath: config.responseTextPath,
    );
  }

  /// Sends a tiny 1x1 PNG probe to validate endpoint reachability, auth, and JSON response.
  Future<String> testEndpoint([OcrEndpointConfig? overrideConfig]) async {
    final target = (overrideConfig ?? config)
        .copyWith(mode: OcrModePreference.customHttp)
        .validated();
    final sw = Stopwatch()..start();
    final (bodyText, statusCode) = await _sendOcrHttpRequest(
      target,
      _probeOnePixelPng,
      fileName: 'probe.png',
    );
    sw.stop();
    if (bodyText.trim().isEmpty) {
      throw const Failure(FailureCode.validation, 'OCR 接口返回了空响应');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(bodyText);
    } on FormatException {
      throw const Failure(FailureCode.validation, 'OCR 接口返回的不是有效 JSON');
    }
    validateOcrProbeJsonResponse(
      decoded,
      responseTextPath: target.responseTextPath,
    );
    return '接口连通正常（HTTP $statusCode · ${sw.elapsedMilliseconds}ms）';
  }

  Future<(String, int)> _sendOcrHttpRequest(
    OcrEndpointConfig cfg,
    Uint8List imageBytes, {
    String? fileName,
    String? overrideMime,
  }) async {
    final uri = Uri.parse(cfg.endpointUrl.trim());
    final timeout = Duration(seconds: cfg.timeoutSeconds.clamp(5, 120));
    final client = _httpClientFactory()..connectionTimeout = timeout;

    try {
      final request = await client.postUrl(uri).timeout(timeout);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final token = cfg.apiKey.trim();
      if (token.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      _applyCustomHeaders(request.headers, cfg.customHeaders);

      final fieldName = cfg.effectiveFileFieldName;
      if (cfg.payloadFormat == OcrHttpPayloadFormat.multipartForm) {
        final boundary =
            '----TallyIsleOcrBoundary${DateTime.now().microsecondsSinceEpoch}';
        final resolvedName = (fileName != null && fileName.trim().isNotEmpty)
            ? fileName.trim()
            : 'bill.png';
        final mime =
            overrideMime ??
            detectImageMimeType(imageBytes, fileName: resolvedName);
        final bodyBytes = _encodeMultipartFormData(
          boundary: boundary,
          fileFieldName: fieldName,
          fileName: resolvedName,
          contentType: mime,
          fileBytes: imageBytes,
        );
        request.headers.set(
          HttpHeaders.contentTypeHeader,
          'multipart/form-data; boundary=$boundary',
        );
        request.contentLength = bodyBytes.length;
        request.add(bodyBytes);
      } else {
        request.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/json; charset=utf-8',
        );
        final b64 = base64Encode(imageBytes);
        final jsonImageKey = cfg.fileFieldName.trim().isEmpty
            ? 'image_base64'
            : fieldName;
        final payloadMap = <String, Object?>{
          jsonImageKey: b64,
          if (fileName != null && fileName.trim().isNotEmpty)
            'file_name': fileName.trim(),
        };
        request.add(JsonUtf8Encoder().convert(payloadMap));
      }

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
      return (bodyText, response.statusCode);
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

typedef HttpOcrProvider = ConfigurableHttpOcrProvider;

/// OpenAI `/v1/audio/transcriptions` compatible HTTP speech transcriber
/// (Whisper / SenseVoice / Groq / faster-whisper). Zero third-party packages (`P-03`).
final class CustomHttpSpeechTranscriber {
  CustomHttpSpeechTranscriber({HttpClient Function()? httpClientFactory})
    : _httpClientFactory = httpClientFactory ?? HttpClient.new;

  final HttpClient Function() _httpClientFactory;

  static const int _maxResponseBytes = 2 * 1024 * 1024;

  /// Uploads `16kHz 16-bit mono WAV` audio via `multipart/form-data` and returns
  /// the transcribed plain text.
  Future<String> transcribeWav(
    Uint8List wavBytes, {
    required SpeechEngineConfig config,
    String fileName = 'speech.wav',
  }) async {
    if (!config.isCustomHttpConfigured) {
      throw const Failure(
        FailureCode.unsupportedCapability,
        '自定义语音接口未配置：请先填写接口地址与模型名称',
      );
    }
    if (wavBytes.isEmpty) {
      throw const Failure(FailureCode.validation, '录音数据为空，请按住说话后重试');
    }
    final (text, _) = await _postTranscription(
      config.validated(),
      wavBytes,
      fileName: fileName,
    );
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw const Failure(FailureCode.validation, '未识别到有效语音内容，请靠近麦克风重试');
    }
    return trimmed;
  }

  /// Validates endpoint reachability and authentication using a tiny 0.2s silent WAV probe.
  Future<String> testConnection(SpeechEngineConfig config) async {
    final validated = config
        .copyWith(mode: SpeechEngineMode.customHttp)
        .validated();
    final silentWav = buildSilentMono16kWavBytes(durationMs: 200);
    final sw = Stopwatch()..start();
    await _postTranscription(validated, silentWav, fileName: 'probe.wav');
    sw.stop();
    return '语音接口连通正常（${validated.model} · ${sw.elapsedMilliseconds}ms）';
  }

  Future<(String, int)> _postTranscription(
    SpeechEngineConfig cfg,
    Uint8List wavBytes, {
    required String fileName,
  }) async {
    final uri = cfg.transcriptionsUri;
    final timeout = Duration(seconds: cfg.timeoutSeconds.clamp(5, 120));
    final client = _httpClientFactory()..connectionTimeout = timeout;

    try {
      final request = await client.postUrl(uri).timeout(timeout);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final token = cfg.apiKey.trim();
      if (token.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      _applyCustomHeaders(request.headers, cfg.customHeaders);

      final boundary =
          '----TallyIsleSpeechBoundary${DateTime.now().microsecondsSinceEpoch}';
      final fields = <String, String>{
        'model': cfg.model.trim(),
        if (cfg.language.trim().isNotEmpty) 'language': cfg.language.trim(),
        if (cfg.prompt.trim().isNotEmpty) 'prompt': cfg.prompt.trim(),
        'response_format': 'json',
      };
      final bodyBytes = _encodeMultipartFormData(
        boundary: boundary,
        fields: fields,
        fileFieldName: 'file',
        fileName: fileName,
        contentType: 'audio/wav',
        fileBytes: wavBytes,
      );
      request.headers.set(
        HttpHeaders.contentTypeHeader,
        'multipart/form-data; boundary=$boundary',
      );
      request.contentLength = bodyBytes.length;
      request.add(bodyBytes);

      final response = await request.close().timeout(timeout);
      final chunks = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(timeout)) {
        if (chunks.length + chunk.length > _maxResponseBytes) {
          throw const Failure(FailureCode.validation, '语音接口响应体积超出限制');
        }
        chunks.add(chunk);
      }

      if (response.statusCode == 401 || response.statusCode == 403) {
        throw Failure(
          FailureCode.authRequired,
          '语音接口鉴权未通过（HTTP ${response.statusCode}），请检查 API Key',
        );
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Failure(
          FailureCode.remoteUnavailable,
          '语音接口请求失败（HTTP ${response.statusCode}）',
        );
      }

      final body = utf8.decode(chunks.takeBytes(), allowMalformed: true).trim();
      if (body.isEmpty) {
        throw const Failure(FailureCode.validation, '语音接口返回了空响应');
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(body);
      } on FormatException {
        throw const Failure(FailureCode.validation, '语音接口返回的不是有效 JSON');
      }
      final text = validateSpeechJsonEnvelope(decoded);
      return (text, response.statusCode);
    } on Failure {
      rethrow;
    } on TimeoutException {
      throw const Failure(FailureCode.remoteUnavailable, '语音接口请求超时，请检查网络或服务状态');
    } on SocketException catch (e) {
      throw Failure(FailureCode.remoteUnavailable, '无法连接语音接口：${e.message}');
    } on HttpException catch (e) {
      throw Failure(FailureCode.remoteUnavailable, '语音接口通信异常：${e.message}');
    } catch (_) {
      throw const Failure(FailureCode.remoteUnavailable, '语音识别请求未完成，请检查接口配置');
    } finally {
      client.close(force: true);
    }
  }
}

/// Coordinates `OcrProvider` configuration in `ti_preference`, OCR image/text
/// parsing, rule pre-matching, and atomic batch confirmation into `LedgerService` (`docs/modules/auto-bill-ocr.md` R3, R4).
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

  Future<void> _scrubSecretWriteCommandResults() =>
      (db.update(db.writeCommands)..where(
            (t) =>
                t.resultId.like('%"apiKey"%') |
                t.resultId.like('%"customHeaders"%'),
          ))
          .write(const WriteCommandsCompanion(resultId: Value('redacted')));

  /// Validates and persists `OcrEndpointConfig` in `ti_preference` (`ADR-017`).
  /// Never writes plaintext `apiKey` or `customHeaders` into `ti_write_command`.
  Future<OcrEndpointConfig> saveConfig({
    required String commandId,
    required OcrEndpointConfig config,
  }) async {
    final validated = config.validated();
    return _command(
      commandId,
      ['ocr-save-config-v1', validated.encode()],
      () async {
        await _scrubSecretWriteCommandResults();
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
        return 'ok';
      },
      (_) => validated,
    );
  }

  /// Resets `OcrProvider` back to `'未配置'`.
  Future<void> clearConfig({required String commandId}) =>
      _command(commandId, const ['ocr-clear-config-v1'], () async {
        await _scrubSecretWriteCommandResults();
        await (db.delete(
          db.preferences,
        )..where((t) => t.key.equals(ocrProviderPreferenceKey))).go();
        return 'cleared';
      }, (_) {});

  /// Tests a custom HTTP OCR endpoint configuration without persisting it.
  Future<String> testHttpEndpoint(OcrEndpointConfig config) =>
      ConfigurableHttpOcrProvider(
        config,
        httpClientFactory: _httpClientFactory,
      ).testEndpoint(config);

  /// Watches `SpeechEngineConfig` stored in `ti_preference['speech_engine_config']`.
  Stream<SpeechEngineConfig> watchSpeechConfig() =>
      (db.select(db.preferences)
            ..where((t) => t.key.equals(prefKeySpeechEngineConfig)))
          .watchSingleOrNull()
          .map((row) => SpeechEngineConfig.parse(row?.value));

  /// Reads current `SpeechEngineConfig` once.
  Future<SpeechEngineConfig> getSpeechConfig() => guardDatabase(() async {
    final row = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(prefKeySpeechEngineConfig))).getSingleOrNull();
    return SpeechEngineConfig.parse(row?.value);
  });

  /// Validates and persists `SpeechEngineConfig` in `ti_preference` (`ADR-013`).
  /// Never writes plaintext `apiKey` or `customHeaders` into `ti_write_command`.
  Future<SpeechEngineConfig> saveSpeechConfig({
    required String commandId,
    required SpeechEngineConfig config,
  }) async {
    final validated = config.validated();
    return _command(
      commandId,
      ['speech-save-config-v1', validated.encode()],
      () async {
        await _scrubSecretWriteCommandResults();
        if (validated.isDefault) {
          await (db.delete(
            db.preferences,
          )..where((t) => t.key.equals(prefKeySpeechEngineConfig))).go();
        } else {
          await db
              .into(db.preferences)
              .insertOnConflictUpdate(
                PreferencesCompanion.insert(
                  key: prefKeySpeechEngineConfig,
                  value: validated.encode(),
                ),
              );
        }
        return 'ok';
      },
      (_) => validated,
    );
  }

  /// Resets `SpeechEngineConfig` back to `SpeechEngineMode.nativeOffline`.
  Future<void> clearSpeechConfig({required String commandId}) =>
      _command(commandId, const ['speech-clear-config-v1'], () async {
        await _scrubSecretWriteCommandResults();
        await (db.delete(
          db.preferences,
        )..where((t) => t.key.equals(prefKeySpeechEngineConfig))).go();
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
                  sourceCurrency:
                      aiBills[i].explicitCurrency ??
                      detectExplicitPaymentCurrency(aiBills[i].rawText),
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
