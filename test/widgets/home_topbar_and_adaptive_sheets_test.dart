import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/features/common/common.dart';

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  for (var i = 0; i < 10; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  testWidgets(
    'Mobile 360x800 @ 1.15x HomePage merges book + period in single AppBar, has no pinned second bar or scroll tint, and picks month via BottomSheet with reset pill',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.15;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final now = DateTime.now();
      await tester.runAsync(() async {
        final ledger = LedgerService(db);
        final book = await (db.select(db.accountBooks)..limit(1)).getSingle();
        final expCat =
            await (db.select(db.recordCategories)
                  ..where((t) => t.type.equals(RecordType.expense))
                  ..limit(1))
                .getSingle();
        final cashId = await ledger.createAsset(
          commandId: 'seed-cash-mobile',
          name: '现金',
          initial: Money.minor(BigInt.from(500000)),
        );
        for (var i = 0; i < 18; i++) {
          await ledger.saveRecord(
            commandId: 'seed-mobile-rec-$i',
            draft: RecordDraft(
              type: RecordType.expense,
              money: Money.minor(BigInt.from(1500 + i * 100)),
              bookId: book.id,
              recordTime: now.millisecondsSinceEpoch - i * 60000,
              categoryId: expCat.id,
              assetId: cashId,
              remark: '日常消费 $i',
            ),
          );
        }
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            desktopModeOverrideProvider.overrideWithValue(false),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester);

      // No overflow exceptions during narrow mobile build @ 1.15x.
      expect(tester.takeException(), isNull);

      // Single merged AppBar: book-picker and home-period-picker-trigger on the same row.
      final appBarFinder = find.byType(AppBar);
      expect(appBarFinder, findsOneWidget);
      final appBar = tester.widget<AppBar>(appBarFinder);
      final theme = Theme.of(tester.element(appBarFinder));
      expect(appBar.scrolledUnderElevation, 0);
      expect(appBar.surfaceTintColor, Colors.transparent);
      expect(appBar.backgroundColor, theme.colorScheme.surface);

      final bookFinder = find.byKey(const Key('book-picker'));
      final periodFinder = find.byKey(const Key('home-period-picker-trigger'));
      expect(bookFinder, findsOneWidget);
      expect(periodFinder, findsOneWidget);
      expect(tester.widget(periodFinder), isA<TallyTopBarPeriodButton>());
      final periodMaterial = tester.widget<Material>(
        find
            .descendant(of: periodFinder, matching: find.byType(Material))
            .first,
      );
      expect(periodMaterial.color, Colors.transparent);
      final bookText = tester.widget<Text>(
        find.descendant(of: bookFinder, matching: find.byType(Text)),
      );
      expect(bookText.style?.fontSize, kTallyMainTabTitleFontSize);
      expect(find.byKey(const Key('home-pinned-period-header')), findsNothing);
      expect(find.byType(SliverPersistentHeader), findsNothing);

      final appBarRect = tester.getRect(appBarFinder);
      final bookRect = tester.getRect(bookFinder);
      final periodRect = tester.getRect(periodFinder);
      expect((bookRect.center.dy - periodRect.center.dy).abs(), lessThan(4.0));
      expect(bookRect.top, greaterThanOrEqualTo(appBarRect.top));
      expect(periodRect.bottom, lessThanOrEqualTo(appBarRect.bottom));

      // Scroll list down and verify AppBar stays flat (no elevation tint) and list scrolled.
      final scrollFinder = find.byType(CustomScrollView).first;
      await tester.drag(scrollFinder, const Offset(0, -320));
      await _settle(tester);
      final scrolledPos = tester.state<ScrollableState>(
        find.descendant(of: scrollFinder, matching: find.byType(Scrollable)),
      );
      expect(scrolledPos.position.pixels, greaterThan(0));
      expect(tester.takeException(), isNull);

      // Tap period trigger -> opens BottomSheet (NOT Dialog).
      await tester.tap(periodFinder);
      await _settle(tester);
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.byType(Dialog), findsNothing);
      // Current month initially -> reset button hidden.
      expect(find.byKey(const Key('picker-reset-current-btn')), findsNothing);

      // Pick another month -> closes sheet, updates period, and scrolls list back to top.
      final otherMonth = now.month == 1 ? 2 : now.month - 1;
      await tester.tap(find.byKey(Key('ym-picker-month-$otherMonth')));
      await _settle(tester);
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.text('${now.year}年$otherMonth月'), findsOneWidget);
      expect(scrolledPos.position.pixels, 0);

      // Re-open picker -> `回到本月` (`picker-reset-current-btn`) appears and resets immediately.
      await tester.tap(periodFinder);
      await _settle(tester);
      final resetBtn = find.byKey(const Key('picker-reset-current-btn'));
      expect(resetBtn, findsOneWidget);
      expect(find.text('回到本月'), findsOneWidget);
      await tester.tap(resetBtn);
      await _settle(tester);
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.text('${now.year}年${now.month}月'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await _settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'Desktop 1280x800 HomePage renders single-row AppBar with period strip + asset summary pill and opens Dialog on period pick',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final now = DateTime.now();
      await tester.runAsync(() async {
        final ledger = LedgerService(db);
        await ledger.createAsset(
          commandId: 'seed-cash-desktop',
          name: '桌面现金',
          initial: Money.minor(BigInt.from(250000)),
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            desktopModeOverrideProvider.overrideWithValue(true),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);

      final appBarFinder = find.byType(AppBar);
      expect(appBarFinder, findsOneWidget);
      expect(find.byKey(const Key('home-pinned-period-header')), findsNothing);
      expect(find.byType(SliverPersistentHeader), findsNothing);

      // Both period trigger and desktop asset summary pill sit inside the single-row AppBar.
      final periodFinder = find.byKey(const Key('home-period-picker-trigger'));
      final assetPillFinder = find.byKey(
        const Key('home-asset-summary-banner'),
      );
      expect(
        find.descendant(of: appBarFinder, matching: periodFinder),
        findsOneWidget,
      );
      expect(
        find.descendant(of: appBarFinder, matching: assetPillFinder),
        findsOneWidget,
      );

      // Step to previous period via desktop chevron -> `回本月` appears, tap to reset.
      await tester.tap(find.byTooltip('上一期'));
      await _settle(tester);
      final resetPill = find.byKey(const Key('home-reset-period-btn'));
      expect(resetPill, findsOneWidget);
      await tester.tap(resetPill);
      await _settle(tester);
      expect(resetPill, findsNothing);

      // Tap period trigger -> opens centered Dialog (NOT BottomSheet).
      await tester.tap(periodFinder);
      await _settle(tester);
      expect(find.byType(Dialog), findsOneWidget);
      expect(find.byType(BottomSheet), findsNothing);
      await tester.tap(find.byKey(Key('ym-picker-month-${now.month}')));
      await _settle(tester);
      expect(find.byType(Dialog), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await _settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'confirm() renders BottomSheet on mobile 360x800 and returns expected bool',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      bool? lastResult;
      await tester.pumpWidget(
        MaterialApp(
          home: DesktopAdaptiveScope(
            isDesktop: false,
            child: Scaffold(
              body: Builder(
                builder: (ctx) => Center(
                  child: FilledButton(
                    key: const Key('open-confirm'),
                    onPressed: () async {
                      lastResult = await confirm(
                        ctx,
                        title: '删除记录？',
                        message: '删除后余额会自动恢复。',
                        ok: '删除',
                      );
                    },
                    child: const Text('打开确认'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.byKey(const Key('open-confirm')));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.byType(Dialog), findsNothing);
      expect(find.text('删除记录？'), findsOneWidget);
      expect(find.text('删除后余额会自动恢复。'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(lastResult, isFalse);

      await tester.tap(find.byKey(const Key('open-confirm')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(lastResult, isTrue);
    },
  );

  testWidgets(
    'confirm() renders centered Dialog on desktop 1280x800 and returns expected bool',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      bool? lastResult;
      await tester.pumpWidget(
        MaterialApp(
          home: DesktopAdaptiveScope(
            isDesktop: true,
            child: Scaffold(
              body: Builder(
                builder: (ctx) => Center(
                  child: FilledButton(
                    key: const Key('open-confirm'),
                    onPressed: () async {
                      lastResult = await confirm(
                        ctx,
                        title: '删除记录？',
                        message: '删除后余额会自动恢复。',
                        ok: '删除',
                      );
                    },
                    child: const Text('打开确认'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.byKey(const Key('open-confirm')));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget);
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.text('删除记录？'), findsOneWidget);
      expect(find.text('删除后余额会自动恢复。'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(lastResult, isFalse);

      await tester.tap(find.byKey(const Key('open-confirm')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(lastResult, isTrue);
    },
  );
}
