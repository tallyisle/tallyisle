import 'dart:async' show unawaited;
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/data/automation/auto_bill_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/features/backup/backup_providers.dart';
import 'package:tallyisle/features/books/books_page.dart';
import 'package:tallyisle/features/categories/categories_page.dart';
import 'package:tallyisle/features/common/desktop_modal_page.dart';
import 'package:tallyisle/features/receipt/diy_toolbar_settings_page.dart';
import 'package:tallyisle/features/reminder/reminder_providers.dart';
import 'package:tallyisle/features/settings/about_help_page.dart';
import 'package:tallyisle/features/settings/appearance_settings_sheet.dart';
import 'package:tallyisle/features/stats/stats_page.dart';
import 'package:tallyisle/platform/notifications.dart';

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  for (var i = 0; i < 12; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  testWidgets(
    'MePage renders 236px directory + in-place content stage at 1280x800, degrades to 2-column card grid at 900x700, and falls back to single column below 720px',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final reminderScheduler = InMemoryReminderScheduler();
      final tempRoot = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('desk_p4_me_'),
      ))!;

      await tester.runAsync(() async {
        final autoSvc = AutoBillService(db);
        await autoSvc.ingestPaymentText(
          commandId: 'seed-draft-1',
          rawText: '微信支付收款 28.50 元 瑞幸咖啡',
          packageName: 'com.tencent.mm',
          capturedAtMs: DateTime(2026, 5, 10, 9, 30).millisecondsSinceEpoch,
        );
      });

      var closed = false;
      Future<void> cleanUp() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(reminderScheduler.dispose);
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      }

      addTearDown(cleanUp);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => Directory(p.join(tempRoot.path, 'local')),
            ),
            backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
              () async => Directory(p.join(tempRoot.path, 'att')),
            ),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);

      // Open "更多" branch in expanded 1280x800 desktop shell
      await tester.tap(find.byKey(const Key('nav-slot-more')));
      await _settle(tester);
      expect(tester.takeException(), isNull);

      final dirFinder = find.byKey(const Key('me-desktop-directory'));
      final paneFinder = find.byKey(const Key('me-desktop-content-pane'));
      expect(dirFinder, findsOneWidget);
      expect(paneFinder, findsOneWidget);
      expect(find.byKey(const Key('me-desktop-card-grid')), findsNothing);
      expect(tester.getSize(dirFinder).width, 236);

      // 5 consolidated sections exist (no 6th '安全与系统设置' section); pinned items are filtered out of MePage
      expect(find.byKey(const Key('me-widgets')), findsNothing);
      expect(find.byKey(const Key('me-budget')), findsNothing);
      expect(find.byKey(const Key('me-reimburse')), findsNothing);
      expect(find.byKey(const Key('me-periodic')), findsNothing);
      expect(find.byKey(const Key('me-installments')), findsNothing);
      expect(find.byKey(const Key('me-debts')), findsNothing);
      expect(find.text('安全与系统设置'), findsNothing);
      for (final sectionTitle in const <String>[
        '基础管理',
        '计划与提醒',
        '数据与备份',
        '常用工具',
        '智能与外部联动',
      ]) {
        expect(
          find.descendant(of: dirFinder, matching: find.text(sectionTitle)),
          findsOneWidget,
        );
      }

      // 3 system icons live in the '管理与设置' directory header bar + customize button at bottom
      for (final actionKey in const <Key>[
        Key('me-appearance'),
        Key('me-app-lock'),
        Key('me-about'),
        Key('me-diy-toolbar'),
        Key('me-customize-sidebar-pins'),
      ]) {
        expect(
          find.descendant(of: dirFinder, matching: find.byKey(actionKey)),
          findsOneWidget,
        );
      }

      // Draft count badge renders on me-auto-bill tile
      expect(
        find.descendant(
          of: find.byKey(const Key('me-auto-bill')),
          matching: find.text('1'),
        ),
        findsOneWidget,
      );

      // Default selection is /books -> BooksPage rendered in-place in right stage
      expect(
        find.descendant(of: paneFinder, matching: find.byType(BooksPage)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: paneFinder, matching: find.byType(BackButton)),
        findsNothing,
      );

      // Pinning /books removes me-books from directory and falls back to /categories (first visible non-pinned entry)
      await tester.tap(find.byKey(const Key('me-customize-sidebar-pins')));
      await _settle(tester);
      expect(find.byKey(const Key('close_sidebar_pins_button')), findsNothing);
      final pinsSheet = find.byKey(const Key('customize_sidebar_pins_sheet'));
      final pinsCloseBtn = find.descendant(
        of: pinsSheet,
        matching: find.byType(CloseButton),
      );
      final resetPinsBtn = find.byKey(const Key('reset_sidebar_pins_button'));
      expect(
        tester.getRect(pinsCloseBtn).left - tester.getRect(resetPinsBtn).right,
        greaterThanOrEqualTo(8.0),
      );
      await tester.tap(find.byKey(const Key('pin-toggle-/books')));
      await _settle(tester);
      await tester.tap(pinsCloseBtn);
      await _settle(tester);
      expect(find.byKey(const Key('me-books')), findsNothing);
      expect(
        find.descendant(of: paneFinder, matching: find.byType(CategoriesPage)),
        findsOneWidget,
      );
      // Restore defaults before continuing
      await tester.tap(find.byKey(const Key('me-customize-sidebar-pins')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('reset_sidebar_pins_button')));
      await _settle(tester);
      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('customize_sidebar_pins_sheet')),
          matching: find.byType(CloseButton),
        ),
      );
      await _settle(tester);
      expect(find.byKey(const Key('me-books')), findsOneWidget);

      // Click 分类管理 -> switches right pane in-place to CategoriesPage without pushing/back button
      await tester.tap(find.byKey(const Key('me-categories')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.descendant(of: paneFinder, matching: find.byType(BooksPage)),
        findsNothing,
      );
      expect(
        find.descendant(of: paneFinder, matching: find.byType(CategoriesPage)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: paneFinder, matching: find.byType(BackButton)),
        findsNothing,
      );

      // Switch across consolidated hubs (储蓄与定存 -> 便签与心愿 -> 外部联动与组件) without double TabBar or Hero issues
      await tester.ensureVisible(find.byKey(const Key('me-savings')));
      await tester.tap(find.byKey(const Key('me-savings')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.descendant(
          of: paneFinder,
          matching: find.byKey(const Key('savings_deposit_hub_page')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: paneFinder, matching: find.byType(TabBar)),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('savings_hub_tab_deposits')));
      await _settle(tester);
      expect(
        find.descendant(
          of: paneFinder,
          matching: find.byKey(const Key('fixed_deposit_page')),
        ),
        findsOneWidget,
      );

      await tester.ensureVisible(find.byKey(const Key('me-notes')));
      await tester.tap(find.byKey(const Key('me-notes')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.descendant(
          of: paneFinder,
          matching: find.byKey(const Key('notes_wishes_hub_page')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: paneFinder, matching: find.byType(TabBar)),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('notes_hub_tab_wishes')));
      await _settle(tester);
      expect(
        find.descendant(
          of: paneFinder,
          matching: find.byKey(const Key('wishes_page')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: paneFinder, matching: find.byType(TabBar)),
        findsOneWidget,
      );

      // Click 记账偏好 in directory -> DiyToolbarSettingsPage in-place
      await tester.ensureVisible(find.byKey(const Key('me-diy-toolbar')));
      await tester.tap(find.byKey(const Key('me-diy-toolbar')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.descendant(
          of: paneFinder,
          matching: find.byType(DiyToolbarSettingsPage),
        ),
        findsOneWidget,
      );

      // Click header clothes icon 外观与主题 -> opens adaptive AppearanceSettingsSheet dialog
      await tester.tap(find.byKey(const Key('me-appearance')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byType(AppearanceSettingsSheet), findsOneWidget);
      Navigator.of(tester.element(find.byType(AppearanceSettingsSheet))).pop();
      await _settle(tester);

      // Click header icon 帮助与关于 -> AboutHelpPage in-place without back button
      await tester.tap(find.byKey(const Key('me-about')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.descendant(of: paneFinder, matching: find.byType(AboutHelpPage)),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: paneFinder,
          matching: find.text('版本 $appDisplayVersion'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: paneFinder, matching: find.byType(BackButton)),
        findsNothing,
      );

      // Legacy `?section=` deep-links map cleanly to canonical sidebar items & target tabs!
      final meRouter = GoRouter.of(tester.element(dirFinder));
      for (final (rawSection, expectedSidebarKey, expectedInnerKey)
          in const <(String, Key, Key)>[
            (
              '/export/csv',
              Key('me-import-csv'),
              Key('confirm_csv_export_button'),
            ),
            (
              '/import/batches',
              Key('me-import-csv'),
              Key('visible_batches_tab'),
            ),
            ('/remarks', Key('me-templates'), Key('remarks_search_input')),
            (
              '/automation/ocr',
              Key('me-auto-bill'),
              Key('ocr_provider_status_card'),
            ),
            ('/deposits', Key('me-savings'), Key('fixed_deposit_page')),
            ('/wishes', Key('me-notes'), Key('wishes_page')),
            ('/automation/mcp', Key('me-url-scheme'), Key('mcp_settings_page')),
          ]) {
        meRouter.go('/me?section=${Uri.encodeComponent(rawSection)}');
        await _settle(tester);
        expect(tester.takeException(), isNull);
        expect(
          find.descendant(
            of: paneFinder,
            matching: find.byKey(expectedInnerKey),
          ),
          findsOneWidget,
          reason: 'Legacy section=$rawSection must render $expectedInnerKey',
        );
        await tester.ensureVisible(find.byKey(expectedSidebarKey));
        await tester.pump();
        final tileCtx = tester.element(find.byKey(expectedSidebarKey));
        final tileMaterial = tester.widget<Material>(
          find
              .ancestor(
                of: find.byKey(expectedSidebarKey),
                matching: find.byType(Material),
              )
              .first,
        );
        expect(
          tileMaterial.color,
          Theme.of(tileCtx).colorScheme.secondaryContainer,
          reason:
              'Legacy section=$rawSection must visually highlight $expectedSidebarKey',
        );
        final tileSem = tester.widget<Semantics>(
          find
              .ancestor(
                of: find.byKey(expectedSidebarKey),
                matching: find.byType(Semantics),
              )
              .first,
        );
        expect(
          tileSem.properties.selected,
          isTrue,
          reason:
              'Legacy section=$rawSection must mark $expectedSidebarKey selected',
        );
      }

      // Narrow to 900x700 -> automatically degrades to 2-column card grid
      // without the bottom '安全与系统设置' section (moved to AppBar actions).
      tester.view.physicalSize = const Size(900, 700);
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('me-desktop-directory')), findsNothing);
      expect(find.byKey(const Key('me-desktop-content-pane')), findsNothing);
      expect(find.byKey(const Key('me-desktop-card-grid')), findsOneWidget);
      expect(find.text('安全与系统设置'), findsNothing);
      for (final actionKey in const <Key>[
        Key('me-appearance'),
        Key('me-app-lock'),
        Key('me-about'),
      ]) {
        expect(
          find.descendant(
            of: find.byType(AppBar),
            matching: find.byKey(actionKey),
          ),
          findsOneWidget,
        );
      }

      // Left column (me-books) and right column (me-backup, me-data-health, me-notes) are laid out side-by-side
      final booksLeft = tester.getTopLeft(find.byKey(const Key('me-books'))).dx;
      final backupLeft = tester
          .getTopLeft(find.byKey(const Key('me-backup')))
          .dx;
      final dataHealthLeft = tester
          .getTopLeft(find.byKey(const Key('me-data-health')))
          .dx;
      final notesLeft = tester.getTopLeft(find.byKey(const Key('me-notes'))).dx;
      expect(backupLeft, greaterThan(booksLeft + 200));
      expect(dataHealthLeft, closeTo(backupLeft, 1.0));
      expect(notesLeft, greaterThan(booksLeft + 200));

      // Tapping AppBar me-about in 900x700 pushes AboutHelpPage normally
      await tester.tap(find.byKey(const Key('me-about')));
      await _settle(tester);
      expect(find.byType(AboutHelpPage), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);
      expect(find.byKey(const Key('me-desktop-card-grid')), findsOneWidget);

      // Narrow below 720px (520x600) -> falls back to single-column scroll layout
      tester.view.physicalSize = const Size(520, 600);
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('me-desktop-directory')), findsNothing);
      expect(find.byKey(const Key('me-desktop-card-grid')), findsNothing);
      expect(find.text('安全与系统设置'), findsNothing);
      expect(find.byKey(const Key('me-books')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byKey(const Key('me-about')),
        ),
        findsOneWidget,
      );

      await cleanUp();
    },
  );

  testWidgets(
    'Desktop small create/edit forms open as centered 560px modal dialogs, block accidental barrier taps, support Esc & CloseButton, and save + return results cleanly',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final reminderScheduler = InMemoryReminderScheduler();
      final tempRoot = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('desk_p4_forms_'),
      ))!;

      var closed = false;
      Future<void> cleanUp() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(reminderScheduler.dispose);
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      }

      addTearDown(cleanUp);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => Directory(p.join(tempRoot.path, 'local')),
            ),
            backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
              () async => Directory(p.join(tempRoot.path, 'att')),
            ),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);

      GoRouter router() =>
          GoRouter.of(tester.element(find.byKey(const Key('desktop-sidebar'))));

      void expectCentered560Dialog() {
        final dialogFinder = find.byType(Dialog);
        final surfaceFinder = find.byKey(
          const Key('desktop-modal-dialog-surface'),
        );
        expect(dialogFinder, findsOneWidget);
        expect(surfaceFinder, findsOneWidget);
        final size = tester.getSize(surfaceFinder);
        final center = tester.getCenter(surfaceFinder);
        expect(size.width, 560);
        expect(size.height, lessThanOrEqualTo(700));
        expect(center.dx, closeTo(640, 1.0));
        expect(center.dy, closeTo(400, 1.0));
        final closeFinder = find.descendant(
          of: dialogFinder,
          matching: find.byType(CloseButton),
        );
        expect(closeFinder, findsOneWidget);
        expect(
          find.descendant(of: dialogFinder, matching: find.byType(BackButton)),
          findsNothing,
        );
        final closeCenter = tester.getCenter(closeFinder);
        expect(closeCenter.dx, greaterThan(center.dx + 180));
      }

      // 1. /assets/new -> 560px centered Dialog, barrier tap does NOT dismiss, saves to DB
      unawaited(router().push('/assets/new'));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expectCentered560Dialog();

      await tester.enterText(find.byKey(const Key('asset-name')), '招行工资卡');
      await tester.enterText(find.byKey(const Key('asset-balance')), '5000.50');
      // Accidental click outside dialog barrier must NOT lose form state
      await tester.tapAt(const Offset(20, 20));
      await _settle(tester);
      expect(find.byType(Dialog), findsOneWidget);

      await tester.tap(find.byKey(const Key('asset-save')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byType(Dialog), findsNothing);

      final createdAssets = await tester.runAsync(
        () => db.select(db.assets).get(),
      );
      final salaryCard = createdAssets!
          .where((a) => a.name == '招行工资卡')
          .singleOrNull;
      expect(salaryCard, isNotNull);
      expect(salaryCard!.balanceMinor, BigInt.from(500050));

      // 2. /debts/new -> 560px centered Dialog, saves and forwards Navigator.pop(true) result
      final debtResultFuture = router().push<Object?>('/debts/new');
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expectCentered560Dialog();

      await tester.enterText(find.byKey(const Key('debt_name_input')), '张三周转');
      await tester.enterText(
        find.byKey(const Key('debt_principal_input')),
        '1200.00',
      );
      final debtStartDateTile = find.byKey(const Key('debt_start_date_tile'));
      await tester.scrollUntilVisible(
        debtStartDateTile,
        200,
        scrollable: find
            .descendant(
              of: find.byKey(const Key('debt_editor_page')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await _settle(tester);
      await tester.tap(debtStartDateTile);
      await _settle(tester);
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('save_debt_button')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byType(Dialog), findsNothing);
      expect(await debtResultFuture, isTrue);

      final allAssetsAfterDebt = await tester.runAsync(
        () => db.select(db.assets).get(),
      );
      final createdDebt = allAssetsAfterDebt!
          .where((a) => a.type == AssetType.debt && a.name == '张三周转')
          .singleOrNull;
      expect(createdDebt, isNotNull);

      // 3. /wishes/new -> 560px centered Dialog, saves to DB
      unawaited(router().push('/wishes/new'));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expectCentered560Dialog();

      await tester.enterText(
        find.byKey(const Key('wish_content_input')),
        '人体工学椅',
      );
      await tester.enterText(
        find.byKey(const Key('wish_amount_input')),
        '1999.00',
      );
      await tester.tap(find.byKey(const Key('save_wish_button')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byType(Dialog), findsNothing);

      final wishes = await tester.runAsync(() => db.select(db.wishes).get());
      expect(
        wishes!.any(
          (w) => w.content == '人体工学椅' && w.valueMinor == BigInt.from(199900),
        ),
        isTrue,
      );

      // 4. /notes/new -> 560px centered Dialog, saves to DB
      unawaited(router().push('/notes/new'));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expectCentered560Dialog();

      await tester.enterText(find.byKey(const Key('note_title_input')), '月度复盘');
      await tester.enterText(
        find.byKey(const Key('note_content_input')),
        '核对信用卡账单与定存到期',
      );
      await tester.tap(find.byKey(const Key('save_note_button')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byType(Dialog), findsNothing);

      final notes = await tester.runAsync(() => db.select(db.notes).get());
      expect(notes!.any((n) => n.title == '月度复盘'), isTrue);

      // 5. Verify remaining 6 form routes also render as 560px centered Dialogs and dismiss cleanly via Esc / CloseButton
      for (final (idx, routePath) in const <(int, String)>[
        (0, '/periodic/new'),
        (1, '/installments/new'),
        (2, '/savings/new'),
        (3, '/deposits/new'),
        (4, '/templates/new'),
        (5, '/bank-cards/new'),
        (6, '/automation/ocr-settings'),
      ]) {
        unawaited(router().push(routePath));
        await _settle(tester);
        expect(tester.takeException(), isNull);
        expectCentered560Dialog();

        if (idx.isEven) {
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        } else {
          await tester.tap(
            find.descendant(
              of: find.byType(Dialog),
              matching: find.byType(CloseButton),
            ),
          );
        }
        await _settle(tester);
        expect(tester.takeException(), isNull);
        expect(find.byType(Dialog), findsNothing);
      }

      // 6. Opening an editor FAB from inside a pinned left-sidebar workspace
      // (e.g., DebtPage add_debt_button) also opens the 560px centered Dialog!
      await tester.tap(find.byKey(const Key('nav-pinned-/debts')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('add_debt_button')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expectCentered560Dialog();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(find.byType(Dialog), findsNothing);

      await cleanUp();
    },
  );

  testWidgets(
    'Mobile 360x640 preserves single-column MePage with me-widgets and full-screen MaterialPage forms without Dialog',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final reminderScheduler = InMemoryReminderScheduler();
      final tempRoot = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('desk_p4_mob_'),
      ))!;

      var closed = false;
      Future<void> cleanUp() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(reminderScheduler.dispose);
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      }

      addTearDown(cleanUp);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => Directory(p.join(tempRoot.path, 'local')),
            ),
            backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
              () async => Directory(p.join(tempRoot.path, 'att')),
            ),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('nav-slot-more')));
      await _settle(tester);
      expect(tester.takeException(), isNull);

      expect(find.byKey(const Key('me-desktop-directory')), findsNothing);
      expect(find.byKey(const Key('me-desktop-content-pane')), findsNothing);
      expect(find.byKey(const Key('me-desktop-card-grid')), findsNothing);
      // Phone mode keeps all 5 sections unfiltered (including pinned defaults like me-budget)
      expect(find.byKey(const Key('me-budget')), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const Key('me-url-scheme')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const Key('me-url-scheme')));
      await _settle(tester);
      expect(
        find.byKey(const Key('external_integration_hub_page')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('ext_hub_tab_widgets')), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);

      final router = GoRouter.of(
        tester.element(find.byKey(const Key('shell-bottom-bar'))),
      );
      unawaited(router.push('/assets/new'));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byType(Dialog), findsNothing);
      expect(find.byType(CloseButton), findsNothing);
      expect(find.byKey(const Key('asset-name')), findsOneWidget);

      await cleanUp();
    },
  );

  testWidgets(
    'Tablet landscape (1180x820 Android) centered modal CategoryDrilldownPage and RecordEditor sub-dialogs render right-aligned CloseButton without top-left BackButton',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(1180, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final reminderScheduler = InMemoryReminderScheduler();
      final tempRoot = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('desk_p4_tab_'),
      ))!;

      var closed = false;
      Future<void> cleanUp() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(reminderScheduler.dispose);
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      }

      addTearDown(cleanUp);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => Directory(p.join(tempRoot.path, 'local')),
            ),
            backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
              () async => Directory(p.join(tempRoot.path, 'att')),
            ),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);

      // 1. Push CategoryDrilldownPage via imperative centered modal on Android Tablet
      final hostCtx = tester.element(find.byKey(const Key('desktop-sidebar')));
      unawaited(
        pushDesktopModalOrMaterialRoute<void>(
          hostCtx,
          maxWidth: 860,
          maxHeight: 720,
          barrierDismissible: true,
          child: const CategoryRouteDrilldownPage(categoryId: -1),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);

      final drilldownDialog = find.byType(Dialog);
      expect(drilldownDialog, findsOneWidget);
      expect(
        find.descendant(of: drilldownDialog, matching: find.byType(BackButton)),
        findsNothing,
      );
      final drilldownClose = find.descendant(
        of: drilldownDialog,
        matching: find.byType(CloseButton),
      );
      expect(drilldownClose, findsOneWidget);
      expect(
        tester.getCenter(drilldownClose).dx,
        greaterThan(tester.getCenter(drilldownDialog).dx),
      );
      await tester.tap(drilldownClose);
      await _settle(tester);
      expect(find.byType(Dialog), findsNothing);

      // 2. Open RecordEditorPage centered modal -> open Discount & Location sub-dialogs -> verify right-aligned CloseButton
      await tester.tap(find.byKey(const Key('add-record')));
      await _settle(tester);
      expect(find.byType(Dialog), findsOneWidget);

      final discountPill = find.byKey(const Key('editor-discount-pill'));
      await tester.ensureVisible(discountPill);
      await _settle(tester);
      await tester.tap(discountPill);
      await _settle(tester);
      final discountClose = find.descendant(
        of: find.byType(Dialog).last,
        matching: find.byType(CloseButton),
      );
      expect(discountClose, findsOneWidget);
      expect(
        tester.getCenter(discountClose).dx,
        greaterThan(tester.getCenter(find.byType(Dialog).last).dx),
      );
      await tester.tap(discountClose);
      await _settle(tester);

      final locPill = find.byKey(const Key('record-location-tile'));
      await tester.ensureVisible(locPill);
      await _settle(tester);
      await tester.tap(locPill);
      await _settle(tester);
      final locClose = find.descendant(
        of: find.byType(Dialog).last,
        matching: find.byType(CloseButton),
      );
      expect(locClose, findsOneWidget);
      expect(
        tester.getCenter(locClose).dx,
        greaterThan(tester.getCenter(find.byType(Dialog).last).dx),
      );
      await tester.tap(locClose);
      await _settle(tester);

      await cleanUp();
    },
  );
}
