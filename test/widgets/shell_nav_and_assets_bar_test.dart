import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/domain/rules/credit_cycle.dart';
import 'package:tallyisle/features/assets/asset_detail_page.dart';
import 'package:tallyisle/features/assets/assets_page.dart';
import 'package:tallyisle/features/assets/credit_providers.dart'
    show creditPendingBannerProvider, creditStatementsProvider;
import 'package:tallyisle/features/automation/automation_providers.dart'
    show autoBillDraftCountProvider;
import 'package:tallyisle/features/me/me_page.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
  }

  testWidgets(
    '5-slot bottom bar renders symmetric slots + center add-record, MePage shows 更多 & 报销管理 & app version without 开发版本',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester);

      // Debug banner must be hidden.
      final materialApp = tester.widget<MaterialApp>(find.byType(MaterialApp));
      expect(materialApp.debugShowCheckedModeBanner, isFalse);

      // HomePage must not render a floating action button; Key('add-record') lives in the center slot.
      expect(find.byType(FloatingActionButton), findsNothing);
      expect(find.byKey(const Key('shell-bottom-bar')), findsOneWidget);
      expect(find.byKey(const Key('add-record')), findsOneWidget);

      // Verify all 5 bottom-bar labels / slots and absence of legacy '我的'.
      expect(find.text('明细'), findsOneWidget);
      expect(find.text('统计'), findsOneWidget);
      expect(find.text('资产'), findsOneWidget);
      expect(find.text('更多'), findsOneWidget);
      expect(find.text('我的'), findsNothing);

      final bottomBar = find.byKey(const Key('shell-bottom-bar'));
      Finder barIcon(IconData icon) =>
          find.descendant(of: bottomBar, matching: find.byIcon(icon));

      // Check selected / unselected icons on initial branch 0 ('明细').
      expect(barIcon(Icons.receipt_long), findsOneWidget);
      expect(barIcon(Icons.pie_chart_outline), findsOneWidget);
      expect(barIcon(Icons.add_rounded), findsOneWidget);
      expect(barIcon(Icons.account_balance_wallet_outlined), findsOneWidget);
      expect(barIcon(Icons.grid_view_outlined), findsOneWidget);

      // Verify symmetric 5-slot geometry along the bottom bar.
      final slotHome = tester.getRect(find.byKey(const Key('nav-slot-home')));
      final slotStats = tester.getRect(find.byKey(const Key('nav-slot-stats')));
      final centerAdd = tester.getRect(find.byKey(const Key('add-record')));
      final slotAssets = tester.getRect(
        find.byKey(const Key('nav-slot-assets')),
      );
      final slotMore = tester.getRect(find.byKey(const Key('nav-slot-more')));

      expect((slotHome.width - slotStats.width).abs(), lessThan(0.01));
      expect((slotHome.width - slotAssets.width).abs(), lessThan(0.01));
      expect((slotHome.width - slotMore.width).abs(), lessThan(0.01));
      expect((slotHome.width - (390.0 / 5.0)).abs(), lessThan(0.01));
      expect((centerAdd.center.dx - 195.0).abs(), lessThan(0.01));
      expect((centerAdd.center.dy - slotHome.center.dy).abs(), lessThan(0.01));

      // Tap '统计' -> switches to branch 1 with selected pie_chart icon.
      await tester.tap(find.text('统计'));
      await settle(tester);
      expect(find.byKey(const Key('stats-hub-page')), findsOneWidget);
      expect(barIcon(Icons.pie_chart), findsOneWidget);
      expect(barIcon(Icons.receipt_long_outlined), findsOneWidget);

      // Tap '更多' -> switches to branch 3 (MePage).
      await tester.tap(find.text('更多'));
      await settle(tester);
      expect(barIcon(Icons.grid_view_rounded), findsOneWidget);
      expect(
        find.descendant(of: find.byType(AppBar), matching: find.text('更多')),
        findsOneWidget,
      );
      expect(find.text('我的'), findsNothing);

      // '报销管理' entry exists under '计划与提醒' and navigates to ReimbursePage via live /reimburse route.
      expect(find.byKey(const Key('me-reimburse')), findsOneWidget);
      expect(find.text('报销管理'), findsOneWidget);
      await tester.tap(find.byKey(const Key('me-reimburse')));
      await settle(tester);
      expect(find.byKey(const Key('reimburse-pending-total')), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await settle(tester);

      // Grouped borderless section cards render cleanly without top brand banner, bottom system section, or legacy footer tiles.
      expect(find.byKey(const Key('me-brand-card')), findsNothing);
      expect(find.text('帐屿 · TallyIsle'), findsNothing);
      expect(find.text('安全与系统设置'), findsNothing);
      expect(find.text('帮助与关于'), findsNothing);
      expect(find.text('基础管理'), findsOneWidget);
      expect(find.text('数据体检'), findsOneWidget);
      expect(find.text('当前版本 · $appDisplayVersion'), findsNothing);
      expect(find.text('版本 $appDisplayVersion'), findsNothing);
      expect(find.text('开源许可'), findsNothing);
      expect(find.text('开发版本'), findsNothing);
      expect(find.text('支持一羽记账备份迁入、微信/支付宝及第三方账单扩展'), findsNothing);

      // System actions live in MePage AppBar on < 1080px; tapping me-about opens AboutHelpPage with app version badge.
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byKey(const Key('me-appearance')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byKey(const Key('me-app-lock')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byKey(const Key('me-about')),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('me-settings')), findsNothing);
      expect(find.byTooltip('外观与主题'), findsOneWidget);
      expect(find.byTooltip('帮助与关于'), findsOneWidget);

      // Tapping me-appearance opens AppearanceSettingsSheet bottom sheet cleanly.
      await tester.tap(find.byKey(const Key('me-appearance')));
      await settle(tester);
      expect(
        find.byKey(const Key('appearance_settings_sheet')),
        findsOneWidget,
      );
      expect(find.text('外观与主题'), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await settle(tester);
      await tester.tap(find.byKey(const Key('me-about')));
      await settle(tester);
      expect(find.text('版本 $appDisplayVersion'), findsOneWidget);
      expect(find.text('开发版本'), findsNothing);
      await tester.tap(find.byType(BackButton));
      await settle(tester);

      // Tap center '+' button (Key('add-record')) to open RecordEditorPage.
      await tester.tap(find.byKey(const Key('add-record')));
      await settle(tester);
      expect(find.byKey(const Key('amount')), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'Bottom bar and compact rail suppress full-cell rectangular InkWell splash/highlight shadows and provide pill-only spring press feedback',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());

      // 1. Mobile 5-slot bottom bar (390x844)
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester);

      final bottomBarFinder = find.byKey(const Key('shell-bottom-bar'));
      expect(bottomBarFinder, findsOneWidget);

      final barMaterial = tester.widget<Material>(
        find
            .ancestor(of: bottomBarFinder, matching: find.byType(Material))
            .first,
      );
      expect(barMaterial.elevation, 0);
      expect(barMaterial.surfaceTintColor, Colors.transparent);
      expect(barMaterial.shadowColor, Colors.transparent);

      const bottomKeys = <Key>[
        Key('nav-slot-home'),
        Key('nav-slot-stats'),
        Key('add-record'),
        Key('nav-slot-assets'),
        Key('nav-slot-more'),
      ];
      for (final key in bottomKeys) {
        final inkWell = tester.widget<InkWell>(find.byKey(key));
        expect(
          inkWell.splashFactory,
          same(NoSplash.splashFactory),
          reason: '$key must disable rectangular Material splash',
        );
        expect(
          inkWell.overlayColor?.resolve(const <WidgetState>{
            WidgetState.pressed,
            WidgetState.hovered,
            WidgetState.focused,
          }),
          Colors.transparent,
          reason: '$key must not paint full-slot rectangular overlay shade',
        );
      }

      // Press-and-hold on '资产' triggers spring scale compression without exceptions, then releases cleanly.
      final assetsSlot = find.byKey(const Key('nav-slot-assets'));
      final gesture = await tester.startGesture(tester.getCenter(assetsSlot));
      await tester.pump(const Duration(milliseconds: 60));
      expect(tester.takeException(), isNull);
      final pressedScale = tester.widget<AnimatedScale>(
        find.descendant(of: assetsSlot, matching: find.byType(AnimatedScale)),
      );
      expect(pressedScale.scale, closeTo(0.92, 0.001));

      await gesture.up();
      await settle(tester);
      expect(tester.takeException(), isNull);
      final releasedScale = tester.widget<AnimatedScale>(
        find.descendant(of: assetsSlot, matching: find.byType(AnimatedScale)),
      );
      expect(releasedScale.scale, 1.0);
      expect(
        find.descendant(
          of: bottomBarFinder,
          matching: find.byIcon(Icons.account_balance_wallet),
        ),
        findsOneWidget,
      );

      // 2. Tablet / compact 76px rail (900x700)
      tester.view.physicalSize = const Size(900, 700);
      await settle(tester);
      expect(find.byKey(const Key('desktop-nav-rail')), findsOneWidget);
      for (final key in const <Key>[
        Key('nav-slot-home'),
        Key('nav-slot-stats'),
        Key('nav-slot-assets'),
        Key('nav-slot-more'),
      ]) {
        final railInkWell = tester.widget<InkWell>(find.byKey(key));
        expect(railInkWell.splashFactory, same(NoSplash.splashFactory));
        expect(
          railInkWell.overlayColor?.resolve(const <WidgetState>{
            WidgetState.pressed,
            WidgetState.hovered,
          }),
          Colors.transparent,
        );
      }

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'AssetsPage (Scheme A2) renders 3 quick-entry items on a single symmetric 3-column row without 报销管理 across 320dp, 360dp, and 412dp widths',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());

      for (final width in <double>[320, 360, 412]) {
        tester.view.physicalSize = Size(width, 640);
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: const TallyIsleApp(),
          ),
        );
        await settle(tester);
        expect(tester.takeException(), isNull);

        // Navigate to '资产' via the 5-slot bottom bar (also verifies bottom bar at 320/360/412dp!).
        await tester.tap(find.byKey(const Key('nav-slot-assets')));
        await settle(tester);
        expect(tester.takeException(), isNull);

        final debtsFinder = find.byKey(const Key('assets-quick-debts'));
        final instFinder = find.byKey(const Key('assets-quick-installments'));
        final depFinder = find.byKey(const Key('assets-quick-deposits'));

        expect(debtsFinder, findsOneWidget);
        expect(instFinder, findsOneWidget);
        expect(depFinder, findsOneWidget);
        // Scheme A2: 报销管理 is NOT in AssetsPage quick bar (stays only in 更多 MePage).
        expect(find.byKey(const Key('assets-quick-reimburse')), findsNothing);
        expect(find.text('报销管理'), findsNothing);

        final debtsRect = tester.getRect(debtsFinder);
        final instRect = tester.getRect(instFinder);
        final depRect = tester.getRect(depFinder);

        // Flattened quick bar: no inner Material boxes wrapping each quick item.
        expect(
          find.descendant(
            of: find.byKey(const Key('assets-quick-bar')),
            matching: find.byType(Material),
          ),
          findsOneWidget,
        );

        // Identical vertical dy center proves all 3 items stay on 1 single row!
        expect(
          (instRect.center.dy - debtsRect.center.dy).abs(),
          lessThan(0.01),
          reason: 'installments must share row dy at width=$width',
        );
        expect(
          (depRect.center.dy - debtsRect.center.dy).abs(),
          lessThan(0.01),
          reason: 'deposits must share row dy at width=$width',
        );

        // Equal widths and strictly left-to-right ordering prove 3-column Expanded symmetry!
        expect((instRect.width - debtsRect.width).abs(), lessThan(0.01));
        expect((depRect.width - debtsRect.width).abs(), lessThan(0.01));
        expect(debtsRect.center.dx, lessThan(instRect.center.dx));
        expect(instRect.center.dx, lessThan(depRect.center.dx));

        await tester.pumpWidget(const SizedBox());
        await settle(tester);
      }

      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'tapping AssetsPage 3 quick items and MePage me-reimburse pushes expected routes',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final router = GoRouter(
        initialLocation: '/assets',
        routes: [
          GoRoute(path: '/assets', builder: (_, _) => const AssetsPage()),
          GoRoute(path: '/me', builder: (_, _) => const MePage()),
          GoRoute(
            path: '/debts',
            builder: (_, _) =>
                const Scaffold(body: Center(child: Text('DEBTS_DEST'))),
          ),
          GoRoute(
            path: '/installments',
            builder: (_, _) =>
                const Scaffold(body: Center(child: Text('INSTALLMENTS_DEST'))),
          ),
          GoRoute(
            path: '/deposits',
            builder: (_, _) =>
                const Scaffold(body: Center(child: Text('DEPOSITS_DEST'))),
          ),
          GoRoute(
            path: '/reimburse',
            builder: (_, _) =>
                const Scaffold(body: Center(child: Text('REIMBURSE_DEST'))),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await settle(tester);

      await tester.tap(find.byKey(const Key('assets-quick-debts')));
      await settle(tester);
      expect(find.text('DEBTS_DEST'), findsOneWidget);

      router.go('/assets');
      await settle(tester);
      await tester.tap(find.byKey(const Key('assets-quick-installments')));
      await settle(tester);
      expect(find.text('INSTALLMENTS_DEST'), findsOneWidget);

      router.go('/assets');
      await settle(tester);
      await tester.tap(find.byKey(const Key('assets-quick-deposits')));
      await settle(tester);
      expect(find.text('DEPOSITS_DEST'), findsOneWidget);

      router.go('/me');
      await settle(tester);
      await tester.tap(find.byKey(const Key('me-reimburse')));
      await settle(tester);
      expect(find.text('REIMBURSE_DEST'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'MePage (Scheme A) keeps all 21 consolidated card menu labels strictly single-line with AppBar system icons and zero overflow across 320dp, 360dp, and 412dp widths in Light & Dark modes and 1.25x font scale',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      const cardMenuKeys = <Key>[
        Key('me-books'),
        Key('me-categories'),
        Key('me-tags'),
        Key('me-currencies'),
        Key('me-diy-toolbar'),
        Key('me-budget'),
        Key('me-reimburse'),
        Key('me-periodic'),
        Key('me-installments'),
        Key('me-debts'),
        Key('me-savings'),
        Key('me-reminders'),
        Key('me-backup'),
        Key('me-import-csv'),
        Key('me-data-health'),
        Key('me-notes'),
        Key('me-templates'),
        Key('me-bank-cards'),
        Key('me-batch-records'),
        Key('me-attachments'),
        Key('me-auto-bill'),
        Key('me-url-scheme'),
      ];
      const appBarActions = <(Key, String)>[
        (Key('me-appearance'), '外观与主题'),
        (Key('me-app-lock'), '应用安全锁'),
        (Key('me-about'), '帮助与关于'),
      ];

      for (final brightness in <Brightness>[
        Brightness.light,
        Brightness.dark,
      ]) {
        for (final width in <double>[320, 360, 412]) {
          tester.view.physicalSize = Size(width, 800);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(
            ProviderScope(
              overrides: [autoBillDraftCountProvider.overrideWithValue(3)],
              child: MaterialApp(
                theme: ThemeData(
                  colorScheme: ColorScheme.fromSeed(
                    seedColor: const Color(0xFF006972),
                    brightness: brightness,
                  ),
                  useMaterial3: true,
                ),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(textScaler: const TextScaler.linear(1.25)),
                  child: child!,
                ),
                home: const MePage(),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.byKey(const Key('me-brand-card')), findsNothing);
          expect(find.text('安全与系统设置'), findsNothing);
          expect(find.text('帮助与关于'), findsNothing);
          expect(find.text('3'), findsOneWidget);
          final moreTitle = tester.widget<Text>(
            find.descendant(of: find.byType(AppBar), matching: find.text('更多')),
          );
          expect(moreTitle.style?.fontSize, 20.0);
          expect(moreTitle.style?.fontWeight, FontWeight.w600);

          for (final (actionKey, tooltip) in appBarActions) {
            expect(
              find.descendant(
                of: find.byType(AppBar),
                matching: find.byKey(actionKey),
              ),
              findsOneWidget,
            );
            expect(find.byTooltip(tooltip), findsOneWidget);
          }

          for (final itemKey in cardMenuKeys) {
            final itemFinder = find.byKey(itemKey);
            expect(itemFinder, findsOneWidget);
            final textFinder = find.descendant(
              of: itemFinder,
              matching: find.byType(Text),
            );
            // Every row label (excluding optional numeric Badge text) must configure maxLines: 1 and lay out on 1 line.
            for (final el in textFinder.evaluate()) {
              final widget = el.widget as Text;
              if (widget.data == '3') continue;
              expect(widget.maxLines, 1);
              expect(widget.softWrap, isFalse);
              final renderObj = el.renderObject! as RenderParagraph;
              expect(
                renderObj.text.toPlainText().contains('\n'),
                isFalse,
                reason: 'Label $itemKey must not contain line breaks',
              );
              // Single-line height at 15sp * 1.25x is ~22-28px; wrapped 2-line text would exceed 38px.
              expect(
                renderObj.size.height,
                lessThan(34),
                reason:
                    'Label $itemKey wrapped vertically at width=$width, brightness=$brightness',
              );
            }
          }
        }
      }
    },
  );

  testWidgets(
    'AppSettings.showBadgeDots gates badge dots across mobile bottom bar, desktop rail/sidebar, MePage, and credit detail tab',
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final settingsService = AppSettingsService(db);
      final nowMs = DateTime(2026, 11, 10, 12).millisecondsSinceEpoch;
      late int creditId;
      await tester.runAsync(() async {
        creditId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '招行测试卡',
                type: AssetType.credit,
                balanceMinor: BigInt.from(-35000),
                initMoneyMinor: BigInt.from(2000000),
                creditInfo: const Value('{"bill_day":15,"repayment_day":5}'),
                createDate: nowMs,
                currency: const Value('CNY'),
              ),
            );
      });

      Finder moreBadge() => find.descendant(
        of: find.byKey(const Key('nav-slot-more')),
        matching: find.byType(Badge),
      );
      Finder pinnedAutoBillBadge() => find.descendant(
        of: find.byKey(const Key('nav-pinned-/automation/auto-bill')),
        matching: find.byType(Badge),
      );
      Finder autoBillBadge() => find.descendant(
        of: find.byKey(const Key('me-auto-bill')),
        matching: find.byType(Badge),
      );

      // 1. Mobile 5-slot bottom bar (390x844): showBadgeDots=true shows badge on nav-slot-more & me-auto-bill
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillDraftCountProvider.overrideWithValue(3),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester);

      expect(find.byKey(const Key('shell-bottom-bar')), findsOneWidget);
      expect(moreBadge(), findsOneWidget);
      expect(
        find.descendant(of: moreBadge(), matching: find.text('3')),
        findsOneWidget,
      );
      // Verify 5-slot geometry stays strictly symmetric even with badge shown.
      final slotHome = tester.getRect(find.byKey(const Key('nav-slot-home')));
      final slotMore = tester.getRect(find.byKey(const Key('nav-slot-more')));
      expect((slotHome.width - slotMore.width).abs(), lessThan(0.01));
      expect((slotMore.width - (390.0 / 5.0)).abs(), lessThan(0.01));

      // Navigate to '更多' (MePage) and verify me-auto-bill badge shows '3'
      await tester.tap(find.byKey(const Key('nav-slot-more')));
      await settle(tester);
      expect(autoBillBadge(), findsOneWidget);
      expect(
        find.descendant(of: autoBillBadge(), matching: find.text('3')),
        findsOneWidget,
      );

      // 2. Tablet compact rail (900x700 on Android): /automation/auto-bill is pinned by default,
      //    so draft badge routes to nav-pinned-/automation/auto-bill and clears nav-slot-more!
      tester.view.physicalSize = const Size(900, 700);
      await settle(tester);
      expect(find.byKey(const Key('desktop-nav-rail')), findsOneWidget);
      expect(moreBadge(), findsNothing);
      expect(pinnedAutoBillBadge(), findsOneWidget);
      expect(
        find.descendant(of: pinnedAutoBillBadge(), matching: find.text('3')),
        findsOneWidget,
      );

      // 3. Tablet expanded sidebar (1280x800 on Android): badge stays on nav-pinned-/automation/auto-bill
      tester.view.physicalSize = const Size(1280, 800);
      await settle(tester);
      expect(find.byKey(const Key('desktop-sidebar')), findsOneWidget);
      expect(moreBadge(), findsNothing);
      expect(pinnedAutoBillBadge(), findsOneWidget);

      // Verify expanded sidebar '记一笔' text inherits labelLarge style with onPrimary color
      final addRecordText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('add-record')),
          matching: find.text('记一笔'),
        ),
      );
      expect(addRecordText.style?.fontWeight, FontWeight.w600);
      expect(addRecordText.style?.color, isNotNull);

      // 4. Toggle showBadgeDots = false -> hides badges on expanded sidebar, compact rail, mobile bar, and MePage
      await tester.runAsync(
        () => settingsService.saveSettings(
          commandId: 'hide-badge-dots',
          settings: AppSettings.defaults.copyWith(showBadgeDots: false),
        ),
      );
      await settle(tester);

      expect(moreBadge(), findsNothing);
      expect(pinnedAutoBillBadge(), findsNothing);

      tester.view.physicalSize = const Size(900, 700);
      await settle(tester);
      expect(find.byKey(const Key('desktop-nav-rail')), findsOneWidget);
      expect(moreBadge(), findsNothing);
      expect(pinnedAutoBillBadge(), findsNothing);

      tester.view.physicalSize = const Size(390, 844);
      await settle(tester);
      expect(find.byKey(const Key('shell-bottom-bar')), findsOneWidget);
      expect(moreBadge(), findsNothing);
      expect(autoBillBadge(), findsNothing);

      // 5. Credit account detail page pending repayment red dot gated by showBadgeDots
      await tester.pumpWidget(const SizedBox());
      await settle(tester);

      final fakeBanner = CreditPendingBannerInfo(
        period: CreditStatementPeriod(
          year: 2026,
          periodIndex: 10,
          start: DateTime(2026, 9, 16),
          end: DateTime(2026, 10, 15, 23, 59, 59, 999),
          statementDate: DateTime(2026, 10, 15),
          dueDate: DateTime(2026, 11, 5),
        ),
        remainingAmount: BigInt.from(35000),
        overdueDays: 0,
        isOverdue: false,
      );

      final fakeStatement = CreditStatementItem(
        period: fakeBanner.period,
        statementAmount: BigInt.from(35000),
        installmentAmount: BigInt.zero,
        normalAmount: BigInt.from(35000),
        remainingAmount: BigInt.from(35000),
        repaidAmount: BigInt.zero,
        billCount: 1,
        isIssued: true,
      );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            creditPendingBannerProvider.overrideWith(
              (ref, card) async => fakeBanner,
            ),
            creditStatementsProvider.overrideWith(
              (ref, card) async => [fakeStatement],
            ),
          ],
          child: MaterialApp(home: AssetDetailPage(assetId: creditId)),
        ),
      );
      await settle(tester);

      // Currently showBadgeDots == false: pending banner shows, but period red dot is hidden
      expect(
        find.byKey(const ValueKey('asset-credit-pending-banner')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('credit-period-pending-dot-2026-10')),
        findsNothing,
      );

      // Re-enable showBadgeDots == true -> period red dot appears immediately
      await tester.runAsync(
        () => settingsService.saveSettings(
          commandId: 'show-badge-dots',
          settings: AppSettings.defaults.copyWith(showBadgeDots: true),
        ),
      );
      await settle(tester);
      expect(
        find.byKey(const Key('credit-period-pending-dot-2026-10')),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    },
  );

  testWidgets(
    'Top-bar rightmost action icon aligns at 16px from right edge (374.0px at 390x844) across all 4 tabs and MePage places 数据体检 in 数据与备份 without 安全与系统设置 card',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);

      void expectRightmostIconAligned(Key actionKey, String tabName) {
        final iconFinder = find.descendant(
          of: find.byKey(actionKey),
          matching: find.byType(Icon),
        );
        expect(iconFinder, findsOneWidget, reason: '$tabName action icon');
        final rect = tester.getRect(iconFinder);
        expect(
          rect.right,
          closeTo(390.0 - 16.0, 0.5),
          reason:
              '$tabName rightmost AppBar action icon right edge (${rect.right}) must align at 374.0px',
        );
      }

      // 1. 明细 (HomePage)
      expectRightmostIconAligned(const Key('home-search-button'), '明细');

      // 2. 统计 (StatsPage)
      await tester.tap(find.byKey(const Key('nav-slot-stats')));
      await settle(tester);
      expectRightmostIconAligned(const Key('stats-trend-action'), '统计');

      // 3. 资产 (AssetsPage)
      await tester.tap(find.byKey(const Key('nav-slot-assets')));
      await settle(tester);
      expectRightmostIconAligned(const Key('add-asset'), '资产');
      expect(find.byTooltip('资产显示设置'), findsOneWidget);

      // 4. 更多 (MePage)
      await tester.tap(find.byKey(const Key('nav-slot-more')));
      await settle(tester);
      expectRightmostIconAligned(const Key('me-about'), '更多');

      // Verify < 1080px MePage omits 安全与系统设置 bottom card and puts 数据体检 inside 数据与备份 card.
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

      final backupCard = tester.widget<Material>(
        find
            .ancestor(
              of: find.byKey(const Key('me-backup')),
              matching: find.byWidgetPredicate(
                (w) =>
                    w is Material &&
                    w.borderRadius == BorderRadius.circular(16),
              ),
            )
            .first,
      );
      final importCard = tester.widget<Material>(
        find
            .ancestor(
              of: find.byKey(const Key('me-import-csv')),
              matching: find.byWidgetPredicate(
                (w) =>
                    w is Material &&
                    w.borderRadius == BorderRadius.circular(16),
              ),
            )
            .first,
      );
      final dataHealthCard = tester.widget<Material>(
        find
            .ancestor(
              of: find.byKey(const Key('me-data-health')),
              matching: find.byWidgetPredicate(
                (w) =>
                    w is Material &&
                    w.borderRadius == BorderRadius.circular(16),
              ),
            )
            .first,
      );
      expect(identical(dataHealthCard, backupCard), isTrue);
      expect(identical(importCard, backupCard), isTrue);

      final dataHeaderTop = tester.getTopLeft(find.text('数据与备份')).dy;
      final backupTop = tester
          .getTopLeft(find.byKey(const Key('me-backup')))
          .dy;
      final importTop = tester
          .getTopLeft(find.byKey(const Key('me-import-csv')))
          .dy;
      final dataHealthTop = tester
          .getTopLeft(find.byKey(const Key('me-data-health')))
          .dy;
      final toolsHeaderTop = tester.getTopLeft(find.text('常用工具')).dy;
      expect(backupTop, greaterThan(dataHeaderTop));
      expect(importTop, greaterThan(backupTop));
      expect(dataHealthTop, greaterThan(importTop));
      expect(toolsHeaderTop, greaterThan(dataHealthTop));

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    },
  );
}
