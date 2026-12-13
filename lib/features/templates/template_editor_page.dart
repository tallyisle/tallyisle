import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../data/tools/template_remark_service.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/currency_rates.dart' show baseCurrency;
import '../../domain/rules/template_card_rules.dart';
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'remarks_page.dart';
import 'template_providers.dart';

final _decimalFormatters = <TextInputFormatter>[
  FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d{0,2}')),
];

/// Create / edit page for `RecordTemplate` (`docs/modules/templates-and-cards.md` R1..R4, R6).
class TemplateEditorPage extends ConsumerStatefulWidget {
  const TemplateEditorPage({
    super.key,
    this.templateId,
    this.initialBookId,
    this.initialType,
  });

  final int? templateId;
  final int? initialBookId;
  final int? initialType;

  @override
  ConsumerState<TemplateEditorPage> createState() => _TemplateEditorPageState();
}

class _TemplateEditorPageState extends ConsumerState<TemplateEditorPage> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _amountController = TextEditingController();
  final TextEditingController _feeController = TextEditingController();
  final TextEditingController _remarkController = TextEditingController();
  final CommandIds _ids = CommandIds();

  final _nameFieldKey = GlobalKey();
  final _amountFieldKey = GlobalKey();
  final _categoryFieldKey = GlobalKey();
  final _fromAssetFieldKey = GlobalKey();
  final _toAssetFieldKey = GlobalKey();
  final _feeFieldKey = GlobalKey();

  int _type = RecordType.expense;
  int? _bookId;
  int? _categoryId;
  int _assetId = noRef;
  int _fromAssetId = noRef;
  int _toAssetId = noRef;
  String? _sourceCurrency;
  bool _feeFromTarget = false;
  bool _excludeBudget = false;
  bool _excludeExIn = false;
  bool _autoSave = false;
  Set<String> _selectedTagIds = <String>{};

  List<AccountBook> _initialBooks = const [];
  List<RecordCategory> _initialCategories = const [];
  int? _initialCategoriesBookId;
  List<Asset> _initialAssets = const [];
  List<Tag> _initialActiveTags = const [];
  List<Currency> _initialCurrencies = const [];

  bool _loading = true;
  bool _busy = false;
  String? _error;
  String? _nameError;
  String? _amountError;
  String? _categoryError;
  String? _fromAssetError;
  String? _toAssetError;
  String? _feeError;

  bool get _editing => widget.templateId != null;

  @override
  void initState() {
    super.initState();
    _type = widget.initialType ?? RecordType.expense;
    _bookId = widget.initialBookId;
    _load();
  }

  Future<void> _load() async {
    try {
      final ledgerQ = await ref.read(queriesProvider.future);
      final catalogQ = await ref.read(catalogQueriesProvider.future);
      final defaultBookId = await ledgerQ.getCurrentBookId();
      if (!mounted) return;
      if (_editing) {
        final svc = await ref.read(templateRemarkServiceProvider.future);
        final row = await svc.getTemplate(widget.templateId!);
        if (!mounted) return;
        if (row == null) {
          _error = '账单模板不存在或已删除';
        } else {
          final extra = TemplateExtra.parse(row.exi);
          _type = row.type;
          _bookId = row.bookId;
          _nameController.text = extra.name ?? '';
          _amountController.text = row.moneyMinor > BigInt.zero
              ? formatMinor(row.moneyMinor)
              : '';
          _feeController.text = row.feeMinor > BigInt.zero
              ? formatMinor(row.feeMinor)
              : '';
          _remarkController.text = row.remark ?? '';
          _feeFromTarget = extra.feeFromTarget;
          _sourceCurrency = extra.sourceCurrency;
          _excludeBudget = row.excludeBudget;
          _excludeExIn = row.excludeExIn;
          _autoSave = row.autoSave;
          _selectedTagIds = parseTemplateTagsCsv(row.tags).toSet();
          if (row.type == RecordType.transfer) {
            _fromAssetId = row.assetId;
            _toAssetId = row.assetId2;
          } else {
            _categoryId = (row.recordCatId == null || row.recordCatId == noRef)
                ? null
                : row.recordCatId;
            _assetId = row.assetId;
          }
        }
      } else {
        _bookId ??= defaultBookId;
      }

      final books = await ledgerQ.getBooks();
      final resolvedBookId = _bookId ?? defaultBookId;
      final categories = await ledgerQ.getCategories(resolvedBookId);
      final assets = await ledgerQ.getAssets();
      final activeTags = await catalogQ.getActiveTags();
      final currencies = await ledgerQ.getCurrencies();
      if (!mounted) return;
      _initialBooks = books;
      _initialCategories = categories;
      _initialCategoriesBookId = resolvedBookId;
      _initialAssets = assets;
      _initialActiveTags = activeTags;
      _initialCurrencies = currencies;
    } catch (e) {
      _error = safeMessage(e);
    }
    if (mounted) {
      setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _amountController.dispose();
    _feeController.dispose();
    _remarkController.dispose();
    super.dispose();
  }

  String _accountCurrency(List<Asset> assets, int id) {
    if (id == noRef) return baseCurrency;
    final found = assets.where((a) => a.id == id).firstOrNull;
    return normalizeCurrency(found?.currency) ?? baseCurrency;
  }

  Future<void> _submit() async {
    if (_busy) return;

    String? nameErr;
    String? amountErr;
    String? categoryErr;
    String? fromAssetErr;
    String? toAssetErr;
    String? feeErr;
    String? firstBanner;
    final errorKeys = <GlobalKey>[];

    final trimmedName = _nameController.text.trim();
    if (trimmedName.length > maxTemplateNameLength) {
      nameErr = '不能超过 $maxTemplateNameLength 字';
      firstBanner ??= '模板名称不能超过 $maxTemplateNameLength 字';
      errorKeys.add(_nameFieldKey);
    }

    Money? money;
    try {
      money = parseTemplateMoneyText(_amountController.text);
      if (_autoSave && money.units <= BigInt.zero) {
        amountErr = '直接入账须大于 0';
        firstBanner ??= _type == RecordType.transfer
            ? '开启直接入账的转账模板金额须大于 0'
            : '开启直接入账的模板金额须大于 0';
        errorKeys.add(_amountFieldKey);
      }
    } on Failure catch (f) {
      amountErr = f.message;
      firstBanner ??= f.message;
      errorKeys.add(_amountFieldKey);
    }

    Money? fee;
    if (_type == RecordType.transfer) {
      if (_fromAssetId != noRef && _fromAssetId == _toAssetId) {
        toAssetErr = '不能与转出账户相同';
        firstBanner ??= '转出和转入账户不能相同';
        errorKeys.add(_toAssetFieldKey);
      }
      if (_autoSave) {
        if (_fromAssetId == noRef) {
          fromAssetErr = '直接入账必选';
          firstBanner ??= '开启直接入账的转账模板须选择转出和转入账户';
          errorKeys.add(_fromAssetFieldKey);
        }
        if (_toAssetId == noRef) {
          toAssetErr = '直接入账必选';
          firstBanner ??= '开启直接入账的转账模板须选择转出和转入账户';
          errorKeys.add(_toAssetFieldKey);
        }
      }
      try {
        fee = parseTemplateMoneyText(_feeController.text);
      } on Failure catch (f) {
        feeErr = f.message;
        firstBanner ??= f.message;
        errorKeys.add(_feeFieldKey);
      }
    } else if (_autoSave && (_categoryId == null || _categoryId == noRef)) {
      categoryErr = '直接入账必选分类';
      firstBanner ??= '开启直接入账的模板须绑定有效分类';
      errorKeys.add(_categoryFieldKey);
    }

    if (firstBanner != null) {
      setState(() {
        _nameError = nameErr;
        _amountError = amountErr;
        _categoryError = categoryErr;
        _fromAssetError = fromAssetErr;
        _toAssetError = toAssetErr;
        _feeError = feeErr;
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
      _amountError = null;
      _categoryError = null;
      _fromAssetError = null;
      _toAssetError = null;
      _feeError = null;
    });
    try {
      final ledgerQ = await ref.read(queriesProvider.future);
      final int resolvedBookId = _bookId ?? await ledgerQ.getCurrentBookId();
      if (!mounted) return;
      final resolvedMoney = money!;

      final draft = TemplateDraft(
        type: _type,
        money: resolvedMoney,
        bookId: resolvedBookId,
        name: _nameController.text,
        fee: fee,
        feeFromTarget: _feeFromTarget,
        categoryId: _type == RecordType.transfer ? null : _categoryId,
        assetId: _type == RecordType.transfer ? _fromAssetId : _assetId,
        assetId2: _type == RecordType.transfer ? _toAssetId : noRef,
        remark: _remarkController.text,
        autoSave: _autoSave,
        excludeBudget: _excludeBudget,
        excludeExIn: _excludeExIn,
        tagIds: _selectedTagIds.toList(growable: false),
        sourceCurrency: _type == RecordType.transfer ? null : _sourceCurrency,
      );

      final svc = await ref.read(templateRemarkServiceProvider.future);
      final savedId = await svc.saveTemplate(
        commandId: _ids.forPayload(<Object?>[
          widget.templateId,
          ...draft.payload,
        ]),
        templateId: widget.templateId,
        draft: draft,
      );
      if (!mounted) return;
      Navigator.of(context).maybePop(savedId);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final books = ref.watch(booksProvider).value ?? _initialBooks;
    final currentBookId = ref.watch(currentBookIdProvider).value;
    final effectiveBookId =
        (_bookId != null && books.any((b) => b.id == _bookId))
        ? _bookId
        : (currentBookId ?? (books.isEmpty ? null : books.first.id));

    final categories = effectiveBookId == null
        ? const <RecordCategory>[]
        : (ref.watch(categoriesProvider(effectiveBookId)).value ??
              (effectiveBookId == _initialCategoriesBookId
                  ? _initialCategories
                  : const <RecordCategory>[]));
    final allAssets = ref.watch(assetsProvider).value ?? _initialAssets;
    final assets = allAssets
        .where(
          (a) => a.status != AssetStatus.settled && a.type != AssetType.debt,
        )
        .toList();
    final tags = (ref.watch(activeTagsProvider).value ?? _initialActiveTags)
        .where((t) => t.parent != 1)
        .toList();
    final currencies =
        [...(ref.watch(currenciesProvider).value ?? _initialCurrencies)]..sort(
          (a, b) => a.code == b.code
              ? 0
              : a.code == baseCurrency
              ? -1
              : b.code == baseCurrency
              ? 1
              : a.code.compareTo(b.code),
        );

    final accountCurr = _type == RecordType.transfer
        ? _accountCurrency(assets, _fromAssetId)
        : _accountCurrency(assets, _assetId);
    final enteredCurr = _type == RecordType.transfer
        ? accountCurr
        : (_sourceCurrency ?? accountCurr);

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    return PopScope(
      canPop: !_busy,
      child: DesktopModalEscapeScope(
        enabled: isPopupModal,
        child: Scaffold(
          key: const Key('template_editor_page'),
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: Text(_editing ? '编辑模板' : '新建模板'),
            actions: buildModalAppBarActions(context, isModal: isPopupModal),
          ),
          bottomNavigationBar: TallyEditorBottomBar(
            isDesktop: isDesktop,
            onSave: _submit,
            busy: _busy,
            enabled: !_loading,
            saveLabel: '保存模板',
            saveButtonKey: const Key('save_template_button'),
            errorText: _error,
            errorKey: const Key('template_form_error'),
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
                              title: '基本设置',
                              spacing: 12,
                              children: [
                                _buildTypeGrid(context),
                                KeyedSubtree(
                                  key: _nameFieldKey,
                                  child: TextField(
                                    key: const Key('template_name_input'),
                                    controller: _nameController,
                                    enabled: !_busy,
                                    maxLength: maxTemplateNameLength,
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
                                      labelText: '模板名称（可选，如：早餐地铁）',
                                      errorText: _nameError,
                                    ),
                                  ),
                                ),
                                if (books.isNotEmpty && effectiveBookId != null)
                                  TallySelectField<int>(
                                    key: const Key('template_book_dropdown'),
                                    label: '所属账本',
                                    enabled: !_busy,
                                    value: effectiveBookId,
                                    options: [
                                      for (final b in books)
                                        TallySelectOption<int>(
                                          value: b.id,
                                          label: b.name,
                                        ),
                                    ],
                                    onChanged: (v) {
                                      setState(() {
                                        _bookId = v;
                                        _categoryId = null;
                                        _categoryError = null;
                                        _error = null;
                                      });
                                    },
                                  ),
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(
                                      child: KeyedSubtree(
                                        key: _amountFieldKey,
                                        child: TextField(
                                          key: const Key(
                                            'template_amount_input',
                                          ),
                                          controller: _amountController,
                                          enabled: !_busy,
                                          keyboardType:
                                              const TextInputType.numberWithOptions(
                                                decimal: true,
                                              ),
                                          inputFormatters: _decimalFormatters,
                                          onChanged: (_) {
                                            if (_amountError != null ||
                                                _error != null) {
                                              setState(() {
                                                _amountError = null;
                                                _error = null;
                                              });
                                            }
                                          },
                                          decoration: InputDecoration(
                                            labelText: '预设金额',
                                            prefixText: '$enteredCurr ',
                                            errorText: _amountError,
                                          ),
                                        ),
                                      ),
                                    ),
                                    if (_type != RecordType.transfer &&
                                        currencies.length > 1) ...[
                                      const SizedBox(width: 8),
                                      SizedBox(
                                        width: 120,
                                        child: TallySelectField<String>(
                                          key: const Key(
                                            'template_currency_dropdown',
                                          ),
                                          label: '币种',
                                          enabled: !_busy,
                                          value:
                                              currencies.any(
                                                (c) => c.code == enteredCurr,
                                              )
                                              ? enteredCurr
                                              : currencies.first.code,
                                          options: [
                                            for (final c in currencies)
                                              TallySelectOption<String>(
                                                value: c.code,
                                                label: c.code,
                                              ),
                                          ],
                                          onChanged: (v) => setState(
                                            () => _sourceCurrency = v,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            TallyFormCard(
                              title: _type == RecordType.transfer
                                  ? '转账账户与手续费'
                                  : '分类与账户',
                              children: [
                                if (_type == RecordType.transfer)
                                  ..._buildTransferFields(allAssets, assets)
                                else
                                  ..._buildCategoryAndAssetFields(
                                    categories,
                                    allAssets,
                                    assets,
                                  ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            TallyFormCard(
                              title: '备注与选项',
                              children: [
                                TextField(
                                  key: const Key('template_remark_input'),
                                  controller: _remarkController,
                                  enabled: !_busy,
                                  maxLength: 200,
                                  onChanged: (_) => setState(() {}),
                                  decoration: const InputDecoration(
                                    labelText: '预设备注',
                                  ),
                                ),
                                if (_type != RecordType.transfer)
                                  FrequentRemarkChips(
                                    categoryId: _categoryId ?? noRef,
                                    selectedRemark: _remarkController.text,
                                    enabled: !_busy,
                                    onSelectRemark: (text) => setState(() {
                                      _remarkController.text = text;
                                    }),
                                  ),
                                const SizedBox(height: 8),
                                SwitchListTile(
                                  key: const Key('template_autosave_tile'),
                                  contentPadding: EdgeInsets.zero,
                                  title: const Text('点击模板直接生成账单（秒记）'),
                                  subtitle: const Text(
                                    '开启后点击快捷模板立即入账；关闭则仅预填记账表单',
                                  ),
                                  value: _autoSave,
                                  onChanged: _busy
                                      ? null
                                      : (v) => setState(() {
                                          _autoSave = v;
                                          if (!v) {
                                            _amountError = null;
                                            _categoryError = null;
                                            _fromAssetError = null;
                                            _toAssetError = null;
                                          }
                                          _error = null;
                                        }),
                                ),
                                if (_type != RecordType.transfer) ...[
                                  SwitchListTile(
                                    contentPadding: EdgeInsets.zero,
                                    title: const Text('不计入收支'),
                                    value: _excludeExIn,
                                    onChanged: _busy
                                        ? null
                                        : (v) =>
                                              setState(() => _excludeExIn = v),
                                  ),
                                  SwitchListTile(
                                    contentPadding: EdgeInsets.zero,
                                    title: const Text('不计入预算'),
                                    value: _excludeBudget,
                                    onChanged: _busy
                                        ? null
                                        : (v) => setState(
                                            () => _excludeBudget = v,
                                          ),
                                  ),
                                ],
                                if (tags.isNotEmpty) ...[
                                  const SizedBox(height: 8),
                                  TallyMultiSelectField<String>(
                                    key: const Key('template_tags_picker'),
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
                                            'template_tag_${t.tagId}',
                                          ),
                                        ),
                                    ],
                                    onChanged: (next) =>
                                        setState(() => _selectedTagIds = next),
                                  ),
                                ],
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

  Widget _buildTypeGrid(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    const rows = <List<(int, String)>>[
      [
        (RecordType.expense, '支出'),
        (RecordType.income, '收入'),
        (RecordType.transfer, '转账'),
      ],
      [
        (RecordType.reimbursable, '报销'),
        (RecordType.advanceExpense, '预支'),
        (RecordType.advanceIncome, '预收'),
      ],
    ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var r = 0; r < rows.length; r++) ...[
          if (r > 0) const SizedBox(height: 6),
          Row(
            children: [
              for (var c = 0; c < rows[r].length; c++) ...[
                if (c > 0) const SizedBox(width: 6),
                Expanded(
                  child: () {
                    final (value, label) = rows[r][c];
                    final selected = _type == value;
                    return Material(
                      color: selected
                          ? tallySoftButtonFillColor(scheme)
                          : tallyNestedSurfaceColor(scheme),
                      borderRadius: BorderRadius.circular(10),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        key: Key('template_type_$value'),
                        borderRadius: BorderRadius.circular(10),
                        onTap: _busy
                            ? null
                            : () => setState(() {
                                _type = value;
                                _categoryId = null;
                                _categoryError = null;
                                _fromAssetError = null;
                                _toAssetError = null;
                                _feeError = null;
                                _error = null;
                              }),
                        child: SizedBox(
                          height: 38,
                          child: Center(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                ),
                                child: Text(
                                  label,
                                  maxLines: 1,
                                  softWrap: false,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    fontWeight: selected
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                    color: selected
                                        ? scheme.onPrimaryContainer
                                        : scheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  }(),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }

  List<Asset> _pickerAssetsFor(
    int selectedId,
    List<Asset> allAssets,
    List<Asset> activeAssets,
  ) {
    if (selectedId == noRef || activeAssets.any((a) => a.id == selectedId)) {
      return activeAssets;
    }
    final inactive = allAssets.where((a) => a.id == selectedId).firstOrNull;
    if (inactive == null) {
      return activeAssets;
    }
    return <Asset>[
      ...activeAssets,
      inactive.copyWith(name: '${inactive.name} (已停用)'),
    ];
  }

  List<Widget> _buildCategoryAndAssetFields(
    List<RecordCategory> all,
    List<Asset> allAssets,
    List<Asset> activeAssets,
  ) {
    final wantType = templateCategoryTypeFor(_type) ?? RecordType.expense;
    final typedCats = all.where((c) => c.type == wantType).toList();
    final visibleOptions = buildNullableCategorySelectOptions(
      typedCats,
      noneLabel: '不指定分类',
    );
    final hasSelected =
        _categoryId == null ||
        visibleOptions.any((o) => o.value == _categoryId);
    final fallbackCat = (_categoryId != null && !hasSelected)
        ? all
              .where((c) => c.id == _categoryId && c.type == wantType)
              .firstOrNull
        : null;
    final effectiveCatId = (hasSelected || fallbackCat != null)
        ? _categoryId
        : null;
    final categoryOptions = <TallySelectOption<int?>>[
      for (final opt in visibleOptions)
        opt.copyWith(
          optionKey: opt.value == null
              ? const Key('template_cat_none')
              : Key('template_cat_${opt.label}'),
        ),
      if (fallbackCat != null)
        TallySelectOption<int?>(
          value: fallbackCat.id,
          label: '${fallbackCat.name} (已隐藏)',
          leading: CategoryIconAvatar(
            iconKey: fallbackCat.icon,
            colorHex: fallbackCat.colorFill,
            name: fallbackCat.name,
            type: fallbackCat.type,
            size: 28,
            selected: false,
          ),
        ),
    ];

    final pickerAssets = _pickerAssetsFor(_assetId, allAssets, activeAssets);
    final effectiveAsset = pickerAssets.any((a) => a.id == _assetId)
        ? _assetId
        : null;

    return [
      KeyedSubtree(
        key: _categoryFieldKey,
        child: TallySelectField<int?>(
          key: const Key('template_category_picker'),
          label: '分类',
          errorText: _categoryError,
          value: effectiveCatId,
          enabled: !_busy,
          searchable: true,
          options: categoryOptions,
          onChanged: (v) => setState(() {
            _categoryId = v;
            _categoryError = null;
            _error = null;
          }),
        ),
      ),
      const SizedBox(height: 12),
      TallyAccountSelectField(
        key: const Key('template_asset_dropdown'),
        label: '关联账户',
        assets: pickerAssets,
        value: effectiveAsset,
        allowNone: true,
        noneLabel: '不选账户',
        enabled: !_busy,
        onChanged: (v) => setState(() => _assetId = v ?? noRef),
      ),
    ];
  }

  List<Widget> _buildTransferFields(
    List<Asset> allAssets,
    List<Asset> activeAssets,
  ) {
    final fromPickerAssets = _pickerAssetsFor(
      _fromAssetId,
      allAssets,
      activeAssets,
    );
    final toPickerAssets = _pickerAssetsFor(
      _toAssetId,
      allAssets,
      activeAssets,
    );
    final validFrom = fromPickerAssets.any((a) => a.id == _fromAssetId)
        ? _fromAssetId
        : null;
    final validTo = toPickerAssets.any((a) => a.id == _toAssetId)
        ? _toAssetId
        : null;

    return [
      KeyedSubtree(
        key: _fromAssetFieldKey,
        child: TallyAccountSelectField(
          key: const Key('template_from_asset_dropdown'),
          label: '转出账户',
          errorText: _fromAssetError,
          assets: fromPickerAssets,
          value: validFrom,
          allowNone: false,
          noneLabel: '请选择转出账户',
          enabled: !_busy,
          onChanged: (v) {
            if (v != null) {
              setState(() {
                _fromAssetId = v;
                _fromAssetError = null;
                if (_toAssetId != v) _toAssetError = null;
                _error = null;
              });
            }
          },
        ),
      ),
      const SizedBox(height: 12),
      KeyedSubtree(
        key: _toAssetFieldKey,
        child: TallyAccountSelectField(
          key: const Key('template_to_asset_dropdown'),
          label: '转入账户',
          errorText: _toAssetError,
          assets: toPickerAssets,
          value: validTo,
          allowNone: false,
          noneLabel: '请选择转入账户',
          enabled: !_busy,
          onChanged: (v) {
            if (v != null) {
              setState(() {
                _toAssetId = v;
                _toAssetError = null;
                _error = null;
              });
            }
          },
        ),
      ),
      const SizedBox(height: 12),
      KeyedSubtree(
        key: _feeFieldKey,
        child: TextField(
          key: const Key('template_fee_input'),
          controller: _feeController,
          enabled: !_busy,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: _decimalFormatters,
          onChanged: (_) {
            if (_feeError != null || _error != null) {
              setState(() {
                _feeError = null;
                _error = null;
              });
            }
          },
          decoration: InputDecoration(
            labelText: '手续费（可选）',
            prefixText: '¥ ',
            errorText: _feeError,
          ),
        ),
      ),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('手续费由转入账户承担'),
        value: _feeFromTarget,
        onChanged: _busy ? null : (v) => setState(() => _feeFromTarget = v),
      ),
    ];
  }
}
