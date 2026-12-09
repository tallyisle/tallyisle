import 'dart:convert';
import 'dart:typed_data';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../model/codes.dart';
import 'auto_map_rules.dart' show detectExplicitPaymentCurrency;
import 'smart_bill_nlp_rules.dart'
    show
        SmartBillConfidence,
        httpHeadersEqual,
        httpHeadersHash,
        normalizeHttpCustomHeaders,
        parseNaturalLanguageBill,
        truncateRunes;

export 'smart_bill_nlp_rules.dart'
    show
        formatHttpCustomHeadersText,
        normalizeHttpCustomHeaders,
        parseHttpCustomHeadersText;

/// Preference key storing `OcrEndpointConfig` in `ti_preference` (`ADR-017`).
const String ocrProviderPreferenceKey = 'ocr_provider_config';

/// Preference key storing [SpeechEngineConfig] in `ti_preference` (`ADR-013`).
const String prefKeySpeechEngineConfig = 'speech_engine_config';

const int maxSpeechPromptLength = 200;

/// Explicit status label required by `ADR-017` when no OCR provider is configured.
const String ocrUnconfiguredStatusLabel = '未配置';
const String ocrConfiguredStatusLabel = '已配置';

/// Status label when the built-in on-device OCR engine is ready.
const String ocrNativeOfflineReadyLabel = '本机离线引擎（免费就绪）';

/// Honest desktop label when no OCR route is configured.
const String ocrDesktopUnconfiguredHint = '当前平台仅支持文本解析或配置在线接口';

/// Image OCR route preference (`ti_preference['ocr_provider_config'].mode`).
enum OcrModePreference {
  /// Built-in on-device engine (Android ML Kit / iOS Vision / HarmonyOS
  /// CoreVisionKit). Default.
  nativeOffline('native_offline', '本机离线识图'),

  /// User-configured HTTP OCR endpoint.
  customHttp('custom_http', '自定义 HTTP OCR 接口'),

  /// User-configured multimodal AI (`AiBillParserConfig.useForImages`).
  aiVision('ai_vision', '自定义 AI 大模型识图');

  const OcrModePreference(this.wireKey, this.label);

  final String wireKey;
  final String label;

  static OcrModePreference? fromWireKey(Object? raw) {
    final key = raw?.toString().trim().toLowerCase();
    for (final m in OcrModePreference.values) {
      if (m.wireKey == key) return m;
    }
    return null;
  }
}

/// Request payload encoding for [OcrModePreference.customHttp].
enum OcrHttpPayloadFormat {
  /// `application/json` body carrying Base64 image data (default).
  base64Json('base64_json', 'Base64 JSON'),

  /// `multipart/form-data` uploading binary image file bytes.
  multipartForm('multipart_form', 'Multipart 表单文件');

  const OcrHttpPayloadFormat(this.wireKey, this.label);

  final String wireKey;
  final String label;

  static OcrHttpPayloadFormat fromWireKey(Object? raw) {
    final key = raw?.toString().trim().toLowerCase();
    for (final f in OcrHttpPayloadFormat.values) {
      if (f.wireKey == key) return f;
    }
    return OcrHttpPayloadFormat.base64Json;
  }
}

final RegExp _safeFieldNamePattern = RegExp(r'^[A-Za-z0-9_.\-\[\]]{1,64}$');

/// User-configurable OCR settings (`docs/modules/auto-bill-ocr.md` R3, R4, `ADR-017`): route [mode] plus the
/// optional custom HTTP endpoint, payload format, custom headers, and JSON path.
final class OcrEndpointConfig {
  const OcrEndpointConfig({
    this.endpointUrl = '',
    this.apiKey = '',
    this.timeoutSeconds = 30,
    this.mode = OcrModePreference.nativeOffline,
    this.payloadFormat = OcrHttpPayloadFormat.base64Json,
    this.fileFieldName = '',
    this.customHeaders = const <String, String>{},
    this.responseTextPath = '',
  });

  final String endpointUrl;
  final String apiKey;
  final int timeoutSeconds;

  /// Requested route. A configured [endpointUrl] under [OcrModePreference.nativeOffline]
  /// acts as a custom HTTP override (see [effectiveMode]).
  final OcrModePreference mode;

  /// Request body format (`base64Json` default | `multipartForm`).
  final OcrHttpPayloadFormat payloadFormat;

  /// Optional custom field name for the image payload (defaults to `'image'`
  /// for JSON or `'file'` for multipart when empty).
  final String fileFieldName;

  /// Optional custom HTTP headers sent with OCR requests.
  final Map<String, String> customHeaders;

  /// Optional dot/array path extracting text from JSON responses
  /// (e.g. `data.text` or `results[].words`).
  final String responseTextPath;

  /// Resolved field name (`'image'` for JSON, `'file'` for multipart by default).
  String get effectiveFileFieldName {
    final trimmed = fileFieldName.trim();
    if (trimmed.isNotEmpty) return trimmed;
    return payloadFormat == OcrHttpPayloadFormat.multipartForm
        ? 'file'
        : 'image';
  }

  /// Resolved route: `nativeOffline` + configured endpoint → `customHttp`.
  OcrModePreference get effectiveMode =>
      mode == OcrModePreference.nativeOffline && isConfigured
      ? OcrModePreference.customHttp
      : mode;

  /// `true` when nothing differs from defaults (row can be deleted).
  bool get isDefault =>
      mode == OcrModePreference.nativeOffline &&
      endpointUrl.trim().isEmpty &&
      apiKey.trim().isEmpty &&
      payloadFormat == OcrHttpPayloadFormat.base64Json &&
      fileFieldName.trim().isEmpty &&
      customHeaders.isEmpty &&
      responseTextPath.trim().isEmpty &&
      timeoutSeconds == 30;

  /// Whether the custom HTTP endpoint is valid (alias of [isConfigured]).
  bool get hasCustomHttpEndpoint => isConfigured;

  bool get isConfigured {
    final trimmed = endpointUrl.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasAuthority || uri.host.trim().isEmpty) {
      return false;
    }
    final scheme = uri.scheme.toLowerCase();
    return scheme == 'http' || scheme == 'https';
  }

  String get statusLabel =>
      isConfigured ? ocrConfiguredStatusLabel : ocrUnconfiguredStatusLabel;

  OcrEndpointConfig validated() {
    final trimmedUrl = endpointUrl.trim();
    if (trimmedUrl.isNotEmpty && !isConfigured) {
      throw const Failure(
        FailureCode.validation,
        'OCR 接口地址须以 http:// 或 https:// 开头且包含有效域名或 IP',
      );
    }
    if (mode == OcrModePreference.customHttp && trimmedUrl.isEmpty) {
      throw const Failure(FailureCode.validation, '请填写自定义 OCR 接口地址');
    }
    final cleanField = fileFieldName.trim();
    if (cleanField.isNotEmpty && !_safeFieldNamePattern.hasMatch(cleanField)) {
      throw const Failure(FailureCode.validation, '图片字段名仅支持字母、数字、下划线或短横线');
    }
    final cleanPath = truncateRunes(responseTextPath.trim(), 120);
    final clampedTimeout = timeoutSeconds.clamp(5, 120);
    return OcrEndpointConfig(
      endpointUrl: trimmedUrl,
      apiKey: apiKey.trim(),
      timeoutSeconds: clampedTimeout,
      mode: mode,
      payloadFormat: payloadFormat,
      fileFieldName: cleanField,
      customHeaders: normalizeHttpCustomHeaders(customHeaders),
      responseTextPath: cleanPath,
    );
  }

  OcrEndpointConfig copyWith({
    String? endpointUrl,
    String? apiKey,
    int? timeoutSeconds,
    OcrModePreference? mode,
    OcrHttpPayloadFormat? payloadFormat,
    String? fileFieldName,
    Map<String, String>? customHeaders,
    String? responseTextPath,
  }) => OcrEndpointConfig(
    endpointUrl: endpointUrl ?? this.endpointUrl,
    apiKey: apiKey ?? this.apiKey,
    timeoutSeconds: timeoutSeconds ?? this.timeoutSeconds,
    mode: mode ?? this.mode,
    payloadFormat: payloadFormat ?? this.payloadFormat,
    fileFieldName: fileFieldName ?? this.fileFieldName,
    customHeaders: customHeaders != null
        ? normalizeHttpCustomHeaders(customHeaders)
        : this.customHeaders,
    responseTextPath: responseTextPath ?? this.responseTextPath,
  );

  factory OcrEndpointConfig.parse(String? jsonText) {
    if (jsonText == null || jsonText.trim().isEmpty) {
      return const OcrEndpointConfig();
    }
    try {
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map) return const OcrEndpointConfig();
      final url = (decoded['endpointUrl'] as String?)?.trim() ?? '';
      final key = (decoded['apiKey'] as String?)?.trim() ?? '';
      final rawTimeout = decoded['timeoutSeconds'];
      final timeout = rawTimeout is int ? rawTimeout.clamp(5, 120) : 30;
      final explicitMode = OcrModePreference.fromWireKey(decoded['mode']);
      final legacyHttp = OcrEndpointConfig(endpointUrl: url).isConfigured;
      final rawHeaders = decoded['customHeaders'];
      return OcrEndpointConfig(
        endpointUrl: url,
        apiKey: key,
        timeoutSeconds: timeout,
        // Legacy rows (pre-mode) with an endpoint were HTTP OCR configs.
        mode:
            explicitMode ??
            (legacyHttp
                ? OcrModePreference.customHttp
                : OcrModePreference.nativeOffline),
        payloadFormat: OcrHttpPayloadFormat.fromWireKey(
          decoded['payloadFormat'],
        ),
        fileFieldName: (decoded['fileFieldName'] as String?)?.trim() ?? '',
        customHeaders: rawHeaders is Map
            ? normalizeHttpCustomHeaders(rawHeaders)
            : const <String, String>{},
        responseTextPath: truncateRunes(
          (decoded['responseTextPath'] as String?)?.trim() ?? '',
          120,
        ),
      );
    } on FormatException {
      return const OcrEndpointConfig();
    }
  }

  String encode() {
    final normHeaders = normalizeHttpCustomHeaders(customHeaders);
    final cleanField = fileFieldName.trim();
    final cleanPath = truncateRunes(responseTextPath.trim(), 120);
    return jsonEncode({
      'mode': mode.wireKey,
      'endpointUrl': endpointUrl.trim(),
      'apiKey': apiKey.trim(),
      'timeoutSeconds': timeoutSeconds.clamp(5, 120),
      if (payloadFormat != OcrHttpPayloadFormat.base64Json)
        'payloadFormat': payloadFormat.wireKey,
      if (cleanField.isNotEmpty) 'fileFieldName': cleanField,
      if (normHeaders.isNotEmpty) 'customHeaders': normHeaders,
      if (cleanPath.isNotEmpty) 'responseTextPath': cleanPath,
    });
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is OcrEndpointConfig &&
          endpointUrl.trim() == other.endpointUrl.trim() &&
          apiKey.trim() == other.apiKey.trim() &&
          timeoutSeconds == other.timeoutSeconds &&
          mode == other.mode &&
          payloadFormat == other.payloadFormat &&
          fileFieldName.trim() == other.fileFieldName.trim() &&
          responseTextPath.trim() == other.responseTextPath.trim() &&
          httpHeadersEqual(customHeaders, other.customHeaders);

  @override
  int get hashCode => Object.hash(
    endpointUrl.trim(),
    apiKey.trim(),
    timeoutSeconds,
    mode,
    payloadFormat,
    fileFieldName.trim(),
    responseTextPath.trim(),
    httpHeadersHash(customHeaders),
  );
}

// ---------------------------------------------------------------------------
// Speech recognition engine config (`ti_preference['speech_engine_config']`)
// ---------------------------------------------------------------------------

/// Speech-to-text route preference (`ADR-013`, `P-03`).
enum SpeechEngineMode {
  /// Built-in platform on-device / system STT (Android / iOS / HarmonyOS). Default.
  nativeOffline('native_offline', '系统端侧离线'),

  /// OpenAI `/v1/audio/transcriptions` compatible HTTP STT (Whisper / SenseVoice).
  customHttp('custom_http', '自定义语音接口');

  const SpeechEngineMode(this.wireKey, this.label);

  final String wireKey;
  final String label;

  static SpeechEngineMode fromWireKey(Object? raw) {
    final key = raw?.toString().trim().toLowerCase();
    for (final m in SpeechEngineMode.values) {
      if (m.wireKey == key) return m;
    }
    return SpeechEngineMode.nativeOffline;
  }
}

/// Quick-fill preset for Whisper / SenseVoice speech endpoints (zero hardcoded keys).
final class SpeechProviderPreset {
  const SpeechProviderPreset({
    required this.id,
    required this.name,
    required this.endpointUrl,
    required this.model,
    this.requiresApiKey = true,
  });

  final String id;
  final String name;
  final String endpointUrl;
  final String model;
  final bool requiresApiKey;
}

const List<SpeechProviderPreset> speechProviderPresets = <SpeechProviderPreset>[
  SpeechProviderPreset(
    id: 'siliconflow_sensevoice',
    name: '硅基流动 SenseVoice',
    endpointUrl: 'https://api.siliconflow.cn/v1',
    model: 'FunAudioLLM/SenseVoiceSmall',
  ),
  SpeechProviderPreset(
    id: 'groq_whisper',
    name: 'Groq Whisper',
    endpointUrl: 'https://api.groq.com/openai/v1',
    model: 'whisper-large-v3-turbo',
  ),
  SpeechProviderPreset(
    id: 'openai_whisper',
    name: 'OpenAI Whisper',
    endpointUrl: 'https://api.openai.com/v1',
    model: 'whisper-1',
  ),
  SpeechProviderPreset(
    id: 'local_faster_whisper',
    name: '本地 faster-whisper',
    endpointUrl: 'http://127.0.0.1:8000/v1',
    model: 'Systran/faster-whisper-small',
    requiresApiKey: false,
  ),
];

/// Speech engine configuration persisted in `ti_preference['speech_engine_config']`.
final class SpeechEngineConfig {
  const SpeechEngineConfig({
    this.mode = SpeechEngineMode.nativeOffline,
    this.endpointUrl = '',
    this.apiKey = '',
    this.model = '',
    this.language = 'zh',
    this.prompt = '',
    this.customHeaders = const <String, String>{},
    this.timeoutSeconds = 30,
  });

  final SpeechEngineMode mode;
  final String endpointUrl;
  final String apiKey;
  final String model;
  final String language;
  final String prompt;
  final Map<String, String> customHeaders;
  final int timeoutSeconds;

  bool get hasValidEndpointUrl {
    final trimmed = endpointUrl.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasAuthority || uri.host.trim().isEmpty) {
      return false;
    }
    final scheme = uri.scheme.toLowerCase();
    return scheme == 'http' || scheme == 'https';
  }

  /// `true` when [mode] is [SpeechEngineMode.customHttp] with valid URL + model.
  bool get isCustomHttpConfigured =>
      mode == SpeechEngineMode.customHttp &&
      hasValidEndpointUrl &&
      model.trim().isNotEmpty;

  bool get isDefault =>
      mode == SpeechEngineMode.nativeOffline &&
      endpointUrl.trim().isEmpty &&
      apiKey.trim().isEmpty &&
      model.trim().isEmpty &&
      (language.trim().isEmpty || language.trim() == 'zh') &&
      prompt.trim().isEmpty &&
      customHeaders.isEmpty &&
      timeoutSeconds == 30;

  /// Resolves `<endpointUrl>/audio/transcriptions` idempotently while preserving
  /// any query parameters (e.g. `?api-version=...`) and fragments (`P1-7`).
  Uri get transcriptionsUri {
    final trimmed = endpointUrl.trim();
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null || !parsed.hasAuthority) {
      var base = trimmed;
      while (base.endsWith('/')) {
        base = base.substring(0, base.length - 1);
      }
      return Uri.parse('$base/v1/audio/transcriptions');
    }
    var basePath = parsed.path;
    while (basePath.length > 1 && basePath.endsWith('/')) {
      basePath = basePath.substring(0, basePath.length - 1);
    }
    if (basePath == '/') basePath = '';
    final lowerPath = basePath.toLowerCase();
    final String nextPath;
    if (lowerPath.endsWith('/audio/transcriptions')) {
      nextPath = basePath;
    } else if (basePath.isEmpty) {
      nextPath = '/v1/audio/transcriptions';
    } else {
      nextPath = '$basePath/audio/transcriptions';
    }
    return parsed.replace(path: nextPath);
  }

  SpeechEngineConfig validated() {
    final url = endpointUrl.trim();
    if (url.isNotEmpty && !hasValidEndpointUrl) {
      throw const Failure(
        FailureCode.validation,
        '语音接口地址须以 http:// 或 https:// 开头且包含有效域名或 IP',
      );
    }
    if (mode == SpeechEngineMode.customHttp) {
      if (url.isEmpty) {
        throw const Failure(FailureCode.validation, '请填写自定义语音接口地址');
      }
      if (model.trim().isEmpty) {
        throw const Failure(FailureCode.validation, '请填写语音识别模型名称');
      }
    }
    final cleanLang = language.trim().isEmpty
        ? 'zh'
        : truncateRunes(language.trim(), 16);
    return SpeechEngineConfig(
      mode: mode,
      endpointUrl: url,
      apiKey: apiKey.trim(),
      model: model.trim(),
      language: cleanLang,
      prompt: truncateRunes(prompt.trim(), maxSpeechPromptLength),
      customHeaders: normalizeHttpCustomHeaders(customHeaders),
      timeoutSeconds: timeoutSeconds.clamp(5, 120),
    );
  }

  factory SpeechEngineConfig.parse(String? jsonText) {
    if (jsonText == null || jsonText.trim().isEmpty) {
      return const SpeechEngineConfig();
    }
    try {
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map) return const SpeechEngineConfig();
      String str(String k) => decoded[k]?.toString().trim() ?? '';
      final rawTimeout = decoded['timeoutSeconds'];
      final rawHeaders = decoded['customHeaders'];
      final lang = str('language');
      return SpeechEngineConfig(
        mode: SpeechEngineMode.fromWireKey(decoded['mode']),
        endpointUrl: str('endpointUrl'),
        apiKey: str('apiKey'),
        model: str('model'),
        language: lang.isEmpty ? 'zh' : truncateRunes(lang, 16),
        prompt: truncateRunes(str('prompt'), maxSpeechPromptLength),
        customHeaders: rawHeaders is Map
            ? normalizeHttpCustomHeaders(rawHeaders)
            : const <String, String>{},
        timeoutSeconds: rawTimeout is int ? rawTimeout.clamp(5, 120) : 30,
      );
    } on FormatException {
      return const SpeechEngineConfig();
    }
  }

  String encode() {
    final normHeaders = normalizeHttpCustomHeaders(customHeaders);
    final normPrompt = truncateRunes(prompt.trim(), maxSpeechPromptLength);
    final cleanLang = language.trim().isEmpty
        ? 'zh'
        : truncateRunes(language.trim(), 16);
    return jsonEncode({
      'v': 1,
      'mode': mode.wireKey,
      'endpointUrl': endpointUrl.trim(),
      'apiKey': apiKey.trim(),
      'model': model.trim(),
      'language': cleanLang,
      if (normPrompt.isNotEmpty) 'prompt': normPrompt,
      if (normHeaders.isNotEmpty) 'customHeaders': normHeaders,
      'timeoutSeconds': timeoutSeconds.clamp(5, 120),
    });
  }

  SpeechEngineConfig copyWith({
    SpeechEngineMode? mode,
    String? endpointUrl,
    String? apiKey,
    String? model,
    String? language,
    String? prompt,
    Map<String, String>? customHeaders,
    int? timeoutSeconds,
  }) => SpeechEngineConfig(
    mode: mode ?? this.mode,
    endpointUrl: endpointUrl ?? this.endpointUrl,
    apiKey: apiKey ?? this.apiKey,
    model: model ?? this.model,
    language: language ?? this.language,
    prompt: prompt != null
        ? truncateRunes(prompt.trim(), maxSpeechPromptLength)
        : this.prompt,
    customHeaders: customHeaders != null
        ? normalizeHttpCustomHeaders(customHeaders)
        : this.customHeaders,
    timeoutSeconds: timeoutSeconds ?? this.timeoutSeconds,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SpeechEngineConfig &&
          mode == other.mode &&
          endpointUrl.trim() == other.endpointUrl.trim() &&
          apiKey.trim() == other.apiKey.trim() &&
          model.trim() == other.model.trim() &&
          language.trim() == other.language.trim() &&
          truncateRunes(prompt.trim(), maxSpeechPromptLength) ==
              truncateRunes(other.prompt.trim(), maxSpeechPromptLength) &&
          timeoutSeconds == other.timeoutSeconds &&
          httpHeadersEqual(customHeaders, other.customHeaders);

  @override
  int get hashCode => Object.hash(
    mode,
    endpointUrl.trim(),
    apiKey.trim(),
    model.trim(),
    language.trim(),
    truncateRunes(prompt.trim(), maxSpeechPromptLength),
    timeoutSeconds,
    httpHeadersHash(customHeaders),
  );
}

/// Wraps raw 16-bit little-endian mono PCM bytes into a standard 44-byte RIFF WAV container.
Uint8List wrapPcm16MonoAsWav(Uint8List pcmBytes, {int sampleRate = 16000}) {
  final dataLen = pcmBytes.length;
  final out = Uint8List(44 + dataLen);
  final bd = ByteData.sublistView(out);
  const riff = [0x52, 0x49, 0x46, 0x46]; // 'RIFF'
  const wave = [0x57, 0x41, 0x56, 0x45]; // 'WAVE'
  const fmt = [0x66, 0x6D, 0x74, 0x20]; // 'fmt '
  const data = [0x64, 0x61, 0x74, 0x61]; // 'data'
  out.setRange(0, 4, riff);
  bd.setUint32(4, 36 + dataLen, Endian.little);
  out.setRange(8, 12, wave);
  out.setRange(12, 16, fmt);
  bd.setUint32(16, 16, Endian.little); // PCM fmt chunk size
  bd.setUint16(20, 1, Endian.little); // AudioFormat = 1 (PCM)
  bd.setUint16(22, 1, Endian.little); // NumChannels = 1 (mono)
  bd.setUint32(24, sampleRate, Endian.little);
  bd.setUint32(28, sampleRate * 2, Endian.little); // ByteRate = sr * 1 * 2
  bd.setUint16(32, 2, Endian.little); // BlockAlign = 1 * 2
  bd.setUint16(34, 16, Endian.little); // BitsPerSample = 16
  out.setRange(36, 40, data);
  bd.setUint32(40, dataLen, Endian.little);
  if (dataLen > 0) {
    out.setRange(44, 44 + dataLen, pcmBytes);
  }
  return out;
}

/// Builds a tiny valid silent `16kHz 16-bit mono WAV` payload for connectivity probes.
Uint8List buildSilentMono16kWavBytes({int durationMs = 200}) {
  final clampedMs = durationMs.clamp(50, 2000);
  final sampleCount = (16000 * clampedMs) ~/ 1000;
  return wrapPcm16MonoAsWav(Uint8List(sampleCount * 2), sampleRate: 16000);
}

// ---------------------------------------------------------------------------
// Pure JSON path & multi-vendor OCR response extraction
// ---------------------------------------------------------------------------

/// Pure integer target-dimension calculator for OCR / AI vision upload scaling
/// (`zero double`, `P2-4`).
///
/// Preserves at least [minReadableShortEdge] pixels on stitched tall/wide bill
/// screenshots (e.g. `1080 × 12000` -> `737 × 8192` instead of `172 × 1920`),
/// while respecting [maxTextureEdge] so platform GPU/image codecs never overflow.
(int?, int?) computeVisionTargetDimensions(
  int width,
  int height, {
  int maxDimension = 1920,
  int minReadableShortEdge = 720,
  int maxTextureEdge = 8192,
}) {
  if (width <= 0 || height <= 0) return (null, null);
  if (width <= maxDimension && height <= maxDimension) return (null, null);

  final bool landscape = width >= height;
  final int longSide = landscape ? width : height;
  final int shortSide = landscape ? height : width;

  // Standard aspect ratio: scale long side to `maxDimension` when doing so keeps
  // the short side >= `minReadableShortEdge` (or >= original `shortSide`).
  final int desiredFloor = shortSide < minReadableShortEdge
      ? shortSide
      : minReadableShortEdge;
  final int scaledShortAtMaxDim = (shortSide * maxDimension) ~/ longSide;
  int targetLong;
  int targetShort;
  if (scaledShortAtMaxDim >= desiredFloor) {
    targetLong = maxDimension;
    targetShort = scaledShortAtMaxDim < 1 ? 1 : scaledShortAtMaxDim;
  } else {
    // Tall/wide stitched screenshot: keep short side at `desiredFloor` (up to
    // `min(shortSide, 1080)`), capped only by `maxTextureEdge` on the long side.
    final int idealLong = (longSide * desiredFloor) ~/ shortSide;
    if (idealLong <= maxTextureEdge) {
      targetShort = desiredFloor;
      targetLong = idealLong;
    } else {
      targetLong = maxTextureEdge;
      final int cappedShort = (shortSide * maxTextureEdge) ~/ longSide;
      targetShort = cappedShort < 1 ? 1 : cappedShort;
    }
  }

  return landscape ? (targetLong, targetShort) : (targetShort, targetLong);
}

final RegExp _multiBracketSegmentPattern = RegExp(
  r'^([^\[\]]*)((?:\[\d*\])*)$',
);
final RegExp _singleBracketTokenPattern = RegExp(r'\[(\d*)\]');

final class _ParsedPathSegment {
  const _ParsedPathSegment(this.key, this.brackets);
  final String key;

  /// `null` means `[]` (all elements); non-null `>= 0` means `[idx]`.
  final List<int?> brackets;
}

List<_ParsedPathSegment>? _parseJsonPathSegments(String cleanPath) {
  final rawSegments = cleanPath
      .split('.')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList(growable: false);
  if (rawSegments.isEmpty) return null;
  final out = <_ParsedPathSegment>[];
  for (final seg in rawSegments) {
    final m = _multiBracketSegmentPattern.firstMatch(seg);
    if (m == null) return null;
    final key = m.group(1) ?? '';
    final bracketChain = m.group(2) ?? '';
    if (key.isEmpty && bracketChain.isEmpty) return null;
    final brackets = <int?>[];
    for (final bm in _singleBracketTokenPattern.allMatches(bracketChain)) {
      final rawIdx = bm.group(1) ?? '';
      if (rawIdx.isEmpty) {
        brackets.add(null);
      } else {
        final parsed = int.tryParse(rawIdx);
        if (parsed == null || parsed < 0) return null;
        brackets.add(parsed);
      }
    }
    out.add(_ParsedPathSegment(key, brackets));
  }
  return out;
}

/// Pure Dart JSON dot & multi-dimensional array path extractor supporting
/// expressions such as `data.text`, `results[].words`, `result[0][1]`,
/// `result[][1][0]`, or `Response.TextDetections[].DetectedText` (`P2-4`).
///
/// Strictly ignores `num` / `bool` leaves so bounding-box coordinates and
/// float confidence scores never pollute extracted bill text.
String extractTextByJsonPath(Object? root, String path) {
  final cleanPath = path.trim();
  if (root == null || cleanPath.isEmpty) return '';

  final segments = _parseJsonPathSegments(cleanPath);
  if (segments == null || segments.isEmpty) return '';

  final collected = <String>[];

  void collectLeaf(Object? leaf) {
    if (leaf == null) return;
    if (leaf is String) {
      final s = leaf.trim();
      if (s.isNotEmpty) collected.add(s);
      return;
    }
    // Never collect `num` or `bool`: OCR bounding boxes `[[12,34],...]` and
    // confidence scores `0.99` must never be turned into synthetic amount lines.
    if (leaf is List) {
      for (final item in leaf) {
        collectLeaf(item);
      }
      return;
    }
    if (leaf is Map) {
      final direct =
          leaf['text'] ??
          leaf['words'] ??
          leaf['DetectedText'] ??
          leaf['content'] ??
          leaf['line'];
      if (direct != null) {
        collectLeaf(direct);
      }
    }
  }

  late void Function(
    Object? target,
    List<int?> brackets,
    int bracketIdx,
    int nextSegIndex,
  )
  walkBrackets;

  void walk(Object? current, int segIndex) {
    if (current == null) return;
    if (segIndex >= segments.length) {
      collectLeaf(current);
      return;
    }
    final seg = segments[segIndex];
    Object? target = current;
    if (seg.key.isNotEmpty) {
      if (target is Map) {
        target = target[seg.key];
      } else if (target is List) {
        for (final el in target) {
          walk(el, segIndex);
        }
        return;
      } else {
        return;
      }
    }
    if (target == null) return;
    walkBrackets(target, seg.brackets, 0, segIndex + 1);
  }

  walkBrackets =
      (Object? target, List<int?> brackets, int bracketIdx, int nextSegIndex) {
        if (target == null) return;
        if (bracketIdx >= brackets.length) {
          walk(target, nextSegIndex);
          return;
        }
        if (target is! List) return;
        final idx = brackets[bracketIdx];
        if (idx == null) {
          for (final el in target) {
            walkBrackets(el, brackets, bracketIdx + 1, nextSegIndex);
          }
        } else if (idx >= 0 && idx < target.length) {
          walkBrackets(target[idx], brackets, bracketIdx + 1, nextSegIndex);
        }
      };

  walk(root, 0);
  return collected.join('\n').trim();
}

bool _isAuthBusinessErrorCode(Object? rawCode, String msgLower) {
  final codeStr = rawCode?.toString().trim().toLowerCase() ?? '';
  if (const {
    '401',
    '403',
    '100',
    '110',
    '111',
    '3302',
    'invalid_api_key',
    'unauthorized',
    'forbidden',
    'authentication_error',
    'permission_denied',
  }.contains(codeStr)) {
    return true;
  }
  return msgLower.contains('api key') ||
      msgLower.contains('apikey') ||
      msgLower.contains('access token') ||
      msgLower.contains('unauthorized') ||
      msgLower.contains('unauthenticated') ||
      msgLower.contains('鉴权') ||
      msgLower.contains('密钥');
}

/// Throws [Failure] when an HTTP 200 JSON payload actually encodes a vendor
/// business/auth error (e.g. Baidu `{"error_code":110,"error_msg":"..."}`,
/// Tencent `{"Response":{"Error":...}}`, OpenAI `{"error":{...}}`, or generic
/// `{"code":401,"msg":"invalid api key"}`) (`P1-7`).
void throwIfHttpApiBusinessError(
  Object? decoded, {
  required String serviceLabel,
}) {
  if (decoded is! Map) return;

  void failWith(Object? rawCode, Object? rawMsg) {
    final msg = (rawMsg?.toString().trim() ?? '');
    final msgLower = msg.toLowerCase();
    final isAuth = _isAuthBusinessErrorCode(rawCode, msgLower);
    final detail = msg.isNotEmpty
        ? msg
        : (rawCode != null ? '错误码 $rawCode' : '接口返回业务错误');
    throw Failure(
      isAuth ? FailureCode.authRequired : FailureCode.validation,
      '$serviceLabel返回错误：$detail',
    );
  }

  final errObj = decoded['error'];
  if (errObj is Map) {
    failWith(
      errObj['code'] ?? errObj['type'] ?? errObj['status'],
      errObj['message'] ?? errObj['msg'] ?? errObj['detail'],
    );
  } else if (errObj is String && errObj.trim().isNotEmpty) {
    failWith(decoded['code'] ?? decoded['status'], errObj);
  } else if (errObj == true) {
    failWith(
      decoded['code'],
      decoded['message'] ?? decoded['msg'] ?? decoded['reason'],
    );
  }

  final resp = decoded['Response'];
  if (resp is Map && resp['Error'] is Map) {
    final tErr = resp['Error'] as Map;
    failWith(tErr['Code'], tErr['Message']);
  }

  for (final errCodeKey in const ['error_code', 'errcode', 'err_no', 'errno']) {
    final raw = decoded[errCodeKey];
    if (raw == null) continue;
    final asInt = raw is int ? raw : int.tryParse(raw.toString().trim());
    if ((asInt != null && asInt != 0) ||
        (asInt == null &&
            raw.toString().trim().isNotEmpty &&
            raw.toString().trim() != '0')) {
      failWith(
        raw,
        decoded['error_msg'] ??
            decoded['errmsg'] ??
            decoded['err_msg'] ??
            decoded['message'] ??
            decoded['msg'],
      );
    }
  }

  if (decoded['success'] == false || decoded['ok'] == false) {
    failWith(
      decoded['code'] ?? decoded['status'],
      decoded['message'] ?? decoded['msg'] ?? decoded['error_msg'],
    );
  }

  final rawCode = decoded['code'] ?? decoded['status_code'] ?? decoded['ret'];
  if (rawCode != null) {
    final codeInt = rawCode is int
        ? rawCode
        : int.tryParse(rawCode.toString().trim());
    // `0`, `200`, and Umi-OCR `100`/`101` are success codes; `< 0` or `>= 400`
    // (or non-zero accompanied by explicit error message) are business failures.
    if (codeInt != null) {
      if (codeInt < 0 || codeInt >= 400) {
        failWith(
          codeInt,
          decoded['message'] ??
              decoded['msg'] ??
              decoded['detail'] ??
              decoded['error_msg'],
        );
      } else if (codeInt != 0 &&
          codeInt != 200 &&
          codeInt != 100 &&
          codeInt != 101 &&
          (decoded['error_msg'] != null ||
              decoded['err_msg'] != null ||
              decoded['errmsg'] != null)) {
        failWith(
          codeInt,
          decoded['error_msg'] ?? decoded['err_msg'] ?? decoded['errmsg'],
        );
      }
    }
  }
}

bool _jsonPathContainerExists(Object? root, String cleanPath) {
  final segments = _parseJsonPathSegments(cleanPath);
  if (segments == null || segments.isEmpty || root == null) return false;
  final first = segments.first;
  if (first.key.isEmpty) return root is List;
  return root is Map && root.containsKey(first.key);
}

/// Validates an HTTP OCR `testEndpoint` probe JSON response (`1x1` blank PNG):
/// 1. Rejects HTTP 200 business/auth error envelopes (`throwIfHttpApiBusinessError`);
/// 2. Requires either the user's [responseTextPath] container or a recognized
///    OCR schema field (`text`, `words_result`, `results`, `result`, `data`,
///    `lines`, `TextDetections`, `Response.TextDetections`, `choices`), so
///    arbitrary unrelated JSON endpoints (`{}` or `httpbin.org/json`) never
///    report false-positive connectivity (`P1-7`).
void validateOcrProbeJsonResponse(
  Object? decoded, {
  String responseTextPath = '',
}) {
  throwIfHttpApiBusinessError(decoded, serviceLabel: 'OCR 接口');
  if (decoded is! Map && decoded is! List) {
    throw const Failure(FailureCode.validation, 'OCR 接口响应格式不受支持');
  }
  final customPath = responseTextPath.trim();
  if (customPath.isNotEmpty) {
    if (!_jsonPathContainerExists(decoded, customPath)) {
      throw Failure(FailureCode.validation, 'OCR 接口响应未包含指定路径字段「$customPath」');
    }
    return;
  }
  if (decoded is List) return;
  final map = decoded as Map;
  const knownKeys = <String>[
    'text',
    'words_result',
    'results',
    'result',
    'data',
    'lines',
    'TextDetections',
    'choices',
    'blocks',
    'pages',
    'items',
    'content',
    'ocr_lines',
  ];
  for (final k in knownKeys) {
    if (map.containsKey(k)) return;
  }
  final resp = map['Response'];
  if (resp is Map &&
      (resp.containsKey('TextDetections') || resp.containsKey('Detections'))) {
    return;
  }
  throw const Failure(
    FailureCode.validation,
    'OCR 接口虽返回 JSON，但未包含已知识别结果字段（请检查接口地址或配置响应文本路径）',
  );
}

/// Validates a Custom Speech `/audio/transcriptions` JSON payload and returns
/// the extracted transcript text (`P1-7`).
String validateSpeechJsonEnvelope(Object? decoded) {
  throwIfHttpApiBusinessError(decoded, serviceLabel: '语音接口');
  if (decoded is! Map) {
    throw const Failure(FailureCode.validation, '语音接口响应格式不受支持');
  }
  if (decoded.containsKey('text') ||
      decoded.containsKey('result') ||
      decoded.containsKey('transcript') ||
      decoded.containsKey('results')) {
    return (decoded['text'] ??
                decoded['result'] ??
                decoded['transcript'] ??
                decoded['results'])
            ?.toString() ??
        '';
  }
  final data = decoded['data'];
  if (data is Map &&
      (data.containsKey('text') ||
          data.containsKey('result') ||
          data.containsKey('transcript'))) {
    return (data['text'] ?? data['result'] ?? data['transcript'])?.toString() ??
        '';
  }
  throw const Failure(
    FailureCode.validation,
    '语音接口响应缺少识别文本字段（text / result），请检查接口地址与鉴权配置',
  );
}

/// Extracts recognized plain text from common HTTP OCR JSON payloads (`docs/modules/auto-bill-ocr.md` R3, R4),
/// or via user-configured [responseTextPath] when non-empty.
String extractTextFromOcrJsonResponse(
  String responseBody, {
  String responseTextPath = '',
}) {
  final trimmed = responseBody.trim();
  if (trimmed.isEmpty) {
    throw const Failure(FailureCode.validation, 'OCR 接口返回了空响应');
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(trimmed);
  } on FormatException {
    throw const Failure(FailureCode.validation, 'OCR 接口返回的不是有效 JSON');
  }
  throwIfHttpApiBusinessError(decoded, serviceLabel: 'OCR 接口');

  final customPath = responseTextPath.trim();
  if (customPath.isNotEmpty) {
    final byPath = extractTextByJsonPath(decoded, customPath);
    if (byPath.isEmpty) {
      throw const Failure(FailureCode.validation, '按指定响应路径未提取到可识别文本');
    }
    return byPath;
  }

  if (decoded is! Map && decoded is! List) {
    throw const Failure(FailureCode.validation, 'OCR 接口响应格式不受支持');
  }

  final lines = <String>[];
  void collect(Object? node) {
    if (node == null) return;
    if (node is String) {
      final s = node.trim();
      if (s.isNotEmpty) lines.add(s);
      return;
    }
    if (node is List) {
      for (final item in node) {
        if (item is String) {
          collect(item);
        } else if (item is Map) {
          collect(
            item['text'] ??
                item['words'] ??
                item['DetectedText'] ??
                item['content'],
          );
        } else if (item is List) {
          // PaddleOCR nested tuple shape: [[box, ["瑞幸咖啡", 0.99]], ...]
          if (item.length >= 2 &&
              item[1] is List &&
              (item[1] as List).isNotEmpty &&
              (item[1] as List).first is String) {
            collect((item[1] as List).first);
          } else {
            collect(item);
          }
        }
      }
      return;
    }
    if (node is Map) {
      if (node['text'] is String) {
        collect(node['text']);
        return;
      }
      if (node['lines'] != null) {
        collect(node['lines']);
        return;
      }
      // Baidu OCR: {"words_result": [{"words": "..."}]}
      if (node['words_result'] != null) {
        collect(node['words_result']);
        return;
      }
      // Tencent Cloud OCR: {"TextDetections": [{"DetectedText": "..."}]}
      // or {"Response": {"TextDetections": [{"DetectedText": "..."}]}}
      if (node['TextDetections'] != null) {
        collect(node['TextDetections']);
        return;
      }
      if (node['Response'] is Map) {
        collect(node['Response']);
        return;
      }
      if (node['results'] != null) {
        collect(node['results']);
        return;
      }
      if (node['result'] is String ||
          node['result'] is List ||
          node['result'] is Map) {
        collect(node['result']);
        return;
      }
      // PaddleOCR / Umi-OCR: {"data": [{"text": "..."}]} or {"data": "..."}
      if (node['data'] != null) {
        collect(node['data']);
        return;
      }
      final choices = node['choices'];
      if (choices is List && choices.isNotEmpty) {
        final first = choices.first;
        if (first is Map) {
          final msg = first['message'];
          if (msg is Map && msg['content'] is String) {
            collect(msg['content']);
            return;
          }
          if (first['text'] is String) {
            collect(first['text']);
            return;
          }
        }
      }
    }
  }

  collect(decoded);
  final joined = lines.join('\n').trim();
  if (joined.isEmpty) {
    throw const Failure(FailureCode.validation, 'OCR 接口响应未包含可识别文本');
  }
  return joined;
}

/// Candidate bill parsed from OCR text (WeChat/Alipay ledger screenshot or receipt).
final class OcrBillCandidate {
  const OcrBillCandidate({
    required this.index,
    required this.type,
    required this.money,
    this.discount,
    required this.recordTimeMs,
    required this.merchant,
    required this.remark,
    this.categoryHint,
    this.accountHint,
    this.categoryId,
    this.assetId,
    this.sourceCurrency,
    this.selected = true,
  });

  final int index;
  final int type;
  final Money money;
  final Money? discount;
  final int recordTimeMs;
  final String merchant;
  final String remark;
  final String? categoryHint;
  final String? accountHint;
  final int? categoryId;
  final int? assetId;
  final String? sourceCurrency;
  final bool selected;

  OcrBillCandidate copyWith({
    int? type,
    Money? money,
    Money? discount,
    int? recordTimeMs,
    String? merchant,
    String? remark,
    String? categoryHint,
    String? accountHint,
    int? categoryId,
    int? assetId,
    String? sourceCurrency,
    bool? selected,
  }) => OcrBillCandidate(
    index: index,
    type: type ?? this.type,
    money: money ?? this.money,
    discount: discount ?? this.discount,
    recordTimeMs: recordTimeMs ?? this.recordTimeMs,
    merchant: merchant ?? this.merchant,
    remark: remark ?? this.remark,
    categoryHint: categoryHint ?? this.categoryHint,
    accountHint: accountHint ?? this.accountHint,
    categoryId: categoryId ?? this.categoryId,
    assetId: assetId ?? this.assetId,
    sourceCurrency: sourceCurrency ?? this.sourceCurrency,
    selected: selected ?? this.selected,
  );
}

/// Parses OCR-extracted or pasted WeChat/Alipay bill list or single receipt text
/// into reviewable [OcrBillCandidate] items (`docs/modules/auto-bill-ocr.md` R4).
///
/// Uses `DecimalValue` / `Money` (`BigInt` minor units) exclusively — zero `double`.
List<OcrBillCandidate> parseOcrBillCandidates(
  String rawText, {
  required int defaultYear,
  required int fallbackTimeMs,
}) {
  final normalized = rawText.replaceAll('\r\n', '\n').trim();
  if (normalized.isEmpty) return const [];

  final rawLines = normalized
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList(growable: false);
  if (rawLines.isEmpty) return const [];

  // WeChat / Alipay / UnionPay single bill-detail page.
  final detail = _parseBillDetailCandidate(
    rawLines,
    fullText: normalized,
    defaultYear: defaultYear,
    fallbackTimeMs: fallbackTimeMs,
  );
  if (detail != null) return [detail];

  final ledgerItems = _parseLedgerListCandidates(
    rawLines,
    defaultYear: defaultYear,
    fallbackTimeMs: fallbackTimeMs,
  );
  if (ledgerItems.isNotEmpty) {
    return ledgerItems;
  }

  final receipt = _parseSingleReceiptCandidate(
    rawLines,
    fullText: normalized,
    defaultYear: defaultYear,
    fallbackTimeMs: fallbackTimeMs,
  );
  if (receipt != null) return [receipt];

  // Colloquial multi-line notes, e.g. "早饭 8.5\n午饭外卖 25\n打车 32".
  return _parseColloquialLines(rawLines, fallbackTimeMs: fallbackTimeMs);
}

final RegExp _detailMarker = RegExp(
  r'^(?:支付时间|交易时间|创建时间|付款时间|支付方式|付款方式|当前状态|交易状态|商品说明|商品|收单机构|交易单号|订单号|商户单号)',
);

final RegExp _detailHeadlineAmountLine = RegExp(
  r'^(?:([+-])\s*(?:HK\$|US\$|[¥￥$€£]|(?:USD|HKD|EUR|GBP|JPY|CNY|RMB)\s*)?|(?:HK\$|US\$|[¥￥$€£]|(?:USD|HKD|EUR|GBP|JPY)\s+)\s*([+-])?)\s*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])$',
  caseSensitive: false,
);

OcrBillCandidate? _parseBillDetailCandidate(
  List<String> lines, {
  required String fullText,
  required int defaultYear,
  required int fallbackTimeMs,
}) {
  final markerCount = lines.where((l) => _detailMarker.hasMatch(l)).length;
  if (markerCount < 2) return null;
  final amountLines = <int>[];
  for (var i = 0; i < lines.length; i++) {
    if (_detailHeadlineAmountLine.hasMatch(lines[i])) amountLines.add(i);
  }
  if (amountLines.length != 1) return null;
  final idx = amountLines.single;
  final m = _detailHeadlineAmountLine.firstMatch(lines[idx])!;
  final sign = m.group(1) ?? m.group(2);
  final money = _parsePositiveMoney(m.group(3)!);
  if (money == null) return null;

  final wrappedValueLineIndices = <int>{};
  String? valueOf(RegExp key) {
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final km = key.firstMatch(line);
      if (km != null) {
        final inlineVal = line
            .substring(km.end)
            .replaceFirst(RegExp(r'^[：:\s]+'), '')
            .trim();
        if (inlineVal.isNotEmpty) return inlineVal;
        if (i + 1 < lines.length) {
          final nextLine = lines[i + 1].trim();
          if (nextLine.isNotEmpty &&
              !_detailMarker.hasMatch(nextLine) &&
              !_detailHeadlineAmountLine.hasMatch(nextLine) &&
              !_isLedgerNoiseLine(nextLine)) {
            wrappedValueLineIndices.add(i + 1);
            if (i + 2 < lines.length &&
                RegExp(
                  r'^\d{1,2}:\d{2}(?::\d{2})?$',
                ).hasMatch(lines[i + 2].trim())) {
              wrappedValueLineIndices.add(i + 2);
              return '$nextLine ${lines[i + 2].trim()}';
            }
            return nextLine;
          }
        }
      }
    }
    return null;
  }

  final goods = valueOf(RegExp(r'^(?:商品说明|商品)'));
  final timeText = valueOf(RegExp(r'^(?:支付时间|交易时间|创建时间|付款时间)'));
  final account = valueOf(RegExp(r'^(?:支付方式|付款方式)'));

  var merchant = '账单识别';
  for (var i = idx - 1; i >= 0; i--) {
    if (wrappedValueLineIndices.contains(i)) continue;
    final line = lines[i];
    if (_isLedgerNoiseLine(line) || _detailMarker.hasMatch(line)) continue;
    if (RegExp(r'^(?:账单详情|交易详情|全部账单)$').hasMatch(line)) continue;
    merchant = line.length <= 32 ? line : line.substring(0, 32);
    break;
  }
  final isIncome =
      sign == '+' || RegExp(r'收款(?!方|人|码)|退款|入账|收入').hasMatch(fullText);
  final remark = goods != null && goods != merchant
      ? '$merchant $goods'
      : merchant;
  return OcrBillCandidate(
    index: 0,
    type: isIncome ? RecordType.income : RecordType.expense,
    money: money,
    recordTimeMs:
        (timeText == null
            ? null
            : _tryExtractLineDateMs(timeText, defaultYear)) ??
        fallbackTimeMs,
    merchant: merchant,
    remark: remark,
    categoryHint:
        _inferOcrCategory(merchant) ??
        (goods == null ? null : _inferOcrCategory(goods)),
    accountHint: account,
    sourceCurrency:
        detectExplicitPaymentCurrency(lines[idx]) ??
        detectExplicitPaymentCurrency(fullText),
  );
}

List<OcrBillCandidate> _parseColloquialLines(
  List<String> lines, {
  required int fallbackTimeMs,
}) {
  final out = <OcrBillCandidate>[];
  for (final line in lines) {
    final parsed = parseNaturalLanguageBill(line, nowMs: fallbackTimeMs);
    if (parsed == null ||
        parsed.recordType == RecordType.transfer ||
        parsed.confidence == SmartBillConfidence.low) {
      continue;
    }
    final remark = parsed.remark.isEmpty ? line : parsed.remark;
    out.add(
      OcrBillCandidate(
        index: out.length,
        type: parsed.recordType,
        money: parsed.money,
        recordTimeMs: parsed.recordTimeMs,
        merchant: remark,
        remark: remark,
        categoryHint: parsed.categoryHint,
        accountHint: parsed.assetHint,
        sourceCurrency: detectExplicitPaymentCurrency(line),
      ),
    );
  }
  return out;
}

final RegExp _signedAmountInline = RegExp(
  r'(?:^|\s)([+-])\s*(?:HK\$|US\$|[¥￥$€£]|(?:USD|HKD|EUR|GBP|JPY|CNY|RMB)\s*)?\s*((?:\d{1,3}(?:,\d{3})+|\d+)\.\d{1,2})(?![\d.])(?=\s|$)',
  caseSensitive: false,
);

final RegExp _signedAmountWholeLine = RegExp(
  r'^([+-])\s*(?:HK\$|US\$|[¥￥$€£]|(?:USD|HKD|EUR|GBP|JPY|CNY|RMB)\s*)?\s*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])$',
  caseSensitive: false,
);

bool _isLedgerNoiseLine(String line) {
  if (RegExp(
    r'^(?:账单|账单明细|零钱明细|收支明细|统计|筛选|全部账单|本月|支出\s*[¥￥]?|收入\s*[¥￥]?|余额\s*[¥￥:]|剩余)',
  ).hasMatch(line)) {
    return true;
  }
  if (RegExp(r'^\d{4}年\d{1,2}月$').hasMatch(line)) return true;
  if (RegExp(r'^\d{12,}$').hasMatch(line)) return true;
  if (RegExp(r'^(?:交易成功|支付成功|已全额退款|退款成功|已完成|待收货)$').hasMatch(line)) {
    return true;
  }
  return false;
}

List<OcrBillCandidate> _parseLedgerListCandidates(
  List<String> lines, {
  required int defaultYear,
  required int fallbackTimeMs,
}) {
  final candidates = <OcrBillCandidate>[];
  var activeYear = defaultYear;
  final pendingTexts = <String>[];
  int? pendingDateMs;

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final yearHeader = RegExp(r'^(\d{4})年\d{1,2}月').firstMatch(line);
    if (yearHeader != null) {
      activeYear = int.parse(yearHeader.group(1)!);
      continue;
    }
    if (_isLedgerNoiseLine(line)) continue;

    // Case A: Single-line tabular entry, e.g. "瑞幸咖啡 -18.50 11-10 09:15" or "11-10 09:15 瑞幸咖啡 -18.50"
    final wholeSigned = _signedAmountWholeLine.firstMatch(line);
    if (wholeSigned != null) {
      final sign = wholeSigned.group(1)!;
      final money = _parsePositiveMoney(wholeSigned.group(2)!);
      if (money != null) {
        // Look ahead 1 line if date wasn't seen yet (Alipay often puts date below or right of amount)
        var resolvedTime = pendingDateMs;
        if (resolvedTime == null && i + 1 < lines.length) {
          final nextDate = _tryExtractLineDateMs(lines[i + 1], activeYear);
          if (nextDate != null &&
              _signedAmountWholeLine.firstMatch(lines[i + 1]) == null &&
              _signedAmountInline.firstMatch(lines[i + 1]) == null) {
            resolvedTime = nextDate;
            i++;
          }
        }
        final merchant = _pickMerchantFromPending(pendingTexts);
        final catHint = _pickCategoryHintFromPending(pendingTexts, merchant);
        candidates.add(
          OcrBillCandidate(
            index: candidates.length,
            type: sign == '+' ? RecordType.income : RecordType.expense,
            money: money,
            recordTimeMs: resolvedTime ?? fallbackTimeMs,
            merchant: merchant,
            remark: merchant,
            categoryHint: catHint,
            sourceCurrency: detectExplicitPaymentCurrency(line),
          ),
        );
        pendingTexts.clear();
        pendingDateMs = null;
      }
      continue;
    }

    final inlineMatch = _signedAmountInline.firstMatch(line);
    if (inlineMatch != null) {
      final sign = inlineMatch.group(1)!;
      final money = _parsePositiveMoney(inlineMatch.group(2)!);
      if (money != null) {
        final withoutAmount = line
            .replaceRange(inlineMatch.start, inlineMatch.end, ' ')
            .trim();
        final lineDate = _tryExtractLineDateMs(withoutAmount, activeYear);
        final strippedMerchant = _stripDateTokens(withoutAmount).trim();
        final merchant = strippedMerchant.isNotEmpty
            ? strippedMerchant
            : _pickMerchantFromPending(pendingTexts);
        candidates.add(
          OcrBillCandidate(
            index: candidates.length,
            type: sign == '+' ? RecordType.income : RecordType.expense,
            money: money,
            recordTimeMs: lineDate ?? pendingDateMs ?? fallbackTimeMs,
            merchant: merchant,
            remark: merchant,
            categoryHint: _inferOcrCategory(merchant),
            sourceCurrency: detectExplicitPaymentCurrency(line),
          ),
        );
        pendingTexts.clear();
        pendingDateMs = null;
        continue;
      }
    }

    final maybeDate = _tryExtractLineDateMs(line, activeYear);
    if (maybeDate != null) {
      pendingDateMs = maybeDate;
      final remainder = _stripDateTokens(line).trim();
      if (remainder.isNotEmpty && !_isLedgerNoiseLine(remainder)) {
        pendingTexts.add(remainder);
      }
      continue;
    }

    pendingTexts.add(line);
    if (pendingTexts.length > 4) {
      pendingTexts.removeAt(0);
    }
  }

  return candidates;
}

OcrBillCandidate? _parseSingleReceiptCandidate(
  List<String> lines, {
  required String fullText,
  required int defaultYear,
  required int fallbackTimeMs,
}) {
  final totalPatterns = <RegExp>[
    RegExp(
      r'(?:实付金额|实付款|实付|实收|应付金额|应付|应收|合计金额|总计|合计|TOTAL|Total)[：:\s]*(?:共?\s*\d+\s*(?:件|项|个|份)\s*)?[¥￥$]?\s*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])\s*元?',
    ),
    RegExp(r'[¥￥]\s*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])'),
  ];

  Money? foundMoney;
  for (final p in totalPatterns) {
    final matches = p.allMatches(fullText).toList();
    if (matches.isNotEmpty) {
      // On retail receipts, the final total/paid line is typically the last match
      final chosen = p == totalPatterns.first ? matches.last : matches.first;
      foundMoney = _parsePositiveMoney(chosen.group(1)!);
      if (foundMoney != null) break;
    }
  }
  if (foundMoney == null) return null;

  int? timeMs;
  for (final line in lines) {
    timeMs = _tryExtractLineDateMs(line, defaultYear);
    if (timeMs != null) break;
  }

  var merchant = '小票识别';
  for (final line in lines) {
    if (_isLedgerNoiseLine(line)) continue;
    if (RegExp(
      r'(?:欢迎光临|收银员|单号|机号|小票|合计|实付|应付|找零|谢谢惠顾|日期|时间|\d{2}:\d{2})',
    ).hasMatch(line)) {
      continue;
    }
    if (RegExp(r'^[¥￥\d.,+-\s]+$').hasMatch(line)) continue;
    merchant = line.length <= 32 ? line : line.substring(0, 32);
    break;
  }

  return OcrBillCandidate(
    index: 0,
    type: RecordType.expense,
    money: foundMoney,
    recordTimeMs: timeMs ?? fallbackTimeMs,
    merchant: merchant,
    remark: merchant,
    categoryHint: _inferOcrCategory(merchant) ?? _inferOcrCategory(fullText),
    sourceCurrency: detectExplicitPaymentCurrency(fullText),
  );
}

Money? _parsePositiveMoney(String raw) {
  final cleaned = raw.replaceAll(',', '').trim();
  try {
    final minor = DecimalValue.parse(
      cleaned,
    ).unitsAt(Money.ledgerScale, rounding: RoundingMode.halfUp);
    if (minor <= BigInt.zero) return null;
    final m = Money.minor(minor);
    m.storageMinor;
    return m;
  } on Failure {
    return null;
  }
}

int? _tryExtractLineDateMs(String line, int defaultYear) {
  final full = RegExp(
    r'(\d{4})[-年/.](\d{1,2})[-月/.](\d{1,2})日?(?:\s+(\d{1,2}):(\d{2})(?::(\d{2}))?)?',
  ).firstMatch(line);
  if (full != null) {
    final y = int.parse(full.group(1)!);
    final m = int.parse(full.group(2)!);
    final d = int.parse(full.group(3)!);
    final h = full.group(4) == null ? 12 : int.parse(full.group(4)!);
    final min = full.group(5) == null ? 0 : int.parse(full.group(5)!);
    final sec = full.group(6) == null ? 0 : int.parse(full.group(6)!);
    if (m >= 1 && m <= 12 && d >= 1 && d <= 31 && h <= 23 && min <= 59) {
      return DateTime(y, m, d, h, min, sec).millisecondsSinceEpoch;
    }
  }

  final md = RegExp(
    r'(\d{1,2})(?:月|[-/])(\d{1,2})日?(?:\s+(\d{1,2}):(\d{2})(?::(\d{2}))?)?',
  ).firstMatch(line);
  if (md != null) {
    final m = int.parse(md.group(1)!);
    final d = int.parse(md.group(2)!);
    final h = md.group(3) == null ? 12 : int.parse(md.group(3)!);
    final min = md.group(4) == null ? 0 : int.parse(md.group(4)!);
    final sec = md.group(5) == null ? 0 : int.parse(md.group(5)!);
    if (m >= 1 && m <= 12 && d >= 1 && d <= 31 && h <= 23 && min <= 59) {
      return DateTime(defaultYear, m, d, h, min, sec).millisecondsSinceEpoch;
    }
  }
  return null;
}

String _stripDateTokens(String text) => text
    .replaceAll(
      RegExp(
        r'\d{4}[-年/.]\d{1,2}[-月/.]\d{1,2}日?(?:\s+\d{1,2}:\d{2}(?::\d{2})?)?',
      ),
      ' ',
    )
    .replaceAll(
      RegExp(r'\d{1,2}(?:月|[-/])\d{1,2}日?(?:\s+\d{1,2}:\d{2}(?::\d{2})?)?'),
      ' ',
    )
    .replaceAll(RegExp(r'\s+'), ' ');

String _pickMerchantFromPending(List<String> pending) {
  for (final s in pending) {
    if (!_isLedgerNoiseLine(s)) return s;
  }
  return '账单识别';
}

String? _pickCategoryHintFromPending(List<String> pending, String merchant) {
  for (final s in pending) {
    if (s != merchant) {
      final hinted = _inferOcrCategory(s);
      if (hinted != null) return hinted;
    }
  }
  return _inferOcrCategory(merchant);
}

String? _inferOcrCategory(String text) {
  if (RegExp(
    r'餐饮|美食|咖啡|瑞幸|星巴克|外卖|饿了么|美团|麦当劳|肯德基|奶茶|超市生鲜|火锅|早餐|午餐|晚餐',
  ).hasMatch(text)) {
    return '餐饮';
  }
  if (RegExp(r'交通|出行|地铁|公交|滴滴|打车|高铁|停车|加油').hasMatch(text)) {
    return '交通';
  }
  if (RegExp(r'购物|百货|服饰|日用|便利店|全家|罗森|沃尔玛|山姆|京东|淘宝|拼多多').hasMatch(text)) {
    return '购物';
  }
  if (RegExp(r'娱乐|电影|游戏|会员|视频|音乐').hasMatch(text)) {
    return '娱乐';
  }
  if (RegExp(r'医疗|医院|药房|药店|门诊').hasMatch(text)) {
    return '医疗';
  }
  if (RegExp(r'话费|通讯|移动|联通|电信|宽带').hasMatch(text)) {
    return '话费';
  }
  if (RegExp(r'工资|薪资|奖金').hasMatch(text)) {
    return '工资';
  }
  return null;
}
