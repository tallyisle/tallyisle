import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../data/ledger/ledger_service.dart' show findAssetReferenceReason;
import '../../domain/ledger/asset_json.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/bank_icon_catalog.dart';
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../receipt/receipt_diy_providers.dart'
    show DiyToolbarConfig, diyToolbarConfigProvider, prefKeyRecordDiyToolbar;

final _maxAssetAmount = Money.parse('88888888888.00');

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
  if (money.units > _maxAssetAmount.units) {
    throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
  }
  return money;
}

/// Label for a credit-account day setting.
String creditDayLabel(int day) => switch (day) {
  endOfMonthDay => '月底',
  unsetDay => '未设置',
  _ => '每月 $day 日',
};

/// Label for a credit-account repayment mode option.
String creditRepaymentModeLabel(CreditRepaymentMode mode) => switch (mode) {
  CreditRepaymentMode.fixedDay => '固定每月单日',
  CreditRepaymentMode.fixedRange => '固定日期范围',
  CreditRepaymentMode.afterBillDays => '账单日后固定天数',
  CreditRepaymentMode.afterBillRange => '账单日后天数范围',
  CreditRepaymentMode.unset => '不设固定还款日',
};

/// Formats a fixed-day repayment range (same-month, end-of-month, or cross-month).
String creditRepaymentRangeDayLabel(int startDay, int endDay) {
  if (endDay == unsetDay || endDay == startDay) {
    return creditDayLabel(startDay);
  }
  if (startDay == endOfMonthDay) {
    return '月底～次月 $endDay 日';
  }
  if (endDay == endOfMonthDay) {
    return '每月 $startDay 日～月底';
  }
  if (endDay < startDay) {
    return '每月 $startDay 日～次月 $endDay 日';
  }
  return '每月 $startDay～$endDay 日';
}

/// Human-readable repayment schedule summary for credit account detail headers.
String creditRepaymentSummaryLabel(CreditInfo info) =>
    switch (info.repaymentMode) {
      CreditRepaymentMode.unset => '未设置',
      CreditRepaymentMode.fixedDay => creditDayLabel(info.repaymentDay),
      CreditRepaymentMode.fixedRange => creditRepaymentRangeDayLabel(
        info.repaymentDay,
        info.repaymentDayEnd,
      ),
      CreditRepaymentMode.afterBillDays => '账单日后 ${info.repaymentDay} 天',
      CreditRepaymentMode.afterBillRange =>
        '账单日后 ${info.repaymentDay}～${info.repaymentDayEnd} 天',
    };

int _defaultRangeEndDay(int startDay) {
  if (startDay == endOfMonthDay) return 3;
  if (startDay <= 27) return startDay + 3;
  if (startDay <= 29) return endOfMonthDay;
  return 3;
}

enum _AnnualFeePolicyMode { none, count, amount, either, rigid }

int? _safeSharedLimitAssetId(String? rawCreditInfo) {
  if (rawCreditInfo == null || rawCreditInfo.trim().isEmpty) return null;
  try {
    return CreditInfo.parse(rawCreditInfo).sharedLimitAssetId;
  } on Failure {
    return null;
  }
}

/// Creates ([assetId] null) or edits an account. Normal accounts and credit
/// accounts (docs/modules/credit-account.md) share this form.
class AssetEditorPage extends ConsumerStatefulWidget {
  const AssetEditorPage({super.key, this.assetId, this.initialType});
  final int? assetId;
  final int? initialType;
  @override
  ConsumerState<AssetEditorPage> createState() => _AssetEditorPageState();
}

class _AssetEditorPageState extends ConsumerState<AssetEditorPage> {
  final name = TextEditingController();
  final balance = TextEditingController();
  final limit = TextEditingController();
  final remark = TextEditingController();
  final afterDays = TextEditingController(text: '20');
  final afterDaysEnd = TextEditingController(text: '23');
  final annualFeeCount = TextEditingController(text: '6');
  final annualFeeTargetAmount = TextEditingController();
  final annualFeeAmount = TextEditingController();
  final ids = CommandIds();

  int type = AssetType.normal;
  String? selectedIcon;
  String? selectedColor;
  bool _userPickedVisual = false;
  String? currency;
  bool counted = true, busy = false, loading = true;
  bool isDefaultAccount = false;
  bool _userTouchedDefaultSwitch = false;
  int? sharedLimitAssetId;
  CreditDebtAllocationMode allocationMode =
      CreditDebtAllocationMode.newestFirst;
  int billDay = 1;
  CreditRepaymentMode repaymentMode = CreditRepaymentMode.fixedDay;
  int repaymentDay = 20;
  int repaymentDayEnd = 23;
  bool billDayCounted = true;
  int? repayAssetId;
  _AnnualFeePolicyMode _annualFeePolicy = _AnnualFeePolicyMode.none;
  bool _annualFeeCustomCycle = false;
  int _annualFeeCycleMonth = 1;
  int _annualFeeCycleDay = 1;
  CreditInfo creditInfo = CreditInfo();
  AssetExtra extra = AssetExtra();
  Asset? original;
  String? _currencyLockReason;
  String? error;

  bool get editing => widget.assetId != null;
  bool get isCredit => type == AssetType.credit;

  @override
  void initState() {
    super.initState();
    type = widget.initialType ?? AssetType.normal;
    _loadExisting();
  }

  @override
  void didUpdateWidget(covariant AssetEditorPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.assetId != widget.assetId ||
        oldWidget.initialType != widget.initialType) {
      original = null;
      _currencyLockReason = null;
      error = null;
      loading = true;
      billDay = 1;
      sharedLimitAssetId = null;
      allocationMode = CreditDebtAllocationMode.newestFirst;
      repaymentMode = CreditRepaymentMode.fixedDay;
      repaymentDay = 20;
      repaymentDayEnd = 23;
      afterDays.text = '20';
      afterDaysEnd.text = '23';
      billDayCounted = true;
      repayAssetId = null;
      _annualFeePolicy = _AnnualFeePolicyMode.none;
      _annualFeeCustomCycle = false;
      _annualFeeCycleMonth = 1;
      _annualFeeCycleDay = 1;
      annualFeeCount.text = '6';
      annualFeeTargetAmount.clear();
      annualFeeAmount.clear();
      type = widget.initialType ?? AssetType.normal;
      _loadExisting();
    }
  }

  Future<void> _loadExisting() async {
    try {
      if (editing) {
        final id = widget.assetId!;
        final db = await ref.read(databaseProvider.future);
        final existing = await (db.select(
          db.assets,
        )..where((a) => a.id.equals(id))).getSingleOrNull();
        if (existing == null) {
          throw const Failure(FailureCode.conflict, '账户不存在或已删除');
        }
        original = existing;
        _currencyLockReason = await findAssetReferenceReason(
          db,
          existing.id,
          preloadedAsset: existing,
        );
        type = existing.type;
        name.text = existing.name;
        selectedIcon = existing.icon.isEmpty ? null : existing.icon;
        selectedColor = existing.color;
        remark.text = existing.remark ?? '';
        currency = existing.currency;
        counted = existing.type == AssetType.debt
            ? existing.isEffectiveAsset == 0
            : existing.isEffectiveAsset == 1;
        final prefRow =
            await (db.select(db.preferences)
                  ..where((t) => t.key.equals(prefKeyRecordDiyToolbar)))
                .getSingleOrNull();
        final diyConfig = DiyToolbarConfig.decode(prefRow?.value);
        isDefaultAccount =
            existing.status == AssetStatus.active &&
            existing.type != AssetType.debt &&
            diyConfig.autoSelectDefaultAccount &&
            diyConfig.defaultAccountId == existing.id;
        creditInfo = CreditInfo.parse(existing.creditInfo);
        extra = AssetExtra.parse(existing.extraInfo);
        if (isCredit) {
          limit.text = formatMinor(existing.initMoneyMinor);
          sharedLimitAssetId = creditInfo.sharedLimitAssetId;
          allocationMode = creditInfo.allocationMode;
          if (creditInfo.billDay != unsetDay) billDay = creditInfo.billDay;
          repaymentMode = creditInfo.repaymentMode;
          switch (repaymentMode) {
            case CreditRepaymentMode.fixedDay:
              repaymentDay = creditInfo.repaymentDay;
              repaymentDayEnd = _defaultRangeEndDay(repaymentDay);
            case CreditRepaymentMode.fixedRange:
              repaymentDay = creditInfo.repaymentDay;
              repaymentDayEnd = creditInfo.repaymentDayEnd;
            case CreditRepaymentMode.afterBillDays:
              afterDays.text = '${creditInfo.repaymentDay}';
              afterDaysEnd.text =
                  '${(creditInfo.repaymentDay + 3).clamp(0, 60)}';
            case CreditRepaymentMode.afterBillRange:
              afterDays.text = '${creditInfo.repaymentDay}';
              afterDaysEnd.text = '${creditInfo.repaymentDayEnd}';
            case CreditRepaymentMode.unset:
              break;
          }
          billDayCounted = creditInfo.billDayCounted;
          repayAssetId = extra.repayAssetId;
          final annFee = extra.annualFee;
          if (annFee != null) {
            _annualFeePolicy = switch (annFee.rule) {
              AnnualFeeWaiverRule.count => _AnnualFeePolicyMode.count,
              AnnualFeeWaiverRule.amount => _AnnualFeePolicyMode.amount,
              AnnualFeeWaiverRule.either => _AnnualFeePolicyMode.either,
              AnnualFeeWaiverRule.rigid => _AnnualFeePolicyMode.rigid,
            };
            if (annFee.targetCount > 0) {
              annualFeeCount.text = '${annFee.targetCount}';
            }
            if (annFee.targetAmountMinor > BigInt.zero) {
              annualFeeTargetAmount.text = formatMinor(
                annFee.targetAmountMinor,
              );
            }
            if (annFee.feeMinor > BigInt.zero) {
              annualFeeAmount.text = formatMinor(annFee.feeMinor);
            } else {
              annualFeeAmount.clear();
            }
            _annualFeeCycleMonth = annFee.cycleMonth;
            _annualFeeCycleDay = annFee.cycleDay;
            _annualFeeCustomCycle = !annFee.isNaturalYearCycle;
          }
        }
      }
    } catch (e) {
      error = safeMessage(e);
    }
    if (mounted) setState(() => loading = false);
  }

  @override
  void dispose() {
    name.dispose();
    balance.dispose();
    limit.dispose();
    remark.dispose();
    afterDays.dispose();
    afterDaysEnd.dispose();
    annualFeeCount.dispose();
    annualFeeTargetAmount.dispose();
    annualFeeAmount.dispose();
    super.dispose();
  }

  bool _wasOriginalAutoVisual(Asset orig) {
    final origDefault = resolveAssetVisual(
      name: orig.name,
      assetType: orig.type,
      subType: orig.subType,
    );
    return (orig.icon.isEmpty || orig.icon == origDefault.iconKey) &&
        (orig.color == null ||
            orig.color!.trim().isEmpty ||
            orig.color!.trim().toUpperCase() ==
                origDefault.colorHex.toUpperCase());
  }

  bool get _hasPersistedManualVisual =>
      _userPickedVisual ||
      (editing && original != null && !_wasOriginalAutoVisual(original!));

  AssetVisual _currentVisual() {
    var effectiveIcon = selectedIcon;
    var effectiveColor = selectedColor;
    if (editing && !_userPickedVisual && original != null) {
      final wasAutoVisual = _wasOriginalAutoVisual(original!);
      final nameChanged = name.text.trim() != original!.name;
      if (nameChanged && wasAutoVisual) {
        effectiveIcon = null;
        effectiveColor = null;
      }
    }
    return resolveAssetVisual(
      iconKey: effectiveIcon,
      colorHex: effectiveColor,
      name: name.text.trim(),
      assetType: type,
      subType: original?.subType,
    );
  }

  Future<void> _pickVisual() async {
    final current = _currentVisual();
    final picked = await showAssetVisualPicker(
      context,
      initialIcon: current.iconKey,
      initialColor: _userPickedVisual || (selectedColor?.isNotEmpty ?? false)
          ? current.colorHex
          : null,
      assetType: type,
      subType: original?.subType,
      previewName: name.text.trim(),
    );
    if (picked == null || !mounted) return;
    setState(() {
      selectedIcon = picked.icon;
      selectedColor = picked.colorHex;
      _userPickedVisual = true;
    });
  }

  Future<void> _save() async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      Money? creditLimit;
      String? creditJson = original?.creditInfo;
      String? extraJson = original?.extraInfo;
      if (isCredit) {
        if (sharedLimitAssetId == null) {
          creditLimit = _parseAmount(limit.text);
        } else {
          creditLimit = editing ? null : Money.zero();
        }
        creditInfo
          ..sharedLimitAssetId = sharedLimitAssetId
          ..allocationMode = allocationMode
          ..billDay = billDay
          ..billDayCounted = billDayCounted;
        switch (repaymentMode) {
          case CreditRepaymentMode.fixedDay:
            creditInfo
              ..repaymentAfterBillDay = false
              ..repaymentDay = repaymentDay
              ..repaymentDayEnd = unsetDay;
          case CreditRepaymentMode.fixedRange:
            creditInfo
              ..repaymentAfterBillDay = false
              ..repaymentDay = repaymentDay
              ..repaymentDayEnd = repaymentDayEnd == repaymentDay
                  ? unsetDay
                  : repaymentDayEnd;
          case CreditRepaymentMode.afterBillDays:
            final days = int.tryParse(afterDays.text.trim());
            if (days == null || days < 0 || days > 60) {
              throw const Failure(FailureCode.validation, '“账单日后天数”须为 0–60');
            }
            creditInfo
              ..repaymentAfterBillDay = true
              ..repaymentDay = days
              ..repaymentDayEnd = unsetDay;
          case CreditRepaymentMode.afterBillRange:
            final startDays = int.tryParse(afterDays.text.trim());
            final endDays = int.tryParse(afterDaysEnd.text.trim());
            if (startDays == null ||
                startDays < 0 ||
                startDays > 60 ||
                endDays == null ||
                endDays < 0 ||
                endDays > 60) {
              throw const Failure(FailureCode.validation, '“账单日后天数”须为 0–60');
            }
            if (endDays < startDays) {
              throw const Failure(FailureCode.validation, '结束天数不能小于起始天数');
            }
            creditInfo
              ..repaymentAfterBillDay = true
              ..repaymentDay = startDays
              ..repaymentDayEnd = endDays == startDays ? unsetDay : endDays;
          case CreditRepaymentMode.unset:
            creditInfo
              ..repaymentAfterBillDay = false
              ..repaymentDay = unsetDay
              ..repaymentDayEnd = unsetDay;
        }
        extra.repayAssetId = repayAssetId;
        if (_annualFeePolicy == _AnnualFeePolicyMode.none) {
          extra.annualFee = null;
        } else {
          final needsCount =
              _annualFeePolicy == _AnnualFeePolicyMode.count ||
              _annualFeePolicy == _AnnualFeePolicyMode.either;
          final needsAmount =
              _annualFeePolicy == _AnnualFeePolicyMode.amount ||
              _annualFeePolicy == _AnnualFeePolicyMode.either;
          int parsedCnt = 0;
          if (needsCount) {
            final c = int.tryParse(annualFeeCount.text.trim());
            if (c == null || c <= 0 || c > 99999) {
              throw const Failure(FailureCode.validation, '达标刷卡笔数须为大于 0 的整数');
            }
            parsedCnt = c;
          }
          var parsedTargetMinor = BigInt.zero;
          if (needsAmount) {
            final m = _parseAmount(annualFeeTargetAmount.text);
            if (m.storageMinor <= BigInt.zero) {
              throw const Failure(FailureCode.validation, '达标消费金额须大于 0');
            }
            parsedTargetMinor = m.storageMinor;
          }
          final feeMoney = _parseAmount(annualFeeAmount.text);
          if (_annualFeePolicy == _AnnualFeePolicyMode.rigid &&
              feeMoney.storageMinor <= BigInt.zero) {
            throw const Failure(FailureCode.validation, '固定刚性年费金额须大于 0');
          }
          final cm = _annualFeeCustomCycle ? _annualFeeCycleMonth : 1;
          final cd = _annualFeeCustomCycle
              ? _annualFeeCycleDay.clamp(1, maxAnnualFeeCycleDayForMonth(cm))
              : 1;
          Map<String, Object?>? preservedAnnRaw;
          try {
            preservedAnnRaw = extra.annualFee?.raw;
          } on Failure {
            preservedAnnRaw = null;
          }
          extra.annualFee = AnnualFeeConfig(
            rule: switch (_annualFeePolicy) {
              _AnnualFeePolicyMode.count => AnnualFeeWaiverRule.count,
              _AnnualFeePolicyMode.amount => AnnualFeeWaiverRule.amount,
              _AnnualFeePolicyMode.either => AnnualFeeWaiverRule.either,
              _AnnualFeePolicyMode.rigid ||
              _AnnualFeePolicyMode.none => AnnualFeeWaiverRule.rigid,
            },
            feeMinor: feeMoney.storageMinor,
            targetAmountMinor: parsedTargetMinor,
            targetCount: parsedCnt,
            cycleMonth: cm,
            cycleDay: cd,
            raw: preservedAnnRaw,
          );
        }
        creditJson = creditInfo.encode();
        extraJson = extra.encode();
      }
      final visual = _currentVisual();
      final service = await ref.read(ledgerServiceProvider.future);
      final rem = remark.text.trim().isEmpty ? null : remark.text.trim();
      final effectiveDefaultArg = type == AssetType.debt
          ? null
          : isDefaultAccount;
      if (editing) {
        await service.updateAsset(
          commandId: ids.forPayload([
            'edit',
            widget.assetId,
            name.text,
            visual.iconKey,
            visual.colorHex,
            rem,
            currency,
            counted,
            creditLimit?.toJson(),
            creditJson,
            extraJson,
            effectiveDefaultArg,
          ]),
          assetId: widget.assetId!,
          name: name.text,
          icon: visual.iconKey,
          color: visual.colorHex,
          remark: rem,
          groupName: original?.groupName,
          currency: currency,
          countedInNetWorth: counted,
          limit: creditLimit,
          creditInfo: creditJson,
          extraInfo: extraJson,
          setAsDefaultAccount: effectiveDefaultArg,
        );
      } else {
        // Credit accounts: the user enters the current debt as a positive number.
        var initial = _parseAmount(balance.text);
        if (isCredit) initial = -initial;
        await service.createAsset(
          commandId: ids.forPayload([
            'create',
            type,
            name.text,
            visual.iconKey,
            visual.colorHex,
            initial.toJson(),
            rem,
            currency,
            counted,
            creditLimit?.toJson(),
            creditJson,
            extraJson,
            effectiveDefaultArg,
          ]),
          name: name.text,
          initial: initial,
          type: type,
          icon: visual.iconKey,
          color: visual.colorHex,
          remark: rem,
          currency: currency,
          countedInNetWorth: counted,
          limit: creditLimit,
          creditInfo: creditJson,
          extraInfo: extraJson,
          setAsDefaultAccount: effectiveDefaultArg,
        );
      }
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
      if (mounted) setState(() => error = safeMessage(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _pickBillDay() async {
    final picked = await showCreditDayPickerSheetOrDialog(
      context,
      title: '选择账单日',
      currentDay: billDay,
    );
    if (picked != null && mounted) {
      setState(() => billDay = picked);
    }
  }

  Future<void> _pickRepayDay() async {
    final picked = await showCreditDayPickerSheetOrDialog(
      context,
      title: repaymentMode == CreditRepaymentMode.fixedRange
          ? '选择起始还款日'
          : '选择还款日',
      currentDay: repaymentDay,
    );
    if (picked != null && mounted) {
      setState(() => repaymentDay = picked);
    }
  }

  Future<void> _pickRepayDayEnd() async {
    final picked = await showCreditDayPickerSheetOrDialog(
      context,
      title: '选择结束还款日',
      currentDay: repaymentDayEnd,
    );
    if (picked != null && mounted) {
      setState(() => repaymentDayEnd = picked);
    }
  }

  void _onRepaymentModeChanged(CreditRepaymentMode next) {
    setState(() {
      repaymentMode = next;
      if (next == CreditRepaymentMode.fixedRange &&
          repaymentDayEnd == repaymentDay) {
        repaymentDayEnd = _defaultRangeEndDay(repaymentDay);
      } else if (next == CreditRepaymentMode.afterBillRange) {
        final start = int.tryParse(afterDays.text.trim()) ?? 20;
        final end = int.tryParse(afterDaysEnd.text.trim());
        if (end == null || end < start) {
          afterDaysEnd.text = '${(start + 3).clamp(0, 60)}';
        }
      }
    });
  }

  String _repayEndDayFieldLabel() {
    if (repaymentDayEnd == endOfMonthDay) return '月底';
    if (repaymentDay == endOfMonthDay || repaymentDayEnd < repaymentDay) {
      return '次月 $repaymentDayEnd 日';
    }
    return '每月 $repaymentDayEnd 日';
  }

  Future<void> _pickAnnualFeeCycleDay() async {
    final picked = await showTallyAdaptiveSheetOrDialog<({int month, int day})>(
      context: context,
      maxDialogWidth: 420,
      builder: (ctx) => _AnnualFeeMonthDayPickerSheet(
        initialMonth: _annualFeeCycleMonth,
        initialDay: _annualFeeCycleDay,
      ),
    );
    if (picked != null && mounted) {
      setState(() {
        _annualFeeCycleMonth = picked.month;
        _annualFeeCycleDay = picked.day;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final currencies = ref.watch(currenciesProvider).value ?? const [];
    final allAssetsList = ref.watch(assetsProvider).value ?? const <Asset>[];
    final assets = allAssetsList
        .where(
          (a) =>
              a.type != AssetType.credit &&
              a.type != AssetType.debt &&
              a.id != widget.assetId &&
              (a.status == AssetStatus.active || a.id == repayAssetId),
        )
        .toList();
    final subCardCount = !editing
        ? 0
        : allAssetsList
              .where(
                (a) =>
                    a.type == AssetType.credit &&
                    a.id != widget.assetId &&
                    _safeSharedLimitAssetId(a.creditInfo) == widget.assetId,
              )
              .length;
    final candidatePrimaryCards = allAssetsList
        .where(
          (a) =>
              a.type == AssetType.credit &&
              a.id != widget.assetId &&
              _safeSharedLimitAssetId(a.creditInfo) == null &&
              (a.status == AssetStatus.active || a.id == sharedLimitAssetId),
        )
        .toList();
    final currentOriginal =
        editing &&
            (ref.exists(databaseProvider) ||
                ref.exists(assetProvider(widget.assetId!)))
        ? (ref.watch(assetProvider(widget.assetId!)).value ?? original)
        : original;
    if (editing &&
        (ref.exists(databaseProvider) ||
            ref.exists(diyToolbarConfigProvider))) {
      ref.listen<AsyncValue<DiyToolbarConfig>>(diyToolbarConfigProvider, (
        _,
        next,
      ) {
        if (!next.hasValue || currentOriginal == null) return;
        final liveDefault =
            currentOriginal.status == AssetStatus.active &&
            currentOriginal.type != AssetType.debt &&
            next.value!.autoSelectDefaultAccount &&
            next.value!.defaultAccountId == currentOriginal.id;
        if (!_userTouchedDefaultSwitch && isDefaultAccount != liveDefault) {
          setState(() => isDefaultAccount = liveDefault);
        }
      });
    }
    final isInactiveExisting =
        editing &&
        currentOriginal != null &&
        currentOriginal.status != AssetStatus.active;
    final inactiveStatusLabel = currentOriginal?.status == AssetStatus.settled
        ? '已结清'
        : '已隐藏';
    final visual = _currentVisual();
    final titleText = isCredit
        ? (editing ? '编辑信用账户' : '新建信用账户')
        : (editing ? '编辑账户' : '新建账户');

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: Text(titleText),
          actions: buildModalAppBarActions(context, isModal: isPopupModal),
        ),
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: isDesktop
                ? const EdgeInsets.fromLTRB(20, 8, 20, 14)
                : const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: FilledButton(
              key: const Key('asset-save'),
              onPressed: busy || loading ? null : _save,
              child: Text(busy ? '保存中…' : '保存'),
            ),
          ),
        ),
        body: loading
            ? const Loading()
            : Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 640),
                  child: ListView(
                    padding: isDesktop
                        ? const EdgeInsets.fromLTRB(20, 12, 20, 16)
                        : const EdgeInsets.all(16),
                    children: [
                      TallyFormCard(
                        title: '基本信息',
                        spacing: 12,
                        children: [
                          if (!editing)
                            SizedBox(
                              width: double.infinity,
                              child: SegmentedButton<int>(
                                showSelectedIcon: false,
                                segments: const [
                                  ButtonSegment(
                                    value: AssetType.normal,
                                    label: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        '普通账户',
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                    ),
                                    icon: Icon(
                                      Icons.account_balance_wallet_outlined,
                                      size: 18,
                                    ),
                                  ),
                                  ButtonSegment(
                                    value: AssetType.credit,
                                    label: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        '信用账户',
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                    ),
                                    icon: Icon(Icons.credit_card, size: 18),
                                  ),
                                ],
                                selected: {type},
                                onSelectionChanged: busy
                                    ? null
                                    : (s) => setState(() {
                                        type = s.first;
                                        if (!_userPickedVisual) {
                                          selectedIcon = null;
                                          selectedColor = null;
                                        }
                                      }),
                              ),
                            ),
                          TextField(
                            key: const Key('asset-name'),
                            controller: name,
                            enabled: !busy,
                            onChanged: (_) => setState(() {}),
                            decoration: InputDecoration(
                              labelText: '账户名称',
                              hintText: isCredit
                                  ? '如：招行信用卡、花呗、白条'
                                  : '如：现金、招行储蓄卡、微信钱包、支付宝',
                            ),
                          ),
                          Builder(
                            builder: (_) {
                              final hasManualVisual = _hasPersistedManualVisual;
                              final autoMatch = hasManualVisual
                                  ? null
                                  : matchReviewedInstitution(
                                      name.text.trim(),
                                      assetType: type,
                                    );
                              final isAutoInstitution =
                                  autoMatch != null &&
                                  visual.iconKey == autoMatch.iconKey;
                              final isGenericDefault =
                                  !hasManualVisual &&
                                  !isAutoInstitution &&
                                  (visual.label == '银行卡' ||
                                      visual.label == '信用卡');
                              final visualSubtitle = isAutoInstitution
                                  ? '${visual.label}（已按名称自动关联）'
                                  : (isGenericDefault ? null : visual.label);
                              return TallyFormTile(
                                tileKey: const Key(
                                  'asset-visual-picker-trigger',
                                ),
                                enabled: !busy,
                                onTap: _pickVisual,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                leading: AssetIconAvatar(
                                  iconKey: visual.iconKey,
                                  colorHex: visual.colorHex,
                                  name: visual.label,
                                  assetType: type,
                                  subType: original?.subType,
                                  size: 40,
                                ),
                                title: '账户图标与颜色',
                                subtitle: visualSubtitle,
                                subtitleMaxLines: 1,
                              );
                            },
                          ),
                          if (!editing)
                            TextField(
                              key: const Key('asset-balance'),
                              controller: balance,
                              enabled: !busy,
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                    decimal: true,
                                  ),
                              inputFormatters: _amountInputFormatters,
                              decoration: InputDecoration(
                                labelText: isCredit ? '当前欠款' : '当前余额',
                                helperText: isCredit ? '没有欠款就留空或填 0' : null,
                              ),
                            )
                          else
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 4,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          isCredit ? '当前欠款/溢存' : '当前余额',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.bodyMedium,
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Text(
                                        formatMinor(
                                          original?.balanceMinor ?? BigInt.zero,
                                        ),
                                        maxLines: 1,
                                        softWrap: false,
                                        style: theme.textTheme.titleSmall
                                            ?.copyWith(
                                              fontWeight: FontWeight.w600,
                                              fontFeatures: const [
                                                FontFeature.tabularFigures(),
                                              ],
                                            ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '请在账户详情中调整余额',
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: theme.colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          TallySelectField<String>(
                            key: const Key('asset-currency'),
                            label: '币种',
                            value: currency ?? '',
                            enabled: !busy && _currencyLockReason == null,
                            options: [
                              const TallySelectOption(
                                value: '',
                                label: '本位币（人民币）',
                              ),
                              for (final c in currencies)
                                if (c.code != 'CNY')
                                  TallySelectOption(
                                    value: c.code,
                                    label: '${c.name}（${c.code}）',
                                  ),
                            ],
                            onChanged: (v) =>
                                setState(() => currency = v.isEmpty ? null : v),
                          ),
                          if (_currencyLockReason != null)
                            Padding(
                              padding: const EdgeInsets.only(left: 4),
                              child: Text(
                                '该账户已有流水或计划关联记录，不能修改币种',
                                key: const Key('asset-currency-locked-hint'),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                        ],
                      ),
                      if (isCredit) ...[
                        const SizedBox(height: 12),
                        TallyFormCard(
                          title: '账单与还款设置',
                          spacing: 12,
                          children: [
                            if (subCardCount > 0)
                              TallySelectField<int>(
                                key: const Key('credit-limit-mode'),
                                label: '额度方式',
                                value: noRef,
                                displayText: '共享额度主卡（含 $subCardCount 张附属卡）',
                                enabled: false,
                                options: const [
                                  TallySelectOption(
                                    value: noRef,
                                    label: '独立授信额度',
                                    showLeadingInField: false,
                                  ),
                                ],
                              )
                            else
                              TallySelectField<int>(
                                key: const Key('credit-limit-mode'),
                                label: '额度方式',
                                value:
                                    sharedLimitAssetId != null &&
                                        candidatePrimaryCards.any(
                                          (a) => a.id == sharedLimitAssetId,
                                        )
                                    ? sharedLimitAssetId!
                                    : noRef,
                                enabled: !busy,
                                options: [
                                  const TallySelectOption(
                                    value: noRef,
                                    label: '独立授信额度',
                                    showLeadingInField: false,
                                    optionKey: Key(
                                      'credit-limit-mode-independent',
                                    ),
                                  ),
                                  for (final a in candidatePrimaryCards)
                                    () {
                                      final pv = resolveAssetVisual(
                                        iconKey: a.icon.isEmpty ? null : a.icon,
                                        colorHex: a.color,
                                        name: a.name,
                                        assetType: a.type,
                                        subType: a.subType,
                                      );
                                      return TallySelectOption(
                                        value: a.id,
                                        label: '与 ${a.name} 共享',
                                        optionKey: Key(
                                          'credit-limit-mode-primary-${a.id}',
                                        ),
                                        leading: AssetIconAvatar(
                                          iconKey: pv.iconKey,
                                          colorHex: pv.colorHex,
                                          name: a.name,
                                          assetType: a.type,
                                          subType: a.subType,
                                          size: 28,
                                        ),
                                      );
                                    }(),
                                ],
                                onChanged: (v) => setState(
                                  () => sharedLimitAssetId = v == noRef
                                      ? null
                                      : v,
                                ),
                              ),
                            if (sharedLimitAssetId == null)
                              TextField(
                                key: const Key('credit-limit'),
                                controller: limit,
                                enabled: !busy,
                                keyboardType:
                                    const TextInputType.numberWithOptions(
                                      decimal: true,
                                    ),
                                inputFormatters: _amountInputFormatters,
                                decoration: const InputDecoration(
                                  labelText: '信用额度',
                                ),
                              ),
                            TallySelectField<int>(
                              key: const Key('bill-day'),
                              label: '账单日',
                              value: billDay,
                              displayText: creditDayLabel(billDay),
                              enabled: !busy,
                              onCustomTap: _pickBillDay,
                            ),
                            SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              title: const Text(
                                '账单日当天消费计入本期',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              value: billDayCounted,
                              onChanged: busy
                                  ? null
                                  : (v) => setState(() => billDayCounted = v),
                            ),
                            TallySelectField<CreditRepaymentMode>(
                              key: const Key('repay-mode'),
                              label: '还款日方式',
                              value: repaymentMode,
                              enabled: !busy,
                              options: const [
                                TallySelectOption(
                                  value: CreditRepaymentMode.fixedDay,
                                  label: '固定每月单日',
                                  subtitle: '每月固定同一天还款，如每月 20 日',
                                  optionKey: Key('repay-mode-fixedDay'),
                                ),
                                TallySelectOption(
                                  value: CreditRepaymentMode.fixedRange,
                                  label: '固定日期范围',
                                  subtitle: '每月固定区间内还款，如每月 20～23 日',
                                  optionKey: Key('repay-mode-fixedRange'),
                                ),
                                TallySelectOption(
                                  value: CreditRepaymentMode.afterBillDays,
                                  label: '账单日后固定天数',
                                  subtitle: '出账后顺延固定天数，如账单日后 20 天',
                                  optionKey: Key('repay-mode-afterBillDays'),
                                ),
                                TallySelectOption(
                                  value: CreditRepaymentMode.afterBillRange,
                                  label: '账单日后天数范围',
                                  subtitle: '出账后顺延天数区间，如账单日后 18～20 天',
                                  optionKey: Key('repay-mode-afterBillRange'),
                                ),
                                TallySelectOption(
                                  value: CreditRepaymentMode.unset,
                                  label: '不设固定还款日',
                                  subtitle: '正常按账单日统计账期，不计算免息期与逾期',
                                  optionKey: Key('repay-mode-unset'),
                                ),
                              ],
                              onChanged: _onRepaymentModeChanged,
                            ),
                            if (repaymentMode == CreditRepaymentMode.fixedDay)
                              TallySelectField<int>(
                                key: const Key('repay-day'),
                                label: '还款日',
                                value: repaymentDay,
                                displayText: creditDayLabel(repaymentDay),
                                enabled: !busy,
                                onCustomTap: _pickRepayDay,
                              )
                            else if (repaymentMode ==
                                CreditRepaymentMode.fixedRange) ...[
                              Row(
                                children: [
                                  Expanded(
                                    child: TallySelectField<int>(
                                      key: const Key('repay-day'),
                                      label: '起始还款日',
                                      value: repaymentDay,
                                      displayText: creditDayLabel(repaymentDay),
                                      enabled: !busy,
                                      onCustomTap: _pickRepayDay,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: TallySelectField<int>(
                                      key: const Key('repay-day-end'),
                                      label: '结束还款日',
                                      value: repaymentDayEnd,
                                      displayText: _repayEndDayFieldLabel(),
                                      enabled: !busy,
                                      onCustomTap: _pickRepayDayEnd,
                                    ),
                                  ),
                                ],
                              ),
                              Padding(
                                padding: const EdgeInsets.only(left: 4),
                                child: Text(
                                  '当前区间：${creditRepaymentRangeDayLabel(repaymentDay, repaymentDayEnd)}；日历提醒、最短免息期与逾期按首日起算',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ] else if (repaymentMode ==
                                CreditRepaymentMode.afterBillDays)
                              TextField(
                                key: const Key('repay-after-days'),
                                controller: afterDays,
                                enabled: !busy,
                                keyboardType: TextInputType.number,
                                inputFormatters: [
                                  FilteringTextInputFormatter.digitsOnly,
                                ],
                                decoration: const InputDecoration(
                                  labelText: '账单日后天数',
                                  suffixText: '天',
                                ),
                              )
                            else if (repaymentMode ==
                                CreditRepaymentMode.afterBillRange) ...[
                              Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      key: const Key('repay-after-days'),
                                      controller: afterDays,
                                      enabled: !busy,
                                      keyboardType: TextInputType.number,
                                      inputFormatters: [
                                        FilteringTextInputFormatter.digitsOnly,
                                      ],
                                      decoration: const InputDecoration(
                                        labelText: '起始天数',
                                        suffixText: '天',
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: TextField(
                                      key: const Key('repay-after-days-end'),
                                      controller: afterDaysEnd,
                                      enabled: !busy,
                                      keyboardType: TextInputType.number,
                                      inputFormatters: [
                                        FilteringTextInputFormatter.digitsOnly,
                                      ],
                                      decoration: const InputDecoration(
                                        labelText: '结束天数',
                                        suffixText: '天',
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              Padding(
                                padding: const EdgeInsets.only(left: 4),
                                child: Text(
                                  '范围 0–60 天，日历提醒、最短免息期与逾期按起始天数起算',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ] else
                              Padding(
                                padding: const EdgeInsets.only(left: 4),
                                child: Text(
                                  '不设固定还款日时，仍按账单日正常统计每期账单，日历不标还款日、不计算免息期与逾期。',
                                  key: const Key('repay-unset-hint'),
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            TallySelectField<CreditDebtAllocationMode>(
                              key: const Key('credit-alloc-mode'),
                              label: '待还冲抵方式',
                              value: allocationMode,
                              enabled: !busy,
                              options: const [
                                TallySelectOption(
                                  value: CreditDebtAllocationMode.newestFirst,
                                  label: '默认（最新期留存欠款）',
                                  optionKey: Key('credit-alloc-mode-default'),
                                ),
                                TallySelectOption(
                                  value: CreditDebtAllocationMode.fifo,
                                  label: '先进先出（优先冲抵最早未清）',
                                  optionKey: Key('credit-alloc-mode-fifo'),
                                ),
                              ],
                              onChanged: (v) =>
                                  setState(() => allocationMode = v),
                            ),
                            TallySelectField<int>(
                              label: '默认还款账户（可选）',
                              value: assets.any((a) => a.id == repayAssetId)
                                  ? repayAssetId!
                                  : noRef,
                              enabled: !busy,
                              options: [
                                const TallySelectOption(
                                  value: noRef,
                                  label: '不设置',
                                ),
                                for (final a in assets)
                                  TallySelectOption(value: a.id, label: a.name),
                              ],
                              onChanged: (v) => setState(
                                () => repayAssetId = v == noRef ? null : v,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        TallyFormCard(
                          title: '年费设置',
                          spacing: 12,
                          children: [
                            TallySelectField<_AnnualFeePolicyMode>(
                              key: const Key('credit-annual-fee-mode'),
                              label: '年费政策',
                              value: _annualFeePolicy,
                              enabled: !busy,
                              options: const [
                                TallySelectOption(
                                  value: _AnnualFeePolicyMode.none,
                                  label: '免年费 / 不设置',
                                  optionKey: Key('credit-annual-fee-mode-none'),
                                ),
                                TallySelectOption(
                                  value: _AnnualFeePolicyMode.count,
                                  label: '刷满笔数免年费',
                                  optionKey: Key(
                                    'credit-annual-fee-mode-count',
                                  ),
                                ),
                                TallySelectOption(
                                  value: _AnnualFeePolicyMode.amount,
                                  label: '刷满金额免年费',
                                  optionKey: Key(
                                    'credit-annual-fee-mode-amount',
                                  ),
                                ),
                                TallySelectOption(
                                  value: _AnnualFeePolicyMode.either,
                                  label: '笔数或金额达标免年费',
                                  optionKey: Key(
                                    'credit-annual-fee-mode-either',
                                  ),
                                ),
                                TallySelectOption(
                                  value: _AnnualFeePolicyMode.rigid,
                                  label: '固定刚性年费',
                                  optionKey: Key(
                                    'credit-annual-fee-mode-rigid',
                                  ),
                                ),
                              ],
                              onChanged: (v) =>
                                  setState(() => _annualFeePolicy = v),
                            ),
                            if (_annualFeePolicy ==
                                    _AnnualFeePolicyMode.count ||
                                _annualFeePolicy == _AnnualFeePolicyMode.either)
                              TextField(
                                key: const Key('credit-annual-fee-count'),
                                controller: annualFeeCount,
                                enabled: !busy,
                                keyboardType: TextInputType.number,
                                inputFormatters: [
                                  FilteringTextInputFormatter.digitsOnly,
                                ],
                                decoration: const InputDecoration(
                                  labelText: '达标刷卡笔数',
                                  suffixText: '笔',
                                ),
                              ),
                            if (_annualFeePolicy ==
                                    _AnnualFeePolicyMode.amount ||
                                _annualFeePolicy == _AnnualFeePolicyMode.either)
                              TextField(
                                key: const Key(
                                  'credit-annual-fee-target-amount',
                                ),
                                controller: annualFeeTargetAmount,
                                enabled: !busy,
                                keyboardType:
                                    const TextInputType.numberWithOptions(
                                      decimal: true,
                                    ),
                                inputFormatters: _amountInputFormatters,
                                decoration: const InputDecoration(
                                  labelText: '达标消费金额',
                                ),
                              ),
                            if (_annualFeePolicy !=
                                _AnnualFeePolicyMode.none) ...[
                              TextField(
                                key: const Key('credit-annual-fee-amount'),
                                controller: annualFeeAmount,
                                enabled: !busy,
                                keyboardType:
                                    const TextInputType.numberWithOptions(
                                      decimal: true,
                                    ),
                                inputFormatters: _amountInputFormatters,
                                decoration: InputDecoration(
                                  labelText:
                                      _annualFeePolicy ==
                                          _AnnualFeePolicyMode.rigid
                                      ? '年费金额'
                                      : '年费金额（可选）',
                                ),
                              ),
                              TallySelectField<bool>(
                                key: const Key('credit-annual-fee-cycle-mode'),
                                label: '年费周期',
                                value: _annualFeeCustomCycle,
                                enabled: !busy,
                                options: const [
                                  TallySelectOption(
                                    value: false,
                                    label: '自然年（每年 01-01 起）',
                                    optionKey: Key(
                                      'credit-annual-fee-cycle-natural',
                                    ),
                                  ),
                                  TallySelectOption(
                                    value: true,
                                    label: '自定义每年起算日',
                                    optionKey: Key(
                                      'credit-annual-fee-cycle-custom',
                                    ),
                                  ),
                                ],
                                onChanged: (v) =>
                                    setState(() => _annualFeeCustomCycle = v),
                              ),
                              if (_annualFeeCustomCycle)
                                TallySelectField<int>(
                                  key: const Key('credit-annual-fee-cycle-day'),
                                  label: '每年起算日',
                                  value:
                                      _annualFeeCycleMonth * 100 +
                                      _annualFeeCycleDay,
                                  displayText:
                                      '每年 ${two(_annualFeeCycleMonth)}-${two(_annualFeeCycleDay)} 起',
                                  enabled: !busy,
                                  onCustomTap: _pickAnnualFeeCycleDay,
                                ),
                            ],
                          ],
                        ),
                      ],
                      const SizedBox(height: 12),
                      TallyFormCard(
                        title: '偏好与备注',
                        spacing: 8,
                        children: [
                          TextField(
                            controller: remark,
                            enabled: !busy,
                            decoration: const InputDecoration(
                              labelText: '备注（可选）',
                            ),
                          ),
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('计入总资产'),
                            value: counted,
                            onChanged: busy
                                ? null
                                : (v) => setState(() => counted = v),
                          ),
                          if (type != AssetType.debt)
                            SwitchListTile(
                              key: const Key('asset-default-account-switch'),
                              contentPadding: EdgeInsets.zero,
                              title: const Text('设为默认账户'),
                              subtitle: Text(
                                isInactiveExisting
                                    ? '该账户当前$inactiveStatusLabel，恢复为正常状态后才可设为默认账户'
                                    : '开启后新建账单时默认自动填入此账户',
                              ),
                              value: isInactiveExisting
                                  ? false
                                  : isDefaultAccount,
                              onChanged: busy || isInactiveExisting
                                  ? null
                                  : (v) => setState(() {
                                      _userTouchedDefaultSwitch = true;
                                      isDefaultAccount = v;
                                    }),
                            ),
                        ],
                      ),
                      if (error != null) ...[
                        const SizedBox(height: 12),
                        Text(
                          error!,
                          key: const Key('asset-error'),
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
      ),
    );
  }
}

class _AnnualFeeMonthDayPickerSheet extends StatefulWidget {
  const _AnnualFeeMonthDayPickerSheet({
    required this.initialMonth,
    required this.initialDay,
  });

  final int initialMonth;
  final int initialDay;

  @override
  State<_AnnualFeeMonthDayPickerSheet> createState() =>
      _AnnualFeeMonthDayPickerSheetState();
}

class _AnnualFeeMonthDayPickerSheetState
    extends State<_AnnualFeeMonthDayPickerSheet> {
  late int _month = widget.initialMonth.clamp(1, 12);
  late int _day = widget.initialDay.clamp(
    1,
    maxAnnualFeeCycleDayForMonth(_month),
  );

  void _selectMonth(int month) {
    setState(() {
      _month = month;
      final maxDay = maxAnnualFeeCycleDayForMonth(month);
      if (_day > maxDay) {
        _day = maxDay;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final maxDay = maxAnnualFeeCycleDayForMonth(_month);

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20, isDialog ? 14 : 10, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '选择每年起算日',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (isDialog) const CloseButton(),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            '月份',
            style: theme.textTheme.labelMedium?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 4,
              mainAxisSpacing: 6,
              crossAxisSpacing: 6,
              mainAxisExtent: 36,
            ),
            itemCount: 12,
            itemBuilder: (context, index) {
              final m = index + 1;
              final selected = m == _month;
              return Material(
                color: selected
                    ? scheme.primaryContainer
                    : scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(10),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: Key('annual-fee-month-$m'),
                  onTap: () => _selectMonth(m),
                  child: Center(
                    child: Text(
                      '$m月',
                      maxLines: 1,
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: selected
                            ? scheme.onPrimaryContainer
                            : scheme.onSurface,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
          const SizedBox(height: 14),
          Text(
            '日期',
            style: theme.textTheme.labelMedium?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 7,
              mainAxisSpacing: 6,
              crossAxisSpacing: 6,
              mainAxisExtent: 36,
            ),
            itemCount: maxDay,
            itemBuilder: (context, index) {
              final d = index + 1;
              final selected = d == _day;
              return Material(
                color: selected
                    ? scheme.primaryContainer
                    : scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(10),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: Key('annual-fee-day-$d'),
                  onTap: () => setState(() => _day = d),
                  child: Center(
                    child: Text(
                      '$d',
                      maxLines: 1,
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: selected
                            ? scheme.onPrimaryContainer
                            : scheme.onSurface,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: TallySoftButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton(
                  key: const Key('annual-fee-cycle-day-confirm'),
                  onPressed: () =>
                      Navigator.of(context).pop((month: _month, day: _day)),
                  child: const Text('确定'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
