import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../data/automation/auto_bill_service.dart';
import '../../data/automation/mcp_server_service.dart';
import '../../data/automation/ocr_service.dart';
import '../../data/automation/url_scheme_service.dart';
import '../../data/automation/widget_snapshot_service.dart';
import '../../domain/rules/auto_map_rules.dart';
import '../../domain/rules/mcp_rules.dart';
import '../../domain/rules/ocr_bill_rules.dart';
import '../../domain/rules/smart_bill_nlp_rules.dart';
import '../../platform/app_widgets.dart';
import '../../platform/auto_bill_bridge.dart';
import '../../platform/files.dart';
import '../../platform/speech_bridge.dart';
import '../security/app_lock_providers.dart';

final appWidgetBridgeProvider = Provider<AppWidgetBridge>((ref) {
  final bridge = createAppWidgetBridge();
  ref.onDispose(() => unawaited(bridge.dispose()));
  return bridge;
});

final autoBillBridgeProvider = Provider<AutoBillBridge>((ref) {
  final bridge = createAutoBillBridge();
  ref.onDispose(() => unawaited(bridge.dispose()));
  return bridge;
});

final speechBridgeProvider = Provider<SpeechBridge>((ref) {
  final bridge = createSpeechBridge();
  ref.onDispose(() => unawaited(bridge.dispose()));
  return bridge;
});

final ocrFileAccessProvider = Provider<FileAccess>((ref) => const FileAccess());

final ocrHttpClientFactoryProvider = Provider<HttpClient Function()?>(
  (ref) => null,
);

/// Optional user-enabled multi-protocol AI client (never called unless the
/// user enables `AiBillParserConfig`).
final aiBillParserClientProvider = Provider<AiBillParserClient>((ref) {
  final clientFactory = ref.watch(ocrHttpClientFactoryProvider);
  return OpenAiCompatibleBillParserClient(httpClientFactory: clientFactory);
});

/// Optional user-configured HTTP speech transcriber (Whisper / SenseVoice).
final speechTranscriberProvider = Provider<CustomHttpSpeechTranscriber>((ref) {
  final clientFactory = ref.watch(ocrHttpClientFactoryProvider);
  return CustomHttpSpeechTranscriber(httpClientFactory: clientFactory);
});

final urlSchemeServiceProvider = FutureProvider<UrlSchemeService>((ref) async {
  final db = await ref.watch(databaseProvider.future);
  final ledger = await ref.watch(ledgerServiceProvider.future);
  final bridge = ref.watch(autoBillBridgeProvider);
  final autoBill = await ref.watch(autoBillServiceProvider.future);
  return UrlSchemeService(
    db,
    ledgerService: ledger,
    bridge: bridge,
    autoBillService: autoBill,
  );
});

final widgetSnapshotServiceProvider = FutureProvider<WidgetSnapshotService>((
  ref,
) async {
  final container = ref.container;
  WidgetSnapshotService? createdSvc;
  void Function()? detachUnlockListener;
  void ensureUnlockListenerAttached() {
    if (detachUnlockListener != null) return;
    detachUnlockListener = container
        .read(appLockSessionProvider.notifier)
        .addOnUnlockedListener(() async {
          final active = createdSvc;
          if (active == null || !active.hasPendingDeferredSync) return;
          try {
            await active.flushDeferredSyncIfNeeded();
          } catch (_) {
            // Non-blocking unlock widget compensation.
          }
        });
  }

  ref.onDispose(() => detachUnlockListener?.call());
  final db = await ref.watch(databaseProvider.future);
  final bridge = ref.watch(appWidgetBridgeProvider);
  final svc = WidgetSnapshotService(
    db,
    bridge: bridge,
    isAppLocked: () {
      ensureUnlockListenerAttached();
      return container
          .read(appLockSessionProvider.notifier)
          .evaluateEffectiveLockedOrAsync();
    },
  );
  createdSvc = svc;
  return svc;
});

/// Non-blocking helper to refresh Android home-screen desktop widgets after
/// mutations across UI pages (`P-10.2`).
Future<void> syncDesktopWidgetsBestEffort(WidgetRef ref) async {
  try {
    final widgetSvc = await ref.read(widgetSnapshotServiceProvider.future);
    await widgetSvc.syncToPlatform();
  } catch (_) {
    // Non-blocking desktop widget refresh.
  }
}

final autoBillServiceProvider = FutureProvider<AutoBillService>((ref) async {
  final db = await ref.watch(databaseProvider.future);
  final ledger = await ref.watch(ledgerServiceProvider.future);
  final bridge = ref.watch(autoBillBridgeProvider);
  final aiClient = ref.watch(aiBillParserClientProvider);
  final widgets = await ref.watch(widgetSnapshotServiceProvider.future);
  return AutoBillService(
    db,
    ledgerService: ledger,
    bridge: bridge,
    aiClient: aiClient,
    afterChange: () async {
      if (widgets.capability.state == CapabilityState.available) {
        await widgets.syncToPlatform();
      }
    },
  );
});

final ocrServiceProvider = FutureProvider<OcrService>((ref) async {
  final db = await ref.watch(databaseProvider.future);
  final ledger = await ref.watch(ledgerServiceProvider.future);
  final clientFactory = ref.watch(ocrHttpClientFactoryProvider);
  final bridge = ref.watch(autoBillBridgeProvider);
  final aiClient = ref.watch(aiBillParserClientProvider);
  return OcrService(
    db,
    ledgerService: ledger,
    httpClientFactory: clientFactory,
    bridge: bridge,
    aiClient: aiClient,
  );
});

/// Inherited marker injected by [TallyIsleApp] indicating that root-level
/// auto-bill live capture and lifecycle resume ingestion are active (`F-03`).
class TallyRootAutoBillLifecycleScope extends InheritedWidget {
  const TallyRootAutoBillLifecycleScope({super.key, required super.child});

  static bool isManaged(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<
            TallyRootAutoBillLifecycleScope
          >() !=
      null;

  @override
  bool updateShouldNotify(TallyRootAutoBillLifecycleScope oldWidget) => false;
}

/// Live widget snapshot reactive to current book, period records, drafts & privacy settings (`docs/modules/url-scheme-widgets.md` R4, R5, `F-11`).
final widgetSnapshotProvider = FutureProvider<WidgetSnapshotPayload>((
  ref,
) async {
  // Watch reactive book, period record, pending draft, and privacy streams so edits auto-recompute the preview.
  ref.watch(currentBookProvider);
  ref.watch(periodRecordsProvider);
  ref.watch(autoBillDraftsProvider);
  ref.watch(
    appSettingsProvider.select((a) => a.value?.hideAssetMoney ?? false),
  );
  final service = await ref.watch(widgetSnapshotServiceProvider.future);
  return service.computeCurrentSnapshot();
});

/// FIFO queue holding incoming external shares (text or screenshot paths)
/// handed off from [TallyIsleApp] to `SmartQuickBillPage` (`F-17`).
final class PendingSharedPayloadNotifier
    extends Notifier<AutoBillSharedPayload?> {
  final List<AutoBillSharedPayload> _queue = <AutoBillSharedPayload>[];

  @override
  AutoBillSharedPayload? build() {
    _queue.clear();
    return null;
  }

  void push(AutoBillSharedPayload payload) {
    if (!payload.isValid) return;
    if (payload.kind == AutoBillSharedPayloadKind.text &&
        _queue.isNotEmpty &&
        _queue.last.kind == AutoBillSharedPayloadKind.text) {
      final prev = _queue.removeLast();
      final mergedText = [
        if (prev.text != null && prev.text!.trim().isNotEmpty)
          prev.text!.trim(),
        if (payload.text != null && payload.text!.trim().isNotEmpty)
          payload.text!.trim(),
      ].join('\n');
      _queue.add(
        AutoBillSharedPayload(
          kind: AutoBillSharedPayloadKind.text,
          text: mergedText,
          source: payload.source ?? prev.source,
          receivedAtMs: payload.receivedAtMs,
        ),
      );
    } else if (payload.kind == AutoBillSharedPayloadKind.image &&
        _queue.isNotEmpty &&
        _queue.last.kind == AutoBillSharedPayloadKind.image) {
      final prev = _queue.removeLast();
      _queue.add(
        AutoBillSharedPayload(
          kind: AutoBillSharedPayloadKind.image,
          imagePaths: [...prev.imagePaths, ...payload.imagePaths],
          source: payload.source ?? prev.source,
          receivedAtMs: payload.receivedAtMs,
        ),
      );
    } else {
      _queue.add(payload);
    }
    state = _queue.firstOrNull;
  }

  AutoBillSharedPayload? consume() {
    if (_queue.isEmpty) {
      if (state != null) state = null;
      return null;
    }
    final next = _queue.removeAt(0);
    state = _queue.firstOrNull;
    return next;
  }
}

final pendingSharedPayloadProvider =
    NotifierProvider<PendingSharedPayloadNotifier, AutoBillSharedPayload?>(
      PendingSharedPayloadNotifier.new,
    );

/// Monotonic handoff request so cold-start, warm-resume, and re-entrant taps on
/// auto-bill notifications open the target draft's confirm panel on `AutoBillPage`.
typedef PendingAutoBillDraftOpen = ({int seq, int? draftId, String? captureId});

final class PendingAutoBillDraftOpenNotifier
    extends Notifier<PendingAutoBillDraftOpen> {
  int _seq = 0;

  @override
  PendingAutoBillDraftOpen build() => (seq: 0, draftId: null, captureId: null);

  void requestOpen({int? draftId, String? captureId}) {
    final cleanCid = captureId?.trim();
    final validDid = (draftId != null && draftId > 0) ? draftId : null;
    final validCid = (cleanCid != null && cleanCid.isNotEmpty)
        ? cleanCid
        : null;
    if (validDid == null && validCid == null) return;
    _seq++;
    state = (seq: _seq, draftId: validDid, captureId: validCid);
  }

  void push({int? draftId, String? captureId}) =>
      requestOpen(draftId: draftId, captureId: captureId);

  void consume({int? seq}) {
    if (seq != null && state.seq != seq) return;
    if (state.draftId == null && state.captureId == null) return;
    state = (seq: state.seq, draftId: null, captureId: null);
  }

  void clear() => consume();

  /// Bumps `seq` while preserving an active pending `draftId`/`captureId` so
  /// `AutoBillPage` re-evaluates `resolveDraftIdForCaptureId` after background
  /// capture ingestion completes (`P1-6.3`).
  void bumpIfPending() {
    if (state.draftId == null && state.captureId == null) return;
    _seq++;
    state = (seq: _seq, draftId: state.draftId, captureId: state.captureId);
  }
}

final pendingAutoBillDraftOpenProvider =
    NotifierProvider<
      PendingAutoBillDraftOpenNotifier,
      PendingAutoBillDraftOpen
    >(PendingAutoBillDraftOpenNotifier.new);

final activeWidgetCountsProvider = FutureProvider<Map<DesktopWidgetKind, int>>((
  ref,
) async {
  final service = await ref.watch(widgetSnapshotServiceProvider.future);
  return service.getActiveWidgetCounts();
});

final accessibilityStatusProvider = FutureProvider<AccessibilityBridgeStatus>((
  ref,
) async {
  final bridge = ref.watch(autoBillBridgeProvider);
  return bridge.getAccessibilityStatus();
});

final notificationListenerStatusProvider =
    FutureProvider<AutoBillPermissionStatus>((ref) async {
      final bridge = ref.watch(autoBillBridgeProvider);
      return bridge.getNotificationListenerStatus();
    });

final overlayPermissionStatusProvider =
    FutureProvider<AutoBillPermissionStatus>((ref) async {
      final bridge = ref.watch(autoBillBridgeProvider);
      return bridge.getOverlayPermissionStatus();
    });

final autoBillSettingsProvider = StreamProvider<AutoBillSettings>((ref) async* {
  final service = await ref.watch(autoBillServiceProvider.future);
  yield* service.watchSettings();
});

final customRegexRulesProvider = StreamProvider<List<CustomRegexExtractRule>>((
  ref,
) async* {
  final db = await ref.watch(databaseProvider.future);
  yield* (db.select(db.preferences)
        ..where((t) => t.key.equals(autoBillSettingsPreferenceKey)))
      .watchSingleOrNull()
      .map((row) => parseCustomRegexRulesFromSettingsJson(row?.value));
});

final autoBillRecentCapturesSigProvider = StreamProvider<int>((ref) async* {
  final db = await ref.watch(databaseProvider.future);
  yield* (db.select(db.preferences)
        ..where((t) => t.key.equals('auto_bill_recent_captures')))
      .watchSingleOrNull()
      .map((row) => row?.value.hashCode ?? 0);
});

final aiBillParserConfigProvider = StreamProvider<AiBillParserConfig>((
  ref,
) async* {
  final service = await ref.watch(autoBillServiceProvider.future);
  yield* service.watchAiParserConfig();
});

final autoMapRulesProvider = StreamProvider<List<AutoMapRule>>((ref) async* {
  final service = await ref.watch(autoBillServiceProvider.future);
  yield* service.watchRules();
});

final autoBillDraftsProvider = StreamProvider<List<AutoBillDraft>>((
  ref,
) async* {
  final service = await ref.watch(autoBillServiceProvider.future);
  yield* service.watchDrafts();
});

final autoBillDraftCountProvider = Provider<int>((ref) {
  final drafts = ref.watch(autoBillDraftsProvider).value;
  return drafts?.length ?? 0;
});

final recentAutoConfirmedBillsProvider =
    StreamProvider<List<RecentAutoConfirmedBill>>((ref) async* {
      final service = await ref.watch(autoBillServiceProvider.future);
      yield* service.watchRecentAutoConfirmedBills();
    });

final ocrConfigProvider = StreamProvider<OcrEndpointConfig>((ref) async* {
  final service = await ref.watch(ocrServiceProvider.future);
  yield* service.watchConfig();
});

final ocrProviderInstanceProvider = StreamProvider<OcrProvider>((ref) async* {
  final service = await ref.watch(ocrServiceProvider.future);
  yield* service.watchProvider();
});

final speechEngineConfigProvider = StreamProvider<SpeechEngineConfig>((
  ref,
) async* {
  final service = await ref.watch(ocrServiceProvider.future);
  yield* service.watchSpeechConfig();
});

/// Returns `true` whenever voice input can run: either via native on-device STT
/// (mobile / HarmonyOS) or via a configured custom HTTP STT endpoint + WAV capture
/// (including on Windows / Linux / macOS desktop!).
final speechInputAvailableProvider = FutureProvider<bool>((ref) async {
  final config = await ref.watch(speechEngineConfigProvider.future);
  final bridge = ref.watch(speechBridgeProvider);
  if (config.mode == SpeechEngineMode.customHttp) {
    if (!config.isCustomHttpConfigured) return false;
    final wavCap = await bridge.getWavCaptureCapability();
    return wavCap.supported;
  }
  final sttCap = await bridge.getCapability();
  return sttCap.supported;
});

final mcpServerServiceProvider = FutureProvider<McpServerService>((ref) async {
  final db = await ref.watch(databaseProvider.future);
  final widgets = await ref.watch(widgetSnapshotServiceProvider.future);
  final service = McpServerService(
    db,
    widgetSnapshotService: widgets,
    isAppLocked: () => ref
        .read(appLockSessionProvider.notifier)
        .evaluateEffectiveLockedAsync(),
  );
  ref.onDispose(() => unawaited(service.dispose()));
  return service;
});

final mcpServerConfigProvider = StreamProvider<McpServerConfig>((ref) async* {
  final service = await ref.watch(mcpServerServiceProvider.future);
  yield* service.watchConfig();
});

final mcpRuntimeStatusProvider = StreamProvider<McpRuntimeStatus>((ref) async* {
  final service = await ref.watch(mcpServerServiceProvider.future);
  yield* service.watchRuntimeStatus();
});
