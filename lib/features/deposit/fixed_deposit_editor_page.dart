import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../data/db/database.dart';
import '../../data/deposit/fixed_deposit_service.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/currency_rates.dart';
import '../../domain/rules/fixed_deposit.dart';
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../records/record_editor_page.dart'
    show amountInputFormatters, parseAmount;
import 'fixed_deposit_providers.dart';

final _rateInputFormatters = <TextInputFormatter>[
  FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d{0,8}')),
];

final _intInputFormatters = <TextInputFormatter>[
  FilteringTextInputFormatter.digitsOnly,
];

/// Create / edit screen for a fixed deposit (`FixedDepositAddEditActivity`, docs/modules/fixed-deposit.md R1..R6).
class FixedDepositEditorPage extends ConsumerStatefulWidget {
  const FixedDepositEditorPage({
    super.key,
    this.initialAssetId,
    this.assetId,
    this.depositIndex,
  });

  /// Optional preselected host account when creating a new deposit.
  final int? initialAssetId;

  /// Host account ID when editing an existing deposit.
  final int? assetId;

  /// Index inside `asset.fixed_deposit_info` when editing (`null` = create).
  final int? depositIndex;

  @override
  ConsumerState<FixedDepositEditorPage> createState() =>
      _FixedDepositEditorPageState();
}

class _FixedDepositEditorPageState
    extends ConsumerState<FixedDepositEditorPage> {
  final _principalCtrl = TextEditingController();
  final _rateCtrl = TextEditingController(text: '2.4');
  final _periodCountCtrl = TextEditingController(text: '1');
  final _expectedIncomeCtrl = TextEditingController(text: '0.00');
  final _remarkCtrl = TextEditingController();
  final _ids = CommandIds();

  final _hostAssetFieldKey = GlobalKey();
  final _principalFieldKey = GlobalKey();
  final _rateFieldKey = GlobalKey();
  final _periodCountFieldKey = GlobalKey();
  final _depositDateFieldKey = GlobalKey();
  final _expectedIncomeFieldKey = GlobalKey();

  int _hostAssetId = noRef;
  int _fromAssetId = noRef;
  bool _updateAssetBalance = false;
  bool _createBalanceAdjustRecord = true;
  int _periodUnit = DepositPeriodUnit.year;
  int _rolloverMode = FixedDepositRolloverMode.none;
  String _currency = '';
  int? _depositDateMs;
  int? _dueDateMs;
  int _loadedNowMs = DateTime.now().millisecondsSinceEpoch;

  List<Asset> _loadedEligibleAssets = const <Asset>[];
  List<Currency> _loadedCurrencies = const <Currency>[];
  Asset? _historicalFromAsset;

  bool _loading = true;
  bool _busy = false;
  bool _isSettled = false;
  bool _suppressAutoCalc = false;
  String? _error;
  String? _hostAssetError;
  String? _principalError;
  String? _rateError;
  String? _periodCountError;
  String? _depositDateError;
  String? _expectedIncomeError;

  bool get _editing => widget.assetId != null && widget.depositIndex != null;

  @override
  void initState() {
    super.initState();
    _principalCtrl.addListener(_onCoreFieldChanged);
    _rateCtrl.addListener(_onCoreFieldChanged);
    _periodCountCtrl.addListener(_onCoreFieldChanged);
    _load();
  }

  @override
  void dispose() {
    _principalCtrl.dispose();
    _rateCtrl.dispose();
    _periodCountCtrl.dispose();
    _expectedIncomeCtrl.dispose();
    _remarkCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final db = await ref.read(databaseProvider.future);
      final queries = await ref.read(fixedDepositQueriesProvider.future);
      final eligible = await queries.getEligibleAssets();
      final loadedCurrencies = await db.select(db.currencies).get();
      final now = db.nowMs();

      _loadedEligibleAssets = eligible;
      _loadedCurrencies = loadedCurrencies;
      _loadedNowMs = now;

      _suppressAutoCalc = true;
      if (_editing) {
        final host = eligible.where((a) => a.id == widget.assetId).firstOrNull;
        if (host == null) {
          throw const Failure(FailureCode.validation, '宿主账户不存在或不可用');
        }
        final items = decodeFixedDepositList(host.fixedDepositInfo);
        final idx = widget.depositIndex!;
        if (idx < 0 || idx >= items.length) {
          throw const Failure(FailureCode.validation, '定期存款条目不存在');
        }
        final item = items[idx];
        Asset? historicalFrom;
        if (item.fromAssetId != noRef &&
            !eligible.any((a) => a.id == item.fromAssetId)) {
          historicalFrom = await (db.select(
            db.assets,
          )..where((t) => t.id.equals(item.fromAssetId))).getSingleOrNull();
        }
        _historicalFromAsset = historicalFrom;
        _hostAssetId = host.id;
        _fromAssetId = item.fromAssetId;
        _updateAssetBalance = item.updateAssetBalance;
        _createBalanceAdjustRecord =
            item.adjustRecordId != null || !item.updateAssetBalance;
        _periodUnit = item.periodUnit;
        _periodCountCtrl.text = '${item.periodCount}';
        _principalCtrl.text = formatMinor(item.moneyMinor);
        _rateCtrl.text = annualRateToPercentString(item.annualRate);
        _currency = normalizeCurrency(item.currency) ?? '';
        _depositDateMs = item.depositDate;
        _dueDateMs = item.dueDate;
        _expectedIncomeCtrl.text = formatMinor(item.expectedIncomeMinor);
        _remarkCtrl.text = item.remark;
        _rolloverMode = item.rolloverMode;
        _isSettled = item.isSettled;
      } else {
        final preselected =
            widget.initialAssetId != null &&
                eligible.any((a) => a.id == widget.initialAssetId)
            ? widget.initialAssetId!
            : noRef;
        _hostAssetId = preselected;
        _rolloverMode = FixedDepositRolloverMode.none;
        _depositDateMs = null;
        _dueDateMs = null;
        _recalculateDerived();
      }
    } catch (e) {
      _error = safeMessage(e);
    } finally {
      _suppressAutoCalc = false;
      if (mounted) setState(() => _loading = false);
    }
  }

  void _onCoreFieldChanged() {
    if (_suppressAutoCalc || _isSettled) return;
    setState(_recalculateDerived);
  }

  /// Recalculates due date and expected income whenever principal, annual rate,
  /// period count, period unit, or deposit date changes (`docs/modules/fixed-deposit.md` R2, §1.2).
  void _recalculateDerived() {
    final count = int.tryParse(_periodCountCtrl.text.trim()) ?? 1;
    final depositDateMs = _depositDateMs;
    if (depositDateMs != null) {
      _dueDateMs = calculateDueDate(
        depositDateMs: depositDateMs,
        periodUnit: _periodUnit,
        periodCount: count < 1 ? 1 : count,
      );
    } else {
      _dueDateMs = null;
    }

    try {
      final principal = parseAmount(_principalCtrl.text);
      if (principal.units <= BigInt.zero || count < 1) {
        _expectedIncomeCtrl.text = '0.00';
        return;
      }
      final rateText = _rateCtrl.text.trim();
      if (rateText.isEmpty) {
        _expectedIncomeCtrl.text = '0.00';
        return;
      }
      final rate = percentToAnnualRate(rateText);
      final expectedMinor = calculateExpectedIncomeMinor(
        principal: principal,
        annualRate: rate,
        periodUnit: _periodUnit,
        periodCount: count,
      );
      _expectedIncomeCtrl.text = formatMinor(expectedMinor);
    } on Failure {
      // Keep previous text while user is mid-typing invalid characters.
    }
  }

  Future<void> _pickDepositDate() async {
    if (_busy || _isSettled) return;
    final current = DateTime.fromMillisecondsSinceEpoch(
      _depositDateMs ?? _loadedNowMs,
    );
    final picked = await showTallyDatePickerSheetOrDialog(
      context: context,
      initialDate: current,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _depositDateMs = DateTime(
        picked.year,
        picked.month,
        picked.day,
        current.hour,
        current.minute,
        current.second,
        current.millisecond,
      ).millisecondsSinceEpoch;
      _depositDateError = null;
      _error = null;
      _recalculateDerived();
    });
  }

  Future<void> _pickDueDate() async {
    if (_busy || _isSettled) return;
    final current = DateTime.fromMillisecondsSinceEpoch(
      _dueDateMs ?? _depositDateMs ?? _loadedNowMs,
    );
    final picked = await showTallyDatePickerSheetOrDialog(
      context: context,
      initialDate: current,
      firstDate: DateTime(2000),
      lastDate: DateTime(2150),
    );
    if (picked == null || !mounted) return;
    final baseTime = DateTime.fromMillisecondsSinceEpoch(
      _depositDateMs ?? _loadedNowMs,
    );
    setState(() {
      _dueDateMs = DateTime(
        picked.year,
        picked.month,
        picked.day,
        baseTime.hour,
        baseTime.minute,
        baseTime.second,
        baseTime.millisecond,
      ).millisecondsSinceEpoch;
    });
  }

  Future<void> _save() async {
    if (_busy) return;
    if (!(_editing && _isSettled)) {
      String? hostErr;
      String? principalErr;
      String? rateErr;
      String? periodCountErr;
      String? depositDateErr;
      String? expectedErr;
      String? firstBanner;
      final errorKeys = <GlobalKey>[];

      if (_hostAssetId == noRef) {
        hostErr = '请先选择宿主账户';
        firstBanner ??= '请选择定存宿主账户';
        errorKeys.add(_hostAssetFieldKey);
      }

      try {
        final parsedPrincipal = parseAmount(_principalCtrl.text);
        if (parsedPrincipal.units <= BigInt.zero) {
          principalErr = '须大于 0';
          firstBanner ??= '定存本金须大于 0';
          errorKeys.add(_principalFieldKey);
        }
      } on Failure catch (f) {
        principalErr = f.message;
        firstBanner ??= f.message;
        errorKeys.add(_principalFieldKey);
      }

      try {
        percentToAnnualRate(_rateCtrl.text);
      } on Failure catch (f) {
        rateErr = f.message;
        firstBanner ??= f.message;
        errorKeys.add(_rateFieldKey);
      }

      final parsedCount = int.tryParse(_periodCountCtrl.text.trim());
      if (parsedCount == null || parsedCount < 1) {
        periodCountErr = '须为正整数';
        firstBanner ??= '存期须为正整数';
        errorKeys.add(_periodCountFieldKey);
      }

      if (_depositDateMs == null) {
        depositDateErr = '请先选择存入日期';
        firstBanner ??= '请选择存入日期';
        errorKeys.add(_depositDateFieldKey);
      }

      try {
        final parsedExpected = parseAmount(_expectedIncomeCtrl.text);
        if (parsedExpected.isNegative) {
          expectedErr = '不能为负数';
          firstBanner ??= '预期收益不能为负数';
          errorKeys.add(_expectedIncomeFieldKey);
        }
      } on Failure catch (f) {
        expectedErr = f.message;
        firstBanner ??= f.message;
        errorKeys.add(_expectedIncomeFieldKey);
      }

      if (firstBanner != null) {
        setState(() {
          _hostAssetError = hostErr;
          _principalError = principalErr;
          _rateError = rateErr;
          _periodCountError = periodCountErr;
          _depositDateError = depositDateErr;
          _expectedIncomeError = expectedErr;
          _error = firstBanner;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            scrollToFirstFormError(errorKeys);
          }
        });
        return;
      }
    }

    setState(() {
      _busy = true;
      _error = null;
      _hostAssetError = null;
      _principalError = null;
      _rateError = null;
      _periodCountError = null;
      _depositDateError = null;
      _expectedIncomeError = null;
    });
    try {
      final service = await ref.read(fixedDepositServiceProvider.future);
      if (_editing && _isSettled) {
        final newRemark = _remarkCtrl.text.trim();
        await service.updateDepositRemark(
          commandId: _ids.forPayload([
            'settled-remark',
            widget.assetId,
            widget.depositIndex,
            newRemark,
          ]),
          assetId: widget.assetId!,
          index: widget.depositIndex!,
          remark: newRemark,
        );
        if (mounted) Navigator.of(context).pop();
        return;
      }

      if (_hostAssetId == noRef) {
        throw const Failure(FailureCode.validation, '请选择定存宿主账户');
      }
      final principal = parseAmount(_principalCtrl.text);
      if (principal.units <= BigInt.zero) {
        throw const Failure(FailureCode.validation, '定存本金须大于 0');
      }
      final annualRate = percentToAnnualRate(_rateCtrl.text);
      final periodCount = int.tryParse(_periodCountCtrl.text.trim());
      if (periodCount == null || periodCount < 1) {
        throw const Failure(FailureCode.validation, '存期须为正整数');
      }
      final depositDateMs = _depositDateMs;
      if (depositDateMs == null) {
        throw const Failure(FailureCode.validation, '请选择存入日期');
      }
      final expectedMoney = parseAmount(_expectedIncomeCtrl.text);
      if (expectedMoney.isNegative) {
        throw const Failure(FailureCode.validation, '预期收益不能为负数');
      }
      final bookId = ref.read(currentBookIdProvider).value;
      final effectiveFromAssetId = _fromAssetId == _hostAssetId
          ? noRef
          : _fromAssetId;

      final draft = FixedDepositDraft(
        targetAssetId: _hostAssetId,
        principal: principal,
        annualRate: annualRate,
        periodUnit: _periodUnit,
        periodCount: periodCount,
        depositDate: depositDateMs,
        dueDateOverride: _dueDateMs,
        expectedIncomeMinorOverride: expectedMoney.storageMinor,
        currency: _currency.isEmpty ? null : _currency,
        fromAssetId: effectiveFromAssetId,
        updateAssetBalance: effectiveFromAssetId == noRef
            ? _updateAssetBalance
            : false,
        createBalanceAdjustRecord: _createBalanceAdjustRecord,
        remark: _remarkCtrl.text.trim(),
        bookId: bookId,
        rolloverMode: _rolloverMode,
      );

      if (_editing) {
        await service.updateDeposit(
          commandId: _ids.forPayload([
            'update',
            widget.assetId,
            widget.depositIndex,
            ...draft.payload,
          ]),
          assetId: widget.assetId!,
          index: widget.depositIndex!,
          draft: draft,
        );
      } else {
        await service.createDeposit(
          commandId: _ids.forPayload(['create', ...draft.payload]),
          draft: draft,
        );
      }
      await syncDesktopWidgetsBestEffort(ref);
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(currentBookIdProvider);
    final eligibleAssets =
        ref.watch(eligibleDepositAssetsProvider).value ?? _loadedEligibleAssets;
    final currencies = ref.watch(currenciesProvider).value ?? _loadedCurrencies;

    final validHostAssetId = eligibleAssets.any((a) => a.id == _hostAssetId)
        ? _hostAssetId
        : noRef;

    final seenCurrencyCodes = <String>{'', baseCurrency};
    final currencyOptions = <TallySelectOption<String>>[
      const TallySelectOption(value: '', label: '跟随宿主账户币种'),
      const TallySelectOption(value: baseCurrency, label: '人民币（CNY）'),
      for (final c in currencies)
        if (c.enable && seenCurrencyCodes.add(c.code))
          TallySelectOption(value: c.code, label: '${c.name}（${c.code}）'),
      if (_currency.isNotEmpty && seenCurrencyCodes.add(_currency))
        TallySelectOption(
          value: _currency,
          label: () {
            final match = currencies
                .where((c) => c.code == _currency)
                .firstOrNull;
            return match != null ? '${match.name}（${match.code}）' : _currency;
          }(),
        ),
    ];

    final sourceCandidates = <Asset>[
      for (final a in eligibleAssets)
        if (a.id != validHostAssetId) a,
    ];
    final hasHistoricalFrom =
        _editing &&
        _fromAssetId != noRef &&
        _fromAssetId != validHostAssetId &&
        !sourceCandidates.any((a) => a.id == _fromAssetId);
    final validFromAsset =
        sourceCandidates.any((a) => a.id == _fromAssetId) || hasHistoricalFrom
        ? _fromAssetId
        : noRef;
    final fromPickerAssets = <Asset>[
      ...sourceCandidates,
      if (hasHistoricalFrom &&
          _historicalFromAsset != null &&
          _historicalFromAsset!.id == _fromAssetId)
        _historicalFromAsset!,
    ];
    final isDeletedHistoricalFrom =
        hasHistoricalFrom &&
        (_historicalFromAsset == null ||
            _historicalFromAsset!.id != _fromAssetId);

    final editableFinancials = !_busy && !_isSettled;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    return PopScope(
      canPop: !_busy,
      child: DesktopModalEscapeScope(
        enabled: isPopupModal,
        child: Scaffold(
          key: const Key('fixed_deposit_editor_page'),
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: Text(
              _editing ? (_isSettled ? '编辑定存备注' : '编辑定期存款') : '新建定期存款',
            ),
            actions: buildModalAppBarActions(context, isModal: isPopupModal),
          ),
          bottomNavigationBar: TallyEditorBottomBar(
            isDesktop: isDesktop,
            onSave: _save,
            busy: _busy,
            enabled: !_loading,
            saveButtonKey: const Key('deposit_save_button'),
            errorText: _error,
            errorKey: const Key('deposit_editor_error'),
          ),
          body: _loading
              ? const Loading()
              : Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 640),
                    child: SingleChildScrollView(
                      padding: isDesktop
                          ? const EdgeInsets.fromLTRB(20, 12, 20, 16)
                          : const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (_isSettled) ...[
                            TallyFormCard(
                              padding: const EdgeInsets.all(12),
                              children: [
                                Text(
                                  '该笔定期存款已到期结清，仅支持修改备注（将同步更新关联流水备注）。',
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                          ],
                          TallyFormCard(
                            title: '存单信息',
                            spacing: 12,
                            children: [
                              KeyedSubtree(
                                key: _hostAssetFieldKey,
                                child: TallyAccountSelectField(
                                  key: const Key('deposit_host_asset_dropdown'),
                                  label: '定存宿主账户',
                                  errorText: _hostAssetError,
                                  assets: eligibleAssets,
                                  value: validHostAssetId == noRef
                                      ? null
                                      : validHostAssetId,
                                  allowNone: false,
                                  noneLabel: eligibleAssets.isEmpty
                                      ? '暂无可用普通账户'
                                      : '请选择定存宿主账户',
                                  enabled:
                                      editableFinancials &&
                                      !_editing &&
                                      eligibleAssets.isNotEmpty,
                                  onChanged: (v) {
                                    if (v == null) return;
                                    setState(() {
                                      _hostAssetId = v;
                                      _hostAssetError = null;
                                      _error = null;
                                      if (_fromAssetId == v) {
                                        _fromAssetId = noRef;
                                      }
                                    });
                                  },
                                ),
                              ),
                              TallySelectField<String>(
                                key: const Key('deposit_currency_dropdown'),
                                label: '定存币种',
                                value: _currency,
                                options: currencyOptions,
                                enabled: editableFinancials,
                                onChanged: (v) => setState(() => _currency = v),
                              ),
                              KeyedSubtree(
                                key: _principalFieldKey,
                                child: TextField(
                                  key: const Key('deposit_principal_input'),
                                  controller: _principalCtrl,
                                  enabled: editableFinancials,
                                  keyboardType:
                                      const TextInputType.numberWithOptions(
                                        decimal: true,
                                      ),
                                  inputFormatters: amountInputFormatters,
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
                                    labelText: '定存本金',
                                    errorText: _principalError,
                                  ),
                                ),
                              ),
                              KeyedSubtree(
                                key: _rateFieldKey,
                                child: TextField(
                                  key: const Key('deposit_rate_input'),
                                  controller: _rateCtrl,
                                  enabled: editableFinancials,
                                  keyboardType:
                                      const TextInputType.numberWithOptions(
                                        decimal: true,
                                      ),
                                  inputFormatters: _rateInputFormatters,
                                  onChanged: (_) {
                                    if (_rateError != null || _error != null) {
                                      setState(() {
                                        _rateError = null;
                                        _error = null;
                                      });
                                    }
                                  },
                                  decoration: InputDecoration(
                                    labelText: '年化利率',
                                    suffixText: '%',
                                    errorText: _rateError,
                                  ),
                                ),
                              ),
                              Row(
                                children: [
                                  Expanded(
                                    child: KeyedSubtree(
                                      key: _periodCountFieldKey,
                                      child: TextField(
                                        key: const Key(
                                          'deposit_period_count_input',
                                        ),
                                        controller: _periodCountCtrl,
                                        enabled: editableFinancials,
                                        keyboardType: TextInputType.number,
                                        inputFormatters: _intInputFormatters,
                                        onChanged: (_) {
                                          if (_periodCountError != null ||
                                              _error != null) {
                                            setState(() {
                                              _periodCountError = null;
                                              _error = null;
                                            });
                                          }
                                        },
                                        decoration: InputDecoration(
                                          labelText: '存期',
                                          errorText: _periodCountError,
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  SegmentedButton<int>(
                                    key: const Key(
                                      'deposit_period_unit_selector',
                                    ),
                                    showSelectedIcon: false,
                                    segments: const [
                                      ButtonSegment(
                                        value: DepositPeriodUnit.month,
                                        label: FittedBox(
                                          fit: BoxFit.scaleDown,
                                          child: Text(
                                            '按月',
                                            maxLines: 1,
                                            softWrap: false,
                                          ),
                                        ),
                                      ),
                                      ButtonSegment(
                                        value: DepositPeriodUnit.year,
                                        label: FittedBox(
                                          fit: BoxFit.scaleDown,
                                          child: Text(
                                            '按年',
                                            maxLines: 1,
                                            softWrap: false,
                                          ),
                                        ),
                                      ),
                                    ],
                                    selected: {_periodUnit},
                                    onSelectionChanged: !editableFinancials
                                        ? null
                                        : (s) => setState(() {
                                            _periodUnit = s.first;
                                            _recalculateDerived();
                                          }),
                                  ),
                                ],
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          TallyFormCard(
                            title: '期限与预期收益',
                            spacing: 12,
                            children: [
                              KeyedSubtree(
                                key: _depositDateFieldKey,
                                child: TallyDateFormField(
                                  key: const Key('deposit_date_tile'),
                                  label: '存入日期',
                                  valueText: _depositDateMs == null
                                      ? null
                                      : formatDate(
                                          DateTime.fromMillisecondsSinceEpoch(
                                            _depositDateMs!,
                                          ),
                                        ),
                                  placeholder: '请选择存入日期',
                                  errorText: _depositDateError,
                                  enabled: editableFinancials,
                                  onTap: _pickDepositDate,
                                ),
                              ),
                              TallyDateFormField(
                                key: const Key('deposit_due_date_tile'),
                                label: '到期日期',
                                valueText: _dueDateMs == null
                                    ? null
                                    : formatDate(
                                        DateTime.fromMillisecondsSinceEpoch(
                                          _dueDateMs!,
                                        ),
                                      ),
                                placeholder: '选择存入日期后自动推算',
                                helperText: _dueDateMs != null
                                    ? '已按存期自动推算，可点击修改'
                                    : null,
                                enabled: editableFinancials,
                                onTap: _pickDueDate,
                              ),
                              KeyedSubtree(
                                key: _expectedIncomeFieldKey,
                                child: TextField(
                                  key: const Key(
                                    'deposit_expected_income_input',
                                  ),
                                  controller: _expectedIncomeCtrl,
                                  enabled: editableFinancials,
                                  keyboardType:
                                      const TextInputType.numberWithOptions(
                                        decimal: true,
                                      ),
                                  inputFormatters: amountInputFormatters,
                                  onChanged: (_) {
                                    if (_expectedIncomeError != null ||
                                        _error != null) {
                                      setState(() {
                                        _expectedIncomeError = null;
                                        _error = null;
                                      });
                                    }
                                  },
                                  decoration: InputDecoration(
                                    labelText: '预期总收益',
                                    helperText: '按单利自动计算，支持手动修改覆盖',
                                    errorText: _expectedIncomeError,
                                  ),
                                ),
                              ),
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '到期自动转存',
                                    style: Theme.of(
                                      context,
                                    ).textTheme.labelLarge,
                                  ),
                                  const SizedBox(height: 8),
                                  SizedBox(
                                    width: double.infinity,
                                    child: SegmentedButton<int>(
                                      key: const Key(
                                        'deposit_rollover_mode_selector',
                                      ),
                                      showSelectedIcon: false,
                                      segments: const [
                                        ButtonSegment<int>(
                                          value: FixedDepositRolloverMode.none,
                                          label: FittedBox(
                                            fit: BoxFit.scaleDown,
                                            child: Text(
                                              '不续存',
                                              maxLines: 1,
                                              softWrap: false,
                                            ),
                                          ),
                                        ),
                                        ButtonSegment<int>(
                                          value: FixedDepositRolloverMode
                                              .principalOnly,
                                          label: FittedBox(
                                            fit: BoxFit.scaleDown,
                                            child: Text(
                                              '本金续存',
                                              maxLines: 1,
                                              softWrap: false,
                                            ),
                                          ),
                                        ),
                                        ButtonSegment<int>(
                                          value: FixedDepositRolloverMode
                                              .principalAndInterest,
                                          label: FittedBox(
                                            fit: BoxFit.scaleDown,
                                            child: Text(
                                              '本息续存',
                                              maxLines: 1,
                                              softWrap: false,
                                            ),
                                          ),
                                        ),
                                      ],
                                      selected: {_rolloverMode},
                                      onSelectionChanged: !editableFinancials
                                          ? null
                                          : (s) => setState(
                                              () => _rolloverMode = s.first,
                                            ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          TallyFormCard(
                            title: '资金来源与备注',
                            spacing: 12,
                            children: [
                              if (isDeletedHistoricalFrom)
                                TallySelectField<int>(
                                  key: const Key('deposit_from_asset_dropdown'),
                                  label: '本金转出账户（可选）',
                                  value: validFromAsset,
                                  options: [
                                    const TallySelectOption(
                                      value: noRef,
                                      label: '不选择（无转出账户）',
                                    ),
                                    for (final a in sourceCandidates)
                                      TallySelectOption(
                                        value: a.id,
                                        label: a.name,
                                      ),
                                    TallySelectOption(
                                      value: _fromAssetId,
                                      label: '账户#$_fromAssetId',
                                    ),
                                  ],
                                  enabled: editableFinancials,
                                  onChanged: (v) => setState(() {
                                    _fromAssetId = v;
                                    if (_fromAssetId != noRef) {
                                      _updateAssetBalance = false;
                                    }
                                  }),
                                )
                              else
                                TallyAccountSelectField(
                                  key: const Key('deposit_from_asset_dropdown'),
                                  label: '本金转出账户（可选）',
                                  assets: fromPickerAssets,
                                  value: validFromAsset == noRef
                                      ? null
                                      : validFromAsset,
                                  allowNone: true,
                                  noneLabel: '不选择（无转出账户）',
                                  enabled: editableFinancials,
                                  onChanged: (v) => setState(() {
                                    _fromAssetId = v ?? noRef;
                                    if (_fromAssetId != noRef) {
                                      _updateAssetBalance = false;
                                    }
                                  }),
                                ),
                              if (validFromAsset == noRef) ...[
                                SwitchListTile(
                                  key: const Key(
                                    'deposit_update_balance_switch',
                                  ),
                                  contentPadding: EdgeInsets.zero,
                                  title: const Text('直接增加宿主账户余额'),
                                  subtitle: const Text('不选转出账户时，将本金计入宿主账户余额'),
                                  value: _updateAssetBalance,
                                  onChanged: !editableFinancials
                                      ? null
                                      : (v) => setState(
                                          () => _updateAssetBalance = v,
                                        ),
                                ),
                                if (_updateAssetBalance)
                                  SwitchListTile(
                                    key: const Key(
                                      'deposit_record_adjust_switch',
                                    ),
                                    contentPadding: EdgeInsets.zero,
                                    title: const Text('生成平账调整记录（推荐）'),
                                    subtitle: const Text('避免账户对账出现无单据差额'),
                                    value: _createBalanceAdjustRecord,
                                    onChanged: !editableFinancials
                                        ? null
                                        : (v) => setState(
                                            () =>
                                                _createBalanceAdjustRecord = v,
                                          ),
                                  ),
                              ],
                              TextField(
                                key: const Key('deposit_remark_input'),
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
                    ),
                  ),
                ),
        ),
      ),
    );
  }
}
