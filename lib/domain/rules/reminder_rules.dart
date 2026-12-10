import 'dart:convert';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../ledger/asset_json.dart';
import '../ledger/record_extra.dart';
import '../ledger/record_relations.dart';
import '../model/codes.dart';
import 'asset_overview.dart' show normalizeCurrency;
import 'debt_rules.dart' show LoanInfo;
import 'fixed_deposit.dart'
    show
        FixedDepositStatus,
        decodeFixedDepositList,
        isFixedDepositEligibleAccount;
import 'periodic_records.dart'
    show
        CalendarDate,
        PeriodExtra,
        PeriodScheduleSpec,
        PeriodState,
        computeNextDueDate,
        noLastAddDate,
        parseHourMinute,
        shouldRuleEnd;

/// Neutral default notification copy when custom tip is blank (BRAND-001, docs/modules/reminder.md R1).
const String defaultReminderTip = '是时候来记账啦！';

/// Android notification channel metadata (docs/modules/reminder.md §6).
const String reminderNotificationChannelId = 'bookkeeping_reminder';
const String reminderNotificationChannelName = '记账提醒';

/// Deep-link target route when tapping a daily reminder notification (R3).
const String reminderLaunchRoute = '/record/new';

const int minutesPerDay = 24 * 60;

/// ISO 8601 7-bit weekday mask constants (`bit 0 = Mon(1) .. bit 6 = Sun(7)`).
const int mondayReminderMask = 1 << 0;
const int tuesdayReminderMask = 1 << 1;
const int wednesdayReminderMask = 1 << 2;
const int thursdayReminderMask = 1 << 3;
const int fridayReminderMask = 1 << 4;
const int saturdayReminderMask = 1 << 5;
const int sundayReminderMask = 1 << 6;
const int workdaysReminderMask = 0x1F;
const int allWeekdaysReminderMask = 0x7F;

/// Canonical ascending ISO 8601 weekday list (`1 = Mon .. 7 = Sun`).
const List<int> allReminderWeekdays = <int>[1, 2, 3, 4, 5, 6, 7];

/// Exclusive upper bound for timezone-free weekday-encoded `reminder_time`
/// values (`128 * 1440 = 184320`, well below any real legacy epoch-ms timestamp).
const int maxEncodedReminderSchedule = 128 * minutesPerDay;

/// High-level preset classification of a reminder weekday mask.
enum ReminderRepeatPreset { everyday, workdays, custom }

/// Returns the single bit for an ISO 8601 weekday (`1 = Mon .. 7 = Sun`).
int reminderWeekdayBit(int isoWeekday) {
  if (isoWeekday < 1 || isoWeekday > 7) {
    throw const Failure(FailureCode.validation, '提醒星期无效');
  }
  return 1 << (isoWeekday - 1);
}

/// Validates that [weekdayMask] selects at least one weekday within `1..127`.
int validateReminderWeekdayMask(int weekdayMask) {
  if (weekdayMask < 1 || weekdayMask > allWeekdaysReminderMask) {
    throw const Failure(FailureCode.validation, '请至少选择一个提醒星期');
  }
  return weekdayMask;
}

/// Normalizes an optional/untrusted weekday mask into `1..127` (fallback: everyday).
int normalizeReminderWeekdayMask(int? rawMask) {
  if (rawMask == null) return allWeekdaysReminderMask;
  final masked = rawMask & allWeekdaysReminderMask;
  return masked == 0 ? allWeekdaysReminderMask : masked;
}

/// Converts a 7-bit [weekdayMask] into an ascending ISO weekday list (`1..7`).
List<int> reminderWeekdaysFromMask(int weekdayMask) {
  final mask = normalizeReminderWeekdayMask(weekdayMask);
  return <int>[
    for (var day = 1; day <= 7; day++)
      if ((mask & (1 << (day - 1))) != 0) day,
  ];
}

/// Converts an optional ISO weekday collection (`1..7`) into a 7-bit mask
/// (`1..127`), falling back to [allWeekdaysReminderMask] when null or empty.
int reminderWeekdayMaskFromList(Iterable<int>? weekdays) {
  if (weekdays == null) return allWeekdaysReminderMask;
  var mask = 0;
  for (final day in weekdays) {
    if (day >= 1 && day <= 7) {
      mask |= 1 << (day - 1);
    }
  }
  return mask == 0 ? allWeekdaysReminderMask : mask;
}

/// Classifies a weekday mask into `everyday`, `workdays`, or `custom`.
ReminderRepeatPreset classifyReminderWeekdayMask(int weekdayMask) {
  final mask = normalizeReminderWeekdayMask(weekdayMask);
  if (mask == allWeekdaysReminderMask) return ReminderRepeatPreset.everyday;
  if (mask == workdaysReminderMask) return ReminderRepeatPreset.workdays;
  return ReminderRepeatPreset.custom;
}

/// Formats a compact user-facing weekday label that never overflows narrow `360dp` rows:
/// - `0x7F` -> `'每天'`
/// - `0x1F` -> `'工作日'`
/// - `<= 2` selected days -> `'周一'` / `'周六、周日'`
/// - `>= 3` non-workday days -> `'周一、三、五'`
String formatReminderWeekdayLabel(int weekdayMask) {
  final mask = normalizeReminderWeekdayMask(weekdayMask);
  if (mask == allWeekdaysReminderMask) return '每天';
  if (mask == workdaysReminderMask) return '工作日';

  const fullNames = <int, String>{
    1: '周一',
    2: '周二',
    3: '周三',
    4: '周四',
    5: '周五',
    6: '周六',
    7: '周日',
  };
  const compactNames = <int, String>{
    1: '一',
    2: '二',
    3: '三',
    4: '四',
    5: '五',
    6: '六',
    7: '日',
  };

  final days = reminderWeekdaysFromMask(mask);
  if (days.length <= 2) {
    return days.map((d) => fullNames[d]!).join('、');
  }
  return '周${days.map((d) => compactNames[d]!).join('、')}';
}

/// Encodes `(time, weekdayMask)` into `reminder_event.reminder_time` without DDL changes:
/// - Everyday (`0x7F`): `0..1439` (`time.minuteOfDay`), 100% compatible with legacy storage.
/// - Subset (`1..126`): `weekdayMask * 1440 + time.minuteOfDay` (`1440..182879`).
int encodeStoredReminderSchedule(
  ReminderTime time, {
  int weekdayMask = allWeekdaysReminderMask,
}) {
  final validMask = validateReminderWeekdayMask(weekdayMask);
  if (validMask == allWeekdaysReminderMask) {
    return time.minuteOfDay;
  }
  return validMask * minutesPerDay + time.minuteOfDay;
}

/// Decodes a stored `reminder_event.reminder_time` integer into `(time, weekdayMask)`:
/// - `0 <= raw < 1440`: `(minuteOfDay: raw, weekdayMask: 0x7F)`
/// - `1440 <= raw < 184320`: `(minuteOfDay: raw % 1440, weekdayMask: raw ~/ 1440 == 127 ? 0x7F : raw ~/ 1440)`
/// - `raw < 0 || raw >= 184320`: legacy epoch-ms timestamp converted via local [DateTime] with `weekdayMask: 0x7F`.
({ReminderTime time, int weekdayMask}) normalizeStoredReminderSchedule(
  int rawReminderTime,
) {
  if (rawReminderTime >= 0 && rawReminderTime < minutesPerDay) {
    return (
      time: ReminderTime.fromMinuteOfDay(rawReminderTime),
      weekdayMask: allWeekdaysReminderMask,
    );
  }
  if (rawReminderTime >= minutesPerDay &&
      rawReminderTime < maxEncodedReminderSchedule) {
    final rawMask = rawReminderTime ~/ minutesPerDay;
    final minuteOfDay = rawReminderTime % minutesPerDay;
    final mask = rawMask == allWeekdaysReminderMask
        ? allWeekdaysReminderMask
        : rawMask;
    return (time: ReminderTime.fromMinuteOfDay(minuteOfDay), weekdayMask: mask);
  }
  final local = DateTime.fromMillisecondsSinceEpoch(rawReminderTime);
  return (
    time: ReminderTime(local.hour, local.minute),
    weekdayMask: allWeekdaysReminderMask,
  );
}

/// Local `ti_preference` key storing serialized [DueReminderSettings] JSON.
const String prefKeyDueReminderSettings = 'due_reminder_settings';

/// Default minute-of-day (`09:00`) for financial due reminders.
const int defaultDueRemindMinuteOfDay = 9 * 60;

/// Supported advance-days modes for financial due reminders (`0`, `1`, `3`).
const Set<int> allowedDueAdvanceDaysModes = <int>{0, 1, 3};

/// Rolling lookahead window (calendar days) for one-shot due reminders.
const int dueReminderHorizonDays = 60;

/// Minimum notification ID reserved for derived one-shot due reminders,
/// strictly disjoint from `reminder_event` primary keys (`1..999999`).
const int dueReminderMinId = 1000000;
const int _dueReminderIdSpan = 1900000000;

/// OS-enforced pending notification limits for quota trimming.
const int applePendingNotificationQuota = 64;
const int ohosPendingReminderQuota = 30;

/// Daily wall-clock reminder time decoupled from any epoch base date (docs/modules/reminder.md R1).
final class ReminderTime implements Comparable<ReminderTime> {
  factory ReminderTime(int hour, int minute) {
    if (hour < 0 || hour > 23 || minute < 0 || minute > 59) {
      throw const Failure(FailureCode.validation, '提醒时间无效');
    }
    return ReminderTime._(hour, minute);
  }

  const ReminderTime._(this.hour, this.minute);

  factory ReminderTime.fromMinuteOfDay(int minuteOfDay) {
    if (minuteOfDay < 0 || minuteOfDay >= minutesPerDay) {
      throw const Failure(FailureCode.validation, '提醒时间无效');
    }
    return ReminderTime._(minuteOfDay ~/ 60, minuteOfDay % 60);
  }

  /// Normalizes a stored `reminder_event.reminder_time` integer (`docs/modules/reminder.md` R1).
  ///
  /// Values in `0..1439` are everyday `minuteOfDay`; values in `1440..184319`
  /// are timezone-free weekday-encoded schedules (`mask * 1440 + minuteOfDay`)
  /// whose time-of-day is decoded via `rawReminderTime % 1440`. Legacy imported
  /// values `< 0` or `>= 184320` (such as `2020-12-19 HH:mm:00.000` epoch ms)
  /// are converted via local [DateTime] into `(hour, minute)`.
  factory ReminderTime.normalizeStored(int rawReminderTime) {
    if (rawReminderTime >= 0 && rawReminderTime < maxEncodedReminderSchedule) {
      final minuteOfDay = rawReminderTime % minutesPerDay;
      return ReminderTime._(minuteOfDay ~/ 60, minuteOfDay % 60);
    }
    final local = DateTime.fromMillisecondsSinceEpoch(rawReminderTime);
    return ReminderTime._(local.hour, local.minute);
  }

  final int hour;
  final int minute;

  /// `0..1439` (`hour * 60 + minute`).
  int get minuteOfDay => hour * 60 + minute;

  /// Zero-padded `"HH:mm"`, e.g. `"08:00"`, `"20:00"`.
  String get hhmm =>
      '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';

  /// Display time label in list UI, e.g. `"每天 20:00"`.
  String get dailyLabel => '每天 $hhmm';

  @override
  int compareTo(ReminderTime other) => minuteOfDay.compareTo(other.minuteOfDay);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ReminderTime && hour == other.hour && minute == other.minute;

  @override
  int get hashCode => Object.hash(hour, minute);

  @override
  String toString() => hhmm;
}

/// Convenience helper returning `0..1439` for any stored `reminder_time`.
int normalizeReminderMinuteOfDay(int rawReminderTime) =>
    ReminderTime.normalizeStored(rawReminderTime).minuteOfDay;

/// Preserves blank/null `reminder_tip` as empty `''` for DB storage and edit
/// dialogs so blank tips are never overwritten by default copy (`docs/modules/reminder.md` R1..R3).
String normalizeReminderTip(String? rawTip) {
  if (rawTip == null) return '';
  final trimmed = rawTip.trim();
  return trimmed.isEmpty ? '' : trimmed;
}

/// Resolves the user-visible / notification copy, falling back to
/// [defaultReminderTip] when [rawTip] is null or blank (`docs/modules/reminder.md` R1, `BRAND-001`).
String effectiveReminderTip(String? rawTip) {
  final clean = normalizeReminderTip(rawTip);
  return clean.isEmpty ? defaultReminderTip : clean;
}

/// Domain entity for a scheduled bookkeeping reminder (docs/modules/reminder.md R1..R3).
final class ReminderItem {
  ReminderItem({
    required this.id,
    required this.time,
    this.weekdayMask = allWeekdaysReminderMask,
    String? customTip,
  }) : customTip = normalizeReminderTip(customTip) {
    validateReminderWeekdayMask(weekdayMask);
  }

  factory ReminderItem.fromStored({
    required int id,
    required int rawReminderTime,
    String? rawReminderTip,
  }) {
    final decoded = normalizeStoredReminderSchedule(rawReminderTime);
    return ReminderItem(
      id: id,
      time: decoded.time,
      weekdayMask: decoded.weekdayMask,
      customTip: rawReminderTip,
    );
  }

  final int id;
  final ReminderTime time;

  /// ISO 8601 7-bit weekday mask (`1..127`, `bit 0 = Mon .. bit 6 = Sun`).
  final int weekdayMask;

  /// User's custom tip, or `''` when left blank (`docs/modules/reminder.md` R1..R3).
  final String customTip;

  int get minuteOfDay => time.minuteOfDay;

  /// Ascending ISO weekday numbers (`1 = Mon .. 7 = Sun`).
  List<int> get weekdays => reminderWeekdaysFromMask(weekdayMask);

  bool get isEveryday => weekdayMask == allWeekdaysReminderMask;

  /// Compact weekday label, e.g. `'每天'`, `'工作日'`, `'周六、周日'`, `'周一、三、五'`.
  String get repeatLabel => formatReminderWeekdayLabel(weekdayMask);

  /// Encoded `reminder_event.reminder_time` value for DB persistence.
  int get storedReminderTime =>
      encodeStoredReminderSchedule(time, weekdayMask: weekdayMask);

  /// `"每天 20:00"`, `"工作日 08:30"`, `"周六、周日 10:00"`, etc. (`docs/modules/reminder.md` R1).
  String get displayTime => '$repeatLabel ${time.hhmm}';

  /// Custom tip when non-empty, otherwise `'是时候来记账啦！'` (`docs/modules/reminder.md` R1).
  String get displayTip => effectiveReminderTip(customTip);

  /// Notification title when fired (`docs/modules/reminder.md` R1).
  String get notificationTitle => effectiveReminderTip(customTip);

  /// Secondary notification text when fired.
  String get notificationBody => '$displayTime · 点击记一笔';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ReminderItem &&
          id == other.id &&
          time == other.time &&
          weekdayMask == other.weekdayMask &&
          customTip == other.customTip;

  @override
  int get hashCode => Object.hash(id, time, weekdayMask, customTip);
}

/// Rejects reminders that share the same `(hour, minute)` and have overlapping
/// weekdays (`(existing.weekdayMask & candidateMask) != 0`, `docs/modules/reminder.md` R1).
///
/// Disjoint weekday subsets at the same `HH:mm` (e.g. `工作日 20:00` + `周六、周日 20:00`)
/// are allowed. When updating an existing reminder, pass [excludingId] so editing
/// the same reminder never collides with itself.
void validateNoDuplicateReminder(
  Iterable<ReminderItem> existing,
  ReminderTime candidate, {
  int weekdayMask = allWeekdaysReminderMask,
  int? excludingId,
}) {
  final candidateMask = validateReminderWeekdayMask(weekdayMask);
  for (final item in existing) {
    if (excludingId != null && item.id == excludingId) continue;
    if (item.time.minuteOfDay == candidate.minuteOfDay &&
        (item.weekdayMask & candidateMask) != 0) {
      if (item.weekdayMask == allWeekdaysReminderMask &&
          candidateMask == allWeekdaysReminderMask) {
        throw const Failure(FailureCode.validation, '不能重复创建提醒时间');
      }
      throw const Failure(FailureCode.validation, '该时间在所选星期已存在提醒');
    }
  }
}

/// Backward-compatible alias for [validateNoDuplicateReminder].
void validateNoDuplicateReminderTime(
  Iterable<ReminderItem> existing,
  ReminderTime candidate, {
  int weekdayMask = allWeekdaysReminderMask,
  int? excludingId,
}) => validateNoDuplicateReminder(
  existing,
  candidate,
  weekdayMask: weekdayMask,
  excludingId: excludingId,
);

/// Sorts reminders ascending by `(minuteOfDay ASC, weekdayMask ASC, id ASC)`
/// (`docs/modules/reminder.md` R1).
List<ReminderItem> sortReminderItems(Iterable<ReminderItem> items) {
  final list = List<ReminderItem>.of(items);
  list.sort((a, b) {
    final cmp = a.time.minuteOfDay.compareTo(b.time.minuteOfDay);
    if (cmp != 0) return cmp;
    final maskCmp = a.weekdayMask.compareTo(b.weekdayMask);
    if (maskCmp != 0) return maskCmp;
    return a.id.compareTo(b.id);
  });
  return list;
}

/// Computes the next local calendar fire [DateTime] strictly after [now]
/// matching [weekdayMask] without fixed-millisecond drift or cross-midnight
/// day skipping (`docs/modules/reminder.md` R3).
DateTime computeNextReminderFireTime(
  ReminderTime time,
  DateTime now, {
  int weekdayMask = allWeekdaysReminderMask,
}) {
  final mask = validateReminderWeekdayMask(weekdayMask);
  for (var dayOffset = 0; dayOffset <= 7; dayOffset++) {
    final candidate = DateTime(
      now.year,
      now.month,
      now.day + dayOffset,
      time.hour,
      time.minute,
    );
    if (!candidate.isAfter(now)) continue;
    final dayBit = 1 << (candidate.weekday - 1);
    if ((mask & dayBit) != 0) {
      return candidate;
    }
  }
  return DateTime(now.year, now.month, now.day + 7, time.hour, time.minute);
}

/// Trigger cadence of an OS-scheduled notification (`daily` repeating vs `once` one-shot).
enum ScheduledReminderKind {
  daily('daily'),
  once('once');

  const ScheduledReminderKind(this.wireKey);

  final String wireKey;

  static ScheduledReminderKind fromWireKey(String? raw) =>
      raw?.trim().toLowerCase() == 'once'
      ? ScheduledReminderKind.once
      : ScheduledReminderKind.daily;
}

/// Platform payload for a repeating or one-shot calendar reminder (`ADR-008`, `docs/modules/reminder.md` R1..R3).
final class ScheduledReminder {
  const ScheduledReminder({
    required this.id,
    this.kind = 'daily',
    required this.hour,
    required this.minute,
    required this.title,
    required this.body,
    this.route = reminderLaunchRoute,
    this.weekdays = allReminderWeekdays,
    this.year,
    this.month,
    this.day,
    this.fireAtEpochMs,
  });

  factory ScheduledReminder.fromItem(ReminderItem item) => ScheduledReminder(
    id: item.id,
    kind: ScheduledReminderKind.daily.wireKey,
    hour: item.time.hour,
    minute: item.time.minute,
    title: item.notificationTitle,
    body: item.notificationBody,
    route: reminderLaunchRoute,
    weekdays: item.weekdays,
  );

  factory ScheduledReminder.once({
    required int id,
    required int year,
    required int month,
    required int day,
    required int hour,
    required int minute,
    required String title,
    required String body,
    required String route,
    int? fireAtEpochMs,
  }) => ScheduledReminder(
    id: id,
    kind: ScheduledReminderKind.once.wireKey,
    year: year,
    month: month,
    day: day,
    hour: hour,
    minute: minute,
    fireAtEpochMs:
        fireAtEpochMs ??
        DateTime(year, month, day, hour, minute).millisecondsSinceEpoch,
    title: title,
    body: body,
    route: route,
  );

  factory ScheduledReminder.fromMap(Map<Object?, Object?> map) {
    final kind = ScheduledReminderKind.fromWireKey(
      map['kind'] as String?,
    ).wireKey;
    final year = (map['year'] as num?)?.toInt();
    final month = (map['month'] as num?)?.toInt();
    final day = (map['day'] as num?)?.toInt();
    final hour = (map['hour'] as num?)?.toInt() ?? 20;
    final minute = (map['minute'] as num?)?.toInt() ?? 0;
    final rawFireAt = (map['fireAtEpochMs'] as num?)?.toInt();
    final resolvedFireAt =
        rawFireAt ??
        (kind == 'once' && year != null && month != null && day != null
            ? DateTime(year, month, day, hour, minute).millisecondsSinceEpoch
            : null);

    final rawWeekdays = map['weekdays'];
    final parsedWeekdays = rawWeekdays is List
        ? reminderWeekdaysFromMask(
            reminderWeekdayMaskFromList(<int>[
              for (final entry in rawWeekdays)
                if (entry is num) entry.toInt(),
            ]),
          )
        : allReminderWeekdays;

    return ScheduledReminder(
      id: (map['id'] as num).toInt(),
      kind: kind,
      hour: hour,
      minute: minute,
      title: (map['title'] as String?) ?? defaultReminderTip,
      body: (map['body'] as String?) ?? '',
      route: (map['route'] as String?) ?? reminderLaunchRoute,
      weekdays: parsedWeekdays,
      year: year,
      month: month,
      day: day,
      fireAtEpochMs: resolvedFireAt,
    );
  }

  final int id;

  /// `'daily'` or `'once'`.
  final String kind;
  final int hour;
  final int minute;
  final String title;
  final String body;
  final String route;

  /// Ascending ISO weekdays (`1 = Mon .. 7 = Sun`) for repeating reminders.
  final List<int> weekdays;
  final int? year;
  final int? month;
  final int? day;
  final int? fireAtEpochMs;

  ScheduledReminderKind get kindEnum => ScheduledReminderKind.fromWireKey(kind);
  bool get isDaily => kindEnum == ScheduledReminderKind.daily;
  bool get isOnce => kindEnum == ScheduledReminderKind.once;

  /// Normalized 7-bit ISO weekday mask (`1..127`).
  int get weekdayMask => reminderWeekdayMaskFromList(weekdays);

  /// Normalized ascending ISO weekday list (`1..7`).
  List<int> get normalizedWeekdays => reminderWeekdaysFromMask(weekdayMask);

  /// Whether this repeating reminder fires on all 7 days of the week.
  bool get isEveryday => weekdayMask == allWeekdaysReminderMask;

  /// OS notification slot cost for quota accounting (`expandWeekdaysForQuota`
  /// is `true` on iOS/macOS where subset weekdays expand to `K` weekly requests).
  int pendingSlotCost({required bool expandWeekdaysForQuota}) {
    if (isOnce || !expandWeekdaysForQuota) return 1;
    final days = normalizedWeekdays;
    return days.length == 7 ? 1 : days.length;
  }

  /// Resolves the next fire epoch timestamp for quota sorting.
  int effectiveFireAtEpochMs(DateTime now) {
    if (isOnce) {
      if (fireAtEpochMs != null) return fireAtEpochMs!;
      if (year != null && month != null && day != null) {
        return DateTime(
          year!,
          month!,
          day!,
          hour,
          minute,
        ).millisecondsSinceEpoch;
      }
    }
    return computeNextReminderFireTime(
      ReminderTime(hour.clamp(0, 23), minute.clamp(0, 59)),
      now,
      weekdayMask: weekdayMask,
    ).millisecondsSinceEpoch;
  }

  Map<String, Object> toMap() => <String, Object>{
    'id': id,
    'kind': kind,
    'hour': hour,
    'minute': minute,
    'title': title,
    'body': body,
    'route': route,
    if (isDaily) 'weekdays': normalizedWeekdays,
    'year': ?year,
    'month': ?month,
    'day': ?day,
    'fireAtEpochMs': ?fireAtEpochMs,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ScheduledReminder &&
          id == other.id &&
          kind == other.kind &&
          hour == other.hour &&
          minute == other.minute &&
          title == other.title &&
          body == other.body &&
          route == other.route &&
          weekdayMask == other.weekdayMask &&
          year == other.year &&
          month == other.month &&
          day == other.day &&
          fireAtEpochMs == other.fireAtEpochMs;

  @override
  int get hashCode => Object.hash(
    id,
    kind,
    hour,
    minute,
    title,
    body,
    route,
    weekdayMask,
    year,
    month,
    day,
    fireAtEpochMs,
  );
}

/// Device-local configuration for financial due reminders stored under
/// [prefKeyDueReminderSettings] in `ti_preference`.
final class DueReminderSettings {
  const DueReminderSettings({
    this.creditRepayEnabled = true,
    this.fixedDepositEnabled = true,
    this.debtDueEnabled = true,
    this.periodicEnabled = false,
    this.remindMinuteOfDay = defaultDueRemindMinuteOfDay,
    this.advanceDaysMode = 3,
  });

  static const DueReminderSettings defaults = DueReminderSettings();

  final bool creditRepayEnabled;
  final bool fixedDepositEnabled;
  final bool debtDueEnabled;
  final bool periodicEnabled;

  /// `0..1439`, defaults to `540` (`09:00`).
  final int remindMinuteOfDay;

  /// Advance notification strategy:
  /// - `0`: due day only (`[0]`)
  /// - `1`: 1 day in advance + due day (`[1, 0]`)
  /// - `3`: 3 days in advance + due day (`[3, 0]`)
  final int advanceDaysMode;

  bool get hasAnyEnabled =>
      creditRepayEnabled ||
      fixedDepositEnabled ||
      debtDueEnabled ||
      periodicEnabled;

  ReminderTime get remindTime => ReminderTime.fromMinuteOfDay(
    remindMinuteOfDay.clamp(0, minutesPerDay - 1),
  );

  List<int> get advanceDayOffsets => switch (advanceDaysMode) {
    0 => const <int>[0],
    1 => const <int>[1, 0],
    _ => const <int>[3, 0],
  };

  String get advanceDaysLabel => switch (advanceDaysMode) {
    0 => '当天',
    1 => '提前 1 天',
    _ => '提前 3 天',
  };

  String get scheduleSummaryLabel => '$advanceDaysLabel · ${remindTime.hhmm}';

  DueReminderSettings validated() {
    if (remindMinuteOfDay < 0 || remindMinuteOfDay >= minutesPerDay) {
      throw const Failure(FailureCode.validation, '到期提醒时间无效');
    }
    if (!allowedDueAdvanceDaysModes.contains(advanceDaysMode)) {
      throw const Failure(
        FailureCode.validation,
        '提前提醒天数仅支持到期当天、提前 1 天或提前 3 天',
      );
    }
    return this;
  }

  DueReminderSettings copyWith({
    bool? creditRepayEnabled,
    bool? fixedDepositEnabled,
    bool? debtDueEnabled,
    bool? periodicEnabled,
    int? remindMinuteOfDay,
    int? advanceDaysMode,
  }) => DueReminderSettings(
    creditRepayEnabled: creditRepayEnabled ?? this.creditRepayEnabled,
    fixedDepositEnabled: fixedDepositEnabled ?? this.fixedDepositEnabled,
    debtDueEnabled: debtDueEnabled ?? this.debtDueEnabled,
    periodicEnabled: periodicEnabled ?? this.periodicEnabled,
    remindMinuteOfDay: remindMinuteOfDay ?? this.remindMinuteOfDay,
    advanceDaysMode: advanceDaysMode ?? this.advanceDaysMode,
  );

  Map<String, Object> toJson() => <String, Object>{
    'creditRepayEnabled': creditRepayEnabled,
    'fixedDepositEnabled': fixedDepositEnabled,
    'debtDueEnabled': debtDueEnabled,
    'periodicEnabled': periodicEnabled,
    'remindMinuteOfDay': remindMinuteOfDay,
    'advanceDaysMode': advanceDaysMode,
  };

  String encode() => jsonEncode(toJson());

  static DueReminderSettings parse(String? rawJson) {
    if (rawJson == null || rawJson.trim().isEmpty) {
      return defaults;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(rawJson);
    } on FormatException {
      return defaults;
    }
    if (decoded is! Map) return defaults;

    bool readBool(Object? raw, bool fallback) => switch (raw) {
      final bool b => b,
      final int n => n != 0,
      _ => fallback,
    };

    int readInt(Object? raw, int fallback) => switch (raw) {
      final int n => n,
      final num n => n.toInt(),
      final String s => int.tryParse(s.trim()) ?? fallback,
      _ => fallback,
    };

    final rawMinute = readInt(
      decoded['remindMinuteOfDay'],
      defaultDueRemindMinuteOfDay,
    );
    final minute = (rawMinute >= 0 && rawMinute < minutesPerDay)
        ? rawMinute
        : defaultDueRemindMinuteOfDay;

    final rawAdvance = readInt(decoded['advanceDaysMode'], 3);
    final advance = allowedDueAdvanceDaysModes.contains(rawAdvance)
        ? rawAdvance
        : 3;

    return DueReminderSettings(
      creditRepayEnabled: readBool(decoded['creditRepayEnabled'], true),
      fixedDepositEnabled: readBool(decoded['fixedDepositEnabled'], true),
      debtDueEnabled: readBool(decoded['debtDueEnabled'], true),
      periodicEnabled: readBool(decoded['periodicEnabled'], false),
      remindMinuteOfDay: minute,
      advanceDaysMode: advance,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DueReminderSettings &&
          creditRepayEnabled == other.creditRepayEnabled &&
          fixedDepositEnabled == other.fixedDepositEnabled &&
          debtDueEnabled == other.debtDueEnabled &&
          periodicEnabled == other.periodicEnabled &&
          remindMinuteOfDay == other.remindMinuteOfDay &&
          advanceDaysMode == other.advanceDaysMode;

  @override
  int get hashCode => Object.hash(
    creditRepayEnabled,
    fixedDepositEnabled,
    debtDueEnabled,
    periodicEnabled,
    remindMinuteOfDay,
    advanceDaysMode,
  );
}

/// Pure projection of an `asset` row for financial due reminder calculation.
final class DueReminderAssetInput {
  const DueReminderAssetInput({
    required this.id,
    required this.name,
    required this.type,
    this.subType = noRef,
    this.status = AssetStatus.active,
    required this.balanceMinor,
    this.currency,
    this.creditInfo,
    this.fixedDepositInfo,
    this.loanInfo,
  });

  final int id;
  final String name;
  final int type;
  final int subType;
  final int status;
  final BigInt balanceMinor;
  final String? currency;
  final String? creditInfo;
  final String? fixedDepositInfo;
  final String? loanInfo;
}

/// Pure projection of a `record` row for credit statement unpaid calculation.
final class DueReminderRecordInput {
  const DueReminderRecordInput({
    required this.id,
    required this.recordTime,
    required this.type,
    this.subType = RecordDirection.none,
    required this.moneyMinor,
    this.assetId = noRef,
    this.fromAssetId = noRef,
    this.toAssetId = noRef,
    this.excludeBudget = false,
    this.excludeExIn = false,
    this.installment,
    this.extraInfo,
    this.relInfo,
  });

  final String id;
  final int recordTime;
  final int type;
  final int subType;
  final BigInt moneyMinor;
  final int assetId;
  final int fromAssetId;
  final int toAssetId;
  final bool excludeBudget;
  final bool excludeExIn;
  final String? installment;
  final String? extraInfo;
  final String? relInfo;
}

/// Pure projection of a `record_period` row for periodic execution reminders.
final class DueReminderPeriodicInput {
  const DueReminderPeriodicInput({
    required this.id,
    required this.recordType,
    required this.moneyMinor,
    this.remark = '',
    this.assetId = noRef,
    this.assetId2 = noRef,
    this.state = PeriodState.active,
    this.time,
    required this.periodType,
    required this.periodTypeDate,
    required this.periodStartDate,
    required this.periodEndDate,
    this.frequency = 1,
    this.lastAddDate = noLastAddDate,
    this.periodAddTimes = 0,
    this.exi,
  });

  final int id;
  final int recordType;
  final BigInt moneyMinor;
  final String remark;
  final int assetId;
  final int assetId2;
  final int state;
  final String? time;
  final int periodType;
  final String periodTypeDate;
  final int periodStartDate;
  final int periodEndDate;
  final int frequency;
  final int lastAddDate;
  final int periodAddTimes;
  final String? exi;
}

/// Active item counts displayed as dynamic subtitles on `/reminders`.
final class DueReminderCounts {
  const DueReminderCounts({
    this.pendingCreditAccountCount = 0,
    this.runningFixedDepositCount = 0,
    this.datedActiveDebtCount = 0,
    this.activePeriodicRuleCount = 0,
  });

  static const DueReminderCounts zero = DueReminderCounts();

  final int pendingCreditAccountCount;
  final int runningFixedDepositCount;
  final int datedActiveDebtCount;
  final int activePeriodicRuleCount;
}

/// Computes live active counts across the four financial reminder categories.
DueReminderCounts computeDueReminderCounts({
  required Iterable<DueReminderAssetInput> assets,
  required Iterable<DueReminderRecordInput> records,
  required Iterable<DueReminderPeriodicInput> periodicRules,
  required DateTime now,
}) {
  final parsedRecords = _parseCreditRecords(records);
  final recordsByCard = _groupCreditRecordsByCard(parsedRecords.list);

  var pendingCreditCount = 0;
  var runningDepositCount = 0;
  var datedDebtCount = 0;

  for (final asset in assets) {
    if (asset.status != AssetStatus.active) continue;

    if (asset.type == AssetType.credit) {
      final unpaid = _findUnpaidIssuedCreditStatements(
        asset: asset,
        cardRecords: recordsByCard[asset.id] ?? const <_CreditRecordView>[],
        recordsById: parsedRecords.byId,
        today: now,
      );
      if (unpaid.isNotEmpty) {
        pendingCreditCount++;
      }
      continue;
    }

    if (asset.type == AssetType.debt) {
      final loanInfo = _safeParseLoanInfo(asset.loanInfo);
      if (loanInfo != null &&
          !loanInfo.manualSettled &&
          loanInfo.endDate > 0 &&
          _remainingDebtPrincipalMinor(asset, loanInfo) > BigInt.zero) {
        datedDebtCount++;
      }
      continue;
    }

    if (isFixedDepositEligibleAccount(type: asset.type, status: asset.status)) {
      final items = _safeDecodeFixedDeposits(asset.fixedDepositInfo);
      for (final item in items) {
        if (item.status == FixedDepositStatus.running &&
            (item.incomeRecordId == null ||
                item.incomeRecordId!.trim().isEmpty) &&
            item.dueDate > 0) {
          runningDepositCount++;
        }
      }
    }
  }

  var activePeriodicCount = 0;
  for (final rule in periodicRules) {
    if (rule.state != PeriodState.active) continue;
    final spec = _toPeriodScheduleSpec(rule);
    if (_safeShouldRuleEnd(spec)) continue;
    if (_safeComputeNextDueDate(spec) != null) {
      activePeriodicCount++;
    }
  }

  return DueReminderCounts(
    pendingCreditAccountCount: pendingCreditCount,
    runningFixedDepositCount: runningDepositCount,
    datedActiveDebtCount: datedDebtCount,
    activePeriodicRuleCount: activePeriodicCount,
  );
}

/// Computes deterministic one-shot financial due reminders (`id >= 1000000`)
/// within the next [dueReminderHorizonDays] (60 days) strictly after [now].
List<ScheduledReminder> computeDueScheduledReminders({
  required DueReminderSettings settings,
  required Iterable<DueReminderAssetInput> assets,
  required Iterable<DueReminderRecordInput> records,
  required Iterable<DueReminderPeriodicInput> periodicRules,
  required DateTime now,
  bool hideAssetMoney = false,
  Set<int> hiddenAmountAssetIds = const <int>{},
}) {
  if (!settings.hasAnyEnabled) return const <ScheduledReminder>[];

  final remindTime = settings.remindTime;
  final offsets = settings.advanceDayOffsets;
  final maxFireEpochMs = DateTime(
    now.year,
    now.month,
    now.day + dueReminderHorizonDays,
    23,
    59,
    59,
    999,
  ).millisecondsSinceEpoch;
  final nowMs = now.millisecondsSinceEpoch;

  bool isWithinWindow(DateTime fireAt) {
    final ms = fireAt.millisecondsSinceEpoch;
    return ms > nowMs && ms <= maxFireEpochMs;
  }

  bool isAssetMasked(int assetId) =>
      hideAssetMoney || (assetId > 0 && hiddenAmountAssetIds.contains(assetId));

  final assetList = assets.toList(growable: false);
  final assetById = <int, DueReminderAssetInput>{
    for (final a in assetList) a.id: a,
  };

  final parsedRecords = settings.creditRepayEnabled
      ? _parseCreditRecords(records)
      : (
          list: const <_CreditRecordView>[],
          byId: const <String, _CreditRecordView>{},
        );
  final recordsByCard = settings.creditRepayEnabled
      ? _groupCreditRecordsByCard(parsedRecords.list)
      : const <int, List<_CreditRecordView>>{};

  final candidates = <_RawDueCandidate>[];

  for (final asset in assetList) {
    if (asset.status != AssetStatus.active) continue;
    final cleanName = asset.name.trim().isEmpty ? '账户' : asset.name.trim();

    // 1. Credit account statement repayment due (`/assets/:id`).
    if (settings.creditRepayEnabled && asset.type == AssetType.credit) {
      final unpaidByDueDate = _findUnpaidIssuedCreditStatements(
        asset: asset,
        cardRecords: recordsByCard[asset.id] ?? const <_CreditRecordView>[],
        recordsById: parsedRecords.byId,
        today: now,
      );
      if (unpaidByDueDate.isNotEmpty) {
        final masked = isAssetMasked(asset.id);
        final route = '/assets/${asset.id}';
        for (final entry in unpaidByDueDate.entries) {
          final dueCal = entry.key;
          final remainingMinor = entry.value;
          final dueLabel = _formatMonthDay(dueCal);
          final amountLabel = masked
              ? ''
              : _formatMoneyMinor(remainingMinor, asset.currency);

          for (final offset in offsets) {
            final fireCal = dueCal.plusDays(-offset);
            final fireAt = DateTime(
              fireCal.year,
              fireCal.month,
              fireCal.day,
              remindTime.hour,
              remindTime.minute,
            );
            if (!isWithinWindow(fireAt)) continue;

            final title = offset == 0 ? '$cleanName 今日到期还款' : '$cleanName 还款提醒';
            final body = masked
                ? (offset == 0
                      ? '账单还款日为今天（$dueLabel），点击查看详情'
                      : '距离账单还款日（$dueLabel）还有 $offset 天，点击查看详情')
                : (offset == 0
                      ? '本期已出账单待还 $amountLabel（还款日 $dueLabel），点击查看详情'
                      : '距离还款日（$dueLabel）还有 $offset 天，待还 $amountLabel');

            candidates.add(
              _RawDueCandidate(
                seedKey: 'credit:${asset.id}:${dueCal.formatIso()}:$offset',
                fireCal: fireCal,
                hour: remindTime.hour,
                minute: remindTime.minute,
                fireAtEpochMs: fireAt.millisecondsSinceEpoch,
                title: title,
                body: body,
                route: route,
              ),
            );
          }
        }
      }
      continue;
    }

    // 2. Fixed deposit maturity (`/deposits?assetId=:id`).
    if (settings.fixedDepositEnabled &&
        isFixedDepositEligibleAccount(type: asset.type, status: asset.status)) {
      final deposits = _safeDecodeFixedDeposits(asset.fixedDepositInfo);
      if (deposits.isNotEmpty) {
        final masked = isAssetMasked(asset.id);
        final route = '/deposits?assetId=${asset.id}';
        for (var idx = 0; idx < deposits.length; idx++) {
          final item = deposits[idx];
          if (item.status != FixedDepositStatus.running) continue;
          if (item.incomeRecordId != null &&
              item.incomeRecordId!.trim().isNotEmpty) {
            continue;
          }
          if (item.dueDate <= 0) continue;

          final dueCal = CalendarDate.fromEpochMs(item.dueDate);
          final dueLabel = _formatMonthDay(dueCal);
          final depCurrency =
              normalizeCurrency(item.currency) ??
              normalizeCurrency(item.assetCurrency) ??
              normalizeCurrency(asset.currency) ??
              'CNY';
          final amountLabel = masked
              ? ''
              : _formatMoneyMinor(item.moneyMinor, depCurrency);

          for (final offset in offsets) {
            final fireCal = dueCal.plusDays(-offset);
            final fireAt = DateTime(
              fireCal.year,
              fireCal.month,
              fireCal.day,
              remindTime.hour,
              remindTime.minute,
            );
            if (!isWithinWindow(fireAt)) continue;

            final title = offset == 0
                ? '$cleanName 定期存款今日到期'
                : '$cleanName 定期存款到期提醒';
            final body = masked
                ? (offset == 0
                      ? '一笔定期存款今日（$dueLabel）到期，点击前往处理'
                      : '一笔定期存款将于 $dueLabel 到期（剩 $offset 天），点击查看')
                : (offset == 0
                      ? '本金 $amountLabel 今日（$dueLabel）到期，点击前往处理'
                      : '本金 $amountLabel 将于 $dueLabel 到期（剩 $offset 天），点击查看');

            candidates.add(
              _RawDueCandidate(
                seedKey:
                    'deposit:${asset.id}:$idx:${dueCal.formatIso()}:$offset',
                fireCal: fireCal,
                hour: remindTime.hour,
                minute: remindTime.minute,
                fireAtEpochMs: fireAt.millisecondsSinceEpoch,
                title: title,
                body: body,
                route: route,
              ),
            );
          }
        }
      }
      continue;
    }

    // 3. Debt maturity (`/debts/:id`).
    if (settings.debtDueEnabled && asset.type == AssetType.debt) {
      final loanInfo = _safeParseLoanInfo(asset.loanInfo);
      if (loanInfo != null && !loanInfo.manualSettled && loanInfo.endDate > 0) {
        final remainingMinor = _remainingDebtPrincipalMinor(asset, loanInfo);
        if (remainingMinor > BigInt.zero) {
          final masked = isAssetMasked(asset.id);
          final route = '/debts/${asset.id}';
          final dueCal = CalendarDate.fromEpochMs(loanInfo.endDate);
          final dueLabel = _formatMonthDay(dueCal);
          final isLend = asset.subType == AssetType.debtLend;
          final actionNoun = isLend ? '借出收款' : '借入还款';
          final principalNoun = isLend ? '待收本金' : '待还本金';
          final debtCurrency = _resolveDebtDisplayCurrency(asset, loanInfo);
          final amountLabel = masked
              ? ''
              : _formatMoneyMinor(remainingMinor, debtCurrency);

          for (final offset in offsets) {
            final fireCal = dueCal.plusDays(-offset);
            final fireAt = DateTime(
              fireCal.year,
              fireCal.month,
              fireCal.day,
              remindTime.hour,
              remindTime.minute,
            );
            if (!isWithinWindow(fireAt)) continue;

            final title = offset == 0
                ? '$cleanName $actionNoun今日到期'
                : '$cleanName $actionNoun到期提醒';
            final body = masked
                ? (offset == 0
                      ? '借贷约定日期为今天（$dueLabel），点击查看详情'
                      : '距离借贷约定到期日（$dueLabel）还有 $offset 天，点击查看详情')
                : (offset == 0
                      ? '$principalNoun $amountLabel 今日（$dueLabel）到期，点击查看详情'
                      : '$principalNoun $amountLabel 将于 $dueLabel 到期（剩 $offset 天），点击查看');

            candidates.add(
              _RawDueCandidate(
                seedKey: 'debt:${asset.id}:${dueCal.formatIso()}:$offset',
                fireCal: fireCal,
                hour: remindTime.hour,
                minute: remindTime.minute,
                fireAtEpochMs: fireAt.millisecondsSinceEpoch,
                title: title,
                body: body,
                route: route,
              ),
            );
          }
        }
      }
    }
  }

  // 4. Periodic execution (`/periodic`).
  if (settings.periodicEnabled) {
    for (final rule in periodicRules) {
      if (rule.state != PeriodState.active) continue;
      if (rule.recordType == RecordType.transfer) {
        if (rule.assetId == rule.assetId2) continue;
        final fromAsset = assetById[rule.assetId];
        final toAsset = assetById[rule.assetId2];
        if (fromAsset == null ||
            fromAsset.type == AssetType.debt ||
            fromAsset.status != AssetStatus.active) {
          continue;
        }
        if (toAsset == null ||
            toAsset.type == AssetType.debt ||
            toAsset.status != AssetStatus.active) {
          continue;
        }
      } else {
        if (rule.recordType != RecordType.expense &&
            rule.recordType != RecordType.income) {
          continue;
        }
        if (rule.assetId != noRef) {
          final boundAsset = assetById[rule.assetId];
          if (boundAsset == null ||
              boundAsset.type == AssetType.debt ||
              boundAsset.status != AssetStatus.active) {
            continue;
          }
        }
      }
      final nextFire = _resolveNextPeriodicFire(
        rule: rule,
        fallbackTime: remindTime,
        now: now,
        maxFireEpochMs: maxFireEpochMs,
      );
      if (nextFire == null) continue;

      final masked =
          hideAssetMoney ||
          isAssetMasked(rule.assetId) ||
          (rule.recordType == RecordType.transfer &&
              isAssetMasked(rule.assetId2));
      final typeLabel = RecordType.names[rule.recordType] ?? '记账';
      final cleanRemark = rule.remark.trim();
      final ruleLabel = cleanRemark.isEmpty ? '周期$typeLabel' : cleanRemark;
      final dueLabel = _formatMonthDay(nextFire.dueCal);
      final ruleCurrency = assetById[rule.assetId]?.currency;
      final amountLabel = masked
          ? ''
          : _formatMoneyMinor(rule.moneyMinor.abs(), ruleCurrency);

      final title = '周期记账提醒 · $ruleLabel';
      final body = masked
          ? '计划执行日 $dueLabel，打开应用将自动补记或点击查看'
          : '$typeLabel $amountLabel（计划日 $dueLabel），打开应用将自动补记或点击查看';

      candidates.add(
        _RawDueCandidate(
          seedKey: 'periodic:${rule.id}:${nextFire.dueCal.formatIso()}',
          fireCal: nextFire.dueCal,
          hour: nextFire.time.hour,
          minute: nextFire.time.minute,
          fireAtEpochMs: nextFire.fireAt.millisecondsSinceEpoch,
          title: title,
          body: body,
          route: '/periodic',
        ),
      );
    }
  }

  candidates.sort((a, b) {
    final cmp = a.fireAtEpochMs.compareTo(b.fireAtEpochMs);
    if (cmp != 0) return cmp;
    return a.seedKey.compareTo(b.seedKey);
  });

  final usedIds = <int>{};
  final result = <ScheduledReminder>[];
  for (final c in candidates) {
    var id = _deterministicDueReminderId(c.seedKey);
    while (!usedIds.add(id)) {
      id =
          dueReminderMinId + ((id - dueReminderMinId + 1) % _dueReminderIdSpan);
    }
    result.add(
      ScheduledReminder.once(
        id: id,
        year: c.fireCal.year,
        month: c.fireCal.month,
        day: c.fireCal.day,
        hour: c.hour,
        minute: c.minute,
        fireAtEpochMs: c.fireAtEpochMs,
        title: c.title,
        body: c.body,
        route: c.route,
      ),
    );
  }
  return result;
}

/// Resolves the OS pending notification quota for a Flutter [TargetPlatform.name]
/// (`'iOS'` / `'macOS'` -> `64`, `'ohos'` -> `30`, others -> `null` unlimited).
int? pendingQuotaForPlatformName(String platformName) =>
    switch (platformName.trim().toLowerCase()) {
      'ios' || 'macos' => applePendingNotificationQuota,
      'ohos' => ohosPendingReminderQuota,
      _ => null,
    };

/// Resolves whether a platform expands subset-weekday repeating reminders into
/// per-weekday OS requests (`true` on iOS / macOS `UNCalendarNotificationTrigger`,
/// `false` on HarmonyOS `ReminderRequestAlarm.daysOfWeek` & other platforms).
bool platformExpandsWeekdaysForQuota(String platformName) =>
    switch (platformName.trim().toLowerCase()) {
      'ios' || 'macos' => true,
      _ => false,
    };

/// Trims [reminders] to fit an OS pending notification quota (`64` on iOS/macOS,
/// `30` on HarmonyOS, `null` for unlimited platforms):
/// 1. Preserves `daily` repeating reminders first (sorted ascending by `HH:mm`, `weekdayMask`, `id`).
/// 2. When [expandWeekdaysForQuota] is `true` (Apple platforms), everyday (`7`-day)
///    reminders consume `1` slot and subset (`1..6`-day) reminders consume `K` slots;
///    if total daily slots exceed [maxPendingCount], multi-weekday reminders are split
///    into single-weekday reminders sorted by nearest fire time and capped at [maxPendingCount].
/// 3. Fills remaining slots with `once` due reminders sorted ascending by fire timestamp.
List<ScheduledReminder> trimRemindersForPlatformQuota(
  Iterable<ScheduledReminder> reminders, {
  required int? maxPendingCount,
  DateTime? now,
  bool expandWeekdaysForQuota = false,
}) {
  final referenceNow = now ?? DateTime.fromMillisecondsSinceEpoch(0);
  final daily = <ScheduledReminder>[];
  final once = <ScheduledReminder>[];

  for (final r in reminders) {
    if (r.isOnce) {
      once.add(r);
    } else {
      daily.add(r);
    }
  }

  daily.sort((a, b) {
    final am = a.hour * 60 + a.minute;
    final bm = b.hour * 60 + b.minute;
    final cmp = am.compareTo(bm);
    if (cmp != 0) return cmp;
    final maskCmp = a.weekdayMask.compareTo(b.weekdayMask);
    return maskCmp != 0 ? maskCmp : a.id.compareTo(b.id);
  });

  once.sort((a, b) {
    final af = a.effectiveFireAtEpochMs(referenceNow);
    final bf = b.effectiveFireAtEpochMs(referenceNow);
    final cmp = af.compareTo(bf);
    return cmp != 0 ? cmp : a.id.compareTo(b.id);
  });

  if (maxPendingCount == null) {
    return <ScheduledReminder>[...daily, ...once];
  }
  if (maxPendingCount <= 0) {
    return const <ScheduledReminder>[];
  }

  if (!expandWeekdaysForQuota) {
    if (daily.length >= maxPendingCount) {
      return daily.take(maxPendingCount).toList(growable: false);
    }
    final remainingSlots = maxPendingCount - daily.length;
    return <ScheduledReminder>[...daily, ...once.take(remainingSlots)];
  }

  var totalDailySlots = 0;
  for (final r in daily) {
    totalDailySlots += r.pendingSlotCost(expandWeekdaysForQuota: true);
  }

  if (totalDailySlots <= maxPendingCount) {
    final remainingSlots = maxPendingCount - totalDailySlots;
    return <ScheduledReminder>[...daily, ...once.take(remainingSlots)];
  }

  // Extreme overflow on Apple platforms: split subset-weekday reminders into
  // individual single-weekday units (everyday reminders already cost 1 slot),
  // sort by nearest fire time from referenceNow, and keep top maxPendingCount.
  final expanded = <ScheduledReminder>[];
  for (final r in daily) {
    final days = r.normalizedWeekdays;
    if (days.length == 7 || days.length == 1) {
      expanded.add(r);
    } else {
      for (final day in days) {
        expanded.add(
          ScheduledReminder(
            id: r.id,
            kind: r.kind,
            hour: r.hour,
            minute: r.minute,
            title: r.title,
            body: r.body,
            route: r.route,
            weekdays: <int>[day],
          ),
        );
      }
    }
  }

  expanded.sort((a, b) {
    final af = a.effectiveFireAtEpochMs(referenceNow);
    final bf = b.effectiveFireAtEpochMs(referenceNow);
    final cmp = af.compareTo(bf);
    if (cmp != 0) return cmp;
    final idCmp = a.id.compareTo(b.id);
    return idCmp != 0 ? idCmp : a.weekdayMask.compareTo(b.weekdayMask);
  });

  return expanded.take(maxPendingCount).toList(growable: false);
}

// ---------------------------------------------------------------------------
// Internal pure helpers (zero IO, zero double, converter-compatible)
// ---------------------------------------------------------------------------

final class _RawDueCandidate {
  const _RawDueCandidate({
    required this.seedKey,
    required this.fireCal,
    required this.hour,
    required this.minute,
    required this.fireAtEpochMs,
    required this.title,
    required this.body,
    required this.route,
  });

  final String seedKey;
  final CalendarDate fireCal;
  final int hour;
  final int minute;
  final int fireAtEpochMs;
  final String title;
  final String body;
  final String route;
}

int _deterministicDueReminderId(String seedKey) {
  // 32-bit FNV-1a over UTF-8 code units mapped into [1_000_000 .. 1_900_999_999].
  var hash = 0x811c9dc5;
  final bytes = utf8.encode(seedKey);
  for (final b in bytes) {
    hash ^= b;
    hash = (hash * 0x01000193) & 0x7fffffff;
  }
  return dueReminderMinId + (hash % _dueReminderIdSpan);
}

String _formatMonthDay(CalendarDate date) =>
    '${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

String _currencyPrefix(String? rawCode) {
  final code = normalizeCurrency(rawCode) ?? 'CNY';
  return switch (code) {
    'CNY' => '¥',
    'USD' => r'$',
    'HKD' => r'HK$',
    'EUR' => '€',
    'GBP' => '£',
    'JPY' => 'JP¥',
    'MOP' => r'MOP$',
    'TWD' => r'NT$',
    'CAD' => r'CA$',
    'AUD' => r'A$',
    'SGD' => r'S$',
    'KRW' => '₩',
    _ => '$code ',
  };
}

String _formatMoneyMinor(BigInt minor, String? currencyCode) {
  final absText = Money.minor(minor.abs()).decimal;
  final prefix = _currencyPrefix(currencyCode);
  return minor.isNegative ? '-$prefix$absText' : '$prefix$absText';
}

LoanInfo? _safeParseLoanInfo(String? raw) {
  try {
    return LoanInfo.parse(raw);
  } on Failure {
    return null;
  }
}

List<dynamic> _safeDecodeFixedDepositsDynamic(String? raw) {
  try {
    return decodeFixedDepositList(raw);
  } on Failure {
    return const [];
  }
}

List<
  ({
    BigInt moneyMinor,
    int dueDate,
    String currency,
    String assetCurrency,
    String? incomeRecordId,
    int status,
  })
>
_safeDecodeFixedDeposits(String? raw) {
  final items = _safeDecodeFixedDepositsDynamic(raw);
  if (items.isEmpty) return const [];
  return [
    for (final dynamic item in items)
      (
        moneyMinor: item.moneyMinor as BigInt,
        dueDate: item.dueDate as int,
        currency: item.currency as String,
        assetCurrency: item.assetCurrency as String,
        incomeRecordId: item.incomeRecordId as String?,
        status: item.status as int,
      ),
  ];
}

BigInt _remainingDebtPrincipalMinor(
  DueReminderAssetInput asset,
  LoanInfo loanInfo,
) {
  if (asset.balanceMinor > BigInt.zero) {
    return asset.balanceMinor;
  }
  var sum = BigInt.zero;
  for (final pos in loanInfo.currencyPositions) {
    if (pos.principalBalanceMinor > BigInt.zero) {
      sum += pos.principalBalanceMinor;
    }
  }
  return sum;
}

String _resolveDebtDisplayCurrency(
  DueReminderAssetInput asset,
  LoanInfo loanInfo,
) {
  final explicit = normalizeCurrency(asset.currency);
  if (explicit != null) return explicit;
  if (asset.balanceMinor <= BigInt.zero) {
    final posCurrencies = <String>{
      for (final p in loanInfo.currencyPositions)
        if (p.principalBalanceMinor > BigInt.zero) p.currencyCode,
    };
    if (posCurrencies.length == 1) return posCurrencies.first;
  }
  return 'CNY';
}

PeriodScheduleSpec _toPeriodScheduleSpec(DueReminderPeriodicInput rule) =>
    PeriodScheduleSpec(
      periodType: rule.periodType,
      periodTypeDateJson: rule.periodTypeDate,
      frequency: rule.frequency,
      periodStartDateMs: rule.periodStartDate,
      periodEndDate: rule.periodEndDate,
      lastAddDateMs: rule.lastAddDate,
      periodAddTimes: rule.periodAddTimes,
      state: rule.state,
    );

bool _safeShouldRuleEnd(PeriodScheduleSpec spec) {
  try {
    return shouldRuleEnd(spec);
  } on Failure {
    return true;
  }
}

CalendarDate? _safeComputeNextDueDate(PeriodScheduleSpec spec) {
  try {
    return computeNextDueDate(spec);
  } on Failure {
    return null;
  }
}

ReminderTime _resolvePeriodicRemindTime(
  DueReminderPeriodicInput rule,
  ReminderTime fallbackTime,
) {
  try {
    final extra = PeriodExtra.parse(rule.exi);
    if (!extra.recordTimeEnabled) {
      return fallbackTime;
    }
    final hm = parseHourMinute(extra.recordTime ?? rule.time);
    if (hm != null) {
      return ReminderTime(hm.$1, hm.$2);
    }
  } on Failure {
    // Fall back to unified reminder time on malformed exi JSON.
  }
  return fallbackTime;
}

({CalendarDate dueCal, ReminderTime time, DateTime fireAt})?
_resolveNextPeriodicFire({
  required DueReminderPeriodicInput rule,
  required ReminderTime fallbackTime,
  required DateTime now,
  required int maxFireEpochMs,
}) {
  var cursor = _toPeriodScheduleSpec(rule);
  final time = _resolvePeriodicRemindTime(rule, fallbackTime);
  final nowMs = now.millisecondsSinceEpoch;

  for (var step = 0; step < 64; step++) {
    if (_safeShouldRuleEnd(cursor)) return null;
    final nextCal = _safeComputeNextDueDate(cursor);
    if (nextCal == null) return null;

    final fireAt = DateTime(
      nextCal.year,
      nextCal.month,
      nextCal.day,
      time.hour,
      time.minute,
    );
    final fireMs = fireAt.millisecondsSinceEpoch;
    if (fireMs > maxFireEpochMs) {
      return null;
    }
    if (fireMs > nowMs) {
      return (dueCal: nextCal, time: time, fireAt: fireAt);
    }
    cursor = cursor.copyWith(
      lastAddDateMs: nextCal.startOfDayMs,
      periodAddTimes: cursor.periodAddTimes + 1,
    );
  }
  return null;
}

// ---- Credit statement period & unpaid allocation (aligned with credit_cycle.dart R1..R5) ----

final class _CreditRecordView {
  const _CreditRecordView({
    required this.id,
    required this.recordTime,
    required this.type,
    required this.subType,
    required this.moneyMinor,
    required this.assetId,
    required this.fromAssetId,
    required this.toAssetId,
    required this.excludeExIn,
    required this.installment,
    required this.currencySnapshot,
    required this.relations,
  });

  final String id;
  final int recordTime;
  final int type;
  final int subType;
  final BigInt moneyMinor;
  final int assetId;
  final int fromAssetId;
  final int toAssetId;
  final bool excludeExIn;
  final String? installment;
  final CurrencySnapshot? currencySnapshot;
  final RecordRelations? relations;

  BigInt amountForCard(int cardId) {
    if (type == RecordType.transfer && fromAssetId == cardId) {
      return currencySnapshot?.sourceGross ?? moneyMinor;
    }
    return currencySnapshot?.assetNet ?? moneyMinor;
  }
}

({List<_CreditRecordView> list, Map<String, _CreditRecordView> byId})
_parseCreditRecords(Iterable<DueReminderRecordInput> rawRecords) {
  final list = <_CreditRecordView>[];
  final byId = <String, _CreditRecordView>{};
  for (final r in rawRecords) {
    CurrencySnapshot? snapshot;
    if (r.extraInfo != null && r.extraInfo!.isNotEmpty) {
      try {
        snapshot = RecordExtra.parse(r.extraInfo).currency;
      } on Failure {
        snapshot = null;
      }
    }
    RecordRelations? relations;
    if (r.relInfo != null && r.relInfo!.isNotEmpty) {
      try {
        relations = RecordRelations.parse(r.relInfo);
      } on Failure {
        relations = null;
      }
    }
    final view = _CreditRecordView(
      id: r.id,
      recordTime: r.recordTime,
      type: r.type,
      subType: r.subType,
      moneyMinor: r.moneyMinor,
      assetId: r.assetId,
      fromAssetId: r.fromAssetId,
      toAssetId: r.toAssetId,
      excludeExIn: r.excludeExIn,
      installment: r.installment,
      currencySnapshot: snapshot,
      relations: relations,
    );
    list.add(view);
    byId[r.id] = view;
  }
  return (list: list, byId: byId);
}

Map<int, List<_CreditRecordView>> _groupCreditRecordsByCard(
  List<_CreditRecordView> allRecords,
) {
  final map = <int, List<_CreditRecordView>>{};
  void addFor(int cardId, _CreditRecordView rec) {
    if (cardId <= 0) return;
    (map[cardId] ??= <_CreditRecordView>[]).add(rec);
  }

  for (final r in allRecords) {
    addFor(r.assetId, r);
    if (r.fromAssetId != r.assetId) {
      addFor(r.fromAssetId, r);
    }
    if (r.toAssetId != r.assetId && r.toAssetId != r.fromAssetId) {
      addFor(r.toAssetId, r);
    }
  }
  return map;
}

int _daysInMonth(int year, int month) => DateTime(year, month + 1, 0).day;

int _clampMonthDay(int day, int year, int month) {
  final last = _daysInMonth(year, month);
  if (day == endOfMonthDay) return last;
  if (day > last) return last;
  if (day < 1) return 1;
  return day;
}

DateTime? _computeCreditDueStartDate({
  required DateTime statementDate,
  required int repaymentDay,
  required bool repaymentAfterBillDay,
}) {
  if (repaymentDay == unsetDay) return null;

  if (repaymentAfterBillDay) {
    final offset = repaymentDay > 0 ? repaymentDay : 0;
    return DateTime(
      statementDate.year,
      statementDate.month,
      statementDate.day + offset,
    );
  }

  final lastDayOfStmtMonth = _daysInMonth(
    statementDate.year,
    statementDate.month,
  );
  final isEndOfMonthStmt = statementDate.day >= lastDayOfStmtMonth;

  if (repaymentDay == endOfMonthDay) {
    if (isEndOfMonthStmt) {
      final nextYear = statementDate.month == 12
          ? statementDate.year + 1
          : statementDate.year;
      final nextMonth = statementDate.month == 12 ? 1 : statementDate.month + 1;
      return DateTime(nextYear, nextMonth, _daysInMonth(nextYear, nextMonth));
    }
    return DateTime(
      statementDate.year,
      statementDate.month,
      lastDayOfStmtMonth,
    );
  }

  if (repaymentDay <= statementDate.day) {
    final nextYear = statementDate.month == 12
        ? statementDate.year + 1
        : statementDate.year;
    final nextMonth = statementDate.month == 12 ? 1 : statementDate.month + 1;
    return DateTime(
      nextYear,
      nextMonth,
      _clampMonthDay(repaymentDay, nextYear, nextMonth),
    );
  }

  final clamped = _clampMonthDay(
    repaymentDay,
    statementDate.year,
    statementDate.month,
  );
  if (clamped <= statementDate.day) {
    final nextYear = statementDate.month == 12
        ? statementDate.year + 1
        : statementDate.year;
    final nextMonth = statementDate.month == 12 ? 1 : statementDate.month + 1;
    return DateTime(
      nextYear,
      nextMonth,
      _clampMonthDay(repaymentDay, nextYear, nextMonth),
    );
  }
  return DateTime(statementDate.year, statementDate.month, clamped);
}

final class _CreditCycleWindow {
  const _CreditCycleWindow({
    required this.startMs,
    required this.endMs,
    required this.statementDate,
    required this.dueDate,
  });

  final int startMs;
  final int endMs;
  final DateTime statementDate;
  final DateTime? dueDate;

  bool isIssued(DateTime today) {
    final t0 = DateTime(today.year, today.month, today.day);
    final s0 = DateTime(
      statementDate.year,
      statementDate.month,
      statementDate.day,
    );
    return !t0.isBefore(s0);
  }
}

_CreditCycleWindow _buildCreditCycleWindow({
  required int year,
  required int month,
  required CreditInfo info,
}) {
  final billDay = info.billDay;
  final billDayCounted = info.billDayCounted;
  final isWholeNaturalMonth =
      (billDay == 1 && !billDayCounted) ||
      (billDay == endOfMonthDay && billDayCounted);

  final DateTime start;
  final DateTime end;
  final DateTime statementDate;

  if (isWholeNaturalMonth) {
    start = DateTime(year, month, 1, 0, 0, 0, 0);
    final lastDay = _daysInMonth(year, month);
    end = DateTime(year, month, lastDay, 23, 59, 59, 999);
    statementDate = billDayCounted
        ? DateTime(year, month, lastDay)
        : (month == 12
              ? DateTime(year + 1, 1, 1)
              : DateTime(year, month + 1, 1));
  } else {
    final prevYear = month == 1 ? year - 1 : year;
    final prevMonth = month == 1 ? 12 : month - 1;
    final prevAnchor = _clampMonthDay(billDay, prevYear, prevMonth);
    final currAnchor = _clampMonthDay(billDay, year, month);
    if (billDayCounted) {
      start = DateTime(prevYear, prevMonth, prevAnchor + 1, 0, 0, 0, 0);
      end = DateTime(year, month, currAnchor, 23, 59, 59, 999);
      statementDate = DateTime(year, month, currAnchor);
    } else {
      start = DateTime(prevYear, prevMonth, prevAnchor, 0, 0, 0, 0);
      end = DateTime(year, month, currAnchor - 1, 23, 59, 59, 999);
      statementDate = DateTime(year, month, currAnchor);
    }
  }

  final dueDate = _computeCreditDueStartDate(
    statementDate: statementDate,
    repaymentDay: info.repaymentDay,
    repaymentAfterBillDay: info.repaymentAfterBillDay,
  );

  return _CreditCycleWindow(
    startMs: start.millisecondsSinceEpoch,
    endMs: end.millisecondsSinceEpoch,
    statementDate: statementDate,
    dueDate: dueDate,
  );
}

BigInt _sumCreditLinks(
  List<LinkedBill>? children,
  Map<String, _CreditRecordView> recordsById,
  int cardId,
) {
  if (children == null || children.isEmpty) return BigInt.zero;
  var sum = BigInt.zero;
  for (final link in children) {
    final child = recordsById[link.billId];
    if (child != null &&
        (child.assetId == cardId ||
            child.fromAssetId == cardId ||
            child.toAssetId == cardId)) {
      sum += child.amountForCard(cardId).abs();
    } else {
      sum += link.amount.abs();
    }
  }
  return sum;
}

BigInt _calculateCreditStatementMinor({
  required _CreditCycleWindow window,
  required List<_CreditRecordView> cardRecords,
  required Map<String, _CreditRecordView> recordsById,
  required int cardId,
}) {
  var bMain = BigInt.zero;
  var cExtra = BigInt.zero;
  var dOffset = BigInt.zero;
  var eParentRf = BigInt.zero;
  var fChildRf = BigInt.zero;
  var gParentRb = BigInt.zero;
  var hChildRb = BigInt.zero;

  for (final r in cardRecords) {
    if (r.recordTime < window.startMs || r.recordTime > window.endMs) continue;
    if (r.type == RecordType.transfer && r.toAssetId == cardId) continue;
    if (r.type == RecordType.advanceIncome ||
        r.type == RecordType.advanceExpense) {
      continue;
    }

    final amt = r.amountForCard(cardId);
    final isNativeInstallment =
        r.installment != null && r.installment!.trim().isNotEmpty;

    if (r.type == RecordType.reimburseReceipt) {
      hChildRb += amt.abs();
      continue;
    }

    final hasRefundOrigin =
        r.relations?.refunds?.originId != null &&
        r.relations!.refunds!.originId!.trim().isNotEmpty;
    if (hasRefundOrigin) {
      if (r.type == RecordType.income) {
        fChildRf -= amt.abs();
      } else {
        fChildRf += amt.abs();
      }
      continue;
    }
    if (r.type == RecordType.expense &&
        amt.isNegative &&
        !isNativeInstallment) {
      fChildRf += amt.abs();
      continue;
    }
    if (r.type == RecordType.billInstallment) {
      continue;
    }
    if (r.type == RecordType.balanceAdjust) {
      if (amt >= BigInt.zero) {
        dOffset += amt.abs();
      } else {
        cExtra += amt.abs();
      }
      continue;
    }
    if (r.type == RecordType.fee) {
      if (amt.isNegative) {
        cExtra -= amt.abs();
      } else {
        bMain += amt;
      }
      continue;
    }

    if (r.excludeExIn &&
        (r.type == RecordType.expense || r.type == RecordType.income)) {
      if (amt.isNegative) {
        if (r.type == RecordType.expense) {
          cExtra -= amt.abs();
        } else {
          dOffset -= amt.abs();
        }
      } else {
        final linkedRf = _sumCreditLinks(
          r.relations?.refunds?.children,
          recordsById,
          cardId,
        );
        final net = amt - linkedRf;
        if (r.type == RecordType.expense) {
          if (net > BigInt.zero) {
            cExtra += net;
          } else if (net < BigInt.zero) {
            dOffset += -net;
          }
          if (linkedRf > BigInt.zero) {
            eParentRf += linkedRf;
          }
        } else {
          if (net > BigInt.zero) {
            dOffset += net;
          } else if (net < BigInt.zero) {
            cExtra += -net;
          }
          if (linkedRf > BigInt.zero) {
            eParentRf -= linkedRf;
          }
        }
      }
      continue;
    }

    if (r.type == RecordType.expense || r.type == RecordType.income) {
      if (amt.isNegative) {
        if (r.type == RecordType.expense) {
          bMain -= amt.abs();
        } else {
          dOffset -= amt.abs();
        }
      } else {
        final linkedRf = _sumCreditLinks(
          r.relations?.refunds?.children,
          recordsById,
          cardId,
        );
        final net = amt - linkedRf;
        if (r.type == RecordType.expense) {
          if (net >= BigInt.zero) {
            bMain += net;
          } else {
            dOffset += -net;
          }
          if (linkedRf > BigInt.zero) {
            eParentRf += linkedRf;
          }
        } else {
          if (net >= BigInt.zero) {
            dOffset += net;
          } else {
            bMain += -net;
          }
          if (linkedRf > BigInt.zero) {
            eParentRf -= linkedRf;
          }
        }
      }
    } else if (r.type == RecordType.reimbursable) {
      final linkedRf = _sumCreditLinks(
        r.relations?.refunds?.children,
        recordsById,
        cardId,
      );
      final linkedRb = _sumCreditLinks(
        r.relations?.reimbursements?.children,
        recordsById,
        cardId,
      );
      if (linkedRb == BigInt.zero && linkedRf == BigInt.zero) {
        cExtra += amt.abs();
      } else {
        final net = amt - linkedRf - linkedRb;
        if (net > BigInt.zero) {
          bMain += net;
        } else if (net < BigInt.zero) {
          dOffset += -net;
        }
        if (linkedRf > BigInt.zero) {
          eParentRf += linkedRf;
        }
        if (linkedRb > BigInt.zero) {
          gParentRb += linkedRb;
        }
      }
    } else if (r.type == RecordType.installmentPrincipal) {
      bMain += amt;
    } else if ((r.type == RecordType.transfer ||
            r.type == RecordType.lendOut ||
            r.type == RecordType.repay ||
            (r.type == RecordType.debtInterest &&
                r.subType == RecordDirection.expense)) &&
        r.fromAssetId == cardId) {
      cExtra += amt.abs();
    } else if ((r.type == RecordType.borrowIn ||
            r.type == RecordType.collect ||
            (r.type == RecordType.debtInterest &&
                r.subType == RecordDirection.income)) &&
        r.toAssetId == cardId) {
      dOffset += amt.abs();
    } else if ((r.type == RecordType.borrowIn ||
            r.type == RecordType.collect) &&
        r.fromAssetId == cardId) {
      cExtra += amt.abs();
    } else {
      if (r.subType == RecordDirection.expense) {
        bMain += amt.abs();
      } else if (r.subType == RecordDirection.income) {
        dOffset += amt.abs();
      }
    }
  }

  final formula =
      bMain + cExtra - dOffset + eParentRf - fChildRf + gParentRb - hChildRb;
  return formula > BigInt.zero ? formula : BigInt.zero;
}

/// Returns `dueDate -> unpaidRemainingMinor` across all issued unpaid statement
/// cycles for [asset] using newest-first debt pool allocation (`credit_cycle.dart` R4).
///
/// Notice what happens when a card has initial negative `balanceMinor` without
/// historical bill rows (e.g. an imported/initialized card debt): if all
/// constructed statement amounts sum to less than `pool` or `0`, only actual
/// issued statements with `statementAmount > 0` receive remaining debt, matching
/// `calculateCreditStatements` 1:1.
Map<CalendarDate, BigInt> _findUnpaidIssuedCreditStatements({
  required DueReminderAssetInput asset,
  required List<_CreditRecordView> cardRecords,
  required Map<String, _CreditRecordView> recordsById,
  required DateTime today,
}) {
  if (!asset.balanceMinor.isNegative) return const <CalendarDate, BigInt>{};

  final CreditInfo info;
  try {
    info = CreditInfo.parse(asset.creditInfo);
  } on Failure {
    return const <CalendarDate, BigInt>{};
  }
  if (!info.configured || !info.hasRepaymentSchedule) {
    return const <CalendarDate, BigInt>{};
  }

  var minYear = today.year - 1;
  for (final r in cardRecords) {
    final y = DateTime.fromMillisecondsSinceEpoch(r.recordTime).year;
    if (y < minYear) minYear = y;
  }
  final maxYear = today.year + 1;

  final windows = <({_CreditCycleWindow window, BigInt stmtMinor})>[];
  for (var y = minYear; y <= maxYear; y++) {
    for (var m = 1; m <= 12; m++) {
      final w = _buildCreditCycleWindow(year: y, month: m, info: info);
      final stmt = _calculateCreditStatementMinor(
        window: w,
        cardRecords: cardRecords,
        recordsById: recordsById,
        cardId: asset.id,
      );
      windows.add((window: w, stmtMinor: stmt));
    }
  }

  windows.sort(
    (a, b) => b.window.statementDate.compareTo(a.window.statementDate),
  );

  var pool = -asset.balanceMinor;
  final unpaidByDue = <CalendarDate, BigInt>{};

  for (final entry in windows) {
    if (pool <= BigInt.zero) break;
    final stmt = entry.stmtMinor;
    if (stmt <= BigInt.zero) continue;
    final remaining = pool < stmt ? pool : stmt;
    pool -= remaining;
    if (remaining > BigInt.zero &&
        entry.window.dueDate != null &&
        entry.window.isIssued(today)) {
      final d = entry.window.dueDate!;
      final cal = CalendarDate(d.year, d.month, d.day);
      unpaidByDue[cal] = (unpaidByDue[cal] ?? BigInt.zero) + remaining;
    }
  }

  return unpaidByDue;
}
