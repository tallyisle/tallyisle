import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../data/repo/savings_queries.dart';
import '../../data/savings/savings_service.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/currency_rates.dart' show baseCurrency;
import '../../domain/rules/savings_plan.dart';

final savingsServiceProvider = FutureProvider<SavingsService>((ref) async {
  final db = await ref.watch(databaseProvider.future);
  return SavingsService(db);
});

final savingsQueriesProvider = FutureProvider<SavingsQueries>((ref) async {
  final db = await ref.watch(databaseProvider.future);
  return SavingsQueries(db);
});

final activeSavingsPlansProvider = StreamProvider<List<MoneySavePlan>>((
  ref,
) async* {
  final q = await ref.watch(savingsQueriesProvider.future);
  yield* q.watchPlans(status: SavingsPlanStatus.active);
});

final archivedSavingsPlansProvider = StreamProvider<List<MoneySavePlan>>((
  ref,
) async* {
  final q = await ref.watch(savingsQueriesProvider.future);
  yield* q.watchPlans(status: SavingsPlanStatus.archived);
});

final topActiveSavingsPlanProvider = StreamProvider<MoneySavePlan?>((
  ref,
) async* {
  final q = await ref.watch(savingsQueriesProvider.future);
  yield* q.watchTopActivePlan();
});

final savingsPlanProvider = StreamProvider.family<MoneySavePlan?, int>((
  ref,
  planId,
) async* {
  final q = await ref.watch(savingsQueriesProvider.future);
  yield* q.watchPlan(planId);
});

final savingsPlanRecordsProvider =
    StreamProvider.family<List<MoneySavePlanRecord>, int>((ref, planId) async* {
      final q = await ref.watch(savingsQueriesProvider.future);
      yield* q.watchPlanRecords(planId);
    });

final savingsLiveTransfersProvider = StreamProvider.family<Set<String>, int>((
  ref,
  planId,
) async* {
  final q = await ref.watch(savingsQueriesProvider.future);
  yield* q.watchLiveTransferIdsForPlan(planId);
});

/// Streams historical `{fromAssetId, toAssetId}` check-in account IDs grouped
/// by `planId` so unbinding or switching accounts on a savings plan never leaks
/// amounts previously transferred from/to a `***` or `AssetStatus.hidden`
/// account (`P1-09.5`).
final savingsHistoricalAssetIdsByPlanProvider =
    StreamProvider<Map<int, Set<int>>>((ref) async* {
      final db = await ref.watch(databaseProvider.future);
      yield* db.select(db.moneySavePlanRecords).watch().map((rows) {
        final out = <int, Set<int>>{};
        for (final r in rows) {
          final set = out.putIfAbsent(r.planId, () => <int>{});
          if (r.fromAssetId > 0) set.add(r.fromAssetId);
          if (r.toAssetId > 0) set.add(r.toAssetId);
        }
        return out;
      });
    });

/// Evaluates whether [plan]'s saved/target amounts must be masked (`***`) under
/// global privacy, per-account `***`, or `AssetStatus.hidden`, considering both
/// currently bound accounts and historical check-in accounts (`P1-09.5`).
bool isSavingsPlanAmountMasked(
  MoneySavePlan plan, {
  required bool hideGlobal,
  required Set<int> hiddenAmountAssetIds,
  Set<int> hiddenStatusAssetIds = const <int>{},
  Set<int> historicalPlanAssetIds = const <int>{},
}) {
  if (hideGlobal) return true;
  bool isMaskedId(int id) =>
      id > 0 &&
      (hiddenAmountAssetIds.contains(id) || hiddenStatusAssetIds.contains(id));
  if (isMaskedId(plan.fromAssetId) || isMaskedId(plan.toAssetId)) {
    return true;
  }
  for (final id in historicalPlanAssetIds) {
    if (isMaskedId(id)) return true;
  }
  return false;
}

final savingsActiveSummaryProvider = FutureProvider<SavingsActiveSummary>((
  ref,
) async {
  final activePlans = await ref.watch(activeSavingsPlansProvider.future);
  final currencies = await ref.watch(currenciesProvider.future);
  final rawRates = <String, String>{
    for (final c in currencies) c.code: c.rateToAnchor,
  };
  return summarizeActiveSavingsPlans(
    plans: [
      for (final p in activePlans)
        SavingsActivePlanInput(
          id: p.id,
          savedMoneyMinor: p.savedMoneyMinor,
          currency: SavingsPlanExtra.parse(p.extraInfo).currency,
        ),
    ],
    rawRates: rawRates,
  );
});

/// Assembled detail view model for `SavingsDetailPage`.
final class SavingsPlanDetailView {
  const SavingsPlanDetailView({
    required this.plan,
    required this.currency,
    required this.currencySymbol,
    required this.fromAsset,
    required this.toAsset,
    required this.book,
    required this.schedule,
    required this.liveTransferIds,
    required this.hasAnyLinkedTransfer,
    this.historicalAssetIds = const <int>{},
  });

  final MoneySavePlan plan;
  final String currency;
  final String currencySymbol;
  final Asset? fromAsset;
  final Asset? toAsset;
  final AccountBook? book;
  final MergedSavingsSchedule<MoneySavePlanRecord> schedule;
  final Set<String> liveTransferIds;
  final bool hasAnyLinkedTransfer;
  final Set<int> historicalAssetIds;
}

String resolveCurrencySymbol(String code, Iterable<Currency> currencies) {
  final normalized = normalizeCurrency(code) ?? baseCurrency;
  for (final c in currencies) {
    if (normalizeCurrency(c.code) == normalized && c.symbol.trim().isNotEmpty) {
      return c.symbol;
    }
  }
  return normalized == 'CNY' ? '¥' : '$normalized ';
}

final savingsDetailViewProvider =
    FutureProvider.family<SavingsPlanDetailView?, int>((ref, planId) async {
      final plan = await ref.watch(savingsPlanProvider(planId).future);
      if (plan == null) return null;

      final records = await ref.watch(
        savingsPlanRecordsProvider(planId).future,
      );
      final liveTransferIds = await ref.watch(
        savingsLiveTransfersProvider(planId).future,
      );
      final assets = await ref.watch(assetsProvider.future);
      final books = await ref.watch(booksProvider.future);
      final currencies = await ref.watch(currenciesProvider.future);

      final assetMap = {for (final a in assets) a.id: a};
      final bookMap = {for (final b in books) b.id: b};

      final curr = SavingsPlanExtra.parse(plan.extraInfo).currency;
      final symbol = resolveCurrencySymbol(curr, currencies);

      final schedule = mergeSavingsSchedule<MoneySavePlanRecord>(
        planType: plan.planType,
        cycleType: plan.cycleType,
        startDateMs: plan.startDate,
        endDateMs: plan.endDate,
        startMoneyMinor: plan.startMoneyMinor,
        incrementalMinor: plan.incrementalMinor,
        records: records,
        recordDateOf: (r) => r.recordDate,
        recordIdOf: (r) => r.id,
        recordMoneyOf: (r) => r.recordMoneyMinor,
      );

      final hasLinked = records.any(
        (r) => r.recordId != null && r.recordId!.isNotEmpty,
      );
      final histAssetIds = <int>{
        for (final r in records) ...<int>[
          if (r.fromAssetId > 0) r.fromAssetId,
          if (r.toAssetId > 0) r.toAssetId,
        ],
      };

      return SavingsPlanDetailView(
        plan: plan,
        currency: curr,
        currencySymbol: symbol,
        fromAsset: plan.fromAssetId == noRef
            ? null
            : assetMap[plan.fromAssetId],
        toAsset: plan.toAssetId == noRef ? null : assetMap[plan.toAssetId],
        book: plan.bookId == noRef ? null : bookMap[plan.bookId],
        schedule: schedule,
        liveTransferIds: liveTransferIds,
        hasAnyLinkedTransfer: hasLinked,
        historicalAssetIds: histAssetIds,
      );
    });
