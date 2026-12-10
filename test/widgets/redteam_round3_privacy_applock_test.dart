import 'dart:async' show Completer, StreamController, unawaited;
import 'dart:convert';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/installment/installment_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/savings/savings_service.dart';
import 'package:tallyisle/data/settings/app_lock_service.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart' show CreditInfo;
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_lock_rules.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/cloud_sync_merge_rules.dart';
import 'package:tallyisle/domain/rules/cloud_sync_rules.dart';
import 'package:tallyisle/domain/rules/savings_plan.dart';
import 'package:tallyisle/features/assets/asset_detail_page.dart';
import 'package:tallyisle/features/assets/assets_page.dart';
import 'package:tallyisle/features/automation/automation_providers.dart';
import 'package:tallyisle/features/automation/voice_record_sheet.dart';
import 'package:tallyisle/features/backup/backup_page.dart'
    show showCloudSyncConflictResolutionDialog;
import 'package:tallyisle/features/backup/post_restore_refresh.dart';
import 'package:tallyisle/features/installment/installment_detail_page.dart';
import 'package:tallyisle/features/receipt/record_receipt_dialog.dart';
import 'package:tallyisle/features/reminder/reminder_providers.dart';
import 'package:tallyisle/features/savings/savings_detail_page.dart';
import 'package:tallyisle/features/savings/savings_page.dart';
import 'package:tallyisle/features/security/app_lock_providers.dart';
import 'package:tallyisle/features/settings/data_health_page.dart';
import 'package:tallyisle/features/stats/asset_trend_page.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';
import 'package:tallyisle/platform/biometrics.dart';
import 'package:tallyisle/platform/files.dart' show Capability, CapabilityState;
import 'package:tallyisle/platform/notifications.dart';
import 'package:tallyisle/platform/speech_bridge.dart';

final class _FakeBiometricAuthenticator implements BiometricAuthenticator {
  _FakeBiometricAuthenticator({this.authGate});

  final Completer<BiometricAuthResult>? authGate;

  @override
  Capability get capability =>
      const Capability(CapabilityState.available, 'ok');

  @override
  Future<BiometricAvailability> checkAvailability() async =>
      const BiometricAvailability(
        status: BiometricAvailabilityStatus.available,
        reason: 'ok',
        deviceSecure: true,
      );

  @override
  Future<BiometricAuthResult> authenticate({
    String? title,
    String? subtitle,
    String? negativeButtonText,
  }) async {
    if (authGate != null) {
      return authGate!.future;
    }
    return const BiometricAuthResult(
      outcome: BiometricAuthOutcome.authenticated,
      message: 'ok',
    );
  }

  @override
  Future<void> cancelAuthentication() async {}
}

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

  List<String> allRenderedTexts(WidgetTester tester) => <String>[
    for (final w in tester.widgetList<Text>(find.byType(Text)))
      if (w.data != null) w.data!,
    for (final w in tester.widgetList<EditableText>(find.byType(EditableText)))
      w.controller.text,
  ];

  test(
    '[P0-04, P1-08 & P2-05] AppLock blocks widget snapshot push across direct sync, AutoBill afterChange, and invalidateAllAfterDatabaseReplace while locked, syncs AutoBill native config on DB replace, and auto-flushes deferred widget sync upon unlock',
    () async {
      final nowMs = DateTime(2026, 10, 1, 10, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      addTearDown(db.close);

      final widgetBridge = InMemoryAppWidgetBridge();
      final autoBillBridge = InMemoryAutoBillBridge();

      await db.select(db.accountBooks).get();
      final lockSvc = AppLockService(db);
      await lockSvc.enableAppLock(commandId: 'setup-pin-p108', pin: '246810');
      await LedgerService(db).saveRecord(
        commandId: 'mk-secret-exp',
        draft: RecordDraft(
          bookId: defaultBookId,
          type: RecordType.expense,
          money: Money.parse('9876.54'),
          recordTime: nowMs,
          categoryId: 1,
          remark: '锁屏期间私密大额消费',
        ),
      );

      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          databaseProvider.overrideWith((ref) async => db),
          appWidgetBridgeProvider.overrideWithValue(widgetBridge),
          autoBillBridgeProvider.overrideWithValue(autoBillBridge),
          reminderSchedulerProvider.overrideWithValue(
            InMemoryReminderScheduler(),
          ),
        ],
      );
      addTearDown(container.dispose);

      final cfgSub = container.listen(appLockConfigProvider, (_, _) {});
      addTearDown(cfgSub.close);
      await container.read(appLockConfigProvider.future);

      // Ensure AppLock is actively LOCKED (`isLocked == true`)!
      container.read(appLockSessionProvider.notifier).lockNow();
      expect(container.read(appLockSessionProvider).isLocked, isTrue);

      final widgetSvc = await container.read(
        widgetSnapshotServiceProvider.future,
      );
      final autoBillSvc = await container.read(autoBillServiceProvider.future);
      autoBillBridge.lastSyncedConfig = null;
      expect(widgetBridge.snapshotHistory, isEmpty);

      // 1) Direct syncToPlatform & AutoBill afterChange while locked -> 0 platform pushes, deferred flag set!
      await widgetSvc.syncToPlatform();
      await autoBillSvc.ingestPaymentText(
        commandId: 'locked-ingest-draft',
        rawText: '微信支付收款 12.34 元',
      );
      expect(widgetBridge.snapshotHistory, isEmpty);
      expect(widgetSvc.hasPendingDeferredSync, isTrue);

      // 2) Full DB-replace refresh while locked (simulating cloud sync pull/merge on lock screen)
      // -> STILL 0 widget pushes, AND AutoBill native config IS refreshed ([P2-05])!
      await invalidateAllAfterDatabaseReplaceForContainer(
        container,
        syncPlatformWidgets: true,
      );

      expect(widgetBridge.snapshotHistory, isEmpty);
      expect(autoBillBridge.lastSyncedConfig, isNotNull);

      // 3) Unlock AppLock with valid PIN -> deferred widget snapshot flushes automatically once!
      final unlockRes = await container
          .read(appLockSessionProvider.notifier)
          .unlockWithPin('246810');
      expect(unlockRes.matched, isTrue);
      for (var i = 0; i < 25 && widgetBridge.snapshotHistory.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }

      expect(container.read(appLockSessionProvider).isLocked, isFalse);
      expect(widgetBridge.snapshotHistory, hasLength(1));
      expect(
        widgetBridge.snapshotHistory.single.expenseMinor,
        BigInt.from(987654),
      );
    },
  );

  testWidgets(
    '[P1-09.1..3, P1-09.5..6 & P2-09] Full-site UI privacy closures (shared-limit peer, *** repay no-prefill, DataHealthPage, AssetTrend single picker hidden, Savings historical check-in, Backup conflict dialog) & RecordReceiptDialog transfer fee',
    (tester) async {
      final nowMs = DateTime(2026, 10, 12, 14, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);

      late int masterCardId;
      late int subCardId;
      late int hiddenVaultId;
      late int maskedBankId;
      late int normalCashId;
      late int savingsPlanId;
      late String feeTransferId;

      await tester.runAsync(() async {
        await db.select(db.accountBooks).get();
        final ledger = LedgerService(db);
        final savingsSvc = SavingsService(db);

        // Master credit card (`***` in hiddenAmountAssetIds, limit 50,000.00, debt -1,234.56)
        masterCardId = await ledger.createAsset(
          commandId: 'mk-master-cc',
          name: '主卡白金',
          type: AssetType.credit,
          subType: 0,
          initial: Money.parse('-1234.56'),
          limit: Money.parse('50000.00'),
          creditInfo:
              (CreditInfo()
                    ..billDay = 5
                    ..repaymentDay = 25)
                  .encode(),
        );
        // Supplementary card sharing masterCardId's limit (NOT in hiddenAmountAssetIds!)
        subCardId = await ledger.createAsset(
          commandId: 'mk-sub-cc',
          name: '附属金卡',
          type: AssetType.credit,
          subType: 0,
          initial: Money.parse('-200.00'),
          limit: Money.parse('10000.00'),
          creditInfo:
              (CreditInfo()
                    ..sharedLimitAssetId = masterCardId
                    ..billDay = 5
                    ..repaymentDay = 25)
                  .encode(),
        );
        // Hidden archive vault (`AssetStatus.hidden`, NOT in hiddenAmountAssetIds, balance 77,654.32)
        hiddenVaultId = await ledger.createAsset(
          commandId: 'mk-hidden-vault',
          name: '归档私房钱',
          initial: Money.parse('77654.32'),
        );
        await ledger.setAssetStatus(
          commandId: 'hide-vault',
          assetId: hiddenVaultId,
          status: AssetStatus.hidden,
        );
        // Masked bank card (`***`) used for historical savings check-in, then unbound from plan!
        maskedBankId = await ledger.createAsset(
          commandId: 'mk-masked-bank',
          name: '工资私密卡',
          initial: Money.parse('90000.00'),
        );
        normalCashId = await ledger.createAsset(
          commandId: 'mk-normal-cash',
          name: '日常现金',
          initial: Money.parse('500.00'),
        );

        savingsPlanId = await savingsSvc.savePlan(
          commandId: 'mk-sav-ui',
          draft: SavingsPlanDraft(
            name: '神秘存钱罐',
            planType: SavingsPlanType.free,
            cycleType: SavingsCycleType.free,
            startDateMs: nowMs,
            customPlanMoneyMinor: BigInt.from(8000000),
            fromAssetId: maskedBankId,
            toAssetId: normalCashId,
            bookId: defaultBookId,
          ),
        );
        await savingsSvc.checkIn(
          commandId: 'chk-sav-ui',
          planId: savingsPlanId,
          amountMinor: BigInt.from(6543210),
          recordDateMs: nowMs,
          fromAssetId: maskedBankId,
          toAssetId: normalCashId,
        );
        // Unbind `fromAssetId` on the plan so only `money_save_plan_record` links `maskedBankId`!
        await (db.update(db.moneySavePlans)
              ..where((t) => t.id.equals(savingsPlanId)))
            .write(const MoneySavePlansCompanion(fromAssetId: Value(noRef)));

        // Transfer with fee (`type = 12`) for `[P2-09]` RecordReceiptDialog
        feeTransferId = await ledger.saveRecord(
          commandId: 'mk-tr-fee-ui',
          draft: RecordDraft(
            bookId: defaultBookId,
            type: RecordType.transfer,
            money: Money.parse('100.00'),
            fee: Money.parse('3.50'),
            feeFromTarget: false,
            recordTime: nowMs,
            fromAssetId: normalCashId,
            toAssetId: subCardId,
            remark: '带手续费还款',
          ),
        );

        // Persist `hiddenAmountAssetIds = {masterCardId, maskedBankId}` (hideAssetMoney = false!)
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              Preference(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs.defaults
                    .copyWith(
                      hiddenAmountAssetIds: <int>{masterCardId, maskedBankId},
                    )
                    .encode(),
              ),
            );
      });

      final speechBridge = InMemorySpeechBridge();

      Widget wrap(Widget child) => ProviderScope(
        overrides: [
          databaseProvider.overrideWith((ref) async => db),
          reminderSchedulerProvider.overrideWithValue(
            InMemoryReminderScheduler(),
          ),
          speechBridgeProvider.overrideWithValue(speechBridge),
        ],
        child: MaterialApp(home: child),
      );

      // ① `AssetDetailPage` on `subCardId`: master's 50,000.00 shared limit MUST be hidden!
      await tester.pumpWidget(wrap(AssetDetailPage(assetId: subCardId)));
      await settle(tester);
      final subCardTexts = allRenderedTexts(tester).join('\n');
      expect(subCardTexts.contains('50000'), isFalse);
      expect(subCardTexts.contains('50,000'), isFalse);

      // ① `AssetDetailPage` on `masterCardId` (`***`): tapping '去还款' MUST NOT prefill '1234.56'!
      await tester.pumpWidget(wrap(AssetDetailPage(assetId: masterCardId)));
      await settle(tester);
      final repayBtn = find.text('去还款');
      if (repayBtn.evaluate().isNotEmpty) {
        await tester.tap(repayBtn.first);
        await settle(tester);
        final editorTexts = allRenderedTexts(tester).join('\n');
        expect(editorTexts.contains('1234.56'), isFalse);
      }

      // ② `DataHealthPage`: masks `***` masterCardId (`1234.56` / `50000`) & `hidden` vault (`77654.32`)!
      await tester.pumpWidget(wrap(const DataHealthPage()));
      await settle(tester);
      final healthTexts = allRenderedTexts(tester).join('\n');
      expect(healthTexts.contains('50000'), isFalse);
      expect(healthTexts.contains('1234.56'), isFalse);
      expect(healthTexts.contains('77654'), isFalse);

      // ③ `AssetTrendPage`: single-account picker masks `AssetStatus.hidden` vault (`77654.32`)!
      await tester.pumpWidget(wrap(const AssetTrendPage()));
      await settle(tester);
      final scopeBtn = find.byKey(const Key('trend-filter-button'));
      expect(scopeBtn, findsOneWidget);
      await tester.tap(scopeBtn);
      await settle(tester);
      final pickerTexts = allRenderedTexts(tester).join('\n');
      expect(pickerTexts.contains('归档私房钱'), isTrue);
      expect(pickerTexts.contains('77654'), isFalse);
      Navigator.of(tester.element(find.text('单个账户'))).pop();
      await settle(tester);

      // ⑤ `SavingsPage` & `SavingsDetailPage`: masks unbound plan via historical check-in account!
      await tester.pumpWidget(wrap(const SavingsPage()));
      await settle(tester);
      expect(allRenderedTexts(tester).join('\n').contains('65432'), isFalse);

      await tester.pumpWidget(wrap(SavingsDetailPage(planId: savingsPlanId)));
      await settle(tester);
      expect(allRenderedTexts(tester).join('\n').contains('65432'), isFalse);

      // ⑥ `showCloudSyncConflictResolutionDialog`: masks `***` & `hidden` sample bills while keeping visible bill!
      final cmp = SyncConflictComparison(
        localDeviceName: '本机',
        remoteDeviceName: '云端',
        remoteRevision: 3,
        remoteUpdatedAtMs: nowMs,
        localRecordCount: 2,
        remoteRecordCount: 1,
        localAssetCount: 5,
        remoteAssetCount: 5,
        localNoteCount: 0,
        remoteNoteCount: 0,
        localOnlyRecordCount: 2,
        remoteOnlyRecordCount: 0,
        modifiedRecordCount: 0,
        localSampleBills: <SyncConflictSampleBill>[
          SyncConflictSampleBill(
            recordId: 's-masked',
            recordTime: nowMs,
            type: RecordType.balanceAdjust,
            moneyMinor: BigInt.from(88888),
            currencyCode: 'CNY',
            remark: '私密平账',
            assetId: maskedBankId,
            hasAssetMeta: true,
          ),
          SyncConflictSampleBill(
            recordId: 's-visible',
            recordTime: nowMs,
            type: RecordType.expense,
            moneyMinor: BigInt.from(2500),
            currencyCode: 'CNY',
            remark: '普通买水',
            assetId: normalCashId,
            hasAssetMeta: true,
          ),
        ],
        remoteSampleBills: const <SyncConflictSampleBill>[],
      );
      await tester.runAsync(() async {
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              Preference(
                key: prefKeyCloudSyncCursor,
                value: jsonEncode(
                  LocalSyncCursor(
                    lastSyncedRevision: 2,
                    lastConflictFileName: 'conflict_test.tally',
                    lastConflictSummaryJson: jsonEncode(cmp.toJson()),
                  ).toJson(),
                ),
              ),
            );
      });
      await tester.pumpWidget(
        wrap(
          Consumer(
            builder: (ctx, ref, _) => Scaffold(
              body: ElevatedButton(
                onPressed: () {
                  unawaited(
                    showCloudSyncConflictResolutionDialog(
                      ctx,
                      ref,
                      fallbackBackupFileName: 'conflict_test.tally',
                    ),
                  );
                },
                child: const Text('打开冲突对比'),
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      await tester.tap(find.text('打开冲突对比'));
      await settle(tester);
      final conflictTexts = allRenderedTexts(tester).join('\n');
      expect(conflictTexts.contains('888.88'), isFalse);
      expect(conflictTexts.contains('25.00'), isTrue);

      // Enable global `hideAssetMoney` -> even `25.00` is masked!
      await tester.runAsync(() async {
        final svc = AppSettingsService(db);
        final cur = await svc.getSettings();
        await svc.saveSettings(
          commandId: 'global-hide-conflict',
          settings: cur.copyWith(hideAssetMoney: true),
        );
      });
      await settle(tester);
      expect(allRenderedTexts(tester).join('\n').contains('25.00'), isFalse);

      // [P2-09]: `RecordReceiptDialog` renders transfer fee (`type = 12`)
      await tester.pumpWidget(
        ProviderScope(
          key: UniqueKey(),
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            reminderSchedulerProvider.overrideWithValue(
              InMemoryReminderScheduler(),
            ),
          ],
          child: MaterialApp(
            home: Scaffold(body: RecordReceiptDialog(recordId: feeTransferId)),
          ),
        ),
      );
      await settle(tester);
      final receiptTexts = allRenderedTexts(tester).join('\n');
      expect(receiptTexts.contains('手续费'), isTrue);
      expect(receiptTexts.contains('3.50'), isTrue);
      expect(receiptTexts.contains('转出方承担'), isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    '[P1-08] VoiceRecordSheet immediately cancels active microphone capture when app transitions to paused/hidden',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      await tester.runAsync(() async {
        await db.select(db.accountBooks).get();
      });
      final speechBridge = InMemorySpeechBridge(
        sttCapability: const SpeechSttCapability(
          supported: true,
          permissionGranted: true,
          offlineAvailable: true,
          statusLabel: '就绪',
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            speechBridgeProvider.overrideWithValue(speechBridge),
          ],
          child: MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      unawaited(showVoiceRecordSheet(ctx));
                    },
                    child: const Text('打开语音记账'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      await tester.tap(find.text('打开语音记账'));
      await settle(tester);
      await tester.tap(find.byKey(const Key('voice_record_hold_button')));
      await settle(tester);
      expect(speechBridge.isListening, isTrue);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await settle(tester);
      expect(speechBridge.isListening, isFalse);
      expect(speechBridge.cancelListeningCount, greaterThanOrEqualTo(1));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await tester.runAsync(() => db.close());
    },
  );

  testWidgets(
    '[P0-02 & P1-09.1] InstallmentDetailPage summary card reflects effectiveLiability after deleting a credited child bill, and peer card hides shared limit when primary card is AssetStatus.hidden',
    (tester) async {
      final nowMs = DateTime(2026, 6, 15, 10, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      late int instId;
      late int peerCardId;
      await tester.runAsync(() async {
        await db.select(db.accountBooks).get();
        final ledger = LedgerService(db);
        final instSvc = InstallmentService(db);
        final primaryCardId = await ledger.createAsset(
          commandId: 'mk-pri-hidden-pool',
          name: '隐藏主卡',
          type: AssetType.credit,
          subType: 0,
          initial: Money.zero(),
          limit: Money.parse('88000.00'),
          creditInfo:
              (CreditInfo()
                    ..billDay = 10
                    ..repaymentDay = 28)
                  .encode(),
        );
        peerCardId = await ledger.createAsset(
          commandId: 'mk-peer-pool',
          name: '活跃附属卡',
          type: AssetType.credit,
          subType: 0,
          initial: Money.zero(),
          limit: Money.parse('10000.00'),
          creditInfo:
              (CreditInfo()
                    ..sharedLimitAssetId = primaryCardId
                    ..billDay = 10
                    ..repaymentDay = 28)
                  .encode(),
        );
        instId = await instSvc.createInstallment(
          commandId: 'mk-inst-ui-p002',
          draft: InstallmentDraft(
            name: '笔记本分期',
            principal: Money.parse('3000.00'),
            periods: 3,
            charge: Money.zero(),
            startDateMs: DateTime(2026, 5, 10, 9).millisecondsSinceEpoch,
            assetId: peerCardId,
            bookId: defaultBookId,
            catId: 1,
            principalCounted: true,
            catchUpDueNow: true,
          ),
        );
        await instSvc.runCatchUp();
        final childRows = await db.select(db.records).get();
        // Delete period 1's posted child bill!
        final p1 = childRows.firstWhere((r) => r.installment == '$instId-1');
        await ledger.deleteRecord(
          commandId: 'del-inst-p1-ui',
          recordId: p1.recordId,
        );
        // Write-side guard rejects archiving a primary card while it still has active supplementary cards;
        // seed legacy archived primary state directly in SQLite to verify read-side privacy masking resilience.
        await expectLater(
          () => ledger.setAssetStatus(
            commandId: 'hide-pri-pool-blocked',
            assetId: primaryCardId,
            status: AssetStatus.hidden,
          ),
          throwsA(isA<Failure>()),
        );
        await (db.update(db.assets)..where((t) => t.id.equals(primaryCardId)))
            .write(const AssetsCompanion(status: Value(AssetStatus.hidden)));
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(
            home: InstallmentDetailPage(installmentId: instId),
          ),
        ),
      );
      await settle(tester);
      // Period 2 (1000.00) is alive while Period 1 (deleted) + Period 3 (unposted)
      // leave 2000.00 remaining (1/3 effective credited, NOT 2/3 / 1000.00)!
      final instTexts = allRenderedTexts(tester).join('\n');
      expect(instTexts.contains('1/3 期'), isTrue);
      expect(instTexts.contains('剩余本金: ¥2000.00'), isTrue);

      await tester.pumpWidget(
        ProviderScope(
          key: UniqueKey(),
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(home: AssetDetailPage(assetId: peerCardId)),
        ),
      );
      await settle(tester);
      final peerTexts = allRenderedTexts(tester).join('\n');
      expect(peerTexts.contains('88000.00'), isFalse);
      expect(peerTexts.contains('总额度 ***'), isTrue);

      await tester.pumpWidget(
        ProviderScope(
          key: UniqueKey(),
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: AssetsPage()),
        ),
      );
      await settle(tester);
      expect(allRenderedTexts(tester).join('\n').contains('88000'), isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await tester.runAsync(() => db.close());
    },
  );

  testWidgets(
    '[P1-08] Cold-start unlockWithPin and unlockWithBiometrics before appLockConfigProvider initial emission still notify unlock listeners and flush deferred widget sync',
    (tester) async {
      await tester.runAsync(() async {
        final nowMs = DateTime(2026, 10, 20, 9, 0).millisecondsSinceEpoch;
        final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
        try {
          await db.select(db.accountBooks).get();
          final bioAuth = _FakeBiometricAuthenticator();
          final lockSvc = AppLockService(db, authenticator: bioAuth);
          await lockSvc.enableAppLock(
            commandId: 'setup-cold-pin',
            pin: '135790',
            biometricEnabled: true,
          );
          await LedgerService(db).saveRecord(
            commandId: 'mk-cold-exp',
            draft: RecordDraft(
              bookId: defaultBookId,
              type: RecordType.expense,
              money: Money.parse('456.78'),
              recordTime: nowMs,
              categoryId: 1,
              remark: '冷启动锁屏账单',
            ),
          );

          Future<void> verifyColdStartUnlock({
            required bool useBiometrics,
          }) async {
            final widgetBridge = InMemoryAppWidgetBridge();
            final delayedCfgCtrl = StreamController<AppLockConfig>.broadcast();
            final container = ProviderContainer(
              retry: (_, _) => null,
              overrides: [
                databaseProvider.overrideWith((ref) async => db),
                biometricAuthenticatorProvider.overrideWithValue(bioAuth),
                appWidgetBridgeProvider.overrideWithValue(widgetBridge),
                // Keep `appLockConfigProvider` in `AsyncLoading` so
                // `initializedColdStart == false && isLocked == false` during unlock!
                appLockConfigProvider.overrideWith(
                  (ref) => delayedCfgCtrl.stream,
                ),
              ],
            );
            final sessSub = container.listen(appLockSessionProvider, (_, _) {});
            try {
              final sessionBefore = container.read(appLockSessionProvider);
              expect(sessionBefore.initializedColdStart, isFalse);
              expect(sessionBefore.isLocked, isFalse);

              final widgetSvc = await container.read(
                widgetSnapshotServiceProvider.future,
              );
              await widgetSvc.syncToPlatform();
              expect(widgetBridge.snapshotHistory, isEmpty);
              expect(widgetSvc.hasPendingDeferredSync, isTrue);

              if (useBiometrics) {
                final res = await container
                    .read(appLockSessionProvider.notifier)
                    .unlockWithBiometrics();
                expect(res.isAuthenticated, isTrue);
              } else {
                final res = await container
                    .read(appLockSessionProvider.notifier)
                    .unlockWithPin('135790');
                expect(res.matched, isTrue);
              }

              for (
                var i = 0;
                i < 25 && widgetBridge.snapshotHistory.isEmpty;
                i++
              ) {
                await Future<void>.delayed(const Duration(milliseconds: 20));
              }
              expect(widgetBridge.snapshotHistory, hasLength(1));
              expect(
                widgetBridge.snapshotHistory.single.expenseMinor,
                BigInt.from(45678),
              );
            } finally {
              sessSub.close();
              container.dispose();
              await delayedCfgCtrl.close();
            }
          }

          await verifyColdStartUnlock(useBiometrics: false);
          await verifyColdStartUnlock(useBiometrics: true);
        } finally {
          await db.close();
        }
      });
    },
  );

  testWidgets(
    '[P1-09.2] DataHealthPage propagates masking across peer supplementary cards (S1 -> M -> S2) and masks record-level discount_minor issues',
    (tester) async {
      final nowMs = DateTime(2026, 10, 22, 11, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      late int sub1Id;

      await tester.runAsync(() async {
        await db.select(db.accountBooks).get();
        final ledger = LedgerService(db);

        // Master card M (active, NOT masked directly; limit 60,000.00)
        final masterId = await ledger.createAsset(
          commandId: 'mk-pool-m',
          name: '共享主卡M',
          type: AssetType.credit,
          subType: 0,
          initial: Money.zero(),
          limit: Money.parse('60000.00'),
          creditInfo:
              (CreditInfo()
                    ..billDay = 5
                    ..repaymentDay = 25)
                  .encode(),
        );
        // Peer supplementary S2 created BEFORE S1 (active, NOT in hiddenAmountAssetIds;
        // initial debt -4,321.09 triggers `creditInitialOffsetInfo`)
        final sub2Id = await ledger.createAsset(
          commandId: 'mk-pool-s2',
          name: '同伴副卡S2',
          type: AssetType.credit,
          subType: 0,
          initial: Money.parse('-4321.09'),
          limit: Money.parse('20000.00'),
          creditInfo:
              (CreditInfo()
                    ..sharedLimitAssetId = masterId
                    ..billDay = 5
                    ..repaymentDay = 25)
                  .encode(),
        );
        // Supplementary S1 (`***` in hiddenAmountAssetIds)
        sub1Id = await ledger.createAsset(
          commandId: 'mk-pool-s1',
          name: '打码副卡S1',
          type: AssetType.credit,
          subType: 0,
          initial: Money.zero(),
          limit: Money.parse('10000.00'),
          creditInfo:
              (CreditInfo()
                    ..sharedLimitAssetId = masterId
                    ..billDay = 5
                    ..repaymentDay = 25)
                  .encode(),
        );
        // Visible ordinary account with deliberate balance drift `111.22`
        final visibleId = await ledger.createAsset(
          commandId: 'mk-vis-card',
          name: '公开零钱卡',
          initial: Money.zero(),
        );
        await (db.update(db.assets)..where((t) => t.id.equals(visibleId)))
            .write(AssetsCompanion(balanceMinor: Value(BigInt.from(11122))));

        // Inject corrupt negative `discount_minor = -567` (`-5.67`) on peer S2,
        // and unsupported positive `discount_minor = 890` (`8.90`) on `type=3` reimbursable on S1!
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: 'corrupt-disc-s2',
                type: RecordType.expense,
                moneyMinor: BigInt.from(1000),
                discountMinor: Value(BigInt.from(-567)),
                recordTime: nowMs,
                createDate: Value(nowMs),
                assetId: Value(sub2Id),
                accountBookId: defaultBookId,
              ),
            );
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: 'corrupt-disc-s1',
                type: RecordType.reimbursable,
                moneyMinor: BigInt.from(2000),
                discountMinor: Value(BigInt.from(890)),
                recordTime: nowMs,
                createDate: Value(nowMs),
                fromAssetId: Value(sub1Id),
                accountBookId: defaultBookId,
              ),
            );

        // Only `sub1Id` is in `hiddenAmountAssetIds` (`hideAssetMoney == false`)!
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              Preference(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs.defaults
                    .copyWith(hiddenAmountAssetIds: <int>{sub1Id})
                    .encode(),
              ),
            );
      });

      tester.view.physicalSize = const Size(800, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: DataHealthPage()),
        ),
      );
      await settle(tester);

      final texts = allRenderedTexts(tester).join('\n');
      // Positive check: all 4 issue cards ARE mounted and rendered in viewport!
      expect(texts.contains('同伴副卡S2'), isTrue);
      expect(texts.contains('corrupt-disc-s2'), isTrue);
      expect(texts.contains('corrupt-disc-s1'), isTrue);
      expect(texts.contains('公开零钱卡'), isTrue);
      // Peer card S2 (`4321.09`, `20000.00`, `-5.67`/`567`) and S1 (`8.90`/`890`) MUST be masked!
      expect(texts.contains('4321.09'), isFalse);
      expect(texts.contains('20000.00'), isFalse);
      expect(texts.contains('5.67'), isFalse);
      expect(texts.contains('567'), isFalse);
      expect(texts.contains('8.90'), isFalse);
      expect(texts.contains('890'), isFalse);
      // Unmasked ordinary account drift `111.22` remains visible when global hide is off!
      expect(texts.contains('111.22'), isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await tester.runAsync(() => db.close());
    },
  );

  testWidgets(
    '[P1-08] biometricInFlight never bypasses expired background timeout or cold-start mid-flight invalidateAllAfterDatabaseReplaceForContainer before fingerprint succeeds',
    (tester) async {
      await tester.runAsync(() async {
        var nowMs = DateTime(2026, 10, 22, 12, 0).millisecondsSinceEpoch;
        final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
        try {
          await db.select(db.accountBooks).get();
          final ledger = LedgerService(db);
          await ledger.saveRecord(
            commandId: 'mk-bio-guard-exp',
            draft: RecordDraft(
              bookId: defaultBookId,
              type: RecordType.expense,
              money: Money.parse('789.01'),
              recordTime: nowMs,
              categoryId: 1,
              remark: '生物识别悬停保护测试',
            ),
          );
          final bioSetup = _FakeBiometricAuthenticator();
          final lockSvc = AppLockService(db, authenticator: bioSetup);
          await lockSvc.enableAppLock(
            commandId: 'setup-bio-guard-pin',
            pin: '2468',
            biometricEnabled: true,
            timeoutSeconds: 60,
          );

          // Part A: Cold-start mid-flight `biometricInFlight == true` while
          // `initializedColdStart == false`, hit by concurrent DB replace!
          final coldBioGate = Completer<BiometricAuthResult>();
          final delayedCfgCtrl = StreamController<AppLockConfig>.broadcast();
          final widgetBridgeA = InMemoryAppWidgetBridge();
          final containerA = ProviderContainer(
            overrides: [
              databaseProvider.overrideWith((ref) async => db),
              biometricAuthenticatorProvider.overrideWithValue(
                _FakeBiometricAuthenticator(authGate: coldBioGate),
              ),
              appLockConfigProvider.overrideWith(
                (ref) => delayedCfgCtrl.stream,
              ),
              appWidgetBridgeProvider.overrideWithValue(widgetBridgeA),
              reminderSchedulerProvider.overrideWithValue(
                InMemoryReminderScheduler(),
              ),
            ],
          );
          final sessSubA = containerA.listen<AppLockSessionState>(
            appLockSessionProvider,
            (_, _) {},
            fireImmediately: true,
          );
          try {
            final unlockFutA = containerA
                .read(appLockSessionProvider.notifier)
                .unlockWithBiometrics();
            await Future<void>.delayed(const Duration(milliseconds: 20));
            expect(
              containerA.read(appLockSessionProvider).biometricInFlight,
              isTrue,
            );
            expect(
              containerA.read(appLockSessionProvider).initializedColdStart,
              isFalse,
            );

            // Concurrent DB replace while OS BiometricPrompt is still open MUST NOT push plaintext!
            await invalidateAllAfterDatabaseReplaceForContainer(containerA);
            expect(widgetBridgeA.snapshotHistory, isEmpty);

            // Complete biometric auth -> deferred widget snapshot flushes!
            coldBioGate.complete(
              const BiometricAuthResult(
                outcome: BiometricAuthOutcome.authenticated,
                message: 'ok',
              ),
            );
            final resA = await unlockFutA;
            expect(resA.isAuthenticated, isTrue);
            for (
              var i = 0;
              i < 25 && widgetBridgeA.snapshotHistory.isEmpty;
              i++
            ) {
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            expect(widgetBridgeA.snapshotHistory, hasLength(1));
            expect(
              widgetBridgeA.snapshotHistory.single.expenseMinor,
              BigInt.from(78901),
            );
          } finally {
            sessSubA.close();
            containerA.dispose();
            await delayedCfgCtrl.close();
          }

          // Part B: Previously unlocked session (`isLocked == false`), backgrounded
          // past 60s timeout (`backgroundedAtMs` expired), and `unlockWithBiometrics()`
          // starts BEFORE `onAppResumed()` promotes `isLocked = true`!
          final resumeBioGate = Completer<BiometricAuthResult>();
          final widgetBridgeB = InMemoryAppWidgetBridge();
          final containerB = ProviderContainer(
            overrides: [
              databaseProvider.overrideWith((ref) async => db),
              biometricAuthenticatorProvider.overrideWithValue(
                _FakeBiometricAuthenticator(authGate: resumeBioGate),
              ),
              appWidgetBridgeProvider.overrideWithValue(widgetBridgeB),
              reminderSchedulerProvider.overrideWithValue(
                InMemoryReminderScheduler(),
              ),
            ],
          );
          final sessSubB = containerB.listen<AppLockSessionState>(
            appLockSessionProvider,
            (_, _) {},
            fireImmediately: true,
          );
          try {
            await containerB.read(appLockConfigProvider.future);
            final notifierB = containerB.read(appLockSessionProvider.notifier);
            expect((await notifierB.unlockWithPin('2468')).matched, isTrue);
            expect(containerB.read(appLockSessionProvider).isLocked, isFalse);

            notifierB.onAppBackgrounded();
            // Advance clock by 120s (> 60s timeout); `isLocked` is still `false`!
            nowMs += 120 * 1000;
            expect(containerB.read(appLockSessionProvider).isLocked, isFalse);

            final unlockFutB = notifierB.unlockWithBiometrics();
            await Future<void>.delayed(const Duration(milliseconds: 20));
            expect(
              containerB.read(appLockSessionProvider).biometricInFlight,
              isTrue,
            );

            // While BiometricPrompt is open, expired background timeout MUST lock!
            expect(notifierB.evaluateEffectiveLocked(), isTrue);
            expect(await notifierB.evaluateEffectiveLockedAsync(), isTrue);
            final widgetSvcB = await containerB.read(
              widgetSnapshotServiceProvider.future,
            );
            await widgetSvcB.syncToPlatform();
            expect(widgetBridgeB.snapshotHistory, isEmpty);
            expect(widgetSvcB.hasPendingDeferredSync, isTrue);

            resumeBioGate.complete(
              const BiometricAuthResult(
                outcome: BiometricAuthOutcome.authenticated,
                message: 'ok',
              ),
            );
            expect((await unlockFutB).isAuthenticated, isTrue);
            for (
              var i = 0;
              i < 25 && widgetBridgeB.snapshotHistory.isEmpty;
              i++
            ) {
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            expect(widgetBridgeB.snapshotHistory, hasLength(1));
          } finally {
            sessSubB.close();
            containerB.dispose();
          }
        } finally {
          await db.close();
        }
      });
    },
  );

  testWidgets(
    '[P1-09.1/3/5] AssetDetailPage masks sub-sections & type=4 balance_adjust on hidden/*** accounts, multi-hop shared credit pool masks on AssetDetailPage, and masked SavingsDetailPage slot check-in omits planned amount prefill',
    (tester) async {
      final now = DateTime(2026, 10, 22, 14, 0);
      final nowMs = now.millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      late int hiddenFundId;
      late int hopLeafCardId;
      late int fixedPlanId;

      await tester.runAsync(() async {
        await db.select(db.accountBooks).get();
        final ledger = LedgerService(db);
        final savingsSvc = SavingsService(db);

        // 1. Fund account with `type=4` balance adjustment `65,432.10`, then set to `AssetStatus.hidden`
        hiddenFundId = await ledger.createAsset(
          commandId: 'mk-hid-fund-sub',
          name: '归档私房储蓄',
          initial: Money.zero(),
        );
        await ledger.adjustBalance(
          commandId: 'adj-hid-fund-sub',
          assetId: hiddenFundId,
          target: Money.parse('65432.10'),
          bookId: defaultBookId,
          recordTime: nowMs,
        );

        // 2. Multi-hop shared credit pool (`hopLeaf -> midSub -> maskedMaster`, `70,000.00` limit)
        final maskedMasterId = await ledger.createAsset(
          commandId: 'mk-hop-m',
          name: '多跳主卡M',
          type: AssetType.credit,
          subType: 0,
          initial: Money.zero(),
          limit: Money.parse('70000.00'),
          creditInfo: CreditInfo().encode(),
        );
        final midSubId = await ledger.createAsset(
          commandId: 'mk-hop-s1',
          name: '中间副卡S1',
          type: AssetType.credit,
          subType: 0,
          initial: Money.zero(),
          limit: Money.parse('30000.00'),
          creditInfo: (CreditInfo()..sharedLimitAssetId = maskedMasterId)
              .encode(),
        );
        // Write-side guard rejects 2-level nesting (`S2 -> S1` where `S1` is already supplementary);
        // seed legacy multi-hop row in SQLite to verify read-side multi-hop privacy propagation.
        await expectLater(
          () => ledger.createAsset(
            commandId: 'mk-hop-s2-blocked',
            name: '末端副卡S2',
            type: AssetType.credit,
            subType: 0,
            initial: Money.zero(),
            limit: Money.parse('30000.00'),
            creditInfo: (CreditInfo()..sharedLimitAssetId = midSubId).encode(),
          ),
          throwsA(isA<Failure>()),
        );
        hopLeafCardId = await ledger.createAsset(
          commandId: 'mk-hop-s2',
          name: '末端副卡S2',
          type: AssetType.credit,
          subType: 0,
          initial: Money.zero(),
          limit: Money.parse('30000.00'),
          creditInfo: CreditInfo().encode(),
        );
        await (db.update(
          db.assets,
        )..where((t) => t.id.equals(hopLeafCardId))).write(
          AssetsCompanion(
            creditInfo: Value(
              (CreditInfo()..sharedLimitAssetId = midSubId).encode(),
            ),
          ),
        );
        // Point `hopLeafCardId` directly to `midSubId` while `calculateSharedLimit` sees `midSubId` (`30000.00`);
        // `maskedMasterId` is `***`, so `propagateSharedCreditPoolMaskedAssetIds` masks both `midSubId` & `hopLeafCardId`!
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              Preference(
                key: prefKeyAssetListDisplayPrefs,
                value: AssetListDisplayPrefs.defaults
                    .copyWith(hiddenAmountAssetIds: <int>{maskedMasterId})
                    .encode(),
              ),
            );

        // 3. Fixed-amount monthly savings plan bound to `hiddenFundId` (`8,765.43` per slot),
        //    then archive `hiddenFundId` as `AssetStatus.hidden`!
        fixedPlanId = await savingsSvc.savePlan(
          commandId: 'mk-masked-slot-plan',
          draft: SavingsPlanDraft(
            name: '私密定额存钱',
            planType: SavingsPlanType.fixed,
            cycleType: SavingsCycleType.monthly,
            startDateMs: DateTime(2026, 10, 15).millisecondsSinceEpoch,
            endDateMs: DateTime(2026, 12, 15).millisecondsSinceEpoch,
            startMoneyMinor: BigInt.from(876543),
            fromAssetId: hiddenFundId,
            toAssetId: noRef,
            bookId: defaultBookId,
          ),
        );
        await ledger.setAssetStatus(
          commandId: 'set-hid-fund-sub',
          assetId: hiddenFundId,
          status: AssetStatus.hidden,
        );
      });

      Widget wrap(Widget home) => ProviderScope(
        overrides: [databaseProvider.overrideWith((ref) async => db)],
        child: MaterialApp(home: home),
      );

      // (a) `AssetDetailPage` for `hiddenFundId`: header, monthly accordion, recon, AND `type=4` row mask `65432.10`!
      await tester.pumpWidget(wrap(AssetDetailPage(assetId: hiddenFundId)));
      await settle(tester);
      final hidTexts = allRenderedTexts(tester).join('\n');
      expect(hidTexts.contains('65432.10'), isFalse);

      // (b) `AssetDetailPage` for `hopLeafCardId` (`S2 -> S1 -> maskedMaster`): hides `30000.00` shared limit!
      await tester.pumpWidget(wrap(AssetDetailPage(assetId: hopLeafCardId)));
      await settle(tester);
      final hopTexts = allRenderedTexts(tester).join('\n');
      expect(hopTexts.contains('30000.00'), isFalse);

      // (c) `SavingsDetailPage` for `fixedPlanId`: tapping slot `打卡` MUST NOT prefill `8765.43`!
      await tester.pumpWidget(wrap(SavingsDetailPage(planId: fixedPlanId)));
      await settle(tester);
      expect(allRenderedTexts(tester).join('\n').contains('8765.43'), isFalse);
      await tester.tap(find.byKey(const Key('checkin_slot_button_0')));
      await settle(tester);
      expect(allRenderedTexts(tester).join('\n').contains('8765.43'), isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await tester.runAsync(() => db.close());
    },
  );
}
