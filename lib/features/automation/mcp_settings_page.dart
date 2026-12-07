import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../data/automation/mcp_server_service.dart';
import '../../data/automation/mcp_tool_dispatcher.dart';
import '../../domain/rules/mcp_rules.dart';
import '../common/common.dart';
import 'automation_providers.dart';

const List<String> _monoFontFallbackChain = <String>[
  'SF Mono',
  'Menlo',
  'Cascadia Mono',
  'Consolas',
  'JetBrains Mono',
  'DejaVu Sans Mono',
  'Liberation Mono',
  'Noto Sans Mono',
  'PingFang SC',
  'Hiragino Sans GB',
  'Microsoft YaHei',
  'Microsoft YaHei UI',
  'Noto Sans CJK SC',
  'Source Han Sans SC',
  'monospace',
  'sans-serif',
];

String _platformMonoFontFamily(BuildContext context) {
  if (!DesktopAdaptive.isDesktop(context)) {
    return 'monospace';
  }
  return switch (Theme.of(context).platform) {
    TargetPlatform.macOS || TargetPlatform.iOS => 'Menlo',
    TargetPlatform.windows => 'Consolas',
    _ => 'DejaVu Sans Mono',
  };
}

Widget _mcpCard({
  Key? key,
  required ColorScheme scheme,
  required Widget child,
}) => Card(
  key: key,
  margin: const EdgeInsets.symmetric(vertical: 4),
  elevation: 0,
  surfaceTintColor: Colors.transparent,
  clipBehavior: Clip.antiAlias,
  color: tallyCardColorFromScheme(scheme),
  shape: RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(kTallyCardRadius),
  ),
  child: child,
);

/// Standalone Embedded Streamable HTTP MCP Server configuration & telemetry
/// page (`F-039`).
///
/// Embedded inside `ExternalIntegrationHubPage` via [McpSettingsBodyView]; also
/// kept directly mountable for standalone widget tests.
class McpSettingsPage extends StatelessWidget {
  const McpSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return const TallyInlineStackScaffold(
      rootTitle: 'MCP 服务',
      subPageMaxContentWidth: 800,
      body: McpSettingsBodyView(),
    );
  }
}

/// Reusable MCP Server configuration body shared by [McpSettingsPage] and
/// `ExternalIntegrationHubPage`.
class McpSettingsBodyView extends ConsumerStatefulWidget {
  const McpSettingsBodyView({super.key});

  @override
  ConsumerState<McpSettingsBodyView> createState() =>
      _McpSettingsBodyViewState();
}

class _McpSettingsBodyViewState extends ConsumerState<McpSettingsBodyView>
    with AutomaticKeepAliveClientMixin {
  final CommandIds _commandIds = CommandIds();
  int _nonce = 0;
  bool _busy = false;
  bool _revealToken = false;
  McpClientConfigFormat _clientFormat = McpClientConfigFormat.http;
  String? _selectedLanIp;
  String? _error;

  @override
  bool get wantKeepAlive => true;

  String _nextCommandId(String op, Object? arg) =>
      _commandIds.forPayload(<Object?>['mcp-ui', op, _nonce++, arg]);

  Future<void> _copyText(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text('已复制$label')));
  }

  Future<void> _runMutation(
    Future<void> Function(McpServerService service) action,
  ) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final service = await ref.read(mcpServerServiceProvider.future);
      await action(service);
    } catch (e) {
      if (mounted) {
        setState(() => _error = safeMessage(e));
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _confirmRegenerateToken() async {
    final confirmed =
        await showTallyAdaptiveSheetOrDialog<bool>(
          context: context,
          builder: (dialogContext) => TallyModalScaffold(
            key: const Key('mcp_token_regenerate_dialog'),
            title: '重置访问令牌？',
            body: const Text('重置后原令牌立即失效，已配置的客户端需更新为新令牌后才能继续连接。'),
            actions: [
              TallySoftButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const Key('mcp_token_regenerate_confirm_button'),
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('确认重置'),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed || !mounted) return;
    await _runMutation(
      (svc) => svc.regenerateAuthToken(
        commandId: _nextCommandId(
          'regen-token',
          DateTime.now().microsecondsSinceEpoch,
        ),
      ),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(const SnackBar(content: Text('已生成新的 MCP 访问令牌')));
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final configAsync = ref.watch(mcpServerConfigProvider);
    final statusAsync = ref.watch(mcpRuntimeStatusProvider);
    final isDesktop = DesktopAdaptive.isDesktop(context);

    final body = asyncBody(configAsync, (config) {
      final status =
          statusAsync.value ??
          McpRuntimeStatus(boundHost: config.bindAddress, port: config.port);
      final effectivePort = status.isRunning ? status.port : config.port;
      final loopbackUrl = 'http://127.0.0.1:$effectivePort/mcp';
      final effectiveLanIp = status.lanIps.isEmpty
          ? null
          : (_selectedLanIp != null && status.lanIps.contains(_selectedLanIp)
                ? _selectedLanIp!
                : status.lanIps.first);
      final preferredEndpointUrl = (config.bindLan && effectiveLanIp != null)
          ? 'http://$effectiveLanIp:$effectivePort/mcp'
          : loopbackUrl;
      final clientConfigJson = buildMcpClientConfigJson(
        endpointUrl: preferredEndpointUrl,
        bearerToken: config.effectiveRequireAuth ? config.authToken : null,
        format: _clientFormat,
      );

      final theme = Theme.of(context);
      final scheme = theme.colorScheme;
      final monoStyle = theme.textTheme.bodySmall?.copyWith(
        fontFamily: _platformMonoFontFamily(context),
        fontFamilyFallback: _monoFontFallbackChain,
      );

      final listView = ListView(
        key: const Key('mcp_settings_list'),
        padding: const EdgeInsets.all(16),
        children: [
          _McpStatusCard(
            config: config,
            status: status,
            loopbackUrl: loopbackUrl,
            effectivePort: effectivePort,
            monoStyle: monoStyle,
            busy: _busy,
            onCopyUrl: (url) => _copyText(url, ' MCP 接口地址'),
            onRetryBind: () =>
                _runMutation((svc) => svc.syncWithStoredConfig()),
          ),
          if (_error != null || status.lastError != null) ...[
            const SizedBox(height: 12),
            Container(
              key: const Key('mcp_error_banner'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: scheme.errorContainer,
                borderRadius: BorderRadius.circular(kTallyNestedRadius),
              ),
              child: Text(
                _error ?? status.lastError!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onErrorContainer,
                ),
              ),
            ),
          ],
          const SizedBox(height: 16),
          TallySettingsSection.cards(
            title: '服务',
            cards: [
              TallySettingsCard(
                children: [
                  TallySwitchRow(
                    switchKey: const Key('mcp_enable_switch'),
                    title: '启用本机 MCP 服务',
                    subtitle: '通过标准 Streamable HTTP 协议向智能体开放离线账务上下文与工具调用',
                    value: config.enabled,
                    enabled: !_busy && status.isPlatformSupported,
                    onChanged: (v) => _runMutation(
                      (svc) => svc.setEnabled(
                        v,
                        commandId: _nextCommandId('enable', v),
                      ),
                    ),
                  ),
                ],
              ),
              TallySettingsCard(
                children: [
                  TallyValueNavRow(
                    rowKey: const Key('mcp_permission_tier_segmented'),
                    title: '智能体权限档位',
                    subtitle:
                        config.permissionTier == McpPermissionTier.fullAccess
                        ? null
                        : config.permissionTier.description,
                    value: config.permissionTier.label,
                    enabled: !_busy,
                    subPageBuilder: (_) => TallyInlineSubPage(
                      id: 'mcp-permission-tier',
                      title: '智能体权限档位',
                      builder: (_) => Consumer(
                        builder: (subCtx, subRef, _) {
                          final liveConfig =
                              subRef.watch(mcpServerConfigProvider).value ??
                              config;
                          return TallyOptionListPage<McpPermissionTier>(
                            options: [
                              for (final tier in McpPermissionTier.values)
                                TallyOptionItem<McpPermissionTier>(
                                  key: Key(
                                    'mcp_permission_tier_option_${tier.wireName}',
                                  ),
                                  value: tier,
                                  label: tier.label,
                                  subtitle: tier.description,
                                  enabled: !_busy,
                                ),
                            ],
                            selectedValue: liveConfig.permissionTier,
                            onSelected: (next) {
                              if (next == liveConfig.permissionTier) return;
                              unawaited(
                                _runMutation(
                                  (svc) => svc.setPermissionTier(
                                    next,
                                    commandId: _nextCommandId(
                                      'tier',
                                      next.wireName,
                                    ),
                                  ),
                                ),
                              );
                            },
                          );
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ],
            footer: config.permissionTier == McpPermissionTier.fullAccess
                ? Container(
                    key: const Key('mcp_full_access_warning'),
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: scheme.tertiaryContainer,
                      borderRadius: BorderRadius.circular(kTallyNestedRadius),
                    ),
                    child: Text(
                      config.permissionTier.description,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onTertiaryContainer,
                        height: 1.4,
                      ),
                    ),
                  )
                : null,
          ),
          const SizedBox(height: 16),
          TallySettingsSection.cards(
            title: '网络与安全鉴权',
            cards: [
              TallySettingsCard(
                children: [
                  TallySwitchRow(
                    switchKey: const Key('mcp_bind_lan_switch'),
                    title: '允许局域网设备接入',
                    subtitle: config.bindLan
                        ? '已监听全部网卡，同一局域网内的电脑或手机智能体可远程连接'
                        : '仅监听本机回环地址，外部网络无法访问',
                    value: config.bindLan,
                    enabled: !_busy,
                    onChanged: (v) => _runMutation(
                      (svc) => svc.setBindLan(
                        v,
                        commandId: _nextCommandId('lan', v),
                      ),
                    ),
                  ),
                  TallySwitchRow(
                    switchKey: const Key('mcp_require_auth_switch'),
                    title: '启用访问令牌鉴权',
                    subtitle: config.bindLan
                        ? '开启局域网接入时强制启用访问令牌鉴权'
                        : '校验请求头中的访问令牌，防止未授权程序调用',
                    value: config.effectiveRequireAuth,
                    enabled: !_busy && !config.bindLan,
                    onChanged: (v) => _runMutation(
                      (svc) => svc.setRequireAuth(
                        v,
                        commandId: _nextCommandId('auth', v),
                      ),
                    ),
                  ),
                ],
              ),
              TallySettingsCard(
                children: [
                  TallyValueNavRow(
                    rowKey: const Key('mcp_port_tile'),
                    title: '监听端口',
                    subtitle: '支持 1024 至 65535',
                    value: '${config.port}',
                    enabled: !_busy,
                    subPageBuilder: (_) => TallyInlineSubPage(
                      id: 'mcp-port',
                      title: '修改监听端口',
                      builder: (_) => _McpPortInlineSubPage(
                        initialPort: config.port,
                        onSubmitPort: (nextPort) {
                          final currentPort =
                              ref.read(mcpServerConfigProvider).value?.port ??
                              config.port;
                          if (nextPort == currentPort) return;
                          unawaited(
                            _runMutation(
                              (svc) => svc.setPort(
                                nextPort,
                                commandId: _nextCommandId('port', nextPort),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                  if (config.bindLan && status.lanIps.isNotEmpty)
                    TallyValueNavRow(
                      rowKey: const Key('mcp_lan_ip_select'),
                      title: '连接网卡地址',
                      value: effectiveLanIp,
                      enabled: !_busy,
                      subPageBuilder: (_) => TallyInlineSubPage(
                        id: 'mcp-lan-ip',
                        title: '连接网卡地址',
                        actions: [
                          IconButton(
                            key: const Key('mcp_refresh_lan_ips_button'),
                            tooltip: '刷新网卡地址',
                            onPressed: _busy
                                ? null
                                : () => unawaited(
                                    _runMutation((svc) => svc.refreshLanIps()),
                                  ),
                            icon: const Icon(Icons.refresh_rounded),
                          ),
                        ],
                        builder: (_) => Consumer(
                          builder: (subCtx, subRef, _) {
                            final liveConfig =
                                subRef.watch(mcpServerConfigProvider).value ??
                                config;
                            final liveStatus =
                                subRef.watch(mcpRuntimeStatusProvider).value ??
                                status;
                            final livePort = liveStatus.isRunning
                                ? liveStatus.port
                                : liveConfig.port;
                            final liveIps = liveStatus.lanIps;
                            if (liveIps.isEmpty) {
                              return ListView(
                                primary: false,
                                padding: const EdgeInsets.fromLTRB(
                                  kTallyPageHorizontalPadding,
                                  10,
                                  kTallyPageHorizontalPadding,
                                  32,
                                ),
                                children: [
                                  TallySettingsCard(
                                    children: [
                                      TallyActionRow(
                                        title: '刷新网卡地址',
                                        subtitle: '当前未检测到活动局域网地址，请检查网络连接后重试',
                                        enabled: !_busy,
                                        onTap: () => unawaited(
                                          _runMutation(
                                            (svc) => svc.refreshLanIps(),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              );
                            }
                            final liveEffectiveIp =
                                _selectedLanIp != null &&
                                    liveIps.contains(_selectedLanIp)
                                ? _selectedLanIp!
                                : liveIps.first;
                            return TallyOptionListPage<String>(
                              options: [
                                for (final ip in liveIps)
                                  TallyOptionItem<String>(
                                    key: Key('mcp_lan_ip_option_$ip'),
                                    value: ip,
                                    label: ip,
                                    subtitle: 'http://$ip:$livePort/mcp',
                                    enabled: !_busy,
                                  ),
                              ],
                              selectedValue: liveEffectiveIp,
                              onSelected: (ip) =>
                                  setState(() => _selectedLanIp = ip),
                            );
                          },
                        ),
                      ),
                    )
                  else if (config.bindLan)
                    TallyActionRow(
                      rowKey: const Key('mcp_refresh_lan_ips_button'),
                      title: '刷新网卡地址',
                      subtitle: '当前未检测到活动局域网地址',
                      enabled: !_busy,
                      onTap: () =>
                          unawaited(_runMutation((svc) => svc.refreshLanIps())),
                    ),
                ],
              ),
              TallySettingsCard.child(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '访问令牌',
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      key: const Key('mcp_token_value_text'),
                      _revealToken
                          ? config.authToken
                          : maskMcpToken(config.authToken),
                      style: monoStyle,
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        TallySoftButton.icon(
                          key: const Key('mcp_token_visibility_button'),
                          compact: true,
                          onPressed: () =>
                              setState(() => _revealToken = !_revealToken),
                          icon: Icon(
                            _revealToken
                                ? Icons.visibility_off_outlined
                                : Icons.visibility_outlined,
                            size: 16,
                          ),
                          label: Text(_revealToken ? '隐藏令牌' : '显示令牌'),
                        ),
                        TallySoftButton.icon(
                          key: const Key('mcp_token_copy_button'),
                          compact: true,
                          onPressed: () => _copyText(config.authToken, ' 访问令牌'),
                          icon: const Icon(Icons.copy_outlined, size: 16),
                          label: const Text('复制令牌'),
                        ),
                        TextButton.icon(
                          key: const Key('mcp_token_regenerate_button'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                          ),
                          onPressed: _busy ? null : _confirmRegenerateToken,
                          icon: const Icon(Icons.refresh, size: 16),
                          label: const Text('重置令牌'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          TallySettingsSection.cards(
            title: '客户端接入',
            cards: [
              TallySettingsCard(
                children: [
                  TallyValueNavRow(
                    rowKey: const Key('mcp_client_format_select'),
                    title: '客户端兼容格式',
                    value: _clientFormat.label,
                    subPageBuilder: (_) => TallyInlineSubPage(
                      id: 'mcp-client-format',
                      title: '客户端兼容格式',
                      builder: (_) =>
                          TallyOptionListPage<McpClientConfigFormat>(
                            options: [
                              for (final fmt in McpClientConfigFormat.values)
                                TallyOptionItem<McpClientConfigFormat>(
                                  key: Key(
                                    'mcp_client_format_option_${fmt.name}',
                                  ),
                                  value: fmt,
                                  label: fmt.label,
                                  subtitle: fmt.subtitle,
                                ),
                            ],
                            selectedValue: _clientFormat,
                            onSelected: (fmt) =>
                                setState(() => _clientFormat = fmt),
                          ),
                    ),
                  ),
                ],
              ),
              TallySettingsCard.child(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isDesktop
                          ? '适用于 Claude Code、Cursor、Cherry Studio、Cline 等支持 Streamable HTTP 的客户端。应用安全锁锁屏期间将自动拒绝全部连接。'
                          : (DesktopAdaptive.isOhos(context)
                                ? '适用于 Claude Code、Cursor、Cherry Studio、Cline 等客户端。在 HarmonyOS 设备运行时请保持帐屿处于前台，电脑端远程连接请开启允许局域网设备接入。'
                                : '适用于 Claude Code、Cursor、Cherry Studio、Cline 等客户端。移动设备运行时请保持帐屿处于前台，电脑端远程连接请开启允许局域网设备接入。'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      _revealToken
                          ? clientConfigJson
                          : buildMcpClientConfigJson(
                              endpointUrl: preferredEndpointUrl,
                              bearerToken: config.effectiveRequireAuth
                                  ? maskMcpToken(config.authToken)
                                  : null,
                              format: _clientFormat,
                            ),
                      style: monoStyle,
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: TallySoftButton.icon(
                        key: const Key('mcp_copy_client_config_button'),
                        onPressed: () =>
                            _copyText(clientConfigJson, ' MCP 客户端配置 JSON'),
                        icon: const Icon(
                          Icons.integration_instructions_outlined,
                          size: 18,
                        ),
                        label: const FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            '一键复制客户端配置 JSON',
                            maxLines: 1,
                            softWrap: false,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          _McpToolsSummaryCard(permissionTier: config.permissionTier),
        ],
      );

      if (!isDesktop) return listView;
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 820),
          child: listView,
        ),
      );
    });

    final hasOuterStack = TallyInlineStackScope.maybeOf(context) != null;
    final content = hasOuterStack
        ? body
        : _LocalInlineStackHost(subPageMaxContentWidth: 800, child: body);

    return KeyedSubtree(key: const Key('mcp_settings_page'), child: content);
  }
}

class _McpStatusCard extends StatelessWidget {
  const _McpStatusCard({
    required this.config,
    required this.status,
    required this.loopbackUrl,
    required this.effectivePort,
    required this.monoStyle,
    required this.busy,
    required this.onCopyUrl,
    required this.onRetryBind,
  });

  final McpServerConfig config;
  final McpRuntimeStatus status;
  final String loopbackUrl;
  final int effectivePort;
  final TextStyle? monoStyle;
  final bool busy;
  final ValueChanged<String> onCopyUrl;
  final VoidCallback onRetryBind;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final running = status.isRunning;
    final badgeText = !status.isPlatformSupported
        ? '当前平台不支持'
        : (running ? '运行中' : '已停止');

    final endpoints = <String>[
      loopbackUrl,
      if (config.bindLan)
        for (final ip in status.lanIps) 'http://$ip:$effectivePort/mcp',
    ];

    return _mcpCard(
      key: const Key('mcp_status_card'),
      scheme: scheme,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  running ? Icons.hub : Icons.portable_wifi_off_outlined,
                  color: running ? scheme.primary : scheme.outline,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        'Streamable HTTP 端点',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Container(
                        key: const Key('mcp_status_badge'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: running
                              ? scheme.primaryContainer
                              : tallyNestedSurfaceColor(scheme),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          badgeText,
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontWeight: FontWeight.bold,
                            color: running
                                ? scheme.onPrimaryContainer
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            for (final url in endpoints) ...[
              Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: tallyNestedSurfaceColor(scheme),
                  borderRadius: BorderRadius.circular(kTallyNestedRadius),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        url,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: monoStyle,
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '复制接口地址',
                      onPressed: () => onCopyUrl(url),
                      icon: const Icon(Icons.copy_outlined, size: 18),
                    ),
                  ],
                ),
              ),
            ],
            if (config.bindLan && status.lanIps.isEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  '当前未检测到活动局域网地址，连接无线网络或有线网络后即可远程访问。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            if (config.enabled && !running && status.isPlatformSupported) ...[
              const SizedBox(height: 6),
              TallySoftButton.icon(
                key: const Key('mcp_retry_bind_button'),
                compact: true,
                onPressed: busy ? null : onRetryBind,
                icon: const Icon(Icons.restart_alt_rounded, size: 16),
                label: const Text('重新启动监听'),
              ),
              const SizedBox(height: 4),
            ],
            const SizedBox(height: 4),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                Text(
                  '监听范围：${config.bindAddress}:$effectivePort',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                Text(
                  '累计调用：${status.requestCount} 次',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                if (status.lastRequestAtMs != null)
                  Text(
                    '最近请求：${formatDateTime(DateTime.fromMillisecondsSinceEpoch(status.lastRequestAtMs!))}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _McpToolsSummaryCard extends StatelessWidget {
  const _McpToolsSummaryCard({required this.permissionTier});

  final McpPermissionTier permissionTier;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final permittedCount = mcpToolsForPermissionTier(permissionTier).length;

    Widget buildGroup(String title, McpToolTier tier, List<McpToolSpec> tools) {
      final enabled = permissionTier.allows(tier);
      return Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '$title · ${tools.length} 项',
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: enabled
                        ? scheme.secondaryContainer
                        : tallyNestedSurfaceColor(scheme),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    enabled ? '已开放' : '当前档位已拦截',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: enabled
                          ? scheme.onSecondaryContainer
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final tool in tools)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: enabled
                          ? tallyNestedSurfaceColor(scheme)
                          : scheme.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      tool.name,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: enabled
                            ? scheme.onSurface
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      );
    }

    final readTools = mcpToolCatalog
        .where((t) => t.tier == McpToolTier.read)
        .toList(growable: false);
    final appendTools = mcpToolCatalog
        .where((t) => t.tier == McpToolTier.append)
        .toList(growable: false);
    final fullTools = mcpToolCatalog
        .where((t) => t.tier == McpToolTier.full)
        .toList(growable: false);

    return _mcpCard(
      key: const Key('mcp_tools_summary_card'),
      scheme: scheme,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '可用工具与资源目录 · 已开放 $permittedCount / ${mcpToolCatalog.length} 项',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '只读资源：tallyisle://overview · tallyisle://books · tallyisle://assets',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            buildGroup('只读查询工具', McpToolTier.read, readTools),
            buildGroup('新增与待确认账单', McpToolTier.append, appendTools),
            buildGroup('修改与删除工具', McpToolTier.full, fullTools),
          ],
        ),
      ),
    );
  }
}

class _McpPortInlineSubPage extends StatefulWidget {
  const _McpPortInlineSubPage({
    required this.initialPort,
    required this.onSubmitPort,
  });

  final int initialPort;
  final ValueChanged<int> onSubmitPort;

  @override
  State<_McpPortInlineSubPage> createState() => _McpPortInlineSubPageState();
}

class _McpPortInlineSubPageState extends State<_McpPortInlineSubPage> {
  late final TextEditingController _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: '${widget.initialPort}');
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    try {
      final port = parseAndValidateMcpPort(_controller.text);
      final scope = TallyInlineStackScope.maybeOf(context);
      widget.onSubmitPort(port);
      scope?.pop();
    } catch (e) {
      setState(() => _error = safeMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: const Key('mcp_port_dialog'),
      primary: false,
      padding: const EdgeInsets.fromLTRB(
        kTallyPageHorizontalPadding,
        10,
        kTallyPageHorizontalPadding,
        32,
      ),
      children: [
        TallySettingsSection.cards(
          title: '监听端口',
          caption: '修改端口后会立即尝试重新监听；若端口被占用，将自动回滚并保持原端口运行。',
          cards: [
            TallySettingsCard.child(
              child: TextField(
                key: const Key('mcp_port_input'),
                controller: _controller,
                keyboardType: TextInputType.number,
                autofocus: true,
                onSubmitted: (_) => _submit(),
                onChanged: (_) {
                  if (_error != null) {
                    setState(() => _error = null);
                  }
                },
                decoration: InputDecoration(
                  labelText: '端口号，范围 1024–65535',
                  hintText: '$defaultMcpPort',
                  errorText: _error,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 20),
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            key: const Key('mcp_port_save_button'),
            onPressed: _submit,
            child: const Text('保存'),
          ),
        ),
      ],
    );
  }
}

class _LocalInlineStackEntry {
  _LocalInlineStackEntry({required this.seq, required this.page});

  final int seq;
  TallyInlineSubPage page;
  final GlobalKey subtreeKey = GlobalKey();
}

/// Local inline sub-page fallback host used when [McpSettingsBodyView] is
/// mounted directly inside `ExternalIntegrationHubPage`'s `TabBarView` without
/// an ancestor [TallyInlineStackScaffold].
class _LocalInlineStackHost extends StatefulWidget {
  const _LocalInlineStackHost({
    required this.child,
    this.subPageMaxContentWidth,
  });

  final Widget child;
  final double? subPageMaxContentWidth;

  @override
  State<_LocalInlineStackHost> createState() => _LocalInlineStackHostState();
}

class _LocalInlineStackHostState extends State<_LocalInlineStackHost>
    with SingleTickerProviderStateMixin {
  final TallyInlineStackController _controller = TallyInlineStackController();
  final GlobalKey _rootSubtreeKey = GlobalKey();
  final List<_LocalInlineStackEntry> _entries = <_LocalInlineStackEntry>[];
  late final AnimationController _animController;
  late final CurvedAnimation _curvedAnim;
  ScrollPosition? _tabScrollPosition;
  int? _activeTabPageIndex;
  int _seqCounter = 0;
  int _lastDepth = 0;
  bool _isPushTransition = true;

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
      value: 1.0,
    );
    _curvedAnim = CurvedAnimation(
      parent: _animController,
      curve: Curves.easeOutCubic,
    );
    _controller.addListener(_handleStackChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _attachTabScrollPosition();
  }

  @override
  void dispose() {
    _tabScrollPosition?.removeListener(_handleTabScroll);
    _tabScrollPosition = null;
    _controller.removeListener(_handleStackChanged);
    _controller.dispose();
    _curvedAnim.dispose();
    _animController.dispose();
    super.dispose();
  }

  void _attachTabScrollPosition() {
    final scrollable = Scrollable.maybeOf(context);
    final nextPosition =
        scrollable != null &&
            (scrollable.axisDirection == AxisDirection.right ||
                scrollable.axisDirection == AxisDirection.left)
        ? scrollable.position
        : null;
    if (identical(nextPosition, _tabScrollPosition)) return;
    _tabScrollPosition?.removeListener(_handleTabScroll);
    _tabScrollPosition = nextPosition;
    _tabScrollPosition?.addListener(_handleTabScroll);
  }

  double? _currentTabPage() {
    final pos = _tabScrollPosition;
    if (pos == null) return null;
    if (pos is PageMetrics &&
        pos.hasPixels &&
        pos.hasViewportDimension &&
        pos.viewportDimension > 0) {
      return (pos as PageMetrics).page;
    }
    return null;
  }

  void _handleTabScroll() {
    if (!mounted || !_controller.canPop) return;
    final activePage = _activeTabPageIndex;
    if (activePage == null) {
      _activeTabPageIndex = _currentTabPage()?.round();
      return;
    }
    final currentPage = _currentTabPage();
    if (currentPage != null && (currentPage - activePage).abs() >= 0.5) {
      _activeTabPageIndex = null;
      _controller.popToRoot();
    }
  }

  void _handleStackChanged() {
    if (!mounted) return;
    if (_controller.canPop) {
      _activeTabPageIndex ??= _currentTabPage()?.round();
    } else {
      _activeTabPageIndex = null;
    }
    setState(() {
      final target = _controller.stack;
      var common = 0;
      while (common < _entries.length &&
          common < target.length &&
          _entries[common].page.id == target[common].id) {
        _entries[common].page = target[common];
        common++;
      }
      for (var i = _entries.length - 1; i >= common; i--) {
        _entries.removeAt(i);
      }
      for (var i = common; i < target.length; i++) {
        _entries.add(
          _LocalInlineStackEntry(seq: ++_seqCounter, page: target[i]),
        );
      }
      final nextDepth = _entries.length;
      if (nextDepth != _lastDepth) {
        _isPushTransition = nextDepth > _lastDepth;
        _animController.forward(from: 0.0);
      }
      _lastDepth = nextDepth;
    });
  }

  Widget _wrapMaxWidth(BuildContext context, Widget child) {
    final maxWidth = widget.subPageMaxContentWidth;
    if (maxWidth == null || !DesktopAdaptive.isDesktop(context)) {
      return child;
    }
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: child,
      ),
    );
  }

  Widget _buildLayer({
    Key? key,
    required bool isActive,
    required Animation<Offset> slide,
    required Animation<double> fade,
    required Widget child,
  }) {
    return Offstage(
      key: key,
      offstage: !isActive,
      child: TickerMode(
        enabled: isActive,
        child: ExcludeSemantics(
          excluding: !isActive,
          child: ExcludeFocus(
            excluding: !isActive,
            child: FadeTransition(
              opacity: fade,
              child: SlideTransition(position: slide, child: child),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasSubPage = _entries.isNotEmpty;

    final activeSlideAnimation = Tween<Offset>(
      begin: Offset(_isPushTransition ? 0.07 : -0.04, 0.0),
      end: Offset.zero,
    ).animate(_curvedAnim);
    final activeFadeAnimation = Tween<double>(
      begin: _isPushTransition ? 0.0 : 0.72,
      end: 1.0,
    ).animate(_curvedAnim);

    const idleSlide = AlwaysStoppedAnimation<Offset>(Offset.zero);
    const idleFade = AlwaysStoppedAnimation<double>(1.0);

    final stackWidget = ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: [
          _buildLayer(
            isActive: !hasSubPage,
            slide: !hasSubPage ? activeSlideAnimation : idleSlide,
            fade: !hasSubPage ? activeFadeAnimation : idleFade,
            child: KeyedSubtree(key: _rootSubtreeKey, child: widget.child),
          ),
          for (var i = 0; i < _entries.length; i++)
            _buildLayer(
              key: ValueKey<int>(_entries[i].seq),
              isActive: i == _entries.length - 1,
              slide: i == _entries.length - 1
                  ? activeSlideAnimation
                  : idleSlide,
              fade: i == _entries.length - 1 ? activeFadeAnimation : idleFade,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Material(
                    color: theme.colorScheme.surface,
                    child: _wrapMaxWidth(
                      context,
                      Padding(
                        padding: const EdgeInsets.fromLTRB(4, 4, 8, 4),
                        child: Row(
                          children: [
                            IconButton(
                              key: i == _entries.length - 1
                                  ? kTallyInlineBackButtonKey
                                  : null,
                              icon: const Icon(Icons.arrow_back_rounded),
                              tooltip: '返回',
                              onPressed: _controller.pop,
                            ),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                _entries[i].page.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            ..._entries[i].page.actions,
                          ],
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: PrimaryScrollController.none(
                      child: KeyedSubtree(
                        key: _entries[i].subtreeKey,
                        child: Builder(
                          builder: (subCtx) => _wrapMaxWidth(
                            subCtx,
                            _entries[i].page.builder(subCtx),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );

    return TallyInlineStackScope(
      controller: _controller,
      child: PopScope<Object?>(
        canPop: !hasSubPage,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _controller.canPop) {
            _controller.pop();
          }
        },
        child: Focus(
          canRequestFocus: false,
          onKeyEvent: (_, event) {
            if (_controller.canPop &&
                event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape &&
                (ModalRoute.of(context)?.isCurrent ?? true)) {
              _controller.pop();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: FocusScope(autofocus: true, child: stackWidget),
        ),
      ),
    );
  }
}
