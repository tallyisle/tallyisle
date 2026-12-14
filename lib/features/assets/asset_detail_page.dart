import 'dart:typed_data';

import 'package:drift/drift.dart' show OrderingTerm;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../data/ledger/ledger_service.dart';
import '../../domain/ledger/asset_json.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart';
import '../../domain/rules/credit_cycle.dart';
import '../../domain/rules/currency_rates.dart';
import '../../domain/rules/debt_rules.dart' show LoanInfo;
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../common/year_month_picker_dialog.dart';
import '../debt/debt_detail_page.dart';
import '../debt/debt_editor_page.dart';
import '../debt/debt_providers.dart' show debtServiceProvider;
import '../installment/installment_page.dart';
import '../receipt/receipt_diy_providers.dart' show diyToolbarConfigProvider;
import '../records/desktop_record_editor_dialog.dart'
    show showDesktopRecordEditorDialog;
import '../records/record_detail_page.dart';
import '../records/record_editor_page.dart';
import '../savings/savings_deposit_hub_page.dart';
import '../stats/asset_trend_page.dart';
import 'asset_editor_page.dart';
import 'asset_flow_providers.dart';
import 'asset_flow_section.dart';
import 'credit_providers.dart';
import 'credit_section.dart';
import 'fund_monthly_section.dart';

Future<void> _pushRouteOrModal(
  BuildContext context,
  String path,
  Widget Function() modalBuilder, {
  double maxWidth = 560,
  double maxHeight = 700,
  bool replaceIfPageCanPop = false,
  bool embeddedInPane = false,
}) {
  final route = ModalRoute.of(context);
  final useImperativeModal =
      (route != null &&
          (isActivePopupModalRoute(context) || route.settings is! Page)) ||
      GoRouter.maybeOf(context) == null;
  if (!useImperativeModal) {
    if (replaceIfPageCanPop &&
        !embeddedInPane &&
        (GoRouter.maybeOf(context)?.canPop() ?? false)) {
      return Future<void>.sync(() => context.pushReplacement(path));
    }
    return context.push<void>(path);
  }
  return pushDesktopModalOrMaterialRoute<void>(
    context,
    maxWidth: maxWidth,
    maxHeight: maxHeight,
    child: modalBuilder(),
  );
}

Future<void> _openAssetNewRecord(BuildContext context, int assetId) {
  if (DesktopAdaptive.useCenteredModalDialog(context) &&
      Navigator.maybeOf(context) != null) {
    return showDesktopRecordEditorDialog(
      context,
      initialAssetId: assetId,
    ).then((_) {});
  }
  return _pushRouteOrModal(
    context,
    '/record/new?asset=$assetId',
    () => RecordEditorPage(initialAsset: assetId),
    maxWidth: 900,
    maxHeight: 740,
  );
}

final _maxAdjustAmount = Money.parse('88888888888.00');

Money _parseAmount(String text) {
  final t = text.trim();
  if (t.isEmpty) return Money.zero();
  final normalized = t.endsWith('.') ? t.substring(0, t.length - 1) : t;
  final money = Money.parse(
    normalized.startsWith('.') ? '0$normalized' : normalized,
  );
  if (money.units > _maxAdjustAmount.units) {
    throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
  }
  return money;
}

Future<int> _readCurrentBookId(AppDatabase db) async {
  final pref = await (db.select(
    db.preferences,
  )..where((t) => t.key.equals(prefKeyCurrentBookId))).getSingleOrNull();
  final parsed = int.tryParse(pref?.value ?? '');
  if (parsed != null) return parsed;
  final firstBook =
      await (db.select(db.accountBooks)
            ..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.id),
            ])
            ..limit(1))
          .getSingleOrNull();
  return firstBook?.id ?? 1;
}

/// "欠款 320.00" / "溢存款 50.00" for credit balances (reconciliation.md R4:
/// never a double minus sign).
String creditBalanceLabel(BigInt balance) => balance > BigInt.zero
    ? '溢存款 ${formatMinor(balance)}'
    : '欠款 ${formatMinor(-balance)}';

LoanInfo? _safeLoanInfo(String? raw) {
  if (raw == null || raw.trim().isEmpty) return null;
  try {
    return LoanInfo.parse(raw);
  } on Object {
    return null;
  }
}

bool _isDepositDebtAsset(Asset a) =>
    a.type == AssetType.debt &&
    a.subType == AssetType.debtLend &&
    (_safeLoanInfo(a.loanInfo)?.isDeposit ?? false);

/// Returns `true` when calling `DebtService.reopenDebt` on [asset] will delete
/// at least one surviving deposit-to-expense / settlement deduction bill.
Future<bool> hasSurvivingDepositReopenDeductions(
  AppDatabase db,
  Asset asset,
) async {
  final fresh =
      await (db.select(
        db.assets,
      )..where((t) => t.id.equals(asset.id))).getSingleOrNull() ??
      asset;
  if (fresh.type != AssetType.debt || fresh.subType != AssetType.debtLend) {
    return false;
  }
  final info = _safeLoanInfo(fresh.loanInfo);
  if (info == null || !info.isDeposit) return false;
  final Set<String> candidateIds;
  if (!info.manualSettled &&
      info.deductionRecordId == null &&
      info.expenseEntries.isNotEmpty) {
    candidateIds = info.allDeductionRecordIds;
  } else if (info.deductionRecordId != null &&
      info.deductionRecordId!.isNotEmpty) {
    candidateIds = {info.deductionRecordId!};
  } else {
    return false;
  }
  if (candidateIds.isEmpty) return false;
  final rows = await (db.select(
    db.records,
  )..where((t) => t.recordId.isIn(candidateIds))).get();
  return rows.any(
    (rec) =>
        (rec.type == RecordType.expense ||
            rec.type == RecordType.reimbursable) &&
        rec.assetId == noRef &&
        rec.fromAssetId == noRef,
  );
}

/// Account detail (`/assets/:id`): unified dual-metric compact header card,
/// pinned 48dp sticky control bar (`StickyStatementYearSwitcher` + `对账模式`),
/// scroll-linked balance reveal in title bar, and unified annual statement
/// accordions for fund & credit accounts.
class AssetDetailPage extends ConsumerStatefulWidget {
  const AssetDetailPage({
    super.key,
    required this.assetId,
    this.embeddedInPane = false,
    this.pickCustomImageBytes,
    this.onDeleted,
    this.onSelectAsset,
  });

  final int assetId;
  final bool embeddedInPane;
  final Future<Uint8List?> Function()? pickCustomImageBytes;
  final VoidCallback? onDeleted;
  final ValueChanged<int>? onSelectAsset;

  @override
  ConsumerState<AssetDetailPage> createState() => _AssetDetailPageState();
}

class _AssetDetailPageState extends ConsumerState<AssetDetailPage> {
  static const double _collapseScrollThreshold = 116.0;

  final ScrollController _scrollController = ScrollController();
  bool _headerCollapsed = false;
  bool _reconMode = false;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_handleScroll);
    _scheduleResetStatementYears();
  }

  @override
  void didUpdateWidget(covariant AssetDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.assetId != widget.assetId) {
      _headerCollapsed = false;
      _reconMode = false;
      if (_scrollController.hasClients) {
        _scrollController.jumpTo(0);
      }
      _scheduleResetStatementYears();
    }
  }

  void _scheduleResetStatementYears() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final currentYear = DateTime.now().year;
      if (ref.read(creditSelectedYearProvider) != currentYear) {
        ref.read(creditSelectedYearProvider.notifier).reset();
      }
      if (ref.read(fundSelectedYearProvider) != currentYear) {
        ref.read(fundSelectedYearProvider.notifier).reset();
      }
    });
  }

  void _handleScroll() {
    if (!_scrollController.hasClients) return;
    final nextCollapsed = _scrollController.offset > _collapseScrollThreshold;
    if (nextCollapsed != _headerCollapsed) {
      setState(() => _headerCollapsed = nextCollapsed);
    }
  }

  bool _handleScrollMetrics(ScrollMetricsNotification notification) {
    if (notification.depth == 0 && notification.metrics.axis == Axis.vertical) {
      final nextCollapsed =
          notification.metrics.pixels > _collapseScrollThreshold;
      if (nextCollapsed != _headerCollapsed) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_scrollController.hasClients) return;
          final latest = _scrollController.offset > _collapseScrollThreshold;
          if (latest != _headerCollapsed) {
            setState(() => _headerCollapsed = latest);
          }
        });
      }
    }
    return false;
  }

  @override
  void dispose() {
    _scrollController
      ..removeListener(_handleScroll)
      ..dispose();
    super.dispose();
  }

  Future<void> _openCreditRepay(
    BuildContext context,
    Asset card,
    BigInt repayAmount,
  ) {
    final from = AssetExtra.parse(card.extraInfo).repayAssetId;
    return _pushRouteOrModal(
      context,
      repayRoute(card, repayAmount),
      () => RecordEditorPage(
        initialType: RecordType.transfer,
        initialTo: card.id,
        initialFrom: from,
        initialAmount: repayAmount > BigInt.zero
            ? formatMinor(repayAmount)
            : null,
        initialRemark: '信用账户还款',
      ),
      maxWidth: 900,
      maxHeight: 740,
    );
  }

  Future<void> _openEditAsset(BuildContext context, int assetId) {
    return _pushRouteOrModal(
      context,
      '/assets/$assetId/edit',
      () => AssetEditorPage(assetId: assetId),
    );
  }

  Future<void> _openRecordDetail(BuildContext context, String recordId) {
    return _pushRouteOrModal(
      context,
      '/record/$recordId',
      () => RecordDetailPage(recordId: recordId),
      maxWidth: 560,
      maxHeight: 740,
    );
  }

  Widget _buildTitleRow(
    BuildContext context,
    Asset? asset, {
    required bool isPaneBar,
  }) {
    final theme = Theme.of(context);
    final titleStyle = isPaneBar
        ? theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)
        : null;

    if (!_headerCollapsed || asset == null) {
      return Text(
        asset?.name ?? '账户详情',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: titleStyle,
      );
    }

    final hideAmount =
        asset.status == AssetStatus.hidden ||
        watchIsAssetAmountHidden(ref, asset.id);
    final balanceSummary = hideAmount
        ? (asset.type == AssetType.credit ? '***' : '余额 ***')
        : (asset.type == AssetType.credit
              ? creditBalanceLabel(asset.balanceMinor)
              : '余额 ${formatMinor(asset.balanceMinor)}');

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxPillWidth = constraints.maxWidth.isFinite
            ? (constraints.maxWidth * 0.58).clamp(0.0, 148.0)
            : 148.0;
        return Row(
          mainAxisSize: isPaneBar ? MainAxisSize.max : MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                asset.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: titleStyle,
              ),
            ),
            if (maxPillWidth >= 36.0) ...[
              const SizedBox(width: 8),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxPillWidth),
                child: Container(
                  key: const Key('asset-collapsed-balance-pill'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHighest.withValues(
                      alpha: 0.75,
                    ),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      balanceSummary,
                      maxLines: 1,
                      softWrap: false,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final assetId = widget.assetId;
    final embeddedInPane = widget.embeddedInPane;
    final asset = ref.watch(assetProvider(assetId));
    final fallbackAsset = embeddedInPane
        ? ref
              .watch(assetsProvider)
              .value
              ?.where((x) => x.id == assetId)
              .firstOrNull
        : null;
    final currentAsset = asset.value ?? fallbackAsset;
    final diyConfig =
        ref.exists(databaseProvider) || ref.exists(diyToolbarConfigProvider)
        ? ref.watch(diyToolbarConfigProvider).value
        : null;
    final showBadgeDots =
        (ref.exists(databaseProvider) || ref.exists(appSettingsProvider))
        ? ref.watch(
            appSettingsProvider.select(
              (asyncVal) => asyncVal.value?.showBadgeDots ?? true,
            ),
          )
        : true;
    final theme = Theme.of(context);

    Widget buildScrollableDetail(Asset a) {
      final isCredit = a.type == AssetType.credit;
      final isDebt = a.type == AssetType.debt;
      final isFund = !isCredit && !isDebt;
      final isDefaultAccount =
          a.status == AssetStatus.active &&
          a.type != AssetType.debt &&
          diyConfig != null &&
          diyConfig.autoSelectDefaultAccount &&
          diyConfig.defaultAccountId == a.id;

      final recordsList = ref.watch(assetRecordsProvider(a.id)).value;
      final totalRecordCount = recordsList?.length ?? 0;

      final pendingBanner = isCredit
          ? ref.watch(creditPendingBannerProvider(a)).value
          : null;
      final annualFeeProgress = isCredit
          ? ref.watch(creditAnnualFeeProgressProvider(a)).value
          : null;
      final selectedStatementYear = isCredit
          ? ref.watch(creditSelectedYearProvider)
          : ref.watch(fundSelectedYearProvider);

      return NotificationListener<ScrollMetricsNotification>(
        onNotification: _handleScrollMetrics,
        child: CustomScrollView(
          controller: _scrollController,
          slivers: [
            SliverToBoxAdapter(
              key: const ValueKey('asset-header'),
              child: _UnifiedAssetHeaderCard(
                asset: a,
                isDefaultAccount: isDefaultAccount,
                totalRecordCount: totalRecordCount,
                embeddedInPane: embeddedInPane,
                onSelectAsset: widget.onSelectAsset,
                onCreditRepay: (amount) => _openCreditRepay(context, a, amount),
              ),
            ),
            if (isCredit && pendingBanner != null)
              SliverToBoxAdapter(
                key: const ValueKey('asset-credit-pending-banner'),
                child: CreditPendingBanner(
                  asset: a,
                  banner: pendingBanner,
                  onRepay: (amount) => _openCreditRepay(context, a, amount),
                ),
              ),
            if (isCredit && annualFeeProgress != null)
              SliverToBoxAdapter(
                key: const ValueKey('asset-credit-annual-fee'),
                child: CreditAnnualFeeCard(
                  asset: a,
                  progress: annualFeeProgress,
                  onTap: () => _openEditAsset(context, a.id),
                ),
              ),
            SliverPersistentHeader(
              pinned: true,
              delegate: _StickyDetailControlBarDelegate(
                isDebt: isDebt,
                totalRecordCount: totalRecordCount,
                reconMode: _reconMode,
                selectedStatementYear: selectedStatementYear,
                colorScheme: theme.colorScheme,
                textTheme: theme.textTheme,
                onReconChanged: (v) => setState(() => _reconMode = v),
                onStatementYearChanged: (year) {
                  if (isCredit) {
                    ref.read(creditSelectedYearProvider.notifier).setYear(year);
                  } else {
                    ref.read(fundSelectedYearProvider.notifier).setYear(year);
                  }
                },
              ),
            ),
            if (isCredit)
              SliverToBoxAdapter(
                key: const ValueKey('asset-credit-section'),
                child: CreditSection(
                  asset: a,
                  reconMode: _reconMode,
                  showBadgeDots: showBadgeDots,
                  onConfigureTap: () => _openEditAsset(context, a.id),
                  onRepayAmount: (amount) =>
                      _openCreditRepay(context, a, amount),
                  onOpenRecord: (recordId) =>
                      _openRecordDetail(context, recordId),
                ),
              )
            else if (isFund)
              SliverToBoxAdapter(
                key: const ValueKey('asset-fund-monthly-section'),
                child: FundMonthlySection(
                  asset: a,
                  reconMode: _reconMode,
                  onOpenRecord: (recordId) =>
                      _openRecordDetail(context, recordId),
                ),
              )
            else
              AssetFlowSection(
                key: const ValueKey('asset-flow-section'),
                asset: a,
                reconMode: _reconMode,
                onOpenRecord: (recordId) =>
                    _openRecordDetail(context, recordId),
              ),
            SliverToBoxAdapter(
              key: const ValueKey('asset-bottom-pad'),
              child: SizedBox(height: embeddedInPane ? 64 : 96),
            ),
          ],
        ),
      );
    }

    final Widget detailBody;
    if (embeddedInPane && currentAsset != null) {
      detailBody = buildScrollableDetail(currentAsset);
    } else {
      detailBody = asset.when(
        skipLoadingOnReload: true,
        skipLoadingOnRefresh: true,
        loading: () => const Loading(),
        error: (e, _) => ErrorView(e),
        data: (a) {
          if (a == null) return const Center(child: Text('账户不存在或已删除'));
          return buildScrollableDetail(a);
        },
      );
    }

    if (embeddedInPane) {
      final showCollapsedNewRecord =
          _headerCollapsed &&
          currentAsset != null &&
          currentAsset.type != AssetType.debt;
      return Material(
        color: theme.colorScheme.surface,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 52,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: _buildTitleRow(
                        context,
                        currentAsset,
                        isPaneBar: true,
                      ),
                    ),
                    if (showCollapsedNewRecord) ...[
                      const SizedBox(width: 8),
                      TallySoftButton.icon(
                        key: const Key('asset-collapsed-new-record'),
                        compact: true,
                        onPressed: () =>
                            _openAssetNewRecord(context, currentAsset.id),
                        icon: const Icon(Icons.edit_note, size: 17),
                        label: const Text('记一笔'),
                      ),
                      const SizedBox(width: 4),
                    ],
                    if (currentAsset != null)
                      _AssetMenu(
                        asset: currentAsset,
                        key: const Key('asset-menu'),
                        embeddedInPane: true,
                        pickCustomImageBytes: widget.pickCustomImageBytes,
                        onDeleted: widget.onDeleted,
                      ),
                  ],
                ),
              ),
            ),
            Expanded(child: detailBody),
          ],
        ),
      );
    }

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isDesktopModal = isCenteredModalPopupRoute(context);
    final standaloneAsset = asset.value;
    final showCollapsedNewRecord =
        _headerCollapsed &&
        standaloneAsset != null &&
        standaloneAsset.type != AssetType.debt;

    return DesktopModalEscapeScope(
      enabled: isDesktopModal,
      child: Scaffold(
        appBar: AppBar(
          backgroundColor: theme.colorScheme.surface,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          automaticallyImplyLeading: !isDesktopModal,
          titleSpacing: isDesktop && showCollapsedNewRecord ? 8 : null,
          title: _buildTitleRow(context, standaloneAsset, isPaneBar: false),
          actions: buildModalAppBarActions(
            context,
            isModal: isDesktopModal,
            actions: [
              if (isDesktop && showCollapsedNewRecord)
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: TallySoftButton.icon(
                    key: const Key('asset-collapsed-new-record'),
                    compact: true,
                    onPressed: () =>
                        _openAssetNewRecord(context, standaloneAsset.id),
                    icon: const Icon(Icons.edit_note, size: 17),
                    label: const Text('记一笔'),
                  ),
                ),
              if (standaloneAsset != null)
                _AssetMenu(
                  asset: standaloneAsset,
                  key: const Key('asset-menu'),
                  pickCustomImageBytes: widget.pickCustomImageBytes,
                ),
            ],
          ),
        ),
        floatingActionButton: !isDesktop && showCollapsedNewRecord
            ? FloatingActionButton.extended(
                key: const Key('asset-collapsed-new-record'),
                heroTag: 'fab-asset-detail-${standaloneAsset.id}',
                onPressed: () =>
                    _openAssetNewRecord(context, standaloneAsset.id),
                icon: const Icon(Icons.add),
                label: const Text('记一笔'),
              )
            : null,
        body: isDesktop
            ? Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 820),
                  child: detailBody,
                ),
              )
            : detailBody,
      ),
    );
  }
}

/// Unified 4-row dual-metric compact header card shared by both Fund Accounts
/// (`资金账户`) and Credit Accounts (`信用账户`) so switching accounts in
/// mobile or PC master-detail has zero layout jump or visual disconnect.
class _UnifiedAssetHeaderCard extends ConsumerWidget {
  const _UnifiedAssetHeaderCard({
    required this.asset,
    required this.totalRecordCount,
    this.isDefaultAccount = false,
    this.embeddedInPane = false,
    this.onSelectAsset,
    required this.onCreditRepay,
  });

  final Asset asset;
  final int totalRecordCount;
  final bool isDefaultAccount;
  final bool embeddedInPane;
  final ValueChanged<int>? onSelectAsset;
  final ValueChanged<BigInt> onCreditRepay;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final credit = asset.type == AssetType.credit;
    final debt = asset.type == AssetType.debt;
    final isDeposit = _isDepositDebtAsset(asset);
    final info = credit ? CreditInfo.parse(asset.creditInfo) : null;
    final extra = credit ? AssetExtra.parse(asset.extraInfo) : null;

    final status = switch (asset.status) {
      AssetStatus.hidden => '已隐藏',
      AssetStatus.settled => '已结清',
      _ => null,
    };
    final countedInNetWorth = debt
        ? asset.isEffectiveAsset == 0
        : asset.isEffectiveAsset == 1;
    final accountTypeLabel = credit
        ? '信用账户'
        : debt
        ? (isDeposit ? '押金' : '借贷账户')
        : '资金账户';

    // Credit limit & interest-free calculations (synchronous fallback avoids
    // loading spinner flashes when switching cards in desktop split view).
    SharedLimitResult? sharedLimit;
    var ifcDays = 0;
    var hasActiveTemp = false;
    var totalInstallments = BigInt.zero;
    if (credit && info != null && extra != null) {
      final now = DateTime.now();
      final nowMs = now.millisecondsSinceEpoch;
      hasActiveTemp = extra.activeTempAmount(nowMs) > BigInt.zero;
      totalInstallments = calculateTotalUncreditedInstallments(
        info.installments,
      );
      ifcDays = calculateInterestFreeDays(creditInfo: info, today: now);
      final asyncShared = ref.watch(creditSharedLimitProvider(asset)).value;
      if (asyncShared != null) {
        sharedLimit = asyncShared;
      } else {
        final singleLimit =
            asset.initMoneyMinor + extra.activeTempAmount(nowMs);
        final dispBal = calculateCardDisplayBalance(
          asset.balanceMinor,
          info.installments,
        );
        sharedLimit = SharedLimitResult(
          effectiveTotalLimit: singleLimit,
          usableLimit: singleLimit + dispBal,
          groupDisplayBalance: dispBal,
          isShared: info.sharedLimitAssetId != null,
          isPrimary: info.sharedLimitAssetId == null,
        );
      }
    }

    // Current-month inflow/outflow & foreign currency conversion for Fund Accounts.
    var monthInflow = BigInt.zero;
    var monthOutflow = BigInt.zero;
    String? fxBaseSummary;
    if (!credit && !debt) {
      final now = DateTime.now();
      final groups = ref.watch(assetMonthGroupsProvider(asset.id));
      final currMonth = groups
          .where((g) => g.year == now.year && g.month == now.month)
          .firstOrNull;
      if (currMonth != null) {
        monthInflow = currMonth.inflow;
        monthOutflow = currMonth.outflow;
      }

      final normCurr = normalizeCurrency(asset.currency);
      if (normCurr != null && normCurr != baseCurrency) {
        final currencies = ref.watch(currenciesProvider).value ?? const [];
        final rates = RateTable.usable([
          for (final c in currencies)
            (code: c.code, rateToAnchor: c.rateToAnchor),
        ]);
        final converted = rates.convert(
          asset.balanceMinor,
          normCurr,
          baseCurrency,
        );
        fxBaseSummary = '折合 $baseCurrency ${formatMinor(converted)}';
      }
    }

    final hideGlobal = watchHideAssetMoney(ref);
    final hiddenAssetIds = watchAssetListDisplayPrefs(ref).hiddenAmountAssetIds;
    final hideAmount =
        hideGlobal ||
        asset.status == AssetStatus.hidden ||
        hiddenAssetIds.contains(asset.id);
    final allAssetsAsync = credit ? ref.watch(assetsProvider) : null;
    final allAssets = allAssetsAsync?.value ?? const <Asset>[];

    var hideSharedLimit = hideAmount;
    if (!hideSharedLimit &&
        credit &&
        info != null &&
        sharedLimit != null &&
        (sharedLimit.isShared || info.sharedLimitAssetId != null)) {
      if (ref.exists(databaseProvider) &&
          allAssetsAsync != null &&
          !allAssetsAsync.hasValue &&
          !allAssetsAsync.hasError) {
        hideSharedLimit = true;
      } else {
        final poolMasked = propagateSharedCreditPoolMaskedAssetIds(
          baseMaskedAssetIds: hiddenAssetIds,
          accounts: <({int id, int type, int status, String? creditInfo})>[
            for (final cand in allAssets)
              (
                id: cand.id,
                type: cand.type,
                status: cand.status,
                creditInfo: cand.creditInfo,
              ),
          ],
        );
        if (poolMasked.contains(asset.id)) {
          hideSharedLimit = true;
        }
      }
    }
    String? sharedPoolTriggerLabel;
    if (credit && sharedLimit != null && sharedLimit.isShared) {
      if (sharedLimit.isPrimary) {
        sharedPoolTriggerLabel = '共享额度（共 ${sharedLimit.memberIds.length} 张） ›';
      } else {
        final primaryCard = allAssets
            .where((c) => c.id == sharedLimit!.primaryCardId)
            .firstOrNull;
        sharedPoolTriggerLabel = primaryCard != null
            ? '共享主卡：${primaryCard.name} ›'
            : '共享额度 ›';
      }
    }
    if (hideAmount && fxBaseSummary != null) {
      fxBaseSummary = '折合 $baseCurrency ***';
    }

    final actionButtons = <Widget>[
      if (credit)
        TallySoftButton.icon(
          key: const Key('credit-repay'),
          compact: true,
          minimumSize: const Size(0, 36),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          icon: const Icon(Icons.payments_outlined, size: 17),
          label: const FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('还款', maxLines: 1, softWrap: false),
          ),
          onPressed: () {
            final repayAmount = (!hideAmount && asset.balanceMinor.isNegative)
                ? -asset.balanceMinor
                : BigInt.zero;
            onCreditRepay(repayAmount);
          },
        ),
      if (!debt)
        TallySoftButton.icon(
          key: const Key('asset-detail-new-record'),
          compact: true,
          minimumSize: const Size(0, 36),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          icon: const Icon(Icons.edit_note, size: 17),
          label: const FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('记一笔', maxLines: 1, softWrap: false),
          ),
          onPressed: () => _openAssetNewRecord(context, asset.id),
        ),
      if (!credit && !debt)
        TallySoftButton.icon(
          key: const Key('asset-detail-deposits'),
          compact: true,
          minimumSize: const Size(0, 36),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          icon: const Icon(Icons.lock_clock_outlined, size: 17),
          label: const FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('定期存款', maxLines: 1, softWrap: false),
          ),
          onPressed: () => _pushRouteOrModal(
            context,
            '/deposits?assetId=${asset.id}',
            () => SavingsDepositHubPage(
              initialTab: 1,
              initialDepositAssetId: asset.id,
            ),
            maxWidth: 860,
            maxHeight: 740,
          ),
        ),
      if (credit)
        TallySoftButton.icon(
          key: const Key('asset-detail-installments'),
          compact: true,
          minimumSize: const Size(0, 36),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          icon: const Icon(Icons.calendar_view_month_outlined, size: 17),
          label: const FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('分期管理', maxLines: 1, softWrap: false),
          ),
          onPressed: () => _pushRouteOrModal(
            context,
            '/installments',
            () => const InstallmentPage(),
            maxWidth: 860,
            maxHeight: 740,
          ),
        ),
      if (debt)
        TallySoftButton.icon(
          key: const Key('asset-detail-debt'),
          compact: true,
          minimumSize: const Size(0, 36),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          icon: const Icon(Icons.swap_horiz_outlined, size: 17),
          label: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              isDeposit ? '押金详情' : '借贷详情',
              maxLines: 1,
              softWrap: false,
            ),
          ),
          onPressed: () => _pushRouteOrModal(
            context,
            '/debts/${asset.id}',
            () => DebtDetailPage(debtId: asset.id),
            maxWidth: 680,
            maxHeight: 740,
            replaceIfPageCanPop: true,
            embeddedInPane: embeddedInPane,
          ),
        ),
    ];

    final remarkText = asset.remark != null && asset.remark!.trim().isNotEmpty
        ? asset.remark!.trim()
        : null;

    final cardColor = isDark
        ? scheme.surfaceContainerLow
        : Color.lerp(
            scheme.surfaceContainerLow,
            scheme.surfaceContainer,
            0.55,
          )!;

    return Card(
      margin: const EdgeInsets.fromLTRB(16, 10, 16, 8),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      color: cardColor,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Row 1: Avatar + Identity Tags + Optional Interest-Free Badge
            Row(
              children: [
                AssetIconAvatar(
                  iconKey: asset.icon,
                  colorHex: asset.color,
                  name: asset.name,
                  assetType: asset.type,
                  subType: asset.subType,
                  size: 36,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        accountTypeLabel,
                        style: theme.textTheme.labelLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (asset.currency != null &&
                          asset.currency!.trim().isNotEmpty)
                        _HeaderMetaPill(label: asset.currency!.trim()),
                      if (status != null) _HeaderMetaPill(label: status),
                      if (!countedInNetWorth)
                        const _HeaderMetaPill(label: '不计入总资产'),
                      if (isDefaultAccount)
                        _HeaderMetaPill(
                          key: const Key('asset-detail-default-chip'),
                          label: '默认账户',
                          bgColor: scheme.secondaryContainer,
                          fgColor: scheme.onSecondaryContainer,
                        ),
                      if (credit && ifcDays > 0)
                        _HeaderMetaPill(
                          label: '今日享 $ifcDays 天免息期',
                          bgColor: scheme.primaryContainer,
                          fgColor: scheme.onPrimaryContainer,
                        ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),

            // Row 2: Symmetrical Dual-Column Core Metrics
            if (credit && sharedLimit != null)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 11,
                    child: _HeaderMetricBlock(
                      label: !hideAmount && asset.balanceMinor > BigInt.zero
                          ? '当前溢存款'
                          : '当前欠款',
                      valueKey: const Key('credit-current-debt'),
                      value: hideAmount
                          ? '***'
                          : formatMinor(asset.balanceMinor.abs()),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 11,
                    child: _HeaderMetricBlock(
                      label: sharedLimit.isShared ? '共享剩余额度' : '可用额度',
                      valueKey: const Key('credit-usable-limit'),
                      value: hideSharedLimit
                          ? '***'
                          : formatMinor(sharedLimit.targetUsableLimit),
                    ),
                  ),
                ],
              )
            else if (!debt)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 11,
                    child: _HeaderMetricBlock(
                      label: '当前余额',
                      valueKey: const Key('asset-detail-balance'),
                      value: hideAmount
                          ? '***'
                          : formatMinor(asset.balanceMinor),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 11,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '本月流入 / 流出',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Container(
                          height: 30,
                          alignment: Alignment.centerLeft,
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Row(
                              key: const Key('asset-detail-month-flow'),
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  hideAmount
                                      ? '***'
                                      : '+${formatMinor(monthInflow)}',
                                  style: theme.textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: hideAmount
                                        ? null
                                        : (isDark
                                              ? Colors.green.shade300
                                              : Colors.green.shade700),
                                  ),
                                ),
                                Text(
                                  ' / ',
                                  style: theme.textTheme.titleSmall?.copyWith(
                                    color: scheme.outline,
                                  ),
                                ),
                                Text(
                                  hideAmount
                                      ? '***'
                                      : '-${formatMinor(monthOutflow)}',
                                  style: theme.textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              )
            else
              _HeaderMetricBlock(
                label: '当前余额',
                valueKey: const Key('asset-detail-balance'),
                value: hideAmount ? '***' : formatMinor(asset.balanceMinor),
              ),

            const SizedBox(height: 8),

            // Row 3: Compact Single-Line Metadata Summary
            if (credit && info != null && sharedLimit != null)
              Wrap(
                spacing: 12,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (sharedPoolTriggerLabel != null)
                    Material(
                      color: scheme.primaryContainer.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(999),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        key: const Key('credit-shared-pool-trigger'),
                        onTap: () => _showSharedCreditPoolSheet(
                          context: context,
                          currentCard: asset,
                          sharedLimit: sharedLimit!,
                          hideSharedLimit: hideSharedLimit,
                          embeddedInPane: embeddedInPane,
                          onSelectAsset: onSelectAsset,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          child: Text(
                            sharedPoolTriggerLabel,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onPrimaryContainer,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                    ),
                  Text(
                    '${hasActiveTemp ? '总额度(含临额)' : '总额度'} ${hideSharedLimit ? '***' : formatMinor(sharedLimit.targetEffectiveTotalLimit)}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  Text(
                    info.configured
                        ? '账单日 ${creditDayLabel(info.billDay)} · 还款日 ${creditRepaymentSummaryLabel(info)}'
                        : '尚未设置账单日与还款日',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  if (totalInstallments > BigInt.zero)
                    Text(
                      '分期未入账 ${hideAmount ? '***' : formatMinor(totalInstallments)}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.error,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  if (remarkText != null)
                    Text(
                      remarkText,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              )
            else
              Wrap(
                spacing: 12,
                runSpacing: 2,
                children: [
                  if (fxBaseSummary != null)
                    Text(
                      fxBaseSummary,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  Text(
                    '累计 $totalRecordCount 笔流水',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  if (remarkText != null)
                    Text(
                      remarkText,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),

            // Row 4: Unified Primary + Secondary Action Buttons
            if (actionButtons.isNotEmpty) ...[
              const SizedBox(height: 12),
              LayoutBuilder(
                builder: (context, constraints) {
                  if (constraints.maxWidth >= 460) {
                    return Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        for (final btn in actionButtons)
                          ConstrainedBox(
                            constraints: const BoxConstraints(minWidth: 112),
                            child: btn,
                          ),
                      ],
                    );
                  }
                  return Row(
                    children: [
                      for (var i = 0; i < actionButtons.length; i++) ...[
                        if (i > 0) const SizedBox(width: 8),
                        Expanded(child: actionButtons[i]),
                      ],
                    ],
                  );
                },
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _HeaderMetaPill extends StatelessWidget {
  const _HeaderMetaPill({
    super.key,
    required this.label,
    this.bgColor,
    this.fgColor,
  });

  final String label;
  final Color? bgColor;
  final Color? fgColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: bgColor ?? scheme.surfaceContainerHighest.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        maxLines: 1,
        softWrap: false,
        style: theme.textTheme.labelSmall?.copyWith(
          color: fgColor ?? scheme.onSurfaceVariant,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}

class _HeaderMetricBlock extends StatelessWidget {
  const _HeaderMetricBlock({
    required this.label,
    required this.value,
    this.valueKey,
  });

  final String label;
  final String value;
  final Key? valueKey;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.labelMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 2),
        Container(
          height: 30,
          alignment: Alignment.centerLeft,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              key: valueKey,
              maxLines: 1,
              softWrap: false,
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w700,
                height: 1.2,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Pinned 48dp single-row control bar shared across Fund, Credit, and Debt
/// accounts:
/// - Left: shared 34dp `StickyStatementYearSwitcher` on Fund & Credit accounts;
///   tonal `明细 · N 笔` badge at the same height on Debt accounts.
/// - Right: always-visible `对账模式` toggle.
class _StickyDetailControlBarDelegate extends SliverPersistentHeaderDelegate {
  const _StickyDetailControlBarDelegate({
    required this.isDebt,
    required this.totalRecordCount,
    required this.reconMode,
    required this.selectedStatementYear,
    required this.colorScheme,
    required this.textTheme,
    required this.onReconChanged,
    required this.onStatementYearChanged,
  });

  final bool isDebt;
  final int totalRecordCount;
  final bool reconMode;
  final int selectedStatementYear;
  final ColorScheme colorScheme;
  final TextTheme textTheme;
  final ValueChanged<bool> onReconChanged;
  final ValueChanged<int> onStatementYearChanged;

  @override
  double get minExtent => 48.0;

  @override
  double get maxExtent => 48.0;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    return Material(
      key: const Key('asset-sticky-control-bar'),
      color: colorScheme.surface,
      child: Container(
        height: 48.0,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final compact = constraints.maxWidth < 380;
            return Row(
              children: [
                Flexible(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: isDebt
                          ? Container(
                              height: 34,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                              ),
                              decoration: BoxDecoration(
                                color: colorScheme.surfaceContainerHighest
                                    .withValues(alpha: 0.5),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.receipt_long_outlined,
                                    size: 15,
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    '明细 · $totalRecordCount 笔',
                                    maxLines: 1,
                                    softWrap: false,
                                    style: textTheme.labelLarge?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            )
                          : StickyStatementYearSwitcher(
                              selectedYear: selectedStatementYear,
                              compact: compact,
                              onYearChanged: onStatementYearChanged,
                            ),
                    ),
                  ),
                ),
                SizedBox(width: compact ? 6 : 8),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '对账模式',
                      maxLines: 1,
                      softWrap: false,
                      style: textTheme.labelMedium?.copyWith(
                        color: reconMode
                            ? colorScheme.primary
                            : colorScheme.onSurfaceVariant,
                        fontWeight: reconMode
                            ? FontWeight.w600
                            : FontWeight.w500,
                      ),
                    ),
                    SizedBox(width: compact ? 2 : 4),
                    SizedBox(
                      height: compact ? 30 : 32,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Switch(
                          key: const Key('reconciliation-switch'),
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          value: reconMode,
                          onChanged: onReconChanged,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  @override
  bool shouldRebuild(covariant _StickyDetailControlBarDelegate oldDelegate) {
    return isDebt != oldDelegate.isDebt ||
        totalRecordCount != oldDelegate.totalRecordCount ||
        reconMode != oldDelegate.reconMode ||
        selectedStatementYear != oldDelegate.selectedStatementYear ||
        colorScheme != oldDelegate.colorScheme ||
        textTheme != oldDelegate.textTheme;
  }
}

/// Route that opens a transfer from the default repay account into [card].
///
/// Passes both `amount` (for same-currency source prefill) and `toAmount`
/// (`C-08.3`: exact repayment amount in [card]'s own currency when the source
/// account has a different currency).
String repayRoute(Asset card, BigInt amount) {
  final from = AssetExtra.parse(card.extraInfo).repayAssetId;
  final formatted = amount > BigInt.zero ? formatMinor(amount) : null;
  return Uri(
    path: '/record/new',
    queryParameters: {
      'type': '${RecordType.transfer}',
      'to': '${card.id}',
      'from': ?from?.toString(),
      if (formatted != null) 'amount': formatted,
      if (formatted != null) 'toAmount': formatted,
      'remark': '信用账户还款',
    },
  ).toString();
}

enum _Action {
  trend,
  edit,
  customizeIcon,
  adjust,
  hide,
  unhide,
  settle,
  unsettle,
  delete,
}

class _AssetMenu extends ConsumerStatefulWidget {
  const _AssetMenu({
    super.key,
    required this.asset,
    this.embeddedInPane = false,
    this.pickCustomImageBytes,
    this.onDeleted,
  });

  final Asset asset;
  final bool embeddedInPane;
  final Future<Uint8List?> Function()? pickCustomImageBytes;
  final VoidCallback? onDeleted;

  @override
  ConsumerState<_AssetMenu> createState() => _AssetMenuState();
}

class _AssetMenuState extends ConsumerState<_AssetMenu> {
  final ids = CommandIds();
  int _actionSeq = 0;

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _customizeIcon(Asset a) async {
    if (!mounted) return;
    final picked = await showAssetVisualPicker(
      context,
      initialIcon: a.icon.isEmpty ? null : a.icon,
      initialColor: a.color,
      assetType: a.type,
      subType: a.subType,
      previewName: a.name,
      pickCustomImageBytes: widget.pickCustomImageBytes,
    );
    if (picked == null || !mounted) return;
    final service = await ref.read(ledgerServiceProvider.future);
    final counted = a.type == AssetType.debt
        ? a.isEffectiveAsset == 0
        : a.isEffectiveAsset == 1;
    final seq = _actionSeq++;
    await service.updateAsset(
      commandId: ids.forPayload([
        'customize-icon',
        a.id,
        picked.icon,
        picked.colorHex,
        seq,
      ]),
      assetId: a.id,
      name: a.name,
      icon: picked.icon,
      color: picked.colorHex,
      subType: a.subType,
      remark: a.remark,
      groupName: a.groupName,
      currency: a.currency,
      countedInNetWorth: counted,
      creditInfo: a.creditInfo,
      extraInfo: a.extraInfo,
    );
    await syncDesktopWidgetsBestEffort(ref);
  }

  Future<void> _run(_Action action) async {
    final a = widget.asset;
    try {
      final service = await ref.read(ledgerServiceProvider.future);
      switch (action) {
        case _Action.trend:
          if (mounted) {
            await _pushRouteOrModal(
              context,
              '/stats/trend?assetId=${a.id}',
              () => AssetTrendPage(initialAssetId: a.id),
              maxWidth: 860,
              maxHeight: 740,
            );
          }
        case _Action.edit:
          if (mounted) {
            if (a.type == AssetType.debt) {
              await _pushRouteOrModal(
                context,
                '/debts/${a.id}/edit',
                () => DebtEditorPage(debtId: a.id),
              );
            } else {
              await _pushRouteOrModal(
                context,
                '/assets/${a.id}/edit',
                () => AssetEditorPage(assetId: a.id),
              );
            }
          }
        case _Action.customizeIcon:
          await _customizeIcon(a);
        case _Action.adjust:
          if (a.type != AssetType.debt) {
            await _adjust(a);
          }
        case _Action.hide ||
            _Action.unhide ||
            _Action.settle ||
            _Action.unsettle:
          final seq = _actionSeq++;
          if (a.type == AssetType.debt && action == _Action.settle) {
            if (_isDepositDebtAsset(a) && a.balanceMinor > BigInt.zero) {
              if (!mounted) return;
              final choice = await showTallyAdaptiveSheetOrDialog<String>(
                context: context,
                maxDialogWidth: 420,
                builder: (ctx) => Consumer(
                  builder: (ctx, modalRef, _) {
                    final hideDebt = watchIsAssetAmountHidden(modalRef, a.id);
                    final remText = hideDebt
                        ? '***'
                        : formatMinor(a.balanceMinor);
                    final theme = Theme.of(ctx);
                    final cs = theme.colorScheme;
                    return TallyModalScaffold(
                      title: '手动结清“${a.name}”？',
                      body: Text(
                        '当前仍有待退押金 $remText。直接清零结清仅将待退余额归零，不会计入支出统计。\n\n'
                        '若属于违约不退、定金抵尾款或押金抵扣消费，建议点击“去转为支出”。',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: cs.onSurfaceVariant,
                          height: 1.45,
                        ),
                      ),
                      actions: [
                        TallySoftButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: const Text('取消'),
                        ),
                        TallySoftButton(
                          key: const Key('confirm_force_settle_deposit_button'),
                          onPressed: () => Navigator.pop(ctx, 'force_settle'),
                          child: const Text('直接清零结清'),
                        ),
                        FilledButton(
                          key: const Key('go_convert_deposit_expense_button'),
                          onPressed: () => Navigator.pop(ctx, 'convert'),
                          child: const Text('去转为支出'),
                        ),
                      ],
                    );
                  },
                ),
              );
              if (!mounted || choice == null) return;
              if (choice == 'convert') {
                await _pushRouteOrModal(
                  context,
                  '/debts/${a.id}',
                  () => DebtDetailPage(debtId: a.id),
                  maxWidth: 680,
                  maxHeight: 740,
                  replaceIfPageCanPop: true,
                  embeddedInPane: widget.embeddedInPane,
                );
                return;
              }
              if (choice != 'force_settle') return;
            }
            final debtService = await ref.read(debtServiceProvider.future);
            await debtService.settleDebt(
              commandId: ids.forPayload(['settle-debt', a.id, seq]),
              debtId: a.id,
            );
          } else if (a.type == AssetType.debt &&
              (action == _Action.unsettle || action == _Action.unhide)) {
            if (action == _Action.unsettle) {
              final db = await ref.read(databaseProvider.future);
              final willWithdrawConverted =
                  await hasSurvivingDepositReopenDeductions(db, a);
              if (willWithdrawConverted) {
                if (!mounted) return;
                final ok = await confirm(
                  context,
                  title: '恢复押金“${a.name}”？',
                  message: '恢复后将一并撤回关联的转支出/扣损账单，并恢复待退押金余额。',
                  ok: '确认恢复',
                );
                if (!ok || !mounted) return;
              }
            }
            final debtService = await ref.read(debtServiceProvider.future);
            await debtService.reopenDebt(
              commandId: ids.forPayload(['reopen-debt', a.id, seq]),
              debtId: a.id,
            );
          } else {
            final status = switch (action) {
              _Action.hide => AssetStatus.hidden,
              _Action.settle => AssetStatus.settled,
              _ => AssetStatus.active,
            };
            await service.setAssetStatus(
              commandId: ids.forPayload(['status', a.id, status, seq]),
              assetId: a.id,
              status: status,
            );
          }
          await syncDesktopWidgetsBestEffort(ref);
        case _Action.delete:
          if (!mounted) return;
          final isDebt = a.type == AssetType.debt;
          final isDeposit = _isDepositDebtAsset(a);
          final ok = await confirm(
            context,
            title: isDeposit ? '删除押金“${a.name}”？' : '删除“${a.name}”？',
            message: isDebt
                ? (isDeposit
                      ? '删除该押金将同时删除其关联流水与已转支出账单，并回滚关联资金账户余额。此操作不可恢复。'
                      : '删除该借贷将同时删除其关联的借贷流水，并回滚关联资金账户余额。此操作不可恢复。')
                : '只有没有任何账单的账户可以删除。',
            ok: '删除',
          );
          if (!ok) return;
          if (isDebt) {
            final debtService = await ref.read(debtServiceProvider.future);
            await debtService.deleteDebt(
              commandId: ids.forPayload(['delete-debt', a.id]),
              debtId: a.id,
            );
          } else {
            await service.deleteAsset(
              commandId: ids.forPayload(['delete', a.id]),
              assetId: a.id,
            );
          }
          await syncDesktopWidgetsBestEffort(ref);
          if (mounted) {
            if (widget.embeddedInPane) {
              widget.onDeleted?.call();
            } else {
              final route = ModalRoute.of(context);
              if (route != null && route.settings is! Page) {
                await Navigator.of(context).maybePop();
              } else if (GoRouter.maybeOf(context)?.canPop() ?? false) {
                context.pop();
              } else {
                await Navigator.of(context).maybePop();
              }
            }
          }
      }
    } catch (e) {
      _toast(safeMessage(e));
    }
  }

  Future<void> _adjust(Asset asset) async {
    if (!mounted) return;
    final credit = asset.type == AssetType.credit;
    final initialText = formatMinor(
      credit ? -asset.balanceMinor : asset.balanceMinor,
    );
    final value = await showTallyAdaptiveSheetOrDialog<String>(
      context: context,
      maxDialogWidth: 420,
      builder: (_) => _AdjustBalancePanel(
        assetName: asset.name,
        isCredit: credit,
        initialText: initialText,
      ),
    );
    if (value == null || !mounted) return;
    final text = value.trim();
    final negative = text.startsWith('-');
    var target = _parseAmount(negative ? text.substring(1) : text);
    if (negative) target = -target;
    if (credit) target = -target;
    final db = await ref.read(databaseProvider.future);
    final bookId = await _readCurrentBookId(db);
    final service = LedgerService(db);
    final seq = _actionSeq++;
    final opTimeMs = DateTime.now().millisecondsSinceEpoch;
    await service.adjustBalance(
      commandId: ids.forPayload([
        'adjust',
        asset.id,
        target.toJson(),
        opTimeMs,
        seq,
      ]),
      assetId: asset.id,
      target: target,
      bookId: bookId,
      recordTime: opTimeMs,
    );
    await syncDesktopWidgetsBestEffort(ref);
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.asset;
    return PopupMenuButton<_Action>(
      onSelected: (v) => _run(v),
      itemBuilder: (_) => [
        const PopupMenuItem(
          key: Key('menu-trend'),
          value: _Action.trend,
          child: Text('资产趋势'),
        ),
        const PopupMenuItem(value: _Action.edit, child: Text('编辑账户')),
        const PopupMenuItem(
          key: Key('menu-customize-icon'),
          value: _Action.customizeIcon,
          child: Text('更换图标'),
        ),
        if (a.type != AssetType.debt)
          const PopupMenuItem(
            key: Key('menu-adjust'),
            value: _Action.adjust,
            child: Text('调整余额'),
          ),
        if (a.status == AssetStatus.hidden)
          const PopupMenuItem(value: _Action.unhide, child: Text('取消隐藏'))
        else if (a.type != AssetType.debt)
          const PopupMenuItem(value: _Action.hide, child: Text('隐藏账户')),
        if (a.status == AssetStatus.settled)
          const PopupMenuItem(value: _Action.unsettle, child: Text('恢复为正常'))
        else
          const PopupMenuItem(value: _Action.settle, child: Text('标记为已结清')),
        const PopupMenuItem(value: _Action.delete, child: Text('删除账户')),
      ],
    );
  }
}

class _AdjustBalancePanel extends StatefulWidget {
  const _AdjustBalancePanel({
    required this.assetName,
    required this.isCredit,
    required this.initialText,
  });

  final String assetName;
  final bool isCredit;
  final String initialText;

  @override
  State<_AdjustBalancePanel> createState() => _AdjustBalancePanelState();
}

class _AdjustBalancePanelState extends State<_AdjustBalancePanel> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialText);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);

    final cancelButton = TallySoftButton(
      onPressed: () => Navigator.pop(context),
      child: const Text('取消'),
    );
    final saveButton = FilledButton(
      key: const Key('adjust-save'),
      onPressed: () => Navigator.pop(context, _controller.text),
      child: const Text('保存'),
    );

    final titleText = '调整“${widget.assetName}”${widget.isCredit ? '欠款' : '余额'}';

    return Padding(
      padding: EdgeInsets.fromLTRB(20, isDialog ? 16 : 12, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isDialog)
            Row(
              children: [
                Expanded(
                  child: Text(
                    titleText,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                CloseButton(onPressed: () => Navigator.pop(context)),
              ],
            )
          else
            Text(
              titleText,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          const SizedBox(height: 14),
          TextField(
            key: const Key('adjust-amount'),
            controller: _controller,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(
              decimal: true,
              signed: true,
            ),
            decoration: InputDecoration(
              helperText: widget.isCredit
                  ? '填当前实际欠款（溢存款填负数）；会生成一条“余额变更”记录'
                  : '会生成一条“余额变更”记录',
            ),
          ),
          const SizedBox(height: 20),
          if (isDialog)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [cancelButton, const SizedBox(width: 10), saveButton],
            )
          else
            Row(
              children: [
                Expanded(child: cancelButton),
                const SizedBox(width: 12),
                Expanded(child: saveButton),
              ],
            ),
        ],
      ),
    );
  }
}

Future<void> _showSharedCreditPoolSheet({
  required BuildContext context,
  required Asset currentCard,
  required SharedLimitResult sharedLimit,
  required bool hideSharedLimit,
  required bool embeddedInPane,
  ValueChanged<int>? onSelectAsset,
}) async {
  final targetAsset = await showTallyAdaptiveSheetOrDialog<Asset>(
    context: context,
    maxDialogWidth: 460,
    builder: (ctx) => _SharedCreditPoolSheet(
      currentCardId: currentCard.id,
      sharedLimit: sharedLimit,
      hideSharedLimit: hideSharedLimit,
    ),
  );
  if (targetAsset == null ||
      targetAsset.id == currentCard.id ||
      !context.mounted) {
    return;
  }
  if (embeddedInPane &&
      onSelectAsset != null &&
      targetAsset.status == AssetStatus.active) {
    onSelectAsset(targetAsset.id);
    return;
  }
  await _pushRouteOrModal(
    context,
    '/assets/${targetAsset.id}',
    () => AssetDetailPage(assetId: targetAsset.id),
    maxWidth: 680,
    maxHeight: 740,
    replaceIfPageCanPop: !embeddedInPane,
    embeddedInPane: embeddedInPane,
  );
}

class _SharedCreditPoolSheet extends ConsumerStatefulWidget {
  const _SharedCreditPoolSheet({
    required this.currentCardId,
    required this.sharedLimit,
    required this.hideSharedLimit,
  });

  final int currentCardId;
  final SharedLimitResult sharedLimit;
  final bool hideSharedLimit;

  @override
  ConsumerState<_SharedCreditPoolSheet> createState() =>
      _SharedCreditPoolSheetState();
}

class _SharedCreditPoolSheetState
    extends ConsumerState<_SharedCreditPoolSheet> {
  final CommandIds _ids = CommandIds();
  int _manageSeq = 0;
  bool _managingMembers = false;
  bool _savingMembers = false;
  Set<int> _draftMemberIds = <int>{};
  String? _manageError;

  static int? _safeSharedParentId(String? rawCreditInfo) {
    if (rawCreditInfo == null || rawCreditInfo.trim().isEmpty) return null;
    try {
      return CreditInfo.parse(rawCreditInfo).sharedLimitAssetId;
    } on Failure {
      return null;
    }
  }

  static CreditInfo _safeCreditInfo(String? rawCreditInfo) {
    if (rawCreditInfo == null || rawCreditInfo.trim().isEmpty) {
      return CreditInfo();
    }
    try {
      return CreditInfo.parse(rawCreditInfo);
    } on Failure {
      return CreditInfo();
    }
  }

  static AssetExtra _safeAssetExtra(String? rawExtraInfo) {
    if (rawExtraInfo == null || rawExtraInfo.trim().isEmpty) {
      return AssetExtra();
    }
    try {
      return AssetExtra.parse(rawExtraInfo);
    } on Failure {
      return AssetExtra();
    }
  }

  Future<void> _saveManagedMembers(Asset primaryCard) async {
    if (_savingMembers) return;
    setState(() {
      _savingMembers = true;
      _manageError = null;
    });
    try {
      final service = await ref.read(ledgerServiceProvider.future);
      final desired = Set<int>.of(_draftMemberIds);
      final sorted = desired.toList()..sort();
      final seq = _manageSeq++;
      await service.updateSharedLimitMembers(
        commandId: _ids.forPayload([
          'shared-pool-members',
          primaryCard.id,
          sorted,
          seq,
        ]),
        primaryAssetId: primaryCard.id,
        memberAssetIds: desired,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (!mounted) return;
      final poolDissolved = desired.isEmpty;
      final currentCardUnbound =
          widget.currentCardId != primaryCard.id &&
          !desired.contains(widget.currentCardId);
      if (poolDissolved || currentCardUnbound) {
        Navigator.of(context).pop();
        return;
      }
      setState(() {
        _managingMembers = false;
        _savingMembers = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _savingMembers = false;
        _manageError = safeMessage(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final hideGlobal = watchHideAssetMoney(ref);
    final hiddenAssetIds = watchAssetListDisplayPrefs(ref).hiddenAmountAssetIds;
    final allCardsAsync = ref.watch(allCreditCardsProvider);
    final allCards = allCardsAsync.value ?? const <Asset>[];
    final currencies = ref.watch(currenciesProvider).value ?? const [];
    final rateTable = RateTable.usable([
      for (final c in currencies) (code: c.code, rateToAnchor: c.rateToAnchor),
    ]);

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final byId = <int, Asset>{for (final c in allCards) c.id: c};
    final groupCards = <SharedGroupCard>[
      for (final c in allCards)
        SharedGroupCard(
          id: c.id,
          balanceMinor: c.balanceMinor,
          initMoneyMinor: c.initMoneyMinor,
          status: c.status,
          currency: c.currency,
          creditInfo: _safeCreditInfo(c.creditInfo),
          extraInfo: _safeAssetExtra(c.extraInfo),
        ),
    ];
    final currentCard = byId[widget.currentCardId];
    final effectiveSharedLimit = (currentCard != null && groupCards.isNotEmpty)
        ? calculateSharedLimit(
            targetCard: SharedGroupCard(
              id: currentCard.id,
              balanceMinor: currentCard.balanceMinor,
              initMoneyMinor: currentCard.initMoneyMinor,
              status: currentCard.status,
              currency: currentCard.currency,
              creditInfo: _safeCreditInfo(currentCard.creditInfo),
              extraInfo: _safeAssetExtra(currentCard.extraInfo),
            ),
            allCards: groupCards,
            nowMs: nowMs,
            rateTable: rateTable,
          )
        : widget.sharedLimit;

    final poolMasked = allCards.isEmpty
        ? const <int>{}
        : propagateSharedCreditPoolMaskedAssetIds(
            baseMaskedAssetIds: hiddenAssetIds,
            accounts: <({int id, int type, int status, String? creditInfo})>[
              for (final c in allCards)
                (
                  id: c.id,
                  type: c.type,
                  status: c.status,
                  creditInfo: c.creditInfo,
                ),
            ],
          );

    var effectiveHideSharedLimit =
        hideGlobal ||
        widget.hideSharedLimit ||
        hiddenAssetIds.contains(widget.currentCardId) ||
        currentCard?.status == AssetStatus.hidden;
    if (!effectiveHideSharedLimit) {
      if (ref.exists(databaseProvider) &&
          !allCardsAsync.hasValue &&
          !allCardsAsync.hasError) {
        effectiveHideSharedLimit = true;
      } else if (poolMasked.contains(widget.currentCardId) ||
          effectiveSharedLimit.memberIds.any(poolMasked.contains)) {
        effectiveHideSharedLimit = true;
      }
    }

    final primaryCard = byId[effectiveSharedLimit.primaryCardId];
    final parentsWithChildren = <int>{};
    for (final c in allCards) {
      final parentId = _safeSharedParentId(c.creditInfo);
      if (parentId != null && parentId > 0 && parentId != c.id) {
        parentsWithChildren.add(parentId);
      }
    }
    final existingMemberIds = primaryCard == null
        ? const <int>{}
        : <int>{
            for (final c in allCards)
              if (c.id != primaryCard.id &&
                  _safeSharedParentId(c.creditInfo) == primaryCard.id)
                c.id,
          };

    if (_managingMembers && primaryCard != null) {
      final primaryIsInactive = primaryCard.status != AssetStatus.active;
      final candidates = allCards
          .where((c) {
            if (c.id == primaryCard.id) return false;
            if (existingMemberIds.contains(c.id)) return true;
            if (primaryIsInactive) return false;
            return c.status == AssetStatus.active &&
                _safeSharedParentId(c.creditInfo) == null &&
                !parentsWithChildren.contains(c.id);
          })
          .toList(growable: false);

      final allCandidatesSelected =
          candidates.isNotEmpty &&
          candidates.every((c) => _draftMemberIds.contains(c.id));

      final cancelButton = TallySoftButton(
        key: const Key('shared-pool-manage-cancel-btn'),
        onPressed: _savingMembers
            ? null
            : () => setState(() {
                _managingMembers = false;
                _manageError = null;
              }),
        child: const Text('取消'),
      );
      final saveButton = FilledButton(
        key: const Key('shared-pool-manage-save-btn'),
        onPressed: _savingMembers
            ? null
            : () => _saveManagedMembers(primaryCard),
        child: Text(_savingMembers ? '保存中…' : '保存'),
      );

      return SingleChildScrollView(
        key: const Key('credit-shared-pool-manage-view'),
        padding: EdgeInsets.fromLTRB(16, isDialog ? 14 : 10, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                IconButton(
                  key: const Key('shared-pool-manage-back-btn'),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 32,
                    minHeight: 32,
                  ),
                  icon: const Icon(Icons.arrow_back_rounded, size: 20),
                  onPressed: _savingMembers
                      ? null
                      : () => setState(() {
                          _managingMembers = false;
                          _manageError = null;
                        }),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    '管理共享成员',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                TextButton(
                  key: const Key('shared-pool-manage-clear-btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: _savingMembers || _draftMemberIds.isEmpty
                      ? null
                      : () => setState(() => _draftMemberIds = <int>{}),
                  child: const Text('清空'),
                ),
                TextButton(
                  key: const Key('shared-pool-manage-select-all-btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed:
                      _savingMembers ||
                          candidates.isEmpty ||
                          allCandidatesSelected
                      ? null
                      : () => setState(() {
                          _draftMemberIds = <int>{
                            for (final c in candidates) c.id,
                          };
                        }),
                  child: const Text('全选'),
                ),
                if (isDialog) const CloseButton(),
              ],
            ),
            const SizedBox(height: 10),
            if (candidates.isEmpty)
              TallySettingsCard(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 20,
                ),
                children: [
                  Center(
                    child: Text(
                      '暂无可绑定的独立信用账户',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              )
            else
              TallySettingsCard(
                padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 6),
                children: [
                  for (var i = 0; i < candidates.length; i++) ...[
                    if (i > 0) const SizedBox(height: 4),
                    () {
                      final cand = candidates[i];
                      final isSelected = _draftMemberIds.contains(cand.id);
                      final cCurr =
                          normalizeCurrency(cand.currency) ?? baseCurrency;
                      final cMasked =
                          hideGlobal ||
                          cand.status == AssetStatus.hidden ||
                          hiddenAssetIds.contains(cand.id) ||
                          poolMasked.contains(cand.id);
                      final dispBal = calculateCardDisplayBalance(
                        cand.balanceMinor,
                        _safeCreditInfo(cand.creditInfo).installments,
                      );
                      final String usageSub;
                      if (cMasked) {
                        usageSub = '$cCurr · 当前占用 ***';
                      } else if (dispBal < BigInt.zero) {
                        usageSub = '$cCurr · 当前占用 ${formatMinor(-dispBal)}';
                      } else if (dispBal > BigInt.zero) {
                        usageSub = '$cCurr · 溢存 +${formatMinor(dispBal)}';
                      } else {
                        usageSub = '$cCurr · 当前占用 0.00';
                      }
                      return Material(
                        color: isSelected
                            ? tallySoftButtonFillColor(scheme)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(kTallyNestedRadius),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          key: Key('shared-pool-manage-opt-${cand.id}'),
                          borderRadius: BorderRadius.circular(
                            kTallyNestedRadius,
                          ),
                          onTap: _savingMembers
                              ? null
                              : () => setState(() {
                                  if (_draftMemberIds.contains(cand.id)) {
                                    _draftMemberIds.remove(cand.id);
                                  } else {
                                    _draftMemberIds.add(cand.id);
                                  }
                                }),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 10,
                            ),
                            child: Row(
                              children: [
                                AssetIconAvatar(
                                  iconKey: cand.icon,
                                  colorHex: cand.color,
                                  name: cand.name,
                                  assetType: cand.type,
                                  subType: cand.subType,
                                  size: 32,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        cand.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.bodyMedium
                                            ?.copyWith(
                                              fontWeight: isSelected
                                                  ? FontWeight.w600
                                                  : FontWeight.w500,
                                              color: isSelected
                                                  ? scheme.onPrimaryContainer
                                                  : scheme.onSurface,
                                            ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        usageSub,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.bodySmall
                                            ?.copyWith(
                                              color: isSelected
                                                  ? scheme.onPrimaryContainer
                                                        .withValues(alpha: 0.78)
                                                  : scheme.onSurfaceVariant,
                                            ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                if (isSelected)
                                  Icon(
                                    Icons.check_rounded,
                                    size: 20,
                                    color: scheme.brightness == Brightness.dark
                                        ? scheme.onPrimaryContainer
                                        : scheme.primary,
                                  )
                                else
                                  const SizedBox(width: 20, height: 20),
                              ],
                            ),
                          ),
                        ),
                      );
                    }(),
                  ],
                ],
              ),
            if (_manageError != null) ...[
              const SizedBox(height: 8),
              Text(
                _manageError!,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            ],
            const SizedBox(height: 14),
            if (isDialog)
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [cancelButton, const SizedBox(width: 10), saveButton],
              )
            else
              Row(
                children: [
                  Expanded(child: cancelButton),
                  const SizedBox(width: 12),
                  Expanded(child: saveButton),
                ],
              ),
          ],
        ),
      );
    }

    final members = <Asset>[
      for (final id in effectiveSharedLimit.memberIds)
        if (byId.containsKey(id)) byId[id]!,
    ];

    final primaryCurr =
        normalizeCurrency(effectiveSharedLimit.primaryCurrency) ?? 'CNY';
    final currPrefix = primaryCurr == 'CNY' ? '' : '$primaryCurr ';

    SharedPoolUsageBreakdown? usageBreakdown;
    if (primaryCard != null && groupCards.isNotEmpty) {
      final primaryGroupCard = SharedGroupCard(
        id: primaryCard.id,
        balanceMinor: primaryCard.balanceMinor,
        initMoneyMinor: primaryCard.initMoneyMinor,
        status: primaryCard.status,
        currency: primaryCard.currency,
        creditInfo: _safeCreditInfo(primaryCard.creditInfo),
        extraInfo: _safeAssetExtra(primaryCard.extraInfo),
      );
      usageBreakdown = calculateSharedPoolUsage(
        primaryCard: primaryGroupCard,
        allCards: groupCards,
        nowMs: nowMs,
        rateTable: rateTable,
      );
    }

    return SingleChildScrollView(
      key: const Key('credit-shared-pool-sheet'),
      padding: EdgeInsets.fromLTRB(16, isDialog ? 14 : 10, 16, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '共享额度成员',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (primaryCard != null) ...[
                const SizedBox(width: 8),
                TallySoftButton(
                  key: const Key('shared-pool-manage-members-btn'),
                  compact: true,
                  minimumSize: const Size(0, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  onPressed: _savingMembers
                      ? null
                      : () => setState(() {
                          _managingMembers = true;
                          _draftMemberIds = Set<int>.of(existingMemberIds);
                          _manageError = null;
                        }),
                  child: const Text('管理成员', maxLines: 1, softWrap: false),
                ),
              ],
              if (isDialog) ...[const SizedBox(width: 4), const CloseButton()],
            ],
          ),
          const SizedBox(height: 12),
          TallySettingsCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '池总额度',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 2),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            effectiveHideSharedLimit
                                ? '***'
                                : '$currPrefix${formatMinor(effectiveSharedLimit.effectiveTotalLimit)}',
                            key: const Key('shared-pool-total-limit'),
                            maxLines: 1,
                            softWrap: false,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '共享剩余额度',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 2),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            effectiveHideSharedLimit
                                ? '***'
                                : '$currPrefix${formatMinor(effectiveSharedLimit.usableLimit)}',
                            key: const Key('shared-pool-usable-limit'),
                            maxLines: 1,
                            softWrap: false,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (usageBreakdown != null) ...[
                const SizedBox(height: 12),
                _SharedPoolUsageBar(
                  key: const Key('shared-pool-usage-bar'),
                  breakdown: usageBreakdown,
                  membersById: byId,
                  hideUsage: effectiveHideSharedLimit,
                ),
              ],
            ],
          ),
          if (members.isNotEmpty) ...[
            const SizedBox(height: 8),
            TallySettingsCard(
              padding: const EdgeInsets.symmetric(vertical: 4),
              children: [
                for (final member in members)
                  () {
                    final isPrimary =
                        member.id == effectiveSharedLimit.primaryCardId;
                    final isCurrent = member.id == widget.currentCardId;
                    final memberMasked =
                        hideGlobal ||
                        member.status == AssetStatus.hidden ||
                        hiddenAssetIds.contains(member.id);
                    List<UncreditedInstallment>? insts;
                    try {
                      insts = CreditInfo.parse(member.creditInfo).installments;
                    } on Failure {
                      insts = null;
                    }
                    final dispBal = calculateCardDisplayBalance(
                      member.balanceMinor,
                      insts,
                    );
                    final memberCurr =
                        normalizeCurrency(member.currency) ?? 'CNY';
                    final memberPrefix = memberCurr != primaryCurr
                        ? '$memberCurr '
                        : '';
                    final String usageText;
                    String? convertedSubText;
                    if (memberMasked) {
                      usageText = '***';
                    } else if (dispBal < BigInt.zero) {
                      usageText = '占用 $memberPrefix${formatMinor(-dispBal)}';
                      if (memberCurr != primaryCurr &&
                          !effectiveHideSharedLimit) {
                        final conv = rateTable.convert(
                          -dispBal,
                          memberCurr,
                          primaryCurr,
                        );
                        convertedSubText =
                            '折合 $primaryCurr ${formatMinor(conv)}';
                      }
                    } else if (dispBal > BigInt.zero) {
                      usageText = '溢存 +$memberPrefix${formatMinor(dispBal)}';
                    } else {
                      usageText = '占用 ${memberPrefix}0.00';
                    }
                    final statusPill = switch (member.status) {
                      AssetStatus.hidden => '已隐藏',
                      AssetStatus.settled => '已结清',
                      _ => null,
                    };

                    return InkWell(
                      key: Key('shared-pool-member-${member.id}'),
                      onTap: () => Navigator.of(context).pop(member),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        child: Row(
                          children: [
                            AssetIconAvatar(
                              iconKey: member.icon,
                              colorHex: member.color,
                              name: member.name,
                              assetType: member.type,
                              subType: member.subType,
                              size: 36,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    member.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Wrap(
                                    spacing: 4,
                                    runSpacing: 2,
                                    children: [
                                      _HeaderMetaPill(
                                        label: isPrimary ? '主卡' : '附属卡',
                                        bgColor: isPrimary
                                            ? scheme.primaryContainer
                                            : null,
                                        fgColor: isPrimary
                                            ? scheme.onPrimaryContainer
                                            : null,
                                      ),
                                      if (isCurrent)
                                        _HeaderMetaPill(
                                          label: '当前',
                                          bgColor: scheme.secondaryContainer,
                                          fgColor: scheme.onSecondaryContainer,
                                        ),
                                      if (statusPill != null)
                                        _HeaderMetaPill(label: statusPill),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 126),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerRight,
                                    child: Text(
                                      usageText,
                                      maxLines: 1,
                                      softWrap: false,
                                      style: theme.textTheme.bodyMedium
                                          ?.copyWith(
                                            fontWeight: FontWeight.w600,
                                            fontFeatures: const [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                    ),
                                  ),
                                  if (convertedSubText != null)
                                    FittedBox(
                                      fit: BoxFit.scaleDown,
                                      alignment: Alignment.centerRight,
                                      child: Text(
                                        convertedSubText,
                                        maxLines: 1,
                                        softWrap: false,
                                        style: theme.textTheme.labelSmall
                                            ?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                              fontFeatures: const [
                                                FontFeature.tabularFigures(),
                                              ],
                                            ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }(),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

Color _stepSharedSegmentColor(Color base, int duplicateIndex, bool isDark) {
  if (duplicateIndex <= 0) return base;
  final hsl = HSLColor.fromColor(base);
  final step = (duplicateIndex + 1) ~/ 2;
  final goLighter = duplicateIndex.isOdd ? !isDark : isDark;
  final deltaL = (goLighter ? 0.14 : -0.14) * step;
  final nextLightness = (hsl.lightness + deltaL).clamp(0.24, 0.82);
  final nextHue = (hsl.hue + (duplicateIndex * 14.0)) % 360.0;
  return hsl.withLightness(nextLightness).withHue(nextHue).toColor();
}

/// Borderless 10dp rounded horizontal multi-segment credit usage bar for
/// [_SharedCreditPoolSheet]. Forces empty zero-segment track and hides
/// percentages when [hideUsage] is `true` to prevent visual deduction.
class _SharedPoolUsageBar extends StatelessWidget {
  const _SharedPoolUsageBar({
    super.key,
    required this.breakdown,
    required this.membersById,
    required this.hideUsage,
  });

  final SharedPoolUsageBreakdown breakdown;
  final Map<int, Asset> membersById;
  final bool hideUsage;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    final segments =
        <({int assetId, String name, Color color, int flex, String pctText})>[];
    if (!hideUsage) {
      final seenColorCounts = <int, int>{};
      for (final m in breakdown.members) {
        if (m.occupiedInPrimaryMinor <= BigInt.zero) continue;
        final card = membersById[m.assetId];
        final visual = resolveAssetVisual(
          iconKey: (card == null || card.icon.isEmpty) ? null : card.icon,
          colorHex: card?.color,
          name: card?.name ?? '',
          assetType: card?.type ?? AssetType.credit,
          subType: card?.subType,
        );
        final baseColor = parseCatalogColor(
          visual.colorHex,
          fallback: scheme.primary,
        );
        final rgbKey = baseColor.toARGB32() & 0xFFFFFF;
        final dupIdx = seenColorCounts[rgbKey] ?? 0;
        seenColorCounts[rgbKey] = dupIdx + 1;
        final segColor = _stepSharedSegmentColor(baseColor, dupIdx, isDark);
        final flex = m.usageBasisPoints > 0 ? m.usageBasisPoints : 1;
        final roundedPct = (m.usageBasisPoints + 50) ~/ 100;
        final pctText = roundedPct <= 0 ? '<1%' : '$roundedPct%';
        segments.add((
          assetId: m.assetId,
          name: card?.name ?? '#${m.assetId}',
          color: segColor,
          flex: flex,
          pctText: pctText,
        ));
      }
    }

    var totalFlex = 0;
    for (final s in segments) {
      totalFlex += s.flex;
    }
    final remainingFlex = totalFlex < 10000 ? 10000 - totalFlex : 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: SizedBox(
            height: 10,
            child: DecoratedBox(
              decoration: BoxDecoration(color: scheme.surfaceContainerHighest),
              child: hideUsage || segments.isEmpty
                  ? const SizedBox.expand()
                  : Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final seg in segments)
                          Expanded(
                            flex: seg.flex,
                            child: ColoredBox(
                              key: Key(
                                'shared-pool-usage-segment-${seg.assetId}',
                              ),
                              color: seg.color,
                            ),
                          ),
                        if (remainingFlex > 0)
                          Expanded(
                            flex: remainingFlex,
                            child: const SizedBox.shrink(),
                          ),
                      ],
                    ),
            ),
          ),
        ),
        if (!hideUsage) ...[
          const SizedBox(height: 8),
          if (segments.isEmpty && !breakdown.isOverLimit)
            Text(
              '当前额度暂无占用',
              style: theme.textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            )
          else
            Wrap(
              spacing: 10,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final seg in segments)
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 168),
                    child: Row(
                      key: Key('shared-pool-usage-legend-${seg.assetId}'),
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: seg.color,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            '${seg.name} ${seg.pctText}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (breakdown.isOverLimit)
                  Container(
                    key: const Key('shared-pool-over-limit-badge'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.errorContainer,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '已超额',
                      maxLines: 1,
                      softWrap: false,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onErrorContainer,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
        ],
      ],
    );
  }
}
