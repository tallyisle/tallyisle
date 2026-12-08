import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/failure.dart';
import '../domain/rules/ocr_bill_rules.dart' show buildSilentMono16kWavBytes;

/// Canonical MethodChannel name for cross-platform speech STT and 16kHz WAV capture.
const String speechChannelName = 'com.tallyisle/speech';

/// Honest capability snapshot for native on-device / system streaming STT.
final class SpeechSttCapability {
  const SpeechSttCapability({
    required this.supported,
    required this.permissionGranted,
    required this.offlineAvailable,
    required this.statusLabel,
  });

  const SpeechSttCapability.unsupported([this.statusLabel = '当前平台支持配置自定义语音接口'])
    : supported = false,
      permissionGranted = false,
      offlineAvailable = false;

  factory SpeechSttCapability.fromMap(Map<Object?, Object?> map) {
    final supported = map['supported'] == true;
    if (!supported) {
      final rawLabel = (map['statusLabel'] as String?)?.trim();
      return SpeechSttCapability.unsupported(
        rawLabel != null && rawLabel.isNotEmpty ? rawLabel : '当前平台支持配置自定义语音接口',
      );
    }
    final granted = map['permissionGranted'] == true;
    final offline = map['offlineAvailable'] != false;
    final rawLabel = (map['statusLabel'] as String?)?.trim();
    return SpeechSttCapability(
      supported: true,
      permissionGranted: granted,
      offlineAvailable: offline,
      statusLabel: rawLabel != null && rawLabel.isNotEmpty
          ? rawLabel
          : (granted ? '系统语音识别就绪' : '需要授予麦克风与语音权限'),
    );
  }

  final bool supported;
  final bool permissionGranted;
  final bool offlineAvailable;
  final String statusLabel;
}

/// Honest capability snapshot for native `16kHz 16-bit mono WAV` microphone capture.
final class WavCaptureCapability {
  const WavCaptureCapability({
    required this.supported,
    required this.permissionGranted,
    required this.statusLabel,
  });

  const WavCaptureCapability.unsupported([this.statusLabel = '当前环境未检测到可用录音工具'])
    : supported = false,
      permissionGranted = false;

  factory WavCaptureCapability.fromMap(Map<Object?, Object?> map) {
    final supported = map['supported'] == true;
    if (!supported) {
      final rawLabel = (map['statusLabel'] as String?)?.trim();
      return WavCaptureCapability.unsupported(
        rawLabel != null && rawLabel.isNotEmpty ? rawLabel : '当前环境未检测到可用录音工具',
      );
    }
    final granted = map['permissionGranted'] == true;
    final rawLabel = (map['statusLabel'] as String?)?.trim();
    return WavCaptureCapability(
      supported: true,
      permissionGranted: granted,
      statusLabel: rawLabel != null && rawLabel.isNotEmpty
          ? rawLabel
          : (granted ? '麦克风录音就绪' : '需要授予麦克风权限'),
    );
  }

  final bool supported;
  final bool permissionGranted;
  final String statusLabel;
}

/// Error emitted asynchronously during a streaming speech recognition session.
final class SpeechErrorEvent {
  const SpeechErrorEvent({required this.code, required this.message});

  factory SpeechErrorEvent.fromPayload(Object? raw) {
    if (raw is Map) {
      final code = (raw['code'] as String?)?.trim() ?? 'SPEECH_ERROR';
      final msg = (raw['message'] as String?)?.trim() ?? '语音识别未完成，请重试';
      return SpeechErrorEvent(
        code: code.isEmpty ? 'SPEECH_ERROR' : code,
        message: msg.isEmpty ? '语音识别未完成，请重试' : msg,
      );
    }
    final text = raw?.toString().trim() ?? '';
    return SpeechErrorEvent(
      code: 'SPEECH_ERROR',
      message: text.isEmpty ? '语音识别未完成，请重试' : text,
    );
  }

  final String code;
  final String message;
}

/// Cross-platform boundary (`com.tallyisle/speech`) supporting:
/// 1. Native streaming STT (`getCapability`, `startListening`, `stopListening`, `cancelListening`);
/// 2. Cross-platform `16kHz 16-bit mono WAV` capture (`getWavCaptureCapability`,
///    `startWavRecording`, `stopWavRecording`, `cancelWavRecording`) for custom HTTP STT.
abstract interface class SpeechBridge {
  Stream<String> get onSpeechPartial;
  Stream<String> get onSpeechFinal;
  Stream<SpeechErrorEvent> get onSpeechError;

  Future<SpeechSttCapability> getCapability();

  Future<bool> requestMicrophonePermission();

  Future<bool> startListening({String locale = 'zh-CN'});

  Future<void> stopListening();

  Future<void> cancelListening();

  Future<WavCaptureCapability> getWavCaptureCapability();

  Future<bool> startWavRecording();

  Future<Uint8List> stopWavRecording();

  Future<void> cancelWavRecording();

  Future<void> dispose();
}

bool _isOhosPlatform(bool? override) =>
    !kIsWeb && (override ?? (defaultTargetPlatform.name == 'ohos'));

/// Creates the platform-appropriate [SpeechBridge].
SpeechBridge createSpeechBridge({bool? isOhosOverride}) {
  if (!kIsWeb) {
    final isOhos = _isOhosPlatform(isOhosOverride);
    if (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux ||
        isOhos) {
      return MethodChannelSpeechBridge(isOhosOverride: isOhosOverride);
    }
  }
  return InMemorySpeechBridge(
    sttCapability: const SpeechSttCapability.unsupported(),
    wavCapability: const WavCaptureCapability.unsupported(),
  );
}

/// Native `MethodChannel('com.tallyisle/speech')` implementation.
final class MethodChannelSpeechBridge implements SpeechBridge {
  MethodChannelSpeechBridge({MethodChannel? channel, bool? isOhosOverride})
    : _channel = channel ?? const MethodChannel(speechChannelName),
      _isOhosOverride = isOhosOverride {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  final MethodChannel _channel;
  final bool? _isOhosOverride;

  final StreamController<String> _partialController =
      StreamController<String>.broadcast(sync: true);
  final StreamController<String> _finalController =
      StreamController<String>.broadcast(sync: true);
  final StreamController<SpeechErrorEvent> _errorController =
      StreamController<SpeechErrorEvent>.broadcast(sync: true);

  bool get _isMobileOrOhos {
    if (kIsWeb) return false;
    if (_isOhosPlatform(_isOhosOverride)) return true;
    return defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
  }

  SpeechSttCapability get _defaultSttCapability => _isMobileOrOhos
      ? const SpeechSttCapability(
          supported: true,
          permissionGranted: false,
          offlineAvailable: true,
          statusLabel: '系统语音识别可用',
        )
      : const SpeechSttCapability.unsupported();

  WavCaptureCapability get _defaultWavCapability => const WavCaptureCapability(
    supported: true,
    permissionGranted: false,
    statusLabel: '支持麦克风录音',
  );

  @override
  Stream<String> get onSpeechPartial => _partialController.stream;

  @override
  Stream<String> get onSpeechFinal => _finalController.stream;

  @override
  Stream<SpeechErrorEvent> get onSpeechError => _errorController.stream;

  String _extractText(Object? args) {
    if (args is Map) {
      return (args['text'] as String?)?.trim() ?? '';
    }
    return args?.toString().trim() ?? '';
  }

  Future<Object?> _handleNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'onSpeechPartial':
        final text = _extractText(call.arguments);
        if (text.isNotEmpty && !_partialController.isClosed) {
          _partialController.add(text);
        }
        return true;
      case 'onSpeechFinal':
        final text = _extractText(call.arguments);
        if (!_finalController.isClosed) {
          _finalController.add(text);
        }
        return true;
      case 'onSpeechError':
        if (!_errorController.isClosed) {
          _errorController.add(SpeechErrorEvent.fromPayload(call.arguments));
        }
        return true;
      default:
        return null;
    }
  }

  @override
  Future<SpeechSttCapability> getCapability() async {
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'getCapability',
      );
      if (raw == null) return _defaultSttCapability;
      return SpeechSttCapability.fromMap(raw);
    } on MissingPluginException {
      return _defaultSttCapability;
    } on PlatformException {
      return _defaultSttCapability;
    }
  }

  @override
  Future<bool> requestMicrophonePermission() async {
    try {
      final granted = await _channel.invokeMethod<bool>('requestPermission');
      return granted ?? true;
    } on MissingPluginException {
      return true;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> startListening({String locale = 'zh-CN'}) async {
    try {
      final ok = await _channel.invokeMethod<bool>('startListening', {
        'locale': locale,
      });
      return ok ?? false;
    } on MissingPluginException {
      throw const Failure(
        FailureCode.unsupportedCapability,
        '当前平台未接入端侧语音识别，请在识别设置中配置自定义语音接口',
      );
    } on PlatformException catch (e) {
      throw Failure(
        e.code == 'PERMISSION_DENIED'
            ? FailureCode.permissionDenied
            : FailureCode.unsupportedCapability,
        e.message?.trim().isNotEmpty == true
            ? e.message!.trim()
            : '无法启动系统语音识别，请检查麦克风权限',
      );
    }
  }

  @override
  Future<void> stopListening() async {
    try {
      await _channel.invokeMethod<void>('stopListening');
    } on MissingPluginException {
      // No-op when detached.
    } on PlatformException {
      // Ignore stop race.
    }
  }

  @override
  Future<void> cancelListening() async {
    try {
      await _channel.invokeMethod<void>('cancelListening');
    } on MissingPluginException {
      // No-op when detached.
    } on PlatformException {
      // Ignore cancel race.
    }
  }

  @override
  Future<WavCaptureCapability> getWavCaptureCapability() async {
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'getWavCaptureCapability',
      );
      if (raw == null) return _defaultWavCapability;
      return WavCaptureCapability.fromMap(raw);
    } on MissingPluginException {
      return _defaultWavCapability;
    } on PlatformException {
      return const WavCaptureCapability.unsupported();
    }
  }

  @override
  Future<bool> startWavRecording() async {
    try {
      final ok = await _channel.invokeMethod<bool>('startWavRecording');
      return ok ?? false;
    } on MissingPluginException {
      throw const Failure(
        FailureCode.unsupportedCapability,
        '当前环境不支持麦克风录音，请改用文本输入',
      );
    } on PlatformException catch (e) {
      throw Failure(
        e.code == 'PERMISSION_DENIED'
            ? FailureCode.permissionDenied
            : FailureCode.unsupportedCapability,
        e.message?.trim().isNotEmpty == true
            ? e.message!.trim()
            : '无法启动麦克风录音，请检查系统录音权限或音频设备',
      );
    }
  }

  @override
  Future<Uint8List> stopWavRecording() async {
    try {
      final raw = await _channel.invokeMethod<Object?>('stopWavRecording');
      if (raw is Uint8List) return raw;
      if (raw is List<int>) return Uint8List.fromList(raw);
      throw const Failure(FailureCode.validation, '未采集到有效录音数据，请按住说话稍长一些');
    } on MissingPluginException {
      throw const Failure(FailureCode.unsupportedCapability, '当前环境不支持麦克风录音');
    } on PlatformException catch (e) {
      throw Failure(
        FailureCode.validation,
        e.message?.trim().isNotEmpty == true
            ? e.message!.trim()
            : '结束录音未完成，请重试',
      );
    }
  }

  @override
  Future<void> cancelWavRecording() async {
    try {
      await _channel.invokeMethod<void>('cancelWavRecording');
    } on MissingPluginException {
      // No-op when detached.
    } on PlatformException {
      // Ignore cancel race.
    }
  }

  @override
  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    await _partialController.close();
    await _finalController.close();
    await _errorController.close();
  }
}

/// Deterministic in-memory [SpeechBridge] for widget and unit tests.
final class InMemorySpeechBridge implements SpeechBridge {
  InMemorySpeechBridge({
    this.sttCapability = const SpeechSttCapability(
      supported: true,
      permissionGranted: true,
      offlineAvailable: true,
      statusLabel: '系统语音识别就绪',
    ),
    this.wavCapability = const WavCaptureCapability(
      supported: true,
      permissionGranted: true,
      statusLabel: '麦克风录音就绪',
    ),
    Uint8List? sampleWavBytes,
    this.permissionDeniedMessage,
  }) : sampleWavBytes = sampleWavBytes ?? buildSilentMono16kWavBytes();

  SpeechSttCapability sttCapability;
  WavCaptureCapability wavCapability;
  Uint8List sampleWavBytes;
  String? permissionDeniedMessage;

  bool isListening = false;
  bool isRecordingWav = false;
  int requestPermissionCount = 0;
  int startListeningCount = 0;
  int stopListeningCount = 0;
  int cancelListeningCount = 0;
  int startWavCount = 0;
  int stopWavCount = 0;
  int cancelWavCount = 0;
  String? autoFinalTranscriptOnStop;
  Future<bool> Function()? onRequestPermission;

  final StreamController<String> _partialController =
      StreamController<String>.broadcast(sync: true);
  final StreamController<String> _finalController =
      StreamController<String>.broadcast(sync: true);
  final StreamController<SpeechErrorEvent> _errorController =
      StreamController<SpeechErrorEvent>.broadcast(sync: true);

  void emitPartial(String text) {
    if (!_partialController.isClosed) {
      _partialController.add(text);
    }
  }

  void emitFinal(String text) {
    isListening = false;
    if (!_finalController.isClosed) {
      _finalController.add(text);
    }
  }

  void emitError(String code, String message) {
    isListening = false;
    if (!_errorController.isClosed) {
      _errorController.add(SpeechErrorEvent(code: code, message: message));
    }
  }

  @override
  Stream<String> get onSpeechPartial => _partialController.stream;

  @override
  Stream<String> get onSpeechFinal => _finalController.stream;

  @override
  Stream<SpeechErrorEvent> get onSpeechError => _errorController.stream;

  @override
  Future<SpeechSttCapability> getCapability() async => sttCapability;

  @override
  Future<bool> requestMicrophonePermission() async {
    requestPermissionCount++;
    if (onRequestPermission != null) {
      return onRequestPermission!();
    }
    return permissionDeniedMessage == null;
  }

  @override
  Future<bool> startListening({String locale = 'zh-CN'}) async {
    if (permissionDeniedMessage != null) {
      throw Failure(FailureCode.permissionDenied, permissionDeniedMessage!);
    }
    if (!sttCapability.supported) {
      throw Failure(
        FailureCode.unsupportedCapability,
        sttCapability.statusLabel,
      );
    }
    startListeningCount++;
    isListening = true;
    return true;
  }

  @override
  Future<void> stopListening() async {
    stopListeningCount++;
    final pending = autoFinalTranscriptOnStop;
    isListening = false;
    if (pending != null && !_finalController.isClosed) {
      _finalController.add(pending);
    }
  }

  @override
  Future<void> cancelListening() async {
    cancelListeningCount++;
    isListening = false;
  }

  @override
  Future<WavCaptureCapability> getWavCaptureCapability() async => wavCapability;

  @override
  Future<bool> startWavRecording() async {
    if (permissionDeniedMessage != null) {
      throw Failure(FailureCode.permissionDenied, permissionDeniedMessage!);
    }
    if (!wavCapability.supported) {
      throw Failure(
        FailureCode.unsupportedCapability,
        wavCapability.statusLabel,
      );
    }
    startWavCount++;
    isRecordingWav = true;
    return true;
  }

  @override
  Future<Uint8List> stopWavRecording() async {
    stopWavCount++;
    isRecordingWav = false;
    return sampleWavBytes;
  }

  @override
  Future<void> cancelWavRecording() async {
    cancelWavCount++;
    isRecordingWav = false;
  }

  @override
  Future<void> dispose() async {
    isListening = false;
    isRecordingWav = false;
    await _partialController.close();
    await _finalController.close();
    await _errorController.close();
  }
}
