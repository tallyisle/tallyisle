import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/deposit/fixed_deposit_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/features/common/catalog_icons.dart';
import 'package:tallyisle/features/common/tally_account_picker.dart';
import 'package:tallyisle/features/common/tally_form_fields.dart';
import 'package:tallyisle/features/deposit/fixed_deposit_editor_page.dart';
import 'package:tallyisle/features/deposit/fixed_deposit_page.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Widget buildApp(Widget child, AppDatabase db) => ProviderScope(
    retry: (_, _) => null,
    overrides: [databaseProvider.overrideWith((ref) async => db)],
    child: MaterialApp(home: child),
  );

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets(
    'FixedDepositPage: create deposit with auto-calculated interest, header update, and initialAssetId filter',
    (tester) async {
      final nowMs = DateTime(2026, 6, 1, 10, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final ledger = LedgerService(db);
      final depService = FixedDepositService(db);

      late int cardA;
      await tester.runAsync(() async {
        cardA = await ledger.createAsset(
          commandId: 'mk-card-a',
          name: '招商银行储蓄卡',
          initial: Money.parse('20000.00'),
        );
        final cardB = await ledger.createAsset(
          commandId: 'mk-card-b',
          name: '建设银行定存卡',
          initial: Money.parse('5000.00'),
        );

        // Pre-create one deposit on cardB to verify initialAssetId filtering
        await depService.createDeposit(
          commandId: 'pre-b',
          draft: FixedDepositDraft(
            targetAssetId: cardB,
            principal: Money.parse('5000.00'),
            annualRate: percentToAnnualRate('2.0'),
            periodUnit: DepositPeriodUnit.year,
            periodCount: 1,
            depositDate: DateTime(2026, 5, 1).millisecondsSinceEpoch,
          ),
        );
      });

      await tester.pumpWidget(
        buildApp(FixedDepositPage(initialAssetId: cardA), db),
      );
      await settle(tester);

      // Filtered to cardA initially -> empty!
      expect(find.byKey(const Key('fixed_deposit_page')), findsOneWidget);
      expect(find.text('暂无定期存款记录'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('deposit_total_principal')))
            .data,
        '¥0.00',
      );

      // Tap FAB to create a 6-month deposit on cardA: 10000.00 @ 2.4% -> 120.00
      await tester.tap(find.byKey(const Key('add_deposit_fab')));
      await settle(tester);

      expect(
        find.byKey(const Key('fixed_deposit_editor_page')),
        findsOneWidget,
      );
      // Explicit initialAssetId preselects host asset with AssetIconAvatar, while dates start empty
      final hostFieldFinder = find.byKey(
        const Key('deposit_host_asset_dropdown'),
      );
      expect(
        tester.widget<TallyAccountSelectField>(hostFieldFinder).value,
        cardA,
      );
      expect(
        find.descendant(
          of: hostFieldFinder,
          matching: find.byType(AssetIconAvatar),
        ),
        findsOneWidget,
      );
      final depositDateFinder = find.byKey(const Key('deposit_date_tile'));
      final dueDateFinder = find.byKey(const Key('deposit_due_date_tile'));
      expect(
        tester.widget<TallyDateFormField>(depositDateFinder).valueText,
        isNull,
      );
      expect(
        tester.widget<TallyDateFormField>(dueDateFinder).valueText,
        isNull,
      );
      expect(find.text('请选择存入日期'), findsOneWidget);
      expect(find.text('选择存入日期后自动推算'), findsOneWidget);
      expect(find.byIcon(Icons.event), findsNothing);
      expect(find.byIcon(Icons.event_available), findsNothing);

      await tester.enterText(
        find.byKey(const Key('deposit_principal_input')),
        '10000.00',
      );
      await tester.enterText(
        find.byKey(const Key('deposit_rate_input')),
        '2.4',
      );
      await tester.enterText(
        find.byKey(const Key('deposit_period_count_input')),
        '6',
      );
      await tester.ensureVisible(find.text('按月'));
      await tester.tap(find.text('按月'));
      await settle(tester);

      // Verify auto-calculated expected income == 120.00 (docs/modules/fixed-deposit.md R2)!
      final expectedField = tester.widget<TextField>(
        find.byKey(const Key('deposit_expected_income_input')),
      );
      expect(expectedField.controller!.text, '120.00');

      // Saving before picking deposit date validates '请选择存入日期'
      await tester.tap(find.byKey(const Key('deposit_save_button')));
      await settle(tester);
      await tester.ensureVisible(find.byKey(const Key('deposit_editor_error')));
      await settle(tester);
      expect(
        tester.widget<Text>(find.byKey(const Key('deposit_editor_error'))).data,
        '请选择存入日期',
      );

      // Picking deposit date (2026-06-01) auto-derives 6-month due date (2026-12-01)
      await tester.ensureVisible(depositDateFinder);
      await settle(tester);
      await tester.tap(depositDateFinder);
      await settle(tester);
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);
      expect(
        tester.widget<TallyDateFormField>(depositDateFinder).valueText,
        '2026-06-01',
      );
      expect(
        tester.widget<TallyDateFormField>(dueDateFinder).valueText,
        '2026-12-01',
      );

      await tester.ensureVisible(find.byKey(const Key('deposit_remark_input')));
      await tester.enterText(
        find.byKey(const Key('deposit_remark_input')),
        '半年定存',
      );
      await tester.tap(find.byKey(const Key('deposit_save_button')));
      await settle(tester);

      // Back on FixedDepositPage (filtered to cardA): 10000.00 principal, 120.00 pending!
      expect(find.byKey(const Key('fixed_deposit_page')), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('deposit_total_principal')))
            .data,
        '¥10000.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('deposit_pending_income')))
            .data,
        '¥120.00',
      );
      expect(find.textContaining('半年定存'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'FixedDepositPage: lazy auto-settlement on entry, settled remark sync, chip navigation & delete',
    (tester) async {
      final nowMs = DateTime(2026, 6, 1, 12, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final ledger = LedgerService(db);
      final depService = FixedDepositService(db);

      late int hostId;
      await tester.runAsync(() async {
        hostId = await ledger.createAsset(
          commandId: 'mk-host',
          name: '工商银行定存卡',
          initial: Money.parse('10000.00'),
        );

        // Create a past-due deposit (due 2026-05-01 <= 2026-06-01): 10000 @ 3.0% 1yr -> 300.00
        await depService.createDeposit(
          commandId: 'mk-due-dep',
          draft: FixedDepositDraft(
            targetAssetId: hostId,
            principal: Money.parse('10000.00'),
            annualRate: percentToAnnualRate('3.0'),
            periodUnit: DepositPeriodUnit.year,
            periodCount: 1,
            depositDate: DateTime(2025, 5, 1).millisecondsSinceEpoch,
            remark: '到期测试',
          ),
        );
      });

      // Opening FixedDepositPage lazily settles the due deposit!
      await tester.pumpWidget(buildApp(const FixedDepositPage(), db));
      await settle(tester);

      expect(find.text('已结束'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('deposit_settled_income')))
            .data,
        '¥300.00',
      );

      // Edit settled deposit remark -> syncs to linked income record (docs/modules/fixed-deposit.md R4, R6)
      await tester.tap(find.byKey(Key('deposit_edit_${hostId}_0')));
      await settle(tester);
      expect(find.text('编辑定存备注'), findsOneWidget);

      await tester.ensureVisible(find.byKey(const Key('deposit_remark_input')));
      await tester.enterText(
        find.byKey(const Key('deposit_remark_input')),
        '已结清改备注',
      );
      await tester.tap(find.byKey(const Key('deposit_save_button')));
      await settle(tester);

      expect(find.textContaining('已结清改备注'), findsOneWidget);
      late List<LedgerRecord> records;
      await tester.runAsync(() async {
        records = await db.select(db.records).get();
      });
      expect(records.single.remark, '定期存款收益：已结清改备注');

      // Tap settled income chip while record is alive -> opens RecordDetailPage (with delete hidden per P1-6)!
      await tester.tap(find.byKey(Key('deposit_income_chip_${hostId}_0')));
      await settle(tester);
      expect(find.text('账单详情'), findsOneWidget);
      expect(find.byKey(const Key('delete')), findsNothing);
      await tester.tap(find.byType(BackButton));
      await settle(tester);

      // P1-6: Direct LedgerService.deleteRecord is blocked; simulate legacy missing row to verify chip fallback
      Failure? deleteBlocked;
      await tester.runAsync(() async {
        try {
          await ledger.deleteRecord(
            commandId: 'del-inc-bill',
            recordId: records.single.recordId,
          );
        } on Failure catch (f) {
          deleteBlocked = f;
        }
        await db.transaction(() async {
          await (db.delete(
            db.records,
          )..where((t) => t.recordId.equals(records.single.recordId))).go();
          await (db.update(db.assets)..where((t) => t.id.equals(hostId))).write(
            AssetsCompanion(
              balanceMinor: Value(Money.parse('10000.00').storageMinor),
            ),
          );
        });
      });
      expect(deleteBlocked, isNotNull);
      await settle(tester);

      await tester.tap(find.byKey(Key('deposit_income_chip_${hostId}_0')));
      await settle(tester);
      expect(find.text('账单已不存在'), findsOneWidget);

      // Delete the deposit via confirmation dialog -> clean empty state & no double deduction!
      await tester.tap(find.byKey(Key('deposit_delete_${hostId}_0')));
      await settle(tester);
      await tester.tap(find.text('删除'));
      await settle(tester);

      expect(find.text('暂无定期存款记录'), findsOneWidget);
      late Asset finalHost;
      await tester.runAsync(() async {
        finalHost = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(hostId))).getSingle();
      });
      expect(finalHost.balanceMinor, Money.parse('10000.00').storageMinor);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'FixedDepositEditorPage: opens existing USD deposit with cold streams and disabled currency without crash',
    (tester) async {
      final nowMs = DateTime(2026, 6, 1, 10, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final ledger = LedgerService(db);
      final depService = FixedDepositService(db);

      late int usdHostId;
      await tester.runAsync(() async {
        await db
            .into(db.currencies)
            .insertOnConflictUpdate(
              CurrenciesCompanion.insert(
                code: 'USD',
                name: '美元',
                symbol: r'$',
                rateToAnchor: '0.13',
                anchorCode: 'CNY',
                enable: const Value(true),
              ),
            );
        usdHostId = await ledger.createAsset(
          commandId: 'mk-usd-host',
          name: '中行外币账户',
          initial: Money.parse('1000.00', currency: 'USD'),
          currency: 'USD',
        );
        await depService.createDeposit(
          commandId: 'mk-usd-dep',
          draft: FixedDepositDraft(
            targetAssetId: usdHostId,
            principal: Money.parse('500.00', currency: 'USD'),
            annualRate: percentToAnnualRate('4.5'),
            periodUnit: DepositPeriodUnit.year,
            periodCount: 1,
            depositDate: DateTime(2026, 5, 1).millisecondsSinceEpoch,
            currency: 'USD',
          ),
        );
        // Disable USD afterwards to verify fallback item prevents DropdownButton crash.
        await (db.update(db.currencies)..where((t) => t.code.equals('USD')))
            .write(const CurrenciesCompanion(enable: Value(false)));
      });

      // Open FixedDepositEditorPage directly (cold streams!).
      await tester.pumpWidget(
        buildApp(
          FixedDepositEditorPage(assetId: usdHostId, depositIndex: 0),
          db,
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      await settle(tester);
      expect(tester.takeException(), isNull);

      final currencyDropdown = tester.widget<TallySelectField<String>>(
        find.byKey(const Key('deposit_currency_dropdown')),
      );
      expect(currencyDropdown.value, 'USD');
      expect(find.text('美元（USD）'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'Controlled dropdowns: selecting fromAsset=cardB then switching hostAsset=cardB and hiding filtered account do not crash',
    (tester) async {
      final nowMs = DateTime(2026, 6, 1, 10, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final ledger = LedgerService(db);

      late int cardA;
      late int cardB;
      await tester.runAsync(() async {
        cardA = await ledger.createAsset(
          commandId: 'mk-a',
          name: '招商银行卡A',
          initial: Money.parse('10000.00'),
        );
        cardB = await ledger.createAsset(
          commandId: 'mk-b',
          name: '建设银行卡B',
          initial: Money.parse('8000.00'),
        );
      });

      // 0. Global create (no initialAssetId) leaves host & from accounts unselected with zero icons
      await tester.pumpWidget(buildApp(const FixedDepositEditorPage(), db));
      await settle(tester);
      final globalHostFinder = find.byKey(
        const Key('deposit_host_asset_dropdown'),
      );
      final globalFromFinder = find.byKey(
        const Key('deposit_from_asset_dropdown'),
      );
      expect(
        tester.widget<TallyAccountSelectField>(globalHostFinder).value,
        isNull,
      );
      expect(find.text('请选择定存宿主账户'), findsOneWidget);
      expect(
        find.descendant(
          of: globalHostFinder,
          matching: find.byType(AssetIconAvatar),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: globalHostFinder,
          matching: find.byIcon(Icons.account_balance_wallet_outlined),
        ),
        findsNothing,
      );
      expect(
        tester.widget<TallyAccountSelectField>(globalFromFinder).value,
        isNull,
      );
      await tester.tap(find.byKey(const Key('deposit_save_button')));
      await settle(tester);
      await tester.ensureVisible(find.byKey(const Key('deposit_editor_error')));
      await settle(tester);
      expect(
        tester.widget<Text>(find.byKey(const Key('deposit_editor_error'))).data,
        '请选择定存宿主账户',
      );

      await tester.pumpWidget(
        buildApp(FixedDepositPage(initialAssetId: cardA), db),
      );
      await settle(tester);

      await tester.tap(find.byKey(const Key('add_deposit_fab')));
      await settle(tester);

      // 1. Select fromAsset = cardB
      final fromFinder = find.byKey(const Key('deposit_from_asset_dropdown'));
      await tester.ensureVisible(fromFinder);
      await tester.tap(fromFinder);
      await settle(tester);
      await tester.tap(find.text('建设银行卡B').last);
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(tester.widget<TallyAccountSelectField>(fromFinder).value, cardB);
      expect(
        find.descendant(of: fromFinder, matching: find.byType(AssetIconAvatar)),
        findsOneWidget,
      );

      // 2. Switch hostAsset to cardB -> fromAsset must cleanly reset to null without assertion crash!
      final hostFinder = find.byKey(const Key('deposit_host_asset_dropdown'));
      await tester.ensureVisible(hostFinder);
      await tester.tap(hostFinder);
      await settle(tester);
      await tester.tap(find.text('建设银行卡B').last);
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(tester.widget<TallyAccountSelectField>(hostFinder).value, cardB);
      expect(tester.widget<TallyAccountSelectField>(fromFinder).value, isNull);

      // Pop back to FixedDepositPage(initialAssetId: cardA)
      await tester.tap(find.byType(BackButton));
      await settle(tester);

      // 3. Hide cardA while FixedDepositPage is filtering on cardA -> deposit_asset_filter falls back to noRef cleanly!
      await tester.runAsync(() async {
        await (db.update(db.assets)..where((t) => t.id.equals(cardA))).write(
          const AssetsCompanion(status: Value(AssetStatus.hidden)),
        );
      });
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(
        tester
            .widget<TallySelectField<int>>(
              find.byKey(const Key('deposit_asset_filter')),
            )
            .value,
        noRef,
      );

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'Auto-rollover UI: selector in editor (360dp narrow-safe), settled parent + spawned running child cards, settled lock & child edit/delete',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      var nowMs = DateTime(2026, 6, 1, 10, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final ledger = LedgerService(db);

      late int hostId;
      await tester.runAsync(() async {
        hostId = await ledger.createAsset(
          commandId: 'mk-ro-host',
          name: '招行自动转存卡',
          initial: Money.parse('10000.00'),
        );
      });

      await tester.pumpWidget(
        buildApp(FixedDepositPage(initialAssetId: hostId), db),
      );
      await settle(tester);

      // 1. Open create editor, select 本息续存 in SegmentedButton
      await tester.tap(find.byKey(const Key('add_deposit_fab')));
      await settle(tester);
      expect(tester.takeException(), isNull);

      final rolloverSelectorFinder = find.byKey(
        const Key('deposit_rollover_mode_selector'),
      );
      await tester.ensureVisible(rolloverSelectorFinder);
      await settle(tester);
      expect(find.text('到期自动转存'), findsOneWidget);
      expect(
        tester
            .widget<SegmentedButton<int>>(rolloverSelectorFinder)
            .selected
            .single,
        FixedDepositRolloverMode.none,
      );

      await tester.tap(find.text('本息续存'));
      await settle(tester);
      expect(
        tester
            .widget<SegmentedButton<int>>(rolloverSelectorFinder)
            .selected
            .single,
        FixedDepositRolloverMode.principalAndInterest,
      );

      // Fill 10000.00 @ 2.4% for 6 months from 2026-06-01 (due 2026-12-01, expected 120.00)
      await tester.ensureVisible(
        find.byKey(const Key('deposit_principal_input')),
      );
      await tester.enterText(
        find.byKey(const Key('deposit_principal_input')),
        '10000.00',
      );
      await tester.enterText(
        find.byKey(const Key('deposit_rate_input')),
        '2.4',
      );
      await tester.enterText(
        find.byKey(const Key('deposit_period_count_input')),
        '6',
      );
      await tester.ensureVisible(find.text('按月'));
      await tester.tap(find.text('按月'));
      await settle(tester);

      final depositDateFinder = find.byKey(const Key('deposit_date_tile'));
      await tester.ensureVisible(depositDateFinder);
      await tester.tap(depositDateFinder);
      await settle(tester);
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);

      await tester.tap(find.byKey(const Key('deposit_save_button')));
      await settle(tester);
      expect(tester.takeException(), isNull);

      // Running card shows '本息续存' in period info line
      expect(find.textContaining('存期 6个月 · 本息续存 ·'), findsOneWidget);

      // 2. Advance clock past maturity (2026-12-05) and tap refresh/settle button
      nowMs = DateTime(2026, 12, 5, 10, 0).millisecondsSinceEpoch;
      await tester.tap(find.byKey(const Key('deposit_refresh_button')));
      await settle(tester);

      // Spawned child (index 1, running, ¥10120.00, 本息续存) + settled parent (index 0, 已结束, 已本息转存)
      expect(find.text('进行中'), findsOneWidget);
      expect(find.text('已结束'), findsOneWidget);
      expect(find.text('本金 ¥10120.00'), findsOneWidget);
      expect(find.textContaining('存期 6个月 · 本息续存 ·'), findsOneWidget);
      expect(find.textContaining('存期 6个月 · 已本息转存 ·'), findsOneWidget);

      // Header summary: running principal 10120.00, settled income 120.00
      expect(
        tester
            .widget<Text>(find.byKey(const Key('deposit_total_principal')))
            .data,
        '¥10120.00',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('deposit_settled_income')))
            .data,
        '¥120.00',
      );

      // 3. Settled parent (index 0) disables rollover selector
      final parentEditFinder = find.byKey(Key('deposit_edit_${hostId}_0'));
      await tester.ensureVisible(parentEditFinder);
      await tester.tap(parentEditFinder);
      await settle(tester);
      expect(find.text('编辑定存备注'), findsOneWidget);
      expect(
        tester
            .widget<SegmentedButton<int>>(
              find.byKey(const Key('deposit_rollover_mode_selector')),
            )
            .onSelectionChanged,
        isNull,
      );
      await tester.tap(find.byType(BackButton));
      await settle(tester);

      // 4. Running rollover child (index 1) allows switching rolloverMode to '本金续存' -> '不续存'
      final childEditFinder = find.byKey(Key('deposit_edit_${hostId}_1'));
      await tester.ensureVisible(childEditFinder);
      await tester.tap(childEditFinder);
      await settle(tester);
      expect(find.text('编辑定期存款'), findsOneWidget);
      await tester.ensureVisible(rolloverSelectorFinder);
      await tester.tap(find.text('不续存'));
      await settle(tester);
      await tester.tap(find.byKey(const Key('deposit_save_button')));
      await settle(tester);

      // Running child no longer shows '本息续存', while settled parent still shows '已本息转存'
      expect(find.textContaining('存期 6个月 · 本息续存 ·'), findsNothing);
      expect(find.textContaining('存期 6个月 · 已本息转存 ·'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(() => db.close());
    },
  );

  testWidgets(
    'FixedDepositEditorPage: tapping Save from scroll offset 0 pins error in TallyEditorBottomBar, marks fields with errorText, auto-scrolls off-screen field, and clears on edit',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final nowMs = DateTime(2026, 6, 1, 10, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final ledger = LedgerService(db);

      await tester.runAsync(() async {
        await ledger.createAsset(
          commandId: 'mk-err-host',
          name: '招商银行储蓄卡',
          initial: Money.parse('20000.00'),
        );
      });

      await tester.pumpWidget(buildApp(const FixedDepositEditorPage(), db));
      await settle(tester);

      final scrollableState = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byKey(const Key('fixed_deposit_editor_page')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(scrollableState.position.pixels, 0.0);

      // 1. Tap Save at scroll offset 0 with empty required fields -> error pinned in TallyEditorBottomBar immediately on-screen
      await tester.tap(find.byKey(const Key('deposit_save_button')));
      await settle(tester);

      final bottomBarFinder = find.byType(TallyEditorBottomBar);
      final errorFinder = find.byKey(const Key('deposit_editor_error'));
      final saveBtnFinder = find.byKey(const Key('deposit_save_button'));
      expect(bottomBarFinder, findsOneWidget);
      expect(
        find.descendant(of: bottomBarFinder, matching: errorFinder),
        findsOneWidget,
      );
      expect(tester.widget<Text>(errorFinder).data, '请选择定存宿主账户');

      final errorRect = tester.getRect(errorFinder);
      final saveRect = tester.getRect(saveBtnFinder);
      expect(errorRect.top, greaterThanOrEqualTo(0));
      expect(errorRect.bottom, lessThanOrEqualTo(saveRect.top));
      expect(saveRect.bottom, lessThanOrEqualTo(640));

      // Missing fields are marked inline with errorText
      final hostFinder = find.byKey(const Key('deposit_host_asset_dropdown'));
      final principalFinder = find.byKey(const Key('deposit_principal_input'));
      final depositDateFinder = find.byKey(const Key('deposit_date_tile'));
      expect(
        tester.widget<TallyAccountSelectField>(hostFinder).errorText,
        isNotEmpty,
      );
      expect(
        tester.widget<TextField>(principalFinder).decoration?.errorText,
        isNotEmpty,
      );
      expect(
        tester.widget<TallyDateFormField>(depositDateFinder).errorText,
        isNotEmpty,
      );

      // Selecting host account immediately clears host errorText and pinned banner
      await tester.tap(hostFinder);
      await settle(tester);
      await tester.tap(find.text('招商银行储蓄卡').last);
      await settle(tester);
      expect(
        tester.widget<TallyAccountSelectField>(hostFinder).errorText,
        isNull,
      );
      expect(errorFinder, findsNothing);

      // Entering principal clears principal errorText
      await tester.enterText(principalFinder, '10000.00');
      await settle(tester);
      expect(
        tester.widget<TextField>(principalFinder).decoration?.errorText,
        isNull,
      );

      // 2. Ensure scroll offset is back at 0 while deposit_date_tile is off-screen below fold, then tap Save
      scrollableState.position.jumpTo(0.0);
      await tester.pump();
      expect(scrollableState.position.pixels, 0.0);
      final bottomBarTopBefore = tester.getRect(bottomBarFinder).top;
      expect(
        tester.getRect(depositDateFinder).bottom,
        greaterThan(bottomBarTopBefore),
      );

      await tester.tap(saveBtnFinder);
      await settle(tester);

      // Pinned banner shows '请选择存入日期', date field has errorText, and scrollToFirstFormError scrolled it into view!
      expect(
        find.descendant(of: bottomBarFinder, matching: errorFinder),
        findsOneWidget,
      );
      expect(tester.widget<Text>(errorFinder).data, '请选择存入日期');
      expect(
        tester.widget<TallyDateFormField>(depositDateFinder).errorText,
        isNotEmpty,
      );
      expect(scrollableState.position.pixels, greaterThan(0.0));
      final dateRectAfter = tester.getRect(depositDateFinder);
      final bottomBarTopAfter = tester.getRect(bottomBarFinder).top;
      expect(dateRectAfter.top, greaterThanOrEqualTo(0));
      expect(dateRectAfter.bottom, lessThanOrEqualTo(bottomBarTopAfter));

      // Picking deposit date clears date errorText and pinned banner
      await tester.tap(depositDateFinder);
      await settle(tester);
      await tester.tap(find.byKey(const Key('datetime-confirm-btn')));
      await settle(tester);
      expect(
        tester.widget<TallyDateFormField>(depositDateFinder).errorText,
        isNull,
      );
      expect(errorFinder, findsNothing);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(() => db.close());
    },
  );
}
