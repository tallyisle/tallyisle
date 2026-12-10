import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../core/failure.dart';
import '../../domain/rules/mcp_rules.dart';
import 'mcp_http_binding.dart';

final class _IoBoundMcpHttpServer extends BoundMcpHttpServer {
  _IoBoundMcpHttpServer({
    required HttpServer primary,
    HttpServer? companionV6,
    required this.host,
    required void Function(HttpRequest request) onHttpRequest,
    this.onDisconnected,
  }) : _primary = primary,
       _companionV6 = companionV6 {
    _primarySub = _primary.listen(
      onHttpRequest,
      onError: _handleUnexpectedStreamDrop,
      onDone: _handleUnexpectedDone,
    );
    if (_companionV6 != null) {
      _companionSub = _companionV6.listen(
        onHttpRequest,
        onError: _handleUnexpectedStreamDrop,
        onDone: _handleUnexpectedDone,
      );
    }
  }

  final HttpServer _primary;
  final HttpServer? _companionV6;
  final void Function(String reason)? onDisconnected;
  late final StreamSubscription<HttpRequest> _primarySub;
  StreamSubscription<HttpRequest>? _companionSub;
  bool _closedByCaller = false;
  bool _disconnected = false;

  @override
  final String host;

  @override
  int get port => _primary.port;

  @override
  bool get isClosed => _closedByCaller || _disconnected;

  void _handleUnexpectedStreamDrop(Object error, [StackTrace? _]) {
    if (_closedByCaller || _disconnected) return;
    _disconnected = true;
    unawaited(_closeSilently(force: true));
    onDisconnected?.call('本地监听连接异常中断，请检查网络状态或重新启动');
  }

  void _handleUnexpectedDone() {
    if (_closedByCaller || _disconnected) return;
    _disconnected = true;
    unawaited(_closeSilently(force: true));
    onDisconnected?.call('本地监听服务已挂起或关闭');
  }

  @override
  Future<bool> probeAlive() async {
    if (_closedByCaller || _disconnected) return false;
    final int targetPort;
    try {
      targetPort = _primary.port;
      if (targetPort <= 0) return false;
    } catch (_) {
      _handleUnexpectedDone();
      return false;
    }
    Socket? probe;
    Socket? probeV6;
    try {
      probe = await Socket.connect(
        InternetAddress.loopbackIPv4,
        targetPort,
        timeout: const Duration(milliseconds: 250),
      );
      if (_companionV6 != null) {
        probeV6 = await Socket.connect(
          InternetAddress.loopbackIPv6,
          targetPort,
          timeout: const Duration(milliseconds: 250),
        );
      }
      return true;
    } catch (_) {
      _handleUnexpectedDone();
      return false;
    } finally {
      probe?.destroy();
      probeV6?.destroy();
    }
  }

  Future<void> _closeSilently({bool force = false}) async {
    try {
      await _primarySub.cancel();
    } catch (_) {}
    try {
      await _companionSub?.cancel();
    } catch (_) {}
    try {
      await _primary.close(force: force);
    } catch (_) {}
    try {
      await _companionV6?.close(force: force);
    } catch (_) {}
  }

  @override
  Future<void> close({bool force = false}) async {
    _closedByCaller = true;
    await _closeSilently(force: force);
  }
}

final class _IoMcpHttpBinding implements McpHttpBinding {
  const _IoMcpHttpBinding({this.readBodyTimeout = const Duration(seconds: 15)});

  final Duration readBodyTimeout;

  @override
  bool get isSupported => true;

  static Future<bool> _isIpv6LoopbackSupported() async {
    HttpServer? probe;
    try {
      probe = await HttpServer.bind(
        InternetAddress.loopbackIPv6,
        0,
        v6Only: true,
      );
      return true;
    } catch (_) {
      return false;
    } finally {
      try {
        await probe?.close(force: true);
      } catch (_) {}
    }
  }

  static void _configureServer(HttpServer server) {
    server.autoCompress = false;
    server.idleTimeout = const Duration(seconds: 15);
  }

  @override
  Future<BoundMcpHttpServer> bind({
    required String host,
    required int port,
    required Future<McpHttpResponseData> Function(McpHttpRequestContext request)
    onRequest,
    void Function(String reason)? onDisconnected,
  }) async {
    if (host == '0.0.0.0') {
      HttpServer? dualStack;
      if (await _isIpv6LoopbackSupported()) {
        try {
          dualStack = await HttpServer.bind(
            InternetAddress.anyIPv6,
            port,
            v6Only: false,
          );
        } on SocketException catch (e) {
          throw Failure(
            FailureCode.remoteUnavailable,
            '端口 $port 绑定失败（可能已被其他程序占用）：${e.message}',
          );
        }
      }
      if (dualStack == null) {
        try {
          dualStack = await HttpServer.bind('0.0.0.0', port);
        } on SocketException catch (e) {
          throw Failure(
            FailureCode.remoteUnavailable,
            '端口 $port 绑定失败（可能已被其他程序占用）：${e.message}',
          );
        }
      }
      _configureServer(dualStack);
      return _IoBoundMcpHttpServer(
        primary: dualStack,
        host: host,
        onDisconnected: onDisconnected,
        onHttpRequest: (HttpRequest req) =>
            unawaited(_handleHttpRequest(req, onRequest)),
      );
    }

    final HttpServer v4Server;
    try {
      v4Server = await HttpServer.bind(host, port);
    } on SocketException catch (e) {
      throw Failure(
        FailureCode.remoteUnavailable,
        '端口 $port 绑定失败（可能已被其他程序占用）：${e.message}',
      );
    }
    _configureServer(v4Server);

    HttpServer? companionV6;
    if (host == '127.0.0.1') {
      try {
        companionV6 = await HttpServer.bind(
          InternetAddress.loopbackIPv6,
          v4Server.port,
          v6Only: true,
        );
        _configureServer(companionV6);
      } on SocketException catch (e) {
        if (port != 0 && await _isIpv6LoopbackSupported()) {
          await v4Server.close(force: true);
          throw Failure(
            FailureCode.remoteUnavailable,
            '端口 $port 的本地回环地址已被其他程序占用：${e.message}',
          );
        }
      }
    }

    return _IoBoundMcpHttpServer(
      primary: v4Server,
      companionV6: companionV6,
      host: host,
      onDisconnected: onDisconnected,
      onHttpRequest: (HttpRequest req) =>
          unawaited(_handleHttpRequest(req, onRequest)),
    );
  }

  Future<void> _handleHttpRequest(
    HttpRequest request,
    Future<McpHttpResponseData> Function(McpHttpRequestContext request)
    onRequest,
  ) async {
    final methodUpper = request.method.toUpperCase();
    final hasRequestBody =
        request.contentLength > 0 ||
        request.headers.chunkedTransferEncoding ||
        (request.contentLength < 0 &&
            methodUpper != 'GET' &&
            methodUpper != 'HEAD' &&
            methodUpper != 'OPTIONS' &&
            methodUpper != 'DELETE');
    var bodyFullyConsumed = !hasRequestBody;
    StreamSubscription<List<int>>? activeBodySub;
    Timer? bodyTimeoutTimer;
    try {
      final headers = <String, String>{};
      request.headers.forEach((name, values) {
        if (values.isNotEmpty) {
          headers[name.toLowerCase()] = values.join(', ');
        }
      });

      Future<Uint8List> readWithLimit(int maxBytes) {
        final declaredLen = request.contentLength;
        if (declaredLen > maxBytes) {
          return Future<Uint8List>.error(McpPayloadTooLargeException(maxBytes));
        }
        final completer = Completer<Uint8List>();
        final builder = BytesBuilder(copy: false);
        var total = 0;

        bodyTimeoutTimer = Timer(readBodyTimeout, () {
          if (!completer.isCompleted) {
            // Pause without cancelling yet so dart:io does not destroy the
            // underlying socket before we flush the 408 response!
            activeBodySub?.pause();
            completer.completeError(const McpReadBodyTimeoutException());
          }
        });

        activeBodySub = request.listen(
          (chunk) {
            if (completer.isCompleted) return;
            total += chunk.length;
            if (total > maxBytes) {
              activeBodySub?.pause();
              bodyTimeoutTimer?.cancel();
              completer.completeError(McpPayloadTooLargeException(maxBytes));
              return;
            }
            builder.add(chunk);
          },
          onError: (Object err, StackTrace st) {
            bodyTimeoutTimer?.cancel();
            if (!completer.isCompleted) {
              completer.completeError(err, st);
            }
          },
          onDone: () {
            bodyTimeoutTimer?.cancel();
            bodyFullyConsumed = true;
            if (!completer.isCompleted) {
              completer.complete(builder.takeBytes());
            }
          },
          cancelOnError: false,
        );

        return completer.future;
      }

      final ctx = McpHttpRequestContext(
        method: request.method.toUpperCase(),
        path: request.uri.path,
        headers: headers,
        readBodyWithLimit: readWithLimit,
      );

      McpHttpResponseData responseData;
      try {
        responseData = await onRequest(ctx);
      } on McpReadBodyTimeoutException {
        responseData = const McpHttpResponseData(
          statusCode: HttpStatus.requestTimeout,
          headers: <String, String>{
            'content-type': 'application/json; charset=utf-8',
            'cache-control': 'no-store',
          },
          body:
              '{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Request Timeout: body read timed out"}}',
          closeConnection: true,
        );
      } finally {
        bodyTimeoutTimer?.cancel();
      }

      final res = request.response..statusCode = responseData.statusCode;
      final mustCloseConn =
          !bodyFullyConsumed ||
          responseData.closeConnection ||
          responseData.statusCode >= 400;
      if (mustCloseConn) {
        res.persistentConnection = false;
      }
      for (final entry in responseData.headers.entries) {
        res.headers.set(entry.key, entry.value);
      }
      final Uint8List payloadBytes;
      if (responseData.bodyBytes != null) {
        payloadBytes = responseData.bodyBytes!;
      } else if (responseData.body != null && responseData.body!.isNotEmpty) {
        payloadBytes = Uint8List.fromList(utf8.encode(responseData.body!));
      } else {
        payloadBytes = Uint8List(0);
      }
      res.contentLength = payloadBytes.length;

      if (!bodyFullyConsumed) {
        final socket = await res.detachSocket(writeHeaders: true);
        StreamSubscription<List<int>>? drainSub;
        Timer? killTimer;
        if (activeBodySub == null) {
          var drainedBytes = 0;
          try {
            drainSub = socket.listen(
              (chunk) {
                drainedBytes += chunk.length;
                if (drainedBytes > maxMcpRequestBodyBytes * 2) {
                  killTimer?.cancel();
                  unawaited(drainSub?.cancel());
                  socket.destroy();
                }
              },
              onError: (_) {
                killTimer?.cancel();
              },
              onDone: () {
                killTimer?.cancel();
              },
              cancelOnError: false,
            );
          } catch (_) {}
        }
        if (payloadBytes.isNotEmpty) {
          socket.add(payloadBytes);
        }
        await socket.flush();
        await socket.close();
        try {
          await activeBodySub?.cancel();
        } catch (_) {}
        killTimer = Timer(const Duration(milliseconds: 200), () {
          unawaited(drainSub?.cancel());
          socket.destroy();
        });
        if (drainSub == null) {
          unawaited(
            socket.done
                .whenComplete(killTimer.cancel)
                .catchError((Object _) {}),
          );
        }
      } else {
        if (payloadBytes.isNotEmpty) {
          res.add(payloadBytes);
        }
        await res.close();
      }
    } on StackOverflowError {
      bodyTimeoutTimer?.cancel();
      try {
        await activeBodySub?.cancel();
      } catch (_) {}
      try {
        final errBytes = utf8.encode(
          jsonEncode(
            buildJsonRpcError(
              id: null,
              code: JsonRpcErrorCode.invalidRequest,
              message: 'Invalid Request: JSON nesting depth exceeds limit',
            ),
          ),
        );
        request.response
          ..persistentConnection = false
          ..statusCode = HttpStatus.badRequest
          ..headers.contentType = ContentType.json
          ..headers.set(HttpHeaders.connectionHeader, 'close')
          ..contentLength = errBytes.length
          ..add(errBytes);
        await request.response.close();
      } catch (_) {}
    } catch (_) {
      bodyTimeoutTimer?.cancel();
      try {
        await activeBodySub?.cancel();
      } catch (_) {}
      try {
        request.response
          ..persistentConnection = false
          ..statusCode = HttpStatus.internalServerError
          ..contentLength = 0;
        final socket = await request.response.detachSocket(writeHeaders: true);
        await socket.flush();
        await socket.close();
        final killTimer = Timer(
          const Duration(milliseconds: 200),
          socket.destroy,
        );
        unawaited(
          socket.done.whenComplete(killTimer.cancel).catchError((Object _) {}),
        );
      } catch (_) {}
    }
  }

  @override
  Future<List<String>> listLocalIpv4Addresses() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
        includeLinkLocal: false,
      );
      final candidates = <({String interfaceName, String ip})>[];
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (addr.isLoopback || addr.isLinkLocal) continue;
          candidates.add((interfaceName: iface.name, ip: addr.address));
        }
      }
      return rankAndSortLanInterfaces(candidates);
    } catch (_) {
      return const <String>[];
    }
  }
}

McpHttpBinding createPlatformMcpHttpBinding({
  Duration readBodyTimeout = const Duration(seconds: 15),
}) => _IoMcpHttpBinding(readBodyTimeout: readBodyTimeout);
