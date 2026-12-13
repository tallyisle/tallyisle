import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../data/db/database.dart';
import '../../domain/ledger/effects.dart' show effectiveReimburseAssetId;
import '../../domain/ledger/record_extra.dart';
import '../../domain/ledger/record_relations.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/debt_rules.dart' show LoanInfo;
import '../../domain/rules/installment_rules.dart'
    show parseInstallmentRecordKey;
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/common.dart';
import 'batch_edit_providers.dart';

class BatchEditPage extends ConsumerStatefulWidget {
  const BatchEditPage({
    super.key,
    this.initialBookId,
    this.initialSelectedIds = const <String>{},
  });

  final int? initialBookId;
  final Set<String> initialSelectedIds;

  @override
  ConsumerState<BatchEditPage> createState() => _BatchEditPageState();
}

class _BatchEditPageState extends ConsumerState<BatchEditPage> {
  final _searchController = TextEditingController();
  final _ids = CommandIds();
  late final Set<String> _selectedIds = {...widget.initialSelectedIds};

  int? _bookId;
  String _keyword = '';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _bookId = widget.initialBookId;
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  static String _catTitle(List<RecordCategory> cats, int id) {
    final c = cats.where((x) => x.id == id).firstOrNull;
    if (c == null) return '未分类';
    if (c.parentCatId != -1) {
      final p = cats.where((x) => x.id == c.parentCatId).firstOrNull;
      if (p != null) return '${p.name} · ${c.name}';
    }
    return c.name;
  }

  static String _assetTitle(List<Asset> assets, int id) => id == noRef
      ? '无账户'
      : (assets.where((a) => a.id == id).firstOrNull?.name ?? '已删除账户');

  static bool _isDepositAsset(List<Asset> assets, int id) {
    if (id == noRef) return false;
    final hit = assets.where((a) => a.id == id).firstOrNull;
    if (hit == null ||
        hit.type != AssetType.debt ||
        hit.subType != AssetType.debtLend) {
      return false;
    }
    try {
      return LoanInfo.parse(hit.loanInfo).isDeposit;
    } on Failure {
      return false;
    }
  }

  static (String title, String subtitle, String amount) _describeRecord(
    LedgerRecord r,
    List<RecordCategory> cats,
    List<Asset> assets,
  ) {
    final dt = DateTime.fromMillisecondsSinceEpoch(r.recordTime);
    final timeStr = formatDateTime(dt);
    final rawAmt = formatMinor(r.moneyMinor.abs());

    if (r.type == RecordType.transfer) {
      final pair =
          '${_assetTitle(assets, r.fromAssetId)} → ${_assetTitle(assets, r.toAssetId)}';
      return (
        '转账',
        [timeStr, pair, if (r.remark.isNotEmpty) r.remark].join(' · '),
        rawAmt,
      );
    }

    final isRefund =
        (r.type == RecordType.expense || r.type == RecordType.income) &&
        r.moneyMinor < BigInt.zero &&
        !isInstallmentGeneratedRecord(r.installment);
    final catPart = requiredCategoryTypeForRecord(r.type) != null
        ? _catTitle(cats, r.recordCatId)
        : (r.type == RecordType.lendOut && _isDepositAsset(assets, r.toAssetId)
              ? '交押金'
              : (r.type == RecordType.collect &&
                        _isDepositAsset(assets, r.fromAssetId)
                    ? '退押金'
                    : (RecordType.names[r.type] ?? '账单')));
    final title = isRefund ? '退款 · $catPart' : catPart;

    final int effectiveAsset = r.type == RecordType.reimbursable
        ? effectiveReimburseAssetId(r.fromAssetId, r.assetId)
        : r.assetId;
    final subtitle = [
      timeStr,
      if (effectiveAsset != noRef) _assetTitle(assets, effectiveAsset),
      if (r.remark.isNotEmpty) r.remark,
    ].join(' · ');

    final sign = switch (r.type) {
      RecordType.expense ||
      RecordType.reimbursable ||
      RecordType.fee ||
      RecordType.installmentPrincipal when r.moneyMinor < BigInt.zero => '+',
      RecordType.income when r.moneyMinor < BigInt.zero => '-',
      RecordType.expense ||
      RecordType.reimbursable ||
      RecordType.fee ||
      RecordType.installmentPrincipal ||
      RecordType.advanceExpense => '-',
      RecordType.income ||
      RecordType.depositInterest ||
      RecordType.advanceIncome => '+',
      _ => '',
    };
    return (title, subtitle, '$sign$rawAmt');
  }

  static bool _isDeductionSettledDepositPrincipal(
    LedgerRecord r,
    BatchPlanLockSet planLocks,
  ) {
    final lockedDeposits = planLocks.deductionSettledDepositAssetIds;
    if (lockedDeposits.isEmpty) return false;
    if (r.type != RecordType.borrowIn &&
        r.type != RecordType.lendOut &&
        r.type != RecordType.repay &&
        r.type != RecordType.collect) {
      return false;
    }
    return (r.fromAssetId != noRef && lockedDeposits.contains(r.fromAssetId)) ||
        (r.toAssetId != noRef && lockedDeposits.contains(r.toAssetId)) ||
        (r.assetId != noRef && lockedDeposits.contains(r.assetId));
  }

  String? _planDeleteLockReason(LedgerRecord r, BatchPlanLockSet planLocks) {
    final instKey = parseInstallmentRecordKey(r.installment);
    if (instKey != null &&
        planLocks.earlySettledInstallments.containsKey(instKey.installmentId)) {
      final sp = planLocks.earlySettledInstallments[instKey.installmentId];
      if (sp == null || instKey.period >= sp) {
        return '提前结清生成的分期账单不支持直接删除，请前往分期详情管理';
      }
    }
    if (planLocks.savingsRecordIds.contains(r.recordId)) {
      return '存钱计划打卡转账单不支持直接删除，请前往存钱计划管理';
    }
    if (planLocks.fixedDepositRecordIds.contains(r.recordId)) {
      return '定期存款关联账单不支持直接删除，请前往定期存款详情管理';
    }
    if (_isDeductionSettledDepositPrincipal(r, planLocks)) {
      return '该押金已按扣损支出结清，请先重新开启后再删除本金流水';
    }
    return null;
  }

  Future<void> _confirmBatchDelete(
    List<LedgerRecord> selectedRecords,
    BatchPlanLockSet planLocks,
  ) async {
    if (selectedRecords.isEmpty) return;
    for (final r in selectedRecords) {
      final lockReason = _planDeleteLockReason(r, planLocks);
      if (lockReason != null) {
        _showSnack(lockReason);
        return;
      }
    }
    final ids = [for (final r in selectedRecords) r.recordId];
    final ok = await confirm(
      context,
      title: '确认批量删除',
      message:
          '将永久删除已选中的 ${ids.length} 笔账单（含关联转账手续费及退款/报销子记录），并自动回冲关联账户余额。此操作不可撤销。',
      ok: '确认删除',
    );
    if (!ok || !mounted) return;

    setState(() => _busy = true);
    try {
      final service = await ref.read(batchRecordServiceProvider.future);
      final sorted = ids.toList()..sort();
      final result = await service.batchDelete(
        commandId: _ids.forPayload(['ui-batch-delete', sorted]),
        recordIds: ids,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (!mounted) return;
      setState(() => _selectedIds.removeAll(ids));
      _showSnack(
        '已删除 ${result.deletedPrimaryCount} 笔账单（共清理 ${result.deletedTotalRowCount} 条记录）',
      );
    } catch (e) {
      _showSnack(safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  bool _isRecordEditable(LedgerRecord r, BatchPlanLockSet planLocks) {
    try {
      validateRecordEditableInBatch(
        type: r.type,
        relations: RecordRelations.parse(r.relInfo),
        extra: RecordExtra.parse(r.extraInfo),
        installment: r.installment,
        isSavingsPlanRecord: planLocks.savingsRecordIds.contains(r.recordId),
        isFixedDepositRecord: planLocks.fixedDepositRecordIds.contains(
          r.recordId,
        ),
        isPartiallySettledAdvance: planLocks.advanceOriginsWithChildren
            .contains(r.recordId),
      );
      return true;
    } on Object {
      return false;
    }
  }

  Future<void> _openBatchEditSheet({
    required int currentBookId,
    required List<AccountBook> books,
    required List<Asset> assets,
    required List<Tag> tags,
    required List<LedgerRecord> selectedRecords,
    required BatchPlanLockSet planLocks,
  }) async {
    if (selectedRecords.isEmpty) return;

    // Pre-check R1 editability so the user gets immediate clear feedback.
    try {
      for (final r in selectedRecords) {
        validateRecordEditableInBatch(
          type: r.type,
          relations: RecordRelations.parse(r.relInfo),
          extra: RecordExtra.parse(r.extraInfo),
          installment: r.installment,
          isSavingsPlanRecord: planLocks.savingsRecordIds.contains(r.recordId),
          isFixedDepositRecord: planLocks.fixedDepositRecordIds.contains(
            r.recordId,
          ),
          isPartiallySettledAdvance: planLocks.advanceOriginsWithChildren
              .contains(r.recordId),
        );
      }
    } catch (e) {
      _showSnack(safeMessage(e));
      return;
    }

    final isDesktop = DesktopAdaptive.useCenteredModalDialog(context);
    final patch = isDesktop
        ? await showDialog<BatchEditPatch>(
            context: context,
            builder: (_) => Dialog(
              key: const Key('batch-edit-dialog'),
              constraints: const BoxConstraints(maxWidth: 520, maxHeight: 680),
              clipBehavior: Clip.antiAlias,
              child: _BatchEditConfigSheet(
                currentBookId: currentBookId,
                books: books,
                assets: assets,
                tags: tags,
                selectedRecords: selectedRecords,
                depositDeductionRecordIds: planLocks.depositDeductionRecordIds,
                isDialog: true,
              ),
            ),
          )
        : await showModalBottomSheet<BatchEditPatch>(
            context: context,
            useRootNavigator: true,
            isScrollControlled: true,
            useSafeArea: true,
            showDragHandle: true,
            builder: (_) => _BatchEditConfigSheet(
              currentBookId: currentBookId,
              books: books,
              assets: assets,
              tags: tags,
              selectedRecords: selectedRecords,
              depositDeductionRecordIds: planLocks.depositDeductionRecordIds,
            ),
          );
    if (patch == null || !patch.hasChanges || !mounted) return;

    setState(() => _busy = true);
    try {
      final service = await ref.read(batchRecordServiceProvider.future);
      final ids = [for (final r in selectedRecords) r.recordId]..sort();
      final result = await service.batchEdit(
        commandId: _ids.forPayload([
          'ui-batch-edit',
          ids,
          patch.toPayloadJson(),
        ]),
        recordIds: ids,
        patch: patch,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (!mounted) return;
      setState(() => _selectedIds.clear());
      _showSnack('已批量更新 ${result.updatedRecordCount} 笔账单');
    } catch (e) {
      _showSnack(safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final booksAsync = ref.watch(booksProvider);
    final activeBookId = ref.watch(currentBookIdProvider).value ?? 1;
    final assets = ref.watch(assetsProvider).value ?? const <Asset>[];
    final tags = ref.watch(tagsProvider).value ?? const <Tag>[];
    final planLocksAsync = ref.watch(batchPlanLockSetProvider);
    final planLocks = planLocksAsync.value ?? emptyBatchPlanLockSet;

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final loadedBooks = booksAsync.value ?? const <AccountBook>[];
    final int? barBookId = loadedBooks.isEmpty
        ? null
        : (loadedBooks.any((b) => b.id == _bookId)
              ? _bookId!
              : (loadedBooks.any((b) => b.id == activeBookId)
                    ? activeBookId
                    : loadedBooks.first.id));
    final barBookName = barBookId == null
        ? null
        : loadedBooks.where((b) => b.id == barBookId).firstOrNull?.name;

    return Scaffold(
      appBar: AppBar(
        scrolledUnderElevation: isDesktop ? 0 : null,
        title: const Text('账单批量管理'),
        actions: [
          if (barBookId != null && barBookName != null)
            Center(
              child: Padding(
                padding: const EdgeInsets.only(right: 12),
                child: TallyTopBarPill(
                  key: const Key('batch-book-dropdown'),
                  label: barBookName,
                  highlighted: barBookId != activeBookId,
                  onTap: _busy
                      ? () {}
                      : () async {
                          final picked =
                              await showTallySelectSheetOrDialog<int>(
                                context,
                                title: '切换账本',
                                currentValue: barBookId,
                                options: [
                                  for (final b in loadedBooks)
                                    TallySelectOption<int>(
                                      value: b.id,
                                      label: b.name,
                                    ),
                                ],
                              );
                          if (picked == null || !mounted) return;
                          setState(() {
                            _bookId = picked.value;
                            _selectedIds.clear();
                          });
                        },
                ),
              ),
            ),
        ],
      ),
      body: asyncBody(booksAsync, (books) {
        if (books.isEmpty) {
          return const Center(child: Text('暂无账本'));
        }
        final effectiveBookId = books.any((b) => b.id == _bookId)
            ? _bookId!
            : (books.any((b) => b.id == activeBookId)
                  ? activeBookId
                  : books.first.id);

        final recordsAsync = ref.watch(
          batchBookRecordsProvider(effectiveBookId),
        );
        final cats =
            ref.watch(allCategoriesProvider(effectiveBookId)).value ??
            const <RecordCategory>[];

        return recordsAsync.when(
          loading: () => const Loading(),
          error: (e, _) => ErrorView(e),
          data: (allRecords) {
            if (planLocksAsync.isLoading && !planLocksAsync.hasValue) {
              return const Loading();
            }
            final kw = _keyword.trim().toLowerCase();
            final visibleRecords = kw.isEmpty
                ? allRecords
                : allRecords.where((r) {
                    final (title, sub, amt) = _describeRecord(r, cats, assets);
                    return title.toLowerCase().contains(kw) ||
                        sub.toLowerCase().contains(kw) ||
                        amt.toLowerCase().contains(kw);
                  }).toList();

            final selectedInBook = allRecords
                .where((r) => _selectedIds.contains(r.recordId))
                .toList();

            final bodyColumn = Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const Key('batch-search-input'),
                          controller: _searchController,
                          decoration: InputDecoration(
                            hintText: '搜索分类、备注、账户或金额',
                            prefixIcon: const Icon(Icons.search, size: 20),
                            prefixIconConstraints: const BoxConstraints(
                              minWidth: 38,
                              minHeight: 0,
                            ),
                            isDense: !isDesktop,
                            contentPadding: isDesktop
                                ? const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 12,
                                  )
                                : const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 10,
                                  ),
                            suffixIcon: _keyword.isEmpty
                                ? null
                                : IconButton(
                                    onPressed: () {
                                      _searchController.clear();
                                      setState(() => _keyword = '');
                                    },
                                    icon: const Icon(Icons.clear, size: 18),
                                  ),
                          ),
                          onChanged: (v) => setState(() => _keyword = v),
                        ),
                      ),
                      const SizedBox(width: 8),
                      TallySoftButton(
                        key: const Key('batch-select-all'),
                        compact: true,
                        onPressed: _busy || visibleRecords.isEmpty
                            ? null
                            : () => setState(() {
                                final editableIds = <String>{
                                  for (final r in visibleRecords)
                                    if (_isRecordEditable(r, planLocks))
                                      r.recordId,
                                };
                                if (editableIds.isNotEmpty) {
                                  for (final r in visibleRecords) {
                                    if (editableIds.contains(r.recordId)) {
                                      _selectedIds.add(r.recordId);
                                    } else {
                                      _selectedIds.remove(r.recordId);
                                    }
                                  }
                                } else {
                                  for (final r in visibleRecords) {
                                    if (_planDeleteLockReason(r, planLocks) ==
                                        null) {
                                      _selectedIds.add(r.recordId);
                                    } else {
                                      _selectedIds.remove(r.recordId);
                                    }
                                  }
                                }
                              }),
                        child: const Text('全选'),
                      ),
                      const SizedBox(width: 6),
                      TallySoftButton(
                        key: const Key('batch-invert-select'),
                        compact: true,
                        onPressed: _busy || visibleRecords.isEmpty
                            ? null
                            : () => setState(() {
                                for (final r in visibleRecords) {
                                  if (!_selectedIds.remove(r.recordId)) {
                                    _selectedIds.add(r.recordId);
                                  }
                                }
                              }),
                        child: const Text('反选'),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: visibleRecords.isEmpty
                      ? const Center(
                          child: SingleChildScrollView(
                            child: TallyEmptyState(
                              icon: Icons.receipt_long_outlined,
                              title: '当前条件下暂无可操作的账单',
                              subtitle: '切换账本或调整搜索关键词后再试',
                            ),
                          ),
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          itemCount: visibleRecords.length,
                          itemBuilder: (context, index) {
                            final r = visibleRecords[index];
                            final (title, subtitle, amount) = _describeRecord(
                              r,
                              cats,
                              assets,
                            );
                            final checked = _selectedIds.contains(r.recordId);
                            final batchScheme = Theme.of(context).colorScheme;
                            return Card(
                              margin: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 3,
                              ),
                              elevation: 0,
                              surfaceTintColor: Colors.transparent,
                              clipBehavior: Clip.antiAlias,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                              ),
                              color:
                                  Theme.of(context).brightness ==
                                      Brightness.dark
                                  ? batchScheme.surfaceContainerLow
                                  : Color.lerp(
                                      batchScheme.surfaceContainerLow,
                                      batchScheme.surfaceContainer,
                                      0.55,
                                    )!,
                              child: CheckboxListTile(
                                key: Key('batch-item-${r.recordId}'),
                                controlAffinity:
                                    ListTileControlAffinity.leading,
                                value: checked,
                                onChanged: _busy
                                    ? null
                                    : (val) => setState(() {
                                        if (val == true) {
                                          _selectedIds.add(r.recordId);
                                        } else {
                                          _selectedIds.remove(r.recordId);
                                        }
                                      }),
                                title: Row(
                                  children: [
                                    Expanded(child: Text(title)),
                                    Text(
                                      amount,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                                subtitle: Text(
                                  subtitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            );
                          },
                        ),
                ),
                Material(
                  elevation: 0,
                  surfaceTintColor: Colors.transparent,
                  color: Theme.of(context).colorScheme.surfaceContainerLow,
                  child: SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '已选 ${selectedInBook.length} 笔',
                              key: const Key('batch-selected-count'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                          const SizedBox(width: 8),
                          TallySoftButton.icon(
                            key: const Key('batch-delete-btn'),
                            compact: true,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 8,
                            ),
                            onPressed: _busy || selectedInBook.isEmpty
                                ? null
                                : () => _confirmBatchDelete(
                                    selectedInBook,
                                    planLocks,
                                  ),
                            icon: const Icon(Icons.delete_outline, size: 18),
                            label: const FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text('批量删除', maxLines: 1, softWrap: false),
                            ),
                          ),
                          const SizedBox(width: 8),
                          TallySoftButton.icon(
                            key: const Key('batch-open-edit-btn'),
                            compact: true,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 8,
                            ),
                            onPressed: _busy || selectedInBook.isEmpty
                                ? null
                                : () => _openBatchEditSheet(
                                    currentBookId: effectiveBookId,
                                    books: books,
                                    assets: assets,
                                    tags: tags,
                                    selectedRecords: selectedInBook,
                                    planLocks: planLocks,
                                  ),
                            icon: const Icon(Icons.edit_note, size: 18),
                            label: const FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text('批量修改', maxLines: 1, softWrap: false),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            );

            if (isDesktop) {
              return Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 820),
                  child: bodyColumn,
                ),
              );
            }
            return bodyColumn;
          },
        );
      }),
    );
  }
}

class _BatchEditConfigSheet extends ConsumerStatefulWidget {
  const _BatchEditConfigSheet({
    required this.currentBookId,
    required this.books,
    required this.assets,
    required this.tags,
    required this.selectedRecords,
    this.depositDeductionRecordIds = const <String>{},
    this.isDialog = false,
  });

  final int currentBookId;
  final List<AccountBook> books;
  final List<Asset> assets;
  final List<Tag> tags;
  final List<LedgerRecord> selectedRecords;
  final Set<String> depositDeductionRecordIds;
  final bool isDialog;

  @override
  ConsumerState<_BatchEditConfigSheet> createState() =>
      _BatchEditConfigSheetState();
}

class _BatchEditConfigSheetState extends ConsumerState<_BatchEditConfigSheet> {
  bool _editCategory = false;
  int? _targetCategoryId;

  bool _editAsset = false;
  int _targetAssetId = noRef;

  bool _editBook = false;
  int? _targetBookId;

  bool _editDate = false;
  DateTime _shiftDate = DateTime.now();
  bool _pickingDate = false;

  final Set<String> _addTagIds = <String>{};
  final Set<String> _removeTagIds = <String>{};

  bool? _excludeBudget;
  bool? _excludeExIn;

  int? get _uniformCategoryDirection {
    int? common;
    for (final r in widget.selectedRecords) {
      final dir = requiredCategoryTypeForRecord(r.type);
      if (dir == null) return null;
      if (common == null) {
        common = dir;
      } else if (common != dir) {
        return null;
      }
    }
    return common;
  }

  bool get _hasDepositDeductionRecord => widget.selectedRecords.any(
    (r) => widget.depositDeductionRecordIds.contains(r.recordId),
  );

  bool get _canEditAsset =>
      !_hasDepositDeductionRecord &&
      widget.selectedRecords.every(
        (r) =>
            batchEditableAssetSlot(
              type: r.type,
              relations: RecordRelations.parse(r.relInfo),
              installment: r.installment,
              extra: RecordExtra.parse(r.extraInfo),
            ) !=
            BatchAssetSlot.unsupported,
      );

  @override
  Widget build(BuildContext context) {
    if (_pickingDate) {
      final picker = EmbeddedRecordDateTimePicker(
        title: '选择目标日期',
        selectionMode: TallyDateTimeSelectionMode.dateOnly,
        initialDateTime: _shiftDate,
        firstDate: DateTime(2000),
        lastDate: DateTime(2100),
        onBack: () => setState(() => _pickingDate = false),
        onConfirm: (res) => setState(() {
          _shiftDate = DateTime(
            res.dateTime.year,
            res.dateTime.month,
            res.dateTime.day,
          );
          _pickingDate = false;
        }),
      );
      return widget.isDialog
          ? picker
          : Padding(
              padding: EdgeInsets.only(
                bottom: MediaQuery.viewInsetsOf(context).bottom,
              ),
              child: picker,
            );
    }

    final effectiveBookForCats = _editBook && _targetBookId != null
        ? _targetBookId!
        : widget.currentBookId;
    final cats =
        ref.watch(allCategoriesProvider(effectiveBookForCats)).value ??
        const <RecordCategory>[];
    final catDir = _uniformCategoryDirection;
    final matchingCats = catDir == null
        ? const <RecordCategory>[]
        : cats.where((c) => c.type == catDir && !c.isHide).toList();
    final catById = {for (final c in cats) c.id: c};

    final validCatId = matchingCats.any((c) => c.id == _targetCategoryId)
        ? _targetCategoryId
        : matchingCats.firstOrNull?.id;

    final links = ref.watch(assetBooksProvider).value ?? const <AssetBook>[];
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    final fundingAssets = widget.assets
        .where(
          (a) =>
              a.type != AssetType.debt &&
              a.status == AssetStatus.active &&
              (boundBooks[a.id] == null ||
                  boundBooks[a.id]!.contains(effectiveBookForCats)),
        )
        .toList();
    final leafTags = widget.tags
        .where((t) => t.parent != 1)
        .toList(growable: false);
    final validAssetIds = <int>{noRef, for (final a in fundingAssets) a.id};
    final effectiveAssetId = validAssetIds.contains(_targetAssetId)
        ? _targetAssetId
        : noRef;

    final otherBooks = widget.books
        .where((b) => b.id != widget.currentBookId)
        .toList();
    final effectiveTargetBookId = otherBooks.any((b) => b.id == _targetBookId)
        ? _targetBookId
        : otherBooks.firstOrNull?.id;

    void submitPatch() {
      final patch = BatchEditPatch(
        targetCategoryId: _editCategory && catDir != null ? validCatId : null,
        targetAssetId: _editAsset && _canEditAsset ? effectiveAssetId : null,
        targetBookId: _editBook ? effectiveTargetBookId : null,
        shiftToDate: _editDate ? _shiftDate : null,
        addTagIds: _addTagIds,
        removeTagIds: _removeTagIds,
        excludeBudget: _excludeBudget,
        excludeExIn: _excludeExIn,
      );
      if (!patch.hasChanges) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('请至少选择一项要修改的内容')));
        return;
      }
      Navigator.pop(context, patch);
    }

    final actionRow = Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        const SizedBox(width: 8),
        FilledButton(
          key: const Key('batch-apply-edit-btn'),
          onPressed: submitPatch,
          child: const Text('确认修改'),
        ),
      ],
    );

    final optionsChildren = <Widget>[
      // 1. Category
      SwitchListTile(
        key: const Key('batch-toggle-category'),
        contentPadding: EdgeInsets.zero,
        title: const Text('统一修改分类'),
        subtitle: catDir == null
            ? const Text('所选账单包含转账/借贷或收支方向不一致，不可统一改分类')
            : null,
        value: _editCategory && catDir != null,
        onChanged: catDir == null || matchingCats.isEmpty
            ? null
            : (v) => setState(() {
                _editCategory = v;
                _targetCategoryId ??= matchingCats.first.id;
              }),
      ),
      if (_editCategory && catDir != null && matchingCats.isNotEmpty) ...[
        const SizedBox(height: 8),
        TallySelectField<int>(
          key: const Key('batch-target-category'),
          label: '目标分类',
          value: validCatId,
          options: [
            for (final c in matchingCats)
              TallySelectOption<int>(
                value: c.id,
                label: c.parentCatId != -1 && catById[c.parentCatId] != null
                    ? '${catById[c.parentCatId]!.name} · ${c.name}'
                    : c.name,
              ),
          ],
          onChanged: (v) => setState(() => _targetCategoryId = v),
        ),
        const SizedBox(height: 6),
      ],

      // 2. Asset
      SwitchListTile(
        key: const Key('batch-toggle-asset'),
        contentPadding: EdgeInsets.zero,
        title: const Text('统一修改账户'),
        subtitle: _canEditAsset
            ? null
            : Text(
                _hasDepositDeductionRecord
                    ? '所选账单包含押金扣损记录，不可关联资金账户'
                    : '所选账单包含转账或借贷记录，不可统一改账户',
              ),
        value: _editAsset && _canEditAsset,
        onChanged: !_canEditAsset
            ? null
            : (v) => setState(() => _editAsset = v),
      ),
      if (_editAsset && _canEditAsset) ...[
        const SizedBox(height: 8),
        TallySelectField<int>(
          key: const Key('batch-target-asset'),
          label: '目标资金账户',
          value: effectiveAssetId,
          options: [
            const TallySelectOption<int>(value: noRef, label: '无账户'),
            for (final a in fundingAssets)
              TallySelectOption<int>(value: a.id, label: a.name),
          ],
          onChanged: (v) => setState(() => _targetAssetId = v),
        ),
        const SizedBox(height: 6),
      ],

      // 3. Target Book
      if (otherBooks.isNotEmpty) ...[
        SwitchListTile(
          key: const Key('batch-toggle-book'),
          contentPadding: EdgeInsets.zero,
          title: const Text('移动到其他账本'),
          subtitle: const Text('自动同步子单并映射目标账本同名分类'),
          value: _editBook,
          onChanged: (v) => setState(() {
            _editBook = v;
            _targetBookId ??= otherBooks.first.id;
            _targetCategoryId = null;
          }),
        ),
        if (_editBook && effectiveTargetBookId != null) ...[
          const SizedBox(height: 8),
          TallySelectField<int>(
            key: const Key('batch-target-book'),
            label: '目标账本',
            value: effectiveTargetBookId,
            options: [
              for (final b in otherBooks)
                TallySelectOption<int>(value: b.id, label: b.name),
            ],
            onChanged: (v) => setState(() {
              _targetBookId = v;
              _targetCategoryId = null;
            }),
          ),
          const SizedBox(height: 6),
        ],
      ],

      // 4. Date Shift
      SwitchListTile(
        key: const Key('batch-toggle-date'),
        contentPadding: EdgeInsets.zero,
        title: const Text('统一修改日期'),
        subtitle: const Text('保留每笔账单原有的时分秒'),
        value: _editDate,
        onChanged: (v) => setState(() => _editDate = v),
      ),
      if (_editDate) ...[
        const SizedBox(height: 6),
        TallySoftButton.icon(
          key: const Key('batch-pick-date-btn'),
          onPressed: () => setState(() => _pickingDate = true),
          icon: const Icon(Icons.calendar_today_outlined),
          label: Text('目标日期：${formatDate(_shiftDate)}'),
        ),
      ],

      // 5. Tags
      if (leafTags.isNotEmpty) ...[
        const SizedBox(height: 12),
        TallyMultiSelectField<String>(
          key: const Key('batch-add-tags-picker'),
          label: '增加标签',
          placeholder: '不增加',
          values: _addTagIds,
          options: [
            for (final t in leafTags)
              TallySelectOption<String>(
                value: t.tagId,
                label: '#${t.name}',
                searchKeywords: t.name,
                optionKey: Key('batch-add-tag-${t.tagId}'),
              ),
          ],
          onChanged: (next) => setState(() {
            _addTagIds
              ..clear()
              ..addAll(next);
            _removeTagIds.removeAll(next);
          }),
        ),
        const SizedBox(height: 10),
        TallyMultiSelectField<String>(
          key: const Key('batch-remove-tags-picker'),
          label: '移除标签',
          placeholder: '不移除',
          values: _removeTagIds,
          options: [
            for (final t in leafTags)
              TallySelectOption<String>(
                value: t.tagId,
                label: '#${t.name}',
                searchKeywords: t.name,
                optionKey: Key('batch-rm-tag-${t.tagId}'),
              ),
          ],
          onChanged: (next) => setState(() {
            _removeTagIds
              ..clear()
              ..addAll(next);
            _addTagIds.removeAll(next);
          }),
        ),
      ],

      // 6. Exclude Budget / ExIn
      const SizedBox(height: 12),
      _TriStateBoolRow(
        rowKey: const Key('batch-exclude-budget-row'),
        label: '不计入预算',
        value: _excludeBudget,
        onChanged: (v) => setState(() => _excludeBudget = v),
      ),
      const SizedBox(height: 8),
      _TriStateBoolRow(
        rowKey: const Key('batch-exclude-exin-row'),
        label: '不计入收支',
        value: _excludeExIn,
        onChanged: (v) => setState(() => _excludeExIn = v),
      ),
    ];

    if (widget.isDialog) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 12, 10),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '批量修改 ${widget.selectedRecords.length} 笔账单',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                const CloseButton(),
              ],
            ),
          ),
          const SizedBox(height: 2),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: optionsChildren,
              ),
            ),
          ),
          const SizedBox(height: 2),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 14),
            child: actionRow,
          ),
        ],
      );
    }

    return Padding(
      padding: EdgeInsets.only(
        left: 16,
        right: 16,
        top: 16,
        bottom: MediaQuery.of(context).viewInsets.bottom + 16,
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '批量修改 ${widget.selectedRecords.length} 笔账单',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 12),
            ...optionsChildren,
            const SizedBox(height: 16),
            actionRow,
          ],
        ),
      ),
    );
  }
}

class _TriStateBoolRow extends StatelessWidget {
  const _TriStateBoolRow({
    required this.rowKey,
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final Key rowKey;
  final String label;
  final bool? value;
  final ValueChanged<bool?> onChanged;

  @override
  Widget build(BuildContext context) {
    final code = value == null ? -1 : (value! ? 1 : 0);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    return Row(
      key: rowKey,
      children: [
        Expanded(child: Text(label)),
        const SizedBox(width: 8),
        SegmentedButton<int>(
          showSelectedIcon: false,
          style: isDesktop
              ? null
              : const ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: WidgetStatePropertyAll(
                    EdgeInsets.symmetric(horizontal: 10),
                  ),
                ),
          segments: const [
            ButtonSegment(
              value: -1,
              label: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text('不改', maxLines: 1, softWrap: false),
              ),
            ),
            ButtonSegment(
              value: 1,
              label: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text('开启', maxLines: 1, softWrap: false),
              ),
            ),
            ButtonSegment(
              value: 0,
              label: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text('关闭', maxLines: 1, softWrap: false),
              ),
            ),
          ],
          selected: {code},
          onSelectionChanged: (sel) {
            final chosen = sel.first;
            onChanged(chosen == -1 ? null : (chosen == 1));
          },
        ),
      ],
    );
  }
}
