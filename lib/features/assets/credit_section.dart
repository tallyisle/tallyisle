import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/db/database.dart';
import '../../domain/ledger/asset_json.dart';
import '../../domain/model/codes.dart' show AssetStatus;
import '../../domain/rules/credit_cycle.dart';
import '../common/common.dart';
import 'asset_detail_page.dart' show repayRoute;
import 'asset_flow_providers.dart';
import 'asset_flow_section.dart';
import 'credit_providers.dart';
import 'fund_monthly_section.dart';

String _formatShortDate(DateTime d) => '${two(d.month)}-${two(d.day)}';

String _formatDueSegment(CreditStatementPeriod p) {
  if (!p.hasRepaymentSchedule) return '';
  final startLabel = _formatShortDate(p.dueDate);
  final end = p.dueEndDate;
  if (end == null ||
      (end.year == p.dueDate.year &&
          end.month == p.dueDate.month &&
          end.day == p.dueDate.day)) {
    return ' · 还款 $startLabel';
  }
  return ' · 还款 $startLabel~${_formatShortDate(end)}';
}

Color _tonalCardColor(ThemeData theme) {
  final scheme = theme.colorScheme;
  return theme.brightness == Brightness.dark
      ? scheme.surfaceContainerLow
      : Color.lerp(scheme.surfaceContainerLow, scheme.surfaceContainer, 0.55)!;
}

/// Prominent banner for the earliest issued unpaid/overdue credit statement
/// (docs/modules/credit-account.md R5). Rendered right beneath the compact
/// header card when present, and takes zero space otherwise.
class CreditPendingBanner extends ConsumerWidget {
  const CreditPendingBanner({
    super.key,
    required this.asset,
    required this.banner,
    this.onRepay,
  });

  final Asset asset;
  final CreditPendingBannerInfo banner;
  final ValueChanged<BigInt>? onRepay;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final hideAmount =
        asset.status == AssetStatus.hidden ||
        watchIsAssetAmountHidden(ref, asset.id);
    final isOverdue = banner.isOverdue;
    final bgColor = isOverdue
        ? theme.colorScheme.errorContainer
        : theme.colorScheme.secondaryContainer;
    final fgColor = isOverdue
        ? theme.colorScheme.onErrorContainer
        : theme.colorScheme.onSecondaryContainer;

    return Card(
      key: const Key('credit-pending-banner'),
      color: bgColor,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            Icon(
              isOverdue ? Icons.warning_rounded : Icons.notifications_active,
              size: 20,
              color: fgColor,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '第 ${banner.period.periodIndex} 期账单待还 ${hideAmount ? '***' : formatMinor(banner.remainingAmount)}',
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: fgColor,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  if (isOverdue)
                    Text(
                      '已逾期 ${banner.overdueDays} 天',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: fgColor,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            TallySoftButton(
              key: const Key('credit-banner-repay'),
              compact: true,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              onPressed: () {
                final repayAmt = hideAmount
                    ? BigInt.zero
                    : banner.remainingAmount;
                if (onRepay != null) {
                  onRepay!(repayAmt);
                } else {
                  context.push(repayRoute(asset, repayAmt));
                }
              },
              child: const Text('立即还款'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Compact single-layer `16dp` annual fee progress card rendered on
/// `AssetDetailPage` strictly when `extra_info.ann_fee` is configured
/// (`docs/modules/credit-account.md` R8).
class CreditAnnualFeeCard extends ConsumerWidget {
  const CreditAnnualFeeCard({
    super.key,
    required this.asset,
    required this.progress,
    this.onTap,
  });

  final Asset asset;
  final AnnualFeeProgress progress;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hideAmount =
        asset.status == AssetStatus.hidden ||
        watchIsAssetAmountHidden(ref, asset.id);
    final config = progress.config;
    final rule = config.rule;
    final isRigid = rule == AnnualFeeWaiverRule.rigid;
    final involvesAmount =
        rule == AnnualFeeWaiverRule.amount ||
        rule == AnnualFeeWaiverRule.either;
    final showWaivedBadge =
        progress.isWaived && !(hideAmount && involvesAmount);

    final cycleLabel = progress.cycleEnd.year > progress.cycleStart.year
        ? '${_formatShortDate(progress.cycleStart)} ~ 次年${_formatShortDate(progress.cycleEnd)}'
        : '${_formatShortDate(progress.cycleStart)} ~ ${_formatShortDate(progress.cycleEnd)}';

    final String pillText;
    final Color pillBg;
    final Color pillFg;
    if (isRigid) {
      pillText =
          '下次年费 ${progress.nextFeeDate.year}-${_formatShortDate(progress.nextFeeDate)}';
      pillBg = scheme.surfaceContainerHighest.withValues(alpha: 0.7);
      pillFg = scheme.onSurfaceVariant;
    } else if (showWaivedBadge) {
      pillText = '已达标免年费';
      pillBg = scheme.tertiaryContainer;
      pillFg = scheme.onTertiaryContainer;
    } else {
      pillText = cycleLabel;
      pillBg = scheme.surfaceContainerHighest.withValues(alpha: 0.7);
      pillFg = scheme.onSurfaceVariant;
    }

    final double barValue = (hideAmount && involvesAmount)
        ? 0.0
        : progress.progressBasisPoints / 10000.0;

    String leftProgressText = '';
    String rightStatusText = '';
    switch (rule) {
      case AnnualFeeWaiverRule.count:
        leftProgressText =
            '已刷 ${progress.swipedCount} / ${config.targetCount} 笔';
        rightStatusText = progress.isWaived
            ? '已免除本期年费'
            : '还差 ${progress.remainingCount} 笔';
      case AnnualFeeWaiverRule.amount:
        final swipedStr = hideAmount
            ? '***'
            : formatMinor(progress.swipedAmountMinor);
        final targetStr = hideAmount
            ? '***'
            : formatMinor(config.targetAmountMinor);
        leftProgressText = '已刷 $swipedStr / $targetStr';
        rightStatusText = hideAmount
            ? '***'
            : (progress.isWaived
                  ? '已免除本期年费'
                  : '还差 ${formatMinor(progress.remainingAmountMinor)}');
      case AnnualFeeWaiverRule.either:
        final swipedStr = hideAmount
            ? '***'
            : formatMinor(progress.swipedAmountMinor);
        final targetStr = hideAmount
            ? '***'
            : formatMinor(config.targetAmountMinor);
        leftProgressText =
            '已刷 ${progress.swipedCount}/${config.targetCount} 笔 · $swipedStr/$targetStr';
        rightStatusText = hideAmount
            ? '***'
            : (progress.isWaived ? '已免除本期年费' : '满足其一即免');
      case AnnualFeeWaiverRule.rigid:
        break;
    }

    return Card(
      key: const Key('credit-annual-fee-card'),
      color: _tonalCardColor(theme),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          isRigid ? '年费周期' : '年费进度',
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
                            color: pillBg,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            pillText,
                            maxLines: 1,
                            softWrap: false,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: pillFg,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (config.feeMinor > BigInt.zero) ...[
                    const SizedBox(width: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 124),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Text(
                          '年费 ${hideAmount ? '***' : formatMinor(config.feeMinor)}',
                          maxLines: 1,
                          softWrap: false,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              if (!isRigid) ...[
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: LinearProgressIndicator(
                    key: const Key('credit-annual-fee-progress-bar'),
                    minHeight: 6,
                    value: barValue,
                    backgroundColor: scheme.surfaceContainerHighest.withValues(
                      alpha: 0.6,
                    ),
                    valueColor: AlwaysStoppedAnimation<Color>(
                      showWaivedBadge ? scheme.tertiary : scheme.primary,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        leftProgressText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        rightStatusText,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: showWaivedBadge
                              ? scheme.tertiary
                              : scheme.onSurfaceVariant,
                          fontWeight: showWaivedBadge
                              ? FontWeight.w600
                              : FontWeight.w500,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Annual credit statement accordion view on `/assets/:id`
/// (`docs/modules/credit-account.md`).
///
/// - When `!info.configured`, displays a gentle configuration prompt card at
///   the top and falls back to `FundMonthlySection` (natural-month accordion)
///   so existing transactions are never hidden.
/// - When `info.configured`, renders single-column statement period cards
///   (`12..1`, newest-first; unstarted future empty periods folded behind
///   `Key('credit-toggle-future-periods')`).
/// - In the current year, defaults to expanding the active cycle
///   (`currentCreditPeriodForToday`), or the latest non-empty earlier visible
///   cycle when the active cycle has no activity yet; past/future years default
///   to all collapsed. Tapping any header toggles summary metrics and inline
///   `[startMs, endMs]` records.
class CreditSection extends ConsumerStatefulWidget {
  const CreditSection({
    super.key,
    required this.asset,
    this.reconMode = false,
    this.showBadgeDots = true,
    this.onConfigureTap,
    this.onRepayAmount,
    this.onOpenRecord,
  });

  final Asset asset;
  final bool reconMode;
  final bool showBadgeDots;
  final VoidCallback? onConfigureTap;
  final ValueChanged<BigInt>? onRepayAmount;
  final ValueChanged<String>? onOpenRecord;

  @override
  ConsumerState<CreditSection> createState() => _CreditSectionState();
}

class _CreditSectionState extends ConsumerState<CreditSection> {
  bool _showFutureEmpty = false;
  bool _userToggledPeriods = false;
  int? _stateAssetId;
  int? _stateYear;
  Set<int> _expandedPeriods = <int>{};

  void _syncStateIfNeeded(int assetId, int selectedYear) {
    if (_stateAssetId == assetId && _stateYear == selectedYear) return;
    _stateAssetId = assetId;
    _stateYear = selectedYear;
    _showFutureEmpty = false;
    _userToggledPeriods = false;
    _expandedPeriods = <int>{};
  }

  Set<int> _effectiveExpandedPeriods({
    required int selectedYear,
    required CreditInfo info,
    required List<CreditStatementItem> statements,
    required List<CreditStatementItem> visible,
    required DateTime today,
  }) {
    if (_userToggledPeriods) return _expandedPeriods;
    if (selectedYear != today.year) return const <int>{};
    final active = currentCreditPeriodForToday(creditInfo: info, today: today);
    if (active.year == selectedYear) {
      final activeItem = statements
          .where((s) => s.period.periodIndex == active.periodIndex)
          .firstOrNull;
      final activeIsEmpty =
          activeItem != null &&
          activeItem.billCount == 0 &&
          activeItem.statementAmount == BigInt.zero;
      if (activeIsEmpty) {
        final latestNonEmpty = visible
            .where(
              (s) =>
                  s.period.periodIndex < active.periodIndex &&
                  (s.billCount > 0 || s.statementAmount > BigInt.zero),
            )
            .firstOrNull;
        if (latestNonEmpty != null) {
          return <int>{latestNonEmpty.period.periodIndex};
        }
      }
      return <int>{active.periodIndex};
    }
    final latestNonEmpty = visible
        .where((s) => s.billCount > 0 || s.statementAmount > BigInt.zero)
        .firstOrNull;
    if (latestNonEmpty != null) {
      return <int>{latestNonEmpty.period.periodIndex};
    }
    if (visible.isNotEmpty) {
      return <int>{visible.first.period.periodIndex};
    }
    if (statements.isNotEmpty) {
      return <int>{statements.first.period.periodIndex};
    }
    return const <int>{};
  }

  void _togglePeriod(int periodIndex, Set<int> currentEffective) {
    setState(() {
      final next = Set<int>.of(currentEffective);
      if (!next.remove(periodIndex)) {
        next.add(periodIndex);
      }
      _expandedPeriods = next;
      _userToggledPeriods = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final asset = widget.asset;
    final theme = Theme.of(context);
    final cardColor = _tonalCardColor(theme);
    final cardShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(16),
    );
    final selectedYear = ref.watch(creditSelectedYearProvider);
    final info = CreditInfo.parse(asset.creditInfo);

    if (!info.configured) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Card(
            margin: const EdgeInsets.fromLTRB(16, 10, 16, 2),
            elevation: 0,
            surfaceTintColor: Colors.transparent,
            color: cardColor,
            clipBehavior: Clip.antiAlias,
            shape: cardShape,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                children: [
                  Icon(
                    Icons.info_outline_rounded,
                    size: 20,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '尚未设置账单日，当前按自然月展示流水；补充账单日后可按账期核对账单。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  TallySoftButton(
                    key: const Key('credit-configure-btn'),
                    compact: true,
                    onPressed:
                        widget.onConfigureTap ??
                        () => context.push('/assets/${asset.id}/edit'),
                    child: const Text('去配置'),
                  ),
                ],
              ),
            ),
          ),
          FundMonthlySection(
            asset: asset,
            reconMode: widget.reconMode,
            selectedYearOverride: selectedYear,
            onOpenRecord: widget.onOpenRecord,
          ),
        ],
      );
    }

    final statementsAsync = ref.watch(creditStatementsProvider(asset));
    final allRecords =
        ref.watch(assetRecordsProvider(asset.id)).value ?? const [];

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: statementsAsync.when(
        skipLoadingOnReload: true,
        skipLoadingOnRefresh: true,
        data: (statements) {
          if (statements.isEmpty) {
            return Card(
              margin: EdgeInsets.zero,
              elevation: 0,
              surfaceTintColor: Colors.transparent,
              color: cardColor,
              clipBehavior: Clip.antiAlias,
              shape: cardShape,
              child: const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: Text('本年度暂无账单数据')),
              ),
            );
          }

          final today = DateTime.now();
          _syncStateIfNeeded(asset.id, selectedYear);

          final filtered = filterVisibleCreditStatements(
            statements: statements,
            today: today,
            includeFutureEmpty: _showFutureEmpty,
          );
          final visible = filtered.visible;
          final futureEmptyCount = filtered.futureEmptyCount;

          final effectiveExpanded = _effectiveExpandedPeriods(
            selectedYear: selectedYear,
            info: info,
            statements: statements,
            visible: visible,
            today: today,
          );

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (visible.isEmpty)
                Card(
                  margin: EdgeInsets.zero,
                  elevation: 0,
                  surfaceTintColor: Colors.transparent,
                  color: cardColor,
                  clipBehavior: Clip.antiAlias,
                  shape: cardShape,
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Center(
                      child: Text(
                        '本年度 $futureEmptyCount 期账单尚未开始',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                )
              else
                for (final item in visible)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: _CreditStatementAccordionCard(
                      asset: asset,
                      item: item,
                      expanded: effectiveExpanded.contains(
                        item.period.periodIndex,
                      ),
                      reconMode: widget.reconMode,
                      showBadgeDots: widget.showBadgeDots,
                      periodRecords: allRecords
                          .where((r) => item.period.contains(r.recordTime))
                          .toList(growable: false),
                      onToggle: () => _togglePeriod(
                        item.period.periodIndex,
                        effectiveExpanded,
                      ),
                      onRepayAmount: widget.onRepayAmount,
                      onOpenRecord: widget.onOpenRecord,
                    ),
                  ),
              if (futureEmptyCount > 0) ...[
                const SizedBox(height: 6),
                Center(
                  child: TextButton(
                    key: const Key('credit-toggle-future-periods'),
                    onPressed: () =>
                        setState(() => _showFutureEmpty = !_showFutureEmpty),
                    child: Text(
                      _showFutureEmpty
                          ? '收起 $futureEmptyCount 期未开始账单'
                          : '查看全年 12 期（已收起 $futureEmptyCount 期未开始）',
                    ),
                  ),
                ),
              ],
            ],
          );
        },
        loading: () => const Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: CircularProgressIndicator(),
          ),
        ),
        error: (e, _) => Card(
          margin: EdgeInsets.zero,
          elevation: 0,
          surfaceTintColor: Colors.transparent,
          color: cardColor,
          clipBehavior: Clip.antiAlias,
          shape: cardShape,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text('账单加载出错: ${safeMessage(e)}'),
          ),
        ),
      ),
    );
  }
}

class _CreditStatementAccordionCard extends ConsumerWidget {
  const _CreditStatementAccordionCard({
    required this.asset,
    required this.item,
    required this.expanded,
    required this.reconMode,
    required this.showBadgeDots,
    required this.periodRecords,
    required this.onToggle,
    this.onRepayAmount,
    this.onOpenRecord,
  });

  final Asset asset;
  final CreditStatementItem item;
  final bool expanded;
  final bool reconMode;
  final bool showBadgeDots;
  final List<LedgerRecord> periodRecords;
  final VoidCallback onToggle;
  final ValueChanged<BigInt>? onRepayAmount;
  final ValueChanged<String>? onOpenRecord;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hideAmount =
        asset.status == AssetStatus.hidden ||
        watchIsAssetAmountHidden(ref, asset.id);
    final p = item.period;
    final hasUnpaidIssued = item.isIssued && item.remainingAmount > BigInt.zero;

    return Card(
      key: Key('credit-statement-card-${p.year}-${p.periodIndex}'),
      margin: EdgeInsets.zero,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      color: _tonalCardColor(theme),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            key: Key('credit-period-toggle-${p.year}-${p.periodIndex}'),
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            Flexible(
                              child: Text(
                                '第 ${p.periodIndex} 期账单',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: item.isIssued
                                    ? scheme.primaryContainer
                                    : scheme.surfaceContainerHighest,
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    item.isIssued ? '已出账' : '未出账',
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: item.isIssued
                                          ? scheme.onPrimaryContainer
                                          : scheme.onSurfaceVariant,
                                    ),
                                  ),
                                  if (hasUnpaidIssued && showBadgeDots) ...[
                                    const SizedBox(width: 4),
                                    Container(
                                      key: Key(
                                        'credit-period-pending-dot-${p.year}-${p.periodIndex}',
                                      ),
                                      width: 6,
                                      height: 6,
                                      decoration: BoxDecoration(
                                        color: scheme.error,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (item.isPaidOff) ...[
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.tertiaryContainer,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            '已还清',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onTertiaryContainer,
                            ),
                          ),
                        ),
                      ] else if (hasUnpaidIssued) ...[
                        const SizedBox(width: 8),
                        TallySoftButton(
                          key: Key(
                            'credit-period-repay-${p.year}-${p.periodIndex}',
                          ),
                          compact: true,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          onPressed: () {
                            final repayAmt = hideAmount
                                ? BigInt.zero
                                : item.remainingAmount;
                            if (onRepayAmount != null) {
                              onRepayAmount!(repayAmt);
                            } else {
                              context.push(repayRoute(asset, repayAmt));
                            }
                          },
                          child: const Text('还款'),
                        ),
                      ] else if (!expanded) ...[
                        const SizedBox(width: 8),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 120),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerRight,
                            child: Text(
                              hideAmount
                                  ? '***'
                                  : formatMinor(item.statementAmount),
                              maxLines: 1,
                              softWrap: false,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight:
                                    !hideAmount &&
                                        item.statementAmount == BigInt.zero
                                    ? FontWeight.normal
                                    : FontWeight.w600,
                                color:
                                    hideAmount ||
                                        item.statementAmount == BigInt.zero
                                    ? scheme.onSurfaceVariant
                                    : scheme.onSurface,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (expanded) ...[
                    const SizedBox(height: 4),
                    Text(
                      '${formatDate(p.start)} 至 ${formatDate(p.end)}'
                      ' · 出账 ${_formatShortDate(p.statementDate)}'
                      '${_formatDueSegment(p)}'
                      '${item.billCount > 0 ? ' · ${item.billCount}笔' : ''}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: _StatementMetricCell(
                            label: '账单金额',
                            value: hideAmount
                                ? '***'
                                : formatMinor(item.statementAmount),
                            bold: true,
                            footnote: item.installmentAmount > BigInt.zero
                                ? '含分期 ${hideAmount ? '***' : formatMinor(item.installmentAmount)}'
                                : null,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: _StatementMetricCell(
                            label: '已还金额',
                            value: hideAmount
                                ? '***'
                                : formatMinor(item.repaidAmount),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: _StatementMetricCell(
                            label: '剩余待还',
                            value: hideAmount
                                ? '***'
                                : formatMinor(item.remainingAmount),
                            bold: item.remainingAmount > BigInt.zero,
                            valueColor:
                                !hideAmount &&
                                    item.remainingAmount > BigInt.zero
                                ? scheme.error
                                : null,
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (expanded)
            AssetAccordionRecordsList(
              asset: asset,
              records: periodRecords,
              reconMode: reconMode,
              emptyText: '本期暂无账单明细',
              onOpenRecord: onOpenRecord,
            ),
        ],
      ),
    );
  }
}

class _StatementMetricCell extends StatelessWidget {
  const _StatementMetricCell({
    required this.label,
    required this.value,
    this.bold = false,
    this.valueColor,
    this.footnote,
  });

  final String label;
  final String value;
  final bool bold;
  final Color? valueColor;
  final String? footnote;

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
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 2),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            value,
            maxLines: 1,
            softWrap: false,
            style: theme.textTheme.bodyLarge?.copyWith(
              fontWeight: bold ? FontWeight.bold : FontWeight.w500,
              color: valueColor,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
        if (footnote != null)
          Text(
            footnote!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.secondary,
            ),
          ),
      ],
    );
  }
}
