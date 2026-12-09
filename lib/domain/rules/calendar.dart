import 'dart:convert';

import '../model/codes.dart';
import 'income_expense.dart';

/// Calendar month representation for public calendar natural month [1..lastDay].
/// (docs/modules/calendar.md R1: natural month, unaffected by book start_day).
final class CalendarMonth {
  CalendarMonth(int year, int month)
    : start = DateTime(year, month, 1),
      end = DateTime(
        year,
        month + 1,
        1,
      ).subtract(const Duration(milliseconds: 1));

  final DateTime start;
  final DateTime end;

  int get year => start.year;
  int get month => start.month;
  int get startMs => start.millisecondsSinceEpoch;
  int get endMs => end.millisecondsSinceEpoch;

  /// Days in this calendar month (28, 29, 30, or 31).
  int get daysInMonth => DateTime(start.year, start.month + 1, 0).day;

  /// ISO 8601 weekday of day 1: 1 = Monday, 7 = Sunday.
  int get firstWeekday => start.weekday;

  CalendarMonth previous() => CalendarMonth(year, month - 1);
  CalendarMonth next() => CalendarMonth(year, month + 1);
}

/// Daily summary for a single day in the calendar month.
final class CalendarDailySummary<T> {
  const CalendarDailySummary({
    required this.day,
    required this.incomeExpense,
    required this.records,
  });

  final int day;
  final IncomeExpense incomeExpense;
  final List<T> records;

  bool get hasRecords => records.isNotEmpty;
  bool get hasIncome => incomeExpense.income != BigInt.zero;
  bool get hasExpense => incomeExpense.expense != BigInt.zero;
}

/// Returns true if [type] is visible in calendar view (R2: excludes type 4 and 15).
bool isCalendarRecordVisible(int type) =>
    type != RecordType.balanceAdjust && type != RecordType.reimburseReceipt;

/// Groups records by day of the month (1..31). Excludes type 4 and 15.
Map<int, List<T>> groupCalendarRecordsByDay<T>(
  Iterable<T> items, {
  required int Function(T) recordTimeOf,
  int Function(T)? typeOf,
}) {
  final map = <int, List<T>>{};
  for (final item in items) {
    if (typeOf != null && !isCalendarRecordVisible(typeOf(item))) {
      continue;
    }
    final dt = DateTime.fromMillisecondsSinceEpoch(recordTimeOf(item));
    map.putIfAbsent(dt.day, () => <T>[]).add(item);
  }
  return map;
}

/// Computes daily summaries for all days in [month].
///
/// Rules (docs/modules/calendar.md):
/// - Uses aggregateIncomeExpense per day (R3, R4, R5);
/// - exclude_ex_in=1 amounts are counted as 0, but records remain in [records];
/// - Transfer (type 2) amounts count as 0, but records remain in [records];
/// - Refund / reimbursable net logic applies per day;
/// - Type 4 and 15 are excluded from both totals and records list.
Map<int, CalendarDailySummary<T>> summarizeCalendarMonth<T>(
  CalendarMonth month,
  Iterable<T> items, {
  required int Function(T) recordTimeOf,
  required StatEntry Function(T) statEntryOf,
  String target = 'CNY',
}) {
  final grouped = groupCalendarRecordsByDay(
    items,
    recordTimeOf: recordTimeOf,
    typeOf: (item) => statEntryOf(item).type,
  );
  final result = <int, CalendarDailySummary<T>>{};
  for (var d = 1; d <= month.daysInMonth; d++) {
    final dayItems = grouped[d] ?? const [];
    result[d] = CalendarDailySummary<T>(
      day: d,
      incomeExpense: aggregateIncomeExpense(
        dayItems.map(statEntryOf),
        target: target,
        scope: StatScope.home,
      ),
      records: dayItems,
    );
  }
  return result;
}

/// Clamps credit card repayment day to month length (docs/modules/calendar.md R5).
/// -2 means end of month (月底).
int clampRepaymentDay(int repaymentDay, int year, int month) {
  final lastDay = DateTime(year, month + 1, 0).day;
  if (repaymentDay == -2) return lastDay;
  if (repaymentDay > lastDay) return lastDay;
  if (repaymentDay < 1) return 1;
  return repaymentDay;
}

/// Resolves all credit card repayment days falling in calendar `(year, month)`
/// from `credit_info` or `extra_info` JSON (`docs/modules/calendar.md` R5 / `P-09`).
///
/// Supports fixed monthly repayment days (`1..30` or `-2` end-of-month, clamped
/// to short months) and offset mode (`repayment_day_after_bd == true`,
/// `statementDate + N` days). When `repayment_day == -1` (unset), returns an
/// empty list. In range mode (`repayment_day_end` configured), conservatively
/// outputs only the range start day corresponding to `repayment_day`.
List<int> parseRepaymentDays(String? jsonStr, int year, int month) {
  if (jsonStr == null || jsonStr.trim().isEmpty) return const <int>[];
  try {
    final map = jsonDecode(jsonStr);
    if (map is! Map) return const <int>[];
    final raw = map['repayment_day'];
    if (raw is! int || raw == -1) return const <int>[];

    final afterBd = map['repayment_day_after_bd'] == true;
    if (!afterBd) {
      if (raw != -2 && (raw < 1 || raw > 31)) return const <int>[];
      return <int>[clampRepaymentDay(raw, year, month)];
    }

    final billDay = map['bill_day'];
    if (billDay is! int || billDay == -1 || raw < 0) {
      return const <int>[];
    }
    if (billDay != -2 && (billDay < 1 || billDay > 31)) {
      return const <int>[];
    }
    final billDayCounted = map['bill_day_count'] is bool
        ? map['bill_day_count'] as bool
        : true;

    final matched = <int>{};
    // Offset N can be up to 365 days; check statement cycles across [-13..1] months.
    final targetIndex = year * 12 + (month - 1);
    for (var delta = -13; delta <= 1; delta++) {
      final cycleIndex = targetIndex + delta;
      final cy = cycleIndex ~/ 12;
      final cm = (cycleIndex % 12) + 1;
      final DateTime stmtDate;
      if (billDay == 1 && !billDayCounted) {
        stmtDate = cm == 12 ? DateTime(cy + 1, 1, 1) : DateTime(cy, cm + 1, 1);
      } else {
        final last = DateTime(cy, cm + 1, 0).day;
        final anchor = billDay == -2
            ? last
            : (billDay > last ? last : (billDay < 1 ? 1 : billDay));
        stmtDate = DateTime(cy, cm, anchor);
      }
      final due = DateTime(stmtDate.year, stmtDate.month, stmtDate.day + raw);
      if (due.year == year && due.month == month) {
        matched.add(due.day);
      }
    }
    final sorted = matched.toList()..sort();
    return sorted;
  } catch (_) {
    return const <int>[];
  }
}

/// Parses repayment day from credit_info or extra_info JSON (R7).
int? parseRepaymentDay(String? jsonStr, int year, int month) {
  final days = parseRepaymentDays(jsonStr, year, month);
  return days.isEmpty ? null : days.first;
}
