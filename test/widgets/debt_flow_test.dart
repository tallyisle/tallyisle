import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show BooleanExpressionOperators, Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/debt/debt_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/data/tools/batch_record_service.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart'
    show AssetListDisplayPrefs;
import 'package:tallyisle/domain/rules/asset_trend.dart'
    show AssetTrendFilter, kAssetTrendDepositCategoryCode;
import 'package:tallyisle/features/assets/archived_assets_sheet.dart';
import 'package:tallyisle/features/assets/asset_detail_page.dart';
import 'package:tallyisle/features/assets/assets_page.dart';
import 'package:tallyisle/features/attachments/attachment_providers.dart';
import 'package:tallyisle/features/common/catalog_icons.dart';
import 'package:tallyisle/features/common/tally_account_picker.dart';
import 'package:tallyisle/features/common/tally_card.dart';
import 'package:tallyisle/features/common/tally_form_fields.dart';
import 'package:tallyisle/features/common/tally_sheet_or_dialog.dart';
import 'package:tallyisle/features/debt/debt_detail_page.dart';
import 'package:tallyisle/features/debt/debt_editor_page.dart';
import 'package:tallyisle/features/debt/debt_page.dart';
import 'package:tallyisle/features/debt/debt_providers.dart';
import 'package:tallyisle/features/records/record_detail_page.dart';
import 'package:tallyisle/features/records/record_editor_page.dart';
import 'package:tallyisle/features/records/record_labels.dart';
import 'package:tallyisle/features/stats/asset_trend_page.dart';
import 'package:tallyisle/features/stats/asset_trend_providers.dart';
import 'package:tallyisle/platform/files.dart';

final Uint8List _tinyValidPng = Uint8List.fromList(<int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

void main() {
  Widget buildApp(Widget child, AppDatabase db, {ThemeData? theme}) =>
      ProviderScope(
        retry: (_, _) => null,
        overrides: [databaseProvider.overrideWith((ref) async => db)],
        child: MaterialApp(theme: theme, home: child),
      );

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets(
    'DebtPage -> DebtEditorPage -> DebtDetailPage full flow: create, 33.3% progress, pure interest, manual settle lock, reopen & delete',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final cashId = await ledger.createAsset(
        commandId: 'seed-cash',
        name: '招行现金',
        initial: Money.parse('1000.00'),
      );

      await tester.pumpWidget(buildApp(const DebtPage(), db));
      await settle(tester);

      expect(find.byKey(const Key('debt_page')), findsOneWidget);
      expect(find.text('暂无进行中的借贷项目'), findsOneWidget);
      expect(find.byType(ChoiceChip), findsNothing);
      final stateTabs = tester.widget<SegmentedButton<int>>(
        find.byKey(const Key('debt_state_tabs')),
      );
      expect(stateTabs.showSelectedIcon, isFalse);
      expect(find.widgetWithText(FloatingActionButton, '新建借贷'), findsOneWidget);

      // 1. Open DebtEditorPage and create a 300.00 lending project ("张三")
      await tester.tap(find.byKey(const Key('add_debt_button')));
      await settle(tester);

      expect(find.byKey(const Key('debt_editor_page')), findsOneWidget);
      final fundingFinder = find.byKey(const Key('debt_funding_selector'));
      expect(
        tester.widget<TallyAccountSelectField>(fundingFinder).value,
        isNull,
      );
      expect(
        find.descendant(
          of: fundingFinder,
          matching: find.byType(AssetIconAvatar),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: fundingFinder,
          matching: find.byIcon(Icons.account_balance_wallet_outlined),
        ),
        findsNothing,
      );
      expect(find.byIcon(Icons.event), findsNothing);
      expect(find.byIcon(Icons.event_available), findsNothing);

      await tester.enterText(find.byKey(const Key('debt_name_input')), '张三');
      await tester.enterText(
        find.byKey(const Key('debt_principal_input')),
        '300.00',
      );
      await tester.tap(fundingFinder);
      await settle(tester);
      await tester.tap(find.text('招行现金').last);
      await settle(tester);
      expect(
        find.descendant(
          of: fundingFinder,
          matching: find.byType(AssetIconAvatar),
        ),
        findsOneWidget,
      );

      // Start date starts empty; saving validates '请选择借款日期'
      final debtStartDateFinder = find.byKey(const Key('debt_start_date_tile'));
      await tester.scrollUntilVisible(
        debtStartDateFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      expect(
        tester.widget<TallyDateFormField>(debtStartDateFinder).valueText,
        isNull,
      );
      expect(find.text('请选择借款日期'), findsOneWidget);

      await tester.tap(find.byKey(const Key('save_debt_button')));
      await settle(tester);
      await tester.scrollUntilVisible(
        find.byKey(const Key('debt_editor_error')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      expect(
        tester.widget<Text>(find.byKey(const Key('debt_editor_error'))).data,
        '请选择借款日期',
      );

      // Pick start date and save
      await tester.scrollUntilVisible(
        debtStartDateFinder,
        -200,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      await tester.tap(debtStartDateFinder);
      await settle(tester);
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);
      expect(
        tester.widget<TallyDateFormField>(debtStartDateFinder).valueText,
        isNotNull,
      );

      await tester.tap(find.byKey(const Key('save_debt_button')));
      await settle(tester);

      // Back on DebtPage: receivable = 300.00, cash = 700.00
      expect(find.byKey(const Key('debt_page')), findsOneWidget);
      expect(find.text('张三'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_total_receivable')))
            .data,
        '300.00',
      );

      // 2. Tap into DebtDetailPage
      await tester.tap(find.text('张三'));
      await settle(tester);

      expect(find.byKey(const Key('debt_detail_page')), findsOneWidget);
      expect(find.byKey(const Key('debt_status_chip')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('debt_status_chip')),
          matching: find.text('进行中'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('debt_detail_summary_card')),
          matching: find.byType(Chip),
        ),
        findsNothing,
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('debt_progress_label'))).data,
        '0.0%',
      );

      // 3. Record collection of 100.00 + 15.00 interest -> 33.3% progress (docs/modules/debt.md R4)
      await tester.tap(find.byKey(const Key('debt_action_repay')));
      await settle(tester);
      expect(find.byIcon(Icons.event), findsNothing);

      await tester.enterText(
        find.byKey(const Key('repay_principal_input')),
        '100.00',
      );
      await tester.enterText(
        find.byKey(const Key('repay_interest_input')),
        '15.00',
      );
      await tester.tap(find.byKey(const Key('repay_funding_selector')));
      await settle(tester);
      await tester.tap(find.text('招行现金').last);
      await settle(tester);

      await tester.tap(find.byKey(const Key('confirm_repay_button')));
      await settle(tester);

      expect(
        tester.widget<Text>(find.byKey(const Key('debt_progress_label'))).data,
        '33.3%',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_remaining_principal')))
            .data,
        '200.00',
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('debt_total_interest'))).data,
        '15.00',
      );

      // 4. Record pure interest of 20.00 -> interest rises to 35.00, principal stays 200.00
      await tester.tap(find.byKey(const Key('debt_action_interest_only')));
      await settle(tester);

      await tester.enterText(
        find.byKey(const Key('pure_interest_input')),
        '20.00',
      );
      await tester.tap(find.byKey(const Key('repay_funding_selector')));
      await settle(tester);
      await tester.tap(find.text('招行现金').last);
      await settle(tester);

      await tester.tap(find.byKey(const Key('confirm_repay_button')));
      await settle(tester);

      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_remaining_principal')))
            .data,
        '200.00',
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('debt_total_interest'))).data,
        '35.00',
      );

      // 5. Manual settle & recalibration lock (docs/modules/debt.md R3)
      await tester.tap(find.byKey(const Key('debt_detail_menu')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('debt_menu_settle')));
      await settle(tester);
      await tester.tap(find.text('确认结清'));
      await settle(tester);

      expect(find.text('已结清'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('debt_status_chip')),
          matching: find.text('已结清'),
        ),
        findsOneWidget,
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('debt_progress_label'))).data,
        '100.0%',
      );

      // Trigger recalibrate -> stays settled!
      await tester.tap(find.byKey(const Key('debt_detail_menu')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('debt_menu_recalibrate')));
      await settle(tester);

      expect(find.text('已结清'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_remaining_principal')))
            .data,
        '0.00',
      );

      // 6. Reopen and delete whole debt project -> cash returns to 1000.00!
      await tester.tap(find.byKey(const Key('debt_detail_menu')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('debt_menu_reopen')));
      await settle(tester);
      await tester.tap(find.text('重新开启').last);
      await settle(tester);

      expect(find.text('进行中'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_remaining_principal')))
            .data,
        '200.00',
      );

      await tester.tap(find.byKey(const Key('debt_detail_menu')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('debt_menu_delete')));
      await settle(tester);
      await tester.tap(find.text('删除').last);
      await settle(tester);

      expect(find.byKey(const Key('debt_page')), findsOneWidget);
      expect(find.text('张三'), findsNothing);

      final cashAfter = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(cashId))).getSingle();
      expect(cashAfter.balanceMinor, BigInt.from(100000));

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await db.close();
    },
  );

  testWidgets('DebtPage book scope toggle and active/settled tabs', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    final catalog = CatalogService(db);
    final debtService = DebtService(db);
    final book2 = await catalog.createBook(
      commandId: 'mk-book-2',
      name: '副业账本',
    );

    await debtService.createDebt(
      commandId: 'd-b1',
      subType: AssetType.debtBorrow,
      name: '日常借入A',
      principal: Money.parse('500.00'),
      bookId: 1,
      startDate: 1700000000000,
    );
    final d2 = await debtService.createDebt(
      commandId: 'd-b2',
      subType: AssetType.debtLend,
      name: '副业借出B',
      principal: Money.parse('800.00'),
      bookId: book2,
      startDate: 1700000000000,
    );
    await debtService.settleDebt(commandId: 'settle-d2', debtId: d2);

    await tester.pumpWidget(buildApp(const DebtPage(), db));
    await settle(tester);

    // Default scope = current book (book 1) -> shows 日常借入A, hides 副业借出B
    expect(find.byType(ChoiceChip), findsNothing);
    final tabs = tester.widget<SegmentedButton<int>>(
      find.byKey(const Key('debt_state_tabs')),
    );
    expect(tabs.showSelectedIcon, isFalse);
    final scopePill = tester.widget<TallyTopBarPill>(
      find.byKey(const Key('debt_scope_toggle')),
    );
    expect(scopePill.label, '日常账本');
    expect(scopePill.highlighted, isFalse);
    expect(find.text('日常账本'), findsOneWidget);
    expect(find.widgetWithText(FloatingActionButton, '新建借贷'), findsOneWidget);
    expect(find.text('日常借入A'), findsOneWidget);
    expect(find.text('副业借出B'), findsNothing);

    // Toggle to all-books scope -> active tab still shows 日常借入A, settled tab shows 副业借出B
    await tester.tap(find.byKey(const Key('debt_scope_toggle')));
    await settle(tester);
    final allScopePill = tester.widget<TallyTopBarPill>(
      find.byKey(const Key('debt_scope_toggle')),
    );
    expect(allScopePill.label, '全部账本');
    expect(allScopePill.highlighted, isTrue);
    expect(find.text('全部账本'), findsOneWidget);

    await tester.tap(find.byKey(const Key('debt_tab_settled')));
    await settle(tester);
    expect(find.text('副业借出B'), findsOneWidget);

    await tester.tap(find.byKey(const Key('debt_tab_active')));
    await settle(tester);
    expect(find.text('日常借入A'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await settle(tester);
    await tester.pump(const Duration(seconds: 1));
    await db.close();
  });

  testWidgets(
    'DebtPage and DebtDetailPage render compact SegmentedButton, ActionChip, FAB, and borderless pills in 360dp Light & Dark themes',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final debtService = DebtService(db);
      final debtId = await debtService.createDebt(
        commandId: 'd-narrow-1',
        subType: AssetType.debtBorrow,
        name: '房贷专项借款',
        principal: Money.parse('12000.00'),
        bookId: 1,
        startDate: 1700000000000,
        endDate: 1731536000000,
        countedInNetWorth: false,
        currency: 'CNY',
      );

      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      for (final brightness in [Brightness.light, Brightness.dark]) {
        final theme = ThemeData(
          colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFF2B6CB0),
            brightness: brightness,
          ),
          useMaterial3: true,
        );

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 640),
              textScaler: TextScaler.linear(1.2),
            ),
            child: buildApp(const DebtPage(), db, theme: theme),
          ),
        );
        await settle(tester);
        expect(tester.takeException(), isNull);

        expect(find.byType(ChoiceChip), findsNothing);
        final seg = tester.widget<SegmentedButton<int>>(
          find.byKey(const Key('debt_state_tabs')),
        );
        expect(seg.showSelectedIcon, isFalse);
        expect(find.byKey(const Key('debt_scope_toggle')), findsOneWidget);
        expect(find.byKey(const Key('add_debt_button')), findsOneWidget);
        expect(find.text('新建借贷'), findsOneWidget);
        expect(find.byKey(Key('debt_item_$debtId')), findsOneWidget);

        await tester.tap(find.byKey(Key('debt_item_$debtId')));
        await settle(tester);
        expect(tester.takeException(), isNull);

        expect(find.byKey(const Key('debt_detail_page')), findsOneWidget);
        expect(find.byKey(const Key('debt_status_chip')), findsOneWidget);
        expect(find.text('借入（应付）'), findsOneWidget);
        expect(find.text('CNY'), findsOneWidget);
        expect(find.text('不计入资产/负债'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const Key('debt_detail_summary_card')),
            matching: find.byType(Chip),
          ),
          findsNothing,
        );

        await tester.pageBack();
        await settle(tester);
      }

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await db.close();
    },
  );

  testWidgets(
    'Direct entry DebtPage -> DebtDetailPage populates funding/book dropdowns and edits record with hidden funding account',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final catalog = CatalogService(db);
      final debtService = DebtService(db);

      final bankId = await ledger.createAsset(
        commandId: 'seed-icbc',
        name: '工商银行卡',
        initial: Money.parse('1000.00'),
      );
      await catalog.createBook(commandId: 'seed-book2', name: '家庭账本');

      await debtService.createDebt(
        commandId: 'seed-lisi',
        subType: AssetType.debtLend,
        name: '李四',
        principal: Money.parse('400.00'),
        bookId: 1,
        startDate: 1700000000000,
      );

      // Direct entry without ever visiting DebtEditorPage
      await tester.pumpWidget(buildApp(const DebtPage(), db));
      await settle(tester);

      await tester.tap(find.text('李四'));
      await settle(tester);
      expect(find.byKey(const Key('debt_detail_page')), findsOneWidget);

      // Open repay/collect dialog directly and select pre-seeded funding account & book
      await tester.tap(find.byKey(const Key('debt_action_repay')));
      await settle(tester);

      await tester.enterText(
        find.byKey(const Key('repay_principal_input')),
        '150.00',
      );
      await tester.tap(find.byKey(const Key('repay_funding_selector')));
      await settle(tester);
      await tester.tap(find.text('工商银行卡').last);
      await settle(tester);

      await tester.tap(find.byKey(const Key('repay_book_selector')));
      await settle(tester);
      await tester.tap(find.text('家庭账本').last);
      await settle(tester);

      await tester.tap(find.byKey(const Key('confirm_repay_button')));
      await settle(tester);

      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_remaining_principal')))
            .data,
        '250.00',
      );

      // Hide the funding account (status = AssetStatus.hidden)
      await ledger.setAssetStatus(
        commandId: 'hide-icbc',
        assetId: bankId,
        status: AssetStatus.hidden,
      );
      await settle(tester);

      // Tap the collection record linked to the now-hidden funding account
      await tester.tap(find.widgetWithText(ListTile, '收款'));
      await settle(tester);

      expect(find.text('编辑收款'), findsOneWidget);
      await tester.tap(
        find.byKey(const Key('edit_debt_record_funding_selector')),
      );
      await settle(tester);
      await tester.tap(find.text('工商银行卡').last);
      await settle(tester);

      await tester.enterText(
        find.byKey(const Key('edit_debt_record_amount_input')),
        '200.00',
      );
      await tester.tap(
        find.byKey(const Key('confirm_edit_debt_record_button')),
      );
      await settle(tester);

      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_remaining_principal')))
            .data,
        '200.00',
      );
      final bankAfter = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(bankId))).getSingle();
      expect(bankAfter.balanceMinor, BigInt.from(120000));

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await db.close();
    },
  );

  testWidgets(
    'DebtPage PageView swipes two-way between 进行中 and 已结清, and standalone DebtDetailPage delete uses safe maybePop (docs/modules/debt.md §1)',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final debtService = DebtService(db);
      final activeId = await debtService.createDebt(
        commandId: 'swipe-d1',
        subType: AssetType.debtBorrow,
        name: '进行中借款',
        principal: Money.parse('300.00'),
        bookId: 1,
        startDate: 1700000000000,
      );
      final settledId = await debtService.createDebt(
        commandId: 'swipe-d2',
        subType: AssetType.debtLend,
        name: '已结清借出',
        principal: Money.parse('500.00'),
        bookId: 1,
        startDate: 1700000000000,
      );
      await debtService.settleDebt(
        commandId: 'swipe-settle-d2',
        debtId: settledId,
      );

      late ProviderContainer container;
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: Builder(
            builder: (context) {
              container = ProviderScope.containerOf(context, listen: false);
              return const MaterialApp(home: DebtPage());
            },
          ),
        ),
      );
      await settle(tester);

      expect(find.byKey(const Key('debt_summary_card')), findsOneWidget);
      expect(find.text('进行中借款'), findsOneWidget);
      expect(container.read(debtStatusTabProvider), AssetStatus.active);

      // Swipe left on PageView -> switches to 已结清!
      await tester.fling(
        find.byKey(const Key('debt_page_view')),
        const Offset(-300, 0),
        1200,
      );
      await settle(tester);
      expect(container.read(debtStatusTabProvider), AssetStatus.settled);
      expect(find.text('已结清借出'), findsOneWidget);

      // Swipe right -> switches back to 进行中!
      await tester.fling(
        find.byKey(const Key('debt_page_view')),
        const Offset(300, 0),
        1200,
      );
      await settle(tester);
      expect(container.read(debtStatusTabProvider), AssetStatus.active);
      expect(find.text('进行中借款'), findsOneWidget);

      // docs/modules/debt.md §1: Mount DebtDetailPage as root route (canPop == false) and delete -> maybePop does not crash!
      await tester.pumpWidget(buildApp(DebtDetailPage(debtId: activeId), db));
      await settle(tester);
      await tester.tap(find.byKey(const Key('debt_detail_menu')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('debt_menu_delete')));
      await settle(tester);
      await tester.tap(find.text('删除').last);
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('借贷项目不存在或已删除'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await db.close();
    },
  );

  testWidgets(
    'Borrowing DebtDetailPage repayment discount: live preview, list badge, edit prefill/update, and hidden on pure interest or lending',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final debtService = DebtService(db);

      final bankId = await ledger.createAsset(
        commandId: 'disc-seed-bank',
        name: '招行储蓄卡',
        initial: Money.parse('5000.00'),
      );
      final borrowId = await debtService.createDebt(
        commandId: 'disc-seed-borrow',
        subType: AssetType.debtBorrow,
        name: '房租周转借入',
        principal: Money.parse('1000.00'),
        bookId: 1,
        startDate: 1700000000000,
        fundingAssetId: bankId,
      );
      final lendId = await debtService.createDebt(
        commandId: 'disc-seed-lend',
        subType: AssetType.debtLend,
        name: '朋友借出',
        principal: Money.parse('500.00'),
        bookId: 1,
        startDate: 1700000000000,
      );

      // 1. Open borrowing detail page and open repayment dialog
      await tester.pumpWidget(buildApp(DebtDetailPage(debtId: borrowId), db));
      await settle(tester);

      await tester.tap(find.byKey(const Key('debt_action_repay')));
      await settle(tester);

      // Before selecting funding account, discount field is hidden
      expect(find.byKey(const Key('debt-repay-discount')), findsNothing);

      // Select funding account -> discount field appears
      await tester.tap(find.byKey(const Key('repay_funding_selector')));
      await settle(tester);
      await tester.tap(find.text('招行储蓄卡').last);
      await settle(tester);

      expect(find.byKey(const Key('debt-repay-discount')), findsOneWidget);
      final discountField = tester.widget<TextField>(
        find.byKey(const Key('debt-repay-discount')),
      );
      expect(discountField.decoration?.labelText, '还款优惠/立减（可选）');
      expect(discountField.decoration?.prefixText, '¥ ');

      // Enter principal 400.00 and discount 20.00 -> live preview shows 380.00
      await tester.enterText(
        find.byKey(const Key('repay_principal_input')),
        '400.00',
      );
      await tester.enterText(
        find.byKey(const Key('debt-repay-discount')),
        '20.00',
      );
      await tester.pump();
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt-repay-discount-preview')))
            .data,
        '资金账户实扣 ¥380.00',
      );

      // Save repayment
      await tester.tap(find.byKey(const Key('confirm_repay_button')));
      await settle(tester);

      // Remaining principal: 600.00; bank balance: 6000 - 380 = 5620.00
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_remaining_principal')))
            .data,
        '600.00',
      );
      final bankAfter1 = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(bankId))).getSingle();
      expect(bankAfter1.balanceMinor, BigInt.from(562000));

      // Record tile shows "优惠 20.00 · 实扣 380.00"
      expect(find.text('优惠 20.00 · 实扣 380.00'), findsOneWidget);

      // 2. Tap repayment tile -> edit dialog prefills principal 400.00 & discount 20.00
      await tester.tap(find.widgetWithText(ListTile, '还款'));
      await settle(tester);
      expect(find.text('编辑还款'), findsOneWidget);
      expect(
        tester
            .widget<TextField>(
              find.byKey(const Key('edit_debt_record_amount_input')),
            )
            .controller
            ?.text,
        '400.00',
      );
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('debt-repay-discount')))
            .controller
            ?.text,
        '20.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt-repay-discount-preview')))
            .data,
        '资金账户实扣 ¥380.00',
      );

      // Update discount to 50.00 -> bank refunded +30.00 (5650.00), list updates
      await tester.enterText(
        find.byKey(const Key('debt-repay-discount')),
        '50.00',
      );
      await tester.pump();
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt-repay-discount-preview')))
            .data,
        '资金账户实扣 ¥350.00',
      );
      await tester.tap(
        find.byKey(const Key('confirm_edit_debt_record_button')),
      );
      await settle(tester);

      final bankAfter2 = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(bankId))).getSingle();
      expect(bankAfter2.balanceMinor, BigInt.from(565000));
      expect(find.text('优惠 50.00 · 实扣 350.00'), findsOneWidget);

      // 3. Pure interest dialog hides discount input even after selecting funding account
      await tester.tap(find.byKey(const Key('debt_action_interest_only')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('repay_funding_selector')));
      await settle(tester);
      await tester.tap(find.text('招行储蓄卡').last);
      await settle(tester);
      expect(find.byKey(const Key('debt-repay-discount')), findsNothing);
      await tester.tap(find.text('取消'));
      await settle(tester);

      // 4. Editing borrowIn (type=5) record hides discount input
      final borrowTile = find.widgetWithText(ListTile, '借入');
      await tester.ensureVisible(borrowTile);
      await settle(tester);
      await tester.tap(borrowTile);
      await settle(tester);
      expect(find.text('编辑借入'), findsOneWidget);
      expect(find.byKey(const Key('debt-repay-discount')), findsNothing);
      await tester.tap(find.text('取消'));
      await settle(tester);

      // 5. Lending debt collection dialog hides discount input even after selecting funding account
      await tester.pumpWidget(buildApp(DebtDetailPage(debtId: lendId), db));
      await settle(tester);
      await tester.tap(find.byKey(const Key('debt_action_repay')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('repay_funding_selector')));
      await settle(tester);
      await tester.tap(find.text('招行储蓄卡').last);
      await settle(tester);
      expect(find.byKey(const Key('debt-repay-discount')), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await db.close();
    },
  );

  testWidgets(
    'DebtEditorPage 3-segment selector (借出 | 押金 | 借入) has zero overflow at 360x640 @ 1.35x in Light & Dark and adapts deposit labels',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      for (final brightness in [Brightness.light, Brightness.dark]) {
        final theme = ThemeData(
          colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFF2B6CB0),
            brightness: brightness,
          ),
          useMaterial3: true,
        );

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 640),
              textScaler: TextScaler.linear(1.35),
            ),
            child: buildApp(const DebtEditorPage(), db, theme: theme),
          ),
        );
        await settle(tester);
        expect(tester.takeException(), isNull);

        expect(find.text('借出（应收）'), findsOneWidget);
        expect(find.text('押金（应收）'), findsOneWidget);
        expect(find.text('借入（应付）'), findsOneWidget);

        // Verify all 3 labels sit on the exact same horizontal row (single-line)
        final yLend = tester.getCenter(find.text('借出（应收）')).dy;
        final yDep = tester.getCenter(find.text('押金（应收）')).dy;
        final yBorrow = tester.getCenter(find.text('借入（应付）')).dy;
        expect((yLend - yDep).abs(), lessThan(1.0));
        expect((yDep - yBorrow).abs(), lessThan(1.0));

        // Switch to 押金（应收） and verify adaptive deposit labels
        await tester.tap(find.text('押金（应收）'));
        await settle(tester);
        expect(tester.takeException(), isNull);

        final nameField = tester.widget<TextField>(
          find.byKey(const Key('debt_name_input')),
        );
        expect(nameField.decoration?.labelText, '押金名称 / 对方');
        expect(nameField.decoration?.hintText, '如：租房押金、酒店押金、购物定金');

        final principalField = tester.widget<TextField>(
          find.byKey(const Key('debt_principal_input')),
        );
        expect(principalField.decoration?.labelText, '押金金额');

        final fundingField = tester.widget<TallyAccountSelectField>(
          find.byKey(const Key('debt_funding_selector')),
        );
        expect(fundingField.label, '扣款资金账户（可选）');

        final startDateField = tester.widget<TallyDateFormField>(
          find.byKey(const Key('debt_start_date_tile')),
        );
        expect(startDateField.label, '交押金日期');

        final endDateField = tester.widget<TallyDateFormField>(
          find.byKey(const Key('debt_end_date_tile')),
        );
        expect(endDateField.label, '预计退回日期（可选）');
      }

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await db.close();
    },
  );

  testWidgets(
    'Deposit full UI flow: create deposit -> tonal badge on DebtPage -> _DepositSettleSheet partial refund + deduction to expense -> jump to RecordDetailPage -> reopen rollback',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final bankId = await ledger.createAsset(
        commandId: 'dep-flow-bank',
        name: '招行储蓄卡',
        initial: Money.parse('10000.00'),
      );

      await tester.pumpWidget(buildApp(const DebtPage(), db));
      await settle(tester);

      // 1. Create a 5000.00 deposit ("自如租房押金") deducted from 招行储蓄卡
      await tester.tap(find.byKey(const Key('add_debt_button')));
      await settle(tester);

      await tester.tap(find.text('押金（应收）'));
      await settle(tester);

      await tester.enterText(
        find.byKey(const Key('debt_name_input')),
        '自如租房押金',
      );
      await tester.enterText(
        find.byKey(const Key('debt_principal_input')),
        '5000.00',
      );
      await tester.tap(find.byKey(const Key('debt_funding_selector')));
      await settle(tester);
      await tester.tap(find.text('招行储蓄卡').last);
      await settle(tester);

      final startDateFinder = find.byKey(const Key('debt_start_date_tile'));
      await tester.scrollUntilVisible(
        startDateFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      await tester.tap(startDateFinder);
      await settle(tester);
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);

      await tester.tap(find.byKey(const Key('save_debt_button')));
      await settle(tester);

      // 2. Verify DebtPage auto-switches to 押金 tab, shows '押金' badge, and keeps 借贷 receivable isolated
      expect(find.byKey(const Key('debt_page')), findsOneWidget);
      expect(find.text('自如租房押金'), findsOneWidget);
      expect(find.text('押金'), findsWidgets);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('deposit_total_pending')))
            .data,
        '5000.00',
      );
      await tester.tap(find.byKey(const Key('debt_hub_tab_loans')));
      await settle(tester);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_total_receivable')))
            .data,
        '0.00',
      );
      await tester.tap(find.byKey(const Key('debt_hub_tab_deposits')));
      await settle(tester);

      // 3. Open DebtDetailPage and verify deposit-specific header & actions
      await tester.tap(find.text('自如租房押金'));
      await settle(tester);

      expect(find.text('押金（应收）'), findsOneWidget);
      expect(find.text('待退押金'), findsOneWidget);
      expect(find.text('退回进度'), findsOneWidget);
      expect(find.text('累计交纳'), findsOneWidget);
      expect(find.text('已退金额'), findsOneWidget);
      expect(find.text('已转支出'), findsOneWidget);
      expect(find.text('退回押金'), findsOneWidget);
      expect(find.text('转为支出'), findsOneWidget);
      expect(find.text('追加押金'), findsOneWidget);

      // 4. Open _DepositSettleSheet
      await tester.tap(find.text('退回押金'));
      await settle(tester);

      final refundInput = find.byKey(const Key('deposit_refund_amount_input'));
      expect(tester.widget<TextField>(refundInput).controller?.text, '5000.00');
      expect(
        find.byKey(const Key('deposit_diff_as_expense_switch')),
        findsNothing,
      );

      // Entering 0 hides funding picker and expands full 5000.00 deduction switch
      await tester.enterText(refundInput, '0');
      await tester.pump();
      expect(
        find.byKey(const Key('deposit_refund_funding_selector')),
        findsNothing,
      );
      expect(find.text('将未退差额 5000.00 记为支出并结清'), findsOneWidget);

      // Entering 4800.00 shows funding picker and '将未退差额 200.00 记为支出并结清'
      await tester.enterText(refundInput, '4800.00');
      await tester.pump();
      expect(
        find.byKey(const Key('deposit_refund_funding_selector')),
        findsOneWidget,
      );
      expect(find.text('将未退差额 200.00 记为支出并结清'), findsOneWidget);

      // Select funding account 招行储蓄卡
      await tester.tap(
        find.byKey(const Key('deposit_refund_funding_selector')),
      );
      await settle(tester);
      await tester.tap(find.text('招行储蓄卡').last);
      await settle(tester);

      // Enable '将未退差额 200.00 记为支出并结清' -> category selector expands
      await tester.tap(find.byKey(const Key('deposit_diff_as_expense_switch')));
      await settle(tester);
      expect(
        find.byKey(const Key('deposit_expense_category_selector')),
        findsOneWidget,
      );

      // Test in-sheet EmbeddedRecordDateTimePicker switch and confirm
      final dateField = find.byKey(const Key('deposit_settle_date_field'));
      await tester.ensureVisible(dateField);
      await settle(tester);
      await tester.tap(dateField);
      await settle(tester);
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);

      await tester.tap(find.byKey(const Key('confirm_deposit_settle_button')));
      await settle(tester);

      // 5. Verify settled deposit state, 押金扣损 metric, bank conservation, and jump to deduction bill
      expect(
        find.descendant(
          of: find.byKey(const Key('debt_status_chip')),
          matching: find.text('已结清'),
        ),
        findsOneWidget,
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('debt_total_principal'))).data,
        '5000.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_repaid_principal')))
            .data,
        '4800.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('deposit_deduction_amount')))
            .data,
        '200.00',
      );
      final bankAfterSettle = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(bankId))).getSingle();
      expect(bankAfterSettle.balanceMinor, BigInt.from(980000));

      // Tap deduction bill link -> navigates to RecordDetailPage showing default remark
      await tester.tap(find.byKey(const Key('deposit_deduction_record_link')));
      await settle(tester);
      expect(find.text('自如租房押金押金扣损'), findsWidgets);

      await tester.pageBack();
      await settle(tester);

      // 6. Reopen from top-right menu -> withdraws deduction expense bill and restores 200.00 remaining
      await tester.tap(find.byKey(const Key('debt_detail_menu')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('debt_menu_reopen')));
      await settle(tester);
      await tester.tap(find.text('重新开启').last);
      await settle(tester);

      expect(
        find.descendant(
          of: find.byKey(const Key('debt_status_chip')),
          matching: find.text('进行中'),
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_remaining_principal')))
            .data,
        '200.00',
      );
      expect(
        find.byKey(const Key('deposit_deduction_record_link')),
        findsNothing,
      );
      final expenseRowsLeft = await (db.select(
        db.records,
      )..where((t) => t.type.equals(RecordType.expense))).get();
      expect(expenseRowsLeft, isEmpty);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await db.close();
    },
  );

  testWidgets(
    'DebtEditorPage pins TallyEditorBottomBar error banner, highlights missing fields, auto-scrolls below-the-fold date field, and clears immediately on edit',
    (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      var closed = false;
      Future<void> closeDb() async {
        if (closed) return;
        closed = true;
        await tester.runAsync(db.close);
      }

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        await tester.runAsync(closeDb);
      });

      await tester.pumpWidget(
        buildApp(const DebtEditorPage(initialIsDeposit: true), db),
      );
      await settle(tester);

      // 1. Tap Save at top with all required fields empty
      await tester.tap(find.byKey(const Key('save_debt_button')));
      await tester.pumpAndSettle();

      // Pinned TallyEditorBottomBar banner is immediately visible above Save button
      expect(find.byType(TallyEditorBottomBar), findsOneWidget);
      expect(find.byKey(const Key('debt_editor_error')), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const Key('debt_editor_error'))).data,
        '押金名称须为 1–50 字',
      );
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('debt_name_input')))
            .decoration
            ?.errorText,
        '必填项',
      );
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('debt_principal_input')))
            .decoration
            ?.errorText,
        '须大于 0',
      );
      expect(
        tester
            .widget<TallyDateFormField>(
              find.byKey(const Key('debt_start_date_tile')),
            )
            .errorText,
        '必选项',
      );

      // 2. Typing name & amount clears their field errors and banner immediately
      await tester.enterText(
        find.byKey(const Key('debt_name_input')),
        '公寓租房押金',
      );
      await tester.pump();
      expect(find.byKey(const Key('debt_editor_error')), findsNothing);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('debt_name_input')))
            .decoration
            ?.errorText,
        isNull,
      );

      await tester.enterText(
        find.byKey(const Key('debt_principal_input')),
        '3000',
      );
      await tester.pump();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('debt_principal_input')))
            .decoration
            ?.errorText,
        isNull,
      );

      // 3. Ensure scroll position is at top (0.0), tap Save -> auto-scrolls to missing start date
      final scrollable = tester.state<ScrollableState>(
        find.byType(Scrollable).first,
      );
      scrollable.position.jumpTo(0);
      await tester.pump();
      expect(scrollable.position.pixels, 0.0);

      await tester.tap(find.byKey(const Key('save_debt_button')));
      await tester.pumpAndSettle();

      expect(
        tester.widget<Text>(find.byKey(const Key('debt_editor_error'))).data,
        '请选择交押金日期',
      );
      expect(scrollable.position.pixels, greaterThan(0.0));

      // Picking start date clears error immediately
      await tester.tap(find.byKey(const Key('debt_start_date_tile')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);
      expect(find.byKey(const Key('debt_editor_error')), findsNothing);
      expect(
        tester
            .widget<TallyDateFormField>(
              find.byKey(const Key('debt_start_date_tile')),
            )
            .errorText,
        isNull,
      );

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await closeDb();
    },
  );

  testWidgets(
    'DebtDetailPage & DebtEditorPage edit date-time end-to-end, sync summary startDate <-> initial record, and RecordDetailPage shows 查看所属押金',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final currencyService = CurrencyService(db);
      final debtService = DebtService(db);

      await currencyService.saveCurrency(
        commandId: 'dt-seed-usd',
        code: 'USD',
        name: '美元',
        symbol: r'$',
        price: '7.20',
      );
      final cardId = await ledger.createAsset(
        commandId: 'dt-seed-icbc',
        name: '工商银行信用卡',
        type: AssetType.credit,
        initial: Money.parse('0.00'),
      );
      final depId = await debtService.createDebt(
        commandId: 'dt-seed-gcp-dep',
        subType: AssetType.debtLend,
        name: 'Google Cloud 30美元押金',
        principal: Money.parse('30.00', currency: 'USD'),
        currency: 'USD',
        bookId: 1,
        startDate: DateTime(2026, 11, 6).millisecondsSinceEpoch,
        fundingAssetId: cardId,
        fundingAmount: Money.parse('216.80'),
        countedInNetWorth: false,
        isDeposit: true,
      );

      final allAssets = await db.select(db.assets).get();
      final depRec = (await db.select(db.records).get()).single;
      expect(recordLabel(depRec, const [], allAssets).title, '交押金');

      // 1. RecordDetailPage renders deposit labels and '查看所属押金' jump button (keeping generic edit hidden)
      await tester.pumpWidget(
        buildApp(RecordDetailPage(recordId: depRec.recordId), db),
      );
      await settle(tester);
      expect(find.text('交押金'), findsWidgets);
      expect(find.text('押金项目'), findsOneWidget);
      expect(find.byKey(const Key('edit')), findsNothing);
      expect(find.byKey(const Key('view-debt-project')), findsOneWidget);
      expect(find.text('查看所属押金'), findsOneWidget);

      // 2. Mount DebtDetailPage -> tap '交押金' record -> _EditRecordDialog edits date AND time
      await tester.pumpWidget(buildApp(DebtDetailPage(debtId: depId), db));
      await settle(tester);
      expect(find.textContaining('交押金日期：2026-11-06'), findsOneWidget);
      expect(find.textContaining('2026-11-06 · 工商银行信用卡'), findsOneWidget);

      await tester.tap(find.widgetWithText(ListTile, '交押金'));
      await settle(tester);
      expect(find.text('编辑交押金'), findsOneWidget);
      expect(
        find.byKey(const Key('edit_debt_record_funding_amount_input')),
        findsOneWidget,
      );
      final editDateField = find.byKey(
        const Key('edit_debt_record_date_field'),
      );
      expect(
        tester.widget<TallyDateFormField>(editDateField).valueText,
        '2026-11-06 00:00',
      );

      await tester.tap(editDateField);
      await settle(tester);
      // Pick Nov 10 on calendar, switch to Time wheel, scroll to 14:35, and confirm
      await tester.tap(find.byKey(const Key('datetime-day-10')));
      await tester.pump();
      expect(find.byKey(const Key('datetime-switch-mode-btn')), findsOneWidget);
      await tester.tap(find.byKey(const Key('datetime-switch-mode-btn')));
      await settle(tester);
      final hourWheel = tester.widget<ListWheelScrollView>(
        find.byKey(const Key('datetime-wheel-hour')),
      );
      (hourWheel.controller as FixedExtentScrollController).jumpToItem(14);
      await tester.pump();
      final minWheel = tester.widget<ListWheelScrollView>(
        find.byKey(const Key('datetime-wheel-minute')),
      );
      (minWheel.controller as FixedExtentScrollController).jumpToItem(35);
      await tester.pump();
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);

      expect(
        tester.widget<TallyDateFormField>(editDateField).valueText,
        '2026-11-10 14:35',
      );
      await tester.tap(
        find.byKey(const Key('confirm_edit_debt_record_button')),
      );
      await settle(tester);

      // Both summary card AND record tile now reflect 2026-11-10 14:35, with zero FX drift on card balance!
      expect(find.textContaining('交押金日期：2026-11-10 14:35'), findsOneWidget);
      expect(find.textContaining('2026-11-10 14:35 · 工商银行信用卡'), findsOneWidget);
      final cardAfterRecordEdit = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(cardId))).getSingle();
      expect(cardAfterRecordEdit.balanceMinor, BigInt.from(-21680));

      // 3. Open top-right '编辑信息' (DebtEditorPage), update startDate to Nov 12 (keeping 14:35)
      //    and set same-day endDate Nov 12 -> saves cleanly and syncs initial record!
      await tester.tap(find.byKey(const Key('debt_detail_menu')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('debt_menu_edit')));
      await settle(tester);

      final startTile = find.byKey(const Key('debt_start_date_tile'));
      await tester.scrollUntilVisible(
        startTile,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      expect(
        tester.widget<TallyDateFormField>(startTile).valueText,
        '2026-11-10 14:35',
      );
      await tester.tap(startTile);
      await settle(tester);
      expect(find.byKey(const Key('datetime-switch-mode-btn')), findsOneWidget);
      await tester.tap(find.byKey(const Key('datetime-day-12')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);

      final endTile = find.byKey(const Key('debt_end_date_tile'));
      await tester.tap(endTile);
      await settle(tester);
      await tester.tap(find.byKey(const Key('datetime-day-12')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);

      await tester.tap(find.byKey(const Key('save_debt_button')));
      await settle(tester);

      expect(
        find.textContaining('交押金日期：2026-11-12 14:35 · 预计退回：2026-11-12'),
        findsOneWidget,
      );
      expect(find.textContaining('2026-11-12 14:35 · 工商银行信用卡'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await db.close();
    },
  );

  testWidgets(
    'RecordDetailPage on deposit deduction expense bill shows 查看所属押金 jump button while keeping 编辑 and 删除 active',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);

      final bankId = await ledger.createAsset(
        commandId: 'dep-rec-detail-bank',
        name: '招商储蓄卡',
        initial: Money.parse('6000.00'),
      );
      final expCat = (await db.select(db.recordCategories).get()).firstWhere(
        (c) => c.accountBookId == 1 && c.type == RecordType.expense,
      );
      final tStart = DateTime(2026, 11, 1, 9, 0).millisecondsSinceEpoch;
      final depId = await debtSvc.createDebt(
        commandId: 'dep-rec-detail-create',
        subType: AssetType.debtLend,
        name: '长租公寓押金',
        principal: Money.parse('3000.00'),
        bookId: 1,
        startDate: tStart,
        fundingAssetId: bankId,
        countedInNetWorth: false,
        isDeposit: true,
      );
      final dedId = await debtSvc.settleDeposit(
        commandId: 'dep-rec-detail-settle',
        debtId: depId,
        refundPrincipal: Money.parse('2700.00'),
        operateDate: tStart + 86400000,
        bookId: 1,
        fundingAssetId: bankId,
        recordDiffAsExpense: true,
        expenseCategoryId: expCat.id,
        remark: '退租保洁扣损',
      );

      await tester.pumpWidget(buildApp(RecordDetailPage(recordId: dedId), db));
      await settle(tester);

      expect(find.byKey(const Key('view-debt-project')), findsOneWidget);
      expect(find.text('查看所属押金'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const Key('delete')),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.byKey(const Key('edit')), findsOneWidget);
      expect(find.byKey(const Key('delete')), findsOneWidget);

      // Principal records (`交押金` / `退押金`) of a deduction-settled deposit hide
      // `delete` (`isDeleteLocked == true`) on RecordDetailPage until reopened!
      final principalRecs =
          await (db.select(db.records)..where(
                (t) => t.fromAssetId.equals(depId) | t.toAssetId.equals(depId),
              ))
              .get();
      expect(principalRecs, hasLength(2));
      for (final pr in principalRecs) {
        await tester.pumpWidget(
          buildApp(RecordDetailPage(recordId: pr.recordId), db),
        );
        await settle(tester);
        expect(find.byKey(const Key('view-debt-project')), findsOneWidget);
        expect(find.byKey(const Key('delete')), findsNothing);
      }

      // End-to-end widget edit on an FX (`USD`) deposit deduction bill in
      // RecordEditorPage after changing AND disabling the `USD` rate preserves
      // `sourceCurrency == 'USD'` and `extra_info.curr`!
      final currSvc = CurrencyService(db);
      await currSvc.saveCurrency(
        commandId: 'fx-ded-usd-720',
        code: 'USD',
        name: '美元',
        symbol: r'$',
        price: '7.20',
      );
      final fxDepId = await debtSvc.createDebt(
        commandId: 'fx-ded-dep-create',
        subType: AssetType.debtLend,
        name: '海外服务器押金',
        principal: Money.parse('100.00', currency: 'USD'),
        currency: 'USD',
        bookId: 1,
        startDate: tStart,
        fundingAssetId: bankId,
        fundingAmount: Money.parse('720.00'),
        countedInNetWorth: false,
        isDeposit: true,
      );
      final fxDedId = await debtSvc.settleDeposit(
        commandId: 'fx-ded-dep-settle',
        debtId: fxDepId,
        refundPrincipal: Money.parse('80.00', currency: 'USD'),
        operateDate: tStart + 86400000,
        bookId: 1,
        fundingAssetId: bankId,
        fundingRefundAmount: Money.parse('576.00'),
        recordDiffAsExpense: true,
        expenseCategoryId: expCat.id,
        remark: '流量超额扣损',
      );
      // Change USD rate to 7.05 AND disable USD (`enable = false`)
      await currSvc.saveCurrency(
        commandId: 'fx-ded-usd-705',
        code: 'USD',
        name: '美元',
        symbol: r'$',
        price: '7.05',
      );
      await (db.update(db.currencies)..where((c) => c.code.equals('USD')))
          .write(const CurrenciesCompanion(enable: Value(false)));

      await tester.pumpWidget(
        buildApp(RecordEditorPage(recordId: fxDedId), db),
      );
      await settle(tester);
      expect(find.text('20.00'), findsWidgets);
      await tester.enterText(find.byKey(const Key('remark')), '流量超额扣损（已补开发票）');
      await settle(tester);
      await tester.tap(find.byKey(const Key('editor-quick-save-btn')));
      await settle(tester);

      final savedFxDed = await (db.select(
        db.records,
      )..where((t) => t.recordId.equals(fxDedId))).getSingle();
      expect(savedFxDed.remark, '流量超额扣损（已补开发票）');
      expect(savedFxDed.moneyMinor, BigInt.from(14400));
      final savedSnap = RecordExtra.parse(savedFxDed.extraInfo).currency!;
      expect(savedSnap.sourceCode, 'USD');
      expect(savedSnap.sourceGross, BigInt.from(2000));
      expect(savedSnap.assetCode, 'CNY');
      expect(savedSnap.assetNet, BigInt.from(14400));
      expect(savedSnap.baseAmount, BigInt.from(14400));

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await db.close();
    },
  );

  testWidgets(
    'DebtDetailPage hides delete button and locks principal amount read-only on deduction-settled deposit while keeping funding account, date/time, and remark editable until reopened',
    (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.35;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);

      final bankA = await ledger.createAsset(
        commandId: 'ddp-lock-bank-a',
        name: '招商储蓄卡',
        initial: Money.parse('8000.00'),
      );
      final bankB = await ledger.createAsset(
        commandId: 'ddp-lock-bank-b',
        name: '建设储蓄卡',
        initial: Money.parse('5000.00'),
      );
      final expCat = (await db.select(db.recordCategories).get()).firstWhere(
        (c) => c.accountBookId == 1 && c.type == RecordType.expense,
      );
      final tStart = DateTime(2026, 11, 5, 10, 0).millisecondsSinceEpoch;
      final depId = await debtSvc.createDebt(
        commandId: 'ddp-lock-dep-create',
        subType: AssetType.debtLend,
        name: '公寓租房押金',
        principal: Money.parse('3000.00'),
        bookId: 1,
        startDate: tStart,
        fundingAssetId: bankA,
        countedInNetWorth: false,
        isDeposit: true,
      );
      await debtSvc.settleDeposit(
        commandId: 'ddp-lock-dep-settle',
        debtId: depId,
        refundPrincipal: Money.parse('2600.00'),
        operateDate: tStart + 86400000,
        bookId: 1,
        fundingAssetId: bankA,
        recordDiffAsExpense: true,
        expenseCategoryId: expCat.id,
        remark: '墙面修补扣损',
      );

      final principalRecs =
          await (db.select(db.records)..where(
                (t) => t.fromAssetId.equals(depId) | t.toAssetId.equals(depId),
              ))
              .get();
      final payRec = principalRecs.singleWhere(
        (r) => r.type == RecordType.lendOut,
      );
      final refundRec = principalRecs.singleWhere(
        (r) => r.type == RecordType.collect,
      );

      await tester.pumpWidget(buildApp(DebtDetailPage(debtId: depId), db));
      await settle(tester);
      expect(tester.takeException(), isNull);

      // 1. Both principal rows hide `delete_debt_record_<id>` while deduction-settled!
      expect(
        find.byKey(Key('delete_debt_record_${payRec.recordId}')),
        findsNothing,
      );
      expect(
        find.byKey(Key('delete_debt_record_${refundRec.recordId}')),
        findsNothing,
      );

      // 2. Tap `交押金` row -> opens _EditRecordDialog with read-only principal amount,
      // while funding account, date/time, and remark remain editable!
      final payRowFinder = find.byKey(Key('debt_record_${payRec.recordId}'));
      await tester.scrollUntilVisible(
        payRowFinder,
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      await tester.tap(payRowFinder);
      await settle(tester);
      expect(tester.takeException(), isNull);

      final amountField = tester.widget<TextField>(
        find.byKey(const Key('edit_debt_record_amount_input')),
      );
      expect(amountField.enabled, isFalse);
      expect(amountField.readOnly, isTrue);
      expect(amountField.controller?.text, '3000.00');
      expect(find.text('该押金已按扣损支出结清，如需修改金额请先重新开启'), findsOneWidget);
      expect(
        tester
            .widget<Widget>(
              find.byKey(const Key('edit_debt_record_date_field')),
            )
            .key,
        isNotNull,
      );

      // Switch funding account from 招商储蓄卡 (bankA) to 建设储蓄卡 (bankB) & edit remark
      await tester.tap(
        find.byKey(const Key('edit_debt_record_funding_selector')),
      );
      await settle(tester);
      await tester.tap(find.text('建设储蓄卡').last);
      await settle(tester);
      final remarkFinder = find.byKey(
        const Key('edit_debt_record_remark_input'),
      );
      await tester.ensureVisible(remarkFinder);
      await tester.enterText(remarkFinder, '押金改由建行卡扣款');
      await settle(tester);
      final saveFinder = find.byKey(
        const Key('confirm_edit_debt_record_button'),
      );
      await tester.ensureVisible(saveFinder);
      await tester.tap(saveFinder);
      await settle(tester);
      expect(tester.takeException(), isNull);

      // Balances conserved: bankA had -3000 + 2600 = 7600 -> reversing -3000 restores to 10600;
      // bankB had 5000 -> applying -3000 updates to 2000; principal stays 3000.00!
      final updatedPay = await (db.select(
        db.records,
      )..where((t) => t.recordId.equals(payRec.recordId))).getSingle();
      expect(updatedPay.moneyMinor, BigInt.from(300000));
      expect(updatedPay.fromAssetId, bankB);
      expect(updatedPay.remark, '押金改由建行卡扣款');
      final assetsAfter = await db.select(db.assets).get();
      expect(
        assetsAfter.singleWhere((a) => a.id == bankA).balanceMinor,
        BigInt.from(1060000),
      );
      expect(
        assetsAfter.singleWhere((a) => a.id == bankB).balanceMinor,
        BigInt.from(200000),
      );

      // 3. Reopen the deposit -> delete buttons reappear & principal amount becomes editable!
      await tester.tap(find.byKey(const Key('debt_detail_menu')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('debt_menu_reopen')));
      await settle(tester);
      await tester.tap(find.text('重新开启').last);
      await settle(tester);

      await tester.scrollUntilVisible(
        find.byKey(Key('debt_record_${payRec.recordId}')),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      expect(
        find.byKey(Key('delete_debt_record_${payRec.recordId}')),
        findsOneWidget,
      );
      expect(
        find.byKey(Key('delete_debt_record_${refundRec.recordId}')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(Key('debt_record_${payRec.recordId}')));
      await settle(tester);
      final unlockedAmountField = tester.widget<TextField>(
        find.byKey(const Key('edit_debt_record_amount_input')),
      );
      expect(unlockedAmountField.enabled, isTrue);
      expect(unlockedAmountField.readOnly, isFalse);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await db.close();
    },
  );

  testWidgets(
    'Deposit 转为支出 lifecycle: manual-settle anti-omission shortcut, partial & full conversion, timeline row & delete restore',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);
      final catalog = CatalogService(db);
      final debtSvc = DebtService(db);

      final bankId = await ledger.createAsset(
        commandId: 'conv-bank',
        name: '招商储蓄卡',
        initial: Money.parse('3000.00'),
      );
      final rentCatId = await catalog.createCategory(
        commandId: 'conv-cat-rent',
        accountBookId: 1,
        name: '住房物业',
        type: RecordType.expense,
      );
      await catalog.createTag(commandId: 'conv-tag-1', name: '违约抵扣');
      final depId = await debtSvc.createDebt(
        commandId: 'conv-dep',
        subType: AssetType.debtLend,
        name: '泊寓押金',
        principal: Money.parse('1000.00'),
        bookId: 1,
        startDate: DateTime(2026, 6, 1, 9, 0).millisecondsSinceEpoch,
        fundingAssetId: bankId,
        isDeposit: true,
      );

      await tester.pumpWidget(buildApp(DebtDetailPage(debtId: depId), db));
      await settle(tester);

      // 1. Trigger top-right 手动结清 while remaining deposit > 0 -> opens anti-omission prompt!
      await tester.tap(find.byKey(const Key('debt_detail_menu')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('debt_menu_settle')));
      await settle(tester);

      expect(
        find.byKey(const Key('go_convert_deposit_expense_button')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('confirm_force_settle_deposit_button')),
        findsOneWidget,
      );

      // Tap '去转为支出' -> seamlessly opens _DepositConvertExpenseSheet prefilled with 1000.00!
      await tester.tap(
        find.byKey(const Key('go_convert_deposit_expense_button')),
      );
      await settle(tester);

      final amtInput = find.byKey(const Key('deposit_convert_amount_input'));
      expect(tester.widget<TextField>(amtInput).controller?.text, '1000.00');

      // 2. Partial conversion: convert 300.00 first -> deposit stays 进行中 with 700.00 remaining
      await tester.enterText(amtInput, '300.00');
      await tester.pump();
      await tester.tap(
        find.byKey(const Key('deposit_convert_category_selector')),
      );
      await settle(tester);
      await tester.scrollUntilVisible(
        find.text('住房物业').last,
        150,
        scrollable: find.byType(Scrollable).last,
      );
      await settle(tester);
      await tester.tap(find.text('住房物业').last);
      await settle(tester);

      await tester.tap(find.byKey(const Key('confirm_deposit_convert_button')));
      await settle(tester);

      expect(
        find.descendant(
          of: find.byKey(const Key('debt_status_chip')),
          matching: find.text('进行中'),
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_remaining_principal')))
            .data,
        '700.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('deposit_deduction_amount')))
            .data,
        '300.00',
      );
      expect(find.text('转为支出 · 住房物业'), findsOneWidget);

      // Verify bank balance was NEVER deducted a second time (3000 - 1000 = 2000.00)
      final bankMid = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(bankId))).getSingle();
      expect(bankMid.balanceMinor, BigInt.from(200000));
      final firstExp = await (db.select(
        db.records,
      )..where((t) => t.recordCatId.equals(rentCatId))).getSingle();
      expect(firstExp.remark, '泊寓押金转为支出');

      // 3. Full remaining conversion: convert 700.00 -> auto-settles deposit to 0.00!
      await tester.tap(find.byKey(const Key('deposit_action_convert_expense')));
      await settle(tester);
      expect(
        tester
            .widget<TextField>(
              find.byKey(const Key('deposit_convert_amount_input')),
            )
            .controller
            ?.text,
        '700.00',
      );
      await tester.tap(find.byKey(const Key('confirm_deposit_convert_button')));
      await settle(tester);

      expect(
        find.descendant(
          of: find.byKey(const Key('debt_status_chip')),
          matching: find.text('已结清'),
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_remaining_principal')))
            .data,
        '0.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('deposit_deduction_amount')))
            .data,
        '1000.00',
      );
      expect(
        find.byKey(const Key('deposit_deduction_multi_summary')),
        findsOneWidget,
      );

      // 4. Delete the 700.00 converted expense bill from timeline -> restores 700.00 & reopens deposit!
      final allExps = await (db.select(
        db.records,
      )..where((t) => t.type.equals(RecordType.expense))).get();
      expect(allExps.length, 2);
      final secondExp = allExps.singleWhere(
        (r) => r.moneyMinor == BigInt.from(70000),
      );
      final delSecondBtn = find.byKey(
        Key('delete_debt_record_${secondExp.recordId}'),
      );
      await tester.scrollUntilVisible(
        delSecondBtn,
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      await tester.tap(delSecondBtn);
      await settle(tester);
      await tester.tap(find.text('删除').last);
      await settle(tester);

      expect(
        find.descendant(
          of: find.byKey(const Key('debt_status_chip')),
          matching: find.text('进行中'),
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_remaining_principal')))
            .data,
        '700.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('deposit_deduction_amount')))
            .data,
        '300.00',
      );

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await db.close();
    },
  );

  testWidgets('AssetsPage independent 押金 group & ArchivedAssetsSheet 押金 label', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    final ledger = LedgerService(db);
    final debtSvc = DebtService(db);

    final bankId = await ledger.createAsset(
      commandId: 'ap-bank',
      name: '工商储蓄卡',
      initial: Money.parse('5000.00'),
    );
    await debtSvc.createDebt(
      commandId: 'ap-loan',
      subType: AssetType.debtLend,
      name: '借给同事',
      principal: Money.parse('600.00'),
      bookId: 1,
      startDate: DateTime(2026, 5, 10, 10, 0).millisecondsSinceEpoch,
      fundingAssetId: bankId,
      isDeposit: false,
    );

    await tester.pumpWidget(buildApp(const AssetsPage(), db));
    await settle(tester);

    // Quick bar shows 4-char '借贷押金'; 'deposits' group is hidden when no deposit exists!
    expect(find.text('借贷押金'), findsOneWidget);
    expect(find.byKey(const Key('asset-group-header-debts')), findsOneWidget);
    expect(find.byKey(const Key('asset-group-header-deposits')), findsNothing);

    // Create an active deposit -> independent '押金' group appears!
    final depId = await debtSvc.createDebt(
      commandId: 'ap-dep',
      subType: AssetType.debtLend,
      name: '亚朵酒店押金',
      principal: Money.parse('400.00'),
      bookId: 1,
      startDate: DateTime(2026, 5, 11, 10, 0).millisecondsSinceEpoch,
      fundingAssetId: bankId,
      isDeposit: true,
    );
    await settle(tester);

    expect(
      find.byKey(const Key('asset-group-header-deposits')),
      findsOneWidget,
    );
    expect(find.text('亚朵酒店押金'), findsOneWidget);

    // Refund the deposit -> settles & moves to ArchivedAssetsSheet with '押金' label (never '借出')
    await debtSvc.settleDeposit(
      commandId: 'ap-dep-refund',
      debtId: depId,
      refundPrincipal: Money.parse('400.00'),
      operateDate: DateTime(2026, 5, 12, 11, 0).millisecondsSinceEpoch,
      bookId: 1,
      fundingAssetId: bankId,
    );
    await settle(tester);

    expect(find.byKey(const Key('asset-group-header-deposits')), findsNothing);
    final archivedBtn = find.byKey(const Key('toggle-hidden-assets'));
    await tester.scrollUntilVisible(
      archivedBtn,
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await settle(tester);
    await tester.tap(archivedBtn);
    await settle(tester);

    expect(find.byKey(Key('archived-asset-$depId')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(Key('archived-asset-$depId')),
        matching: find.text('押金'),
      ),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox());
    await settle(tester);
    await tester.pump(const Duration(seconds: 1));
    await db.close();
  });

  testWidgets(
    'RecordEditorPage in-place quick entry for 借贷 (借出/借入/还款立减) & 押金 (交押金/退押金)',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final ledger = LedgerService(db);

      final bankId = await ledger.createAsset(
        commandId: 'qe-bank',
        name: '招行一卡通',
        initial: Money.parse('2000.00'),
      );

      // 1. Open RecordEditorPage in create mode -> verify 借贷 & 押金 chips exist
      await tester.pumpWidget(
        buildApp(RecordEditorPage(initialAsset: bankId), db),
      );
      await settle(tester);

      expect(find.byKey(const Key('type-101')), findsOneWidget);
      expect(find.byKey(const Key('type-102')), findsOneWidget);

      // Switch to 押金 -> 交押金 500.00 via calculator expression '200+300' and 再记!
      await tester.tap(find.byKey(const Key('type-102')));
      await settle(tester);

      // Irrelevant pills (tags / images / excludeBudget / excludeExIn) are hidden
      expect(find.byKey(const Key('editor-tags-pill')), findsNothing);
      expect(find.byKey(const Key('editor-images-pill')), findsNothing);
      expect(find.byKey(const Key('editor-exclude-budget-pill')), findsNothing);

      await tester.enterText(
        find.byKey(const Key('quick_deposit_name_input')),
        '全季酒店押金',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('amount-tap-area')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('keypad-2')));
      await tester.tap(find.byKey(const Key('keypad-0')));
      await tester.tap(find.byKey(const Key('keypad-0')));
      await tester.tap(find.byKey(const Key('editor-op-add')));
      await tester.tap(find.byKey(const Key('keypad-3')));
      await tester.tap(find.byKey(const Key('keypad-0')));
      await tester.tap(find.byKey(const Key('keypad-0')));
      await tester.pump();

      await tester.tap(find.byKey(const Key('save-and-new')));
      await settle(tester);

      // Verify deposit created with 500.00 and bank deducted to 1500.00!
      final allDebts1 = await (db.select(
        db.assets,
      )..where((t) => t.type.equals(AssetType.debt))).get();
      expect(allDebts1.length, 1);
      expect(allDebts1.single.name, '全季酒店押金');
      expect(allDebts1.single.balanceMinor, BigInt.from(50000));
      final bank1 = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(bankId))).getSingle();
      expect(bank1.balanceMinor, BigInt.from(150000));

      // 2. Switch segment to 退押金 -> auto-fills 500.00 -> save & new settles deposit and restores bank to 2000.00!
      await tester.tap(find.byKey(const Key('quick_deposit_seg_refund')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('save-and-new')));
      await settle(tester);

      final settledDep = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(allDebts1.single.id))).getSingle();
      expect(settledDep.status, AssetStatus.settled);
      expect(settledDep.balanceMinor, BigInt.zero);
      final bank2 = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(bankId))).getSingle();
      expect(bank2.balanceMinor, BigInt.from(200000));

      // 3. Switch to 借贷 -> 借入 800.00 ('朋友周转'), then 还款 800.00!
      await tester.tap(find.byKey(const Key('type-101')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('quick_debt_seg_borrow')));
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('quick_debt_name_input')),
        '朋友周转',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('amount-tap-area')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('keypad-8')));
      await tester.tap(find.byKey(const Key('keypad-0')));
      await tester.tap(find.byKey(const Key('keypad-0')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('save-and-new')));
      await settle(tester);

      final bank3 = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(bankId))).getSingle();
      expect(bank3.balanceMinor, BigInt.from(280000));

      // Switch to 还款 -> discount pill appears -> tap 填入全额 -> save!
      await tester.tap(find.byKey(const Key('quick_debt_seg_repay')));
      await settle(tester);
      expect(find.byKey(const Key('editor-discount-pill')), findsOneWidget);
      await tester.tap(find.byKey(const Key('quick_debt_fill_remaining_btn')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('save')));
      await settle(tester);

      final borrowRow = await (db.select(
        db.assets,
      )..where((t) => t.name.equals('朋友周转'))).getSingle();
      expect(borrowRow.status, AssetStatus.settled);
      expect(borrowRow.balanceMinor, BigInt.zero);
      final bank4 = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(bankId))).getSingle();
      expect(bank4.balanceMinor, BigInt.from(200000));

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await db.close();
    },
  );

  testWidgets(
    'RecordEditorPage cross-currency quick debt repayment validates discount in funding currency and clears discount on 不选账户',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final db = AppDatabase(NativeDatabase.memory());
      var closed = false;
      Future<void> closeDb() async {
        if (closed) return;
        closed = true;
        await db.close();
      }

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        await tester.runAsync(closeDb);
      });
      final ledger = LedgerService(db);
      final currSvc = CurrencyService(db);
      final debtSvc = DebtService(db);

      await currSvc.saveCurrency(
        commandId: 'qe-fx-usd',
        code: 'USD',
        name: '美元',
        symbol: r'$',
        price: '8.00',
      );
      final bankId = await ledger.createAsset(
        commandId: 'qe-fx-bank',
        name: '招行一卡通',
        initial: Money.parse('2000.00'),
      );
      await debtSvc.createDebt(
        commandId: 'qe-fx-borrow',
        subType: AssetType.debtBorrow,
        name: '海外差旅借入',
        principal: Money.parse('100.00', currency: 'USD'),
        currency: 'USD',
        bookId: 1,
        startDate: DateTime(2026, 7, 1, 10, 0).millisecondsSinceEpoch,
      );

      await tester.pumpWidget(
        buildApp(
          RecordEditorPage(
            initialType: kQuickEditorTypeDebt,
            initialAsset: bankId,
          ),
          db,
        ),
      );
      await settle(tester);

      await tester.tap(find.byKey(const Key('quick_debt_seg_repay')));
      await settle(tester);
      final fillBtn = find.byKey(const Key('quick_debt_fill_remaining_btn'));
      await tester.ensureVisible(fillBtn);
      await settle(tester);
      await tester.tap(fillBtn);
      await settle(tester);

      // 100.00 USD @ 8.00 = 800.00 CNY gross funding amount:
      // 850.00 CNY (> 800.00) must be rejected; 150.00 CNY (> 100 raw USD units, <= 800.00 CNY) must pass!
      final discPill = find.byKey(const Key('editor-discount-pill'));
      await tester.ensureVisible(discPill);
      await settle(tester);
      await tester.tap(discPill);
      await settle(tester);

      await tester.enterText(find.byKey(const Key('discount')), '850.00');
      await tester.tap(find.byKey(const Key('discount-confirm-btn')));
      await tester.pump();
      expect(find.text('优惠金额不能大于原金额'), findsOneWidget);

      await tester.enterText(find.byKey(const Key('discount')), '150.00');
      await tester.tap(find.byKey(const Key('discount-confirm-btn')));
      await settle(tester);
      expect(find.text('优惠 ¥150.00'), findsOneWidget);

      // Switching funding account to 不选账户 clears active discount automatically without deadlock
      await tester.tap(find.byKey(const Key('asset')));
      await settle(tester);
      await tester.tap(find.text('不选账户').last);
      await settle(tester);
      expect(find.text('优惠 ¥150.00'), findsNothing);

      // Re-select 招行一卡通, apply 150.00 CNY discount, and save
      await tester.tap(find.byKey(const Key('asset')));
      await settle(tester);
      await tester.tap(find.text('招行一卡通').last);
      await settle(tester);

      await tester.ensureVisible(discPill);
      await settle(tester);
      await tester.tap(discPill);
      await settle(tester);
      await tester.enterText(find.byKey(const Key('discount')), '150.00');
      await tester.tap(find.byKey(const Key('discount-confirm-btn')));
      await settle(tester);

      await tester.tap(find.byKey(const Key('save')));
      await settle(tester);

      final borrowRow = await (db.select(
        db.assets,
      )..where((t) => t.name.equals('海外差旅借入'))).getSingle();
      expect(borrowRow.status, AssetStatus.settled);
      expect(borrowRow.balanceMinor, BigInt.zero);

      final bankAfter = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(bankId))).getSingle();
      // 2000.00 - (800.00 - 150.00) = 1350.00 CNY
      expect(bankAfter.balanceMinor, BigInt.from(135000));

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await closeDb();
    },
  );

  testWidgets(
    '360x640 @ 1.35x large-font & *** privacy guard across DebtPage, DebtDetailPage, AssetsPage deposits group, and RecordEditorPage quick entry + invalid initialType fallback',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final db = AppDatabase(NativeDatabase.memory());
      var closed = false;
      Future<void> closeDb() async {
        if (closed) return;
        closed = true;
        await db.close();
      }

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        await tester.runAsync(closeDb);
      });
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);

      final bankId = await ledger.createAsset(
        commandId: 'priv-360-bank',
        name: '招商储蓄卡',
        initial: Money.parse('6000.00'),
      );
      await debtSvc.createDebt(
        commandId: 'priv-360-loan',
        subType: AssetType.debtLend,
        name: '同事周转借款超长名称测试',
        principal: Money.parse('1200.00'),
        bookId: 1,
        startDate: DateTime(2026, 8, 1, 9, 0).millisecondsSinceEpoch,
        fundingAssetId: bankId,
        isDeposit: false,
      );
      final depId = await debtSvc.createDebt(
        commandId: 'priv-360-dep',
        subType: AssetType.debtLend,
        name: '长租公寓房屋押金超长名称测试',
        principal: Money.parse('1000.00'),
        bookId: 1,
        startDate: DateTime(2026, 8, 2, 9, 0).millisecondsSinceEpoch,
        fundingAssetId: bankId,
        isDeposit: true,
      );
      final expCat = (await db.select(db.recordCategories).get()).firstWhere(
        (c) => c.accountBookId == 1 && c.type == RecordType.expense,
      );
      await debtSvc.convertDepositToExpense(
        commandId: 'priv-360-conv',
        debtId: depId,
        amount: Money.parse('300.00'),
        operateDate: DateTime(2026, 8, 3, 10, 0).millisecondsSinceEpoch,
        bookId: 1,
        expenseCategoryId: expCat.id,
      );

      // Mask the deposit account via per-account privacy prefs
      await saveAssetListDisplayPrefs(
        db,
        AssetListDisplayPrefs(hiddenAmountAssetIds: {depId}),
      );

      Widget wrap360(Widget child) => MediaQuery(
        data: const MediaQueryData(
          size: Size(360, 640),
          textScaler: TextScaler.linear(1.35),
        ),
        child: buildApp(child, db),
      );

      // 1. DebtPage (借贷 & 押金 tabs) at 360x640 @ 1.35x: zero overflow & no '已转支出' leak on masked deposit!
      await tester.pumpWidget(wrap360(const DebtPage()));
      await settle(tester);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('debt_hub_tab_deposits')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('deposit_total_pending')))
            .data,
        '***',
      );
      expect(find.textContaining('已转支出 '), findsNothing);
      expect(find.textContaining('700.00'), findsNothing);
      expect(find.textContaining('300.00'), findsNothing);

      // 2. DebtDetailPage + 3-button manual-settle sheet + _DepositConvertExpenseSheet at 360x640 @ 1.35x
      await tester.pumpWidget(wrap360(DebtDetailPage(debtId: depId)));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('debt_remaining_principal')))
            .data,
        '***',
      );

      await tester.tap(find.byKey(const Key('debt_detail_menu')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('debt_menu_settle')));
      await settle(tester);
      expect(tester.takeException(), isNull);

      await tester.tap(
        find.byKey(const Key('go_convert_deposit_expense_button')),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);
      // Close sheet
      Navigator.of(
        tester.element(find.byKey(const Key('deposit_convert_amount_input'))),
      ).pop();
      await settle(tester);

      // 3. AssetsPage standalone 'deposits' group at 360x640 @ 1.35x
      await tester.pumpWidget(wrap360(const AssetsPage()));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('asset-group-header-deposits')),
        findsOneWidget,
      );

      // 4. RecordEditorPage invalid initialType fallback (999 -> expense) + 借贷/押金 quick entry at 360x640 @ 1.35x
      await tester.pumpWidget(
        wrap360(const RecordEditorPage(initialType: 999)),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('type-101')), findsOneWidget);
      expect(find.byKey(const Key('type-102')), findsOneWidget);

      await tester.tap(find.byKey(const Key('type-101')));
      await settle(tester);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('type-102')));
      await settle(tester);
      expect(tester.takeException(), isNull);

      // Switch to 退押金: masked deposit must NOT auto-fill or leak 700.00!
      await tester.tap(find.byKey(const Key('quick_deposit_seg_refund')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('700.00'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await closeDb();
    },
  );

  testWidgets(
    'RecordEditorPage quick 借贷/押金 再记 cleans staged images & resets tags/discount across tab switches, and 360x640 @ 1.5x max balance 88888888888.00 never overflows on DebtPage or DebtDetailPage',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      var dbClosed = false;
      Future<void> closeDb() async {
        if (!dbClosed) {
          dbClosed = true;
          await db.close();
        }
      }

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        await tester.runAsync(closeDb);
      });
      final attDir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('quick_debt_att_'),
      );
      addTearDown(() async {
        if (attDir != null && attDir.existsSync()) {
          attDir.deleteSync(recursive: true);
        }
      });

      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);
      final catalog = CatalogService(db);
      final bankId = await ledger.createAsset(
        commandId: 'qclean-bank',
        name: '工商储蓄卡',
        initial: Money.parse('90000000000.00'),
      );
      await catalog.createTag(commandId: 'qclean-tag', name: '临时标签');
      await debtSvc.createDebt(
        commandId: 'qclean-borrow',
        subType: AssetType.debtBorrow,
        name: '周转借款',
        principal: Money.parse('200.00'),
        bookId: 1,
        startDate: DateTime(2026, 11, 1).millisecondsSinceEpoch,
        fundingAssetId: bankId,
      );

      final fileAccess = FileAccess(
        onPickBytes: (_) async =>
            SelectedBytes('staged_quick.png', _tinyValidPng),
      );
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            attachmentDirectoryOverrideProvider.overrideWithValue(
              () async => attDir!,
            ),
            attachmentFileAccessProvider.overrideWithValue(fileAccess),
          ],
          child: const MaterialApp(home: RecordEditorPage()),
        ),
      );
      await settle(tester);

      // 1. In 支出: stage an image, select tag, set discount 15.00 with 不选账户
      await tester.tap(find.byKey(const Key('editor-images-pill')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('att-strip-add-btn')));
      await settle(tester);
      final stagedBefore = await tester.runAsync(
        () async => attDir!.listSync().whereType<File>().toList(),
      );
      expect(stagedBefore, isNotEmpty);

      await tester.tap(find.byKey(const Key('editor-tags-pill')));
      await settle(tester);
      await tester.tap(find.text('临时标签'));
      await settle(tester);
      await tester.tap(find.text('完成'));
      await settle(tester);
      expect(find.text('临时标签'), findsOneWidget);

      await tester.tap(find.byKey(const Key('asset')));
      await settle(tester);
      await tester.tap(find.text('不选账户').last);
      await settle(tester);

      await tester.tap(find.byKey(const Key('keypad-1')));
      await tester.tap(find.byKey(const Key('keypad-0')));
      await tester.tap(find.byKey(const Key('keypad-0')));
      await settle(tester);
      final discPill = find.byKey(const Key('editor-discount-pill'));
      await tester.ensureVisible(discPill);
      await settle(tester);
      await tester.tap(discPill);
      await settle(tester);
      await tester.enterText(find.byKey(const Key('discount')), '15.00');
      await tester.tap(find.byKey(const Key('discount-confirm-btn')));
      await settle(tester);
      expect(find.textContaining('优惠 '), findsOneWidget);

      // 2. Switch to 借贷 -> 还款: discount from 支出 MUST be cleared (no 不选账户 deadlock)!
      await tester.tap(find.byKey(const Key('type-101')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('quick_debt_seg_repay')));
      await settle(tester);
      expect(find.textContaining('优惠 '), findsNothing);

      // 3. Switch to 押金, create a deposit via 再记 (`save-and-new`):
      //    staged orphan image file MUST be deleted from disk & tags reset!
      await tester.tap(find.byKey(const Key('type-102')));
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('quick_deposit_name_input')),
        '共享单车押金',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settle(tester);
      await tester.tap(find.byKey(const Key('save-and-new')));
      await settle(tester);

      final stagedAfterReset = await tester.runAsync(
        () async => attDir!.listSync().whereType<File>().toList(),
      );
      expect(stagedAfterReset, isEmpty);

      // Switch back to 支出: neither staged photo nor '临时标签' leaked!
      final expTypeChip = find.byKey(const Key('type-0'));
      await tester.ensureVisible(expTypeChip);
      await settle(tester);
      await tester.tap(expTypeChip);
      await settle(tester);
      expect(find.byKey(const Key('editor-tags-pill')), findsOneWidget);
      expect(find.text('临时标签'), findsNothing);

      // 4. Max balance 88888888888.00 + 押金 badge at 360x640 @ 1.5x on DebtPage & DebtDetailPage: zero overflow!
      final maxDepId = await debtSvc.createDebt(
        commandId: 'qclean-max-dep',
        subType: AssetType.debtLend,
        name: '超长名称大型设备履约保证押金项目测试',
        principal: Money.parse('88888888888.00'),
        bookId: 1,
        startDate: DateTime(2026, 11, 5).millisecondsSinceEpoch,
        fundingAssetId: bankId,
        isDeposit: true,
      );

      Widget wrap360At150(Widget child) => MediaQuery(
        data: const MediaQueryData(
          size: Size(360, 640),
          textScaler: TextScaler.linear(1.5),
        ),
        child: buildApp(child, db),
      );

      await tester.pumpWidget(wrap360At150(const DebtPage(initialTab: 1)));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('88888888888.00'), findsWidgets);

      await tester.pumpWidget(wrap360At150(DebtDetailPage(debtId: maxDepId)));
      await settle(tester);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await closeDb();
    },
  );

  testWidgets(
    'Riverpod ref.watch lifecycle & *** privacy guards on DebtDetailPage sheets, RecordEditorPage quick deposit, and cross-currency conversion dialog copy',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      var closed = false;
      Future<void> closeDb() async {
        if (!closed) {
          closed = true;
          await db.close();
        }
      }

      addTearDown(closeDb);
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);
      final currencySvc = CurrencyService(db);
      final settingsSvc = AppSettingsService(db);

      await currencySvc.saveCurrency(
        commandId: 'audit-usd',
        code: 'USD',
        name: '美元',
        symbol: r'$',
        price: '8.00',
      );

      final bankId = await ledger.createAsset(
        commandId: 'audit-bank-cny',
        name: '招行储蓄卡',
        initial: Money.parse('10000.00'),
      );
      final depOpenId = await debtSvc.createDebt(
        commandId: 'audit-dep-open',
        subType: AssetType.debtLend,
        name: '明文押金A',
        principal: Money.parse('642.50'),
        bookId: 1,
        startDate: DateTime(2026, 6, 1, 9, 0).millisecondsSinceEpoch,
        fundingAssetId: bankId,
        isDeposit: true,
      );
      final depMaskedId = await debtSvc.createDebt(
        commandId: 'audit-dep-masked',
        subType: AssetType.debtLend,
        name: '隐私押金B',
        principal: Money.parse('987.65'),
        bookId: 1,
        startDate: DateTime(2026, 6, 2, 9, 0).millisecondsSinceEpoch,
        fundingAssetId: bankId,
        isDeposit: true,
      );
      final usdBorrowId = await debtSvc.createDebt(
        commandId: 'audit-usd-borrow',
        subType: AssetType.debtBorrow,
        name: '美元借款C',
        principal: Money.parse('123.45', currency: 'USD'),
        bookId: 1,
        startDate: DateTime(2026, 6, 3, 9, 0).millisecondsSinceEpoch,
        fundingAssetId: noRef,
        currency: 'USD',
      );

      await saveAssetListDisplayPrefs(
        db,
        AssetListDisplayPrefs(hiddenAmountAssetIds: {depMaskedId}),
      );

      // 1. RecordEditorPage quick deposit: toggling 交押金 -> 退押金 & switching target deposit
      //    must NOT trigger Riverpod `ref.watch` outside `build()`, must prefill unmasked
      //    deposit (642.50), and must NOT prefill masked deposit (987.65)!
      await tester.pumpWidget(
        buildApp(const RecordEditorPage(initialType: 102), db),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);

      // `depMaskedId` was created second so `nextSort = min(sort) - 1` places it first!
      // Toggling 交押金 -> 退押金 must NOT prefill masked `depMaskedId` (987.65) and must NOT throw `ref.watch` error!
      await tester.tap(find.byKey(const Key('quick_deposit_seg_refund')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('amount')))
            .controller!
            .text,
        isEmpty,
      );
      expect(find.textContaining('987.65'), findsNothing);
      expect(
        find.byKey(const Key('quick_deposit_fill_remaining_btn')),
        findsNothing,
      );

      // Switching selector to unmasked `明文押金A` prefills 642.50 cleanly
      await tester.tap(find.byKey(const Key('quick_deposit_target_selector')));
      await settle(tester);
      await tester.tap(find.text('明文押金A').last);
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('amount')))
            .controller!
            .text,
        '642.50',
      );
      expect(find.textContaining('642.50'), findsWidgets);

      // Clear keypad amount, then switch selector back to masked `隐私押金B` -> stays empty!
      final clearKey = find.byKey(const Key('keypad-backspace'));
      await tester.longPress(clearKey);
      await settle(tester);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('amount')))
            .controller!
            .text,
        isEmpty,
      );
      await tester.tap(find.byKey(const Key('quick_deposit_target_selector')));
      await settle(tester);
      await tester.tap(find.text('隐私押金B').last);
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('amount')))
            .controller!
            .text,
        isEmpty,
      );
      expect(find.textContaining('987.65'), findsNothing);
      expect(
        find.byKey(const Key('quick_deposit_fill_remaining_btn')),
        findsNothing,
      );

      // 2. Quick-entry cross-currency conversion dialog copy (`借出`, `还款`, `交押金`)
      //    must show '折合入账（CNY）' instead of '转入金额（CNY）', while preserving gross recalc!
      await tester.tap(find.byKey(const Key('type-101')));
      await settle(tester);
      // Select CNY funding account + USD currency for `借出`
      await tester.tap(find.byKey(const Key('asset')));
      await settle(tester);
      await tester.tap(find.text('招行储蓄卡').last);
      await settle(tester);
      final currPill = find.byKey(const Key('editor-currency-pill'));
      await tester.ensureVisible(currPill);
      await settle(tester);
      await tester.tap(currPill);
      await settle(tester);
      await tester.tap(find.byKey(const Key('currency-option-USD')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('keypad-5')));
      await tester.tap(find.byKey(const Key('keypad-0')));
      await settle(tester);

      await tester.tap(find.byKey(const Key('converted-summary-tap')));
      await settle(tester);
      expect(find.text('折合入账（CNY）'), findsWidgets);
      expect(find.text('转入金额（CNY）'), findsNothing);
      await tester.tap(find.text('取消').last);
      await settle(tester);

      // Also verify `借贷 -> 还款` cross-currency with CNY discount: still shows '折合入账（CNY）'
      // and clicking '按汇率算' recalculates gross 50 USD -> 400.00 CNY without subtracting CNY discount!
      await tester.tap(find.byKey(const Key('quick_debt_seg_repay')));
      await settle(tester);
      await tester.longPress(find.byKey(const Key('keypad-backspace')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('keypad-5')));
      await tester.tap(find.byKey(const Key('keypad-0')));
      await settle(tester);
      final discPill = find.byKey(const Key('editor-discount-pill'));
      await tester.ensureVisible(discPill);
      await settle(tester);
      await tester.tap(discPill);
      await settle(tester);
      await tester.enterText(find.byKey(const Key('discount')), '10.00');
      await tester.tap(find.byKey(const Key('discount-confirm-btn')));
      await settle(tester);

      await tester.tap(find.byKey(const Key('converted-summary-tap')));
      await settle(tester);
      expect(find.text('折合入账（CNY）'), findsWidgets);
      expect(find.text('转入金额（CNY）'), findsNothing);
      await tester.enterText(find.byKey(const Key('converted')), '410.00');
      await settle(tester);
      await tester.tap(find.byKey(const Key('auto-convert-btn')));
      await settle(tester);
      final convField = tester.widget<TextField>(
        find.byKey(const Key('converted')),
      );
      expect(convField.controller!.text, '400.00');
      await tester.tap(find.text('取消').last);
      await settle(tester);

      // Also verify `押金 -> 交押金` cross-currency (USD deposit paid from CNY bank) shows '折合入账（CNY）'
      await tester.tap(find.byKey(const Key('type-102')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('quick_deposit_seg_pay')));
      await settle(tester);
      await tester.ensureVisible(currPill);
      await settle(tester);
      await tester.tap(currPill);
      await settle(tester);
      await tester.tap(find.byKey(const Key('currency-option-USD')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('converted-summary-tap')));
      await settle(tester);
      expect(find.text('折合入账（CNY）'), findsWidgets);
      expect(find.text('转入金额（CNY）'), findsNothing);
      await tester.tap(find.text('取消').last);
      await settle(tester);

      // 3. DebtDetailPage on per-account masked deposit (`depMaskedId`, 987.65):
      //    - Manual settle guard opens with zero `ref.watch` lifecycle error and shows '***'
      //    - `_DepositConvertExpenseSheet` & `_DepositSettleSheet` never prefill or leak 987.65 / diffMinor!
      await tester.pumpWidget(
        buildApp(DebtDetailPage(debtId: depMaskedId), db),
      );
      await settle(tester);
      expect(find.text('987.65'), findsNothing);

      await tester.tap(find.byKey(const Key('debt_detail_menu')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('debt_menu_settle')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.textContaining('当前仍有待退押金 ***'), findsOneWidget);
      expect(find.textContaining('987.65'), findsNothing);
      await tester.tap(find.text('取消').last);
      await settle(tester);

      // Open `_DepositConvertExpenseSheet`
      await tester.tap(find.byKey(const Key('deposit_action_convert_expense')));
      await settle(tester);
      final convAmtField = tester.widget<TextField>(
        find.byKey(const Key('deposit_convert_amount_input')),
      );
      expect(convAmtField.controller!.text, isEmpty);
      expect(find.textContaining('当前待退押金 ***'), findsOneWidget);
      expect(find.textContaining('987.65'), findsNothing);
      await tester.tap(find.text('取消').last);
      await settle(tester);

      // Open `_DepositSettleSheet`
      await tester.tap(find.byKey(const Key('debt_action_repay')));
      await settle(tester);
      final refundAmtField = tester.widget<TextField>(
        find.byKey(const Key('deposit_refund_amount_input')),
      );
      expect(refundAmtField.controller!.text, isEmpty);
      expect(find.textContaining('待退押金 ***'), findsOneWidget);
      expect(find.textContaining('987.65'), findsNothing);
      // Enter partial refund 100.00 -> diff 887.65 MUST stay masked as '***'!
      await tester.enterText(
        find.byKey(const Key('deposit_refund_amount_input')),
        '100.00',
      );
      await settle(tester);
      expect(find.text('将未退差额 *** 记为支出并结清'), findsOneWidget);
      expect(find.textContaining('887.65'), findsNothing);
      expect(find.textContaining('987.65'), findsNothing);
      await tester.tap(find.text('取消').last);
      await settle(tester);

      // 4. Enable global `hideAssetMoney: true` and open `_RepayDialog` on `usdBorrowId` (123.45):
      //    principal must NOT be prefilled in plaintext!
      final curSettings = await settingsSvc.getSettings();
      await settingsSvc.saveSettings(
        commandId: 'audit-global-hide-on',
        settings: curSettings.copyWith(hideAssetMoney: true),
      );
      await tester.pumpWidget(
        buildApp(DebtDetailPage(debtId: usdBorrowId), db),
      );
      await settle(tester);
      expect(find.text('123.45'), findsNothing);

      await tester.tap(find.byKey(const Key('debt_action_repay')));
      await settle(tester);
      final repayField = tester.widget<TextField>(
        find.byKey(const Key('repay_principal_input')),
      );
      expect(repayField.controller!.text, isEmpty);
      expect(find.textContaining('123.45'), findsNothing);
      await tester.tap(find.text('取消').last);
      await settle(tester);

      // `pureInterestOnly` still prefills '0' without leaking 123.45
      await tester.tap(find.byKey(const Key('debt_action_interest_only')));
      await settle(tester);
      expect(find.textContaining('123.45'), findsNothing);
      await tester.tap(find.text('取消').last);
      await settle(tester);

      // Verify unmasked deposit `depOpenId` still prefills normally once global hide is turned off
      await settingsSvc.saveSettings(
        commandId: 'audit-global-hide-off',
        settings: curSettings.copyWith(hideAssetMoney: false),
      );
      await tester.pumpWidget(buildApp(DebtDetailPage(debtId: depOpenId), db));
      await settle(tester);
      await tester.tap(find.byKey(const Key('deposit_action_convert_expense')));
      await settle(tester);
      final openConvField = tester.widget<TextField>(
        find.byKey(const Key('deposit_convert_amount_input')),
      );
      expect(openConvField.controller!.text, '642.50');
      await tester.tap(find.text('取消').last);
      await settle(tester);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await closeDb();
    },
  );

  testWidgets(
    'AssetDetailPage (/assets/<depositId>) & ArchivedAssetsSheet deposit reconciliation, labels, delete copy, and reopen confirmation guard',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      var closed = false;
      Future<void> closeDb() async {
        if (!closed) {
          closed = true;
          await db.close();
        }
      }

      addTearDown(closeDb);
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);

      final bankId = await ledger.createAsset(
        commandId: 'adep-bank',
        name: '建设储蓄卡',
        initial: Money.parse('8000.00'),
      );
      final cats = await db.select(db.recordCategories).get();
      final expCat = cats.firstWhere((c) => c.type == RecordType.expense);

      final depId = await debtSvc.createDebt(
        commandId: 'adep-create',
        subType: AssetType.debtLend,
        name: '写字楼租赁押金',
        principal: Money.parse('1000.00'),
        bookId: 1,
        startDate: DateTime(2026, 5, 1, 10, 0).millisecondsSinceEpoch,
        fundingAssetId: bankId,
        isDeposit: true,
      );
      // Partial `ded_list` conversion: 300.00 -> remaining 700.00
      final convRec1 = await debtSvc.convertDepositToExpense(
        commandId: 'adep-conv-300',
        debtId: depId,
        amount: Money.parse('300.00'),
        operateDate: DateTime(2026, 5, 5, 11, 0).millisecondsSinceEpoch,
        bookId: 1,
        expenseCategoryId: expCat.id,
      );
      // Partial refund: 200.00 -> remaining 500.00
      await debtSvc.settleDeposit(
        commandId: 'adep-ref-200',
        debtId: depId,
        refundPrincipal: Money.parse('200.00'),
        operateDate: DateTime(2026, 5, 10, 12, 0).millisecondsSinceEpoch,
        bookId: 1,
        fundingAssetId: bankId,
      );

      // 1. Open `/assets/<depositId>`: header shows '押金' & '押金详情' (never '借贷账户' / '借贷详情'),
      //    reconciliation running principal matches header 500.00 (never 800.00), and delete menu shows deposit copy!
      await tester.pumpWidget(buildApp(AssetDetailPage(assetId: depId), db));
      await settle(tester);

      expect(find.text('押金'), findsOneWidget);
      expect(find.text('押金详情'), findsOneWidget);
      expect(find.text('借贷账户'), findsNothing);
      expect(find.text('借贷详情'), findsNothing);
      expect(
        tester.widget<Text>(find.byKey(const Key('asset-detail-balance'))).data,
        '500.00',
      );

      await tester.tap(find.byKey(const Key('reconciliation-switch')));
      await settle(tester);
      expect(find.text('剩余本金：500.00'), findsOneWidget);
      expect(find.text('剩余本金：1000.00'), findsOneWidget);
      expect(find.text('剩余本金：800.00'), findsNothing);

      // Open delete dialog -> deposit-specific title & warning copy
      await tester.tap(find.byKey(const Key('asset-menu')));
      await settle(tester);
      await tester.tap(find.text('删除账户'));
      await settle(tester);
      expect(find.text('删除押金“写字楼租赁押金”？'), findsOneWidget);
      expect(find.textContaining('已转支出账单'), findsOneWidget);
      await tester.tap(find.text('取消').last);
      await settle(tester);

      // 2. Convert remaining 500.00 to expense -> deposit auto-settles (`status = 2`, 2 `ded_list` bills alive).
      final convRec2 = await debtSvc.convertDepositToExpense(
        commandId: 'adep-conv-500',
        debtId: depId,
        amount: Money.parse('500.00'),
        operateDate: DateTime(2026, 5, 15, 14, 0).millisecondsSinceEpoch,
        bookId: 1,
        expenseCategoryId: expCat.id,
      );
      await settle(tester);

      // On `AssetDetailPage`, tapping '恢复为正常' must ask confirmation before deleting converted bills!
      await tester.tap(find.byKey(const Key('asset-menu')));
      await settle(tester);
      await tester.tap(find.text('恢复为正常'));
      await settle(tester);
      expect(find.text('恢复押金“写字楼租赁押金”？'), findsOneWidget);
      expect(find.textContaining('撤回关联的转支出/扣损账单'), findsOneWidget);
      // Cancel -> deposit stays settled and both converted bills remain intact!
      await tester.tap(find.text('取消').last);
      await settle(tester);
      expect(
        (await (db.select(
          db.assets,
        )..where((t) => t.id.equals(depId))).getSingle()).status,
        AssetStatus.settled,
      );
      expect(
        await (db.select(
          db.records,
        )..where((t) => t.recordId.isIn([convRec1, convRec2]))).get(),
        hasLength(2),
      );

      // 3. Open `ArchivedAssetsSheet`: tapping '恢复' also prompts confirmation; Cancel keeps settled, Confirm reopens & withdraws!
      await tester.pumpWidget(
        buildApp(const ArchivedAssetsSheet(hiddenAmounts: false), db),
      );
      await settle(tester);
      await tester.tap(find.byKey(Key('restore-archived-asset-$depId')));
      await settle(tester);
      expect(find.text('恢复押金“写字楼租赁押金”？'), findsOneWidget);
      await tester.tap(find.text('取消').last);
      await settle(tester);
      expect(
        (await (db.select(
          db.assets,
        )..where((t) => t.id.equals(depId))).getSingle()).status,
        AssetStatus.settled,
      );

      await tester.tap(find.byKey(Key('restore-archived-asset-$depId')));
      await settle(tester);
      await tester.tap(find.text('确认恢复'));
      await settle(tester);

      final reopened = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(depId))).getSingle();
      expect(reopened.status, AssetStatus.active);
      expect(reopened.balanceMinor, BigInt.from(80000)); // 1000 - 200 refund
      expect(
        await (db.select(
          db.records,
        )..where((t) => t.recordId.isIn([convRec1, convRec2]))).get(),
        isEmpty,
      );

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await closeDb();
    },
  );

  testWidgets(
    'Reviewer regressions: AssetDetailPage deposit settle guard, hidden-status deposit reopen guard, quick-deposit *** auto-prefill clearing, and USD/CNY/HKD BatchEdit -> Recon + AssetTrend parity',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      var dbClosed = false;
      Future<void> closeDb() async {
        if (dbClosed) return;
        dbClosed = true;
        await db.close();
      }

      addTearDown(closeDb);

      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);
      final currencySvc = CurrencyService(db);
      final batchSvc = BatchRecordService(db);
      final settingsSvc = AppSettingsService(db);

      await currencySvc.saveCurrency(
        commandId: 'rev-rate-usd',
        code: 'USD',
        name: '美元',
        symbol: r'$',
        price: '7.2000',
      );
      await currencySvc.saveCurrency(
        commandId: 'rev-rate-hkd',
        code: 'HKD',
        name: '港币',
        symbol: r'HK$',
        price: '0.9200',
      );

      final cnyBankId = await ledger.createAsset(
        commandId: 'rev-cny-bank',
        name: '招行人民币卡',
        initial: Money.parse('50000.00'),
      );
      final hkdBankId = await ledger.createAsset(
        commandId: 'rev-hkd-bank',
        name: '中银港币户',
        currency: 'HKD',
        initial: Money.parse('30000.00', currency: 'HKD'),
      );
      final expCat = (await db.select(db.recordCategories).get()).firstWhere(
        (c) => c.type == RecordType.expense && !c.isHide,
      );

      // 1) Active deposit on `AssetDetailPage`: '标记为已结清' must show manual-settle guard (and mask as *** when hidden)!
      final guardDepId = await debtSvc.createDebt(
        commandId: 'rev-guard-dep',
        subType: AssetType.debtLend,
        name: '车位押金',
        principal: Money.parse('600.00'),
        bookId: 1,
        startDate: DateTime(2026, 2, 1, 9, 0).millisecondsSinceEpoch,
        fundingAssetId: cnyBankId,
        isDeposit: true,
      );
      await saveAssetListDisplayPrefs(
        db,
        AssetListDisplayPrefs(hiddenAmountAssetIds: <int>{guardDepId}),
      );

      await tester.pumpWidget(
        buildApp(AssetDetailPage(assetId: guardDepId), db),
      );
      await settle(tester);

      await tester.tap(find.byKey(const Key('asset-menu')));
      await settle(tester);
      await tester.tap(find.text('标记为已结清'));
      await settle(tester);

      expect(find.text('手动结清“车位押金”？'), findsOneWidget);
      expect(find.textContaining('当前仍有待退押金 ***'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(TallyModalScaffold),
          matching: find.textContaining('600.00'),
        ),
        findsNothing,
      );
      await tester.tap(find.text('取消').last);
      await settle(tester);
      expect(
        (await (db.select(
          db.assets,
        )..where((t) => t.id.equals(guardDepId))).getSingle()).status,
        AssetStatus.active,
      );

      await tester.tap(find.byKey(const Key('asset-menu')));
      await settle(tester);
      await tester.tap(find.text('标记为已结清'));
      await settle(tester);
      await tester.tap(
        find.byKey(const Key('confirm_force_settle_deposit_button')),
      );
      await settle(tester);
      expect(
        (await (db.select(
          db.assets,
        )..where((t) => t.id.equals(guardDepId))).getSingle()).status,
        AssetStatus.settled,
      );

      // 2) Legacy/synced `status == AssetStatus.hidden` deposit with surviving `ded_rid` must ask confirmation on
      //    `ArchivedAssetsSheet` ('已隐藏' tab '恢复'), preserving `ded_rid` on Cancel and withdrawing on Confirm!
      final hiddenDepId = await debtSvc.createDebt(
        commandId: 'rev-hidden-dep',
        subType: AssetType.debtLend,
        name: '历史归档押金',
        principal: Money.parse('400.00'),
        bookId: 1,
        startDate: DateTime(2026, 2, 5, 10, 0).millisecondsSinceEpoch,
        fundingAssetId: cnyBankId,
        isDeposit: true,
      );
      final hiddenDedId = await debtSvc.settleDeposit(
        commandId: 'rev-hidden-dep-settle',
        debtId: hiddenDepId,
        refundPrincipal: Money.parse('250.00'),
        operateDate: DateTime(2026, 2, 10, 10, 0).millisecondsSinceEpoch,
        bookId: 1,
        fundingAssetId: cnyBankId,
        recordDiffAsExpense: true,
        expenseCategoryId: expCat.id,
      );
      await (db.update(db.assets)..where((t) => t.id.equals(hiddenDepId)))
          .write(const AssetsCompanion(status: Value(AssetStatus.hidden)));

      await tester.pumpWidget(
        buildApp(const ArchivedAssetsSheet(hiddenAmounts: false), db),
      );
      await settle(tester);
      await tester.tap(find.byKey(Key('restore-archived-asset-$hiddenDepId')));
      await settle(tester);
      expect(find.text('恢复押金“历史归档押金”？'), findsOneWidget);
      await tester.tap(find.text('取消').last);
      await settle(tester);
      expect(
        (await (db.select(
          db.assets,
        )..where((t) => t.id.equals(hiddenDepId))).getSingle()).status,
        AssetStatus.hidden,
      );
      expect(
        await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(hiddenDedId))).getSingleOrNull(),
        isNotNull,
      );

      await tester.tap(find.byKey(Key('restore-archived-asset-$hiddenDepId')));
      await settle(tester);
      expect(find.text('恢复押金“历史归档押金”？'), findsOneWidget);
      await tester.tap(find.text('确认恢复'));
      await settle(tester);
      expect(
        (await (db.select(
          db.assets,
        )..where((t) => t.id.equals(hiddenDepId))).getSingle()).status,
        AssetStatus.active,
      );
      expect(
        await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(hiddenDedId))).getSingleOrNull(),
        isNull,
      );

      // 3) `RecordEditorPage` quick-deposit refund: switching from unmasked deposit to masked deposit clears untouched
      //    auto-prefill, and live privacy activation clears untouched auto-prefill immediately!
      // Create `maskedDepId` FIRST and `unmaskedDepId` SECOND (`nextSort = min - 1`) so `unmaskedDepId` is `activeDeposits.first`!
      final maskedDepId = await debtSvc.createDebt(
        commandId: 'rev-qdep-masked',
        subType: AssetType.debtLend,
        name: '隐私会所押金',
        principal: Money.parse('888.00'),
        bookId: 1,
        startDate: DateTime(2026, 2, 11, 10, 0).millisecondsSinceEpoch,
        isDeposit: true,
      );
      final unmaskedDepId = await debtSvc.createDebt(
        commandId: 'rev-qdep-open',
        subType: AssetType.debtLend,
        name: '公开单车押金',
        principal: Money.parse('199.00'),
        bookId: 1,
        startDate: DateTime(2026, 2, 12, 10, 0).millisecondsSinceEpoch,
        isDeposit: true,
      );
      await saveAssetListDisplayPrefs(
        db,
        AssetListDisplayPrefs(hiddenAmountAssetIds: <int>{maskedDepId}),
      );

      await tester.pumpWidget(
        buildApp(
          const RecordEditorPage(initialType: kQuickEditorTypeDeposit),
          db,
        ),
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('quick_deposit_seg_refund')));
      await settle(tester);
      // First active deposit (`unmaskedDepId` 199.00, newest sort) is auto-prefilled:
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('amount')))
            .controller!
            .text,
        '199.00',
      );

      // Switch target selector directly to `maskedDepId` (`***`) WITHOUT clearing keypad -> untouched '199.00' must clear!
      await tester.tap(find.byKey(const Key('quick_deposit_target_selector')));
      await settle(tester);
      await tester.tap(find.text('隐私会所押金').last);
      await settle(tester);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('amount')))
            .controller!
            .text,
        isEmpty,
      );
      expect(find.textContaining('199.00'), findsNothing);
      expect(find.textContaining('888.00'), findsNothing);

      // Switch back to `unmaskedDepId` -> '199.00' auto-prefills; now activate global `hideAssetMoney` -> clears live!
      await tester.tap(find.byKey(const Key('quick_deposit_target_selector')));
      await settle(tester);
      await tester.tap(find.text('公开单车押金').last);
      await settle(tester);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('amount')))
            .controller!
            .text,
        '199.00',
      );

      final curSettings = await settingsSvc.getSettings();
      await settingsSvc.saveSettings(
        commandId: 'rev-global-hide-on',
        settings: curSettings.copyWith(hideAssetMoney: true),
      );
      await settle(tester);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('amount')))
            .controller!
            .text,
        isEmpty,
      );
      expect(find.textContaining('199.00'), findsNothing);
      await settingsSvc.saveSettings(
        commandId: 'rev-global-hide-off',
        settings: curSettings.copyWith(hideAssetMoney: false),
      );
      await saveAssetListDisplayPrefs(db, AssetListDisplayPrefs.defaults);

      // 4) Multi-currency `USD` deposit funded via `CNY` + `HKD`, two `ded_list` conversions shifted across month
      //    boundaries via `BatchRecordService.batchEdit(shiftToDate)`, verified simultaneously on `/assets/<usdDepId>`
      //    (`对账模式`) and `/stats/trend` (`押金` built-in category)!
      // Close other active deposits first so `押金` category isolates `usdDepId`.
      await debtSvc.settleDebt(
        commandId: 'rev-close-hidden',
        debtId: hiddenDepId,
      );
      await debtSvc.settleDebt(
        commandId: 'rev-close-open',
        debtId: unmaskedDepId,
      );
      await debtSvc.settleDebt(
        commandId: 'rev-close-masked',
        debtId: maskedDepId,
      );

      final usdDepId = await debtSvc.createDebt(
        commandId: 'rev-usd-dep',
        subType: AssetType.debtLend,
        name: '海外公寓押金',
        principal: Money.parse('600.00', currency: 'USD'),
        currency: 'USD',
        bookId: 1,
        startDate: DateTime(2026, 1, 10, 10, 0).millisecondsSinceEpoch,
        fundingAssetId: cnyBankId,
        fundingAmount: Money.parse('4320.00', currency: 'CNY'),
        isDeposit: true,
      );
      await debtSvc.addPrincipal(
        commandId: 'rev-usd-dep-add',
        debtId: usdDepId,
        amount: Money.parse('400.00', currency: 'USD'),
        operateDate: DateTime(2026, 2, 5, 11, 0).millisecondsSinceEpoch,
        bookId: 1,
        fundingAssetId: hkdBankId,
        fundingAmount: Money.parse('3130.43', currency: 'HKD'),
      );
      // Initially create both conversions in April (`$150` + `$250`), then batch-shift `$150` back to Feb and `$250` to Mar!
      final usdConv1 = await debtSvc.convertDepositToExpense(
        commandId: 'rev-usd-conv-150',
        debtId: usdDepId,
        amount: Money.parse('150.00', currency: 'USD'),
        operateDate: DateTime(2026, 4, 2, 12, 0).millisecondsSinceEpoch,
        bookId: 1,
        expenseCategoryId: expCat.id,
      );
      final usdConv2 = await debtSvc.convertDepositToExpense(
        commandId: 'rev-usd-conv-250',
        debtId: usdDepId,
        amount: Money.parse('250.00', currency: 'USD'),
        operateDate: DateTime(2026, 4, 8, 12, 0).millisecondsSinceEpoch,
        bookId: 1,
        expenseCategoryId: expCat.id,
      );
      await batchSvc.batchEdit(
        commandId: 'rev-shift-usd-conv1-feb',
        recordIds: [usdConv1],
        patch: BatchEditPatch(shiftToDate: DateTime(2026, 2, 20)),
      );
      await batchSvc.batchEdit(
        commandId: 'rev-shift-usd-conv2-mar',
        recordIds: [usdConv2],
        patch: BatchEditPatch(shiftToDate: DateTime(2026, 3, 15)),
      );
      // Partial refund `$100` in April -> remaining `$500.00` (`1000 - 150 - 250 - 100 = 500.00 USD`).
      await debtSvc.settleDeposit(
        commandId: 'rev-usd-ref-100',
        debtId: usdDepId,
        refundPrincipal: Money.parse('100.00', currency: 'USD'),
        operateDate: DateTime(2026, 4, 20, 15, 0).millisecondsSinceEpoch,
        bookId: 1,
        fundingAssetId: cnyBankId,
        fundingRefundAmount: Money.parse('720.00', currency: 'CNY'),
      );

      // Inspect `/assets/<usdDepId>` in Reconciliation Mode:
      // Jan 10 (+600) -> 600.00; Feb 5 (+400, before Feb 20 -150) -> 1000.00;
      // Feb 20 (-150), Mar 15 (-250), Apr 20 (-100) -> 500.00 matching header 500.00!
      await tester.pumpWidget(buildApp(AssetDetailPage(assetId: usdDepId), db));
      await settle(tester);
      expect(
        tester.widget<Text>(find.byKey(const Key('asset-detail-balance'))).data,
        '500.00',
      );
      await tester.tap(find.byKey(const Key('reconciliation-switch')));
      await settle(tester);
      expect(find.text('剩余本金：600.00'), findsOneWidget);
      expect(find.text('剩余本金：1000.00'), findsOneWidget);
      expect(find.text('剩余本金：500.00'), findsOneWidget);

      // Inspect `/stats/trend` under `押金` built-in category (`kAssetTrendDepositCategoryCode`, `@ 7.20 CNY/USD`):
      // Jan: $600 = ¥4320.00; Feb: $600 + $400 - $150 = $850 = ¥6120.00;
      // Mar: $850 - $250 = $600 = ¥4320.00; Apr: $600 - $100 = $500 = ¥3600.00!
      late WidgetRef capturedRef;
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(
            home: Consumer(
              builder: (context, ref, _) {
                capturedRef = ref;
                return const AssetTrendPage();
              },
            ),
          ),
        ),
      );
      await settle(tester);
      capturedRef.read(trendSelectedYearProvider.notifier).setYear(2026);
      capturedRef
          .read(trendFilterProvider.notifier)
          .setFilter(
            const AssetTrendFilter.assetCategory(
              kAssetTrendDepositCategoryCode,
            ),
          );
      await settle(tester);

      final depTrendRes = capturedRef.read(assetTrendResultProvider)!;
      expect(depTrendRes.anchorMinor, BigInt.from(360000)); // $500 * 7.20
      expect(
        depTrendRes.chartPoints[0].balanceMinor,
        BigInt.from(432000),
      ); // Jan: $600 * 7.20
      expect(
        depTrendRes.chartPoints[1].balanceMinor,
        BigInt.from(612000),
      ); // Feb: $850 * 7.20
      expect(
        depTrendRes.chartPoints[2].balanceMinor,
        BigInt.from(432000),
      ); // Mar: $600 * 7.20
      expect(
        depTrendRes.chartPoints[3].balanceMinor,
        BigInt.from(360000),
      ); // Apr: $500 * 7.20

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await closeDb();
    },
  );
}
