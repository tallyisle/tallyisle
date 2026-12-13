import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../data/db/database.dart';
import '../../data/installment/installment_service.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/currency_rates.dart' show baseCurrency;
import '../../domain/rules/installment_rules.dart';
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../records/record_editor_page.dart'
    show amountInputFormatters, parseAmount;
import '../records/record_labels.dart' show assetName, categoryName;
import 'installment_providers.dart';

/// Create / edit page for an installment plan (docs/modules/installment.md R1..R6).
class InstallmentEditorPage extends ConsumerStatefulWidget {
  const InstallmentEditorPage({super.key, this.installmentId});

  final int? installmentId;

  @override
  ConsumerState<InstallmentEditorPage> createState() =>
      _InstallmentEditorPageState();
}

class _InstallmentEditorPageState extends ConsumerState<InstallmentEditorPage> {
  final _nameCtrl = TextEditingController();
  final _principalCtrl = TextEditingController();
  final _periodsCtrl = TextEditingController(text: '6');
  final _chargeCtrl = TextEditingController();
  final _ids = CommandIds();

  final _nameFieldKey = GlobalKey();
  final _principalFieldKey = GlobalKey();
  final _periodsFieldKey = GlobalKey();
  final _chargeFieldKey = GlobalKey();
  final _assetFieldKey = GlobalKey();
  final _startDateFieldKey = GlobalKey();

  int _bookId = 1;
  bool _bookInitialized = false;
  int _catId = noRef;
  int _assetId = noRef;

  int _chargeWay = InstallmentChargeWay.perPeriod;
  int _calWay = InstallmentCalWay.halfUp2;
  int _remainderIn = InstallmentRemainderIn.firstPeriod;
  DateTime? _startDate;
  bool _catchUpDueNow = false;

  bool _principalCounted = true;
  bool _interestCounted = false;
  bool _excludeBudget = false;
  bool _excludeExIn = false;
  Set<String> _selectedTagIds = <String>{};

  List<AccountBook> _initialBooks = const [];
  List<Asset> _initialAssets = const [];
  List<RecordCategory> _initialCategories = const [];
  int? _initialCategoriesBookId;
  List<Tag> _initialTags = const [];

  Installment? _editingRow;
  bool _loadingEdit = false;
  bool _busy = false;
  String? _error;
  String? _nameError;
  String? _principalError;
  String? _periodsError;
  String? _chargeError;
  String? _assetError;
  String? _startDateError;

  bool get _isEditing => widget.installmentId != null;

  static DateTime _todayLocal() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }

  @override
  void initState() {
    super.initState();
    _loadingEdit = true;
    if (_isEditing) {
      _loadExisting();
    } else {
      _loadCreateDefaults();
    }
  }

  Future<void> _loadCreateDefaults() async {
    try {
      final ledgerQ = await ref.read(queriesProvider.future);
      final catalogQ = await ref.read(catalogQueriesProvider.future);
      final bookId = await ledgerQ.getCurrentBookId();
      final books = await ledgerQ.getBooks();
      final allAssets = await ledgerQ.getAssets();
      final categories = await ledgerQ.getCategories(bookId);
      final allTags = await catalogQ.getTags();
      if (!mounted) return;
      setState(() {
        _initialBooks = books;
        _initialAssets = allAssets;
        _initialCategories = categories;
        _initialCategoriesBookId = bookId;
        _initialTags = allTags;
        _bookId = bookId;
        _bookInitialized = true;
        _loadingEdit = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = safeMessage(e);
        _loadingEdit = false;
      });
    }
  }

  Future<void> _loadExisting() async {
    try {
      final q = await ref.read(installmentQueriesProvider.future);
      final row = await q.getInstallment(widget.installmentId!);
      if (!mounted) return;
      if (row == null) {
        setState(() {
          _error = '分期计划不存在或已删除';
          _loadingEdit = false;
        });
        return;
      }
      final ledgerQ = await ref.read(queriesProvider.future);
      final catalogQ = await ref.read(catalogQueriesProvider.future);
      final books = await ledgerQ.getBooks();
      final allAssets = await ledgerQ.getAssets();
      final categories = await ledgerQ.getCategories(row.bookId);
      final allTags = await catalogQ.getTags();
      if (!mounted) return;
      final extra = InstallmentExtra.parse(row.exi);
      setState(() {
        _initialBooks = books;
        _initialAssets = allAssets;
        _initialCategories = categories;
        _initialCategoriesBookId = row.bookId;
        _initialTags = allTags;
        _editingRow = row;
        _nameCtrl.text = row.name;
        _bookId = row.bookId;
        _bookInitialized = true;
        _catId = row.catId;
        _assetId = row.assetId;
        _principalCounted = extra.principalCounted;
        _interestCounted = extra.interestCounted;
        _excludeBudget = row.excludeBudget;
        _excludeExIn = row.excludeExIn;
        _selectedTagIds = parseInstallmentTags(row.tags).toSet();
        _loadingEdit = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = safeMessage(e);
        _loadingEdit = false;
      });
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _principalCtrl.dispose();
    _periodsCtrl.dispose();
    _chargeCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickStartDate() async {
    final picked = await showTallyDatePickerSheetOrDialog(
      context: context,
      initialDate: _startDate ?? _todayLocal(),
      firstDate: DateTime(2000),
      lastDate: DateTime(2100, 12, 31),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _startDate = DateTime(picked.year, picked.month, picked.day);
      _startDateError = null;
      _error = null;
    });
  }

  Future<void> _submit() async {
    if (_busy) return;
    String? nameErr;
    String? principalErr;
    String? periodsErr;
    String? chargeErr;
    String? assetErr;
    String? startDateErr;
    String? firstBanner;
    final errorKeys = <GlobalKey>[];

    final trimmedName = _nameCtrl.text.trim();
    if (trimmedName.isEmpty || trimmedName.length > 50) {
      nameErr = '须为 1–50 字';
      firstBanner ??= '分期名称须为 1–50 字';
      errorKeys.add(_nameFieldKey);
    }

    if (!_isEditing) {
      try {
        final parsedPrincipal = parseAmount(_principalCtrl.text);
        if (parsedPrincipal.storageMinor <= BigInt.zero) {
          principalErr = '须大于 0';
          firstBanner ??= '分期总本金须大于 0';
          errorKeys.add(_principalFieldKey);
        }
      } on Failure catch (f) {
        principalErr = f.message;
        firstBanner ??= f.message;
        errorKeys.add(_principalFieldKey);
      }

      final parsedPeriods = int.tryParse(_periodsCtrl.text.trim()) ?? 0;
      if (parsedPeriods < 1 || parsedPeriods > 360) {
        periodsErr = '须为 1–360 期';
        firstBanner ??= '分期期数须在 1–360 期之间';
        errorKeys.add(_periodsFieldKey);
      }

      try {
        final parsedCharge = parseAmount(_chargeCtrl.text);
        if (parsedCharge.storageMinor < BigInt.zero) {
          chargeErr = '不能为负数';
          firstBanner ??= '分期手续费不能为负数';
          errorKeys.add(_chargeFieldKey);
        }
      } on Failure catch (f) {
        chargeErr = f.message;
        firstBanner ??= f.message;
        errorKeys.add(_chargeFieldKey);
      }

      if (_assetId == noRef) {
        assetErr = '请先选择扣款账户';
        firstBanner ??= '请选择扣款账户';
        errorKeys.add(_assetFieldKey);
      }

      if (_startDate == null) {
        startDateErr = '请先选择首期入账日期';
        firstBanner ??= '请选择首期入账日期';
        errorKeys.add(_startDateFieldKey);
      }
    }

    if (firstBanner != null) {
      setState(() {
        _nameError = nameErr;
        _principalError = principalErr;
        _periodsError = periodsErr;
        _chargeError = chargeErr;
        _assetError = assetErr;
        _startDateError = startDateErr;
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
      _periodsError = null;
      _chargeError = null;
      _assetError = null;
      _startDateError = null;
    });
    try {
      final service = await ref.read(installmentServiceProvider.future);
      if (_isEditing) {
        final payload = [
          'update',
          widget.installmentId,
          _nameCtrl.text.trim(),
          _catId,
          _bookId,
          _excludeBudget,
          _excludeExIn,
          _selectedTagIds.toList()..sort(),
          _principalCounted,
          _interestCounted,
        ];
        await service.updateInstallment(
          commandId: _ids.forPayload(payload),
          installmentId: widget.installmentId!,
          name: _nameCtrl.text,
          catId: _catId,
          bookId: _bookId,
          excludeBudget: _excludeBudget,
          excludeExIn: _excludeExIn,
          tagIds: _selectedTagIds.toList()..sort(),
          principalCounted: _principalCounted,
          interestCounted: _interestCounted,
        );
        await syncDesktopWidgetsBestEffort(ref);
        if (mounted) Navigator.of(context).pop(widget.installmentId);
      } else {
        if (_assetId == noRef) {
          throw const Failure(FailureCode.validation, '请选择扣款账户');
        }
        final startDate = _startDate;
        if (startDate == null) {
          throw const Failure(FailureCode.validation, '请选择首期入账日期');
        }
        final principal = parseAmount(_principalCtrl.text);
        final charge = parseAmount(_chargeCtrl.text);
        final periods = int.tryParse(_periodsCtrl.text.trim()) ?? 0;
        final draft = InstallmentDraft(
          name: _nameCtrl.text,
          catId: _catId,
          principal: principal,
          periods: periods,
          charge: charge,
          chargeWay: _chargeWay,
          calWay: _calWay,
          remainderIn: _remainderIn,
          startDateMs: startDate.millisecondsSinceEpoch,
          assetId: _assetId,
          bookId: _bookId,
          excludeBudget: _excludeBudget,
          excludeExIn: _excludeExIn,
          tagIds: _selectedTagIds.toList()..sort(),
          principalCounted: _principalCounted,
          interestCounted: _interestCounted,
          catchUpDueNow: _catchUpDueNow,
        );
        final id = await service.createInstallment(
          commandId: _ids.forPayload(draft.payload),
          draft: draft,
        );
        await syncDesktopWidgetsBestEffort(ref);
        if (mounted) Navigator.of(context).pop(id);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = safeMessage(e));
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  List<InstallmentPeriodItem>? _tryBuildPreview() {
    final startDate = _startDate;
    if (_isEditing || startDate == null) return null;
    try {
      final principal = parseAmount(_principalCtrl.text);
      if (principal.storageMinor <= BigInt.zero) return null;
      final charge = parseAmount(_chargeCtrl.text);
      if (charge.storageMinor < BigInt.zero) return null;
      final periods = int.tryParse(_periodsCtrl.text.trim()) ?? 0;
      if (periods < 1 || periods > 360) return null;
      return buildInstallmentSchedule(
        installmentId: 0,
        principalMinor: principal.storageMinor,
        periods: periods,
        chargeMinor: charge.storageMinor,
        chargeWay: _chargeWay,
        calWay: _calWay,
        remainderIn: _remainderIn,
        startDateMs: startDate.millisecondsSinceEpoch,
      );
    } on Object {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final currentBookAsync = ref.watch(currentBookIdProvider);
    if (!_bookInitialized && currentBookAsync.hasValue) {
      _bookId = currentBookAsync.value!;
      _bookInitialized = true;
    }

    final books = ref.watch(booksProvider).value ?? _initialBooks;
    final allAssets = ref.watch(assetsProvider).value ?? _initialAssets;
    final usableAssets = [
      for (final a in allAssets)
        if (a.status == AssetStatus.active && a.type != AssetType.debt) a,
    ];

    final allCategories =
        ref.watch(categoriesProvider(_bookId)).value ??
        (_bookId == _initialCategoriesBookId
            ? _initialCategories
            : const <RecordCategory>[]);
    final expenseCategories = [
      for (final c in allCategories)
        if (c.type == RecordType.expense && (!c.isHide || c.id == _catId)) c,
    ];
    final validCatIds = <int>{noRef, for (final c in expenseCategories) c.id};
    final effectiveCatId = validCatIds.contains(_catId) ? _catId : noRef;
    final selectedCatId = effectiveCatId == noRef ? null : effectiveCatId;
    final baseCategoryOptions = buildNullableCategorySelectOptions(
      expenseCategories,
      noneLabel: '不选分类（账单分期）',
    );
    final hasSelectedCat =
        selectedCatId == null ||
        baseCategoryOptions.any((o) => o.value == selectedCatId);
    final fallbackCat = !hasSelectedCat
        ? allCategories.where((c) => c.id == selectedCatId).firstOrNull
        : null;
    final fallbackParent = (fallbackCat != null && fallbackCat.parentCatId > 0)
        ? allCategories
              .where((c) => c.id == fallbackCat.parentCatId)
              .firstOrNull
        : null;
    final categoryOptions = <TallySelectOption<int?>>[
      ...baseCategoryOptions,
      if (fallbackCat != null)
        TallySelectOption<int?>(
          value: fallbackCat.id,
          label: categoryName(allCategories, fallbackCat.id),
          leading: CategoryIconAvatar(
            iconKey: fallbackCat.icon,
            parentIconKey: fallbackParent?.icon,
            colorHex:
                (fallbackCat.colorFill != null &&
                    fallbackCat.colorFill!.trim().isNotEmpty)
                ? fallbackCat.colorFill
                : fallbackParent?.colorFill,
            name: fallbackCat.name,
            type: fallbackCat.type,
            size: 28,
            selected: false,
          ),
        ),
    ];

    final selectedAsset = allAssets.where((a) => a.id == _assetId).firstOrNull;
    final selectedCurrCode =
        normalizeCurrency(selectedAsset?.currency) ?? baseCurrency;
    final currInputPrefix = selectedCurrCode == baseCurrency
        ? '¥ '
        : '$selectedCurrCode ';
    final currCompactPrefix = selectedCurrCode == baseCurrency
        ? '¥'
        : '$selectedCurrCode ';
    final isCreditAsset = selectedAsset?.type == AssetType.credit;

    final tags = (ref.watch(tagsProvider).value ?? _initialTags)
        .where(
          (t) =>
              (!t.hidden || _selectedTagIds.contains(t.tagId)) && t.parent != 1,
        )
        .toList();

    final preview = _tryBuildPreview();
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    return PopScope(
      canPop: !_busy,
      child: DesktopModalEscapeScope(
        enabled: isPopupModal,
        child: Scaffold(
          key: const Key('installment_editor_page'),
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: Text(_isEditing ? '编辑分期信息' : '新建分期'),
            actions: buildModalAppBarActions(context, isModal: isPopupModal),
          ),
          bottomNavigationBar: TallyEditorBottomBar(
            isDesktop: isDesktop,
            onSave: _submit,
            busy: _busy,
            enabled: !_loadingEdit && (!_isEditing || _editingRow != null),
            saveButtonKey: const Key('save_installment_button'),
            errorText: _error,
            errorKey: const Key('installment_editor_error'),
          ),
          body: _loadingEdit
              ? const Loading()
              : Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 640),
                    child: ListView(
                      padding: isDesktop
                          ? const EdgeInsets.fromLTRB(16, 12, 16, 16)
                          : const EdgeInsets.all(16),
                      children: [
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            TallyFormCard(
                              title: '基本信息',
                              spacing: 12,
                              children: [
                                KeyedSubtree(
                                  key: _nameFieldKey,
                                  child: TextField(
                                    key: const Key('installment_name_input'),
                                    controller: _nameCtrl,
                                    enabled: !_busy,
                                    maxLength: 50,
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
                                      labelText: '分期名称',
                                      hintText: '例如：笔记本电脑、账单分期',
                                      errorText: _nameError,
                                    ),
                                  ),
                                ),
                                if (!_isEditing) ...[
                                  Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Expanded(
                                        flex: 3,
                                        child: KeyedSubtree(
                                          key: _principalFieldKey,
                                          child: TextField(
                                            key: const Key(
                                              'installment_principal_input',
                                            ),
                                            controller: _principalCtrl,
                                            enabled: !_busy,
                                            keyboardType:
                                                const TextInputType.numberWithOptions(
                                                  decimal: true,
                                                ),
                                            inputFormatters:
                                                amountInputFormatters,
                                            onChanged: (_) => setState(() {
                                              _principalError = null;
                                              _error = null;
                                            }),
                                            decoration: InputDecoration(
                                              labelText: '分期总本金',
                                              prefixText: currInputPrefix,
                                              errorText: _principalError,
                                            ),
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        flex: 2,
                                        child: KeyedSubtree(
                                          key: _periodsFieldKey,
                                          child: TextField(
                                            key: const Key(
                                              'installment_periods_input',
                                            ),
                                            controller: _periodsCtrl,
                                            enabled: !_busy,
                                            keyboardType: TextInputType.number,
                                            inputFormatters: [
                                              FilteringTextInputFormatter
                                                  .digitsOnly,
                                            ],
                                            onChanged: (_) => setState(() {
                                              _periodsError = null;
                                              _error = null;
                                            }),
                                            decoration: InputDecoration(
                                              labelText: '分期期数',
                                              suffixText: '期',
                                              errorText: _periodsError,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  KeyedSubtree(
                                    key: _chargeFieldKey,
                                    child: TextField(
                                      key: const Key(
                                        'installment_charge_input',
                                      ),
                                      controller: _chargeCtrl,
                                      enabled: !_busy,
                                      keyboardType:
                                          const TextInputType.numberWithOptions(
                                            decimal: true,
                                          ),
                                      inputFormatters: amountInputFormatters,
                                      onChanged: (_) => setState(() {
                                        _chargeError = null;
                                        _error = null;
                                      }),
                                      decoration: InputDecoration(
                                        labelText: '总手续费（选填）',
                                        hintText: '0.00',
                                        prefixText: currInputPrefix,
                                        errorText: _chargeError,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 12),
                            if (_isEditing && _editingRow != null) ...[
                              _ReadonlyScheduleSummaryCard(
                                installment: _editingRow!,
                                assets: allAssets,
                              ),
                              const SizedBox(height: 12),
                            ] else if (!_isEditing) ...[
                              TallyFormCard(
                                title: '分期规则与扣款',
                                spacing: 12,
                                children: [
                                  TallySelectField<int>(
                                    key: const Key(
                                      'installment_charge_way_dropdown',
                                    ),
                                    label: '手续费收取方式',
                                    value: _chargeWay,
                                    enabled: !_busy,
                                    options: [
                                      for (final way in [
                                        InstallmentChargeWay.firstPeriod,
                                        InstallmentChargeWay.perPeriod,
                                        InstallmentChargeWay.lastPeriod,
                                      ])
                                        TallySelectOption(
                                          value: way,
                                          label: InstallmentChargeWay.labelOf(
                                            way,
                                          ),
                                        ),
                                    ],
                                    onChanged: (v) =>
                                        setState(() => _chargeWay = v),
                                  ),
                                  TallySelectField<int>(
                                    key: const Key(
                                      'installment_cal_way_dropdown',
                                    ),
                                    label: '每期金额取舍方式',
                                    value: _calWay,
                                    enabled: !_busy,
                                    options: [
                                      for (final way in [
                                        InstallmentCalWay.halfUp2,
                                        InstallmentCalWay.floor2,
                                        InstallmentCalWay.halfUp0,
                                        InstallmentCalWay.floor0,
                                      ])
                                        TallySelectOption(
                                          value: way,
                                          label: InstallmentCalWay.labelOf(way),
                                        ),
                                    ],
                                    onChanged: (v) =>
                                        setState(() => _calWay = v),
                                  ),
                                  TallySelectField<int>(
                                    key: const Key(
                                      'installment_remainder_dropdown',
                                    ),
                                    label: '除不尽余数归属',
                                    value: _remainderIn,
                                    enabled: !_busy,
                                    options: [
                                      for (final rem in [
                                        InstallmentRemainderIn.firstPeriod,
                                        InstallmentRemainderIn.lastPeriod,
                                      ])
                                        TallySelectOption(
                                          value: rem,
                                          label: InstallmentRemainderIn.labelOf(
                                            rem,
                                          ),
                                        ),
                                    ],
                                    onChanged: (v) =>
                                        setState(() => _remainderIn = v),
                                  ),
                                  KeyedSubtree(
                                    key: _assetFieldKey,
                                    child: TallyAccountSelectField(
                                      key: const Key(
                                        'installment_asset_dropdown',
                                      ),
                                      label: '扣款账户',
                                      errorText: _assetError,
                                      assets: usableAssets,
                                      value:
                                          usableAssets.any(
                                            (a) => a.id == _assetId,
                                          )
                                          ? _assetId
                                          : null,
                                      allowNone: false,
                                      noneLabel: usableAssets.isEmpty
                                          ? '暂无可用扣款账户'
                                          : '请选择扣款账户',
                                      enabled:
                                          !_busy && usableAssets.isNotEmpty,
                                      onChanged: (v) {
                                        if (v != null) {
                                          setState(() {
                                            _assetId = v;
                                            _assetError = null;
                                            _error = null;
                                          });
                                        }
                                      },
                                    ),
                                  ),
                                  KeyedSubtree(
                                    key: _startDateFieldKey,
                                    child: TallyDateFormField(
                                      key: const Key(
                                        'installment_start_date_tile',
                                      ),
                                      label: '首期入账日期',
                                      valueText: _startDate == null
                                          ? null
                                          : formatDate(_startDate!),
                                      placeholder: '请选择首期入账日期',
                                      errorText: _startDateError,
                                      enabled: !_busy,
                                      onTap: _pickStartDate,
                                    ),
                                  ),
                                  if (_startDate != null &&
                                      !_startDate!.isAfter(_todayLocal()))
                                    SwitchListTile(
                                      key: const Key(
                                        'installment_catchup_now_switch',
                                      ),
                                      contentPadding: EdgeInsets.zero,
                                      title: const Text('已到期期次立即自动入账'),
                                      subtitle: const Text(
                                        '开启后保存时自动补记首期及之前已到期账单',
                                      ),
                                      value: _catchUpDueNow,
                                      onChanged: _busy
                                          ? null
                                          : (v) => setState(
                                              () => _catchUpDueNow = v,
                                            ),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 12),
                            ],
                            TallyFormCard(
                              title: '账本与分类',
                              spacing: 12,
                              children: [
                                if (books.length > 1)
                                  TallySelectField<int>(
                                    key: const Key('installment_book_dropdown'),
                                    label: '所属账本',
                                    value: books.any((b) => b.id == _bookId)
                                        ? _bookId
                                        : books.first.id,
                                    enabled: !_busy,
                                    options: [
                                      for (final b in books)
                                        TallySelectOption(
                                          value: b.id,
                                          label: b.name,
                                        ),
                                    ],
                                    onChanged: (v) {
                                      if (v != _bookId) {
                                        setState(() {
                                          _bookId = v;
                                          _catId = noRef;
                                        });
                                      }
                                    },
                                  ),
                                TallySelectField<int?>(
                                  key: const Key(
                                    'installment_category_dropdown',
                                  ),
                                  label: '支出分类',
                                  value: selectedCatId,
                                  enabled: !_busy,
                                  searchable: true,
                                  options: categoryOptions,
                                  onChanged: (v) =>
                                      setState(() => _catId = v ?? noRef),
                                ),
                              ],
                            ),
                            if (isCreditAsset) ...[
                              const SizedBox(height: 12),
                              TallyFormCard(
                                key: const Key(
                                  'installment_credit_options_card',
                                ),
                                title: '信用额度占用',
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  16,
                                  16,
                                  8,
                                ),
                                children: [
                                  SwitchListTile(
                                    key: const Key('installment_cb_switch'),
                                    contentPadding: EdgeInsets.zero,
                                    title: const Text('未入账本金占用信用额度'),
                                    subtitle: const Text('计入信用卡待还总负债与已用额度'),
                                    value: _principalCounted,
                                    onChanged: _busy
                                        ? null
                                        : (v) => setState(
                                            () => _principalCounted = v,
                                          ),
                                  ),
                                  SwitchListTile(
                                    key: const Key('installment_ci_switch'),
                                    contentPadding: EdgeInsets.zero,
                                    title: const Text('未入账手续费占用信用额度'),
                                    subtitle: const Text('开启后未入账手续费一并计入待还负债'),
                                    value: _interestCounted,
                                    onChanged: _busy
                                        ? null
                                        : (v) => setState(
                                            () => _interestCounted = v,
                                          ),
                                  ),
                                ],
                              ),
                            ],
                            const SizedBox(height: 12),
                            TallyFormCard(
                              title: '统计与标签',
                              spacing: 8,
                              children: [
                                SwitchListTile(
                                  key: const Key(
                                    'installment_exclude_budget_switch',
                                  ),
                                  contentPadding: EdgeInsets.zero,
                                  title: const Text('不计入预算'),
                                  value: _excludeBudget,
                                  onChanged: _busy
                                      ? null
                                      : (v) =>
                                            setState(() => _excludeBudget = v),
                                ),
                                SwitchListTile(
                                  key: const Key(
                                    'installment_exclude_exin_switch',
                                  ),
                                  contentPadding: EdgeInsets.zero,
                                  title: const Text('不计入收支统计'),
                                  value: _excludeExIn,
                                  onChanged: _busy
                                      ? null
                                      : (v) => setState(() => _excludeExIn = v),
                                ),
                                if (tags.isNotEmpty) ...[
                                  const SizedBox(height: 4),
                                  TallyMultiSelectField<String>(
                                    key: const Key('installment_tags_picker'),
                                    label: '标签',
                                    placeholder: '不选标签',
                                    enabled: !_busy,
                                    values: _selectedTagIds,
                                    options: [
                                      for (final t in tags)
                                        TallySelectOption<String>(
                                          value: t.tagId,
                                          label: '#${t.name}',
                                          searchKeywords: t.name,
                                          optionKey: Key(
                                            'installment_tag_${t.tagId}',
                                          ),
                                        ),
                                    ],
                                    onChanged: (next) =>
                                        setState(() => _selectedTagIds = next),
                                  ),
                                ],
                              ],
                            ),
                            if (preview != null && preview.isNotEmpty) ...[
                              const SizedBox(height: 12),
                              _SchedulePreviewCard(
                                schedule: preview,
                                currencyPrefix: currCompactPrefix,
                              ),
                            ],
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

class _ReadonlyScheduleSummaryCard extends StatelessWidget {
  const _ReadonlyScheduleSummaryCard({
    required this.installment,
    required this.assets,
  });

  final Installment installment;
  final List<Asset> assets;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final currCode =
        normalizeCurrency(
          assets
              .where((a) => a.id == installment.assetId)
              .firstOrNull
              ?.currency,
        ) ??
        baseCurrency;
    final currPrefix = currCode == baseCurrency ? '¥' : '$currCode ';
    return Card(
      key: const Key('installment_readonly_summary_card'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _tonalCardColor(Theme.of(context)),
      shape: _tonalCardShape,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '分期计划参数（不可修改已创建本金与期数）',
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '总本金 $currPrefix${formatMinor(installment.principalMinor)} · 共 ${installment.periods} 期 · 手续费 $currPrefix${formatMinor(installment.chargeMinor)}',
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '账户: ${assetName(assets, installment.assetId)} · 首期: ${formatDate(DateTime.fromMillisecondsSinceEpoch(installment.startDate))}',
              style: theme.textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}

class _SchedulePreviewCard extends StatelessWidget {
  const _SchedulePreviewCard({
    required this.schedule,
    required this.currencyPrefix,
  });

  final List<InstallmentPeriodItem> schedule;
  final String currencyPrefix;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final first = schedule.first;
    final last = schedule.last;
    final mid = schedule.length > 2 ? schedule[1] : null;
    var sumPrincipal = BigInt.zero;
    var sumFee = BigInt.zero;
    for (final item in schedule) {
      sumPrincipal += item.principalMinor;
      sumFee += item.feeMinor;
    }

    return Card(
      key: const Key('installment_preview_card'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _tonalCardColor(Theme.of(context)),
      shape: _tonalCardShape,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '还款计划预览（共 ${schedule.length} 期）',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            _PreviewRow(
              label: '第 1 期',
              item: first,
              currencyPrefix: currencyPrefix,
            ),
            if (mid != null)
              _PreviewRow(
                label: schedule.length == 3
                    ? '第 2 期'
                    : '第 2..${schedule.length - 1} 期',
                item: mid,
                currencyPrefix: currencyPrefix,
              ),
            if (schedule.length > 1)
              _PreviewRow(
                label: '第 ${last.period} 期',
                item: last,
                currencyPrefix: currencyPrefix,
              ),
            const SizedBox(height: 12),
            Text(
              '合计应还 $currencyPrefix${formatMinor(sumPrincipal + sumFee)}（本金 $currencyPrefix${formatMinor(sumPrincipal)} + 手续费 $currencyPrefix${formatMinor(sumFee)}）',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PreviewRow extends StatelessWidget {
  const _PreviewRow({
    required this.label,
    required this.item,
    required this.currencyPrefix,
  });

  final String label;
  final InstallmentPeriodItem item;
  final String currencyPrefix;

  @override
  Widget build(BuildContext context) {
    final feePart = item.feeMinor == BigInt.zero
        ? ''
        : '（含手续费 $currencyPrefix${formatMinor(item.feeMinor)}）';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '$label · ${formatDate(DateTime.fromMillisecondsSinceEpoch(item.plannedDateMs))}',
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              '$currencyPrefix${formatMinor(item.totalMinor)}$feePart',
              textAlign: TextAlign.end,
            ),
          ),
        ],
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
