import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/domain/rules/lunar_calendar.dart';

void main() {
  group('Offline lunar calendar, 24 solar terms & holidays (1900-2100)', () {
    test(
      'matches authoritative Chinese New Year dates across 1900 and 2020-2031',
      () {
        const cnyDates = <(int, int, int, int)>[
          (1900, 1, 31, 1900),
          (2020, 1, 25, 2020),
          (2021, 2, 12, 2021),
          (2022, 2, 1, 2022),
          (2023, 1, 22, 2023),
          (2024, 2, 10, 2024),
          (2025, 1, 29, 2025),
          (2026, 2, 17, 2026),
          (2027, 2, 6, 2027),
          (2028, 1, 26, 2028),
          (2029, 2, 13, 2029),
          (2030, 2, 3, 2030),
          (2031, 1, 23, 2031),
        ];

        for (final (year, month, day, expectedLunarYear) in cnyDates) {
          final info = resolveLunarDay(year, month, day);
          expect(info, isNotNull, reason: 'CNY $year-$month-$day');
          expect(info!.lunarYear, expectedLunarYear);
          expect(info.lunarMonth, 1);
          expect(info.lunarDay, 1);
          expect(info.isLeapMonth, isFalse);
          expect(info.lunarMonthName, '正月');
          expect(info.lunarDayName, '初一');
          expect(info.lunarFestival, '春节');
          expect(info.cellLabel, '春节');
          expect(info.isHighlight, isTrue);
          expect(info.headerDetailLabel, startsWith('正月初一 春节'));
        }
      },
    );

    test(
      'computes leap months accurately and suppresses lunar festivals inside leap months',
      () {
        // 2020 闰四月初一 = 2020-05-23
        final leap2020 = resolveLunarDay(2020, 5, 23)!;
        expect(leap2020.lunarYear, 2020);
        expect(leap2020.lunarMonth, 4);
        expect(leap2020.lunarDay, 1);
        expect(leap2020.isLeapMonth, isTrue);
        expect(leap2020.lunarMonthName, '闰四月');
        expect(leap2020.cellLabel, '闰四月');
        expect(leap2020.isHighlight, isFalse);
        expect(leap2020.headerDetailLabel, '闰四月初一');

        // 2023 闰二月初一 = 2023-03-22
        final leap2023 = resolveLunarDay(2023, 3, 22)!;
        expect(leap2023.lunarMonth, 2);
        expect(leap2023.lunarDay, 1);
        expect(leap2023.isLeapMonth, isTrue);
        expect(leap2023.lunarMonthName, '闰二月');
        expect(leap2023.cellLabel, '闰二月');
        expect(leap2023.headerDetailLabel, '闰二月初一');

        // 2025 闰六月初一 = 2025-07-25
        final leap2025 = resolveLunarDay(2025, 7, 25)!;
        expect(leap2025.lunarMonth, 6);
        expect(leap2025.lunarDay, 1);
        expect(leap2025.isLeapMonth, isTrue);
        expect(leap2025.lunarMonthName, '闰六月');
        expect(leap2025.cellLabel, '闰六月');
        expect(leap2025.headerDetailLabel, '闰六月初一');

        // 2028 闰五月初五 = 2028-06-27 -> must NOT trigger 端午!
        final leap2028Fifth = resolveLunarDay(2028, 6, 27)!;
        expect(leap2028Fifth.lunarYear, 2028);
        expect(leap2028Fifth.lunarMonth, 5);
        expect(leap2028Fifth.lunarDay, 5);
        expect(leap2028Fifth.isLeapMonth, isTrue);
        expect(leap2028Fifth.lunarMonthName, '闰五月');
        expect(leap2028Fifth.lunarFestival, isNull);
        expect(leap2028Fifth.cellLabel, '初五');
        expect(leap2028Fifth.isHighlight, isFalse);
        expect(leap2028Fifth.headerDetailLabel, '闰五月初五');

        // 2031 闰三月初一 = 2031-04-22
        final leap2031 = resolveLunarDay(2031, 4, 22)!;
        expect(leap2031.lunarYear, 2031);
        expect(leap2031.lunarMonth, 3);
        expect(leap2031.lunarDay, 1);
        expect(leap2031.isLeapMonth, isTrue);
        expect(leap2031.lunarMonthName, '闰三月');
        expect(leap2031.cellLabel, '闰三月');
      },
    );

    test(
      'dynamically detects 除夕 on both 30-day and 29-day 腊月 without false positives',
      () {
        // 30-day 腊月: 2024-02-09 (腊月三十 除夕), while 2024-02-08 (腊月廿九) is NOT 除夕.
        final notEve2024 = resolveLunarDay(2024, 2, 8)!;
        expect(notEve2024.lunarMonth, 12);
        expect(notEve2024.lunarDay, 29);
        expect(notEve2024.lunarFestival, isNull);
        expect(notEve2024.cellLabel, '廿九');
        expect(notEve2024.isHighlight, isFalse);

        final eve2024 = resolveLunarDay(2024, 2, 9)!;
        expect(eve2024.lunarMonth, 12);
        expect(eve2024.lunarDay, 30);
        expect(eve2024.lunarDayName, '三十');
        expect(eve2024.lunarFestival, '除夕');
        expect(eve2024.cellLabel, '除夕');
        expect(eve2024.isHighlight, isTrue);
        expect(eve2024.headerDetailLabel, '腊月三十 除夕');

        // 29-day 腊月: 2025-01-28 (腊月廿九 除夕) and 2026-02-16 (腊月廿九 除夕).
        final eve2025 = resolveLunarDay(2025, 1, 28)!;
        expect(eve2025.lunarMonth, 12);
        expect(eve2025.lunarDay, 29);
        expect(eve2025.lunarDayName, '廿九');
        expect(eve2025.lunarFestival, '除夕');
        expect(eve2025.cellLabel, '除夕');
        expect(eve2025.isHighlight, isTrue);
        expect(eve2025.headerDetailLabel, '腊月廿九 除夕');

        final eve2026 = resolveLunarDay(2026, 2, 16)!;
        expect(eve2026.lunarMonth, 12);
        expect(eve2026.lunarDay, 29);
        expect(eve2026.lunarFestival, '除夕');
        expect(eve2026.cellLabel, '除夕');
        expect(eve2026.headerDetailLabel, '腊月廿九 除夕');

        // 30-day 腊月 returns in 2030: 2030-02-02 (腊月三十 除夕).
        final eve2030 = resolveLunarDay(2030, 2, 2)!;
        expect(eve2030.lunarMonth, 12);
        expect(eve2030.lunarDay, 30);
        expect(eve2030.lunarFestival, '除夕');
        expect(eve2030.headerDetailLabel, '腊月三十 除夕');
      },
    );

    test(
      'resolves 24 solar terms accurately across centuries and known delta years',
      () {
        expect(solarTermForDate(2019, 1, 5), '小寒');
        expect(solarTermForDate(2021, 12, 21), '冬至');
        expect(solarTermForDate(2024, 2, 4), '立春');
        expect(solarTermForDate(2024, 3, 20), '春分');
        expect(solarTermForDate(2024, 4, 4), '清明');
        expect(solarTermForDate(2024, 6, 21), '夏至');
        expect(solarTermForDate(2024, 9, 22), '秋分');
        expect(solarTermForDate(2024, 12, 21), '冬至');
        expect(solarTermForDate(2025, 2, 3), '立春');
        expect(solarTermForDate(2025, 4, 4), '清明');
        expect(solarTermForDate(2026, 2, 4), '立春');
        expect(solarTermForDate(2026, 2, 18), '雨水');
        expect(solarTermForDate(2026, 3, 20), '春分');
        expect(solarTermForDate(2026, 4, 5), '清明');
        expect(solarTermForDate(2026, 6, 21), '夏至');
        expect(solarTermForDate(2026, 9, 23), '秋分');
        expect(solarTermForDate(2026, 12, 22), '冬至');

        // Every supported year must produce all 24 solar terms exactly once.
        for (final year in <int>[1900, 1982, 2000, 2024, 2026, 2100]) {
          final seen = <String>[];
          for (var m = 1; m <= 12; m++) {
            final daysInMonth = DateTime.utc(year, m + 1, 0).day;
            for (var d = 1; d <= daysInMonth; d++) {
              final term = solarTermForDate(year, m, d);
              if (term != null) seen.add(term);
            }
          }
          expect(seen, solarTermNames, reason: 'All 24 solar terms for $year');
        }
      },
    );

    test(
      'applies subtitle priority, overlap formatting, month-1 label, and highlight flags',
      () {
        // Overlap: 2020-10-01 is both 中秋 (8/15) and 国庆 (10/1) -> lunar major wins in cell.
        final overlap2020 = resolveLunarDay(2020, 10, 1)!;
        expect(overlap2020.lunarFestival, '中秋');
        expect(overlap2020.solarHoliday, '国庆');
        expect(overlap2020.cellLabel, '中秋');
        expect(overlap2020.isHighlight, isTrue);
        expect(overlap2020.headerDetailLabel, '八月十五 中秋 · 国庆');

        // Traditional lunar festivals in 2026:
        final yuanxiao = resolveLunarDay(2026, 3, 3)!;
        expect(yuanxiao.cellLabel, '元宵');
        expect(yuanxiao.isHighlight, isTrue);
        expect(yuanxiao.headerDetailLabel, '正月十五 元宵');

        final longtaitou = resolveLunarDay(2026, 3, 20)!;
        // 2026-03-20 is both 龙抬头 (2/2) and 春分 -> festival outranks solar term in cell.
        expect(longtaitou.lunarFestival, '龙抬头');
        expect(longtaitou.solarTerm, '春分');
        expect(longtaitou.cellLabel, '龙抬头');
        expect(longtaitou.isHighlight, isTrue);
        expect(longtaitou.headerDetailLabel, '二月初二 龙抬头 · 春分');

        final duanwu = resolveLunarDay(2026, 6, 19)!;
        expect(duanwu.cellLabel, '端午');
        expect(duanwu.headerDetailLabel, '五月初五 端午');

        final qixi = resolveLunarDay(2026, 8, 19)!;
        expect(qixi.cellLabel, '七夕');
        expect(qixi.isHighlight, isTrue);

        final zhongqiu = resolveLunarDay(2026, 9, 25)!;
        expect(zhongqiu.cellLabel, '中秋');
        expect(zhongqiu.headerDetailLabel, '八月十五 中秋');

        final chongyang = resolveLunarDay(2026, 10, 18)!;
        expect(chongyang.cellLabel, '重阳');
        expect(chongyang.headerDetailLabel, '九月初九 重阳');

        final laba = resolveLunarDay(2026, 1, 26)!;
        expect(laba.cellLabel, '腊八');
        expect(laba.headerDetailLabel, '腊月初八 腊八');

        // Common Gregorian holidays:
        expect(resolveLunarDay(2026, 1, 1)!.cellLabel, '元旦');
        expect(resolveLunarDay(2026, 3, 8)!.cellLabel, '妇女节');
        expect(resolveLunarDay(2026, 5, 1)!.cellLabel, '劳动节');
        expect(resolveLunarDay(2026, 5, 4)!.cellLabel, '青年节');
        expect(resolveLunarDay(2026, 6, 1)!.cellLabel, '儿童节');
        expect(resolveLunarDay(2026, 8, 1)!.cellLabel, '建军节');
        expect(resolveLunarDay(2026, 9, 10)!.cellLabel, '教师节');
        expect(resolveLunarDay(2026, 10, 1)!.cellLabel, '国庆');

        // Solar term only:
        final qingming = resolveLunarDay(2026, 4, 5)!;
        expect(qingming.cellLabel, '清明');
        expect(qingming.isHighlight, isTrue);
        expect(qingming.headerDetailLabel, '二月十八 清明');

        // Lunar day 1 (non-festival) displays lunar month name without highlight:
        final dongyueFirst = resolveLunarDay(2026, 12, 9)!;
        expect(dongyueFirst.lunarMonth, 11);
        expect(dongyueFirst.lunarDay, 1);
        expect(dongyueFirst.cellLabel, '冬月');
        expect(dongyueFirst.isHighlight, isFalse);
        expect(dongyueFirst.headerDetailLabel, '冬月初一');

        // Ordinary lunar day:
        final dec10 = resolveLunarDay(2026, 12, 10)!;
        expect(dec10.lunarMonth, 11);
        expect(dec10.lunarDay, 2);
        expect(dec10.cellLabel, '初二');
        expect(dec10.isHighlight, isFalse);
        expect(dec10.headerDetailLabel, '冬月初二');

        // Convenience DateTime wrapper matches value equality & hashCode:
        final viaDate = resolveLunarDate(DateTime(2026, 12, 10, 23, 59));
        expect(viaDate, dec10);
        expect(viaDate.hashCode, dec10.hashCode);
      },
    );

    test(
      'handles range boundaries cleanly and returns null without throwing for out-of-range or invalid dates',
      () {
        // Exact inclusive bounds succeed:
        final minBound = resolveLunarDay(1900, 1, 31);
        expect(minBound, isNotNull);
        expect(minBound!.lunarYear, 1900);
        expect(minBound.lunarMonth, 1);
        expect(minBound.lunarDay, 1);

        final maxBound = resolveLunarDay(2100, 12, 31);
        expect(maxBound, isNotNull);
        expect(maxBound!.lunarYear, 2100);
        expect(maxBound.lunarMonth, 12);
        expect(maxBound.lunarDay, 1);
        expect(maxBound.cellLabel, '腊月');

        // Out-of-range dates safely return null:
        expect(resolveLunarDay(1899, 12, 31), isNull);
        expect(resolveLunarDay(1900, 1, 30), isNull);
        expect(resolveLunarDay(2101, 1, 1), isNull);
        expect(resolveLunarDay(2200, 6, 15), isNull);

        // Invalid calendar dates safely return null:
        expect(resolveLunarDay(2026, 2, 29), isNull);
        expect(resolveLunarDay(2026, 2, 30), isNull);
        expect(resolveLunarDay(2026, 0, 1), isNull);
        expect(resolveLunarDay(2026, 13, 1), isNull);
        expect(resolveLunarDay(2026, 5, 0), isNull);
        expect(solarTermForDate(1899, 4, 5), isNull);
        expect(solarTermForDate(2101, 4, 5), isNull);
      },
    );
  });
}
