import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart' show defaultBookId;
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/features/records/record_datetime_dialog.dart';
import 'package:tallyisle/features/records/record_detail_page.dart';
import 'package:tallyisle/features/records/record_editor_page.dart';

Future<void> _settle(WidgetTester tester, [int ticks = 8]) async {
  for (var i = 0; i < ticks; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

(AppDatabase, Future<void> Function()) _openTestDb(WidgetTester tester) {
  final db = AppDatabase(NativeDatabase.memory());
  var closed = false;
  Future<void> closeCleanly() async {
    if (closed) return;
    closed = true;
    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, 4);
    await tester.pump(const Duration(seconds: 1));
    await tester.runAsync(db.close);
  }

  addTearDown(() async {
    if (!closed) {
      closed = true;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    }
  });
  return (db, closeCleanly);
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('Refund/Settle Single-Layer Panel & Editor Adaptive Sheets', () {
    testWidgets(
      'mobile refund panel opens as BottomSheet, switches in-place to EmbeddedRecordDateTimePicker (zero stacked Dialog, constant width), updates time, and offsets origin bill',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() async {
          tester.view.reset();
          await tester.binding.setSurfaceSize(null);
        });

        final (db, closeCleanly) = _openTestDb(tester);
        late String expId;
        late int walletId;

        await tester.runAsync(() async {
          await db.select(db.accountBooks).get();
          final ledger = LedgerService(db);
          walletId = await ledger.createAsset(
            commandId: 'seed-refund-wallet',
            name: '储蓄卡',
            initial: Money.parse('1000.00'),
          );
          final cats = await (db.select(
            db.recordCategories,
          )..where((t) => t.accountBookId.equals(defaultBookId))).get();
          final foodCat = cats.firstWhere((c) => c.name == '餐饮');
          final now = DateTime.now();
          expId = await ledger.saveRecord(
            commandId: 'seed-refund-origin',
            draft: RecordDraft(
              type: RecordType.expense,
              money: Money.parse('120.00'),
              bookId: defaultBookId,
              categoryId: foodCat.id,
              assetId: walletId,
              recordTime: DateTime(
                now.year,
                now.month,
                20,
                12,
                0,
              ).millisecondsSinceEpoch,
              remark: '原始外卖订单',
            ),
          );
        });

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: MaterialApp(home: RecordDetailPage(recordId: expId)),
          ),
        );
        await _settle(tester);
        expect(tester.takeException(), isNull);

        await tester.scrollUntilVisible(
          find.byKey(const Key('add-refund')),
          180,
          scrollable: find.byType(Scrollable).first,
        );
        await _settle(tester, 2);

        // 1. Tap refund -> single-layer BottomSheet (zero Dialog)
        await tester.tap(find.byKey(const Key('add-refund')));
        await _settle(tester, 4);
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.byType(Dialog), findsNothing);
        expect(find.byKey(const Key('link-adaptive-panel')), findsOneWidget);

        final panelWidthBefore = tester
            .getSize(find.byKey(const Key('link-adaptive-panel')))
            .width;

        // 2. Tap link-datetime-tile -> switches IN-PLACE inside the SAME BottomSheet!
        await tester.tap(find.byKey(const Key('link-datetime-tile')));
        await _settle(tester, 4);
        expect(find.byType(Dialog), findsNothing);
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.byType(EmbeddedRecordDateTimePicker), findsOneWidget);
        expect(find.byKey(const Key('link-amount')), findsNothing);
        expect(
          tester.getSize(find.byKey(const Key('link-adaptive-panel'))).width,
          closeTo(panelWidthBefore, 0.5),
        );

        // Pick day 5, switch to time mode, pick 14:25, confirm -> back to form!
        await tester.tap(find.byKey(const Key('datetime-day-5')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('datetime-switch-mode-btn')));
        await _settle(tester, 3);
        final hourWheel = tester.widget<ListWheelScrollView>(
          find.byKey(const Key('datetime-wheel-hour')),
        );
        final minuteWheel = tester.widget<ListWheelScrollView>(
          find.byKey(const Key('datetime-wheel-minute')),
        );
        (hourWheel.controller! as FixedExtentScrollController).jumpToItem(14);
        (minuteWheel.controller! as FixedExtentScrollController).jumpToItem(25);
        await _settle(tester, 3);

        await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
        await _settle(tester, 4);
        expect(find.byType(EmbeddedRecordDateTimePicker), findsNothing);
        expect(find.byKey(const Key('link-amount')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const Key('link-datetime-tile')),
            matching: find.textContaining('-05 14:25'),
          ),
          findsOneWidget,
        );

        // 3. Re-enter time picker, change day to 8, tap Back -> preserves day 5 14:25!
        await tester.tap(find.byKey(const Key('link-datetime-tile')));
        await _settle(tester, 3);
        await tester.tap(find.byKey(const Key('datetime-day-8')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('datetime-back-btn')));
        await _settle(tester, 3);
        expect(
          find.descendant(
            of: find.byKey(const Key('link-datetime-tile')),
            matching: find.textContaining('-05 14:25'),
          ),
          findsOneWidget,
        );

        // 4. Enter amount 50.00 + remark and save -> offsets origin bill & updates wallet!
        await tester.enterText(find.byKey(const Key('link-amount')), '50.00');
        await tester.enterText(find.byKey(const Key('link-remark')), '餐损退款');
        await tester.tap(find.byKey(const Key('link-save')));
        await _settle(tester);

        expect(find.byType(BottomSheet), findsNothing);
        expect(find.byKey(const Key('refunded')), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(const Key('refunded'))).data,
          '50.00',
        );

        final refundRows = await tester.runAsync(
          () => (db.select(
            db.records,
          )..where((t) => t.remark.equals('餐损退款'))).get(),
        );
        expect(refundRows, hasLength(1));
        final savedRefund = refundRows!.single;
        expect(savedRefund.moneyMinor, BigInt.from(-5000));
        final refundDt = DateTime.fromMillisecondsSinceEpoch(
          savedRefund.recordTime,
        );
        expect(refundDt.day, 5);
        expect(refundDt.hour, 14);
        expect(refundDt.minute, 25);

        final walletAfter = await tester.runAsync(
          () => (db.select(
            db.assets,
          )..where((t) => t.id.equals(walletId))).getSingle(),
        );
        expect(walletAfter!.balanceMinor, BigInt.from(93000));

        await closeCleanly();
      },
    );

    testWidgets(
      'desktop settle-advance panel uses single centered Dialog and switches in-place to EmbeddedRecordDateTimePicker with zero second Dialog and constant width',
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        addTearDown(() async {
          tester.view.reset();
          await tester.binding.setSurfaceSize(null);
        });

        final (db, closeCleanly) = _openTestDb(tester);
        late String advId;
        late int walletId;

        await tester.runAsync(() async {
          await db.select(db.accountBooks).get();
          final ledger = LedgerService(db);
          walletId = await ledger.createAsset(
            commandId: 'seed-adv-wallet',
            name: '工行储蓄',
            initial: Money.parse('2000.00'),
          );
          final cats = await (db.select(
            db.recordCategories,
          )..where((t) => t.accountBookId.equals(defaultBookId))).get();
          final foodCat = cats.firstWhere((c) => c.name == '餐饮');
          advId = await ledger.saveRecord(
            commandId: 'seed-adv-origin',
            draft: RecordDraft(
              type: RecordType.advanceExpense,
              money: Money.parse('200.00'),
              bookId: defaultBookId,
              categoryId: foodCat.id,
              assetId: walletId,
              recordTime: DateTime(2026, 11, 10, 10, 0).millisecondsSinceEpoch,
              remark: '预支订金',
            ),
          );
        });

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: MaterialApp(home: RecordDetailPage(recordId: advId)),
          ),
        );
        await _settle(tester);

        await tester.scrollUntilVisible(
          find.byKey(const Key('settle-advance')),
          180,
          scrollable: find.byType(Scrollable).first,
        );
        await _settle(tester, 2);

        await tester.tap(find.byKey(const Key('settle-advance')));
        await _settle(tester, 4);
        expect(find.byType(Dialog), findsOneWidget);
        expect(find.byType(BottomSheet), findsNothing);

        final widthBefore = tester
            .getSize(find.byKey(const Key('settle-adaptive-panel')))
            .width;

        await tester.tap(find.byKey(const Key('settle-datetime-tile')));
        await _settle(tester, 4);
        expect(find.byType(Dialog), findsOneWidget);
        expect(find.byType(EmbeddedRecordDateTimePicker), findsOneWidget);
        expect(
          tester.getSize(find.byKey(const Key('settle-adaptive-panel'))).width,
          closeTo(widthBefore, 0.5),
        );

        await tester.tap(find.byKey(const Key('datetime-day-12')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
        await _settle(tester, 4);
        expect(find.byType(EmbeddedRecordDateTimePicker), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(const Key('settle-datetime-tile')),
            matching: find.textContaining('-12 '),
          ),
          findsOneWidget,
        );

        await tester.enterText(find.byKey(const Key('settle-remark')), '尾款结清');
        await tester.tap(find.byKey(const Key('settle-save')));
        await _settle(tester);

        final settledRows = await tester.runAsync(
          () => (db.select(
            db.records,
          )..where((t) => t.remark.equals('尾款结清'))).get(),
        );
        expect(settledRows, hasLength(1));
        expect(
          DateTime.fromMillisecondsSinceEpoch(
            settledRows!.single.recordTime,
          ).day,
          12,
        );

        await closeCleanly();
      },
    );

    testWidgets(
      'mobile RecordEditorPage opens discount, location, and zero-amount confirm as BottomSheets (zero Dialog)',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() async {
          tester.view.reset();
          await tester.binding.setSurfaceSize(null);
        });

        final (db, closeCleanly) = _openTestDb(tester);
        await tester.runAsync(() => db.select(db.accountBooks).get());

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: const MaterialApp(home: RecordEditorPage()),
          ),
        );
        await _settle(tester);
        expect(tester.takeException(), isNull);

        // 1. Discount -> BottomSheet
        final pillScrollable = find.descendant(
          of: find.byKey(const Key('editor-pill-toolbar')),
          matching: find.byType(Scrollable),
        );
        await tester.scrollUntilVisible(
          find.byKey(const Key('editor-discount-pill')),
          80,
          scrollable: pillScrollable,
        );
        await tester.tap(find.byKey(const Key('editor-discount-pill')));
        await _settle(tester, 4);
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.byType(Dialog), findsNothing);
        await tester.enterText(find.byKey(const Key('discount')), '5.00');
        await tester.tap(find.byKey(const Key('discount-confirm-btn')));
        await _settle(tester, 4);
        expect(find.text('优惠 ¥5.00'), findsOneWidget);

        // Clear discount so 0.00 check is clean
        await tester.scrollUntilVisible(
          find.byKey(const Key('editor-discount-pill')),
          80,
          scrollable: pillScrollable,
        );
        await tester.tap(find.byKey(const Key('editor-discount-pill')));
        await _settle(tester, 4);
        await tester.tap(find.byKey(const Key('discount-clear-btn')));
        await _settle(tester, 4);

        // 2. Location -> BottomSheet
        await tester.scrollUntilVisible(
          find.byKey(const Key('record-location-tile')),
          100,
          scrollable: pillScrollable,
        );
        await tester.tap(find.byKey(const Key('record-location-tile')));
        await _settle(tester, 4);
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.byType(Dialog), findsNothing);
        await tester.enterText(
          find.byKey(const Key('loc-simple-name')),
          '人民广场',
        );
        await tester.tap(find.byKey(const Key('loc-save-btn')));
        await _settle(tester, 4);
        expect(find.text('人民广场'), findsOneWidget);

        // 3. 0.00 amount save confirmation -> BottomSheet
        await tester.tap(find.byKey(const Key('cat-餐饮')));
        await _settle(tester, 2);
        await tester.tap(find.byKey(const Key('save')));
        await _settle(tester, 4);
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.byType(Dialog), findsNothing);
        expect(find.text('金额为 0'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await _settle(tester, 3);

        await closeCleanly();
      },
    );
  });
}
