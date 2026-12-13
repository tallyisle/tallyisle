import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart'
    show BooleanExpressionOperators, Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/automation/auto_bill_service.dart';
import 'package:tallyisle/data/automation/ocr_service.dart';
import 'package:tallyisle/data/automation/url_scheme_service.dart';
import 'package:tallyisle/data/automation/widget_snapshot_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_lock_rules.dart'
    show AppLockConfig, appLockPreferenceKey;
import 'package:tallyisle/domain/rules/app_settings_rules.dart'
    show AppSettings, appSettingsPreferenceKey;
import 'package:tallyisle/domain/rules/auto_map_rules.dart';
import 'package:tallyisle/domain/rules/currency_rates.dart'
    show rateToAnchorFromPrice;
import 'package:tallyisle/domain/rules/ocr_bill_rules.dart';
import 'package:tallyisle/domain/rules/smart_bill_nlp_rules.dart';
import 'package:tallyisle/domain/rules/template_card_rules.dart'
    show BankCardType;
import 'package:tallyisle/domain/rules/url_scheme_rules.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';
import 'package:tallyisle/platform/files.dart' show Capability;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase db;
  late LedgerService ledger;
  var seq = 0;
  String cmd() => 'auto-svc-cmd-${seq++}';

  final fixedNow = DateTime(2026, 11, 11, 14, 0, 0);

  setUp(() {
    db = AppDatabase(
      NativeDatabase.memory(),
      nowMs: () => fixedNow.millisecondsSinceEpoch,
    );
    ledger = LedgerService(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('UrlSchemeService (docs/modules/url-scheme-widgets.md R1..R3)', () {
    test(
      'executes navigation URIs and resolves named book on annual stats',
      () async {
        final book2Id = await db
            .into(db.accountBooks)
            .insert(
              AccountBooksCompanion.insert(
                name: '旅行账本',
                createDate: fixedNow.millisecondsSinceEpoch,
              ),
            );

        final service = UrlSchemeService(db, ledgerService: ledger);
        final res = await service.executeUri(
          'tallyisle://stat?year=2026&book=旅行账本',
          commandId: cmd(),
        );
        expect(res.action, UrlSchemeAction.stat);
        expect(res.resolvedBookId, book2Id);
        expect(res.targetRoute, '/stats/annual?year=2026&bookId=$book2Id');

        final pref = await (db.select(
          db.preferences,
        )..where((t) => t.key.equals(prefKeyCurrentBookId))).getSingle();
        expect(pref.value, '$book2Id');
      },
    );

    test(
      'executes direct addbill with category path, asset, discount, tags, and ADR-009 idempotency',
      () async {
        final cardId = await ledger.createAsset(
          commandId: cmd(),
          name: '招商储蓄卡',
          initial: Money.minor(BigInt.from(100000)),
        );
        final foodCat =
            await (db.select(db.recordCategories)..where(
                  (t) => t.name.equals('餐饮') & t.accountBookId.equals(1),
                ))
                .getSingle();
        final coffeeCatId = await db
            .into(db.recordCategories)
            .insert(
              RecordCategoriesCompanion.insert(
                name: '咖啡',
                type: RecordType.expense,
                parentCatId: Value(foodCat.id),
                accountBookId: 1,
              ),
            );
        await db
            .into(db.tags)
            .insert(TagsCompanion.insert(tagId: 'tag-coffee', name: '提神'));

        final service = UrlSchemeService(db, ledgerService: ledger);
        const uri =
            'tallyisle://addbill?type=0&money=22.00&discount=3.50'
            '&category=餐饮>咖啡&asset1=招商储蓄卡&remark=生椰拿铁&tags=提神';
        final fixedCmd = cmd();

        final r1 = await service.executeUri(uri, commandId: fixedCmd);
        expect(r1.wroteRecord, isTrue);
        expect(r1.resolvedBookId, 1);

        // Idempotent retry with identical commandId + URI
        final r2 = await service.executeUri(uri, commandId: fixedCmd);
        expect(r2.createdRecordId, r1.createdRecordId);

        // Conflicting payload with same commandId must fail
        await expectLater(
          () => service.executeUri(
            'tallyisle://addbill?type=0&money=99.00',
            commandId: fixedCmd,
          ),
          throwsA(
            isA<Failure>().having((f) => f.code, 'code', FailureCode.conflict),
          ),
        );

        final record = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(r1.createdRecordId!))).getSingle();
        expect(
          record.moneyMinor,
          BigInt.from(1850),
        ); // net 22.00 - 3.50 = 18.50
        expect(record.discountMinor, BigInt.from(350));
        expect(record.recordCatId, coffeeCatId);
        expect(record.assetId, cardId);
        expect(record.remark, '生椰拿铁');

        final updatedAsset = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(cardId))).getSingle();
        expect(
          updatedAsset.balanceMinor,
          BigInt.from(98150),
        ); // 1000.00 - 18.50

        final tagLinks = await (db.select(
          db.tagRecords,
        )..where((t) => t.recordId.equals(r1.createdRecordId!))).get();
        expect(tagLinks.map((t) => t.tagId).toList(), ['tag-coffee']);
      },
    );

    test(
      'executes transfer addbill with fee child and foreign-currency snapshot',
      () async {
        await db
            .into(db.currencies)
            .insert(
              CurrenciesCompanion.insert(
                code: 'USD',
                name: '美元',
                symbol: r'$',
                rateToAnchor: rateToAnchorFromPrice('7.20'),
                anchorCode: 'CNY',
              ),
            );
        final bankId = await ledger.createAsset(
          commandId: cmd(),
          name: '工商卡',
          initial: Money.minor(BigInt.from(500000)),
        );
        final walletId = await ledger.createAsset(
          commandId: cmd(),
          name: '零钱包',
          initial: Money.minor(BigInt.from(10000)),
        );
        final usdCardId = await ledger.createAsset(
          commandId: cmd(),
          name: '美元账户',
          currency: 'USD',
          initial: Money.minor(BigInt.from(20000), 'USD'),
        );

        final service = UrlSchemeService(db, ledgerService: ledger);
        final trRes = await service.executeUri(
          'tallyisle://addbill?type=2&money=1000.00&fee=1.50&asset1=工商卡&asset2=零钱包&remark=提现充值',
          commandId: cmd(),
        );
        expect(trRes.wroteRecord, isTrue);

        final bank = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(bankId))).getSingle();
        final wallet = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(walletId))).getSingle();
        expect(bank.balanceMinor, BigInt.from(399850)); // 5000 - 1000 - 1.50
        expect(wallet.balanceMinor, BigInt.from(110000)); // 100 + 1000

        // Foreign currency expense writes CurrencySnapshot
        final fxRes = await service.executeUri(
          'tallyisle://addbill?type=0&money=10.00&category=购物&asset1=美元账户&remark=订阅软件',
          commandId: cmd(),
        );
        final fxRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(fxRes.createdRecordId!))).getSingle();
        final snap = RecordExtra.parse(fxRow.extraInfo).currency;
        expect(snap, isNotNull);
        expect(snap!.assetCode, 'USD');
        expect(snap.baseCode, 'CNY');
        expect(
          snap.baseAmount,
          BigInt.from(7200),
        ); // 10.00 USD * 7.20 = 72.00 CNY

        final usdAfter = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(usdCardId))).getSingle();
        expect(usdAfter.balanceMinor, BigInt.from(19000));

        // Unknown explicit category or asset fails cleanly
        await expectLater(
          () => service.executeUri(
            'tallyisle://addbill?type=0&money=12.00&category=不存在的分类',
            commandId: cmd(),
          ),
          throwsA(isA<Failure>()),
        );

        // Legacy yyjz:// scheme is rejected cleanly
        await expectLater(
          () => service.executeUri('yyjz://home', commandId: cmd()),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.validation)
                .having(
                  (f) => f.message,
                  'message',
                  contains('仅支持 tallyisle://'),
                ),
          ),
        );
        await expectLater(
          () => service.executeUri(
            'yyjz://addbill?type=0&money=22.00',
            commandId: cmd(),
          ),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.validation)
                .having(
                  (f) => f.message,
                  'message',
                  contains('仅支持 tallyisle://'),
                ),
          ),
        );
      },
    );
  });

  group(
    'WidgetSnapshotService & AppWidgetBridge (docs/modules/url-scheme-widgets.md R4, R5)',
    () {
      test(
        'computes exact BigInt period/today/budget snapshot and wires MethodChannel',
        () async {
          final foodCat =
              await (db.select(db.recordCategories)..where(
                    (t) => t.name.equals('餐饮') & t.accountBookId.equals(1),
                  ))
                  .getSingle();
          final salaryCat =
              await (db.select(db.recordCategories)..where(
                    (t) => t.name.equals('工资') & t.accountBookId.equals(1),
                  ))
                  .getSingle();

          // Yesterday expense: 120.00
          await ledger.saveRecord(
            commandId: cmd(),
            draft: RecordDraft(
              type: RecordType.expense,
              money: Money.minor(BigInt.from(12000)),
              bookId: 1,
              recordTime: DateTime(2026, 11, 10, 12, 0).millisecondsSinceEpoch,
              categoryId: foodCat.id,
              remark: '聚餐',
            ),
          );
          // Today expense: 35.50
          await ledger.saveRecord(
            commandId: cmd(),
            draft: RecordDraft(
              type: RecordType.expense,
              money: Money.minor(BigInt.from(3550)),
              bookId: 1,
              recordTime: DateTime(2026, 11, 11, 9, 30).millisecondsSinceEpoch,
              categoryId: foodCat.id,
              remark: '早餐',
            ),
          );
          // Period income: 5000.00
          await ledger.saveRecord(
            commandId: cmd(),
            draft: RecordDraft(
              type: RecordType.income,
              money: Money.minor(BigInt.from(500000)),
              bookId: 1,
              recordTime: DateTime(2026, 11, 5, 10, 0).millisecondsSinceEpoch,
              categoryId: salaryCat.id,
              remark: '薪资',
            ),
          );
          // Monthly total budget: 2000.00 for section "2026-11"
          await db
              .into(db.budgets)
              .insert(
                BudgetsCompanion.insert(
                  id: const Value(1),
                  budgetType: 0,
                  recordCatId: noRef,
                  amountMinor: BigInt.from(200000),
                  bookId: 1,
                  section: '2026-11',
                  createDate: fixedNow.millisecondsSinceEpoch,
                ),
              );

          Map<Object?, Object?>? capturedWirePayload;
          const testChannel = MethodChannel('com.tallyisle/test_widgets');
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(testChannel, (call) async {
                if (call.method == 'updateWidgetSnapshot') {
                  capturedWirePayload = call.arguments as Map<Object?, Object?>;
                  return {'quick_add': 1, 'month_summary': 2, 'month_bar': 1};
                }
                if (call.method == 'requestPinWidget') {
                  return true;
                }
                return null;
              });
          addTearDown(
            () => TestDefaultBinaryMessengerBinding
                .instance
                .defaultBinaryMessenger
                .setMockMethodCallHandler(testChannel, null),
          );

          final bridge = MethodChannelAppWidgetBridge(channel: testChannel);
          final widgetService = WidgetSnapshotService(db, bridge: bridge);
          final (snapshot, counts) = await widgetService.syncToPlatform(
            now: fixedNow,
          );

          expect(snapshot.bookName, '日常账本');
          expect(snapshot.periodLabel, '2026年11月');
          expect(snapshot.expenseMinor, BigInt.from(15550)); // 155.50
          expect(snapshot.incomeMinor, BigInt.from(500000)); // 5000.00
          expect(snapshot.balanceMinor, BigInt.from(484450)); // 4844.50
          expect(snapshot.todayExpenseMinor, BigInt.from(3550)); // 35.50
          expect(
            snapshot.budgetRemainingMinor,
            BigInt.from(184450),
          ); // 2000 - 155.50 = 1844.50
          expect(counts[DesktopWidgetKind.monthSummary], 2);

          expect(capturedWirePayload?['expenseMinor'], '15550');
          expect(capturedWirePayload?['expenseFormatted'], '155.50');
          expect(capturedWirePayload?['budgetRemainingFormatted'], '1844.50');
        },
      );
    },
  );

  group(
    'AutoBillService & .penny auto_map compatibility (docs/modules/auto-bill-ocr.md R1, R2)',
    () {
      test(
        'reports honest accessibility status and ingests/confirms .penny rules & drafts into LedgerService',
        () async {
          final bankAssetId = await ledger.createAsset(
            commandId: cmd(),
            name: '招商储蓄卡',
            initial: Money.minor(BigInt.from(200000)),
          );
          final shopCat =
              await (db.select(db.recordCategories)..where(
                    (t) => t.name.equals('购物') & t.accountBookId.equals(1),
                  ))
                  .getSingle();

          final bridge = InMemoryAutoBillBridge(
            status: const AccessibilityBridgeStatus.android(enabled: false),
          );
          final service = AutoBillService(
            db,
            ledgerService: ledger,
            bridge: bridge,
          );
          addTearDown(bridge.dispose);

          expect((await service.getAccessibilityStatus()).statusLabel, '未开启');
          bridge.status = const AccessibilityBridgeStatus.android(
            enabled: true,
          );
          expect((await service.getAccessibilityStatus()).statusLabel, '已开启');

          // Seed a raw .penny imported rule row and a raw .penny KEY_DRAFT row
          await db
              .into(db.autoMaps)
              .insert(
                AutoMapsCompanion.insert(
                  key: '山姆会员商店',
                  mapInfo: Value(
                    jsonEncode({
                      'mapAssetId': bankAssetId,
                      'mapCategoryId': shopCat.id,
                    }),
                  ),
                ),
              );
          final pennyDraftId = await db
              .into(db.autoMaps)
              .insert(
                AutoMapsCompanion.insert(
                  key: autoMapDraftKey,
                  draft: const Value(
                    '{"bt":0,"money":128.8,"discf":8.8,"date":1762840000000,'
                    '"app":"com.tencent.mm","remark":["山姆会员商店","生鲜采购"],'
                    '"a1":"微信","cate":"购物","isrefund":false}',
                  ),
                ),
              );

          final rules = await service.listRules();
          expect(rules, hasLength(1));
          expect(rules.single.key, '山姆会员商店');
          expect(rules.single.info.mapAssetId, bankAssetId);
          expect(rules.single.info.mapCategoryId, shopCat.id);

          final draftsBefore = await service.listDrafts();
          expect(draftsBefore, hasLength(1));
          expect(draftsBefore.single.money.storageMinor, BigInt.from(12880));
          expect(draftsBefore.single.discount?.storageMinor, BigInt.from(880));

          final confirmCmd = cmd();
          final recordId = await service.confirmDraft(
            commandId: confirmCmd,
            draftId: pennyDraftId,
            learnRule: true,
            ruleKeyword: '山姆生鲜',
          );
          // Idempotent retry returns identical recordId without error
          expect(
            await service.confirmDraft(
              commandId: confirmCmd,
              draftId: pennyDraftId,
              learnRule: true,
              ruleKeyword: '山姆生鲜',
            ),
            recordId,
          );

          // KEY_DRAFT is deleted, learned rule is added, and record + asset balance are updated
          expect(await service.listDrafts(), isEmpty);
          expect(
            (await service.listRules()).map((r) => r.key),
            contains('山姆生鲜'),
          );

          final savedRecord = await (db.select(
            db.records,
          )..where((t) => t.recordId.equals(recordId))).getSingle();
          expect(
            savedRecord.moneyMinor,
            BigInt.from(12000),
          ); // 128.80 - 8.80 = 120.00
          expect(savedRecord.discountMinor, BigInt.from(880));
          expect(savedRecord.assetId, bankAssetId);
          expect(savedRecord.recordCatId, shopCat.id);

          final assetAfter = await (db.select(
            db.assets,
          )..where((t) => t.id.equals(bankAssetId))).getSingle();
          expect(
            assetAfter.balanceMinor,
            BigInt.from(188000),
          ); // 2000 - 120 = 1880
        },
      );

      test(
        'deduplicates repeated captured payment notifications within time bucket',
        () async {
          final bridge = InMemoryAutoBillBridge(
            initialCapturedEvents: [
              const CapturedPaymentEvent(
                packageName: 'com.eg.android.AlipayGphone',
                rawText: '支付宝通知：付款 ¥15.00，商户：麦当劳',
                capturedAtMs: 1762845001000,
              ),
              const CapturedPaymentEvent(
                packageName: 'com.eg.android.AlipayGphone',
                rawText: '支付宝通知：付款 ¥15.00，商户：麦当劳',
                capturedAtMs: 1762845003000,
              ),
              const CapturedPaymentEvent(
                packageName: 'com.eg.android.AlipayGphone',
                rawText: '无金额普通系统提示',
                capturedAtMs: 1762845004000,
              ),
            ],
          );
          final service = AutoBillService(
            db,
            ledgerService: ledger,
            bridge: bridge,
          );
          addTearDown(bridge.dispose);

          await service.ingestCapturedEvents();
          final drafts = await service.listDrafts();
          expect(drafts, hasLength(1));
          expect(drafts.single.money.storageMinor, BigInt.from(1500));
        },
      );
    },
  );

  group(
    'OcrService & Pluggable OcrProvider (docs/modules/auto-bill-ocr.md R3, R4, ADR-017)',
    () {
      test(
        'defaults to explicit 未配置 and refuses fake image OCR until configured',
        () async {
          final ocr = OcrService(db, ledgerService: ledger);
          final initialProvider = await ocr.getProvider();
          expect(initialProvider.isConfigured, isFalse);
          expect(initialProvider.statusLabel, '未配置');

          await expectLater(
            () => ocr.recognizeImageToCandidates(Uint8List.fromList([1, 2, 3])),
            throwsA(
              isA<Failure>().having(
                (f) => f.code,
                'code',
                FailureCode.unsupportedCapability,
              ),
            ),
          );
        },
      );

      test(
        'ConfigurableHttpOcrProvider posts to real loopback HTTP server and confirms batch atomically',
        () async {
          final previousOverrides = HttpOverrides.current;
          HttpOverrides.global = null;
          addTearDown(() => HttpOverrides.global = previousOverrides);

          String? receivedAuth;
          Map<String, Object?>? receivedJson;

          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));
          server.listen((HttpRequest req) async {
            receivedAuth = req.headers.value(HttpHeaders.authorizationHeader);
            final body = await utf8.decoder.bind(req).join();
            receivedJson = (jsonDecode(body) as Map).cast<String, Object?>();
            req.response
              ..statusCode = 200
              ..headers.contentType = ContentType.json
              ..write(
                jsonEncode({
                  'lines': [
                    '2026年11月',
                    '11月10日 09:00',
                    '瑞幸咖啡',
                    '-18.50',
                    '11月11日 19:00',
                    '滴滴打车',
                    '-32.00',
                  ],
                }),
              );
            await req.response.close();
          });

          final cardId = await ledger.createAsset(
            commandId: cmd(),
            name: '交通卡',
            initial: Money.minor(BigInt.from(50000)),
          );

          final ocr = OcrService(db, ledgerService: ledger);
          await ocr.saveConfig(
            commandId: cmd(),
            config: OcrEndpointConfig(
              endpointUrl: 'http://127.0.0.1:${server.port}/v1/ocr',
              apiKey: 'test-key-123',
            ),
          );

          final activeProvider = await ocr.getProvider();
          expect(activeProvider.isConfigured, isTrue);
          expect(activeProvider.statusLabel, '已配置');

          final sampleBytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47]);
          final (_, candidates) = await ocr.recognizeImageToCandidates(
            sampleBytes,
            fileName: 'wechat_bills.png',
            now: fixedNow,
          );
          expect(receivedAuth, 'Bearer test-key-123');
          expect(receivedJson?['image_base64'], base64Encode(sampleBytes));
          expect(receivedJson?['file_name'], 'wechat_bills.png');
          expect(candidates, hasLength(2));
          expect(candidates[0].money.storageMinor, BigInt.from(1850));
          expect(candidates[1].money.storageMinor, BigInt.from(3200));

          // Atomic rollback check: if second candidate has invalid assetId, 0 records are written
          await expectLater(
            () => ocr.confirmCandidates(
              commandId: cmd(),
              candidates: [
                candidates[0],
                candidates[1].copyWith(assetId: 999999),
              ],
            ),
            throwsA(isA<Failure>()),
          );
          expect(await db.select(db.records).get(), isEmpty);

          // Valid batch confirm writes both records and updates defaultAssetId balance
          final batchCmd = cmd();
          final ids = await ocr.confirmCandidates(
            commandId: batchCmd,
            candidates: candidates,
            defaultAssetId: cardId,
          );
          expect(ids, hasLength(2));
          // Idempotent retry
          expect(
            await ocr.confirmCandidates(
              commandId: batchCmd,
              candidates: candidates,
              defaultAssetId: cardId,
            ),
            ids,
          );

          final cardAfter = await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cardId))).getSingle();
          expect(
            cardAfter.balanceMinor,
            BigInt.from(44950),
          ); // 500.00 - 18.50 - 32.00 = 449.50
        },
      );
    },
  );

  group('Smart auto-bookkeeping: tiered ingest, undo, batch, prompts', () {
    late int walletId;
    late int foodCatId;
    late int shopCatId;
    late InMemoryAutoBillBridge bridge;
    late AutoBillService service;
    var changes = 0;

    Future<BigInt> balanceOf(int id) async => (await (db.select(
      db.assets,
    )..where((t) => t.id.equals(id))).getSingle()).balanceMinor;

    setUp(() async {
      changes = 0;
      walletId = await ledger.createAsset(
        commandId: cmd(),
        name: '微信钱包',
        initial: Money.minor(BigInt.from(50000)),
      );
      foodCatId =
          (await (db.select(db.recordCategories)..where(
                    (t) => t.name.equals('餐饮') & t.accountBookId.equals(1),
                  ))
                  .getSingle())
              .id;
      shopCatId =
          (await (db.select(db.recordCategories)..where(
                    (t) => t.name.equals('购物') & t.accountBookId.equals(1),
                  ))
                  .getSingle())
              .id;
      bridge = InMemoryAutoBillBridge(
        status: const AccessibilityBridgeStatus.android(enabled: true),
        notificationListenerStatus:
            const AutoBillPermissionStatus.notificationListener(enabled: true),
        overlayStatus: const AutoBillPermissionStatus.overlay(granted: false),
      );
      service = AutoBillService(
        db,
        ledgerService: ledger,
        bridge: bridge,
        afterChange: () async => changes++,
      );
      await service.saveRule(
        commandId: cmd(),
        key: '瑞幸',
        info: AutoMapInfo(mapCategoryId: foodCatId, mapAssetId: walletId),
      );
      await service.saveRule(
        commandId: cmd(),
        key: '全家',
        info: AutoMapInfo(mapCategoryId: shopCatId),
      );
      await service.saveRule(
        commandId: cmd(),
        key: '星巴克',
        info: AutoMapInfo(
          mapCategoryId: foodCatId,
          mapAssetId: walletId,
          allowAutoConfirm: false,
        ),
      );
    });

    tearDown(() => bridge.dispose());

    test(
      'drafts by default, auto-confirms only when gate passes, dedupes cross-channel, undo restores draft',
      () async {
        expect(await service.getSettings(), const AutoBillSettings());
        expect(
          (await service.getNotificationListenerStatus()).statusLabel,
          '已开启',
        );
        expect((await service.getOverlayPermissionStatus()).statusLabel, '未授权');

        // 1. Global auto-confirm OFF → draft + notification prompt.
        final first = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '微信支付\n瑞幸咖啡\n-¥18.50',
          packageName: 'com.tencent.mm',
          capturedAtMs: 1762845000000,
          channel: 'notification',
        );
        expect(first.kind, AutoBillIngestKind.draftQueued);
        expect(first.categoryId, foodCatId);
        expect(first.assetId, walletId);
        expect(bridge.prompts.single.promptKind, 'draft');
        expect(bridge.prompts.single.promptMode, 'notification');
        expect(bridge.prompts.single.amountFormatted, '18.50');
        expect(bridge.prompts.single.categoryName, '餐饮');
        expect(bridge.prompts.single.assetName, '微信钱包');
        expect(bridge.prompts.single.toMap()['draftId'], first.draftId);
        expect(changes, 1);

        // 2. Enable 熟店自动入账 + overlay; native receives pick lists.
        await service.saveSettings(
          commandId: cmd(),
          settings: const AutoBillSettings(
            autoConfirmMatchedRules: true,
            promptMode: AutoBillPromptMode.overlay,
          ),
        );
        expect((await service.getSettings()).autoConfirmMatchedRules, isTrue);
        final synced = bridge.lastSyncedConfig!.toMap();
        expect(synced['promptMode'], 'overlay');
        expect(synced['enableNotificationCapture'], isTrue);
        final cats = synced['categories']! as List;
        expect(
          (cats.first as Map).keys,
          containsAll(<String>['id', 'name', 'type', 'parentId']),
        );
        expect(
          synced['assets'],
          anyElement(equals({'id': walletId, 'name': '微信钱包'})),
        );

        // 3. Rule category + account resolved → booked directly.
        final auto = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '微信支付\n瑞幸咖啡\n-¥25.00',
          packageName: 'com.tencent.mm',
          capturedAtMs: 1762846000000,
          channel: 'notification',
        );
        expect(auto.kind, AutoBillIngestKind.autoConfirmed);
        final rec = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(auto.recordId!))).getSingle();
        expect(rec.moneyMinor, BigInt.from(2500));
        expect(rec.recordCatId, foodCatId);
        expect(rec.assetId, walletId);
        expect(await balanceOf(walletId), BigInt.from(47500));
        expect(bridge.prompts.last.promptKind, 'auto_confirmed');
        expect(bridge.prompts.last.recordId, auto.recordId);
        expect(bridge.prompts.last.promptMode, 'overlay');

        // 4. Accessibility twin 3 s later (different wording) → merged.
        final twin = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '付款成功 瑞幸咖啡(中关村店) 付款金额 25.00元',
          packageName: 'com.tencent.mm',
          capturedAtMs: 1762846003000,
          channel: 'accessibility',
        );
        expect(twin.kind, AutoBillIngestKind.duplicate);
        expect(twin.recordId, auto.recordId);
        // Same-channel re-delivery of identical text → merged.
        final again = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '微信支付\n瑞幸咖啡\n-¥25.00',
          packageName: 'com.tencent.mm',
          capturedAtMs: 1762846001000,
          channel: 'notification',
        );
        expect(again.kind, AutoBillIngestKind.duplicate);
        expect(await db.select(db.records).get(), hasLength(1));

        // 5. Rule without account / rule switched off → draft (gate refuses).
        final noAccount = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '支付宝 付款 ¥12.00 商户：全家便利店',
          packageName: 'com.eg.android.AlipayGphone',
          capturedAtMs: 1762847000000,
        );
        expect(noAccount.kind, AutoBillIngestKind.draftQueued);
        final ruleOff = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '微信支付\n星巴克\n-¥36.00',
          packageName: 'com.tencent.mm',
          capturedAtMs: 1762848000000,
        );
        expect(ruleOff.kind, AutoBillIngestKind.draftQueued);

        // Compat wrapper never auto-confirms.
        final compatId = await service.ingestPaymentText(
          commandId: cmd(),
          rawText: '微信支付\n瑞幸咖啡\n-¥9.90',
          packageName: 'com.tencent.mm',
          capturedAtMs: 1762849000000,
        );
        expect(compatId, isNotNull);
        expect(await db.select(db.records).get(), hasLength(1));

        // 6. Undo auto-confirmed bill → record deleted, balance restored,
        // draft restored; idempotent.
        final undoCmd = cmd();
        final restoredId = await service.undoAutoConfirmedRecord(
          commandId: undoCmd,
          recordId: auto.recordId!,
        );
        expect(
          await service.undoAutoConfirmedRecord(
            commandId: undoCmd,
            recordId: auto.recordId!,
          ),
          restoredId,
        );
        expect(
          await service.undoAutoConfirmedRecord(
            commandId: cmd(),
            recordId: auto.recordId!,
          ),
          restoredId,
        );
        expect(await db.select(db.records).get(), isEmpty);
        expect(await balanceOf(walletId), BigInt.from(50000));
        final restored = (await service.listDrafts()).firstWhere(
          (d) => d.id == restoredId,
        );
        expect(restored.money.storageMinor, BigInt.from(2500));
        expect(restored.categoryId, foodCatId);
        expect(restored.assetId, walletId);
        expect(restored.sourceApp, '微信');
        await expectLater(
          service.undoAutoConfirmedRecord(
            commandId: cmd(),
            recordId: 'missing-record',
          ),
          throwsA(isA<Failure>()),
        );

        // 7. Prompt actions: confirm with overrides, ignore, edit routes.
        final confirmRes = await service.executePromptAction(
          AutoBillPromptActionEvent(
            action: AutoBillPromptActionKind.confirmDraft,
            draftId: first.draftId,
            remark: '生椰拿铁',
            actionAtMs: 1,
          ),
        );
        final confirmed = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(confirmRes.recordId!))).getSingle();
        expect(confirmed.remark, '生椰拿铁');
        expect(await balanceOf(walletId), BigInt.from(48150));

        bridge.simulatePromptAction(
          AutoBillPromptActionEvent(
            action: AutoBillPromptActionKind.ignoreDraft,
            draftId: ruleOff.draftId,
            actionAtMs: 2,
          ),
        );
        final queued = await service.consumeAndExecutePendingPromptActions();
        expect(queued.single.succeeded, isTrue);
        expect(
          (await service.listDrafts()).map((d) => d.id),
          isNot(contains(ruleOff.draftId)),
        );
        final edit = await service.executePromptAction(
          AutoBillPromptActionEvent(
            action: AutoBillPromptActionKind.editDraft,
            draftId: noAccount.draftId,
            actionAtMs: 3,
          ),
        );
        expect(
          edit.targetRoute,
          '/automation/auto-bill?draftId=${noAccount.draftId}',
        );
        final editRec = await service.executePromptAction(
          const AutoBillPromptActionEvent(
            action: AutoBillPromptActionKind.editRecord,
            recordId: 'abc',
            actionAtMs: 4,
          ),
        );
        expect(editRec.targetRoute, '/record/abc');

        // 8. Batch confirm is atomic.
        final before = (await db.select(db.records).get()).length;
        await expectLater(
          service.confirmDraftsBatch(
            commandId: cmd(),
            draftIds: [restoredId, 999999],
          ),
          throwsA(isA<Failure>()),
        );
        expect(await db.select(db.records).get(), hasLength(before));
        final remaining = (await service.listDrafts())
            .map((d) => d.id!)
            .toList();
        final batchIds = await service.confirmDraftsBatch(
          commandId: cmd(),
          draftIds: remaining,
        );
        expect(batchIds, hasLength(remaining.length));
        expect(await service.listDrafts(), isEmpty);
      },
    );

    test(
      'capture channel switches, NLP fallback and optional AI fallback',
      () async {
        await service.saveSettings(
          commandId: cmd(),
          settings: const AutoBillSettings(enableAccessibilityCapture: false),
        );
        bridge.simulateCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText: '微信支付 付款 ¥8.00 商户：便利店',
            capturedAtMs: 1762845000000,
            channel: 'accessibility',
          ),
        );
        bridge.simulateCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText: '群聊：明天一起吃饭吧 2个人',
            capturedAtMs: 1762845001000,
            channel: 'notification',
          ),
        );
        final outcomes = await service.ingestCapturedEventsWithOutcomes();
        expect(outcomes.map((o) => o.kind), [
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.skipped,
        ]);
        expect(await service.listDrafts(), isEmpty);

        // Colloquial text (user-supplied) falls back to the NLP parser.
        final nlp = await service.ingestSmartText(
          commandId: cmd(),
          text: '昨天早饭买煎饼微信钱包花了9块5',
        );
        expect(nlp.kind, AutoBillIngestKind.draftQueued);
        expect(nlp.parseSource, 'nlp');
        expect(nlp.money!.storageMinor, BigInt.from(950));
        expect(nlp.assetId, walletId);
        expect(nlp.categoryId, foodCatId);

        // AI is only used when the user enabled it and offline parsing failed.
        final ai = _FakeAiClient();
        final aiService = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: bridge,
          aiClient: ai,
        );
        await expectLater(
          aiService.ingestSmartText(commandId: cmd(), text: '一张看不清的小票'),
          throwsA(isA<Failure>()),
        );
        expect(ai.calls, 0);
        await aiService.saveAiParserConfig(
          commandId: cmd(),
          config: const AiBillParserConfig(
            enabled: true,
            baseUrl: 'https://api.example.com/v1',
            model: 'demo',
          ),
        );
        expect((await aiService.getAiParserConfig()).isConfigured, isTrue);
        final viaAi = await aiService.ingestSmartText(
          commandId: cmd(),
          text: '一张看不清的小票',
        );
        expect(ai.calls, 1);
        expect(viaAi.parseSource, 'ai');
        expect(viaAi.money!.storageMinor, BigInt.from(4200));
      },
    );

    test(
      'captureStrictness syncs to native bridge and governs 3-tier background ingestion',
      () async {
        final unionCardId = await ledger.createAsset(
          commandId: cmd(),
          name: '工商储蓄卡(2700)',
          initial: Money.minor(BigInt.from(100000)),
        );
        const promoInvite = '玩赚中心：活动邀请\n消费满0.62元，立抽620元！';
        const promoTask = '玩赚中心：任务达标提醒\n恭喜您获得1次抽奖机会，抽最高620元立减券，点我抽奖~';
        const statementReminder = '【招商银行】您11月账单已出，本期账单应还3,280.50元，最后还款日12月05日';
        const otpNotice = '【云闪付】验证码 918273，正在支付 50.00 元';
        const broadYuanNotice = '【云闪付】尾号2700账户变动通知：本次发生额88.50元';
        const realUnionPay = '支付助手：付款成功\n您尾号为2700的银行卡于30日09时46分消费1.00元';

        // 1. Default `strict`: blocks promos, statement reminder, OTP, and non-action broad `元`; queues real bill cleanly.
        expect(
          (await service.getSettings()).captureStrictness,
          AutoBillCaptureStrictness.strict,
        );
        for (final (idx, raw) in [
          promoInvite,
          promoTask,
          statementReminder,
          otpNotice,
          broadYuanNotice,
          realUnionPay,
        ].indexed) {
          bridge.simulateCapturedEvent(
            CapturedPaymentEvent(
              packageName: 'com.unionpay',
              rawText: raw,
              capturedAtMs: 1762850000000 + idx * 1000,
              channel: 'notification',
            ),
          );
        }
        final strictOutcomes = await service.ingestCapturedEventsWithOutcomes();
        expect(strictOutcomes.map((o) => o.kind).toList(), [
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.draftQueued,
        ]);
        final strictDraft = (await service.listDrafts()).single;
        expect(strictDraft.money.storageMinor, BigInt.from(100));
        expect(strictDraft.primaryRemark, '');
        expect(strictDraft.accountHint1, '尾号2700');
        expect(strictDraft.assetId, unionCardId);
        await service.clearDrafts(commandId: cmd());

        // 2. Switch to `balanced`: syncs `'balanced'` to native, blocks promos, unpaid bill reminders & OTP,
        //    while allowing broader `元` amount notifications into drafts.
        await service.saveSettings(
          commandId: cmd(),
          settings: const AutoBillSettings(
            captureStrictness: AutoBillCaptureStrictness.balanced,
          ),
        );
        expect(bridge.lastSyncedConfig!.captureStrictness, 'balanced');
        expect(
          bridge.lastSyncedConfig!.toMap()['captureStrictness'],
          'balanced',
        );
        for (final (idx, raw) in [
          promoInvite,
          promoTask,
          statementReminder,
          otpNotice,
          broadYuanNotice,
        ].indexed) {
          bridge.simulateCapturedEvent(
            CapturedPaymentEvent(
              packageName: 'com.unionpay',
              rawText: raw,
              capturedAtMs: 1762860000000 + idx * 1000,
              channel: 'notification',
            ),
          );
        }
        final balancedOutcomes = await service
            .ingestCapturedEventsWithOutcomes();
        expect(balancedOutcomes.map((o) => o.kind).toList(), [
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.draftQueued,
        ]);
        expect(
          (await service.listDrafts()).single.money.storageMinor,
          BigInt.from(8850),
        );
        await service.clearDrafts(commandId: cmd());

        // 3. Switch to `relaxed`: syncs `'relaxed'` to native, still blocks OTP,
        //    captures promos and statement reminders into drafts.
        await service.saveSettings(
          commandId: cmd(),
          settings: const AutoBillSettings(
            captureStrictness: AutoBillCaptureStrictness.relaxed,
          ),
        );
        expect(bridge.lastSyncedConfig!.captureStrictness, 'relaxed');
        for (final (idx, raw) in [
          promoInvite,
          promoTask,
          statementReminder,
          otpNotice,
        ].indexed) {
          bridge.simulateCapturedEvent(
            CapturedPaymentEvent(
              packageName: 'com.unionpay',
              rawText: raw,
              capturedAtMs: 1762870000000 + idx * 1000,
              channel: 'notification',
            ),
          );
        }
        final relaxedOutcomes = await service
            .ingestCapturedEventsWithOutcomes();
        expect(relaxedOutcomes.map((o) => o.kind).toList(), [
          AutoBillIngestKind.draftQueued,
          AutoBillIngestKind.draftQueued,
          AutoBillIngestKind.draftQueued,
          AutoBillIngestKind.skipped,
        ]);
        expect(await service.listDrafts(), hasLength(3));
        await service.clearDrafts(commandId: cmd());

        // 4. Custom `excludedKeywords` sync to native config and block matching captures
        //    across all strictness tiers (including `relaxed`), then resume once removed.
        await service.saveSettings(
          commandId: cmd(),
          settings: const AutoBillSettings(
            captureStrictness: AutoBillCaptureStrictness.relaxed,
            excludedKeywords: [' 内部测试单 ', '收款分析', '内部测试单'],
          ),
        );
        expect((await service.getSettings()).excludedKeywords, [
          '内部测试单',
          '收款分析',
        ]);
        expect(bridge.lastSyncedConfig!.excludedKeywords, ['内部测试单', '收款分析']);
        expect(bridge.lastSyncedConfig!.toMap()['excludedKeywords'], [
          '内部测试单',
          '收款分析',
        ]);

        bridge.simulateCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText: '微信支付\n内部测试单商户\n付款 ¥3012.90',
            capturedAtMs: 1762875000000,
            channel: 'notification',
          ),
        );
        bridge.simulateCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText: '微信支付\n正常超市采购\n付款 ¥3012.90',
            capturedAtMs: 1762875002000,
            channel: 'notification',
          ),
        );
        final excludedOutcomes = await service
            .ingestCapturedEventsWithOutcomes();
        expect(excludedOutcomes.map((o) => o.kind).toList(), [
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.draftQueued,
        ]);
        final remainingDrafts = await service.listDrafts();
        expect(remainingDrafts, hasLength(1));
        expect(remainingDrafts.single.money.storageMinor, BigInt.from(301290));
        expect(remainingDrafts.single.primaryRemark, '正常超市采购');

        // Removing the excluded keyword allows the previously blocked capture to queue cleanly.
        await service.saveSettings(
          commandId: cmd(),
          settings: const AutoBillSettings(
            captureStrictness: AutoBillCaptureStrictness.strict,
            excludedKeywords: [],
          ),
        );
        expect(bridge.lastSyncedConfig!.excludedKeywords, isEmpty);
        expect(
          bridge.lastSyncedConfig!.monitoredPackages,
          equals(defaultAutoBillMonitoredPackages),
        );
        bridge.simulateCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText: '微信支付\n内部测试单商户\n付款 ¥3012.90',
            capturedAtMs: 1762875000000,
            channel: 'notification',
          ),
        );
        final resumedOutcomes = await service
            .ingestCapturedEventsWithOutcomes();
        expect(resumedOutcomes.single.kind, AutoBillIngestKind.draftQueued);
        expect(resumedOutcomes.single.money!.storageMinor, BigInt.from(301290));
        await service.clearDrafts(commandId: cmd());

        // 5. Per-app `monitoredPackages` gate: e-commerce off by default, selective app enable/disable,
        //    and real-world CMB/Alipay false positives skipped in background capture.
        bridge.simulateCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'com.sankuai.meituan',
            rawText: '美团\n美团月付支付成功 ¥24.50\n商户：霸王茶姬',
            capturedAtMs: 1762876000000,
            channel: 'notification',
          ),
        );
        bridge.simulateCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'cmb.pb',
            rawText: '招商银行\n您的奖品“0.8元消费返现券（满10元可用）”即将到期，请及时使用（如已使用，请忽略）',
            capturedAtMs: 1762876001000,
            channel: 'notification',
          ),
        );
        bridge.simulateCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'com.eg.android.AlipayGphone',
            rawText: '支付宝卡包\n你有淘宝闪购无门槛5元红包今晚失效',
            capturedAtMs: 1762876002000,
            channel: 'notification',
          ),
        );
        final gatedDefaultOutcomes = await service
            .ingestCapturedEventsWithOutcomes();
        expect(gatedDefaultOutcomes.map((o) => o.kind).toList(), [
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.skipped,
        ]);
        expect(await service.listDrafts(), isEmpty);

        // Enable Meituan while turning off `cmb.pb` (leaving `掌上生活` enabled):
        await service.saveSettings(
          commandId: cmd(),
          settings: AutoBillSettings(
            monitoredPackages: [
              for (final pkg in defaultAutoBillMonitoredPackages)
                if (pkg != 'cmb.pb') pkg,
              'com.sankuai.meituan',
            ],
          ),
        );
        expect(
          bridge.lastSyncedConfig!.monitoredPackages,
          contains('com.sankuai.meituan'),
        );
        expect(
          bridge.lastSyncedConfig!.monitoredPackages,
          isNot(contains('cmb.pb')),
        );
        bridge.simulateCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'com.sankuai.meituan',
            rawText: '美团\n美团月付支付成功 ¥24.50\n商户：霸王茶姬',
            capturedAtMs: 1762877000000,
            channel: 'notification',
          ),
        );
        bridge.simulateCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'cmb.pb',
            rawText: '招商银行\n动账通知\n您尾号8888一卡通消费人民币36.50元',
            capturedAtMs: 1762877001000,
            channel: 'notification',
          ),
        );
        bridge.simulateCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'com.cmbchina.ccd.pluto.cmbActivity',
            rawText: '掌上生活\n交易提醒\n您尾号1234信用卡消费人民币58.00元',
            capturedAtMs: 1762877002000,
            channel: 'notification',
          ),
        );
        final customMonitoredOutcomes = await service
            .ingestCapturedEventsWithOutcomes();
        expect(customMonitoredOutcomes.map((o) => o.kind).toList(), [
          AutoBillIngestKind.draftQueued,
          AutoBillIngestKind.skipped,
          AutoBillIngestKind.draftQueued,
        ]);
        expect(await service.listDrafts(), hasLength(2));
      },
    );

    test(
      'UrlSchemeService executes smartbill auto/draft/confirm and drafts/ocr routes',
      () async {
        final url = UrlSchemeService(
          db,
          ledgerService: ledger,
          bridge: bridge,
          autoBillService: service,
        );
        final draftRes = await url.executeUri(
          'tallyisle://smartbill?text=${Uri.encodeComponent('早饭包子8.5元')}&mode=draft&app=shortcut',
          commandId: cmd(),
        );
        expect(draftRes.action, UrlSchemeAction.smartBill);
        expect(draftRes.createdDraftId, isNotNull);
        expect(draftRes.wroteRecord, isFalse);

        final confirm = await url.executeUri(
          'tallyisle://smartbill?clipboard=1',
          commandId: cmd(),
        );
        expect(confirm.targetRoute, startsWith('/automation/smart-bill'));
        expect(confirm.createdDraftId, isNull);

        expect(
          (await url.executeUri(
            'tallyisle://drafts',
            commandId: cmd(),
          )).targetRoute,
          '/automation/auto-bill?tab=drafts',
        );
        expect(
          (await url.executeUri(
            'tallyisle://ocr',
            commandId: cmd(),
          )).targetRoute,
          '/automation/ocr',
        );
      },
    );

    test(
      'ingestCapturedEvent(forceDraftOnly: true) queues draft with matched rules and prompt without writing record or mutating balances',
      () async {
        final creditId = await ledger.createAsset(
          commandId: cmd(),
          name: '招行信用卡',
          type: AssetType.credit,
          initial: Money.minor(BigInt.from(-100000)),
        );
        await service.saveRule(
          commandId: cmd(),
          key: '招行信用卡还款',
          info: AutoMapInfo(
            recordType: RecordType.transfer,
            mapAssetId: walletId,
            toAssetId: creditId,
            allowAutoConfirm: true,
          ),
        );
        await service.saveSettings(
          commandId: cmd(),
          settings: const AutoBillSettings(
            autoConfirmMatchedRules: true,
            promptMode: AutoBillPromptMode.notification,
          ),
        );

        const bgExpenseEvent = CapturedPaymentEvent(
          packageName: 'com.tencent.mm',
          rawText: '微信支付\n瑞幸咖啡\n-¥22.00',
          capturedAtMs: 1762880000000,
          channel: captureChannelNotification,
        );
        final bgOutcome = await service.ingestCapturedEvent(
          bgExpenseEvent,
          index: 0,
          forceDraftOnly: true,
        );
        expect(bgOutcome.kind, AutoBillIngestKind.draftQueued);
        expect(bgOutcome.recordId, isNull);
        expect(bgOutcome.draftId, isNotNull);
        expect(bgOutcome.categoryId, foodCatId);
        expect(bgOutcome.assetId, walletId);
        expect(bridge.prompts.last.promptKind, AutoBillPromptRequest.kindDraft);
        expect(bridge.prompts.last.amountFormatted, '22.00');
        expect(await db.select(db.records).get(), isEmpty);
        expect(await balanceOf(walletId), BigInt.from(50000));

        // Same event replayed in foreground (`forceDraftOnly: false`) dedupes cleanly without conflict.
        final replayOutcome = await service.ingestCapturedEvent(
          bgExpenseEvent,
          index: 0,
          forceDraftOnly: false,
        );
        expect(replayOutcome.kind, AutoBillIngestKind.duplicate);
        expect(replayOutcome.draftId, bgOutcome.draftId);
        expect(await db.select(db.records).get(), isEmpty);

        // Matched transfer rule in background also stays in drafts without touching balances.
        final bgTransferOutcome = await service.ingestCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'com.unionpay',
            rawText: '云闪付\n招行信用卡还款\n付款100.00元，随机立减2.00元',
            capturedAtMs: 1762880100000,
            channel: captureChannelNotification,
          ),
          index: 1,
          forceDraftOnly: true,
        );
        expect(bgTransferOutcome.kind, AutoBillIngestKind.draftQueued);
        expect(bgTransferOutcome.recordType, RecordType.transfer);
        expect(bgTransferOutcome.assetId, walletId);
        expect(bgTransferOutcome.toAssetId, creditId);
        expect(await db.select(db.records).get(), isEmpty);
        expect(await balanceOf(walletId), BigInt.from(50000));
        expect(await balanceOf(creditId), BigInt.from(-100000));

        // Foreground capture (`forceDraftOnly: false`) still auto-confirms normally.
        final fgOutcome = await service.ingestCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText: '微信支付\n瑞幸咖啡\n-¥19.00',
            capturedAtMs: 1762880200000,
            channel: captureChannelNotification,
          ),
          index: 2,
          forceDraftOnly: false,
        );
        expect(fgOutcome.kind, AutoBillIngestKind.autoConfirmed);
        expect(await db.select(db.records).get(), hasLength(1));
        expect(await balanceOf(walletId), BigInt.from(48100));
      },
    );

    test(
      'transfer/repayment discount is conserved on confirmDraft, auto-confirm, undo round-trip, full coupon, and cross-currency',
      () async {
        await db
            .into(db.currencies)
            .insert(
              CurrenciesCompanion.insert(
                code: 'USD',
                name: '美元',
                symbol: r'$',
                rateToAnchor: rateToAnchorFromPrice('7.20'),
                anchorCode: 'CNY',
              ),
            );
        final savingsId = await ledger.createAsset(
          commandId: cmd(),
          name: '招商储蓄卡',
          initial: Money.minor(BigInt.from(500000)),
        );
        final creditId = await ledger.createAsset(
          commandId: cmd(),
          name: '招商信用卡',
          type: AssetType.credit,
          initial: Money.minor(BigInt.from(-200000)),
        );
        final usdCardId = await ledger.createAsset(
          commandId: cmd(),
          name: '美元储蓄卡',
          currency: 'USD',
          initial: Money.minor(BigInt.from(20000), 'USD'),
        );

        // 1. Draft confirm: CNY -> CNY repayment 1000.00 with 2.00 discount.
        final draftId = await service.saveDraft(
          commandId: cmd(),
          draft: AutoBillDraft(
            recordType: RecordType.transfer,
            money: Money.minor(BigInt.from(100000)),
            discount: Money.minor(BigInt.from(200)),
            recordTimeMs: fixedNow.millisecondsSinceEpoch,
            sourceApp: '云闪付',
            remarks: const ['信用卡还款'],
            bookId: 1,
            assetId: savingsId,
            toAssetId: creditId,
          ),
        );
        final confirmedRecId = await service.confirmDraft(
          commandId: cmd(),
          draftId: draftId,
        );
        final confirmedRec = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(confirmedRecId))).getSingle();
        expect(confirmedRec.type, RecordType.transfer);
        expect(confirmedRec.moneyMinor, BigInt.from(99800));
        expect(confirmedRec.discountMinor, BigInt.from(200));
        final confirmedSnap = RecordExtra.parse(
          confirmedRec.extraInfo,
        ).currency;
        expect(confirmedSnap, isNotNull);
        expect(confirmedSnap!.sourceCode, 'CNY');
        expect(confirmedSnap.sourceGross, BigInt.from(99800));
        expect(confirmedSnap.assetCode, 'CNY');
        expect(confirmedSnap.assetNet, BigInt.from(100000));
        expect(confirmedSnap.baseCode, 'CNY');
        expect(confirmedSnap.baseAmount, BigInt.from(99800));
        expect(confirmedSnap.assetDiscount, BigInt.from(200));
        expect(confirmedSnap.baseDiscount, BigInt.from(200));
        expect(await balanceOf(savingsId), BigInt.from(400200));
        expect(await balanceOf(creditId), BigInt.from(-100000));

        // 2. Auto-confirm transfer with discount + undo restores exact gross & discount into KEY_DRAFT.
        await service.saveRule(
          commandId: cmd(),
          key: '交行信用卡还款',
          info: AutoMapInfo(
            recordType: RecordType.transfer,
            mapAssetId: savingsId,
            toAssetId: creditId,
            allowAutoConfirm: true,
          ),
        );
        await service.saveSettings(
          commandId: cmd(),
          settings: const AutoBillSettings(autoConfirmMatchedRules: true),
        );
        final autoTransfer = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '云闪付\n交行信用卡还款\n付款100.00元，随机立减1.50元',
          packageName: 'com.unionpay',
          capturedAtMs: 1762881000000,
          channel: captureChannelNotification,
        );
        expect(autoTransfer.kind, AutoBillIngestKind.autoConfirmed);
        expect(autoTransfer.recordType, RecordType.transfer);
        expect(autoTransfer.money!.storageMinor, BigInt.from(9850));

        final autoRec = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(autoTransfer.recordId!))).getSingle();
        expect(autoRec.moneyMinor, BigInt.from(9850));
        expect(autoRec.discountMinor, BigInt.from(150));
        final autoSnap = RecordExtra.parse(autoRec.extraInfo).currency!;
        expect(autoSnap.sourceGross, BigInt.from(9850));
        expect(autoSnap.assetNet, BigInt.from(10000));
        expect(autoSnap.assetDiscount, BigInt.from(150));
        expect(autoSnap.baseDiscount, BigInt.from(150));
        expect(await balanceOf(savingsId), BigInt.from(390350));
        expect(await balanceOf(creditId), BigInt.from(-90000));

        final undoneDraftId = await service.undoAutoConfirmedRecord(
          commandId: cmd(),
          recordId: autoTransfer.recordId!,
        );
        expect(await balanceOf(savingsId), BigInt.from(400200));
        expect(await balanceOf(creditId), BigInt.from(-100000));
        final restoredDraft = (await service.listDrafts()).firstWhere(
          (d) => d.id == undoneDraftId,
        );
        expect(restoredDraft.recordType, RecordType.transfer);
        expect(restoredDraft.money.storageMinor, BigInt.from(10000));
        expect(restoredDraft.discount?.storageMinor, BigInt.from(150));
        expect(restoredDraft.assetId, savingsId);
        expect(restoredDraft.toAssetId, creditId);

        // Re-confirming restored draft reproduces identical balances & snapshot.
        final reconfirmedId = await service.confirmDraft(
          commandId: cmd(),
          draftId: undoneDraftId,
        );
        final reconfirmed = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(reconfirmedId))).getSingle();
        expect(reconfirmed.moneyMinor, BigInt.from(9850));
        expect(reconfirmed.discountMinor, BigInt.from(150));
        expect(await balanceOf(savingsId), BigInt.from(390350));
        expect(await balanceOf(creditId), BigInt.from(-90000));

        // 3. Full-coupon transfer (discount == gross -> moneyMinor == 0, targetIn > 0).
        final fullCouponDraftId = await service.saveDraft(
          commandId: cmd(),
          draft: AutoBillDraft(
            recordType: RecordType.transfer,
            money: Money.minor(BigInt.from(5000)),
            discount: Money.minor(BigInt.from(5000)),
            recordTimeMs: fixedNow.millisecondsSinceEpoch + 1000,
            sourceApp: '云闪付',
            remarks: const ['还款全额立减券'],
            bookId: 1,
            assetId: savingsId,
            toAssetId: creditId,
          ),
        );
        final fullCouponRecId = await service.confirmDraft(
          commandId: cmd(),
          draftId: fullCouponDraftId,
        );
        final fullCouponRec = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(fullCouponRecId))).getSingle();
        expect(fullCouponRec.moneyMinor, BigInt.zero);
        expect(fullCouponRec.discountMinor, BigInt.from(5000));
        final fullSnap = RecordExtra.parse(fullCouponRec.extraInfo).currency!;
        expect(fullSnap.sourceGross, BigInt.zero);
        expect(fullSnap.assetNet, BigInt.from(5000));
        expect(fullSnap.baseAmount, BigInt.zero);
        expect(fullSnap.assetDiscount, BigInt.from(5000));
        expect(fullSnap.baseDiscount, BigInt.from(5000));
        expect(await balanceOf(savingsId), BigInt.from(390350));
        expect(await balanceOf(creditId), BigInt.from(-85000));

        final undoneFullId = await service.undoAutoConfirmedRecord(
          commandId: cmd(),
          recordId: fullCouponRecId,
        );
        final restoredFull = (await service.listDrafts()).firstWhere(
          (d) => d.id == undoneFullId,
        );
        expect(restoredFull.money.storageMinor, BigInt.from(5000));
        expect(restoredFull.discount?.storageMinor, BigInt.from(5000));
        expect(await balanceOf(savingsId), BigInt.from(390350));
        expect(await balanceOf(creditId), BigInt.from(-90000));

        // 4. Cross-currency transfer with discount (USD -> CNY).
        final fxDraftId = await service.saveDraft(
          commandId: cmd(),
          draft: AutoBillDraft(
            recordType: RecordType.transfer,
            money: Money.minor(BigInt.from(10000)),
            discount: Money.minor(BigInt.from(500)),
            recordTimeMs: fixedNow.millisecondsSinceEpoch + 2000,
            sourceApp: '外币还款',
            remarks: const ['美元还人民币卡'],
            bookId: 1,
            assetId: usdCardId,
            toAssetId: creditId,
          ),
        );
        final fxRecId = await service.confirmDraft(
          commandId: cmd(),
          draftId: fxDraftId,
        );
        final fxRec = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(fxRecId))).getSingle();
        expect(fxRec.moneyMinor, BigInt.from(9500));
        expect(fxRec.discountMinor, BigInt.from(500));
        final fxSnap = RecordExtra.parse(fxRec.extraInfo).currency!;
        expect(fxSnap.sourceCode, 'USD');
        expect(fxSnap.sourceGross, BigInt.from(9500));
        expect(fxSnap.assetCode, 'CNY');
        expect(fxSnap.assetNet, BigInt.from(72000));
        expect(fxSnap.baseCode, 'CNY');
        expect(fxSnap.baseAmount, BigInt.from(68400));
        expect(fxSnap.assetDiscount, BigInt.from(3600));
        expect(fxSnap.baseDiscount, BigInt.from(3600));
        expect(await balanceOf(usdCardId), BigInt.from(10500));
        expect(await balanceOf(creditId), BigInt.from(-18000));
      },
    );
  });

  group('Smart quick widget, native OCR provider and AI client', () {
    test(
      'snapshot carries pendingDraftCount and decodes smart_quick counts',
      () async {
        await db
            .into(db.autoMaps)
            .insert(
              AutoMapsCompanion.insert(
                key: autoMapDraftKey,
                draft: const Value('{"bt":0,"moneyMinor":"100","date":1}'),
              ),
            );
        Map<Object?, Object?>? wire;
        const testChannel = MethodChannel('com.tallyisle/test_widgets_v2');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(testChannel, (call) async {
              if (call.method == 'updateWidgetSnapshot') {
                wire = call.arguments as Map<Object?, Object?>;
                return {
                  'quick_add': 0,
                  'month_summary': 1,
                  'month_bar': 0,
                  'smart_quick': 2,
                };
              }
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(testChannel, null),
        );
        final widgetService = WidgetSnapshotService(
          db,
          bridge: MethodChannelAppWidgetBridge(channel: testChannel),
        );
        final (snapshot, counts) = await widgetService.syncToPlatform(
          now: fixedNow,
        );
        expect(snapshot.pendingDraftCount, 1);
        expect(wire?['pendingDraftCount'], 1);
        expect(counts[DesktopWidgetKind.smartQuick], 2);
        expect(WidgetSnapshotPayload.fromMap(snapshot.toMap()), snapshot);
        expect(
          DesktopWidgetKind.fromWireKey('smart_quick'),
          DesktopWidgetKind.smartQuick,
        );
      },
    );

    test(
      'OcrService uses native offline engine on mobile, honest 未配置 elsewhere',
      () async {
        final bridge = InMemoryAutoBillBridge(
          offlineOcrText: '11月10日 09:00\n瑞幸咖啡\n-18.50',
        );
        addTearDown(bridge.dispose);
        final mobile = OcrService(
          db,
          ledgerService: ledger,
          bridge: bridge,
          nativeOfflineSupported: true,
        );
        final provider = await mobile.getProvider();
        expect(provider, isA<NativeOfflineOcrProvider>());
        expect(provider.isConfigured, isTrue);
        expect(provider.statusLabel, '本机离线引擎（免费就绪）');
        final (text, candidates) = await mobile.recognizeImageToCandidates(
          Uint8List.fromList([1, 2, 3]),
          now: fixedNow,
        );
        expect(text, contains('瑞幸咖啡'));
        expect(candidates.single.money.storageMinor, BigInt.from(1850));

        bridge.offlineOcrText = null;
        await expectLater(
          mobile.recognizeImageToCandidates(Uint8List.fromList([1])),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.unsupportedCapability,
            ),
          ),
        );

        final desktop = OcrService(
          db,
          ledgerService: ledger,
          bridge: bridge,
          nativeOfflineSupported: false,
        );
        final desktopProvider = await desktop.getProvider();
        expect(desktopProvider.statusLabel, '未配置');
        expect(desktopProvider.capability.reason, '当前平台仅支持文本解析或配置在线接口');

        // AI vision mode with a user AI config allowing images.
        final ai = _FakeAiClient();
        final aiOcr = OcrService(
          db,
          ledgerService: ledger,
          bridge: bridge,
          aiClient: ai,
          nativeOfflineSupported: true,
        );
        await aiOcr.saveConfig(
          commandId: cmd(),
          config: const OcrEndpointConfig(mode: OcrModePreference.aiVision),
        );
        expect(await aiOcr.getProvider(), isA<UnconfiguredOcrProvider>());
        await AutoBillService(
          db,
          ledgerService: ledger,
          bridge: bridge,
        ).saveAiParserConfig(
          commandId: cmd(),
          config: const AiBillParserConfig(
            enabled: true,
            baseUrl: 'https://api.example.com/v1',
            model: 'vl',
            useForImages: true,
          ),
        );
        final aiProvider = await aiOcr.getProvider();
        expect(aiProvider, isA<AiVisionOcrProvider>());
        expect(
          await aiProvider.recognizeImage(Uint8List.fromList([9])),
          '全家便利店\n实付金额: 12.00',
        );
      },
    );

    test(
      'OpenAiCompatibleBillParserClient talks to a loopback /chat/completions',
      () async {
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = previousOverrides);

        final requests = <Map<String, Object?>>[];
        String? auth;
        String? path;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          auth = req.headers.value(HttpHeaders.authorizationHeader);
          path = req.uri.path;
          final body = await utf8.decoder.bind(req).join();
          final json = (jsonDecode(body) as Map).cast<String, Object?>();
          requests.add(json);
          final isImage = (json['messages']! as List).any(
            (m) => (m as Map)['content'] is List,
          );
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'choices': [
                  {
                    'message': {
                      'content': isImage
                          ? '瑞幸咖啡\n-18.50'
                          : '```json\n{"bills":[{"type":"expense","amount":"18.50","remark":"瑞幸"}]}\n```',
                    },
                  },
                ],
              }),
            );
          await req.response.close();
        });

        final config = AiBillParserConfig(
          enabled: true,
          baseUrl: 'http://127.0.0.1:${server.port}/v1',
          apiKey: 'sk-test',
          model: 'deepseek-chat',
        );
        final client = OpenAiCompatibleBillParserClient();
        final bills = await client.parseText(
          '瑞幸咖啡18.5',
          config: config,
          nowMs: fixedNow.millisecondsSinceEpoch,
          categoryNames: const ['餐饮'],
        );
        expect(path, '/v1/chat/completions');
        expect(auth, 'Bearer sk-test');
        expect(requests.single['model'], 'deepseek-chat');
        expect(bills.single.money.storageMinor, BigInt.from(1850));

        final text = await client.transcribeImage(
          Uint8List.fromList([1, 2]),
          config: config,
          fileName: 'a.jpg',
        );
        expect(text, '瑞幸咖啡\n-18.50');
        final imageMsg = (requests.last['messages']! as List).single as Map;
        final parts = imageMsg['content'] as List;
        expect(
          ((parts.last as Map)['image_url'] as Map)['url'],
          startsWith('data:image/jpeg;base64,'),
        );

        await expectLater(
          client.parseText('x', config: const AiBillParserConfig(), nowMs: 0),
          throwsA(isA<Failure>()),
        );
      },
    );
  });

  group('MethodChannelAutoBillBridge canonical wire contract', () {
    test('Dart→native methods and native→Dart callbacks', () async {
      const name = 'com.tallyisle/test_automation_contract';
      const channel = MethodChannel(name);
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            switch (call.method) {
              case 'getNotificationListenerStatus':
                return {
                  'supported': true,
                  'enabled': true,
                  'statusLabel': '已开启',
                };
              case 'getOverlayPermissionStatus':
                return {
                  'supported': true,
                  'enabled': false,
                  'statusLabel': '未授权',
                };
              case 'openNotificationListenerSettings':
              case 'openOverlaySettings':
              case 'syncAndroidAutoBillConfig':
              case 'showAutoBillPrompt':
                return true;
              case 'consumeCapturedEvents':
                return [
                  {
                    'packageName': 'com.tencent.mm',
                    'rawText': '付款 ¥1.00',
                    'capturedAtMs': 5,
                    'channel': 'notification',
                  },
                ];
              case 'consumePendingSharedPayloads':
                return [
                  {
                    'kind': 'image',
                    'imagePaths': ['/tmp/a.png'],
                    'source': 'share',
                    'receivedAtMs': 7,
                  },
                  {
                    'kind': 'shortcut',
                    'shortcutAction': 'bogus',
                    'receivedAtMs': 8,
                  },
                  {
                    'kind': 'shortcut',
                    'shortcutAction': 'smart_bill',
                    'source': 'shortcut',
                    'receivedAtMs': 9,
                  },
                ];
              case 'consumePendingPromptActions':
                return [
                  {'action': 'undo_record', 'recordId': 'r1', 'actionAtMs': 3},
                  {'action': 'confirm_draft', 'actionAtMs': 4},
                ];
              case 'recognizeImageOffline':
                return {'supported': true, 'text': '瑞幸 18.50'};
              default:
                return null;
            }
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final bridge = MethodChannelAutoBillBridge(
        channel: channel,
        isOhosOverride: false,
      );
      addTearDown(bridge.dispose);

      expect(
        await bridge.getNotificationListenerStatus(),
        const AutoBillPermissionStatus.notificationListener(enabled: true),
      );
      expect(
        await bridge.getOverlayPermissionStatus(),
        const AutoBillPermissionStatus.overlay(granted: false),
      );
      expect(await bridge.openNotificationListenerSettings(), isTrue);
      expect(await bridge.openOverlaySettings(), isTrue);
      expect(
        await bridge.syncAndroidAutoBillConfig(
          const AutoBillNativeConfig(
            enableNotificationCapture: true,
            enableAccessibilityCapture: false,
            promptMode: 'overlay',
            categories: [
              {'id': 1, 'name': '餐饮', 'type': 0, 'parentId': -1},
            ],
            assets: [
              {'id': 2, 'name': '微信'},
            ],
          ),
        ),
        isTrue,
      );
      final syncArgs = calls.last.arguments as Map;
      expect(
        syncArgs.keys,
        containsAll(<String>[
          'enableNotificationCapture',
          'enableAccessibilityCapture',
          'promptMode',
          'captureStrictness',
          'categories',
          'assets',
        ]),
      );
      expect(syncArgs['captureStrictness'], 'strict');
      expect(
        await bridge.showAutoBillPrompt(
          const AutoBillPromptRequest(
            promptKind: 'draft',
            promptMode: 'notification',
            draftId: 3,
            recordType: 0,
            amountFormatted: '18.50',
            merchant: '瑞幸',
          ),
        ),
        isTrue,
      );
      expect(
        (calls.last.arguments as Map).keys,
        containsAll(<String>[
          'promptKind',
          'promptMode',
          'draftId',
          'recordId',
          'recordType',
          'amountFormatted',
          'currencySymbol',
          'merchant',
          'categoryId',
          'categoryName',
          'assetId',
          'assetName',
        ]),
      );

      final events = await bridge.consumeCapturedEvents();
      expect(events.single.channel, 'notification');
      final shares = await bridge.consumePendingSharedPayloads();
      expect(shares, hasLength(2));
      expect(shares.first.kind, AutoBillSharedPayloadKind.image);
      expect(shares.first.imagePaths, ['/tmp/a.png']);
      expect(shares.last.shortcutAction, 'smart_bill');
      final actions = await bridge.consumePendingPromptActions();
      expect(actions.single.action, 'undo_record');
      expect(actions.single.recordId, 'r1');

      final ocr = await bridge.recognizeImageOffline(
        Uint8List.fromList([1, 2, 3]),
        fileName: 'x.png',
      );
      expect(ocr.supported, isTrue);
      expect(ocr.text, '瑞幸 18.50');
      final ocrArgs = calls.last.arguments as Map;
      expect(ocrArgs['bytes'], isA<Uint8List>());
      expect(ocrArgs['fileName'], 'x.png');

      // Native → Dart callbacks: false without listener, true once handled.
      Future<Object?> send(String method, Object? args) async {
        final completer = Completer<ByteData?>();
        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
              name,
              const StandardMethodCodec().encodeMethodCall(
                MethodCall(method, args),
              ),
              completer.complete,
            );
        return const StandardMethodCodec().decodeEnvelope(
          (await completer.future)!,
        );
      }

      const sharedArgs = {
        'kind': 'text',
        'text': '早饭8元',
        'source': 'share',
        'receivedAtMs': 1,
      };
      const actionArgs = {
        'action': 'confirm_draft',
        'draftId': 5,
        'categoryId': 2,
        'actionAtMs': 1,
      };
      expect(await send('onSharedPayload', sharedArgs), isFalse);
      expect(await send('onPromptAction', actionArgs), isFalse);
      final shared = <AutoBillSharedPayload>[];
      final prompted = <AutoBillPromptActionEvent>[];
      final s1 = bridge.onSharedPayload.listen(shared.add);
      final s2 = bridge.onPromptAction.listen(prompted.add);
      addTearDown(s1.cancel);
      addTearDown(s2.cancel);
      expect(await send('onSharedPayload', sharedArgs), isTrue);
      expect(await send('onPromptAction', actionArgs), isTrue);
      expect(
        await send('onSharedPayload', const {
          'kind': 'text',
          'receivedAtMs': 1,
        }),
        isFalse,
      );
      await Future<void>.delayed(Duration.zero);
      expect(shared.single.text, '早饭8元');
      expect(prompted.single.draftId, 5);
      expect(prompted.single.categoryId, 2);
    });

    test(
      'iOS and HarmonyOS use the native channel with honest unsupported capture',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final ios = createAutoBillBridge();
        addTearDown(ios.dispose);
        expect(ios, isA<MethodChannelAutoBillBridge>());
        expect(ios.capability.reason, contains('iOS'));
        expect(
          await ios.getAccessibilityStatus(),
          const AccessibilityBridgeStatus.unsupported(),
        );
        expect(
          await ios.getNotificationListenerStatus(),
          const AutoBillPermissionStatus.unsupported(),
        );
        expect((await ios.getOverlayPermissionStatus()).statusLabel, '当前平台不支持');
        expect(
          (await ios.recognizeImageOffline(Uint8List.fromList([1]))).supported,
          isFalse,
        );

        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final ohos = createAutoBillBridge(isOhosOverride: true);
        addTearDown(ohos.dispose);
        expect(ohos, isA<MethodChannelAutoBillBridge>());
        expect(
          await ohos.getNotificationListenerStatus(),
          const AutoBillPermissionStatus.unsupported(),
        );
        final desktop = createAutoBillBridge(isOhosOverride: false);
        addTearDown(desktop.dispose);
        expect(desktop, isA<MethodChannelAutoBillBridge>());
        expect(desktop.capability.reason, contains('tallyisle://'));
        expect(
          await desktop.getAccessibilityStatus(),
          const AccessibilityBridgeStatus.unsupported(),
        );
        expect(
          await desktop.getNotificationListenerStatus(),
          const AutoBillPermissionStatus.unsupported(),
        );
        expect(
          await desktop.getOverlayPermissionStatus(),
          const AutoBillPermissionStatus.unsupported(),
        );

        debugDefaultTargetPlatformOverride = TargetPlatform.fuchsia;
        final fallbackBridge = createAutoBillBridge(isOhosOverride: false);
        addTearDown(fallbackBridge.dispose);
        expect(fallbackBridge, isA<InMemoryAutoBillBridge>());
      },
    );

    test(
      'F-09 live-delivery gate rejects onCapturedEvent and onPromptAction while AppLock is locked',
      () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel(automationChannelName),
              (_) async => null,
            );
        final bridge = MethodChannelAutoBillBridge();
        addTearDown(bridge.dispose);

        final captured = <CapturedPaymentEvent>[];
        final actions = <AutoBillPromptActionEvent>[];
        final s1 = bridge.onCapturedEvent.listen(captured.add);
        final s2 = bridge.onPromptAction.listen(actions.add);
        addTearDown(s1.cancel);
        addTearDown(s2.cancel);

        Future<bool?> sendToDart(String method, Object? args) async {
          const codec = StandardMethodCodec();
          final completer = Completer<ByteData?>();
          await TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .handlePlatformMessage(
                automationChannelName,
                codec.encodeMethodCall(MethodCall(method, args)),
                completer.complete,
              );
          final reply = await completer.future;
          return reply == null ? null : codec.decodeEnvelope(reply) as bool?;
        }

        // Locked: gate returns false -> native receives false and persists in SharedPreferences
        bridge.setLiveDeliveryGate(() async => false);
        expect(
          await sendToDart('onCapturedEvent', const {
            'packageName': 'com.tencent.mm',
            'rawText': '微信支付\n瑞幸咖啡\n-¥18.00',
            'capturedAtMs': 1762845000000,
          }),
          isFalse,
        );
        expect(
          await sendToDart('onPromptAction', const {
            'action': 'confirm_draft',
            'draftId': 1,
            'actionAtMs': 1762845001000,
          }),
          isFalse,
        );
        expect(captured, isEmpty);
        expect(actions, isEmpty);

        // Unlocked: gate returns true -> delivered live
        bridge.setLiveDeliveryGate(() async => true);
        expect(
          await sendToDart('onCapturedEvent', const {
            'packageName': 'com.tencent.mm',
            'rawText': '微信支付\n瑞幸咖啡\n-¥18.00',
            'capturedAtMs': 1762845002000,
          }),
          isTrue,
        );
        expect(captured, hasLength(1));

        // Never returns `true` prematurely on synchronous `_emit`:
        // 1) Async stream listener holds MethodChannel reply pending until Future finishes!
        await s1.cancel();
        final asyncCommitCompleter = Completer<void>();
        final sAsync = bridge.onCapturedEvent.listen((_) async {
          await asyncCommitCompleter.future;
        });
        addTearDown(sAsync.cancel);

        var ackResolvedEarly = false;
        final pendingAckFuture =
            sendToDart('onCapturedEvent', const {
              'packageName': 'com.tencent.mm',
              'rawText': '微信支付\n全家便利店\n-¥12.50',
              'capturedAtMs': 1762845003000,
              'captureId': 'cap_async_wait_1',
            }).then((v) {
              ackResolvedEarly = true;
              return v;
            });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(ackResolvedEarly, isFalse);

        asyncCommitCompleter.complete();
        expect(await pendingAckFuture, isTrue);

        // 2) Throwing async listener returns `false` so native keeps persisted event & posts fallback
        await sAsync.cancel();
        final sThrowing = bridge.onCapturedEvent.listen((_) async {
          throw StateError('simulated DB busy');
        });
        addTearDown(sThrowing.cancel);
        expect(
          await sendToDart('onCapturedEvent', const {
            'packageName': 'com.tencent.mm',
            'rawText': '微信支付\n全家便利店\n-¥13.50',
            'capturedAtMs': 1762845004000,
            'captureId': 'cap_async_throw_1',
          }),
          isFalse,
        );

        // 3) Registered `setLiveCapturedEventHandler` awaits real SQLite commit before returning `true`
        await sThrowing.cancel();
        final handlerGate = Completer<void>();
        final liveService = AutoBillService(db, bridge: bridge);
        bridge.setLiveCapturedEventHandler((ev) async {
          await handlerGate.future;
          await liveService.ingestCapturedEvent(ev);
          return true;
        });
        var handlerAckDone = false;
        final handlerFuture =
            sendToDart('onCapturedEvent', const {
              'packageName': 'com.tencent.mm',
              'rawText': '微信支付\n霸王茶姬\n-¥21.00',
              'capturedAtMs': 1762845005000,
              'channel': 'notification',
              'captureId': 'cap_real_db_ack_1',
            }).then((v) {
              handlerAckDone = true;
              return v;
            });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(handlerAckDone, isFalse);
        expect(await liveService.listDrafts(), isEmpty);

        handlerGate.complete();
        expect(await handlerFuture, isTrue);
        final persistedDrafts = await liveService.listDrafts();
        expect(persistedDrafts, hasLength(1));
        expect(persistedDrafts.single.captureId, 'cap_real_db_ack_1');
      },
    );
  });

  group('Audit fixes F-02, F-06, F-08, F-10, F-11, F-14, F-15, F-16', () {
    test(
      'F-02 & F-06: iOS SilentQueueBillIntent (app_intent) bypasses Android package filter with colloquial fallback, while OTP/failed texts are rejected',
      () async {
        final bridge = InMemoryAutoBillBridge(
          initialCapturedEvents: const [
            CapturedPaymentEvent(
              packageName: 'Shortcuts',
              rawText: '无有效金额提示文本',
              capturedAtMs: 1762845000000,
              channel: captureChannelAppIntent,
            ),
            CapturedPaymentEvent(
              packageName: 'Shortcuts',
              rawText: '星巴克拿铁 32',
              capturedAtMs: 1762845001000,
              channel: captureChannelAppIntent,
            ),
          ],
        );
        addTearDown(bridge.dispose);
        final service = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: bridge,
        );

        final outcomes = await service.ingestCapturedEventsWithOutcomes();
        expect(outcomes[0].kind, AutoBillIngestKind.skipped);
        expect(outcomes[1].kind, AutoBillIngestKind.draftQueued);
        expect(outcomes[1].money?.storageMinor, BigInt.from(3200));
        expect(bridge.prompts, isEmpty);
        final drafts = await service.listDrafts();
        expect(drafts.single.displayApp, '快捷指令');

        // F-06: OTP and failed payment notifications must NOT sneak through colloquial fallback
        await expectLater(
          () => service.ingestSmartText(
            commandId: cmd(),
            text: '【招商银行】验证码839201，您正在进行消费288.00元交易',
          ),
          throwsA(isA<Failure>()),
        );
        await expectLater(
          () =>
              service.ingestSmartText(commandId: cmd(), text: '微信支付失败 66.00元'),
          throwsA(isA<Failure>()),
        );
      },
    );

    test(
      'F-08: preserves same-amount different-merchant & instant-refund captures within 15s while fusing cross-app gateway+bank twins in-place',
      () async {
        final cmbCardId = await ledger.createAsset(
          commandId: cmd(),
          name: '招商银行(8888)',
          initial: Money.parse('1000.00'),
        );
        final bridge = InMemoryAutoBillBridge();
        addTearDown(bridge.dispose);
        final service = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: bridge,
        );

        // 1. Two distinct merchants with identical amount 2s apart -> BOTH kept
        final m1 = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '微信支付\n肯德基\n-¥28.50',
          packageName: 'com.tencent.mm',
          capturedAtMs: 1762845000000,
          channel: 'notification',
          dispatchPrompt: false,
        );
        final m2 = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '微信支付\n麦当劳\n-¥28.50',
          packageName: 'com.tencent.mm',
          capturedAtMs: 1762845002000,
          channel: 'notification',
          dispatchPrompt: false,
        );
        expect(m1.kind, AutoBillIngestKind.draftQueued);
        expect(m2.kind, AutoBillIngestKind.draftQueued);
        expect(m2.draftId, isNot(equals(m1.draftId)));

        // 2. Expense followed 3s later by instant refund of same amount -> BOTH kept
        final refund = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '微信支付\n退款到账\n商户：肯德基\n退款金额：¥28.50',
          packageName: 'com.tencent.mm',
          capturedAtMs: 1762845003000,
          channel: 'notification',
          dispatchPrompt: false,
        );
        expect(refund.kind, AutoBillIngestKind.draftQueued);

        // 3. WeChat Pay (no card) + CMB SMS (tail 8888, no merchant) 2s apart -> fused into 1 draft with BOTH merchant & CMB card!
        final wx = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '微信支付\n瑞幸咖啡\n-¥19.90',
          packageName: 'com.tencent.mm',
          capturedAtMs: 1762845020000,
          channel: 'notification',
          dispatchPrompt: false,
        );
        final smsTwin = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '【招商银行】您尾号8888卡消费19.90元，余额980.10元',
          packageName: 'com.android.mms',
          capturedAtMs: 1762845022000,
          channel: 'notification',
          dispatchPrompt: false,
        );
        expect(wx.kind, AutoBillIngestKind.draftQueued);
        expect(smsTwin.kind, AutoBillIngestKind.duplicate);
        expect(smsTwin.draftId, wx.draftId);
        final enrichedDraft = (await service.listDrafts()).firstWhere(
          (d) => d.id == wx.draftId,
        );
        expect(enrichedDraft.primaryRemark, '瑞幸咖啡');
        expect(enrichedDraft.assetId, cmbCardId);
      },
    );

    test(
      'F-10 & F-16: foreign-currency conversion across AutoBill undo round-trip, OcrService, UrlSchemeService (transfer discount & newbill ref resolution), clearDiscount, and recent auto-confirmed list',
      () async {
        // Seed USD = 7.20 CNY
        await db
            .into(db.currencies)
            .insertOnConflictUpdate(
              CurrenciesCompanion.insert(
                code: 'USD',
                name: '美元',
                symbol: r'$',
                rateToAnchor: rateToAnchorFromPrice('7.20'),
                anchorCode: 'CNY',
              ),
            );
        final usdCardId = await ledger.createAsset(
          commandId: cmd(),
          name: '美元信用卡',
          currency: 'USD',
          initial: Money.parse('100.00'),
        );
        final cnyCardId = await ledger.createAsset(
          commandId: cmd(),
          name: '招行储蓄卡',
          currency: 'CNY',
          initial: Money.parse('1000.00'),
        );
        final cats = await (db.select(
          db.recordCategories,
        )..where((t) => t.accountBookId.equals(1))).get();
        final expCat = cats.firstWhere(
          (c) => c.type == RecordType.expense && !c.isHide,
        );
        await db
            .into(db.tags)
            .insert(
              TagsCompanion.insert(
                tagId: 'tag-trip',
                name: '出差',
                sort: const Value(1),
              ),
            );

        final bridge = InMemoryAutoBillBridge();
        addTearDown(bridge.dispose);
        final auto = AutoBillService(db, ledgerService: ledger, bridge: bridge);
        await auto.saveSettings(
          commandId: cmd(),
          settings: const AutoBillSettings(autoConfirmMatchedRules: true),
        );
        await auto.saveRule(
          commandId: cmd(),
          key: '星巴克臻选',
          info: AutoMapInfo(
            recordType: RecordType.expense,
            mapCategoryId: expCat.id,
            mapAssetId: usdCardId,
            bookId: 1,
            allowAutoConfirm: true,
          ),
        );

        // 1. Auto-confirm ¥36.00 CNY onto USD card -> $5.00 USD
        final autoFx = await auto.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '微信支付\n星巴克臻选\n-¥36.00',
          packageName: 'com.tencent.mm',
          capturedAtMs: 1762845100000,
          channel: 'notification',
          dispatchPrompt: false,
        );
        expect(autoFx.kind, AutoBillIngestKind.autoConfirmed);
        expect(autoFx.money?.storageMinor, BigInt.from(500));

        // F-16: Recent auto-confirmed bills list contains the record before undo
        final recentBefore = await auto.listRecentAutoConfirmedBills();
        expect(recentBefore.map((r) => r.recordId), contains(autoFx.recordId!));

        // 2. Undo auto-confirmed CNY->USD bill, then re-confirm onto USD card -> must STILL be $5.00 USD (not $36.00!)
        final restoredDraftId = await auto.undoAutoConfirmedRecord(
          commandId: cmd(),
          recordId: autoFx.recordId!,
        );
        expect(
          (await auto.listRecentAutoConfirmedBills()).map((r) => r.recordId),
          isNot(contains(autoFx.recordId!)),
        );
        final reconfirmedId = await auto.confirmDraft(
          commandId: cmd(),
          draftId: restoredDraftId,
        );
        final reconfirmedRec = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(reconfirmedId))).getSingle();
        expect(reconfirmedRec.moneyMinor, BigInt.from(500));
        expect(
          RecordExtra.parse(reconfirmedRec.extraInfo).currency?.sourceCode,
          'CNY',
        );

        // 3. clearDiscount: editing gross->net and clearing discount does NOT double-subtract
        final discDraftOut = await auto.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '微信支付\n付款成功\n收款方：面包房\n订单金额：¥30.00\n立减：¥4.00\n实付金额：¥26.00',
          packageName: 'com.tencent.mm',
          allowAutoConfirm: false,
          dispatchPrompt: false,
        );
        final netRecId = await auto.confirmDraft(
          commandId: cmd(),
          draftId: discDraftOut.draftId!,
          money: Money.parse('26.00'),
          discount: null,
          clearDiscount: true,
          assetId: cnyCardId,
        );
        final netRec = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(netRecId))).getSingle();
        expect(netRec.moneyMinor, BigInt.from(2600));
        expect(netRec.discountMinor, isNull);

        // 4. OcrService.confirmCandidates converts ¥36.00 -> $5.00 USD and USD 10.00 -> ¥72.00 CNY
        final ocr = OcrService(db, ledgerService: ledger);
        final ocrIds = await ocr.confirmCandidates(
          commandId: cmd(),
          candidates: [
            OcrBillCandidate(
              index: 0,
              type: RecordType.expense,
              money: Money.parse('36.00'),
              sourceCurrency: 'CNY',
              recordTimeMs: fixedNow.millisecondsSinceEpoch,
              merchant: '便利店',
              remark: '便利店',
              categoryId: expCat.id,
              assetId: usdCardId,
            ),
            OcrBillCandidate(
              index: 1,
              type: RecordType.expense,
              money: Money.parse('10.00'),
              sourceCurrency: 'USD',
              recordTimeMs: fixedNow.millisecondsSinceEpoch,
              merchant: 'AWS',
              remark: 'AWS',
              categoryId: expCat.id,
              assetId: cnyCardId,
            ),
          ],
        );
        final ocrRec0 = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(ocrIds[0]))).getSingle();
        final ocrRec1 = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(ocrIds[1]))).getSingle();
        expect(ocrRec0.moneyMinor, BigInt.from(500));
        expect(ocrRec1.moneyMinor, BigInt.from(7200));

        // 5. UrlSchemeService: foreign currency conversion, transfer discount, and newbill named ref resolution
        final urlSvc = UrlSchemeService(
          db,
          ledgerService: ledger,
          bridge: bridge,
          autoBillService: auto,
        );
        final urlFx = await urlSvc.executeUri(
          'tallyisle://addbill?type=0&money=36.00&currency=CNY&asset1=美元信用卡&remark=跨境咖啡',
          commandId: cmd(),
        );
        final urlFxRec = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(urlFx.createdRecordId!))).getSingle();
        expect(urlFxRec.moneyMinor, BigInt.from(500));

        final urlTransferDisc = await urlSvc.executeUri(
          'tallyisle://addbill?type=2&money=100.00&discount=5.00&asset1=招行储蓄卡&asset2=美元信用卡&currency=CNY',
          commandId: cmd(),
        );
        final trRec =
            await (db.select(db.records)..where(
                  (t) => t.recordId.equals(urlTransferDisc.createdRecordId!),
                ))
                .getSingle();
        expect(trRec.moneyMinor, BigInt.from(9500));
        expect(trRec.discountMinor, BigInt.from(500));

        final navRes = await urlSvc.executeUri(
          'tallyisle://newbill?type=0&money=28.00&discount=2.00&currency=CNY&category=${Uri.encodeComponent(expCat.name)}&asset1=${Uri.encodeComponent('招行储蓄卡')}&tags=出差&exbudget=1&exstat=1',
          commandId: cmd(),
        );
        final resolvedUri = Uri.parse(navRes.targetRoute!);
        expect(resolvedUri.queryParameters['cat'], '${expCat.id}');
        expect(resolvedUri.queryParameters['asset'], '$cnyCardId');
        expect(resolvedUri.queryParameters['tags'], 'tag-trip');
        expect(resolvedUri.queryParameters['discount'], '2.00');
        expect(resolvedUri.queryParameters['sc'], 'CNY');
        expect(resolvedUri.queryParameters['exbudget'], '1');
        expect(resolvedUri.queryParameters['exstat'], '1');
      },
    );

    test(
      'F-11, F-14, F-15: widget privacy policy (hideAssetMoney only, never AppLock), cascading parent isHide, and magic-byte MIME detection',
      () async {
        final widgetBridge = InMemoryAppWidgetBridge();
        addTearDown(widgetBridge.dispose);
        final widgetSvc = WidgetSnapshotService(db, bridge: widgetBridge);
        await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.parse('88.50'),
            bookId: 1,
            recordTime: fixedNow.millisecondsSinceEpoch,
            categoryId: 1,
          ),
        );

        // AppLock enabled while hideAssetMoney == false -> widgets remain unmasked!
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: appLockPreferenceKey,
                value: AppLockConfig(
                  enabled: true,
                  saltHex: '00' * 16,
                  hashHex: '11' * 32,
                ).encode(),
              ),
            );
        final openSnap = await widgetSvc.computeCurrentSnapshot(now: fixedNow);
        expect(openSnap.hideMoney, isFalse);
        expect(openSnap.expenseFormatted, '88.50');

        // Global hideAssetMoney == true -> widgets mask all amounts as ****
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: appSettingsPreferenceKey,
                value: AppSettings.defaults
                    .copyWith(hideAssetMoney: true)
                    .encode(),
              ),
            );
        final maskedSnap = await widgetSvc.computeCurrentSnapshot(
          now: fixedNow,
        );
        expect(maskedSnap.hideMoney, isTrue);
        expect(maskedSnap.expenseFormatted, '****');
        expect(maskedSnap.incomeFormatted, '****');
        expect(maskedSnap.balanceFormatted, '****');
        expect(maskedSnap.todayExpenseFormatted, '****');

        // F-14: Parent isHide cascades to unhidden child categories in filterVisibleCategories & OcrService
        final parentId = await db
            .into(db.recordCategories)
            .insert(
              RecordCategoriesCompanion.insert(
                accountBookId: 1,
                name: '隐藏父分类',
                type: RecordType.expense,
                isHide: const Value(true),
              ),
            );
        final orphanChildId = await db
            .into(db.recordCategories)
            .insert(
              RecordCategoriesCompanion.insert(
                accountBookId: 1,
                parentCatId: Value(parentId),
                name: '未标隐藏子分类',
                type: RecordType.expense,
                isHide: const Value(false),
              ),
            );
        final allCats = await (db.select(
          db.recordCategories,
        )..where((t) => t.accountBookId.equals(1))).get();
        final visible = filterVisibleCategories(
          allCats,
          type: RecordType.expense,
        );
        expect(visible.map((c) => c.id), isNot(contains(parentId)));
        expect(visible.map((c) => c.id), isNot(contains(orphanChildId)));

        final ocr = OcrService(db, ledgerService: ledger);
        final parsedCands = await ocr.parseTextToCandidates(
          '2026-11-11 12:00 未标隐藏子分类 -15.00',
        );
        expect(parsedCands.single.categoryId, isNot(equals(orphanChildId)));
        final confirmedIds = await ocr.confirmCandidates(
          commandId: cmd(),
          candidates: [parsedCands.single.copyWith(categoryId: orphanChildId)],
        );
        final savedRec = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(confirmedIds.single))).getSingle();
        expect(savedRec.recordCatId, isNot(equals(orphanChildId)));

        // AutoBillService must also block auto-confirm and quick-confirm onto
        // hidden categories or children of hidden parents!
        final cnyFundingId = await ledger.createAsset(
          commandId: cmd(),
          name: '测试微信',
          initial: Money.parse('200.00'),
        );
        final hiddenRuleSvc = AutoBillService(db, ledgerService: ledger);
        await hiddenRuleSvc.saveSettings(
          commandId: cmd(),
          settings: const AutoBillSettings(
            enableNotificationCapture: true,
            autoConfirmMatchedRules: true,
          ),
        );
        await hiddenRuleSvc.saveRule(
          commandId: cmd(),
          key: '孤儿分类咖啡',
          info: AutoMapInfo(
            bookId: 1,
            recordType: RecordType.expense,
            mapCategoryId: orphanChildId,
            mapAssetId: cnyFundingId,
            allowAutoConfirm: true,
          ),
        );
        final hiddenRuleOutcome = await hiddenRuleSvc
            .ingestPaymentTextWithOutcome(
              commandId: cmd(),
              rawText: '微信支付\n孤儿分类咖啡\n-¥16.00',
              packageName: 'com.tencent.mm',
              capturedAtMs: fixedNow.millisecondsSinceEpoch + 90000,
              channel: captureChannelNotification,
              allowAutoConfirm: true,
              dispatchPrompt: false,
            );
        expect(hiddenRuleOutcome.kind, AutoBillIngestKind.draftQueued);
        expect(hiddenRuleOutcome.recordId, isNull);
        expect(hiddenRuleOutcome.draftId, isNotNull);
        final quickRecId = await hiddenRuleSvc.confirmDraft(
          commandId: cmd(),
          draftId: hiddenRuleOutcome.draftId!,
        );
        final quickRec = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(quickRecId))).getSingle();
        expect(quickRec.recordCatId, isNot(equals(orphanChildId)));
        expect(quickRec.recordCatId, isNot(equals(parentId)));

        // F-15: Magic-byte MIME detection overrides misleading file extension
        expect(
          detectImageMimeType(
            Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]),
            fileName: 'no_ext_or_wrong.png',
          ),
          'image/jpeg',
        );
        expect(
          detectImageMimeType(
            Uint8List.fromList([
              0x00, 0x00, 0x00, 0x18,
              0x66, 0x74, 0x79, 0x70, // ftyp
              0x68, 0x65, 0x69, 0x63, // heic
            ]),
            fileName: 'IMG_0001.PNG',
          ),
          'image/heic',
        );
        expect(
          detectImageMimeType(
            Uint8List.fromList([1, 2, 3]),
            fileName: 'photo.heic',
          ),
          'image/heic',
        );
      },
    );

    test(
      'P1-NEW-02: 15s cross-app twin merge upgrades gross money when net-only draft merges with discounted gateway voucher',
      () async {
        final bridge = InMemoryAutoBillBridge();
        addTearDown(bridge.dispose);
        final service = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: bridge,
        );

        // 1. Bank SMS arrives first with net paid ¥15.00 (no discount info)
        final bankOut = await service.ingestCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'cmb.pb',
            rawText: '【招商银行】您尾号8888储蓄卡消费人民币15.00元',
            capturedAtMs: 1762845000000,
            channel: captureChannelNotification,
            captureId: 'cap_bank_first',
          ),
        );
        expect(bankOut.kind, AutoBillIngestKind.draftQueued);

        // 2. WeChat arrives 2s later with order gross ¥18.00, discount ¥3.00, net ¥15.00
        final wxOut = await service.ingestCapturedEvent(
          const CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText:
                '微信支付\n付款成功\n收款方：瑞幸咖啡\n订单金额：¥18.00\n支付立减金抵扣：-¥3.00\n实付金额：¥15.00',
            capturedAtMs: 1762845002000,
            channel: captureChannelNotification,
            captureId: 'cap_wx_second',
          ),
        );
        expect(wxOut.kind, AutoBillIngestKind.duplicate);
        expect(wxOut.draftId, bankOut.draftId);

        final merged = (await service.listDrafts()).single;
        expect(merged.money.storageMinor, BigInt.from(1800));
        expect(merged.discount?.storageMinor, BigInt.from(300));
        expect(merged.netMoney.storageMinor, BigInt.from(1500));
        expect(merged.primaryRemark, '瑞幸咖啡');

        // Both captureIds resolve to the same fused draftId!
        expect(
          await service.resolveDraftIdForCaptureId('cap_bank_first'),
          merged.id,
        );
        expect(
          await service.resolveDraftIdForCaptureId('cap_wx_second'),
          merged.id,
        );

        // Confirming books exact net ¥15.00 + discount ¥3.00 (never double-deducted ¥12.00!)
        final recId = await service.confirmDraft(
          commandId: cmd(),
          draftId: merged.id!,
        );
        final booked = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(recId))).getSingle();
        expect(booked.moneyMinor, BigInt.from(1500));
        expect(booked.discountMinor, BigInt.from(300));

        // Once confirmed, resolveDraftIdForCaptureId returns null cleanly
        expect(
          await service.resolveDraftIdForCaptureId('cap_wx_second'),
          isNull,
        );
      },
    );

    test(
      '90s accessibility detail-page dedup skips duplicate against record & active draft while allowing historical backfill',
      () async {
        final foodCat =
            await (db.select(db.recordCategories)..where(
                  (t) => t.name.equals('餐饮') & t.accountBookId.equals(1),
                ))
                .getSingle();
        final payTimeMs = DateTime(
          2026,
          12,
          4,
          12,
          10,
          0,
        ).millisecondsSinceEpoch;

        await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: Money.minor(BigInt.from(1850)),
            bookId: 1,
            recordTime: payTimeMs,
            categoryId: foodCat.id,
            remark: '生椰拿铁',
          ),
        );

        final bridge = InMemoryAutoBillBridge();
        addTearDown(bridge.dispose);
        final service = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: bridge,
        );

        // 1. Opening detail page 65s later (same day, same direction, exact ¥18.50) -> skipped as duplicate
        final dupToRecord = await service.ingestCapturedEvent(
          CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText:
                '账单详情\n-18.50\n当前状态：支付成功\n商品说明：生椰拿铁\n支付时间：2026-12-04 12:11:05\n交易单号：420001',
            capturedAtMs: payTimeMs + 65000,
            channel: captureChannelAccessibility,
          ),
        );
        expect(dupToRecord.created, isFalse);
        expect(await service.listDrafts(), isEmpty);

        // 2. Notification queues draft at 18:00:00; accessibility detail page at 18:01:10 -> skipped as duplicate
        final eveningMs = DateTime(
          2026,
          12,
          4,
          18,
          0,
          0,
        ).millisecondsSinceEpoch;
        final draftOut = await service.ingestCapturedEvent(
          CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText: '微信支付\n霸王茶姬\n-¥22.00',
            capturedAtMs: eveningMs,
            channel: captureChannelNotification,
          ),
        );
        expect(draftOut.kind, AutoBillIngestKind.draftQueued);

        final dupToDraft = await service.ingestCapturedEvent(
          CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText:
                '账单详情\n-22.00\n当前状态：支付成功\n商品说明：伯牙绝弦\n支付时间：2026-12-04 18:01:10\n交易单号：420002',
            capturedAtMs: eveningMs + 70000,
            channel: captureChannelAccessibility,
          ),
        );
        expect(dupToDraft.created, isFalse);
        expect(await service.listDrafts(), hasLength(1));

        // 3. Opening an unrecorded historical bill detail page from yesterday -> enqueued cleanly!
        final yesterdayDetail = await service.ingestCapturedEvent(
          CapturedPaymentEvent(
            packageName: 'com.tencent.mm',
            rawText:
                '账单详情\n-18.50\n当前状态：支付成功\n商品说明：补记昨日咖啡\n支付时间：2026-12-03 09:15:00\n交易单号：420000',
            capturedAtMs: eveningMs + 80000,
            channel: captureChannelAccessibility,
          ),
        );
        expect(yesterdayDetail.kind, AutoBillIngestKind.draftQueued);
        expect(await service.listDrafts(), hasLength(2));
      },
    );

    test(
      'strict prefill isolation: lexicon + meal slot & bank_card tail prefill drafts without ever triggering canAutoConfirm',
      () async {
        final foodCat =
            await (db.select(db.recordCategories)..where(
                  (t) => t.name.equals('餐饮') & t.accountBookId.equals(1),
                ))
                .getSingle();
        final breakfastCatId = await db
            .into(db.recordCategories)
            .insert(
              RecordCategoriesCompanion.insert(
                name: '早餐',
                type: RecordType.expense,
                parentCatId: Value(foodCat.id),
                accountBookId: 1,
              ),
            );
        final cmbDebitAssetId = await ledger.createAsset(
          commandId: cmd(),
          name: '工资主卡',
          initial: Money.minor(BigInt.from(100000)),
        );
        await db
            .into(db.bankCards)
            .insert(
              BankCardsCompanion.insert(
                cardType: BankCardType.debit,
                cardName: '招商银行储蓄卡',
                cardNo: '6225 8810 0000 7788',
                cardOwner: '本人',
                createDate: fixedNow.millisecondsSinceEpoch,
                cardAssetId: Value(cmbDebitAssetId),
              ),
            );

        final bridge = InMemoryAutoBillBridge();
        addTearDown(bridge.dispose);
        final service = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: bridge,
        );
        await service.saveSettings(
          commandId: cmd(),
          settings: const AutoBillSettings(autoConfirmMatchedRules: true),
        );

        // Rule 1: maps ONLY category (no asset in rule)
        await service.saveRule(
          commandId: cmd(),
          key: '肯德基',
          info: AutoMapInfo(mapCategoryId: foodCat.id, allowAutoConfirm: true),
        );
        // Rule 2: maps ONLY asset (no category in rule)
        await service.saveRule(
          commandId: cmd(),
          key: '永和大王',
          info: AutoMapInfo(
            mapAssetId: cmbDebitAssetId,
            allowAutoConfirm: true,
          ),
        );

        // Case A: Rule supplies category, bank_card tail 7788 claims asset -> MUST stay draftQueued!
        final morningMs = DateTime(2026, 12, 4, 8, 20).millisecondsSinceEpoch;
        final outA = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '【招商银行】您尾号7788储蓄卡于12月04日08:20在肯德基消费19.50元',
          packageName: 'cmb.pb',
          capturedAtMs: morningMs,
          channel: captureChannelNotification,
          dispatchPrompt: false,
        );
        expect(outA.kind, AutoBillIngestKind.draftQueued);
        expect(outA.categoryId, foodCat.id);
        expect(outA.assetId, cmbDebitAssetId);

        // Case B: Rule supplies asset, lexicon + 08:25 morning slot infers '早餐' -> MUST stay draftQueued!
        final outB = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '【招商银行】您尾号7788储蓄卡于12月04日08:25在永和大王消费12.00元',
          packageName: 'cmb.pb',
          capturedAtMs: morningMs + 300000,
          channel: captureChannelNotification,
          dispatchPrompt: false,
        );
        expect(outB.kind, AutoBillIngestKind.draftQueued);
        expect(outB.categoryId, breakfastCatId);
        expect(outB.assetId, cmbDebitAssetId);
        expect(await db.select(db.records).get(), isEmpty);
      },
    );

    test(
      'suppressNotificationCaptureIds, P3-02 app_intent no-AI guard, and customRegexRules persistence & native sync',
      () async {
        final fakeAi = _FakeAiClient();
        final bridge = InMemoryAutoBillBridge(
          status: const AccessibilityBridgeStatus.android(enabled: true),
          notificationListenerStatus:
              const AutoBillPermissionStatus.notificationListener(
                enabled: true,
              ),
          initialCapturedEvents: const [
            CapturedPaymentEvent(
              packageName: 'Shortcuts',
              rawText: '完全无法离线识别的杂音文本但不是验证码',
              capturedAtMs: 1762845000000,
              channel: captureChannelAppIntent,
              captureId: 'cap_ios_noise',
            ),
            CapturedPaymentEvent(
              packageName: 'com.icbc',
              rawText: '工行园区卡#档口=二楼面馆#实扣=16.50',
              capturedAtMs: 1762845005000,
              channel: captureChannelNotification,
              captureId: 'cap_clicked_cold',
            ),
          ],
        );
        addTearDown(bridge.dispose);
        final service = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: bridge,
          aiClient: fakeAi,
        );
        await service.saveAiParserConfig(
          commandId: cmd(),
          config: const AiBillParserConfig(
            enabled: true,
            baseUrl: 'https://api.example.com/v1',
            apiKey: 'sk-test',
            model: 'gpt-4o-mini',
          ),
        );

        // Save custom regex rule -> persisted in auto_bill_settings & synced to native config
        final savedRules = await service.saveCustomRegexRules(
          commandId: cmd(),
          rules: const [
            CustomRegexExtractRule(
              id: 'icbc_canteen',
              name: '工行园区卡',
              sourceFilter: 'com.icbc',
              pattern: r'档口=(?<merchant>[^#]+)#实扣=(?<amount>\d+\.\d{2})',
              fixedRecordType: 'expense',
            ),
          ],
        );
        expect(savedRules, hasLength(1));
        expect(bridge.lastSyncedConfig?.customRegexRules, hasLength(1));

        // Subsequent saveSettings preserves customRegexRules in ti_preference
        await service.saveSettings(
          commandId: cmd(),
          settings: const AutoBillSettings(
            captureStrictness: AutoBillCaptureStrictness.strict,
          ),
        );
        expect(await service.getCustomRegexRules(), hasLength(1));

        final outcomes = await service.ingestCapturedEventsWithOutcomes(
          suppressNotificationCaptureIds: const {'cap_clicked_cold'},
        );
        // 1. P3-02: app_intent miss NEVER calls external AI endpoint!
        expect(outcomes[0].kind, AutoBillIngestKind.skipped);
        expect(fakeAi.calls, 0);

        // 2. Custom regex matched ICBC canteen text, resolved captureId -> draftId, and suppressed duplicate prompt!
        expect(outcomes[1].kind, AutoBillIngestKind.draftQueued);
        expect(outcomes[1].money?.storageMinor, BigInt.from(1650));
        expect(outcomes[1].merchant, '二楼面馆');
        expect(bridge.prompts, isEmpty);
        expect(
          await service.resolveDraftIdForCaptureId('cap_clicked_cold'),
          outcomes[1].draftId,
        );
      },
    );

    test(
      'Decision 7A: prioritizeCaptureId ingests clicked capture first and fires onPrioritizedCaptureIngested before remaining backlog',
      () async {
        final foodCat =
            await (db.select(db.recordCategories)..where(
                  (t) => t.name.equals('餐饮') & t.accountBookId.equals(1),
                ))
                .getSingle();
        final walletId = await ledger.createAsset(
          commandId: cmd(),
          name: '零钱快通卡',
          initial: Money.minor(BigInt.from(80000)),
        );
        final bridge = InMemoryAutoBillBridge(
          status: const AccessibilityBridgeStatus.android(enabled: true),
          notificationListenerStatus:
              const AutoBillPermissionStatus.notificationListener(
                enabled: true,
              ),
          initialCapturedEvents: const [
            CapturedPaymentEvent(
              packageName: 'com.tencent.mm',
              rawText: '微信支付\n老积压早餐A\n-¥11.00',
              capturedAtMs: 1762845001000,
              channel: captureChannelNotification,
              captureId: 'cap-old-1',
            ),
            CapturedPaymentEvent(
              packageName: 'com.tencent.mm',
              rawText: '微信支付\n老积压午餐B\n-¥22.00',
              capturedAtMs: 1762845002000,
              channel: captureChannelNotification,
              captureId: 'cap-old-2',
            ),
            CapturedPaymentEvent(
              packageName: 'com.tencent.mm',
              rawText: '微信支付\n被点击奶茶C\n-¥33.00',
              capturedAtMs: 1762845003000,
              channel: captureChannelNotification,
              captureId: 'cap-tapped-target',
            ),
          ],
        );
        addTearDown(bridge.dispose);

        final timeline = <String>[];
        late final AutoBillService service;
        service = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: bridge,
          afterChange: () async {
            final drafts = await service.listDrafts();
            final latestCid = drafts.isEmpty ? 'none' : drafts.first.captureId;
            timeline.add('afterChange:$latestCid:count=${drafts.length}');
          },
        );
        await service.saveSettings(
          commandId: cmd(),
          settings: const AutoBillSettings(autoConfirmMatchedRules: true),
        );
        await service.saveRule(
          commandId: cmd(),
          key: '被点击奶茶C',
          info: AutoMapInfo(
            mapCategoryId: foodCat.id,
            mapAssetId: walletId,
            allowAutoConfirm: true,
          ),
        );

        final outcomes = await service.ingestCapturedEventsWithOutcomes(
          forceDraftOnly: true,
          allowAiFallback: false,
          prioritizeCaptureId: 'cap-tapped-target',
          suppressNotificationCaptureIds: const {'cap-tapped-target'},
          onPrioritizedCaptureIngested: () {
            timeline.add('onPrioritizedCaptureIngested');
          },
        );

        expect(outcomes, hasLength(3));
        expect(outcomes[0].kind, AutoBillIngestKind.draftQueued);
        expect(outcomes[0].merchant, '被点击奶茶C');
        expect(outcomes[0].money?.storageMinor, BigInt.from(3300));
        expect(outcomes[1].merchant, '老积压早餐A');
        expect(outcomes[2].merchant, '老积压午餐B');

        // Prioritized draft committed to SQLite and fired callback BEFORE backlog events!
        expect(timeline, const [
          'afterChange:cap-tapped-target:count=1',
          'onPrioritizedCaptureIngested',
          'afterChange:cap-old-1:count=2',
          'afterChange:cap-old-2:count=3',
        ]);
        // forceDraftOnly kept clicked event out of formal records and suppressed its prompt.
        expect(await db.select(db.records).get(), isEmpty);
        expect(
          bridge.prompts.any((p) => p.merchant.contains('被点击奶茶C')),
          isFalse,
        );
        expect(
          await service.resolveDraftIdForCaptureId('cap-tapped-target'),
          outcomes[0].draftId,
        );
      },
    );

    test(
      'Decision 7A: allowAiFallback=false skips remote AI client while deterministic offline parsing still succeeds',
      () async {
        final fakeAi = _FakeAiClient();
        final bridge = InMemoryAutoBillBridge(
          notificationListenerStatus:
              const AutoBillPermissionStatus.notificationListener(
                enabled: true,
              ),
          initialCapturedEvents: const [
            CapturedPaymentEvent(
              packageName: 'com.tencent.mm',
              rawText: '无法离线解析的模糊文本',
              capturedAtMs: 1762845010000,
              channel: captureChannelNotification,
              captureId: 'cap-unparseable',
            ),
            CapturedPaymentEvent(
              packageName: 'com.tencent.mm',
              rawText: '微信支付\n瑞幸咖啡\n-¥19.90',
              capturedAtMs: 1762845011000,
              channel: captureChannelNotification,
              captureId: 'cap-offline-ok',
            ),
          ],
        );
        addTearDown(bridge.dispose);
        final service = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: bridge,
          aiClient: fakeAi,
        );
        await service.saveAiParserConfig(
          commandId: cmd(),
          config: const AiBillParserConfig(
            enabled: true,
            baseUrl: 'https://api.example.com/v1',
            apiKey: 'sk-test-no-ai',
            model: 'gpt-4o-mini',
          ),
        );

        // 1. Direct interactive text with allowAiFallback: false MUST skip remote AI.
        await expectLater(
          () => service.ingestPaymentTextWithOutcome(
            commandId: cmd(),
            rawText: '今天随手买了点东西',
            allowNonPaymentSkip: false,
            allowAiFallback: false,
            dispatchPrompt: false,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );
        expect(fakeAi.calls, 0);

        // 2. Fast-track capture ingest with allowAiFallback: false never invokes AI,
        //    while deterministic offline payment parsing still queues KEY_DRAFT.
        final outcomes = await service.ingestCapturedEventsWithOutcomes(
          forceDraftOnly: true,
          allowAiFallback: false,
          prioritizeCaptureId: 'cap-offline-ok',
        );
        expect(fakeAi.calls, 0);
        expect(outcomes, hasLength(2));
        expect(outcomes[0].kind, AutoBillIngestKind.draftQueued);
        expect(outcomes[0].money?.storageMinor, BigInt.from(1990));
        expect(outcomes[1].kind, AutoBillIngestKind.skipped);

        // 3. Control check: default allowAiFallback: true invokes AI when offline parse fails.
        final aiOutcome = await service.ingestPaymentTextWithOutcome(
          commandId: cmd(),
          rawText: '今天随手买了点东西',
          allowNonPaymentSkip: false,
          dispatchPrompt: false,
        );
        expect(fakeAi.calls, 1);
        expect(aiOutcome.kind, AutoBillIngestKind.draftQueued);
        expect(aiOutcome.money?.storageMinor, BigInt.from(4200));
      },
    );

    test(
      'Decision 7A: single-flight mutex serializes concurrent ingestCapturedEvents calls with zero double-consume or duplicates',
      () async {
        final bridge = _SlowConsumeAutoBillBridge(
          initialCapturedEvents: const [
            CapturedPaymentEvent(
              packageName: 'com.tencent.mm',
              rawText: '微信支付\n并发测试店A\n-¥15.50',
              capturedAtMs: 1762845020000,
              channel: captureChannelNotification,
              captureId: 'cap-race-1',
            ),
            CapturedPaymentEvent(
              packageName: 'com.eg.android.AlipayGphone',
              rawText: '支付宝付款 28.00 元 并发测试店B',
              capturedAtMs: 1762845025000,
              channel: captureChannelNotification,
              captureId: 'cap-race-2',
            ),
          ],
        );
        addTearDown(bridge.dispose);
        final service = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: bridge,
        );

        final results = await Future.wait<int>([
          service.ingestCapturedEvents(
            forceDraftOnly: true,
            allowAiFallback: false,
            prioritizeCaptureId: 'cap-race-2',
            suppressNotificationCaptureIds: const {'cap-race-2'},
          ),
          service.ingestCapturedEvents(),
          service.ingestCapturedEvents(),
        ]);

        // Strict single-flight serialization: never >1 concurrent consumeCapturedEvents.
        expect(bridge.maxConcurrentConsume, 1);
        expect(bridge.totalConsumeCalls, 3);
        expect(results, const [2, 0, 0]);

        final drafts = await service.listDrafts();
        expect(drafts, hasLength(2));
        expect(drafts.map((d) => d.captureId).toSet(), const {
          'cap-race-1',
          'cap-race-2',
        });
      },
    );
  });
}

final class _SlowConsumeAutoBillBridge implements AutoBillBridge {
  _SlowConsumeAutoBillBridge({
    List<CapturedPaymentEvent> initialCapturedEvents = const [],
  }) : _inner = InMemoryAutoBillBridge(
         initialCapturedEvents: initialCapturedEvents,
         notificationListenerStatus:
             const AutoBillPermissionStatus.notificationListener(enabled: true),
       );

  final InMemoryAutoBillBridge _inner;
  int _inFlightConsume = 0;
  int maxConcurrentConsume = 0;
  int totalConsumeCalls = 0;

  @override
  Capability get capability => _inner.capability;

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
  Future<String?> consumePendingDeepLink() => _inner.consumePendingDeepLink();

  @override
  Stream<String> get onDeepLink => _inner.onDeepLink;

  @override
  Future<List<CapturedPaymentEvent>> consumeCapturedEvents() async {
    totalConsumeCalls++;
    _inFlightConsume++;
    if (_inFlightConsume > maxConcurrentConsume) {
      maxConcurrentConsume = _inFlightConsume;
    }
    try {
      // Simulate async bridge IPC latency before draining native queue;
      // without a mutex, concurrent callers would overlap here.
      await Future<void>.delayed(const Duration(milliseconds: 25));
      return await _inner.consumeCapturedEvents();
    } finally {
      _inFlightConsume--;
    }
  }

  @override
  Stream<CapturedPaymentEvent> get onCapturedEvent => _inner.onCapturedEvent;

  @override
  Future<List<AutoBillSharedPayload>> consumePendingSharedPayloads() =>
      _inner.consumePendingSharedPayloads();

  @override
  Stream<AutoBillSharedPayload> get onSharedPayload => _inner.onSharedPayload;

  @override
  Future<List<AutoBillPromptActionEvent>> consumePendingPromptActions() =>
      _inner.consumePendingPromptActions();

  @override
  Stream<AutoBillPromptActionEvent> get onPromptAction => _inner.onPromptAction;

  @override
  Future<OfflineOcrResult> recognizeImageOffline(
    Uint8List bytes, {
    String? fileName,
  }) => _inner.recognizeImageOffline(bytes, fileName: fileName);

  @override
  Future<void> dispose() => _inner.dispose();
}

final class _FakeAiClient implements AiBillParserClient {
  int calls = 0;

  @override
  Future<List<SmartBillParseResult>> parseText(
    String text, {
    required AiBillParserConfig config,
    required int nowMs,
    List<String> categoryNames = const [],
    List<String> assetNames = const [],
  }) async {
    calls++;
    return parseAiBillJsonResponse(
      '{"bills":[{"type":"expense","amount":"42.00","remark":"小票"}]}',
      nowMs: nowMs,
    );
  }

  @override
  Future<String> transcribeImage(
    Uint8List imageBytes, {
    required AiBillParserConfig config,
    String? fileName,
  }) async => '全家便利店\n实付金额: 12.00';
}
