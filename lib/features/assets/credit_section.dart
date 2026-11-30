import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/db/database.dart';
import '../../domain/ledger/asset_json.dart';
import '../../domain/rules/credit_cycle.dart';
import '../common/common.dart';
import 'asset_detail_page.dart';
import 'credit_providers.dart';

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
class CreditPendingBanner extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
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
                    '第 ${banner.period.periodIndex} 期账单待还 ${formatMinor(banner.remainingAmount)}',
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
                if (onRepay != null) {
                  onRepay!(banner.remainingAmount);
                } else {
                  context.push(repayRoute(asset, banner.remainingAmount));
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

/// Credit statement cycles tab content on the account detail page
/// (F-028 / docs/modules/credit-account.md).
///
/// Features:
/// - Default folding of unstarted future empty periods so active unissued and
///   latest issued statements appear immediately at the top.
/// - Adaptive 2-column grid on wide viewports (`>= 540px`) and 1-column stack
///   on phones / narrow windows.
/// - Tapping any statement card filters the account's flow list to that cycle.
class CreditSection extends ConsumerStatefulWidget {
  const CreditSection({
    super.key,
    required this.asset,
    this.selectedPeriod,
    this.onSelectPeriod,
    this.onConfigureTap,
    this.onRepayAmount,
  });

  final Asset asset;
  final CreditStatementPeriod? selectedPeriod;
  final ValueChanged<CreditStatementPeriod>? onSelectPeriod;
  final VoidCallback? onConfigureTap;
  final ValueChanged<BigInt>? onRepayAmount;

  @override
  ConsumerState<CreditSection> createState() => _CreditSectionState();
}

class _CreditSectionState extends ConsumerState<CreditSection> {
  bool _showFutureEmpty = false;

  @override
  void didUpdateWidget(covariant CreditSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.asset.id != widget.asset.id) {
      _showFutureEmpty = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final asset = widget.asset;
    final theme = Theme.of(context);
    final cardColor = _tonalCardColor(theme);
    final cardShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(16),
    );
    final info = CreditInfo.parse(asset.creditInfo);
    if (!info.configured) {
      return Card(
        margin: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        color: cardColor,
        clipBehavior: Clip.antiAlias,
        shape: cardShape,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              const Icon(Icons.info_outline),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  '尚未配置账单日与还款日，请编辑卡片补充信息。',
                  style: theme.textTheme.bodyMedium,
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
      );
    }

    final statementsAsync = ref.watch(creditStatementsProvider(asset));

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: statementsAsync.when(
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

          final filtered = filterVisibleCreditStatements(
            statements: statements,
            today: DateTime.now(),
            includeFutureEmpty: _showFutureEmpty,
          );
          final visible = filtered.visible;
          final futureEmptyCount = filtered.futureEmptyCount;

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
                LayoutBuilder(
                  builder: (context, constraints) {
                    final twoColumn = constraints.maxWidth >= 540;
                    if (!twoColumn) {
                      return Column(
                        children: [
                          for (final item in visible)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              child: _StatementCard(
                                asset: asset,
                                item: item,
                                selected: _isSamePeriod(
                                  widget.selectedPeriod,
                                  item.period,
                                ),
                                onTap: widget.onSelectPeriod == null
                                    ? null
                                    : () => widget.onSelectPeriod!(item.period),
                                onRepayAmount: widget.onRepayAmount,
                              ),
                            ),
                        ],
                      );
                    }

                    final rows = <Widget>[];
                    for (var i = 0; i < visible.length; i += 2) {
                      final leftItem = visible[i];
                      final rightItem = i + 1 < visible.length
                          ? visible[i + 1]
                          : null;
                      rows.add(
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 5),
                          child: IntrinsicHeight(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Expanded(
                                  child: _StatementCard(
                                    asset: asset,
                                    item: leftItem,
                                    selected: _isSamePeriod(
                                      widget.selectedPeriod,
                                      leftItem.period,
                                    ),
                                    onTap: widget.onSelectPeriod == null
                                        ? null
                                        : () => widget.onSelectPeriod!(
                                            leftItem.period,
                                          ),
                                    onRepayAmount: widget.onRepayAmount,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: rightItem == null
                                      ? const SizedBox.shrink()
                                      : _StatementCard(
                                          asset: asset,
                                          item: rightItem,
                                          selected: _isSamePeriod(
                                            widget.selectedPeriod,
                                            rightItem.period,
                                          ),
                                          onTap: widget.onSelectPeriod == null
                                              ? null
                                              : () => widget.onSelectPeriod!(
                                                  rightItem.period,
                                                ),
                                          onRepayAmount: widget.onRepayAmount,
                                        ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }
                    return Column(
                      key: const Key('credit-statements-two-column-grid'),
                      children: rows,
                    );
                  },
                ),
              if (futureEmptyCount > 0) ...[
                const SizedBox(height: 6),
                Center(
                  child: TextButton.icon(
                    key: const Key('credit-toggle-future-periods'),
                    onPressed: () =>
                        setState(() => _showFutureEmpty = !_showFutureEmpty),
                    icon: Icon(
                      _showFutureEmpty
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      size: 18,
                    ),
                    label: Text(
                      _showFutureEmpty
                          ? '收起 $futureEmptyCount 期未开始空白账单'
                          : '展开其余 $futureEmptyCount 期未开始账单',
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

  static bool _isSamePeriod(
    CreditStatementPeriod? a,
    CreditStatementPeriod b,
  ) => a != null && a.year == b.year && a.periodIndex == b.periodIndex;
}

class _StatementCard extends StatelessWidget {
  const _StatementCard({
    required this.asset,
    required this.item,
    this.selected = false,
    this.onTap,
    this.onRepayAmount,
  });

  final Asset asset;
  final CreditStatementItem item;
  final bool selected;
  final VoidCallback? onTap;
  final ValueChanged<BigInt>? onRepayAmount;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final p = item.period;

    final baseColor = _tonalCardColor(theme);
    final fillColor = selected
        ? Color.lerp(baseColor, scheme.primaryContainer, 0.45)!
        : baseColor;

    return Card(
      key: Key('credit-statement-card-${p.year}-${p.periodIndex}'),
      margin: EdgeInsets.zero,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      color: fillColor,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      '第 ${p.periodIndex} 期账单',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.bold,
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
                    child: Text(
                      item.isIssued ? '已出账' : '未出账',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: item.isIssued
                            ? scheme.onPrimaryContainer
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const Spacer(),
                  if (item.isPaidOff)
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
                    )
                  else if (item.isIssued && item.remainingAmount > BigInt.zero)
                    TallySoftButton(
                      compact: true,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      onPressed: () {
                        if (onRepayAmount != null) {
                          onRepayAmount!(item.remainingAmount);
                        } else {
                          context.push(repayRoute(asset, item.remainingAmount));
                        }
                      },
                      child: const Text('还款'),
                    )
                  else if (onTap != null)
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 18,
                      color: scheme.outline,
                    ),
                ],
              ),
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
                      value: formatMinor(item.statementAmount),
                      bold: true,
                      footnote: item.installmentAmount > BigInt.zero
                          ? '含分期 ${formatMinor(item.installmentAmount)}'
                          : null,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: _StatementMetricCell(
                      label: '已还金额',
                      value: formatMinor(item.repaidAmount),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: _StatementMetricCell(
                      label: '剩余待还',
                      value: formatMinor(item.remainingAmount),
                      bold: item.remainingAmount > BigInt.zero,
                      valueColor: item.remainingAmount > BigInt.zero
                          ? scheme.error
                          : null,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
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
