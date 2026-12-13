import 'package:drift/drift.dart'
    show BooleanExpressionOperators, Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/features/backup/post_restore_refresh.dart'
    show invalidateAllAfterDatabaseReplaceForContainer;
import 'package:tallyisle/features/common/tally_button.dart';
import 'package:tallyisle/features/common/tally_card.dart';
import 'package:tallyisle/features/records/record_labels.dart' show recordLabel;
import 'package:tallyisle/features/reimburse/reimburse_page.dart';
import 'package:tallyisle/features/reimburse/reimburse_providers.dart'
    show reimburseScopeAllBooksProvider, reimburseSelectedTagTokensProvider;
import 'package:tallyisle/features/stats/tag_stats_page.dart' show TagColorDot;

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<void> settle(WidgetTester tester, [int steps = 12]) async {
    for (var i = 0; i < steps; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<int> firstExpenseCategoryId(AppDatabase db, int bookId) async {
    final cats = await (db.select(
      db.recordCategories,
    )..where((c) => c.accountBookId.equals(bookId) & c.type.equals(0))).get();
    return cats.first.id;
  }

  testWidgets(
    'ReimbursePage renders empty state cleanly on 360x640 and routes quick-add actions to /record/new?type=3',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      final pushedRoutes = <String>[];
      final router = GoRouter(
        initialLocation: '/reimburse',
        routes: [
          GoRoute(path: '/reimburse', builder: (_, _) => const ReimbursePage()),
          GoRoute(
            path: '/record/new',
            builder: (context, state) {
              pushedRoutes.add(state.uri.toString());
              return Scaffold(appBar: AppBar(title: Text('新建:${state.uri}')));
            },
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await settle(tester);

      expect(find.text('报销管理'), findsOneWidget);
      final scopePill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('reimburse-scope-toggle')),
      );
      expect(scopePill.label, '日常账本');
      expect(scopePill.highlighted, isFalse);
      expect(find.text('日常账本'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥0.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-count')))
            .data,
        '0 笔',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-settled-total')))
            .data,
        '¥0.00',
      );
      expect(find.text('待报销 (0)'), findsOneWidget);
      expect(find.text('已报销 (0)'), findsOneWidget);
      expect(find.byKey(const Key('reimburse-empty-add')), findsNothing);
      expect(find.text('记一笔待报销支出'), findsNothing);
      expect(find.text('记账时选择「报销」类型，待报销支出会自动汇总到这里'), findsOneWidget);
      expect(
        find.widgetWithText(FloatingActionButton, '记一笔报销'),
        findsOneWidget,
      );
      expect(
        tester.widget(find.byKey(const Key('reimburse-add-btn'))),
        isA<FloatingActionButton>(),
      );
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byKey(const Key('reimburse-add-btn')),
        ),
        findsNothing,
      );

      // Settled empty state also omits duplicate CTA
      await tester.tap(find.byKey(const Key('reimburse-tab-settled')));
      await settle(tester);
      expect(find.byKey(const Key('reimburse-empty-add')), findsNothing);
      await tester.tap(find.byKey(const Key('reimburse-tab-pending')));
      await settle(tester);

      // Mobile FAB routes to /record/new?type=3
      await tester.tap(find.byKey(const Key('reimburse-add-btn')));
      await settle(tester);
      expect(pushedRoutes, equals(['/record/new?type=3']));

      router.pop();
      await settle(tester);

      // Desktop layout renders TallySoftButton('记一笔报销') in AppBar and hides mobile FAB
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp.router(routerConfig: router),
          ),
        ),
      );
      await settle(tester);

      expect(find.byType(FloatingActionButton), findsNothing);
      final desktopAddFinder = find.descendant(
        of: find.byType(AppBar),
        matching: find.byKey(const Key('reimburse-add-btn')),
      );
      expect(desktopAddFinder, findsOneWidget);
      expect(tester.widget(desktopAddFinder), isA<TallySoftButton>());
      expect(
        find.descendant(of: desktopAddFinder, matching: find.text('记一笔报销')),
        findsOneWidget,
      );

      await tester.tap(desktopAddFinder);
      await settle(tester);
      expect(
        pushedRoutes,
        equals(['/record/new?type=3', '/record/new?type=3']),
      );

      await tester.pumpWidget(const SizedBox());
      await settle(tester, 4);
    },
  );

  testWidgets(
    'ReimbursePage supports book scope toggle, partial reimbursement, over-reimbursement diff badge, and tap-through',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      final ledger = LedgerService(db);
      final catalog = CatalogService(db);

      final bankId = await ledger.createAsset(
        commandId: 'seed-bank',
        name: '招行储蓄卡',
        initial: Money.parse('1000.00'),
      );
      final book1CatId = await firstExpenseCategoryId(db, 1);

      final book2Id = await catalog.createBook(
        commandId: 'seed-book-2',
        name: '公司账本',
      );
      final book2CatId = await firstExpenseCategoryId(db, book2Id);

      final billAId = await ledger.saveRecord(
        commandId: 'seed-bill-a',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('100.00'),
          bookId: 1,
          recordTime: DateTime(2026, 11, 10, 10).millisecondsSinceEpoch,
          categoryId: book1CatId,
          fromAssetId: bankId,
          remark: '差旅机票',
        ),
      );
      final billBId = await ledger.saveRecord(
        commandId: 'seed-bill-b',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('50.00'),
          bookId: 1,
          recordTime: DateTime(2026, 11, 11, 12).millisecondsSinceEpoch,
          categoryId: book1CatId,
          fromAssetId: bankId,
          remark: '项目打车',
        ),
      );
      await ledger.saveRecord(
        commandId: 'seed-bill-c',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('80.00'),
          bookId: book2Id,
          recordTime: DateTime(2026, 11, 11, 15).millisecondsSinceEpoch,
          categoryId: book2CatId,
          fromAssetId: bankId,
          remark: '客户招待',
        ),
      );

      final tappedIds = <String>[];
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(home: ReimbursePage(onRecordTap: tappedIds.add)),
        ),
      );
      await settle(tester);

      // 1. Default scope = 当前账本 (Book 1): 100 + 50 = 150.00 across 2 bills
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥150.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-count')))
            .data,
        '2 笔',
      );
      expect(find.text('差旅机票'), findsOneWidget);
      expect(find.text('项目打车'), findsOneWidget);
      expect(find.text('客户招待'), findsNothing);

      // 2. Toggle scope -> 全部账本: 100 + 50 + 80 = 230.00 across 3 bills
      await tester.tap(find.byKey(const Key('reimburse-scope-toggle')));
      await settle(tester);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥230.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-count')))
            .data,
        '3 笔',
      );
      expect(find.text('客户招待'), findsOneWidget);
      expect(find.textContaining('公司账本'), findsOneWidget);

      // Toggle back to 当前账本
      await tester.tap(find.byKey(const Key('reimburse-scope-toggle')));
      await settle(tester);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥150.00',
      );

      // 3. Partial reimbursement on Bill A (100.00 -> reimburse 40.00)
      await tester.tap(find.byKey(Key('reimburse-action-$billAId')));
      await settle(tester);

      final amountField = find.byKey(const Key('reimburse-dialog-amount'));
      expect(tester.widget<TextField>(amountField).controller?.text, '100.00');
      expect(find.text('全额结清'), findsOneWidget);

      await tester.enterText(amountField, '40.00');
      await tester.pump();
      expect(find.text('报销后剩余待报 ¥60.00'), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('reimburse-dialog-remark')),
        '先报一部分',
      );
      await tester.tap(find.byKey(const Key('reimburse-dialog-confirm')));
      await settle(tester);

      // Bill A remains pending with 60.00 remaining and '已报 ¥40.00' chip!
      expect(find.text('已报 ¥40.00'), findsOneWidget);
      expect(find.text('待报 ¥60.00'), findsOneWidget);
      expect(find.text('垫付 ¥100.00'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥110.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-settled-total')))
            .data,
        '¥40.00',
      );

      // 4. Over-reimbursement on Bill B (50.00 -> reimburse 65.00, +15.00 diff)
      await tester.tap(find.byKey(Key('reimburse-action-$billBId')));
      await settle(tester);

      await tester.enterText(
        find.byKey(const Key('reimburse-dialog-amount')),
        '65.00',
      );
      await tester.pump();
      expect(find.text('超出垫付 +¥15.00'), findsOneWidget);

      await tester.tap(find.byKey(const Key('reimburse-dialog-confirm')));
      await settle(tester);

      // Pending now only has Bill A (remaining 60.00); settled has Bill B (65.00)
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥60.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-count')))
            .data,
        '1 笔',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-settled-total')))
            .data,
        '¥105.00',
      );
      expect(find.text('已报销 (1)'), findsOneWidget);

      // 5. Switch to Settled tab -> verify '已报销' & '+¥15.00 差额' badge & tap-through
      await tester.tap(find.byKey(const Key('reimburse-tab-settled')));
      await settle(tester);

      expect(find.text('项目打车'), findsOneWidget);
      expect(find.text('已报销'), findsOneWidget);
      expect(find.text('+¥15.00 差额'), findsOneWidget);
      expect(find.textContaining('1 笔收款'), findsOneWidget);

      await tester.tap(find.text('项目打车'));
      await settle(tester);
      expect(tappedIds, equals([billBId]));

      // Verify bank balance: 1000 - 100 - 50 - 80 + 40 + 65 = 875.00 (87500 minor)
      final bankAfter = await (db.select(
        db.assets,
      )..where((a) => a.id.equals(bankId))).getSingle();
      expect(bankAfter.balanceMinor, BigInt.from(87500));

      await tester.pumpWidget(const SizedBox());
      await settle(tester, 4);
    },
  );

  testWidgets(
    'ReimbursePage batch multi-select mode settles multiple bills accurately and updates receiving account balance',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      final ledger = LedgerService(db);
      final payCardId = await ledger.createAsset(
        commandId: 'seed-pay-card',
        name: '工行卡',
        initial: Money.parse('2000.00'),
      );
      final receiveAlipayId = await ledger.createAsset(
        commandId: 'seed-receive-alipay',
        name: '支付宝',
        initial: Money.parse('500.00'),
      );
      await (db.update(db.assets)..where((a) => a.id.equals(receiveAlipayId)))
          .write(const AssetsCompanion(isDefault: Value(true)));
      final catId = await firstExpenseCategoryId(db, 1);

      final id1 = await ledger.saveRecord(
        commandId: 'batch-b1',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('120.00'),
          bookId: 1,
          recordTime: DateTime(2026, 11, 8, 9).millisecondsSinceEpoch,
          categoryId: catId,
          fromAssetId: payCardId,
          remark: '高铁票',
        ),
      );
      final id2 = await ledger.saveRecord(
        commandId: 'batch-b2',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('45.50'),
          bookId: 1,
          recordTime: DateTime(2026, 11, 9, 10).millisecondsSinceEpoch,
          categoryId: catId,
          fromAssetId: payCardId,
          remark: '市内出租',
        ),
      );
      final id3 = await ledger.saveRecord(
        commandId: 'batch-b3',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('200.00'),
          bookId: 1,
          recordTime: DateTime(2026, 11, 10, 11).millisecondsSinceEpoch,
          categoryId: catId,
          fromAssetId: payCardId,
          remark: '会议酒店',
        ),
      );
      // Pre-reimburse 50.00 on id3 so its remainingMinor is 150.00
      await ledger.addReimbursement(
        commandId: 'pre-reimburse-id3',
        originId: id3,
        amount: Money.parse('50.00'),
        assetId: receiveAlipayId,
        recordTime: DateTime(2026, 11, 10, 18).millisecondsSinceEpoch,
      );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: ReimbursePage()),
        ),
      );
      await settle(tester);

      // Total pending = 120.00 + 45.50 + 150.00 = 315.50
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥315.50',
      );

      // Enter batch selection mode -> mobile FAB hides so it never overlaps batch bar
      expect(find.byKey(const Key('reimburse-add-btn')), findsOneWidget);
      await tester.tap(find.byKey(const Key('reimburse-batch-toggle')));
      await settle(tester);
      expect(find.byKey(const Key('reimburse-add-btn')), findsNothing);

      expect(find.byKey(Key('reimburse-select-$id1')), findsOneWidget);
      expect(find.byKey(Key('reimburse-select-$id2')), findsOneWidget);
      expect(find.byKey(Key('reimburse-select-$id3')), findsOneWidget);
      expect(find.text('已选 0 笔 · 合计 ¥0.00'), findsOneWidget);

      // Select id1 via checkbox, then tap '全选'
      await tester.tap(find.byKey(Key('reimburse-select-$id1')));
      await tester.pump();
      expect(find.text('已选 1 笔 · 合计 ¥120.00'), findsOneWidget);

      await tester.tap(find.text('全选'));
      await tester.pump();
      expect(find.text('已选 3 笔 · 合计 ¥315.50'), findsOneWidget);

      // Submit batch reimbursement -> opens _BatchReimburseSheet defaulting to '支付宝'
      await tester.tap(find.byKey(const Key('reimburse-batch-submit')));
      await settle(tester);

      expect(find.text('合并报销（3 笔）'), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('reimburse-batch-remark')),
        '11月集中报销',
      );
      await tester.tap(find.byKey(const Key('reimburse-batch-confirm')));
      await settle(tester);

      // All 3 bills are now settled!
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥0.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-count')))
            .data,
        '0 笔',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-settled-total')))
            .data,
        '¥365.50',
      );
      expect(find.text('已报销 (3)'), findsOneWidget);

      // Receiving account '支付宝': 500.00 + 50.00 (pre) + 315.50 (batch) = 865.50 (86550 minor)
      final alipayAfter = await (db.select(
        db.assets,
      )..where((a) => a.id.equals(receiveAlipayId))).getSingle();
      expect(alipayAfter.balanceMinor, BigInt.from(86550));

      await tester.pumpWidget(const SizedBox());
      await settle(tester, 4);
    },
  );

  testWidgets(
    'ReimbursePage filters out settled/debt accounts in picker, defaults tap-through to /record/:id, and reacts to receipt deletion',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      final ledger = LedgerService(db);
      final cashId = await ledger.createAsset(
        commandId: 'seed-cash',
        name: '日常现金',
        initial: Money.parse('200.00'),
      );
      final wechatId = await ledger.createAsset(
        commandId: 'seed-wechat',
        name: '微信零钱',
        initial: Money.parse('300.00'),
      );
      final settledCardId = await ledger.createAsset(
        commandId: 'seed-settled',
        name: '已销户旧卡',
        initial: Money.zero(),
      );
      await (db.update(db.assets)..where((a) => a.id.equals(settledCardId)))
          .write(const AssetsCompanion(status: Value(AssetStatus.settled)));
      await (db.into(db.assets)).insert(
        AssetsCompanion.insert(
          name: '张三借款',
          balanceMinor: BigInt.from(10000),
          type: AssetType.debt,
          subType: const Value(AssetType.debtLend),
          createDate: 1000,
          initMoneyMinor: BigInt.from(10000),
        ),
      );

      final catId = await firstExpenseCategoryId(db, 1);
      // Bill with empty remark should fall back to category name as title
      final billId = await ledger.saveRecord(
        commandId: 'seed-cat-fallback-bill',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('88.00'),
          bookId: 1,
          recordTime: DateTime(2026, 11, 12, 9).millisecondsSinceEpoch,
          categoryId: catId,
          fromAssetId: cashId,
        ),
      );

      final visitedDetailIds = <String>[];
      final router = GoRouter(
        initialLocation: '/reimburse',
        routes: [
          GoRoute(path: '/reimburse', builder: (_, _) => const ReimbursePage()),
          GoRoute(
            path: '/record/:id',
            builder: (_, state) {
              final id = state.pathParameters['id']!;
              visitedDetailIds.add(id);
              return Scaffold(appBar: AppBar(title: Text('详情:$id')));
            },
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await settle(tester);

      // Default tap-through when onRecordTap is null -> /record/:id
      await tester.tap(find.text('待报 ¥88.00'));
      await settle(tester);
      expect(visitedDetailIds, equals([billId]));

      router.pop();
      await settle(tester);

      // Open single reimburse dialog and switch receiving account to '微信零钱'
      await tester.tap(find.byKey(Key('reimburse-action-$billId')));
      await settle(tester);

      await tester.tap(find.byKey(const Key('reimburse-dialog-account')));
      await settle(tester);
      // Settled and debt accounts must NOT appear in receiving account options
      expect(find.text('已销户旧卡'), findsNothing);
      expect(find.text('张三借款'), findsNothing);
      expect(find.text('微信零钱'), findsWidgets);

      await tester.tap(find.text('微信零钱').last);
      await settle(tester);

      await tester.tap(find.byKey(const Key('reimburse-dialog-confirm')));
      await settle(tester);

      expect(find.text('待报销 (0)'), findsOneWidget);
      expect(find.text('已报销 (1)'), findsOneWidget);

      final wechatAfter = await (db.select(
        db.assets,
      )..where((a) => a.id.equals(wechatId))).getSingle();
      expect(wechatAfter.balanceMinor, BigInt.from(38800));

      // Delete the generated type=15 receipt -> bill reactively returns to 待报销 (1)!
      final receiptRow = await (db.select(
        db.records,
      )..where((r) => r.type.equals(RecordType.reimburseReceipt))).getSingle();
      await ledger.deleteRecord(
        commandId: 'del-receipt',
        recordId: receiptRow.recordId,
      );
      await settle(tester);

      expect(find.text('待报销 (1)'), findsOneWidget);
      expect(find.text('已报销 (0)'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥88.00',
      );

      await tester.pumpWidget(const SizedBox());
      await settle(tester, 4);
    },
  );

  testWidgets(
    'docs/modules/reimburse-center.md R1, R4: deducts refunds, converts foreign totals to CNY, blocks mixed-currency batch and settles same-currency USD',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      await CurrencyService(db).saveCurrency(
        commandId: 'seed-usd-reim',
        code: 'USD',
        name: '美元',
        symbol: r'$',
        price: '7.20',
      );

      final ledger = LedgerService(db);
      final cnyId = await ledger.createAsset(
        commandId: 'l4-cny',
        name: '人民币储蓄卡',
        initial: Money.parse('1000.00'),
      );
      final usdId = await ledger.createAsset(
        commandId: 'l4-usd',
        name: '美元卡',
        initial: Money.parse('500.00'),
        currency: 'USD',
      );
      final catId = await firstExpenseCategoryId(db, 1);

      // CNY bill: ¥100 origin, ¥30 refunded -> ¥70 pending
      final cnyBillId = await ledger.saveRecord(
        commandId: 'l4-bill-cny',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('100.00'),
          bookId: 1,
          recordTime: DateTime(2026, 11, 15, 10).millisecondsSinceEpoch,
          categoryId: catId,
          fromAssetId: cnyId,
          remark: '国内差旅',
        ),
      );
      await ledger.addRefund(
        commandId: 'l4-ref-cny',
        originId: cnyBillId,
        amount: Money.parse('30.00'),
        assetId: cnyId,
        recordTime: DateTime(2026, 11, 15, 11).millisecondsSinceEpoch,
      );

      // USD bill: $10 origin -> $10 pending (¥72.00 in CNY)
      final usdBillId = await ledger.saveRecord(
        commandId: 'l4-bill-usd',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('10.00'),
          bookId: 1,
          recordTime: DateTime(2026, 11, 16, 10).millisecondsSinceEpoch,
          categoryId: catId,
          fromAssetId: usdId,
          remark: '海外酒店',
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: ReimbursePage()),
        ),
      );
      await settle(tester);

      // Pending rows reflect refunded CNY (¥70.00) and USD ($10.00)
      expect(find.text('待报 ¥70.00'), findsOneWidget);
      expect(find.text(r'待报 $10.00'), findsOneWidget);

      // Top overview total converts both to CNY: ¥70 + ¥72 = ¥142.00
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥142.00',
      );

      // Enter batch mode, select BOTH CNY and USD -> submit shows mixed-currency warning
      await tester.tap(find.byKey(const Key('reimburse-batch-toggle')));
      await settle(tester, 6);
      await tester.tap(find.byKey(Key('reimburse-select-$cnyBillId')));
      await tester.tap(find.byKey(Key('reimburse-select-$usdBillId')));
      await settle(tester, 6);

      expect(find.textContaining('含多币种'), findsOneWidget);
      await tester.tap(find.byKey(const Key('reimburse-batch-submit')));
      await settle(tester, 6);
      expect(find.textContaining('请按单一币种分别合并报销'), findsOneWidget);

      // Dismiss SnackBar so bottom action bar is unobscured
      ScaffoldMessenger.of(
        tester.element(find.byType(ReimbursePage)),
      ).clearSnackBars();
      await settle(tester, 4);

      // Deselect CNY bill, batch reimburse USD bill -> only USD accounts offered
      await tester.tap(find.byKey(Key('reimburse-select-$cnyBillId')));
      await settle(tester, 6);
      await tester.tap(find.byKey(const Key('reimburse-batch-submit')));
      await settle(tester, 6);

      await tester.tap(find.byKey(const Key('reimburse-batch-account')));
      await settle(tester, 6);
      expect(find.text('美元卡'), findsWidgets);
      expect(find.text('人民币储蓄卡'), findsNothing);
      await tester.tap(find.text('美元卡').last);
      await settle(tester, 6);

      await tester.tap(find.byKey(const Key('reimburse-batch-confirm')));
      await settle(tester, 10);

      // Only CNY bill remains pending (¥70.00); USD bill is settled!
      expect(find.text('待报销 (1)'), findsOneWidget);
      expect(find.text('已报销 (1)'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥70.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-settled-total')))
            .data,
        '¥72.00',
      );

      await tester.pumpWidget(const SizedBox());
      await settle(tester, 4);
    },
  );

  testWidgets(
    'docs/modules/reimburse-center.md R5: tag/group/untagged filter syncs totals, #tag badges, empty states, and filtered batch select-all on 360x640',
    (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      final ledger = LedgerService(db);
      final catalog = CatalogService(db);

      final bankId = await ledger.createAsset(
        commandId: 'r5-bank',
        name: '招商储蓄卡',
        initial: Money.parse('2000.00'),
      );
      final catId = await firstExpenseCategoryId(db, 1);

      // Tag hierarchy: 差旅项目 (group) -> 上海出差, 酒店住宿; standalone: 客户招待, 闲置标签
      final tripGroupId = await catalog.createTag(
        commandId: 'r5-tag-group',
        name: '差旅项目',
        isGroup: true,
        color: '#1E88E5',
        sort: 1,
      );
      final shanghaiTagId = await catalog.createTag(
        commandId: 'r5-tag-sh',
        name: '上海出差',
        parentTagId: tripGroupId,
        color: '#00897B',
        sort: 2,
      );
      final hotelTagId = await catalog.createTag(
        commandId: 'r5-tag-hotel',
        name: '酒店住宿',
        parentTagId: tripGroupId,
        sort: 3,
      );
      final clientTagId = await catalog.createTag(
        commandId: 'r5-tag-client',
        name: '客户招待',
        color: '#FB8C00',
        sort: 4,
      );
      final unusedTagId = await catalog.createTag(
        commandId: 'r5-tag-unused',
        name: '闲置标签',
        sort: 5,
      );

      // Bill 1: Pending ¥100 carrying BOTH child tags of 差旅项目
      final bill1Id = await ledger.saveRecord(
        commandId: 'r5-b1',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('100.00'),
          bookId: 1,
          recordTime: DateTime(2026, 12, 5, 9).millisecondsSinceEpoch,
          categoryId: catId,
          fromAssetId: bankId,
          remark: '虹桥机票',
          tagIds: [shanghaiTagId, hotelTagId],
        ),
      );
      // Bill 2: Pending ¥60 carrying 酒店住宿
      final bill2Id = await ledger.saveRecord(
        commandId: 'r5-b2',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('60.00'),
          bookId: 1,
          recordTime: DateTime(2026, 12, 6, 10).millisecondsSinceEpoch,
          categoryId: catId,
          fromAssetId: bankId,
          remark: '陆家嘴酒店',
          tagIds: [hotelTagId],
        ),
      );
      // Bill 3: Settled ¥40 carrying 上海出差
      final bill3Id = await ledger.saveRecord(
        commandId: 'r5-b3',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('40.00'),
          bookId: 1,
          recordTime: DateTime(2026, 12, 4, 11).millisecondsSinceEpoch,
          categoryId: catId,
          fromAssetId: bankId,
          remark: '机场地铁',
          tagIds: [shanghaiTagId],
        ),
      );
      await ledger.addReimbursement(
        commandId: 'r5-b3-rec',
        originId: bill3Id,
        amount: Money.parse('40.00'),
        assetId: bankId,
        recordTime: DateTime(2026, 12, 4, 18).millisecondsSinceEpoch,
      );
      // Bill 4: Pending ¥80 carrying 客户招待
      final bill4Id = await ledger.saveRecord(
        commandId: 'r5-b4',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('80.00'),
          bookId: 1,
          recordTime: DateTime(2026, 12, 7, 12).millisecondsSinceEpoch,
          categoryId: catId,
          fromAssetId: bankId,
          remark: '商务晚宴',
          tagIds: [clientTagId],
        ),
      );
      // Bill 5: Pending ¥30 untagged
      await ledger.saveRecord(
        commandId: 'r5-b5',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('30.00'),
          bookId: 1,
          recordTime: DateTime(2026, 12, 8, 13).millisecondsSinceEpoch,
          categoryId: catId,
          fromAssetId: bankId,
          remark: '零散快递',
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: ReimbursePage()),
        ),
      );
      await settle(tester);

      // 1. Narrow screen 360dp top-bar dual pills: maxWidth == 94, no overflow
      expect(tester.takeException(), isNull);
      final tagPill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('reimburse-tag-filter-pill')),
      );
      final scopePill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('reimburse-scope-toggle')),
      );
      expect(tagPill.label, '全部标签');
      expect(tagPill.highlighted, isFalse);
      expect(tagPill.maxWidth, 94.0);
      expect(scopePill.maxWidth, 94.0);

      // Unfiltered totals: 100 + 60 + 80 + 30 = 270.00 (4 pending), 40.00 settled
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥270.00',
      );
      expect(find.text('待报销 (4)'), findsOneWidget);
      expect(find.text('已报销 (1)'), findsOneWidget);

      // Card #tag badges rendered on pending bills
      expect(find.text('#上海出差'), findsOneWidget);
      expect(find.text('#酒店住宿'), findsNWidgets(2));
      expect(find.text('#客户招待'), findsOneWidget);

      // Settled tab also renders #tag badge
      await tester.tap(find.byKey(const Key('reimburse-tab-settled')));
      await settle(tester);
      expect(find.text('机场地铁'), findsOneWidget);
      expect(find.text('#上海出差'), findsOneWidget);
      await tester.tap(find.byKey(const Key('reimburse-tab-pending')));
      await settle(tester);

      // 2. Open tag filter sheet -> verify prioritized ordering, counts & TagColorDot
      await tester.tap(find.byKey(const Key('reimburse-tag-filter-pill')));
      await settle(tester);
      expect(find.text('按标签 / 项目筛选'), findsOneWidget);
      expect(find.byType(TagColorDot), findsWidgets);

      final untaggedY = tester
          .getTopLeft(find.byKey(const Key('reimburse-tag-opt-untagged')))
          .dy;
      final groupY = tester
          .getTopLeft(find.byKey(Key('reimburse-tag-opt-$tripGroupId')))
          .dy;
      final unusedY = tester
          .getTopLeft(find.byKey(Key('reimburse-tag-opt-$unusedTagId')))
          .dy;
      expect(untaggedY, lessThan(groupY));
      expect(groupY, lessThan(unusedY));
      // Parent group deduplicated count: 2 pending (bill1 + bill2) & 1 settled (bill3)
      expect(find.text('待报 2 笔 · 已报 1 笔'), findsOneWidget);

      // Select parent tag group '差旅项目' -> expands to 上海出差 + 酒店住宿
      await tester.tap(find.byKey(Key('reimburse-tag-opt-$tripGroupId')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await settle(tester);

      final pillAfterGroup = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('reimburse-tag-filter-pill')),
      );
      expect(pillAfterGroup.label, '#差旅项目');
      expect(pillAfterGroup.highlighted, isTrue);
      // Totals sync to 100 + 60 = 160.00 (2 pending), 40.00 (1 settled)
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥160.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-count')))
            .data,
        '2 笔',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-settled-total')))
            .data,
        '¥40.00',
      );
      expect(find.text('虹桥机票'), findsOneWidget);
      expect(find.text('陆家嘴酒店'), findsOneWidget);
      expect(find.text('商务晚宴'), findsNothing);
      expect(find.text('零散快递'), findsNothing);

      // 3. Batch mode + 全选 only selects filtered 2 bills (¥160.00), then changing
      // tag filter to 客户招待 prunes stale selection!
      await tester.tap(find.byKey(const Key('reimburse-batch-toggle')));
      await settle(tester, 6);
      await tester.tap(find.byKey(const Key('reimburse-batch-select-all')));
      await tester.pump();
      expect(find.text('已选 2 笔 · 合计 ¥160.00'), findsOneWidget);

      // Switch tag filter to 客户招待 while in batch mode -> stale bill1/bill2 pruned
      await tester.tap(find.byKey(const Key('reimburse-tag-filter-pill')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('tally-multiselect-clear-btn')));
      await tester.pump();
      await tester.tap(find.byKey(Key('reimburse-tag-opt-$clientTagId')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await settle(tester);

      expect(find.text('已选 0 笔 · 合计 ¥0.00'), findsOneWidget);
      expect(find.byKey(Key('reimburse-select-$bill4Id')), findsOneWidget);
      expect(find.byKey(Key('reimburse-select-$bill1Id')), findsNothing);
      expect(find.byKey(Key('reimburse-select-$bill2Id')), findsNothing);

      // Select all under 客户招待 (1 bill, ¥80.00) and batch reimburse it!
      await tester.tap(find.byKey(const Key('reimburse-batch-select-all')));
      await tester.pump();
      expect(find.text('已选 1 笔 · 合计 ¥80.00'), findsOneWidget);
      await tester.tap(find.byKey(const Key('reimburse-batch-submit')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('reimburse-batch-confirm')));
      await settle(tester);

      // Now 客户招待 has 0 pending -> contextual empty state appears!
      expect(find.text('当前标签筛选下暂无待报销账单'), findsOneWidget);
      expect(find.text('待报销 (0)'), findsOneWidget);
      expect(find.text('已报销 (1)'), findsOneWidget);

      // 4. Filter by '无标签' -> shows only 零散快递 (¥30.00), settled tab shows contextual empty state
      await tester.tap(find.byKey(const Key('reimburse-tag-filter-pill')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('tally-multiselect-clear-btn')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('reimburse-tag-opt-untagged')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await settle(tester);

      final untaggedPill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('reimburse-tag-filter-pill')),
      );
      expect(untaggedPill.label, '无标签');
      expect(untaggedPill.highlighted, isTrue);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reimburse-pending-total')))
            .data,
        '¥30.00',
      );
      expect(find.text('零散快递'), findsOneWidget);

      await tester.tap(find.byKey(const Key('reimburse-tab-settled')));
      await settle(tester);
      expect(find.text('当前标签筛选下暂无已报销账单'), findsOneWidget);

      // 5. Multi-select (>= 2 tokens) -> pill displays '2 个标签'
      await tester.tap(find.byKey(const Key('reimburse-tag-filter-pill')));
      await settle(tester);
      await tester.tap(find.byKey(Key('reimburse-tag-opt-$shanghaiTagId')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await settle(tester);

      final multiPill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('reimburse-tag-filter-pill')),
      );
      expect(multiPill.label, '2 个标签');
      expect(multiPill.highlighted, isTrue);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      await settle(tester, 4);
    },
  );

  testWidgets(
    'docs/modules/reimburse-center.md R5: desktop 1280x800 renders wider dual pills and centered tag filter dialog cleanly',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      final catalog = CatalogService(db);
      final tagId = await catalog.createTag(
        commandId: 'r5-desktop-tag',
        name: '季度会议',
        color: '#8E24AA',
      );
      final ledger = LedgerService(db);
      final catId = await firstExpenseCategoryId(db, 1);
      await ledger.saveRecord(
        commandId: 'r5-desktop-bill',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('220.00'),
          bookId: 1,
          recordTime: DateTime(2026, 12, 9, 14).millisecondsSinceEpoch,
          categoryId: catId,
          remark: '会场租用',
          tagIds: [tagId],
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp(home: ReimbursePage()),
          ),
        ),
      );
      await settle(tester);

      final tagPill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('reimburse-tag-filter-pill')),
      );
      final scopePill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('reimburse-scope-toggle')),
      );
      expect(tagPill.maxWidth, 148.0);
      expect(scopePill.maxWidth, 148.0);
      expect(find.text('#季度会议'), findsOneWidget);

      await tester.tap(find.byKey(const Key('reimburse-tag-filter-pill')));
      await settle(tester);
      expect(find.byType(Dialog), findsOneWidget);
      expect(find.text('按标签 / 项目筛选'), findsOneWidget);
      expect(find.text('待报 1 笔'), findsOneWidget);

      await tester.tap(find.byKey(Key('reimburse-tag-opt-$tagId')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await settle(tester);

      expect(
        tester
            .widget<TallyTopBarPill>(
              find.byKey(const Key('reimburse-tag-filter-pill')),
            )
            .label,
        '#季度会议',
      );
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      await settle(tester, 4);
    },
  );

  test(
    'post-restore refresh clears reimburse tag filter tokens & legacy type=4 recordLabel falls back to assetId',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );
      addTearDown(container.dispose);

      container.read(reimburseScopeAllBooksProvider.notifier).setAllBooks(true);
      container.read(reimburseSelectedTagTokensProvider.notifier).setTokens(
        const <String>{'stale-tag-1', '__untagged__'},
      );
      expect(container.read(reimburseScopeAllBooksProvider), isTrue);
      expect(
        container.read(reimburseSelectedTagTokensProvider),
        containsAll(<String>['stale-tag-1', '__untagged__']),
      );

      await invalidateAllAfterDatabaseReplaceForContainer(
        container,
        syncPlatformWidgets: false,
      );

      expect(container.read(reimburseScopeAllBooksProvider), isFalse);
      expect(container.read(reimburseSelectedTagTokensProvider), isEmpty);

      final usdVaultId = await LedgerService(db).createAsset(
        commandId: 'seed-legacy-adj-usd',
        name: '美元金库',
        initial: Money.parse('100.00'),
        currency: 'USD',
      );
      final usdVault = await (db.select(
        db.assets,
      )..where((a) => a.id.equals(usdVaultId))).getSingle();
      final legacyAdjust = LedgerRecord(
        recordId: 'legacy-adj-1',
        type: RecordType.balanceAdjust,
        subType: RecordDirection.none,
        moneyMinor: BigInt.from(-2550),
        remark: '历史迁移平账',
        recordTime: 1700000000000,
        recordCatId: noRef,
        assetId: usdVaultId,
        fromAssetId: noRef,
        toAssetId: noRef,
        accountBookId: 1,
        excludeBudget: false,
        excludeExIn: false,
        platformId: noRef,
        periodId: noRef,
        createDate: 1700000000000,
      );
      final listLabel = recordLabel(
        legacyAdjust,
        const <RecordCategory>[],
        <Asset>[usdVault],
      );
      expect(listLabel.title, '余额调整');
      expect(listLabel.subtitle, '美元金库 · 历史迁移平账');
      expect(listLabel.amount, '-USD 25.50');

      final flowLabel = recordLabel(
        legacyAdjust,
        const <RecordCategory>[],
        <Asset>[usdVault],
        omitRedundantAssetId: usdVaultId,
      );
      expect(flowLabel.subtitle, '历史迁移平账');
    },
  );
}
