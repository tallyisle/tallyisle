import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/batch_edit_rules.dart'
    show isInstallmentGeneratedRecord;
import '../../data/repo/import_batch_queries.dart';
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'csv_transfer_providers.dart';

const _uuid = Uuid();

class ImportBatchesPage extends StatelessWidget {
  const ImportBatchesPage({super.key});

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);
    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        key: const Key('import_batches_page'),
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('导入记录管理'),
          actions: buildModalAppBarActions(context, isModal: isPopupModal),
        ),
        body: const ImportBatchesBodyView(),
      ),
    );
  }
}

class ImportBatchesBodyView extends ConsumerStatefulWidget {
  const ImportBatchesBodyView({super.key});

  @override
  ConsumerState<ImportBatchesBodyView> createState() =>
      _ImportBatchesBodyViewState();
}

class _ImportBatchesBodyViewState extends ConsumerState<ImportBatchesBodyView> {
  bool _showHidden = false;
  int? _busyBatchId;

  Future<void> _toggleHidden(ImportBatchSummary summary) async {
    if (_busyBatchId != null) return;
    final batch = summary.batch;
    final nextHidden = !batch.hidden;
    setState(() => _busyBatchId = batch.id);
    try {
      final service = await ref.read(csvExcelServiceProvider.future);
      await service.setBatchHidden(
        commandId: _uuid.v4(),
        batchId: batch.id,
        hidden: nextHidden,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(nextHidden ? '已移入隐藏记录' : '已恢复到导入记录')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    } finally {
      if (mounted) setState(() => _busyBatchId = null);
    }
  }

  Future<void> _confirmAndUndo(ImportBatchSummary summary) async {
    if (_busyBatchId != null) return;
    final batch = summary.batch;
    final ok = await _showUndoConfirmDialog(
      context,
      platformName: batch.platform,
      liveBillCount: summary.liveBillCount,
    );
    if (!ok || !mounted) return;

    setState(() => _busyBatchId = batch.id);
    try {
      final service = await ref.read(csvExcelServiceProvider.future);
      await service.undoBatch(commandId: _uuid.v4(), batchId: batch.id);
      await syncDesktopWidgetsBestEffort(ref);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已撤销导入批次并回退账户余额')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    } finally {
      if (mounted) setState(() => _busyBatchId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final visibleAsync = ref.watch(visibleImportBatchesProvider);
    final hiddenAsync = ref.watch(hiddenImportBatchesProvider);

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: SizedBox(
            width: double.infinity,
            child: SegmentedButton<bool>(
              key: const Key('import_batches_filter_segmented'),
              showSelectedIcon: false,
              segments: const [
                ButtonSegment<bool>(
                  value: false,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '导入记录',
                      key: Key('visible_batches_tab'),
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
                ButtonSegment<bool>(
                  value: true,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '已隐藏',
                      key: Key('hidden_batches_tab'),
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
              ],
              selected: {_showHidden},
              onSelectionChanged: (selection) =>
                  setState(() => _showHidden = selection.first),
            ),
          ),
        ),
        Expanded(
          child: _showHidden
              ? asyncBody(
                  hiddenAsync,
                  (items) => _BatchListView(
                    items: items,
                    emptyText: '暂无已隐藏的导入批次',
                    emptySubtitle: '隐藏的历史导入批次会收纳于此，可随时取消隐藏或查看明细',
                    busyBatchId: _busyBatchId,
                    onToggleHidden: _toggleHidden,
                    onUndo: _confirmAndUndo,
                  ),
                )
              : asyncBody(
                  visibleAsync,
                  (items) => _BatchListView(
                    items: items,
                    emptyText: '暂无导入批次记录',
                    emptySubtitle: '从微信、支付宝或表格导入账单后，批次记录会显示在此，支持随时整批撤销',
                    busyBatchId: _busyBatchId,
                    onToggleHidden: _toggleHidden,
                    onUndo: _confirmAndUndo,
                  ),
                ),
        ),
      ],
    );

    if (!isDesktop) return content;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780),
        child: content,
      ),
    );
  }
}

class _BatchListView extends StatelessWidget {
  const _BatchListView({
    required this.items,
    required this.emptyText,
    required this.emptySubtitle,
    required this.busyBatchId,
    required this.onToggleHidden,
    required this.onUndo,
  });

  final List<ImportBatchSummary> items;
  final String emptyText;
  final String emptySubtitle;
  final int? busyBatchId;
  final ValueChanged<ImportBatchSummary> onToggleHidden;
  final ValueChanged<ImportBatchSummary> onUndo;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) {
      return TallyEmptyState(
        icon: Icons.history_toggle_off_outlined,
        title: emptyText,
        subtitle: emptySubtitle,
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      itemCount: items.length,
      separatorBuilder: (_, _) => const SizedBox(height: 12),
      itemBuilder: (context, index) {
        final summary = items[index];
        final batch = summary.batch;
        final isBusy = busyBatchId == batch.id;
        final importedAt = DateTime.fromMillisecondsSinceEpoch(
          batch.importTime,
        );

        return Card(
          margin: EdgeInsets.zero,
          elevation: 0,
          surfaceTintColor: Colors.transparent,
          clipBehavior: Clip.antiAlias,
          shape: _tonalCardShape,
          color: _tonalCardColor(Theme.of(context)),
          key: Key('import_batch_card_${batch.id}'),
          child: InkWell(
            onTap: isBusy
                ? null
                : () => pushDesktopModalOrMaterialRoute<void>(
                    context,
                    child: ImportBatchDetailPage(batchId: batch.id),
                  ),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          batch.platform,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                      Text(
                        formatDateTime(importedAt),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '共识别 ${batch.importRecordCount} 行 · '
                    '现存 ${summary.liveBillCount} 笔账单 · '
                    '新建分类 ${batch.importCategoryCount} 个',
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TallySoftButton.icon(
                        key: Key('toggle_hide_batch_${batch.id}'),
                        compact: true,
                        onPressed: isBusy
                            ? null
                            : () => onToggleHidden(summary),
                        icon: Icon(
                          batch.hidden
                              ? Icons.visibility_outlined
                              : Icons.visibility_off_outlined,
                          size: 16,
                        ),
                        label: Text(batch.hidden ? '取消隐藏' : '隐藏批次'),
                      ),
                      const SizedBox(width: 8),
                      TallySoftButton.icon(
                        key: Key('undo_batch_button_${batch.id}'),
                        compact: true,
                        onPressed: isBusy ? null : () => onUndo(summary),
                        icon: const Icon(Icons.undo, size: 16),
                        label: const Text('撤销批次'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class ImportBatchDetailPage extends ConsumerStatefulWidget {
  const ImportBatchDetailPage({required this.batchId, super.key});

  final int batchId;

  @override
  ConsumerState<ImportBatchDetailPage> createState() =>
      _ImportBatchDetailPageState();
}

class _ImportBatchDetailPageState extends ConsumerState<ImportBatchDetailPage> {
  bool _busy = false;

  Future<void> _undoFromDetail(String platformName, int liveCount) async {
    if (_busy) return;
    final ok = await _showUndoConfirmDialog(
      context,
      platformName: platformName,
      liveBillCount: liveCount,
    );
    if (!ok || !mounted) return;

    setState(() => _busy = true);
    try {
      final service = await ref.read(csvExcelServiceProvider.future);
      await service.undoBatch(commandId: _uuid.v4(), batchId: widget.batchId);
      await syncDesktopWidgetsBestEffort(ref);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已撤销导入批次并回退账户余额')));
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
      setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final batchAsync = ref.watch(importBatchProvider(widget.batchId));
    final recordsAsync = ref.watch(importBatchRecordsProvider(widget.batchId));

    final batch = batchAsync.value;
    final livePrimaryCount =
        recordsAsync.value
            ?.where((e) => e.record.type != RecordType.fee)
            .length ??
        0;

    return PopScope(
      canPop: !_busy,
      child: DesktopModalEscapeScope(
        enabled: isCenteredModalPopupRoute(context),
        child: Scaffold(
          key: const Key('import_batch_detail_page'),
          appBar: AppBar(
            automaticallyImplyLeading: !isCenteredModalPopupRoute(context),
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: Text(batch == null ? '批次账单明细' : '${batch.platform} 明细'),
            actions: buildModalAppBarActions(
              context,
              actions: [
                if (batch != null)
                  TextButton(
                    key: const Key('detail_undo_batch_button'),
                    onPressed: _busy
                        ? null
                        : () =>
                              _undoFromDetail(batch.platform, livePrimaryCount),
                    child: const Text('撤销批次'),
                  ),
              ],
            ),
          ),
          body: asyncBody(recordsAsync, (records) {
            if (records.isEmpty) {
              return const TallyEmptyState(
                icon: Icons.receipt_long_outlined,
                title: '该批次下已无现存账单记录',
              );
            }
            final list = ListView.builder(
              padding: const EdgeInsets.all(16),
              itemCount: records.length,
              itemBuilder: (context, index) {
                final item = records[index];
                final r = item.record;
                final dt = DateTime.fromMillisecondsSinceEpoch(r.recordTime);
                final title = _recordTitle(item);
                final accountSummary = _accountSummary(item);
                final bookLabel = item.bookName ?? '默认账本';

                return Padding(
                  padding: EdgeInsets.only(
                    bottom: index == records.length - 1 ? 0 : 8,
                  ),
                  child: Card(
                    margin: EdgeInsets.zero,
                    elevation: 0,
                    surfaceTintColor: Colors.transparent,
                    clipBehavior: Clip.antiAlias,
                    shape: _tonalCardShape,
                    color: _tonalCardColor(Theme.of(context)),
                    child: ListTile(
                      key: Key('batch_record_tile_${r.recordId}'),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      isThreeLine: r.remark.isNotEmpty,
                      title: Text(title),
                      subtitle: Text(
                        '$bookLabel · $accountSummary · ${formatDateTime(dt)}'
                        '${r.remark.isEmpty ? '' : '\n${r.remark}'}',
                      ),
                      trailing: Text(
                        _formatRecordAmount(item),
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                  ),
                );
              },
            );
            if (!isDesktop) return list;
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: list,
              ),
            );
          }),
        ),
      ),
    );
  }

  static String _recordTitle(BatchRecordItem item) {
    final r = item.record;
    if ((r.type == RecordType.expense || r.type == RecordType.income) &&
        r.moneyMinor.isNegative &&
        !isInstallmentGeneratedRecord(r.installment)) {
      return '退款 · ${item.categoryName ?? '未分类'}';
    }
    return switch (r.type) {
      RecordType.expense ||
      RecordType.income ||
      RecordType.reimbursable ||
      RecordType.reimburseReceipt ||
      RecordType.advanceIncome ||
      RecordType.advanceExpense =>
        '${RecordType.names[r.type] ?? '账单'} · ${item.categoryName ?? '未分类'}',
      RecordType.transfer => '转账',
      RecordType.fee => '手续费',
      _ => () {
        final label = RecordType.names[r.type] ?? '账单';
        final cat = item.categoryName;
        return (cat != null && cat.isNotEmpty) ? '$label · $cat' : label;
      }(),
    };
  }

  static String _accountSummary(BatchRecordItem item) {
    final r = item.record;
    if (r.type == RecordType.transfer) {
      final from = item.fromAssetName ?? '未指定账户';
      final to = item.toAssetName ?? '未指定账户';
      return '$from -> $to';
    }
    if (r.type == RecordType.borrowIn ||
        r.type == RecordType.lendOut ||
        r.type == RecordType.repay ||
        r.type == RecordType.collect ||
        r.type == RecordType.debtInterest) {
      final from = item.fromAssetName;
      final to = item.toAssetName;
      if (from != null && to != null) return '$from -> $to';
      return from ?? to ?? '不选账户';
    }
    if (r.type == RecordType.reimbursable ||
        r.type == RecordType.balanceAdjust) {
      return item.fromAssetName ?? item.assetName ?? '不选账户';
    }
    return item.assetName ?? '不选账户';
  }

  static String _formatRecordAmount(BatchRecordItem item) {
    final r = item.record;
    final absStr = formatMinor(r.moneyMinor.abs());
    return switch (r.type) {
      RecordType.expense ||
      RecordType.reimbursable ||
      RecordType.fee ||
      RecordType.installmentPrincipal =>
        r.moneyMinor.isNegative ? '+$absStr' : '-$absStr',
      RecordType.income ||
      RecordType.reimburseReceipt ||
      RecordType.depositInterest =>
        r.moneyMinor.isNegative ? '-$absStr' : '+$absStr',
      RecordType.debtInterest ||
      RecordType.reimburseDiff => switch (r.subType) {
        RecordDirection.expense =>
          r.moneyMinor.isNegative ? '+$absStr' : '-$absStr',
        RecordDirection.income =>
          r.moneyMinor.isNegative ? '-$absStr' : '+$absStr',
        _ => formatMinor(r.moneyMinor),
      },
      RecordType.balanceAdjust =>
        r.moneyMinor > BigInt.zero ? '+$absStr' : formatMinor(r.moneyMinor),
      _ => formatMinor(r.moneyMinor),
    };
  }
}

Future<bool> _showUndoConfirmDialog(
  BuildContext context, {
  required String platformName,
  required int liveBillCount,
}) async =>
    await showTallyAdaptiveSheetOrDialog<bool>(
      context: context,
      builder: (dialogContext) => TallyModalScaffold(
        title: '确认撤销导入批次？',
        body: Text(
          '将删除「$platformName」批次现存的 $liveBillCount 笔账单（含关联手续费）'
          '并对称回退对应账户余额。导入时新建的分类、标签及账本将予以保留。',
        ),
        actions: [
          TallySoftButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('confirm_undo_batch_button'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('确认撤销'),
          ),
        ],
      ),
    ) ==
    true;

Color _tonalCardColor(ThemeData theme) {
  final scheme = theme.colorScheme;
  return theme.brightness == Brightness.dark
      ? scheme.surfaceContainerLow
      : Color.lerp(scheme.surfaceContainerLow, scheme.surfaceContainer, 0.55)!;
}

const _tonalCardShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.all(Radius.circular(16)),
);
