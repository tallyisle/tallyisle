import 'dart:async';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/data/automation/auto_bill_service.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/catalog/exchange_rate_provider.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/settings/app_lock_service.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/domain/rules/online_rate_rules.dart';
import 'package:tallyisle/features/automation/automation_providers.dart';
import 'package:tallyisle/features/automation/smart_quick_sheet.dart';
import 'package:tallyisle/features/backup/backup_providers.dart';
import 'package:tallyisle/features/calendar/calendar_page.dart';
import 'package:tallyisle/features/currencies/currency_rate_providers.dart';
import 'package:tallyisle/features/records/record_editor_page.dart';
import 'package:tallyisle/features/reminder/reminder_providers.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';
import 'package:tallyisle/platform/files.dart';
import 'package:tallyisle/platform/notifications.dart';

final class _CompleterExchangeRateProvider implements ExchangeRateProvider {
  const _CompleterExchangeRateProvider(this._onFetch);

  final Future<FetchedExchangeRates> Function(String baseCode) _onFetch;

  @override
  Capability get capability =>
      const Capability(CapabilityState.available, 'test-fx');

  @override
  Future<FetchedExchangeRates> fetchRatesRelativeToBase({
    String baseCode = 'CNY',
  }) => _onFetch(baseCode);
}

Future<void> _settle(WidgetTester tester, [int ticks = 10]) async {
  for (var i = 0; i < ticks; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 30));
  }
}

(AppDatabase, Future<void> Function()) _openTestDb(WidgetTester tester) {
  final db = AppDatabase(NativeDatabase.memory());
  var closed = false;
  Future<void> closeCleanly() async {
    if (closed) return;
    closed = true;
    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, 4);
    await tester.pump(const Duration(seconds: 1));
    await tester.runAsync(db.close);
  }

  addTearDown(() async {
    if (!closed) {
      closed = true;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    }
  });
  return (db, closeCleanly);
}

Future<void> _popTopRoute(WidgetTester tester) async {
  final backButton = find.byType(BackButton);
  if (backButton.evaluate().isNotEmpty) {
    await tester.tap(backButton.last);
  } else {
    final nav = tester.state<NavigatorState>(find.byType(Navigator).last);
    nav.pop();
  }
  await _settle(tester);
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('Launch to Quick Record cold-start flow', () {
    testWidgets(
      'stays on Home when launchToQuickRecord is false and does not auto-open when enabled mid-session',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final (db, closeCleanly) = _openTestDb(tester);
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => db),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _settle(tester);

        expect(find.byType(RecordEditorPage), findsNothing);
        expect(find.text('日常账本'), findsOneWidget);

        // Enabling launchToQuickRecord during the running session must NOT jump immediately.
        await tester.runAsync(() async {
          final svc = AppSettingsService(db);
          await svc.saveSettings(
            commandId: 'enable-mid-session',
            settings: AppSettings.defaults.copyWith(launchToQuickRecord: true),
          );
        });
        await _settle(tester);
        expect(find.byType(RecordEditorPage), findsNothing);
        expect(find.text('日常账本'), findsOneWidget);

        await closeCleanly();
      },
    );

    testWidgets(
      'opens RecordEditorPage directly on cold start when enabled, pops back to Home, and does not re-open on paused -> resumed',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final (db, closeCleanly) = _openTestDb(tester);
        await tester.runAsync(() async {
          final svc = AppSettingsService(db);
          await svc.saveSettings(
            commandId: 'enable-quick-launch',
            settings: AppSettings.defaults.copyWith(
              launchToQuickRecord: true,
              defaultRecordType: RecordType.income,
            ),
          );
        });

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => db),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _settle(tester);

        // Cold start lands directly on RecordEditorPage with defaultRecordType respected.
        expect(find.byType(RecordEditorPage), findsOneWidget);
        final editor = tester.widget<RecordEditorPage>(
          find.byType(RecordEditorPage),
        );
        expect(editor.initialType, RecordType.income);

        // Tapping back returns cleanly to HomePage.
        await _popTopRoute(tester);
        expect(find.byType(RecordEditorPage), findsNothing);
        expect(find.text('日常账本'), findsOneWidget);

        // Backgrounding and resuming must NOT pop RecordEditorPage again.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await _settle(tester, 4);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await _settle(tester);
        expect(find.byType(RecordEditorPage), findsNothing);
        expect(find.text('日常账本'), findsOneWidget);

        await closeCleanly();
      },
    );

    testWidgets(
      'waits for AppLock unlock on cold start before opening RecordEditorPage and does not re-open after subsequent re-lock/unlock',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final (db, closeCleanly) = _openTestDb(tester);
        await tester.runAsync(() async {
          final settingsSvc = AppSettingsService(db);
          await settingsSvc.saveSettings(
            commandId: 'enable-quick-launch-lock',
            settings: AppSettings.defaults.copyWith(launchToQuickRecord: true),
          );
          final lockSvc = AppLockService(db);
          await lockSvc.enableAppLock(
            commandId: 'enable-lock-2580',
            pin: '2580',
            timeoutSeconds: 0,
          );
        });

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => db),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _settle(tester);

        // Locked on cold start: AppLock overlay shown, RecordEditorPage MUST NOT be mounted yet.
        expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);
        expect(
          find.byType(RecordEditorPage, skipOffstage: false),
          findsNothing,
        );

        // Enter PIN 2580 to unlock -> automatically opens RecordEditorPage!
        for (final digit in ['2', '5', '8', '0']) {
          await tester.tap(find.byKey(Key('app_lock_key_$digit')));
          await _settle(tester, 4);
        }
        await _settle(tester);

        expect(find.byKey(const Key('app_lock_overlay')), findsNothing);
        expect(find.byType(RecordEditorPage), findsOneWidget);

        // Return to HomePage.
        await _popTopRoute(tester);
        expect(find.byType(RecordEditorPage), findsNothing);
        expect(find.text('日常账本'), findsOneWidget);

        // Background -> resume re-locks (timeoutSeconds=0); unlocking a second time
        // must stay on HomePage and NOT re-open RecordEditorPage.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await _settle(tester, 4);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await _settle(tester);
        expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);

        for (final digit in ['2', '5', '8', '0']) {
          await tester.tap(find.byKey(Key('app_lock_key_$digit')));
          await _settle(tester, 4);
        }
        await _settle(tester);
        expect(find.byKey(const Key('app_lock_overlay')), findsNothing);
        expect(find.byType(RecordEditorPage), findsNothing);
        expect(find.text('日常账本'), findsOneWidget);

        await closeCleanly();
      },
    );

    testWidgets(
      'yields to pending cold-start external route and pops auto-opened editor on delayed external route',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        // Part A: pending launch route queued before startup takes priority.
        final (dbA, closeA) = _openTestDb(tester);
        final schedulerA = InMemoryReminderScheduler();
        schedulerA.simulateNotificationTap(route: '/calendar');
        await tester.runAsync(() async {
          await AppSettingsService(dbA).saveSettings(
            commandId: 'quick-launch-ext-a',
            settings: AppSettings.defaults.copyWith(launchToQuickRecord: true),
          );
        });

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => dbA),
              reminderSchedulerProvider.overrideWithValue(schedulerA),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _settle(tester);

        expect(find.byType(CalendarPage), findsOneWidget);
        expect(find.byType(RecordEditorPage), findsNothing);
        await closeA();

        // Part B: delayed external launch route arriving while auto-opened editor is on top
        // pops the auto-opened editor first so back lands directly on Home.
        final (dbB, closeB) = _openTestDb(tester);
        final schedulerB = InMemoryReminderScheduler();
        await tester.runAsync(() async {
          await AppSettingsService(dbB).saveSettings(
            commandId: 'quick-launch-ext-b',
            settings: AppSettings.defaults.copyWith(launchToQuickRecord: true),
          );
        });

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => dbB),
              reminderSchedulerProvider.overrideWithValue(schedulerB),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _settle(tester);
        expect(find.byType(RecordEditorPage), findsOneWidget);

        schedulerB.simulateNotificationTap(route: '/calendar');
        await _settle(tester);
        expect(find.byType(CalendarPage), findsOneWidget);
        expect(find.byType(RecordEditorPage), findsNothing);

        // Going back from CalendarPage lands directly on HomePage (editor was popped, not stacked).
        await _popTopRoute(tester);
        expect(find.byType(CalendarPage), findsNothing);
        expect(find.byType(RecordEditorPage), findsNothing);
        expect(find.text('日常账本'), findsOneWidget);

        await closeB();
      },
    );

    testWidgets(
      'drains pure-UI launch routes, card shortcuts, and shares immediately when launchToQuickRecord is false without waiting for startup FX sync',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        // Part A: service card `new_record` tap opens RecordEditorPage immediately while
        // Step ② Online FX Auto-Sync is still stalled (`initialStartupSyncPendingProvider == true`).
        final (dbA, closeA) = _openTestDb(tester);
        final fxEnteredA = Completer<void>();
        final releaseFxA = Completer<FetchedExchangeRates>();
        await tester.runAsync(() async {
          await dbA.select(dbA.accountBooks).get();
          await CurrencyService(dbA).saveCurrency(
            commandId: 'fx-usd-a',
            code: 'USD',
            name: '美元',
            symbol: r'$',
            price: '7.20',
          );
          await CurrencyService(dbA).saveOnlineRateSettings(
            commandId: 'fx-auto-a',
            settings: const OnlineRateSettings(
              enabled: true,
              autoSyncOnLaunch: true,
              lastSyncedAtMs: 0,
            ),
          );
        });
        final bridgeA = InMemoryAutoBillBridge(
          initialSharedPayloads: const <AutoBillSharedPayload>[
            AutoBillSharedPayload(
              kind: AutoBillSharedPayloadKind.shortcut,
              shortcutAction: AutoBillShortcutAction.newRecord,
              source: 'card',
              receivedAtMs: 1700000000000,
            ),
          ],
        );

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => dbA),
              autoBillBridgeProvider.overrideWithValue(bridgeA),
              exchangeRateProviderInstanceProvider.overrideWith(
                (ref) async => _CompleterExchangeRateProvider((baseCode) {
                  if (!fxEnteredA.isCompleted) fxEnteredA.complete();
                  return releaseFxA.future;
                }),
              ),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _settle(tester, 8);

        final containerA = ProviderScope.containerOf(
          tester.element(find.byType(TallyIsleApp)),
        );
        expect(fxEnteredA.isCompleted, isTrue);
        expect(containerA.read(initialStartupSyncPendingProvider), isTrue);
        // Card tap navigated immediately without waiting for the 4s FX network timeout!
        expect(find.byType(RecordEditorPage), findsOneWidget);

        releaseFxA.complete(
          FetchedExchangeRates(
            baseCode: 'CNY',
            ratesToAnchor: <String, String>{'USD': '0.125000000000'},
            sourceLabel: 'test-fx',
            sourceUrl: 'https://fx.example.test',
            fetchedAtMs: 1700000001000,
          ),
        );
        await _settle(tester);
        expect(containerA.read(initialStartupSyncPendingProvider), isFalse);
        await closeA();

        // Part B: cold-start text share + reminder launch route also drain immediately
        // when launchToQuickRecord is false while startup FX sync is stalled.
        final (dbB, closeB) = _openTestDb(tester);
        final releaseFxB = Completer<FetchedExchangeRates>();
        await tester.runAsync(() async {
          await dbB.select(dbB.accountBooks).get();
          await CurrencyService(dbB).saveCurrency(
            commandId: 'fx-usd-b',
            code: 'USD',
            name: '美元',
            symbol: r'$',
            price: '7.20',
          );
          await CurrencyService(dbB).saveOnlineRateSettings(
            commandId: 'fx-auto-b',
            settings: const OnlineRateSettings(
              enabled: true,
              autoSyncOnLaunch: true,
              lastSyncedAtMs: 0,
            ),
          );
        });
        final bridgeB = InMemoryAutoBillBridge(
          initialSharedPayloads: const <AutoBillSharedPayload>[
            AutoBillSharedPayload(
              kind: AutoBillSharedPayloadKind.text,
              text: '微信支付\n瑞幸咖啡\n-¥18.50',
              source: 'share',
              receivedAtMs: 1700000002000,
            ),
          ],
        );

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => dbB),
              autoBillBridgeProvider.overrideWithValue(bridgeB),
              exchangeRateProviderInstanceProvider.overrideWith(
                (ref) async =>
                    _CompleterExchangeRateProvider((_) => releaseFxB.future),
              ),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _settle(tester, 8);

        final containerB = ProviderScope.containerOf(
          tester.element(find.byType(TallyIsleApp)),
        );
        expect(containerB.read(initialStartupSyncPendingProvider), isTrue);
        expect(find.byType(SmartQuickBillPage), findsOneWidget);

        releaseFxB.complete(
          FetchedExchangeRates(
            baseCode: 'CNY',
            ratesToAnchor: <String, String>{'USD': '0.125000000000'},
            sourceLabel: 'test-fx',
            sourceUrl: 'https://fx.example.test',
            fetchedAtMs: 1700000003000,
          ),
        );
        await _settle(tester);
        await closeB();
      },
    );

    testWidgets(
      'when launchToQuickRecord is true, yields to card home tap and defers DB-mutating deep link & prompt action until startup sync finishes',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        // Part A: tapping `month_summary` / `month_bar` card body (`shortcutAction: 'home'`)
        // keeps HomePage on top and prevents launchToQuickRecord from hijacking to /record/new.
        final (dbHome, closeHome) = _openTestDb(tester);
        await tester.runAsync(() async {
          await AppSettingsService(dbHome).saveSettings(
            commandId: 'quick-launch-card-home',
            settings: AppSettings.defaults.copyWith(launchToQuickRecord: true),
          );
        });
        final homeCardBridge = InMemoryAutoBillBridge(
          initialSharedPayloads: const <AutoBillSharedPayload>[
            AutoBillSharedPayload(
              kind: AutoBillSharedPayloadKind.shortcut,
              shortcutAction: AutoBillShortcutAction.home,
              source: 'card',
              receivedAtMs: 1700000005000,
            ),
          ],
        );

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => dbHome),
              autoBillBridgeProvider.overrideWithValue(homeCardBridge),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _settle(tester);

        expect(find.byType(RecordEditorPage), findsNothing);
        expect(find.text('日常账本'), findsOneWidget);
        await closeHome();

        // Part B: DB-mutating `addbill` deep link and `confirm_draft` prompt action MUST NOT
        // execute ahead of Step ①/② startup sync even when launchToQuickRecord is true.
        final (dbSync, closeSync) = _openTestDb(tester);
        final fxEntered = Completer<void>();
        final releaseFx = Completer<FetchedExchangeRates>();
        late final int seededDraftId;
        await tester.runAsync(() async {
          await dbSync.select(dbSync.accountBooks).get();
          await AppSettingsService(dbSync).saveSettings(
            commandId: 'quick-launch-anti-race',
            settings: AppSettings.defaults.copyWith(launchToQuickRecord: true),
          );
          await CurrencyService(dbSync).saveCurrency(
            commandId: 'fx-usd-stale',
            code: 'USD',
            name: '美元',
            symbol: r'$',
            price: '7.00',
          );
          await CurrencyService(dbSync).saveOnlineRateSettings(
            commandId: 'fx-auto-sync',
            settings: const OnlineRateSettings(
              enabled: true,
              autoSyncOnLaunch: true,
              lastSyncedAtMs: 0,
            ),
          );
          final autoSvc = AutoBillService(
            dbSync,
            bridge: InMemoryAutoBillBridge(),
          );
          final outcome = await autoSvc.ingestSmartText(
            commandId: 'seed-draft-for-prompt',
            text: '瑞幸咖啡花了18.50元',
            autoConfirm: false,
          );
          seededDraftId = outcome.draftId!;
        });

        final antiRaceBridge = InMemoryAutoBillBridge(
          initialPendingDeepLink:
              'tallyisle://addbill?type=0&money=10.00&curr=USD&remark=防抢跑外币深链',
          initialPromptActions: <AutoBillPromptActionEvent>[
            AutoBillPromptActionEvent(
              action: AutoBillPromptActionKind.confirmDraft,
              draftId: seededDraftId,
              actionAtMs: 1700000010000,
            ),
          ],
        );

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => dbSync),
              autoBillBridgeProvider.overrideWithValue(antiRaceBridge),
              exchangeRateProviderInstanceProvider.overrideWith(
                (ref) async => _CompleterExchangeRateProvider((baseCode) {
                  if (!fxEntered.isCompleted) fxEntered.complete();
                  return releaseFx.future;
                }),
              ),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _settle(tester, 8);

        final containerSync = ProviderScope.containerOf(
          tester.element(find.byType(TallyIsleApp)),
        );
        expect(fxEntered.isCompleted, isTrue);
        expect(containerSync.read(initialStartupSyncPendingProvider), isTrue);

        // Proof of anti-race AND zero bogus Frame-1 `/record/new` flash: while Step ①/②
        // startup sync is still pending, NEITHER `addbill` NOR `confirm_draft` has mutated
        // SQLite, and `launchToQuickRecord` did NOT flash a blank RecordEditorPage!
        expect(find.byType(RecordEditorPage), findsNothing);
        final preSyncRecords = (await tester.runAsync(
          () => dbSync.select(dbSync.records).get(),
        ))!;
        final preSyncDrafts = (await tester.runAsync(
          () => dbSync.select(dbSync.autoMaps).get(),
        ))!;
        expect(preSyncRecords, isEmpty);
        expect(preSyncDrafts.any((d) => d.id == seededDraftId), isTrue);

        // Release Step ② FX with updated rate 1 USD = 8.00 CNY (1 CNY = 0.125 USD).
        releaseFx.complete(
          FetchedExchangeRates(
            baseCode: 'CNY',
            ratesToAnchor: <String, String>{'USD': '0.125000000000'},
            sourceLabel: 'fresh-fx',
            sourceUrl: 'https://fx.example.test/usd',
            fetchedAtMs: 1700000012000,
          ),
        );
        await _settle(tester, 12);

        expect(containerSync.read(initialStartupSyncPendingProvider), isFalse);
        final postSyncRecords = (await tester.runAsync(
          () => dbSync.select(dbSync.records).get(),
        ))!;
        expect(postSyncRecords, hasLength(2));

        // `addbill` converted 10.00 USD -> 80.00 CNY (8000 minor) using post-sync FX rate, not stale 70.00!
        final usdBill = postSyncRecords.singleWhere(
          (r) => r.remark == '防抢跑外币深链',
        );
        expect(usdBill.moneyMinor, BigInt.from(8000));
        expect(
          RecordExtra.parse(usdBill.extraInfo).currency?.sourceGross,
          BigInt.from(1000),
        );

        // `confirm_draft` also executed after sync, removing the draft and writing the 18.50 CNY record.
        expect(
          postSyncRecords.any((r) => r.moneyMinor == BigInt.from(1850)),
          isTrue,
        );
        final postSyncDrafts = (await tester.runAsync(
          () => dbSync.select(dbSync.autoMaps).get(),
        ))!;
        expect(postSyncDrafts.any((d) => d.id == seededDraftId), isFalse);

        // Auto-opened blank RecordEditorPage was dismissed once the silent external commands completed!
        expect(find.byType(RecordEditorPage), findsNothing);
        expect(find.text('日常账本'), findsOneWidget);

        await closeSync();
      },
    );

    testWidgets(
      'navigates pure-UI tallyisle:// deep links immediately during stalled FX sync, keeps live DB-mutating MethodChannel calls in native persistence (F-09), and protects active RecordEditorPage from ignore_draft or user-interaction pop',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        Future<Object?> sendNativeAutomationCall(
          String method,
          Object? arguments,
        ) async {
          final encoded = const StandardMethodCodec().encodeMethodCall(
            MethodCall(method, arguments),
          );
          final completer = Completer<ByteData?>();
          unawaited(
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                .handlePlatformMessage(
                  automationChannelName,
                  encoded,
                  completer.complete,
                ),
          );
          final reply = await completer.future;
          return reply == null
              ? null
              : const StandardMethodCodec().decodeEnvelope(reply);
        }

        // Part A: `launchToQuickRecord == true` with pure-UI `tallyisle://calendar` navigates
        // immediately on Frame 1 while FX sync stalls AND never flashes RecordEditorPage;
        // meanwhile live MethodChannel `onCapturedEvent` and `onPromptAction(confirm_draft)`
        // return `false` to native so OS process kills cannot lose them (`F-09`).
        final (dbA, closeA) = _openTestDb(tester);
        final releaseFxA = Completer<FetchedExchangeRates>();
        await tester.runAsync(() async {
          await dbA.select(dbA.accountBooks).get();
          await AppSettingsService(dbA).saveSettings(
            commandId: 'quick-launch-pure-deeplink',
            settings: AppSettings.defaults.copyWith(launchToQuickRecord: true),
          );
          await CurrencyService(dbA).saveCurrency(
            commandId: 'fx-usd-pure',
            code: 'USD',
            name: '美元',
            symbol: r'$',
            price: '7.10',
          );
          await CurrencyService(dbA).saveOnlineRateSettings(
            commandId: 'fx-auto-pure',
            settings: const OnlineRateSettings(
              enabled: true,
              autoSyncOnLaunch: true,
              lastSyncedAtMs: 0,
            ),
          );
        });

        String? nativePendingDeepLink = 'tallyisle://calendar';
        final nativePersistedEvents = <Map<String, Object?>>[];
        final nativePersistedPromptActions = <Map<String, Object?>>[];
        const channel = MethodChannel(automationChannelName);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              switch (call.method) {
                case 'peekPendingDeepLink':
                  return nativePendingDeepLink;
                case 'consumePendingDeepLink':
                  final out = nativePendingDeepLink;
                  nativePendingDeepLink = null;
                  return out;
                case 'consumePendingSharedPayloads':
                  return const <Object?>[];
                case 'consumePendingPromptActions':
                  final out = List<Map<String, Object?>>.of(
                    nativePersistedPromptActions,
                  );
                  nativePersistedPromptActions.clear();
                  return out;
                case 'consumeCapturedEvents':
                  final out = List<Map<String, Object?>>.of(
                    nativePersistedEvents,
                  );
                  nativePersistedEvents.clear();
                  return out;
                default:
                  return null;
              }
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
        });
        final methodBridge = MethodChannelAutoBillBridge(channel: channel);
        addTearDown(methodBridge.dispose);

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => dbA),
              autoBillBridgeProvider.overrideWithValue(methodBridge),
              exchangeRateProviderInstanceProvider.overrideWith(
                (ref) async =>
                    _CompleterExchangeRateProvider((_) => releaseFxA.future),
              ),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _settle(tester, 8);

        final containerA = ProviderScope.containerOf(
          tester.element(find.byType(TallyIsleApp)),
        );
        expect(containerA.read(initialStartupSyncPendingProvider), isTrue);
        // `tallyisle://calendar` opened immediately without waiting for FX timeout and without flashing `/record/new`!
        expect(find.byType(CalendarPage), findsOneWidget);
        expect(find.byType(RecordEditorPage), findsNothing);

        // Live `onCapturedEvent` and `onPromptAction(confirm_draft)` while startup sync is pending
        // MUST return `false` to native so native persists them in SharedPreferences / UserDefaults!
        final capturedEventMap = <String, Object?>{
          'packageName': 'com.tencent.mm',
          'rawText': '微信支付\n瑞幸咖啡\n-¥19.50',
          'capturedAtMs': 1700000020000,
          'channel': 'notification',
          'captureId': 'cap_sync_gate_1',
        };
        late final Object? capturedReply;
        await tester.runAsync(() async {
          capturedReply = await sendNativeAutomationCall(
            'onCapturedEvent',
            capturedEventMap,
          );
        });
        expect(capturedReply, isFalse);
        nativePersistedEvents.add(capturedEventMap);

        final mutatingPromptMap = <String, Object?>{
          'action': AutoBillPromptActionKind.ignoreDraft,
          'draftId': 9999,
          'actionAtMs': 1700000021000,
        };
        late final Object? promptReply;
        await tester.runAsync(() async {
          promptReply = await sendNativeAutomationCall(
            'onPromptAction',
            mutatingPromptMap,
          );
        });
        expect(promptReply, isFalse);

        releaseFxA.complete(
          FetchedExchangeRates(
            baseCode: 'CNY',
            ratesToAnchor: <String, String>{'USD': '0.125000000000'},
            sourceLabel: 'test-fx',
            sourceUrl: 'https://fx.example.test',
            fetchedAtMs: 1700000025000,
          ),
        );
        await _settle(tester, 12);

        expect(containerA.read(initialStartupSyncPendingProvider), isFalse);
        expect(nativePersistedEvents, isEmpty);
        final draftsAfterSyncA = (await tester.runAsync(
          () => dbA.select(dbA.autoMaps).get(),
        ))!;
        expect(draftsAfterSyncA, hasLength(1));

        // Backgrounded `TallyIsleApp` (`AppLifecycleState.paused`) refuses live
        // `onCapturedEvent` (`false`) so Android keeps it persisted & posts
        // `postCaptureFallback` immediately without touching a frozen isolate.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        final bgEventMap = <String, Object?>{
          'packageName': 'com.tencent.mm',
          'rawText': '微信支付\n全家便利店\n-¥11.20',
          'capturedAtMs': 1700000030000,
          'channel': 'notification',
          'captureId': 'cap_bg_paused_1',
        };
        late final Object? bgReply;
        await tester.runAsync(() async {
          bgReply = await sendNativeAutomationCall(
            'onCapturedEvent',
            bgEventMap,
          );
        });
        expect(bgReply, isFalse);
        nativePersistedEvents.add(bgEventMap);
        final draftsWhilePaused = (await tester.runAsync(
          () => dbA.select(dbA.autoMaps).get(),
        ))!;
        expect(draftsWhilePaused, hasLength(1));

        // Resuming to foreground drains `consumeCapturedEvents()` and live
        // foreground `onCapturedEvent` returns `true` ONLY after SQLite commit!
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await _settle(tester, 12);
        expect(nativePersistedEvents, isEmpty);
        final draftsAfterResume = (await tester.runAsync(
          () => dbA.select(dbA.autoMaps).get(),
        ))!;
        expect(draftsAfterResume, hasLength(2));

        final fgLiveEventMap = <String, Object?>{
          'packageName': 'com.eg.android.AlipayGphone',
          'rawText': '支付宝付款 29.90 元 喜茶门店',
          'capturedAtMs': 1700000040000,
          'channel': 'notification',
          'captureId': 'cap_fg_live_ack_1',
        };
        Object? fgLiveReply;
        var fgAcked = false;
        unawaited(
          sendNativeAutomationCall('onCapturedEvent', fgLiveEventMap).then((v) {
            fgLiveReply = v;
            fgAcked = true;
          }),
        );
        await _settle(tester, 12);
        expect(fgAcked, isTrue);
        expect(fgLiveReply, isTrue);
        final draftsAfterFgLive = (await tester.runAsync(
          () => dbA.select(dbA.autoMaps).get(),
        ))!;
        expect(draftsAfterFgLive, hasLength(3));

        // Pause-during-live-call + user dismissing fallback notification in background:
        // If `onCapturedEvent` starts while resumed, then lifecycle transitions to
        // `paused` (cached-app freeze) while user taps `忽略` on `postCaptureFallback`
        // (removing the persisted entry), resuming later MUST NOT resurrect the
        // dismissed capture into SQLite!
        final pausedRaceEventMap = <String, Object?>{
          'packageName': 'com.tencent.mm',
          'rawText': '微信支付\n肯德基\n-¥39.00',
          'capturedAtMs': 1700000050000,
          'channel': 'notification',
          'captureId': 'cap_paused_dismissed_race_1',
        };
        Object? pausedRaceReply;
        unawaited(
          sendNativeAutomationCall('onCapturedEvent', pausedRaceEventMap).then((
            v,
          ) {
            pausedRaceReply = v;
          }),
        );
        // Immediately background before async provider/lock microtasks finish:
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        // User taps `忽略` in status bar while in background -> NOT in `nativePersistedEvents`!
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await _settle(tester, 12);
        expect(pausedRaceReply, isFalse);
        final draftsAfterDismissedRace = (await tester.runAsync(
          () => dbA.select(dbA.autoMaps).get(),
        ))!;
        expect(draftsAfterDismissedRace, hasLength(3));
        await closeA();

        // Part B: queued `ignore_draft` NEVER closes auto-opened RecordEditorPage, and
        // user tapping inside auto-opened RecordEditorPage prevents `confirm_draft` from popping it!
        final (dbB, closeB) = _openTestDb(tester);
        final fxEnteredB = Completer<void>();
        final releaseFxB = Completer<FetchedExchangeRates>();
        late final int ignoreDraftId;
        late final int confirmDraftId;
        await tester.runAsync(() async {
          await dbB.select(dbB.accountBooks).get();
          await AppSettingsService(dbB).saveSettings(
            commandId: 'quick-launch-protect-editor',
            settings: AppSettings.defaults.copyWith(launchToQuickRecord: true),
          );
          await CurrencyService(dbB).saveCurrency(
            commandId: 'fx-usd-protect',
            code: 'USD',
            name: '美元',
            symbol: r'$',
            price: '7.20',
          );
          await CurrencyService(dbB).saveOnlineRateSettings(
            commandId: 'fx-auto-protect',
            settings: const OnlineRateSettings(
              enabled: true,
              autoSyncOnLaunch: true,
              lastSyncedAtMs: 0,
            ),
          );
          final autoSvc = AutoBillService(
            dbB,
            bridge: InMemoryAutoBillBridge(),
          );
          ignoreDraftId = (await autoSvc.ingestSmartText(
            commandId: 'seed-ignore-draft',
            text: '早餐豆浆5.00元',
            autoConfirm: false,
          )).draftId!;
          confirmDraftId = (await autoSvc.ingestSmartText(
            commandId: 'seed-confirm-draft',
            text: '瑞幸咖啡花了22.00元',
            autoConfirm: false,
          )).draftId!;
        });

        final protectBridge = InMemoryAutoBillBridge(
          initialPromptActions: <AutoBillPromptActionEvent>[
            AutoBillPromptActionEvent(
              action: AutoBillPromptActionKind.ignoreDraft,
              draftId: ignoreDraftId,
              actionAtMs: 1700000030000,
            ),
            AutoBillPromptActionEvent(
              action: AutoBillPromptActionKind.confirmDraft,
              draftId: confirmDraftId,
              actionAtMs: 1700000031000,
            ),
          ],
        );

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => dbB),
              autoBillBridgeProvider.overrideWithValue(protectBridge),
              exchangeRateProviderInstanceProvider.overrideWith(
                (ref) async => _CompleterExchangeRateProvider((_) {
                  if (!fxEnteredB.isCompleted) fxEnteredB.complete();
                  return releaseFxB.future;
                }),
              ),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _settle(tester, 8);
        expect(fxEnteredB.isCompleted, isTrue);

        // User starts interacting with the auto-opened RecordEditorPage while FX sync is running.
        expect(find.byType(RecordEditorPage), findsOneWidget);
        await tester.tap(find.text('5').last);
        await tester.pump();
        expect(find.byType(RecordEditorPage), findsOneWidget);

        releaseFxB.complete(
          FetchedExchangeRates(
            baseCode: 'CNY',
            ratesToAnchor: <String, String>{'USD': '0.125000000000'},
            sourceLabel: 'test-fx',
            sourceUrl: 'https://fx.example.test',
            fetchedAtMs: 1700000035000,
          ),
        );
        await _settle(tester, 16);

        // Both background prompt actions executed (`ignoreDraftId` deleted, `confirmDraftId` booked),
        // AND the user's active RecordEditorPage stayed open!
        expect(find.byType(RecordEditorPage), findsOneWidget);
        final recordsB = (await tester.runAsync(
          () => dbB.select(dbB.records).get(),
        ))!;
        expect(recordsB.single.moneyMinor, BigInt.from(2200));
        final draftsB = (await tester.runAsync(
          () => dbB.select(dbB.autoMaps).get(),
        ))!;
        expect(
          draftsB.where((d) => d.id == ignoreDraftId || d.id == confirmDraftId),
          isEmpty,
        );

        await closeB();
      },
    );

    testWidgets(
      'blocks non-whitelisted external launch routes on cold start and live stream while allowing whitelisted reminder routes (P2-6)',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final (db, closeDb) = _openTestDb(tester);
        final scheduler = InMemoryReminderScheduler(
          initialPendingLaunchRoute: '/settings',
        );

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => db),
              reminderSchedulerProvider.overrideWithValue(scheduler),
              desktopModeOverrideProvider.overrideWithValue(false),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _settle(tester);

        // Cold-start disallowed '/settings' was dropped; app remains on Home.
        expect(find.text('日常账本'), findsOneWidget);
        expect(find.text('显示与格式'), findsNothing);

        // Live disallowed '/automation/mcp' is also dropped.
        scheduler.simulateNotificationTap(route: '/automation/mcp');
        await _settle(tester);
        expect(find.text('日常账本'), findsOneWidget);
        expect(find.textContaining('MCP'), findsNothing);

        // Whitelisted '/reminders' navigates cleanly.
        scheduler.simulateNotificationTap(route: '/reminders');
        await _settle(tester);
        expect(find.text('记账提醒'), findsWidgets);

        await closeDb();
      },
    );
  });
}
