import 'dart:async' show unawaited;

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:tallyisle/app/adaptive.dart' show desktopModeOverrideProvider;
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/settings/app_lock_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart' show CreditInfo;
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/savings_plan.dart' show SavingsPlanType;
import 'package:tallyisle/features/assets/asset_detail_page.dart';
import 'package:tallyisle/features/assets/assets_page.dart';
import 'package:tallyisle/features/automation/automation_providers.dart';
import 'package:tallyisle/features/automation/external_integration_hub_page.dart';
import 'package:tallyisle/features/calendar/calendar_page.dart';
import 'package:tallyisle/features/common/common.dart';
import 'package:tallyisle/features/common/desktop_modal_page.dart';
import 'package:tallyisle/features/home/home_page.dart';
import 'package:tallyisle/features/notes/note_providers.dart';
import 'package:tallyisle/features/notes/note_trash_page.dart';
import 'package:tallyisle/features/notes/notes_wishes_hub_page.dart';
import 'package:tallyisle/features/records/desktop_record_editor_dialog.dart';
import 'package:tallyisle/features/reminder/reminder_providers.dart';
import 'package:tallyisle/features/savings/savings_detail_page.dart';
import 'package:tallyisle/features/security/app_lock_providers.dart';
import 'package:tallyisle/features/stats/asset_trend_page.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';
import 'package:tallyisle/platform/biometrics.dart';
import 'package:tallyisle/platform/files.dart' show Capability, CapabilityState;
import 'package:tallyisle/platform/notifications.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 14; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  GoRouter activeRouter(WidgetTester tester) {
    final homeFinder = find.byType(HomePage, skipOffstage: false);
    return GoRouter.of(tester.element(homeFinder.first));
  }

  testWidgets(
    'A-03 UI privacy anti-deduction loop: single active counted account in hiddenAmountAssetIds masks HomePage banner, AssetsPage header, AssetDetailPage, and AssetTrendOverviewCard while keeping unhidden account balances visible',
    (tester) async {
      final nowMs = DateTime(2026, 8, 10, 10, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final ledger = LedgerService(db);

      late int hiddenBankId;
      late int visibleCashId;
      await tester.runAsync(() async {
        hiddenBankId = await ledger.createAsset(
          commandId: 'mk-hidden-bank',
          name: '私房储蓄卡',
          initial: Money.parse('8888.88'),
        );
        visibleCashId = await ledger.createAsset(
          commandId: 'mk-visible-cash',
          name: '日常零钱',
          initial: Money.parse('123.45'),
        );
        final prefs = AssetListDisplayPrefs.defaults.copyWith(
          hiddenAmountAssetIds: <int>{hiddenBankId},
        );
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              Preference(
                key: prefKeyAssetListDisplayPrefs,
                value: prefs.encode(),
              ),
            );
      });

      // 1. HomePage banner masks net worth/total asset to *** so 8888.88 cannot be deduced by subtracting 123.45!
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: HomePage()),
        ),
      );
      await settle(tester);
      expect(find.textContaining('9012.33'), findsNothing);
      expect(find.textContaining('8888.88'), findsNothing);
      expect(find.textContaining('***'), findsWidgets);

      // 2. AssetsPage masks header & hiddenBankId while keeping visibleCashId ('123.45') visible!
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('assets-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: AssetsPage()),
        ),
      );
      await settle(tester);
      expect(find.textContaining('9012.33'), findsNothing);
      expect(find.textContaining('8888.88'), findsNothing);
      expect(find.textContaining('123.45'), findsOneWidget);

      // 3. AssetDetailPage for hiddenBankId masks balance to ***!
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('detail-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(home: AssetDetailPage(assetId: hiddenBankId)),
        ),
      );
      await settle(tester);
      expect(find.textContaining('8888.88'), findsNothing);
      expect(find.text('***'), findsWidgets);

      // 4. AssetTrendOverviewCard masks net worth, total liabilities & ring ratio when single account is hidden!
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('trend-card-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(
            home: Scaffold(body: AssetTrendOverviewCard()),
          ),
        ),
      );
      await settle(tester);
      expect(find.textContaining('9012.33'), findsNothing);
      expect(find.text('总负债 ***'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      expect(visibleCashId, greaterThan(0));
    },
  );

  testWidgets(
    'A-04 AppLockGate intercepts system back button (handlePopRoute), defers ReminderScheduler.onLaunchRoute until unlock, and DesktopGlobalShortcuts evaluates timeout synchronously',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var clockMs = DateTime(2026, 8, 10, 12, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => clockMs);
      final lockSvc = AppLockService(
        db,
        authenticator: InMemoryBiometricAuthenticator(),
      );
      final scheduler = InMemoryReminderScheduler();
      addTearDown(scheduler.dispose);

      await tester.runAsync(() async {
        await lockSvc.enableAppLock(
          commandId: 'enable-lock',
          pin: '1234',
          timeoutSeconds: 30,
        );
      });

      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          databaseProvider.overrideWith((ref) async => db),
          appLockClockProvider.overrideWithValue(() => clockMs),
          biometricAuthenticatorProvider.overrideWithValue(
            InMemoryBiometricAuthenticator(),
          ),
          reminderSchedulerProvider.overrideWithValue(scheduler),
          autoBillBridgeProvider.overrideWithValue(InMemoryAutoBillBridge()),
          appWidgetBridgeProvider.overrideWithValue(InMemoryAppWidgetBridge()),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester);

      // App starts locked on cold start.
      expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);

      // Fire ReminderScheduler.onLaunchRoute while locked -> must defer!
      scheduler.simulateNotificationTap(route: '/calendar');
      await settle(tester);
      final router = activeRouter(tester);
      expect(
        router.routerDelegate.currentConfiguration.last.matchedLocation,
        isNot('/calendar'),
      );

      // Unlock with PIN 1-2-3-4 -> deferred '/calendar' route executes!
      for (final digit in const <String>['1', '2', '3', '4']) {
        await tester.tap(find.byKey(Key('app_lock_key_$digit')));
        await tester.pump(const Duration(milliseconds: 20));
      }
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsNothing);
      expect(
        router.routerDelegate.currentConfiguration.last.matchedLocation,
        '/calendar',
      );

      // Push '/about' on top of '/calendar', then lock manually and trigger system back (handlePopRoute):
      unawaited(router.push('/about'));
      await settle(tester);
      expect(
        router.routerDelegate.currentConfiguration.last.matchedLocation,
        '/about',
      );

      container.read(appLockSessionProvider.notifier).lockNow();
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);

      final poppedByShield = await WidgetsBinding.instance.handlePopRoute();
      await settle(tester);
      expect(poppedByShield, isTrue);
      // Underlying '/about' route MUST remain intact behind the lock shield!
      expect(
        router.routerDelegate.currentConfiguration.last.matchedLocation,
        '/about',
      );

      // Unlock again, then simulate background timeout expiring WITHOUT onAppResumed yet,
      // and press Ctrl+N -> DesktopGlobalShortcuts must evaluateEffectiveLocked() synchronously and lock!
      for (final digit in const <String>['1', '2', '3', '4']) {
        await tester.tap(find.byKey(Key('app_lock_key_$digit')));
        await tester.pump(const Duration(milliseconds: 20));
      }
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsNothing);

      container.read(appLockSessionProvider.notifier).onAppBackgrounded();
      clockMs += 31000; // > 30s timeout!
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await settle(tester);

      expect(container.read(appLockSessionProvider).isLocked, isTrue);
      expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);
      expect(
        router.routerDelegate.currentConfiguration.last.matchedLocation,
        isNot('/record/new'),
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'A-05 Tablet split-screen resize across 720px preserves in-flight form state on /assets/new (Page.canUpdate == true)',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final db = AppDatabase(NativeDatabase.memory());
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          databaseProvider.overrideWith((ref) async => db),
          reminderSchedulerProvider.overrideWithValue(
            InMemoryReminderScheduler(),
          ),
          autoBillBridgeProvider.overrideWithValue(InMemoryAutoBillBridge()),
          appWidgetBridgeProvider.overrideWithValue(InMemoryAppWidgetBridge()),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester);

      final router = activeRouter(tester);
      unawaited(router.push('/assets/new'));
      await settle(tester);

      final nameField = find.byType(TextField).first;
      await tester.enterText(nameField, '跨分屏不丢输入测试户');
      await tester.pump();
      expect(find.text('跨分屏不丢输入测试户'), findsOneWidget);

      // Resize across 720px (< 720px full-screen) and back (>= 720px centered modal)!
      tester.view.physicalSize = const Size(500, 700);
      await settle(tester);
      expect(find.text('跨分屏不丢输入测试户'), findsOneWidget);

      tester.view.physicalSize = const Size(900, 700);
      await settle(tester);
      expect(find.text('跨分屏不丢输入测试户'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'A-07, A-08 & A-09 Hub keep-alive, noteSearchQueryProvider.autoDispose, /automation/widgets desktop tab, NoteTrashPage leading icon, zero-folded default selection, and negative sign formatting',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      expect(formatCurrencyMinor(BigInt.zero, '¥'), '¥0.00');
      expect(formatCurrencyMinor(BigInt.from(1234), '¥'), '¥12.34');
      expect(formatCurrencyMinor(BigInt.from(-1234), '¥'), '-¥12.34');
      expect(formatCurrencyMinor(BigInt.from(-50), r'$'), r'-$0.50');

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = DateTime.now();
      final nowMs = DateTime(
        today.year,
        today.month,
        10,
        10,
        0,
      ).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final ledger = LedgerService(db);

      late int zeroFirstId;
      late int fundedSecondId;
      await tester.runAsync(() async {
        zeroFirstId = await ledger.createAsset(
          commandId: 'mk-zero-first',
          name: '闲置零额卡',
          initial: Money.minor(BigInt.zero),
        );
        fundedSecondId = await ledger.createAsset(
          commandId: 'mk-funded-second',
          name: '主力工资卡',
          initial: Money.parse('500.00'),
        );
        await ledger.reorderAssets(
          commandId: 'order-zero-first',
          orderedAssetIds: <int>[zeroFirstId, fundedSecondId],
        );
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              Preference(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs.defaults
                    .copyWith(collapseZeroBalanceAssets: true)
                    .encode(),
              ),
            );

        final cats = await db.select(db.recordCategories).get();
        final expCat = cats.firstWhere(
          (c) => c.type == RecordDirection.expense,
        );
        // Standalone negative refund (-30.00) on 2026-08-15 -> daily net expense = -30.00!
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: 'cal-neg-exp',
                recordTime: nowMs,
                createDate: Value(nowMs),
                type: RecordType.expense,
                subType: const Value(-1),
                moneyMinor: BigInt.from(-3000),
                recordCatId: Value(expCat.id),
                assetId: Value(fundedSecondId),
                accountBookId: defaultBookId,
              ),
            );
      });

      // 1. CalendarPage negative daily net expense renders '+30.00', NEVER '--30.00'!
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('cal-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: CalendarPage()),
        ),
      );
      await settle(tester);
      expect(find.textContaining('--'), findsNothing);
      expect(find.textContaining('+-'), findsNothing);
      expect(find.text('+30.00'), findsWidgets);

      // 2. Wide desktop AssetsPage (>= 1080px) with collapseZeroBalanceAssets=true
      //    selects fundedSecondId ('主力工资卡') in right pane instead of zeroFirstId!
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('wide-assets-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: AssetsPage()),
        ),
      );
      await settle(tester);
      expect(find.text('主力工资卡'), findsWidgets);
      expect(find.text('已折叠 1 个零额账户'), findsOneWidget);
      expect(find.text('闲置零额卡'), findsNothing);

      // 3. ExternalIntegrationHubPage(initialTab: 2) on desktop (2 tabs) clamps cleanly to tab 0 ('快捷链接')!
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('ext-hub-scope'),
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            appWidgetBridgeProvider.overrideWithValue(
              InMemoryAppWidgetBridge(
                capability: const Capability(
                  CapabilityState.unsupported,
                  '桌面端不支持移动端小组件',
                ),
              ),
            ),
          ],
          child: const MaterialApp(
            home: ExternalIntegrationHubPage(initialTab: 2),
          ),
        ),
      );
      await settle(tester);
      final tabBar = tester.widget<TabBar>(find.byType(TabBar));
      expect(tabBar.controller!.index, 0);

      // 4. NoteTrashPage shows CloseButton ONLY when inside centered modal PopupRoute, not on regular MaterialPageRoute!
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('trash-nonmodal-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: NoteTrashPage()),
        ),
      );
      await settle(tester);
      expect(find.byType(CloseButton), findsNothing);

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('trash-modal-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () => pushDesktopModalOrMaterialRoute<void>(
                    ctx,
                    child: const NoteTrashPage(),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await settle(tester);
      expect(find.byType(CloseButton), findsOneWidget);
      expect(
        tester.getCenter(find.byType(CloseButton)).dx,
        greaterThan(
          tester
              .getCenter(find.byKey(const Key('desktop-modal-dialog-surface')))
              .dx,
        ),
      );

      // 5. noteSearchQueryProvider auto-disposes when NotesWishesHubPage unmounts!
      final hubContainer = ProviderContainer(
        retry: (_, _) => null,
        overrides: [databaseProvider.overrideWith((ref) async => db)],
      );
      addTearDown(hubContainer.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: hubContainer,
          child: const MaterialApp(home: NotesWishesHubPage()),
        ),
      );
      await settle(tester);
      hubContainer.read(noteSearchQueryProvider.notifier).setQuery('测试残留词');
      await tester.pump();
      expect(hubContainer.read(noteSearchQueryProvider), '测试残留词');

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: hubContainer,
          child: const MaterialApp(home: SizedBox.shrink()),
        ),
      );
      await tester.pump();
      expect(hubContainer.read(noteSearchQueryProvider), '');

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'A-03 Shared credit-limit pool peer masking on AssetsPage, masked free-savings check-in anti-oracle, and AssetTrendPage distribution masking',
    (tester) async {
      final nowMs = DateTime(2026, 8, 12, 10, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final ledger = LedgerService(db);

      late int rootCardId;
      late int peerHiddenCardId;
      await tester.runAsync(() async {
        rootCardId = await ledger.createAsset(
          commandId: 'mk-root-card',
          name: '主信用卡',
          type: AssetType.credit,
          initial: Money.parse('-1000.00'),
          limit: Money.parse('50000.00'),
          creditInfo: (CreditInfo()..billDay = 10).encode(),
        );
        peerHiddenCardId = await ledger.createAsset(
          commandId: 'mk-peer-card',
          name: '附属隐藏卡',
          type: AssetType.credit,
          initial: Money.parse('-12345.00'),
          limit: Money.parse('50000.00'),
          creditInfo:
              (CreditInfo()
                    ..billDay = 10
                    ..sharedLimitAssetId = rootCardId)
                  .encode(),
        );
        await db
            .into(db.moneySavePlans)
            .insert(
              MoneySavePlansCompanion.insert(
                id: const Value(91),
                name: '私密自由存',
                planType: SavingsPlanType.free,
                cycleType: 0,
                startDate: nowMs,
                endDate: nowMs + 86400000 * 30,
                planMoneyMinor: BigInt.from(2000000),
                savedMoneyMinor: BigInt.from(765500),
                toAssetId: Value(peerHiddenCardId),
                startMoneyMinor: BigInt.zero,
                incrementalMinor: BigInt.zero,
                createDate: nowMs,
                nextSaveDate: 0,
              ),
            );
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              Preference(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs.defaults
                    .copyWith(hiddenAmountAssetIds: <int>{peerHiddenCardId})
                    .encode(),
              ),
            );
      });

      // 1. AssetsPage: rootCardId MUST NOT expose '36655.00' (50000 - 1000 - 12345) in its shared limit subtitle!
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('shared-credit-assets-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: AssetsPage()),
        ),
      );
      await settle(tester);
      expect(find.textContaining('36655.00'), findsNothing);
      expect(find.textContaining('12345.00'), findsNothing);
      expect(find.textContaining('共享剩余 ***'), findsWidgets);

      // 2. SavingsDetailPage free check-in dialog: when masked, neither '7655.00' nor cumulative back-calc chip leaks!
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('masked-free-savings-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: SavingsDetailPage(planId: 91)),
        ),
      );
      await settle(tester);
      expect(find.textContaining('7655.00'), findsNothing);
      await tester.tap(find.byKey(const Key('free_plan_checkin_button')));
      await settle(tester);
      expect(find.byKey(const Key('free_checkin_dialog')), findsOneWidget);
      expect(find.textContaining('7655.00'), findsNothing);
      expect(find.byKey(const Key('free_mode_cumulative')), findsNothing);
      expect(find.byKey(const Key('free_amount_input')), findsOneWidget);

      // 3. AssetTrendPage distribution card hides category breakdown & liability presence when masked!
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('masked-trend-dist-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: AssetTrendPage()),
        ),
      );
      await settle(tester);
      expect(find.text('金额已隐藏'), findsOneWidget);
      expect(find.textContaining('暂无相关'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'A-04 & A-05 <720px -> >=720px AdaptiveModalPopupRoute overlay opacity, imperative showDesktopRecordEditorDialog resize + tablet CloseButton, non-modal shortcut pass-through, and AppLock desktopModeOverride toggle',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      // Start narrow (< 720px)!
      tester.view.physicalSize = const Size(500, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final nowMs = DateTime(2026, 8, 12, 12, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final lockSvc = AppLockService(
        db,
        authenticator: InMemoryBiometricAuthenticator(),
      );
      await tester.runAsync(() async {
        final cats = await db.select(db.recordCategories).get();
        final expCat = cats.firstWhere(
          (c) => c.type == RecordDirection.expense,
        );
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: 'rec-shortcut-probe',
                recordTime: nowMs,
                createDate: Value(nowMs),
                type: RecordType.expense,
                moneyMinor: BigInt.from(2500),
                recordCatId: Value(expCat.id),
                accountBookId: defaultBookId,
              ),
            );
      });

      bool? desktopOverride;
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          databaseProvider.overrideWith((ref) async => db),
          desktopModeOverrideProvider.overrideWith((ref) => desktopOverride),
          biometricAuthenticatorProvider.overrideWithValue(
            InMemoryBiometricAuthenticator(),
          ),
          reminderSchedulerProvider.overrideWithValue(
            InMemoryReminderScheduler(),
          ),
          autoBillBridgeProvider.overrideWithValue(InMemoryAutoBillBridge()),
          appWidgetBridgeProvider.overrideWithValue(InMemoryAppWidgetBridge()),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const TallyIsleApp(),
        ),
      );
      await settle(tester);

      // 1. Push '/assets/new' at 500x700 (< 720px, opaque full-screen) -> resize to 900x700 (>= 720px, centered modal):
      //    Verify _modalScope.opaque flips from true -> false so HomePage behind the modal is painted!
      final router = activeRouter(tester);
      unawaited(router.push('/assets/new'));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 250));
      final formField = find.byType(TextField).first;
      await tester.enterText(formField, '窄到宽不黑屏账户');
      await tester.pump();

      final modalRoute500 =
          ModalRoute.of(tester.element(formField))!
              as AdaptiveModalPopupRoute<dynamic>;
      expect(modalRoute500.overlayEntries.first.opaque, isTrue);
      // While opaque (< 720px), HomePage behind the route is offstage/occluded.
      expect(find.byType(HomePage), findsNothing);

      tester.view.physicalSize = const Size(900, 700);
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('窄到宽不黑屏账户'), findsOneWidget);
      expect(modalRoute500.overlayEntries.first.opaque, isFalse);
      // HomePage behind the centered modal dialog is now onstage and painted!
      expect(find.byType(HomePage), findsOneWidget);

      router.pop();
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 250));

      // 2. Imperative showDesktopRecordEditorDialog on tablet landscape (900x700):
      //    Opens AdaptiveModalPopupRoute with centered modal CloseButton, and unwraps cleanly to BackButton when resized < 720px!
      final homeCtx = tester.element(find.byType(HomePage));
      unawaited(showDesktopRecordEditorDialog(homeCtx));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        find.byKey(const Key('desktop-record-editor-dialog')),
        findsOneWidget,
      );
      expect(find.byType(CloseButton), findsOneWidget);
      final dialogRect = tester.getRect(
        find.byKey(const Key('desktop-record-editor-dialog')),
      );
      final saveRect = tester.getRect(
        find.byKey(const Key('editor-quick-save-btn')),
      );
      final closeRect = tester.getRect(
        find.byKey(const Key('desktop-editor-close-btn')),
      );
      expect(closeRect.center.dx, greaterThan(dialogRect.center.dx));
      expect(closeRect.left - saveRect.right, greaterThanOrEqualTo(10.0));

      tester.view.physicalSize = const Size(500, 700);
      await settle(tester);
      expect(
        find.byKey(const Key('desktop-record-editor-dialog')),
        findsNothing,
      );
      expect(find.byType(BackButton), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await settle(tester);

      // 3. Desktop mode override at 800x700 (non-expanded desktop):
      //    Pushing '/record/rec-shortcut-probe' (non-modal AdaptiveModalPopupRoute) must NOT block Ctrl+N!
      desktopOverride = true;
      container.invalidate(desktopModeOverrideProvider);
      tester.view.physicalSize = const Size(800, 700);
      await settle(tester);

      unawaited(router.push('/record/rec-shortcut-probe'));
      await settle(tester);
      expect(find.text('账单详情'), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await settle(tester);
      expect(
        find.byKey(const Key('desktop-record-editor-dialog')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('desktop-editor-close-btn')));
      await settle(tester);

      // 4. Toggle desktopModeOverride false -> true, enable & lock AppLock, and verify handlePopRoute() is STILL intercepted!
      desktopOverride = false;
      container.invalidate(desktopModeOverrideProvider);
      await settle(tester);
      desktopOverride = true;
      container.invalidate(desktopModeOverrideProvider);
      await settle(tester);

      await tester.runAsync(() async {
        await lockSvc.enableAppLock(
          commandId: 'enable-lock-after-toggle',
          pin: '2468',
          timeoutSeconds: 30,
        );
      });
      container.invalidate(appLockConfigProvider);
      await settle(tester);
      container.read(appLockSessionProvider.notifier).lockNow();
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);

      final intercepted = await WidgetsBinding.instance.handlePopRoute();
      await settle(tester);
      expect(intercepted, isTrue);
      expect(
        router.routerDelegate.currentConfiguration.last.matchedLocation,
        '/record/rec-shortcut-probe',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );
}
