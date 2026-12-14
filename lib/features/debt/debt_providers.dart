import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../data/debt/debt_service.dart';
import '../../data/repo/debt_queries.dart';
import '../../domain/ledger/record_extra.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/currency_rates.dart';
import '../../domain/rules/debt_rules.dart';

final debtServiceProvider = FutureProvider<DebtService>((ref) async {
  final db = await ref.watch(databaseProvider.future);
  return DebtService(db);
});

final debtQueriesProvider = FutureProvider<DebtQueries>((ref) async {
  final db = await ref.watch(databaseProvider.future);
  return DebtQueries(db);
});

/// `false` = current book (`docs/modules/debt.md` R1), `true` = all books.
final class DebtAllBooksScopeNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  void toggle() => state = !state;
  void setAllBooks(bool allBooks) => state = allBooks;
}

final debtAllBooksScopeProvider =
    NotifierProvider<DebtAllBooksScopeNotifier, bool>(
      DebtAllBooksScopeNotifier.new,
    );

/// Active status tab on the `借贷` tab of `DebtPage`:
/// `AssetStatus.active` (`0`) or `AssetStatus.settled` (`2`).
final class DebtStatusTabNotifier extends Notifier<int> {
  @override
  int build() => AssetStatus.active;

  void select(int status) => state = status;
}

final debtStatusTabProvider = NotifierProvider<DebtStatusTabNotifier, int>(
  DebtStatusTabNotifier.new,
);

/// Active status tab on the `押金` tab of `DebtPage`:
/// `AssetStatus.active` (`0`) or `AssetStatus.settled` (`2`).
final class DepositStatusTabNotifier extends Notifier<int> {
  @override
  int build() => AssetStatus.active;

  void select(int status) => state = status;
}

final depositStatusTabProvider =
    NotifierProvider<DepositStatusTabNotifier, int>(
      DepositStatusTabNotifier.new,
    );

/// Debts visible under the active book scope (`docs/modules/debt.md` R1).
final scopedDebtsProvider = StreamProvider<List<Asset>>((ref) async* {
  final q = await ref.watch(debtQueriesProvider.future);
  final allBooks = ref.watch(debtAllBooksScopeProvider);
  if (allBooks) {
    yield* q.watchDebts();
  } else {
    final bookId = await ref.watch(currentBookIdProvider.future);
    yield* q.watchDebts(bookId: bookId);
  }
});

final debtFundingAccountsProvider = StreamProvider<List<Asset>>((ref) async* {
  final q = await ref.watch(debtQueriesProvider.future);
  yield* q.watchFundingAccounts();
});

final debtAssetStreamProvider = StreamProvider.family<Asset?, int>((
  ref,
  debtId,
) async* {
  final q = await ref.watch(debtQueriesProvider.future);
  yield* q.watchDebt(debtId);
});

final debtBoundBookIdsProvider = StreamProvider.family<List<int>, int>((
  ref,
  debtId,
) async* {
  final q = await ref.watch(debtQueriesProvider.future);
  yield* q.watchDebtBookIds(debtId);
});

final debtRecordsStreamProvider =
    StreamProvider.family<List<LedgerRecord>, int>((ref, debtId) async* {
      final q = await ref.watch(debtQueriesProvider.future);
      yield* q.watchDebtRecords(debtId);
    });

final debtConvertedRecordsStreamProvider =
    StreamProvider.family<List<LedgerRecord>, String>((ref, joinedIds) async* {
      if (joinedIds.isEmpty) {
        yield const <LedgerRecord>[];
        return;
      }
      final q = await ref.watch(debtQueriesProvider.future);
      yield* q.watchRecordsByIds(joinedIds.split(','));
    });

final debtAllCategoriesStreamProvider = StreamProvider<List<RecordCategory>>((
  ref,
) async* {
  final q = await ref.watch(debtQueriesProvider.future);
  yield* q.watchAllCategories();
});

/// Presentation row for one debt or deposit card on `DebtPage`.
final class DebtListItem {
  const DebtListItem({
    required this.debt,
    required this.loanInfo,
    required this.countedInNetWorth,
    required this.totalPrincipalMinor,
    required this.repaidPrincipalMinor,
    required this.remainingPrincipalMinor,
    required this.convertedExpenseMinor,
    required this.progressPermille,
    required this.progressLabel,
  });

  final Asset debt;
  final LoanInfo loanInfo;
  final bool countedInNetWorth;
  final BigInt totalPrincipalMinor;
  final BigInt repaidPrincipalMinor;
  final BigInt remainingPrincipalMinor;
  final BigInt convertedExpenseMinor;
  final int progressPermille;
  final String progressLabel;
}

/// Aggregated view state for the dual-tab `DebtPage` (`借贷 | 押金`).
final class DebtListView {
  const DebtListView({
    required this.summary,
    required this.depositSummary,
    required this.activeItems,
    required this.settledItems,
    required this.activeDeposits,
    required this.settledDeposits,
  });

  final DebtOverviewSummary summary;
  final DepositOverviewSummary depositSummary;
  final List<DebtListItem> activeItems;
  final List<DebtListItem> settledItems;
  final List<DebtListItem> activeDeposits;
  final List<DebtListItem> settledDeposits;
}

final debtListViewProvider = FutureProvider<DebtListView>((ref) async {
  final debts = await ref.watch(scopedDebtsProvider.future);
  final rates = await ref.watch(rateTableProvider.future);

  final activeLoans = <DebtListItem>[];
  final settledLoans = <DebtListItem>[];
  final activeDeposits = <DebtListItem>[];
  final settledDeposits = <DebtListItem>[];
  final summaryInputs = <DebtSummaryInput>[];

  for (final d in debts) {
    final metrics = computeDebtDetailMetrics(
      status: d.status,
      balanceMinor: d.balanceMinor,
      isEffectiveAsset: d.isEffectiveAsset,
      loanInfoJson: d.loanInfo,
      currency: d.currency,
      records: const [],
      rates: rates,
    );
    final isDeposit =
        d.subType == AssetType.debtLend && metrics.loanInfo.isDeposit;
    summaryInputs.add(
      DebtSummaryInput(
        subType: d.subType,
        status: d.status,
        balanceMinor: d.balanceMinor,
        isEffectiveAsset: d.isEffectiveAsset,
        currency: d.currency,
        isDeposit: isDeposit,
        loanInfoJson: d.loanInfo,
      ),
    );
    final item = DebtListItem(
      debt: d,
      loanInfo: metrics.loanInfo,
      countedInNetWorth: metrics.countedInNetWorth,
      totalPrincipalMinor: metrics.totalPrincipalMinor,
      repaidPrincipalMinor: metrics.repaidPrincipalMinor,
      remainingPrincipalMinor: metrics.remainingPrincipalMinor,
      convertedExpenseMinor: metrics.convertedExpenseMinor,
      progressPermille: metrics.progressPermille,
      progressLabel: metrics.progressLabel,
    );
    if (isDeposit) {
      if (d.status == AssetStatus.settled) {
        settledDeposits.add(item);
      } else if (d.status == AssetStatus.active) {
        activeDeposits.add(item);
      }
    } else {
      if (d.status == AssetStatus.settled) {
        settledLoans.add(item);
      } else if (d.status == AssetStatus.active) {
        activeLoans.add(item);
      }
    }
  }

  final summary = computeDebtOverview(summaryInputs, rates);
  final depositSummary = computeDepositOverview(summaryInputs, rates);

  return DebtListView(
    summary: summary,
    depositSummary: depositSummary,
    activeItems: activeLoans,
    settledItems: settledLoans,
    activeDeposits: activeDeposits,
    settledDeposits: settledDeposits,
  );
});

/// Aggregated view state for `DebtDetailPage`.
final class DebtDetailView {
  const DebtDetailView({
    required this.debt,
    required this.metrics,
    required this.records,
    required this.boundBookIds,
    required this.accountNames,
    required this.bookNames,
    this.accountCurrencies = const {},
    this.convertedRecordIds = const {},
    this.categoryNames = const {},
  });

  final Asset debt;
  final DebtDetailMetrics metrics;
  final List<LedgerRecord> records;
  final List<int> boundBookIds;
  final Map<int, String> accountNames;
  final Map<int, String> bookNames;
  final Map<int, String> accountCurrencies;
  final Set<String> convertedRecordIds;
  final Map<int, String> categoryNames;
}

final debtDetailViewProvider = FutureProvider.family<DebtDetailView?, int>((
  ref,
  debtId,
) async {
  final debt = await ref.watch(debtAssetStreamProvider(debtId).future);
  if (debt == null) return null;

  final principalRecords = await ref.watch(
    debtRecordsStreamProvider(debtId).future,
  );
  final boundBookIds = await ref.watch(debtBoundBookIdsProvider(debtId).future);
  final allAssets = await ref.watch(assetsProvider.future);
  final allBooks = await ref.watch(booksProvider.future);
  final rates = await ref.watch(rateTableProvider.future);

  Set<String> dedIds = const <String>{};
  try {
    final parsed = LoanInfo.parse(debt.loanInfo);
    if (debt.subType == AssetType.debtLend && parsed.isDeposit) {
      dedIds = parsed.allDeductionRecordIds;
    }
  } on Object {
    dedIds = const <String>{};
  }
  final sortedDedIdsKey = (dedIds.toList()..sort()).join(',');
  final convertedRecords = sortedDedIdsKey.isEmpty
      ? const <LedgerRecord>[]
      : await ref.watch(
          debtConvertedRecordsStreamProvider(sortedDedIdsKey).future,
        );
  final allCategories = sortedDedIdsKey.isEmpty
      ? const <RecordCategory>[]
      : await ref.watch(debtAllCategoriesStreamProvider.future);

  final entries = [
    for (final r in principalRecords)
      DebtRecordEntry(
        recordId: r.recordId,
        type: r.type,
        subType: r.subType,
        moneyMinor: r.moneyMinor,
        recordTime: r.recordTime,
        currency: RecordExtra.parse(r.extraInfo).currency,
      ),
  ];

  final metrics = computeDebtDetailMetrics(
    status: debt.status,
    balanceMinor: debt.balanceMinor,
    isEffectiveAsset: debt.isEffectiveAsset,
    loanInfoJson: debt.loanInfo,
    currency: debt.currency,
    records: entries,
    rates: rates,
  );

  final catById = <int, RecordCategory>{for (final c in allCategories) c.id: c};
  final categoryNames = <int, String>{
    for (final c in allCategories)
      c.id: () {
        if (c.parentCatId != noRef && c.parentCatId != -1) {
          final parent = catById[c.parentCatId];
          if (parent != null) return '${parent.name} · ${c.name}';
        }
        return c.name;
      }(),
  };

  final mergedById = <String, LedgerRecord>{
    for (final r in principalRecords) r.recordId: r,
    for (final r in convertedRecords) r.recordId: r,
  };
  final timelineRecords = mergedById.values.toList()
    ..sort((a, b) {
      final t = b.recordTime.compareTo(a.recordTime);
      if (t != 0) return t;
      final c = (b.createDate ?? 0).compareTo(a.createDate ?? 0);
      if (c != 0) return c;
      return b.recordId.compareTo(a.recordId);
    });

  return DebtDetailView(
    debt: debt,
    metrics: metrics,
    records: timelineRecords,
    boundBookIds: boundBookIds,
    accountNames: {for (final a in allAssets) a.id: a.name},
    bookNames: {for (final b in allBooks) b.id: b.name},
    accountCurrencies: {
      for (final a in allAssets)
        a.id: normalizeCurrency(a.currency) ?? baseCurrency,
    },
    convertedRecordIds: {for (final r in convertedRecords) r.recordId},
    categoryNames: categoryNames,
  );
});
