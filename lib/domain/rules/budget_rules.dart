import 'dart:convert';

import '../ledger/record_extra.dart';
import '../ledger/record_relations.dart';
import '../model/codes.dart';
import 'asset_overview.dart' show RateTable, normalizeCurrency;
import 'billing_period.dart';
import 'income_expense.dart';

/// Budget cycle mode (docs/modules/budget.md R1).
enum BudgetMode {
  monthly(0),
  yearly(1);

  const BudgetMode(this.value);
  final int value;

  static BudgetMode fromInt(int? val) =>
      val == 1 ? BudgetMode.yearly : BudgetMode.monthly;

  String sectionFor(BillingPeriod period) =>
      this == BudgetMode.yearly ? period.yearlySection : period.monthlySection;
}

/// Budget type codes mirroring original Room schema (budget.md §2).
abstract final class BudgetTypeCode {
  /// 0: Total budget for the period (book-wide).
  static const total = 0;

  /// 1: Expense category budget.
  static const expenseCategory = 1;

  /// 2: Saving / income category budget.
  static const savingCategory = 2;

  /// 3: Special budget (project / trip).
  static const special = 3;
}

/// Extra JSON info stored on `budget.extra_info` (docs/modules/budget.md R6, §2).
final class BudgetExtra {
  const BudgetExtra({
    this.autoCopy = false,
    this.forward = false,
    required this.baseMinor,
    this.raw = const <String, Object?>{},
  });

  /// Automatically copy this budget to the next period (`acopy`).
  final bool autoCopy;

  /// Carry over remaining balance from previous period (`forward`).
  final bool forward;

  /// Base budget amount in minor units (`base`).
  final BigInt baseMinor;

  /// Preserved unknown JSON keys for forward-compatible round-tripping.
  final Map<String, Object?> raw;

  static const Set<String> _knownRegularKeys = <String>{
    'acopy',
    'forward',
    'base',
  };

  factory BudgetExtra.fromJson(String? raw, {BigInt? fallbackAmountMinor}) {
    final fallback = fallbackAmountMinor ?? BigInt.zero;
    if (raw == null || raw.trim().isEmpty) {
      return BudgetExtra(autoCopy: false, forward: false, baseMinor: fallback);
    }
    try {
      final map = jsonDecode(raw);
      if (map is! Map) {
        return BudgetExtra(
          autoCopy: false,
          forward: false,
          baseMinor: fallback,
        );
      }
      final acopyVal = map['acopy'];
      final autoCopy = acopyVal == true || acopyVal == 1 || acopyVal == 'true';
      final forwardVal = map['forward'];
      final forward =
          forwardVal == true || forwardVal == 1 || forwardVal == 'true';
      final baseVal = map['base'];
      BigInt baseMinor = fallback;
      if (baseVal is String && baseVal.isNotEmpty) {
        baseMinor = BigInt.tryParse(baseVal) ?? fallback;
      } else if (baseVal is num) {
        baseMinor = BigInt.from(baseVal);
      }
      final unknown = <String, Object?>{};
      for (final entry in map.entries) {
        final key = '${entry.key}';
        if (!_knownRegularKeys.contains(key)) {
          unknown[key] = entry.value;
        }
      }
      return BudgetExtra(
        autoCopy: autoCopy,
        forward: forward,
        baseMinor: baseMinor,
        raw: unknown.isEmpty
            ? const <String, Object?>{}
            : Map<String, Object?>.unmodifiable(unknown),
      );
    } catch (_) {
      return BudgetExtra(autoCopy: false, forward: false, baseMinor: fallback);
    }
  }

  BudgetExtra copyWith({
    bool? autoCopy,
    bool? forward,
    BigInt? baseMinor,
    Map<String, Object?>? raw,
  }) {
    return BudgetExtra(
      autoCopy: autoCopy ?? this.autoCopy,
      forward: forward ?? this.forward,
      baseMinor: baseMinor ?? this.baseMinor,
      raw: raw ?? this.raw,
    );
  }

  Map<String, Object?> toJsonMap() {
    final out = <String, Object?>{
      'acopy': autoCopy,
      'forward': forward,
      'base': baseMinor.toString(),
    };
    if (raw.isNotEmpty) {
      for (final entry in raw.entries) {
        if (!_knownRegularKeys.contains(entry.key)) {
          out[entry.key] = entry.value;
        }
      }
    }
    return out;
  }

  String toJsonString() => jsonEncode(toJsonMap());
}

int _daysInGregorianMonth(int year, int month) {
  if (month == 2) {
    final isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0);
    return isLeap ? 29 : 28;
  }
  const monthDays = <int>[0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  return monthDays[month];
}

final RegExp _ymdPattern = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})$');
final RegExp _ymSectionPattern = RegExp(r'^(\d{4})-(\d{1,2})$');
final RegExp _ySectionPattern = RegExp(r'^(\d{4})$');

/// Parses `'YYYY-MM-DD'` (or `'YYYY-M-D'`) into calendar components, returning
/// `null` if malformed or out of calendar range.
({int year, int month, int day})? parseSpecialBudgetDateParts(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  final match = _ymdPattern.firstMatch(trimmed);
  if (match == null) return null;
  final year = int.tryParse(match.group(1)!);
  final month = int.tryParse(match.group(2)!);
  final day = int.tryParse(match.group(3)!);
  if (year == null || month == null || day == null) return null;
  if (year < 1900 || year > 9999) return null;
  if (month < 1 || month > 12) return null;
  final maxDay = _daysInGregorianMonth(year, month);
  if (day < 1 || day > maxDay) return null;
  return (year: year, month: month, day: day);
}

/// Normalizes a valid calendar date string to zero-padded `'YYYY-MM-DD'`, or
/// returns `null` if invalid.
String? normalizeSpecialBudgetDate(String? raw) {
  final parts = parseSpecialBudgetDateParts(raw);
  if (parts == null) return null;
  final y = parts.year.toString().padLeft(4, '0');
  final m = parts.month.toString().padLeft(2, '0');
  final d = parts.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// Formats a local [DateTime] as `'YYYY-MM-DD'`.
String formatSpecialBudgetDateKey(DateTime localDate) {
  final y = localDate.year.toString().padLeft(4, '0');
  final m = localDate.month.toString().padLeft(2, '0');
  final d = localDate.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// Local start-of-day epoch milliseconds (`00:00:00.000`) for [startDate], or
/// `null` when unbounded.
int? specialBudgetStartMs(String? startDate) {
  final parts = parseSpecialBudgetDateParts(startDate);
  if (parts == null) return null;
  return DateTime(parts.year, parts.month, parts.day).millisecondsSinceEpoch;
}

/// Local end-of-day epoch milliseconds (`23:59:59.999`, DST-safe) for
/// [endDate], or `null` when open-ended.
int? specialBudgetEndMs(String? endDate) {
  final parts = parseSpecialBudgetDateParts(endDate);
  if (parts == null) return null;
  return DateTime(
    parts.year,
    parts.month,
    parts.day + 1,
  ).subtract(const Duration(milliseconds: 1)).millisecondsSinceEpoch;
}

(String?, String?) _legacyDatesFromSection(String? section) {
  if (section == null) return (null, null);
  final trimmed = section.trim();
  if (trimmed.isEmpty || trimmed.startsWith('sp_')) return (null, null);
  final ym = _ymSectionPattern.firstMatch(trimmed);
  if (ym != null) {
    final year = int.tryParse(ym.group(1)!);
    final month = int.tryParse(ym.group(2)!);
    if (year != null &&
        year >= 1900 &&
        year <= 9999 &&
        month != null &&
        month >= 1 &&
        month <= 12) {
      final yStr = year.toString().padLeft(4, '0');
      final mStr = month.toString().padLeft(2, '0');
      final lastDay = _daysInGregorianMonth(
        year,
        month,
      ).toString().padLeft(2, '0');
      return ('$yStr-$mStr-01', '$yStr-$mStr-$lastDay');
    }
  }
  final yOnly = _ySectionPattern.firstMatch(trimmed);
  if (yOnly != null) {
    final year = int.tryParse(yOnly.group(1)!);
    if (year != null && year >= 1900 && year <= 9999) {
      final yStr = year.toString().padLeft(4, '0');
      return ('$yStr-01-01', '$yStr-12-31');
    }
  }
  return (null, null);
}

/// Structured metadata stored in `budget.extra_info` for special budgets
/// (`budget_type == 3`).
final class SpecialBudgetMeta {
  SpecialBudgetMeta({
    required String name,
    String? startDate,
    String? endDate,
    Iterable<int> categoryIds = const <int>[],
    Iterable<String> tagIds = const <String>[],
    this.archived = false,
    Map<String, Object?> raw = const <String, Object?>{},
  }) : name = name.trim().isEmpty ? '专项预算' : name.trim(),
       startDate = normalizeSpecialBudgetDate(startDate),
       endDate = normalizeSpecialBudgetDate(endDate),
       categoryIds = List<int>.unmodifiable(
         categoryIds.where((id) => id > 0).toSet().toList()..sort(),
       ),
       tagIds = List<String>.unmodifiable(_dedupTags(tagIds)),
       raw = raw.isEmpty
           ? const <String, Object?>{}
           : Map<String, Object?>.unmodifiable(raw);

  final String name;
  final String? startDate;
  final String? endDate;
  final List<int> categoryIds;
  final List<String> tagIds;
  final bool archived;
  final Map<String, Object?> raw;

  static const Set<String> _managedKeys = <String>{
    'name',
    'sdate',
    'edate',
    'cat_ids',
    'tag_ids',
    'archived',
    'acopy',
    'forward',
  };

  static List<String> _dedupTags(Iterable<String> source) {
    final seen = <String>{};
    final out = <String>[];
    for (final item in source) {
      final trimmed = item.trim();
      if (trimmed.isNotEmpty && seen.add(trimmed)) {
        out.add(trimmed);
      }
    }
    return out;
  }

  /// Parses special-budget metadata from `budget.extra_info`, gracefully
  /// falling back to [remark] / `'专项预算'` for `name` and legacy [section]
  /// (`"YYYY-M"` / `"YYYY"`) or all-time for `startDate`.
  factory SpecialBudgetMeta.fromBudgetRow({
    String? extraInfo,
    String? remark,
    String? section,
  }) {
    Map<Object?, Object?>? decodedMap;
    if (extraInfo != null && extraInfo.trim().isNotEmpty) {
      try {
        final parsed = jsonDecode(extraInfo);
        if (parsed is Map) {
          decodedMap = parsed;
        }
      } catch (_) {
        decodedMap = null;
      }
    }

    String resolvedName = '';
    final rawName = decodedMap?['name'];
    if (rawName is String && rawName.trim().isNotEmpty) {
      resolvedName = rawName.trim();
    } else if (remark != null && remark.trim().isNotEmpty) {
      resolvedName = remark.trim();
    } else {
      resolvedName = '专项预算';
    }

    var sdate = decodedMap?['sdate'] is String
        ? normalizeSpecialBudgetDate(decodedMap!['sdate'] as String)
        : null;
    var edate = decodedMap?['edate'] is String
        ? normalizeSpecialBudgetDate(decodedMap!['edate'] as String)
        : null;

    if (sdate == null) {
      final (legacyStart, legacyEnd) = _legacyDatesFromSection(section);
      sdate = legacyStart;
      edate ??= legacyEnd;
    }
    if (sdate != null && edate != null && edate.compareTo(sdate) < 0) {
      edate = sdate;
    }

    final catIds = <int>[];
    final rawCats = decodedMap?['cat_ids'];
    if (rawCats is List) {
      for (final item in rawCats) {
        final id = item is int
            ? item
            : (item is num
                  ? item.toInt()
                  : (item is String ? int.tryParse(item.trim()) : null));
        if (id != null && id > 0) {
          catIds.add(id);
        }
      }
    }

    final tagIds = <String>[];
    final rawTags = decodedMap?['tag_ids'];
    if (rawTags is List) {
      for (final item in rawTags) {
        if (item is String && item.trim().isNotEmpty) {
          tagIds.add(item.trim());
        }
      }
    }

    final archVal = decodedMap?['archived'];
    final archived = archVal == true || archVal == 1 || archVal == 'true';

    final unknown = <String, Object?>{};
    if (decodedMap != null) {
      for (final entry in decodedMap.entries) {
        final key = '${entry.key}';
        if (!_managedKeys.contains(key)) {
          unknown[key] = entry.value;
        }
      }
    }

    return SpecialBudgetMeta(
      name: resolvedName,
      startDate: sdate,
      endDate: edate,
      categoryIds: catIds,
      tagIds: tagIds,
      archived: archived,
      raw: unknown,
    );
  }

  SpecialBudgetMeta copyWith({
    String? name,
    String? startDate,
    String? endDate,
    bool clearEndDate = false,
    Iterable<int>? categoryIds,
    Iterable<String>? tagIds,
    bool? archived,
    Map<String, Object?>? raw,
  }) {
    return SpecialBudgetMeta(
      name: name ?? this.name,
      startDate: startDate ?? this.startDate,
      endDate: clearEndDate ? null : (endDate ?? this.endDate),
      categoryIds: categoryIds ?? this.categoryIds,
      tagIds: tagIds ?? this.tagIds,
      archived: archived ?? this.archived,
      raw: raw ?? this.raw,
    );
  }

  /// Atomically replaces any category ID in [affectedIds] with
  /// [targetCategoryId] and deduplicates, or returns `null` if unaffected.
  SpecialBudgetMeta? migrateCategories(
    Set<int> affectedIds,
    int targetCategoryId,
  ) {
    if (categoryIds.isEmpty ||
        affectedIds.isEmpty ||
        !categoryIds.any(affectedIds.contains)) {
      return null;
    }
    final nextCats = <int>{
      for (final id in categoryIds)
        if (affectedIds.contains(id))
          if (targetCategoryId > 0) targetCategoryId else id
        else
          id,
    };
    return copyWith(categoryIds: nextCats);
  }

  Map<String, Object?> toJsonMap() {
    final out = <String, Object?>{'name': name};
    if (startDate != null && startDate!.isNotEmpty) {
      out['sdate'] = startDate;
    }
    if (endDate != null && endDate!.isNotEmpty) {
      out['edate'] = endDate;
    }
    if (categoryIds.isNotEmpty) {
      out['cat_ids'] = categoryIds;
    }
    if (tagIds.isNotEmpty) {
      out['tag_ids'] = tagIds;
    }
    if (archived) {
      out['archived'] = true;
    }
    if (raw.isNotEmpty) {
      for (final entry in raw.entries) {
        if (!_managedKeys.contains(entry.key)) {
          out[entry.key] = entry.value;
        }
      }
    }
    return out;
  }

  String toJsonString() => jsonEncode(toJsonMap());
}

/// Category metadata needed for budget evaluation (R4).
final class BudgetCategoryNode {
  const BudgetCategoryNode({
    required this.id,
    required this.name,
    this.icon = '',
    required this.type,
    this.parentCatId = -1,
  });

  final int id;
  final String name;
  final String icon;

  /// 0 expense, 1 income.
  final int type;

  /// -1 for top-level / primary category.
  final int parentCatId;

  bool get isPrimary => parentCatId == -1;
}

/// Record input for budget calculations.
final class BudgetRecordInput {
  const BudgetRecordInput({
    required this.recordId,
    required this.recordCatId,
    required this.entry,
  });

  final String recordId;
  final int recordCatId;
  final StatEntry entry;
}

/// Computed budget usage and UI display properties (R4, R6).
final class BudgetUsage {
  const BudgetUsage({
    this.budgetId,
    required this.budgetType,
    required this.categoryId,
    required this.amountMinor,
    required this.rawUsedMinor,
    required this.billCount,
    required this.matchedRecordIds,
  });

  final int? budgetId;
  final int budgetType;
  final int categoryId;
  final BigInt amountMinor;

  /// Untruncated real used value (can be negative due to refunds/standalone credits).
  final BigInt rawUsedMinor;

  /// Number of bills counting towards this budget.
  final int billCount;

  /// Identifiers of records contributing to this budget or displayed in drilldown.
  final List<String> matchedRecordIds;

  /// R6 UI clamped used amount (0.0 if negative).
  BigInt get displayUsedMinor =>
      rawUsedMinor.isNegative ? BigInt.zero : rawUsedMinor;

  /// Remaining amount (negative when overspent; for saving budget, represents remaining to save).
  BigInt get remainingMinor => amountMinor - displayUsedMinor;

  /// Whether this budget has been exceeded.
  bool get isOverspent => displayUsedMinor > amountMinor;

  /// Percentage (0..100+). Returns 0.0 if amountMinor <= 0 and used <= 0.
  double get percent {
    if (amountMinor <= BigInt.zero) {
      return displayUsedMinor > BigInt.zero ? 100.0 : 0.0;
    }
    return (displayUsedMinor.toDouble() / amountMinor.toDouble()) * 100.0;
  }
}

/// Computes book-wide total budget usage for the period (R2, R3, R5).
BudgetUsage computeTotalBudgetUsage({
  required BigInt amountMinor,
  int? budgetId,
  required Iterable<BudgetRecordInput> records,
  String target = 'CNY',
}) {
  final matched = <String>[];
  var rawUsedMinor = BigInt.zero;
  var billCount = 0;

  for (final r in records) {
    final single = aggregateIncomeExpense(
      [r.entry],
      target: target,
      scope: StatScope.budget,
    );
    if (single.expense != BigInt.zero) {
      matched.add(r.recordId);
      rawUsedMinor += single.expense;
      billCount += single.expenseCount;
    } else if (r.entry.type == RecordType.expense &&
        r.entry.moneyMinor > BigInt.zero &&
        single.income == BigInt.zero &&
        single.expenseCount > 0) {
      // Full refund: net expense is 0.00 but counts as 1 bill (docs/modules/budget.md R5)
      matched.add(r.recordId);
      billCount += 1;
    }
  }

  return BudgetUsage(
    budgetId: budgetId,
    budgetType: BudgetTypeCode.total,
    categoryId: -1,
    amountMinor: amountMinor,
    rawUsedMinor: rawUsedMinor,
    billCount: billCount,
    matchedRecordIds: matched,
  );
}

/// Computes category budget usage (R4).
///
/// For primary categories (parentCatId == -1), aggregates its own records plus
/// all active non-deleted subcategories present in [allCategories].
/// For subcategories (parentCatId != -1), aggregates only its own records.
/// Parent and child budgets compute independently.
BudgetUsage computeCategoryBudgetUsage({
  required BudgetCategoryNode category,
  required Iterable<BudgetCategoryNode> allCategories,
  required BigInt amountMinor,
  int? budgetId,
  required int budgetType,
  required Iterable<BudgetRecordInput> records,
  String target = 'CNY',
}) {
  final Set<int> targetCatIds;
  if (category.id == noRef) {
    targetCatIds = const <int>{};
  } else if (category.parentCatId == -1) {
    targetCatIds = {
      category.id,
      for (final c in allCategories)
        if (c.parentCatId == category.id) c.id,
    };
  } else {
    targetCatIds = {category.id};
  }

  final matched = <String>[];
  var rawUsedMinor = BigInt.zero;
  var billCount = 0;

  final isExpense = budgetType == BudgetTypeCode.expenseCategory;

  for (final r in records) {
    if (!targetCatIds.contains(r.recordCatId)) continue;
    final single = aggregateIncomeExpense(
      [r.entry],
      target: target,
      scope: StatScope.budget,
    );
    if (isExpense) {
      if (single.expense != BigInt.zero) {
        matched.add(r.recordId);
        rawUsedMinor += single.expense;
        billCount += single.expenseCount;
      } else if (r.entry.type == RecordType.expense &&
          r.entry.moneyMinor > BigInt.zero &&
          single.income == BigInt.zero &&
          single.expenseCount > 0) {
        // Full refund: 0.00 minor, 1 bill
        matched.add(r.recordId);
        billCount += 1;
      }
    } else {
      if (single.income != BigInt.zero) {
        matched.add(r.recordId);
        rawUsedMinor += single.income;
        billCount += single.incomeCount;
      } else if (r.entry.type == RecordType.income &&
          r.entry.moneyMinor > BigInt.zero &&
          single.expense == BigInt.zero &&
          single.incomeCount > 0) {
        matched.add(r.recordId);
        billCount += 1;
      }
    }
  }

  return BudgetUsage(
    budgetId: budgetId,
    budgetType: budgetType,
    categoryId: category.id,
    amountMinor: amountMinor,
    rawUsedMinor: rawUsedMinor,
    billCount: billCount,
    matchedRecordIds: matched,
  );
}

/// Next period carryover calculation (R6).
///
/// If [forward] is false, returns [baseAmountMinor].
/// If [forward] is true, uses untruncated [rawPrevUsedMinor]:
///   nextMoney = baseAmountMinor + (prevAmountMinor - rawPrevUsedMinor)
/// If nextMoney <= 0, retains [prevAmountMinor].
BigInt computeNextPeriodCarryover({
  required BigInt baseAmountMinor,
  required BigInt prevAmountMinor,
  required BigInt rawPrevUsedMinor,
  required bool forward,
}) {
  if (!forward) return baseAmountMinor;
  final diff = prevAmountMinor - rawPrevUsedMinor;
  final nextMoney = baseAmountMinor + diff;
  if (nextMoney <= BigInt.zero) {
    return prevAmountMinor;
  }
  return nextMoney;
}

/// Computes the effective sum of category budgets across category trees,
/// taking `max(parentBudget, sum(childBudgets))` per primary category tree so
/// parent and child budgets on the same tree never double-inflate total budget
/// (`P-04` / `P-10`).
BigInt sumCategoryTreeBudgets({
  required Map<int, BigInt> budgetsByCategoryId,
  required Map<int, int> parentByCategoryId,
}) {
  if (budgetsByCategoryId.isEmpty) return BigInt.zero;
  final parentQuotaByRoot = <int, BigInt>{};
  final childrenSumByRoot = <int, BigInt>{};
  final roots = <int>{};

  for (final entry in budgetsByCategoryId.entries) {
    final catId = entry.key;
    final amount = entry.value;
    if (amount <= BigInt.zero) continue;
    final parentId = parentByCategoryId[catId];
    if (parentId != null && parentId != -1 && parentId != catId) {
      roots.add(parentId);
      childrenSumByRoot[parentId] =
          (childrenSumByRoot[parentId] ?? BigInt.zero) + amount;
    } else {
      roots.add(catId);
      parentQuotaByRoot[catId] =
          (parentQuotaByRoot[catId] ?? BigInt.zero) + amount;
    }
  }

  var total = BigInt.zero;
  for (final root in roots) {
    final p = parentQuotaByRoot[root] ?? BigInt.zero;
    final c = childrenSumByRoot[root] ?? BigInt.zero;
    total += p >= c ? p : c;
  }
  return total;
}

/// Computes the merged `(amountMinor, baseMinor)` to write onto
/// [targetCategoryId] when migrating [subtreeAmountMinor] / [subtreeBaseMinor]
/// from a source category (with [sourceCategoryId] and [sourceParentCatId])
/// into a target category (with [targetCategoryId] and [targetParentCatId]):
/// - When `sourceParentCatId == targetCategoryId` (subcategory merged into its
///   own primary parent): `max(oldTarget, survivingChildren + subtree)` so the
///   primary tree's `max(parent, Σ children)` is strictly conserved even when
///   the parent previously had no independent budget row (`oldTarget == 0`).
/// - When `targetParentCatId == sourceCategoryId` (primary parent's direct
///   budget row migrated down into one of its own subcategories while sibling
///   subcategories remain on the parent): `max(oldTarget, subtree - survivingSourceSiblings)`.
/// - Otherwise, when `targetParentCatId == -1` (cross-tree migration into a
///   primary category): `max(oldTarget, survivingChildren) + subtree` so
///   existing subcategory budgets on the target tree never swallow the
///   incoming external budget.
/// - Otherwise (`target` is a subcategory): `oldTarget + subtree`.
({BigInt amountMinor, BigInt baseMinor}) computeMergedCategoryTargetBudget({
  required int sourceCategoryId,
  required int sourceParentCatId,
  required int targetCategoryId,
  required int targetParentCatId,
  required BigInt subtreeAmountMinor,
  required BigInt subtreeBaseMinor,
  required BigInt oldTargetAmountMinor,
  required BigInt oldTargetBaseMinor,
  required BigInt survivingChildAmountMinor,
  required BigInt survivingChildBaseMinor,
  BigInt? otherSourceChildAmountMinor,
  BigInt? otherSourceChildBaseMinor,
}) {
  BigInt maxBig(BigInt a, BigInt b) => a >= b ? a : b;

  if (sourceParentCatId == targetCategoryId) {
    return (
      amountMinor: maxBig(
        oldTargetAmountMinor,
        survivingChildAmountMinor + subtreeAmountMinor,
      ),
      baseMinor: maxBig(
        oldTargetBaseMinor,
        survivingChildBaseMinor + subtreeBaseMinor,
      ),
    );
  }

  if (targetParentCatId == sourceCategoryId) {
    final siblingAmt = otherSourceChildAmountMinor ?? BigInt.zero;
    final siblingBase = otherSourceChildBaseMinor ?? BigInt.zero;
    return (
      amountMinor: maxBig(
        oldTargetAmountMinor,
        subtreeAmountMinor - siblingAmt,
      ),
      baseMinor: maxBig(oldTargetBaseMinor, subtreeBaseMinor - siblingBase),
    );
  }

  if (targetParentCatId == -1) {
    final effectiveOldAmt = maxBig(
      oldTargetAmountMinor,
      survivingChildAmountMinor,
    );
    final effectiveOldBase = maxBig(
      oldTargetBaseMinor,
      survivingChildBaseMinor,
    );
    return (
      amountMinor: effectiveOldAmt + subtreeAmountMinor,
      baseMinor: effectiveOldBase + subtreeBaseMinor,
    );
  }

  return (
    amountMinor: oldTargetAmountMinor + subtreeAmountMinor,
    baseMinor: oldTargetBaseMinor + subtreeBaseMinor,
  );
}

/// R7: Upscales total budget based on expense category budgets.
///
/// Only sums `budget_type == 1` expense category budgets (excluding saving budgets).
/// If `sum > (currentTotalMinor ?? 0)`, returns `sum`. Otherwise returns `currentTotalMinor`.
BigInt? upscaledTotalBudget({
  required Iterable<BigInt> expenseCategoryBudgets,
  BigInt? currentTotalMinor,
}) {
  final sum = expenseCategoryBudgets.fold(BigInt.zero, (acc, val) => acc + val);
  final current = currentTotalMinor ?? BigInt.zero;
  if (sum > current) {
    return sum;
  }
  return currentTotalMinor;
}

/// Tag metadata needed for special budget tag-group expansion and scope display.
final class BudgetTagNode {
  const BudgetTagNode({
    required this.tagId,
    required this.name,
    this.parentTagId,
    this.isGroup = false,
  });

  final String tagId;
  final String name;
  final String? parentTagId;

  /// True when `tag.parent == 1` (a parent tag group).
  final bool isGroup;

  String? get normalizedParentTagId {
    final p = parentTagId?.trim();
    if (p == null || p.isEmpty || p == '-1') return null;
    return p;
  }
}

/// Record input for special budget calculations (`budget_type == 3`).
final class SpecialBudgetRecordInput {
  const SpecialBudgetRecordInput({
    required this.recordId,
    required this.recordTimeMs,
    required this.recordCatId,
    this.tagIds = const <String>{},
    required this.entry,
    this.bookedCurrency,
  });

  final String recordId;
  final int recordTimeMs;
  final int recordCatId;
  final Set<String> tagIds;
  final StatEntry entry;

  /// Optional account booked currency fallback when `extra_info.curr` is absent.
  final String? bookedCurrency;
}

/// Returns `true` when [meta] has a finite `endDate` strictly earlier than
/// [todayDateKey] (`'YYYY-MM-DD'`).
bool isSpecialBudgetEnded(
  SpecialBudgetMeta meta, {
  required String todayDateKey,
}) {
  final edate = meta.endDate;
  if (edate == null || edate.isEmpty) return false;
  return edate.compareTo(todayDateKey) < 0;
}

/// Returns `true` when [configuredTagIds] is non-empty and every configured
/// tag ID has been deleted from [allTags].
bool areAllSpecialBudgetTagsDeleted(
  List<String> configuredTagIds,
  Iterable<BudgetTagNode> allTags,
) {
  if (configuredTagIds.isEmpty) return false;
  final liveIds = <String>{for (final t in allTags) t.tagId};
  return !configuredTagIds.any(liveIds.contains);
}

/// Formats the date range portion of a special budget scope summary.
String formatSpecialBudgetPeriodLabel(SpecialBudgetMeta meta) {
  final s = meta.startDate;
  final e = meta.endDate;
  if (s != null && e != null) return '$s ~ $e';
  if (s != null) return '$s 起';
  if (e != null) return '截至 $e';
  return '全时段';
}

/// Formats the single-line scope summary displayed on a special budget card
/// (e.g. `'2026-05-01 ~ 2026-05-05 · #日本旅行'`, `'2026-03-01 起 · 居家'`,
/// `'2026-05-01 ~ 2026-05-05 · 全部支出'`, or `'... · 原关联标签已删除'`).
String formatSpecialBudgetScopeSummary({
  required SpecialBudgetMeta meta,
  required Map<int, String> categoryNamesById,
  required Iterable<BudgetTagNode> allTags,
}) {
  final periodPart = formatSpecialBudgetPeriodLabel(meta);

  String? catPart;
  if (meta.categoryIds.isNotEmpty) {
    final names = <String>[
      for (final id in meta.categoryIds)
        if (categoryNamesById[id] != null &&
            categoryNamesById[id]!.trim().isNotEmpty)
          categoryNamesById[id]!.trim(),
    ];
    if (names.isEmpty) {
      catPart = '指定分类';
    } else if (names.length <= 2) {
      catPart = names.join('、');
    } else {
      catPart = '${names.take(2).join('、')}等${names.length}类';
    }
  }

  String? tagPart;
  if (meta.tagIds.isNotEmpty) {
    final tagById = <String, BudgetTagNode>{
      for (final t in allTags) t.tagId: t,
    };
    final names = <String>[
      for (final id in meta.tagIds)
        if (tagById[id] != null && tagById[id]!.name.trim().isNotEmpty)
          '#${tagById[id]!.name.trim()}',
    ];
    if (names.isEmpty) {
      tagPart = '原关联标签已删除';
    } else if (names.length <= 2) {
      tagPart = names.join('、');
    } else {
      tagPart = '${names.take(2).join('、')}等${names.length}个标签';
    }
  }

  if (catPart == null && tagPart == null) {
    return '$periodPart · 全部支出';
  }
  if (catPart != null && tagPart != null) {
    return '$periodPart · $catPart · $tagPart';
  }
  return '$periodPart · ${catPart ?? tagPart!}';
}

BillLinks? _convertLinksForRates(
  BillLinks? links, {
  required String fallbackSourceCode,
  required String normTarget,
  required RateTable rates,
}) {
  if (links == null || links.children.isEmpty) return links;
  var changed = false;
  final convertedChildren = <LinkedBill>[];
  for (final item in links.children) {
    final hasTarget =
        (normalizeCurrency(item.assetCode) == normTarget &&
            item.assetAmount != null) ||
        (normalizeCurrency(item.baseCode) == normTarget &&
            item.baseAmount != null);
    if (hasTarget) {
      convertedChildren.add(item);
      continue;
    }
    final srcCode = normalizeCurrency(item.assetCode) ?? fallbackSourceCode;
    if (srcCode == normTarget) {
      convertedChildren.add(item);
      continue;
    }
    final rawAmt = item.assetAmount ?? item.amount;
    final convAmt = rates.convert(rawAmt, srcCode, normTarget);
    changed = true;
    convertedChildren.add(
      LinkedBill(
        billId: item.billId,
        amount: item.amount,
        assetCode: item.assetCode,
        assetAmount: item.assetAmount,
        baseCode: normTarget,
        baseAmount: convAmt,
      ),
    );
  }
  if (!changed) return links;
  return BillLinks(originId: links.originId, children: convertedChildren);
}

StatEntry _normalizeEntryForSpecialRates(
  StatEntry e, {
  required String? bookedCurrency,
  required String normTarget,
  required RateTable? rates,
}) {
  if (rates == null) return e;

  final c = e.currency;
  CurrencySnapshot? effectiveCurrency = c;
  var fallbackSourceCode = normTarget;

  if (c != null && c.isValid) {
    final snapSource = normalizeCurrency(c.sourceCode);
    final snapAsset = normalizeCurrency(c.assetCode);
    final snapBase = normalizeCurrency(c.baseCode);
    fallbackSourceCode =
        snapAsset ??
        snapSource ??
        normalizeCurrency(bookedCurrency) ??
        normTarget;
    final alreadyHasTarget =
        snapSource == normTarget ||
        (snapAsset == normTarget && c.assetNet != null) ||
        (snapBase == normTarget && c.baseAmount != null);
    if (!alreadyHasTarget && fallbackSourceCode != normTarget) {
      final rawMinor = c.assetNet ?? e.moneyMinor;
      final converted = rates.convert(rawMinor, fallbackSourceCode, normTarget);
      effectiveCurrency = CurrencySnapshot(
        sourceCode: c.sourceCode,
        sourceGross: c.sourceGross,
        assetCode: c.assetCode ?? fallbackSourceCode,
        assetNet: c.assetNet ?? e.moneyMinor,
        baseCode: normTarget,
        baseAmount: converted,
        assetDiscount: c.assetDiscount,
        baseDiscount: c.baseDiscount,
      );
    }
  } else {
    final booked = normalizeCurrency(bookedCurrency);
    if (booked != null && booked != normTarget) {
      fallbackSourceCode = booked;
      final converted = rates.convert(e.moneyMinor, booked, normTarget);
      effectiveCurrency = CurrencySnapshot(
        sourceCode: booked,
        sourceGross: e.moneyMinor + (e.discountMinor ?? BigInt.zero),
        assetCode: booked,
        assetNet: e.moneyMinor,
        baseCode: normTarget,
        baseAmount: converted,
      );
    }
  }

  RecordRelations? effectiveRelations = e.relations;
  if (effectiveRelations != null && fallbackSourceCode != normTarget) {
    final nextRefunds = _convertLinksForRates(
      effectiveRelations.refunds,
      fallbackSourceCode: fallbackSourceCode,
      normTarget: normTarget,
      rates: rates,
    );
    final nextReimburse = _convertLinksForRates(
      effectiveRelations.reimbursements,
      fallbackSourceCode: fallbackSourceCode,
      normTarget: normTarget,
      rates: rates,
    );
    if (!identical(nextRefunds, effectiveRelations.refunds) ||
        !identical(nextReimburse, effectiveRelations.reimbursements)) {
      effectiveRelations = RecordRelations()
        ..refunds = nextRefunds
        ..reimbursements = nextReimburse
        ..transferFee = effectiveRelations.transferFee;
    }
  }

  if (identical(effectiveCurrency, c) &&
      identical(effectiveRelations, e.relations)) {
    return e;
  }

  return StatEntry(
    type: e.type,
    subType: e.subType,
    moneyMinor: e.moneyMinor,
    discountMinor: e.discountMinor,
    currency: effectiveCurrency,
    relations: effectiveRelations,
    installment: e.installment,
    excludeExIn: e.excludeExIn,
    excludeBudget: e.excludeBudget,
  );
}

/// Computes special budget (`budget_type == 3`) usage across a custom local
/// closed date range `[startDate 00:00:00.000, endDate 23:59:59.999]`, optional
/// 2-level expense category tree filter [categoryIds], and optional 2-level
/// tag/tag-group filter [tagIds] using `StatScope.budget` (R2–R6).
///
/// When [tagIds] is non-empty and all configured tags were deleted from
/// [allTags], matches 0 records rather than widening to all bills.
BudgetUsage computeSpecialBudgetUsage({
  required BigInt amountMinor,
  int? budgetId,
  String? startDate,
  String? endDate,
  List<int> categoryIds = const <int>[],
  List<String> tagIds = const <String>[],
  required Iterable<BudgetCategoryNode> allCategories,
  Iterable<BudgetTagNode>? allTags,
  required Iterable<SpecialBudgetRecordInput> records,
  String target = 'CNY',
  RateTable? rates,
}) {
  final startMs = specialBudgetStartMs(startDate);
  final endMs = specialBudgetEndMs(endDate);
  final normTarget = normalizeCurrency(target) ?? target.trim().toUpperCase();

  Set<int>? expandedCatIds;
  if (categoryIds.isNotEmpty) {
    final catList = allCategories.toList(growable: false);
    final catById = <int, BudgetCategoryNode>{for (final c in catList) c.id: c};
    expandedCatIds = <int>{};
    for (final cid in categoryIds) {
      if (cid <= 0) continue;
      expandedCatIds.add(cid);
      final node = catById[cid];
      if (node == null || node.parentCatId == -1) {
        for (final child in catList) {
          if (child.parentCatId == cid) {
            expandedCatIds.add(child.id);
          }
        }
      }
    }
  }

  Set<String>? expandedTagIds;
  if (tagIds.isNotEmpty) {
    expandedTagIds = <String>{};
    if (allTags == null) {
      for (final tid in tagIds) {
        final trimmed = tid.trim();
        if (trimmed.isNotEmpty) {
          expandedTagIds.add(trimmed);
        }
      }
    } else {
      final tagList = allTags.toList(growable: false);
      final liveTagById = <String, BudgetTagNode>{
        for (final t in tagList) t.tagId: t,
      };
      for (final rawTid in tagIds) {
        final tid = rawTid.trim();
        if (tid.isEmpty) continue;
        final liveTag = liveTagById[tid];
        if (liveTag == null) {
          // Configured tag was deleted: do NOT widen to all records.
          continue;
        }
        expandedTagIds.add(tid);
        for (final candidate in tagList) {
          if (candidate.normalizedParentTagId == tid) {
            expandedTagIds.add(candidate.tagId);
          }
        }
      }
    }
  }

  final matched = <String>[];
  var rawUsedMinor = BigInt.zero;
  var billCount = 0;

  // Short-circuit if tag filter was configured but all selected tags were deleted.
  if (expandedTagIds != null && expandedTagIds.isEmpty) {
    return BudgetUsage(
      budgetId: budgetId,
      budgetType: BudgetTypeCode.special,
      categoryId: -1,
      amountMinor: amountMinor,
      rawUsedMinor: BigInt.zero,
      billCount: 0,
      matchedRecordIds: const <String>[],
    );
  }

  for (final r in records) {
    if (startMs != null && r.recordTimeMs < startMs) continue;
    if (endMs != null && r.recordTimeMs > endMs) continue;
    if (expandedCatIds != null && !expandedCatIds.contains(r.recordCatId)) {
      continue;
    }
    if (expandedTagIds != null) {
      if (r.tagIds.isEmpty || !r.tagIds.any(expandedTagIds.contains)) {
        continue;
      }
    }

    final effectiveEntry = _normalizeEntryForSpecialRates(
      r.entry,
      bookedCurrency: r.bookedCurrency,
      normTarget: normTarget,
      rates: rates,
    );
    final single = aggregateIncomeExpense(
      [effectiveEntry],
      target: normTarget,
      scope: StatScope.budget,
    );
    if (single.expense != BigInt.zero) {
      matched.add(r.recordId);
      rawUsedMinor += single.expense;
      billCount += single.expenseCount;
    } else if (effectiveEntry.type == RecordType.expense &&
        effectiveEntry.moneyMinor > BigInt.zero &&
        single.income == BigInt.zero &&
        single.expenseCount > 0) {
      // Full refund: net expense is 0.00 but counts as 1 bill (docs/modules/budget.md R5)
      matched.add(r.recordId);
      billCount += 1;
    }
  }

  return BudgetUsage(
    budgetId: budgetId,
    budgetType: BudgetTypeCode.special,
    categoryId: -1,
    amountMinor: amountMinor,
    rawUsedMinor: rawUsedMinor,
    billCount: billCount,
    matchedRecordIds: matched,
  );
}

/// Resolves real-time budget hint during bill entry using 3-level fallback:
/// 1. Direct category budget
/// 2. Parent primary category budget (if current is a subcategory)
/// 3. Total budget for the period (expense-side only, including unselected category)
/// 4. null
BudgetUsage? resolveRecordBudgetHint({
  required int selectedCatId,
  required Map<int, BudgetCategoryNode> categoryMap,
  required Map<int, BudgetUsage> categoryBudgets,
  BudgetUsage? totalBudget,
  int recordDirection = RecordDirection.expense,
}) {
  if (selectedCatId <= 0) {
    return recordDirection == RecordDirection.expense ? totalBudget : null;
  }

  final direct = categoryBudgets[selectedCatId];
  if (direct != null) return direct;

  final node = categoryMap[selectedCatId];
  if (node != null && node.parentCatId != -1) {
    final parentBudget = categoryBudgets[node.parentCatId];
    if (parentBudget != null) return parentBudget;
  }

  if (node != null && node.type != RecordDirection.expense) {
    return null;
  }
  if (node == null && recordDirection != RecordDirection.expense) {
    return null;
  }

  return totalBudget;
}
