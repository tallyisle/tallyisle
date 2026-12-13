import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/currency_rates.dart'
    show rateToAnchorFromPrice;
import 'package:tallyisle/features/backup/post_restore_refresh.dart'
    show invalidateAllAfterDatabaseReplaceForContainer;
import 'package:tallyisle/features/common/tally_card.dart';
import 'package:tallyisle/features/records/record_labels.dart' show recordLabel;
import 'package:tallyisle/features/search/search_page.dart';
import 'package:tallyisle/features/stats/annual_report_page.dart'
    show annualReportYearProvider;

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 14; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<
    ({
      AppDatabase db,
      int book2Id,
      int book3Id,
      String r1CnyId,
      String r2UsdId,
      String r2OfficeId,
      String r3TravelId,
      int book2OnlyAssetId,
    })
  >
  seedCrossBookFixture() async {
    final db = AppDatabase(NativeDatabase.memory());
    final catalog = CatalogService(db);
    final ledger = LedgerService(db);
    var cmdN = 0;
    String cmd() => 'cmd-se-${cmdN++}';

    // Seed USD rate: 1 USD = 7.20 CNY
    await db
        .into(db.currencies)
        .insertOnConflictUpdate(
          CurrenciesCompanion.insert(
            code: 'USD',
            name: '美元',
            symbol: r'$',
            rateToAnchor: rateToAnchorFromPrice('7.20'),
            anchorCode: 'CNY',
          ),
        );

    final book2Id = await catalog.createBook(commandId: cmd(), name: '公司账本');
    final book3Id = await catalog.createBook(commandId: cmd(), name: '旅行账本');

    // Accounts
    final cnyCard = await ledger.createAsset(
      commandId: cmd(),
      name: '招商银行',
      initial: Money.parse('10000.00'),
    );
    final usdCard = await ledger.createAsset(
      commandId: cmd(),
      name: '招行美元卡',
      initial: Money.parse('1000.00', currency: 'USD'),
      currency: 'USD',
    );
    final book2OnlyAssetId = await ledger.createAsset(
      commandId: cmd(),
      name: '对公专户',
      initial: Money.parse('5000.00'),
    );
    await db
        .into(db.assetBooks)
        .insert(
          AssetBooksCompanion.insert(
            assetId: book2OnlyAssetId,
            bookId: book2Id,
          ),
        );

    Future<int> findCat(int bId, String name) async =>
        (await (db.select(db.recordCategories)..where(
                  (c) => c.accountBookId.equals(bId) & c.name.equals(name),
                ))
                .getSingle())
            .id;

    final b1Food = await findCat(1, '餐饮');
    final b2Food = await findCat(book2Id, '餐饮');
    final b3Food = await findCat(book3Id, '餐饮');

    // Book 2 subcategory under 餐饮 & book2-only top-level 办公
    final b2SubLunch = await catalog.createCategory(
      commandId: cmd(),
      accountBookId: book2Id,
      name: '商务简餐',
      type: RecordType.expense,
      parentCatId: b2Food,
    );
    final b2Office = await catalog.createCategory(
      commandId: cmd(),
      accountBookId: book2Id,
      name: '办公',
      type: RecordType.expense,
    );

    final tripTagId = await catalog.createTag(
      commandId: cmd(),
      name: '上海出差',
      color: '#1E88E5',
    );

    final day = DateTime(2026, 12, 10, 12, 0).millisecondsSinceEpoch;

    // Book 1 CNY expense: 28.00 CNY (on 2026-12-10)
    final r1CnyId = await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: Money.parse('28.00'),
        bookId: 1,
        recordTime: day,
        categoryId: b1Food,
        assetId: cnyCard,
        remark: '日常午餐',
      ),
    );

    // Book 2 legacy USD expense (no extra_info.curr): 10.00 USD -> 72.00 CNY (on 2026-12-10)
    final r2UsdId = await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: Money.parse('10.00', currency: 'USD'),
        bookId: book2Id,
        recordTime: day + 1000,
        categoryId: b2SubLunch,
        assetId: usdCard,
        remark: '客户接待',
        tagIds: [tripTagId],
      ),
    );
    await (db.update(db.records)..where((r) => r.recordId.equals(r2UsdId)))
        .write(const RecordsCompanion(extraInfo: Value(null)));

    // Book 2 CNY expense under book2-only category 办公: 50.00 CNY (on 2026-12-09)
    final r2OfficeId = await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: Money.parse('50.00'),
        bookId: book2Id,
        recordTime: DateTime(2026, 12, 9, 10, 0).millisecondsSinceEpoch,
        categoryId: b2Office,
        assetId: book2OnlyAssetId,
        remark: '打印纸采购',
      ),
    );

    // Book 3 CNY expense: 40.00 CNY (on 2026-12-08)
    final r3TravelId = await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.expense,
        money: Money.parse('40.00'),
        bookId: book3Id,
        recordTime: DateTime(2026, 12, 8, 9, 0).millisecondsSinceEpoch,
        categoryId: b3Food,
        assetId: cnyCard,
        remark: '机场便当',
      ),
    );

    return (
      db: db,
      book2Id: book2Id,
      book3Id: book3Id,
      r1CnyId: r1CnyId,
      r2UsdId: r2UsdId,
      r2OfficeId: r2OfficeId,
      r3TravelId: r3TravelId,
      book2OnlyAssetId: book2OnlyAssetId,
    );
  }

  testWidgets(
    'SearchPage enhanced cross-book scope pill, merged multi-category filter, multi-currency consistency & zero overflow at 360x640 @ 1.2x',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
        debugDefaultTargetPlatformOverride = null;
      });

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.2;

      final f = await seedCrossBookFixture();

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => f.db)],
          child: const MaterialApp(home: SearchPage()),
        ),
      );
      await _settle(tester);

      expect(tester.takeException(), isNull);
      expect(find.byType(Divider), findsNothing);

      // 1. Default state: follows current book (日常账本), pill not highlighted
      final pillWidget = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('search-book-scope-pill')),
      );
      expect(pillWidget.label, '日常账本');
      expect(pillWidget.highlighted, isFalse);
      expect(pillWidget.maxWidth, 92.0); // < 420dp width guard
      expect(find.byKey(Key('search-record-${f.r1CnyId}')), findsOneWidget);
      expect(find.byKey(Key('search-record-${f.r2UsdId}')), findsNothing);
      // Single-line CNY record has no base equivalent line
      expect(
        find.byKey(Key('search-record-base-eq-${f.r1CnyId}')),
        findsNothing,
      );

      // 2. Tap book scope pill -> select all books (全选 -> 确定)
      await tester.tap(find.byKey(const Key('search-book-scope-pill')));
      await _settle(tester);
      expect(find.text('选择账本范围'), findsOneWidget);

      await tester.tap(
        find.byKey(const Key('tally-multiselect-select-all-btn')),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await _settle(tester);
      expect(tester.takeException(), isNull);

      final allPill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('search-book-scope-pill')),
      );
      expect(allPill.label, '全部账本');
      expect(allPill.highlighted, isTrue);

      // Filter toggle badge reflects panel filters ONLY (stays hidden when only book scope changed)
      final badge = tester.widget<Badge>(
        find.descendant(
          of: find.byKey(const Key('search-filter-toggle')),
          matching: find.byType(Badge),
        ),
      );
      expect(badge.isLabelVisible, isFalse);

      // All 4 records across 3 books appear, with cross-book prefix & resolved category names
      expect(find.byKey(Key('search-record-${f.r1CnyId}')), findsOneWidget);
      expect(find.byKey(Key('search-record-${f.r2UsdId}')), findsOneWidget);
      expect(find.byKey(Key('search-record-${f.r2OfficeId}')), findsOneWidget);
      expect(find.byKey(Key('search-record-${f.r3TravelId}')), findsOneWidget);

      // Cross-book row resolves true subcategory title & book-name prefix & #tag badge
      expect(find.text('餐饮 · 商务简餐'), findsOneWidget);
      expect(find.text('未分类'), findsNothing);
      expect(find.textContaining('公司账本 · 招行美元卡 · 客户接待'), findsOneWidget);
      expect(find.text('#上海出差'), findsOneWidget);

      // Multi-currency consistency:
      // 2026-12-10 has CNY 28.00 + legacy USD 10.00 (≈ ¥72.00) = ¥100.00
      // Total across all books: 28 + 72 + 50 + 40 = ¥190.00
      expect(
        tester
            .widget<Text>(find.byKey(const Key('search-summary-expense')))
            .data,
        '¥190.00',
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const Key('daily-card-expense-2026-12-10')),
            )
            .data,
        '支 ¥100.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(Key('search-record-base-eq-${f.r2UsdId}')))
            .data,
        '≈ ¥72.00',
      );

      // 3. Expand filter panel -> verify smart-merged multi-category filter
      await tester.tap(find.byKey(const Key('search-filter-toggle')));
      await _settle(tester);
      expect(tester.takeException(), isNull);

      final catField = find.byKey(const Key('search-categories-field'));
      await tester.ensureVisible(catField);
      await _settle(tester);
      await tester.tap(catField);
      await _settle(tester);
      expect(tester.takeException(), isNull);

      // Shared '餐饮' merged into 1 option; book2-only '办公' has '公司账本' subtitle
      final mergedFoodOption = find.byKey(
        const Key('search-category-option-0|餐饮|'),
      );
      final officeOption = find.byKey(
        const Key('search-category-option-0|办公|'),
      );
      expect(mergedFoodOption, findsOneWidget);
      expect(officeOption, findsOneWidget);
      expect(
        find.descendant(of: officeOption, matching: find.text('公司账本')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: mergedFoodOption, matching: find.text('日常账本')),
        findsNothing,
      );

      // Select merged '餐饮' + book2-only '办公'
      await tester.tap(mergedFoodOption);
      await _settle(tester);
      await tester.ensureVisible(officeOption);
      await _settle(tester);
      await tester.tap(officeOption);
      await _settle(tester);
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await _settle(tester);

      // Panel filter badge is now visible
      final badgeAfterCat = tester.widget<Badge>(
        find.descendant(
          of: find.byKey(const Key('search-filter-toggle')),
          matching: find.byType(Badge),
        ),
      );
      expect(badgeAfterCat.isLabelVisible, isTrue);

      // Collapse panel -> verify records from all 3 books (including book2 subcategory!) matched
      await tester.tap(find.byKey(const Key('search-filter-toggle')));
      await _settle(tester);
      expect(find.byKey(Key('search-record-${f.r1CnyId}')), findsOneWidget);
      expect(find.byKey(Key('search-record-${f.r2UsdId}')), findsOneWidget);
      expect(find.byKey(Key('search-record-${f.r2OfficeId}')), findsOneWidget);
      expect(find.byKey(Key('search-record-${f.r3TravelId}')), findsOneWidget);

      // 4. Select subset 2 of 3 books -> label shows '2 个账本', book 3 excluded
      await tester.tap(find.byKey(const Key('search-book-scope-pill')));
      await _settle(tester);
      await tester.tap(find.byKey(Key('search-book-option-${f.book3Id}')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await _settle(tester);

      final subsetPill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('search-book-scope-pill')),
      );
      expect(subsetPill.label, '2 个账本');
      expect(subsetPill.highlighted, isTrue);
      expect(find.byKey(Key('search-record-${f.r3TravelId}')), findsNothing);
      expect(find.byKey(Key('search-record-${f.r2OfficeId}')), findsOneWidget);

      // 5. Confirm empty (清空 -> 确定) -> safely resets to currentBookId (highlighted == false)
      await tester.tap(find.byKey(const Key('search-book-scope-pill')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('tally-multiselect-clear-btn')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await _settle(tester);

      final resetEmptyPill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('search-book-scope-pill')),
      );
      expect(resetEmptyPill.label, '日常账本');
      expect(resetEmptyPill.highlighted, isFalse);
      expect(find.byKey(Key('search-record-${f.r1CnyId}')), findsOneWidget);
      expect(find.byKey(Key('search-record-${f.r2UsdId}')), findsNothing);

      // 6. Select single non-current book -> label is '公司账本', highlighted == true, no book prefix
      await tester.tap(find.byKey(const Key('search-book-scope-pill')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('tally-multiselect-clear-btn')));
      await _settle(tester);
      await tester.tap(find.byKey(Key('search-book-option-${f.book2Id}')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await _settle(tester);

      final nonCurrentPill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('search-book-scope-pill')),
      );
      expect(nonCurrentPill.label, '公司账本');
      expect(nonCurrentPill.highlighted, isTrue);
      expect(find.textContaining('公司账本 · '), findsNothing);

      // 7. Reset filters resets BOTH book scope and panel filters back to current active book
      await tester.tap(find.byKey(const Key('search-filter-toggle')));
      await _settle(tester);
      final resetBtn = find.byKey(const Key('search-reset-filters'));
      await tester.ensureVisible(resetBtn);
      await _settle(tester);
      await tester.tap(resetBtn);
      await _settle(tester);

      final afterResetPill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('search-book-scope-pill')),
      );
      expect(afterResetPill.label, '日常账本');
      expect(afterResetPill.highlighted, isFalse);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      await _settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(() => f.db.close());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'SearchPage desktop 1280x800: wide pill maxWidth 148, account picker filters by active books, zero overflow',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        debugDefaultTargetPlatformOverride = null;
      });

      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      final f = await seedCrossBookFixture();

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => f.db)],
          child: const MaterialApp(home: SearchPage()),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);

      final pill = tester.widget<TallyTopBarPill>(
        find.byKey(const Key('search-book-scope-pill')),
      );
      expect(pill.maxWidth, 148.0);

      // Expand filter panel -> in Book 1 single-book mode, book2-only account '对公专户' is excluded
      await tester.tap(find.byKey(const Key('search-filter-toggle')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('search-account-field')));
      await _settle(tester);
      expect(find.text('招商银行'), findsWidgets);
      expect(find.text('对公专户'), findsNothing);

      // Close account dialog
      await tester.tap(find.byType(CloseButton));
      await _settle(tester);

      // Switch to all books -> now '对公专户' appears in account picker!
      await tester.tap(find.byKey(const Key('search-book-scope-pill')));
      await _settle(tester);
      await tester.tap(
        find.byKey(const Key('tally-multiselect-select-all-btn')),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await _settle(tester);

      await tester.tap(find.byKey(const Key('search-account-field')));
      await _settle(tester);
      expect(find.text('对公专户'), findsOneWidget);
      await tester.tap(find.byType(CloseButton));
      await _settle(tester);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      await _settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(() => f.db.close());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'SearchPage drops deleted tag IDs instead of hiding all records, resets mounted state on database replace, and recordLabel resolves legacy foreign debt currencies',
    (tester) async {
      final f = await seedCrossBookFixture();
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [databaseProvider.overrideWith((ref) async => f.db)],
      );

      // Clear pre-seeded tags so onlyTagId is the sole selectable tag
      final onlyTagId = (await tester.runAsync(() async {
        final catalog = CatalogService(f.db);
        final existingTags = await f.db.select(f.db.tags).get();
        for (final t in existingTags) {
          await catalog.deleteTag(
            commandId: 'cmd-clear-tag-${t.tagId}',
            tagId: t.tagId,
          );
        }
        final tid = await catalog.createTag(
          commandId: 'cmd-only-search-tag',
          name: '限时项目',
        );
        await f.db
            .into(f.db.tagRecords)
            .insert(
              TagRecordsCompanion.insert(tagId: tid, recordId: f.r1CnyId),
            );
        return tid;
      }))!;

      // Also seed an extra untagged bill in Book 1
      final untaggedId = (await tester.runAsync(() async {
        final ledger = LedgerService(f.db);
        return ledger.saveRecord(
          commandId: 'cmd-untagged-b1',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('35.00'),
            assetId: 1,
            categoryId: 1,
            recordTime: DateTime(2026, 6, 12, 12).millisecondsSinceEpoch,
            remark: '未标日常单',
          ),
        );
      }))!;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: SearchPage()),
        ),
      );
      await _settle(tester);
      expect(find.byKey(Key('search-record-$untaggedId')), findsOneWidget);

      // Filter by #限时项目 -> untagged bill hidden
      await tester.tap(find.byKey(const Key('search-filter-toggle')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('search-tags-field')));
      await _settle(tester);
      await tester.tap(find.byKey(Key('search-tag-option-$onlyTagId')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await _settle(tester);
      expect(find.byKey(Key('search-record-$untaggedId')), findsNothing);

      // Delete the only tag while SearchPage remains mounted -> filter must not orphan!
      await tester.runAsync(
        () => CatalogService(
          f.db,
        ).deleteTag(commandId: 'cmd-del-only-search-tag', tagId: onlyTagId),
      );
      await _settle(tester);
      expect(find.byKey(const Key('search-tags-field')), findsNothing);
      expect(find.byKey(Key('search-record-$untaggedId')), findsOneWidget);

      // Enter keyword: incremental 3-way cloud sync merge (`isFullReplace: false`)
      // must NOT wipe the user's active search query, whereas full DB replace
      // (`isFullReplace: true`) resets mounted SearchPage directly via stream
      // without needing `container.invalidate(databaseProvider)`!
      await tester.enterText(
        find.byKey(const Key('search-keyword-field')),
        '不存在的关键词',
      );
      await _settle(tester);
      expect(find.byKey(Key('search-record-$untaggedId')), findsNothing);

      f.db.notifyDatabaseReplaced(isFullReplace: false);
      await _settle(tester);
      expect(find.byKey(Key('search-record-$untaggedId')), findsNothing);

      f.db.notifyDatabaseReplaced(isFullReplace: true);
      await _settle(tester);
      expect(find.byKey(Key('search-record-$untaggedId')), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      container.dispose();
      await _settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(() => f.db.close());
    },
  );

  test(
    'post-restore refresh resets annualReportYearProvider & recordLabel resolves legacy foreign debt currencies',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );
      addTearDown(() async {
        container.dispose();
        await db.close();
      });

      container.read(annualReportYearProvider.notifier).setYear(2021);
      expect(container.read(annualReportYearProvider), 2021);

      await invalidateAllAfterDatabaseReplaceForContainer(
        container,
        syncPlatformWidgets: false,
      );
      expect(container.read(annualReportYearProvider), DateTime.now().year);

      // Verify recordLabel booked currency fallback for legacy borrowIn (from=CNY debt, to=USD funding)
      final assets = <Asset>[
        Asset(
          id: 91,
          name: '人民币借款方',
          balanceMinor: BigInt.from(10000),
          type: AssetType.debt,
          subType: AssetType.debtBorrow,
          createDate: 1700000000000,
          sort: 0,
          icon: '',
          initMoneyMinor: BigInt.zero,
          isDefault: false,
          isEffectiveAsset: 0,
          usedTimes: 0,
          status: AssetStatus.active,
          currency: 'CNY',
        ),
        Asset(
          id: 92,
          name: '美元收款卡',
          balanceMinor: BigInt.from(1000),
          type: AssetType.normal,
          subType: noRef,
          createDate: 1700000000000,
          sort: 1,
          icon: '',
          initMoneyMinor: BigInt.zero,
          isDefault: false,
          isEffectiveAsset: 1,
          usedTimes: 0,
          status: AssetStatus.active,
          currency: 'USD',
        ),
      ];
      final legacyBorrow = LedgerRecord(
        recordId: 'legacy-borrow-fx',
        type: RecordType.borrowIn,
        subType: RecordDirection.none,
        moneyMinor: BigInt.from(1000),
        remark: '',
        recordTime: 1700000000000,
        recordCatId: noRef,
        assetId: noRef,
        fromAssetId: 91,
        toAssetId: 92,
        accountBookId: 1,
        periodId: noRef,
        platformId: noRef,
        excludeBudget: false,
        excludeExIn: false,
        createDate: 1700000000000,
      );
      final borrowLbl = recordLabel(legacyBorrow, const [], assets);
      expect(borrowLbl.amount, '+USD 10.00');

      for (final (t, sub, expectedAmt) in const <(int, int, String)>[
        (RecordType.borrowIn, RecordDirection.none, '+USD 10.00'),
        (RecordType.collect, RecordDirection.none, '+USD 10.00'),
        (RecordType.lendOut, RecordDirection.none, '-USD 10.00'),
        (RecordType.repay, RecordDirection.none, '-USD 10.00'),
        (RecordType.debtInterest, RecordDirection.income, '+USD 10.00'),
        (RecordType.debtInterest, RecordDirection.expense, '-USD 10.00'),
      ]) {
        final assetOnlyDebt = LedgerRecord(
          recordId: 'legacy-asset-only-$t-$sub',
          type: t,
          subType: sub,
          moneyMinor: BigInt.from(1000),
          remark: '',
          recordTime: 1700000000000,
          recordCatId: noRef,
          assetId: 92,
          fromAssetId: noRef,
          toAssetId: noRef,
          accountBookId: 1,
          periodId: noRef,
          platformId: noRef,
          excludeBudget: false,
          excludeExIn: false,
          createDate: 1700000000000,
        );
        expect(
          recordLabel(assetOnlyDebt, const [], assets).amount,
          expectedAmt,
        );
      }
    },
  );
}
