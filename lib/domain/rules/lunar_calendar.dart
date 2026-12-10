/// Pure Dart offline Chinese lunar calendar, 24 solar terms, and festival/holiday
/// engine covering Gregorian dates from `1900-01-31` through `2100-12-31`
/// (`docs/modules/calendar.md`).
///
/// Zero Flutter / Drift / `dart:io` dependencies.
library;

/// Earliest supported Gregorian date (`1900-01-31`, 农历 1900 年正月初一).
final DateTime kLunarMinDateUtc = DateTime.utc(1900, 1, 31);

/// Latest supported Gregorian date (`2100-12-31`).
final DateTime kLunarMaxDateUtc = DateTime.utc(2100, 12, 31);

/// Purple Mountain Observatory 201-year lunar bit-table (`1900..2100`).
///
/// Each entry encodes one lunar year:
/// - Bits `0..3` (`info & 0x0f`): leap month number (`0` = none, `1..12`).
/// - Bits `4..15` (`0x8000` for month 1 down to `0x0010` for month 12):
///   `1` = 30-day month (大月), `0` = 29-day month (小月).
/// - Bit `16` (`0x10000`): leap month length (`1` = 30 days, `0` = 29 days).
const List<int> _lunarYearInfo = <int>[
  0x04bd8,
  0x04ae0,
  0x0a570,
  0x054d5,
  0x0d260,
  0x0d950,
  0x16554,
  0x056a0,
  0x09ad0,
  0x055d2, // 1900-1909
  0x04ae0,
  0x0a5b6,
  0x0a4d0,
  0x0d250,
  0x1d255,
  0x0b540,
  0x0d6a0,
  0x0ada2,
  0x095b0,
  0x14977, // 1910-1919
  0x04970,
  0x0a4b0,
  0x0b4b5,
  0x06a50,
  0x06d40,
  0x1ab54,
  0x02b60,
  0x09570,
  0x052f2,
  0x04970, // 1920-1929
  0x06566,
  0x0d4a0,
  0x0ea50,
  0x16a95,
  0x05ad0,
  0x02b60,
  0x186e3,
  0x092e0,
  0x1c8d7,
  0x0c950, // 1930-1939
  0x0d4a0,
  0x1d8a6,
  0x0b550,
  0x056a0,
  0x1a5b4,
  0x025d0,
  0x092d0,
  0x0d2b2,
  0x0a950,
  0x0b557, // 1940-1949
  0x06ca0,
  0x0b550,
  0x15355,
  0x04da0,
  0x0a5b0,
  0x14573,
  0x052b0,
  0x0a9a8,
  0x0e950,
  0x06aa0, // 1950-1959
  0x0aea6,
  0x0ab50,
  0x04b60,
  0x0aae4,
  0x0a570,
  0x05260,
  0x0f263,
  0x0d950,
  0x05b57,
  0x056a0, // 1960-1969
  0x096d0,
  0x04dd5,
  0x04ad0,
  0x0a4d0,
  0x0d4d4,
  0x0d250,
  0x0d558,
  0x0b540,
  0x0b6a0,
  0x195a6, // 1970-1979
  0x095b0,
  0x049b0,
  0x0a974,
  0x0a4b0,
  0x0b27a,
  0x06a50,
  0x06d40,
  0x0af46,
  0x0ab60,
  0x09570, // 1980-1989
  0x04af5,
  0x04970,
  0x064b0,
  0x074a3,
  0x0ea50,
  0x06b58,
  0x05ac0,
  0x0ab60,
  0x096d5,
  0x092e0, // 1990-1999
  0x0c960,
  0x0d954,
  0x0d4a0,
  0x0da50,
  0x07552,
  0x056a0,
  0x0abb7,
  0x025d0,
  0x092d0,
  0x0cab5, // 2000-2009
  0x0a950,
  0x0b4a0,
  0x0baa4,
  0x0ad50,
  0x055d9,
  0x04ba0,
  0x0a5b0,
  0x15176,
  0x052b0,
  0x0a930, // 2010-2019
  0x07954,
  0x06aa0,
  0x0ad50,
  0x05b52,
  0x04b60,
  0x0a6e6,
  0x0a4e0,
  0x0d260,
  0x0ea65,
  0x0d530, // 2020-2029
  0x05aa0,
  0x076a3,
  0x096d0,
  0x04afb,
  0x04ad0,
  0x0a4d0,
  0x1d0b6,
  0x0d250,
  0x0d520,
  0x0dd45, // 2030-2039
  0x0b5a0,
  0x056d0,
  0x055b2,
  0x049b0,
  0x0a577,
  0x0a4b0,
  0x0aa50,
  0x1b255,
  0x06d20,
  0x0ada0, // 2040-2049
  0x14b63,
  0x09370,
  0x049f8,
  0x04970,
  0x064b0,
  0x168a6,
  0x0ea50,
  0x06aa0,
  0x1a6c4,
  0x0aae0, // 2050-2059
  0x092e0,
  0x0d2e3,
  0x0c960,
  0x0d557,
  0x0d4a0,
  0x0da50,
  0x05d55,
  0x056a0,
  0x0a6d0,
  0x055d4, // 2060-2069
  0x052d0,
  0x0a9b8,
  0x0a950,
  0x0b4a0,
  0x0b6a6,
  0x0ad50,
  0x055a0,
  0x0aba4,
  0x0a5b0,
  0x052b0, // 2070-2079
  0x0b273,
  0x06930,
  0x07337,
  0x06aa0,
  0x0ad50,
  0x14b55,
  0x04b60,
  0x0a570,
  0x054e4,
  0x0d160, // 2080-2089
  0x0e968,
  0x0d520,
  0x0daa0,
  0x16aa6,
  0x056d0,
  0x04ae0,
  0x0a9d4,
  0x0a2d0,
  0x0d150,
  0x0f252, // 2090-2099
  0x0d520, // 2100
];

const List<String> _lunarMonthNames = <String>[
  '正月',
  '二月',
  '三月',
  '四月',
  '五月',
  '六月',
  '七月',
  '八月',
  '九月',
  '十月',
  '冬月',
  '腊月',
];

const List<String> _lunarDayDigits = <String>[
  '一',
  '二',
  '三',
  '四',
  '五',
  '六',
  '七',
  '八',
  '九',
  '十',
];

/// The 24 solar terms ordered from `小寒` (January) through `冬至` (December).
const List<String> solarTermNames = <String>[
  '小寒',
  '大寒',
  '立春',
  '雨水',
  '惊蛰',
  '春分',
  '清明',
  '谷雨',
  '立夏',
  '小满',
  '芒种',
  '夏至',
  '小暑',
  '大暑',
  '立秋',
  '处暑',
  '白露',
  '秋分',
  '寒露',
  '霜降',
  '立冬',
  '小雪',
  '大雪',
  '冬至',
];

/// Century astronomical `C` constants for the 20th century (`1900..1999`),
/// stored as exact 4-decimal fixed-point integers scaled by `10000`.
const List<int> _solarTermC20Scaled = <int>[
  61100,
  208400,
  46295,
  194599,
  63826,
  214155,
  55900,
  208880,
  63180,
  218600,
  65000,
  222000,
  79280,
  236500,
  83500,
  239500,
  84400,
  238220,
  90980,
  242180,
  82180,
  230800,
  79000,
  226000,
];

/// Century astronomical `C` constants for the 21st century (`2000..2100`),
/// stored as exact 4-decimal fixed-point integers scaled by `10000`.
const List<int> _solarTermC21Scaled = <int>[
  54055,
  201200,
  38700,
  187300,
  56300,
  206460,
  48100,
  201000,
  55200,
  210400,
  56780,
  213700,
  71080,
  228300,
  75000,
  231300,
  76460,
  230420,
  83180,
  234380,
  74380,
  223600,
  71800,
  219400,
];

/// Authoritative 1-day delta corrections (`year * 100 + termIndex -> delta`)
/// aligning the century `C` formula with Purple Mountain Observatory almanac
/// dates (CST / UTC+8) across `1900..2100`.
const Map<int, int> _solarTermDayDeltas = <int, int>{
  190210: 1, // 1902 芒种
  191108: 1, // 1911 立夏
  191823: -1, // 1918 冬至
  192213: 1, // 1922 大暑
  192512: 1, // 1925 小暑
  192716: 1, // 1927 白露
  192811: 1, // 1928 夏至
  194217: 1, // 1942 秋分
  195422: 1, // 1954 大雪
  197821: 1, // 1978 小雪
  198200: 1, // 1982 小寒
  200214: 1, // 2002 立秋
  200809: 1, // 2008 小满
  201612: 1, // 2016 小暑
  201900: -1, // 2019 小寒
  202123: -1, // 2021 冬至
  202603: -1, // 2026 雨水
  208405: 1, // 2084 春分
  208919: 1, // 2089 霜降
  208920: 1, // 2089 立冬
};

const Set<String> _majorLunarFestivals = <String>{'春节', '除夕', '端午', '中秋', '元宵'};

const Set<String> _majorSolarHolidays = <String>{'国庆', '劳动节', '元旦'};

/// Immutable offline lunar, solar term, and holiday description for a Gregorian day.
final class LunarDayInfo {
  const LunarDayInfo({
    required this.lunarYear,
    required this.lunarMonth,
    required this.lunarDay,
    required this.isLeapMonth,
    required this.lunarMonthName,
    required this.lunarDayName,
    this.lunarFestival,
    this.solarHoliday,
    this.solarTerm,
    required this.cellLabel,
    required this.isHighlight,
    required this.headerDetailLabel,
  });

  /// Lunar calendar year (`1900..2100`).
  final int lunarYear;

  /// Lunar month (`1..12`).
  final int lunarMonth;

  /// Lunar day (`1..30`).
  final int lunarDay;

  /// Whether this day falls inside a leap lunar month (闰月).
  final bool isLeapMonth;

  /// Concise Chinese lunar month name (e.g. `'正月'`, `'冬月'`, `'闰六月'`).
  final String lunarMonthName;

  /// Concise Chinese lunar day name (e.g. `'初一'`, `'十五'`, `'廿九'`, `'三十'`).
  final String lunarDayName;

  /// Traditional lunar festival name on this date (non-leap months only), if any.
  final String? lunarFestival;

  /// Common Gregorian holiday name on this date, if any.
  final String? solarHoliday;

  /// 24 solar term name on this date, if any.
  final String? solarTerm;

  /// Priority-resolved 2–3 character subtitle displayed inside a calendar cell.
  final String cellLabel;

  /// `true` when [cellLabel] highlights a festival, holiday, or 24 solar term.
  final bool isHighlight;

  /// Full concise label for the selected-day header (e.g. `'冬月初二'`,
  /// `'闰六月初一'`, `'五月初五 端午'`, `'八月十五 中秋 · 国庆'`).
  final String headerDetailLabel;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LunarDayInfo &&
          lunarYear == other.lunarYear &&
          lunarMonth == other.lunarMonth &&
          lunarDay == other.lunarDay &&
          isLeapMonth == other.isLeapMonth &&
          lunarMonthName == other.lunarMonthName &&
          lunarDayName == other.lunarDayName &&
          lunarFestival == other.lunarFestival &&
          solarHoliday == other.solarHoliday &&
          solarTerm == other.solarTerm &&
          cellLabel == other.cellLabel &&
          isHighlight == other.isHighlight &&
          headerDetailLabel == other.headerDetailLabel;

  @override
  int get hashCode => Object.hash(
    lunarYear,
    lunarMonth,
    lunarDay,
    isLeapMonth,
    lunarMonthName,
    lunarDayName,
    lunarFestival,
    solarHoliday,
    solarTerm,
    cellLabel,
    isHighlight,
    headerDetailLabel,
  );

  @override
  String toString() =>
      'LunarDayInfo($lunarYear-$lunarMonth-$lunarDay'
      '${isLeapMonth ? 'L' : ''}, cell=$cellLabel, header=$headerDetailLabel)';
}

int _lunarLeapMonth(int info) => info & 0x0f;

int _lunarLeapMonthDays(int info) {
  if (_lunarLeapMonth(info) == 0) return 0;
  return (info & 0x10000) != 0 ? 30 : 29;
}

int _lunarRegularMonthDays(int info, int month) =>
    (info & (0x10000 >> month)) != 0 ? 30 : 29;

int _lunarYearDays(int info) {
  var sum = 348;
  for (var mask = 0x8000; mask > 0x0008; mask >>= 1) {
    if ((info & mask) != 0) sum += 1;
  }
  return sum + _lunarLeapMonthDays(info);
}

String _formatLunarDayName(int day) {
  if (day == 10) return '初十';
  if (day == 20) return '二十';
  if (day == 30) return '三十';
  if (day >= 1 && day < 10) return '初${_lunarDayDigits[day - 1]}';
  if (day > 10 && day < 20) return '十${_lunarDayDigits[day - 11]}';
  if (day > 20 && day < 30) return '廿${_lunarDayDigits[day - 21]}';
  return '$day';
}

({int year, int month, int day, bool isLeapMonth})? _utcToRawLunar(
  DateTime utcDate,
) {
  var offset = utcDate.difference(kLunarMinDateUtc).inDays;
  if (offset < 0) return null;

  var lunarYear = 1900;
  while (lunarYear <= 2100) {
    final yearDays = _lunarYearDays(_lunarYearInfo[lunarYear - 1900]);
    if (offset < yearDays) break;
    offset -= yearDays;
    lunarYear += 1;
  }
  if (lunarYear > 2100) return null;

  final info = _lunarYearInfo[lunarYear - 1900];
  final leapMonth = _lunarLeapMonth(info);

  for (var month = 1; month <= 12; month++) {
    final regularDays = _lunarRegularMonthDays(info, month);
    if (offset < regularDays) {
      return (
        year: lunarYear,
        month: month,
        day: offset + 1,
        isLeapMonth: false,
      );
    }
    offset -= regularDays;
    if (month == leapMonth) {
      final leapDays = _lunarLeapMonthDays(info);
      if (offset < leapDays) {
        return (
          year: lunarYear,
          month: month,
          day: offset + 1,
          isLeapMonth: true,
        );
      }
      offset -= leapDays;
    }
  }
  return null;
}

int _solarTermDayOfMonth(int year, int termIndex) {
  final int y;
  final int cScaled;
  final int leapCount;
  if (year < 2000) {
    y = year - 1900;
    cScaled = _solarTermC20Scaled[termIndex];
    leapCount = y == 0 ? 0 : (termIndex < 4 ? (y - 1) ~/ 4 : y ~/ 4);
  } else if (year < 2100) {
    y = year - 2000;
    cScaled = _solarTermC21Scaled[termIndex];
    if (y == 0) {
      leapCount = termIndex < 4 ? -1 : 0;
    } else {
      leapCount = termIndex < 4 ? (y - 1) ~/ 4 : y ~/ 4;
    }
  } else {
    // Year 2100 is not a Gregorian leap year.
    y = 100;
    cScaled = _solarTermC21Scaled[termIndex];
    leapCount = 24;
  }
  final baseDay = (y * 2422 + cScaled) ~/ 10000 - leapCount;
  final delta = _solarTermDayDeltas[year * 100 + termIndex] ?? 0;
  return baseDay + delta;
}

/// Returns the Chinese 24 solar term name for `(year, month, day)`, or `null`
/// if none falls on that date or if the date is outside `1900..2100`.
String? solarTermForDate(int year, int month, int day) {
  if (year < 1900 || year > 2100 || month < 1 || month > 12 || day < 1) {
    return null;
  }
  final firstIndex = (month - 1) * 2;
  if (day == _solarTermDayOfMonth(year, firstIndex)) {
    return solarTermNames[firstIndex];
  }
  final secondIndex = firstIndex + 1;
  if (day == _solarTermDayOfMonth(year, secondIndex)) {
    return solarTermNames[secondIndex];
  }
  return null;
}

String? _solarHolidayForDate(int month, int day) => switch ((month, day)) {
  (1, 1) => '元旦',
  (3, 8) => '妇女节',
  (5, 1) => '劳动节',
  (5, 4) => '青年节',
  (6, 1) => '儿童节',
  (8, 1) => '建军节',
  (9, 10) => '教师节',
  (10, 1) => '国庆',
  _ => null,
};

String? _lunarFestivalForDate({
  required int lunarMonth,
  required int lunarDay,
  required bool isLeapMonth,
  required bool isNewYearsEve,
}) {
  if (isNewYearsEve) return '除夕';
  if (isLeapMonth) return null;
  return switch ((lunarMonth, lunarDay)) {
    (1, 1) => '春节',
    (1, 15) => '元宵',
    (2, 2) => '龙抬头',
    (5, 5) => '端午',
    (7, 7) => '七夕',
    (8, 15) => '中秋',
    (9, 9) => '重阳',
    (12, 8) => '腊八',
    _ => null,
  };
}

/// Converts a Gregorian `(year, month, day)` to offline [LunarDayInfo].
///
/// Returns `null` safely without throwing for invalid calendar dates or dates
/// outside `1900-01-31 .. 2100-12-31`.
LunarDayInfo? resolveLunarDay(int year, int month, int day) {
  if (year < 1900 || year > 2100 || month < 1 || month > 12 || day < 1) {
    return null;
  }
  final utcDate = DateTime.utc(year, month, day);
  if (utcDate.year != year || utcDate.month != month || utcDate.day != day) {
    return null;
  }
  if (utcDate.isBefore(kLunarMinDateUtc) || utcDate.isAfter(kLunarMaxDateUtc)) {
    return null;
  }

  final raw = _utcToRawLunar(utcDate);
  if (raw == null) return null;

  // Dynamic 除夕 check: true iff tomorrow converts to non-leap lunar 1/1.
  final tomorrowRaw = _utcToRawLunar(DateTime.utc(year, month, day + 1));
  final isNewYearsEve =
      tomorrowRaw != null &&
      !tomorrowRaw.isLeapMonth &&
      tomorrowRaw.month == 1 &&
      tomorrowRaw.day == 1;

  final baseMonthName = _lunarMonthNames[raw.month - 1];
  final lunarMonthName = raw.isLeapMonth ? '闰$baseMonthName' : baseMonthName;
  final lunarDayName = _formatLunarDayName(raw.day);

  final lunarFestival = _lunarFestivalForDate(
    lunarMonth: raw.month,
    lunarDay: raw.day,
    isLeapMonth: raw.isLeapMonth,
    isNewYearsEve: isNewYearsEve,
  );
  final solarHoliday = _solarHolidayForDate(month, day);
  final solarTerm = solarTermForDate(year, month, day);

  // Cell subtitle priority:
  // 1. Core major festivals (lunar major takes precedence over Gregorian major)
  // 2. Other traditional / Gregorian festivals
  // 3. 24 Solar Terms
  // 4. Lunar day 1 month name (including 闰X月)
  // 5. Ordinary lunar day name
  final String cellLabel;
  final bool isHighlight;
  if (lunarFestival != null && _majorLunarFestivals.contains(lunarFestival)) {
    cellLabel = lunarFestival;
    isHighlight = true;
  } else if (solarHoliday != null &&
      _majorSolarHolidays.contains(solarHoliday)) {
    cellLabel = solarHoliday;
    isHighlight = true;
  } else if (lunarFestival != null) {
    cellLabel = lunarFestival;
    isHighlight = true;
  } else if (solarHoliday != null) {
    cellLabel = solarHoliday;
    isHighlight = true;
  } else if (solarTerm != null) {
    cellLabel = solarTerm;
    isHighlight = true;
  } else if (raw.day == 1) {
    cellLabel = lunarMonthName;
    isHighlight = false;
  } else {
    cellLabel = lunarDayName;
    isHighlight = false;
  }

  final badges = <String>[
    if (lunarFestival != null) lunarFestival,
    if (solarHoliday != null) solarHoliday,
    if (solarTerm != null) solarTerm,
  ];
  final baseLabel = '$lunarMonthName$lunarDayName';
  final headerDetailLabel = badges.isEmpty
      ? baseLabel
      : '$baseLabel ${badges.join(' · ')}';

  return LunarDayInfo(
    lunarYear: raw.year,
    lunarMonth: raw.month,
    lunarDay: raw.day,
    isLeapMonth: raw.isLeapMonth,
    lunarMonthName: lunarMonthName,
    lunarDayName: lunarDayName,
    lunarFestival: lunarFestival,
    solarHoliday: solarHoliday,
    solarTerm: solarTerm,
    cellLabel: cellLabel,
    isHighlight: isHighlight,
    headerDetailLabel: headerDetailLabel,
  );
}

/// Convenience wrapper for [resolveLunarDay] accepting a [DateTime].
LunarDayInfo? resolveLunarDate(DateTime date) =>
    resolveLunarDay(date.year, date.month, date.day);
