import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/domain/rules/mcp_rules.dart';

void main() {
  group(
    'McpPermissionTier & McpServerConfig (docs/modules/mcp-server.md R1..R3)',
    () {
      test('exposes canonical preference key and permission tier matrix', () {
        expect(prefKeyMcpServerConfig, 'mcp_server_config');
        expect(McpPermissionTier.readOnly.wireName, 'read_only');
        expect(McpPermissionTier.readOnly.label, '仅只读');
        expect(McpPermissionTier.readAppend.wireName, 'read_append');
        expect(McpPermissionTier.readAppend.label, '查询 + 新增');
        expect(McpPermissionTier.fullAccess.wireName, 'full_access');
        expect(McpPermissionTier.fullAccess.label, '完整读写');

        expect(McpPermissionTier.readOnly.allows(McpToolTier.read), isTrue);
        expect(McpPermissionTier.readOnly.allows(McpToolTier.append), isFalse);
        expect(McpPermissionTier.readOnly.allows(McpToolTier.full), isFalse);

        expect(McpPermissionTier.readAppend.allows(McpToolTier.read), isTrue);
        expect(McpPermissionTier.readAppend.allows(McpToolTier.append), isTrue);
        expect(McpPermissionTier.readAppend.allows(McpToolTier.full), isFalse);

        expect(McpPermissionTier.fullAccess.allows(McpToolTier.read), isTrue);
        expect(McpPermissionTier.fullAccess.allows(McpToolTier.append), isTrue);
        expect(McpPermissionTier.fullAccess.allows(McpToolTier.full), isTrue);

        expect(
          McpPermissionTier.fromWire('unknown_value'),
          McpPermissionTier.readAppend,
        );
        expect(
          McpPermissionTier.fromWire('FULL_ACCESS'),
          McpPermissionTier.fullAccess,
        );
      });

      test(
        'default config is disabled, loopback-only, auth-enabled, 64-hex token',
        () {
          final cfg = McpServerConfig();
          expect(cfg.enabled, isFalse);
          expect(cfg.port, 39179);
          expect(cfg.bindLan, isFalse);
          expect(cfg.bindAddress, '127.0.0.1');
          expect(cfg.requireAuth, isTrue);
          expect(cfg.effectiveRequireAuth, isTrue);
          expect(cfg.permissionTier, McpPermissionTier.readAppend);
          expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(cfg.authToken), isTrue);
        },
      );

      test('enforces requireAuth == true whenever bindLan == true', () {
        final direct = McpServerConfig(bindLan: true, requireAuth: false);
        expect(direct.bindAddress, '0.0.0.0');
        expect(direct.requireAuth, isTrue);
        expect(direct.effectiveRequireAuth, isTrue);

        final copied = McpServerConfig(
          bindLan: false,
          requireAuth: false,
        ).copyWith(bindLan: true);
        expect(copied.requireAuth, isTrue);

        final fromJson = McpServerConfig.fromJson(const <String, Object?>{
          'bind_lan': true,
          'require_auth': false,
          'port': 40123,
        });
        expect(fromJson.bindLan, isTrue);
        expect(fromJson.requireAuth, isTrue);
        expect(fromJson.port, 40123);
      });

      test('validates TCP port boundaries (1024..65535)', () {
        expect(isValidMcpPort(1023), isFalse);
        expect(isValidMcpPort(1024), isTrue);
        expect(isValidMcpPort(39179), isTrue);
        expect(isValidMcpPort(65535), isTrue);
        expect(isValidMcpPort(65536), isFalse);

        expect(() => validateMcpPort(80), throwsA(isA<Failure>()));
        expect(() => parseAndValidateMcpPort('abc'), throwsA(isA<Failure>()));
        expect(parseAndValidateMcpPort(' 39179 '), 39179);
      });

      test(
        'JSON round-trip and decodeWithPersistenceCheck preserve token stability',
        () {
          final deterministicToken = generateMcpAuthToken(Random(42));
          expect(deterministicToken, hasLength(64));

          final (
            fresh,
            needsPersistFresh,
          ) = McpServerConfig.decodeWithPersistenceCheck(
            null,
            tokenGenerator: () => deterministicToken,
          );
          expect(needsPersistFresh, isTrue);
          expect(fresh.authToken, deterministicToken);

          final encoded = fresh
              .copyWith(
                enabled: true,
                port: 45000,
                permissionTier: McpPermissionTier.readOnly,
              )
              .encode();
          final (reloaded, needsPersistReloaded) =
              McpServerConfig.decodeWithPersistenceCheck(encoded);
          expect(needsPersistReloaded, isFalse);
          expect(reloaded.enabled, isTrue);
          expect(reloaded.port, 45000);
          expect(reloaded.authToken, deterministicToken);
          expect(reloaded.permissionTier, McpPermissionTier.readOnly);
        },
      );
    },
  );

  group('Token Security, Multi-Client Config Formats & NIC Ranking', () {
    test(
      'constantTimeTokenEquals handles matching, mismatching, and length diffs',
      () {
        const token =
            '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
        expect(constantTimeTokenEquals(token, token), isTrue);
        expect(
          constantTimeTokenEquals(
            token,
            '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdee',
          ),
          isFalse,
        );
        expect(constantTimeTokenEquals(token, 'short'), isFalse);
        expect(constantTimeTokenEquals('', ''), isFalse);
      },
    );

    test(
      'extractMcpAuthToken supports Authorization Bearer and X-MCP-Token',
      () {
        expect(
          extractMcpAuthToken(const <String, String>{
            'Authorization': 'Bearer secret-token-123',
          }),
          'secret-token-123',
        );
        expect(
          extractMcpAuthToken(const <String, String>{
            'authorization': 'bearer   another_token  ',
          }),
          'another_token',
        );
        expect(
          extractMcpAuthToken(const <String, String>{
            'X-MCP-Token': 'header-fallback-token',
          }),
          'header-fallback-token',
        );
        expect(
          extractMcpAuthToken(const <String, String>{
            'Authorization': 'Basic dXNlcjpwYXNz',
          }),
          isNull,
        );
      },
    );

    test(
      'buildMcpClientConfigJson supports http, streamableHttp, and streamable-http formats',
      () {
        final defaultHttp =
            jsonDecode(
                  buildMcpClientConfigJson(
                    endpointUrl: 'http://127.0.0.1:39179/mcp',
                    bearerToken: 'tok_abc123',
                  ),
                )
                as Map<String, Object?>;
        final tallyHttp =
            (defaultHttp['mcpServers']! as Map<String, Object?>)['tallyisle']!
                as Map<String, Object?>;
        expect(tallyHttp['type'], 'http');
        expect(tallyHttp['url'], 'http://127.0.0.1:39179/mcp');
        expect(tallyHttp['headers'], <String, Object?>{
          'Authorization': 'Bearer tok_abc123',
        });

        final camel =
            jsonDecode(
                  buildMcpClientConfigJson(
                    endpointUrl: 'http://192.168.1.88:39179/mcp',
                    bearerToken: 'tok_abc123',
                    format: McpClientConfigFormat.streamableHttp,
                  ),
                )
                as Map<String, Object?>;
        final tallyCamel =
            (camel['mcpServers']! as Map<String, Object?>)['tallyisle']!
                as Map<String, Object?>;
        expect(tallyCamel['type'], 'streamableHttp');

        final hyphen =
            jsonDecode(
                  buildMcpClientConfigJson(
                    endpointUrl: 'http://127.0.0.1:39179/mcp',
                    format: McpClientConfigFormat.streamableHttpHyphen,
                  ),
                )
                as Map<String, Object?>;
        final tallyHyphen =
            (hyphen['mcpServers']! as Map<String, Object?>)['tallyisle']!
                as Map<String, Object?>;
        expect(tallyHyphen['type'], 'streamable-http');
        expect(tallyHyphen.containsKey('headers'), isFalse);
      },
    );

    test(
      'rankAndSortLanInterfaces prioritizes physical Wi-Fi/Ethernet and demotes VirtualBox/WSL/Docker/TUN/CGNAT',
      () {
        final sorted = rankAndSortLanInterfaces(
          const <({String interfaceName, String ip})>[
            (interfaceName: 'lo', ip: '127.0.0.1'),
            (interfaceName: 'eth1', ip: '169.254.10.5'),
            (interfaceName: 'VirtualBox Host-Only Network', ip: '192.168.56.1'),
            (interfaceName: 'vEthernet (WSL)', ip: '172.24.16.1'),
            (interfaceName: 'docker0', ip: '172.17.0.1'),
            (interfaceName: 'utun3', ip: '198.18.0.1'),
            (interfaceName: 'tailscale0', ip: '100.101.2.3'),
            (interfaceName: 'rmnet_data0', ip: '10.45.1.9'),
            (interfaceName: 'wlan0', ip: '192.168.1.88'),
            (interfaceName: 'en0', ip: '10.0.1.25'),
            (interfaceName: 'wlan0', ip: '192.168.1.88'), // duplicate
          ],
        );

        expect(sorted.take(2).toList(), <String>['192.168.1.88', '10.0.1.25']);
        expect(sorted.contains('127.0.0.1'), isFalse);
        expect(sorted.contains('169.254.10.5'), isFalse);
        // Cellular comes after physical LAN, and virtual/tunnel NICs come last.
        expect(
          sorted.indexOf('10.45.1.9'),
          greaterThan(sorted.indexOf('10.0.1.25')),
        );
        for (final virtualIp in const <String>[
          '192.168.56.1',
          '172.24.16.1',
          '172.17.0.1',
          '198.18.0.1',
          '100.101.2.3',
        ]) {
          expect(
            sorted.indexOf(virtualIp),
            greaterThan(sorted.indexOf('10.45.1.9')),
            reason: '$virtualIp must be ranked below physical/cellular NICs',
          );
        }
      },
    );
  });

  group('HTTP Host / Origin / Content-Type / Protocol-Version Defenses', () {
    test(
      'verifyMcpHostHeader blocks DNS Rebinding in loopback and LAN modes',
      () {
        final loopbackCfg = McpServerConfig(bindLan: false);
        expect(
          verifyMcpHostHeader(
            config: loopbackCfg,
            headers: const <String, String>{'host': '127.0.0.1:39179'},
          ),
          isTrue,
        );
        expect(
          verifyMcpHostHeader(
            config: loopbackCfg,
            headers: const <String, String>{'host': 'localhost:39179'},
          ),
          isTrue,
        );
        expect(
          verifyMcpHostHeader(
            config: loopbackCfg,
            headers: const <String, String>{'host': '[::1]:39179'},
          ),
          isTrue,
        );
        expect(
          verifyMcpHostHeader(
            config: loopbackCfg,
            headers: const <String, String>{'host': '[0:0:0:0:0:0:0:1]:39179'},
          ),
          isTrue,
        );
        expect(
          verifyMcpHostHeader(
            config: loopbackCfg,
            headers: const <String, String>{'host': '[::ffff:127.0.0.1]:39179'},
          ),
          isTrue,
        );
        expect(
          verifyMcpHostHeader(
            config: loopbackCfg,
            headers: const <String, String>{'host': '127.0.0.2:39179'},
          ),
          isTrue,
        );
        expect(
          verifyMcpHostHeader(
            config: loopbackCfg,
            headers: const <String, String>{
              'host': '[::ffff:192.168.1.88]:39179',
            },
          ),
          isFalse,
        );
        expect(
          verifyMcpHostHeader(
            config: loopbackCfg,
            headers: const <String, String>{
              'host': 'rebind.attacker.evil:39179',
            },
          ),
          isFalse,
        );
        expect(
          verifyMcpHostHeader(
            config: loopbackCfg,
            headers: const <String, String>{'host': '127.0.0.1.nip.io:39179'},
          ),
          isFalse,
        );
        expect(
          verifyMcpHostHeader(
            config: loopbackCfg,
            headers: const <String, String>{'host': '192.168.1.88:39179'},
          ),
          isFalse,
        );
        expect(
          verifyMcpHostHeader(
            config: loopbackCfg,
            headers: const <String, String>{},
          ),
          isFalse,
        );

        final lanCfg = McpServerConfig(bindLan: true);
        expect(
          verifyMcpHostHeader(
            config: lanCfg,
            headers: const <String, String>{'host': '192.168.1.88:39179'},
          ),
          isTrue,
        );
        expect(
          verifyMcpHostHeader(
            config: lanCfg,
            headers: const <String, String>{'host': 'macbook.local:39179'},
          ),
          isTrue,
        );
        expect(
          verifyMcpHostHeader(
            config: lanCfg,
            headers: const <String, String>{
              'host': '[::ffff:192.168.1.88]:39179',
            },
          ),
          isTrue,
        );
        expect(
          verifyMcpHostHeader(
            config: lanCfg,
            headers: const <String, String>{'host': '[fe80::1%en0]:39179'},
          ),
          isTrue,
        );
        expect(
          verifyMcpHostHeader(
            config: lanCfg,
            headers: const <String, String>{'host': '[fe80::1%25wlan0]:39179'},
          ),
          isTrue,
        );
        expect(
          verifyMcpHostHeader(
            config: lanCfg,
            headers: const <String, String>{
              'host': '[not:valid:ipv6:::bad]:39179',
            },
          ),
          isFalse,
        );
        expect(
          verifyMcpHostHeader(
            config: lanCfg,
            headers: const <String, String>{'host': 'evil.example.com:39179'},
          ),
          isFalse,
        );
      },
    );

    test(
      'verifyMcpOriginHeader blocks browser CSRF, Origin:null, and unauthenticated localhost web origins',
      () {
        final authedLoopback = McpServerConfig(
          bindLan: false,
          requireAuth: true,
        );
        final unauthedLoopback = McpServerConfig(
          bindLan: false,
          requireAuth: false,
        );

        // Native CLI / desktop MCP clients omit Origin -> allowed.
        expect(
          verifyMcpOriginHeader(
            config: authedLoopback,
            headers: const <String, String>{},
          ),
          isTrue,
        );
        expect(
          verifyMcpOriginHeader(
            config: unauthedLoopback,
            headers: const <String, String>{},
          ),
          isTrue,
        );

        // Browser cross-site fetch or malicious web origin -> blocked.
        expect(
          verifyMcpOriginHeader(
            config: authedLoopback,
            headers: const <String, String>{'sec-fetch-site': 'cross-site'},
          ),
          isFalse,
        );
        expect(
          verifyMcpOriginHeader(
            config: authedLoopback,
            headers: const <String, String>{'origin': 'https://evil.example'},
          ),
          isFalse,
        );
        expect(
          verifyMcpOriginHeader(
            config: authedLoopback,
            headers: const <String, String>{'origin': 'null'},
          ),
          isFalse,
        );

        // Unauthenticated loopback mode rejects ALL browser Origin and Sec-Fetch-Site headers!
        expect(
          verifyMcpOriginHeader(
            config: unauthedLoopback,
            headers: const <String, String>{'origin': 'http://localhost:3000'},
          ),
          isFalse,
        );
        expect(
          verifyMcpOriginHeader(
            config: unauthedLoopback,
            headers: const <String, String>{'sec-fetch-site': 'same-site'},
          ),
          isFalse,
        );

        // Authenticated loopback allows local inspector / desktop webview origins.
        expect(
          verifyMcpOriginHeader(
            config: authedLoopback,
            headers: const <String, String>{'origin': 'http://127.0.0.1:6274'},
          ),
          isTrue,
        );
        expect(
          verifyMcpOriginHeader(
            config: authedLoopback,
            headers: const <String, String>{'origin': 'vscode-webview://12345'},
          ),
          isTrue,
        );
      },
    );

    test(
      'verifyMcpJsonContentType and verifyMcpProtocolVersionHeader enforce strict media type & version headers',
      () {
        expect(
          verifyMcpJsonContentType(const <String, String>{
            'content-type': 'application/json',
          }),
          isTrue,
        );
        expect(
          verifyMcpJsonContentType(const <String, String>{
            'Content-Type': 'application/json; charset=utf-8',
          }),
          isTrue,
        );
        expect(
          verifyMcpJsonContentType(const <String, String>{
            'content-type': 'text/plain',
          }),
          isFalse,
        );
        expect(
          verifyMcpJsonContentType(const <String, String>{
            'content-type': 'application/x-www-form-urlencoded',
          }),
          isFalse,
        );
        expect(
          verifyMcpJsonContentType(const <String, String>{
            'content-type': 'application/json; charset=utf-8, text/plain',
          }),
          isFalse,
        );
        expect(verifyMcpJsonContentType(const <String, String>{}), isFalse);

        expect(
          verifyMcpProtocolVersionHeader(const <String, String>{}),
          isTrue,
        );
        expect(
          verifyMcpProtocolVersionHeader(const <String, String>{
            'mcp-protocol-version': '2025-06-18',
          }),
          isTrue,
        );
        expect(
          verifyMcpProtocolVersionHeader(const <String, String>{
            'mcp-protocol-version': '2025-06-18, 1999-01-01',
          }),
          isFalse,
        );
        expect(
          verifyMcpProtocolVersionHeader(const <String, String>{
            'mcp-protocol-version': '1999-01-01',
          }),
          isFalse,
        );
      },
    );
  });

  group('Poison-Pill Text, Delimiter, Color, Calendar & JSON-RPC Validation', () {
    test(
      'validateMcpSafeText, category/tag delimiters, hex colors, timestamps, and strict calendar dates',
      () {
        expect(
          validateMcpSafeText('  正常备注  ', fieldName: 'remark', maxLength: 50),
          '正常备注',
        );
        // Reject null byte, ESC control char, and Unicode Bidi override
        for (final bad in const <String>[
          'abc\x00def',
          'abc\x1Bdef',
          'abc\u202Edef',
          'abc\u2066def',
        ]) {
          expect(
            () => validateMcpSafeText(bad, fieldName: 'remark', maxLength: 50),
            throwsA(isA<Failure>()),
          );
        }
        // Reject newlines when allowNewlines == false, allow when true
        expect(
          () => validateMcpSafeText(
            'line1\nline2',
            fieldName: 'title',
            maxLength: 50,
          ),
          throwsA(isA<Failure>()),
        );
        expect(
          validateMcpSafeText(
            'line1\nline2',
            fieldName: 'content',
            maxLength: 50,
            allowNewlines: true,
          ),
          'line1\nline2',
        );

        // Category & tag delimiter guards
        for (final badCat in const <String>[
          '餐饮>外卖',
          '餐饮/外卖',
          '餐饮／外卖',
          '餐饮-外卖',
        ]) {
          expect(
            () => validateMcpCategoryName(badCat),
            throwsA(isA<Failure>()),
          );
        }
        expect(validateMcpCategoryName('工作日午餐'), '工作日午餐');

        for (final badTag in const <String>['出差,报销', '出差，报销']) {
          expect(() => validateMcpTagName(badTag), throwsA(isA<Failure>()));
        }
        expect(validateMcpTagName('年度旅行'), '年度旅行');

        expect(validateMcpHexColor('1e88e5'), '#1E88E5');
        expect(validateMcpHexColor('#FF1E88E5'), '#FF1E88E5');
        expect(() => validateMcpHexColor('#GGGGGG'), throwsA(isA<Failure>()));

        // Epoch ms & non-existent calendar dates
        expect(() => validateMcpEpochMs(-1), throwsA(isA<Failure>()));
        expect(
          () => validateMcpEpochMs(9000000000000000),
          throwsA(isA<Failure>()),
        );
        expect(
          () => buildStrictLocalDateTime(year: 2026, month: 2, day: 30),
          throwsA(isA<Failure>()),
        );
        expect(
          () => buildStrictLocalDateTime(year: 2025, month: 2, day: 29),
          throwsA(isA<Failure>()),
        );
        expect(buildStrictLocalDateTime(year: 2024, month: 2, day: 29).day, 29);

        // Canonical JSON sorting for deterministic idempotency hashing
        final a = jsonEncode(
          canonicalizeMcpJsonValue(<String, Object?>{
            'b': 2,
            'a': <String, Object?>{'z': true, 'x': 1},
          }),
        );
        final b = jsonEncode(
          canonicalizeMcpJsonValue(<String, Object?>{
            'a': <String, Object?>{'x': 1, 'z': true},
            'b': 2,
          }),
        );
        expect(a, equals(b));
      },
    );

    test('negotiateMcpProtocolVersion echoes supported versions', () {
      expect(negotiateMcpProtocolVersion('2025-06-18'), '2025-06-18');
      expect(negotiateMcpProtocolVersion('2025-03-26'), '2025-03-26');
      expect(negotiateMcpProtocolVersion('2024-11-05'), '2024-11-05');
      expect(negotiateMcpProtocolVersion('1999-01-01'), '2025-03-26');
      expect(negotiateMcpProtocolVersion(null), '2025-03-26');
    });

    test(
      'validateJsonRpcObject accepts valid requests & notifications, drops malformed notifications, and rejects malformed requests',
      () {
        final okReq = validateJsonRpcObject(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'tools/list',
        });
        expect(okReq.isValid, isTrue);
        expect(okReq.request!.isNotification, isFalse);
        expect(okReq.request!.id, 1);

        final okNotif = validateJsonRpcObject(const <String, Object?>{
          'jsonrpc': '2.0',
          'method': 'notifications/initialized',
        });
        expect(okNotif.isValid, isTrue);
        expect(okNotif.request!.isNotification, isTrue);

        // Malformed notification (no id, array params) -> silently dropped per JSON-RPC 2.0 §4.1
        final badNotif = validateJsonRpcObject(const <String, Object?>{
          'jsonrpc': '2.0',
          'method': 'notifications/initialized',
          'params': <Object>[1, 2],
        });
        expect(badNotif.isValid, isFalse);
        expect(badNotif.droppedNotification, isTrue);
        expect(badNotif.errorResponse, isNull);

        final badVersion = validateJsonRpcObject(const <String, Object?>{
          'jsonrpc': '1.0',
          'id': 'a',
          'method': 'ping',
        });
        expect(badVersion.isValid, isFalse);
        expect(
          (badVersion.errorResponse!['error']! as Map)['code'],
          JsonRpcErrorCode.invalidRequest,
        );

        final arrayParams = validateJsonRpcObject(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 2,
          'method': 'tools/call',
          'params': <Object>[1, 2],
        });
        expect(arrayParams.isValid, isFalse);
        expect(
          (arrayParams.errorResponse!['error']! as Map)['code'],
          JsonRpcErrorCode.invalidParams,
        );
      },
    );
  });
}
