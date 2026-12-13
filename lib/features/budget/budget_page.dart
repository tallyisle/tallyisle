import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../domain/rules/app_settings_rules.dart';
import '../../domain/rules/asset_overview.dart' show RateTable;
import '../../domain/rules/billing_period.dart';
import '../../domain/rules/budget_rules.dart';
import '../../domain/rules/search_filter_rules.dart'
    show
        resolveRecordSearchCurrencyDisplay,
        resolveSearchBaseCurrencyCode,
        resolveSearchBaseCurrencySymbol;
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../common/year_month_picker_dialog.dart';
import '../records/record_detail_page.dart';
import 'budget_providers.dart';
import 'budget_widgets.dart';
import 'special_budget_editor_page.dart';

const _uuid = Uuid();

/// Budget management page (docs/modules/budget.md R1, R4, R6..R8).
class BudgetPage extends ConsumerStatefulWidget {
  const BudgetPage({super.key, this.initialOffset});

  final int? initialOffset;

  @override
  ConsumerState<BudgetPage> createState() => _BudgetPageState();
}

class _BudgetPageState extends ConsumerState<BudgetPage> {
  final _commandIds = CommandIds();
  bool _showArchivedSpecialBudgets = false;

  @override
  void initState() {
    super.initState();
    _scheduleInitialOffsetReset();
  }

  @override
  void didUpdateWidget(covariant BudgetPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialOffset != widget.initialOffset) {
      _scheduleInitialOffsetReset();
    }
  }

  void _scheduleInitialOffsetReset() {
    final targetOffset = widget.initialOffset ?? 0;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (ref.read(budgetOffsetProvider) != targetOffset) {
        ref.read(budgetOffsetProvider.notifier).setOffset(targetOffset);
      }
    });
  }

  Future<(int bookId, String section)> _resolveBookAndSection() async {
    final ledgerQ = await ref.read(queriesProvider.future);
    final budgetQ = await ref.read(budgetQueriesProvider.future);
    final bookId = await ledgerQ.getCurrentBookId();
    final book = await ledgerQ.getBook(bookId);
    final startDay = book?.startDay ?? 1;
    final mode = await budgetQ.getBudgetMode(bookId);
    if (!mounted) return (bookId, '');
    final offset = ref.read(budgetOffsetProvider);
    final now = DateTime.now();
    final BillingPeriod period;
    if (mode == BudgetMode.yearly) {
      final currentYearPeriod = BillingPeriod.containingYear(now, startDay);
      period = BillingPeriod.year(currentYearPeriod.year + offset, startDay);
    } else {
      final currentMonthPeriod = BillingPeriod.containing(now, startDay);
      period = BillingPeriod.starting(
        currentMonthPeriod.year,
        currentMonthPeriod.month + offset,
        startDay,
      );
    }
    return (bookId, mode.sectionFor(period));
  }

  void _showTotalBudgetDialog(
    BuildContext context, {
    Budget? existing,
    BudgetUsage? usage,
  }) {
    final extra = existing != null
        ? BudgetExtra.fromJson(
            existing.extraInfo,
            fallbackAmountMinor: existing.amountMinor,
          )
        : null;

    final controller = TextEditingController(
      text: existing != null ? formatMinor(existing.amountMinor) : '',
    );
    var autoCopy = extra?.autoCopy ?? false;
    var forward = extra?.forward ?? false;

    final pageContext = context;
    showTallyAdaptiveSheetOrDialog<void>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          return TallyModalScaffold(
            title: existing == null ? '设置总预算' : '修改总预算',
            body: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  key: const Key('total_budget_amount_input'),
                  controller: controller,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: '预算金额 (元)',
                    prefixText: '¥ ',
                  ),
                  autofocus: true,
                ),
                const SizedBox(height: 16),
                SwitchListTile(
                  key: const Key('total_budget_acopy_switch'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('自动复制到下期'),
                  subtitle: const Text('新周期无预算时自动沿用'),
                  value: autoCopy,
                  onChanged: (val) => setDialogState(() => autoCopy = val),
                ),
                SwitchListTile(
                  key: const Key('total_budget_forward_switch'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('结余结转'),
                  subtitle: const Text('上期结余或超支自动结转至下期'),
                  value: forward,
                  onChanged: (val) => setDialogState(() => forward = val),
                ),
              ],
            ),
            actions: [
              if (existing != null)
                TextButton(
                  key: const Key('delete_total_budget_button'),
                  style: TextButton.styleFrom(
                    foregroundColor: Theme.of(ctx).colorScheme.error,
                  ),
                  onPressed: () async {
                    Navigator.pop(dialogCtx);
                    if (!pageContext.mounted) return;
                    final confirmed = await confirm(
                      pageContext,
                      title: '删除总预算',
                      message: '确定要删除当期总预算吗？',
                    );
                    if (confirmed && mounted) {
                      final service = await ref.read(
                        budgetServiceProvider.future,
                      );
                      await service.deleteBudget(
                        commandId: _commandIds.forPayload([
                          'del',
                          existing.id,
                          _uuid.v4(),
                        ]),
                        budgetId: existing.id,
                      );
                      await syncDesktopWidgetsBestEffort(ref);
                    }
                  },
                  child: const Text('删除'),
                ),
              TallySoftButton(
                onPressed: () => Navigator.pop(dialogCtx),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const Key('save_total_budget_button'),
                onPressed: () async {
                  final text = controller.text.trim();
                  if (text.isEmpty) return;
                  try {
                    final amountMinor = Money.parse(text).storageMinor;
                    final service = await ref.read(
                      budgetServiceProvider.future,
                    );
                    if (!mounted) return;
                    final (bookId, section) = await _resolveBookAndSection();
                    if (!mounted || section.isEmpty) return;

                    await service.upsertTotalBudget(
                      commandId: _commandIds.forPayload([
                        'total',
                        bookId,
                        section,
                        amountMinor.toString(),
                        autoCopy,
                        forward,
                        _uuid.v4(),
                      ]),
                      bookId: bookId,
                      section: section,
                      amountMinor: amountMinor,
                      autoCopy: autoCopy,
                      forward: forward,
                    );
                    await syncDesktopWidgetsBestEffort(ref);

                    if (dialogCtx.mounted) Navigator.pop(dialogCtx);
                  } catch (e) {
                    if (pageContext.mounted) {
                      ScaffoldMessenger.of(pageContext).showSnackBar(
                        SnackBar(content: Text('保存失败: ${safeMessage(e)}')),
                      );
                    }
                  }
                },
                child: const Text('保存'),
              ),
            ],
          );
        },
      ),
    ).whenComplete(() {
      WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
    });
  }

  void _showCategoryBudgetDialog(
    BuildContext context, {
    required int budgetType,
    CategoryBudgetDetail? existing,
    required List<RecordCategory> availableCategories,
  }) {
    final extra = existing != null
        ? BudgetExtra.fromJson(
            existing.budget.extraInfo,
            fallbackAmountMinor: existing.budget.amountMinor,
          )
        : null;

    final controller = TextEditingController(
      text: existing != null ? formatMinor(existing.budget.amountMinor) : '',
    );
    var selectedCatId =
        existing?.category.id ??
        (availableCategories.isNotEmpty ? availableCategories.first.id : 0);
    var autoCopy = extra?.autoCopy ?? false;
    var forward = extra?.forward ?? false;

    final isExpense = budgetType == BudgetTypeCode.expenseCategory;
    final title = existing == null
        ? (isExpense ? '添加支出分类预算' : '添加储蓄预算')
        : (isExpense ? '修改支出分类预算' : '修改储蓄预算');

    final pageContext = context;
    showTallyAdaptiveSheetOrDialog<void>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          return TallyModalScaffold(
            title: title,
            body: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (existing == null) ...[
                  TallySelectField<int>(
                    key: const Key('category_budget_picker'),
                    label: '选择分类',
                    value: selectedCatId,
                    options: [
                      for (final c in availableCategories)
                        TallySelectOption<int>(
                          value: c.id,
                          label: c.parentCatId != -1 ? '  └ ${c.name}' : c.name,
                        ),
                    ],
                    onChanged: (val) =>
                        setDialogState(() => selectedCatId = val),
                  ),
                  const SizedBox(height: 16),
                ],
                TextField(
                  key: const Key('category_budget_amount_input'),
                  controller: controller,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: InputDecoration(
                    labelText: isExpense ? '预算金额 (元)' : '储蓄目标金额 (元)',
                    prefixText: '¥ ',
                  ),
                  autofocus: true,
                ),
                const SizedBox(height: 16),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('自动复制到下期'),
                  subtitle: const Text('新周期无预算时自动沿用'),
                  value: autoCopy,
                  onChanged: (val) => setDialogState(() => autoCopy = val),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('结余结转'),
                  subtitle: const Text('上期结余或超支自动结转至下期'),
                  value: forward,
                  onChanged: (val) => setDialogState(() => forward = val),
                ),
              ],
            ),
            actions: [
              if (existing != null)
                TextButton(
                  key: const Key('delete_category_budget_button'),
                  style: TextButton.styleFrom(
                    foregroundColor: Theme.of(ctx).colorScheme.error,
                  ),
                  onPressed: () async {
                    Navigator.pop(dialogCtx);
                    if (!pageContext.mounted) return;
                    final confirmed = await confirm(
                      pageContext,
                      title: '删除分类预算',
                      message: '确定要删除此分类预算吗？',
                    );
                    if (confirmed && mounted) {
                      final service = await ref.read(
                        budgetServiceProvider.future,
                      );
                      await service.deleteBudget(
                        commandId: _commandIds.forPayload([
                          'del_cat',
                          existing.budget.id,
                          _uuid.v4(),
                        ]),
                        budgetId: existing.budget.id,
                      );
                      await syncDesktopWidgetsBestEffort(ref);
                    }
                  },
                  child: const Text('删除'),
                ),
              TallySoftButton(
                onPressed: () => Navigator.pop(dialogCtx),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const Key('save_category_budget_button'),
                onPressed: () async {
                  final text = controller.text.trim();
                  if (text.isEmpty || selectedCatId <= 0) return;
                  try {
                    final amountMinor = Money.parse(text).storageMinor;
                    final service = await ref.read(
                      budgetServiceProvider.future,
                    );
                    if (!mounted) return;
                    final (bookId, section) = await _resolveBookAndSection();
                    if (!mounted || section.isEmpty) return;

                    await service.upsertCategoryBudget(
                      commandId: _commandIds.forPayload([
                        'cat_bg',
                        bookId,
                        section,
                        selectedCatId,
                        budgetType,
                        amountMinor.toString(),
                        autoCopy,
                        forward,
                        _uuid.v4(),
                      ]),
                      bookId: bookId,
                      section: section,
                      categoryId: selectedCatId,
                      budgetType: budgetType,
                      amountMinor: amountMinor,
                      autoCopy: autoCopy,
                      forward: forward,
                    );
                    await syncDesktopWidgetsBestEffort(ref);

                    if (dialogCtx.mounted) Navigator.pop(dialogCtx);
                  } catch (e) {
                    if (pageContext.mounted) {
                      ScaffoldMessenger.of(pageContext).showSnackBar(
                        SnackBar(content: Text('保存失败: ${safeMessage(e)}')),
                      );
                    }
                  }
                },
                child: const Text('保存'),
              ),
            ],
          );
        },
      ),
    ).whenComplete(() {
      WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
    });
  }

  void _openSpecialBudgetEditor(
    BuildContext context, {
    required int bookId,
    Budget? existing,
  }) {
    pushDesktopModalOrMaterialRoute<int?>(
      context,
      maxWidth: 560,
      maxHeight: 720,
      barrierDismissible: true,
      child: SpecialBudgetEditorPage(bookId: bookId, existing: existing),
    );
  }

  void _openDrilldown(
    BuildContext context, {
    required String title,
    required List<String> matchedRecordIds,
    required String periodLabel,
    required BigInt amountMinor,
    required BigInt usedMinor,
    required bool isSaving,
    SpecialBudgetRangeKey? customRecordRange,
  }) {
    pushDesktopModalOrMaterialRoute<void>(
      context,
      maxWidth: 680,
      maxHeight: 720,
      barrierDismissible: true,
      child: BudgetDrilldownPage(
        title: title,
        matchedRecordIds: matchedRecordIds,
        periodLabel: periodLabel,
        amountMinor: amountMinor,
        usedMinor: usedMinor,
        isSaving: isSaving,
        customRecordRange: customRecordRange,
      ),
    );
  }

  Widget _buildSpecialBudgetRow(
    BuildContext context,
    SpecialBudgetDetail detail, {
    required ColorScheme colorScheme,
    required Color semanticRed,
    required Color semanticGreen,
  }) {
    final usage = detail.usage;
    final isOver = usage.isOverspent;
    final percent = usage.percent;
    final progress = (percent / 100.0).clamp(0.0, 1.0);
    final String? statusPillLabel = detail.meta.archived
        ? '已归档'
        : (detail.isEnded ? '已结束' : null);

    return Padding(
      key: Key('special_budget_card_${detail.budget.id}'),
      padding: const EdgeInsets.only(top: 4),
      child: ListTile(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        contentPadding: const EdgeInsets.symmetric(horizontal: 4),
        onTap: () => _openDrilldown(
          context,
          title: '${detail.meta.name}明细',
          matchedRecordIds: usage.matchedRecordIds,
          periodLabel: detail.scopeSummary,
          amountMinor: detail.budget.amountMinor,
          usedMinor: usage.displayUsedMinor,
          isSaving: false,
          customRecordRange: (
            bookId: detail.budget.bookId,
            startMs: detail.rangeStartMs,
            endMs: detail.rangeEndMs,
          ),
        ),
        title: Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      detail.meta.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                  if (statusPillLabel != null) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        statusPillLabel,
                        maxLines: 1,
                        softWrap: false,
                        style: TextStyle(
                          fontSize: 11,
                          height: 1.2,
                          fontWeight: FontWeight.w500,
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 120),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  '¥${formatMinor(detail.budget.amountMinor)}',
                  maxLines: 1,
                ),
              ),
            ),
          ],
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 3),
            Text(
              detail.scopeSummary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: detail.allTagsDeleted
                    ? colorScheme.error
                    : colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: progress,
                minHeight: 6,
                backgroundColor: colorScheme.surfaceContainerHighest,
                valueColor: AlwaysStoppedAnimation<Color>(
                  isOver ? colorScheme.error : colorScheme.primary,
                ),
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        '已用: ${formatCurrencyMinor(usage.displayUsedMinor)} (${percent.toStringAsFixed(1)}%)',
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 12,
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        isOver
                            ? '超支: ¥${formatMinor(-usage.remainingMinor)}'
                            : '剩余: ¥${formatMinor(usage.remainingMinor)}',
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: isOver ? semanticRed : semanticGreen,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
        trailing: IconButton(
          key: Key('edit_special_budget_button_${detail.budget.id}'),
          tooltip: '编辑专项预算',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.more_vert, size: 20),
          onPressed: () => _openSpecialBudgetEditor(
            context,
            bookId: detail.budget.bookId,
            existing: detail.budget,
          ),
        ),
      ),
    );
  }

  Future<void> _pickPeriod(
    BuildContext context, {
    required BudgetMode mode,
    required BillingPeriod period,
    required int startDay,
  }) async {
    final now = DateTime.now();
    if (mode == BudgetMode.yearly) {
      final currentYearPeriod = BillingPeriod.containingYear(now, startDay);
      final pickedYear = await showYearOnlyPickerDialog(
        context,
        initialYear: period.year,
        currentYear: currentYearPeriod.year,
      );
      if (pickedYear == null || !mounted) return;
      final activeYear = BillingPeriod.containingYear(
        DateTime.now(),
        startDay,
      ).year;
      ref
          .read(budgetOffsetProvider.notifier)
          .setOffset(pickedYear - activeYear);
    } else {
      final currentMonthPeriod = BillingPeriod.containing(now, startDay);
      final picked = await showYearMonthPickerDialog(
        context,
        initialYear: period.year,
        initialMonth: period.month,
        currentYear: currentMonthPeriod.year,
        currentMonth: currentMonthPeriod.month,
      );
      if (picked == null || !mounted) return;
      final nowPeriod = BillingPeriod.containing(DateTime.now(), startDay);
      final newOffset =
          (picked.year - nowPeriod.year) * 12 +
          (picked.month - nowPeriod.month);
      ref.read(budgetOffsetProvider.notifier).setOffset(newOffset);
    }
  }

  void _showBudgetDisplaySettingsSheet(BuildContext context) {
    final pageContext = context;
    showTallyAdaptiveSheetOrDialog<void>(
      context: context,
      maxDialogWidth: 440,
      builder: (_) => Consumer(
        builder: (sheetCtx, ref, _) {
          final settingsAsync = ref.watch(appSettingsProvider);
          final settings = settingsAsync.value ?? AppSettings.defaults;
          return TallyModalScaffold(
            title: '预算显示设置',
            body: TallySettingsCard(
              children: [
                TallySwitchRow(
                  switchKey: const Key('setting_show_budget_card_switch'),
                  title: '明细展示本期预算进度',
                  value: settings.showHomeBudgetCard,
                  onChanged: !settingsAsync.hasValue
                      ? null
                      : (val) async {
                          try {
                            final svc = await ref.read(
                              appSettingsServiceProvider.future,
                            );
                            await svc.saveSettings(
                              commandId: _commandIds.forPayload([
                                'budget-home-card',
                                val,
                                _uuid.v4(),
                              ]),
                              settings: settings.copyWith(
                                showHomeBudgetCard: val,
                              ),
                            );
                          } catch (e) {
                            if (pageContext.mounted) {
                              ScaffoldMessenger.of(pageContext).showSnackBar(
                                SnackBar(content: Text(safeMessage(e))),
                              );
                            }
                          }
                        },
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final modeAsync = ref.watch(budgetModeProvider);
    final periodAsync = ref.watch(budgetPeriodProvider);
    final overviewAsync = ref.watch(budgetOverviewProvider);
    final specialOverviewAsync = ref.watch(specialBudgetsOverviewProvider);
    final bookIdAsync = ref.watch(currentBookIdProvider);
    final currentBook = ref.watch(currentBookProvider).value;
    final budgetOffset = ref.watch(budgetOffsetProvider);
    final startDay = currentBook?.startDay ?? 1;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    return Scaffold(
      key: const Key('budget_page'),
      appBar: AppBar(
        automaticallyImplyLeading: !isPopupModal,
        title: const Text('预算管理', maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: buildModalAppBarActions(
          context,
          isModal: isPopupModal,
          actions: [
            modeAsync.when(
              data: (mode) => Padding(
                padding: const EdgeInsets.only(right: 4),
                child: SegmentedButton<BudgetMode>(
                  key: const Key('budget_mode_toggle'),
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                    padding: WidgetStatePropertyAll(
                      EdgeInsets.symmetric(horizontal: 10),
                    ),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  segments: const [
                    ButtonSegment(
                      value: BudgetMode.monthly,
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('月预算', maxLines: 1, softWrap: false),
                      ),
                    ),
                    ButtonSegment(
                      value: BudgetMode.yearly,
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('年预算', maxLines: 1, softWrap: false),
                      ),
                    ),
                  ],
                  selected: {mode},
                  onSelectionChanged: (newSelection) async {
                    final newMode = newSelection.first;
                    final ledgerQ = await ref.read(queriesProvider.future);
                    final bookId =
                        bookIdAsync.value ?? await ledgerQ.getCurrentBookId();
                    if (!mounted) return;
                    final service = await ref.read(
                      budgetServiceProvider.future,
                    );
                    await service.setBudgetMode(
                      commandId: _commandIds.forPayload([
                        'set_mode',
                        bookId,
                        newMode.value,
                        _uuid.v4(),
                      ]),
                      bookId: bookId,
                      mode: newMode,
                    );
                    if (!mounted) return;
                    ref.read(budgetOffsetProvider.notifier).reset();
                  },
                ),
              ),
              loading: () => const SizedBox.shrink(),
              error: (_, __) => const SizedBox.shrink(),
            ),
            TallyAppBarIconButton(
              key: const Key('budget_display_settings_button'),
              tooltip: '预算显示设置',
              icon: const Icon(Icons.tune_rounded),
              onPressed: () => _showBudgetDisplaySettingsSheet(context),
            ),
            if (!isPopupModal)
              const SizedBox(width: kTallyAppBarActionsTrailingGap),
          ],
        ),
      ),
      body: Column(
        children: [
          // Period navigation bar
          periodAsync.when(
            data: (period) {
              final mode = modeAsync.value ?? BudgetMode.monthly;
              final periodText = mode == BudgetMode.yearly
                  ? '${period.year} 年'
                  : '${period.year} 年 ${period.month} 月';
              final theme = Theme.of(context);

              final periodRow = Row(
                children: [
                  IconButton(
                    key: const Key('budget_period_prev'),
                    icon: const Icon(Icons.chevron_left),
                    onPressed: () =>
                        ref.read(budgetOffsetProvider.notifier).previous(),
                  ),
                  Expanded(
                    child: Center(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: InkWell(
                              key: const Key('budget-period-picker-trigger'),
                              borderRadius: BorderRadius.circular(8),
                              onTap: () => _pickPeriod(
                                context,
                                mode: mode,
                                period: period,
                                startDay: startDay,
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 4,
                                ),
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    periodText,
                                    key: const Key('budget_period_title'),
                                    maxLines: 1,
                                    style: theme.textTheme.titleMedium
                                        ?.copyWith(fontWeight: FontWeight.bold),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          if (budgetOffset != 0) ...[
                            const SizedBox(width: 6),
                            PeriodResetPill(
                              key: const Key('budget_period_reset'),
                              label: mode == BudgetMode.yearly ? '回本年' : '回本月',
                              onTap: () => ref
                                  .read(budgetOffsetProvider.notifier)
                                  .reset(),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  IconButton(
                    key: const Key('budget_period_next'),
                    icon: const Icon(Icons.chevron_right),
                    onPressed: () =>
                        ref.read(budgetOffsetProvider.notifier).next(),
                  ),
                ],
              );

              final periodBar = Padding(
                key: const Key('budget_period_bar'),
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
                child: periodRow,
              );
              return isDesktop
                  ? Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 880),
                        child: periodBar,
                      ),
                    )
                  : periodBar;
            },
            loading: () => const LinearProgressIndicator(),
            error: (e, _) => Center(child: Text('账期错误: ${safeMessage(e)}')),
          ),

          // Main list
          Expanded(
            child: overviewAsync.when(
              loading: () => const Loading(),
              error: (e, _) => ErrorView(e),
              data: (overview) {
                final theme = Theme.of(context);
                final colorScheme = theme.colorScheme;
                final isDark = theme.brightness == Brightness.dark;
                final semanticRed = isDark
                    ? Colors.red.shade300
                    : Colors.red.shade700;
                final semanticGreen = isDark
                    ? Colors.green.shade300
                    : Colors.green.shade700;
                final semanticTeal = isDark
                    ? Colors.teal.shade300
                    : Colors.teal.shade700;
                final savingFill = isDark
                    ? Colors.teal.shade300
                    : Colors.teal.shade600;
                final sectionColor = isDark
                    ? colorScheme.surfaceContainerLow
                    : Color.lerp(
                        colorScheme.surfaceContainerLow,
                        colorScheme.surfaceContainer,
                        0.55,
                      )!;

                final allCategoriesAsync = ref.watch(
                  categoriesProvider(bookIdAsync.value ?? 1),
                );
                final allCategories = allCategoriesAsync.value ?? [];

                final expenseCategories = allCategories
                    .where((c) => c.type == 0 && !c.isHide)
                    .toList();
                final savingCategories = allCategories
                    .where((c) => c.type == 1 && !c.isHide)
                    .toList();

                final periodLabel = overview.mode == BudgetMode.yearly
                    ? '${overview.period.year}年'
                    : '${overview.period.year}年${overview.period.month}月';

                final mainList = ListView(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  children: [
                    // 1. Total budget section (single-layer 16dp tonal card)
                    BudgetSummaryCard(
                      margin: const EdgeInsets.fromLTRB(16, 6, 16, 6),
                      color: sectionColor,
                      emptyActionKey: const Key('set_total_budget_button'),
                      populatedAction: overview.totalBudget != null
                          ? IconButton(
                              key: const Key('edit_total_budget_button'),
                              tooltip: '修改总预算',
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints.tightFor(
                                width: 32,
                                height: 32,
                              ),
                              padding: EdgeInsets.zero,
                              icon: const Icon(Icons.edit_outlined, size: 20),
                              onPressed: () => _showTotalBudgetDialog(
                                context,
                                existing: overview.totalBudget,
                                usage: overview.totalUsage,
                              ),
                            )
                          : null,
                      onTap: () {
                        if (overview.totalBudget != null &&
                            overview.totalUsage != null) {
                          _openDrilldown(
                            context,
                            title: '总预算明细',
                            matchedRecordIds:
                                overview.totalUsage!.matchedRecordIds,
                            periodLabel: periodLabel,
                            amountMinor: overview.totalBudget!.amountMinor,
                            usedMinor: overview.totalUsage!.displayUsedMinor,
                            isSaving: false,
                          );
                        } else {
                          _showTotalBudgetDialog(context);
                        }
                      },
                    ),

                    // 2. Expense category budgets
                    Card(
                      elevation: 0,
                      surfaceTintColor: Colors.transparent,
                      clipBehavior: Clip.antiAlias,
                      color: sectionColor,
                      margin: const EdgeInsets.fromLTRB(16, 6, 16, 6),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                              ),
                              child: Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Flexible(
                                    child: Text(
                                      '支出分类预算',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.titleMedium
                                          ?.copyWith(
                                            fontWeight: FontWeight.bold,
                                          ),
                                    ),
                                  ),
                                  TextButton.icon(
                                    key: const Key('add_expense_budget_button'),
                                    onPressed: () => _showCategoryBudgetDialog(
                                      context,
                                      budgetType:
                                          BudgetTypeCode.expenseCategory,
                                      availableCategories: expenseCategories,
                                    ),
                                    icon: const Icon(Icons.add, size: 18),
                                    label: const Text('添加'),
                                  ),
                                ],
                              ),
                            ),
                            if (overview.expenseCategoryBudgets.isEmpty)
                              Padding(
                                padding: const EdgeInsets.all(24),
                                child: Center(
                                  child: Text(
                                    '暂无支出分类预算',
                                    style: TextStyle(
                                      color: colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              )
                            else
                              ...overview.expenseCategoryBudgets.map((detail) {
                                final usage = detail.usage;
                                final isOver = usage.isOverspent;
                                final percent = usage.percent;
                                final progress = (percent / 100.0).clamp(
                                  0.0,
                                  1.0,
                                );

                                return Padding(
                                  key: Key(
                                    'category_budget_card_${detail.category.id}',
                                  ),
                                  padding: const EdgeInsets.only(top: 4),
                                  child: ListTile(
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                    ),
                                    onTap: () => _openDrilldown(
                                      context,
                                      title: '${detail.category.name}支出明细',
                                      matchedRecordIds: usage.matchedRecordIds,
                                      periodLabel: periodLabel,
                                      amountMinor: detail.budget.amountMinor,
                                      usedMinor: usage.displayUsedMinor,
                                      isSaving: false,
                                    ),
                                    title: Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            detail.parentCategory != null
                                                ? '${detail.parentCategory!.name} / ${detail.category.name}'
                                                : detail.category.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        ConstrainedBox(
                                          constraints: const BoxConstraints(
                                            maxWidth: 120,
                                          ),
                                          child: FittedBox(
                                            fit: BoxFit.scaleDown,
                                            alignment: Alignment.centerRight,
                                            child: Text(
                                              '¥${formatMinor(detail.budget.amountMinor)}',
                                              maxLines: 1,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    subtitle: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        const SizedBox(height: 6),
                                        ClipRRect(
                                          borderRadius: BorderRadius.circular(
                                            3,
                                          ),
                                          child: LinearProgressIndicator(
                                            value: progress,
                                            minHeight: 6,
                                            backgroundColor: colorScheme
                                                .surfaceContainerHighest,
                                            valueColor:
                                                AlwaysStoppedAnimation<Color>(
                                                  isOver
                                                      ? colorScheme.error
                                                      : colorScheme.primary,
                                                ),
                                          ),
                                        ),
                                        const SizedBox(height: 6),
                                        Row(
                                          children: [
                                            Expanded(
                                              child: Align(
                                                alignment: Alignment.centerLeft,
                                                child: FittedBox(
                                                  fit: BoxFit.scaleDown,
                                                  child: Text(
                                                    '已用: ${formatCurrencyMinor(usage.displayUsedMinor)} (${percent.toStringAsFixed(1)}%)',
                                                    maxLines: 1,
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      color: colorScheme
                                                          .onSurfaceVariant,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Flexible(
                                              child: Align(
                                                alignment:
                                                    Alignment.centerRight,
                                                child: FittedBox(
                                                  fit: BoxFit.scaleDown,
                                                  child: Text(
                                                    isOver
                                                        ? '超支: ¥${formatMinor(-usage.remainingMinor)}'
                                                        : '剩余: ¥${formatMinor(usage.remainingMinor)}',
                                                    maxLines: 1,
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      fontWeight:
                                                          FontWeight.w500,
                                                      color: isOver
                                                          ? semanticRed
                                                          : semanticGreen,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                    trailing: IconButton(
                                      visualDensity: VisualDensity.compact,
                                      icon: const Icon(
                                        Icons.more_vert,
                                        size: 20,
                                      ),
                                      onPressed: () =>
                                          _showCategoryBudgetDialog(
                                            context,
                                            budgetType:
                                                BudgetTypeCode.expenseCategory,
                                            existing: detail,
                                            availableCategories:
                                                expenseCategories,
                                          ),
                                    ),
                                  ),
                                );
                              }),
                          ],
                        ),
                      ),
                    ),

                    // 3. Saving category budgets
                    Card(
                      elevation: 0,
                      surfaceTintColor: Colors.transparent,
                      clipBehavior: Clip.antiAlias,
                      color: sectionColor,
                      margin: const EdgeInsets.fromLTRB(16, 6, 16, 6),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                              ),
                              child: Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Flexible(
                                    child: Text(
                                      '储蓄分类预算',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.titleMedium
                                          ?.copyWith(
                                            fontWeight: FontWeight.bold,
                                          ),
                                    ),
                                  ),
                                  TextButton.icon(
                                    key: const Key('add_saving_budget_button'),
                                    onPressed: () => _showCategoryBudgetDialog(
                                      context,
                                      budgetType: BudgetTypeCode.savingCategory,
                                      availableCategories: savingCategories,
                                    ),
                                    icon: const Icon(Icons.add, size: 18),
                                    label: const Text('添加'),
                                  ),
                                ],
                              ),
                            ),
                            if (overview.savingCategoryBudgets.isEmpty)
                              Padding(
                                padding: const EdgeInsets.all(24),
                                child: Center(
                                  child: Text(
                                    '暂无储蓄分类预算',
                                    style: TextStyle(
                                      color: colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              )
                            else
                              ...overview.savingCategoryBudgets.map((detail) {
                                final usage = detail.usage;
                                final percent = usage.percent;
                                final progress = (percent / 100.0).clamp(
                                  0.0,
                                  1.0,
                                );
                                final isReached =
                                    usage.remainingMinor <= BigInt.zero;

                                return Padding(
                                  key: Key(
                                    'saving_budget_card_${detail.category.id}',
                                  ),
                                  padding: const EdgeInsets.only(top: 4),
                                  child: ListTile(
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                    ),
                                    onTap: () => _openDrilldown(
                                      context,
                                      title: '${detail.category.name}储蓄明细',
                                      matchedRecordIds: usage.matchedRecordIds,
                                      periodLabel: periodLabel,
                                      amountMinor: detail.budget.amountMinor,
                                      usedMinor: usage.displayUsedMinor,
                                      isSaving: true,
                                    ),
                                    title: Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            detail.parentCategory != null
                                                ? '${detail.parentCategory!.name} / ${detail.category.name}'
                                                : detail.category.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        ConstrainedBox(
                                          constraints: const BoxConstraints(
                                            maxWidth: 136,
                                          ),
                                          child: FittedBox(
                                            fit: BoxFit.scaleDown,
                                            alignment: Alignment.centerRight,
                                            child: Text(
                                              '目标: ¥${formatMinor(detail.budget.amountMinor)}',
                                              maxLines: 1,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    subtitle: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        const SizedBox(height: 6),
                                        ClipRRect(
                                          borderRadius: BorderRadius.circular(
                                            3,
                                          ),
                                          child: LinearProgressIndicator(
                                            value: progress,
                                            minHeight: 6,
                                            backgroundColor: colorScheme
                                                .surfaceContainerHighest,
                                            valueColor:
                                                AlwaysStoppedAnimation<Color>(
                                                  savingFill,
                                                ),
                                          ),
                                        ),
                                        const SizedBox(height: 6),
                                        Row(
                                          children: [
                                            Expanded(
                                              child: Align(
                                                alignment: Alignment.centerLeft,
                                                child: FittedBox(
                                                  fit: BoxFit.scaleDown,
                                                  child: Text(
                                                    '已存: ${formatCurrencyMinor(usage.displayUsedMinor)} (${percent.toStringAsFixed(1)}%)',
                                                    maxLines: 1,
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      color: colorScheme
                                                          .onSurfaceVariant,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Flexible(
                                              child: Align(
                                                alignment:
                                                    Alignment.centerRight,
                                                child: FittedBox(
                                                  fit: BoxFit.scaleDown,
                                                  child: Text(
                                                    isReached
                                                        ? '已达成目标'
                                                        : '待存: ${formatCurrencyMinor(usage.remainingMinor)}',
                                                    maxLines: 1,
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      fontWeight:
                                                          FontWeight.w500,
                                                      color: isReached
                                                          ? semanticTeal
                                                          : colorScheme
                                                                .onSurfaceVariant,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                    trailing: IconButton(
                                      visualDensity: VisualDensity.compact,
                                      icon: const Icon(
                                        Icons.more_vert,
                                        size: 20,
                                      ),
                                      onPressed: () =>
                                          _showCategoryBudgetDialog(
                                            context,
                                            budgetType:
                                                BudgetTypeCode.savingCategory,
                                            existing: detail,
                                            availableCategories:
                                                savingCategories,
                                          ),
                                    ),
                                  ),
                                );
                              }),
                          ],
                        ),
                      ),
                    ),

                    // 4. Special budgets (project / trip, independent of monthly/yearly offset)
                    Card(
                      key: const Key('special_budget_section_card'),
                      elevation: 0,
                      surfaceTintColor: Colors.transparent,
                      clipBehavior: Clip.antiAlias,
                      color: sectionColor,
                      margin: const EdgeInsets.fromLTRB(16, 6, 16, 6),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                              ),
                              child: Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Flexible(
                                    child: Text(
                                      '专项预算',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.titleMedium
                                          ?.copyWith(
                                            fontWeight: FontWeight.bold,
                                          ),
                                    ),
                                  ),
                                  TextButton.icon(
                                    key: const Key('add_special_budget_button'),
                                    onPressed: () async {
                                      final resolvedBookId =
                                          bookIdAsync.value ??
                                          await (await ref.read(
                                            queriesProvider.future,
                                          )).getCurrentBookId();
                                      if (!context.mounted) return;
                                      _openSpecialBudgetEditor(
                                        context,
                                        bookId: resolvedBookId,
                                      );
                                    },
                                    icon: const Icon(Icons.add, size: 18),
                                    label: const Text('添加'),
                                  ),
                                ],
                              ),
                            ),
                            specialOverviewAsync.when(
                              loading: () => const Padding(
                                padding: EdgeInsets.all(24),
                                child: Center(
                                  child: SizedBox(
                                    width: 20,
                                    height: 20,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  ),
                                ),
                              ),
                              error: (e, _) => Padding(
                                padding: const EdgeInsets.all(16),
                                child: Text(
                                  safeMessage(e),
                                  style: TextStyle(color: colorScheme.error),
                                ),
                              ),
                              data: (specialOverview) {
                                final activeItems = specialOverview.activeItems;
                                final archivedItems =
                                    specialOverview.archivedItems;
                                final showArchived =
                                    _showArchivedSpecialBudgets &&
                                    archivedItems.isNotEmpty;

                                if (activeItems.isEmpty &&
                                    archivedItems.isEmpty) {
                                  return Padding(
                                    padding: const EdgeInsets.all(24),
                                    child: Center(
                                      child: Text(
                                        '暂无专项预算',
                                        style: TextStyle(
                                          color: colorScheme.onSurfaceVariant,
                                        ),
                                      ),
                                    ),
                                  );
                                }

                                return Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (activeItems.isEmpty && !showArchived)
                                      Padding(
                                        padding: const EdgeInsets.fromLTRB(
                                          16,
                                          20,
                                          16,
                                          8,
                                        ),
                                        child: Center(
                                          child: Text(
                                            '暂无进行中的专项预算',
                                            style: TextStyle(
                                              color:
                                                  colorScheme.onSurfaceVariant,
                                            ),
                                          ),
                                        ),
                                      ),
                                    for (final item in activeItems)
                                      _buildSpecialBudgetRow(
                                        context,
                                        item,
                                        colorScheme: colorScheme,
                                        semanticRed: semanticRed,
                                        semanticGreen: semanticGreen,
                                      ),
                                    if (showArchived)
                                      for (final item in archivedItems)
                                        _buildSpecialBudgetRow(
                                          context,
                                          item,
                                          colorScheme: colorScheme,
                                          semanticRed: semanticRed,
                                          semanticGreen: semanticGreen,
                                        ),
                                    if (archivedItems.isNotEmpty)
                                      Padding(
                                        padding: const EdgeInsets.only(top: 6),
                                        child: Center(
                                          child: TextButton(
                                            key: const Key(
                                              'toggle_archived_special_budgets_button',
                                            ),
                                            onPressed: () => setState(
                                              () =>
                                                  _showArchivedSpecialBudgets =
                                                      !showArchived,
                                            ),
                                            child: Text(
                                              showArchived
                                                  ? '收起已归档'
                                                  : '查看已归档 (${archivedItems.length})',
                                            ),
                                          ),
                                        ),
                                      ),
                                  ],
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 24),
                  ],
                );
                if (!isDesktop) return mainList;
                return Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 880),
                    child: mainList,
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Drilldown list of bills contributing to a budget (docs/modules/budget.md R3).
class BudgetDrilldownPage extends ConsumerWidget {
  const BudgetDrilldownPage({
    super.key,
    required this.title,
    required this.matchedRecordIds,
    required this.periodLabel,
    required this.amountMinor,
    required this.usedMinor,
    this.isSaving = false,
    this.onRecordTap,
    this.customRecordRange,
  });

  final String title;
  final List<String> matchedRecordIds;
  final String periodLabel;
  final BigInt amountMinor;
  final BigInt usedMinor;
  final bool isSaving;
  final void Function(String recordId)? onRecordTap;
  final SpecialBudgetRangeKey? customRecordRange;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final rangeKey = customRecordRange;
    final periodRecordsAsync = rangeKey != null
        ? ref.watch(specialBudgetRangeRecordsProvider(rangeKey))
        : ref.watch(budgetPeriodRecordsProvider);
    final bookIdAsync = ref.watch(currentBookIdProvider);
    final categoriesAsync = ref.watch(
      categoriesProvider(rangeKey?.bookId ?? bookIdAsync.value ?? 1),
    );
    final assets = (ref.exists(databaseProvider) || ref.exists(assetsProvider))
        ? (ref.watch(assetsProvider).value ?? const <Asset>[])
        : const <Asset>[];
    final currencies =
        (ref.exists(databaseProvider) || ref.exists(currenciesProvider))
        ? (ref.watch(currenciesProvider).value ?? const <Currency>[])
        : const <Currency>[];
    final assetCurrenciesById = <int, String?>{
      for (final a in assets) a.id: a.currency,
    };
    final rates = RateTable.usable([
      for (final c in currencies) (code: c.code, rateToAnchor: c.rateToAnchor),
    ]);
    final currencyMetas = [
      for (final c in currencies)
        (code: c.code, symbol: c.symbol, anchorCode: c.anchorCode),
    ];
    final baseCode = resolveSearchBaseCurrencyCode(currencyMetas);
    final baseSym = resolveSearchBaseCurrencySymbol(currencyMetas, baseCode);

    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final semanticTeal = isDark ? Colors.teal.shade300 : Colors.teal.shade700;
    final cardColor = isDark
        ? colorScheme.surfaceContainerLow
        : Color.lerp(
            colorScheme.surfaceContainerLow,
            colorScheme.surfaceContainer,
            0.55,
          )!;
    final isPopupModal = isCenteredModalPopupRoute(context);

    return Scaffold(
      key: const Key('budget_drilldown_page'),
      appBar: AppBar(
        automaticallyImplyLeading: !isPopupModal,
        title: Text(title),
        actions: buildModalAppBarActions(context, isModal: isPopupModal),
      ),
      body: Column(
        children: [
          // Header summary card
          Card(
            elevation: 0,
            surfaceTintColor: Colors.transparent,
            clipBehavior: Clip.antiAlias,
            color: cardColor,
            margin: const EdgeInsets.fromLTRB(16, 8, 16, 6),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          periodLabel,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 4),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            isSaving
                                ? '已存 ${formatCurrencyMinor(usedMinor)} / 目标 ${formatCurrencyMinor(amountMinor)}'
                                : '已用 ${formatCurrencyMinor(usedMinor)} / 预算 ${formatCurrencyMinor(amountMinor)}',
                            maxLines: 1,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  Text(
                    '共 ${matchedRecordIds.length} 笔',
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 14,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),

          // Bill records list
          Expanded(
            child: periodRecordsAsync.when(
              loading: () => const Loading(),
              error: (e, _) => ErrorView(e),
              data: (records) {
                final categoryMap = {
                  for (final c in categoriesAsync.value ?? <RecordCategory>[])
                    c.id: c,
                };

                final matchedSet = matchedRecordIds.toSet();
                final bills = records
                    .where((r) => matchedSet.contains(r.recordId))
                    .toList();

                if (bills.isEmpty) {
                  return Center(
                    child: Text(
                      '暂无计入此预算的账单',
                      style: TextStyle(color: colorScheme.onSurfaceVariant),
                    ),
                  );
                }

                Widget buildBillTile(LedgerRecord r) {
                  final cat = categoryMap[r.recordCatId];
                  final date = DateTime.fromMillisecondsSinceEpoch(
                    r.recordTime,
                  );
                  final disp = resolveRecordSearchCurrencyDisplay(
                    type: r.type,
                    subType: r.subType,
                    moneyMinor: r.moneyMinor,
                    discountMinor: r.discountMinor,
                    extraInfo: r.extraInfo,
                    assetId: r.assetId,
                    fromAssetId: r.fromAssetId,
                    toAssetId: r.toAssetId,
                    assetCurrenciesById: assetCurrenciesById,
                    rates: rates,
                    baseCode: baseCode,
                  );
                  final negPrefix = r.moneyMinor.isNegative ? '-' : '';
                  final amountText = disp.showBaseEquivalent
                      ? '$negPrefix${disp.bookedCurrency} ${formatMinor(r.moneyMinor.abs())} (≈$baseSym${formatMinor(disp.baseMinor)})'
                      : (r.moneyMinor.isNegative
                            ? '-$baseSym${formatMinor(-r.moneyMinor)}'
                            : '$baseSym${formatMinor(r.moneyMinor)}');
                  return ListTile(
                    key: Key('drilldown_bill_${r.recordId}'),
                    onTap: () {
                      if (onRecordTap != null) {
                        onRecordTap!(r.recordId);
                      } else {
                        pushDesktopModalOrMaterialRoute<void>(
                          context,
                          maxWidth: 560,
                          maxHeight: 740,
                          barrierDismissible: true,
                          child: RecordDetailPage(recordId: r.recordId),
                        );
                      }
                    },
                    title: Row(
                      children: [
                        Flexible(
                          flex: r.remark.isEmpty ? 1 : 0,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: r.remark.isEmpty
                                  ? double.infinity
                                  : 120,
                            ),
                            child: Text(
                              cat?.name ?? '无分类',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                        if (r.remark.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              r.remark,
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: 13,
                                color: colorScheme.onSurfaceVariant,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ] else
                          const Spacer(),
                        const SizedBox(width: 8),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 128),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerRight,
                            child: Text(
                              amountText,
                              maxLines: 1,
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: isSaving ? semanticTeal : null,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    subtitle: Text(
                      formatDateTime(date),
                      style: TextStyle(
                        fontSize: 12,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  );
                }

                return ListView(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 16),
                  children: [
                    Card(
                      elevation: 0,
                      surfaceTintColor: Colors.transparent,
                      clipBehavior: Clip.antiAlias,
                      color: cardColor,
                      margin: EdgeInsets.zero,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Column(
                        children: [for (final r in bills) buildBillTile(r)],
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
