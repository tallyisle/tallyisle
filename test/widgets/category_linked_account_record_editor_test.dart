import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart' show defaultBookId;
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/repo/ledger_queries.dart';
import 'package:tallyisle/data/tools/bill_attachment_service.dart';
import 'package:tallyisle/data/tools/template_remark_service.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/features/receipt/diy_toolbar_settings_page.dart';
import 'package:tallyisle/features/records/desktop_record_editor_dialog.dart';
import 'package:tallyisle/features/records/record_editor_page.dart';

Future<void> _settle(WidgetTester tester, [int ticks = 12]) async {
  await tester.pump();
  for (var i = 0; i < ticks; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<(AppDatabase, Future<void> Function())> _openTestDb(
  WidgetTester tester,
) async {
  late final AppDatabase db;
  await tester.runAsync(() async {
    db = AppDatabase(NativeDatabase.memory());
  });
  var closed = false;
  Future<void> closeCleanly() async {
    if (closed) return;
    closed = true;
    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, 6);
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

Widget _wrapApp(
  AppDatabase db, {
  required Widget home,
  required Key scopeKey,
  TargetPlatform platform = TargetPlatform.android,
}) => ProviderScope(
  key: scopeKey,
  retry: (_, _) => null,
  overrides: [databaseProvider.overrideWith((ref) async => db)],
  child: MaterialApp(
    locale: const Locale('zh', 'CN'),
    supportedLocales: const [Locale('zh', 'CN')],
    localizationsDelegates: const [
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    theme: ThemeData(platform: platform, useMaterial3: true),
    home: home,
  ),
);

Finder _assetPillLabel(String label) => find.descendant(
  of: find.byKey(const Key('asset')),
  matching: find.text(label),
);

Future<void> _tapKeypadDigits(WidgetTester tester, List<String> keys) async {
  for (final k in keys) {
    await tester.tap(find.byKey(Key('keypad-$k')));
    await tester.pump();
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test(
    'LedgerQueries.getCategoryRecentAccountIds respects book isolation, recordTime ordering, cross-type sharing, and excludes children/installments/unassigned records',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      final ledger = LedgerService(db);
      final catalog = CatalogService(db);
      final queries = LedgerQueries(db);

      final book2Id = await catalog.createBook(
        commandId: 'q-book-2',
        name: '副业账本',
      );
      final acctA = await ledger.createAsset(
        commandId: 'q-acct-a',
        name: '微信',
        initial: Money.parse('1000.00'),
      );
      final acctB = await ledger.createAsset(
        commandId: 'q-acct-b',
        name: '支付宝',
        initial: Money.parse('1000.00'),
      );
      final acctC = await ledger.createAsset(
        commandId: 'q-acct-c',
        name: '招行卡',
        initial: Money.parse('1000.00'),
      );

      final cats1 = await queries.getCategories(defaultBookId);
      final foodCat = cats1.firstWhere(
        (c) => c.type == 0 && c.parentCatId == noRef,
      );
      final cats2 = await queries.getCategories(book2Id);
      final book2Cat = cats2.firstWhere(
        (c) => c.type == 0 && c.parentCatId == noRef,
      );

      // Older regular expense with acctA (recordTime = 1000)
      final r1 = await ledger.saveRecord(
        commandId: 'q-r1',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('20.00'),
          bookId: defaultBookId,
          categoryId: foodCat.id,
          assetId: acctA,
          recordTime: 1000,
        ),
      );
      // Newer reimbursable bill with acctB (recordTime = 2000)
      final r2 = await ledger.saveRecord(
        commandId: 'q-r2',
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: Money.parse('50.00'),
          bookId: defaultBookId,
          categoryId: foodCat.id,
          assetId: acctB,
          fromAssetId: acctB,
          recordTime: 2000,
        ),
      );
      // Backdated expense saved AFTER r2 with acctC (recordTime = 500) -> must stay oldest!
      await ledger.saveRecord(
        commandId: 'q-r3-backdated',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('10.00'),
          bookId: defaultBookId,
          categoryId: foodCat.id,
          assetId: acctC,
          recordTime: 500,
        ),
      );
      // Unassigned expense at newest time (recordTime = 5000) -> ignored
      await ledger.saveRecord(
        commandId: 'q-r4-noacct',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('15.00'),
          bookId: defaultBookId,
          categoryId: foodCat.id,
          assetId: noRef,
          recordTime: 5000,
        ),
      );
      // Refund child at newest time (recordTime = 6000) -> ignored
      await ledger.addRefund(
        commandId: 'q-refund',
        originId: r1,
        amount: Money.parse('5.00'),
        assetId: acctC,
        recordTime: 6000,
      );
      // Reimbursement receipt child at newest time (recordTime = 7000) -> ignored
      await ledger.addReimbursement(
        commandId: 'q-reimb-rcpt',
        originId: r2,
        amount: Money.parse('50.00'),
        assetId: acctC,
        recordTime: 7000,
      );
      // Installment-generated bill & advance settlement child inserted directly at newest times -> ignored
      final advExtra = RecordExtra()..raw['adbi_origin_id'] = 'adv-origin-1';
      await db
          .into(db.records)
          .insert(
            RecordsCompanion.insert(
              recordId: 'q-inst-1',
              type: RecordType.expense,
              moneyMinor: BigInt.from(3000),
              recordTime: 8000,
              accountBookId: defaultBookId,
              recordCatId: Value(foodCat.id),
              assetId: Value(acctC),
              installment: const Value('inst-1-1'),
            ),
          );
      await db
          .into(db.records)
          .insert(
            RecordsCompanion.insert(
              recordId: 'q-adv-child-1',
              type: RecordType.expense,
              moneyMinor: BigInt.from(3000),
              recordTime: 9000,
              accountBookId: defaultBookId,
              recordCatId: Value(foodCat.id),
              assetId: Value(acctC),
              extraInfo: Value(advExtra.encode()),
            ),
          );
      // Standalone negative refund / income clawback without rfobid (e.g. CSV import) -> ignored
      await db
          .into(db.records)
          .insert(
            RecordsCompanion.insert(
              recordId: 'q-standalone-neg-refund',
              type: RecordType.expense,
              moneyMinor: BigInt.from(-1200),
              recordTime: 9500,
              accountBookId: defaultBookId,
              recordCatId: Value(foodCat.id),
              assetId: Value(acctC),
            ),
          );
      await db
          .into(db.records)
          .insert(
            RecordsCompanion.insert(
              recordId: 'q-standalone-neg-income',
              type: RecordType.income,
              moneyMinor: BigInt.from(-800),
              recordTime: 9600,
              accountBookId: defaultBookId,
              recordCatId: Value(foodCat.id),
              assetId: Value(acctC),
            ),
          );
      // Book 2 bill at newest time -> isolated from book 1
      await ledger.saveRecord(
        commandId: 'q-book2-r',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('99.00'),
          bookId: book2Id,
          categoryId: book2Cat.id,
          assetId: acctC,
          recordTime: 10000,
        ),
      );

      final mapBook1 = await queries.getCategoryRecentAccountIds(defaultBookId);
      expect(mapBook1[foodCat.id], <int>[acctB, acctA, acctC]);
      expect(mapBook1.containsKey(book2Cat.id), isFalse);

      final mapBook2 = await queries.getCategoryRecentAccountIds(book2Id);
      expect(mapBook2[book2Cat.id], <int>[acctC]);
      expect(mapBook2.containsKey(foodCat.id), isFalse);
    },
  );

  testWidgets(
    'DiyToolbarSettingsPage renders 分类关联上次账户 default OFF, persists toggle, and resets cleanly on 恢复默认',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final (db, closeCleanly) = await _openTestDb(tester);
      final attSvc = BillAttachmentService(db);
      late int defaultCardId;

      await tester.runAsync(() async {
        defaultCardId = await LedgerService(db).createAsset(
          commandId: 'set-default-card',
          name: '常用卡',
          initial: Money.parse('500.00'),
        );
        await attSvc.saveDiyToolbarConfig(
          commandId: 'set-seed-default-acct',
          config: DiyToolbarConfig.defaults().copyWithDefaultAccount(
            autoSelectDefaultAccount: true,
            defaultAccountId: defaultCardId,
          ),
        );
      });

      await tester.pumpWidget(
        _wrapApp(
          db,
          scopeKey: const ValueKey('settings-auto-link-scope'),
          home: const DiyToolbarSettingsPage(),
        ),
      );
      await _settle(tester);

      final switchFinder = find.byKey(
        const Key('diy-switch-auto_link_category_account'),
      );
      await tester.scrollUntilVisible(
        switchFinder,
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await _settle(tester, 4);

      expect(find.text('分类关联上次账户'), findsOneWidget);
      expect(find.text('选分类时自动带出该分类上一笔的账户'), findsOneWidget);
      expect(tester.widget<Switch>(switchFinder).value, isFalse);

      await tester.tap(switchFinder);
      await _settle(tester);
      expect(tester.widget<Switch>(switchFinder).value, isTrue);

      final savedOn = await tester.runAsync(attSvc.getDiyToolbarConfig);
      expect(
        savedOn!.isEnabled(DiyToolbarAction.autoLinkCategoryAccount),
        isTrue,
      );

      // 恢复默认 resets autoLinkCategoryAccount to OFF while preserving defaultAccountId.
      await tester.tap(find.byKey(const Key('diy-toolbar-reset-btn')));
      await _settle(tester);
      final savedReset = await tester.runAsync(attSvc.getDiyToolbarConfig);
      expect(
        savedReset!.isEnabled(DiyToolbarAction.autoLinkCategoryAccount),
        isFalse,
      );
      expect(savedReset.autoSelectDefaultAccount, isTrue);
      expect(savedReset.defaultAccountId, defaultCardId);

      await closeCleanly();
    },
  );

  testWidgets(
    'RecordEditorPage auto-links exact category last account, skips hidden account, reverts on no-history/subcategory/type switch, honors manual & prefill priority, and never alters editing mode',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final (db, closeCleanly) = await _openTestDb(tester);
      final ledger = LedgerService(db);
      final catalog = CatalogService(db);
      final attSvc = BillAttachmentService(db);
      final tplSvc = TemplateRemarkService(db);

      late int defaultAcctId;
      late int wechatId;
      late int alipayId;
      late int hiddenAcctId;
      late int catAId;
      late int catBId;
      late int subBEmptyId;
      late int subBHistId;
      late int catEmptyId;
      late String existingRecordId;
      late int templateWithAcctId;

      await tester.runAsync(() async {
        defaultAcctId = await ledger.createAsset(
          commandId: 'ed-acct-default',
          name: '默认银行卡',
          initial: Money.parse('2000.00'),
        );
        wechatId = await ledger.createAsset(
          commandId: 'ed-acct-wechat',
          name: '微信零钱',
          initial: Money.parse('1000.00'),
        );
        alipayId = await ledger.createAsset(
          commandId: 'ed-acct-alipay',
          name: '支付宝余额',
          initial: Money.parse('1000.00'),
        );
        hiddenAcctId = await ledger.createAsset(
          commandId: 'ed-acct-hidden',
          name: '已停用老卡',
          initial: Money.parse('100.00'),
        );

        catAId = await catalog.createCategory(
          commandId: 'ed-cat-a',
          accountBookId: defaultBookId,
          name: '测试餐饮A',
          type: 0,
        );
        catBId = await catalog.createCategory(
          commandId: 'ed-cat-b',
          accountBookId: defaultBookId,
          name: '测试购物B',
          type: 0,
        );
        subBEmptyId = await catalog.createCategory(
          commandId: 'ed-sub-b-empty',
          accountBookId: defaultBookId,
          name: '无历史子项',
          type: 0,
          parentCatId: catBId,
        );
        subBHistId = await catalog.createCategory(
          commandId: 'ed-sub-b-hist',
          accountBookId: defaultBookId,
          name: '有历史子项',
          type: 0,
          parentCatId: catBId,
        );
        catEmptyId = await catalog.createCategory(
          commandId: 'ed-cat-empty',
          accountBookId: defaultBookId,
          name: '无历史分类C',
          type: 0,
        );

        // catA history: newest hiddenAcctId (t=3000), older wechatId (t=2000) -> skip hidden, resolve wechatId
        await ledger.saveRecord(
          commandId: 'ed-hist-a-old',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('30.00'),
            bookId: defaultBookId,
            categoryId: catAId,
            assetId: wechatId,
            recordTime: 2000,
          ),
        );
        await ledger.saveRecord(
          commandId: 'ed-hist-a-new-hidden',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('40.00'),
            bookId: defaultBookId,
            categoryId: catAId,
            assetId: hiddenAcctId,
            recordTime: 3000,
          ),
        );
        await ledger.setAssetStatus(
          commandId: 'ed-hide-acct',
          assetId: hiddenAcctId,
          status: AssetStatus.hidden,
        );

        // catB history: alipayId (t=4000); subBHistId history: wechatId (t=4500); subBEmptyId has NO history
        existingRecordId = await ledger.saveRecord(
          commandId: 'ed-hist-b',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('88.00'),
            bookId: defaultBookId,
            categoryId: catBId,
            assetId: alipayId,
            recordTime: 4000,
          ),
        );
        await ledger.saveRecord(
          commandId: 'ed-hist-sub-b',
          draft: RecordDraft(
            type: RecordType.reimbursable,
            money: Money.parse('66.00'),
            bookId: defaultBookId,
            categoryId: subBHistId,
            assetId: wechatId,
            fromAssetId: wechatId,
            recordTime: 4500,
          ),
        );

        templateWithAcctId = await tplSvc.saveTemplate(
          commandId: 'ed-tpl-acct',
          draft: TemplateDraft(
            name: '带户模板',
            type: RecordType.expense,
            bookId: defaultBookId,
            money: Money.parse('12.00'),
            categoryId: catEmptyId,
            assetId: alipayId,
          ),
        );

        // Configure default account ON, autoLinkCategoryAccount OFF initially.
        await attSvc.saveDiyToolbarConfig(
          commandId: 'ed-cfg-off',
          config: DiyToolbarConfig.defaults().copyWithDefaultAccount(
            autoSelectDefaultAccount: true,
            defaultAccountId: defaultAcctId,
          ),
        );
      });

      Future<void> tapCategory(String name) async {
        final finder = find.byKey(Key('cat-$name'));
        final zoneScrollable = find
            .descendant(
              of: find.byKey(const Key('editor-zone2-scroll')),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          finder,
          140,
          scrollable: zoneScrollable,
        );
        await _settle(tester, 2);
        await tester.tap(finder);
        await _settle(tester, 4);
      }

      // 1. Switch OFF -> picking catA keeps default account (does NOT switch to 微信零钱).
      await tester.pumpWidget(
        _wrapApp(
          db,
          scopeKey: const ValueKey('editor-off'),
          home: const RecordEditorPage(),
        ),
      );
      await _settle(tester);
      expect(_assetPillLabel('默认银行卡'), findsOneWidget);
      await tapCategory('测试餐饮A');
      expect(_assetPillLabel('默认银行卡'), findsOneWidget);

      // 1b. Live-enable switch while staying on editor -> immediately loads history & links 微信零钱;
      // live-disable switch -> immediately reverts auto-linked account back to 默认银行卡.
      await tester.runAsync(() async {
        final current = await attSvc.getDiyToolbarConfig();
        await attSvc.saveDiyToolbarConfig(
          commandId: 'ed-cfg-live-on',
          config: current.setEnabled(
            DiyToolbarAction.autoLinkCategoryAccount,
            true,
          ),
        );
      });
      await _settle(tester);
      expect(_assetPillLabel('微信零钱'), findsOneWidget);

      await tester.runAsync(() async {
        final current = await attSvc.getDiyToolbarConfig();
        await attSvc.saveDiyToolbarConfig(
          commandId: 'ed-cfg-live-off',
          config: current.setEnabled(
            DiyToolbarAction.autoLinkCategoryAccount,
            false,
          ),
        );
      });
      await _settle(tester);
      expect(_assetPillLabel('默认银行卡'), findsOneWidget);

      // 2. Enable switch ON -> test full category / subcategory / revert / type-switch / manual priority.
      await tester.runAsync(() async {
        final current = await attSvc.getDiyToolbarConfig();
        await attSvc.saveDiyToolbarConfig(
          commandId: 'ed-cfg-on',
          config: current.setEnabled(
            DiyToolbarAction.autoLinkCategoryAccount,
            true,
          ),
        );
      });

      await tester.pumpWidget(
        _wrapApp(
          db,
          scopeKey: const ValueKey('editor-on'),
          home: const RecordEditorPage(),
        ),
      );
      await _settle(tester);
      expect(_assetPillLabel('默认银行卡'), findsOneWidget);

      // Pick catA -> skips hidden 老卡, auto-links 微信零钱.
      await tapCategory('测试餐饮A');
      expect(_assetPillLabel('微信零钱'), findsOneWidget);

      // Pick catB -> auto-links 支付宝余额.
      await tapCategory('测试购物B');
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);

      // Pick subcategory 无历史子项 under catB -> exact match ONLY, reverts to 默认银行卡 (NOT parent 支付宝余额).
      expect(find.byKey(const Key('cat-无历史子项')), findsOneWidget);
      await tester.tap(find.byKey(const Key('cat-无历史子项')));
      await _settle(tester, 4);
      expect(_assetPillLabel('默认银行卡'), findsOneWidget);

      // Pick subcategory 有历史子项 -> auto-links 微信零钱 (cross-type from reimbursable).
      await tester.tap(find.byKey(const Key('cat-有历史子项')));
      await _settle(tester, 4);
      expect(_assetPillLabel('微信零钱'), findsOneWidget);

      // Pick catEmpty -> reverts to 默认银行卡 (no stale 微信零钱 leaked).
      await tapCategory('无历史分类C');
      expect(_assetPillLabel('默认银行卡'), findsOneWidget);

      // Switch to catA (微信零钱) then switch type to Income (no category selected) -> reverts to 默认银行卡.
      await tapCategory('测试餐饮A');
      expect(_assetPillLabel('微信零钱'), findsOneWidget);
      await tester.tap(find.byKey(const Key('type-1')));
      await _settle(tester, 4);
      expect(_assetPillLabel('默认银行卡'), findsOneWidget);

      // Switch back to Expense, manually pick 支付宝余额 -> subsequent category taps NEVER overwrite it.
      await tester.tap(find.byKey(const Key('type-0')));
      await _settle(tester, 4);
      await tester.tap(find.byKey(const Key('asset')));
      await _settle(tester, 4);
      await tester.tap(find.text('支付宝余额').last);
      await _settle(tester, 4);
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);

      await tapCategory('测试餐饮A');
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);
      await tapCategory('无历史分类C');
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);

      // 3. Prefilled initialAsset (e.g. from AssetDetailPage) is NEVER overwritten by category taps.
      await tester.pumpWidget(
        _wrapApp(
          db,
          scopeKey: const ValueKey('editor-initial-asset'),
          home: RecordEditorPage(initialAsset: alipayId),
        ),
      );
      await _settle(tester);
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);
      await tapCategory('测试餐饮A');
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);

      // 4. Template with valid account is NEVER overwritten by category taps.
      await tester.pumpWidget(
        _wrapApp(
          db,
          scopeKey: const ValueKey('editor-template-asset'),
          home: RecordEditorPage(initialTemplateId: templateWithAcctId),
        ),
      );
      await _settle(tester);
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);
      await tapCategory('测试餐饮A');
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);

      // 5. CopyFrom with valid account is NEVER overwritten by category taps.
      await tester.pumpWidget(
        _wrapApp(
          db,
          scopeKey: const ValueKey('editor-copy-from'),
          home: RecordEditorPage(copyFromRecordId: existingRecordId),
        ),
      );
      await _settle(tester);
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);
      await tapCategory('测试餐饮A');
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);

      // 6. Editing existing record NEVER changes account when changing category.
      await tester.pumpWidget(
        _wrapApp(
          db,
          scopeKey: const ValueKey('editor-edit-existing'),
          home: RecordEditorPage(recordId: existingRecordId),
        ),
      );
      await _settle(tester);
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);
      await tapCategory('测试餐饮A');
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);

      // Unused local assertions sanity check
      expect(subBEmptyId, greaterThan(0));

      await closeCleanly();
    },
  );

  testWidgets(
    'RecordEditorPage integrates with autoSelectFirstCategory, refreshes history & resets manual lock on 再记, updates FX cleanly, and works inside DesktopRecordDialogPage',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final (db, closeCleanly) = await _openTestDb(tester);
      final ledger = LedgerService(db);
      final attSvc = BillAttachmentService(db);
      final queries = LedgerQueries(db);

      late int cnyAcctId;
      late int firstExpenseCatId;
      late String firstExpenseCatName;
      late int secondExpenseCatId;
      late String secondExpenseCatName;

      await tester.runAsync(() async {
        await CurrencyService(db).saveCurrency(
          commandId: 'fx-usd',
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        cnyAcctId = await ledger.createAsset(
          commandId: 'fx-cny-acct',
          name: '人民币钱包',
          initial: Money.parse('5000.00'),
        );
        await ledger.createAsset(
          commandId: 'fx-usd-acct',
          name: '美元卡',
          currency: 'USD',
          initial: Money.parse('1000.00'),
        );
        final cats = (await queries.getCategories(defaultBookId))
            .where((c) => c.type == 0 && !c.isHide && c.parentCatId == noRef)
            .toList();
        firstExpenseCatId = cats.first.id;
        firstExpenseCatName = cats.first.name;
        secondExpenseCatId = cats[1].id;
        secondExpenseCatName = cats[1].name;

        // First expense category's last bill used 人民币钱包.
        await ledger.saveRecord(
          commandId: 'fx-seed-first',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('18.00'),
            bookId: defaultBookId,
            categoryId: firstExpenseCatId,
            assetId: cnyAcctId,
            recordTime: 10000,
          ),
        );
        // Enable BOTH autoSelectFirstCategory & autoLinkCategoryAccount (no default account).
        await attSvc.saveDiyToolbarConfig(
          commandId: 'fx-cfg-both',
          config: DiyToolbarConfig.defaults()
              .setEnabled(DiyToolbarAction.autoSelectFirstCategory, true)
              .setEnabled(DiyToolbarAction.autoLinkCategoryAccount, true),
        );
      });

      await tester.pumpWidget(
        _wrapApp(
          db,
          scopeKey: const ValueKey('editor-fx-and-save-new'),
          home: const RecordEditorPage(),
        ),
      );
      await _settle(tester);

      // Opening immediately selects firstExpenseCat and auto-links 人民币钱包.
      expect(_assetPillLabel('人民币钱包'), findsOneWidget);

      // Tap secondExpenseCat (no history) -> reverts to 不选账户.
      await tester.tap(find.byKey(Key('cat-$secondExpenseCatName')));
      await _settle(tester, 4);
      expect(_assetPillLabel('不选账户'), findsOneWidget);

      // Manually select 美元卡 (USD), enter 12, and tap 再记.
      await tester.tap(find.byKey(const Key('asset')));
      await _settle(tester, 4);
      await tester.tap(find.text('美元卡').last);
      await _settle(tester, 4);
      expect(_assetPillLabel('美元卡'), findsOneWidget);

      await _tapKeypadDigits(tester, const ['1', '2']);
      await tester.tap(find.byKey(const Key('save-and-new')));
      await _settle(tester, 14);

      // After 再记: autoSelectFirstCategory resets to firstExpenseCat (which links 人民币钱包)
      // and manual lock is released!
      expect(_assetPillLabel('人民币钱包'), findsOneWidget);

      // Now tapping secondExpenseCat picks up the newly saved 美元卡 (USD) from refreshed history!
      await tester.tap(find.byKey(Key('cat-$secondExpenseCatName')));
      await _settle(tester, 4);
      expect(_assetPillLabel('美元卡'), findsOneWidget);

      // Tapping firstExpenseCat switches cleanly back to 人民币钱包 (CNY) with no exception.
      await tester.tap(find.byKey(Key('cat-$firstExpenseCatName')));
      await _settle(tester, 4);
      expect(_assetPillLabel('人民币钱包'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Verify DesktopRecordDialogPage (centered modal) inherits identical behavior!
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      await tester.pumpWidget(
        _wrapApp(
          db,
          scopeKey: const ValueKey('editor-desktop-modal'),
          platform: TargetPlatform.linux,
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: FilledButton(
                  key: const Key('open-desktop-editor-btn'),
                  onPressed: () => showDesktopRecordEditorDialog(ctx),
                  child: const Text('打开桌面记一笔'),
                ),
              ),
            ),
          ),
        ),
      );
      await _settle(tester, 4);
      await tester.tap(find.byKey(const Key('open-desktop-editor-btn')));
      await _settle(tester);
      expect(
        find.byKey(const Key('desktop-record-editor-dialog')),
        findsOneWidget,
      );
      expect(_assetPillLabel('人民币钱包'), findsOneWidget);
      await tester.tap(find.byKey(Key('cat-$secondExpenseCatName')));
      await _settle(tester, 4);
      expect(_assetPillLabel('美元卡'), findsOneWidget);
      expect(tester.takeException(), isNull);

      expect(secondExpenseCatId, greaterThan(0));

      await closeCleanly();
    },
  );

  testWidgets(
    'RecordEditorPage invalidates history across ON->OFF->再记->ON, aligns in-editor smart quick prefill & save invariant, and resolves cross-book copyFrom template history',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final (db, closeCleanly) = await _openTestDb(tester);
      final ledger = LedgerService(db);
      final catalog = CatalogService(db);
      final attSvc = BillAttachmentService(db);
      final tplSvc = TemplateRemarkService(db);
      final queries = LedgerQueries(db);

      late int wechatId;
      late int alipayId;
      late int book2Id;
      late int book2AcctId;
      late int foodCatId;
      late String foodCatName;
      late int emptyCatId;
      late String emptyCatName;
      late String book2CopySourceId;
      late int book2NoAcctTemplateId;

      await tester.runAsync(() async {
        wechatId = await ledger.createAsset(
          commandId: 'edge-wechat',
          name: '微信零钱',
          initial: Money.parse('1000.00'),
        );
        alipayId = await ledger.createAsset(
          commandId: 'edge-alipay',
          name: '支付宝余额',
          initial: Money.parse('1000.00'),
        );
        book2Id = await catalog.createBook(
          commandId: 'edge-book2',
          name: '差旅账本',
        );
        book2AcctId = await ledger.createAsset(
          commandId: 'edge-book2-acct',
          name: '差旅专卡',
          initial: Money.parse('2000.00'),
        );
        await db
            .into(db.assetBooks)
            .insert(
              AssetBooksCompanion.insert(assetId: book2AcctId, bookId: book2Id),
            );

        final cats1 = (await queries.getCategories(defaultBookId))
            .where((c) => c.type == 0 && !c.isHide && c.parentCatId == noRef)
            .toList();
        foodCatId = cats1.first.id;
        foodCatName = cats1.first.name;
        emptyCatId = await catalog.createCategory(
          commandId: 'edge-empty-cat',
          accountBookId: defaultBookId,
          name: '专属空白项',
          type: 0,
        );
        emptyCatName = '专属空白项';

        // Seed foodCat history in defaultBookId -> wechatId.
        await ledger.saveRecord(
          commandId: 'edge-seed-food',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('20.00'),
            bookId: defaultBookId,
            categoryId: foodCatId,
            assetId: wechatId,
            recordTime: 1000,
          ),
        );

        // Seed Book 2: a copy source bill on cat2A (with no account) + history on cat2B (book2AcctId)
        // + a no-account template pointing to cat2B.
        final cats2 = (await queries.getCategories(book2Id))
            .where((c) => c.type == 0 && !c.isHide && c.parentCatId == noRef)
            .toList();
        final cat2A = cats2[0];
        final cat2B = cats2[1];
        book2CopySourceId = await ledger.saveRecord(
          commandId: 'edge-book2-copy-src',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('30.00'),
            bookId: book2Id,
            categoryId: cat2A.id,
            assetId: noRef,
            recordTime: 2000,
          ),
        );
        await ledger.saveRecord(
          commandId: 'edge-book2-cat2b-hist',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('80.00'),
            bookId: book2Id,
            categoryId: cat2B.id,
            assetId: book2AcctId,
            recordTime: 3000,
          ),
        );
        book2NoAcctTemplateId = await tplSvc.saveTemplate(
          commandId: 'edge-book2-noacct-tpl',
          draft: TemplateDraft(
            name: '差旅无户模板',
            type: RecordType.expense,
            bookId: book2Id,
            money: Money.parse('45.00'),
            categoryId: cat2B.id,
            assetId: noRef,
          ),
        );

        // Start with autoLinkCategoryAccount ON (no default account).
        await attSvc.saveDiyToolbarConfig(
          commandId: 'edge-cfg-init-on',
          config: DiyToolbarConfig.defaults().setEnabled(
            DiyToolbarAction.autoLinkCategoryAccount,
            true,
          ),
        );
      });

      // 1. Live ON -> OFF -> save bill with alipay via 再记 -> ON must refresh history to alipay!
      await tester.pumpWidget(
        _wrapApp(
          db,
          scopeKey: const ValueKey('edge-cache-invalidation'),
          home: const RecordEditorPage(),
        ),
      );
      await _settle(tester);

      await tester.tap(find.byKey(Key('cat-$foodCatName')));
      await _settle(tester, 4);
      expect(_assetPillLabel('微信零钱'), findsOneWidget);

      // Toggle OFF while editor stays mounted.
      await tester.runAsync(() async {
        final cur = await attSvc.getDiyToolbarConfig();
        await attSvc.saveDiyToolbarConfig(
          commandId: 'edge-cfg-toggle-off',
          config: cur.setEnabled(
            DiyToolbarAction.autoLinkCategoryAccount,
            false,
          ),
        );
      });
      await _settle(tester);
      expect(_assetPillLabel('不选账户'), findsOneWidget);

      // Manually pick 支付宝余额 and save via 再记 while switch is OFF.
      await tester.tap(find.byKey(const Key('asset')));
      await _settle(tester, 4);
      await tester.tap(find.text('支付宝余额').last);
      await _settle(tester, 4);
      await _tapKeypadDigits(tester, const ['3', '5']);
      await tester.tap(find.byKey(const Key('save-and-new')));
      await _settle(tester, 14);

      // Reset to 不选账户 manually? No: re-open or clear touched lock — after 再记, _userTouchedAsset is false!
      //Wait: when autoSelectDefaultAccount is false and autoLinkCategoryAccount is false, 再记 keeps assetId = alipayId with _userTouchedAsset = false;
      // let's switch to another category and switch type so assetId is noRef, OR toggle autoLinkCategoryAccount ON after switching to foodCat!
      await tester.tap(find.byKey(const Key('type-1')));
      await _settle(tester, 4);
      await tester.tap(find.byKey(const Key('type-0')));
      await _settle(tester, 4);
      await tester.tap(find.byKey(Key('cat-$foodCatName')));
      await _settle(tester, 4);
      // Now turn switch back ON live -> must pull fresh history (支付宝余额, NOT stale 微信零钱)!
      await tester.runAsync(() async {
        final cur = await attSvc.getDiyToolbarConfig();
        await attSvc.saveDiyToolbarConfig(
          commandId: 'edge-cfg-toggle-on-again',
          config: cur.setEnabled(
            DiyToolbarAction.autoLinkCategoryAccount,
            true,
          ),
        );
      });
      await _settle(tester);
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);

      // 2. First switch to emptyCat so account reverts to 不选账户, then run in-editor
      // Smart Quick Prefill without account ('午饭 26') -> must actively auto-link 支付宝余额!
      final zoneScrollable = find
          .descendant(
            of: find.byKey(const Key('editor-zone2-scroll')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(Key('cat-$emptyCatName')),
        140,
        scrollable: zoneScrollable,
      );
      await _settle(tester, 2);
      await tester.tap(find.byKey(Key('cat-$emptyCatName')));
      await _settle(tester, 4);
      expect(_assetPillLabel('不选账户'), findsOneWidget);

      await tester.tap(
        find.byKey(const Key('record_editor_smart_fill_button')),
      );
      await _settle(tester, 6);
      await tester.enterText(
        find.byKey(const Key('smart_quick_text_input')),
        '午饭 26',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('smart_quick_parse_button')));
      await _settle(tester, 6);
      final sheetScrollable = find
          .descendant(
            of: find.byKey(const Key('smart_quick_list_view')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const Key('smart_quick_confirm_button')),
        160,
        scrollable: sheetScrollable,
      );
      await _settle(tester, 2);
      await tester.tap(find.byKey(const Key('smart_quick_confirm_button')));
      await _settle(tester, 6);
      // "午饭" resolves to 餐饮 (foodCatId) with no account in text -> immediately links 支付宝余额 on screen!
      expect(_assetPillLabel('支付宝余额'), findsOneWidget);
      expect(alipayId, greaterThan(0));

      // Switch back to emptyCat (no history -> 不选账户 on screen) and save via 再记 -> saved record MUST have assetId == noRef!
      await tester.scrollUntilVisible(
        find.byKey(Key('cat-$emptyCatName')),
        140,
        scrollable: zoneScrollable,
      );
      await _settle(tester, 2);
      await tester.tap(find.byKey(Key('cat-$emptyCatName')));
      await _settle(tester, 4);
      expect(_assetPillLabel('不选账户'), findsOneWidget);
      await tester.tap(find.byKey(const Key('save-and-new')));
      await _settle(tester, 14);
      final emptyCatRecords = await tester.runAsync(
        () => (db.select(
          db.records,
        )..where((r) => r.recordCatId.equals(emptyCatId))).get(),
      );
      expect(emptyCatRecords, hasLength(1));
      expect(emptyCatRecords!.single.assetId, noRef);

      // 3. Cross-book copyFrom (active book = defaultBookId, copied bill in book2Id) + tapping Book 2 no-account template chip!
      await tester.pumpWidget(
        _wrapApp(
          db,
          scopeKey: const ValueKey('edge-cross-book-copy-template'),
          home: RecordEditorPage(copyFromRecordId: book2CopySourceId),
        ),
      );
      await _settle(tester);
      expect(_assetPillLabel('不选账户'), findsOneWidget);

      final tplChip = find.byKey(Key('quick_template_$book2NoAcctTemplateId'));
      expect(tplChip, findsOneWidget);
      await tester.tap(tplChip);
      await _settle(tester, 6);
      expect(_assetPillLabel('差旅专卡'), findsOneWidget);

      await closeCleanly();
    },
  );
}
