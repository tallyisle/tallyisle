import '../ledger/record_extra.dart';
import '../model/codes.dart';
import 'asset_overview.dart' show normalizeCurrency;
import 'debt_rules.dart' show LoanInfo, depositDeductionRecordTimestamp;
import 'fixed_deposit.dart' show recordlessFixedDepositAnchors;

/// A transaction entry used for reconciliation running balance calculation.
final class ReconRecord {
  const ReconRecord({
    required this.id,
    required this.type,
    this.subType = RecordDirection.none,
    required this.moneyMinor,
    this.discountMinor,
    this.recordTime = 0,
    this.assetId = noRef,
    this.fromAssetId = noRef,
    this.toAssetId = noRef,
    this.currency,
  });

  final String id;
  final int type;
  final int subType;
  final BigInt moneyMinor;
  final BigInt? discountMinor;
  final int recordTime;
  final int assetId;
  final int fromAssetId;
  final int toAssetId;
  final CurrencySnapshot? currency;
}

/// Selects the effective transaction amount in the account's target currency
/// according to R3 priority rules.
///
/// Priority:
/// - Target currency `T`: `accountCurrency` (trimmed/uppercase, defaulting to CNY).
/// - Transfer source side (`type == 2 && fromAssetId == accountId`):
///   `sm (sc == T)` -> `bm (bc == T)` -> `am (ac == T)` -> `raw money`.
/// - Everything else (and transfer target side):
///   `am (ac == T)` -> `bm (bc == T)` -> `sm - discount (sc == T)` -> `raw money`.
BigInt selectReconAmount({
  required ReconRecord record,
  required int accountId,
  String? accountCurrency,
  bool isDebtAccount = false,
}) {
  final target = (accountCurrency != null && accountCurrency.trim().isNotEmpty)
      ? accountCurrency.trim().toUpperCase()
      : 'CNY';
  final curr = record.currency;
  final discMinor =
      record.discountMinor != null && record.discountMinor! > BigInt.zero
      ? record.discountMinor!
      : BigInt.zero;
  if (curr == null || !curr.isValid) {
    final isGrossInflowWithoutSnap =
        (isDebtAccount && record.type == RecordType.repay) ||
        (record.type == RecordType.transfer && record.toAssetId == accountId);
    return isGrossInflowWithoutSnap
        ? record.moneyMinor + discMinor
        : record.moneyMinor;
  }

  final sc = normalizeCurrency(curr.sourceCode);
  final bc = normalizeCurrency(curr.baseCode);
  final ac = normalizeCurrency(curr.assetCode);

  if (isDebtAccount) {
    if (sc == target) return curr.sourceGross;
    if (ac == target && curr.assetNet != null) {
      if (record.type == RecordType.repay &&
          curr.assetDiscount != null &&
          curr.assetDiscount! > BigInt.zero) {
        return curr.assetNet! + curr.assetDiscount!;
      }
      return curr.assetNet!;
    }
    if (bc == target && curr.baseAmount != null) {
      if (record.type == RecordType.repay &&
          curr.baseDiscount != null &&
          curr.baseDiscount! > BigInt.zero) {
        return curr.baseAmount! + curr.baseDiscount!;
      }
      return curr.baseAmount!;
    }
    return curr.sourceGross;
  }

  final isTransferSource =
      record.type == RecordType.transfer && record.fromAssetId == accountId;
  final isTransferTarget =
      record.type == RecordType.transfer && record.toAssetId == accountId;

  if (isTransferSource) {
    if (sc == target) return curr.sourceGross;
    if (bc == target && curr.baseAmount != null) {
      return curr.baseAmount!;
    }
    if (ac == target && curr.assetNet != null) {
      return curr.assetNet!;
    }
    return record.moneyMinor;
  } else if (isTransferTarget) {
    if (ac == target && curr.assetNet != null) {
      return curr.assetNet!;
    }
    if (bc == target && curr.baseAmount != null) {
      return curr.baseAmount! + (curr.baseDiscount ?? BigInt.zero);
    }
    if (sc == target) {
      return curr.sourceGross + discMinor;
    }
    return record.moneyMinor + discMinor;
  } else {
    if (ac == target && curr.assetNet != null) {
      return curr.assetNet!;
    }
    if (bc == target && curr.baseAmount != null) {
      return curr.baseAmount!;
    }
    if (sc == target) {
      return curr.sourceGross - (record.discountMinor ?? BigInt.zero);
    }
    return record.moneyMinor;
  }
}

/// Returns the forward balance delta applied to [accountId] by [record].
///
/// Aligned with `balanceEffects` in `lib/domain/ledger/effects.dart` for
/// ordinary/credit accounts, and with debt remaining principal (`>= 0`) when
/// [isDebtAccount] is `true`.
BigInt recordForwardDelta({
  required ReconRecord record,
  required int accountId,
  String? accountCurrency,
  bool isDebtAccount = false,
}) {
  final amt = selectReconAmount(
    record: record,
    accountId: accountId,
    accountCurrency: accountCurrency,
    isDebtAccount: isDebtAccount,
  );

  if (isDebtAccount) {
    switch (record.type) {
      case RecordType.borrowIn: // 5 (debt is fromAssetId)
        return record.fromAssetId == accountId ? amt : BigInt.zero;
      case RecordType.lendOut: // 6 (debt is toAssetId)
        return record.toAssetId == accountId ? amt : BigInt.zero;
      case RecordType.repay: // 7 (debt is toAssetId)
        return record.toAssetId == accountId ? -amt : BigInt.zero;
      case RecordType.collect: // 8 (debt is fromAssetId)
        return record.fromAssetId == accountId ? -amt : BigInt.zero;
      default:
        return BigInt.zero;
    }
  }

  switch (record.type) {
    case RecordType.expense: // 0
    case RecordType.installmentPrincipal: // 14
    case RecordType.fee: // 12
      // Negative amounts (e.g. refund child) add back.
      if (record.assetId == accountId) {
        return -amt;
      }
      return BigInt.zero;

    case RecordType.income: // 1
    case RecordType.reimburseReceipt: // 15
    case RecordType.depositInterest: // 17
      if (record.assetId == accountId) {
        return amt;
      }
      return BigInt.zero;

    case RecordType.transfer: // 2
      if (record.fromAssetId == record.toAssetId) {
        return BigInt.zero; // self-transfer
      }
      if (record.fromAssetId == accountId) {
        return -amt;
      }
      if (record.toAssetId == accountId) {
        return amt;
      }
      return BigInt.zero; // dirty or unrelated

    case RecordType.reimbursable: // 3
      // Paying account is `fromAssetId`, falling back to legacy migrated
      // `assetId` when `fromAssetId == -1` (`C-04`).
      final payerId = record.fromAssetId != noRef
          ? record.fromAssetId
          : record.assetId;
      if (payerId == accountId) {
        return -amt;
      }
      return BigInt.zero;

    case RecordType.balanceAdjust: // 4
      if (record.fromAssetId == accountId ||
          (record.fromAssetId == noRef && record.assetId == accountId)) {
        return record.moneyMinor;
      }
      return BigInt.zero;

    case RecordType.borrowIn: // 5
    case RecordType.collect: // 8
      if (record.toAssetId == accountId) {
        return amt;
      }
      return BigInt.zero;

    case RecordType.lendOut: // 6
    case RecordType.repay: // 7
      if (record.fromAssetId == accountId) {
        return -amt;
      }
      return BigInt.zero;

    case RecordType.debtInterest: // 10
      if (record.subType == RecordDirection.expense &&
          record.fromAssetId == accountId) {
        return -amt;
      }
      if (record.subType == RecordDirection.income &&
          record.toAssetId == accountId) {
        return amt;
      }
      return BigInt.zero;

    case RecordType.reimburseDiff: // 11
      if (record.assetId == accountId) {
        if (record.subType == RecordDirection.expense) {
          return -amt;
        }
        if (record.subType == RecordDirection.income) {
          return amt;
        }
      }
      // Unknown sub_type keeps balance (docs/modules/reconciliation.md R2).
      return BigInt.zero;

    case RecordType.advanceIncome: // 9
    case RecordType.advanceExpense: // 16
    case RecordType.billInstallment: // 13
    default:
      return BigInt.zero;
  }
}

/// Computes the balance AFTER each record by walking backward from [currentBalance] (R2),
/// or forward across principal bills when [isDebtAccount] is `true`.
/// [records] must be sorted newest-first (`record_time DESC, record_id DESC`).
/// Returns a map from `record.id` to the balance immediately after that record occurred.
Map<String, BigInt> computeReconciliationBalances({
  required BigInt currentBalance,
  required int accountId,
  String? accountCurrency,
  bool isDebtAccount = false,
  String? fixedDepositInfo,
  String? loanInfo,
  Map<String, int> deductionRecordTimesById = const <String, int>{},
  required List<ReconRecord> records,
}) {
  final result = <String, BigInt>{};
  if (isDebtAccount) {
    LoanInfo? parsedLoan;
    if (loanInfo != null && loanInfo.trim().isNotEmpty) {
      try {
        parsedLoan = LoanInfo.parse(loanInfo);
      } on Object {
        parsedLoan = null;
      }
    }

    final presentRecordIds = <String>{for (final r in records) r.id};
    int? oldestPrincipalTimeMs;
    int? newestPrincipalTimeMs;
    for (final r in records) {
      final isPrincipal =
          r.type == RecordType.borrowIn ||
          r.type == RecordType.lendOut ||
          r.type == RecordType.repay ||
          r.type == RecordType.collect;
      if (!isPrincipal) continue;
      if (oldestPrincipalTimeMs == null ||
          r.recordTime < oldestPrincipalTimeMs) {
        oldestPrincipalTimeMs = r.recordTime;
      }
      if (newestPrincipalTimeMs == null ||
          r.recordTime > newestPrincipalTimeMs) {
        newestPrincipalTimeMs = r.recordTime;
      }
    }
    var newestPrincipalTailTimeMs = newestPrincipalTimeMs;
    if (newestPrincipalTimeMs != null) {
      for (final r in records) {
        if (r.type == RecordType.debtInterest &&
            r.recordTime == newestPrincipalTimeMs + 1) {
          newestPrincipalTailTimeMs = r.recordTime;
          break;
        }
      }
    }

    final inlineDeductionByRecordId = <String, BigInt>{};
    final anchors = <({int timeMs, BigInt deltaMinor, bool isWriteOff})>[];

    if (parsedLoan != null && parsedLoan.isDeposit) {
      for (final entry in parsedLoan.expenseEntries) {
        if (presentRecordIds.contains(entry.recordId)) {
          inlineDeductionByRecordId[entry.recordId] = entry.amountMinor;
          continue;
        }
        final int effectiveTimeMs;
        final liveTime = deductionRecordTimesById[entry.recordId];
        final rawTime = (liveTime != null && liveTime > 0)
            ? liveTime
            : entry.timeMs;
        if (rawTime != null && rawTime > 0) {
          effectiveTimeMs = rawTime % 1000 == 0
              ? depositDeductionRecordTimestamp(rawTime)
              : rawTime;
        } else if (parsedLoan.settledAtMs != null &&
            parsedLoan.settledAtMs! > 0) {
          effectiveTimeMs = parsedLoan.settledAtMs!;
        } else if (parsedLoan.startDate > 0) {
          effectiveTimeMs = depositDeductionRecordTimestamp(
            parsedLoan.startDate,
          );
        } else {
          effectiveTimeMs = (oldestPrincipalTimeMs ?? 0) + 1;
        }
        anchors.add((
          timeMs: effectiveTimeMs,
          deltaMinor: -entry.amountMinor,
          isWriteOff: false,
        ));
      }

      if (parsedLoan.deductionMinor != null &&
          parsedLoan.deductionMinor! > BigInt.zero) {
        final dedRid = parsedLoan.deductionRecordId;
        if (dedRid != null && presentRecordIds.contains(dedRid)) {
          inlineDeductionByRecordId[dedRid] = parsedLoan.deductionMinor!;
        } else {
          final liveDedTime = dedRid == null
              ? null
              : deductionRecordTimesById[dedRid];
          final int effectiveSettleMs;
          if (liveDedTime != null && liveDedTime > 0) {
            effectiveSettleMs = liveDedTime % 1000 == 0
                ? depositDeductionRecordTimestamp(liveDedTime)
                : liveDedTime;
          } else {
            final rawSettleMs =
                (parsedLoan.settledAtMs != null && parsedLoan.settledAtMs! > 0)
                ? parsedLoan.settledAtMs!
                : ((newestPrincipalTailTimeMs ?? 0) + 1);
            effectiveSettleMs =
                newestPrincipalTimeMs != null &&
                    rawSettleMs <= newestPrincipalTimeMs
                ? newestPrincipalTailTimeMs! + 1
                : rawSettleMs;
          }
          anchors.add((
            timeMs: effectiveSettleMs,
            deltaMinor: -parsedLoan.deductionMinor!,
            isWriteOff: false,
          ));
        }
      }
    }

    if (parsedLoan != null &&
        parsedLoan.manualSettled &&
        currentBalance <= BigInt.zero) {
      final rawSettleMs =
          (parsedLoan.settledAtMs != null && parsedLoan.settledAtMs! > 0)
          ? parsedLoan.settledAtMs!
          : ((newestPrincipalTailTimeMs ?? 0) + 1);
      final effectiveWriteOffMs =
          newestPrincipalTimeMs != null && rawSettleMs <= newestPrincipalTimeMs
          ? newestPrincipalTailTimeMs! + 1
          : rawSettleMs;
      anchors.add((
        timeMs: effectiveWriteOffMs,
        deltaMinor: BigInt.zero,
        isWriteOff: true,
      ));
    }

    anchors.sort((a, b) => a.timeMs.compareTo(b.timeMs));

    var running = BigInt.zero;
    var anchorIdx = 0;
    for (final record in records.reversed) {
      while (anchorIdx < anchors.length &&
          anchors[anchorIdx].timeMs <= record.recordTime) {
        final anchor = anchors[anchorIdx];
        if (anchor.isWriteOff) {
          if (running > BigInt.zero) running = BigInt.zero;
        } else {
          running += anchor.deltaMinor;
        }
        anchorIdx++;
      }
      final inlineDed = inlineDeductionByRecordId[record.id];
      final delta = inlineDed != null
          ? -inlineDed
          : recordForwardDelta(
              record: record,
              accountId: accountId,
              accountCurrency: accountCurrency,
              isDebtAccount: true,
            );
      running = running + delta;
      result[record.id] = running < BigInt.zero ? BigInt.zero : running;
    }
    return result;
  }

  final depositAnchors = recordlessFixedDepositAnchors(fixedDepositInfo);
  var anchorIdx = 0;
  var running = currentBalance;

  for (final record in records) {
    while (anchorIdx < depositAnchors.length &&
        depositAnchors[anchorIdx].timeMs > record.recordTime) {
      running -= depositAnchors[anchorIdx].amountMinor;
      anchorIdx++;
    }
    result[record.id] = running;
    final delta = recordForwardDelta(
      record: record,
      accountId: accountId,
      accountCurrency: accountCurrency,
    );
    running = running - delta;
  }

  return result;
}

final class MonthFlowGroup<T> {
  const MonthFlowGroup({
    required this.year,
    required this.month,
    required this.items,
    required this.inflow,
    required this.outflow,
  });

  final int year;
  final int month;
  final List<T> items;
  final BigInt inflow;
  final BigInt outflow;
}

/// Groups records by natural calendar month, computing that month's inflow and
/// outflow for [accountId].
List<MonthFlowGroup<T>> groupRecordsByMonth<T>({
  required List<T> records,
  required int Function(T item) getRecordTime,
  required BigInt Function(T item) getDelta,
}) {
  final groups = <MonthFlowGroup<T>>[];
  if (records.isEmpty) return groups;

  int? currentYear;
  int? currentMonth;
  var currentItems = <T>[];
  var inflow = BigInt.zero;
  var outflow = BigInt.zero;

  void flush() {
    if (currentItems.isNotEmpty &&
        currentYear != null &&
        currentMonth != null) {
      groups.add(
        MonthFlowGroup<T>(
          year: currentYear,
          month: currentMonth,
          items: currentItems,
          inflow: inflow,
          outflow: outflow,
        ),
      );
    }
  }

  for (final record in records) {
    final date = DateTime.fromMillisecondsSinceEpoch(getRecordTime(record));
    if (date.year != currentYear || date.month != currentMonth) {
      flush();
      currentYear = date.year;
      currentMonth = date.month;
      currentItems = [];
      inflow = BigInt.zero;
      outflow = BigInt.zero;
    }
    currentItems.add(record);
    final delta = getDelta(record);
    if (delta > BigInt.zero) {
      inflow += delta;
    } else if (delta < BigInt.zero) {
      outflow += -delta;
    }
  }
  flush();
  return groups;
}

/// A natural calendar month window (`YYYY-MM-01 00:00:00.000` through
/// `YYYY-MM-lastDay 23:59:59.999`).
final class NaturalMonthPeriod {
  const NaturalMonthPeriod({required this.year, required this.month})
    : assert(month >= 1 && month <= 12);

  final int year;
  final int month;

  /// Inclusive start of the calendar month (`00:00:00.000`).
  DateTime get start => DateTime(year, month, 1, 0, 0, 0, 0);

  /// Inclusive end of the calendar month (`23:59:59.999` on the last day).
  DateTime get end => DateTime(year, month + 1, 0, 23, 59, 59, 999);

  int get startMs => start.millisecondsSinceEpoch;
  int get endMs => end.millisecondsSinceEpoch;

  bool contains(int epochMs) => epochMs >= startMs && epochMs <= endMs;

  NaturalMonthPeriod previous() => month == 1
      ? NaturalMonthPeriod(year: year - 1, month: 12)
      : NaturalMonthPeriod(year: year, month: month - 1);

  NaturalMonthPeriod next() => month == 12
      ? NaturalMonthPeriod(year: year + 1, month: 1)
      : NaturalMonthPeriod(year: year, month: month + 1);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is NaturalMonthPeriod && year == other.year && month == other.month;

  @override
  int get hashCode => Object.hash(year, month);

  @override
  String toString() => 'NaturalMonthPeriod($year-$month)';
}

/// A single natural-month statement summary for a fund account.
final class FundMonthlyStatementItem {
  const FundMonthlyStatementItem({
    required this.period,
    required this.inflow,
    required this.outflow,
    required this.endingBalance,
    required this.recordCount,
    required this.isCurrentMonth,
    required this.isFutureUnstarted,
  });

  final NaturalMonthPeriod period;
  final BigInt inflow;
  final BigInt outflow;

  /// Net balance change during [period] (`inflow - outflow`).
  BigInt get netDelta => inflow - outflow;

  /// Account balance at [period.endMs], or `null` for future unstarted months
  /// with zero records and zero records after them (rendered as `'—'`).
  final BigInt? endingBalance;

  final int recordCount;
  final bool isCurrentMonth;
  final bool isFutureUnstarted;
}

/// Computes natural-month statements (`12..1`, newest-first) for [selectedYear]
/// by walking backward from [currentBalance] in O(N + 12).
///
/// [records] must be sorted newest-first (`record_time DESC, record_id DESC`).
/// Uses [recordForwardDelta] & [selectReconAmount] so every month's ending
/// balance and inflow/outflow match [computeReconciliationBalances] and
/// multi-currency `sc/ac/bc` snapshots 100%.
List<FundMonthlyStatementItem> calculateFundMonthlyStatements({
  required BigInt currentBalance,
  required int accountId,
  String? accountCurrency,
  String? fixedDepositInfo,
  required List<ReconRecord> records,
  required int selectedYear,
  required DateTime today,
}) {
  final todayDate = DateTime(today.year, today.month, today.day);
  final depositAnchors = recordlessFixedDepositAnchors(fixedDepositInfo);
  var anchorIdx = 0;
  var running = currentBalance;
  var idx = 0;

  // Roll back all records and recordless Mode B1 deposits strictly newer than
  // the end of selectedYear.
  final yearEndMs = NaturalMonthPeriod(year: selectedYear, month: 12).endMs;
  while (idx < records.length && records[idx].recordTime > yearEndMs) {
    running -= recordForwardDelta(
      record: records[idx],
      accountId: accountId,
      accountCurrency: accountCurrency,
    );
    idx++;
  }
  while (anchorIdx < depositAnchors.length &&
      depositAnchors[anchorIdx].timeMs > yearEndMs) {
    running -= depositAnchors[anchorIdx].amountMinor;
    anchorIdx++;
  }

  final items = <FundMonthlyStatementItem>[];
  for (var m = 12; m >= 1; m--) {
    final period = NaturalMonthPeriod(year: selectedYear, month: m);
    final startMs = period.startMs;
    final endMs = period.endMs;

    // Guard against any records or deposit anchors still newer than endMs.
    while (idx < records.length && records[idx].recordTime > endMs) {
      running -= recordForwardDelta(
        record: records[idx],
        accountId: accountId,
        accountCurrency: accountCurrency,
      );
      idx++;
    }
    while (anchorIdx < depositAnchors.length &&
        depositAnchors[anchorIdx].timeMs > endMs) {
      running -= depositAnchors[anchorIdx].amountMinor;
      anchorIdx++;
    }

    // Because records and depositAnchors are sorted newest-first, any index
    // strictly before idx / anchorIdx occurred after period.endMs.
    final hasRecordsAfter = idx > 0 || anchorIdx > 0;
    final balanceAtMonthEnd = running;

    var inflow = BigInt.zero;
    var outflow = BigInt.zero;
    var recordCount = 0;

    while (idx < records.length && records[idx].recordTime >= startMs) {
      final r = records[idx];
      final delta = recordForwardDelta(
        record: r,
        accountId: accountId,
        accountCurrency: accountCurrency,
      );
      if (delta > BigInt.zero) {
        inflow += delta;
      } else if (delta < BigInt.zero) {
        outflow += -delta;
      }
      running -= delta;
      recordCount++;
      idx++;
    }
    while (anchorIdx < depositAnchors.length &&
        depositAnchors[anchorIdx].timeMs >= startMs) {
      running -= depositAnchors[anchorIdx].amountMinor;
      anchorIdx++;
    }

    final isCurrentMonth = selectedYear == today.year && m == today.month;
    final isFutureUnstarted = DateTime(selectedYear, m, 1).isAfter(todayDate);
    final endingBalance =
        isFutureUnstarted && recordCount == 0 && !hasRecordsAfter
        ? null
        : balanceAtMonthEnd;

    items.add(
      FundMonthlyStatementItem(
        period: period,
        inflow: inflow,
        outflow: outflow,
        endingBalance: endingBalance,
        recordCount: recordCount,
        isCurrentMonth: isCurrentMonth,
        isFutureUnstarted: isFutureUnstarted,
      ),
    );
  }

  return items;
}

/// Filters [statements] by hiding empty `0-record` months (both past and future
/// unstarted) unless [includeEmpty] is `true`.
///
/// The current calendar month (`item.isCurrentMonth`) is ALWAYS kept visible
/// even when its `recordCount == 0`.
({List<FundMonthlyStatementItem> visible, int hiddenEmptyCount})
filterVisibleFundMonthlyStatements({
  required List<FundMonthlyStatementItem> statements,
  required DateTime today,
  bool includeEmpty = false,
}) {
  var hiddenEmptyCount = 0;
  final visible = <FundMonthlyStatementItem>[];

  for (final item in statements) {
    final isCurrent =
        item.isCurrentMonth ||
        (item.period.year == today.year && item.period.month == today.month);
    final isFoldableEmpty = !isCurrent && item.recordCount == 0;
    if (isFoldableEmpty) {
      hiddenEmptyCount++;
      if (includeEmpty) {
        visible.add(item);
      }
    } else {
      visible.add(item);
    }
  }

  return (visible: visible, hiddenEmptyCount: hiddenEmptyCount);
}

/// Display entry inside a single natural-month or credit-statement flow list
/// (`docs/modules/reconciliation.md` R5).
sealed class AccountFlowDisplayEntry<T> {
  const AccountFlowDisplayEntry();
}

/// An un-folded single transaction row (including an isolated single
/// `type = 15` reimbursement receipt).
final class AccountFlowSingleEntry<T> extends AccountFlowDisplayEntry<T> {
  const AccountFlowSingleEntry({required this.record});

  final T record;
}

/// A contiguous run of `>= 2` reimbursement receipt records (`type = 15`)
/// folded into a single summary row while preserving running-balance step
/// continuity.
final class AccountFlowReimburseReceiptFoldGroup<T>
    extends AccountFlowDisplayEntry<T> {
  const AccountFlowReimburseReceiptFoldGroup({
    required this.groupKey,
    required this.records,
    required this.totalDeltaMinor,
    required this.newestRecordId,
    required this.newestTimeMs,
    required this.oldestTimeMs,
  });

  final String groupKey;
  final List<T> records;
  final BigInt totalDeltaMinor;
  final String newestRecordId;
  final int newestTimeMs;
  final int oldestTimeMs;
}

/// Scans a single natural month's or single credit statement period's [records]
/// (ordered newest-first: `record_time DESC, record_id DESC`) and folds every
/// contiguous run of `>= 2` `RecordType.reimburseReceipt` (`type = 15`) records
/// into an [AccountFlowReimburseReceiptFoldGroup].
///
/// - An isolated single `type = 15` record (run length `== 1`) remains an
///   [AccountFlowSingleEntry].
/// - Any non-`15` record immediately breaks the run so receipts are never
///   pulled across intermediate transactions, preserving monotonic running
///   balance step continuity (`B_before_group + totalDeltaMinor == B_after`).
List<AccountFlowDisplayEntry<T>> groupContiguousReimburseReceipts<T>({
  required List<T> records,
  required String Function(T) getId,
  required int Function(T) getType,
  required int Function(T) getRecordTime,
  required BigInt Function(T) getForwardDelta,
}) {
  if (records.isEmpty) return const [];

  final entries = <AccountFlowDisplayEntry<T>>[];
  var run = <T>[];
  var runDelta = BigInt.zero;

  void flushRun() {
    if (run.isEmpty) return;
    if (run.length == 1) {
      entries.add(AccountFlowSingleEntry<T>(record: run.single));
    } else {
      final newest = run.first;
      final newestId = getId(newest);
      var newestTimeMs = getRecordTime(newest);
      var oldestTimeMs = newestTimeMs;
      for (var i = 1; i < run.length; i++) {
        final t = getRecordTime(run[i]);
        if (t > newestTimeMs) newestTimeMs = t;
        if (t < oldestTimeMs) oldestTimeMs = t;
      }
      entries.add(
        AccountFlowReimburseReceiptFoldGroup<T>(
          groupKey: 'reimb-fold-$newestId',
          records: List<T>.unmodifiable(run),
          totalDeltaMinor: runDelta,
          newestRecordId: newestId,
          newestTimeMs: newestTimeMs,
          oldestTimeMs: oldestTimeMs,
        ),
      );
    }
    run = <T>[];
    runDelta = BigInt.zero;
  }

  for (final record in records) {
    if (getType(record) == RecordType.reimburseReceipt) {
      run.add(record);
      runDelta += getForwardDelta(record);
    } else {
      flushRun();
      entries.add(AccountFlowSingleEntry<T>(record: record));
    }
  }
  flushRun();
  return entries;
}

/// Edit input mode for recalculating a standalone `type = 4` balance-adjustment
/// record (`docs/modules/core-ledger-flow.md` R7).
enum BalanceAdjustEditMode {
  /// User specifies the desired account balance immediately after the
  /// adjustment at [targetRecordTimeMs] (`B_after(r) == targetBalanceMinor`).
  targetBalance,

  /// User directly specifies the signed balance delta (`newDiffMinor`).
  signedDelta,
}

/// Pure recalculation engine for editing a standalone `type = 4`
/// (`RecordType.balanceAdjust`) record at [targetRecordTimeMs]
/// (`docs/modules/core-ledger-flow.md` R7, `docs/modules/reconciliation.md` R2).
///
/// Follows the exact total order `(record_time DESC, record_id DESC)` and
/// recordless Mode B1 fixed-deposit anchors used by
/// [computeReconciliationBalances]:
/// - Strips [oldDiffMinor] from [currentAssetBalanceMinor] to obtain
///   `B_without_r = currentAssetBalanceMinor - oldDiffMinor`;
/// - Sums [recordForwardDelta] of all other records strictly newer than
///   `([targetRecordTimeMs], [editingRecordId])` plus any recordless Mode B1
///   fixed-deposit anchors with `timeMs > targetRecordTimeMs` to obtain
///   `deltaAfter`;
/// - Derives `B_before(t') = B_without_r - deltaAfter`, guaranteeing zero-cent
///   round-trip identity with [computeReconciliationBalances].
({
  BigInt beforeBalanceAtTargetTimeMinor,
  BigInt newDiffMinor,
  BigInt afterBalanceAtTargetTimeMinor,
  BigInt projectedCurrentBalanceMinor,
})
evaluateBalanceAdjustEdit({
  required int accountId,
  String? accountCurrency,
  String? fixedDepositInfo,
  required BigInt currentAssetBalanceMinor,
  required String editingRecordId,
  required BigInt oldDiffMinor,
  required int targetRecordTimeMs,
  required Iterable<ReconRecord> accountRecords,
  required BalanceAdjustEditMode mode,
  BigInt? targetBalanceMinor,
  BigInt? signedDeltaMinor,
}) {
  final balanceWithoutRecord = currentAssetBalanceMinor - oldDiffMinor;
  var deltaAfterTarget = BigInt.zero;

  for (final r in accountRecords) {
    if (r.id == editingRecordId) continue;
    final isAfterTarget =
        r.recordTime > targetRecordTimeMs ||
        (r.recordTime == targetRecordTimeMs &&
            r.id.compareTo(editingRecordId) > 0);
    if (isAfterTarget) {
      deltaAfterTarget += recordForwardDelta(
        record: r,
        accountId: accountId,
        accountCurrency: accountCurrency,
      );
    }
  }

  for (final anchor in recordlessFixedDepositAnchors(fixedDepositInfo)) {
    if (anchor.timeMs > targetRecordTimeMs) {
      deltaAfterTarget += anchor.amountMinor;
    }
  }

  final beforeBalanceAtTarget = balanceWithoutRecord - deltaAfterTarget;
  final BigInt newDiff;
  switch (mode) {
    case BalanceAdjustEditMode.targetBalance:
      if (targetBalanceMinor == null) {
        throw ArgumentError.notNull('targetBalanceMinor');
      }
      newDiff = targetBalanceMinor - beforeBalanceAtTarget;
    case BalanceAdjustEditMode.signedDelta:
      if (signedDeltaMinor == null) {
        throw ArgumentError.notNull('signedDeltaMinor');
      }
      newDiff = signedDeltaMinor;
  }

  return (
    beforeBalanceAtTargetTimeMinor: beforeBalanceAtTarget,
    newDiffMinor: newDiff,
    afterBalanceAtTargetTimeMinor: beforeBalanceAtTarget + newDiff,
    projectedCurrentBalanceMinor: balanceWithoutRecord + newDiff,
  );
}
