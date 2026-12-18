import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:drift/drift.dart' show OrderingTerm, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart'
    show kLongPressTimeout, kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/debt/debt_service.dart';
import 'package:tallyisle/data/installment/installment_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/periodic/periodic_service.dart';
import 'package:tallyisle/data/savings/savings_service.dart';
import 'package:tallyisle/data/tools/bill_attachment_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/periodic_records.dart';
import 'package:tallyisle/domain/rules/savings_plan.dart';
import 'package:tallyisle/features/assets/archived_assets_sheet.dart';
import 'package:tallyisle/features/assets/asset_detail_page.dart';
import 'package:tallyisle/features/assets/asset_editor_page.dart';
import 'package:tallyisle/features/assets/assets_page.dart';
import 'package:tallyisle/features/common/common.dart'
    show TallySettingsCard, TallySwitchRow;
import 'package:tallyisle/features/common/desktop_modal_page.dart';
import 'package:tallyisle/features/debt/debt_detail_page.dart';
import 'package:tallyisle/features/deposit/fixed_deposit_page.dart';
import 'package:tallyisle/features/installment/installment_detail_page.dart';
import 'package:tallyisle/features/installment/installment_page.dart';
import 'package:tallyisle/features/notes/notes_page.dart';
import 'package:tallyisle/features/periodic/periodic_page.dart';
import 'package:tallyisle/features/periodic/periodic_providers.dart';
import 'package:tallyisle/features/receipt/diy_toolbar_settings_page.dart';
import 'package:tallyisle/features/receipt/receipt_diy_providers.dart';
import 'package:tallyisle/features/reimburse/reimburse_page.dart';
import 'package:tallyisle/features/savings/savings_detail_page.dart';
import 'package:tallyisle/features/savings/savings_page.dart';
import 'package:tallyisle/features/settings/settings_page.dart';
import 'package:tallyisle/features/wishes/wishes_page.dart';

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
    await _settle(tester, 8);
    await tester.pump(const Duration(seconds: 1));
    unawaited(db.close());
    await tester.pump(Duration.zero);
  }

  addTearDown(() async {
    if (!closed) {
      closed = true;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      unawaited(db.close());
      await tester.pump(Duration.zero);
    }
  });
  return (db, closeCleanly);
}

Future<void> _longPressDrag(
  WidgetTester tester,
  Finder from,
  Offset offset,
) async {
  final start = tester.getCenter(from);
  final gesture = await tester.startGesture(start);
  await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
  const steps = 12;
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(offset / steps.toDouble());
    await tester.pump(const Duration(milliseconds: 16));
  }
  await gesture.up();
  await _settle(tester);
}

Future<void> _mouseDrag(WidgetTester tester, Finder from, Offset offset) async {
  final start = tester.getCenter(from);
  final gesture = await tester.startGesture(
    start,
    kind: PointerDeviceKind.mouse,
  );
  await tester.pump(const Duration(milliseconds: 16));
  const steps = 12;
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(offset / steps.toDouble());
    await tester.pump(const Duration(milliseconds: 16));
  }
  await gesture.up();
  await _settle(tester);
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  testWidgets(
    '1) LedgerService.reorderAssets deduplicates, validates IDs, preserves non-target slots, normalizes sort 0..N-1, and enforces commandId idempotency',
    (tester) async {
      final (db, closeCleanly) = await _openTestDb(tester);
      final ledger = LedgerService(db);

      late int n1, c1, n2, h1, n3;
      await tester.runAsync(() async {
        // createAsset prepends with minSort - 1, so creation order n1..n3 -> initial sort order [n3, h1, n2, c1, n1]
        n1 = await ledger.createAsset(
          commandId: 'r-n1',
          name: '现金A',
          initial: Money.parse('100.00'),
        );
        c1 = await ledger.createAsset(
          commandId: 'r-c1',
          name: '信用卡C',
          type: AssetType.credit,
          initial: Money.zero(),
          limit: Money.parse('5000.00'),
        );
        n2 = await ledger.createAsset(
          commandId: 'r-n2',
          name: '储蓄B',
          initial: Money.parse('200.00'),
        );
        h1 = await ledger.createAsset(
          commandId: 'r-h1',
          name: '隐藏卡H',
          initial: Money.parse('50.00'),
        );
        await ledger.setAssetStatus(
          commandId: 'r-hide-h1',
          assetId: h1,
          status: AssetStatus.hidden,
        );
        n3 = await ledger.createAsset(
          commandId: 'r-n3',
          name: '支付宝D',
          initial: Money.parse('300.00'),
        );
      });

      // Reorder ONLY active normal accounts [n3, n2, n1] -> [n1, n3, n2] (with duplicate n1 to test deduplication!)
      await tester.runAsync(() async {
        await ledger.reorderAssets(
          commandId: 'cmd-reorder-1',
          orderedAssetIds: <int>[n1, n1, n3, n2],
        );
        // Same commandId + same payload -> idempotent no-op
        await ledger.reorderAssets(
          commandId: 'cmd-reorder-1',
          orderedAssetIds: <int>[n1, n1, n3, n2],
        );
        // Same commandId + different payload -> conflict!
        await expectLater(
          () => ledger.reorderAssets(
            commandId: 'cmd-reorder-1',
            orderedAssetIds: <int>[n2, n1, n3],
          ),
          throwsA(
            isA<Failure>().having((f) => f.code, 'code', FailureCode.conflict),
          ),
        );
        // Non-existent asset ID -> validation failure!
        await expectLater(
          () => ledger.reorderAssets(
            commandId: 'cmd-reorder-bad',
            orderedAssetIds: <int>[n1, 99999],
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );
      });

      final allOrdered = await tester.runAsync(
        () =>
            (db.select(db.assets)..orderBy([
                  (t) => OrderingTerm.asc(t.sort),
                  (t) => OrderingTerm.asc(t.id),
                ]))
                .get(),
      );
      // Initial global order was [n3(0), h1(1), n2(2), c1(3), n1(4)].
      // Replacing slots {0, 2, 4} with [n1, n3, n2] yields [n1, h1, n3, c1, n2] with sorts [0, 1, 2, 3, 4]!
      expect(allOrdered!.map((a) => a.id).toList(), <int>[n1, h1, n3, c1, n2]);
      expect(allOrdered.map((a) => a.sort).toList(), <int>[0, 1, 2, 3, 4]);

      await closeCleanly();
    },
  );

  testWidgets(
    '2) AssetsPage hides hidden & settled accounts, opens 2-tab ArchivedAssetsSheet (swipe, default tab, hidden amounts, modal-safe detail, and reopenDebt principal recompute)',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final (db, closeCleanly) = await _openTestDb(tester);
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);

      late int activeNormalId;
      late int hiddenCreditId;
      late int settledNormalId;
      late int settledDebtId;

      await tester.runAsync(() async {
        activeNormalId = await ledger.createAsset(
          commandId: 'arc-act',
          name: '主力储蓄卡',
          initial: Money.parse('1000.00'),
        );
        hiddenCreditId = await ledger.createAsset(
          commandId: 'arc-hid-crd',
          name: '旧白金信用卡',
          type: AssetType.credit,
          initial: Money.parse('-260.00'),
          limit: Money.parse('10000.00'),
        );
        await ledger.setAssetStatus(
          commandId: 'do-hid-crd',
          assetId: hiddenCreditId,
          status: AssetStatus.hidden,
        );
        settledNormalId = await ledger.createAsset(
          commandId: 'arc-set-norm',
          name: '已销户工资卡',
          initial: Money.zero(),
        );
        await ledger.setAssetStatus(
          commandId: 'do-set-norm',
          assetId: settledNormalId,
          status: AssetStatus.settled,
        );
        // Create a 400.00 lending debt and manually settle it (so balanceMinor becomes 0 while principal history is 400.00!)
        settledDebtId = await debtSvc.createDebt(
          commandId: 'arc-debt',
          subType: AssetType.debtLend,
          name: '王五借款',
          principal: Money.parse('400.00'),
          bookId: 1,
          startDate: DateTime(2026, 5, 1).millisecondsSinceEpoch,
        );
        await debtSvc.settleDebt(
          commandId: 'do-settle-debt',
          debtId: settledDebtId,
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(
            builder: (ctx, child) => MediaQuery(
              data: MediaQuery.of(
                ctx,
              ).copyWith(textScaler: const TextScaler.linear(1.2)),
              child: child!,
            ),
            home: const AssetsPage(),
          ),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);

      // Main list shows ONLY active accounts; hidden & settled are both excluded!
      expect(activeNormalId, greaterThan(0));
      expect(find.text('主力储蓄卡'), findsOneWidget);
      expect(find.text('旧白金信用卡'), findsNothing);
      expect(find.text('已销户工资卡'), findsNothing);
      expect(find.text('王五借款'), findsNothing);

      final archiveBtn = find.byKey(const Key('toggle-hidden-assets'));
      await tester.scrollUntilVisible(
        archiveBtn,
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await _settle(tester, 4);
      expect(find.text('已归档账户（3） ›'), findsOneWidget);

      // Toggle hide amounts on AssetsPage -> ArchivedAssetsSheet respects hiddenAmounts ('***')!
      await tester.tap(find.byTooltip('隐藏金额'));
      await _settle(tester, 4);
      await tester.tap(archiveBtn);
      await _settle(tester);
      expect(tester.takeException(), isNull);

      expect(find.byType(ArchivedAssetsSheet), findsOneWidget);
      expect(find.text('已隐藏 (1)'), findsOneWidget);
      expect(find.text('已结清 (2)'), findsOneWidget);
      // Defaults to 已隐藏 because hiddenCount (1) > 0
      expect(find.text('旧白金信用卡'), findsOneWidget);
      expect(find.text('信用账户'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('archived-assets-sheet')),
          matching: find.text('***'),
        ),
        findsWidgets,
      );

      // Tap archived credit account -> opens AssetDetailPage modal-safely without GoRouter!
      await tester.tap(find.byKey(Key('archived-asset-$hiddenCreditId')));
      await _settle(tester);
      expect(find.byType(AssetDetailPage), findsOneWidget);
      await tester.pageBack();
      await _settle(tester);

      // Restore hidden credit account -> hiddenCount becomes 0; sheet stays open because 2 settled remain!
      await tester.tap(
        find.byKey(Key('restore-archived-asset-$hiddenCreditId')),
      );
      await _settle(tester);
      expect(find.text('已隐藏 (0)'), findsOneWidget);
      expect(find.text('暂无已隐藏账户'), findsOneWidget);

      // Close sheet, unhide amounts, and re-open sheet -> now hiddenCount == 0 && settledCount == 2 so it defaults directly to 已结清!
      Navigator.of(tester.element(find.byType(ArchivedAssetsSheet))).pop();
      await _settle(tester);
      await tester.tap(find.byTooltip('显示金额'));
      await _settle(tester, 4);
      expect(find.text('旧白金信用卡'), findsOneWidget);
      expect(find.text('已归档账户（2） ›'), findsOneWidget);

      await tester.tap(find.byKey(const Key('toggle-hidden-assets')));
      await _settle(tester);
      final tabsAfterReopen = tester.widget<SegmentedButton<int>>(
        find.byKey(const Key('archived-assets-tabs')),
      );
      expect(tabsAfterReopen.selected, <int>{AssetStatus.settled});
      expect(find.text('已销户工资卡'), findsOneWidget);
      expect(find.text('王五借款'), findsOneWidget);

      // Swipe right to 已隐藏 (0), then swipe left back to 已结清 (2)!
      await tester.fling(
        find.byKey(const Key('archived-assets-page-view')),
        const Offset(300, 0),
        1200,
      );
      await _settle(tester);
      expect(
        tester
            .widget<SegmentedButton<int>>(
              find.byKey(const Key('archived-assets-tabs')),
            )
            .selected,
        <int>{AssetStatus.hidden},
      );

      await tester.fling(
        find.byKey(const Key('archived-assets-page-view')),
        const Offset(-300, 0),
        1200,
      );
      await _settle(tester);
      expect(
        tester
            .widget<SegmentedButton<int>>(
              find.byKey(const Key('archived-assets-tabs')),
            )
            .selected,
        <int>{AssetStatus.settled},
      );

      // Tap settled debt -> opens DebtDetailPage modal-safely!
      await tester.tap(find.byKey(Key('archived-asset-$settledDebtId')));
      await _settle(tester);
      expect(find.byType(DebtDetailPage), findsOneWidget);
      await tester.pageBack();
      await _settle(tester);

      // Restore settled debt -> calls DebtService.reopenDebt so principal recomputes back to 400.00!
      await tester.tap(
        find.byKey(Key('restore-archived-asset-$settledDebtId')),
      );
      await _settle(tester);
      final reopenedDebt = await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((a) => a.id.equals(settledDebtId))).getSingle(),
      );
      expect(reopenedDebt!.status, AssetStatus.active);
      expect(reopenedDebt.balanceMinor, BigInt.from(40000));

      // Restore the final archived account -> sheet auto-closes and toggle-hidden-assets disappears!
      await tester.tap(
        find.byKey(Key('restore-archived-asset-$settledNormalId')),
      );
      await _settle(tester);
      expect(find.byType(ArchivedAssetsSheet), findsNothing);
      expect(find.byKey(const Key('toggle-hidden-assets')), findsNothing);
      expect(find.text('王五借款'), findsOneWidget);
      expect(find.text('400.00'), findsWidgets);

      await closeCleanly();
    },
  );

  testWidgets(
    '3) Dual-platform drag-and-drop reordering on AssetsPage (mobile long-press & desktop 1280x800 380px pane handle) + docs/modules/asset-overview.md §1 local context menu & ValueKey reset',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      final (db, closeCleanly) = await _openTestDb(tester);
      final ledger = LedgerService(db);

      late int a1, a2, c1, c2;
      await tester.runAsync(() async {
        a1 = await ledger.createAsset(
          commandId: 'drag-a1',
          name: '现金袋',
          initial: Money.parse('100.00'),
        );
        a2 = await ledger.createAsset(
          commandId: 'drag-a2',
          name: '工资储蓄卡',
          initial: Money.parse('2000.00'),
        );
        c1 = await ledger.createAsset(
          commandId: 'drag-c1',
          name: '花呗账户',
          type: AssetType.credit,
          initial: Money.parse('-50.00'),
          limit: Money.parse('5000.00'),
        );
        c2 = await ledger.createAsset(
          commandId: 'drag-c2',
          name: '招行白金卡',
          type: AssetType.credit,
          initial: Money.parse('-120.00'),
          limit: Money.parse('30000.00'),
        );
        await ledger.reorderAssets(
          commandId: 'drag-init-order',
          orderedAssetIds: <int>[a1, a2, c1, c2],
        );
      });

      // Part A: Mobile (!isDesktop) long-press drag reorder on normal group [a1, a2] -> [a2, a1]
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: const MaterialApp(home: AssetsPage()),
          ),
        ),
      );
      await _settle(tester);

      final mobileItemA2 = find.byKey(ValueKey('asset-item-$a2'));
      final mobileItemA1 = find.byKey(ValueKey('asset-item-$a1'));
      expect(
        tester.getCenter(mobileItemA1).dy,
        lessThan(tester.getCenter(mobileItemA2).dy),
      );

      await _longPressDrag(
        tester,
        mobileItemA2,
        tester.getCenter(mobileItemA1) -
            tester.getCenter(mobileItemA2) -
            const Offset(0, 20),
      );

      expect(
        tester.getCenter(mobileItemA2).dy,
        lessThan(tester.getCenter(mobileItemA1).dy),
      );

      // Part B: Desktop 1280x800 (380px assets-master-pane @ 1.2x text scale) handle drag + docs/modules/asset-overview.md §1 ValueKey & offset Overlay!
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('desk-assets-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp(
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(
                  ctx,
                ).copyWith(textScaler: const TextScaler.linear(1.2)),
                child: child!,
              ),
              home: const AssetsPage(),
            ),
          ),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        tester.getSize(find.byKey(const Key('assets-master-pane'))).width,
        380.0,
      );

      // docs/modules/asset-overview.md §1: Turn reconciliation switch ON for currently selected '工资储蓄卡' (a2), then click '现金袋' (a1) ->
      // ValueKey('pane-asset-$effectiveSelectedAssetId') resets reconciliation switch to OFF for the new account!
      final detailPane = find.byKey(const Key('assets-detail-pane'));
      await tester.tap(
        find.descendant(
          of: detailPane,
          matching: find.byKey(const Key('reconciliation-switch')),
        ),
      );
      await _settle(tester, 4);
      expect(
        tester
            .widget<Switch>(
              find.descendant(
                of: detailPane,
                matching: find.byKey(const Key('reconciliation-switch')),
              ),
            )
            .value,
        isTrue,
      );

      await tester.tap(find.byKey(const Key('asset-现金袋')));
      await _settle(tester, 6);
      expect(
        tester
            .widget<Switch>(
              find.descendant(
                of: detailPane,
                matching: find.byKey(const Key('reconciliation-switch')),
              ),
            )
            .value,
        isFalse,
      );

      // Desktop instant drag on credit handle Key('asset-drag-handle-$c2') above c1!
      final handleC2 = find.byKey(Key('asset-drag-handle-$c2'));
      final itemC1 = find.byKey(ValueKey('asset-item-$c1'));
      await _mouseDrag(
        tester,
        handleC2,
        tester.getCenter(itemC1) -
            tester.getCenter(handleC2) -
            const Offset(0, 20),
      );
      expect(tester.takeException(), isNull);

      final orderedAfterDesk = await tester.runAsync(
        () =>
            (db.select(db.assets)..orderBy([
                  (t) => OrderingTerm.asc(t.sort),
                  (t) => OrderingTerm.asc(t.id),
                ]))
                .get(),
      );
      expect(orderedAfterDesk!.map((a) => a.id).toList(), <int>[
        a2,
        a1,
        c2,
        c1,
      ]);

      // docs/modules/asset-overview.md §1: Mount AssetsPage inside an offset 300px padded Overlay and verify right-click menu positions near local coords!
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('offset-overlay-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp(
              home: Padding(
                padding: const EdgeInsets.only(left: 320, top: 120),
                child: ClipRect(
                  child: Navigator(
                    onDidRemovePage: (_) {},
                    pages: const <Page<void>>[
                      MaterialPage<void>(
                        child: AssetsPage(standaloneManagement: true),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await _settle(tester);

      final tileInOffsetOverlay = find.byKey(const Key('asset-工资储蓄卡'));
      final tapGlobal = tester.getCenter(tileInOffsetOverlay);
      await tester.tapAt(tapGlobal, buttons: kSecondaryMouseButton);
      await _settle(tester, 6);
      final menuItemBox = tester.getRect(find.text('查看账户流水'));
      // With globalToLocal conversion inside the +320px offset overlay, menu x stays near tapGlobal.dx (not shifted +320px further right!).
      expect((menuItemBox.left - tapGlobal.dx).abs(), lessThan(220));

      await closeCleanly();
    },
  );

  testWidgets(
    '4) docs/modules/asset-overview.md R7 preserves manually chosen generic bank_card/credit_card on rename, and R9 closes imperative AssetEditorPage modal without popping GoRouter underneath',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final (db, closeCleanly) = await _openTestDb(tester);
      final ledger = LedgerService(db);

      late int manualGenericBankId;
      late int autoFallbackId;
      await tester.runAsync(() async {
        // '招行储蓄卡' normally auto-resolves to 'builtin:bank.cmb', so 'bank_card' (#1565C0) was manually picked!
        manualGenericBankId = await ledger.createAsset(
          commandId: 'b27-manual',
          name: '招行储蓄卡',
          icon: 'bank_card',
          color: '#1565C0',
          initial: Money.parse('500.00'),
        );
        // '我的零花袋' auto-resolves to 'bank_card' (#1565C0), so renaming to '微信零钱' SHOULD auto-switch!
        autoFallbackId = await ledger.createAsset(
          commandId: 'b27-auto',
          name: '我的零花袋',
          icon: 'bank_card',
          color: '#1565C0',
          initial: Money.parse('100.00'),
        );
      });

      final router = GoRouter(
        initialLocation: '/base',
        routes: [
          GoRoute(
            path: '/base',
            builder: (_, _) => const Scaffold(body: Text('BASE_PAGE')),
          ),
          GoRoute(
            path: '/pushed',
            builder: (ctx, _) => Scaffold(
              body: Column(
                children: [
                  const Text('PUSHED_GOROUTER_PAGE'),
                  ElevatedButton(
                    key: const Key('open-imp-editor-manual'),
                    onPressed: () => pushDesktopModalOrMaterialRoute<void>(
                      ctx,
                      child: AssetEditorPage(assetId: manualGenericBankId),
                    ),
                    child: const Text('打开手动图标账户'),
                  ),
                  ElevatedButton(
                    key: const Key('open-imp-editor-auto'),
                    onPressed: () => pushDesktopModalOrMaterialRoute<void>(
                      ctx,
                      child: AssetEditorPage(assetId: autoFallbackId),
                    ),
                    child: const Text('打开自动图标账户'),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp.router(routerConfig: router),
          ),
        ),
      );
      await _settle(tester);

      // Push '/pushed' on GoRouter so GoRouter.canPop() == true!
      unawaited(router.push('/pushed'));
      await _settle(tester);
      expect(find.text('PUSHED_GOROUTER_PAGE'), findsOneWidget);

      // Open imperative desktop modal AssetEditorPage on top of '/pushed', rename '招行储蓄卡' -> '招行工资卡', and save!
      await tester.tap(find.byKey(const Key('open-imp-editor-manual')));
      await _settle(tester);
      await tester.enterText(find.byKey(const Key('asset-name')), '招行工资卡');
      await tester.tap(find.byKey(const Key('asset-save')));
      await _settle(tester);

      // docs/modules/asset-overview.md R9: Modal closed AND '/pushed' GoRouter route underneath was NOT popped!
      expect(find.byType(AssetEditorPage), findsNothing);
      expect(find.text('PUSHED_GOROUTER_PAGE'), findsOneWidget);

      // docs/modules/asset-overview.md R7: Manually chosen 'bank_card' (#1565C0) was preserved!
      final manualAfter = await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((a) => a.id.equals(manualGenericBankId))).getSingle(),
      );
      expect(manualAfter!.name, '招行工资卡');
      expect(manualAfter.icon, 'bank_card');
      expect(manualAfter.color, '#1565C0');

      // Rename auto-assigned '我的零花袋' -> '微信零钱' -> smartly updates to 'wechat_pay'!
      await tester.tap(find.byKey(const Key('open-imp-editor-auto')));
      await _settle(tester);
      await tester.enterText(find.byKey(const Key('asset-name')), '微信零钱');
      await tester.tap(find.byKey(const Key('asset-save')));
      await _settle(tester);

      final autoAfter = await tester.runAsync(
        () => (db.select(
          db.assets,
        )..where((a) => a.id.equals(autoFallbackId))).getSingle(),
      );
      expect(autoAfter!.icon, 'wechat_pay');

      await closeCleanly();
    },
  );

  testWidgets(
    '5) DiyToolbarSettingsPage desktop drag reorder & docs/modules/batch-and-receipt.md R6 loading disable, PeriodicPage 3-tab swipe, docs/modules/savings-plan.md §1 & docs/modules/installment.md §1 safe maybePop, and docs/modules/templates-and-cards.md §1 unique FAB heroTags',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      final (db, closeCleanly) = await _openTestDb(tester);
      final attSvc = BillAttachmentService(db);

      late int planId;
      late int instId;
      await tester.runAsync(() async {
        final pausedId = await PeriodicService(db).savePeriod(
          commandId: 'per-paused',
          draft: PeriodicDraft(
            recordType: RecordType.expense,
            money: Money.parse('15.00'),
            bookId: 1,
            categoryId: 1,
            assetId: noRef,
            periodType: PeriodType.daily,
            periodStartDate: const CalendarDate(2026, 12, 1).startOfDayMs,
            remark: '停用订阅',
          ),
        );
        await PeriodicService(
          db,
        ).pausePeriod(commandId: 'do-per-pause', periodId: pausedId);
        final creditId = await LedgerService(db).createAsset(
          commandId: 'inst-crd',
          name: '分期卡',
          type: AssetType.credit,
          initial: Money.zero(),
          limit: Money.parse('10000.00'),
        );
        planId = await SavingsService(db).savePlan(
          commandId: 'sav-root',
          draft: SavingsPlanDraft(
            name: '根路由存钱计划',
            planType: SavingsPlanType.free,
            startDateMs: DateTime(2026, 6, 1).millisecondsSinceEpoch,
            customPlanMoneyMinor: BigInt.from(100000),
          ),
        );
        instId = await InstallmentService(db).createInstallment(
          commandId: 'inst-root',
          draft: InstallmentDraft(
            name: '根路由分期',
            principal: Money.parse('600.00'),
            periods: 3,
            charge: Money.zero(),
            startDateMs: DateTime(2026, 12, 1).millisecondsSinceEpoch,
            assetId: creditId,
            bookId: 1,
            catId: 1,
          ),
        );
      });

      // 5a. docs/modules/batch-and-receipt.md R6: While diyToolbarConfigProvider is still loading, diy-toolbar-reset-btn is disabled!
      final neverConfig = Completer<DiyToolbarConfig>();
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            diyToolbarConfigProvider.overrideWith(
              (ref) => Stream<DiyToolbarConfig>.fromFuture(neverConfig.future),
            ),
          ],
          child: const MaterialApp(home: DiyToolbarSettingsPage()),
        ),
      );
      await tester.pump();
      expect(
        tester
            .widget<TextButton>(find.byKey(const Key('diy-toolbar-reset-btn')))
            .onPressed,
        isNull,
      );
      neverConfig.complete(DiyToolbarConfig.defaults());
      await tester.pump();

      // 5b. Desktop DiyToolbarSettingsPage two-group split: drag handles on 7 sortable pills only, NO drag handles on 4 fixed switches!
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('desk-diy-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: true,
            child: const MaterialApp(home: DiyToolbarSettingsPage()),
          ),
        ),
      );
      await _settle(tester);
      final reorderToggleBtn = find.byKey(
        const Key('diy-toolbar-reorder-toggle-btn'),
      );
      await tester.scrollUntilVisible(
        reorderToggleBtn,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await _settle(tester, 4);
      expect(find.text('工具栏项目'), findsOneWidget);
      expect(reorderToggleBtn, findsOneWidget);
      // Browse mode shows switches and NO drag handles yet.
      expect(find.byKey(const Key('diy-drag-handle-tags')), findsNothing);
      expect(find.byKey(const Key('diy-drag-handle-images')), findsNothing);
      // Tap '调整顺序' to enter in-place reorder mode: handles appear on 7 sortable items only!
      await tester.tap(reorderToggleBtn);
      await _settle(tester, 6);
      await tester.scrollUntilVisible(
        find.byKey(const Key('diy-drag-handle-images')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await _settle(tester, 4);
      expect(find.byKey(const Key('diy-drag-handle-tags')), findsOneWidget);
      expect(find.byKey(const Key('diy-drag-handle-images')), findsOneWidget);
      expect(find.byKey(const Key('diy-drag-handle-templates')), findsNothing);
      expect(
        find.byKey(const Key('diy-drag-handle-frequent_remarks')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('diy-drag-handle-keypad_mul_div')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('diy-drag-handle-auto_select_first_cat')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('diy-drag-handle-auto_link_category_account')),
        findsNothing,
      );

      final handleImages = find.byKey(const Key('diy-drag-handle-images'));
      final rowTags = find.byKey(const ValueKey('diy-row-tags'));
      await _mouseDrag(
        tester,
        handleImages,
        Offset(
          0,
          tester.getCenter(rowTags).dy - tester.getCenter(handleImages).dy - 20,
        ),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester, 4);

      final cfgAfterDrag = await tester.runAsync(attSvc.getDiyToolbarConfig);
      expect(cfgAfterDrag!.sortableItems.first.action, DiyToolbarAction.images);
      expect(cfgAfterDrag.items.first.action, DiyToolbarAction.images);
      expect(
        cfgAfterDrag.fixedSwitchItems.map((e) => e.action).toList(),
        const <DiyToolbarAction>[
          DiyToolbarAction.templates,
          DiyToolbarAction.frequentRemarks,
          DiyToolbarAction.keypadMultiplyDivide,
          DiyToolbarAction.autoSelectFirstCategory,
          DiyToolbarAction.autoLinkCategoryAccount,
        ],
      );

      // 5c. PeriodicPage 3-tab PageView swipe (进行中 ⇄ 已结束 ⇄ 已停用)!
      await tester.binding.setSurfaceSize(const Size(390, 844));
      late ProviderContainer perContainer;
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('periodic-swipe-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: Builder(
              builder: (ctx) {
                perContainer = ProviderScope.containerOf(ctx, listen: false);
                return const MaterialApp(home: PeriodicPage());
              },
            ),
          ),
        ),
      );
      await _settle(tester);
      expect(perContainer.read(periodicTabProvider), PeriodState.active);

      // Swipe left -> 已结束 (1), swipe left again -> 已停用 (2)!
      await tester.fling(
        find.byKey(const Key('periodic_page_view')),
        const Offset(-300, 0),
        1200,
      );
      await _settle(tester);
      expect(perContainer.read(periodicTabProvider), PeriodState.ended);

      await tester.fling(
        find.byKey(const Key('periodic_page_view')),
        const Offset(-300, 0),
        1200,
      );
      await _settle(tester);
      expect(perContainer.read(periodicTabProvider), PeriodState.paused);
      expect(find.textContaining('停用订阅'), findsOneWidget);

      // 5d. docs/modules/savings-plan.md §1 & docs/modules/installment.md §1: safe maybePop when SavingsDetailPage & InstallmentDetailPage are deleted!

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('sav-root-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: MaterialApp(home: SavingsDetailPage(planId: planId)),
          ),
        ),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('delete_savings_plan_button')));
      await _settle(tester, 4);
      await tester.tap(find.byKey(const Key('confirm_delete_plan_button')));
      await _settle(tester);
      expect(tester.takeException(), isNull);

      // InstallmentDetailPage both pushed (verifies PopScope + maybePop actually pops!) and standalone root!
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('inst-pushed-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: MaterialApp(
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: ElevatedButton(
                    key: const Key('push-inst-detail'),
                    onPressed: () => Navigator.of(ctx).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            InstallmentDetailPage(installmentId: instId),
                      ),
                    ),
                    child: const Text('OPEN_INST'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('push-inst-detail')));
      await _settle(tester);
      expect(find.byType(InstallmentDetailPage), findsOneWidget);
      await tester.tap(find.byKey(const Key('delete_installment_button')));
      await _settle(tester, 4);
      await tester.tap(
        find.byKey(const Key('confirm_delete_installment_button')),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byType(InstallmentDetailPage), findsNothing);
      expect(find.text('OPEN_INST'), findsOneWidget);

      // 5e. docs/modules/templates-and-cards.md §1: Verify every one of the 7 mobile pages sets an explicit unique non-default heroTag on its FAB!
      final pagesToCheck = <(Widget, Key, String)>[
        (
          const PeriodicPage(),
          const Key('add_periodic_button'),
          'fab-periodic',
        ),
        (
          const InstallmentPage(autoCatchUpOnOpen: false),
          const Key('add_installment_fab'),
          'fab-installment',
        ),
        (const SavingsPage(), const Key('add_savings_plan_fab'), 'fab-savings'),
        (
          const FixedDepositPage(),
          const Key('add_deposit_fab'),
          'fab-fixed-deposit',
        ),
        (const WishesPage(), const Key('add_wish_fab'), 'fab-wishes'),
        (const NotesPage(), const Key('add_note_fab'), 'fab-notes'),
        (
          const ReimbursePage(),
          const Key('reimburse-add-btn'),
          'fab-reimburse',
        ),
      ];
      final seenHeroTags = <Object>{};
      for (final (idx, (page, fabKey, expectedTag)) in pagesToCheck.indexed) {
        await tester.pumpWidget(
          ProviderScope(
            key: ValueKey('hero-check-$idx'),
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: DesktopAdaptiveScope(
              isDesktop: false,
              child: MaterialApp(home: page),
            ),
          ),
        );
        await _settle(tester, 6);
        final fab = tester.widget<FloatingActionButton>(find.byKey(fabKey));
        expect(fab.heroTag, expectedTag);
        expect(seenHeroTags.add(fab.heroTag!), isTrue);
      }
      expect(seenHeroTags, hasLength(7));

      await closeCleanly();
    },
  );

  testWidgets(
    '6) 360x800 narrow single-line 中国银行储蓄卡(2700) + -4654.04, group collapse & drag order persistence, credit 2-line due/limit/pending info, and custom *** anti-deduction group subtotals',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final (db, closeCleanly) = await _openTestDb(tester);
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);

      late int bocId;
      late int icbcId;
      late int creditId;
      late int subCreditId;
      final now = DateTime.now();

      await tester.runAsync(() async {
        final expCat = (await (db.select(
          db.recordCategories,
        )..where((t) => t.type.equals(RecordType.expense))).get()).first;

        bocId = await ledger.createAsset(
          commandId: 'v102-boc',
          name: '中国银行储蓄卡(2700)',
          initial: -Money.parse('4654.04'),
        );
        icbcId = await ledger.createAsset(
          commandId: 'v102-icbc',
          name: '工商银行工资卡',
          initial: Money.parse('6000.00'),
        );

        // Credit card with billDay = 10, repaymentDay = 25 -> create an issued unpaid
        // bill (200.00) in an earlier period + an unissued recent bill (120.00)
        // so issuedRemainingAmount (200.00) != total debt (320.00)!
        final info = CreditInfo()
          ..billDay = 10
          ..repaymentDay = 25
          ..billDayCounted = false;
        creditId = await ledger.createAsset(
          commandId: 'v102-crd-main',
          name: '招行经典白金卡',
          type: AssetType.credit,
          initial: Money.zero(),
          limit: Money.parse('20000.00'),
          creditInfo: info.encode(),
        );
        final subInfo = CreditInfo()
          ..billDay = 10
          ..repaymentDay = 25
          ..sharedLimitAssetId = creditId;
        subCreditId = await ledger.createAsset(
          commandId: 'v102-crd-sub',
          name: '招行附属卡',
          type: AssetType.credit,
          initial: -Money.parse('80.00'),
          limit: Money.parse('5000.00'),
          creditInfo: subInfo.encode(),
        );

        final issuedRecordDate = now.day >= 11
            ? DateTime(now.year, now.month, 5, 12)
            : DateTime(
                now.month == 1 ? now.year - 1 : now.year,
                now.month == 1 ? 12 : now.month - 1,
                5,
                12,
              );
        await ledger.saveRecord(
          commandId: 'v102-crd-issued-bill',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('200.00'),
            assetId: creditId,
            recordTime: issuedRecordDate.millisecondsSinceEpoch,
            categoryId: expCat.id,
            remark: '上期已出账消费',
          ),
        );
        await ledger.saveRecord(
          commandId: 'v102-crd-unissued-bill',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('120.00'),
            assetId: creditId,
            recordTime: DateTime(
              now.year,
              now.month,
              now.day,
              12,
            ).millisecondsSinceEpoch,
            categoryId: expCat.id,
            remark: '本期未出账消费',
          ),
        );

        await debtSvc.createDebt(
          commandId: 'v102-debt',
          subType: AssetType.debtLend,
          name: '同事周转',
          principal: Money.parse('500.00'),
          bookId: 1,
          startDate: DateTime(now.year, 1, 10).millisecondsSinceEpoch,
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: const MaterialApp(home: AssetsPage()),
          ),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(icbcId, greaterThan(0));
      expect(subCreditId, greaterThan(0));

      // A) 360x800 narrow phone: '中国银行储蓄卡(2700)' + '-4654.04' stays on 1 single line (never wraps to 2 lines)!
      final bocNameFinder = find.text('中国银行储蓄卡(2700)');
      expect(bocNameFinder, findsOneWidget);
      expect(find.text('-4654.04'), findsOneWidget);
      final bocParagraph = tester.renderObject<RenderParagraph>(bocNameFinder);
      expect(bocParagraph.text.style?.fontSize, 15.0);
      expect(bocParagraph.maxLines, 1);
      expect(bocParagraph.overflow, TextOverflow.ellipsis);
      expect(bocParagraph.size.height, lessThan(24.0));
      final bocTileHeight = tester
          .getSize(find.byKey(const Key('asset-中国银行储蓄卡(2700)')))
          .height;
      expect(bocTileHeight, lessThanOrEqualTo(68.0));

      // Verify realistic CJK + proportional ASCII metrics via TextPainter inside the exact rendered name width
      final realMetricsPainter = TextPainter(
        text: const TextSpan(
          children: [
            TextSpan(
              text: '中国银行储蓄卡',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
            ),
            // Proportional ASCII width (~0.56em in Roboto/PingFang vs 1.0em Ahem square)
            TextSpan(
              text: '(2700)',
              style: TextStyle(fontSize: 8.5, fontWeight: FontWeight.w500),
            ),
          ],
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout(maxWidth: bocParagraph.size.width + 48);
      expect(realMetricsPainter.didExceedMaxLines, isFalse);
      expect(realMetricsPainter.computeLineMetrics(), hasLength(1));
      realMetricsPainter.dispose();

      // B) Credit account 2-line info: shared remaining limit + due/overdue prompt + 2nd-line '待还 200.00'!
      // Shared group total limit = 20000.00, occupied = 320.00 + 80.00 = 400.00 -> 共享剩余 19600.00!
      expect(find.textContaining('共享剩余 19600.00'), findsWidgets);
      expect(find.text('欠款 320.00'), findsOneWidget);
      expect(find.text('待还 200.00'), findsOneWidget);
      expect(
        find.textContaining('还款').evaluate().isNotEmpty ||
            find.textContaining('已逾期').evaluate().isNotEmpty,
        isTrue,
      );

      // C) Group headers show exact subtotals initially; tapping collapses/expands and persists!
      // normal subtotal = 6000.00 - 4654.04 = 1345.96; credit = -400.00; debts = 500.00
      expect(
        tester
            .widget<Text>(find.byKey(const Key('asset-group-subtotal-normal')))
            .data,
        '1345.96',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('asset-group-subtotal-credit')))
            .data,
        '-400.00',
      );

      expect(find.byKey(const Key('assets-reorder-normal')), findsOneWidget);
      await tester.tap(find.byKey(const Key('asset-group-header-normal')));
      await _settle(tester, 6);
      expect(find.byKey(const Key('assets-reorder-normal')), findsNothing);

      final savedCollapsedPref = await tester.runAsync(
        () =>
            (db.select(db.preferences)
                  ..where((t) => t.key.equals(prefKeyAssetListDisplayPrefs)))
                .getSingle(),
      );
      expect(
        AssetListDisplayPrefs.parse(savedCollapsedPref!.value).collapsedGroups,
        contains('normal'),
      );

      // Re-expand normal group
      await tester.tap(find.byKey(const Key('asset-group-header-normal')));
      await _settle(tester, 6);
      expect(find.byKey(const Key('assets-reorder-normal')), findsOneWidget);

      // D) Open '资产显示设置' sheet: pure switch card + flat privacy list (zero drag list in sheet), hide header & 1 account -> anti-deduction!
      expect(find.byTooltip('资产显示设置'), findsOneWidget);
      await tester.tap(find.byKey(const Key('assets-display-settings-btn')));
      await _settle(tester, 8);
      expect(find.text('资产显示设置'), findsOneWidget);
      expect(find.text('长按资产页分组标题可调整分组顺序'), findsNothing);
      expect(find.text('点按账户可单独隐藏金额，所属分组小计同步隐藏'), findsNothing);
      expect(find.byKey(const Key('asset-group-order-list')), findsNothing);
      // When nothing is custom-hidden, '全部显示' button is hidden to avoid greyed-out visual clutter
      expect(find.byKey(const Key('reset-show-all-assets-btn')), findsNothing);

      // Toggle hide overview header & hide single account (bocId)
      await tester.tap(find.byKey(const Key('toggle-hide-asset-header')));
      await _settle(tester, 4);
      final toggleBoc = find.byKey(Key('toggle-hide-asset-$bocId'));
      await tester.ensureVisible(toggleBoc);
      await _settle(tester, 4);
      await tester.tap(toggleBoc);
      await _settle(tester, 6);

      // Close sheet
      Navigator.of(tester.element(find.text('资产显示设置'))).pop();
      await _settle(tester, 6);

      // Long-press a group header on AssetsPage -> enter in-page Group Order Mode and drag 'credit' above 'normal'!
      await tester.longPress(
        find.byKey(const Key('asset-group-header-normal')),
      );
      await _settle(tester, 6);
      expect(
        find.byKey(const Key('assets-group-reorder-banner')),
        findsOneWidget,
      );
      expect(find.text('拖动调整分组顺序'), findsOneWidget);
      expect(find.byKey(const Key('asset-group-order-list')), findsOneWidget);
      expect(find.byKey(const Key('assets-reorder-normal')), findsNothing);

      final dragCredit = find.byKey(const Key('group-order-drag-credit'));
      final itemNormal = find.byKey(const ValueKey('group-order-item-normal'));
      await _mouseDrag(
        tester,
        dragCredit,
        Offset(
          0,
          tester.getCenter(itemNormal).dy -
              tester.getCenter(dragCredit).dy -
              20,
        ),
      );
      await tester.tap(find.byKey(const Key('assets-group-reorder-done-btn')));
      await _settle(tester, 6);
      expect(
        find.byKey(const Key('assets-group-reorder-banner')),
        findsNothing,
      );

      // Verify credit group now renders ABOVE normal group, and order persisted!
      expect(
        tester
            .getTopLeft(find.byKey(const Key('asset-group-header-credit')))
            .dy,
        lessThan(
          tester
              .getTopLeft(find.byKey(const Key('asset-group-header-normal')))
              .dy,
        ),
      );
      final savedOrderPref = await tester.runAsync(
        () =>
            (db.select(db.preferences)
                  ..where((t) => t.key.equals(prefKeyAssetListDisplayPrefs)))
                .getSingle(),
      );
      expect(
        AssetListDisplayPrefs.parse(savedOrderPref!.value).groupOrder.first,
        'credit',
      );

      // Verify overview header is '***', BOC account is '***', AND normal group subtotal
      // automatically masked to '***' (anti-deduction!), while ICBC (6000.00) & credit (-400.00) remain visible!
      expect(
        tester.widget<Text>(find.byKey(const Key('net-asset'))).data,
        '***',
      );
      expect(find.text('-4654.04'), findsNothing);
      expect(find.text('6000.00'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('asset-group-subtotal-normal')))
            .data,
        '***',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('asset-group-subtotal-credit')))
            .data,
        '-400.00',
      );

      // E) Toggle global eye ON -> masks credit group, remaining limit ('共享剩余 ***') & pending ('待还 ***');
      //    toggle global eye OFF -> restores user's custom hidden states!
      await tester.tap(find.byTooltip('隐藏金额'));
      await _settle(tester, 6);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('asset-group-subtotal-credit')))
            .data,
        '***',
      );
      expect(find.textContaining('共享剩余 ***'), findsWidgets);
      expect(find.text('待还 ***'), findsOneWidget);

      await tester.tap(find.byTooltip('显示金额'));
      await _settle(tester, 6);
      // Custom masks preserved after turning global eye off!
      expect(
        tester
            .widget<Text>(find.byKey(const Key('asset-group-subtotal-normal')))
            .data,
        '***',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('asset-group-subtotal-credit')))
            .data,
        '-400.00',
      );

      // F) Open settings sheet -> tap '全部显示' -> clears both header and single-account masks!
      await tester.tap(find.byKey(const Key('assets-display-settings-btn')));
      await _settle(tester, 6);
      final resetAllBtn = find.byKey(const Key('reset-show-all-assets-btn'));
      await tester.ensureVisible(resetAllBtn);
      await _settle(tester, 4);
      await tester.tap(resetAllBtn);
      await _settle(tester, 6);
      expect(find.byKey(const Key('reset-show-all-assets-btn')), findsNothing);
      Navigator.of(tester.element(find.text('资产显示设置'))).pop();
      await _settle(tester, 6);

      expect(find.text('-4654.04'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('asset-group-subtotal-normal')))
            .data,
        '1345.96',
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('net-asset'))).data,
        isNot('***'),
      );

      await closeCleanly();
    },
  );

  testWidgets(
    '7) AssetsPage v1.0.3 UI polish: mobile AppBar add-asset without FAB, arrow-free right-aligned group subtotals, zero-balance muted styling, and zero-balance folding preserving subtotals',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final (db, closeCleanly) = await _openTestDb(tester);
      final ledger = LedgerService(db);

      late int zeroWalletId;
      await tester.runAsync(() async {
        await ledger.createAsset(
          commandId: 'v103-active-bank',
          name: '主力工资卡',
          initial: Money.parse('1500.00'),
        );
        zeroWalletId = await ledger.createAsset(
          commandId: 'v103-zero-wallet',
          name: '闲置零钱包',
          initial: Money.zero(),
        );
        await ledger.createAsset(
          commandId: 'v103-active-credit',
          name: '日常信用卡',
          type: AssetType.credit,
          initial: Money.parse('-200.00'),
          limit: Money.parse('10000.00'),
        );
        await ledger.createAsset(
          commandId: 'v103-zero-credit',
          name: '备用闲置卡',
          type: AssetType.credit,
          initial: Money.zero(),
          limit: Money.parse('5000.00'),
        );
        // R4: Credit card with 0.00 balance & 0.00 issued due, but 315.00 unbilled installments
        await ledger.createAsset(
          commandId: 'v103-inst-credit',
          name: '分期活跃卡',
          type: AssetType.credit,
          initial: Money.zero(),
          limit: Money.parse('20000.00'),
          creditInfo: '{"inst":[{"b":"30000","i":"1500"}]}',
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: const MaterialApp(home: AssetsPage()),
          ),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);

      // (a) Group headers have ZERO expand_more / expand_less icons and right-edge aligns with account amounts!
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
      expect(find.byIcon(Icons.expand_less_rounded), findsNothing);
      expect(find.byIcon(Icons.expand_more), findsNothing);
      expect(find.byIcon(Icons.expand_less), findsNothing);
      expect(find.byType(Divider), findsNothing);

      final normalSubtotalFinder = find.byKey(
        const Key('asset-group-subtotal-normal'),
      );
      final activeAmountFinder = find.descendant(
        of: find.byKey(const Key('asset-主力工资卡')),
        matching: find.text('1500.00'),
      );
      final subtotalRight = tester.getRect(normalSubtotalFinder).right;
      final accountAmountRight = tester.getRect(activeAmountFinder).right;
      expect((subtotalRight - accountAmountRight).abs(), lessThan(0.5));

      // (b) Mobile AssetsPage has ZERO FloatingActionButton, and Key('add-asset') lives in AppBar and opens AssetEditorPage!
      expect(find.byType(FloatingActionButton), findsNothing);
      final appBarAddBtn = find.descendant(
        of: find.byType(AppBar),
        matching: find.byKey(const Key('add-asset')),
      );
      expect(appBarAddBtn, findsOneWidget);

      await tester.tap(appBarAddBtn);
      await _settle(tester);
      expect(find.byType(AssetEditorPage), findsOneWidget);
      await tester.pageBack();
      await _settle(tester);

      // (c) Zero-balance accounts render muted (onSurfaceVariant + w400) while non-zero accounts stay bold onSurface!
      final scheme = Theme.of(
        tester.element(find.byType(AssetsPage)),
      ).colorScheme;
      final zeroNormalText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('asset-闲置零钱包')),
          matching: find.text('0.00'),
        ),
      );
      expect(zeroNormalText.style?.color, scheme.onSurfaceVariant);
      expect(zeroNormalText.style?.fontWeight, FontWeight.w400);

      final nonZeroNormalText = tester.widget<Text>(activeAmountFinder);
      expect(nonZeroNormalText.style?.color, scheme.onSurface);
      expect(nonZeroNormalText.style?.fontWeight, FontWeight.w600);

      final zeroCreditText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('asset-备用闲置卡')),
          matching: find.text('欠款 0.00'),
        ),
      );
      expect(zeroCreditText.style?.color, scheme.onSurfaceVariant);
      expect(zeroCreditText.style?.fontWeight, FontWeight.w400);

      final nonZeroCreditText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('asset-日常信用卡')),
          matching: find.text('欠款 200.00'),
        ),
      );
      expect(nonZeroCreditText.style?.color, scheme.onSurface);
      expect(nonZeroCreditText.style?.fontWeight, FontWeight.w600);

      // R4: Credit card with 0.00 balance but active unbilled installments (315.00) is NOT dimmed!
      final instCreditText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('asset-分期活跃卡')),
          matching: find.text('欠款 0.00'),
        ),
      );
      expect(instCreditText.style?.color, scheme.onSurface);
      expect(instCreditText.style?.fontWeight, FontWeight.w600);

      // (d) Enable '折叠余额为 0 的闲置账户' -> hides truly zero accounts behind subtle toggle rows while preserving group subtotals & R4 unbilled installment cards!
      await tester.tap(find.byKey(const Key('assets-display-settings-btn')));
      await _settle(tester, 8);
      final collapseZeroSwitch = find.byKey(
        const Key('toggle-collapse-zero-assets'),
      );
      expect(collapseZeroSwitch, findsOneWidget);
      await tester.tap(collapseZeroSwitch);
      await _settle(tester, 6);
      Navigator.of(tester.element(find.text('资产显示设置'))).pop();
      await _settle(tester, 6);

      // Persisted in ti_preference
      final savedPrefRow = await tester.runAsync(
        () =>
            (db.select(db.preferences)
                  ..where((t) => t.key.equals(prefKeyAssetListDisplayPrefs)))
                .getSingle(),
      );
      expect(
        AssetListDisplayPrefs.parse(
          savedPrefRow!.value,
        ).collapseZeroBalanceAssets,
        isTrue,
      );

      // Zero-balance accounts are folded; non-zero accounts AND unbilled installment card stay visible; subtotals & net-worth stay invariant!
      // Credit subtotal = -200.00 - 315.00 = -515.00; Net asset = 1500.00 - 515.00 = 985.00
      expect(find.text('主力工资卡'), findsOneWidget);
      expect(find.text('闲置零钱包'), findsNothing);
      expect(find.text('日常信用卡'), findsOneWidget);
      expect(find.text('分期活跃卡'), findsOneWidget);
      expect(find.text('备用闲置卡'), findsNothing);
      expect(find.byKey(const Key('toggle-group-zero-normal')), findsOneWidget);
      expect(find.byKey(const Key('toggle-group-zero-credit')), findsOneWidget);
      expect(find.text('已折叠 1 个零额账户'), findsNWidgets(2));
      expect(tester.widget<Text>(normalSubtotalFinder).data, '1500.00');
      expect(
        tester
            .widget<Text>(find.byKey(const Key('asset-group-subtotal-credit')))
            .data,
        '-515.00',
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('net-asset'))).data,
        '985.00',
      );
      // Toggle rows remain arrow-free
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
      expect(find.byIcon(Icons.expand_less_rounded), findsNothing);

      // Tap per-group toggle on normal group -> temporarily expands zero-balance account + switches label to '收起零额账户'
      await tester.tap(find.byKey(const Key('toggle-group-zero-normal')));
      await _settle(tester, 6);
      expect(find.text('闲置零钱包'), findsOneWidget);
      expect(find.text('收起零额账户'), findsOneWidget);
      // Credit group remains folded
      expect(find.text('备用闲置卡'), findsNothing);
      // Normal group now shows full ReorderableListView again
      expect(find.byKey(const Key('assets-reorder-normal')), findsOneWidget);

      // Tap again to fold normal group back
      await tester.tap(find.byKey(const Key('toggle-group-zero-normal')));
      await _settle(tester, 6);
      expect(find.text('闲置零钱包'), findsNothing);
      expect(find.text('已折叠 1 个零额账户'), findsNWidgets(2));

      // (e) R6 Privacy anti-leak: masking zeroWalletId (***) prevents it from being folded into '已折叠 N 个零额账户'!
      await tester.tap(find.byKey(const Key('assets-display-settings-btn')));
      await _settle(tester, 8);
      final maskZeroWallet = find.byKey(Key('toggle-hide-asset-$zeroWalletId'));
      await tester.ensureVisible(maskZeroWallet);
      await _settle(tester, 4);
      await tester.tap(maskZeroWallet);
      await _settle(tester, 6);
      Navigator.of(tester.element(find.text('资产显示设置'))).pop();
      await _settle(tester, 6);

      // Masked zero wallet is NOT folded (remains visible as '***'), so normal group has no zero-fold toggle!
      expect(find.text('闲置零钱包'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('asset-闲置零钱包')),
          matching: find.text('***'),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('toggle-group-zero-normal')), findsNothing);
      // Unmasked zero credit card is still folded!
      expect(find.text('备用闲置卡'), findsNothing);
      expect(find.byKey(const Key('toggle-group-zero-credit')), findsOneWidget);

      // (f) R6 Privacy anti-leak: turning global eye ON disables zero-balance folding completely so all '***' accounts stay visible!
      await tester.tap(find.byTooltip('隐藏金额'));
      await _settle(tester, 6);
      expect(find.text('备用闲置卡'), findsOneWidget);
      expect(find.byKey(const Key('toggle-group-zero-credit')), findsNothing);
      expect(find.byKey(const Key('toggle-group-zero-normal')), findsNothing);

      // Turning global eye OFF restores zero-balance folding for unmasked zero accounts (credit), while keeping per-account masked normal account unfolded!
      await tester.tap(find.byTooltip('显示金额'));
      await _settle(tester, 6);
      expect(find.text('备用闲置卡'), findsNothing);
      expect(find.byKey(const Key('toggle-group-zero-credit')), findsOneWidget);
      expect(find.text('闲置零钱包'), findsOneWidget);
      expect(find.byKey(const Key('toggle-group-zero-normal')), findsNothing);

      await closeCleanly();
    },
  );

  testWidgets(
    '8) AssetDisplaySettingsPanel >8 accounts search filter, pinned header without mobile ×, and SettingsPage split into 首页展示 + 记账偏好 cards',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final (db, closeCleanly) = await _openTestDb(tester);
      final ledger = LedgerService(db);

      late int targetAssetId;
      await tester.runAsync(() async {
        for (var i = 1; i <= 9; i++) {
          final id = await ledger.createAsset(
            commandId: 'many-assets-$i',
            name: i == 9 ? '宁波银行专属卡' : '常用储蓄卡$i',
            initial: Money.parse('${i * 100}.00'),
          );
          if (i == 9) targetAssetId = id;
        }
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: AssetsPage()),
        ),
      );
      await _settle(tester, 10);

      await tester.tap(find.byKey(const Key('assets-display-settings-btn')));
      await _settle(tester, 8);
      expect(find.text('资产显示设置'), findsOneWidget);
      expect(find.byType(CloseButton), findsNothing);
      final headerTopBeforeScroll = tester.getTopLeft(find.text('资产显示设置')).dy;

      final searchInput = find.byKey(const Key('asset-hide-search-input'));
      await tester.ensureVisible(searchInput);
      await _settle(tester, 4);
      // Header stays pinned at exact same Y even when body scrolls!
      expect(
        tester.getTopLeft(find.text('资产显示设置')).dy,
        closeTo(headerTopBeforeScroll, 0.5),
      );

      await tester.enterText(searchInput, '宁波');
      await _settle(tester, 4);
      expect(
        find.byKey(Key('toggle-hide-asset-$targetAssetId')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('常用储蓄卡1'),
        ),
        findsNothing,
      );

      await tester.tap(find.byKey(Key('toggle-hide-asset-$targetAssetId')));
      await _settle(tester, 4);
      expect(
        find.byKey(const Key('reset-show-all-assets-btn')),
        findsOneWidget,
      );

      Navigator.of(tester.element(find.text('资产显示设置'))).pop();
      await _settle(tester, 6);

      // Verify legacy SettingsPage delegates cleanly to 记账偏好 (默认与显示 + 记账辅助 + 工具栏项目 + diy-toolbar-reset-btn)
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('settings-split-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: SettingsPage()),
        ),
      );
      await _settle(tester, 8);
      expect(find.text('记账偏好'), findsOneWidget);
      expect(find.text('默认与显示'), findsOneWidget);
      expect(find.text('记账辅助'), findsOneWidget);
      final resetBtn = find.byKey(const Key('diy-toolbar-reset-btn'));
      expect(resetBtn, findsOneWidget);

      await closeCleanly();
    },
  );

  testWidgets(
    '9) Restored v1.1.1 AssetsPage flat layout (3-column net worth, unified quick-bar Card, clean group headers, TextButton archive entry, visible desktop drag handles, modal right CloseButton) & thoroughly de-nested _AssetDisplaySettingsPanel',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final (db, closeCleanly) = await _openTestDb(tester);
      final ledger = LedgerService(db);

      late int normalId;
      late int creditId;
      late int archivedId;
      await tester.runAsync(() async {
        normalId = await ledger.createAsset(
          commandId: 'flat-normal-1',
          name: '主力储蓄卡',
          initial: Money.parse('5000.00'),
        );
        creditId = await ledger.createAsset(
          commandId: 'flat-credit-1',
          name: '常用信用卡',
          type: AssetType.credit,
          initial: Money.parse('-800.00'),
          limit: Money.parse('20000.00'),
        );
        archivedId = await ledger.createAsset(
          commandId: 'flat-archived-1',
          name: '旧停用卡',
          initial: Money.zero(),
        );
        await ledger.setAssetStatus(
          commandId: 'flat-hide-archived',
          assetId: archivedId,
          status: AssetStatus.hidden,
        );
      });
      expect(creditId, greaterThan(0));

      // Part A: Mobile 390x844 @ 1.25x text scale in Light & Dark themes
      for (final brightness in <Brightness>[
        Brightness.light,
        Brightness.dark,
      ]) {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          ProviderScope(
            key: ValueKey('flat-assets-mobile-$brightness'),
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: DesktopAdaptiveScope(
              isDesktop: false,
              child: MaterialApp(
                theme: ThemeData(
                  colorScheme: ColorScheme.fromSeed(
                    seedColor: const Color(0xFF006972),
                    brightness: brightness,
                  ),
                  useMaterial3: true,
                ),
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(
                    ctx,
                  ).copyWith(textScaler: const TextScaler.linear(1.25)),
                  child: child!,
                ),
                home: const AssetsPage(),
              ),
            ),
          ),
        );
        await _settle(tester, 10);
        expect(tester.takeException(), isNull);
        expect(find.byType(Divider), findsNothing);

        // 1. Top net-worth 3-column flat overview: 净资产 / 总资产 / 总负债 share same row dy (single-layer 3-col).
        final netRect = tester.getRect(find.byKey(const Key('net-asset')));
        final totalRect = tester.getRect(find.byKey(const Key('total-asset')));
        final liabRect = tester.getRect(
          find.byKey(const Key('total-liabilities')),
        );
        expect((netRect.center.dy - totalRect.center.dy).abs(), lessThan(1.0));
        expect((netRect.center.dy - liabRect.center.dy).abs(), lessThan(1.0));
        expect(netRect.center.dx, lessThan(totalRect.center.dx));
        expect(totalRect.center.dx, lessThan(liabRect.center.dx));

        // 2. Quick-entry bar is a unified single-layer Card (NOT 3 separate inner Ink capsules).
        final quickBar = find.byKey(const Key('assets-quick-bar'));
        expect(tester.widget(quickBar), isA<Card>());
        expect(
          find.descendant(of: quickBar, matching: find.byType(Ink)),
          findsNothing,
        );

        // 3. Group header has NO left 24x24 icon badge and collapsing shows NO redundant '已收起' pill.
        final normalHeader = find.byKey(const Key('asset-group-header-normal'));
        expect(
          find.descendant(of: normalHeader, matching: find.byType(Icon)),
          findsNothing,
        );
        await tester.tap(normalHeader);
        await _settle(tester, 6);
        expect(find.text('已收起'), findsNothing);
        // Expand back
        await tester.tap(normalHeader);
        await _settle(tester, 6);

        // 4. Bottom '已归档账户' entry restored to TextButton without inventory icon.
        final archiveBtn = find.byKey(const Key('toggle-hidden-assets'));
        await tester.scrollUntilVisible(
          archiveBtn,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await _settle(tester, 4);
        expect(tester.widget(archiveBtn), isA<TextButton>());
        expect(find.byIcon(Icons.inventory_2_outlined), findsNothing);

        // 5. Open _AssetDisplaySettingsPanel: pure 2-switch '显示' card + dedicated flat '单独隐藏账户金额' card!
        await tester.tap(find.byKey(const Key('assets-display-settings-btn')));
        await _settle(tester, 8);
        expect(tester.takeException(), isNull);
        expect(find.text('资产显示设置'), findsOneWidget);
        expect(find.text('显示'), findsOneWidget);
        expect(find.text('单独隐藏账户金额'), findsOneWidget);
        expect(find.text('长按资产页分组标题可调整分组顺序'), findsNothing);
        expect(find.text('点按账户可单独隐藏金额，所属分组小计同步隐藏'), findsNothing);
        expect(find.byKey(const Key('asset-group-order-list')), findsNothing);
        expect(find.byType(CloseButton), findsNothing);
        expect(find.byType(Divider), findsNothing);
        // Active accounts (2 <= 8) -> search box hidden; no custom hides -> '全部显示' hidden.
        expect(find.byKey(const Key('asset-hide-search-input')), findsNothing);
        expect(
          find.byKey(const Key('reset-show-all-assets-btn')),
          findsNothing,
        );

        // Card 1 ('显示'): single-layer TallySettingsCard with 3 pure TallySwitchRows and zero drag lists.
        final groupCard = find.byKey(const Key('asset-display-group-card'));
        expect(groupCard, findsOneWidget);
        expect(tester.widget(groupCard), isA<TallySettingsCard>());
        expect(
          find.descendant(of: groupCard, matching: find.byType(TallySwitchRow)),
          findsNWidgets(3),
        );
        expect(
          find.descendant(
            of: groupCard,
            matching: find.byKey(const Key('setting_show_asset_banner_switch')),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: groupCard,
            matching: find.byKey(const Key('toggle-collapse-zero-assets')),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: groupCard,
            matching: find.byKey(const Key('toggle-hide-asset-header')),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: groupCard,
            matching: find.byType(ReorderableListView),
          ),
          findsNothing,
        );
        final groupMaterials = find
            .descendant(of: groupCard, matching: find.byType(Material))
            .evaluate()
            .map((e) => e.widget as Material)
            .where((m) => m.color != null && m.color != Colors.transparent)
            .toList();
        expect(
          groupMaterials,
          hasLength(1),
          reason:
              'group card must have only its single outer tonal Material ($brightness)',
        );

        // Card 2 ('单独隐藏账户金额'): single-layer TallySettingsCard with ZERO switches!
        final privacyCard = find.byKey(const Key('asset-display-privacy-card'));
        expect(privacyCard, findsOneWidget);
        expect(tester.widget(privacyCard), isA<TallySettingsCard>());
        expect(
          find.descendant(of: privacyCard, matching: find.byType(Switch)),
          findsNothing,
        );
        expect(
          find.descendant(
            of: privacyCard,
            matching: find.byType(SwitchListTile),
          ),
          findsNothing,
        );
        final privacyMaterials = find
            .descendant(of: privacyCard, matching: find.byType(Material))
            .evaluate()
            .map((e) => e.widget as Material)
            .where((m) => m.color != null && m.color != Colors.transparent)
            .toList();
        expect(
          privacyMaterials,
          hasLength(1),
          reason:
              'privacy card must have only its single outer tonal Material ($brightness)',
        );

        // Per-account hide row: unhidden shows ONLY borderless/backgroundless outline eye icon;
        // hidden shows ONLY soft borderless '已隐藏' capsule!
        final normalHideRow = find.byKey(Key('toggle-hide-asset-$normalId'));
        await tester.ensureVisible(normalHideRow);
        await _settle(tester, 4);
        expect(
          find.descendant(
            of: normalHideRow,
            matching: find.byIcon(Icons.visibility_outlined),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: normalHideRow, matching: find.text('已隐藏')),
          findsNothing,
        );
        // No Container / DecoratedBox pill wrapping the unhidden eye icon!
        expect(
          find.descendant(
            of: normalHideRow,
            matching: find.byWidgetPredicate(
              (w) =>
                  w is Container &&
                  w.decoration is BoxDecoration &&
                  (w.decoration! as BoxDecoration).borderRadius ==
                      BorderRadius.circular(999),
            ),
          ),
          findsNothing,
        );

        // Tap to hide normalId -> trailing swaps to soft borderless '已隐藏' capsule with NO eye icons!
        await tester.tap(normalHideRow);
        await _settle(tester, 6);
        expect(
          find.descendant(of: normalHideRow, matching: find.text('已隐藏')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: normalHideRow,
            matching: find.byIcon(Icons.visibility_outlined),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: normalHideRow,
            matching: find.byIcon(Icons.visibility_off_rounded),
          ),
          findsNothing,
        );
        final hiddenCapsule = tester.widget<Container>(
          find
              .ancestor(
                of: find.descendant(
                  of: normalHideRow,
                  matching: find.text('已隐藏'),
                ),
                matching: find.byType(Container),
              )
              .first,
        );
        final capsuleDeco = hiddenCapsule.decoration! as BoxDecoration;
        expect(capsuleDeco.border, isNull);
        expect(capsuleDeco.borderRadius, BorderRadius.circular(999));

        // On-demand '全部显示' button appears and restores everything cleanly.
        final resetBtn = find.byKey(const Key('reset-show-all-assets-btn'));
        await tester.ensureVisible(resetBtn);
        await _settle(tester, 4);
        await tester.tap(resetBtn);
        await _settle(tester, 6);
        expect(resetBtn, findsNothing);

        Navigator.of(tester.element(find.text('资产显示设置'))).pop();
        await _settle(tester, 6);
      }

      // Part B: Desktop 1280x800 — drag handle always visible (no AnimatedOpacity hiding it),
      // display settings dialog shows right-side CloseButton, and centered '账户管理' modal keeps right-side CloseButton!
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('flat-assets-desktop'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp(
              home: Builder(
                builder: (ctx) => Stack(
                  children: [
                    const AssetsPage(),
                    Positioned(
                      right: 8,
                      bottom: 8,
                      child: ElevatedButton(
                        key: const Key('open-assets-manage-modal'),
                        onPressed: () => pushDesktopModalOrMaterialRoute<void>(
                          ctx,
                          child: const AssetsPage(standaloneManagement: true),
                        ),
                        child: const Text('管理弹窗'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await _settle(tester, 10);
      expect(tester.takeException(), isNull);

      // Drag handle on desktop AssetsPage is directly visible (no AnimatedOpacity ancestor).
      final dragHandle = find.byKey(Key('asset-drag-handle-$normalId'));
      expect(dragHandle, findsOneWidget);
      expect(
        find.ancestor(of: dragHandle, matching: find.byType(AnimatedOpacity)),
        findsNothing,
      );

      // Desktop _AssetDisplaySettingsPanel dialog shows right-side CloseButton.
      await tester.tap(find.byKey(const Key('assets-display-settings-btn')));
      await _settle(tester, 8);
      final dialogFinder = find.byType(Dialog);
      expect(dialogFinder, findsOneWidget);
      final dialogClose = find.descendant(
        of: dialogFinder,
        matching: find.byType(CloseButton),
      );
      expect(dialogClose, findsOneWidget);
      expect(
        tester.getCenter(dialogClose).dx,
        greaterThan(tester.getCenter(dialogFinder).dx),
      );
      await tester.tap(dialogClose);
      await _settle(tester, 6);

      // Centered modal '账户管理' keeps right-side CloseButton via buildModalAppBarActions.
      await tester.tap(find.byKey(const Key('open-assets-manage-modal')));
      await _settle(tester, 8);
      final modalSurface = find.byKey(
        const Key('desktop-modal-dialog-surface'),
      );
      expect(modalSurface, findsOneWidget);
      expect(
        find.descendant(of: modalSurface, matching: find.text('账户管理')),
        findsOneWidget,
      );
      final modalClose = find.descendant(
        of: modalSurface,
        matching: find.byType(CloseButton),
      );
      expect(modalClose, findsOneWidget);
      expect(
        tester.getCenter(modalClose).dx,
        greaterThan(tester.getCenter(modalSurface).dx),
      );
      await tester.tap(modalClose);
      await _settle(tester, 6);

      await closeCleanly();
    },
  );

  testWidgets(
    '10) _AssetDisplaySettingsPanel empty-account Card 2 omission + AssetsPage Group Order Mode (long-press entry/exit, Esc exit, empty-group key splicing, collapsedGroups preservation, and allVisibleEmpty auto-reset)',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final (db, closeCleanly) = await _openTestDb(tester);
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);

      // Part A: With zero active accounts, _AssetDisplaySettingsPanel omits Card 2 cleanly.
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: MaterialApp(
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(
                  ctx,
                ).copyWith(textScaler: const TextScaler.linear(1.25)),
                child: child!,
              ),
              home: const AssetsPage(),
            ),
          ),
        ),
      );
      await _settle(tester, 8);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('assets-display-settings-btn')));
      await _settle(tester, 8);
      expect(tester.takeException(), isNull);
      expect(find.text('资产显示设置'), findsOneWidget);
      expect(find.byKey(const Key('asset-display-group-card')), findsOneWidget);
      expect(find.text('长按资产页分组标题可调整分组顺序'), findsNothing);
      expect(find.byKey(const Key('asset-group-order-list')), findsNothing);
      expect(find.byKey(const Key('asset-display-privacy-card')), findsNothing);
      expect(find.text('单独隐藏账户金额'), findsNothing);

      Navigator.of(tester.element(find.text('资产显示设置'))).pop();
      await _settle(tester, 6);

      // Unmount Part A cleanly before seeding DB for Part B (avoids Drift memory stream lock contention).
      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester, 6);

      // Part B: Seed normal + debts (leaving credit EMPTY) to verify empty-group splicing & collapsedGroups preservation.
      late int normalId;
      late int debtId;
      await tester.runAsync(() async {
        normalId = await ledger.createAsset(
          commandId: 'grp-order-normal',
          name: '主力工资卡',
          initial: Money.parse('3000.00'),
        );
        debtId = await debtSvc.createDebt(
          commandId: 'grp-order-debt',
          subType: AssetType.debtLend,
          name: '朋友借款',
          principal: Money.parse('500.00'),
          bookId: 1,
          startDate: DateTime(2026, 4, 1).millisecondsSinceEpoch,
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('grp-order-part-b'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: DesktopAdaptiveScope(
            isDesktop: false,
            child: MaterialApp(
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(
                  ctx,
                ).copyWith(textScaler: const TextScaler.linear(1.25)),
                child: child!,
              ),
              home: const AssetsPage(),
            ),
          ),
        ),
      );
      await _settle(tester, 10);
      expect(tester.takeException(), isNull);

      // Collapse 'debts' first so prefs.collapsedGroups = {'debts'}.
      await tester.tap(find.byKey(const Key('asset-group-header-debts')));
      await _settle(tester, 6);
      expect(find.byKey(const Key('assets-reorder-normal')), findsOneWidget);
      expect(find.byKey(const Key('assets-reorder-debts')), findsNothing);

      // Long-press 'normal' header -> enters Group Order Mode without writing to prefs.collapsedGroups!
      await tester.longPress(
        find.byKey(const Key('asset-group-header-normal')),
      );
      await _settle(tester, 6);
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('assets-group-reorder-banner')),
        findsOneWidget,
      );
      expect(find.text('拖动调整分组顺序'), findsOneWidget);
      expect(
        find.byKey(const Key('assets-group-reorder-done-btn')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('asset-group-order-list')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('group-order-item-normal')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('group-order-item-debts')),
        findsOneWidget,
      );
      // Empty 'credit' group is not rendered in the reorder list
      expect(
        find.byKey(const ValueKey('group-order-item-credit')),
        findsNothing,
      );
      // Individual account lists are NOT rendered during group reorder mode (zero nested ReorderableListView!)
      expect(find.byKey(const Key('assets-reorder-normal')), findsNothing);
      expect(find.byKey(const Key('assets-reorder-debts')), findsNothing);

      // Verify saved collapsedGroups was NOT mutated by entering Group Order Mode!
      final prefDuringReorder = await tester.runAsync(
        () =>
            (db.select(db.preferences)
                  ..where((t) => t.key.equals(prefKeyAssetListDisplayPrefs)))
                .getSingle(),
      );
      expect(
        AssetListDisplayPrefs.parse(prefDuringReorder!.value).collapsedGroups,
        equals(<String>{'debts'}),
      );

      // Drag 'debts' above 'normal' -> splices empty 'credit' back to preserve all 3 standard keys!
      final dragDebts = find.byKey(const Key('group-order-drag-debts'));
      final itemNormal = find.byKey(const ValueKey('group-order-item-normal'));
      await _mouseDrag(
        tester,
        dragDebts,
        Offset(
          0,
          tester.getCenter(itemNormal).dy - tester.getCenter(dragDebts).dy - 20,
        ),
      );
      final prefAfterReorder = await tester.runAsync(
        () =>
            (db.select(db.preferences)
                  ..where((t) => t.key.equals(prefKeyAssetListDisplayPrefs)))
                .getSingle(),
      );
      final parsedAfterReorder = AssetListDisplayPrefs.parse(
        prefAfterReorder!.value,
      );
      expect(parsedAfterReorder.groupOrder, const <String>[
        'debts',
        'credit',
        'normal',
        'deposits',
      ]);
      expect(parsedAfterReorder.collapsedGroups, equals(<String>{'debts'}));

      // Tap '完成' -> exits Group Order Mode and restores saved collapsed/expanded states!
      await tester.tap(find.byKey(const Key('assets-group-reorder-done-btn')));
      await _settle(tester, 6);
      expect(
        find.byKey(const Key('assets-group-reorder-banner')),
        findsNothing,
      );
      expect(find.byKey(const Key('asset-group-order-list')), findsNothing);
      expect(find.byKey(const Key('assets-reorder-debts')), findsNothing);
      expect(find.byKey(const Key('assets-reorder-normal')), findsOneWidget);
      expect(
        tester.getTopLeft(find.byKey(const Key('asset-group-header-debts'))).dy,
        lessThan(
          tester
              .getTopLeft(find.byKey(const Key('asset-group-header-normal')))
              .dy,
        ),
      );

      // Re-enter via long-press, then exit by long-pressing a compact group header again!
      await tester.longPress(
        find.byKey(const Key('asset-group-header-normal')),
      );
      await _settle(tester, 6);
      expect(
        find.byKey(const Key('assets-group-reorder-banner')),
        findsOneWidget,
      );
      await tester.longPress(
        find.byKey(const ValueKey('group-order-item-normal')),
      );
      await _settle(tester, 6);
      expect(
        find.byKey(const Key('assets-group-reorder-banner')),
        findsNothing,
      );
      expect(find.byKey(const Key('assets-reorder-normal')), findsOneWidget);

      // Re-enter via long-press, then exit by pressing Esc!
      await tester.longPress(
        find.byKey(const Key('asset-group-header-normal')),
      );
      await _settle(tester, 6);
      expect(
        find.byKey(const Key('assets-group-reorder-banner')),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester, 6);
      expect(
        find.byKey(const Key('assets-group-reorder-banner')),
        findsNothing,
      );

      // Re-enter via long-press, then hide/settle all active accounts -> allVisibleEmpty auto-resets reorder mode!
      await tester.longPress(
        find.byKey(const Key('asset-group-header-normal')),
      );
      await _settle(tester, 6);
      expect(
        find.byKey(const Key('assets-group-reorder-banner')),
        findsOneWidget,
      );
      await tester.runAsync(
        () => ledger.setAssetStatus(
          commandId: 'grp-hide-normal',
          assetId: normalId,
          status: AssetStatus.hidden,
        ),
      );
      await _settle(tester, 6);
      await tester.runAsync(
        () => debtSvc.settleDebt(commandId: 'grp-settle-debt', debtId: debtId),
      );
      await _settle(tester, 8);
      expect(
        find.byKey(const Key('assets-group-reorder-banner')),
        findsNothing,
      );
      expect(find.byKey(const Key('assets-empty-guide-card')), findsOneWidget);

      await closeCleanly();
    },
  );
}
