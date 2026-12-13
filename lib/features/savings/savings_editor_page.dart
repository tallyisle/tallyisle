import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../data/savings/savings_service.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/currency_rates.dart' show baseCurrency;
import '../../domain/rules/savings_plan.dart';
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'savings_providers.dart';

/// Create / edit page for a Savings Plan (docs/modules/savings-plan.md R1..R7, `MoneySaveAddEditActivity`).
class SavingsEditorPage extends ConsumerStatefulWidget {
  const SavingsEditorPage({this.planId, super.key});

  final int? planId;

  @override
  ConsumerState<SavingsEditorPage> createState() => _SavingsEditorPageState();
}

class _SavingsEditorPageState extends ConsumerState<SavingsEditorPage> {
  final _nameCtrl = TextEditingController();
  final _remarkCtrl = TextEditingController();
  final _startMoneyCtrl = TextEditingController(text: '10.00');
  final _incMoneyCtrl = TextEditingController(text: '10.00');
  final _customTargetCtrl = TextEditingController();
  final _ids = CommandIds();

  final _nameFieldKey = GlobalKey();
  final _startDateFieldKey = GlobalKey();
  final _endDateFieldKey = GlobalKey();
  final _startMoneyFieldKey = GlobalKey();
  final _incMoneyFieldKey = GlobalKey();
  final _customTargetFieldKey = GlobalKey();

  int _planType = SavingsPlanType.incremental;
  int _cycleType = SavingsCycleType.daily;
  LocalCalendarDate? _startDate;
  LocalCalendarDate? _endDate;
  SavingsAutoSaveMode _autoSaveMode = SavingsAutoSaveMode.off;
  int _fromAssetId = noRef;
  int _toAssetId = noRef;
  int _bookId = noRef;
  String? _lockedCurrency;

  List<Asset> _initialAssets = const [];
  List<AccountBook> _initialBooks = const [];
  List<Currency> _initialCurrencies = const [];

  bool _loading = true;
  bool _busy = false;
  String? _error;
  String? _nameError;
  String? _startDateError;
  String? _endDateError;
  String? _startMoneyError;
  String? _incMoneyError;
  String? _customTargetError;

  bool get _editing => widget.planId != null;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final ledgerQ = await ref.read(queriesProvider.future);
      final assets = await ledgerQ.getAssets();
      final books = await ledgerQ.getBooks();
      final currencies = await ledgerQ.getCurrencies();
      if (!mounted) return;
      _initialAssets = assets;
      _initialBooks = books;
      _initialCurrencies = currencies;

      if (_editing) {
        final q = await ref.read(savingsQueriesProvider.future);
        final plan = await q.getPlan(widget.planId!);
        if (!mounted) return;
        if (plan == null) {
          throw const Failure(FailureCode.conflict, '存钱计划不存在或已删除');
        }
        _nameCtrl.text = plan.name;
        _remarkCtrl.text = plan.remark;
        _planType = plan.planType;
        _cycleType = plan.planType == SavingsPlanType.free
            ? SavingsCycleType.daily
            : plan.cycleType;
        if (plan.startDate >= 0) {
          _startDate = LocalCalendarDate.fromEpochMs(plan.startDate);
        }
        if (plan.endDate >= 0) {
          _endDate = LocalCalendarDate.fromEpochMs(plan.endDate);
        } else {
          _endDate = null;
        }
        if (plan.planType == SavingsPlanType.free) {
          _customTargetCtrl.text = formatMinor(plan.planMoneyMinor);
        } else {
          _startMoneyCtrl.text = formatMinor(plan.startMoneyMinor);
          if (plan.planType == SavingsPlanType.incremental) {
            _incMoneyCtrl.text = formatMinor(plan.incrementalMinor);
          }
        }
        final extra = SavingsPlanExtra.parse(plan.extraInfo);
        _autoSaveMode = SavingsAutoSaveMode.fromFlags(
          autoPlan: plan.autoPlan,
          pauseOnLowBalance: extra.pauseOnLowBalance,
        );
        _fromAssetId = plan.fromAssetId;
        _toAssetId = plan.toAssetId;
        _bookId = plan.bookId;
        _lockedCurrency = extra.currency;
      }
    } catch (e) {
      _error = safeMessage(e);
    }
    if (mounted) setState(() => _loading = false);
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _remarkCtrl.dispose();
    _startMoneyCtrl.dispose();
    _incMoneyCtrl.dispose();
    _customTargetCtrl.dispose();
    super.dispose();
  }

  void _applyTemplate(SavingsPlanTemplate tpl) {
    setState(() {
      _error = null;
      _nameError = null;
      _startDateError = null;
      _endDateError = null;
      _startMoneyError = null;
      _incMoneyError = null;
      _customTargetError = null;
      _nameCtrl.text = tpl.name;
      _planType = tpl.planType;
      _cycleType = tpl.cycleType;
      _startDate = tpl.startDate;
      _endDate = tpl.endDate;
      _startMoneyCtrl.text = formatMinor(tpl.startMoneyMinor);
      _incMoneyCtrl.text = formatMinor(tpl.incrementalMinor);
    });
  }

  BigInt? _tryParsePositiveMinor(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return null;
    try {
      final money = Money.parse(trimmed, rounding: RoundingMode.halfUp);
      if (money.units <= BigInt.zero) return null;
      return money.storageMinor;
    } on Failure {
      return null;
    }
  }

  BigInt _parseRequiredMinor(String text, String fieldLabel) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw Failure(FailureCode.validation, '请输入$fieldLabel');
    }
    final money = Money.parse(trimmed, rounding: RoundingMode.halfUp);
    if (money.units <= BigInt.zero) {
      throw Failure(FailureCode.validation, '$fieldLabel须大于 0');
    }
    return money.storageMinor;
  }

  (int periods, BigInt? targetMinor) _previewScheduleTarget() {
    if (_planType == SavingsPlanType.free) {
      return (0, _tryParsePositiveMinor(_customTargetCtrl.text));
    }
    final start = _startDate;
    final end = _endDate;
    if (start == null || end == null || end < start) return (0, null);
    try {
      final periods = countSchedulePeriods(
        start: start,
        end: end,
        cycleType: _cycleType,
      );
      final startMinor = _tryParsePositiveMinor(_startMoneyCtrl.text);
      if (startMinor == null) return (periods, null);
      final incMinor = _planType == SavingsPlanType.incremental
          ? _tryParsePositiveMinor(_incMoneyCtrl.text)
          : BigInt.zero;
      if (_planType == SavingsPlanType.incremental && incMinor == null) {
        return (periods, null);
      }
      final target = computePlanTargetMinor(
        planType: _planType,
        periodCount: periods,
        startMoneyMinor: startMinor,
        incrementalMinor: incMinor,
      );
      return (periods, target);
    } on Failure {
      return (0, null);
    }
  }

  Future<void> _pickDate({required bool isStart}) async {
    final today = LocalCalendarDate.fromDateTime(DateTime.now());
    final initial = isStart
        ? (_startDate ?? today)
        : (_endDate ?? _startDate ?? today);
    final picked = await showTallyDatePickerSheetOrDialog(
      context: context,
      initialDate: DateTime(initial.year, initial.month, initial.day),
      firstDate: DateTime(2000, 1, 1),
      lastDate: DateTime(2100, 12, 31),
    );
    if (picked == null || !mounted) return;
    setState(() {
      final selected = LocalCalendarDate.fromDateTime(picked);
      _error = null;
      if (isStart) {
        _startDate = selected;
        _startDateError = null;
        if (_endDate != null && _endDate! < selected) {
          _endDate = selected;
          _endDateError = null;
        }
      } else {
        _endDate = selected;
        _endDateError = null;
      }
    });
  }

  String _effectiveCurrency(List<Asset> assets) {
    if (_lockedCurrency != null) return _lockedCurrency!;
    if (_toAssetId != noRef) {
      for (final a in assets) {
        if (a.id == _toAssetId) {
          return normalizeCurrency(a.currency) ?? baseCurrency;
        }
      }
    }
    return baseCurrency;
  }

  Future<void> _submit(
    List<Asset> assets, {
    required int fromAssetId,
    required int toAssetId,
    required int bookId,
  }) async {
    if (_busy) return;

    String? nameErr;
    String? startDateErr;
    String? endDateErr;
    String? startMoneyErr;
    String? incMoneyErr;
    String? customTargetErr;
    String? firstBanner;
    final errorKeys = <GlobalKey>[];

    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      nameErr = '必填项';
      firstBanner ??= '请输入计划名称';
      errorKeys.add(_nameFieldKey);
    }

    final startDate = _startDate;
    if (startDate == null) {
      startDateErr = '必选项';
      firstBanner ??= '请选择开始日期';
    }

    if (_planType == SavingsPlanType.free) {
      try {
        _parseRequiredMinor(_customTargetCtrl.text, '目标金额');
      } on Failure catch (f) {
        customTargetErr = '须大于 0';
        firstBanner ??= f.message;
        errorKeys.add(_customTargetFieldKey);
      }
      if (startDate == null) {
        errorKeys.add(_startDateFieldKey);
      }
      if (_endDate != null && startDate != null && _endDate! < startDate) {
        endDateErr = '不能早于开始日期';
        firstBanner ??= '结束日期不能早于开始日期';
        errorKeys.add(_endDateFieldKey);
      }
    } else {
      if (startDate == null) {
        errorKeys.add(_startDateFieldKey);
      }
      final endDate = _endDate;
      if (endDate == null) {
        endDateErr = '必选项';
        firstBanner ??= '请选择结束日期';
        errorKeys.add(_endDateFieldKey);
      } else if (startDate != null && endDate < startDate) {
        endDateErr = '不能早于开始日期';
        firstBanner ??= '结束日期不能早于开始日期';
        errorKeys.add(_endDateFieldKey);
      }
      try {
        _parseRequiredMinor(
          _startMoneyCtrl.text,
          _planType == SavingsPlanType.incremental ? '起始金额' : '每期金额',
        );
      } on Failure catch (f) {
        startMoneyErr = '须大于 0';
        firstBanner ??= f.message;
        errorKeys.add(_startMoneyFieldKey);
      }
      if (_planType == SavingsPlanType.incremental) {
        try {
          _parseRequiredMinor(_incMoneyCtrl.text, '每期递增金额');
        } on Failure catch (f) {
          incMoneyErr = '须大于 0';
          firstBanner ??= f.message;
          errorKeys.add(_incMoneyFieldKey);
        }
      }
    }

    if (firstBanner != null) {
      setState(() {
        _nameError = nameErr;
        _startDateError = startDateErr;
        _endDateError = endDateErr;
        _startMoneyError = startMoneyErr;
        _incMoneyError = incMoneyErr;
        _customTargetError = customTargetErr;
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
      _startDateError = null;
      _endDateError = null;
      _startMoneyError = null;
      _incMoneyError = null;
      _customTargetError = null;
    });
    try {
      final resolvedStartDate = _startDate!;

      BigInt? startMinor;
      BigInt? incMinor;
      BigInt? customMinor;
      int cycleType;
      int endDateMs;

      if (_planType == SavingsPlanType.free) {
        cycleType = SavingsCycleType.free;
        customMinor = _parseRequiredMinor(_customTargetCtrl.text, '目标金额');
        if (_endDate != null && _endDate! < resolvedStartDate) {
          throw const Failure(FailureCode.validation, '结束日期不能早于开始日期');
        }
        endDateMs = _endDate != null ? _endDate!.startOfDayMs : noRef;
      } else {
        cycleType = _cycleType;
        final endDate = _endDate!;
        endDateMs = endDate.startOfDayMs;
        startMinor = _parseRequiredMinor(
          _startMoneyCtrl.text,
          _planType == SavingsPlanType.incremental ? '起始金额' : '每期金额',
        );
        incMinor = _planType == SavingsPlanType.incremental
            ? _parseRequiredMinor(_incMoneyCtrl.text, '每期递增金额')
            : BigInt.zero;
      }

      final isFree = _planType == SavingsPlanType.free;
      final draft = SavingsPlanDraft(
        name: name,
        remark: _remarkCtrl.text.trim(),
        planType: _planType,
        cycleType: cycleType,
        startDateMs: resolvedStartDate.startOfDayMs,
        endDateMs: endDateMs,
        startMoneyMinor: startMinor,
        incrementalMinor: incMinor,
        customPlanMoneyMinor: customMinor,
        autoPlan: isFree ? false : _autoSaveMode.autoPlan,
        pauseOnLowBalance: isFree ? false : _autoSaveMode.pausesOnLowBalance,
        fromAssetId: fromAssetId,
        toAssetId: toAssetId,
        bookId: bookId,
        currency: _editing ? _lockedCurrency : _effectiveCurrency(assets),
      );

      final service = await ref.read(savingsServiceProvider.future);
      final savedId = await service.savePlan(
        commandId: _ids.forPayload([widget.planId, ...draft.payload]),
        planId: widget.planId,
        draft: draft,
      );

      if (draft.autoPlan) {
        final autoRes = await service.runAutoSave();
        if (autoRes.createdRecordCount > 0) {
          await syncDesktopWidgetsBestEffort(ref);
        }
      }

      if (!mounted) return;
      Navigator.of(context).pop(savedId);
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static List<Asset> _pickerAssets(List<Asset> assets) => [
    for (final a in assets)
      a.status == AssetStatus.active ? a : a.copyWith(name: '${a.name} (已停用)'),
  ];

  @override
  Widget build(BuildContext context) {
    final assetsAsync = ref.watch(assetsProvider);
    final booksAsync = ref.watch(booksProvider);
    final currenciesAsync = ref.watch(currenciesProvider);

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    if (_loading) {
      if (!isDesktop && !isPopupModal) {
        return PopScope(
          canPop: !_busy,
          child: const Scaffold(body: Loading()),
        );
      }
      return PopScope(
        canPop: !_busy,
        child: DesktopModalEscapeScope(
          enabled: isPopupModal,
          child: Scaffold(
            appBar: AppBar(
              automaticallyImplyLeading: !isPopupModal,
              scrolledUnderElevation: 0,
              title: Text(_editing ? '编辑存钱计划' : '新建存钱计划'),
              actions: buildModalAppBarActions(context, isModal: isPopupModal),
            ),
            body: const Loading(),
          ),
        ),
      );
    }

    final allAssets = assetsAsync.value ?? _initialAssets;
    final books = booksAsync.value ?? _initialBooks;
    final currencies = currenciesAsync.value ?? _initialCurrencies;

    final activeFromAssets = [
      for (final a in allAssets)
        if ((a.status == AssetStatus.active && a.type != AssetType.debt) ||
            a.id == _fromAssetId)
          a,
    ];
    final activeToAssets = [
      for (final a in allAssets)
        if (((a.status == AssetStatus.active && a.type != AssetType.debt) ||
                a.id == _toAssetId) &&
            (_lockedCurrency == null ||
                a.id == _toAssetId ||
                (normalizeCurrency(a.currency) ?? baseCurrency) ==
                    _lockedCurrency))
          a,
    ];

    final effectiveFromValue =
        (_fromAssetId == noRef ||
            activeFromAssets.any((a) => a.id == _fromAssetId))
        ? _fromAssetId
        : noRef;
    final effectiveToValue =
        (_toAssetId == noRef || activeToAssets.any((a) => a.id == _toAssetId))
        ? _toAssetId
        : noRef;
    final effectiveBookValue =
        (_bookId == noRef || books.any((b) => b.id == _bookId))
        ? _bookId
        : noRef;

    final currCode = _effectiveCurrency(allAssets);
    final currSymbol = resolveCurrencySymbol(currCode, currencies);
    final (periods, previewTarget) = _previewScheduleTarget();
    final today = LocalCalendarDate.fromDateTime(DateTime.now());

    final formList = ListView(
      padding: isDesktop
          ? const EdgeInsets.fromLTRB(20, 12, 20, 16)
          : const EdgeInsets.all(16),
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!_editing) ...[
              TallyFormCard(
                title: '经典模板',
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ActionChip(
                        key: const Key('template_365_days'),
                        avatar: const Icon(Icons.bolt, size: 16),
                        label: const Text('365天存钱（66795.00）'),
                        onPressed: _busy
                            ? null
                            : () => _applyTemplate(
                                SavingsPlanTemplate.days365(today),
                              ),
                      ),
                      ActionChip(
                        key: const Key('template_52_weeks'),
                        avatar: const Icon(Icons.calendar_view_week, size: 16),
                        label: const Text('52周存钱（13780.00）'),
                        onPressed: _busy
                            ? null
                            : () => _applyTemplate(
                                SavingsPlanTemplate.weeks52(today),
                              ),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 12),
            ],
            TallyFormCard(
              title: '计划方案',
              spacing: 12,
              children: [
                Wrap(
                  spacing: 8,
                  children: [
                    for (final mode in const [
                      SavingsPlanType.incremental,
                      SavingsPlanType.fixed,
                      SavingsPlanType.free,
                    ])
                      ChoiceChip(
                        key: Key('plan_type_$mode'),
                        label: Text(SavingsPlanType.labelOf(mode)),
                        selected: _planType == mode,
                        onSelected: _busy
                            ? null
                            : (_) => setState(() {
                                _planType = mode;
                                _error = null;
                                _startDateError = null;
                                _endDateError = null;
                                _startMoneyError = null;
                                _incMoneyError = null;
                                _customTargetError = null;
                                if (mode == SavingsPlanType.free) {
                                  _autoSaveMode = SavingsAutoSaveMode.off;
                                }
                              }),
                      ),
                  ],
                ),
                KeyedSubtree(
                  key: _nameFieldKey,
                  child: TextField(
                    key: const Key('savings_name_input'),
                    controller: _nameCtrl,
                    enabled: !_busy,
                    onChanged: (_) {
                      if (_nameError != null || _error != null) {
                        setState(() {
                          _nameError = null;
                          _error = null;
                        });
                      }
                    },
                    decoration: InputDecoration(
                      labelText: '计划名称',
                      hintText: '例如：旅行基金、365天存钱',
                      errorText: _nameError,
                    ),
                  ),
                ),
                if (_planType != SavingsPlanType.free) ...[
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '存钱周期',
                        style: Theme.of(context).textTheme.labelLarge,
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        children: [
                          for (final cycle in SavingsCycleType.scheduledValues)
                            ChoiceChip(
                              key: Key('cycle_type_$cycle'),
                              label: Text(SavingsCycleType.labelOf(cycle)),
                              selected: _cycleType == cycle,
                              onSelected: _busy
                                  ? null
                                  : (_) => setState(() => _cycleType = cycle),
                            ),
                        ],
                      ),
                    ],
                  ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: KeyedSubtree(
                          key: _startDateFieldKey,
                          child: TallyDateFormField(
                            key: const Key('pick_start_date_button'),
                            label: '开始日期',
                            valueText: _startDate?.dateKey,
                            placeholder: '请选择',
                            errorText: _startDateError,
                            enabled: !_busy,
                            onTap: () => _pickDate(isStart: true),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: KeyedSubtree(
                          key: _endDateFieldKey,
                          child: TallyDateFormField(
                            key: const Key('pick_end_date_button'),
                            label: '结束日期',
                            valueText: _endDate?.dateKey,
                            placeholder: '请选择',
                            errorText: _endDateError,
                            enabled: !_busy,
                            onTap: () => _pickDate(isStart: false),
                          ),
                        ),
                      ),
                    ],
                  ),
                  KeyedSubtree(
                    key: _startMoneyFieldKey,
                    child: TextField(
                      key: const Key('savings_start_money_input'),
                      controller: _startMoneyCtrl,
                      enabled: !_busy,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      onChanged: (_) => setState(() {
                        _startMoneyError = null;
                        _error = null;
                      }),
                      decoration: InputDecoration(
                        labelText: _planType == SavingsPlanType.incremental
                            ? '首期存入金额'
                            : '每期定额金额',
                        prefixText: '$currSymbol ',
                        errorText: _startMoneyError,
                      ),
                    ),
                  ),
                  if (_planType == SavingsPlanType.incremental)
                    KeyedSubtree(
                      key: _incMoneyFieldKey,
                      child: TextField(
                        key: const Key('savings_incremental_input'),
                        controller: _incMoneyCtrl,
                        enabled: !_busy,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        onChanged: (_) => setState(() {
                          _incMoneyError = null;
                          _error = null;
                        }),
                        decoration: InputDecoration(
                          labelText: '每期递增金额',
                          prefixText: '$currSymbol ',
                          errorText: _incMoneyError,
                        ),
                      ),
                    ),
                  Material(
                    key: const Key('savings_target_preview'),
                    color: tallyNestedSurfaceColor(
                      Theme.of(context).colorScheme,
                    ),
                    borderRadius: BorderRadius.circular(kTallyNestedRadius),
                    clipBehavior: Clip.antiAlias,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      child: (_startDate == null || _endDate == null)
                          ? Text(
                              '选择起止日期后自动计算',
                              key: const Key('savings_preview_target_text'),
                              style: Theme.of(context).textTheme.bodyMedium
                                  ?.copyWith(
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.onSurfaceVariant,
                                  ),
                            )
                          : Row(
                              children: [
                                Text('预计共 $periods 期'),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Align(
                                    alignment: Alignment.centerRight,
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        previewTarget == null
                                            ? '--'
                                            : '目标总额 $currSymbol${formatMinor(previewTarget)}',
                                        key: const Key(
                                          'savings_preview_target_text',
                                        ),
                                        maxLines: 1,
                                        softWrap: false,
                                        style: Theme.of(context)
                                            .textTheme
                                            .titleMedium
                                            ?.copyWith(
                                              fontWeight: FontWeight.bold,
                                            ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                    ),
                  ),
                ] else ...[
                  KeyedSubtree(
                    key: _customTargetFieldKey,
                    child: TextField(
                      key: const Key('savings_custom_target_input'),
                      controller: _customTargetCtrl,
                      enabled: !_busy,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      onChanged: (_) => setState(() {
                        _customTargetError = null;
                        _error = null;
                      }),
                      decoration: InputDecoration(
                        labelText: '目标总金额',
                        prefixText: '$currSymbol ',
                        errorText: _customTargetError,
                      ),
                    ),
                  ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: KeyedSubtree(
                          key: _startDateFieldKey,
                          child: TallyDateFormField(
                            key: const Key('pick_start_date_button'),
                            label: '开始日期',
                            valueText: _startDate?.dateKey,
                            placeholder: '请选择',
                            errorText: _startDateError,
                            enabled: !_busy,
                            onTap: () => _pickDate(isStart: true),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: KeyedSubtree(
                          key: _endDateFieldKey,
                          child: TallyDateFormField(
                            key: const Key('pick_end_date_button'),
                            label: '截止日期（可选）',
                            valueText: _endDate?.dateKey,
                            placeholder: '未设置',
                            errorText: _endDateError,
                            enabled: !_busy,
                            onTap: () => _pickDate(isStart: false),
                            clearButtonKey: const Key('clear_savings_end_date'),
                            clearTooltip: '清除截止日期',
                            onClear: _endDate == null
                                ? null
                                : () => setState(() {
                                    _endDate = null;
                                    _endDateError = null;
                                    _error = null;
                                  }),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
            const SizedBox(height: 12),
            TallyFormCard(
              title: '账户与备注',
              spacing: 12,
              children: [
                TallyAccountSelectField(
                  key: const Key('savings_from_asset_dropdown'),
                  label: '转出扣款账户（可选）',
                  assets: _pickerAssets(activeFromAssets),
                  value: effectiveFromValue == noRef
                      ? null
                      : effectiveFromValue,
                  allowNone: true,
                  noneLabel: '不绑定转出账户',
                  enabled: !_busy,
                  onChanged: (v) => setState(() => _fromAssetId = v ?? noRef),
                ),
                TallyAccountSelectField(
                  key: const Key('savings_to_asset_dropdown'),
                  label: '转入存钱账户（可选）',
                  helperText: _editing ? '编辑计划时币种已锁定为 $currCode' : null,
                  assets: _pickerAssets(activeToAssets),
                  value: effectiveToValue == noRef ? null : effectiveToValue,
                  allowNone: true,
                  noneLabel: '不绑定转入账户',
                  enabled: !_busy,
                  onChanged: (v) => setState(() => _toAssetId = v ?? noRef),
                ),
                if (books.isNotEmpty)
                  TallySelectField<int>(
                    key: const Key('savings_book_dropdown'),
                    label: '转账入账账本',
                    value: effectiveBookValue,
                    enabled: !_busy,
                    options: [
                      const TallySelectOption(value: noRef, label: '跟随当前账本'),
                      for (final b in books)
                        TallySelectOption(value: b.id, label: b.name),
                    ],
                    onChanged: (v) => setState(() => _bookId = v),
                  ),
                if (_planType != SavingsPlanType.free)
                  TallySelectField<SavingsAutoSaveMode>(
                    key: const Key('savings_auto_plan_selector'),
                    label: '自动存钱',
                    value: _autoSaveMode,
                    enabled: !_busy,
                    options: [
                      TallySelectOption(
                        value: SavingsAutoSaveMode.off,
                        label: SavingsAutoSaveMode.off.label,
                        subtitle: SavingsAutoSaveMode.off.subtitle,
                        optionKey: const Key('savings_auto_mode_off'),
                      ),
                      TallySelectOption(
                        value: SavingsAutoSaveMode.always,
                        label: SavingsAutoSaveMode.always.label,
                        subtitle: SavingsAutoSaveMode.always.subtitle,
                        optionKey: const Key('savings_auto_mode_always'),
                      ),
                      TallySelectOption(
                        value: SavingsAutoSaveMode.pauseOnLowBalance,
                        label: SavingsAutoSaveMode.pauseOnLowBalance.label,
                        subtitle:
                            SavingsAutoSaveMode.pauseOnLowBalance.subtitle,
                        optionKey: const Key('savings_auto_mode_pause_low_bal'),
                      ),
                    ],
                    onChanged: (v) => setState(() => _autoSaveMode = v),
                  ),
                TextField(
                  key: const Key('savings_remark_input'),
                  controller: _remarkCtrl,
                  enabled: !_busy,
                  maxLines: 2,
                  decoration: const InputDecoration(labelText: '备注（可选）'),
                ),
              ],
            ),
          ],
        ),
      ],
    );

    void onSave() => _submit(
      allAssets,
      fromAssetId: effectiveFromValue,
      toAssetId: effectiveToValue,
      bookId: effectiveBookValue,
    );

    return PopScope(
      canPop: !_busy,
      child: DesktopModalEscapeScope(
        enabled: isPopupModal,
        child: Scaffold(
          key: const Key('savings_editor_page'),
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: Text(_editing ? '编辑存钱计划' : '新建存钱计划'),
            actions: buildModalAppBarActions(context, isModal: isPopupModal),
          ),
          bottomNavigationBar: TallyEditorBottomBar(
            isDesktop: isDesktop,
            onSave: onSave,
            busy: _busy,
            saveButtonKey: const Key('save_savings_plan_button'),
            errorText: _error,
            errorKey: const Key('savings_editor_error'),
          ),
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: formList,
            ),
          ),
        ),
      ),
    );
  }
}
