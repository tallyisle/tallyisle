import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/features/common/common.dart';

Widget _buildTestHost({
  required ValueChanged<RecordDateTimeDialogResult?> onResult,
  required DateTime initialDateTime,
  DateTime? firstDate,
  DateTime? lastDate,
  bool initialDateWheelStyle = false,
  bool initialTimeDialStyle = false,
  void Function({required bool dateWheelStyle, required bool timeDialStyle})?
  onStyleChanged,
  ThemeMode themeMode = ThemeMode.light,
}) {
  return MaterialApp(
    themeMode: themeMode,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFF2B6CB0),
        brightness: Brightness.light,
      ),
      useMaterial3: true,
    ),
    darkTheme: ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFF2B6CB0),
        brightness: Brightness.dark,
      ),
      useMaterial3: true,
    ),
    home: Scaffold(
      body: Builder(
        builder: (context) => Center(
          child: FilledButton(
            key: const Key('open-datetime-dialog'),
            onPressed: () async {
              final res = await showRecordDateTimeDialog(
                context: context,
                initialDateTime: initialDateTime,
                firstDate: firstDate,
                lastDate: lastDate,
                initialDateWheelStyle: initialDateWheelStyle,
                initialTimeDialStyle: initialTimeDialStyle,
                onStyleChanged: onStyleChanged,
              );
              onResult(res);
            },
            child: const Text('打开'),
          ),
        ),
      ),
    ),
  );
}

Offset _dialPolarOffset(
  WidgetTester tester, {
  required double radiusFactor,
  required double angleRadiansFromTop,
}) {
  final rect = tester.getRect(find.byKey(const Key('datetime-clock-dial')));
  final r = rect.width / 2 * radiusFactor;
  return Offset(
    rect.center.dx + r * math.sin(angleRadiansFromTop),
    rect.center.dy - r * math.cos(angleRadiansFromTop),
  );
}

void main() {
  group('RecordDateTimeDialog', () {
    testWidgets(
      'opens on Date calendar page, supports month navigation & boundary clamping, and confirms in 1 step without forcing Time page',
      (tester) async {
        RecordDateTimeDialogResult? captured;
        var resultCount = 0;

        await tester.pumpWidget(
          _buildTestHost(
            initialDateTime: DateTime(2026, 11, 13, 18, 14),
            firstDate: DateTime(2026, 10, 10),
            lastDate: DateTime(2026, 11, 25),
            onResult: (res) {
              captured = res;
              resultCount++;
            },
          ),
        );

        await tester.tap(find.byKey(const Key('open-datetime-dialog')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Starts on Date Calendar view
        expect(find.byKey(const Key('datetime-calendar-grid')), findsOneWidget);
        expect(find.byKey(const Key('datetime-date-wheel')), findsNothing);
        expect(find.byKey(const Key('datetime-time-wheel')), findsNothing);
        expect(find.byKey(const Key('datetime-clock-dial')), findsNothing);

        expect(find.text('2026年'), findsOneWidget);
        expect(find.text('11月13日 周五'), findsOneWidget);
        expect(find.text('2026年11月'), findsOneWidget);

        // Thumb-zone layout check: style toggle on left, HH:mm capsule on right
        final styleRect = tester.getRect(
          find.byKey(const Key('datetime-toggle-style-btn')),
        );
        final switchRect = tester.getRect(
          find.byKey(const Key('datetime-switch-mode-btn')),
        );
        expect(styleRect.right, lessThan(switchRect.left));
        expect(
          find.descendant(
            of: find.byKey(const Key('datetime-switch-mode-btn')),
            matching: find.text('18:14'),
          ),
          findsOneWidget,
        );

        // Next month disabled at lastDate month (2026-11); days > 25 disabled
        final nextBtn = tester.widget<IconButton>(
          find.byKey(const Key('datetime-next-month')),
        );
        expect(nextBtn.onPressed, isNull);
        await tester.tap(find.byKey(const Key('datetime-day-28')));
        await tester.pump();
        expect(find.text('11月13日 周五'), findsOneWidget);

        // Navigate to previous month (2026-10)
        await tester.tap(find.byKey(const Key('datetime-prev-month')));
        await tester.pumpAndSettle();
        expect(find.text('2026年10月'), findsOneWidget);

        // Prev month now disabled at firstDate month (2026-10); day 5 (< 10) disabled
        final prevBtn = tester.widget<IconButton>(
          find.byKey(const Key('datetime-prev-month')),
        );
        expect(prevBtn.onPressed, isNull);
        await tester.tap(find.byKey(const Key('datetime-day-5')));
        await tester.pump();
        expect(find.text('11月13日 周五'), findsOneWidget);

        // Select valid day 25 in Oct 2026 -> Sunday
        await tester.tap(find.byKey(const Key('datetime-day-25')));
        await tester.pump();
        expect(find.text('10月25日 周日'), findsOneWidget);

        // Confirm directly in 1 step from Date page!
        await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
        await tester.pumpAndSettle();

        expect(resultCount, 1);
        expect(captured, isNotNull);
        expect(captured!.dateTime, DateTime(2026, 10, 25, 18, 14));
        expect(captured!.dateWheelStyle, isFalse);
        expect(captured!.timeDialStyle, isFalse);
      },
    );

    testWidgets(
      'preserves draft across Date ⇄ Time capsule switches, saves from Time page, and discards on Cancel',
      (tester) async {
        RecordDateTimeDialogResult? captured;
        var popCount = 0;

        await tester.pumpWidget(
          _buildTestHost(
            initialDateTime: DateTime(2026, 11, 13, 18, 14),
            onResult: (res) {
              captured = res;
              popCount++;
            },
          ),
        );

        await tester.tap(find.byKey(const Key('open-datetime-dialog')));
        await tester.pumpAndSettle();

        // 1. Pick day 20 on Date calendar
        await tester.tap(find.byKey(const Key('datetime-day-20')));
        await tester.pump();
        expect(find.text('11月20日 周五'), findsOneWidget);

        // 2. Tap bottom-right HH:mm capsule -> switches to Time 2-col wheel
        await tester.tap(find.byKey(const Key('datetime-switch-mode-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('datetime-time-wheel')), findsOneWidget);
        expect(find.byKey(const Key('datetime-calendar-grid')), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(const Key('datetime-switch-mode-btn')),
            matching: find.text('2026-11-20'),
          ),
          findsOneWidget,
        );

        // 3. Scroll Hour (18 -> 07) and Minute (14 -> 45) wheels
        final hourWheel = tester.widget<ListWheelScrollView>(
          find.byKey(const Key('datetime-wheel-hour')),
        );
        final minuteWheel = tester.widget<ListWheelScrollView>(
          find.byKey(const Key('datetime-wheel-minute')),
        );
        (hourWheel.controller! as FixedExtentScrollController).jumpToItem(7);
        (minuteWheel.controller! as FixedExtentScrollController).jumpToItem(45);
        await tester.pumpAndSettle();

        // 4. Switch Time -> Date via YYYY-MM-DD capsule: time capsule now shows 07:45 and Nov 20 stays selected
        await tester.tap(find.byKey(const Key('datetime-switch-mode-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('datetime-calendar-grid')), findsOneWidget);
        expect(find.text('11月20日 周五'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const Key('datetime-switch-mode-btn')),
            matching: find.text('07:45'),
          ),
          findsOneWidget,
        );

        // 5. Pick day 21 on Calendar, switch Date -> Time again, and confirm right from Time page
        await tester.tap(find.byKey(const Key('datetime-day-21')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('datetime-switch-mode-btn')));
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const Key('datetime-switch-mode-btn')),
            matching: find.text('2026-11-21'),
          ),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
        await tester.pumpAndSettle();
        expect(popCount, 1);
        expect(captured!.dateTime, DateTime(2026, 11, 21, 7, 45));

        // 6. Reopen, mutate date & time, tap Cancel -> returns null
        await tester.tap(find.byKey(const Key('open-datetime-dialog')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('datetime-day-2')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('datetime-switch-mode-btn')));
        await tester.pumpAndSettle();
        final hourWheel2 = tester.widget<ListWheelScrollView>(
          find.byKey(const Key('datetime-wheel-hour')),
        );
        (hourWheel2.controller! as FixedExtentScrollController).jumpToItem(22);
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('datetime-cancel-btn')));
        await tester.pumpAndSettle();
        expect(popCount, 2);
        expect(captured, isNull);
      },
    );

    testWidgets(
      'toggles Date Calendar ⇄ 3-Column Wheel with onStyleChanged and clamps Jan 31 -> Feb (leap & non-leap) and 2024-02-29 -> 2025',
      (tester) async {
        RecordDateTimeDialogResult? captured;
        final styleEvents = <({bool dateWheel, bool timeDial})>[];

        await tester.pumpWidget(
          _buildTestHost(
            initialDateTime: DateTime(2024, 1, 31, 9, 30),
            firstDate: DateTime(2020),
            lastDate: DateTime(2030, 12, 31),
            onStyleChanged:
                ({required dateWheelStyle, required timeDialStyle}) {
                  styleEvents.add((
                    dateWheel: dateWheelStyle,
                    timeDial: timeDialStyle,
                  ));
                },
            onResult: (res) => captured = res,
          ),
        );

        await tester.tap(find.byKey(const Key('open-datetime-dialog')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('datetime-calendar-grid')), findsOneWidget);

        // Toggle Calendar -> 3-Column Date Wheel
        await tester.tap(find.byKey(const Key('datetime-toggle-style-btn')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(styleEvents, [(dateWheel: true, timeDial: false)]);
        expect(find.byKey(const Key('datetime-date-wheel')), findsOneWidget);
        expect(find.text('选择日期'), findsOneWidget);

        FixedExtentScrollController yearCtrl() =>
            tester
                    .widget<ListWheelScrollView>(
                      find.byKey(const Key('datetime-wheel-year')),
                    )
                    .controller!
                as FixedExtentScrollController;
        FixedExtentScrollController monthCtrl() =>
            tester
                    .widget<ListWheelScrollView>(
                      find.byKey(const Key('datetime-wheel-month')),
                    )
                    .controller!
                as FixedExtentScrollController;
        FixedExtentScrollController dayCtrl() =>
            tester
                    .widget<ListWheelScrollView>(
                      find.byKey(const Key('datetime-wheel-day')),
                    )
                    .controller!
                as FixedExtentScrollController;

        expect(yearCtrl().selectedItem, 2024 - 2020);
        expect(monthCtrl().selectedItem, 0); // Jan
        expect(dayCtrl().selectedItem, 30); // 31st

        // 1. Scroll Month Jan (0) -> Feb (1) in leap year 2024 -> Day clamps 31 -> 29!
        monthCtrl().jumpToItem(1);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(monthCtrl().selectedItem, 1);
        expect(dayCtrl().selectedItem, 28); // index 28 == day 29

        // 2. Scroll Year 2024 (index 4) -> 2025 (index 5) while on Feb 29 -> Day clamps 29 -> 28!
        yearCtrl().jumpToItem(2025 - 2020);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(yearCtrl().selectedItem, 2025 - 2020);
        expect(monthCtrl().selectedItem, 1);
        expect(dayCtrl().selectedItem, 27); // index 27 == day 28

        // 3. Toggle Wheel -> Calendar: reflects 2025-02-28 cleanly
        await tester.tap(find.byKey(const Key('datetime-toggle-style-btn')));
        await tester.pumpAndSettle();
        expect(styleEvents.last, (dateWheel: false, timeDial: false));
        expect(find.text('2025年'), findsOneWidget);
        expect(find.text('2月28日 周五'), findsOneWidget);

        // Toggle back to Wheel and confirm
        await tester.tap(find.byKey(const Key('datetime-toggle-style-btn')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
        await tester.pumpAndSettle();

        expect(captured, isNotNull);
        expect(captured!.dateTime, DateTime(2025, 2, 28, 9, 30));
        expect(captured!.dateWheelStyle, isTrue);
        expect(captured!.timeDialStyle, isFalse);
      },
    );

    testWidgets(
      'toggles Time 2-Column Wheel ⇄ 24h Dual-Ring Clock Dial (outer/inner rings, auto-advance, 1-min snap) + inline keyboard input',
      (tester) async {
        RecordDateTimeDialogResult? captured;
        final styleEvents = <({bool dateWheel, bool timeDial})>[];

        await tester.pumpWidget(
          _buildTestHost(
            initialDateTime: DateTime(2026, 11, 13, 14, 20),
            onStyleChanged:
                ({required dateWheelStyle, required timeDialStyle}) {
                  styleEvents.add((
                    dateWheel: dateWheelStyle,
                    timeDial: timeDialStyle,
                  ));
                },
            onResult: (res) => captured = res,
          ),
        );

        await tester.tap(find.byKey(const Key('open-datetime-dialog')));
        await tester.pumpAndSettle();

        // Switch Date -> Time (starts on 2-column wheel)
        await tester.tap(find.byKey(const Key('datetime-switch-mode-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('datetime-time-wheel')), findsOneWidget);

        // Toggle style -> 24h Clock Dial
        await tester.tap(find.byKey(const Key('datetime-toggle-style-btn')));
        await tester.pumpAndSettle();
        expect(styleEvents, [(dateWheel: false, timeDial: true)]);
        expect(find.byKey(const Key('datetime-dial-header')), findsOneWidget);
        expect(find.byKey(const Key('datetime-clock-dial')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const Key('datetime-dial-hour-tab')),
            matching: find.text('14'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('datetime-dial-minute-tab')),
            matching: find.text('20'),
          ),
          findsOneWidget,
        );

        // 1. Tap outer ring at 9 o'clock (angle = 3π/2, radiusFactor = 0.78) -> selects 09 & auto-advances to minute mode!
        await tester.tapAt(
          _dialPolarOffset(
            tester,
            radiusFactor: 0.78,
            angleRadiansFromTop: 1.5 * math.pi,
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const Key('datetime-dial-hour-tab')),
            matching: find.text('09'),
          ),
          findsOneWidget,
        );

        // 2. Now in Minute mode: tap exact 37-minute angle (37 / 60 * 2π) -> snaps to 37!
        await tester.tapAt(
          _dialPolarOffset(
            tester,
            radiusFactor: 0.78,
            angleRadiansFromTop: (37 / 60.0) * 2 * math.pi,
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const Key('datetime-dial-minute-tab')),
            matching: find.text('37'),
          ),
          findsOneWidget,
        );

        // 3. Tap hour tab -> tap inner ring at top (angle = 0, radiusFactor = 0.50) -> selects 00!
        await tester.tap(find.byKey(const Key('datetime-dial-hour-tab')));
        await tester.pump();
        await tester.tapAt(
          _dialPolarOffset(
            tester,
            radiusFactor: 0.50,
            angleRadiansFromTop: 0.0,
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const Key('datetime-dial-hour-tab')),
            matching: find.text('00'),
          ),
          findsOneWidget,
        );

        // 4. Tap hour tab -> drag inner ring from 3 o'clock (15) to 6 o'clock (18) -> selects 18 & advances!
        await tester.tap(find.byKey(const Key('datetime-dial-hour-tab')));
        await tester.pump();
        final start15 = _dialPolarOffset(
          tester,
          radiusFactor: 0.50,
          angleRadiansFromTop: 0.5 * math.pi,
        );
        final end18 = _dialPolarOffset(
          tester,
          radiusFactor: 0.50,
          angleRadiansFromTop: math.pi,
        );
        await tester.dragFrom(start15, end18 - start15);
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const Key('datetime-dial-hour-tab')),
            matching: find.text('18'),
          ),
          findsOneWidget,
        );

        // 5. Toggle inline keyboard input via datetime-dial-input-toggle
        await tester.tap(find.byKey(const Key('datetime-dial-input-toggle')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('datetime-hour-input')), findsOneWidget);
        expect(find.byKey(const Key('datetime-minute-input')), findsOneWidget);

        await tester.enterText(
          find.byKey(const Key('datetime-hour-input')),
          '23',
        );
        await tester.enterText(
          find.byKey(const Key('datetime-minute-input')),
          '08',
        );
        await tester.pump();

        // Toggle back to clock dial -> header reflects 23:08
        await tester.tap(find.byKey(const Key('datetime-dial-input-toggle')));
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const Key('datetime-dial-hour-tab')),
            matching: find.text('23'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('datetime-dial-minute-tab')),
            matching: find.text('08'),
          ),
          findsOneWidget,
        );

        // Toggle to keyboard input again, enter 06:55, and confirm directly!
        await tester.tap(find.byKey(const Key('datetime-dial-input-toggle')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('datetime-hour-input')),
          '06',
        );
        await tester.enterText(
          find.byKey(const Key('datetime-minute-input')),
          '55',
        );
        await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
        await tester.pumpAndSettle();

        expect(captured, isNotNull);
        expect(captured!.dateTime, DateTime(2026, 11, 13, 6, 55));
        expect(captured!.dateWheelStyle, isFalse);
        expect(captured!.timeDialStyle, isTrue);
      },
    );

    testWidgets(
      'keeps exact zero height jump across all 4 styles + keyboard input, uses BottomSheet on phone and centered Dialog on tablet/desktop, with zero overflow in light & dark themes',
      (tester) async {
        addTearDown(() async {
          tester.view.reset();
          await tester.binding.setSurfaceSize(null);
        });

        const cases = <({Size size, bool expectDialog})>[
          (size: Size(360, 640), expectDialog: false),
          (size: Size(800, 600), expectDialog: false),
          (size: Size(1024, 768), expectDialog: true),
        ];
        const themes = <ThemeMode>[ThemeMode.light, ThemeMode.dark];

        for (final c in cases) {
          for (final themeMode in themes) {
            tester.view.devicePixelRatio = 1.0;
            tester.view.physicalSize = c.size;
            await tester.binding.setSurfaceSize(c.size);

            await tester.pumpWidget(
              _buildTestHost(
                initialDateTime: DateTime(2026, 11, 13, 21, 5),
                themeMode: themeMode,
                onResult: (_) {},
              ),
            );

            await tester.tap(find.byKey(const Key('open-datetime-dialog')));
            await tester.pumpAndSettle();
            expect(
              tester.takeException(),
              isNull,
              reason: 'Calendar overflow on ${c.size} / $themeMode',
            );

            final Finder surfaceFinder;
            if (c.expectDialog) {
              expect(find.byType(Dialog), findsOneWidget);
              expect(find.byType(BottomSheet), findsNothing);
              final dialog = tester.widget<Dialog>(find.byType(Dialog));
              final shape = dialog.shape! as RoundedRectangleBorder;
              expect(shape.side, BorderSide.none);
              surfaceFinder = find.byType(Dialog);
            } else {
              expect(find.byType(BottomSheet), findsOneWidget);
              expect(find.byType(Dialog), findsNothing);
              surfaceFinder = find.byType(BottomSheet);
            }
            expect(
              find.descendant(
                of: surfaceFinder,
                matching: find.byType(Divider),
              ),
              findsNothing,
            );

            final bodyFinder = find.byKey(
              const Key('record-datetime-picker-body'),
            );
            final initialBodyHeight = tester.getSize(bodyFinder).height;
            final initialSurfaceHeight = tester.getSize(surfaceFinder).height;

            // Style 2: Date 3-Col Wheel -> 0px height jump!
            await tester.tap(
              find.byKey(const Key('datetime-toggle-style-btn')),
            );
            await tester.pumpAndSettle();
            expect(
              tester.takeException(),
              isNull,
              reason: 'Date wheel overflow on ${c.size} / $themeMode',
            );
            expect(
              tester.getSize(bodyFinder).height,
              closeTo(initialBodyHeight, 0.1),
              reason: 'Date wheel height jump on ${c.size} / $themeMode',
            );
            expect(
              tester.getSize(surfaceFinder).height,
              closeTo(initialSurfaceHeight, 0.1),
            );

            // Style 3: Time 2-Col Wheel -> 0px height jump!
            await tester.tap(find.byKey(const Key('datetime-switch-mode-btn')));
            await tester.pumpAndSettle();
            expect(
              tester.takeException(),
              isNull,
              reason: 'Time wheel overflow on ${c.size} / $themeMode',
            );
            expect(
              tester.getSize(bodyFinder).height,
              closeTo(initialBodyHeight, 0.1),
              reason: 'Time wheel height jump on ${c.size} / $themeMode',
            );
            expect(
              tester.getSize(surfaceFinder).height,
              closeTo(initialSurfaceHeight, 0.1),
            );

            // Style 4a: Time 24h Clock Dial -> 0px height jump!
            await tester.tap(
              find.byKey(const Key('datetime-toggle-style-btn')),
            );
            await tester.pumpAndSettle();
            expect(
              tester.takeException(),
              isNull,
              reason: 'Clock dial overflow on ${c.size} / $themeMode',
            );
            expect(
              tester.getSize(bodyFinder).height,
              closeTo(initialBodyHeight, 0.1),
              reason: 'Clock dial height jump on ${c.size} / $themeMode',
            );
            expect(
              tester.getSize(surfaceFinder).height,
              closeTo(initialSurfaceHeight, 0.1),
            );

            // Style 4b: Time Inline Keyboard Input -> 0px height jump without IME, zero overflow with IME!
            await tester.tap(
              find.byKey(const Key('datetime-dial-input-toggle')),
            );
            await tester.pumpAndSettle();
            expect(
              tester.getSize(bodyFinder).height,
              closeTo(initialBodyHeight, 0.1),
              reason: 'Dial keyboard height jump on ${c.size} / $themeMode',
            );
            tester.view.viewInsets = const FakeViewPadding(
              left: 0,
              top: 0,
              right: 0,
              bottom: 240,
            );
            await tester.pumpAndSettle();
            expect(
              tester.takeException(),
              isNull,
              reason: 'Dial keyboard input overflow on ${c.size} / $themeMode',
            );
            tester.view.viewInsets = FakeViewPadding.zero;
            await tester.pumpAndSettle();

            await tester.tap(find.byKey(const Key('datetime-cancel-btn')));
            await tester.pumpAndSettle();
          }
        }
      },
    );

    testWidgets(
      'showTallyDatePickerSheetOrDialog (dateOnly) hides mode capsule, supports Jump-to-Today clamping & Calendar/Wheel toggle on mobile sheet and desktop dialog',
      (tester) async {
        addTearDown(() async {
          tester.view.reset();
          await tester.binding.setSurfaceSize(null);
        });

        final now = DateTime.now();
        final today = DateTime(now.year, now.month, now.day);
        final pastDate = today.subtract(const Duration(days: 12));
        DateTime? pickedDate;

        Widget buildDateHost() => MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: FilledButton(
                  key: const Key('open-date-only'),
                  onPressed: () async {
                    pickedDate = await showTallyDatePickerSheetOrDialog(
                      context: context,
                      initialDate: DateTime(
                        pastDate.year,
                        pastDate.month,
                        pastDate.day,
                        19,
                        42,
                      ),
                      firstDate: today.subtract(const Duration(days: 60)),
                      lastDate: today.add(const Duration(days: 60)),
                    );
                  },
                  child: const Text('选日期'),
                ),
              ),
            ),
          ),
        );

        // 1. Mobile (< 720px) -> 20dp BottomSheet
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        await tester.binding.setSurfaceSize(const Size(390, 844));
        await tester.pumpWidget(buildDateHost());

        await tester.tap(find.byKey(const Key('open-date-only')));
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.byType(Dialog), findsNothing);
        expect(find.byKey(const Key('datetime-calendar-grid')), findsOneWidget);
        expect(find.byKey(const Key('datetime-switch-mode-btn')), findsNothing);
        expect(
          find.byKey(const Key('datetime-toggle-style-btn')),
          findsOneWidget,
        );

        // Selected date != today -> '回到今天' pill is visible
        expect(
          find.byKey(const Key('datetime-jump-today-btn')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('datetime-jump-today-btn')));
        await tester.pumpAndSettle();

        // Once on today, '回到今天' pill hides cleanly
        expect(find.byKey(const Key('datetime-jump-today-btn')), findsNothing);

        // Toggle to 3-col wheel and back
        await tester.tap(find.byKey(const Key('datetime-toggle-style-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('datetime-date-wheel')), findsOneWidget);
        expect(find.byKey(const Key('datetime-switch-mode-btn')), findsNothing);

        await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
        await tester.pumpAndSettle();
        expect(pickedDate, today);

        // 2. Desktop (>= 720px) & clamped today when lastDate < today
        final clampedMax = today.subtract(const Duration(days: 5));
        final clampedInitial = today.subtract(const Duration(days: 20));
        tester.view.physicalSize = const Size(1024, 768);
        await tester.binding.setSurfaceSize(const Size(1024, 768));
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => Center(
                  child: FilledButton(
                    key: const Key('open-clamped-date'),
                    onPressed: () async {
                      pickedDate = await showTallyDatePickerSheetOrDialog(
                        context: context,
                        initialDate: clampedInitial,
                        firstDate: today.subtract(const Duration(days: 60)),
                        lastDate: clampedMax,
                      );
                    },
                    child: const Text('受限选日期'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.byKey(const Key('open-clamped-date')));
        await tester.pumpAndSettle();
        expect(find.byType(Dialog), findsOneWidget);
        expect(find.byType(BottomSheet), findsNothing);
        expect(
          find.byKey(const Key('datetime-jump-today-btn')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('datetime-jump-today-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('datetime-jump-today-btn')), findsNothing);

        await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
        await tester.pumpAndSettle();
        expect(pickedDate, clampedMax);
      },
    );

    testWidgets(
      'showTallyTimePickerSheetOrDialog (timeOnly) starts on Time wheel, hides date capsule, and toggles 24h Dial + keyboard input on mobile & desktop',
      (tester) async {
        addTearDown(() async {
          tester.view.reset();
          await tester.binding.setSurfaceSize(null);
        });

        TimeOfDay? pickedTime;
        Widget buildTimeHost() => MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: FilledButton(
                  key: const Key('open-time-only'),
                  onPressed: () async {
                    pickedTime = await showTallyTimePickerSheetOrDialog(
                      context: context,
                      initialTime: const TimeOfDay(hour: 9, minute: 15),
                    );
                  },
                  child: const Text('选时间'),
                ),
              ),
            ),
          ),
        );

        // Mobile BottomSheet
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        await tester.binding.setSurfaceSize(const Size(390, 844));
        await tester.pumpWidget(buildTimeHost());

        await tester.tap(find.byKey(const Key('open-time-only')));
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.byKey(const Key('datetime-time-wheel')), findsOneWidget);
        expect(find.byKey(const Key('datetime-calendar-grid')), findsNothing);
        expect(find.byKey(const Key('datetime-switch-mode-btn')), findsNothing);
        expect(find.byKey(const Key('datetime-jump-today-btn')), findsNothing);

        // Toggle style -> 24h Clock Dial -> keyboard direct input
        await tester.tap(find.byKey(const Key('datetime-toggle-style-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('datetime-clock-dial')), findsOneWidget);

        await tester.tap(find.byKey(const Key('datetime-dial-input-toggle')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('datetime-hour-input')),
          '21',
        );
        await tester.enterText(
          find.byKey(const Key('datetime-minute-input')),
          '40',
        );
        await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
        await tester.pumpAndSettle();
        expect(pickedTime, const TimeOfDay(hour: 21, minute: 40));

        // Desktop Dialog + cancel returns null
        tester.view.physicalSize = const Size(1024, 768);
        await tester.binding.setSurfaceSize(const Size(1024, 768));
        await tester.pumpWidget(buildTimeHost());

        await tester.tap(find.byKey(const Key('open-time-only')));
        await tester.pumpAndSettle();
        expect(find.byType(Dialog), findsOneWidget);
        await tester.tap(find.byKey(const Key('datetime-cancel-btn')));
        await tester.pumpAndSettle();
        expect(pickedTime, isNull);
      },
    );

    testWidgets(
      'showTallyDateRangePickerSheetOrDialog supports start->end auto-advance, reverse end<start auto-swap, focus pills, wheel toggle, and mobile/desktop surfaces',
      (tester) async {
        addTearDown(() async {
          tester.view.reset();
          await tester.binding.setSurfaceSize(null);
        });

        DateTimeRange? pickedRange;
        Widget buildRangeHost() => MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: FilledButton(
                  key: const Key('open-date-range'),
                  onPressed: () async {
                    pickedRange = await showTallyDateRangePickerSheetOrDialog(
                      context: context,
                      initialDateRange: DateTimeRange(
                        start: DateTime(2026, 11, 10),
                        end: DateTime(2026, 11, 18),
                      ),
                      firstDate: DateTime(2020),
                      lastDate: DateTime(2030, 12, 31),
                    );
                  },
                  child: const Text('选区间'),
                ),
              ),
            ),
          ),
        );

        // 1. Mobile (< 720px) -> 20dp BottomSheet
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(360, 740);
        await tester.binding.setSurfaceSize(const Size(360, 740));
        await tester.pumpWidget(buildRangeHost());

        await tester.tap(find.byKey(const Key('open-date-range')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.byType(Dialog), findsNothing);
        expect(
          find.byKey(const Key('tally-date-range-picker')),
          findsOneWidget,
        );
        expect(find.text('2026-11-10'), findsOneWidget);
        expect(find.text('2026-11-18'), findsOneWidget);

        // Focus starts on start pill: tapping day 22 sets start=22 (end aligns to 22) and auto-advances focus to end!
        await tester.tap(find.byKey(const Key('range-day-22')));
        await tester.pump();
        expect(find.text('2026-11-22'), findsNWidgets(2));

        // Now focused on end: tapping earlier day 05 auto-swaps cleanly to 2026-11-05 ~ 2026-11-22!
        await tester.tap(find.byKey(const Key('range-day-5')));
        await tester.pump();
        expect(find.text('2026-11-05'), findsOneWidget);
        expect(find.text('2026-11-22'), findsOneWidget);

        // Toggle Calendar ⇄ 3-Col Wheel and adjust end day to 26
        await tester.tap(find.byKey(const Key('range-toggle-style-btn')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('range-date-wheel')), findsOneWidget);

        final dayWheel = tester.widget<ListWheelScrollView>(
          find.byKey(const Key('range-wheel-day')),
        );
        (dayWheel.controller! as FixedExtentScrollController).jumpToItem(25);
        await tester.pumpAndSettle();
        expect(find.text('2026-11-26'), findsOneWidget);

        // Tap range-start-pill to focus start in wheel mode
        await tester.tap(find.byKey(const Key('range-start-pill')));
        await tester.pumpAndSettle();
        expect(find.text('选择开始日期'), findsOneWidget);

        await tester.tap(find.byKey(const Key('range-confirm-btn')));
        await tester.pumpAndSettle();
        expect(
          pickedRange,
          DateTimeRange(
            start: DateTime(2026, 11, 5),
            end: DateTime(2026, 11, 26),
          ),
        );

        // 2. Desktop (>= 720px) -> centered Dialog + cancel returns null
        tester.view.physicalSize = const Size(1024, 768);
        await tester.binding.setSurfaceSize(const Size(1024, 768));
        await tester.pumpWidget(buildRangeHost());

        await tester.tap(find.byKey(const Key('open-date-range')));
        await tester.pumpAndSettle();
        expect(find.byType(Dialog), findsOneWidget);
        expect(find.byType(BottomSheet), findsNothing);

        await tester.tap(find.byKey(const Key('range-cancel-btn')));
        await tester.pumpAndSettle();
        expect(pickedRange, isNull);
      },
    );

    testWidgets(
      'EmbeddedRecordDateTimePicker respects selectionMode (dateOnly & timeOnly) inline without stacking a second modal',
      (tester) async {
        RecordDateTimeDialogResult? confirmed;
        var backPressed = 0;
        var mode = TallyDateTimeSelectionMode.dateOnly;

        await tester.pumpWidget(
          StatefulBuilder(
            builder: (context, setHostState) => MaterialApp(
              home: Scaffold(
                body: Column(
                  children: [
                    TextButton(
                      key: const Key('switch-embedded-to-time'),
                      onPressed: () => setHostState(
                        () => mode = TallyDateTimeSelectionMode.timeOnly,
                      ),
                      child: const Text('切到纯时间'),
                    ),
                    Expanded(
                      child: EmbeddedRecordDateTimePicker(
                        initialDateTime: DateTime(2026, 11, 13, 16, 45),
                        selectionMode: mode,
                        onBack: () => backPressed++,
                        onConfirm: (res) => confirmed = res,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        // Starts in dateOnly mode with auto-default title '选择日期'
        expect(find.byKey(const Key('datetime-back-btn')), findsOneWidget);
        expect(find.text('选择日期'), findsOneWidget);
        expect(find.byKey(const Key('datetime-calendar-grid')), findsOneWidget);
        expect(find.byKey(const Key('datetime-switch-mode-btn')), findsNothing);

        await tester.tap(find.byKey(const Key('datetime-day-20')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
        await tester.pump();
        expect(confirmed?.dateTime, DateTime(2026, 11, 20, 16, 45));

        // Switch embedded widget dynamically to timeOnly
        await tester.tap(find.byKey(const Key('switch-embedded-to-time')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('datetime-time-wheel')), findsOneWidget);
        expect(find.byKey(const Key('datetime-switch-mode-btn')), findsNothing);

        await tester.tap(find.byKey(const Key('datetime-back-btn')));
        await tester.pump();
        expect(backPressed, 1);
      },
    );
  });
}
