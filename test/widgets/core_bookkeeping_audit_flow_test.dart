import 'dart:async' show unawaited;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show PointerDeviceKind;

import 'package:drift/drift.dart'
    show BooleanExpressionOperators, ComparableExpr, Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/app/router.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/catalog_queries.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/deposit/fixed_deposit_service.dart';
import 'package:tallyisle/data/installment/installment_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/savings/savings_service.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/auto_map_rules.dart';
import 'package:tallyisle/domain/rules/currency_rates.dart';
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/domain/rules/reconciliation.dart';
import 'package:tallyisle/domain/rules/savings_plan.dart';
import 'package:tallyisle/features/assets/asset_detail_page.dart';
import 'package:tallyisle/features/assets/asset_editor_page.dart';
import 'package:tallyisle/features/attachments/attachment_providers.dart';
import 'package:tallyisle/features/automation/automation_providers.dart';
import 'package:tallyisle/features/categories/categories_page.dart';
import 'package:tallyisle/features/common/common.dart';
import 'package:tallyisle/features/deposit/fixed_deposit_page.dart';
import 'package:tallyisle/features/installment/installment_detail_page.dart';
import 'package:tallyisle/features/installment/installment_editor_page.dart';
import 'package:tallyisle/features/periodic/periodic_editor_page.dart';
import 'package:tallyisle/features/records/desktop_record_editor_dialog.dart';
import 'package:tallyisle/features/records/record_detail_page.dart';
import 'package:tallyisle/features/records/record_editor_page.dart';
import 'package:tallyisle/features/records/record_labels.dart';
import 'package:tallyisle/features/savings/savings_detail_page.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';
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
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> unmountCleanly(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets(
    'Blind-Spot 2, C-02.4 & C-08.5: RecordDetailPage locks plan-linked bills, renders borderless TallySoftButton plan/bidirectional links, and displays FX snapshot',
    (tester) async {
      tester.view.physicalSize = const Size(900, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      addTearDown(() async {
        await unmountCleanly(tester);
        await tester.runAsync(db.close);
      });

      final ledger = LedgerService(db);
      final currencies = CurrencyService(db);
      final queries = CatalogQueries(db);

      late String instPrincipalId;
      late String savTransferId;
      late String fdTransferId;
      late String advOriginId;
      late String advChildId;
      late String fxOriginId;
      late String fxRefundChildId;

      await tester.runAsync(() async {
        await currencies.saveCurrency(
          commandId: 'ui-usd',
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        final cats = await queries.getCategories(defaultBookId);
        final expCat = cats.firstWhere((c) => c.type == 0);

        final cashId = await ledger.createAsset(
          commandId: 'ui-cash',
          name: '现金卡',
          initial: Money.parse('10000.00'),
        );
        final targetId = await ledger.createAsset(
          commandId: 'ui-target',
          name: '目标专户',
          initial: Money.parse('0.00'),
        );
        final cardId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '招行信用卡',
                type: AssetType.credit,
                balanceMinor: BigInt.zero,
                initMoneyMinor: BigInt.from(3000000),
                creditInfo: Value(
                  (CreditInfo()
                        ..billDay = 10
                        ..repaymentDay = 25)
                      .encode(),
                ),
                createDate: 1000,
              ),
            );

        // 1) Installment with principal + fee -> half-period single delete & edit & refund hidden
        final instId = await InstallmentService(db).createInstallment(
          commandId: 'ui-inst',
          draft: InstallmentDraft(
            name: '相机分期',
            catId: expCat.id,
            principal: Money.parse('1200.00'),
            periods: 3,
            charge: Money.parse('30.00'),
            startDateMs: DateTime(2026, 3, 1).millisecondsSinceEpoch,
            assetId: cardId,
            bookId: defaultBookId,
          ),
        );
        final posted = await InstallmentService(
          db,
        ).postPeriod(commandId: 'ui-inst-p1', installmentId: instId);
        instPrincipalId = posted.first;

        // 2) Savings plan check-in transfer
        final planId = await SavingsService(db).savePlan(
          commandId: 'ui-sav',
          draft: SavingsPlanDraft(
            name: '应急金',
            planType: SavingsPlanType.free,
            startDateMs: DateTime(2026, 1, 1).millisecondsSinceEpoch,
            customPlanMoneyMinor: BigInt.from(100000),
            fromAssetId: cashId,
            toAssetId: targetId,
            bookId: defaultBookId,
          ),
        );
        await SavingsService(db).checkIn(
          commandId: 'ui-sav-dep',
          planId: planId,
          amountMinor: BigInt.from(30000),
          fromAssetId: cashId,
          toAssetId: targetId,
          recordDateMs: DateTime(2026, 3, 5, 10).millisecondsSinceEpoch,
        );
        savTransferId =
            (await db.select(db.moneySavePlanRecords).get()).single.recordId!;

        // 3) Fixed deposit Mode A transfer
        final fdIdx = await FixedDepositService(db).createDeposit(
          commandId: 'ui-fd',
          draft: FixedDepositDraft(
            targetAssetId: targetId,
            fromAssetId: cashId,
            principal: Money.parse('2000.00'),
            annualRate: DecimalValue.parse('2.30'),
            periodUnit: DepositPeriodUnit.year,
            periodCount: 1,
            depositDate: DateTime(2026, 3, 6).millisecondsSinceEpoch,
            bookId: defaultBookId,
          ),
        );
        final targetRow = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(targetId))).getSingle();
        fdTransferId = decodeFixedDepositList(
          targetRow.fixedDepositInfo,
        )[fdIdx].transferRecordId!;

        // 4) Advance origin + settlement child (bidirectional jump!)
        advOriginId = await ledger.saveRecord(
          commandId: 'ui-adv-orig',
          draft: RecordDraft(
            type: RecordType.advanceExpense,
            money: Money.parse('200.00'),
            bookId: defaultBookId,
            recordTime: DateTime(2026, 3, 8, 10).millisecondsSinceEpoch,
            categoryId: expCat.id,
            assetId: cashId,
          ),
        );
        advChildId = await ledger.settleAdvance(
          commandId: 'ui-adv-settle',
          originId: advOriginId,
          amount: Money.parse('200.00'),
          assetId: cashId,
          recordTime: DateTime(2026, 3, 9, 10).millisecondsSinceEpoch,
          finish: true,
        );

        // 5) Cross-currency discounted expense + refund child (FX snapshot + refund child jump!)
        final rates = RateTable({
          'CNY': '1',
          'USD': rateToAnchorFromPrice('7.20'),
        });
        final snap = billSnapshot(
          source: 'USD',
          sourceMinor: BigInt.from(10000),
          account: 'CNY',
          assetMinor: BigInt.from(64800),
          discountMinor: BigInt.from(1000),
          rates: rates,
          strict: true,
        )!;
        fxOriginId = await ledger.saveRecord(
          commandId: 'ui-fx-orig',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('648.00'),
            discount: Money.parse('10.00'),
            bookId: defaultBookId,
            recordTime: DateTime(2026, 3, 10, 12).millisecondsSinceEpoch,
            categoryId: expCat.id,
            assetId: cashId,
            extra: RecordExtra()..currency = snap,
          ),
        );
        fxRefundChildId = await ledger.addRefund(
          commandId: 'ui-fx-rf',
          originId: fxOriginId,
          amount: Money.parse('100.00'),
          assetId: cashId,
          recordTime: DateTime(2026, 3, 11, 12).millisecondsSinceEpoch,
        );
      });

      Future<void> mountDetail(String recId) async {
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: MaterialApp(home: RecordDetailPage(recordId: recId)),
          ),
        );
        await settle(tester);
      }

      // A) Installment record: no Edit, no Refund, no Delete (half-period!), shows view-installment-plan TallySoftButton
      await mountDetail(instPrincipalId);
      expect(find.byKey(const Key('edit')), findsNothing);
      expect(find.byKey(const Key('add-refund')), findsNothing);
      expect(find.byKey(const Key('delete')), findsNothing);
      expect(find.byKey(const Key('view-installment-plan')), findsOneWidget);
      expect(
        tester.widget(find.byKey(const Key('view-installment-plan'))),
        isA<TallySoftButton>(),
      );

      // B) Savings check-in transfer: no Edit, shows view-savings-plan
      await mountDetail(savTransferId);
      expect(find.byKey(const Key('edit')), findsNothing);
      expect(find.byKey(const Key('view-savings-plan')), findsOneWidget);

      // C) Fixed deposit transfer: no Edit, shows view-fixed-deposit
      await mountDetail(fdTransferId);
      expect(find.byKey(const Key('edit')), findsNothing);
      expect(find.byKey(const Key('view-fixed-deposit')), findsOneWidget);

      // D) Advance origin -> view-advance-child; Advance child -> no Edit/Refund, shows view-advance-origin
      await mountDetail(advOriginId);
      expect(find.byKey(Key('view-advance-child-$advChildId')), findsOneWidget);

      await mountDetail(advChildId);
      expect(find.byKey(const Key('edit')), findsNothing);
      expect(find.byKey(const Key('add-refund')), findsNothing);
      expect(find.byKey(const Key('view-advance-origin')), findsOneWidget);

      // E) FX origin bill: shows FX snapshot (`原币金额`), USD discount prefix, and `view-refund-child-*`
      await mountDetail(fxOriginId);
      expect(find.text('原币金额'), findsOneWidget);
      expect(find.text('USD 90.00'), findsOneWidget);
      expect(find.text('USD 10.00'), findsOneWidget);
      expect(
        find.byKey(Key('view-refund-child-$fxRefundChildId')),
        findsOneWidget,
      );
      await unmountCleanly(tester);
    },
  );

  testWidgets(
    'Blind-Spot 3.2, C-01, C-08.3/4/6: RecordEditorPage cleans unsaved staged photos on cancel, AssetEditorPage locks referenced currency, and category nib / repayRoute / canDuplicateRecord work accurately',
    (tester) async {
      tester.view.physicalSize = const Size(900, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      final tempDir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('tally_audit_ui_att_'),
      ))!;
      final attDir = Directory(p.join(tempDir.path, 'attachments'));

      addTearDown(() async {
        await unmountCleanly(tester);
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final ledger = LedgerService(db);
      late int referencedAssetId;
      late int unreferencedAssetId;

      await tester.runAsync(() async {
        await attDir.create(recursive: true);
        await CurrencyService(db).saveCurrency(
          commandId: 'c01-usd',
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        referencedAssetId = await ledger.createAsset(
          commandId: 'c01-ref-asset',
          name: '有流水账户',
          initial: Money.parse('500.00'),
        );
        unreferencedAssetId = await ledger.createAsset(
          commandId: 'c01-free-asset',
          name: '无流水账户',
          initial: Money.parse('500.00'),
        );
        final cats = await CatalogQueries(db).getCategories(defaultBookId);
        final expCat = cats.firstWhere((c) => c.type == 0);
        await ledger.saveRecord(
          commandId: 'c01-rec',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('25.00'),
            bookId: defaultBookId,
            recordTime: DateTime(2026, 4, 1, 12).millisecondsSinceEpoch,
            categoryId: expCat.id,
            assetId: referencedAssetId,
          ),
        );
      });

      // 1) Blind-Spot 3.2: Pick photo in RecordEditorPage, then unmount/cancel WITHOUT saving -> file deleted immediately!
      final fileAccess = FileAccess(
        onPickBytes: (_) async =>
            SelectedBytes('staged_unsaved.png', _validPng),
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
          child: const MaterialApp(home: RecordEditorPage()),
        ),
      );
      await settle(tester);

      await tester.tap(find.byKey(const Key('editor-images-pill')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('att-strip-add-btn')));
      await settle(tester);

      final filesWhileOpen = await tester.runAsync(
        () async => attDir
            .listSync()
            .whereType<File>()
            .map((f) => p.basename(f.path))
            .toList(),
      );
      expect(filesWhileOpen, isNotEmpty);

      // Cancel / close editor without saving -> dispose() cleans staged unreferenced photo!
      await unmountCleanly(tester);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      final filesAfterCancel = await tester.runAsync(
        () async => attDir
            .listSync()
            .whereType<File>()
            .map((f) => p.basename(f.path))
            .toList(),
      );
      expect(filesAfterCancel, isEmpty);

      // 2) C-01 UI: AssetEditorPage disables currency selector on referenced account, enables on unreferenced account
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(home: AssetEditorPage(assetId: referencedAssetId)),
        ),
      );
      await settle(tester);
      final lockedField = tester.widget<TallySelectField<String>>(
        find.byKey(const Key('asset-currency')),
      );
      expect(lockedField.enabled, isFalse);
      expect(
        find.byKey(const Key('asset-currency-locked-hint')),
        findsOneWidget,
      );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(
            home: AssetEditorPage(assetId: unreferencedAssetId),
          ),
        ),
      );
      await settle(tester);
      final unlockedField = tester.widget<TallySelectField<String>>(
        find.byKey(const Key('asset-currency')),
      );
      expect(unlockedField.enabled, isTrue);

      // 3) C-08.6: categoryDefaultsExcludeBudget honors nib:true / 1 and parent inheritance
      const parentNibCat = RecordCategory(
        id: 100,
        name: '大额资产',
        icon: 'shopping',
        type: 0,
        sort: 0,
        parentCatId: noRef,
        platformId: noRef,
        accountBookId: 1,
        isHide: false,
        extraInfo: '{"nib":true}',
      );
      const childInheritCat = RecordCategory(
        id: 101,
        name: '电脑购置',
        icon: 'digital',
        type: 0,
        sort: 0,
        parentCatId: 100,
        platformId: noRef,
        accountBookId: 1,
        isHide: false,
      );
      expect(categoryDefaultsExcludeBudget(parentNibCat), isTrue);
      expect(
        categoryDefaultsExcludeBudget(childInheritCat, parent: parentNibCat),
        isTrue,
      );

      // 4) C-08.3: repayRoute includes toAmount for foreign credit card repayment
      final usdCard = Asset(
        id: 77,
        name: '全币种白金卡',
        icon: 'credit_card',
        type: AssetType.credit,
        subType: noRef,
        balanceMinor: BigInt.from(-10000),
        initMoneyMinor: BigInt.from(500000),
        currency: 'USD',
        sort: 0,
        status: AssetStatus.active,
        isDefault: false,
        isEffectiveAsset: 1,
        usedTimes: 0,
        createDate: 1000,
      );
      final uri = Uri.parse(repayRoute(usdCard, BigInt.from(10000)));
      expect(uri.queryParameters['toAmount'], '100.00');

      // 5) C-08.4: canDuplicateRecord blocks balanceAdjust, negative refund child & installment bills
      final normalRow = LedgerRecord(
        recordId: 'norm-1',
        type: RecordType.expense,
        subType: RecordDirection.none,
        moneyMinor: BigInt.from(5000),
        remark: '午餐',
        recordTime: 1000,
        recordCatId: 1,
        assetId: 1,
        fromAssetId: noRef,
        toAssetId: noRef,
        accountBookId: 1,
        excludeBudget: false,
        excludeExIn: false,
        platformId: noRef,
        periodId: noRef,
      );
      final adjustRow = LedgerRecord(
        recordId: 'adj-1',
        type: RecordType.balanceAdjust,
        subType: RecordDirection.none,
        moneyMinor: BigInt.from(5000),
        remark: '',
        recordTime: 1000,
        recordCatId: noRef,
        assetId: noRef,
        fromAssetId: 1,
        toAssetId: noRef,
        accountBookId: 1,
        excludeBudget: false,
        excludeExIn: false,
        platformId: noRef,
        periodId: noRef,
      );
      final instRow = LedgerRecord(
        recordId: 'inst-1',
        type: RecordType.expense,
        subType: RecordDirection.none,
        moneyMinor: BigInt.from(5000),
        remark: '',
        recordTime: 1000,
        recordCatId: 1,
        assetId: 1,
        fromAssetId: noRef,
        toAssetId: noRef,
        accountBookId: 1,
        installment: '2-1',
        excludeBudget: false,
        excludeExIn: false,
        platformId: noRef,
        periodId: noRef,
      );
      expect(canDuplicateRecord(normalRow), isTrue);
      expect(canDuplicateRecord(adjustRow), isFalse);
      expect(canDuplicateRecord(instRow), isFalse);
      await unmountCleanly(tester);
    },
  );

  testWidgets(
    'Reviewer regression: negative FX refund display, desktop split-pane type=15 bidirectional jump, plan-locked hover/context-menu, GoRouter plan jumps & USD InstallmentEditorPage',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final router = buildRouter();
      var closed = false;
      Future<void> cleanUp() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        router.dispose();
        await tester.runAsync(db.close);
      }

      addTearDown(cleanUp);

      final ledger = LedgerService(db);
      final curSvc = CurrencyService(db);
      await tester.runAsync(() async {
        await curSvc.saveCurrency(
          commandId: 'rate-usd',
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
      });

      final cats = await tester.runAsync(
        () => CatalogQueries(db).getCategories(defaultBookId),
      );
      final expCat = cats!.firstWhere((c) => c.type == RecordType.expense);

      late int cnyCard;
      late int cnySaveAcc;
      late int usdCredit;
      late String refundChildId;
      late String savTransferId;
      late String instPrincipalId;
      late String reimbParentId;
      late String reimbReceiptId;
      late String fdTransferId;
      late int book2;
      late int book2CatId;
      late int crossBookDraftId;

      await tester.runAsync(() async {
        cnyCard = await ledger.createAsset(
          commandId: 'cny-1',
          name: '招行储蓄卡',
          initial: Money.parse('50000.00'),
        );
        cnySaveAcc = await ledger.createAsset(
          commandId: 'cny-2',
          name: '心愿存钱罐',
          initial: Money.zero(),
        );
        usdCredit = await ledger.createAsset(
          commandId: 'usd-cc',
          name: '美元白金卡',
          type: AssetType.credit,
          currency: 'USD',
          initial: Money.zero('USD'),
          limit: Money.parse('5000.00', currency: 'USD'),
        );

        final nowMs = DateTime.now().millisecondsSinceEpoch;

        // 1) Cross-currency expense ($20 USD -> ¥144 CNY) + refund ($10 USD -> -¥72 CNY)
        final rates = RateTable.usable(const [
          (code: 'USD', rateToAnchor: '0.138888888889'),
        ]);
        final expSnap = billSnapshot(
          source: 'USD',
          sourceMinor: BigInt.from(2000),
          account: 'CNY',
          assetMinor: BigInt.from(14400),
          rates: rates,
          strict: true,
        );
        final expParentId = await ledger.saveRecord(
          commandId: 'fx-exp',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('144.00'),
            bookId: defaultBookId,
            recordTime: nowMs - 5000,
            categoryId: expCat.id,
            assetId: cnyCard,
            remark: '海淘购物',
            extra: RecordExtra()..currency = expSnap,
          ),
        );
        refundChildId = await ledger.addRefund(
          commandId: 'fx-ref',
          originId: expParentId,
          amount: Money.parse('72.00'),
          assetId: cnyCard,
          recordTime: nowMs - 4000,
        );

        // 2) Savings check-in transfer
        final savSvc = SavingsService(db);
        final planId = await savSvc.savePlan(
          commandId: 'sav-plan',
          draft: SavingsPlanDraft(
            name: '年度旅游金',
            planType: SavingsPlanType.free,
            startDateMs: nowMs - 86400000,
            customPlanMoneyMinor: BigInt.from(100000),
            fromAssetId: cnyCard,
            toAssetId: cnySaveAcc,
            bookId: defaultBookId,
          ),
        );
        await savSvc.checkIn(
          commandId: 'sav-ci',
          planId: planId,
          amountMinor: BigInt.from(10000),
          fromAssetId: cnyCard,
          toAssetId: cnySaveAcc,
          recordDateMs: nowMs - 3000,
        );
        savTransferId =
            (await db.select(db.moneySavePlanRecords).get()).single.recordId!;

        // 3) Installment with fee -> period 1 generates BOTH principal & fee sibling rows
        final instSvc = InstallmentService(db);
        final instId = await instSvc.createInstallment(
          commandId: 'inst-create',
          draft: InstallmentDraft(
            name: '相机分期',
            catId: expCat.id,
            principal: Money.parse('3000.00'),
            periods: 3,
            charge: Money.parse('30.00'),
            startDateMs: nowMs - 2000,
            assetId: cnyCard,
            bookId: defaultBookId,
          ),
        );
        final p1Ids = await instSvc.postPeriod(
          commandId: 'inst-p1',
          installmentId: instId,
          period: 1,
        );
        final p1Rows = await (db.select(
          db.records,
        )..where((t) => t.recordId.isIn(p1Ids))).get();
        instPrincipalId = p1Rows
            .firstWhere((r) => r.type == RecordType.expense)
            .recordId;

        // 4) Reimbursable parent + type=15 receipt (type=15 is excluded from periodRecords!)
        reimbParentId = await ledger.saveRecord(
          commandId: 'reimb-p',
          draft: RecordDraft(
            type: RecordType.reimbursable,
            money: Money.parse('260.00'),
            bookId: defaultBookId,
            recordTime: nowMs - 1000,
            categoryId: expCat.id,
            fromAssetId: cnyCard,
            remark: '出差高铁票',
          ),
        );
        reimbReceiptId = await ledger.addReimbursement(
          commandId: 'reimb-r',
          originId: reimbParentId,
          amount: Money.parse('260.00'),
          assetId: cnyCard,
          recordTime: nowMs - 500,
        );

        // 5) Fixed deposit Mode A transfer + secondary book pending AutoBillDraft
        await FixedDepositService(db).createDeposit(
          commandId: 'fd-go',
          draft: FixedDepositDraft(
            targetAssetId: cnySaveAcc,
            fromAssetId: cnyCard,
            principal: Money.parse('1000.00'),
            annualRate: DecimalValue.parse('2.00'),
            periodUnit: DepositPeriodUnit.year,
            periodCount: 1,
            depositDate: nowMs - 300,
            bookId: defaultBookId,
          ),
        );
        final fdHost = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(cnySaveAcc))).getSingle();
        fdTransferId = decodeFixedDepositList(
          fdHost.fixedDepositInfo,
        ).single.transferRecordId!;

        book2 = await CatalogService(
          db,
        ).createBook(commandId: 'mk-book2', name: '独立副账本');
        final book2Cats = await CatalogQueries(db).getCategories(book2);
        book2CatId = book2Cats
            .firstWhere((c) => c.type == RecordType.expense)
            .id;
        crossBookDraftId = await db
            .into(db.autoMaps)
            .insert(
              AutoMapsCompanion.insert(
                key: autoMapDraftKey,
                draft: Value(
                  AutoBillDraft(
                    recordType: RecordType.expense,
                    money: Money.parse('38.50'),
                    recordTimeMs: nowMs - 200,
                    sourceApp: 'WeChat',
                    remarks: const ['副账本咖啡'],
                    bookId: book2,
                    categoryId: book2CatId,
                    assetId: cnyCard,
                  ).encode(),
                ),
              ),
            );
      });

      // Verify negative FX refund child displays `USD 10.00` (not `USD 0.00`) in recordLabel!
      final allAssets = await tester.runAsync(() => db.select(db.assets).get());
      final refundRow = await tester.runAsync(
        () => (db.select(
          db.records,
        )..where((t) => t.recordId.equals(refundChildId))).getSingle(),
      );
      final refundLbl = recordLabel(refundRow!, cats, allAssets!);
      expect(refundLbl.subtitle, contains('USD 10.00'));
      expect(refundLbl.subtitle.contains('USD 0.00'), isFalse);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            autoBillBridgeProvider.overrideWithValue(InMemoryAutoBillBridge()),
            appWidgetBridgeProvider.overrideWithValue(
              InMemoryAppWidgetBridge(),
            ),
          ],
          child: DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp.router(routerConfig: router),
          ),
        ),
      );
      await settle(tester);

      // A) Open negative FX refund child in split pane -> `原币金额` shows `USD 10.00`
      final refundRowFinder = find.byKey(Key('record-$refundChildId'));
      await tester.ensureVisible(refundRowFinder);
      await settle(tester);
      await tester.tap(refundRowFinder);
      await settle(tester);
      expect(find.byKey(const Key('home-record-detail-pane')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('home-record-detail-pane')),
          matching: find.text('USD 10.00'),
        ),
        findsOneWidget,
      );

      // B) Hover & right-click on savings check-in transfer -> no hover edit, no context edit/duplicate
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();

      final savRowFinder = find.byKey(Key('record-$savTransferId'));
      await tester.ensureVisible(savRowFinder);
      await mouse.moveTo(tester.getCenter(savRowFinder));
      await settle(tester);
      expect(find.byKey(Key('record-hover-edit-$savTransferId')), findsNothing);
      expect(
        find.byKey(Key('record-hover-detail-$savTransferId')),
        findsOneWidget,
      );

      await tester.tap(savRowFinder, buttons: kSecondaryMouseButton);
      await settle(tester);
      expect(find.text('复制再记一笔'), findsNothing);
      Navigator.of(tester.element(savRowFinder)).pop();
      await settle(tester);

      // Click savings transfer -> click `view-savings-plan` -> navigates via GoRouter to SavingsDetailPage!
      await tester.tap(savRowFinder);
      await settle(tester);
      final viewSavBtn = find.byKey(const Key('view-savings-plan'));
      await tester.ensureVisible(viewSavBtn);
      await tester.tap(viewSavBtn);
      await settle(tester);
      expect(find.byType(SavingsDetailPage), findsOneWidget);
      router.pop();
      await settle(tester);

      // C) Right-click on half-period installment bill -> `删除` PopupMenuItem is disabled!
      final instRowFinder = find.byKey(Key('record-$instPrincipalId'));
      await tester.ensureVisible(instRowFinder);
      await tester.tap(instRowFinder, buttons: kSecondaryMouseButton);
      await settle(tester);
      final deleteMenuItem = tester.widget<PopupMenuItem<Object?>>(
        find.ancestor(
          of: find.text('删除').last,
          matching: find.byWidgetPredicate((w) => w is PopupMenuItem),
        ),
      );
      expect(deleteMenuItem.enabled, isFalse);
      Navigator.of(tester.element(instRowFinder)).pop();
      await settle(tester);

      // Click installment bill -> click `view-installment-plan` -> navigates via GoRouter to InstallmentDetailPage!
      await tester.tap(instRowFinder);
      await settle(tester);
      final viewInstBtn = find.byKey(const Key('view-installment-plan'));
      await tester.ensureVisible(viewInstBtn);
      await tester.tap(viewInstBtn);
      await settle(tester);
      expect(find.byType(InstallmentDetailPage), findsOneWidget);
      router.pop();
      await settle(tester);

      // D) Click reimbursable parent -> inside split pane click `view-reimburse-child-$reimbReceiptId` (type=15) ->
      //    split pane STAYS OPEN showing the type=15 receipt, and `view-origin` jumps back!
      final reimbRowFinder = find.byKey(Key('record-$reimbParentId'));
      await tester.ensureVisible(reimbRowFinder);
      await tester.tap(reimbRowFinder);
      await settle(tester);
      final childBtn = find.byKey(Key('view-reimburse-child-$reimbReceiptId'));
      await tester.ensureVisible(childBtn);
      await tester.tap(childBtn);
      await settle(tester);
      expect(find.byKey(const Key('home-record-detail-pane')), findsOneWidget);
      final viewOriginBtn = find.byKey(const Key('view-origin'));
      expect(viewOriginBtn, findsOneWidget);
      await tester.ensureVisible(viewOriginBtn);
      await tester.tap(viewOriginBtn);
      await settle(tester);
      expect(find.byKey(const Key('home-record-detail-pane')), findsOneWidget);
      expect(
        find.byKey(Key('view-reimburse-child-$reimbReceiptId')),
        findsOneWidget,
      );

      // E) Navigate to `/installments/new`, select USD credit card -> prefix shows `USD `, not `¥ `!
      unawaited(router.push('/installments/new'));
      await settle(tester);
      expect(find.byType(InstallmentEditorPage), findsOneWidget);
      // Select USD credit card in dropdown
      final assetDropdown = find.byKey(const Key('installment_asset_dropdown'));
      await tester.ensureVisible(assetDropdown);
      await settle(tester);
      await tester.tap(assetDropdown);
      await settle(tester);
      await tester.tap(find.textContaining('美元白金卡').last);
      await settle(tester);
      await tester.drag(
        find.descendant(
          of: find.byType(InstallmentEditorPage),
          matching: find.byType(ListView),
        ),
        const Offset(0, 500),
      );
      await settle(tester);
      final principalField = tester.widget<TextField>(
        find.byKey(const Key('installment_principal_input')),
      );
      expect(principalField.decoration?.prefixText, 'USD ');
      expect(usdCredit, greaterThan(0));
      router.pop();
      await settle(tester);

      // F) Fixed deposit transfer -> `view-fixed-deposit` GoRouter jump -> `FixedDepositBodyView` (in `SavingsDepositHubPage` tab 1),
      //    plus AutoBillPage `_ConfirmDraftDialog` with `draft.bookId == book2` (`book2 != currentBookId`)!
      final fdRowFinder = find.byKey(Key('record-$fdTransferId'));
      await tester.ensureVisible(fdRowFinder);
      await settle(tester);
      await tester.tap(fdRowFinder);
      await settle(tester);
      final viewFdBtn = find.byKey(const Key('view-fixed-deposit'));
      await tester.ensureVisible(viewFdBtn);
      await tester.tap(viewFdBtn);
      await settle(tester);
      expect(find.byType(FixedDepositBodyView), findsOneWidget);
      router.pop();
      await settle(tester);

      unawaited(router.push('/automation/auto-bill'));
      await settle(tester);
      final editConfirmBtn = find.byKey(
        Key('auto_bill_edit_confirm_$crossBookDraftId'),
      );
      await tester.ensureVisible(editConfirmBtn);
      await settle(tester);
      await tester.tap(editConfirmBtn);
      await settle(tester);
      await tester.tap(find.byKey(const Key('confirm_draft_submit_button')));
      await settle(tester);

      final book2Records = await tester.runAsync(
        () => (db.select(
          db.records,
        )..where((t) => t.accountBookId.equals(book2))).get(),
      );
      expect(book2Records, hasLength(1));
      expect(book2Records!.single.recordCatId, book2CatId);
      expect(book2Records.single.moneyMinor, BigInt.from(3850));

      await cleanUp();
    },
  );

  testWidgets(
    'RecordEditorPage cross-book async autoSelectFirstCategory, edit-mode live book mutation guard & fallback staged image cleanup + outer UI widget sync & bad rate resilience',
    (tester) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      final tempDir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('tally_audit_round2_'),
      ))!;
      final attDir = Directory(p.join(tempDir.path, 'attachments'));

      var closed = false;
      Future<void> cleanUp() async {
        if (closed) return;
        closed = true;
        await unmountCleanly(tester);
        await tester.runAsync(() async {
          await db.close();
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }

      addTearDown(cleanUp);

      late int walletId;
      late int usdNormalId;
      late int usdCardId;
      late int book2Id;
      late int book2FirstExpCatId;
      late int deletableCatId;
      late int savingsPlanId;
      late String editableRecordId;

      await tester.runAsync(() async {
        final ledger = LedgerService(db);
        final catalog = CatalogService(db);
        final attSvc = BillAttachmentService(
          db,
          attachmentsDirectoryProvider: () async => attDir,
        );
        // Enable `autoSelectFirstCategory` in DIY toolbar config!
        await attSvc.saveDiyToolbarConfig(
          commandId: 'enable-auto-first-cat',
          config: DiyToolbarConfig.normalize(const [
            DiyToolbarItem(
              action: DiyToolbarAction.autoSelectFirstCategory,
              enabled: true,
            ),
          ]),
        );

        await CurrencyService(db).saveCurrency(
          commandId: 'seed-usd',
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        // Seed corrupt/empty/zero disabled currency rows to verify RateTable.usable UI resilience!
        await db
            .into(db.currencies)
            .insert(
              CurrenciesCompanion.insert(
                code: 'TRY',
                name: '里拉',
                symbol: '₺',
                rateToAnchor: '',
                anchorCode: 'CNY',
                enable: const Value(false),
              ),
            );
        await db
            .into(db.currencies)
            .insert(
              CurrenciesCompanion.insert(
                code: 'ARS',
                name: '比索',
                symbol: r'$',
                rateToAnchor: 'bad_rate_string',
                anchorCode: 'CNY',
                enable: const Value(false),
              ),
            );

        walletId = await ledger.createAsset(
          commandId: 'seed-wallet',
          name: '主力储蓄卡',
          initial: Money.parse('2000.00'),
        );
        usdNormalId = await ledger.createAsset(
          commandId: 'seed-usd-normal',
          name: '美元活期',
          currency: 'USD',
          initial: Money.parse('100.00', currency: 'USD'),
        );
        usdCardId = await ledger.createAsset(
          commandId: 'seed-usd-card',
          name: '美元信用卡',
          type: AssetType.credit,
          currency: 'USD',
          initial: Money.parse('-50.00', currency: 'USD'),
          limit: Money.parse('2000.00', currency: 'USD'),
        );

        book2Id = await catalog.createBook(
          commandId: 'seed-book2',
          name: '家庭专账',
        );
        final book2Cats = await CatalogQueries(db).getCategories(book2Id);
        book2FirstExpCatId = book2Cats
            .firstWhere((c) => c.type == RecordDirection.expense && !c.isHide)
            .id;

        deletableCatId = await catalog.createCategory(
          commandId: 'seed-del-cat',
          accountBookId: defaultBookId,
          name: '待删收入分类X',
          type: RecordDirection.income,
        );

        final book1Cats = await CatalogQueries(db).getCategories(defaultBookId);
        final book1ExpCat = book1Cats.firstWhere(
          (c) => c.type == RecordDirection.expense,
        );
        editableRecordId = await ledger.saveRecord(
          commandId: 'seed-editable-rec',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('42.00'),
            bookId: defaultBookId,
            recordTime: DateTime(2026, 6, 1, 12).millisecondsSinceEpoch,
            categoryId: book1ExpCat.id,
            assetId: walletId,
            remark: '待跨账本编辑单',
          ),
        );

        savingsPlanId = await SavingsService(db).savePlan(
          commandId: 'seed-free-savings',
          draft: SavingsPlanDraft(
            name: '组件刷新存钱罐',
            planType: SavingsPlanType.free,
            startDateMs: DateTime(2026, 6, 1).millisecondsSinceEpoch,
            endDateMs: DateTime(2026, 12, 31).millisecondsSinceEpoch,
            customPlanMoneyMinor: BigInt.from(100000),
            fromAssetId: walletId,
            toAssetId: noRef,
            bookId: defaultBookId,
          ),
        );
      });

      // 1) Create-mode cross-book switch to unwatched `book2Id`:
      //    `categoriesProvider(book2Id)` loads asynchronously and MUST auto-select `book2FirstExpCatId`!
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: RecordEditorPage()),
        ),
      );
      await settle(tester);

      // Switch active book to `book2Id` while RecordEditorPage is open in create mode
      await tester.runAsync(
        () => CatalogService(
          db,
        ).setCurrentBook(commandId: 'switch-to-book2', bookId: book2Id),
      );
      await settle(tester);

      // Enter 18 via custom keypad and save without manually tapping any category!
      await tester.tap(find.byKey(const Key('keypad-1')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('keypad-8')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('save')));
      await settle(tester);

      final savedInBook2 = await tester.runAsync(
        () => (db.select(
          db.records,
        )..where((t) => t.accountBookId.equals(book2Id))).get(),
      );
      expect(savedInBook2, hasLength(1));
      expect(savedInBook2!.single.recordCatId, book2FirstExpCatId);
      expect(savedInBook2.single.moneyMinor, BigInt.from(1800));

      // Switch back to defaultBookId
      await tester.runAsync(
        () => CatalogService(
          db,
        ).setCurrentBook(commandId: 'switch-back-book1', bookId: defaultBookId),
      );
      await unmountCleanly(tester);

      // 2) Edit-mode concurrent cross-book update:
      //    Open `editableRecordId` (originally in Book 1). Externally update its `accountBookId` to `book2Id`
      //    (keeping stale Book 1 `recordCatId`). Editor clears stale `categoryId`, refuses save until a
      //    Book 2 category is selected, and saves into `book2Id`!
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(
            home: RecordEditorPage(recordId: editableRecordId),
          ),
        ),
      );
      await settle(tester);

      await tester.runAsync(
        () =>
            (db.update(db.records)
                  ..where((t) => t.recordId.equals(editableRecordId)))
                .write(RecordsCompanion(accountBookId: Value(book2Id))),
      );
      await settle(tester);

      // Attempting to save with cleared/invalid category prompts '请选择分类'
      await tester.tap(find.byKey(const Key('save')));
      await settle(tester);
      expect(find.byKey(const Key('form-error')), findsOneWidget);

      // Select a Book 2 category and save -> persists in `book2Id` with Book 2 category!
      final book2FirstCatName = (await tester.runAsync(
        () => (db.select(
          db.recordCategories,
        )..where((t) => t.id.equals(book2FirstExpCatId))).getSingle(),
      ))!.name;
      await tester.tap(find.text(book2FirstCatName).first);
      await settle(tester);
      await tester.tap(find.byKey(const Key('save')));
      await settle(tester);

      final updatedRow = (await tester.runAsync(
        () => (db.select(
          db.records,
        )..where((t) => t.recordId.equals(editableRecordId))).getSingle(),
      ))!;
      expect(updatedRow.accountBookId, book2Id);
      expect(updatedRow.recordCatId, book2FirstExpCatId);
      await unmountCleanly(tester);

      // 3) Unsaved staged image cleanup fallback via Navigator pop (even if initial
      //    `billAttachmentServiceProvider` preload threw during `_load()`!):
      final fileAccess = FileAccess(
        onPickBytes: (_) async =>
            SelectedBytes('fallback_pop_unsaved.png', _validPng),
      );
      var attProviderCalls = 0;
      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            attachmentDirectoryOverrideProvider.overrideWithValue(
              () async => attDir,
            ),
            attachmentFileAccessProvider.overrideWithValue(fileAccess),
            billAttachmentServiceProvider.overrideWith((ref) async {
              attProviderCalls++;
              if (attProviderCalls == 1) {
                throw StateError('Simulated transient preload failure');
              }
              final d = await ref.watch(databaseProvider.future);
              return BillAttachmentService(
                d,
                attachmentsDirectoryProvider: () async => attDir,
              );
            }),
          ],
          child: MaterialApp(
            navigatorKey: navKey,
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    key: const Key('open-editor-route'),
                    onPressed: () => Navigator.of(ctx).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const RecordEditorPage(),
                      ),
                    ),
                    child: const Text('打开'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('open-editor-route')));
      await settle(tester);
      // Invalidate so the transient failure resets and subsequent pick succeeds
      final container = ProviderScope.containerOf(
        tester.element(find.byType(RecordEditorPage)),
      );
      container.invalidate(billAttachmentServiceProvider);
      await tester.tap(find.byKey(const Key('editor-images-pill')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('att-strip-add-btn')));
      await settle(tester);
      final stagedBeforePop = await tester.runAsync(
        () async => attDir.listSync().whereType<File>().toList(),
      );
      expect(stagedBeforePop, isNotEmpty);

      // Simulate system back / direct route pop!
      navKey.currentState!.pop();
      await settle(tester);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      final stagedAfterPop = await tester.runAsync(
        () async => attDir.listSync().whereType<File>().toList(),
      );
      expect(stagedAfterPop, isEmpty);
      await unmountCleanly(tester);

      // 4) Bad currency rate resilience on AssetDetailPage (fund & creditSharedLimitProvider)
      //    AND desktop widget snapshot refresh across outer UI write entrypoints!
      final widgetBridge = InMemoryAppWidgetBridge();
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: MaterialApp(home: AssetDetailPage(assetId: usdNormalId)),
        ),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.textContaining('折合 CNY 720.00'), findsOneWidget);

      // Adjust balance via AssetDetailPage menu -> refreshes desktop widget snapshot!
      final beforeAdjustCount = widgetBridge.snapshotHistory.length;
      await tester.tap(find.byIcon(Icons.more_vert));
      await settle(tester);
      await tester.tap(find.byKey(const Key('menu-adjust')));
      await settle(tester);
      await tester.enterText(find.byKey(const Key('adjust-amount')), '150.00');
      await tester.tap(find.byKey(const Key('adjust-save')));
      await settle(tester);
      expect(
        widgetBridge.snapshotHistory.length,
        greaterThan(beforeAdjustCount),
      );

      // Mount credit card AssetDetailPage (exercises creditSharedLimitProvider with corrupt TRY/ARS rows)
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: MaterialApp(home: AssetDetailPage(assetId: usdCardId)),
        ),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);

      // SavingsDetailPage check-in & cancel deposit -> refreshes desktop widget snapshot!
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: MaterialApp(home: SavingsDetailPage(planId: savingsPlanId)),
        ),
      );
      await settle(tester);
      final beforeCheckinCount = widgetBridge.snapshotHistory.length;
      await tester.tap(find.byKey(const Key('free_plan_checkin_button')));
      await settle(tester);
      await tester.enterText(find.byType(TextField).first, '50.00');
      await tester.tap(find.text('确认存入'));
      await settle(tester);
      expect(
        widgetBridge.snapshotHistory.length,
        greaterThan(beforeCheckinCount),
      );

      // Cancel deposit on SavingsDetailPage -> also refreshes desktop widget snapshot!
      final beforeCancelCount = widgetBridge.snapshotHistory.length;
      await tester.tap(find.text('取消存入').first);
      await settle(tester);
      await tester.tap(find.byKey(const Key('confirm_cancel_deposit_button')));
      await settle(tester);
      expect(
        widgetBridge.snapshotHistory.length,
        greaterThan(beforeCancelCount),
      );

      // CategoriesPage delete category -> refreshes desktop widget snapshot!
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: const MaterialApp(home: CategoriesPage()),
        ),
      );
      await settle(tester);
      await tester.tap(find.text('收入分类'));
      await settle(tester);
      final beforeDelCatCount = widgetBridge.snapshotHistory.length;
      await tester.tap(find.byKey(Key('cat-menu-$deletableCatId')));
      await settle(tester);
      await tester.tap(find.text('删除').last);
      await settle(tester);
      await tester.tap(find.text('删除').last);
      await settle(tester);
      expect(
        widgetBridge.snapshotHistory.length,
        greaterThan(beforeDelCatCount),
      );

      // 5) PeriodicEditorPage creating a due rule triggers immediate catch-up AND refreshes desktop widget snapshot!
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          ],
          child: const MaterialApp(home: PeriodicEditorPage()),
        ),
      );
      await settle(tester);
      final beforePeriodicSaveCount = widgetBridge.snapshotHistory.length;
      await tester.enterText(
        find.byKey(const Key('periodic_amount_input')),
        '19.90',
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('periodic_category_picker')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('periodic_cat_餐饮')));
      await settle(tester);
      final periodicStartDate = find.byKey(
        const Key('periodic_start_date_tile'),
      );
      await tester.scrollUntilVisible(
        periodicStartDate,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      await tester.tap(periodicStartDate);
      await settle(tester);
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('save_periodic_button')));
      await settle(tester);
      expect(
        widgetBridge.snapshotHistory.length,
        greaterThan(beforePeriodicSaveCount),
      );

      // 6) Edit-mode live subcategory `parentCatId` expansion (same-book & unwatched cross-book)
      //    + DesktopRecordDialogPage external record deletion keeps Book 2 anchored without crashing!
      await unmountCleanly(tester);
      late int subB2;
      late String editSubRecId;
      await tester.runAsync(() async {
        final catalog = CatalogService(db);
        final ledger = LedgerService(db);
        final parentB2 = await catalog.createCategory(
          commandId: 'rev-cat-b2-parent',
          accountBookId: book2Id,
          name: '交通B2',
          type: RecordDirection.expense,
        );
        subB2 = await catalog.createCategory(
          commandId: 'rev-cat-b2-sub',
          accountBookId: book2Id,
          name: '地铁B2',
          type: RecordDirection.expense,
          parentCatId: parentB2,
        );
        editSubRecId = await ledger.saveRecord(
          commandId: 'rev-edit-sub-rec',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('15.00'),
            bookId: 1,
            recordTime: DateTime(2026, 11, 20, 9, 0).millisecondsSinceEpoch,
            categoryId: 1,
            assetId: walletId,
          ),
        );
      });
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  key: const Key('open-desktop-edit-dialog'),
                  onPressed: () => showDesktopRecordEditorDialog(
                    ctx,
                    recordId: editSubRecId,
                  ),
                  child: const Text('打开桌面编辑弹窗'),
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('open-desktop-edit-dialog')));
      await settle(tester);

      // External sync moves `editSubRecId` to unwatched `book2Id` with subcategory `地铁B2` (`subB2`)!
      await tester.runAsync(() async {
        await (db.update(
          db.records,
        )..where((t) => t.recordId.equals(editSubRecId))).write(
          RecordsCompanion(
            accountBookId: Value(book2Id),
            recordCatId: Value(subB2),
          ),
        );
      });
      await settle(tester);
      // Subcategory strip under `交通B2` must expand because `parentCatId` resolved to `parentB2`!
      expect(find.text('地铁B2'), findsWidgets);

      // Now delete `editSubRecId` externally while `current_book_id == 1` -> must NOT jump back to Book 1's categories!
      await tester.runAsync(() async {
        await LedgerService(db).deleteRecord(
          commandId: 'rev-del-edit-sub-rec',
          recordId: editSubRecId,
        );
      });
      await settle(tester);
      expect(find.text('账单不存在或已删除'), findsOneWidget);
      expect(find.text('交通B2'), findsWidgets);

      // 7) System-back / `Navigator.maybePop` (`PopScope.onPopInvokedWithResult`) cleans up unsaved staged photo!
      await unmountCleanly(tester);
      final popScopeNavKey = GlobalKey<NavigatorState>();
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
            navigatorKey: popScopeNavKey,
            home: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  key: const Key('open-popscope-editor'),
                  onPressed: () => Navigator.of(ctx).push(
                    MaterialPageRoute<String>(
                      builder: (_) => const RecordEditorPage(),
                    ),
                  ),
                  child: const Text('打开记账页'),
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('open-popscope-editor')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('editor-images-pill')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('att-strip-add-btn')));
      await settle(tester);
      final beforeMaybePop = await tester.runAsync(
        () async => attDir.listSync().whereType<File>().toList(),
      );
      expect(beforeMaybePop, isNotEmpty);
      await popScopeNavKey.currentState!.maybePop();
      await settle(tester);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      final afterMaybePop = await tester.runAsync(
        () async => attDir.listSync().whereType<File>().toList(),
      );
      expect(afterMaybePop, isEmpty);

      await cleanUp();
    },
  );

  testWidgets(
    'Modules 3, 6 & 7: custom datetime/remark in refund/reimbursement/advance dialogs, discounted transfer/repay labels & detail rows, and duplicate-record staying on create editor',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      late final AppDatabase db;
      await tester.runAsync(() async {
        db = AppDatabase(NativeDatabase.memory());
      });
      final tempDir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('tally_m367_att_'),
      ))!;
      final attDir = Directory(p.join(tempDir.path, 'attachments'));
      final router = buildRouter();
      var closed = false;
      Future<void> cleanUp() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        router.dispose();
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }

      addTearDown(cleanUp);

      final ledger = LedgerService(db);
      late int debitId;
      late int creditId;
      late int hiddenAssetId;
      late int expCatId;
      late String tagId;
      late String expBillId;
      late String advBillId;
      late String discTxId;
      late String hiddenAcctBillId;

      await tester.runAsync(() async {
        await attDir.create(recursive: true);
        final cats = await CatalogQueries(db).getCategories(defaultBookId);
        expCatId = cats.firstWhere((c) => c.type == RecordType.expense).id;
        tagId = await CatalogService(
          db,
        ).createTag(commandId: 'mk-tag-m7', name: '差旅标签');
        debitId = await ledger.createAsset(
          commandId: 'mk-debit-m367',
          name: '主力储蓄卡',
          initial: Money.parse('5000.00'),
        );
        creditId = await ledger.createAsset(
          commandId: 'mk-credit-m367',
          name: '白金信用卡',
          type: AssetType.credit,
          initial: Money.parse('-1000.00'),
          limit: Money.parse('20000.00'),
        );
        hiddenAssetId = await ledger.createAsset(
          commandId: 'mk-hidden-m367',
          name: '旧停用卡',
          initial: Money.parse('500.00'),
        );

        // Seed an expense bill on day 20 of current month
        final now = DateTime.now();
        final originDt = DateTime(now.year, now.month, 20, 14, 0);
        expBillId = await ledger.saveRecord(
          commandId: 'seed-exp-m3',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('300.00'),
            bookId: defaultBookId,
            recordTime: originDt.millisecondsSinceEpoch,
            categoryId: expCatId,
            assetId: debitId,
            remark: '机票订单',
          ),
        );

        // Seed a pending advance expense bill
        advBillId = await ledger.saveRecord(
          commandId: 'seed-adv-m3',
          draft: RecordDraft(
            type: RecordType.advanceExpense,
            money: Money.parse('150.00'),
            bookId: defaultBookId,
            recordTime: originDt.millisecondsSinceEpoch,
            categoryId: expCatId,
            assetId: debitId,
            remark: '预支团建款',
          ),
        );

        // Seed a discounted transfer with fee, feeFromTarget, tag, location, exclusions & 1 attachment
        File(
          p.join(attDir.path, 'src_receipt.png'),
        ).writeAsBytesSync(_validPng);
        discTxId = await ledger.saveRecord(
          commandId: 'seed-disc-tx-m67',
          draft: RecordDraft(
            type: RecordType.transfer,
            money: Money.parse('998.00'),
            discount: Money.parse('2.00'),
            fee: Money.parse('1.50'),
            feeFromTarget: true,
            bookId: defaultBookId,
            recordTime: DateTime(2025, 1, 10, 9, 30).millisecondsSinceEpoch,
            fromAssetId: debitId,
            toAssetId: creditId,
            remark: '云闪付还款立减',
            excludeBudget: true,
            excludeExIn: true,
            tagIds: [tagId],
            images: const ['src_receipt.png'],
            extra: RecordExtra()
              ..location = BillLocationInfo(
                name: '上海市浦东新区',
                simpleName: '陆家嘴中心',
              ),
          ),
        );

        // Seed a bill referencing `hiddenAssetId`, then hide `hiddenAssetId`
        hiddenAcctBillId = await ledger.saveRecord(
          commandId: 'seed-hidden-acct-bill',
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('45.00'),
            discount: Money.parse('5.00'),
            bookId: defaultBookId,
            recordTime: DateTime(2025, 2, 1, 8, 0).millisecondsSinceEpoch,
            categoryId: expCatId,
            assetId: hiddenAssetId,
            remark: '旧卡早餐',
          ),
        );
        await ledger.setAssetStatus(
          commandId: 'hide-old-card',
          assetId: hiddenAssetId,
          status: AssetStatus.hidden,
        );
      });

      // 1) Verify `recordLabel` perspectives on discounted transfer & discounted debt repayment
      final txRecord = (await tester.runAsync(
        () => (db.select(
          db.records,
        )..where((t) => t.recordId.equals(discTxId))).getSingle(),
      ))!;
      final allAssets = (await tester.runAsync(
        () => db.select(db.assets).get(),
      ))!;

      // Credit card (target) perspective: shows 1000.00 arrival & 优惠 2.00
      final cardPerspective = recordLabel(
        txRecord,
        const <RecordCategory>[],
        allAssets,
        omitRedundantAssetId: creditId,
      );
      expect(cardPerspective.amount, '1000.00');
      expect(cardPerspective.subtitle, contains('优惠 2.00'));

      // Home / source perspective: shows 998.00 & 优惠 2.00 & 到账 1000.00
      final homePerspective = recordLabel(
        txRecord,
        const <RecordCategory>[],
        allAssets,
      );
      expect(homePerspective.amount, '998.00');
      expect(homePerspective.subtitle, contains('优惠 2.00'));
      expect(homePerspective.subtitle, contains('到账 1000.00'));

      // Discounted debt repayment (type=7): cross-currency USD debt + CNY funding discount
      final repayRow = LedgerRecord(
        recordId: 'repay-fx-1',
        type: RecordType.repay,
        subType: RecordDirection.none,
        moneyMinor: BigInt.from(71000),
        discountMinor: BigInt.from(1000),
        remark: '美元借款还款立减',
        recordTime: 1000,
        recordCatId: noRef,
        assetId: noRef,
        fromAssetId: debitId,
        toAssetId: 999,
        accountBookId: defaultBookId,
        extraInfo:
            (RecordExtra()
                  ..currency = CurrencySnapshot(
                    sourceCode: 'USD',
                    sourceGross: BigInt.from(10000),
                    assetCode: 'CNY',
                    assetNet: BigInt.from(71000),
                    baseCode: 'CNY',
                    baseAmount: BigInt.from(71000),
                    assetDiscount: BigInt.from(1000),
                    baseDiscount: BigInt.from(1000),
                  ))
                .encode(),
        excludeBudget: false,
        excludeExIn: false,
        platformId: noRef,
        periodId: noRef,
      );
      final repayLabel = recordLabel(
        repayRow,
        const <RecordCategory>[],
        allAssets,
      );
      expect(repayLabel.subtitle, contains('优惠 10.00 · 到账 USD 100.00'));

      // 2) Mount GoRouter app and test Module 3 (_LinkDialog & _SettleAdvanceDialog)
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            attachmentDirectoryOverrideProvider.overrideWithValue(
              () async => attDir,
            ),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await settle(tester);

      // Open expBillId detail -> tap add-refund -> pick day 5 (earlier than day 20!) + remark
      router.go('/record/$expBillId');
      await settle(tester);
      await tester.tap(find.byKey(const Key('add-refund')));
      await settle(tester);
      expect(find.byKey(const Key('link-datetime-tile')), findsOneWidget);
      expect(find.byIcon(Icons.schedule_rounded), findsNothing);
      expect(find.byKey(const Key('link-remark')), findsOneWidget);

      await tester.tap(find.byKey(const Key('link-datetime-tile')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('datetime-day-5')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);

      await tester.enterText(find.byKey(const Key('link-amount')), '50.00');
      await tester.enterText(find.byKey(const Key('link-remark')), '航司退税补记');
      await tester.tap(find.byKey(const Key('link-save')));
      await settle(tester);

      final refundChildren = await tester.runAsync(
        () => (db.select(
          db.records,
        )..where((t) => t.remark.equals('航司退税补记'))).get(),
      );
      expect(refundChildren, hasLength(1));
      expect(
        DateTime.fromMillisecondsSinceEpoch(
          refundChildren!.single.recordTime,
        ).day,
        5,
      );

      // Refund-linked parent still shows `duplicate-record`!
      expect(find.byKey(const Key('duplicate-record')), findsOneWidget);

      // Open advBillId detail -> tap settle-advance -> custom day 12 + custom remark
      router.go('/record/$advBillId');
      await settle(tester);
      await tester.tap(find.byKey(const Key('settle-advance')));
      await settle(tester);
      expect(find.byKey(const Key('settle-datetime-tile')), findsOneWidget);
      expect(find.byIcon(Icons.schedule_rounded), findsNothing);
      expect(find.byKey(const Key('settle-remark')), findsOneWidget);

      await tester.tap(find.byKey(const Key('settle-datetime-tile')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('datetime-day-12')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);

      await tester.enterText(find.byKey(const Key('settle-remark')), '团建实报结清');
      await tester.tap(find.byKey(const Key('settle-save')));
      await settle(tester);

      final settledChildren = await tester.runAsync(
        () => (db.select(
          db.records,
        )..where((t) => t.remark.equals('团建实报结清'))).get(),
      );
      expect(settledChildren, hasLength(1));
      expect(
        DateTime.fromMillisecondsSinceEpoch(
          settledChildren!.single.recordTime,
        ).day,
        12,
      );
      // Settled advance parent locks `edit`, yet STILL allows `duplicate-record`!
      expect(find.byKey(const Key('edit')), findsNothing);
      expect(find.byKey(const Key('duplicate-record')), findsOneWidget);

      // 3) Module 6 & 7: Open discTxId detail -> verify transfer discount detail rows, then tap `duplicate-record`!
      router.go('/record/$discTxId');
      await settle(tester);
      expect(find.text('转出实扣'), findsOneWidget);
      expect(find.text('转入到账'), findsOneWidget);
      expect(find.byKey(const Key('detail-discount-tile')), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const Key('duplicate-record')),
        180,
        scrollable: find
            .descendant(
              of: find.byType(RecordDetailPage),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await settle(tester);
      expect(find.byKey(const Key('duplicate-record')), findsOneWidget);

      final beforeDupTime = DateTime.now().subtract(const Duration(minutes: 2));
      await tester.tap(find.byKey(const Key('duplicate-record')));
      await settle(tester);

      // Must stay in create-mode RecordEditorPage ('记一笔') with prefilled gross 1000.00, discount 2.00, fee 1.50, feeFromTarget=true, tag, location, 0 images!
      expect(find.text('记一笔'), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('amount')))
            .controller!
            .text,
        '1000.00',
      );
      expect(find.byKey(const Key('transfer-discount')), findsNothing);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('transfer-discount-summary')))
            .data,
        '转出实扣 998.00 · 转入到账 1000.00',
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('editor-discount-pill')),
          matching: find.text('优惠 ¥2.00'),
        ),
        findsOneWidget,
      );
      expect(
        tester.widget<TextField>(find.byKey(const Key('fee'))).controller!.text,
        '1.50',
      );
      expect(
        tester
            .widget<FilterChip>(
              find.byKey(const Key('transfer-fee-side-toggle')),
            )
            .selected,
        isTrue,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('editor-tags-pill')),
          matching: find.text('差旅标签'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('record-location-tile')),
          matching: find.textContaining('陆家嘴中心'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('editor-images-pill')),
          matching: find.text('图片'),
        ),
        findsOneWidget,
      ); // 0 copied images!

      // Save duplicated transfer -> creates a brand-new record at DateTime.now() without touching discTxId!
      await tester.tap(find.byKey(const Key('editor-quick-save-btn')));
      await settle(tester);

      final allTransfers = await tester.runAsync(
        () => (db.select(
          db.records,
        )..where((t) => t.type.equals(RecordType.transfer))).get(),
      );
      expect(allTransfers, hasLength(2));
      final copiedTx = allTransfers!.singleWhere((r) => r.recordId != discTxId);
      expect(copiedTx.moneyMinor, BigInt.from(99800));
      expect(copiedTx.discountMinor, BigInt.from(200));
      expect(copiedTx.excludeBudget, isTrue);
      expect(copiedTx.excludeExIn, isTrue);
      expect(copiedTx.images, isNull);
      expect(
        copiedTx.recordTime,
        greaterThanOrEqualTo(beforeDupTime.millisecondsSinceEpoch),
      );
      final copiedFee = await tester.runAsync(
        () =>
            (db.select(db.records)..where(
                  (t) =>
                      t.type.equals(RecordType.fee) &
                      t.recordTime.isBiggerOrEqualValue(
                        beforeDupTime.millisecondsSinceEpoch,
                      ),
                ))
                .get(),
      );
      expect(copiedFee, hasLength(1));
      expect(copiedFee!.single.moneyMinor, BigInt.from(150));
      expect(copiedFee.single.assetId, creditId); // feeFromTarget == true!

      // 4) Copying a bill whose account was hidden falls back cleanly to noRef / default account and pre-fills gross 50.00 + discount 5.00
      router.go('/record/new?copyFrom=$hiddenAcctBillId');
      await settle(tester);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('amount')))
            .controller!
            .text,
        '50.00',
      );
      expect(find.text('不选账户'), findsOneWidget);
      expect(find.text('优惠 ¥5.00'), findsOneWidget);

      await cleanUp();
    },
  );

  testWidgets(
    'Standalone balanceAdjust (type=4) dual-mode recalculation editor: mobile 360x640@1.35x RecordDetailPage & desktop 1280x800 HomePage right-click/hover vs fixed-deposit Mode B1 lock',
    (tester) async {
      // 1. Mobile narrow viewport 360x640 @ 1.35x text scale
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      var closed = false;
      Future<void> cleanUp() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(db.close);
      }

      try {
        final ledger = LedgerService(db);
        final now = DateTime.now();
        final t1 = DateTime(
          now.year,
          now.month,
          1,
          10,
          0,
        ).millisecondsSinceEpoch;
        final t2 = DateTime(
          now.year,
          now.month,
          1,
          12,
          0,
        ).millisecondsSinceEpoch;
        final t3 = DateTime(
          now.year,
          now.month,
          1,
          14,
          0,
        ).millisecondsSinceEpoch;

        late final int fundId;
        late final int creditId;
        late final String fundAdjId;
        late final String creditAdjId;
        late final String fdAdjId;

        await tester.runAsync(() async {
          await AppSettingsService(db).saveSettings(
            commandId: 'enable-home-ba',
            settings: AppSettings.defaults.copyWith(
              showBalanceChangeRecordOnHome: true,
            ),
          );

          fundId = await ledger.createAsset(
            commandId: 'ba-ui-fund',
            name: '招行储蓄卡',
            initial: Money.parse('1000.00'),
          );
          fundAdjId = (await ledger.adjustBalance(
            commandId: 'ba-ui-fund-adj',
            assetId: fundId,
            target: Money.parse('1050.00'), // +50.00
            bookId: defaultBookId,
            recordTime: t1,
            remark: '储蓄卡盘点',
          ))!;
          await ledger.saveRecord(
            commandId: 'ba-ui-fund-exp',
            draft: RecordDraft(
              type: RecordType.expense,
              money: Money.parse('200.00'),
              bookId: defaultBookId,
              recordTime: t2,
              categoryId: 1,
              assetId: fundId,
            ),
          );

          // Fixed-deposit Mode B1 linked type=4 adjustment on fundId (+2000.00 at t3)
          await FixedDepositService(db).createDeposit(
            commandId: 'ba-ui-fd',
            draft: FixedDepositDraft(
              targetAssetId: fundId,
              fromAssetId: noRef,
              updateAssetBalance: true,
              principal: Money.parse('2000.00'),
              annualRate: DecimalValue.parse('2.10'),
              periodUnit: DepositPeriodUnit.year,
              periodCount: 1,
              depositDate: t3,
              bookId: defaultBookId,
            ),
          );
          final fundRow = await (db.select(
            db.assets,
          )..where((t) => t.id.equals(fundId))).getSingle();
          fdAdjId = decodeFixedDepositList(
            fundRow.fixedDepositInfo,
          ).single.adjustRecordId!;

          // Credit card: standalone adjustment -300.00 (debt 300.00) at t1, expense 100.00 at t2 -> -400.00
          creditId = await ledger.createAsset(
            commandId: 'ba-ui-cc',
            name: '招行信用卡',
            type: AssetType.credit,
            initial: Money.zero(),
            limit: Money.parse('30000.00'),
          );
          creditAdjId = (await ledger.adjustBalance(
            commandId: 'ba-ui-cc-adj',
            assetId: creditId,
            target: Money.parse('-300.00'),
            bookId: defaultBookId,
            recordTime: t1,
            remark: '信用卡对账',
          ))!;
          await ledger.saveRecord(
            commandId: 'ba-ui-cc-exp',
            draft: RecordDraft(
              type: RecordType.expense,
              money: Money.parse('100.00'),
              bookId: defaultBookId,
              recordTime: t2,
              categoryId: 1,
              assetId: creditId,
            ),
          );
        });

        // A) Mobile RecordDetailPage on credit card standalone type=4: shows `edit`, hides `duplicate`
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => db),
              autoBillBridgeProvider.overrideWithValue(
                InMemoryAutoBillBridge(),
              ),
              appWidgetBridgeProvider.overrideWithValue(
                InMemoryAppWidgetBridge(),
              ),
            ],
            child: DesktopAdaptiveScope(
              isDesktop: false,
              child: MaterialApp(
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(textScaler: const TextScaler.linear(1.35)),
                  child: child!,
                ),
                home: RecordDetailPage(recordId: creditAdjId),
              ),
            ),
          ),
        );
        await settle(tester);

        expect(find.byKey(const Key('edit')), findsOneWidget);
        expect(find.byKey(const Key('duplicate')), findsNothing);

        await tester.ensureVisible(find.byKey(const Key('edit')));
        await tester.tap(find.byKey(const Key('edit')));
        await settle(tester);

        expect(
          find.byKey(const Key('balance_adjust_editor_sheet')),
          findsOneWidget,
        );
        expect(find.text('调后欠款'), findsOneWidget);
        expect(find.text('变更差额'), findsOneWidget);
        // Initial target debt at t1 is 300.00
        expect(
          tester
              .widget<TextField>(
                find.byKey(const Key('balance_adjust_target_input')),
              )
              .controller!
              .text,
          '300.00',
        );

        // Update target debt to 450.00 -> live preview updates immediately
        await tester.enterText(
          find.byKey(const Key('balance_adjust_target_input')),
          '450.00',
        );
        await tester.pump();
        expect(
          find.textContaining('平账差额：-¥300.00 → -¥450.00 · 当前账户状态将变为 欠款 550.00'),
          findsOneWidget,
        );

        // Seamless mode switch to `变更差额` transfers 450.00 into delta input!
        await tester.tap(find.text('变更差额'));
        await settle(tester);
        expect(
          tester
              .widget<TextField>(
                find.byKey(const Key('balance_adjust_delta_input')),
              )
              .controller!
              .text,
          '450.00',
        );

        // In-place datetime picker (zero stacked modal)
        final dtField = find.byKey(const Key('balance_adjust_datetime_field'));
        await tester.ensureVisible(dtField);
        await tester.tap(dtField);
        await settle(tester);
        expect(
          find.byKey(const Key('balance_adjust_datetime_picker_panel')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('balance_adjust_editor_sheet')),
          findsNothing,
        );
        await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
        await settle(tester);
        expect(
          find.byKey(const Key('balance_adjust_editor_sheet')),
          findsOneWidget,
        );

        final saveBtn = find.byKey(const Key('balance_adjust_save_button'));
        await tester.ensureVisible(saveBtn);
        await tester.tap(saveBtn);
        await settle(tester);

        final ccAfter = await tester.runAsync(
          () => (db.select(
            db.assets,
          )..where((t) => t.id.equals(creditId))).getSingle(),
        );
        expect(ccAfter!.balanceMinor, BigInt.from(-55000));

        // B) Fixed-deposit Mode B1 linked type=4 record in RecordDetailPage: `edit` is HIDDEN, `view-fixed-deposit` is SHOWN!
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => db),
              autoBillBridgeProvider.overrideWithValue(
                InMemoryAutoBillBridge(),
              ),
              appWidgetBridgeProvider.overrideWithValue(
                InMemoryAppWidgetBridge(),
              ),
            ],
            child: DesktopAdaptiveScope(
              isDesktop: false,
              child: MaterialApp(home: RecordDetailPage(recordId: fdAdjId)),
            ),
          ),
        );
        await settle(tester);
        expect(find.byKey(const Key('edit')), findsNothing);
        expect(find.byKey(const Key('view-fixed-deposit')), findsOneWidget);

        // C) Desktop 1280x800 HomePage: right-click & hover on standalone vs fixed-deposit Mode B1 type=4 records
        tester.view.physicalSize = const Size(1280, 800);
        final router = buildRouter();
        addTearDown(router.dispose);

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => db),
              autoBillBridgeProvider.overrideWithValue(
                InMemoryAutoBillBridge(),
              ),
              appWidgetBridgeProvider.overrideWithValue(
                InMemoryAppWidgetBridge(),
              ),
            ],
            child: DesktopAdaptiveScope(
              isDesktop: true,
              child: MaterialApp.router(routerConfig: router),
            ),
          ),
        );
        await settle(tester);

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer(location: Offset.zero);
        await tester.pump();

        // Fixed-deposit Mode B1 linked type=4: no hover edit button, right-click hides `编辑` and disables `删除`
        final fdTile = find.byKey(Key('record-$fdAdjId'));
        await tester.ensureVisible(fdTile);
        await mouse.moveTo(tester.getCenter(fdTile));
        await settle(tester);
        expect(find.byKey(Key('record-hover-edit-$fdAdjId')), findsNothing);

        await tester.tap(fdTile, buttons: kSecondaryMouseButton);
        await settle(tester);
        expect(find.text('编辑'), findsNothing);
        final fdDeleteItem = tester.widget<PopupMenuItem<Object?>>(
          find.ancestor(
            of: find.text('删除').last,
            matching: find.byWidgetPredicate((w) => w is PopupMenuItem),
          ),
        );
        expect(fdDeleteItem.enabled, isFalse);
        Navigator.of(tester.element(fdTile)).pop();
        await settle(tester);

        // Standalone type=4 on fund account: hover edit button shown, right-click `编辑` opens BalanceAdjustEditorSheet!
        final fundAdjTile = find.byKey(Key('record-$fundAdjId'));
        await tester.ensureVisible(fundAdjTile);
        await mouse.moveTo(tester.getCenter(fundAdjTile));
        await settle(tester);
        expect(find.byKey(Key('record-hover-edit-$fundAdjId')), findsOneWidget);

        await tester.tap(fundAdjTile, buttons: kSecondaryMouseButton);
        await settle(tester);
        expect(find.text('复制再记一笔'), findsNothing);
        await tester.tap(find.text('编辑').last);
        await settle(tester);

        expect(
          find.byKey(const Key('balance_adjust_editor_sheet')),
          findsOneWidget,
        );
        expect(find.text('调后余额'), findsOneWidget);
        // Enter target balance 1200.00 at t1 (beforeBalance=1000 -> newDiff=+200, current=1000+200-200+2000=3000.00)
        await tester.enterText(
          find.byKey(const Key('balance_adjust_target_input')),
          '1200.00',
        );
        await tester.pump();
        expect(
          find.textContaining('平账差额：+¥50.00 → +¥200.00 · 当前账户余额将变为 ¥3000.00'),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('balance_adjust_save_button')));
        await settle(tester);

        final fundAfter = await tester.runAsync(
          () => (db.select(
            db.assets,
          )..where((t) => t.id.equals(fundId))).getSingle(),
        );
        expect(fundAfter!.balanceMinor, BigInt.from(300000));

        // D) >200-char MCP remark preservation + concurrent background write while `调后余额` sheet is open:
        //    Seed a 260-char remark on `fundAdjId`, open BalanceAdjustEditorSheet, enter target `1500.00`,
        //    commit an external `-80.00` expense earlier than `t1` BEFORE tapping save, and confirm
        //    `updateBalanceAdjustment` recalculates against fresh DB state (`newDiff = +580.00`, not stale `+500.00`)!
        final longMcpRemark = 'M' * 260;
        await tester.runAsync(
          () => ledger.updateBalanceAdjustment(
            commandId: 'seed-long-ba-remark',
            recordId: fundAdjId,
            mode: BalanceAdjustEditMode.signedDelta,
            signedDelta: Money.parse('200.00'),
            recordTime: t1,
            remark: longMcpRemark,
          ),
        );
        await settle(tester);

        await tester.ensureVisible(fundAdjTile);
        await tester.tap(fundAdjTile, buttons: kSecondaryMouseButton);
        await settle(tester);
        await tester.tap(find.text('编辑').last);
        await settle(tester);

        expect(
          find.byKey(const Key('balance_adjust_editor_sheet')),
          findsOneWidget,
        );
        expect(
          tester
              .widget<TextField>(
                find.byKey(const Key('balance_adjust_remark_input')),
              )
              .controller!
              .text,
          longMcpRemark,
        );

        await tester.enterText(
          find.byKey(const Key('balance_adjust_target_input')),
          '1500.00',
        );
        await tester.pump();
        // Pre-open snapshot preview shows +500.00 (since pre-open balance before t1 was 1000.00)
        expect(find.textContaining('平账差额：+¥200.00 → +¥500.00'), findsOneWidget);

        // Concurrent background write inserts -80.00 expense at t1 - 60_000 while modal is still open!
        await tester.runAsync(
          () => ledger.saveRecord(
            commandId: 'concurrent-bg-exp-before-t1',
            draft: RecordDraft(
              type: RecordType.expense,
              money: Money.parse('80.00'),
              bookId: defaultBookId,
              recordTime: t1 - 60000,
              categoryId: 1,
              assetId: fundId,
              remark: '后台并发前序支出',
            ),
          ),
        );

        await tester.tap(find.byKey(const Key('balance_adjust_save_button')));
        await settle(tester);

        final savedAdjRow = await tester.runAsync(
          () => (db.select(
            db.records,
          )..where((t) => t.recordId.equals(fundAdjId))).getSingle(),
        );
        // Fresh pre-t1 balance is 1000.00 - 80.00 = 920.00 -> reaching target 1500.00 requires +580.00 (58000)!
        expect(savedAdjRow!.moneyMinor, BigInt.from(58000));
        expect(savedAdjRow.remark, longMcpRemark);

        final fundAfterConcurrent = await tester.runAsync(
          () => (db.select(
            db.assets,
          )..where((t) => t.id.equals(fundId))).getSingle(),
        );
        // 1500.00 (post-t1) - 200.00 (t2) + 2000.00 (t3) = 3300.00 (330000)
        expect(fundAfterConcurrent!.balanceMinor, BigInt.from(330000));
      } finally {
        await cleanUp();
      }
    },
  );
}
