import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../data/repo/installment_queries.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/currency_rates.dart' show baseCurrency;
import '../../domain/rules/installment_rules.dart';
import '../../domain/rules/receipt_diy_rules.dart'
    show DiyToolbarConfig, RecordDatePickerStyle;
import '../attachments/attachment_providers.dart'
    show billAttachmentServiceProvider;
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../receipt/receipt_diy_providers.dart' show diyToolbarConfigProvider;
import '../records/record_detail_page.dart';
import '../records/record_editor_page.dart'
    show amountInputFormatters, parseAmount;
import '../records/record_labels.dart' show assetName, categoryName;
import 'installment_editor_page.dart';
import 'installment_page.dart' show InstallmentIntProgressBar;
import 'installment_providers.dart';

/// Installment detail & repayment schedule page (docs/modules/installment.md R1..R6).
class InstallmentDetailPage extends ConsumerStatefulWidget {
  const InstallmentDetailPage({
    super.key,
    required this.installmentId,
    this.onRecordTap,
  });

  final int installmentId;
  final void Function(String recordId)? onRecordTap;

  @override
  ConsumerState<InstallmentDetailPage> createState() =>
      _InstallmentDetailPageState();
}

class _InstallmentDetailPageState extends ConsumerState<InstallmentDetailPage> {
  final _ids = CommandIds();
  bool _busy = false;
  int _actionNonce = 0;

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  String _currencyCodeOf(int assetId) {
    final assets = ref.read(assetsProvider).value ?? const <Asset>[];
    return normalizeCurrency(
          assets.where((a) => a.id == assetId).firstOrNull?.currency,
        ) ??
        baseCurrency;
  }

  Future<void> _postSinglePeriod(
    InstallmentSummaryView summary,
    InstallmentPeriodItem item, {
    required bool isRepost,
  }) async {
    final inst = summary.installment;
    final currCode = _currencyCodeOf(inst.assetId);
    final currPrefix = currCode == baseCurrency ? '¥' : '$currCode ';
    final feeLine = item.feeMinor == BigInt.zero
        ? ''
        : '\n手续费：${_formatInstallmentDetailCurrency(currPrefix, item.feeMinor)}';
    final ok = await showTallyAdaptiveSheetOrDialog<bool>(
      context: context,
      builder: (ctx) => TallyModalScaffold(
        title: isRepost
            ? '补记第 ${item.period} 期账单？'
            : item.period == summary.progress.nextPeriod
            ? '确认本期入账？'
            : '提前入账第 ${item.period} 期？',
        body: Text(
          '分期：${inst.name}（第 ${item.period}/${inst.periods} 期）\n'
          '本金：${_formatInstallmentDetailCurrency(currPrefix, item.principalMinor)}'
          '$feeLine\n'
          '入账后将生成对应账单并更新账户余额。',
        ),
        actions: [
          TallySoftButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('confirm_post_period_button'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认入账'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    final nonce = ++_actionNonce;
    setState(() => _busy = true);
    try {
      final service = await ref.read(installmentServiceProvider.future);
      await service.postPeriod(
        commandId: _ids.forPayload(['post', inst.id, item.period, nonce]),
        installmentId: inst.id,
        period: item.period,
      );
      await syncDesktopWidgetsBestEffort(ref);
      _showSnack('第 ${item.period} 期已入账');
    } catch (e) {
      _showSnack(safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _earlySettle(
    InstallmentSummaryView summary,
    ({
      List<int> effectiveCredited,
      BigInt remainingPrincipalMinor,
      BigInt remainingFeeMinor,
      BigInt remainingTotalMinor,
      bool isFinished,
    })
    effectiveLiability,
  ) async {
    final inst = summary.installment;
    final defaultFeeMinor = effectiveLiability.remainingFeeMinor > BigInt.zero
        ? effectiveLiability.remainingFeeMinor
        : BigInt.zero;

    final currCode = _currencyCodeOf(inst.assetId);
    final settlementFee = await showTallyAdaptiveSheetOrDialog<Money>(
      context: context,
      builder: (_) => _EarlySettleDialog(
        installmentName: inst.name,
        remainingPeriods:
            inst.periods - effectiveLiability.effectiveCredited.length,
        remainingPrincipalMinor: effectiveLiability.remainingPrincipalMinor,
        defaultFeeMinor: defaultFeeMinor,
        currencyCode: currCode,
      ),
    );
    if (settlementFee == null || !mounted) return;

    final nonce = ++_actionNonce;
    setState(() => _busy = true);
    try {
      final service = await ref.read(installmentServiceProvider.future);
      await service.settleEarly(
        commandId: _ids.forPayload([
          'settle-early',
          inst.id,
          settlementFee.toJson(),
          nonce,
        ]),
        installmentId: inst.id,
        settlementFee: settlementFee,
      );
      await syncDesktopWidgetsBestEffort(ref);
      _showSnack('已完成提前结清');
    } catch (e) {
      _showSnack(safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteInstallment(InstallmentDetailView detail) async {
    final inst = detail.summary.installment;
    final hasRecords = detail.allRecords.isNotEmpty;

    final decision =
        await showTallyAdaptiveSheetOrDialog<
          ({bool confirmed, bool deleteRecords})
        >(
          context: context,
          builder: (_) => _DeleteInstallmentDialog(
            installmentName: inst.name,
            liveRecordCount: detail.allRecords.length,
            hasRecords: hasRecords,
          ),
        );
    if (decision == null || !decision.confirmed || !mounted) return;

    final nonce = ++_actionNonce;
    setState(() => _busy = true);
    try {
      final service = await ref.read(installmentServiceProvider.future);
      await service.deleteInstallment(
        commandId: _ids.forPayload([
          'delete',
          inst.id,
          decision.deleteRecords,
          nonce,
        ]),
        installmentId: inst.id,
        deleteGeneratedRecords: decision.deleteRecords,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (mounted) {
        setState(() => _busy = false);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final route = ModalRoute.of(context);
          if (route != null && route.settings is! Page) {
            unawaited(Navigator.of(context).maybePop());
          } else if (GoRouter.maybeOf(context)?.canPop() ?? false) {
            context.pop();
          } else {
            unawaited(Navigator.of(context).maybePop());
          }
        });
        return;
      }
    } catch (e) {
      _showSnack(safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _openRecord(String recordId) {
    if (widget.onRecordTap != null) {
      widget.onRecordTap!(recordId);
      return;
    }
    unawaited(
      pushDesktopModalOrMaterialRoute<void>(
        context,
        child: RecordDetailPage(recordId: recordId),
      ),
    );
  }

  Future<void> _editPeriodOverride(
    InstallmentSummaryView summary,
    InstallmentDetailView detail,
    InstallmentPeriodItem item,
  ) async {
    final inst = summary.installment;
    final livePeriods = <int>{
      for (var p = 1; p <= inst.periods; p++)
        if (detail.recordsForPeriod(p).isNotEmpty) p,
    };
    if (summary.extra.settledEarly ||
        item.isCredited ||
        livePeriods.contains(item.period)) {
      return;
    }
    final currCode = _currencyCodeOf(inst.assetId);
    final outcome =
        await showTallyAdaptiveSheetOrDialog<_PeriodOverrideOutcome>(
          context: context,
          maxDialogWidth: 440,
          builder: (_) => _PeriodOverrideSheet(
            summary: summary,
            item: item,
            livePeriods: livePeriods,
            currencyCode: currCode,
          ),
        );
    if (outcome == null || !mounted) return;

    final nonce = ++_actionNonce;
    setState(() => _busy = true);
    try {
      final service = await ref.read(installmentServiceProvider.future);
      if (outcome.resetSingle) {
        await service.resetPeriodOverride(
          commandId: _ids.forPayload([
            'reset-period-override',
            inst.id,
            item.period,
            nonce,
          ]),
          installmentId: inst.id,
          period: item.period,
        );
        await syncDesktopWidgetsBestEffort(ref);
        _showSnack('第 ${item.period} 期已恢复默认计划');
      } else {
        await service.overridePeriod(
          commandId: _ids.forPayload([
            'override-period',
            inst.id,
            item.period,
            outcome.principal!.toJson(),
            outcome.fee!.toJson(),
            outcome.plannedDateMs,
            nonce,
          ]),
          installmentId: inst.id,
          period: item.period,
          principal: outcome.principal!,
          fee: outcome.fee!,
          plannedDateMs: outcome.plannedDateMs,
        );
        await syncDesktopWidgetsBestEffort(ref);
        _showSnack('已更新第 ${item.period} 期计划');
      }
    } catch (e) {
      _showSnack(safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _resetAllUncreditedOverrides(
    InstallmentSummaryView summary,
  ) async {
    final inst = summary.installment;
    final ok = await showTallyConfirmSheetOrDialog(
      context,
      title: '恢复未入账期次默认计划？',
      message: '所有待入账期次将恢复初始金额与计划日期，已入账的历史期次不会改动。',
      okLabel: '恢复默认',
    );
    if (!ok || !mounted) return;

    final nonce = ++_actionNonce;
    setState(() => _busy = true);
    try {
      final service = await ref.read(installmentServiceProvider.future);
      await service.resetAllUncreditedOverrides(
        commandId: _ids.forPayload(['reset-all-overrides', inst.id, nonce]),
        installmentId: inst.id,
      );
      await syncDesktopWidgetsBestEffort(ref);
      _showSnack('已恢复未入账期次默认计划');
    } catch (e) {
      _showSnack(safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final detailAsync = ref.watch(
      installmentDetailProvider(widget.installmentId),
    );
    final assets = ref.watch(assetsProvider).value ?? const <Asset>[];
    final books = ref.watch(booksProvider).value ?? const <AccountBook>[];
    final allTags = ref.watch(tagsProvider).value ?? const <Tag>[];

    final isPopupModal = isCenteredModalPopupRoute(context);
    final loaded = detailAsync.value;
    final hideAmount = watchIsAssetAmountHidden(
      ref,
      loaded?.summary.installment.assetId,
    );
    final bookId = loaded?.summary.installment.bookId ?? 1;
    final categories =
        ref.watch(categoriesProvider(bookId)).value ?? const <RecordCategory>[];

    return PopScope(
      canPop: !_busy,
      child: DesktopModalEscapeScope(
        enabled: isPopupModal,
        child: Scaffold(
          key: const Key('installment_detail_page'),
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: Text(loaded?.summary.installment.name ?? '分期详情'),
            actions: buildModalAppBarActions(
              context,
              isModal: isPopupModal,
              actions: [
                if (loaded != null) ...[
                  IconButton(
                    key: const Key('edit_installment_button'),
                    tooltip: '编辑分期',
                    onPressed: _busy
                        ? null
                        : () => pushDesktopModalOrMaterialRoute<Object?>(
                            context,
                            child: InstallmentEditorPage(
                              installmentId: loaded.summary.installment.id,
                            ),
                          ),
                    icon: const Icon(Icons.edit_outlined),
                  ),
                  IconButton(
                    key: const Key('delete_installment_button'),
                    tooltip: '删除分期',
                    onPressed: _busy ? null : () => _deleteInstallment(loaded),
                    icon: const Icon(Icons.delete_outline),
                  ),
                ],
              ],
            ),
          ),
          body: asyncBody(detailAsync, (detail) {
            if (detail == null) {
              return const Center(child: Text('分期计划不存在或已删除'));
            }
            final summary = detail.summary;
            final inst = summary.installment;
            final progress = summary.progress;
            final livePeriods = <int>{
              for (var p = 1; p <= inst.periods; p++)
                if (detail.recordsForPeriod(p).isNotEmpty) p,
            };
            final effectiveLiability = computeEffectiveLiveInstallmentLiability(
              installmentId: inst.id,
              principalMinor: inst.principalMinor,
              periods: inst.periods,
              chargeMinor: inst.chargeMinor,
              chargeWay: inst.chargeWay,
              calWay: inst.calWay,
              remainderIn: inst.remainderIn,
              startDateMs: inst.startDate,
              creditedPeriods: progress.creditedPeriods,
              livePeriods: livePeriods,
              extra: summary.extra,
            );
            final nextItem = !summary.isFinished
                ? summary.schedule[progress.nextPeriod - 1]
                : null;
            final hasUncreditedOverrides =
                !summary.extra.settledEarly &&
                summary.schedule.any(
                  (it) =>
                      !it.isCredited &&
                      !livePeriods.contains(it.period) &&
                      it.isOverridden,
                );

            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                  children: [
                    _DetailSummaryCard(
                      summary: summary,
                      effectiveLiability: effectiveLiability,
                      assets: assets,
                      books: books,
                      categories: categories,
                      allTags: allTags,
                      busy: _busy,
                      masked: hideAmount,
                      onPostNext: nextItem == null
                          ? null
                          : () => _postSinglePeriod(
                              summary,
                              nextItem,
                              isRepost: false,
                            ),
                      onEarlySettle:
                          (summary.extra.settledEarly ||
                              effectiveLiability.isFinished)
                          ? null
                          : () => _earlySettle(summary, effectiveLiability),
                    ),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '分期还款计划（${inst.periods} 期）',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.bold),
                          ),
                        ),
                        if (hasUncreditedOverrides)
                          TextButton(
                            key: const Key('reset_all_period_overrides_button'),
                            onPressed: _busy
                                ? null
                                : () => _resetAllUncreditedOverrides(summary),
                            style: TextButton.styleFrom(
                              visualDensity: DesktopAdaptive.isDesktop(context)
                                  ? null
                                  : VisualDensity.compact,
                            ),
                            child: const Text('全部恢复默认'),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    for (final item in summary.schedule)
                      _PeriodScheduleCard(
                        item: item,
                        summary: summary,
                        records: detail.recordsForPeriod(item.period),
                        categories: categories,
                        masked: hideAmount,
                        currencyPrefix:
                            (normalizeCurrency(
                                      assets
                                          .where((a) => a.id == inst.assetId)
                                          .firstOrNull
                                          ?.currency,
                                    ) ??
                                    baseCurrency) ==
                                baseCurrency
                            ? '¥'
                            : '${normalizeCurrency(assets.where((a) => a.id == inst.assetId).firstOrNull?.currency)!} ',
                        busy: _busy,
                        onEditOverride:
                            (!item.isCredited &&
                                !livePeriods.contains(item.period) &&
                                !summary.extra.settledEarly)
                            ? () => _editPeriodOverride(summary, detail, item)
                            : null,
                        onPost: () =>
                            _postSinglePeriod(summary, item, isRepost: false),
                        onRepost: () =>
                            _postSinglePeriod(summary, item, isRepost: true),
                        onRecordTap: _openRecord,
                      ),
                  ],
                ),
              ),
            );
          }),
        ),
      ),
    );
  }
}

class _DetailSummaryCard extends StatelessWidget {
  const _DetailSummaryCard({
    required this.summary,
    required this.effectiveLiability,
    required this.assets,
    required this.books,
    required this.categories,
    required this.allTags,
    required this.busy,
    this.masked = false,
    required this.onPostNext,
    required this.onEarlySettle,
  });

  final InstallmentSummaryView summary;
  final ({
    List<int> effectiveCredited,
    BigInt remainingPrincipalMinor,
    BigInt remainingFeeMinor,
    BigInt remainingTotalMinor,
    bool isFinished,
  })
  effectiveLiability;
  final List<Asset> assets;
  final List<AccountBook> books;
  final List<RecordCategory> categories;
  final List<Tag> allTags;
  final bool busy;
  final bool masked;
  final VoidCallback? onPostNext;
  final VoidCallback? onEarlySettle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final inst = summary.installment;
    final progress = summary.progress;
    final extra = summary.extra;
    final effectiveCreditedCount = effectiveLiability.effectiveCredited.length;
    final effectiveRemainingCount = inst.periods - effectiveCreditedCount;
    final effectiveFinished = effectiveLiability.isFinished;
    final accName = assetName(assets, inst.assetId);
    final currCode =
        normalizeCurrency(
          assets.where((a) => a.id == inst.assetId).firstOrNull?.currency,
        ) ??
        baseCurrency;
    final currPrefix = currCode == baseCurrency ? '¥' : '$currCode ';
    final catText = inst.catId == noRef
        ? '账单分期'
        : categoryName(categories, inst.catId);
    final bookName =
        books.where((b) => b.id == inst.bookId).firstOrNull?.name ?? '默认账本';
    final tagIds = parseInstallmentTags(inst.tags);
    final tagNames = [
      for (final id in tagIds)
        allTags.where((t) => t.tagId == id).firstOrNull?.name ?? id,
    ];

    return Card(
      key: const Key('installment_detail_summary_card'),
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
                Expanded(
                  child: Text(
                    effectiveFinished ? '分期已完结' : '剩余待入账总额',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                Text(
                  extra.settledEarly
                      ? '提前结清'
                      : '$effectiveCreditedCount/${progress.periods} 期',
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                masked
                    ? '***'
                    : (effectiveFinished
                          ? '${currPrefix}0.00'
                          : _formatInstallmentDetailCurrency(
                              currPrefix,
                              effectiveLiability.remainingTotalMinor,
                            )),
                maxLines: 1,
                softWrap: false,
                style: theme.textTheme.headlineMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            const SizedBox(height: 10),
            InstallmentIntProgressBar(
              creditedCount: effectiveCreditedCount,
              remainingCount: effectiveRemainingCount,
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 16,
              runSpacing: 6,
              children: [
                Text(
                  '总本金: ${masked ? '***' : _formatInstallmentDetailCurrency(currPrefix, inst.principalMinor)}',
                ),
                Text(
                  '总手续费: ${masked ? '***' : _formatInstallmentDetailCurrency(currPrefix, inst.chargeMinor)}',
                ),
                Text(
                  '剩余本金: ${masked ? '***' : _formatInstallmentDetailCurrency(currPrefix, effectiveLiability.remainingPrincipalMinor)}',
                ),
                Text(
                  '剩余手续费: ${masked ? '***' : _formatInstallmentDetailCurrency(currPrefix, effectiveLiability.remainingFeeMinor)}',
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              '扣款账户：$accName · 分类：$catText · 账本：$bookName',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 4),
            Text(
              '规则：${InstallmentChargeWay.labelOf(inst.chargeWay)} · '
              '${InstallmentCalWay.labelOf(inst.calWay)} · '
              '余数${InstallmentRemainderIn.labelOf(inst.remainderIn)}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (tagNames.isNotEmpty) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final name in tagNames)
                    Chip(
                      label: Text(name, style: theme.textTheme.labelSmall),
                      visualDensity: DesktopAdaptive.isDesktop(context)
                          ? null
                          : VisualDensity.compact,
                    ),
                ],
              ),
            ],
            if (extra.settledEarly) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Container(
                      key: const Key('early_settled_banner'),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.tertiaryContainer,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        masked
                            ? '已于第 ${extra.settledPeriod ?? '-'} 期提前结清：结清本金 ***，实收结清手续费 ***'
                            : '已于第 ${extra.settledPeriod ?? '-'} 期提前结清：'
                                  '结清本金 ${_formatInstallmentDetailCurrency(currPrefix, extra.settledPrincipalMinor ?? BigInt.zero)}，'
                                  '实收结清手续费 ${_formatInstallmentDetailCurrency(currPrefix, extra.settledFeeMinor ?? BigInt.zero)}'
                                  '${(extra.waivedFeeMinor ?? BigInt.zero) > BigInt.zero ? '（已免除手续费 ${_formatInstallmentDetailCurrency(currPrefix, extra.waivedFeeMinor!)}）' : ''}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onTertiaryContainer,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
            if (!summary.isFinished ||
                (!extra.settledEarly && !effectiveFinished)) ...[
              const SizedBox(height: 14),
              Row(
                children: [
                  if (!summary.isFinished) ...[
                    Expanded(
                      child: TallySoftButton.icon(
                        key: const Key('post_next_period_button'),
                        onPressed: busy ? null : onPostNext,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        icon: const Icon(Icons.playlist_add_check, size: 18),
                        label: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            '本期入账（第${progress.nextPeriod}期）',
                            maxLines: 1,
                            softWrap: false,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                  ],
                  Expanded(
                    child: TallySoftButton.icon(
                      key: const Key('early_settle_button'),
                      onPressed: busy ? null : onEarlySettle,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      icon: const Icon(Icons.done_all, size: 18),
                      label: const FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('提前结清', maxLines: 1, softWrap: false),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PeriodScheduleCard extends StatelessWidget {
  const _PeriodScheduleCard({
    required this.item,
    required this.summary,
    required this.records,
    required this.categories,
    required this.currencyPrefix,
    required this.busy,
    this.masked = false,
    this.onEditOverride,
    required this.onPost,
    required this.onRepost,
    required this.onRecordTap,
  });

  final InstallmentPeriodItem item;
  final InstallmentSummaryView summary;
  final List<LedgerRecord> records;
  final List<RecordCategory> categories;
  final String currencyPrefix;
  final bool busy;
  final bool masked;
  final VoidCallback? onEditOverride;
  final VoidCallback onPost;
  final VoidCallback onRepost;
  final void Function(String recordId) onRecordTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final inst = summary.installment;
    final extra = summary.extra;
    final mergedPeriods = extra.settledMergedPeriods;
    final isMergedEarly =
        item.isCredited &&
        records.isEmpty &&
        extra.settledEarly &&
        extra.settledPeriod != null &&
        (mergedPeriods != null
            ? (item.period != extra.settledPeriod! &&
                  mergedPeriods.contains(item.period))
            : item.period > extra.settledPeriod!);

    final cardBody = Padding(
      padding: const EdgeInsets.all(12),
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
                        '第 ${item.period}/${inst.periods} 期 · '
                        '${formatDate(DateTime.fromMillisecondsSinceEpoch(item.plannedDateMs))}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    if (item.isOverridden) ...[
                      const SizedBox(width: 6),
                      Container(
                        key: Key('period_overridden_badge_${item.period}'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primaryContainer,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          '已调整',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.onPrimaryContainer,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: item.isCredited
                      ? theme.colorScheme.secondaryContainer
                      : theme.colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  item.isCredited ? '已入账' : '待入账',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: item.isCredited
                        ? theme.colorScheme.onSecondaryContainer
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(
                  masked
                      ? (item.feeMinor == BigInt.zero
                            ? '计划本金 ***'
                            : '计划本金 *** + 手续费 ***')
                      : (item.feeMinor == BigInt.zero
                            ? '计划本金 ${_formatInstallmentDetailCurrency(currencyPrefix, item.principalMinor)}'
                            : '计划本金 ${_formatInstallmentDetailCurrency(currencyPrefix, item.principalMinor)} + 手续费 ${_formatInstallmentDetailCurrency(currencyPrefix, item.feeMinor)}'),
                  style: theme.textTheme.bodySmall,
                ),
              ),
              Text(
                masked
                    ? '***'
                    : _formatInstallmentDetailCurrency(
                        currencyPrefix,
                        item.totalMinor,
                      ),
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          if (!item.isCredited) ...[
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                key: Key('post_period_${item.period}'),
                onPressed: busy ? null : onPost,
                icon: const Icon(Icons.check_circle_outline, size: 16),
                label: Text(
                  item.period == summary.progress.nextPeriod ? '本期入账' : '提前入账',
                ),
              ),
            ),
          ] else if (records.isNotEmpty) ...[
            const SizedBox(height: 12),
            for (final r in records)
              ListTile(
                key: Key('posted_record_${r.recordId}'),
                dense: DesktopAdaptive.isDesktop(context) ? null : true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  r.type == RecordType.fee
                      ? Icons.percent
                      : Icons.receipt_long_outlined,
                  size: 18,
                ),
                title: Text(
                  r.type == RecordType.fee
                      ? '分期手续费'
                      : r.recordCatId == noRef
                      ? '分期还款本金'
                      : categoryName(categories, r.recordCatId),
                ),
                subtitle: Text(
                  r.remark.isEmpty
                      ? formatDateTime(
                          DateTime.fromMillisecondsSinceEpoch(r.recordTime),
                        )
                      : '${r.remark} · ${formatDate(DateTime.fromMillisecondsSinceEpoch(r.recordTime))}',
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      masked
                          ? '***'
                          : (r.moneyMinor.isNegative
                                ? '+$currencyPrefix${formatMinor(-r.moneyMinor)}'
                                : '-$currencyPrefix${formatMinor(r.moneyMinor)}'),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const Icon(Icons.chevron_right, size: 18),
                  ],
                ),
                onTap: () => onRecordTap(r.recordId),
              ),
          ] else if (isMergedEarly) ...[
            const SizedBox(height: 6),
            Text(
              '已随第 ${extra.settledPeriod} 期合并提前结清',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ] else ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '关联账单已被手动删除',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
                TextButton(
                  key: Key('repost_period_${item.period}'),
                  onPressed: busy ? null : onRepost,
                  child: const Text('重新补记'),
                ),
              ],
            ),
          ],
        ],
      ),
    );

    return Card(
      key: Key('period_item_${item.period}'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _tonalCardColor(Theme.of(context)),
      shape: _tonalCardShape,
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: onEditOverride != null
          ? InkWell(
              key: Key('period_card_tap_${item.period}'),
              borderRadius: const BorderRadius.all(Radius.circular(16)),
              onTap: busy ? null : onEditOverride,
              child: cardBody,
            )
          : cardBody,
    );
  }
}

typedef _PeriodOverrideOutcome = ({
  bool resetSingle,
  Money? principal,
  Money? fee,
  int plannedDateMs,
});

class _PeriodOverrideSheet extends ConsumerStatefulWidget {
  const _PeriodOverrideSheet({
    required this.summary,
    required this.item,
    required this.livePeriods,
    required this.currencyCode,
  });

  final InstallmentSummaryView summary;
  final InstallmentPeriodItem item;
  final Set<int> livePeriods;
  final String currencyCode;

  @override
  ConsumerState<_PeriodOverrideSheet> createState() =>
      _PeriodOverrideSheetState();
}

final _negativeBaselineAmountFormatters = <TextInputFormatter>[
  FilteringTextInputFormatter.allow(RegExp(r'^-?\d*\.?\d{0,2}')),
];

Money _parsePeriodAmountInput(String text, String currencyCode) {
  final t = text.trim();
  if (t.isEmpty) return Money.zero(currencyCode);
  if (t == '-' || t == '.' || t == '-.') {
    throw const Failure(FailureCode.validation, '请输入有效金额');
  }
  final isNeg = t.startsWith('-');
  final body = isNeg ? t.substring(1) : t;
  final unsigned = parseAmount(body);
  final minor = isNeg ? -unsigned.storageMinor : unsigned.storageMinor;
  return Money.minor(minor, currencyCode);
}

class _PeriodOverrideSheetState extends ConsumerState<_PeriodOverrideSheet> {
  late final TextEditingController _principalCtrl;
  late final TextEditingController _feeCtrl;
  final _styleIds = CommandIds();
  int _styleSeq = 0;
  late DateTime _selectedDate;
  RecordDatePickerStyle? _localDateStyle;
  bool _pickingDate = false;
  bool _hasOpenedDatePicker = false;
  String? _submitError;

  @override
  void initState() {
    super.initState();
    _principalCtrl = TextEditingController(
      text: formatMinor(widget.item.principalMinor),
    );
    _feeCtrl = TextEditingController(text: formatMinor(widget.item.feeMinor));
    final d = DateTime.fromMillisecondsSinceEpoch(widget.item.plannedDateMs);
    _selectedDate = DateTime(d.year, d.month, d.day);
    _principalCtrl.addListener(_onInputChanged);
    _feeCtrl.addListener(_onInputChanged);
  }

  @override
  void dispose() {
    _principalCtrl
      ..removeListener(_onInputChanged)
      ..dispose();
    _feeCtrl
      ..removeListener(_onInputChanged)
      ..dispose();
    super.dispose();
  }

  void _onInputChanged() {
    if (mounted) {
      setState(() => _submitError = null);
    }
  }

  void _persistDateStyle(RecordDatePickerStyle nextDate) {
    if (!ref.exists(databaseProvider)) return;
    final providerSnapshot = ref.read(diyToolbarConfigProvider).value;
    final serviceFuture = ref.read(billAttachmentServiceProvider.future);
    final seq = _styleSeq++;
    unawaited(() async {
      try {
        final service = await serviceFuture;
        DiyToolbarConfig base;
        try {
          base = await service.getDiyToolbarConfig();
        } catch (_) {
          base = providerSnapshot ?? DiyToolbarConfig.defaults();
        }
        final updated = base.copyWithStyles(datePickerStyle: nextDate);
        await service.saveDiyToolbarConfig(
          commandId: _styleIds.forPayload([
            'inst-override-date-style',
            seq,
            updated.toJson(),
          ]),
          config: updated,
        );
      } catch (_) {}
    }());
  }

  Set<int> get _lockedPeriods {
    final inst = widget.summary.installment;
    return <int>{
      for (final p in widget.summary.progress.creditedPeriods)
        if (p >= 1 && p <= inst.periods) p,
      for (final p in widget.livePeriods)
        if (p >= 1 && p <= inst.periods) p,
    };
  }

  bool get _isLastUnlockedPeriod {
    final inst = widget.summary.installment;
    final locked = _lockedPeriods;
    for (var p = 1; p <= inst.periods; p++) {
      if (!locked.contains(p) && p != widget.item.period) {
        return false;
      }
    }
    return true;
  }

  bool get _isZeroTotalCharge =>
      widget.summary.installment.chargeMinor <= BigInt.zero;

  ({InstallmentPeriodOverrideResult? preview, String? errorMessage})
  _evaluateLivePreview() {
    final inst = widget.summary.installment;
    try {
      final parsedPrincipal = _isLastUnlockedPeriod
          ? Money.minor(widget.item.principalMinor, widget.currencyCode)
          : _parsePeriodAmountInput(_principalCtrl.text, widget.currencyCode);
      final parsedFee = (_isLastUnlockedPeriod || _isZeroTotalCharge)
          ? Money.minor(widget.item.feeMinor, widget.currencyCode)
          : _parsePeriodAmountInput(_feeCtrl.text, widget.currencyCode);
      final res = applyInstallmentPeriodOverride(
        installmentId: inst.id,
        principalMinor: inst.principalMinor,
        periods: inst.periods,
        chargeMinor: inst.chargeMinor,
        chargeWay: inst.chargeWay,
        calWay: inst.calWay,
        remainderIn: inst.remainderIn,
        startDateMs: inst.startDate,
        creditedPeriods: widget.summary.progress.creditedPeriods,
        livePeriods: widget.livePeriods,
        extra: widget.summary.extra,
        period: widget.item.period,
        newPrincipalMinor: parsedPrincipal.storageMinor,
        newFeeMinor: parsedFee.storageMinor,
        newPlannedDateMs: _selectedDate.millisecondsSinceEpoch,
        currentNextPeriod: inst.nextPeriod,
      );
      return (preview: res, errorMessage: null);
    } on Failure catch (e) {
      return (preview: null, errorMessage: e.message);
    } catch (e) {
      return (preview: null, errorMessage: safeMessage(e));
    }
  }

  void _enterDatePicker() {
    FocusScope.of(context).unfocus();
    setState(() {
      _hasOpenedDatePicker = true;
      _pickingDate = true;
    });
  }

  void _confirmSave() {
    final eval = _evaluateLivePreview();
    if (eval.preview == null) {
      setState(() => _submitError = eval.errorMessage ?? '请检查输入金额');
      return;
    }
    final updatedItem = eval.preview!.schedule[widget.item.period - 1];
    Navigator.of(context).pop<_PeriodOverrideOutcome>((
      resetSingle: false,
      principal: Money.minor(updatedItem.principalMinor, widget.currencyCode),
      fee: Money.minor(updatedItem.feeMinor, widget.currencyCode),
      plannedDateMs: updatedItem.plannedDateMs,
    ));
  }

  void _resetCurrentPeriod() {
    final inst = widget.summary.installment;
    try {
      resetSingleInstallmentPeriodOverride(
        installmentId: inst.id,
        principalMinor: inst.principalMinor,
        periods: inst.periods,
        chargeMinor: inst.chargeMinor,
        chargeWay: inst.chargeWay,
        calWay: inst.calWay,
        remainderIn: inst.remainderIn,
        startDateMs: inst.startDate,
        creditedPeriods: widget.summary.progress.creditedPeriods,
        livePeriods: widget.livePeriods,
        extra: widget.summary.extra,
        period: widget.item.period,
        currentNextPeriod: inst.nextPeriod,
      );
      Navigator.of(context).pop<_PeriodOverrideOutcome>((
        resetSingle: true,
        principal: null,
        fee: null,
        plannedDateMs: 0,
      ));
    } catch (e) {
      setState(() => _submitError = safeMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final inst = widget.summary.installment;
    final currPrefix = widget.currencyCode == baseCurrency
        ? '¥'
        : '${widget.currencyCode} ';
    final allowedRange = computeInstallmentPeriodAllowedDateRange(
      schedule: widget.summary.schedule,
      period: widget.item.period,
    );
    final diyConfig =
        ref.watch(diyToolbarConfigProvider).value ??
        DiyToolbarConfig.defaults();
    final effectiveDateStyle = _localDateStyle ?? diyConfig.datePickerStyle;

    if (_pickingDate) {
      return SizedBox(
        key: const Key('period_override_date_picker_panel'),
        width: double.infinity,
        child: EmbeddedRecordDateTimePicker(
          title: '选择第 ${widget.item.period} 期计划日期',
          selectionMode: TallyDateTimeSelectionMode.dateOnly,
          initialDateTime: _selectedDate,
          firstDate: allowedRange.minDate,
          lastDate: allowedRange.maxDate,
          initialDateWheelStyle:
              effectiveDateStyle == RecordDatePickerStyle.wheel,
          onStyleChanged: ({required dateWheelStyle, required timeDialStyle}) {
            final nextDate = dateWheelStyle
                ? RecordDatePickerStyle.wheel
                : RecordDatePickerStyle.calendar;
            _localDateStyle = nextDate;
            _persistDateStyle(nextDate);
          },
          onBack: () => setState(() => _pickingDate = false),
          onConfirm: (res) => setState(() {
            _selectedDate = DateTime(
              res.dateTime.year,
              res.dateTime.month,
              res.dateTime.day,
            );
            _localDateStyle = res.dateWheelStyle
                ? RecordDatePickerStyle.wheel
                : RecordDatePickerStyle.calendar;
            _submitError = null;
            _pickingDate = false;
          }),
        ),
      );
    }

    final eval = _evaluateLivePreview();
    final activeError = _submitError ?? eval.errorMessage;
    final preview = eval.preview;
    final isLastUnlocked = _isLastUnlockedPeriod;
    final isZeroCharge = _isZeroTotalCharge;

    final String hintText;
    final bool hintIsError;
    if (activeError != null) {
      hintText = activeError;
      hintIsError = true;
    } else if (isLastUnlocked) {
      hintText = '仅剩最后 1 期未入账，为保持分期总额守恒本期金额不可调整，可修改计划入账日期。';
      hintIsError = false;
    } else if (preview != null && preview.absorberPeriod != null) {
      final m = preview.absorberPeriod!;
      final oldP = preview.absorberOldPrincipalMinor ?? BigInt.zero;
      final newP = preview.absorberNewPrincipalMinor ?? oldP;
      final oldF = preview.absorberOldFeeMinor ?? BigInt.zero;
      final newF = preview.absorberNewFeeMinor ?? oldF;
      final pChanged = newP != oldP;
      final fChanged = newF != oldF;
      if (pChanged || fChanged) {
        final parts = <String>[
          if (pChanged)
            '本金 ${_formatInstallmentDetailCurrency(currPrefix, oldP)} → ${_formatInstallmentDetailCurrency(currPrefix, newP)}',
          if (fChanged)
            '手续费 ${_formatInstallmentDetailCurrency(currPrefix, oldF)} → ${_formatInstallmentDetailCurrency(currPrefix, newF)}',
        ];
        hintText = '差额将自动计入第 $m 期：${parts.join('，')}';
      } else {
        final feePart = isZeroCharge
            ? ''
            : '、手续费 ${_formatInstallmentDetailCurrency(currPrefix, oldF)}';
        hintText =
            '分期总额保持不变；金额差额将自动计入第 $m 期（当前本金 ${_formatInstallmentDetailCurrency(currPrefix, oldP)}$feePart）。';
      }
      hintIsError = false;
    } else {
      hintText = '分期总额保持不变。';
      hintIsError = false;
    }

    final canResetSingle =
        widget.item.isOverridden &&
        !(widget.item.isPrincipalOverridden &&
            widget.item.defaultPrincipalMinor < BigInt.zero) &&
        !(widget.item.isFeeOverridden &&
            widget.item.defaultFeeMinor < BigInt.zero) &&
        (!isLastUnlocked ||
            (!widget.item.isPrincipalOverridden &&
                !widget.item.isFeeOverridden));

    final titleText = '调整第 ${widget.item.period}/${inst.periods} 期计划';

    return SingleChildScrollView(
      key: const Key('period_override_sheet'),
      padding: EdgeInsets.fromLTRB(20, isDialog ? 16 : 12, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isDialog)
            Row(
              children: [
                Expanded(
                  child: Text(
                    titleText,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                CloseButton(onPressed: () => Navigator.of(context).pop()),
              ],
            )
          else
            Text(
              titleText,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          const SizedBox(height: 14),
          TallyDateFormField(
            key: const Key('period_override_date_field'),
            label: '计划入账日期',
            valueText: formatDate(_selectedDate),
            onTap: _enterDatePicker,
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('period_override_principal_input'),
            controller: _principalCtrl,
            enabled: !isLastUnlocked,
            autofocus: !_hasOpenedDatePicker && !isLastUnlocked,
            keyboardType: TextInputType.numberWithOptions(
              decimal: true,
              signed: widget.item.principalMinor < BigInt.zero,
            ),
            inputFormatters: widget.item.principalMinor < BigInt.zero
                ? _negativeBaselineAmountFormatters
                : amountInputFormatters,
            decoration: InputDecoration(
              labelText: '计划本金',
              prefixText: widget.currencyCode == baseCurrency
                  ? '¥ '
                  : '${widget.currencyCode} ',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('period_override_fee_input'),
            controller: _feeCtrl,
            enabled: !isLastUnlocked && !isZeroCharge,
            keyboardType: TextInputType.numberWithOptions(
              decimal: true,
              signed: widget.item.feeMinor < BigInt.zero,
            ),
            inputFormatters: widget.item.feeMinor < BigInt.zero
                ? _negativeBaselineAmountFormatters
                : amountInputFormatters,
            decoration: InputDecoration(
              labelText: '计划手续费',
              prefixText: widget.currencyCode == baseCurrency
                  ? '¥ '
                  : '${widget.currencyCode} ',
            ),
          ),
          const SizedBox(height: 12),
          Container(
            key: const Key('period_override_linkage_hint'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: hintIsError
                  ? cs.errorContainer.withValues(alpha: 0.55)
                  : tallyNestedSurfaceColor(cs),
              borderRadius: BorderRadius.circular(kTallyNestedRadius),
            ),
            child: Text(
              hintText,
              style: theme.textTheme.bodySmall?.copyWith(
                color: hintIsError ? cs.error : cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ),
          if (canResetSingle) ...[
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: const Key('reset_single_period_override_button'),
                onPressed: _resetCurrentPeriod,
                icon: const Icon(Icons.restart_alt_rounded, size: 18),
                label: const Text('恢复本期默认'),
              ),
            ),
          ],
          const SizedBox(height: 18),
          if (isDialog)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TallySoftButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 10),
                FilledButton(
                  key: const Key('confirm_period_override_button'),
                  onPressed: eval.preview == null ? null : _confirmSave,
                  child: const Text('保存'),
                ),
              ],
            )
          else
            Row(
              children: [
                Expanded(
                  child: TallySoftButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    key: const Key('confirm_period_override_button'),
                    onPressed: eval.preview == null ? null : _confirmSave,
                    child: const Text('保存'),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _EarlySettleDialog extends StatefulWidget {
  const _EarlySettleDialog({
    required this.installmentName,
    required this.remainingPeriods,
    required this.remainingPrincipalMinor,
    required this.defaultFeeMinor,
    this.currencyCode = baseCurrency,
  });

  final String installmentName;
  final int remainingPeriods;
  final BigInt remainingPrincipalMinor;
  final BigInt defaultFeeMinor;
  final String currencyCode;

  @override
  State<_EarlySettleDialog> createState() => _EarlySettleDialogState();
}

class _EarlySettleDialogState extends State<_EarlySettleDialog> {
  late final TextEditingController _feeCtrl;
  bool _waiveFee = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _feeCtrl = TextEditingController(text: formatMinor(widget.defaultFeeMinor));
  }

  @override
  void dispose() {
    _feeCtrl.dispose();
    super.dispose();
  }

  void _confirm() {
    try {
      final parsedFee = _waiveFee ? Money.zero() : parseAmount(_feeCtrl.text);
      final fee = Money.minor(parsedFee.storageMinor, widget.currencyCode);
      if (fee.storageMinor < BigInt.zero) {
        setState(() => _error = '结清手续费不能为负数');
        return;
      }
      Navigator.of(context).pop(fee);
    } catch (e) {
      setState(() => _error = safeMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final currPrefix = widget.currencyCode == baseCurrency
        ? '¥'
        : '${widget.currencyCode} ';
    return TallyModalScaffold(
      title: '提前结清分期',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '分期：${widget.installmentName}\n'
            '剩余未入账期数：${widget.remainingPeriods} 期\n'
            '一次性结清剩余本金：${_formatInstallmentDetailCurrency(currPrefix, widget.remainingPrincipalMinor)}',
          ),
          const SizedBox(height: 12),
          SwitchListTile(
            key: const Key('waive_fee_switch'),
            contentPadding: EdgeInsets.zero,
            title: const Text('免除剩余手续费'),
            value: _waiveFee,
            onChanged: (v) => setState(() {
              _waiveFee = v;
              _error = null;
              _feeCtrl.text = v ? '0.00' : formatMinor(widget.defaultFeeMinor);
            }),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('settlement_fee_input'),
            controller: _feeCtrl,
            enabled: !_waiveFee,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: amountInputFormatters,
            decoration: InputDecoration(
              labelText: '结清实收手续费',
              prefixText: widget.currencyCode == baseCurrency
                  ? '¥ '
                  : '${widget.currencyCode} ',
              errorText: _error,
            ),
          ),
        ],
      ),
      actions: [
        TallySoftButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_early_settle_button'),
          onPressed: _confirm,
          child: const Text('确认结清'),
        ),
      ],
    );
  }
}

class _DeleteInstallmentDialog extends StatefulWidget {
  const _DeleteInstallmentDialog({
    required this.installmentName,
    required this.liveRecordCount,
    required this.hasRecords,
  });

  final String installmentName;
  final int liveRecordCount;
  final bool hasRecords;

  @override
  State<_DeleteInstallmentDialog> createState() =>
      _DeleteInstallmentDialogState();
}

class _DeleteInstallmentDialogState extends State<_DeleteInstallmentDialog> {
  bool _deleteRecords = false;

  @override
  Widget build(BuildContext context) {
    return TallyModalScaffold(
      title: '删除分期计划？',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('确定删除“${widget.installmentName}”？信用卡未入账分期负债将同步移除。'),
          if (widget.hasRecords) ...[
            const SizedBox(height: 12),
            CheckboxListTile(
              key: const Key('delete_records_checkbox'),
              contentPadding: EdgeInsets.zero,
              value: _deleteRecords,
              onChanged: (v) => setState(() => _deleteRecords = v ?? false),
              title: Text('同时删除已生成的关联账单（共 ${widget.liveRecordCount} 笔）并恢复账户余额'),
            ),
          ],
        ],
      ),
      actions: [
        TallySoftButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_delete_installment_button'),
          onPressed: () => Navigator.of(
            context,
          ).pop((confirmed: true, deleteRecords: _deleteRecords)),
          child: const Text('删除'),
        ),
      ],
    );
  }
}

String _formatInstallmentDetailCurrency(String prefix, BigInt minor) =>
    minor.isNegative
    ? '-$prefix${formatMinor(minor.abs())}'
    : '$prefix${formatMinor(minor)}';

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
