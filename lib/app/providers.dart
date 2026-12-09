import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/catalog/catalog_queries.dart';
import '../data/catalog/catalog_service.dart';
import '../data/catalog/currency_service.dart';
import '../data/db/connection.dart';
import '../data/db/database.dart';
import '../data/ledger/ledger_service.dart';
import '../data/repo/ledger_queries.dart';
import '../data/repo/search_queries.dart';
import '../data/settings/app_settings_service.dart';
import '../domain/model/codes.dart';
import '../domain/rules/app_settings_rules.dart';
import '../domain/rules/asset_overview.dart';
import '../domain/rules/billing_period.dart';
import '../domain/rules/calendar.dart';
import '../domain/rules/debt_rules.dart' show isDebtVisibleInBook;
import '../domain/rules/income_expense.dart';

final databaseProvider = FutureProvider<AppDatabase>((ref) async {
  final db = await openAppDatabase();
  ref.onDispose(() => unawaited(db.close()));
  return db;
});

final ledgerServiceProvider = FutureProvider<LedgerService>(
  (ref) async => LedgerService(await ref.watch(databaseProvider.future)),
);

final queriesProvider = FutureProvider<LedgerQueries>(
  (ref) async => LedgerQueries(await ref.watch(databaseProvider.future)),
);

final currentBookIdProvider = StreamProvider<int>((ref) async* {
  final q = await ref.watch(queriesProvider.future);
  yield* q.watchCurrentBookId();
});

final booksProvider = StreamProvider<List<AccountBook>>((ref) async* {
  final q = await ref.watch(queriesProvider.future);
  yield* q.watchBooks();
});

final currentBookProvider = StreamProvider<AccountBook?>((ref) async* {
  final q = await ref.watch(queriesProvider.future);
  final id = await ref.watch(currentBookIdProvider.future);
  yield* q.watchBook(id);
});

final assetsProvider = StreamProvider<List<Asset>>((ref) async* {
  final q = await ref.watch(queriesProvider.future);
  yield* q.watchAssets();
});

final assetProvider = StreamProvider.family<Asset?, int>((ref, id) async* {
  final q = await ref.watch(queriesProvider.future);
  yield* q.watchAsset(id);
});

final categoriesProvider = StreamProvider.family<List<RecordCategory>, int>((
  ref,
  bookId,
) async* {
  final q = await ref.watch(queriesProvider.future);
  yield* q.watchCategories(bookId);
});

final recordProvider = StreamProvider.family<LedgerRecord?, String>((
  ref,
  id,
) async* {
  final q = await ref.watch(queriesProvider.future);
  yield* q.watchRecord(id);
});

/// The month the home page shows, as an offset from the current period.
final class PeriodOffset extends Notifier<int> {
  @override
  int build() => 0;
  void previous() => state = state - 1;
  void next() => state = state + 1;
  void reset() => state = 0;
  void setOffset(int offset) => state = offset;
}

final periodOffsetProvider = NotifierProvider<PeriodOffset, int>(
  PeriodOffset.new,
);

final currentPeriodProvider = FutureProvider<BillingPeriod>((ref) async {
  final book = await ref.watch(currentBookProvider.future);
  final startDay = book?.startDay ?? 1;
  final offset = ref.watch(periodOffsetProvider);
  final now = BillingPeriod.containing(DateTime.now(), startDay);
  return BillingPeriod.starting(now.year, now.month + offset, startDay);
});

/// Persistence service provider for System & Home Settings (`docs/modules/settings-and-health.md` R1..R6).
final appSettingsServiceProvider = FutureProvider<AppSettingsService>((
  ref,
) async {
  final db = await ref.watch(databaseProvider.future);
  return AppSettingsService(db);
});

/// Reactive [AppSettings] stream from `ti_preference` (`'app_settings'`).
final appSettingsProvider = StreamProvider<AppSettings>((ref) async* {
  final svc = await ref.watch(appSettingsServiceProvider.future);
  yield* svc.watchSettings();
});

/// Reactive stream of [AssetListDisplayPrefs] from `ti_preference`
/// (`'asset_list_display_prefs'`).
final assetListDisplayPrefsProvider = StreamProvider<AssetListDisplayPrefs>((
  ref,
) async* {
  final db = await ref.watch(databaseProvider.future);
  yield* (db.select(db.preferences)
        ..where((t) => t.key.equals(prefKeyAssetListDisplayPrefs)))
      .watchSingleOrNull()
      .map((row) => AssetListDisplayPrefs.parse(row?.value));
});

Future<void> saveAssetListDisplayPrefs(
  AppDatabase db,
  AssetListDisplayPrefs prefs,
) async {
  await db
      .into(db.preferences)
      .insertOnConflictUpdate(
        PreferencesCompanion.insert(
          key: prefKeyAssetListDisplayPrefs,
          value: prefs.encode(),
        ),
      );
}

final periodRecordsProvider = StreamProvider<List<LedgerRecord>>((ref) async* {
  final includeBalanceAdjust = ref.watch(
    appSettingsProvider.select(
      (a) => a.value?.showBalanceChangeRecordOnHome ?? false,
    ),
  );
  final q = await ref.watch(queriesProvider.future);
  if (!ref.mounted) return;
  final bookId = await ref.watch(currentBookIdProvider.future);
  if (!ref.mounted) return;
  final period = await ref.watch(currentPeriodProvider.future);
  if (!ref.mounted) return;
  yield* q.watchRecords(
    bookId,
    period.startMs,
    period.endMs,
    includeBalanceAdjust: includeBalanceAdjust,
  );
});

final periodSummaryProvider = FutureProvider<IncomeExpense>((ref) async {
  final records = await ref.watch(periodRecordsProvider.future);
  return aggregateIncomeExpense(records.map(statEntryOf));
});

final assetBooksProvider = StreamProvider<List<AssetBook>>((ref) async* {
  final q = await ref.watch(queriesProvider.future);
  yield* q.watchAssetBooks();
});

final currenciesProvider = StreamProvider<List<Currency>>((ref) async* {
  final q = await ref.watch(queriesProvider.future);
  yield* q.watchCurrencies();
});

final currencyServiceProvider = FutureProvider<CurrencyService>(
  (ref) async => CurrencyService(await ref.watch(databaseProvider.future)),
);

/// Manual exchange rates relative to the base currency (CNY).
final rateTableProvider = FutureProvider<RateTable>((ref) async {
  final currencies = await ref.watch(currenciesProvider.future);
  return RateTable.usable([
    for (final c in currencies) (code: c.code, rateToAnchor: c.rateToAnchor),
  ]);
});

/// Accounts visible in the current book: bound to it, or bound to no book
/// for ordinary/credit accounts (`docs/modules/asset-overview.md` R1), and
/// respecting `docs/modules/debt.md` R1 for debt accounts (`type == 4`).
final bookAssetsProvider = FutureProvider<List<Asset>>((ref) async {
  final assets = await ref.watch(assetsProvider.future);
  final links = await ref.watch(assetBooksProvider.future);
  final bookId = await ref.watch(currentBookIdProvider.future);
  final bound = <int, Set<int>>{};
  for (final l in links) {
    bound.putIfAbsent(l.assetId, () => {}).add(l.bookId);
  }
  return [
    for (final a in assets)
      if (a.type == AssetType.debt
          ? isDebtVisibleInBook(
              boundBookIds: bound[a.id] ?? const {},
              queryBookId: bookId,
            )
          : (bound[a.id] == null || bound[a.id]!.contains(bookId)))
        a,
  ];
});

final assetOverviewProvider = FutureProvider<AssetOverview>((ref) async {
  final assets = await ref.watch(bookAssetsProvider.future);
  final currencies = await ref.watch(currenciesProvider.future);
  final rates = RateTable.usable([
    for (final c in currencies) (code: c.code, rateToAnchor: c.rateToAnchor),
  ]);
  return computeAssetOverview([
    for (final a in assets)
      OverviewAccount(
        id: a.id,
        type: a.type,
        subType: a.subType,
        balanceMinor: a.balanceMinor,
        isEffectiveAsset: a.isEffectiveAsset,
        status: a.status,
        currency: a.currency,
        creditInfo: a.creditInfo,
      ),
  ], rates);
});

final searchQueriesProvider = FutureProvider<SearchQueries>((ref) async {
  final db = await ref.watch(databaseProvider.future);
  return SearchQueries(db);
});

final searchRecordsProvider =
    StreamProvider.family<List<LedgerRecord>, SearchFilter>((
      ref,
      filter,
    ) async* {
      final sq = await ref.watch(searchQueriesProvider.future);
      yield* sq.watchRecords(filter);
    });

final searchSummaryProvider =
    StreamProvider.family<IncomeExpense, SearchFilter>((ref, filter) async* {
      final sq = await ref.watch(searchQueriesProvider.future);
      yield* sq.watchSummary(filter);
    });

/// Offset in months for the calendar view from the current calendar month.
final class CalendarMonthOffset extends Notifier<int> {
  @override
  int build() => 0;
  void previous() => state = state - 1;
  void next() => state = state + 1;
  void reset() => state = 0;
  void setOffset(int offset) => state = offset;
}

final calendarMonthOffsetProvider = NotifierProvider<CalendarMonthOffset, int>(
  CalendarMonthOffset.new,
);

final calendarMonthForOffsetProvider = Provider.family<CalendarMonth, int>((
  ref,
  offset,
) {
  final now = DateTime.now();
  return CalendarMonth(now.year, now.month + offset);
});

final calendarCurrentMonthProvider = Provider<CalendarMonth>((ref) {
  final offset = ref.watch(calendarMonthOffsetProvider);
  return ref.watch(calendarMonthForOffsetProvider(offset));
});

final calendarRecordsForOffsetProvider =
    StreamProvider.family<List<LedgerRecord>, int>((ref, offset) async* {
      final q = await ref.watch(queriesProvider.future);
      final bookId = await ref.watch(currentBookIdProvider.future);
      final month = ref.watch(calendarMonthForOffsetProvider(offset));
      yield* q.watchRecords(
        bookId,
        month.startMs,
        month.endMs,
        includeBalanceAdjust: false,
      );
    });

final calendarRecordsProvider = StreamProvider<List<LedgerRecord>>((
  ref,
) async* {
  final offset = ref.watch(calendarMonthOffsetProvider);
  final q = await ref.watch(queriesProvider.future);
  final bookId = await ref.watch(currentBookIdProvider.future);
  final month = ref.watch(calendarMonthForOffsetProvider(offset));
  yield* q.watchRecords(
    bookId,
    month.startMs,
    month.endMs,
    includeBalanceAdjust: false,
  );
});

final calendarDailySummariesForOffsetProvider =
    Provider.family<
      AsyncValue<Map<int, CalendarDailySummary<LedgerRecord>>>,
      int
    >((ref, offset) {
      final month = ref.watch(calendarMonthForOffsetProvider(offset));
      final recordsAsync = ref.watch(calendarRecordsForOffsetProvider(offset));
      return recordsAsync.whenData(
        (records) => summarizeCalendarMonth(
          month,
          records,
          recordTimeOf: (r) => r.recordTime,
          statEntryOf: statEntryOf,
        ),
      );
    });

final calendarDailySummariesProvider =
    Provider<AsyncValue<Map<int, CalendarDailySummary<LedgerRecord>>>>((ref) {
      final offset = ref.watch(calendarMonthOffsetProvider);
      return ref.watch(calendarDailySummariesForOffsetProvider(offset));
    });

final calendarMonthSummaryForOffsetProvider =
    Provider.family<AsyncValue<IncomeExpense>, int>((ref, offset) {
      final recordsAsync = ref.watch(calendarRecordsForOffsetProvider(offset));
      return recordsAsync.whenData(
        (records) => aggregateIncomeExpense(records.map(statEntryOf)),
      );
    });

final calendarMonthSummaryProvider = Provider<AsyncValue<IncomeExpense>>((ref) {
  final offset = ref.watch(calendarMonthOffsetProvider);
  return ref.watch(calendarMonthSummaryForOffsetProvider(offset));
});

final catalogServiceProvider = FutureProvider<CatalogService>(
  (ref) async => CatalogService(await ref.watch(databaseProvider.future)),
);

final catalogQueriesProvider = FutureProvider<CatalogQueries>(
  (ref) async => CatalogQueries(await ref.watch(databaseProvider.future)),
);

final allCategoriesProvider = StreamProvider.family<List<RecordCategory>, int>((
  ref,
  bookId,
) async* {
  final q = await ref.watch(catalogQueriesProvider.future);
  yield* q.watchCategories(bookId);
});

final activeCategoriesProvider =
    StreamProvider.family<List<RecordCategory>, int>((ref, bookId) async* {
      final q = await ref.watch(catalogQueriesProvider.future);
      yield* q.watchActiveCategories(bookId);
    });

final tagsProvider = StreamProvider<List<Tag>>((ref) async* {
  final q = await ref.watch(catalogQueriesProvider.future);
  yield* q.watchTags();
});

final activeTagsProvider = StreamProvider<List<Tag>>((ref) async* {
  final q = await ref.watch(catalogQueriesProvider.future);
  yield* q.watchActiveTags();
});

final recordTagsProvider = StreamProvider.family<List<Tag>, String>((
  ref,
  recordId,
) async* {
  final q = await ref.watch(catalogQueriesProvider.future);
  yield* q.watchTagsForRecord(recordId);
});
