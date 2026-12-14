import 'dart:async' show unawaited;

import 'package:drift/drift.dart' show OrderingTerm;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../data/ledger/ledger_service.dart'
    show
        FixedDepositRecordHost,
        findAdvanceSettlementChildIds,
        findFixedDepositHostForRecord,
        findSavingsPlanIdForRecord,
        hasSiblingInstallmentRecord,
        isDeductionSettledDepositPrincipalRecord,
        isEarlySettledInstallmentRecord;
import '../../domain/ledger/effects.dart'
    show effectiveBalanceAdjustAssetId, effectiveReimburseAssetId;
import '../../domain/ledger/record_extra.dart';
import '../../domain/ledger/record_relations.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/batch_edit_rules.dart'
    show isAdvanceSettlementChildRecord, isInstallmentGeneratedRecord;
import '../../domain/rules/currency_rates.dart'
    show baseCurrency, defaultCurrencySymbol;
import '../../domain/rules/debt_rules.dart' show LoanInfo;
import '../../domain/rules/installment_rules.dart'
    show parseInstallmentRecordKey;
import '../attachments/attachment_providers.dart';
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../receipt/receipt_diy_providers.dart';
import '../receipt/record_receipt_dialog.dart' show showRecordReceiptDialog;
import '../stats/tag_stats_page.dart' show TagColorDot, parseTagColor;
import 'balance_adjust_editor_sheet.dart'
    show showBalanceAdjustEditSheetOrDialog;
import 'desktop_record_editor_dialog.dart';
import 'record_editor_page.dart';
import 'record_labels.dart';

final _maxAmount = Money.parse('88888888888.00');

final _amountInputFormatters = <TextInputFormatter>[
  FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d{0,2}')),
];

Money _parseAmount(String text) {
  final t = text.trim();
  if (t.isEmpty) return Money.zero();
  final normalized = t.endsWith('.') ? t.substring(0, t.length - 1) : t;
  final money = Money.parse(
    normalized.startsWith('.') ? '0$normalized' : normalized,
  );
  if (money.units > _maxAmount.units) {
    throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
  }
  return money;
}

/// Returns `true` when [r] is an auto-generated transfer fee child bill.
bool isGeneratedTransferFeeRecord(LedgerRecord r) {
  if (r.type != RecordType.fee) return false;
  final parentId = RecordRelations.parse(r.relInfo).transferFee?.parentId;
  return parentId != null && parentId.isNotEmpty;
}

/// Returns `true` when [r] can be opened in `RecordEditorPage` (`/record/:id/edit`).
bool isRecordEditable(
  LedgerRecord r, {
  bool hasSavingsLink = false,
  bool hasFixedDepositLink = false,
  bool hasAdvanceChildren = false,
}) {
  if (isInstallmentGeneratedRecord(r.installment)) return false;
  if (hasSavingsLink || hasFixedDepositLink) return false;
  if (r.moneyMinor < BigInt.zero) return false;
  final rel = RecordRelations.parse(r.relInfo);
  final childOf = rel.refunds?.originId ?? rel.reimbursements?.originId;
  final isChild = childOf != null && childOf.isNotEmpty;
  final extra = RecordExtra.parse(r.extraInfo);
  if (isAdvanceSettlementChildRecord(extra)) return false;
  final isAdvance =
      r.type == RecordType.advanceIncome || r.type == RecordType.advanceExpense;
  final advanceLocked =
      isAdvance && (extra.advance != null || hasAdvanceChildren);
  const specializedM4Types = {
    RecordType.borrowIn,
    RecordType.lendOut,
    RecordType.repay,
    RecordType.collect,
    RecordType.debtInterest,
    RecordType.installmentPrincipal,
    RecordType.depositInterest,
  };
  return !isChild &&
      !advanceLocked &&
      !specializedM4Types.contains(r.type) &&
      const {
        RecordType.expense,
        RecordType.income,
        RecordType.transfer,
        RecordType.reimbursable,
        RecordType.advanceIncome,
        RecordType.advanceExpense,
      }.contains(r.type);
}

/// Returns `true` when [r] is a standalone `type = 4` (`RecordType.balanceAdjust`)
/// record eligible for dual-mode recalculation editing (`docs/modules/core-ledger-flow.md` R7).
///
/// Fixed-deposit Mode B1 linked adjustments (`hasFixedDepositLink == true`)
/// remain strictly locked.
bool isStandaloneBalanceAdjustEditable(
  LedgerRecord r, {
  bool hasSavingsLink = false,
  bool hasFixedDepositLink = false,
}) {
  if (r.type != RecordType.balanceAdjust) return false;
  if (hasSavingsLink || hasFixedDepositLink) return false;
  if (isInstallmentGeneratedRecord(r.installment)) return false;
  final assetId = effectiveBalanceAdjustAssetId(r.fromAssetId, r.assetId);
  return assetId != noRef && assetId > 0;
}

/// Returns `true` when [r] can be duplicated into a new draft in
/// `RecordEditorPage` (`/record/new?copyFrom=<recordId>`).
///
/// Parent bills that already have linked refunds/reimbursements or settled /
/// partially-settled advance bills remain duplicable.
bool canDuplicateRecord(
  LedgerRecord r, {
  bool hasSavingsLink = false,
  bool hasFixedDepositLink = false,
}) {
  if (hasSavingsLink || hasFixedDepositLink) return false;
  const supportedTypes = <int>{
    RecordType.expense,
    RecordType.income,
    RecordType.transfer,
    RecordType.reimbursable,
    RecordType.advanceIncome,
    RecordType.advanceExpense,
  };
  if (!supportedTypes.contains(r.type)) return false;
  if (r.moneyMinor < BigInt.zero) return false;
  if (isInstallmentGeneratedRecord(r.installment)) return false;
  final rel = RecordRelations.parse(r.relInfo);
  final childOf = rel.refunds?.originId ?? rel.reimbursements?.originId;
  if (childOf != null && childOf.trim().isNotEmpty) return false;
  final extra = RecordExtra.parse(r.extraInfo);
  if (isAdvanceSettlementChildRecord(extra)) return false;
  return true;
}

typedef RecordDetailLinkState = ({
  int? savingsPlanId,
  FixedDepositRecordHost? fixedDepositHost,
  List<String> advanceSettlementChildIds,
  bool hasSiblingInstallment,
  bool isDeleteLocked,
});

const RecordDetailLinkState emptyRecordDetailLinkState = (
  savingsPlanId: null,
  fixedDepositHost: null,
  advanceSettlementChildIds: <String>[],
  hasSiblingInstallment: false,
  isDeleteLocked: false,
);

final recordDetailLinkStateProvider =
    StreamProvider.family<RecordDetailLinkState, String>((
      ref,
      recordId,
    ) async* {
      final db = await ref.watch(databaseProvider.future);
      yield* db
          .customSelect(
            'SELECT 1',
            readsFrom: {
              db.records,
              db.moneySavePlanRecords,
              db.assets,
              db.installments,
            },
          )
          .watch()
          .asyncMap((_) async {
            final row = await (db.select(
              db.records,
            )..where((t) => t.recordId.equals(recordId))).getSingleOrNull();
            final savingsPlanId = await findSavingsPlanIdForRecord(
              db,
              recordId,
            );
            final fixedDepositHost = await findFixedDepositHostForRecord(
              db,
              recordId,
            );
            final advanceChildIds =
                (row != null &&
                    (row.type == RecordType.advanceIncome ||
                        row.type == RecordType.advanceExpense))
                ? await findAdvanceSettlementChildIds(db, recordId)
                : const <String>[];
            final siblingInst = row == null
                ? false
                : await hasSiblingInstallmentRecord(db, row);
            final earlySettledInst = row == null
                ? false
                : await isEarlySettledInstallmentRecord(db, row);
            final settledDepositPrincipal = row == null
                ? false
                : await isDeductionSettledDepositPrincipalRecord(db, row);
            final deleteLocked =
                siblingInst ||
                earlySettledInst ||
                settledDepositPrincipal ||
                savingsPlanId != null ||
                fixedDepositHost != null;
            return (
              savingsPlanId: savingsPlanId,
              fixedDepositHost: fixedDepositHost,
              advanceSettlementChildIds: advanceChildIds,
              hasSiblingInstallment: siblingInst,
              isDeleteLocked: deleteLocked,
            );
          });
    });

class RecordDetailPage extends ConsumerStatefulWidget {
  const RecordDetailPage({
    super.key,
    required this.recordId,
    this.embeddedInPane = false,
    this.onClosePane,
    this.onSelectRelatedRecord,
  });

  final String recordId;
  final bool embeddedInPane;
  final VoidCallback? onClosePane;
  final ValueChanged<String>? onSelectRelatedRecord;

  @override
  ConsumerState<RecordDetailPage> createState() => _RecordDetailPageState();
}

class _RecordDetailPageState extends ConsumerState<RecordDetailPage> {
  final ids = CommandIds();
  int _opSeq = 0;
  bool busy = false;
  String? error;

  @override
  void didUpdateWidget(covariant RecordDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.recordId != widget.recordId) {
      busy = false;
      error = null;
    }
  }

  String _resolveOriginCurrency(LedgerRecord r, List<Asset> allAssets) {
    final snap = RecordExtra.parse(r.extraInfo).currency;
    final ac = normalizeCurrency(snap?.assetCode);
    if (ac != null) return ac;
    final aid = r.type == RecordType.reimbursable
        ? effectiveReimburseAssetId(r.fromAssetId, r.assetId)
        : (r.type == RecordType.balanceAdjust
              ? effectiveBalanceAdjustAssetId(r.fromAssetId, r.assetId)
              : r.assetId);
    if (aid != noRef) {
      final a = allAssets.where((x) => x.id == aid).firstOrNull;
      final c = normalizeCurrency(a?.currency);
      if (c != null) return c;
    }
    return baseCurrency;
  }

  String _symbolForCurrency(String code) {
    final currencies = ref.read(currenciesProvider).value ?? const <Currency>[];
    for (final c in currencies) {
      if (normalizeCurrency(c.code) == code && c.symbol.trim().isNotEmpty) {
        return c.symbol.trim();
      }
    }
    return defaultCurrencySymbol(code);
  }

  Future<List<Asset>> _loadEligibleAssets(int bookId) async {
    final cached = ref.read(assetsProvider).value;
    final allAssets =
        cached ??
        await () async {
          final db = await ref.read(databaseProvider.future);
          return (db.select(db.assets)..orderBy([
                (a) => OrderingTerm.asc(a.sort),
                (a) => OrderingTerm.asc(a.id),
              ]))
              .get();
        }();
    final cachedLinks = ref.read(assetBooksProvider).value;
    final links =
        cachedLinks ??
        (ref.exists(databaseProvider)
            ? await () async {
                final db = await ref.read(databaseProvider.future);
                return db.select(db.assetBooks).get();
              }()
            : const <AssetBook>[]);
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    return allAssets
        .where(
          (a) =>
              a.status == AssetStatus.active &&
              a.type != AssetType.debt &&
              (boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId)),
        )
        .toList();
  }

  bool _isImperativeRoute(BuildContext context) {
    final route = ModalRoute.of(context);
    return route != null && route.settings is! Page;
  }

  Future<void> _popDetailRoute() async {
    if (widget.embeddedInPane) {
      widget.onClosePane?.call();
      return;
    }
    if (_isImperativeRoute(context)) {
      await Navigator.of(context).maybePop();
      return;
    }
    final router = GoRouter.maybeOf(context);
    if (router != null && context.canPop()) {
      context.pop();
    } else {
      await Navigator.of(context).maybePop();
    }
  }

  Future<void> _openRelatedRecord(String relatedId) async {
    if (widget.embeddedInPane && widget.onSelectRelatedRecord != null) {
      widget.onSelectRelatedRecord!(relatedId);
      return;
    }
    if (_isImperativeRoute(context)) {
      await pushDesktopModalOrMaterialRoute<void>(
        context,
        maxWidth: 560,
        maxHeight: 740,
        barrierDismissible: true,
        child: RecordDetailPage(recordId: relatedId),
      );
      return;
    }
    if (GoRouter.maybeOf(context) != null) {
      await context.push('/record/$relatedId');
    } else {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => RecordDetailPage(recordId: relatedId),
        ),
      );
    }
  }

  void _openFeeParentRecord(String feeParent) {
    if (widget.embeddedInPane && widget.onSelectRelatedRecord != null) {
      widget.onSelectRelatedRecord!(feeParent);
      return;
    }
    final route = ModalRoute.of(context);
    if (route != null && route.settings is! Page) {
      final nav = Navigator.of(context);
      final navContext = nav.context;
      if (route is AdaptiveModalPopupRoute<dynamic> ||
          DesktopAdaptive.isDesktop(context) ||
          isActivePopupModalRoute(context)) {
        final dismissible = route is PopupRoute
            ? route.barrierDismissible
            : true;
        unawaited(
          nav.pushReplacement<void, Object?>(
            AdaptiveModalPopupRoute<void>(
              modalPredicate: route is AdaptiveModalPopupRoute<dynamic>
                  ? route.modalPredicate
                  : DesktopAdaptive.useCenteredModalDialog,
              barrierDismissible: dismissible,
              modalBarrierColor: Colors.black54,
              barrierLabel: MaterialLocalizations.of(
                navContext,
              ).modalBarrierDismissLabel,
              modalShellBuilder: (dialogContext, keyedChild) => Focus(
                autofocus: true,
                onKeyEvent: (_, event) {
                  if (event is KeyDownEvent &&
                      event.logicalKey == LogicalKeyboardKey.escape &&
                      (ModalRoute.of(dialogContext)?.isCurrent ?? true)) {
                    Navigator.of(dialogContext).maybePop();
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                child: Dialog(
                  insetPadding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 24,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: ConstrainedBox(
                    key: const Key('desktop-modal-dialog-surface'),
                    constraints: const BoxConstraints(
                      maxWidth: 560,
                      maxHeight: 740,
                    ),
                    child: keyedChild,
                  ),
                ),
              ),
              child: RecordDetailPage(recordId: feeParent),
            ),
          ),
        );
      } else {
        unawaited(
          nav.pushReplacement<void, Object?>(
            MaterialPageRoute<void>(
              builder: (_) => RecordDetailPage(recordId: feeParent),
            ),
          ),
        );
      }
      return;
    }

    final router = GoRouter.maybeOf(context);
    if (router != null) {
      final hasMultipleMatches =
          router.routerDelegate.currentConfiguration.matches.length > 1;
      if (hasMultipleMatches && context.canPop()) {
        context.pushReplacement('/record/$feeParent');
      } else {
        context.push('/record/$feeParent');
      }
      return;
    }

    unawaited(
      Navigator.of(context).pushReplacement<void, Object?>(
        MaterialPageRoute<void>(
          builder: (_) => RecordDetailPage(recordId: feeParent),
        ),
      ),
    );
  }

  void _openPlanRoute(String route) {
    final router = GoRouter.maybeOf(context);
    if (router == null) return;
    final modalRoute = ModalRoute.of(context);
    if (modalRoute is PopupRoute && modalRoute.settings is! Page) {
      Navigator.of(context).pop();
    }
    unawaited(router.push(route));
  }

  void _openEditRecord(String recordId) {
    if (_isImperativeRoute(context)) {
      if (DesktopAdaptive.useCenteredModalDialog(context)) {
        unawaited(showDesktopRecordEditorDialog(context, recordId: recordId));
      } else {
        unawaited(
          Navigator.of(context, rootNavigator: true).push<void>(
            MaterialPageRoute<void>(
              builder: (_) => RecordEditorPage(recordId: recordId),
            ),
          ),
        );
      }
      return;
    }
    if (GoRouter.maybeOf(context) != null) {
      unawaited(context.push('/record/$recordId/edit'));
    } else {
      unawaited(
        Navigator.of(context).push<void>(
          MaterialPageRoute<void>(
            builder: (_) => RecordEditorPage(recordId: recordId),
          ),
        ),
      );
    }
  }

  void _openDuplicateRecord(String recordId) {
    if (_isImperativeRoute(context)) {
      if (DesktopAdaptive.isDesktop(context)) {
        final nav = Navigator.of(context);
        final rootCtx = Navigator.of(context, rootNavigator: true).context;
        if (nav.canPop()) {
          nav.pop();
        }
        unawaited(
          showDesktopRecordEditorDialog(rootCtx, copyFromRecordId: recordId),
        );
      } else {
        unawaited(
          Navigator.of(context).push<void>(
            MaterialPageRoute<void>(
              builder: (_) => RecordEditorPage(copyFromRecordId: recordId),
            ),
          ),
        );
      }
      return;
    }
    if (GoRouter.maybeOf(context) != null) {
      final encoded = Uri.encodeQueryComponent(recordId);
      unawaited(context.push('/record/new?copyFrom=$encoded'));
    } else if (DesktopAdaptive.isDesktop(context)) {
      unawaited(
        showDesktopRecordEditorDialog(context, copyFromRecordId: recordId),
      );
    } else {
      unawaited(
        Navigator.of(context).push<void>(
          MaterialPageRoute<void>(
            builder: (_) => RecordEditorPage(copyFromRecordId: recordId),
          ),
        ),
      );
    }
  }

  Future<void> _delete(LedgerRecord r) async {
    final ok = await confirm(
      context,
      title: '删除这笔账单？',
      message: r.type == RecordType.transfer
          ? '转账及其手续费会一并删除，账户余额会恢复。'
          : '删除后账户余额会恢复。',
      ok: '删除',
    );
    if (!ok || !mounted) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final service = await ref.read(ledgerServiceProvider.future);
      await service.deleteRecord(
        commandId: ids.forPayload(['delete', r.recordId]),
        recordId: r.recordId,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (mounted) {
        await _popDetailRoute();
      }
    } catch (e) {
      if (mounted) setState(() => error = safeMessage(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _addLink(LedgerRecord r, {required bool refund}) async {
    final allAssets = await _loadEligibleAssets(r.accountBookId);
    if (!mounted) return;
    final cachedAllAssets = ref.read(assetsProvider).value ?? allAssets;
    final originCurrency = _resolveOriginCurrency(r, cachedAllAssets);
    final sameCurrencyAssets = allAssets
        .where(
          (a) =>
              (normalizeCurrency(a.currency) ?? baseCurrency) == originCurrency,
        )
        .toList();
    final currencySymbol = _symbolForCurrency(originCurrency);
    final input = await showTallyAdaptiveSheetOrDialog<_LinkDialogResult>(
      context: context,
      maxDialogWidth: 440,
      builder: (_) => _LinkDialog(
        title: refund ? '添加退款' : '登记报销款',
        assets: sameCurrencyAssets,
        initialAsset: refund
            ? (r.type == RecordType.reimbursable
                  ? effectiveReimburseAssetId(r.fromAssetId, r.assetId)
                  : r.assetId)
            : noRef,
        currencySymbol: currencySymbol,
      ),
    );
    if (input == null || !mounted) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final service = await ref.read(ledgerServiceProvider.future);
      final seq = _opSeq++;
      final opTimeMs = input.recordTime.millisecondsSinceEpoch;
      final trimmedRemark = input.remark.trim();
      final payload = [
        refund,
        r.recordId,
        input.amount.toJson(),
        input.assetId,
        opTimeMs,
        trimmedRemark,
        seq,
      ];
      if (refund) {
        await service.addRefund(
          commandId: ids.forPayload(payload),
          originId: r.recordId,
          amount: input.amount,
          assetId: input.assetId,
          recordTime: opTimeMs,
          remark: trimmedRemark,
        );
      } else {
        await service.addReimbursement(
          commandId: ids.forPayload(payload),
          originId: r.recordId,
          amount: input.amount,
          assetId: input.assetId,
          recordTime: opTimeMs,
          remark: trimmedRemark,
        );
      }
      await syncDesktopWidgetsBestEffort(ref);
    } catch (e) {
      if (mounted) setState(() => error = safeMessage(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _settleAdvance(LedgerRecord r) async {
    final allAssets = await _loadEligibleAssets(r.accountBookId);
    if (!mounted) return;
    final cachedAllAssets = ref.read(assetsProvider).value ?? allAssets;
    final originCurrency = _resolveOriginCurrency(r, cachedAllAssets);
    final sameCurrencyAssets = allAssets
        .where(
          (a) =>
              (normalizeCurrency(a.currency) ?? baseCurrency) == originCurrency,
        )
        .toList();
    final currencySymbol = _symbolForCurrency(originCurrency);
    final input =
        await showTallyAdaptiveSheetOrDialog<_SettleAdvanceDialogResult>(
          context: context,
          maxDialogWidth: 440,
          builder: (_) => _SettleAdvanceDialog(
            isIncome: r.type == RecordType.advanceIncome,
            defaultAmount: formatMinor(r.moneyMinor),
            assets: sameCurrencyAssets,
            initialAsset: r.assetId,
            currencySymbol: currencySymbol,
          ),
        );
    if (input == null || !mounted) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final service = await ref.read(ledgerServiceProvider.future);
      final seq = _opSeq++;
      final opTimeMs = input.recordTime.millisecondsSinceEpoch;
      final trimmedRemark = input.remark.trim();
      final settledId = await service.settleAdvance(
        commandId: ids.forPayload([
          'settle-advance',
          r.recordId,
          input.amount.toJson(),
          input.assetId,
          input.finish,
          opTimeMs,
          trimmedRemark,
          seq,
        ]),
        originId: r.recordId,
        amount: input.amount,
        assetId: input.assetId,
        recordTime: opTimeMs,
        finish: input.finish,
        remark: trimmedRemark,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (mounted) {
        await _openRelatedRecord(settledId);
      }
    } catch (e) {
      if (mounted) setState(() => error = safeMessage(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget _buildTagActionChip(BuildContext context, Tag t) {
    final tint = parseTagColor(t.color);
    return ActionChip(
      key: Key('detail-tag-${t.tagId}'),
      avatar: tint != null ? TagColorDot(colorHex: t.color, size: 8) : null,
      backgroundColor: tint?.withValues(alpha: 0.14),
      side: tint == null
          ? null
          : BorderSide(color: tint.withValues(alpha: 0.45)),
      label: Text(t.name),
      onPressed: () {
        final router = GoRouter.maybeOf(context);
        if (router == null) return;
        final route = ModalRoute.of(context);
        if (route is PopupRoute && route.settings is! Page) {
          Navigator.of(context).pop();
        }
        router.push('/stats/tag/${t.tagId}');
      },
    );
  }

  Widget _buildAccountTrailing(List<Asset> assets, int id) {
    final asset = id == noRef
        ? null
        : assets.where((a) => a.id == id).firstOrNull;
    if (asset == null) {
      return Text(assetName(assets, id));
    }
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 180),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          AssetIconAvatar(
            iconKey: asset.icon,
            colorHex: asset.color,
            name: asset.name,
            assetType: asset.type,
            subType: asset.subType,
            size: 24,
          ),
          const SizedBox(width: 8),
          Flexible(child: Text(asset.name, overflow: TextOverflow.ellipsis)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final record = ref.watch(recordProvider(widget.recordId));
    final assets = ref.watch(assetsProvider).value ?? const <Asset>[];
    final tags =
        ref.watch(recordTagsProvider(widget.recordId)).value ?? const [];

    Widget? buildReceiptAction() {
      if (record.value == null) return null;
      return IconButton(
        key: const Key('open-receipt-button'),
        tooltip: '生成小票',
        icon: const Icon(Icons.receipt_long_outlined),
        onPressed: busy
            ? null
            : () => showRecordReceiptDialog(
                context,
                recordId: record.value!.recordId,
                initialRecord: record.value,
              ),
      );
    }

    final detailBody = asyncBody(record, (r) {
      if (r == null) return const Center(child: Text('账单不存在或已删除'));
      final categories =
          ref.watch(categoriesProvider(r.accountBookId)).value ?? const [];
      final linkState = ref.exists(databaseProvider)
          ? (ref.watch(recordDetailLinkStateProvider(r.recordId)).value ??
                emptyRecordDetailLinkState)
          : emptyRecordDetailLinkState;
      final label = recordLabel(r, categories, assets);
      final feeParent = r.type == RecordType.fee
          ? RecordRelations.parse(r.relInfo).transferFee?.parentId
          : null;
      final generated = feeParent != null && feeParent.isNotEmpty;
      final rel = RecordRelations.parse(r.relInfo);
      final extra = RecordExtra.parse(r.extraInfo);
      final snap = extra.currency;
      final childOf = rel.refunds?.originId ?? rel.reimbursements?.originId;
      final isChild = childOf != null && childOf.isNotEmpty;
      final adbiOriginRaw = extra.raw['adbi_origin_id'];
      final adbiOriginId =
          (adbiOriginRaw is String && adbiOriginRaw.trim().isNotEmpty)
          ? adbiOriginRaw.trim()
          : null;
      final instKey = parseInstallmentRecordKey(r.installment);
      final linkedDebt = _resolveLinkedDebtAsset(r, assets);
      final isDepositDebt = _isDepositDebtAsset(linkedDebt);
      final isSyncDeductionSettledDepositPrincipal =
          isDepositDebt &&
          _isDeductionSettledDepositPrincipalSync(r, linkedDebt);
      final isPlanLinked =
          isInstallmentGeneratedRecord(r.installment) ||
          isAdvanceSettlementChildRecord(extra) ||
          linkState.savingsPlanId != null ||
          linkState.fixedDepositHost != null;
      final isAdvance =
          r.type == RecordType.advanceIncome ||
          r.type == RecordType.advanceExpense;
      final advanceSettled = isAdvance && extra.advance != null;
      final settledIdRaw = extra.raw['adbi_settled_id'];
      final advanceChildIds = <String>{
        ...linkState.advanceSettlementChildIds,
        if (settledIdRaw is String && settledIdRaw.trim().isNotEmpty)
          settledIdRaw.trim(),
      }.toList(growable: false);
      final editable = isRecordEditable(
        r,
        hasSavingsLink: linkState.savingsPlanId != null,
        hasFixedDepositLink: linkState.fixedDepositHost != null,
        hasAdvanceChildren: advanceChildIds.isNotEmpty,
      );
      final standaloneAdjustEditable = isStandaloneBalanceAdjustEditable(
        r,
        hasSavingsLink: linkState.savingsPlanId != null,
        hasFixedDepositLink: linkState.fixedDepositHost != null,
      );
      final anyEditable = editable || standaloneAdjustEditable;
      final duplicable = canDuplicateRecord(
        r,
        hasSavingsLink: linkState.savingsPlanId != null,
        hasFixedDepositLink: linkState.fixedDepositHost != null,
      );
      final refundable =
          !isChild &&
          !isPlanLinked &&
          r.moneyMinor > BigInt.zero &&
          const {
            RecordType.expense,
            RecordType.income,
            RecordType.reimbursable,
          }.contains(r.type);
      final originCurrency = _resolveOriginCurrency(r, assets);
      BigInt linkAmountInOriginCurrency(LinkedBill c) {
        if (c.assetAmount != null &&
            normalizeCurrency(c.assetCode) == originCurrency) {
          return c.assetAmount!;
        }
        return c.amount;
      }

      final refundChildren = rel.refunds?.children ?? const <LinkedBill>[];
      final reimburseChildren =
          rel.reimbursements?.children ?? const <LinkedBill>[];
      final refunded = refundChildren.fold(
        BigInt.zero,
        (s, c) => s + linkAmountInOriginCurrency(c),
      );
      final reimbursed = reimburseChildren.fold(
        BigInt.zero,
        (s, c) => s + linkAmountInOriginCurrency(c),
      );
      final originBookedMinor =
          (snap != null &&
              snap.isValid &&
              snap.assetNet != null &&
              normalizeCurrency(snap.assetCode) == originCurrency)
          ? snap.assetNet!
          : r.moneyMinor;
      final cat = r.recordCatId == noRef
          ? null
          : categories.where((c) => c.id == r.recordCatId).firstOrNull;
      final parentCat = (cat != null && cat.parentCatId != noRef)
          ? categories.where((c) => c.id == cat.parentCatId).firstOrNull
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
          r.moneyMinor < BigInt.zero &&
          !isInstallmentGeneratedRecord(r.installment);

      return ListView(
        padding: widget.embeddedInPane
            ? const EdgeInsets.fromLTRB(16, 16, 16, 24)
            : const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Card(
            key: const Key('detail-header-card'),
            margin: EdgeInsets.zero,
            elevation: 0,
            surfaceTintColor: Colors.transparent,
            color: tallyCardColor(context),
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(kTallyCardRadius),
            ),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  RecordTypeIconAvatar(
                    recordType: r.type,
                    subType: r.subType,
                    isRefund: isRefund,
                    categoryName: catDisplayName,
                    categoryIcon: cat?.icon,
                    parentCategoryIcon: parentCat?.icon,
                    categoryColor: catColor,
                    size: 46,
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isDepositDebt && r.type == RecordType.lendOut
                              ? '交押金'
                              : (isDepositDebt && r.type == RecordType.collect
                                    ? '退押金'
                                    : (RecordType.names[r.type] ?? '账单')),
                        ),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            label.amount,
                            key: const Key('detail-amount'),
                            maxLines: 1,
                            softWrap: false,
                            style: theme.textTheme.displaySmall,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
          Card(
            key: const Key('detail-fields-card'),
            margin: EdgeInsets.zero,
            elevation: 0,
            surfaceTintColor: Colors.transparent,
            color: tallyCardColor(context),
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(kTallyCardRadius),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ListTile(
                    title: const Text('分类/说明'),
                    trailing: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 180),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          RecordTypeIconAvatar(
                            recordType: r.type,
                            subType: r.subType,
                            isRefund: isRefund,
                            categoryName: catDisplayName,
                            categoryIcon: cat?.icon,
                            parentCategoryIcon: parentCat?.icon,
                            categoryColor: catColor,
                            size: 24,
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              label.title,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (r.type == RecordType.transfer) ...[
                    ListTile(
                      title: const Text('转出'),
                      trailing: _buildAccountTrailing(assets, r.fromAssetId),
                    ),
                    ListTile(
                      title: const Text('转入'),
                      trailing: _buildAccountTrailing(assets, r.toAssetId),
                    ),
                  ] else if (r.type == RecordType.borrowIn ||
                      r.type == RecordType.collect ||
                      (r.type == RecordType.debtInterest &&
                          r.subType == RecordDirection.income)) ...[
                    ListTile(
                      title: Text(isDepositDebt ? '押金项目' : '借贷项目'),
                      trailing: _buildAccountTrailing(assets, r.fromAssetId),
                    ),
                    ListTile(
                      title: const Text('资金账户'),
                      trailing: _buildAccountTrailing(assets, r.toAssetId),
                    ),
                  ] else if (r.type == RecordType.lendOut ||
                      r.type == RecordType.repay ||
                      (r.type == RecordType.debtInterest &&
                          r.subType == RecordDirection.expense)) ...[
                    ListTile(
                      title: const Text('资金账户'),
                      trailing: _buildAccountTrailing(assets, r.fromAssetId),
                    ),
                    ListTile(
                      title: Text(isDepositDebt ? '押金项目' : '借贷项目'),
                      trailing: _buildAccountTrailing(assets, r.toAssetId),
                    ),
                  ] else
                    ListTile(
                      title: const Text('账户'),
                      trailing: _buildAccountTrailing(
                        assets,
                        r.type == RecordType.reimbursable
                            ? effectiveReimburseAssetId(
                                r.fromAssetId,
                                r.assetId,
                              )
                            : (r.type == RecordType.balanceAdjust
                                  ? effectiveBalanceAdjustAssetId(
                                      r.fromAssetId,
                                      r.assetId,
                                    )
                                  : r.assetId),
                      ),
                    ),
                  ListTile(
                    title: const Text('时间'),
                    trailing: Text(
                      formatDateTime(
                        DateTime.fromMillisecondsSinceEpoch(r.recordTime),
                      ),
                    ),
                  ),
                  if (isAdvance)
                    _DetailRow(
                      label: '状态',
                      value: advanceSettled
                          ? '已结算'
                          : (advanceChildIds.isNotEmpty
                                ? '部分结算中（剩余待结暂不计入收支与余额）'
                                : '待结算（暂不计入收支与余额）'),
                    ),
                  if (tags.isNotEmpty)
                    ListTile(
                      title: const Text('标签'),
                      subtitle: Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final t in tags)
                              _buildTagActionChip(context, t),
                          ],
                        ),
                      ),
                    ),
                  ...() {
                    final disc =
                        (r.discountMinor != null &&
                            r.discountMinor! > BigInt.zero)
                        ? r.discountMinor!
                        : BigInt.zero;
                    String? assetCurr(int id) {
                      if (id == noRef) return null;
                      final hit = assets.where((a) => a.id == id).firstOrNull;
                      return normalizeCurrency(hit?.currency);
                    }

                    if (r.type == RecordType.transfer) {
                      final fromCode =
                          (snap != null && snap.isValid
                              ? normalizeCurrency(snap.sourceCode)
                              : null) ??
                          assetCurr(r.fromAssetId) ??
                          baseCurrency;
                      final toCode =
                          (snap != null && snap.isValid
                              ? normalizeCurrency(snap.assetCode)
                              : null) ??
                          assetCurr(r.toAssetId) ??
                          fromCode;
                      final fromPrefix = fromCode == baseCurrency
                          ? ''
                          : '$fromCode ';
                      final toPrefix =
                          (toCode == baseCurrency && fromCode == baseCurrency)
                          ? ''
                          : '$toCode ';
                      final targetMinor =
                          (snap != null &&
                              snap.isValid &&
                              snap.assetNet != null)
                          ? snap.assetNet!
                          : (fromCode == toCode
                                ? r.moneyMinor + disc
                                : r.moneyMinor);
                      return <Widget>[
                        if (disc > BigInt.zero) ...[
                          _DetailRow(
                            label: '转出实扣',
                            value: '$fromPrefix${formatMinor(r.moneyMinor)}',
                          ),
                          _DetailRow(
                            label: '转入到账',
                            value: '$toPrefix${formatMinor(targetMinor)}',
                          ),
                          ListTile(
                            key: const Key('detail-discount-tile'),
                            title: const Text('优惠'),
                            trailing: Text('$fromPrefix${formatMinor(disc)}'),
                          ),
                        ] else if (fromCode != toCode &&
                            snap != null &&
                            snap.isValid &&
                            snap.assetNet != null)
                          _DetailRow(
                            label: '转入金额',
                            value: '$toCode ${formatMinor(snap.assetNet!)}',
                          ),
                        if ((fromCode != baseCurrency ||
                                toCode != baseCurrency) &&
                            snap != null &&
                            snap.isValid &&
                            snap.baseAmount != null)
                          _DetailRow(
                            label: '折算本位币',
                            value:
                                '$baseCurrency ${formatMinor(snap.baseAmount!.abs())}',
                          ),
                      ];
                    }

                    if (r.type == RecordType.repay) {
                      final debtCode =
                          (snap != null && snap.isValid
                              ? normalizeCurrency(snap.sourceCode)
                              : null) ??
                          assetCurr(r.toAssetId) ??
                          baseCurrency;
                      final fundingCode =
                          (snap != null && snap.isValid
                              ? normalizeCurrency(snap.assetCode)
                              : null) ??
                          assetCurr(r.fromAssetId) ??
                          baseCurrency;
                      final fundingPrefix = fundingCode == baseCurrency
                          ? ''
                          : '$fundingCode ';
                      final debtPrefix =
                          (debtCode == baseCurrency &&
                              fundingCode == baseCurrency)
                          ? ''
                          : '$debtCode ';
                      final repaidPrincipal = (snap != null && snap.isValid)
                          ? snap.sourceGross.abs()
                          : (r.moneyMinor.abs() + disc);
                      return <Widget>[
                        if (disc > BigInt.zero) ...[
                          _DetailRow(
                            label: '冲抵本金',
                            value: '$debtPrefix${formatMinor(repaidPrincipal)}',
                          ),
                          _DetailRow(
                            label: '实扣金额',
                            value:
                                '$fundingPrefix${formatMinor(r.moneyMinor.abs())}',
                          ),
                          ListTile(
                            key: const Key('detail-discount-tile'),
                            title: const Text('优惠'),
                            trailing: Text(
                              '$fundingPrefix${formatMinor(disc)}',
                            ),
                          ),
                        ] else if (debtCode != fundingCode &&
                            snap != null &&
                            snap.isValid)
                          _DetailRow(
                            label: '原币金额',
                            value:
                                '$debtCode ${formatMinor(snap.sourceGross.abs())}',
                          ),
                        if (fundingCode != baseCurrency &&
                            snap != null &&
                            snap.isValid &&
                            snap.baseAmount != null)
                          _DetailRow(
                            label: '折算本位币',
                            value:
                                '$baseCurrency ${formatMinor(snap.baseAmount!.abs())}',
                          ),
                      ];
                    }

                    return <Widget>[
                      if (snap != null && snap.isValid)
                        ...() {
                          final sc =
                              normalizeCurrency(snap.sourceCode) ??
                              baseCurrency;
                          final ac =
                              normalizeCurrency(snap.assetCode) ??
                              originCurrency;
                          final grossAbs = snap.sourceGross.abs();
                          final netSourceAbs = grossAbs > disc
                              ? grossAbs - disc
                              : BigInt.zero;
                          return <Widget>[
                            if (sc != ac)
                              _DetailRow(
                                label: '原币金额',
                                value: '$sc ${formatMinor(netSourceAbs)}',
                              ),
                            if (ac != baseCurrency && snap.baseAmount != null)
                              _DetailRow(
                                label: '折算本位币',
                                value:
                                    '$baseCurrency ${formatMinor(snap.baseAmount!.abs())}',
                              ),
                          ];
                        }(),
                      if (disc > BigInt.zero)
                        ...() {
                          final discCode = (snap != null && snap.isValid)
                              ? (normalizeCurrency(snap.sourceCode) ??
                                    originCurrency)
                              : originCurrency;
                          final discPrefix = discCode == baseCurrency
                              ? ''
                              : '$discCode ';
                          return <Widget>[
                            ListTile(
                              key: const Key('detail-discount-tile'),
                              title: const Text('优惠'),
                              trailing: Text('$discPrefix${formatMinor(disc)}'),
                            ),
                          ];
                        }(),
                    ];
                  }(),
                  if (r.remark.isNotEmpty)
                    ListTile(title: const Text('备注'), subtitle: Text(r.remark)),
                  ...() {
                    BillLocationInfo? loc;
                    try {
                      loc = RecordExtra.parse(r.extraInfo).location;
                    } on Failure {
                      loc = null;
                    }
                    List<String> attached = const <String>[];
                    try {
                      attached = parseRecordImages(r.images);
                    } on Failure {
                      attached = const <String>[];
                    }
                    return <Widget>[
                      if (loc != null && !loc.isEmpty)
                        ListTile(
                          key: const Key('detail-location-tile'),
                          title: const Text('地点'),
                          subtitle: Text(
                            loc.detailAddress == null
                                ? loc.displayLabel
                                : '${loc.displayLabel}（${loc.detailAddress}）',
                          ),
                        ),
                      if (attached.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 8,
                          ),
                          child: BillAttachmentStrip(
                            key: const Key('detail-attachment-strip'),
                            recordId: r.recordId,
                            readOnly: true,
                          ),
                        ),
                    ];
                  }(),
                ],
              ),
            ),
          ),
          if (r.excludeExIn ||
              r.excludeBudget ||
              refunded > BigInt.zero ||
              r.type == RecordType.reimbursable) ...[
            const SizedBox(height: 10),
            Card(
              key: const Key('detail-links-card'),
              margin: EdgeInsets.zero,
              elevation: 0,
              surfaceTintColor: Colors.transparent,
              color: tallyCardColor(context),
              clipBehavior: Clip.antiAlias,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(kTallyCardRadius),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (r.excludeExIn) const ListTile(title: Text('不计入收支')),
                    if (r.excludeBudget) const ListTile(title: Text('不计入预算')),
                    if (refunded > BigInt.zero)
                      ListTile(
                        title: const Text('已退款'),
                        trailing: Text(
                          formatMinor(refunded),
                          key: const Key('refunded'),
                        ),
                      ),
                    if (r.type == RecordType.reimbursable)
                      ListTile(
                        title: const Text('已报销'),
                        subtitle: Text(
                          '待报销 ${formatMinor((originBookedMinor - refunded - reimbursed) < BigInt.zero ? BigInt.zero : originBookedMinor - refunded - reimbursed)}',
                        ),
                        trailing: Text(
                          formatMinor(reimbursed),
                          key: const Key('reimbursed'),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
          if (refundChildren.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (var i = 0; i < refundChildren.length; i++) ...[
              if (i > 0) const SizedBox(height: 6),
              TallySoftButton(
                key: Key('view-refund-child-${refundChildren[i].billId}'),
                onPressed: () =>
                    unawaited(_openRelatedRecord(refundChildren[i].billId)),
                child: Text(
                  refundChildren.length == 1
                      ? '查看退款记录（${formatMinor(linkAmountInOriginCurrency(refundChildren[i]))}）'
                      : '查看退款记录 #${i + 1}（${formatMinor(linkAmountInOriginCurrency(refundChildren[i]))}）',
                ),
              ),
            ],
          ],
          if (reimburseChildren.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (var i = 0; i < reimburseChildren.length; i++) ...[
              if (i > 0) const SizedBox(height: 6),
              TallySoftButton(
                key: Key('view-reimburse-child-${reimburseChildren[i].billId}'),
                onPressed: () =>
                    unawaited(_openRelatedRecord(reimburseChildren[i].billId)),
                child: Text(
                  reimburseChildren.length == 1
                      ? '查看报销收款记录（${formatMinor(linkAmountInOriginCurrency(reimburseChildren[i]))}）'
                      : '查看报销收款记录 #${i + 1}（${formatMinor(linkAmountInOriginCurrency(reimburseChildren[i]))}）',
                ),
              ),
            ],
          ],
          if (advanceChildIds.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (var i = 0; i < advanceChildIds.length; i++) ...[
              if (i > 0) const SizedBox(height: 6),
              TallySoftButton(
                key: Key('view-advance-child-${advanceChildIds[i]}'),
                onPressed: () =>
                    unawaited(_openRelatedRecord(advanceChildIds[i])),
                child: Text(
                  advanceChildIds.length == 1
                      ? '查看关联结算账单'
                      : '查看关联结算账单 #${i + 1}',
                ),
              ),
            ],
          ],
          if (isChild) ...[
            const SizedBox(height: 12),
            TallySoftButton(
              key: const Key('view-origin'),
              onPressed: () => unawaited(_openRelatedRecord(childOf)),
              child: const Text('查看原账单'),
            ),
          ],
          if (adbiOriginId != null) ...[
            const SizedBox(height: 12),
            TallySoftButton(
              key: const Key('view-advance-origin'),
              onPressed: () => unawaited(_openRelatedRecord(adbiOriginId)),
              child: const Text('查看原预收/预支单'),
            ),
          ],
          if (instKey != null) ...[
            const SizedBox(height: 12),
            TallySoftButton(
              key: const Key('view-installment-plan'),
              onPressed: () =>
                  _openPlanRoute('/installments/${instKey.installmentId}'),
              child: const Text('查看所属分期计划'),
            ),
          ],
          if (linkState.savingsPlanId != null) ...[
            const SizedBox(height: 12),
            TallySoftButton(
              key: const Key('view-savings-plan'),
              onPressed: () =>
                  _openPlanRoute('/savings/${linkState.savingsPlanId}'),
              child: const Text('查看所属存钱计划'),
            ),
          ],
          if (linkState.fixedDepositHost != null) ...[
            const SizedBox(height: 12),
            TallySoftButton(
              key: const Key('view-fixed-deposit'),
              onPressed: () => _openPlanRoute(
                '/deposits?assetId=${linkState.fixedDepositHost!.hostAssetId}',
              ),
              child: const Text('查看所属定期存款'),
            ),
          ],
          if (linkedDebt != null) ...[
            const SizedBox(height: 12),
            TallySoftButton(
              key: const Key('view-debt-project'),
              onPressed: () => _openPlanRoute('/debts/${linkedDebt.id}'),
              child: Text(isDepositDebt ? '查看所属押金' : '查看所属借贷'),
            ),
          ],
          if (error != null)
            Text(error!, style: TextStyle(color: theme.colorScheme.error)),
          const SizedBox(height: 16),
          if (generated)
            TallySoftButton(
              key: const Key('view-fee-parent'),
              onPressed: () => _openFeeParentRecord(feeParent),
              child: const Text('查看所属转账'),
            )
          else ...[
            if (isAdvance && !advanceSettled) ...[
              TallySoftButton(
                key: const Key('settle-advance'),
                onPressed: busy ? null : () => _settleAdvance(r),
                child: const Text('结算转为正式账单'),
              ),
              const SizedBox(height: 10),
            ],
            if (refundable) ...[
              TallySoftButton(
                key: const Key('add-refund'),
                onPressed: busy ? null : () => _addLink(r, refund: true),
                child: const Text('退款'),
              ),
              const SizedBox(height: 10),
            ],
            if (r.type == RecordType.reimbursable && !isPlanLinked) ...[
              TallySoftButton(
                key: const Key('add-reimbursement'),
                onPressed: busy ? null : () => _addLink(r, refund: false),
                child: const Text('登记报销款'),
              ),
              const SizedBox(height: 10),
            ],
            if (anyEditable && duplicable) ...[
              Row(
                children: [
                  Expanded(
                    child: TallySoftButton(
                      key: const Key('edit'),
                      onPressed: busy
                          ? null
                          : () {
                              if (standaloneAdjustEditable) {
                                unawaited(
                                  showBalanceAdjustEditSheetOrDialog(
                                    context: context,
                                    ref: ref,
                                    record: r,
                                  ),
                                );
                              } else {
                                _openEditRecord(r.recordId);
                              }
                            },
                      child: const Text('编辑'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TallySoftButton(
                      key: const Key('duplicate-record'),
                      onPressed: busy
                          ? null
                          : () => _openDuplicateRecord(r.recordId),
                      child: const Text('复制'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
            ] else if (anyEditable) ...[
              TallySoftButton(
                key: const Key('edit'),
                onPressed: busy
                    ? null
                    : () {
                        if (standaloneAdjustEditable) {
                          unawaited(
                            showBalanceAdjustEditSheetOrDialog(
                              context: context,
                              ref: ref,
                              record: r,
                            ),
                          );
                        } else {
                          _openEditRecord(r.recordId);
                        }
                      },
                child: const Text('编辑'),
              ),
              const SizedBox(height: 10),
            ] else if (duplicable) ...[
              TallySoftButton(
                key: const Key('duplicate-record'),
                onPressed: busy ? null : () => _openDuplicateRecord(r.recordId),
                child: const Text('复制'),
              ),
              const SizedBox(height: 10),
            ],
            if (!linkState.isDeleteLocked &&
                !isSyncDeductionSettledDepositPrincipal)
              TextButton(
                key: const Key('delete'),
                onPressed: busy ? null : () => _delete(r),
                child: Text(busy ? '删除中…' : '删除'),
              ),
          ],
        ],
      );
    });

    if (widget.embeddedInPane) {
      final receiptAction = buildReceiptAction();
      return Material(
        color: theme.colorScheme.surface,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 52,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '账单详情',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    ?receiptAction,
                    IconButton(
                      key: const Key('close-record-detail-pane'),
                      tooltip: '关闭详情 (Esc)',
                      icon: const Icon(Icons.close_rounded),
                      onPressed: widget.onClosePane,
                    ),
                  ],
                ),
              ),
            ),
            Expanded(child: detailBody),
          ],
        ),
      );
    }

    final receiptAction = buildReceiptAction();
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final route = ModalRoute.of(context);
    final isImperative = route != null && route.settings is! Page;
    final canPopModal = isImperative
        ? Navigator.of(context).canPop()
        : ((GoRouter.maybeOf(context)?.canPop() ?? false) ||
              Navigator.of(context).canPop());
    final isDesktopModal = isCenteredModalPopupRoute(context) && canPopModal;
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: !isDesktopModal,
        title: const Text('账单详情'),
        actions: buildModalAppBarActions(
          context,
          isModal: isDesktopModal,
          onClose: () => unawaited(_popDetailRoute()),
          actions: <Widget>[?receiptAction],
        ),
      ),
      body: isDesktop
          ? Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: detailBody,
              ),
            )
          : detailBody,
    );
  }
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 56),
            child: Text(label, style: theme.textTheme.bodyLarge),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.end,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

Asset? _resolveLinkedDebtAsset(LedgerRecord r, List<Asset> assets) {
  if (r.type == RecordType.expense || r.type == RecordType.reimbursable) {
    for (final a in assets) {
      if (a.type != AssetType.debt || a.subType != AssetType.debtLend) {
        continue;
      }
      try {
        final info = LoanInfo.parse(a.loanInfo);
        if (info.isDeposit && info.deductionRecordId == r.recordId) {
          return a;
        }
      } on Failure {
        continue;
      }
    }
    return null;
  }
  if (!const {
    RecordType.borrowIn,
    RecordType.lendOut,
    RecordType.repay,
    RecordType.collect,
    RecordType.debtInterest,
  }.contains(r.type)) {
    return null;
  }
  final primaryId =
      (r.type == RecordType.borrowIn ||
          r.type == RecordType.collect ||
          (r.type == RecordType.debtInterest &&
              r.subType == RecordDirection.income))
      ? r.fromAssetId
      : r.toAssetId;
  if (primaryId != noRef) {
    final hit = assets.where((a) => a.id == primaryId).firstOrNull;
    if (hit != null && hit.type == AssetType.debt) return hit;
  }
  for (final id in [r.fromAssetId, r.toAssetId]) {
    if (id == noRef) continue;
    final hit = assets.where((a) => a.id == id).firstOrNull;
    if (hit != null && hit.type == AssetType.debt) return hit;
  }
  return null;
}

bool _isDepositDebtAsset(Asset? debt) {
  if (debt == null ||
      debt.type != AssetType.debt ||
      debt.subType != AssetType.debtLend) {
    return false;
  }
  try {
    return LoanInfo.parse(debt.loanInfo).isDeposit;
  } on Failure {
    return false;
  }
}

bool _isDeductionSettledDepositPrincipalSync(LedgerRecord r, Asset? debt) {
  if (debt == null || debt.status == AssetStatus.active) return false;
  if (r.type != RecordType.borrowIn &&
      r.type != RecordType.lendOut &&
      r.type != RecordType.repay &&
      r.type != RecordType.collect) {
    return false;
  }
  try {
    final info = LoanInfo.parse(debt.loanInfo);
    final lockedStatus =
        debt.status == AssetStatus.settled ||
        (debt.status == AssetStatus.hidden && info.manualSettled);
    return lockedStatus &&
        info.isDeposit &&
        (info.deductionRecordId != null || info.deductionMinor != null);
  } on Failure {
    return false;
  }
}

typedef _LinkDialogResult = ({
  Money amount,
  int assetId,
  DateTime recordTime,
  String remark,
});

typedef _SettleAdvanceDialogResult = ({
  Money amount,
  int assetId,
  bool finish,
  DateTime recordTime,
  String remark,
});

void _persistDetailDateTimeStyles({
  required WidgetRef ref,
  required CommandIds styleIds,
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
        commandId: styleIds.forPayload([
          'detail-dialog-dt-style',
          seq,
          updated.toJson(),
        ]),
        config: updated,
      );
    } catch (_) {}
  }());
}

class _LinkDialog extends ConsumerStatefulWidget {
  const _LinkDialog({
    required this.title,
    required this.assets,
    required this.initialAsset,
    this.currencySymbol = '¥',
  });
  final String title;
  final List<Asset> assets;
  final int initialAsset;
  final String currencySymbol;
  @override
  ConsumerState<_LinkDialog> createState() => _LinkDialogState();
}

class _LinkDialogState extends ConsumerState<_LinkDialog> {
  final amount = TextEditingController();
  final remark = TextEditingController();
  final styleIds = CommandIds();
  int _styleSeq = 0;
  DateTime selectedTime = DateTime.now();
  RecordDatePickerStyle? _localDateStyle;
  RecordTimePickerStyle? _localTimeStyle;
  bool _pickingDateTime = false;
  bool _hasOpenedTimePicker = false;
  late int assetId = widget.assets.any((a) => a.id == widget.initialAsset)
      ? widget.initialAsset
      : noRef;
  String? error;

  @override
  void dispose() {
    amount.dispose();
    remark.dispose();
    super.dispose();
  }

  void _enterTimePicker() {
    FocusScope.of(context).unfocus();
    setState(() {
      _hasOpenedTimePicker = true;
      _pickingDateTime = true;
    });
  }

  void _submit() {
    try {
      final money = _parseAmount(amount.text);
      if (money.units <= BigInt.zero) {
        setState(() => error = '金额须大于 0');
        return;
      }
      Navigator.pop<_LinkDialogResult>(context, (
        amount: money,
        assetId: assetId,
        recordTime: selectedTime,
        remark: remark.text.trim(),
      ));
    } catch (e) {
      setState(() => error = safeMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final diyConfig =
        ref.watch(diyToolbarConfigProvider).value ??
        DiyToolbarConfig.defaults();
    final effectiveDateStyle = _localDateStyle ?? diyConfig.datePickerStyle;
    final effectiveTimeStyle = _localTimeStyle ?? diyConfig.timePickerStyle;

    return SizedBox(
      key: const Key('link-adaptive-panel'),
      width: double.infinity,
      child: _pickingDateTime
          ? EmbeddedRecordDateTimePicker(
              title: '选择日期时间',
              initialDateTime: selectedTime,
              firstDate: DateTime(2000),
              lastDate: DateTime(2100, 12, 31),
              initialDateWheelStyle:
                  effectiveDateStyle == RecordDatePickerStyle.wheel,
              initialTimeDialStyle:
                  effectiveTimeStyle == RecordTimePickerStyle.dial,
              onStyleChanged:
                  ({required dateWheelStyle, required timeDialStyle}) {
                    final nextDate = dateWheelStyle
                        ? RecordDatePickerStyle.wheel
                        : RecordDatePickerStyle.calendar;
                    final nextTime = timeDialStyle
                        ? RecordTimePickerStyle.dial
                        : RecordTimePickerStyle.wheel;
                    _localDateStyle = nextDate;
                    _localTimeStyle = nextTime;
                    _persistDetailDateTimeStyles(
                      ref: ref,
                      styleIds: styleIds,
                      nextSeq: () => _styleSeq++,
                      nextDate: nextDate,
                      nextTime: nextTime,
                    );
                  },
              onBack: () => setState(() => _pickingDateTime = false),
              onConfirm: (res) => setState(() {
                selectedTime = res.dateTime;
                _localDateStyle = res.dateWheelStyle
                    ? RecordDatePickerStyle.wheel
                    : RecordDatePickerStyle.calendar;
                _localTimeStyle = res.timeDialStyle
                    ? RecordTimePickerStyle.dial
                    : RecordTimePickerStyle.wheel;
                _pickingDateTime = false;
              }),
            )
          : SingleChildScrollView(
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
                            widget.title,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        CloseButton(
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                      ],
                    )
                  else
                    Text(
                      widget.title,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  const SizedBox(height: 16),
                  TextField(
                    key: const Key('link-amount'),
                    controller: amount,
                    autofocus: !_hasOpenedTimePicker,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    inputFormatters: _amountInputFormatters,
                    decoration: InputDecoration(
                      labelText: '金额',
                      prefixText: '${widget.currencySymbol} ',
                      errorText: error,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TallySelectField<int>(
                    label: '入账账户',
                    value: assetId,
                    options: [
                      const TallySelectOption<int>(value: noRef, label: '不选账户'),
                      for (final a in widget.assets)
                        TallySelectOption<int>(value: a.id, label: a.name),
                    ],
                    onChanged: (v) => setState(() => assetId = v),
                  ),
                  const SizedBox(height: 12),
                  TallyDateFormField(
                    key: const Key('link-datetime-tile'),
                    label: '日期时间',
                    valueText: formatDateTime(selectedTime),
                    onTap: _enterTimePicker,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const Key('link-remark'),
                    controller: remark,
                    maxLength: 200,
                    decoration: const InputDecoration(
                      labelText: '备注（可选）',
                      counterText: '',
                    ),
                  ),
                  const SizedBox(height: 20),
                  if (isDialog)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('取消'),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          key: const Key('link-save'),
                          onPressed: _submit,
                          child: const Text('保存'),
                        ),
                      ],
                    )
                  else
                    Row(
                      children: [
                        Expanded(
                          child: TallySoftButton(
                            onPressed: () => Navigator.pop(context),
                            child: const Text('取消'),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: FilledButton(
                            key: const Key('link-save'),
                            onPressed: _submit,
                            child: const Text('保存'),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),
    );
  }
}

class _SettleAdvanceDialog extends ConsumerStatefulWidget {
  const _SettleAdvanceDialog({
    required this.isIncome,
    required this.defaultAmount,
    required this.assets,
    required this.initialAsset,
    this.currencySymbol = '¥',
  });
  final bool isIncome;
  final String defaultAmount;
  final List<Asset> assets;
  final int initialAsset;
  final String currencySymbol;
  @override
  ConsumerState<_SettleAdvanceDialog> createState() =>
      _SettleAdvanceDialogState();
}

class _SettleAdvanceDialogState extends ConsumerState<_SettleAdvanceDialog> {
  late final amount = TextEditingController(text: widget.defaultAmount);
  final remark = TextEditingController();
  final styleIds = CommandIds();
  int _styleSeq = 0;
  DateTime selectedTime = DateTime.now();
  RecordDatePickerStyle? _localDateStyle;
  RecordTimePickerStyle? _localTimeStyle;
  bool _pickingDateTime = false;
  bool _hasOpenedTimePicker = false;
  late int assetId = widget.assets.any((a) => a.id == widget.initialAsset)
      ? widget.initialAsset
      : noRef;
  bool finish = true;
  String? error;

  @override
  void dispose() {
    amount.dispose();
    remark.dispose();
    super.dispose();
  }

  void _enterTimePicker() {
    FocusScope.of(context).unfocus();
    setState(() {
      _hasOpenedTimePicker = true;
      _pickingDateTime = true;
    });
  }

  void _submit() {
    try {
      final money = _parseAmount(amount.text);
      if (money.units <= BigInt.zero) {
        setState(() => error = '结算金额须大于 0');
        return;
      }
      Navigator.pop<_SettleAdvanceDialogResult>(context, (
        amount: money,
        assetId: assetId,
        finish: finish,
        recordTime: selectedTime,
        remark: remark.text.trim(),
      ));
    } catch (e) {
      setState(() => error = safeMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final diyConfig =
        ref.watch(diyToolbarConfigProvider).value ??
        DiyToolbarConfig.defaults();
    final effectiveDateStyle = _localDateStyle ?? diyConfig.datePickerStyle;
    final effectiveTimeStyle = _localTimeStyle ?? diyConfig.timePickerStyle;

    return SizedBox(
      key: const Key('settle-adaptive-panel'),
      width: double.infinity,
      child: _pickingDateTime
          ? EmbeddedRecordDateTimePicker(
              title: '选择结算时间',
              initialDateTime: selectedTime,
              firstDate: DateTime(2000),
              lastDate: DateTime(2100, 12, 31),
              initialDateWheelStyle:
                  effectiveDateStyle == RecordDatePickerStyle.wheel,
              initialTimeDialStyle:
                  effectiveTimeStyle == RecordTimePickerStyle.dial,
              onStyleChanged:
                  ({required dateWheelStyle, required timeDialStyle}) {
                    final nextDate = dateWheelStyle
                        ? RecordDatePickerStyle.wheel
                        : RecordDatePickerStyle.calendar;
                    final nextTime = timeDialStyle
                        ? RecordTimePickerStyle.dial
                        : RecordTimePickerStyle.wheel;
                    _localDateStyle = nextDate;
                    _localTimeStyle = nextTime;
                    _persistDetailDateTimeStyles(
                      ref: ref,
                      styleIds: styleIds,
                      nextSeq: () => _styleSeq++,
                      nextDate: nextDate,
                      nextTime: nextTime,
                    );
                  },
              onBack: () => setState(() => _pickingDateTime = false),
              onConfirm: (res) => setState(() {
                selectedTime = res.dateTime;
                _localDateStyle = res.dateWheelStyle
                    ? RecordDatePickerStyle.wheel
                    : RecordDatePickerStyle.calendar;
                _localTimeStyle = res.timeDialStyle
                    ? RecordTimePickerStyle.dial
                    : RecordTimePickerStyle.wheel;
                _pickingDateTime = false;
              }),
            )
          : SingleChildScrollView(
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
                            widget.isIncome ? '结算预收款' : '结算预支款',
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        CloseButton(
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                      ],
                    )
                  else
                    Text(
                      widget.isIncome ? '结算预收款' : '结算预支款',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  const SizedBox(height: 16),
                  TextField(
                    key: const Key('settle-amount'),
                    controller: amount,
                    autofocus: !_hasOpenedTimePicker,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    inputFormatters: _amountInputFormatters,
                    decoration: InputDecoration(
                      labelText: '实际结算金额',
                      prefixText: '${widget.currencySymbol} ',
                      errorText: error,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TallySelectField<int>(
                    label: widget.isIncome ? '收款账户' : '扣款账户',
                    value: assetId,
                    options: [
                      const TallySelectOption<int>(value: noRef, label: '不选账户'),
                      for (final a in widget.assets)
                        TallySelectOption<int>(value: a.id, label: a.name),
                    ],
                    onChanged: (v) => setState(() => assetId = v),
                  ),
                  const SizedBox(height: 12),
                  TallyDateFormField(
                    key: const Key('settle-datetime-tile'),
                    label: '结算时间',
                    valueText: formatDateTime(selectedTime),
                    onTap: _enterTimePicker,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const Key('settle-remark'),
                    controller: remark,
                    maxLength: 200,
                    decoration: const InputDecoration(
                      labelText: '备注（可选，留空沿用原备注）',
                      counterText: '',
                    ),
                  ),
                  const SizedBox(height: 6),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('结清本笔预收/预支'),
                    subtitle: const Text('取消勾选则按部分结算保留剩余待结金额'),
                    value: finish,
                    onChanged: (v) => setState(() => finish = v ?? true),
                  ),
                  const SizedBox(height: 16),
                  if (isDialog)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('取消'),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          key: const Key('settle-save'),
                          onPressed: _submit,
                          child: const Text('确认结算'),
                        ),
                      ],
                    )
                  else
                    Row(
                      children: [
                        Expanded(
                          child: TallySoftButton(
                            onPressed: () => Navigator.pop(context),
                            child: const Text('取消'),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: FilledButton(
                            key: const Key('settle-save'),
                            onPressed: _submit,
                            child: const Text('确认结算'),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),
    );
  }
}
