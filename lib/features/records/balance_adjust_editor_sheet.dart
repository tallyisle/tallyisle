import 'dart:async' show unawaited;

import 'package:drift/drift.dart' show BooleanExpressionOperators;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../data/ledger/ledger_service.dart'
    show findFixedDepositHostForRecord, findSavingsPlanIdForRecord;
import '../../domain/ledger/effects.dart' show effectiveBalanceAdjustAssetId;
import '../../domain/ledger/record_extra.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/batch_edit_rules.dart'
    show isInstallmentGeneratedRecord;
import '../../domain/rules/currency_rates.dart'
    show baseCurrency, defaultCurrencySymbol;
import '../../domain/rules/receipt_diy_rules.dart'
    show DiyToolbarConfig, RecordDatePickerStyle, RecordTimePickerStyle;
import '../../domain/rules/reconciliation.dart'
    show BalanceAdjustEditMode, ReconRecord, evaluateBalanceAdjustEdit;
import '../../domain/rules/record_keypad_calc.dart' show maxKeypadAmountMinor;
import '../assets/asset_detail_page.dart' show creditBalanceLabel;
import '../attachments/attachment_providers.dart'
    show billAttachmentServiceProvider;
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../receipt/receipt_diy_providers.dart' show diyToolbarConfigProvider;

final _unsignedAmountFormatters = <TextInputFormatter>[
  FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d{0,2}')),
];

final _signedAmountFormatters = <TextInputFormatter>[
  FilteringTextInputFormatter.allow(RegExp(r'^-?\d*\.?\d{0,2}')),
];

Money _parseUnsignedInput(String text, String currencyCode) {
  final t = text.trim();
  if (t.isEmpty || t == '.') {
    throw const Failure(FailureCode.validation, '请输入有效金额');
  }
  final noTrailingDot = t.endsWith('.') ? t.substring(0, t.length - 1) : t;
  final normalized = noTrailingDot.startsWith('.')
      ? '0$noTrailingDot'
      : noTrailingDot;
  final parsed = Money.parse(normalized, currency: currencyCode);
  if (parsed.storageMinor.abs() > maxKeypadAmountMinor) {
    throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
  }
  return parsed;
}

Money _parseSignedInput(String text, String currencyCode) {
  final raw = text.trim();
  if (raw.isEmpty || raw == '-' || raw == '+' || raw == '.' || raw == '-.') {
    throw const Failure(FailureCode.validation, '请输入有效金额');
  }
  final isNeg = raw.startsWith('-');
  final body = isNeg
      ? raw.substring(1)
      : (raw.startsWith('+') ? raw.substring(1) : raw);
  final unsigned = _parseUnsignedInput(body, currencyCode);
  return isNeg ? Money.minor(-unsigned.storageMinor, currencyCode) : unsigned;
}

String _formatSignedDiff(BigInt minor, String symbol) {
  if (minor > BigInt.zero) {
    return '+$symbol${formatMinor(minor)}';
  }
  if (minor < BigInt.zero) {
    return '-$symbol${formatMinor(-minor)}';
  }
  return '$symbol${formatMinor(BigInt.zero)}';
}

/// Opens the single-layer adaptive editor (mobile bottom sheet / desktop
/// centered dialog) for a standalone `type = 4` (`RecordType.balanceAdjust`)
/// record (`docs/modules/core-ledger-flow.md` R7).
///
/// Returns `true` when the adjustment was saved.
Future<bool> showBalanceAdjustEditSheetOrDialog({
  required BuildContext context,
  required WidgetRef ref,
  required LedgerRecord record,
}) async {
  void showToast(String msg) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  final AppDatabase db;
  try {
    db = await ref.read(databaseProvider.future);
  } catch (e) {
    showToast(safeMessage(e));
    return false;
  }

  final cachedCurrencies = ref.read(currenciesProvider).value;
  final snapshot = await db
      .transaction<
        ({
          LedgerRecord? freshRecord,
          Asset? asset,
          String? currencyCode,
          String? currencySymbol,
          List<ReconRecord>? accountRecords,
          String? errorToast,
        })
      >(() async {
        final fresh = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(record.recordId))).getSingleOrNull();
        if (fresh == null) {
          return (
            freshRecord: null,
            asset: null,
            currencyCode: null,
            currencySymbol: null,
            accountRecords: null,
            errorToast: '账单不存在或已删除',
          );
        }
        if (fresh.type != RecordType.balanceAdjust) {
          return (
            freshRecord: null,
            asset: null,
            currencyCode: null,
            currencySymbol: null,
            accountRecords: null,
            errorToast: '该记录不是余额变更流水',
          );
        }
        if (isInstallmentGeneratedRecord(fresh.installment) ||
            await findSavingsPlanIdForRecord(db, fresh.recordId) != null ||
            await findFixedDepositHostForRecord(db, fresh.recordId) != null) {
          return (
            freshRecord: null,
            asset: null,
            currencyCode: null,
            currencySymbol: null,
            accountRecords: null,
            errorToast: '定期存款或计划关联账单不支持直接编辑，请前往所属计划管理',
          );
        }

        final assetId = effectiveBalanceAdjustAssetId(
          fresh.fromAssetId,
          fresh.assetId,
        );
        if (assetId == noRef || assetId <= 0) {
          return (
            freshRecord: null,
            asset: null,
            currencyCode: null,
            currencySymbol: null,
            accountRecords: null,
            errorToast: '余额变更记录缺少关联账户',
          );
        }
        final asset = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(assetId))).getSingleOrNull();
        if (asset == null || asset.type == AssetType.debt) {
          return (
            freshRecord: null,
            asset: null,
            currencyCode: null,
            currencySymbol: null,
            accountRecords: null,
            errorToast: '关联账户不存在或不支持余额变更编辑',
          );
        }

        final currencyCode = normalizeCurrency(asset.currency) ?? baseCurrency;
        var currencySymbol = defaultCurrencySymbol(currencyCode);
        final currencies =
            cachedCurrencies ?? await db.select(db.currencies).get();
        for (final c in currencies) {
          if (normalizeCurrency(c.code) == currencyCode &&
              c.symbol.trim().isNotEmpty) {
            currencySymbol = c.symbol.trim();
            break;
          }
        }

        final liveRows =
            await (db.select(db.records)..where(
                  (t) =>
                      t.assetId.equals(assetId) |
                      t.fromAssetId.equals(assetId) |
                      t.toAssetId.equals(assetId),
                ))
                .get();
        final accountRecords = <ReconRecord>[
          for (final r in liveRows)
            ReconRecord(
              id: r.recordId,
              type: r.type,
              subType: r.subType,
              moneyMinor: r.moneyMinor,
              discountMinor: r.discountMinor,
              recordTime: r.recordTime,
              assetId: r.assetId,
              fromAssetId: r.fromAssetId,
              toAssetId: r.toAssetId,
              currency: RecordExtra.parse(r.extraInfo).currency,
            ),
        ];

        return (
          freshRecord: fresh,
          asset: asset,
          currencyCode: currencyCode,
          currencySymbol: currencySymbol,
          accountRecords: accountRecords,
          errorToast: null,
        );
      });

  if (snapshot.errorToast != null) {
    showToast(snapshot.errorToast!);
    return false;
  }

  if (!context.mounted) return false;
  final saved = await showTallyAdaptiveSheetOrDialog<bool>(
    context: context,
    maxDialogWidth: 440,
    builder: (_) => _BalanceAdjustEditorSheet(
      record: snapshot.freshRecord!,
      asset: snapshot.asset!,
      currencyCode: snapshot.currencyCode!,
      currencySymbol: snapshot.currencySymbol!,
      accountRecords: snapshot.accountRecords!,
    ),
  );
  return saved == true;
}

class _BalanceAdjustEditorSheet extends ConsumerStatefulWidget {
  const _BalanceAdjustEditorSheet({
    required this.record,
    required this.asset,
    required this.currencyCode,
    required this.currencySymbol,
    required this.accountRecords,
  });

  final LedgerRecord record;
  final Asset asset;
  final String currencyCode;
  final String currencySymbol;
  final List<ReconRecord> accountRecords;

  @override
  ConsumerState<_BalanceAdjustEditorSheet> createState() =>
      _BalanceAdjustEditorSheetState();
}

class _BalanceAdjustEditorSheetState
    extends ConsumerState<_BalanceAdjustEditorSheet> {
  final _ids = CommandIds();
  final _styleIds = CommandIds();
  int _opSeq = 0;
  int _styleSeq = 0;

  BalanceAdjustEditMode _mode = BalanceAdjustEditMode.targetBalance;
  bool _deltaIsPositive = true;
  late final TextEditingController _targetCtrl;
  late final TextEditingController _deltaCtrl;
  late final TextEditingController _remarkCtrl;
  late int _selectedTimeMs;

  RecordDatePickerStyle? _localDateStyle;
  RecordTimePickerStyle? _localTimeStyle;
  bool _pickingDateTime = false;
  bool _hasOpenedTimePicker = false;
  bool _saving = false;
  String? _submitError;

  bool get _isCredit => widget.asset.type == AssetType.credit;

  @override
  void initState() {
    super.initState();
    _selectedTimeMs = widget.record.recordTime;
    final initialEval = evaluateBalanceAdjustEdit(
      accountId: widget.asset.id,
      accountCurrency: widget.asset.currency,
      fixedDepositInfo: widget.asset.fixedDepositInfo,
      currentAssetBalanceMinor: widget.asset.balanceMinor,
      editingRecordId: widget.record.recordId,
      oldDiffMinor: widget.record.moneyMinor,
      targetRecordTimeMs: _selectedTimeMs,
      accountRecords: widget.accountRecords,
      mode: BalanceAdjustEditMode.signedDelta,
      signedDeltaMinor: widget.record.moneyMinor,
    );
    final displayedTargetMinor = _isCredit
        ? -initialEval.afterBalanceAtTargetTimeMinor
        : initialEval.afterBalanceAtTargetTimeMinor;
    _targetCtrl = TextEditingController(
      text: formatMinor(displayedTargetMinor),
    );
    _deltaIsPositive = widget.record.moneyMinor >= BigInt.zero;
    _deltaCtrl = TextEditingController(
      text: formatMinor(widget.record.moneyMinor.abs()),
    );
    _remarkCtrl = TextEditingController(text: widget.record.remark);

    _targetCtrl.addListener(_onFieldChanged);
    _deltaCtrl.addListener(_onFieldChanged);
  }

  @override
  void dispose() {
    _targetCtrl
      ..removeListener(_onFieldChanged)
      ..dispose();
    _deltaCtrl
      ..removeListener(_onFieldChanged)
      ..dispose();
    _remarkCtrl.dispose();
    super.dispose();
  }

  void _onFieldChanged() {
    if (mounted) {
      setState(() => _submitError = null);
    }
  }

  void _persistDateTimeStyles({
    required RecordDatePickerStyle nextDate,
    required RecordTimePickerStyle nextTime,
  }) {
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
        final updated = base.copyWithStyles(
          datePickerStyle: nextDate,
          timePickerStyle: nextTime,
        );
        await service.saveDiyToolbarConfig(
          commandId: _styleIds.forPayload([
            'balance-adjust-dt-style',
            seq,
            updated.toJson(),
          ]),
          config: updated,
        );
      } catch (_) {}
    }());
  }

  ({
    ({
      BigInt beforeBalanceAtTargetTimeMinor,
      BigInt newDiffMinor,
      BigInt afterBalanceAtTargetTimeMinor,
      BigInt projectedCurrentBalanceMinor,
    })?
    eval,
    Money? targetMoney,
    Money? signedDeltaMoney,
    String? errorMessage,
  })
  _computeLiveState() {
    try {
      if (_mode == BalanceAdjustEditMode.targetBalance) {
        final entered = _parseSignedInput(
          _targetCtrl.text,
          widget.currencyCode,
        );
        final actualTargetMinor = _isCredit
            ? -entered.storageMinor
            : entered.storageMinor;
        final eval = evaluateBalanceAdjustEdit(
          accountId: widget.asset.id,
          accountCurrency: widget.asset.currency,
          fixedDepositInfo: widget.asset.fixedDepositInfo,
          currentAssetBalanceMinor: widget.asset.balanceMinor,
          editingRecordId: widget.record.recordId,
          oldDiffMinor: widget.record.moneyMinor,
          targetRecordTimeMs: _selectedTimeMs,
          accountRecords: widget.accountRecords,
          mode: BalanceAdjustEditMode.targetBalance,
          targetBalanceMinor: actualTargetMinor,
        );
        if (eval.newDiffMinor == BigInt.zero) {
          return (
            eval: eval,
            targetMoney: null,
            signedDeltaMoney: null,
            errorMessage: '变更差额不能为 0，若无需此次平账可直接删除该记录',
          );
        }
        if (eval.newDiffMinor.abs() > maxKeypadAmountMinor) {
          return (
            eval: eval,
            targetMoney: null,
            signedDeltaMoney: null,
            errorMessage: '金额不能超过 88888888888.00',
          );
        }
        return (
          eval: eval,
          targetMoney: Money.minor(actualTargetMinor, widget.currencyCode),
          signedDeltaMoney: Money.minor(eval.newDiffMinor, widget.currencyCode),
          errorMessage: null,
        );
      } else {
        final mag = _parseUnsignedInput(_deltaCtrl.text, widget.currencyCode);
        final signedMinor = _deltaIsPositive
            ? mag.storageMinor
            : -mag.storageMinor;
        final eval = evaluateBalanceAdjustEdit(
          accountId: widget.asset.id,
          accountCurrency: widget.asset.currency,
          fixedDepositInfo: widget.asset.fixedDepositInfo,
          currentAssetBalanceMinor: widget.asset.balanceMinor,
          editingRecordId: widget.record.recordId,
          oldDiffMinor: widget.record.moneyMinor,
          targetRecordTimeMs: _selectedTimeMs,
          accountRecords: widget.accountRecords,
          mode: BalanceAdjustEditMode.signedDelta,
          signedDeltaMinor: signedMinor,
        );
        if (signedMinor == BigInt.zero) {
          return (
            eval: eval,
            targetMoney: null,
            signedDeltaMoney: null,
            errorMessage: '变更差额不能为 0，若无需此次平账可直接删除该记录',
          );
        }
        return (
          eval: eval,
          targetMoney: Money.minor(
            eval.afterBalanceAtTargetTimeMinor,
            widget.currencyCode,
          ),
          signedDeltaMoney: Money.minor(signedMinor, widget.currencyCode),
          errorMessage: null,
        );
      }
    } on Failure catch (e) {
      return (
        eval: null,
        targetMoney: null,
        signedDeltaMoney: null,
        errorMessage: e.message,
      );
    } catch (e) {
      return (
        eval: null,
        targetMoney: null,
        signedDeltaMoney: null,
        errorMessage: safeMessage(e),
      );
    }
  }

  void _switchMode(BalanceAdjustEditMode nextMode) {
    if (nextMode == _mode) return;
    final current = _computeLiveState();
    setState(() {
      if (current.eval != null) {
        final ev = current.eval!;
        if (nextMode == BalanceAdjustEditMode.signedDelta) {
          if (ev.newDiffMinor != BigInt.zero) {
            _deltaIsPositive = ev.newDiffMinor >= BigInt.zero;
          }
          _deltaCtrl.text = formatMinor(ev.newDiffMinor.abs());
        } else {
          final displayedTarget = _isCredit
              ? -ev.afterBalanceAtTargetTimeMinor
              : ev.afterBalanceAtTargetTimeMinor;
          _targetCtrl.text = formatMinor(displayedTarget);
        }
      }
      _mode = nextMode;
      _submitError = null;
    });
  }

  void _enterDateTimePicker() {
    FocusScope.of(context).unfocus();
    setState(() {
      _hasOpenedTimePicker = true;
      _pickingDateTime = true;
    });
  }

  Future<void> _submit() async {
    if (_saving) return;
    final state = _computeLiveState();
    if (state.eval == null || state.errorMessage != null) {
      setState(() => _submitError = state.errorMessage ?? '请输入有效金额');
      return;
    }

    setState(() {
      _saving = true;
      _submitError = null;
    });
    try {
      final service = await ref.read(ledgerServiceProvider.future);
      final trimmedRemark = _remarkCtrl.text.trim();
      final seq = _opSeq++;
      await service.updateBalanceAdjustment(
        commandId: _ids.forPayload([
          'ui-update-balance-adjust',
          widget.record.recordId,
          _mode.name,
          state.targetMoney?.toJson(),
          state.signedDeltaMoney?.toJson(),
          _selectedTimeMs,
          trimmedRemark,
          seq,
        ]),
        recordId: widget.record.recordId,
        mode: _mode,
        targetBalance: _mode == BalanceAdjustEditMode.targetBalance
            ? state.targetMoney
            : null,
        signedDelta: _mode == BalanceAdjustEditMode.signedDelta
            ? state.signedDeltaMoney
            : null,
        recordTime: _selectedTimeMs,
        remark: trimmedRemark,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (mounted) {
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _submitError = safeMessage(e));
      }
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final diyConfig =
        ref.watch(diyToolbarConfigProvider).value ??
        DiyToolbarConfig.defaults();
    final effectiveDateStyle = _localDateStyle ?? diyConfig.datePickerStyle;
    final effectiveTimeStyle = _localTimeStyle ?? diyConfig.timePickerStyle;
    final currentDateTime = DateTime.fromMillisecondsSinceEpoch(
      _selectedTimeMs,
    );

    if (_pickingDateTime) {
      return SizedBox(
        key: const Key('balance_adjust_datetime_picker_panel'),
        width: double.infinity,
        child: EmbeddedRecordDateTimePicker(
          title: '选择日期时间',
          initialDateTime: currentDateTime,
          firstDate: DateTime(2000),
          lastDate: DateTime(2100, 12, 31),
          initialDateWheelStyle:
              effectiveDateStyle == RecordDatePickerStyle.wheel,
          initialTimeDialStyle:
              effectiveTimeStyle == RecordTimePickerStyle.dial,
          onStyleChanged: ({required dateWheelStyle, required timeDialStyle}) {
            final nextDate = dateWheelStyle
                ? RecordDatePickerStyle.wheel
                : RecordDatePickerStyle.calendar;
            final nextTime = timeDialStyle
                ? RecordTimePickerStyle.dial
                : RecordTimePickerStyle.wheel;
            _localDateStyle = nextDate;
            _localTimeStyle = nextTime;
            _persistDateTimeStyles(nextDate: nextDate, nextTime: nextTime);
          },
          onBack: () => setState(() => _pickingDateTime = false),
          onConfirm: (res) => setState(() {
            final picked = res.dateTime;
            final sameMinute =
                picked.year == currentDateTime.year &&
                picked.month == currentDateTime.month &&
                picked.day == currentDateTime.day &&
                picked.hour == currentDateTime.hour &&
                picked.minute == currentDateTime.minute;
            if (!sameMinute) {
              _selectedTimeMs = picked.millisecondsSinceEpoch;
            }
            _localDateStyle = res.dateWheelStyle
                ? RecordDatePickerStyle.wheel
                : RecordDatePickerStyle.calendar;
            _localTimeStyle = res.timeDialStyle
                ? RecordTimePickerStyle.dial
                : RecordTimePickerStyle.wheel;
            _submitError = null;
            _pickingDateTime = false;
          }),
        ),
      );
    }

    final live = _computeLiveState();
    final activeError = _submitError ?? live.errorMessage;
    final eval = live.eval;
    final sym = widget.currencySymbol;
    final oldDiffText = _formatSignedDiff(widget.record.moneyMinor, sym);

    final String previewText;
    final bool previewIsError;
    if (activeError != null) {
      previewText = activeError;
      previewIsError = true;
    } else if (eval != null) {
      final newDiffText = _formatSignedDiff(eval.newDiffMinor, sym);
      if (_isCredit) {
        previewText =
            '平账差额：$oldDiffText → $newDiffText · 当前账户状态将变为 ${creditBalanceLabel(eval.projectedCurrentBalanceMinor)}';
      } else {
        previewText =
            '平账差额：$oldDiffText → $newDiffText · 当前账户余额将变为 ${formatCurrencyMinor(eval.projectedCurrentBalanceMinor, sym)}';
      }
      previewIsError = false;
    } else {
      previewText = '请输入有效金额';
      previewIsError = true;
    }

    final targetModeLabel = _isCredit ? '调后欠款' : '调后余额';

    return PopScope(
      canPop: !_saving,
      child: SingleChildScrollView(
        key: const Key('balance_adjust_editor_sheet'),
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
                      '编辑余额变更',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  CloseButton(
                    onPressed: _saving
                        ? null
                        : () => Navigator.of(context).pop(false),
                  ),
                ],
              )
            else
              Text(
                '编辑余额变更',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            const SizedBox(height: 8),
            Row(
              children: [
                AssetIconAvatar(
                  iconKey: widget.asset.icon,
                  colorHex: widget.asset.color,
                  name: widget.asset.name,
                  assetType: widget.asset.type,
                  subType: widget.asset.subType,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    widget.asset.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<BalanceAdjustEditMode>(
                key: const Key('balance_adjust_mode_segmented'),
                showSelectedIcon: false,
                segments: [
                  ButtonSegment<BalanceAdjustEditMode>(
                    value: BalanceAdjustEditMode.targetBalance,
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        targetModeLabel,
                        maxLines: 1,
                        softWrap: false,
                      ),
                    ),
                  ),
                  const ButtonSegment<BalanceAdjustEditMode>(
                    value: BalanceAdjustEditMode.signedDelta,
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('变更差额', maxLines: 1, softWrap: false),
                    ),
                  ),
                ],
                selected: <BalanceAdjustEditMode>{_mode},
                onSelectionChanged: _saving
                    ? null
                    : (s) => _switchMode(s.first),
              ),
            ),
            const SizedBox(height: 12),
            if (_mode == BalanceAdjustEditMode.targetBalance)
              TextField(
                key: const Key('balance_adjust_target_input'),
                controller: _targetCtrl,
                enabled: !_saving,
                autofocus: !_hasOpenedTimePicker,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                  signed: true,
                ),
                inputFormatters: _signedAmountFormatters,
                decoration: InputDecoration(
                  labelText: _isCredit ? '该时点调后欠款（溢存款填负数）' : '该时点调后余额',
                  prefixText: '$sym ',
                ),
              )
            else ...[
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<bool>(
                  key: const Key('balance_adjust_sign_segmented'),
                  showSelectedIcon: false,
                  segments: [
                    ButtonSegment<bool>(
                      value: true,
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          _isCredit ? '减少欠款' : '增加余额',
                          maxLines: 1,
                          softWrap: false,
                        ),
                      ),
                    ),
                    ButtonSegment<bool>(
                      value: false,
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          _isCredit ? '增加欠款' : '减少余额',
                          maxLines: 1,
                          softWrap: false,
                        ),
                      ),
                    ),
                  ],
                  selected: <bool>{_deltaIsPositive},
                  onSelectionChanged: _saving
                      ? null
                      : (s) => setState(() {
                          _deltaIsPositive = s.first;
                          _submitError = null;
                        }),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                key: const Key('balance_adjust_delta_input'),
                controller: _deltaCtrl,
                enabled: !_saving,
                autofocus: !_hasOpenedTimePicker,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                inputFormatters: _unsignedAmountFormatters,
                decoration: InputDecoration(
                  labelText: '变更差额',
                  prefixText: '$sym ',
                ),
              ),
            ],
            const SizedBox(height: 12),
            TallyDateFormField(
              key: const Key('balance_adjust_datetime_field'),
              label: '日期时间',
              valueText: formatDateTime(currentDateTime),
              onTap: _saving ? null : _enterDateTimePicker,
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('balance_adjust_remark_input'),
              controller: _remarkCtrl,
              enabled: !_saving,
              maxLength: widget.record.remark.length > 200 ? 2000 : 200,
              decoration: const InputDecoration(
                labelText: '备注（可选）',
                counterText: '',
              ),
            ),
            const SizedBox(height: 12),
            Container(
              key: const Key('balance_adjust_preview_banner'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: previewIsError
                    ? cs.errorContainer.withValues(alpha: 0.55)
                    : tallyNestedSurfaceColor(cs),
                borderRadius: BorderRadius.circular(kTallyNestedRadius),
              ),
              child: Text(
                previewText,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: previewIsError ? cs.error : cs.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ),
            const SizedBox(height: 18),
            if (isDialog)
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TallySoftButton(
                    onPressed: _saving
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 10),
                  FilledButton(
                    key: const Key('balance_adjust_save_button'),
                    onPressed: (_saving || activeError != null || eval == null)
                        ? null
                        : _submit,
                    child: Text(_saving ? '保存中…' : '保存'),
                  ),
                ],
              )
            else
              Row(
                children: [
                  Expanded(
                    child: TallySoftButton(
                      onPressed: _saving
                          ? null
                          : () => Navigator.of(context).pop(false),
                      child: const Text('取消'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      key: const Key('balance_adjust_save_button'),
                      onPressed:
                          (_saving || activeError != null || eval == null)
                          ? null
                          : _submit,
                      child: Text(_saving ? '保存中…' : '保存'),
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
