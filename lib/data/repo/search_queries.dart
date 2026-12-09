import 'package:drift/drift.dart';

import '../../core/failure.dart';
import '../../domain/ledger/effects.dart' show effectiveReimburseAssetId;
import '../../domain/ledger/record_extra.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart'
    show RateTable, normalizeCurrency;
import '../../domain/rules/currency_rates.dart' show baseCurrency;
import '../../domain/rules/income_expense.dart';
import '../db/database.dart';
import 'ledger_queries.dart';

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
    required this.bookId,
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

  final int bookId;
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
      bookId: bookId ?? this.bookId,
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
      Expression<bool> predicate =
          t.accountBookId.equals(filter.bookId) & t.type.equals(15).not();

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

  static BigInt _baseAbsoluteMinor(
    LedgerRecord r,
    Map<int, Asset> assetsById,
    RateTable rates,
  ) {
    try {
      final snap = RecordExtra.parse(r.extraInfo).currency;
      if (snap != null && snap.isValid) {
        if (snap.baseAmount != null) {
          return snap.baseAmount!.abs();
        }
        final code =
            normalizeCurrency(snap.assetCode) ??
            normalizeCurrency(snap.sourceCode) ??
            baseCurrency;
        final rawMinor = (snap.assetNet ?? r.moneyMinor).abs();
        return rates.convert(rawMinor, code, baseCurrency).abs();
      }
    } on Failure {
      // Fall back to account currency below if `extra_info` is unreadable.
    }
    final int aid = switch (r.type) {
      RecordType.transfer || RecordType.balanceAdjust => r.fromAssetId,
      RecordType.reimbursable => effectiveReimburseAssetId(
        r.fromAssetId,
        r.assetId,
      ),
      _ =>
        r.assetId != noRef
            ? r.assetId
            : (r.fromAssetId != noRef ? r.fromAssetId : r.toAssetId),
    };
    final ac = aid == noRef
        ? baseCurrency
        : (normalizeCurrency(assetsById[aid]?.currency) ?? baseCurrency);
    return rates.convert(r.moneyMinor.abs(), ac, baseCurrency).abs();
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

    final assets = await db.select(db.assets).get();
    final assetsById = <int, Asset>{for (final a in assets) a.id: a};
    final currencies = await db.select(db.currencies).get();
    final rates = RateTable.usable([
      for (final c in currencies) (code: c.code, rateToAnchor: c.rateToAnchor),
    ]);

    final matched = <LedgerRecord>[];
    for (final r in rows) {
      final absBase = _baseAbsoluteMinor(r, assetsById, rates);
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

  /// Watch income/expense summary of all records matching [filter].
  Stream<IncomeExpense> watchSummary(SearchFilter filter) => watchAllRecords(
    filter,
  ).map((records) => aggregateIncomeExpense(records.map(statEntryOf)));
}
