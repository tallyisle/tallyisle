import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/catalog_queries.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/installment/installment_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/domain/rules/installment_rules.dart';
import 'package:tallyisle/features/common/common.dart' show TallyThemeShirtIcon;
import 'package:tallyisle/features/common/desktop_modal_page.dart';
import 'package:tallyisle/features/installment/installment_detail_page.dart';
import 'package:tallyisle/features/installment/installment_page.dart';
import 'package:tallyisle/features/me/me_page.dart';
import 'package:tallyisle/features/records/record_detail_page.dart';
import 'package:tallyisle/features/records/record_editor_page.dart';
import 'package:tallyisle/features/stats/annual_report_page.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<void> settle(WidgetTester tester, {int rounds = 10}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> disposeTreeAndDb(WidgetTester tester, AppDatabase db) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(db.close);
  }

  group('Wave 1A Widget & UI Regressions', () {
    testWidgets(
      'P1-NEW-01: negative unlinked record is not editable, hides edit/refund in RecordDetailPage, and is guarded in RecordEditorPage',
      (tester) async {
        final db = AppDatabase(NativeDatabase.memory());
        final ledger = LedgerService(db);
        const negId = 'ui-neg-unlinked-1';

        late LedgerRecord negRow;
        await tester.runAsync(() async {
          final cats = await CatalogQueries(db).getCategories(defaultBookId);
          final expCatId = cats.firstWhere((c) => c.type == 0).id;
          final cashId = await ledger.createAsset(
            commandId: 'mk-neg-ui-cash',
            name: '钱包',
            initial: Money.parse('500.00'),
          );
          await db
              .into(db.records)
              .insert(
                RecordsCompanion.insert(
                  recordId: negId,
                  type: RecordType.expense,
                  moneyMinor: BigInt.from(-2500),
                  recordTime: DateTime(2026, 6, 1, 12).millisecondsSinceEpoch,
                  recordCatId: Value(expCatId),
                  assetId: Value(cashId),
                  accountBookId: defaultBookId,
                  remark: const Value('导入负额单'),
                  createDate: const Value(1000),
                ),
              );
          negRow = await (db.select(
            db.records,
          )..where((t) => t.recordId.equals(negId))).getSingle();
        });

        expect(isRecordEditable(negRow), isFalse);

        // RecordDetailPage hides both 编辑 and 退款 actions.
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: const MaterialApp(home: RecordDetailPage(recordId: negId)),
          ),
        );
        await settle(tester);

        expect(find.text('导入负额单'), findsOneWidget);
        expect(find.text('退款'), findsNothing);
        expect(find.text('编辑'), findsNothing);

        // RecordEditorPage refuses to open negative unlinked record for editing.
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: const MaterialApp(home: RecordEditorPage(recordId: negId)),
          ),
        );
        await settle(tester);

        expect(find.textContaining('导入的负额冲减账单不支持编辑'), findsOneWidget);
        await disposeTreeAndDb(tester, db);
      },
    );

    testWidgets(
      'Appearance Quick Icon: MePage renders TallyThemeShirtIcon (zero checkroom_outlined) in narrow mobile mode',
      (tester) async {
        final db = AppDatabase(NativeDatabase.memory());
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: MaterialApp(
              theme: ThemeData(platform: TargetPlatform.android),
              home: const MePage(),
            ),
          ),
        );
        await settle(tester);

        final mobileAppearanceBtn = find.byKey(const Key('me-appearance'));
        expect(mobileAppearanceBtn, findsOneWidget);
        expect(find.byKey(const Key('me-settings')), findsNothing);
        expect(
          find.descendant(
            of: mobileAppearanceBtn,
            matching: find.byType(TallyThemeShirtIcon),
          ),
          findsOneWidget,
        );
        expect(find.byIcon(Icons.checkroom_outlined), findsNothing);
        expect(
          find.descendant(
            of: mobileAppearanceBtn,
            matching: find.byIcon(Icons.settings_outlined),
          ),
          findsNothing,
        );
        expect(find.byKey(const Key('me-diy-toolbar')), findsOneWidget);
        await disposeTreeAndDb(tester, db);
      },
    );

    testWidgets(
      'Appearance Quick Icon: MePage renders TallyThemeShirtIcon (zero checkroom_outlined) and opens AppearanceSettingsSheet in expanded desktop mode',
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
      (tester) async {
        final db = AppDatabase(NativeDatabase.memory());
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: MaterialApp(
              theme: ThemeData(platform: TargetPlatform.linux),
              home: const MePage(),
            ),
          ),
        );
        await settle(tester);

        final desktopAppearanceBtn = find.byKey(const Key('me-appearance'));
        expect(desktopAppearanceBtn, findsOneWidget);
        expect(find.byKey(const Key('me-settings')), findsNothing);
        expect(
          find.descendant(
            of: desktopAppearanceBtn,
            matching: find.byType(TallyThemeShirtIcon),
          ),
          findsOneWidget,
        );
        expect(find.byIcon(Icons.checkroom_outlined), findsNothing);
        expect(
          find.descendant(
            of: desktopAppearanceBtn,
            matching: find.byIcon(Icons.settings_outlined),
          ),
          findsNothing,
        );

        await tester.tap(desktopAppearanceBtn);
        await settle(tester);
        expect(
          find.byKey(const Key('appearance_settings_sheet')),
          findsOneWidget,
        );
        Navigator.of(
          tester.element(find.byKey(const Key('appearance_settings_sheet'))),
        ).pop();
        await settle(tester);
        await disposeTreeAndDb(tester, db);
      },
    );

    testWidgets(
      '8455fd2d P2: MePage clears stale ?section= before redirecting pinned route to /workspace and offstage rebuilds on /assets never hijack navigation',
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
      (tester) async {
        final db = AppDatabase(NativeDatabase.memory());
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final settingsOverride = ValueNotifier<AppSettings>(
          AppSettings.defaults.copyWith(sidebarPinnedRoutes: const ['/budget']),
        );
        addTearDown(settingsOverride.dispose);

        final router = GoRouter(
          initialLocation: '/me?section=%2Fbudget',
          routes: [
            StatefulShellRoute.indexedStack(
              builder: (context, state, shell) => Scaffold(body: shell),
              branches: [
                StatefulShellBranch(
                  routes: [
                    GoRoute(
                      path: '/',
                      builder: (_, _) => const Text('HOME_BRANCH'),
                    ),
                  ],
                ),
                StatefulShellBranch(
                  routes: [
                    GoRoute(
                      path: '/assets',
                      builder: (_, _) => const Text('ASSETS_BRANCH'),
                    ),
                  ],
                ),
                StatefulShellBranch(
                  routes: [
                    GoRoute(path: '/me', builder: (_, _) => const MePage()),
                  ],
                ),
                StatefulShellBranch(
                  routes: [
                    GoRoute(
                      path: '/workspace',
                      builder: (_, state) => Text(
                        'WORKSPACE:${state.uri.queryParameters['target'] ?? ''}',
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ],
        );
        addTearDown(router.dispose);

        await tester.pumpWidget(
          ValueListenableBuilder<AppSettings>(
            valueListenable: settingsOverride,
            builder: (context, currentSettings, _) {
              return ProviderScope(
                retry: (_, _) => null,
                overrides: [
                  databaseProvider.overrideWith((ref) async => db),
                  appSettingsProvider.overrideWith(
                    (ref) => Stream<AppSettings>.value(currentSettings),
                  ),
                ],
                child: MaterialApp.router(
                  theme: ThemeData(platform: TargetPlatform.linux),
                  routerConfig: router,
                ),
              );
            },
          ),
        );
        await settle(tester);

        // Initial `/me?section=/budget` redirected cleanly to `/workspace?target=/budget`.
        expect(
          router.routerDelegate.currentConfiguration.uri.path,
          '/workspace',
        );
        expect(find.text('WORKSPACE:/budget'), findsOneWidget);

        // Switch to `/assets` and trigger a rebuild of offstage `MePage`.
        router.go('/assets');
        await settle(tester);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/assets');

        settingsOverride.value = AppSettings.defaults.copyWith(
          sidebarPinnedRoutes: const ['/budget', '/stats'],
          showBadgeDots: false,
        );
        await settle(tester);

        // Must stay on `/assets` — offstage MePage never hijacks navigation!
        expect(router.routerDelegate.currentConfiguration.uri.path, '/assets');
        expect(find.text('ASSETS_BRANCH'), findsOneWidget);

        // Switching back to `/me` stays on `/me` because stale `?section=` was cleared.
        router.go('/me');
        await settle(tester);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/me');
        await disposeTreeAndDb(tester, db);
      },
    );

    testWidgets(
      '8455fd2d P3: tablet landscape centered modal RecordEditorPage shows CloseButton and closes on physical Escape unless composing',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        final db = AppDatabase(NativeDatabase.memory());

        // Tablet landscape (`>= 720px`, `shortestSide = 700 > 600`, `!isDesktop` on Android).
        tester.view.physicalSize = const Size(900, 700);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: MaterialApp(
              theme: ThemeData(platform: TargetPlatform.android),
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      key: const Key('open-tablet-modal-editor'),
                      onPressed: () {
                        pushDesktopModalOrMaterialRoute<void>(
                          ctx,
                          maxWidth: 620,
                          maxHeight: 680,
                          child: const RecordEditorPage(),
                        );
                      },
                      child: const Text('打开记一笔'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await settle(tester);

        await tester.tap(find.byKey(const Key('open-tablet-modal-editor')));
        await settle(tester);

        // Shows CloseButton (`×`), NOT BackButton.
        expect(
          find.byKey(const Key('desktop-editor-close-btn')),
          findsOneWidget,
        );
        expect(find.byType(CloseButton), findsOneWidget);

        // Physical Escape closes centered modal on tablet landscape.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle(tester);
        expect(find.byType(RecordEditorPage), findsNothing);
        expect(
          find.byKey(const Key('open-tablet-modal-editor')),
          findsOneWidget,
        );
        await disposeTreeAndDb(tester, db);
      },
    );

    testWidgets(
      '8455fd2d P3: negative tail installment renders -¥0.49 (never ¥-0.49) and annual savings rate normalizes (-0.0005, 0] to 0.0%',
      (tester) async {
        expect(formatAnnualSavingsRate(-0.0004), '0.0%');
        expect(formatAnnualSavingsRate(-0.00001), '0.0%');
        expect(formatAnnualSavingsRate(-0.0), '0.0%');
        expect(formatAnnualSavingsRate(0.0), '0.0%');
        expect(formatAnnualSavingsRate(-0.001), '-0.1%');
        expect(formatAnnualSavingsRate(0.256), '25.6%');

        final db = AppDatabase(NativeDatabase.memory());
        final ledger = LedgerService(db);
        final instSvc = InstallmentService(db);

        late int instId;
        await tester.runAsync(() async {
          final cats = await CatalogQueries(db).getCategories(defaultBookId);
          final expCatId = cats.firstWhere((c) => c.type == 0).id;
          final cardId = await ledger.createAsset(
            commandId: 'mk-inst-card',
            name: '分期信用卡',
            type: AssetType.credit,
            initial: Money.zero(),
            limit: Money.parse('10000.00'),
          );
          // 3 periods, principal ¥1.51, halfUp0 (¥1.00 / period):
          // Period 1 = ¥1.00, Period 2 = ¥1.00, Period 3 = -¥0.49!
          instId = await instSvc.createInstallment(
            commandId: 'mk-neg-tail-inst',
            draft: InstallmentDraft(
              name: '负尾期测试分期',
              bookId: defaultBookId,
              assetId: cardId,
              catId: expCatId,
              principal: Money.parse('1.51'),
              charge: Money.zero(),
              periods: 3,
              chargeWay: InstallmentChargeWay.perPeriod,
              calWay: InstallmentCalWay.halfUp0,
              remainderIn: InstallmentRemainderIn.lastPeriod,
              startDateMs: DateTime(2027, 1, 10, 10).millisecondsSinceEpoch,
            ),
          );
          // Post periods 1 and 2 (`¥1.00` each = `¥2.00`), leaving remaining tail `-¥0.49`!
          await instSvc.postPeriod(
            commandId: 'post-neg-tail-1',
            installmentId: instId,
            period: 1,
          );
          await instSvc.postPeriod(
            commandId: 'post-neg-tail-2',
            installmentId: instId,
            period: 2,
          );
        });

        // 1) InstallmentPage card shows `待还 -¥0.49`, never `¥-0.49`.
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: const MaterialApp(
              home: InstallmentPage(autoCatchUpOnOpen: false),
            ),
          ),
        );
        await settle(tester);

        expect(find.textContaining('-¥0.49'), findsWidgets);
        expect(find.textContaining('¥-0.49'), findsNothing);

        // 2) InstallmentDetailPage header & period 3 tile show `-¥0.49`, never `¥-0.49`.
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: MaterialApp(
              home: InstallmentDetailPage(installmentId: instId),
            ),
          ),
        );
        await settle(tester);

        expect(find.textContaining('-¥0.49'), findsWidgets);
        expect(find.textContaining('¥-0.49'), findsNothing);
        await disposeTreeAndDb(tester, db);
      },
    );
  });
}
