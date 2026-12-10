import 'dart:convert';

import '../../core/failure.dart';

/// `credit_info.bill_day` / `repayment_day` value meaning "last day of month".
const endOfMonthDay = -2;

/// "Not set" for bill/repayment day.
const unsetDay = -1;

const _corrupt = Failure(FailureCode.corruptData, '账户附加信息格式损坏');

Map<String, Object?> _decode(String? text) {
  if (text == null || text.trim().isEmpty) return {};
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    throw _corrupt;
  }
  if (decoded is! Map<String, Object?>) throw _corrupt;
  return decoded;
}

/// Minor units are written as JSON strings; legacy numbers are accepted.
BigInt? _minor(Object? v) {
  if (v == null) return null;
  if (v is String) return BigInt.tryParse(v) ?? (throw _corrupt);
  if (v is int) return BigInt.from(v);
  throw _corrupt;
}

int? _int(Object? v) {
  if (v == null) return null;
  if (v is int) return v;
  throw _corrupt;
}

bool? _bool(Object? v) {
  if (v == null) return null;
  if (v is bool) return v;
  throw _corrupt;
}

/// One uncredited installment in `credit_info.inst`.
final class UncreditedInstallment {
  const UncreditedInstallment({
    required this.id,
    required this.principal,
    required this.interest,
    this.principalCounted = false,
    this.interestCounted = false,
  });
  final String id; // iid
  final BigInt principal; // b
  final BigInt interest; // i
  final bool principalCounted; // cb
  final bool interestCounted; // ci

  Map<String, Object> toJson() => {
    'iid': id,
    'b': principal.toString(),
    'i': interest.toString(),
    'cb': principalCounted,
    'ci': interestCounted,
  };

  static UncreditedInstallment fromJson(Object? json) {
    if (json is! Map) throw _corrupt;
    return UncreditedInstallment(
      id: '${json['iid'] ?? ''}',
      principal: _minor(json['b']) ?? BigInt.zero,
      interest: _minor(json['i']) ?? BigInt.zero,
      principalCounted: _bool(json['cb']) ?? false,
      interestCounted: _bool(json['ci']) ?? false,
    );
  }
}

/// Repayment schedule mode of a credit account.
enum CreditRepaymentMode {
  fixedDay,
  fixedRange,
  afterBillDays,
  afterBillRange,
  unset,
}

/// Debt & repayment offset allocation mode of a credit account
/// (`docs/modules/credit-account.md` R4).
enum CreditDebtAllocationMode {
  /// Default: newest-first debt pool allocation across constructed periods.
  newestFirst,

  /// Optional: first-in-first-out (FIFO) allocation of repayments and
  /// cross-period credits starting from anchored initial debt and earliest
  /// issued statements.
  fifo,
}

/// Typed view of `asset.credit_info` (docs/modules/credit-account.md §2).
/// Unknown keys survive a rewrite.
final class CreditInfo {
  CreditInfo([Map<String, Object?>? raw]) : raw = {...?raw};
  final Map<String, Object?> raw;

  static CreditInfo parse(String? text) => CreditInfo(_decode(text));
  String? encode() => raw.isEmpty ? null : jsonEncode(raw);

  /// 1..30, [endOfMonthDay] or [unsetDay].
  int get billDay => _int(raw['bill_day']) ?? unsetDay;
  set billDay(int v) => raw['bill_day'] = v;

  /// Fixed day (1..30 / [endOfMonthDay]), N days after bill day, or [unsetDay].
  int get repaymentDay => _int(raw['repayment_day']) ?? unsetDay;
  set repaymentDay(int v) => raw['repayment_day'] = v;

  /// Optional range end for fixed day (1..30 / [endOfMonthDay]) or N days after
  /// bill day. Absent or [unsetDay] means single-value / unset mode.
  int get repaymentDayEnd => _int(raw['repayment_day_end']) ?? unsetDay;
  set repaymentDayEnd(int v) {
    if (v == unsetDay) {
      raw.remove('repayment_day_end');
    } else {
      raw['repayment_day_end'] = v;
    }
  }

  bool get repaymentAfterBillDay =>
      _bool(raw['repayment_day_after_bd']) ?? false;
  set repaymentAfterBillDay(bool v) => raw['repayment_day_after_bd'] = v;

  /// Whether this account has a fixed or offset repayment schedule configured.
  bool get hasRepaymentSchedule => repaymentDay != unsetDay;

  /// Resolved repayment schedule mode from `repayment_day`, `repayment_day_end`,
  /// and `repayment_day_after_bd`.
  CreditRepaymentMode get repaymentMode {
    if (repaymentDay == unsetDay) return CreditRepaymentMode.unset;
    final end = repaymentDayEnd;
    if (repaymentAfterBillDay) {
      return end != unsetDay && end > repaymentDay
          ? CreditRepaymentMode.afterBillRange
          : CreditRepaymentMode.afterBillDays;
    }
    return end != unsetDay && end != repaymentDay
        ? CreditRepaymentMode.fixedRange
        : CreditRepaymentMode.fixedDay;
  }

  /// Whether spending on the bill day belongs to the current statement.
  bool get billDayCounted => _bool(raw['bill_day_count']) ?? true;
  set billDayCounted(bool v) => raw['bill_day_count'] = v;

  /// Interest-free reminder switch (null = true).
  bool get interestFreeReminder => _bool(raw['ifc']) ?? true;

  /// Null when absent (legacy `installment` then applies).
  List<UncreditedInstallment>? get installments {
    final v = raw['inst'];
    if (v == null) return null;
    if (v is! List) throw _corrupt;
    return [for (final e in v) UncreditedInstallment.fromJson(e)];
  }

  set installments(List<UncreditedInstallment>? v) {
    if (v == null) {
      raw.remove('inst');
    } else {
      raw['inst'] = [for (final e in v) e.toJson()];
    }
  }

  /// Primary card id of a shared-limit group.
  int? get sharedLimitAssetId => _int(raw['share_amt_asset']);
  set sharedLimitAssetId(int? v) {
    if (v == null) {
      raw.remove('share_amt_asset');
    } else {
      raw['share_amt_asset'] = v;
    }
  }

  /// Statement debt allocation mode (`credit_info.alloc_mode`, R4).
  /// Absent or `'default'` resolves to [CreditDebtAllocationMode.newestFirst].
  CreditDebtAllocationMode get allocationMode {
    final v = raw['alloc_mode'];
    if (v == null || v == 'default') {
      return CreditDebtAllocationMode.newestFirst;
    }
    if (v == 'fifo') {
      return CreditDebtAllocationMode.fifo;
    }
    throw _corrupt;
  }

  set allocationMode(CreditDebtAllocationMode mode) {
    switch (mode) {
      case CreditDebtAllocationMode.newestFirst:
        raw.remove('alloc_mode');
      case CreditDebtAllocationMode.fifo:
        raw['alloc_mode'] = 'fifo';
    }
  }

  bool get configured => billDay != unsetDay;
}

/// One temporary credit limit in `asset.extra_info.temp_amt`.
final class TempAmount {
  const TempAmount({
    required this.amount,
    required this.deadline,
    this.updatedAt = 0,
  });
  final BigInt amount; // m
  final int deadline; // ddl (ms)
  final int updatedAt; // upd (ms)

  Map<String, Object> toJson() => {
    'm': amount.toString(),
    'ddl': deadline,
    'upd': updatedAt,
  };

  static TempAmount fromJson(Object? json) {
    if (json is! Map) throw _corrupt;
    return TempAmount(
      amount: _minor(json['m']) ?? BigInt.zero,
      deadline: _int(json['ddl']) ?? 0,
      updatedAt: _int(json['upd']) ?? 0,
    );
  }
}

/// Typed view of `asset.extra_info` (docs/modules/credit-account.md §2).
final class AssetExtra {
  AssetExtra([Map<String, Object?>? raw]) : raw = {...?raw};
  final Map<String, Object?> raw;

  static AssetExtra parse(String? text) => AssetExtra(_decode(text));
  String? encode() => raw.isEmpty ? null : jsonEncode(raw);

  /// Default account a credit card is repaid from.
  int? get repayAssetId => _int(raw['repay_asset']);
  set repayAssetId(int? v) {
    if (v == null) {
      raw.remove('repay_asset');
    } else {
      raw['repay_asset'] = v;
    }
  }

  List<TempAmount> get tempAmounts {
    final v = raw['temp_amt'];
    if (v == null) return const [];
    if (v is! List) throw _corrupt;
    return [for (final e in v) TempAmount.fromJson(e)];
  }

  /// At most 10 entries are kept (original limit).
  set tempAmounts(List<TempAmount> v) {
    if (v.isEmpty) {
      raw.remove('temp_amt');
    } else {
      raw['temp_amt'] = [for (final e in v.take(10)) e.toJson()];
    }
  }

  /// Sum of temporary limits whose deadline has not passed (R6).
  BigInt activeTempAmount(int nowMs) => tempAmounts
      .where((t) => t.deadline >= nowMs)
      .fold(BigInt.zero, (s, t) => s + t.amount);

  /// Optional credit card annual fee configuration (`extra_info.ann_fee`, R8).
  AnnualFeeConfig? get annualFee {
    final v = raw['ann_fee'];
    if (v == null) return null;
    return AnnualFeeConfig.fromJson(v);
  }

  set annualFee(AnnualFeeConfig? v) {
    if (v == null) {
      raw.remove('ann_fee');
    } else {
      raw['ann_fee'] = v.toJson();
    }
  }
}

/// Annual fee waiver policy in `asset.extra_info.ann_fee.rule`
/// (`docs/modules/credit-account.md` R8).
enum AnnualFeeWaiverRule {
  count('count'),
  amount('amount'),
  either('either'),
  rigid('rigid');

  const AnnualFeeWaiverRule(this.wireCode);
  final String wireCode;
}

/// Maximum valid day of month (using leap-year February = 29) for annual fee
/// anniversary configuration (`1..12`).
int maxAnnualFeeCycleDayForMonth(int month) => switch (month) {
  2 => 29,
  4 || 6 || 9 || 11 => 30,
  _ => 31,
};

int? _intOrDecimalString(Object? v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is String) {
    final trimmed = v.trim();
    if (trimmed.isEmpty) return null;
    return int.tryParse(trimmed) ?? (throw _corrupt);
  }
  throw _corrupt;
}

/// Typed representation of `asset.extra_info.ann_fee`
/// (`docs/modules/credit-account.md` R8).
///
/// Backward-compatible with legacy & `tallyisle-converter` `{amt, fee}` objects
/// while preserving unknown extension keys through [raw].
final class AnnualFeeConfig {
  AnnualFeeConfig({
    required this.rule,
    required this.feeMinor,
    BigInt? targetAmountMinor,
    int? targetCount,
    this.cycleMonth = 1,
    this.cycleDay = 1,
    Map<String, Object?>? raw,
  }) : targetAmountMinor = targetAmountMinor ?? BigInt.zero,
       targetCount = targetCount ?? 0,
       raw = {...?raw} {
    if (feeMinor < BigInt.zero || this.targetAmountMinor < BigInt.zero) {
      throw _corrupt;
    }
    if (this.targetCount < 0) {
      throw _corrupt;
    }
    if (cycleMonth < 1 ||
        cycleMonth > 12 ||
        cycleDay < 1 ||
        cycleDay > maxAnnualFeeCycleDayForMonth(cycleMonth)) {
      throw _corrupt;
    }
  }

  final AnnualFeeWaiverRule rule;
  final BigInt feeMinor;
  final BigInt targetAmountMinor;
  final int targetCount;
  final int cycleMonth;
  final int cycleDay;
  final Map<String, Object?> raw;

  bool get isNaturalYearCycle => cycleMonth == 1 && cycleDay == 1;

  static AnnualFeeConfig? fromJson(Object? json) {
    if (json == null) return null;
    if (json is! Map) throw _corrupt;
    final map = <String, Object?>{
      for (final e in json.entries) '${e.key}': e.value,
    };

    final rawRule = map['rule'];
    if (rawRule != null) {
      if (rawRule is! String) throw _corrupt;
      final trimmedRule = rawRule.trim();
      if (trimmedRule.isEmpty || trimmedRule == 'none') {
        return null;
      }
    }
    final isLegacyUnruled = rawRule == null;

    final feeMinor = _minor(map['fee']) ?? BigInt.zero;
    final targetAmountMinor = _minor(map['amt']) ?? BigInt.zero;
    if (feeMinor < BigInt.zero || targetAmountMinor < BigInt.zero) {
      throw _corrupt;
    }

    int? parsedCount;
    String? matchedCountKey;
    for (final key in const <String>['cnt', 'times', 'count', 'num']) {
      if (map[key] != null) {
        parsedCount = _intOrDecimalString(map[key]);
        matchedCountKey = key;
        break;
      }
    }
    var targetCount = parsedCount ?? 0;
    if (isLegacyUnruled && matchedCountKey != 'cnt' && targetCount == -1) {
      targetCount = 0;
    }
    if (targetCount < 0) throw _corrupt;

    int? rawMonth;
    final hasExplicitCm = map['cm'] != null;
    if (hasExplicitCm) {
      rawMonth = _intOrDecimalString(map['cm']);
    } else if (map['month'] != null) {
      rawMonth = _intOrDecimalString(map['month']);
      if (isLegacyUnruled && (rawMonth == 0 || rawMonth == unsetDay)) {
        rawMonth = 1;
      }
    }
    final cycleMonth = rawMonth ?? 1;
    if (cycleMonth < 1 || cycleMonth > 12) throw _corrupt;

    int? rawDay;
    final hasExplicitCd = map['cd'] != null;
    if (hasExplicitCd) {
      rawDay = _intOrDecimalString(map['cd']);
    } else if (map['day'] != null) {
      rawDay = _intOrDecimalString(map['day']);
      if (isLegacyUnruled && (rawDay == 0 || rawDay == unsetDay)) {
        rawDay = 1;
      }
    }
    final cycleDay = rawDay ?? 1;
    if (cycleDay < 1 || cycleDay > maxAnnualFeeCycleDayForMonth(cycleMonth)) {
      throw _corrupt;
    }

    final AnnualFeeWaiverRule resolvedRule;
    if (rawRule != null) {
      switch ((rawRule as String).trim()) {
        case 'count':
          if (targetCount <= 0) throw _corrupt;
          resolvedRule = AnnualFeeWaiverRule.count;
        case 'amount':
          if (targetAmountMinor <= BigInt.zero) throw _corrupt;
          resolvedRule = AnnualFeeWaiverRule.amount;
        case 'either':
          if (targetCount <= 0 || targetAmountMinor <= BigInt.zero) {
            throw _corrupt;
          }
          resolvedRule = AnnualFeeWaiverRule.either;
        case 'rigid':
          resolvedRule = AnnualFeeWaiverRule.rigid;
        default:
          throw _corrupt;
      }
    } else {
      if (targetCount > 0 && targetAmountMinor > BigInt.zero) {
        resolvedRule = AnnualFeeWaiverRule.either;
      } else if (targetAmountMinor > BigInt.zero) {
        resolvedRule = AnnualFeeWaiverRule.amount;
      } else if (targetCount > 0) {
        resolvedRule = AnnualFeeWaiverRule.count;
      } else if (feeMinor > BigInt.zero) {
        resolvedRule = AnnualFeeWaiverRule.rigid;
      } else {
        return null;
      }
    }

    return AnnualFeeConfig(
      rule: resolvedRule,
      feeMinor: feeMinor,
      targetAmountMinor: targetAmountMinor,
      targetCount: targetCount,
      cycleMonth: cycleMonth,
      cycleDay: cycleDay,
      raw: map,
    );
  }

  Map<String, Object?> toJson() {
    final out = <String, Object?>{...raw}
      ..remove('times')
      ..remove('count')
      ..remove('num')
      ..remove('month')
      ..remove('day');
    out['rule'] = rule.wireCode;
    out['fee'] = feeMinor.toString();

    if (rule == AnnualFeeWaiverRule.amount ||
        rule == AnnualFeeWaiverRule.either) {
      out['amt'] = targetAmountMinor.toString();
    } else {
      out.remove('amt');
    }

    if (rule == AnnualFeeWaiverRule.count ||
        rule == AnnualFeeWaiverRule.either) {
      out['cnt'] = targetCount;
    } else {
      out.remove('cnt');
    }

    if (cycleMonth == 1 && cycleDay == 1) {
      out.remove('cm');
      out.remove('cd');
    } else {
      out['cm'] = cycleMonth;
      out['cd'] = cycleDay;
    }
    return out;
  }
}
