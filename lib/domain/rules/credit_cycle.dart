import '../../core/failure.dart';
import '../ledger/asset_json.dart';
import '../model/codes.dart';
import 'asset_overview.dart';
import 'calendar.dart';

export 'asset_overview.dart'
    show
        CreditCardRecord,
        CreditStatementItem,
        CreditStatementPeriod,
        SharedTopologyNode,
        adjacentCreditPeriod,
        anchorDay,
        computeDueDate,
        computeDueDateRange,
        currentCreditPeriodForToday,
        daysInMonth,
        sanitizeSharedLimitTopology;

/// Pure domain rules for credit account statement cycles, shared credit pools,
/// dynamic calendar repayment badges, and annual fee progress
/// (`docs/modules/credit-account.md` R1..R8).

/// Computes the [CreditStatementPeriod] for [year] and [month] (`1..12`) (R1, R2).
CreditStatementPeriod computePeriod({
  required int year,
  required int month,
  required int billDay,
  required int repaymentDay,
  int repaymentDayEnd = unsetDay,
  required bool repaymentAfterBillDay,
  required bool billDayCounted,
}) => sharedComputeCreditPeriod(
  year: year,
  month: month,
  billDay: billDay,
  repaymentDay: repaymentDay,
  repaymentDayEnd: repaymentDayEnd,
  repaymentAfterBillDay: repaymentAfterBillDay,
  billDayCounted: billDayCounted,
);

/// Computes the statement amount and breakdown for a single period (R3 / P-02).
({
  BigInt statementAmount,
  BigInt installmentAmount,
  BigInt normalAmount,
  int billCount,
})
calculatePeriodStatement({
  required CreditStatementPeriod period,
  required Iterable<CreditCardRecord> recordsInWindow,
  required Map<String, CreditCardRecord> recordsById,
  required int cardId,
}) => calculatePeriodStatementKernel(
  period: period,
  recordsInWindow: recordsInWindow,
  recordsById: recordsById,
  cardId: cardId,
);

/// Single-source dual-mode (`newestFirst` / `fifo`) credit statement allocator
/// across all constructed statement cycles (R4).
List<CreditStatementItem> allocateAllCreditStatements({
  required CreditInfo creditInfo,
  required BigInt cardBalanceMinor,
  required Iterable<CreditCardRecord> records,
  required int cardId,
  required DateTime today,
  int? minIncludeYear,
  int? maxIncludeYear,
  int? cardCreateDateMs,
}) => sharedAllocateAllCreditStatements(
  creditInfo: creditInfo,
  cardBalanceMinor: cardBalanceMinor,
  records: records,
  cardId: cardId,
  today: today,
  minIncludeYear: minIncludeYear,
  maxIncludeYear: maxIncludeYear,
  cardCreateDateMs: cardCreateDateMs,
);

/// Computes all credit statement items for [selectedYear] using the card's
/// configured [CreditInfo.allocationMode] (`newestFirst` or `fifo`) (R4).
List<CreditStatementItem> calculateCreditStatements({
  required CreditInfo creditInfo,
  required BigInt cardBalanceMinor,
  required Iterable<CreditCardRecord> records,
  required int cardId,
  required int selectedYear,
  required DateTime today,
  int? cardCreateDateMs,
}) {
  final all = sharedAllocateAllCreditStatements(
    creditInfo: creditInfo,
    cardBalanceMinor: cardBalanceMinor,
    records: records,
    cardId: cardId,
    today: today,
    minIncludeYear: selectedYear,
    maxIncludeYear: selectedYear,
    cardCreateDateMs: cardCreateDateMs,
  );
  return all
      .where((item) => item.period.statementDate.year == selectedYear)
      .toList()
    ..sort((a, b) => b.period.periodIndex.compareTo(a.period.periodIndex));
}

/// Whether [item] is an unstarted future statement period with zero activity
/// as of [today].
bool isFutureEmptyCreditStatement(CreditStatementItem item, DateTime today) {
  if (item.isIssued) return false;
  final todayDate = DateTime(today.year, today.month, today.day);
  final startDate = DateTime(
    item.period.start.year,
    item.period.start.month,
    item.period.start.day,
  );
  if (!todayDate.isBefore(startDate)) return false;
  return item.billCount == 0 &&
      item.statementAmount == BigInt.zero &&
      item.repaidAmount == BigInt.zero &&
      item.remainingAmount == BigInt.zero &&
      item.installmentAmount == BigInt.zero;
}

/// Filters [statements] by hiding future unstarted empty periods unless
/// [includeFutureEmpty] is `true`, returning both the displayed list and the
/// total count of future-empty periods in [statements].
({List<CreditStatementItem> visible, int futureEmptyCount})
filterVisibleCreditStatements({
  required List<CreditStatementItem> statements,
  required DateTime today,
  bool includeFutureEmpty = false,
}) {
  var futureEmptyCount = 0;
  final filtered = <CreditStatementItem>[];
  for (final item in statements) {
    final isFutureEmpty = isFutureEmptyCreditStatement(item, today);
    if (isFutureEmpty) {
      futureEmptyCount++;
      if (includeFutureEmpty) {
        filtered.add(item);
      }
    } else {
      filtered.add(item);
    }
  }
  return (visible: filtered, futureEmptyCount: futureEmptyCount);
}

/// Pending repayment banner info (R5).
final class CreditPendingBannerInfo {
  const CreditPendingBannerInfo({
    required this.period,
    required this.remainingAmount,
    required this.overdueDays,
    required this.isOverdue,
  });

  final CreditStatementPeriod period;
  final BigInt remainingAmount;
  final int overdueDays;
  final bool isOverdue;
}

/// Finds the pending repayment banner (R5).
///
/// Rules:
/// - Only shown when selectedYear == currentYear.
/// - Takes the EARLIEST issued period with remainingAmount > 0.
CreditPendingBannerInfo? findPendingRepaymentBanner({
  required List<CreditStatementItem> statementItems,
  required int selectedYear,
  required DateTime today,
}) {
  if (selectedYear != today.year) return null;

  final unpaidIssued =
      statementItems
          .where((i) => i.isIssued && i.remainingAmount > BigInt.zero)
          .toList()
        ..sort(
          (a, b) => a.period.statementDate.compareTo(b.period.statementDate),
        );

  if (unpaidIssued.isEmpty) return null;

  final earliest = unpaidIssued.first;
  if (!earliest.period.hasRepaymentSchedule) {
    return CreditPendingBannerInfo(
      period: earliest.period,
      remainingAmount: earliest.remainingAmount,
      overdueDays: 0,
      isOverdue: false,
    );
  }

  final todayDate = DateTime(today.year, today.month, today.day);
  final dueStartDate = DateTime(
    earliest.period.dueDate.year,
    earliest.period.dueDate.month,
    earliest.period.dueDate.day,
  );

  final isOverdue = todayDate.isAfter(dueStartDate);
  final overdueDays = isOverdue ? todayDate.difference(dueStartDate).inDays : 0;

  return CreditPendingBannerInfo(
    period: earliest.period,
    remainingAmount: earliest.remainingAmount,
    overdueDays: overdueDays,
    isOverdue: isOverdue,
  );
}

/// Single card display balance accounting for installments in arrears (R6).
BigInt calculateCardDisplayBalance(
  BigInt balanceMinor,
  List<UncreditedInstallment>? installments,
) {
  if (installments == null || installments.isEmpty) {
    return balanceMinor;
  }
  var uncreditedInArrears = BigInt.zero;
  for (final inst in installments) {
    if (inst.principalCounted && inst.interestCounted) {
      uncreditedInArrears += inst.principal + inst.interest;
    } else if (inst.principalCounted) {
      uncreditedInArrears += inst.principal;
    } else if (inst.interestCounted) {
      uncreditedInArrears += inst.interest;
    }
  }
  return balanceMinor - uncreditedInArrears;
}

/// Total uncredited installments ignoring cb/ci flags for header summary (R6).
BigInt calculateTotalUncreditedInstallments(
  List<UncreditedInstallment>? installments,
) {
  if (installments == null || installments.isEmpty) {
    return BigInt.zero;
  }
  var total = BigInt.zero;
  for (final inst in installments) {
    total += inst.principal + inst.interest;
  }
  return total;
}

/// Write-side guard ensuring single-level acyclic shared-limit bindings
/// (`docs/modules/credit-account.md` R6).
void validateSharedLimitBinding({
  int? selfId,
  required int? targetPrimaryId,
  int? previousPrimaryId,
  required Iterable<SharedTopologyNode> allAssets,
}) {
  if (targetPrimaryId == null) return;
  if (targetPrimaryId <= 0) {
    throw const Failure(FailureCode.validation, '共享额度主卡须为有效的信用账户');
  }
  if (selfId != null && targetPrimaryId == selfId) {
    throw const Failure(FailureCode.validation, '不能将当前账户设为自身的共享主卡');
  }
  final list = allAssets.toList(growable: false);
  if (selfId != null &&
      list.any(
        (c) =>
            c.id != selfId &&
            c.type == AssetType.credit &&
            c.sharedLimitAssetId == selfId,
      )) {
    throw const Failure(FailureCode.validation, '当前账户下已绑定附属卡，不能再绑定其他主卡');
  }
  final primary = list.where((c) => c.id == targetPrimaryId).firstOrNull;
  if (primary == null || primary.type != AssetType.credit) {
    throw const Failure(FailureCode.validation, '共享额度主卡须为有效的信用账户');
  }
  if (primary.sharedLimitAssetId != null) {
    throw const Failure(FailureCode.validation, '所选账户自身为附属卡，不能作为共享额度主卡');
  }
  if (targetPrimaryId != previousPrimaryId &&
      primary.status != AssetStatus.active) {
    throw const Failure(FailureCode.validation, '不能绑定已隐藏或已结清的信用账户为主卡');
  }
}

/// Write-side guard for managing a primary credit card's shared-limit
/// supplementary card set (`docs/modules/credit-account.md` R6).
void validateSharedLimitMemberSelection({
  required int primaryId,
  required int primaryStatus,
  required int? primarySharedParentId,
  required Set<int> desiredMemberIds,
  required Iterable<SharedTopologyNode> allAssets,
}) {
  if (primarySharedParentId != null) {
    throw const Failure(FailureCode.validation, '当前账户自身为附属卡，不能再绑定其他附属卡');
  }

  final list = allAssets.toList(growable: false);
  final byId = <int, SharedTopologyNode>{for (final c in list) c.id: c};

  final parentsWithChildren = <int>{};
  for (final c in list) {
    if (c.type != AssetType.credit) continue;
    final parentId = c.sharedLimitAssetId;
    if (parentId != null && parentId > 0 && parentId != c.id) {
      parentsWithChildren.add(parentId);
    }
  }

  for (final memberId in desiredMemberIds) {
    if (memberId == primaryId) {
      throw const Failure(FailureCode.validation, '不能将当前账户设为自身的共享附属卡');
    }
    if (memberId <= 0) {
      throw const Failure(FailureCode.validation, '共享额度附属卡须为有效的信用账户');
    }
    final node = byId[memberId];
    if (node == null || node.type != AssetType.credit) {
      throw const Failure(FailureCode.validation, '共享额度附属卡须为有效的信用账户');
    }
    if (parentsWithChildren.contains(memberId)) {
      throw const Failure(FailureCode.validation, '所选账户名下已有附属卡，不能作为共享额度附属卡');
    }

    final isExistingMember = node.sharedLimitAssetId == primaryId;
    if (!isExistingMember) {
      if (primaryStatus != AssetStatus.active) {
        throw const Failure(FailureCode.validation, '已隐藏或已结清的主卡不能新增共享额度附属卡');
      }
      final otherParentId = node.sharedLimitAssetId;
      if (otherParentId != null &&
          otherParentId > 0 &&
          otherParentId != primaryId &&
          otherParentId != memberId) {
        final otherParent = byId[otherParentId];
        if (otherParent != null && otherParent.type == AssetType.credit) {
          throw const Failure(FailureCode.validation, '所选账户已绑定其他共享额度主卡，请先解绑');
        }
      }
      if (node.status != AssetStatus.active) {
        throw const Failure(FailureCode.validation, '不能新绑定已隐藏或已结清的信用账户为附属卡');
      }
    }
  }
}

/// Per-member quota usage snapshot within a shared credit limit pool
/// (`docs/modules/credit-account.md` R6, zero `double`).
final class SharedPoolMemberUsage {
  const SharedPoolMemberUsage({
    required this.assetId,
    required this.isPrimary,
    required this.cardCurrency,
    required this.cardDisplayBalanceMinor,
    required this.occupiedInPrimaryMinor,
    required this.usageBasisPoints,
  });

  final int assetId;
  final bool isPrimary;
  final String cardCurrency;

  /// Member card's signed display balance in [cardCurrency]
  /// (negative = debt/occupied, positive = overpayment/surplus).
  final BigInt cardDisplayBalanceMinor;

  /// Non-negative quota occupied by this member converted to the primary card's
  /// settlement currency (`max(0, -convertedDisplayBalance)`).
  final BigInt occupiedInPrimaryMinor;

  /// Integer basis points in `0..10000` (`10000` == 100%) against
  /// `max(effectiveTotalLimit, sumOccupied)`.
  final int usageBasisPoints;
}

/// Aggregated shared credit pool usage breakdown for segmented bar rendering
/// (`docs/modules/credit-account.md` R6, zero `double`).
final class SharedPoolUsageBreakdown {
  const SharedPoolUsageBreakdown({
    required this.primaryCardId,
    required this.primaryCurrency,
    required this.effectiveTotalLimit,
    required this.usableLimit,
    required this.totalOccupiedInPrimaryMinor,
    required this.denominatorMinor,
    required this.isOverLimit,
    required this.members,
  });

  final int primaryCardId;
  final String primaryCurrency;
  final BigInt effectiveTotalLimit;
  final BigInt usableLimit;
  final BigInt totalOccupiedInPrimaryMinor;
  final BigInt denominatorMinor;
  final bool isOverLimit;
  final List<SharedPoolMemberUsage> members;
}

/// Computes per-member occupied quota and integer basis-point shares (`0..10000`)
/// for a shared credit limit pool rooted at [primaryCard] (R6, zero `double`).
SharedPoolUsageBreakdown calculateSharedPoolUsage({
  required SharedGroupCard primaryCard,
  required List<SharedGroupCard> allCards,
  required int nowMs,
  RateTable? rateTable,
}) {
  final primaryActiveTemp =
      primaryCard.extraInfo?.activeTempAmount(nowMs) ?? BigInt.zero;
  final effectiveTotalLimit = primaryCard.initMoneyMinor + primaryActiveTemp;
  final primaryCurrency = normalizeCurrency(primaryCard.currency) ?? 'CNY';

  final seenIds = <int>{primaryCard.id};
  final groupMembers = <SharedGroupCard>[primaryCard];
  for (final c in allCards) {
    if (c.id != primaryCard.id &&
        c.creditInfo.sharedLimitAssetId == primaryCard.id &&
        seenIds.add(c.id)) {
      groupMembers.add(c);
    }
  }

  final rawRows =
      <
        ({
          int assetId,
          bool isPrimary,
          String cardCurrency,
          BigInt displayBalanceMinor,
          BigInt occupiedInPrimaryMinor,
        })
      >[];
  var groupDisplayBalance = BigInt.zero;
  var totalOccupied = BigInt.zero;

  for (final card in groupMembers) {
    final dispBal = calculateCardDisplayBalance(
      card.balanceMinor,
      card.creditInfo.installments,
    );
    final cardCurrency = normalizeCurrency(card.currency) ?? 'CNY';
    final BigInt convertedDispBal;
    if (rateTable != null && cardCurrency != primaryCurrency) {
      convertedDispBal = rateTable.convert(
        dispBal,
        cardCurrency,
        primaryCurrency,
      );
    } else {
      convertedDispBal = dispBal;
    }
    groupDisplayBalance += convertedDispBal;

    BigInt occupiedInPrimary = BigInt.zero;
    if (dispBal < BigInt.zero) {
      final rawOccupied = -dispBal;
      final convOccupied =
          (rateTable != null && cardCurrency != primaryCurrency)
          ? rateTable.convert(rawOccupied, cardCurrency, primaryCurrency)
          : rawOccupied;
      if (convOccupied > BigInt.zero) {
        occupiedInPrimary = convOccupied;
      }
    }
    totalOccupied += occupiedInPrimary;
    rawRows.add((
      assetId: card.id,
      isPrimary: card.id == primaryCard.id,
      cardCurrency: cardCurrency,
      displayBalanceMinor: dispBal,
      occupiedInPrimaryMinor: occupiedInPrimary,
    ));
  }

  final usableLimit = effectiveTotalLimit + groupDisplayBalance;
  final limitFloor = effectiveTotalLimit > BigInt.zero
      ? effectiveTotalLimit
      : BigInt.zero;
  final denominator = limitFloor >= totalOccupied ? limitFloor : totalOccupied;
  final tenThousand = BigInt.from(10000);

  final memberUsages = <SharedPoolMemberUsage>[
    for (final row in rawRows)
      SharedPoolMemberUsage(
        assetId: row.assetId,
        isPrimary: row.isPrimary,
        cardCurrency: row.cardCurrency,
        cardDisplayBalanceMinor: row.displayBalanceMinor,
        occupiedInPrimaryMinor: row.occupiedInPrimaryMinor,
        usageBasisPoints:
            (denominator <= BigInt.zero ||
                row.occupiedInPrimaryMinor <= BigInt.zero)
            ? 0
            : ((row.occupiedInPrimaryMinor * tenThousand) ~/ denominator)
                  .toInt()
                  .clamp(0, 10000),
      ),
  ];

  return SharedPoolUsageBreakdown(
    primaryCardId: primaryCard.id,
    primaryCurrency: primaryCurrency,
    effectiveTotalLimit: effectiveTotalLimit,
    usableLimit: usableLimit,
    totalOccupiedInPrimaryMinor: totalOccupied,
    denominatorMinor: denominator,
    isOverLimit: usableLimit < BigInt.zero,
    members: List<SharedPoolMemberUsage>.unmodifiable(memberUsages),
  );
}

/// Shared credit limit group computation result (`docs/modules/credit-account.md` R6).
final class SharedLimitResult {
  const SharedLimitResult({
    this.primaryCardId = 0,
    this.primaryCurrency = 'CNY',
    this.memberIds = const <int>[],
    required this.effectiveTotalLimit,
    required this.usableLimit,
    required this.groupDisplayBalance,
    BigInt? targetEffectiveTotalLimit,
    BigInt? targetUsableLimit,
    required this.isShared,
    required this.isPrimary,
  }) : targetEffectiveTotalLimit =
           targetEffectiveTotalLimit ?? effectiveTotalLimit,
       targetUsableLimit = targetUsableLimit ?? usableLimit;

  final int primaryCardId;
  final String primaryCurrency;
  final List<int> memberIds;

  /// Pool total credit limit in [primaryCurrency].
  final BigInt effectiveTotalLimit;

  /// Pool remaining usable limit in [primaryCurrency].
  final BigInt usableLimit;

  /// Sum of member display balances converted to [primaryCurrency].
  final BigInt groupDisplayBalance;

  /// Pool total credit limit converted to the queried target card's currency.
  final BigInt targetEffectiveTotalLimit;

  /// Pool remaining usable limit converted to the queried target card's currency.
  final BigInt targetUsableLimit;

  final bool isShared;
  final bool isPrimary;
}

/// Shared card representation for limit calculations.
final class SharedGroupCard {
  const SharedGroupCard({
    required this.id,
    required this.balanceMinor,
    required this.initMoneyMinor,
    this.status = AssetStatus.active,
    this.currency,
    required this.creditInfo,
    this.extraInfo,
  });

  final int id;
  final BigInt balanceMinor;
  final BigInt initMoneyMinor;
  final int status;
  final String? currency;
  final CreditInfo creditInfo;
  final AssetExtra? extraInfo;
}

/// Computes shared limit for [targetCard] across [allCards]
/// (`docs/modules/credit-account.md` R6).
SharedLimitResult calculateSharedLimit({
  required SharedGroupCard targetCard,
  required List<SharedGroupCard> allCards,
  required int nowMs,
  RateTable? rateTable,
}) {
  final targetInfo = targetCard.creditInfo;
  final sharedParentId = targetInfo.sharedLimitAssetId;
  final targetCurrency = normalizeCurrency(targetCard.currency) ?? 'CNY';

  SharedGroupCard primary;
  bool isShared = false;
  bool isPrimary = false;

  if (sharedParentId != null &&
      sharedParentId > 0 &&
      sharedParentId != targetCard.id) {
    final found = allCards.where((c) => c.id == sharedParentId).firstOrNull;
    if (found != null &&
        found.id != targetCard.id &&
        found.creditInfo.sharedLimitAssetId == null) {
      primary = found;
      isShared = true;
      isPrimary = false;
    } else {
      // Broken link, self-loop, or multi-hop/cyclic secondary target: fall back
      // safely to single-card independent limit.
      primary = targetCard;
      isShared = false;
      isPrimary = true;
    }
  } else if (sharedParentId != null) {
    primary = targetCard;
    isShared = false;
    isPrimary = true;
  } else {
    final secondaries = allCards
        .where(
          (c) =>
              c.id != targetCard.id &&
              c.creditInfo.sharedLimitAssetId == targetCard.id,
        )
        .toList();
    if (secondaries.isNotEmpty) {
      primary = targetCard;
      isShared = true;
      isPrimary = true;
    } else {
      primary = targetCard;
      isShared = false;
      isPrimary = true;
    }
  }

  if (!isShared) {
    final targetActiveTemp =
        targetCard.extraInfo?.activeTempAmount(nowMs) ?? BigInt.zero;
    final singleEffectiveLimit = targetCard.initMoneyMinor + targetActiveTemp;
    final dispBal = calculateCardDisplayBalance(
      targetCard.balanceMinor,
      targetCard.creditInfo.installments,
    );
    final singleUsable = singleEffectiveLimit + dispBal;
    return SharedLimitResult(
      primaryCardId: targetCard.id,
      primaryCurrency: targetCurrency,
      memberIds: <int>[targetCard.id],
      effectiveTotalLimit: singleEffectiveLimit,
      usableLimit: singleUsable,
      groupDisplayBalance: dispBal,
      targetEffectiveTotalLimit: singleEffectiveLimit,
      targetUsableLimit: singleUsable,
      isShared: false,
      isPrimary: true,
    );
  }

  final primaryActiveTemp =
      primary.extraInfo?.activeTempAmount(nowMs) ?? BigInt.zero;
  final effectiveTotalLimit = primary.initMoneyMinor + primaryActiveTemp;

  // Include primary first, then all direct supplementary cards (including hidden cards, R6).
  final seenIds = <int>{primary.id};
  final groupMembers = <SharedGroupCard>[primary];
  for (final c in allCards) {
    if (c.id != primary.id &&
        c.creditInfo.sharedLimitAssetId == primary.id &&
        seenIds.add(c.id)) {
      groupMembers.add(c);
    }
  }

  final primaryCurrency = normalizeCurrency(primary.currency) ?? 'CNY';
  var groupDisplayBalance = BigInt.zero;

  for (final card in groupMembers) {
    final dispBal = calculateCardDisplayBalance(
      card.balanceMinor,
      card.creditInfo.installments,
    );
    final cardCurrency = normalizeCurrency(card.currency) ?? 'CNY';
    final BigInt converted;
    if (rateTable != null && cardCurrency != primaryCurrency) {
      converted = rateTable.convert(dispBal, cardCurrency, primaryCurrency);
    } else {
      converted = dispBal;
    }
    groupDisplayBalance += converted;
  }

  final usableLimit = effectiveTotalLimit + groupDisplayBalance;
  final BigInt targetTotalLimit;
  final BigInt targetUsableLimit;
  if (rateTable != null && targetCurrency != primaryCurrency) {
    targetTotalLimit = rateTable.convert(
      effectiveTotalLimit,
      primaryCurrency,
      targetCurrency,
    );
    targetUsableLimit = rateTable.convert(
      usableLimit,
      primaryCurrency,
      targetCurrency,
    );
  } else {
    targetTotalLimit = effectiveTotalLimit;
    targetUsableLimit = usableLimit;
  }

  return SharedLimitResult(
    primaryCardId: primary.id,
    primaryCurrency: primaryCurrency,
    memberIds: List<int>.unmodifiable(groupMembers.map((c) => c.id)),
    effectiveTotalLimit: effectiveTotalLimit,
    usableLimit: usableLimit,
    groupDisplayBalance: groupDisplayBalance,
    targetEffectiveTotalLimit: targetTotalLimit,
    targetUsableLimit: targetUsableLimit,
    isShared: true,
    isPrimary: isPrimary,
  );
}

/// Computes the interest-free days for swiping [today] (R7).
int calculateInterestFreeDays({
  required CreditInfo creditInfo,
  required DateTime today,
}) {
  if (!creditInfo.configured || creditInfo.repaymentDay == unsetDay) return 0;

  final anchorToday = anchorDay(today.year, today.month, creditInfo.billDay);
  final DateTime stmtDate;

  if (today.day < anchorToday) {
    stmtDate = DateTime(today.year, today.month, anchorToday);
  } else if (today.day == anchorToday) {
    if (creditInfo.billDayCounted) {
      stmtDate = DateTime(today.year, today.month, anchorToday);
    } else {
      final nextYear = today.month == 12 ? today.year + 1 : today.year;
      final nextMonth = today.month == 12 ? 1 : today.month + 1;
      final nextAnchor = anchorDay(nextYear, nextMonth, creditInfo.billDay);
      stmtDate = DateTime(nextYear, nextMonth, nextAnchor);
    }
  } else {
    final nextYear = today.month == 12 ? today.year + 1 : today.year;
    final nextMonth = today.month == 12 ? 1 : today.month + 1;
    final nextAnchor = anchorDay(nextYear, nextMonth, creditInfo.billDay);
    stmtDate = DateTime(nextYear, nextMonth, nextAnchor);
  }

  final dueRange = computeDueDateRange(
    statementDate: stmtDate,
    repaymentDay: creditInfo.repaymentDay,
    repaymentDayEnd: creditInfo.repaymentDayEnd,
    repaymentAfterBillDay: creditInfo.repaymentAfterBillDay,
  );
  final dueDate = dueRange.dueDate;
  if (dueDate == null) return 0;

  final todayStart = DateTime(today.year, today.month, today.day);
  final dueStart = DateTime(dueDate.year, dueDate.month, dueDate.day);
  return dueStart.difference(todayStart).inDays + 1;
}

/// Resolves the dynamic set of calendar days (`1..31`) in
/// `([targetYear], [targetMonth])` that still carry unpaid statement debt for
/// a single active credit card (`docs/modules/calendar.md` R5,
/// `docs/modules/credit-account.md` R4/R5).
Set<int> resolveCalendarPendingRepaymentDays({
  required String? creditInfo,
  String? extraInfo,
  required int cardId,
  required BigInt cardBalanceMinor,
  int? cardCreateDateMs,
  required Iterable<CreditCardRecord> cardRecords,
  required int targetYear,
  required int targetMonth,
  required DateTime today,
}) {
  if (cardBalanceMinor >= BigInt.zero) return const <int>{};

  final CreditInfo info;
  try {
    info = CreditInfo.parse(creditInfo);
  } on Failure {
    return const <int>{};
  }

  if (!info.hasRepaymentSchedule) {
    if (!info.configured) {
      final legacyExtraDays = parseRepaymentDays(
        extraInfo,
        targetYear,
        targetMonth,
      );
      return legacyExtraDays.isEmpty
          ? const <int>{}
          : Set<int>.of(legacyExtraDays);
    }
    return const <int>{};
  }

  if (!info.configured) {
    final staticDays = parseRepaymentDays(creditInfo, targetYear, targetMonth);
    return staticDays.isEmpty ? const <int>{} : Set<int>.of(staticDays);
  }

  final allocated = allocateAllCreditStatements(
    creditInfo: info,
    cardBalanceMinor: cardBalanceMinor,
    records: cardRecords,
    cardId: cardId,
    today: today,
    minIncludeYear: targetYear - 1,
    maxIncludeYear: targetYear + 1,
    cardCreateDateMs: cardCreateDateMs,
  );

  var sumAllStatement = BigInt.zero;
  var sumAllRemaining = BigInt.zero;
  final days = <int>{};

  for (final item in allocated) {
    sumAllStatement += item.statementAmount;
    sumAllRemaining += item.remainingAmount;
    if (item.period.hasRepaymentSchedule &&
        item.remainingAmount > BigInt.zero &&
        item.period.dueDate.year == targetYear &&
        item.period.dueDate.month == targetMonth) {
      days.add(item.period.dueDate.day);
    }
  }

  if (info.allocationMode == CreditDebtAllocationMode.newestFirst) {
    if (sumAllStatement == BigInt.zero) {
      return Set<int>.of(
        parseRepaymentDays(creditInfo, targetYear, targetMonth),
      );
    }
    if (sumAllRemaining < -cardBalanceMinor) {
      final active = currentCreditPeriodForToday(
        creditInfo: info,
        today: today,
      );
      final targetYm = targetYear * 12 + targetMonth;
      final todayYm = today.year * 12 + today.month;
      final activeDueYm = active.dueDate.year * 12 + active.dueDate.month;
      if (targetYm >= todayYm && targetYm <= activeDueYm) {
        days.addAll(parseRepaymentDays(creditInfo, targetYear, targetMonth));
      }
    }
  }

  return days;
}

/// Pure evaluation snapshot of a credit card's annual fee progress
/// (`docs/modules/credit-account.md` R8, zero `double`).
final class AnnualFeeProgress {
  const AnnualFeeProgress({
    required this.config,
    required this.cycleStart,
    required this.cycleEnd,
    required this.nextFeeDate,
    required this.swipedCount,
    required this.swipedAmountMinor,
    required this.isWaived,
    required this.remainingCount,
    required this.remainingAmountMinor,
    required this.progressBasisPoints,
  });

  final AnnualFeeConfig config;
  final DateTime cycleStart;
  final DateTime cycleEnd;
  final DateTime nextFeeDate;
  final int swipedCount;
  final BigInt swipedAmountMinor;
  final bool isWaived;
  final int remainingCount;
  final BigInt remainingAmountMinor;

  /// Integer basis points in `0..10000` (`10000` == 100%).
  final int progressBasisPoints;
}

int _clampProgressBasisPoints(BigInt numerator, BigInt denominator) {
  if (denominator <= BigInt.zero || numerator <= BigInt.zero) return 0;
  if (numerator >= denominator) return 10000;
  final bps = ((numerator * BigInt.from(10000)) ~/ denominator).toInt();
  if (bps <= 0) return 0;
  return bps >= 10000 ? 9999 : bps;
}

/// Evaluates conservative bank-aligned annual fee waiver progress for [cardId]
/// (`docs/modules/credit-account.md` R8, zero `double`).
AnnualFeeProgress evaluateAnnualFeeProgress({
  required AnnualFeeConfig config,
  required int cardId,
  required Iterable<CreditCardRecord> allCardRecords,
  Iterable<({int assetId, int startDateMs, BigInt principalMinor})>
      cardInstallments =
      const [],
  required DateTime today,
}) {
  final today0 = DateTime(today.year, today.month, today.day);
  DateTime anniversaryInYear(int year) => DateTime(
    year,
    config.cycleMonth,
    anchorDay(year, config.cycleMonth, config.cycleDay),
  );

  final thisYearStart = anniversaryInYear(today0.year);
  final DateTime cycleStart;
  final DateTime nextFeeDate;
  if (!today0.isBefore(thisYearStart)) {
    cycleStart = thisYearStart;
    nextFeeDate = anniversaryInYear(today0.year + 1);
  } else {
    cycleStart = anniversaryInYear(today0.year - 1);
    nextFeeDate = thisYearStart;
  }
  final cycleEnd = DateTime(
    nextFeeDate.year,
    nextFeeDate.month,
    nextFeeDate.day - 1,
  );

  final cycleStartMs = DateTime(
    cycleStart.year,
    cycleStart.month,
    cycleStart.day,
    0,
    0,
    0,
    0,
  ).millisecondsSinceEpoch;
  final cycleEndMs = DateTime(
    cycleEnd.year,
    cycleEnd.month,
    cycleEnd.day,
    23,
    59,
    59,
    999,
  ).millisecondsSinceEpoch;

  final recordsList = allCardRecords.toList(growable: false);
  final recordsById = <String, CreditCardRecord>{
    for (final r in recordsList) r.id: r,
  };

  var swipedCount = 0;
  var swipedAmountMinor = BigInt.zero;

  for (final r in recordsList) {
    if (r.recordTime < cycleStartMs || r.recordTime > cycleEndMs) continue;

    final isNativeInstallment =
        r.installment != null && r.installment!.trim().isNotEmpty;
    final hasRefundOrigin =
        r.relations?.refunds?.originId != null &&
        r.relations!.refunds!.originId!.trim().isNotEmpty;

    if (r.type == RecordType.expense && r.assetId == cardId) {
      if (isNativeInstallment || hasRefundOrigin) continue;
      final amt = r.amountForCard(cardId);
      if (amt < BigInt.zero) {
        swipedAmountMinor -= amt.abs();
      } else if (amt > BigInt.zero) {
        final net = amt - sumLinkedCardRefunds(r, recordsById, cardId);
        if (net > BigInt.zero) {
          swipedCount += 1;
          swipedAmountMinor += net;
        }
      }
      continue;
    }

    if (r.type == RecordType.reimbursable) {
      final payerId = (r.fromAssetId != null && r.fromAssetId != noRef)
          ? r.fromAssetId
          : r.assetId;
      if (payerId != cardId) continue;
      final amt = r.amountForCard(cardId).abs();
      final net = amt - sumLinkedCardRefunds(r, recordsById, cardId);
      if (net > BigInt.zero) {
        swipedCount += 1;
        swipedAmountMinor += net;
      }
      continue;
    }
  }

  for (final inst in cardInstallments) {
    if (inst.assetId != cardId) continue;
    if (inst.startDateMs < cycleStartMs || inst.startDateMs > cycleEndMs) {
      continue;
    }
    if (inst.principalMinor > BigInt.zero) {
      swipedCount += 1;
      swipedAmountMinor += inst.principalMinor;
    }
  }

  if (swipedAmountMinor < BigInt.zero) {
    swipedAmountMinor = BigInt.zero;
  }

  bool isWaived;
  int remainingCount;
  BigInt remainingAmountMinor;
  int progressBasisPoints;

  switch (config.rule) {
    case AnnualFeeWaiverRule.count:
      isWaived = config.targetCount > 0 && swipedCount >= config.targetCount;
      remainingCount = swipedCount >= config.targetCount
          ? 0
          : config.targetCount - swipedCount;
      remainingAmountMinor = BigInt.zero;
      progressBasisPoints = _clampProgressBasisPoints(
        BigInt.from(swipedCount),
        BigInt.from(config.targetCount),
      );
    case AnnualFeeWaiverRule.amount:
      isWaived =
          config.targetAmountMinor > BigInt.zero &&
          swipedAmountMinor >= config.targetAmountMinor;
      remainingCount = 0;
      remainingAmountMinor = swipedAmountMinor >= config.targetAmountMinor
          ? BigInt.zero
          : config.targetAmountMinor - swipedAmountMinor;
      progressBasisPoints = _clampProgressBasisPoints(
        swipedAmountMinor,
        config.targetAmountMinor,
      );
    case AnnualFeeWaiverRule.either:
      final countMet =
          config.targetCount > 0 && swipedCount >= config.targetCount;
      final amountMet =
          config.targetAmountMinor > BigInt.zero &&
          swipedAmountMinor >= config.targetAmountMinor;
      isWaived = countMet || amountMet;
      remainingCount = isWaived || swipedCount >= config.targetCount
          ? 0
          : config.targetCount - swipedCount;
      remainingAmountMinor =
          isWaived || swipedAmountMinor >= config.targetAmountMinor
          ? BigInt.zero
          : config.targetAmountMinor - swipedAmountMinor;
      final countBps = _clampProgressBasisPoints(
        BigInt.from(swipedCount),
        BigInt.from(config.targetCount),
      );
      final amountBps = _clampProgressBasisPoints(
        swipedAmountMinor,
        config.targetAmountMinor,
      );
      progressBasisPoints = isWaived
          ? 10000
          : (countBps > amountBps ? countBps : amountBps);
    case AnnualFeeWaiverRule.rigid:
      isWaived = false;
      remainingCount = 0;
      remainingAmountMinor = BigInt.zero;
      progressBasisPoints = 0;
  }

  return AnnualFeeProgress(
    config: config,
    cycleStart: cycleStart,
    cycleEnd: cycleEnd,
    nextFeeDate: nextFeeDate,
    swipedCount: swipedCount,
    swipedAmountMinor: swipedAmountMinor,
    isWaived: isWaived,
    remainingCount: remainingCount,
    remainingAmountMinor: remainingAmountMinor,
    progressBasisPoints: progressBasisPoints,
  );
}
