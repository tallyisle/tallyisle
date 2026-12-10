import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart'
    show
        appSettingsProvider,
        assetListDisplayPrefsProvider,
        assetsProvider,
        databaseProvider;
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../domain/model/codes.dart' show AssetStatus;
import '../../domain/rules/savings_plan.dart';
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'savings_editor_page.dart';
import 'savings_page.dart' show SavingsProgressBar;
import 'savings_providers.dart';

const _uuid = Uuid();

/// Detail page for a Savings Plan (docs/modules/savings-plan.md R1..R7).
class SavingsDetailPage extends ConsumerStatefulWidget {
  const SavingsDetailPage({required this.planId, super.key});

  final int planId;

  @override
  ConsumerState<SavingsDetailPage> createState() => _SavingsDetailPageState();
}

class _SavingsDetailPageState extends ConsumerState<SavingsDetailPage> {
  bool _healedOnce = false;

  @override
  void initState() {
    super.initState();
    unawaited(_healSavedMoney());
  }

  Future<void> _healSavedMoney() async {
    if (_healedOnce) return;
    _healedOnce = true;
    try {
      final service = await ref.read(savingsServiceProvider.future);
      await service.healSavedMoney(widget.planId);
    } catch (_) {
      // Non-blocking self-healing on entry.
    }
  }

  Future<void> _openEdit(int planId) async {
    await pushDesktopModalOrMaterialRoute<int>(
      context,
      child: SavingsEditorPage(planId: planId),
    );
  }

  Future<void> _toggleArchive(MoneySavePlan plan) async {
    final targetArchived = plan.status != SavingsPlanStatus.archived;
    final ok = await confirm(
      context,
      title: targetArchived ? '归档存钱计划' : '恢复存钱计划',
      message: targetArchived
          ? '归档后计划移至“已归档”列表并关闭自动存钱，确认归档吗？'
          : '确认将该计划恢复为“进行中”状态吗？',
    );
    if (!ok || !mounted) return;
    try {
      final service = await ref.read(savingsServiceProvider.future);
      await service.setPlanArchived(
        commandId: _uuid.v4(),
        planId: plan.id,
        archived: targetArchived,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _confirmDeletePlan(SavingsPlanDetailView detail) async {
    var deleteLinkedTransfers = false;
    final confirmed = await showTallyAdaptiveSheetOrDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => TallyModalScaffold(
          title: '删除存钱计划',
          body: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('确认删除“${detail.plan.name}”吗？此操作不可撤销。'),
              if (detail.hasAnyLinkedTransfer) ...[
                const SizedBox(height: 12),
                CheckboxListTile(
                  key: const Key('delete_linked_transfers_checkbox'),
                  contentPadding: EdgeInsets.zero,
                  value: deleteLinkedTransfers,
                  onChanged: (val) => setDialogState(
                    () => deleteLinkedTransfers = val ?? false,
                  ),
                  title: const Text('同时删除关联转账流水并回滚账户余额'),
                ),
              ],
            ],
          ),
          actions: [
            TallySoftButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('confirm_delete_plan_button'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('删除'),
            ),
          ],
        ),
      ),
    );

    if (confirmed != true || !mounted) return;
    try {
      final service = await ref.read(savingsServiceProvider.future);
      await service.deletePlan(
        commandId: _uuid.v4(),
        planId: detail.plan.id,
        deleteLinkedTransfers: deleteLinkedTransfers,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (mounted) {
        final route = ModalRoute.of(context);
        if (route != null && route.settings is! Page) {
          await Navigator.of(context).maybePop();
        } else if (GoRouter.maybeOf(context)?.canPop() ?? false) {
          context.pop();
        } else {
          await Navigator.of(context).maybePop();
        }
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _showSlotCheckInDialog(
    SavingsPlanDetailView detail,
    SavingsScheduleSlot slot, {
    required bool masked,
  }) async {
    await showTallyAdaptiveSheetOrDialog<bool>(
      context: context,
      builder: (_) =>
          _SlotCheckInDialog(detail: detail, slot: slot, masked: masked),
    );
  }

  Future<void> _showFreePlanCheckInDialog(
    SavingsPlanDetailView detail, {
    required bool masked,
  }) async {
    await showTallyAdaptiveSheetOrDialog<bool>(
      context: context,
      builder: (_) => _FreePlanCheckInDialog(detail: detail, masked: masked),
    );
  }

  Future<void> _confirmCancelDeposit(MoneySavePlanRecord record) async {
    final confirmed = await showTallyAdaptiveSheetOrDialog<bool>(
      context: context,
      builder: (dialogContext) => TallyModalScaffold(
        title: '取消存入',
        body: const Text('取消后将扣减已存金额；若关联了未删除的转账流水，将同步删除并回滚账户余额。'),
        actions: [
          TallySoftButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('返回'),
          ),
          FilledButton(
            key: const Key('confirm_cancel_deposit_button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认取消'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final service = await ref.read(savingsServiceProvider.future);
      await service.cancelDeposit(
        commandId: _uuid.v4(),
        planRecordId: record.id,
      );
      await syncDesktopWidgetsBestEffort(ref);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);
    final hasDbScope = ref.exists(databaseProvider);
    final rawHideGlobal = watchHideAssetMoney(ref);
    final hiddenAssetIds = watchAssetListDisplayPrefs(ref).hiddenAmountAssetIds;
    final assetsAsync = ref.watch(assetsProvider);
    final privacyPending =
        hasDbScope &&
        ((!assetsAsync.hasValue && !assetsAsync.hasError) ||
            (ref.exists(appSettingsProvider) &&
                !ref.watch(appSettingsProvider).hasValue &&
                !ref.watch(appSettingsProvider).hasError) ||
            (ref.exists(assetListDisplayPrefsProvider) &&
                !ref.watch(assetListDisplayPrefsProvider).hasValue &&
                !ref.watch(assetListDisplayPrefsProvider).hasError));
    final hideGlobal = rawHideGlobal || privacyPending;
    final assets = assetsAsync.value ?? const <Asset>[];
    final hiddenStatusIds = <int>{
      for (final a in assets)
        if (a.status == AssetStatus.hidden) a.id,
    };
    final detailAsync = ref.watch(savingsDetailViewProvider(widget.planId));

    return detailAsync.when(
      loading: () => isDesktop
          ? DesktopModalEscapeScope(
              enabled: isPopupModal,
              child: Scaffold(
                appBar: AppBar(
                  automaticallyImplyLeading: !isPopupModal,
                  scrolledUnderElevation: 0,
                  title: const Text('存钱详情'),
                  actions: buildModalAppBarActions(
                    context,
                    isModal: isPopupModal,
                  ),
                ),
                body: const Loading(),
              ),
            )
          : const Scaffold(body: Loading()),
      error: (e, _) => DesktopModalEscapeScope(
        enabled: isPopupModal,
        child: Scaffold(
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: const Text('存钱详情'),
            actions: buildModalAppBarActions(context, isModal: isPopupModal),
          ),
          body: ErrorView(e),
        ),
      ),
      data: (detail) {
        if (detail == null) {
          return DesktopModalEscapeScope(
            enabled: isPopupModal,
            child: Scaffold(
              appBar: AppBar(
                automaticallyImplyLeading: !isPopupModal,
                scrolledUnderElevation: isDesktop ? 0 : null,
                title: const Text('存钱详情'),
                actions: buildModalAppBarActions(
                  context,
                  isModal: isPopupModal,
                ),
              ),
              body: const Center(child: Text('存钱计划已删除')),
            ),
          );
        }
        final plan = detail.plan;
        final masked = isSavingsPlanAmountMasked(
          plan,
          hideGlobal: hideGlobal,
          hiddenAmountAssetIds: hiddenAssetIds,
          hiddenStatusAssetIds: hiddenStatusIds,
          historicalPlanAssetIds: detail.historicalAssetIds,
        );
        final isArchived = plan.status == SavingsPlanStatus.archived;
        final today = LocalCalendarDate.fromDateTime(DateTime.now());
        final tip = formatConductTip(
          startDateMs: plan.startDate,
          endDateMs: plan.endDate,
          status: plan.status,
          today: today,
        );
        final permille = clampedProgressPermille(
          plan.savedMoneyMinor,
          plan.planMoneyMinor,
        );
        final percentText = formatProgressPercent(
          plan.savedMoneyMinor,
          plan.planMoneyMinor,
        );

        final list = ListView(
          padding: EdgeInsets.fromLTRB(16, 12, 16, isDesktop ? 24 : 88),
          children: [
            _DetailHeaderCard(
              detail: detail,
              tip: tip,
              permille: masked ? 0 : permille,
              percentText: masked ? '***' : percentText,
              masked: masked,
            ),
            if (detail.lowBalancePause.isPaused) ...[
              const SizedBox(height: 12),
              _LowBalancePauseBanner(detail: detail, masked: masked),
            ],
            const SizedBox(height: 16),
            if (plan.planType == SavingsPlanType.free) ...[
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '存入记录',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  TallySoftButton.icon(
                    key: const Key('free_plan_checkin_button'),
                    compact: true,
                    onPressed: () =>
                        _showFreePlanCheckInDialog(detail, masked: masked),
                    icon: const Icon(Icons.savings_outlined, size: 18),
                    label: const Text('打卡存钱'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (detail.schedule.freePlanRows.isEmpty)
                const TallyEmptyState(
                  icon: Icons.savings_outlined,
                  title: '暂无存入记录',
                  subtitle: '随时通过打卡存钱记录每一笔积蓄',
                  padding: EdgeInsets.symmetric(horizontal: 24, vertical: 32),
                )
              else
                for (final row in detail.schedule.freePlanRows)
                  _FreeRecordTile(
                    row: row,
                    symbol: detail.currencySymbol,
                    masked: masked,
                    hasLiveTransfer:
                        row.record.recordId != null &&
                        detail.liveTransferIds.contains(row.record.recordId),
                    onCancel: () => _confirmCancelDeposit(row.record),
                  ),
            ] else ...[
              Text(
                '存钱排期（共 ${detail.schedule.slots.length} 期）',
                style: Theme.of(
                  context,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              for (final merged in detail.schedule.slots)
                _ScheduleSlotTile(
                  merged: merged,
                  symbol: detail.currencySymbol,
                  masked: masked,
                  onCheckIn: () => _showSlotCheckInDialog(
                    detail,
                    merged.slot,
                    masked: masked,
                  ),
                  onCancel: merged.matchedRecord == null
                      ? null
                      : () => _confirmCancelDeposit(merged.matchedRecord!),
                ),
              if (detail.schedule.outOfScheduleRecords.isNotEmpty) ...[
                const SizedBox(height: 20),
                Card(
                  key: const Key('out_of_schedule_section'),
                  elevation: 0,
                  surfaceTintColor: Colors.transparent,
                  clipBehavior: Clip.antiAlias,
                  color: _tonalCardColor(Theme.of(context)),
                  shape: _tonalCardShape,
                  margin: EdgeInsets.zero,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '排期外历史存入记录（${detail.schedule.outOfScheduleRecords.length} 笔）',
                          style: Theme.of(context).textTheme.titleSmall
                              ?.copyWith(fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '修改起止日期或周期前的历史已存记录，仍计入已存总额，可随时取消存入。',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const SizedBox(height: 8),
                        for (final rec in detail.schedule.outOfScheduleRecords)
                          ListTile(
                            key: Key('out_of_schedule_record_${rec.id}'),
                            contentPadding: EdgeInsets.zero,
                            title: Text(
                              masked
                                  ? '***'
                                  : formatCurrencyMinor(
                                      rec.recordMoneyMinor,
                                      detail.currencySymbol,
                                    ),
                            ),
                            subtitle: Text(
                              '${formatDate(DateTime.fromMillisecondsSinceEpoch(rec.recordDate))}'
                              '${rec.remark.isEmpty ? '' : ' · ${rec.remark}'}',
                            ),
                            trailing: TextButton(
                              key: Key('cancel_out_of_schedule_${rec.id}'),
                              onPressed: () => _confirmCancelDeposit(rec),
                              child: const Text('取消存入'),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ],
        );

        return DesktopModalEscapeScope(
          enabled: isPopupModal,
          child: Scaffold(
            key: const Key('savings_detail_page'),
            appBar: AppBar(
              automaticallyImplyLeading: !isPopupModal,
              scrolledUnderElevation: isDesktop ? 0 : null,
              title: Text(plan.name),
              actions: buildModalAppBarActions(
                context,
                isModal: isPopupModal,
                actions: [
                  IconButton(
                    key: const Key('edit_savings_plan_button'),
                    tooltip: '编辑计划',
                    onPressed: () => _openEdit(plan.id),
                    icon: const Icon(Icons.edit_outlined),
                  ),
                  IconButton(
                    key: const Key('toggle_archive_plan_button'),
                    tooltip: isArchived ? '恢复进行中' : '归档计划',
                    onPressed: () => _toggleArchive(plan),
                    icon: Icon(
                      isArchived
                          ? Icons.unarchive_outlined
                          : Icons.archive_outlined,
                    ),
                  ),
                  IconButton(
                    key: const Key('delete_savings_plan_button'),
                    tooltip: '删除计划',
                    onPressed: () => _confirmDeletePlan(detail),
                    icon: const Icon(Icons.delete_outline),
                  ),
                ],
              ),
            ),
            body: isDesktop
                ? Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 680),
                      child: list,
                    ),
                  )
                : list,
          ),
        );
      },
    );
  }
}

class _SlotCheckInDialog extends ConsumerStatefulWidget {
  const _SlotCheckInDialog({
    required this.detail,
    required this.slot,
    this.masked = false,
  });

  final SavingsPlanDetailView detail;
  final SavingsScheduleSlot slot;
  final bool masked;

  @override
  ConsumerState<_SlotCheckInDialog> createState() => _SlotCheckInDialogState();
}

class _SlotCheckInDialogState extends ConsumerState<_SlotCheckInDialog> {
  late final TextEditingController _amountCtrl;
  final _remarkCtrl = TextEditingController();
  String? _error;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    _amountCtrl = TextEditingController(
      text: widget.masked ? '' : formatMinor(widget.slot.plannedMoneyMinor),
    );
  }

  @override
  void dispose() {
    _amountCtrl.dispose();
    _remarkCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final parsed = Money.parse(
        _amountCtrl.text.trim(),
        rounding: RoundingMode.halfUp,
      );
      if (parsed.units <= BigInt.zero) {
        throw const Failure(FailureCode.validation, '存入金额须大于 0');
      }
      final service = await ref.read(savingsServiceProvider.future);
      final recordTimeMs = widget.slot.date.withWallClockMs(
        DateTime.now().millisecondsSinceEpoch,
      );
      await service.checkIn(
        commandId: _uuid.v4(),
        planId: widget.detail.plan.id,
        amountMinor: parsed.storageMinor,
        recordDateMs: recordTimeMs,
        remark: _remarkCtrl.text.trim(),
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = safeMessage(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return TallyModalScaffold(
      key: const Key('checkin_slot_dialog'),
      title: '第 ${widget.slot.periodNumber} 期打卡（${widget.slot.date.dateKey}）',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_error != null) ...[
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            const SizedBox(height: 8),
          ],
          TextField(
            key: const Key('slot_checkin_amount_input'),
            controller: _amountCtrl,
            enabled: !_submitting,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(
              labelText: '存入金额',
              prefixText: '${widget.detail.currencySymbol} ',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('slot_checkin_remark_input'),
            controller: _remarkCtrl,
            enabled: !_submitting,
            decoration: const InputDecoration(labelText: '备注（可选）'),
          ),
        ],
      ),
      actions: [
        TallySoftButton(
          onPressed: _submitting
              ? null
              : () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_slot_checkin_button'),
          onPressed: _submitting ? null : _submit,
          child: const Text('确认存入'),
        ),
      ],
    );
  }
}

class _FreePlanCheckInDialog extends ConsumerStatefulWidget {
  const _FreePlanCheckInDialog({required this.detail, this.masked = false});

  final SavingsPlanDetailView detail;
  final bool masked;

  @override
  ConsumerState<_FreePlanCheckInDialog> createState() =>
      _FreePlanCheckInDialogState();
}

class _FreePlanCheckInDialogState
    extends ConsumerState<_FreePlanCheckInDialog> {
  final _directCtrl = TextEditingController();
  final _cumulativeCtrl = TextEditingController();
  final _remarkCtrl = TextEditingController();
  bool _cumulativeMode = false;
  String? _error;
  bool _submitting = false;

  @override
  void dispose() {
    _directCtrl.dispose();
    _cumulativeCtrl.dispose();
    _remarkCtrl.dispose();
    super.dispose();
  }

  BigInt? _previewDelta() {
    if (!_cumulativeMode) return null;
    final text = _cumulativeCtrl.text.trim();
    if (text.isEmpty) return null;
    try {
      final target = Money.parse(
        text,
        rounding: RoundingMode.halfUp,
      ).storageMinor;
      return computeFreePlanDeltaMinor(
        currentSavedMinor: widget.detail.plan.savedMoneyMinor,
        targetCumulativeMinor: target,
      );
    } on Failure {
      return null;
    }
  }

  Future<void> _submit() async {
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final service = await ref.read(savingsServiceProvider.future);
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (_cumulativeMode) {
        final target = Money.parse(
          _cumulativeCtrl.text.trim(),
          rounding: RoundingMode.halfUp,
        ).storageMinor;
        await service.checkIn(
          commandId: _uuid.v4(),
          planId: widget.detail.plan.id,
          targetCumulativeMinor: target,
          recordDateMs: nowMs,
          remark: _remarkCtrl.text.trim(),
        );
      } else {
        final direct = Money.parse(
          _directCtrl.text.trim(),
          rounding: RoundingMode.halfUp,
        ).storageMinor;
        await service.checkIn(
          commandId: _uuid.v4(),
          planId: widget.detail.plan.id,
          amountMinor: direct,
          recordDateMs: nowMs,
          remark: _remarkCtrl.text.trim(),
        );
      }
      await syncDesktopWidgetsBestEffort(ref);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = safeMessage(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final delta = _previewDelta();
    final symbol = widget.detail.currencySymbol;
    return TallyModalScaffold(
      key: const Key('free_checkin_dialog'),
      title: '打卡存钱',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_error != null) ...[
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            const SizedBox(height: 8),
          ],
          if (!widget.masked) ...[
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment<bool>(
                    value: false,
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        '按本次金额',
                        key: Key('free_mode_direct'),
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
                        '按累计目标额',
                        key: Key('free_mode_cumulative'),
                        maxLines: 1,
                        softWrap: false,
                      ),
                    ),
                  ),
                ],
                selected: {_cumulativeMode},
                onSelectionChanged: _submitting
                    ? null
                    : (s) => setState(() {
                        _cumulativeMode = s.first;
                        _error = null;
                      }),
              ),
            ),
            const SizedBox(height: 12),
          ],
          if (widget.masked || !_cumulativeMode)
            TextField(
              key: const Key('free_amount_input'),
              controller: _directCtrl,
              enabled: !_submitting,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(
                labelText: '本次存入金额',
                prefixText: '$symbol ',
              ),
            )
          else ...[
            Text(
              '当前已存：${formatCurrencyMinor(widget.detail.plan.savedMoneyMinor, symbol)}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            TextField(
              key: const Key('free_cumulative_input'),
              controller: _cumulativeCtrl,
              enabled: !_submitting,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: '目标累计已存金额',
                prefixText: '$symbol ',
              ),
            ),
            const SizedBox(height: 8),
            Text(
              delta == null
                  ? '请输入大于当前已存的目标累计金额'
                  : '本次反算存入：${formatCurrencyMinor(delta, symbol)}',
              key: const Key('free_backcalc_preview'),
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.bold),
            ),
          ],
          const SizedBox(height: 12),
          TextField(
            key: const Key('free_remark_input'),
            controller: _remarkCtrl,
            enabled: !_submitting,
            decoration: const InputDecoration(labelText: '备注（可选）'),
          ),
        ],
      ),
      actions: [
        TallySoftButton(
          onPressed: _submitting
              ? null
              : () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_free_checkin_button'),
          onPressed: _submitting ? null : _submit,
          child: const Text('确认存入'),
        ),
      ],
    );
  }
}

class _LowBalancePauseBanner extends StatelessWidget {
  const _LowBalancePauseBanner({required this.detail, required this.masked});

  final SavingsPlanDetailView detail;
  final bool masked;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final pause = detail.lowBalancePause;
    final String message;
    if (masked ||
        detail.fromAsset == null ||
        pause.fromBalance == null ||
        pause.requiredFromAmount == null) {
      message = '转出账户余额不足，已暂停自动划转；余额充足后将自动续划，也可手动打卡。';
    } else {
      final fromBalText = formatCurrencyMinor(
        pause.fromBalance!.units,
        detail.fromAssetCurrencySymbol,
      );
      final requiredText = formatCurrencyMinor(
        pause.requiredFromAmount!.units,
        detail.fromAssetCurrencySymbol,
      );
      message =
          '转出账户「${detail.fromAsset!.name}」余额 $fromBalText，不足当期应存 $requiredText，已暂停自动划转；余额充足后将自动续划，也可手动打卡。';
    }

    return Container(
      key: const Key('savings_low_balance_banner'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              Icons.pause_circle_outline_rounded,
              size: 18,
              color: scheme.onErrorContainer,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onErrorContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DetailHeaderCard extends StatelessWidget {
  const _DetailHeaderCard({
    required this.detail,
    required this.tip,
    required this.permille,
    required this.percentText,
    this.masked = false,
  });

  final SavingsPlanDetailView detail;
  final String tip;
  final int permille;
  final String percentText;
  final bool masked;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final plan = detail.plan;
    final symbol = detail.currencySymbol;
    final isArchived = plan.status == SavingsPlanStatus.archived;

    return Card(
      key: const Key('savings_detail_header'),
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
            Row(
              children: [
                Container(
                  key: const Key('savings_detail_status_badge'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: isArchived
                        ? theme.colorScheme.secondaryContainer
                        : theme.colorScheme.primaryContainer,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    isArchived ? '已归档' : '进行中',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: isArchived
                          ? theme.colorScheme.onSecondaryContainer
                          : theme.colorScheme.onPrimaryContainer,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    tip,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                masked
                    ? '***'
                    : formatCurrencyMinor(plan.savedMoneyMinor, symbol),
                key: const Key('savings_detail_saved_text'),
                maxLines: 1,
                softWrap: false,
                style: theme.textTheme.headlineMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              masked
                  ? '目标金额 *** · 进度 ***'
                  : '目标金额 ${formatCurrencyMinor(plan.planMoneyMinor, symbol)} · 进度 $percentText',
              key: const Key('savings_detail_target_text'),
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 12),
            SavingsProgressBar(
              barKey: const Key('savings_detail_progress_bar'),
              permille: permille,
            ),
            if (detail.fromAsset != null || detail.toAsset != null) ...[
              const SizedBox(height: 12),
              Text(
                '账户联动：${detail.fromAsset?.name ?? '未绑定'} → ${detail.toAsset?.name ?? '未绑定'}',
                style: theme.textTheme.bodySmall,
              ),
            ],
            if (plan.remark.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text('备注：${plan.remark}', style: theme.textTheme.bodySmall),
            ],
          ],
        ),
      ),
    );
  }
}

class _ScheduleSlotTile extends StatelessWidget {
  const _ScheduleSlotTile({
    required this.merged,
    required this.symbol,
    this.masked = false,
    required this.onCheckIn,
    required this.onCancel,
  });

  final MergedSavingsSlot<MoneySavePlanRecord> merged;
  final String symbol;
  final bool masked;
  final VoidCallback onCheckIn;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final slot = merged.slot;
    final rec = merged.matchedRecord;
    final displayMinor = rec?.recordMoneyMinor ?? slot.plannedMoneyMinor;

    return Card(
      key: Key('savings_slot_${slot.slotIndex}'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _tonalCardColor(Theme.of(context)),
      shape: _tonalCardShape,
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        contentPadding: EdgeInsets.symmetric(
          horizontal: 12,
          vertical: isDesktop ? 4 : 2,
        ),
        horizontalTitleGap: 10,
        leading: CircleAvatar(
          radius: 16,
          backgroundColor: merged.isSaved
              ? Theme.of(context).colorScheme.primaryContainer
              : Theme.of(context).colorScheme.surfaceContainerHighest,
          child: Icon(
            merged.isSaved ? Icons.check : Icons.schedule,
            size: 16,
            color: merged.isSaved
                ? Theme.of(context).colorScheme.onPrimaryContainer
                : Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        title: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            masked
                ? '第${slot.periodNumber}期 · ***'
                : '第${slot.periodNumber}期 · ${formatCurrencyMinor(displayMinor, symbol)}',
            maxLines: 1,
            softWrap: false,
          ),
        ),
        subtitle: Text(
          '${slot.date.dateKey} · 累计 ${masked ? '***' : formatCurrencyMinor(slot.plannedCumulativeMinor, symbol)}'
          '${rec != null && rec.remark.isNotEmpty ? ' · ${rec.remark}' : ''}',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: merged.isSaved
            ? TextButton(
                key: Key('cancel_slot_deposit_${slot.slotIndex}'),
                style: TextButton.styleFrom(
                  visualDensity: isDesktop ? null : VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                onPressed: onCancel,
                child: const Text('取消存入'),
              )
            : TallySoftButton(
                key: Key('checkin_slot_button_${slot.slotIndex}'),
                compact: true,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                onPressed: onCheckIn,
                child: const Text('打卡'),
              ),
      ),
    );
  }
}

class _FreeRecordTile extends StatelessWidget {
  const _FreeRecordTile({
    required this.row,
    required this.symbol,
    this.masked = false,
    required this.hasLiveTransfer,
    required this.onCancel,
  });

  final FreePlanRecordRow<MoneySavePlanRecord> row;
  final String symbol;
  final bool masked;
  final bool hasLiveTransfer;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final rec = row.record;
    return Card(
      key: Key('free_record_${rec.id}'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _tonalCardColor(Theme.of(context)),
      shape: _tonalCardShape,
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        title: Text(
          masked
              ? '***'
              : (rec.recordMoneyMinor.isNegative
                    ? '-$symbol${formatMinor(-rec.recordMoneyMinor)}'
                    : '+$symbol${formatMinor(rec.recordMoneyMinor)}'),
        ),
        subtitle: Text(
          '${formatDate(DateTime.fromMillisecondsSinceEpoch(rec.recordDate))} · '
          '累计 ${masked ? '***' : formatCurrencyMinor(row.runningCumulativeMinor, symbol)}'
          '${hasLiveTransfer ? ' · 已生成转账' : ''}'
          '${rec.remark.isEmpty ? '' : ' · ${rec.remark}'}',
        ),
        trailing: TextButton(
          key: Key('cancel_free_record_${rec.id}'),
          onPressed: onCancel,
          child: const Text('取消存入'),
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
