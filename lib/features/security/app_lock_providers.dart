import 'dart:async' show FutureOr;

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

/// Service provider for App Lock persistence and verification (`F-024`).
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

/// Snapshot of system biometric hardware/enrollment availability.
final biometricAvailabilityProvider = FutureProvider<BiometricAvailability>((
  ref,
) async {
  final auth = ref.watch(biometricAuthenticatorProvider);
  return auth.checkAvailability();
});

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
/// manual locking, PIN verification, and biometric prompts (`F-024`).
final class AppLockSessionController extends Notifier<AppLockSessionState> {
  final Set<void Function()> _onUnlockedListeners = <void Function()>{};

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
      state = state.copyWith(
        isLocked: false,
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
    state = state.copyWith(isLocked: true, clearFeedback: true);
  }

  /// Records timestamp when the app transitions to background (`paused`/`hidden`),
  /// locking immediately when `timeoutSeconds <= 0` or when config has errored.
  void onAppBackgrounded() {
    final configAsync = ref.read(appLockConfigProvider);
    if (configAsync.hasError) {
      _onConfigError();
      return;
    }
    if (state.biometricInFlight) return;
    final config = configAsync.value;
    if (config == null || !config.isConfigured) return;
    final now = ref.read(appLockClockProvider)();
    final immediateLock = config.timeoutSeconds <= 0;
    state = state.copyWith(
      isLocked: state.isLocked || immediateLock,
      backgroundedAtMs: state.backgroundedAtMs ?? now,
      clearFeedback: immediateLock ? true : false,
    );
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
    if (state.biometricInFlight) return;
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
      state = state.copyWith(
        initializedColdStart: true,
        isLocked: false,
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
    final wasLocked = state.isLocked || !state.initializedColdStart;
    state = state.copyWith(biometricInFlight: true, clearFeedback: true);
    try {
      final result = await service.authenticateWithBiometrics();
      if (result.isAuthenticated) {
        if (ref.read(appLockConfigProvider).hasError) {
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
      }
      return result;
    } catch (_) {
      const fallback = BiometricAuthResult(
        outcome: BiometricAuthOutcome.unavailable,
        message: '生物识别暂不可用，请输入数字密码解锁',
      );
      state = state.copyWith(
        isLocked: true,
        biometricInFlight: false,
        feedbackMessage: fallback.message,
      );
      return fallback;
    }
  }

  /// Runs an interactive OS biometric check while the session is already
  /// unlocked (e.g. verifying Touch ID / Face ID before turning on the
  /// biometric switch in `AppLockSettingsPage`), setting [biometricInFlight]
  /// so transient OS prompt focus/occlusion transitions never trigger an
  /// immediate background auto-lock.
  Future<BiometricAuthResult> verifyBiometricsForSettings({
    String? title,
    String? subtitle,
    String? negativeButtonText,
  }) async {
    final service = await ref.read(appLockServiceProvider.future);
    state = state.copyWith(biometricInFlight: true);
    try {
      return await service.authenticator.authenticate(
        title: title,
        subtitle: subtitle,
        negativeButtonText: negativeButtonText,
      );
    } catch (_) {
      return const BiometricAuthResult(
        outcome: BiometricAuthOutcome.unavailable,
        message: '生物识别暂不可用，请稍后重试',
      );
    } finally {
      if (state.biometricInFlight) {
        state = state.copyWith(biometricInFlight: false);
      }
    }
  }
}

final appLockSessionProvider =
    NotifierProvider<AppLockSessionController, AppLockSessionState>(
      AppLockSessionController.new,
    );
