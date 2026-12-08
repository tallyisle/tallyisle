import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../data/automation/mcp_server_service.dart';
import '../../data/automation/mcp_tool_dispatcher.dart';
import '../../domain/rules/mcp_rules.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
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
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);
    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('MCP 服务'),
          actions: buildModalAppBarActions(context, isModal: isPopupModal),
        ),
        body: const McpSettingsBodyView(),
      ),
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

  Future<void> _pickPermissionTier(McpPermissionTier currentTier) async {
    if (_busy) return;
    final picked = await showTallyOptionSheetOrDialog<McpPermissionTier>(
      context: context,
      title: '智能体权限档位',
      selectedValue: currentTier,
      options: [
        for (final tier in McpPermissionTier.values)
          TallyOptionItem<McpPermissionTier>(
            key: Key('mcp_permission_tier_option_${tier.wireName}'),
            value: tier,
            label: tier.label,
            subtitle: tier.description,
          ),
      ],
    );
    if (picked == null || picked == currentTier || !mounted) return;
    await _runMutation(
      (svc) => svc.setPermissionTier(
        picked,
        commandId: _nextCommandId('tier', picked.wireName),
      ),
    );
  }

  Future<void> _pickLanIp({
    required List<String> lanIps,
    required int effectivePort,
    required String currentIp,
  }) async {
    if (_busy || lanIps.isEmpty) return;
    final picked = await showTallyOptionSheetOrDialog<String>(
      context: context,
      title: '连接网卡地址',
      selectedValue: currentIp,
      options: [
        for (final ip in lanIps)
          TallyOptionItem<String>(
            key: Key('mcp_lan_ip_option_$ip'),
            value: ip,
            label: ip,
            subtitle: 'http://$ip:$effectivePort/mcp',
          ),
      ],
    );
    if (picked == null || !mounted) return;
    setState(() => _selectedLanIp = picked);
  }

  Future<void> _pickClientFormat() async {
    final picked = await showTallyOptionSheetOrDialog<McpClientConfigFormat>(
      context: context,
      title: '客户端兼容格式',
      selectedValue: _clientFormat,
      options: [
        for (final fmt in McpClientConfigFormat.values)
          TallyOptionItem<McpClientConfigFormat>(
            key: Key('mcp_client_format_option_${fmt.name}'),
            value: fmt,
            label: fmt.label,
            subtitle: fmt.subtitle,
          ),
      ],
    );
    if (picked == null || picked == _clientFormat || !mounted) return;
    setState(() => _clientFormat = picked);
  }

  Future<void> _openPortSheet(int currentPort) async {
    if (_busy) return;
    final nextPort = await showTallyAdaptiveSheetOrDialog<int>(
      context: context,
      maxDialogWidth: 420,
      builder: (_) => _McpPortSheet(initialPort: currentPort),
    );
    if (nextPort == null || !mounted) return;
    final latestPort =
        ref.read(mcpServerConfigProvider).value?.port ?? currentPort;
    if (nextPort == latestPort) return;
    await _runMutation(
      (svc) =>
          svc.setPort(nextPort, commandId: _nextCommandId('port', nextPort)),
    );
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
                    value: config.permissionTier.label,
                    enabled: !_busy,
                    onTap: () => _pickPermissionTier(config.permissionTier),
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
                  if (config.effectiveRequireAuth)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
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
                          const SizedBox(height: 6),
                          Builder(
                            builder: (context) {
                              final tokenActionStyle = TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                minimumSize: const Size(0, 34),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 6,
                                ),
                              );
                              return FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerLeft,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    TextButton.icon(
                                      key: const Key(
                                        'mcp_token_visibility_button',
                                      ),
                                      style: tokenActionStyle,
                                      onPressed: () => setState(
                                        () => _revealToken = !_revealToken,
                                      ),
                                      icon: Icon(
                                        _revealToken
                                            ? Icons.visibility_off_outlined
                                            : Icons.visibility_outlined,
                                        size: 16,
                                      ),
                                      label: Text(
                                        _revealToken ? '隐藏令牌' : '显示令牌',
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    TextButton.icon(
                                      key: const Key('mcp_token_copy_button'),
                                      style: tokenActionStyle,
                                      onPressed: () =>
                                          _copyText(config.authToken, ' 访问令牌'),
                                      icon: const Icon(
                                        Icons.copy_outlined,
                                        size: 16,
                                      ),
                                      label: const Text(
                                        '复制令牌',
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    TextButton.icon(
                                      key: const Key(
                                        'mcp_token_regenerate_button',
                                      ),
                                      style: tokenActionStyle,
                                      onPressed: _busy
                                          ? null
                                          : _confirmRegenerateToken,
                                      icon: const Icon(Icons.refresh, size: 16),
                                      label: const Text(
                                        '重置令牌',
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                ],
              ),
              TallySettingsCard(
                children: [
                  TallyValueNavRow(
                    rowKey: const Key('mcp_port_tile'),
                    title: '监听端口',
                    value: '${config.port}',
                    enabled: !_busy,
                    onTap: () => _openPortSheet(config.port),
                  ),
                  if (config.bindLan && status.lanIps.isNotEmpty)
                    TallyValueNavRow(
                      rowKey: const Key('mcp_lan_ip_select'),
                      title: '连接网卡地址',
                      value: effectiveLanIp,
                      enabled: !_busy,
                      onTap: () => _pickLanIp(
                        lanIps: status.lanIps,
                        effectivePort: effectivePort,
                        currentIp: effectiveLanIp!,
                      ),
                    )
                  else if (config.bindLan)
                    TallyActionRow(
                      rowKey: const Key('mcp_refresh_lan_ips_button'),
                      title: '刷新网卡地址',
                      trailing: Text(
                        '未检测到',
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontSize: 14,
                          color: scheme.onSurfaceVariant.withValues(
                            alpha: 0.72,
                          ),
                        ),
                      ),
                      enabled: !_busy,
                      onTap: () =>
                          unawaited(_runMutation((svc) => svc.refreshLanIps())),
                    ),
                ],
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
                    onTap: _pickClientFormat,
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

    return KeyedSubtree(key: const Key('mcp_settings_page'), child: body);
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

    Widget buildCapabilityLine({
      required String title,
      required String summary,
      required McpToolTier tier,
      required int count,
    }) {
      final enabled = permissionTier.allows(tier);
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '$title（$count 项）',
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: enabled ? scheme.onSurface : scheme.onSurfaceVariant,
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: enabled
                        ? scheme.secondaryContainer
                        : tallyNestedSurfaceColor(scheme),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    enabled ? '已开放' : '未开放',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: enabled
                          ? scheme.onSecondaryContainer
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 3),
            Text(
              summary,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ],
        ),
      );
    }

    final readCount = mcpToolCatalog
        .where((t) => t.tier == McpToolTier.read)
        .length;
    final appendCount = mcpToolCatalog
        .where((t) => t.tier == McpToolTier.append)
        .length;
    final fullCount = mcpToolCatalog
        .where((t) => t.tier == McpToolTier.full)
        .length;

    return _mcpCard(
      key: const Key('mcp_tools_summary_card'),
      scheme: scheme,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '当前档位开放能力 · 已启用 $permittedCount / ${mcpToolCatalog.length} 项',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            buildCapabilityLine(
              title: '只读查询',
              summary: '查询账本、账户余额、分类标签、账单明细、统计报表与数据体检结果',
              tier: McpToolTier.read,
              count: readCount,
            ),
            buildCapabilityLine(
              title: '新增与待确认账单',
              summary: '新建收支与转账记录，解析口语或通知文本并暂存待确认账单',
              tier: McpToolTier.append,
              count: appendCount,
            ),
            buildCapabilityLine(
              title: '修改与删除',
              summary: '编辑或删除既有账单、确认待确认账单、维护分类标签与财务计划',
              tier: McpToolTier.full,
              count: fullCount,
            ),
          ],
        ),
      ),
    );
  }
}

class _McpPortSheet extends StatefulWidget {
  const _McpPortSheet({required this.initialPort});

  final int initialPort;

  @override
  State<_McpPortSheet> createState() => _McpPortSheetState();
}

class _McpPortSheetState extends State<_McpPortSheet> {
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
      Navigator.of(context).pop(port);
    } catch (e) {
      setState(() => _error = safeMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return TallyModalScaffold(
      key: const Key('mcp_port_dialog'),
      title: '监听端口',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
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
              labelText: '端口号（1024–65535）',
              hintText: '$defaultMcpPort',
              errorText: _error,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '修改端口后会立即尝试重新监听；若端口被占用，将自动恢复原端口运行。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
              height: 1.4,
            ),
          ),
        ],
      ),
      actions: [
        TallySoftButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('mcp_port_save_button'),
          onPressed: _submit,
          child: const Text('保存'),
        ),
      ],
    );
  }
}
