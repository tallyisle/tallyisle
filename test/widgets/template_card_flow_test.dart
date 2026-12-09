import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/tools/template_remark_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/features/bank_cards/bank_card_editor_page.dart';
import 'package:tallyisle/features/bank_cards/bank_cards_page.dart';
import 'package:tallyisle/features/common/catalog_icons.dart';
import 'package:tallyisle/features/common/tally_card.dart';
import 'package:tallyisle/features/common/tally_form_fields.dart';
import 'package:tallyisle/features/receipt/diy_toolbar_settings_page.dart';
import 'package:tallyisle/features/templates/templates_page.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  (AppDatabase, Future<void> Function()) openTestDb(WidgetTester tester) {
    final db = AppDatabase(NativeDatabase.memory());
    var closed = false;
    Future<void> closeCleanly() async {
      if (closed) return;
      closed = true;
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    }

    addTearDown(() async {
      if (!closed) {
        closed = true;
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(db.close);
      }
    });
    return (db, closeCleanly);
  }

  Widget buildApp(AppDatabase db, Widget home) => ProviderScope(
    retry: (_, _) => null,
    overrides: [databaseProvider.overrideWith((ref) async => db)],
    child: MaterialApp(home: home),
  );

  testWidgets(
    'TemplatesPage & RemarksPage flow: create/edit/delete remarks, create template, instant apply, and delete template',
    (tester) async {
      final (db, closeCleanly) = openTestDb(tester);

      final accountId = await tester.runAsync(
        () => LedgerService(db).createAsset(
          commandId: 'seed-asset-1',
          name: '测试储蓄卡',
          initial: Money.parse('500.00'),
        ),
      );

      await tester.pumpWidget(buildApp(db, const TemplatesPage()));
      await settle(tester);

      expect(find.byKey(const Key('templates_empty_state')), findsOneWidget);

      // Switch to 常用备注 tab inside TemplatesPage and exercise create + edit + delete + create flow
      expect(find.byKey(const Key('add_template_fab')), findsOneWidget);
      await tester.tap(find.byKey(const Key('templates_tab_remarks')));
      await settle(tester);
      expect(find.byKey(const Key('remarks_empty_state')), findsOneWidget);
      expect(find.byKey(const Key('add_remark_fab')), findsOneWidget);
      expect(find.byKey(const Key('add_template_fab')), findsNothing);
      expect(find.byKey(const Key('remarks-feature-toggle')), findsOneWidget);
      expect(
        tester
            .widget<SwitchListTile>(
              find.byKey(const Key('remarks-feature-toggle')),
            )
            .value,
        isFalse,
      );

      // Create temporary remark (id = 1)
      await tester.tap(find.byKey(const Key('add_remark_fab')));
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('remark_dialog_content_input')),
        '临时备注',
      );
      await tester.tap(find.byKey(const Key('remark_dialog_save')));
      await settle(tester);
      expect(find.text('临时备注'), findsOneWidget);

      // Edit remark (id = 1)
      await tester.tap(find.byKey(const Key('edit_remark_1')));
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('remark_dialog_content_input')),
        '临时备注-已改',
      );
      await tester.tap(find.byKey(const Key('remark_dialog_save')));
      await settle(tester);
      expect(find.text('临时备注-已改'), findsOneWidget);

      // Delete remark (id = 1)
      await tester.tap(find.byKey(const Key('delete_remark_1')));
      await settle(tester);
      await tester.tap(find.text('删除'));
      await settle(tester);
      expect(find.text('临时备注-已改'), findsNothing);

      // Create reusable remark '工作日午餐' (manual usedTimes input is hidden)
      await tester.tap(find.byKey(const Key('add_remark_fab')));
      await settle(tester);
      expect(
        find.byKey(const Key('remark_dialog_used_times_input')),
        findsNothing,
      );
      await tester.enterText(
        find.byKey(const Key('remark_dialog_content_input')),
        '工作日午餐',
      );
      await tester.tap(find.byKey(const Key('remark_dialog_save')));
      await settle(tester);
      expect(find.text('工作日午餐'), findsOneWidget);

      // Let SnackBar auto-dismiss before switching back to 账单模板 tab
      await tester.pump(const Duration(seconds: 5));
      await settle(tester);

      // Switch back to 账单模板 tab
      await tester.tap(find.byKey(const Key('templates_tab_templates')));
      await settle(tester);
      expect(find.byKey(const Key('add_template_fab')), findsOneWidget);
      expect(find.byKey(const Key('add_remark_fab')), findsNothing);
      final bookPillFinder = find.descendant(
        of: find.byType(AppBar),
        matching: find.byKey(const Key('templates_book_filter')),
      );
      expect(bookPillFinder, findsOneWidget);
      expect(tester.widget<TallyTopBarPill>(bookPillFinder).label, '全部账本');
      expect(find.byType(TallyFormCard), findsNothing);

      // Create an expense template using the remark chip
      await tester.tap(find.byKey(const Key('add_template_fab')));
      await settle(tester);

      await tester.enterText(
        find.byKey(const Key('template_name_input')),
        '食堂简餐',
      );
      await tester.enterText(
        find.byKey(const Key('template_amount_input')),
        '25.50',
      );
      final categoryPicker = find.byKey(const Key('template_category_picker'));
      final assetDropdown = find.byKey(const Key('template_asset_dropdown'));
      await tester.scrollUntilVisible(
        categoryPicker,
        180,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);

      // Unselected closed category field must show zero leading/placeholder icons.
      expect(
        find.descendant(
          of: categoryPicker,
          matching: find.byIcon(Icons.remove_circle_outline_rounded),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: categoryPicker,
          matching: find.byType(CategoryIconAvatar),
        ),
        findsNothing,
      );
      final categoryIcons = find.descendant(
        of: categoryPicker,
        matching: find.byType(Icon),
      );
      expect(categoryIcons, findsOneWidget);
      expect(
        tester.widget<Icon>(categoryIcons).icon,
        Icons.keyboard_arrow_down_rounded,
      );

      await tester.tap(categoryPicker);
      await settle(tester);
      await tester.tap(find.byKey(const Key('template_cat_餐饮')));
      await settle(tester);
      expect(
        find.descendant(
          of: categoryPicker,
          matching: find.byType(CategoryIconAvatar),
        ),
        findsOneWidget,
      );

      // Select account from TallyAccountSelectField
      await tester.scrollUntilVisible(
        assetDropdown,
        180,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);

      // Unselected closed asset field must show zero leading/placeholder icons.
      expect(
        find.descendant(
          of: assetDropdown,
          matching: find.byType(AssetIconAvatar),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: assetDropdown,
          matching: find.byIcon(Icons.account_balance_wallet_outlined),
        ),
        findsNothing,
      );
      final assetIcons = find.descendant(
        of: assetDropdown,
        matching: find.byType(Icon),
      );
      expect(assetIcons, findsOneWidget);
      expect(
        tester.widget<Icon>(assetIcons).icon,
        Icons.keyboard_arrow_down_rounded,
      );

      await tester.tap(assetDropdown);
      await settle(tester);
      await tester.tap(find.text('测试储蓄卡').last);
      await settle(tester);

      // Tap frequent remark chip inside TemplateEditorPage
      await tester.scrollUntilVisible(
        find.text('工作日午餐'),
        180,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      expect(find.text('工作日午餐'), findsOneWidget);
      await tester.tap(find.text('工作日午餐'));
      await settle(tester);

      await tester.scrollUntilVisible(
        find.byKey(const Key('template_autosave_tile')),
        180,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('template_autosave_tile')));
      await settle(tester);

      await tester.tap(find.byKey(const Key('save_template_button')));
      await settle(tester);

      expect(find.text('食堂简餐'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('template_card_1')),
          matching: find.byType(RecordTypeIconAvatar),
        ),
        findsOneWidget,
      );

      // Click '记一笔' on the created template (id = 1)
      await tester.tap(find.byKey(const Key('template_apply_button_1')));
      await settle(tester);
      expect(find.text('已通过模板生成账单'), findsOneWidget);

      final updatedAsset = await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((a) => a.id.equals(accountId!))).getSingle(),
      );
      // 500.00 - 25.50 = 474.50 (47450 minor)
      expect(updatedAsset!.balanceMinor, BigInt.from(47450));

      // Delete template (id = 1)
      await tester.tap(find.byKey(const Key('template_delete_button_1')));
      await settle(tester);
      await tester.tap(find.text('删除'));
      await settle(tester);
      expect(find.byKey(const Key('templates_empty_state')), findsOneWidget);

      await closeCleanly();
    },
  );

  testWidgets(
    'TemplateQuickBar & FrequentRemarkChips integrate cleanly with prefill, autoSave, and settled-account fallback',
    (tester) async {
      final (db, closeCleanly) = openTestDb(tester);

      late int expCatId;
      late int assetId;
      late int prefillTplId;
      late int autoTplId;

      await tester.runAsync(() async {
        final cats = await db.select(db.recordCategories).get();
        expCatId = cats.firstWhere((c) => c.type == RecordType.expense).id;
        assetId = await LedgerService(db).createAsset(
          commandId: 'q-asset',
          name: '快捷钱包',
          initial: Money.parse('200.00'),
        );
        final svc = TemplateRemarkService(db);
        await svc.recordRemarkUsage(
          commandId: 'q-rem-1',
          recordCatId: expCatId,
          content: '美式咖啡',
        );
        prefillTplId = await svc.saveTemplate(
          commandId: 'q-tpl-prefill',
          draft: TemplateDraft(
            type: RecordType.expense,
            money: Money.parse('16.00'),
            bookId: 1,
            name: '下午咖啡',
            categoryId: expCatId,
            assetId: assetId,
            remark: '冰美式',
            autoSave: false,
          ),
        );
        autoTplId = await svc.saveTemplate(
          commandId: 'q-tpl-auto',
          draft: TemplateDraft(
            type: RecordType.expense,
            money: Money.parse('9.90'),
            bookId: 1,
            name: '瑞幸秒记',
            categoryId: expCatId,
            assetId: assetId,
            remark: '生椰拿铁',
            autoSave: true,
          ),
        );
      });

      TemplatePrefill? receivedPrefill;
      String? instantRecordId;
      String? chosenRemark;

      await tester.pumpWidget(
        buildApp(
          db,
          Scaffold(
            body: Column(
              children: [
                TemplateQuickBar(
                  bookId: 1,
                  recordType: RecordType.expense,
                  onPrefill: (p) => receivedPrefill = p,
                  onInstantSaved: (id) => instantRecordId = id,
                ),
                FrequentRemarkChips(
                  categoryId: expCatId,
                  onSelectRemark: (r) => chosenRemark = r,
                ),
              ],
            ),
          ),
        ),
      );
      await settle(tester);

      // Tap FrequentRemarkChips
      await tester.tap(find.text('美式咖啡'));
      await tester.pump();
      expect(chosenRemark, '美式咖啡');

      // Tap prefill template
      await tester.tap(find.byKey(Key('quick_template_$prefillTplId')));
      await settle(tester);
      expect(receivedPrefill, isNotNull);
      expect(receivedPrefill!.amountText, '16.00');
      expect(receivedPrefill!.remark, '冰美式');
      expect(instantRecordId, isNull);

      // Tap autoSave template -> books 1 record
      await tester.tap(find.byKey(Key('quick_template_$autoTplId')));
      await settle(tester);
      expect(instantRecordId, isNotNull);
      final records = await tester.runAsync(() => db.select(db.records).get());
      expect(records, hasLength(1));
      expect(records!.single.moneyMinor, BigInt.from(990));

      // Settle the linked account and tap autoSave template again -> falls back to prefill cleanly
      receivedPrefill = null;
      instantRecordId = null;
      await tester.runAsync(
        () => (db.update(db.assets)..where((a) => a.id.equals(assetId))).write(
          const AssetsCompanion(status: Value(AssetStatus.settled)),
        ),
      );
      await tester.tap(find.byKey(Key('quick_template_$autoTplId')));
      await settle(tester);
      expect(instantRecordId, isNull);
      expect(receivedPrefill, isNotNull);
      expect(receivedPrefill!.assetId, noRef);
      expect(receivedPrefill!.warnings, isNotEmpty);

      await closeCleanly();
    },
  );

  testWidgets(
    'BankCardsPage flow: add debit & non-Luhn credit cards, filter tabs, mask/unmask toggle, Clipboard copy, edit, and delete',
    (tester) async {
      final (db, closeCleanly) = openTestDb(tester);
      String clipboardText = '';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<Object?, Object?>;
              clipboardText = (args['text'] as String?) ?? '';
            } else if (call.method == 'Clipboard.getData') {
              return <String, Object?>{'text': clipboardText};
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      await tester.pumpWidget(buildApp(db, const BankCardsPage()));
      await settle(tester);

      expect(find.byKey(const Key('bank_cards_empty_state')), findsOneWidget);

      // 1. Add a Luhn-valid debit card (4111 1111 1111 1111)
      await tester.tap(find.byKey(const Key('add_bank_card_fab')));
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('bank_card_name_input')),
        '工商工资卡',
      );
      await tester.enterText(
        find.byKey(const Key('bank_card_no_input')),
        '4111-1111 1111 1111',
      );
      await tester.pump();
      expect(find.text('Luhn 校验通过'), findsNothing);

      await tester.enterText(
        find.byKey(const Key('bank_card_owner_input')),
        '王五',
      );
      await tester.scrollUntilVisible(
        find.byKey(const Key('bank_card_remark_input')),
        180,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('bank_card_remark_input')),
        '北京中关村支行',
      );
      await tester.tap(find.byKey(const Key('save_bank_card_button')));
      await settle(tester);

      // 2. Add a non-Luhn credit card (informational badge allows saving!)
      await tester.tap(find.byKey(const Key('add_bank_card_fab')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('bank_card_type_1')));
      await tester.pump();
      await tester.enterText(
        find.byKey(const Key('bank_card_name_input')),
        '建行信用卡',
      );
      await tester.enterText(
        find.byKey(const Key('bank_card_no_input')),
        '6222 0000 0000 9876',
      );
      await tester.pump();
      expect(find.textContaining('仍可保存'), findsNothing);
      await tester.tap(find.byKey(const Key('save_bank_card_button')));
      await settle(tester);

      // Masked by default: '**** 1111' and '**** 9876'
      expect(find.text('**** 1111'), findsOneWidget);
      expect(find.text('**** 9876'), findsOneWidget);

      // Per-card unmask on card 1 reveals only card 1
      await tester.tap(find.byKey(const Key('toggle_card_mask_1')));
      await settle(tester);
      expect(find.text('4111 1111 1111 1111'), findsOneWidget);
      expect(find.text('**** 9876'), findsOneWidget);

      // Global unmask reveals both 4-digit grouped numbers
      await tester.tap(find.byKey(const Key('toggle_global_card_mask')));
      await settle(tester);
      expect(find.text('4111 1111 1111 1111'), findsOneWidget);
      expect(find.text('6222 0000 0000 9876'), findsOneWidget);

      // Filter tabs: 储蓄卡 only shows 工商工资卡
      await tester.tap(find.byKey(const Key('card_filter_0')));
      await settle(tester);
      expect(find.text('工商工资卡'), findsOneWidget);
      expect(find.text('建行信用卡'), findsNothing);

      // Edit card 1 owner
      await tester.tap(find.byKey(const Key('edit_bank_card_1')));
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('bank_card_owner_input')),
        '王五（本人）',
      );
      await tester.tap(find.byKey(const Key('save_bank_card_button')));
      await settle(tester);

      // Copy card number (normalized digits) and full info to Clipboard
      await tester.tap(find.byKey(const Key('copy_card_no_1')));
      await settle(tester);
      expect(clipboardText, '4111111111111111');

      await tester.tap(find.byKey(const Key('copy_card_full_1')));
      await settle(tester);
      expect(clipboardText, contains('工商工资卡（储蓄卡）'));
      expect(clipboardText, contains('4111 1111 1111 1111'));
      expect(clipboardText, contains('持卡人：王五（本人）'));
      expect(clipboardText, contains('备注：北京中关村支行'));

      // Delete debit card via confirmation dialog
      await tester.tap(find.byKey(const Key('delete_bank_card_1')));
      await settle(tester);
      await tester.tap(find.text('删除'));
      await settle(tester);
      expect(find.text('工商工资卡'), findsNothing);

      await closeCleanly();
    },
  );

  testWidgets(
    'RemarksPage remarks-feature-toggle starts OFF and syncs two-way with DiyToolbarSettingsPage',
    (tester) async {
      final (db, closeCleanly) = openTestDb(tester);

      await tester.pumpWidget(
        buildApp(
          db,
          const Column(
            children: [
              Expanded(child: RemarksPage()),
              Expanded(child: DiyToolbarSettingsPage()),
            ],
          ),
        ),
      );
      await settle(tester);

      SwitchListTile remarksToggle() => tester.widget<SwitchListTile>(
        find.byKey(const Key('remarks-feature-toggle')),
      );
      Switch diyRemarksSwitch() => tester.widget<Switch>(
        find.byKey(const Key('diy-switch-frequent_remarks')),
      );

      await tester.scrollUntilVisible(
        find.byKey(const Key('diy-switch-frequent_remarks')),
        120,
        scrollable: find
            .descendant(
              of: find.byType(DiyToolbarSettingsPage),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await settle(tester);

      // Default OFF in both RemarksPage and DiyToolbarSettingsPage.
      expect(remarksToggle().value, isFalse);
      expect(remarksToggle().subtitle, isNull);
      expect(diyRemarksSwitch().value, isFalse);

      // Remarks filter row stays flat (no outer TallyFormCard) with >= 44px height & <= 2px parity.
      final filterHeight = tester
          .getSize(find.byKey(const Key('remarks_category_filter')))
          .height;
      final searchHeight = tester
          .getSize(
            find
                .descendant(
                  of: find.byKey(const Key('remarks_search_input')),
                  matching: find.byType(InputDecorator),
                )
                .first,
          )
          .height;
      expect(filterHeight, greaterThanOrEqualTo(44.0));
      expect(searchHeight, greaterThanOrEqualTo(44.0));
      expect((filterHeight - searchHeight).abs(), lessThanOrEqualTo(2.0));

      // Toggle ON in RemarksPage -> syncs to DiyToolbarSettingsPage!
      await tester.tap(find.byKey(const Key('remarks-feature-toggle')));
      await settle(tester);
      expect(remarksToggle().value, isTrue);
      expect(diyRemarksSwitch().value, isTrue);

      // Reset to defaults in DiyToolbarSettingsPage -> syncs back to RemarksPage (OFF)!
      await tester.tap(find.byKey(const Key('diy-toolbar-reset-btn')));
      await settle(tester);
      expect(remarksToggle().value, isFalse);
      expect(diyRemarksSwitch().value, isFalse);

      await closeCleanly();
    },
  );

  testWidgets(
    'docs/modules/templates-and-cards.md §1 FAB heroTags & R5 pipe-character preview guard, save validation, and icon+color picker preservation',
    (tester) async {
      final (db, closeCleanly) = openTestDb(tester);

      // docs/modules/templates-and-cards.md §1: Unique mobile FAB heroTag on TemplatesPage (both tabs), standalone RemarksPage, BankCardsPage
      await tester.pumpWidget(buildApp(db, const TemplatesPage()));
      await settle(tester);
      expect(
        tester
            .widget<FloatingActionButton>(
              find.byKey(const Key('add_template_fab')),
            )
            .heroTag,
        'fab-templates',
      );
      await tester.tap(find.byKey(const Key('templates_tab_remarks')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        tester
            .widget<FloatingActionButton>(
              find.byKey(const Key('add_remark_fab')),
            )
            .heroTag,
        'fab-remarks',
      );
      await tester.tap(find.byKey(const Key('templates_tab_templates')));
      await settle(tester);
      expect(
        tester
            .widget<FloatingActionButton>(
              find.byKey(const Key('add_template_fab')),
            )
            .heroTag,
        'fab-templates',
      );

      // Standalone RemarksPage also preserves heroTag
      await tester.pumpWidget(buildApp(db, const RemarksPage()));
      await settle(tester);
      expect(
        tester
            .widget<FloatingActionButton>(
              find.byKey(const Key('add_remark_fab')),
            )
            .heroTag,
        'fab-remarks',
      );

      await tester.pumpWidget(buildApp(db, const BankCardsPage()));
      await settle(tester);
      expect(
        tester
            .widget<FloatingActionButton>(
              find.byKey(const Key('add_bank_card_fab')),
            )
            .heroTag,
        'fab-bank-cards',
      );

      // docs/modules/templates-and-cards.md R5 Part 1: Direct state containing '|' in _manualIconKey must NEVER
      // throw synchronously inside BankCardEditorPage.build() (or when reopening
      // the picker), and must validate cleanly in _submit() via bank_card_form_error!
      await tester.pumpWidget(
        buildApp(db, const BankCardEditorPage(debugInitialIconKey: 'text:A|')),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byType(BankCardEditorPage), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('bank_card_name_input')),
        '自定义储蓄卡',
      );
      await tester.enterText(
        find.byKey(const Key('bank_card_no_input')),
        '4111 1111 1111 1111',
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('save_bank_card_button')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      await tester.scrollUntilVisible(
        find.byKey(const Key('bank_card_form_error')),
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      expect(find.byKey(const Key('bank_card_form_error')), findsOneWidget);
      expect(find.textContaining('卡片图标标识无效'), findsOneWidget);

      // Reopen picker while _manualIconKey has '|' -> does not throw!
      await tester.scrollUntilVisible(
        find.byKey(const Key('bank_card_icon_picker_trigger')),
        -160,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('bank_card_icon_picker_trigger')));
      await settle(tester);
      expect(tester.takeException(), isNull);

      // docs/modules/templates-and-cards.md R5 Part 2: Entering '|' in monogram UI is sanitized safely without crashing
      await tester.tap(find.byKey(const Key('asset-picker-mode-text')));
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('asset-picker-custom-text-input')),
        'A|',
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      // docs/modules/templates-and-cards.md R5: Pick BOTH an icon ('builtin:bank.cmb') AND palette color ('#7E57C2')
      // and verify both are preserved upon confirm & save!
      await tester.tap(find.byKey(const Key('asset-picker-mode-preset')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('visual-icon-builtin:bank.cmb')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('visual-color-#7E57C2')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('visual-picker-confirm')));
      await settle(tester);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('save_bank_card_button')));
      await settle(tester);
      expect(tester.takeException(), isNull);

      final cards = await tester.runAsync(() => db.select(db.bankCards).get());
      expect(cards, hasLength(1));
      expect(cards!.single.cardColor, '#7E57C2|icon:builtin:bank.cmb');
      expect(
        parseCardColorOrNull(cards.single.cardColor),
        const Color(0xFF7E57C2),
      );

      await closeCleanly();
    },
  );

  testWidgets(
    'TemplatesPage desktop 2-tab hub supports initialTab=1 and switches AppBar create button dynamically',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final (db, closeCleanly) = openTestDb(tester);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp(home: TemplatesPage(initialTab: 1)),
          ),
        ),
      );
      await settle(tester);

      // Starts on 常用备注 tab with desktop AppBar '新增备注' action and no FAB
      expect(find.byType(FloatingActionButton), findsNothing);
      expect(find.byKey(const Key('add_remark_fab')), findsOneWidget);
      expect(find.byKey(const Key('add_template_fab')), findsNothing);
      expect(find.byKey(const Key('remarks_empty_state')), findsOneWidget);

      // Creating a remark via desktop AppBar action works cleanly
      await tester.tap(find.byKey(const Key('add_remark_fab')));
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('remark_dialog_content_input')),
        '桌面端备注',
      );
      await tester.tap(find.byKey(const Key('remark_dialog_save')));
      await settle(tester);
      expect(find.text('桌面端备注'), findsOneWidget);

      // Switch to 账单模板 tab -> AppBar action updates to '新建模板'
      await tester.tap(find.byKey(const Key('templates_tab_templates')));
      await settle(tester);
      expect(find.byKey(const Key('add_template_fab')), findsOneWidget);
      expect(find.byKey(const Key('add_remark_fab')), findsNothing);
      expect(find.byKey(const Key('templates_empty_state')), findsOneWidget);

      await closeCleanly();
    },
  );
}
