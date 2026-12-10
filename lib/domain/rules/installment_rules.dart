import 'dart:convert';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../ledger/asset_json.dart';
import '../model/codes.dart';

/// Rounding / base-amount mode (`installment.cal_way`, docs/modules/installment.md R1, R3 / 02w).
abstract final class InstallmentCalWay {
  /// Keep 2 decimals, floor (`FLOOR2`).
  static const floor2 = 0;

  /// Whole currency unit (0 decimals), round half-up (`HALF_UP0`).
  static const halfUp0 = 1;

  /// Keep 2 decimals, round half-up (`HALF_UP2`).
  static const halfUp2 = 2;

  /// Whole currency unit (0 decimals), floor (`FLOOR0`).
  static const floor0 = 3;

  static const valid = <int>{floor2, halfUp0, halfUp2, floor0};

  static String labelOf(int calWay) => switch (calWay) {
    floor2 => '保留两位小数（舍去余数）',
    halfUp0 => '取整（四舍五入）',
    halfUp2 => '保留两位小数（四舍五入）',
    floor0 => '取整（舍去余数）',
    _ => '保留两位小数（四舍五入）',
  };
}

/// Total fee allocation mode (`installment.charge_way`, docs/modules/installment.md R1, R3 / 02w).
abstract final class InstallmentChargeWay {
  /// Full total fee charged in period 1.
  static const firstPeriod = 0;

  /// Total fee amortized across all periods using `cal_way` + `remainder_in`.
  static const perPeriod = 1;

  /// Full total fee charged in the final period.
  static const lastPeriod = 2;

  static const valid = <int>{firstPeriod, perPeriod, lastPeriod};

  static String labelOf(int chargeWay) => switch (chargeWay) {
    firstPeriod => '首期全额收取',
    perPeriod => '每期均摊收取',
    lastPeriod => '末期全额收取',
    _ => '每期均摊收取',
  };
}

/// Target period for division remainder (`installment.remainder_in`, docs/modules/installment.md R1, R3 / 02w).
abstract final class InstallmentRemainderIn {
  static const firstPeriod = 0;
  static const lastPeriod = 1;

  static const valid = <int>{firstPeriod, lastPeriod};

  static String labelOf(int remainderIn) => switch (remainderIn) {
    firstPeriod => '计入首期',
    lastPeriod => '计入末期',
    _ => '计入首期',
  };
}

/// Per-period posting state (`docs/modules/installment.md` R2, 02w).
abstract final class InstallmentPeriodState {
  static const credited = 0;
  static const pending = 1;
}

const _corruptExtra = Failure(FailureCode.corruptData, '分期附加信息格式损坏');

final BigInt _maxInstallmentPeriodMinor = BigInt.parse('8888888888800');

/// Manual per-period override stored in `installment.exi['ov']['<period>']`
/// (`docs/modules/installment.md` R8, `docs/reference/data-contract.md` §2.3).
final class InstallmentPeriodOverride {
  const InstallmentPeriodOverride({
    this.principalMinor,
    this.feeMinor,
    this.plannedDateMs,
  });

  final BigInt? principalMinor;
  final BigInt? feeMinor;
  final int? plannedDateMs;

  bool get isEmpty =>
      principalMinor == null && feeMinor == null && plannedDateMs == null;

  Map<String, Object?> toJson() => <String, Object?>{
    if (principalMinor != null) 'p': principalMinor!.toString(),
    if (feeMinor != null) 'f': feeMinor!.toString(),
    if (plannedDateMs != null) 'd': plannedDateMs,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is InstallmentPeriodOverride &&
          other.principalMinor == principalMinor &&
          other.feeMinor == feeMinor &&
          other.plannedDateMs == plannedDateMs);

  @override
  int get hashCode => Object.hash(principalMinor, feeMinor, plannedDateMs);

  @override
  String toString() =>
      'InstallmentPeriodOverride(p: $principalMinor, f: $feeMinor, d: $plannedDateMs)';
}

/// Normalizes [epochMs] to local calendar midnight (`00:00:00.000`).
int normalizeInstallmentLocalDayMs(int epochMs) {
  final dt = DateTime.fromMillisecondsSinceEpoch(epochMs);
  return DateTime(dt.year, dt.month, dt.day).millisecondsSinceEpoch;
}

/// Typed view of `installment.exi` JSON. Unknown keys are preserved on rewrite.
final class InstallmentExtra {
  InstallmentExtra([Map<String, Object?>? raw]) : raw = {...?raw};
  final Map<String, Object?> raw;

  static InstallmentExtra parse(String? text) {
    if (text == null || text.trim().isEmpty) return InstallmentExtra();
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      throw _corruptExtra;
    }
    if (decoded is! Map<String, Object?>) throw _corruptExtra;
    final extra = InstallmentExtra(decoded);
    if (decoded.containsKey('ov')) {
      // Eagerly validate `ov` schema & non-negative bounds at parse boundary.
      extra.periodOverrides;
    }
    return extra;
  }

  String? encode() => raw.isEmpty ? null : jsonEncode(raw);

  bool? _bool(String key) {
    final v = raw[key];
    if (v == null) return null;
    if (v is bool) return v;
    if (v is int) return v != 0;
    throw _corruptExtra;
  }

  int? _int(String key) {
    final v = raw[key];
    if (v == null) return null;
    if (v is int) return v;
    throw _corruptExtra;
  }

  BigInt? _minor(String key) {
    final v = raw[key];
    if (v == null) return null;
    if (v is String) return BigInt.tryParse(v) ?? (throw _corruptExtra);
    if (v is int) return BigInt.from(v);
    throw _corruptExtra;
  }

  /// Whether uncredited principal counts toward credit-card debt/limit (`cb`).
  bool get principalCounted => _bool('cb') ?? true;
  set principalCounted(bool v) => raw['cb'] = v;

  /// Whether uncredited fee counts toward credit-card debt/limit (`ci`).
  bool get interestCounted => _bool('ci') ?? false;
  set interestCounted(bool v) => raw['ci'] = v;

  /// Whether the installment was closed via early full settlement.
  bool get settledEarly => _bool('settled_early') ?? false;
  set settledEarly(bool v) {
    if (!v) {
      raw.remove('settled_early');
    } else {
      raw['settled_early'] = true;
    }
  }

  int? get settledAt => _int('settled_at');
  set settledAt(int? v) {
    if (v == null) {
      raw.remove('settled_at');
    } else {
      raw['settled_at'] = v;
    }
  }

  int? get settledPeriod => _int('settled_period');
  set settledPeriod(int? v) {
    if (v == null) {
      raw.remove('settled_period');
    } else {
      raw['settled_period'] = v;
    }
  }

  BigInt? get settledPrincipalMinor => _minor('settled_principal');
  set settledPrincipalMinor(BigInt? v) {
    if (v == null) {
      raw.remove('settled_principal');
    } else {
      raw['settled_principal'] = v.toString();
    }
  }

  BigInt? get settledFeeMinor => _minor('settled_fee');
  set settledFeeMinor(BigInt? v) {
    if (v == null) {
      raw.remove('settled_fee');
    } else {
      raw['settled_fee'] = v.toString();
    }
  }

  BigInt? get waivedFeeMinor => _minor('waived_fee');
  set waivedFeeMinor(BigInt? v) {
    if (v == null) {
      raw.remove('waived_fee');
    } else {
      raw['waived_fee'] = v.toString();
    }
  }

  /// Periods whose unpaid principal was folded into the early-settlement bill
  /// at [settledPeriod] (`P0-02`). Null on legacy records created before this
  /// field was recorded (which fall back to `p >= settledPeriod`).
  Set<int>? get settledMergedPeriods {
    final v = raw['settled_merged_periods'];
    if (v is! List) return null;
    final out = <int>{};
    for (final item in v) {
      final n = switch (item) {
        int i => i,
        num d => d.toInt(),
        String s => int.tryParse(s.trim()),
        _ => null,
      };
      if (n != null && n > 0) out.add(n);
    }
    return out;
  }

  set settledMergedPeriods(Iterable<int>? periods) {
    if (periods == null) {
      raw.remove('settled_merged_periods');
    } else {
      final sorted = periods.where((p) => p > 0).toSet().toList()..sort();
      raw['settled_merged_periods'] = sorted;
    }
  }

  /// Manual per-period overrides (`ov`: `{"<1-based period>": {"p", "f", "d"}}`,
  /// `docs/modules/installment.md` R8).
  Map<int, InstallmentPeriodOverride> get periodOverrides {
    final v = raw['ov'];
    if (v == null) return const <int, InstallmentPeriodOverride>{};
    if (v is! Map) throw _corruptExtra;

    BigInt? parseOvMinor(Object? field) {
      if (field == null) return null;
      if (field is String) {
        final s = field.trim();
        if (!RegExp(r'^[0-9]+$').hasMatch(s)) throw _corruptExtra;
        return BigInt.parse(s);
      }
      if (field is int && field >= 0) return BigInt.from(field);
      throw _corruptExtra;
    }

    int? parseOvDate(Object? field) {
      if (field == null) return null;
      if (field is int && field.abs() <= 8640000000000000) return field;
      throw _corruptExtra;
    }

    final parsed = <int, InstallmentPeriodOverride>{};
    for (final entry in v.entries) {
      final k = entry.key;
      final val = entry.value;
      if (k is! String || !RegExp(r'^[1-9][0-9]*$').hasMatch(k)) {
        throw _corruptExtra;
      }
      final period = int.tryParse(k);
      if (period == null || period < 1) throw _corruptExtra;
      if (val is! Map) throw _corruptExtra;
      final ov = InstallmentPeriodOverride(
        principalMinor: parseOvMinor(val['p']),
        feeMinor: parseOvMinor(val['f']),
        plannedDateMs: parseOvDate(val['d']),
      );
      if (!ov.isEmpty) {
        parsed[period] = ov;
      }
    }
    if (parsed.isEmpty) return const <int, InstallmentPeriodOverride>{};
    final sortedKeys = parsed.keys.toList()..sort();
    return Map<int, InstallmentPeriodOverride>.unmodifiable({
      for (final k in sortedKeys) k: parsed[k]!,
    });
  }

  set periodOverrides(Map<int, InstallmentPeriodOverride>? overrides) {
    if (overrides == null || overrides.isEmpty) {
      raw.remove('ov');
      return;
    }
    final filteredKeys = <int>[
      for (final entry in overrides.entries)
        if (entry.key >= 1 && !entry.value.isEmpty) entry.key,
    ]..sort();
    if (filteredKeys.isEmpty) {
      raw.remove('ov');
      return;
    }
    raw['ov'] = <String, Object?>{
      for (final k in filteredKeys) '$k': overrides[k]!.toJson(),
    };
  }
}

/// Formats `record.installment` string `"<installmentId>-<period>"` (docs/modules/installment.md R1, R3).
String formatInstallmentRecordKey(int installmentId, int period) =>
    '$installmentId-$period';

/// Parses `"<installmentId>-<period>"`; returns null for non-matching strings.
({int installmentId, int period})? parseInstallmentRecordKey(String? value) {
  if (value == null) return null;
  final match = RegExp(r'^([0-9]+)-([0-9]+)$').firstMatch(value.trim());
  if (match == null) return null;
  final id = int.tryParse(match.group(1)!);
  final period = int.tryParse(match.group(2)!);
  if (id == null || period == null || id <= 0 || period <= 0) return null;
  return (installmentId: id, period: period);
}

/// Parses `installment.credited` JSON (`List<int>`) with deduplication,
/// ascending sort, and optional `[1..maxPeriod]` bounds filtering (docs/modules/installment.md R2).
List<int> parseCreditedPeriods(String? creditedJson, {int? maxPeriod}) {
  if (creditedJson == null || creditedJson.trim().isEmpty) return const [];
  final Object? decoded;
  try {
    decoded = jsonDecode(creditedJson);
  } on FormatException {
    throw const Failure(FailureCode.corruptData, '分期已入账期次格式损坏');
  }
  if (decoded is! List) {
    throw const Failure(FailureCode.corruptData, '分期已入账期次格式损坏');
  }
  final set = <int>{};
  for (final item in decoded) {
    final int? p = switch (item) {
      int v => v,
      String s => int.tryParse(s.trim()),
      _ => null,
    };
    if (p == null || p < 1) continue;
    if (maxPeriod != null && p > maxPeriod) continue;
    set.add(p);
  }
  final sorted = set.toList()..sort();
  return List<int>.unmodifiable(sorted);
}

/// Encodes `credited` periods as canonical sorted JSON array string.
String encodeCreditedPeriods(Iterable<int> periods, {int? maxPeriod}) {
  final set = <int>{};
  for (final p in periods) {
    if (p < 1) continue;
    if (maxPeriod != null && p > maxPeriod) continue;
    set.add(p);
  }
  final sorted = set.toList()..sort();
  return jsonEncode(sorted);
}

/// Parses comma-separated `installment.tags`.
List<String> parseInstallmentTags(String? tagsCsv) {
  if (tagsCsv == null || tagsCsv.trim().isEmpty) return const [];
  final seen = <String>{};
  final result = <String>[];
  for (final part in tagsCsv.split(',')) {
    final trimmed = part.trim();
    if (trimmed.isNotEmpty && seen.add(trimmed)) {
      result.add(trimmed);
    }
  }
  return List<String>.unmodifiable(result);
}

/// Encodes tag IDs to comma-separated text (or null when empty).
String? encodeInstallmentTags(Iterable<String> tagIds) {
  final cleaned = <String>[];
  final seen = <String>{};
  for (final tag in tagIds) {
    final trimmed = tag.trim();
    if (trimmed.isNotEmpty && seen.add(trimmed)) {
      cleaned.add(trimmed);
    }
  }
  return cleaned.isEmpty ? null : cleaned.join(',');
}

/// Validates user input parameters for creating an installment.
void validateInstallmentInput({
  required String name,
  required Money principal,
  required int periods,
  required Money charge,
  required int chargeWay,
  required int calWay,
  required int remainderIn,
  required int assetId,
}) {
  final trimmed = name.trim();
  if (trimmed.isEmpty || trimmed.length > 50) {
    throw const Failure(FailureCode.validation, '分期名称须为 1–50 字');
  }
  if (principal.scale != Money.ledgerScale ||
      charge.scale != Money.ledgerScale) {
    throw const Failure(FailureCode.scaleMismatch, '分期金额须为两位小数');
  }
  if (principal.storageMinor <= BigInt.zero) {
    throw const Failure(FailureCode.validation, '分期总本金须大于 0');
  }
  if (periods < 1 || periods > 360) {
    throw const Failure(FailureCode.validation, '分期期数须在 1–360 期之间');
  }
  if (charge.storageMinor < BigInt.zero) {
    throw const Failure(FailureCode.validation, '分期手续费不能为负数');
  }
  if (!InstallmentChargeWay.valid.contains(chargeWay)) {
    throw const Failure(FailureCode.validation, '手续费收取方式无效');
  }
  if (!InstallmentCalWay.valid.contains(calWay)) {
    throw const Failure(FailureCode.validation, '每期取舍方式无效');
  }
  if (!InstallmentRemainderIn.valid.contains(remainderIn)) {
    throw const Failure(FailureCode.validation, '余数归属方式无效');
  }
  if (assetId == noRef || assetId <= 0) {
    throw const Failure(FailureCode.validation, '请选择扣款账户');
  }
}

/// Computes the base per-period amount in minor units (`docs/modules/installment.md` R1).
///
/// Pure `BigInt` integer math:
/// - `floor2` (0): floor to 1 minor unit (0.01)
/// - `halfUp0` (1): half-up to 100 minor units (1.00)
/// - `halfUp2` (2): half-up to 1 minor unit (0.01)
/// - `floor0` (3): floor to 100 minor units (1.00)
BigInt computeBasePerPeriod(BigInt totalMinor, int periods, int calWay) {
  if (periods < 1) {
    throw const Failure(FailureCode.validation, '分期期数须大于 0');
  }
  final n = BigInt.from(periods);
  final hundred = BigInt.from(100);
  return switch (calWay) {
    InstallmentCalWay.floor2 => divideRounded(
      totalMinor,
      n,
      RoundingMode.floor,
    ),
    InstallmentCalWay.halfUp0 =>
      divideRounded(totalMinor, n * hundred, RoundingMode.halfUp) * hundred,
    InstallmentCalWay.halfUp2 => divideRounded(
      totalMinor,
      n,
      RoundingMode.halfUp,
    ),
    InstallmentCalWay.floor0 =>
      divideRounded(totalMinor, n * hundred, RoundingMode.floor) * hundred,
    _ => divideRounded(totalMinor, n, RoundingMode.halfUp),
  };
}

/// Allocates [totalMinor] across [periods] with exact conservation (`docs/modules/installment.md` R1).
///
/// Remainder `totalMinor - base * periods` (which may be negative, e.g. docs/modules/installment.md R1)
/// is added to period 1 (`remainderIn == 0`) or period `periods` (`remainderIn == 1`).
({BigInt baseMinor, BigInt remainderMinor, List<BigInt> amountsMinor})
allocateAcrossPeriods({
  required BigInt totalMinor,
  required int periods,
  required int calWay,
  required int remainderIn,
}) {
  if (periods < 1) {
    throw const Failure(FailureCode.validation, '分期期数须大于 0');
  }
  final base = computeBasePerPeriod(totalMinor, periods, calWay);
  final remainder = totalMinor - base * BigInt.from(periods);
  final list = List<BigInt>.filled(periods, base);
  final targetIdx = remainderIn == InstallmentRemainderIn.firstPeriod
      ? 0
      : periods - 1;
  if (remainder != BigInt.zero) {
    list[targetIdx] = list[targetIdx] + remainder;
  }
  return (
    baseMinor: base,
    remainderMinor: remainder,
    amountsMinor: List<BigInt>.unmodifiable(list),
  );
}

/// Planned local calendar date for 1-based [period] (`1..periods + 1`),
/// anchored to [startLocalDate] with month-end clamping (`docs/modules/installment.md` R2).
DateTime installmentPeriodLocalDate(DateTime startLocalDate, int period) {
  if (period < 1) {
    throw const Failure(FailureCode.validation, '期号须从第 1 期开始');
  }
  final zeroBasedMonth =
      startLocalDate.year * 12 + (startLocalDate.month - 1) + (period - 1);
  final year = zeroBasedMonth ~/ 12;
  final month = (zeroBasedMonth % 12) + 1;
  final maxDay = DateTime(year, month + 1, 0).day;
  final day = startLocalDate.day > maxDay ? maxDay : startLocalDate.day;
  return DateTime(year, month, day);
}

/// Planned date epoch ms (at local 00:00:00.000) for 1-based [period].
int installmentPeriodDateMs(int startDateMs, int period) {
  final s = DateTime.fromMillisecondsSinceEpoch(startDateMs);
  return installmentPeriodLocalDate(
    DateTime(s.year, s.month, s.day),
    period,
  ).millisecondsSinceEpoch;
}

/// Deterministic `record_time` for an automatic due-period catch-up post:
/// uses [nowMs] when due date is today in local calendar, else local 12:00:00
/// on the planned date so statement-cycle bucketing is deterministic.
int dueRecordTimestampMs({required int plannedDateMs, required int nowMs}) {
  final planned = DateTime.fromMillisecondsSinceEpoch(plannedDateMs);
  final now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  if (planned.year == now.year &&
      planned.month == now.month &&
      planned.day == now.day) {
    return nowMs;
  }
  return DateTime(
    planned.year,
    planned.month,
    planned.day,
    12,
  ).millisecondsSinceEpoch;
}

/// Whether [plannedDateMs] is due on or before the local calendar day of [nowMs].
bool isPeriodDueOnOrBefore({required int plannedDateMs, required int nowMs}) {
  final p = DateTime.fromMillisecondsSinceEpoch(plannedDateMs);
  final n = DateTime.fromMillisecondsSinceEpoch(nowMs);
  final pDay = DateTime(p.year, p.month, p.day);
  final nDay = DateTime(n.year, n.month, n.day);
  return !pDay.isAfter(nDay);
}

/// One period row in an installment repayment schedule (`docs/modules/installment.md` R2, R8).
final class InstallmentPeriodItem {
  const InstallmentPeriodItem({
    required this.installmentId,
    required this.period,
    required this.plannedDateMs,
    required this.principalMinor,
    required this.feeMinor,
    required this.state,
    int? defaultPlannedDateMs,
    BigInt? defaultPrincipalMinor,
    BigInt? defaultFeeMinor,
  }) : defaultPlannedDateMs = defaultPlannedDateMs ?? plannedDateMs,
       defaultPrincipalMinor = defaultPrincipalMinor ?? principalMinor,
       defaultFeeMinor = defaultFeeMinor ?? feeMinor;

  final int installmentId;

  /// 1-based period index (`1..periods`).
  final int period;
  final int plannedDateMs;
  final BigInt principalMinor;
  final BigInt feeMinor;

  /// Formula baseline values prior to manual `exi.ov` overrides (R1/R2).
  final int defaultPlannedDateMs;
  final BigInt defaultPrincipalMinor;
  final BigInt defaultFeeMinor;

  /// `0` = credited (`InstallmentPeriodState.credited`), `1` = pending.
  final int state;

  BigInt get totalMinor => principalMinor + feeMinor;
  bool get isCredited => state == InstallmentPeriodState.credited;
  String get recordKey => formatInstallmentRecordKey(installmentId, period);

  bool get isPrincipalOverridden => principalMinor != defaultPrincipalMinor;
  bool get isFeeOverridden => feeMinor != defaultFeeMinor;
  bool get isDateOverridden => plannedDateMs != defaultPlannedDateMs;
  bool get isOverridden =>
      isPrincipalOverridden || isFeeOverridden || isDateOverridden;
}

/// Builds the full `1..periods` schedule with exact principal & fee conservation.
///
/// When [extra] is supplied, applies any manual per-period overrides from
/// `extra.periodOverrides` (`docs/modules/installment.md` R8).
List<InstallmentPeriodItem> buildInstallmentSchedule({
  required int installmentId,
  required BigInt principalMinor,
  required int periods,
  required BigInt chargeMinor,
  required int chargeWay,
  required int calWay,
  required int remainderIn,
  required int startDateMs,
  Iterable<int> creditedPeriods = const [],
  InstallmentExtra? extra,
}) {
  if (periods < 1) {
    throw const Failure(FailureCode.validation, '分期期数须大于 0');
  }
  final principalAlloc = allocateAcrossPeriods(
    totalMinor: principalMinor,
    periods: periods,
    calWay: calWay,
    remainderIn: remainderIn,
  ).amountsMinor;

  final List<BigInt> feeAlloc;
  if (chargeMinor <= BigInt.zero) {
    feeAlloc = List<BigInt>.filled(periods, BigInt.zero);
  } else if (chargeWay == InstallmentChargeWay.firstPeriod) {
    final list = List<BigInt>.filled(periods, BigInt.zero);
    list[0] = chargeMinor;
    feeAlloc = list;
  } else if (chargeWay == InstallmentChargeWay.perPeriod) {
    feeAlloc = allocateAcrossPeriods(
      totalMinor: chargeMinor,
      periods: periods,
      calWay: calWay,
      remainderIn: remainderIn,
    ).amountsMinor;
  } else {
    final list = List<BigInt>.filled(periods, BigInt.zero);
    list[periods - 1] = chargeMinor;
    feeAlloc = list;
  }

  final creditedSet = <int>{
    for (final p in creditedPeriods)
      if (p >= 1 && p <= periods) p,
  };
  final overrides =
      extra?.periodOverrides ?? const <int, InstallmentPeriodOverride>{};

  return List<InstallmentPeriodItem>.unmodifiable([
    for (var i = 0; i < periods; i++)
      () {
        final p = i + 1;
        final baseDateMs = installmentPeriodDateMs(startDateMs, p);
        final basePrincipal = principalAlloc[i];
        final baseFee = feeAlloc[i];
        final ov = overrides[p];
        final effectiveDateMs = ov?.plannedDateMs != null
            ? normalizeInstallmentLocalDayMs(ov!.plannedDateMs!)
            : baseDateMs;
        return InstallmentPeriodItem(
          installmentId: installmentId,
          period: p,
          plannedDateMs: effectiveDateMs,
          principalMinor: ov?.principalMinor ?? basePrincipal,
          feeMinor: ov?.feeMinor ?? baseFee,
          defaultPlannedDateMs: baseDateMs,
          defaultPrincipalMinor: basePrincipal,
          defaultFeeMinor: baseFee,
          state: creditedSet.contains(p)
              ? InstallmentPeriodState.credited
              : InstallmentPeriodState.pending,
        );
      }(),
  ]);
}

/// Advances `next_period` along the contiguous credited range (`docs/modules/installment.md` R2, R8).
({int nextPeriod, int nextPeriodDateMs, bool isFinished}) advanceNextPeriod({
  required int currentNextPeriod,
  required int periods,
  required Iterable<int> creditedPeriods,
  required int startDateMs,
  InstallmentExtra? extra,
}) {
  final creditedSet = <int>{
    for (final p in creditedPeriods)
      if (p >= 1 && p <= periods) p,
  };
  var next = currentNextPeriod < 1 ? 1 : currentNextPeriod;
  while (next <= periods && creditedSet.contains(next)) {
    next++;
  }
  if (next > periods + 1) next = periods + 1;
  final ovDateMs = next <= periods
      ? extra?.periodOverrides[next]?.plannedDateMs
      : null;
  final nextDateMs = ovDateMs != null
      ? normalizeInstallmentLocalDayMs(ovDateMs)
      : installmentPeriodDateMs(startDateMs, next);
  return (
    nextPeriod: next,
    nextPeriodDateMs: nextDateMs,
    isFinished: next > periods,
  );
}

/// Computed progress and remaining balances of an installment (`docs/modules/installment.md` R2).
final class InstallmentProgress {
  const InstallmentProgress({
    required this.periods,
    required this.creditedPeriods,
    required this.creditedPrincipalMinor,
    required this.creditedFeeMinor,
    required this.remainingPrincipalMinor,
    required this.remainingFeeMinor,
    required this.nextPeriod,
    required this.nextPeriodDateMs,
  });

  final int periods;
  final List<int> creditedPeriods;
  final BigInt creditedPrincipalMinor;
  final BigInt creditedFeeMinor;
  final BigInt remainingPrincipalMinor;
  final BigInt remainingFeeMinor;
  final int nextPeriod;
  final int nextPeriodDateMs;

  int get creditedCount => creditedPeriods.length;
  int get remainingCount => periods - creditedPeriods.length;
  BigInt get creditedTotalMinor => creditedPrincipalMinor + creditedFeeMinor;
  BigInt get remainingTotalMinor => remainingPrincipalMinor + remainingFeeMinor;
  bool get isFinished => nextPeriod > periods;
}

/// Computes remaining principal/fee and next cursor from [schedule] (`docs/modules/installment.md` R2, R8).
InstallmentProgress computeInstallmentProgress({
  required List<InstallmentPeriodItem> schedule,
  required BigInt principalMinor,
  required BigInt chargeMinor,
  required int startDateMs,
  int currentNextPeriod = 1,
  InstallmentExtra? extra,
}) {
  final periods = schedule.length;
  var creditedPrincipal = BigInt.zero;
  var creditedFee = BigInt.zero;
  final creditedList = <int>[];

  for (final item in schedule) {
    if (item.isCredited) {
      creditedList.add(item.period);
      creditedPrincipal += item.principalMinor;
      creditedFee += item.feeMinor;
    }
  }

  final cursor = advanceNextPeriod(
    currentNextPeriod: currentNextPeriod,
    periods: periods,
    creditedPeriods: creditedList,
    startDateMs: startDateMs,
    extra: extra,
  );
  final effectiveNextDateMs =
      (!cursor.isFinished &&
          cursor.nextPeriod >= 1 &&
          cursor.nextPeriod <= periods)
      ? schedule[cursor.nextPeriod - 1].plannedDateMs
      : cursor.nextPeriodDateMs;

  return InstallmentProgress(
    periods: periods,
    creditedPeriods: List<int>.unmodifiable(creditedList),
    creditedPrincipalMinor: creditedPrincipal,
    creditedFeeMinor: creditedFee,
    remainingPrincipalMinor: principalMinor - creditedPrincipal,
    remainingFeeMinor: chargeMinor - creditedFee,
    nextPeriod: cursor.nextPeriod,
    nextPeriodDateMs: effectiveNextDateMs,
  );
}

/// Synchronizes a credit card's `credit_info.inst` (`UncreditedInstallment`)
/// entry for [installmentId] (docs/modules/installment.md R5).
///
/// - Preserves all other keys in `CreditInfo` and all other installment IDs.
/// - Removes `[installmentId]` when [remove] or [isFinished] is true (leaving
///   `inst: []` when empty so `uncreditedInstallment(creditInfo)` returns `0`
///   instead of falling back to legacy `installment`).
String? syncCreditInfoInstallment({
  required String? currentCreditInfoJson,
  required int installmentId,
  required BigInt remainingPrincipalMinor,
  required BigInt remainingFeeMinor,
  required bool isFinished,
  bool principalCounted = true,
  bool interestCounted = false,
  bool remove = false,
}) {
  final info = CreditInfo.parse(currentCreditInfoJson);
  final iid = '$installmentId';
  final existing = info.installments ?? const <UncreditedInstallment>[];
  final others = <UncreditedInstallment>[
    for (final item in existing)
      if (item.id != iid) item,
  ];

  if (remove || isFinished) {
    info.installments = others;
  } else {
    info.installments = [
      ...others,
      UncreditedInstallment(
        id: iid,
        principal: remainingPrincipalMinor,
        interest: remainingFeeMinor,
        principalCounted: principalCounted,
        interestCounted: interestCounted,
      ),
    ];
  }
  return info.encode();
}

/// Computes effective uncredited principal/fee liability for an installment
/// plan after reconciling `creditedPeriods` against surviving `livePeriods`
/// (`P1-5` / `盲区 2 ③`).
///
/// - Normal plans (`!extra.settledEarly`): only periods present in [livePeriods]
///   count as posted;
/// - Early-settled plans with a recorded `settledPeriod`: when `settledPeriod`
///   has a surviving bill in [livePeriods], merged periods `>= settledPeriod`
///   remain covered while earlier periods `< settledPeriod` still require a
///   surviving bill; when `settledPeriod`'s bill is missing, unposted principal
///   and non-waived fee are restored into uncredited liability;
/// - Legacy migrated early-settled plans without `settledPeriod` (`null`):
///   treated as finished so historical `.penny` rows without `settled_period`
///   do not trigger false positives.
({
  List<int> effectiveCredited,
  BigInt remainingPrincipalMinor,
  BigInt remainingFeeMinor,
  BigInt remainingTotalMinor,
  bool isFinished,
})
computeEffectiveLiveInstallmentLiability({
  required int installmentId,
  required BigInt principalMinor,
  required int periods,
  required BigInt chargeMinor,
  required int chargeWay,
  required int calWay,
  required int remainderIn,
  required int startDateMs,
  required Iterable<int> creditedPeriods,
  required Set<int> livePeriods,
  required InstallmentExtra extra,
}) {
  final sp = extra.settledPeriod;
  final List<int> effectiveCredited;
  if (extra.settledEarly) {
    if (sp == null) {
      effectiveCredited = creditedPeriods.toList(growable: false);
    } else if (livePeriods.contains(sp)) {
      final mergedSet = extra.settledMergedPeriods;
      if (mergedSet != null) {
        effectiveCredited = <int>[
          for (final p in creditedPeriods)
            if (livePeriods.contains(p) || mergedSet.contains(p)) p,
        ];
      } else {
        effectiveCredited = <int>[
          for (final p in creditedPeriods)
            if (p >= sp || livePeriods.contains(p)) p,
        ];
      }
    } else {
      effectiveCredited = <int>[
        for (final p in creditedPeriods)
          if (livePeriods.contains(p)) p,
      ];
    }
  } else {
    effectiveCredited = <int>[
      for (final p in creditedPeriods)
        if (livePeriods.contains(p)) p,
    ];
  }

  final schedule = buildInstallmentSchedule(
    installmentId: installmentId,
    principalMinor: principalMinor,
    periods: periods,
    chargeMinor: chargeMinor,
    chargeWay: chargeWay,
    calWay: calWay,
    remainderIn: remainderIn,
    startDateMs: startDateMs,
    creditedPeriods: effectiveCredited,
    extra: extra,
  );
  final progress = computeInstallmentProgress(
    schedule: schedule,
    principalMinor: principalMinor,
    chargeMinor: chargeMinor,
    startDateMs: startDateMs,
    currentNextPeriod: 1,
    extra: extra,
  );

  if (extra.settledEarly && sp == null) {
    return (
      effectiveCredited: effectiveCredited,
      remainingPrincipalMinor: BigInt.zero,
      remainingFeeMinor: BigInt.zero,
      remainingTotalMinor: BigInt.zero,
      isFinished: true,
    );
  }

  var remFee = progress.remainingFeeMinor;
  if (extra.settledEarly &&
      sp != null &&
      !livePeriods.contains(sp) &&
      extra.waivedFeeMinor != null &&
      extra.waivedFeeMinor! > BigInt.zero) {
    final adjusted = remFee - extra.waivedFeeMinor!;
    remFee = adjusted > BigInt.zero ? adjusted : BigInt.zero;
  }
  final remPrincipal = progress.remainingPrincipalMinor;
  final finished = progress.isFinished;
  return (
    effectiveCredited: effectiveCredited,
    remainingPrincipalMinor: remPrincipal,
    remainingFeeMinor: remFee,
    remainingTotalMinor: remPrincipal + remFee,
    isFinished: finished,
  );
}

DateTime _localDayFromMs(int epochMs) {
  final dt = DateTime.fromMillisecondsSinceEpoch(epochMs);
  return DateTime(dt.year, dt.month, dt.day);
}

String _fmtIsoDate(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-'
    '${d.month.toString().padLeft(2, '0')}-'
    '${d.day.toString().padLeft(2, '0')}';

/// Computes the inclusive allowed local calendar date range `[minDate, maxDate]`
/// for 1-based [period] so adjacent periods never invert (`date(k-1) <= date(k) <= date(k+1)`,
/// `docs/modules/installment.md` R8).
({DateTime minDate, DateTime maxDate})
computeInstallmentPeriodAllowedDateRange({
  required List<InstallmentPeriodItem> schedule,
  required int period,
}) {
  if (period < 1 || period > schedule.length) {
    throw const Failure(FailureCode.validation, '期号超出有效范围');
  }
  final rawMin = period > 1
      ? _localDayFromMs(schedule[period - 2].plannedDateMs)
      : DateTime(2000, 1, 1);
  final rawMax = period < schedule.length
      ? _localDayFromMs(schedule[period].plannedDateMs)
      : DateTime(2100, 12, 31);
  final minDate = rawMin.isBefore(DateTime(2000, 1, 1))
      ? DateTime(2000, 1, 1)
      : rawMin;
  final maxDate = rawMax.isBefore(minDate) ? minDate : rawMax;
  return (minDate: minDate, maxDate: maxDate);
}

/// Result produced by [applyInstallmentPeriodOverride],
/// [resetSingleInstallmentPeriodOverride], and
/// [resetAllUncreditedInstallmentOverrides].
typedef InstallmentPeriodOverrideResult = ({
  InstallmentExtra extra,
  List<InstallmentPeriodItem> schedule,
  InstallmentProgress progress,
  int? absorberPeriod,
  BigInt? absorberOldPrincipalMinor,
  BigInt? absorberNewPrincipalMinor,
  BigInt? absorberOldFeeMinor,
  BigInt? absorberNewFeeMinor,
});

InstallmentExtra _buildCanonicalOverrideExtra({
  required InstallmentExtra sourceExtra,
  required List<InstallmentPeriodItem> baseSchedule,
  required List<BigInt> principals,
  required List<BigInt> fees,
  required List<int> plannedDatesMs,
}) {
  final nextExtra = InstallmentExtra(sourceExtra.raw);
  final overrides = <int, InstallmentPeriodOverride>{};
  for (var i = 0; i < baseSchedule.length; i++) {
    final base = baseSchedule[i];
    final pVal = principals[i] != base.defaultPrincipalMinor
        ? principals[i]
        : null;
    final fVal = fees[i] != base.defaultFeeMinor ? fees[i] : null;
    final normDate = normalizeInstallmentLocalDayMs(plannedDatesMs[i]);
    final dVal = normDate != base.defaultPlannedDateMs ? normDate : null;
    final ov = InstallmentPeriodOverride(
      principalMinor: pVal,
      feeMinor: fVal,
      plannedDateMs: dVal,
    );
    if (!ov.isEmpty) {
      overrides[i + 1] = ov;
    }
  }
  nextExtra.periodOverrides = overrides;
  return nextExtra;
}

void _assertScheduleConservation({
  required List<InstallmentPeriodItem> schedule,
  required BigInt principalMinor,
  required BigInt chargeMinor,
}) {
  var sumP = BigInt.zero;
  var sumF = BigInt.zero;
  for (final item in schedule) {
    sumP += item.principalMinor;
    sumF += item.feeMinor;
  }
  if (sumP != principalMinor || sumF != chargeMinor) {
    throw const Failure(FailureCode.validation, '调整后分期总本金或总手续费不守恒');
  }
}

/// Applies a manual override `(newPrincipalMinor, newFeeMinor, newPlannedDateMs)`
/// to uncredited [period] (`1..periods`), automatically absorbing any amount
/// delta into the last remaining unlocked period while enforcing non-negative
/// bounds and monotonic planned dates (`docs/modules/installment.md` R8).
InstallmentPeriodOverrideResult applyInstallmentPeriodOverride({
  required int installmentId,
  required BigInt principalMinor,
  required int periods,
  required BigInt chargeMinor,
  required int chargeWay,
  required int calWay,
  required int remainderIn,
  required int startDateMs,
  required Iterable<int> creditedPeriods,
  Set<int> livePeriods = const <int>{},
  required InstallmentExtra extra,
  required int period,
  required BigInt newPrincipalMinor,
  required BigInt newFeeMinor,
  required int newPlannedDateMs,
  int currentNextPeriod = 1,
}) {
  if (extra.settledEarly) {
    throw const Failure(FailureCode.validation, '分期已提前结清，无法调整期次计划');
  }
  if (period < 1 || period > periods) {
    throw const Failure(FailureCode.validation, '期号超出有效范围');
  }
  final lockedSet = <int>{
    for (final p in creditedPeriods)
      if (p >= 1 && p <= periods) p,
    for (final p in livePeriods)
      if (p >= 1 && p <= periods) p,
  };
  if (lockedSet.contains(period)) {
    throw Failure(FailureCode.validation, '第 $period 期已入账，无法调整计划');
  }
  if (newPrincipalMinor.abs() > _maxInstallmentPeriodMinor ||
      newFeeMinor.abs() > _maxInstallmentPeriodMinor) {
    throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
  }
  if (chargeMinor <= BigInt.zero && newFeeMinor != BigInt.zero) {
    throw const Failure(FailureCode.validation, '免手续费分期不能单独调增期次手续费');
  }

  final schedule = buildInstallmentSchedule(
    installmentId: installmentId,
    principalMinor: principalMinor,
    periods: periods,
    chargeMinor: chargeMinor,
    chargeWay: chargeWay,
    calWay: calWay,
    remainderIn: remainderIn,
    startDateMs: startDateMs,
    creditedPeriods: creditedPeriods,
    extra: extra,
  );

  final cur = schedule[period - 1];
  if ((newPrincipalMinor != cur.defaultPrincipalMinor &&
          newPrincipalMinor < BigInt.zero) ||
      (newFeeMinor != cur.defaultFeeMinor && newFeeMinor < BigInt.zero)) {
    throw const Failure(FailureCode.validation, '期次本金与手续费不能为负数');
  }

  final allowedRange = computeInstallmentPeriodAllowedDateRange(
    schedule: schedule,
    period: period,
  );
  final targetDay = _localDayFromMs(newPlannedDateMs);
  if (targetDay.isBefore(allowedRange.minDate)) {
    throw Failure(
      FailureCode.validation,
      period > 1
          ? '第 $period 期计划日期不能早于第 ${period - 1} 期（${_fmtIsoDate(allowedRange.minDate)}）'
          : '计划日期超出有效范围',
    );
  }
  if (targetDay.isAfter(allowedRange.maxDate)) {
    throw Failure(
      FailureCode.validation,
      period < periods
          ? '第 $period 期计划日期不能晚于第 ${period + 1} 期（${_fmtIsoDate(allowedRange.maxDate)}）'
          : '计划日期超出有效范围',
    );
  }

  final deltaP = newPrincipalMinor - cur.principalMinor;
  final deltaF = newFeeMinor - cur.feeMinor;

  final otherUnlocked = <int>[
    for (var p = 1; p <= periods; p++)
      if (!lockedSet.contains(p) && p != period) p,
  ];

  final principals = <BigInt>[for (final it in schedule) it.principalMinor];
  final fees = <BigInt>[for (final it in schedule) it.feeMinor];
  final datesMs = <int>[for (final it in schedule) it.plannedDateMs];

  datesMs[period - 1] = targetDay.millisecondsSinceEpoch;

  int? absorberPeriod;
  BigInt? absorberOldP;
  BigInt? absorberNewP;
  BigInt? absorberOldF;
  BigInt? absorberNewF;

  if (otherUnlocked.isEmpty) {
    if (deltaP != BigInt.zero || deltaF != BigInt.zero) {
      throw const Failure(
        FailureCode.validation,
        '仅剩最后 1 期未入账，为保持分期总额守恒本期金额不可调整',
      );
    }
  } else {
    final m = otherUnlocked.last;
    final curM = schedule[m - 1];
    absorberPeriod = m;
    absorberOldP = curM.principalMinor;
    absorberOldF = curM.feeMinor;
    final nextPm = curM.principalMinor - deltaP;
    final nextFm = curM.feeMinor - deltaF;

    if (deltaP != BigInt.zero) {
      if (nextPm < BigInt.zero) {
        final maxAllowed = cur.principalMinor + curM.principalMinor;
        throw Failure(
          FailureCode.validation,
          maxAllowed < BigInt.zero
              ? '调整后第 $m 期本金仍为负数，无法单步消解负余数'
              : '调整后第 $m 期本金不能为负数（本期本金最高可调至 ${Money.minor(maxAllowed).decimal}）',
        );
      }
      if (nextPm > _maxInstallmentPeriodMinor) {
        throw const Failure(
          FailureCode.validation,
          '调整后吸收期本金不能超过 88888888888.00',
        );
      }
      principals[period - 1] = newPrincipalMinor;
      principals[m - 1] = nextPm;
    }

    if (deltaF != BigInt.zero) {
      if (nextFm < BigInt.zero) {
        final maxAllowed = cur.feeMinor + curM.feeMinor;
        throw Failure(
          FailureCode.validation,
          maxAllowed < BigInt.zero
              ? '调整后第 $m 期手续费仍为负数，无法单步消解负余数'
              : '调整后第 $m 期手续费不能为负数（本期手续费最高可调至 ${Money.minor(maxAllowed).decimal}）',
        );
      }
      if (nextFm > _maxInstallmentPeriodMinor) {
        throw const Failure(
          FailureCode.validation,
          '调整后吸收期手续费不能超过 88888888888.00',
        );
      }
      fees[period - 1] = newFeeMinor;
      fees[m - 1] = nextFm;
    }

    absorberNewP = principals[m - 1];
    absorberNewF = fees[m - 1];
  }

  final nextExtra = _buildCanonicalOverrideExtra(
    sourceExtra: extra,
    baseSchedule: schedule,
    principals: principals,
    fees: fees,
    plannedDatesMs: datesMs,
  );
  final nextSchedule = buildInstallmentSchedule(
    installmentId: installmentId,
    principalMinor: principalMinor,
    periods: periods,
    chargeMinor: chargeMinor,
    chargeWay: chargeWay,
    calWay: calWay,
    remainderIn: remainderIn,
    startDateMs: startDateMs,
    creditedPeriods: creditedPeriods,
    extra: nextExtra,
  );
  _assertScheduleConservation(
    schedule: nextSchedule,
    principalMinor: principalMinor,
    chargeMinor: chargeMinor,
  );
  final nextProgress = computeInstallmentProgress(
    schedule: nextSchedule,
    principalMinor: principalMinor,
    chargeMinor: chargeMinor,
    startDateMs: startDateMs,
    currentNextPeriod: currentNextPeriod,
    extra: nextExtra,
  );

  return (
    extra: nextExtra,
    schedule: nextSchedule,
    progress: nextProgress,
    absorberPeriod: absorberPeriod,
    absorberOldPrincipalMinor: absorberOldP,
    absorberNewPrincipalMinor: absorberNewP,
    absorberOldFeeMinor: absorberOldF,
    absorberNewFeeMinor: absorberNewF,
  );
}

/// Resets uncredited [period] back to its R1/R2 default principal, fee, and
/// clamped default planned date, returning any amount delta to the last
/// remaining unlocked absorber period (`docs/modules/installment.md` R8).
InstallmentPeriodOverrideResult resetSingleInstallmentPeriodOverride({
  required int installmentId,
  required BigInt principalMinor,
  required int periods,
  required BigInt chargeMinor,
  required int chargeWay,
  required int calWay,
  required int remainderIn,
  required int startDateMs,
  required Iterable<int> creditedPeriods,
  Set<int> livePeriods = const <int>{},
  required InstallmentExtra extra,
  required int period,
  int currentNextPeriod = 1,
}) {
  if (extra.settledEarly) {
    throw const Failure(FailureCode.validation, '分期已提前结清，无法调整期次计划');
  }
  if (period < 1 || period > periods) {
    throw const Failure(FailureCode.validation, '期号超出有效范围');
  }
  final lockedSet = <int>{
    for (final p in creditedPeriods)
      if (p >= 1 && p <= periods) p,
    for (final p in livePeriods)
      if (p >= 1 && p <= periods) p,
  };
  if (lockedSet.contains(period)) {
    throw Failure(FailureCode.validation, '第 $period 期已入账，无法恢复默认');
  }

  final schedule = buildInstallmentSchedule(
    installmentId: installmentId,
    principalMinor: principalMinor,
    periods: periods,
    chargeMinor: chargeMinor,
    chargeWay: chargeWay,
    calWay: calWay,
    remainderIn: remainderIn,
    startDateMs: startDateMs,
    creditedPeriods: creditedPeriods,
    extra: extra,
  );
  final cur = schedule[period - 1];
  final allowedRange = computeInstallmentPeriodAllowedDateRange(
    schedule: schedule,
    period: period,
  );
  final baseDay = _localDayFromMs(cur.defaultPlannedDateMs);
  final clampedDay = baseDay.isBefore(allowedRange.minDate)
      ? allowedRange.minDate
      : (baseDay.isAfter(allowedRange.maxDate)
            ? allowedRange.maxDate
            : baseDay);

  final otherUnlocked = <int>[
    for (var p = 1; p <= periods; p++)
      if (!lockedSet.contains(p) && p != period) p,
  ];
  final deltaP = cur.defaultPrincipalMinor - cur.principalMinor;
  final deltaF = cur.defaultFeeMinor - cur.feeMinor;
  if ((deltaP != BigInt.zero && cur.defaultPrincipalMinor < BigInt.zero) ||
      (deltaF != BigInt.zero && cur.defaultFeeMinor < BigInt.zero)) {
    throw const Failure(
      FailureCode.validation,
      '该期初始余数为负，无法单独恢复单期金额，请使用“全部恢复默认”',
    );
  }
  if (otherUnlocked.isEmpty &&
      (deltaP != BigInt.zero || deltaF != BigInt.zero)) {
    throw const Failure(
      FailureCode.validation,
      '前序微调期次已入账，仅剩最后 1 期未入账需保持总额守恒，本期金额不可恢复初始值',
    );
  }
  if (otherUnlocked.isNotEmpty) {
    final m = otherUnlocked.last;
    final curM = schedule[m - 1];
    if ((deltaP != BigInt.zero && curM.principalMinor - deltaP < BigInt.zero) ||
        (deltaF != BigInt.zero && curM.feeMinor - deltaF < BigInt.zero)) {
      throw Failure(
        FailureCode.validation,
        '恢复本期默认将导致第 $m 期金额为负，请先调整或使用“全部恢复默认”',
      );
    }
  }

  return applyInstallmentPeriodOverride(
    installmentId: installmentId,
    principalMinor: principalMinor,
    periods: periods,
    chargeMinor: chargeMinor,
    chargeWay: chargeWay,
    calWay: calWay,
    remainderIn: remainderIn,
    startDateMs: startDateMs,
    creditedPeriods: creditedPeriods,
    livePeriods: livePeriods,
    extra: extra,
    period: period,
    newPrincipalMinor: cur.defaultPrincipalMinor,
    newFeeMinor: cur.defaultFeeMinor,
    newPlannedDateMs: clampedDay.millisecondsSinceEpoch,
    currentNextPeriod: currentNextPeriod,
  );
}

List<BigInt> _reallocateNonNegativePool({
  required BigInt poolMinor,
  required int count,
  required int calWay,
  required int remainderIn,
  int chargeWay = InstallmentChargeWay.perPeriod,
}) {
  if (count <= 0) return const <BigInt>[];
  if (poolMinor <= BigInt.zero) {
    return List<BigInt>.filled(count, BigInt.zero);
  }
  if (chargeWay == InstallmentChargeWay.firstPeriod) {
    final out = List<BigInt>.filled(count, BigInt.zero);
    out[0] = poolMinor;
    return out;
  }
  if (chargeWay == InstallmentChargeWay.lastPeriod) {
    final out = List<BigInt>.filled(count, BigInt.zero);
    out[count - 1] = poolMinor;
    return out;
  }
  final primary = allocateAcrossPeriods(
    totalMinor: poolMinor,
    periods: count,
    calWay: calWay,
    remainderIn: remainderIn,
  ).amountsMinor;
  if (primary.every((v) => v >= BigInt.zero)) {
    return primary;
  }
  return allocateAcrossPeriods(
    totalMinor: poolMinor,
    periods: count,
    calWay: InstallmentCalWay.floor2,
    remainderIn: remainderIn,
  ).amountsMinor;
}

/// Resets all uncredited (unlocked) periods back to R1/R2 default schedule
/// while keeping every locked period (`credited ∪ livePeriods`) intact and
/// strictly conserving total `principalMinor` and `chargeMinor`
/// (`docs/modules/installment.md` R8).
InstallmentPeriodOverrideResult resetAllUncreditedInstallmentOverrides({
  required int installmentId,
  required BigInt principalMinor,
  required int periods,
  required BigInt chargeMinor,
  required int chargeWay,
  required int calWay,
  required int remainderIn,
  required int startDateMs,
  required Iterable<int> creditedPeriods,
  Set<int> livePeriods = const <int>{},
  required InstallmentExtra extra,
  int currentNextPeriod = 1,
}) {
  if (extra.settledEarly) {
    throw const Failure(FailureCode.validation, '分期已提前结清，无法恢复默认');
  }
  final lockedSet = <int>{
    for (final p in creditedPeriods)
      if (p >= 1 && p <= periods) p,
    for (final p in livePeriods)
      if (p >= 1 && p <= periods) p,
  };
  final unlocked = <int>[
    for (var p = 1; p <= periods; p++)
      if (!lockedSet.contains(p)) p,
  ];
  if (unlocked.isEmpty) {
    throw const Failure(FailureCode.validation, '当前无待入账期次可恢复默认');
  }

  final schedule = buildInstallmentSchedule(
    installmentId: installmentId,
    principalMinor: principalMinor,
    periods: periods,
    chargeMinor: chargeMinor,
    chargeWay: chargeWay,
    calWay: calWay,
    remainderIn: remainderIn,
    startDateMs: startDateMs,
    creditedPeriods: creditedPeriods,
    extra: extra,
  );

  final principals = List<BigInt>.filled(periods, BigInt.zero);
  final fees = List<BigInt>.filled(periods, BigInt.zero);
  final datesMs = List<int>.filled(periods, 0);

  var lockedP = BigInt.zero;
  var lockedF = BigInt.zero;
  var lockedBaseP = BigInt.zero;
  var lockedBaseF = BigInt.zero;

  for (var i = 0; i < periods; i++) {
    final p = i + 1;
    final item = schedule[i];
    if (lockedSet.contains(p)) {
      principals[i] = item.principalMinor;
      fees[i] = item.feeMinor;
      datesMs[i] = item.plannedDateMs;
      lockedP += item.principalMinor;
      lockedF += item.feeMinor;
      lockedBaseP += item.defaultPrincipalMinor;
      lockedBaseF += item.defaultFeeMinor;
    } else {
      datesMs[i] = item.defaultPlannedDateMs;
    }
  }

  final remP = principalMinor - lockedP;
  final remF = chargeMinor - lockedF;
  if (remP < BigInt.zero || remF < BigInt.zero) {
    throw const Failure(FailureCode.validation, '历史已入账金额超出分期总额，无法自动恢复默认');
  }

  // 1. Principal conservation across unlocked periods.
  if (lockedP == lockedBaseP) {
    for (final u in unlocked) {
      principals[u - 1] = schedule[u - 1].defaultPrincipalMinor;
    }
  } else {
    var prefixBaseSum = BigInt.zero;
    var prefixNonNeg = true;
    for (var idx = 0; idx < unlocked.length - 1; idx++) {
      final baseVal = schedule[unlocked[idx] - 1].defaultPrincipalMinor;
      if (baseVal < BigInt.zero) prefixNonNeg = false;
      prefixBaseSum += baseVal;
    }
    final lastAbsorbedP = remP - prefixBaseSum;
    if (prefixNonNeg &&
        lastAbsorbedP >= BigInt.zero &&
        lastAbsorbedP <= _maxInstallmentPeriodMinor) {
      for (var idx = 0; idx < unlocked.length - 1; idx++) {
        final u = unlocked[idx];
        principals[u - 1] = schedule[u - 1].defaultPrincipalMinor;
      }
      principals[unlocked.last - 1] = lastAbsorbedP;
    } else {
      final reallocated = _reallocateNonNegativePool(
        poolMinor: remP,
        count: unlocked.length,
        calWay: calWay,
        remainderIn: remainderIn,
      );
      for (var idx = 0; idx < unlocked.length; idx++) {
        principals[unlocked[idx] - 1] = reallocated[idx];
      }
    }
  }

  // 2. Fee conservation across unlocked periods.
  if (lockedF == lockedBaseF) {
    for (final u in unlocked) {
      fees[u - 1] = schedule[u - 1].defaultFeeMinor;
    }
  } else {
    var prefixBaseSum = BigInt.zero;
    var prefixNonNeg = true;
    for (var idx = 0; idx < unlocked.length - 1; idx++) {
      final baseVal = schedule[unlocked[idx] - 1].defaultFeeMinor;
      if (baseVal < BigInt.zero) prefixNonNeg = false;
      prefixBaseSum += baseVal;
    }
    final lastAbsorbedF = remF - prefixBaseSum;
    if (prefixNonNeg &&
        lastAbsorbedF >= BigInt.zero &&
        lastAbsorbedF <= _maxInstallmentPeriodMinor) {
      for (var idx = 0; idx < unlocked.length - 1; idx++) {
        final u = unlocked[idx];
        fees[u - 1] = schedule[u - 1].defaultFeeMinor;
      }
      fees[unlocked.last - 1] = lastAbsorbedF;
    } else {
      final reallocated = _reallocateNonNegativePool(
        poolMinor: remF,
        count: unlocked.length,
        calWay: calWay,
        remainderIn: remainderIn,
        chargeWay: chargeWay,
      );
      for (var idx = 0; idx < unlocked.length; idx++) {
        fees[unlocked[idx] - 1] = reallocated[idx];
      }
    }
  }

  // 3. Two-pass monotonic clamping of unlocked dates around locked dates.
  for (var i = 1; i < periods; i++) {
    if (!lockedSet.contains(i + 1) && datesMs[i] < datesMs[i - 1]) {
      datesMs[i] = datesMs[i - 1];
    }
  }
  for (var i = periods - 2; i >= 0; i--) {
    if (!lockedSet.contains(i + 1) && datesMs[i] > datesMs[i + 1]) {
      datesMs[i] = datesMs[i + 1];
    }
  }

  final nextExtra = _buildCanonicalOverrideExtra(
    sourceExtra: extra,
    baseSchedule: schedule,
    principals: principals,
    fees: fees,
    plannedDatesMs: datesMs,
  );
  final nextSchedule = buildInstallmentSchedule(
    installmentId: installmentId,
    principalMinor: principalMinor,
    periods: periods,
    chargeMinor: chargeMinor,
    chargeWay: chargeWay,
    calWay: calWay,
    remainderIn: remainderIn,
    startDateMs: startDateMs,
    creditedPeriods: creditedPeriods,
    extra: nextExtra,
  );
  _assertScheduleConservation(
    schedule: nextSchedule,
    principalMinor: principalMinor,
    chargeMinor: chargeMinor,
  );
  final nextProgress = computeInstallmentProgress(
    schedule: nextSchedule,
    principalMinor: principalMinor,
    chargeMinor: chargeMinor,
    startDateMs: startDateMs,
    currentNextPeriod: currentNextPeriod,
    extra: nextExtra,
  );

  return (
    extra: nextExtra,
    schedule: nextSchedule,
    progress: nextProgress,
    absorberPeriod: null,
    absorberOldPrincipalMinor: null,
    absorberNewPrincipalMinor: null,
    absorberOldFeeMinor: null,
    absorberNewFeeMinor: null,
  );
}
