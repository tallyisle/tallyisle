import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/currency_rates.dart' show baseCurrency;
import '../../domain/rules/reconciliation.dart';
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../records/record_labels.dart';
import 'asset_detail_page.dart' show creditBalanceLabel;
import 'asset_flow_providers.dart';

/// Shared single-record tile used across `AssetFlowSection`,
/// `FundMonthlySection` accordion cards, and `CreditSection` accordion cards.
class AssetFlowRecordTile extends ConsumerWidget {
  const AssetFlowRecordTile({
    super.key,
    required this.asset,
    required this.record,
    required this.categories,
    required this.catById,
    required this.assets,
    required this.reconMode,
    this.afterBalance,
    this.onOpenRecord,
    this.contentPadding = const EdgeInsets.symmetric(
      horizontal: 16,
      vertical: 2,
    ),
  });

  final Asset asset;
  final LedgerRecord record;
  final List<RecordCategory> categories;
  final Map<int, RecordCategory> catById;
  final List<Asset> assets;
  final bool reconMode;
  final BigInt? afterBalance;
  final ValueChanged<String>? onOpenRecord;
  final EdgeInsetsGeometry contentPadding;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final hideAmount =
        asset.status == AssetStatus.hidden ||
        watchIsAssetAmountHidden(ref, asset.id);
    final r = record;

    final label = recordLabel(
      r,
      categories,
      assets,
      omitRedundantAssetId: asset.id,
    );
    final reconText = reconMode && afterBalance != null
        ? (hideAmount
              ? (asset.type == AssetType.credit
                    ? '***'
                    : (asset.type == AssetType.debt ? '剩余本金：***' : '余额：***'))
              : (asset.type == AssetType.credit
                    ? creditBalanceLabel(afterBalance!)
                    : (asset.type == AssetType.debt
                          ? '剩余本金：${formatMinor(afterBalance!)}'
                          : '余额：${formatMinor(afterBalance!)}')))
        : null;

    final cat = r.recordCatId == noRef ? null : catById[r.recordCatId];
    final parentCat =
        (cat != null && cat.parentCatId != noRef && cat.parentCatId != -1)
        ? catById[cat.parentCatId]
        : null;
    final catDisplayName = cat == null
        ? null
        : (parentCat != null ? '${parentCat.name} · ${cat.name}' : cat.name);
    final catColor =
        (cat?.colorFill != null && cat!.colorFill!.trim().isNotEmpty)
        ? cat.colorFill
        : parentCat?.colorFill;
    final isRefund =
        (r.type == RecordType.expense || r.type == RecordType.income) &&
        r.moneyMinor < BigInt.zero;
    final maskBalanceAdjustAmount =
        hideAmount && r.type == RecordType.balanceAdjust;
    final displayAmountText = maskBalanceAdjustAmount ? '***' : label.amount;
    final isPositiveAmount =
        !maskBalanceAdjustAmount && label.amount.startsWith('+');

    return ListTile(
      key: Key('flow-record-${r.recordId}'),
      contentPadding: contentPadding,
      onTap: () {
        if (onOpenRecord != null) {
          onOpenRecord!(r.recordId);
        } else {
          context.push('/record/${r.recordId}');
        }
      },
      leading: RecordTypeIconAvatar(
        recordType: r.type,
        subType: r.subType,
        isRefund: isRefund,
        categoryName: catDisplayName,
        categoryIcon: cat?.icon,
        parentCategoryIcon: parentCat?.icon,
        categoryColor: catColor,
        size: 40,
      ),
      title: Text(label.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [
          formatDateTime(DateTime.fromMillisecondsSinceEpoch(r.recordTime)),
          if (label.subtitle.isNotEmpty) label.subtitle,
        ].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 140),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(
                displayAmountText,
                maxLines: 1,
                softWrap: false,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: isPositiveAmount
                      ? (isDark ? Colors.green.shade300 : Colors.green.shade700)
                      : null,
                ),
              ),
            ),
            if (reconText != null) ...[
              const SizedBox(height: 2),
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  reconText,
                  maxLines: 1,
                  softWrap: false,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.outline,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Lightweight 16px-aligned flow list rendered beneath an expanded monthly or
/// credit-period statement card header (`docs/modules/reconciliation.md` R5).
///
/// Automatically folds contiguous runs of `>= 2` reimbursement receipt records
/// (`type = 15`) into a flat summary row while preserving strict running-balance
/// continuity in reconciliation mode.
class AssetAccordionRecordsList extends ConsumerStatefulWidget {
  const AssetAccordionRecordsList({
    super.key,
    required this.asset,
    required this.records,
    required this.reconMode,
    this.emptyText = '暂无账单明细',
    this.onOpenRecord,
  });

  final Asset asset;
  final List<LedgerRecord> records;
  final bool reconMode;
  final String emptyText;
  final ValueChanged<String>? onOpenRecord;

  @override
  ConsumerState<AssetAccordionRecordsList> createState() =>
      _AssetAccordionRecordsListState();
}

class _AssetAccordionRecordsListState
    extends ConsumerState<AssetAccordionRecordsList> {
  final Set<String> _expandedGroupKeys = <String>{};

  @override
  void didUpdateWidget(covariant AssetAccordionRecordsList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.asset.id != widget.asset.id) {
      _expandedGroupKeys.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    if (widget.records.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
        child: Center(
          child: Text(
            widget.emptyText,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    final asset = widget.asset;
    final categories = ref.watch(crossBookCategoriesProvider).value ?? const [];
    final assets = ref.watch(assetsProvider).value ?? const [];
    final balances = ref.watch(reconciliationBalancesProvider(asset.id));
    final hideAmount =
        asset.status == AssetStatus.hidden ||
        watchIsAssetAmountHidden(ref, asset.id);
    final catById = <int, RecordCategory>{for (final c in categories) c.id: c};

    final entries = groupContiguousReimburseReceipts<LedgerRecord>(
      records: widget.records,
      getId: (r) => r.recordId,
      getType: (r) => r.type,
      getRecordTime: (r) => r.recordTime,
      getForwardDelta: (r) => recordForwardDelta(
        record: reconRecordOf(r),
        accountId: asset.id,
        accountCurrency: asset.currency,
        isDebtAccount: asset.type == AssetType.debt,
      ),
    );

    final acctCurrency = normalizeCurrency(asset.currency) ?? baseCurrency;
    final codePrefix = acctCurrency == baseCurrency ? '' : '$acctCurrency ';

    final children = <Widget>[];
    for (final entry in entries) {
      switch (entry) {
        case AccountFlowSingleEntry<LedgerRecord>(record: final r):
          children.add(
            AssetFlowRecordTile(
              asset: asset,
              record: r,
              categories: categories,
              catById: catById,
              assets: assets,
              reconMode: widget.reconMode,
              afterBalance: balances[r.recordId],
              onOpenRecord: widget.onOpenRecord,
            ),
          );
        case AccountFlowReimburseReceiptFoldGroup<LedgerRecord>():
          final isExpanded = _expandedGroupKeys.contains(entry.groupKey);
          if (!isExpanded) {
            children.add(
              _ReimburseFoldCollapsedTile(
                asset: asset,
                group: entry,
                codePrefix: codePrefix,
                reconMode: widget.reconMode,
                hideAmount: hideAmount,
                afterBalance: balances[entry.newestRecordId],
                onExpand: () {
                  setState(() {
                    _expandedGroupKeys.add(entry.groupKey);
                  });
                },
              ),
            );
          } else {
            children.add(
              _ReimburseFoldExpandedHeader(
                group: entry,
                codePrefix: codePrefix,
                onCollapse: () {
                  setState(() {
                    _expandedGroupKeys.remove(entry.groupKey);
                  });
                },
              ),
            );
            for (final r in entry.records) {
              children.add(
                AssetFlowRecordTile(
                  asset: asset,
                  record: r,
                  categories: categories,
                  catById: catById,
                  assets: assets,
                  reconMode: widget.reconMode,
                  afterBalance: balances[r.recordId],
                  onOpenRecord: widget.onOpenRecord,
                ),
              );
            }
          }
      }
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}

String _formatReimburseFoldAmount(BigInt totalDeltaMinor, String codePrefix) {
  if (totalDeltaMinor < BigInt.zero) {
    return '-$codePrefix${formatMinor(totalDeltaMinor.abs())}';
  }
  return '+$codePrefix${formatMinor(totalDeltaMinor)}';
}

String _formatReimburseFoldSubtitle(
  AccountFlowReimburseReceiptFoldGroup<LedgerRecord> group,
) {
  final newestDt = DateTime.fromMillisecondsSinceEpoch(group.newestTimeMs);
  final oldestDt = DateTime.fromMillisecondsSinceEpoch(group.oldestTimeMs);
  final sameDay =
      newestDt.year == oldestDt.year &&
      newestDt.month == oldestDt.month &&
      newestDt.day == oldestDt.day;
  final sameMinute =
      sameDay &&
      newestDt.hour == oldestDt.hour &&
      newestDt.minute == oldestDt.minute;

  final datePart = sameMinute
      ? formatDateTime(newestDt)
      : (sameDay
            ? formatDate(newestDt)
            : '${formatDate(oldestDt)} ~ ${formatDate(newestDt)}');

  final remarks = <String>[];
  final seen = <String>{};
  for (final r in group.records) {
    final trimmed = r.remark.trim();
    if (trimmed.isNotEmpty && seen.add(trimmed)) {
      remarks.add(trimmed);
      if (remarks.length >= 2) break;
    }
  }

  if (remarks.isEmpty) return datePart;
  return '$datePart · ${remarks.join(' / ')}';
}

class _ReimburseFoldCollapsedTile extends StatelessWidget {
  const _ReimburseFoldCollapsedTile({
    required this.asset,
    required this.group,
    required this.codePrefix,
    required this.reconMode,
    required this.hideAmount,
    required this.afterBalance,
    required this.onExpand,
  });

  final Asset asset;
  final AccountFlowReimburseReceiptFoldGroup<LedgerRecord> group;
  final String codePrefix;
  final bool reconMode;
  final bool hideAmount;
  final BigInt? afterBalance;
  final VoidCallback onExpand;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    final amountText = _formatReimburseFoldAmount(
      group.totalDeltaMinor,
      codePrefix,
    );
    final isPositiveAmount = amountText.startsWith('+');
    final reconText = reconMode && afterBalance != null
        ? (hideAmount
              ? (asset.type == AssetType.credit
                    ? '***'
                    : (asset.type == AssetType.debt ? '剩余本金：***' : '余额：***'))
              : (asset.type == AssetType.credit
                    ? creditBalanceLabel(afterBalance!)
                    : (asset.type == AssetType.debt
                          ? '剩余本金：${formatMinor(afterBalance!)}'
                          : '余额：${formatMinor(afterBalance!)}')))
        : null;

    return ListTile(
      key: Key('reimb-fold-collapsed-${group.newestRecordId}'),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
      onTap: onExpand,
      leading: const RecordTypeIconAvatar(
        recordType: RecordType.reimburseReceipt,
        subType: RecordDirection.income,
        size: 40,
      ),
      title: Row(
        children: [
          const Flexible(
            child: Text('报销收款', maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(
              color: scheme.secondaryContainer,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text(
              '${group.records.length} 笔',
              maxLines: 1,
              softWrap: false,
              style: theme.textTheme.labelSmall?.copyWith(
                color: scheme.onSecondaryContainer,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
      subtitle: Text(
        _formatReimburseFoldSubtitle(group),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 140),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(
                amountText,
                maxLines: 1,
                softWrap: false,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: isPositiveAmount
                      ? (isDark ? Colors.green.shade300 : Colors.green.shade700)
                      : null,
                ),
              ),
            ),
            if (reconText != null) ...[
              const SizedBox(height: 2),
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  reconText,
                  maxLines: 1,
                  softWrap: false,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.outline,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ReimburseFoldExpandedHeader extends StatelessWidget {
  const _ReimburseFoldExpandedHeader({
    required this.group,
    required this.codePrefix,
    required this.onCollapse,
  });

  final AccountFlowReimburseReceiptFoldGroup<LedgerRecord> group;
  final String codePrefix;
  final VoidCallback onCollapse;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final amountText = _formatReimburseFoldAmount(
      group.totalDeltaMinor,
      codePrefix,
    );
    final isPositiveAmount = amountText.startsWith('+');

    return InkWell(
      key: Key('reimb-fold-expanded-${group.newestRecordId}'),
      onTap: onCollapse,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
        child: Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      '报销收款',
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
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      '收起 ${group.records.length} 笔',
                      maxLines: 1,
                      softWrap: false,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onPrimaryContainer,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 150),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  '合计 $amountText',
                  maxLines: 1,
                  softWrap: false,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: isPositiveAmount
                        ? (isDark
                              ? Colors.green.shade300
                              : Colors.green.shade700)
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Full-history flow list across all books with optional reconciliation running
/// balances (used by debt account detail views, `docs/modules/reconciliation.md`).
/// Returns a sliver.
class AssetFlowSection extends ConsumerWidget {
  const AssetFlowSection({
    super.key,
    required this.asset,
    required this.reconMode,
    this.onOpenRecord,
  });

  final Asset asset;
  final bool reconMode;
  final ValueChanged<String>? onOpenRecord;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    final hideAmount =
        asset.status == AssetStatus.hidden ||
        watchIsAssetAmountHidden(ref, asset.id);
    final recordsAsync = ref.watch(assetRecordsProvider(asset.id));
    final categories = ref.watch(crossBookCategoriesProvider).value ?? const [];
    final assets = ref.watch(assetsProvider).value ?? const [];
    final balances = ref.watch(reconciliationBalancesProvider(asset.id));
    final groups = ref.watch(assetMonthGroupsProvider(asset.id));

    return recordsAsync.when(
      loading: () => const SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.all(32),
          child: Center(child: CircularProgressIndicator()),
        ),
      ),
      error: (e, _) => SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Center(child: Text(safeMessage(e))),
        ),
      ),
      data: (records) {
        if (records.isEmpty) {
          return const SliverToBoxAdapter(
            child: TallyEmptyState(
              icon: Icons.receipt_long_outlined,
              title: '暂无账单明细',
            ),
          );
        }

        final catById = <int, RecordCategory>{
          for (final c in categories) c.id: c,
        };
        final cardColor = isDark
            ? scheme.surfaceContainerLow
            : Color.lerp(
                scheme.surfaceContainerLow,
                scheme.surfaceContainer,
                0.55,
              )!;

        return SliverList(
          delegate: SliverChildBuilderDelegate((context, groupIndex) {
            final group = groups[groupIndex];
            return Card(
              margin: const EdgeInsets.fromLTRB(16, 6, 16, 6),
              elevation: 0,
              surfaceTintColor: Colors.transparent,
              color: cardColor,
              clipBehavior: Clip.antiAlias,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                    child: Row(
                      children: [
                        Text(
                          '${group.year}年${group.month}月',
                          key: Key(
                            'flow-month-header-${group.year}-${group.month}',
                          ),
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                hideAmount
                                    ? (asset.type == AssetType.debt
                                          ? '本金增加 ***  本金归还 ***'
                                          : '流入 ***  流出 ***')
                                    : (asset.type == AssetType.debt
                                          ? '本金增加 ${formatMinor(group.inflow)}  本金归还 ${formatMinor(group.outflow)}'
                                          : '流入 ${formatMinor(group.inflow)}  流出 ${formatMinor(group.outflow)}'),
                                maxLines: 1,
                                softWrap: false,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  for (final r in group.items)
                    AssetFlowRecordTile(
                      asset: asset,
                      record: r,
                      categories: categories,
                      catById: catById,
                      assets: assets,
                      reconMode: reconMode,
                      afterBalance: balances[r.recordId],
                      onOpenRecord: onOpenRecord,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 2,
                      ),
                    ),
                  const SizedBox(height: 4),
                ],
              ),
            );
          }, childCount: groups.length),
        );
      },
    );
  }
}
