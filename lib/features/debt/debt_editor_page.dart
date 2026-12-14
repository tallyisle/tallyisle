import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/currency_rates.dart';
import '../../domain/rules/debt_rules.dart';
import '../../domain/rules/receipt_diy_rules.dart'
    show DiyToolbarConfig, RecordDatePickerStyle, RecordTimePickerStyle;
import '../attachments/attachment_providers.dart'
    show billAttachmentServiceProvider;
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../receipt/receipt_diy_providers.dart' show diyToolbarConfigProvider;
import 'debt_providers.dart';

final _maxDebtAmount = Money.parse('88888888888.00');

const int _kModeLend = AssetType.debtLend;
const int _kModeDeposit = 9901;
const int _kModeBorrow = AssetType.debtBorrow;

final debtAmountInputFormatters = <TextInputFormatter>[
  FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d{0,2}')),
];

Money parseDebtAmount(String text, {String currency = 'CNY'}) {
  final t = text.trim();
  if (t.isEmpty) return Money.zero(currency);
  final normalized = t.endsWith('.') ? t.substring(0, t.length - 1) : t;
  final money = Money.parse(
    normalized.startsWith('.') ? '0$normalized' : normalized,
    currency: currency,
  );
  if (money.units > _maxDebtAmount.units) {
    throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
  }
  return money;
}

/// Creates ([debtId] == null) or edits a lending/deposit/borrowing project (`docs/modules/debt.md` R1..R6).
class DebtEditorPage extends ConsumerStatefulWidget {
  const DebtEditorPage({
    super.key,
    this.debtId,
    this.initialSubType,
    this.initialIsDeposit = false,
    this.onSavedWithDepositFlag,
  });

  final int? debtId;
  final int? initialSubType;
  final bool initialIsDeposit;
  final ValueChanged<bool>? onSavedWithDepositFlag;

  @override
  ConsumerState<DebtEditorPage> createState() => _DebtEditorPageState();
}

class _DebtEditorPageState extends ConsumerState<DebtEditorPage> {
  final _nameCtrl = TextEditingController();
  final _principalCtrl = TextEditingController();
  final _fundingAmountCtrl = TextEditingController();
  final _remarkCtrl = TextEditingController();
  final _ids = CommandIds();

  final _nameFieldKey = GlobalKey();
  final _principalFieldKey = GlobalKey();
  final _fundingAmountFieldKey = GlobalKey();
  final _booksFieldKey = GlobalKey();
  final _startDateFieldKey = GlobalKey();
  final _endDateFieldKey = GlobalKey();

  int _subType = AssetType.debtLend;
  bool _isDeposit = false;
  String? _currency;
  int _fundingAssetId = noRef;
  Set<int> _selectedBookIds = {};
  DateTime? _startDate;
  DateTime? _endDate;
  bool _countedInNetWorth = true;
  List<AccountBook> _initialBooks = const [];
  List<Currency> _initialCurrencies = const [];
  List<Asset> _initialFundingAccounts = const [];
  bool _loading = true;
  bool _busy = false;
  String? _error;
  String? _nameError;
  String? _principalError;
  String? _fundingAmountError;
  String? _booksError;
  String? _startDateError;
  String? _endDateError;
  RecordDatePickerStyle? _localDateStyle;
  RecordTimePickerStyle? _localTimeStyle;
  int _styleSeq = 0;

  bool get _editing => widget.debtId != null;

  int get _selectedMode => _isDeposit ? _kModeDeposit : _subType;

  @override
  void initState() {
    super.initState();
    if (widget.initialSubType == AssetType.debtBorrow) {
      _subType = AssetType.debtBorrow;
      _isDeposit = false;
    } else if (widget.initialSubType == AssetType.debtLend) {
      _subType = AssetType.debtLend;
      _isDeposit = widget.initialIsDeposit;
    } else if (widget.initialIsDeposit) {
      _subType = AssetType.debtLend;
      _isDeposit = true;
    }
    _loadInitial();
  }

  Future<void> _loadInitial() async {
    try {
      final ledgerQ = await ref.read(queriesProvider.future);
      final currentBookId = await ledgerQ.getCurrentBookId();
      final books = await ledgerQ.getBooks();
      final currencies = await ledgerQ.getCurrencies();
      final activeAssets = await ledgerQ.getAssets(includeArchived: false);
      final fundingAccounts = [
        for (final a in activeAssets)
          if (a.type != AssetType.debt) a,
      ];
      if (!mounted) return;
      _initialBooks = books;
      _initialCurrencies = currencies;
      _initialFundingAccounts = fundingAccounts;
      if (_editing) {
        final debt = await ledgerQ.getAsset(widget.debtId!);
        if (!mounted) return;
        if (debt == null || debt.type != AssetType.debt) {
          throw const Failure(FailureCode.conflict, '借贷项目不存在或已删除');
        }
        final allLinks = await ledgerQ.getAssetBooks();
        if (!mounted) return;
        final bound = [
          for (final l in allLinks)
            if (l.assetId == widget.debtId!) l.bookId,
        ]..sort();
        final info = LoanInfo.parse(debt.loanInfo);
        _subType = debt.subType;
        _isDeposit = debt.subType == AssetType.debtLend && info.isDeposit;
        _nameCtrl.text = debt.name;
        _remarkCtrl.text = debt.remark ?? '';
        _currency = debt.currency;
        _countedInNetWorth = isDebtCountedInNetWorth(debt.isEffectiveAsset);
        _selectedBookIds = bound.isEmpty ? {currentBookId} : bound.toSet();
        if (info.startDate > 0) {
          final sd = DateTime.fromMillisecondsSinceEpoch(info.startDate);
          _startDate = DateTime(sd.year, sd.month, sd.day, sd.hour, sd.minute);
        }
        if (info.endDate != noRef && info.endDate > 0) {
          final ed = DateTime.fromMillisecondsSinceEpoch(info.endDate);
          _endDate = DateTime(ed.year, ed.month, ed.day);
        }
      } else {
        _selectedBookIds = {currentBookId};
      }
    } catch (e) {
      _error = safeMessage(e);
    }
    if (mounted) {
      setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _principalCtrl.dispose();
    _fundingAmountCtrl.dispose();
    _remarkCtrl.dispose();
    super.dispose();
  }

  Future<DiyToolbarConfig> _resolvePickerStyles() async {
    final cached = ref.exists(databaseProvider)
        ? ref.read(diyToolbarConfigProvider).value
        : null;
    if (cached != null) return cached;
    if (!ref.exists(databaseProvider)) return DiyToolbarConfig.defaults();
    try {
      final service = await ref.read(billAttachmentServiceProvider.future);
      return await service.getDiyToolbarConfig();
    } catch (_) {
      return DiyToolbarConfig.defaults();
    }
  }

  void _persistPickerStyles({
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
          commandId: _ids.forPayload([
            'debt-editor-dt-style',
            seq,
            updated.toJson(),
          ]),
          config: updated,
        );
      } catch (_) {}
    }());
  }

  Future<void> _pickStartDate() async {
    FocusScope.of(context).unfocus();
    final diyConfig = await _resolvePickerStyles();
    if (!mounted) return;
    final effectiveDateStyle = _localDateStyle ?? diyConfig.datePickerStyle;
    final effectiveTimeStyle = _localTimeStyle ?? diyConfig.timePickerStyle;
    final now = DateTime.now();
    final defaultNow = DateTime(
      now.year,
      now.month,
      now.day,
      now.hour,
      now.minute,
    );
    final res = await showRecordDateTimeDialog(
      context: context,
      initialDateTime: _startDate ?? defaultNow,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100, 12, 31),
      initialDateWheelStyle: effectiveDateStyle == RecordDatePickerStyle.wheel,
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
        _persistPickerStyles(nextDate: nextDate, nextTime: nextTime);
      },
    );
    if (res != null && mounted) {
      setState(() {
        final picked = res.dateTime;
        final next = DateTime(
          picked.year,
          picked.month,
          picked.day,
          picked.hour,
          picked.minute,
        );
        final nextDay = DateTime(next.year, next.month, next.day);
        _startDate = next;
        _localDateStyle = res.dateWheelStyle
            ? RecordDatePickerStyle.wheel
            : RecordDatePickerStyle.calendar;
        _localTimeStyle = res.timeDialStyle
            ? RecordTimePickerStyle.dial
            : RecordTimePickerStyle.wheel;
        _startDateError = null;
        _error = null;
        if (_endDate != null &&
            DateTime(
              _endDate!.year,
              _endDate!.month,
              _endDate!.day,
            ).isBefore(nextDay)) {
          _endDate = nextDay;
          _endDateError = null;
        }
      });
    }
  }

  Future<void> _pickEndDate() async {
    FocusScope.of(context).unfocus();
    final diyConfig = await _resolvePickerStyles();
    if (!mounted) return;
    final effectiveDateStyle = _localDateStyle ?? diyConfig.datePickerStyle;
    final effectiveTimeStyle = _localTimeStyle ?? diyConfig.timePickerStyle;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final startDay = _startDate == null
        ? null
        : DateTime(_startDate!.year, _startDate!.month, _startDate!.day);
    final anchor = startDay ?? today;
    final picked = await showTallyDatePickerSheetOrDialog(
      context: context,
      initialDate: _endDate ?? anchor,
      firstDate: startDay ?? DateTime(2000),
      lastDate: DateTime(2100, 12, 31),
      initialDateWheelStyle: effectiveDateStyle == RecordDatePickerStyle.wheel,
      onDateWheelStyleChanged: (dateWheelStyle) {
        final nextDate = dateWheelStyle
            ? RecordDatePickerStyle.wheel
            : RecordDatePickerStyle.calendar;
        _localDateStyle = nextDate;
        _persistPickerStyles(
          nextDate: nextDate,
          nextTime: _localTimeStyle ?? effectiveTimeStyle,
        );
      },
    );
    if (picked != null && mounted) {
      setState(() {
        _endDate = DateTime(picked.year, picked.month, picked.day);
        _endDateError = null;
        _error = null;
      });
    }
  }

  Future<void> _save() async {
    if (_busy) return;
    final debtCurr = normalizeCurrency(_currency) ?? baseCurrency;

    String? nameErr;
    String? principalErr;
    String? fundingAmtErr;
    String? booksErr;
    String? startDateErr;
    String? endDateErr;
    String? firstBanner;
    final errorKeys = <GlobalKey>[];

    final trimmedName = _nameCtrl.text.trim();
    if (trimmedName.isEmpty || trimmedName.length > 50) {
      nameErr = trimmedName.isEmpty ? '必填项' : '不能超过 50 字';
      firstBanner ??= _isDeposit ? '押金名称须为 1–50 字' : '借贷对象名称须为 1–50 字';
      errorKeys.add(_nameFieldKey);
    }

    if (!_editing) {
      try {
        final parsedPrincipal = parseDebtAmount(
          _principalCtrl.text,
          currency: debtCurr,
        );
        if (parsedPrincipal.units <= BigInt.zero) {
          principalErr = '须大于 0';
          firstBanner ??= _isDeposit ? '押金金额须大于 0' : '本金金额须大于 0';
          errorKeys.add(_principalFieldKey);
        }
      } on Failure catch (f) {
        principalErr = f.message;
        firstBanner ??= f.message;
        errorKeys.add(_principalFieldKey);
      }

      if (_fundingAssetId != noRef &&
          _fundingAmountCtrl.text.trim().isNotEmpty) {
        try {
          final parsedFunding = parseDebtAmount(_fundingAmountCtrl.text);
          if (parsedFunding.units <= BigInt.zero) {
            fundingAmtErr = '须大于 0';
            firstBanner ??= '资金账户实际变动金额须大于 0';
            errorKeys.add(_fundingAmountFieldKey);
          }
        } on Failure catch (f) {
          fundingAmtErr = f.message;
          firstBanner ??= f.message;
          errorKeys.add(_fundingAmountFieldKey);
        }
      }
    }

    if (_selectedBookIds.isEmpty) {
      booksErr = '必选项';
      firstBanner ??= '请至少选择一个关联账本';
      errorKeys.add(_booksFieldKey);
    }

    final startDate = _startDate;
    if (startDate == null) {
      startDateErr = '必选项';
      firstBanner ??= _isDeposit ? '请选择交押金日期' : '请选择借款日期';
      errorKeys.add(_startDateFieldKey);
    } else if (_endDate != null) {
      final startDay = DateTime(startDate.year, startDate.month, startDate.day);
      final endDay = DateTime(_endDate!.year, _endDate!.month, _endDate!.day);
      if (endDay.isBefore(startDay)) {
        endDateErr = '不能早于起始日期';
        firstBanner ??= _isDeposit ? '预计退回日期不能早于交押金日期' : '到期日期不能早于借款日期';
        errorKeys.add(_endDateFieldKey);
      }
    }

    if (firstBanner != null) {
      setState(() {
        _nameError = nameErr;
        _principalError = principalErr;
        _fundingAmountError = fundingAmtErr;
        _booksError = booksErr;
        _startDateError = startDateErr;
        _endDateError = endDateErr;
        _error = firstBanner;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          scrollToFirstFormError(errorKeys);
        }
      });
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
      _nameError = null;
      _principalError = null;
      _fundingAmountError = null;
      _booksError = null;
      _startDateError = null;
      _endDateError = null;
    });
    try {
      final orderedBooks = _selectedBookIds.toList()..sort();
      final startMs = startDate!.millisecondsSinceEpoch;
      final int endMs;
      if (_endDate == null) {
        endMs = noRef;
      } else {
        final rawEndMs = DateTime(
          _endDate!.year,
          _endDate!.month,
          _endDate!.day,
        ).millisecondsSinceEpoch;
        endMs = rawEndMs < startMs ? startMs : rawEndMs;
      }
      final service = await ref.read(debtServiceProvider.future);

      if (_editing) {
        await service.updateDebt(
          commandId: _ids.forPayload([
            'edit-debt',
            widget.debtId,
            _nameCtrl.text,
            startMs,
            endMs,
            _countedInNetWorth,
            _remarkCtrl.text,
            orderedBooks,
          ]),
          debtId: widget.debtId!,
          name: _nameCtrl.text,
          startDate: startMs,
          endDate: endMs,
          countedInNetWorth: _countedInNetWorth,
          remark: _remarkCtrl.text,
          bookIds: orderedBooks,
        );
      } else {
        final principal = parseDebtAmount(
          _principalCtrl.text,
          currency: debtCurr,
        );
        Money? explicitFundingAmount;
        if (_fundingAssetId != noRef &&
            _fundingAmountCtrl.text.trim().isNotEmpty) {
          final ledgerQ = await ref.read(queriesProvider.future);
          final selectedAcc = await ledgerQ.getAsset(_fundingAssetId);
          if (!mounted) return;
          final accCurr =
              normalizeCurrency(selectedAcc?.currency) ?? baseCurrency;
          explicitFundingAmount = parseDebtAmount(
            _fundingAmountCtrl.text,
            currency: accCurr,
          );
        }
        await service.createDebt(
          commandId: _ids.forPayload([
            'create-debt',
            _subType,
            _nameCtrl.text,
            principal.toJson(),
            orderedBooks,
            startMs,
            endMs,
            _fundingAssetId,
            explicitFundingAmount?.toJson(),
            _countedInNetWorth,
            _currency,
            _remarkCtrl.text,
            if (_isDeposit) _isDeposit,
          ]),
          subType: _subType,
          name: _nameCtrl.text,
          principal: principal,
          bookId: orderedBooks.first,
          bookIds: orderedBooks,
          startDate: startMs,
          endDate: endMs,
          fundingAssetId: _fundingAssetId,
          fundingAmount: explicitFundingAmount,
          countedInNetWorth: _countedInNetWorth,
          isDeposit: _isDeposit,
          currency: _currency,
          remark: _remarkCtrl.text,
        );
      }
      await syncDesktopWidgetsBestEffort(ref);
      widget.onSavedWithDepositFlag?.call(_isDeposit);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final books = ref.watch(booksProvider).value ?? _initialBooks;
    final currencies =
        ref.watch(currenciesProvider).value ?? _initialCurrencies;
    final fundingAccounts =
        ref.watch(debtFundingAccountsProvider).value ?? _initialFundingAccounts;
    final selectedFunding = fundingAccounts
        .where((a) => a.id == _fundingAssetId)
        .firstOrNull;
    final debtCurr = normalizeCurrency(_currency) ?? baseCurrency;
    final fundingCurr =
        normalizeCurrency(selectedFunding?.currency) ?? baseCurrency;
    final crossCurrency = _fundingAssetId != noRef && debtCurr != fundingCurr;

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    return PopScope(
      canPop: !_busy,
      child: DesktopModalEscapeScope(
        enabled: isPopupModal,
        child: Scaffold(
          key: const Key('debt_editor_page'),
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: Text(
              _editing
                  ? (_isDeposit ? '编辑押金' : '编辑借贷')
                  : (_isDeposit ? '新建押金' : '新建借贷'),
            ),
            actions: buildModalAppBarActions(context, isModal: isPopupModal),
          ),
          bottomNavigationBar: TallyEditorBottomBar(
            isDesktop: isDesktop,
            onSave: _save,
            busy: _busy,
            enabled: !_loading,
            saveButtonKey: const Key('save_debt_button'),
            errorText: _error,
            errorKey: const Key('debt_editor_error'),
          ),
          body: _loading
              ? const Loading()
              : Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 640),
                    child: ListView(
                      padding: isDesktop
                          ? const EdgeInsets.fromLTRB(20, 12, 20, 16)
                          : const EdgeInsets.all(16),
                      children: [
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            TallyFormCard(
                              title: '基本信息',
                              spacing: 12,
                              children: [
                                if (!_editing)
                                  SizedBox(
                                    width: double.infinity,
                                    child: SegmentedButton<int>(
                                      key: const Key('debt_direction_selector'),
                                      showSelectedIcon: false,
                                      style: const ButtonStyle(
                                        visualDensity: VisualDensity.compact,
                                        padding: WidgetStatePropertyAll(
                                          EdgeInsets.symmetric(horizontal: 6),
                                        ),
                                      ),
                                      segments: const [
                                        ButtonSegment<int>(
                                          value: _kModeLend,
                                          label: FittedBox(
                                            fit: BoxFit.scaleDown,
                                            child: Text(
                                              '借出（应收）',
                                              maxLines: 1,
                                              softWrap: false,
                                            ),
                                          ),
                                        ),
                                        ButtonSegment<int>(
                                          value: _kModeDeposit,
                                          label: FittedBox(
                                            fit: BoxFit.scaleDown,
                                            child: Text(
                                              '押金（应收）',
                                              maxLines: 1,
                                              softWrap: false,
                                            ),
                                          ),
                                        ),
                                        ButtonSegment<int>(
                                          value: _kModeBorrow,
                                          label: FittedBox(
                                            fit: BoxFit.scaleDown,
                                            child: Text(
                                              '借入（应付）',
                                              maxLines: 1,
                                              softWrap: false,
                                            ),
                                          ),
                                        ),
                                      ],
                                      selected: {_selectedMode},
                                      onSelectionChanged: _busy
                                          ? null
                                          : (s) => setState(() {
                                              final picked = s.first;
                                              if (picked == _kModeDeposit) {
                                                _subType = AssetType.debtLend;
                                                _isDeposit = true;
                                              } else {
                                                _subType = picked;
                                                _isDeposit = false;
                                              }
                                              _nameError = null;
                                              _principalError = null;
                                              _startDateError = null;
                                              _endDateError = null;
                                              _error = null;
                                            }),
                                    ),
                                  )
                                else
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 2,
                                      vertical: 4,
                                    ),
                                    child: Row(
                                      children: [
                                        Text(
                                          '借贷方向',
                                          style: Theme.of(context)
                                              .textTheme
                                              .bodyMedium
                                              ?.copyWith(
                                                color: Theme.of(
                                                  context,
                                                ).colorScheme.onSurfaceVariant,
                                              ),
                                        ),
                                        const Spacer(),
                                        Text(
                                          _isDeposit
                                              ? '押金（应收）'
                                              : (_subType ==
                                                        AssetType.debtBorrow
                                                    ? '借入（应付）'
                                                    : '借出（应收）'),
                                          style: Theme.of(context)
                                              .textTheme
                                              .bodyMedium
                                              ?.copyWith(
                                                fontWeight: FontWeight.w600,
                                              ),
                                        ),
                                      ],
                                    ),
                                  ),
                                KeyedSubtree(
                                  key: _nameFieldKey,
                                  child: TextField(
                                    key: const Key('debt_name_input'),
                                    controller: _nameCtrl,
                                    enabled: !_busy,
                                    onChanged: (_) {
                                      if (_nameError != null ||
                                          _error != null) {
                                        setState(() {
                                          _nameError = null;
                                          _error = null;
                                        });
                                      }
                                    },
                                    decoration: InputDecoration(
                                      labelText: _isDeposit
                                          ? '押金名称 / 对方'
                                          : (_subType == AssetType.debtBorrow
                                                ? '债权人 / 借入方名称'
                                                : '借款人 / 借出对象名称'),
                                      hintText: _isDeposit
                                          ? '如：租房押金、酒店押金、购物定金'
                                          : '如：张三、朋友周转',
                                      errorText: _nameError,
                                    ),
                                  ),
                                ),
                                if (!_editing) ...[
                                  KeyedSubtree(
                                    key: _principalFieldKey,
                                    child: TextField(
                                      key: const Key('debt_principal_input'),
                                      controller: _principalCtrl,
                                      enabled: !_busy,
                                      keyboardType:
                                          const TextInputType.numberWithOptions(
                                            decimal: true,
                                          ),
                                      inputFormatters:
                                          debtAmountInputFormatters,
                                      onChanged: (_) {
                                        if (_principalError != null ||
                                            _error != null) {
                                          setState(() {
                                            _principalError = null;
                                            _error = null;
                                          });
                                        }
                                      },
                                      decoration: InputDecoration(
                                        labelText: _isDeposit
                                            ? (_currency != null &&
                                                      debtCurr != baseCurrency
                                                  ? '押金金额 ($debtCurr)'
                                                  : '押金金额')
                                            : (_subType == AssetType.debtBorrow
                                                  ? '借入总本金 ($debtCurr)'
                                                  : '借出总本金 ($debtCurr)'),
                                        errorText: _principalError,
                                      ),
                                    ),
                                  ),
                                  if (currencies.length > 1 ||
                                      (_currency != null &&
                                          _currency != baseCurrency))
                                    TallySelectField<String?>(
                                      key: const Key('debt_currency_selector'),
                                      label: _isDeposit ? '押金币种' : '借贷币种',
                                      value: _currency,
                                      enabled: !_busy,
                                      options: [
                                        const TallySelectOption<String?>(
                                          value: null,
                                          label: '默认本位币 (CNY)',
                                        ),
                                        if (_currency != null &&
                                            _currency != baseCurrency &&
                                            !currencies.any(
                                              (c) => c.code == _currency,
                                            ))
                                          TallySelectOption<String?>(
                                            value: _currency,
                                            label: _currency!,
                                          ),
                                        for (final c in currencies)
                                          if (c.code != baseCurrency)
                                            TallySelectOption<String?>(
                                              value: c.code,
                                              label: '${c.name} (${c.code})',
                                            ),
                                      ],
                                      onChanged: (v) =>
                                          setState(() => _currency = v),
                                    ),
                                  TallyAccountSelectField(
                                    key: const Key('debt_funding_selector'),
                                    label: _isDeposit
                                        ? '扣款资金账户（可选）'
                                        : (_subType == AssetType.debtBorrow
                                              ? '收款资金账户（可选）'
                                              : '付款资金账户（可选）'),
                                    assets: fundingAccounts,
                                    value:
                                        fundingAccounts.any(
                                          (a) => a.id == _fundingAssetId,
                                        )
                                        ? _fundingAssetId
                                        : null,
                                    allowNone: true,
                                    noneLabel: '不关联资金账户',
                                    enabled: !_busy,
                                    onChanged: (v) => setState(() {
                                      _fundingAssetId = v ?? noRef;
                                      _fundingAmountError = null;
                                      _error = null;
                                    }),
                                  ),
                                  if (crossCurrency)
                                    KeyedSubtree(
                                      key: _fundingAmountFieldKey,
                                      child: TextField(
                                        key: const Key(
                                          'debt_funding_amount_input',
                                        ),
                                        controller: _fundingAmountCtrl,
                                        enabled: !_busy,
                                        keyboardType:
                                            const TextInputType.numberWithOptions(
                                              decimal: true,
                                            ),
                                        inputFormatters:
                                            debtAmountInputFormatters,
                                        onChanged: (_) {
                                          if (_fundingAmountError != null ||
                                              _error != null) {
                                            setState(() {
                                              _fundingAmountError = null;
                                              _error = null;
                                            });
                                          }
                                        },
                                        decoration: InputDecoration(
                                          labelText:
                                              '资金账户实际变动金额 ($fundingCurr)',
                                          helperText: '留空按汇率自动折算',
                                          errorText: _fundingAmountError,
                                        ),
                                      ),
                                    ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 12),
                            TallyFormCard(
                              title: '账本与日期',
                              spacing: 12,
                              children: [
                                KeyedSubtree(
                                  key: _booksFieldKey,
                                  child: TallyMultiSelectField<int>(
                                    key: const Key('debt_books_picker'),
                                    label: '关联账本',
                                    placeholder: '请选择账本',
                                    errorText: _booksError,
                                    enabled: !_busy && books.isNotEmpty,
                                    values: _selectedBookIds,
                                    options: [
                                      for (final b in books)
                                        TallySelectOption<int>(
                                          value: b.id,
                                          label: b.name,
                                          optionKey: Key(
                                            'debt_book_chip_${b.id}',
                                          ),
                                        ),
                                    ],
                                    onChanged: (next) {
                                      if (next.isEmpty) return;
                                      setState(() {
                                        _selectedBookIds = next;
                                        _booksError = null;
                                        _error = null;
                                      });
                                    },
                                  ),
                                ),
                                KeyedSubtree(
                                  key: _startDateFieldKey,
                                  child: TallyDateFormField(
                                    key: const Key('debt_start_date_tile'),
                                    label: _isDeposit ? '交押金日期' : '借款日期',
                                    valueText: _startDate == null
                                        ? null
                                        : formatDateTime(_startDate!),
                                    placeholder: _isDeposit
                                        ? '请选择交押金日期'
                                        : '请选择借款日期',
                                    errorText: _startDateError,
                                    enabled: !_busy,
                                    onTap: _pickStartDate,
                                  ),
                                ),
                                KeyedSubtree(
                                  key: _endDateFieldKey,
                                  child: TallyDateFormField(
                                    key: const Key('debt_end_date_tile'),
                                    label: _isDeposit
                                        ? '预计退回日期（可选）'
                                        : '到期日期（可选）',
                                    valueText: _endDate == null
                                        ? null
                                        : formatDate(_endDate!),
                                    placeholder: '未设置',
                                    errorText: _endDateError,
                                    enabled: !_busy,
                                    onTap: _pickEndDate,
                                    clearButtonKey: const Key(
                                      'clear_debt_end_date',
                                    ),
                                    clearTooltip: _isDeposit
                                        ? '清除预计退回日期'
                                        : '清除到期日期',
                                    onClear: _endDate == null
                                        ? null
                                        : () => setState(() {
                                            _endDate = null;
                                            _endDateError = null;
                                            _error = null;
                                          }),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            TallyFormCard(
                              title: '统计与备注',
                              spacing: 8,
                              children: [
                                SwitchListTile(
                                  key: const Key('debt_counted_switch'),
                                  contentPadding: EdgeInsets.zero,
                                  title: Text(
                                    _subType == AssetType.debtBorrow
                                        ? '计入总负债'
                                        : '计入总资产',
                                  ),
                                  subtitle: const Text('关闭后不计入净资产与借贷顶部汇总'),
                                  value: _countedInNetWorth,
                                  onChanged: _busy
                                      ? null
                                      : (v) => setState(
                                          () => _countedInNetWorth = v,
                                        ),
                                ),
                                TextField(
                                  key: const Key('debt_remark_input'),
                                  controller: _remarkCtrl,
                                  enabled: !_busy,
                                  decoration: const InputDecoration(
                                    labelText: '备注（可选）',
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
        ),
      ),
    );
  }
}
