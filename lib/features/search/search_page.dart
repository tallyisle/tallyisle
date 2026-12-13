import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../data/repo/search_queries.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show RateTable;
import '../../domain/rules/debt_rules.dart' show isDebtVisibleInBook;
import '../../domain/rules/income_expense.dart';
import '../../domain/rules/search_filter_rules.dart';
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../records/record_labels.dart';
import '../stats/tag_stats_page.dart' show TagColorDot;

/// Direct stream of all categories across every account book so cross-book
/// search filters and result rows resolve true names, icons, and colors.
final searchAllCategoriesProvider = StreamProvider<List<RecordCategory>>((
  ref,
) async* {
  final db = await ref.watch(databaseProvider.future);
  yield* SearchQueries(db).watchAllCategories();
});

/// Batch stream of `record_id -> List<Tag>` across the database so search
/// result rows render `#标签名` badges without per-row N+1 subscriptions.
final searchRecordTagsMapProvider = StreamProvider<Map<String, List<Tag>>>((
  ref,
) async* {
  final db = await ref.watch(databaseProvider.future);
  yield* SearchQueries(db).watchAllRecordTagsMap();
});

/// Broadcast stream of in-place database replacement events (`docs/modules/cloud-sync-and-s3.md` R5)
/// so a mounted [SearchPage] resets transient filters on full database replace
/// (`isFullReplace == true`) without wiping active queries during background
/// incremental 3-way cloud sync merges (`isFullReplace == false`).
final searchDatabaseReplaceEventProvider = StreamProvider<DatabaseReplaceEvent>(
  (ref) async* {
    final db = await ref.watch(databaseProvider.future);
    yield* db.watchDatabaseReplaced();
  },
);

class SearchPage extends ConsumerStatefulWidget {
  const SearchPage({super.key});

  @override
  ConsumerState<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends ConsumerState<SearchPage> {
  final _keywordController = TextEditingController();
  final _minMoneyController = TextEditingController();
  final _maxMoneyController = TextEditingController();

  bool _allBooksScope = false;
  final Set<int> _selectedBookIds = <int>{};
  int? _selectedType;
  final Set<String> _selectedCategoryKeys = <String>{};
  final Set<String> _selectedTagIds = <String>{};
  int? _selectedAssetId;
  DateTime? _startDate;
  DateTime? _endDate;
  bool _filterExpanded = false;
  int _limit = 50;
  int? _lastReplaceGeneration;

  @override
  void dispose() {
    _keywordController.dispose();
    _minMoneyController.dispose();
    _maxMoneyController.dispose();
    super.dispose();
  }

  BigInt? _parseMoneyMinor(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return null;
    try {
      return Money.parse(trimmed).units;
    } catch (_) {
      return null;
    }
  }

  void _resetFilters() {
    setState(() {
      _allBooksScope = false;
      _selectedBookIds.clear();
      _keywordController.clear();
      _minMoneyController.clear();
      _maxMoneyController.clear();
      _selectedType = null;
      _selectedCategoryKeys.clear();
      _selectedTagIds.clear();
      _selectedAssetId = null;
      _startDate = null;
      _endDate = null;
      _limit = 50;
    });
  }

  bool _hasPanelFilters({
    required Set<String> effectiveSelectedCategoryKeys,
    required Set<String> effectiveSelectedTagIds,
    required int? effectiveAssetId,
  }) =>
      _keywordController.text.trim().isNotEmpty ||
      _selectedType != null ||
      effectiveSelectedCategoryKeys.isNotEmpty ||
      effectiveSelectedTagIds.isNotEmpty ||
      effectiveAssetId != null ||
      _startDate != null ||
      _endDate != null ||
      _minMoneyController.text.trim().isNotEmpty ||
      _maxMoneyController.text.trim().isNotEmpty;

  Set<String>? _buildEffectiveTagIds(
    List<Tag> allTags,
    Set<String> effectiveSelectedTagIds,
  ) {
    if (effectiveSelectedTagIds.isEmpty) return null;
    final expanded = <String>{...effectiveSelectedTagIds};
    for (final selectedId in effectiveSelectedTagIds) {
      final tag = allTags.where((t) => t.tagId == selectedId).firstOrNull;
      if (tag != null && tag.parent == 1) {
        for (final child in allTags) {
          if (child.parentTagId == tag.tagId && !child.hidden) {
            expanded.add(child.tagId);
          }
        }
      }
    }
    return expanded;
  }

  Future<void> _pickBookScope(
    BuildContext context, {
    required List<AccountBook> books,
    required int currentBookId,
    required Set<int> activeBookIds,
  }) async {
    if (books.isEmpty) return;
    final picked = await showTallyMultiSelectSheetOrDialog<int>(
      context: context,
      title: '选择账本范围',
      initialValues: Set<int>.of(activeBookIds),
      searchHintText: '搜索账本…',
      options: [
        for (final b in books)
          TallySelectOption<int>(
            value: b.id,
            label: b.name,
            subtitle: b.id == currentBookId ? '当前账本' : null,
            optionKey: Key('search-book-option-${b.id}'),
          ),
      ],
    );
    if (picked == null || !mounted) return;
    setState(() {
      _limit = 50;
      if (picked.isEmpty) {
        _allBooksScope = false;
        _selectedBookIds.clear();
      } else if (books.length > 1 && picked.length >= books.length) {
        _allBooksScope = true;
        _selectedBookIds.clear();
      } else if (picked.length == 1 && picked.single == currentBookId) {
        _allBooksScope = false;
        _selectedBookIds.clear();
      } else {
        _allBooksScope = false;
        _selectedBookIds
          ..clear()
          ..addAll(picked);
      }
    });
  }

  List<Asset> _filterVisibleAssets(
    List<Asset> assets,
    List<AssetBook> assetBooks,
    Set<int> activeBookIds,
  ) {
    final bound = <int, Set<int>>{};
    for (final link in assetBooks) {
      bound.putIfAbsent(link.assetId, () => <int>{}).add(link.bookId);
    }
    bool visibleInBook(Asset a, int bookId) => a.type == AssetType.debt
        ? isDebtVisibleInBook(
            boundBookIds: bound[a.id] ?? const <int>{},
            queryBookId: bookId,
          )
        : (bound[a.id] == null || bound[a.id]!.contains(bookId));
    return <Asset>[
      for (final a in assets)
        if (activeBookIds.any((bid) => visibleInBook(a, bid))) a,
    ];
  }

  @override
  Widget build(BuildContext context) {
    if (ref.exists(databaseProvider)) {
      ref.listen<AsyncValue<DatabaseReplaceEvent>>(
        searchDatabaseReplaceEventProvider,
        (prev, next) {
          final event = next.value;
          if (event != null &&
              event.isFullReplace &&
              event.generation != _lastReplaceGeneration) {
            _lastReplaceGeneration = event.generation;
            _resetFilters();
          }
        },
      );
    }

    final currentBookId = ref.watch(currentBookIdProvider).value ?? 1;
    final books = ref.watch(booksProvider).value ?? const <AccountBook>[];
    final allCategories =
        ref.watch(searchAllCategoriesProvider).value ??
        ref.watch(categoriesProvider(currentBookId)).value ??
        const <RecordCategory>[];
    final assets = ref.watch(assetsProvider).value ?? const <Asset>[];
    final assetBooks =
        ref.watch(assetBooksProvider).value ?? const <AssetBook>[];
    final tagsAsync = ref.watch(tagsProvider);
    final allTags = tagsAsync.value ?? const <Tag>[];
    final recordTagsMap =
        ref.watch(searchRecordTagsMapProvider).value ??
        const <String, List<Tag>>{};
    final currencies =
        ref.watch(currenciesProvider).value ?? const <Currency>[];

    final allBookIds = <int>{for (final b in books) b.id};
    final bookNamesById = <int, String>{for (final b in books) b.id: b.name};
    final currentBookName = bookNamesById[currentBookId] ?? '日常账本';

    final Set<int> activeBookIds;
    final bool isAllBooks;
    if (_allBooksScope) {
      isAllBooks = true;
      activeBookIds = allBookIds.isEmpty ? <int>{currentBookId} : allBookIds;
    } else if (_selectedBookIds.isEmpty) {
      isAllBooks = false;
      activeBookIds = <int>{currentBookId};
    } else {
      final validSelected = books.isEmpty
          ? Set<int>.of(_selectedBookIds)
          : _selectedBookIds.where(allBookIds.contains).toSet();
      if (validSelected.isEmpty) {
        isAllBooks = false;
        activeBookIds = <int>{currentBookId};
      } else if (books.length > 1 && validSelected.length >= books.length) {
        isAllBooks = true;
        activeBookIds = allBookIds;
      } else {
        isAllBooks = false;
        activeBookIds = validSelected;
      }
    }

    final bool isDefaultCurrentBookOnly =
        !isAllBooks &&
        activeBookIds.length == 1 &&
        activeBookIds.single == currentBookId;
    final String scopePillLabel;
    final bool scopePillHighlighted;
    if (isAllBooks) {
      scopePillLabel = '全部账本';
      scopePillHighlighted = true;
    } else if (isDefaultCurrentBookOnly) {
      scopePillLabel = currentBookName;
      scopePillHighlighted = false;
    } else if (activeBookIds.length == 1) {
      scopePillLabel = bookNamesById[activeBookIds.single] ?? '账本';
      scopePillHighlighted = true;
    } else {
      scopePillLabel = '${activeBookIds.length} 个账本';
      scopePillHighlighted = true;
    }

    final visibleAssets = _filterVisibleAssets(
      assets,
      assetBooks,
      activeBookIds,
    );
    final effectiveAssetId =
        _selectedAssetId != null &&
            visibleAssets.any((a) => a.id == _selectedAssetId)
        ? _selectedAssetId
        : null;

    final mergedCategoryOptions = buildMergedSearchCategoryGroups(
      categories: [
        for (final c in allCategories)
          SearchCategoryInput(
            id: c.id,
            bookId: c.accountBookId,
            name: c.name,
            type: c.type,
            parentCatId: c.parentCatId,
            isHide: c.isHide,
            sort: c.sort,
            icon: c.icon,
            colorFill: c.colorFill,
          ),
      ],
      activeBookIds: activeBookIds,
      bookNamesById: bookNamesById,
      currentBookId: currentBookId,
      orderedBookIds: [for (final b in books) b.id],
      selectedType: _selectedType,
    );
    final validCategoryKeys = <String>{
      for (final opt in mergedCategoryOptions) opt.key,
    };
    final effectiveSelectedCategoryKeys = _selectedCategoryKeys.intersection(
      validCategoryKeys,
    );
    final effectiveCategoryIds = resolveSelectedSearchCategoryIds(
      mergedCategoryOptions,
      effectiveSelectedCategoryKeys,
    );

    final currencyMetas = <SearchCurrencyMeta>[
      for (final c in currencies)
        (code: c.code, symbol: c.symbol, anchorCode: c.anchorCode),
    ];
    final baseCurrencyCode = resolveSearchBaseCurrencyCode(currencyMetas);
    final baseCurrencySymbol = resolveSearchBaseCurrencySymbol(
      currencyMetas,
      baseCurrencyCode,
    );
    final rates = RateTable.usable([
      for (final c in currencies) (code: c.code, rateToAnchor: c.rateToAnchor),
    ], base: baseCurrencyCode);
    final assetCurrenciesById = <int, String?>{
      for (final a in assets) a.id: a.currency,
    };

    final validSelectableTagIds = <String>{
      for (final t in allTags)
        if (t.parent != 1 && !t.hidden) t.tagId,
    };
    final effectiveSelectedTagIds = tagsAsync.hasValue
        ? _selectedTagIds.intersection(validSelectableTagIds)
        : Set<String>.of(_selectedTagIds);

    final filter = SearchFilter(
      bookId: isAllBooks
          ? null
          : (activeBookIds.length == 1 ? activeBookIds.single : null),
      bookIds: isAllBooks
          ? null
          : (activeBookIds.length > 1 ? Set<int>.of(activeBookIds) : null),
      keyword: _keywordController.text.trim().isEmpty
          ? null
          : _keywordController.text.trim(),
      type: _selectedType,
      categoryIds: effectiveCategoryIds,
      assetId: effectiveAssetId,
      tagIds: _buildEffectiveTagIds(allTags, effectiveSelectedTagIds),
      startMs: _startDate?.millisecondsSinceEpoch,
      endMs: _endDate == null
          ? null
          : DateTime(
              _endDate!.year,
              _endDate!.month,
              _endDate!.day,
              23,
              59,
              59,
              999,
            ).millisecondsSinceEpoch,
      minMoneyMinor: _parseMoneyMinor(_minMoneyController.text),
      maxMoneyMinor: _parseMoneyMinor(_maxMoneyController.text),
      limit: _limit,
      offset: 0,
    );

    final recordsAsync = ref.watch(searchRecordsProvider(filter));
    final summaryAsync = ref.watch(searchSummaryProvider(filter));

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final screenWidth = MediaQuery.sizeOf(context).width;
    final pillMaxWidth = screenWidth < 420 ? 92.0 : 148.0;
    final hasPanelFilters = _hasPanelFilters(
      effectiveSelectedCategoryKeys: effectiveSelectedCategoryKeys,
      effectiveSelectedTagIds: effectiveSelectedTagIds,
      effectiveAssetId: effectiveAssetId,
    );

    final scaffold = Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: TextField(
          key: const Key('search-keyword-field'),
          controller: _keywordController,
          autofocus: isDesktop,
          textAlignVertical: isDesktop ? TextAlignVertical.center : null,
          decoration: InputDecoration(
            hintText: '搜索备注关键词…',
            filled: false,
            border: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: InputBorder.none,
            disabledBorder: InputBorder.none,
            contentPadding: isDesktop
                ? const EdgeInsets.symmetric(horizontal: 8, vertical: 12)
                : const EdgeInsets.symmetric(vertical: 12),
            suffixIcon: _keywordController.text.isNotEmpty
                ? IconButton(
                    icon: const Icon(Icons.clear),
                    onPressed: () {
                      _keywordController.clear();
                      setState(() {});
                    },
                  )
                : null,
          ),
          onChanged: (_) => setState(() {}),
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 2),
            child: Center(
              child: TallyTopBarPill(
                key: const Key('search-book-scope-pill'),
                label: scopePillLabel,
                labelKey: const Key('search-book-scope-label'),
                highlighted: scopePillHighlighted,
                maxWidth: pillMaxWidth,
                onTap: () => _pickBookScope(
                  context,
                  books: books,
                  currentBookId: currentBookId,
                  activeBookIds: activeBookIds,
                ),
              ),
            ),
          ),
          TallyAppBarIconButton(
            key: const Key('search-batch-action'),
            tooltip: '批量操作',
            icon: const Icon(Icons.checklist_rtl_outlined),
            onPressed: () {
              final targetBookId = activeBookIds.length == 1
                  ? activeBookIds.single
                  : (activeBookIds.contains(currentBookId)
                        ? currentBookId
                        : activeBookIds.first);
              context.push('/records/batch?bookId=$targetBookId');
            },
          ),
          TallyAppBarIconButton(
            key: const Key('search-filter-toggle'),
            icon: Badge(
              isLabelVisible: hasPanelFilters,
              child: Icon(
                _filterExpanded ? Icons.filter_list_off : Icons.filter_list,
              ),
            ),
            tooltip: _filterExpanded ? '收起筛选' : '展开筛选',
            onPressed: () => setState(() => _filterExpanded = !_filterExpanded),
          ),
          const SizedBox(width: kTallyAppBarActionsTrailingGap),
        ],
      ),
      body: () {
        final column = Column(
          children: [
            if (_filterExpanded)
              _buildFilterPanel(
                context,
                mergedCategoryOptions: mergedCategoryOptions,
                effectiveSelectedCategoryKeys: effectiveSelectedCategoryKeys,
                effectiveSelectedTagIds: effectiveSelectedTagIds,
                visibleAssets: visibleAssets,
                effectiveAssetId: effectiveAssetId,
                allTags: allTags,
                baseCurrencySymbol: baseCurrencySymbol,
              ),
            _buildSummaryBar(
              context,
              summaryAsync,
              baseCurrencySymbol: baseCurrencySymbol,
            ),
            Expanded(
              child: recordsAsync.when(
                data: (records) {
                  if (records.isEmpty) {
                    return const Center(child: Text('未找到符合条件的账单'));
                  }
                  return ListView(
                    children: [
                      ..._buildGroupedRecords(
                        context,
                        records,
                        allCategories,
                        assets,
                        bookNamesById: bookNamesById,
                        recordTagsMap: recordTagsMap,
                        assetCurrenciesById: assetCurrenciesById,
                        rates: rates,
                        baseCurrencyCode: baseCurrencyCode,
                        baseCurrencySymbol: baseCurrencySymbol,
                        isCrossBook: activeBookIds.length > 1,
                        truncated: records.length >= _limit,
                      ),
                      if (records.length >= _limit)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: 16,
                            horizontal: 32,
                          ),
                          child: TallySoftButton(
                            key: const Key('search-load-more'),
                            onPressed: () => setState(() => _limit += 50),
                            child: const Text('加载更多'),
                          ),
                        ),
                      const SizedBox(height: 32),
                    ],
                  );
                },
                loading: () => const Loading(),
                error: (err, _) => ErrorView(err),
              ),
            ),
          ],
        );
        if (!isDesktop) {
          return column;
        }
        return Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 920),
            child: column,
          ),
        );
      }(),
    );
    if (!isDesktop) {
      return scaffold;
    }
    return Focus(
      canRequestFocus: false,
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent ||
            event.logicalKey != LogicalKeyboardKey.escape) {
          return KeyEventResult.ignored;
        }
        if (!(ModalRoute.of(context)?.isCurrent ?? true)) {
          return KeyEventResult.ignored;
        }
        if (_keywordController.text.isNotEmpty) {
          _keywordController.clear();
          setState(() {});
          return KeyEventResult.handled;
        }
        if (context.canPop()) {
          context.pop();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: scaffold,
    );
  }

  Widget _buildFilterPanel(
    BuildContext context, {
    required List<MergedSearchCategoryOption> mergedCategoryOptions,
    required Set<String> effectiveSelectedCategoryKeys,
    required Set<String> effectiveSelectedTagIds,
    required List<Asset> visibleAssets,
    required int? effectiveAssetId,
    required List<Tag> allTags,
    required String baseCurrencySymbol,
  }) {
    final theme = Theme.of(context);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final selectableTags = allTags
        .where((t) => t.parent != 1 && !t.hidden)
        .toList(growable: false);
    return Card(
      key: const Key('search-filter-panel'),
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      color: tallyCardColor(context),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyCardRadius),
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: isDesktop ? 360 : 300),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              // Type selector (full-width single-line SegmentedButton)
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<int?>(
                  key: const Key('search-type-segmented'),
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                    padding: WidgetStatePropertyAll(
                      EdgeInsets.symmetric(horizontal: 6),
                    ),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  segments: const [
                    ButtonSegment<int?>(
                      value: null,
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('全部', maxLines: 1, softWrap: false),
                      ),
                    ),
                    ButtonSegment<int?>(
                      value: RecordType.expense,
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('支出', maxLines: 1, softWrap: false),
                      ),
                    ),
                    ButtonSegment<int?>(
                      value: RecordType.income,
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('收入', maxLines: 1, softWrap: false),
                      ),
                    ),
                    ButtonSegment<int?>(
                      value: RecordType.transfer,
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('转账', maxLines: 1, softWrap: false),
                      ),
                    ),
                  ],
                  selected: {_selectedType},
                  onSelectionChanged: (selection) {
                    if (selection.isEmpty) return;
                    setState(() => _selectedType = selection.first);
                  },
                ),
              ),
              const SizedBox(height: 8),

              // Time range row
              Row(
                children: [
                  Text('时间：', style: theme.textTheme.bodyMedium),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TallySoftButton.icon(
                      icon: const Icon(Icons.date_range, size: 18),
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          _startDate == null && _endDate == null
                              ? '选择日期范围'
                              : '${_startDate == null ? '不限' : formatDate(_startDate!)} ~ ${_endDate == null ? '不限' : formatDate(_endDate!)}',
                          maxLines: 1,
                          softWrap: false,
                        ),
                      ),
                      onPressed: () async {
                        final picked =
                            await showTallyDateRangePickerSheetOrDialog(
                              context: context,
                              firstDate: DateTime(2000),
                              lastDate: DateTime(2100),
                              initialDateRange:
                                  _startDate != null && _endDate != null
                                  ? DateTimeRange(
                                      start: _startDate!,
                                      end: _endDate!,
                                    )
                                  : null,
                            );
                        if (picked != null && mounted) {
                          setState(() {
                            _startDate = picked.start;
                            _endDate = picked.end;
                          });
                        }
                      },
                    ),
                  ),
                  if (_startDate != null || _endDate != null)
                    IconButton(
                      icon: const Icon(Icons.close, size: 18),
                      tooltip: '清除日期',
                      onPressed: () => setState(() {
                        _startDate = null;
                        _endDate = null;
                      }),
                    ),
                ],
              ),
              const SizedBox(height: 8),

              // Account & Multi-Category selectors
              Row(
                children: [
                  Expanded(
                    child: TallySelectField<int?>(
                      key: const Key('search-account-field'),
                      label: '账户',
                      value: effectiveAssetId,
                      isDense: !isDesktop,
                      options: [
                        const TallySelectOption<int?>(
                          value: null,
                          label: '所有账户',
                        ),
                        for (final a in visibleAssets)
                          TallySelectOption<int?>(value: a.id, label: a.name),
                      ],
                      onChanged: (val) =>
                          setState(() => _selectedAssetId = val),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TallyMultiSelectField<String>(
                      key: const Key('search-categories-field'),
                      label: '分类',
                      placeholder: '所有分类',
                      searchHintText: '搜索分类…',
                      isDense: !isDesktop,
                      values: effectiveSelectedCategoryKeys,
                      options: [
                        for (final opt in mergedCategoryOptions)
                          TallySelectOption<String>(
                            value: opt.key,
                            label: opt.label,
                            subtitle: opt.subtitle,
                            searchKeywords: opt.searchKeywords,
                            optionKey: Key('search-category-option-${opt.key}'),
                            leading: CategoryIconAvatar(
                              iconKey: opt.iconKey,
                              parentIconKey: opt.parentIconKey,
                              colorHex: opt.colorHex,
                              name: opt.displayName,
                              type: opt.type,
                              size: 28,
                              selected: false,
                            ),
                          ),
                      ],
                      onChanged: (picked) => setState(() {
                        _selectedCategoryKeys
                          ..clear()
                          ..addAll(picked);
                      }),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),

              // Tags multi-select drawer field (excludes tag groups & hidden tags)
              if (selectableTags.isNotEmpty) ...[
                TallyMultiSelectField<String>(
                  key: const Key('search-tags-field'),
                  label: '标签',
                  placeholder: '所有标签',
                  isDense: !isDesktop,
                  values: effectiveSelectedTagIds,
                  options: [
                    for (final t in selectableTags)
                      TallySelectOption<String>(
                        value: t.tagId,
                        label: t.name,
                        optionKey: Key('search-tag-option-${t.tagId}'),
                        leading: t.color != null && t.color!.isNotEmpty
                            ? TagColorDot(colorHex: t.color, size: 10)
                            : null,
                      ),
                  ],
                  onChanged: (picked) => setState(() {
                    _selectedTagIds
                      ..clear()
                      ..addAll(picked);
                  }),
                ),
                const SizedBox(height: 8),
              ],

              // Money range inputs
              Row(
                children: [
                  Text('金额：', style: theme.textTheme.bodyMedium),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _minMoneyController,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      decoration: isDesktop
                          ? InputDecoration(
                              hintText: '最低金额',
                              prefixText: '$baseCurrencySymbol ',
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 12,
                              ),
                            )
                          : InputDecoration(
                              hintText: '最低金额',
                              isDense: true,
                              prefixText: '$baseCurrencySymbol ',
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 8,
                              ),
                            ),
                      onChanged: (_) => setState(() {}),
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4),
                    child: Text('~'),
                  ),
                  Expanded(
                    child: TextField(
                      controller: _maxMoneyController,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      decoration: isDesktop
                          ? InputDecoration(
                              hintText: '最高金额',
                              prefixText: '$baseCurrencySymbol ',
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 12,
                              ),
                            )
                          : InputDecoration(
                              hintText: '最高金额',
                              isDense: true,
                              prefixText: '$baseCurrencySymbol ',
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 8,
                              ),
                            ),
                      onChanged: (_) => setState(() {}),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),

              // Reset button
              Align(
                alignment: Alignment.centerRight,
                child: TallySoftButton.icon(
                  key: const Key('search-reset-filters'),
                  compact: true,
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('重置筛选'),
                  onPressed: _resetFilters,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSummaryBar(
    BuildContext context,
    AsyncValue<IncomeExpense> summaryAsync, {
    required String baseCurrencySymbol,
  }) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final summary = summaryAsync.value ?? IncomeExpense.zero;

    return Card(
      key: const Key('search-summary-bar'),
      margin: const EdgeInsets.fromLTRB(16, 6, 16, 8),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      color: tallyCardColor(context),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyCardRadius),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        child: Row(
          children: [
            _summaryColumn(
              context,
              '支出',
              formatCurrencyMinor(summary.expense, baseCurrencySymbol),
              isDark ? Colors.red.shade300 : Colors.red.shade700,
              valueKey: const Key('search-summary-expense'),
            ),
            _summaryColumn(
              context,
              '收入',
              formatCurrencyMinor(summary.income, baseCurrencySymbol),
              isDark ? Colors.green.shade300 : Colors.green.shade700,
              valueKey: const Key('search-summary-income'),
            ),
            _summaryColumn(
              context,
              '结余',
              formatCurrencyMinor(summary.balance, baseCurrencySymbol),
              theme.textTheme.bodyMedium?.color,
              valueKey: const Key('search-summary-balance'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _summaryColumn(
    BuildContext context,
    String label,
    String formattedAmount,
    Color? color, {
    Key? valueKey,
  }) {
    final labelColor = Theme.of(context).colorScheme.onSurfaceVariant;
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(label, style: TextStyle(fontSize: 12, color: labelColor)),
            const SizedBox(height: 2),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                formattedAmount,
                key: valueKey,
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                  color: color,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildGroupedRecords(
    BuildContext context,
    List<LedgerRecord> records,
    List<RecordCategory> categories,
    List<Asset> assets, {
    required Map<int, String> bookNamesById,
    required Map<String, List<Tag>> recordTagsMap,
    required Map<int, String?> assetCurrenciesById,
    required RateTable rates,
    required String baseCurrencyCode,
    required String baseCurrencySymbol,
    required bool isCrossBook,
    required bool truncated,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final groups = groupRecordsByDay(records);
    final categoriesById = <int, RecordCategory>{
      for (final c in categories) c.id: c,
    };

    Widget tile(LedgerRecord r) {
      final label = recordLabel(r, categories, assets);
      final cat = r.recordCatId == noRef ? null : categoriesById[r.recordCatId];
      final parentCat = (cat != null && cat.parentCatId != noRef)
          ? categoriesById[cat.parentCatId]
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
          r.moneyMinor < BigInt.zero;

      final bookPrefix = isCrossBook ? bookNamesById[r.accountBookId] : null;
      final subtitleText = (bookPrefix != null && bookPrefix.isNotEmpty)
          ? (label.subtitle.isEmpty
                ? bookPrefix
                : '$bookPrefix · ${label.subtitle}')
          : label.subtitle;
      final recordTags = recordTagsMap[r.recordId] ?? const <Tag>[];

      Widget? subtitleWidget;
      if (subtitleText.isNotEmpty && recordTags.isEmpty) {
        subtitleWidget = Text(
          subtitleText,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        );
      } else if (subtitleText.isNotEmpty || recordTags.isNotEmpty) {
        subtitleWidget = Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (subtitleText.isNotEmpty)
              Text(
                subtitleText,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            for (final t in recordTags)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: scheme.secondaryContainer.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  '#${t.name}',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSecondaryContainer,
                  ),
                ),
              ),
          ],
        );
      }

      final currencyDisplay = resolveRecordSearchCurrencyDisplay(
        type: r.type,
        subType: r.subType,
        moneyMinor: r.moneyMinor,
        discountMinor: r.discountMinor,
        extraInfo: r.extraInfo,
        assetId: r.assetId,
        fromAssetId: r.fromAssetId,
        toAssetId: r.toAssetId,
        assetCurrenciesById: assetCurrenciesById,
        rates: rates,
        baseCode: baseCurrencyCode,
      );
      final amountStyle = TextStyle(
        color: r.type == RecordType.income
            ? (isDark ? Colors.green.shade300 : Colors.green.shade700)
            : null,
        fontWeight: FontWeight.w600,
        fontFeatures: const [FontFeature.tabularFigures()],
      );
      final Widget trailingWidget = currencyDisplay.showBaseEquivalent
          ? ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 148),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Text(
                      label.amount,
                      maxLines: 1,
                      softWrap: false,
                      style: amountStyle,
                    ),
                  ),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Text(
                      '≈ $baseCurrencySymbol${formatMinor(currencyDisplay.baseMinor)}',
                      key: Key('search-record-base-eq-${r.recordId}'),
                      maxLines: 1,
                      softWrap: false,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ),
            )
          : Text(label.amount, style: amountStyle);

      return ListTile(
        key: Key('search-record-${r.recordId}'),
        leading: RecordTypeIconAvatar(
          recordType: r.type,
          subType: r.subType,
          isRefund: isRefund,
          categoryName: catDisplayName,
          categoryIcon: cat?.icon,
          parentCategoryIcon: parentCat?.icon,
          categoryColor: catColor,
        ),
        title: Text(label.title),
        subtitle: subtitleWidget,
        trailing: trailingWidget,
        onTap: () => context.push('/record/${r.recordId}'),
      );
    }

    return <Widget>[
      for (var i = 0; i < groups.length; i++)
        () {
          final showSubtotal = !(truncated && i == groups.length - 1);
          final IncomeExpense? daySummary = showSubtotal
              ? aggregateIncomeExpense(
                  groups[i].records.map(
                    (r) => statEntryWithRateFallback(
                      type: r.type,
                      subType: r.subType,
                      moneyMinor: r.moneyMinor,
                      discountMinor: r.discountMinor,
                      extraInfo: r.extraInfo,
                      relInfo: r.relInfo,
                      installment: r.installment,
                      excludeExIn: r.excludeExIn,
                      excludeBudget: r.excludeBudget,
                      assetId: r.assetId,
                      fromAssetId: r.fromAssetId,
                      toAssetId: r.toAssetId,
                      assetCurrenciesById: assetCurrenciesById,
                      rates: rates,
                      baseCode: baseCurrencyCode,
                    ),
                  ),
                  target: baseCurrencyCode,
                )
              : null;
          return TallyDailyRecordCard(
            day: groups[i].day,
            records: groups[i].records,
            // A paginated result may cut the oldest day short; never show a
            // partial subtotal for it.
            showSubtotal: showSubtotal,
            summaryOverride: daySummary,
            currencySymbol: baseCurrencySymbol,
            children: [for (final r in groups[i].records) tile(r)],
          );
        }(),
    ];
  }
}
