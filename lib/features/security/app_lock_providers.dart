import 'dart:async' show FutureOr, unawaited;

import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../data/settings/app_lock_service.dart';
import '../../domain/rules/app_lock_rules.dart';
import '../../platform/biometrics.dart';

/// Platform biometric authenticator provider (`ADR-008`, overridable in tests).
final biometricAuthenticatorProvider = Provider<BiometricAuthenticator>(
  (ref) => createBiometricAuthenticator(),
);

/// Clock function used by [AppLockSessionController] for background timeout and
/// cooldown checks (defaults to `AppDatabase.nowMs` when loaded).
final appLockClockProvider = Provider<int Function()>((ref) {
  final dbAsync = ref.watch(databaseProvider);
  return () => dbAsync.value?.nowMs() ?? DateTime.now().millisecondsSinceEpoch;
});

/// Service provider for App Lock persistence and verification (`docs/modules/app-lock.md` R1, R4, R5).
final appLockServiceProvider = FutureProvider<AppLockService>((ref) async {
  final db = await ref.watch(databaseProvider.future);
  final auth = ref.watch(biometricAuthenticatorProvider);
  return AppLockService(db, authenticator: auth);
});

/// Reactive stream of persisted [AppLockConfig] from `ti_preference`.
///
/// Uses `asyncExpand` (rather than `async*` + `yield*`) so corrupt-config
/// stream errors surface as [AsyncError] without cancelling the underlying
/// Drift table watch subscription.
final appLockConfigProvider = StreamProvider<AppLockConfig>((ref) {
  return Stream<AppLockService>.fromFuture(
    ref.watch(appLockServiceProvider.future),
  ).asyncExpand((service) => service.watchConfig());
});

/// Reactive controller for system biometric hardware/enrollment availability.
///
/// Supports zero-flicker in-place [refresh] across foreground resumes, manual
/// locks, lockout/unavailable outcomes, and `AppLockSettingsPage` visits so
/// mid-session Touch ID / Face ID enrollment, TCC permission changes, or
/// MacBook clamshell lid transitions take effect without restarting the app.
final class BiometricAvailabilityController
    extends AsyncNotifier<BiometricAvailability> {
  int _refreshGen = 0;
  bool _disposed = false;

  @override
  Future<BiometricAvailability> build() {
    _disposed = false;
    _refreshGen++;
    ref.onDispose(() {
      _disposed = true;
      _refreshGen++;
    });
    final auth = ref.watch(biometricAuthenticatorProvider);
    return auth.checkAvailability();
  }

  /// Re-probes OS biometric capability while retaining the previous [AsyncData]
  /// snapshot in flight so dependent widgets never flash or jump layout.
  Future<BiometricAvailability> refresh() async {
    final myGen = ++_refreshGen;
    final auth = ref.read(biometricAuthenticatorProvider);
    final next = await auth.checkAvailability();
    if (!_disposed && myGen == _refreshGen) {
      state = AsyncData<BiometricAvailability>(next);
    }
    return next;
  }
}

/// Snapshot of system biometric hardware/enrollment availability.
final biometricAvailabilityProvider =
    AsyncNotifierProvider<
      BiometricAvailabilityController,
      BiometricAvailability
    >(BiometricAvailabilityController.new);

/// Ephemeral UI session state managed by [AppLockSessionController].
final class AppLockSessionState {
  const AppLockSessionState({
    this.initializedColdStart = false,
    this.isLocked = false,
    this.biometricInFlight = false,
    this.backgroundedAtMs,
    this.feedbackMessage,
  });

  final bool initializedColdStart;
  final bool isLocked;
  final bool biometricInFlight;
  final int? backgroundedAtMs;
  final String? feedbackMessage;

  AppLockSessionState copyWith({
    bool? initializedColdStart,
    bool? isLocked,
    bool? biometricInFlight,
    int? backgroundedAtMs,
    bool clearBackgroundedAt = false,
    String? feedbackMessage,
    bool clearFeedback = false,
  }) => AppLockSessionState(
    initializedColdStart: initializedColdStart ?? this.initializedColdStart,
    isLocked: isLocked ?? this.isLocked,
    biometricInFlight: biometricInFlight ?? this.biometricInFlight,
    backgroundedAtMs: clearBackgroundedAt
        ? null
        : (backgroundedAtMs ?? this.backgroundedAtMs),
    feedbackMessage: clearFeedback
        ? null
        : (feedbackMessage ?? this.feedbackMessage),
  );
}

/// Manages lock/unlock session transitions across cold start, background/resume,
/// manual locking, PIN verification, and biometric prompts (`docs/modules/app-lock.md` R1, R4, R5).
final class AppLockSessionController extends Notifier<AppLockSessionState> {
  final Set<void Function()> _onUnlockedListeners = <void Function()>{};
  int _biometricFlightGen = 0;
  int? _pendingInFlightBackgroundAtMs;
  ({AppLifecycleState? previous, AppLifecycleState current})?
  _activeLifecycleBroadcast;

  void _refreshBiometricAvailabilityIfSettled() {
    final current = ref.read(biometricAvailabilityProvider);
    if (current.isLoading && !current.hasValue) return;
    unawaited(ref.read(biometricAvailabilityProvider.notifier).refresh());
  }

  void _cancelInFlightBiometricIfAny() {
    _pendingInFlightBackgroundAtMs = null;
    if (!state.biometricInFlight) return;
    _biometricFlightGen++;
    unawaited(ref.read(biometricAuthenticatorProvider).cancelAuthentication());
  }

  void _applyBackgroundedAt({
    required AppLockConfig config,
    required int timestampMs,
  }) {
    final immediateLock = config.timeoutSeconds <= 0;
    state = state.copyWith(
      isLocked: state.isLocked || immediateLock,
      backgroundedAtMs: state.backgroundedAtMs ?? timestampMs,
      clearFeedback: immediateLock ? true : false,
    );
  }

  /// Registers a plain Dart callback invoked asynchronously whenever [state]
  /// transitions from `isLocked == true` to `isLocked == false`, without
  /// holding an active Riverpod [ProviderSubscription] on [appLockSessionProvider].
  void Function() addOnUnlockedListener(void Function() listener) {
    _onUnlockedListeners.add(listener);
    return () => _onUnlockedListeners.remove(listener);
  }

  void _notifyUnlockedListeners() {
    if (_onUnlockedListeners.isEmpty) return;
    final snapshot = List<void Function()>.of(_onUnlockedListeners);
    for (final fn in snapshot) {
      Future<void>.microtask(fn);
    }
  }

  @override
  AppLockSessionState build() {
    _biometricFlightGen = 0;
    _pendingInFlightBackgroundAtMs = null;
    _activeLifecycleBroadcast = null;
    ref.onDispose(_onUnlockedListeners.clear);
    ref.listen<AsyncValue<AppLockConfig>>(appLockConfigProvider, (prev, next) {
      if (next.hasError) {
        _onConfigError();
        return;
      }
      next.whenData(_onConfigChanged);
    });
    final initial = ref.read(appLockConfigProvider);
    if (initial.hasError) {
      return const AppLockSessionState(
        initializedColdStart: true,
        isLocked: true,
      );
    }
    if (initial.hasValue) {
      return AppLockSessionState(
        initializedColdStart: true,
        isLocked: initial.requireValue.isConfigured,
      );
    }
    return const AppLockSessionState();
  }

  void _onConfigError() {
    _cancelInFlightBiometricIfAny();
    state = state.copyWith(
      initializedColdStart: true,
      isLocked: true,
      biometricInFlight: false,
      clearFeedback: true,
    );
  }

  void _onConfigChanged(AppLockConfig config) {
    if (!state.initializedColdStart) {
      state = state.copyWith(
        initializedColdStart: true,
        isLocked: config.isConfigured,
        clearFeedback: !state.isLocked,
      );
      return;
    }
    if (!config.isConfigured && state.isLocked) {
      _cancelInFlightBiometricIfAny();
      state = state.copyWith(
        isLocked: false,
        biometricInFlight: false,
        clearBackgroundedAt: true,
        clearFeedback: true,
      );
      _notifyUnlockedListeners();
    }
  }

  /// Manually locks the app immediately if App Lock is configured (or fails
  /// closed when config is in error).
  void lockNow() {
    final configAsync = ref.read(appLockConfigProvider);
    if (configAsync.hasError) {
      _onConfigError();
      return;
    }
    final config = configAsync.value;
    if (config == null || !config.isConfigured) return;
    _cancelInFlightBiometricIfAny();
    state = state.copyWith(
      isLocked: true,
      biometricInFlight: false,
      clearFeedback: true,
    );
    _refreshBiometricAvailabilityIfSettled();
  }

  /// Processes an [AppLifecycleState] transition observed by `AppLockGate` or
  /// `TallyIsleApp`, deduplicating same-broadcast notifications across multiple
  /// observers, promoting expired background timeouts as soon as a hidden view
  /// becomes visible again (`hidden` -> `inactive`), and distinguishing
  /// downward backgrounding (`resumed`/`inactive` -> `hidden` and `*` ->
  /// `paused`) from Flutter's upward `onRestart` transition
  /// (`paused` -> `hidden` -> `inactive` -> `resumed`).
  void onAppLifecycleTransition({
    required AppLifecycleState? previous,
    required AppLifecycleState current,
  }) {
    if (previous == current) return;
    final token = (previous: previous, current: current);
    if (_activeLifecycleBroadcast == token) {
      return;
    }
    _activeLifecycleBroadcast = token;
    Future<void>.microtask(() {
      if (_activeLifecycleBroadcast == token) {
        _activeLifecycleBroadcast = null;
      }
    });

    switch (current) {
      case AppLifecycleState.paused:
        onAppBackgrounded();
      case AppLifecycleState.hidden:
        if (previous != AppLifecycleState.paused &&
            previous != AppLifecycleState.detached) {
          onAppBackgrounded();
        }
      case AppLifecycleState.inactive:
        if (previous == AppLifecycleState.hidden && !state.biometricInFlight) {
          evaluateEffectiveLocked();
        }
      case AppLifecycleState.resumed:
        onAppResumed();
      case AppLifecycleState.detached:
        break;
    }
  }

  /// Records timestamp when the app transitions to background (`paused`/`hidden`),
  /// locking immediately when `timeoutSeconds <= 0` or when config has errored.
  void onAppBackgrounded() {
    final configAsync = ref.read(appLockConfigProvider);
    if (configAsync.hasError) {
      _onConfigError();
      return;
    }
    final config = configAsync.value;
    if (config == null || !config.isConfigured) return;
    final now = ref.read(appLockClockProvider)();
    if (state.biometricInFlight) {
      _pendingInFlightBackgroundAtMs ??= now;
      return;
    }
    _applyBackgroundedAt(config: config, timestampMs: now);
  }

  /// Synchronously evaluates whether the session is currently locked, promoting
  /// an expired background timeout into [AppLockSessionState.isLocked] even
  /// before [onAppResumed] has fired (closing the background-resume race for
  /// external deep links, shares, and embedded MCP HTTP requests) and failing
  /// closed whenever [appLockConfigProvider] is in [AsyncError].
  bool evaluateEffectiveLocked() {
    final configAsync = ref.read(appLockConfigProvider);
    if (configAsync.hasError) {
      if (!state.isLocked || !state.initializedColdStart) {
        _onConfigError();
      }
      return true;
    }
    if (state.isLocked) return true;
    final config = configAsync.value;
    if (config == null) {
      return true;
    }
    if (!config.isConfigured) return false;
    if (state.backgroundedAtMs != null) {
      final now = ref.read(appLockClockProvider)();
      final mustLock = shouldLockAfterBackground(
        config: config,
        backgroundedAtMs: state.backgroundedAtMs,
        nowMs: now,
      );
      if (mustLock) {
        state = state.copyWith(
          isLocked: true,
          clearBackgroundedAt: true,
          clearFeedback: true,
        );
        return true;
      }
    }
    if (state.biometricInFlight) return false;
    return state.isLocked;
  }

  /// Returns a synchronous `bool` whenever [appLockConfigProvider] is already
  /// resolved (zero extra microtask hops), falling back to
  /// [evaluateEffectiveLockedAsync] only while cold-start config is loading.
  FutureOr<bool> evaluateEffectiveLockedOrAsync() {
    final configAsync = ref.read(appLockConfigProvider);
    if (configAsync.hasError) {
      if (!state.isLocked || !state.initializedColdStart) {
        _onConfigError();
      }
      return true;
    }
    if (state.isLocked) return true;
    if (state.initializedColdStart && configAsync.hasValue) {
      return evaluateEffectiveLocked();
    }
    return evaluateEffectiveLockedAsync();
  }

  /// Async fail-closed lock evaluation used by external deep-link / share /
  /// notification guards and the embedded MCP HTTP listener.
  Future<bool> evaluateEffectiveLockedAsync() async {
    final configAsync = ref.read(appLockConfigProvider);
    if (configAsync.hasError) {
      if (!state.isLocked || !state.initializedColdStart) {
        _onConfigError();
      }
      return true;
    }
    if (state.isLocked) return true;
    if (state.initializedColdStart && configAsync.hasValue) {
      return evaluateEffectiveLocked();
    }
    try {
      final lockSvc = await ref.read(appLockServiceProvider.future);
      final cfg = await lockSvc.getConfig();
      if (!cfg.isConfigured) return false;
      if (!state.initializedColdStart) return true;
      if (state.backgroundedAtMs != null) {
        final now = ref.read(appLockClockProvider)();
        final mustLock = shouldLockAfterBackground(
          config: cfg,
          backgroundedAtMs: state.backgroundedAtMs,
          nowMs: now,
        );
        if (mustLock) {
          state = state.copyWith(
            isLocked: true,
            clearBackgroundedAt: true,
            clearFeedback: true,
          );
          return true;
        }
      }
      if (state.biometricInFlight) return false;
      return state.isLocked;
    } catch (_) {
      return true;
    }
  }

  /// Evaluates background timeout when returning to foreground (`resumed`).
  void onAppResumed() {
    final configAsync = ref.read(appLockConfigProvider);
    if (configAsync.hasError) {
      _onConfigError();
      return;
    }
    _pendingInFlightBackgroundAtMs = null;
    if (state.biometricInFlight) return;
    _refreshBiometricAvailabilityIfSettled();
    final config = configAsync.value;
    if (config == null || !config.isConfigured) {
      if (state.backgroundedAtMs != null) {
        state = state.copyWith(clearBackgroundedAt: true);
      }
      return;
    }
    final now = ref.read(appLockClockProvider)();
    final mustLock = shouldLockAfterBackground(
      config: config,
      backgroundedAtMs: state.backgroundedAtMs,
      nowMs: now,
    );
    state = state.copyWith(
      isLocked: state.isLocked || mustLock,
      clearBackgroundedAt: true,
      clearFeedback: mustLock ? true : false,
    );
  }

  /// Attempts to unlock the gate with [candidatePin].
  Future<PinAttemptEvaluation> unlockWithPin(String candidatePin) async {
    final service = await ref.read(appLockServiceProvider.future);
    final outcome = await service.verifyPin(candidatePin);
    if (outcome.matched) {
      final wasLocked = state.isLocked || !state.initializedColdStart;
      _cancelInFlightBiometricIfAny();
      state = state.copyWith(
        initializedColdStart: true,
        isLocked: false,
        biometricInFlight: false,
        clearBackgroundedAt: true,
        clearFeedback: true,
      );
      if (wasLocked) {
        _notifyUnlockedListeners();
      }
    } else {
      state = state.copyWith(isLocked: true, feedbackMessage: outcome.message);
    }
    return outcome;
  }

  /// Attempts to unlock the gate using OS biometrics (`BiometricPrompt` /
  /// `LocalAuthentication` / `UserAuth`).
  Future<BiometricAuthResult> unlockWithBiometrics() async {
    final service = await ref.read(appLockServiceProvider.future);
    final myGen = ++_biometricFlightGen;
    _pendingInFlightBackgroundAtMs = null;
    final wasLocked = state.isLocked || !state.initializedColdStart;
    state = state.copyWith(biometricInFlight: true, clearFeedback: true);
    try {
      final result = await service.authenticateWithBiometrics();
      if (myGen != _biometricFlightGen) {
        return result;
      }
      _pendingInFlightBackgroundAtMs = null;
      if (result.isAuthenticated) {
        final configAsync = ref.read(appLockConfigProvider);
        if (configAsync.hasError) {
          _onConfigError();
          return const BiometricAuthResult(
            outcome: BiometricAuthOutcome.unavailable,
            message: '应用安全锁配置读取异常',
          );
        }
        final shouldNotifyUnlock =
            wasLocked || state.isLocked || !state.initializedColdStart;
        state = state.copyWith(
          initializedColdStart: true,
          isLocked: false,
          biometricInFlight: false,
          clearBackgroundedAt: true,
          clearFeedback: true,
        );
        if (shouldNotifyUnlock) {
          _notifyUnlockedListeners();
        }
      } else {
        state = state.copyWith(
          isLocked: true,
          biometricInFlight: false,
          feedbackMessage: result.message,
        );
        if (result.outcome == BiometricAuthOutcome.unavailable ||
            result.outcome == BiometricAuthOutcome.lockout) {
          _refreshBiometricAvailabilityIfSettled();
        }
      }
      return result;
    } catch (_) {
      const fallback = BiometricAuthResult(
        outcome: BiometricAuthOutcome.unavailable,
        message: '生物识别暂不可用，请输入数字密码解锁',
      );
      if (myGen == _biometricFlightGen) {
        _pendingInFlightBackgroundAtMs = null;
        state = state.copyWith(
          isLocked: true,
          biometricInFlight: false,
          feedbackMessage: fallback.message,
        );
        _refreshBiometricAvailabilityIfSettled();
      }
      return fallback;
    }
  }

  /// Runs an interactive OS biometric check while the session is already
  /// unlocked (e.g. verifying Touch ID / Face ID before turning on the
  /// biometric switch in `AppLockSettingsPage`), setting [biometricInFlight]
  /// so transient OS prompt focus/occlusion transitions never trigger an
  /// immediate background auto-lock, while retroactively recording genuine
  /// background excursions if the app remains in `paused` / `hidden` when a
  /// cancelled/failed prompt finishes.
  Future<BiometricAuthResult> verifyBiometricsForSettings({
    String? title,
    String? subtitle,
    String? negativeButtonText,
  }) async {
    final service = await ref.read(appLockServiceProvider.future);
    final myGen = ++_biometricFlightGen;
    _pendingInFlightBackgroundAtMs = null;
    state = state.copyWith(biometricInFlight: true);
    var authenticated = false;
    try {
      final result = await service.authenticator.authenticate(
        title: title,
        subtitle: subtitle,
        negativeButtonText: negativeButtonText,
      );
      if (myGen != _biometricFlightGen) {
        return const BiometricAuthResult(
          outcome: BiometricAuthOutcome.cancelled,
          message: '已取消生物识别验证',
        );
      }
      authenticated = result.isAuthenticated;
      if (myGen == _biometricFlightGen &&
          (result.outcome == BiometricAuthOutcome.unavailable ||
              result.outcome == BiometricAuthOutcome.lockout)) {
        _refreshBiometricAvailabilityIfSettled();
      }
      return result;
    } catch (_) {
      if (myGen == _biometricFlightGen) {
        _refreshBiometricAvailabilityIfSettled();
      }
      return const BiometricAuthResult(
        outcome: BiometricAuthOutcome.unavailable,
        message: '生物识别暂不可用，请稍后重试',
      );
    } finally {
      if (myGen == _biometricFlightGen) {
        final deferredBgAtMs = _pendingInFlightBackgroundAtMs;
        _pendingInFlightBackgroundAtMs = null;
        if (authenticated && !state.isLocked) {
          state = state.copyWith(
            biometricInFlight: false,
            clearBackgroundedAt: true,
          );
        } else if (state.biometricInFlight) {
          state = state.copyWith(biometricInFlight: false);
        }
        final lifecycle = WidgetsBinding.instance.lifecycleState;
        final stillInBackground =
            lifecycle == AppLifecycleState.paused ||
            lifecycle == AppLifecycleState.hidden;
        if (!authenticated && stillInBackground) {
          final configAsync = ref.read(appLockConfigProvider);
          if (configAsync.hasError) {
            _onConfigError();
          } else if (configAsync.value case final config?
              when config.isConfigured) {
            final ts = deferredBgAtMs ?? ref.read(appLockClockProvider)();
            _applyBackgroundedAt(config: config, timestampMs: ts);
          }
        }
      }
    }
  }
}

final appLockSessionProvider =
    NotifierProvider<AppLockSessionController, AppLockSessionState>(
      AppLockSessionController.new,
    );
