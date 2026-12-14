import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart'
    show BooleanExpressionOperators, Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/app_version.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/automation/auto_bill_service.dart';
import 'package:tallyisle/data/automation/mcp_http_binding.dart';
import 'package:tallyisle/data/automation/mcp_server_service.dart';
import 'package:tallyisle/data/automation/mcp_tool_dispatcher.dart';
import 'package:tallyisle/data/automation/widget_snapshot_service.dart';
import 'package:tallyisle/data/backup/tally_backup_service.dart';
import 'package:tallyisle/data/catalog/catalog_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/debt/debt_service.dart';
import 'package:tallyisle/data/deposit/fixed_deposit_service.dart';
import 'package:tallyisle/data/installment/installment_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/reminder/reminder_service.dart';
import 'package:tallyisle/data/savings/savings_service.dart';
import 'package:tallyisle/data/settings/app_lock_service.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/data/settings/data_health_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_lock_rules.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/domain/rules/debt_rules.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart'
    show AssetListDisplayPrefs, prefKeyAssetListDisplayPrefs;
import 'package:tallyisle/domain/rules/budget_rules.dart';
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/domain/rules/mcp_rules.dart';
import 'package:tallyisle/domain/rules/savings_plan.dart';
import 'package:tallyisle/features/automation/automation_providers.dart';
import 'package:tallyisle/features/security/app_lock_providers.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';
import 'package:tallyisle/platform/biometrics.dart';
import 'package:tallyisle/platform/files.dart';
import 'package:tallyisle/platform/notifications.dart';

final class _RawHttpReply {
  const _RawHttpReply({
    required this.statusCode,
    required this.headers,
    required this.body,
  });

  final int statusCode;
  final Map<String, String> headers;
  final String body;
}

Future<_RawHttpReply> _sendHttp({
  required HttpClient client,
  required String method,
  required Uri uri,
  Map<String, String> headers = const <String, String>{},
  List<int>? bodyBytes,
}) async {
  final req = await client.openUrl(method, uri);
  headers.forEach(req.headers.set);
  if (bodyBytes != null) {
    req.contentLength = bodyBytes.length;
    req.add(bodyBytes);
  }
  final res = await req.close();
  final respHeaders = <String, String>{};
  res.headers.forEach((k, v) {
    if (v.isNotEmpty) respHeaders[k.toLowerCase()] = v.join(', ');
  });
  final text = await utf8.decoder.bind(res).join();
  return _RawHttpReply(
    statusCode: res.statusCode,
    headers: respHeaders,
    body: text,
  );
}

Map<String, Object?> _decodeToolPayload(Map<String, Object?> toolResult) {
  expect(
    toolResult.containsKey('structuredContent'),
    isFalse,
    reason: 'Duplicate structuredContent must be omitted for single-pass JSON',
  );
  final content = toolResult['content']! as List<Object?>;
  final text = (content.single! as Map<String, Object?>)['text']! as String;
  return jsonDecode(text) as Map<String, Object?>;
}

Future<List<(String, String)>> _readSchemaSnapshot(AppDatabase db) async {
  final rows = await db
      .customSelect(
        "SELECT name, COALESCE(sql, '') AS sql FROM sqlite_master "
        "WHERE type IN ('table', 'index', 'trigger', 'view') "
        "AND name NOT LIKE 'sqlite_%' "
        'ORDER BY type, name',
      )
      .get();
  return <(String, String)>[
    for (final r in rows) (r.read<String>('name'), r.read<String>('sql')),
  ];
}

final class _DropControllableServer extends BoundMcpHttpServer {
  _DropControllableServer({
    required this.host,
    required this.port,
    this.onDisconnected,
  });

  @override
  final String host;

  @override
  final int port;

  final void Function(String reason)? onDisconnected;
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  Future<bool> probeAlive() async => !_closed;

  void simulateOsSocketDrop() {
    _closed = true;
    onDisconnected?.call('模拟后台挂起关闭监听');
  }

  @override
  Future<void> close({bool force = false}) async {
    _closed = true;
  }
}

final class _ControllableHttpBinding implements McpHttpBinding {
  final List<_DropControllableServer> servers = <_DropControllableServer>[];
  List<String> lanIps = <String>['192.168.1.88'];

  @override
  bool get isSupported => true;

  @override
  Future<BoundMcpHttpServer> bind({
    required String host,
    required int port,
    required Future<McpHttpResponseData> Function(McpHttpRequestContext request)
    onRequest,
    void Function(String reason)? onDisconnected,
  }) async {
    final s = _DropControllableServer(
      host: host,
      port: port == 0 ? 39179 : port,
      onDisconnected: onDisconnected,
    );
    servers.add(s);
    return s;
  }

  @override
  Future<List<String>> listLocalIpv4Addresses() async => lanIps;
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test(
    'Embedded Streamable HTTP MCP Server: handshake, auth 401, 413 cap, tier gates, exact BigInt ledger writes, drafts, and zero-DDL check',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      final httpClient = HttpClient();
      McpServerService? service;

      try {
        // Capture baseline SQLite schema BEFORE touching McpServerService.
        final baselineSchema = await _readSchemaSnapshot(db);
        final tableCountRow = await db
            .customSelect(
              "SELECT COUNT(*) AS n FROM sqlite_master "
              "WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
            )
            .getSingle();
        expect(tableCountRow.read<int>('n'), 24);

        final ledger = LedgerService(db);
        final cardAssetId = await ledger.createAsset(
          commandId: 'seed-asset-card',
          name: '招商储蓄卡',
          initial: Money.parse('1000.00'),
        );
        final walletAssetId = await ledger.createAsset(
          commandId: 'seed-asset-wallet',
          name: '微信零钱',
          initial: Money.parse('200.00'),
        );

        final widgetBridge = InMemoryAppWidgetBridge();
        final widgetSvc = WidgetSnapshotService(db, bridge: widgetBridge);
        service = McpServerService(
          db,
          bindPortOverride: 0,
          widgetSnapshotService: widgetSvc,
        );

        // First getConfig() auto-persists generated 64-hex token in ti_preference.
        final initialCfg = await service.getConfig();
        expect(initialCfg.enabled, isFalse);
        expect(initialCfg.authToken, hasLength(64));
        final secondService = McpServerService(db, bindPortOverride: 0);
        final secondCfg = await secondService.getConfig();
        expect(secondCfg.authToken, initialCfg.authToken);
        await secondService.dispose();

        // Enable MCP server on 127.0.0.1 ephemeral port.
        await service.setEnabled(true, commandId: 'enable-mcp-1');
        final status = service.currentStatus;
        expect(status.isRunning, isTrue);
        expect(status.boundHost, '127.0.0.1');
        expect(status.port, greaterThan(0));

        final token = (await service.getConfig()).authToken;
        final mcpUri = Uri.parse('http://127.0.0.1:${status.port}/mcp');
        final healthUri = Uri.parse('http://127.0.0.1:${status.port}/health');

        Map<String, String> authHeaders([String? customToken]) =>
            <String, String>{
              'content-type': 'application/json',
              'authorization': 'Bearer ${customToken ?? token}',
            };

        Future<Map<String, Object?>> postRpc(
          Map<String, Object?> rpcBody, {
          String? customToken,
        }) async {
          final reply = await _sendHttp(
            client: httpClient,
            method: 'POST',
            uri: mcpUri,
            headers: authHeaders(customToken),
            bodyBytes: utf8.encode(jsonEncode(rpcBody)),
          );
          expect(reply.statusCode, 200);
          return jsonDecode(reply.body) as Map<String, Object?>;
        }

        // 1. Health check (200), unauthenticated POST /mcp (401), wrong token (401)
        final healthReply = await _sendHttp(
          client: httpClient,
          method: 'GET',
          uri: healthUri,
        );
        expect(healthReply.statusCode, 200);
        expect(
          (jsonDecode(healthReply.body) as Map)['service'],
          'tallyisle-mcp',
        );

        final unauthReply = await _sendHttp(
          client: httpClient,
          method: 'POST',
          uri: mcpUri,
          headers: const <String, String>{'content-type': 'application/json'},
          bodyBytes: utf8.encode('{"jsonrpc":"2.0","id":1,"method":"ping"}'),
        );
        expect(unauthReply.statusCode, 401);
        expect(unauthReply.headers['www-authenticate'], contains('Bearer'));
        expect(unauthReply.headers['connection'], 'close');

        final wrongTokenReply = await _sendHttp(
          client: httpClient,
          method: 'POST',
          uri: mcpUri,
          headers: authHeaders('wrong-token-value'),
          bodyBytes: utf8.encode('{"jsonrpc":"2.0","id":1,"method":"ping"}'),
        );
        expect(wrongTokenReply.statusCode, 401);

        // X-MCP-Token header also authenticates cleanly.
        final xTokenReply = await _sendHttp(
          client: httpClient,
          method: 'POST',
          uri: mcpUri,
          headers: <String, String>{
            'content-type': 'application/json',
            'x-mcp-token': token,
          },
          bodyBytes: utf8.encode('{"jsonrpc":"2.0","id":99,"method":"ping"}'),
        );
        expect(xTokenReply.statusCode, 200);

        // GET /mcp -> 405, DELETE /mcp -> 200, >1 MiB body -> 413
        final getMcpReply = await _sendHttp(
          client: httpClient,
          method: 'GET',
          uri: mcpUri,
          headers: authHeaders(),
        );
        expect(getMcpReply.statusCode, 405);
        expect(getMcpReply.headers['connection'], 'close');

        final deleteMcpReply = await _sendHttp(
          client: httpClient,
          method: 'DELETE',
          uri: mcpUri,
          headers: authHeaders(),
        );
        expect(deleteMcpReply.statusCode, 200);

        final oversizedBytes = List<int>.filled(
          maxMcpRequestBodyBytes + 128,
          0x20,
        );
        final tooLargeReply = await _sendHttp(
          client: httpClient,
          method: 'POST',
          uri: mcpUri,
          headers: authHeaders(),
          bodyBytes: oversizedBytes,
        );
        expect(tooLargeReply.statusCode, 413);
        expect(tooLargeReply.headers['connection'], 'close');

        // 2. MCP Handshake: initialize + notifications/initialized (202 Accepted) + resources/templates/list
        for (final ver in const <String>[
          '2025-06-18',
          '2025-03-26',
          '2024-11-05',
        ]) {
          final initRes = await postRpc(<String, Object?>{
            'jsonrpc': '2.0',
            'id': 'init-$ver',
            'method': 'initialize',
            'params': <String, Object?>{
              'protocolVersion': ver,
              'capabilities': const <String, Object?>{},
              'clientInfo': const <String, Object?>{
                'name': 'test-agent',
                'version': '1.0.0',
              },
            },
          });
          final result = initRes['result']! as Map<String, Object?>;
          expect(result['protocolVersion'], ver);
          expect(result['serverInfo'], <String, Object?>{
            'name': 'tallyisle-mcp',
            'version': appVersionName,
          });
          expect(result['capabilities'], <String, Object?>{
            'tools': <String, Object?>{'listChanged': false},
            'resources': const <String, Object?>{},
          });
        }

        final tplListRes = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 'tpl-list',
          'method': 'resources/templates/list',
        });
        expect(tplListRes['result'], <String, Object?>{
          'resourceTemplates': const <Object>[],
        });

        final notifReply = await _sendHttp(
          client: httpClient,
          method: 'POST',
          uri: mcpUri,
          headers: authHeaders(),
          bodyBytes: utf8.encode(
            jsonEncode(const <String, Object?>{
              'jsonrpc': '2.0',
              'method': 'notifications/initialized',
            }),
          ),
        );
        expect(notifReply.statusCode, 202);
        expect(notifReply.body, isEmpty);

        // 3. Resources list & read
        final resList = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 2,
          'method': 'resources/list',
        });
        final resources =
            (resList['result']! as Map<String, Object?>)['resources']!
                as List<Object?>;
        expect(resources, hasLength(3));

        for (final uri in const <String>[
          'tallyisle://overview',
          'tallyisle://books',
          'tallyisle://assets',
        ]) {
          final resRead = await postRpc(<String, Object?>{
            'jsonrpc': '2.0',
            'id': 'read-$uri',
            'method': 'resources/read',
            'params': <String, Object?>{'uri': uri},
          });
          final contents =
              (resRead['result']! as Map<String, Object?>)['contents']!
                  as List<Object?>;
          final text =
              (contents.single! as Map<String, Object?>)['text']! as String;
          expect(jsonDecode(text), isA<Map<String, Object?>>());
        }

        // 4. Permission tier enforcement: readOnly -> 7 tools, blocks create_record
        await service.setPermissionTier(McpPermissionTier.readOnly);
        final roList = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 10,
          'method': 'tools/list',
        });
        final roTools =
            (roList['result']! as Map<String, Object?>)['tools']!
                as List<Object?>;
        expect(roTools, hasLength(7));

        final blockedAppend = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 11,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'create_record',
            'arguments': <String, Object?>{
              'amount': '50.00',
              'category': '餐饮',
              'asset': '招商储蓄卡',
            },
          },
        });
        expect((blockedAppend['result']! as Map)['isError'], isTrue);
        expect(await db.select(db.records).get(), isEmpty);

        // 5. readAppend -> 12 tools, allows create_record & create_record_draft, blocks delete_record
        await service.setPermissionTier(McpPermissionTier.readAppend);
        final raList = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 20,
          'method': 'tools/list',
        });
        expect(
          ((raList['result']! as Map<String, Object?>)['tools']! as List),
          hasLength(12),
        );

        final snapshotsBeforeWrite = widgetBridge.snapshotHistory.length;
        final createCall = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 21,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'create_record',
            'arguments': <String, Object?>{
              'type': 'expense',
              'amount': '38.55',
              'category': '餐饮',
              'asset': '招商储蓄卡',
              'remark': 'AI 记午餐',
              'record_time': '2026-11-24 12:30:00',
              'command_id': 'mcp-idempotent-1',
            },
          },
        });
        final createRes = createCall['result']! as Map<String, Object?>;
        expect(createRes['isError'], isFalse);
        expect(
          widgetBridge.snapshotHistory.length,
          greaterThan(snapshotsBeforeWrite),
        );
        final createdPayload = _decodeToolPayload(createRes);
        final createdRecordId = createdPayload['record_id']! as String;
        expect(createdPayload['money_minor'], '3855');
        expect(createdPayload['asset_balance_minor'], '96145');
        expect(createdPayload['asset_balance_decimal'], '961.45');

        // Idempotent retry with identical command_id must not double-deduct!
        final retryCall = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 22,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'create_record',
            'arguments': <String, Object?>{
              'type': 'expense',
              'amount': '38.55',
              'category': '餐饮',
              'asset': '招商储蓄卡',
              'remark': 'AI 记午餐',
              'record_time': '2026-11-24 12:30:00',
              'command_id': 'mcp-idempotent-1',
            },
          },
        });
        final retryPayload = _decodeToolPayload(
          retryCall['result']! as Map<String, Object?>,
        );
        expect(retryPayload['record_id'], createdRecordId);
        final cardAfterRetry = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(cardAssetId))).getSingle();
        expect(cardAfterRetry.balanceMinor, BigInt.from(96145));

        // Transfer with fee in readAppend
        final transferCall = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 23,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'create_record',
            'arguments': <String, Object?>{
              'type': 'transfer',
              'amount': '100.00',
              'fee': '1.20',
              'from_asset': '招商储蓄卡',
              'to_asset': '微信零钱',
              'remark': '充值零钱',
            },
          },
        });
        expect((transferCall['result']! as Map)['isError'], isFalse);
        final cardAfterTransfer = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(cardAssetId))).getSingle();
        final walletAfterTransfer = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(walletAssetId))).getSingle();
        // 96145 - 10000 - 120 = 86025; 20000 + 10000 = 30000
        expect(cardAfterTransfer.balanceMinor, BigInt.from(86025));
        expect(walletAfterTransfer.balanceMinor, BigInt.from(30000));

        // create_record_draft writes KEY_DRAFT into auto_map without touching balance
        final draftCall = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 24,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'create_record_draft',
            'arguments': <String, Object?>{
              'amount': '19.90',
              'category': '购物',
              'asset': '微信零钱',
              'remark': '待核对咖啡豆',
            },
          },
        });
        expect((draftCall['result']! as Map)['isError'], isFalse);
        final draftRows = await db.select(db.autoMaps).get();
        expect(draftRows, hasLength(1));
        expect(draftRows.single.key, 'KEY_DRAFT');
        final walletAfterDraft = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(walletAssetId))).getSingle();
        expect(walletAfterDraft.balanceMinor, BigInt.from(30000));

        // create_note, create_wish, create_category_or_tag in readAppend
        final noteRes = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 25,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'create_note',
            'arguments': <String, Object?>{
              'title': '月度复盘',
              'content': '控制外卖支出',
            },
          },
        });
        final noteId =
            _decodeToolPayload(
                  noteRes['result']! as Map<String, Object?>,
                )['id']!
                as int;

        final wishRes = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 26,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'create_wish',
            'arguments': <String, Object?>{
              'content': '降噪耳机',
              'value': '1599.00',
            },
          },
        });
        expect((wishRes['result']! as Map)['isError'], isFalse);

        final tagRes = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 27,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'create_category_or_tag',
            'arguments': <String, Object?>{'kind': 'tag', 'name': 'AI标签'},
          },
        });
        expect((tagRes['result']! as Map)['isError'], isFalse);

        // Full-access tool blocked in readAppend with clear isError: true
        final blockedFull = await postRpc(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 28,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'delete_record',
            'arguments': <String, Object?>{'record_id': createdRecordId},
          },
        });
        expect((blockedFull['result']! as Map)['isError'], isTrue);

        // 6. fullAccess -> all 20 tools + refund, reimbursement, budget, delete
        await service.setPermissionTier(McpPermissionTier.fullAccess);
        final faList = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 30,
          'method': 'tools/list',
        });
        expect(
          ((faList['result']! as Map<String, Object?>)['tools']! as List),
          hasLength(20),
        );

        final refundCall = await postRpc(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 31,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'record_refund',
            'arguments': <String, Object?>{
              'origin_id': createdRecordId,
              'amount': '8.55',
              'remark': '菜品退差价',
            },
          },
        });
        expect((refundCall['result']! as Map)['isError'], isFalse);
        final cardAfterRefund = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(cardAssetId))).getSingle();
        // 86025 + 855 = 86880
        expect(cardAfterRefund.balanceMinor, BigInt.from(86880));

        // Reimbursable + record_reimbursement
        final reimbBillCall = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 32,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'create_record',
            'arguments': <String, Object?>{
              'type': 'reimbursable',
              'amount': '200.00',
              'category': '交通',
              'from_asset': '招商储蓄卡',
              'remark': '出差打车垫付',
            },
          },
        });
        final reimbOriginId =
            _decodeToolPayload(
                  reimbBillCall['result']! as Map<String, Object?>,
                )['record_id']!
                as String;

        final reimbSettleCall = await postRpc(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 33,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'record_reimbursement',
            'arguments': <String, Object?>{
              'origin_id': reimbOriginId,
              'amount': '150.00',
              'asset': '招商储蓄卡',
            },
          },
        });
        expect((reimbSettleCall['result']! as Map)['isError'], isFalse);

        // Upsert & read budget
        final budgetUpsert = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 34,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'upsert_budget',
            'arguments': <String, Object?>{
              'section': '2026-11',
              'category': '餐饮',
              'amount': '1500.00',
            },
          },
        });
        final budgetId =
            _decodeToolPayload(
                  budgetUpsert['result']! as Map<String, Object?>,
                )['budget_id']!
                as int;

        // Exercise all 7 read tools cleanly
        for (final (id, toolName, toolArgs)
            in <(int, String, Map<String, Object?>)>[
              (40, 'get_overview', const <String, Object?>{}),
              (41, 'list_catalog', const <String, Object?>{}),
              (
                42,
                'query_records',
                const <String, Object?>{
                  'start_date': '2026-11-01',
                  'end_date': '2026-11-30',
                  'limit': 20,
                },
              ),
              (
                43,
                'get_record_detail',
                <String, Object?>{'record_id': createdRecordId},
              ),
              (
                44,
                'get_statistics',
                const <String, Object?>{
                  'start_date': '2026-11-01',
                  'end_date': '2026-11-30',
                },
              ),
              (
                45,
                'get_budgets',
                const <String, Object?>{'section': '2026-11'},
              ),
              (46, 'list_plans_and_notes', const <String, Object?>{}),
            ]) {
          final r = await postRpc(<String, Object?>{
            'jsonrpc': '2.0',
            'id': id,
            'method': 'tools/call',
            'params': <String, Object?>{
              'name': toolName,
              'arguments': toolArgs,
            },
          });
          expect((r['result']! as Map)['isError'], isFalse, reason: toolName);
        }

        // Update & trash note, delete budget, update & delete record
        final updNote = await postRpc(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 50,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'update_note',
            'arguments': <String, Object?>{'id': noteId, 'content': '更新后的复盘内容'},
          },
        });
        expect((updNote['result']! as Map)['isError'], isFalse);

        final trashNote = await postRpc(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 51,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'trash_note',
            'arguments': <String, Object?>{'id': noteId},
          },
        });
        expect((trashNote['result']! as Map)['isError'], isFalse);

        final delBudget = await postRpc(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 52,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'delete_budget',
            'arguments': <String, Object?>{'budget_id': budgetId},
          },
        });
        expect((delBudget['result']! as Map)['isError'], isFalse);

        final updRec = await postRpc(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 53,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'update_record',
            'arguments': <String, Object?>{
              'record_id': createdRecordId,
              'amount': '40.00',
              'remark': 'AI 修改午餐金额',
            },
          },
        });
        expect((updRec['result']! as Map)['isError'], isFalse);

        final delRec = await postRpc(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 54,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'delete_record',
            'arguments': <String, Object?>{'record_id': createdRecordId},
          },
        });
        expect((delRec['result']! as Map)['isError'], isFalse);

        expect(service.currentStatus.requestCount, greaterThanOrEqualTo(20));
        expect(service.currentStatus.lastRequestAtMs, isNotNull);

        // 7. Strict sqlite_master zero-DDL verification
        final postSchema = await _readSchemaSnapshot(db);
        expect(postSchema, equals(baselineSchema));
      } finally {
        httpClient.close(force: true);
        await service?.dispose();
        await db.close();
      }
    },
  );

  test(
    'MCP update_record & create_record audit regressions: FX snapshot integrity (1a/1b/1c), 5 update_record edge cases, and plan-linked locks',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      final httpClient = HttpClient();
      McpServerService? service;

      try {
        // Seed USD & JPY currencies:
        // 1 USD = 8 CNY -> rate_to_anchor = 0.125
        // 1 CNY = 100 JPY -> rate_to_anchor = 100
        await db
            .into(db.currencies)
            .insertOnConflictUpdate(
              CurrenciesCompanion.insert(
                code: 'USD',
                name: '美元',
                symbol: r'$',
                rateToAnchor: '0.125',
                anchorCode: 'CNY',
              ),
            );
        await db
            .into(db.currencies)
            .insertOnConflictUpdate(
              CurrenciesCompanion.insert(
                code: 'JPY',
                name: '日元',
                symbol: '¥',
                rateToAnchor: '100',
                anchorCode: 'CNY',
              ),
            );

        final ledger = LedgerService(db);
        final usdCardId = await ledger.createAsset(
          commandId: 'fx-seed-usd',
          name: '美元卡',
          initial: Money.parse('500.00', currency: 'USD'),
          currency: 'USD',
        );
        final usdCashId = await ledger.createAsset(
          commandId: 'fx-seed-usd2',
          name: '美元现金',
          initial: Money.parse('200.00', currency: 'USD'),
          currency: 'USD',
        );
        await ledger.createAsset(
          commandId: 'fx-seed-jpy',
          name: '日元卡',
          initial: Money.parse('1000.00', currency: 'JPY'),
          currency: 'JPY',
        );
        final cnyCardId = await ledger.createAsset(
          commandId: 'fx-seed-cny1',
          name: '招行卡',
          initial: Money.parse('2000.00'),
        );
        final cnyWalletId = await ledger.createAsset(
          commandId: 'fx-seed-cny2',
          name: '零钱包',
          initial: Money.parse('1000.00'),
        );

        final catalog = CatalogService(db);
        final book2Id = await catalog.createBook(
          commandId: 'seed-book2',
          name: '旅行账本',
        );

        service = McpServerService(db, bindPortOverride: 0);
        await service.saveConfig(
          (await service.getConfig()).copyWith(
            enabled: true,
            permissionTier: McpPermissionTier.fullAccess,
          ),
        );
        final token = (await service.getConfig()).authToken;
        final mcpUri = Uri.parse(
          'http://127.0.0.1:${service.currentStatus.port}/mcp',
        );

        Future<Map<String, Object?>> callTool(
          String name,
          Map<String, Object?> args,
        ) async {
          final reply = await _sendHttp(
            client: httpClient,
            method: 'POST',
            uri: mcpUri,
            headers: <String, String>{
              'content-type': 'application/json',
              'authorization': 'Bearer $token',
            },
            bodyBytes: utf8.encode(
              jsonEncode(<String, Object?>{
                'jsonrpc': '2.0',
                'id': 'audit-$name-${DateTime.now().microsecondsSinceEpoch}',
                'method': 'tools/call',
                'params': <String, Object?>{'name': name, 'arguments': args},
              }),
            ),
          );
          expect(reply.statusCode, 200);
          return (jsonDecode(reply.body) as Map<String, Object?>)['result']!
              as Map<String, Object?>;
        }

        // Reject tiny foreign amount whose converted base/target minor rounds to 0!
        final zeroConv = await callTool('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '0.01',
          'category': '餐饮',
          'asset': '日元卡',
        });
        expect(zeroConv['isError'], isTrue);

        // --- Bug 1c + FX read accuracy: Cross-currency transfer USD -> CNY ---
        final txCreate = await callTool('create_record', <String, Object?>{
          'type': 'transfer',
          'amount': '100.00',
          'from_asset': '美元卡',
          'to_asset': '招行卡',
          'remark': '结汇',
        });
        expect(txCreate['isError'], isFalse);
        final txId = _decodeToolPayload(txCreate)['record_id']! as String;

        // Verify query_records & get_record_detail report source USD (100.00) + target CNY (800.00)
        final txDetail = _decodeToolPayload(
          await callTool('get_record_detail', <String, Object?>{
            'record_id': txId,
          }),
        );
        expect(txDetail['currency'], 'USD');
        expect(txDetail['money_decimal'], '100.00');
        expect(txDetail['target_currency'], 'CNY');
        expect(txDetail['target_money_decimal'], '800.00');

        // 美元卡: 500 - 100 = 400.00 USD; 招行卡: 2000 + 800 = 2800.00 CNY
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(usdCardId))).getSingle()).balanceMinor,
          BigInt.from(40000),
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyCardId))).getSingle()).balanceMinor,
          BigInt.from(280000),
        );

        // Change USD rate to 1 USD = 10 CNY (0.1), then edit ONLY remark
        await (db.update(db.currencies)..where((t) => t.code.equals('USD')))
            .write(const CurrenciesCompanion(rateToAnchor: Value('0.1')));
        final txRemarkEdit = await callTool('update_record', <String, Object?>{
          'record_id': txId,
          'remark': '结汇仅改备注',
        });
        expect(txRemarkEdit['isError'], isFalse);
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyCardId))).getSingle()).balanceMinor,
          BigInt.from(280000),
        );

        // --- [P0-01] + Bug 1a: Switching foreign -> CNY transfer source requires explicit amount, then clears CurrencySnapshot ---
        final txSwitchMissingAmt = await callTool(
          'update_record',
          <String, Object?>{'record_id': txId, 'from_asset': '零钱包'},
        );
        expect(txSwitchMissingAmt['isError'], isTrue);

        final txSwitchToCny = await callTool('update_record', <String, Object?>{
          'record_id': txId,
          'from_asset': '零钱包',
          'amount': '100.00',
        });
        expect(txSwitchToCny['isError'], isFalse);
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(usdCardId))).getSingle()).balanceMinor,
          BigInt.from(50000),
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyWalletId))).getSingle()).balanceMinor,
          BigInt.from(90000),
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyCardId))).getSingle()).balanceMinor,
          BigInt.from(210000),
        );

        // --- update_record Fix #4: Changing transfer -> expense inherits from_asset & maps category ---
        final txToExp = await callTool('update_record', <String, Object?>{
          'record_id': txId,
          'type': 'expense',
          'category': '餐饮',
        });
        expect(txToExp['isError'], isFalse);
        final txToExpRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(txId))).getSingle();
        expect(txToExpRow.type, RecordType.expense);
        expect(txToExpRow.assetId, cnyWalletId); // Inherited old fromAssetId!

        // --- update_record Fix #5: Cross-book move without explicit category maps same-name category ---
        final crossBookMove = await callTool('update_record', <String, Object?>{
          'record_id': txId,
          'book': '$book2Id',
        });
        expect(crossBookMove['isError'], isFalse);
        final movedRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(txId))).getSingle();
        expect(movedRow.accountBookId, book2Id);
        final movedCat = await (db.select(
          db.recordCategories,
        )..where((t) => t.id.equals(movedRow.recordCatId))).getSingle();
        expect(movedCat.accountBookId, book2Id);
        expect(movedCat.name, '餐饮');

        // --- update_record Fix #1: Bill with sc != ac (JPY bill paid on USD card) switching to another USD account preserves sc='JPY'! ---
        final jpyOnUsdId = await ledger.saveRecord(
          commandId: 'seed-sc-ne-ac',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('20.00', currency: 'USD'),
            discount: Money.zero('USD'),
            recordTime: DateTime(2026, 11, 18, 12).millisecondsSinceEpoch,
            categoryId:
                (await (db.select(db.recordCategories)..where(
                          (c) =>
                              c.accountBookId.equals(1) &
                              c.name.equals('餐饮') &
                              c.type.equals(RecordType.expense),
                        ))
                        .getSingle())
                    .id,
            assetId: usdCardId,
            extra: RecordExtra()
              ..currency = CurrencySnapshot(
                sourceCode: 'JPY',
                sourceGross: BigInt.from(300000),
                assetCode: 'USD',
                assetNet: BigInt.from(2000),
                baseCode: 'CNY',
                baseAmount: BigInt.from(20000),
              ),
          ),
        );
        final switchSameUsd = await callTool('update_record', <String, Object?>{
          'record_id': jpyOnUsdId,
          'asset': '美元现金',
          'remark': '换美元现金付日元账单',
        });
        expect(switchSameUsd['isError'], isFalse);
        final afterSameUsd = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(jpyOnUsdId))).getSingle();
        final preservedSnap = RecordExtra.parse(
          afterSameUsd.extraInfo,
        ).currency!;
        expect(preservedSnap.sourceCode, 'JPY');
        expect(preservedSnap.sourceGross, BigInt.from(300000));
        expect(afterSameUsd.assetId, usdCashId);

        // --- update_record Fix #2: Accountless FX bill (`assetId == -1`, `sc == 'USD'`) remark edit preserves USD snapshot! ---
        final foodCatBook1 =
            await (db.select(db.recordCategories)..where(
                  (c) =>
                      c.accountBookId.equals(1) &
                      c.name.equals('餐饮') &
                      c.type.equals(RecordType.expense),
                ))
                .getSingle();
        final noAssetFxId = await ledger.saveRecord(
          commandId: 'seed-no-asset-fx',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('150.00'), // 15.00 USD * 10 = 150.00 CNY
            recordTime: DateTime(2026, 11, 19, 12).millisecondsSinceEpoch,
            categoryId: foodCatBook1.id,
            assetId: noRef,
            extra: RecordExtra()
              ..currency = CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(1500),
                baseCode: 'CNY',
                baseAmount: BigInt.from(15000),
              ),
          ),
        );
        final editNoAssetFx = await callTool('update_record', <String, Object?>{
          'record_id': noAssetFxId,
          'remark': '无账户外币单改备注',
        });
        expect(editNoAssetFx['isError'], isFalse);
        final noAssetAfter = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(noAssetFxId))).getSingle();
        expect(
          RecordExtra.parse(noAssetAfter.extraInfo).currency?.sourceCode,
          'USD',
        );

        // --- update_record Fix #3: Legacy `type=3` (`reimbursable`) where `fromAssetId == -1` and `assetId > 0` preserves funding account! ---
        const legacyReimbId = 'legacy-reimb-row-1';
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: legacyReimbId,
                accountBookId: 1,
                type: RecordType.reimbursable,
                moneyMinor: BigInt.from(8000),
                recordTime: DateTime(2026, 11, 20, 10).millisecondsSinceEpoch,
                createDate: Value(
                  DateTime(2026, 11, 20, 10).millisecondsSinceEpoch,
                ),
                assetId: Value(cnyWalletId),
                fromAssetId: const Value(noRef),
                remark: const Value('旧版垫付单'),
              ),
            );
        await (db.update(db.assets)..where((t) => t.id.equals(cnyWalletId)))
            .write(AssetsCompanion(balanceMinor: Value(BigInt.from(82000))));
        final editLegacyReimb = await callTool(
          'update_record',
          <String, Object?>{'record_id': legacyReimbId, 'remark': '旧版垫付改备注'},
        );
        expect(editLegacyReimb['isError'], isFalse);
        final legacyAfter = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(legacyReimbId))).getSingle();
        expect(legacyAfter.fromAssetId, cnyWalletId);
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyWalletId))).getSingle()).balanceMinor,
          BigInt.from(82000),
        );

        // --- Bug 1b: Foreign expense discount edit (`amount = net`, `gross = amount + discount`) ---
        final fxExpCreate = await callTool('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '50.00',
          'category': '餐饮',
          'asset': '美元卡',
          'remark': '海外晚餐',
        });
        expect(fxExpCreate['isError'], isFalse);
        final fxExpId = _decodeToolPayload(fxExpCreate)['record_id']! as String;

        final fxDiscEdit = await callTool('update_record', <String, Object?>{
          'record_id': fxExpId,
          'discount': '5.00',
        });
        expect(fxDiscEdit['isError'], isFalse);
        final afterDiscRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(fxExpId))).getSingle();
        final afterDiscSnap = RecordExtra.parse(
          afterDiscRow.extraInfo,
        ).currency!;
        expect(afterDiscSnap.sourceCode, 'USD');
        expect(afterDiscSnap.sourceGross, BigInt.from(5500));
        expect(afterDiscSnap.assetNet, BigInt.from(5000));
        expect(afterDiscRow.discountMinor, BigInt.from(500));

        // --- Plan-linked locks: Installment, Savings check-in, Fixed deposit, Debt & Advance ---
        // 1. Installment record lock (update, delete, refund all blocked!)
        final creditId = await ledger.createAsset(
          commandId: 'seed-credit-inst',
          name: '招行信用卡',
          type: AssetType.credit,
          initial: Money.zero(),
          limit: Money.parse('50000.00'),
          creditInfo:
              (CreditInfo()
                    ..billDay = 10
                    ..repaymentDay = 28)
                  .encode(),
        );
        final instSvc = InstallmentService(db);
        await instSvc.createInstallment(
          commandId: 'seed-inst-1',
          draft: InstallmentDraft(
            name: '手机分期',
            principal: Money.parse('3000.00'),
            periods: 3,
            charge: Money.parse('30.00'),
            startDateMs: DateTime(2026, 10, 1).millisecondsSinceEpoch,
            assetId: creditId,
            bookId: 1,
            catchUpDueNow: true,
          ),
        );
        final instRecords = await (db.select(
          db.records,
        )..where((t) => t.installment.isNotNull())).get();
        expect(instRecords, isNotEmpty);
        for (final tool in const <String>[
          'update_record',
          'delete_record',
          'record_refund',
        ]) {
          final res = await callTool(tool, <String, Object?>{
            if (tool == 'record_refund')
              'origin_id': instRecords.first.recordId
            else
              'record_id': instRecords.first.recordId,
            if (tool == 'update_record') 'remark': '篡改分期',
            if (tool == 'record_refund') 'amount': '10.00',
          });
          expect(
            res['isError'],
            isTrue,
            reason: '$tool must reject installment',
          );
        }

        // 2. Savings plan check-in transfer record lock (update & delete blocked!)
        final savSvc = SavingsService(db);
        final planId = await savSvc.savePlan(
          commandId: 'seed-sav-plan',
          draft: SavingsPlanDraft(
            name: '旅行基金',
            planType: SavingsPlanType.free,
            startDateMs: DateTime(2026, 11, 1).millisecondsSinceEpoch,
            customPlanMoneyMinor: BigInt.from(100000),
            fromAssetId: cnyCardId,
            toAssetId: cnyWalletId,
            bookId: 1,
          ),
        );
        await savSvc.checkIn(
          commandId: 'seed-sav-checkin',
          planId: planId,
          amountMinor: BigInt.from(10000),
          recordDateMs: DateTime(2026, 11, 15).millisecondsSinceEpoch,
          fromAssetId: cnyCardId,
          toAssetId: cnyWalletId,
        );
        final savLink = await db.select(db.moneySavePlanRecords).getSingle();
        expect(
          (await callTool('update_record', <String, Object?>{
            'record_id': savLink.recordId,
            'remark': '篡改存钱打卡',
          }))['isError'],
          isTrue,
        );
        expect(
          (await callTool('delete_record', <String, Object?>{
            'record_id': savLink.recordId,
          }))['isError'],
          isTrue,
        );

        // 3. Fixed deposit transfer record lock (update & delete blocked!)
        final fdTargetId = await ledger.createAsset(
          commandId: 'seed-fd-target',
          name: '三年定存户',
          initial: Money.zero(),
        );
        final fdSvc = FixedDepositService(db);
        await fdSvc.createDeposit(
          commandId: 'seed-fd-1',
          draft: FixedDepositDraft(
            targetAssetId: fdTargetId,
            principal: Money.parse('500.00'),
            annualRate: DecimalValue.parse('2.5'),
            depositDate: DateTime(2026, 11, 1).millisecondsSinceEpoch,
            fromAssetId: cnyCardId,
            updateAssetBalance: true,
            bookId: 1,
          ),
        );
        final fdAsset = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(fdTargetId))).getSingle();
        final fdItem = decodeFixedDepositList(fdAsset.fixedDepositInfo!).single;
        expect(fdItem.transferRecordId, isNotNull);
        expect(
          (await callTool('update_record', <String, Object?>{
            'record_id': fdItem.transferRecordId,
            'remark': '篡改定存转账',
          }))['isError'],
          isTrue,
        );
        expect(
          (await callTool('delete_record', <String, Object?>{
            'record_id': fdItem.transferRecordId,
          }))['isError'],
          isTrue,
        );

        // 4. Debt principal record lock (update & delete blocked!)
        final debtService = DebtService(db);
        await debtService.createDebt(
          commandId: 'seed-debt-1',
          bookId: 1,
          subType: AssetType.debtBorrow,
          name: '张三',
          principal: Money.parse('300.00'),
          fundingAssetId: cnyWalletId,
          startDate: DateTime(2026, 11, 24, 10).millisecondsSinceEpoch,
        );
        final borrowRec = await (db.select(
          db.records,
        )..where((t) => t.type.equals(RecordType.borrowIn))).getSingle();
        expect(
          (await callTool('update_record', <String, Object?>{
            'record_id': borrowRec.recordId,
            'amount': '50.00',
          }))['isError'],
          isTrue,
        );
        expect(
          (await callTool('delete_record', <String, Object?>{
            'record_id': borrowRec.recordId,
          }))['isError'],
          isTrue,
        );

        // Verify credit_limit & uncredited installment liability in tallyisle://assets + foreign plan currency
        final usdPlanId = await savSvc.savePlan(
          commandId: 'seed-usd-sav',
          draft: SavingsPlanDraft(
            name: '美元定投计划',
            planType: SavingsPlanType.free,
            startDateMs: DateTime(2026, 11, 1).millisecondsSinceEpoch,
            customPlanMoneyMinor: BigInt.from(20000),
            fromAssetId: usdCardId,
            toAssetId: usdCashId,
            currency: 'USD',
            bookId: 1,
          ),
        );
        expect(usdPlanId, greaterThan(0));
        final plansPayload = _decodeToolPayload(
          await callTool('list_plans_and_notes', const <String, Object?>{}),
        );
        final savPlans = (plansPayload['savings_plans']! as List)
            .cast<Map<String, Object?>>();
        final usdPlanJson = savPlans.firstWhere((p) => p['name'] == '美元定投计划');
        expect(usdPlanJson['currency'], 'USD');

        final catPayload = _decodeToolPayload(
          await callTool('list_catalog', const <String, Object?>{}),
        );
        final creditJson = (catPayload['accounts']! as List)
            .cast<Map<String, Object?>>()
            .firstWhere((a) => a['id'] == creditId);
        expect(creditJson['credit_limit_decimal'], '50000.00');
      } finally {
        httpClient.close(force: true);
        await service?.dispose();
        await db.close();
      }
    },
  );

  test(
    'AppLock hard gate (cold start + session lock + background timeout race) rejects 100% of MCP requests with 423 Locked',
    () async {
      var nowMs = DateTime(2026, 11, 28, 12, 0, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final httpClient = HttpClient();

      // Configure AppLock with PIN 2468 and 30s background timeout BEFORE container starts (simulates cold start!).
      final setupLock = AppLockService(
        db,
        authenticator: UnsupportedBiometricAuthenticator(),
      );
      await setupLock.enableAppLock(
        commandId: 'setup-pin',
        pin: '2468',
        timeoutSeconds: 30,
      );

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWith((ref) async => db),
          biometricAuthenticatorProvider.overrideWithValue(
            UnsupportedBiometricAuthenticator(),
          ),
          appLockClockProvider.overrideWithValue(() => nowMs),
          appWidgetBridgeProvider.overrideWithValue(InMemoryAppWidgetBridge()),
        ],
      );

      McpServerService? service;
      try {
        // Resolve mcpServerServiceProvider BEFORE reading appLockSessionProvider!
        // This directly exercises the cold-start uninitialized session path!
        final widgetSvc = await container.read(
          widgetSnapshotServiceProvider.future,
        );
        service = McpServerService(
          db,
          bindPortOverride: 0,
          widgetSnapshotService: widgetSvc,
          isAppLocked: () async {
            final session = container.read(appLockSessionProvider);
            if (session.initializedColdStart) {
              return container
                  .read(appLockSessionProvider.notifier)
                  .evaluateEffectiveLocked();
            }
            final lockSvc = await container.read(appLockServiceProvider.future);
            final cfg = await lockSvc.getConfig();
            return cfg.isConfigured;
          },
        );
        await service.setEnabled(true, commandId: 'enable-locked-mcp');
        final token = (await service.getConfig()).authToken;
        final port = service.currentStatus.port;
        final mcpUri = Uri.parse('http://127.0.0.1:$port/mcp');
        final healthUri = Uri.parse('http://127.0.0.1:$port/health');

        // 1. Cold start (session NOT initialized yet): both /health and /mcp return 423 Locked!
        final coldHealth = await _sendHttp(
          client: httpClient,
          method: 'GET',
          uri: healthUri,
        );
        expect(coldHealth.statusCode, 423);
        expect(coldHealth.headers['connection'], 'close');
        expect(coldHealth.body.contains(appVersionName), isFalse);

        final coldMcp = await _sendHttp(
          client: httpClient,
          method: 'POST',
          uri: mcpUri,
          headers: <String, String>{
            'content-type': 'application/json',
            'authorization': 'Bearer $token',
          },
          bodyBytes: utf8.encode(
            '{"jsonrpc":"2.0","id":1,"method":"resources/read","params":{"uri":"tallyisle://overview"}}',
          ),
        );
        expect(coldMcp.statusCode, 423);
        expect(
          ((jsonDecode(coldMcp.body) as Map)['error']! as Map)['code'],
          JsonRpcErrorCode.appLocked,
        );

        // 2. Initialize session & unlock with PIN '2468' -> 200 OK
        final sessionSub = container.listen(
          appLockSessionProvider,
          (_, _) {},
          fireImmediately: true,
        );
        try {
          await container.read(appLockConfigProvider.future);
          final unlockRes = await container
              .read(appLockSessionProvider.notifier)
              .unlockWithPin('2468');
          expect(unlockRes.matched, isTrue);

          final unlockedHealth = await _sendHttp(
            client: httpClient,
            method: 'GET',
            uri: healthUri,
          );
          expect(unlockedHealth.statusCode, 200);

          final unlockedPing = await _sendHttp(
            client: httpClient,
            method: 'POST',
            uri: mcpUri,
            headers: <String, String>{
              'content-type': 'application/json',
              'authorization': 'Bearer $token',
            },
            bodyBytes: utf8.encode('{"jsonrpc":"2.0","id":2,"method":"ping"}'),
          );
          expect(unlockedPing.statusCode, 200);

          // 3. Background app and advance clock +31s WITHOUT calling onAppResumed() yet!
          // evaluateEffectiveLocked() must immediately lock and reject with 423!
          container.read(appLockSessionProvider.notifier).onAppBackgrounded();
          nowMs += 31 * 1000;
          final bgTimedOutReply = await _sendHttp(
            client: httpClient,
            method: 'POST',
            uri: mcpUri,
            headers: <String, String>{
              'content-type': 'application/json',
              'authorization': 'Bearer $token',
            },
            bodyBytes: utf8.encode('{"jsonrpc":"2.0","id":3,"method":"ping"}'),
          );
          expect(bgTimedOutReply.statusCode, 423);
          expect(container.read(appLockSessionProvider).isLocked, isTrue);
        } finally {
          sessionSub.close();
        }
      } finally {
        httpClient.close(force: true);
        await service?.dispose();
        container.dispose();
        await db.close();
      }
    },
  );

  test(
    'Hidden account (status=1) total isolation across all tiers + hideAssetMoney & showHomeAssetSummaryBanner privacy sync',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      final httpClient = HttpClient();
      McpServerService? service;

      try {
        final ledger = LedgerService(db);
        final catalog = CatalogService(db);
        final book2Id = await catalog.createBook(
          commandId: 'priv-book2',
          name: '私密副账本',
        );

        await ledger.createAsset(
          commandId: 'priv-vis-asset',
          name: '公开工资卡',
          initial: Money.parse('3000.00'),
        );
        final secretVaultId = await ledger.createAsset(
          commandId: 'priv-hid-asset',
          name: '私房钱金库',
          initial: Money.parse('88888.00'),
        );
        final book2OnlyId = await ledger.createAsset(
          commandId: 'priv-book2-asset',
          name: '副业专户',
          initial: Money.parse('5000.00'),
        );
        await db
            .into(db.assetBooks)
            .insert(
              AssetBooksCompanion.insert(assetId: book2OnlyId, bookId: book2Id),
            );
        expect(book2OnlyId, greaterThan(0));

        // Record 1 historical expense on 私房钱金库 BEFORE hiding it!
        final cats = await (db.select(
          db.recordCategories,
        )..where((t) => t.accountBookId.equals(1))).get();
        final foodCat = cats.firstWhere((c) => c.name == '餐饮');
        final histRecId = await ledger.saveRecord(
          commandId: 'priv-hist-rec',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('188.00'),
            recordTime: DateTime(2026, 11, 10, 12).millisecondsSinceEpoch,
            categoryId: foodCat.id,
            assetId: secretVaultId,
            remark: '历史礼品消费',
          ),
        );
        // Hide 私房钱金库 (status = 1 -> balance becomes 88700.00)
        await ledger.setAssetStatus(
          commandId: 'priv-hide-vault',
          assetId: secretVaultId,
          status: AssetStatus.hidden,
        );

        // Also create and hide a debt account
        final debtSvc = DebtService(db);
        final secretDebtId = await debtSvc.createDebt(
          commandId: 'priv-secret-debt',
          bookId: 1,
          subType: AssetType.debtLend,
          name: '秘密借出款',
          principal: Money.parse('6666.00'),
          startDate: DateTime(2026, 11, 1).millisecondsSinceEpoch,
        );
        await ledger.setAssetStatus(
          commandId: 'priv-hide-debt',
          assetId: secretDebtId,
          status: AssetStatus.hidden,
        );

        // Also hide one category to verify read_only blocks include_hidden: true
        final hiddenCatId = await catalog.createCategory(
          commandId: 'priv-hid-cat',
          accountBookId: 1,
          type: RecordType.expense,
          name: '归档旧分类',
        );
        await (db.update(db.recordCategories)
              ..where((t) => t.id.equals(hiddenCatId)))
            .write(const RecordCategoriesCompanion(isHide: Value(true)));

        service = McpServerService(db, bindPortOverride: 0);
        await service.saveConfig(
          (await service.getConfig()).copyWith(
            enabled: true,
            permissionTier: McpPermissionTier.readOnly,
          ),
        );
        final token = (await service.getConfig()).authToken;
        final mcpUri = Uri.parse(
          'http://127.0.0.1:${service.currentStatus.port}/mcp',
        );

        Future<Map<String, Object?>> postRpc(Map<String, Object?> body) async {
          final reply = await _sendHttp(
            client: httpClient,
            method: 'POST',
            uri: mcpUri,
            headers: <String, String>{
              'content-type': 'application/json',
              'authorization': 'Bearer $token',
            },
            bodyBytes: utf8.encode(jsonEncode(body)),
          );
          expect(reply.statusCode, 200);
          return jsonDecode(reply.body) as Map<String, Object?>;
        }

        // 1. In read_only, list_catalog(include_hidden: true) is rejected!
        final roHiddenCatAttempt = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 'ro-inc-hid',
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'list_catalog',
            'arguments': <String, Object?>{'include_hidden': true},
          },
        });
        expect((roHiddenCatAttempt['result']! as Map)['isError'], isTrue);

        // 2. Switch to full_access: even with include_hidden: true, hidden accounts & hidden debts NEVER appear!
        await service.setPermissionTier(McpPermissionTier.fullAccess);
        final faCatalog = _decodeToolPayload(
          (await postRpc(const <String, Object?>{
                'jsonrpc': '2.0',
                'id': 'fa-cat',
                'method': 'tools/call',
                'params': <String, Object?>{
                  'name': 'list_catalog',
                  'arguments': <String, Object?>{'include_hidden': true},
                },
              }))['result']!
              as Map<String, Object?>,
        );
        final catalogAssetsStr = jsonEncode(faCatalog['accounts']);
        expect(catalogAssetsStr.contains('公开工资卡'), isTrue);
        expect(catalogAssetsStr.contains('私房钱金库'), isFalse);
        expect(catalogAssetsStr.contains('88700'), isFalse);
        expect(catalogAssetsStr.contains('秘密借出款'), isFalse);
        expect(catalogAssetsStr.contains('副业专户'), isFalse); // scoped to Book 2!

        final assetsResourceRes = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 'res-assets',
          'method': 'resources/read',
          'params': <String, Object?>{'uri': 'tallyisle://assets'},
        });
        final assetsResText =
            (((assetsResourceRes['result']! as Map)['contents']! as List).single
                    as Map)['text']!
                as String;
        expect(assetsResText.contains('私房钱金库'), isFalse);
        expect(assetsResText.contains('88700'), isFalse);
        expect(assetsResText.contains('秘密借出款'), isFalse);

        final plansText = jsonEncode(
          _decodeToolPayload(
            (await postRpc(const <String, Object?>{
                  'jsonrpc': '2.0',
                  'id': 'fa-plans',
                  'method': 'tools/call',
                  'params': <String, Object?>{
                    'name': 'list_plans_and_notes',
                    'arguments': const <String, Object?>{},
                  },
                }))['result']!
                as Map<String, Object?>,
          ),
        );
        expect(plansText.contains('秘密借出款'), isFalse);
        expect(plansText.contains('私房钱金库'), isFalse);

        // 3. [P0-03]: Historical records touching hidden accounts (status == 1)
        // are completely excluded from `query_records` and `get_record_detail`!
        final qrHiddenPayload = _decodeToolPayload(
          (await postRpc(<String, Object?>{
                'jsonrpc': '2.0',
                'id': 'hist-qr',
                'method': 'tools/call',
                'params': <String, Object?>{
                  'name': 'query_records',
                  'arguments': const <String, Object?>{'limit': 100},
                },
              }))['result']!
              as Map<String, Object?>,
        );
        expect(jsonEncode(qrHiddenPayload).contains(histRecId), isFalse);
        expect(jsonEncode(qrHiddenPayload).contains('私房钱金库'), isFalse);

        final histDetailRes =
            (await postRpc(<String, Object?>{
                  'jsonrpc': '2.0',
                  'id': 'hist-det',
                  'method': 'tools/call',
                  'params': <String, Object?>{
                    'name': 'get_record_detail',
                    'arguments': <String, Object?>{'record_id': histRecId},
                  },
                }))['result']!
                as Map<String, Object?>;
        expect(histDetailRes['isError'], isTrue);
        expect(jsonEncode(histDetailRes).contains('私房钱金库'), isFalse);
        expect(jsonEncode(histDetailRes).contains('88700'), isFalse);

        // 4. Write/mutate/delete tools MUST block hidden accounts and cross-asset_book invisible accounts!
        for (final (label, toolName, args)
            in <(String, String, Map<String, Object?>)>[
              (
                'create on hidden',
                'create_record',
                <String, Object?>{
                  'amount': '10.00',
                  'category': '餐饮',
                  'asset': '私房钱金库',
                },
              ),
              (
                'draft on hidden',
                'create_record_draft',
                <String, Object?>{
                  'amount': '10.00',
                  'category': '餐饮',
                  'asset': '私房钱金库',
                },
              ),
              (
                'create on cross-book invisible',
                'create_record',
                <String, Object?>{
                  'book': '1',
                  'amount': '10.00',
                  'category': '餐饮',
                  'asset': '副业专户',
                },
              ),
              (
                'update historical bill on hidden account',
                'update_record',
                <String, Object?>{'record_id': histRecId, 'remark': '偷改隐藏账户流水'},
              ),
              (
                'refund historical bill on hidden account',
                'record_refund',
                <String, Object?>{'origin_id': histRecId, 'amount': '10.00'},
              ),
              (
                'delete historical bill on hidden account',
                'delete_record',
                <String, Object?>{'record_id': histRecId},
              ),
            ]) {
          final res =
              (await postRpc(<String, Object?>{
                    'jsonrpc': '2.0',
                    'id': 'blk-$label',
                    'method': 'tools/call',
                    'params': <String, Object?>{
                      'name': toolName,
                      'arguments': args,
                    },
                  }))['result']!
                  as Map<String, Object?>;
          expect(res['isError'], isTrue, reason: label);
        }
        // Hidden vault balance untouched!
        expect(
          (await (db.select(
                db.assets,
              )..where((t) => t.id.equals(secretVaultId))).getSingle())
              .balanceMinor,
          BigInt.from(8870000),
        );

        // 5. Privacy sync: hideAssetMoney=true & showHomeAssetSummaryBanner=false
        final settingsSvc = AppSettingsService(db);
        await settingsSvc.saveSettings(
          commandId: 'priv-settings-1',
          settings: AppSettings.defaults.copyWith(
            hideAssetMoney: true,
            showHomeAssetSummaryBanner: false,
          ),
        );

        final maskedOverview = _decodeToolPayload(
          (await postRpc(const <String, Object?>{
                'jsonrpc': '2.0',
                'id': 'ov-masked',
                'method': 'tools/call',
                'params': <String, Object?>{
                  'name': 'get_overview',
                  'arguments': const <String, Object?>{},
                },
              }))['result']!
              as Map<String, Object?>,
        );
        expect(maskedOverview['money_hidden'], isTrue);
        expect(maskedOverview['asset_overview'], isNull); // banner disabled!

        final maskedAssetsRes = await postRpc(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 'res-assets-masked',
          'method': 'resources/read',
          'params': <String, Object?>{'uri': 'tallyisle://assets'},
        });
        final maskedAssetsJson =
            jsonDecode(
                  (((maskedAssetsRes['result']! as Map)['contents']! as List)
                              .single
                          as Map)['text']!
                      as String,
                )
                as Map<String, Object?>;
        final visAssetInRes =
            (maskedAssetsJson['accounts']! as List).single
                as Map<String, Object?>;
        expect(visAssetInRes['balance_decimal'], '***');
        expect(visAssetInRes['balance_minor'], isNull);

        // Enable banner while keeping hideAssetMoney: true -> asset_overview present with '***'
        await settingsSvc.saveSettings(
          commandId: 'priv-settings-2',
          settings: AppSettings.defaults.copyWith(
            hideAssetMoney: true,
            showHomeAssetSummaryBanner: true,
          ),
        );
        final maskedOvWithBanner = _decodeToolPayload(
          (await postRpc(const <String, Object?>{
                'jsonrpc': '2.0',
                'id': 'ov-masked-2',
                'method': 'tools/call',
                'params': <String, Object?>{
                  'name': 'get_overview',
                  'arguments': const <String, Object?>{},
                },
              }))['result']!
              as Map<String, Object?>,
        );
        final ao =
            maskedOvWithBanner['asset_overview']! as Map<String, Object?>;
        expect(ao['net_worth_decimal'], '***');
        expect(ao['net_worth_minor'], isNull);
      } finally {
        httpClient.close(force: true);
        await service?.dispose();
        await db.close();
      }
    },
  );

  test(
    'Network security: Host DNS-Rebinding 403, Origin/Sec-Fetch-Site CSRF 403, Content-Type 415, LAN /health 401 zero-fingerprint, and slow-loris 408 timeout',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      final httpClient = HttpClient();
      McpServerService? service;

      try {
        service = McpServerService(
          db,
          bindPortOverride: 0,
          httpBinding: createMcpHttpBinding(
            readBodyTimeout: const Duration(milliseconds: 120),
          ),
        );
        await service.setEnabled(true, commandId: 'net-enable');
        final token = (await service.getConfig()).authToken;
        var port = service.currentStatus.port;
        var mcpUri = Uri.parse('http://127.0.0.1:$port/mcp');

        // 1. DNS Rebinding Host header -> 403 Forbidden + Connection: close
        final rebindSocket = await Socket.connect('127.0.0.1', port);
        rebindSocket.write(
          'POST /mcp HTTP/1.1\r\n'
          'Host: attacker.rebind.evil:$port\r\n'
          'Content-Type: application/json\r\n'
          'Content-Length: 39\r\n\r\n'
          '{"jsonrpc":"2.0","id":1,"method":"ping"}',
        );
        await rebindSocket.flush();
        final rebindRaw = await utf8.decoder.bind(rebindSocket).join();
        await rebindSocket.close();
        expect(rebindRaw, startsWith('HTTP/1.1 403'));
        expect(rebindRaw.toLowerCase(), contains('connection: close'));

        // 2. Browser CSRF Origin & Sec-Fetch-Site -> 403 Forbidden
        final evilOriginReply = await _sendHttp(
          client: httpClient,
          method: 'POST',
          uri: mcpUri,
          headers: <String, String>{
            'content-type': 'application/json',
            'authorization': 'Bearer $token',
            'origin': 'https://evil.attacker.example',
          },
          bodyBytes: utf8.encode('{"jsonrpc":"2.0","id":1,"method":"ping"}'),
        );
        expect(evilOriginReply.statusCode, 403);

        final crossSiteReply = await _sendHttp(
          client: httpClient,
          method: 'POST',
          uri: mcpUri,
          headers: <String, String>{
            'content-type': 'application/json',
            'authorization': 'Bearer $token',
            'sec-fetch-site': 'cross-site',
          },
          bodyBytes: utf8.encode('{"jsonrpc":"2.0","id":1,"method":"ping"}'),
        );
        expect(crossSiteReply.statusCode, 403);

        // 3. CORS-safelisted text/plain blind-write CSRF -> 415 Unsupported Media Type
        final textPlainReply = await _sendHttp(
          client: httpClient,
          method: 'POST',
          uri: mcpUri,
          headers: <String, String>{
            'content-type': 'text/plain',
            'authorization': 'Bearer $token',
          },
          bodyBytes: utf8.encode('{"jsonrpc":"2.0","id":1,"method":"ping"}'),
        );
        expect(textPlainReply.statusCode, 415);

        // 4. Invalid MCP-Protocol-Version header -> 400 Bad Request
        final badProtoVerReply = await _sendHttp(
          client: httpClient,
          method: 'POST',
          uri: mcpUri,
          headers: <String, String>{
            'content-type': 'application/json',
            'authorization': 'Bearer $token',
            'mcp-protocol-version': '1999-01-01',
          },
          bodyBytes: utf8.encode('{"jsonrpc":"2.0","id":1,"method":"ping"}'),
        );
        expect(badProtoVerReply.statusCode, 400);

        // 5. Slow-loris stalled body read -> 408 Request Timeout + Connection: close
        final slowSocket = await Socket.connect('127.0.0.1', port);
        slowSocket.write(
          'POST /mcp HTTP/1.1\r\n'
          'Host: 127.0.0.1:$port\r\n'
          'Authorization: Bearer $token\r\n'
          'Content-Type: application/json\r\n'
          'Content-Length: 100\r\n\r\n'
          '{"jsonrpc":', // Only 11 of 100 promised bytes sent, then stall!
        );
        await slowSocket.flush();
        final slowRaw = await utf8.decoder
            .bind(slowSocket)
            .join()
            .timeout(const Duration(seconds: 2));
        await slowSocket.close();
        expect(slowRaw, startsWith('HTTP/1.1 408'));
        expect(slowRaw.toLowerCase(), contains('connection: close'));

        // 6. LAN mode (0.0.0.0): unauthenticated /health returns 401 with zero fingerprint!
        await service.setBindLan(true, commandId: 'net-lan-on');
        port = service.currentStatus.port;
        final lanHealthUri = Uri.parse('http://127.0.0.1:$port/health');
        final unauthLanHealth = await _sendHttp(
          client: httpClient,
          method: 'GET',
          uri: lanHealthUri,
        );
        expect(unauthLanHealth.statusCode, 401);
        expect(unauthLanHealth.body.contains('tallyisle'), isFalse);
        expect(unauthLanHealth.body.contains(appVersionName), isFalse);
        expect(
          (unauthLanHealth.headers['www-authenticate'] ?? '')
              .toLowerCase()
              .contains('tallyisle'),
          isFalse,
        );

        final authedLanHealth = await _sendHttp(
          client: httpClient,
          method: 'GET',
          uri: lanHealthUri,
          headers: <String, String>{'authorization': 'Bearer $token'},
        );
        expect(authedLanHealth.statusCode, 200);
        expect(jsonDecode(authedLanHealth.body), <String, Object?>{
          'status': 'ok',
        });
      } finally {
        httpClient.close(force: true);
        await service?.dispose();
        await db.close();
      }
    },
  );

  test(
    'Concurrency mutex with TallyBackupService, single-tx concurrent updates, command_id retry without record_time, 3s dedup, refund cap & draft discount parity',
    () async {
      var nowMs = DateTime(2026, 11, 25, 14, 0, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final supportDir = await Directory.systemTemp.createTemp(
        'mcp_mutex_test_',
      );

      try {
        final ledger = LedgerService(db);
        final cardId = await ledger.createAsset(
          commandId: 'conc-card',
          name: '并发测试卡',
          initial: Money.parse('2000.00'),
        );

        final dispatcher = McpToolDispatcher(db);

        Future<Map<String, Object?>> call(
          String name,
          Map<String, Object?> args,
        ) async {
          final rpc = await dispatcher.dispatchDecoded(<String, Object?>{
            'jsonrpc': '2.0',
            'id': 'c-$name-${nowMs}',
            'method': 'tools/call',
            'params': <String, Object?>{'name': name, 'arguments': args},
          }, permissionTier: McpPermissionTier.fullAccess);
          return rpc!['result']! as Map<String, Object?>;
        }

        // 1. Exclusive mutex serialization with TallyBackupService / db.runBackupOrExternalWriteExclusive
        final events = <String>[];
        final releaseBackupGate = Completer<void>();
        final backupFuture = db.runBackupOrExternalWriteExclusive(() async {
          events.add('backup-start');
          await releaseBackupGate.future;
          events.add('backup-end');
        });
        await Future<void>.delayed(const Duration(milliseconds: 10));
        final mcpWriteFuture =
            call('create_note', <String, Object?>{
              'title': '备份后写入',
              'content': '初始内容',
              'command_id': 'conc-note-create',
            }).then((res) {
              events.add('mcp-write-done');
              return res;
            });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        // MCP write MUST still be waiting behind backup mutex!
        expect(events, <String>['backup-start']);
        releaseBackupGate.complete();
        await backupFuture;
        final noteCreateRes = await mcpWriteFuture;
        expect(events, <String>[
          'backup-start',
          'backup-end',
          'mcp-write-done',
        ]);
        final noteId = _decodeToolPayload(noteCreateRes)['id']! as int;

        // Also verify TallyBackupService export + restore clears stale budget_mode_% while preserving MCP write ordering
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: 'budget_mode_999',
                value: 'annual',
              ),
            );
        final reminderScheduler = InMemoryReminderScheduler();
        final backupSvc = TallyBackupService(
          db,
          reminderService: ReminderService(db, scheduler: reminderScheduler),
          fileAccess: const FileAccess(),
          localBackupsDirectoryProvider: () async => supportDir,
          attachmentsDirectoryProvider: () async => supportDir,
        );
        final packedBackup = await backupSvc.createBackupBytes(
          includeAttachments: false,
        );
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: 'budget_mode_888',
                value: 'monthly',
              ),
            );
        await backupSvc.restoreFromBytes(
          packedBackup.bytes,
          protectUnbackedUpLocalDelta: false,
        );
        await reminderScheduler.dispose();
        final stalePref = await (db.select(
          db.preferences,
        )..where((t) => t.key.equals('budget_mode_888'))).getSingleOrNull();
        expect(stalePref, isNull);

        // 2. Concurrent update_note (one updates title, one updates content) -> zero Lost Update!
        final concurrentNotes = await Future.wait(
          <Future<Map<String, Object?>>>[
            call('update_note', <String, Object?>{
              'id': noteId,
              'title': '并发新标题',
              'command_id': 'conc-note-title',
            }),
            call('update_note', <String, Object?>{
              'id': noteId,
              'content': '并发新正文',
              'command_id': 'conc-note-content',
            }),
          ],
        );
        expect(concurrentNotes.every((r) => r['isError'] == false), isTrue);
        final finalNote = await (db.select(
          db.notes,
        )..where((t) => t.id.equals(noteId))).getSingle();
        expect(finalNote.title, '并发新标题');
        expect(finalNote.content, '并发新正文');

        // 3. Explicit command_id retry when record_time is OMITTED and clock advances +5000ms!
        final firstCmdCall = await call('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '100.00',
          'category': '餐饮',
          'asset': '并发测试卡',
          'remark': '无时间戳重试测试',
          'command_id': 'retry-no-time-1',
        });
        expect(firstCmdCall['isError'], isFalse);
        final firstRecId = _decodeToolPayload(firstCmdCall)['record_id']!;
        nowMs += 5000; // Advance clock!
        final secondCmdCall = await call('create_record', <String, Object?>{
          'amount': '100.00',
          'type': 'expense',
          'asset': '并发测试卡',
          'category': '餐饮',
          'remark': '无时间戳重试测试',
          'command_id': 'retry-no-time-1',
        });
        expect(secondCmdCall['isError'], isFalse);
        expect(_decodeToolPayload(secondCmdCall)['record_id'], firstRecId);
        // Changing payload under same command_id MUST fail with conflict!
        final conflictCmdCall = await call('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '120.00',
          'category': '餐饮',
          'asset': '并发测试卡',
          'remark': '无时间戳重试测试',
          'command_id': 'retry-no-time-1',
        });
        expect(conflictCmdCall['isError'], isTrue);

        // 4. Short-window (3000ms) anonymous deduplication when command_id is omitted
        final anon1 = await call('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '25.00',
          'category': '餐饮',
          'asset': '并发测试卡',
          'remark': '连点防重',
        });
        final anonId1 = _decodeToolPayload(anon1)['record_id']! as String;
        nowMs += 800; // Within 3000ms window -> deduplicated!
        final anon2 = await call('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '25.00',
          'category': '餐饮',
          'asset': '并发测试卡',
          'remark': '连点防重',
        });
        expect(_decodeToolPayload(anon2)['record_id'], anonId1);

        nowMs += 4000; // Past 3000ms window -> creates a legitimate new record!
        final anon3 = await call('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '25.00',
          'category': '餐饮',
          'asset': '并发测试卡',
          'remark': '连点防重',
        });
        expect(_decodeToolPayload(anon3)['record_id'], isNot(equals(anonId1)));

        // 5. Same-name category/tag idempotency
        final cat1 = _decodeToolPayload(
          await call('create_category_or_tag', <String, Object?>{
            'kind': 'category',
            'name': '云服务订阅',
          }),
        );
        final cat2 = _decodeToolPayload(
          await call('create_category_or_tag', <String, Object?>{
            'kind': 'category',
            'name': '云服务订阅',
          }),
        );
        expect(cat2['id'], cat1['id']);

        // 6. Cumulative refund cap (`alreadyRefunded + amount <= originNetMinor`)
        expect(
          (await call('record_refund', <String, Object?>{
            'origin_id': firstRecId,
            'amount': '60.00',
          }))['isError'],
          isFalse,
        );
        // 60 + 50 = 110 > 100 -> rejected!
        expect(
          (await call('record_refund', <String, Object?>{
            'origin_id': firstRecId,
            'amount': '50.00',
          }))['isError'],
          isTrue,
        );
        // 60 + 40 = 100 == 100 -> allowed!
        expect(
          (await call('record_refund', <String, Object?>{
            'origin_id': firstRecId,
            'amount': '40.00',
          }))['isError'],
          isFalse,
        );
        // 100 + 0.01 > 100 -> rejected!
        expect(
          (await call('record_refund', <String, Object?>{
            'origin_id': firstRecId,
            'amount': '0.01',
          }))['isError'],
          isTrue,
        );

        // 7. create_record vs create_record_draft net/gross discount parity (`amount: '50.00', discount: '5.00'`)
        final balBeforeParity = (await (db.select(
          db.assets,
        )..where((t) => t.id.equals(cardId))).getSingle()).balanceMinor;

        final directDisc = await call('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '50.00',
          'discount': '5.00',
          'category': '餐饮',
          'asset': '并发测试卡',
          'remark': '直记实付50优惠5',
        });
        expect(directDisc['isError'], isFalse);
        final balAfterDirect = (await (db.select(
          db.assets,
        )..where((t) => t.id.equals(cardId))).getSingle()).balanceMinor;
        expect(balBeforeParity - balAfterDirect, BigInt.from(5000));

        final draftDisc = await call('create_record_draft', <String, Object?>{
          'type': 'expense',
          'amount': '50.00',
          'discount': '5.00',
          'category': '餐饮',
          'asset': '并发测试卡',
          'remark': '草稿实付50优惠5',
        });
        expect(draftDisc['isError'], isFalse);
        final draftId = _decodeToolPayload(draftDisc)['draft_id']! as int;
        final autoBillSvc = AutoBillService(
          db,
          ledgerService: ledger,
          bridge: InMemoryAutoBillBridge(),
        );
        await autoBillSvc.confirmDraft(
          commandId: 'confirm-parity-draft',
          draftId: draftId,
        );
        final balAfterDraftConfirm = (await (db.select(
          db.assets,
        )..where((t) => t.id.equals(cardId))).getSingle()).balanceMinor;
        expect(balAfterDirect - balAfterDraftConfirm, BigInt.from(5000));
      } finally {
        await db.close();
        try {
          await supportDir.delete(recursive: true);
        } catch (_) {}
      }
    },
  );

  test(
    'Poison-pill inputs, SQL pagination, batch & response caps, budget preservation/delete/wildcard fixes & uncategorized income stats',
    () async {
      final db = AppDatabase(NativeDatabase.memory());

      try {
        final ledger = LedgerService(db);
        await ledger.createAsset(
          commandId: 'pp-card',
          name: '主卡',
          initial: Money.parse('5000.00'),
        );
        final dispatcher = McpToolDispatcher(db);

        Future<Map<String, Object?>> call(
          String name,
          Map<String, Object?> args,
        ) async {
          final rpc = await dispatcher.dispatchDecoded(<String, Object?>{
            'jsonrpc': '2.0',
            'id': 'pp-$name',
            'method': 'tools/call',
            'params': <String, Object?>{'name': name, 'arguments': args},
          }, permissionTier: McpPermissionTier.fullAccess);
          return rpc!['result']! as Map<String, Object?>;
        }

        // 1. Poison-pill inputs all rejected cleanly without throwing unhandled exceptions!
        for (final (label, toolName, badArgs)
            in <(String, String, Map<String, Object?>)>[
              (
                'overflow int record_time (DateTime RangeError bomb)',
                'create_record',
                <String, Object?>{
                  'amount': '10.00',
                  'category': '餐饮',
                  'record_time': 9000000000000000,
                },
              ),
              (
                'non-existent calendar date 2026-02-30',
                'create_record',
                <String, Object?>{
                  'amount': '10.00',
                  'category': '餐饮',
                  'record_time': '2026-02-30',
                },
              ),
              (
                'amount > 88888888888.00',
                'create_record',
                <String, Object?>{'amount': '88888888889.00', 'category': '餐饮'},
              ),
              (
                'gross = amount + discount > 88888888888.00',
                'create_record',
                <String, Object?>{
                  'amount': '88888888880.00',
                  'discount': '10.00',
                  'category': '餐饮',
                },
              ),
              (
                'float note id truncation',
                'trash_note',
                <String, Object?>{'id': 1.9},
              ),
              (
                'non-string remark coercion',
                'create_record',
                <String, Object?>{
                  'amount': '10.00',
                  'category': '餐饮',
                  'remark': 12345,
                },
              ),
              (
                'Unicode Bidi spoofing in remark',
                'create_record',
                <String, Object?>{
                  'amount': '10.00',
                  'category': '餐饮',
                  'remark': '正常\u202E伪装',
                },
              ),
              (
                'category path delimiter',
                'create_category_or_tag',
                <String, Object?>{'kind': 'category', 'name': '餐饮/外卖'},
              ),
              (
                'tag comma delimiter',
                'create_category_or_tag',
                <String, Object?>{'kind': 'tag', 'name': '工作,报销'},
              ),
              (
                'query_records unknown type',
                'query_records',
                <String, Object?>{'type': 'unknown_magic_type'},
              ),
              (
                'query_records invalid date',
                'query_records',
                <String, Object?>{'start_date': '2026-02-29'},
              ),
            ]) {
          final res = await call(toolName, badArgs);
          expect(res['isError'], isTrue, reason: label);
        }

        // Also verify LedgerService directly rejects DateTime RangeError epoch ms!
        await expectLater(
          () => ledger.saveRecord(
            commandId: 'direct-range-bomb',
            draft: RecordDraft(
              bookId: 1,
              type: RecordType.expense,
              money: Money.parse('10.00'),
              recordTime: 9000000000000000,
            ),
          ),
          throwsA(isA<Failure>()),
        );

        // 2. SQL pagination & internal type=15 exclusion in query_records + uncategorized income in get_statistics
        for (var i = 1; i <= 5; i++) {
          await call('create_record', <String, Object?>{
            'type': 'expense',
            'amount': '$i.00',
            'category': '餐饮',
            'asset': '主卡',
            'record_time': '2026-11-1$i 10:00:00',
            'command_id': 'page-exp-$i',
          });
        }
        // Uncategorized income (`recordCatId == noRef`, e.g. imported/migrated row) + reimbursable + reimbursement (`type=15`)
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: 'uncat-inc-1',
                accountBookId: 1,
                type: RecordType.income,
                moneyMinor: BigInt.from(30000),
                recordCatId: const Value(noRef),
                recordTime: DateTime(2026, 11, 18, 9).millisecondsSinceEpoch,
                createDate: Value(
                  DateTime(2026, 11, 18, 9).millisecondsSinceEpoch,
                ),
                remark: const Value('未分类红包收入'),
              ),
            );
        final reimbRes = await call('create_record', <String, Object?>{
          'type': 'reimbursable',
          'amount': '80.00',
          'category': '交通',
          'from_asset': '主卡',
          'record_time': '2026-11-19 10:00:00',
        });
        final reimbId = _decodeToolPayload(reimbRes)['record_id']! as String;
        await call('record_reimbursement', <String, Object?>{
          'origin_id': reimbId,
          'amount': '80.00',
          'asset': '主卡',
          'record_time': '2026-11-20 10:00:00',
        });

        // Default query_records excludes internal type=15 (`reimburseReceipt`), so total = 5 + 1 + 1 = 7!
        final page1 = _decodeToolPayload(
          await call('query_records', <String, Object?>{
            'start_date': '2026-11-01',
            'end_date': '2026-11-30',
            'limit': 3,
            'offset': 0,
          }),
        );
        expect(page1['total_count'], 7);
        expect((page1['records']! as List), hasLength(3));
        expect(page1['has_more'], isTrue);
        expect(page1['offset'], 0);

        // Explicit type='reimburse_receipt' CAN query type=15!
        final explicitType15 = _decodeToolPayload(
          await call('query_records', <String, Object?>{
            'type': 'reimburse_receipt',
          }),
        );
        expect(explicitType15['total_count'], 1);

        // get_statistics includes uncategorized income (`category_id == -1`) in category_stats!
        final stats = _decodeToolPayload(
          await call('get_statistics', <String, Object?>{
            'start_date': '2026-11-01',
            'end_date': '2026-11-30',
          }),
        );
        final catStats = stats['category_stats']! as Map<String, Object?>;
        expect(catStats['uncategorized_income_decimal'], '300.00');
        expect(catStats['uncategorized_income_minor'], '30000');

        // 3. Budget fixes: preserve auto_copy/forward on amount update, block income cat, 404 delete_budget, and special record_cat_id == -1 row
        final bCreate = _decodeToolPayload(
          await call('upsert_budget', <String, Object?>{
            'section': '2026-11',
            'category': '餐饮',
            'amount': '1000.00',
            'auto_copy': true,
            'forward': true,
          }),
        );
        final bId = bCreate['budget_id']! as int;

        // Update amount ONLY (omitting auto_copy & forward) -> both flags MUST stay true!
        await call('upsert_budget', <String, Object?>{
          'section': '2026-11',
          'category': '餐饮',
          'amount': '1200.00',
        });
        final bRow = await (db.select(
          db.budgets,
        )..where((t) => t.id.equals(bId))).getSingle();
        final bExtra = BudgetExtra.fromJson(
          bRow.extraInfo,
          fallbackAmountMinor: bRow.amountMinor,
        );
        expect(bExtra.autoCopy, isTrue);
        expect(bExtra.forward, isTrue);
        expect(bRow.amountMinor, BigInt.from(120000));

        // Income category rejected when budget_type is expense (and vice versa)
        final incBudget = await call('upsert_budget', <String, Object?>{
          'section': '2026-11',
          'budget_type': 'expense',
          'category': '工资',
          'amount': '5000.00',
        });
        expect(incBudget['isError'], isTrue);

        // Non-existent budget_id rejected in delete_budget
        final missingDel = await call('delete_budget', <String, Object?>{
          'budget_id': 999999,
        });
        expect(missingDel['isError'], isTrue);

        // Insert an unlinked category row (`budgetType: savingCategory, recordCatId: -1`) and a legacy special row (`budgetType: special, recordCatId: -1`):
        // - unlinked category row stays in `category_budgets` with `category_id: null, used_minor: '0'` (never wildcard-matching top-level categories)
        // - special budget row is isolated into `special_budgets` (never leaking into `category_budgets`)
        await db
            .into(db.budgets)
            .insert(
              BudgetsCompanion.insert(
                id: const Value(999000),
                bookId: 1,
                budgetType: BudgetTypeCode.savingCategory,
                recordCatId: noRef,
                amountMinor: BigInt.from(30000),
                section: '2026-11',
                createDate: 1,
              ),
            );
        await db
            .into(db.budgets)
            .insert(
              BudgetsCompanion.insert(
                id: const Value(999001),
                bookId: 1,
                budgetType: BudgetTypeCode.special,
                recordCatId: noRef,
                amountMinor: BigInt.from(50000),
                section: '2026-11',
                createDate: 1,
                remark: const Value('专项储蓄预算'),
              ),
            );
        final budgetsView = _decodeToolPayload(
          await call('get_budgets', const <String, Object?>{
            'section': '2026-11',
          }),
        );
        final catBudgets = (budgetsView['category_budgets']! as List)
            .cast<Map<String, Object?>>();
        final unlinkedCatRow = catBudgets.firstWhere(
          (b) => b['budget_id'] == 999000,
        );
        expect(unlinkedCatRow['category_id'], isNull);
        expect(unlinkedCatRow['used_minor'], '0');
        expect(catBudgets.any((b) => b['budget_id'] == 999001), isFalse);

        final specialBudgets = (budgetsView['special_budgets']! as List)
            .cast<Map<String, Object?>>();
        final specialRow = specialBudgets.firstWhere(
          (b) => b['budget_id'] == 999001,
        );
        expect(specialRow['name'], '专项储蓄预算');
        expect(specialRow['start_date'], '2026-11-01');
        expect(specialRow['end_date'], '2026-11-30');

        // 4. JSON-RPC Batch > 20 cap & maxResponseBodyBytes cap
        final hugeBatch = List<Map<String, Object?>>.generate(
          21,
          (i) => <String, Object?>{'jsonrpc': '2.0', 'id': i, 'method': 'ping'},
        );
        final batchErr =
            await dispatcher.dispatchRawJson(
                  jsonEncode(hugeBatch),
                  permissionTier: McpPermissionTier.readOnly,
                )
                as Map<String, Object?>;
        expect(
          (batchErr['error']! as Map)['code'],
          JsonRpcErrorCode.invalidRequest,
        );

        // Tiny 256-byte maxResponseBodyBytes cap over real HTTP returns 200 with JsonRpcErrorCode.responseTooLarge
        final tinyCapSvc = McpServerService(
          db,
          bindPortOverride: 0,
          maxResponseBodyBytes: 256,
        );
        final httpClient = HttpClient();
        try {
          await tinyCapSvc.setEnabled(true, commandId: 'tiny-cap-on');
          final tok = (await tinyCapSvc.getConfig()).authToken;
          final reply = await _sendHttp(
            client: httpClient,
            method: 'POST',
            uri: Uri.parse(
              'http://127.0.0.1:${tinyCapSvc.currentStatus.port}/mcp',
            ),
            headers: <String, String>{
              'content-type': 'application/json',
              'authorization': 'Bearer $tok',
            },
            bodyBytes: utf8.encode(
              '{"jsonrpc":"2.0","id":77,"method":"tools/list"}',
            ),
          );
          expect(reply.statusCode, 200);
          final errJson = jsonDecode(reply.body) as Map<String, Object?>;
          expect(errJson['id'], 77);
          expect(
            (errJson['error']! as Map)['code'],
            JsonRpcErrorCode.responseTooLarge,
          );
        } finally {
          httpClient.close(force: true);
          await tinyCapSvc.dispose();
        }
      } finally {
        await db.close();
      }
    },
  );

  test(
    'Lifecycle resilience: port conflict no-split-brain, running port-change rollback, [::1] dual-stack conflict, and background disconnect self-healing',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      final httpClient = HttpClient();
      HttpServer? blockerV4;
      HttpServer? blockerV6;
      McpServerService? realService;
      McpServerService? controllableService;

      try {
        // 1. Occupy an IPv4 loopback port -> setEnabled(true) fails AND config.enabled stays FALSE!
        blockerV4 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final occupiedPort = blockerV4.port;

        realService = McpServerService(db);
        await realService.setPort(occupiedPort, commandId: 'set-occ-port');
        await expectLater(
          () => realService!.setEnabled(true, commandId: 'try-enable-occ'),
          throwsA(isA<Failure>()),
        );
        expect((await realService.getConfig()).enabled, isFalse);
        expect(realService.currentStatus.isRunning, isFalse);
        expect(realService.currentStatus.lastError, isNotNull);

        // 2. Bind on a free OS port, then attempt setPort(occupiedPort) while running ->
        //    setPort throws Failure AND rolls back cleanly to original running port!
        final freeProbe = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        final freePort = freeProbe.port;
        await freeProbe.close(force: true);

        await realService.setPort(freePort, commandId: 'set-free-port');
        await realService.setEnabled(true, commandId: 'enable-free-port');
        expect(realService.currentStatus.isRunning, isTrue);
        expect(realService.currentStatus.port, freePort);

        await expectLater(
          () => realService!.setPort(occupiedPort, commandId: 'change-to-occ'),
          throwsA(isA<Failure>()),
        );
        // Must still be running on freePort and persisted port must still be freePort!
        expect((await realService.getConfig()).port, freePort);
        expect(realService.currentStatus.isRunning, isTrue);
        expect(realService.currentStatus.port, freePort);

        final tok = (await realService.getConfig()).authToken;
        final pingAfterRollback = await _sendHttp(
          client: httpClient,
          method: 'POST',
          uri: Uri.parse('http://127.0.0.1:$freePort/mcp'),
          headers: <String, String>{
            'content-type': 'application/json',
            'authorization': 'Bearer $tok',
          },
          bodyBytes: utf8.encode('{"jsonrpc":"2.0","id":1,"method":"ping"}'),
        );
        expect(pingAfterRollback.statusCode, 200);

        await realService.setEnabled(false, commandId: 'stop-real-svc');

        // 3. Dual-stack [::1] conflict detection when IPv6 loopback is available
        var ipv6Available = false;
        try {
          blockerV6 = await HttpServer.bind(
            InternetAddress.loopbackIPv6,
            0,
            v6Only: true,
          );
          ipv6Available = true;
        } catch (_) {
          ipv6Available = false;
        }
        if (ipv6Available && blockerV6 != null) {
          await realService.setPort(
            blockerV6.port,
            commandId: 'set-v6-occ-port',
          );
          await expectLater(
            () => realService!.setEnabled(true, commandId: 'enable-v6-occ'),
            throwsA(isA<Failure>()),
          );
          expect((await realService.getConfig()).enabled, isFalse);
          expect(realService.currentStatus.isRunning, isFalse);
        }

        // 4. Unexpected socket drop (`onDisconnected`) flips status to stopped, and
        //    `ensureAliveAndRefreshNetwork()` self-heals listener + refreshes LAN IPs!
        final db2 = AppDatabase(NativeDatabase.memory());
        try {
          final fakeBinding = _ControllableHttpBinding();
          controllableService = McpServerService(db2, httpBinding: fakeBinding);
          await controllableService.saveConfig(
            (await controllableService.getConfig()).copyWith(
              enabled: true,
              bindLan: true,
            ),
            commandId: 'ctrl-enable',
          );
          expect(controllableService.currentStatus.isRunning, isTrue);
          expect(controllableService.currentStatus.lanIps, <String>[
            '192.168.1.88',
          ]);

          // Simulate OS killing the background socket
          fakeBinding.servers.last.simulateOsSocketDrop();
          expect(controllableService.currentStatus.isRunning, isFalse);
          expect(controllableService.currentStatus.lastError, isNotNull);

          // Simulate Wi-Fi IP change + foreground resume self-healing
          fakeBinding.lanIps = <String>['192.168.50.12'];
          await controllableService.ensureAliveAndRefreshNetwork();
          expect(controllableService.currentStatus.isRunning, isTrue);
          expect(controllableService.currentStatus.lastError, isNull);
          expect(controllableService.currentStatus.lanIps, <String>[
            '192.168.50.12',
          ]);
        } finally {
          await controllableService?.dispose();
          await db2.close();
        }
      } finally {
        httpClient.close(force: true);
        await blockerV4?.close(force: true);
        await blockerV6?.close(force: true);
        await realService?.dispose();
        await db.close();
      }
    },
  );

  test(
    'Adversarial round-2 regressions: sc!=ac discount FX conversion, update_record caps, cross-currency refund mismatch, zero-round draft, savings privacy mask, corrupt AppLock fail-closed, Keep-Alive reuse, rollback double-failure & DataHealth 0 anomalies',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      final httpClient = HttpClient();
      McpServerService? service;

      try {
        // Seed USD (1 USD = 8 CNY -> 0.125), EUR (1 EUR = 10 CNY -> 0.1), JPY (1 CNY = 100 JPY -> 100)
        for (final (code, name, sym, rate)
            in const <(String, String, String, String)>[
              ('USD', '美元', r'$', '0.125'),
              ('EUR', '欧元', '€', '0.1'),
              ('JPY', '日元', '¥', '100'),
            ]) {
          await db
              .into(db.currencies)
              .insertOnConflictUpdate(
                CurrenciesCompanion.insert(
                  code: code,
                  name: name,
                  symbol: sym,
                  rateToAnchor: rate,
                  anchorCode: 'CNY',
                ),
              );
        }

        final ledger = LedgerService(db);
        final catalog = CatalogService(db);
        final cnyCardId = await ledger.createAsset(
          commandId: 'adv-cny-card',
          name: '招行人民币卡',
          initial: Money.parse('5000.00'),
        );
        final cnyWalletId = await ledger.createAsset(
          commandId: 'adv-cny-wallet',
          name: '日常钱包',
          initial: Money.parse('1000.00'),
        );
        final usdCardId = await ledger.createAsset(
          commandId: 'adv-usd-card',
          name: '美金卡',
          initial: Money.parse('500.00', currency: 'USD'),
          currency: 'USD',
        );
        final eurCardId = await ledger.createAsset(
          commandId: 'adv-eur-card',
          name: '欧元卡',
          initial: Money.parse('500.00', currency: 'EUR'),
          currency: 'EUR',
        );
        await ledger.createAsset(
          commandId: 'adv-jpy-card',
          name: '日元卡',
          initial: Money.parse('5000.00', currency: 'JPY'),
          currency: 'JPY',
        );
        final book2Id = await catalog.createBook(
          commandId: 'adv-book2',
          name: '差旅副账本',
        );

        final foodCat =
            await (db.select(db.recordCategories)..where(
                  (c) =>
                      c.accountBookId.equals(1) &
                      c.name.equals('餐饮') &
                      c.type.equals(RecordType.expense),
                ))
                .getSingle();

        final dispatcher = McpToolDispatcher(db);
        Future<Map<String, Object?>> call(
          String name,
          Map<String, Object?> args,
        ) async {
          final rpc = await dispatcher.dispatchDecoded(<String, Object?>{
            'jsonrpc': '2.0',
            'id': 'adv-$name-${DateTime.now().microsecondsSinceEpoch}',
            'method': 'tools/call',
            'params': <String, Object?>{'name': name, 'arguments': args},
          }, permissionTier: McpPermissionTier.fullAccess);
          return rpc!['result']! as Map<String, Object?>;
        }

        // 1. Cross-currency discounted bill (`sc='USD'`, `ac='CNY'`, `$100` gross, `$10` discount, `dam=8000` ¥80 CNY):
        //    Editing `amount` to "750.00" (CNY) without passing `discount` MUST translate discount to ¥80.00 CNY (8000),
        //    never leaving raw 1000 ($10 USD) reinterpreted as ¥10.00 CNY!
        final crossDiscId = await ledger.saveRecord(
          commandId: 'adv-seed-cross-disc',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('720.00'),
            discount: Money.parse('10.00', currency: 'USD'),
            recordTime: DateTime(2026, 11, 20, 12).millisecondsSinceEpoch,
            categoryId: foodCat.id,
            assetId: cnyCardId,
            extra: RecordExtra()
              ..currency = CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(10000),
                assetCode: 'CNY',
                assetNet: BigInt.from(72000),
                baseCode: 'CNY',
                baseAmount: BigInt.from(72000),
                assetDiscount: BigInt.from(8000),
                baseDiscount: BigInt.from(8000),
              ),
          ),
        );
        final editCrossAmt = await call('update_record', <String, Object?>{
          'record_id': crossDiscId,
          'amount': '750.00',
        });
        expect(editCrossAmt['isError'], isFalse);
        final crossAfterCnyAmt = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(crossDiscId))).getSingle();
        expect(crossAfterCnyAmt.moneyMinor, BigInt.from(75000));
        expect(crossAfterCnyAmt.discountMinor, BigInt.from(8000)); // ¥80.00 CNY

        // Also test switching a cross-currency discounted bill (`sc='USD'`, `$10.00` discount) onto EUR card (`1 USD = 0.8 EUR -> €8.00 = 800`):
        final crossToEurId = await ledger.saveRecord(
          commandId: 'adv-seed-cross-eur',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('720.00'),
            discount: Money.parse('10.00', currency: 'USD'),
            recordTime: DateTime(2026, 11, 21, 12).millisecondsSinceEpoch,
            categoryId: foodCat.id,
            assetId: cnyCardId,
            extra: RecordExtra()
              ..currency = CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(10000),
                assetCode: 'CNY',
                assetNet: BigInt.from(72000),
                baseCode: 'CNY',
                baseAmount: BigInt.from(72000),
                assetDiscount: BigInt.from(8000),
                baseDiscount: BigInt.from(8000),
              ),
          ),
        );
        final switchToEur = await call('update_record', <String, Object?>{
          'record_id': crossToEurId,
          'asset': '欧元卡',
          'amount': '85.00',
        });
        expect(switchToEur['isError'], isFalse);
        final afterEurRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(crossToEurId))).getSingle();
        expect(afterEurRow.assetId, eurCardId);
        expect(afterEurRow.moneyMinor, BigInt.from(8500));
        // 10.00 USD * (8 CNY/USD) / (10 CNY/EUR) = 8.00 EUR = 800 minor; gross = 8500 + 800 = 9300!
        expect(afterEurRow.discountMinor, BigInt.from(800));
        final eurSnap = RecordExtra.parse(afterEurRow.extraInfo).currency!;
        expect(eurSnap.sourceCode, 'EUR');
        expect(eurSnap.sourceGross, BigInt.from(9300));

        // 2. update_record validation parity: transfer supports discount (crediting gross = 55.00), while non-zero discount on reimbursable, zero amount+discount, and gross > 88888888888.00 are rejected
        final txRes = await call('create_record', <String, Object?>{
          'type': 'transfer',
          'amount': '50.00',
          'from_asset': '招行人民币卡',
          'to_asset': '日常钱包',
        });
        final txRecId = _decodeToolPayload(txRes)['record_id']! as String;
        expect(
          (await call('update_record', <String, Object?>{
            'record_id': txRecId,
            'discount': '5.00',
          }))['isError'],
          isFalse,
        );
        final reimbRes = await call('create_record', <String, Object?>{
          'type': 'reimbursable',
          'amount': '50.00',
          'category': '餐饮',
          'from_asset': '招行人民币卡',
        });
        final reimbRecId = _decodeToolPayload(reimbRes)['record_id']! as String;
        expect(
          (await call('update_record', <String, Object?>{
            'record_id': reimbRecId,
            'discount': '5.00',
          }))['isError'],
          isTrue,
        );
        expect(
          (await call('update_record', <String, Object?>{
            'record_id': crossDiscId,
            'amount': '0.00',
            'discount': '0.00',
          }))['isError'],
          isTrue,
        );
        expect(
          (await call('update_record', <String, Object?>{
            'record_id': crossDiscId,
            'amount': '80000000000.00',
            'discount': '20000000000.00',
          }))['isError'],
          isTrue,
        );

        // 3. Cross-currency refund & reimbursement target account mismatch reports currency error (not bogus remaining cap!)
        final usdExpRes = await call('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '100.00',
          'category': '餐饮',
          'asset': '美金卡',
        });
        final usdExpId = _decodeToolPayload(usdExpRes)['record_id']! as String;
        final mismatchRefund = await call('record_refund', <String, Object?>{
          'origin_id': usdExpId,
          'asset': '招行人民币卡',
          'amount': '200.00',
        });
        expect(mismatchRefund['isError'], isTrue);
        final mismatchText =
            ((mismatchRefund['content']! as List).single as Map)['text']!
                as String;
        expect(mismatchText, contains('币种'));
        expect(mismatchText, isNot(contains('剩余可退额度')));

        final usdReimbRes = await call('create_record', <String, Object?>{
          'type': 'reimbursable',
          'amount': '100.00',
          'category': '交通',
          'from_asset': '美金卡',
        });
        final usdReimbId =
            _decodeToolPayload(usdReimbRes)['record_id']! as String;
        final mismatchReimb = await call(
          'record_reimbursement',
          <String, Object?>{
            'origin_id': usdReimbId,
            'asset': '招行人民币卡',
            'amount': '200.00',
          },
        );
        expect(mismatchReimb['isError'], isTrue);
        expect(
          ((mismatchReimb['content']! as List).single as Map)['text']!
              as String,
          contains('币种'),
        );

        // 4. create_record_draft rejects tiny foreign amounts whose converted minor rounds to 0!
        expect(
          (await call('create_record_draft', <String, Object?>{
            'type': 'transfer',
            'amount': '0.01',
            'from_asset': '日元卡',
            'to_asset': '招行人民币卡',
          }))['isError'],
          isTrue,
        );
        expect(
          (await call('create_record_draft', <String, Object?>{
            'type': 'expense',
            'amount': '0.01',
            'asset': '日元卡',
          }))['isError'],
          isTrue,
        );

        // 5. savings_plans in list_plans_and_notes masks plan & saved money when hideAssetMoney == true
        final savSvc = SavingsService(db);
        final savPlanId = await savSvc.savePlan(
          commandId: 'adv-sav-mask',
          draft: SavingsPlanDraft(
            name: '隐私存钱罐',
            planType: SavingsPlanType.free,
            startDateMs: DateTime(2026, 11, 1).millisecondsSinceEpoch,
            customPlanMoneyMinor: BigInt.from(50000),
            fromAssetId: cnyCardId,
            toAssetId: cnyWalletId,
            bookId: 1,
          ),
        );
        await savSvc.checkIn(
          commandId: 'adv-sav-checkin',
          planId: savPlanId,
          amountMinor: BigInt.from(12000),
          recordDateMs: DateTime(2026, 11, 15).millisecondsSinceEpoch,
          fromAssetId: cnyCardId,
          toAssetId: cnyWalletId,
        );
        await AppSettingsService(db).saveSettings(
          commandId: 'adv-hide-money-on',
          settings: AppSettings.defaults.copyWith(hideAssetMoney: true),
        );
        final maskedPlans = _decodeToolPayload(
          await call('list_plans_and_notes', const <String, Object?>{}),
        );
        final maskedSav = (maskedPlans['savings_plans']! as List)
            .cast<Map<String, Object?>>()
            .firstWhere((p) => p['name'] == '隐私存钱罐');
        expect(maskedSav['plan_money_minor'], isNull);
        expect(maskedSav['plan_money_decimal'], '***');
        expect(maskedSav['saved_money_minor'], isNull);
        expect(maskedSav['saved_money_decimal'], '***');

        // 6. Attack Surface 1: Rapid cross-book / FX / discount edits + DataHealthService 0 anomalies!
        await call('update_record', <String, Object?>{
          'record_id': crossDiscId,
          'book': '$book2Id',
          'asset': '美金卡',
          'amount': '45.00',
          'discount': '5.00',
        });
        expect(usdCardId, greaterThan(0));
        final healthReport = await DataHealthService(db).checkHealth();
        expect(healthReport.issues, isEmpty);
        expect(healthReport.isHealthy, isTrue);

        // 7. Corrupt app_lock_config in ti_preference MUST fail-closed (423 Locked) +
        //    Attack Surface 2: HTTP/1.1 Keep-Alive connection reuse across GET /health, DELETE /mcp, and Batch POST /mcp!
        service = McpServerService(db, bindPortOverride: 0);
        await service.setEnabled(true, commandId: 'adv-http-enable');
        final port = service.currentStatus.port;
        final token = (await service.getConfig()).authToken;

        // Inject corrupt app_lock_config -> fail-closed 423!
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: appLockPreferenceKey,
                value: '{corrupt-json',
              ),
            );
        final corruptLockReply = await _sendHttp(
          client: httpClient,
          method: 'GET',
          uri: Uri.parse('http://127.0.0.1:$port/health'),
        );
        expect(corruptLockReply.statusCode, 423);
        await (db.delete(
          db.preferences,
        )..where((t) => t.key.equals(appLockPreferenceKey))).go();

        // Single raw TCP socket Keep-Alive reuse: GET /health -> DELETE /mcp -> Batch POST /mcp!
        final kaSocket = await Socket.connect('127.0.0.1', port);
        final incomingBuffer = StringBuffer();
        final sub = utf8.decoder.bind(kaSocket).listen(incomingBuffer.write);
        try {
          Future<void> waitForCount(String needle, int count) async {
            final deadline = DateTime.now().add(const Duration(seconds: 2));
            while (DateTime.now().isBefore(deadline)) {
              if (needle.allMatches(incomingBuffer.toString()).length >=
                  count) {
                return;
              }
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            fail(
              'Timed out waiting for $count occurrences of $needle; got:\n$incomingBuffer',
            );
          }

          kaSocket.write(
            'GET /health HTTP/1.1\r\n'
            'Host: 127.0.0.1:$port\r\n'
            'Connection: keep-alive\r\n\r\n',
          );
          await kaSocket.flush();
          await waitForCount('HTTP/1.1 200', 1);

          kaSocket.write(
            'DELETE /mcp HTTP/1.1\r\n'
            'Host: 127.0.0.1:$port\r\n'
            'Authorization: Bearer $token\r\n'
            'Connection: keep-alive\r\n\r\n',
          );
          await kaSocket.flush();
          await waitForCount('HTTP/1.1 200', 2);

          final batchBody = jsonEncode(const <Object>[
            <String, Object?>{'jsonrpc': '2.0', 'id': 1, 'method': 'ping'},
            <String, Object?>{'jsonrpc': '2.0', 'id': 2, 'method': 'ping'},
          ]);
          kaSocket.write(
            'POST /mcp HTTP/1.1\r\n'
            'Host: 127.0.0.1:$port\r\n'
            'Authorization: Bearer $token\r\n'
            'Content-Type: application/json\r\n'
            'Content-Length: ${utf8.encode(batchBody).length}\r\n'
            'Connection: close\r\n\r\n'
            '$batchBody',
          );
          await kaSocket.flush();
          await waitForCount('HTTP/1.1 200', 3);
        } finally {
          await sub.cancel();
          kaSocket.destroy();
        }

        // 8. Attack Surface 3: Case 3 double-failure rollback (both target bind & rollback bind fail)
        //    must throw clean Failure without HttpException crash!
        final failBothBinding = _FailBothOnRebindBinding();
        final db3 = AppDatabase(NativeDatabase.memory());
        final svc3 = McpServerService(db3, httpBinding: failBothBinding);
        try {
          await svc3.setEnabled(true, commandId: 'fb-enable');
          expect(svc3.currentStatus.isRunning, isTrue);
          failBothBinding.failAllSubsequentBinds = true;
          await expectLater(
            () => svc3.setBindLan(true, commandId: 'fb-lan'),
            throwsA(isA<Failure>()),
          );
          expect(svc3.currentStatus.isRunning, isFalse);
          expect(svc3.currentStatus.port, defaultMcpPort);
        } finally {
          await svc3.dispose();
          await db3.close();
        }
      } finally {
        httpClient.close(force: true);
        await service?.dispose();
        await db.close();
      }
    },
  );

  test(
    'Edge-case audit closure: LAN 401 zero-fingerprint before AppLock 423, mid-session AppLock AsyncError fail-closed, hidden child/origin cascade guard, update_record cumulative refund+reimburse floor, non-transfer fee rejection, and DB-replace anonymous dedup reset',
    () async {
      var nowMs = DateTime(2026, 11, 20, 10, 0).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final httpClient = HttpClient();
      ProviderContainer? container;
      McpServerService? lanLockedService;

      try {
        // -------------------------------------------------------------------
        // 1. LAN (`bindLan == true`) zero-fingerprint 401 BEFORE AppLock 423
        // -------------------------------------------------------------------
        var simulatedLocked = true;
        lanLockedService = McpServerService(
          db,
          bindPortOverride: 0,
          isAppLocked: () => simulatedLocked,
        );
        await lanLockedService.saveConfig(
          (await lanLockedService.getConfig()).copyWith(
            enabled: true,
            bindLan: true,
            permissionTier: McpPermissionTier.fullAccess,
          ),
          commandId: 'lan-lock-order-on',
        );
        final lanToken = (await lanLockedService.getConfig()).authToken;
        var lanPort = lanLockedService.currentStatus.port;
        final lanHealthUri = Uri.parse('http://127.0.0.1:$lanPort/health');
        final lanMcpUri = Uri.parse('http://127.0.0.1:$lanPort/mcp');
        final lanUnknownUri = Uri.parse('http://127.0.0.1:$lanPort/probe');

        void assertZeroFingerprint401(_RawHttpReply reply) {
          expect(reply.statusCode, 401);
          expect(reply.headers['www-authenticate'], 'Bearer');
          expect(reply.headers['connection'], 'close');
          expect(reply.body, '{"error":"Unauthorized"}');
          expect(reply.body.contains('帐屿'), isFalse);
          expect(reply.body.contains('MCP'), isFalse);
          expect(reply.body.toLowerCase().contains('tallyisle'), isFalse);
          expect(reply.body.contains('锁定'), isFalse);
        }

        // Unauthenticated LAN probes while AppLock is locked MUST get 401 (never 423)!
        assertZeroFingerprint401(
          await _sendHttp(client: httpClient, method: 'GET', uri: lanHealthUri),
        );
        assertZeroFingerprint401(
          await _sendHttp(
            client: httpClient,
            method: 'POST',
            uri: lanMcpUri,
            headers: const <String, String>{'content-type': 'application/json'},
            bodyBytes: utf8.encode('{"jsonrpc":"2.0","id":1,"method":"ping"}'),
          ),
        );
        assertZeroFingerprint401(
          await _sendHttp(
            client: httpClient,
            method: 'POST',
            uri: lanMcpUri,
            headers: const <String, String>{
              'content-type': 'application/json',
              'authorization': 'Bearer invalid-scanner-token',
            },
            bodyBytes: utf8.encode('{"jsonrpc":"2.0","id":1,"method":"ping"}'),
          ),
        );
        assertZeroFingerprint401(
          await _sendHttp(
            client: httpClient,
            method: 'GET',
            uri: lanUnknownUri,
          ),
        );

        // Preflight OPTIONS /mcp on LAN stays zero-fingerprint 204 even while locked.
        final lanOptions = await _sendHttp(
          client: httpClient,
          method: 'OPTIONS',
          uri: lanMcpUri,
        );
        expect(lanOptions.statusCode, 204);
        expect(lanOptions.body, isEmpty);

        // Authenticated LAN requests while AppLock is locked MUST receive 423 Locked!
        final authedLockedLanHealth = await _sendHttp(
          client: httpClient,
          method: 'GET',
          uri: lanHealthUri,
          headers: <String, String>{'authorization': 'Bearer $lanToken'},
        );
        expect(authedLockedLanHealth.statusCode, 423);

        final authedLockedLanMcp = await _sendHttp(
          client: httpClient,
          method: 'POST',
          uri: lanMcpUri,
          headers: <String, String>{
            'content-type': 'application/json',
            'authorization': 'Bearer $lanToken',
          },
          bodyBytes: utf8.encode('{"jsonrpc":"2.0","id":1,"method":"ping"}'),
        );
        expect(authedLockedLanMcp.statusCode, 423);
        expect(
          ((jsonDecode(authedLockedLanMcp.body) as Map)['error']!
              as Map)['code'],
          JsonRpcErrorCode.appLocked,
        );

        // Loopback (`bindLan == false`) GET /health without token while locked MUST still return 423!
        await lanLockedService.setBindLan(false, commandId: 'lan-lock-loop');
        lanPort = lanLockedService.currentStatus.port;
        final loopbackLockedHealth = await _sendHttp(
          client: httpClient,
          method: 'GET',
          uri: Uri.parse('http://127.0.0.1:$lanPort/health'),
        );
        expect(loopbackLockedHealth.statusCode, 423);

        simulatedLocked = false;
        await lanLockedService.dispose();
        lanLockedService = null;

        // -------------------------------------------------------------------
        // 2. Mid-session AppLock `AsyncError` (`hasError == true`) fail-closed
        // -------------------------------------------------------------------
        container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            biometricAuthenticatorProvider.overrideWithValue(
              UnsupportedBiometricAuthenticator(),
            ),
            appLockClockProvider.overrideWithValue(() => nowMs),
            appWidgetBridgeProvider.overrideWithValue(
              InMemoryAppWidgetBridge(),
            ),
          ],
        );
        final sessionSub = container.listen(
          appLockSessionProvider,
          (_, _) {},
          fireImmediately: true,
        );
        try {
          await container.read(appLockConfigProvider.future);
          expect(
            container.read(appLockSessionProvider).initializedColdStart,
            isTrue,
          );
          expect(container.read(appLockSessionProvider).isLocked, isFalse);
          expect(
            container
                .read(appLockSessionProvider.notifier)
                .evaluateEffectiveLocked(),
            isFalse,
          );

          final providerMcp = await container.read(
            mcpServerServiceProvider.future,
          );
          await providerMcp.saveConfig(
            (await providerMcp.getConfig()).copyWith(
              enabled: true,
              bindLan: false,
            ),
            commandId: 'prov-mcp-enable',
          );
          final provPort = providerMcp.currentStatus.port;
          final okBeforeCorrupt = await _sendHttp(
            client: httpClient,
            method: 'GET',
            uri: Uri.parse('http://127.0.0.1:$provPort/health'),
          );
          expect(okBeforeCorrupt.statusCode, 200);

          // Corrupt `app_lock_config` AFTER `initializedColdStart == true`!
          final errArrived = Completer<void>();
          final cfgSub = container.listen(appLockConfigProvider, (_, next) {
            if (next.hasError && !errArrived.isCompleted) {
              errArrived.complete();
            }
          });
          try {
            await db
                .into(db.preferences)
                .insertOnConflictUpdate(
                  PreferencesCompanion.insert(
                    key: appLockPreferenceKey,
                    value: '{"enabled":true,"pinLength":4,"saltHex":"corrupt"}',
                  ),
                );
            await errArrived.future.timeout(const Duration(seconds: 2));
          } finally {
            cfgSub.close();
          }

          expect(container.read(appLockConfigProvider).hasError, isTrue);
          expect(container.read(appLockSessionProvider).isLocked, isTrue);
          expect(
            container
                .read(appLockSessionProvider.notifier)
                .evaluateEffectiveLocked(),
            isTrue,
          );

          final lockedDuringError = await _sendHttp(
            client: httpClient,
            method: 'GET',
            uri: Uri.parse('http://127.0.0.1:$provPort/health'),
          );
          expect(lockedDuringError.statusCode, 423);

          // Repair/remove corrupt preference -> recovers cleanly!
          final recovered = Completer<void>();
          final recSub = container.listen(appLockConfigProvider, (_, next) {
            if (!next.hasError && next.hasValue && !recovered.isCompleted) {
              recovered.complete();
            }
          });
          try {
            await (db.delete(
              db.preferences,
            )..where((t) => t.key.equals(appLockPreferenceKey))).go();
            await recovered.future.timeout(const Duration(seconds: 2));
          } finally {
            recSub.close();
          }

          expect(container.read(appLockConfigProvider).hasError, isFalse);
          expect(container.read(appLockSessionProvider).isLocked, isFalse);
          expect(
            container
                .read(appLockSessionProvider.notifier)
                .evaluateEffectiveLocked(),
            isFalse,
          );
          await providerMcp.setEnabled(false, commandId: 'prov-mcp-off');
        } finally {
          sessionSub.close();
        }

        // -------------------------------------------------------------------
        // 3. Hidden child/origin cascade guard, cumulative refund+reimburse
        //    floor in `update_record`, non-transfer `fee` rejection, and
        //    `databaseReplaceGeneration` anonymous dedup reset
        // -------------------------------------------------------------------
        final ledger = LedgerService(db);
        final dispatcher = McpToolDispatcher(db, shortDedupWindowMs: 3000);

        Future<Map<String, Object?>> callToolRaw(
          String name,
          Map<String, Object?> arguments,
        ) async {
          final resp = await dispatcher.dispatchDecoded(<String, Object?>{
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'tools/call',
            'params': <String, Object?>{'name': name, 'arguments': arguments},
          }, permissionTier: McpPermissionTier.fullAccess);
          return resp!['result']! as Map<String, Object?>;
        }

        Future<Map<String, Object?>> callToolOk(
          String name,
          Map<String, Object?> arguments,
        ) async {
          final res = await callToolRaw(name, arguments);
          expect(res['isError'], isFalse, reason: '$res');
          final content = (res['content']! as List).first as Map;
          return jsonDecode(content['text']! as String) as Map<String, Object?>;
        }

        Future<String> callToolExpectErr(
          String name,
          Map<String, Object?> arguments,
        ) async {
          final res = await callToolRaw(name, arguments);
          expect(res['isError'], isTrue, reason: 'Expected error, got: $res');
          final content = (res['content']! as List).first as Map;
          return content['text']! as String;
        }

        final activeCardId = await ledger.createAsset(
          commandId: 'ec-active-card',
          name: '公开招行卡',
          initial: Money.parse('2000.00'),
        );
        final otherActiveId = await ledger.createAsset(
          commandId: 'ec-other-card',
          name: '公开工行卡',
          initial: Money.parse('1000.00'),
        );
        final hiddenVaultId = await ledger.createAsset(
          commandId: 'ec-hidden-vault',
          name: '私密金库卡',
          initial: Money.parse('5000.00'),
        );

        // (3a) Parent on active account + linked refund/reimbursement child on hidden account:
        final expParent = await callToolOk('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '100.00',
          'category': '餐饮',
          'asset': '公开招行卡',
          'command_id': 'ec-exp-parent',
        });
        final expParentId = expParent['record_id']! as String;
        final refundToVault =
            await callToolOk('record_refund', <String, Object?>{
              'origin_id': expParentId,
              'amount': '30.00',
              'asset': '私密金库卡',
              'command_id': 'ec-rf-vault',
            });
        final refundToVaultId = refundToVault['refund_record_id']! as String;

        final reimbParent = await callToolOk('create_record', <String, Object?>{
          'type': 'reimbursable',
          'amount': '200.00',
          'category': '交通',
          'asset': '公开招行卡',
          'command_id': 'ec-reimb-parent',
        });
        final reimbParentId = reimbParent['record_id']! as String;
        final receiptToVault =
            await callToolOk('record_reimbursement', <String, Object?>{
              'origin_id': reimbParentId,
              'amount': '80.00',
              'asset': '私密金库卡',
              'command_id': 'ec-rc-vault',
            });
        final receiptToVaultId = receiptToVault['receipt_record_id']! as String;

        // Also test reverse direction: parent on vault, refund child on active card!
        final vaultParent = await callToolOk('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '50.00',
          'category': '餐饮',
          'asset': '私密金库卡',
          'command_id': 'ec-vault-parent',
        });
        final vaultParentId = vaultParent['record_id']! as String;
        final refundOnActive =
            await callToolOk('record_refund', <String, Object?>{
              'origin_id': vaultParentId,
              'amount': '10.00',
              'asset': '公开招行卡',
              'command_id': 'ec-rf-active',
            });
        final refundOnActiveId = refundOnActive['refund_record_id']! as String;

        // Now hide 私密金库卡 (`status == 1`, balance = 5000 + 30 + 80 - 50 = 5060.00)
        await ledger.setAssetStatus(
          commandId: 'ec-hide-vault',
          assetId: hiddenVaultId,
          status: AssetStatus.hidden,
        );
        final vaultBefore = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(hiddenVaultId))).getSingle();
        expect(vaultBefore.balanceMinor, BigInt.from(506000));

        expect(
          await callToolExpectErr('delete_record', <String, Object?>{
            'record_id': expParentId,
          }),
          contains('已隐藏账户'),
        );
        expect(
          await callToolExpectErr('update_record', <String, Object?>{
            'record_id': expParentId,
            'remark': '越权修改含隐藏退款单的原单',
          }),
          contains('已隐藏账户'),
        );
        expect(
          await callToolExpectErr('delete_record', <String, Object?>{
            'record_id': reimbParentId,
          }),
          contains('已隐藏账户'),
        );
        expect(
          await callToolExpectErr('update_record', <String, Object?>{
            'record_id': reimbParentId,
            'remark': '越权修改含隐藏报销单的原单',
          }),
          contains('已隐藏账户'),
        );
        expect(
          await callToolExpectErr('delete_record', <String, Object?>{
            'record_id': refundOnActiveId,
          }),
          contains('已隐藏账户'),
        );

        final vaultAfter = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(hiddenVaultId))).getSingle();
        expect(vaultAfter.balanceMinor, BigInt.from(506000));
        expect(
          await (db.select(db.records)
                ..where((t) => t.recordId.equals(refundToVaultId)))
              .getSingleOrNull(),
          isNotNull,
        );
        expect(
          await (db.select(db.records)
                ..where((t) => t.recordId.equals(receiptToVaultId)))
              .getSingleOrNull(),
          isNotNull,
        );

        // (3b) `update_record` cumulative `refund + reimbursement` floor:
        final rbFloor = await callToolOk('create_record', <String, Object?>{
          'type': 'reimbursable',
          'amount': '100.00',
          'category': '交通',
          'asset': '公开招行卡',
          'command_id': 'ec-rb-floor',
        });
        final rbFloorId = rbFloor['record_id']! as String;
        await callToolOk('record_reimbursement', <String, Object?>{
          'origin_id': rbFloorId,
          'amount': '60.00',
          'asset': '公开招行卡',
          'command_id': 'ec-rb-floor-rc1',
        });
        // Lowering below 60.00 reimbursed MUST fail!
        final floorErr1 =
            await callToolExpectErr('update_record', <String, Object?>{
              'record_id': rbFloorId,
              'amount': '50.00',
              'command_id': 'ec-rb-floor-low1',
            });
        expect(floorErr1, contains('60.00'));

        // Add partial refund of 25.00 -> total settled = 60.00 + 25.00 = 85.00
        await callToolOk('record_refund', <String, Object?>{
          'origin_id': rbFloorId,
          'amount': '25.00',
          'asset': '公开招行卡',
          'command_id': 'ec-rb-floor-rf1',
        });
        // Lowering to 70.00 (>= 25 refund AND >= 60 reimburse, but < 85 cumulative!) MUST fail!
        final floorErr2 =
            await callToolExpectErr('update_record', <String, Object?>{
              'record_id': rbFloorId,
              'amount': '70.00',
              'command_id': 'ec-rb-floor-low2',
            });
        expect(floorErr2, contains('85.00'));

        // Updating to exact cumulative floor 85.00 succeeds!
        await callToolOk('update_record', <String, Object?>{
          'record_id': rbFloorId,
          'amount': '85.00',
          'command_id': 'ec-rb-floor-ok',
        });

        // Cross-currency `sc != ac` bill ($100 USD -> ¥720 CNY on activeCard) with ¥500 CNY refund:
        // Non-amount remark edit preserves ¥720 assetNet (>= ¥500) without false rejection!
        final cats = await (db.select(
          db.recordCategories,
        )..where((t) => t.accountBookId.equals(1))).get();
        final foodCat = cats.firstWhere((c) => c.name == '餐饮');
        final fxCrossId = await ledger.saveRecord(
          commandId: 'ec-fx-cross-bill',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('100.00', currency: 'USD'),
            recordTime: nowMs,
            categoryId: foodCat.id,
            assetId: activeCardId,
            extra: RecordExtra()
              ..currency = CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(10000),
                assetCode: 'CNY',
                assetNet: BigInt.from(72000),
                baseCode: 'CNY',
                baseAmount: BigInt.from(72000),
              ),
          ),
        );
        await callToolOk('record_refund', <String, Object?>{
          'origin_id': fxCrossId,
          'amount': '500.00',
          'asset': '公开招行卡',
          'command_id': 'ec-fx-cross-rf',
        });
        await callToolOk('update_record', <String, Object?>{
          'record_id': fxCrossId,
          'remark': '保留外币原单净额快照',
          'command_id': 'ec-fx-cross-remark-ok',
        });
        expect(
          await callToolExpectErr('update_record', <String, Object?>{
            'record_id': fxCrossId,
            'amount': '400.00',
            'command_id': 'ec-fx-cross-too-low',
          }),
          contains('500.00'),
        );

        // (3c) Non-zero `fee` rejected on non-transfer `create_record` & `update_record`:
        expect(
          await callToolExpectErr('create_record', <String, Object?>{
            'type': 'expense',
            'amount': '30.00',
            'category': '餐饮',
            'asset': '公开招行卡',
            'fee': '1.50',
          }),
          contains('仅转账账单支持设置手续费'),
        );
        // Zero fee on non-transfer is harmlessly accepted as null fee:
        final zeroFeeExp = await callToolOk('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '30.00',
          'category': '餐饮',
          'asset': '公开招行卡',
          'fee': '0.00',
          'command_id': 'ec-zero-fee-exp',
        });
        final zeroFeeExpId = zeroFeeExp['record_id']! as String;
        expect(
          await callToolExpectErr('update_record', <String, Object?>{
            'record_id': zeroFeeExpId,
            'fee': '2.00',
          }),
          contains('仅转账账单支持设置手续费'),
        );

        final trWithFee = await callToolOk('create_record', <String, Object?>{
          'type': 'transfer',
          'amount': '100.00',
          'from_asset': '$activeCardId',
          'to_asset': '$otherActiveId',
          'fee': '2.00',
          'command_id': 'ec-tr-with-fee',
        });
        final trWithFeeId = trWithFee['record_id']! as String;
        expect(
          await callToolExpectErr('update_record', <String, Object?>{
            'record_id': trWithFeeId,
            'type': 'expense',
            'category': '餐饮',
            'fee': '2.00',
          }),
          contains('仅转账账单支持设置手续费'),
        );
        await callToolOk('update_record', <String, Object?>{
          'record_id': trWithFeeId,
          'type': 'expense',
          'category': '餐饮',
          'fee': '0.00',
          'command_id': 'ec-tr-to-exp-zero-fee',
        });

        // (3d) `db.databaseReplaceGeneration` clears `_recentAnonymousWrites`
        // so recycled integer IDs (`note.id == 1`, `draft_id == 1`) within 3000ms
        // never hit stale anonymous cache entries!
        final noteBeforeReplace = await callToolOk(
          'create_note',
          const <String, Object?>{'title': '复盘', 'content': '同步前新建便签'},
        );
        expect(noteBeforeReplace['id'], 1);

        final draftBeforeReplace = await callToolOk(
          'create_record_draft',
          const <String, Object?>{'amount': '19.90', 'remark': '同步前草稿'},
        );
        final firstDraftId = draftBeforeReplace['draft_id']! as int;

        // Advance only 200ms (well inside 3000ms dedup window!) and simulate
        // database replacement that recycles `note.id = 1` & `auto_map.id = firstDraftId`!
        nowMs += 200;
        await db.delete(db.notes).go();
        await db.customStatement(
          "DELETE FROM sqlite_sequence WHERE name='note'",
        );
        await db
            .into(db.notes)
            .insert(
              NotesCompanion.insert(
                id: const Value(1),
                title: const Value('旧备份标题'),
                content: '从备份恢复的旧便签（回收了 ID=1）',
                createTime: nowMs - 86400000,
                updateTime: nowMs - 86400000,
              ),
            );
        await (db.delete(
          db.autoMaps,
        )..where((t) => t.id.equals(firstDraftId))).go();
        await db
            .into(db.autoMaps)
            .insert(
              AutoMapsCompanion.insert(
                id: Value(firstDraftId),
                key: 'KEY_DRAFT',
                draft: Value(
                  jsonEncode(<String, Object?>{
                    'type': 0,
                    'moneyMinor': '8800',
                    'remark': '从备份恢复的草稿',
                    'recordTime': nowMs - 86400000,
                    'sourceApp': 'Backup',
                  }),
                ),
              ),
            );
        db.notifyDatabaseReplaced(isFullReplace: true);

        final noteAfterReplace = await callToolOk(
          'create_note',
          const <String, Object?>{'title': '复盘', 'content': '同步前新建便签'},
        );
        expect(noteAfterReplace['id'], 2);
        final allNotesAfter = await db.select(db.notes).get();
        expect(allNotesAfter, hasLength(2));

        final draftAfterReplace = await callToolOk(
          'create_record_draft',
          const <String, Object?>{'amount': '19.90', 'remark': '同步前草稿'},
        );
        expect(draftAfterReplace['draft_id'], isNot(firstDraftId));

        final healthAfterAll = await DataHealthService(db).checkHealth();
        expect(healthAfterAll.issues, isEmpty);
        expect(healthAfterAll.isHealthy, isTrue);
      } finally {
        httpClient.close(force: true);
        await lanLockedService?.dispose();
        container?.dispose();
        await db.close();
      }
    },
  );

  test(
    'Reviewer deep-audit regressions: LAN 401 before Host/Origin framing, IPv6-mapped/zone LAN Host + AppLock state transitions, cross-currency update_record amount+discount conversion, cross-book child asset_book guard, linked-child edit rejection, post-hide command replay privacy, and 0ms real TallyBackupService restore dedup reset',
    () async {
      var nowMs = DateTime(2026, 11, 22, 9, 30).millisecondsSinceEpoch;
      final db = AppDatabase(NativeDatabase.memory(), nowMs: () => nowMs);
      final supportDir = await Directory.systemTemp.createTemp(
        'mcp_deep_audit_',
      );
      final httpClient = HttpClient();
      McpServerService? lanSvc;

      try {
        await db
            .into(db.currencies)
            .insertOnConflictUpdate(
              CurrenciesCompanion.insert(
                code: 'USD',
                name: '美元',
                symbol: r'$',
                rateToAnchor: '0.125', // 1 USD = 8.00 CNY
                anchorCode: 'CNY',
              ),
            );

        // -------------------------------------------------------------------
        // 1. LAN zero-fingerprint `401` BEFORE `Host`/`Origin` JSON-RPC 403,
        //    plus IPv6-mapped `[::ffff:192.168.1.50]` / `[fe80::1%en0]` Host
        //    across unlocked -> background-locked -> error states!
        // -------------------------------------------------------------------
        var appLocked = true;
        lanSvc = McpServerService(
          db,
          bindPortOverride: 0,
          isAppLocked: () => appLocked,
        );
        await lanSvc.saveConfig(
          (await lanSvc.getConfig()).copyWith(
            enabled: true,
            bindLan: true,
            permissionTier: McpPermissionTier.fullAccess,
          ),
          commandId: 'rev-lan-on',
        );
        final token = (await lanSvc.getConfig()).authToken;
        final port = lanSvc.currentStatus.port;

        // Unauthenticated LAN scanner sending untrusted Host + evil Origin MUST
        // still receive uniform zero-fingerprint 401 (NOT 403 JSON-RPC framing)!
        final rawScanSock = await Socket.connect('127.0.0.1', port);
        rawScanSock.write(
          'GET /mcp HTTP/1.1\r\n'
          'Host: scanner.corp.example:$port\r\n'
          'Origin: https://evil.scanner.example\r\n\r\n',
        );
        await rawScanSock.flush();
        final scanResp = await utf8.decoder.bind(rawScanSock).join();
        await rawScanSock.close();
        expect(scanResp, startsWith('HTTP/1.1 401'));
        expect(scanResp, contains('{"error":"Unauthorized"}'));
        expect(scanResp.toLowerCase(), isNot(contains('jsonrpc')));
        expect(scanResp.toLowerCase(), isNot(contains('tallyisle')));

        // Unauthenticated `OPTIONS /mcp` with evil Host STILL gets 403 (DNS rebinding preflight blocked)!
        final rebindOptSock = await Socket.connect('127.0.0.1', port);
        rebindOptSock.write(
          'OPTIONS /mcp HTTP/1.1\r\n'
          'Host: evil.rebind.example:$port\r\n\r\n',
        );
        await rebindOptSock.flush();
        final rebindOptResp = await utf8.decoder.bind(rebindOptSock).join();
        await rebindOptSock.close();
        expect(rebindOptResp, startsWith('HTTP/1.1 403'));

        // Authenticated LAN request with `[::ffff:192.168.1.50]` Host while locked -> 423, then unlocked -> 200!
        Future<String> sendWithCustomHost(String hostVal) async {
          final sock = await Socket.connect('127.0.0.1', port);
          sock.write(
            'GET /health HTTP/1.1\r\n'
            'Host: $hostVal\r\n'
            'Authorization: Bearer $token\r\n'
            'Connection: close\r\n\r\n',
          );
          await sock.flush();
          final txt = await utf8.decoder.bind(sock).join();
          await sock.close();
          return txt;
        }

        expect(
          await sendWithCustomHost('[::ffff:192.168.1.50]:$port'),
          startsWith('HTTP/1.1 423'),
        );
        appLocked = false;
        expect(
          await sendWithCustomHost('[::ffff:192.168.1.50]:$port'),
          startsWith('HTTP/1.1 200'),
        );
        expect(
          await sendWithCustomHost('[fe80::1%en0]:$port'),
          startsWith('HTTP/1.1 200'),
        );

        await lanSvc.dispose();
        lanSvc = null;

        // -------------------------------------------------------------------
        // 2. `update_record` multi-currency amount + discount conversion when
        //    `amount` is omitted, plus `sc != ac` explicit amount collision fix!
        // -------------------------------------------------------------------
        final ledger = LedgerService(db);
        final catalog = CatalogService(db);
        final book2Id = await catalog.createBook(
          commandId: 'rev-book2',
          name: '项目副账本',
        );
        final usdCardId = await ledger.createAsset(
          commandId: 'rev-usd-card',
          name: '美金卡',
          initial: Money.parse('1000.00', currency: 'USD'),
          currency: 'USD',
        );
        final cnyCardId = await ledger.createAsset(
          commandId: 'rev-cny-card',
          name: '共享招行卡',
          initial: Money.parse('5000.00'),
        );
        final book1ExclusiveId = await ledger.createAsset(
          commandId: 'rev-b1-only-card',
          name: '账本一专属卡',
          initial: Money.parse('1000.00'),
        );
        await db
            .into(db.assetBooks)
            .insert(
              AssetBooksCompanion.insert(assetId: book1ExclusiveId, bookId: 1),
            );

        final dispatcher = McpToolDispatcher(db, shortDedupWindowMs: 3000);

        Future<Map<String, Object?>> callRaw(
          String name,
          Map<String, Object?> arguments,
        ) async {
          final resp = await dispatcher.dispatchDecoded(<String, Object?>{
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'tools/call',
            'params': <String, Object?>{'name': name, 'arguments': arguments},
          }, permissionTier: McpPermissionTier.fullAccess);
          return resp!['result']! as Map<String, Object?>;
        }

        Future<Map<String, Object?>> callOk(
          String name,
          Map<String, Object?> arguments,
        ) async {
          final res = await callRaw(name, arguments);
          expect(res['isError'], isFalse, reason: '$res');
          final content = (res['content']! as List).first as Map;
          return jsonDecode(content['text']! as String) as Map<String, Object?>;
        }

        Future<String> callErr(
          String name,
          Map<String, Object?> arguments,
        ) async {
          final res = await callRaw(name, arguments);
          expect(res['isError'], isTrue, reason: 'Expected error, got: $res');
          final content = (res['content']! as List).first as Map;
          return content['text']! as String;
        }

        // Cross-currency `sc != ac` bill ($90 USD net + $10 USD discount -> ¥720 CNY on 共享招行卡)
        // moved to 美金卡 (USD) without `amount`: converts ¥720 CNY -> $90 USD and keeps $10 USD discount!
        final cats1 = await (db.select(
          db.recordCategories,
        )..where((t) => t.accountBookId.equals(1))).get();
        final foodCat1 = cats1.firstWhere((c) => c.name == '餐饮');
        final crossDiscToUsdId = await ledger.saveRecord(
          commandId: 'rev-cross-disc-to-usd',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('720.00'),
            discount: Money.parse('10.00', currency: 'USD'),
            recordTime: nowMs,
            categoryId: foodCat1.id,
            assetId: cnyCardId,
            extra: RecordExtra()
              ..currency = CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(10000),
                assetCode: 'CNY',
                assetNet: BigInt.from(72000),
                baseCode: 'CNY',
                baseAmount: BigInt.from(72000),
                assetDiscount: BigInt.from(8000),
                baseDiscount: BigInt.from(8000),
              ),
          ),
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyCardId))).getSingle()).balanceMinor,
          BigInt.from(428000), // 5000.00 - 720.00 = 4280.00 CNY
        );

        final movedToUsd = await callOk('update_record', <String, Object?>{
          'record_id': crossDiscToUsdId,
          'asset': '美金卡',
          'command_id': 'rev-cny-cross-to-usd',
        });
        expect(movedToUsd['currency'], 'USD');
        expect(movedToUsd['money_decimal'], '90.00'); // 720 CNY / 8 = 90.00 USD
        final movedRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(crossDiscToUsdId))).getSingle();
        expect(movedRow.moneyMinor, BigInt.from(9000));
        expect(movedRow.discountMinor, BigInt.from(1000)); // $10.00 USD
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyCardId))).getSingle()).balanceMinor,
          BigInt.from(500000), // Refunded back to 5000.00 CNY!
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(usdCardId))).getSingle()).balanceMinor,
          BigInt.from(91000), // 1000.00 - 90.00 = 910.00 USD!
        );

        // Cross-currency `sc != ac` bill ($100 USD -> ¥800 CNY where `moneyMinor == 10000`):
        // (a) editing `discount: "20.00"` without `amount` uses `assetNet` (¥800.00 CNY), NOT `10000` (¥100.00)!
        // (b) editing explicit `amount: "100.00"` updates to ¥100.00 CNY (not stuck at ¥800 CNY)!
        final scNeAcId = await ledger.saveRecord(
          commandId: 'rev-sc-ne-ac',
          draft: RecordDraft(
            bookId: 1,
            type: RecordType.expense,
            money: Money.parse('100.00', currency: 'USD'),
            recordTime: nowMs,
            categoryId: foodCat1.id,
            assetId: cnyCardId,
            extra: RecordExtra()
              ..currency = CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(10000),
                assetCode: 'CNY',
                assetNet: BigInt.from(80000),
                baseCode: 'CNY',
                baseAmount: BigInt.from(80000),
              ),
          ),
        );
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyCardId))).getSingle()).balanceMinor,
          BigInt.from(420000), // 5000.00 - 800.00 = 4200.00 CNY
        );
        await callOk('update_record', <String, Object?>{
          'record_id': scNeAcId,
          'discount': '20.00',
          'command_id': 'rev-sc-ne-ac-disc-only',
        });
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyCardId))).getSingle()).balanceMinor,
          BigInt.from(
            420000,
          ), // Preserved ¥800.00 CNY net (not slashed to ¥100)!
        );
        await callOk('update_record', <String, Object?>{
          'record_id': scNeAcId,
          'amount': '100.00',
          'command_id': 'rev-sc-ne-ac-to-100cny',
        });
        expect(
          (await (db.select(
            db.assets,
          )..where((t) => t.id.equals(cnyCardId))).getSingle()).balanceMinor,
          BigInt.from(490000), // 4200.00 + 800.00 - 100.00 = 4900.00 CNY!
        );

        // -------------------------------------------------------------------
        // 3. Cross-book `asset_book` guard on linked refund/reimbursement
        //    children & upfront linked-child edit rejection!
        // -------------------------------------------------------------------
        final parentInBook1 = await callOk('create_record', <String, Object?>{
          'type': 'reimbursable',
          'amount': '300.00',
          'category': '交通',
          'asset': '共享招行卡',
          'command_id': 'rev-b1-parent',
        });
        final parentInBook1Id = parentInBook1['record_id']! as String;
        final rfOnB1Only = await callOk('record_refund', <String, Object?>{
          'origin_id': parentInBook1Id,
          'amount': '50.00',
          'asset': '账本一专属卡',
          'command_id': 'rev-rf-b1-only',
        });
        final rfOnB1OnlyId = rfOnB1Only['refund_record_id']! as String;
        final rcOnShared =
            await callOk('record_reimbursement', <String, Object?>{
              'origin_id': parentInBook1Id,
              'amount': '100.00',
              'asset': '共享招行卡',
              'command_id': 'rev-rc-shared',
            });
        final rcOnSharedId = rcOnShared['receipt_record_id']! as String;

        // Moving parent to Book 2 must be blocked because child refund uses `账本一专属卡`!
        expect(
          await callErr('update_record', <String, Object?>{
            'record_id': parentInBook1Id,
            'book': '$book2Id',
          }),
          contains('关联退款或报销子单使用的账户'),
        );
        // Calling `update_record` on either refund child or reimbursement child gives clear error!
        expect(
          await callErr('update_record', <String, Object?>{
            'record_id': rfOnB1OnlyId,
            'remark': '禁止改退款子单',
          }),
          contains('退款或报销关联子单不支持通过普通改单修改'),
        );
        expect(
          await callErr('update_record', <String, Object?>{
            'record_id': rcOnSharedId,
            'remark': '禁止改报销子单',
          }),
          contains('报销收款记录不支持通过普通改单修改'),
        );

        // -------------------------------------------------------------------
        // 4. Post-hide `command_id` replay strips hidden account ID & balance,
        //    and anonymous dedup rejects newly-hidden accounts + scopes by active book!
        // -------------------------------------------------------------------
        final tempVaultId = await ledger.createAsset(
          commandId: 'rev-temp-vault',
          name: '待隐藏卡',
          initial: Money.parse('9000.00'),
        );
        final beforeHideWrite = await callOk('create_record', <String, Object?>{
          'type': 'expense',
          'amount': '100.00',
          'category': '餐饮',
          'asset': '待隐藏卡',
          'command_id': 'rev-cmd-replay-hide',
        });
        expect(beforeHideWrite['asset_id'], tempVaultId);
        expect(beforeHideWrite['asset_balance_decimal'], '8900.00');

        await ledger.setAssetStatus(
          commandId: 'rev-hide-temp-vault',
          assetId: tempVaultId,
          status: AssetStatus.hidden,
        );
        final replayedAfterHide =
            await callOk('create_record', <String, Object?>{
              'type': 'expense',
              'amount': '100.00',
              'category': '餐饮',
              'asset': '待隐藏卡',
              'command_id': 'rev-cmd-replay-hide',
            });
        expect(replayedAfterHide['record_id'], beforeHideWrite['record_id']);
        expect(replayedAfterHide['asset_id'], isNull);
        expect(replayedAfterHide.containsKey('asset_balance_minor'), isFalse);
        expect(replayedAfterHide.containsKey('asset_balance_decimal'), isFalse);

        // Anonymous write in Book 1, then switch active book to Book 2 at 0ms elapsed -> creates in Book 2!
        final anonB1 = await callOk('create_record', const <String, Object?>{
          'type': 'expense',
          'amount': '18.80',
          'category': '餐饮',
        });
        expect(anonB1['book_id'], 1);
        await catalog.setCurrentBook(
          commandId: 'rev-switch-book2',
          bookId: book2Id,
        );
        final anonB2 = await callOk('create_record', const <String, Object?>{
          'type': 'expense',
          'amount': '18.80',
          'category': '餐饮',
        });
        expect(anonB2['book_id'], book2Id);
        expect(anonB2['record_id'], isNot(anonB1['record_id']));

        // -------------------------------------------------------------------
        // 5. Real `TallyBackupService.restoreFromBytes` at 0ms elapsed (`nowMs`
        //    unchanged!) resets `_recentAnonymousWrites` so recycled IDs never collide!
        // -------------------------------------------------------------------
        final backupSvc = TallyBackupService(
          db,
          reminderService: ReminderService(
            db,
            scheduler: InMemoryReminderScheduler(),
          ),
          fileAccess: const FileAccess(),
          localBackupsDirectoryProvider: () async => supportDir,
          attachmentsDirectoryProvider: () async => supportDir,
        );
        // Seed 1 note & 1 draft in the backup snapshot (`id == 1`), then export `.tally`!
        final seedNote = await callOk('create_note', const <String, Object?>{
          'title': '快照便签',
          'content': '备份中的原始便签',
          'command_id': 'rev-seed-note',
        });
        final seedDraft = await callOk(
          'create_record_draft',
          const <String, Object?>{
            'amount': '66.00',
            'remark': '备份中的原始草稿',
            'command_id': 'rev-seed-draft',
          },
        );
        final snapshotBytes = (await backupSvc.createBackupBytes(
          includeAttachments: false,
        )).bytes;

        // Now perform anonymous create_note & create_record_draft (cached in `_recentAnonymousWrites`),
        // immediately restore `snapshotBytes` WITHOUT advancing `nowMs` (`0ms` elapsed!),
        // and repeat the exact same anonymous calls!
        await callOk('create_note', const <String, Object?>{
          'title': '恢复前后同名便签',
          'content': '同毫秒匿名新建便签',
        });
        await callOk('create_record_draft', const <String, Object?>{
          'amount': '33.30',
          'remark': '同毫秒匿名草稿',
        });

        await backupSvc.restoreFromBytes(
          snapshotBytes,
          protectUnbackedUpLocalDelta: false,
        );
        // `nowMs` is STILL identical (0ms elapsed)!
        final postRestoreNote = await callOk(
          'create_note',
          const <String, Object?>{'title': '恢复前后同名便签', 'content': '同毫秒匿名新建便签'},
        );
        expect(postRestoreNote['id'], isNot(seedNote['id']));
        final liveNotes = await db.select(db.notes).get();
        expect(liveNotes, hasLength(2));

        final postRestoreDraft = await callOk(
          'create_record_draft',
          const <String, Object?>{'amount': '33.30', 'remark': '同毫秒匿名草稿'},
        );
        expect(postRestoreDraft['draft_id'], isNot(seedDraft['draft_id']));
        final liveDrafts = await db.select(db.autoMaps).get();
        expect(liveDrafts, hasLength(2));

        final health = await DataHealthService(db).checkHealth();
        expect(health.issues, isEmpty);
        expect(health.isHealthy, isTrue);
      } finally {
        httpClient.close(force: true);
        await lanSvc?.dispose();
        await db.close();
        try {
          await supportDir.delete(recursive: true);
        } catch (_) {}
      }
    },
  );

  test(
    'MCP full_access update_record on standalone balanceAdjust (type=4): signed delta/time/remark/tags, validation guards, settled/hidden/fixed-deposit locks & *** privacy masking',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      final ledger = LedgerService(db);
      await db
          .into(db.tags)
          .insert(TagsCompanion.insert(tagId: 't-recon', name: '对账'));

      final bankA = await ledger.createAsset(
        commandId: 'mcp-ba-a',
        name: '主储蓄卡',
        initial: Money.parse('1000.00'),
      );
      await ledger.createAsset(
        commandId: 'mcp-ba-b',
        name: '副储蓄卡',
        initial: Money.parse('500.00'),
      );

      final adjId = (await ledger.adjustBalance(
        commandId: 'mcp-ba-init',
        assetId: bankA,
        target: Money.parse('1050.00'), // +50.00
        bookId: 1,
        recordTime: DateTime(2026, 11, 10, 10, 0).millisecondsSinceEpoch,
        remark: '首次平账',
      ))!;

      final expId = await ledger.saveRecord(
        commandId: 'mcp-ba-exp',
        draft: RecordDraft(
          type: RecordType.expense,
          money: Money.parse('30.00'),
          bookId: 1,
          recordTime: DateTime(2026, 11, 11, 12, 0).millisecondsSinceEpoch,
          categoryId: 1,
          assetId: bankA,
          remark: '普通午餐',
        ),
      );

      // Fixed-deposit Mode B1 linked type=4 record
      await FixedDepositService(db).createDeposit(
        commandId: 'mcp-ba-fd',
        draft: FixedDepositDraft(
          targetAssetId: bankA,
          fromAssetId: noRef,
          updateAssetBalance: true,
          principal: Money.parse('2000.00'),
          annualRate: DecimalValue.parse('2.00'),
          periodUnit: DepositPeriodUnit.year,
          periodCount: 1,
          depositDate: DateTime(2026, 11, 12, 9, 0).millisecondsSinceEpoch,
          bookId: 1,
        ),
      );
      final bankARow0 = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(bankA))).getSingle();
      final fdAdjId = decodeFixedDepositList(
        bankARow0.fixedDepositInfo,
      ).single.adjustRecordId!;

      final dispatcher = McpToolDispatcher(db);
      var seq = 0;
      Future<Map<String, Object?>> call(
        Map<String, Object?> args, {
        McpPermissionTier tier = McpPermissionTier.fullAccess,
      }) async {
        final rpc = await dispatcher.dispatchDecoded(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 'ba-${seq++}',
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'update_record',
            'arguments': args,
          },
        }, permissionTier: tier);
        return rpc!['result']! as Map<String, Object?>;
      }

      // 1. readAppend tier cannot call update_record
      final stdRes = await call(<String, Object?>{
        'record_id': adjId,
        'amount': '+100.00',
      }, tier: McpPermissionTier.readAppend);
      expect(stdRes['isError'], isTrue);

      // 2. Positive signed "+150.00" & negative "-40.50" edits + remark-only edit
      final okPos = await call(<String, Object?>{
        'record_id': adjId,
        'type': 'balance_adjust',
        'from_asset': '主储蓄卡',
        'amount': '+150.00',
        'record_time': '2026-11-10 15:30:00',
        'remark': 'MCP上调差额',
        'tags': <String>['对账'],
        'exclude_budget': true,
        'exclude_ex_in': true,
      });
      expect(okPos['isError'], isFalse);
      final posPayload = _decodeToolPayload(okPos);
      expect(posPayload['updated'], isTrue);
      expect(posPayload['money_minor'], '15000');
      expect(posPayload['money_decimal'], '150.00');
      // Balance: 1000 + 150 - 30 + 2000 = 3120.00
      expect(
        (await (db.select(
          db.assets,
        )..where((t) => t.id.equals(bankA))).getSingle()).balanceMinor,
        BigInt.from(312000),
      );

      final okNeg = await call(<String, Object?>{
        'record_id': adjId,
        'amount': '-40.50',
      });
      expect(okNeg['isError'], isFalse);
      final negPayload = _decodeToolPayload(okNeg);
      expect(negPayload['money_minor'], '-4050');
      expect(negPayload['money_decimal'], '-40.50');
      // Balance: 1000 - 40.50 - 30 + 2000 = 2929.50
      expect(
        (await (db.select(
          db.assets,
        )..where((t) => t.id.equals(bankA))).getSingle()).balanceMinor,
        BigInt.from(292950),
      );

      // Remark-only update preserves -40.50
      final okRemarkOnly = await call(<String, Object?>{
        'record_id': adjId,
        'remark': '仅改平账备注',
      });
      expect(okRemarkOnly['isError'], isFalse);
      expect(_decodeToolPayload(okRemarkOnly)['money_minor'], '-4050');

      // 3. Invalid arguments & plan-lock guards
      for (final (label, badArgs) in <(String, Map<String, Object?>)>[
        ('zero amount 0.00', {'record_id': adjId, 'amount': '0.00'}),
        ('zero amount -0.00', {'record_id': adjId, 'amount': '-0.00'}),
        ('amount > max', {'record_id': adjId, 'amount': '-88888888889.00'}),
        ('change type to expense', {'record_id': adjId, 'type': 'expense'}),
        (
          'convert ordinary expense to balance_adjust',
          {'record_id': expId, 'type': 'balance_adjust'},
        ),
        ('switch account via asset', {'record_id': adjId, 'asset': '副储蓄卡'}),
        (
          'switch account via from_asset',
          {'record_id': adjId, 'from_asset': '副储蓄卡'},
        ),
        ('pass category', {'record_id': adjId, 'category': '餐饮'}),
        ('pass to_asset', {'record_id': adjId, 'to_asset': '副储蓄卡'}),
        ('pass target_amount', {'record_id': adjId, 'target_amount': '100.00'}),
        ('pass non-zero discount', {'record_id': adjId, 'discount': '5.00'}),
        ('pass non-zero fee', {'record_id': adjId, 'fee': '1.00'}),
        ('pass fee_from_target', {'record_id': adjId, 'fee_from_target': true}),
        (
          'fixed-deposit linked type=4 locked',
          {'record_id': fdAdjId, 'amount': '2500.00'},
        ),
      ]) {
        final res = await call(badArgs);
        expect(res['isError'], isTrue, reason: label);
      }

      // 4. Settled account blocks amount change, allows non-amount remark edit
      await ledger.setAssetStatus(
        commandId: 'mcp-ba-settle',
        assetId: bankA,
        status: AssetStatus.settled,
      );
      expect(
        (await call(<String, Object?>{
          'record_id': adjId,
          'amount': '100.00',
        }))['isError'],
        isTrue,
      );
      expect(
        (await call(<String, Object?>{
          'record_id': adjId,
          'remark': '已结清仅改备注',
        }))['isError'],
        isFalse,
      );

      // 5. Hidden account blocks all mutations
      await ledger.setAssetStatus(
        commandId: 'mcp-ba-hide',
        assetId: bankA,
        status: AssetStatus.hidden,
      );
      expect(
        (await call(<String, Object?>{
          'record_id': adjId,
          'remark': '隐藏账户偷改',
        }))['isError'],
        isTrue,
      );

      // Restore active & enable hideAssetMoney -> returns '***' masked payload!
      await ledger.setAssetStatus(
        commandId: 'mcp-ba-unhide',
        assetId: bankA,
        status: AssetStatus.active,
      );
      await AppSettingsService(db).saveSettings(
        commandId: 'mcp-ba-mask',
        settings: AppSettings.defaults.copyWith(hideAssetMoney: true),
      );
      final maskedRes = await call(<String, Object?>{
        'record_id': adjId,
        'amount': '+80.00',
      });
      expect(maskedRes['isError'], isFalse);
      final maskedPayload = _decodeToolPayload(maskedRes);
      expect(maskedPayload['money_decimal'], '***');
      expect(maskedPayload['money_minor'], isNull);

      expect((await DataHealthService(db).checkHealth()).isHealthy, isTrue);
    },
  );

  test(
    'MCP query_records masks and filters deposit deduction expense bills linked via loan_info.ded_rid',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);

      final bankId = await ledger.createAsset(
        commandId: 'mcp-dep-bank',
        name: '招商储蓄卡',
        initial: Money.parse('5000.00'),
      );
      final expCat =
          (await (db.select(db.recordCategories)..where(
                    (c) =>
                        c.accountBookId.equals(1) &
                        c.type.equals(RecordType.expense),
                  ))
                  .get())
              .first;
      final tStart = DateTime(2026, 10, 1, 10, 0).millisecondsSinceEpoch;
      final depId = await debtSvc.createDebt(
        commandId: 'mcp-dep-create',
        subType: AssetType.debtLend,
        name: '保密租房押金',
        principal: Money.parse('2000.00'),
        bookId: 1,
        startDate: tStart,
        fundingAssetId: bankId,
        countedInNetWorth: false,
        isDeposit: true,
      );
      final dedId = await debtSvc.settleDeposit(
        commandId: 'mcp-dep-settle',
        debtId: depId,
        refundPrincipal: Money.parse('1800.00'),
        operateDate: tStart + 86400000,
        bookId: 1,
        fundingAssetId: bankId,
        recordDiffAsExpense: true,
        expenseCategoryId: expCat.id,
        remark: '押金水电扣损',
      );

      final dispatcher = McpToolDispatcher(db);
      Future<Map<String, Object?>> callQueryRecords() async {
        final rpc = await dispatcher.dispatchDecoded(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 'dep-get-rec',
          'method': 'tools/call',
          'params': const <String, Object?>{
            'name': 'query_records',
            'arguments': <String, Object?>{'keyword': '押金水电扣损'},
          },
        }, permissionTier: McpPermissionTier.readAppend);
        return rpc!['result']! as Map<String, Object?>;
      }

      // 1. Per-account `***` privacy on deposit `depId` masks `dedId` (`asset_id = -1`) in query_records!
      await db
          .into(db.preferences)
          .insertOnConflictUpdate(
            PreferencesCompanion.insert(
              key: prefKeyAssetListDisplayPrefs,
              value: AssetListDisplayPrefs.defaults
                  .copyWith(hiddenAmountAssetIds: <int>{depId})
                  .encode(),
            ),
          );
      final maskedRes = await callQueryRecords();
      expect(maskedRes['isError'], isFalse);
      final maskedList =
          (_decodeToolPayload(maskedRes)['records'] as List<Object?>)
              .cast<Map<String, Object?>>()
              .where((r) => r['record_id'] == dedId)
              .toList();
      expect(maskedList, hasLength(1));
      expect(maskedList.single['money_decimal'], '***');
      expect(maskedList.single['money_minor'], isNull);

      Future<Map<String, Object?>> callTool(
        String name,
        Map<String, Object?> arguments, {
        McpPermissionTier tier = McpPermissionTier.fullAccess,
      }) async {
        final rpc = await dispatcher.dispatchDecoded(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 'dep-$name',
          'method': 'tools/call',
          'params': <String, Object?>{'name': name, 'arguments': arguments},
        }, permissionTier: tier);
        return rpc!['result']! as Map<String, Object?>;
      }

      // Overflow refund error & valid refund response on `dedId` also mask amounts as `'***'`!
      final overflowRefundRes = await callTool(
        'record_refund',
        <String, Object?>{
          'origin_id': dedId,
          'amount': '999.00',
          'asset': '$bankId',
        },
      );
      expect(overflowRefundRes['isError'], isTrue);
      expect(
        overflowRefundRes.toString().contains('200.00'),
        isFalse,
        reason: 'Overflow error must mask remaining amount of *** deposit',
      );
      expect(overflowRefundRes.toString(), contains('***'));

      final okRefundRes = await callTool('record_refund', <String, Object?>{
        'origin_id': dedId,
        'amount': '50.00',
        'asset': '$bankId',
      });
      expect(okRefundRes['isError'], isFalse);
      final refundPayload = _decodeToolPayload(okRefundRes);
      expect(refundPayload['amount_decimal'], '***');
      expect(refundPayload['amount_minor'], isNull);
      expect(refundPayload['money_hidden'], isTrue);

      // 2. Hiding deposit `depId` (`status = AssetStatus.hidden`) excludes `dedId` from query_records
      //    AND blocks mutating MCP tools (`update_record`, `record_refund`, `delete_record`)!
      await (db.update(db.assets)..where((t) => t.id.equals(depId))).write(
        const AssetsCompanion(status: Value(AssetStatus.hidden)),
      );
      final hiddenRes = await callQueryRecords();
      expect(hiddenRes['isError'], isFalse);
      final hiddenList =
          (_decodeToolPayload(hiddenRes)['records'] as List<Object?>)
              .cast<Map<String, Object?>>()
              .where((r) => r['record_id'] == dedId)
              .toList();
      expect(hiddenList, isEmpty);

      for (final (toolName, toolArgs) in <(String, Map<String, Object?>)>[
        ('update_record', <String, Object?>{'record_id': dedId, 'remark': 'x'}),
        (
          'record_refund',
          <String, Object?>{
            'origin_id': dedId,
            'amount': '10.00',
            'asset': '$bankId',
          },
        ),
        (
          // Exact same payload as `okRefundRes` above within shortDedupWindowMs:
          // MUST invalidate anonymous write cache and block instead of replaying cached success!
          'record_refund',
          <String, Object?>{
            'origin_id': dedId,
            'amount': '50.00',
            'asset': '$bankId',
          },
        ),
        ('delete_record', <String, Object?>{'record_id': dedId}),
      ]) {
        final blockedRes = await callTool(toolName, toolArgs);
        expect(
          blockedRes['isError'],
          isTrue,
          reason: '$toolName must block deduction bill of hidden deposit',
        );
      }

      // 3. Explicit `command_id` written BEFORE deposit was hidden redacts via
      //    `touchesHiddenRecord` (`money_hidden: true`, `'***'`) when replayed AFTER hiding!
      await (db.update(db.assets)..where((t) => t.id.equals(depId))).write(
        const AssetsCompanion(status: Value(AssetStatus.settled)),
      );
      await db
          .into(db.preferences)
          .insertOnConflictUpdate(
            PreferencesCompanion.insert(
              key: prefKeyAssetListDisplayPrefs,
              value: AssetListDisplayPrefs.defaults.encode(),
            ),
          );
      final preHideCmdRes = await callTool('record_refund', <String, Object?>{
        'command_id': 'dep-explicit-idemp-1',
        'origin_id': dedId,
        'amount': '20.00',
        'asset': '$bankId',
      });
      expect(preHideCmdRes['isError'], isFalse);
      expect(_decodeToolPayload(preHideCmdRes)['amount_decimal'], '20.00');

      await (db.update(db.assets)..where((t) => t.id.equals(depId))).write(
        const AssetsCompanion(status: Value(AssetStatus.hidden)),
      );
      final replayedHiddenCmdRes =
          await callTool('record_refund', <String, Object?>{
            'command_id': 'dep-explicit-idemp-1',
            'origin_id': dedId,
            'amount': '20.00',
            'asset': '$bankId',
          });
      expect(replayedHiddenCmdRes['isError'], isFalse);
      final replayedPayload = _decodeToolPayload(replayedHiddenCmdRes);
      expect(replayedPayload['amount_decimal'], '***');
      expect(replayedPayload['amount_minor'], isNull);
      expect(replayedPayload['money_hidden'], isTrue);
    },
  );

  test(
    'MCP list_plans_and_notes, assets catalog, and query_records distinguish 押金 & mask ded_list bills',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final ledger = LedgerService(db);
      final debtSvc = DebtService(db);

      final bankId = await ledger.createAsset(
        commandId: 'mcp-dedlist-bank',
        name: '工商储蓄卡',
        initial: Money.parse('6000.00'),
      );
      final expCat =
          (await (db.select(db.recordCategories)..where(
                    (c) =>
                        c.accountBookId.equals(1) &
                        c.type.equals(RecordType.expense),
                  ))
                  .get())
              .first;
      final tStart = DateTime(2026, 11, 1, 9, 0).millisecondsSinceEpoch;
      final depId = await debtSvc.createDebt(
        commandId: 'mcp-dedlist-dep',
        subType: AssetType.debtLend,
        name: '公寓押金',
        principal: Money.parse('2000.00'),
        bookId: 1,
        startDate: tStart,
        fundingAssetId: bankId,
        isDeposit: true,
      );
      final convRecId = await debtSvc.convertDepositToExpense(
        commandId: 'mcp-dedlist-conv',
        debtId: depId,
        amount: Money.parse('500.00'),
        operateDate: tStart + 3600000,
        bookId: 1,
        expenseCategoryId: expCat.id,
        remark: '押金折旧转支出',
      );

      final dispatcher = McpToolDispatcher(db);
      Future<Map<String, Object?>> callTool(
        String name, [
        Map<String, Object?> args = const <String, Object?>{},
      ]) async {
        final rpc = await dispatcher.dispatchDecoded(<String, Object?>{
          'jsonrpc': '2.0',
          'id': 'mcp-dep-$name',
          'method': 'tools/call',
          'params': <String, Object?>{'name': name, 'arguments': args},
        }, permissionTier: McpPermissionTier.fullAccess);
        return _decodeToolPayload(rpc!['result']! as Map<String, Object?>);
      }

      // 1. Unmasked: list_plans_and_notes reports direction='押金', is_deposit=true, converted_expense_decimal='500.00'
      final plansPlain = await callTool('list_plans_and_notes');
      final debtEntryPlain = (plansPlain['debts'] as List<Object?>)
          .cast<Map<String, Object?>>()
          .singleWhere((d) => d['id'] == depId);
      expect(debtEntryPlain['direction'], '押金');
      expect(debtEntryPlain['is_deposit'], isTrue);
      expect(debtEntryPlain['balance_decimal'], '1500.00');
      expect(debtEntryPlain['converted_expense_decimal'], '500.00');

      final catPlain = await callTool('list_catalog');
      final assetEntryPlain = (catPlain['accounts'] as List<Object?>)
          .cast<Map<String, Object?>>()
          .singleWhere((a) => a['id'] == depId);
      expect(assetEntryPlain['is_deposit'], isTrue);

      // 2. Single-account `***` hide on deposit masks converted_expense_decimal & ded_list bill!
      await db
          .into(db.preferences)
          .insertOnConflictUpdate(
            PreferencesCompanion.insert(
              key: prefKeyAssetListDisplayPrefs,
              value: AssetListDisplayPrefs.defaults
                  .copyWith(hiddenAmountAssetIds: <int>{depId})
                  .encode(),
            ),
          );
      final plansMasked = await callTool('list_plans_and_notes');
      final debtEntryMasked = (plansMasked['debts'] as List<Object?>)
          .cast<Map<String, Object?>>()
          .singleWhere((d) => d['id'] == depId);
      expect(debtEntryMasked['balance_decimal'], '***');
      expect(debtEntryMasked['converted_expense_decimal'], '***');
      expect(debtEntryMasked['converted_expense_minor'], isNull);

      final recsMasked = await callTool('query_records', <String, Object?>{
        'keyword': '押金折旧转支出',
      });
      final convRecMasked = (recsMasked['records'] as List<Object?>)
          .cast<Map<String, Object?>>()
          .singleWhere((r) => r['record_id'] == convRecId);
      expect(convRecMasked['money_decimal'], '***');
      expect(convRecMasked['money_minor'], isNull);

      // 3. Multi-owner deposit deduction reference: even when first deposit is
      // public/active, a second deposit that is `***`-masked or `AssetStatus.hidden`
      // still masks and protects the deduction record!
      final dep2Id = await debtSvc.createDebt(
        commandId: 'mcp-dep-create-2',
        subType: AssetType.debtLend,
        name: '第二笔押金',
        principal: Money.parse('1000.00'),
        bookId: 1,
        startDate: DateTime(2026, 11, 2).millisecondsSinceEpoch,
        fundingAssetId: bankId,
        isDeposit: true,
      );
      final dep2Row = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(dep2Id))).getSingle();
      final dupInfo = LoanInfo.parse(dep2Row.loanInfo).copyWith(
        expenseEntries: [
          DepositExpenseEntry(
            recordId: convRecId,
            amountMinor: BigInt.from(30000),
          ),
        ],
      );
      await (db.update(db.assets)..where((t) => t.id.equals(dep2Id))).write(
        AssetsCompanion(loanInfo: Value(dupInfo.encode())),
      );
      await db
          .into(db.preferences)
          .insertOnConflictUpdate(
            PreferencesCompanion.insert(
              key: prefKeyAssetListDisplayPrefs,
              value: AssetListDisplayPrefs.defaults
                  .copyWith(hiddenAmountAssetIds: <int>{dep2Id})
                  .encode(),
            ),
          );
      final recsMultiMasked = await callTool('query_records', <String, Object?>{
        'keyword': '押金折旧转支出',
      });
      final convMultiMasked = (recsMultiMasked['records'] as List<Object?>)
          .cast<Map<String, Object?>>()
          .singleWhere((r) => r['record_id'] == convRecId);
      expect(convMultiMasked['money_decimal'], '***');
      expect(convMultiMasked['money_minor'], isNull);

      // Mark dep2 as AssetStatus.hidden -> query_records excludes convRecId and delete_record blocks it!
      await (db.update(db.assets)..where((t) => t.id.equals(dep2Id))).write(
        const AssetsCompanion(status: Value(AssetStatus.hidden)),
      );
      final recsAfterHide2 = await callTool('query_records', <String, Object?>{
        'keyword': '押金折旧转支出',
      });
      expect(recsAfterHide2['records'] as List<Object?>, isEmpty);

      final delBlockedResp = await dispatcher.dispatchDecoded(<String, Object?>{
        'jsonrpc': '2.0',
        'id': 99,
        'method': 'tools/call',
        'params': <String, Object?>{
          'name': 'delete_record',
          'arguments': <String, Object?>{'record_id': convRecId},
        },
      }, permissionTier: McpPermissionTier.fullAccess);
      final delBlockedRes = delBlockedResp!['result']! as Map<String, Object?>;
      expect(delBlockedRes['isError'], isTrue);
    },
  );
}

final class _FailBothOnRebindBinding implements McpHttpBinding {
  bool failAllSubsequentBinds = false;

  @override
  bool get isSupported => true;

  @override
  Future<BoundMcpHttpServer> bind({
    required String host,
    required int port,
    required Future<McpHttpResponseData> Function(McpHttpRequestContext request)
    onRequest,
    void Function(String reason)? onDisconnected,
  }) async {
    if (failAllSubsequentBinds) {
      throw const Failure(FailureCode.remoteUnavailable, '目标与回退端口均被占用');
    }
    return _StrictPortServer(host: host, port: port);
  }

  @override
  Future<List<String>> listLocalIpv4Addresses() async => const <String>[];
}

final class _StrictPortServer extends BoundMcpHttpServer {
  _StrictPortServer({required this.host, required int port}) : _port = port;

  @override
  final String host;
  final int _port;
  bool _closed = false;

  @override
  int get port {
    if (_closed) {
      throw const HttpException('HttpServer is not bound to a socket');
    }
    return _port;
  }

  @override
  bool get isClosed => _closed;

  @override
  Future<void> close({bool force = false}) async {
    _closed = true;
  }
}
