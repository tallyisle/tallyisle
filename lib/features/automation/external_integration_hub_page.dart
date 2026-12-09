import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../common/desktop_modal_page.dart';
import 'desktop_widgets_page.dart';
import 'mcp_settings_page.dart';
import 'url_scheme_page.dart';

/// Multi-tab hub consolidating URL Scheme (`快捷链接`), MCP Server (`MCP 服务`),
/// and on Android / HarmonyOS, Home-Screen Widgets (`桌面小组件`)
/// (`docs/modules/url-scheme-widgets.md` R1..R5; `docs/modules/mcp-server.md` R1..R3).
class ExternalIntegrationHubPage extends ConsumerStatefulWidget {
  const ExternalIntegrationHubPage({
    super.key,
    this.initialTab = 0, // 0: 快捷链接, 1: MCP 服务, 2: 桌面小组件
    this.onNavigateRoute,
  });

  final int initialTab;
  final void Function(String route)? onNavigateRoute;

  @override
  ConsumerState<ExternalIntegrationHubPage> createState() =>
      _ExternalIntegrationHubPageState();
}

class _ExternalIntegrationHubPageState
    extends ConsumerState<ExternalIntegrationHubPage>
    with TickerProviderStateMixin {
  TabController? _tabController;
  final GlobalKey<DesktopWidgetsBodyViewState> _widgetsBodyKey =
      GlobalKey<DesktopWidgetsBodyViewState>();
  int _tabCount = 2;
  int _activeTabIndex = 0;
  bool _widgetsSyncing = false;

  void _syncController({required int nextCount, required int desiredIndex}) {
    final clampedIndex = (desiredIndex < 0 || desiredIndex >= nextCount)
        ? 0
        : desiredIndex;
    if (_tabController != null && _tabCount == nextCount) {
      if (_tabController!.index != clampedIndex) {
        _tabController!.animateTo(clampedIndex);
      }
      _activeTabIndex = clampedIndex;
      return;
    }
    _tabController?.removeListener(_handleTabChanged);
    _tabController?.dispose();
    _tabCount = nextCount;
    _activeTabIndex = clampedIndex;
    _tabController = TabController(
      length: nextCount,
      vsync: this,
      initialIndex: clampedIndex,
    )..addListener(_handleTabChanged);
  }

  void _handleTabChanged() {
    final controller = _tabController;
    if (controller == null) return;
    final next = controller.index;
    if (next != _activeTabIndex && mounted) {
      setState(() => _activeTabIndex = next);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final showWidgets = DesktopAdaptive.supportsMobileHomeWidgets(context);
    final nextCount = showWidgets ? 3 : 2;
    if (_tabController == null) {
      _syncController(nextCount: nextCount, desiredIndex: widget.initialTab);
    } else if (_tabCount != nextCount) {
      _syncController(nextCount: nextCount, desiredIndex: _activeTabIndex);
    }
  }

  @override
  void didUpdateWidget(covariant ExternalIntegrationHubPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialTab != widget.initialTab && _tabController != null) {
      _syncController(nextCount: _tabCount, desiredIndex: widget.initialTab);
    }
  }

  @override
  void dispose() {
    _tabController?.removeListener(_handleTabChanged);
    _tabController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);
    final showWidgets = _tabCount == 3;
    final controller = _tabController!;

    final tabBar = TabBar(
      controller: controller,
      tabs: [
        const Tab(
          key: Key('ext_hub_tab_url_scheme'),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('快捷链接', maxLines: 1, softWrap: false),
          ),
        ),
        const Tab(
          key: Key('ext_hub_tab_mcp'),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('MCP 服务', maxLines: 1, softWrap: false),
          ),
        ),
        if (showWidgets)
          const Tab(
            key: Key('ext_hub_tab_widgets'),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text('桌面小组件', maxLines: 1, softWrap: false),
            ),
          ),
      ],
    );

    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        key: const Key('external_integration_hub_page'),
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('外部联动与组件'),
          actions: buildModalAppBarActions(
            context,
            isModal: isPopupModal,
            actions: [
              if (showWidgets && _activeTabIndex == 2)
                IconButton(
                  key: const Key('widget_sync_button'),
                  tooltip: '刷新组件数据',
                  onPressed: _widgetsSyncing
                      ? null
                      : () => _widgetsBodyKey.currentState?.syncSnapshot(),
                  icon: const Icon(Icons.refresh),
                ),
            ],
          ),
          bottom: isDesktop
              ? PreferredSize(
                  preferredSize: tabBar.preferredSize,
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 820),
                      child: tabBar,
                    ),
                  ),
                )
              : tabBar,
        ),
        body: TabBarView(
          controller: controller,
          children: [
            UrlSchemeBodyView(onNavigateRoute: widget.onNavigateRoute),
            const McpSettingsBodyView(),
            if (showWidgets)
              DesktopWidgetsBodyView(
                key: _widgetsBodyKey,
                onSyncingChanged: (v) {
                  if (_widgetsSyncing != v && mounted) {
                    setState(() => _widgetsSyncing = v);
                  }
                },
              ),
          ],
        ),
      ),
    );
  }
}
