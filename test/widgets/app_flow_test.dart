import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/features/attachments/bill_images_page.dart';
import 'package:tallyisle/features/common/tally_button.dart';
import 'package:tallyisle/features/common/tally_card.dart';
import 'package:tallyisle/features/home/home_page.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  testWidgets('add account, record an expense, see home totals', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    await tester.pumpWidget(
      ProviderScope(
        retry: (_, _) => null,
        overrides: [databaseProvider.overrideWith((ref) async => db)],
        child: const TallyIsleApp(),
      ),
    );
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
    }

    await settle();
    expect(find.text('日常账本'), findsOneWidget);
    expect(find.text('本期暂无账单'), findsOneWidget);

    // Add an account.
    await tester.tap(find.text('资产'));
    await settle();
    await tester.tap(find.byKey(const Key('add-asset')));
    await settle();
    await tester.enterText(find.byKey(const Key('asset-name')), '现金');
    await tester.enterText(find.byKey(const Key('asset-balance')), '1000');
    await tester.tap(find.byKey(const Key('asset-save')));
    await settle();
    expect(find.byKey(const Key('asset-现金')), findsOneWidget);
    expect(find.text('1000.00'), findsWidgets);

    // Record an expense from the home page.
    await tester.tap(find.text('明细'));
    await settle();
    await tester.tap(find.byKey(const Key('add-record')));
    await settle();
    await tester.enterText(find.byKey(const Key('amount')), '85.5');
    await tester.tap(find.byKey(const Key('cat-餐饮')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('asset')));
    await settle();
    await tester.tap(find.text('现金').last);
    await settle();
    await tester.tap(find.byKey(const Key('save')));
    await settle();

    expect(find.byKey(const Key('sum-expense')), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('sum-expense'))).data,
      '85.50',
    );
    expect(find.text('-85.50'), findsNWidgets(2)); // balance + list row

    await tester.tap(find.text('资产'));
    await settle();
    expect(find.text('914.50'), findsWidgets);

    // Dispose the tree so drift stream queries are cancelled. The in-memory
    // database is not closed here: closing it inside the fake-async test zone
    // never completes; it is released with the test isolate.
    await tester.pumpWidget(const SizedBox());
    await settle();
    await tester.pump(const Duration(seconds: 1)); // drift stream-close timers
  });

  testWidgets(
    'HomePendingDraftsBanner is whole-card tappable without inner button, and BillImagesPage uses TallyTopBarPill',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final pushed = <String>[];
      final router = GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(
            path: '/',
            builder: (_, _) => const Scaffold(
              body: Column(
                children: [
                  HomePendingDraftsBanner(draftCount: 2),
                  TallyTopBarPill(
                    key: Key('long-pill'),
                    label: '这是一个非常非常非常长的自定义账本名称用于测试截断',
                    onTap: _noop,
                  ),
                ],
              ),
            ),
          ),
          GoRoute(
            path: '/automation/auto-bill',
            builder: (_, state) {
              pushed.add(state.uri.toString());
              return const Scaffold(body: Text('DRAFTS_DEST'));
            },
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(MaterialApp.router(routerConfig: router));
      await tester.pumpAndSettle();

      expect(find.text('有 2 笔智能识别账单待确认'), findsOneWidget);
      expect(find.text('去核对'), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const Key('home_pending_drafts_banner')),
          matching: find.byType(TallySoftButton),
        ),
        findsNothing,
      );
      expect(tester.getSize(find.byKey(const Key('long-pill'))).width, 148.0);

      await tester.tap(find.byKey(const Key('home_pending_drafts_action')));
      await tester.pumpAndSettle();
      expect(pushed, ['/automation/auto-bill?tab=drafts']);
      expect(find.text('DRAFTS_DEST'), findsOneWidget);

      final db = AppDatabase(NativeDatabase.memory());
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: BillImagesPage()),
        ),
      );
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      final filterPillFinder = find.byKey(const Key('bill-images-book-filter'));
      expect(filterPillFinder, findsOneWidget);
      final initialPill = tester.widget<TallyTopBarPill>(filterPillFinder);
      expect(initialPill.label, '全部账本');
      expect(initialPill.highlighted, isTrue);

      await tester.tap(filterPillFinder);
      await tester.pump();
      final toggledPill = tester.widget<TallyTopBarPill>(filterPillFinder);
      expect(toggledPill.label, '日常账本');
      expect(toggledPill.highlighted, isFalse);

      await tester.pumpWidget(const SizedBox());
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pump(const Duration(seconds: 1));
    },
  );
}

void _noop() {}
