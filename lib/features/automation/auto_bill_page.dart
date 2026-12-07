import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart' show GoRouter, ImperativeRouteMatch;

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/automation/auto_bill_service.dart'
    show RecentAutoConfirmedBill;
import '../../data/automation/ocr_service.dart';
import '../../data/db/database.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/auto_map_rules.dart';
import '../../domain/rules/currency_rates.dart' show baseCurrency;
import '../../domain/rules/ocr_bill_rules.dart';
import '../../domain/rules/smart_bill_nlp_rules.dart';
import '../../domain/rules/url_scheme_rules.dart' show parseUrlMoney;
import '../../platform/auto_bill_bridge.dart';
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../receipt/receipt_diy_providers.dart';
import '../security/app_lock_providers.dart'
    show AppLockSessionState, appLockSessionProvider;
import 'automation_providers.dart';
import 'ocr_ai_settings_page.dart';
import 'smart_quick_sheet.dart';

export 'ocr_ai_settings_page.dart' show showAutomationAdaptiveSheetOrDialog;

final _allRecordCategoriesProvider = StreamProvider<List<RecordCategory>>((
  ref,
) async* {
  final db = await ref.watch(databaseProvider.future);
  yield* db.select(db.recordCategories).watch();
});

String _currencySymbolForDraftCode(String? code) => switch (code) {
  'USD' => r'$',
  'EUR' => '€',
  'GBP' => '£',
  'HKD' => r'HK$',
  'JPY' => 'JP¥',
  null || '' || 'CNY' => '¥',
  _ => '$code ',
};

/// Unified Smart-Bill, OCR & Auto-Bookkeeping 3-Tab Hub (`F-020`, `F-021`):
/// - Tab 0 (`智能识账`): pluggable OCR/AI status header + colloquial/SMS/image
///   recognition (`SmartQuickContent`)
/// - Tab 1 (`自动记账` / `待确认账单`): adaptive 3-OS capture status & guide card, Android
///   prompt style / familiar-merchant gate settings, and pending bill inbox
/// - Tab 2 (`映射规则`): keyword mapping rule CRUD (`auto_map`) with per-rule
///   `allowAutoConfirm`
class AutoBillPage extends ConsumerStatefulWidget {
  const AutoBillPage({
    super.key,
    this.initialDraftId,
    this.initialCaptureId,
    this.initialTab,
  });

  /// Optional draft ID passed from an `edit_draft` notification action.
  final int? initialDraftId;

  /// Optional cold-capture ID passed from a native notification tap (`?captureId=...`).
  final String? initialCaptureId;

  /// Optional initial tab selector (`'smart' | 'drafts' | 'rules' | '0' | '1' | '2'`).
  final String? initialTab;

  @override
  ConsumerState<AutoBillPage> createState() => _AutoBillPageState();
}

class _AutoBillPageState extends ConsumerState<AutoBillPage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final CommandIds _commandIds = CommandIds();
  int _nonce = 0;

  late final TabController _tabController;
  ProviderSubscription<AsyncValue<List<AutoBillDraft>>>? _firstDraftSnapshotSub;
  ProviderSubscription<AppLockSessionState>? _appLockSub;
  StreamSubscription<CapturedPaymentEvent>? _liveSub;
  LiveGatedAutoBillBridge? _standaloneGatedBridge;
  Future<bool> Function(CapturedPaymentEvent event)? _standaloneLiveHandler;
  int _standaloneBackgroundEpoch = 0;
  final List<CapturedPaymentEvent> _deferredLiveEvents =
      <CapturedPaymentEvent>[];

  bool _openedInitialDraft = false;
  int _lastHandledOpenSeq = 0;
  bool _openingTargetDraftDialog = false;
  String? _asyncLookupKeyInFlight;
  String? _lastMissLookupKey;
  BuildContext? _openConfirmPanelContext;
  int? _openConfirmPanelDraftId;
  int _confirmPanelEpoch = 0;
  bool _userChangedTab = false;
  bool _resolvedInitialAutoTab = false;

  static int? _parseExplicitTab(String? raw) {
    final normalized = raw?.trim().toLowerCase();
    return switch (normalized) {
      'smart' || '0' => 0,
      'drafts' || 'draft' || '1' => 1,
      'rules' || 'rule' || '2' => 2,
      _ => null,
    };
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    final explicitTab = _parseExplicitTab(widget.initialTab);
    final draftsNow = ref.read(autoBillDraftsProvider);
    final pendingOpen = ref.read(pendingAutoBillDraftOpenProvider);
    final hasInitialCapture =
        widget.initialCaptureId != null &&
        widget.initialCaptureId!.trim().isNotEmpty;
    final hasPendingOpen =
        pendingOpen.draftId != null || pendingOpen.captureId != null;
    final int initialIndex;
    if (widget.initialDraftId != null || hasInitialCapture || hasPendingOpen) {
      initialIndex = 1;
      _resolvedInitialAutoTab = true;
    } else if (explicitTab != null) {
      initialIndex = explicitTab;
      _resolvedInitialAutoTab = true;
    } else if (ref.read(autoBillDraftCountProvider) > 0) {
      initialIndex = 1;
      _resolvedInitialAutoTab = true;
    } else {
      initialIndex = 0;
      if (draftsNow.hasValue) {
        _resolvedInitialAutoTab = true;
      }
    }

    _tabController = TabController(
      length: 3,
      initialIndex: initialIndex,
      vsync: this,
    );

    if (!_resolvedInitialAutoTab) {
      _firstDraftSnapshotSub = ref
          .listenManual<AsyncValue<List<AutoBillDraft>>>(
            autoBillDraftsProvider,
            (_, next) {
              if (_resolvedInitialAutoTab || !next.hasValue) return;
              _resolvedInitialAutoTab = true;
              final firstDrafts = next.value!;
              if (!_userChangedTab &&
                  widget.initialTab == null &&
                  widget.initialDraftId == null &&
                  (widget.initialCaptureId?.trim().isEmpty ?? true) &&
                  firstDrafts.isNotEmpty &&
                  _tabController.index != 1 &&
                  mounted) {
                _tabController.animateTo(
                  1,
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                );
              }
            },
          );
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (TallyRootAutoBillLifecycleScope.isManaged(context)) {
        _invalidatePermissionProviders();
        return;
      }
      _appLockSub = ref.listenManual<AppLockSessionState>(
        appLockSessionProvider,
        (prev, next) {
          if ((prev?.isLocked ?? false) && !next.isLocked && mounted) {
            unawaited(_flushDeferredLiveEventsAndPull());
          }
        },
      );
      unawaited(_pullCapturedEvents());
      _subscribeLiveEvents();
    });
  }

  @override
  void didUpdateWidget(covariant AutoBillPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextCid = widget.initialCaptureId?.trim();
    final oldCid = oldWidget.initialCaptureId?.trim();
    if ((widget.initialDraftId != null &&
            widget.initialDraftId != oldWidget.initialDraftId) ||
        (nextCid != null && nextCid.isNotEmpty && nextCid != oldCid)) {
      _openedInitialDraft = false;
      _lastMissLookupKey = null;
      if (_tabController.index != 1) {
        _tabController.animateTo(1);
      }
      return;
    }
    if (widget.initialTab != oldWidget.initialTab) {
      final explicit = _parseExplicitTab(widget.initialTab);
      if (explicit != null && _tabController.index != explicit) {
        _tabController.animateTo(explicit);
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _standaloneBackgroundEpoch++;
      _standaloneGatedBridge?.notifyHostBackgrounded();
    }
    if (state == AppLifecycleState.resumed) {
      if (mounted && TallyRootAutoBillLifecycleScope.isManaged(context)) {
        _invalidatePermissionProviders();
        return;
      }
      unawaited(_pullCapturedEvents());
    }
  }

  void _invalidatePermissionProviders() {
    if (!mounted) return;
    ref
      ..invalidate(accessibilityStatusProvider)
      ..invalidate(notificationListenerStatusProvider)
      ..invalidate(overlayPermissionStatusProvider);
  }

  void _subscribeLiveEvents() {
    final bridge = ref.read(autoBillBridgeProvider);
    if (bridge is LiveGatedAutoBillBridge) {
      _standaloneGatedBridge = bridge;
      Future<bool> handler(CapturedPaymentEvent event) async {
        if (!mounted) return false;
        final startEpoch = _standaloneBackgroundEpoch;
        final sw = Stopwatch()..start();
        final lifecycle = WidgetsBinding.instance.lifecycleState;
        if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
          return false;
        }
        final isLocked = await ref
            .read(appLockSessionProvider.notifier)
            .evaluateEffectiveLockedAsync();
        if (!mounted ||
            isLocked ||
            _standaloneBackgroundEpoch != startEpoch ||
            sw.elapsedMilliseconds >= 1000) {
          return false;
        }
        try {
          final service = await ref.read(autoBillServiceProvider.future);
          if (!mounted ||
              _standaloneBackgroundEpoch != startEpoch ||
              sw.elapsedMilliseconds >= 1000) {
            return false;
          }
          final nowLifecycle = WidgetsBinding.instance.lifecycleState;
          if (nowLifecycle != null &&
              nowLifecycle != AppLifecycleState.resumed) {
            return false;
          }
          await service.ingestCapturedEvent(event, index: _nonce++);
          return true;
        } catch (_) {
          return false;
        }
      }

      _standaloneLiveHandler = handler;
      bridge.setLiveCapturedEventHandler(handler);
    }
    _liveSub = bridge.onCapturedEvent.listen((event) async {
      if (!mounted) return;
      try {
        final startedInBackground =
            WidgetsBinding.instance.lifecycleState != null &&
            WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed;
        final isLocked = await ref
            .read(appLockSessionProvider.notifier)
            .evaluateEffectiveLockedAsync();
        if (!mounted) return;
        if (isLocked) {
          if (_deferredLiveEvents.length < 64) {
            _deferredLiveEvents.add(event);
          }
          return;
        }
        final service = await ref.read(autoBillServiceProvider.future);
        if (!mounted) return;
        final lifecycleNow = WidgetsBinding.instance.lifecycleState;
        final forceDraftOnly =
            startedInBackground ||
            (lifecycleNow != null && lifecycleNow != AppLifecycleState.resumed);
        await service.ingestCapturedEvent(
          event,
          index: _nonce++,
          forceDraftOnly: forceDraftOnly,
        );
      } catch (_) {
        // Non-payment capture noise is safely ignored.
      }
    });
  }

  Future<void> _flushDeferredLiveEventsAndPull() async {
    if (!mounted) return;
    final isLocked = await ref
        .read(appLockSessionProvider.notifier)
        .evaluateEffectiveLockedAsync();
    if (isLocked || !mounted) return;
    if (_deferredLiveEvents.isNotEmpty) {
      final queued = List<CapturedPaymentEvent>.of(_deferredLiveEvents);
      _deferredLiveEvents.clear();
      try {
        final service = await ref.read(autoBillServiceProvider.future);
        for (final event in queued) {
          if (!mounted) return;
          final lifecycleNow = WidgetsBinding.instance.lifecycleState;
          final forceDraftOnly =
              lifecycleNow != null && lifecycleNow != AppLifecycleState.resumed;
          await service.ingestCapturedEvent(
            event,
            index: _nonce++,
            forceDraftOnly: forceDraftOnly,
          );
        }
      } catch (_) {
        // Non-blocking replay of deferred standalone capture events.
      }
    }
    await _pullCapturedEvents();
  }

  Future<void> _pullCapturedEvents() async {
    try {
      final isLocked = await ref
          .read(appLockSessionProvider.notifier)
          .evaluateEffectiveLockedAsync();
      if (isLocked) return;
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      final isBackground =
          lifecycle != null && lifecycle != AppLifecycleState.resumed;
      final service = await ref.read(autoBillServiceProvider.future);
      await service.consumeAndExecutePendingPromptActions();
      final pendingOpen = ref.read(pendingAutoBillDraftOpenProvider);
      final suppressed = <String>{
        if (widget.initialCaptureId != null &&
            widget.initialCaptureId!.trim().isNotEmpty)
          widget.initialCaptureId!.trim(),
        if (pendingOpen.captureId != null &&
            pendingOpen.captureId!.trim().isNotEmpty)
          pendingOpen.captureId!.trim(),
      };
      await service.ingestCapturedEvents(
        forceDraftOnly: isBackground,
        suppressNotificationCaptureIds: suppressed.isEmpty ? null : suppressed,
      );
      if (mounted) {
        ref.read(pendingAutoBillDraftOpenProvider.notifier).bumpIfPending();
      }
      await service.syncNativeConfig();
    } catch (_) {
      // Non-blocking: permission providers must still refresh in finally.
    } finally {
      _invalidatePermissionProviders();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _firstDraftSnapshotSub?.close();
    _appLockSub?.close();
    final gated = _standaloneGatedBridge;
    if (gated != null &&
        identical(gated.liveCapturedEventHandler, _standaloneLiveHandler)) {
      gated.setLiveCapturedEventHandler(null);
    }
    _standaloneGatedBridge = null;
    _standaloneLiveHandler = null;
    unawaited(_liveSub?.cancel());
    _tabController.dispose();
    super.dispose();
  }

  Future<void> _openOcrSettings(
    OcrEndpointConfig currentOcr,
    AiBillParserConfig currentAi,
  ) async {
    await pushDesktopModalOrMaterialRoute<bool>(
      context,
      maxWidth: 560,
      maxHeight: 720,
      child: OcrAiSettingsPage(initialOcr: currentOcr, initialAi: currentAi),
    );
  }

  Future<void> _openSystemAccessibilitySettings() async {
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      final opened = await service.openAccessibilitySettings();
      if (!mounted) return;
      if (!opened) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('当前平台不支持打开系统无障碍设置')));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _openSystemNotificationSettings() async {
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      final opened = await service.openNotificationListenerSettings();
      if (!mounted) return;
      if (!opened) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('当前平台不支持打开系统通知使用权设置')));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _openSystemOverlaySettings() async {
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      final opened = await service.openOverlaySettings();
      if (!mounted) return;
      ref.invalidate(overlayPermissionStatusProvider);
      if (!opened) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('当前平台不支持打开系统悬浮窗设置')));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _saveSettings(AutoBillSettings next) async {
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      await service.saveSettings(
        commandId: _commandIds.forPayload([
          'save-auto-settings',
          _nonce++,
          next.encode(),
        ]),
        settings: next,
      );
      if (mounted && next.promptMode == AutoBillPromptMode.overlay) {
        ref.invalidate(overlayPermissionStatusProvider);
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _showIosShortcutsGuideDialog() async {
    await showAutomationAdaptiveSheetOrDialog<void>(
      context,
      panelKey: const Key('auto_bill_ios_guide_dialog'),
      builder: (_) => const _IosShortcutsGuidePanel(),
    );
  }

  Future<void> _openStrategySettingsSheet({
    required bool showAndroidPromptSettings,
  }) async {
    await showAutomationAdaptiveSheetOrDialog<void>(
      context,
      panelKey: const Key('auto_bill_strategy_sheet'),
      builder: (_) => _AutoBillStrategySettingsSheet(
        showAndroidPromptSettings: showAndroidPromptSettings,
        onOpenNotificationSettings: _openSystemNotificationSettings,
        onOpenAccessibilitySettings: _openSystemAccessibilitySettings,
        onOpenOverlaySettings: _openSystemOverlaySettings,
        onOpenCustomRegexSheet: _openCustomRegexSheet,
        onSaveSettings: _saveSettings,
      ),
    );
  }

  Future<void> _openCustomRegexSheet() async {
    await showAutomationAdaptiveSheetOrDialog<void>(
      context,
      panelKey: const Key('custom_regex_rules_sheet'),
      builder: (_) => const _CustomRegexRulesPanel(),
    );
  }

  Future<void> _quickConfirmDraft(AutoBillDraft draft) async {
    if (draft.id == null) return;
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      final commandId = _commandIds.forPayload([
        'quick-confirm',
        draft.id,
        _nonce++,
      ]);
      await service.confirmDraft(commandId: commandId, draftId: draft.id!);
      final widgetService = await ref.read(
        widgetSnapshotServiceProvider.future,
      );
      await widgetService.syncToPlatform();
      ref.invalidate(widgetSnapshotProvider);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('账单已确认入账')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _confirmAllDrafts(List<AutoBillDraft> drafts) async {
    final ids = [
      for (final d in drafts)
        if (d.id != null) d.id!,
    ];
    if (ids.isEmpty) return;
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      final created = await service.confirmDraftsBatch(
        commandId: _commandIds.forPayload([
          'confirm-all-drafts',
          ids,
          _nonce++,
        ]),
        draftIds: ids,
      );
      final widgetService = await ref.read(
        widgetSnapshotServiceProvider.future,
      );
      await widgetService.syncToPlatform();
      ref.invalidate(widgetSnapshotProvider);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已批量确认入账 ${created.length} 笔账单')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  void _dismissStackedImperativeRoutesAboveHost() {
    if (!mounted) return;
    _confirmPanelEpoch++;
    _openConfirmPanelDraftId = null;
    _openConfirmPanelContext = null;
    final hostRoute = ModalRoute.of(context);
    final localNav = Navigator.maybeOf(context);
    if (localNav != null && hostRoute != null) {
      localNav.popUntil(
        (route) =>
            identical(route, hostRoute) ||
            route.isFirst ||
            (route.settings is Page<dynamic> && !identical(route, hostRoute)),
      );
    }
    final rootNav = Navigator.maybeOf(context, rootNavigator: true);
    if (rootNav != null && !identical(rootNav, localNav)) {
      rootNav.popUntil(
        (route) =>
            identical(route, hostRoute) ||
            route.isFirst ||
            route.settings is Page<dynamic>,
      );
    }
  }

  Future<void> _openEditConfirmDialog(
    AutoBillDraft draft,
    List<RecordCategory> categories,
    List<Asset> assets,
  ) async {
    if (draft.id == null) return;
    if (_openConfirmPanelDraftId == draft.id &&
        _openConfirmPanelContext != null &&
        _openConfirmPanelContext!.mounted) {
      return;
    }
    if (_openConfirmPanelContext != null && _openConfirmPanelContext!.mounted) {
      _dismissStackedImperativeRoutesAboveHost();
    }
    final panelEpoch = ++_confirmPanelEpoch;
    _openConfirmPanelDraftId = draft.id;
    bool? confirmed;
    try {
      confirmed = await showAutomationAdaptiveSheetOrDialog<bool>(
        context,
        panelKey: const Key('auto_bill_confirm_draft_dialog'),
        builder: (panelCtx) {
          if (_confirmPanelEpoch == panelEpoch) {
            _openConfirmPanelContext = panelCtx;
          }
          return _ConfirmDraftPanel(
            draft: draft,
            categories: categories,
            assets: assets,
          );
        },
      );
    } finally {
      if (_confirmPanelEpoch == panelEpoch) {
        _openConfirmPanelDraftId = null;
        _openConfirmPanelContext = null;
      }
    }
    if (confirmed == true && mounted) {
      final widgetService = await ref.read(
        widgetSnapshotServiceProvider.future,
      );
      await widgetService.syncToPlatform();
      ref.invalidate(widgetSnapshotProvider);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('账单已确认入账')));
    }
  }

  AutoBillDraft? _findMatchingDraftSync(
    List<AutoBillDraft> drafts, {
    int? draftId,
    String? captureId,
  }) {
    if (draftId != null && draftId > 0) {
      final byId = drafts.where((d) => d.id == draftId).firstOrNull;
      if (byId != null) return byId;
    }
    final cleanCid = captureId?.trim();
    if (cleanCid != null && cleanCid.isNotEmpty) {
      for (final d in drafts) {
        if (d.captureId == cleanCid) return d;
        final rawCids = d.raw['cids'];
        if (rawCids is List &&
            rawCids.any((c) => c is String && c.trim() == cleanCid)) {
          return d;
        }
      }
    }
    return null;
  }

  bool _isForegroundActiveAutoBillHost(
    BuildContext context, {
    bool allowImperativeModalCover = false,
  }) {
    var insideOffstage = false;
    context.visitAncestorElements((element) {
      final w = element.widget;
      if (w is Offstage && w.offstage) {
        insideOffstage = true;
        return false;
      }
      return true;
    });
    if (insideOffstage) return false;
    if (!TickerMode.valuesOf(context).enabled && !allowImperativeModalCover) {
      return false;
    }

    final router = GoRouter.maybeOf(context);
    if (router != null) {
      final config = router.routerDelegate.currentConfiguration;
      if (config.isNotEmpty) {
        final top = config.last;
        final topUri = top is ImperativeRouteMatch
            ? top.matches.uri
            : config.uri;
        if (topUri.path == '/workspace') {
          final target = topUri.queryParameters['target']?.trim() ?? '';
          final parsedTarget = target.isEmpty ? null : Uri.tryParse(target);
          if (parsedTarget != null &&
              parsedTarget.path != '/automation/auto-bill') {
            return false;
          }
        } else if (topUri.path != '/automation/auto-bill') {
          return false;
        }
      }
    }

    final hasOwnOpenConfirmPanel = _openConfirmPanelContext?.mounted ?? false;
    if (ModalRoute.of(context)?.isCurrent == false &&
        !hasOwnOpenConfirmPanel &&
        !allowImperativeModalCover) {
      return false;
    }

    final localNav = Navigator.maybeOf(context);
    final rootNav = Navigator.maybeOf(context, rootNavigator: true);
    if (localNav != null && rootNav != null && !identical(localNav, rootNav)) {
      final config = router?.routerDelegate.currentConfiguration;
      if (config != null &&
          config.isNotEmpty &&
          config.last is ImperativeRouteMatch) {
        return false;
      }
    }
    return true;
  }

  void _consumeAndScheduleOpenTargetDraft({
    required AutoBillDraft target,
    required List<RecordCategory> categories,
    required List<Asset> fundingAssets,
    required bool fromProvider,
    required int providerSeq,
    required bool alsoSatisfiesWidgetProps,
  }) {
    _openingTargetDraftDialog = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        if (!mounted ||
            !_isForegroundActiveAutoBillHost(
              context,
              allowImperativeModalCover: fromProvider,
            )) {
          return;
        }
        if (fromProvider) {
          _dismissStackedImperativeRoutesAboveHost();
          if (!mounted || ModalRoute.of(context)?.isCurrent == false) {
            return;
          }
          _lastHandledOpenSeq = providerSeq;
          ref
              .read(pendingAutoBillDraftOpenProvider.notifier)
              .consume(seq: providerSeq);
        }
        if (!fromProvider || alsoSatisfiesWidgetProps) {
          _openedInitialDraft = true;
        }
        if (_tabController.index != 1) {
          _tabController.animateTo(1);
        }
        _openingTargetDraftDialog = false;
        await _openEditConfirmDialog(target, categories, fundingAssets);
      } finally {
        _openingTargetDraftDialog = false;
      }
    });
  }

  Future<void> _resolveCaptureDraftAsyncAndOpen({
    required String lookupKey,
    required String captureId,
    required bool fromProvider,
    required int providerSeq,
    required bool alsoSatisfiesWidgetProps,
  }) async {
    _asyncLookupKeyInFlight = lookupKey;
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      final resolvedId = await service.resolveDraftIdForCaptureId(captureId);
      if (!mounted) return;
      if (resolvedId == null) {
        _lastMissLookupKey = lookupKey;
        return;
      }
      final drafts = ref.read(autoBillDraftsProvider).value;
      final target = drafts?.where((d) => d.id == resolvedId).firstOrNull;
      if (target == null) {
        _lastMissLookupKey = lookupKey;
        return;
      }
      final bookId = ref.read(currentBookIdProvider).value ?? 1;
      final cats = ref.read(categoriesProvider(bookId)).value;
      final allAssets = ref.read(assetsProvider).value;
      if (cats == null || allAssets == null) return;
      final links = ref.read(assetBooksProvider).value ?? const <AssetBook>[];
      final boundBooks = <int, Set<int>>{};
      for (final l in links) {
        boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
      }
      final funding = allAssets
          .where(
            (a) =>
                a.type != AssetType.debt &&
                a.status == AssetStatus.active &&
                (boundBooks[a.id] == null ||
                    boundBooks[a.id]!.contains(bookId)),
          )
          .toList(growable: false);
      if (_openingTargetDraftDialog ||
          !_isForegroundActiveAutoBillHost(
            context,
            allowImperativeModalCover: fromProvider,
          )) {
        return;
      }
      _consumeAndScheduleOpenTargetDraft(
        target: target,
        categories: cats,
        fundingAssets: funding,
        fromProvider: fromProvider,
        providerSeq: providerSeq,
        alsoSatisfiesWidgetProps: alsoSatisfiesWidgetProps,
      );
    } catch (_) {
      _lastMissLookupKey = lookupKey;
    } finally {
      if (_asyncLookupKeyInFlight == lookupKey) {
        _asyncLookupKeyInFlight = null;
      }
    }
  }

  Future<void> _deleteDraft(AutoBillDraft draft) async {
    if (draft.id == null) return;
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      await service.deleteDraft(
        commandId: _commandIds.forPayload(['del-draft', draft.id, _nonce++]),
        draftId: draft.id!,
      );
      final widgetService = await ref.read(
        widgetSnapshotServiceProvider.future,
      );
      await widgetService.syncToPlatform();
      ref.invalidate(widgetSnapshotProvider);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _clearAllDrafts() async {
    final ok = await confirm(
      context,
      title: '清空待确认账单',
      message: '确定清空全部待确认账单吗？已配置的映射规则不会受影响。',
      ok: '清空',
    );
    if (!ok || !mounted) return;
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      await service.clearDrafts(
        commandId: _commandIds.forPayload(['clear-drafts', _nonce++]),
      );
      final widgetService = await ref.read(
        widgetSnapshotServiceProvider.future,
      );
      await widgetService.syncToPlatform();
      ref.invalidate(widgetSnapshotProvider);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _openRuleDialog({
    AutoMapRule? existing,
    required List<RecordCategory> categories,
    required List<Asset> assets,
    required int currentBookId,
  }) async {
    await showAutomationAdaptiveSheetOrDialog<bool>(
      context,
      panelKey: const Key('auto_bill_rule_dialog'),
      builder: (_) => _RuleEditorPanel(
        existing: existing,
        categories: categories,
        assets: assets,
        currentBookId: currentBookId,
      ),
    );
  }

  Future<void> _undoAutoConfirmedBill(RecentAutoConfirmedBill item) async {
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      await service.undoAutoConfirmedRecord(
        commandId: _commandIds.forPayload([
          'undo-auto-bill',
          item.recordId,
          _nonce++,
        ]),
        recordId: item.recordId,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已撤销入账并移回待确认账单')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _deleteRule(AutoMapRule rule) async {
    final ok = await confirm(
      context,
      title: '删除映射规则',
      message: '确定删除关键词“${rule.key}”的自动映射规则吗？',
      ok: '删除',
    );
    if (!ok || !mounted) return;
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      await service.deleteRule(
        commandId: _commandIds.forPayload(['del-rule', rule.id, _nonce++]),
        id: rule.id,
      );
      unawaited(service.syncNativeConfig());
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  void _syncNativePickListsBestEffort() {
    ref.read(autoBillServiceProvider.future).then((s) {
      unawaited(s.syncNativeConfig());
    }, onError: (_) {});
  }

  @override
  Widget build(BuildContext context) {
    final statusAsync = ref.watch(accessibilityStatusProvider);
    final notifStatusAsync = ref.watch(notificationListenerStatusProvider);
    final overlayStatusAsync = ref.watch(overlayPermissionStatusProvider);
    final settings =
        ref.watch(autoBillSettingsProvider).value ?? const AutoBillSettings();
    final draftsAsync = ref.watch(autoBillDraftsProvider);
    final recentAutoAsync = ref.watch(recentAutoConfirmedBillsProvider);
    final rulesAsync = ref.watch(autoMapRulesProvider);
    final ocrProvider =
        ref.watch(ocrProviderInstanceProvider).value ??
        const UnconfiguredOcrProvider();
    final ocrConfig =
        ref.watch(ocrConfigProvider).value ?? const OcrEndpointConfig();
    final aiConfig =
        ref.watch(aiBillParserConfigProvider).value ??
        const AiBillParserConfig();
    final bookId = ref.watch(currentBookIdProvider).value ?? 1;
    final books = ref.watch(booksProvider).value ?? const <AccountBook>[];
    final categoriesAsync = ref.watch(categoriesProvider(bookId));
    final categories = categoriesAsync.value ?? const <RecordCategory>[];
    final allCategories =
        ref.watch(_allRecordCategoriesProvider).value ?? categories;
    final assetsAsync = ref.watch(assetsProvider);
    final assets = assetsAsync.value ?? const <Asset>[];
    final customRegexCount =
        ref.watch(customRegexRulesProvider).value?.length ?? 0;
    final pendingOpen = ref.watch(pendingAutoBillDraftOpenProvider);
    final isAppLocked = ref.watch(
      appLockSessionProvider.select((s) => s.isLocked),
    );

    ref.listen<AsyncValue<List<RecordCategory>>>(categoriesProvider(bookId), (
      prev,
      next,
    ) {
      if (prev?.hasValue == true && next.hasValue) {
        _syncNativePickListsBestEffort();
      }
    });
    ref.listen<AsyncValue<List<Asset>>>(assetsProvider, (prev, next) {
      if (prev?.hasValue == true && next.hasValue) {
        _syncNativePickListsBestEffort();
      }
    });

    final links = ref.watch(assetBooksProvider).value ?? const <AssetBook>[];
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    final fundingAssets = assets
        .where(
          (a) =>
              a.type != AssetType.debt &&
              a.status == AssetStatus.active &&
              (boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId)),
        )
        .toList(growable: false);

    final hasProviderOpenReq =
        pendingOpen.seq > _lastHandledOpenSeq &&
        (pendingOpen.draftId != null || pendingOpen.captureId != null);
    final widgetCid = widget.initialCaptureId?.trim();
    final hasWidgetOpenReq =
        !_openedInitialDraft &&
        (widget.initialDraftId != null ||
            (widgetCid != null && widgetCid.isNotEmpty));

    final isForegroundHost = _isForegroundActiveAutoBillHost(
      context,
      allowImperativeModalCover: hasProviderOpenReq,
    );
    if (isForegroundHost &&
        (hasProviderOpenReq || hasWidgetOpenReq) &&
        _tabController.index != 1) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            _isForegroundActiveAutoBillHost(
              context,
              allowImperativeModalCover: hasProviderOpenReq,
            ) &&
            _tabController.index != 1) {
          _tabController.animateTo(1);
        }
      });
    }

    if (isForegroundHost &&
        !_openingTargetDraftDialog &&
        !isAppLocked &&
        (hasProviderOpenReq || hasWidgetOpenReq) &&
        draftsAsync.hasValue &&
        categoriesAsync.hasValue &&
        assetsAsync.hasValue) {
      final drafts = draftsAsync.value!;
      final reqDraftId = hasProviderOpenReq
          ? pendingOpen.draftId
          : widget.initialDraftId;
      final reqCaptureId = hasProviderOpenReq
          ? pendingOpen.captureId
          : (widgetCid != null && widgetCid.isNotEmpty ? widgetCid : null);
      final alsoMatchesWidget =
          hasProviderOpenReq &&
          ((reqDraftId != null && reqDraftId == widget.initialDraftId) ||
              (reqCaptureId != null && reqCaptureId == widgetCid));

      final syncTarget = _findMatchingDraftSync(
        drafts,
        draftId: reqDraftId,
        captureId: reqCaptureId,
      );
      if (syncTarget != null) {
        _consumeAndScheduleOpenTargetDraft(
          target: syncTarget,
          categories: categories,
          fundingAssets: fundingAssets,
          fromProvider: hasProviderOpenReq,
          providerSeq: pendingOpen.seq,
          alsoSatisfiesWidgetProps: alsoMatchesWidget,
        );
      } else if (reqCaptureId != null && drafts.isNotEmpty) {
        final draftsSig = [
          for (final d in drafts)
            '${d.id}:${d.captureId ?? ''}:${d.raw['cids'] is List ? (d.raw['cids'] as List).join(',') : ''}',
        ].join(';');
        final recentCapturesSig =
            ref.watch(autoBillRecentCapturesSigProvider).value ?? 0;
        final lookupKey =
            '${hasProviderOpenReq ? pendingOpen.seq : 0}|$reqCaptureId|'
            '${recentAutoAsync.value?.length ?? 0}|$recentCapturesSig|$draftsSig';
        if (_asyncLookupKeyInFlight != lookupKey &&
            _lastMissLookupKey != lookupKey) {
          unawaited(
            _resolveCaptureDraftAsyncAndOpen(
              lookupKey: lookupKey,
              captureId: reqCaptureId,
              fromProvider: hasProviderOpenReq,
              providerSeq: pendingOpen.seq,
              alsoSatisfiesWidgetProps: alsoMatchesWidget,
            ),
          );
        }
      }
    }

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);
    final bridgeReason = ref.watch(autoBillBridgeProvider).capability.reason;
    final isOhos =
        DesktopAdaptive.isOhos(context) || bridgeReason.contains('HarmonyOS');
    final platform = Theme.of(context).platform;
    final accStatus =
        statusAsync.value ?? const AccessibilityBridgeStatus.unsupported();
    final notifStatus =
        notifStatusAsync.value ?? const AutoBillPermissionStatus.unsupported();
    final overlayStatus =
        overlayStatusAsync.value ??
        const AutoBillPermissionStatus.unsupported();

    final isIosMobile =
        !isDesktop &&
        !isOhos &&
        platform == TargetPlatform.iOS &&
        !accStatus.supported &&
        !notifStatus.supported;
    final isAndroidCaptureCapable =
        !isDesktop &&
        !isOhos &&
        !isIosMobile &&
        (accStatus.supported ||
            notifStatus.supported ||
            platform == TargetPlatform.android);
    final accessibilitySupported = !isDesktop && accStatus.supported;

    final showOverlayWarning =
        isAndroidCaptureCapable &&
        settings.promptMode == AutoBillPromptMode.overlay &&
        !overlayStatus.enabled;

    void openStrategySheet() {
      unawaited(
        _openStrategySettingsSheet(
          showAndroidPromptSettings: isAndroidCaptureCapable,
        ),
      );
    }

    Widget buildTopPlatformHeader() {
      if (isDesktop) {
        return _DesktopAutoBillBanner(
          onGoSmartTab: () {
            _userChangedTab = true;
            _tabController.animateTo(0);
          },
          onOpenStrategySheet: openStrategySheet,
        );
      }
      if (isIosMobile) {
        return _IosAutoBillCard(
          statusLabel: accStatus.statusLabel,
          onOpenGuide: _showIosShortcutsGuideDialog,
          onOpenStrategySheet: openStrategySheet,
        );
      }
      if (isOhos) {
        return _OhosAutoBillCard(
          statusLabel: accStatus.statusLabel,
          onOpenStrategySheet: openStrategySheet,
        );
      }
      return _AndroidAutoBillStatusCard(
        accessibilityStatus: accStatus,
        notificationStatus: notifStatus,
        showOverlayWarning: showOverlayWarning,
        onOpenStrategySheet: openStrategySheet,
        onOpenOverlaySettings: _openSystemOverlaySettings,
      );
    }

    final int pendingCount =
        draftsAsync.value?.length ?? ref.watch(autoBillDraftCountProvider);
    final tabBar = TabBar(
      controller: _tabController,
      onTap: (_) {
        _userChangedTab = true;
      },
      tabs: [
        const Tab(
          key: Key('auto_bill_tab_smart'),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('智能识账', maxLines: 1, softWrap: false),
          ),
        ),
        Tab(
          key: const Key('auto_bill_tab_drafts'),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              pendingCount > 0 ? '自动记账 ($pendingCount)' : '自动记账',
              maxLines: 1,
              softWrap: false,
            ),
          ),
        ),
        const Tab(
          key: Key('auto_bill_tab_rules'),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('映射规则', maxLines: 1, softWrap: false),
          ),
        ),
      ],
    );

    final tabView = NotificationListener<ScrollStartNotification>(
      onNotification: (notification) {
        if (notification.dragDetails != null) {
          _userChangedTab = true;
        }
        return false;
      },
      child: TabBarView(
        controller: _tabController,
        children: [
          SmartQuickContent(
            prefillMode: false,
            header: OcrProviderStatusCard(
              provider: ocrProvider,
              config: ocrConfig,
              aiConfig: aiConfig,
              onConfigure: () =>
                  unawaited(_openOcrSettings(ocrConfig, aiConfig)),
            ),
          ),
          _DraftsTabView(
            platformHeader: buildTopPlatformHeader(),
            draftsAsync: draftsAsync,
            recentAutoConfirmed:
                recentAutoAsync.value ?? const <RecentAutoConfirmedBill>[],
            accessibilitySupported: accessibilitySupported,
            categories: allCategories,
            assets: assets,
            onConfirmAll: _confirmAllDrafts,
            onClearAll: _clearAllDrafts,
            onQuickConfirm: _quickConfirmDraft,
            onEditConfirm: (d) =>
                _openEditConfirmDialog(d, categories, fundingAssets),
            onDelete: _deleteDraft,
            onUndoAutoConfirmed: _undoAutoConfirmedBill,
          ),
          _RulesTabView(
            rulesAsync: rulesAsync,
            customRegexCount: customRegexCount,
            categories: allCategories,
            assets: assets,
            books: books,
            currentBookId: bookId,
            onAddRule: () => _openRuleDialog(
              categories: categories,
              assets: fundingAssets,
              currentBookId: bookId,
            ),
            onOpenCustomRegex: _openCustomRegexSheet,
            onEditRule: (rule) => _openRuleDialog(
              existing: rule,
              categories: categories,
              assets: fundingAssets,
              currentBookId: bookId,
            ),
            onDeleteRule: _deleteRule,
          ),
        ],
      ),
    );

    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        key: const Key('auto_bill_page'),
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text('智能记账'),
          ),
          actions: buildModalAppBarActions(
            context,
            isModal: isPopupModal,
            actions: [
              IconButton(
                key: const Key('auto_bill_refresh_status_button'),
                tooltip: '刷新状态与待确认账单',
                onPressed: _pullCapturedEvents,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          bottom: isDesktop
              ? PreferredSize(
                  preferredSize: tabBar.preferredSize,
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 820),
                      child: tabBar,
                    ),
                  ),
                )
              : tabBar,
        ),
        body: isDesktop
            ? Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 820),
                  child: tabView,
                ),
              )
            : tabView,
      ),
    );
  }
}

class _DesktopAutoBillBanner extends StatelessWidget {
  const _DesktopAutoBillBanner({
    required this.onGoSmartTab,
    required this.onOpenStrategySheet,
  });

  final VoidCallback onGoSmartTab;
  final VoidCallback onOpenStrategySheet;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return _TonalCard(
      key: const Key('auto_bill_desktop_banner'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            Icon(Icons.auto_awesome_outlined, size: 20, color: scheme.primary),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '可在「智能识账」口语输入、粘贴短信或识图解析，也可在此核对待确认账单。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(width: 10),
            TallySoftButton(
              key: const Key('auto_bill_open_strategy_sheet_button'),
              compact: true,
              onPressed: onOpenStrategySheet,
              child: const FittedBox(
                fit: BoxFit.scaleDown,
                child: Text('策略设置', maxLines: 1, softWrap: false),
              ),
            ),
            const SizedBox(width: 8),
            TallySoftButton.icon(
              key: const Key('auto_bill_desktop_paste_button'),
              compact: true,
              onPressed: onGoSmartTab,
              icon: const Icon(Icons.auto_awesome_outlined, size: 17),
              label: const FittedBox(
                fit: BoxFit.scaleDown,
                child: Text('去智能识账', maxLines: 1, softWrap: false),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

(Color, Color) _badgeColorsForLabel(ThemeData theme, String label) =>
    switch (label) {
      accessibilityEnabledLabel => (
        theme.colorScheme.primaryContainer,
        theme.colorScheme.onPrimaryContainer,
      ),
      accessibilityDisabledLabel => (
        theme.colorScheme.tertiaryContainer,
        theme.colorScheme.onTertiaryContainer,
      ),
      _ => (
        theme.colorScheme.surfaceContainerHighest,
        theme.colorScheme.onSurfaceVariant,
      ),
    };

class _OverlayPermissionWarningStrip extends StatelessWidget {
  const _OverlayPermissionWarningStrip({
    required this.containerKey,
    required this.buttonKey,
    required this.onOpenOverlaySettings,
  });

  final Key containerKey;
  final Key buttonKey;
  final VoidCallback onOpenOverlaySettings;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      key: containerKey,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(Icons.info_outline, size: 16, color: scheme.onTertiaryContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '尚未开启悬浮窗权限，当前自动回退为顶部通知',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onTertiaryContainer,
              ),
            ),
          ),
          const SizedBox(width: 8),
          TallySoftButton(
            key: buttonKey,
            compact: true,
            onPressed: onOpenOverlaySettings,
            child: const FittedBox(
              fit: BoxFit.scaleDown,
              child: Text('授权悬浮窗', maxLines: 1, softWrap: false),
            ),
          ),
        ],
      ),
    );
  }
}

class _AndroidAutoBillStatusCard extends StatelessWidget {
  const _AndroidAutoBillStatusCard({
    required this.accessibilityStatus,
    required this.notificationStatus,
    required this.showOverlayWarning,
    required this.onOpenStrategySheet,
    required this.onOpenOverlaySettings,
  });

  final AccessibilityBridgeStatus accessibilityStatus;
  final AutoBillPermissionStatus notificationStatus;
  final bool showOverlayWarning;
  final VoidCallback onOpenStrategySheet;
  final VoidCallback onOpenOverlaySettings;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (accBg, accFg) = _badgeColorsForLabel(
      theme,
      accessibilityStatus.statusLabel,
    );
    final (notifBg, notifFg) = _badgeColorsForLabel(
      theme,
      notificationStatus.statusLabel,
    );

    return _TonalCard(
      key: const Key('auto_bill_status_card'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 10,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '通知监听',
                            style: theme.textTheme.labelMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Container(
                            key: const Key('auto_bill_notif_status_badge'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: notifBg,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              notificationStatus.statusLabel,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: notifFg,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '无障碍',
                            style: theme.textTheme.labelMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Container(
                            key: const Key('auto_bill_status_badge'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: accBg,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              accessibilityStatus.statusLabel,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: accFg,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                TallySoftButton(
                  key: const Key('auto_bill_open_strategy_sheet_button'),
                  compact: true,
                  onPressed: onOpenStrategySheet,
                  child: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('策略与权限', maxLines: 1, softWrap: false),
                  ),
                ),
              ],
            ),
            if (showOverlayWarning) ...[
              const SizedBox(height: 8),
              _OverlayPermissionWarningStrip(
                containerKey: const Key('auto_bill_overlay_warning'),
                buttonKey: const Key('auto_bill_open_overlay_settings_button'),
                onOpenOverlaySettings: onOpenOverlaySettings,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _IosAutoBillCard extends StatelessWidget {
  const _IosAutoBillCard({
    required this.statusLabel,
    required this.onOpenGuide,
    required this.onOpenStrategySheet,
  });

  final String statusLabel;
  final VoidCallback onOpenGuide;
  final VoidCallback onOpenStrategySheet;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return _TonalCard(
      key: const Key('auto_bill_ios_shortcuts_card'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            Icon(Icons.bolt_rounded, size: 20, color: scheme.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    'iOS 快捷指令',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Container(
                    key: const Key('auto_bill_status_badge'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      statusLabel,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TallySoftButton(
                  key: const Key('auto_bill_ios_guide_button'),
                  compact: true,
                  onPressed: onOpenGuide,
                  child: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('绑定向导', maxLines: 1, softWrap: false),
                  ),
                ),
                const SizedBox(width: 6),
                TallySoftButton(
                  key: const Key('auto_bill_open_strategy_sheet_button'),
                  compact: true,
                  onPressed: onOpenStrategySheet,
                  child: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('策略设置', maxLines: 1, softWrap: false),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _IosShortcutsGuidePanel extends StatelessWidget {
  const _IosShortcutsGuidePanel();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AutomationAdaptivePanel(
      title: 'iOS 快捷指令 3 步绑定向导',
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '1. 选择触发方式',
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            '打开系统「设置 → 辅助功能 → 触控 → 轻点背面（轻点两下）」，或在苹果「快捷指令 → 自动化」中新建「操作按钮 / 收到银行短信自动运行」。',
          ),
          const SizedBox(height: 12),
          Text(
            '2. 搜索“帐屿”内置动作',
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 4),
          const Text('在快捷指令动作库搜索“帐屿”，可配合「截屏 → 提取图中文字」将结果传入帐屿动作。'),
          const SizedBox(height: 12),
          Text(
            '3. 选择核对或静默入箱',
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            '• 「智能识别账单（打开核对）」：直接拉起帐屿预填面板核对确认；\n'
            '• 「静默暂存账单」：后台直接写入待确认账单（满足熟店规则可自动入账）。',
          ),
        ],
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('我知道了'),
        ),
      ],
    );
  }
}

class _OhosAutoBillCard extends StatelessWidget {
  const _OhosAutoBillCard({
    required this.statusLabel,
    required this.onOpenStrategySheet,
  });

  final String statusLabel;
  final VoidCallback onOpenStrategySheet;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return _TonalCard(
      key: const Key('auto_bill_status_card'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                const Icon(Icons.accessibility_new, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '后台屏幕抓取',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Container(
                        key: const Key('auto_bill_status_badge'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          statusLabel,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                TallySoftButton(
                  key: const Key('auto_bill_open_strategy_sheet_button'),
                  compact: true,
                  onPressed: onOpenStrategySheet,
                  child: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('策略设置', maxLines: 1, softWrap: false),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              key: const Key('auto_bill_ohos_guide_strip'),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: scheme.secondaryContainer.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                'HarmonyOS 快捷识账指引：指关节截屏 → 左下角分享给帐屿一步离线识账 · 长按桌面图标快捷菜单或添加桌面万能卡片。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSecondaryContainer,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AutoBillStrategySettingsSheet extends ConsumerStatefulWidget {
  const _AutoBillStrategySettingsSheet({
    required this.showAndroidPromptSettings,
    required this.onOpenNotificationSettings,
    required this.onOpenAccessibilitySettings,
    required this.onOpenOverlaySettings,
    required this.onOpenCustomRegexSheet,
    required this.onSaveSettings,
  });

  final bool showAndroidPromptSettings;
  final VoidCallback onOpenNotificationSettings;
  final VoidCallback onOpenAccessibilitySettings;
  final VoidCallback onOpenOverlaySettings;
  final VoidCallback onOpenCustomRegexSheet;
  final ValueChanged<AutoBillSettings> onSaveSettings;

  @override
  ConsumerState<_AutoBillStrategySettingsSheet> createState() =>
      _AutoBillStrategySettingsSheetState();
}

class _AutoBillStrategySettingsSheetState
    extends ConsumerState<_AutoBillStrategySettingsSheet> {
  final TextEditingController _excludeKeywordController =
      TextEditingController();
  final Set<String> _expandedAppCategoryIds = <String>{};

  @override
  void dispose() {
    _excludeKeywordController.dispose();
    super.dispose();
  }

  List<String> _orderedMonitoredPackages(Set<String> enabledSet) => [
    for (final cat in autoBillAppCategories)
      for (final pkg in cat.allPackages)
        if (enabledSet.contains(pkg)) pkg,
  ];

  void _toggleAppCategory(
    AutoBillSettings settings,
    AutoBillAppCategory category,
    bool enable,
  ) {
    final nextSet = settings.effectiveMonitoredPackages.toSet();
    if (enable) {
      nextSet.addAll(category.allPackages);
    } else {
      nextSet.removeAll(category.allPackages);
    }
    widget.onSaveSettings(
      settings.copyWith(monitoredPackages: _orderedMonitoredPackages(nextSet)),
    );
  }

  void _toggleAppOption(
    AutoBillSettings settings,
    AutoBillAppOption option,
    bool enable,
  ) {
    final nextSet = settings.effectiveMonitoredPackages.toSet();
    if (enable) {
      nextSet.addAll(option.packages);
    } else {
      nextSet.removeAll(option.packages);
    }
    widget.onSaveSettings(
      settings.copyWith(monitoredPackages: _orderedMonitoredPackages(nextSet)),
    );
  }

  void _resetMonitoredApps(AutoBillSettings settings) {
    widget.onSaveSettings(settings.copyWith(resetMonitoredPackages: true));
  }

  void _toggleCategoryExpanded(String categoryId) {
    setState(() {
      if (!_expandedAppCategoryIds.remove(categoryId)) {
        _expandedAppCategoryIds.add(categoryId);
      }
    });
  }

  void _addExcludedKeyword(AutoBillSettings settings) {
    final trimmed = _excludeKeywordController.text.trim();
    if (trimmed.isEmpty) return;
    final current = normalizeAutoBillExcludedKeywords(
      settings.excludedKeywords,
    );
    final alreadyExists = current.any(
      (k) => k.toLowerCase() == trimmed.toLowerCase(),
    );
    if (!alreadyExists && current.length >= maxAutoBillExcludedKeywordCount) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('排除关键词最多可添加 $maxAutoBillExcludedKeywordCount 个'),
        ),
      );
      return;
    }
    final next = normalizeAutoBillExcludedKeywords([...current, trimmed]);
    setState(_excludeKeywordController.clear);
    widget.onSaveSettings(settings.copyWith(excludedKeywords: next));
  }

  void _removeExcludedKeyword(AutoBillSettings settings, String target) {
    final next = [
      for (final kw in settings.excludedKeywords)
        if (kw.trim().toLowerCase() != target.trim().toLowerCase()) kw,
    ];
    widget.onSaveSettings(settings.copyWith(excludedKeywords: next));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final settings =
        ref.watch(autoBillSettingsProvider).value ?? const AutoBillSettings();
    final excludedKeywords = normalizeAutoBillExcludedKeywords(
      settings.excludedKeywords,
    );
    final notifStatus =
        ref.watch(notificationListenerStatusProvider).value ??
        const AutoBillPermissionStatus.unsupported();
    final accStatus =
        ref.watch(accessibilityStatusProvider).value ??
        const AccessibilityBridgeStatus.unsupported();
    final overlayStatus =
        ref.watch(overlayPermissionStatusProvider).value ??
        const AutoBillPermissionStatus.unsupported();
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final speechAvailable =
        ref.watch(speechInputAvailableProvider).value ?? false;
    final showVoiceSettings = !isDesktop || speechAvailable;
    final customRegexCount =
        ref.watch(customRegexRulesProvider).value?.length ?? 0;

    final (notifBg, notifFg) = _badgeColorsForLabel(
      theme,
      notifStatus.statusLabel,
    );
    final (accBg, accFg) = _badgeColorsForLabel(theme, accStatus.statusLabel);
    final showOverlayWarning =
        widget.showAndroidPromptSettings &&
        settings.promptMode == AutoBillPromptMode.overlay &&
        !overlayStatus.enabled;

    return AutomationAdaptivePanel(
      title: widget.showAndroidPromptSettings ? '策略与权限设置' : '自动记账策略设置',
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.showAndroidPromptSettings) ...[
            const _StrategySectionHeader(title: '采集权限与提醒'),
            _TonalCard(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 14, 14, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        const _StrategyIconBadge(
                          icon: Icons.notifications_active_outlined,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                '通知栏监听（推荐）',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: notifBg,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  notifStatus.statusLabel,
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: notifFg,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (notifStatus.supported) ...[
                          const SizedBox(width: 8),
                          TallySoftButton(
                            key: const Key(
                              'auto_bill_open_notif_settings_button',
                            ),
                            compact: true,
                            onPressed: widget.onOpenNotificationSettings,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                notifStatus.enabled ? '设置' : '去开启',
                                maxLines: 1,
                                softWrap: false,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        const _StrategyIconBadge(
                          icon: Icons.accessibility_new_rounded,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                '无障碍支付识别',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: accBg,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  accStatus.statusLabel,
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: accFg,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (accStatus.supported) ...[
                          const SizedBox(width: 8),
                          TallySoftButton(
                            key: const Key('auto_bill_open_settings_button'),
                            compact: true,
                            onPressed: widget.onOpenAccessibilitySettings,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                accStatus.enabled ? '设置' : '去开启',
                                maxLines: 1,
                                softWrap: false,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '双通道本机离线提取支付通知与结果页，15 秒内跨通道自动合并防重，零数据上传。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        const _StrategyIconBadge(icon: Icons.campaign_outlined),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            '捕获后即时提醒方式',
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<AutoBillPromptMode>(
                        key: const Key('auto_bill_prompt_mode_segment'),
                        showSelectedIcon: false,
                        segments: const [
                          ButtonSegment(
                            value: AutoBillPromptMode.notification,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text('顶部通知', maxLines: 1, softWrap: false),
                            ),
                          ),
                          ButtonSegment(
                            value: AutoBillPromptMode.overlay,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                '底部悬浮窗',
                                maxLines: 1,
                                softWrap: false,
                              ),
                            ),
                          ),
                          ButtonSegment(
                            value: AutoBillPromptMode.silent,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text('静默收集', maxLines: 1, softWrap: false),
                            ),
                          ),
                        ],
                        selected: {settings.promptMode},
                        onSelectionChanged: (s) => widget.onSaveSettings(
                          settings.copyWith(promptMode: s.first),
                        ),
                      ),
                    ),
                    if (showOverlayWarning) ...[
                      const SizedBox(height: 8),
                      _OverlayPermissionWarningStrip(
                        containerKey: const Key(
                          'auto_bill_sheet_overlay_warning',
                        ),
                        buttonKey: const Key(
                          'auto_bill_sheet_open_overlay_settings_button',
                        ),
                        onOpenOverlaySettings: widget.onOpenOverlaySettings,
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
          ],
          const _StrategySectionHeader(title: '过滤强度与监控范围'),
          _TonalCard(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      const _StrategyIconBadge(icon: Icons.tune_rounded),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          '识别过滤强度',
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<AutoBillCaptureStrictness>(
                      key: const Key('auto_bill_strictness_segment'),
                      showSelectedIcon: false,
                      segments: [
                        for (final mode in AutoBillCaptureStrictness.values)
                          ButtonSegment<AutoBillCaptureStrictness>(
                            value: mode,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                mode.label,
                                maxLines: 1,
                                softWrap: false,
                              ),
                            ),
                          ),
                      ],
                      selected: {settings.captureStrictness},
                      onSelectionChanged: (s) => widget.onSaveSettings(
                        settings.copyWith(captureStrictness: s.first),
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    settings.captureStrictness.impactDescription,
                    key: const Key('auto_bill_strictness_description'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 16),
                  _AutoBillMonitoredAppsSection(
                    settings: settings,
                    expandedCategoryIds: _expandedAppCategoryIds,
                    onToggleExpand: _toggleCategoryExpanded,
                    onToggleCategory: (category, enable) =>
                        _toggleAppCategory(settings, category, enable),
                    onToggleOption: (option, enable) =>
                        _toggleAppOption(settings, option, enable),
                    onResetDefault: () => _resetMonitoredApps(settings),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      const _StrategyIconBadge(
                        icon: Icons.filter_alt_off_outlined,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          '自定义排除关键词',
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: SizedBox(
                          height: 44,
                          child: TextField(
                            key: const Key('auto_bill_exclude_keyword_input'),
                            controller: _excludeKeywordController,
                            maxLines: 1,
                            maxLength: maxAutoBillExcludedKeywordLength,
                            textInputAction: TextInputAction.done,
                            onSubmitted: (_) => _addExcludedKeyword(settings),
                            buildCounter:
                                (
                                  _, {
                                  required currentLength,
                                  required isFocused,
                                  required maxLength,
                                }) => null,
                            decoration: const InputDecoration(
                              hintText: '输入排除词，如：收款分析、生意兴隆',
                              contentPadding: EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 11,
                              ),
                              isDense: true,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        height: 44,
                        child: TallySoftButton(
                          key: const Key(
                            'auto_bill_add_exclude_keyword_button',
                          ),
                          minimumSize: const Size(64, 44),
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          onPressed: () => _addExcludedKeyword(settings),
                          child: const FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text('添加', maxLines: 1, softWrap: false),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (excludedKeywords.isEmpty)
                    Text(
                      '包含任一排除词的通知会自动跳过，不进入待确认账单',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    )
                  else
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final kw in excludedKeywords)
                          InputChip(
                            key: Key('auto_bill_exclude_chip_$kw'),
                            label: Text(kw),
                            side: BorderSide.none,
                            visualDensity: VisualDensity.compact,
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                            deleteButtonTooltipMessage: '移除',
                            onDeleted: () =>
                                _removeExcludedKeyword(settings, kw),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
          const _StrategySectionHeader(title: '入账与专属提取规则'),
          _TonalCard(
            margin: EdgeInsets.zero,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                SwitchListTile(
                  key: const Key('auto_bill_auto_confirm_switch'),
                  contentPadding: const EdgeInsets.fromLTRB(14, 4, 10, 2),
                  secondary: const _StrategyIconBadge(icon: Icons.bolt_rounded),
                  title: const Text('熟店规则自动直接入账'),
                  subtitle: const Text('分类与账户齐全且规则允许时免确认入账，支持一键撤销'),
                  value: settings.autoConfirmMatchedRules,
                  onChanged: (v) => widget.onSaveSettings(
                    settings.copyWith(autoConfirmMatchedRules: v),
                  ),
                ),
                SwitchListTile(
                  key: const Key('auto_bill_home_banner_switch'),
                  contentPadding: const EdgeInsets.fromLTRB(14, 2, 10, 4),
                  secondary: const _StrategyIconBadge(
                    icon: Icons.view_agenda_outlined,
                  ),
                  title: const Text('首页显示待确认提醒横条'),
                  subtitle: const Text('有待确认账单时在明细页顶部展示快捷入口'),
                  value: settings.showHomeDraftBanner,
                  onChanged: (v) => widget.onSaveSettings(
                    settings.copyWith(showHomeDraftBanner: v),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                  child: TallyFormTile(
                    key: const Key('auto_bill_strategy_custom_regex_button'),
                    leading: const _StrategyIconBadge(icon: Icons.code_rounded),
                    title: '自定义正则提取规则',
                    subtitle: customRegexCount > 0
                        ? '已配置 $customRegexCount 条专属规则，优先于内置规则运行'
                        : '针对小众银行或专属通知自定义金额与商户提取',
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (customRegexCount > 0) ...[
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
                              '$customRegexCount 条',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onPrimaryContainer,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                        ],
                        Icon(
                          Icons.chevron_right_rounded,
                          size: 18,
                          color: scheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                    onTap: widget.onOpenCustomRegexSheet,
                  ),
                ),
              ],
            ),
          ),
          if (showVoiceSettings) ...[
            const SizedBox(height: 14),
            const _StrategySectionHeader(title: '语音记账'),
            _TonalCard(
              margin: EdgeInsets.zero,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  SwitchListTile(
                    key: const Key('auto_bill_voice_long_press_switch'),
                    contentPadding: const EdgeInsets.fromLTRB(14, 4, 10, 2),
                    secondary: const _StrategyIconBadge(
                      icon: Icons.mic_none_rounded,
                    ),
                    title: const Text('长按「+」按住说话记账'),
                    subtitle: const Text('按住底部或侧栏加号直接说话，松手识别、上滑取消'),
                    value: settings.voiceLongPressQuickRecord,
                    onChanged: (v) => widget.onSaveSettings(
                      settings.copyWith(voiceLongPressQuickRecord: v),
                    ),
                  ),
                  SwitchListTile(
                    key: const Key('auto_bill_voice_auto_confirm_switch'),
                    contentPadding: const EdgeInsets.fromLTRB(14, 2, 10, 2),
                    secondary: const _StrategyIconBadge(
                      icon: Icons.check_circle_outline_rounded,
                    ),
                    title: const Text('语音要素齐全时直接入账'),
                    subtitle: const Text('金额、分类与账户齐全时免确认入账，支持一键撤销'),
                    value: settings.voiceAutoConfirmWhenComplete,
                    onChanged: (v) => widget.onSaveSettings(
                      settings.copyWith(voiceAutoConfirmWhenComplete: v),
                    ),
                  ),
                  SwitchListTile(
                    key: const Key('auto_bill_voice_raw_remark_switch'),
                    contentPadding: const EdgeInsets.fromLTRB(14, 2, 10, 6),
                    secondary: const _StrategyIconBadge(
                      icon: Icons.notes_rounded,
                    ),
                    title: const Text('备注保留完整语音原话'),
                    subtitle: const Text('关闭时仅提取精简商户或摘要作为账单备注'),
                    value: settings.voiceKeepRawTranscriptRemark,
                    onChanged: (v) => widget.onSaveSettings(
                      settings.copyWith(voiceKeepRawTranscriptRemark: v),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _StrategySectionHeader extends StatelessWidget {
  const _StrategySectionHeader({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
      child: Text(
        title,
        style: theme.textTheme.labelMedium?.copyWith(
          color: scheme.onSurfaceVariant,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.3,
        ),
      ),
    );
  }
}

class _StrategyIconBadge extends StatelessWidget {
  const _StrategyIconBadge({required this.icon});

  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    return Container(
      width: 32,
      height: 32,
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: isDark ? 0.18 : 0.12),
        borderRadius: BorderRadius.circular(9),
      ),
      alignment: Alignment.center,
      child: Icon(icon, size: 18, color: scheme.primary),
    );
  }
}

class _AutoBillMonitoredAppsSection extends StatelessWidget {
  const _AutoBillMonitoredAppsSection({
    required this.settings,
    required this.expandedCategoryIds,
    required this.onToggleExpand,
    required this.onToggleCategory,
    required this.onToggleOption,
    required this.onResetDefault,
  });

  final AutoBillSettings settings;
  final Set<String> expandedCategoryIds;
  final ValueChanged<String> onToggleExpand;
  final void Function(AutoBillAppCategory category, bool enable)
  onToggleCategory;
  final void Function(AutoBillAppOption option, bool enable) onToggleOption;
  final VoidCallback onResetDefault;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final monitoredSet = settings.effectiveMonitoredPackages.toSet();

    return Column(
      key: const Key('auto_bill_monitored_apps_section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            const _StrategyIconBadge(icon: Icons.apps_rounded),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                '监控应用范围',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (settings.monitoredPackages != null)
              TallySoftButton(
                key: const Key('auto_bill_monitored_apps_reset_button'),
                compact: true,
                onPressed: onResetDefault,
                child: const Text('恢复默认'),
              ),
          ],
        ),
        const SizedBox(height: 8),
        for (var i = 0; i < autoBillAppCategories.length; i++) ...[
          if (i > 0) const SizedBox(height: 8),
          Builder(
            builder: (context) {
              final category = autoBillAppCategories[i];
              final enabledCount = category.options
                  .where((opt) => opt.packages.every(monitoredSet.contains))
                  .length;
              final totalCount = category.options.length;
              final anyEnabled = category.options.any(
                (opt) => opt.packages.any(monitoredSet.contains),
              );
              final isExpanded = expandedCategoryIds.contains(category.id);
              final badgeBg = anyEnabled
                  ? scheme.primaryContainer
                  : scheme.surfaceContainerHighest;
              final badgeFg = anyEnabled
                  ? scheme.onPrimaryContainer
                  : scheme.onSurfaceVariant;

              return Material(
                color: tallyNestedSurfaceColor(scheme),
                borderRadius: BorderRadius.circular(kTallyNestedRadius),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    InkWell(
                      key: Key('auto_bill_app_category_${category.id}'),
                      borderRadius: BorderRadius.circular(kTallyNestedRadius),
                      onTap: () => onToggleExpand(category.id),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      Text(
                                        category.title,
                                        style: theme.textTheme.titleSmall
                                            ?.copyWith(
                                              fontWeight: FontWeight.w600,
                                            ),
                                      ),
                                      Container(
                                        key: Key(
                                          'auto_bill_app_category_badge_${category.id}',
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 7,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: badgeBg,
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                        ),
                                        child: Text(
                                          '$enabledCount/$totalCount',
                                          style: theme.textTheme.labelSmall
                                              ?.copyWith(
                                                color: badgeFg,
                                                fontWeight: FontWeight.w600,
                                              ),
                                        ),
                                      ),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 7,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: scheme.surface.withValues(
                                            alpha: 0.72,
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                        ),
                                        child: Text(
                                          isExpanded ? '收起' : '展开',
                                          style: theme.textTheme.labelSmall
                                              ?.copyWith(
                                                color: scheme.onSurfaceVariant,
                                              ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    category.subtitle,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 6),
                            SizedBox(
                              height: 32,
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Switch(
                                  key: Key(
                                    'auto_bill_app_category_switch_${category.id}',
                                  ),
                                  materialTapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  value: anyEnabled,
                                  onChanged: (v) =>
                                      onToggleCategory(category, v),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (isExpanded)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final option in category.options)
                              FilterChip(
                                key: Key('auto_bill_app_toggle_${option.id}'),
                                label: Text(option.label),
                                selected: option.packages.every(
                                  monitoredSet.contains,
                                ),
                                showCheckmark: true,
                                side: BorderSide.none,
                                visualDensity: VisualDensity.compact,
                                materialTapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                                onSelected: (selected) =>
                                    onToggleOption(option, selected),
                              ),
                          ],
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ],
      ],
    );
  }
}

class _DraftsTabView extends StatelessWidget {
  const _DraftsTabView({
    required this.platformHeader,
    required this.draftsAsync,
    required this.recentAutoConfirmed,
    required this.accessibilitySupported,
    required this.categories,
    required this.assets,
    required this.onConfirmAll,
    required this.onClearAll,
    required this.onQuickConfirm,
    required this.onEditConfirm,
    required this.onDelete,
    required this.onUndoAutoConfirmed,
  });

  final Widget platformHeader;
  final AsyncValue<List<AutoBillDraft>> draftsAsync;
  final List<RecentAutoConfirmedBill> recentAutoConfirmed;
  final bool accessibilitySupported;
  final List<RecordCategory> categories;
  final List<Asset> assets;
  final ValueChanged<List<AutoBillDraft>> onConfirmAll;
  final VoidCallback onClearAll;
  final ValueChanged<AutoBillDraft> onQuickConfirm;
  final ValueChanged<AutoBillDraft> onEditConfirm;
  final ValueChanged<AutoBillDraft> onDelete;
  final ValueChanged<RecentAutoConfirmedBill> onUndoAutoConfirmed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    if (draftsAsync.hasError) {
      return ErrorView(draftsAsync.error!);
    }

    final catById = {for (final c in categories) c.id: c};
    final assetById = {for (final a in assets) a.id: a};
    final assetMap = {for (final a in assets) a.id: a.name};
    final drafts = draftsAsync.value;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [
        platformHeader,
        const SizedBox(height: 12),
        if (drafts == null)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 32),
            child: Loading(),
          )
        else ...[
          if (drafts.isNotEmpty) ...[
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                Text(
                  '待确认账单（${drafts.length}）',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TallySoftButton(
                      key: const Key('auto_bill_confirm_all_drafts_button'),
                      compact: true,
                      onPressed: () => onConfirmAll(drafts),
                      child: const FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('批量确认全部', maxLines: 1, softWrap: false),
                      ),
                    ),
                    const SizedBox(width: 4),
                    TextButton(
                      key: const Key('auto_bill_clear_drafts_button'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      onPressed: onClearAll,
                      child: const Text('清空全部'),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 10),
          ],
          if (drafts.isEmpty)
            TallyEmptyState(
              key: const Key('auto_bill_drafts_empty'),
              icon: Icons.inbox_outlined,
              title: '暂无待确认账单',
              subtitle: accessibilitySupported
                  ? '开启通知监听或无障碍识别后，捕获到的支付账单会汇总到这里等待确认'
                  : '外部快捷指令、系统分享或智能识账暂存的账单会汇总到这里等待确认',
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
            )
          else
            for (final draft in drafts) ...[
              Builder(
                builder: (context) {
                  final matchedCat = draft.categoryId != null
                      ? catById[draft.categoryId]
                      : null;
                  final parentCat =
                      (matchedCat != null && matchedCat.parentCatId > 0)
                      ? catById[matchedCat.parentCatId]
                      : null;
                  final catName = matchedCat?.name;
                  final remark = draft.primaryRemark.trim();
                  final String primaryTitle;
                  if (remark.isNotEmpty) {
                    primaryTitle = catName != null
                        ? '$catName · $remark'
                        : remark;
                  } else {
                    primaryTitle =
                        catName ??
                        draft.categoryHint ??
                        (RecordType.names[draft.recordType] ?? '支出');
                  }
                  final dt = DateTime.fromMillisecondsSinceEpoch(
                    draft.recordTimeMs,
                  );
                  final shortTime =
                      '${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
                  final accountLabel =
                      (draft.assetId != null
                          ? assetMap[draft.assetId]
                          : null) ??
                      draft.accountHint1 ??
                      '待选账户';
                  final metaLine = [
                    draft.displayApp,
                    accountLabel,
                    shortTime,
                  ].join(' · ');

                  final rawSrcCurr = draft.raw['sourceCurrency'];
                  final draftCurr =
                      (rawSrcCurr is String
                          ? normalizeCurrency(rawSrcCurr)
                          : null) ??
                      detectExplicitPaymentCurrency(draft.rawText) ??
                      normalizeCurrency(
                        draft.assetId != null
                            ? assetById[draft.assetId]?.currency
                            : null,
                      ) ??
                      baseCurrency;
                  final draftSym = _currencySymbolForDraftCode(draftCurr);

                  return _TonalCard(
                    key: Key('auto_bill_draft_${draft.id}'),
                    margin: EdgeInsets.zero,
                    child: InkWell(
                      key: Key('auto_bill_edit_confirm_${draft.id}'),
                      borderRadius: BorderRadius.circular(kTallyCardRadius),
                      onTap: () => onEditConfirm(draft),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            RecordTypeIconAvatar(
                              size: 40,
                              recordType: draft.recordType,
                              categoryName: catName ?? draft.categoryHint,
                              categoryIcon: matchedCat?.icon,
                              parentCategoryIcon: parentCat?.icon,
                              categoryColor: matchedCat?.colorFill,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    primaryTitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.bodyLarge?.copyWith(
                                      fontSize: 15.5,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    metaLine,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      fontSize: 12,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 10),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '$draftSym${draft.money.decimal}',
                                  style: theme.textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    TextButton(
                                      key: Key(
                                        'auto_bill_delete_draft_${draft.id}',
                                      ),
                                      style: TextButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                        minimumSize: const Size(0, 28),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 4,
                                        ),
                                      ),
                                      onPressed: () => onDelete(draft),
                                      child: const Text('忽略'),
                                    ),
                                    const SizedBox(width: 4),
                                    TallySoftButton(
                                      key: Key(
                                        'auto_bill_quick_confirm_${draft.id}',
                                      ),
                                      compact: true,
                                      minimumSize: const Size(0, 28),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 4,
                                      ),
                                      onPressed: () => onQuickConfirm(draft),
                                      child: const FittedBox(
                                        fit: BoxFit.scaleDown,
                                        child: Text(
                                          '确认',
                                          maxLines: 1,
                                          softWrap: false,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
              const SizedBox(height: 8),
            ],
          if (recentAutoConfirmed.isNotEmpty) ...[
            const SizedBox(height: 12),
            Column(
              key: const Key('auto_bill_recent_auto_confirmed_section'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '最近自动入账（可一键撤销）',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 8),
                for (final item in recentAutoConfirmed) ...[
                  _TonalCard(
                    key: Key('auto_bill_recent_record_${item.recordId}'),
                    margin: EdgeInsets.zero,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item.remark.isNotEmpty
                                      ? item.remark
                                      : (item.categoryName ??
                                            (RecordType.names[item
                                                    .recordType] ??
                                                '账单')),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  [
                                    if (item.sourceApp.isNotEmpty)
                                      friendlyAutoBillAppName(item.sourceApp),
                                    if (item.recordType == RecordType.transfer)
                                      '${item.assetName ?? '转出'} → ${item.toAssetName ?? '转入'}'
                                    else ...[
                                      if (item.categoryName != null)
                                        item.categoryName!,
                                      if (item.assetName != null)
                                        item.assetName!,
                                    ],
                                    formatDateTime(
                                      DateTime.fromMillisecondsSinceEpoch(
                                        item.recordTimeMs,
                                      ),
                                    ),
                                  ].join(' · '),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '${item.currencySymbol}${item.money.decimal}',
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 8),
                          TallySoftButton(
                            key: Key('auto_bill_undo_record_${item.recordId}'),
                            compact: true,
                            onPressed: () => onUndoAutoConfirmed(item),
                            child: const Text('撤销'),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
              ],
            ),
          ],
        ],
      ],
    );
  }
}

class _RulesTabView extends StatelessWidget {
  const _RulesTabView({
    required this.rulesAsync,
    required this.customRegexCount,
    required this.categories,
    required this.assets,
    required this.books,
    required this.currentBookId,
    required this.onAddRule,
    required this.onOpenCustomRegex,
    required this.onEditRule,
    required this.onDeleteRule,
  });

  final AsyncValue<List<AutoMapRule>> rulesAsync;
  final int customRegexCount;
  final List<RecordCategory> categories;
  final List<Asset> assets;
  final List<AccountBook> books;
  final int currentBookId;
  final VoidCallback onAddRule;
  final VoidCallback onOpenCustomRegex;
  final ValueChanged<AutoMapRule> onEditRule;
  final ValueChanged<AutoMapRule> onDeleteRule;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return asyncBody(rulesAsync, (rules) {
      final catMap = {for (final c in categories) c.id: c.name};
      final assetMap = {for (final a in assets) a.id: a.name};
      final bookMap = {for (final b in books) b.id: b.name};

      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TallyFormCard(
            title: '关键词自动映射',
            subtitle: '按关键词长度优先匹配商户名、卡号后四位或支付渠道，满足分类与账户双齐全时可开启熟店自动入账。',
            children: [
              LayoutBuilder(
                builder: (context, constraints) {
                  final addBtn = TallySoftButton.icon(
                    key: const Key('auto_bill_add_rule_button'),
                    onPressed: onAddRule,
                    icon: const Icon(Icons.add, size: 18),
                    label: const FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('新增映射规则', maxLines: 1, softWrap: false),
                    ),
                  );
                  final regexLabel = customRegexCount > 0
                      ? '自定义正则提取规则 ($customRegexCount)'
                      : '自定义正则提取规则';
                  final regexBtn = TallySoftButton.icon(
                    key: const Key('auto_bill_custom_regex_button'),
                    onPressed: onOpenCustomRegex,
                    icon: const Icon(Icons.code_rounded, size: 18),
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(regexLabel, maxLines: 1, softWrap: false),
                    ),
                  );
                  if (constraints.maxWidth < 460) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [addBtn, const SizedBox(height: 8), regexBtn],
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: addBtn),
                      const SizedBox(width: 8),
                      Expanded(child: regexBtn),
                    ],
                  );
                },
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (rules.isEmpty)
            const TallyEmptyState(
              key: Key('auto_bill_rules_empty'),
              icon: Icons.rule_folder_outlined,
              title: '暂无映射规则',
              subtitle: '添加商户或卡号关键词后，识别账单时可自动匹配分类与资金账户',
              padding: EdgeInsets.symmetric(horizontal: 20, vertical: 32),
            )
          else
            for (final rule in rules) ...[
              Builder(
                builder: (context) {
                  final isTransferRule =
                      rule.info.recordType == RecordType.transfer;
                  final hasBothTargets = isTransferRule
                      ? (rule.info.mapAssetId != null &&
                            rule.info.toAssetId != null &&
                            rule.info.mapAssetId != rule.info.toAssetId)
                      : (rule.info.mapCategoryId != null &&
                            rule.info.mapAssetId != null);
                  final autoReady =
                      rule.info.allowAutoConfirm && hasBothTargets;
                  final badgeLabel = !rule.info.allowAutoConfirm
                      ? '仅预填'
                      : (hasBothTargets ? '自动入账' : '待补全目标');
                  final badgeBg = autoReady
                      ? scheme.primaryContainer
                      : scheme.surfaceContainerHighest;
                  final badgeFg = autoReady
                      ? scheme.onPrimaryContainer
                      : scheme.onSurfaceVariant;

                  return _TonalCard(
                    key: Key('auto_bill_rule_${rule.id}'),
                    margin: EdgeInsets.zero,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(kTallyCardRadius),
                      onTap: () => onEditRule(rule),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 4,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      Text(
                                        rule.key,
                                        style: theme.textTheme.titleSmall
                                            ?.copyWith(
                                              fontWeight: FontWeight.bold,
                                            ),
                                      ),
                                      Container(
                                        key: Key(
                                          'auto_bill_rule_auto_badge_${rule.id}',
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: badgeBg,
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                        ),
                                        child: Text(
                                          badgeLabel,
                                          style: theme.textTheme.labelSmall
                                              ?.copyWith(
                                                color: badgeFg,
                                                fontWeight: FontWeight.w600,
                                              ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    [
                                      if (rule.info.bookId != null &&
                                          rule.info.bookId != currentBookId &&
                                          bookMap[rule.info.bookId] != null)
                                        '账本：${bookMap[rule.info.bookId]}',
                                      if (rule.info.recordType != null)
                                        '类型：${RecordType.names[rule.info.recordType] ?? '支出'}',
                                      if (!isTransferRule &&
                                          rule.info.mapCategoryId != null)
                                        '分类：${catMap[rule.info.mapCategoryId] ?? '#${rule.info.mapCategoryId}'}',
                                      if (isTransferRule) ...[
                                        if (rule.info.mapAssetId != null)
                                          '转出：${assetMap[rule.info.mapAssetId] ?? '#${rule.info.mapAssetId}'}',
                                        if (rule.info.toAssetId != null)
                                          '转入：${assetMap[rule.info.toAssetId] ?? '#${rule.info.toAssetId}'}',
                                      ] else if (rule.info.mapAssetId != null)
                                        '账户：${assetMap[rule.info.mapAssetId] ?? '#${rule.info.mapAssetId}'}',
                                      if (rule.info.remark != null)
                                        '备注：${rule.info.remark}',
                                    ].join(' · '),
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  key: Key('auto_bill_edit_rule_${rule.id}'),
                                  visualDensity: VisualDensity.compact,
                                  tooltip: '编辑规则',
                                  onPressed: () => onEditRule(rule),
                                  icon: const Icon(Icons.edit_outlined),
                                ),
                                IconButton(
                                  key: Key('auto_bill_delete_rule_${rule.id}'),
                                  visualDensity: VisualDensity.compact,
                                  tooltip: '删除规则',
                                  onPressed: () => onDeleteRule(rule),
                                  icon: const Icon(Icons.delete_outline),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
              const SizedBox(height: 8),
            ],
        ],
      );
    });
  }
}

class _ConfirmDraftPanel extends ConsumerStatefulWidget {
  const _ConfirmDraftPanel({
    required this.draft,
    required this.categories,
    required this.assets,
  });

  final AutoBillDraft draft;
  final List<RecordCategory> categories;
  final List<Asset> assets;

  @override
  ConsumerState<_ConfirmDraftPanel> createState() => _ConfirmDraftPanelState();
}

class _ConfirmDraftPanelState extends ConsumerState<_ConfirmDraftPanel> {
  late final TextEditingController _amountController;
  late final TextEditingController _discountController;
  late final TextEditingController _remarkController;
  late final TextEditingController _ruleKeywordController;
  final CommandIds _commandIds = CommandIds();

  late int _recordType;
  int? _categoryId;
  int? _assetId;
  int? _toAssetId;
  late bool _learnRule;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _recordType = widget.draft.recordType;
    _categoryId = widget.draft.categoryId;
    _assetId = widget.draft.assetId;
    _toAssetId = widget.draft.toAssetId;
    final initialRemark = widget.draft.primaryRemark.trim();
    _amountController = TextEditingController(text: widget.draft.money.decimal);
    _discountController = TextEditingController(
      text: widget.draft.discount != null && !widget.draft.discount!.isZero
          ? widget.draft.discount!.decimal
          : '',
    );
    _remarkController = TextEditingController(text: initialRemark);
    _ruleKeywordController = TextEditingController(text: initialRemark);
    _learnRule = false;
  }

  @override
  void dispose() {
    _amountController.dispose();
    _discountController.dispose();
    _remarkController.dispose();
    _ruleKeywordController.dispose();
    super.dispose();
  }

  List<RecordCategory> _effectiveCategories(int effectiveBookId, int uiBookId) {
    final watched = ref.watch(categoriesProvider(effectiveBookId)).value;
    if (watched != null) return watched;
    return effectiveBookId == uiBookId
        ? widget.categories
        : const <RecordCategory>[];
  }

  List<Asset> _effectiveFundingAssets(int effectiveBookId, int uiBookId) {
    final allAssets = ref.watch(assetsProvider).value;
    if (allAssets == null) {
      return effectiveBookId == uiBookId ? widget.assets : const <Asset>[];
    }
    final links = ref.watch(assetBooksProvider).value ?? const <AssetBook>[];
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    return allAssets
        .where(
          (a) =>
              a.type != AssetType.debt &&
              a.status == AssetStatus.active &&
              (boundBooks[a.id] == null ||
                  boundBooks[a.id]!.contains(effectiveBookId)),
        )
        .toList(growable: false);
  }

  int _resolveEffectiveBookId(int uiBookId) {
    final draftBookId = widget.draft.bookId;
    if (draftBookId == null) return uiBookId;
    final books = ref.watch(booksProvider).value;
    if (books != null &&
        books.isNotEmpty &&
        !books.any((b) => b.id == draftBookId)) {
      return uiBookId;
    }
    return draftBookId;
  }

  Future<void> _confirm() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final Money money = parseUrlMoney(
        _amountController.text,
        fieldLabel: '入账金额',
      );
      Money? discount;
      final discText = _discountController.text.trim();
      if (discText.isNotEmpty) {
        final parsedDisc = parseUrlMoney(
          discText,
          fieldLabel: '优惠金额',
          allowZero: true,
        );
        if (parsedDisc.units > money.units) {
          throw const Failure(FailureCode.validation, '优惠金额不能大于账单金额');
        }
        if (!parsedDisc.isZero) discount = parsedDisc;
      }
      final uiBookId = ref.read(currentBookIdProvider).value ?? 1;
      final effectiveBookId = () {
        final draftBookId = widget.draft.bookId;
        if (draftBookId == null) return uiBookId;
        final books = ref.read(booksProvider).value;
        if (books != null &&
            books.isNotEmpty &&
            !books.any((b) => b.id == draftBookId)) {
          return uiBookId;
        }
        return draftBookId;
      }();
      final categories =
          ref.read(categoriesProvider(effectiveBookId)).value ??
          (effectiveBookId == uiBookId
              ? widget.categories
              : const <RecordCategory>[]);
      final allAssets = ref.read(assetsProvider).value;
      final List<Asset> fundingAssets;
      if (allAssets == null) {
        fundingAssets = effectiveBookId == uiBookId
            ? widget.assets
            : const <Asset>[];
      } else {
        final links = ref.read(assetBooksProvider).value ?? const <AssetBook>[];
        final boundBooks = <int, Set<int>>{};
        for (final l in links) {
          boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
        }
        fundingAssets = allAssets
            .where(
              (a) =>
                  a.type != AssetType.debt &&
                  a.status == AssetStatus.active &&
                  (boundBooks[a.id] == null ||
                      boundBooks[a.id]!.contains(effectiveBookId)),
            )
            .toList(growable: false);
      }

      final wantCatType = _recordType == RecordType.income
          ? RecordType.income
          : RecordType.expense;
      final dirCategories = filterVisibleCategories(
        categories,
        type: wantCatType,
      );
      final validCatId = _recordType == RecordType.transfer
          ? null
          : (dirCategories.any((c) => c.id == _categoryId)
                ? _categoryId
                : dirCategories.firstOrNull?.id);
      final validAssetId = fundingAssets.any((a) => a.id == _assetId)
          ? _assetId
          : null;
      final validToAssetId = _recordType == RecordType.transfer
          ? (fundingAssets.any((a) => a.id == _toAssetId) ? _toAssetId : null)
          : null;
      final service = await ref.read(autoBillServiceProvider.future);
      final keyword = _ruleKeywordController.text.trim();
      final payload = [
        'confirm-dialog',
        widget.draft.id,
        effectiveBookId,
        _recordType,
        money.toJson(),
        discount?.toJson(),
        validCatId,
        validAssetId,
        validToAssetId,
        _remarkController.text.trim(),
        _learnRule,
        keyword,
      ];
      await service.confirmDraft(
        commandId: _commandIds.forPayload(payload),
        draftId: widget.draft.id!,
        bookId: effectiveBookId,
        recordType: _recordType,
        money: money,
        discount: discount,
        clearDiscount: true,
        categoryId: validCatId,
        assetId: validAssetId ?? noRef,
        toAssetId: _recordType == RecordType.transfer
            ? (validToAssetId ?? noRef)
            : null,
        remark: _remarkController.text.trim(),
        learnRule: _learnRule,
        ruleKeyword: keyword.isEmpty ? null : keyword,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (_learnRule) {
        unawaited(service.syncNativeConfig());
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final uiBookId = ref.watch(currentBookIdProvider).value ?? 1;
    final effectiveBookId = _resolveEffectiveBookId(uiBookId);
    final categories = _effectiveCategories(effectiveBookId, uiBookId);
    final fundingAssets = _effectiveFundingAssets(effectiveBookId, uiBookId);
    final diyConfig =
        ref.watch(diyToolbarConfigProvider).value ??
        DiyToolbarConfig.defaults();
    final configuredDefaultId = diyConfig.autoSelectDefaultAccount
        ? diyConfig.defaultAccountId
        : noRef;
    final wantCatType = _recordType == RecordType.income
        ? RecordType.income
        : RecordType.expense;
    final dirCategories = filterVisibleCategories(
      categories,
      type: wantCatType,
    );
    final validCatId = dirCategories.any((c) => c.id == _categoryId)
        ? _categoryId
        : dirCategories.firstOrNull?.id;
    final validAssetId = fundingAssets.any((a) => a.id == _assetId)
        ? _assetId
        : null;
    final validToAssetId = fundingAssets.any((a) => a.id == _toAssetId)
        ? _toAssetId
        : null;
    final rawSrcCurr = widget.draft.raw['sourceCurrency'];
    final explicitDraftCurr =
        (rawSrcCurr is String ? normalizeCurrency(rawSrcCurr) : null) ??
        detectExplicitPaymentCurrency(widget.draft.rawText);
    final selectedAssetCurr = normalizeCurrency(
      fundingAssets.where((a) => a.id == validAssetId).firstOrNull?.currency,
    );
    final effectiveCurr =
        explicitDraftCurr ?? selectedAssetCurr ?? baseCurrency;
    final amountLabel = effectiveCurr == 'CNY' ? '金额（元）' : '金额（$effectiveCurr）';
    final discountLabel = effectiveCurr == 'CNY'
        ? '优惠减免（元，可清空）'
        : '优惠减免（$effectiveCurr，可清空）';
    final showDiscountInput =
        widget.draft.discount != null ||
        _discountController.text.trim().isNotEmpty;
    final keywordPreview = _ruleKeywordController.text.trim();

    return AutomationAdaptivePanel(
      title: '核对并确认入账',
      onClose: _saving ? () {} : () => Navigator.of(context).pop(false),
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<int>(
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
              selected: {_recordType},
              onSelectionChanged: _saving
                  ? null
                  : (s) => setState(() => _recordType = s.first),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('confirm_draft_amount_input'),
            controller: _amountController,
            enabled: !_saving,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(labelText: amountLabel),
          ),
          if (showDiscountInput) ...[
            const SizedBox(height: 12),
            TextField(
              key: const Key('confirm_draft_discount_input'),
              controller: _discountController,
              enabled: !_saving,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(labelText: discountLabel),
            ),
          ],
          const SizedBox(height: 12),
          if (_recordType != RecordType.transfer)
            LayoutBuilder(
              builder: (context, constraints) {
                final catSelect = TallySelectField<int>(
                  label: '分类',
                  value: validCatId,
                  enabled: !_saving,
                  options: buildCategorySelectOptions(dirCategories),
                  onChanged: (v) => setState(() => _categoryId = v),
                );
                final assetSelect = TallyAccountSelectField(
                  label: '资金账户',
                  assets: fundingAssets,
                  value: validAssetId,
                  enabled: !_saving,
                  allowNone: true,
                  noneLabel: '不选账户',
                  defaultAccountId: configuredDefaultId,
                  onChanged: (v) => setState(() => _assetId = v),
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
            )
          else ...[
            TallyAccountSelectField(
              label: '转出账户',
              assets: fundingAssets,
              value: validAssetId,
              enabled: !_saving,
              allowNone: false,
              defaultAccountId: configuredDefaultId,
              onChanged: (v) => setState(() => _assetId = v),
            ),
            const SizedBox(height: 12),
            TallyAccountSelectField(
              label: '转入账户',
              assets: fundingAssets,
              value: validToAssetId,
              enabled: !_saving,
              allowNone: false,
              defaultAccountId: configuredDefaultId,
              onChanged: (v) => setState(() => _toAssetId = v),
            ),
          ],
          const SizedBox(height: 12),
          TextField(
            key: const Key('confirm_draft_remark_input'),
            controller: _remarkController,
            enabled: !_saving,
            decoration: const InputDecoration(labelText: '备注'),
          ),
          const SizedBox(height: 8),
          CheckboxListTile(
            key: const Key('confirm_draft_learn_rule_checkbox'),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: _learnRule,
            onChanged: _saving
                ? null
                : (v) => setState(() {
                    final next = v ?? false;
                    if (next &&
                        _ruleKeywordController.text.trim().isEmpty &&
                        _remarkController.text.trim().isNotEmpty) {
                      _ruleKeywordController.text = _remarkController.text
                          .trim();
                    }
                    _learnRule = next;
                  }),
            title: Text(
              keywordPreview.isNotEmpty
                  ? '记住「$keywordPreview」下次自动匹配'
                  : '同时记住为关键词映射规则',
            ),
          ),
          if (_learnRule) ...[
            const SizedBox(height: 6),
            TextField(
              key: const Key('confirm_draft_rule_keyword_input'),
              controller: _ruleKeywordController,
              enabled: !_saving,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: '匹配关键词',
                hintText: '例如：瑞幸咖啡',
              ),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_draft_submit_button'),
          onPressed: _saving ? null : _confirm,
          child: Text(_saving ? '入账中…' : '确认入账'),
        ),
      ],
    );
  }
}

class _RuleEditorPanel extends ConsumerStatefulWidget {
  const _RuleEditorPanel({
    this.existing,
    required this.categories,
    required this.assets,
    required this.currentBookId,
  });

  final AutoMapRule? existing;
  final List<RecordCategory> categories;
  final List<Asset> assets;
  final int currentBookId;

  @override
  ConsumerState<_RuleEditorPanel> createState() => _RuleEditorPanelState();
}

class _RuleEditorPanelState extends ConsumerState<_RuleEditorPanel> {
  late final TextEditingController _keyController;
  late final TextEditingController _remarkController;
  final CommandIds _commandIds = CommandIds();

  int? _recordType;
  int? _categoryId;
  int? _assetId;
  int? _toAssetId;
  bool _allowAutoConfirm = true;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _keyController = TextEditingController(text: existing?.key ?? '');
    _remarkController = TextEditingController(
      text: existing?.info.remark ?? '',
    );
    final rawType = existing?.info.recordType;
    _recordType =
        (rawType == RecordType.expense ||
            rawType == RecordType.income ||
            rawType == RecordType.transfer)
        ? rawType
        : RecordType.expense;
    _categoryId = existing?.info.mapCategoryId;
    _assetId = existing?.info.mapAssetId;
    _toAssetId = existing?.info.toAssetId;
    _allowAutoConfirm = existing?.info.allowAutoConfirm ?? true;
  }

  @override
  void dispose() {
    _keyController.dispose();
    _remarkController.dispose();
    super.dispose();
  }

  int _resolveEffectiveBookId({required bool listen}) {
    final existingBookId = widget.existing?.info.bookId;
    if (existingBookId == null) return widget.currentBookId;
    final books = listen
        ? ref.watch(booksProvider).value
        : ref.read(booksProvider).value;
    if (books != null &&
        books.isNotEmpty &&
        !books.any((b) => b.id == existingBookId)) {
      return widget.currentBookId;
    }
    return existingBookId;
  }

  List<RecordCategory> _effectiveCategories(
    int effectiveBookId, {
    required bool listen,
  }) {
    final loaded = listen
        ? ref.watch(categoriesProvider(effectiveBookId)).value
        : ref.read(categoriesProvider(effectiveBookId)).value;
    if (loaded != null) return loaded;
    return effectiveBookId == widget.currentBookId
        ? widget.categories
        : const <RecordCategory>[];
  }

  List<Asset> _effectiveFundingAssets(
    int effectiveBookId, {
    required bool listen,
  }) {
    final allAssets = listen
        ? ref.watch(assetsProvider).value
        : ref.read(assetsProvider).value;
    if (allAssets == null) {
      return effectiveBookId == widget.currentBookId
          ? widget.assets
          : const <Asset>[];
    }
    final links =
        (listen
            ? ref.watch(assetBooksProvider).value
            : ref.read(assetBooksProvider).value) ??
        const <AssetBook>[];
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    return allAssets
        .where(
          (a) =>
              a.type != AssetType.debt &&
              a.status == AssetStatus.active &&
              (boundBooks[a.id] == null ||
                  boundBooks[a.id]!.contains(effectiveBookId)),
        )
        .toList(growable: false);
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final effectiveBookId = _resolveEffectiveBookId(listen: false);
      final isTransfer = _recordType == RecordType.transfer;
      final wantCatType = _recordType == RecordType.income
          ? RecordType.income
          : RecordType.expense;
      final cats = _effectiveCategories(effectiveBookId, listen: false);
      final visibleCats = filterVisibleCategories(cats, type: wantCatType);
      final validCatId = isTransfer
          ? null
          : (visibleCats.any((c) => c.id == _categoryId) ? _categoryId : null);
      final fundingAssets = _effectiveFundingAssets(
        effectiveBookId,
        listen: false,
      );
      final validAssetId = fundingAssets.any((a) => a.id == _assetId)
          ? _assetId
          : null;
      final validToAssetId = isTransfer
          ? (fundingAssets.any((a) => a.id == _toAssetId) ? _toAssetId : null)
          : null;
      if (isTransfer &&
          validAssetId != null &&
          validToAssetId != null &&
          validAssetId == validToAssetId) {
        throw const Failure(FailureCode.validation, '转出账户与转入账户不能相同');
      }
      final info = AutoMapInfo(
        raw: widget.existing?.info.raw,
        recordType: _recordType,
        mapCategoryId: validCatId,
        mapAssetId: validAssetId,
        toAssetId: validToAssetId,
        bookId: effectiveBookId,
        allowAutoConfirm: _allowAutoConfirm,
        remark: _remarkController.text.trim().isEmpty
            ? null
            : _remarkController.text.trim(),
      );
      final service = await ref.read(autoBillServiceProvider.future);
      final keyText = _keyController.text;
      await service.saveRule(
        commandId: _commandIds.forPayload([
          'save-rule',
          widget.existing?.id,
          keyText,
          info.encode(),
        ]),
        id: widget.existing?.id,
        key: keyText,
        info: info,
      );
      unawaited(service.syncNativeConfig());
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final effectiveBookId = _resolveEffectiveBookId(listen: true);
    final fundingAssets = _effectiveFundingAssets(
      effectiveBookId,
      listen: true,
    );
    final diyConfig =
        ref.watch(diyToolbarConfigProvider).value ??
        DiyToolbarConfig.defaults();
    final configuredDefaultId = diyConfig.autoSelectDefaultAccount
        ? diyConfig.defaultAccountId
        : noRef;
    final selectedType =
        (_recordType == RecordType.expense ||
            _recordType == RecordType.income ||
            _recordType == RecordType.transfer)
        ? _recordType!
        : RecordType.expense;
    final isTransfer = selectedType == RecordType.transfer;
    final wantCatType = selectedType == RecordType.income
        ? RecordType.income
        : RecordType.expense;
    final cats = _effectiveCategories(effectiveBookId, listen: true);
    final visibleCats = filterVisibleCategories(cats, type: wantCatType);
    final validCatId = visibleCats.any((c) => c.id == _categoryId)
        ? _categoryId
        : null;
    final validAssetId = fundingAssets.any((a) => a.id == _assetId)
        ? _assetId
        : null;
    final validToAssetId = fundingAssets.any((a) => a.id == _toAssetId)
        ? _toAssetId
        : null;

    return AutomationAdaptivePanel(
      title: widget.existing == null ? '新增映射规则' : '编辑映射规则',
      onClose: _saving ? () {} : () => Navigator.of(context).pop(false),
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: const Key('auto_bill_rule_key_input'),
            controller: _keyController,
            enabled: !_saving,
            decoration: const InputDecoration(
              labelText: '匹配关键词',
              helperText: '支持商户名、卡号后四位或支付渠道',
              helperMaxLines: 2,
              hintText: '例如：瑞幸咖啡 或 8888',
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<int>(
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
              selected: {selectedType},
              onSelectionChanged: _saving
                  ? null
                  : (s) => setState(() => _recordType = s.first),
            ),
          ),
          const SizedBox(height: 12),
          if (!isTransfer)
            LayoutBuilder(
              builder: (context, constraints) {
                final catSelect = TallySelectField<int?>(
                  key: const Key('auto_bill_rule_category_dropdown'),
                  label: '映射分类',
                  value: validCatId,
                  enabled: !_saving,
                  options: buildNullableCategorySelectOptions(
                    visibleCats,
                    noneLabel: '不指定分类',
                  ),
                  onChanged: (v) => setState(() => _categoryId = v),
                );
                final assetSelect = TallyAccountSelectField(
                  key: const Key('auto_bill_rule_asset_dropdown'),
                  label: '映射资金账户',
                  assets: fundingAssets,
                  value: validAssetId,
                  enabled: !_saving,
                  allowNone: true,
                  noneLabel: '不指定账户',
                  defaultAccountId: configuredDefaultId,
                  onChanged: (v) => setState(() => _assetId = v),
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
            )
          else ...[
            TallyAccountSelectField(
              key: const Key('auto_bill_rule_asset_dropdown'),
              label: '映射转出账户',
              assets: fundingAssets,
              value: validAssetId,
              enabled: !_saving,
              allowNone: true,
              noneLabel: '不指定转出账户',
              defaultAccountId: configuredDefaultId,
              onChanged: (v) => setState(() => _assetId = v),
            ),
            const SizedBox(height: 12),
            TallyAccountSelectField(
              key: const Key('auto_bill_rule_to_asset_dropdown'),
              label: '映射转入账户',
              assets: fundingAssets,
              value: validToAssetId,
              enabled: !_saving,
              allowNone: true,
              noneLabel: '不指定转入账户',
              defaultAccountId: configuredDefaultId,
              onChanged: (v) => setState(() => _toAssetId = v),
            ),
          ],
          const SizedBox(height: 12),
          TextField(
            key: const Key('auto_bill_rule_remark_input'),
            controller: _remarkController,
            enabled: !_saving,
            decoration: const InputDecoration(labelText: '默认备注（可选）'),
          ),
          const SizedBox(height: 6),
          SwitchListTile(
            key: const Key('auto_rule_allow_auto_confirm_switch'),
            contentPadding: EdgeInsets.zero,
            title: const Text('允许熟店自动入账'),
            subtitle: const Text('开启全局自动入账且同时指定分类与账户时直接入账'),
            value: _allowAutoConfirm,
            onChanged: _saving
                ? null
                : (v) => setState(() => _allowAutoConfirm = v),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('auto_bill_rule_save_button'),
          onPressed: _saving ? null : _save,
          child: Text(_saving ? '保存中…' : '保存规则'),
        ),
      ],
    );
  }
}

final class _CustomRegexStarterTemplate {
  const _CustomRegexStarterTemplate({
    required this.label,
    required this.name,
    required this.sourceFilter,
    required this.fixedRecordType,
    required this.pattern,
    required this.sampleText,
  });

  final String label;
  final String name;
  final String sourceFilter;
  final String fixedRecordType;
  final String pattern;
  final String sampleText;
}

const List<_CustomRegexStarterTemplate> _customRegexStarterTemplates = [
  _CustomRegexStarterTemplate(
    label: '地方银行消费短信',
    name: '地方银行消费短信',
    sourceFilter: '短信',
    fixedRecordType: 'expense',
    pattern:
        r'账户(?<account>\d{4})于(?<time>\d{1,2}月\d{1,2}日\d{1,2}:\d{2})在(?<merchant>[^，,。]+)(?:消费|支出)(?:人民币)?(?<amount>\d+(?:\.\d{1,2})?)元',
    sampleText: '【村镇银行】您的账户8821于12月04日12:30在老乡鸡快餐店消费人民币26.50元，余额1200.00元。',
  ),
  _CustomRegexStarterTemplate(
    label: '园区餐卡扣款',
    name: '园区餐卡扣款通知',
    sourceFilter: '',
    fixedRecordType: 'expense',
    pattern:
        r'(?:商户|档口)[：:\s]*(?<merchant>[^\n，,]+)[\s\S]{0,60}?(?:消费金额|订单金额)[：:\s]*[¥￥]?(?<amount>\d+(?:\.\d{1,2})?)(?:[\s\S]{0,40}?(?:餐补优惠|补贴|优惠)[：:\s]*[¥￥]?(?<discount>\d+(?:\.\d{1,2})?))?',
    sampleText: '智慧餐卡通知：档口：二楼川湘小炒，消费金额：¥20.00，餐补优惠：¥5.00',
  ),
  _CustomRegexStarterTemplate(
    label: '跨行转账短信',
    name: '跨行转账动账短信',
    sourceFilter: '短信',
    fixedRecordType: 'transfer',
    pattern:
        r'尾号(?<account>\d{4})向(?<toAccount>[^\n，,0-9]*\d{4}|余额宝|零钱通)转出(?<amount>\d+(?:\.\d{1,2})?)元',
    sampleText: '【城商银行】您尾号6612向招行储蓄卡3309转出2000.00元，交易成功。',
  ),
];

class _CustomRegexRulesPanel extends ConsumerStatefulWidget {
  const _CustomRegexRulesPanel();

  @override
  ConsumerState<_CustomRegexRulesPanel> createState() =>
      _CustomRegexRulesPanelState();
}

class _CustomRegexRulesPanelState
    extends ConsumerState<_CustomRegexRulesPanel> {
  final CommandIds _commandIds = CommandIds();
  int _nonce = 0;

  bool _editing = false;
  String? _editingRuleId;
  bool _editingEnabled = true;
  String _fixedRecordType = 'auto';
  bool _showGroupIndexFields = false;
  bool _saving = false;
  String? _error;

  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _sourceController = TextEditingController();
  final TextEditingController _patternController = TextEditingController();
  final TextEditingController _currencyController = TextEditingController(
    text: 'CNY',
  );
  final TextEditingController _amountGroupController = TextEditingController();
  final TextEditingController _discountGroupController =
      TextEditingController();
  final TextEditingController _merchantGroupController =
      TextEditingController();
  final TextEditingController _accountGroupController = TextEditingController();
  final TextEditingController _toAccountGroupController =
      TextEditingController();
  final TextEditingController _timeGroupController = TextEditingController();
  final TextEditingController _currencyGroupController =
      TextEditingController();
  final TextEditingController _sampleSourceController = TextEditingController();
  final TextEditingController _sampleController = TextEditingController();
  String? _cachedSandboxKey;
  CustomRegexTestResult? _cachedSandboxResult;

  @override
  void dispose() {
    _nameController.dispose();
    _sourceController.dispose();
    _patternController.dispose();
    _currencyController.dispose();
    _amountGroupController.dispose();
    _discountGroupController.dispose();
    _merchantGroupController.dispose();
    _accountGroupController.dispose();
    _toAccountGroupController.dispose();
    _timeGroupController.dispose();
    _currencyGroupController.dispose();
    _sampleSourceController.dispose();
    _sampleController.dispose();
    super.dispose();
  }

  void _startAdd({_CustomRegexStarterTemplate? template}) {
    setState(() {
      _editing = true;
      _editingRuleId = null;
      _editingEnabled = true;
      _error = null;
      _showGroupIndexFields = false;
      _nameController.text = template?.name ?? '';
      _sourceController.text = template?.sourceFilter ?? '';
      _fixedRecordType = template?.fixedRecordType ?? 'auto';
      _patternController.text = template?.pattern ?? '';
      _currencyController.text = 'CNY';
      _amountGroupController.clear();
      _discountGroupController.clear();
      _merchantGroupController.clear();
      _accountGroupController.clear();
      _toAccountGroupController.clear();
      _timeGroupController.clear();
      _currencyGroupController.clear();
      _sampleSourceController.clear();
      _sampleController.text = template?.sampleText ?? '';
      _cachedSandboxKey = null;
      _cachedSandboxResult = null;
    });
  }

  void _applyTemplateInEditor(_CustomRegexStarterTemplate template) {
    setState(() {
      _error = null;
      _nameController.text = template.name;
      _sourceController.text = template.sourceFilter;
      _fixedRecordType = template.fixedRecordType;
      _patternController.text = template.pattern;
      _sampleSourceController.clear();
      _sampleController.text = template.sampleText;
      _cachedSandboxKey = null;
      _cachedSandboxResult = null;
    });
  }

  void _startEdit(CustomRegexExtractRule rule) {
    setState(() {
      _editing = true;
      _editingRuleId = rule.id;
      _editingEnabled = rule.enabled;
      _error = null;
      _nameController.text = rule.name;
      _sourceController.text = rule.sourceFilter;
      _fixedRecordType = rule.fixedRecordType;
      _patternController.text = rule.pattern;
      _currencyController.text = rule.defaultCurrency;
      _amountGroupController.text = rule.amountGroup?.toString() ?? '';
      _discountGroupController.text = rule.discountGroup?.toString() ?? '';
      _merchantGroupController.text = rule.merchantGroup?.toString() ?? '';
      _accountGroupController.text = rule.accountGroup?.toString() ?? '';
      _toAccountGroupController.text = rule.toAccountGroup?.toString() ?? '';
      _timeGroupController.text = rule.timeGroup?.toString() ?? '';
      _currencyGroupController.text = rule.currencyGroup?.toString() ?? '';
      _sampleSourceController.clear();
      _cachedSandboxKey = null;
      _cachedSandboxResult = null;
      _showGroupIndexFields =
          rule.amountGroup != null ||
          rule.discountGroup != null ||
          rule.merchantGroup != null ||
          rule.accountGroup != null ||
          rule.toAccountGroup != null ||
          rule.timeGroup != null ||
          rule.currencyGroup != null;
    });
  }

  int? _parseOptionalGroup(TextEditingController c) {
    final v = int.tryParse(c.text.trim());
    return (v != null && v > 0 && v <= 99) ? v : null;
  }

  CustomRegexExtractRule _buildDraftRule() {
    final id =
        _editingRuleId ??
        'regex_${DateTime.now().microsecondsSinceEpoch}_${_nonce++}';
    final curr = _currencyController.text.trim().toUpperCase();
    return CustomRegexExtractRule(
      id: id,
      name: _nameController.text.trim(),
      enabled: _editingEnabled,
      sourceFilter: _sourceController.text.trim(),
      pattern: _patternController.text.trim(),
      fixedRecordType: _fixedRecordType,
      defaultCurrency: curr.isEmpty ? 'CNY' : curr,
      amountGroup: _parseOptionalGroup(_amountGroupController),
      discountGroup: _parseOptionalGroup(_discountGroupController),
      merchantGroup: _parseOptionalGroup(_merchantGroupController),
      accountGroup: _parseOptionalGroup(_accountGroupController),
      toAccountGroup: _parseOptionalGroup(_toAccountGroupController),
      timeGroup: _parseOptionalGroup(_timeGroupController),
      currencyGroup: _parseOptionalGroup(_currencyGroupController),
    );
  }

  Future<void> _persistRules(List<CustomRegexExtractRule> nextRules) async {
    final service = await ref.read(autoBillServiceProvider.future);
    await service.saveCustomRegexRules(
      commandId: _commandIds.forPayload([
        'save-custom-regex',
        _nonce++,
        [for (final r in nextRules) r.toJson()],
      ]),
      rules: nextRules,
    );
  }

  Future<void> _saveCurrentRule(List<CustomRegexExtractRule> existing) async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final candidate = validateCustomRegexExtractRule(_buildDraftRule());
      final next = <CustomRegexExtractRule>[];
      var replaced = false;
      for (final r in existing) {
        if (r.id == _editingRuleId) {
          next.add(candidate);
          replaced = true;
        } else {
          next.add(r);
        }
      }
      if (!replaced) {
        if (next.length >= maxCustomRegexRuleCount) {
          throw const Failure(
            FailureCode.validation,
            '自定义正则提取规则最多可添加 $maxCustomRegexRuleCount 条',
          );
        }
        next.add(candidate);
      }
      await _persistRules(next);
      if (!mounted) return;
      setState(() {
        _editing = false;
        _editingRuleId = null;
      });
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _toggleRule(
    List<CustomRegexExtractRule> existing,
    CustomRegexExtractRule target,
    bool enabled,
  ) async {
    try {
      final next = [
        for (final r in existing)
          if (r.id == target.id) r.copyWith(enabled: enabled) else r,
      ];
      await _persistRules(next);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _deleteRule(
    List<CustomRegexExtractRule> existing,
    CustomRegexExtractRule target,
  ) async {
    final ok = await confirm(
      context,
      title: '删除自定义正则规则？',
      message: '删除后将不再按「${target.name}」提取通知文本。',
      ok: '删除',
    );
    if (!ok || !mounted) return;
    try {
      final next = [
        for (final r in existing)
          if (r.id != target.id) r,
      ];
      await _persistRules(next);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  static String _fixedTypeLabel(String raw) => switch (raw) {
    'expense' => '支出',
    'income' => '收入',
    'transfer' => '转账',
    _ => '自动判定',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final rulesAsync = ref.watch(customRegexRulesProvider);
    final rules = rulesAsync.value ?? const <CustomRegexExtractRule>[];
    final settings =
        ref.watch(autoBillSettingsProvider).value ?? const AutoBillSettings();

    if (_editing) {
      final draftRule = _buildDraftRule();
      final sampleText = _sampleController.text;
      final sampleSource = _sampleSourceController.text.trim();
      final hasSample = sampleText.trim().isNotEmpty;
      CustomRegexTestResult? testResult;
      if (hasSample) {
        final sandboxKey =
            '${draftRule.sourceFilter}\u0000${draftRule.pattern}\u0000'
            '${draftRule.fixedRecordType}\u0000${draftRule.defaultCurrency}\u0000'
            '${draftRule.amountGroup}\u0000${draftRule.discountGroup}\u0000'
            '${draftRule.merchantGroup}\u0000${draftRule.accountGroup}\u0000'
            '${draftRule.toAccountGroup}\u0000${draftRule.timeGroup}\u0000'
            '${draftRule.currencyGroup}\u0000${settings.captureStrictness.wireKey}\u0000'
            '${settings.excludedKeywords.join('\u0001')}\u0000'
            '$sampleSource\u0000$sampleText';
        if (_cachedSandboxKey == sandboxKey && _cachedSandboxResult != null) {
          testResult = _cachedSandboxResult;
        } else {
          testResult = testCustomRegexRule(
            draftRule,
            sampleText,
            sourceApp: sampleSource.isEmpty ? null : sampleSource,
            strictness: settings.captureStrictness,
            excludedKeywords: settings.excludedKeywords,
          );
          _cachedSandboxKey = sandboxKey;
          _cachedSandboxResult = testResult;
        }
      } else {
        _cachedSandboxKey = null;
        _cachedSandboxResult = null;
      }

      return AutomationAdaptivePanel(
        title: _editingRuleId == null ? '新增自定义正则规则' : '编辑自定义正则规则',
        onClose: _saving
            ? () {}
            : () => setState(() {
                _editing = false;
                _error = null;
              }),
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '快捷填入常用模板',
              style: theme.textTheme.labelMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var i = 0; i < _customRegexStarterTemplates.length; i++)
                  ActionChip(
                    key: Key('custom_regex_editor_template_$i'),
                    side: BorderSide.none,
                    visualDensity: VisualDensity.compact,
                    label: Text(_customRegexStarterTemplates[i].label),
                    onPressed: _saving
                        ? null
                        : () => _applyTemplateInEditor(
                            _customRegexStarterTemplates[i],
                          ),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('custom_regex_name_input'),
              controller: _nameController,
              enabled: !_saving,
              decoration: const InputDecoration(
                labelText: '规则名称',
                hintText: '如：村镇银行短信消费',
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const Key('custom_regex_source_input'),
              controller: _sourceController,
              enabled: !_saving,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: '来源过滤',
                hintText: '可选，如 短信 或应用包名，留空不限来源',
              ),
            ),
            const SizedBox(height: 10),
            Text(
              '收支方向',
              style: theme.textTheme.labelMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<String>(
                key: const Key('custom_regex_type_segment'),
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(
                    value: 'auto',
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('自动', maxLines: 1, softWrap: false),
                    ),
                  ),
                  ButtonSegment(
                    value: 'expense',
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('支出', maxLines: 1, softWrap: false),
                    ),
                  ),
                  ButtonSegment(
                    value: 'income',
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('收入', maxLines: 1, softWrap: false),
                    ),
                  ),
                  ButtonSegment(
                    value: 'transfer',
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('转账', maxLines: 1, softWrap: false),
                    ),
                  ),
                ],
                selected: {_fixedRecordType},
                onSelectionChanged: _saving
                    ? null
                    : (s) => setState(() => _fixedRecordType = s.first),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const Key('custom_regex_pattern_input'),
              controller: _patternController,
              enabled: !_saving,
              minLines: 2,
              maxLines: 4,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: '正则表达式',
                hintText: r'支持命名组 (?<amount>\d+\.\d{2})、merchant、account 等',
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '支持命名捕获组 amount、discount、merchant、account、toAccount、time、currency，也可展开下方序号映射。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: const Key('custom_regex_toggle_groups_button'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                onPressed: () => setState(
                  () => _showGroupIndexFields = !_showGroupIndexFields,
                ),
                icon: Icon(
                  _showGroupIndexFields
                      ? Icons.unfold_less_rounded
                      : Icons.unfold_more_rounded,
                  size: 18,
                ),
                label: Text(
                  _showGroupIndexFields ? '收起捕获组序号与默认币种' : '捕获组序号与默认币种',
                ),
              ),
            ),
            if (_showGroupIndexFields) ...[
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('custom_regex_currency_input'),
                      controller: _currencyController,
                      enabled: !_saving,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(
                        labelText: '默认币种',
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      key: const Key('custom_regex_amount_group_input'),
                      controller: _amountGroupController,
                      enabled: !_saving,
                      keyboardType: TextInputType.number,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(
                        labelText: '金额组号',
                        isDense: true,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('custom_regex_discount_group_input'),
                      controller: _discountGroupController,
                      enabled: !_saving,
                      keyboardType: TextInputType.number,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(
                        labelText: '优惠组号',
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      key: const Key('custom_regex_merchant_group_input'),
                      controller: _merchantGroupController,
                      enabled: !_saving,
                      keyboardType: TextInputType.number,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(
                        labelText: '商户组号',
                        isDense: true,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('custom_regex_account_group_input'),
                      controller: _accountGroupController,
                      enabled: !_saving,
                      keyboardType: TextInputType.number,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(
                        labelText: '账户组号',
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      key: const Key('custom_regex_to_account_group_input'),
                      controller: _toAccountGroupController,
                      enabled: !_saving,
                      keyboardType: TextInputType.number,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(
                        labelText: '转入组号',
                        isDense: true,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('custom_regex_time_group_input'),
                      controller: _timeGroupController,
                      enabled: !_saving,
                      keyboardType: TextInputType.number,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(
                        labelText: '时间组号',
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      key: const Key('custom_regex_currency_group_input'),
                      controller: _currencyGroupController,
                      enabled: !_saving,
                      keyboardType: TextInputType.number,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(
                        labelText: '币种组号',
                        isDense: true,
                      ),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            Container(
              key: const Key('custom_regex_sandbox_section'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: tallyNestedSurfaceColor(scheme),
                borderRadius: BorderRadius.circular(kTallyNestedRadius),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '实时样本文本试跑',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 8),
                  if (draftRule.sourceFilter.isNotEmpty) ...[
                    TextField(
                      key: const Key('custom_regex_sample_source_input'),
                      controller: _sampleSourceController,
                      minLines: 1,
                      maxLines: 1,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(
                        labelText: '模拟来源应用或包名',
                        hintText: '可选，如 com.company.canteen 或 短信',
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  TextField(
                    key: const Key('custom_regex_sample_input'),
                    controller: _sampleController,
                    minLines: 2,
                    maxLines: 3,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      labelText: '测试样本文本',
                      hintText: '粘贴一条真实通知或短信，实时预览提取字段',
                    ),
                  ),
                  if (testResult != null) ...[
                    const SizedBox(height: 10),
                    _CustomRegexSandboxResultBox(result: testResult),
                  ],
                ],
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: TextStyle(color: scheme.error)),
            ],
          ],
        ),
        actions: [
          TextButton(
            key: const Key('custom_regex_cancel_edit_button'),
            onPressed: _saving
                ? null
                : () => setState(() {
                    _editing = false;
                    _error = null;
                  }),
            child: const Text('返回列表'),
          ),
          FilledButton(
            key: const Key('custom_regex_save_button'),
            onPressed: _saving ? null : () => _saveCurrentRule(rules),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                _saving ? '保存中…' : '保存规则',
                maxLines: 1,
                softWrap: false,
              ),
            ),
          ),
        ],
      );
    }

    return AutomationAdaptivePanel(
      title: '自定义正则提取规则',
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '针对小众银行短信或内部餐卡通知自定义正则提取规则，置于内置通用规则之前优先匹配，并同步下发本机后台采集。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: TallySoftButton.icon(
              key: const Key('custom_regex_add_button'),
              onPressed: _startAdd,
              icon: const Icon(Icons.add, size: 18),
              label: const FittedBox(
                fit: BoxFit.scaleDown,
                child: Text('新增正则规则', maxLines: 1, softWrap: false),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Text(
            '一键基于模板创建',
            style: theme.textTheme.labelMedium?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (var i = 0; i < _customRegexStarterTemplates.length; i++)
                ActionChip(
                  key: Key('custom_regex_template_$i'),
                  side: BorderSide.none,
                  visualDensity: VisualDensity.compact,
                  avatar: const Icon(Icons.bolt_rounded, size: 16),
                  label: Text(_customRegexStarterTemplates[i].label),
                  onPressed: () =>
                      _startAdd(template: _customRegexStarterTemplates[i]),
                ),
            ],
          ),
          const SizedBox(height: 12),
          if (rules.isEmpty)
            const TallyEmptyState(
              key: Key('custom_regex_empty_state'),
              icon: Icons.code_rounded,
              title: '暂无自定义正则规则',
              subtitle: '内置引擎已覆盖主流支付与银行通知，遇到特殊格式可在此按需添加',
              padding: EdgeInsets.symmetric(horizontal: 16, vertical: 20),
            )
          else
            for (final rule in rules) ...[
              _TonalCard(
                key: Key('custom_regex_rule_${rule.id}'),
                margin: EdgeInsets.zero,
                child: InkWell(
                  borderRadius: BorderRadius.circular(kTallyCardRadius),
                  onTap: () => _startEdit(rule),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    rule.name,
                                    style: theme.textTheme.titleSmall?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 7,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: scheme.surfaceContainerHighest,
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: Text(
                                      _fixedTypeLabel(rule.fixedRecordType),
                                      style: theme.textTheme.labelSmall
                                          ?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ),
                                  if (rule.sourceFilter.trim().isNotEmpty)
                                    Text(
                                      '来源：${rule.sourceFilter.trim()}',
                                      style: theme.textTheme.labelSmall
                                          ?.copyWith(color: scheme.primary),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Text(
                                rule.pattern,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        SizedBox(
                          height: 32,
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Switch(
                              key: Key('custom_regex_toggle_${rule.id}'),
                              value: rule.enabled,
                              onChanged: (v) => _toggleRule(rules, rule, v),
                            ),
                          ),
                        ),
                        IconButton(
                          key: Key('custom_regex_edit_${rule.id}'),
                          visualDensity: VisualDensity.compact,
                          tooltip: '编辑',
                          onPressed: () => _startEdit(rule),
                          icon: const Icon(Icons.edit_outlined, size: 20),
                        ),
                        IconButton(
                          key: Key('custom_regex_delete_${rule.id}'),
                          visualDensity: VisualDensity.compact,
                          tooltip: '删除',
                          onPressed: () => _deleteRule(rules, rule),
                          icon: const Icon(Icons.delete_outline, size: 20),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
            ],
        ],
      ),
      actions: [
        FilledButton(
          key: const Key('custom_regex_sheet_done_button'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('完成'),
        ),
      ],
    );
  }
}

class _CustomRegexSandboxResultBox extends StatelessWidget {
  const _CustomRegexSandboxResultBox({required this.result});

  final CustomRegexTestResult result;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    if (!result.matched || result.parsed == null) {
      return Container(
        key: const Key('custom_regex_sandbox_result'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: scheme.errorContainer.withValues(alpha: 0.65),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          result.errorMessage ?? '未匹配样本文本',
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onErrorContainer,
          ),
        ),
      );
    }

    final p = result.parsed!;
    final curr = result.extractedCurrency ?? p.explicitCurrency ?? 'CNY';
    final sym = _currencySymbolForDraftCode(curr);
    final typeLabel = RecordType.names[p.recordType] ?? '支出';
    final discountLabel = p.discount != null && !p.discount!.isZero
        ? '$sym${p.discount!.decimal}'
        : '无';
    final merchantLabel = p.merchant.trim().isNotEmpty ? p.merchant : '未提取';
    final String accountLabel;
    if (p.recordType == RecordType.transfer) {
      accountLabel =
          '${p.accountHint1 ?? '待选转出'} → ${p.accountHint2 ?? '待选转入'}';
    } else {
      accountLabel = p.accountHint1 ?? '待匹配账户';
    }
    final timeLabel = formatDateTime(
      DateTime.fromMillisecondsSinceEpoch(p.recordTimeMs),
    );

    return Container(
      key: const Key('custom_regex_sandbox_result'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: scheme.primaryContainer.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '试跑匹配成功',
            style: theme.textTheme.labelMedium?.copyWith(
              color: scheme.onPrimaryContainer,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '类型：$typeLabel · 金额：$sym${p.money.decimal} · 优惠：$discountLabel',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onPrimaryContainer,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            '商户：$merchantLabel · 账户：$accountLabel',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onPrimaryContainer,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            '时间：$timeLabel',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onPrimaryContainer,
            ),
          ),
          if (!result.sourceMatched) ...[
            const SizedBox(height: 4),
            Text(
              '提示：当前样本或模拟来源未命中来源过滤条件，后台仅在来源匹配时采集',
              key: const Key('custom_regex_sandbox_source_warning'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.error,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 无边框柔和色调卡片（16dp 圆角）。
class _TonalCard extends StatelessWidget {
  const _TonalCard({
    super.key,
    this.margin = const EdgeInsets.symmetric(vertical: 4),
    required this.child,
  });

  final EdgeInsetsGeometry margin;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: margin,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: tallyCardColor(context),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyCardRadius),
      ),
      child: child,
    );
  }
}
