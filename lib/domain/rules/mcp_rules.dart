import 'dart:convert';
import 'dart:math';

import '../../core/failure.dart';

/// `ti_preference` key storing serialized [McpServerConfig] JSON (`docs/modules/mcp-server.md` R1..R3).
const String prefKeyMcpServerConfig = 'mcp_server_config';

/// Default localhost port for TallyIsle's embedded Streamable HTTP MCP server.
const int defaultMcpPort = 39179;

/// Minimum allowed non-privileged TCP port for user configuration.
const int minMcpPort = 1024;

/// Maximum allowed TCP port.
const int maxMcpPort = 65535;

/// Hard upper bound (`1 MiB`) on incoming HTTP request bodies (`HTTP 413`).
const int maxMcpRequestBodyBytes = 1024 * 1024;

/// Hard upper bound (`2 MiB`) on outgoing serialized JSON-RPC HTTP response bodies.
const int maxMcpResponseBodyBytes = 2 * 1024 * 1024;

/// Maximum number of JSON-RPC items permitted in a single batch array.
const int maxMcpBatchSize = 20;

/// Short deduplication window (`3000 ms`) for identical write calls that omit `command_id`.
const int defaultMcpShortDedupWindowMs = 3000;

/// Minimum accepted MCP timestamp (`1970-01-01T00:00:00.000Z`).
const int minMcpTimestampMs = 0;

/// Maximum accepted MCP timestamp (`2200-12-31T23:59:59.999Z`).
const int maxMcpTimestampMs = 7289654399999;

/// Hard Dart `DateTime` epoch millisecond ceiling (`±8,640,000,000,000,000`).
const int maxDartDateTimeEpochMs = 8640000000000000;

/// Supported MCP Streamable HTTP protocol versions (newest first).
const List<String> supportedMcpProtocolVersions = <String>[
  '2025-06-18',
  '2025-03-26',
  '2024-11-05',
];

/// Default negotiated MCP protocol version when client sends an unknown version.
const String defaultMcpProtocolVersion = '2025-03-26';

/// Capability tier required by an individual MCP tool.
enum McpToolTier {
  /// Read-only query tools (available in all permission tiers).
  read,

  /// Non-destructive append/create tools (`readAppend` and `fullAccess`).
  append,

  /// Mutating/destructive tools (`fullAccess` only).
  full,
}

/// User-selectable permission boundary for external AI Agents (`docs/modules/mcp-server.md` R1..R3).
enum McpPermissionTier {
  readOnly('read_only', '仅只读'),
  readAppend('read_append', '查询 + 新增'),
  fullAccess('full_access', '完整读写');

  const McpPermissionTier(this.wireName, this.label);

  final String wireName;
  final String label;

  String get key => wireName;

  String get description => switch (this) {
    McpPermissionTier.readOnly => '仅开放账本、账户、流水、预算与统计只读查询，拦截全部写入与删改工具。',
    McpPermissionTier.readAppend =>
      '开放只读查询及新建账单、待确认账单、便签、心愿、分类/标签，禁止修改或删除已有数据。',
    McpPermissionTier.fullAccess => '开放全部查询、新增、改单、退款、报销、预算配置与删单能力，请仅授权可信智能体。',
  };

  bool get canAppend =>
      this == McpPermissionTier.readAppend ||
      this == McpPermissionTier.fullAccess;

  bool get canFullMutate => this == McpPermissionTier.fullAccess;

  bool allows(McpToolTier toolTier) => switch (toolTier) {
    McpToolTier.read => true,
    McpToolTier.append => canAppend,
    McpToolTier.full => canFullMutate,
  };

  static McpPermissionTier fromWire(Object? raw) {
    if (raw is String) {
      final normalized = raw.trim().toLowerCase();
      for (final tier in values) {
        if (tier.wireName == normalized ||
            tier.name.toLowerCase() == normalized) {
          return tier;
        }
      }
    }
    return McpPermissionTier.readAppend;
  }
}

/// Minimum required [McpPermissionTier] for a [McpToolTier].
McpPermissionTier minimumTierForTool(McpToolTier toolTier) =>
    switch (toolTier) {
      McpToolTier.read => McpPermissionTier.readOnly,
      McpToolTier.append => McpPermissionTier.readAppend,
      McpToolTier.full => McpPermissionTier.fullAccess,
    };

/// Generates a 64-character lowercase hex Bearer token (256-bit entropy) using
/// `Random.secure()` CSPRNG.
String generateMcpAuthToken([Random? random]) {
  final rng = random ?? Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < 32; i++) {
    final byte = rng.nextInt(256);
    buffer.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// Returns `true` when [port] is a valid non-privileged TCP port (`1024..65535`).
bool isValidMcpPort(int port) => port >= minMcpPort && port <= maxMcpPort;

/// Validates [port] (`1024..65535`), throwing a validation [Failure] otherwise.
int validateMcpPort(int port) {
  if (!isValidMcpPort(port)) {
    throw const Failure(FailureCode.validation, '端口号须在 1024 到 65535 之间');
  }
  return port;
}

/// Validates a human-readable port input string (`1024..65535`).
int parseAndValidateMcpPort(String raw) {
  final parsed = int.tryParse(raw.trim());
  if (parsed == null) {
    throw const Failure(FailureCode.validation, '请输入 1024 至 65535 之间的整数端口号');
  }
  return validateMcpPort(parsed);
}

bool _isValidStoredToken(String? raw) {
  if (raw == null) return false;
  final trimmed = raw.trim();
  if (trimmed.length < 32 || trimmed.length > 256) return false;
  for (final unit in trimmed.codeUnits) {
    if (unit <= 32 || unit >= 127) return false;
  }
  return true;
}

/// Persistent configuration for TallyIsle's embedded MCP server (`docs/modules/mcp-server.md` R1..R3).
///
/// Stored exclusively as JSON in `ti_preference` (`key = 'mcp_server_config'`)
/// with ZERO database DDL changes.
final class McpServerConfig {
  McpServerConfig({
    this.enabled = false,
    this.port = defaultMcpPort,
    this.bindLan = false,
    bool requireAuth = true,
    String? authToken,
    this.permissionTier = McpPermissionTier.readAppend,
  }) : requireAuth = bindLan || requireAuth,
       authToken = _isValidStoredToken(authToken)
           ? authToken!.trim()
           : generateMcpAuthToken();

  final bool enabled;
  final int port;
  final bool bindLan;

  /// Whether Bearer token authentication is required.
  /// Always coerced to `true` whenever [bindLan] is `true`.
  final bool requireAuth;

  /// 64-character hex secret token generated via CSPRNG.
  final String authToken;

  /// Active tool exposure & execution boundary.
  final McpPermissionTier permissionTier;

  /// Effective bind address: `'0.0.0.0'` when [bindLan] is enabled, otherwise
  /// loopback `'127.0.0.1'`.
  String get bindAddress => bindLan ? '0.0.0.0' : '127.0.0.1';

  /// Effective auth gate: always `true` when [bindLan] is `true`.
  bool get effectiveRequireAuth => bindLan || requireAuth;

  /// Validates configuration invariants before persisting.
  void validate() {
    validateMcpPort(port);
    if (!_isValidStoredToken(authToken)) {
      throw const Failure(FailureCode.validation, 'MCP 访问令牌长度或格式无效');
    }
  }

  McpServerConfig copyWith({
    bool? enabled,
    int? port,
    bool? bindLan,
    bool? requireAuth,
    String? authToken,
    McpPermissionTier? permissionTier,
  }) {
    final nextBindLan = bindLan ?? this.bindLan;
    final nextRequireAuth = nextBindLan
        ? true
        : (requireAuth ?? this.requireAuth);
    return McpServerConfig(
      enabled: enabled ?? this.enabled,
      port: port ?? this.port,
      bindLan: nextBindLan,
      requireAuth: nextRequireAuth,
      authToken: authToken ?? this.authToken,
      permissionTier: permissionTier ?? this.permissionTier,
    );
  }

  Map<String, Object> toJson() => <String, Object>{
    'version': 1,
    'enabled': enabled,
    'port': port,
    'bind_lan': bindLan,
    'require_auth': effectiveRequireAuth,
    'auth_token': authToken,
    'permission_tier': permissionTier.wireName,
  };

  String encode() => jsonEncode(toJson());

  factory McpServerConfig.fromJson(
    Map<String, Object?> json, {
    String Function()? tokenGenerator,
  }) {
    final enabled = json['enabled'] == true;
    final rawPort = switch (json['port']) {
      final int p => p,
      final num n => n.toInt(),
      final String s => int.tryParse(s.trim()),
      _ => null,
    };
    final port = (rawPort != null && isValidMcpPort(rawPort))
        ? rawPort
        : defaultMcpPort;
    final bindLan = (json['bind_lan'] ?? json['bindLan']) == true;
    final rawRequireAuth = json['require_auth'] ?? json['requireAuth'];
    final requireAuth = bindLan
        ? true
        : (rawRequireAuth is bool ? rawRequireAuth : true);
    final rawToken = (json['auth_token'] ?? json['authToken']) as String?;
    final token = _isValidStoredToken(rawToken)
        ? rawToken!.trim()
        : (tokenGenerator != null ? tokenGenerator() : generateMcpAuthToken());
    final tier = McpPermissionTier.fromWire(
      json['permission_tier'] ?? json['permissionTier'],
    );
    return McpServerConfig(
      enabled: enabled,
      port: port,
      bindLan: bindLan,
      requireAuth: requireAuth,
      authToken: token,
      permissionTier: tier,
    );
  }

  /// Decodes stored JSON from `ti_preference`, returning a valid default config
  /// when [raw] is null, empty, or malformed.
  ///
  /// Also reports via `(config, needsPersist)` in [decodeWithPersistenceCheck]
  /// whether `ti_preference` was missing/corrupt or lacked a valid token.
  static McpServerConfig decode(
    String? raw, {
    String Function()? tokenGenerator,
  }) => decodeWithPersistenceCheck(raw, tokenGenerator: tokenGenerator).$1;

  static (McpServerConfig, bool) decodeWithPersistenceCheck(
    String? raw, {
    String Function()? tokenGenerator,
  }) {
    if (raw == null || raw.trim().isEmpty) {
      return (
        McpServerConfig(
          authToken: tokenGenerator != null
              ? tokenGenerator()
              : generateMcpAuthToken(),
        ),
        true,
      );
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return (
          McpServerConfig(
            authToken: tokenGenerator != null
                ? tokenGenerator()
                : generateMcpAuthToken(),
          ),
          true,
        );
      }
      final map = <String, Object?>{
        for (final e in decoded.entries) '${e.key}': e.value,
      };
      final rawToken = (map['auth_token'] ?? map['authToken']) as String?;
      final hadValidToken = _isValidStoredToken(rawToken);
      final cfg = McpServerConfig.fromJson(map, tokenGenerator: tokenGenerator);
      return (cfg, !hadValidToken);
    } on FormatException {
      return (
        McpServerConfig(
          authToken: tokenGenerator != null
              ? tokenGenerator()
              : generateMcpAuthToken(),
        ),
        true,
      );
    }
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is McpServerConfig &&
          other.enabled == enabled &&
          other.port == port &&
          other.bindLan == bindLan &&
          other.requireAuth == requireAuth &&
          other.authToken == authToken &&
          other.permissionTier == permissionTier);

  @override
  int get hashCode => Object.hash(
    enabled,
    port,
    bindLan,
    requireAuth,
    authToken,
    permissionTier,
  );
}

/// Constant-time UTF-8 byte comparison to prevent timing side-channel leaks
/// when verifying Bearer tokens over LAN.
bool constantTimeTokenEquals(String expected, String provided) {
  final a = utf8.encode(expected);
  final b = utf8.encode(provided);
  if (a.isEmpty) return false;
  var diff = a.length ^ b.length;
  final maxLen = a.length > b.length ? a.length : b.length;
  for (var i = 0; i < maxLen; i++) {
    final byteA = i < a.length ? a[i] : 0;
    final byteB = i < b.length ? b[i] : 0;
    diff |= byteA ^ byteB;
  }
  return diff == 0;
}

/// Case-insensitive HTTP request header lookup.
String? lookupMcpHeader(Map<String, String> headers, String targetLower) {
  final direct = headers[targetLower];
  if (direct != null) return direct;
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == targetLower) {
      return entry.value;
    }
  }
  return null;
}

/// Extracts a Bearer token from HTTP request headers (case-insensitive).
///
/// Accepts either:
/// - `Authorization: Bearer <token>`
/// - `X-MCP-Token: <token>`
String? extractMcpAuthToken(Map<String, String> headers) {
  final auth = lookupMcpHeader(headers, 'authorization')?.trim();
  if (auth != null && auth.isNotEmpty) {
    final match = RegExp(
      r'^bearer\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(auth);
    if (match != null) {
      final token = match.group(1)!.trim();
      if (token.isNotEmpty) return token;
    }
  }

  final fallback = lookupMcpHeader(headers, 'x-mcp-token')?.trim();
  if (fallback != null && fallback.isNotEmpty) {
    return fallback;
  }
  return null;
}

/// Verifies incoming HTTP headers against [config]'s auth settings.
bool verifyMcpRequestAuth({
  required McpServerConfig config,
  required Map<String, String> headers,
}) {
  if (!config.effectiveRequireAuth) return true;
  final provided = extractMcpAuthToken(headers);
  if (provided == null || provided.isEmpty) return false;
  return constantTimeTokenEquals(config.authToken, provided);
}

bool _isValidIpv4Literal(String host) {
  final parts = host.split('.');
  if (parts.length != 4) return false;
  for (final part in parts) {
    if (part.isEmpty || part.length > 3) return false;
    final n = int.tryParse(part);
    if (n == null || n < 0 || n > 255) return false;
    if (part.length > 1 && part.startsWith('0')) return false;
  }
  return true;
}

List<int>? _tryParseIpv6WithOptionalZone(String rawInner) {
  var addrPart = rawInner;
  final pctIdx = rawInner.indexOf('%');
  if (pctIdx != -1) {
    addrPart = rawInner.substring(0, pctIdx);
    var zonePart = rawInner.substring(pctIdx + 1);
    if (zonePart.startsWith('25')) {
      zonePart = zonePart.substring(2);
    }
    if (zonePart.isEmpty || !RegExp(r'^[0-9a-zA-Z._~-]+$').hasMatch(zonePart)) {
      return null;
    }
  }
  if (addrPart.isEmpty || !addrPart.contains(':')) return null;
  try {
    return Uri.parseIPv6Address(addrPart);
  } on FormatException {
    return null;
  }
}

bool _isIpv6LoopbackBytes(List<int> b) {
  if (b.length != 16) return false;
  var first10Zero = true;
  for (var i = 0; i < 10; i++) {
    if (b[i] != 0) {
      first10Zero = false;
      break;
    }
  }
  if (!first10Zero) return false;
  // Pure IPv6 loopback `::1` (`0:0:0:0:0:0:0:1`)
  if (b[10] == 0 &&
      b[11] == 0 &&
      b[12] == 0 &&
      b[13] == 0 &&
      b[14] == 0 &&
      b[15] == 1) {
    return true;
  }
  // IPv4-mapped IPv6 loopback `::ffff:127.x.y.z`
  if (b[10] == 0xff && b[11] == 0xff && b[12] == 127) {
    return true;
  }
  return false;
}

bool _isLoopbackHostName(String hostLower) {
  if (hostLower == 'localhost') return true;
  if (_isValidIpv4Literal(hostLower)) {
    return hostLower.startsWith('127.');
  }
  final v6Candidate =
      hostLower.startsWith('[') &&
          hostLower.endsWith(']') &&
          hostLower.length > 2
      ? hostLower.substring(1, hostLower.length - 1)
      : hostLower;
  final v6Bytes = _tryParseIpv6WithOptionalZone(v6Candidate);
  return v6Bytes != null && _isIpv6LoopbackBytes(v6Bytes);
}

(String, int?)? _parseHostHeaderAuthority(String rawHost) {
  final trimmed = rawHost.trim();
  if (trimmed.isEmpty || trimmed.contains('/') || trimmed.contains('@')) {
    return null;
  }
  if (trimmed.startsWith('[')) {
    final closeBracket = trimmed.indexOf(']');
    if (closeBracket <= 1) return null;
    final ipv6Host = trimmed.substring(0, closeBracket + 1).toLowerCase();
    final inner = ipv6Host.substring(1, ipv6Host.length - 1);
    if (_tryParseIpv6WithOptionalZone(inner) == null) {
      return null;
    }
    if (closeBracket == trimmed.length - 1) {
      return (ipv6Host, null);
    }
    if (trimmed[closeBracket + 1] != ':') return null;
    final portStr = trimmed.substring(closeBracket + 2);
    final port = int.tryParse(portStr);
    if (port == null || port < 1 || port > maxMcpPort) return null;
    return (ipv6Host, port);
  }

  final colonIdx = trimmed.indexOf(':');
  if (colonIdx == -1) {
    return (trimmed.toLowerCase(), null);
  }
  if (trimmed.indexOf(':', colonIdx + 1) != -1) {
    // Unbracketed IPv6 in Host header is invalid HTTP/1.1 syntax.
    return null;
  }
  final hostPart = trimmed.substring(0, colonIdx).toLowerCase();
  final portStr = trimmed.substring(colonIdx + 1);
  if (hostPart.isEmpty) return null;
  final port = int.tryParse(portStr);
  if (port == null || port < 1 || port > maxMcpPort) return null;
  return (hostPart, port);
}

/// Validates HTTP `Host` header to block DNS Rebinding attacks.
///
/// - Loopback mode (`bindLan == false`): strictly requires `127.0.0.0/8`,
///   `localhost`, or IPv6 loopback (`[::1]` / `[::ffff:127.x.y.z]`).
/// - LAN mode (`bindLan == true`): accepts loopback, literal IPv4/IPv6
///   addresses (including link-local `%zone`), or single-label `.local` mDNS
///   names; blocks multi-label public DNS domain names (`evil.example.com`,
///   `127.0.0.1.nip.io`, etc.).
bool verifyMcpHostHeader({
  required McpServerConfig config,
  required Map<String, String> headers,
}) {
  final rawHost = lookupMcpHeader(headers, 'host');
  if (rawHost == null) return false;
  // Reject comma-joined duplicate Host headers.
  if (rawHost.contains(',')) return false;
  final parsed = _parseHostHeaderAuthority(rawHost);
  if (parsed == null) return false;
  final (hostLower, _) = parsed;
  if (_isLoopbackHostName(hostLower)) return true;
  if (!config.bindLan) return false;
  if (_isValidIpv4Literal(hostLower)) return true;
  if (hostLower.startsWith('[') && hostLower.endsWith(']')) return true;
  if (RegExp(
    r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.local)?$',
  ).hasMatch(hostLower)) {
    return true;
  }
  return false;
}

/// Validates HTTP `Origin` and `Sec-Fetch-Site` headers to prevent browser
/// cross-site CSRF & localhost data exfiltration.
///
/// Native CLI / desktop MCP clients do not send `Origin` and pass cleanly.
/// Browser requests carrying cross-site `Origin`, `Origin: null`, or any web
/// `Origin` while `effectiveRequireAuth == false` are rejected.
bool verifyMcpOriginHeader({
  required McpServerConfig config,
  required Map<String, String> headers,
}) {
  final secFetchSite = lookupMcpHeader(
    headers,
    'sec-fetch-site',
  )?.trim().toLowerCase();
  if (secFetchSite == 'cross-site') {
    return false;
  }
  if (!config.effectiveRequireAuth &&
      secFetchSite != null &&
      secFetchSite.isNotEmpty) {
    return false;
  }

  final rawOrigin = lookupMcpHeader(headers, 'origin')?.trim();
  if (rawOrigin == null || rawOrigin.isEmpty) {
    return true;
  }
  if (rawOrigin.toLowerCase() == 'null' || rawOrigin.contains(',')) {
    return false;
  }

  // In unauthenticated loopback mode (`requireAuth == false`), block ALL
  // browser-originated requests so untrusted web tabs or local dev servers
  // cannot read or mutate ledger data without a Bearer token.
  if (!config.effectiveRequireAuth) {
    return false;
  }

  final uri = Uri.tryParse(rawOrigin);
  if (uri == null || uri.scheme.isEmpty) return false;
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'vscode-webview' || scheme == 'app' || scheme == 'tauri') {
    return true;
  }
  if (scheme != 'http' && scheme != 'https') {
    return false;
  }
  final hostLower = uri.host.toLowerCase();
  if (_isLoopbackHostName(hostLower)) return true;
  if (config.bindLan &&
      (_isValidIpv4Literal(hostLower) ||
          _tryParseIpv6WithOptionalZone(hostLower) != null)) {
    return true;
  }
  return false;
}

/// Validates that `POST /mcp` carries `Content-Type: application/json`
/// (preventing CORS-safelisted `text/plain` / `form-urlencoded` blind-write CSRF).
bool verifyMcpJsonContentType(Map<String, String> headers) {
  final raw = lookupMcpHeader(headers, 'content-type')?.trim();
  if (raw == null || raw.isEmpty || raw.contains(',')) return false;
  final mediaType = raw.split(';').first.trim().toLowerCase();
  return mediaType == 'application/json';
}

/// Validates optional `MCP-Protocol-Version` HTTP header when sent by clients.
bool verifyMcpProtocolVersionHeader(Map<String, String> headers) {
  final raw = lookupMcpHeader(headers, 'mcp-protocol-version')?.trim();
  if (raw == null || raw.isEmpty) return true;
  if (raw.contains(',')) return false;
  return supportedMcpProtocolVersions.contains(raw);
}

/// Masks a secret token for safe UI display (`abcd12••••••••••••ef90`).
String maskMcpToken(String token) {
  final trimmed = token.trim();
  if (trimmed.length <= 12) return '••••••••••••';
  return '${trimmed.substring(0, 6)}••••••••••••${trimmed.substring(trimmed.length - 4)}';
}

/// Negotiates the MCP protocol version with the connecting client.
String negotiateMcpProtocolVersion(String? requestedVersion) {
  final trimmed = requestedVersion?.trim();
  if (trimmed != null && supportedMcpProtocolVersions.contains(trimmed)) {
    return trimmed;
  }
  return defaultMcpProtocolVersion;
}

/// Client transport type format for `"mcpServers"` JSON export.
enum McpClientConfigFormat {
  /// Standard `"type": "http"` used by Claude Code and Cursor.
  http('http', 'Claude Code / Cursor', '标准 HTTP 客户端格式'),

  /// CamelCase `"type": "streamableHttp"` required by Cherry Studio & Cline.
  streamableHttp(
    'streamableHttp',
    'Cherry Studio / Cline',
    '驼峰 Streamable HTTP 格式',
  ),

  /// Hyphenated `"type": "streamable-http"` used by MCP Inspector & generic SDKs.
  streamableHttpHyphen('streamable-http', 'MCP Inspector / 通用', '连字符兼容格式');

  const McpClientConfigFormat(this.wireType, this.label, this.subtitle);

  final String wireType;
  final String label;
  final String subtitle;
}

/// Builds a standard MCP client configuration JSON snippet compatible with
/// Claude Code / Cursor (`http`), Cherry Studio / Cline (`streamableHttp`),
/// or generic `streamable-http` clients.
String buildMcpClientConfigJson({
  required String endpointUrl,
  String? bearerToken,
  McpClientConfigFormat format = McpClientConfigFormat.http,
}) {
  final cleanUrl = endpointUrl.trim();
  if (cleanUrl.isEmpty) {
    throw const Failure(FailureCode.validation, 'MCP 服务地址不能为空');
  }
  final cleanToken = bearerToken?.trim();
  final serverEntry = <String, Object>{
    'type': format.wireType,
    'url': cleanUrl,
    if (cleanToken != null && cleanToken.isNotEmpty)
      'headers': <String, String>{'Authorization': 'Bearer $cleanToken'},
  };
  final root = <String, Object>{
    'mcpServers': <String, Object>{'tallyisle': serverEntry},
  };
  return const JsonEncoder.withIndent('  ').convert(root);
}

bool _isLikelyVirtualInterfaceName(String rawName) {
  final lower = rawName.trim().toLowerCase();
  if (lower.isEmpty) return false;
  const virtualKeywords = <String>[
    'vbox',
    'virtualbox',
    'vmware',
    'vmnet',
    'vethernet',
    'wsl',
    'hyper-v',
    'docker',
    'br-',
    'veth',
    'virbr',
    'utun',
    'tun',
    'tap',
    'tailscale',
    'zerotier',
    'wireguard',
    'wg',
    'clash',
    'mihomo',
    'sing-box',
    'surge',
    'loon',
    'shadowrocket',
    'hamachi',
    'radmin',
    'loopback',
    'npcap',
  ];
  for (final kw in virtualKeywords) {
    if (lower.contains(kw)) return true;
  }
  if (RegExp(r'^(?:zt|ts)\d').hasMatch(lower)) return true;
  return false;
}

bool _isLikelyCellularInterfaceName(String rawName) {
  final lower = rawName.trim().toLowerCase();
  return lower.startsWith('pdp_ip') ||
      lower.startsWith('rmnet') ||
      lower.startsWith('ccmni') ||
      lower.startsWith('wwan');
}

bool _isLikelyPhysicalLanInterfaceName(String rawName) {
  final lower = rawName.trim().toLowerCase();
  return lower.startsWith('wlan') ||
      lower.startsWith('wl') ||
      lower.startsWith('en') ||
      lower.startsWith('eth') ||
      lower.contains('wi-fi') ||
      lower.contains('wifi') ||
      lower.contains('ethernet');
}

bool _isVirtualOrTunnelIpv4(String ip) {
  // 198.18.0.0/15 (proxy TUN fake-IP: Clash / Surge / sing-box)
  if (ip.startsWith('198.18.') || ip.startsWith('198.19.')) return true;
  // VirtualBox default Host-Only subnet 192.168.56.0/24
  if (ip.startsWith('192.168.56.')) return true;
  // VMware default NAT/Host-Only subnets often use .1 on vmnet, plus CGNAT 100.64.0.0/10
  final parts = ip.split('.');
  if (parts.length == 4 && parts[0] == '100') {
    final second = int.tryParse(parts[1]) ?? -1;
    if (second >= 64 && second <= 127) return true;
  }
  return false;
}

int _ipv4SubnetRank(String ip) {
  if (ip.startsWith('192.168.')) return 0;
  if (ip.startsWith('10.')) return 1;
  final parts = ip.split('.');
  if (parts.length == 4 && parts[0] == '172') {
    final second = int.tryParse(parts[1]) ?? -1;
    if (second >= 16 && second <= 31) return 2;
  }
  return 3;
}

int _lanCandidateScore(({String interfaceName, String ip}) entry) {
  final isVirtual =
      _isLikelyVirtualInterfaceName(entry.interfaceName) ||
      _isVirtualOrTunnelIpv4(entry.ip);
  final isCellular = _isLikelyCellularInterfaceName(entry.interfaceName);
  final isPhysical =
      !isVirtual &&
      !isCellular &&
      _isLikelyPhysicalLanInterfaceName(entry.interfaceName);
  final bucket = isVirtual ? 30 : (isCellular ? 20 : (isPhysical ? 0 : 10));
  return bucket + _ipv4SubnetRank(entry.ip);
}

/// Ranks and deduplicates candidate local IPv4 addresses, automatically
/// prioritizing physical Wi-Fi / Ethernet LAN addresses while demoting
/// VirtualBox (`192.168.56.*`), WSL, Docker, TUN/VPN (`198.18.*`, `100.64.*`),
/// and cellular interfaces.
List<String> rankAndSortLanInterfaces(
  Iterable<({String interfaceName, String ip})> candidates,
) {
  final bestByIp = <String, ({String interfaceName, String ip, int score})>{};
  for (final raw in candidates) {
    final ip = raw.ip.trim();
    if (ip.isEmpty ||
        ip == '127.0.0.1' ||
        ip == '0.0.0.0' ||
        ip.startsWith('127.') ||
        ip.startsWith('169.254.') ||
        !_isValidIpv4Literal(ip)) {
      continue;
    }
    final score = _lanCandidateScore((
      interfaceName: raw.interfaceName,
      ip: ip,
    ));
    final prev = bestByIp[ip];
    if (prev == null || score < prev.score) {
      bestByIp[ip] = (interfaceName: raw.interfaceName, ip: ip, score: score);
    }
  }
  final list = bestByIp.values.toList(growable: false)
    ..sort((a, b) {
      final scoreCmp = a.score.compareTo(b.score);
      return scoreCmp != 0 ? scoreCmp : a.ip.compareTo(b.ip);
    });
  return <String>[for (final item in list) item.ip];
}

// ---------------------------------------------------------------------------
// Input Poison-Pill, Text, Delimiter, Color & Timestamp Validation
// ---------------------------------------------------------------------------

bool _isForbiddenControlOrBidiRune(int rune, {required bool allowNewlines}) {
  // Null byte & C0 control characters (0x00..0x1F)
  if (rune < 0x20) {
    if (rune == 0x09 /* \t */ ) return false;
    if (allowNewlines && (rune == 0x0A /* \n */ || rune == 0x0D /* \r */ )) {
      return false;
    }
    return true;
  }
  // DEL (0x7F) and C1 control characters (0x80..0x9F)
  if (rune >= 0x7F && rune <= 0x9F) return true;
  // Unicode Bidirectional Override / Embedding / Isolate / Mark characters
  if ((rune >= 0x202A && rune <= 0x202E) ||
      (rune >= 0x2066 && rune <= 0x2069) ||
      rune == 0x200E ||
      rune == 0x200F ||
      rune == 0x061C) {
    return true;
  }
  return false;
}

/// Validates an MCP string parameter against length bounds, C0/C1 control
/// characters, null bytes, and Unicode bidirectional spoofing overrides.
String validateMcpSafeText(
  String raw, {
  required String fieldName,
  required int maxLength,
  bool allowEmpty = true,
  bool allowNewlines = false,
  bool trim = true,
}) {
  for (final rune in raw.runes) {
    if (_isForbiddenControlOrBidiRune(rune, allowNewlines: allowNewlines)) {
      throw Failure(FailureCode.validation, '参数 $fieldName 包含不允许的控制字符或双向排版字符');
    }
  }
  final result = trim ? raw.trim() : raw;
  if (!allowEmpty && result.isEmpty) {
    throw Failure(FailureCode.validation, '参数 $fieldName 不能为空');
  }
  if (result.length > maxLength) {
    throw Failure(FailureCode.validation, '参数 $fieldName 长度不能超过 $maxLength 字符');
  }
  return result;
}

/// Validates a category name created via MCP (`1..32` chars, no path delimiters).
String validateMcpCategoryName(String raw) {
  final cleaned = validateMcpSafeText(
    raw,
    fieldName: 'name',
    maxLength: 32,
    allowEmpty: false,
    allowNewlines: false,
  );
  if (RegExp(r'[>/／\-]').hasMatch(cleaned)) {
    throw const Failure(FailureCode.validation, '分类名称不能包含路径分隔符（>、/、／、-）');
  }
  return cleaned;
}

/// Validates a tag name created via MCP (`1..32` chars, no comma delimiters).
String validateMcpTagName(String raw) {
  final cleaned = validateMcpSafeText(
    raw,
    fieldName: 'name',
    maxLength: 32,
    allowEmpty: false,
    allowNewlines: false,
  );
  if (RegExp(r'[,，]').hasMatch(cleaned)) {
    throw const Failure(FailureCode.validation, '标签名称不能包含逗号分隔符');
  }
  return cleaned;
}

/// Validates and normalizes an optional hex color (`#RRGGBB` or `#AARRGGBB`).
String? validateMcpHexColor(String? raw) {
  if (raw == null) return null;
  final cleaned = validateMcpSafeText(
    raw,
    fieldName: 'color',
    maxLength: 16,
    allowEmpty: true,
    allowNewlines: false,
  );
  if (cleaned.isEmpty) return null;
  final hex = cleaned.startsWith('#') ? cleaned.substring(1) : cleaned;
  if (!RegExp(r'^(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$').hasMatch(hex)) {
    throw const Failure(
      FailureCode.validation,
      '颜色参数须为 6 位或 8 位十六进制颜色值（如 #1E88E5）',
    );
  }
  return '#${hex.toUpperCase()}';
}

/// Validates that [epochMs] falls within `[1970-01-01, 2200-12-31]` so it can
/// never trigger `DateTime.fromMillisecondsSinceEpoch` `RangeError` crashes.
int validateMcpEpochMs(int epochMs, {String fieldName = 'record_time'}) {
  if (epochMs < minMcpTimestampMs || epochMs > maxMcpTimestampMs) {
    throw Failure(
      FailureCode.validation,
      '时间参数 $fieldName 超出有效范围（须在 1970–2200 年之间）',
    );
  }
  return epochMs;
}

/// Builds a local [DateTime] while strictly rejecting non-existent calendar
/// dates (e.g. `2026-02-30` or `2025-02-29`) instead of silently rolling over.
DateTime buildStrictLocalDateTime({
  required int year,
  required int month,
  required int day,
  int hour = 0,
  int minute = 0,
  int second = 0,
  int millisecond = 0,
  String? rawText,
}) {
  final label = rawText ?? '$year-$month-$day';
  if (year < 1970 ||
      year > 2200 ||
      month < 1 ||
      month > 12 ||
      day < 1 ||
      day > 31 ||
      hour < 0 ||
      hour > 23 ||
      minute < 0 ||
      minute > 59 ||
      second < 0 ||
      second > 59 ||
      millisecond < 0 ||
      millisecond > 999) {
    throw Failure(FailureCode.validation, '无效的日期或时间参数：$label');
  }
  final dt = DateTime(year, month, day, hour, minute, second, millisecond);
  if (dt.year != year ||
      dt.month != month ||
      dt.day != day ||
      dt.hour != hour ||
      dt.minute != minute ||
      dt.second != second) {
    throw Failure(FailureCode.validation, '无效的日历日期：$label');
  }
  validateMcpEpochMs(dt.millisecondsSinceEpoch);
  return dt;
}

/// Maximum allowed JSON container nesting depth (`[` / `{`) for MCP requests
/// and idempotency canonicalization (`P2-03`), preventing `StackOverflowError`
/// on maliciously deep payloads within the `1 MiB` body budget.
const int maxMcpJsonNestingDepth = 64;

/// Scans [rawJson] in `O(n)` without recursion and throws a [FormatException]
/// if unquoted `[` / `{` nesting exceeds [maxDepth].
void validateMcpJsonNestingDepth(
  String rawJson, {
  int maxDepth = maxMcpJsonNestingDepth,
}) {
  var depth = 0;
  var inString = false;
  var escaped = false;
  for (var i = 0; i < rawJson.length; i++) {
    final ch = rawJson.codeUnitAt(i);
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (ch == 0x5C /* \ */ ) {
        escaped = true;
      } else if (ch == 0x22 /* " */ ) {
        inString = false;
      }
      continue;
    }
    if (ch == 0x22 /* " */ ) {
      inString = true;
    } else if (ch == 0x7B /* { */ || ch == 0x5B /* [ */ ) {
      depth++;
      if (depth > maxDepth) {
        throw FormatException(
          'JSON nesting depth exceeds maximum of $maxDepth',
          rawJson,
          i,
        );
      }
    } else if (ch == 0x7D /* } */ || ch == 0x5D /* ] */ ) {
      if (depth > 0) depth--;
    }
  }
}

/// Canonicalizes a decoded JSON value (sorting Map keys lexicographically) so
/// idempotency hashes are deterministic regardless of key ordering.
Object? canonicalizeMcpJsonValue(
  Object? value, {
  int maxDepth = maxMcpJsonNestingDepth,
}) => _canonicalizeMcpJsonValueWithDepth(value, 0, maxDepth);

Object? _canonicalizeMcpJsonValueWithDepth(
  Object? value,
  int depth,
  int maxDepth,
) {
  if (value is Map) {
    if (depth >= maxDepth) {
      throw Failure(FailureCode.validation, 'JSON 参数嵌套层级超过上限（最多 $maxDepth 层）');
    }
    final keys = value.keys.map((k) => '$k').toList()..sort();
    return <String, Object?>{
      for (final k in keys)
        k: _canonicalizeMcpJsonValueWithDepth(value[k], depth + 1, maxDepth),
    };
  }
  if (value is List) {
    if (depth >= maxDepth) {
      throw Failure(FailureCode.validation, 'JSON 参数嵌套层级超过上限（最多 $maxDepth 层）');
    }
    return <Object?>[
      for (final item in value)
        _canonicalizeMcpJsonValueWithDepth(item, depth + 1, maxDepth),
    ];
  }
  return value;
}

// ---------------------------------------------------------------------------
// JSON-RPC 2.0 Validation & Framing
// ---------------------------------------------------------------------------

abstract final class JsonRpcErrorCode {
  static const int parseError = -32700;
  static const int invalidRequest = -32600;
  static const int methodNotFound = -32601;
  static const int invalidParams = -32602;
  static const int internalError = -32603;
  static const int unauthorized = -32001;
  static const int appLocked = -32002;
  static const int responseTooLarge = -32003;
}

/// Validated JSON-RPC 2.0 request or notification frame.
final class ValidatedJsonRpcRequest {
  const ValidatedJsonRpcRequest({
    required this.id,
    required this.isNotification,
    required this.method,
    required this.params,
  });

  final Object? id;
  final bool isNotification;
  final String method;
  final Map<String, Object?> params;
}

/// Outcome of validating a decoded JSON-RPC 2.0 object.
final class JsonRpcValidationResult {
  const JsonRpcValidationResult._({
    this.request,
    this.errorResponse,
    this.droppedNotification = false,
  });

  const JsonRpcValidationResult.ok(ValidatedJsonRpcRequest req)
    : this._(request: req);

  const JsonRpcValidationResult.error(Map<String, Object?> err)
    : this._(errorResponse: err);

  const JsonRpcValidationResult.ignoredNotification()
    : this._(droppedNotification: true);

  final ValidatedJsonRpcRequest? request;
  final Map<String, Object?>? errorResponse;
  final bool droppedNotification;

  bool get isValid => request != null;
}

bool _isValidJsonRpcId(Object? id) {
  if (id == null || id is String || id is int) return true;
  if (id is num) return id.isFinite;
  return false;
}

/// Validates a single decoded JSON value against JSON-RPC 2.0 framing rules.
JsonRpcValidationResult validateJsonRpcObject(Object? decoded) {
  if (decoded is! Map) {
    return JsonRpcValidationResult.error(
      buildJsonRpcError(
        id: null,
        code: JsonRpcErrorCode.invalidRequest,
        message: 'Invalid Request: expected JSON object',
      ),
    );
  }

  final hasId = decoded.containsKey('id');
  final rawId = hasId ? decoded['id'] : null;
  if (hasId && !_isValidJsonRpcId(rawId)) {
    return JsonRpcValidationResult.error(
      buildJsonRpcError(
        id: null,
        code: JsonRpcErrorCode.invalidRequest,
        message: 'Invalid Request: id must be string, number, or null',
      ),
    );
  }

  if (decoded['jsonrpc'] != '2.0') {
    return JsonRpcValidationResult.error(
      buildJsonRpcError(
        id: rawId,
        code: JsonRpcErrorCode.invalidRequest,
        message: 'Invalid Request: jsonrpc must be "2.0"',
      ),
    );
  }

  final method = decoded['method'];
  if (method is! String || method.trim().isEmpty) {
    return JsonRpcValidationResult.error(
      buildJsonRpcError(
        id: rawId,
        code: JsonRpcErrorCode.invalidRequest,
        message: 'Invalid Request: method must be a non-empty string',
      ),
    );
  }

  Map<String, Object?> paramsMap = const <String, Object?>{};
  if (decoded.containsKey('params') && decoded['params'] != null) {
    final rawParams = decoded['params'];
    if (rawParams is Map) {
      paramsMap = <String, Object?>{
        for (final entry in rawParams.entries) '${entry.key}': entry.value,
      };
    } else if (!hasId) {
      // JSON-RPC 2.0 §4.1: Servers MUST NOT reply to Notifications even when
      // params are malformed.
      return const JsonRpcValidationResult.ignoredNotification();
    } else if (rawParams is List) {
      return JsonRpcValidationResult.error(
        buildJsonRpcError(
          id: rawId,
          code: JsonRpcErrorCode.invalidParams,
          message: 'Invalid params: MCP methods require named object params',
        ),
      );
    } else {
      return JsonRpcValidationResult.error(
        buildJsonRpcError(
          id: rawId,
          code: JsonRpcErrorCode.invalidRequest,
          message: 'Invalid Request: params must be an object',
        ),
      );
    }
  }

  return JsonRpcValidationResult.ok(
    ValidatedJsonRpcRequest(
      id: rawId,
      isNotification: !hasId,
      method: method.trim(),
      params: paramsMap,
    ),
  );
}

/// Builds a JSON-RPC 2.0 success response object.
Map<String, Object?> buildJsonRpcResult({
  required Object? id,
  required Object? result,
}) => <String, Object?>{'jsonrpc': '2.0', 'id': id, 'result': result};

/// Builds a JSON-RPC 2.0 error response object.
Map<String, Object?> buildJsonRpcError({
  required Object? id,
  required int code,
  required String message,
  Object? data,
}) => <String, Object?>{
  'jsonrpc': '2.0',
  'id': id,
  'error': <String, Object?>{
    'code': code,
    'message': message,
    if (data != null) 'data': data,
  },
};
