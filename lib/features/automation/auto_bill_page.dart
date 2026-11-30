import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/money.dart';
import '../../data/automation/ocr_service.dart';
import '../../data/db/database.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/auto_map_rules.dart';
import '../../domain/rules/ocr_bill_rules.dart';
import '../../domain/rules/smart_bill_nlp_rules.dart';
import '../../domain/rules/url_scheme_rules.dart' show parseUrlMoney;
import '../../platform/auto_bill_bridge.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'automation_providers.dart';
import 'ocr_ai_settings_page.dart';
import 'smart_quick_sheet.dart';

export 'ocr_ai_settings_page.dart' show showAutomationAdaptiveSheetOrDialog;

/// Unified Smart-Bill, OCR & Auto-Bookkeeping 3-Tab Hub (`F-020`, `F-021`):
/// - Tab 0 (`智能识账`): pluggable OCR/AI status header + colloquial/SMS/image
///   recognition (`SmartQuickContent`)
/// - Tab 1 (`自动记账` / `待确认账单`): adaptive 3-OS capture status & guide card, Android
///   prompt style / familiar-merchant gate settings, and pending bill inbox
/// - Tab 2 (`映射规则`): keyword mapping rule CRUD (`auto_map`) with per-rule
///   `allowAutoConfirm`
class AutoBillPage extends ConsumerStatefulWidget {
  const AutoBillPage({super.key, this.initialDraftId, this.initialTab});

  /// Optional draft ID passed from an `edit_draft` notification action.
  final int? initialDraftId;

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
  StreamSubscription<CapturedPaymentEvent>? _liveSub;

  bool _openedInitialDraft = false;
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
    final int initialIndex;
    if (widget.initialDraftId != null) {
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
      unawaited(_pullCapturedEvents());
      _subscribeLiveEvents();
    });
  }

  @override
  void didUpdateWidget(covariant AutoBillPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialDraftId != null &&
        widget.initialDraftId != oldWidget.initialDraftId) {
      _openedInitialDraft = false;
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
    if (state == AppLifecycleState.resumed) {
      unawaited(_pullCapturedEvents());
    }
  }

  void _subscribeLiveEvents() {
    final bridge = ref.read(autoBillBridgeProvider);
    _liveSub = bridge.onCapturedEvent.listen((event) async {
      if (!mounted) return;
      try {
        final service = await ref.read(autoBillServiceProvider.future);
        await service.ingestCapturedEvent(event, index: _nonce++);
      } catch (_) {
        // Non-payment capture noise is safely ignored.
      }
    });
  }

  Future<void> _pullCapturedEvents() async {
    try {
      final service = await ref.read(autoBillServiceProvider.future);
      await service.consumeAndExecutePendingPromptActions();
      await service.ingestCapturedEvents();
      await service.syncNativeConfig();
    } catch (_) {
      // Non-blocking: permission providers must still refresh in finally.
    } finally {
      if (mounted) {
        ref
          ..invalidate(accessibilityStatusProvider)
          ..invalidate(notificationListenerStatusProvider)
          ..invalidate(overlayPermissionStatusProvider);
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _firstDraftSnapshotSub?.close();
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

  Future<void> _openEditConfirmDialog(
    AutoBillDraft draft,
    List<RecordCategory> categories,
    List<Asset> assets,
  ) async {
    if (draft.id == null) return;
    final confirmed = await showAutomationAdaptiveSheetOrDialog<bool>(
      context,
      panelKey: const Key('auto_bill_confirm_draft_dialog'),
      builder: (_) => _ConfirmDraftPanel(
        draft: draft,
        categories: categories,
        assets: assets,
      ),
    );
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
    final categories =
        ref.watch(categoriesProvider(bookId)).value ?? const <RecordCategory>[];
    final assets = ref.watch(assetsProvider).value ?? const <Asset>[];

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

    if (!_openedInitialDraft &&
        widget.initialDraftId != null &&
        draftsAsync.hasValue) {
      final target = draftsAsync.value!
          .where((d) => d.id == widget.initialDraftId)
          .firstOrNull;
      if (target != null) {
        _openedInitialDraft = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            unawaited(
              _openEditConfirmDialog(target, categories, fundingAssets),
            );
          }
        });
      }
    }

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = ModalRoute.of(context) is PopupRoute;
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

    Widget buildTopPlatformHeader() {
      if (isDesktop) {
        return _DesktopAutoBillBanner(
          onGoSmartTab: () {
            _userChangedTab = true;
            _tabController.animateTo(0);
          },
        );
      }
      if (isIosMobile) {
        return _IosAutoBillCard(
          statusLabel: accStatus.statusLabel,
          onOpenGuide: _showIosShortcutsGuideDialog,
        );
      }
      if (isOhos) {
        return _OhosAutoBillCard(statusLabel: accStatus.statusLabel);
      }
      return _AndroidAutoBillStatusCard(
        accessibilityStatus: accStatus,
        notificationStatus: notifStatus,
        onOpenAccessibilitySettings: _openSystemAccessibilitySettings,
        onOpenNotificationSettings: _openSystemNotificationSettings,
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
            accessibilitySupported: accessibilitySupported,
            showAndroidPromptSettings: isAndroidCaptureCapable,
            settings: settings,
            overlayStatus: overlayStatus,
            categories: categories,
            assets: fundingAssets,
            onSaveSettings: _saveSettings,
            onOpenOverlaySettings: _openSystemOverlaySettings,
            onConfirmAll: _confirmAllDrafts,
            onClearAll: _clearAllDrafts,
            onQuickConfirm: _quickConfirmDraft,
            onEditConfirm: (d) =>
                _openEditConfirmDialog(d, categories, fundingAssets),
            onDelete: _deleteDraft,
          ),
          _RulesTabView(
            rulesAsync: rulesAsync,
            categories: categories,
            assets: fundingAssets,
            onAddRule: () => _openRuleDialog(
              categories: categories,
              assets: fundingAssets,
              currentBookId: bookId,
            ),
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
          leading: isPopupModal ? const CloseButton() : null,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text('智能识账与自动记账'),
          ),
          actions: [
            IconButton(
              key: const Key('auto_bill_refresh_status_button'),
              tooltip: '刷新状态与待确认账单',
              onPressed: _pullCapturedEvents,
              icon: const Icon(Icons.refresh),
            ),
          ],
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
  const _DesktopAutoBillBanner({required this.onGoSmartTab});

  final VoidCallback onGoSmartTab;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return _TonalCard(
      key: const Key('auto_bill_desktop_banner'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Icon(Icons.auto_awesome_outlined, size: 22, color: scheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                '可在「智能识账」页签输入口语、粘贴银行短信或微信/支付宝通知解析，也可在此核对手机端同步过来的待确认账单。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(width: 12),
            TallySoftButton.icon(
              key: const Key('auto_bill_desktop_paste_button'),
              compact: true,
              onPressed: onGoSmartTab,
              icon: const Icon(Icons.auto_awesome_outlined, size: 17),
              label: const Text('去智能识账'),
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

class _AndroidAutoBillStatusCard extends StatelessWidget {
  const _AndroidAutoBillStatusCard({
    required this.accessibilityStatus,
    required this.notificationStatus,
    required this.onOpenAccessibilitySettings,
    required this.onOpenNotificationSettings,
  });

  final AccessibilityBridgeStatus accessibilityStatus;
  final AutoBillPermissionStatus notificationStatus;
  final VoidCallback onOpenAccessibilitySettings;
  final VoidCallback onOpenNotificationSettings;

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
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                const Icon(Icons.notifications_active_outlined, size: 20),
                const SizedBox(width: 10),
                Expanded(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '通知栏监听（推荐）',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Container(
                        key: const Key('auto_bill_notif_status_badge'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: notifBg,
                          borderRadius: BorderRadius.circular(12),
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
                ),
                if (notificationStatus.supported) ...[
                  const SizedBox(width: 8),
                  TallySoftButton(
                    key: const Key('auto_bill_open_notif_settings_button'),
                    compact: true,
                    onPressed: onOpenNotificationSettings,
                    child: Text(notificationStatus.enabled ? '设置' : '去开启'),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                const Icon(Icons.accessibility_new, size: 20),
                const SizedBox(width: 10),
                Expanded(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '无障碍支付识别',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Container(
                        key: const Key('auto_bill_status_badge'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: accBg,
                          borderRadius: BorderRadius.circular(12),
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
                ),
                if (accessibilityStatus.supported) ...[
                  const SizedBox(width: 8),
                  TallySoftButton(
                    key: const Key('auto_bill_open_settings_button'),
                    compact: true,
                    onPressed: onOpenAccessibilitySettings,
                    child: Text(accessibilityStatus.enabled ? '设置' : '去开启'),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '双通道本机离线提取支付通知与结果页，15 秒内跨通道自动合并防重，零数据上传。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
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
  });

  final String statusLabel;
  final VoidCallback onOpenGuide;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return _TonalCard(
      key: const Key('auto_bill_ios_shortcuts_card'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          children: [
            Icon(Icons.bolt_rounded, color: scheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        'iOS 快捷指令一键识账',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Container(
                        key: const Key('auto_bill_status_badge'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(12),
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
                  const SizedBox(height: 4),
                  Text(
                    '轻点背面两下 / 操作按钮 / 收到银行短信自动运行，调用内置“帐屿”动作块一步识账（支持免费自签与巨魔）。',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            TallySoftButton(
              key: const Key('auto_bill_ios_guide_button'),
              compact: true,
              onPressed: onOpenGuide,
              child: const Text('绑定向导'),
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
  const _OhosAutoBillCard({required this.statusLabel});

  final String statusLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return _TonalCard(
      key: const Key('auto_bill_status_card'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.accessibility_new, size: 20),
                const SizedBox(width: 10),
                Expanded(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '后台屏幕抓取',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Container(
                        key: const Key('auto_bill_status_badge'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(12),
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
              ],
            ),
            const SizedBox(height: 8),
            Container(
              key: const Key('auto_bill_ohos_guide_strip'),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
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

class _AutoBillStrategySettingsCard extends StatelessWidget {
  const _AutoBillStrategySettingsCard({
    required this.showAndroidPromptSettings,
    required this.settings,
    required this.overlayStatus,
    required this.onSaveSettings,
    required this.onOpenOverlaySettings,
  });

  final bool showAndroidPromptSettings;
  final AutoBillSettings settings;
  final AutoBillPermissionStatus overlayStatus;
  final ValueChanged<AutoBillSettings> onSaveSettings;
  final VoidCallback onOpenOverlaySettings;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final showOverlayWarning =
        showAndroidPromptSettings &&
        settings.promptMode == AutoBillPromptMode.overlay &&
        !overlayStatus.enabled;

    return _TonalCard(
      key: const Key('auto_bill_settings_card'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '自动记账策略设置',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            if (showAndroidPromptSettings) ...[
              const SizedBox(height: 8),
              Text(
                '捕获后即时提醒方式',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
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
                        child: Text('底部悬浮窗', maxLines: 1, softWrap: false),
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
                  onSelectionChanged: (s) =>
                      onSaveSettings(settings.copyWith(promptMode: s.first)),
                ),
              ),
              if (showOverlayWarning) ...[
                const SizedBox(height: 8),
                Container(
                  key: const Key('auto_bill_overlay_warning'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.tertiaryContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.info_outline,
                        size: 16,
                        color: scheme.onTertiaryContainer,
                      ),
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
                        key: const Key(
                          'auto_bill_open_overlay_settings_button',
                        ),
                        compact: true,
                        onPressed: onOpenOverlaySettings,
                        child: const Text('授权悬浮窗'),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 4),
            ],
            const SizedBox(height: 8),
            Text(
              '识别过滤强度',
              style: theme.textTheme.labelMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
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
                        child: Text(mode.label, maxLines: 1, softWrap: false),
                      ),
                    ),
                ],
                selected: {settings.captureStrictness},
                onSelectionChanged: (s) => onSaveSettings(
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
            const SizedBox(height: 4),
            SwitchListTile(
              key: const Key('auto_bill_auto_confirm_switch'),
              contentPadding: EdgeInsets.zero,
              title: const Text('熟店规则自动直接入账'),
              subtitle: const Text('分类 + 账户双齐全且规则允许时免确认入账，通知支持一键撤销'),
              value: settings.autoConfirmMatchedRules,
              onChanged: (v) =>
                  onSaveSettings(settings.copyWith(autoConfirmMatchedRules: v)),
            ),
            SwitchListTile(
              key: const Key('auto_bill_home_banner_switch'),
              contentPadding: EdgeInsets.zero,
              title: const Text('首页显示待确认提醒横条'),
              subtitle: const Text('有待确认账单时在明细列表顶部展示快捷入口'),
              value: settings.showHomeDraftBanner,
              onChanged: (v) =>
                  onSaveSettings(settings.copyWith(showHomeDraftBanner: v)),
            ),
          ],
        ),
      ),
    );
  }
}

class _DraftsTabView extends StatelessWidget {
  const _DraftsTabView({
    required this.platformHeader,
    required this.draftsAsync,
    required this.accessibilitySupported,
    required this.showAndroidPromptSettings,
    required this.settings,
    required this.overlayStatus,
    required this.categories,
    required this.assets,
    required this.onSaveSettings,
    required this.onOpenOverlaySettings,
    required this.onConfirmAll,
    required this.onClearAll,
    required this.onQuickConfirm,
    required this.onEditConfirm,
    required this.onDelete,
  });

  final Widget platformHeader;
  final AsyncValue<List<AutoBillDraft>> draftsAsync;
  final bool accessibilitySupported;
  final bool showAndroidPromptSettings;
  final AutoBillSettings settings;
  final AutoBillPermissionStatus overlayStatus;
  final List<RecordCategory> categories;
  final List<Asset> assets;
  final ValueChanged<AutoBillSettings> onSaveSettings;
  final VoidCallback onOpenOverlaySettings;
  final ValueChanged<List<AutoBillDraft>> onConfirmAll;
  final VoidCallback onClearAll;
  final ValueChanged<AutoBillDraft> onQuickConfirm;
  final ValueChanged<AutoBillDraft> onEditConfirm;
  final ValueChanged<AutoBillDraft> onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (draftsAsync.hasError) {
      return ErrorView(draftsAsync.error!);
    }

    final catMap = {for (final c in categories) c.id: c.name};
    final assetMap = {for (final a in assets) a.id: a.name};
    final drafts = draftsAsync.value;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        platformHeader,
        const SizedBox(height: 12),
        _AutoBillStrategySettingsCard(
          showAndroidPromptSettings: showAndroidPromptSettings,
          settings: settings,
          overlayStatus: overlayStatus,
          onSaveSettings: onSaveSettings,
          onOpenOverlaySettings: onOpenOverlaySettings,
        ),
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
            const SizedBox(height: 12),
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
              _TonalCard(
                key: Key('auto_bill_draft_${draft.id}'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Wrap(
                              spacing: 8,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Chip(
                                  label: Text(draft.displayApp),
                                  visualDensity: VisualDensity.compact,
                                ),
                                Text(
                                  RecordType.names[draft.recordType] ?? '支出',
                                  style: theme.textTheme.labelMedium,
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '¥${draft.money.decimal}',
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                      if (draft.primaryRemark.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          draft.primaryRemark,
                          style: theme.textTheme.bodyMedium,
                        ),
                      ],
                      const SizedBox(height: 4),
                      Text(
                        [
                          formatDateTime(
                            DateTime.fromMillisecondsSinceEpoch(
                              draft.recordTimeMs,
                            ),
                          ),
                          if (draft.categoryId != null &&
                              catMap[draft.categoryId] != null)
                            '分类：${catMap[draft.categoryId]}'
                          else if (draft.categoryHint != null)
                            '识别分类：${draft.categoryHint}',
                          if (draft.assetId != null &&
                              assetMap[draft.assetId] != null)
                            '账户：${assetMap[draft.assetId]}'
                          else if (draft.accountHint1 != null)
                            '识别账户：${draft.accountHint1}',
                        ].join(' · '),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.outline,
                        ),
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: Wrap(
                          alignment: WrapAlignment.end,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 4,
                          runSpacing: 4,
                          children: [
                            TextButton(
                              key: Key('auto_bill_delete_draft_${draft.id}'),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                ),
                              ),
                              onPressed: () => onDelete(draft),
                              child: const Text('忽略'),
                            ),
                            TextButton(
                              key: Key('auto_bill_edit_confirm_${draft.id}'),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                ),
                              ),
                              onPressed: () => onEditConfirm(draft),
                              child: const Text('编辑入账'),
                            ),
                            TallySoftButton(
                              key: Key('auto_bill_quick_confirm_${draft.id}'),
                              compact: true,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                              onPressed: () => onQuickConfirm(draft),
                              child: const Text('确认入账'),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
            ],
        ],
      ],
    );
  }
}

class _RulesTabView extends StatelessWidget {
  const _RulesTabView({
    required this.rulesAsync,
    required this.categories,
    required this.assets,
    required this.onAddRule,
    required this.onEditRule,
    required this.onDeleteRule,
  });

  final AsyncValue<List<AutoMapRule>> rulesAsync;
  final List<RecordCategory> categories;
  final List<Asset> assets;
  final VoidCallback onAddRule;
  final ValueChanged<AutoMapRule> onEditRule;
  final ValueChanged<AutoMapRule> onDeleteRule;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return asyncBody(rulesAsync, (rules) {
      final catMap = {for (final c in categories) c.id: c.name};
      final assetMap = {for (final a in assets) a.id: a.name};

      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TallyFormCard(
            title: '关键词自动映射',
            subtitle: '按关键词长度优先匹配商户名、卡号后四位或支付渠道，满足分类与账户双齐全时可开启熟店自动入账。',
            children: [
              SizedBox(
                width: double.infinity,
                child: TallySoftButton.icon(
                  key: const Key('auto_bill_add_rule_button'),
                  onPressed: onAddRule,
                  icon: const Icon(Icons.add, size: 18),
                  label: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('新增映射规则', maxLines: 1, softWrap: false),
                  ),
                ),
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
                  final hasBothTargets =
                      rule.info.mapCategoryId != null &&
                      rule.info.mapAssetId != null;
                  final autoReady =
                      rule.info.allowAutoConfirm && hasBothTargets;
                  final badgeLabel = !rule.info.allowAutoConfirm
                      ? '仅预填待确认（已禁自动入账）'
                      : (hasBothTargets ? '具备熟店自动入账资格' : '仅预填待确认（需补齐分类+账户）');
                  final badgeBg = autoReady
                      ? scheme.primaryContainer
                      : scheme.surfaceContainerHighest;
                  final badgeFg = autoReady
                      ? scheme.onPrimaryContainer
                      : scheme.onSurfaceVariant;

                  return _TonalCard(
                    key: Key('auto_bill_rule_${rule.id}'),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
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
                                        borderRadius: BorderRadius.circular(10),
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
                                    if (rule.info.recordType != null)
                                      '类型：${RecordType.names[rule.info.recordType] ?? '支出'}',
                                    if (rule.info.mapCategoryId != null)
                                      '分类：${catMap[rule.info.mapCategoryId] ?? '#${rule.info.mapCategoryId}'}',
                                    if (rule.info.mapAssetId != null)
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
    _remarkController = TextEditingController(text: initialRemark);
    _ruleKeywordController = TextEditingController(text: initialRemark);
    _learnRule = false;
  }

  @override
  void dispose() {
    _amountController.dispose();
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
      final dirCategories = categories
          .where((c) => !c.isHide && c.type == wantCatType)
          .toList(growable: false);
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
    final wantCatType = _recordType == RecordType.income
        ? RecordType.income
        : RecordType.expense;
    final dirCategories = categories
        .where((c) => !c.isHide && c.type == wantCatType)
        .toList(growable: false);
    final validCatId = dirCategories.any((c) => c.id == _categoryId)
        ? _categoryId
        : dirCategories.firstOrNull?.id;
    final validAssetId = fundingAssets.any((a) => a.id == _assetId)
        ? _assetId
        : null;
    final validToAssetId = fundingAssets.any((a) => a.id == _toAssetId)
        ? _toAssetId
        : null;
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
            decoration: const InputDecoration(labelText: '金额（元）'),
          ),
          const SizedBox(height: 12),
          if (_recordType != RecordType.transfer)
            LayoutBuilder(
              builder: (context, constraints) {
                final catSelect = TallySelectField<int>(
                  label: '分类',
                  value: validCatId,
                  enabled: !_saving,
                  options: [
                    for (final c in dirCategories)
                      TallySelectOption<int>(value: c.id, label: c.name),
                  ],
                  onChanged: (v) => setState(() => _categoryId = v),
                );
                final assetSelect = TallySelectField<int?>(
                  label: '资金账户',
                  value: validAssetId,
                  enabled: !_saving,
                  options: [
                    const TallySelectOption<int?>(value: null, label: '不选择账户'),
                    for (final a in fundingAssets)
                      TallySelectOption<int?>(value: a.id, label: a.name),
                  ],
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
            TallySelectField<int?>(
              label: '转出账户',
              value: validAssetId,
              enabled: !_saving,
              options: [
                for (final a in fundingAssets)
                  TallySelectOption<int?>(value: a.id, label: a.name),
              ],
              onChanged: (v) => setState(() => _assetId = v),
            ),
            const SizedBox(height: 12),
            TallySelectField<int?>(
              label: '转入账户',
              value: validToAssetId,
              enabled: !_saving,
              options: [
                for (final a in fundingAssets)
                  TallySelectOption<int?>(value: a.id, label: a.name),
              ],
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
    _recordType = existing?.info.recordType ?? RecordType.expense;
    _categoryId = existing?.info.mapCategoryId;
    _assetId = existing?.info.mapAssetId;
    _allowAutoConfirm = existing?.info.allowAutoConfirm ?? true;
  }

  @override
  void dispose() {
    _keyController.dispose();
    _remarkController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final wantCatType = _recordType == RecordType.income
          ? RecordType.income
          : RecordType.expense;
      final visibleCats = widget.categories
          .where((c) => !c.isHide && c.type == wantCatType)
          .toList(growable: false);
      final validCatId = visibleCats.any((c) => c.id == _categoryId)
          ? _categoryId
          : null;
      final validAssetId = widget.assets.any((a) => a.id == _assetId)
          ? _assetId
          : null;
      final info = AutoMapInfo(
        raw: widget.existing?.info.raw,
        recordType: _recordType,
        mapCategoryId: validCatId,
        mapAssetId: validAssetId,
        bookId: widget.currentBookId,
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
    final wantCatType = _recordType == RecordType.income
        ? RecordType.income
        : RecordType.expense;
    final visibleCats = widget.categories
        .where((c) => !c.isHide && c.type == wantCatType)
        .toList(growable: false);
    final validCatId = visibleCats.any((c) => c.id == _categoryId)
        ? _categoryId
        : null;
    final validAssetId = widget.assets.any((a) => a.id == _assetId)
        ? _assetId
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
              ],
              selected: {_recordType ?? RecordType.expense},
              onSelectionChanged: _saving
                  ? null
                  : (s) => setState(() => _recordType = s.first),
            ),
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, constraints) {
              final catSelect = TallySelectField<int?>(
                key: const Key('auto_bill_rule_category_dropdown'),
                label: '映射分类',
                value: validCatId,
                enabled: !_saving,
                options: [
                  const TallySelectOption<int?>(value: null, label: '不指定分类'),
                  for (final c in visibleCats)
                    TallySelectOption<int?>(value: c.id, label: c.name),
                ],
                onChanged: (v) => setState(() => _categoryId = v),
              );
              final assetSelect = TallySelectField<int?>(
                key: const Key('auto_bill_rule_asset_dropdown'),
                label: '映射资金账户',
                value: validAssetId,
                enabled: !_saving,
                options: [
                  const TallySelectOption<int?>(value: null, label: '不指定账户'),
                  for (final a in widget.assets)
                    TallySelectOption<int?>(value: a.id, label: a.name),
                ],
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
          ),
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
