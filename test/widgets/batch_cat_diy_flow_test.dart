import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart'
    show BooleanExpressionOperators, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/catalog_queries.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/debt/debt_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/domain/rules/debt_rules.dart';
import 'package:tallyisle/features/attachments/attachment_providers.dart';
import 'package:tallyisle/features/batch_edit/batch_edit_page.dart';
import 'package:tallyisle/features/category_transfer/category_transfer_page.dart';
import 'package:tallyisle/features/category_transfer/category_transfer_providers.dart';
import 'package:tallyisle/features/common/tally_card.dart';
import 'package:tallyisle/features/common/tally_form_fields.dart';
import 'package:tallyisle/features/receipt/diy_toolbar_settings_page.dart';
import 'package:tallyisle/features/receipt/receipt_diy_providers.dart';
import 'package:tallyisle/features/receipt/record_receipt_dialog.dart';
import 'package:tallyisle/platform/files.dart';

final Uint8List _validPng = Uint8List.fromList(<int>[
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
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    for (var i = 0; i < 14; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  Future<void> unmountCleanly(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
    await tester.pump(const Duration(seconds: 1));
  }

  void clearSnacks(WidgetTester tester, Type pageType) {
    final matches = find.byType(pageType).evaluate();
    if (matches.isNotEmpty) {
      ScaffoldMessenger.of(matches.first).clearSnackBars();
    }
  }

  testWidgets(
    'CategoryTransferPage exports/imports JSON, copies across books, and migrates category bills',
    (tester) async {
      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(db.close);
      });

      final catalog = CatalogService(db);
      final queries = CatalogQueries(db);
      final ledger = LedgerService(db);

      int book2Id = 0;
      await tester.runAsync(() async {
        book2Id = await catalog.createBook(
          commandId: 'w-cat-book2',
          name: '旅行账本',
        );
        await catalog.createCategory(
          commandId: 'w-cat-custom',
          accountBookId: defaultBookId,
          name: '露营装备',
          type: 0,
        );
        final cats = await queries.watchCategories(defaultBookId).first;
        final src = cats.first;
        await ledger.saveRecord(
          commandId: 'w-cat-rec1',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('36.00'),
            recordTime: DateTime(2026, 6, 1, 10).millisecondsSinceEpoch,
            bookId: defaultBookId,
            categoryId: src.id,
          ),
        );
      });

      Uint8List? exportedJsonBytes;
      final incomingPackBytes = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'format': categoryPackFormat,
            'version': 1,
            'bookName': '外部方案',
            'exportedAtMs': 1730000000000,
            'categories': [
              {
                'name': '数码配件',
                'type': 0,
                'children': [
                  {'name': '充电器', 'type': 0},
                ],
              },
            ],
          }),
        ),
      );

      final fileAccess = FileAccess(
        onSaveBytes: (name, bytes, mime) async {
          exportedJsonBytes = bytes;
        },
        onShareBytes: (name, bytes, mime, subject) async {},
        onPickBytes: (_) async => SelectedBytes('pack.json', incomingPackBytes),
      );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            categoryTransferFileAccessProvider.overrideWithValue(fileAccess),
          ],
          child: const MaterialApp(home: CategoryTransferPage()),
        ),
      );
      await settle(tester);

      // Tab 1: Export & Import JSON
      await tester.tap(find.byKey(const Key('cat-export-save-btn')));
      await settle(tester);
      expect(exportedJsonBytes, isNotNull);
      expect(
        find.byKey(const Key('cat-transfer-status-banner')),
        findsOneWidget,
      );

      clearSnacks(tester, CategoryTransferPage);
      await tester.pump();
      await tester.drag(find.byType(ListView).first, const Offset(0, -250));
      await settle(tester);
      final importBtn = find.byKey(const Key('cat-import-pick-btn'));
      await tester.ensureVisible(importBtn);
      await settle(tester);
      await tester.tap(importBtn);
      await settle(tester);
      expect(find.text('确认导入分类方案'), findsOneWidget);
      await tester.tap(find.text('确认导入'));
      await settle(tester);

      final book1Cats = await tester.runAsync(
        () => queries.watchCategories(defaultBookId).first,
      );
      expect(book1Cats!.any((c) => c.name == '数码配件'), isTrue);
      expect(book1Cats.any((c) => c.name == '充电器'), isTrue);

      clearSnacks(tester, CategoryTransferPage);
      await tester.pump();

      // Tab 2: Cross-book copy from Book 1 -> Book 2
      await tester.tap(find.byKey(const Key('cat-transfer-tab-copy')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('cat-copy-submit-btn')));
      await settle(tester);

      final book2Cats = await tester.runAsync(
        () => queries.watchCategories(book2Id).first,
      );
      expect(book2Cats!.any((c) => c.name == '露营装备'), isTrue);
      expect(book2Cats.any((c) => c.name == '数码配件'), isTrue);

      if (find.text('知道了').evaluate().isNotEmpty) {
        await tester.tap(find.text('知道了'));
        await settle(tester);
      }
      clearSnacks(tester, CategoryTransferPage);
      await tester.pump();

      // Tab 3: Intra-book category migration
      await tester.tap(find.byKey(const Key('cat-transfer-tab-migrate')));
      await settle(tester);
      await tester.drag(find.byType(ListView).first, const Offset(0, -300));
      await settle(tester);
      final migrateBtn = find.byKey(const Key('cat-migrate-submit-btn'));
      await tester.ensureVisible(migrateBtn);
      await settle(tester);
      await tester.tap(migrateBtn);
      await settle(tester);
      expect(find.text('确认迁移分类关联数据'), findsOneWidget);
      await tester.tap(find.text('确认迁移'));
      await settle(tester);
      expect(find.textContaining('迁移完成'), findsWidgets);

      await unmountCleanly(tester);
    },
  );

  testWidgets(
    'BatchEditPage supports select/invert, batch edit sheet, and batch delete with balance conservation',
    (tester) async {
      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(db.close);
      });

      final catalog = CatalogService(db);
      final queries = CatalogQueries(db);
      final ledger = LedgerService(db);

      var walletA = 0;
      var walletB = 0;
      var tagId = '';
      var rec1 = '';
      var rec2 = '';
      await tester.runAsync(() async {
        walletA = await ledger.createAsset(
          commandId: 'w-be-a1',
          name: '钱包A',
          initial: Money.parse('500.00'),
        );
        walletB = await ledger.createAsset(
          commandId: 'w-be-a2',
          name: '钱包B',
          initial: Money.parse('800.00'),
        );
        tagId = await catalog.createTag(commandId: 'w-be-tag', name: '餐饮标签');
        final cats = await queries.watchCategories(defaultBookId).first;
        final food = cats.firstWhere((c) => c.type == 0 && c.name == '餐饮');

        rec1 = await ledger.saveRecord(
          commandId: 'w-be-r1',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('40.00'),
            recordTime: DateTime(2026, 7, 1, 12).millisecondsSinceEpoch,
            bookId: defaultBookId,
            categoryId: food.id,
            assetId: walletA,
            remark: '午餐面条',
          ),
        );
        rec2 = await ledger.saveRecord(
          commandId: 'w-be-r2',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('60.00'),
            recordTime: DateTime(2026, 7, 2, 19).millisecondsSinceEpoch,
            bookId: defaultBookId,
            categoryId: food.id,
            assetId: walletA,
            remark: '晚餐火锅',
          ),
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: BatchEditPage()),
        ),
      );
      await settle(tester);

      expect(find.text('已选 0 笔'), findsOneWidget);
      final bookPillFinder = find.descendant(
        of: find.byType(AppBar),
        matching: find.byKey(const Key('batch-book-dropdown')),
      );
      expect(bookPillFinder, findsOneWidget);
      expect(tester.widget<TallyTopBarPill>(bookPillFinder).label, '日常账本');
      expect(find.byType(TallyFormCard), findsNothing);
      final searchRect = tester.getRect(
        find.byKey(const Key('batch-search-input')),
      );
      final selectAllRect = tester.getRect(
        find.byKey(const Key('batch-select-all')),
      );
      expect(
        (searchRect.center.dy - selectAllRect.center.dy).abs(),
        lessThan(4),
      );

      // Select all -> 2 selected
      await tester.tap(find.byKey(const Key('batch-select-all')));
      await settle(tester);
      expect(find.text('已选 2 笔'), findsOneWidget);

      // Open batch edit sheet -> change funding account to walletB + add tag
      await tester.tap(find.byKey(const Key('batch-open-edit-btn')));
      await settle(tester);

      await tester.tap(find.byKey(const Key('batch-toggle-asset')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('batch-target-asset')));
      await settle(tester);
      await tester.tap(find.text('钱包B').last);
      await settle(tester);

      final addTagsPicker = find.byKey(const Key('batch-add-tags-picker'));
      await tester.ensureVisible(addTagsPicker);
      await tester.tap(addTagsPicker);
      await settle(tester);
      await tester.tap(find.byKey(Key('batch-add-tag-$tagId')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await settle(tester);

      final applyBtn = find.byKey(const Key('batch-apply-edit-btn'));
      await tester.ensureVisible(applyBtn);
      await tester.tap(applyBtn);
      await settle(tester);

      clearSnacks(tester, BatchEditPage);
      await tester.pump();

      // Verify walletA restored to 500.00 and walletB updated to 700.00
      final assetsAfterEdit = await tester.runAsync(
        () => db.select(db.assets).get(),
      );
      expect(
        assetsAfterEdit!.singleWhere((a) => a.id == walletA).balanceMinor,
        BigInt.from(50000),
      );
      expect(
        assetsAfterEdit.singleWhere((a) => a.id == walletB).balanceMinor,
        BigInt.from(70000),
      );

      // Now select rec1 and batch delete it -> walletB becomes 740.00
      await tester.tap(find.byKey(Key('batch-item-$rec1')));
      await settle(tester);
      expect(find.text('已选 1 笔'), findsOneWidget);

      await tester.tap(find.byKey(const Key('batch-delete-btn')));
      await settle(tester);
      expect(find.text('确认批量删除'), findsOneWidget);
      await tester.tap(find.text('确认删除'));
      await settle(tester);

      final remaining = await tester.runAsync(
        () => db.select(db.records).get(),
      );
      expect(remaining!.map((r) => r.recordId).toList(), [rec2]);
      final walletBAfterDelete = await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((t) => t.id.equals(walletB))).getSingle(),
      );
      expect(walletBAfterDelete!.balanceMinor, BigInt.from(74000));

      await unmountCleanly(tester);
    },
  );

  testWidgets(
    'BillAttachmentStrip & BillImagesPage add image, render monthly gallery, and clean orphan cache',
    (tester) async {
      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      final tempDir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('tallyisle_m6a_ui_'),
      );
      final attDir = Directory(p.join(tempDir!.path, 'attachments'));

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final queries = CatalogQueries(db);
      final ledger = LedgerService(db);
      var recId = '';
      await tester.runAsync(() async {
        await attDir.create(recursive: true);
        await File(
          p.join(attDir.path, 'orphan_extra.png'),
        ).writeAsBytes(_validPng);

        final cats = await queries.watchCategories(defaultBookId).first;
        final food = cats.firstWhere((c) => c.type == 0 && c.name == '餐饮');
        recId = await ledger.saveRecord(
          commandId: 'w-att-r1',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('28.50'),
            recordTime: DateTime(2026, 8, 12, 13, 20).millisecondsSinceEpoch,
            bookId: defaultBookId,
            categoryId: food.id,
            remark: '咖啡小票',
          ),
        );
      });

      final fileAccess = FileAccess(
        onPickBytes: (_) async => SelectedBytes('ticket.png', _validPng),
      );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            attachmentDirectoryOverrideProvider.overrideWithValue(
              () async => attDir,
            ),
            attachmentFileAccessProvider.overrideWithValue(fileAccess),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  BillAttachmentStrip(recordId: recId),
                  const Expanded(child: BillImagesPage()),
                ],
              ),
            ),
          ),
        ),
      );
      await settle(tester);

      expect(find.text('图片附件（0/9）'), findsOneWidget);
      expect(find.textContaining('无用缓存 1 个'), findsOneWidget);

      await tester.tap(find.byKey(const Key('att-strip-add-btn')));
      await settle(tester);

      expect(find.text('图片附件（1/9）'), findsOneWidget);
      expect(find.textContaining('2026年08月（1 张）'), findsOneWidget);

      await tester.tap(find.byKey(const Key('bill-images-cleanup-btn')));
      await settle(tester);
      expect(find.text('清理无用图片缓存'), findsOneWidget);
      await tester.tap(find.text('立即清理'));
      await settle(tester);

      expect(find.textContaining('无用缓存'), findsNothing);
      expect(find.byKey(const Key('bill-images-cleanup-btn')), findsNothing);
      final orphanExists = await tester.runAsync(
        () => File(p.join(attDir.path, 'orphan_extra.png')).exists(),
      );
      expect(orphanExists, isFalse);

      await unmountCleanly(tester);
    },
  );

  testWidgets(
    'DiyToolbarSettingsPage, BillLocationEditorDialog & RecordReceiptDialog work end-to-end',
    (tester) async {
      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(db.close);
      });

      final queries = CatalogQueries(db);
      final ledger = LedgerService(db);
      var recId = '';
      await tester.runAsync(() async {
        final bankId = await ledger.createAsset(
          commandId: 'w-rcp-bank',
          name: '招商信用卡',
          initial: Money.parse('1000.00'),
        );
        final cats = await queries.watchCategories(defaultBookId).first;
        final food = cats.firstWhere((c) => c.type == 0 && c.name == '餐饮');
        final extra = RecordExtra()
          ..location = BillLocationInfo(
            simpleName: '新天地',
            name: '上海市黄浦区太仓路 181 弄',
          );
        recId = await ledger.saveRecord(
          commandId: 'w-rcp-r1',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('88.80'),
            discount: Money.parse('11.20'),
            recordTime: DateTime(2026, 9, 20, 19, 30).millisecondsSinceEpoch,
            bookId: defaultBookId,
            categoryId: food.id,
            assetId: bankId,
            remark: '聚餐小票',
            extra: extra,
          ),
        );
      });

      String? savedPngName;
      String? sharedPngName;
      var boundaryCaptured = false;

      final fileAccess = FileAccess(
        onSaveBytes: (name, bytes, mime) async {
          savedPngName = name;
          expect(mime, 'image/png');
          expect(bytes, _validPng);
        },
        onShareBytes: (name, bytes, mime, subject) async {
          sharedPngName = name;
          expect(mime, 'image/png');
          expect(subject, contains('帐屿账单小票'));
        },
      );

      // 1. Test DiyToolbarSettingsPage (taller viewport to see all 3 sections clearly)
      tester.view.physicalSize = const Size(800, 1100);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final attService = BillAttachmentService(db);
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            receiptFileAccessProvider.overrideWithValue(fileAccess),
            receiptPngCapturerProvider.overrideWithValue((boundaryKey) async {
              final ro = boundaryKey.currentContext?.findRenderObject();
              expect(ro, isA<RenderRepaintBoundary>());
              boundaryCaptured = true;
              return _validPng;
            }),
          ],
          child: const MaterialApp(home: DiyToolbarSettingsPage()),
        ),
      );
      await settle(tester);

      // Old header, preview, default account, and up/down arrow buttons are absent.
      expect(find.text('工具栏项目与顺序'), findsNothing);
      expect(find.text('工具栏预览'), findsNothing);
      expect(find.text('默认账户'), findsNothing);
      expect(find.byKey(const Key('diy-toolbar-preview')), findsNothing);
      expect(find.byKey(const Key('diy-default-account-switch')), findsNothing);
      expect(find.byKey(const Key('diy-up-tags')), findsNothing);
      expect(find.byKey(const Key('diy-down-tags')), findsNothing);

      // Section headers, caption, and zero leading decorative icons.
      expect(find.text('工具栏项目（可拖拽排序）'), findsNothing);
      await tester.scrollUntilVisible(
        find.byKey(const Key('diy-toolbar-reorder-toggle-btn')),
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      expect(find.text('工具栏项目'), findsOneWidget);
      expect(find.byIcon(Icons.sell_outlined), findsNothing);
      expect(find.byIcon(Icons.photo_camera_back_outlined), findsNothing);
      expect(find.byIcon(Icons.donut_small_outlined), findsNothing);

      // Browse mode shows switches and hides drag handles; toggle button says '调整顺序'.
      final reorderToggleBtn = find.byKey(
        const Key('diy-toolbar-reorder-toggle-btn'),
      );
      expect(reorderToggleBtn, findsOneWidget);
      expect(
        find.descendant(of: reorderToggleBtn, matching: find.text('调整顺序')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('diy-drag-handle-images')), findsNothing);

      Switch switchFor(String key) =>
          tester.widget<Switch>(find.byKey(Key('diy-switch-$key')));

      await tester.scrollUntilVisible(
        find.byKey(const Key('diy-switch-tags')),
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      expect(switchFor('tags').value, isTrue);

      // Seed custom date/time picker styles & default account in ti_preference and ensure UI setEnabled & moveSortableItem preserve them.
      await tester.runAsync(() async {
        final current = await attService.getDiyToolbarConfig();
        await attService.saveDiyToolbarConfig(
          commandId: 'w-diy-seed-styles',
          config: current
              .copyWithStyles(
                datePickerStyle: RecordDatePickerStyle.wheel,
                timePickerStyle: RecordTimePickerStyle.dial,
              )
              .copyWithDefaultAccount(
                autoSelectDefaultAccount: true,
                defaultAccountId: 1,
              ),
        );
      });
      await settle(tester);

      // Enter in-place reorder mode (zero popups!) -> morphs switches into drag handles.
      await tester.tap(reorderToggleBtn);
      await settle(tester);
      expect(find.byType(Dialog), findsNothing);
      expect(
        find.descendant(of: reorderToggleBtn, matching: find.text('完成')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('diy-drag-handle-images')), findsOneWidget);
      expect(find.byKey(const Key('diy-switch-tags')), findsNothing);

      // Mobile long-press drag reorder on the 7-item sortable card (move images above tags).
      final rowImages = find.byKey(const ValueKey('diy-row-images'));
      final rowTags = find.byKey(const ValueKey('diy-row-tags'));
      final dragStart = tester.getCenter(rowImages);
      final dragOffset = tester.getCenter(rowTags) - dragStart;
      final dragGesture = await tester.startGesture(dragStart);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
      for (var i = 0; i < 12; i++) {
        await dragGesture.moveBy(dragOffset / 12.0);
        await tester.pump(const Duration(milliseconds: 16));
      }
      await dragGesture.up();
      await settle(tester);

      // Exit reorder mode -> back to switches.
      await tester.tap(reorderToggleBtn);
      await settle(tester);
      expect(
        find.descendant(of: reorderToggleBtn, matching: find.text('调整顺序')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('diy-drag-handle-images')), findsNothing);

      await tester.tap(find.byKey(const Key('diy-switch-tags')));
      await settle(tester);
      expect(switchFor('tags').value, isFalse);

      await tester.scrollUntilVisible(
        find.byKey(const Key('diy-switch-frequent_remarks')),
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      expect(find.text('记账辅助'), findsOneWidget);
      expect(find.text('记账辅助开关（固定位置无需排序）'), findsNothing);
      expect(find.byKey(const Key('diy-fixed-switches-card')), findsOneWidget);
      for (final fixedKey in const <String>[
        'templates',
        'frequent_remarks',
        'keypad_mul_div',
        'auto_select_first_cat',
        'auto_link_category_account',
      ]) {
        expect(find.byKey(Key('diy-drag-handle-$fixedKey')), findsNothing);
      }
      expect(switchFor('frequent_remarks').value, isFalse);

      await tester.tap(find.byKey(const Key('diy-switch-frequent_remarks')));
      await settle(tester);
      expect(switchFor('frequent_remarks').value, isTrue);

      await tester.scrollUntilVisible(
        find.byKey(const Key('diy-switch-keypad_mul_div')),
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      expect(switchFor('keypad_mul_div').value, isFalse);

      await tester.tap(find.byKey(const Key('diy-switch-keypad_mul_div')));
      await settle(tester);
      expect(switchFor('keypad_mul_div').value, isTrue);

      await tester.scrollUntilVisible(
        find.byKey(const Key('diy-switch-auto_select_first_cat')),
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      expect(find.text('默认选中首个分类'), findsOneWidget);
      expect(find.byIcon(Icons.category_outlined), findsNothing);
      expect(switchFor('auto_select_first_cat').value, isFalse);

      await tester.tap(
        find.byKey(const Key('diy-switch-auto_select_first_cat')),
      );
      await settle(tester);
      expect(switchFor('auto_select_first_cat').value, isTrue);

      // Budget hint is a merged TallyValueNavRow opening option sheet/dialog.
      final budgetHintRow = find.byKey(
        const Key('setting_show_record_budget_hint_switch'),
      );
      await tester.drag(find.byType(Scrollable).first, const Offset(0, 3000));
      await settle(tester);
      await tester.ensureVisible(budgetHintRow);
      await settle(tester);
      expect(budgetHintRow, findsOneWidget);
      expect(find.text('记账页预算提示'), findsOneWidget);
      await tester.tap(budgetHintRow);
      await settle(tester);
      await tester.tap(find.byKey(const Key('budget_hint_option_yearly')));
      await settle(tester);
      expect(
        find.descendant(of: budgetHintRow, matching: find.text('年预算')),
        findsOneWidget,
      );

      await tester.tap(budgetHintRow);
      await settle(tester);
      await tester.tap(find.byKey(const Key('budget_hint_option_off')));
      await settle(tester);
      expect(
        find.descendant(of: budgetHintRow, matching: find.text('已关闭')),
        findsOneWidget,
      );

      final appSettingsService = AppSettingsService(db);
      final appSettingsBeforeReset = await tester.runAsync(
        appSettingsService.getSettings,
      );
      expect(appSettingsBeforeReset!.showRecordBudgetHint, isFalse);
      expect(
        appSettingsBeforeReset.recordBudgetHintMode,
        RecordBudgetHintMode.yearly,
      );

      final persistedAfterEdits = await tester.runAsync(
        attService.getDiyToolbarConfig,
      );
      expect(
        persistedAfterEdits!.isEnabled(
          DiyToolbarAction.autoSelectFirstCategory,
        ),
        isTrue,
      );
      expect(
        persistedAfterEdits.sortableItems.first.action,
        DiyToolbarAction.images,
      );
      expect(
        persistedAfterEdits.fixedSwitchItems.map((e) => e.action).toList(),
        const <DiyToolbarAction>[
          DiyToolbarAction.templates,
          DiyToolbarAction.frequentRemarks,
          DiyToolbarAction.keypadMultiplyDivide,
          DiyToolbarAction.autoSelectFirstCategory,
          DiyToolbarAction.autoLinkCategoryAccount,
        ],
      );
      expect(persistedAfterEdits.datePickerStyle, RecordDatePickerStyle.wheel);
      expect(persistedAfterEdits.timePickerStyle, RecordTimePickerStyle.dial);
      expect(persistedAfterEdits.autoSelectDefaultAccount, isTrue);
      expect(persistedAfterEdits.defaultAccountId, 1);

      await tester.tap(find.byKey(const Key('diy-toolbar-reset-btn')));
      await settle(tester);
      await tester.scrollUntilVisible(
        find.byKey(const Key('diy-switch-tags')),
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      expect(switchFor('tags').value, isTrue);

      final persistedAfterReset = await tester.runAsync(
        attService.getDiyToolbarConfig,
      );
      expect(
        persistedAfterReset!.isEnabled(
          DiyToolbarAction.autoSelectFirstCategory,
        ),
        isFalse,
      );
      // docs/modules/batch-and-receipt.md R6: Resetting DIY toolbar items preserves BOTH date/time picker styles AND default account!
      expect(persistedAfterReset.datePickerStyle, RecordDatePickerStyle.wheel);
      expect(persistedAfterReset.timePickerStyle, RecordTimePickerStyle.dial);
      expect(persistedAfterReset.autoSelectDefaultAccount, isTrue);
      expect(persistedAfterReset.defaultAccountId, 1);

      // Resetting DIY toolbar also restores budget hint switch & mode to defaults.
      final appSettingsAfterReset = await tester.runAsync(
        appSettingsService.getSettings,
      );
      expect(appSettingsAfterReset!.showRecordBudgetHint, isTrue);
      expect(
        appSettingsAfterReset.recordBudgetHintMode,
        RecordBudgetHintMode.auto,
      );

      await unmountCleanly(tester);

      // 2. Test BillLocationEditorDialog via adaptive sheet/dialog (hides lat/lng inputs while preserving existing coordinates)
      BillLocationInfo? editedLocation;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                key: const Key('open-loc-editor'),
                onPressed: () async {
                  editedLocation = await showBillLocationEditorSheetOrDialog(
                    ctx,
                    initial: BillLocationInfo(
                      simpleName: '旧地点',
                      latitude: 31.24,
                      longitude: 121.49,
                    ),
                  );
                },
                child: const Text('编辑地点'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('open-loc-editor')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('loc-latitude')), findsNothing);
      expect(find.byKey(const Key('loc-longitude')), findsNothing);
      await tester.enterText(find.byKey(const Key('loc-simple-name')), '外滩');
      await tester.tap(find.byKey(const Key('loc-save-btn')));
      await tester.pumpAndSettle();
      expect(editedLocation?.simpleName, '外滩');
      expect(editedLocation?.latitude, 31.24);
      expect(editedLocation?.longitude, 121.49);

      // 3. Test RecordReceiptDialog
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            receiptFileAccessProvider.overrideWithValue(fileAccess),
            receiptPngCapturerProvider.overrideWithValue((boundaryKey) async {
              final ro = boundaryKey.currentContext?.findRenderObject();
              expect(ro, isA<RenderRepaintBoundary>());
              boundaryCaptured = true;
              return _validPng;
            }),
          ],
          child: MaterialApp(
            home: Scaffold(body: RecordReceiptDialog(recordId: recId)),
          ),
        ),
      );
      await settle(tester);

      expect(find.byKey(const Key('receipt-amount-text')), findsOneWidget);
      expect(find.text('-88.80'), findsOneWidget);
      expect(find.text('帐屿 · TallyIsle'), findsOneWidget);
      expect(find.textContaining('新天地'), findsOneWidget);
      expect(find.text('100.00 / -11.20'), findsOneWidget);

      await tester.tap(find.byKey(const Key('receipt-save-btn')));
      await settle(tester);
      expect(boundaryCaptured, isTrue);
      expect(savedPngName, startsWith('receipt_20260920_'));

      await tester.tap(find.byKey(const Key('receipt-share-btn')));
      await settle(tester);
      expect(sharedPngName, startsWith('receipt_20260920_'));

      await unmountCleanly(tester);
    },
  );

  testWidgets(
    'BatchEditPage blocks batch-delete pre-dialog on deduction-settled deposit principals and disables account switch on deposit deduction expense bills',
    (tester) async {
      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(db.close);
      });

      final catalog = CatalogService(db);
      final queries = CatalogQueries(db);
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);

      late int depId;
      late String payRecId;
      late String refundRecId;
      late String dedRecId;
      late String normalRecId;
      late String tagId;

      await tester.runAsync(() async {
        final bankId = await ledger.createAsset(
          commandId: 'be-dep-bank',
          name: '招商储蓄卡',
          initial: Money.parse('6000.00'),
        );
        tagId = await catalog.createTag(commandId: 'be-dep-tag', name: '退租标签');
        final cats = await queries.watchCategories(defaultBookId).first;
        final expCat = cats.firstWhere((c) => c.type == RecordType.expense);
        final tStart = DateTime(2026, 8, 10, 9, 0).millisecondsSinceEpoch;

        depId = await debtSvc.createDebt(
          commandId: 'be-dep-create',
          subType: AssetType.debtLend,
          name: '合租房押金',
          principal: Money.parse('2000.00'),
          bookId: defaultBookId,
          startDate: tStart,
          fundingAssetId: bankId,
          countedInNetWorth: false,
          isDeposit: true,
        );
        dedRecId = await debtSvc.settleDeposit(
          commandId: 'be-dep-settle',
          debtId: depId,
          refundPrincipal: Money.parse('1750.00'),
          operateDate: tStart + 86400000,
          bookId: defaultBookId,
          fundingAssetId: bankId,
          recordDiffAsExpense: true,
          expenseCategoryId: expCat.id,
          remark: '空调清洗扣损',
        );
        final principals =
            await (db.select(db.records)..where(
                  (t) =>
                      t.fromAssetId.equals(depId) | t.toAssetId.equals(depId),
                ))
                .get();
        payRecId = principals
            .singleWhere((r) => r.type == RecordType.lendOut)
            .recordId;
        refundRecId = principals
            .singleWhere((r) => r.type == RecordType.collect)
            .recordId;

        normalRecId = await ledger.saveRecord(
          commandId: 'be-dep-normal',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('45.00'),
            recordTime: tStart + 172800000,
            bookId: defaultBookId,
            categoryId: expCat.id,
            assetId: bankId,
            remark: '日常晚餐',
          ),
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: BatchEditPage()),
        ),
      );
      await settle(tester);

      // Deposit principal rows display `交押金` / `退押金`
      expect(find.text('交押金'), findsOneWidget);
      expect(find.text('退押金'), findsOneWidget);

      // 1. Selecting a principal record of a deduction-settled deposit and tapping
      // `批量删除` pre-checks `_planDeleteLockReason` BEFORE popping the confirm dialog!
      await tester.tap(find.byKey(Key('batch-item-$payRecId')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('batch-delete-btn')));
      await settle(tester);
      expect(find.text('确认批量删除'), findsNothing);
      expect(find.text('该押金已按扣损支出结清，请先重新开启后再删除本金流水'), findsOneWidget);
      clearSnacks(tester, BatchEditPage);
      await tester.pump();

      // Same pre-check block on `退押金` principal record
      await tester.tap(find.byKey(Key('batch-item-$payRecId')));
      await tester.tap(find.byKey(Key('batch-item-$refundRecId')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('batch-delete-btn')));
      await settle(tester);
      expect(find.text('确认批量删除'), findsNothing);
      expect(find.text('该押金已按扣损支出结清，请先重新开启后再删除本金流水'), findsOneWidget);
      clearSnacks(tester, BatchEditPage);
      await tester.pump();

      // 2. Selecting `ded_rid` (alongside a normal expense bill) opens `_BatchEditConfigSheet`
      // with `统一修改账户` disabled (`onChanged == null`), while tags/category remain editable!
      await tester.tap(find.byKey(Key('batch-item-$refundRecId')));
      await tester.tap(find.byKey(Key('batch-item-$dedRecId')));
      await tester.tap(find.byKey(Key('batch-item-$normalRecId')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('batch-open-edit-btn')));
      await settle(tester);

      final assetToggle = tester.widget<SwitchListTile>(
        find.byKey(const Key('batch-toggle-asset')),
      );
      expect(assetToggle.onChanged, isNull);
      expect(find.text('所选账单包含押金扣损记录，不可关联资金账户'), findsOneWidget);

      // Adding a tag to both bills succeeds cleanly
      final addTagsPicker = find.byKey(const Key('batch-add-tags-picker'));
      await tester.ensureVisible(addTagsPicker);
      await tester.tap(addTagsPicker);
      await settle(tester);
      await tester.tap(find.byKey(Key('batch-add-tag-$tagId')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('tally-multiselect-confirm-btn')));
      await settle(tester);
      final applyBtn = find.byKey(const Key('batch-apply-edit-btn'));
      await tester.ensureVisible(applyBtn);
      await tester.tap(applyBtn);
      await settle(tester);
      clearSnacks(tester, BatchEditPage);
      await tester.pump();

      // 3. Batch-deleting `ded_rid` itself IS allowed and strips `ded_rid`/`ded_m`,
      // after which principal records are no longer delete-locked!
      await tester.tap(find.byKey(Key('batch-item-$dedRecId')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('batch-delete-btn')));
      await settle(tester);
      expect(find.text('确认批量删除'), findsOneWidget);
      await tester.tap(find.text('确认删除'));
      await settle(tester);
      clearSnacks(tester, BatchEditPage);
      await tester.pump();

      final depAfter = await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((t) => t.id.equals(depId))).getSingle(),
      );
      final infoAfter = LoanInfo.parse(depAfter!.loanInfo);
      expect(infoAfter.deductionRecordId, isNull);
      expect(infoAfter.deductionMinor, isNull);

      await unmountCleanly(tester);
    },
  );
}
