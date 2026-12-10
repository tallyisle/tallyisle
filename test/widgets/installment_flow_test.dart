import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/installment/installment_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/installment_rules.dart';
import 'package:tallyisle/features/common/catalog_icons.dart';
import 'package:tallyisle/features/common/tally_account_picker.dart';
import 'package:tallyisle/features/common/tally_card.dart';
import 'package:tallyisle/features/common/tally_form_fields.dart';
import 'package:tallyisle/features/installment/installment_detail_page.dart';
import 'package:tallyisle/features/installment/installment_editor_page.dart';
import 'package:tallyisle/features/installment/installment_page.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Widget buildApp(Widget child, AppDatabase db) => ProviderScope(
    retry: (_, _) => null,
    overrides: [databaseProvider.overrideWith((ref) async => db)],
    child: MaterialApp(home: child),
  );

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> unmountApp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
    await tester.pump(const Duration(seconds: 1));
  }

  Future<AppDatabase> openTestDb(WidgetTester tester) async {
    late final AppDatabase db;
    await tester.runAsync(() async {
      db = AppDatabase(NativeDatabase.memory());
    });
    addTearDown(() async {
      await tester.runAsync(db.close);
    });
    return db;
  }

  testWidgets(
    'InstallmentPage full flow: create on credit card, post period 1, record link, edit metadata, early settle with fee waiver, finished tab & rollback delete',
    (tester) async {
      tester.view.physicalSize = const Size(900, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final db = await openTestDb(tester);
      late final int cardId;
      await tester.runAsync(() async {
        final creditInfo =
            (CreditInfo()
                  ..billDay = 10
                  ..repaymentDay = 28)
                .encode();
        cardId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '招商信用卡',
                type: AssetType.credit,
                balanceMinor: BigInt.zero,
                initMoneyMinor: BigInt.from(3000000),
                creditInfo: Value(creditInfo),
                createDate: db.nowMs(),
              ),
            );
      });

      String? tappedRecordId;
      await tester.pumpWidget(
        buildApp(
          InstallmentPage(
            autoCatchUpOnOpen: false,
            onRecordTap: (recordId) => tappedRecordId = recordId,
          ),
          db,
        ),
      );
      await settle(tester);

      expect(find.byKey(const Key('installment_page')), findsOneWidget);
      expect(find.byKey(const Key('installment_empty_active')), findsOneWidget);

      // 1. Open Create Installment page
      await tester.tap(find.byKey(const Key('add_installment_fab')));
      await settle(tester);
      expect(find.byKey(const Key('installment_editor_page')), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('installment_name_input')),
        'MacBook分期',
      );
      await tester.enterText(
        find.byKey(const Key('installment_principal_input')),
        '1200.00',
      );
      await tester.enterText(
        find.byKey(const Key('installment_periods_input')),
        '3',
      );
      await tester.enterText(
        find.byKey(const Key('installment_charge_input')),
        '60.00',
      );
      await tester.pump();

      final editorScrollable = find
          .descendant(
            of: find.byKey(const Key('installment_editor_page')),
            matching: find.byType(Scrollable),
          )
          .first;

      // Initial create state: account, start date & category start unselected with zero icons
      final assetDropdownFinder = find.byKey(
        const Key('installment_asset_dropdown'),
      );
      final startDateFinder = find.byKey(
        const Key('installment_start_date_tile'),
      );
      final categoryDropdownFinder = find.byKey(
        const Key('installment_category_dropdown'),
      );
      await tester.scrollUntilVisible(
        startDateFinder,
        220,
        scrollable: editorScrollable,
      );
      await settle(tester);
      expect(
        tester.widget<TallyAccountSelectField>(assetDropdownFinder).value,
        isNull,
      );
      expect(find.text('请选择扣款账户'), findsOneWidget);
      expect(
        find.descendant(
          of: assetDropdownFinder,
          matching: find.byType(AssetIconAvatar),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: assetDropdownFinder,
          matching: find.byIcon(Icons.account_balance_wallet_outlined),
        ),
        findsNothing,
      );
      expect(
        tester.widget<TallyDateFormField>(startDateFinder).valueText,
        isNull,
      );
      expect(find.text('请选择首期入账日期'), findsOneWidget);
      expect(find.byIcon(Icons.event), findsNothing);
      expect(
        find.byKey(const Key('installment_catchup_now_switch')),
        findsNothing,
      );
      expect(find.byKey(const Key('installment_preview_card')), findsNothing);

      // Validation: saving without account prompts '请选择扣款账户'
      await tester.tap(find.byKey(const Key('save_installment_button')));
      await settle(tester);
      expect(find.text('请选择扣款账户'), findsWidgets);

      // Select credit card -> AssetIconAvatar appears inside closed field
      await tester.ensureVisible(assetDropdownFinder);
      await settle(tester);
      await tester.tap(assetDropdownFinder);
      await settle(tester);
      await tester.tap(find.text('招商信用卡').last);
      await settle(tester);
      expect(
        find.descendant(
          of: assetDropdownFinder,
          matching: find.byType(AssetIconAvatar),
        ),
        findsOneWidget,
      );

      // Validation: saving without start date prompts '请选择首期入账日期'
      await tester.tap(find.byKey(const Key('save_installment_button')));
      await settle(tester);
      expect(find.text('请选择首期入账日期'), findsWidgets);

      // Pick start date -> catchup switch & schedule preview activate
      await tester.scrollUntilVisible(
        startDateFinder,
        220,
        scrollable: editorScrollable,
      );
      await settle(tester);
      await tester.tap(startDateFinder);
      await settle(tester);
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);
      expect(
        tester.widget<TallyDateFormField>(startDateFinder).valueText,
        isNotNull,
      );
      expect(
        find.byKey(const Key('installment_catchup_now_switch')),
        findsOneWidget,
      );

      // Category field: unselected shows zero icon; selected shows CategoryIconAvatar
      await tester.scrollUntilVisible(
        categoryDropdownFinder,
        220,
        scrollable: editorScrollable,
      );
      await settle(tester);
      expect(
        find.descendant(
          of: categoryDropdownFinder,
          matching: find.byType(CategoryIconAvatar),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: categoryDropdownFinder,
          matching: find.byIcon(Icons.remove_circle_outline_rounded),
        ),
        findsNothing,
      );
      await tester.tap(categoryDropdownFinder);
      await settle(tester);
      await tester.tap(find.text('餐饮').last);
      await settle(tester);
      expect(
        find.descendant(
          of: categoryDropdownFinder,
          matching: find.byType(CategoryIconAvatar),
        ),
        findsOneWidget,
      );
      await tester.tap(categoryDropdownFinder);
      await settle(tester);
      await tester.tap(find.text('不选分类（账单分期）').last);
      await settle(tester);
      expect(
        find.descendant(
          of: categoryDropdownFinder,
          matching: find.byType(CategoryIconAvatar),
        ),
        findsNothing,
      );

      // Enable uncredited fee counting on credit card (`ci = true`)
      await tester.scrollUntilVisible(
        find.byKey(const Key('installment_ci_switch')),
        220,
        scrollable: editorScrollable,
      );
      await tester.ensureVisible(
        find.byKey(const Key('installment_ci_switch')),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('installment_ci_switch')));
      await tester.pump();

      // Schedule preview card shows exact 420.00 per period & 1260.00 total
      await tester.scrollUntilVisible(
        find.byKey(const Key('installment_preview_card')),
        220,
        scrollable: editorScrollable,
      );
      expect(find.byKey(const Key('installment_preview_card')), findsOneWidget);
      expect(find.textContaining('合计应还 ¥1260.00'), findsOneWidget);

      await tester.tap(find.byKey(const Key('save_installment_button')));
      await settle(tester);

      // 2. Verify active list & credit card uncredited liability (1260.00)
      expect(
        find.byKey(const Key('installment_active_summary_card')),
        findsOneWidget,
      );
      expect(find.text('¥1260.00'), findsOneWidget);
      expect(find.text('MacBook分期'), findsOneWidget);
      expect(find.text('0/3期'), findsOneWidget);

      final cardAfterCreate = await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((t) => t.id.equals(cardId))).getSingle(),
      );
      expect(
        uncreditedInstallment(cardAfterCreate!.creditInfo),
        BigInt.from(126000),
      );

      // 3. Open Detail Page & manually post period 1 ("本期入账")
      await tester.tap(find.byKey(const Key('installment_card_1')));
      await settle(tester);
      expect(find.byKey(const Key('installment_detail_page')), findsOneWidget);

      await tester.tap(find.byKey(const Key('post_next_period_button')));
      await settle(tester);
      expect(
        find.byKey(const Key('confirm_post_period_button')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('confirm_post_period_button')));
      await settle(tester);

      // Remaining drops to 840.00 in detail summary card
      expect(
        find.descendant(
          of: find.byKey(const Key('installment_detail_summary_card')),
          matching: find.text('¥840.00'),
        ),
        findsOneWidget,
      );
      final postedBills = await tester.runAsync(
        () => db.select(db.records).get(),
      );
      expect(postedBills!, hasLength(2));

      // Tap posted principal record link -> invokes record navigation callback
      final principalBill = postedBills.firstWhere(
        (r) => r.type != RecordType.fee,
      );
      final recordTile = find.byKey(
        Key('posted_record_${principalBill.recordId}'),
      );
      await tester.ensureVisible(recordTile);
      await tester.tap(recordTile);
      await tester.pump();
      expect(tappedRecordId, principalBill.recordId);

      // 4. Edit metadata name
      await tester.tap(find.byKey(const Key('edit_installment_button')));
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('installment_name_input')),
        'MacBook Pro分期',
      );
      await tester.tap(find.byKey(const Key('save_installment_button')));
      await settle(tester);
      expect(
        find.descendant(
          of: find.byKey(const Key('installment_detail_page')),
          matching: find.text('MacBook Pro分期'),
        ),
        findsOneWidget,
      );

      // 5. Early full settlement with fee waiver
      await tester.tap(find.byKey(const Key('early_settle_button')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('waive_fee_switch')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('confirm_early_settle_button')));
      await settle(tester);

      expect(find.byKey(const Key('early_settled_banner')), findsOneWidget);
      expect(find.textContaining('已免除手续费 ¥40.00'), findsOneWidget);

      final cardAfterSettle = await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((t) => t.id.equals(cardId))).getSingle(),
      );
      expect(uncreditedInstallment(cardAfterSettle!.creditInfo), BigInt.zero);
      expect(cardAfterSettle.balanceMinor, BigInt.from(-122000));

      // 6. Close centered tablet modal back to InstallmentPage -> Active tab empty, Finished tab has item!
      await tester.tap(find.byType(CloseButton));
      await settle(tester);
      expect(find.byKey(const Key('installment_empty_active')), findsOneWidget);

      await tester.tap(find.byKey(const Key('installment_tab_finished')));
      await settle(tester);
      expect(find.text('MacBook Pro分期'), findsOneWidget);
      expect(find.text('已提前结清'), findsOneWidget);

      // 7. Re-open detail and delete with rollback -> card balance restored to 0!
      await tester.tap(find.byKey(const Key('installment_card_1')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('delete_installment_button')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('delete_records_checkbox')));
      await tester.pump();
      await tester.tap(
        find.byKey(const Key('confirm_delete_installment_button')),
      );
      await settle(tester);

      expect(
        find.byKey(const Key('installment_empty_finished')),
        findsOneWidget,
      );
      final cardAfterDelete = await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((t) => t.id.equals(cardId))).getSingle(),
      );
      expect(cardAfterDelete!.balanceMinor, BigInt.zero);
      expect(await tester.runAsync(() => db.select(db.records).get()), isEmpty);
      await unmountApp(tester);
    },
  );

  testWidgets(
    'InstallmentPage autoCatchUpOnOpen & cross-book category label resolution in all-books scope',
    (tester) async {
      final db = await openTestDb(tester);

      await tester.runAsync(() async {
        final cashId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '储蓄卡',
                type: AssetType.normal,
                balanceMinor: BigInt.from(100000),
                initMoneyMinor: BigInt.from(100000),
                createDate: db.nowMs(),
              ),
            );

        // Create second book (id=2) with its own expense category
        await db
            .into(db.accountBooks)
            .insert(
              AccountBooksCompanion.insert(
                id: const Value(2),
                name: '家庭装修账本',
                createDate: db.nowMs(),
              ),
            );
        final book2CatId = await db
            .into(db.recordCategories)
            .insert(
              RecordCategoriesCompanion.insert(
                name: '大家电分期',
                type: RecordType.expense,
                accountBookId: 2,
              ),
            );

        final now = DateTime.now();
        final todayStartMs = DateTime(
          now.year,
          now.month,
          now.day,
        ).millisecondsSinceEpoch;

        final service = InstallmentService(db);
        await service.createInstallment(
          commandId: 'auto-cu-1',
          draft: InstallmentDraft(
            name: '今日到期分期',
            catId: 1,
            principal: Money.parse('300.00'),
            periods: 3,
            charge: Money.zero(),
            calWay: InstallmentCalWay.halfUp2,
            startDateMs: todayStartMs,
            assetId: cashId,
            bookId: 1,
          ),
        );
        await service.createInstallment(
          commandId: 'book2-inst',
          draft: InstallmentDraft(
            name: '洗碗机分期',
            catId: book2CatId,
            principal: Money.parse('600.00'),
            periods: 6,
            charge: Money.zero(),
            calWay: InstallmentCalWay.halfUp2,
            startDateMs: DateTime(now.year + 1, 1, 10).millisecondsSinceEpoch,
            assetId: cashId,
            bookId: 2,
          ),
        );
      });

      await tester.pumpWidget(
        buildApp(const InstallmentPage(autoCatchUpOnOpen: true), db),
      );
      await settle(tester);

      // Current book (1): due period 1 caught up automatically; book 2 hidden
      final initialScopePill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('installment_book_scope_button')),
      );
      expect(initialScopePill.label, '日常账本');
      expect(initialScopePill.highlighted, isFalse);
      expect(find.text('今日到期分期'), findsOneWidget);
      expect(find.text('1/3期'), findsOneWidget);
      expect(find.text('待还 ¥200.00'), findsOneWidget);
      expect(find.text('洗碗机分期'), findsNothing);

      // Toggle to all-books scope -> book 2 installment appears with book name + '大家电分期' (not '未分类')!
      await tester.tap(find.byKey(const Key('installment_book_scope_button')));
      await settle(tester);
      final allScopePill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('installment_book_scope_button')),
      );
      expect(allScopePill.label, '全部账本');
      expect(allScopePill.highlighted, isTrue);
      expect(find.text('洗碗机分期'), findsOneWidget);
      expect(find.text('家庭装修账本 · 大家电分期 · 储蓄卡'), findsOneWidget);
      expect(find.textContaining('未分类'), findsNothing);
      await unmountApp(tester);
    },
  );

  testWidgets(
    'Direct cold-stream InstallmentEditorPage handles hidden category & hidden tag without crash',
    (tester) async {
      tester.view.physicalSize = const Size(900, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final db = await openTestDb(tester);
      late final int instId;
      await tester.runAsync(() async {
        final cashId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '工资卡',
                type: AssetType.normal,
                balanceMinor: BigInt.from(100000),
                initMoneyMinor: BigInt.from(100000),
                createDate: db.nowMs(),
              ),
            );
        await db
            .into(db.tags)
            .insert(
              TagsCompanion.insert(
                tagId: 'hidden-tag',
                name: '历史标签',
                hidden: const Value(true),
              ),
            );

        instId = await InstallmentService(db).createInstallment(
          commandId: 'cold-create',
          draft: InstallmentDraft(
            name: '冷启动编辑测试',
            catId: 2, // 购物
            principal: Money.parse('200.00'),
            periods: 2,
            charge: Money.zero(),
            startDateMs: DateTime(2027, 1, 15).millisecondsSinceEpoch,
            assetId: cashId,
            bookId: 1,
            tagIds: const ['hidden-tag'],
          ),
        );

        await (db.update(db.recordCategories)..where((t) => t.id.equals(2)))
            .write(const RecordCategoriesCompanion(isHide: Value(true)));
      });

      await tester.pumpWidget(
        buildApp(InstallmentEditorPage(installmentId: instId), db),
      );
      await settle(tester);

      expect(find.byKey(const Key('installment_editor_page')), findsOneWidget);
      expect(find.text('购物'), findsOneWidget);
      expect(find.byKey(const Key('installment_tags_picker')), findsOneWidget);
      expect(find.text('#历史标签'), findsOneWidget);
      await tester.tap(find.byKey(const Key('installment_tags_picker')));
      await settle(tester);
      expect(
        find.byKey(const Key('installment_tag_hidden-tag')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('tally-multiselect-cancel-btn')));
      await settle(tester);
      await unmountApp(tester);
    },
  );

  testWidgets(
    'Direct cold-stream InstallmentDetailPage safely reposts externally deleted period record',
    (tester) async {
      tester.view.physicalSize = const Size(900, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final db = await openTestDb(tester);
      late final int instId;
      await tester.runAsync(() async {
        final cashId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '工资卡',
                type: AssetType.normal,
                balanceMinor: BigInt.from(100000),
                initMoneyMinor: BigInt.from(100000),
                createDate: db.nowMs(),
              ),
            );
        final service = InstallmentService(db);
        instId = await service.createInstallment(
          commandId: 'repost-create',
          draft: InstallmentDraft(
            name: '外部删单补记测试',
            catId: 1,
            principal: Money.parse('200.00'),
            periods: 2,
            charge: Money.zero(),
            startDateMs: DateTime(2027, 1, 15).millisecondsSinceEpoch,
            assetId: cashId,
            bookId: 1,
          ),
        );
        final p1Bills = await service.postPeriod(
          commandId: 'repost-p1',
          installmentId: instId,
        );
        await LedgerService(
          db,
        ).deleteRecord(commandId: 'repost-ext-del', recordId: p1Bills.single);
      });

      await tester.pumpWidget(
        buildApp(InstallmentDetailPage(installmentId: instId), db),
      );
      await settle(tester);

      expect(find.text('关联账单已被手动删除'), findsOneWidget);
      await tester.tap(find.byKey(const Key('repost_period_1')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('confirm_post_period_button')));
      await settle(tester);

      expect(find.text('关联账单已被手动删除'), findsNothing);
      expect(
        await tester.runAsync(() => db.select(db.records).get()),
        hasLength(1),
      );
      await unmountApp(tester);
    },
  );

  testWidgets(
    'InstallmentDetailPage R8 period override sheet: mobile 360x640@1.35x & desktop 1280x800 full-card tap, in-place dateOnly picker, live absorber preview, 已调整 badge, single reset & post-credit reset-all',
    (tester) async {
      // 1. Mobile narrow viewport 360x640 @ 1.35x text scale (zero overflow, bottom sheet without CloseButton)
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final db = await openTestDb(tester);
      late final int cardId;
      late final int instId;
      await tester.runAsync(() async {
        cardId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '招商信用卡',
                type: AssetType.credit,
                balanceMinor: BigInt.zero,
                initMoneyMinor: BigInt.from(3000000),
                creditInfo: Value(
                  (CreditInfo()
                        ..billDay = 10
                        ..repaymentDay = 28)
                      .encode(),
                ),
                createDate: db.nowMs(),
              ),
            );
        final svc = InstallmentService(db);
        instId = await svc.createInstallment(
          commandId: 'ui-ov-create',
          draft: InstallmentDraft(
            name: '镜头6期分期',
            catId: 2,
            principal: Money.parse('1000.00'),
            periods: 6,
            charge: Money.parse('31.00'),
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.lastPeriod,
            startDateMs: DateTime(2027, 3, 15).millisecondsSinceEpoch,
            assetId: cardId,
            bookId: 1,
            principalCounted: true,
            interestCounted: true,
          ),
        );
        // Post period 1 first -> period 1 is locked, periods 2..6 are pending
        await svc.postPeriod(commandId: 'ui-ov-p1', installmentId: instId);
      });

      Widget wrapMobile() => ProviderScope(
        retry: (_, _) => null,
        overrides: [databaseProvider.overrideWith((ref) async => db)],
        child: MediaQuery(
          data: const MediaQueryData(
            size: Size(360, 640),
            textScaler: TextScaler.linear(1.35),
          ),
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: MaterialApp(
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(1.35)),
                child: child!,
              ),
              home: InstallmentDetailPage(installmentId: instId),
            ),
          ),
        ),
      );

      await tester.pumpWidget(wrapMobile());
      try {
        await settle(tester);

        // Credited period 1 is NOT tappable for override, and header reset-all button is hidden
        expect(find.byKey(const Key('period_card_tap_1')), findsNothing);
        expect(
          find.byKey(const Key('reset_all_period_overrides_button')),
          findsNothing,
        );

        final detailScrollable = find
            .descendant(
              of: find.byKey(const Key('installment_detail_page')),
              matching: find.byType(Scrollable),
            )
            .first;

        // Scroll to period 2 card and tap its top-left header area -> opens mobile bottom sheet
        final p2Card = find.byKey(const Key('period_card_tap_2'));
        await tester.scrollUntilVisible(
          p2Card,
          180,
          scrollable: detailScrollable,
        );
        await settle(tester);
        await tester.tapAt(tester.getTopLeft(p2Card) + const Offset(24, 18));
        await settle(tester);

        expect(find.byKey(const Key('period_override_sheet')), findsOneWidget);
        // Mobile bottom sheet has zero CloseButton ('x')
        expect(
          find.descendant(
            of: find.byKey(const Key('period_override_sheet')),
            matching: find.byType(CloseButton),
          ),
          findsNothing,
        );

        // Tap date field -> switches IN-PLACE inside same modal to EmbeddedRecordDateTimePicker (zero stacked dialogs!)
        await tester.tap(find.byKey(const Key('period_override_date_field')));
        await settle(tester);
        expect(
          find.byKey(const Key('period_override_date_picker_panel')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('period_override_sheet')), findsNothing);
        await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
        await settle(tester);
        expect(find.byKey(const Key('period_override_sheet')), findsOneWidget);

        // Enter invalid oversized principal -> save button disabled & linkage hint shows error
        await tester.enterText(
          find.byKey(const Key('period_override_principal_input')),
          '9999.00',
        );
        await tester.pump();
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const Key('confirm_period_override_button')),
              )
              .onPressed,
          isNull,
        );
        expect(find.textContaining('第 6 期本金不能为负数'), findsOneWidget);

        // Enter valid override (180.00 principal, 6.00 fee) -> live absorber preview for period 6
        await tester.enterText(
          find.byKey(const Key('period_override_principal_input')),
          '180.00',
        );
        await tester.enterText(
          find.byKey(const Key('period_override_fee_input')),
          '6.00',
        );
        await tester.pump();
        expect(
          find.textContaining(
            '差额将自动计入第 6 期：本金 ¥166.65 → ¥153.32，手续费 ¥5.15 → ¥4.32',
          ),
          findsOneWidget,
        );

        final saveBtn = find.byKey(const Key('confirm_period_override_button'));
        await tester.ensureVisible(saveBtn);
        await tester.tap(saveBtn);
        await settle(tester);

        // Badge `已调整` shown on period 2, and header `全部恢复默认` button appears!
        expect(
          find.byKey(const Key('period_overridden_badge_2')),
          findsOneWidget,
        );

        // Verify tapping `post_period_3` button opens post dialog rather than override sheet
        final postP3Btn = find.byKey(const Key('post_period_3'));
        await tester.scrollUntilVisible(
          postP3Btn,
          180,
          scrollable: detailScrollable,
        );
        await settle(tester);
        await tester.tap(postP3Btn);
        await settle(tester);
        expect(
          find.byKey(const Key('confirm_post_period_button')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('period_override_sheet')), findsNothing);
        await tester.tap(find.text('取消').last);
        await settle(tester);

        // 2. Desktop viewport 1280x800: centered dialog with CloseButton, single reset & reset-all flow
        tester.view.physicalSize = const Size(1280, 800);
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: DesktopAdaptiveScope(
              isDesktop: true,
              child: MaterialApp(
                home: InstallmentDetailPage(installmentId: instId),
              ),
            ),
          ),
        );
        await settle(tester);

        final desktopScrollable = find
            .descendant(
              of: find.byKey(const Key('installment_detail_page')),
              matching: find.byType(Scrollable),
            )
            .first;

        expect(
          find.byKey(const Key('reset_all_period_overrides_button')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('period_overridden_badge_2')),
          findsOneWidget,
        );
        await tester.scrollUntilVisible(
          find.byKey(const Key('period_item_6')),
          180,
          scrollable: desktopScrollable,
        );
        await settle(tester);
        expect(
          find.byKey(const Key('period_overridden_badge_6')),
          findsOneWidget,
        );

        // Open period 2 override dialog on desktop -> has CloseButton & `恢复本期默认`
        await tester.drag(desktopScrollable, const Offset(0, 600));
        await settle(tester);
        await tester.ensureVisible(p2Card);
        await settle(tester);
        await tester.tapAt(tester.getTopLeft(p2Card) + const Offset(24, 18));
        await settle(tester);
        expect(
          find.descendant(
            of: find.byKey(const Key('period_override_sheet')),
            matching: find.byType(CloseButton),
          ),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('reset_single_period_override_button')),
        );
        await settle(tester);

        expect(
          find.byKey(const Key('period_overridden_badge_2')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('period_overridden_badge_6')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('reset_all_period_overrides_button')),
          findsNothing,
        );

        // Re-override period 2 (180.00 / 6.00) & period 3 (170.00) via UI, post period 2, then trigger `全部恢复默认`!
        await tester.ensureVisible(p2Card);
        await tester.tapAt(tester.getTopLeft(p2Card) + const Offset(24, 18));
        await settle(tester);
        await tester.enterText(
          find.byKey(const Key('period_override_principal_input')),
          '180.00',
        );
        await tester.enterText(
          find.byKey(const Key('period_override_fee_input')),
          '6.00',
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const Key('confirm_period_override_button')),
        );
        await settle(tester);

        final p3Card = find.byKey(const Key('period_card_tap_3'));
        await tester.scrollUntilVisible(
          p3Card,
          180,
          scrollable: desktopScrollable,
        );
        await settle(tester);
        await tester.ensureVisible(p3Card);
        await tester.tapAt(tester.getTopLeft(p3Card) + const Offset(24, 18));
        await settle(tester);
        await tester.enterText(
          find.byKey(const Key('period_override_principal_input')),
          '170.00',
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const Key('confirm_period_override_button')),
        );
        await settle(tester);

        // Post period 2 via UI (`post_next_period_button`) -> period 2 is now locked at 180.00 / 6.00!
        await tester.drag(desktopScrollable, const Offset(0, 600));
        await settle(tester);
        final postNextBtn = find.byKey(const Key('post_next_period_button'));
        await tester.ensureVisible(postNextBtn);
        await tester.tap(postNextBtn);
        await settle(tester);
        await tester.tap(find.byKey(const Key('confirm_post_period_button')));
        await settle(tester);

        final resetAllBtn = find.byKey(
          const Key('reset_all_period_overrides_button'),
        );
        await tester.ensureVisible(resetAllBtn);
        await tester.tap(resetAllBtn);
        await settle(tester);
        await tester.tap(find.widgetWithText(FilledButton, '恢复默认'));
        await settle(tester);

        // Period 3 badge cleared; period 6 retains absorbed adjustment from locked period 2 (`153.32`),
        // and credit card total liability (balance + uncredited) stays exact -1031.00!
        expect(
          find.byKey(const Key('period_overridden_badge_3')),
          findsNothing,
        );
        final finalCard = await tester.runAsync(
          () => (db.select(
            db.assets,
          )..where((t) => t.id.equals(cardId))).getSingle(),
        );
        expect(
          finalCard!.balanceMinor - uncreditedInstallment(finalCard.creditInfo),
          BigInt.from(-103100),
        );
      } finally {
        await unmountApp(tester);
      }
    },
  );

  testWidgets(
    'R1 negative-remainder installments (AL-30 & AL-29) echo negative baseline in override sheet without false error and support single reset',
    (tester) async {
      final db = await openTestDb(tester);
      final ledger = LedgerService(db);
      final instSvc = InstallmentService(db);

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final now = DateTime.now();
      final futureStartMs = DateTime(
        now.year + 1,
        3,
        10,
      ).millisecondsSinceEpoch;
      late final int al30Id;
      late final int al29Id;

      await tester.runAsync(() async {
        final bankId = await ledger.createAsset(
          commandId: 'r1-neg-bank',
          name: '尾差测试储蓄卡',
          initial: Money.parse('500.00'),
        );

        // AL-30: 6.00 principal, 0.03 fee, 6 periods, perPeriod, halfUp2, firstPeriod
        // -> Period 1 baseline is principal 1.00, fee -0.02; Periods 2..6 fee +0.01.
        al30Id = await instSvc.createInstallment(
          commandId: 'create-al30-ui',
          draft: InstallmentDraft(
            name: 'AL-30负手续费尾差',
            catId: 2,
            principal: Money.parse('6.00'),
            periods: 6,
            charge: Money.parse('0.03'),
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.firstPeriod,
            startDateMs: futureStartMs,
            assetId: bankId,
            bookId: 1,
          ),
        );

        // AL-29: 0.03 principal, 0 fee, 6 periods, perPeriod, halfUp2, lastPeriod
        // -> Periods 1..5 principal +0.01 (all posted); Period 6 sole unlocked baseline -0.02.
        al29Id = await instSvc.createInstallment(
          commandId: 'create-al29-ui',
          draft: InstallmentDraft(
            name: 'AL-29末期负本金尾差',
            catId: 2,
            principal: Money.parse('0.03'),
            periods: 6,
            charge: Money.zero(),
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.lastPeriod,
            startDateMs: futureStartMs,
            assetId: bankId,
            bookId: 1,
          ),
        );
        for (var p = 1; p <= 5; p++) {
          await instSvc.postPeriod(
            commandId: 'post-al29-p$p',
            installmentId: al29Id,
            period: p,
          );
        }
      });

      try {
        // 1) AL-30: Tap Period 1 card -> fee input echoes '-0.02' with Save enabled (no false clamping to '0.00')
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: DesktopAdaptiveScope(
              isDesktop: true,
              child: MaterialApp(
                home: InstallmentDetailPage(installmentId: al30Id),
              ),
            ),
          ),
        );
        await settle(tester);

        final p1Card = find.byKey(const Key('period_card_tap_1'));
        await tester.ensureVisible(p1Card);
        await settle(tester);
        await tester.tapAt(tester.getTopLeft(p1Card) + const Offset(24, 18));
        await settle(tester);

        expect(find.byKey(const Key('period_override_sheet')), findsOneWidget);
        expect(
          tester
              .widget<TextField>(
                find.byKey(const Key('period_override_fee_input')),
              )
              .controller!
              .text,
          '-0.02',
        );
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const Key('confirm_period_override_button')),
              )
              .onPressed,
          isNotNull,
        );

        // Override Period 1 principal to 1.20 while leaving negative baseline fee -0.02 untouched
        await tester.enterText(
          find.byKey(const Key('period_override_principal_input')),
          '1.20',
        );
        await tester.pump();
        expect(
          find.textContaining('差额将自动计入第 6 期：本金 ¥1.00 → ¥0.80'),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('confirm_period_override_button')),
        );
        await settle(tester);

        expect(
          find.byKey(const Key('period_overridden_badge_1')),
          findsOneWidget,
        );

        // Re-open Period 1 and click `恢复本期默认` -> resets cleanly to null `exi`
        await tester.ensureVisible(p1Card);
        await tester.tapAt(tester.getTopLeft(p1Card) + const Offset(24, 18));
        await settle(tester);
        await tester.tap(
          find.byKey(const Key('reset_single_period_override_button')),
        );
        await settle(tester);

        expect(
          find.byKey(const Key('period_overridden_badge_1')),
          findsNothing,
        );
        final al30Row = await tester.runAsync(
          () => (db.select(
            db.installments,
          )..where((t) => t.id.equals(al30Id))).getSingle(),
        );
        final al30Exi = InstallmentExtra.parse(al30Row!.exi);
        expect(al30Exi.periodOverrides, isEmpty);
        expect(al30Exi.raw.containsKey('ov'), isFalse);

        // 2) AL-29: Periods 1..5 posted; sole unlocked Period 6 (-0.02) supports date override & single reset
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: DesktopAdaptiveScope(
              isDesktop: true,
              child: MaterialApp(
                home: InstallmentDetailPage(installmentId: al29Id),
              ),
            ),
          ),
        );
        await settle(tester);

        final scrollable = find
            .descendant(
              of: find.byKey(const Key('installment_detail_page')),
              matching: find.byType(Scrollable),
            )
            .first;
        final p6Card = find.byKey(const Key('period_card_tap_6'));
        await tester.scrollUntilVisible(p6Card, 180, scrollable: scrollable);
        await settle(tester);
        await tester.tapAt(tester.getTopLeft(p6Card) + const Offset(24, 18));
        await settle(tester);

        expect(
          tester
              .widget<TextField>(
                find.byKey(const Key('period_override_principal_input')),
              )
              .controller!
              .text,
          '-0.02',
        );
        await tester.tap(find.byKey(const Key('period_override_date_field')));
        await settle(tester);
        await tester.tap(find.byKey(const Key('datetime-day-18')));
        await settle(tester);
        await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
        await settle(tester);
        await tester.tap(
          find.byKey(const Key('confirm_period_override_button')),
        );
        await settle(tester);

        expect(
          find.byKey(const Key('period_overridden_badge_6')),
          findsOneWidget,
        );

        // Re-open Period 6 and click `恢复本期默认` -> restores default date without touching -0.02 baseline!
        await tester.ensureVisible(p6Card);
        await tester.tapAt(tester.getTopLeft(p6Card) + const Offset(24, 18));
        await settle(tester);
        expect(
          find.byKey(const Key('reset_single_period_override_button')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('reset_single_period_override_button')),
        );
        await settle(tester);

        expect(
          find.byKey(const Key('period_overridden_badge_6')),
          findsNothing,
        );
        final al29Row = await tester.runAsync(
          () => (db.select(
            db.installments,
          )..where((t) => t.id.equals(al29Id))).getSingle(),
        );
        final al29Exi = InstallmentExtra.parse(al29Row!.exi);
        expect(al29Exi.periodOverrides, isEmpty);
        expect(al29Exi.raw.containsKey('ov'), isFalse);
      } finally {
        await unmountApp(tester);
      }
    },
  );
}
