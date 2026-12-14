import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart';
import '../../domain/rules/currency_rates.dart';
import '../../domain/rules/debt_rules.dart' show LoanInfo;
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../debt/debt_detail_page.dart';
import '../debt/debt_editor_page.dart';
import '../debt/debt_page.dart';
import '../installment/installment_page.dart';
import '../records/record_editor_page.dart';
import '../savings/savings_deposit_hub_page.dart';
import '../stats/asset_trend_page.dart';
import 'archived_assets_sheet.dart';
import 'asset_detail_page.dart' show AssetDetailPage, creditBalanceLabel;
import 'asset_editor_page.dart';
import 'credit_providers.dart';

export '../../app/providers.dart'
    show assetListDisplayPrefsProvider, saveAssetListDisplayPrefs;

const _uuid = Uuid();

String _assetGroupTitle(String groupKey) => switch (groupKey) {
  'normal' => '资金账户',
  'credit' => '信用账户',
  'debts' => '借入 / 借出',
  'deposits' => '押金',
  _ => groupKey,
};

bool _isDepositAsset(Asset a) {
  if (a.type != AssetType.debt || a.subType != AssetType.debtLend) {
    return false;
  }
  try {
    return LoanInfo.parse(a.loanInfo).isDeposit;
  } on Object {
    return false;
  }
}

OverviewAccount _overviewAccountOf(Asset a) => OverviewAccount(
  id: a.id,
  type: a.type,
  subType: a.subType,
  balanceMinor: a.balanceMinor,
  isEffectiveAsset: a.isEffectiveAsset,
  status: a.status,
  currency: a.currency,
  creditInfo: a.creditInfo,
);

Color _tonalCardColor(ThemeData theme) {
  final scheme = theme.colorScheme;
  return theme.brightness == Brightness.dark
      ? scheme.surfaceContainerLow
      : Color.lerp(scheme.surfaceContainerLow, scheme.surfaceContainer, 0.55)!;
}

/// Accounts of the current book with the net-worth summary
/// (docs/modules/asset-overview.md).
class AssetsPage extends ConsumerStatefulWidget {
  const AssetsPage({
    super.key,
    this.pickCustomImageBytes,
    this.standaloneManagement = false,
  });

  /// Optional image bytes provider override (used by widget tests to avoid
  /// platform file dialogs).
  final Future<Uint8List?> Function()? pickCustomImageBytes;

  /// True when pushed as a standalone Account Management view (e.g. `/assets/manage`
  /// from `RecordEditorPage`) rather than the shell's `/assets` tab.
  final bool standaloneManagement;

  @override
  ConsumerState<AssetsPage> createState() => _AssetsPageState();
}

class _AssetsPageState extends ConsumerState<AssetsPage> {
  bool? _optimisticHidden;
  AssetListDisplayPrefs? _optimisticDisplayPrefs;
  int? _selectedAssetId;
  bool _isGroupReorderMode = false;
  ModalRoute<dynamic>? _modalRoute;
  bool _tickerEnabled = true;
  final Map<String, List<int>> _optimisticOrderByGroup = <String, List<int>>{};
  final Set<String> _expandedZeroGroups = <String>{};

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _modalRoute = ModalRoute.of(context);
    _tickerEnabled = TickerMode.valuesOf(context).enabled;
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    super.dispose();
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (!mounted || !_isGroupReorderMode || !_tickerEnabled) return false;
    if (event is! KeyDownEvent) return false;
    if (event.logicalKey != LogicalKeyboardKey.escape) return false;
    if (_modalRoute != null && !_modalRoute!.isCurrent) return false;
    setState(() => _isGroupReorderMode = false);
    return true;
  }

  void _enterGroupReorderMode({required bool isDesktop}) {
    if (_isGroupReorderMode) return;
    if (!isDesktop) {
      HapticFeedback.mediumImpact();
    }
    setState(() => _isGroupReorderMode = true);
  }

  void _exitGroupReorderMode({bool haptic = false}) {
    if (!_isGroupReorderMode) return;
    if (haptic) {
      HapticFeedback.lightImpact();
    }
    setState(() => _isGroupReorderMode = false);
  }

  Future<void> _reorderAssetGroups(
    AssetListDisplayPrefs prefs,
    List<String> visibleGroupKeys,
    int oldIndex,
    int newIndex,
  ) async {
    if (oldIndex < 0 ||
        oldIndex >= visibleGroupKeys.length ||
        newIndex < 0 ||
        newIndex >= visibleGroupKeys.length ||
        oldIndex == newIndex) {
      return;
    }
    final reorderedVisible = List<String>.of(visibleGroupKeys);
    final moved = reorderedVisible.removeAt(oldIndex);
    reorderedVisible.insert(newIndex, moved);
    final visibleSet = visibleGroupKeys.toSet();
    var visibleCursor = 0;
    final nextOrder = <String>[
      for (final key in prefs.groupOrder)
        if (visibleSet.contains(key))
          reorderedVisible[visibleCursor++]
        else
          key,
    ];
    await _updateDisplayPrefs(prefs.copyWith(groupOrder: nextOrder));
  }

  Future<void> _toggleHidden(bool nextHidden) async {
    setState(() => _optimisticHidden = nextHidden);
    try {
      final svc = await ref.read(appSettingsServiceProvider.future);
      final latest = await svc.getSettings();
      await svc.saveSettings(
        commandId: _uuid.v4(),
        settings: latest.copyWith(hideAssetMoney: nextHidden),
      );
      unawaited(syncDesktopWidgetsBestEffort(ref));
    } catch (e) {
      if (!mounted) return;
      setState(() => _optimisticHidden = null);
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _updateDisplayPrefs(AssetListDisplayPrefs nextPrefs) async {
    setState(() {
      _optimisticDisplayPrefs = nextPrefs;
      if (!nextPrefs.collapseZeroBalanceAssets) {
        _expandedZeroGroups.clear();
      }
    });
    try {
      final db = await ref.read(databaseProvider.future);
      await saveAssetListDisplayPrefs(db, nextPrefs);
    } catch (e) {
      if (!mounted) return;
      setState(() => _optimisticDisplayPrefs = null);
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _openDisplaySettingsSheet(BuildContext context) {
    return showTallyAdaptiveSheetOrDialog<void>(
      context: context,
      maxDialogWidth: 480,
      maxDialogHeight: 680,
      builder: (_) =>
          _AssetDisplaySettingsPanel(onSavePrefs: _updateDisplayPrefs),
    );
  }

  List<Asset> _applyOptimisticOrder(String groupKey, List<Asset> raw) {
    final opt = _optimisticOrderByGroup[groupKey];
    if (opt == null || opt.length != raw.length) return raw;
    final byId = <int, Asset>{for (final a in raw) a.id: a};
    for (final id in opt) {
      if (!byId.containsKey(id)) return raw;
    }
    var matchesDb = true;
    for (var i = 0; i < raw.length; i++) {
      if (raw[i].id != opt[i]) {
        matchesDb = false;
        break;
      }
    }
    if (matchesDb) return raw;
    return <Asset>[for (final id in opt) byId[id]!];
  }

  Future<void> _reorderGroup(
    String groupKey,
    List<Asset> fullGroup,
    List<Asset> visibleGroup,
    int oldIndex,
    int newIndex,
  ) async {
    if (oldIndex < 0 ||
        oldIndex >= visibleGroup.length ||
        newIndex < 0 ||
        newIndex >= visibleGroup.length ||
        oldIndex == newIndex) {
      return;
    }
    final reorderedVisible = List<Asset>.of(visibleGroup);
    final moved = reorderedVisible.removeAt(oldIndex);
    reorderedVisible.insert(newIndex, moved);
    final visibleIdSet = <int>{for (final a in visibleGroup) a.id};
    var visibleCursor = 0;
    final updatedFull = <Asset>[
      for (final a in fullGroup)
        if (visibleIdSet.contains(a.id))
          reorderedVisible[visibleCursor++]
        else
          a,
    ];
    final orderedIds = <int>[for (final a in updatedFull) a.id];
    setState(() => _optimisticOrderByGroup[groupKey] = orderedIds);
    try {
      final service = await ref.read(ledgerServiceProvider.future);
      await service.reorderAssets(
        commandId: _uuid.v4(),
        orderedAssetIds: orderedIds,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _optimisticOrderByGroup.remove(groupKey));
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  bool get _hasPageRouteRouter =>
      GoRouter.maybeOf(context) != null &&
      ModalRoute.of(context)?.settings is Page;

  bool get _isDesktopPopupModal =>
      DesktopAdaptive.useCenteredModalDialog(context) &&
      isActivePopupModalRoute(context);

  Future<void> _openCreateAsset({int? initialType}) {
    if (!_isDesktopPopupModal && _hasPageRouteRouter) {
      final path = initialType == null
          ? '/assets/new'
          : '/assets/new?type=$initialType';
      return context.push<void>(path);
    }
    return pushDesktopModalOrMaterialRoute<void>(
      context,
      child: AssetEditorPage(initialType: initialType),
    );
  }

  Future<void> _openEditAsset(int assetId) {
    if (!_isDesktopPopupModal && _hasPageRouteRouter) {
      return context.push<void>('/assets/$assetId/edit');
    }
    return pushDesktopModalOrMaterialRoute<void>(
      context,
      child: AssetEditorPage(assetId: assetId),
    );
  }

  Future<void> _openEditDebt(int debtId) {
    if (!_isDesktopPopupModal && _hasPageRouteRouter) {
      return context.push<void>('/debts/$debtId/edit');
    }
    return pushDesktopModalOrMaterialRoute<void>(
      context,
      child: DebtEditorPage(debtId: debtId),
    );
  }

  Future<void> _pushFullPageOrModal(
    String path,
    Widget Function() fallbackBuilder, {
    double maxWidth = 860,
    double maxHeight = 740,
  }) {
    if (!_isDesktopPopupModal && _hasPageRouteRouter) {
      return context.push<void>(path);
    }
    return pushDesktopModalOrMaterialRoute<void>(
      context,
      maxWidth: maxWidth,
      maxHeight: maxHeight,
      child: fallbackBuilder(),
    );
  }

  Future<void> _customizeAssetIcon(Asset asset) async {
    final picked = await showAssetVisualPicker(
      context,
      initialIcon: asset.icon.isEmpty ? null : asset.icon,
      initialColor: asset.color,
      assetType: asset.type,
      subType: asset.subType,
      previewName: asset.name,
      pickCustomImageBytes: widget.pickCustomImageBytes,
    );
    if (picked == null || !mounted) return;
    try {
      final service = await ref.read(ledgerServiceProvider.future);
      final counted = asset.type == AssetType.debt
          ? asset.isEffectiveAsset == 0
          : asset.isEffectiveAsset == 1;
      await service.updateAsset(
        commandId: _uuid.v4(),
        assetId: asset.id,
        name: asset.name,
        icon: picked.icon,
        color: picked.colorHex,
        subType: asset.subType,
        remark: asset.remark,
        groupName: asset.groupName,
        currency: asset.currency,
        countedInNetWorth: counted,
        creditInfo: asset.creditInfo,
        extraInfo: asset.extraInfo,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final assets = ref.watch(bookAssetsProvider);
    final overview = ref.watch(assetOverviewProvider).value;
    final currencies = ref.watch(currenciesProvider).value ?? const [];
    final settings = ref.watch(appSettingsProvider).value;
    final streamPrefs = ref.watch(assetListDisplayPrefsProvider).value;

    if (_optimisticHidden != null &&
        settings?.hideAssetMoney == _optimisticHidden) {
      _optimisticHidden = null;
    }
    if (_optimisticDisplayPrefs != null &&
        streamPrefs == _optimisticDisplayPrefs) {
      _optimisticDisplayPrefs = null;
    }

    final hidden = _optimisticHidden ?? (settings?.hideAssetMoney ?? false);
    final prefs =
        _optimisticDisplayPrefs ??
        streamPrefs ??
        AssetListDisplayPrefs.defaults;

    final theme = Theme.of(context);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isExpandedDesktop = DesktopAdaptive.isExpandedDesktop(context);
    final isPopupModal =
        DesktopAdaptive.useCenteredModalDialog(context) &&
        isActivePopupModalRoute(context);
    final showModalCloseButton = isCenteredModalPopupRoute(context);
    final isManagementMode = widget.standaloneManagement || isPopupModal;
    final useMasterDetail = isExpandedDesktop && !isManagementMode;

    final overviewAccountsForMask = (assets.value ?? const <Asset>[]).map(
      _overviewAccountOf,
    );
    final headerHidden = shouldMaskAssetOverviewSummary(
      accounts: overviewAccountsForMask,
      hideAssetMoney: hidden,
      hideOverviewHeader: prefs.hideOverviewHeader,
      hiddenAmountAssetIds: prefs.hiddenAmountAssetIds,
    );

    String showHeaderVal(BigInt v) => headerHidden ? '***' : formatMinor(v);
    Widget cell(String label, BigInt? v, Key key) => Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Column(
          children: [
            Text(
              label,
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 4),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                v == null ? '' : showHeaderVal(v),
                key: key,
                maxLines: 1,
                softWrap: false,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
      ),
    );

    final hasVisibleGroups = (assets.value ?? const <Asset>[]).any(
      (a) => a.status == AssetStatus.active,
    );
    final canPopPage =
        !(_isGroupReorderMode && !isManagementMode && hasVisibleGroups);

    return PopScope(
      canPop: canPopPage,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _isGroupReorderMode) {
          setState(() => _isGroupReorderMode = false);
        }
      },
      child: Scaffold(
        appBar: AppBar(
          backgroundColor: theme.colorScheme.surface,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          automaticallyImplyLeading: !showModalCloseButton,
          title: Text(
            isManagementMode ? '账户管理' : '资产',
            style: isManagementMode
                ? null
                : const TextStyle(
                    fontSize: kTallyMainTabTitleFontSize,
                    fontWeight: FontWeight.w600,
                  ),
          ),
          actions: buildModalAppBarActions(
            context,
            isModal: showModalCloseButton,
            actions: [
              TallyAppBarIconButton(
                tooltip: hidden ? '显示金额' : '隐藏金额',
                icon: Icon(hidden ? Icons.visibility_off : Icons.visibility),
                onPressed: () => _toggleHidden(!hidden),
              ),
              if (!isManagementMode)
                TallyAppBarIconButton(
                  key: const Key('assets-display-settings-btn'),
                  tooltip: '资产显示设置',
                  icon: const Icon(Icons.tune_rounded),
                  onPressed: () => _openDisplaySettingsSheet(context),
                ),
              if (isDesktop)
                Padding(
                  padding: EdgeInsets.only(
                    right: showModalCloseButton
                        ? 0
                        : kTallyPageHorizontalPadding,
                    left: 4,
                  ),
                  child: TallySoftButton.icon(
                    key: const Key('add-asset'),
                    compact: true,
                    onPressed: _openCreateAsset,
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('添加账户'),
                  ),
                )
              else ...[
                TallyAppBarIconButton(
                  key: const Key('add-asset'),
                  tooltip: '添加账户',
                  icon: const Icon(Icons.add_rounded),
                  onPressed: _openCreateAsset,
                ),
                if (!showModalCloseButton)
                  const SizedBox(width: kTallyAppBarActionsTrailingGap),
              ],
            ],
          ),
        ),
        body: assets.when(
          skipLoadingOnReload: true,
          skipLoadingOnRefresh: true,
          loading: () => const Loading(),
          error: (e, _) => ErrorView(e),
          data: (list) {
            final rateTable = RateTable.usable([
              for (final c in currencies)
                (code: c.code, rateToAnchor: c.rateToAnchor),
            ]);
            final archivedAssets = list
                .where((a) => a.status != AssetStatus.active)
                .toList();
            final normal = _applyOptimisticOrder(
              'normal',
              list
                  .where(
                    (a) =>
                        a.type != AssetType.credit &&
                        a.type != AssetType.debt &&
                        a.status == AssetStatus.active,
                  )
                  .toList(),
            );
            final credit = _applyOptimisticOrder(
              'credit',
              list
                  .where(
                    (a) =>
                        a.type == AssetType.credit &&
                        a.status == AssetStatus.active,
                  )
                  .toList(),
            );
            final debts = _applyOptimisticOrder(
              'debts',
              list
                  .where(
                    (a) =>
                        a.type == AssetType.debt &&
                        a.status == AssetStatus.active &&
                        !_isDepositAsset(a),
                  )
                  .toList(),
            );
            final deposits = _applyOptimisticOrder(
              'deposits',
              list
                  .where(
                    (a) =>
                        a.type == AssetType.debt &&
                        a.status == AssetStatus.active &&
                        _isDepositAsset(a),
                  )
                  .toList(),
            );
            final spendable = _applyOptimisticOrder(
              'spendable',
              list
                  .where(
                    (a) =>
                        a.type != AssetType.debt &&
                        a.status == AssetStatus.active,
                  )
                  .toList(),
            );
            final allVisibleEmpty =
                normal.isEmpty &&
                credit.isEmpty &&
                debts.isEmpty &&
                deposits.isEmpty;
            if (_isGroupReorderMode && (allVisibleEmpty || isManagementMode)) {
              _isGroupReorderMode = false;
            }
            final isGroupReorderActive =
                _isGroupReorderMode && !isManagementMode && !allVisibleEmpty;

            bool isZeroIdleAccount(Asset a, {bool isDebtSection = false}) {
              if (prefs.hiddenAmountAssetIds.contains(a.id)) {
                return false;
              }
              if (isDebtSection || a.type == AssetType.debt) {
                if (a.status == AssetStatus.settled) return true;
                if (normalizeCurrency(a.currency) != null) {
                  return a.balanceMinor <= BigInt.zero;
                }
                return a.balanceMinor == BigInt.zero;
              }
              if (a.type == AssetType.credit) {
                final summary = ref.watch(creditCardListSummaryProvider(a));
                return a.balanceMinor == BigInt.zero &&
                    summary.issuedRemainingAmount == BigInt.zero &&
                    uncreditedInstallment(a.creditInfo) == BigInt.zero;
              }
              return a.balanceMinor == BigInt.zero;
            }

            final orderedSelectable = <Asset>[
              for (final key in prefs.groupOrder)
                if (key == 'normal')
                  ...normal
                else if (key == 'credit')
                  ...credit,
            ];
            final selectableAssets = isManagementMode
                ? spendable
                : orderedSelectable;
            int? pickDefaultSelectedAssetId() {
              if (selectableAssets.isEmpty) return null;
              if (_selectedAssetId != null &&
                  selectableAssets.any((a) => a.id == _selectedAssetId)) {
                return _selectedAssetId;
              }
              if (!isManagementMode) {
                for (final a in selectableAssets) {
                  final gKey = a.type == AssetType.credit ? 'credit' : 'normal';
                  if (prefs.isGroupCollapsed(gKey)) continue;
                  final zeroFolded =
                      !hidden &&
                      prefs.collapseZeroBalanceAssets &&
                      !_expandedZeroGroups.contains(gKey) &&
                      isZeroIdleAccount(a);
                  if (!zeroFolded) return a.id;
                }
                for (final a in selectableAssets) {
                  final gKey = a.type == AssetType.credit ? 'credit' : 'normal';
                  if (!prefs.isGroupCollapsed(gKey)) return a.id;
                }
              }
              return selectableAssets.first.id;
            }

            final int? effectiveSelectedAssetId = pickDefaultSelectedAssetId();

            final cardColor = _tonalCardColor(theme);
            final cardShape = RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            );

            Widget staticHeader(String text, {String? subtitle}) {
              return Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      text,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelLarge,
                    ),
                    if (subtitle != null && subtitle.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              );
            }

            Widget collapsibleGroupHeader({
              required String groupKey,
              required String title,
              required List<Asset> items,
              required bool collapsed,
            }) {
              final scheme = theme.colorScheme;
              final subtotalText = formatAssetGroupSubtotal(
                groupAccounts: items.map(_overviewAccountOf),
                rates: rateTable,
                hideAssetMoney: hidden,
                hiddenAmountAssetIds: prefs.hiddenAmountAssetIds,
              );

              return InkWell(
                key: Key('asset-group-header-$groupKey'),
                onTap: () =>
                    _updateDisplayPrefs(prefs.toggleGroupCollapsed(groupKey)),
                onLongPress: () => _enterGroupReorderMode(isDesktop: isDesktop),
                onSecondaryTap: isDesktop
                    ? () => _enterGroupReorderMode(isDesktop: true)
                    : null,
                child: Padding(
                  padding: EdgeInsets.fromLTRB(16, 12, 16, collapsed ? 12 : 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            Flexible(
                              child: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelLarge?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.surfaceContainerHighest
                                    .withValues(alpha: 0.72),
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                '${items.length}',
                                maxLines: 1,
                                softWrap: false,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 148),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerRight,
                          child: Text(
                            subtotalText,
                            key: Key('asset-group-subtotal-$groupKey'),
                            maxLines: 1,
                            softWrap: false,
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: scheme.onSurfaceVariant,
                              fontWeight: FontWeight.w600,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }

            Widget buildAccountTile(
              Asset a, {
              required int index,
              bool isDebtSection = false,
              bool showCreditBadge = false,
              bool reorderEnabled = true,
            }) {
              final isDebt = isDebtSection || a.type == AssetType.debt;
              final isSelectedInPane =
                  useMasterDetail &&
                  !isDebt &&
                  effectiveSelectedAssetId == a.id;
              final isCustomHidden = prefs.hiddenAmountAssetIds.contains(a.id);
              final effectiveHidden = hidden || isCustomHidden;
              final creditSummary = a.type == AssetType.credit
                  ? ref.watch(creditCardListSummaryProvider(a))
                  : null;
              var hideSharedLimit = effectiveHidden;
              if (!hideSharedLimit && a.type == AssetType.credit) {
                final allCardsAsync = ref.watch(allCreditCardsProvider);
                if (ref.exists(databaseProvider) &&
                    !allCardsAsync.hasValue &&
                    !allCardsAsync.hasError) {
                  hideSharedLimit = true;
                } else {
                  final allCards = allCardsAsync.value ?? credit;
                  final poolMasked = propagateSharedCreditPoolMaskedAssetIds(
                    baseMaskedAssetIds: prefs.hiddenAmountAssetIds,
                    accounts:
                        <({int id, int type, int status, String? creditInfo})>[
                          for (final cand in allCards)
                            (
                              id: cand.id,
                              type: cand.type,
                              status: cand.status,
                              creditInfo: cand.creditInfo,
                            ),
                        ],
                  );
                  if (poolMasked.contains(a.id)) {
                    hideSharedLimit = true;
                  }
                }
              }

              void openAssetOrDebtDetail() {
                if (isDebt) {
                  _pushFullPageOrModal(
                    '/debts/${a.id}',
                    () => DebtDetailPage(debtId: a.id),
                    maxWidth: 680,
                    maxHeight: 740,
                  );
                } else {
                  _pushFullPageOrModal(
                    '/assets/${a.id}',
                    () => AssetDetailPage(
                      assetId: a.id,
                      pickCustomImageBytes: widget.pickCustomImageBytes,
                    ),
                    maxWidth: 680,
                    maxHeight: 740,
                  );
                }
              }

              void openOrSelectAccount() {
                if (useMasterDetail && !isDebt) {
                  setState(() => _selectedAssetId = a.id);
                } else {
                  openAssetOrDebtDetail();
                }
              }

              if (!isDesktop) {
                final tile = _AssetTile(
                  asset: a,
                  hidden: effectiveHidden,
                  hideSharedLimit: hideSharedLimit,
                  selected: isSelectedInPane,
                  isDebtSection: isDebtSection,
                  showCreditBadge: showCreditBadge,
                  creditSummary: creditSummary,
                  onTap: openOrSelectAccount,
                );
                if (!reorderEnabled) {
                  return KeyedSubtree(
                    key: ValueKey('asset-item-${a.id}'),
                    child: tile,
                  );
                }
                return ReorderableDelayedDragStartListener(
                  key: ValueKey('asset-item-${a.id}'),
                  index: index,
                  child: tile,
                );
              }
              return _DesktopAssetTile(
                key: ValueKey('asset-item-${a.id}'),
                index: index,
                asset: a,
                hidden: effectiveHidden,
                hideSharedLimit: hideSharedLimit,
                customHidden: isCustomHidden,
                isDebtSection: isDebt,
                showCreditBadge: showCreditBadge,
                standaloneManagement: isManagementMode,
                reorderEnabled: reorderEnabled,
                selected: isSelectedInPane,
                creditSummary: creditSummary,
                onCustomizeIcon: () => _customizeAssetIcon(a),
                onToggleHideAmount: () =>
                    _updateDisplayPrefs(prefs.toggleAssetHidden(a.id)),
                onOpenOrSelect: openOrSelectAccount,
                onEdit: () =>
                    isDebt ? _openEditDebt(a.id) : _openEditAsset(a.id),
                onOpenTrend: () => _pushFullPageOrModal(
                  '/stats/trend?assetId=${a.id}',
                  () => AssetTrendPage(initialAssetId: a.id),
                ),
                onManageDebts: () => _isDepositAsset(a)
                    ? _pushFullPageOrModal(
                        '/debts?tab=deposit',
                        () => const DebtPage(initialTab: 1),
                      )
                    : _pushFullPageOrModal('/debts', () => const DebtPage()),
              );
            }

            Widget proxyDecorator(
              Widget child,
              int index,
              Animation<double> animation,
            ) {
              return Material(
                elevation: 6,
                color: theme.colorScheme.surface,
                borderRadius: BorderRadius.circular(12),
                clipBehavior: Clip.antiAlias,
                child: child,
              );
            }

            List<Widget> buildReorderableSection(
              String groupKey,
              String title,
              List<Asset> items, {
              String? subtitle,
              bool isDebtSection = false,
              bool showCreditBadge = false,
              bool collapsible = false,
            }) {
              final collapsed = collapsible && prefs.isGroupCollapsed(groupKey);

              final checkZeroFold =
                  collapsible &&
                  !collapsed &&
                  !hidden &&
                  prefs.collapseZeroBalanceAssets;
              var zeroCount = 0;
              final nonZeroItems = <Asset>[];
              if (checkZeroFold) {
                for (final item in items) {
                  if (isZeroIdleAccount(item, isDebtSection: isDebtSection)) {
                    zeroCount++;
                  } else {
                    nonZeroItems.add(item);
                  }
                }
              }
              final hasZeroFoldToggle = checkZeroFold && zeroCount > 0;
              final isZeroGroupExpanded = _expandedZeroGroups.contains(
                groupKey,
              );
              final showFilteredNonZero =
                  hasZeroFoldToggle && !isZeroGroupExpanded;
              final visibleItems = showFilteredNonZero ? nonZeroItems : items;

              return <Widget>[
                SliverToBoxAdapter(
                  child: Card(
                    margin: const EdgeInsets.fromLTRB(16, 6, 16, 6),
                    elevation: 0,
                    surfaceTintColor: Colors.transparent,
                    color: cardColor,
                    clipBehavior: Clip.antiAlias,
                    shape: cardShape,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (collapsible)
                          collapsibleGroupHeader(
                            groupKey: groupKey,
                            title: title,
                            items: items,
                            collapsed: collapsed,
                          )
                        else
                          staticHeader(title, subtitle: subtitle),
                        if (!collapsed) ...[
                          if (visibleItems.isNotEmpty)
                            ReorderableListView.builder(
                              key: Key('assets-reorder-$groupKey'),
                              shrinkWrap: true,
                              physics: const NeverScrollableScrollPhysics(),
                              buildDefaultDragHandles: false,
                              padding: EdgeInsets.only(
                                bottom: hasZeroFoldToggle ? 2 : 4,
                              ),
                              itemCount: visibleItems.length,
                              onReorderStart: (_) {
                                if (!isDesktop) {
                                  HapticFeedback.selectionClick();
                                }
                              },
                              proxyDecorator: proxyDecorator,
                              onReorderItem: (oldIndex, newIndex) =>
                                  _reorderGroup(
                                    groupKey,
                                    items,
                                    visibleItems,
                                    oldIndex,
                                    newIndex,
                                  ),
                              itemBuilder: (context, index) => buildAccountTile(
                                visibleItems[index],
                                index: index,
                                isDebtSection: isDebtSection,
                                showCreditBadge: showCreditBadge,
                              ),
                            ),
                          if (hasZeroFoldToggle)
                            InkWell(
                              key: Key('toggle-group-zero-$groupKey'),
                              onTap: () => setState(() {
                                if (!_expandedZeroGroups.remove(groupKey)) {
                                  _expandedZeroGroups.add(groupKey);
                                }
                              }),
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  8,
                                  16,
                                  12,
                                ),
                                child: Center(
                                  child: Text(
                                    isZeroGroupExpanded
                                        ? '收起零额账户'
                                        : '已折叠 $zeroCount 个零额账户',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelMedium
                                        ?.copyWith(
                                          color: theme
                                              .colorScheme
                                              .onSurfaceVariant,
                                          fontWeight: FontWeight.w500,
                                        ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ],
                    ),
                  ),
                ),
              ];
            }

            Widget groupProxyDecorator(
              Widget child,
              int index,
              Animation<double> animation,
            ) {
              return AnimatedBuilder(
                animation: animation,
                builder: (context, child) {
                  final t = Curves.easeInOut.transform(animation.value);
                  return Material(
                    color: Colors.transparent,
                    child: Transform.scale(
                      scale: 1.0 + 0.015 * t,
                      child: child,
                    ),
                  );
                },
                child: child,
              );
            }

            Widget buildCompactGroupOrderCard({
              required String groupKey,
              required String title,
              required List<Asset> items,
              required int index,
            }) {
              final scheme = theme.colorScheme;
              final subtotalText = formatAssetGroupSubtotal(
                groupAccounts: items.map(_overviewAccountOf),
                rates: rateTable,
                hideAssetMoney: hidden,
                hiddenAmountAssetIds: prefs.hiddenAmountAssetIds,
              );
              return Card(
                key: ValueKey('group-order-item-$groupKey'),
                margin: const EdgeInsets.fromLTRB(16, 5, 16, 5),
                elevation: 0,
                surfaceTintColor: Colors.transparent,
                color: cardColor,
                clipBehavior: Clip.antiAlias,
                shape: cardShape,
                child: Row(
                  children: [
                    Expanded(
                      child: InkWell(
                        key: Key('asset-group-header-$groupKey'),
                        onLongPress: () =>
                            _exitGroupReorderMode(haptic: !isDesktop),
                        onSecondaryTap: isDesktop
                            ? _exitGroupReorderMode
                            : null,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 13, 8, 13),
                          child: Row(
                            children: [
                              Expanded(
                                child: Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.labelLarge
                                            ?.copyWith(
                                              fontWeight: FontWeight.w600,
                                            ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 1.5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: scheme.surfaceContainerHighest
                                            .withValues(alpha: 0.72),
                                        borderRadius: BorderRadius.circular(
                                          999,
                                        ),
                                      ),
                                      child: Text(
                                        '${items.length}',
                                        maxLines: 1,
                                        softWrap: false,
                                        style: theme.textTheme.labelSmall
                                            ?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                              fontWeight: FontWeight.w600,
                                              fontFeatures: const [
                                                FontFeature.tabularFigures(),
                                              ],
                                            ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: 132,
                                ),
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: Alignment.centerRight,
                                  child: Text(
                                    subtotalText,
                                    key: Key('asset-group-subtotal-$groupKey'),
                                    maxLines: 1,
                                    softWrap: false,
                                    style: theme.textTheme.labelMedium
                                        ?.copyWith(
                                          color: scheme.onSurfaceVariant,
                                          fontWeight: FontWeight.w600,
                                          fontFeatures: const [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    ReorderableDragStartListener(
                      index: index,
                      child: MouseRegion(
                        cursor: SystemMouseCursors.grab,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(6, 12, 14, 12),
                          child: Icon(
                            Icons.drag_handle_rounded,
                            key: Key('group-order-drag-$groupKey'),
                            size: 20,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }

            final groupsByKey = <String, List<Asset>>{
              'normal': normal,
              'credit': credit,
              'debts': debts,
              'deposits': deposits,
            };
            final visibleGroupKeys = <String>[
              for (final groupKey in prefs.groupOrder)
                if ((groupsByKey[groupKey] ?? const <Asset>[]).isNotEmpty)
                  groupKey,
            ];

            final accountTreeList = CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Card(
                        margin: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                        elevation: 0,
                        surfaceTintColor: Colors.transparent,
                        color: cardColor,
                        clipBehavior: Clip.antiAlias,
                        shape: cardShape,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          child: Column(
                            children: [
                              Row(
                                children: [
                                  cell(
                                    '净资产',
                                    overview?.netAsset,
                                    const Key('net-asset'),
                                  ),
                                  cell(
                                    '总资产',
                                    overview?.totalAsset,
                                    const Key('total-asset'),
                                  ),
                                  cell(
                                    '总负债',
                                    overview?.totalLiabilities,
                                    const Key('total-liabilities'),
                                  ),
                                ],
                              ),
                              if (overview != null &&
                                  overview.missingRates.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 8),
                                  child: Text(
                                    '缺少汇率：${overview.missingRates.join('、')}（暂按 1:1 计算）',
                                    style: TextStyle(
                                      color: theme.colorScheme.error,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                      Card(
                        key: const Key('assets-quick-bar'),
                        margin: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                        elevation: 0,
                        surfaceTintColor: Colors.transparent,
                        color: cardColor,
                        clipBehavior: Clip.antiAlias,
                        shape: cardShape,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 8,
                          ),
                          child: Row(
                            children: [
                              _AssetQuickEntryItem(
                                itemKey: const Key('assets-quick-debts'),
                                icon: Icons.swap_horiz_rounded,
                                label: '借贷押金',
                                onTap: () => _pushFullPageOrModal(
                                  '/debts',
                                  () => const DebtPage(),
                                ),
                              ),
                              const SizedBox(width: 6),
                              _AssetQuickEntryItem(
                                itemKey: const Key('assets-quick-installments'),
                                icon: Icons.calendar_view_month_rounded,
                                label: '分期管理',
                                onTap: () => _pushFullPageOrModal(
                                  '/installments',
                                  () => const InstallmentPage(),
                                ),
                              ),
                              const SizedBox(width: 6),
                              _AssetQuickEntryItem(
                                itemKey: const Key('assets-quick-deposits'),
                                icon: Icons.lock_clock_rounded,
                                label: '定期存款',
                                onTap: () => _pushFullPageOrModal(
                                  '/deposits',
                                  () => const SavingsDepositHubPage(
                                    initialTab: 1,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (allVisibleEmpty)
                        Card(
                          key: const Key('assets-empty-guide-card'),
                          margin: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                          elevation: 0,
                          surfaceTintColor: Colors.transparent,
                          color: cardColor,
                          clipBehavior: Clip.antiAlias,
                          shape: cardShape,
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(16, 20, 16, 16),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Text(
                                  '还没有资产账户',
                                  textAlign: TextAlign.center,
                                  style: theme.textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  '添加常用账户后，记账会自动同步余额与信用账期',
                                  textAlign: TextAlign.center,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                    height: 1.4,
                                  ),
                                ),
                                const SizedBox(height: 20),
                                LayoutBuilder(
                                  builder: (context, constraints) {
                                    final normalCard = _EmptyAssetActionCard(
                                      cardKey: const Key(
                                        'empty-add-normal-asset',
                                      ),
                                      icon:
                                          Icons.account_balance_wallet_outlined,
                                      title: '新建资金账户',
                                      subtitle: '现金 · 储蓄卡 · 微信 · 支付宝',
                                      onTap: _openCreateAsset,
                                    );
                                    final creditCard = _EmptyAssetActionCard(
                                      cardKey: const Key(
                                        'empty-add-credit-asset',
                                      ),
                                      icon: Icons.credit_card_outlined,
                                      title: '新建信用账户',
                                      subtitle: '信用卡 · 花呗 · 白条',
                                      onTap: () => _openCreateAsset(
                                        initialType: AssetType.credit,
                                      ),
                                    );
                                    if (constraints.maxWidth >= 500) {
                                      return Row(
                                        children: [
                                          Expanded(child: normalCard),
                                          const SizedBox(width: 10),
                                          Expanded(child: creditCard),
                                        ],
                                      );
                                    }
                                    return Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        normalCard,
                                        const SizedBox(height: 10),
                                        creditCard,
                                      ],
                                    );
                                  },
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (isManagementMode) ...[
                  if (spendable.isNotEmpty)
                    ...buildReorderableSection(
                      'spendable',
                      '记账可用账户',
                      spendable,
                      subtitle: '可跨资金/信用穿插排序',
                      showCreditBadge: true,
                    ),
                  if (debts.isNotEmpty)
                    ...buildReorderableSection(
                      'debts',
                      '借入 / 借出',
                      debts,
                      isDebtSection: true,
                    ),
                  if (deposits.isNotEmpty)
                    ...buildReorderableSection(
                      'deposits',
                      '押金',
                      deposits,
                      isDebtSection: true,
                    ),
                ] else if (isGroupReorderActive) ...[
                  SliverToBoxAdapter(
                    child: Container(
                      key: const Key('assets-group-reorder-banner'),
                      margin: const EdgeInsets.fromLTRB(16, 4, 16, 6),
                      padding: const EdgeInsets.fromLTRB(14, 6, 8, 6),
                      decoration: BoxDecoration(
                        color: cardColor,
                        borderRadius: BorderRadius.circular(kTallyNestedRadius),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '拖动调整分组顺序',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelLarge?.copyWith(
                                color: theme.colorScheme.onSurface,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          TallySoftButton(
                            key: const Key('assets-group-reorder-done-btn'),
                            compact: true,
                            onPressed: _exitGroupReorderMode,
                            child: const Text('完成'),
                          ),
                        ],
                      ),
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: ReorderableListView.builder(
                      key: const Key('asset-group-order-list'),
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      buildDefaultDragHandles: false,
                      padding: EdgeInsets.zero,
                      itemCount: visibleGroupKeys.length,
                      onReorderStart: (_) {
                        if (!isDesktop) {
                          HapticFeedback.selectionClick();
                        }
                      },
                      proxyDecorator: groupProxyDecorator,
                      onReorderItem: (oldIndex, newIndex) =>
                          _reorderAssetGroups(
                            prefs,
                            visibleGroupKeys,
                            oldIndex,
                            newIndex,
                          ),
                      itemBuilder: (context, index) {
                        final groupKey = visibleGroupKeys[index];
                        return buildCompactGroupOrderCard(
                          groupKey: groupKey,
                          title: _assetGroupTitle(groupKey),
                          items: groupsByKey[groupKey]!,
                          index: index,
                        );
                      },
                    ),
                  ),
                ] else ...[
                  for (final groupKey in visibleGroupKeys)
                    ...buildReorderableSection(
                      groupKey,
                      _assetGroupTitle(groupKey),
                      groupsByKey[groupKey]!,
                      isDebtSection:
                          groupKey == 'debts' || groupKey == 'deposits',
                      collapsible: true,
                    ),
                ],
                if (archivedAssets.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Center(
                        child: TextButton(
                          key: const Key('toggle-hidden-assets'),
                          onPressed: () => showArchivedAssetsSheet(
                            context,
                            hiddenAmounts: hidden,
                          ),
                          child: Text('已归档账户（${archivedAssets.length}） ›'),
                        ),
                      ),
                    ),
                  ),
                SliverToBoxAdapter(
                  child: SizedBox(height: isDesktop ? 32 : 36),
                ),
              ],
            );

            if (!useMasterDetail) {
              if (!DesktopAdaptive.useSideNavigation(context)) {
                return accountTreeList;
              }
              return Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 820),
                  child: accountTreeList,
                ),
              );
            }

            final scheme = theme.colorScheme;
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  key: const Key('assets-master-pane'),
                  width: 380,
                  child: accountTreeList,
                ),
                VerticalDivider(
                  width: 1,
                  thickness: 1,
                  color: scheme.outlineVariant.withValues(alpha: 0.45),
                ),
                Expanded(
                  child: ColoredBox(
                    key: const Key('assets-detail-pane'),
                    color: scheme.surface,
                    child: HeroMode(
                      enabled: false,
                      child: effectiveSelectedAssetId == null
                          ? const _DesktopEmptyAssetDetailGuide()
                          : AssetDetailPage(
                              key: ValueKey(
                                'pane-asset-$effectiveSelectedAssetId',
                              ),
                              assetId: effectiveSelectedAssetId,
                              embeddedInPane: true,
                              pickCustomImageBytes: widget.pickCustomImageBytes,
                              onDeleted: () =>
                                  setState(() => _selectedAssetId = null),
                              onSelectAsset: (nextId) =>
                                  setState(() => _selectedAssetId = nextId),
                            ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Adaptive display & privacy settings panel opened from `assets-display-settings-btn`.
class _AssetDisplaySettingsPanel extends ConsumerStatefulWidget {
  const _AssetDisplaySettingsPanel({required this.onSavePrefs});

  final Future<void> Function(AssetListDisplayPrefs prefs) onSavePrefs;

  @override
  ConsumerState<_AssetDisplaySettingsPanel> createState() =>
      _AssetDisplaySettingsPanelState();
}

class _AssetDisplaySettingsPanelState
    extends ConsumerState<_AssetDisplaySettingsPanel> {
  AssetListDisplayPrefs? _localPrefs;
  bool? _optimisticShowHomeAssetBanner;
  final TextEditingController _searchCtrl = TextEditingController();
  String _searchQuery = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _apply(AssetListDisplayPrefs next) async {
    setState(() => _localPrefs = next);
    await widget.onSavePrefs(next);
  }

  Future<void> _toggleShowHomeAssetBanner(bool value) async {
    setState(() => _optimisticShowHomeAssetBanner = value);
    try {
      final svc = await ref.read(appSettingsServiceProvider.future);
      final latest = await svc.getSettings();
      await svc.saveSettings(
        commandId: _uuid.v4(),
        settings: latest.copyWith(showHomeAssetSummaryBanner: value),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _optimisticShowHomeAssetBanner = null);
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  static String _groupKeyOfAsset(Asset a) {
    if (a.type == AssetType.credit) return 'credit';
    if (a.type == AssetType.debt) {
      return _isDepositAsset(a) ? 'deposits' : 'debts';
    }
    return 'normal';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final streamPrefs = ref.watch(assetListDisplayPrefsProvider).value;
    final prefs = _localPrefs ?? streamPrefs ?? AssetListDisplayPrefs.defaults;
    final appSettings = ref.watch(appSettingsProvider).value;
    if (_optimisticShowHomeAssetBanner != null &&
        appSettings?.showHomeAssetSummaryBanner ==
            _optimisticShowHomeAssetBanner) {
      _optimisticShowHomeAssetBanner = null;
    }
    final showHomeAssetBanner =
        _optimisticShowHomeAssetBanner ??
        (appSettings?.showHomeAssetSummaryBanner ?? true);
    final globalHidden = appSettings?.hideAssetMoney ?? false;
    final allAssets = ref.watch(bookAssetsProvider).value ?? const <Asset>[];
    final activeAssets = allAssets
        .where((a) => a.status == AssetStatus.active)
        .toList(growable: false);

    final trimmedQuery = _searchQuery.trim().toLowerCase();
    final filteredAssets = trimmedQuery.isEmpty
        ? activeAssets
        : activeAssets
              .where((a) => a.name.toLowerCase().contains(trimmedQuery))
              .toList(growable: false);

    final groupedAccounts = <String, List<Asset>>{
      for (final gKey in prefs.groupOrder) gKey: <Asset>[],
    };
    for (final a in filteredAssets) {
      final gKey = _groupKeyOfAsset(a);
      groupedAccounts.putIfAbsent(gKey, () => <Asset>[]).add(a);
    }

    final activeIds = <int>{for (final a in activeAssets) a.id};
    final hiddenAccountCount = prefs.hiddenAmountAssetIds
        .where(activeIds.contains)
        .length;
    final hiddenTotalCount =
        hiddenAccountCount + (prefs.hideOverviewHeader ? 1 : 0);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            isDialog ? 16 : 6,
            isDialog ? 12 : 20,
            10,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '资产显示设置',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (isDialog) ...[
                const SizedBox(width: 8),
                CloseButton(onPressed: () => Navigator.of(context).pop()),
              ],
            ],
          ),
        ),
        Flexible(
          child: ClipRect(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(20, 4, 20, isDialog ? 20 : 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (globalHidden) ...[
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 9,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.secondaryContainer.withValues(
                          alpha: 0.65,
                        ),
                        borderRadius: BorderRadius.circular(kTallyNestedRadius),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.visibility_off_outlined,
                            size: 16,
                            color: scheme.onSecondaryContainer,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '已开启顶部小眼睛全局隐藏，关闭后按下方自定义设置显示。',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: scheme.onSecondaryContainer,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  TallySettingsSection.cards(
                    title: '显示',
                    cards: [
                      TallySettingsCard(
                        key: const Key('asset-display-group-card'),
                        children: [
                          TallySwitchRow(
                            switchKey: const Key(
                              'setting_show_asset_banner_switch',
                            ),
                            title: '明细展示净资产概览',
                            value: showHomeAssetBanner,
                            onChanged: _toggleShowHomeAssetBanner,
                          ),
                          TallySwitchRow(
                            switchKey: const Key('toggle-collapse-zero-assets'),
                            title: '折叠余额为 0 的闲置账户',
                            value: prefs.collapseZeroBalanceAssets,
                            onChanged: (v) => _apply(
                              prefs.copyWith(collapseZeroBalanceAssets: v),
                            ),
                          ),
                          TallySwitchRow(
                            switchKey: const Key('toggle-hide-asset-header'),
                            title: '隐藏顶部净资产概览金额',
                            value: prefs.hideOverviewHeader,
                            onChanged: (v) =>
                                _apply(prefs.copyWith(hideOverviewHeader: v)),
                          ),
                        ],
                      ),
                    ],
                  ),
                  if (activeAssets.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    TallySettingsSection.cards(
                      title: '单独隐藏账户金额',
                      trailing: prefs.hasCustomHiddenAmounts
                          ? TallySoftButton.icon(
                              key: const Key('reset-show-all-assets-btn'),
                              compact: true,
                              onPressed: () => _apply(prefs.showAllAmounts()),
                              icon: const Icon(
                                Icons.visibility_outlined,
                                size: 15,
                              ),
                              label: Text(
                                hiddenTotalCount > 0
                                    ? '已隐藏 $hiddenTotalCount 项 · 全部显示'
                                    : '全部显示',
                              ),
                            )
                          : null,
                      cards: [
                        TallySettingsCard(
                          key: const Key('asset-display-privacy-card'),
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          children: [
                            if (activeAssets.length > 8) ...[
                              const SizedBox(height: 4),
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                ),
                                child: SizedBox(
                                  height: 40,
                                  child: TextField(
                                    key: const Key('asset-hide-search-input'),
                                    controller: _searchCtrl,
                                    maxLines: 1,
                                    onChanged: (v) =>
                                        setState(() => _searchQuery = v),
                                    decoration: InputDecoration(
                                      hintText: '搜索账户名称…',
                                      prefixIcon: const Icon(
                                        Icons.search_rounded,
                                        size: 18,
                                      ),
                                      suffixIcon: _searchQuery.isEmpty
                                          ? null
                                          : IconButton(
                                              visualDensity:
                                                  VisualDensity.compact,
                                              tooltip: '清空搜索',
                                              onPressed: () {
                                                _searchCtrl.clear();
                                                setState(
                                                  () => _searchQuery = '',
                                                );
                                              },
                                              icon: const Icon(
                                                Icons.cancel_rounded,
                                                size: 16,
                                              ),
                                            ),
                                      contentPadding:
                                          const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 8,
                                          ),
                                      isDense: true,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 6),
                            ],
                            if (filteredAssets.isEmpty)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 16,
                                ),
                                child: Text(
                                  '未找到匹配的账户',
                                  textAlign: TextAlign.center,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              )
                            else
                              for (final gKey in prefs.groupOrder)
                                if ((groupedAccounts[gKey] ?? const <Asset>[])
                                    .isNotEmpty) ...[
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      16,
                                      10,
                                      16,
                                      4,
                                    ),
                                    child: Text(
                                      '${_assetGroupTitle(gKey)}（${groupedAccounts[gKey]!.length}）',
                                      style: theme.textTheme.labelSmall
                                          ?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ),
                                  for (final a in groupedAccounts[gKey]!)
                                    _SingleAssetHideRow(
                                      rowKey: Key('toggle-hide-asset-${a.id}'),
                                      asset: a,
                                      isHidden: prefs.hiddenAmountAssetIds
                                          .contains(a.id),
                                      onTap: () =>
                                          _apply(prefs.toggleAssetHidden(a.id)),
                                    ),
                                ],
                          ],
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _SingleAssetHideRow extends StatelessWidget {
  const _SingleAssetHideRow({
    required this.rowKey,
    required this.asset,
    required this.isHidden,
    required this.onTap,
  });

  final Key rowKey;
  final Asset asset;
  final bool isHidden;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    return Semantics(
      button: true,
      toggled: isHidden,
      label: asset.name,
      child: InkWell(
        key: rowKey,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
          child: Row(
            children: [
              AssetIconAvatar(
                iconKey: asset.icon,
                colorHex: asset.color,
                name: asset.name,
                assetType: asset.type,
                subType: asset.subType,
                size: 30,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  asset.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: isHidden ? FontWeight.w600 : FontWeight.w400,
                    color: isHidden ? scheme.primary : scheme.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              if (isHidden)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer.withValues(
                      alpha: isDark ? 0.55 : 0.72,
                    ),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '已隐藏',
                    maxLines: 1,
                    softWrap: false,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: scheme.onPrimaryContainer,
                    ),
                  ),
                )
              else
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 2,
                  ),
                  child: Icon(
                    Icons.visibility_outlined,
                    size: 16,
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyAssetActionCard extends StatelessWidget {
  const _EmptyAssetActionCard({
    required this.cardKey,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final Key cardKey;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      color: tallySoftButtonFillColor(scheme),
      borderRadius: BorderRadius.circular(kTallyNestedRadius),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: cardKey,
        onTap: onTap,
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              Icon(icon, size: 22, color: scheme.primary),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: scheme.onPrimaryContainer,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onPrimaryContainer.withValues(
                          alpha: 0.78,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                Icons.add_circle_outline_rounded,
                size: 18,
                color: scheme.primary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DesktopEmptyAssetDetailGuide extends StatelessWidget {
  const _DesktopEmptyAssetDetailGuide();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
                  shape: BoxShape.circle,
                ),
                alignment: Alignment.center,
                child: Icon(
                  Icons.account_balance_wallet_outlined,
                  size: 28,
                  color: scheme.primary,
                ),
              ),
              const SizedBox(height: 16),
              Text(
                '暂无可展示的账户流水',
                textAlign: TextAlign.center,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '在左侧新建或选择任意资金账户、信用账户后，即可在此实时查看按月流水、信用账单与对账余额。',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Builds single-line `12sp` subtitle `Text.rich` for credit or non-credit rows.
Widget? _buildAssetSubtitle({
  required Asset asset,
  required bool isDebt,
  required bool hidden,
  bool hideSharedLimit = false,
  required CreditCardListSummary? creditSummary,
  required ColorScheme scheme,
  required TextStyle baseStyle,
}) {
  final statusLabel = switch (asset.status) {
    AssetStatus.hidden => '已隐藏',
    AssetStatus.settled => '已结清',
    _ => null,
  };
  final remark = asset.remark != null && asset.remark!.trim().isNotEmpty
      ? asset.remark!.trim()
      : null;

  if (isDebt) {
    final dirLabel = _isDepositAsset(asset)
        ? '押金'
        : (asset.subType == AssetType.debtLend ? '借出' : '借入');
    final parts = <String>[dirLabel, ?statusLabel, ?asset.currency, ?remark];
    if (parts.isEmpty) return null;
    return Text(
      parts.join(' · '),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: baseStyle,
    );
  }

  if (asset.type == AssetType.credit && creditSummary != null) {
    final spans = <InlineSpan>[];
    void appendPlain(String text, {Color? color, FontWeight? fontWeight}) {
      if (spans.isNotEmpty) {
        spans.add(const TextSpan(text: ' · '));
      }
      spans.add(
        TextSpan(
          text: text,
          style: color != null || fontWeight != null
              ? TextStyle(color: color, fontWeight: fontWeight)
              : null,
        ),
      );
    }

    if (statusLabel != null) {
      appendPlain(statusLabel);
    }
    final schedule = creditSummary.scheduleText;
    if (schedule != null && schedule.isNotEmpty) {
      appendPlain(
        schedule,
        color: creditSummary.isOverdue ? scheme.error : null,
        fontWeight: creditSummary.isOverdue ? FontWeight.w600 : null,
      );
    }
    if (creditSummary.effectiveTotalLimit > BigInt.zero) {
      final prefix = creditSummary.isSharedLimit ? '共享剩余' : '剩余';
      final limitStr = (hidden || hideSharedLimit)
          ? '***'
          : formatMinor(creditSummary.usableLimit);
      appendPlain('$prefix $limitStr');
    }
    final normCurr = normalizeCurrency(asset.currency);
    if (normCurr != null && normCurr != baseCurrency) {
      appendPlain(normCurr);
    }
    if (remark != null) {
      appendPlain(remark);
    }
    if (spans.isEmpty) return null;
    return Text.rich(
      TextSpan(style: baseStyle, children: spans),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }

  final parts = <String>[?statusLabel, ?asset.currency, ?remark];
  if (parts.isEmpty) return null;
  return Text(
    parts.join(' · '),
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: baseStyle,
  );
}

Widget _buildRightAmountColumn({
  required Asset asset,
  required bool isDebt,
  required bool hidden,
  required CreditCardListSummary? creditSummary,
  required ColorScheme scheme,
  required double maxWidth,
  double primaryFontSize = 14.5,
}) {
  final String primaryText;
  final BigInt? debtDisplayMinor;
  if (isDebt) {
    final displayMinor =
        asset.status == AssetStatus.settled ||
            (normalizeCurrency(asset.currency) != null &&
                asset.balanceMinor < BigInt.zero)
        ? BigInt.zero
        : asset.balanceMinor;
    debtDisplayMinor = displayMinor;
    primaryText = hidden ? '***' : formatMinor(displayMinor);
  } else if (asset.type == AssetType.credit) {
    debtDisplayMinor = null;
    primaryText = hidden ? '***' : creditBalanceLabel(asset.balanceMinor);
  } else {
    debtDisplayMinor = null;
    primaryText = hidden ? '***' : formatMinor(asset.balanceMinor);
  }

  final showCreditPendingDue =
      !isDebt &&
      asset.type == AssetType.credit &&
      creditSummary != null &&
      creditSummary.issuedRemainingAmount > BigInt.zero &&
      creditSummary.issuedRemainingAmount != asset.balanceMinor.abs();

  final hasUncreditedInstallment =
      !isDebt &&
      asset.type == AssetType.credit &&
      uncreditedInstallment(asset.creditInfo) > BigInt.zero;

  final isZeroIdle =
      !hidden &&
      (isDebt
          ? debtDisplayMinor == BigInt.zero
          : (asset.balanceMinor == BigInt.zero &&
                !showCreditPendingDue &&
                !hasUncreditedInstallment));

  return ConstrainedBox(
    constraints: BoxConstraints(maxWidth: maxWidth),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerRight,
          child: Text(
            primaryText,
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              fontSize: primaryFontSize,
              fontWeight: isZeroIdle ? FontWeight.w400 : FontWeight.w600,
              color: isZeroIdle ? scheme.onSurfaceVariant : scheme.onSurface,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
        if (showCreditPendingDue) ...[
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerRight,
            child: Text(
              hidden
                  ? '待还 ***'
                  : '待还 ${formatMinor(creditSummary.issuedRemainingAmount)}',
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: creditSummary.isOverdue && !hidden
                    ? scheme.error
                    : scheme.onSurfaceVariant,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ],
    ),
  );
}

enum _AssetContextAction {
  viewFlows,
  newRecord,
  editAsset,
  customizeIcon,
  toggleHideAmount,
  assetTrend,
  viewDebtDetail,
  editDebt,
  manageDebts,
}

class _DesktopAssetTile extends StatefulWidget {
  const _DesktopAssetTile({
    super.key,
    required this.index,
    required this.asset,
    required this.hidden,
    this.hideSharedLimit = false,
    required this.customHidden,
    required this.onCustomizeIcon,
    required this.onToggleHideAmount,
    required this.onOpenOrSelect,
    required this.onEdit,
    required this.onOpenTrend,
    required this.onManageDebts,
    required this.selected,
    this.creditSummary,
    this.isDebtSection = false,
    this.showCreditBadge = false,
    this.standaloneManagement = false,
    this.reorderEnabled = true,
  });

  final int index;
  final Asset asset;
  final bool hidden;
  final bool hideSharedLimit;
  final bool customHidden;
  final VoidCallback onCustomizeIcon;
  final VoidCallback onToggleHideAmount;
  final VoidCallback onOpenOrSelect;
  final VoidCallback onEdit;
  final VoidCallback onOpenTrend;
  final VoidCallback onManageDebts;
  final bool selected;
  final CreditCardListSummary? creditSummary;
  final bool isDebtSection;
  final bool showCreditBadge;
  final bool standaloneManagement;
  final bool reorderEnabled;

  @override
  State<_DesktopAssetTile> createState() => _DesktopAssetTileState();
}

class _DesktopAssetTileState extends State<_DesktopAssetTile> {
  bool _hovered = false;

  Future<void> _showContextMenu(Offset globalPosition) async {
    final asset = widget.asset;
    final isDebt = widget.isDebtSection || asset.type == AssetType.debt;
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    final localPosition = overlay != null
        ? overlay.globalToLocal(globalPosition)
        : globalPosition;
    final position = RelativeRect.fromRect(
      localPosition & const Size(1, 1),
      Offset.zero & (overlay?.size ?? const Size(1280, 800)),
    );

    final hideToggleLabel = widget.customHidden ? '显示该账户金额' : '隐藏该账户金额';
    final isDeposit = isDebt && _isDepositAsset(asset);

    final action = await showMenu<_AssetContextAction>(
      context: context,
      position: position,
      items: isDebt
          ? <PopupMenuEntry<_AssetContextAction>>[
              PopupMenuItem<_AssetContextAction>(
                value: _AssetContextAction.viewDebtDetail,
                child: Text(isDeposit ? '查看押金详情' : '查看借贷详情'),
              ),
              PopupMenuItem<_AssetContextAction>(
                value: _AssetContextAction.editDebt,
                child: Text(isDeposit ? '编辑押金项目' : '编辑借贷项目'),
              ),
              const PopupMenuItem<_AssetContextAction>(
                value: _AssetContextAction.customizeIcon,
                child: Text('更换图标'),
              ),
              if (!widget.standaloneManagement)
                PopupMenuItem<_AssetContextAction>(
                  value: _AssetContextAction.toggleHideAmount,
                  child: Text(hideToggleLabel),
                ),
              const PopupMenuItem<_AssetContextAction>(
                value: _AssetContextAction.manageDebts,
                child: Text('进入借贷与押金'),
              ),
            ]
          : <PopupMenuEntry<_AssetContextAction>>[
              const PopupMenuItem<_AssetContextAction>(
                value: _AssetContextAction.viewFlows,
                child: Text('查看账户流水'),
              ),
              if (!widget.standaloneManagement)
                const PopupMenuItem<_AssetContextAction>(
                  value: _AssetContextAction.newRecord,
                  child: Text('记一笔到此账户'),
                ),
              const PopupMenuItem<_AssetContextAction>(
                value: _AssetContextAction.editAsset,
                child: Text('编辑账户'),
              ),
              const PopupMenuItem<_AssetContextAction>(
                value: _AssetContextAction.customizeIcon,
                child: Text('更换图标'),
              ),
              if (!widget.standaloneManagement)
                PopupMenuItem<_AssetContextAction>(
                  value: _AssetContextAction.toggleHideAmount,
                  child: Text(hideToggleLabel),
                ),
              const PopupMenuItem<_AssetContextAction>(
                value: _AssetContextAction.assetTrend,
                child: Text('资产趋势'),
              ),
            ],
    );
    if (action == null || !mounted) return;
    switch (action) {
      case _AssetContextAction.viewFlows:
        widget.onOpenOrSelect();
      case _AssetContextAction.newRecord:
        final route = ModalRoute.of(context);
        final useImperativeModal =
            (route != null &&
                (isActivePopupModalRoute(context) ||
                    route.settings is! Page)) ||
            GoRouter.maybeOf(context) == null;
        if (!useImperativeModal) {
          await context.push(
            '/record/new?assetId=${asset.id}&asset=${asset.id}',
          );
        } else {
          await pushDesktopModalOrMaterialRoute<void>(
            context,
            maxWidth: 900,
            maxHeight: 740,
            child: RecordEditorPage(initialAsset: asset.id),
          );
        }
      case _AssetContextAction.editAsset:
        widget.onEdit();
      case _AssetContextAction.customizeIcon:
        widget.onCustomizeIcon();
      case _AssetContextAction.toggleHideAmount:
        widget.onToggleHideAmount();
      case _AssetContextAction.assetTrend:
        widget.onOpenTrend();
      case _AssetContextAction.viewDebtDetail:
        widget.onOpenOrSelect();
      case _AssetContextAction.editDebt:
        widget.onEdit();
      case _AssetContextAction.manageDebts:
        widget.onManageDebts();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final asset = widget.asset;
    final isArchived = asset.status != AssetStatus.active;
    final isDebt = widget.isDebtSection || asset.type == AssetType.debt;

    final bgColor = widget.selected
        ? scheme.secondaryContainer.withValues(alpha: _hovered ? 0.65 : 0.5)
        : (_hovered
              ? scheme.surfaceContainerHighest.withValues(alpha: 0.45)
              : Colors.transparent);

    final subtitleWidget = _buildAssetSubtitle(
      asset: asset,
      isDebt: isDebt,
      hidden: widget.hidden,
      hideSharedLimit: widget.hideSharedLimit,
      creditSummary: widget.creditSummary,
      scheme: scheme,
      baseStyle: (theme.textTheme.bodySmall ?? const TextStyle()).copyWith(
        fontSize: 12,
        color: scheme.onSurfaceVariant,
      ),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onSecondaryTapUp: (details) =>
              _showContextMenu(details.globalPosition),
          child: Material(
            color: bgColor,
            borderRadius: BorderRadius.circular(10),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: Key('asset-${asset.name}'),
              onTap: widget.onOpenOrSelect,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 9, 10, 9),
                child: Row(
                  children: [
                    if (widget.reorderEnabled) ...[
                      ReorderableDragStartListener(
                        index: widget.index,
                        child: MouseRegion(
                          cursor: SystemMouseCursors.grab,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 2,
                              vertical: 6,
                            ),
                            child: Icon(
                              Icons.drag_handle_rounded,
                              key: Key('asset-drag-handle-${asset.id}'),
                              size: 18,
                              color: scheme.outline,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                    ] else
                      const SizedBox(width: 2),
                    Opacity(
                      opacity: isArchived ? 0.5 : 1.0,
                      child: AssetIconAvatar(
                        iconKey: asset.icon,
                        colorHex: asset.color,
                        name: asset.name,
                        assetType: asset.type,
                        subType: asset.subType,
                        size: 36,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  asset.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodyLarge?.copyWith(
                                    fontSize: 15,
                                    fontWeight: widget.selected
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                  ),
                                ),
                              ),
                              if (widget.showCreditBadge &&
                                  asset.type == AssetType.credit) ...[
                                const SizedBox(width: 6),
                                _CreditTypeBadge(
                                  key: Key('asset-credit-badge-${asset.id}'),
                                ),
                              ],
                            ],
                          ),
                          if (subtitleWidget != null) ...[
                            const SizedBox(height: 2),
                            subtitleWidget,
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    _buildRightAmountColumn(
                      asset: asset,
                      isDebt: isDebt,
                      hidden: widget.hidden,
                      creditSummary: widget.creditSummary,
                      scheme: scheme,
                      maxWidth: 128,
                    ),
                    if (widget.standaloneManagement) ...[
                      const SizedBox(width: 4),
                      IconButton(
                        key: Key('manage-edit-asset-${asset.id}'),
                        tooltip: isDebt
                            ? (_isDepositAsset(asset) ? '编辑押金项目' : '编辑借贷项目')
                            : '编辑账户',
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints.tightFor(
                          width: 32,
                          height: 32,
                        ),
                        padding: EdgeInsets.zero,
                        icon: Icon(
                          Icons.edit_outlined,
                          size: 18,
                          color: scheme.onSurfaceVariant,
                        ),
                        onPressed: widget.onEdit,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AssetTile extends StatelessWidget {
  const _AssetTile({
    required this.asset,
    required this.hidden,
    this.hideSharedLimit = false,
    required this.onTap,
    this.creditSummary,
    this.selected = false,
    this.isDebtSection = false,
    this.showCreditBadge = false,
  });

  final Asset asset;
  final bool hidden;
  final bool hideSharedLimit;
  final VoidCallback onTap;
  final CreditCardListSummary? creditSummary;
  final bool selected;
  final bool isDebtSection;
  final bool showCreditBadge;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isArchived = asset.status != AssetStatus.active;
    final isDebt = isDebtSection || asset.type == AssetType.debt;

    final subtitleWidget = _buildAssetSubtitle(
      asset: asset,
      isDebt: isDebt,
      hidden: hidden,
      hideSharedLimit: hideSharedLimit,
      creditSummary: creditSummary,
      scheme: scheme,
      baseStyle: TextStyle(
        fontSize: 12,
        height: 1.25,
        color: scheme.onSurfaceVariant,
      ),
    );

    final row = Material(
      color: selected
          ? scheme.secondaryContainer.withValues(alpha: 0.5)
          : Colors.transparent,
      borderRadius: selected ? BorderRadius.circular(10) : BorderRadius.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: Key('asset-${asset.name}'),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(
            children: [
              Opacity(
                opacity: isArchived ? 0.5 : 1.0,
                child: AssetIconAvatar(
                  iconKey: asset.icon,
                  colorHex: asset.color,
                  name: asset.name,
                  assetType: asset.type,
                  subType: asset.subType,
                  size: 38,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (showCreditBadge && asset.type == AssetType.credit)
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              asset.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: selected
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                color: scheme.onSurface,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          _CreditTypeBadge(
                            key: Key('asset-credit-badge-${asset.id}'),
                          ),
                        ],
                      )
                    else
                      Text(
                        asset.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: scheme.onSurface,
                        ),
                      ),
                    if (subtitleWidget != null) ...[
                      const SizedBox(height: 2),
                      subtitleWidget,
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 6),
              _buildRightAmountColumn(
                asset: asset,
                isDebt: isDebt,
                hidden: hidden,
                creditSummary: creditSummary,
                scheme: scheme,
                maxWidth: 132,
              ),
            ],
          ),
        ),
      ),
    );

    if (!selected) return row;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      child: row,
    );
  }
}

class _CreditTypeBadge extends StatelessWidget {
  const _CreditTypeBadge({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: cs.tertiaryContainer.withValues(alpha: 0.75),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        '信用',
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: cs.onTertiaryContainer,
          height: 1.2,
        ),
      ),
    );
  }
}

class _AssetQuickEntryItem extends StatelessWidget {
  const _AssetQuickEntryItem({
    required this.itemKey,
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final Key itemKey;
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Expanded(
      child: InkWell(
        key: itemKey,
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 16, color: scheme.primary),
              const SizedBox(width: 6),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    label,
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
