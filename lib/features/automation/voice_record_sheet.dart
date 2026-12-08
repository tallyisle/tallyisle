import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show HapticFeedback, KeyDownEvent, LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/automation/url_scheme_service.dart'
    show filterVisibleCategories, matchCategoryByRef, matchFundingAssetByHint;
import '../../data/automation/widget_snapshot_service.dart'
    show WidgetSnapshotService;
import '../../data/db/database.dart';
import '../../data/ledger/ledger_service.dart';
import '../../domain/ledger/record_extra.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart'
    show RateTable, normalizeCurrency;
import '../../domain/rules/auto_map_rules.dart';
import '../../domain/rules/category_lexicon_rules.dart';
import '../../domain/rules/currency_rates.dart'
    show baseCurrency, billSnapshot, transferSnapshot;
import '../../domain/rules/ocr_bill_rules.dart';
import '../../domain/rules/record_keypad_calc.dart' show maxKeypadAmountMinor;
import '../../domain/rules/smart_bill_nlp_rules.dart';
import '../../domain/rules/url_scheme_rules.dart' show parseUrlMoney;
import '../../platform/speech_bridge.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../receipt/receipt_diy_providers.dart';
import '../security/app_lock_providers.dart';
import 'automation_providers.dart';
import 'ocr_ai_settings_page.dart';
import 'smart_quick_sheet.dart' show SmartQuickPrefillResult;

/// Snapshot of an auto-confirmed voice bill used to restore the editable
/// confirm panel when the user taps the SnackBar Undo action (`P0-3`).
final class VoiceRestoredDraft {
  const VoiceRestoredDraft({
    required this.type,
    required this.grossMoney,
    this.discount,
    this.sourceCurrency,
    this.categoryId,
    this.assetId,
    this.toAssetId,
    required this.remark,
    required this.recordTimeMs,
    required this.transcript,
    required this.merchantKeyword,
    required this.sourceBadge,
  });

  final int type;
  final Money grossMoney;
  final Money? discount;
  final String? sourceCurrency;
  final int? categoryId;
  final int? assetId;
  final int? toAssetId;
  final String remark;
  final int recordTimeMs;
  final String transcript;
  final String merchantKeyword;
  final String sourceBadge;
}

bool _shouldShowEngineSettingsForErrorCode(String code) {
  final upper = code.trim().toUpperCase();
  return upper.contains('PERMISSION') ||
      upper.contains('UNSUPPORTED') ||
      upper.contains('SERVICE_') ||
      upper.contains('NETWORK');
}

/// Tracks a continuous press-and-hold gesture originating from the navigation
/// `+` button (`Key('add-record')`) for WeChat-style Hold-to-Talk voice input:
/// holding immediately starts recording in a concentric in-place overlay at
/// [anchorRect], sliding upward (`dy < -36dp`) enters cancel state, and
/// releasing stops & parses (or cancels & dismisses).
final class VoiceHoldSessionController extends ChangeNotifier {
  VoiceHoldSessionController({this.anchorRect}) : _isHeld = true;

  static const double slideCancelThresholdDy = -36.0;

  /// Global screen bounding rectangle of the pressed `+` button so the
  /// concentric pulsing microphone orb renders at `0px` offset under the finger.
  final Rect? anchorRect;

  bool _isHeld;
  bool _slideCancelActive = false;
  bool _ended = false;
  bool _cancelled = false;
  bool _disposed = false;

  bool get isHeld => _isHeld;
  bool get slideCancelActive => _slideCancelActive;
  bool get ended => _ended;
  bool get cancelled => _cancelled;
  bool get isDisposed => _disposed;

  void updateVerticalOffset(double dyFromOrigin) {
    if (_disposed || !_isHeld) return;
    final nextCancel = dyFromOrigin < slideCancelThresholdDy;
    if (nextCancel != _slideCancelActive) {
      _slideCancelActive = nextCancel;
      notifyListeners();
    }
  }

  void endHold() {
    if (_disposed || !_isHeld) return;
    if (_slideCancelActive) {
      cancelHold();
      return;
    }
    _isHeld = false;
    _ended = true;
    notifyListeners();
  }

  void cancelHold() {
    if (_disposed || (!_isHeld && _cancelled)) return;
    _isHeld = false;
    _cancelled = true;
    notifyListeners();
  }

  @override
  void addListener(VoidCallback listener) {
    if (_disposed) return;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    if (_disposed) return;
    super.removeListener(listener);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    super.dispose();
  }
}

enum _VoicePromotedKind { tooShort, failed, recorded, parsedDraft }

final class _VoicePreParsedDraft {
  const _VoicePreParsedDraft({
    required this.type,
    required this.grossMoney,
    required this.discount,
    required this.sourceCurrency,
    required this.categoryId,
    required this.assetId,
    required this.toAssetId,
    required this.recordTimeMs,
    required this.remark,
    required this.transcript,
    required this.merchantKeyword,
    required this.sourceBadge,
    required this.infoMessage,
  });

  final int type;
  final Money grossMoney;
  final Money? discount;
  final String? sourceCurrency;
  final int? categoryId;
  final int? assetId;
  final int? toAssetId;
  final int recordTimeMs;
  final String remark;
  final String transcript;
  final String merchantKeyword;
  final String sourceBadge;
  final String infoMessage;
}

final class _VoicePromotedOutcome {
  const _VoicePromotedOutcome._({
    required this.kind,
    this.transcript = '',
    this.errorMessage,
    this.showEngineSettingsShortcut = false,
    this.infoMessage,
    this.parsedDraft,
  });

  const _VoicePromotedOutcome.tooShort(String message)
    : this._(kind: _VoicePromotedKind.tooShort, infoMessage: message);

  const _VoicePromotedOutcome.failed(
    String message, {
    bool showEngineSettingsShortcut = false,
  }) : this._(
         kind: _VoicePromotedKind.failed,
         errorMessage: message,
         showEngineSettingsShortcut: showEngineSettingsShortcut,
       );

  const _VoicePromotedOutcome.recorded(String transcript)
    : this._(kind: _VoicePromotedKind.recorded, transcript: transcript);

  _VoicePromotedOutcome.parsedDraft(_VoicePreParsedDraft draft)
    : this._(
        kind: _VoicePromotedKind.parsedDraft,
        transcript: draft.transcript,
        parsedDraft: draft,
      );

  final _VoicePromotedKind kind;
  final String transcript;
  final String? errorMessage;
  final bool showEngineSettingsShortcut;
  final String? infoMessage;
  final _VoicePreParsedDraft? parsedDraft;
}

final class _VoiceNativeErrorException implements Exception {
  const _VoiceNativeErrorException(this.event);

  final SpeechErrorEvent event;
}

/// Wraps a navigation `+` button (`Key('add-record')`) so normal taps open
/// `RecordEditorPage`, while pressing and holding when [enabled] dispatches
/// according to [mode]:
/// - [VoiceLongPressMode.holdToTalk]: starts a continuous WeChat-style
///   Hold-to-Talk session presented in a root [OverlayEntry] while the finger
///   is down (avoiding `NavigatorState`'s route-push `cancelPointer`
///   interruption) and promoted seamlessly to a root modal route upon release.
/// - [VoiceLongPressMode.openSheetFirst]: triggers medium haptic feedback and
///   opens [showVoiceRecordSheet] in standby state without auto-opening the
///   microphone.
class VoiceHoldAddRecordRegion extends ConsumerStatefulWidget {
  const VoiceHoldAddRecordRegion({
    super.key,
    required this.enabled,
    this.mode = VoiceLongPressMode.holdToTalk,
    required this.child,
  });

  final bool enabled;
  final VoiceLongPressMode mode;
  final Widget child;

  @override
  ConsumerState<VoiceHoldAddRecordRegion> createState() =>
      _VoiceHoldAddRecordRegionState();
}

class _VoiceHoldAddRecordRegionState
    extends ConsumerState<VoiceHoldAddRecordRegion> {
  VoiceHoldSessionController? _activeSession;

  @override
  void didUpdateWidget(covariant VoiceHoldAddRecordRegion oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((!widget.enabled && oldWidget.enabled) ||
        (widget.mode != VoiceLongPressMode.holdToTalk &&
            _activeSession != null)) {
      final active = _activeSession;
      _activeSession = null;
      if (active != null) {
        scheduleMicrotask(active.cancelHold);
      }
    }
  }

  @override
  void dispose() {
    final active = _activeSession;
    _activeSession = null;
    if (active != null) {
      scheduleMicrotask(active.cancelHold);
    }
    super.dispose();
  }

  void _handleLongPressStart(LongPressStartDetails details) {
    if (!widget.enabled) return;
    if (ref.read(appLockSessionProvider.notifier).evaluateEffectiveLocked()) {
      return;
    }
    if (widget.mode == VoiceLongPressMode.openSheetFirst) {
      _activeSession?.cancelHold();
      _activeSession = null;
      unawaited(HapticFeedback.mediumImpact());
      unawaited(showVoiceRecordSheet(context, ref));
      return;
    }
    unawaited(HapticFeedback.lightImpact());
    _activeSession?.cancelHold();
    final renderObj = context.findRenderObject();
    final Rect anchorRect;
    if (renderObj is RenderBox && renderObj.hasSize) {
      anchorRect = renderObj.localToGlobal(Offset.zero) & renderObj.size;
    } else {
      anchorRect = Rect.fromCenter(
        center: details.globalPosition,
        width: 56,
        height: 56,
      );
    }
    final session = VoiceHoldSessionController(anchorRect: anchorRect);
    _activeSession = session;
    unawaited(
      showVoiceRecordSheet(context, ref, null, null, session).whenComplete(() {
        if (identical(_activeSession, session)) {
          _activeSession = null;
        }
        session.dispose();
      }),
    );
  }

  void _handleLongPressMoveUpdate(LongPressMoveUpdateDetails details) {
    _activeSession?.updateVerticalOffset(details.offsetFromOrigin.dy);
  }

  void _handleLongPressEnd(LongPressEndDetails details) {
    _activeSession?.endHold();
  }

  void _handleLongPressCancel() {
    _activeSession?.cancelHold();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onLongPressStart: _handleLongPressStart,
      onLongPressMoveUpdate: _handleLongPressMoveUpdate,
      onLongPressEnd: _handleLongPressEnd,
      onLongPressCancel: _handleLongPressCancel,
      child: widget.child,
    );
  }
}

int? _activeVoiceSheetToken;
int _nextVoiceSheetToken = 0;

/// Opens the Hold-to-Talk / Tap-to-Speak voice bookkeeping surface (`20dp`
/// centered borderless dialog on desktop/tablet, `20dp` drag-handle bottom
/// sheet on mobile). Guards against re-entrant duplicate modals (`P2-1.5`).
Future<bool?> showVoiceRecordSheet(
  BuildContext context, [
  WidgetRef? ref,
  ValueChanged<SmartQuickPrefillResult>? onPrefilled,
  VoiceRestoredDraft? initialDraft,
  VoiceHoldSessionController? holdSession,
]) async {
  // ignore: unused_local_variable
  final _ = ref;
  if (_activeVoiceSheetToken != null || !context.mounted) return null;
  final callerMessenger = ScaffoldMessenger.maybeOf(context);
  BuildContext? resolveLiveCallerContext() {
    if (context.mounted) return context;
    if (callerMessenger != null && callerMessenger.mounted) {
      return callerMessenger.context;
    }
    return null;
  }

  void handleReopenDraft(VoiceRestoredDraft restored) {
    final targetCtx = resolveLiveCallerContext();
    if (targetCtx == null || !targetCtx.mounted) return;
    unawaited(showVoiceRecordSheet(targetCtx, ref, onPrefilled, restored));
  }

  final sessionToken = ++_nextVoiceSheetToken;
  _activeVoiceSheetToken = sessionToken;
  try {
    Future<_VoicePromotedOutcome>? pendingOutcomeFuture;
    var activeHoldSession = holdSession;

    if (activeHoldSession != null &&
        activeHoldSession.isHeld &&
        initialDraft == null) {
      final overlay = Overlay.maybeOf(context, rootOverlay: true);
      if (overlay != null) {
        final completer = Completer<bool?>();
        Future<_VoicePromotedOutcome>? promotedOutcomeFuture;
        late final OverlayEntry overlayEntry;
        var removed = false;

        void closeOverlay([bool? saved]) {
          if (removed) return;
          removed = true;
          activeHoldSession?.cancelHold();
          overlayEntry.remove();
          if (!completer.isCompleted) {
            completer.complete(saved);
          }
        }

        void promoteToRoute(Future<_VoicePromotedOutcome> outcomeFuture) {
          if (removed) return;
          removed = true;
          promotedOutcomeFuture = outcomeFuture;
          overlayEntry.remove();
          if (!completer.isCompleted) {
            completer.complete(null);
          }
        }

        overlayEntry = OverlayEntry(
          builder: (overlayCtx) {
            final isDesktop = DesktopAdaptive.isDesktop(overlayCtx);
            Widget inlineOverlay = _VoiceHoldInlineOverlay(
              sessionToken: sessionToken,
              holdSession: activeHoldSession!,
              callerMessenger: callerMessenger,
              allowAutoDirectBook: onPrefilled == null,
              onReopenDraft: handleReopenDraft,
              onPromoteOutcomeToRoute: promoteToRoute,
              onClose: closeOverlay,
            );
            if (isDesktop) {
              inlineOverlay = DefaultTextStyle.merge(
                style: const TextStyle(
                  fontFamilyFallback: desktopCjkFontFallback,
                ),
                child: inlineOverlay,
              );
            }
            return inlineOverlay;
          },
        );

        overlay.insert(overlayEntry);
        final overlayResult = await completer.future;
        if (promotedOutcomeFuture == null) {
          return overlayResult;
        }
        pendingOutcomeFuture = promotedOutcomeFuture;
        activeHoldSession = null;
      }
    }

    final routeContext = resolveLiveCallerContext();
    if (routeContext == null || !routeContext.mounted) {
      return null;
    }

    if (DesktopAdaptive.useCenteredModalDialog(routeContext)) {
      return await showDialog<bool>(
        context: routeContext,
        useRootNavigator: true,
        builder: (dialogCtx) {
          final scheme = Theme.of(dialogCtx).colorScheme;
          final isDesktop = DesktopAdaptive.isDesktop(dialogCtx);
          final maxHeight = (MediaQuery.sizeOf(dialogCtx).height - 48.0).clamp(
            280.0,
            720.0,
          );
          Widget child = _VoiceRecordSheetBody(
            sessionToken: sessionToken,
            callerMessenger: callerMessenger,
            onPrefilled: onPrefilled,
            initialDraft: initialDraft,
            pendingOutcomeFuture: pendingOutcomeFuture,
            holdSession: activeHoldSession,
            onReopenDraft: handleReopenDraft,
            onClose: ([saved]) => Navigator.of(dialogCtx).pop(saved),
          );
          if (isDesktop) {
            child = DefaultTextStyle.merge(
              style: const TextStyle(
                fontFamilyFallback: desktopCjkFontFallback,
              ),
              child: child,
            );
          }
          return Dialog(
            key: const Key('voice_record_sheet'),
            elevation: 0,
            backgroundColor: scheme.surface,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            clipBehavior: Clip.antiAlias,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 520, maxHeight: maxHeight),
              child: child,
            ),
          );
        },
      );
    }

    return await showModalBottomSheet<bool>(
      context: routeContext,
      useRootNavigator: true,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      elevation: 0,
      backgroundColor: Theme.of(routeContext).colorScheme.surface,
      sheetAnimationStyle: AnimationStyle.noAnimation,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        final viewInsets = MediaQuery.viewInsetsOf(sheetCtx);
        final maxHeight =
            (MediaQuery.sizeOf(sheetCtx).height - viewInsets.bottom - 56.0)
                .clamp(280.0, 700.0);
        return Padding(
          key: const Key('voice_record_sheet'),
          padding: EdgeInsets.only(bottom: viewInsets.bottom),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: _VoiceRecordSheetBody(
              sessionToken: sessionToken,
              callerMessenger: callerMessenger,
              onPrefilled: onPrefilled,
              initialDraft: initialDraft,
              pendingOutcomeFuture: pendingOutcomeFuture,
              holdSession: activeHoldSession,
              onReopenDraft: handleReopenDraft,
              onClose: ([saved]) => Navigator.of(sheetCtx).pop(saved),
            ),
          ),
        );
      },
    );
  } finally {
    if (_activeVoiceSheetToken == sessionToken) {
      _activeVoiceSheetToken = null;
    }
  }
}

class _VoiceHoldInlineOverlay extends ConsumerStatefulWidget {
  const _VoiceHoldInlineOverlay({
    required this.sessionToken,
    required this.holdSession,
    required this.callerMessenger,
    required this.allowAutoDirectBook,
    required this.onReopenDraft,
    required this.onPromoteOutcomeToRoute,
    required this.onClose,
  });

  final int sessionToken;
  final VoiceHoldSessionController holdSession;
  final ScaffoldMessengerState? callerMessenger;
  final bool allowAutoDirectBook;
  final ValueChanged<VoiceRestoredDraft>? onReopenDraft;
  final ValueChanged<Future<_VoicePromotedOutcome>> onPromoteOutcomeToRoute;
  final void Function([bool? saved]) onClose;

  @override
  ConsumerState<_VoiceHoldInlineOverlay> createState() =>
      _VoiceHoldInlineOverlayState();
}

class _VoiceHoldInlineOverlayState
    extends ConsumerState<_VoiceHoldInlineOverlay>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static const double _orbDiameter = 58.0;
  static const double _orbRadius = _orbDiameter / 2.0;

  late final AnimationController _pulseController;
  late final SpeechBridge _speechBridge;
  final CommandIds _commandIds = CommandIds();
  int _nonce = 0;

  StreamSubscription<String>? _partialSub;
  StreamSubscription<String>? _finalSub;
  StreamSubscription<SpeechErrorEvent>? _errorSub;

  int _captureSessionGen = 0;
  bool _startingCapture = false;
  bool _awaitingPermissionPrompt = false;
  bool _recording = false;
  bool _recordingViaWav = false;
  bool _slideCancelActive = false;
  bool _pendingRelease = false;
  bool _finishingAutoBook = false;
  bool _handedOffToPromotedFuture = false;
  bool _closedOrPromoted = false;

  String _liveTranscript = '';
  String? _error;
  bool _showEngineSettingsShortcut = false;

  bool get _captureActive => _startingCapture || _recording;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    )..repeat(reverse: true);
    _speechBridge = ref.read(speechBridgeProvider);
    _partialSub = _speechBridge.onSpeechPartial.listen(_onNativePartial);
    _finalSub = _speechBridge.onSpeechFinal.listen(_onNativeFinal);
    _errorSub = _speechBridge.onSpeechError.listen(_onNativeError);

    final hold = widget.holdSession;
    _slideCancelActive = hold.slideCancelActive;
    hold.addListener(_onHoldChanged);
    if (hold.cancelled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _closeInline(false);
      });
    } else if (hold.ended) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _promoteOutcome(
            Future<_VoicePromotedOutcome>.value(
              const _VoicePromotedOutcome.tooShort('说话时间过短，请按住麦克风说话后松开'),
            ),
          );
        }
      });
    } else {
      unawaited(_startCapture());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive && _awaitingPermissionPrompt) {
      return;
    }
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      widget.holdSession.cancelHold();
    }
  }

  bool _isLifecycleInactiveForMic() {
    final lc = WidgetsBinding.instance.lifecycleState;
    if (lc == AppLifecycleState.inactive && _awaitingPermissionPrompt) {
      return false;
    }
    return lc == AppLifecycleState.paused ||
        lc == AppLifecycleState.hidden ||
        lc == AppLifecycleState.inactive ||
        lc == AppLifecycleState.detached;
  }

  Future<bool> _isAppLockedForMic() async {
    final lockCheck = ref
        .read(appLockSessionProvider.notifier)
        .evaluateEffectiveLockedOrAsync();
    return lockCheck is Future<bool> ? await lockCheck : lockCheck;
  }

  @override
  void dispose() {
    if (!_closedOrPromoted && _activeVoiceSheetToken == widget.sessionToken) {
      _activeVoiceSheetToken = null;
    }
    widget.holdSession.removeListener(_onHoldChanged);
    WidgetsBinding.instance.removeObserver(this);
    _captureSessionGen++;
    if (!_handedOffToPromotedFuture) {
      if (_recording) {
        if (_recordingViaWav) {
          unawaited(_speechBridge.cancelWavRecording());
        } else {
          unawaited(_speechBridge.cancelListening());
        }
      } else if (_startingCapture) {
        unawaited(_speechBridge.cancelWavRecording());
        unawaited(_speechBridge.cancelListening());
      }
    }
    _partialSub?.cancel();
    _finalSub?.cancel();
    _errorSub?.cancel();
    _pulseController.dispose();
    super.dispose();
  }

  void _closeInline([bool? saved]) {
    if (_closedOrPromoted) return;
    _closedOrPromoted = true;
    widget.onClose(saved);
  }

  void _promoteOutcome(Future<_VoicePromotedOutcome> outcomeFuture) {
    if (_closedOrPromoted) return;
    _closedOrPromoted = true;
    widget.onPromoteOutcomeToRoute(outcomeFuture);
  }

  void _onNativePartial(String text) {
    if (!mounted || !_recording || _recordingViaWav) return;
    setState(() {
      _liveTranscript = text;
    });
  }

  void _onNativeFinal(String text) {
    final trimmed = text.trim();
    if (trimmed.isNotEmpty) {
      _liveTranscript = trimmed;
    }
    if (!mounted || !_recording || _recordingViaWav) return;
    setState(() {
      _recording = false;
    });
    if (!widget.holdSession.isHeld && !_closedOrPromoted) {
      _handlePostCaptureRelease();
    }
  }

  void _onNativeError(SpeechErrorEvent event) {
    if (!mounted || !_captureActive || _finishingAutoBook) return;
    _captureSessionGen++;
    setState(() {
      _startingCapture = false;
      _recording = false;
      _error = event.message;
      _showEngineSettingsShortcut = _shouldShowEngineSettingsForErrorCode(
        event.code,
      );
    });
    if (!widget.holdSession.isHeld && !_closedOrPromoted) {
      _handlePostCaptureRelease();
    }
  }

  void _onHoldChanged() {
    final hold = widget.holdSession;
    if (!mounted || _closedOrPromoted) return;
    if (hold.cancelled) {
      _pendingRelease = false;
      unawaited(
        _cancelCapture().whenComplete(() {
          if (mounted) _closeInline(false);
        }),
      );
      return;
    }
    if (hold.ended) {
      if (_startingCapture && !_recording) {
        if (_awaitingPermissionPrompt) {
          _pendingRelease = true;
        } else {
          const shortMsg = '说话时间过短，请按住麦克风说话后松开';
          unawaited(
            _cancelCapture().whenComplete(() {
              if (mounted) {
                _promoteOutcome(
                  Future<_VoicePromotedOutcome>.value(
                    const _VoicePromotedOutcome.tooShort(shortMsg),
                  ),
                );
              }
            }),
          );
        }
      } else if (_recording) {
        unawaited(_finishInlineCaptureOnRelease());
      } else {
        _handlePostCaptureRelease();
      }
      return;
    }
    if (hold.slideCancelActive != _slideCancelActive) {
      setState(() => _slideCancelActive = hold.slideCancelActive);
    }
  }

  void _handlePostCaptureRelease() {
    if (!mounted || _closedOrPromoted) return;
    if (_error != null) {
      _promoteOutcome(
        Future<_VoicePromotedOutcome>.value(
          _VoicePromotedOutcome.failed(
            _error!,
            showEngineSettingsShortcut: _showEngineSettingsShortcut,
          ),
        ),
      );
      return;
    }
    final cleanLive = _liveTranscript.trim();
    if (cleanLive.isNotEmpty) {
      final mayAutoConfirm =
          widget.allowAutoDirectBook &&
          (ref
                  .read(autoBillSettingsProvider)
                  .value
                  ?.voiceAutoConfirmWhenComplete ??
              false);
      if (mayAutoConfirm) {
        unawaited(_evaluateAndMaybeAutoBookInline(cleanLive));
        return;
      }
      _promoteOutcome(
        Future<_VoicePromotedOutcome>.value(
          _VoicePromotedOutcome.recorded(cleanLive),
        ),
      );
      return;
    }
    _promoteOutcome(
      Future<_VoicePromotedOutcome>.value(
        const _VoicePromotedOutcome.failed('未识别到有效语音内容，请靠近麦克风再试一次'),
      ),
    );
  }

  Future<void> _startCapture() async {
    if (_captureActive || !mounted || _isLifecycleInactiveForMic()) return;
    final myGen = ++_captureSessionGen;
    setState(() {
      _startingCapture = true;
      _error = null;
      _showEngineSettingsShortcut = false;
      _liveTranscript = '';
    });

    bool isSessionCancelled() =>
        !mounted ||
        _closedOrPromoted ||
        myGen != _captureSessionGen ||
        _isLifecycleInactiveForMic();

    void abortIfReleasedEarly() {
      if (!_pendingRelease || !mounted || _closedOrPromoted) return;
      _pendingRelease = false;
      _closeInline(false);
    }

    try {
      if (await _isAppLockedForMic() || isSessionCancelled()) {
        if (mounted && myGen == _captureSessionGen) {
          setState(() => _startingCapture = false);
        }
        abortIfReleasedEarly();
        return;
      }
      final ocrSvc = await ref.read(ocrServiceProvider.future);
      final speechCfg = await ocrSvc.getSpeechConfig();
      if (isSessionCancelled() || await _isAppLockedForMic()) {
        if (mounted && myGen == _captureSessionGen) {
          setState(() => _startingCapture = false);
        }
        abortIfReleasedEarly();
        return;
      }
      final bridge = _speechBridge;

      if (speechCfg.mode == SpeechEngineMode.customHttp) {
        if (!speechCfg.isCustomHttpConfigured) {
          if (mounted && myGen == _captureSessionGen) {
            setState(() {
              _startingCapture = false;
              _error = '尚未配置自定义语音接口地址与模型名称';
              _showEngineSettingsShortcut = true;
            });
            if (_pendingRelease || widget.holdSession.ended) {
              _pendingRelease = false;
              _handlePostCaptureRelease();
            }
          }
          return;
        }
        final wavCap = await bridge.getWavCaptureCapability();
        if (isSessionCancelled() || await _isAppLockedForMic()) {
          if (mounted && myGen == _captureSessionGen) {
            setState(() => _startingCapture = false);
          }
          abortIfReleasedEarly();
          return;
        }
        if (!wavCap.supported) {
          throw Failure(
            wavCap.permissionGranted
                ? FailureCode.unsupportedCapability
                : FailureCode.permissionDenied,
            wavCap.statusLabel.trim().isNotEmpty
                ? wavCap.statusLabel.trim()
                : '当前设备未检测到可用麦克风录音能力',
          );
        }
        if (!wavCap.permissionGranted) {
          _awaitingPermissionPrompt = true;
          final bool granted;
          try {
            granted = await bridge.requestMicrophonePermission();
          } finally {
            _awaitingPermissionPrompt = false;
          }
          if (!granted) {
            final customMsg = bridge is InMemorySpeechBridge
                ? bridge.permissionDeniedMessage
                : null;
            throw Failure(
              FailureCode.permissionDenied,
              customMsg ?? '未获得麦克风权限，请在系统设置中授权',
            );
          }
          if (_pendingRelease || widget.holdSession.ended) {
            _pendingRelease = false;
            if (mounted && myGen == _captureSessionGen) {
              setState(() => _startingCapture = false);
            }
            _promoteOutcome(
              Future<_VoicePromotedOutcome>.value(
                const _VoicePromotedOutcome.tooShort('已授予麦克风权限，请按住重新说话'),
              ),
            );
            return;
          }
        }
        _recordingViaWav = true;
        _awaitingPermissionPrompt = !wavCap.permissionGranted;
        final bool ok;
        try {
          ok = await bridge.startWavRecording();
        } finally {
          _awaitingPermissionPrompt = false;
        }
        if (isSessionCancelled() || await _isAppLockedForMic()) {
          await bridge.cancelWavRecording();
          if (mounted && myGen == _captureSessionGen) {
            setState(() => _startingCapture = false);
          }
          abortIfReleasedEarly();
          return;
        }
        if (!ok) {
          throw const Failure(
            FailureCode.permissionDenied,
            '无法启动麦克风录音，请检查系统麦克风权限',
          );
        }
        setState(() {
          _startingCapture = false;
          _recording = true;
          _recordingViaWav = true;
          if (widget.holdSession.isHeld) {
            _slideCancelActive = widget.holdSession.slideCancelActive;
          }
        });
        if ((_pendingRelease || widget.holdSession.ended) && mounted) {
          _pendingRelease = false;
          unawaited(_finishInlineCaptureOnRelease());
        }
      } else {
        final sttCap = await bridge.getCapability();
        if (isSessionCancelled() || await _isAppLockedForMic()) {
          if (mounted && myGen == _captureSessionGen) {
            setState(() => _startingCapture = false);
          }
          abortIfReleasedEarly();
          return;
        }
        if (!sttCap.supported) {
          throw Failure(
            sttCap.permissionGranted
                ? FailureCode.unsupportedCapability
                : FailureCode.permissionDenied,
            sttCap.statusLabel.trim().isNotEmpty
                ? sttCap.statusLabel.trim()
                : '当前设备不支持系统端侧语音识别，可切换自定义语音接口',
          );
        }
        if (!sttCap.permissionGranted) {
          _awaitingPermissionPrompt = true;
          final bool granted;
          try {
            granted = await bridge.requestMicrophonePermission();
          } finally {
            _awaitingPermissionPrompt = false;
          }
          if (!granted) {
            final customMsg = bridge is InMemorySpeechBridge
                ? bridge.permissionDeniedMessage
                : null;
            throw Failure(
              FailureCode.permissionDenied,
              customMsg ?? '未获得麦克风权限，请在系统设置中授权',
            );
          }
          if (_pendingRelease || widget.holdSession.ended) {
            _pendingRelease = false;
            if (mounted && myGen == _captureSessionGen) {
              setState(() => _startingCapture = false);
            }
            _promoteOutcome(
              Future<_VoicePromotedOutcome>.value(
                const _VoicePromotedOutcome.tooShort('已授予麦克风权限，请按住重新说话'),
              ),
            );
            return;
          }
        }
        _recordingViaWav = false;
        _awaitingPermissionPrompt = !sttCap.permissionGranted;
        final bool ok;
        try {
          ok = await bridge.startListening(locale: 'zh-CN');
        } finally {
          _awaitingPermissionPrompt = false;
        }
        if (isSessionCancelled() || await _isAppLockedForMic()) {
          await bridge.cancelListening();
          if (mounted && myGen == _captureSessionGen) {
            setState(() => _startingCapture = false);
          }
          abortIfReleasedEarly();
          return;
        }
        if (!ok) {
          throw const Failure(
            FailureCode.permissionDenied,
            '无法启动语音识别，请检查麦克风权限',
          );
        }
        setState(() {
          _startingCapture = false;
          _recording = true;
          _recordingViaWav = false;
          if (widget.holdSession.isHeld) {
            _slideCancelActive = widget.holdSession.slideCancelActive;
          }
        });
        if ((_pendingRelease || widget.holdSession.ended) && mounted) {
          _pendingRelease = false;
          unawaited(_finishInlineCaptureOnRelease());
        }
      }
    } on Failure catch (f) {
      if (!mounted || myGen != _captureSessionGen) return;
      setState(() {
        _startingCapture = false;
        _recording = false;
        _error = f.message;
        _showEngineSettingsShortcut =
            f.code == FailureCode.permissionDenied ||
            f.code == FailureCode.unsupportedCapability;
      });
      if (_pendingRelease || widget.holdSession.ended) {
        _pendingRelease = false;
        _handlePostCaptureRelease();
      }
    } catch (e) {
      if (!mounted || myGen != _captureSessionGen) return;
      setState(() {
        _startingCapture = false;
        _recording = false;
        _error = safeMessage(e);
      });
      if (_pendingRelease || widget.holdSession.ended) {
        _pendingRelease = false;
        _handlePostCaptureRelease();
      }
    }
  }

  Future<void> _cancelCapture() async {
    if (!_captureActive) return;
    _captureSessionGen++;
    final wasRecording = _recording;
    final viaWav = _recordingViaWav;
    _startingCapture = false;
    _recording = false;
    if (wasRecording) {
      if (viaWav) {
        await _speechBridge.cancelWavRecording();
      } else {
        await _speechBridge.cancelListening();
      }
    } else {
      await _speechBridge.cancelWavRecording();
      await _speechBridge.cancelListening();
    }
  }

  Future<_VoicePromotedOutcome> _collectOutcomeFromBridge({
    required ProviderContainer container,
    required bool viaWav,
    required String fallbackLiveTranscript,
  }) async {
    try {
      final bridge = _speechBridge;
      if (viaWav) {
        final wavBytes = await bridge.stopWavRecording();
        final ocrSvc = await container.read(ocrServiceProvider.future);
        final speechCfg = await ocrSvc.getSpeechConfig();
        final transcriber = container.read(speechTranscriberProvider);
        final text = await transcriber.transcribeWav(
          wavBytes,
          config: speechCfg,
        );
        return _VoicePromotedOutcome.recorded(text);
      }
      final completer = Completer<String>();
      String latestText = fallbackLiveTranscript;
      final subPartial = bridge.onSpeechPartial.listen((t) {
        if (t.trim().isNotEmpty) latestText = t.trim();
      });
      late final StreamSubscription<String> subFinal;
      late final StreamSubscription<SpeechErrorEvent> subErr;
      subFinal = bridge.onSpeechFinal.listen((t) {
        if (t.trim().isNotEmpty) latestText = t.trim();
        if (!completer.isCompleted) completer.complete(latestText);
      });
      subErr = bridge.onSpeechError.listen((e) {
        if (!completer.isCompleted) {
          if (latestText.trim().isNotEmpty) {
            completer.complete(latestText);
          } else {
            completer.completeError(_VoiceNativeErrorException(e));
          }
        }
      });
      try {
        await bridge.stopListening();
        final text = await completer.future.timeout(
          const Duration(milliseconds: 900),
          onTimeout: () => latestText,
        );
        return _VoicePromotedOutcome.recorded(text);
      } finally {
        await subPartial.cancel();
        await subFinal.cancel();
        await subErr.cancel();
      }
    } on _VoiceNativeErrorException catch (ne) {
      return _VoicePromotedOutcome.failed(
        ne.event.message,
        showEngineSettingsShortcut: _shouldShowEngineSettingsForErrorCode(
          ne.event.code,
        ),
      );
    } on Failure catch (f) {
      return _VoicePromotedOutcome.failed(
        f.message,
        showEngineSettingsShortcut:
            f.code == FailureCode.permissionDenied ||
            f.code == FailureCode.unsupportedCapability,
      );
    } catch (e) {
      return _VoicePromotedOutcome.failed(safeMessage(e));
    }
  }

  Future<void> _finishInlineCaptureOnRelease() async {
    if (!_recording || _closedOrPromoted) return;
    _captureSessionGen++;
    final viaWav = _recordingViaWav;
    final fallbackLive = _liveTranscript;
    _handedOffToPromotedFuture = true;
    _startingCapture = false;
    _recording = false;

    final container = ProviderScope.containerOf(context, listen: false);
    final outcomeFuture = _collectOutcomeFromBridge(
      container: container,
      viaWav: viaWav,
      fallbackLiveTranscript: fallbackLive,
    );

    final mayAutoConfirm =
        widget.allowAutoDirectBook &&
        (ref
                .read(autoBillSettingsProvider)
                .value
                ?.voiceAutoConfirmWhenComplete ??
            false);
    if (!mayAutoConfirm) {
      _promoteOutcome(outcomeFuture);
      return;
    }

    setState(() {
      _slideCancelActive = false;
      _finishingAutoBook = true;
    });
    final outcome = await outcomeFuture;
    if (!mounted || _closedOrPromoted) return;
    if (outcome.kind != _VoicePromotedKind.recorded) {
      _promoteOutcome(Future<_VoicePromotedOutcome>.value(outcome));
      return;
    }
    final clean = outcome.transcript.trim();
    if (clean.isEmpty) {
      _promoteOutcome(
        Future<_VoicePromotedOutcome>.value(
          const _VoicePromotedOutcome.failed('未识别到有效语音内容，请靠近麦克风再试一次'),
        ),
      );
      return;
    }
    await _evaluateAndMaybeAutoBookInline(clean);
  }

  Future<void> _evaluateAndMaybeAutoBookInline(String cleanTranscript) async {
    if (!mounted || _closedOrPromoted) return;
    setState(() {
      _finishingAutoBook = true;
      _liveTranscript = cleanTranscript;
    });
    final eval = await _evaluateTranscriptAndMaybeAutoBook(
      ref: ref,
      rawTranscript: cleanTranscript,
      allowAutoDirectBook: widget.allowAutoDirectBook,
      commandIds: _commandIds,
      nextNonce: () => _nonce++,
      isInactiveOrLocked: () async =>
          !mounted ||
          _closedOrPromoted ||
          _isLifecycleInactiveForMic() ||
          await _isAppLockedForMic(),
      callerMessenger: widget.callerMessenger,
      onReopenDraft: widget.onReopenDraft,
      onAutoBookedClose: () => _closeInline(true),
    );
    if (!mounted || _closedOrPromoted || eval == null) {
      return;
    }
    _promoteOutcome(Future<_VoicePromotedOutcome>.value(eval));
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<AppLockSessionState>(appLockSessionProvider, (prev, next) {
      if (next.isLocked) {
        widget.holdSession.cancelHold();
      }
    });

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final mediaSize = MediaQuery.sizeOf(context);
    final viewPadding = MediaQuery.viewPaddingOf(context);

    final fallbackAnchor = Rect.fromCenter(
      center: Offset(mediaSize.width / 2.0, mediaSize.height - 40.0),
      width: 52,
      height: 40,
    );
    final anchorRect = widget.holdSession.anchorRect ?? fallbackAnchor;
    final anchorCenter = anchorRect.center;

    final isLeftSidebarAnchor =
        mediaSize.width >= 600 &&
        anchorCenter.dx < 240.0 &&
        anchorCenter.dy < mediaSize.height * 0.6;

    final activeColor = _slideCancelActive ? scheme.error : scheme.primary;
    final onActiveColor = _slideCancelActive
        ? scheme.onError
        : scheme.onPrimary;
    final statusText = _finishingAutoBook
        ? '正在识别语音…'
        : (_slideCancelActive ? '松开手指取消本次语音' : '正在聆听… 松开识别，上滑取消');

    final capsuleBg = isDark ? scheme.surfaceContainerHigh : scheme.surface;
    final capsuleCard = Material(
      color: capsuleBg,
      surfaceTintColor: Colors.transparent,
      elevation: 4,
      shadowColor: Colors.black.withValues(alpha: isDark ? 0.42 : 0.16),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_liveTranscript.isNotEmpty) ...[
              Container(
                key: const Key('voice_live_transcript'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                decoration: BoxDecoration(
                  color: tallyNestedSurfaceColor(scheme),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.graphic_eq_rounded,
                      size: 16,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        _liveTranscript,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_finishingAutoBook)
                  SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: scheme.primary,
                    ),
                  )
                else if (_slideCancelActive)
                  Icon(Icons.close_rounded, size: 16, color: scheme.error)
                else
                  AnimatedBuilder(
                    animation: _pulseController,
                    builder: (context, _) {
                      final t = _pulseController.value;
                      return Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (var i = 0; i < 3; i++)
                            Container(
                              width: 3,
                              height:
                                  8.0 +
                                  7.0 *
                                      (0.5 +
                                          0.5 *
                                              math.sin(
                                                (t * math.pi * 2) + (i * 1.2),
                                              )),
                              margin: EdgeInsets.only(right: i < 2 ? 2.5 : 0),
                              decoration: BoxDecoration(
                                color: scheme.primary,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    statusText,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: _slideCancelActive
                          ? scheme.error
                          : scheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );

    const margin = 16.0;
    final Widget positionedCapsule;
    if (isLeftSidebarAnchor) {
      final leftEdge = math
          .max(anchorRect.right + 14.0, anchorCenter.dx + _orbRadius + 14.0)
          .clamp(margin, math.max(margin, mediaSize.width - 200.0))
          .toDouble();
      final topEdge = (anchorCenter.dy - 26.0)
          .clamp(
            viewPadding.top + margin,
            math.max(viewPadding.top + margin, mediaSize.height - 120.0),
          )
          .toDouble();
      final availRightWidth = math.max(
        160.0,
        mediaSize.width - leftEdge - margin,
      );
      positionedCapsule = Positioned(
        left: leftEdge,
        top: topEdge,
        child: IgnorePointer(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: math.min(300.0, availRightWidth),
            ),
            child: capsuleCard,
          ),
        ),
      );
    } else {
      final bottomOffset =
          (mediaSize.height - anchorCenter.dy + _orbRadius + 14.0)
              .clamp(
                viewPadding.bottom + margin,
                math.max(viewPadding.bottom + margin, mediaSize.height - 120.0),
              )
              .toDouble();
      final horizAlign =
          (((anchorCenter.dx / math.max(1.0, mediaSize.width)) * 2.0) - 1.0)
              .clamp(-1.0, 1.0)
              .toDouble();
      positionedCapsule = Positioned(
        left: margin,
        right: margin,
        bottom: bottomOffset,
        child: IgnorePointer(
          child: Align(
            alignment: Alignment(horizAlign, 1.0),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: math.min(300.0, mediaSize.width - margin * 2),
              ),
              child: capsuleCard,
            ),
          ),
        ),
      );
    }

    return Focus(
      autofocus: true,
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape) {
          widget.holdSession.cancelHold();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Stack(
        key: const Key('voice_hold_inline_overlay'),
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: ColoredBox(
                color: Colors.black.withValues(alpha: isDark ? 0.22 : 0.12),
              ),
            ),
          ),
          Positioned.fill(
            key: const Key('voice_record_sheet'),
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned(
                  left: anchorCenter.dx - 46.0,
                  top: anchorCenter.dy - 46.0,
                  width: 92.0,
                  height: 92.0,
                  child: IgnorePointer(
                    child: AnimatedBuilder(
                      animation: _pulseController,
                      builder: (context, _) {
                        final t = _pulseController.value;
                        final scale = 0.86 + (0.28 * t);
                        final alpha = 0.26 - (0.16 * t);
                        return Transform.scale(
                          scale: scale,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: activeColor.withValues(alpha: alpha),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
                Positioned(
                  left: anchorCenter.dx - 36.0,
                  top: anchorCenter.dy - 36.0,
                  width: 72.0,
                  height: 72.0,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: activeColor.withValues(alpha: 0.22),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: anchorCenter.dx - _orbRadius,
                  top: anchorCenter.dy - _orbRadius,
                  width: _orbDiameter,
                  height: _orbDiameter,
                  child: IgnorePointer(
                    child: AnimatedContainer(
                      key: const Key('voice_record_hold_button'),
                      duration: const Duration(milliseconds: 140),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: activeColor,
                        boxShadow: [
                          BoxShadow(
                            color: activeColor.withValues(alpha: 0.34),
                            blurRadius: 14,
                            spreadRadius: 1,
                          ),
                        ],
                      ),
                      child: Icon(
                        _slideCancelActive
                            ? Icons.close_rounded
                            : Icons.mic_rounded,
                        size: 28,
                        color: onActiveColor,
                      ),
                    ),
                  ),
                ),
                positionedCapsule,
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _VoiceRecordSheetBody extends ConsumerStatefulWidget {
  const _VoiceRecordSheetBody({
    required this.sessionToken,
    required this.callerMessenger,
    required this.onClose,
    this.onPrefilled,
    this.initialDraft,
    this.pendingOutcomeFuture,
    this.holdSession,
    this.onReopenDraft,
  });

  final int sessionToken;
  final ScaffoldMessengerState? callerMessenger;
  final void Function([bool? saved]) onClose;
  final ValueChanged<SmartQuickPrefillResult>? onPrefilled;
  final VoiceRestoredDraft? initialDraft;
  final Future<_VoicePromotedOutcome>? pendingOutcomeFuture;
  final VoiceHoldSessionController? holdSession;
  final ValueChanged<VoiceRestoredDraft>? onReopenDraft;

  @override
  ConsumerState<_VoiceRecordSheetBody> createState() =>
      _VoiceRecordSheetBodyState();
}

class _VoiceRecordSheetBodyState extends ConsumerState<_VoiceRecordSheetBody>
    with WidgetsBindingObserver {
  final TextEditingController _amountController = TextEditingController();
  final TextEditingController _discountController = TextEditingController();
  final TextEditingController _remarkController = TextEditingController();
  final CommandIds _commandIds = CommandIds();
  int _nonce = 0;

  late final SpeechBridge _speechBridge;
  StreamSubscription<String>? _partialSub;
  StreamSubscription<String>? _finalSub;
  StreamSubscription<SpeechErrorEvent>? _errorSub;
  Completer<String>? _nativeFinalCompleter;

  bool _startingCapture = false;
  bool _awaitingPermissionPrompt = false;
  int _captureSessionGen = 0;
  bool _recording = false;
  bool _recordingViaWav = false;
  bool _slideCancelActive = false;
  bool _pendingExternalFinish = false;
  bool _processing = false;
  bool _submitting = false;

  bool get _captureActive => _startingCapture || _recording;
  bool get _isExternalHoldActive => widget.holdSession?.isHeld ?? false;

  String _liveTranscript = '';
  String? _error;
  String? _infoMessage;
  bool _showEngineSettingsShortcut = false;

  // Parsed confirm state
  bool _hasConfirmDraft = false;
  int _draftType = RecordType.expense;
  int? _draftCategoryId;
  int? _draftAssetId;
  int? _draftToAssetId;
  String? _draftSourceCurrency;
  int _draftTimeMs = 0;
  String _merchantKeyword = '';
  String _sourceBadge = '';
  bool _learnRule = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _draftTimeMs = DateTime.now().millisecondsSinceEpoch;
    final restored = widget.initialDraft;
    if (restored != null) {
      _hasConfirmDraft = true;
      _draftType = restored.type;
      _draftCategoryId = restored.categoryId;
      _draftAssetId = restored.assetId;
      _draftToAssetId = restored.toAssetId;
      _draftSourceCurrency = restored.sourceCurrency;
      _draftTimeMs = restored.recordTimeMs;
      _merchantKeyword = restored.merchantKeyword;
      _sourceBadge = restored.sourceBadge;
      _liveTranscript = restored.transcript;
      _amountController.text = restored.grossMoney.decimal;
      _discountController.text =
          restored.discount != null && !restored.discount!.isZero
          ? restored.discount!.decimal
          : '';
      _remarkController.text = restored.remark;
      _infoMessage = '已撤销自动入账，可修改后重新确认';
    }
    _speechBridge = ref.read(speechBridgeProvider);
    _partialSub = _speechBridge.onSpeechPartial.listen(_onNativePartial);
    _finalSub = _speechBridge.onSpeechFinal.listen(_onNativeFinal);
    _errorSub = _speechBridge.onSpeechError.listen(_onNativeError);
    final pendingFuture = widget.pendingOutcomeFuture;
    final hold = widget.holdSession;
    if (pendingFuture != null && restored == null) {
      _processing = true;
      unawaited(_consumePromotedOutcomeFuture(pendingFuture));
    } else if (hold != null && restored == null) {
      hold.addListener(_onExternalHoldChanged);
      if (hold.cancelled) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.onClose(false);
        });
      } else if (hold.isHeld) {
        _slideCancelActive = hold.slideCancelActive;
        unawaited(_startCapture());
      } else {
        unawaited(_preflightSpeechAvailability());
      }
    } else if (restored == null) {
      unawaited(_preflightSpeechAvailability());
    }
  }

  Future<void> _consumePromotedOutcomeFuture(
    Future<_VoicePromotedOutcome> outcomeFuture,
  ) async {
    try {
      final outcome = await outcomeFuture;
      if (!mounted) return;
      switch (outcome.kind) {
        case _VoicePromotedKind.tooShort:
          setState(() {
            _processing = false;
            _infoMessage = outcome.infoMessage;
          });
          return;
        case _VoicePromotedKind.failed:
          setState(() {
            _processing = false;
            _error = outcome.errorMessage;
            _showEngineSettingsShortcut = outcome.showEngineSettingsShortcut;
          });
          return;
        case _VoicePromotedKind.parsedDraft:
          final draft = outcome.parsedDraft!;
          _applyPreParsedDraft(draft);
          return;
        case _VoicePromotedKind.recorded:
          final clean = outcome.transcript.trim();
          if (clean.isEmpty) {
            setState(() {
              _processing = false;
              _error = '未识别到有效语音内容，请靠近麦克风再试一次';
            });
            return;
          }
          setState(() => _liveTranscript = clean);
          await _parseAndApplyTranscript(clean);
      }
    } on Failure catch (f) {
      if (!mounted) return;
      setState(() {
        _processing = false;
        _error = f.message;
        _showEngineSettingsShortcut =
            f.code == FailureCode.permissionDenied ||
            f.code == FailureCode.unsupportedCapability;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _processing = false;
        _error = safeMessage(e);
      });
    }
  }

  void _onExternalHoldChanged() {
    final hold = widget.holdSession;
    if (!mounted || hold == null) return;
    if (hold.cancelled) {
      _pendingExternalFinish = false;
      unawaited(
        _cancelCapture(bySlideUp: true).whenComplete(() {
          if (mounted) widget.onClose(false);
        }),
      );
      return;
    }
    if (hold.ended) {
      if (_startingCapture && !_recording) {
        _pendingExternalFinish = true;
      } else if (_recording) {
        unawaited(_finishCaptureAndParse());
      }
      return;
    }
    if (hold.slideCancelActive != _slideCancelActive) {
      setState(() => _slideCancelActive = hold.slideCancelActive);
    }
  }

  Future<void> _preflightSpeechAvailability({
    bool clearStaleError = false,
  }) async {
    try {
      final ocrSvc = await ref.read(ocrServiceProvider.future);
      final speechCfg = await ocrSvc.getSpeechConfig();
      if (!mounted || _captureActive || _hasConfirmDraft || _processing) {
        return;
      }
      if (speechCfg.mode == SpeechEngineMode.customHttp) {
        if (!speechCfg.isCustomHttpConfigured) {
          setState(() {
            _error = '尚未配置自定义语音接口地址与模型名称';
            _showEngineSettingsShortcut = true;
          });
          return;
        }
        final wavCap = await _speechBridge.getWavCaptureCapability();
        if (!mounted || _captureActive || _hasConfirmDraft || _processing) {
          return;
        }
        if (!wavCap.supported) {
          setState(() {
            _error = wavCap.statusLabel.trim().isNotEmpty
                ? wavCap.statusLabel.trim()
                : '当前设备未检测到可用麦克风录音能力';
            _showEngineSettingsShortcut = true;
          });
        } else if (clearStaleError && _showEngineSettingsShortcut) {
          setState(() {
            _error = null;
            _showEngineSettingsShortcut = false;
          });
        }
      } else {
        final sttCap = await _speechBridge.getCapability();
        if (!mounted || _captureActive || _hasConfirmDraft || _processing) {
          return;
        }
        if (!sttCap.supported) {
          setState(() {
            _error = sttCap.statusLabel.trim().isNotEmpty
                ? sttCap.statusLabel.trim()
                : '当前设备不支持系统端侧语音识别，可切换自定义语音接口';
            _showEngineSettingsShortcut = true;
          });
        } else if (clearStaleError && _showEngineSettingsShortcut) {
          setState(() {
            _error = null;
            _showEngineSettingsShortcut = false;
          });
        }
      }
    } catch (_) {
      // Ignore preflight capability probe failures; interactive capture handles errors.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive && _awaitingPermissionPrompt) {
      return;
    }
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.inactive) {
      if (_captureActive) {
        unawaited(_cancelCapture());
      }
    }
  }

  @override
  void dispose() {
    if (_activeVoiceSheetToken == widget.sessionToken) {
      _activeVoiceSheetToken = null;
    }
    widget.holdSession?.removeListener(_onExternalHoldChanged);
    WidgetsBinding.instance.removeObserver(this);
    _captureSessionGen++;
    if (_recording) {
      if (_recordingViaWav) {
        unawaited(_speechBridge.cancelWavRecording());
      } else {
        unawaited(_speechBridge.cancelListening());
      }
    } else if (_startingCapture) {
      unawaited(_speechBridge.cancelWavRecording());
      unawaited(_speechBridge.cancelListening());
    }
    _partialSub?.cancel();
    _finalSub?.cancel();
    _errorSub?.cancel();
    _amountController.dispose();
    _discountController.dispose();
    _remarkController.dispose();
    super.dispose();
  }

  void _onNativePartial(String text) {
    if (!mounted || !_recording || _recordingViaWav) return;
    setState(() {
      _liveTranscript = text;
    });
  }

  void _onNativeFinal(String text) {
    final trimmed = text.trim();
    if (trimmed.isNotEmpty) {
      _liveTranscript = trimmed;
    }
    final completer = _nativeFinalCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete(_liveTranscript);
      return;
    }
    if (!mounted || !_recording || _recordingViaWav) return;
    setState(() {
      _recording = false;
    });
    if (_liveTranscript.trim().isNotEmpty) {
      unawaited(_parseAndApplyTranscript(_liveTranscript));
    }
  }

  void _onNativeError(SpeechErrorEvent event) {
    final completer = _nativeFinalCompleter;
    if (completer != null && !completer.isCompleted) {
      if (_liveTranscript.trim().isNotEmpty) {
        completer.complete(_liveTranscript);
      } else {
        completer.completeError(_VoiceNativeErrorException(event));
      }
      return;
    }
    // Ignore stale teardown errors after the capture session already finished
    // (e.g. post-900ms timeout fallback while `_hasConfirmDraft` is visible).
    if (!mounted || !_captureActive) return;
    _captureSessionGen++;
    setState(() {
      _startingCapture = false;
      _recording = false;
      _processing = false;
      _error = event.message;
      _showEngineSettingsShortcut = _shouldShowEngineSettingsForErrorCode(
        event.code,
      );
    });
  }

  bool _isLifecycleInactiveForMic() {
    final lc = WidgetsBinding.instance.lifecycleState;
    if (lc == AppLifecycleState.inactive && _awaitingPermissionPrompt) {
      return false;
    }
    return lc == AppLifecycleState.paused ||
        lc == AppLifecycleState.hidden ||
        lc == AppLifecycleState.inactive ||
        lc == AppLifecycleState.detached;
  }

  Future<bool> _isAppLockedForMic() async {
    final lockCheck = ref
        .read(appLockSessionProvider.notifier)
        .evaluateEffectiveLockedOrAsync();
    return lockCheck is Future<bool> ? await lockCheck : lockCheck;
  }

  Future<void> _startCapture() async {
    if (_captureActive || _processing || _submitting) return;
    if (_isLifecycleInactiveForMic()) return;
    if (!mounted) return;
    final myGen = ++_captureSessionGen;
    setState(() {
      _startingCapture = true;
      _error = null;
      _infoMessage = null;
      _showEngineSettingsShortcut = false;
      _slideCancelActive = false;
      _liveTranscript = '';
    });

    bool isSessionCancelled() =>
        !mounted || myGen != _captureSessionGen || _isLifecycleInactiveForMic();

    void handleEarlyAbortIfReleased() {
      if (!_pendingExternalFinish || !mounted) return;
      _pendingExternalFinish = false;
    }

    try {
      if (await _isAppLockedForMic() || isSessionCancelled()) {
        if (mounted && myGen == _captureSessionGen) {
          setState(() => _startingCapture = false);
        }
        handleEarlyAbortIfReleased();
        return;
      }
      final ocrSvc = await ref.read(ocrServiceProvider.future);
      final speechCfg = await ocrSvc.getSpeechConfig();
      if (isSessionCancelled() || await _isAppLockedForMic()) {
        if (mounted && myGen == _captureSessionGen) {
          setState(() => _startingCapture = false);
        }
        handleEarlyAbortIfReleased();
        return;
      }
      final bridge = _speechBridge;

      if (speechCfg.mode == SpeechEngineMode.customHttp) {
        if (!speechCfg.isCustomHttpConfigured) {
          if (mounted && myGen == _captureSessionGen) {
            setState(() {
              _startingCapture = false;
              _error = '尚未配置自定义语音接口地址与模型名称';
              _showEngineSettingsShortcut = true;
            });
            _pendingExternalFinish = false;
          }
          return;
        }
        final wavCap = await bridge.getWavCaptureCapability();
        if (isSessionCancelled() || await _isAppLockedForMic()) {
          if (mounted && myGen == _captureSessionGen) {
            setState(() => _startingCapture = false);
          }
          handleEarlyAbortIfReleased();
          return;
        }
        if (!wavCap.supported) {
          throw Failure(
            wavCap.permissionGranted
                ? FailureCode.unsupportedCapability
                : FailureCode.permissionDenied,
            wavCap.statusLabel.trim().isNotEmpty
                ? wavCap.statusLabel.trim()
                : '当前设备未检测到可用麦克风录音能力',
          );
        }
        if (!wavCap.permissionGranted) {
          _awaitingPermissionPrompt = true;
          final bool granted;
          try {
            granted = await bridge.requestMicrophonePermission();
          } finally {
            _awaitingPermissionPrompt = false;
          }
          if (!granted) {
            final customMsg = bridge is InMemorySpeechBridge
                ? bridge.permissionDeniedMessage
                : null;
            throw Failure(
              FailureCode.permissionDenied,
              customMsg ?? '未获得麦克风权限，请在系统设置中授权',
            );
          }
        }
        _recordingViaWav = true;
        _awaitingPermissionPrompt = !wavCap.permissionGranted;
        final bool ok;
        try {
          ok = await bridge.startWavRecording();
        } finally {
          _awaitingPermissionPrompt = false;
        }
        if (isSessionCancelled() || await _isAppLockedForMic()) {
          await bridge.cancelWavRecording();
          if (mounted && myGen == _captureSessionGen) {
            setState(() => _startingCapture = false);
          }
          handleEarlyAbortIfReleased();
          return;
        }
        if (!ok) {
          throw const Failure(FailureCode.validation, '无法启动麦克风录音，请检查权限');
        }
        setState(() {
          _startingCapture = false;
          _recording = true;
          _recordingViaWav = true;
          if (widget.holdSession?.isHeld == true) {
            _slideCancelActive = widget.holdSession!.slideCancelActive;
          }
        });
        if (_pendingExternalFinish && mounted) {
          _pendingExternalFinish = false;
          unawaited(_finishCaptureAndParse());
        }
      } else {
        final sttCap = await bridge.getCapability();
        if (isSessionCancelled() || await _isAppLockedForMic()) {
          if (mounted && myGen == _captureSessionGen) {
            setState(() => _startingCapture = false);
          }
          handleEarlyAbortIfReleased();
          return;
        }
        if (!sttCap.supported) {
          throw Failure(
            sttCap.permissionGranted
                ? FailureCode.unsupportedCapability
                : FailureCode.permissionDenied,
            sttCap.statusLabel.trim().isNotEmpty
                ? sttCap.statusLabel.trim()
                : '当前设备不支持系统端侧语音识别，可切换自定义语音接口',
          );
        }
        if (!sttCap.permissionGranted) {
          _awaitingPermissionPrompt = true;
          final bool granted;
          try {
            granted = await bridge.requestMicrophonePermission();
          } finally {
            _awaitingPermissionPrompt = false;
          }
          if (!granted) {
            final customMsg = bridge is InMemorySpeechBridge
                ? bridge.permissionDeniedMessage
                : null;
            throw Failure(
              FailureCode.permissionDenied,
              customMsg ?? '未获得麦克风权限，请在系统设置中授权',
            );
          }
        }
        _recordingViaWav = false;
        _awaitingPermissionPrompt = !sttCap.permissionGranted;
        final bool ok;
        try {
          ok = await bridge.startListening(locale: 'zh-CN');
        } finally {
          _awaitingPermissionPrompt = false;
        }
        if (isSessionCancelled() || await _isAppLockedForMic()) {
          await bridge.cancelListening();
          if (mounted && myGen == _captureSessionGen) {
            setState(() => _startingCapture = false);
          }
          handleEarlyAbortIfReleased();
          return;
        }
        if (!ok) {
          throw const Failure(FailureCode.validation, '无法启动语音识别，请检查麦克风权限');
        }
        setState(() {
          _startingCapture = false;
          _recording = true;
          _recordingViaWav = false;
          if (widget.holdSession?.isHeld == true) {
            _slideCancelActive = widget.holdSession!.slideCancelActive;
          }
        });
        if (_pendingExternalFinish && mounted) {
          _pendingExternalFinish = false;
          unawaited(_finishCaptureAndParse());
        }
      }
    } on Failure catch (f) {
      if (!mounted || myGen != _captureSessionGen) return;
      _pendingExternalFinish = false;
      setState(() {
        _startingCapture = false;
        _recording = false;
        _error = f.message;
        _showEngineSettingsShortcut =
            f.code == FailureCode.permissionDenied ||
            f.code == FailureCode.unsupportedCapability;
      });
    } catch (e) {
      if (!mounted || myGen != _captureSessionGen) return;
      _pendingExternalFinish = false;
      setState(() {
        _startingCapture = false;
        _recording = false;
        _error = safeMessage(e);
      });
    }
  }

  Future<void> _cancelCapture({
    bool bySlideUp = false,
    String? customInfoMessage,
  }) async {
    if (!_captureActive) return;
    _captureSessionGen++;
    final wasRecording = _recording;
    final viaWav = _recordingViaWav;
    setState(() {
      _startingCapture = false;
      _recording = false;
      _slideCancelActive = false;
      _liveTranscript = '';
      _infoMessage = customInfoMessage ?? (bySlideUp ? '已上滑取消本次语音' : '已取消本次录音');
    });
    final bridge = _speechBridge;
    if (wasRecording) {
      if (viaWav) {
        await bridge.cancelWavRecording();
      } else {
        await bridge.cancelListening();
      }
    } else {
      await bridge.cancelWavRecording();
      await bridge.cancelListening();
    }
  }

  Future<void> _finishCaptureAndParse() async {
    if (_startingCapture && !_recording) {
      const shortMsg = '说话时间过短，请按住麦克风说话后松开';
      await _cancelCapture(customInfoMessage: shortMsg);
      return;
    }
    if (!_recording || _processing) return;
    _captureSessionGen++;
    final viaWav = _recordingViaWav;
    setState(() {
      _startingCapture = false;
      _recording = false;
      _slideCancelActive = false;
      _processing = true;
      _error = null;
    });

    final bridge = ref.read(speechBridgeProvider);
    try {
      String transcript;
      if (viaWav) {
        final wavBytes = await bridge.stopWavRecording();
        final ocrSvc = await ref.read(ocrServiceProvider.future);
        final speechCfg = await ocrSvc.getSpeechConfig();
        final transcriber = ref.read(speechTranscriberProvider);
        transcript = await transcriber.transcribeWav(
          wavBytes,
          config: speechCfg,
        );
      } else {
        final completer = Completer<String>();
        _nativeFinalCompleter = completer;
        await bridge.stopListening();
        try {
          transcript = await completer.future.timeout(
            const Duration(milliseconds: 900),
            onTimeout: () => _liveTranscript,
          );
        } finally {
          _nativeFinalCompleter = null;
        }
      }
      if (!mounted) return;
      final cleanTranscript = transcript.trim();
      if (cleanTranscript.isEmpty) {
        setState(() {
          _processing = false;
          _error = '未识别到有效语音内容，请靠近麦克风再试一次';
        });
        return;
      }
      setState(() => _liveTranscript = cleanTranscript);
      await _parseAndApplyTranscript(cleanTranscript);
    } on _VoiceNativeErrorException catch (ne) {
      if (!mounted) return;
      setState(() {
        _processing = false;
        _error = ne.event.message;
        _showEngineSettingsShortcut = _shouldShowEngineSettingsForErrorCode(
          ne.event.code,
        );
      });
    } on Failure catch (f) {
      if (!mounted) return;
      setState(() {
        _processing = false;
        _error = f.message;
        _showEngineSettingsShortcut =
            f.code == FailureCode.permissionDenied ||
            f.code == FailureCode.unsupportedCapability;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _processing = false;
        _error = safeMessage(e);
      });
    }
  }

  void _applyPreParsedDraft(_VoicePreParsedDraft draft) {
    setState(() {
      _processing = false;
      _hasConfirmDraft = true;
      _draftType = draft.type;
      _draftCategoryId = draft.categoryId;
      _draftAssetId = draft.assetId;
      _draftToAssetId = draft.toAssetId;
      _draftSourceCurrency = draft.sourceCurrency;
      _draftTimeMs = draft.recordTimeMs;
      _merchantKeyword = draft.merchantKeyword;
      _sourceBadge = draft.sourceBadge;
      _liveTranscript = draft.transcript;
      _learnRule = false;
      _amountController.text = draft.grossMoney.decimal;
      _discountController.text =
          draft.discount != null && !draft.discount!.isZero
          ? draft.discount!.decimal
          : '';
      _remarkController.text = draft.remark;
      _infoMessage = draft.infoMessage;
    });
  }

  Future<void> _parseAndApplyTranscript(String rawTranscript) async {
    final raw = rawTranscript.trim();
    if (raw.isEmpty) return;
    setState(() {
      _processing = true;
      _error = null;
      _infoMessage = null;
    });

    final eval = await _evaluateTranscriptAndMaybeAutoBook(
      ref: ref,
      rawTranscript: raw,
      allowAutoDirectBook: widget.onPrefilled == null,
      commandIds: _commandIds,
      nextNonce: () => _nonce++,
      isInactiveOrLocked: () async =>
          !mounted ||
          _isLifecycleInactiveForMic() ||
          await _isAppLockedForMic(),
      callerMessenger: widget.callerMessenger,
      onReopenDraft: widget.onReopenDraft,
      onAutoBookedClose: () => widget.onClose(true),
    );
    if (!mounted || eval == null) return;
    switch (eval.kind) {
      case _VoicePromotedKind.parsedDraft:
        _applyPreParsedDraft(eval.parsedDraft!);
      case _VoicePromotedKind.failed:
        setState(() {
          _processing = false;
          _error = eval.errorMessage;
          _showEngineSettingsShortcut = eval.showEngineSettingsShortcut;
        });
      case _VoicePromotedKind.tooShort:
        setState(() {
          _processing = false;
          _infoMessage = eval.infoMessage;
        });
      case _VoicePromotedKind.recorded:
        setState(() => _processing = false);
    }
  }

  Future<void> _pickDateTime() async {
    final current = DateTime.fromMillisecondsSinceEpoch(_draftTimeMs);
    final date = await showDatePicker(
      context: context,
      initialDate: current,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (date == null || !mounted) return;
    final tod = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(current),
    );
    if (!mounted) return;
    final next = DateTime(
      date.year,
      date.month,
      date.day,
      tod?.hour ?? current.hour,
      tod?.minute ?? current.minute,
    );
    setState(() => _draftTimeMs = next.millisecondsSinceEpoch);
  }

  Future<void> _maybeSaveLearnedRule({
    required int bookId,
    required int type,
    required int? categoryId,
    required int? assetId,
    required int? toAssetId,
    required String keyword,
  }) async {
    if (!_learnRule) return;
    final cleanKey = keyword.trim();
    if (cleanKey.isEmpty ||
        cleanKey.length > 100 ||
        !isAutoMapRuleKey(cleanKey)) {
      return;
    }
    final info = AutoMapInfo(
      recordType: type,
      mapCategoryId: type == RecordType.transfer ? null : categoryId,
      mapAssetId: assetId,
      toAssetId: type == RecordType.transfer ? toAssetId : null,
      bookId: bookId,
    );
    if (!info.hasAnyMapping) return;
    try {
      final autoService = await ref.read(autoBillServiceProvider.future);
      final rules = await autoService.listRules();
      final existing = rules
          .where((r) => r.key.trim().toLowerCase() == cleanKey.toLowerCase())
          .firstOrNull;
      final merged = existing == null
          ? info
          : AutoMapInfo(
              raw: existing.info.raw,
              recordType: info.recordType ?? existing.info.recordType,
              mapCategoryId: info.mapCategoryId ?? existing.info.mapCategoryId,
              mapAssetId: info.mapAssetId ?? existing.info.mapAssetId,
              toAssetId: info.toAssetId ?? existing.info.toAssetId,
              bookId: info.bookId ?? existing.info.bookId,
              remark: existing.info.remark,
              allowAutoConfirm: existing.info.allowAutoConfirm,
            );
      await autoService.saveRule(
        commandId: _commandIds.forPayload([
          'voice-learn-rule',
          _nonce++,
          existing?.id,
          cleanKey,
          merged.encode(),
        ]),
        id: existing?.id,
        key: cleanKey,
        info: merged,
      );
      unawaited(autoService.syncNativeConfig());
    } catch (_) {
      // Non-blocking convenience rule persistence.
    }
  }

  Future<void> _confirmSave(
    List<RecordCategory> categories,
    List<Asset> assets,
    int bookId,
  ) async {
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _error = null;
    });

    try {
      final grossMoney = parseUrlMoney(
        _amountController.text,
        fieldLabel: '金额',
      );
      Money? discount;
      final discRaw = _discountController.text.trim();
      if (discRaw.isNotEmpty) {
        final parsedDisc = parseUrlMoney(
          discRaw,
          fieldLabel: '优惠金额',
          allowZero: true,
        );
        if (parsedDisc.units > grossMoney.units) {
          throw const Failure(FailureCode.validation, '优惠金额不能大于账单金额');
        }
        if (!parsedDisc.isZero) discount = parsedDisc;
      }

      final wantCatType = _draftType == RecordType.income
          ? RecordType.income
          : RecordType.expense;
      final dirCats = filterVisibleCategories(categories, type: wantCatType);
      final validCatId = _draftType == RecordType.transfer
          ? null
          : (dirCats.any((c) => c.id == _draftCategoryId)
                ? _draftCategoryId
                : null);
      final validAssetId = assets.any((a) => a.id == _draftAssetId)
          ? _draftAssetId
          : null;
      final validToAssetId = assets.any((a) => a.id == _draftToAssetId)
          ? _draftToAssetId
          : null;

      if (_draftType == RecordType.transfer) {
        if (validAssetId == null || validToAssetId == null) {
          throw const Failure(FailureCode.validation, '转账必须同时选择转出账户与转入账户');
        }
        if (validAssetId == validToAssetId) {
          throw const Failure(FailureCode.validation, '转出账户和转入账户不能相同');
        }
      } else if (validCatId == null) {
        throw const Failure(FailureCode.validation, '请选择账单分类');
      }

      final cleanRemark = _remarkController.text.trim();
      final learnKeyword = _merchantKeyword.trim().isNotEmpty
          ? _merchantKeyword.trim()
          : cleanRemark;
      await _maybeSaveLearnedRule(
        bookId: bookId,
        type: _draftType,
        categoryId: validCatId,
        assetId: validAssetId,
        toAssetId: validToAssetId,
        keyword: learnKeyword,
      );

      if (widget.onPrefilled != null) {
        widget.onPrefilled!(
          SmartQuickPrefillResult(
            type: _draftType,
            money: grossMoney,
            discount: discount,
            sourceCurrency: _draftSourceCurrency,
            categoryId: validCatId,
            assetId: validAssetId,
            toAssetId: validToAssetId,
            remark: cleanRemark,
            recordTimeMs: _draftTimeMs,
          ),
        );
        if (mounted) widget.onClose(true);
        return;
      }

      final db = await ref.read(databaseProvider.future);
      final ledger = await ref.read(ledgerServiceProvider.future);
      final netMoney = discount != null ? grossMoney - discount : grossMoney;
      final primaryAsset = assets
          .where((a) => a.id == validAssetId)
          .firstOrNull;
      final secondaryAsset = _draftType == RecordType.transfer
          ? assets.where((a) => a.id == validToAssetId).firstOrNull
          : null;
      final (bookedNetMoney, bookedDiscount, extra) = await _buildCurrencyExtra(
        db: db,
        recordType: _draftType,
        grossMoney: grossMoney,
        netMoney: netMoney,
        discount: discount,
        explicitSourceCurrency: _draftSourceCurrency,
        primaryAsset: primaryAsset,
        secondaryAsset: secondaryAsset,
      );

      final seed = _commandIds.forPayload([
        'voice-manual-save',
        _nonce++,
        bookId,
        _draftType,
        grossMoney.toJson(),
        discount?.toJson(),
        validCatId,
        validAssetId,
        validToAssetId,
        cleanRemark,
        _draftTimeMs,
      ]);
      final cmdHash = sha256
          .convert(utf8.encode(seed))
          .toString()
          .substring(0, 48);
      await ledger.saveRecord(
        commandId: 'voice-m:$cmdHash',
        draft: RecordDraft(
          type: _draftType,
          money: bookedNetMoney,
          bookId: bookId,
          recordTime: _draftTimeMs,
          categoryId: _draftType == RecordType.transfer ? noRef : validCatId!,
          assetId: _draftType == RecordType.transfer
              ? noRef
              : (validAssetId ?? noRef),
          fromAssetId: _draftType == RecordType.transfer
              ? validAssetId!
              : noRef,
          toAssetId: _draftType == RecordType.transfer
              ? validToAssetId!
              : noRef,
          remark: cleanRemark,
          discount: bookedDiscount,
          extra: extra,
        ),
      );

      final bookedCode =
          normalizeCurrency(primaryAsset?.currency) ?? baseCurrency;
      final symbol = await _resolveCurrencySymbol(db, bookedCode);
      await syncDesktopWidgetsBestEffort(ref);
      if (mounted) {
        ref.invalidate(widgetSnapshotProvider);
      }

      if (!mounted) return;
      widget.callerMessenger
        ?..clearSnackBars()
        ..showSnackBar(
          SnackBar(content: Text('已确认入账 $symbol${bookedNetMoney.decimal}')),
        );
      widget.onClose(true);
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  void _openEngineSettings() {
    unawaited(
      pushDesktopModalOrMaterialRoute<bool>(
        context,
        maxWidth: 560,
        maxHeight: 720,
        child: const OcrAiSettingsPage(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<AppLockSessionState>(appLockSessionProvider, (prev, next) {
      if (next.isLocked && _captureActive) {
        unawaited(_cancelCapture());
      }
    });
    ref.listen<AsyncValue<SpeechEngineConfig>>(speechEngineConfigProvider, (
      prev,
      next,
    ) {
      if (next.hasValue && !_captureActive && !_hasConfirmDraft) {
        unawaited(_preflightSpeechAvailability(clearStaleError: true));
      }
    });
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final horizontalPad = isDialog ? 20.0 : 16.0;

    final bookId = ref.watch(currentBookIdProvider).value ?? 1;
    final categories =
        ref.watch(categoriesProvider(bookId)).value ?? const <RecordCategory>[];
    final links = ref.watch(assetBooksProvider).value ?? const <AssetBook>[];
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    final assets = (ref.watch(assetsProvider).value ?? const <Asset>[])
        .where(
          (a) =>
              a.type != AssetType.debt &&
              a.status == AssetStatus.active &&
              (boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId)),
        )
        .toList(growable: false);
    final diyConfig =
        ref.watch(diyToolbarConfigProvider).value ??
        DiyToolbarConfig.defaults();
    final configuredDefaultId = diyConfig.autoSelectDefaultAccount
        ? diyConfig.defaultAccountId
        : noRef;
    final speechCfg =
        ref.watch(speechEngineConfigProvider).value ??
        const SpeechEngineConfig();

    final wantCatType = _draftType == RecordType.income
        ? RecordType.income
        : RecordType.expense;
    final dirCats = filterVisibleCategories(categories, type: wantCatType);
    final validCatId = dirCats.any((c) => c.id == _draftCategoryId)
        ? _draftCategoryId
        : null;
    final validAssetId = assets.any((a) => a.id == _draftAssetId)
        ? _draftAssetId
        : null;
    final validToAssetId = assets.any((a) => a.id == _draftToAssetId)
        ? _draftToAssetId
        : null;

    final selectedAssetCurr = normalizeCurrency(
      assets.where((a) => a.id == validAssetId).firstOrNull?.currency,
    );
    final effectiveCurr =
        normalizeCurrency(_draftSourceCurrency) ??
        selectedAssetCurr ??
        baseCurrency;
    final amountLabel = effectiveCurr == 'CNY' ? '金额（元）' : '金额（$effectiveCurr）';
    final discountLabel = effectiveCurr == 'CNY'
        ? '优惠减免（元，可选）'
        : '优惠减免（$effectiveCurr，可选）';

    final catMap = {for (final c in categories) c.id: c.name};
    final assetMap = {for (final a in assets) a.id: a.name};
    final learnKeywordDisplay = _merchantKeyword.trim().isNotEmpty
        ? _merchantKeyword.trim()
        : _remarkController.text.trim();
    final canShowLearnToggle =
        learnKeywordDisplay.isNotEmpty && isAutoMapRuleKey(learnKeywordDisplay);
    final targetSummary = _draftType == RecordType.transfer
        ? '${assetMap[validAssetId] ?? '转出'} → ${assetMap[validToAssetId] ?? '转入'}'
        : [
            if (validCatId != null && catMap[validCatId] != null)
              catMap[validCatId]!,
            assetMap[validAssetId] ?? '未选账户',
          ].join(' · ');

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            horizontalPad,
            isDialog ? 14 : 2,
            isDialog ? 10 : horizontalPad,
            8,
          ),
          child: Row(
            children: [
              Icon(Icons.mic_rounded, size: 20, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '语音记账',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: tallyNestedSurfaceColor(scheme),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  speechCfg.mode == SpeechEngineMode.customHttp
                      ? '自定义接口'
                      : '系统端侧',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (isDialog) ...[
                const SizedBox(width: 8),
                CloseButton(onPressed: () => widget.onClose()),
              ],
            ],
          ),
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(horizontalPad, 4, horizontalPad, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!_hasConfirmDraft) ...[
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: tallyNestedSurfaceColor(scheme),
                      borderRadius: BorderRadius.circular(kTallyNestedRadius),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '支持一句话说出金额、账户、分类与双账户转账：',
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '· 支出：“早饭买煎饼微信花了9块5”\n'
                          '· 收入：“发工资招行储蓄卡入账8500”\n'
                          '· 转账：“用招行储蓄卡还招行信用卡3500”',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            height: 1.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                ],
                if (_liveTranscript.isNotEmpty) ...[
                  Container(
                    key: const Key('voice_live_transcript'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: tallyNestedSurfaceColor(scheme),
                      borderRadius: BorderRadius.circular(kTallyNestedRadius),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.graphic_eq_rounded,
                          size: 18,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _liveTranscript,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (_error != null) ...[
                  Container(
                    key: const Key('voice_permission_banner'),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: scheme.errorContainer,
                      borderRadius: BorderRadius.circular(kTallyNestedRadius),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _error!,
                          style: TextStyle(color: scheme.onErrorContainer),
                        ),
                        if (_showEngineSettingsShortcut) ...[
                          const SizedBox(height: 8),
                          TallySoftButton.icon(
                            key: const Key('voice_open_engine_settings_button'),
                            compact: true,
                            onPressed: _openEngineSettings,
                            icon: const Icon(Icons.tune_rounded, size: 16),
                            label: const Text('打开智能识别引擎设置'),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (_infoMessage != null) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(kTallyNestedRadius),
                    ),
                    child: Text(
                      _infoMessage!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSecondaryContainer,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (!_hasConfirmDraft) ...[
                  Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GestureDetector(
                          key: const Key('voice_record_hold_button'),
                          onTap: _processing
                              ? null
                              : (_captureActive
                                    ? _finishCaptureAndParse
                                    : _startCapture),
                          onLongPressStart: _processing
                              ? null
                              : (_) => unawaited(_startCapture()),
                          onLongPressMoveUpdate: !_captureActive
                              ? null
                              : (details) {
                                  final cancel =
                                      details.localOffsetFromOrigin.dy < -36.0;
                                  if (cancel != _slideCancelActive) {
                                    setState(() => _slideCancelActive = cancel);
                                  }
                                },
                          onLongPressEnd: !_captureActive
                              ? null
                              : (_) {
                                  if (_slideCancelActive) {
                                    unawaited(_cancelCapture(bySlideUp: true));
                                  } else {
                                    unawaited(_finishCaptureAndParse());
                                  }
                                },
                          onLongPressCancel: !_captureActive
                              ? null
                              : () => unawaited(_cancelCapture()),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 140),
                            width: 84,
                            height: 84,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: _slideCancelActive
                                  ? scheme.errorContainer
                                  : (_captureActive
                                        ? scheme.primary
                                        : tallySoftButtonFillColor(scheme)),
                            ),
                            child: Icon(
                              _slideCancelActive
                                  ? Icons.close_rounded
                                  : (_captureActive
                                        ? Icons.mic_rounded
                                        : Icons.mic_none_rounded),
                              size: 36,
                              color: _slideCancelActive
                                  ? scheme.onErrorContainer
                                  : (_captureActive
                                        ? scheme.onPrimary
                                        : scheme.primary),
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          _processing
                              ? '正在解析语音内容…'
                              : (_slideCancelActive
                                    ? '松开手指取消本次语音'
                                    : (_captureActive
                                          ? '正在聆听… 松开识别，上滑取消'
                                          : '按住说话，或轻点开始录音')),
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: _slideCancelActive
                                ? scheme.error
                                : scheme.onSurface,
                          ),
                        ),
                        if (_recording && !_isExternalHoldActive) ...[
                          const SizedBox(height: 12),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              TallySoftButton.icon(
                                key: const Key('voice_record_cancel_button'),
                                compact: true,
                                onPressed: _cancelCapture,
                                icon: const Icon(Icons.close_rounded, size: 16),
                                label: const Text('取消'),
                              ),
                              const SizedBox(width: 12),
                              FilledButton.icon(
                                key: const Key('voice_record_finish_button'),
                                onPressed: _finishCaptureAndParse,
                                icon: const Icon(Icons.check_rounded, size: 16),
                                label: const Text('说完了'),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ] else ...[
                  Column(
                    key: const Key('voice_confirm_card'),
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '核对语音识别结果',
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (_sourceBadge.isNotEmpty)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.primaryContainer,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                _sourceBadge,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onPrimaryContainer,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<int>(
                          key: const Key('voice_confirm_type_segment'),
                          showSelectedIcon: false,
                          segments: const [
                            ButtonSegment(
                              value: RecordType.expense,
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text('支出', maxLines: 1, softWrap: false),
                              ),
                            ),
                            ButtonSegment(
                              value: RecordType.income,
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text('收入', maxLines: 1, softWrap: false),
                              ),
                            ),
                            ButtonSegment(
                              value: RecordType.transfer,
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text('转账', maxLines: 1, softWrap: false),
                              ),
                            ),
                          ],
                          selected: {_draftType},
                          onSelectionChanged: (s) =>
                              setState(() => _draftType = s.first),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        key: const Key('voice_confirm_amount_input'),
                        controller: _amountController,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        decoration: InputDecoration(labelText: amountLabel),
                      ),
                      if (_discountController.text.trim().isNotEmpty) ...[
                        const SizedBox(height: 12),
                        TextField(
                          key: const Key('voice_confirm_discount_input'),
                          controller: _discountController,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          decoration: InputDecoration(labelText: discountLabel),
                        ),
                      ],
                      if (_draftType != RecordType.transfer) ...[
                        const SizedBox(height: 12),
                        LayoutBuilder(
                          builder: (context, constraints) {
                            final catSelect = TallySelectField<int?>(
                              key: const Key('voice_confirm_category_field'),
                              label: '分类',
                              value: validCatId,
                              options: buildNullableCategorySelectOptions(
                                dirCats,
                                noneLabel: '待选分类',
                              ),
                              onChanged: (v) =>
                                  setState(() => _draftCategoryId = v),
                            );
                            final assetSelect = TallyAccountSelectField(
                              key: const Key('voice_confirm_asset_field'),
                              label: '资金账户',
                              assets: assets,
                              value: validAssetId,
                              allowNone: true,
                              noneLabel: '不指定账户',
                              defaultAccountId: configuredDefaultId,
                              onChanged: (v) =>
                                  setState(() => _draftAssetId = v),
                            );
                            if (constraints.maxWidth < 440) {
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  catSelect,
                                  const SizedBox(height: 10),
                                  assetSelect,
                                ],
                              );
                            }
                            return Row(
                              children: [
                                Expanded(child: catSelect),
                                const SizedBox(width: 10),
                                Expanded(child: assetSelect),
                              ],
                            );
                          },
                        ),
                      ] else ...[
                        const SizedBox(height: 12),
                        TallyAccountSelectField(
                          key: const Key('voice_confirm_asset_field'),
                          label: '转出账户',
                          assets: assets,
                          value: validAssetId,
                          allowNone: false,
                          defaultAccountId: configuredDefaultId,
                          onChanged: (v) => setState(() => _draftAssetId = v),
                        ),
                        const SizedBox(height: 12),
                        TallyAccountSelectField(
                          key: const Key('voice_confirm_to_asset_field'),
                          label: '转入账户',
                          assets: assets,
                          value: validToAssetId,
                          allowNone: false,
                          defaultAccountId: configuredDefaultId,
                          onChanged: (v) => setState(() => _draftToAssetId = v),
                        ),
                      ],
                      const SizedBox(height: 12),
                      TextField(
                        key: const Key('voice_confirm_remark_input'),
                        controller: _remarkController,
                        onChanged: (_) => setState(() {}),
                        decoration: const InputDecoration(labelText: '备注'),
                      ),
                      const SizedBox(height: 10),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TallySoftButton.icon(
                          key: const Key('voice_confirm_time_button'),
                          compact: true,
                          onPressed: _pickDateTime,
                          icon: const Icon(Icons.schedule, size: 16),
                          label: Text(
                            formatDateTime(
                              DateTime.fromMillisecondsSinceEpoch(_draftTimeMs),
                            ),
                          ),
                        ),
                      ),
                      if (canShowLearnToggle) ...[
                        const SizedBox(height: 4),
                        CheckboxListTile(
                          key: const Key('voice_confirm_learn_rule_toggle'),
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          value: _learnRule,
                          onChanged: (v) =>
                              setState(() => _learnRule = v ?? false),
                          title: Text(
                            '记住「$learnKeywordDisplay → $targetSummary」',
                            style: theme.textTheme.bodyMedium,
                          ),
                        ),
                      ],
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          TallySoftButton.icon(
                            key: const Key('voice_retry_button'),
                            onPressed: _submitting
                                ? null
                                : () {
                                    setState(() {
                                      _hasConfirmDraft = false;
                                      _error = null;
                                      _infoMessage = null;
                                    });
                                  },
                            icon: const Icon(Icons.mic_none_rounded, size: 18),
                            label: const Text('重说'),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: FilledButton.icon(
                              key: const Key('voice_confirm_save_button'),
                              onPressed: _submitting
                                  ? null
                                  : () => _confirmSave(
                                      categories,
                                      assets,
                                      bookId,
                                    ),
                              icon: const Icon(
                                Icons.check_circle_outline,
                                size: 18,
                              ),
                              label: Text(
                                _submitting
                                    ? '保存中…'
                                    : (widget.onPrefilled != null
                                          ? '填入记账单'
                                          : '确认入账'),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

Future<_VoicePromotedOutcome?> _evaluateTranscriptAndMaybeAutoBook({
  required WidgetRef ref,
  required String rawTranscript,
  required bool allowAutoDirectBook,
  required CommandIds commandIds,
  required int Function() nextNonce,
  required Future<bool> Function() isInactiveOrLocked,
  required ScaffoldMessengerState? callerMessenger,
  required ValueChanged<VoiceRestoredDraft>? onReopenDraft,
  required VoidCallback onAutoBookedClose,
}) async {
  final raw = rawTranscript.trim();
  if (raw.isEmpty) {
    return const _VoicePromotedOutcome.failed('未识别到有效语音内容，请靠近麦克风再试一次');
  }
  try {
    final db = await ref.read(databaseProvider.future);
    final autoService = await ref.read(autoBillServiceProvider.future);
    final bookId = ref.read(currentBookIdProvider).value ?? 1;
    final nowMs = db.nowMs();

    final settings = await autoService.getSettings();
    final excluded = normalizeAutoBillExcludedKeywords(
      settings.excludedKeywords,
    );
    if (matchesAutoBillExcludedKeywords(raw, excluded)) {
      return const _VoicePromotedOutcome.failed('当前语音内容命中排除词规则，已跳过识别');
    }

    final categories =
        ref.read(categoriesProvider(bookId)).value ??
        await (db.select(
          db.recordCategories,
        )..where((t) => t.accountBookId.equals(bookId))).get();
    final allAssets =
        ref.read(assetsProvider).value ?? await db.select(db.assets).get();
    final links =
        ref.read(assetBooksProvider).value ??
        await db.select(db.assetBooks).get();
    final bankCards = await db.select(db.bankCards).get();
    final rules = await autoService.listRules();
    final customRegexRules = await autoService.getCustomRegexRules();
    final diyConfig =
        ref.read(diyToolbarConfigProvider).value ?? DiyToolbarConfig.defaults();
    final configuredDefaultAssetId = diyConfig.autoSelectDefaultAccount
        ? diyConfig.defaultAccountId
        : noRef;

    final visibleCategories = filterVisibleCategories(categories);
    final activeCategoryNames = [for (final c in visibleCategories) c.name];
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    final fundingAssets = [
      for (final a in allAssets)
        if (a.type != AssetType.debt &&
            a.status == AssetStatus.active &&
            (boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId)))
          a,
    ];
    final assetNames = [for (final a in fundingAssets) a.name];

    int parsedType;
    Money parsedMoney;
    Money? parsedDiscount;
    int parsedTimeMs;
    String parsedMerchant;
    String? hintAsset1;
    String? hintAsset2;
    String? hintCategory;
    var asset1Ambiguous = false;
    var asset2Ambiguous = false;
    String? explicitCurrFromSmart;
    String badge;

    final payment = parsePaymentText(
      raw,
      fallbackNowMs: nowMs,
      strictness: settings.captureStrictness,
      excludedKeywords: excluded,
      customRegexRules: customRegexRules,
    );
    if (payment != null) {
      parsedType = payment.recordType;
      parsedMoney = payment.money;
      parsedDiscount = payment.discount;
      parsedTimeMs = payment.recordTimeMs;
      parsedMerchant = payment.merchant;
      hintAsset1 = payment.accountHint1;
      hintAsset2 = payment.accountHint2;
      hintCategory = payment.categoryHint;
      explicitCurrFromSmart = payment.explicitCurrency;
      badge = '语音支付解析';
    } else {
      var nlp = parseNaturalLanguageBill(
        raw,
        nowMs: nowMs,
        categoryNames: activeCategoryNames,
        assetNames: assetNames,
      );
      final aiConfig = await autoService.getAiParserConfig();
      if (aiConfig.isConfigured &&
          (!aiConfig.fallbackOnly ||
              nlp == null ||
              nlp.confidence == SmartBillConfidence.low)) {
        try {
          final aiClient = ref.read(aiBillParserClientProvider);
          final aiBills = await aiClient.parseText(
            raw,
            config: aiConfig,
            nowMs: nowMs,
            categoryNames: activeCategoryNames,
            assetNames: assetNames,
          );
          if (aiBills.isNotEmpty) {
            nlp = aiBills.first;
          }
        } on Failure {
          // Fall back to offline NLP result.
        }
      }
      if (nlp == null) {
        return _VoicePromotedOutcome.failed(
          '未能从“$raw”中识别出金额，请包含数字或中文金额（如“早饭9块5”）',
        );
      }
      parsedType = nlp.recordType;
      parsedMoney = nlp.money;
      parsedDiscount = nlp.discount;
      parsedTimeMs = nlp.recordTimeMs;
      parsedMerchant = nlp.remark;
      hintAsset1 = nlp.assetHint;
      hintAsset2 = nlp.toAssetHint;
      hintCategory = nlp.categoryHint;
      asset1Ambiguous = nlp.assetAmbiguous;
      asset2Ambiguous = nlp.toAssetAmbiguous;
      explicitCurrFromSmart = nlp.explicitCurrency;
      badge = nlp.source == 'ai' ? 'AI 语音解析' : '口语离线识账';
    }

    final matched = matchAutoMapRules(rules, [
      parsedMerchant,
      ?hintAsset1,
      ?hintAsset2,
      ?hintCategory,
      raw,
    ]);
    final effectiveType = matched.recordType ?? parsedType;
    final wantCatType = effectiveType == RecordType.income
        ? RecordType.income
        : RecordType.expense;
    final dirCats = filterVisibleCategories(categories, type: wantCatType);

    // P0-3: Never blind-guess `dirCats.firstOrNull` when speech lacks category cues!
    int? resolvedCatId;
    if (effectiveType != RecordType.transfer) {
      if (matched.categoryId != null) {
        resolvedCatId = dirCats
            .where((c) => c.id == matched.categoryId)
            .firstOrNull
            ?.id;
      }
      if (resolvedCatId == null) {
        final byHint = hintCategory != null
            ? matchCategoryByRef(dirCats, hintCategory, includeHidden: false)
            : null;
        if (payment == null && byHint != null && byHint.parentCatId > 0) {
          resolvedCatId = byHint.id;
        } else {
          final lexiconId = matchVisibleCategoryFromLexicon<RecordCategory>(
            '$parsedMerchant\n$raw',
            categories,
            recordTimeMs: parsedTimeMs,
            recordType: wantCatType,
            idOf: (c) => c.id,
            nameOf: (c) => c.name,
            parentIdOf: (c) => c.parentCatId,
            typeOf: (c) => c.type,
            isHideOf: (c) => c.isHide,
          );
          final lexCat = lexiconId == null
              ? null
              : dirCats.where((c) => c.id == lexiconId).firstOrNull;
          if (payment == null &&
              byHint != null &&
              (lexCat == null || lexCat.parentCatId <= 0) &&
              raw.contains(byHint.name)) {
            resolvedCatId = byHint.id;
          } else {
            resolvedCatId = lexiconId ?? byHint?.id;
          }
        }
      }
    }

    final ruleAssetId = matched.assetId == null
        ? null
        : fundingAssets.where((a) => a.id == matched.assetId).firstOrNull?.id;
    final spokenCardTail = payment?.cardTail ?? extractFourDigitCardTail(raw);
    final spokenExplicitlyNamedAsset1 =
        hintAsset1 != null &&
        hintAsset1.trim().isNotEmpty &&
        raw.toLowerCase().contains(hintAsset1.trim().toLowerCase());
    final unambiguousSpokenAssetId = _matchUnambiguousDirectSpokenAsset(
      fundingAssets: fundingAssets,
      rawHint: hintAsset1,
      cardTail: spokenExplicitlyNamedAsset1
          ? payment?.cardTail
          : spokenCardTail,
      isAmbiguous: asset1Ambiguous,
    )?.id;
    // Auto-confirm strictly excludes 4-digit card tails, ambiguous hints,
    // and global default accounts (`P0-3`, `P1-3`).
    final autoConfirmAssetId =
        ((matched.assetRule?.info.allowAutoConfirm ?? true)
            ? ruleAssetId
            : null) ??
        unambiguousSpokenAssetId;
    int? resolvedAssetId = ruleAssetId ?? unambiguousSpokenAssetId;
    if (resolvedAssetId == null && !asset1Ambiguous) {
      resolvedAssetId = _matchAssetOrTail(
        assets: fundingAssets,
        links: links,
        bankCards: bankCards,
        bookId: bookId,
        rawHint: hintAsset1,
        cardTail: payment?.cardTail,
        rawText: raw,
        sourceApp: payment?.sourceApp,
      )?.id;
    }
    final hasUnresolvedCardCue =
        asset1Ambiguous ||
        hintAsset1 != null ||
        payment?.cardTail != null ||
        extractFourDigitCardTail(raw) != null;
    if (resolvedAssetId == null &&
        !hasUnresolvedCardCue &&
        effectiveType != RecordType.transfer &&
        configuredDefaultAssetId != noRef) {
      resolvedAssetId = fundingAssets
          .where((a) => a.id == configuredDefaultAssetId)
          .firstOrNull
          ?.id;
    }

    int? autoConfirmToAssetId;
    int? resolvedToAssetId;
    if (effectiveType == RecordType.transfer) {
      final ruleToAssetId = matched.toAssetId == null
          ? null
          : fundingAssets
                .where((a) => a.id == matched.toAssetId)
                .firstOrNull
                ?.id;
      final unambiguousSpokenToAssetId = _matchUnambiguousDirectSpokenAsset(
        fundingAssets: fundingAssets,
        rawHint: hintAsset2,
        cardTail: null,
        isAmbiguous: asset2Ambiguous,
      )?.id;
      autoConfirmToAssetId =
          ((matched.toAssetRule?.info.allowAutoConfirm ?? true)
              ? ruleToAssetId
              : null) ??
          unambiguousSpokenToAssetId;
      resolvedToAssetId = ruleToAssetId ?? unambiguousSpokenToAssetId;
      if (resolvedToAssetId == null && !asset2Ambiguous) {
        resolvedToAssetId = _matchAssetOrTail(
          assets: fundingAssets,
          links: links,
          bankCards: bankCards,
          bookId: bookId,
          rawHint: hintAsset2,
        )?.id;
      }
    }

    final cleanMerchant = parsedMerchant.trim();
    final String finalRemark;
    if (settings.voiceKeepRawTranscriptRemark) {
      finalRemark = truncateRunes(raw, 120);
    } else if (matched.remark != null && matched.remark!.trim().isNotEmpty) {
      finalRemark = matched.remark!.trim();
    } else {
      finalRemark = cleanMerchant;
    }
    final sourceCurr =
        explicitCurrFromSmart ?? detectExplicitPaymentCurrency(raw);
    final merchantKeyword = cleanMerchant.isNotEmpty
        ? cleanMerchant
        : finalRemark;

    if (settings.voiceAutoConfirmWhenComplete && allowAutoDirectBook) {
      final canDirectSave = _areAllVoiceElementsComplete(
        type: effectiveType,
        money: parsedMoney,
        discount: parsedDiscount,
        categoryId: resolvedCatId,
        assetId: autoConfirmAssetId,
        toAssetId: autoConfirmToAssetId,
      );
      if (canDirectSave) {
        final booked = await _tryDirectSaveAndShowUndoShared(
          ref: ref,
          db: db,
          bookId: bookId,
          type: effectiveType,
          grossMoney: parsedMoney,
          discount: parsedDiscount,
          sourceCurrency: sourceCurr,
          categoryId: resolvedCatId,
          assetId: autoConfirmAssetId,
          toAssetId: autoConfirmToAssetId,
          remark: finalRemark,
          recordTimeMs: parsedTimeMs,
          fundingAssets: fundingAssets,
          transcript: raw,
          merchantKeyword: merchantKeyword,
          sourceBadge: badge,
          commandIds: commandIds,
          nextNonce: nextNonce,
          isInactiveOrLocked: isInactiveOrLocked,
          callerMessenger: callerMessenger,
          onReopenDraft: onReopenDraft,
          onAutoBookedClose: onAutoBookedClose,
        );
        if (booked) return null;
      }
    }

    return _VoicePromotedOutcome.parsedDraft(
      _VoicePreParsedDraft(
        type: effectiveType,
        grossMoney: parsedMoney,
        discount: parsedDiscount,
        sourceCurrency: sourceCurr,
        categoryId: resolvedCatId,
        assetId: resolvedAssetId,
        toAssetId: resolvedToAssetId,
        recordTimeMs: parsedTimeMs,
        remark: finalRemark,
        transcript: raw,
        merchantKeyword: merchantKeyword,
        sourceBadge: badge,
        infoMessage: settings.voiceAutoConfirmWhenComplete
            ? '请核对或补充分类、账户信息后确认入账'
            : '已识别语音账单，请核对后确认入账',
      ),
    );
  } catch (e) {
    return _VoicePromotedOutcome.failed(safeMessage(e));
  }
}

bool _areAllVoiceElementsComplete({
  required int type,
  required Money money,
  required Money? discount,
  required int? categoryId,
  required int? assetId,
  required int? toAssetId,
}) {
  if (money.units <= BigInt.zero || money.storageMinor > maxKeypadAmountMinor) {
    return false;
  }
  if (discount != null && discount.units > money.units) {
    return false;
  }
  if (type == RecordType.transfer) {
    return assetId != null && toAssetId != null && assetId != toAssetId;
  }
  return categoryId != null && assetId != null;
}

Future<bool> _tryDirectSaveAndShowUndoShared({
  required WidgetRef ref,
  required AppDatabase db,
  required int bookId,
  required int type,
  required Money grossMoney,
  required Money? discount,
  required String? sourceCurrency,
  required int? categoryId,
  required int? assetId,
  required int? toAssetId,
  required String remark,
  required int recordTimeMs,
  required List<Asset> fundingAssets,
  required String transcript,
  required String merchantKeyword,
  required String sourceBadge,
  required CommandIds commandIds,
  required int Function() nextNonce,
  required Future<bool> Function() isInactiveOrLocked,
  required ScaffoldMessengerState? callerMessenger,
  required ValueChanged<VoiceRestoredDraft>? onReopenDraft,
  required VoidCallback onAutoBookedClose,
}) async {
  try {
    if (await isInactiveOrLocked()) {
      return false;
    }
    final ledger = await ref.read(ledgerServiceProvider.future);
    final netMoney = discount != null && !discount.isZero
        ? grossMoney - discount
        : grossMoney;
    final primaryAsset = fundingAssets
        .where((a) => a.id == assetId)
        .firstOrNull;
    final secondaryAsset = type == RecordType.transfer
        ? fundingAssets.where((a) => a.id == toAssetId).firstOrNull
        : null;
    final (bookedNetMoney, bookedDiscount, extra) = await _buildCurrencyExtra(
      db: db,
      recordType: type,
      grossMoney: grossMoney,
      netMoney: netMoney,
      discount: discount,
      explicitSourceCurrency: sourceCurrency,
      primaryAsset: primaryAsset,
      secondaryAsset: secondaryAsset,
    );

    final seed = commandIds.forPayload([
      'voice-auto-save',
      nextNonce(),
      bookId,
      type,
      grossMoney.toJson(),
      discount?.toJson(),
      categoryId,
      assetId,
      toAssetId,
      remark,
      recordTimeMs,
    ]);
    final cmdHash = sha256
        .convert(utf8.encode(seed))
        .toString()
        .substring(0, 48);
    if (await isInactiveOrLocked()) {
      return false;
    }
    final recordId = await ledger.saveRecord(
      commandId: 'voice-a:$cmdHash',
      draft: RecordDraft(
        type: type,
        money: bookedNetMoney,
        bookId: bookId,
        recordTime: recordTimeMs,
        categoryId: type == RecordType.transfer ? noRef : categoryId!,
        assetId: type == RecordType.transfer ? noRef : (assetId ?? noRef),
        fromAssetId: type == RecordType.transfer ? assetId! : noRef,
        toAssetId: type == RecordType.transfer ? toAssetId! : noRef,
        remark: remark,
        discount: bookedDiscount,
        extra: extra,
      ),
    );

    final bookedCode =
        normalizeCurrency(primaryAsset?.currency) ?? baseCurrency;
    final symbol = await _resolveCurrencySymbol(db, bookedCode);

    WidgetSnapshotService? widgetSvc;
    try {
      widgetSvc = await ref.read(widgetSnapshotServiceProvider.future);
    } catch (_) {}
    await syncDesktopWidgetsBestEffort(ref);
    try {
      ref.invalidate(widgetSnapshotProvider);
    } catch (_) {}

    final restoredDraft = VoiceRestoredDraft(
      type: type,
      grossMoney: grossMoney,
      discount: discount,
      sourceCurrency: sourceCurrency,
      categoryId: categoryId,
      assetId: assetId,
      toAssetId: toAssetId,
      remark: remark,
      recordTimeMs: recordTimeMs,
      transcript: transcript,
      merchantKeyword: merchantKeyword,
      sourceBadge: sourceBadge,
    );
    onAutoBookedClose();
    callerMessenger
      ?..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text('语音已入账 $symbol${bookedNetMoney.decimal}'),
          action: SnackBarAction(
            label: '撤销',
            onPressed: () {
              unawaited(() async {
                var deleted = false;
                try {
                  await ledger.deleteRecord(
                    commandId: 'voice-undo:$recordId',
                    recordId: recordId,
                  );
                  deleted = true;
                } catch (_) {
                  // Ignore duplicate undo click.
                }
                if (deleted) {
                  try {
                    await widgetSvc?.syncToPlatform();
                  } catch (_) {}
                  onReopenDraft?.call(restoredDraft);
                }
              }());
            },
          ),
        ),
      );
    return true;
  } on Failure {
    // Incomplete FX rate or validation failure -> fall back to manual confirm card.
    return false;
  }
}

Asset? _matchUnambiguousDirectSpokenAsset({
  required List<Asset> fundingAssets,
  required String? rawHint,
  required String? cardTail,
  required bool isAmbiguous,
}) {
  if (isAmbiguous || rawHint == null || rawHint.trim().isEmpty) return null;
  final trimmed = rawHint.trim();
  if (cardTail != null || extractFourDigitCardTail(trimmed) != null) {
    return null;
  }
  final lower = trimmed.toLowerCase();
  final exact = fundingAssets
      .where((a) => a.name.trim().toLowerCase() == lower)
      .toList(growable: false);
  if (exact.length == 1) return exact.first;
  if (exact.length > 1) return null;
  final fuzzy = fundingAssets
      .where((a) {
        final nameLower = a.name.trim().toLowerCase();
        return nameLower.isNotEmpty &&
            (lower.contains(nameLower) || nameLower.contains(lower));
      })
      .toList(growable: false);
  if (fuzzy.length == 1) return fuzzy.first;
  return null;
}

Asset? _matchAssetOrTail({
  required List<Asset> assets,
  required List<AssetBook> links,
  required List<BankCard> bankCards,
  required int bookId,
  required String? rawHint,
  String? cardTail,
  String? rawText,
  String? sourceApp,
}) {
  final hasTail =
      cardTail != null ||
      (rawHint != null && extractFourDigitCardTail(rawHint) != null);
  if (!hasTail) {
    final direct = matchFundingAssetByHint(
      assets: assets,
      links: links,
      bookId: bookId,
      rawHint: rawHint,
    );
    if (direct != null) return direct;
  }
  final boundBooks = <int, Set<int>>{};
  for (final l in links) {
    boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
  }
  final tailId = matchBankCardOrAssetByTail(
    cardTail: cardTail,
    rawHint: rawHint,
    rawText: rawText,
    sourceApp: sourceApp,
    bankCards: [
      for (final c in bankCards)
        BankCardTailCandidate(
          id: c.id,
          cardType: c.cardType,
          cardName: c.cardName,
          cardNo: c.cardNo,
          cardAssetId: c.cardAssetId,
          remark: c.remark,
        ),
    ],
    assets: [
      for (final a in assets)
        AssetTailCandidate(
          id: a.id,
          name: a.name,
          type: a.type,
          status: a.status,
          visibleInBook:
              boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId),
        ),
    ],
  );
  if (tailId == null) return null;
  return assets.where((a) => a.id == tailId).firstOrNull;
}

Future<String> _resolveCurrencySymbol(AppDatabase db, String code) async {
  if (code == 'CNY') return '¥';
  final row = await (db.select(
    db.currencies,
  )..where((t) => t.code.equals(code))).getSingleOrNull();
  final sym = row?.symbol.trim();
  return sym == null || sym.isEmpty ? '$code ' : sym;
}

Future<(Money, Money?, RecordExtra)> _buildCurrencyExtra({
  required AppDatabase db,
  required int recordType,
  required Money grossMoney,
  required Money netMoney,
  required Money? discount,
  required String? explicitSourceCurrency,
  required Asset? primaryAsset,
  required Asset? secondaryAsset,
}) async {
  final extra = RecordExtra();
  final primaryCurrency =
      normalizeCurrency(primaryAsset?.currency) ?? baseCurrency;
  final secondaryCurrency =
      normalizeCurrency(secondaryAsset?.currency) ?? baseCurrency;
  final sourceCurrency =
      normalizeCurrency(explicitSourceCurrency) ?? primaryCurrency;
  if (recordType == RecordType.transfer) {
    final hasTransferDiscount =
        discount != null && discount.storageMinor > BigInt.zero;
    final allBaseCurrency =
        sourceCurrency == baseCurrency &&
        primaryCurrency == baseCurrency &&
        secondaryCurrency == baseCurrency;
    if (!hasTransferDiscount && allBaseCurrency) {
      return (Money.minor(netMoney.storageMinor, primaryCurrency), null, extra);
    }
    final RateTable? rates;
    if (allBaseCurrency) {
      rates = null;
    } else {
      final rows = await db.select(db.currencies).get();
      rates = RateTable.usable([
        for (final c in rows) (code: c.code, rateToAnchor: c.rateToAnchor),
      ]);
      if (sourceCurrency != baseCurrency) {
        rates.requireValidRate(sourceCurrency);
      }
      if (primaryCurrency != baseCurrency) {
        rates.requireValidRate(primaryCurrency);
      }
      if (secondaryCurrency != baseCurrency) {
        rates.requireValidRate(secondaryCurrency);
      }
    }
    final grossInFromAc = sourceCurrency == primaryCurrency
        ? grossMoney.storageMinor
        : rates!.convertStrict(
            grossMoney.storageMinor,
            sourceCurrency,
            primaryCurrency,
          );
    if (grossInFromAc > maxKeypadAmountMinor) {
      throw const Failure(FailureCode.validation, '折算后金额超出上限');
    }
    final BigInt discountInFromAc;
    if (!hasTransferDiscount) {
      discountInFromAc = BigInt.zero;
    } else if (sourceCurrency == primaryCurrency) {
      discountInFromAc = discount.storageMinor;
    } else if (discount.storageMinor >= grossMoney.storageMinor) {
      discountInFromAc = grossInFromAc;
    } else {
      final converted = rates!.convertStrict(
        discount.storageMinor,
        sourceCurrency,
        primaryCurrency,
        requirePositiveWhenNonZero: false,
      );
      discountInFromAc = converted > grossInFromAc ? grossInFromAc : converted;
    }
    final actualOutMinor = grossInFromAc - discountInFromAc;
    final targetMinor = primaryCurrency == secondaryCurrency
        ? grossInFromAc
        : rates!.convertStrict(
            grossInFromAc,
            primaryCurrency,
            secondaryCurrency,
          );
    if (targetMinor > maxKeypadAmountMinor) {
      throw const Failure(FailureCode.validation, '折算后目标金额超出上限');
    }
    extra.currency = transferSnapshot(
      source: primaryCurrency,
      actualOutMinor: actualOutMinor,
      target: secondaryCurrency,
      targetInMinor: targetMinor,
      discountMinor: discountInFromAc,
      rates: rates ?? RateTable.usable(const []),
      strict: true,
    );
    return (
      Money.minor(actualOutMinor, primaryCurrency),
      discountInFromAc > BigInt.zero
          ? Money.minor(discountInFromAc, primaryCurrency)
          : null,
      extra,
    );
  }
  if (sourceCurrency == baseCurrency && primaryCurrency == baseCurrency) {
    return (
      Money.minor(netMoney.storageMinor, primaryCurrency),
      discount,
      extra,
    );
  }
  final rows = await db.select(db.currencies).get();
  final rates = RateTable.usable([
    for (final c in rows) (code: c.code, rateToAnchor: c.rateToAnchor),
  ]);
  final discMinor =
      (recordType == RecordType.expense || recordType == RecordType.income) &&
          discount != null &&
          discount.storageMinor > BigInt.zero
      ? discount.storageMinor
      : null;
  final assetNetMinor = sourceCurrency == primaryCurrency
      ? netMoney.storageMinor
      : (netMoney.storageMinor == BigInt.zero
            ? BigInt.zero
            : rates.convertStrict(
                netMoney.storageMinor,
                sourceCurrency,
                primaryCurrency,
              ));
  if (assetNetMinor > maxKeypadAmountMinor) {
    throw const Failure(FailureCode.validation, '折算后金额超出上限');
  }
  extra.currency = billSnapshot(
    source: sourceCurrency,
    sourceMinor: grossMoney.storageMinor,
    account: primaryCurrency,
    assetMinor: assetNetMinor,
    discountMinor: discMinor,
    rates: rates,
    strict: true,
  );
  return (Money.minor(assetNetMinor, primaryCurrency), discount, extra);
}
