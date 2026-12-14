import 'dart:convert';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../ledger/record_extra.dart';
import '../model/codes.dart';
import 'asset_overview.dart';
import 'currency_rates.dart';

/// Principal records `{5, 6, 7, 8}` are stamped at `operateDate + 1ms` (R2).
const int debtPrincipalOffsetMs = 1;

/// Interest records `type = 10` are stamped at `operateDate + 2ms` so they sort
/// strictly above the paired principal record in `record_time DESC` lists (R2).
const int debtInterestOffsetMs = 2;

const _corruptLoanInfo = Failure(FailureCode.corruptData, '借贷附加信息格式损坏');

/// Encodes domain `countedInNetWorth` to `asset.is_effective_asset` for
/// `asset.type == 4` (docs/modules/debt.md R1: `0` = counted in net worth, `1` = excluded,
/// matching `OverviewAccount.counted` in `asset_overview.dart:72`).
int debtEffectiveAssetFlag({required bool countedInNetWorth}) =>
    countedInNetWorth ? 0 : 1;

/// Decodes `asset.is_effective_asset` of a `type == 4` debt into positive
/// domain boolean `countedInNetWorth` (`0` -> `true`, non-zero -> `false`).
bool isDebtCountedInNetWorth(int isEffectiveAsset) => isEffectiveAsset == 0;

/// Book-isolation visibility predicate for debts (docs/modules/debt.md R1):
/// - [queryBookId] == null (all-books view): all debts are visible.
/// - Bound debts (`boundBookIds.isNotEmpty`): visible iff bound to [queryBookId].
/// - Unbound legacy debts (`boundBookIds.isEmpty`): visible ONLY in
///   [defaultBookId], never leaked into other single books.
bool isDebtVisibleInBook({
  required Set<int> boundBookIds,
  int? queryBookId,
  int defaultBookId = 1,
}) {
  if (queryBookId == null) return true;
  if (boundBookIds.isEmpty) return queryBookId == defaultBookId;
  return boundBookIds.contains(queryBookId);
}

int principalRecordTimestamp(int operateDateMs) =>
    operateDateMs + debtPrincipalOffsetMs;

int interestRecordTimestamp(int operateDateMs) =>
    operateDateMs + debtInterestOffsetMs;

/// Deposit deduction expense record `type = 0` is stamped at `operateDate + 2ms`
/// so it sorts strictly above any paired `+1ms` partial refund record (`type = 8`).
const int depositDeductionOffsetMs = 2;

int depositDeductionRecordTimestamp(int operateDateMs) =>
    operateDateMs + depositDeductionOffsetMs;

BigInt? _parseMinorField(Object? value) {
  if (value == null) return null;
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    final direct = BigInt.tryParse(trimmed);
    if (direct != null) return direct;
    return DecimalValue.parse(
      trimmed,
    ).unitsAt(Money.ledgerScale, rounding: RoundingMode.halfUp);
  }
  if (value is int) return BigInt.from(value);
  throw _corruptLoanInfo;
}

int? _parseIntField(Object? value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is String) return int.tryParse(value) ?? (throw _corruptLoanInfo);
  throw _corruptLoanInfo;
}

bool? _parseBoolField(Object? value) {
  if (value == null) return null;
  if (value is bool) return value;
  throw _corruptLoanInfo;
}

/// Per-currency principal position stored in `loan_info.cp` (docs/modules/debt.md R1, R3).
final class LoanCurrencyPosition {
  const LoanCurrencyPosition({
    required this.currencyCode,
    required this.principalBalanceMinor,
    required this.totalPrincipalMinor,
  });

  /// Normalized currency code (`cc`).
  final String currencyCode;

  /// Remaining principal in original currency minor units (`pb`).
  final BigInt principalBalanceMinor;

  /// Cumulative borrowed/lent principal in original currency minor units (`tp`).
  final BigInt totalPrincipalMinor;

  Map<String, Object> toJson() => {
    'cc': currencyCode,
    'pb': principalBalanceMinor.toString(),
    'tp': totalPrincipalMinor.toString(),
  };

  static LoanCurrencyPosition fromJson(Object? json) {
    if (json is! Map) throw _corruptLoanInfo;
    final rawCode = json['cc'];
    if (rawCode is! String || rawCode.trim().isEmpty) throw _corruptLoanInfo;
    return LoanCurrencyPosition(
      currencyCode: normalizeCurrency(rawCode) ?? baseCurrency,
      principalBalanceMinor: _parseMinorField(json['pb']) ?? BigInt.zero,
      totalPrincipalMinor: _parseMinorField(json['tp']) ?? BigInt.zero,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is LoanCurrencyPosition &&
      other.currencyCode == currencyCode &&
      other.principalBalanceMinor == principalBalanceMinor &&
      other.totalPrincipalMinor == totalPrincipalMinor;

  @override
  int get hashCode =>
      Object.hash(currencyCode, principalBalanceMinor, totalPrincipalMinor);
}

/// Single deposit-to-expense conversion item stored in `loan_info.ded_list`
/// (docs/modules/debt.md R6).
final class DepositExpenseEntry {
  DepositExpenseEntry({
    required String recordId,
    required this.amountMinor,
    this.timeMs,
  }) : recordId = recordId.trim() {
    if (this.recordId.isEmpty || amountMinor <= BigInt.zero) {
      throw _corruptLoanInfo;
    }
  }

  /// Record ID of the linked no-account expense bill (`rid`).
  final String recordId;

  /// Converted principal in the deposit's original currency minor units (`m`).
  final BigInt amountMinor;

  /// Optional conversion operation timestamp in epoch milliseconds (`t`).
  final int? timeMs;

  Map<String, Object> toJson() => <String, Object>{
    'rid': recordId,
    'm': amountMinor.toString(),
    if (timeMs != null && timeMs! > 0) 't': timeMs!,
  };

  static DepositExpenseEntry fromJson(Object? json) {
    if (json is! Map) throw _corruptLoanInfo;
    final rawRid = json['rid'];
    if (rawRid is! String || rawRid.trim().isEmpty) throw _corruptLoanInfo;
    final minor = _parseMinorField(json['m']);
    if (minor == null || minor <= BigInt.zero) throw _corruptLoanInfo;
    final rawTime = _parseIntField(json['t']);
    if (rawTime != null && rawTime < 0) throw _corruptLoanInfo;
    return DepositExpenseEntry(
      recordId: rawRid.trim(),
      amountMinor: minor,
      timeMs: (rawTime != null && rawTime > 0) ? rawTime : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is DepositExpenseEntry &&
      other.recordId == recordId &&
      other.amountMinor == amountMinor &&
      other.timeMs == timeMs;

  @override
  int get hashCode => Object.hash(recordId, amountMinor, timeMs);
}

/// Typed representation of `asset.loan_info` JSON (docs/modules/debt.md §2).
///
/// Amounts are serialized as minor-unit strings (ADR-011). Unknown JSON keys
/// are preserved on rewrite.
final class LoanInfo {
  LoanInfo({
    this.schemaVersion = 2,
    this.startDate = 0,
    this.endDate = noRef,
    BigInt? totalDebtMoneyMinor,
    this.manualSettled = false,
    this.settledSnapshotMinor,
    this.settledCurrencyCode,
    this.settledAtMs,
    this.positionsUpdatedAtMs,
    this.currencyPositions = const [],
    this.isDeposit = false,
    String? deductionRecordId,
    BigInt? deductionMinor,
    List<DepositExpenseEntry> expenseEntries = const [],
    Map<String, Object?>? preservedRaw,
  }) : totalDebtMoneyMinor = totalDebtMoneyMinor ?? BigInt.zero,
       deductionRecordId =
           (deductionRecordId == null || deductionRecordId.trim().isEmpty)
           ? null
           : deductionRecordId.trim(),
       deductionMinor = (deductionMinor != null && deductionMinor > BigInt.zero)
           ? deductionMinor
           : null,
       expenseEntries = List<DepositExpenseEntry>.unmodifiable(expenseEntries),
       _preservedRaw = {...?preservedRaw};

  final int schemaVersion; // sv
  final int startDate; // startDate (epoch ms)
  final int endDate; // endDate (epoch ms, -1 = unset)
  final BigInt totalDebtMoneyMinor; // totalDebtMoney (minor string)
  final bool manualSettled; // s
  final BigInt? settledSnapshotMinor; // sb (minor string)
  final String? settledCurrencyCode; // scc
  final int? settledAtMs; // sa
  final int? positionsUpdatedAtMs; // pua
  final List<LoanCurrencyPosition> currencyPositions; // cp
  final bool isDeposit; // dep (written only when true)
  final String? deductionRecordId; // ded_rid (omitted when null/empty)
  final BigInt? deductionMinor; // ded_m (minor string, omitted when null/<=0)
  final List<DepositExpenseEntry> expenseEntries; // ded_list (omitted if empty)
  final Map<String, Object?> _preservedRaw;

  /// Sum of standalone/partial `ded_list` conversions in deposit currency.
  BigInt get expenseEntriesTotalMinor {
    var sum = BigInt.zero;
    for (final e in expenseEntries) {
      sum += e.amountMinor;
    }
    return sum;
  }

  /// Total deposit principal converted to expense (`sum(ded_list) + ded_m`).
  BigInt get totalConvertedMinor =>
      expenseEntriesTotalMinor + (deductionMinor ?? BigInt.zero);

  /// All expense `record_id`s linked via `ded_list` or final `ded_rid`.
  Set<String> get allDeductionRecordIds => <String>{
    for (final e in expenseEntries) e.recordId,
    if (deductionRecordId != null && deductionRecordId!.isNotEmpty)
      deductionRecordId!,
  };

  /// True when any deposit-to-expense conversion or final deduction is present.
  bool get hasAnyDeduction =>
      expenseEntries.isNotEmpty ||
      deductionRecordId != null ||
      deductionMinor != null;

  /// True when [recordId] matches either `ded_rid` or any `ded_list` item.
  bool referencesDeductionRecord(String recordId) {
    final trimmed = recordId.trim();
    if (trimmed.isEmpty) return false;
    if (deductionRecordId == trimmed) return true;
    for (final e in expenseEntries) {
      if (e.recordId == trimmed) return true;
    }
    return false;
  }

  /// Returns the original-currency converted minor amount for [recordId] if
  /// linked in `ded_list` or `ded_rid`, or `null` otherwise.
  BigInt? deductionAmountForRecord(String recordId) {
    final trimmed = recordId.trim();
    if (trimmed.isEmpty) return null;
    for (final e in expenseEntries) {
      if (e.recordId == trimmed) return e.amountMinor;
    }
    if (deductionRecordId == trimmed) return deductionMinor;
    return null;
  }

  static LoanInfo fromRaw(String? text) => parse(text);

  static LoanInfo parse(String? text) {
    if (text == null || text.trim().isEmpty) {
      return LoanInfo(schemaVersion: 1);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      throw _corruptLoanInfo;
    }
    if (decoded is! Map<String, Object?>) throw _corruptLoanInfo;
    final rawCp = decoded['cp'];
    final List<LoanCurrencyPosition> positions;
    if (rawCp == null) {
      positions = const <LoanCurrencyPosition>[];
    } else if (rawCp is List) {
      positions = [
        for (final item in rawCp) LoanCurrencyPosition.fromJson(item),
      ];
    } else {
      throw _corruptLoanInfo;
    }
    final rawScc = decoded['scc'];
    final String? sccText;
    if (rawScc == null) {
      sccText = null;
    } else if (rawScc is String) {
      sccText = rawScc;
    } else {
      throw _corruptLoanInfo;
    }
    final rawDedRid = decoded['ded_rid'];
    final String? dedRid;
    if (rawDedRid == null) {
      dedRid = null;
    } else if (rawDedRid is String) {
      final trimmed = rawDedRid.trim();
      dedRid = trimmed.isEmpty ? null : trimmed;
    } else {
      throw _corruptLoanInfo;
    }
    final rawDedMinor = _parseMinorField(decoded['ded_m']);
    if (rawDedMinor != null && rawDedMinor < BigInt.zero) {
      throw _corruptLoanInfo;
    }
    final rawDedList = decoded['ded_list'];
    final List<DepositExpenseEntry> parsedExpenseEntries;
    if (rawDedList == null) {
      parsedExpenseEntries = const <DepositExpenseEntry>[];
    } else if (rawDedList is List) {
      final seenIds = <String>{?dedRid};
      final items = <DepositExpenseEntry>[];
      for (final rawItem in rawDedList) {
        final item = DepositExpenseEntry.fromJson(rawItem);
        if (!seenIds.add(item.recordId)) {
          throw _corruptLoanInfo;
        }
        items.add(item);
      }
      parsedExpenseEntries = items;
    } else {
      throw _corruptLoanInfo;
    }
    final parsedIsDeposit = _parseBoolField(decoded['dep']) ?? false;

    return LoanInfo(
      schemaVersion: _parseIntField(decoded['sv']) ?? 1,
      startDate: _parseIntField(decoded['startDate']) ?? 0,
      endDate: _parseIntField(decoded['endDate']) ?? noRef,
      totalDebtMoneyMinor:
          _parseMinorField(decoded['totalDebtMoney']) ?? BigInt.zero,
      manualSettled: _parseBoolField(decoded['s']) ?? false,
      settledSnapshotMinor: _parseMinorField(decoded['sb']),
      settledCurrencyCode: normalizeCurrency(sccText),
      settledAtMs: _parseIntField(decoded['sa']),
      positionsUpdatedAtMs: _parseIntField(decoded['pua']),
      currencyPositions: positions,
      isDeposit: parsedIsDeposit,
      deductionRecordId: dedRid,
      deductionMinor: rawDedMinor,
      expenseEntries: parsedIsDeposit
          ? parsedExpenseEntries
          : const <DepositExpenseEntry>[],
      preservedRaw: decoded,
    );
  }

  LoanInfo copyWith({
    int? schemaVersion,
    int? startDate,
    int? endDate,
    BigInt? totalDebtMoneyMinor,
    bool? manualSettled,
    BigInt? settledSnapshotMinor,
    bool clearSettledSnapshot = false,
    String? settledCurrencyCode,
    int? settledAtMs,
    int? positionsUpdatedAtMs,
    List<LoanCurrencyPosition>? currencyPositions,
    bool? isDeposit,
    String? deductionRecordId,
    bool clearDeductionRecordId = false,
    BigInt? deductionMinor,
    bool clearDeductionMinor = false,
    bool clearDeduction = false,
    List<DepositExpenseEntry>? expenseEntries,
    bool clearExpenseEntries = false,
    bool clearAllDeductions = false,
  }) => LoanInfo(
    schemaVersion: schemaVersion ?? this.schemaVersion,
    startDate: startDate ?? this.startDate,
    endDate: endDate ?? this.endDate,
    totalDebtMoneyMinor: totalDebtMoneyMinor ?? this.totalDebtMoneyMinor,
    manualSettled: manualSettled ?? this.manualSettled,
    settledSnapshotMinor: clearSettledSnapshot
        ? null
        : (settledSnapshotMinor ?? this.settledSnapshotMinor),
    settledCurrencyCode: clearSettledSnapshot
        ? null
        : (settledCurrencyCode ?? this.settledCurrencyCode),
    settledAtMs: clearSettledSnapshot
        ? null
        : (settledAtMs ?? this.settledAtMs),
    positionsUpdatedAtMs: positionsUpdatedAtMs ?? this.positionsUpdatedAtMs,
    currencyPositions: currencyPositions ?? this.currencyPositions,
    isDeposit: isDeposit ?? this.isDeposit,
    deductionRecordId:
        (clearAllDeductions || clearDeduction || clearDeductionRecordId)
        ? null
        : (deductionRecordId ?? this.deductionRecordId),
    deductionMinor:
        (clearAllDeductions || clearDeduction || clearDeductionMinor)
        ? null
        : (deductionMinor ?? this.deductionMinor),
    expenseEntries: (clearAllDeductions || clearExpenseEntries)
        ? const <DepositExpenseEntry>[]
        : (expenseEntries ?? this.expenseEntries),
    preservedRaw: _preservedRaw,
  );

  Map<String, Object?> toJson() {
    final out = <String, Object?>{..._preservedRaw};
    out['sv'] = schemaVersion;
    out['startDate'] = startDate;
    out['endDate'] = endDate;
    out['totalDebtMoney'] = totalDebtMoneyMinor.toString();
    out['s'] = manualSettled;
    out['cp'] = [for (final p in currencyPositions) p.toJson()];
    if (settledSnapshotMinor != null) {
      out['sb'] = settledSnapshotMinor!.toString();
    } else {
      out.remove('sb');
    }
    if (settledCurrencyCode != null) {
      out['scc'] = settledCurrencyCode;
    } else {
      out.remove('scc');
    }
    if (settledAtMs != null) {
      out['sa'] = settledAtMs;
    } else {
      out.remove('sa');
    }
    if (positionsUpdatedAtMs != null) {
      out['pua'] = positionsUpdatedAtMs;
    } else {
      out.remove('pua');
    }
    if (isDeposit) {
      out['dep'] = true;
    } else {
      out.remove('dep');
    }
    if (deductionRecordId != null && deductionRecordId!.isNotEmpty) {
      out['ded_rid'] = deductionRecordId;
    } else {
      out.remove('ded_rid');
    }
    if (deductionMinor != null && deductionMinor! > BigInt.zero) {
      out['ded_m'] = deductionMinor!.toString();
    } else {
      out.remove('ded_m');
    }
    if (isDeposit && expenseEntries.isNotEmpty) {
      out['ded_list'] = [for (final e in expenseEntries) e.toJson()];
    } else {
      out.remove('ded_list');
    }
    return out;
  }

  String encode() => jsonEncode(toJson());

  /// Returns an updated [LoanInfo] when [recordId] matches an item in
  /// [expenseEntries] whose timestamp differs from [newRecordTimeMs]
  /// (accounting for the `+2ms` [depositDeductionOffsetMs] record offset), or
  /// `null` when unaffected.
  LoanInfo? withUpdatedExpenseEntryTime(String recordId, int newRecordTimeMs) {
    final trimmed = recordId.trim();
    if (!isDeposit || trimmed.isEmpty || newRecordTimeMs <= 0) return null;
    var changed = false;
    final nextEntries = <DepositExpenseEntry>[];
    for (final entry in expenseEntries) {
      if (entry.recordId != trimmed) {
        nextEntries.add(entry);
        continue;
      }
      final curTime = entry.timeMs;
      if (curTime != null &&
          (curTime == newRecordTimeMs ||
              depositDeductionRecordTimestamp(curTime) == newRecordTimeMs)) {
        return null;
      }
      changed = true;
      nextEntries.add(
        DepositExpenseEntry(
          recordId: entry.recordId,
          amountMinor: entry.amountMinor,
          timeMs: newRecordTimeMs,
        ),
      );
    }
    if (!changed) return null;
    return copyWith(expenseEntries: nextEntries);
  }
}

/// Detailed result of stripping deleted deposit-to-expense record references.
typedef StrippedDepositDeductionResult = ({
  String encodedLoanInfo,
  bool strippedFromExpenseList,
  bool strippedFinalDeduction,
});

/// Strips matching `ded_list` items and/or `ded_rid` & `ded_m` from
/// [rawLoanInfo] when their record IDs appear in [deletedRecordIds].
///
/// When [strippedFromExpenseList] is `true`, callers should run principal
/// recomputation so any non-manually-settled deposit restores its remaining
/// balance (whereas `s: true` manual settlement stays settled).
StrippedDepositDeductionResult? stripDeletedDeductionRecordsDetailed(
  String? rawLoanInfo,
  Set<String> deletedRecordIds, {
  Map<String, int>? liveRecordTimesById,
}) {
  if (rawLoanInfo == null ||
      rawLoanInfo.trim().isEmpty ||
      deletedRecordIds.isEmpty) {
    return null;
  }
  final LoanInfo info;
  try {
    info = LoanInfo.parse(rawLoanInfo);
  } on Failure {
    return null;
  }
  final dedRid = info.deductionRecordId;
  final strippedFinal = dedRid != null && deletedRecordIds.contains(dedRid);
  final survivingList = <DepositExpenseEntry>[
    for (final e in info.expenseEntries)
      if (!deletedRecordIds.contains(e.recordId)) e,
  ];
  final strippedList = survivingList.length != info.expenseEntries.length;
  if (!strippedFinal && !strippedList) {
    return null;
  }
  // If a partial `ded_list` conversion is deleted while a final `settleDeposit`
  // deduction record (`ded_rid`) is still alive, promote the surviving final
  // deduction into `ded_list` and release the settlement lock so principal
  // recomputation restores the unreturned balance cleanly without drift.
  final promoteSurvivingFinalToExpenseList =
      strippedList &&
      !strippedFinal &&
      info.isDeposit &&
      dedRid != null &&
      info.deductionMinor != null &&
      info.deductionMinor! > BigInt.zero;
  if (promoteSurvivingFinalToExpenseList &&
      !survivingList.any((e) => e.recordId == dedRid)) {
    final liveTime = liveRecordTimesById?[dedRid];
    final normalizedTime = (liveTime != null && liveTime > 0)
        ? ((liveTime > depositDeductionOffsetMs &&
                  liveTime % 1000 == depositDeductionOffsetMs)
              ? liveTime - depositDeductionOffsetMs
              : liveTime)
        : info.settledAtMs;
    survivingList.add(
      DepositExpenseEntry(
        recordId: dedRid,
        amountMinor: info.deductionMinor!,
        timeMs: normalizedTime,
      ),
    );
  }
  final updated = info.copyWith(
    manualSettled: promoteSurvivingFinalToExpenseList ? false : null,
    clearSettledSnapshot: promoteSurvivingFinalToExpenseList,
    clearDeduction: strippedFinal || promoteSurvivingFinalToExpenseList,
    expenseEntries: survivingList,
  );
  return (
    encodedLoanInfo: updated.encode(),
    strippedFromExpenseList: strippedList,
    strippedFinalDeduction: strippedFinal,
  );
}

/// Strips dangling `ded_list` items and/or `ded_rid` & `ded_m` from
/// [rawLoanInfo] when matching any ID in [deletedRecordIds], while keeping
/// `s: true` (`manualSettled`) and `sb` intact so deleting a final-settlement
/// deduction bill never unexpectedly reopens a manually settled deposit.
///
/// Returns the updated encoded JSON string when matched, or `null` if
/// [rawLoanInfo] is null/empty, malformed, or unaffected.
String? stripDeletedDeductionRecordsFromLoanInfoRaw(
  String? rawLoanInfo,
  Set<String> deletedRecordIds,
) => stripDeletedDeductionRecordsDetailed(
  rawLoanInfo,
  deletedRecordIds,
)?.encodedLoanInfo;

/// Direction and column routing for debt principal records `{5, 6, 7, 8}` (R2):
/// - `type=5` 借入 (`fromAssetId = debtId`, `toAssetId = fundingAssetId`)
/// - `type=6` 借出 (`fromAssetId = fundingAssetId`, `toAssetId = debtId`)
/// - `type=7` 还款 (`fromAssetId = fundingAssetId`, `toAssetId = debtId`)
/// - `type=8` 收款 (`fromAssetId = debtId`, `toAssetId = fundingAssetId`)
({int type, int subType, int fromAssetId, int toAssetId})
buildPrincipalRecordSpec({
  required int debtSubType,
  required int debtId,
  int fundingAssetId = noRef,
  required bool isRepayment,
}) {
  switch (debtSubType) {
    case AssetType.debtBorrow:
      return isRepayment
          ? (
              type: RecordType.repay,
              subType: RecordDirection.none,
              fromAssetId: fundingAssetId,
              toAssetId: debtId,
            )
          : (
              type: RecordType.borrowIn,
              subType: RecordDirection.none,
              fromAssetId: debtId,
              toAssetId: fundingAssetId,
            );
    case AssetType.debtLend:
      return isRepayment
          ? (
              type: RecordType.collect,
              subType: RecordDirection.none,
              fromAssetId: debtId,
              toAssetId: fundingAssetId,
            )
          : (
              type: RecordType.lendOut,
              subType: RecordDirection.none,
              fromAssetId: fundingAssetId,
              toAssetId: debtId,
            );
    default:
      throw const Failure(FailureCode.validation, '借贷类型无效');
  }
}

/// Direction and column routing for debt interest records `type=10` (R2,
/// aligned with `effects.dart` lines 91-96):
/// - `debtBorrow` (`subType=100`): `subType=0` 利息支出, `fromAssetId = funding`,
///   `toAssetId = debtId`, `excludeBudget = interestExcludeBudget`.
/// - `debtLend` (`subType=99`): `subType=1` 利息收入, `fromAssetId = debtId`,
///   `toAssetId = funding`, `excludeBudget = false`.
({int type, int subType, int fromAssetId, int toAssetId, bool excludeBudget})
buildInterestRecordSpec({
  required int debtSubType,
  required int debtId,
  int fundingAssetId = noRef,
  bool interestExcludeBudget = false,
}) {
  switch (debtSubType) {
    case AssetType.debtBorrow:
      return (
        type: RecordType.debtInterest,
        subType: RecordDirection.expense,
        fromAssetId: fundingAssetId,
        toAssetId: debtId,
        excludeBudget: interestExcludeBudget,
      );
    case AssetType.debtLend:
      return (
        type: RecordType.debtInterest,
        subType: RecordDirection.income,
        fromAssetId: debtId,
        toAssetId: fundingAssetId,
        excludeBudget: false,
      );
    default:
      throw const Failure(FailureCode.validation, '借贷类型无效');
  }
}

/// Minimal record projection used by pure debt rules.
final class DebtRecordEntry {
  const DebtRecordEntry({
    required this.recordId,
    required this.type,
    this.subType = RecordDirection.none,
    required this.moneyMinor,
    required this.recordTime,
    this.currency,
  });

  final String recordId;
  final int type;
  final int subType;
  final BigInt moneyMinor;
  final int recordTime;
  final CurrencySnapshot? currency;
}

/// Result of recomputing a debt account from its live `{5, 6, 7, 8}` records.
final class DebtRecomputeResult {
  const DebtRecomputeResult({
    required this.totalPrincipalMinor,
    required this.totalRepaidMinor,
    required this.remainingPrincipalMinor,
    required this.balanceMinor,
    required this.status,
    required this.loanInfo,
    this.isOverSettled = false,
  });

  final BigInt totalPrincipalMinor;
  final BigInt totalRepaidMinor;

  /// Recomputed unpaid/uncollected principal before manual-settle zeroing.
  final BigInt remainingPrincipalMinor;

  /// Stored `asset.balance_minor` (`0` when settled, else [remainingPrincipalMinor]).
  final BigInt balanceMinor;

  /// Stored `asset.status` (`0` active, `2` settled).
  final int status;

  /// Updated `asset.loan_info` payload (`sv: 2`).
  final LoanInfo loanInfo;

  /// True when total repaid/collected principal strictly exceeds total
  /// borrowed/lent principal (`netDiff < 0 && (!hasPos || hasNeg)`), e.g.
  /// concurrent full repayments on two offline devices (`P0-07`).
  final bool isOverSettled;
}

BigInt _entryAmountInCurrency(
  DebtRecordEntry entry,
  String targetCurrency, {
  RateTable? rates,
}) {
  final target = normalizeCurrency(targetCurrency) ?? baseCurrency;
  final curr = entry.currency;
  if (curr == null || !curr.isValid) return entry.moneyMinor;
  final sc = normalizeCurrency(curr.sourceCode);
  if (sc == target) return curr.sourceGross;
  final ac = normalizeCurrency(curr.assetCode);
  if (ac == target && curr.assetNet != null) {
    if (entry.type == RecordType.repay &&
        curr.assetDiscount != null &&
        curr.assetDiscount! > BigInt.zero) {
      return curr.assetNet! + curr.assetDiscount!;
    }
    return curr.assetNet!;
  }
  final bc = normalizeCurrency(curr.baseCode);
  if (bc == target && curr.baseAmount != null) {
    if (entry.type == RecordType.repay &&
        curr.baseDiscount != null &&
        curr.baseDiscount! > BigInt.zero) {
      return curr.baseAmount! + curr.baseDiscount!;
    }
    return curr.baseAmount!;
  }
  if (rates != null && sc != null) {
    return rates.convert(curr.sourceGross, sc, target);
  }
  return entry.moneyMinor;
}

/// Recomputes debt principal, currency positions, and settlement state from
/// live `{5, 6, 7, 8}` records (docs/modules/debt.md R3).
///
/// Pure interest records (`type == 10`) are ignored.
/// If the debt was manually settled (`currentStatus == AssetStatus.settled` and
/// `currentLoanInfo.manualSettled == true`, or legacy `sv < 2`), [status] stays
/// `AssetStatus.settled` (`2`) and [balanceMinor] stays `0` unless
/// [allowReopen] is explicitly `true`.
DebtRecomputeResult recomputeDebtPrincipal({
  required int debtSubType,
  required int currentStatus,
  required LoanInfo currentLoanInfo,
  required Iterable<DebtRecordEntry> records,
  String? debtCurrency,
  RateTable? rates,
  bool allowReopen = false,
  int? nowMs,
}) {
  if (debtSubType != AssetType.debtBorrow &&
      debtSubType != AssetType.debtLend) {
    throw const Failure(FailureCode.validation, '借贷类型无效');
  }

  final targetCurrency = normalizeCurrency(debtCurrency) ?? baseCurrency;
  final increaseType = debtSubType == AssetType.debtBorrow
      ? RecordType.borrowIn
      : RecordType.lendOut;
  final decreaseType = debtSubType == AssetType.debtBorrow
      ? RecordType.repay
      : RecordType.collect;

  var totalPrincipal = BigInt.zero;
  var totalRepaid = BigInt.zero;

  final tpByCode = <String, BigInt>{};
  final pbByCode = <String, BigInt>{};
  final histCostByCode = <String, BigInt>{};
  final codeOrder = <String>[];

  void trackCode(String code) {
    if (!tpByCode.containsKey(code)) {
      codeOrder.add(code);
      tpByCode[code] = BigInt.zero;
      pbByCode[code] = BigInt.zero;
      histCostByCode[code] = BigInt.zero;
    }
  }

  for (final r in records) {
    if (r.type != increaseType && r.type != decreaseType) continue;

    final curr = r.currency;
    final srcCode = (curr != null && curr.isValid)
        ? (normalizeCurrency(curr.sourceCode) ?? targetCurrency)
        : targetCurrency;
    final srcAmount = (curr != null && curr.isValid)
        ? curr.sourceGross
        : r.moneyMinor;
    final targetAmount = _entryAmountInCurrency(
      r,
      targetCurrency,
      rates: rates,
    );

    trackCode(srcCode);
    if (r.type == increaseType) {
      totalPrincipal += targetAmount;
      tpByCode[srcCode] = tpByCode[srcCode]! + srcAmount;
      pbByCode[srcCode] = pbByCode[srcCode]! + srcAmount;
      histCostByCode[srcCode] = histCostByCode[srcCode]! + targetAmount;
    } else {
      totalRepaid += targetAmount;
      pbByCode[srcCode] = pbByCode[srcCode]! - srcAmount;
    }
  }

  var totalConverted = BigInt.zero;
  if (currentLoanInfo.isDeposit &&
      debtSubType == AssetType.debtLend &&
      currentLoanInfo.expenseEntries.isNotEmpty) {
    trackCode(targetCurrency);
    for (final e in currentLoanInfo.expenseEntries) {
      totalConverted += e.amountMinor;
      pbByCode[targetCurrency] = pbByCode[targetCurrency]! - e.amountMinor;
    }
  }

  final positions = <LoanCurrencyPosition>[
    for (final code in codeOrder)
      if (pbByCode[code] != BigInt.zero || tpByCode[code]! > BigInt.zero)
        LoanCurrencyPosition(
          currencyCode: code,
          principalBalanceMinor: pbByCode[code]!,
          totalPrincipalMinor: tpByCode[code]!,
        ),
  ];

  final hasPos = positions.any((p) => p.principalBalanceMinor > BigInt.zero);
  final hasNeg = positions.any((p) => p.principalBalanceMinor < BigInt.zero);
  final netDiff = totalPrincipal - totalRepaid - totalConverted;
  final isOverSettled = netDiff < BigInt.zero && (!hasPos || hasNeg);

  final BigInt rawRemaining;
  if (!hasPos || (hasNeg && netDiff <= BigInt.zero)) {
    rawRemaining = BigInt.zero;
  } else if (netDiff > BigInt.zero) {
    rawRemaining = netDiff;
  } else {
    // docs/modules/debt.md R3: foreign-currency appreciation caused repaid target value to
    // exceed historical principal cost while original-currency principal > 0.
    var proportional = BigInt.zero;
    for (final p in positions) {
      if (p.principalBalanceMinor > BigInt.zero &&
          p.totalPrincipalMinor > BigInt.zero) {
        final cost = histCostByCode[p.currencyCode] ?? BigInt.zero;
        proportional += divideRounded(
          cost * p.principalBalanceMinor,
          p.totalPrincipalMinor,
          RoundingMode.halfUp,
        );
      }
    }
    rawRemaining = proportional > BigInt.zero ? proportional : BigInt.zero;
  }

  final clampedTotal = totalPrincipal > BigInt.zero
      ? totalPrincipal
      : BigInt.zero;

  final lockedByManualSettle =
      !allowReopen &&
      currentStatus == AssetStatus.settled &&
      (currentLoanInfo.manualSettled || currentLoanInfo.schemaVersion < 2);

  final int nextStatus;
  final BigInt nextBalance;
  final bool nextManualSettled;
  final BigInt? nextSnapshot;
  final String? nextSnapshotCode;
  final int? nextSettledAt;

  if (lockedByManualSettle) {
    nextStatus = AssetStatus.settled;
    nextBalance = BigInt.zero;
    nextManualSettled = true;
    nextSnapshot = currentLoanInfo.settledSnapshotMinor ?? rawRemaining;
    nextSnapshotCode = currentLoanInfo.settledCurrencyCode ?? targetCurrency;
    nextSettledAt = currentLoanInfo.settledAtMs ?? nowMs;
  } else if (rawRemaining <= BigInt.zero) {
    nextStatus = AssetStatus.settled;
    nextBalance = BigInt.zero;
    nextManualSettled = false;
    nextSnapshot = null;
    nextSnapshotCode = null;
    nextSettledAt = null;
  } else {
    nextStatus = AssetStatus.active;
    nextBalance = rawRemaining;
    nextManualSettled = false;
    nextSnapshot = null;
    nextSnapshotCode = null;
    nextSettledAt = null;
  }

  final updatedLoanInfo = LoanInfo(
    schemaVersion: 2,
    startDate: currentLoanInfo.startDate,
    endDate: currentLoanInfo.endDate,
    totalDebtMoneyMinor: clampedTotal,
    manualSettled: nextManualSettled,
    settledSnapshotMinor: nextSnapshot,
    settledCurrencyCode: nextSnapshotCode,
    settledAtMs: nextSettledAt,
    positionsUpdatedAtMs: nowMs ?? currentLoanInfo.positionsUpdatedAtMs,
    currencyPositions: positions,
    isDeposit: currentLoanInfo.isDeposit,
    deductionRecordId: lockedByManualSettle
        ? currentLoanInfo.deductionRecordId
        : null,
    deductionMinor: lockedByManualSettle
        ? currentLoanInfo.deductionMinor
        : null,
    expenseEntries: currentLoanInfo.isDeposit
        ? currentLoanInfo.expenseEntries
        : const <DepositExpenseEntry>[],
    preservedRaw: currentLoanInfo.toJson(),
  );

  return DebtRecomputeResult(
    totalPrincipalMinor: clampedTotal,
    totalRepaidMinor: totalRepaid > BigInt.zero ? totalRepaid : BigInt.zero,
    remainingPrincipalMinor: rawRemaining,
    balanceMinor: nextBalance,
    status: nextStatus,
    loanInfo: updatedLoanInfo,
    isOverSettled: isOverSettled,
  );
}

/// Computes exact progress in permille (`0..1000`, corresponding to
/// `0.0%..100.0%`) using pure `BigInt` HALF_UP rounding (docs/modules/debt.md R4).
int computeDebtProgressPermille({
  required int status,
  required BigInt totalPrincipalMinor,
  required BigInt repaidPrincipalMinor,
}) {
  if (status == AssetStatus.settled) return 1000;
  if (totalPrincipalMinor <= BigInt.zero ||
      repaidPrincipalMinor <= BigInt.zero) {
    return 0;
  }
  final permille = divideRounded(
    repaidPrincipalMinor * BigInt.from(1000),
    totalPrincipalMinor,
    RoundingMode.halfUp,
  );
  if (permille <= BigInt.zero) return 0;
  if (permille >= BigInt.from(1000)) return 1000;
  return permille.toInt();
}

/// Formats debt repayment/collection progress to 1 decimal place (docs/modules/debt.md R4):
/// - `status == 2` -> `"100.0%"`
/// - `100 / 300` -> `"33.3%"` (fixing the original `scale=2` `"33.0%"` truncation).
String formatDebtProgress({
  required int status,
  required BigInt totalPrincipalMinor,
  required BigInt repaidPrincipalMinor,
}) {
  final permille = computeDebtProgressPermille(
    status: status,
    totalPrincipalMinor: totalPrincipalMinor,
    repaidPrincipalMinor: repaidPrincipalMinor,
  );
  final whole = permille ~/ 10;
  final tenths = permille % 10;
  return '$whole.$tenths%';
}

/// Sums cumulative interest across all `type == 10` records of a debt (R4),
/// independent of `subType` or `excludeBudget`.
BigInt computeDebtTotalInterest(
  Iterable<DebtRecordEntry> records, {
  String? targetCurrency,
  RateTable? rates,
}) {
  final target = normalizeCurrency(targetCurrency) ?? baseCurrency;
  var sum = BigInt.zero;
  for (final r in records) {
    if (r.type != RecordType.debtInterest) continue;
    sum += _entryAmountInCurrency(r, target, rates: rates).abs();
  }
  return sum;
}

/// Input projection for top-of-page debt / deposit overview aggregation.
final class DebtSummaryInput {
  const DebtSummaryInput({
    required this.subType,
    required this.status,
    required this.balanceMinor,
    required this.isEffectiveAsset,
    this.currency,
    this.isDeposit = false,
    this.loanInfoJson,
  });

  final int subType;
  final int status;
  final BigInt balanceMinor;
  final int isEffectiveAsset;
  final String? currency;
  final bool isDeposit;
  final String? loanInfoJson;

  bool get countedInNetWorth => isDebtCountedInNetWorth(isEffectiveAsset);
}

/// Top summary card values for the Loans (`借贷`) tab (docs/modules/debt.md R1).
final class DebtOverviewSummary {
  const DebtOverviewSummary({
    required this.totalReceivableMinor,
    required this.totalPayableMinor,
  });

  /// Sum of active, counted non-deposit lent debts (`subType == 99`) in base currency.
  final BigInt totalReceivableMinor;

  /// Sum of active, counted borrowed debts (`subType == 100`) in base currency.
  final BigInt totalPayableMinor;

  BigInt get netReceivableMinor => totalReceivableMinor - totalPayableMinor;
}

/// Aggregates active, counted non-deposit debts into base-currency receivable
/// and payable totals (docs/modules/debt.md R1).
DebtOverviewSummary computeDebtOverview(
  Iterable<DebtSummaryInput> debts,
  RateTable rates,
) {
  var receivable = BigInt.zero;
  var payable = BigInt.zero;
  for (final d in debts) {
    if (d.isDeposit) continue;
    if (d.status != AssetStatus.active || !d.countedInNetWorth) continue;
    if (d.balanceMinor <= BigInt.zero) continue;
    final converted = rates.convert(d.balanceMinor, d.currency, rates.base);
    if (converted <= BigInt.zero) continue;
    if (d.subType == AssetType.debtLend) {
      receivable += converted;
    } else if (d.subType == AssetType.debtBorrow) {
      payable += converted;
    }
  }
  return DebtOverviewSummary(
    totalReceivableMinor: receivable,
    totalPayableMinor: payable,
  );
}

/// Top summary card values for the Deposits (`押金`) tab (docs/modules/debt.md R6):
/// `待退押金 | 已退金额 | 已转支出`.
final class DepositOverviewSummary {
  const DepositOverviewSummary({
    required this.pendingRefundMinor,
    required this.refundedMinor,
    required this.convertedExpenseMinor,
  });

  /// Current active unreturned deposit principal in base currency (`待退押金`).
  final BigInt pendingRefundMinor;

  /// Cumulative refunded deposit principal in base currency (`已退金额`).
  final BigInt refundedMinor;

  /// Cumulative deposit principal converted to expense in base currency (`已转支出`).
  final BigInt convertedExpenseMinor;
}

/// Aggregates counted deposits (`isDeposit == true`, active & settled) into
/// base-currency `待退押金`, `已退金额`, and `已转支出` totals.
DepositOverviewSummary computeDepositOverview(
  Iterable<DebtSummaryInput> items,
  RateTable rates,
) {
  var pending = BigInt.zero;
  var refunded = BigInt.zero;
  var convertedExp = BigInt.zero;
  for (final d in items) {
    if (!d.isDeposit || d.subType != AssetType.debtLend) continue;
    if (!d.countedInNetWorth || d.status == AssetStatus.hidden) continue;
    final metrics = computeDebtDetailMetrics(
      status: d.status,
      balanceMinor: d.balanceMinor,
      isEffectiveAsset: d.isEffectiveAsset,
      loanInfoJson: d.loanInfoJson,
      currency: d.currency,
      records: const [],
      rates: rates,
    );
    if (d.status == AssetStatus.active &&
        metrics.remainingPrincipalMinor > BigInt.zero) {
      final convPending = rates.convert(
        metrics.remainingPrincipalMinor,
        d.currency,
        rates.base,
      );
      if (convPending > BigInt.zero) pending += convPending;
    }
    if (metrics.repaidPrincipalMinor > BigInt.zero) {
      final convRefunded = rates.convert(
        metrics.repaidPrincipalMinor,
        d.currency,
        rates.base,
      );
      if (convRefunded > BigInt.zero) refunded += convRefunded;
    }
    if (metrics.convertedExpenseMinor > BigInt.zero) {
      final convExp = rates.convert(
        metrics.convertedExpenseMinor,
        d.currency,
        rates.base,
      );
      if (convExp > BigInt.zero) convertedExp += convExp;
    }
  }
  return DepositOverviewSummary(
    pendingRefundMinor: pending,
    refundedMinor: refunded,
    convertedExpenseMinor: convertedExp,
  );
}

/// Complete detail metrics derived for a single debt/deposit and its records.
final class DebtDetailMetrics {
  DebtDetailMetrics({
    required this.loanInfo,
    required this.countedInNetWorth,
    required this.totalPrincipalMinor,
    required this.repaidPrincipalMinor,
    required this.remainingPrincipalMinor,
    required this.totalInterestMinor,
    required this.progressPermille,
    required this.progressLabel,
    BigInt? convertedExpenseMinor,
  }) : convertedExpenseMinor = convertedExpenseMinor ?? BigInt.zero;

  final LoanInfo loanInfo;
  final bool countedInNetWorth;
  final BigInt totalPrincipalMinor;
  final BigInt repaidPrincipalMinor;
  final BigInt remainingPrincipalMinor;
  final BigInt totalInterestMinor;
  final int progressPermille;
  final String progressLabel;
  final BigInt convertedExpenseMinor;
}

/// Computes detail-page summary metrics (total, repaid, remaining, converted
/// expense, progress, cumulative interest) for a debt or deposit account.
DebtDetailMetrics computeDebtDetailMetrics({
  required int status,
  required BigInt balanceMinor,
  required int isEffectiveAsset,
  String? loanInfoJson,
  String? currency,
  required Iterable<DebtRecordEntry> records,
  RateTable? rates,
}) {
  final info = LoanInfo.parse(loanInfoJson);
  final remaining = status == AssetStatus.settled || balanceMinor <= BigInt.zero
      ? BigInt.zero
      : balanceMinor;
  final total = info.totalDebtMoneyMinor > BigInt.zero
      ? info.totalDebtMoneyMinor
      : remaining;
  final convertedExpense = info.isDeposit
      ? info.totalConvertedMinor
      : BigInt.zero;
  final targetCurr = normalizeCurrency(currency) ?? baseCurrency;
  final BigInt repaid;
  if (info.isDeposit) {
    final hasLivePrincipalRecords = records.any(
      (r) => r.type == RecordType.lendOut || r.type == RecordType.collect,
    );
    if (hasLivePrincipalRecords) {
      var sumCollect = BigInt.zero;
      for (final r in records) {
        if (r.type == RecordType.collect) {
          sumCollect += _entryAmountInCurrency(r, targetCurr, rates: rates);
        }
      }
      repaid = sumCollect > BigInt.zero ? sumCollect : BigInt.zero;
    } else if (info.currencyPositions.isNotEmpty) {
      var totalReduced = BigInt.zero;
      for (final p in info.currencyPositions) {
        final reduced = p.totalPrincipalMinor - p.principalBalanceMinor;
        if (p.currencyCode == targetCurr || rates == null) {
          totalReduced += reduced;
        } else {
          totalReduced += rates.convert(reduced, p.currencyCode, targetCurr);
        }
      }
      final rawFromPositions = totalReduced - info.expenseEntriesTotalMinor;
      repaid = rawFromPositions > BigInt.zero ? rawFromPositions : BigInt.zero;
    } else {
      final ongoingConverted = info.expenseEntriesTotalMinor;
      final BigInt unreturnedNonRefund;
      if (status == AssetStatus.settled) {
        final finalUnreturned =
            info.deductionMinor ??
            (info.manualSettled
                ? (info.settledSnapshotMinor ?? BigInt.zero)
                : BigInt.zero);
        unreturnedNonRefund = ongoingConverted + finalUnreturned;
      } else {
        unreturnedNonRefund = ongoingConverted;
      }
      final rawRepaid = total - remaining - unreturnedNonRefund;
      repaid = rawRepaid > BigInt.zero ? rawRepaid : BigInt.zero;
    }
  } else {
    final rawRepaid = total - remaining;
    repaid = rawRepaid > BigInt.zero ? rawRepaid : BigInt.zero;
  }
  final progressNumerator = info.isDeposit
      ? repaid + info.expenseEntriesTotalMinor
      : repaid;
  final permille = computeDebtProgressPermille(
    status: status,
    totalPrincipalMinor: total,
    repaidPrincipalMinor: progressNumerator,
  );
  final label = formatDebtProgress(
    status: status,
    totalPrincipalMinor: total,
    repaidPrincipalMinor: progressNumerator,
  );
  final totalInterest = computeDebtTotalInterest(
    records,
    targetCurrency: currency,
    rates: rates,
  );

  return DebtDetailMetrics(
    loanInfo: info,
    countedInNetWorth: isDebtCountedInNetWorth(isEffectiveAsset),
    totalPrincipalMinor: total,
    repaidPrincipalMinor: repaid,
    remainingPrincipalMinor: remaining,
    totalInterestMinor: totalInterest,
    progressPermille: permille,
    progressLabel: label,
    convertedExpenseMinor: convertedExpense,
  );
}
