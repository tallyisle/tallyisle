import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/data/budget/budget_service.dart';
import 'package:tallyisle/data/catalog/catalog_queries.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/domain/rules/auto_map_rules.dart'
    show autoMapDraftKey;
import 'package:tallyisle/domain/rules/budget_rules.dart'
    show SpecialBudgetMeta;
import 'package:tallyisle/features/books/books_page.dart';
import 'package:tallyisle/features/categories/categories_page.dart';
import 'package:tallyisle/features/search/search_page.dart';
import 'package:tallyisle/features/tags/tags_page.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  testWidgets('navigate to me page, manage books, categories, and tags', (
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

    // 1. Go to "更多"
    await tester.tap(find.text('更多'));
    await settle();
    expect(find.text('账本管理'), findsOneWidget);
    expect(find.text('分类管理'), findsOneWidget);
    expect(find.text('标签管理'), findsOneWidget);

    // 2. Open Books Page
    await tester.tap(find.byKey(const Key('me-books')));
    await settle();
    expect(find.text('日常账本'), findsOneWidget);
    expect(find.text('当前'), findsOneWidget);

    // Add a new book
    await tester.tap(find.byKey(const Key('add-book')));
    await settle();
    await tester.enterText(find.byKey(const Key('book-name')), '旅行账本');
    await tester.enterText(find.byKey(const Key('book-start-day')), '15');
    await tester.tap(find.byKey(const Key('book-save')));
    await settle();
    expect(find.text('旅行账本'), findsOneWidget);
    expect(find.text('每月 15 日起始'), findsOneWidget);

    // Tapping a non-current book switches to it directly
    await tester.tap(find.text('旅行账本'));
    await settle();
    await tester.tap(find.text('日常账本'));
    await settle();

    // Back to "我的"
    await tester.tap(find.byType(BackButton));
    await settle();

    // 3. Open Categories Page
    await tester.tap(find.byKey(const Key('me-categories')));
    await settle();
    expect(find.text('餐饮'), findsOneWidget);
    expect(find.text('购物'), findsOneWidget);

    // Add a top-level category (verify no redundant "点击更换图标" copy in modal)
    await tester.tap(find.byKey(const Key('add-category')));
    await settle();
    expect(find.textContaining('点击更换图标'), findsNothing);
    await tester.enterText(find.byKey(const Key('category-name')), '数码科技');
    await tester.tap(find.byKey(const Key('category-save')));
    await settle();
    await tester.scrollUntilVisible(
      find.text('数码科技'),
      240,
      scrollable: find
          .descendant(
            of: find.byType(ReorderableListView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await settle();
    expect(find.text('数码科技'), findsOneWidget);

    // Back to "我的"
    await tester.tap(find.byType(BackButton));
    await settle();

    // 4. Open Tags Page
    await tester.tap(find.byKey(const Key('me-tags')));
    await settle();
    expect(find.text('新建标签'), findsOneWidget);

    // Add a tag
    await tester.tap(find.byKey(const Key('add-tag')));
    await settle();
    await tester.enterText(find.byKey(const Key('tag-name')), '出差报销');
    await tester.tap(find.byKey(const Key('tag-save')));
    await settle();
    expect(find.text('出差报销'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await settle();
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets(
    '360dp anti-wrap & SearchPage unified SegmentedButton + TallyMultiSelectField (excluding groups & hidden tags)',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;

      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(db.close);
      });

      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
      }

      late String grpId;
      late String childId;
      late String hiddenId;
      await tester.runAsync(() async {
        final svc = CatalogService(db);
        await svc.createBook(
          commandId: 'narrow-book-2',
          name: '年度家庭旅行专项大账本',
          startDay: 10,
        );
        grpId = await svc.createTag(
          commandId: 'narrow-grp',
          name: '海外差旅报销汇总组',
          isGroup: true,
        );
        childId = await svc.createTag(
          commandId: 'narrow-child',
          name: '国际往返机票',
          parentTagId: grpId,
        );
        hiddenId = await svc.createTag(
          commandId: 'narrow-hidden',
          name: '已归档旧标签',
        );
        await svc.setTagHidden(
          commandId: 'narrow-hide',
          tagId: hiddenId,
          hidden: true,
        );
      });

      Widget wrap(Widget child) => ProviderScope(
        retry: (_, _) => null,
        overrides: [databaseProvider.overrideWith((ref) async => db)],
        child: MaterialApp(home: child),
      );

      // 1. BooksPage on 360dp: zero overflow, single-line title
      await tester.pumpWidget(wrap(const BooksPage()));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.text('年度家庭旅行专项大账本'), findsOneWidget);

      // 2. CategoriesPage on 360dp: zero overflow
      await tester.pumpWidget(wrap(const CategoriesPage()));
      await settle();
      expect(tester.takeException(), isNull);

      // 3. TagsPage on 360dp: zero overflow, group & child & hidden tags render cleanly
      await tester.pumpWidget(wrap(const TagsPage()));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.text('海外差旅报销汇总组'), findsOneWidget);
      expect(find.text('国际往返机票'), findsOneWidget);

      // 4. SearchPage on 360dp: full-width single-line SegmentedButton + TallyMultiSelectField
      await tester.pumpWidget(wrap(const SearchPage()));
      await settle();
      await tester.tap(find.byKey(const Key('search-filter-toggle')));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('search-type-segmented')), findsOneWidget);
      expect(find.byKey(const Key('search-tags-field')), findsOneWidget);

      // Open tag multi-select: excludes tag group (parent==1) and hidden tag!
      await tester.tap(find.byKey(const Key('search-tags-field')));
      await settle();
      expect(find.byKey(Key('search-tag-option-$childId')), findsOneWidget);
      expect(find.byKey(Key('search-tag-option-$grpId')), findsNothing);
      expect(find.byKey(Key('search-tag-option-$hiddenId')), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'CategoriesPage prompts migration target when deleting a 0-record category referenced only by a SpecialBudget (budget_type == 3) or auto_map cate draft',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(() async {
        await tester.runAsync(() => db.close());
      });

      Future<void> settle() async {
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      late int campCatId;
      late int targetCatId;
      late int specialBudgetId;
      late int draftCatId;
      await tester.runAsync(() async {
        await db.select(db.accountBooks).get();
        final catalog = CatalogService(db);
        final budgetSvc = BudgetService(db);
        final queries = CatalogQueries(db);

        final existingCats = await queries.getCategories(1);
        targetCatId = existingCats.firstWhere((c) => c.type == 0).id;
        campCatId = await catalog.createCategory(
          commandId: 'create-camp-cat',
          accountBookId: 1,
          name: '露营装备',
          type: 0,
        );
        draftCatId = await catalog.createCategory(
          commandId: 'create-draft-cat',
          accountBookId: 1,
          name: '识账草稿分类',
          type: 0,
        );

        specialBudgetId = await budgetSvc.upsertSpecialBudget(
          commandId: 'create-sp-budget',
          bookId: 1,
          name: '五一露营专项',
          amountMinor: BigInt.from(150000),
          startDate: '2026-05-01',
          endDate: '2026-05-05',
          categoryIds: <int>[campCatId],
        );

        await db
            .into(db.autoMaps)
            .insert(
              AutoMapsCompanion.insert(
                key: autoMapDraftKey,
                mapInfo: const Value('{}'),
                draft: Value('{"cate":$draftCatId,"money":1200}'),
              ),
            );

        expect(await queries.countCategoryReferences(campCatId), 1);
        expect(await queries.countCategoryReferences(draftCatId), 1);
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: CategoriesPage()),
        ),
      );
      await settle();

      final menuFinder = find.byKey(Key('cat-menu-$campCatId'));
      await tester.scrollUntilVisible(
        menuFinder,
        200,
        scrollable: find
            .descendant(
              of: find.byType(ReorderableListView),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await settle();
      await tester.tap(menuFinder);
      await settle();
      await tester.tap(find.text('删除'));
      await settle();

      // Must open migration sheet rather than plain delete dialog!
      expect(find.text('迁移并删除分类'), findsOneWidget);
      await tester.tap(find.byKey(const Key('confirm-migrate-delete')));
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.text('露营装备'), findsNothing);

      final updatedBudget = await tester.runAsync(
        () => (db.select(
          db.budgets,
        )..where((t) => t.id.equals(specialBudgetId))).getSingle(),
      );
      final updatedMeta = SpecialBudgetMeta.fromBudgetRow(
        extraInfo: updatedBudget!.extraInfo,
        remark: updatedBudget.remark,
        section: updatedBudget.section,
      );
      expect(updatedMeta.categoryIds, <int>[targetCatId]);

      await tester.pumpWidget(const SizedBox());
      await settle();
      await tester.pump(const Duration(seconds: 1));
    },
  );
}
