import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../core/app_version.dart';
import '../../core/failure.dart';
import '../../domain/rules/app_lock_rules.dart';
import '../../domain/rules/mcp_rules.dart';
import '../db/database.dart';
import '../db/failures.dart';
import 'mcp_http_binding.dart';
import 'mcp_tool_dispatcher.dart';
import 'widget_snapshot_service.dart';

final class _ResponseTooLargeSignal implements Exception {
  const _ResponseTooLargeSignal();
}

final class _BoundedBytesSink extends ByteConversionSinkBase {
  _BoundedBytesSink(this.maxBytes);

  final int maxBytes;
  final BytesBuilder _builder = BytesBuilder(copy: false);
  int _length = 0;

  Uint8List takeBytes() => _builder.takeBytes();

  @override
  void add(List<int> chunk) {
    _length += chunk.length;
    if (_length > maxBytes) {
      throw const _ResponseTooLargeSignal();
    }
    _builder.add(chunk);
  }

  @override
  void addSlice(List<int> chunk, int start, int end, bool isLast) {
    final sliceLen = end - start;
    if (sliceLen > 0) {
      _length += sliceLen;
      if (_length > maxBytes) {
        throw const _ResponseTooLargeSignal();
      }
      _builder.add(chunk.sublist(start, end));
    }
  }

  @override
  void close() {}
}

Uint8List _encodeJsonUtf8Bounded(Object? payload, int maxBytes) {
  final syncSink = _BoundedBytesSink(maxBytes);
  final chunked = JsonUtf8Encoder().startChunkedConversion(syncSink);
  chunked.add(payload);
  chunked.close();
  return syncSink.takeBytes();
}

/// Live runtime telemetry of the embedded Streamable HTTP MCP listener (`docs/modules/mcp-server.md` R1..R3).
final class McpRuntimeStatus {
  const McpRuntimeStatus({
    this.isRunning = false,
    this.boundHost = '127.0.0.1',
    this.port = defaultMcpPort,
    this.lanIps = const <String>[],
    this.requestCount = 0,
    this.lastRequestAtMs,
    this.lastError,
    this.isPlatformSupported = true,
  });

  final bool isRunning;
  final String boundHost;
  final int port;
  final List<String> lanIps;
  final int requestCount;
  final int? lastRequestAtMs;
  final String? lastError;
  final bool isPlatformSupported;

  String get loopbackEndpointUrl => 'http://127.0.0.1:$port/mcp';

  List<String> get lanEndpointUrls => <String>[
    for (final ip in lanIps) 'http://$ip:$port/mcp',
  ];

  String get preferredClientEndpointUrl =>
      (boundHost == '0.0.0.0' && lanIps.isNotEmpty)
      ? 'http://${lanIps.first}:$port/mcp'
      : loopbackEndpointUrl;

  McpRuntimeStatus copyWith({
    bool? isRunning,
    String? boundHost,
    int? port,
    List<String>? lanIps,
    int? requestCount,
    int? lastRequestAtMs,
    String? lastError,
    bool clearError = false,
    bool? isPlatformSupported,
  }) => McpRuntimeStatus(
    isRunning: isRunning ?? this.isRunning,
    boundHost: boundHost ?? this.boundHost,
    port: port ?? this.port,
    lanIps: lanIps ?? this.lanIps,
    requestCount: requestCount ?? this.requestCount,
    lastRequestAtMs: lastRequestAtMs ?? this.lastRequestAtMs,
    lastError: clearError ? null : (lastError ?? this.lastError),
    isPlatformSupported: isPlatformSupported ?? this.isPlatformSupported,
  );
}

/// Manages `McpServerConfig` in `ti_preference`, binds/rebinds/closes the
/// embedded Streamable HTTP listener, enforces App Lock, Host/Origin/Content-Type
/// CSRF & DNS-Rebinding defenses, Bearer auth, and payload limits (`docs/modules/mcp-server.md` R1..R3).
final class McpServerService {
  McpServerService(
    this.db, {
    McpHttpBinding? httpBinding,
    McpToolDispatcher? dispatcher,
    WidgetSnapshotService? widgetSnapshotService,
    this.bindPortOverride,
    FutureOr<bool> Function()? isAppLocked,
    this.maxResponseBodyBytes = maxMcpResponseBodyBytes,
  }) : _binding = httpBinding ?? createMcpHttpBinding(),
       _dispatcher =
           dispatcher ??
           McpToolDispatcher(db, widgetSnapshotService: widgetSnapshotService),
       _isAppLockedCallback = isAppLocked {
    _status = McpRuntimeStatus(isPlatformSupported: _binding.isSupported);
  }

  final AppDatabase db;
  final McpHttpBinding _binding;
  final McpToolDispatcher _dispatcher;
  final FutureOr<bool> Function()? _isAppLockedCallback;

  /// Optional port override (e.g. `0` in tests to bind an OS ephemeral port).
  final int? bindPortOverride;

  /// Maximum serialized UTF-8 JSON-RPC response size (`2 MiB` by default).
  final int maxResponseBodyBytes;

  final StreamController<McpRuntimeStatus> _statusController =
      StreamController<McpRuntimeStatus>.broadcast();

  late McpRuntimeStatus _status;
  McpServerConfig? _activeConfig;
  BoundMcpHttpServer? _server;
  Future<McpServerConfig>? _initConfigFuture;
  Future<void> _lifecycleChain = Future<void>.value();
  bool _disposed = false;

  McpRuntimeStatus get currentStatus => _status;

  bool get isPlatformSupported => _binding.isSupported;

  /// Yields the current [McpRuntimeStatus] immediately and streams subsequent changes.
  Stream<McpRuntimeStatus> watchRuntimeStatus() async* {
    yield _status;
    yield* _statusController.stream;
  }

  void _emitStatus(McpRuntimeStatus next) {
    _status = next;
    if (!_disposed && !_statusController.isClosed) {
      _statusController.add(next);
    }
  }

  Future<bool> _checkIsAppLocked() async {
    final callback = _isAppLockedCallback;
    if (callback != null) {
      try {
        return await callback();
      } catch (_) {
        // Fail-closed whenever App Lock state cannot be verified cleanly.
        return true;
      }
    }
    try {
      final row = await (db.select(
        db.preferences,
      )..where((t) => t.key.equals(appLockPreferenceKey))).getSingleOrNull();
      if (row == null || row.value.trim().isEmpty) {
        return false;
      }
      final cfg = AppLockConfig.parse(row.value);
      return cfg.isConfigured;
    } catch (_) {
      // Fail-closed if app_lock_config row is unreadable/corrupt while present.
      return true;
    }
  }

  /// Loads [McpServerConfig] from `ti_preference` (`mcp_server_config`).
  ///
  /// Automatically persists the initial CSPRNG `authToken` on first read so it
  /// remains stable across app restarts and UI refreshes.
  Future<McpServerConfig> getConfig() {
    final inflight = _initConfigFuture;
    if (inflight != null) return inflight;
    final future = _loadAndEnsurePersisted().whenComplete(() {
      _initConfigFuture = null;
    });
    _initConfigFuture = future;
    return future;
  }

  Future<McpServerConfig> _loadAndEnsurePersisted() => guardDatabase(() async {
    final row = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(prefKeyMcpServerConfig))).getSingleOrNull();
    final (config, needsPersist) = McpServerConfig.decodeWithPersistenceCheck(
      row?.value,
    );
    if (needsPersist) {
      await db
          .into(db.preferences)
          .insertOnConflictUpdate(
            PreferencesCompanion.insert(
              key: prefKeyMcpServerConfig,
              value: config.encode(),
            ),
          );
    }
    _activeConfig = config;
    return config;
  });

  /// Watches [McpServerConfig] reactively from `ti_preference`.
  Stream<McpServerConfig> watchConfig() async* {
    final initial = await getConfig();
    yield initial;
    yield* (db.select(db.preferences)
          ..where((t) => t.key.equals(prefKeyMcpServerConfig)))
        .watchSingleOrNull()
        .map((row) {
          final decoded = McpServerConfig.decode(
            row?.value,
            tokenGenerator: () => initial.authToken,
          );
          _activeConfig = decoded;
          return decoded;
        });
  }

  /// Refreshes detected local IPv4 LAN addresses (with virtual NIC demotion).
  Future<List<String>> refreshLanIps() async {
    final ips = await _binding.listLocalIpv4Addresses();
    _emitStatus(_status.copyWith(lanIps: ips));
    return ips;
  }

  Future<void> _persistConfigInTx(
    McpServerConfig normalized, {
    required String? commandId,
    required String? commandHash,
  }) => guardDatabase(
    () => db.transaction(() async {
      if (commandId != null && commandHash != null) {
        final prev = await (db.select(
          db.writeCommands,
        )..where((t) => t.commandId.equals(commandId))).getSingleOrNull();
        if (prev != null) {
          if (prev.payloadHash != commandHash) {
            throw const Failure(FailureCode.conflict, '同一提交标识的内容发生变化');
          }
          return;
        }
        await db
            .into(db.writeCommands)
            .insert(
              WriteCommandsCompanion.insert(
                commandId: commandId,
                payloadHash: commandHash,
                resultId: prefKeyMcpServerConfig,
                committedAt: db.nowMs(),
              ),
            );
      }

      await db
          .into(db.preferences)
          .insertOnConflictUpdate(
            PreferencesCompanion.insert(
              key: prefKeyMcpServerConfig,
              value: normalized.encode(),
            ),
          );
    }),
  );

  void _onBoundServerDisconnected(BoundMcpHttpServer source, String reason) {
    if (_disposed || !identical(_server, source)) return;
    _server = null;
    _emitStatus(_status.copyWith(isRunning: false, lastError: reason));
  }

  Future<BoundMcpHttpServer> _bindWithDisconnectHook({
    required String host,
    required int port,
  }) async {
    BoundMcpHttpServer? holder;
    final bound = await _binding.bind(
      host: host,
      port: port,
      onRequest: _handleHttpRequest,
      onDisconnected: (reason) {
        final s = holder;
        if (s != null) {
          _onBoundServerDisconnected(s, reason);
        }
      },
    );
    holder = bound;
    if (bound.isClosed) {
      _onBoundServerDisconnected(bound, '本地监听服务已中断');
    }
    return bound;
  }

  /// Saves [config] into `ti_preference` (with optional idempotent [commandId])
  /// and synchronizes the HTTP listener state atomically:
  /// - Idempotent replays short-circuit cleanly without overwriting active config;
  /// - Enabling or changing port/host binds first and rolls back on conflict so
  ///   persisted switch state never splits from listener state and an active
  ///   listener is never killed when a new port is occupied.
  Future<McpServerConfig> saveConfig(
    McpServerConfig config, {
    String? commandId,
  }) {
    config.validate();
    final normalized = config.copyWith();
    String? commandHash;
    if (commandId != null) {
      if (commandId.isEmpty || commandId.length > 128) {
        throw const Failure(FailureCode.validation, '提交标识无效');
      }
      commandHash = sha256
          .convert(
            utf8.encode(jsonEncode(['mcp-save-cfg-v1', normalized.toJson()])),
          )
          .toString();
    }

    return _enqueueLifecycleResult<McpServerConfig>(() async {
      if (commandId != null && commandHash != null) {
        final prev = await guardDatabase(
          () => (db.select(
            db.writeCommands,
          )..where((t) => t.commandId.equals(commandId))).getSingleOrNull(),
        );
        if (prev != null) {
          if (prev.payloadHash != commandHash) {
            throw const Failure(FailureCode.conflict, '同一提交标识的内容发生变化');
          }
          return _activeConfig ?? await _loadAndEnsurePersisted();
        }
      }

      if (_disposed) {
        throw const Failure(FailureCode.validation, 'MCP 服务已销毁');
      }

      final lanIps = (normalized.enabled || normalized.bindLan)
          ? await _binding.listLocalIpv4Addresses()
          : _status.lanIps;

      if (!normalized.enabled) {
        final existing = _server;
        _server = null;
        if (existing != null) {
          await existing.close(force: true);
        }
        await _persistConfigInTx(
          normalized,
          commandId: commandId,
          commandHash: commandHash,
        );
        _activeConfig = normalized;
        _emitStatus(
          _status.copyWith(
            isRunning: false,
            boundHost: normalized.bindAddress,
            port: normalized.port,
            lanIps: lanIps,
            clearError: true,
          ),
        );
        return normalized;
      }

      if (!_binding.isSupported) {
        const msg = '当前运行环境不支持本地 HTTP 监听服务';
        _emitStatus(
          _status.copyWith(isRunning: false, lanIps: lanIps, lastError: msg),
        );
        throw const Failure(FailureCode.unsupportedCapability, msg);
      }

      final targetHost = normalized.bindAddress;
      final desiredPort = bindPortOverride ?? normalized.port;
      final existing = _server;

      // Case 1: Active healthy listener already bound to the target (host, port).
      if (existing != null &&
          !existing.isClosed &&
          existing.host == targetHost &&
          (desiredPort == 0 || existing.port == desiredPort) &&
          await existing.probeAlive()) {
        await _persistConfigInTx(
          normalized,
          commandId: commandId,
          commandHash: commandHash,
        );
        _activeConfig = normalized;
        _emitStatus(
          _status.copyWith(
            isRunning: true,
            boundHost: existing.host,
            port: existing.port,
            lanIps: lanIps,
            clearError: true,
          ),
        );
        return normalized;
      }

      // Case 2: Switching to a different TCP port while an active listener exists.
      // Bind the new port BEFORE closing the old listener so a port conflict
      // leaves the original listener running uninterrupted!
      if (existing != null &&
          !existing.isClosed &&
          desiredPort != 0 &&
          desiredPort != existing.port) {
        final BoundMcpHttpServer nextServer;
        try {
          nextServer = await _bindWithDisconnectHook(
            host: targetHost,
            port: desiredPort,
          );
        } on Failure catch (f) {
          _emitStatus(
            _status.copyWith(
              isRunning: true,
              boundHost: existing.host,
              port: existing.port,
              lanIps: lanIps,
              lastError: f.message,
            ),
          );
          rethrow;
        } catch (_) {
          final msg = '端口 ${normalized.port} 启动失败，已保留原端口 ${existing.port} 运行';
          _emitStatus(
            _status.copyWith(
              isRunning: true,
              boundHost: existing.host,
              port: existing.port,
              lanIps: lanIps,
              lastError: msg,
            ),
          );
          throw Failure(FailureCode.remoteUnavailable, msg);
        }

        try {
          await _persistConfigInTx(
            normalized,
            commandId: commandId,
            commandHash: commandHash,
          );
        } catch (_) {
          await nextServer.close(force: true);
          rethrow;
        }

        _server = nextServer;
        _activeConfig = normalized;
        await existing.close(force: true);
        _emitStatus(
          _status.copyWith(
            isRunning: true,
            boundHost: nextServer.host,
            port: nextServer.port,
            lanIps: lanIps,
            clearError: true,
          ),
        );
        return normalized;
      }

      // Case 3: Either starting from stopped state, or switching bind host
      // (`127.0.0.1` <-> `0.0.0.0`) on the same port (with rollback if occupied).
      String? rollbackHost;
      int? rollbackPort;
      int? previousActualPort;
      if (existing != null) {
        rollbackHost = existing.host;
        previousActualPort = existing.port;
        rollbackPort = bindPortOverride ?? previousActualPort;
        _server = null;
        await existing.close(force: true);
      }

      Future<void> restorePreviousOrStop(String errMsg) async {
        if (rollbackHost != null && rollbackPort != null && !_disposed) {
          try {
            final restored = await _bindWithDisconnectHook(
              host: rollbackHost,
              port: rollbackPort,
            );
            _server = restored;
            _emitStatus(
              _status.copyWith(
                isRunning: true,
                boundHost: restored.host,
                port: restored.port,
                lanIps: lanIps,
                lastError: errMsg,
              ),
            );
            return;
          } catch (_) {
            _emitStatus(
              _status.copyWith(
                isRunning: false,
                boundHost: rollbackHost,
                port: previousActualPort ?? normalized.port,
                lanIps: lanIps,
                lastError: errMsg,
              ),
            );
            return;
          }
        }
        _emitStatus(
          _status.copyWith(
            isRunning: false,
            boundHost: targetHost,
            port: normalized.port,
            lanIps: lanIps,
            lastError: errMsg,
          ),
        );
      }

      final BoundMcpHttpServer bound;
      try {
        bound = await _bindWithDisconnectHook(
          host: targetHost,
          port: desiredPort,
        );
      } catch (err) {
        final errMsg = err is Failure
            ? err.message
            : '端口 ${normalized.port} 启动失败，请尝试更换端口';
        await restorePreviousOrStop(errMsg);
        if (err is Failure) rethrow;
        throw Failure(FailureCode.remoteUnavailable, errMsg);
      }

      if (_disposed) {
        await bound.close(force: true);
        throw const Failure(FailureCode.validation, 'MCP 服务已销毁');
      }

      try {
        await _persistConfigInTx(
          normalized,
          commandId: commandId,
          commandHash: commandHash,
        );
      } catch (err) {
        await bound.close(force: true);
        final errMsg = err is Failure ? err.message : '保存 MCP 服务配置失败';
        await restorePreviousOrStop(errMsg);
        rethrow;
      }

      _server = bound;
      _activeConfig = normalized;
      _emitStatus(
        _status.copyWith(
          isRunning: true,
          boundHost: bound.host,
          port: bound.port,
          lanIps: lanIps,
          clearError: true,
        ),
      );
      return normalized;
    });
  }

  Future<McpServerConfig> setEnabled(bool enabled, {String? commandId}) async {
    final current = await getConfig();
    return saveConfig(current.copyWith(enabled: enabled), commandId: commandId);
  }

  Future<McpServerConfig> setPermissionTier(
    McpPermissionTier tier, {
    String? commandId,
  }) async {
    final current = await getConfig();
    return saveConfig(
      current.copyWith(permissionTier: tier),
      commandId: commandId,
    );
  }

  Future<McpServerConfig> setBindLan(bool bindLan, {String? commandId}) async {
    final current = await getConfig();
    return saveConfig(
      current.copyWith(
        bindLan: bindLan,
        requireAuth: bindLan ? true : current.requireAuth,
      ),
      commandId: commandId,
    );
  }

  Future<McpServerConfig> setPort(int port, {String? commandId}) async {
    validateMcpPort(port);
    final current = await getConfig();
    return saveConfig(current.copyWith(port: port), commandId: commandId);
  }

  Future<McpServerConfig> setRequireAuth(
    bool requireAuth, {
    String? commandId,
  }) async {
    final current = await getConfig();
    if (current.bindLan && !requireAuth) {
      throw const Failure(FailureCode.validation, '开启局域网接入时必须启用访问令牌鉴权');
    }
    return saveConfig(
      current.copyWith(requireAuth: requireAuth),
      commandId: commandId,
    );
  }

  Future<McpServerConfig> regenerateAuthToken({String? commandId}) async {
    final current = await getConfig();
    final nextToken = generateMcpAuthToken();
    return saveConfig(
      current.copyWith(authToken: nextToken),
      commandId: commandId,
    );
  }

  /// Synchronizes the running HTTP server with the config persisted in SQLite,
  /// probing active socket liveness and refreshing LAN IPv4 addresses when enabled.
  Future<void> syncWithStoredConfig() async {
    if (_disposed) return;
    final row = await guardDatabase(
      () => (db.select(
        db.preferences,
      )..where((t) => t.key.equals(prefKeyMcpServerConfig))).getSingleOrNull(),
    );
    if (row == null) {
      await _enqueueLifecycle(() async {
        final existing = _server;
        _server = null;
        if (existing != null) {
          await existing.close(force: true);
        }
        _emitStatus(
          _status.copyWith(
            isRunning: false,
            boundHost: '127.0.0.1',
            port: defaultMcpPort,
            lanIps: const <String>[],
            clearError: true,
          ),
        );
      });
      return;
    }
    final config = await getConfig();
    await _enqueueLifecycle(() => _applyConfigToServer(config));
  }

  /// Called on foreground `resumed` to refresh LAN interface IPs and self-heal
  /// any listener socket reclaimed by mobile OS background suspension.
  Future<void> ensureAliveAndRefreshNetwork() => syncWithStoredConfig();

  /// Stops any active HTTP listener without altering persisted `enabled` flag.
  Future<void> stop() => _enqueueLifecycle(() async {
    final existing = _server;
    _server = null;
    if (existing != null) {
      await existing.close(force: true);
    }
    final cfg = _activeConfig;
    _emitStatus(
      _status.copyWith(
        isRunning: false,
        boundHost: cfg?.bindAddress ?? _status.boundHost,
        port: cfg?.port ?? _status.port,
      ),
    );
  });

  /// Permanently stops the HTTP listener and closes internal streams.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _enqueueLifecycle(() async {
      final existing = _server;
      _server = null;
      if (existing != null) {
        await existing.close(force: true);
      }
    });
    await _statusController.close();
  }

  Future<void> _enqueueLifecycle(Future<void> Function() step) =>
      _enqueueLifecycleResult<void>(step);

  Future<T> _enqueueLifecycleResult<T>(Future<T> Function() step) {
    final prev = _lifecycleChain;
    final completer = Completer<T>();
    final gate = Completer<void>();
    _lifecycleChain = gate.future;
    unawaited(
      prev.then((_) async {
        try {
          completer.complete(await step());
        } catch (e, st) {
          completer.completeError(e, st);
        } finally {
          gate.complete();
        }
      }),
    );
    return completer.future;
  }

  Future<void> _applyConfigToServer(McpServerConfig config) async {
    if (_disposed) return;
    final lanIps = (config.enabled || config.bindLan)
        ? await _binding.listLocalIpv4Addresses()
        : const <String>[];

    if (!config.enabled) {
      final existing = _server;
      _server = null;
      if (existing != null) {
        await existing.close(force: true);
      }
      _emitStatus(
        _status.copyWith(
          isRunning: false,
          boundHost: config.bindAddress,
          port: config.port,
          lanIps: lanIps,
          clearError: true,
        ),
      );
      return;
    }

    if (!_binding.isSupported) {
      _emitStatus(
        _status.copyWith(
          isRunning: false,
          boundHost: config.bindAddress,
          port: config.port,
          lanIps: lanIps,
          lastError: '当前运行环境不支持本地 HTTP 监听服务',
        ),
      );
      return;
    }

    final targetHost = config.bindAddress;
    final desiredPort = bindPortOverride ?? config.port;
    final existing = _server;
    if (existing != null &&
        !existing.isClosed &&
        existing.host == targetHost &&
        (desiredPort == 0 || existing.port == desiredPort) &&
        await existing.probeAlive()) {
      _emitStatus(
        _status.copyWith(
          isRunning: true,
          boundHost: existing.host,
          port: existing.port,
          lanIps: lanIps,
          clearError: true,
        ),
      );
      return;
    }

    if (existing != null) {
      _server = null;
      await existing.close(force: true);
    }

    try {
      final bound = await _bindWithDisconnectHook(
        host: targetHost,
        port: desiredPort,
      );
      if (_disposed) {
        await bound.close(force: true);
        return;
      }
      _server = bound;
      _emitStatus(
        _status.copyWith(
          isRunning: true,
          boundHost: bound.host,
          port: bound.port,
          lanIps: lanIps,
          clearError: true,
        ),
      );
    } on Failure catch (f) {
      _emitStatus(
        _status.copyWith(
          isRunning: false,
          boundHost: targetHost,
          port: config.port,
          lanIps: lanIps,
          lastError: f.message,
        ),
      );
    } catch (_) {
      _emitStatus(
        _status.copyWith(
          isRunning: false,
          boundHost: targetHost,
          port: config.port,
          lanIps: lanIps,
          lastError: '端口 ${config.port} 启动失败，请尝试更换端口',
        ),
      );
    }
  }

  static const Map<String, String> _jsonHeaders = <String, String>{
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'no-store',
  };

  Future<McpHttpResponseData> _handleHttpRequest(
    McpHttpRequestContext req,
  ) async {
    final config = _activeConfig ?? await getConfig();
    final normalizedPath = req.path.length > 1 && req.path.endsWith('/')
        ? req.path.substring(0, req.path.length - 1)
        : req.path;
    final isLanOptionsMcp =
        config.bindLan && normalizedPath == '/mcp' && req.method == 'OPTIONS';

    // 1. LAN (`0.0.0.0`) Zero-Fingerprint Auth Gate:
    // On LAN (except preflight/discovery `OPTIONS /mcp`), enforce Bearer auth
    // FIRST — before `Host`/`Origin` JSON-RPC framing, App Lock, or route
    // dispatch — so unauthenticated LAN scanners always receive a uniform
    // zero-fingerprint `401` without leaking `"jsonrpc"`, `"帐屿"`, `"MCP"`,
    // or the user's screen-lock state.
    if (config.bindLan &&
        !isLanOptionsMcp &&
        !verifyMcpRequestAuth(config: config, headers: req.headers)) {
      return const McpHttpResponseData(
        statusCode: 401,
        headers: <String, String>{
          'content-type': 'application/json; charset=utf-8',
          'cache-control': 'no-store',
          'www-authenticate': 'Bearer',
        },
        body: '{"error":"Unauthorized"}',
        closeConnection: true,
      );
    }

    // 2. DNS Rebinding & Browser Cross-Origin CSRF Defense (`Host` + `Origin`).
    if (!verifyMcpHostHeader(config: config, headers: req.headers)) {
      return McpHttpResponseData(
        statusCode: 403,
        headers: _jsonHeaders,
        body: jsonEncode(
          buildJsonRpcError(
            id: null,
            code: JsonRpcErrorCode.invalidRequest,
            message: 'Forbidden: invalid or untrusted Host header',
          ),
        ),
        closeConnection: true,
      );
    }

    if (!verifyMcpOriginHeader(config: config, headers: req.headers)) {
      return McpHttpResponseData(
        statusCode: 403,
        headers: _jsonHeaders,
        body: jsonEncode(
          buildJsonRpcError(
            id: null,
            code: JsonRpcErrorCode.invalidRequest,
            message:
                'Forbidden: cross-origin or browser requests are not permitted',
          ),
        ),
        closeConnection: true,
      );
    }

    if (isLanOptionsMcp) {
      return const McpHttpResponseData(
        statusCode: 204,
        headers: <String, String>{
          'allow': 'POST, DELETE, OPTIONS',
          'cache-control': 'no-store',
        },
      );
    }

    // 3. Hard App Lock Gate: reject ALL authenticated LAN requests and ALL
    // loopback (`127.0.0.1`, including `/health`) requests whenever App Lock
    // is cold-start locked, background-locked, or fail-closed on config error.
    if (await _checkIsAppLocked()) {
      return McpHttpResponseData(
        statusCode: 423,
        headers: _jsonHeaders,
        body: jsonEncode(
          buildJsonRpcError(
            id: null,
            code: JsonRpcErrorCode.appLocked,
            message: '应用安全锁已锁定，请先在帐屿内解锁后再访问 MCP 服务',
          ),
        ),
        closeConnection: true,
      );
    }

    // 4. `/health`: authenticated minimal probe on LAN (`0.0.0.0`),
    // standard probe on local loopback (`127.0.0.1`).
    if (normalizedPath == '/health') {
      if (req.method != 'GET') {
        return const McpHttpResponseData(
          statusCode: 405,
          headers: <String, String>{
            'allow': 'GET',
            'content-type': 'application/json; charset=utf-8',
            'cache-control': 'no-store',
          },
          body: '{"error":"Method Not Allowed"}',
          closeConnection: true,
        );
      }
      if (config.bindLan) {
        return const McpHttpResponseData(
          statusCode: 200,
          headers: _jsonHeaders,
          body: '{"status":"ok"}',
        );
      }
      return McpHttpResponseData(
        statusCode: 200,
        headers: _jsonHeaders,
        body: jsonEncode(<String, Object>{
          'status': 'ok',
          'service': 'tallyisle-mcp',
          'version': appVersionName,
        }),
      );
    }

    if (normalizedPath != '/mcp') {
      return McpHttpResponseData(
        statusCode: 404,
        headers: _jsonHeaders,
        body: jsonEncode(<String, Object>{'error': 'Not Found'}),
        closeConnection: true,
      );
    }

    if (req.method == 'OPTIONS') {
      return const McpHttpResponseData(
        statusCode: 204,
        headers: <String, String>{
          'allow': 'POST, DELETE, OPTIONS',
          'cache-control': 'no-store',
        },
      );
    }

    if (!config.bindLan &&
        !verifyMcpRequestAuth(config: config, headers: req.headers)) {
      return McpHttpResponseData(
        statusCode: 401,
        headers: <String, String>{
          ..._jsonHeaders,
          'www-authenticate': 'Bearer realm="tallyisle-mcp"',
        },
        body: jsonEncode(
          buildJsonRpcError(
            id: null,
            code: JsonRpcErrorCode.unauthorized,
            message: 'Unauthorized: valid Bearer token required',
          ),
        ),
        closeConnection: true,
      );
    }

    if (req.method == 'GET') {
      return McpHttpResponseData(
        statusCode: 405,
        headers: <String, String>{
          ..._jsonHeaders,
          'allow': 'POST, DELETE, OPTIONS',
        },
        body: jsonEncode(
          buildJsonRpcError(
            id: null,
            code: JsonRpcErrorCode.invalidRequest,
            message:
                'Method Not Allowed: stateless Streamable HTTP endpoint accepts POST /mcp',
          ),
        ),
        closeConnection: true,
      );
    }

    if (req.method == 'DELETE') {
      return McpHttpResponseData(
        statusCode: 200,
        headers: _jsonHeaders,
        body: jsonEncode(<String, Object>{'terminated': true}),
      );
    }

    if (req.method != 'POST') {
      return McpHttpResponseData(
        statusCode: 405,
        headers: <String, String>{
          ..._jsonHeaders,
          'allow': 'POST, DELETE, OPTIONS',
        },
        body: jsonEncode(<String, Object>{'error': 'Method Not Allowed'}),
        closeConnection: true,
      );
    }

    if (!verifyMcpJsonContentType(req.headers)) {
      return McpHttpResponseData(
        statusCode: 415,
        headers: _jsonHeaders,
        body: jsonEncode(
          buildJsonRpcError(
            id: null,
            code: JsonRpcErrorCode.invalidRequest,
            message:
                'Unsupported Media Type: Content-Type must be application/json',
          ),
        ),
        closeConnection: true,
      );
    }

    if (!verifyMcpProtocolVersionHeader(req.headers)) {
      return McpHttpResponseData(
        statusCode: 400,
        headers: _jsonHeaders,
        body: jsonEncode(
          buildJsonRpcError(
            id: null,
            code: JsonRpcErrorCode.invalidRequest,
            message: 'Unsupported MCP-Protocol-Version header',
          ),
        ),
        closeConnection: true,
      );
    }

    final Uint8List bodyBytes;
    try {
      bodyBytes = await req.readBodyWithLimit(maxMcpRequestBodyBytes);
    } on McpPayloadTooLargeException {
      return McpHttpResponseData(
        statusCode: 413,
        headers: _jsonHeaders,
        body: jsonEncode(
          buildJsonRpcError(
            id: null,
            code: JsonRpcErrorCode.invalidRequest,
            message: 'Payload Too Large: maximum body size is 1 MiB',
          ),
        ),
        closeConnection: true,
      );
    }

    final String rawBody;
    try {
      rawBody = utf8.decode(bodyBytes);
    } on FormatException {
      return McpHttpResponseData(
        statusCode: 400,
        headers: _jsonHeaders,
        body: jsonEncode(
          buildJsonRpcError(
            id: null,
            code: JsonRpcErrorCode.parseError,
            message: 'Parse error: invalid UTF-8 payload',
          ),
        ),
        closeConnection: true,
      );
    }

    final now = db.nowMs();
    _emitStatus(
      _status.copyWith(
        requestCount: _status.requestCount + 1,
        lastRequestAtMs: now,
      ),
    );

    final responsePayload = await _dispatcher.dispatchRawJson(
      rawBody,
      permissionTier: config.permissionTier,
      maxResponseBytes: maxResponseBodyBytes,
    );
    if (responsePayload == null) {
      return const McpHttpResponseData(
        statusCode: 202,
        headers: <String, String>{'cache-control': 'no-store'},
      );
    }

    try {
      final encodedBytes = _encodeJsonUtf8Bounded(
        responsePayload,
        maxResponseBodyBytes,
      );
      return McpHttpResponseData(
        statusCode: 200,
        headers: _jsonHeaders,
        bodyBytes: encodedBytes,
      );
    } on _ResponseTooLargeSignal {
      final reqId = responsePayload is Map ? responsePayload['id'] : null;
      return McpHttpResponseData(
        statusCode: 200,
        headers: _jsonHeaders,
        body: jsonEncode(
          buildJsonRpcError(
            id: reqId,
            code: JsonRpcErrorCode.responseTooLarge,
            message: '响应数据超出安全体积上限，请缩小筛选范围或调小分页条数',
          ),
        ),
      );
    }
  }
}
