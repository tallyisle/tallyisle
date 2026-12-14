import 'dart:async';
import 'dart:ui' show AppExitResponse, PointerDeviceKind;

import 'package:drift/drift.dart' show TableUpdate, TableUpdateQuery;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart' show ImperativeRouteMatch;

import '../core/app_version.dart';
import '../core/failure.dart';
import '../data/automation/mcp_server_service.dart';
import '../data/backup/backup_sync_scheduler.dart';
import '../data/backup/tally_backup_service.dart';
import '../data/catalog/exchange_rate_provider.dart';
import '../data/db/database.dart';
import '../domain/model/codes.dart';
import '../domain/rules/app_lock_rules.dart';
import '../domain/rules/app_settings_rules.dart';
import '../domain/rules/cloud_sync_rules.dart';
import '../domain/rules/url_scheme_rules.dart'
    show
        autoBillDraftsRoute,
        autoBillHubRoute,
        sanitizeExternalLaunchRoute,
        tryResolvePureUiUrlSchemeRoute;
import '../features/automation/automation_providers.dart';
import '../features/backup/backup_providers.dart';
import '../features/backup/post_restore_refresh.dart';
import '../features/common/tally_button.dart'
    show
        tallyFabTheme,
        tallyPrimaryButtonTheme,
        tallySoftOutlinedButtonTheme,
        tallyTextButtonTheme;
import '../features/common/tally_card.dart'
    show tallyAppBarTheme, tallyCardTheme;
import '../features/common/tally_form_fields.dart'
    show tallyChipTheme, tallyInputDecorationTheme, tallySegmentedButtonTheme;
import '../features/currencies/currency_rate_providers.dart';
import '../features/deposit/fixed_deposit_providers.dart';
import '../features/installment/installment_providers.dart';
import '../features/periodic/periodic_providers.dart';
import '../features/reminder/reminder_providers.dart';
import '../features/savings/savings_providers.dart';
import '../features/security/app_lock_gate.dart';
import '../features/security/app_lock_providers.dart';
import '../platform/auto_bill_bridge.dart';
import '../platform/files.dart' show Capability;
import '../platform/notifications.dart' show LiveGatedReminderScheduler;
import 'adaptive.dart';
import 'desktop_shell.dart';
import 'providers.dart';
import 'router.dart';

/// User-facing version shown in 「更多」 and 「帮助与关于」 (ADR-019).
const String appDisplayVersion = appVersionName;

TextStyle _withDesktopFontFallback(TextStyle? style, TextStyle? fallbackBase) {
  final effective = style ?? fallbackBase;
  if (effective == null) {
    return const TextStyle(fontFamilyFallback: desktopCjkFontFallback);
  }
  return effective.copyWith(fontFamilyFallback: desktopCjkFontFallback);
}

@visibleForTesting
ThemeData buildDesktopTheme(ThemeData base) => _buildDesktopTheme(base);

ThemeData _buildDesktopTheme(ThemeData base) {
  final scheme = base.colorScheme;
  final textTheme = base.textTheme.apply(
    fontFamilyFallback: desktopCjkFontFallback,
  );
  final primaryTextTheme = base.primaryTextTheme.apply(
    fontFamilyFallback: desktopCjkFontFallback,
  );
  final baseChipTheme = tallyChipTheme(scheme, isDesktop: true);
  final baseSegmentedTheme = tallySegmentedButtonTheme(scheme, isDesktop: true);

  return base.copyWith(
    textTheme: textTheme,
    primaryTextTheme: primaryTextTheme,
    appBarTheme:
        tallyAppBarTheme(
          scheme,
          fontFamilyFallback: desktopCjkFontFallback,
        ).copyWith(
          toolbarTextStyle: _withDesktopFontFallback(
            base.appBarTheme.toolbarTextStyle,
            textTheme.bodyMedium?.copyWith(color: scheme.onSurface),
          ),
        ),
    tabBarTheme: base.tabBarTheme.copyWith(
      labelStyle: _withDesktopFontFallback(
        base.tabBarTheme.labelStyle,
        const TextStyle(),
      ),
      unselectedLabelStyle: _withDesktopFontFallback(
        base.tabBarTheme.unselectedLabelStyle,
        const TextStyle(),
      ),
    ),
    dialogTheme: base.dialogTheme.copyWith(
      titleTextStyle: _withDesktopFontFallback(
        base.dialogTheme.titleTextStyle,
        textTheme.headlineSmall,
      ),
      contentTextStyle: _withDesktopFontFallback(
        base.dialogTheme.contentTextStyle,
        textTheme.bodyMedium,
      ),
    ),
    popupMenuTheme: base.popupMenuTheme.copyWith(
      textStyle: _withDesktopFontFallback(
        base.popupMenuTheme.textStyle,
        textTheme.titleMedium,
      ),
      labelTextStyle: base.popupMenuTheme.labelTextStyle != null
          ? WidgetStateProperty.resolveWith<TextStyle?>((states) {
              return _withDesktopFontFallback(
                base.popupMenuTheme.labelTextStyle?.resolve(states),
                textTheme.labelLarge,
              );
            })
          : WidgetStateProperty.resolveWith<TextStyle?>((states) {
              final color = states.contains(WidgetState.disabled)
                  ? scheme.onSurface.withValues(alpha: 0.38)
                  : scheme.onSurface;
              return _withDesktopFontFallback(
                textTheme.labelLarge?.copyWith(color: color),
                textTheme.labelLarge,
              );
            }),
    ),
    snackBarTheme: base.snackBarTheme.copyWith(
      contentTextStyle: _withDesktopFontFallback(
        base.snackBarTheme.contentTextStyle,
        textTheme.bodyMedium?.copyWith(color: scheme.onInverseSurface),
      ),
    ),
    tooltipTheme: base.tooltipTheme.copyWith(
      textStyle: _withDesktopFontFallback(
        base.tooltipTheme.textStyle,
        textTheme.bodyMedium?.copyWith(
          color: base.brightness == Brightness.dark
              ? Colors.black
              : Colors.white,
          fontSize: 12,
        ),
      ),
    ),
    badgeTheme: base.badgeTheme.copyWith(
      textStyle: _withDesktopFontFallback(
        base.badgeTheme.textStyle,
        textTheme.labelSmall,
      ),
    ),
    inputDecorationTheme: tallyInputDecorationTheme(scheme, isDesktop: true),
    cardTheme: tallyCardTheme(scheme),
    chipTheme: baseChipTheme.copyWith(
      labelStyle: _withDesktopFontFallback(
        baseChipTheme.labelStyle,
        textTheme.labelLarge?.copyWith(
          color: WidgetStateColor.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return scheme.onSurface;
            }
            if (states.contains(WidgetState.selected)) {
              return scheme.onSecondaryContainer;
            }
            return scheme.onSurfaceVariant;
          }),
        ),
      ),
      secondaryLabelStyle: _withDesktopFontFallback(
        baseChipTheme.secondaryLabelStyle,
        textTheme.labelLarge?.copyWith(color: scheme.onSecondaryContainer),
      ),
    ),
    filledButtonTheme: tallyPrimaryButtonTheme(scheme, isDesktop: true),
    outlinedButtonTheme: tallySoftOutlinedButtonTheme(scheme, isDesktop: true),
    textButtonTheme: tallyTextButtonTheme(scheme, isDesktop: true),
    floatingActionButtonTheme: tallyFabTheme(scheme),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: baseSegmentedTheme.style?.copyWith(
        textStyle: WidgetStatePropertyAll<TextStyle?>(
          _withDesktopFontFallback(
            baseSegmentedTheme.style?.textStyle?.resolve(const <WidgetState>{}),
            textTheme.labelLarge,
          ),
        ),
      ),
    ),
  );
}

String brandName(Locale locale) =>
    locale.languageCode.toLowerCase() == 'zh' ? '帐屿' : 'TallyIsle';

/// Subclasses [AppLifecycleListener] to wire [onExitRequested] for desktop
/// window-close requests while delegating lifecycle state transitions to
/// [_TallyIsleAppState.didChangeAppLifecycleState] (avoiding debug state-machine
/// assertions when widget tests dispatch `paused -> resumed` directly).
final class _AppExitLifecycleListener extends AppLifecycleListener {
  _AppExitLifecycleListener({required super.onExitRequested});

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {}
}

class TallyIsleApp extends ConsumerStatefulWidget {
  const TallyIsleApp({super.key});
  @override
  ConsumerState<TallyIsleApp> createState() => _TallyIsleAppState();
}

class _TallyIsleAppState extends ConsumerState<TallyIsleApp>
    with WidgetsBindingObserver {
  static final ScrollBehavior _appScrollBehavior =
      const MaterialScrollBehavior().copyWith(
        dragDevices: const <PointerDeviceKind>{
          PointerDeviceKind.touch,
          PointerDeviceKind.mouse,
          PointerDeviceKind.stylus,
          PointerDeviceKind.invertedStylus,
          PointerDeviceKind.trackpad,
        },
      );

  final GlobalKey _appLockGateKey = GlobalKey();
  final DesktopPopupRouteObserver _popupObserver = DesktopPopupRouteObserver();
  late final router = buildRouter(
    observers: <NavigatorObserver>[_popupObserver],
    popupObserver: _popupObserver,
  );
  AppLifecycleListener? _lifecycleListener;
  BackupSyncScheduler? _backupSyncScheduler;
  TallyBackupService? _schedulerService;
  McpServerService? _mcpServerService;
  Future<BackupSyncScheduler?>? _schedulerInitFuture;
  StreamSubscription<String>? _launchRouteSub;
  StreamSubscription<String>? _deepLinkSub;
  StreamSubscription<CapturedPaymentEvent>? _capturedEventSub;
  StreamSubscription<AutoBillSharedPayload>? _sharedPayloadSub;
  StreamSubscription<AutoBillPromptActionEvent>? _promptActionSub;
  StreamSubscription<SyncBackoffState>? _backoffStateSub;
  StreamSubscription<DatabaseReplaceEvent>? _dbReplacedSub;
  StreamSubscription<Set<TableUpdate>>? _reminderTableUpdatesSub;
  Timer? _reminderResyncDebounceTimer;
  AppDatabase? _subscribedDb;
  final Set<String> _suppressedNotificationCaptureIds = <String>{};
  Future<void>? _inFlightFastTrackIngest;
  final List<String> _deferredLaunchRoutes = <String>[];
  final List<String> _deferredDeepLinks = <String>[];
  final List<AutoBillSharedPayload> _deferredSharedPayloads =
      <AutoBillSharedPayload>[];
  final List<AutoBillPromptActionEvent> _deferredPromptActions =
      <AutoBillPromptActionEvent>[];
  final List<CapturedPaymentEvent> _deferredCapturedEvents =
      <CapturedPaymentEvent>[];
  static const int _maxDeferredExternalItems = 64;
  int _deepLinkSeq = 0;
  int _capturedEventSeq = 0;
  int _backgroundLifecycleEpoch = 0;
  Future<bool> Function(CapturedPaymentEvent event)? _registeredLiveHandler;
  AppLifecycleState? _lifecycleState;
  bool _disposed = false;
  bool _syncRunning = false;
  bool _pendingResync = false;
  bool _initialCloudAndFxSyncPending = true;
  bool _cloudAndFxStepInProgress = false;
  bool _didEvaluateStartupQuickRecord = false;
  bool _startupQuickRecordEvaluating = false;
  bool _autoOpenedStartupRecordEditor = false;
  bool _userInteractedWithAutoOpenedEditor = false;
  bool _didHandleStartupExternalLaunch = false;

  bool get _isBackgroundedLifecycle {
    final state = _lifecycleState ?? WidgetsBinding.instance.lifecycleState;
    return state != null && state != AppLifecycleState.resumed;
  }

  @override
  void initState() {
    super.initState();
    _lifecycleState = WidgetsBinding.instance.lifecycleState;
    WidgetsBinding.instance.addObserver(this);
    _lifecycleListener = _AppExitLifecycleListener(
      onExitRequested: _handleExitRequested,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed || !mounted) return;
      ref.read(initialStartupSyncPendingProvider.notifier).setPending(true);
      _attachDatabaseReplaceListenerIfNeeded(ref.read(databaseProvider).value);
      _attachLaunchRouteListener();
      _scheduleStartupQuickRecordEvaluation();
      unawaited(_runLifecycleSync(isInitial: true));
    });
  }

  void _attachDatabaseReplaceListenerIfNeeded(AppDatabase? db) {
    if (_disposed || !mounted || db == null) return;
    if (identical(_subscribedDb, db) &&
        _dbReplacedSub != null &&
        _reminderTableUpdatesSub != null) {
      return;
    }
    _reminderResyncDebounceTimer?.cancel();
    _reminderResyncDebounceTimer = null;
    unawaited(_dbReplacedSub?.cancel());
    unawaited(_reminderTableUpdatesSub?.cancel());
    _subscribedDb = db;
    _dbReplacedSub = db.watchDatabaseReplaced().listen((event) {
      if (_disposed || !mounted) return;
      unawaited(_handleRootDatabaseReplaced(db, event));
    });
    _reminderTableUpdatesSub = db
        .tableUpdates(
          TableUpdateQuery.onAllTables([
            db.assets,
            db.records,
            db.recordPeriods,
            db.installments,
            db.preferences,
          ]),
        )
        .listen(_onReminderWatchedTablesUpdated);
  }

  void _onReminderWatchedTablesUpdated(Set<TableUpdate> _) {
    if (_disposed || !mounted || _syncRunning) return;
    if (_schedulerService?.isSuppressingTableChangeTriggers == true) {
      _reminderResyncDebounceTimer?.cancel();
      _reminderResyncDebounceTimer = null;
      return;
    }
    _reminderResyncDebounceTimer?.cancel();
    _reminderResyncDebounceTimer = Timer(const Duration(milliseconds: 800), () {
      _reminderResyncDebounceTimer = null;
      if (_disposed || !mounted) return;
      unawaited(_resyncRemindersBestEffort());
    });
  }

  Future<void> _resyncRemindersBestEffort() async {
    if (_disposed || !mounted) return;
    try {
      final service = await ref.read(reminderServiceProvider.future);
      if (_disposed || !mounted) return;
      await service.resyncAll();
    } catch (_) {
      // Non-blocking debounced due-reminder sync.
    }
  }

  Future<void> _handleRootDatabaseReplaced(
    AppDatabase db,
    DatabaseReplaceEvent event,
  ) async {
    if (_disposed || !mounted) return;
    await invalidateAllAfterDatabaseReplace(
      ref,
      forReplaceGeneration: event.generation,
    );
    if (_disposed || !mounted) return;
    await _evictDanglingDetailRouteIfNeeded(
      db,
      isFullReplace: event.isFullReplace,
    );
  }

  Future<void> _evictDanglingDetailRouteIfNeeded(
    AppDatabase db, {
    required bool isFullReplace,
  }) async {
    if (_disposed || !mounted) return;
    try {
      Future<String?> checkDanglingFallback(List<String> segs) async {
        if (segs.length < 2) return null;
        final isEditRoute = segs.last == 'edit';

        if (segs[0] == 'record' && segs[1] != 'new') {
          final recordId = segs[1];
          if (isEditRoute && isFullReplace) return '/';
          final row = await (db.select(
            db.records,
          )..where((t) => t.recordId.equals(recordId))).getSingleOrNull();
          return row == null ? '/' : null;
        }

        if (segs[0] == 'assets') {
          final assetId = int.tryParse(segs[1]);
          if (assetId == null) return null;
          if (isEditRoute && isFullReplace) return '/assets';
          final row = await (db.select(
            db.assets,
          )..where((t) => t.id.equals(assetId))).getSingleOrNull();
          return row == null ? '/assets' : null;
        }

        if (segs[0] == 'debts') {
          final debtId = int.tryParse(segs[1]);
          if (debtId == null) return null;
          if (isEditRoute && isFullReplace) return '/debts';
          final row = await (db.select(
            db.assets,
          )..where((t) => t.id.equals(debtId))).getSingleOrNull();
          return (row == null || row.type != AssetType.debt) ? '/debts' : null;
        }

        if (segs[0] == 'installments') {
          final instId = int.tryParse(segs[1]);
          if (instId == null) return null;
          if (isEditRoute && isFullReplace) return '/installments';
          final row = await (db.select(
            db.installments,
          )..where((t) => t.id.equals(instId))).getSingleOrNull();
          return row == null ? '/installments' : null;
        }

        if (segs[0] == 'periodic') {
          final periodId = int.tryParse(segs[1]);
          if (periodId == null) return null;
          if (isEditRoute && isFullReplace) return '/periodic';
          final row = await (db.select(
            db.recordPeriods,
          )..where((t) => t.id.equals(periodId))).getSingleOrNull();
          return row == null ? '/periodic' : null;
        }

        if (segs[0] == 'savings') {
          final planId = int.tryParse(segs[1]);
          if (planId == null) return null;
          if (isEditRoute && isFullReplace) return '/savings';
          final row = await (db.select(
            db.moneySavePlans,
          )..where((t) => t.id.equals(planId))).getSingleOrNull();
          return row == null ? '/savings' : null;
        }

        if (segs[0] == 'deposits' && segs.length >= 3) {
          final assetId = int.tryParse(segs[1]);
          if (assetId == null) return null;
          if (isFullReplace) return '/deposits';
          final row = await (db.select(
            db.assets,
          )..where((t) => t.id.equals(assetId))).getSingleOrNull();
          return row == null ? '/deposits' : null;
        }

        if (segs[0] == 'stats' && segs.length >= 3) {
          if (segs[1] == 'category') {
            final catId = int.tryParse(segs[2]);
            if (catId == null) return null;
            final row = await (db.select(
              db.recordCategories,
            )..where((t) => t.id.equals(catId))).getSingleOrNull();
            return row == null ? '/stats/category' : null;
          }
          if (segs[1] == 'tag') {
            final tagId = segs[2];
            final row = await (db.select(
              db.tags,
            )..where((t) => t.tagId.equals(tagId))).getSingleOrNull();
            return row == null ? '/stats/tags' : null;
          }
        }

        if (segs[0] == 'import' && segs.length >= 3 && segs[1] == 'batches') {
          final batchId = int.tryParse(segs[2]);
          if (batchId == null) return null;
          final row = await (db.select(
            db.importPlatforms,
          )..where((t) => t.id.equals(batchId))).getSingleOrNull();
          return row == null ? '/import/batches' : null;
        }

        if (segs[0] == 'wishes' && segs[1] != 'new') {
          final wishId = segs[1];
          if (isEditRoute && isFullReplace) return '/wishes';
          final row = await (db.select(
            db.wishes,
          )..where((t) => t.id.equals(wishId))).getSingleOrNull();
          return row == null ? '/wishes' : null;
        }

        if (segs[0] == 'notes' && segs[1] != 'new' && segs[1] != 'trash') {
          final noteId = int.tryParse(segs[1]);
          if (noteId == null) return null;
          if (isEditRoute && isFullReplace) return '/notes';
          final row = await (db.select(
            db.notes,
          )..where((t) => t.id.equals(noteId))).getSingleOrNull();
          return row == null ? '/notes' : null;
        }

        if (segs[0] == 'templates' && segs[1] != 'new') {
          final tplId = int.tryParse(segs[1]);
          if (tplId == null) return null;
          if (isEditRoute && isFullReplace) return '/templates';
          final row = await (db.select(
            db.recordTemplates,
          )..where((t) => t.id.equals(tplId))).getSingleOrNull();
          return row == null ? '/templates' : null;
        }

        if (segs[0] == 'bank-cards' && segs[1] != 'new') {
          final cardId = int.tryParse(segs[1]);
          if (cardId == null) return null;
          if (isEditRoute && isFullReplace) return '/bank-cards';
          final row = await (db.select(
            db.bankCards,
          )..where((t) => t.id.equals(cardId))).getSingleOrNull();
          return row == null ? '/bank-cards' : null;
        }

        return null;
      }

      // Prefer popping pushed imperative detail/edit routes first so any
      // underlying `/workspace` shell stays intact (`P1-3`).
      const maxPopAttempts = 8;
      for (var guard = 0; guard <= maxPopAttempts; guard++) {
        if (_disposed || !mounted) return;
        final topPath = _effectiveTopRouteUri.path;
        final segs = topPath.split('/').where((s) => s.isNotEmpty).toList();
        final fallback = await checkDanglingFallback(segs);
        if (fallback == null || _disposed || !mounted) return;
        if (guard < maxPopAttempts && router.canPop()) {
          router.pop();
          continue;
        }
        final rawTop = _currentTopRouteUri;
        if (rawTop.path == '/workspace') {
          router.go(
            Uri(
              path: '/workspace',
              queryParameters: <String, String>{'target': fallback},
            ).toString(),
          );
        } else {
          router.go(fallback);
        }
        return;
      }
    } catch (_) {
      // Non-blocking route safety fallback.
    }
  }

  Future<bool> _isAppLockedNow() async {
    if (_disposed || !mounted) return false;
    return ref
        .read(appLockSessionProvider.notifier)
        .evaluateEffectiveLockedAsync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed || !mounted) return;
    final previousState = _lifecycleState;
    _lifecycleState = state;
    if (state != AppLifecycleState.resumed) {
      _backgroundLifecycleEpoch++;
      final autoBridge = ref.read(autoBillBridgeProvider);
      if (autoBridge is LiveGatedAutoBillBridge) {
        autoBridge.notifyHostBackgrounded();
      }
    }
    ref
        .read(appLockSessionProvider.notifier)
        .onAppLifecycleTransition(previous: previousState, current: state);
    if (state == AppLifecycleState.resumed) {
      ref
        ..invalidate(accessibilityStatusProvider)
        ..invalidate(notificationListenerStatusProvider)
        ..invalidate(overlayPermissionStatusProvider);
      unawaited(_runLifecycleSync(isInitial: false));
    } else if (state == AppLifecycleState.paused) {
      unawaited(_runSchedulerOnPause());
    }
  }

  Future<BackupSyncScheduler?> _ensureBackupSyncScheduler() {
    if (_disposed || !mounted) return Future<BackupSyncScheduler?>.value(null);
    return _schedulerInitFuture ??= _initOrUpdateBackupSyncScheduler()
        .whenComplete(() {
          _schedulerInitFuture = null;
        });
  }

  Future<BackupSyncScheduler?> _initOrUpdateBackupSyncScheduler() async {
    if (_disposed || !mounted) return null;
    final service = await ref.read(tallyBackupServiceProvider.future);
    if (_disposed || !mounted) return null;

    var scheduler = _backupSyncScheduler;
    if (scheduler == null ||
        scheduler.isDisposed ||
        !identical(_schedulerService, service)) {
      await _backoffStateSub?.cancel();
      _backoffStateSub = null;
      await scheduler?.dispose();
      if (_disposed || !mounted) return null;
      _schedulerService = service;
      scheduler = BackupSyncScheduler(
        service: service,
        onCloudSyncOutcome: (outcome) {
          if (_disposed || !mounted) return;
          unawaited(_applyCloudSyncOutcome(outcome));
        },
        onLocalBackupCreated: (_) {
          if (!_disposed && mounted) {
            ref
              ..invalidate(localBackupsProvider)
              ..invalidate(lastBackupAtMsProvider);
          }
        },
        onCloudBackupUploaded: (_) {
          if (!_disposed && mounted) {
            ref
              ..invalidate(webDavBackupsProvider)
              ..invalidate(s3BackupsProvider)
              ..invalidate(activeCloudBackupsProvider)
              ..invalidate(lastBackupAtMsProvider);
          }
        },
      );
      _backupSyncScheduler = scheduler;
      _backoffStateSub = scheduler.watchBackoffState().listen((state) {
        if (!_disposed && mounted) {
          ref.read(syncBackoffStateProvider.notifier).updateState(state);
        }
      });
    }
    await scheduler.start();
    if (_disposed || !mounted) return null;
    return scheduler;
  }

  Future<AppExitResponse> _handleExitRequested() async {
    if (_disposed || !mounted) return AppExitResponse.exit;
    try {
      final scheduler =
          _backupSyncScheduler ??
          await _ensureBackupSyncScheduler().timeout(
            const Duration(seconds: 5),
            onTimeout: () => null,
          );
      await scheduler?.onDesktopExitRequested(
        timeout: const Duration(seconds: 5),
      );
    } catch (_) {
      // Never allow exit backup/sync failures to block desktop window close.
    }
    return AppExitResponse.exit;
  }

  Future<void> _applyCloudSyncOutcome(CloudSyncOutcome outcome) async {
    if (_disposed || !mounted) return;
    ref
      ..invalidate(cloudSyncCursorProvider)
      ..invalidate(lastBackupAtMsProvider);
    if (outcome.conflictBackupFileName != null ||
        outcome.didReplaceLocalDatabase) {
      ref.invalidate(localBackupsProvider);
    }
    if (outcome.archivedBackupFileName != null ||
        outcome.conflictBackupFileName != null ||
        outcome.didReplaceLocalDatabase) {
      ref
        ..invalidate(webDavBackupsProvider)
        ..invalidate(s3BackupsProvider)
        ..invalidate(activeCloudBackupsProvider);
    }
    if (outcome.didReplaceLocalDatabase) {
      await invalidateAllAfterDatabaseReplace(ref);
      return;
    }
    if (outcome.status == CloudSyncStatus.conflict) {
      _notifyBackgroundSyncConflictSafely(outcome);
    }
  }

  void _notifyBackgroundSyncConflictSafely(CloudSyncOutcome outcome) {
    if (_disposed || !mounted) return;
    try {
      final currentPath = _effectiveTopRouteUri.path;
      if (currentPath == '/backup' || currentPath.startsWith('/backup/')) {
        return;
      }
      final navContext = router.routerDelegate.navigatorKey.currentContext;
      final messenger = navContext == null
          ? null
          : ScaffoldMessenger.maybeOf(navContext);
      if (messenger == null) return;
      final backupLabel = outcome.conflictBackupFileName ?? 'conflict_*.tally';
      messenger
        ..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            key: const Key('background_sync_conflict_snackbar'),
            content: Text('检测到多端云同步冲突，本机快照已保护存为 $backupLabel'),
            action: SnackBarAction(
              label: '去处理',
              onPressed: () {
                if (!_disposed && mounted) {
                  _handleLaunchRoute('/backup');
                }
              },
            ),
          ),
        );
    } catch (_) {
      // Never allow background conflict notification to crash UI.
    }
  }

  Future<void> _runSchedulerOnPause() async {
    if (_disposed || !mounted) return;
    try {
      final scheduler = await _ensureBackupSyncScheduler();
      if (_disposed || !mounted || scheduler == null) return;
      await scheduler.onAppPaused();
    } catch (_) {
      // Non-blocking background backup/sync on pause.
    }
  }

  void _attachLaunchRouteListener() {
    final scheduler = ref.read(reminderSchedulerProvider);
    if (scheduler is LiveGatedReminderScheduler) {
      scheduler.setLiveDeliveryGate(() async => !(await _isAppLockedNow()));
    }
    _launchRouteSub ??= scheduler.onLaunchRoute.listen(
      (route) => unawaited(_handleLiveLaunchRoute(route)),
    );

    final autoBridge = ref.read(autoBillBridgeProvider);
    if (autoBridge is LiveGatedAutoBillBridge) {
      autoBridge.setLiveDeliveryGate(() async => !(await _isAppLockedNow()));
      autoBridge.setLiveCallDeliveryGate(_canAcceptLiveAutomationCall);
      _registeredLiveHandler ??= _handleLiveCapturedEvent;
      autoBridge.setLiveCapturedEventHandler(_registeredLiveHandler);
    }
    _deepLinkSub ??= autoBridge.onDeepLink.listen(
      (uri) => unawaited(_handleDeepLink(uri)),
    );
    _capturedEventSub ??= autoBridge.onCapturedEvent.listen(
      (event) => unawaited(_handleCapturedEvent(event)),
    );
    _sharedPayloadSub ??= autoBridge.onSharedPayload.listen(
      (payload) => unawaited(_handleSharedPayload(payload)),
    );
    _promptActionSub ??= autoBridge.onPromptAction.listen(
      (action) => unawaited(_handlePromptAction(action)),
    );
  }

  Future<void> _refreshWidgetSnapshotBestEffort() async {
    if (_disposed || !mounted) return;
    try {
      final widgetService = await ref.read(
        widgetSnapshotServiceProvider.future,
      );
      if (_disposed || !mounted) return;
      await widgetService.syncToPlatform();
      if (!_disposed && mounted) {
        ref.invalidate(widgetSnapshotProvider);
      }
    } catch (_) {
      // Non-blocking widget refresh.
    }
  }

  Future<void> _handleLiveLaunchRoute(String? route) async {
    if (_disposed || !mounted) return;
    final sanitized = sanitizeExternalLaunchRoute(route);
    if (sanitized == null) return;
    if (await _isAppLockedNow()) {
      if (_deferredLaunchRoutes.length < _maxDeferredExternalItems) {
        _deferredLaunchRoutes.add(sanitized);
      }
      return;
    }
    _handleLaunchRoute(sanitized);
  }

  Future<void> _handleSharedPayload(AutoBillSharedPayload payload) async {
    if (_disposed || !mounted || !payload.isValid) return;
    if (await _isAppLockedNow()) {
      if (_deferredSharedPayloads.length < _maxDeferredExternalItems) {
        _deferredSharedPayloads.add(payload);
      }
      return;
    }
    _didHandleStartupExternalLaunch = true;
    switch (payload.kind) {
      case AutoBillSharedPayloadKind.shortcut:
        final target = switch (payload.shortcutAction) {
          AutoBillShortcutAction.home => '/',
          AutoBillShortcutAction.newRecord => '/record/new',
          AutoBillShortcutAction.smartBill => '/automation/smart-bill',
          AutoBillShortcutAction.ocrBill => '/automation/ocr',
          AutoBillShortcutAction.drafts => autoBillDraftsRoute,
          _ => null,
        };
        _handleLaunchRoute(target);
      case AutoBillSharedPayloadKind.text:
      case AutoBillSharedPayloadKind.image:
        ref.read(pendingSharedPayloadProvider.notifier).push(payload);
        final currentPath = _effectiveTopRouteUri.path;
        if (currentPath != '/automation/smart-bill') {
          _handleLaunchRoute('/automation/smart-bill');
        }
    }
  }

  Future<bool> _canAcceptLiveAutomationCall(
    String method,
    Object? arguments,
  ) async {
    if (_disposed || !mounted) return false;
    if (await _isAppLockedNow()) return false;
    if (method == 'onCapturedEvent' && _isBackgroundedLifecycle) {
      return false;
    }
    if (!_initialCloudAndFxSyncPending && !_cloudAndFxStepInProgress) {
      return true;
    }
    switch (method) {
      case 'onSharedPayload':
        return true;
      case 'onCapturedEvent':
        // Keep in native SharedPreferences / UserDefaults across OS process
        // kills (`F-09`) and allow native capture fallback notifications until
        // Step ①/② startup sync completes.
        return false;
      case 'onPromptAction':
        if (arguments is! Map) return false;
        final event = AutoBillPromptActionEvent.fromMap(arguments);
        if (event == null) return false;
        if (!event.mutatesDatabase) return true;
        if (event.action != AutoBillPromptActionKind.ignoreDraft) {
          _didHandleStartupExternalLaunch = true;
        }
        return false;
      case 'onDeepLink':
        final uri = (arguments as String?)?.trim();
        if (uri == null || uri.isEmpty) return false;
        if (tryResolvePureUiUrlSchemeRoute(uri) != null) {
          return true;
        }
        _didHandleStartupExternalLaunch = true;
        return false;
      default:
        return true;
    }
  }

  Future<bool> _handlePromptAction(AutoBillPromptActionEvent event) async {
    if (_disposed || !mounted || !event.isValid) return false;
    final locked = await _isAppLockedNow();
    if (locked ||
        ((_initialCloudAndFxSyncPending || _cloudAndFxStepInProgress) &&
            event.mutatesDatabase)) {
      if (_deferredPromptActions.length < _maxDeferredExternalItems) {
        _deferredPromptActions.add(event);
      }
      if (!locked && event.action != AutoBillPromptActionKind.ignoreDraft) {
        _didHandleStartupExternalLaunch = true;
      }
      return false;
    }
    if (event.action != AutoBillPromptActionKind.ignoreDraft) {
      _didHandleStartupExternalLaunch = true;
    }
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      if (_disposed || !mounted) return false;
      final res = await service.executePromptAction(event);
      if (_disposed || !mounted) return false;
      var navigated = false;
      if (res.targetRoute != null) {
        _handleLaunchRoute(res.targetRoute);
        navigated = true;
      }
      await _refreshWidgetSnapshotBestEffort();
      return navigated;
    } on Failure catch (f) {
      if (_disposed || !mounted) return false;
      var navigated = false;
      if (event.draftId != null) {
        _handleLaunchRoute(
          Uri(
            path: autoBillHubRoute,
            queryParameters: {'draftId': '${event.draftId}'},
          ).toString(),
        );
        navigated = true;
      }
      final navContext = router.routerDelegate.navigatorKey.currentContext;
      if (navContext != null && navContext.mounted) {
        ScaffoldMessenger.maybeOf(
          navContext,
        )?.showSnackBar(SnackBar(content: Text(f.message)));
      }
      return navigated;
    } catch (_) {
      // Non-blocking prompt action execution.
      return false;
    }
  }

  Uri get _currentTopRouteUri {
    final config = router.routerDelegate.currentConfiguration;
    if (config.isNotEmpty) {
      final top = config.last;
      if (top is ImperativeRouteMatch) {
        return top.matches.uri;
      }
      return config.uri;
    }
    return router.routeInformationProvider.value.uri;
  }

  /// Resolves the logical active route URI, unwrapping `/workspace?target=...`
  /// when the top route is the desktop/tablet workspace shell (`P1-3`).
  Uri get _effectiveTopRouteUri {
    final top = _currentTopRouteUri;
    if (top.path == '/workspace') {
      final target = top.queryParameters['target'];
      if (target != null && target.trim().isNotEmpty) {
        final parsed = Uri.tryParse(target.trim());
        if (parsed != null && parsed.path.isNotEmpty) {
          return parsed;
        }
      }
      final settings =
          (ref.exists(databaseProvider) || ref.exists(appSettingsProvider))
          ? (ref.read(appSettingsProvider).value ?? AppSettings.defaults)
          : AppSettings.defaults;
      final navCtx = router.routerDelegate.navigatorKey.currentContext;
      final isTablet = navCtx != null && DesktopAdaptive.isTablet(navCtx);
      final pinned = settings.effectiveSidebarPinnedRoutes(isTablet: isTablet);
      final fallback = pinned.isNotEmpty ? pinned.first : '/budget';
      return Uri.parse(fallback);
    }
    return top;
  }

  void _recordClickedAutoBillCaptureId(String captureId) {
    if (_suppressedNotificationCaptureIds.length >= 32) {
      _suppressedNotificationCaptureIds.remove(
        _suppressedNotificationCaptureIds.first,
      );
    }
    _suppressedNotificationCaptureIds.add(captureId);
  }

  /// Fast-tracks offline local `KEY_DRAFT` ingestion when the user taps an
  /// auto-bill notification (`?captureId=` / `?draftId=` / `?tab=drafts`) while
  /// App Lock is unlocked (`docs/modules/auto-bill-ocr.md`, Decision 7A).
  ///
  /// Intentionally decoupled from `_initialCloudAndFxSyncPending` and
  /// `_cloudAndFxStepInProgress` so `_ConfirmDraftPanel` opens in `< 200ms`
  /// without blocking behind slow WebDAV/S3 cloud sync (Step ①) or 4s online
  /// FX sync (Step ②). Runs inside `backupSvc.runInBackgroundCaptureScope`
  /// with `forceDraftOnly: true, allowAiFallback: false` so writing `KEY_DRAFT`
  /// never mutates `record`/`asset.balance_minor` and never triggers a
  /// premature cloud push before Step ① pull/merge settles.
  Future<void> _fastTrackNotificationCaptureIngest({String? captureId}) {
    final prev = _inFlightFastTrackIngest;
    late final Future<void> current;
    current =
        () async {
          if (prev != null) {
            try {
              await prev;
            } catch (_) {}
          }
          await _runFastTrackNotificationCaptureIngest(captureId: captureId);
        }().whenComplete(() {
          if (identical(_inFlightFastTrackIngest, current)) {
            _inFlightFastTrackIngest = null;
          }
        });
    _inFlightFastTrackIngest = current;
    return current;
  }

  Future<void> _runFastTrackNotificationCaptureIngest({
    String? captureId,
  }) async {
    if (_disposed || !mounted) return;
    if (await _isAppLockedNow()) return;
    if (_disposed || !mounted) return;
    final cleanCid = captureId?.trim();
    final effectiveCaptureId = (cleanCid != null && cleanCid.isNotEmpty)
        ? cleanCid
        : null;
    if (effectiveCaptureId != null) {
      _recordClickedAutoBillCaptureId(effectiveCaptureId);
    }
    try {
      // Warm category & account providers so _ConfirmDraftPanel has data on frame 1.
      final bookId = ref.read(currentBookIdProvider).value ?? 1;
      ref.read(categoriesProvider(bookId));
      ref.read(assetsProvider);
      ref.read(assetBooksProvider);
      ref.read(autoBillDraftsProvider);

      final service = await ref.read(autoBillServiceProvider.future);
      final backupSvc = await ref.read(tallyBackupServiceProvider.future);
      if (_disposed || !mounted || await _isAppLockedNow()) return;

      final suppressedIds = <String>{
        ..._suppressedNotificationCaptureIds,
        if (effectiveCaptureId != null) effectiveCaptureId,
      };
      var bumpedPrioritized = false;
      await backupSvc.runInBackgroundCaptureScope(
        () => service.ingestCapturedEvents(
          forceDraftOnly: true,
          allowAiFallback: false,
          prioritizeCaptureId: effectiveCaptureId,
          suppressNotificationCaptureIds: suppressedIds.isEmpty
              ? null
              : suppressedIds,
          onPrioritizedCaptureIngested: () {
            bumpedPrioritized = true;
            if (!_disposed && mounted) {
              ref
                  .read(pendingAutoBillDraftOpenProvider.notifier)
                  .bumpIfPending();
            }
          },
          onSuppressedCapturesConsumed: (consumedIds) {
            for (final cid in consumedIds) {
              if (!_deferredCapturedEvents.any(
                (e) => e.captureId?.trim() == cid,
              )) {
                _suppressedNotificationCaptureIds.remove(cid);
              }
            }
          },
        ),
      );
      if (!_disposed && mounted && !bumpedPrioritized) {
        ref.read(pendingAutoBillDraftOpenProvider.notifier).bumpIfPending();
      }
    } catch (_) {
      // Non-blocking fast-track; lifecycle sync Step ③ remains the fallback.
    }
  }

  void _handleLaunchRoute(String? route) {
    if (_disposed || !mounted || route == null || route.isEmpty) return;
    _didHandleStartupExternalLaunch = true;
    final targetUri = Uri.tryParse(route);
    var requestedAutoBillDraftOpen = false;
    if (targetUri != null && targetUri.path == autoBillHubRoute) {
      final draftId = int.tryParse(targetUri.queryParameters['draftId'] ?? '');
      final rawCid = targetUri.queryParameters['captureId']?.trim();
      final captureId = (rawCid != null && rawCid.isNotEmpty) ? rawCid : null;
      if ((draftId != null && draftId > 0) || captureId != null) {
        requestedAutoBillDraftOpen = true;
        if (captureId != null) {
          _recordClickedAutoBillCaptureId(captureId);
        }
        ref
            .read(pendingAutoBillDraftOpenProvider.notifier)
            .requestOpen(draftId: draftId, captureId: captureId);
      }
      final tab = targetUri.queryParameters['tab']?.trim().toLowerCase();
      if (requestedAutoBillDraftOpen ||
          tab == 'drafts' ||
          tab == 'draft' ||
          tab == '1') {
        unawaited(_fastTrackNotificationCaptureIngest(captureId: captureId));
      }
    }
    final currentUri = _currentTopRouteUri;
    final effectiveUri = _effectiveTopRouteUri;
    final current = currentUri.toString();
    final replaceAutoOpenedEditor =
        _autoOpenedStartupRecordEditor &&
        currentUri.path == '/record/new' &&
        router.canPop();
    if (replaceAutoOpenedEditor) {
      _autoOpenedStartupRecordEditor = false;
      _userInteractedWithAutoOpenedEditor = false;
      if (current == route) return;
    } else if (requestedAutoBillDraftOpen &&
        (currentUri.path == autoBillHubRoute ||
            effectiveUri.path == autoBillHubRoute)) {
      return;
    } else if (current == route || effectiveUri.toString() == route) {
      return;
    }
    if (route == '/' ||
        route == '/stats' ||
        route.startsWith('/stats?') ||
        route == '/assets' ||
        route == '/me' ||
        route.startsWith('/me?')) {
      router.go(route);
      return;
    }
    if (replaceAutoOpenedEditor) {
      unawaited(router.pushReplacement(route));
      return;
    }
    unawaited(router.push(route));
  }

  void _dismissAutoOpenedStartupEditorIfNeeded() {
    if (_disposed || !mounted || _userInteractedWithAutoOpenedEditor) return;
    if (_autoOpenedStartupRecordEditor &&
        _currentTopRouteUri.path == '/record/new' &&
        router.canPop()) {
      _autoOpenedStartupRecordEditor = false;
      _userInteractedWithAutoOpenedEditor = false;
      router.pop();
    }
  }

  Future<bool> _handleDeepLink(String rawUri) async {
    if (_disposed || !mounted || rawUri.trim().isEmpty) return false;
    final locked = await _isAppLockedNow();
    if (locked) {
      if (_deferredDeepLinks.length < _maxDeferredExternalItems) {
        _deferredDeepLinks.add(rawUri);
      }
      return false;
    }
    if (_initialCloudAndFxSyncPending || _cloudAndFxStepInProgress) {
      final pureUiRoute = tryResolvePureUiUrlSchemeRoute(rawUri);
      if (pureUiRoute != null) {
        _handleLaunchRoute(pureUiRoute);
        return true;
      }
      if (_deferredDeepLinks.length < _maxDeferredExternalItems) {
        _deferredDeepLinks.add(rawUri);
      }
      _didHandleStartupExternalLaunch = true;
      return false;
    }
    _didHandleStartupExternalLaunch = true;
    try {
      final service = await ref.read(urlSchemeServiceProvider.future);
      if (_disposed || !mounted) return false;
      final seq = _deepLinkSeq++;
      final result = await service.executeUri(
        rawUri,
        commandId:
            'live-deeplink:$seq:${DateTime.now().microsecondsSinceEpoch}',
      );
      if (_disposed || !mounted) return false;
      var navigated = false;
      if (result.targetRoute != null) {
        _handleLaunchRoute(result.targetRoute);
        navigated = true;
      }
      if (result.wroteRecord || result.createdDraftId != null) {
        await _refreshWidgetSnapshotBestEffort();
      }
      return navigated;
    } catch (_) {
      // Non-blocking external deep-link handling.
      return false;
    }
  }

  /// Handles live native `onCapturedEvent` MethodChannel calls and returns
  /// `true` ONLY after SQLite ingestion genuinely completes. When backgrounded,
  /// locked, or gated behind startup Cloud/FX sync, returns `false` without
  /// volatile in-memory buffering so native keeps the persisted event on disk
  /// and immediately posts `postCaptureFallback`.
  Future<bool> _handleLiveCapturedEvent(CapturedPaymentEvent event) async {
    if (_disposed || !mounted) return false;
    final startBgEpoch = _backgroundLifecycleEpoch;
    final sw = Stopwatch()..start();
    if (_isBackgroundedLifecycle ||
        await _isAppLockedNow() ||
        _disposed ||
        !mounted ||
        _isBackgroundedLifecycle ||
        _backgroundLifecycleEpoch != startBgEpoch ||
        sw.elapsedMilliseconds >= 1000 ||
        _initialCloudAndFxSyncPending ||
        _cloudAndFxStepInProgress) {
      return false;
    }
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      if (_disposed ||
          !mounted ||
          _isBackgroundedLifecycle ||
          _backgroundLifecycleEpoch != startBgEpoch ||
          sw.elapsedMilliseconds >= 1000 ||
          await _isAppLockedNow() ||
          _disposed ||
          !mounted ||
          _isBackgroundedLifecycle ||
          _backgroundLifecycleEpoch != startBgEpoch ||
          sw.elapsedMilliseconds >= 1000 ||
          _initialCloudAndFxSyncPending ||
          _cloudAndFxStepInProgress) {
        return false;
      }
      final evCid = event.captureId?.trim();
      final suppressPrompt =
          evCid != null &&
          evCid.isNotEmpty &&
          _suppressedNotificationCaptureIds.contains(evCid);
      if (suppressPrompt) {
        final backupSvc = await ref.read(tallyBackupServiceProvider.future);
        if (_disposed ||
            !mounted ||
            _isBackgroundedLifecycle ||
            _backgroundLifecycleEpoch != startBgEpoch ||
            sw.elapsedMilliseconds >= 1000 ||
            await _isAppLockedNow() ||
            _disposed ||
            !mounted ||
            _isBackgroundedLifecycle ||
            _backgroundLifecycleEpoch != startBgEpoch ||
            sw.elapsedMilliseconds >= 1000 ||
            _initialCloudAndFxSyncPending ||
            _cloudAndFxStepInProgress) {
          return false;
        }
        await backupSvc.runInBackgroundCaptureScope(
          () => service.ingestCapturedEvent(
            event,
            index: _capturedEventSeq++,
            forceDraftOnly: true,
            suppressPrompt: true,
            allowAiFallback: false,
          ),
        );
        _suppressedNotificationCaptureIds.remove(evCid);
      } else {
        await service.ingestCapturedEvent(
          event,
          index: _capturedEventSeq++,
          suppressPrompt: false,
        );
      }
      if (!_disposed && mounted) {
        ref.read(pendingAutoBillDraftOpenProvider.notifier).bumpIfPending();
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _handleCapturedEvent(
    CapturedPaymentEvent event, {
    bool retainSuppressedCaptureId = false,
  }) async {
    if (_disposed || !mounted) return;
    if (await _isAppLockedNow() ||
        _initialCloudAndFxSyncPending ||
        _cloudAndFxStepInProgress) {
      if (_deferredCapturedEvents.length < _maxDeferredExternalItems) {
        _deferredCapturedEvents.add(event);
      }
      return;
    }
    try {
      final startedInBackground = _isBackgroundedLifecycle;
      final service = await ref.read(autoBillServiceProvider.future);
      if (_disposed || !mounted) return;
      final evCid = event.captureId?.trim();
      final suppressPrompt =
          evCid != null &&
          evCid.isNotEmpty &&
          _suppressedNotificationCaptureIds.contains(evCid);
      final forceDraftOnly =
          startedInBackground || _isBackgroundedLifecycle || suppressPrompt;
      if (forceDraftOnly) {
        final backupSvc = await ref.read(tallyBackupServiceProvider.future);
        if (_disposed || !mounted) return;
        await backupSvc.runInBackgroundCaptureScope(
          () => service.ingestCapturedEvent(
            event,
            index: _capturedEventSeq++,
            forceDraftOnly: true,
            suppressPrompt: suppressPrompt,
            allowAiFallback: !suppressPrompt,
          ),
        );
      } else {
        await service.ingestCapturedEvent(
          event,
          index: _capturedEventSeq++,
          suppressPrompt: suppressPrompt,
        );
      }
      if (suppressPrompt && !retainSuppressedCaptureId) {
        _suppressedNotificationCaptureIds.remove(evCid);
      }
      if (!_disposed && mounted) {
        ref.read(pendingAutoBillDraftOpenProvider.notifier).bumpIfPending();
      }
    } catch (_) {
      // Non-blocking capture event ingestion.
    }
  }

  Future<void> _consumeUnlockedExternalInputs(
    Future<void> Function(Future<void> Function() action) safeStep, {
    bool isInitialStartup = false,
  }) async {
    await safeStep(() async {
      if (await _isAppLockedNow()) return;
      if (_deferredLaunchRoutes.isNotEmpty) {
        final queued = List<String>.of(_deferredLaunchRoutes)
            .map(sanitizeExternalLaunchRoute)
            .whereType<String>()
            .toList(growable: false);
        _deferredLaunchRoutes.clear();
        if (queued.isNotEmpty) {
          _didHandleStartupExternalLaunch = true;
          for (final route in queued) {
            _handleLaunchRoute(route);
          }
        }
      }
      final scheduler = ref.read(reminderSchedulerProvider);
      final pending = sanitizeExternalLaunchRoute(
        await scheduler.consumePendingLaunchRoute(),
      );
      if (pending != null) {
        _didHandleStartupExternalLaunch = true;
        _handleLaunchRoute(pending);
      }
    });
    await safeStep(() async {
      if (await _isAppLockedNow()) return;
      if (_deferredDeepLinks.isNotEmpty) {
        final queued = List<String>.of(_deferredDeepLinks);
        _deferredDeepLinks.clear();
        for (final uri in queued) {
          final navigated = await _handleDeepLink(uri);
          if (isInitialStartup && !navigated) {
            _dismissAutoOpenedStartupEditorIfNeeded();
          }
        }
      }
      if (await _isAppLockedNow()) return;
      final service = await ref.read(urlSchemeServiceProvider.future);
      if (_disposed || !mounted || await _isAppLockedNow()) return;
      final res = await service.consumeAndExecutePendingDeepLink();
      if (_disposed || !mounted || res == null) return;
      _didHandleStartupExternalLaunch = true;
      if (res.targetRoute != null) {
        _handleLaunchRoute(res.targetRoute);
      } else if (isInitialStartup) {
        _dismissAutoOpenedStartupEditorIfNeeded();
      }
    });
    await safeStep(() async {
      if (await _isAppLockedNow()) return;
      if (_deferredSharedPayloads.isNotEmpty) {
        _didHandleStartupExternalLaunch = true;
        final queued = List<AutoBillSharedPayload>.of(_deferredSharedPayloads);
        _deferredSharedPayloads.clear();
        for (final payload in queued) {
          await _handleSharedPayload(payload);
        }
      }
      if (await _isAppLockedNow()) return;
      final autoBridge = ref.read(autoBillBridgeProvider);
      final shared = await autoBridge.consumePendingSharedPayloads();
      if (_disposed || !mounted) return;
      if (shared.isNotEmpty) {
        _didHandleStartupExternalLaunch = true;
      }
      for (final payload in shared) {
        await _handleSharedPayload(payload);
      }
    });
    await safeStep(() async {
      if (await _isAppLockedNow()) return;
      if (_deferredPromptActions.isNotEmpty) {
        final queued = List<AutoBillPromptActionEvent>.of(
          _deferredPromptActions,
        );
        _deferredPromptActions.clear();
        var navigatedAny = false;
        var hasAppLaunchingAction = false;
        for (final act in queued) {
          if (act.action != AutoBillPromptActionKind.ignoreDraft) {
            hasAppLaunchingAction = true;
          }
          if (await _handlePromptAction(act)) {
            navigatedAny = true;
          }
        }
        if (isInitialStartup && hasAppLaunchingAction && !navigatedAny) {
          _dismissAutoOpenedStartupEditorIfNeeded();
        }
      }
      if (await _isAppLockedNow()) return;
      final service = await ref.read(autoBillServiceProvider.future);
      if (_disposed || !mounted || await _isAppLockedNow()) return;
      final actionResults = await service
          .consumeAndExecutePendingPromptActions();
      if (_disposed || !mounted) return;
      final hasAppLaunchingResult = actionResults.any(
        (r) => r.action != AutoBillPromptActionKind.ignoreDraft,
      );
      if (hasAppLaunchingResult) {
        _didHandleStartupExternalLaunch = true;
      }
      var navigatedResult = false;
      for (final r in actionResults) {
        if (r.targetRoute != null) {
          _handleLaunchRoute(r.targetRoute);
          navigatedResult = true;
        } else if (!r.succeeded && r.draftId != null) {
          _handleLaunchRoute(
            Uri(
              path: autoBillHubRoute,
              queryParameters: {'draftId': '${r.draftId}'},
            ).toString(),
          );
          navigatedResult = true;
        }
      }
      if (isInitialStartup && hasAppLaunchingResult && !navigatedResult) {
        _dismissAutoOpenedStartupEditorIfNeeded();
      }
      final pendingFastTrack = _inFlightFastTrackIngest;
      if (pendingFastTrack != null) {
        try {
          await pendingFastTrack;
        } catch (_) {}
        if (_disposed || !mounted) return;
      }
      if (_deferredCapturedEvents.isNotEmpty) {
        final queued = List<CapturedPaymentEvent>.of(_deferredCapturedEvents);
        _deferredCapturedEvents.clear();
        final prioritized = <CapturedPaymentEvent>[];
        final remaining = <CapturedPaymentEvent>[];
        final consumedDeferredCids = <String>{};
        for (final ev in queued) {
          final cid = ev.captureId?.trim();
          if (cid != null &&
              cid.isNotEmpty &&
              _suppressedNotificationCaptureIds.contains(cid)) {
            prioritized.add(ev);
            consumedDeferredCids.add(cid);
          } else {
            remaining.add(ev);
          }
        }
        for (final ev in <CapturedPaymentEvent>[...prioritized, ...remaining]) {
          await _handleCapturedEvent(ev, retainSuppressedCaptureId: true);
        }
        _suppressedNotificationCaptureIds.removeAll(consumedDeferredCids);
      }
      if (await _isAppLockedNow()) return;
      final suppressedIds = _suppressedNotificationCaptureIds.isEmpty
          ? null
          : Set<String>.of(_suppressedNotificationCaptureIds);
      void consumeMatchedSuppressed(Set<String> consumedIds) {
        for (final cid in consumedIds) {
          if (!_deferredCapturedEvents.any((e) => e.captureId?.trim() == cid)) {
            _suppressedNotificationCaptureIds.remove(cid);
          }
        }
      }

      if (_isBackgroundedLifecycle) {
        final backupSvc = await ref.read(tallyBackupServiceProvider.future);
        if (_disposed || !mounted) return;
        await backupSvc.runInBackgroundCaptureScope(
          () => service.ingestCapturedEvents(
            forceDraftOnly: true,
            suppressNotificationCaptureIds: suppressedIds,
            onSuppressedCapturesConsumed: consumeMatchedSuppressed,
          ),
        );
      } else if (suppressedIds != null) {
        final backupSvc = await ref.read(tallyBackupServiceProvider.future);
        if (_disposed || !mounted) return;
        await service.ingestCapturedEvents(
          suppressNotificationCaptureIds: suppressedIds,
          draftOnlyWriteScope: backupSvc.runInBackgroundCaptureScope,
          onSuppressedCapturesConsumed: consumeMatchedSuppressed,
        );
      } else {
        await service.ingestCapturedEvents();
      }
      if (_disposed || !mounted) return;
      ref.read(pendingAutoBillDraftOpenProvider.notifier).bumpIfPending();
      final notif = await service.getNotificationListenerStatus();
      final a11y = await service.getAccessibilityStatus();
      if (_disposed || !mounted) return;
      if (notif.supported || a11y.supported) {
        await service.syncNativeConfig();
      }
      if (_disposed || !mounted) return;
      ref
        ..invalidate(accessibilityStatusProvider)
        ..invalidate(notificationListenerStatusProvider)
        ..invalidate(overlayPermissionStatusProvider);
    });
  }

  void _scheduleStartupQuickRecordEvaluation() {
    if (_disposed || !mounted || _didEvaluateStartupQuickRecord) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed || !mounted || _didEvaluateStartupQuickRecord) return;
      unawaited(_evaluateStartupQuickRecordIfNeeded());
    });
  }

  /// Drains pure-UI external launch routes, pure-UI custom-scheme deep links,
  /// and shared payloads (widget/card shortcuts, reminder route taps, system
  /// shares) on cold start without executing DB-mutating deep links or prompt
  /// actions before Cloud Sync / FX (`A-10`, `F-03`).
  Future<bool> _consumePendingUiExternalLaunchTargets() async {
    var handledExternal = false;
    Future<void> safeStep(Future<void> Function() action) async {
      if (_disposed || !mounted) return;
      try {
        await action();
      } catch (_) {}
    }

    await safeStep(() async {
      if (await _isAppLockedNow()) return;
      if (_deferredLaunchRoutes.isNotEmpty) {
        final queued = List<String>.of(_deferredLaunchRoutes)
            .map(sanitizeExternalLaunchRoute)
            .whereType<String>()
            .toList(growable: false);
        _deferredLaunchRoutes.clear();
        if (queued.isNotEmpty) {
          handledExternal = true;
          _didHandleStartupExternalLaunch = true;
          for (final route in queued) {
            _handleLaunchRoute(route);
          }
        }
      }
      final scheduler = ref.read(reminderSchedulerProvider);
      final pending = sanitizeExternalLaunchRoute(
        await scheduler.consumePendingLaunchRoute(),
      );
      if (_disposed || !mounted || pending == null) return;
      if (await _isAppLockedNow()) {
        if (_deferredLaunchRoutes.length < _maxDeferredExternalItems) {
          _deferredLaunchRoutes.add(pending);
        }
        return;
      }
      handledExternal = true;
      _didHandleStartupExternalLaunch = true;
      _handleLaunchRoute(pending);
    });
    await safeStep(() async {
      if (await _isAppLockedNow()) return;
      final autoBridge = ref.read(autoBillBridgeProvider);
      final peekedUri = await autoBridge.peekPendingDeepLink();
      if (_disposed ||
          !mounted ||
          peekedUri == null ||
          peekedUri.trim().isEmpty) {
        return;
      }
      handledExternal = true;
      _didHandleStartupExternalLaunch = true;
      final pureUiRoute = tryResolvePureUiUrlSchemeRoute(peekedUri);
      if (pureUiRoute == null) {
        // Leave DB/FX-dependent URIs untouched inside AutoBillBridge until Step ③!
        return;
      }
      if (await _isAppLockedNow()) return;
      final consumedUri = await autoBridge.consumePendingDeepLink();
      if (_disposed ||
          !mounted ||
          consumedUri == null ||
          consumedUri.trim().isEmpty) {
        return;
      }
      if (await _isAppLockedNow()) {
        if (_deferredDeepLinks.length < _maxDeferredExternalItems) {
          _deferredDeepLinks.add(consumedUri);
        }
        return;
      }
      final consumedRoute = tryResolvePureUiUrlSchemeRoute(consumedUri);
      if (consumedRoute != null) {
        _handleLaunchRoute(consumedRoute);
      } else if (_deferredDeepLinks.length < _maxDeferredExternalItems) {
        _deferredDeepLinks.add(consumedUri);
      }
    });
    await safeStep(() async {
      if (await _isAppLockedNow()) return;
      if (_deferredSharedPayloads.isNotEmpty) {
        handledExternal = true;
        _didHandleStartupExternalLaunch = true;
        final queued = List<AutoBillSharedPayload>.of(_deferredSharedPayloads);
        _deferredSharedPayloads.clear();
        for (final payload in queued) {
          await _handleSharedPayload(payload);
        }
      }
      if (await _isAppLockedNow()) return;
      final autoBridge = ref.read(autoBillBridgeProvider);
      final shared = await autoBridge.consumePendingSharedPayloads();
      if (_disposed || !mounted || shared.isEmpty) return;
      if (await _isAppLockedNow()) {
        for (final payload in shared) {
          if (_deferredSharedPayloads.length < _maxDeferredExternalItems) {
            _deferredSharedPayloads.add(payload);
          }
        }
        return;
      }
      handledExternal = true;
      _didHandleStartupExternalLaunch = true;
      for (final payload in shared) {
        await _handleSharedPayload(payload);
      }
    });
    return handledExternal;
  }

  Future<void> _evaluateStartupQuickRecordIfNeeded() async {
    if (_disposed || !mounted) return;
    if (_didEvaluateStartupQuickRecord || _startupQuickRecordEvaluating) {
      return;
    }
    final settingsAsync = ref.read(appSettingsProvider);
    final lockConfigAsync = ref.read(appLockConfigProvider);
    final lockSession = ref.read(appLockSessionProvider);
    if (!settingsAsync.hasValue || settingsAsync.hasError) return;
    if (!lockConfigAsync.hasValue || lockConfigAsync.hasError) return;
    if (!lockSession.initializedColdStart) return;
    if (lockConfigAsync.value!.isConfigured && lockSession.isLocked) return;

    _startupQuickRecordEvaluating = true;
    try {
      if (await _isAppLockedNow()) return;
      if (_disposed || !mounted || _didEvaluateStartupQuickRecord) return;

      final handledExternal = await _consumePendingUiExternalLaunchTargets();
      if (_disposed || !mounted || _didEvaluateStartupQuickRecord) return;
      if (await _isAppLockedNow()) return;

      final settings =
          ref.read(appSettingsProvider).value ?? settingsAsync.value!;
      _didEvaluateStartupQuickRecord = true;
      if (!settings.launchToQuickRecord) {
        return;
      }
      if (handledExternal || _didHandleStartupExternalLaunch) return;

      final currentUri = _currentTopRouteUri;
      final isAtRootHome =
          currentUri.path == '/' && currentUri.queryParameters.isEmpty;
      if (!isAtRootHome || _popupObserver.hasActivePopup) return;

      final defaultType = settings.defaultRecordType;
      final targetRoute = defaultType == RecordType.expense
          ? '/record/new'
          : '/record/new?type=$defaultType';
      _autoOpenedStartupRecordEditor = true;
      _userInteractedWithAutoOpenedEditor = false;
      final pushFuture = router.push<Object?>(targetRoute);
      unawaited(
        pushFuture.whenComplete(() {
          _autoOpenedStartupRecordEditor = false;
          _userInteractedWithAutoOpenedEditor = false;
        }),
      );
    } finally {
      _startupQuickRecordEvaluating = false;
    }
  }

  Future<void> _onAppLockUnlocked() async {
    if (_disposed || !mounted) return;
    Future<void> safeStep(Future<void> Function() action) async {
      if (_disposed || !mounted) return;
      try {
        await action();
      } catch (_) {}
    }

    if (_initialCloudAndFxSyncPending || _cloudAndFxStepInProgress) {
      final seqBefore = ref.read(pendingAutoBillDraftOpenProvider).seq;
      await _consumePendingUiExternalLaunchTargets();
      if (!_disposed && mounted && !(await _isAppLockedNow())) {
        final pendingAfter = ref.read(pendingAutoBillDraftOpenProvider);
        if ((pendingAfter.captureId != null || pendingAfter.draftId != null) &&
            pendingAfter.seq == seqBefore) {
          unawaited(
            _fastTrackNotificationCaptureIngest(
              captureId: pendingAfter.captureId,
            ),
          );
        }
      }
      if (!_initialCloudAndFxSyncPending &&
          !_cloudAndFxStepInProgress &&
          !(await _isAppLockedNow())) {
        await _consumeUnlockedExternalInputs(safeStep);
      }
    } else {
      final pendingOpen = ref.read(pendingAutoBillDraftOpenProvider);
      if ((pendingOpen.captureId != null || pendingOpen.draftId != null) &&
          !(await _isAppLockedNow())) {
        unawaited(
          _fastTrackNotificationCaptureIngest(captureId: pendingOpen.captureId),
        );
      }
      await _consumeUnlockedExternalInputs(safeStep);
    }
    await _evaluateStartupQuickRecordIfNeeded();
    if (!(await _isAppLockedNow())) {
      await _refreshWidgetSnapshotBestEffort();
    }
  }

  Future<void> _runLifecycleSync({required bool isInitial}) async {
    if (_disposed || !mounted) return;
    if (_syncRunning) {
      _pendingResync = true;
      return;
    }
    _syncRunning = true;
    var passInitial = isInitial;
    try {
      Future<void> safeStep(Future<void> Function() action) async {
        if (_disposed || !mounted) return;
        try {
          await action();
        } catch (_) {
          // Background catch-up errors must never disrupt foreground UI.
        }
      }

      do {
        _pendingResync = false;

        // Bind / self-heal local MCP listener and refresh LAN IPs immediately
        // without waiting behind slow remote cloud/FX network timeouts!
        await safeStep(() async {
          final service = await ref.read(mcpServerServiceProvider.future);
          if (_disposed || !mounted) return;
          _mcpServerService = service;
          if (passInitial) {
            await service.syncWithStoredConfig();
          } else {
            await service.ensureAliveAndRefreshNetwork();
          }
        });

        try {
          _cloudAndFxStepInProgress = true;
          // ① Startup / Resume Cloud Sync & 24h silent cloud backup (`docs/modules/cloud-sync-and-s3.md` R5, R7, `P1-09`):
          // Runs FIRST (and awaits any in-flight sync settlement) so fresh installs
          // pull remote cleanly before external ingestion or local due catch-ups!
          await safeStep(() async {
            final scheduler = await _ensureBackupSyncScheduler();
            if (_disposed || !mounted || scheduler == null) return;
            await scheduler.onAppResumedOrFocused(
              isInitialStartup: passInitial,
            );
          });

          // ② Online FX Auto-Sync with 4s lifecycle timeout guard (`Blind Spot 1`):
          // Refreshes stale (>24h) exchange rates BEFORE external ingestion and
          // cross-currency periodic/savings/deposit catch-ups without blocking them,
          // and bounds network fetch BEFORE DB write so `silentMaintenanceDepth`
          // never leaks on timeout and late responses never mutate DB unguarded!
          await safeStep(() async {
            const stepTimeout = Duration(seconds: 4);
            final service = await ref
                .read(currencyServiceProvider.future)
                .timeout(stepTimeout);
            if (_disposed || !mounted) return;
            final settings = await service.getOnlineRateSettings().timeout(
              stepTimeout,
            );
            if (_disposed ||
                !mounted ||
                !settings.shouldAutoSync(nowMs: service.db.nowMs())) {
              return;
            }
            final provider = await ref
                .read(exchangeRateProviderInstanceProvider.future)
                .timeout(stepTimeout);
            final backupSvc = await ref
                .read(tallyBackupServiceProvider.future)
                .timeout(stepTimeout);
            if (_disposed || !mounted) return;
            final synced = await backupSvc.runInSilentMaintenanceScope(
              () => service.runAutoSyncIfNeeded(
                provider: _TimeBoundedExchangeRateProvider(
                  provider,
                  stepTimeout,
                ),
              ),
            );
            if (_disposed || !mounted || synced == null) return;
            ref.invalidate(onlineRateSettingsProvider);
            if (synced.updatedCount > 0) {
              ref.invalidate(currenciesProvider);
            }
          });

          // ③ External Deep-Link / Share / Notification Capture (`P1-09` + App Lock Gate):
          // Blocked while App Lock is locked so external URIs cannot silently write
          // records or jump routes without PIN/biometric unlock!
          _cloudAndFxStepInProgress = false;
          _initialCloudAndFxSyncPending = false;
          if (!await _isAppLockedNow()) {
            await _consumeUnlockedExternalInputs(
              safeStep,
              isInitialStartup: passInitial,
            );
          }

          // ④ Periodic / Installment / Auto-Savings / Fixed-Deposit Due Catch-ups:
          await safeStep(() async {
            final service = await ref.read(periodicServiceProvider.future);
            if (_disposed || !mounted) return;
            final result = await service.runCatchUp(force: passInitial);
            if (_disposed || !mounted || result.generatedCount <= 0) return;
            final settings =
                ref.read(appSettingsProvider).value ??
                await (await ref.read(
                  appSettingsServiceProvider.future,
                )).getSettings();
            if (_disposed || !mounted) return;
            if (settings.showPeriodicCatchUpBanner) {
              ref
                  .read(periodicCatchUpNoticeProvider.notifier)
                  .recordAutoCatchUp(result.generatedCount);
            }
          });
          await safeStep(() async {
            final service = await ref.read(installmentServiceProvider.future);
            if (_disposed || !mounted) return;
            await service.runCatchUp();
          });
          await safeStep(() async {
            final service = await ref.read(savingsServiceProvider.future);
            if (_disposed || !mounted) return;
            await service.runAutoSave();
          });
          await safeStep(() async {
            final service = await ref.read(fixedDepositServiceProvider.future);
            if (_disposed || !mounted) return;
            await service.settleDueDeposits();
          });
        } finally {
          _cloudAndFxStepInProgress = false;
          if (passInitial) {
            _initialCloudAndFxSyncPending = false;
            if (!_disposed && mounted) {
              ref
                  .read(initialStartupSyncPendingProvider.notifier)
                  .setPending(false);
            }
          }
        }

        // ⑤ System Reminder Re-sync:
        await safeStep(() async {
          _reminderResyncDebounceTimer?.cancel();
          _reminderResyncDebounceTimer = null;
          final service = await ref.read(reminderServiceProvider.future);
          if (_disposed || !mounted) return;
          await service.resyncAll();
        });

        // ⑥ Platform Widget Snapshot Sync:
        await safeStep(() async {
          final service = await ref.read(widgetSnapshotServiceProvider.future);
          if (_disposed || !mounted) return;
          // `service.syncToPlatform()` gates on `AppLock` and records a
          // deferred compensation flag when locked (`P1-08`).
          await service.syncToPlatform();
        });
        await safeStep(() async {
          final service = await ref.read(mcpServerServiceProvider.future);
          if (_disposed || !mounted) return;
          _mcpServerService = service;
          if (passInitial) {
            await service.syncWithStoredConfig();
          } else {
            await service.ensureAliveAndRefreshNetwork();
          }
        });

        passInitial = false;
      } while (_pendingResync && !_disposed && mounted);
    } finally {
      _syncRunning = false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _lifecycleListener?.dispose();
    _lifecycleListener = null;
    final mcpService = _mcpServerService;
    _mcpServerService = null;
    unawaited(mcpService?.stop());
    unawaited(_backoffStateSub?.cancel());
    _backoffStateSub = null;
    _reminderResyncDebounceTimer?.cancel();
    _reminderResyncDebounceTimer = null;
    unawaited(_reminderTableUpdatesSub?.cancel());
    _reminderTableUpdatesSub = null;
    unawaited(_dbReplacedSub?.cancel());
    _dbReplacedSub = null;
    _subscribedDb = null;
    final scheduler = _backupSyncScheduler;
    _backupSyncScheduler = null;
    _schedulerService = null;
    unawaited(scheduler?.dispose());
    unawaited(_launchRouteSub?.cancel());
    _launchRouteSub = null;
    unawaited(_deepLinkSub?.cancel());
    _deepLinkSub = null;
    unawaited(_capturedEventSub?.cancel());
    _capturedEventSub = null;
    unawaited(_sharedPayloadSub?.cancel());
    _sharedPayloadSub = null;
    unawaited(_promptActionSub?.cancel());
    _promptActionSub = null;
    try {
      final autoBridge = ref.read(autoBillBridgeProvider);
      if (autoBridge is LiveGatedAutoBillBridge) {
        autoBridge.setLiveDeliveryGate(null);
        autoBridge.setLiveCallDeliveryGate(null);
        if (identical(
          autoBridge.liveCapturedEventHandler,
          _registeredLiveHandler,
        )) {
          autoBridge.setLiveCapturedEventHandler(null);
        }
      }
    } catch (_) {}
    router.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final currentDb = ref.read(databaseProvider).value;
    if (currentDb != null) {
      _attachDatabaseReplaceListenerIfNeeded(currentDb);
    }
    ref.listen<AsyncValue<AppDatabase>>(databaseProvider, (prev, next) {
      next.whenData(_attachDatabaseReplaceListenerIfNeeded);
    });
    ref.listen<AsyncValue<AppSettings>>(appSettingsProvider, (prev, next) {
      if (!_didEvaluateStartupQuickRecord && next.hasValue) {
        _scheduleStartupQuickRecordEvaluation();
      }
      if (prev?.value?.hideAssetMoney != next.value?.hideAssetMoney &&
          next.hasValue) {
        unawaited(_refreshWidgetSnapshotBestEffort());
      }
    });
    ref.listen<AsyncValue<AppLockConfig>>(appLockConfigProvider, (prev, next) {
      if (!_didEvaluateStartupQuickRecord && next.hasValue) {
        _scheduleStartupQuickRecordEvaluation();
      }
    });
    ref.listen<AppLockSessionState>(appLockSessionProvider, (prev, next) {
      if ((prev?.isLocked ?? false) && !next.isLocked) {
        unawaited(_onAppLockUnlocked());
      } else if (!_didEvaluateStartupQuickRecord &&
          next.initializedColdStart &&
          !next.isLocked) {
        _scheduleStartupQuickRecordEvaluation();
      }
    });
    final settings =
        ref.watch(appSettingsProvider).value ?? AppSettings.defaults;
    final desktopOverride = ref.watch(desktopModeOverrideProvider);
    final seedColor = Color(settings.themeSeedArgb32);
    final themeMode = switch (settings.themeMode) {
      AppThemeModePreference.system => ThemeMode.system,
      AppThemeModePreference.light => ThemeMode.light,
      AppThemeModePreference.dark => ThemeMode.dark,
    };

    final lightScheme = ColorScheme.fromSeed(
      seedColor: seedColor,
      brightness: Brightness.light,
    );
    final darkScheme = ColorScheme.fromSeed(
      seedColor: seedColor,
      brightness: Brightness.dark,
    );

    return MaterialApp.router(
      debugShowCheckedModeBanner: false,
      onGenerateTitle: (context) => brandName(Localizations.localeOf(context)),
      scrollBehavior: _appScrollBehavior,
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const [Locale('zh'), Locale('en')],
      localeResolutionCallback: (locale, supportedLocales) =>
          locale?.languageCode.toLowerCase() == 'zh'
          ? const Locale('zh')
          : const Locale('en'),
      themeMode: themeMode,
      theme: ThemeData(
        colorScheme: lightScheme,
        appBarTheme: tallyAppBarTheme(lightScheme),
        inputDecorationTheme: tallyInputDecorationTheme(
          lightScheme,
          isDesktop: false,
        ),
        chipTheme: tallyChipTheme(lightScheme, isDesktop: false),
        segmentedButtonTheme: tallySegmentedButtonTheme(
          lightScheme,
          isDesktop: false,
        ),
        cardTheme: tallyCardTheme(lightScheme),
        filledButtonTheme: tallyPrimaryButtonTheme(
          lightScheme,
          isDesktop: false,
        ),
        outlinedButtonTheme: tallySoftOutlinedButtonTheme(
          lightScheme,
          isDesktop: false,
        ),
        textButtonTheme: tallyTextButtonTheme(lightScheme),
        floatingActionButtonTheme: tallyFabTheme(lightScheme),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: darkScheme,
        appBarTheme: tallyAppBarTheme(darkScheme),
        inputDecorationTheme: tallyInputDecorationTheme(
          darkScheme,
          isDesktop: false,
        ),
        chipTheme: tallyChipTheme(darkScheme, isDesktop: false),
        segmentedButtonTheme: tallySegmentedButtonTheme(
          darkScheme,
          isDesktop: false,
        ),
        cardTheme: tallyCardTheme(darkScheme),
        filledButtonTheme: tallyPrimaryButtonTheme(
          darkScheme,
          isDesktop: false,
        ),
        outlinedButtonTheme: tallySoftOutlinedButtonTheme(
          darkScheme,
          isDesktop: false,
        ),
        textButtonTheme: tallyTextButtonTheme(darkScheme),
        floatingActionButtonTheme: tallyFabTheme(darkScheme),
        useMaterial3: true,
      ),
      builder: (context, child) {
        final baseTheme = Theme.of(context);
        final isDesktop =
            desktopOverride ?? isDesktopTargetPlatform(baseTheme.platform);
        final scoped = DesktopAdaptiveScope(
          isDesktop: isDesktop,
          child: Builder(
            builder: (context) {
              Widget content = child ?? const SizedBox.shrink();
              if (!DesktopAdaptive.useAdaptiveWorkspace(context) &&
                  MediaQuery.sizeOf(context).width > 960) {
                content = ColoredBox(
                  key: const Key('desktop_widescreen_shell'),
                  color: baseTheme.colorScheme.surfaceContainerLowest,
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                      key: const Key('desktop_widescreen_frame'),
                      constraints: const BoxConstraints(maxWidth: 960),
                      child: ClipRect(child: content),
                    ),
                  ),
                );
              }
              return AppLockGate(
                key: _appLockGateKey,
                child: Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: (_) {
                    if (!ref.read(appLockSessionProvider).isLocked &&
                        _autoOpenedStartupRecordEditor &&
                        _currentTopRouteUri.path == '/record/new') {
                      _userInteractedWithAutoOpenedEditor = true;
                    }
                  },
                  child: DesktopGlobalShortcuts(
                    router: router,
                    popupObserver: _popupObserver,
                    child: content,
                  ),
                ),
              );
            },
          ),
        );
        final rootScoped = TallyRootAutoBillLifecycleScope(child: scoped);
        return Theme(
          data: isDesktop ? _buildDesktopTheme(baseTheme) : baseTheme,
          child: rootScoped,
        );
      },
      routerConfig: router,
    );
  }
}

final class _TimeBoundedExchangeRateProvider implements ExchangeRateProvider {
  const _TimeBoundedExchangeRateProvider(this._inner, this._timeout);

  final ExchangeRateProvider _inner;
  final Duration _timeout;

  @override
  Capability get capability => _inner.capability;

  @override
  Future<FetchedExchangeRates> fetchRatesRelativeToBase({
    String baseCode = 'CNY',
  }) => _inner.fetchRatesRelativeToBase(baseCode: baseCode).timeout(_timeout);
}
