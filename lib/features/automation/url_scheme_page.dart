import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';
import '../../data/automation/url_scheme_service.dart';
import '../../domain/rules/url_scheme_rules.dart';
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

/// Standalone documentation, copyable templates, and live in-app URL Scheme
/// tester (`F-033`).
///
/// Embedded inside `ExternalIntegrationHubPage` via [UrlSchemeBodyView]; also
/// kept directly mountable for standalone widget tests.
class UrlSchemePage extends StatelessWidget {
  const UrlSchemePage({super.key, this.onNavigateRoute});

  /// Optional override for route navigation in tests; defaults to `GoRouter.maybeOf(context)`.
  final void Function(String route)? onNavigateRoute;

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    return Scaffold(
      appBar: AppBar(
        scrolledUnderElevation: isDesktop ? 0 : null,
        title: const Text('快捷链接'),
      ),
      body: UrlSchemeBodyView(onNavigateRoute: onNavigateRoute),
    );
  }
}

/// Reusable URL Scheme body view shared by [UrlSchemePage] and
/// `ExternalIntegrationHubPage`.
class UrlSchemeBodyView extends ConsumerStatefulWidget {
  const UrlSchemeBodyView({super.key, this.onNavigateRoute});

  final void Function(String route)? onNavigateRoute;

  @override
  ConsumerState<UrlSchemeBodyView> createState() => _UrlSchemeBodyViewState();
}

class _UrlSchemeBodyViewState extends ConsumerState<UrlSchemeBodyView>
    with AutomaticKeepAliveClientMixin {
  late final TextEditingController _uriController;
  final CommandIds _commandIds = CommandIds();
  int _nonce = 0;

  bool _executing = false;
  UrlSchemeExecutionResult? _lastResult;
  String? _lastError;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _uriController = TextEditingController(
      text: urlSchemeTemplates[4].tallyIsleUri,
    );
  }

  @override
  void dispose() {
    _uriController.dispose();
    super.dispose();
  }

  Future<void> _copyText(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('已复制$label链接')));
  }

  Future<void> _executeTestUri() async {
    final uriText = _uriController.text.trim();
    setState(() {
      _executing = true;
      _lastError = null;
      _lastResult = null;
    });
    try {
      final service = await ref.read(urlSchemeServiceProvider.future);
      final commandId = _commandIds.forPayload(['url-test', _nonce++, uriText]);
      final result = await service.executeUri(uriText, commandId: commandId);
      if (!mounted) return;
      setState(() => _lastResult = result);

      // Refresh desktop widget snapshot if a record or draft was written.
      if (result.wroteRecord || result.createdDraftId != null) {
        final widgetService = await ref.read(
          widgetSnapshotServiceProvider.future,
        );
        await widgetService.syncToPlatform();
        ref.invalidate(widgetSnapshotProvider);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _lastError = safeMessage(e));
    } finally {
      if (mounted) setState(() => _executing = false);
    }
  }

  void _openTargetRoute(String route) {
    final callback = widget.onNavigateRoute;
    if (callback != null) {
      callback(route);
      return;
    }
    final router = GoRouter.maybeOf(context);
    if (router != null) {
      const rootShellPaths = <String>{'/', '/stats', '/assets', '/me'};
      final path = Uri.tryParse(route)?.path ?? route;
      if (rootShellPaths.contains(path)) {
        router.go(route);
      } else {
        router.push(route);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isOhos = DesktopAdaptive.isOhos(context);
    final badgeLabel = isOhos
        ? 'HarmonyOS 原生已接入'
        : (isDesktop ? '在线调试与协议解析' : '系统级协议已接入');
    final listView = ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _TonalCard(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.link, color: scheme.primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            '外部协议支持',
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          Container(
                            key: const Key('url_scheme_platform_badge'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.primaryContainer,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              badgeLabel,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onPrimaryContainer,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Text(
                  '帐屿全平台支持外部协议头 tallyisle://（Android / iOS / HarmonyOS / Windows / macOS / Linux 系统级协议唤起均已原生接入），'
                  '可通过快捷指令、用机场景自动化、桌面自动化脚本或外部应用一键跳转页面或直接静默记账。',
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        _TonalCard(
          key: const Key('url_scheme_tester_card'),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '在线调试器',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('url_scheme_test_input'),
                  controller: _uriController,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: '输入或选择待执行的 URL 链接',
                    hintText: 'tallyisle://addbill?type=0&money=18.50',
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TallySoftButton.icon(
                        key: const Key('url_scheme_execute_button'),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        onPressed: _executing ? null : _executeTestUri,
                        icon: const Icon(Icons.play_arrow, size: 18),
                        label: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            _executing ? '执行中…' : '立即执行',
                            maxLines: 1,
                            softWrap: false,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TallySoftButton.icon(
                        key: const Key('url_scheme_copy_current_button'),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        onPressed: () =>
                            _copyText(_uriController.text.trim(), '当前调试'),
                        icon: const Icon(Icons.copy, size: 18),
                        label: const FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text('复制链接', maxLines: 1, softWrap: false),
                        ),
                      ),
                    ),
                  ],
                ),
                if (_lastError != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    key: const Key('url_scheme_result_error'),
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.errorContainer,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      _lastError!,
                      style: TextStyle(
                        color: theme.colorScheme.onErrorContainer,
                      ),
                    ),
                  ),
                ],
                if (_lastResult != null) ...[
                  const SizedBox(height: 12),
                  _ExecutionResultBanner(
                    result: _lastResult!,
                    onOpenRoute: () {
                      const draftsHubRoute = '/automation/auto-bill?tab=drafts';
                      final rawTarget = _lastResult!.targetRoute;
                      final target = rawTarget == autoBillDraftsRoute
                          ? draftsHubRoute
                          : (rawTarget ??
                                (_lastResult!.createdDraftId != null
                                    ? draftsHubRoute
                                    : null));
                      if (target != null) {
                        _openTargetRoute(target);
                      }
                    },
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),
        Text(
          '常用调用模板',
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.bold,
          ),
        ),
        const SizedBox(height: 8),
        for (var i = 0; i < urlSchemeTemplates.length; i++) ...[
          _TemplateCard(
            index: i,
            template: urlSchemeTemplates[i],
            onFill: (uri) => setState(() {
              _uriController.text = uri;
              _lastError = null;
              _lastResult = null;
            }),
            onCopy: _copyText,
          ),
          const SizedBox(height: 8),
        ],
        const SizedBox(height: 12),
        const _ParameterDocsCard(),
      ],
    );

    return KeyedSubtree(
      key: const Key('url_scheme_page'),
      child: isDesktop
          ? Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: listView,
              ),
            )
          : listView,
    );
  }
}

class _ExecutionResultBanner extends StatelessWidget {
  const _ExecutionResultBanner({required this.result, this.onOpenRoute});

  final UrlSchemeExecutionResult result;
  final VoidCallback? onOpenRoute;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasNavTarget =
        result.targetRoute != null || result.createdDraftId != null;
    final statusTitle = result.wroteRecord
        ? '已成功写入账单（ID: ${result.createdRecordId}）'
        : result.createdDraftId != null
        ? '已智能识别并加入待确认账单（#${result.createdDraftId}）'
        : '解析成功：目标路由 ${result.targetRoute ?? '内部动作'}';
    return Container(
      key: const Key('url_scheme_result_success'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            statusTitle,
            style: TextStyle(
              color: theme.colorScheme.onSecondaryContainer,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (result.resolvedBookId != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '生效账本 ID：${result.resolvedBookId}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSecondaryContainer,
                ),
              ),
            ),
          if (hasNavTarget && onOpenRoute != null) ...[
            const SizedBox(height: 8),
            TextButton.icon(
              key: const Key('url_scheme_open_route_button'),
              onPressed: onOpenRoute,
              icon: const Icon(Icons.open_in_new, size: 16),
              label: Text(
                result.createdDraftId != null ||
                        result.targetRoute == autoBillDraftsRoute ||
                        result.targetRoute == '/automation/auto-bill?tab=drafts'
                    ? '查看待确认账单'
                    : '前往目标页面',
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TemplateCard extends StatelessWidget {
  const _TemplateCard({
    required this.index,
    required this.template,
    required this.onFill,
    required this.onCopy,
  });

  final int index;
  final UrlSchemeTemplate template;
  final ValueChanged<String> onFill;
  final Future<void> Function(String text, String label) onCopy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final monoFamily = _platformMonoFontFamily(context);
    return _TonalCard(
      key: Key('url_template_card_$index'),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              template.title,
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 4),
            Text(template.description, style: theme.textTheme.bodySmall),
            const SizedBox(height: 8),
            SelectableText(
              template.tallyIsleUri,
              style: theme.textTheme.bodySmall?.copyWith(
                fontFamily: monoFamily,
                fontFamilyFallback: _monoFontFallbackChain,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                ActionChip(
                  key: Key('url_template_fill_$index'),
                  visualDensity: isDesktop ? null : VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: EdgeInsets.symmetric(horizontal: isDesktop ? 8 : 4),
                  labelStyle: theme.textTheme.labelSmall,
                  avatar: const Icon(Icons.bolt_outlined, size: 15),
                  label: const Text('填入调试'),
                  onPressed: () => onFill(template.tallyIsleUri),
                ),
                ActionChip(
                  key: Key('url_template_copy_$index'),
                  visualDensity: isDesktop ? null : VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: EdgeInsets.symmetric(horizontal: isDesktop ? 8 : 4),
                  labelStyle: theme.textTheme.labelSmall,
                  avatar: const Icon(Icons.copy, size: 15),
                  label: const Text('复制 tallyisle://'),
                  onPressed: () => onCopy(template.tallyIsleUri, '协议'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ParameterDocsCard extends StatelessWidget {
  const _ParameterDocsCard();

  static const _params = <(String, String)>[
    ('type', '账单类型：0 支出（默认）、1 收入、2 转账、3 报销、9 预收、16 预支'),
    ('money', '金额（最多两位小数，如 25.50；使用整数分精确计算）'),
    ('currency / curr', '原币种代码（如 CNY、USD、HKD；外币户自动按汇率折算）'),
    ('discount', '优惠金额（可选，支持支出/收入/转账还款立减，不大于 money）'),
    ('fee', '转账手续费（元，可选，type=2 时生成关联手续费记录）'),
    ('book', '账本名称或数字 ID（省略时写入当前默认账本）'),
    ('category', '分类名称、“父分类>子分类”路径或数字 ID'),
    ('asset1', '账户 / 转出账户名称或数字 ID'),
    ('asset2', '转入账户名称或数字 ID（type=2 转账必填）'),
    ('remark', '备注文本（可选，最长 2000 字）'),
    ('datetime', '时间（支持毫秒时间戳、YYYY-MM-DD HH:mm:ss 或 YYYYMMDDHHmmss）'),
    ('tags', '标签名称或 ID 列表（多个标签以英文或中文逗号分隔）'),
    ('exbudget / exstat', '传 1 或 true 时标记不计入预算 / 不计入收支统计'),
    ('showsheet', '传 1 或 true 时改为拉起记账编辑页确认，不直接静默入账'),
    ('text (smartbill)', '口语短句、支付通知或短信原文（如 早饭包子8.5微信）'),
    ('clipboard (smartbill)', '传 1 时拉起智能核对页并读取一次剪贴板（仅主动点击生效）'),
    ('mode (smartbill)', 'auto（熟店自动入账否则待确认）| draft（暂存待确认）| confirm（打开核对）'),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final monoFamily = _platformMonoFontFamily(context);
    return _TonalCard(
      key: const Key('url_scheme_docs_card'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'addbill / newbill 参数说明',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 12),
            for (final (name, desc) in _params)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 112,
                      child: Text(
                        name,
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.bold,
                          fontFamily: monoFamily,
                          fontFamilyFallback: _monoFontFallbackChain,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text(desc, style: theme.textTheme.bodySmall),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 无边框柔和色调卡片（16dp 圆角）。
class _TonalCard extends StatelessWidget {
  const _TonalCard({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: isDark
          ? scheme.surfaceContainerLow
          : Color.lerp(
              scheme.surfaceContainerLow,
              scheme.surfaceContainer,
              0.55,
            )!,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: child,
    );
  }
}
