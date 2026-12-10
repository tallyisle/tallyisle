import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../data/db/database.dart';
import '../../data/repo/credit_queries.dart';
import '../../domain/ledger/asset_json.dart';
import '../../domain/ledger/record_extra.dart';
import '../../domain/ledger/record_relations.dart';
import '../../domain/model/codes.dart' show AssetStatus, AssetType;
import '../../domain/rules/asset_overview.dart';
import '../../domain/rules/calendar.dart' show clampRepaymentDay;
import '../../domain/rules/credit_cycle.dart';

String _twoDigits(int v) => v.toString().padLeft(2, '0');

CreditInfo _safeCreditInfo(String? raw) {
  try {
    return CreditInfo.parse(raw);
  } on Failure {
    return CreditInfo();
  }
}

AssetExtra _safeAssetExtra(String? raw) {
  try {
    return AssetExtra.parse(raw);
  } on Failure {
    return AssetExtra();
  }
}

/// Mapping helper from [LedgerRecord] to [CreditCardRecord].
CreditCardRecord toCreditCardRecord(LedgerRecord r) {
  CurrencySnapshot? curr;
  if (r.extraInfo != null && r.extraInfo!.isNotEmpty) {
    try {
      curr = RecordExtra.parse(r.extraInfo).currency;
    } on Failure {
      curr = null;
    }
  }
  RecordRelations? rels;
  if (r.relInfo != null && r.relInfo!.isNotEmpty) {
    try {
      rels = RecordRelations.parse(r.relInfo);
    } on Failure {
      rels = null;
    }
  }
  return CreditCardRecord(
    id: r.recordId,
    recordTime: r.recordTime,
    type: r.type,
    subType: r.subType,
    moneyMinor: r.moneyMinor,
    discountMinor: r.discountMinor,
    assetId: r.assetId,
    fromAssetId: r.fromAssetId,
    toAssetId: r.toAssetId,
    excludeBudget: r.excludeBudget,
    excludeExIn: r.excludeExIn,
    installment: r.installment,
    currencySnapshot: curr,
    relations: rels,
  );
}

final creditQueriesProvider = FutureProvider<CreditQueries>((ref) async {
  final db = await ref.watch(databaseProvider.future);
  return CreditQueries(db);
});

/// Stream of all records touching [cardId] across all books.
final creditCardRecordsProvider =
    StreamProvider.family<List<LedgerRecord>, int>((ref, cardId) async* {
      final q = await ref.watch(creditQueriesProvider.future);
      yield* q.watchCardRecords(cardId);
    });

/// Stream of all records touching any credit account (`type == 6`), used by
/// `/calendar` dynamic repayment badges without per-card N+1 queries.
final allCreditCardRecordsProvider = StreamProvider<List<LedgerRecord>>((
  ref,
) async* {
  final q = await ref.watch(creditQueriesProvider.future);
  yield* q.watchAllCreditCardRecords();
});

/// Stream of native installment plans bound to [cardId].
final cardInstallmentsProvider = StreamProvider.family<List<Installment>, int>((
  ref,
  cardId,
) async* {
  final q = await ref.watch(creditQueriesProvider.future);
  yield* q.watchCardInstallments(cardId);
});

/// Stream of all credit card assets in the database.
final allCreditCardsProvider = StreamProvider<List<Asset>>((ref) async* {
  final q = await ref.watch(creditQueriesProvider.future);
  yield* q.watchCreditCards();
});

/// Selected statement year for credit account views.
final class CreditSelectedYearNotifier extends Notifier<int> {
  @override
  int build() => DateTime.now().year;
  void setYear(int y) => state = y;
  void previous() => state = state - 1;
  void next() => state = state + 1;
  void reset() => state = DateTime.now().year;
}

final creditSelectedYearProvider =
    NotifierProvider<CreditSelectedYearNotifier, int>(
      CreditSelectedYearNotifier.new,
    );

/// Statements for [card] in the currently selected year.
final creditStatementsProvider =
    FutureProvider.family<List<CreditStatementItem>, Asset>((ref, card) async {
      final info = CreditInfo.parse(card.creditInfo);
      if (!info.configured) return const [];

      final rawRecords = await ref.watch(
        creditCardRecordsProvider(card.id).future,
      );
      final records = rawRecords.map(toCreditCardRecord).toList();
      final selectedYear = ref.watch(creditSelectedYearProvider);

      return calculateCreditStatements(
        creditInfo: info,
        cardBalanceMinor: card.balanceMinor,
        records: records,
        cardId: card.id,
        selectedYear: selectedYear,
        today: DateTime.now(),
        cardCreateDateMs: card.createDate,
      );
    });

/// Pending repayment banner for [card].
final creditPendingBannerProvider =
    FutureProvider.family<CreditPendingBannerInfo?, Asset>((ref, card) async {
      final selectedYear = ref.watch(creditSelectedYearProvider);
      final now = DateTime.now();
      if (selectedYear != now.year) return null;

      final info = CreditInfo.parse(card.creditInfo);
      if (!info.configured) return null;

      final rawRecords = await ref.watch(
        creditCardRecordsProvider(card.id).future,
      );
      final records = rawRecords
          .map(toCreditCardRecord)
          .toList(growable: false);
      final allAllocated = allocateAllCreditStatements(
        creditInfo: info,
        cardBalanceMinor: card.balanceMinor,
        records: records,
        cardId: card.id,
        today: now,
        cardCreateDateMs: card.createDate,
      );
      return findPendingRepaymentBanner(
        statementItems: allAllocated,
        selectedYear: selectedYear,
        today: now,
      );
    });

/// Annual fee progress for [card] (`null` when annual fee is unconfigured).
final creditAnnualFeeProgressProvider =
    FutureProvider.family<AnnualFeeProgress?, Asset>((ref, card) async {
      final config = _safeAssetExtra(card.extraInfo).annualFee;
      if (config == null) return null;

      final rawRecords = await ref.watch(
        creditCardRecordsProvider(card.id).future,
      );
      final rawInstallments = await ref.watch(
        cardInstallmentsProvider(card.id).future,
      );
      return evaluateAnnualFeeProgress(
        config: config,
        cardId: card.id,
        allCardRecords: rawRecords.map(toCreditCardRecord),
        cardInstallments:
            <({int assetId, int startDateMs, BigInt principalMinor})>[
              for (final inst in rawInstallments)
                (
                  assetId: inst.assetId,
                  startDateMs: inst.startDate,
                  principalMinor: inst.principalMinor,
                ),
            ],
        today: DateTime.now(),
      );
    });

/// Shared limit computation for [card].
final creditSharedLimitProvider =
    FutureProvider.family<SharedLimitResult, Asset>((ref, card) async {
      final cards = await ref.watch(allCreditCardsProvider.future);
      final currencies = await ref.watch(currenciesProvider.future);
      final rateTable = RateTable.usable([
        for (final c in currencies)
          (code: c.code, rateToAnchor: c.rateToAnchor),
      ]);

      final groupCards = [
        for (final c in cards)
          SharedGroupCard(
            id: c.id,
            balanceMinor: c.balanceMinor,
            initMoneyMinor: c.initMoneyMinor,
            status: c.status,
            currency: c.currency,
            creditInfo: CreditInfo.parse(c.creditInfo),
            extraInfo: AssetExtra.parse(c.extraInfo),
          ),
      ];

      final targetGroupCard = SharedGroupCard(
        id: card.id,
        balanceMinor: card.balanceMinor,
        initMoneyMinor: card.initMoneyMinor,
        status: card.status,
        currency: card.currency,
        creditInfo: CreditInfo.parse(card.creditInfo),
        extraInfo: AssetExtra.parse(card.extraInfo),
      );

      return calculateSharedLimit(
        targetCard: targetGroupCard,
        allCards: groupCards,
        nowMs: DateTime.now().millisecondsSinceEpoch,
        rateTable: rateTable,
      );
    });

/// Lightweight two-line presentation summary for a credit card row on `/assets`.
final class CreditCardListSummary {
  const CreditCardListSummary({
    this.scheduleText,
    this.isOverdue = false,
    required this.effectiveTotalLimit,
    required this.usableLimit,
    required this.isSharedLimit,
    required this.issuedRemainingAmount,
  });

  /// Repayment due / urgency or statement day prompt (e.g. `已逾期 3 天`,
  /// `今日还款`, `05-28 还款(剩5天)`, `05-28 还款`, `05-10 出账`).
  final String? scheduleText;
  final bool isOverdue;

  final BigInt effectiveTotalLimit;
  final BigInt usableLimit;
  final bool isSharedLimit;

  /// Sum of unpaid `remainingAmount` across already-issued statement periods.
  final BigInt issuedRemainingAmount;
}

/// Pure builder for [CreditCardListSummary] (`BigInt`-only, zero `double`).
CreditCardListSummary buildCreditCardListSummary({
  required Asset card,
  required List<Asset> allCreditCards,
  required List<CreditCardRecord> cardRecords,
  required RateTable rateTable,
  required DateTime today,
}) {
  final info = _safeCreditInfo(card.creditInfo);
  final extra = _safeAssetExtra(card.extraInfo);
  final nowMs = today.millisecondsSinceEpoch;
  final today0 = DateTime(today.year, today.month, today.day);

  final groupCards = <SharedGroupCard>[
    for (final c in allCreditCards)
      SharedGroupCard(
        id: c.id,
        balanceMinor: c.balanceMinor,
        initMoneyMinor: c.initMoneyMinor,
        status: c.status,
        currency: c.currency,
        creditInfo: _safeCreditInfo(c.creditInfo),
        extraInfo: _safeAssetExtra(c.extraInfo),
      ),
  ];
  final targetGroupCard = SharedGroupCard(
    id: card.id,
    balanceMinor: card.balanceMinor,
    initMoneyMinor: card.initMoneyMinor,
    status: card.status,
    currency: card.currency,
    creditInfo: info,
    extraInfo: extra,
  );
  final shared = calculateSharedLimit(
    targetCard: targetGroupCard,
    allCards: groupCards.isEmpty
        ? <SharedGroupCard>[targetGroupCard]
        : groupCards,
    nowMs: nowMs,
    rateTable: rateTable,
  );

  var issuedRemaining = BigInt.zero;
  String? scheduleText;
  var isOverdue = false;

  if (info.configured) {
    final combined = allocateAllCreditStatements(
      creditInfo: info,
      cardBalanceMinor: card.balanceMinor,
      records: cardRecords,
      cardId: card.id,
      today: today,
      cardCreateDateMs: card.createDate,
    );
    final unpaidIssued =
        combined
            .where((i) => i.isIssued && i.remainingAmount > BigInt.zero)
            .toList()
          ..sort(
            (a, b) => a.period.statementDate.compareTo(b.period.statementDate),
          );
    for (final item in unpaidIssued) {
      issuedRemaining += item.remainingAmount;
    }

    final active = currentCreditPeriodForToday(creditInfo: info, today: today);
    if (unpaidIssued.isNotEmpty) {
      final earliest = unpaidIssued.first;
      if (earliest.period.hasRepaymentSchedule) {
        final due0 = DateTime(
          earliest.period.dueDate.year,
          earliest.period.dueDate.month,
          earliest.period.dueDate.day,
        );
        final diffDays = due0.difference(today0).inDays;
        if (diffDays < 0) {
          scheduleText = '已逾期 ${-diffDays} 天';
          isOverdue = true;
        } else if (diffDays == 0) {
          scheduleText = '今日还款';
        } else {
          scheduleText =
              '${_twoDigits(due0.month)}-${_twoDigits(due0.day)} 还款(剩$diffDays天)';
        }
      } else {
        scheduleText =
            '${_twoDigits(active.statementDate.month)}-${_twoDigits(active.statementDate.day)} 出账';
      }
    } else if (info.hasRepaymentSchedule) {
      final prevPeriod = adjacentCreditPeriod(
        current: active,
        creditInfo: info,
        delta: -1,
      );
      final prevItem = combined
          .where(
            (i) =>
                i.period.year == prevPeriod.year &&
                i.period.periodIndex == prevPeriod.periodIndex,
          )
          .firstOrNull;
      final prevDue0 = DateTime(
        prevPeriod.dueDate.year,
        prevPeriod.dueDate.month,
        prevPeriod.dueDate.day,
      );
      final DateTime nextDue;
      if (!today0.isAfter(prevDue0) &&
          card.balanceMinor < BigInt.zero &&
          !(prevItem?.isPaidOff ?? false)) {
        nextDue = prevDue0;
      } else {
        final activeDue0 = DateTime(
          active.dueDate.year,
          active.dueDate.month,
          active.dueDate.day,
        );
        if (!today0.isAfter(activeDue0)) {
          nextDue = activeDue0;
        } else {
          final nextPeriod = adjacentCreditPeriod(
            current: active,
            creditInfo: info,
            delta: 1,
          );
          nextDue = DateTime(
            nextPeriod.dueDate.year,
            nextPeriod.dueDate.month,
            nextPeriod.dueDate.day,
          );
        }
      }
      scheduleText =
          '${_twoDigits(nextDue.month)}-${_twoDigits(nextDue.day)} 还款';
    } else {
      scheduleText =
          '${_twoDigits(active.statementDate.month)}-${_twoDigits(active.statementDate.day)} 出账';
    }
  } else if (!info.repaymentAfterBillDay && info.repaymentDay != unsetDay) {
    final currClamped = clampRepaymentDay(
      info.repaymentDay,
      today0.year,
      today0.month,
    );
    final DateTime nextDue;
    if (currClamped >= today0.day) {
      nextDue = DateTime(today0.year, today0.month, currClamped);
    } else {
      final nextYear = today0.month == 12 ? today0.year + 1 : today0.year;
      final nextMonth = today0.month == 12 ? 1 : today0.month + 1;
      final nextClamped = clampRepaymentDay(
        info.repaymentDay,
        nextYear,
        nextMonth,
      );
      nextDue = DateTime(nextYear, nextMonth, nextClamped);
    }
    scheduleText = '${_twoDigits(nextDue.month)}-${_twoDigits(nextDue.day)} 还款';
  }

  return CreditCardListSummary(
    scheduleText: scheduleText,
    isOverdue: isOverdue,
    effectiveTotalLimit: shared.targetEffectiveTotalLimit,
    usableLimit: shared.targetUsableLimit,
    isSharedLimit: shared.isShared,
    issuedRemainingAmount: issuedRemaining,
  );
}

/// Synchronous-first reactive list summary for [card] on `/assets`.
final creditCardListSummaryProvider =
    Provider.family<CreditCardListSummary, Asset>((ref, card) {
      final allCards = ref.watch(allCreditCardsProvider).value ?? <Asset>[card];
      final currencies = ref.watch(currenciesProvider).value ?? const [];
      final rawRecords =
          ref.watch(creditCardRecordsProvider(card.id)).value ?? const [];
      final rateTable = RateTable.usable([
        for (final c in currencies)
          (code: c.code, rateToAnchor: c.rateToAnchor),
      ]);
      return buildCreditCardListSummary(
        card: card,
        allCreditCards: allCards,
        cardRecords: rawRecords.map(toCreditCardRecord).toList(growable: false),
        rateTable: rateTable,
        today: DateTime.now(),
      );
    });

/// Dynamic calendar repayment badge days (`1..31`) in `(year, month)` for the
/// current active book, unified with default / FIFO credit debt allocation
/// (`docs/modules/calendar.md` R5).
final calendarPendingRepaymentDaysProvider =
    Provider.family<Set<int>, ({int year, int month})>((ref, ym) {
      final bookId = ref.watch(currentBookIdProvider).value ?? 1;
      final assets = ref.watch(assetsProvider).value ?? const <Asset>[];
      final assetBooks =
          ref.watch(assetBooksProvider).value ?? const <AssetBook>[];
      final allCreditRecords =
          ref.watch(allCreditCardRecordsProvider).value ??
          const <LedgerRecord>[];

      final boundBooksByAsset = <int, Set<int>>{};
      for (final link in assetBooks) {
        (boundBooksByAsset[link.assetId] ??= <int>{}).add(link.bookId);
      }

      final activeCards = <Asset>[];
      for (final a in assets) {
        if (a.type != AssetType.credit || a.status != AssetStatus.active) {
          continue;
        }
        final bound = boundBooksByAsset[a.id];
        if (bound != null && bound.isNotEmpty && !bound.contains(bookId)) {
          continue;
        }
        if (a.balanceMinor < BigInt.zero) {
          activeCards.add(a);
        }
      }
      if (activeCards.isEmpty) return const <int>{};

      final activeCardIds = <int>{for (final c in activeCards) c.id};
      final recordsByCard = <int, List<CreditCardRecord>>{};
      for (final raw in allCreditRecords) {
        final touchesA = activeCardIds.contains(raw.assetId);
        final touchesF =
            raw.fromAssetId != raw.assetId &&
            activeCardIds.contains(raw.fromAssetId);
        final touchesT =
            raw.toAssetId != raw.assetId &&
            raw.toAssetId != raw.fromAssetId &&
            activeCardIds.contains(raw.toAssetId);
        if (!touchesA && !touchesF && !touchesT) continue;
        final mapped = toCreditCardRecord(raw);
        if (touchesA) {
          (recordsByCard[raw.assetId] ??= <CreditCardRecord>[]).add(mapped);
        }
        if (touchesF) {
          (recordsByCard[raw.fromAssetId] ??= <CreditCardRecord>[]).add(mapped);
        }
        if (touchesT) {
          (recordsByCard[raw.toAssetId] ??= <CreditCardRecord>[]).add(mapped);
        }
      }

      final today = DateTime.now();
      final days = <int>{};
      for (final card in activeCards) {
        days.addAll(
          resolveCalendarPendingRepaymentDays(
            creditInfo: card.creditInfo,
            extraInfo: card.extraInfo,
            cardId: card.id,
            cardBalanceMinor: card.balanceMinor,
            cardCreateDateMs: card.createDate,
            cardRecords: recordsByCard[card.id] ?? const <CreditCardRecord>[],
            targetYear: ym.year,
            targetMonth: ym.month,
            today: today,
          ),
        );
      }
      return days;
    });
