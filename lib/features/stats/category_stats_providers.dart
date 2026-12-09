import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../data/repo/category_stats_queries.dart';
import '../../data/repo/ledger_queries.dart' show statEntryOf;
import '../../domain/rules/billing_period.dart';
import '../../domain/rules/category_stats.dart';
import '../../domain/rules/income_expense.dart';
import '../../domain/rules/tag_stats.dart';
import 'tag_stats_providers.dart' show tagStatMetaOf;

/// Database queries for category statistics.
final categoryStatsQueriesProvider = FutureProvider<CategoryStatsQueries>((
  ref,
) async {
  final db = await ref.watch(databaseProvider.future);
  return CategoryStatsQueries(db);
});

/// Dimension notifier (Expense / Income).
final class CategoryStatsDimensionNotifier extends Notifier<StatDimension> {
  @override
  StatDimension build() => StatDimension.expense;
  void setDimension(StatDimension dim) => state = dim;
  void toggle() => state = state == StatDimension.expense
      ? StatDimension.income
      : StatDimension.expense;
}

final categoryStatsDimensionProvider =
    NotifierProvider<CategoryStatsDimensionNotifier, StatDimension>(
      CategoryStatsDimensionNotifier.new,
    );

/// Alias for period mode granularity (`month` / `year` / `custom`).
typedef CategoryStatsPeriodMode = StatRangeKind;

/// Granularity notifier (Month / Year / Custom).
final class CategoryStatsRangeKindNotifier extends Notifier<StatRangeKind> {
  @override
  StatRangeKind build() => StatRangeKind.month;
  void setRangeKind(StatRangeKind kind) => state = kind;
}

final categoryStatsRangeKindProvider =
    NotifierProvider<CategoryStatsRangeKindNotifier, StatRangeKind>(
      CategoryStatsRangeKindNotifier.new,
    );

final categoryStatsPeriodModeProvider = categoryStatsRangeKindProvider;

/// Period offset from current month or year.
final class CategoryStatsOffsetNotifier extends Notifier<int> {
  @override
  int build() => 0;
  void previous() => state = state - 1;
  void next() => state = state + 1;
  void reset() => state = 0;
  void setOffset(int offset) => state = offset;
}

final categoryStatsOffsetProvider =
    NotifierProvider<CategoryStatsOffsetNotifier, int>(
      CategoryStatsOffsetNotifier.new,
    );

/// Custom date range selection.
final class CategoryStatsCustomRangeNotifier
    extends Notifier<(DateTime, DateTime)?> {
  @override
  (DateTime, DateTime)? build() => null;
  void setRange(DateTime start, DateTime end) => state = (start, end);
  void clear() => state = null;
}

final categoryStatsCustomRangeProvider =
    NotifierProvider<CategoryStatsCustomRangeNotifier, (DateTime, DateTime)?>(
      CategoryStatsCustomRangeNotifier.new,
    );

/// View mode notifier: false = 一级汇总, true = 二级平铺 (docs/modules/category-stats.md R5).
final class CategoryStatsFlattenNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void toggle() => state = !state;
  void setFlatten(bool flatten) => state = flatten;
}

final categoryStatsFlattenProvider =
    NotifierProvider<CategoryStatsFlattenNotifier, bool>(
      CategoryStatsFlattenNotifier.new,
    );

/// Outlier smoothing mode (Tukey IQR).
final class CategoryStatsOutlierSmoothingNotifier
    extends Notifier<OutlierSmoothing> {
  @override
  OutlierSmoothing build() => OutlierSmoothing.none;
  void setMode(OutlierSmoothing mode) => state = mode;
  void toggle() => state = state == OutlierSmoothing.none
      ? OutlierSmoothing.primary
      : OutlierSmoothing.none;
}

final categoryStatsOutlierSmoothingProvider =
    NotifierProvider<CategoryStatsOutlierSmoothingNotifier, OutlierSmoothing>(
      CategoryStatsOutlierSmoothingNotifier.new,
    );

/// Extra filter criteria (books, accounts, categories, tags, budget flag).
final class FilterConfigState {
  const FilterConfigState({
    this.selectedBookIds,
    this.selectedCategoryIds,
    this.categoryFilterMode = CategoryFilterMode.includeSelected,
    this.selectedAssetIds,
    this.selectedTagIds,
    this.includeExcludeBudget = true,
  });

  final List<int>? selectedBookIds;
  final Set<int>? selectedCategoryIds;
  final CategoryFilterMode categoryFilterMode;
  final Set<int>? selectedAssetIds;
  final Set<String>? selectedTagIds;
  final bool includeExcludeBudget;

  FilterConfigState copyWith({
    List<int>? selectedBookIds,
    bool clearBookIds = false,
    Set<int>? selectedCategoryIds,
    bool clearCategoryIds = false,
    CategoryFilterMode? categoryFilterMode,
    Set<int>? selectedAssetIds,
    bool clearAssetIds = false,
    Set<String>? selectedTagIds,
    bool clearTagIds = false,
    bool? includeExcludeBudget,
  }) {
    return FilterConfigState(
      selectedBookIds: clearBookIds
          ? null
          : (selectedBookIds ?? this.selectedBookIds),
      selectedCategoryIds: clearCategoryIds
          ? null
          : (selectedCategoryIds ?? this.selectedCategoryIds),
      categoryFilterMode: categoryFilterMode ?? this.categoryFilterMode,
      selectedAssetIds: clearAssetIds
          ? null
          : (selectedAssetIds ?? this.selectedAssetIds),
      selectedTagIds: clearTagIds
          ? null
          : (selectedTagIds ?? this.selectedTagIds),
      includeExcludeBudget: includeExcludeBudget ?? this.includeExcludeBudget,
    );
  }
}

final class CategoryStatsFilterConfigNotifier
    extends Notifier<FilterConfigState> {
  @override
  FilterConfigState build() => const FilterConfigState();

  void update(FilterConfigState newState) => state = newState;
  void reset() => state = const FilterConfigState();

  void toggleIncludeExcludeBudget() =>
      state = state.copyWith(includeExcludeBudget: !state.includeExcludeBudget);
}

final categoryStatsFilterConfigProvider =
    NotifierProvider<CategoryStatsFilterConfigNotifier, FilterConfigState>(
      CategoryStatsFilterConfigNotifier.new,
    );

/// Active billing period for the current range kind and offset.
final categoryStatsActivePeriodProvider = FutureProvider<BillingPeriod>((
  ref,
) async {
  final book = await ref.watch(currentBookProvider.future);
  final startDay = book?.startDay ?? 1;
  final rangeKind = ref.watch(categoryStatsRangeKindProvider);
  final offset = ref.watch(categoryStatsOffsetProvider);
  final customRange = ref.watch(categoryStatsCustomRangeProvider);

  final now = DateTime.now();

  switch (rangeKind) {
    case StatRangeKind.month:
      final currentMonthPeriod = BillingPeriod.containing(now, startDay);
      return BillingPeriod.starting(
        currentMonthPeriod.year,
        currentMonthPeriod.month + offset,
        startDay,
      );
    case StatRangeKind.year:
      final currentYearPeriod = BillingPeriod.containingYear(now, startDay);
      return BillingPeriod.year(currentYearPeriod.year + offset, startDay);
    case StatRangeKind.custom:
      if (customRange != null) {
        return BillingPeriod.custom(customRange.$1, customRange.$2);
      }
      return BillingPeriod.containing(now, startDay);
  }
});

/// Combined [AnalyzeFilter] for current query.
final categoryStatsAnalyzeFilterProvider = FutureProvider<AnalyzeFilter>((
  ref,
) async {
  final currentBookId = await ref.watch(currentBookIdProvider.future);
  final period = await ref.watch(categoryStatsActivePeriodProvider.future);
  final dimension = ref.watch(categoryStatsDimensionProvider);
  final rangeKind = ref.watch(categoryStatsRangeKindProvider);
  final smoothing = ref.watch(categoryStatsOutlierSmoothingProvider);
  final config = ref.watch(categoryStatsFilterConfigProvider);

  final bookIds = config.selectedBookIds ?? [currentBookId];

  return AnalyzeFilter(
    bookIds: bookIds,
    startMs: period.startMs,
    endMs: period.endMs,
    categoryIds: config.selectedCategoryIds,
    categoryFilterMode: config.categoryFilterMode,
    assetIds: config.selectedAssetIds,
    tagIds: config.selectedTagIds,
    includeExcludeBudget: config.includeExcludeBudget,
    dimension: dimension,
    rangeKind: rangeKind,
    outlierSmoothing: smoothing,
  );
});

/// Previous comparable period for period-over-period comparison.
final categoryStatsPreviousPeriodProvider = FutureProvider<BillingPeriod>((
  ref,
) async {
  final period = await ref.watch(categoryStatsActivePeriodProvider.future);
  final book = await ref.watch(currentBookProvider.future);
  final startDay = book?.startDay ?? 1;
  final rangeKind = ref.watch(categoryStatsRangeKindProvider);

  switch (rangeKind) {
    case StatRangeKind.month:
      return period.previous(startDay);
    case StatRangeKind.year:
      return period.previousYear(startDay);
    case StatRangeKind.custom:
      final duration = period.end.difference(period.start);
      final prevEnd = period.start.subtract(const Duration(milliseconds: 1));
      final prevStart = prevEnd.subtract(duration);
      return BillingPeriod.custom(prevStart, prevEnd);
  }
});

/// Stream of current records matching [categoryStatsAnalyzeFilterProvider].
final categoryStatsRecordsProvider = StreamProvider<List<LedgerRecord>>((
  ref,
) async* {
  final q = await ref.watch(categoryStatsQueriesProvider.future);
  final filter = await ref.watch(categoryStatsAnalyzeFilterProvider.future);
  yield* q.watchRecords(filter);
});

/// Stream of previous period records for period-over-period comparison.
final categoryStatsPreviousPeriodRecordsProvider =
    StreamProvider<List<LedgerRecord>>((ref) async* {
      final q = await ref.watch(categoryStatsQueriesProvider.future);
      final currentFilter = await ref.watch(
        categoryStatsAnalyzeFilterProvider.future,
      );
      final prevPeriod = await ref.watch(
        categoryStatsPreviousPeriodProvider.future,
      );

      final prevFilter = currentFilter.copyWith(
        startMs: prevPeriod.startMs,
        endMs: prevPeriod.endMs,
      );
      yield* q.watchRecords(prevFilter);
    });

/// Stream of categories for the selected book IDs.
final categoryStatsCategoriesProvider = StreamProvider<Map<int, CategoryMeta>>((
  ref,
) async* {
  final q = await ref.watch(categoryStatsQueriesProvider.future);
  final filter = await ref.watch(categoryStatsAnalyzeFilterProvider.future);

  yield* q.watchCategories(filter.bookIds).map((list) {
    final map = <int, CategoryMeta>{};
    for (final c in list) {
      map[c.id] = categoryMetaOf(c);
    }
    return map;
  });
});

/// Complete aggregated category statistics result.
final categoryStatsResultProvider = Provider<AsyncValue<CategoryStatsResult>>((
  ref,
) {
  final filterAsync = ref.watch(categoryStatsAnalyzeFilterProvider);
  final periodAsync = ref.watch(categoryStatsActivePeriodProvider);
  final recordsAsync = ref.watch(categoryStatsRecordsProvider);
  final prevRecordsAsync = ref.watch(
    categoryStatsPreviousPeriodRecordsProvider,
  );
  final categoriesAsync = ref.watch(categoryStatsCategoriesProvider);

  if (filterAsync.isLoading ||
      periodAsync.isLoading ||
      recordsAsync.isLoading ||
      categoriesAsync.isLoading) {
    return const AsyncValue.loading();
  }

  if (filterAsync.hasError) {
    return AsyncValue.error(filterAsync.error!, filterAsync.stackTrace!);
  }
  if (periodAsync.hasError) {
    return AsyncValue.error(periodAsync.error!, periodAsync.stackTrace!);
  }
  if (recordsAsync.hasError) {
    return AsyncValue.error(recordsAsync.error!, recordsAsync.stackTrace!);
  }
  if (categoriesAsync.hasError) {
    return AsyncValue.error(
      categoriesAsync.error!,
      categoriesAsync.stackTrace!,
    );
  }

  final filter = filterAsync.value!;
  final period = periodAsync.value!;
  final records = recordsAsync.value!;
  final categories = categoriesAsync.value!;
  final prevRecords = prevRecordsAsync.value ?? const [];

  final entries = records.map((r) => categoryStatEntryOf(r)).toList();
  final prevEntries = prevRecords.map((r) => categoryStatEntryOf(r)).toList();

  final result = aggregateCategoryStats(
    entries: entries,
    categories: categories,
    period: period,
    dimension: filter.dimension,
    rangeKind: filter.rangeKind,
    includeExcludeBudget: filter.includeExcludeBudget,
    outlierSmoothing: filter.outlierSmoothing,
    lastPeriodEntries: prevEntries,
  );

  return AsyncValue.data(result);
});

// ---------------------------------------------------------------------------
// Stats Hub (/stats) Interactive Period & Dimension Providers
// ---------------------------------------------------------------------------

/// Period granularity for the interactive Stats Hub (`month` or `year`).
final class StatsHubGranularityNotifier extends Notifier<StatRangeKind> {
  @override
  StatRangeKind build() => StatRangeKind.month;

  void setGranularity(StatRangeKind kind) {
    state = kind == StatRangeKind.year
        ? StatRangeKind.year
        : StatRangeKind.month;
  }
}

final statsHubGranularityProvider =
    NotifierProvider<StatsHubGranularityNotifier, StatRangeKind>(
      StatsHubGranularityNotifier.new,
    );

/// Period offset from the current billing month or year on `StatsPage`.
final class StatsHubOffsetNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void previous() => state = state - 1;
  void next() => state = state + 1;
  void reset() => state = 0;
  void setOffset(int offset) => state = offset;
}

final statsHubOffsetProvider = NotifierProvider<StatsHubOffsetNotifier, int>(
  StatsHubOffsetNotifier.new,
);

/// Active dimension (`expense` or `income`) on `StatsPage`.
final class StatsHubDimensionNotifier extends Notifier<StatDimension> {
  @override
  StatDimension build() => StatDimension.expense;

  void setDimension(StatDimension dimension) => state = dimension;
  void toggle() => state = state == StatDimension.expense
      ? StatDimension.income
      : StatDimension.expense;
}

final statsHubDimensionProvider =
    NotifierProvider<StatsHubDimensionNotifier, StatDimension>(
      StatsHubDimensionNotifier.new,
    );

/// Base currency code for Stats Hub conversions (defaults to `'CNY'`).
final statsHubBaseCurrencyProvider = Provider<String>((ref) {
  final currencies = ref.watch(currenciesProvider).value ?? const <Currency>[];
  for (final c in currencies) {
    if (c.anchorCode.trim().isNotEmpty) {
      return c.anchorCode.trim().toUpperCase();
    }
  }
  return 'CNY';
});

/// Active billing period for `StatsPage` (month or year, respecting `startDay`).
final statsHubActivePeriodProvider = FutureProvider<BillingPeriod>((ref) async {
  final book = await ref.watch(currentBookProvider.future);
  final startDay = book?.startDay ?? 1;
  final granularity = ref.watch(statsHubGranularityProvider);
  final offset = ref.watch(statsHubOffsetProvider);
  final now = DateTime.now();

  if (granularity == StatRangeKind.year) {
    final curYear = BillingPeriod.containingYear(now, startDay);
    return BillingPeriod.year(curYear.year + offset, startDay);
  }
  final curMonth = BillingPeriod.containing(now, startDay);
  return BillingPeriod.starting(
    curMonth.year,
    curMonth.month + offset,
    startDay,
  );
});

/// Previous comparable period for `StatsPage` period-over-period comparison.
final statsHubPreviousPeriodProvider = FutureProvider<BillingPeriod>((
  ref,
) async {
  final period = await ref.watch(statsHubActivePeriodProvider.future);
  final book = await ref.watch(currentBookProvider.future);
  final startDay = book?.startDay ?? 1;
  final granularity = ref.watch(statsHubGranularityProvider);
  if (granularity == StatRangeKind.year) {
    return period.previousYear(startDay);
  }
  return period.previous(startDay);
});

final _statsHubCategoryFilterProvider = FutureProvider<AnalyzeFilter>((
  ref,
) async {
  final currentBookId = await ref.watch(currentBookIdProvider.future);
  final period = await ref.watch(statsHubActivePeriodProvider.future);
  final granularity = ref.watch(statsHubGranularityProvider);

  return AnalyzeFilter(
    bookIds: [currentBookId],
    startMs: period.startMs,
    endMs: period.endMs,
    includeExcludeBudget: true,
    dimension: StatDimension.expense,
    rangeKind: granularity,
    outlierSmoothing: OutlierSmoothing.none,
  );
});

final _statsHubCategoryRecordsProvider = StreamProvider<List<LedgerRecord>>((
  ref,
) async* {
  final q = await ref.watch(categoryStatsQueriesProvider.future);
  final filter = await ref.watch(_statsHubCategoryFilterProvider.future);
  yield* q.watchRecords(filter);
});

final _statsHubPrevRecordsProvider = StreamProvider<List<LedgerRecord>>((
  ref,
) async* {
  final q = await ref.watch(categoryStatsQueriesProvider.future);
  final filter = await ref.watch(_statsHubCategoryFilterProvider.future);
  final prevPeriod = await ref.watch(statsHubPreviousPeriodProvider.future);
  yield* q.watchRecords(
    filter.copyWith(startMs: prevPeriod.startMs, endMs: prevPeriod.endMs),
  );
});

final _statsHubCategoryMetasProvider = StreamProvider<Map<int, CategoryMeta>>((
  ref,
) async* {
  final q = await ref.watch(categoryStatsQueriesProvider.future);
  final currentBookId = await ref.watch(currentBookIdProvider.future);
  yield* q.watchCategories([currentBookId]).map((list) {
    final map = <int, CategoryMeta>{};
    for (final c in list) {
      map[c.id] = categoryMetaOf(c);
    }
    return map;
  });
});

final _statsHubTagsProvider = StreamProvider<List<Tag>>((ref) async* {
  final db = await ref.watch(databaseProvider.future);
  yield* (db.select(db.tags)..orderBy([
        (t) => OrderingTerm.asc(t.sort),
        (t) => OrderingTerm.asc(t.name),
      ]))
      .watch();
});

final _statsHubRecordTagIdsProvider = StreamProvider<Map<String, List<String>>>(
  (ref) async* {
    final db = await ref.watch(databaseProvider.future);
    final bookId = await ref.watch(currentBookIdProvider.future);
    final period = await ref.watch(statsHubActivePeriodProvider.future);

    final joined =
        db.select(db.tagRecords).join([
          innerJoin(
            db.records,
            db.records.recordId.equalsExp(db.tagRecords.recordId),
            useColumns: false,
          ),
        ])..where(
          db.records.accountBookId.equals(bookId) &
              db.records.recordTime.isBetweenValues(
                period.startMs,
                period.endMs,
              ) &
              db.records.type.equals(15).not(),
        );

    await for (final rows in joined.watch()) {
      final map = <String, List<String>>{};
      for (final row in rows) {
        final tr = row.readTable(db.tagRecords);
        map.putIfAbsent(tr.recordId, () => <String>[]).add(tr.tagId);
      }
      yield map;
    }
  },
);

/// Interactive category statistics overview for `StatsPage`, reacting to
/// [statsHubGranularityProvider], [statsHubOffsetProvider], and
/// [statsHubDimensionProvider] while staying isolated from subpage drawer filters.
final statsHubCategoryOverviewProvider =
    Provider<AsyncValue<CategoryStatsResult>>((ref) {
      final filterAsync = ref.watch(_statsHubCategoryFilterProvider);
      final periodAsync = ref.watch(statsHubActivePeriodProvider);
      final recordsAsync = ref.watch(_statsHubCategoryRecordsProvider);
      final prevRecordsAsync = ref.watch(_statsHubPrevRecordsProvider);
      final categoriesAsync = ref.watch(_statsHubCategoryMetasProvider);
      final dimension = ref.watch(statsHubDimensionProvider);
      final targetCurrency = ref.watch(statsHubBaseCurrencyProvider);

      if (filterAsync.isLoading ||
          periodAsync.isLoading ||
          recordsAsync.isLoading ||
          categoriesAsync.isLoading) {
        return const AsyncValue.loading();
      }

      if (filterAsync.hasError) {
        return AsyncValue.error(filterAsync.error!, filterAsync.stackTrace!);
      }
      if (periodAsync.hasError) {
        return AsyncValue.error(periodAsync.error!, periodAsync.stackTrace!);
      }
      if (recordsAsync.hasError) {
        return AsyncValue.error(recordsAsync.error!, recordsAsync.stackTrace!);
      }
      if (categoriesAsync.hasError) {
        return AsyncValue.error(
          categoriesAsync.error!,
          categoriesAsync.stackTrace!,
        );
      }

      final filter = filterAsync.value!;
      final period = periodAsync.value!;
      final records = recordsAsync.value!;
      final prevRecords = prevRecordsAsync.value ?? const <LedgerRecord>[];
      final categories = categoriesAsync.value!;
      final entries = records.map((r) => categoryStatEntryOf(r)).toList();
      final prevEntries = prevRecords
          .map((r) => categoryStatEntryOf(r))
          .toList();

      final result = aggregateCategoryStats(
        entries: entries,
        categories: categories,
        period: period,
        dimension: dimension,
        rangeKind: filter.rangeKind,
        includeExcludeBudget: true,
        outlierSmoothing: OutlierSmoothing.none,
        targetCurrency: targetCurrency,
        lastPeriodEntries: prevEntries,
      );

      return AsyncValue.data(result);
    });

/// Full income/expense/balance summary for the active `StatsPage` period.
final statsHubSummaryProvider = Provider<AsyncValue<IncomeExpense>>((ref) {
  final recordsAsync = ref.watch(_statsHubCategoryRecordsProvider);
  final targetCurrency = ref.watch(statsHubBaseCurrencyProvider);

  if (recordsAsync.isLoading) return const AsyncValue.loading();
  if (recordsAsync.hasError) {
    return AsyncValue.error(recordsAsync.error!, recordsAsync.stackTrace!);
  }
  final records = recordsAsync.value!;
  return AsyncValue.data(
    aggregateIncomeExpense(records.map(statEntryOf), target: targetCurrency),
  );
});

/// Ranked top single bills (up to 20) for the active `StatsPage` period & dimension.
final statsHubTopBillsProvider = Provider<AsyncValue<List<RankedPeriodBill>>>((
  ref,
) {
  final catAsync = ref.watch(statsHubCategoryOverviewProvider);
  return catAsync.whenData(
    (result) => rankTopPeriodBills(
      result.bills,
      headerTotalMinor: result.headerTotalMinor,
      limit: 20,
    ),
  );
});

/// Account income/expense distribution ranking for the active `StatsPage` period & dimension.
final statsHubAccountRankingProvider =
    Provider<AsyncValue<AccountStatsRankingResult>>((ref) {
      final recordsAsync = ref.watch(_statsHubCategoryRecordsProvider);
      final assetsAsync = ref.watch(assetsProvider);
      final ratesAsync = ref.watch(rateTableProvider);
      final dimension = ref.watch(statsHubDimensionProvider);
      final targetCurrency = ref.watch(statsHubBaseCurrencyProvider);

      if (recordsAsync.isLoading || assetsAsync.isLoading) {
        return const AsyncValue.loading();
      }
      if (recordsAsync.hasError) {
        return AsyncValue.error(recordsAsync.error!, recordsAsync.stackTrace!);
      }
      if (assetsAsync.hasError) {
        return AsyncValue.error(assetsAsync.error!, assetsAsync.stackTrace!);
      }

      final records = recordsAsync.value!;
      final assets = assetsAsync.value!;
      final assetMap = <int, AccountStatMeta>{
        for (final a in assets)
          a.id: AccountStatMeta(
            id: a.id,
            name: a.name,
            icon: a.icon,
            colorFill: a.color,
            type: a.type,
            subType: a.subType,
            currency: a.currency,
          ),
      };
      final entries = records.map((r) => categoryStatEntryOf(r)).toList();

      return AsyncValue.data(
        computeAccountStatsRanking(
          entries: entries,
          dimension: dimension,
          assets: assetMap,
          targetCurrency: targetCurrency,
          rates: ratesAsync.value,
        ),
      );
    });

/// Tag rankings linked to the active `StatsPage` month/year period and expense/income dimension.
final statsHubLinkedTagRankingsProvider =
    Provider<AsyncValue<TagRankingsResult>>((ref) {
      final recordsAsync = ref.watch(_statsHubCategoryRecordsProvider);
      final tagLinksAsync = ref.watch(_statsHubRecordTagIdsProvider);
      final tagsAsync = ref.watch(_statsHubTagsProvider);
      final dimension = ref.watch(statsHubDimensionProvider);
      final targetCurrency = ref.watch(statsHubBaseCurrencyProvider);

      if (recordsAsync.isLoading ||
          tagLinksAsync.isLoading ||
          tagsAsync.isLoading) {
        return const AsyncValue.loading();
      }
      if (recordsAsync.hasError) {
        return AsyncValue.error(recordsAsync.error!, recordsAsync.stackTrace!);
      }
      if (tagLinksAsync.hasError) {
        return AsyncValue.error(
          tagLinksAsync.error!,
          tagLinksAsync.stackTrace!,
        );
      }
      if (tagsAsync.hasError) {
        return AsyncValue.error(tagsAsync.error!, tagsAsync.stackTrace!);
      }

      final recordTagIds = tagLinksAsync.value!;
      final tagMetas = tagsAsync.value!.map(tagStatMetaOf).toList();
      final entries = recordsAsync.value!
          .map(
            (r) => categoryStatEntryOf(
              r,
              tagIds: recordTagIds[r.recordId] ?? const <String>[],
            ),
          )
          .toList();

      return AsyncValue.data(
        computeTagRankings(
          entries: entries,
          recordTagIds: recordTagIds,
          tags: tagMetas,
          bucket: StatBucket.fromStatDimension(dimension),
          targetCurrency: targetCurrency,
        ),
      );
    });
