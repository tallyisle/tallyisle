import 'dart:async' show unawaited;
import 'dart:convert' show jsonDecode;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../domain/ledger/record_extra.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart'
    show RateTable, normalizeCurrency;
import '../../domain/rules/currency_rates.dart';
import '../../domain/rules/receipt_diy_rules.dart'
    show DiyToolbarConfig, RecordDatePickerStyle, RecordTimePickerStyle;
import '../attachments/attachment_providers.dart'
    show billAttachmentServiceProvider;
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../receipt/receipt_diy_providers.dart' show diyToolbarConfigProvider;
import '../records/record_detail_page.dart';
import 'debt_editor_page.dart';
import 'debt_providers.dart';

const _uuid = Uuid();

enum _DetailMenuAction { edit, recalibrate, settle, reopen, delete }

bool _isDeductionSettledDepositPrincipalRow(
  DebtDetailView view,
  LedgerRecord rec,
) {
  if (rec.type == RecordType.debtInterest ||
      view.convertedRecordIds.contains(rec.recordId)) {
    return false;
  }
  final info = view.metrics.loanInfo;
  final lockedStatus =
      view.debt.status == AssetStatus.settled ||
      (view.debt.status == AssetStatus.hidden && info.manualSettled);
  if (!lockedStatus) return false;
  return info.isDeposit && info.hasAnyDeduction;
}

bool _categoryDefaultsExcludeBudget(
  RecordCategory? cat, {
  RecordCategory? parent,
}) {
  bool? parseNib(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map || !decoded.containsKey('nib')) return null;
      final v = decoded['nib'];
      if (v is bool) return v;
      if (v is int) return v != 0;
      if (v is String) {
        final s = v.trim().toLowerCase();
        if (s == '1' || s == 'true') return true;
        if (s == '0' || s == 'false') return false;
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  return parseNib(cat?.extraInfo) ?? parseNib(parent?.extraInfo) ?? false;
}

/// Detail page for one lending/borrowing project (`docs/modules/debt.md` R1..R5).
class DebtDetailPage extends ConsumerStatefulWidget {
  const DebtDetailPage({super.key, required this.debtId});

  final int debtId;

  @override
  ConsumerState<DebtDetailPage> createState() => _DebtDetailPageState();
}

class _DebtDetailPageState extends ConsumerState<DebtDetailPage> {
  final _ids = CommandIds();
  bool _groupByType = false;

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _onMenuAction(
    _DetailMenuAction action,
    DebtDetailView view,
  ) async {
    final debt = view.debt;
    final loanInfo = view.metrics.loanInfo;
    final isDeposit = debt.subType == AssetType.debtLend && loanInfo.isDeposit;
    try {
      final service = await ref.read(debtServiceProvider.future);
      switch (action) {
        case _DetailMenuAction.edit:
          if (!mounted) return;
          await pushDesktopModalOrMaterialRoute<bool>(
            context,
            child: DebtEditorPage(debtId: debt.id),
          );
        case _DetailMenuAction.recalibrate:
          await service.recalibrateDebt(
            commandId: _ids.forPayload(['recal', debt.id, _uuid.v4()]),
            debtId: debt.id,
          );
          await syncDesktopWidgetsBestEffort(ref);
          _toast('余额校准完成');
        case _DetailMenuAction.settle:
          if (!mounted) return;
          if (isDeposit && view.metrics.remainingPrincipalMinor > BigInt.zero) {
            final choice = await _showDepositManualSettleGuard(view);
            if (!mounted || choice == null) return;
            if (choice == 'convert') {
              await _showDepositConvertExpenseSheet(view);
              return;
            }
            if (choice != 'force_settle') return;
          } else {
            final ok = await confirm(
              context,
              title: '手动结清“${debt.name}”？',
              message: isDeposit
                  ? '标记结清后待退押金将归零，后续自动校准不会意外重开。'
                  : '标记结清后剩余本金将归零，后续自动校准不会意外重开。',
              ok: '确认结清',
            );
            if (!ok || !mounted) return;
          }
          await service.settleDebt(
            commandId: _ids.forPayload(['settle', debt.id, _uuid.v4()]),
            debtId: debt.id,
          );
          await syncDesktopWidgetsBestEffort(ref);
          _toast('已标记为已结清');
        case _DetailMenuAction.reopen:
          if (!mounted) return;
          final willWithdrawConverted =
              isDeposit &&
              (loanInfo.deductionRecordId != null ||
                  (!loanInfo.manualSettled &&
                      loanInfo.expenseEntries.isNotEmpty));
          final ok = await confirm(
            context,
            title: '重新开启“${debt.name}”？',
            message: willWithdrawConverted
                ? '重新开启将一并撤回关联的转支出/扣损账单，并恢复待退押金余额。'
                : (isDeposit ? '将根据历史流水重新计算当前待退押金。' : '将根据历史本金流水重新计算当前未结清本金。'),
            ok: '重新开启',
          );
          if (!ok || !mounted) return;
          await service.reopenDebt(
            commandId: _ids.forPayload(['reopen', debt.id, _uuid.v4()]),
            debtId: debt.id,
          );
          await syncDesktopWidgetsBestEffort(ref);
          _toast(isDeposit ? '已恢复押金状态' : '已恢复借贷状态');
        case _DetailMenuAction.delete:
          if (!mounted) return;
          final ok = await confirm(
            context,
            title: isDeposit ? '删除押金“${debt.name}”？' : '删除借贷“${debt.name}”？',
            message: isDeposit
                ? '将一并删除关联流水与已转支出账单，并回滚资金账户余额。'
                : '将一并删除关联流水并回滚资金账户余额。',
            ok: '删除',
          );
          if (!ok || !mounted) return;
          await service.deleteDebt(
            commandId: _ids.forPayload(['delete-debt', debt.id]),
            debtId: debt.id,
          );
          await syncDesktopWidgetsBestEffort(ref);
          if (mounted) {
            final route = ModalRoute.of(context);
            if (route != null && route.settings is! Page) {
              await Navigator.of(context).maybePop(true);
            } else if (GoRouter.maybeOf(context)?.canPop() ?? false) {
              context.pop(true);
            } else {
              await Navigator.of(context).maybePop(true);
            }
          }
      }
    } catch (e) {
      _toast(safeMessage(e));
    }
  }

  Future<List<Asset>> _loadFundingAccounts() async {
    final ledgerQ = await ref.read(queriesProvider.future);
    final active = await ledgerQ.getAssets(includeArchived: false);
    return [
      for (final a in active)
        if (a.type != AssetType.debt) a,
    ];
  }

  Future<void> _showRepayDialog(
    DebtDetailView view, {
    bool pureInterestOnly = false,
  }) async {
    final ledgerQ = await ref.read(queriesProvider.future);
    final currentBookId = await ledgerQ.getCurrentBookId();
    final books = await ledgerQ.getBooks();
    final fundingAccounts = await _loadFundingAccounts();
    if (!mounted) return;

    await showTallyAdaptiveSheetOrDialog<void>(
      context: context,
      builder: (_) => _RepayDialog(
        view: view,
        pureInterestOnly: pureInterestOnly,
        currentBookId: currentBookId,
        books: books,
        fundingAccounts: fundingAccounts,
        ids: _ids,
      ),
    );
  }

  Future<void> _showDepositSettleSheet(DebtDetailView view) async {
    final ledgerQ = await ref.read(queriesProvider.future);
    final currentBookId = await ledgerQ.getCurrentBookId();
    final books = await ledgerQ.getBooks();
    final fundingAccounts = await _loadFundingAccounts();
    var initialBookId = view.boundBookIds.contains(currentBookId)
        ? currentBookId
        : (view.boundBookIds.isNotEmpty
              ? view.boundBookIds.first
              : currentBookId);
    if (books.isNotEmpty && !books.any((b) => b.id == initialBookId)) {
      initialBookId = books.first.id;
    }
    final initialCategories = await ledgerQ.getCategories(initialBookId);
    if (!mounted) return;

    await showTallyAdaptiveSheetOrDialog<void>(
      context: context,
      builder: (_) => _DepositSettleSheet(
        view: view,
        initialBookId: initialBookId,
        books: books,
        fundingAccounts: fundingAccounts,
        initialCategories: initialCategories,
        ids: _ids,
      ),
    );
  }

  Future<String?> _showDepositManualSettleGuard(DebtDetailView view) {
    return showTallyAdaptiveSheetOrDialog<String>(
      context: context,
      maxDialogWidth: 420,
      builder: (ctx) => Consumer(
        builder: (ctx, modalRef, _) {
          final hideDebt = watchIsAssetAmountHidden(modalRef, view.debt.id);
          final remText = hideDebt
              ? '***'
              : formatMinor(view.metrics.remainingPrincipalMinor);
          final theme = Theme.of(ctx);
          final cs = theme.colorScheme;
          return TallyModalScaffold(
            title: '手动结清“${view.debt.name}”？',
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
  }

  Future<void> _showDepositConvertExpenseSheet(DebtDetailView view) async {
    final ledgerQ = await ref.read(queriesProvider.future);
    final catalogQ = await ref.read(catalogQueriesProvider.future);
    final currentBookId = await ledgerQ.getCurrentBookId();
    final books = await ledgerQ.getBooks();
    var initialBookId = view.boundBookIds.contains(currentBookId)
        ? currentBookId
        : (view.boundBookIds.isNotEmpty
              ? view.boundBookIds.first
              : currentBookId);
    if (books.isNotEmpty && !books.any((b) => b.id == initialBookId)) {
      initialBookId = books.first.id;
    }
    final initialCategories = await ledgerQ.getCategories(initialBookId);
    final initialTags = await catalogQ.getActiveTags();
    if (!mounted) return;

    await showTallyAdaptiveSheetOrDialog<void>(
      context: context,
      builder: (_) => _DepositConvertExpenseSheet(
        view: view,
        initialBookId: initialBookId,
        books: books,
        initialCategories: initialCategories,
        initialTags: initialTags,
        ids: _ids,
      ),
    );
  }

  Future<void> _openDeductionRecord(String recordId) async {
    final router = GoRouter.maybeOf(context);
    if (router != null) {
      await context.push('/record/$recordId');
      return;
    }
    await pushDesktopModalOrMaterialRoute<void>(
      context,
      child: RecordDetailPage(recordId: recordId),
    );
  }

  Future<void> _showAddPrincipalDialog(DebtDetailView view) async {
    final ledgerQ = await ref.read(queriesProvider.future);
    final currentBookId = await ledgerQ.getCurrentBookId();
    final books = await ledgerQ.getBooks();
    final fundingAccounts = await _loadFundingAccounts();
    if (!mounted) return;

    await showTallyAdaptiveSheetOrDialog<void>(
      context: context,
      builder: (_) => _AddPrincipalDialog(
        view: view,
        currentBookId: currentBookId,
        books: books,
        fundingAccounts: fundingAccounts,
        ids: _ids,
      ),
    );
  }

  Future<void> _showEditRecordDialog(
    DebtDetailView view,
    LedgerRecord rec,
  ) async {
    final fundingAccounts = await _loadFundingAccounts();
    if (!mounted) return;
    final isDeposit =
        view.debt.subType == AssetType.debtLend &&
        view.metrics.loanInfo.isDeposit;

    await showTallyAdaptiveSheetOrDialog<void>(
      context: context,
      builder: (_) => _EditRecordDialog(
        view: view,
        rec: rec,
        initialFundingId: _fundingIdOfRecord(rec, view.debt.id),
        recordLabel: _recordTypeLabel(rec, isDeposit: isDeposit),
        fundingAccounts: fundingAccounts,
        ids: _ids,
      ),
    );
  }

  Future<void> _deleteSingleRecord(
    DebtDetailView view,
    LedgerRecord rec,
  ) async {
    if (_isDeductionSettledDepositPrincipalRow(view, rec)) return;
    if (view.convertedRecordIds.contains(rec.recordId)) {
      final loanInfo = view.metrics.loanInfo;
      final keepsManualSettle =
          loanInfo.manualSettled &&
          (rec.recordId == loanInfo.deductionRecordId ||
              loanInfo.deductionRecordId == null);
      final ok = await confirm(
        context,
        title: '删除此笔转为支出账单？',
        message: keepsManualSettle
            ? '删除后将撤回该笔支出账单（当前押金仍保持手动结清状态）。'
            : '删除后将撤回该笔支出账单并恢复待退押金余额。',
        ok: '删除',
      );
      if (!ok || !mounted) return;
      try {
        final ledgerSvc = await ref.read(ledgerServiceProvider.future);
        await ledgerSvc.deleteRecord(
          commandId: _ids.forPayload(['del-conv-rec', rec.recordId]),
          recordId: rec.recordId,
        );
        await syncDesktopWidgetsBestEffort(ref);
      } catch (e) {
        _toast(safeMessage(e));
      }
      return;
    }
    final isDeposit =
        view.debt.subType == AssetType.debtLend &&
        view.metrics.loanInfo.isDeposit;
    final ok = await confirm(
      context,
      title: '删除此笔${_recordTypeLabel(rec, isDeposit: isDeposit)}？',
      message: isDeposit ? '删除后将自动回滚关联资金账户并更新待退押金。' : '删除后将自动回滚关联资金账户并更新借贷本金。',
      ok: '删除',
    );
    if (!ok || !mounted) return;
    try {
      final service = await ref.read(debtServiceProvider.future);
      await service.deleteDebtRecord(
        commandId: _ids.forPayload(['del-rec', rec.recordId]),
        recordId: rec.recordId,
      );
      await syncDesktopWidgetsBestEffort(ref);
    } catch (e) {
      _toast(safeMessage(e));
    }
  }

  int _fundingIdOfRecord(LedgerRecord rec, int debtId) {
    if (rec.type == RecordType.borrowIn ||
        rec.type == RecordType.collect ||
        (rec.type == RecordType.debtInterest &&
            rec.subType == RecordDirection.income)) {
      return rec.toAssetId == debtId ? noRef : rec.toAssetId;
    }
    return rec.fromAssetId == debtId ? noRef : rec.fromAssetId;
  }

  String _recordTypeLabel(LedgerRecord rec, {bool isDeposit = false}) =>
      switch (rec.type) {
        RecordType.borrowIn => '借入',
        RecordType.lendOut => isDeposit ? '交押金' : '借出',
        RecordType.repay => '还款',
        RecordType.collect => isDeposit ? '退押金' : '收款',
        RecordType.debtInterest =>
          rec.subType == RecordDirection.expense ? '利息支出' : '利息收入',
        _ => RecordType.names[rec.type] ?? '流水',
      };

  Widget _buildSummaryPill({
    Key? key,
    required ThemeData theme,
    required String label,
    required Color backgroundColor,
    required Color foregroundColor,
  }) {
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: foregroundColor,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);
    final viewAsync = ref.watch(debtDetailViewProvider(widget.debtId));
    ref.watch(debtFundingAccountsProvider);
    ref.watch(booksProvider);
    final hideDebt = watchIsAssetAmountHidden(ref, widget.debtId);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        key: const Key('debt_detail_page'),
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: Text(viewAsync.value?.debt.name ?? '借贷详情'),
          actions: buildModalAppBarActions(
            context,
            isModal: isPopupModal,
            actions: [
              if (viewAsync.value != null)
                PopupMenuButton<_DetailMenuAction>(
                  key: const Key('debt_detail_menu'),
                  onSelected: (a) => _onMenuAction(a, viewAsync.value!),
                  itemBuilder: (_) {
                    final v = viewAsync.value!;
                    final settled = v.debt.status == AssetStatus.settled;
                    final isDep =
                        v.debt.subType == AssetType.debtLend &&
                        v.metrics.loanInfo.isDeposit;
                    return [
                      const PopupMenuItem(
                        key: Key('debt_menu_edit'),
                        value: _DetailMenuAction.edit,
                        child: Text('编辑信息'),
                      ),
                      const PopupMenuItem(
                        key: Key('debt_menu_recalibrate'),
                        value: _DetailMenuAction.recalibrate,
                        child: Text('自动校准余额'),
                      ),
                      if (!settled)
                        const PopupMenuItem(
                          key: Key('debt_menu_settle'),
                          value: _DetailMenuAction.settle,
                          child: Text('手动结清'),
                        )
                      else
                        const PopupMenuItem(
                          key: Key('debt_menu_reopen'),
                          value: _DetailMenuAction.reopen,
                          child: Text('重新开启'),
                        ),
                      PopupMenuItem(
                        key: const Key('debt_menu_delete'),
                        value: _DetailMenuAction.delete,
                        child: Text(isDep ? '删除押金' : '删除借贷'),
                      ),
                    ];
                  },
                ),
            ],
          ),
        ),
        body: asyncBody(viewAsync, (view) {
          if (view == null) {
            return const Center(child: Text('借贷项目不存在或已删除'));
          }
          final debt = view.debt;
          final m = view.metrics;
          final isBorrow = debt.subType == AssetType.debtBorrow;
          final isDeposit = !isBorrow && m.loanInfo.isDeposit;
          final settled = debt.status == AssetStatus.settled;
          final permille = hideDebt ? 0 : m.progressPermille;
          final convertedExpenseMinor = m.convertedExpenseMinor;
          final hasConvertedExpense =
              isDeposit && convertedExpenseMinor > BigInt.zero;
          final survivingConvertedIds = view.convertedRecordIds.toList();
          final singleDeductionRecordId = survivingConvertedIds.length == 1
              ? survivingConvertedIds.first
              : (survivingConvertedIds.isEmpty &&
                        m.loanInfo.allDeductionRecordIds.length == 1
                    ? m.loanInfo.allDeductionRecordIds.first
                    : null);

          final list = ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Card(
                key: const Key('debt_detail_summary_card'),
                elevation: 0,
                surfaceTintColor: Colors.transparent,
                clipBehavior: Clip.antiAlias,
                color: _tonalCardColor(Theme.of(context)),
                shape: _tonalCardShape,
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          _buildSummaryPill(
                            theme: theme,
                            label: isDeposit
                                ? '押金（应收）'
                                : (isBorrow ? '借入（应付）' : '借出（应收）'),
                            backgroundColor: colorScheme.primaryContainer,
                            foregroundColor: colorScheme.onPrimaryContainer,
                          ),
                          _buildSummaryPill(
                            key: const Key('debt_status_chip'),
                            theme: theme,
                            label: settled ? '已结清' : '进行中',
                            backgroundColor: settled
                                ? colorScheme.tertiaryContainer
                                : colorScheme.secondaryContainer,
                            foregroundColor: settled
                                ? colorScheme.onTertiaryContainer
                                : colorScheme.onSecondaryContainer,
                          ),
                          if (debt.currency != null)
                            _buildSummaryPill(
                              theme: theme,
                              label: debt.currency!,
                              backgroundColor:
                                  colorScheme.surfaceContainerHighest,
                              foregroundColor: colorScheme.onSurfaceVariant,
                            ),
                          if (!m.countedInNetWorth)
                            _buildSummaryPill(
                              theme: theme,
                              label: '不计入资产/负债',
                              backgroundColor:
                                  colorScheme.surfaceContainerHighest,
                              foregroundColor: colorScheme.onSurfaceVariant,
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Text(
                        isDeposit ? '待退押金' : (isBorrow ? '剩余待还本金' : '剩余应收本金'),
                        style: theme.textTheme.labelMedium,
                      ),
                      const SizedBox(height: 4),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          hideDebt
                              ? '***'
                              : formatMinor(m.remainingPrincipalMinor),
                          key: const Key('debt_remaining_principal'),
                          maxLines: 1,
                          softWrap: false,
                          style: theme.textTheme.headlineMedium,
                        ),
                      ),
                      const SizedBox(height: 16),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            isDeposit ? '退回进度' : (isBorrow ? '还款进度' : '收回进度'),
                            style: theme.textTheme.bodySmall,
                          ),
                          Text(
                            hideDebt ? '***' : m.progressLabel,
                            key: const Key('debt_progress_label'),
                            style: theme.textTheme.labelLarge,
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: SizedBox(
                          key: const Key('debt_progress_bar'),
                          height: 8,
                          child: Row(
                            children: [
                              if (permille > 0)
                                Expanded(
                                  flex: permille,
                                  child: ColoredBox(
                                    color: theme.colorScheme.primary,
                                  ),
                                ),
                              if (permille < 1000)
                                Expanded(
                                  flex: 1000 - permille,
                                  child: ColoredBox(
                                    color: theme
                                        .colorScheme
                                        .surfaceContainerHighest,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Row(
                        children: [
                          Expanded(
                            child: _MetricColumn(
                              label: isDeposit ? '累计交纳' : '总本金',
                              value: hideDebt
                                  ? '***'
                                  : formatMinor(m.totalPrincipalMinor),
                              valueKey: const Key('debt_total_principal'),
                            ),
                          ),
                          Expanded(
                            child: _MetricColumn(
                              label: isDeposit
                                  ? '已退金额'
                                  : (isBorrow ? '已还本金' : '已收本金'),
                              value: hideDebt
                                  ? '***'
                                  : formatMinor(m.repaidPrincipalMinor),
                              valueKey: const Key('debt_repaid_principal'),
                            ),
                          ),
                          if (isDeposit)
                            Expanded(
                              child: _MetricColumn(
                                label: '已转支出',
                                value: hideDebt
                                    ? '***'
                                    : formatMinor(convertedExpenseMinor),
                                valueKey: const Key('deposit_deduction_amount'),
                              ),
                            )
                          else if (m.totalInterestMinor > BigInt.zero ||
                              !isDeposit)
                            Expanded(
                              child: _MetricColumn(
                                label: '累计利息',
                                value: hideDebt
                                    ? '***'
                                    : formatMinor(m.totalInterestMinor),
                                valueKey: const Key('debt_total_interest'),
                              ),
                            ),
                        ],
                      ),
                      if (hasConvertedExpense &&
                          singleDeductionRecordId != null &&
                          singleDeductionRecordId.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        Material(
                          color: tallyNestedSurfaceColor(colorScheme),
                          borderRadius: BorderRadius.circular(
                            kTallyNestedRadius,
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            key: const Key('deposit_deduction_record_link'),
                            onTap: () =>
                                _openDeductionRecord(singleDeductionRecordId),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.receipt_long_outlined,
                                    size: 18,
                                    color: colorScheme.primary,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      hideDebt
                                          ? '已生成转支出账单'
                                          : '已转支出 ${formatMinor(convertedExpenseMinor)}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: colorScheme.onSurface,
                                            fontWeight: FontWeight.w500,
                                          ),
                                    ),
                                  ),
                                  Text(
                                    '查看账单',
                                    style: theme.textTheme.labelMedium
                                        ?.copyWith(
                                          color: colorScheme.primary,
                                          fontWeight: FontWeight.w600,
                                        ),
                                  ),
                                  const SizedBox(width: 2),
                                  Icon(
                                    Icons.chevron_right_rounded,
                                    size: 18,
                                    color: colorScheme.primary,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ] else if (hasConvertedExpense &&
                          survivingConvertedIds.length > 1) ...[
                        const SizedBox(height: 12),
                        Container(
                          key: const Key('deposit_deduction_multi_summary'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: tallyNestedSurfaceColor(colorScheme),
                            borderRadius: BorderRadius.circular(
                              kTallyNestedRadius,
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.receipt_long_outlined,
                                size: 18,
                                color: colorScheme.primary,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  hideDebt
                                      ? '共 ${survivingConvertedIds.length} 笔转为支出，见下方关联流水'
                                      : '共 ${survivingConvertedIds.length} 笔转为支出（合计 ${formatMinor(convertedExpenseMinor)}），见下方关联流水',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: colorScheme.onSurface,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      if (m.loanInfo.startDate > 0 ||
                          m.loanInfo.endDate != noRef ||
                          (debt.remark != null && debt.remark!.isNotEmpty)) ...[
                        const SizedBox(height: 12),
                        if (m.loanInfo.startDate > 0)
                          Text(
                            '${isDeposit ? '交押金日期' : '借款日期'}：${_formatDebtTimestamp(m.loanInfo.startDate)}'
                            '${m.loanInfo.endDate != noRef && m.loanInfo.endDate > 0 ? ' · ${isDeposit ? '预计退回' : '到期日期'}：${formatDate(DateTime.fromMillisecondsSinceEpoch(m.loanInfo.endDate))}' : ''}',
                            style: theme.textTheme.bodySmall,
                          ),
                        if (debt.remark != null && debt.remark!.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(debt.remark!, style: theme.textTheme.bodySmall),
                        ],
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              if (isDeposit) ...[
                if (!settled) ...[
                  Row(
                    children: [
                      Expanded(
                        child: TallySoftButton.icon(
                          key: const Key('debt_action_repay'),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          icon: const Icon(
                            Icons.assignment_return_outlined,
                            size: 18,
                          ),
                          label: const FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text('退回押金', maxLines: 1, softWrap: false),
                          ),
                          onPressed: () => _showDepositSettleSheet(view),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TallySoftButton.icon(
                          key: const Key('deposit_action_convert_expense'),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          icon: const Icon(
                            Icons.receipt_long_outlined,
                            size: 18,
                          ),
                          label: const FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text('转为支出', maxLines: 1, softWrap: false),
                          ),
                          onPressed: () =>
                              _showDepositConvertExpenseSheet(view),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: TallySoftButton.icon(
                      key: const Key('debt_action_add_principal'),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      icon: const Icon(Icons.add_circle_outline, size: 18),
                      label: const FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('追加押金', maxLines: 1, softWrap: false),
                      ),
                      onPressed: () => _showAddPrincipalDialog(view),
                    ),
                  ),
                ],
              ] else if (!settled) ...[
                SizedBox(
                  width: double.infinity,
                  child: TallySoftButton.icon(
                    key: const Key('debt_action_repay'),
                    icon: const Icon(Icons.payments_outlined, size: 18),
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        isBorrow ? '还款' : '收款',
                        maxLines: 1,
                        softWrap: false,
                      ),
                    ),
                    onPressed: () => _showRepayDialog(view),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TallySoftButton.icon(
                        key: const Key('debt_action_add_principal'),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        icon: const Icon(Icons.add_circle_outline, size: 18),
                        label: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            isBorrow ? '追加借入' : '追加借出',
                            maxLines: 1,
                            softWrap: false,
                          ),
                        ),
                        onPressed: () => _showAddPrincipalDialog(view),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TallySoftButton.icon(
                        key: const Key('debt_action_interest_only'),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        icon: const Icon(Icons.percent, size: 18),
                        label: const FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text('记纯利息', maxLines: 1, softWrap: false),
                        ),
                        onPressed: () =>
                            _showRepayDialog(view, pureInterestOnly: true),
                      ),
                    ),
                  ],
                ),
              ] else
                SizedBox(
                  width: double.infinity,
                  child: TallySoftButton.icon(
                    key: const Key('debt_action_interest_only'),
                    icon: const Icon(Icons.percent, size: 18),
                    label: const FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('记纯利息', maxLines: 1, softWrap: false),
                    ),
                    onPressed: () =>
                        _showRepayDialog(view, pureInterestOnly: true),
                  ),
                ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '关联流水 (${view.records.length})',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall,
                    ),
                  ),
                  TextButton.icon(
                    key: const Key('debt_group_mode_toggle'),
                    onPressed: () =>
                        setState(() => _groupByType = !_groupByType),
                    icon: const Icon(Icons.sort, size: 18),
                    label: Text(_groupByType ? '按类型分组' : '按时间排序'),
                  ),
                ],
              ),
              if (view.records.isEmpty)
                const TallyEmptyState(
                  icon: Icons.receipt_long_outlined,
                  title: '暂无关联流水',
                  padding: EdgeInsets.symmetric(horizontal: 24, vertical: 32),
                )
              else if (!_groupByType)
                for (final r in view.records) _buildRecordTile(view, r)
              else
                ..._buildGroupedByType(view),
              const SizedBox(height: 64),
            ],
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
    );
  }

  List<Widget> _buildGroupedByType(DebtDetailView view) {
    final isDeposit =
        view.debt.subType == AssetType.debtLend &&
        view.metrics.loanInfo.isDeposit;
    final buckets = <String, List<LedgerRecord>>{};
    for (final r in view.records) {
      final label = view.convertedRecordIds.contains(r.recordId)
          ? '转为支出'
          : _recordTypeLabel(r, isDeposit: isDeposit);
      buckets.putIfAbsent(label, () => []).add(r);
    }
    final widgets = <Widget>[];
    for (final entry in buckets.entries) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(top: 12, bottom: 4),
          child: Text(
            '${entry.key} (${entry.value.length})',
            style: Theme.of(context).textTheme.labelLarge,
          ),
        ),
      );
      for (final r in entry.value) {
        widgets.add(_buildRecordTile(view, r));
      }
    }
    return widgets;
  }

  Widget _buildRecordTile(DebtDetailView view, LedgerRecord rec) {
    final debtId = view.debt.id;
    final isDeposit =
        view.debt.subType == AssetType.debtLend &&
        view.metrics.loanInfo.isDeposit;
    final isConverted = view.convertedRecordIds.contains(rec.recordId);
    final fundingId = isConverted ? noRef : _fundingIdOfRecord(rec, debtId);
    final hideRecord =
        watchIsAssetAmountHidden(ref, debtId) ||
        (fundingId != noRef && watchIsAssetAmountHidden(ref, fundingId));
    final fundingName = isConverted
        ? '押金抵扣'
        : (fundingId == noRef
              ? '无关联账户'
              : (view.accountNames[fundingId] ?? '账户#$fundingId'));
    final bookName = view.bookNames[rec.accountBookId] ?? '账本';
    final dateStr = _formatDebtTimestamp(rec.recordTime);
    final currSnap = RecordExtra.parse(rec.extraInfo).currency;
    final debtCurr = normalizeCurrency(view.debt.currency) ?? baseCurrency;
    final BigInt displayMinor;
    if (isConverted) {
      final exactConverted = view.metrics.loanInfo.deductionAmountForRecord(
        rec.recordId,
      );
      displayMinor =
          exactConverted ??
          ((currSnap != null &&
                  currSnap.isValid &&
                  normalizeCurrency(currSnap.sourceCode) == debtCurr)
              ? currSnap.sourceGross
              : rec.moneyMinor);
    } else {
      displayMinor =
          (currSnap != null &&
              currSnap.isValid &&
              normalizeCurrency(currSnap.sourceCode) == debtCurr)
          ? currSnap.sourceGross
          : rec.moneyMinor;
    }
    final discountMinor = rec.discountMinor;
    final hasDiscount =
        rec.type == RecordType.repay &&
        discountMinor != null &&
        discountMinor > BigInt.zero;
    final actualFundingMinor =
        (currSnap != null && currSnap.isValid && currSnap.assetNet != null)
        ? currSnap.assetNet!
        : rec.moneyMinor;
    final fundingCurr =
        normalizeCurrency(currSnap?.assetCode) ??
        (fundingId == noRef
            ? debtCurr
            : (view.accountCurrencies[fundingId] ?? baseCurrency));
    final showCurrTag = fundingCurr != debtCurr;
    final isLockedDepositPrincipal = _isDeductionSettledDepositPrincipalRow(
      view,
      rec,
    );
    final metaText = [
      dateStr,
      fundingName,
      bookName,
      if (rec.remark.isNotEmpty) rec.remark,
    ].join(' · ');

    final catName = isConverted ? view.categoryNames[rec.recordCatId] : null;
    final tileTitle = isConverted
        ? (catName != null && catName.isNotEmpty ? '转为支出 · $catName' : '转为支出')
        : _recordTypeLabel(rec, isDeposit: isDeposit);

    return Card(
      key: Key('debt_record_${rec.recordId}'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _tonalCardColor(Theme.of(context)),
      shape: _tonalCardShape,
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: ListTile(
        onTap: () => isConverted
            ? _openDeductionRecord(rec.recordId)
            : _showEditRecordDialog(view, rec),
        title: Text(tileTitle),
        subtitle: hasDiscount
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(metaText),
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      hideRecord
                          ? '优惠 *** · 实扣 ***'
                          : (showCurrTag
                                ? '优惠 $fundingCurr ${formatMinor(discountMinor)} · 实扣 $fundingCurr ${formatMinor(actualFundingMinor)}'
                                : '优惠 ${formatMinor(discountMinor)} · 实扣 ${formatMinor(actualFundingMinor)}'),
                      key: Key('debt_record_discount_${rec.recordId}'),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ),
                ],
              )
            : Text(metaText),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 136),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  hideRecord ? '***' : formatMinor(displayMinor),
                  maxLines: 1,
                  softWrap: false,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
            ),
            if (!isLockedDepositPrincipal)
              IconButton(
                key: Key('delete_debt_record_${rec.recordId}'),
                tooltip: '删除流水',
                icon: const Icon(Icons.delete_outline, size: 20),
                onPressed: () => _deleteSingleRecord(view, rec),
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
    required this.value,
    required this.valueKey,
  });

  final String label;
  final String value;
  final Key valueKey;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: theme.textTheme.labelSmall),
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              key: valueKey,
              maxLines: 1,
              softWrap: false,
              style: theme.textTheme.titleMedium,
            ),
          ),
        ],
      ),
    );
  }
}

class _RepayDialog extends ConsumerStatefulWidget {
  const _RepayDialog({
    required this.view,
    required this.pureInterestOnly,
    required this.currentBookId,
    required this.books,
    required this.fundingAccounts,
    required this.ids,
  });

  final DebtDetailView view;
  final bool pureInterestOnly;
  final int currentBookId;
  final List<AccountBook> books;
  final List<Asset> fundingAccounts;
  final CommandIds ids;

  @override
  ConsumerState<_RepayDialog> createState() => _RepayDialogState();
}

class _RepayDialogState extends ConsumerState<_RepayDialog> {
  late final TextEditingController _principalCtrl;
  final _interestCtrl = TextEditingController();
  final _discountCtrl = TextEditingController();
  final _remarkCtrl = TextEditingController();
  late int _selectedBookId;
  int _selectedFundingId = noRef;
  bool _excludeBudget = false;
  late DateTime _operateDate;
  bool _pickingDate = false;
  bool _submitting = false;
  String? _dialogError;
  bool _userEditedPrincipal = false;
  RecordDatePickerStyle? _localDateStyle;
  RecordTimePickerStyle? _localTimeStyle;
  int _styleSeq = 0;

  @override
  void initState() {
    super.initState();
    final hideDebt = readIsAssetAmountHidden(ref, widget.view.debt.id);
    _principalCtrl = TextEditingController(
      text: widget.pureInterestOnly
          ? '0'
          : (hideDebt
                ? ''
                : formatMinor(widget.view.metrics.remainingPrincipalMinor)),
    );
    var bookId = widget.view.boundBookIds.contains(widget.currentBookId)
        ? widget.currentBookId
        : (widget.view.boundBookIds.isNotEmpty
              ? widget.view.boundBookIds.first
              : widget.currentBookId);
    if (widget.books.isNotEmpty && !widget.books.any((b) => b.id == bookId)) {
      bookId = widget.books.first.id;
    }
    _selectedBookId = bookId;
    final now = DateTime.now();
    _operateDate = DateTime(now.year, now.month, now.day, now.hour, now.minute);
  }

  @override
  void dispose() {
    _principalCtrl.dispose();
    _interestCtrl.dispose();
    _discountCtrl.dispose();
    _remarkCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final diyConfig = ref.exists(databaseProvider)
        ? (ref.watch(diyToolbarConfigProvider).value ??
              DiyToolbarConfig.defaults())
        : DiyToolbarConfig.defaults();
    final effectiveDateStyle = _localDateStyle ?? diyConfig.datePickerStyle;
    final effectiveTimeStyle = _localTimeStyle ?? diyConfig.timePickerStyle;

    if (_pickingDate) {
      return EmbeddedRecordDateTimePicker(
        title: '选择日期时间',
        initialDateTime: _operateDate,
        firstDate: DateTime(2000),
        lastDate: DateTime(2100, 12, 31),
        initialDateWheelStyle:
            effectiveDateStyle == RecordDatePickerStyle.wheel,
        initialTimeDialStyle: effectiveTimeStyle == RecordTimePickerStyle.dial,
        onStyleChanged: ({required dateWheelStyle, required timeDialStyle}) {
          final nextDate = dateWheelStyle
              ? RecordDatePickerStyle.wheel
              : RecordDatePickerStyle.calendar;
          final nextTime = timeDialStyle
              ? RecordTimePickerStyle.dial
              : RecordTimePickerStyle.wheel;
          _localDateStyle = nextDate;
          _localTimeStyle = nextTime;
          _persistDebtPickerStyles(
            ref: ref,
            ids: widget.ids,
            nextSeq: () => _styleSeq++,
            nextDate: nextDate,
            nextTime: nextTime,
          );
        },
        onBack: () => setState(() => _pickingDate = false),
        onConfirm: (res) => setState(() {
          _operateDate = DateTime(
            res.dateTime.year,
            res.dateTime.month,
            res.dateTime.day,
            res.dateTime.hour,
            res.dateTime.minute,
          );
          _localDateStyle = res.dateWheelStyle
              ? RecordDatePickerStyle.wheel
              : RecordDatePickerStyle.calendar;
          _localTimeStyle = res.timeDialStyle
              ? RecordTimePickerStyle.dial
              : RecordTimePickerStyle.wheel;
          _pickingDate = false;
        }),
      );
    }

    final debt = widget.view.debt;
    final hideDebt = watchIsAssetAmountHidden(ref, debt.id);
    if (hideDebt &&
        !widget.pureInterestOnly &&
        !_userEditedPrincipal &&
        _principalCtrl.text ==
            formatMinor(widget.view.metrics.remainingPrincipalMinor)) {
      _principalCtrl.clear();
    }
    final isBorrow = debt.subType == AssetType.debtBorrow;
    final debtCurr = normalizeCurrency(debt.currency) ?? baseCurrency;
    final showDiscount =
        isBorrow && !widget.pureInterestOnly && _selectedFundingId != noRef;
    final fundingCurr = _fundingCurrencyOf(
      assetId: _selectedFundingId,
      fundingAccounts: widget.fundingAccounts,
      accountCurrencies: widget.view.accountCurrencies,
      fallbackCurrency: debtCurr,
    );
    final rates = ref.watch(rateTableProvider).value;
    final discountPreview = showDiscount
        ? _buildRepayDiscountPreview(
            principalText: _principalCtrl.text,
            discountText: _discountCtrl.text,
            debtCurr: debtCurr,
            fundingCurr: fundingCurr,
            rates: rates,
          )
        : null;

    return TallyModalScaffold(
      title: widget.pureInterestOnly ? '记录纯利息' : (isBorrow ? '记录还款' : '记录收款'),
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!widget.pureInterestOnly) ...[
            TextField(
              key: const Key('repay_principal_input'),
              controller: _principalCtrl,
              enabled: !_submitting,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: debtAmountInputFormatters,
              onChanged: (_) => setState(() {
                _userEditedPrincipal = true;
              }),
              decoration: InputDecoration(
                labelText: isBorrow ? '归还本金 ($debtCurr)' : '收回本金 ($debtCurr)',
                helperText: '填 0 表示仅记录纯利息',
              ),
            ),
            const SizedBox(height: 12),
          ],
          TextField(
            key: Key(
              widget.pureInterestOnly
                  ? 'pure_interest_input'
                  : 'repay_interest_input',
            ),
            controller: _interestCtrl,
            enabled: !_submitting,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: debtAmountInputFormatters,
            decoration: InputDecoration(
              labelText: isBorrow
                  ? '利息支出 ($debtCurr${widget.pureInterestOnly ? '' : '，可选'})'
                  : '利息收入 ($debtCurr${widget.pureInterestOnly ? '' : '，可选'})',
            ),
          ),
          const SizedBox(height: 12),
          TallySelectField<int>(
            key: const Key('repay_funding_selector'),
            label: '资金账户',
            value: _selectedFundingId,
            enabled: !_submitting,
            options: [
              const TallySelectOption<int>(value: noRef, label: '不关联资金账户'),
              for (final a in widget.fundingAccounts)
                TallySelectOption<int>(value: a.id, label: a.name),
            ],
            onChanged: (v) => setState(() => _selectedFundingId = v),
          ),
          if (showDiscount) ...[
            const SizedBox(height: 12),
            TextField(
              key: const Key('debt-repay-discount'),
              controller: _discountCtrl,
              enabled: !_submitting,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: debtAmountInputFormatters,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: '还款优惠/立减（可选）',
                prefixText: fundingCurr == baseCurrency
                    ? '¥ '
                    : '$fundingCurr ',
              ),
            ),
            if (discountPreview != null) ...[
              const SizedBox(height: 6),
              Text(
                discountPreview.text,
                key: const Key('debt-repay-discount-preview'),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: discountPreview.isError
                      ? Theme.of(context).colorScheme.error
                      : Theme.of(context).colorScheme.primary,
                ),
              ),
            ],
          ],
          if (widget.books.length > 1) ...[
            const SizedBox(height: 12),
            TallySelectField<int>(
              key: const Key('repay_book_selector'),
              label: '记入账本',
              value: _selectedBookId,
              enabled: !_submitting,
              options: [
                for (final b in widget.books)
                  TallySelectOption<int>(value: b.id, label: b.name),
              ],
              onChanged: (v) => setState(() => _selectedBookId = v),
            ),
          ],
          if (isBorrow) ...[
            const SizedBox(height: 8),
            SwitchListTile(
              key: const Key('repay_interest_exclude_budget'),
              contentPadding: EdgeInsets.zero,
              title: const Text('利息不计入预算'),
              value: _excludeBudget,
              onChanged: _submitting
                  ? null
                  : (v) => setState(() => _excludeBudget = v),
            ),
          ],
          const SizedBox(height: 12),
          TallyDateFormField(
            key: const Key('repay_date_field'),
            label: '日期时间',
            valueText: formatDateTime(_operateDate),
            enabled: !_submitting,
            onTap: () {
              FocusScope.of(context).unfocus();
              setState(() => _pickingDate = true);
            },
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('repay_remark_input'),
            controller: _remarkCtrl,
            enabled: !_submitting,
            decoration: const InputDecoration(labelText: '备注（可选）'),
          ),
          if (_dialogError != null) ...[
            const SizedBox(height: 8),
            Text(
              _dialogError!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
      actions: [
        TallySoftButton(
          onPressed: _submitting ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_repay_button'),
          onPressed: _submitting
              ? null
              : () async {
                  setState(() {
                    _submitting = true;
                    _dialogError = null;
                  });
                  try {
                    final p = widget.pureInterestOnly
                        ? Money.zero(debtCurr)
                        : parseDebtAmount(
                            _principalCtrl.text,
                            currency: debtCurr,
                          );
                    final i = parseDebtAmount(
                      _interestCtrl.text,
                      currency: debtCurr,
                    );
                    final parsedDiscount = showDiscount
                        ? parseDebtAmount(
                            _discountCtrl.text,
                            currency: fundingCurr,
                          )
                        : null;
                    final effectiveDiscount =
                        parsedDiscount != null && !parsedDiscount.isZero
                        ? parsedDiscount
                        : null;
                    final service = await ref.read(debtServiceProvider.future);
                    await service.recordRepayment(
                      commandId: widget.ids.forPayload([
                        'repay-dialog',
                        debt.id,
                        p.toJson(),
                        i.toJson(),
                        effectiveDiscount?.toJson(),
                        _operateDate.millisecondsSinceEpoch,
                        _selectedBookId,
                        _selectedFundingId,
                        _excludeBudget,
                        _remarkCtrl.text,
                        _uuid.v4(),
                      ]),
                      debtId: debt.id,
                      principal: p,
                      interest: i,
                      discount: effectiveDiscount,
                      operateDate: _operateDate.millisecondsSinceEpoch,
                      bookId: _selectedBookId,
                      fundingAssetId: _selectedFundingId,
                      interestExcludeBudget: _excludeBudget,
                      remark: _remarkCtrl.text,
                    );
                    await syncDesktopWidgetsBestEffort(ref);
                    if (context.mounted) Navigator.pop(context);
                  } catch (e) {
                    if (mounted) {
                      setState(() {
                        _submitting = false;
                        _dialogError = safeMessage(e);
                      });
                    }
                  }
                },
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _AddPrincipalDialog extends ConsumerStatefulWidget {
  const _AddPrincipalDialog({
    required this.view,
    required this.currentBookId,
    required this.books,
    required this.fundingAccounts,
    required this.ids,
  });

  final DebtDetailView view;
  final int currentBookId;
  final List<AccountBook> books;
  final List<Asset> fundingAccounts;
  final CommandIds ids;

  @override
  ConsumerState<_AddPrincipalDialog> createState() =>
      _AddPrincipalDialogState();
}

class _AddPrincipalDialogState extends ConsumerState<_AddPrincipalDialog> {
  final _amountCtrl = TextEditingController();
  final _remarkCtrl = TextEditingController();
  late int _selectedBookId;
  int _selectedFundingId = noRef;
  late DateTime _operateDate;
  bool _pickingDate = false;
  bool _submitting = false;
  String? _dialogError;
  RecordDatePickerStyle? _localDateStyle;
  RecordTimePickerStyle? _localTimeStyle;
  int _styleSeq = 0;

  @override
  void initState() {
    super.initState();
    var bookId = widget.view.boundBookIds.contains(widget.currentBookId)
        ? widget.currentBookId
        : (widget.view.boundBookIds.isNotEmpty
              ? widget.view.boundBookIds.first
              : widget.currentBookId);
    if (widget.books.isNotEmpty && !widget.books.any((b) => b.id == bookId)) {
      bookId = widget.books.first.id;
    }
    _selectedBookId = bookId;
    final now = DateTime.now();
    _operateDate = DateTime(now.year, now.month, now.day, now.hour, now.minute);
  }

  @override
  void dispose() {
    _amountCtrl.dispose();
    _remarkCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final diyConfig = ref.exists(databaseProvider)
        ? (ref.watch(diyToolbarConfigProvider).value ??
              DiyToolbarConfig.defaults())
        : DiyToolbarConfig.defaults();
    final effectiveDateStyle = _localDateStyle ?? diyConfig.datePickerStyle;
    final effectiveTimeStyle = _localTimeStyle ?? diyConfig.timePickerStyle;

    if (_pickingDate) {
      return EmbeddedRecordDateTimePicker(
        title: '选择日期时间',
        initialDateTime: _operateDate,
        firstDate: DateTime(2000),
        lastDate: DateTime(2100, 12, 31),
        initialDateWheelStyle:
            effectiveDateStyle == RecordDatePickerStyle.wheel,
        initialTimeDialStyle: effectiveTimeStyle == RecordTimePickerStyle.dial,
        onStyleChanged: ({required dateWheelStyle, required timeDialStyle}) {
          final nextDate = dateWheelStyle
              ? RecordDatePickerStyle.wheel
              : RecordDatePickerStyle.calendar;
          final nextTime = timeDialStyle
              ? RecordTimePickerStyle.dial
              : RecordTimePickerStyle.wheel;
          _localDateStyle = nextDate;
          _localTimeStyle = nextTime;
          _persistDebtPickerStyles(
            ref: ref,
            ids: widget.ids,
            nextSeq: () => _styleSeq++,
            nextDate: nextDate,
            nextTime: nextTime,
          );
        },
        onBack: () => setState(() => _pickingDate = false),
        onConfirm: (res) => setState(() {
          _operateDate = DateTime(
            res.dateTime.year,
            res.dateTime.month,
            res.dateTime.day,
            res.dateTime.hour,
            res.dateTime.minute,
          );
          _localDateStyle = res.dateWheelStyle
              ? RecordDatePickerStyle.wheel
              : RecordDatePickerStyle.calendar;
          _localTimeStyle = res.timeDialStyle
              ? RecordTimePickerStyle.dial
              : RecordTimePickerStyle.wheel;
          _pickingDate = false;
        }),
      );
    }

    final debt = widget.view.debt;
    final isBorrow = debt.subType == AssetType.debtBorrow;
    final isDeposit = !isBorrow && widget.view.metrics.loanInfo.isDeposit;
    final debtCurr = normalizeCurrency(debt.currency) ?? baseCurrency;

    return TallyModalScaffold(
      title: isDeposit ? '追加押金' : (isBorrow ? '追加借入' : '追加借出'),
      body: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            key: const Key('add_principal_input'),
            controller: _amountCtrl,
            enabled: !_submitting,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: debtAmountInputFormatters,
            decoration: InputDecoration(
              labelText: isDeposit
                  ? '追加押金金额 ($debtCurr)'
                  : (isBorrow ? '追加借入本金 ($debtCurr)' : '追加借出本金 ($debtCurr)'),
            ),
          ),
          const SizedBox(height: 12),
          TallySelectField<int>(
            key: const Key('add_principal_funding_selector'),
            label: '资金账户',
            value: _selectedFundingId,
            enabled: !_submitting,
            options: [
              const TallySelectOption<int>(value: noRef, label: '不关联资金账户'),
              for (final a in widget.fundingAccounts)
                TallySelectOption<int>(value: a.id, label: a.name),
            ],
            onChanged: (v) => setState(() => _selectedFundingId = v),
          ),
          if (widget.books.length > 1) ...[
            const SizedBox(height: 12),
            TallySelectField<int>(
              key: const Key('add_principal_book_selector'),
              label: '记入账本',
              value: _selectedBookId,
              enabled: !_submitting,
              options: [
                for (final b in widget.books)
                  TallySelectOption<int>(value: b.id, label: b.name),
              ],
              onChanged: (v) => setState(() => _selectedBookId = v),
            ),
          ],
          const SizedBox(height: 12),
          TallyDateFormField(
            key: const Key('add_principal_date_field'),
            label: '日期时间',
            valueText: formatDateTime(_operateDate),
            enabled: !_submitting,
            onTap: () {
              FocusScope.of(context).unfocus();
              setState(() => _pickingDate = true);
            },
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('add_principal_remark_input'),
            controller: _remarkCtrl,
            enabled: !_submitting,
            decoration: const InputDecoration(labelText: '备注（可选）'),
          ),
          if (_dialogError != null) ...[
            const SizedBox(height: 8),
            Text(
              _dialogError!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
      actions: [
        TallySoftButton(
          onPressed: _submitting ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_add_principal_button'),
          onPressed: _submitting
              ? null
              : () async {
                  setState(() {
                    _submitting = true;
                    _dialogError = null;
                  });
                  try {
                    final amt = parseDebtAmount(
                      _amountCtrl.text,
                      currency: debtCurr,
                    );
                    final service = await ref.read(debtServiceProvider.future);
                    await service.addPrincipal(
                      commandId: widget.ids.forPayload([
                        'add-principal',
                        debt.id,
                        amt.toJson(),
                        _operateDate.millisecondsSinceEpoch,
                        _selectedBookId,
                        _selectedFundingId,
                        _remarkCtrl.text,
                        _uuid.v4(),
                      ]),
                      debtId: debt.id,
                      amount: amt,
                      operateDate: _operateDate.millisecondsSinceEpoch,
                      bookId: _selectedBookId,
                      fundingAssetId: _selectedFundingId,
                      remark: _remarkCtrl.text,
                    );
                    await syncDesktopWidgetsBestEffort(ref);
                    if (context.mounted) Navigator.pop(context);
                  } catch (e) {
                    if (mounted) {
                      setState(() {
                        _submitting = false;
                        _dialogError = safeMessage(e);
                      });
                    }
                  }
                },
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _DepositSettleSheet extends ConsumerStatefulWidget {
  const _DepositSettleSheet({
    required this.view,
    required this.initialBookId,
    required this.books,
    required this.fundingAccounts,
    required this.initialCategories,
    required this.ids,
  });

  final DebtDetailView view;
  final int initialBookId;
  final List<AccountBook> books;
  final List<Asset> fundingAccounts;
  final List<RecordCategory> initialCategories;
  final CommandIds ids;

  @override
  ConsumerState<_DepositSettleSheet> createState() =>
      _DepositSettleSheetState();
}

class _DepositSettleSheetState extends ConsumerState<_DepositSettleSheet> {
  late final TextEditingController _refundCtrl;
  final _fundingRefundCtrl = TextEditingController();
  final _remarkCtrl = TextEditingController();
  late int _selectedBookId;
  int _selectedFundingId = noRef;
  bool _recordDiffAsExpense = false;
  int _expenseCategoryId = noRef;
  bool _expenseExcludeBudget = false;
  late DateTime _operateDate;
  bool _pickingDate = false;
  bool _submitting = false;
  String? _dialogError;
  bool _userEditedRefund = false;
  late final Map<int, List<RecordCategory>> _categoriesByBook;
  RecordDatePickerStyle? _localDateStyle;
  RecordTimePickerStyle? _localTimeStyle;
  int _styleSeq = 0;

  @override
  void initState() {
    super.initState();
    final hideDebt = readIsAssetAmountHidden(ref, widget.view.debt.id);
    _refundCtrl = TextEditingController(
      text: hideDebt
          ? ''
          : formatMinor(widget.view.metrics.remainingPrincipalMinor),
    );
    _selectedBookId = widget.initialBookId;
    _categoriesByBook = <int, List<RecordCategory>>{
      widget.initialBookId: widget.initialCategories,
    };
    final now = DateTime.now();
    _operateDate = DateTime(now.year, now.month, now.day, now.hour, now.minute);
  }

  @override
  void dispose() {
    _refundCtrl.dispose();
    _fundingRefundCtrl.dispose();
    _remarkCtrl.dispose();
    super.dispose();
  }

  Future<void> _onBookChanged(int nextBookId) async {
    setState(() {
      _selectedBookId = nextBookId;
      _expenseCategoryId = noRef;
    });
    if (!_categoriesByBook.containsKey(nextBookId)) {
      final ledgerQ = await ref.read(queriesProvider.future);
      final cats = await ledgerQ.getCategories(nextBookId);
      if (!mounted) return;
      setState(() {
        _categoriesByBook[nextBookId] = cats;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final diyConfig = ref.exists(databaseProvider)
        ? (ref.watch(diyToolbarConfigProvider).value ??
              DiyToolbarConfig.defaults())
        : DiyToolbarConfig.defaults();
    final effectiveDateStyle = _localDateStyle ?? diyConfig.datePickerStyle;
    final effectiveTimeStyle = _localTimeStyle ?? diyConfig.timePickerStyle;

    if (_pickingDate) {
      return EmbeddedRecordDateTimePicker(
        title: '选择退回时间',
        initialDateTime: _operateDate,
        firstDate: DateTime(2000),
        lastDate: DateTime(2100, 12, 31),
        initialDateWheelStyle:
            effectiveDateStyle == RecordDatePickerStyle.wheel,
        initialTimeDialStyle: effectiveTimeStyle == RecordTimePickerStyle.dial,
        onStyleChanged: ({required dateWheelStyle, required timeDialStyle}) {
          final nextDate = dateWheelStyle
              ? RecordDatePickerStyle.wheel
              : RecordDatePickerStyle.calendar;
          final nextTime = timeDialStyle
              ? RecordTimePickerStyle.dial
              : RecordTimePickerStyle.wheel;
          _localDateStyle = nextDate;
          _localTimeStyle = nextTime;
          _persistDebtPickerStyles(
            ref: ref,
            ids: widget.ids,
            nextSeq: () => _styleSeq++,
            nextDate: nextDate,
            nextTime: nextTime,
          );
        },
        onBack: () => setState(() => _pickingDate = false),
        onConfirm: (res) => setState(() {
          _operateDate = DateTime(
            res.dateTime.year,
            res.dateTime.month,
            res.dateTime.day,
            res.dateTime.hour,
            res.dateTime.minute,
          );
          _localDateStyle = res.dateWheelStyle
              ? RecordDatePickerStyle.wheel
              : RecordDatePickerStyle.calendar;
          _localTimeStyle = res.timeDialStyle
              ? RecordTimePickerStyle.dial
              : RecordTimePickerStyle.wheel;
          _pickingDate = false;
        }),
      );
    }

    final debt = widget.view.debt;
    final remainingMinor = widget.view.metrics.remainingPrincipalMinor;
    final hideDebt = watchIsAssetAmountHidden(ref, debt.id);
    if (hideDebt &&
        !_userEditedRefund &&
        _refundCtrl.text == formatMinor(remainingMinor)) {
      _refundCtrl.clear();
    }
    final debtCurr = normalizeCurrency(debt.currency) ?? baseCurrency;
    final fundingCurr = _fundingCurrencyOf(
      assetId: _selectedFundingId,
      fundingAccounts: widget.fundingAccounts,
      accountCurrencies: widget.view.accountCurrencies,
      fallbackCurrency: debtCurr,
    );
    final crossCurrency =
        _selectedFundingId != noRef && fundingCurr != debtCurr;

    final watchedCats = ref.watch(categoriesProvider(_selectedBookId)).value;
    final allCats =
        watchedCats ??
        _categoriesByBook[_selectedBookId] ??
        const <RecordCategory>[];
    final expenseCats = <RecordCategory>[
      for (final c in allCats)
        if (c.type == RecordType.expense && !c.isHide) c,
    ];
    final categoryOptions = buildCategorySelectOptions(expenseCats);
    final effectiveCategoryId =
        categoryOptions.any((o) => o.value == _expenseCategoryId)
        ? _expenseCategoryId
        : (categoryOptions.isNotEmpty ? categoryOptions.first.value : noRef);

    Money? parsedRefund;
    final rawRefundText = _refundCtrl.text.trim();
    if (rawRefundText.isNotEmpty) {
      try {
        parsedRefund = parseDebtAmount(rawRefundText, currency: debtCurr);
      } catch (_) {
        parsedRefund = null;
      }
    }

    final showFundingPicker =
        parsedRefund == null || parsedRefund.storageMinor > BigInt.zero;
    final BigInt? diffMinor =
        (parsedRefund != null &&
            !parsedRefund.isNegative &&
            parsedRefund.storageMinor < remainingMinor)
        ? (remainingMinor - parsedRefund.storageMinor)
        : null;
    final showDiffSwitch = hideDebt
        ? (remainingMinor > BigInt.zero &&
              parsedRefund != null &&
              !parsedRefund.isNegative)
        : (diffMinor != null && diffMinor > BigInt.zero);

    return TallyModalScaffold(
      title: '退回 / 结算押金',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            key: const Key('deposit_refund_amount_input'),
            controller: _refundCtrl,
            enabled: !_submitting,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: debtAmountInputFormatters,
            onChanged: (_) => setState(() {
              _userEditedRefund = true;
              _dialogError = null;
            }),
            decoration: InputDecoration(
              labelText: debtCurr == baseCurrency
                  ? '本次退回金额'
                  : '本次退回金额 ($debtCurr)',
              helperText:
                  '待退押金 ${hideDebt ? '***' : formatMinor(remainingMinor)}，全额扣损可填 0',
            ),
          ),
          if (showFundingPicker) ...[
            const SizedBox(height: 12),
            TallyAccountSelectField(
              key: const Key('deposit_refund_funding_selector'),
              label: '退回至资金账户（可选）',
              assets: widget.fundingAccounts,
              value:
                  widget.fundingAccounts.any((a) => a.id == _selectedFundingId)
                  ? _selectedFundingId
                  : null,
              allowNone: true,
              noneLabel: '不关联资金账户',
              enabled: !_submitting,
              onChanged: (v) => setState(() => _selectedFundingId = v ?? noRef),
            ),
            if (crossCurrency) ...[
              const SizedBox(height: 12),
              TextField(
                key: const Key('deposit_funding_refund_amount_input'),
                controller: _fundingRefundCtrl,
                enabled: !_submitting,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                inputFormatters: debtAmountInputFormatters,
                decoration: InputDecoration(
                  labelText: '资金账户实际到账金额 ($fundingCurr)',
                  helperText: '留空按汇率自动折算',
                ),
              ),
            ],
          ],
          if (showDiffSwitch) ...[
            const SizedBox(height: 8),
            SwitchListTile(
              key: const Key('deposit_diff_as_expense_switch'),
              contentPadding: EdgeInsets.zero,
              title: Text(
                '将未退差额 ${hideDebt ? '***' : formatMinor(diffMinor!)} 记为支出并结清',
              ),
              value: _recordDiffAsExpense,
              onChanged: _submitting
                  ? null
                  : (v) => setState(() {
                      _recordDiffAsExpense = v;
                      _dialogError = null;
                    }),
            ),
            if (_recordDiffAsExpense) ...[
              const SizedBox(height: 8),
              TallySelectField<int>(
                key: const Key('deposit_expense_category_selector'),
                label: '扣损支出分类',
                value: effectiveCategoryId == noRef
                    ? null
                    : effectiveCategoryId,
                hintText: '请选择支出分类',
                enabled: !_submitting && categoryOptions.isNotEmpty,
                options: categoryOptions,
                onChanged: (v) => setState(() => _expenseCategoryId = v),
              ),
              const SizedBox(height: 4),
              SwitchListTile(
                key: const Key('deposit_expense_exclude_budget_switch'),
                contentPadding: EdgeInsets.zero,
                title: const Text('扣损支出不计入预算'),
                value: _expenseExcludeBudget,
                onChanged: _submitting
                    ? null
                    : (v) => setState(() => _expenseExcludeBudget = v),
              ),
            ],
          ],
          if (widget.books.length > 1) ...[
            const SizedBox(height: 12),
            TallySelectField<int>(
              key: const Key('deposit_settle_book_selector'),
              label: '记入账本',
              value: _selectedBookId,
              enabled: !_submitting,
              options: [
                for (final b in widget.books)
                  TallySelectOption<int>(value: b.id, label: b.name),
              ],
              onChanged: (v) => _onBookChanged(v),
            ),
          ],
          const SizedBox(height: 12),
          TallyDateFormField(
            key: const Key('deposit_settle_date_field'),
            label: '退回时间',
            valueText: formatDateTime(_operateDate),
            enabled: !_submitting,
            onTap: () {
              FocusScope.of(context).unfocus();
              setState(() => _pickingDate = true);
            },
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('deposit_settle_remark_input'),
            controller: _remarkCtrl,
            enabled: !_submitting,
            decoration: InputDecoration(
              labelText: '备注（可选）',
              hintText: showDiffSwitch && _recordDiffAsExpense
                  ? '留空默认记录“${debt.name}押金扣损”'
                  : null,
            ),
          ),
          if (_dialogError != null) ...[
            const SizedBox(height: 8),
            Text(
              _dialogError!,
              key: const Key('deposit_settle_error'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
      actions: [
        TallySoftButton(
          onPressed: _submitting ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_deposit_settle_button'),
          onPressed: _submitting
              ? null
              : () async {
                  setState(() {
                    _submitting = true;
                    _dialogError = null;
                  });
                  try {
                    if (_refundCtrl.text.trim().isEmpty) {
                      throw const Failure(
                        FailureCode.validation,
                        '请填写本次退回金额（全额扣损请填 0）',
                      );
                    }
                    final refundMoney = parseDebtAmount(
                      _refundCtrl.text,
                      currency: debtCurr,
                    );
                    final effectiveFundingId = refundMoney.isZero
                        ? noRef
                        : _selectedFundingId;
                    Money? explicitFundingRefund;
                    if (effectiveFundingId != noRef &&
                        crossCurrency &&
                        _fundingRefundCtrl.text.trim().isNotEmpty) {
                      explicitFundingRefund = parseDebtAmount(
                        _fundingRefundCtrl.text,
                        currency: fundingCurr,
                      );
                    }
                    final recordExpense =
                        refundMoney.storageMinor < remainingMinor &&
                        _recordDiffAsExpense;
                    final service = await ref.read(debtServiceProvider.future);
                    await service.settleDeposit(
                      commandId: widget.ids.forPayload([
                        'deposit-settle-sheet',
                        debt.id,
                        refundMoney.toJson(),
                        _operateDate.millisecondsSinceEpoch,
                        _selectedBookId,
                        effectiveFundingId,
                        explicitFundingRefund?.toJson(),
                        recordExpense,
                        recordExpense ? effectiveCategoryId : noRef,
                        recordExpense && _expenseExcludeBudget,
                        _remarkCtrl.text,
                        _uuid.v4(),
                      ]),
                      debtId: debt.id,
                      refundPrincipal: refundMoney,
                      operateDate: _operateDate.millisecondsSinceEpoch,
                      bookId: _selectedBookId,
                      fundingAssetId: effectiveFundingId,
                      fundingRefundAmount: explicitFundingRefund,
                      recordDiffAsExpense: recordExpense,
                      expenseCategoryId: recordExpense
                          ? effectiveCategoryId
                          : noRef,
                      expenseExcludeBudget:
                          recordExpense && _expenseExcludeBudget,
                      remark: _remarkCtrl.text,
                    );
                    await syncDesktopWidgetsBestEffort(ref);
                    if (context.mounted) Navigator.pop(context);
                  } catch (e) {
                    if (mounted) {
                      setState(() {
                        _submitting = false;
                        _dialogError = safeMessage(e);
                      });
                    }
                  }
                },
          child: Text(_submitting ? '保存中…' : '确认结算'),
        ),
      ],
    );
  }
}

class _DepositConvertExpenseSheet extends ConsumerStatefulWidget {
  const _DepositConvertExpenseSheet({
    required this.view,
    required this.initialBookId,
    required this.books,
    required this.initialCategories,
    required this.initialTags,
    required this.ids,
  });

  final DebtDetailView view;
  final int initialBookId;
  final List<AccountBook> books;
  final List<RecordCategory> initialCategories;
  final List<Tag> initialTags;
  final CommandIds ids;

  @override
  ConsumerState<_DepositConvertExpenseSheet> createState() =>
      _DepositConvertExpenseSheetState();
}

class _DepositConvertExpenseSheetState
    extends ConsumerState<_DepositConvertExpenseSheet> {
  late final TextEditingController _amountCtrl;
  final _remarkCtrl = TextEditingController();
  late int _selectedBookId;
  int _expenseCategoryId = noRef;
  Set<String> _selectedTagIds = const <String>{};
  bool _excludeBudget = false;
  bool _userToggledExcludeBudget = false;
  bool _excludeExIn = false;
  late DateTime _operateDate;
  bool _pickingDate = false;
  bool _submitting = false;
  String? _dialogError;
  bool _userEditedAmount = false;
  late final Map<int, List<RecordCategory>> _categoriesByBook;
  RecordDatePickerStyle? _localDateStyle;
  RecordTimePickerStyle? _localTimeStyle;
  int _styleSeq = 0;

  @override
  void initState() {
    super.initState();
    final hideDebt = readIsAssetAmountHidden(ref, widget.view.debt.id);
    _amountCtrl = TextEditingController(
      text: hideDebt
          ? ''
          : formatMinor(widget.view.metrics.remainingPrincipalMinor),
    );
    _selectedBookId = widget.initialBookId;
    _categoriesByBook = <int, List<RecordCategory>>{
      widget.initialBookId: widget.initialCategories,
    };
    _syncCategoryAndDefaultBudget(widget.initialCategories);
    final now = DateTime.now();
    _operateDate = DateTime(now.year, now.month, now.day, now.hour, now.minute);
  }

  void _syncCategoryAndDefaultBudget(List<RecordCategory> allCats) {
    final expenseCats = <RecordCategory>[
      for (final c in allCats)
        if (c.type == RecordType.expense && !c.isHide) c,
    ];
    final options = buildCategorySelectOptions(expenseCats);
    final nextId = options.any((o) => o.value == _expenseCategoryId)
        ? _expenseCategoryId
        : (options.isNotEmpty ? options.first.value : noRef);
    _expenseCategoryId = nextId;
    if (!_userToggledExcludeBudget && nextId != noRef) {
      _excludeBudget = _defaultExcludeBudgetFor(nextId, allCats);
    }
  }

  bool _defaultExcludeBudgetFor(int catId, List<RecordCategory> allCats) {
    RecordCategory? cat;
    for (final c in allCats) {
      if (c.id == catId) {
        cat = c;
        break;
      }
    }
    if (cat == null) return false;
    RecordCategory? parent;
    if (cat.parentCatId != noRef && cat.parentCatId != -1) {
      for (final c in allCats) {
        if (c.id == cat.parentCatId) {
          parent = c;
          break;
        }
      }
    }
    return _categoryDefaultsExcludeBudget(cat, parent: parent);
  }

  @override
  void dispose() {
    _amountCtrl.dispose();
    _remarkCtrl.dispose();
    super.dispose();
  }

  Future<void> _onBookChanged(int nextBookId) async {
    setState(() {
      _selectedBookId = nextBookId;
      _expenseCategoryId = noRef;
    });
    var cats = _categoriesByBook[nextBookId];
    if (cats == null) {
      final ledgerQ = await ref.read(queriesProvider.future);
      cats = await ledgerQ.getCategories(nextBookId);
      if (!mounted) return;
      _categoriesByBook[nextBookId] = cats;
    }
    setState(() {
      _syncCategoryAndDefaultBudget(cats!);
    });
  }

  @override
  Widget build(BuildContext context) {
    final diyConfig = ref.exists(databaseProvider)
        ? (ref.watch(diyToolbarConfigProvider).value ??
              DiyToolbarConfig.defaults())
        : DiyToolbarConfig.defaults();
    final effectiveDateStyle = _localDateStyle ?? diyConfig.datePickerStyle;
    final effectiveTimeStyle = _localTimeStyle ?? diyConfig.timePickerStyle;

    if (_pickingDate) {
      return EmbeddedRecordDateTimePicker(
        title: '选择支出时间',
        initialDateTime: _operateDate,
        firstDate: DateTime(2000),
        lastDate: DateTime(2100, 12, 31),
        initialDateWheelStyle:
            effectiveDateStyle == RecordDatePickerStyle.wheel,
        initialTimeDialStyle: effectiveTimeStyle == RecordTimePickerStyle.dial,
        onStyleChanged: ({required dateWheelStyle, required timeDialStyle}) {
          final nextDate = dateWheelStyle
              ? RecordDatePickerStyle.wheel
              : RecordDatePickerStyle.calendar;
          final nextTime = timeDialStyle
              ? RecordTimePickerStyle.dial
              : RecordTimePickerStyle.wheel;
          _localDateStyle = nextDate;
          _localTimeStyle = nextTime;
          _persistDebtPickerStyles(
            ref: ref,
            ids: widget.ids,
            nextSeq: () => _styleSeq++,
            nextDate: nextDate,
            nextTime: nextTime,
          );
        },
        onBack: () => setState(() => _pickingDate = false),
        onConfirm: (res) => setState(() {
          _operateDate = DateTime(
            res.dateTime.year,
            res.dateTime.month,
            res.dateTime.day,
            res.dateTime.hour,
            res.dateTime.minute,
          );
          _localDateStyle = res.dateWheelStyle
              ? RecordDatePickerStyle.wheel
              : RecordDatePickerStyle.calendar;
          _localTimeStyle = res.timeDialStyle
              ? RecordTimePickerStyle.dial
              : RecordTimePickerStyle.wheel;
          _pickingDate = false;
        }),
      );
    }

    final debt = widget.view.debt;
    final remainingMinor = widget.view.metrics.remainingPrincipalMinor;
    final hideDebt = watchIsAssetAmountHidden(ref, debt.id);
    if (hideDebt &&
        !_userEditedAmount &&
        _amountCtrl.text == formatMinor(remainingMinor)) {
      _amountCtrl.clear();
    }
    final debtCurr = normalizeCurrency(debt.currency) ?? baseCurrency;
    final watchedCats = ref.watch(categoriesProvider(_selectedBookId)).value;
    final allCats =
        watchedCats ??
        _categoriesByBook[_selectedBookId] ??
        const <RecordCategory>[];
    final expenseCats = <RecordCategory>[
      for (final c in allCats)
        if (c.type == RecordType.expense && !c.isHide) c,
    ];
    final categoryOptions = buildCategorySelectOptions(expenseCats);
    final effectiveCategoryId =
        categoryOptions.any((o) => o.value == _expenseCategoryId)
        ? _expenseCategoryId
        : (categoryOptions.isNotEmpty ? categoryOptions.first.value : noRef);

    final activeTags =
        (ref.watch(activeTagsProvider).value ?? widget.initialTags)
            .where((t) => t.parent != 1)
            .toList(growable: false);

    return TallyModalScaffold(
      title: '押金转为支出',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '将押金抵扣或违约不退部分直接记入支出账单，不会再次扣减资金账户余额；满额转出后押金将自动结清。',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('deposit_convert_amount_input'),
            controller: _amountCtrl,
            enabled: !_submitting,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: debtAmountInputFormatters,
            onChanged: (_) => setState(() {
              _userEditedAmount = true;
              _dialogError = null;
            }),
            decoration: InputDecoration(
              labelText: debtCurr == baseCurrency
                  ? '转为支出金额'
                  : '转为支出金额 ($debtCurr)',
              helperText:
                  '当前待退押金 ${hideDebt ? '***' : formatMinor(remainingMinor)}，支持部分或全额转为支出',
            ),
          ),
          const SizedBox(height: 12),
          TallySelectField<int>(
            key: const Key('deposit_convert_category_selector'),
            label: '支出分类',
            value: effectiveCategoryId == noRef ? null : effectiveCategoryId,
            hintText: '请选择支出分类',
            enabled: !_submitting && categoryOptions.isNotEmpty,
            options: categoryOptions,
            onChanged: (v) => setState(() {
              _expenseCategoryId = v;
              if (!_userToggledExcludeBudget) {
                _excludeBudget = _defaultExcludeBudgetFor(v, allCats);
              }
            }),
          ),
          if (activeTags.isNotEmpty) ...[
            const SizedBox(height: 12),
            TallyMultiSelectField<String>(
              key: const Key('deposit_convert_tags_selector'),
              label: '标签（可选）',
              placeholder: '不选标签',
              enabled: !_submitting,
              values: _selectedTagIds,
              options: [
                for (final t in activeTags)
                  TallySelectOption<String>(
                    value: t.tagId,
                    label: '#${t.name}',
                    searchKeywords: t.name,
                    optionKey: Key('deposit_convert_tag_${t.tagId}'),
                  ),
              ],
              onChanged: (next) => setState(() => _selectedTagIds = next),
            ),
          ],
          if (widget.books.length > 1) ...[
            const SizedBox(height: 12),
            TallySelectField<int>(
              key: const Key('deposit_convert_book_selector'),
              label: '记入账本',
              value: _selectedBookId,
              enabled: !_submitting,
              options: [
                for (final b in widget.books)
                  TallySelectOption<int>(value: b.id, label: b.name),
              ],
              onChanged: (v) => _onBookChanged(v),
            ),
          ],
          const SizedBox(height: 12),
          TallyDateFormField(
            key: const Key('deposit_convert_date_field'),
            label: '支出时间',
            valueText: formatDateTime(_operateDate),
            enabled: !_submitting,
            onTap: () {
              FocusScope.of(context).unfocus();
              setState(() => _pickingDate = true);
            },
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('deposit_convert_remark_input'),
            controller: _remarkCtrl,
            enabled: !_submitting,
            decoration: InputDecoration(
              labelText: '备注（可选）',
              hintText: '留空默认记录“${debt.name}转为支出”',
            ),
          ),
          const SizedBox(height: 8),
          SwitchListTile(
            key: const Key('deposit_convert_exclude_budget_switch'),
            contentPadding: EdgeInsets.zero,
            title: const Text('不计入预算'),
            value: _excludeBudget,
            onChanged: _submitting
                ? null
                : (v) => setState(() {
                    _userToggledExcludeBudget = true;
                    _excludeBudget = v;
                  }),
          ),
          SwitchListTile(
            key: const Key('deposit_convert_exclude_exin_switch'),
            contentPadding: EdgeInsets.zero,
            title: const Text('不计入收支'),
            value: _excludeExIn,
            onChanged: _submitting
                ? null
                : (v) => setState(() => _excludeExIn = v),
          ),
          if (_dialogError != null) ...[
            const SizedBox(height: 8),
            Text(
              _dialogError!,
              key: const Key('deposit_convert_error'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
      actions: [
        TallySoftButton(
          onPressed: _submitting ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_deposit_convert_button'),
          onPressed: _submitting
              ? null
              : () async {
                  setState(() {
                    _submitting = true;
                    _dialogError = null;
                  });
                  try {
                    if (_amountCtrl.text.trim().isEmpty) {
                      throw const Failure(FailureCode.validation, '请填写转为支出金额');
                    }
                    final convertMoney = parseDebtAmount(
                      _amountCtrl.text,
                      currency: debtCurr,
                    );
                    if (convertMoney.isZero || convertMoney.isNegative) {
                      throw const Failure(
                        FailureCode.validation,
                        '转为支出金额必须大于 0',
                      );
                    }
                    final sortedTags = _selectedTagIds.toList()..sort();
                    final service = await ref.read(debtServiceProvider.future);
                    await service.convertDepositToExpense(
                      commandId: widget.ids.forPayload([
                        'deposit-convert-sheet',
                        debt.id,
                        convertMoney.toJson(),
                        _operateDate.millisecondsSinceEpoch,
                        _selectedBookId,
                        effectiveCategoryId,
                        sortedTags,
                        _excludeBudget,
                        _excludeExIn,
                        _remarkCtrl.text,
                        _uuid.v4(),
                      ]),
                      debtId: debt.id,
                      amount: convertMoney,
                      operateDate: _operateDate.millisecondsSinceEpoch,
                      bookId: _selectedBookId,
                      expenseCategoryId: effectiveCategoryId,
                      tagIds: sortedTags,
                      excludeBudget: _excludeBudget,
                      excludeExIn: _excludeExIn,
                      remark: _remarkCtrl.text,
                    );
                    await syncDesktopWidgetsBestEffort(ref);
                    if (context.mounted) Navigator.pop(context);
                  } catch (e) {
                    if (mounted) {
                      setState(() {
                        _submitting = false;
                        _dialogError = safeMessage(e);
                      });
                    }
                  }
                },
          child: Text(_submitting ? '保存中…' : '确认转为支出'),
        ),
      ],
    );
  }
}

class _EditRecordDialog extends ConsumerStatefulWidget {
  const _EditRecordDialog({
    required this.view,
    required this.rec,
    required this.initialFundingId,
    required this.recordLabel,
    required this.fundingAccounts,
    required this.ids,
  });

  final DebtDetailView view;
  final LedgerRecord rec;
  final int initialFundingId;
  final String recordLabel;
  final List<Asset> fundingAccounts;
  final CommandIds ids;

  @override
  ConsumerState<_EditRecordDialog> createState() => _EditRecordDialogState();
}

class _EditRecordDialogState extends ConsumerState<_EditRecordDialog> {
  late final BigInt _initialMinor;
  late final TextEditingController _amountCtrl;
  final _fundingAmountCtrl = TextEditingController();
  late final TextEditingController _discountCtrl;
  late final TextEditingController _remarkCtrl;
  late final DateTime _initialMinute;
  late DateTime _operateDateTime;
  late int _selectedFundingId;
  bool _pickingDateTime = false;
  bool _submitting = false;
  String? _dialogError;
  RecordDatePickerStyle? _localDateStyle;
  RecordTimePickerStyle? _localTimeStyle;
  int _styleSeq = 0;

  @override
  void initState() {
    super.initState();
    final debtCurr =
        normalizeCurrency(widget.view.debt.currency) ?? baseCurrency;
    final currSnap = RecordExtra.parse(widget.rec.extraInfo).currency;
    final initialMinor =
        (currSnap != null &&
            currSnap.isValid &&
            normalizeCurrency(currSnap.sourceCode) == debtCurr)
        ? currSnap.sourceGross
        : widget.rec.moneyMinor;
    final initialDiscount =
        (widget.rec.discountMinor != null &&
            widget.rec.discountMinor! > BigInt.zero)
        ? widget.rec.discountMinor!
        : (currSnap?.assetDiscount != null &&
                  currSnap!.assetDiscount! > BigInt.zero
              ? currSnap.assetDiscount!
              : null);
    _initialMinor = initialMinor;
    _amountCtrl = TextEditingController(text: formatMinor(initialMinor));
    _discountCtrl = TextEditingController(
      text: initialDiscount != null ? formatMinor(initialDiscount) : '',
    );
    _remarkCtrl = TextEditingController(text: widget.rec.remark);
    final recDt = DateTime.fromMillisecondsSinceEpoch(widget.rec.recordTime);
    _initialMinute = DateTime(
      recDt.year,
      recDt.month,
      recDt.day,
      recDt.hour,
      recDt.minute,
    );
    _operateDateTime = _initialMinute;
    _selectedFundingId = widget.initialFundingId;
  }

  @override
  void dispose() {
    _amountCtrl.dispose();
    _fundingAmountCtrl.dispose();
    _discountCtrl.dispose();
    _remarkCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final diyConfig = ref.exists(databaseProvider)
        ? (ref.watch(diyToolbarConfigProvider).value ??
              DiyToolbarConfig.defaults())
        : DiyToolbarConfig.defaults();
    final effectiveDateStyle = _localDateStyle ?? diyConfig.datePickerStyle;
    final effectiveTimeStyle = _localTimeStyle ?? diyConfig.timePickerStyle;

    if (_pickingDateTime) {
      return EmbeddedRecordDateTimePicker(
        title: '选择日期时间',
        initialDateTime: _operateDateTime,
        firstDate: DateTime(2000),
        lastDate: DateTime(2100, 12, 31),
        initialDateWheelStyle:
            effectiveDateStyle == RecordDatePickerStyle.wheel,
        initialTimeDialStyle: effectiveTimeStyle == RecordTimePickerStyle.dial,
        onStyleChanged: ({required dateWheelStyle, required timeDialStyle}) {
          final nextDate = dateWheelStyle
              ? RecordDatePickerStyle.wheel
              : RecordDatePickerStyle.calendar;
          final nextTime = timeDialStyle
              ? RecordTimePickerStyle.dial
              : RecordTimePickerStyle.wheel;
          _localDateStyle = nextDate;
          _localTimeStyle = nextTime;
          _persistDebtPickerStyles(
            ref: ref,
            ids: widget.ids,
            nextSeq: () => _styleSeq++,
            nextDate: nextDate,
            nextTime: nextTime,
          );
        },
        onBack: () => setState(() => _pickingDateTime = false),
        onConfirm: (res) => setState(() {
          _operateDateTime = DateTime(
            res.dateTime.year,
            res.dateTime.month,
            res.dateTime.day,
            res.dateTime.hour,
            res.dateTime.minute,
          );
          _localDateStyle = res.dateWheelStyle
              ? RecordDatePickerStyle.wheel
              : RecordDatePickerStyle.calendar;
          _localTimeStyle = res.timeDialStyle
              ? RecordTimePickerStyle.dial
              : RecordTimePickerStyle.wheel;
          _dialogError = null;
          _pickingDateTime = false;
        }),
      );
    }

    final debtCurr =
        normalizeCurrency(widget.view.debt.currency) ?? baseCurrency;
    final isAmountLocked = _isDeductionSettledDepositPrincipalRow(
      widget.view,
      widget.rec,
    );
    final hasInitialInActive =
        widget.initialFundingId == noRef ||
        widget.fundingAccounts.any((a) => a.id == widget.initialFundingId);
    final isBorrowRepay =
        widget.view.debt.subType == AssetType.debtBorrow &&
        widget.rec.type == RecordType.repay;
    final showDiscount = isBorrowRepay && _selectedFundingId != noRef;
    final fundingCurr = _fundingCurrencyOf(
      assetId: _selectedFundingId,
      fundingAccounts: widget.fundingAccounts,
      accountCurrencies: widget.view.accountCurrencies,
      fallbackCurrency: debtCurr,
    );
    final crossCurrency =
        _selectedFundingId != noRef && fundingCurr != debtCurr;
    final rates = ref.watch(rateTableProvider).value;
    final discountPreview = showDiscount
        ? _buildRepayDiscountPreview(
            principalText: _amountCtrl.text,
            discountText: _discountCtrl.text,
            debtCurr: debtCurr,
            fundingCurr: fundingCurr,
            rates: rates,
          )
        : null;

    return TallyModalScaffold(
      title: '编辑${widget.recordLabel}',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            key: const Key('edit_debt_record_amount_input'),
            controller: _amountCtrl,
            enabled: !_submitting && !isAmountLocked,
            readOnly: isAmountLocked,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: debtAmountInputFormatters,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: '金额 ($debtCurr)',
              helperText: isAmountLocked ? '该押金已按扣损支出结清，如需修改金额请先重新开启' : null,
              helperMaxLines: 2,
            ),
          ),
          const SizedBox(height: 12),
          TallySelectField<int>(
            key: const Key('edit_debt_record_funding_selector'),
            label: '资金账户',
            value: _selectedFundingId,
            enabled: !_submitting,
            options: [
              const TallySelectOption<int>(value: noRef, label: '不关联资金账户'),
              if (!hasInitialInActive)
                TallySelectOption<int>(
                  value: widget.initialFundingId,
                  label:
                      widget.view.accountNames[widget.initialFundingId] ??
                      '账户#${widget.initialFundingId}',
                ),
              for (final a in widget.fundingAccounts)
                TallySelectOption<int>(value: a.id, label: a.name),
            ],
            onChanged: (v) => setState(() => _selectedFundingId = v),
          ),
          if (crossCurrency && !showDiscount) ...[
            const SizedBox(height: 12),
            TextField(
              key: const Key('edit_debt_record_funding_amount_input'),
              controller: _fundingAmountCtrl,
              enabled: !_submitting,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: debtAmountInputFormatters,
              decoration: InputDecoration(
                labelText: '资金账户实际变动金额 ($fundingCurr)',
                helperText: '留空保留原入账额或按汇率自动折算',
              ),
            ),
          ],
          if (showDiscount) ...[
            const SizedBox(height: 12),
            TextField(
              key: const Key('debt-repay-discount'),
              controller: _discountCtrl,
              enabled: !_submitting,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: debtAmountInputFormatters,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: '还款优惠/立减（可选）',
                prefixText: fundingCurr == baseCurrency
                    ? '¥ '
                    : '$fundingCurr ',
              ),
            ),
            if (discountPreview != null) ...[
              const SizedBox(height: 6),
              Text(
                discountPreview.text,
                key: const Key('debt-repay-discount-preview'),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: discountPreview.isError
                      ? Theme.of(context).colorScheme.error
                      : Theme.of(context).colorScheme.primary,
                ),
              ),
            ],
          ],
          const SizedBox(height: 12),
          TallyDateFormField(
            key: const Key('edit_debt_record_date_field'),
            label: '日期时间',
            valueText: formatDateTime(_operateDateTime),
            enabled: !_submitting,
            onTap: () {
              FocusScope.of(context).unfocus();
              setState(() => _pickingDateTime = true);
            },
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('edit_debt_record_remark_input'),
            controller: _remarkCtrl,
            enabled: !_submitting,
            decoration: const InputDecoration(labelText: '备注'),
          ),
          if (_dialogError != null) ...[
            const SizedBox(height: 8),
            Text(
              _dialogError!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
      actions: [
        TallySoftButton(
          onPressed: _submitting ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_edit_debt_record_button'),
          onPressed: _submitting
              ? null
              : () async {
                  setState(() {
                    _submitting = true;
                    _dialogError = null;
                  });
                  try {
                    final amt = isAmountLocked
                        ? Money.minor(_initialMinor, debtCurr)
                        : parseDebtAmount(_amountCtrl.text, currency: debtCurr);
                    Money? explicitFundingAmount;
                    if (crossCurrency &&
                        !showDiscount &&
                        _fundingAmountCtrl.text.trim().isNotEmpty) {
                      explicitFundingAmount = parseDebtAmount(
                        _fundingAmountCtrl.text,
                        currency: fundingCurr,
                      );
                    }
                    final parsedDiscount = showDiscount
                        ? parseDebtAmount(
                            _discountCtrl.text,
                            currency: fundingCurr,
                          )
                        : null;
                    final effectiveDiscount =
                        parsedDiscount != null && !parsedDiscount.isZero
                        ? parsedDiscount
                        : null;
                    final nextOperateDate = _operateDateTime == _initialMinute
                        ? null
                        : _operateDateTime.millisecondsSinceEpoch;
                    final service = await ref.read(debtServiceProvider.future);
                    await service.updateDebtRecord(
                      commandId: widget.ids.forPayload([
                        'edit-rec',
                        widget.rec.recordId,
                        amt.toJson(),
                        explicitFundingAmount?.toJson(),
                        effectiveDiscount?.toJson(),
                        nextOperateDate,
                        _selectedFundingId,
                        _remarkCtrl.text,
                        _uuid.v4(),
                      ]),
                      recordId: widget.rec.recordId,
                      amount: amt,
                      fundingAmount: explicitFundingAmount,
                      discount: effectiveDiscount,
                      operateDate: nextOperateDate,
                      fundingAssetId: _selectedFundingId,
                      remark: _remarkCtrl.text,
                    );
                    await syncDesktopWidgetsBestEffort(ref);
                    if (context.mounted) Navigator.pop(context);
                  } catch (e) {
                    if (mounted) {
                      setState(() {
                        _submitting = false;
                        _dialogError = safeMessage(e);
                      });
                    }
                  }
                },
          child: const Text('保存'),
        ),
      ],
    );
  }
}

String _formatDebtTimestamp(int epochMs) {
  final dt = DateTime.fromMillisecondsSinceEpoch(epochMs);
  return (dt.hour == 0 && dt.minute == 0) ? formatDate(dt) : formatDateTime(dt);
}

void _persistDebtPickerStyles({
  required WidgetRef ref,
  required CommandIds ids,
  required int Function() nextSeq,
  required RecordDatePickerStyle nextDate,
  required RecordTimePickerStyle nextTime,
}) {
  if (!ref.exists(databaseProvider)) return;
  final providerSnapshot = ref.read(diyToolbarConfigProvider).value;
  final serviceFuture = ref.read(billAttachmentServiceProvider.future);
  final seq = nextSeq();
  unawaited(() async {
    try {
      final service = await serviceFuture;
      DiyToolbarConfig base;
      try {
        base = await service.getDiyToolbarConfig();
      } catch (_) {
        base = providerSnapshot ?? DiyToolbarConfig.defaults();
      }
      final updated = base.copyWithStyles(
        datePickerStyle: nextDate,
        timePickerStyle: nextTime,
      );
      await service.saveDiyToolbarConfig(
        commandId: ids.forPayload(['debt-dt-style', seq, updated.toJson()]),
        config: updated,
      );
    } catch (_) {}
  }());
}

String _fundingCurrencyOf({
  required int assetId,
  required List<Asset> fundingAccounts,
  required Map<int, String> accountCurrencies,
  required String fallbackCurrency,
}) {
  if (assetId == noRef) return fallbackCurrency;
  for (final a in fundingAccounts) {
    if (a.id == assetId) {
      return normalizeCurrency(a.currency) ?? baseCurrency;
    }
  }
  return accountCurrencies[assetId] ?? baseCurrency;
}

({String text, bool isError})? _buildRepayDiscountPreview({
  required String principalText,
  required String discountText,
  required String debtCurr,
  required String fundingCurr,
  required RateTable? rates,
}) {
  final Money discount;
  try {
    discount = parseDebtAmount(discountText, currency: fundingCurr);
  } catch (_) {
    return null;
  }
  if (discount.isZero) return null;

  final Money principal;
  try {
    principal = parseDebtAmount(principalText, currency: debtCurr);
  } catch (_) {
    return null;
  }
  if (principal.isZero) {
    return (text: '本金为 0 时无法使用还款优惠', isError: true);
  }

  final BigInt fundingGross;
  if (debtCurr == fundingCurr) {
    fundingGross = principal.storageMinor;
  } else {
    if (rates == null ||
        !rates.hasValidPositiveRate(debtCurr) ||
        !rates.hasValidPositiveRate(fundingCurr)) {
      return null;
    }
    fundingGross = rates.convert(principal.storageMinor, debtCurr, fundingCurr);
  }

  final currPrefix = fundingCurr == baseCurrency ? '¥' : '$fundingCurr ';
  if (discount.storageMinor > fundingGross) {
    return (
      text: '优惠不能大于应付本金（$currPrefix${formatMinor(fundingGross)}）',
      isError: true,
    );
  }
  final actualFunding = fundingGross - discount.storageMinor;
  return (
    text: '资金账户实扣 $currPrefix${formatMinor(actualFunding)}',
    isError: false,
  );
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
