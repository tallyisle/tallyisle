import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/automation/auto_bill_service.dart';
import 'package:tallyisle/data/backup/s3_client.dart';
import 'package:tallyisle/data/backup/tally_backup_service.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/catalog/exchange_rate_provider.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/periodic/periodic_service.dart';
import 'package:tallyisle/data/reminder/reminder_service.dart';
import 'package:tallyisle/data/settings/app_lock_service.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/data/tools/bank_card_service.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/domain/rules/cloud_sync_rules.dart';
import 'package:tallyisle/domain/rules/online_rate_rules.dart';
import 'package:tallyisle/domain/rules/periodic_records.dart';
import 'package:tallyisle/domain/rules/tally_backup.dart';
import 'package:tallyisle/domain/rules/template_card_rules.dart';
import 'package:tallyisle/features/automation/automation_providers.dart';
import 'package:tallyisle/features/backup/backup_providers.dart';
import 'package:tallyisle/features/bank_cards/bank_card_providers.dart';
import 'package:tallyisle/features/currencies/currencies_page.dart';
import 'package:tallyisle/features/currencies/currency_rate_providers.dart';
import 'package:tallyisle/features/records/record_editor_page.dart';
import 'package:tallyisle/features/reminder/reminder_providers.dart';
import 'package:tallyisle/features/security/app_lock_providers.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';
import 'package:tallyisle/platform/biometrics.dart';
import 'package:tallyisle/platform/files.dart';
import 'package:tallyisle/platform/notifications.dart';

final class _LifecycleS3Server {
  _LifecycleS3Server._(this._server);

  final HttpServer _server;
  final Map<String, Uint8List> objects = <String, Uint8List>{};
  final Map<String, String> etags = <String, String>{};
  Future<void> Function(String key)? onBeforeGet;

  static const String bucket = 'lifecycle-audit-bucket';
  static const String accessKey = 'AKIA_LIFECYCLE';
  static const String secretKey = 'lifecycle_secret_key';

  String get endpoint => 'http://127.0.0.1:${_server.port}';

  S3Config buildConfig({String prefix = 'TallyIsle'}) => S3Config(
    endpoint: endpoint,
    region: 'us-east-1',
    bucket: bucket,
    accessKeyId: accessKey,
    secretAccessKey: secretKey,
    remotePrefix: prefix,
    forcePathStyle: true,
  );

  static Future<_LifecycleS3Server> start() async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final srv = _LifecycleS3Server._(http);
    http.listen(srv._handle);
    return srv;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    try {
      final builder = BytesBuilder(copy: false);
      await for (final chunk in req) {
        builder.add(chunk);
      }
      final body = builder.takeBytes();
      final segs = req.uri.pathSegments;
      if (segs.isEmpty || segs.first != bucket) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      final key = segs.skip(1).join('/');

      if (req.method == 'GET' && req.uri.queryParameters['list-type'] == '2') {
        final prefix = req.uri.queryParameters['prefix'] ?? '';
        final delimiter = req.uri.queryParameters['delimiter'] ?? '';
        final matching =
            objects.keys.where((k) => k.startsWith(prefix)).toList()..sort();
        final sb = StringBuffer()
          ..write('<?xml version="1.0" encoding="UTF-8"?>')
          ..write('<ListBucketResult><IsTruncated>false</IsTruncated>');
        for (final k in matching) {
          final rest = k.substring(prefix.length);
          if (delimiter == '/' && rest.contains('/')) continue;
          sb.write(
            '<Contents><Key>$k</Key>'
            '<LastModified>2026-11-28T00:00:00Z</LastModified>'
            '<Size>${objects[k]!.length}</Size></Contents>',
          );
        }
        sb.write('</ListBucketResult>');
        final xml = utf8.encode(sb.toString());
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType('application', 'xml');
        req.response.contentLength = xml.length;
        req.response.add(xml);
        await req.response.close();
        return;
      }

      switch (req.method) {
        case 'PUT':
          final ifMatch = req.headers.value(HttpHeaders.ifMatchHeader);
          if (ifMatch != null && etags[key] != ifMatch) {
            req.response.statusCode = HttpStatus.preconditionFailed;
            await req.response.close();
            return;
          }
          objects[key] = body;
          final etag = '"${sha256Hex(body).substring(0, 32)}"';
          etags[key] = etag;
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.etagHeader, etag);
          await req.response.close();
        case 'HEAD':
          final data = objects[key];
          if (data == null) {
            req.response.statusCode = HttpStatus.notFound;
          } else {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.set(
              HttpHeaders.contentLengthHeader,
              '${data.length}',
            );
            if (etags[key] != null) {
              req.response.headers.set(HttpHeaders.etagHeader, etags[key]!);
            }
          }
          await req.response.close();
        case 'GET':
          await onBeforeGet?.call(key);
          final data = objects[key];
          if (data == null) {
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
            return;
          }
          final etag = etags[key] ?? '"${sha256Hex(data).substring(0, 32)}"';
          if (req.headers.value(HttpHeaders.ifNoneMatchHeader) == etag) {
            req.response.statusCode = HttpStatus.notModified;
            req.response.headers.set(HttpHeaders.etagHeader, etag);
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.etagHeader, etag);
          req.response.contentLength = data.length;
          req.response.add(data);
          await req.response.close();
        case 'DELETE':
          etags.remove(key);
          objects.remove(key);
          req.response.statusCode = HttpStatus.noContent;
          await req.response.close();
        default:
          req.response.statusCode = HttpStatus.methodNotAllowed;
          await req.response.close();
      }
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  }
}

final class _FakeExchangeRateProvider implements ExchangeRateProvider {
  _FakeExchangeRateProvider({required this.onFetch});

  final Future<FetchedExchangeRates> Function(String baseCode) onFetch;

  @override
  Capability get capability =>
      const Capability(CapabilityState.available, '测试在线汇率源');

  @override
  Future<FetchedExchangeRates> fetchRatesRelativeToBase({
    String baseCode = 'CNY',
  }) => onFetch(baseCode);
}

final class _TrackingReminderScheduler implements ReminderScheduler {
  _TrackingReminderScheduler({this.onSyncReminders});

  final InMemoryReminderScheduler _inner = InMemoryReminderScheduler();
  final void Function()? onSyncReminders;
  int syncCount = 0;

  @override
  Capability get capability => _inner.capability;

  @override
  Future<void> syncReminders(List<ScheduledReminder> reminders) async {
    syncCount++;
    onSyncReminders?.call();
    return _inner.syncReminders(reminders);
  }

  @override
  Future<void> cancelReminder(int id) => _inner.cancelReminder(id);

  @override
  Future<void> cancelAll() => _inner.cancelAll();

  @override
  Future<bool> areNotificationsEnabled() => _inner.areNotificationsEnabled();

  @override
  Future<bool> requestPermission() => _inner.requestPermission();

  @override
  Future<void> openNotificationSettings() => _inner.openNotificationSettings();

  @override
  Future<String?> consumePendingLaunchRoute() =>
      _inner.consumePendingLaunchRoute();

  @override
  Stream<String> get onLaunchRoute => _inner.onLaunchRoute;

  @override
  Future<void> dispose() => _inner.dispose();
}

final class _TrackingAutoBillBridge implements AutoBillBridge {
  _TrackingAutoBillBridge({
    String? initialPendingDeepLink,
    this.onConsumePendingDeepLink,
  }) : _inner = InMemoryAutoBillBridge(
         initialPendingDeepLink: initialPendingDeepLink,
       );

  final InMemoryAutoBillBridge _inner;
  final void Function(String? uri)? onConsumePendingDeepLink;

  @override
  Capability get capability => _inner.capability;

  @override
  Stream<String> get onDeepLink => _inner.onDeepLink;

  @override
  Stream<CapturedPaymentEvent> get onCapturedEvent => _inner.onCapturedEvent;

  @override
  Stream<AutoBillSharedPayload> get onSharedPayload => _inner.onSharedPayload;

  @override
  Stream<AutoBillPromptActionEvent> get onPromptAction => _inner.onPromptAction;

  @override
  Future<AccessibilityBridgeStatus> getAccessibilityStatus() =>
      _inner.getAccessibilityStatus();

  @override
  Future<bool> openAccessibilitySettings() =>
      _inner.openAccessibilitySettings();

  @override
  Future<AutoBillPermissionStatus> getNotificationListenerStatus() =>
      _inner.getNotificationListenerStatus();

  @override
  Future<bool> openNotificationListenerSettings() =>
      _inner.openNotificationListenerSettings();

  @override
  Future<AutoBillPermissionStatus> getOverlayPermissionStatus() =>
      _inner.getOverlayPermissionStatus();

  @override
  Future<bool> openOverlaySettings() => _inner.openOverlaySettings();

  @override
  Future<bool> syncAndroidAutoBillConfig(AutoBillNativeConfig config) =>
      _inner.syncAndroidAutoBillConfig(config);

  @override
  Future<bool> showAutoBillPrompt(AutoBillPromptRequest request) =>
      _inner.showAutoBillPrompt(request);

  @override
  Future<String?> peekPendingDeepLink() => _inner.peekPendingDeepLink();

  @override
  Future<String?> consumePendingDeepLink() async {
    final uri = await _inner.consumePendingDeepLink();
    onConsumePendingDeepLink?.call(uri);
    return uri;
  }

  @override
  Future<List<CapturedPaymentEvent>> consumeCapturedEvents() =>
      _inner.consumeCapturedEvents();

  @override
  Future<List<AutoBillSharedPayload>> consumePendingSharedPayloads() =>
      _inner.consumePendingSharedPayloads();

  @override
  Future<List<AutoBillPromptActionEvent>> consumePendingPromptActions() =>
      _inner.consumePendingPromptActions();

  @override
  Future<OfflineOcrResult> recognizeImageOffline(
    Uint8List bytes, {
    String? fileName,
  }) => _inner.recognizeImageOffline(bytes, fileName: fileName);

  @override
  Future<void> dispose() => _inner.dispose();
}

final class _TrackingAppWidgetBridge implements AppWidgetBridge {
  _TrackingAppWidgetBridge({this.onUpdateSnapshot});

  final InMemoryAppWidgetBridge _inner = InMemoryAppWidgetBridge();
  final void Function(WidgetSnapshotPayload snapshot)? onUpdateSnapshot;

  WidgetSnapshotPayload? get lastSnapshot => _inner.lastSnapshot;

  @override
  Capability get capability => _inner.capability;

  @override
  Future<Map<DesktopWidgetKind, int>> updateSnapshot(
    WidgetSnapshotPayload snapshot,
  ) {
    onUpdateSnapshot?.call(snapshot);
    return _inner.updateSnapshot(snapshot);
  }

  @override
  Future<Map<DesktopWidgetKind, int>> getActiveWidgetCounts() =>
      _inner.getActiveWidgetCounts();

  @override
  Future<bool> requestPinWidget(DesktopWidgetKind kind) =>
      _inner.requestPinWidget(kind);

  @override
  Future<void> dispose() => _inner.dispose();
}

Future<void> _pumpAppFrames(WidgetTester tester, {int count = 10}) async {
  await tester.pump();
  for (var i = 0; i < count; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
}

Future<void> _unmountAppCleanly(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await _pumpAppFrames(tester, count: 6);
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  setUp(() {
    HttpOverrides.global = null;
  });

  group('Startup Lifecycle Ordering, App Lock Gate & Root Post-Replace Refresh', () {
    testWidgets(
      'Blind Spot 1 + P1-09: cold-start executes ① Cloud Sync -> ② Online FX -> ③ Deep-Link -> ④ Periodic Catch-up -> ⑤ Reminders -> ⑥ Widgets in strict order',
      (tester) async {
        final s3 = await tester.runAsync(_LifecycleS3Server.start);
        final tempRoot = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('lifecycle_seq_'),
        ))!;
        var now = DateTime(2026, 11, 20, 9).millisecondsSinceEpoch;
        final peerDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        final appDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(() async {
          await tester.runAsync(() async {
            await appDb.close();
            await peerDb.close();
            await s3?.close();
            if (await tempRoot.exists()) {
              await tempRoot.delete(recursive: true);
            }
          });
        });

        late final int usdAssetId;
        await tester.runAsync(() async {
          await peerDb.select(peerDb.accountBooks).get();
          await appDb.select(appDb.accountBooks).get();

          // Peer creates USD with stale rate 7.00 CNY, a USD asset, and a daily USD periodic plan, then pushes r1.
          final peerCurrencySvc = CurrencyService(peerDb);
          await peerCurrencySvc.saveCurrency(
            commandId: 'peer-usd-init',
            code: 'USD',
            name: '美元',
            symbol: r'$',
            price: '7.00',
          );
          usdAssetId = await LedgerService(peerDb).createAsset(
            commandId: 'peer-usd-card',
            name: '美元卡',
            initial: Money.parse('1000.00', currency: 'USD'),
            currency: 'USD',
          );
          await PeriodicService(peerDb).savePeriod(
            commandId: 'peer-usd-period',
            draft: PeriodicDraft(
              recordType: RecordType.expense,
              money: Money.parse('20.00', currency: 'USD'),
              bookId: 1,
              categoryId: 1,
              assetId: usdAssetId,
              periodType: PeriodType.daily,
              frequency: 1,
              periodStartDate: now,
              remark: '美区订阅',
            ),
          );

          final peerSvc = TallyBackupService(
            peerDb,
            reminderService: ReminderService(
              peerDb,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'peer_bk')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'peer_att')),
          );
          await peerSvc.saveS3Config(s3!.buildConfig());
          await peerSvc.setAutoArchiveBackupEnabled(false);
          expect((await peerSvc.syncNow()).revision, 1);

          // Configure fresh local appDb with S3 sync + enabled auto-sync online rates (stale lastSyncedAtMs: 0).
          final appSvc = TallyBackupService(
            appDb,
            reminderService: ReminderService(
              appDb,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'app_bk')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'app_att')),
          );
          await appSvc.saveS3Config(s3.buildConfig());
          await appSvc.setAutoArchiveBackupEnabled(false);
          await appSvc.updateCloudSyncTriggers(syncOnStartup: true);
          await CurrencyService(appDb).saveOnlineRateSettings(
            commandId: 'app-enable-fx',
            settings: const OnlineRateSettings(
              enabled: true,
              autoSyncOnLaunch: true,
              lastSyncedAtMs: 0,
            ),
          );

          // Advance 1 day so the remote daily USD periodic plan has overdue occurrences on boot!
          now = DateTime(2026, 11, 21, 9).millisecondsSinceEpoch;
        });

        final trace = <String>[];
        final reminderScheduler = _TrackingReminderScheduler(
          onSyncReminders: () => trace.add('5_reminders'),
        );
        final autoBridge = _TrackingAutoBillBridge(
          // Uses `美元卡` which ONLY exists after ① Cloud Sync pulls r1,
          // and converts 10.00 USD -> 80.00 CNY ONLY if ② Online FX ran before ③ Deep-Link!
          initialPendingDeepLink:
              'tallyisle://addbill?type=0&money=10.00&asset1=美元卡&remark=深链外币消费',
          onConsumePendingDeepLink: (uri) {
            if (uri != null) trace.add('3_deeplink');
          },
        );
        final widgetBridge = _TrackingAppWidgetBridge(
          onUpdateSnapshot: (_) => trace.add('6_widget'),
        );
        final fxProvider = _FakeExchangeRateProvider(
          onFetch: (baseCode) async {
            // Prove ① Cloud Sync already pulled `美元卡` into appDb BEFORE ② Online FX runs!
            final assetsNow = await appDb.select(appDb.assets).get();
            expect(assetsNow.any((a) => a.name == '美元卡'), isTrue);
            trace.add('2_fx_sync');
            // 1 CNY = 0.125 USD => 1 USD = 8.00 CNY (distinct from peer's stale 7.00!)
            return FetchedExchangeRates(
              baseCode: baseCode,
              ratesToAnchor: const <String, String>{'USD': '0.125000000000'},
              sourceLabel: 'audit-fx',
              sourceUrl: 'https://fx.example.test/latest',
              fetchedAtMs: now,
            );
          },
        );

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => appDb),
              reminderSchedulerProvider.overrideWithValue(reminderScheduler),
              autoBillBridgeProvider.overrideWithValue(autoBridge),
              appWidgetBridgeProvider.overrideWithValue(widgetBridge),
              exchangeRateProviderInstanceProvider.overrideWith(
                (ref) async => fxProvider,
              ),
              backupLocalDirectoryOverrideProvider.overrideWithValue(
                () async => Directory(p.join(tempRoot.path, 'app_bk')),
              ),
              backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
                () async => Directory(p.join(tempRoot.path, 'app_att')),
              ),
            ],
            child: const TallyIsleApp(),
          ),
        );
        await _pumpAppFrames(tester);

        List<LedgerRecord> records = const <LedgerRecord>[];
        for (var i = 0; i < 50; i++) {
          records = (await tester.runAsync(
            () => appDb.select(appDb.records).get(),
          ))!;
          if (records.any((r) => r.remark == '深链外币消费') &&
              records.any((r) => r.remark == '美区订阅') &&
              trace.contains('6_widget')) {
            break;
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }

        final deepLinkBill = records.singleWhere((r) => r.remark == '深链外币消费');
        final periodicBills = records.where((r) => r.remark == '美区订阅').toList();
        expect(periodicBills, isNotEmpty);

        // Both ③ Deep-Link (10 USD * 8.00 = 80.00 CNY) and ④ Periodic Catch-up
        // (20 USD * 8.00 = 160.00 CNY) MUST use the freshly synced 8.00 FX rate!
        expect(deepLinkBill.moneyMinor, BigInt.from(1000));
        final deepLinkCurr = RecordExtra.parse(deepLinkBill.extraInfo).currency;
        expect(deepLinkCurr?.sourceGross, BigInt.from(1000));
        expect(deepLinkCurr?.baseAmount, BigInt.from(8000));
        for (final b in periodicBills) {
          expect(b.moneyMinor, BigInt.from(2000));
          expect(
            RecordExtra.parse(b.extraInfo).currency?.baseAmount,
            BigInt.from(16000),
          );
        }

        // Verify chronological ordering: ② FX -> ③ Deep-Link -> ⑤ Reminders -> ⑥ Widget!
        final idxFx = trace.indexOf('2_fx_sync');
        final idxDeepLink = trace.indexOf('3_deeplink');
        final idxReminders = trace.lastIndexOf('5_reminders');
        final idxWidget = trace.lastIndexOf('6_widget');
        expect(idxFx, greaterThanOrEqualTo(0));
        expect(idxDeepLink, greaterThan(idxFx));
        expect(idxReminders, greaterThan(idxDeepLink));
        expect(idxWidget, greaterThan(idxReminders));

        await _unmountAppCleanly(tester);
      },
    );

    testWidgets(
      'Blind Spot 1: 4s FX lifecycle timeout never blocks Steps ③..⑥ and _pendingResync re-runs after in-flight wakeup',
      (tester) async {
        final s3 = await tester.runAsync(_LifecycleS3Server.start);
        final tempRoot = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('lifecycle_tmo_'),
        ))!;
        var now = DateTime(2026, 11, 22, 10).millisecondsSinceEpoch;
        final peerDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        final appDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(() async {
          await tester.runAsync(() async {
            await appDb.close();
            await peerDb.close();
            await s3?.close();
            if (await tempRoot.exists()) {
              await tempRoot.delete(recursive: true);
            }
          });
        });

        late final TallyBackupService peerSvc;
        await tester.runAsync(() async {
          await peerDb.select(peerDb.accountBooks).get();
          await appDb.select(appDb.accountBooks).get();

          peerSvc = TallyBackupService(
            peerDb,
            reminderService: ReminderService(
              peerDb,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'peer_bk')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'peer_att')),
          );
          await peerSvc.saveS3Config(s3!.buildConfig());
          await peerSvc.setAutoArchiveBackupEnabled(false);
          await CurrencyService(peerDb).saveCurrency(
            commandId: 'peer-eur',
            code: 'EUR',
            name: '欧元',
            symbol: '€',
            price: '7.80',
          );
          await LedgerService(peerDb).saveRecord(
            commandId: 'peer-r1',
            draft: RecordDraft(
              bookId: 1,
              type: RecordType.expense,
              money: Money.parse('15.00'),
              recordTime: now,
              categoryId: 1,
              remark: '远端账单 r1',
            ),
          );
          expect((await peerSvc.syncNow()).revision, 1);

          final appSvc = TallyBackupService(
            appDb,
            reminderService: ReminderService(
              appDb,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'app_bk')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'app_att')),
          );
          await appSvc.saveS3Config(s3.buildConfig());
          await appSvc.setAutoArchiveBackupEnabled(false);
          await appSvc.updateCloudSyncTriggers(syncOnStartup: true);
          expect((await appSvc.syncNow()).status, CloudSyncStatus.pulled);

          // Peer pushes r2 before appDb cold-starts!
          now += 10000;
          await LedgerService(peerDb).saveRecord(
            commandId: 'peer-r2-preboot',
            draft: RecordDraft(
              bookId: 1,
              type: RecordType.expense,
              money: Money.parse('22.00'),
              recordTime: now,
              categoryId: 1,
              remark: '远端账单 r2',
            ),
          );
          expect((await peerSvc.syncNow()).revision, 2);
          // Advance 25 hours so EUR's rateRefreshTime (>24h) is due for auto-sync on boot!
          now += const Duration(hours: 25).inMilliseconds;
          await CurrencyService(appDb).saveOnlineRateSettings(
            commandId: 'app-enable-fx-hang',
            settings: const OnlineRateSettings(
              enabled: true,
              autoSyncOnLaunch: true,
              lastSyncedAtMs: 0,
            ),
          );
        });

        var fxCallCount = 0;
        final fxEnteredCompleter = Completer<void>();
        final hangForever = Completer<FetchedExchangeRates>();
        final fxProvider = _FakeExchangeRateProvider(
          onFetch: (baseCode) {
            fxCallCount++;
            if (fxCallCount == 1) {
              if (!fxEnteredCompleter.isCompleted) {
                fxEnteredCompleter.complete();
              }
              // First pass hangs forever -> must be cut off by 4s lifecycle timeout!
              return hangForever.future;
            }
            return Future<FetchedExchangeRates>.value(
              FetchedExchangeRates(
                baseCode: baseCode,
                ratesToAnchor: const <String, String>{'EUR': '0.125000000000'},
                sourceLabel: 'recovered-fx',
                sourceUrl: 'https://fx.example.test/eur',
                fetchedAtMs: now,
              ),
            );
          },
        );
        final autoBridge = InMemoryAutoBillBridge(
          initialPendingDeepLink:
              'tallyisle://addbill?type=0&money=25.00&remark=超时后仍执行的深链',
        );
        final reminderScheduler = _TrackingReminderScheduler();
        final widgetBridge = InMemoryAppWidgetBridge();

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => appDb),
              reminderSchedulerProvider.overrideWithValue(reminderScheduler),
              autoBillBridgeProvider.overrideWithValue(autoBridge),
              appWidgetBridgeProvider.overrideWithValue(widgetBridge),
              exchangeRateProviderInstanceProvider.overrideWith(
                (ref) async => fxProvider,
              ),
              backupLocalDirectoryOverrideProvider.overrideWithValue(
                () async => Directory(p.join(tempRoot.path, 'app_bk')),
              ),
              backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
                () async => Directory(p.join(tempRoot.path, 'app_att')),
              ),
            ],
            child: const TallyIsleApp(),
          ),
        );

        // Wait until Pass 1 finishes Isolate-offloaded Step ① pull and enters Step ② (hanging FX fetch):
        await tester.pump();
        for (var i = 0; i < 80 && !fxEnteredCompleter.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(fxEnteredCompleter.isCompleted, isTrue);

        // Blind Spot 1 / P1-09: While Pass 1 is inside Step ② Online FX Auto-Sync,
        // `initialStartupSyncPendingProvider` MUST remain `true` so PeriodicPage /
        // SavingsPage `initState` callbacks never race Step ② with stale >24h FX rates!
        final appContext = tester.element(find.byType(TallyIsleApp));
        final container = ProviderScope.containerOf(appContext);
        expect(container.read(initialStartupSyncPendingProvider), isTrue);

        // Advance >30s cooldown on appDb clock, peer pushes r3, AND app receives `resumed` -> sets `_pendingResync = true`!
        await tester.runAsync(() async {
          now += 35000;
          await LedgerService(peerDb).saveRecord(
            commandId: 'peer-r3-during-hang',
            draft: RecordDraft(
              bookId: 1,
              type: RecordType.expense,
              money: Money.parse('35.00'),
              recordTime: now,
              categoryId: 1,
              remark: '唤醒补跑账单 r3',
            ),
          );
          expect((await peerSvc.syncNow()).revision, 3);
        });
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );

        // Advance fake clock past the 4-second Step ② timeout so Pass 1 unblocks and Pass 2 (`_pendingResync`) runs!
        await tester.pump(const Duration(seconds: 5));
        List<String> remarks = const <String>[];
        for (var i = 0; i < 50; i++) {
          remarks = (await tester.runAsync(
            () => appDb.select(appDb.records).get(),
          ))!.map((r) => r.remark).toList();
          if (remarks.contains('超时后仍执行的深链') &&
              remarks.contains('唤醒补跑账单 r3') &&
              fxCallCount >= 2) {
            break;
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(remarks, contains('远端账单 r1'));
        expect(remarks, contains('远端账单 r2'));
        expect(remarks, contains('超时后仍执行的深链'));
        expect(remarks, contains('唤醒补跑账单 r3'));
        expect(fxCallCount, greaterThanOrEqualTo(2));
        expect(reminderScheduler.syncCount, greaterThanOrEqualTo(1));
        expect(widgetBridge.lastSnapshot, isNotNull);

        // Verify `initialStartupSyncPendingProvider` cleared after initial Steps ①-④,
        // AND `silentMaintenanceDepth` did NOT leak (`isInSilentMaintenanceScope == false`)
        // even though Pass 1's `hangForever` never completed!
        expect(container.read(initialStartupSyncPendingProvider), isFalse);
        final appBackupSvc = (await tester.runAsync(
          () => container.read(tallyBackupServiceProvider.future),
        ))!;
        expect(appBackupSvc.isInSilentMaintenanceScope, isFalse);

        // Complete Pass 1's `hangForever` late with a bogus rate and verify ZERO late
        // unguarded DB writes overwrite EUR's valid Pass 2 rate (`0.125000000000`)!
        hangForever.complete(
          FetchedExchangeRates(
            baseCode: 'CNY',
            ratesToAnchor: const <String, String>{'EUR': '0.999000000000'},
            sourceLabel: 'late-stale-fx',
            sourceUrl: 'https://fx.example.test/late',
            fetchedAtMs: now,
          ),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
        final eurRow = await tester.runAsync(
          () => (appDb.select(
            appDb.currencies,
          )..where((t) => t.code.equals('EUR'))).getSingle(),
        );
        expect(eurRow!.rateToAnchor, '0.125000000000');
        expect(appBackupSvc.isInSilentMaintenanceScope, isFalse);

        await _unmountAppCleanly(tester);
      },
    );

    testWidgets(
      'P1-09 + App Lock Gate: external deep-links are queued with zero DB writes while locked and drained upon PIN unlock',
      (tester) async {
        final tempRoot = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('lock_gate_'),
        ))!;
        final now = DateTime(2026, 11, 23, 12).millisecondsSinceEpoch;
        final appDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(() async {
          await tester.runAsync(() async {
            await appDb.close();
            if (await tempRoot.exists()) {
              await tempRoot.delete(recursive: true);
            }
          });
        });

        await tester.runAsync(() async {
          await appDb.select(appDb.accountBooks).get();
          await AppLockService(
            appDb,
            authenticator: InMemoryBiometricAuthenticator(),
          ).enableAppLock(commandId: 'enable-lock-audit', pin: '246810');
        });

        final autoBridge = InMemoryAutoBillBridge(
          initialPendingDeepLink:
              'tallyisle://addbill?type=0&money=66.00&remark=锁屏冷启动深链',
        );
        late WidgetRef capturedRef;

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => appDb),
              biometricAuthenticatorProvider.overrideWithValue(
                InMemoryBiometricAuthenticator(),
              ),
              autoBillBridgeProvider.overrideWithValue(autoBridge),
              reminderSchedulerProvider.overrideWithValue(
                InMemoryReminderScheduler(),
              ),
              backupLocalDirectoryOverrideProvider.overrideWithValue(
                () async => Directory(p.join(tempRoot.path, 'lock_bk')),
              ),
              backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
                () async => Directory(p.join(tempRoot.path, 'lock_att')),
              ),
            ],
            child: Consumer(
              builder: (context, ref, _) {
                capturedRef = ref;
                return const TallyIsleApp();
              },
            ),
          ),
        );
        await _pumpAppFrames(tester, count: 10);

        // Emit a live foreground deep-link while App Lock is STILL locked!
        autoBridge.simulateDeepLink(
          'tallyisle://addbill?type=0&money=88.00&remark=锁屏实时深链',
        );
        await _pumpAppFrames(tester, count: 6);

        // Security invariant: ZERO records written while App Lock is locked!
        final recordsWhileLocked = (await tester.runAsync(
          () => appDb.select(appDb.records).get(),
        ))!;
        expect(recordsWhileLocked, isEmpty);
        expect(capturedRef.read(appLockSessionProvider).isLocked, isTrue);

        // Unlock with PIN -> `_onAppLockUnlocked()` drains both cold-start pending and live deferred deep-links!
        await tester.runAsync(
          () => capturedRef
              .read(appLockSessionProvider.notifier)
              .unlockWithPin('246810'),
        );
        await _pumpAppFrames(tester, count: 8);

        List<String> unlockedRemarks = const <String>[];
        for (var i = 0; i < 40; i++) {
          unlockedRemarks = (await tester.runAsync(
            () => appDb.select(appDb.records).get(),
          ))!.map((r) => r.remark).toList();
          if (unlockedRemarks.contains('锁屏冷启动深链') &&
              unlockedRemarks.contains('锁屏实时深链')) {
            break;
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }

        expect(unlockedRemarks, containsAll(<String>['锁屏冷启动深链', '锁屏实时深链']));

        await _unmountAppCleanly(tester);
      },
    );

    testWidgets(
      'P1-10 + P2-05: root watchDatabaseReplaced resets bankCardMaskProvider, resyncs reminders, evicts dangling detail route, and CurrenciesPage auto-sync stays in silent maintenance scope',
      (tester) async {
        final tempRoot = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('replace_root_'),
        ))!;
        final now = DateTime(2026, 11, 24, 15).millisecondsSinceEpoch;
        final cleanDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        final appDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        addTearDown(() async {
          await tester.runAsync(() async {
            await appDb.close();
            await cleanDb.close();
            if (await tempRoot.exists()) {
              await tempRoot.delete(recursive: true);
            }
          });
        });

        final reminderScheduler = _TrackingReminderScheduler();
        late final Uint8List replacementArchiveBytes;
        late final String danglingRecordId;
        late final int localCardId;

        await tester.runAsync(() async {
          await cleanDb.select(cleanDb.accountBooks).get();
          await appDb.select(appDb.accountBooks).get();

          // Replacement archive has a DIFFERENT bank card at id=1 (should NOT inherit unmasked state!)
          // and does NOT contain `danglingRecordId`.
          await BankCardService(cleanDb).saveBankCard(
            commandId: 'clean-card-1',
            draft: const BankCardDraft(
              cardType: BankCardType.debit,
              cardName: '恢复后他人储蓄卡',
              cardNo: '6222021234567890',
            ),
          );
          final cleanSvc = TallyBackupService(
            cleanDb,
            reminderService: ReminderService(
              cleanDb,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'clean_bk')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'clean_att')),
          );
          replacementArchiveBytes = (await cleanSvc.createBackupBytes()).bytes;

          // Local appDb has card id=1 and a bill `danglingRecordId`.
          localCardId = await BankCardService(appDb).saveBankCard(
            commandId: 'local-card-1',
            draft: const BankCardDraft(
              cardType: BankCardType.debit,
              cardName: '本机旧卡',
              cardNo: '6228480000111122',
            ),
          );
          danglingRecordId = await LedgerService(appDb).saveRecord(
            commandId: 'local-dangling-rec',
            draft: RecordDraft(
              bookId: 1,
              type: RecordType.expense,
              money: Money.parse('42.00'),
              recordTime: now,
              categoryId: 1,
              remark: '即将被换库覆盖的账单',
            ),
          );
        });

        final autoBridge = InMemoryAutoBillBridge();
        late WidgetRef capturedRef;

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => appDb),
              reminderSchedulerProvider.overrideWithValue(reminderScheduler),
              autoBillBridgeProvider.overrideWithValue(autoBridge),
              backupLocalDirectoryOverrideProvider.overrideWithValue(
                () async => Directory(p.join(tempRoot.path, 'app_bk')),
              ),
              backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
                () async => Directory(p.join(tempRoot.path, 'app_att')),
              ),
            ],
            child: Consumer(
              builder: (context, ref, _) {
                capturedRef = ref;
                return const TallyIsleApp();
              },
            ),
          ),
        );
        await _pumpAppFrames(tester, count: 10);

        // 1. User unmasks card id=1 (`isCardMasked(1) == false`) and navigates to `/record/$danglingRecordId/edit`.
        capturedRef.read(bankCardMaskProvider.notifier).toggleCard(localCardId);
        expect(
          capturedRef.read(bankCardMaskProvider).isCardMasked(localCardId),
          isFalse,
        );

        final goRouter =
            tester.widget<MaterialApp>(find.byType(MaterialApp)).routerConfig!
                as GoRouter;
        goRouter.go('/record/$danglingRecordId/edit');
        await _pumpAppFrames(tester, count: 8);
        expect(
          goRouter.routeInformationProvider.value.uri.path,
          '/record/$danglingRecordId/edit',
        );

        final syncCountBeforeReplace = reminderScheduler.syncCount;

        // 2. Replace DB directly through an out-of-band TallyBackupService (NOT via BackupPage UI!)
        // to prove root `db.watchDatabaseReplaced()` handles background/unmounted swaps!
        final externalSvc = TallyBackupService(
          appDb,
          reminderService: ReminderService(
            appDb,
            scheduler: InMemoryReminderScheduler(),
          ),
          localBackupsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'app_bk')),
          attachmentsDirectoryProvider: () async =>
              Directory(p.join(tempRoot.path, 'app_att')),
        );
        var restoreDone = false;
        unawaited(
          externalSvc
              .restoreFromBytes(replacementArchiveBytes)
              .then((_) => restoreDone = true),
        );
        for (var i = 0; i < 60; i++) {
          if (restoreDone &&
              capturedRef
                  .read(bankCardMaskProvider)
                  .isCardMasked(localCardId) &&
              goRouter.routeInformationProvider.value.uri.path == '/') {
            break;
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(restoreDone, isTrue);

        // Security & freshness invariants after root DB replace:
        expect(
          capturedRef.read(bankCardMaskProvider).isCardMasked(localCardId),
          isTrue,
        );
        expect(
          reminderScheduler.syncCount,
          greaterThan(syncCountBeforeReplace),
        );
        expect(goRouter.routeInformationProvider.value.uri.path, '/');

        await _unmountAppCleanly(tester);

        // 3. Verify `CurrenciesPage` auto-sync on open wraps FX write in `runInSilentMaintenanceScope`
        // so opening `/currencies` does NOT trigger spurious dirty auto-backups!
        final fxDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        var fxClosed = false;
        addTearDown(() async {
          if (!fxClosed) {
            fxClosed = true;
            await tester.runAsync(fxDb.close);
          }
        });
        final fxBkDir = Directory(p.join(tempRoot.path, 'fx_bk'));
        late final TallyBackupService fxBackupSvc;

        await tester.runAsync(() async {
          await fxDb.select(fxDb.accountBooks).get();
          await CurrencyService(fxDb).saveCurrency(
            commandId: 'fx-jpy',
            code: 'JPY',
            name: '日元',
            symbol: '¥',
            price: '0.05',
          );
          await CurrencyService(fxDb).saveOnlineRateSettings(
            commandId: 'fx-enable',
            settings: const OnlineRateSettings(
              enabled: true,
              autoSyncOnLaunch: true,
              lastSyncedAtMs: 0,
            ),
          );
          fxBackupSvc = TallyBackupService(
            fxDb,
            reminderService: ReminderService(
              fxDb,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async => fxBkDir,
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'fx_att')),
          );
        });

        var currenciesPageFxSynced = false;
        var sawSilentMaintenanceScope = false;
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => fxDb),
              tallyBackupServiceProvider.overrideWith(
                (ref) async => fxBackupSvc,
              ),
              exchangeRateProviderInstanceProvider.overrideWith(
                (ref) async => _FakeExchangeRateProvider(
                  onFetch: (baseCode) async {
                    currenciesPageFxSynced = true;
                    sawSilentMaintenanceScope =
                        fxBackupSvc.isInSilentMaintenanceScope;
                    return FetchedExchangeRates(
                      baseCode: baseCode,
                      ratesToAnchor: const <String, String>{
                        'JPY': '21.000000000000',
                      },
                      sourceLabel: 'page-fx',
                      sourceUrl: 'https://fx.example.test/jpy',
                      fetchedAtMs: now,
                    );
                  },
                ),
              ),
            ],
            child: const MaterialApp(home: CurrenciesPage()),
          ),
        );
        await _pumpAppFrames(tester, count: 10);

        expect(currenciesPageFxSynced, isTrue);
        expect(sawSilentMaintenanceScope, isTrue);
        expect(fxBackupSvc.isInSilentMaintenanceScope, isFalse);

        await _unmountAppCleanly(tester);
        fxClosed = true;
        await tester.runAsync(fxDb.close);
      },
    );

    testWidgets(
      'A-10 + F-03: launchToQuickRecord=true never executes smartbill/addbill ahead of in-flight Step ① Cloud Sync S3 pull',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final s3 = (await tester.runAsync(_LifecycleS3Server.start))!;
        final tempRoot = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('lifecycle_qlaunch_s3_'),
        ))!;
        var now = DateTime(2026, 12, 1, 9).millisecondsSinceEpoch;
        final peerDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        final appDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        var dbsClosed = false;
        addTearDown(() async {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          if (!dbsClosed) {
            dbsClosed = true;
            await _unmountAppCleanly(tester);
            await tester.runAsync(peerDb.close);
            await tester.runAsync(appDb.close);
          }
          await tester.runAsync(s3.close);
          await tester.runAsync(() async {
            if (tempRoot.existsSync()) {
              await tempRoot.delete(recursive: true);
            }
          });
        });

        await tester.runAsync(() async {
          await peerDb.select(peerDb.accountBooks).get();
          await LedgerService(peerDb).createAsset(
            commandId: 'peer-remote-card',
            name: '云端储蓄卡',
            initial: Money.parse('1000.00'),
          );
          final peerSvc = TallyBackupService(
            peerDb,
            reminderService: ReminderService(
              peerDb,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'peer_bk')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'peer_att')),
          );
          await peerSvc.saveS3Config(s3.buildConfig());
          await peerSvc.setAutoArchiveBackupEnabled(false);
          expect((await peerSvc.syncNow()).revision, 1);

          await appDb.select(appDb.accountBooks).get();
          await AppSettingsService(appDb).saveSettings(
            commandId: 'enable-quick-launch-s3',
            settings: AppSettings.defaults.copyWith(launchToQuickRecord: true),
          );
          final appSvc = TallyBackupService(
            appDb,
            reminderService: ReminderService(
              appDb,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'app_bk')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'app_att')),
          );
          await appSvc.saveS3Config(s3.buildConfig());
          await appSvc.setAutoArchiveBackupEnabled(false);
          await appSvc.updateCloudSyncTriggers(
            syncOnStartup: true,
            syncOnExit: false,
            syncOnIdle: false,
            syncOnSchedule: false,
          );
        });

        final s3PullEntered = Completer<void>();
        final releaseS3Pull = Completer<void>();
        s3.onBeforeGet = (key) async {
          if (key.endsWith('.tally') && !s3PullEntered.isCompleted) {
            s3PullEntered.complete();
            await releaseS3Pull.future;
          }
        };

        // `addbill` references `云端储蓄卡`, which ONLY exists after Step ① S3 pull completes!
        // If `launchToQuickRecord=true` ran `consumeAndExecutePendingDeepLink()` ahead of Step ①,
        // `addbill` would fail with "找不到可用账户：云端储蓄卡" and drop the bill!
        final autoBridge = InMemoryAutoBillBridge(
          initialPendingDeepLink:
              'tallyisle://addbill?type=0&money=36.00&asset1=云端储蓄卡&remark=云端拉取后入账',
        );

        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => appDb),
              autoBillBridgeProvider.overrideWithValue(autoBridge),
              desktopModeOverrideProvider.overrideWithValue(false),
              backupLocalDirectoryOverrideProvider.overrideWithValue(
                () async => Directory(p.join(tempRoot.path, 'app_bk')),
              ),
              backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
                () async => Directory(p.join(tempRoot.path, 'app_att')),
              ),
            ],
            child: const TallyIsleApp(),
          ),
        );

        for (var i = 0; i < 60 && !s3PullEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(s3PullEntered.isCompleted, isTrue);

        // While Step ① S3 pull is paused mid-flight, zero records have been written to appDb!
        final midPullRecords = (await tester.runAsync(
          () => appDb.select(appDb.records).get(),
        ))!;
        expect(midPullRecords, isEmpty);

        // Release Step ① S3 pull and verify `addbill` runs AFTER `云端储蓄卡` is merged,
        // and dismisses the auto-opened blank RecordEditorPage!
        releaseS3Pull.complete();
        List<LedgerRecord> postPullRecords = const <LedgerRecord>[];
        for (var i = 0; i < 60; i++) {
          postPullRecords = (await tester.runAsync(
            () => appDb.select(appDb.records).get(),
          ))!;
          if (postPullRecords.any((r) => r.remark == '云端拉取后入账')) {
            break;
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        await _pumpAppFrames(tester, count: 6);

        expect(postPullRecords.any((r) => r.remark == '云端拉取后入账'), isTrue);
        final remoteCard = (await tester.runAsync(
          () => (appDb.select(
            appDb.assets,
          )..where((t) => t.name.equals('云端储蓄卡'))).getSingle(),
        ))!;
        // 1000.00 - 36.00 = 964.00 (96400 minor)
        expect(remoteCard.balanceMinor, BigInt.from(96400));
        expect(find.byType(RecordEditorPage), findsNothing);

        await _unmountAppCleanly(tester);
        dbsClosed = true;
        await tester.runAsync(peerDb.close);
        await tester.runAsync(appDb.close);
      },
    );

    testWidgets(
      'A-10 + F-03 + A-04: AppLock unlock mid-S3-pull followed by immediate background re-lock never executes addbill/confirm_draft prematurely or while re-locked',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final s3 = (await tester.runAsync(_LifecycleS3Server.start))!;
        final tempRoot = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('lifecycle_unlock_relock_s3_'),
        ))!;
        final now = DateTime(2026, 12, 2, 9).millisecondsSinceEpoch;
        final peerDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        final appDb = AppDatabase(NativeDatabase.memory(), nowMs: () => now);
        var dbsClosed = false;
        addTearDown(() async {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          if (!dbsClosed) {
            dbsClosed = true;
            await _unmountAppCleanly(tester);
            await tester.runAsync(peerDb.close);
            await tester.runAsync(appDb.close);
          }
          await tester.runAsync(s3.close);
          await tester.runAsync(() async {
            if (tempRoot.existsSync()) {
              await tempRoot.delete(recursive: true);
            }
          });
        });

        late final int seededDraftId;
        await tester.runAsync(() async {
          await peerDb.select(peerDb.accountBooks).get();
          await LedgerService(peerDb).createAsset(
            commandId: 'peer-card-relock',
            name: '云端储蓄卡',
            initial: Money.parse('500.00'),
          );
          final peerAutoSvc = AutoBillService(
            peerDb,
            bridge: InMemoryAutoBillBridge(),
          );
          seededDraftId = (await peerAutoSvc.ingestSmartText(
            commandId: 'seed-draft-relock',
            text: '瑞幸咖啡花了18.50元',
            autoConfirm: false,
          )).draftId!;
          final peerSvc = TallyBackupService(
            peerDb,
            reminderService: ReminderService(
              peerDb,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'peer_bk')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'peer_att')),
          );
          await peerSvc.saveS3Config(s3.buildConfig());
          await peerSvc.setAutoArchiveBackupEnabled(false);
          expect((await peerSvc.syncNow()).revision, 1);

          await appDb.select(appDb.accountBooks).get();
          await AppSettingsService(appDb).saveSettings(
            commandId: 'enable-qlaunch-relock',
            settings: AppSettings.defaults.copyWith(launchToQuickRecord: true),
          );
          await AppLockService(appDb).enableAppLock(
            commandId: 'enable-lock-relock',
            pin: '2580',
            timeoutSeconds: 0,
          );
          final appSvc = TallyBackupService(
            appDb,
            reminderService: ReminderService(
              appDb,
              scheduler: InMemoryReminderScheduler(),
            ),
            localBackupsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'app_bk')),
            attachmentsDirectoryProvider: () async =>
                Directory(p.join(tempRoot.path, 'app_att')),
          );
          await appSvc.saveS3Config(s3.buildConfig());
          await appSvc.setAutoArchiveBackupEnabled(false);
          await appSvc.updateCloudSyncTriggers(
            syncOnStartup: true,
            syncOnExit: false,
            syncOnIdle: false,
            syncOnSchedule: false,
          );
        });

        final s3PullEntered = Completer<void>();
        final releaseS3Pull = Completer<void>();
        s3.onBeforeGet = (key) async {
          if (key.endsWith('.tally') && !s3PullEntered.isCompleted) {
            s3PullEntered.complete();
            await releaseS3Pull.future;
          }
        };

        final autoBridge = InMemoryAutoBillBridge(
          initialPendingDeepLink:
              'tallyisle://addbill?type=0&money=30.00&asset1=云端储蓄卡&remark=解锁后切后台再恢复',
          initialPromptActions: <AutoBillPromptActionEvent>[
            AutoBillPromptActionEvent(
              action: AutoBillPromptActionKind.confirmDraft,
              draftId: seededDraftId,
              actionAtMs: now,
            ),
          ],
        );

        late WidgetRef capturedRef;
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              databaseProvider.overrideWith((ref) async => appDb),
              autoBillBridgeProvider.overrideWithValue(autoBridge),
              desktopModeOverrideProvider.overrideWithValue(false),
              backupLocalDirectoryOverrideProvider.overrideWithValue(
                () async => Directory(p.join(tempRoot.path, 'app_bk')),
              ),
              backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
                () async => Directory(p.join(tempRoot.path, 'app_att')),
              ),
            ],
            child: Consumer(
              builder: (context, ref, _) {
                capturedRef = ref;
                return const TallyIsleApp();
              },
            ),
          ),
        );

        for (var i = 0; i < 60 && !s3PullEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(s3PullEntered.isCompleted, isTrue);
        expect(capturedRef.read(appLockSessionProvider).isLocked, isTrue);

        // 1. User unlocks PIN *while* Step ① S3 pull is still paused mid-flight!
        await tester.runAsync(
          () => capturedRef
              .read(appLockSessionProvider.notifier)
              .unlockWithPin('2580'),
        );
        await _pumpAppFrames(tester, count: 6);
        expect(capturedRef.read(appLockSessionProvider).isLocked, isFalse);
        // Neither `addbill` nor `confirm_draft` ran ahead of S3 pull, and blank RecordEditorPage did NOT flash!
        expect(find.byType(RecordEditorPage), findsNothing);
        expect(
          (await tester.runAsync(() => appDb.select(appDb.records).get()))!,
          isEmpty,
        );

        // 2. User immediately backgrounds the app (`timeoutSeconds == 0` -> re-locks!) BEFORE Step ① finishes!
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        expect(
          capturedRef
              .read(appLockSessionProvider.notifier)
              .evaluateEffectiveLocked(),
          isTrue,
        );

        // 3. Step ① S3 pull completes while the app is backgrounded & re-locked:
        // external inputs MUST NOT execute while AppLock is locked!
        s3.onBeforeGet = null;
        releaseS3Pull.complete();
        for (
          var i = 0;
          i < 60 && capturedRef.read(initialStartupSyncPendingProvider);
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(capturedRef.read(initialStartupSyncPendingProvider), isFalse);
        expect(capturedRef.read(appLockSessionProvider).isLocked, isTrue);
        expect(
          (await tester.runAsync(() => appDb.select(appDb.records).get()))!,
          isEmpty,
        );

        // 4. User returns to foreground and unlocks PIN a second time -> both `addbill` (on merged `云端储蓄卡`)
        // and `confirm_draft` (on merged remote draft) execute cleanly!
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        await tester.runAsync(
          () => capturedRef
              .read(appLockSessionProvider.notifier)
              .unlockWithPin('2580'),
        );
        await _pumpAppFrames(tester, count: 8);
        List<LedgerRecord> finalRecords = const <LedgerRecord>[];
        for (var i = 0; i < 60; i++) {
          finalRecords = (await tester.runAsync(
            () => appDb.select(appDb.records).get(),
          ))!;
          if (finalRecords.length >= 2) break;
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        await _pumpAppFrames(tester, count: 6);

        expect(finalRecords, hasLength(2));
        expect(finalRecords.any((r) => r.remark == '解锁后切后台再恢复'), isTrue);
        expect(
          finalRecords.any((r) => r.moneyMinor == BigInt.from(1850)),
          isTrue,
        );
        final remoteCard = (await tester.runAsync(
          () => (appDb.select(
            appDb.assets,
          )..where((t) => t.name.equals('云端储蓄卡'))).getSingle(),
        ))!;
        expect(remoteCard.balanceMinor, BigInt.from(47000));
        expect(find.byType(RecordEditorPage), findsNothing);

        await _unmountAppCleanly(tester);
        dbsClosed = true;
        await tester.runAsync(peerDb.close);
        await tester.runAsync(appDb.close);
      },
    );
  });
}
