import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/db/database.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/reconciliation.dart';
import '../common/common.dart';
import 'asset_detail_page.dart' show creditBalanceLabel;
import 'asset_flow_providers.dart';
import 'asset_flow_section.dart';

Color _tonalCardColor(ThemeData theme) {
  final scheme = theme.colorScheme;
  return theme.brightness == Brightness.dark
      ? scheme.surfaceContainerLow
      : Color.lerp(scheme.surfaceContainerLow, scheme.surfaceContainer, 0.55)!;
}

/// Annual natural-month accordion view (`12..1`, newest-first) for fund
/// accounts (and unconfigured credit accounts fallback) on `/assets/:id`
/// (`docs/modules/reconciliation.md` R5).
///
/// - When viewing the current calendar year, defaults to expanding the current
///   month (`today.month`) if it has records; if the current month has `0`
///   records and an earlier month in the same year has records, auto-expands
///   the latest non-empty month while keeping the current month collapsed;
///   brand-new all-empty years keep the current month expanded. Past/future
///   years default to all collapsed.
/// - Non-current empty (`0`-record) months remain folded behind
///   `Key('fund-toggle-empty-months')`.
/// - Collapsed cards render a compact single-row header; tapping any month
///   header (`Key('fund-month-toggle-${year}-${month}')`) toggles the 3-column
///   summary metrics and inline flow records with exact historical
///   reconciliation balances.
class FundMonthlySection extends ConsumerStatefulWidget {
  const FundMonthlySection({
    super.key,
    required this.asset,
    this.reconMode = false,
    this.selectedYearOverride,
    this.onOpenRecord,
  });

  final Asset asset;
  final bool reconMode;

  /// Optional year override when used as fallback inside `CreditSection` (which
  /// watches `creditSelectedYearProvider` instead of `fundSelectedYearProvider`).
  final int? selectedYearOverride;

  final ValueChanged<String>? onOpenRecord;

  @override
  ConsumerState<FundMonthlySection> createState() => _FundMonthlySectionState();
}

class _FundMonthlySectionState extends ConsumerState<FundMonthlySection> {
  bool _showEmptyMonths = false;
  bool _userToggledMonths = false;
  int? _stateAssetId;
  int? _stateYear;
  Set<int> _expandedMonths = <int>{};

  void _syncStateIfNeeded(int assetId, int selectedYear) {
    if (_stateAssetId == assetId && _stateYear == selectedYear) return;
    _stateAssetId = assetId;
    _stateYear = selectedYear;
    _showEmptyMonths = false;
    _userToggledMonths = false;
    _expandedMonths = <int>{};
  }

  Set<int> _effectiveExpandedMonths({
    required int selectedYear,
    required List<FundMonthlyStatementItem> statements,
    required DateTime today,
  }) {
    if (_userToggledMonths) return _expandedMonths;
    if (selectedYear != today.year) return const <int>{};
    final currentStmt = statements
        .where((s) => s.period.month == today.month)
        .firstOrNull;
    if (currentStmt != null && currentStmt.recordCount > 0) {
      return <int>{today.month};
    }
    final firstNonEmpty = statements
        .where((s) => s.recordCount > 0)
        .firstOrNull;
    if (firstNonEmpty != null) {
      return <int>{firstNonEmpty.period.month};
    }
    return <int>{today.month};
  }

  void _toggleMonth(int month, Set<int> currentEffective) {
    setState(() {
      final next = Set<int>.of(currentEffective);
      if (!next.remove(month)) {
        next.add(month);
      }
      _expandedMonths = next;
      _userToggledMonths = true;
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

    final defaultYear = ref.watch(fundSelectedYearProvider);
    final int selectedYear = widget.selectedYearOverride ?? defaultYear;
    final today = DateTime.now();
    _syncStateIfNeeded(asset.id, selectedYear);

    final recordsAsync = ref.watch(assetRecordsProvider(asset.id));

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: recordsAsync.when(
        skipLoadingOnReload: true,
        skipLoadingOnRefresh: true,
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
            child: Text('月度账单加载出错: ${safeMessage(e)}'),
          ),
        ),
        data: (allRecords) {
          final statements = widget.selectedYearOverride != null
              ? calculateFundMonthlyStatements(
                  currentBalance: asset.balanceMinor,
                  accountId: asset.id,
                  accountCurrency: asset.currency,
                  records: allRecords
                      .map(reconRecordOf)
                      .toList(growable: false),
                  selectedYear: selectedYear,
                  today: today,
                )
              : ref.watch(fundMonthlyStatementsProvider(asset.id));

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

          final effectiveExpanded = _effectiveExpandedMonths(
            selectedYear: selectedYear,
            statements: statements,
            today: today,
          );

          final filtered = filterVisibleFundMonthlyStatements(
            statements: statements,
            today: today,
            includeEmpty: _showEmptyMonths,
          );
          final visible = filtered.visible;
          final hiddenEmptyCount = filtered.hiddenEmptyCount;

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
                        '本年度暂无流水记录（已收起 $hiddenEmptyCount 个空白月）',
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
                    child: _FundMonthlyAccordionCard(
                      asset: asset,
                      item: item,
                      expanded: effectiveExpanded.contains(item.period.month),
                      reconMode: widget.reconMode,
                      monthRecords: allRecords
                          .where((r) => item.period.contains(r.recordTime))
                          .toList(growable: false),
                      onToggle: () =>
                          _toggleMonth(item.period.month, effectiveExpanded),
                      onOpenRecord: widget.onOpenRecord,
                    ),
                  ),
              if (hiddenEmptyCount > 0) ...[
                const SizedBox(height: 6),
                Center(
                  child: TextButton(
                    key: const Key('fund-toggle-empty-months'),
                    onPressed: () =>
                        setState(() => _showEmptyMonths = !_showEmptyMonths),
                    child: Text(
                      _showEmptyMonths
                          ? '收起无流水月份'
                          : '展开全年 12 个月（已收起 $hiddenEmptyCount 个空白月）',
                    ),
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _FundMonthlyAccordionCard extends ConsumerWidget {
  const _FundMonthlyAccordionCard({
    required this.asset,
    required this.item,
    required this.expanded,
    required this.reconMode,
    required this.monthRecords,
    required this.onToggle,
    this.onOpenRecord,
  });

  final Asset asset;
  final FundMonthlyStatementItem item;
  final bool expanded;
  final bool reconMode;
  final List<LedgerRecord> monthRecords;
  final VoidCallback onToggle;
  final ValueChanged<String>? onOpenRecord;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final hideAmount =
        asset.status == AssetStatus.hidden ||
        watchIsAssetAmountHidden(ref, asset.id);
    final p = item.period;
    final net = item.netDelta;
    final isCreditFallback = asset.type == AssetType.credit;

    final String netText;
    final Color netBg;
    final Color netFg;
    if (hideAmount) {
      netText = '***';
      netBg = scheme.surfaceContainerHighest;
      netFg = scheme.onSurfaceVariant;
    } else if (net > BigInt.zero) {
      netText = '+${formatMinor(net)}';
      netBg = isDark
          ? Colors.green.shade900.withValues(alpha: 0.45)
          : Colors.green.shade50;
      netFg = isDark ? Colors.green.shade200 : Colors.green.shade800;
    } else if (net < BigInt.zero) {
      netText = '-${formatMinor(-net)}';
      netBg = scheme.surfaceContainerHighest;
      netFg = scheme.onSurface;
    } else {
      netText = '0.00';
      netBg = scheme.surfaceContainerHighest;
      netFg = scheme.onSurfaceVariant;
    }

    final inflowColor = !hideAmount && item.inflow > BigInt.zero
        ? (isDark ? Colors.green.shade300 : Colors.green.shade700)
        : null;

    final endingValue = item.endingBalance == null
        ? '—'
        : (hideAmount
              ? '***'
              : (isCreditFallback
                    ? creditBalanceLabel(item.endingBalance!)
                    : formatMinor(item.endingBalance!)));

    return Card(
      key: Key('fund-statement-card-${p.year}-${p.month}'),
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
            key: Key('fund-month-toggle-${p.year}-${p.month}'),
            onTap: onToggle,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(16, 12, 16, expanded ? 8 : 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            Text(
                              '${p.month}月账单',
                              maxLines: 1,
                              softWrap: false,
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (item.isCurrentMonth) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: scheme.primaryContainer,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  '本月',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: scheme.onPrimaryContainer,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                '${item.recordCount} 笔',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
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
                      const SizedBox(width: 8),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 120),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: netBg,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              netText,
                              maxLines: 1,
                              softWrap: false,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: netFg,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (expanded)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                    child: Row(
                      children: [
                        Expanded(
                          child: _FundMetricCell(
                            label: '本月流入',
                            value: hideAmount
                                ? '***'
                                : formatMinor(item.inflow),
                            valueColor: inflowColor,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: _FundMetricCell(
                            label: '本月流出',
                            value: hideAmount
                                ? '***'
                                : formatMinor(item.outflow),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: _FundMetricCell(
                            label: isCreditFallback ? '月末状态' : '月末余额',
                            value: endingValue,
                            bold: item.endingBalance != null,
                            valueColor: item.endingBalance == null
                                ? scheme.onSurfaceVariant
                                : null,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          if (expanded)
            AssetAccordionRecordsList(
              asset: asset,
              records: monthRecords,
              reconMode: reconMode,
              emptyText: '暂无账单明细',
              onOpenRecord: onOpenRecord,
            ),
        ],
      ),
    );
  }
}

class _FundMetricCell extends StatelessWidget {
  const _FundMetricCell({
    required this.label,
    required this.value,
    this.bold = false,
    this.valueColor,
  });

  final String label;
  final String value;
  final bool bold;
  final Color? valueColor;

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
      ],
    );
  }
}
