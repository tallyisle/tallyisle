import 'package:drift/drift.dart';

import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show RateTable;
import '../../domain/rules/income_expense.dart';
import '../../domain/rules/search_filter_rules.dart';
import '../db/database.dart';

/// Escapes special pattern characters (`\`, `%`, `_`) for SQLite `LIKE ... ESCAPE '\'`.
String escapeSqlLike(String input) {
  return input
      .replaceAll(r'\', r'\\')
      .replaceAll('%', r'\%')
      .replaceAll('_', r'\_');
}

/// Filter criteria for bill search (docs/modules/stats-overview-and-search.md R3, R4).
final class SearchFilter {
  const SearchFilter({
    this.bookId,
    this.bookIds,
    this.startMs,
    this.endMs,
    this.type,
    this.categoryIds,
    this.assetId,
    this.tagIds,
    this.keyword,
    this.minMoneyMinor,
    this.maxMoneyMinor,
    this.limit = 50,
    this.offset = 0,
  });

  /// Optional single account book ID (backward-compatible shorthand).
  /// Ignored when [bookIds] is non-null; when both [bookId] and [bookIds] are
  /// `null`, the query spans all account books.
  final int? bookId;

  /// Optional set of account book IDs. When non-null, matches
  /// `account_book_id IN (bookIds)` (an empty set matches no records).
  final Set<int>? bookIds;
  final int? startMs;
  final int? endMs;

  /// Optional record type: e.g. [RecordType.expense], [RecordType.income],
  /// [RecordType.transfer]. Null means all records (except internal type 15).
  final int? type;

  /// Optional set of category IDs to filter.
  final Set<int>? categoryIds;

  /// Optional asset ID. Matches `asset_id`, `from_asset_id`, or `to_asset_id`.
  final int? assetId;

  /// Optional set of tag IDs. Matches records carrying at least one selected tag.
  final Set<String>? tagIds;

  /// Keyword to match against `remark` via `LIKE`.
  final String? keyword;

  /// Minimum amount in minor units (int64 cents).
  final BigInt? minMoneyMinor;

  /// Maximum amount in minor units (int64 cents).
  final BigInt? maxMoneyMinor;

  /// Page size limit.
  final int? limit;

  /// Page offset.
  final int? offset;

  /// Whether any non-keyword advanced filter criterion is active.
  bool get hasAdvancedFilters =>
      startMs != null ||
      endMs != null ||
      type != null ||
      (categoryIds != null && categoryIds!.isNotEmpty) ||
      (assetId != null && assetId != noRef) ||
      (tagIds != null && tagIds!.isNotEmpty) ||
      minMoneyMinor != null ||
      maxMoneyMinor != null;

  SearchFilter copyWith({
    int? bookId,
    bool clearBookId = false,
    Set<int>? bookIds,
    bool clearBookIds = false,
    int? startMs,
    bool clearStartMs = false,
    int? endMs,
    bool clearEndMs = false,
    int? type,
    bool clearType = false,
    Set<int>? categoryIds,
    bool clearCategoryIds = false,
    int? assetId,
    bool clearAssetId = false,
    Set<String>? tagIds,
    bool clearTagIds = false,
    String? keyword,
    bool clearKeyword = false,
    BigInt? minMoneyMinor,
    bool clearMinMoney = false,
    BigInt? maxMoneyMinor,
    bool clearMaxMoney = false,
    int? limit,
    int? offset,
  }) {
    return SearchFilter(
      bookId: clearBookId ? null : (bookId ?? this.bookId),
      bookIds: clearBookIds ? null : (bookIds ?? this.bookIds),
      startMs: clearStartMs ? null : (startMs ?? this.startMs),
      endMs: clearEndMs ? null : (endMs ?? this.endMs),
      type: clearType ? null : (type ?? this.type),
      categoryIds: clearCategoryIds ? null : (categoryIds ?? this.categoryIds),
      assetId: clearAssetId ? null : (assetId ?? this.assetId),
      tagIds: clearTagIds ? null : (tagIds ?? this.tagIds),
      keyword: clearKeyword ? null : (keyword ?? this.keyword),
      minMoneyMinor: clearMinMoney
          ? null
          : (minMoneyMinor ?? this.minMoneyMinor),
      maxMoneyMinor: clearMaxMoney
          ? null
          : (maxMoneyMinor ?? this.maxMoneyMinor),
      limit: limit ?? this.limit,
      offset: offset ?? this.offset,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SearchFilter &&
          runtimeType == other.runtimeType &&
          bookId == other.bookId &&
          _setEquals(bookIds, other.bookIds) &&
          startMs == other.startMs &&
          endMs == other.endMs &&
          type == other.type &&
          _setEquals(categoryIds, other.categoryIds) &&
          assetId == other.assetId &&
          _setEquals(tagIds, other.tagIds) &&
          keyword == other.keyword &&
          minMoneyMinor == other.minMoneyMinor &&
          maxMoneyMinor == other.maxMoneyMinor &&
          limit == other.limit &&
          offset == other.offset;

  @override
  int get hashCode => Object.hash(
    bookId,
    bookIds == null ? null : Object.hashAllUnordered(bookIds!),
    startMs,
    endMs,
    type,
    categoryIds == null ? null : Object.hashAllUnordered(categoryIds!),
    assetId,
    tagIds == null ? null : Object.hashAllUnordered(tagIds!),
    keyword,
    minMoneyMinor,
    maxMoneyMinor,
    limit,
    offset,
  );

  static bool _setEquals<E>(Set<E>? a, Set<E>? b) {
    if (a == null) return b == null;
    if (b == null || a.length != b.length) return false;
    return a.containsAll(b);
  }
}

/// Search and filter queries for ledger records (docs/modules/stats-overview-and-search.md R3, R4).
final class SearchQueries {
  SearchQueries(this.db);
  final AppDatabase db;

  SimpleSelectStatement<$RecordsTable, LedgerRecord> _buildQuery(
    SearchFilter filter, {
    bool applyPagination = true,
  }) {
    final query = db.select(db.records);
    query.where((t) {
      Expression<bool> predicate = t.type.equals(15).not();
      if (filter.bookIds != null) {
        if (filter.bookIds!.isEmpty) {
          predicate = predicate & const Constant(false);
        } else {
          predicate = predicate & t.accountBookId.isIn(filter.bookIds!);
        }
      } else if (filter.bookId != null) {
        predicate = predicate & t.accountBookId.equals(filter.bookId!);
      }

      if (filter.startMs != null) {
        predicate =
            predicate & t.recordTime.isBiggerOrEqualValue(filter.startMs!);
      }
      if (filter.endMs != null) {
        predicate =
            predicate & t.recordTime.isSmallerOrEqualValue(filter.endMs!);
      }
      if (filter.type != null) {
        predicate = predicate & t.type.equals(filter.type!);
      }
      if (filter.categoryIds != null && filter.categoryIds!.isNotEmpty) {
        // docs/modules/stats-overview-and-search.md R3: Match selected categories AND any of their subcategories.
        predicate =
            predicate &
            (t.recordCatId.isIn(filter.categoryIds!) |
                existsQuery(
                  db.select(db.recordCategories)..where(
                    (c) =>
                        c.id.equalsExp(t.recordCatId) &
                        c.parentCatId.isIn(filter.categoryIds!),
                  ),
                ));
      }
      if (filter.assetId != null && filter.assetId != noRef) {
        predicate =
            predicate &
            (t.assetId.equals(filter.assetId!) |
                t.fromAssetId.equals(filter.assetId!) |
                t.toAssetId.equals(filter.assetId!));
      }
      if (filter.tagIds != null && filter.tagIds!.isNotEmpty) {
        predicate =
            predicate &
            existsQuery(
              db.select(db.tagRecords)..where(
                (tr) =>
                    tr.recordId.equalsExp(t.recordId) &
                    tr.tagId.isIn(filter.tagIds!),
              ),
            );
      }
      if (filter.keyword != null && filter.keyword!.trim().isNotEmpty) {
        final escaped = escapeSqlLike(filter.keyword!.trim());
        predicate = predicate & t.remark.like('%$escaped%', escapeChar: r'\');
      }
      return predicate;
    });

    query.orderBy([
      (t) => OrderingTerm.desc(t.recordTime),
      (t) => OrderingTerm.desc(t.createDate),
      (t) => OrderingTerm.desc(t.recordId),
    ]);

    final hasAmountFilter =
        filter.minMoneyMinor != null || filter.maxMoneyMinor != null;
    if (applyPagination && !hasAmountFilter && filter.limit != null) {
      query.limit(filter.limit!, offset: filter.offset ?? 0);
    }

    return query;
  }

  Future<
    ({Map<int, String?> assetCurrencies, RateTable rates, String baseCode})
  >
  _loadCurrencyContext() async {
    final assets = await db.select(db.assets).get();
    final currencies = await db.select(db.currencies).get();
    final baseCode = resolveSearchBaseCurrencyCode([
      for (final c in currencies)
        (code: c.code, symbol: c.symbol, anchorCode: c.anchorCode),
    ]);
    final rates = RateTable.usable([
      for (final c in currencies) (code: c.code, rateToAnchor: c.rateToAnchor),
    ], base: baseCode);
    final assetCurrencies = <int, String?>{
      for (final a in assets) a.id: a.currency,
    };
    return (assetCurrencies: assetCurrencies, rates: rates, baseCode: baseCode);
  }

  Future<List<LedgerRecord>> _applyAmountFilterAndPagination(
    List<LedgerRecord> rows,
    SearchFilter filter, {
    required bool paginate,
  }) async {
    final minM = filter.minMoneyMinor;
    final maxM = filter.maxMoneyMinor;
    if (minM == null && maxM == null) {
      return rows;
    }
    if (rows.isEmpty) return const <LedgerRecord>[];

    final ctx = await _loadCurrencyContext();

    final matched = <LedgerRecord>[];
    for (final r in rows) {
      final absBase = resolveRecordSearchCurrencyDisplay(
        type: r.type,
        subType: r.subType,
        moneyMinor: r.moneyMinor,
        discountMinor: r.discountMinor,
        extraInfo: r.extraInfo,
        assetId: r.assetId,
        fromAssetId: r.fromAssetId,
        toAssetId: r.toAssetId,
        assetCurrenciesById: ctx.assetCurrencies,
        rates: ctx.rates,
        baseCode: ctx.baseCode,
      ).baseMinor;
      if (minM != null && absBase < minM) continue;
      if (maxM != null && absBase > maxM) continue;
      matched.add(r);
    }

    if (!paginate || filter.limit == null) {
      return matched;
    }
    final start = (filter.offset ?? 0).clamp(0, matched.length);
    final end = (start + filter.limit!).clamp(0, matched.length);
    return matched.sublist(start, end);
  }

  /// Watch paginated records matching [filter].
  Stream<List<LedgerRecord>> watchRecords(
    SearchFilter filter, {
    bool paginate = true,
  }) {
    if (filter.minMoneyMinor == null && filter.maxMoneyMinor == null) {
      return _buildQuery(filter, applyPagination: paginate).watch();
    }
    return db
        .customSelect(
          'SELECT 1',
          readsFrom: {
            db.records,
            db.recordCategories,
            db.tagRecords,
            db.assets,
            db.currencies,
          },
        )
        .watch()
        .asyncMap((_) => getRecords(filter, paginate: paginate));
  }

  /// Get paginated records matching [filter] once.
  Future<List<LedgerRecord>> getRecords(
    SearchFilter filter, {
    bool paginate = true,
  }) async {
    final rows = await _buildQuery(filter, applyPagination: paginate).get();
    return _applyAmountFilterAndPagination(rows, filter, paginate: paginate);
  }

  /// Alias for [getRecords] matching `searchRecords` naming.
  Future<List<LedgerRecord>> searchRecords(
    SearchFilter filter, {
    bool paginate = true,
  }) => getRecords(filter, paginate: paginate);

  /// Watch all records matching [filter] (without pagination limit) for summary aggregation.
  Stream<List<LedgerRecord>> watchAllRecords(SearchFilter filter) =>
      watchRecords(filter, paginate: false);

  /// Compute base-currency income/expense summary for all records matching
  /// [filter], converting legacy foreign-account records without `extra_info.curr`
  /// via [RateTable.convert] (`HALF_UP`).
  Future<IncomeExpense> getSummary(SearchFilter filter) async {
    final records = await getRecords(filter, paginate: false);
    if (records.isEmpty) return IncomeExpense.zero;
    final ctx = await _loadCurrencyContext();
    return aggregateIncomeExpense(
      records.map(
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
          assetCurrenciesById: ctx.assetCurrencies,
          rates: ctx.rates,
          baseCode: ctx.baseCode,
        ),
      ),
      target: ctx.baseCode,
    );
  }

  /// Watch income/expense summary of all records matching [filter], reacting to
  /// record, category, tag, asset currency, and exchange rate updates.
  Stream<IncomeExpense> watchSummary(SearchFilter filter) => db
      .customSelect(
        'SELECT 1',
        readsFrom: {
          db.records,
          db.recordCategories,
          db.tagRecords,
          db.assets,
          db.currencies,
        },
      )
      .watch()
      .asyncMap((_) => getSummary(filter));

  /// Watch all categories across every account book, ordered by `(sort, id)`.
  Stream<List<RecordCategory>> watchAllCategories() =>
      (db.select(db.recordCategories)..orderBy([
            (c) => OrderingTerm.asc(c.sort),
            (c) => OrderingTerm.asc(c.id),
          ]))
          .watch();

  /// Fetch all `record_id -> List<Tag>` associations in one batch query.
  Future<Map<String, List<Tag>>> getAllRecordTagsMap() async {
    final tags =
        await (db.select(db.tags)..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.tagId),
            ]))
            .get();
    if (tags.isEmpty) return const <String, List<Tag>>{};
    final tagById = <String, Tag>{for (final t in tags) t.tagId: t};
    final tagOrder = <String, int>{
      for (var i = 0; i < tags.length; i++) tags[i].tagId: i,
    };
    final links = await db.select(db.tagRecords).get();
    final map = <String, List<Tag>>{};
    for (final link in links) {
      final tag = tagById[link.tagId];
      if (tag == null) continue;
      final list = map.putIfAbsent(link.recordId, () => <Tag>[]);
      if (!list.any((existing) => existing.tagId == tag.tagId)) {
        list.add(tag);
      }
    }
    for (final list in map.values) {
      list.sort(
        (a, b) => (tagOrder[a.tagId] ?? 0).compareTo(tagOrder[b.tagId] ?? 0),
      );
    }
    return map;
  }

  /// Watch all `record_id -> List<Tag>` associations via a single shared
  /// subscription, avoiding per-row N+1 queries on search results.
  Stream<Map<String, List<Tag>>> watchAllRecordTagsMap() => db
      .customSelect('SELECT 1', readsFrom: {db.tags, db.tagRecords})
      .watch()
      .asyncMap((_) => getAllRecordTagsMap());
}
