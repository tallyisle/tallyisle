import 'dart:convert';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../model/codes.dart';
import 'auto_map_rules.dart'
    show
        AutoBillCaptureStrictness,
        defaultAutoBillMonitoredPackages,
        detectExplicitPaymentCurrency,
        normalizeAutoBillExcludedKeywords,
        normalizeAutoBillMonitoredPackages;
import 'url_scheme_rules.dart' show parseUrlDateTimeMs, parseUrlMoney;

export 'auto_map_rules.dart'
    show
        AutoBillAppCategory,
        AutoBillAppOption,
        AutoBillCaptureStrictness,
        autoBillAppCategories,
        autoBillBankAppPackages,
        autoBillEcommercePackages,
        autoBillPaymentCorePackages,
        autoBillSmsAppPackages,
        defaultAutoBillMonitoredPackages,
        matchesAutoBillExcludedKeywords,
        maxAutoBillExcludedKeywordCount,
        maxAutoBillExcludedKeywordLength,
        normalizeAutoBillExcludedKeywords,
        normalizeAutoBillMonitoredPackages;

/// `ti_preference` key storing [AutoBillSettings] JSON (zero DDL, `ADR-013`).
const String autoBillSettingsPreferenceKey = 'auto_bill_settings';

/// `ti_preference` key storing [AiBillParserConfig] JSON (zero DDL, `ADR-013`).
const String aiBillParserConfigPreferenceKey = 'ai_bill_parser_config';

// ---------------------------------------------------------------------------
// Auto-bill preferences
// ---------------------------------------------------------------------------

/// Android instant prompt style after a payment is captured (`decision 3`).
enum AutoBillPromptMode {
  /// Heads-up notification with action buttons (default).
  notification('notification', '顶部快捷通知'),

  /// Cross-app bottom overlay card (needs overlay permission; falls back to
  /// [notification] natively when not granted).
  overlay('overlay', '底部悬浮记账窗'),

  /// No interruption; only the home-page pending-draft banner.
  silent('silent', '纯静默（仅明细提醒）');

  const AutoBillPromptMode(this.wireKey, this.label);

  final String wireKey;
  final String label;

  static AutoBillPromptMode fromWireKey(Object? raw) {
    final key = raw?.toString().trim().toLowerCase();
    for (final mode in AutoBillPromptMode.values) {
      if (mode.wireKey == key) return mode;
    }
    return AutoBillPromptMode.notification;
  }
}

/// Trigger mode when pressing and holding the navigation `+` button (`docs/modules/auto-bill-ocr.md` R1, R2).
enum VoiceLongPressMode {
  /// Press and hold `+` to start recording immediately; slide up to cancel,
  /// release to stop recording and parse.
  holdToTalk('holdToTalk', '按住直接录音'),

  /// Long-press `+` triggers haptic feedback and opens the standby voice sheet
  /// without auto-opening the microphone.
  openSheetFirst('openSheetFirst', '弹出面板再录');

  const VoiceLongPressMode(this.wireKey, this.label);

  final String wireKey;
  final String label;

  static VoiceLongPressMode fromWireKey(Object? raw) {
    final key = raw?.toString().trim().toLowerCase();
    return switch (key) {
      'opensheetfirst' ||
      'open_sheet_first' => VoiceLongPressMode.openSheetFirst,
      'holdtotalk' || 'hold_to_talk' => VoiceLongPressMode.holdToTalk,
      _ => VoiceLongPressMode.holdToTalk,
    };
  }
}

const Set<String> _managedAutoBillSettingKeys = <String>{
  'v',
  'enableNotificationCapture',
  'enableAccessibilityCapture',
  'androidPromptMode',
  'promptMode',
  'captureStrictness',
  'autoConfirmMatchedRules',
  'showHomeDraftBanner',
  'excludedKeywords',
  'monitoredPackages',
  'voiceLongPressQuickRecord',
  'voiceLongPressMode',
  'voiceAutoConfirmWhenComplete',
  'voiceKeepRawTranscriptRemark',
};

/// Auto-bookkeeping preferences persisted in `ti_preference['auto_bill_settings']`.
final class AutoBillSettings {
  const AutoBillSettings({
    this.enableNotificationCapture = true,
    this.enableAccessibilityCapture = true,
    this.promptMode = AutoBillPromptMode.notification,
    this.captureStrictness = AutoBillCaptureStrictness.strict,
    this.autoConfirmMatchedRules = false,
    this.showHomeDraftBanner = true,
    this.excludedKeywords = const [],
    this.monitoredPackages,
    this.voiceLongPressQuickRecord = false,
    this.voiceLongPressMode = VoiceLongPressMode.holdToTalk,
    this.voiceAutoConfirmWhenComplete = false,
    this.voiceKeepRawTranscriptRemark = false,
    this.extraJson = const <String, Object?>{},
  });

  /// Android `NotificationListenerService` business switch.
  final bool enableNotificationCapture;

  /// Android `AccessibilityService` business switch.
  final bool enableAccessibilityCapture;

  /// Android prompt style (`notification` | `overlay` | `silent`).
  final AutoBillPromptMode promptMode;

  /// Notification & text capture strictness (`strict` | `balanced` | `relaxed`).
  final AutoBillCaptureStrictness captureStrictness;

  /// Global switch: auto-confirm bills that pass the “rule category + account”
  /// gate (`AutoMapMatchResult.canAutoConfirm`). Defaults to `false`.
  final bool autoConfirmMatchedRules;

  /// Whether the home page renders the pending-draft banner.
  final bool showHomeDraftBanner;

  /// User-configured keywords whose presence skips payment capture & parsing
  /// (trimmed, non-empty, deduplicated case-insensitively, max 40 chars each,
  /// max 50 items).
  final List<String> excludedKeywords;

  /// User-customized monitored Android package names (`null` =>
  /// [defaultAutoBillMonitoredPackages], i.e. payment + bank + SMS with
  /// e-commerce disabled; non-null => normalized list where `[]` is allowed).
  final List<String>? monitoredPackages;

  /// Navigation `+` button long-press voice bookkeeping master switch
  /// (`false` by default; opt-in via Strategy & Permission Settings).
  final bool voiceLongPressQuickRecord;

  /// Trigger strategy when [voiceLongPressQuickRecord] is enabled
  /// ([VoiceLongPressMode.holdToTalk] by default).
  final VoiceLongPressMode voiceLongPressMode;

  /// When `true` and all required elements + FX rates are complete, books voice
  /// bill immediately with an undo SnackBar (`false` by default).
  final bool voiceAutoConfirmWhenComplete;

  /// When `true`, preserves the full spoken transcript in `remark` (`false` by default).
  final bool voiceKeepRawTranscriptRemark;

  /// Preserves forward-compatible / sibling fields (e.g. `customRegexRules`)
  /// across `parse` -> `copyWith` -> `encode` round-trips.
  final Map<String, Object?> extraJson;

  /// Effective monitored package names after applying defaults or normalization.
  List<String> get effectiveMonitoredPackages => monitoredPackages == null
      ? defaultAutoBillMonitoredPackages
      : (normalizeAutoBillMonitoredPackages(monitoredPackages) ??
            const <String>[]);

  /// Returns `true` when [pkg] is in [effectiveMonitoredPackages].
  bool isPackageMonitored(String? pkg) {
    final trimmed = pkg?.trim() ?? '';
    if (trimmed.isEmpty) return false;
    return effectiveMonitoredPackages.contains(trimmed);
  }

  factory AutoBillSettings.fromJson(Map<Object?, Object?> map) {
    bool flag(String key, bool fallback) {
      final v = map[key];
      if (v is bool) return v;
      if (v is String) {
        final s = v.trim().toLowerCase();
        if (s == 'true' || s == '1') return true;
        if (s == 'false' || s == '0') return false;
      }
      if (v is int) return v != 0;
      return fallback;
    }

    final extra = <String, Object?>{};
    for (final entry in map.entries) {
      final k = entry.key;
      if (k is String && !_managedAutoBillSettingKeys.contains(k)) {
        extra[k] = entry.value;
      }
    }

    final rawExcluded = map['excludedKeywords'];
    final rawMonitored = map['monitoredPackages'];
    return AutoBillSettings(
      enableNotificationCapture: flag('enableNotificationCapture', true),
      enableAccessibilityCapture: flag('enableAccessibilityCapture', true),
      promptMode: AutoBillPromptMode.fromWireKey(
        map['androidPromptMode'] ?? map['promptMode'],
      ),
      captureStrictness: AutoBillCaptureStrictness.fromWireKey(
        map['captureStrictness'],
      ),
      autoConfirmMatchedRules: flag('autoConfirmMatchedRules', false),
      showHomeDraftBanner: flag('showHomeDraftBanner', true),
      excludedKeywords: rawExcluded is Iterable
          ? normalizeAutoBillExcludedKeywords(rawExcluded)
          : const [],
      monitoredPackages: rawMonitored is Iterable
          ? normalizeAutoBillMonitoredPackages(rawMonitored)
          : null,
      voiceLongPressQuickRecord: flag('voiceLongPressQuickRecord', false),
      voiceLongPressMode: VoiceLongPressMode.fromWireKey(
        map['voiceLongPressMode'],
      ),
      voiceAutoConfirmWhenComplete: flag('voiceAutoConfirmWhenComplete', false),
      voiceKeepRawTranscriptRemark: flag('voiceKeepRawTranscriptRemark', false),
      extraJson: extra.isEmpty
          ? const <String, Object?>{}
          : Map<String, Object?>.unmodifiable(extra),
    );
  }

  factory AutoBillSettings.parse(String? jsonText) {
    if (jsonText == null || jsonText.trim().isEmpty) {
      return const AutoBillSettings();
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(jsonText);
    } on FormatException {
      return const AutoBillSettings();
    }
    if (decoded is! Map) return const AutoBillSettings();
    return AutoBillSettings.fromJson(decoded);
  }

  Map<String, Object?> toJson() {
    final normalizedMonitored = normalizeAutoBillMonitoredPackages(
      monitoredPackages,
    );
    return <String, Object?>{
      for (final entry in extraJson.entries)
        if (!_managedAutoBillSettingKeys.contains(entry.key))
          entry.key: entry.value,
      'v': 1,
      'enableNotificationCapture': enableNotificationCapture,
      'enableAccessibilityCapture': enableAccessibilityCapture,
      'androidPromptMode': promptMode.wireKey,
      'captureStrictness': captureStrictness.wireKey,
      'autoConfirmMatchedRules': autoConfirmMatchedRules,
      'showHomeDraftBanner': showHomeDraftBanner,
      'excludedKeywords': normalizeAutoBillExcludedKeywords(excludedKeywords),
      if (normalizedMonitored != null) 'monitoredPackages': normalizedMonitored,
      'voiceLongPressQuickRecord': voiceLongPressQuickRecord,
      'voiceLongPressMode': voiceLongPressMode.wireKey,
      'voiceAutoConfirmWhenComplete': voiceAutoConfirmWhenComplete,
      'voiceKeepRawTranscriptRemark': voiceKeepRawTranscriptRemark,
    };
  }

  String encode() => jsonEncode(toJson());

  AutoBillSettings copyWith({
    bool? enableNotificationCapture,
    bool? enableAccessibilityCapture,
    AutoBillPromptMode? promptMode,
    AutoBillCaptureStrictness? captureStrictness,
    bool? autoConfirmMatchedRules,
    bool? showHomeDraftBanner,
    List<String>? excludedKeywords,
    List<String>? monitoredPackages,
    bool resetMonitoredPackages = false,
    bool? voiceLongPressQuickRecord,
    VoiceLongPressMode? voiceLongPressMode,
    bool? voiceAutoConfirmWhenComplete,
    bool? voiceKeepRawTranscriptRemark,
    Map<String, Object?>? extraJson,
  }) => AutoBillSettings(
    enableNotificationCapture:
        enableNotificationCapture ?? this.enableNotificationCapture,
    enableAccessibilityCapture:
        enableAccessibilityCapture ?? this.enableAccessibilityCapture,
    promptMode: promptMode ?? this.promptMode,
    captureStrictness: captureStrictness ?? this.captureStrictness,
    autoConfirmMatchedRules:
        autoConfirmMatchedRules ?? this.autoConfirmMatchedRules,
    showHomeDraftBanner: showHomeDraftBanner ?? this.showHomeDraftBanner,
    excludedKeywords: excludedKeywords != null
        ? normalizeAutoBillExcludedKeywords(excludedKeywords)
        : this.excludedKeywords,
    monitoredPackages: resetMonitoredPackages
        ? null
        : (monitoredPackages != null
              ? normalizeAutoBillMonitoredPackages(monitoredPackages)
              : this.monitoredPackages),
    voiceLongPressQuickRecord:
        voiceLongPressQuickRecord ?? this.voiceLongPressQuickRecord,
    voiceLongPressMode: voiceLongPressMode ?? this.voiceLongPressMode,
    voiceAutoConfirmWhenComplete:
        voiceAutoConfirmWhenComplete ?? this.voiceAutoConfirmWhenComplete,
    voiceKeepRawTranscriptRemark:
        voiceKeepRawTranscriptRemark ?? this.voiceKeepRawTranscriptRemark,
    extraJson: extraJson != null
        ? (extraJson.isEmpty
              ? const <String, Object?>{}
              : Map<String, Object?>.unmodifiable(extraJson))
        : this.extraJson,
  );

  static bool _keywordsEqual(List<String> a, List<String> b) {
    final na = normalizeAutoBillExcludedKeywords(a);
    final nb = normalizeAutoBillExcludedKeywords(b);
    if (na.length != nb.length) return false;
    for (var i = 0; i < na.length; i++) {
      if (na[i] != nb[i]) return false;
    }
    return true;
  }

  static bool _monitoredEqual(List<String>? a, List<String>? b) {
    final na = normalizeAutoBillMonitoredPackages(a);
    final nb = normalizeAutoBillMonitoredPackages(b);
    if (na == null || nb == null) return na == null && nb == null;
    if (na.length != nb.length) return false;
    for (var i = 0; i < na.length; i++) {
      if (na[i] != nb[i]) return false;
    }
    return true;
  }

  static String _canonicalExtraJson(Map<String, Object?> map) {
    if (map.isEmpty) return '';
    final keys =
        map.keys.where((k) => !_managedAutoBillSettingKeys.contains(k)).toList()
          ..sort();
    if (keys.isEmpty) return '';
    return jsonEncode({for (final k in keys) k: map[k]});
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AutoBillSettings &&
          enableNotificationCapture == other.enableNotificationCapture &&
          enableAccessibilityCapture == other.enableAccessibilityCapture &&
          promptMode == other.promptMode &&
          captureStrictness == other.captureStrictness &&
          autoConfirmMatchedRules == other.autoConfirmMatchedRules &&
          showHomeDraftBanner == other.showHomeDraftBanner &&
          _keywordsEqual(excludedKeywords, other.excludedKeywords) &&
          _monitoredEqual(monitoredPackages, other.monitoredPackages) &&
          voiceLongPressQuickRecord == other.voiceLongPressQuickRecord &&
          voiceLongPressMode == other.voiceLongPressMode &&
          voiceAutoConfirmWhenComplete == other.voiceAutoConfirmWhenComplete &&
          voiceKeepRawTranscriptRemark == other.voiceKeepRawTranscriptRemark &&
          _canonicalExtraJson(extraJson) ==
              _canonicalExtraJson(other.extraJson);

  @override
  int get hashCode => Object.hash(
    enableNotificationCapture,
    enableAccessibilityCapture,
    promptMode,
    captureStrictness,
    autoConfirmMatchedRules,
    showHomeDraftBanner,
    Object.hashAll(normalizeAutoBillExcludedKeywords(excludedKeywords)),
    monitoredPackages == null
        ? null
        : Object.hashAll(
            normalizeAutoBillMonitoredPackages(monitoredPackages)!,
          ),
    voiceLongPressQuickRecord,
    voiceLongPressMode,
    voiceAutoConfirmWhenComplete,
    voiceKeepRawTranscriptRemark,
    _canonicalExtraJson(extraJson),
  );
}

/// Pure gate checking whether [pkg] is monitored under [settings].
bool isAutoBillPackageMonitored(String? pkg, AutoBillSettings settings) =>
    settings.isPackageMonitored(pkg);

// ---------------------------------------------------------------------------
// Shared HTTP custom headers & rune truncation helpers
// ---------------------------------------------------------------------------

const int maxAiCustomPromptLength = 1000;
const int maxCustomHttpHeaderCount = 20;

final RegExp _httpHeaderTokenPattern = RegExp(
  r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]{1,64}$",
);

String truncateRunes(String input, int maxRunes) {
  final runes = input.runes.toList(growable: false);
  if (runes.length <= maxRunes) return input;
  return String.fromCharCodes(runes.take(maxRunes));
}

/// Sanitizes custom HTTP headers (prevents CRLF injection, caps at 20 items).
Map<String, String> normalizeHttpCustomHeaders(Map<Object?, Object?>? raw) {
  if (raw == null || raw.isEmpty) return const <String, String>{};
  final out = <String, String>{};
  final seenLower = <String, String>{};
  for (final entry in raw.entries) {
    final k = entry.key?.toString().trim() ?? '';
    final v = entry.value?.toString().trim() ?? '';
    if (k.isEmpty || v.isEmpty) continue;
    if (!_httpHeaderTokenPattern.hasMatch(k)) continue;
    if (v.length > 512 ||
        v.contains('\r') ||
        v.contains('\n') ||
        v.contains('\x00')) {
      continue;
    }
    final lower = k.toLowerCase();
    final prevKey = seenLower[lower];
    if (prevKey != null) {
      out.remove(prevKey);
    } else if (out.length >= maxCustomHttpHeaderCount) {
      continue;
    }
    seenLower[lower] = k;
    out[k] = v;
  }
  return out.isEmpty
      ? const <String, String>{}
      : Map<String, String>.unmodifiable(out);
}

/// Parses multi-line `Header-Name: Value` user input into normalized headers.
Map<String, String> parseHttpCustomHeadersText(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return const <String, String>{};
  final map = <String, String>{};
  for (final rawLine in trimmed.replaceAll('\r\n', '\n').split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final colon = line.indexOf(':');
    if (colon <= 0) {
      throw const Failure(
        FailureCode.validation,
        '自定义请求头格式有误，请按“Header-Name: 值”每行填写一条',
      );
    }
    final key = line.substring(0, colon).trim();
    final value = line.substring(colon + 1).trim();
    if (!_httpHeaderTokenPattern.hasMatch(key)) {
      throw Failure(FailureCode.validation, '请求头名称“$key”包含非法字符');
    }
    if (value.isEmpty ||
        value.length > 512 ||
        value.contains('\r') ||
        value.contains('\n') ||
        value.contains('\x00')) {
      throw Failure(FailureCode.validation, '请求头“$key”的值不能为空或超长');
    }
    map[key] = value;
  }
  return normalizeHttpCustomHeaders(map);
}

/// Formats normalized HTTP headers for a multi-line text field.
String formatHttpCustomHeadersText(Map<String, String> headers) {
  if (headers.isEmpty) return '';
  return [for (final e in headers.entries) '${e.key}: ${e.value}'].join('\n');
}

bool httpHeadersEqual(Map<String, String> a, Map<String, String> b) {
  final na = normalizeHttpCustomHeaders(a);
  final nb = normalizeHttpCustomHeaders(b);
  if (na.length != nb.length) return false;
  for (final e in na.entries) {
    if (nb[e.key] != e.value) return false;
  }
  return true;
}

int httpHeadersHash(Map<String, String> headers) {
  final norm = normalizeHttpCustomHeaders(headers);
  final keys = norm.keys.toList()..sort();
  return Object.hashAll([for (final k in keys) Object.hash(k, norm[k])]);
}

// ---------------------------------------------------------------------------
// Optional user-configured multi-protocol AI parser
// ---------------------------------------------------------------------------

/// Supported wire protocols for user-configured LLM bill parsing & vision.
enum AiApiProtocol {
  /// OpenAI `/v1/chat/completions` compatible (DeepSeek, 通义千问, 硅基流动, 智谱, OpenAI…).
  openaiCompatible('openai', 'OpenAI 兼容'),

  /// Anthropic Messages API (`/v1/messages`).
  anthropicMessages('anthropic', 'Anthropic Claude'),

  /// Google Gemini GenerateContent API (`/v1beta/models/{model}:generateContent`).
  geminiGenerateContent('gemini', 'Google Gemini'),

  /// Local Ollama native Chat API (`/api/chat`, API key optional).
  ollamaChat('ollama', '本地 Ollama');

  const AiApiProtocol(this.wireKey, this.label);

  final String wireKey;
  final String label;

  static AiApiProtocol fromWireKey(Object? raw) {
    final key = raw?.toString().trim().toLowerCase();
    for (final p in AiApiProtocol.values) {
      if (p.wireKey == key) return p;
    }
    return AiApiProtocol.openaiCompatible;
  }
}

/// Quick-fill preset for popular AI providers (zero hardcoded keys, `P-03`).
final class AiProviderPreset {
  const AiProviderPreset({
    required this.id,
    required this.name,
    required this.protocol,
    required this.baseUrl,
    required this.exampleModel,
    this.requiresApiKey = true,
  });

  final String id;
  final String name;
  final AiApiProtocol protocol;
  final String baseUrl;
  final String exampleModel;
  final bool requiresApiKey;
}

const List<AiProviderPreset> aiProviderPresets = <AiProviderPreset>[
  AiProviderPreset(
    id: 'deepseek',
    name: 'DeepSeek',
    protocol: AiApiProtocol.openaiCompatible,
    baseUrl: 'https://api.deepseek.com/v1',
    exampleModel: 'deepseek-chat',
  ),
  AiProviderPreset(
    id: 'qwen',
    name: '通义千问',
    protocol: AiApiProtocol.openaiCompatible,
    baseUrl: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
    exampleModel: 'qwen-plus',
  ),
  AiProviderPreset(
    id: 'siliconflow',
    name: '硅基流动',
    protocol: AiApiProtocol.openaiCompatible,
    baseUrl: 'https://api.siliconflow.cn/v1',
    exampleModel: 'Qwen/Qwen2.5-7B-Instruct',
  ),
  AiProviderPreset(
    id: 'zhipu',
    name: '智谱 GLM',
    protocol: AiApiProtocol.openaiCompatible,
    baseUrl: 'https://open.bigmodel.cn/api/paas/v4',
    exampleModel: 'glm-4-flash',
  ),
  AiProviderPreset(
    id: 'openai',
    name: 'OpenAI',
    protocol: AiApiProtocol.openaiCompatible,
    baseUrl: 'https://api.openai.com/v1',
    exampleModel: 'gpt-4o-mini',
  ),
  AiProviderPreset(
    id: 'claude',
    name: 'Claude',
    protocol: AiApiProtocol.anthropicMessages,
    baseUrl: 'https://api.anthropic.com',
    exampleModel: 'claude-3-5-haiku-latest',
  ),
  AiProviderPreset(
    id: 'gemini',
    name: 'Gemini',
    protocol: AiApiProtocol.geminiGenerateContent,
    baseUrl: 'https://generativelanguage.googleapis.com',
    exampleModel: 'gemini-2.0-flash',
  ),
  AiProviderPreset(
    id: 'ollama',
    name: '本地 Ollama',
    protocol: AiApiProtocol.ollamaChat,
    baseUrl: 'http://127.0.0.1:11434',
    exampleModel: 'qwen2.5:7b',
    requiresApiKey: false,
  ),
];

/// User-supplied multi-protocol LLM endpoint (OpenAI / Claude / Gemini / Ollama),
/// persisted in `ti_preference['ai_bill_parser_config']`. Disabled by default
/// (`P-03`: zero network unless the user opts in).
final class AiBillParserConfig {
  const AiBillParserConfig({
    this.enabled = false,
    this.protocol = AiApiProtocol.openaiCompatible,
    this.baseUrl = '',
    this.apiKey = '',
    this.model = '',
    this.useForImages = false,
    this.fallbackOnly = true,
    this.timeoutSeconds = 30,
    this.customPrompt = '',
    this.customHeaders = const <String, String>{},
  });

  final bool enabled;
  final AiApiProtocol protocol;
  final String baseUrl;
  final String apiKey;
  final String model;

  /// Whether multimodal image recognition (`ai_vision` OCR mode) may be used.
  final bool useForImages;

  /// Only call the AI when offline rules fail or confidence is low.
  final bool fallbackOnly;
  final int timeoutSeconds;

  /// Optional user bookkeeping habit guidance (max 1,000 runes).
  final String customPrompt;

  /// Optional custom HTTP headers sent with AI requests.
  final Map<String, String> customHeaders;

  bool get hasValidBaseUrl {
    final trimmed = baseUrl.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasAuthority || uri.host.trim().isEmpty) {
      return false;
    }
    final scheme = uri.scheme.toLowerCase();
    return scheme == 'http' || scheme == 'https';
  }

  /// `true` only when enabled with a valid `http(s)` base URL and model name.
  bool get isConfigured =>
      enabled && hasValidBaseUrl && model.trim().isNotEmpty;

  String get statusLabel => isConfigured ? '已配置' : '未配置';

  /// Resolves the protocol-specific request URI idempotently while preserving
  /// any query parameters (e.g. Azure `?api-version=...`) and fragments (`P1-7`).
  Uri resolveEndpointUri() {
    final trimmed = baseUrl.trim();
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null || !parsed.hasAuthority) {
      var base = trimmed;
      while (base.endsWith('/')) {
        base = base.substring(0, base.length - 1);
      }
      return Uri.parse('$base/v1/chat/completions');
    }

    var basePath = parsed.path;
    while (basePath.length > 1 && basePath.endsWith('/')) {
      basePath = basePath.substring(0, basePath.length - 1);
    }
    if (basePath == '/') basePath = '';
    final lowerPath = basePath.toLowerCase();

    final String nextPath;
    switch (protocol) {
      case AiApiProtocol.openaiCompatible:
        if (lowerPath.endsWith('/chat/completions')) {
          nextPath = basePath;
        } else if (basePath.isEmpty) {
          nextPath = '/v1/chat/completions';
        } else {
          nextPath = '$basePath/chat/completions';
        }
      case AiApiProtocol.anthropicMessages:
        if (lowerPath.endsWith('/messages')) {
          nextPath = basePath;
        } else if (lowerPath.endsWith('/v1')) {
          nextPath = '$basePath/messages';
        } else {
          nextPath = '$basePath/v1/messages';
        }
      case AiApiProtocol.geminiGenerateContent:
        if (lowerPath.contains(':generatecontent')) {
          nextPath = basePath;
        } else {
          var cleanModel = model.trim();
          if (cleanModel.startsWith('models/')) {
            cleanModel = cleanModel.substring('models/'.length);
          }
          if (cleanModel.isEmpty) cleanModel = 'gemini-2.0-flash';
          final encodedModel = Uri.encodeComponent(cleanModel);
          if (lowerPath.endsWith('/v1beta') || lowerPath.endsWith('/v1')) {
            nextPath = '$basePath/models/$encodedModel:generateContent';
          } else {
            nextPath = '$basePath/v1beta/models/$encodedModel:generateContent';
          }
        }
      case AiApiProtocol.ollamaChat:
        if (lowerPath.endsWith('/api/chat') ||
            lowerPath.endsWith('/chat/completions')) {
          nextPath = basePath;
        } else if (lowerPath.endsWith('/api')) {
          nextPath = '$basePath/chat';
        } else {
          nextPath = '$basePath/api/chat';
        }
    }
    return parsed.replace(path: nextPath);
  }

  /// Resolves `<baseUrl>/chat/completions` (or the active protocol endpoint).
  Uri get chatCompletionsUri => resolveEndpointUri();

  AiBillParserConfig validated() {
    final url = baseUrl.trim();
    if (url.isNotEmpty && !hasValidBaseUrl) {
      throw const Failure(
        FailureCode.validation,
        'AI 接口地址须以 http:// 或 https:// 开头且包含有效域名或 IP',
      );
    }
    if (enabled) {
      if (url.isEmpty) {
        throw const Failure(FailureCode.validation, '启用 AI 识账前请填写接口地址');
      }
      if (model.trim().isEmpty) {
        throw const Failure(FailureCode.validation, '启用 AI 识账前请填写模型名称');
      }
    }
    return AiBillParserConfig(
      enabled: enabled,
      protocol: protocol,
      baseUrl: url,
      apiKey: apiKey.trim(),
      model: model.trim(),
      useForImages: useForImages,
      fallbackOnly: fallbackOnly,
      timeoutSeconds: timeoutSeconds.clamp(5, 120),
      customPrompt: truncateRunes(customPrompt.trim(), maxAiCustomPromptLength),
      customHeaders: normalizeHttpCustomHeaders(customHeaders),
    );
  }

  factory AiBillParserConfig.parse(String? jsonText) {
    if (jsonText == null || jsonText.trim().isEmpty) {
      return const AiBillParserConfig();
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(jsonText);
    } on FormatException {
      return const AiBillParserConfig();
    }
    if (decoded is! Map) return const AiBillParserConfig();
    final Map<Object?, Object?> map = decoded;
    String str(String key) => map[key]?.toString().trim() ?? '';
    bool flag(String key, bool fallback) {
      final v = map[key];
      return v is bool ? v : fallback;
    }

    final rawTimeout = map['timeoutSeconds'];
    final rawHeaders = map['customHeaders'];
    return AiBillParserConfig(
      enabled: flag('enabled', false),
      protocol: AiApiProtocol.fromWireKey(map['protocol']),
      baseUrl: str('baseUrl'),
      apiKey: str('apiKey'),
      model: str('model'),
      useForImages: flag('useForImages', false),
      fallbackOnly: flag('fallbackOnly', true),
      timeoutSeconds: rawTimeout is int ? rawTimeout.clamp(5, 120) : 30,
      customPrompt: truncateRunes(str('customPrompt'), maxAiCustomPromptLength),
      customHeaders: rawHeaders is Map
          ? normalizeHttpCustomHeaders(rawHeaders)
          : const <String, String>{},
    );
  }

  String encode() {
    final normHeaders = normalizeHttpCustomHeaders(customHeaders);
    final normPrompt = truncateRunes(
      customPrompt.trim(),
      maxAiCustomPromptLength,
    );
    return jsonEncode({
      'v': 1,
      'enabled': enabled,
      'protocol': protocol.wireKey,
      'baseUrl': baseUrl.trim(),
      'apiKey': apiKey.trim(),
      'model': model.trim(),
      'useForImages': useForImages,
      'fallbackOnly': fallbackOnly,
      'timeoutSeconds': timeoutSeconds.clamp(5, 120),
      if (normPrompt.isNotEmpty) 'customPrompt': normPrompt,
      if (normHeaders.isNotEmpty) 'customHeaders': normHeaders,
    });
  }

  AiBillParserConfig copyWith({
    bool? enabled,
    AiApiProtocol? protocol,
    String? baseUrl,
    String? apiKey,
    String? model,
    bool? useForImages,
    bool? fallbackOnly,
    int? timeoutSeconds,
    String? customPrompt,
    Map<String, String>? customHeaders,
  }) => AiBillParserConfig(
    enabled: enabled ?? this.enabled,
    protocol: protocol ?? this.protocol,
    baseUrl: baseUrl ?? this.baseUrl,
    apiKey: apiKey ?? this.apiKey,
    model: model ?? this.model,
    useForImages: useForImages ?? this.useForImages,
    fallbackOnly: fallbackOnly ?? this.fallbackOnly,
    timeoutSeconds: timeoutSeconds ?? this.timeoutSeconds,
    customPrompt: customPrompt != null
        ? truncateRunes(customPrompt.trim(), maxAiCustomPromptLength)
        : this.customPrompt,
    customHeaders: customHeaders != null
        ? normalizeHttpCustomHeaders(customHeaders)
        : this.customHeaders,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AiBillParserConfig &&
          enabled == other.enabled &&
          protocol == other.protocol &&
          baseUrl == other.baseUrl &&
          apiKey == other.apiKey &&
          model == other.model &&
          useForImages == other.useForImages &&
          fallbackOnly == other.fallbackOnly &&
          timeoutSeconds == other.timeoutSeconds &&
          truncateRunes(customPrompt.trim(), maxAiCustomPromptLength) ==
              truncateRunes(
                other.customPrompt.trim(),
                maxAiCustomPromptLength,
              ) &&
          httpHeadersEqual(customHeaders, other.customHeaders);

  @override
  int get hashCode => Object.hash(
    enabled,
    protocol,
    baseUrl,
    apiKey,
    model,
    useForImages,
    fallbackOnly,
    timeoutSeconds,
    truncateRunes(customPrompt.trim(), maxAiCustomPromptLength),
    httpHeadersHash(customHeaders),
  );
}

// ---------------------------------------------------------------------------
// Parse result
// ---------------------------------------------------------------------------

enum SmartBillConfidence { low, medium, high }

/// Structured bill extracted from colloquial text, payment text, or AI JSON.
final class SmartBillParseResult {
  const SmartBillParseResult({
    required this.recordType,
    required this.money,
    this.discount,
    required this.recordTimeMs,
    this.hasExplicitTime = false,
    this.assetHint,
    this.toAssetHint,
    this.categoryHint,
    this.remark = '',
    this.confidence = SmartBillConfidence.medium,
    required this.rawText,
    this.source = 'nlp',
    this.explicitCurrency,
    this.assetAmbiguous = false,
    this.toAssetAmbiguous = false,
  });

  final int recordType;

  /// Gross amount (`> 0`), `BigInt` minor units (`ADR-011`).
  final Money money;
  final Money? discount;
  final int recordTimeMs;
  final bool hasExplicitTime;
  final String? assetHint;
  final String? toAssetHint;
  final String? categoryHint;
  final String remark;
  final SmartBillConfidence confidence;
  final String rawText;

  /// `'nlp'` (offline colloquial rules) or `'ai'` (user AI endpoint).
  final String source;

  final String? explicitCurrency;
  final bool assetAmbiguous;
  final bool toAssetAmbiguous;

  /// Merchant-like display text (same as [remark]; may be empty).
  String get merchant => remark;
}

// ---------------------------------------------------------------------------
// Chinese numerals & amounts (pure BigInt, zero double)
// ---------------------------------------------------------------------------

const Map<String, int> _cnDigit = {
  '零': 0,
  '〇': 0,
  '一': 1,
  '壹': 1,
  '二': 2,
  '贰': 2,
  '两': 2,
  '三': 3,
  '叁': 3,
  '四': 4,
  '肆': 4,
  '五': 5,
  '伍': 5,
  '六': 6,
  '陆': 6,
  '七': 7,
  '柒': 7,
  '八': 8,
  '捌': 8,
  '九': 9,
  '玖': 9,
};

const Map<String, int> _cnSmallUnit = {
  '十': 10,
  '拾': 10,
  '百': 100,
  '佰': 100,
  '千': 1000,
  '仟': 1000,
};

/// Parses a Chinese integer numeral (`三十二`、`一百零五`、`两千五`、`三万五`)
/// into a [BigInt]. Supports colloquial trailing digits (`两千五` = 2500).
/// Returns `null` for malformed input.
BigInt? parseChineseInteger(String input) {
  final text = input.trim();
  if (text.isEmpty || text.length > 24) return null;
  var total = BigInt.zero;
  var section = BigInt.zero;
  var number = -1;
  var lastUnit = 0;
  var zeroSeen = false;
  var prevWasUnit = false;
  var digitFollowsUnit = false;
  for (final rune in text.runes) {
    final c = String.fromCharCode(rune);
    final digit = _cnDigit[c];
    if (digit != null) {
      if (digit == 0) {
        zeroSeen = true;
        number = -1;
      } else {
        if (number >= 0 && !prevWasUnit) return null; // e.g. "三四" ambiguous
        number = digit;
        digitFollowsUnit = prevWasUnit;
      }
      prevWasUnit = false;
      continue;
    }
    final small = _cnSmallUnit[c];
    if (small != null) {
      final n = number < 0 ? (small == 10 ? 1 : -1) : number;
      if (n < 0) return null;
      section += BigInt.from(n * small);
      number = -1;
      lastUnit = small;
      zeroSeen = false;
      prevWasUnit = true;
      continue;
    }
    if (c == '万' || c == '亿') {
      final big = c == '万' ? BigInt.from(10000) : BigInt.from(100000000);
      if (number > 0) section += BigInt.from(number);
      if (section == BigInt.zero && total == BigInt.zero) return null;
      if (c == '亿') {
        total = (total + section) * big;
      } else {
        total += section * big;
      }
      section = BigInt.zero;
      number = -1;
      lastUnit = c == '万' ? 10000 : 100000000;
      zeroSeen = false;
      prevWasUnit = true;
      continue;
    }
    return null;
  }
  if (number > 0) {
    if (digitFollowsUnit && !zeroSeen && lastUnit >= 100) {
      section += BigInt.from(number) * BigInt.from(lastUnit ~/ 10);
    } else {
      section += BigInt.from(number);
    }
  }
  return total + section;
}

final class _AmountHit {
  const _AmountHit(this.money, this.start, this.end, this.strength);
  final Money money;
  final int start;
  final int end;

  /// 3 = currency/unit marker, 2 = chinese with unit/verb, 1 = bare number.
  final int strength;
}

const String _numPattern = r'(?<int>\d{1,3}(?:,\d{3})+|\d+)(?:\.(?<frac>\d+))?';
const String _cnNumChars = '零〇一二两三四五六七八九十百千万亿壹贰叁肆伍陆柒捌玖拾佰仟';

/// Place/object suffix characters that negate `角`/`毛` currency interpretation
/// (e.g. `五角场`, `三角洲`, `五角星`, `八角笼`, `三角肌`, `毛衣`, `毛巾`, `毛肚`).
const String _nonCurrencyJiaoMaoSuffix =
    '场星洲形度架楼院落色演币票衣巾毯线笔刷肚豆血虫病雨利肌笼亭裤桂香椒桌椅柜塔门街巷路桥镇村湾湖山园寺店馆厅房包饼酥糖';
const String _nonCurrencyJiaoMaoPrefix = '牛羊猪鸡鸭鹅眉眼嘴墙桌衣羽绒皮主配死广直锐钝视号第';

const String _nonCurrencyBigUnitTail =
    r'(?:步|卡|大卡|千卡|焦|米|公里|千米|字|人|粉丝|阅读|播放|赞|次|个|份|吨|斤|克|毫克|升|毫升|平|平米|岁|年|天|小时|分钟|里|瓦|度|像素|帧|伴|强)';

final RegExp _arabicMultiplierPattern = RegExp(
  '(?<int>\\d{1,3}(?:,\\d{3})+|\\d+)(?:\\.(?<frac>\\d+))?\\s*(?<mult>万|千)(?:(?:\\s*(?<subQian>\\d)\\s*千(?:\\s*(?<subBai>\\d)(?![\\d.]))?)|(?:\\s*(?:零|0)\\s*(?<zeroTail>\\d{1,3})(?![\\d.]))|(?:\\s*(?<subInt>\\d)(?![\\d.])))?(?:\\s*(?:元|块|圆|RMB|rmb|CNY))?(?!\\s*$_nonCurrencyBigUnitTail)',
);

final List<RegExp> _arabicAmountPatterns = [
  // 18.5元 / 18块5 / 18元5角3分 / 9块零5分 / 9块半 / 8,500元
  RegExp(
    '$_numPattern\\s*(?:元|块|圆|RMB|rmb|CNY)(?:(?<half>半)|(?:零|0)\\s*(?<zfen>\\d|[一二两三四五六七八九])\\s*分?|(?<jiao>\\d)(?:毛|角)?(?!\\d)(?:(?<fen>\\d)分?)?)?',
  ),
  // ¥18.5
  RegExp('[¥￥]\\s*$_numPattern'),
  // 9毛5 / 9毛 / 5角 (guarded against place/noun suffixes like 5角星)
  RegExp(
    '(?<![\\d.$_nonCurrencyJiaoMaoPrefix])(?<jiao>\\d)\\s*(?:毛|角)(?:(?<fen>\\d)分?)?(?![$_nonCurrencyJiaoMaoSuffix])',
  ),
];

final RegExp _cnUnitAmount = RegExp(
  '(?<cn>[$_cnNumChars]+)\\s*(?:元|块|圆)(?:(?<half>半)|(?:零|〇)\\s*(?<zfen>[一二两三四五六七八九]|\\d)\\s*分?|(?<cjiao>[一二两三四五六七八九])(?:毛|角)?(?:(?<cfen>[一二两三四五六七八九])分?)?)?',
);
final RegExp _cnJiaoAmount = RegExp(
  '(?<![$_nonCurrencyJiaoMaoPrefix])(?<cjiao>[一二两三四五六七八九])\\s*(?:毛|角)(?:(?<cfen>[一二两三四五六七八九])分?)?(?![$_nonCurrencyJiaoMaoSuffix])',
);
final RegExp _cnVerbAmount = RegExp(
  '(?:花了|花费|付了|付款|收了|收到|共计|一共|总共|合计|消费)\\s*(?<cn>[$_cnNumChars]{1,12})(?![$_cnNumChars个份杯件次斤瓶袋盒包张本支台只条位天小分钟年月日号人])',
);
final RegExp _cnCompoundMultiplierAmount = RegExp(
  '(?<!第)(?<cn>[一二两三四五六七八九十壹贰叁肆伍陆柒捌玖拾][$_cnNumChars]*[百佰千仟万亿][$_cnNumChars]*)(?![$_cnNumChars个份杯件次斤公斤克米公里步卡字人岁天年号楼层瓶袋盒包张本支台只条位晚小分钟月日周期点时粉丝度瓦平里伴强])',
);
final RegExp _verbBareArabic = RegExp(
  '(?:花了|花费|付了|付款|支付|刷了|刷卡|消费|收了|收到|转到|转入|转账|转出|转了|提现|还款|还了|充值|充了|充|红包)\\s*(?<int>\\d{1,3}(?:,\\d{3})+|\\d+)(?:\\.(?<frac>\\d{1,2}))?(?![\\d.]|\\s*(?:个|份|杯|件|次|斤|公斤|kg|KG|g|克|km|公里|折|%|岁|天|人|号|楼|层|瓶|袋|盒|包|张|本|支|台|只|条|位|晚|分钟|小时|年|月|日|周|期|点|时|:|：|万|千|亿))',
);
final RegExp _bareArabic = RegExp(
  r'(?<![\d.,])(?<int>\d{1,3}(?:,\d{3})+|\d+)(?:\.(?<frac>\d{1,2}))?(?![\d.]|\s*(?:个|份|杯|件|次|斤|公斤|kg|KG|g|克|km|公里|折|%|岁|天|人|号|楼|层|瓶|袋|盒|包|张|本|支|台|只|条|位|晚|分钟|小时|年|月|日|周|期|点|时|:|：|万|千|亿))',
);

BigInt? _arabicUnits(String? intPart, String? fracPart) {
  if (intPart == null) return BigInt.zero;
  final cleanedInt = intPart.replaceAll(',', '');
  if (cleanedInt.length > 11) return null;
  final text = (fracPart == null || fracPart.isEmpty)
      ? cleanedInt
      : '$cleanedInt.$fracPart';
  try {
    return DecimalValue.parse(
      text,
    ).unitsAt(Money.ledgerScale, rounding: RoundingMode.halfUp);
  } on Failure {
    return null;
  }
}

Money? _positiveMoney(BigInt? units) {
  if (units == null || units <= BigInt.zero) return null;
  if (units > maxSmartBillAmountMinor) return null;
  return Money.minor(units);
}

/// Upper bound for any single parsed bill (`88,888,888,888.00`).
final BigInt maxSmartBillAmountMinor = BigInt.parse('8888888888800');

String? _group(RegExpMatch m, String name) {
  try {
    return m.namedGroup(name);
  } on ArgumentError {
    return null;
  }
}

int _digitOrCn(String? raw) {
  if (raw == null || raw.isEmpty) return 0;
  return int.tryParse(raw) ?? (_cnDigit[raw] ?? 0);
}

BigInt? _multiplierUnits(
  String? intPart,
  String? fracPart,
  String mult, {
  String? subInt,
  String? subQian,
  String? subBai,
  String? zeroTail,
}) {
  if (intPart == null) return null;
  final cleanedInt = intPart.replaceAll(',', '');
  if (cleanedInt.length > 9) return null;
  final text = (fracPart == null || fracPart.isEmpty)
      ? cleanedInt
      : '$cleanedInt.$fracPart';
  final scaleBoost = mult == '万' ? 6 : 5; // 10000 * 100 or 1000 * 100
  try {
    var units = DecimalValue.parse(
      text,
    ).unitsAt(scaleBoost, rounding: RoundingMode.halfUp);
    if (fracPart == null || fracPart.isEmpty) {
      if (mult == '万' && subQian != null && subQian.isNotEmpty) {
        final q = int.tryParse(subQian) ?? 0;
        final b = int.tryParse(subBai ?? '') ?? 0;
        units += BigInt.from(q * 100000 + b * 10000);
      } else if (zeroTail != null && zeroTail.isNotEmpty) {
        final z = int.tryParse(zeroTail) ?? 0;
        units += BigInt.from(z * 100);
      } else if (subInt != null && subInt.isNotEmpty) {
        final sub = int.tryParse(subInt) ?? 0;
        // "3万5" = +5000 yuan = +500000 minor; "2千5" = +500 yuan = +50000 minor
        units += BigInt.from(sub) * BigInt.from(mult == '万' ? 100000 : 10000);
      }
    }
    return units;
  } on Failure {
    return null;
  }
}

_AmountHit? _findAmount(String work) {
  // 0. Arabic numerals with 万/千 multiplier (e.g. "3.5万", "3.5万元", "2千5", "1万2千5").
  for (final m in _arabicMultiplierPattern.allMatches(work)) {
    final units = _multiplierUnits(
      _group(m, 'int'),
      _group(m, 'frac'),
      _group(m, 'mult')!,
      subInt: _group(m, 'subInt'),
      subQian: _group(m, 'subQian'),
      subBai: _group(m, 'subBai'),
      zeroTail: _group(m, 'zeroTail'),
    );
    final money = _positiveMoney(units);
    if (money != null) return _AmountHit(money, m.start, m.end, 3);
  }
  // 1. Arabic numerals with unit or currency marker.
  for (var i = 0; i < _arabicAmountPatterns.length; i++) {
    for (final m in _arabicAmountPatterns[i].allMatches(work)) {
      BigInt? units;
      if (i == 2) {
        final jiao = int.parse(_group(m, 'jiao')!);
        final fen = int.tryParse(_group(m, 'fen') ?? '') ?? 0;
        units = BigInt.from(jiao * 10 + fen);
      } else {
        units = _arabicUnits(_group(m, 'int'), _group(m, 'frac'));
        if (units != null && i == 0 && _group(m, 'frac') == null) {
          if (_group(m, 'half') == '半') {
            units += BigInt.from(50);
          } else if (_group(m, 'zfen') != null) {
            units += BigInt.from(_digitOrCn(_group(m, 'zfen')));
          } else {
            final jiao = int.tryParse(_group(m, 'jiao') ?? '') ?? 0;
            final fen = int.tryParse(_group(m, 'fen') ?? '') ?? 0;
            units += BigInt.from(jiao * 10 + fen);
          }
        }
      }
      final money = _positiveMoney(units);
      if (money != null) return _AmountHit(money, m.start, m.end, 3);
    }
  }
  // 2. Chinese numerals with unit, verb-attached Arabic/Chinese, then standalone 角/毛.
  for (final m in _cnUnitAmount.allMatches(work)) {
    final yuan = parseChineseInteger(_group(m, 'cn')!);
    if (yuan == null) continue;
    int subMinor = 0;
    if (_group(m, 'half') == '半') {
      subMinor = 50;
    } else if (_group(m, 'zfen') != null) {
      subMinor = _digitOrCn(_group(m, 'zfen'));
    } else {
      final jiao = _cnDigit[_group(m, 'cjiao') ?? ''] ?? 0;
      final fen = _cnDigit[_group(m, 'cfen') ?? ''] ?? 0;
      subMinor = jiao * 10 + fen;
    }
    final money = _positiveMoney(
      yuan * BigInt.from(100) + BigInt.from(subMinor),
    );
    if (money != null) return _AmountHit(money, m.start, m.end, 2);
  }
  for (final m in _cnVerbAmount.allMatches(work)) {
    final cn = _group(m, 'cn')!;
    final yuan = parseChineseInteger(cn);
    final money = _positiveMoney(yuan == null ? null : yuan * BigInt.from(100));
    if (money != null) {
      final cnStart = m.end - cn.length;
      return _AmountHit(money, cnStart, m.end, 2);
    }
  }
  for (final m in _cnCompoundMultiplierAmount.allMatches(work)) {
    final cn = _group(m, 'cn')!;
    final yuan = parseChineseInteger(cn);
    final money = _positiveMoney(yuan == null ? null : yuan * BigInt.from(100));
    if (money != null) {
      return _AmountHit(money, m.start, m.end, 2);
    }
  }
  for (final m in _verbBareArabic.allMatches(work)) {
    final intStr = _group(m, 'int')!;
    final fracStr = _group(m, 'frac');
    final money = _positiveMoney(_arabicUnits(intStr, fracStr));
    if (money != null) {
      final numLen = intStr.length + (fracStr == null ? 0 : fracStr.length + 1);
      return _AmountHit(money, m.end - numLen, m.end, 2);
    }
  }
  final hasBareArabicCandidate = _bareArabic.hasMatch(work);
  for (final m in _cnJiaoAmount.allMatches(work)) {
    if (hasBareArabicCandidate && m.start > 0) {
      final prevChar = work[m.start - 1];
      if ('买炒炖卤煮放加'.contains(prevChar)) continue;
    }
    final jiao = _cnDigit[_group(m, 'cjiao')!] ?? 0;
    final fen = _cnDigit[_group(m, 'cfen') ?? ''] ?? 0;
    final money = _positiveMoney(BigInt.from(jiao * 10 + fen));
    if (money != null) return _AmountHit(money, m.start, m.end, 2);
  }
  // 3. Bare arabic number (e.g. "包子8.5微信").
  for (final m in _bareArabic.allMatches(work)) {
    final money = _positiveMoney(
      _arabicUnits(_group(m, 'int'), _group(m, 'frac')),
    );
    if (money != null) return _AmountHit(money, m.start, m.end, 1);
  }
  return null;
}

// ---------------------------------------------------------------------------
// Relative time
// ---------------------------------------------------------------------------

final RegExp _dayWordPattern = RegExp(r'大前天|前天|昨天|昨日|今天|今日|刚才|刚刚');
final RegExp _periodWordPattern = RegExp(
  r'今早|今晨|今晚|昨早|昨晚|昨夜|前晚|早上|早晨|上午|中午|下午|傍晚|晚上|夜里|凌晨',
);
final RegExp _hourPattern = RegExp(
  r'(?<h>\d{1,2}|[零一二两三四五六七八九十]{1,3})\s*[点时](?:\s*(?<half>半|一刻|三刻)|\s*(?<m>\d{1,2}|[零一二三四五六七八九十]{1,3})\s*分?)?',
);
final RegExp _clockPattern = RegExp(
  r'(?<![\d.])(?<h>\d{1,2})[:：](?<m>\d{2})(?!\d)',
);
final RegExp _datePattern = RegExp(r'(?<mo>\d{1,2})月(?<d>\d{1,2})[日号]');
final RegExp _mealWordPattern = RegExp(r'早饭|早餐|午饭|午餐|中饭|晚饭|晚餐|夜宵|宵夜');

int? _smallNumber(String raw) {
  final asInt = int.tryParse(raw);
  if (asInt != null) return asInt;
  return parseChineseInteger(raw)?.toInt();
}

final class _TimeResult {
  _TimeResult(this.ms, this.explicit, this.spans);
  final int ms;
  final bool explicit;
  final List<(int, int)> spans;
}

_TimeResult _resolveTime(String text, int nowMs) {
  final now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  final spans = <(int, int)>[];
  var dayOffset = 0;
  var hasDay = false;
  DateTime? explicitDate;

  final dayMatch = _dayWordPattern.firstMatch(text);
  if (dayMatch != null) {
    spans.add((dayMatch.start, dayMatch.end));
    switch (dayMatch.group(0)) {
      case '大前天':
        dayOffset = -3;
      case '前天':
        dayOffset = -2;
      case '昨天':
      case '昨日':
        dayOffset = -1;
      default:
        dayOffset = 0;
    }
    hasDay = dayMatch.group(0) != '刚才' && dayMatch.group(0) != '刚刚';
  }

  final dateMatch = _datePattern.firstMatch(text);
  if (dateMatch != null) {
    final mo = int.parse(dateMatch.namedGroup('mo')!);
    final d = int.parse(dateMatch.namedGroup('d')!);
    if (mo >= 1 && mo <= 12 && d >= 1 && d <= 31) {
      var candidate = DateTime(now.year, mo, d, now.hour, now.minute);
      if (candidate.month == mo && candidate.day == d) {
        if (candidate.isAfter(now.add(const Duration(days: 1)))) {
          candidate = DateTime(now.year - 1, mo, d, now.hour, now.minute);
        }
        explicitDate = candidate;
        spans.add((dateMatch.start, dateMatch.end));
      }
    }
  }

  String? period;
  final periodMatch = _periodWordPattern.firstMatch(text);
  if (periodMatch != null) {
    period = periodMatch.group(0);
    spans.add((periodMatch.start, periodMatch.end));
    if (period!.startsWith('昨')) {
      dayOffset = -1;
      hasDay = true;
    } else if (period.startsWith('前')) {
      dayOffset = -2;
      hasDay = true;
    } else if (period.startsWith('今')) {
      hasDay = true;
    }
  }

  int? hour;
  var minute = 0;
  final clock = _clockPattern.firstMatch(text);
  if (clock != null) {
    final h = int.parse(clock.namedGroup('h')!);
    final m = int.parse(clock.namedGroup('m')!);
    if (h <= 23 && m <= 59) {
      hour = h;
      minute = m;
      spans.add((clock.start, clock.end));
    }
  }
  if (hour == null) {
    for (final hm in _hourPattern.allMatches(text)) {
      final h = _smallNumber(hm.namedGroup('h')!);
      if (h == null || h > 24) continue;
      var mi = 0;
      final half = hm.namedGroup('half');
      if (half == '半') {
        mi = 30;
      } else if (half == '一刻') {
        mi = 15;
      } else if (half == '三刻') {
        mi = 45;
      } else if (hm.namedGroup('m') != null) {
        mi = _smallNumber(hm.namedGroup('m')!) ?? 0;
        if (mi > 59) mi = 0;
      }
      hour = h == 24 ? 0 : h;
      minute = mi;
      spans.add((hm.start, hm.end));
      break;
    }
  }

  if (hour != null && period != null) {
    final isAfternoon = RegExp(r'下午|傍晚|晚|夜').hasMatch(period);
    final isNight = period == '夜里';
    if (period == '中午') {
      if (hour <= 2) hour += 12;
    } else if (isAfternoon && hour < 12 && !(isNight && hour <= 4)) {
      hour += 12;
    }
  }

  var explicit = hour != null || explicitDate != null || hasDay;
  if (hour == null && period != null) {
    hour = switch (period) {
      '今早' || '今晨' || '昨早' || '早上' || '早晨' => 8,
      '上午' => 10,
      '中午' => 12,
      '下午' => 15,
      '傍晚' => 18,
      '凌晨' => 2,
      _ => 20,
    };
  }
  if (hour == null && (hasDay && dayOffset != 0 || explicitDate != null)) {
    final meal = _mealWordPattern.firstMatch(text)?.group(0);
    hour = switch (meal) {
      '早饭' || '早餐' => 8,
      '午饭' || '午餐' || '中饭' => 12,
      '晚饭' || '晚餐' => 19,
      '夜宵' || '宵夜' => 22,
      _ => null,
    };
  }

  final baseDay = explicitDate ?? now.add(Duration(days: dayOffset));
  if (hour == null && minute == 0 && !explicit) {
    return _TimeResult(nowMs, false, spans);
  }
  final resolved = DateTime(
    baseDay.year,
    baseDay.month,
    baseDay.day,
    hour ?? now.hour,
    hour == null ? now.minute : minute,
  );
  explicit = true;
  return _TimeResult(resolved.millisecondsSinceEpoch, explicit, spans);
}

// ---------------------------------------------------------------------------
// Direction
// ---------------------------------------------------------------------------

final RegExp _transferCue = RegExp(
  r'转到|转入到|转账到|转存到|转存|还款到|还信用卡|信用卡还款|还花呗|还白条|还[^\n，,。0-9]{1,10}(?:信用卡|贷记卡|花呗|白条)|提现到|提现至|零钱提现|转入余额宝|转入零钱通|充值到',
);
final RegExp _expenseOverrideCue = RegExp(
  r'(?:还|付|交|扣|扣收|支付|偿还)[^\n，,。]{0,10}利息|(?:房贷|车贷|贷款|信用卡|分期|借款|花呗|白条|借呗|微粒贷|网贷|透支|逾期)利息|利息(?:支出|扣款|费用)|罚息|(?:垫付|先垫|先付|代付|花了|付了|支付)[^\n，,。]{0,10}报销|(?:发|包|随|送)[^\n，,。]{0,8}红包|给[^\n，,。]{0,8}发(?:工资|薪水|薪资|奖金|红包)|发(?:工资|薪水|薪资|奖金)[^\n，,。]{0,6}给(?!我|自己|本人)|退回[^\n，,。]{0,10}给(?!我|自己|本人)',
);
final RegExp _incomeCue = RegExp(
  r'收款(?!方|人|码)|收到|收入|工资|薪水|薪资|奖金|年终奖|入账|到账|退回|退款|返现|报销款|收红包|红包收|利息|分红|赚了|进账|卖了|卖出',
);

int _detectNlpDirection(String text) {
  if (_expenseOverrideCue.hasMatch(text)) return RecordType.expense;
  if (_transferCue.hasMatch(text)) return RecordType.transfer;
  if (_incomeCue.hasMatch(text)) return RecordType.income;
  return RecordType.expense;
}

final RegExp _expenseVerbCue = RegExp(r'花了|花费|买了|买|付了|付款|支付|刷了|刷卡|消费|支出|缴费|交了');

// ---------------------------------------------------------------------------
// Assets & categories
// ---------------------------------------------------------------------------

const List<String> _assetHintTokens = [
  '微信零钱',
  '零钱通',
  '微信',
  '支付宝',
  '花呗',
  '余额宝',
  '白条',
  '云闪付',
  '数字人民币',
  '现金',
  '招商银行',
  '招行',
  '工商银行',
  '工行',
  '建设银行',
  '建行',
  '农业银行',
  '农行',
  '中国银行',
  '中行',
  '交通银行',
  '交行',
  '邮储银行',
  '邮储',
  '中信银行',
  '光大银行',
  '浦发银行',
  '民生银行',
  '兴业银行',
  '平安银行',
  '广发银行',
  '信用卡',
  '储蓄卡',
  '银行卡',
];

const Map<String, List<String>> _assetAliases = {
  '招行': ['招商', '招行'],
  '招商银行': ['招商', '招行'],
  '工行': ['工商', '工行'],
  '工商银行': ['工商', '工行'],
  '建行': ['建设', '建行'],
  '建设银行': ['建设', '建行'],
  '农行': ['农业', '农行'],
  '农业银行': ['农业', '农行'],
  '中行': ['中国银行', '中行'],
  '中国银行': ['中国银行', '中行'],
  '交行': ['交通银行', '交行'],
  '交通银行': ['交通银行', '交行'],
  '邮储': ['邮储', '邮政'],
  '邮储银行': ['邮储', '邮政'],
  '微信': ['微信', '零钱'],
  '微信零钱': ['微信', '零钱'],
  '零钱通': ['零钱通'],
  '支付宝': ['支付宝'],
};

final class _AssetHit {
  const _AssetHit(this.name, this.start, this.end, {this.ambiguous = false});
  final String name;
  final int start;
  final int end;
  final bool ambiguous;
}

final RegExp _nonCardTailPrefixInNlp = RegExp(
  r'(?:取餐|取件|提货|核销|排队|叫号|桌|座位|手机|电话|客服|订单|单|流水|凭证)(?:号|码|编号)?\s*$',
);

bool _isCreditLikeLabel(String label) =>
    label.contains('信用') ||
    label.contains('贷记') ||
    label.contains('花呗') ||
    label.contains('白条');

bool _isDebitLikeLabel(String label) =>
    label.contains('储蓄') || label.contains('借记') || label.contains('工资卡');

List<_AssetHit> _findAssetHits(String text, List<String> assetNames) {
  final lower = text.toLowerCase();
  final hits = <_AssetHit>[];
  bool overlaps(int s, int e) => hits.any((h) => s < h.end && e > h.start);

  final sortedNames =
      assetNames
          .map((n) => n.trim())
          .where((n) => n.isNotEmpty)
          .toSet()
          .toList()
        ..sort((a, b) => b.length.compareTo(a.length));
  for (final name in sortedNames) {
    final nameLower = name.toLowerCase();
    var from = 0;
    while (true) {
      final idx = lower.indexOf(nameLower, from);
      if (idx < 0) break;
      from = idx + name.length;
      if (!overlaps(idx, idx + name.length)) {
        hits.add(_AssetHit(name, idx, idx + name.length));
      }
    }
  }

  for (final token in _assetHintTokens) {
    var from = 0;
    while (true) {
      final idx = lower.indexOf(token.toLowerCase(), from);
      if (idx < 0) break;
      // Extend "招行卡" / "工行储蓄卡" / "招行信用卡" spans BEFORE resolving aliases
      // so debit vs credit qualifiers disambiguate cleanly.
      var end = idx + token.length;
      final tail = RegExp(
        r'^(?:储蓄卡|信用卡|借记卡|贷记卡|工资卡|银行卡|零钱包|钱包|卡)',
      ).firstMatch(text.substring(end));
      if (tail != null) end += tail.end;
      from = end;
      if (overlaps(idx, end)) continue;

      final rawSpan = text.substring(idx, end);
      final wantsCredit = _isCreditLikeLabel(rawSpan);
      final wantsDebit = _isDebitLikeLabel(rawSpan);
      final aliases = _assetAliases[token] ?? [token];
      final matchingNames = <String>[];
      // Iterate longest-first (`sortedNames`) to match `matchFundingAssetByHint`.
      for (final name in sortedNames) {
        final ln = name.toLowerCase();
        if (ln.contains('零钱通') && token != '零钱通') continue;
        final aliasHit =
            aliases.any((a) => ln.contains(a.toLowerCase())) ||
            ln.contains(token.toLowerCase());
        if (!aliasHit) continue;
        if (wantsCredit && _isDebitLikeLabel(name)) continue;
        if (wantsCredit && !_isCreditLikeLabel(name)) continue;
        if (wantsDebit && _isCreditLikeLabel(name)) continue;
        matchingNames.add(name);
      }

      String? mapped;
      var isAmbiguous = false;
      if (matchingNames.isNotEmpty) {
        final exact = matchingNames
            .where((n) => n.toLowerCase() == rawSpan.toLowerCase())
            .firstOrNull;
        if (exact != null) {
          mapped = exact;
        } else if (wantsDebit) {
          final debitFiltered = matchingNames.where(_isDebitLikeLabel).toList();
          if (debitFiltered.isNotEmpty) {
            mapped = debitFiltered.first;
            isAmbiguous = debitFiltered.length > 1;
          } else {
            mapped = matchingNames.first;
            isAmbiguous = matchingNames.length > 1;
          }
        } else {
          mapped = matchingNames.first;
          isAmbiguous = matchingNames.length > 1;
        }
      }
      hits.add(_AssetHit(mapped ?? rawSpan, idx, end, ambiguous: isAmbiguous));
    }
  }

  for (final tailNo in RegExp(r'尾号\s*(\d{4})(?!\d)').allMatches(text)) {
    if (overlaps(tailNo.start, tailNo.end)) continue;
    final prefix = text.substring(0, tailNo.start);
    if (_nonCardTailPrefixInNlp.hasMatch(prefix)) continue;
    final digits = tailNo.group(1)!;
    final tailMatches = sortedNames.where((n) => n.contains(digits)).toList();
    // Only pre-bind a name when unique; if >= 2 cards in `assetNames` share the
    // same tail, emit an empty hint (`assetHint == null`) with `ambiguous: true`
    // (`P1-3.2`). When 0 `assetNames` contain the digits, emit `尾号XXXX` with
    // `ambiguous: true` so `ti_bank_card` lookup can still prefill without auto-confirming.
    final resolvedTailName = tailMatches.length == 1
        ? tailMatches.single
        : (tailMatches.isEmpty ? '尾号$digits' : '');
    hits.add(
      _AssetHit(
        resolvedTailName,
        tailNo.start,
        tailNo.end,
        ambiguous: tailMatches.length != 1,
      ),
    );
    break;
  }

  hits.sort((a, b) => a.start.compareTo(b.start));
  return hits;
}

final class _ResolvedColloquialTransfer {
  const _ResolvedColloquialTransfer({
    this.fromAsset,
    this.toAsset,
    this.fromAmbiguous = false,
    this.toAmbiguous = false,
  });
  final String? fromAsset;
  final String? toAsset;
  final bool fromAmbiguous;
  final bool toAmbiguous;
}

final RegExp _externalThirdPartyExpenseCue = RegExp(
  r'(?:交|付|缴)(?:房租|水电|电费|水费|燃气|物业|学费|押金|货款|定金)|买[^\s，,。0-9]{1,8}',
);

bool _hasExternalThirdPartyPayee(
  String textWithoutAmountSpaces,
  List<_AssetHit> assetHits,
) {
  if (_externalThirdPartyExpenseCue.hasMatch(textWithoutAmountSpaces)) {
    return true;
  }
  final payeePattern = RegExp(
    r'(?:给|付给|转给|打给|汇给)\s*(?!我|自己|本人)([^\s，,。；;0-9]{1,10})',
  );
  for (final m in payeePattern.allMatches(textWithoutAmountSpaces)) {
    final targetSpanStart = m.start;
    final targetSpanEnd = m.end;
    final overlapsAsset = assetHits.any(
      (h) => targetSpanStart < h.end && targetSpanEnd > h.start,
    );
    if (overlapsAsset) continue;
    final who = (m.group(1) ?? '').trim();
    if (who.isEmpty) continue;
    if (RegExp(
      r'^(?:信用卡|储蓄卡|借记卡|贷记卡|银行卡|工资卡|花呗|白条|余额宝|零钱通|微信|支付宝|现金|卡|账户)',
    ).hasMatch(who)) {
      continue;
    }
    return true;
  }
  return false;
}

_ResolvedColloquialTransfer? _resolveColloquialTransfer(
  String textWithoutAmountSpaces,
  List<_AssetHit> assetHits,
  bool hasExplicitTransferCue,
) {
  if (_expenseOverrideCue.hasMatch(textWithoutAmountSpaces)) {
    return null;
  }
  if (_hasExternalThirdPartyPayee(textWithoutAmountSpaces, assetHits)) {
    return null;
  }
  if (assetHits.length >= 2) {
    final h0 = assetHits[0];
    final h1 = assetHits[1];
    if (h0.name != h1.name) {
      final before0 = textWithoutAmountSpaces.substring(0, h0.start);
      final between = textWithoutAmountSpaces.substring(h0.end, h1.start);
      final after1 = textWithoutAmountSpaces.substring(h1.end);

      final hasSourcePrepBefore0 = RegExp(
        r'(?:从|用|拿|把|将|由|通过)\s*$',
      ).hasMatch(before0);
      final hasTargetPrepBefore0 = RegExp(r'(?:给|向|往)\s*$').hasMatch(before0);

      // 1. Target-first repay / top-up:
      //    "招行信用卡还款3500从招行储蓄卡扣", "给招行信用卡还款3500用招行储蓄卡"
      if (!hasSourcePrepBefore0 &&
          (RegExp(
                r'(?:还款|还账|还|充值|充入|充|转入|存入)[\s,，、；;的]*(?:从|用|拿|由|通过)\s*$',
              ).hasMatch(between) ||
              (hasTargetPrepBefore0 &&
                  RegExp(r'[\s,，、；;]*(?:从|用|拿|由|通过)\s*$').hasMatch(between)))) {
        return _ResolvedColloquialTransfer(
          fromAsset: h1.name,
          toAsset: h0.name,
          fromAmbiguous: h1.ambiguous,
          toAmbiguous: h0.ambiguous,
        );
      }

      // 2. Source-first "把" transfer:
      //    "把余额宝的500转微信", "把微信零钱800提现到招行卡"
      if (RegExp(r'(?:把|将)\s*$').hasMatch(before0) &&
          RegExp(
            r'(?:转到|转入到|转账到|转存到|转入|转给|转账|转|提现到|提现至|提现|充到|充入|充值|充|存到|存入|存|还给|还)',
          ).hasMatch('$between $after1')) {
        return _ResolvedColloquialTransfer(
          fromAsset: h0.name,
          toAsset: h1.name,
          fromAmbiguous: h0.ambiguous,
          toAmbiguous: h1.ambiguous,
        );
      }

      // 3. Source-first preposition repay / top-up / transfer:
      //    "用招行储蓄卡还招行信用卡3500", "拿微信给零钱通充200", "从工行卡转2000到建行卡"
      if (hasSourcePrepBefore0 &&
          (RegExp(
                r'^[\s,，、；;：:→\-—]*(?:的|里|里的)?[\s,，、；;]*(?:还|还款|还款到|还给|转到|转入到|转账到|转存到|转入|转出到|转给|转账|转|提现到|提现至|提现|充到|充值到|充值给|划转到)\s*(?:到|至|入|给|进)?\s*$',
              ).hasMatch(between) ||
              (RegExp(r'^[\s,，、；;]*(?:给|向|往)\s*$').hasMatch(between) &&
                  RegExp(
                    r'^\s*(?:充|充值|转|转入|转账|存|存入|还|还款)',
                  ).hasMatch(after1)))) {
        return _ResolvedColloquialTransfer(
          fromAsset: h0.name,
          toAsset: h1.name,
          fromAmbiguous: h0.ambiguous,
          toAmbiguous: h1.ambiguous,
        );
      }

      // 4. Direct forward transfer between two accounts (supports ASR commas):
      //    "招行储蓄卡转零钱通1000", "招行储蓄卡，还招行信用卡3500"
      if (RegExp(
        r'^[\s,，、；;：:→\-—]*(?:的|里|里的)?[\s,，、；;：:→\-—]*(?:转到|转入到|转账到|转存到|转出到|转入|转出|转给|转账|转存|转|提现到|提现至|提现|充值到|充到|充入|划转到|划转|存到|存入|还款到|还款|还)\s*(?:到|至|入|给|进)?\s*$',
      ).hasMatch(between)) {
        return _ResolvedColloquialTransfer(
          fromAsset: h0.name,
          toAsset: h1.name,
          fromAmbiguous: h0.ambiguous,
          toAmbiguous: h1.ambiguous,
        );
      }
    }
  }

  if (!hasExplicitTransferCue) return null;
  if (assetHits.isEmpty) return const _ResolvedColloquialTransfer();

  final cue = _transferCue.firstMatch(textWithoutAmountSpaces);
  final cueIdx = cue?.start ?? 0;
  final after = assetHits.where((h) => h.start >= cueIdx).toList();
  final before = assetHits.where((h) => h.start < cueIdx).toList();
  final toHit = after.isNotEmpty ? after.first : null;
  final fromHit = before.isNotEmpty
      ? before.first
      : assetHits.where((h) => h.name != toHit?.name).firstOrNull;
  return _ResolvedColloquialTransfer(
    fromAsset: fromHit?.name,
    toAsset: toHit?.name,
    fromAmbiguous: fromHit?.ambiguous ?? false,
    toAmbiguous: toHit?.ambiguous ?? false,
  );
}

const Map<String, String> _categorySynonyms = {
  '早饭': '早餐',
  '午饭': '午餐',
  '中饭': '午餐',
  '晚饭': '晚餐',
  '宵夜': '夜宵',
  '打车': '打车',
  '地铁': '地铁',
  '买菜': '买菜',
  '水果': '水果',
  '零食': '零食',
  '房租': '房租',
};

String? _inferCategoryKeyword(String text, int recordType) {
  if (recordType == RecordType.income) {
    if (RegExp(r'工资|薪水|薪资|代发').hasMatch(text)) return '工资';
    if (RegExp(r'奖金|年终').hasMatch(text)) return '奖金';
    if (RegExp(r'红包').hasMatch(text)) return '收红包';
    return null;
  }
  if (recordType == RecordType.transfer) return null;
  if (RegExp(
    r'早饭|早餐|午饭|午餐|中饭|晚饭|晚餐|夜宵|宵夜|包子|煎饼|油条|豆浆|面条|米粉|米线|饺子|外卖|奶茶|咖啡|瑞幸|星巴克|麦当劳|肯德基|火锅|烧烤|吃饭|聚餐|餐',
  ).hasMatch(text)) {
    return '餐饮';
  }
  if (RegExp(r'打车|地铁|公交|滴滴|高铁|火车|动车|机票|飞机|加油|停车|出租|单车|交通').hasMatch(text)) {
    return '交通';
  }
  if (RegExp(r'零食|饮料|薯片|雪糕').hasMatch(text)) return '零食';
  if (RegExp(r'纸巾|洗发|牙膏|日用').hasMatch(text)) return '日用品';
  if (RegExp(r'超市|买菜|菜市场|水果|淘宝|京东|拼多多|衣服|鞋|购物').hasMatch(text)) {
    return '购物';
  }
  if (RegExp(r'话费|流量|宽带').hasMatch(text)) return '话费';
  if (RegExp(r'电影|游戏|KTV|ktv|演唱会|会员').hasMatch(text)) return '娱乐';
  if (RegExp(r'医院|药|门诊|挂号|体检').hasMatch(text)) return '医疗';
  if (RegExp(r'健身|球|游泳|跑步|运动').hasMatch(text)) return '运动';
  if (RegExp(r'房租|水费|电费|燃气|物业|水电').hasMatch(text)) return '生活居家';
  if (RegExp(r'发红包|红包').hasMatch(text)) return '发红包';
  return null;
}

(String?, int, int) _findCategoryHint(
  String text,
  List<String> categoryNames,
  int recordType,
) {
  final lower = text.toLowerCase();
  final names =
      categoryNames
          .map((n) => n.trim())
          .where((n) => n.isNotEmpty)
          .toSet()
          .toList()
        ..sort((a, b) => b.length.compareTo(a.length));
  for (final name in names) {
    final idx = lower.indexOf(name.toLowerCase());
    if (idx >= 0) return (name, idx, idx + name.length);
  }
  for (final entry in _categorySynonyms.entries) {
    final idx = text.indexOf(entry.key);
    if (idx >= 0 && names.contains(entry.value)) {
      return (entry.value, -1, -1);
    }
  }
  return (_inferCategoryKeyword(text, recordType), -1, -1);
}

// ---------------------------------------------------------------------------
// Remark cleanup
// ---------------------------------------------------------------------------

final RegExp _fillerPattern = RegExp(
  r'花了|花费|付了|付款|支付了|支付|刷了|刷卡|消费了|消费|一共|总共|共计|合计|收到了|收到|收款|入账|到账|转到|转入到|转账到|转存到|还款到|提现到|充值到|通过|使用|块钱|元钱|人民币',
);

String _cleanRemark(String text) {
  var out = text
      .replaceAll(_fillerPattern, ' ')
      .replaceAll(RegExp(r'[，,。.!！?？;；:：、|()（）\[\]【】\s]+'), ' ')
      .trim();
  final onlyParticles = RegExp(r'^(?:了|的|用|在|给|和|是|钱|去|从)+$');
  final edges = RegExp(r'^(?:用|在|给|从)+|(?:了|的)+$');
  final parts = out
      .split(' ')
      .where((p) => !onlyParticles.hasMatch(p))
      .map((p) => p.replaceAll(edges, '').trim())
      .where((p) => p.isNotEmpty)
      .toList(growable: false);
  out = parts.join(' ');
  if (out.length > 60) out = out.substring(0, 60);
  return out;
}

String _blank(String text, Iterable<(int, int)> spans, {String fill = '|'}) {
  final chars = text.split('');
  for (final (s, e) in spans) {
    if (s < 0 || e <= s) continue;
    for (var i = s; i < e && i < chars.length; i++) {
      chars[i] = fill;
    }
  }
  return chars.join();
}

final RegExp _transferRemarkNoisePattern = RegExp(
  r'转账|转入|转出|转存|转给|转|提现|还款|还账|还给|还|充值|充入|充|扣款|扣|把|将|拿|到|至',
);

/// Offline colloquial Chinese bill parser (decision 7).
///
/// Examples: `"早饭包子8.5微信"`, `"昨天早饭买煎饼微信花了9块5"`,
/// `"三十二块八 打车"`, `"收到工资8,500元"`, `"从招行转到余额宝500"`.
/// Returns `null` when no positive amount can be extracted. All amounts are
/// exact `Money` (`BigInt` minor units, zero `double`, `ADR-011`).
SmartBillParseResult? parseNaturalLanguageBill(
  String input, {
  required int nowMs,
  List<String> categoryNames = const [],
  List<String> assetNames = const [],
}) {
  final text = input.replaceAll('\r\n', '\n').replaceAll('\n', ' ').trim();
  if (text.isEmpty || text.length > 2000) return null;

  final time = _resolveTime(text, nowMs);
  // Card-tail digits are never amounts.
  final tailSpans = [
    for (final m in RegExp(r'尾号\s*\d{4}').allMatches(text)) (m.start, m.end),
  ];
  final amountWork = _blank(text, [...time.spans, ...tailSpans]);
  final amount = _findAmount(amountWork);
  if (amount == null) return null;

  final baseDirection = _detectNlpDirection(text);
  final assetHits = _findAssetHits(
    _blank(text, [(amount.start, amount.end)]),
    assetNames,
  );
  final textWithoutAmountSpaces = _blank(text, [
    (amount.start, amount.end),
    ...time.spans,
  ], fill: ' ');
  final hasExternalPayee = _hasExternalThirdPartyPayee(
    textWithoutAmountSpaces,
    assetHits,
  );
  final resolvedTransfer = hasExternalPayee
      ? null
      : _resolveColloquialTransfer(
          textWithoutAmountSpaces,
          assetHits,
          baseDirection == RecordType.transfer,
        );
  final recordType = resolvedTransfer != null
      ? RecordType.transfer
      : (hasExternalPayee && baseDirection == RecordType.transfer
            ? RecordType.expense
            : baseDirection);

  String? assetHint;
  String? toAssetHint;
  var assetAmbiguous = false;
  var toAssetAmbiguous = false;
  if (recordType == RecordType.transfer) {
    final fromRaw = resolvedTransfer?.fromAsset;
    final toRaw = resolvedTransfer?.toAsset;
    assetHint = (fromRaw == null || fromRaw.isEmpty) ? null : fromRaw;
    toAssetHint = (toRaw == null || toRaw.isEmpty) ? null : toRaw;
    assetAmbiguous = resolvedTransfer?.fromAmbiguous ?? false;
    toAssetAmbiguous = resolvedTransfer?.toAmbiguous ?? false;
  } else if (assetHits.isNotEmpty) {
    assetHint = assetHits.first.name.isEmpty ? null : assetHits.first.name;
    assetAmbiguous = assetHits.first.ambiguous;
  }

  final (categoryHint, catStart, catEnd) = _findCategoryHint(
    _blank(text, [(amount.start, amount.end)]),
    categoryNames,
    recordType,
  );

  // Remark: drop amount, time words, and booked asset tokens; keep the rest.
  final strippedAssetHits =
      (recordType != RecordType.transfer &&
          hasExternalPayee &&
          assetHits.isNotEmpty)
      ? <_AssetHit>[assetHits.first]
      : assetHits;
  final baseSpans = <(int, int)>[
    (amount.start, amount.end),
    ...time.spans,
    for (final h in strippedAssetHits) (h.start, h.end),
  ];
  final dayAll = [
    for (final m in _dayWordPattern.allMatches(text)) (m.start, m.end),
    for (final m in _periodWordPattern.allMatches(text)) (m.start, m.end),
    for (final m in RegExp(r'从').allMatches(text)) (m.start, m.end),
  ];
  var remarkRaw = _blank(text, [...baseSpans, ...dayAll]);
  if (recordType == RecordType.transfer) {
    remarkRaw = remarkRaw.replaceAll(_transferRemarkNoisePattern, ' ');
  }
  var remark = _cleanRemark(remarkRaw);
  final mealSpans = [
    for (final m in _mealWordPattern.allMatches(text)) (m.start, m.end),
  ];
  if (mealSpans.isNotEmpty) {
    final withoutMeal = _cleanRemark(
      _blank(text, [...baseSpans, ...dayAll, ...mealSpans]),
    );
    if (withoutMeal.isNotEmpty) remark = withoutMeal;
  }
  if (catStart >= 0) {
    final withoutCat = _cleanRemark(
      _blank(text, [...baseSpans, ...dayAll, ...mealSpans, (catStart, catEnd)]),
    );
    if (withoutCat.isNotEmpty) remark = withoutCat;
  }
  if (remark.isEmpty && categoryHint != null) remark = categoryHint;

  final hasDirectionCue =
      recordType == RecordType.transfer ||
      _transferCue.hasMatch(text) ||
      _incomeCue.hasMatch(text) ||
      _expenseVerbCue.hasMatch(text);
  final effectiveStrength =
      recordType == RecordType.transfer &&
          assetHint != null &&
          toAssetHint != null &&
          amount.strength < 2
      ? 2
      : amount.strength;
  final confidence =
      effectiveStrength >= 2 &&
          (hasDirectionCue || assetHint != null || categoryHint != null)
      ? SmartBillConfidence.high
      : (effectiveStrength >= 2 || assetHint != null || categoryHint != null)
      ? SmartBillConfidence.medium
      : SmartBillConfidence.low;

  return SmartBillParseResult(
    recordType: recordType,
    money: amount.money,
    recordTimeMs: time.ms,
    hasExplicitTime: time.explicit,
    assetHint: assetHint,
    toAssetHint: toAssetHint,
    categoryHint: categoryHint,
    remark: remark,
    confidence: confidence,
    rawText: input.trim(),
    assetAmbiguous: assetAmbiguous,
    toAssetAmbiguous: toAssetAmbiguous,
  );
}

// ---------------------------------------------------------------------------
// AI request / response (multi-protocol chat / messages / generateContent)
// ---------------------------------------------------------------------------

/// Builds chat messages asking for strict JSON bills, optionally appending
/// sanitized [customPrompt] user bookkeeping preferences without weakening
/// JSON schema or `BigInt` zero-`double` rules.
List<Map<String, String>> buildAiBillParserMessages(
  String text, {
  required int nowMs,
  List<String> categoryNames = const [],
  List<String> assetNames = const [],
  String customPrompt = '',
}) {
  final now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  String two(int v) => v.toString().padLeft(2, '0');
  final nowText =
      '${now.year}-${two(now.month)}-${two(now.day)} ${two(now.hour)}:${two(now.minute)}';
  final system = StringBuffer()
    ..writeln('你是记账助手。把用户提供的真实已成交支付通知、银行动账短信、小票或口语记账文本解析为 JSON。')
    ..writeln('只输出 JSON，不要任何解释。格式：')
    ..writeln(
      '{"bills":[{"type":"expense|income|transfer","amount":"18.50","discount":"0.00",'
      '"time":"YYYY-MM-DD HH:mm","category":"分类名","account":"付款账户","toAccount":"转入账户",'
      '"remark":"商户或备注"}]}',
    )
    ..writeln(
      '严禁将非真实资金变动的消息误判为账单：若内容为卡包/会员/积分/消费圈/农场通知、'
      '优惠券/返现券/立减金/红包待领待用或到期失效提醒（如“无门槛5元红包今晚失效”“消费返现券即将到期”）、'
      '满减抽奖促销广告、待付款/未成交订单、周期经营汇总、出账还款提醒或普通聊天消息，必须严格输出 {"bills":[]}。',
    )
    ..writeln('金额必须是带两位小数的字符串，且大于 0；无法确定的字段留空字符串。')
    ..writeln('当前时间：$nowText');
  if (categoryNames.isNotEmpty) {
    system.writeln('可选分类：${categoryNames.take(80).join('、')}');
  }
  if (assetNames.isNotEmpty) {
    system.writeln('可选账户：${assetNames.take(40).join('、')}');
  }
  final trimmedCustom = truncateRunes(
    customPrompt.trim(),
    maxAiCustomPromptLength,
  );
  if (trimmedCustom.isNotEmpty) {
    system
      ..writeln('用户补充记账习惯偏好（仅用于分类、账户选择与备注归类参考，严禁违背上方 JSON 格式与非账单过滤规则）：')
      ..writeln(trimmedCustom);
  }
  return [
    {'role': 'system', 'content': system.toString().trim()},
    {'role': 'user', 'content': text.trim()},
  ];
}

final RegExp _aiThinkingBlockPattern = RegExp(
  r'<(?:think|thinking|thought)\b[^>]*>[\s\S]*?</(?:think|thinking|thought)>',
  caseSensitive: false,
);
final RegExp _aiUnclosedLeadingThinkPattern = RegExp(
  r'^\s*<(?:think|thinking|thought)\b[^>]*>',
  caseSensitive: false,
);
final RegExp _aiCodeFencePattern = RegExp(r'```(?:json|JSON)?\s*([\s\S]*?)```');

/// Strips `<think>...</think>` reasoning blocks and extracts the outermost
/// balanced `{...}` or `[...]` JSON payload using a string-aware scanner (`P1-7`).
String? _extractBalancedAiJsonSlice(String rawContent) {
  var cleaned = rawContent.replaceAll(_aiThinkingBlockPattern, '').trim();
  if (_aiUnclosedLeadingThinkPattern.hasMatch(cleaned)) {
    final closeTag = RegExp(
      r'</(?:think|thinking|thought)>',
      caseSensitive: false,
    ).firstMatch(cleaned);
    if (closeTag != null) {
      cleaned = cleaned.substring(closeTag.end).trim();
    }
  }
  final fenceMatch = _aiCodeFencePattern.firstMatch(cleaned);
  if (fenceMatch != null) {
    final fenced = fenceMatch.group(1)?.trim() ?? '';
    if (fenced.startsWith('{') || fenced.startsWith('[')) {
      cleaned = fenced;
    }
  }

  final n = cleaned.length;
  for (var start = 0; start < n; start++) {
    final open = cleaned[start];
    if (open != '{' && open != '[') continue;
    final stack = <String>[open == '{' ? '}' : ']'];
    var inStr = false;
    var i = start + 1;
    while (i < n && stack.isNotEmpty) {
      final ch = cleaned[i];
      if (inStr) {
        if (ch == r'\') {
          i += 2;
          continue;
        }
        if (ch == '"') {
          inStr = false;
        }
        i++;
        continue;
      }
      if (ch == '"') {
        inStr = true;
      } else if (ch == '{') {
        stack.add('}');
      } else if (ch == '[') {
        stack.add(']');
      } else if (ch == '}' || ch == ']') {
        if (stack.last != ch) {
          break;
        }
        stack.removeLast();
        if (stack.isEmpty) {
          return cleaned.substring(start, i + 1);
        }
      }
      i++;
    }
  }
  return null;
}

bool _isJsonNumberStart(String s, int i) {
  final c = s.codeUnitAt(i);
  if (c >= 0x30 && c <= 0x39) return true;
  if (c == 0x2D /* - */ && i + 1 < s.length) {
    final next = s.codeUnitAt(i + 1);
    return next >= 0x30 && next <= 0x39;
  }
  return false;
}

bool _isJsonNumberChar(int codeUnit) =>
    (codeUnit >= 0x30 && codeUnit <= 0x39) ||
    codeUnit == 0x2E /* . */ ||
    codeUnit == 0x65 /* e */ ||
    codeUnit == 0x45 /* E */ ||
    codeUnit == 0x2B /* + */ ||
    codeUnit == 0x2D /* - */;

/// Lexical JSON state machine that wraps every bare JSON numeric value literal
/// outside string literals in double quotes **before** `jsonDecode` (`ADR-011`,
/// `P2-4`).
///
/// - Never mutates characters inside `"..."` JSON string literals (even when a
///   remark contains escaped `\"price\":19.99`);
/// - Catches Unicode-escaped keys such as `{"\u0061mount": 19.99}` because all
///   non-string numeric value tokens are quoted prior to `jsonDecode` (zero `double`).
String quoteJsonNumericLiterals(String jsonText) {
  final out = StringBuffer();
  final n = jsonText.length;
  var inString = false;
  var i = 0;

  while (i < n) {
    final ch = jsonText[i];
    if (inString) {
      if (ch == r'\' && i + 1 < n) {
        out.write(jsonText.substring(i, i + 2));
        i += 2;
        continue;
      }
      if (ch == '"') {
        inString = false;
      }
      out.write(ch);
      i++;
      continue;
    }

    if (ch == '"') {
      inString = true;
      out.write(ch);
      i++;
      continue;
    }

    if (_isJsonNumberStart(jsonText, i)) {
      var end = i + 1;
      while (end < n && _isJsonNumberChar(jsonText.codeUnitAt(end))) {
        end++;
      }
      final numToken = jsonText.substring(i, end);
      if (RegExp(
        r'^-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?$',
      ).hasMatch(numToken)) {
        out
          ..write('"')
          ..write(numToken)
          ..write('"');
        i = end;
        continue;
      }
    }

    out.write(ch);
    i++;
  }
  return out.toString();
}

/// Expands scientific notation (e.g. `"1.5e2"` -> `"150"`, `"5E-2"` -> `"0.05"`)
/// into an exact plain decimal string using pure integer string shifting (`zero double`).
String? _expandExactDecimalOrScientific(String rawToken) {
  var s = rawToken.trim().replaceAll(',', '');
  if (s.startsWith('+')) s = s.substring(1).trim();
  if (s.isEmpty) return null;
  if (RegExp(r'^\d+(?:\.\d+)?$').hasMatch(s)) return s;

  final sci = RegExp(r'^(\d+)(?:\.(\d+))?[eE]([+-]?\d+)$').firstMatch(s);
  if (sci == null) return null;
  final intPart = sci.group(1)!;
  final fracPart = sci.group(2) ?? '';
  final exp = int.tryParse(sci.group(3)!);
  if (exp == null || exp.abs() > 20) return null;

  final digits = '$intPart$fracPart';
  final pointIndex = intPart.length + exp;
  String expanded;
  if (pointIndex <= 0) {
    expanded = '0.${'0' * (-pointIndex)}$digits';
  } else if (pointIndex >= digits.length) {
    expanded = '$digits${'0' * (pointIndex - digits.length)}';
  } else {
    expanded =
        '${digits.substring(0, pointIndex)}.${digits.substring(pointIndex)}';
  }
  return expanded;
}

/// Cleans currency symbols/codes (`$18.50`, `¥20`, `HK$80`, `USD 12.50`) and
/// scientific notation on an AI-returned amount field (`zero double`).
(String?, bool, String?) _normalizeAiMoneyField(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return (null, false, null);
  final detectedCurr = detectExplicitPaymentCurrency(text);
  var isNegative = false;
  if (text.startsWith('-')) {
    isNegative = true;
    text = text.substring(1).trim();
  } else if (text.startsWith('+')) {
    text = text.substring(1).trim();
  }
  text = text
      .replaceAll(
        RegExp(
          r'^(?:HK\$|US\$|JP¥|CN¥|[¥￥$€£]|人民币|美元|港币|港元|欧元|英镑|日元|CNY|RMB|USD|HKD|EUR|GBP|JPY|CAD|AUD|SGD)\s*',
          caseSensitive: false,
        ),
        '',
      )
      .replaceAll(
        RegExp(
          r'\s*(?:元|圆|人民币|美元|港币|港元|欧元|英镑|日元|CNY|RMB|USD|HKD|EUR|GBP|JPY|CAD|AUD|SGD)$',
          caseSensitive: false,
        ),
        '',
      )
      .trim();
  if (text.startsWith('-')) {
    isNegative = true;
    text = text.substring(1).trim();
  } else if (text.startsWith('+')) {
    text = text.substring(1).trim();
  }
  final plainDecimal = _expandExactDecimalOrScientific(text);
  return (plainDecimal, isNegative, detectedCurr);
}

int _aiRecordType(Object? raw) {
  final v = raw?.toString().trim().toLowerCase() ?? '';
  switch (v) {
    case '1':
    case 'income':
    case '收入':
      return RecordType.income;
    case '2':
    case 'transfer':
    case '转账':
      return RecordType.transfer;
    default:
      return RecordType.expense;
  }
}

/// Parses an OpenAI/Claude/Gemini/Ollama model reply into validated bills.
///
/// Numeric JSON amounts are lexically re-quoted **before** `jsonDecode` so they
/// never pass through `double`; each amount is validated by `parseUrlMoney` (`> 0`,
/// `<= 88888888888.00`). Invalid items are skipped; throws
/// `Failure(FailureCode.validation)` when no valid bill remains.
List<SmartBillParseResult> parseAiBillJsonResponse(
  String content, {
  required int nowMs,
  String? sourceInputText,
}) {
  final slice = _extractBalancedAiJsonSlice(content);
  if (slice == null) {
    throw const Failure(FailureCode.validation, 'AI 返回内容不是有效 JSON');
  }
  final body = quoteJsonNumericLiterals(slice);

  final Object? decoded;
  try {
    decoded = jsonDecode(body);
  } on FormatException {
    throw const Failure(FailureCode.validation, 'AI 返回内容不是有效 JSON');
  }

  final List<Object?> items;
  if (decoded is List) {
    items = decoded;
  } else if (decoded is Map) {
    final nested = decoded['bills'] ?? decoded['items'] ?? decoded['records'];
    items = nested is List ? nested : [decoded];
  } else {
    items = const [];
  }

  String? str(Map item, List<String> keys) {
    for (final k in keys) {
      final v = item[k];
      if (v == null) continue;
      final s = v.toString().trim();
      if (s.isNotEmpty) return s;
    }
    return null;
  }

  final out = <SmartBillParseResult>[];
  for (final item in items) {
    if (item is! Map) continue;
    final rawAmountText = str(item, const [
      'amount',
      'money',
      'total',
      'price',
    ]);
    if (rawAmountText == null) continue;
    final (cleanAmount, hadNeg, amountCurr) = _normalizeAiMoneyField(
      rawAmountText,
    );
    if (cleanAmount == null) continue;
    var type = _aiRecordType(item['type'] ?? item['recordType']);
    if (hadNeg && item['type'] == null && item['recordType'] == null) {
      type = RecordType.expense;
    }
    final Money money;
    try {
      money = parseUrlMoney(cleanAmount, fieldLabel: '金额');
    } on Failure {
      continue;
    }
    Money? discount;
    final discountText = str(item, const ['discount']);
    if (discountText != null) {
      final (cleanDisc, discNeg, _) = _normalizeAiMoneyField(discountText);
      if (cleanDisc != null && !discNeg) {
        try {
          final d = parseUrlMoney(cleanDisc, fieldLabel: '优惠', allowZero: true);
          if (!d.isZero && d.units <= money.units) discount = d;
        } on Failure {
          discount = null;
        }
      }
    }
    String? explicitCurr;
    final rawCurrField = str(item, const ['currency', 'currencyCode']);
    if (rawCurrField != null) {
      explicitCurr =
          detectExplicitPaymentCurrency('$rawCurrField 1') ??
          (RegExp(r'^[A-Za-z]{3}$').hasMatch(rawCurrField)
              ? rawCurrField.toUpperCase()
              : null);
    }
    explicitCurr ??= amountCurr;

    var timeMs = nowMs;
    var explicitTime = false;
    final timeText = str(item, const ['time', 'datetime', 'date']);
    if (timeText != null) {
      try {
        final parsed = parseUrlDateTimeMs(timeText);
        if (parsed != null) {
          timeMs = parsed;
          explicitTime = true;
        }
      } on Failure {
        timeMs = nowMs;
      }
    }
    final assetHint = str(item, const [
      'account',
      'asset',
      'from',
      'fromAccount',
    ]);
    final toAssetHint = str(item, const ['toAccount', 'toAsset', 'to']);
    final categoryHint = str(item, const ['category', 'cate']);
    final remark = str(item, const ['remark', 'note', 'merchant']) ?? '';
    final cleanSummaryText =
        (sourceInputText != null && sourceInputText.trim().isNotEmpty)
        ? sourceInputText.trim()
        : [
            if (remark.isNotEmpty) remark,
            if (categoryHint != null) categoryHint,
            if (assetHint != null) assetHint,
            if (explicitCurr != null)
              '$explicitCurr ${money.decimal}'
            else
              money.decimal,
          ].join(' ');
    out.add(
      SmartBillParseResult(
        recordType: type,
        money: money,
        discount: discount,
        recordTimeMs: timeMs,
        hasExplicitTime: explicitTime,
        assetHint: assetHint,
        toAssetHint: toAssetHint,
        categoryHint: categoryHint,
        remark: remark,
        confidence: SmartBillConfidence.high,
        rawText: cleanSummaryText,
        source: 'ai',
        explicitCurrency: explicitCurr,
      ),
    );
  }
  if (out.isEmpty) {
    throw const Failure(FailureCode.validation, 'AI 返回内容中没有可识别的有效账单');
  }
  return out;
}
