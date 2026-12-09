import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../data/automation/url_scheme_service.dart';
import '../../domain/rules/url_scheme_rules.dart';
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

/// Standalone documentation, copyable templates, and live in-app URL Scheme
/// tester (`docs/modules/url-scheme-widgets.md` R1..R3).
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
    final isPopupModal = isCenteredModalPopupRoute(context);
    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('快捷链接'),
          actions: buildModalAppBarActions(context, isModal: isPopupModal),
        ),
        body: UrlSchemeBodyView(onNavigateRoute: onNavigateRoute),
      ),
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
    final books = ref.watch(booksProvider).value ?? const [];
    final resolvedBookName = _lastResult?.resolvedBookId == null
        ? null
        : books
              .where((b) => b.id == _lastResult!.resolvedBookId)
              .map((b) => b.name)
              .firstOrNull;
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
                      child: Text(
                        '外部协议支持',
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Text(
                  '全平台（Android / iOS / HarmonyOS / Windows / macOS / Linux）均支持 tallyisle:// 快捷链接，可配合快捷指令、用机场景或自动化脚本快速打开页面或记账。',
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
                    resolvedBookName: resolvedBookName,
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

String _friendlyTargetRouteLabel(String? route) {
  if (route == null || route.trim().isEmpty) return '应用页面';
  final path = Uri.tryParse(route)?.path ?? route;
  return switch (path) {
    '/' => '账单明细',
    '/calendar' => '收支日历',
    '/stats' => '统计总览',
    '/assets' => '资产总览',
    '/me' => '更多',
    '/record/new' => '记一笔',
    '/reminders' => '记账提醒',
    '/periodic' => '周期记账',
    '/automation/ocr' => '识图记账',
    '/automation/smart-bill' => '智能识账',
    '/automation/auto-bill' => route.contains('tab=drafts') ? '待确认账单' : '智能记账',
    _ when path.startsWith('/assets/') => '账户详情',
    _ when path.startsWith('/deposits') => '定期存款',
    _ when path.startsWith('/debts/') => '借贷详情',
    _ => '目标页面',
  };
}

class _ExecutionResultBanner extends StatelessWidget {
  const _ExecutionResultBanner({
    required this.result,
    this.resolvedBookName,
    this.onOpenRoute,
  });

  final UrlSchemeExecutionResult result;
  final String? resolvedBookName;
  final VoidCallback? onOpenRoute;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasNavTarget =
        result.targetRoute != null || result.createdDraftId != null;
    final statusTitle = result.wroteRecord
        ? '已成功记入账单'
        : result.createdDraftId != null
        ? '已识别并加入待确认账单'
        : '链接解析成功，可前往「${_friendlyTargetRouteLabel(result.targetRoute)}」';
    return Container(
      key: const Key('url_scheme_result_success'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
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
          if (resolvedBookName != null && resolvedBookName!.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '所属账本：$resolvedBookName',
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
    ('type', '账单类型：支持填写 支出（默认）、收入、转账、报销、预收、预支'),
    ('money', '账单金额（最多两位小数，如 25.50）'),
    ('currency / curr', '币种代码（如 CNY、USD、HKD；外币账户自动按汇率折算）'),
    ('discount', '优惠减免金额（可选，支持支出、收入与转账还款立减）'),
    ('fee', '转账手续费（元，可选，仅转账时生效）'),
    ('book', '账本名称（省略时写入当前默认账本）'),
    ('category', '分类名称，支持“父分类>子分类”层级写法'),
    ('asset1', '资金账户或转出账户名称'),
    ('asset2', '转入账户名称（转账必填）'),
    ('remark', '备注说明（可选，最长 2000 字）'),
    ('datetime', '记账时间（如 2026-11-25 12:30:00，省略时取当前时间）'),
    ('tags', '标签名称列表（多个标签用逗号分隔）'),
    ('exbudget / exstat', '填 1 时标记为不计入预算或不计入收支统计'),
    ('showsheet', '填 1 时打开记一笔页面确认，不直接静默入账'),
    ('text (smartbill)', '口语短句、支付通知或短信原文（如 早饭包子8.5微信）'),
    ('clipboard (smartbill)', '填 1 时打开智能核对面板并读取一次剪贴板（仅主动点击生效）'),
    ('mode (smartbill)', 'auto（熟店自动入账，否则进入待确认）| draft（暂存待确认）| confirm（打开核对）'),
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
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: tallyCardColor(context),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyCardRadius),
      ),
      child: child,
    );
  }
}
