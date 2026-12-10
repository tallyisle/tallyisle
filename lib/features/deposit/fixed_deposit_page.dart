import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../data/db/database.dart';
import '../../data/repo/fixed_deposit_queries.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/fixed_deposit.dart';
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../backup/backup_providers.dart' show initialStartupSyncPendingProvider;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../records/record_detail_page.dart';
import 'fixed_deposit_editor_page.dart';
import 'fixed_deposit_providers.dart';

/// Standalone Fixed Deposit Management screen (`FixedDepositManageActivity`, docs/modules/fixed-deposit.md R1..R6).
///
/// Embedded inside `SavingsDepositHubPage` via [FixedDepositBodyView]; also kept
/// directly mountable for standalone widget tests.
class FixedDepositPage extends ConsumerStatefulWidget {
  const FixedDepositPage({super.key, this.initialAssetId, this.onRecordTap});

  /// Optional host account filter (`null` = global view across all eligible active accounts).
  final int? initialAssetId;

  /// Optional callback invoked when tapping a settled deposit's income bill chip.
  final void Function(String recordId)? onRecordTap;

  @override
  ConsumerState<FixedDepositPage> createState() => _FixedDepositPageState();
}

class _FixedDepositPageState extends ConsumerState<FixedDepositPage> {
  final GlobalKey<FixedDepositBodyViewState> _bodyKey =
      GlobalKey<FixedDepositBodyViewState>();
  bool _settling = false;

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);
    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('定期存款'),
          actions: buildModalAppBarActions(
            context,
            isModal: isPopupModal,
            actions: [
              IconButton(
                key: const Key('deposit_refresh_button'),
                tooltip: '结算并刷新',
                onPressed: _settling
                    ? null
                    : () => _bodyKey.currentState?.triggerSettle(),
                icon: const Icon(Icons.refresh),
              ),
              if (isDesktop)
                Padding(
                  padding: EdgeInsets.only(right: isPopupModal ? 0 : 12),
                  child: TallySoftButton.icon(
                    key: const Key('add_deposit_fab'),
                    compact: true,
                    onPressed: () => _bodyKey.currentState?.openCreate(),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('新建定存'),
                  ),
                ),
            ],
          ),
        ),
        floatingActionButton: isDesktop
            ? null
            : FloatingActionButton.extended(
                key: const Key('add_deposit_fab'),
                heroTag: 'fab-fixed-deposit',
                onPressed: () => _bodyKey.currentState?.openCreate(),
                icon: const Icon(Icons.add),
                label: const Text('新建定存'),
              ),
        body: FixedDepositBodyView(
          key: _bodyKey,
          initialAssetId: widget.initialAssetId,
          onRecordTap: widget.onRecordTap,
          onSettlingChanged: (v) {
            if (_settling != v && mounted) {
              setState(() => _settling = v);
            }
          },
        ),
      ),
    );
  }
}

/// Reusable Fixed Deposit body view shared by [FixedDepositPage] and
/// `SavingsDepositHubPage`.
class FixedDepositBodyView extends ConsumerStatefulWidget {
  const FixedDepositBodyView({
    super.key,
    this.initialAssetId,
    this.onRecordTap,
    this.onSettlingChanged,
  });

  final int? initialAssetId;
  final void Function(String recordId)? onRecordTap;
  final ValueChanged<bool>? onSettlingChanged;

  @override
  ConsumerState<FixedDepositBodyView> createState() =>
      FixedDepositBodyViewState();
}

class FixedDepositBodyViewState extends ConsumerState<FixedDepositBodyView>
    with AutomaticKeepAliveClientMixin {
  final _ids = CommandIds();
  int? _selectedAssetId;
  bool _settling = false;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _selectedAssetId = widget.initialAssetId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ref.read(initialStartupSyncPendingProvider)) return;
      unawaited(triggerSettle());
    });
  }

  @override
  void didUpdateWidget(covariant FixedDepositBodyView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialAssetId != widget.initialAssetId) {
      _selectedAssetId = widget.initialAssetId;
    }
  }

  void _setSettling(bool value) {
    _settling = value;
    widget.onSettlingChanged?.call(value);
  }

  Future<void> triggerSettle() async {
    if (!mounted || _settling) return;
    setState(() => _setSettling(true));
    try {
      final service = await ref.read(fixedDepositServiceProvider.future);
      final count = await service.settleDueDeposits(assetId: _selectedAssetId);
      if (count > 0) {
        await syncDesktopWidgetsBestEffort(ref);
      }
      if (count > 0 && mounted) {
        ref.invalidate(fixedDepositOverviewProvider);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
      }
    } finally {
      if (mounted) setState(() => _setSettling(false));
    }
  }

  Future<void> openCreate() async {
    await pushDesktopModalOrMaterialRoute<void>(
      context,
      child: FixedDepositEditorPage(initialAssetId: _selectedAssetId),
    );
    if (mounted) {
      ref.invalidate(fixedDepositOverviewProvider);
      unawaited(triggerSettle());
    }
  }

  Future<void> _openEdit(FixedDepositEntry entry) async {
    await pushDesktopModalOrMaterialRoute<void>(
      context,
      child: FixedDepositEditorPage(
        assetId: entry.asset.id,
        depositIndex: entry.index,
      ),
    );
    if (mounted) {
      ref.invalidate(fixedDepositOverviewProvider);
      unawaited(triggerSettle());
    }
  }

  Future<void> _deleteDeposit(FixedDepositEntry entry) async {
    final ok = await confirm(
      context,
      title: '删除这笔定期存款？',
      message: '关联的未删除转账或收益流水将一并撤销并安全回冲余额。',
      ok: '删除',
    );
    if (!ok || !mounted) return;
    try {
      final service = await ref.read(fixedDepositServiceProvider.future);
      await service.deleteDeposit(
        commandId: _ids.forPayload([
          'delete-deposit',
          entry.asset.id,
          entry.index,
          entry.item.depositDate,
        ]),
        assetId: entry.asset.id,
        index: entry.index,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (mounted) {
        ref.invalidate(fixedDepositOverviewProvider);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
      }
    }
  }

  Future<void> _onTapIncomeChip(FixedDepositEntry entry) async {
    final recId = entry.item.incomeRecordId;
    if (!entry.item.isSettled || recId == null || recId.isEmpty) return;
    try {
      final queries = await ref.read(fixedDepositQueriesProvider.future);
      final live = await queries.getLiveRecord(recId);
      if (!mounted) return;
      if (live == null) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('账单已不存在')));
        return;
      }
      if (widget.onRecordTap != null) {
        widget.onRecordTap!(recId);
      } else {
        await pushDesktopModalOrMaterialRoute<void>(
          context,
          child: RecordDetailPage(recordId: recId),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final hideGlobal = watchHideAssetMoney(ref);
    final displayPrefs = watchAssetListDisplayPrefs(ref);
    final overviewAsync = ref.watch(
      fixedDepositOverviewProvider(_selectedAssetId),
    );

    return KeyedSubtree(
      key: const Key('fixed_deposit_page'),
      child: asyncBody(overviewAsync, (overview) {
        final hideSummary =
            hideGlobal ||
            displayPrefs.hideOverviewHeader ||
            (_selectedAssetId != null &&
                displayPrefs.hiddenAmountAssetIds.contains(_selectedAssetId)) ||
            overview.entries.any(
              (e) => displayPrefs.hiddenAmountAssetIds.contains(e.asset.id),
            );
        return Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: isDesktop ? 800 : 720),
            child: ListView(
              padding: EdgeInsets.fromLTRB(16, 12, 16, isDesktop ? 24 : 88),
              children: [
                if (overview.eligibleAssets.isNotEmpty)
                  _AssetFilterBar(
                    eligibleAssets: overview.eligibleAssets,
                    selectedAssetId: _selectedAssetId,
                    onChanged: (nextId) {
                      setState(() => _selectedAssetId = nextId);
                      unawaited(triggerSettle());
                    },
                  ),
                const SizedBox(height: 8),
                _DepositSummaryCard(
                  header: overview.header,
                  masked: hideSummary,
                ),
                const SizedBox(height: 16),
                if (overview.entries.isEmpty)
                  const _EmptyDepositView()
                else
                  for (final entry in overview.entries)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: _DepositEntryCard(
                        entry: entry,
                        masked:
                            hideGlobal ||
                            displayPrefs.hiddenAmountAssetIds.contains(
                              entry.asset.id,
                            ),
                        onEdit: () => _openEdit(entry),
                        onDelete: () => _deleteDeposit(entry),
                        onTapIncomeChip: () => _onTapIncomeChip(entry),
                      ),
                    ),
              ],
            ),
          ),
        );
      }),
    );
  }
}

class _AssetFilterBar extends StatelessWidget {
  const _AssetFilterBar({
    required this.eligibleAssets,
    required this.selectedAssetId,
    required this.onChanged,
  });

  final List<Asset> eligibleAssets;
  final int? selectedAssetId;
  final ValueChanged<int?> onChanged;

  @override
  Widget build(BuildContext context) {
    final validSelected =
        selectedAssetId != null &&
            eligibleAssets.any((a) => a.id == selectedAssetId)
        ? selectedAssetId!
        : noRef;
    return TallySelectField<int>(
      key: const Key('deposit_asset_filter'),
      label: '筛选账户',
      value: validSelected,
      isDense: true,
      options: [
        const TallySelectOption(value: noRef, label: '全部合格账户'),
        for (final a in eligibleAssets)
          TallySelectOption(value: a.id, label: a.name),
      ],
      onChanged: (v) => onChanged(v == noRef ? null : v),
    );
  }
}

class _DepositSummaryCard extends StatelessWidget {
  const _DepositSummaryCard({required this.header, this.masked = false});

  final FixedDepositHeaderSummary header;
  final bool masked;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      key: const Key('deposit_summary_card'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _tonalCardColor(Theme.of(context)),
      shape: _tonalCardShape,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            Expanded(
              child: _MetricColumn(
                label: '累计定存本金',
                valueKey: const Key('deposit_total_principal'),
                valueText: masked
                    ? '***'
                    : formatCurrencyMinor(header.totalPrincipalMinor),
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            Expanded(
              child: _MetricColumn(
                label: '待收利息收益',
                valueKey: const Key('deposit_pending_income'),
                valueText: masked
                    ? '***'
                    : formatCurrencyMinor(header.pendingIncomeMinor),
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: theme.colorScheme.primary,
                ),
              ),
            ),
            Expanded(
              child: _MetricColumn(
                label: '已获结清收益',
                valueKey: const Key('deposit_settled_income'),
                valueText: masked
                    ? '***'
                    : formatCurrencyMinor(header.settledIncomeMinor),
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: theme.colorScheme.tertiary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MetricColumn extends StatelessWidget {
  const _MetricColumn({
    required this.label,
    required this.valueKey,
    required this.valueText,
    this.style,
  });

  final String label;
  final Key valueKey;
  final String valueText;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(right: 6),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(height: 6),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            valueText,
            key: valueKey,
            maxLines: 1,
            softWrap: false,
            style: style,
          ),
        ),
      ],
    ),
  );
}

class _EmptyDepositView extends StatelessWidget {
  const _EmptyDepositView();

  @override
  Widget build(BuildContext context) {
    return const TallyEmptyState(
      icon: Icons.savings_outlined,
      title: '暂无定期存款记录',
      subtitle: '记录银行存单本金、利率与期限，到期可自动结算利息',
    );
  }
}

class _DepositEntryCard extends StatelessWidget {
  const _DepositEntryCard({
    required this.entry,
    this.masked = false,
    required this.onEdit,
    required this.onDelete,
    required this.onTapIncomeChip,
  });

  final FixedDepositEntry entry;
  final bool masked;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback onTapIncomeChip;

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final theme = Theme.of(context);
    final item = entry.item;
    final curr = entry.effectiveCurrency;
    final currPrefix = curr == 'CNY' ? '¥' : '$curr ';
    final periodLabel = item.periodUnit == DepositPeriodUnit.month
        ? '${item.periodCount}个月'
        : '${item.periodCount}年';
    final depositDateText = formatDate(
      DateTime.fromMillisecondsSinceEpoch(item.depositDate),
    );
    final dueDateText = formatDate(
      DateTime.fromMillisecondsSinceEpoch(item.dueDate),
    );
    final statusLabel = item.isSettled ? '已结束' : '进行中';
    final rolloverLabel = formatFixedDepositRolloverLabel(
      rolloverMode: item.rolloverMode,
      isSettled: item.isSettled,
    );
    final periodInfoText = rolloverLabel == null
        ? '年化 ${annualRateToPercentString(item.annualRate)}% · 存期 $periodLabel · $depositDateText 至 $dueDateText'
        : '年化 ${annualRateToPercentString(item.annualRate)}% · 存期 $periodLabel · $rolloverLabel · $depositDateText 至 $dueDateText';

    return Card(
      key: Key('deposit_card_${entry.asset.id}_${entry.index}'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _tonalCardColor(Theme.of(context)),
      shape: _tonalCardShape,
      margin: EdgeInsets.zero,
      child: InkWell(
        onTap: onEdit,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      entry.asset.name,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: item.isSettled
                          ? theme.colorScheme.surfaceContainerHighest
                          : theme.colorScheme.primaryContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      statusLabel,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: item.isSettled
                            ? theme.colorScheme.onSurfaceVariant
                            : theme.colorScheme.onPrimaryContainer,
                      ),
                    ),
                  ),
                  IconButton(
                    key: Key('deposit_edit_${entry.asset.id}_${entry.index}'),
                    visualDensity: VisualDensity.compact,
                    tooltip: '编辑',
                    icon: const Icon(Icons.edit_outlined, size: 20),
                    onPressed: onEdit,
                  ),
                  IconButton(
                    key: Key('deposit_delete_${entry.asset.id}_${entry.index}'),
                    visualDensity: VisualDensity.compact,
                    tooltip: '删除',
                    icon: const Icon(Icons.delete_outline, size: 20),
                    onPressed: onDelete,
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        masked
                            ? '本金 ***'
                            : '本金 $currPrefix${formatMinor(item.moneyMinor)}',
                        maxLines: 1,
                        softWrap: false,
                        style: theme.textTheme.bodyLarge?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: isDesktop && !item.isSettled
                        ? Container(
                            key: Key(
                              'deposit_income_chip_${entry.asset.id}_${entry.index}',
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: theme.colorScheme.secondaryContainer,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                masked
                                    ? '预期收益 ***'
                                    : '预期收益 $currPrefix${formatMinor(item.expectedIncomeMinor)}',
                                maxLines: 1,
                                softWrap: false,
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: theme.colorScheme.onSecondaryContainer,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          )
                        : ActionChip(
                            key: Key(
                              'deposit_income_chip_${entry.asset.id}_${entry.index}',
                            ),
                            visualDensity: isDesktop
                                ? null
                                : VisualDensity.compact,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                item.isSettled
                                    ? (masked
                                          ? '已结收益 ***'
                                          : '已结收益 $currPrefix${formatMinor(item.expectedIncomeMinor)}')
                                    : (masked
                                          ? '预期收益 ***'
                                          : '预期收益 $currPrefix${formatMinor(item.expectedIncomeMinor)}'),
                                maxLines: 1,
                                softWrap: false,
                              ),
                            ),
                            onPressed: item.isSettled ? onTapIncomeChip : null,
                          ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(periodInfoText, style: theme.textTheme.bodySmall),
              if (entry.fromAssetName != null) ...[
                const SizedBox(height: 4),
                Text(
                  '转出账户：${entry.fromAssetName}',
                  style: theme.textTheme.bodySmall,
                ),
              ],
              if (item.remark.trim().isNotEmpty) ...[
                const SizedBox(height: 4),
                Text('备注：${item.remark}', style: theme.textTheme.bodySmall),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Borderless soft tonal card surface (16dp) shared by this feature's cards.
Color _tonalCardColor(ThemeData theme) {
  final scheme = theme.colorScheme;
  return theme.brightness == Brightness.dark
      ? scheme.surfaceContainerLow
      : Color.lerp(scheme.surfaceContainerLow, scheme.surfaceContainer, 0.55)!;
}

const RoundedRectangleBorder _tonalCardShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.all(Radius.circular(16)),
);
