import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../platform/app_widgets.dart';
import '../../platform/files.dart';
import '../common/common.dart';
import 'automation_providers.dart';

/// Standalone live previews, snapshot refresh, and pin/add guide for Android
/// AppWidgets and HarmonyOS NEXT Form Kit service cards (`docs/modules/url-scheme-widgets.md` R4, R5).
///
/// Embedded inside `ExternalIntegrationHubPage` via [DesktopWidgetsBodyView];
/// also kept directly mountable for standalone widget tests.
class DesktopWidgetsPage extends StatefulWidget {
  const DesktopWidgetsPage({super.key});

  @override
  State<DesktopWidgetsPage> createState() => _DesktopWidgetsPageState();
}

class _DesktopWidgetsPageState extends State<DesktopWidgetsPage> {
  final GlobalKey<DesktopWidgetsBodyViewState> _bodyKey =
      GlobalKey<DesktopWidgetsBodyViewState>();
  bool _syncing = false;

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    return Scaffold(
      appBar: AppBar(
        scrolledUnderElevation: isDesktop ? 0 : null,
        title: const Text('桌面小组件'),
        actions: [
          IconButton(
            key: const Key('widget_sync_button'),
            tooltip: '刷新组件数据',
            onPressed: _syncing
                ? null
                : () => _bodyKey.currentState?.syncSnapshot(),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: DesktopWidgetsBodyView(
        key: _bodyKey,
        onSyncingChanged: (v) {
          if (_syncing != v && mounted) {
            setState(() => _syncing = v);
          }
        },
      ),
    );
  }
}

/// Reusable home-screen widgets body shared by [DesktopWidgetsPage] and
/// `ExternalIntegrationHubPage`.
class DesktopWidgetsBodyView extends ConsumerStatefulWidget {
  const DesktopWidgetsBodyView({super.key, this.onSyncingChanged});

  final ValueChanged<bool>? onSyncingChanged;

  @override
  ConsumerState<DesktopWidgetsBodyView> createState() =>
      DesktopWidgetsBodyViewState();
}

class DesktopWidgetsBodyViewState extends ConsumerState<DesktopWidgetsBodyView>
    with AutomaticKeepAliveClientMixin {
  bool _syncing = false;

  @override
  bool get wantKeepAlive => true;

  void _setSyncing(bool value) {
    _syncing = value;
    widget.onSyncingChanged?.call(value);
  }

  Future<void> syncSnapshot() async {
    if (_syncing) return;
    setState(() => _setSyncing(true));
    try {
      final bridge = ref.read(appWidgetBridgeProvider);
      final isOhos =
          DesktopAdaptive.isOhos(context) ||
          bridge.capability.reason.contains('HarmonyOS');
      final isSupported = bridge.capability.state == CapabilityState.available;
      final service = await ref.read(widgetSnapshotServiceProvider.future);
      await service.syncToPlatform();
      ref.invalidate(widgetSnapshotProvider);
      ref.invalidate(activeWidgetCountsProvider);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            isSupported
                ? (isOhos ? '已同步最新账本数据到桌面服务卡片' : '已同步最新账本数据到桌面小组件')
                : '已刷新小组件实时预览数据',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    } finally {
      if (mounted) setState(() => _setSyncing(false));
    }
  }

  Future<void> _pinWidget(DesktopWidgetKind kind) async {
    final isOhos =
        DesktopAdaptive.isOhos(context) ||
        ref
            .read(appWidgetBridgeProvider)
            .capability
            .reason
            .contains('HarmonyOS');
    try {
      final service = await ref.read(widgetSnapshotServiceProvider.future);
      final pinned = await service.requestPinWidget(kind);
      ref.invalidate(activeWidgetCountsProvider);
      if (!mounted) return;
      if (pinned) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已发起“${kind.title}”添加请求，请在系统弹窗中确认')),
        );
      } else if (isOhos) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请返回桌面双指捏合或长按“帐屿”图标 → 服务卡片，手动添加万能卡片')),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('当前桌面环境不支持直接固定，请长按手机桌面空白处手动添加“帐屿”小组件')),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final snapshotAsync = ref.watch(widgetSnapshotProvider);
    final countsAsync = ref.watch(activeWidgetCountsProvider);
    final bridge = ref.watch(appWidgetBridgeProvider);
    final capability = bridge.capability;
    final theme = Theme.of(context);
    final isDesktop = DesktopAdaptive.isDesktop(context);

    return KeyedSubtree(
      key: const Key('desktop_widgets_page'),
      child: asyncBody(snapshotAsync, (snapshot) {
        final counts = countsAsync.value ?? const <DesktopWidgetKind, int>{};
        final isWidgetSupported = capability.state == CapabilityState.available;
        final listView = ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (!isWidgetSupported)
              Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Container(
                  key: const Key('widget_capability_banner'),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: tallyNestedSurfaceColor(theme.colorScheme),
                    borderRadius: BorderRadius.circular(kTallyNestedRadius),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.info_outline,
                        size: 18,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          capability.reason,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            _WidgetPreviewSection(
              kind: DesktopWidgetKind.quickAdd,
              activeCount: counts[DesktopWidgetKind.quickAdd] ?? 0,
              description: '1×1 图标入口，点击直接打开记一笔。',
              onPin: isWidgetSupported
                  ? () => _pinWidget(DesktopWidgetKind.quickAdd)
                  : null,
              preview: const _QuickAddPreviewCard(),
            ),
            const SizedBox(height: 12),
            _WidgetPreviewSection(
              kind: DesktopWidgetKind.monthSummary,
              activeCount: counts[DesktopWidgetKind.monthSummary] ?? 0,
              description: '2×2 卡片实时展示当前账本本期支出、收入与预算剩余。',
              onPin: isWidgetSupported
                  ? () => _pinWidget(DesktopWidgetKind.monthSummary)
                  : null,
              preview: _MonthSummaryPreviewCard(snapshot: snapshot),
            ),
            const SizedBox(height: 12),
            _WidgetPreviewSection(
              kind: DesktopWidgetKind.monthBar,
              activeCount: counts[DesktopWidgetKind.monthBar] ?? 0,
              description: '4×1 横条同时展示本期支出、本期收入、今日支出与记账入口。',
              onPin: isWidgetSupported
                  ? () => _pinWidget(DesktopWidgetKind.monthBar)
                  : null,
              preview: _MonthBarPreviewCard(snapshot: snapshot),
            ),
            const SizedBox(height: 12),
            _WidgetPreviewSection(
              kind: DesktopWidgetKind.smartQuick,
              activeCount: counts[DesktopWidgetKind.smartQuick] ?? 0,
              description: '4×1 / 2×2 速记卡：显示待确认数量，一键直达记一笔、口语粘贴与识图。',
              onPin: isWidgetSupported
                  ? () => _pinWidget(DesktopWidgetKind.smartQuick)
                  : null,
              preview: _SmartQuickPreviewCard(snapshot: snapshot),
            ),
          ],
        );
        if (!isDesktop) return listView;
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 820),
            child: listView,
          ),
        );
      }),
    );
  }
}

class _WidgetPreviewSection extends StatelessWidget {
  const _WidgetPreviewSection({
    required this.kind,
    required this.activeCount,
    required this.description,
    required this.preview,
    required this.onPin,
  });

  final DesktopWidgetKind kind;
  final int activeCount;
  final String description;
  final Widget preview;
  final VoidCallback? onPin;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Card(
      key: Key('widget_section_${kind.wireKey}'),
      margin: EdgeInsets.zero,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: tallyCardColor(context),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyCardRadius),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      Text(
                        kind.title,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: tallyNestedSurfaceColor(scheme),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          kind.gridLabel,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (activeCount > 0)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: tallySoftButtonFillColor(scheme),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            '已添加 $activeCount',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.brightness == Brightness.dark
                                  ? scheme.onPrimaryContainer
                                  : scheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                TallySoftButton.icon(
                  key: Key('widget_pin_${kind.wireKey}'),
                  compact: true,
                  onPressed: onPin,
                  icon: Icon(
                    onPin != null
                        ? Icons.add_to_home_screen_rounded
                        : Icons.block_outlined,
                    size: 16,
                  ),
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      onPin != null ? '添加到桌面' : '当前平台不支持',
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              description,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 14),
            Container(
              key: Key('widget_stage_${kind.wireKey}'),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
              decoration: BoxDecoration(
                color: tallyNestedSurfaceColor(scheme),
                borderRadius: BorderRadius.circular(kTallyNestedRadius),
              ),
              alignment: Alignment.center,
              child: preview,
            ),
          ],
        ),
      ),
    );
  }
}

class _WidgetPreviewPalette {
  const _WidgetPreviewPalette._({
    required this.widgetSurfaceColor,
    required this.widgetBorderColor,
    required this.accentColor,
    required this.primaryTextColor,
    required this.bodyTextColor,
    required this.secondaryTextColor,
    required this.pillBgColor,
  });

  factory _WidgetPreviewPalette.of(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    return _WidgetPreviewPalette._(
      widgetSurfaceColor: isDark ? scheme.surfaceContainerHigh : scheme.surface,
      widgetBorderColor: scheme.outlineVariant.withValues(
        alpha: isDark ? 0.32 : 0.45,
      ),
      accentColor: scheme.primary,
      primaryTextColor: scheme.onSurface,
      bodyTextColor: scheme.onSurfaceVariant,
      secondaryTextColor: scheme.onSurfaceVariant,
      pillBgColor: tallySoftButtonFillColor(scheme),
    );
  }

  final Color widgetSurfaceColor;
  final Color widgetBorderColor;
  final Color accentColor;
  final Color primaryTextColor;
  final Color bodyTextColor;
  final Color secondaryTextColor;
  final Color pillBgColor;
}

class _QuickAddPreviewCard extends StatelessWidget {
  const _QuickAddPreviewCard();

  @override
  Widget build(BuildContext context) {
    final palette = _WidgetPreviewPalette.of(context);
    return Container(
      key: const Key('widget_preview_quick_add'),
      width: 88,
      height: 88,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: palette.widgetSurfaceColor,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: palette.widgetBorderColor),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: palette.pillBgColor,
                shape: BoxShape.circle,
              ),
              alignment: Alignment.center,
              child: Icon(
                Icons.add_rounded,
                size: 22,
                color: palette.accentColor,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '记一笔',
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: palette.primaryTextColor,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _formatWidgetMoney(String sym, String formatted) {
  if (formatted == '****') return '****';
  if (formatted.startsWith('-')) return '-$sym${formatted.substring(1)}';
  return '$sym$formatted';
}

class _MonthSummaryPreviewCard extends StatelessWidget {
  const _MonthSummaryPreviewCard({required this.snapshot});

  final WidgetSnapshotPayload snapshot;

  @override
  Widget build(BuildContext context) {
    final palette = _WidgetPreviewPalette.of(context);
    final sym = snapshot.currencySymbol;
    final secondaryText = snapshot.budgetRemainingFormatted != null
        ? '预算剩余 ${_formatWidgetMoney(sym, snapshot.budgetRemainingFormatted!)}'
        : '结余 ${_formatWidgetMoney(sym, snapshot.balanceFormatted)}';

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 272),
      child: Container(
        key: const Key('widget_preview_month_summary'),
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: palette.widgetSurfaceColor,
          borderRadius: BorderRadius.circular(kTallyCardRadius),
          border: Border.all(color: palette.widgetBorderColor),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${snapshot.bookName} · ${snapshot.periodLabel}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: palette.secondaryTextColor,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: palette.pillBgColor,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '+ 记一笔',
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: palette.accentColor,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              '本期支出',
              style: TextStyle(fontSize: 11, color: palette.secondaryTextColor),
            ),
            const SizedBox(height: 2),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                _formatWidgetMoney(sym, snapshot.expenseFormatted),
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: palette.primaryTextColor,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '收入 ${_formatWidgetMoney(sym, snapshot.incomeFormatted)} · $secondaryText',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: palette.bodyTextColor,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MonthBarPreviewCard extends StatelessWidget {
  const _MonthBarPreviewCard({required this.snapshot});

  final WidgetSnapshotPayload snapshot;

  @override
  Widget build(BuildContext context) {
    final palette = _WidgetPreviewPalette.of(context);
    final sym = snapshot.currencySymbol;
    final quickAddPill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: palette.pillBgColor,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        '+ 记一笔',
        maxLines: 1,
        softWrap: false,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: palette.accentColor,
        ),
      ),
    );

    return Container(
      key: const Key('widget_preview_month_bar'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: palette.widgetSurfaceColor,
        borderRadius: BorderRadius.circular(kTallyCardRadius),
        border: Border.all(color: palette.widgetBorderColor),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 360) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${snapshot.bookName} · 今日支出 ${_formatWidgetMoney(sym, snapshot.todayExpenseFormatted)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: palette.secondaryTextColor,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    quickAddPill,
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: _BarMetric(
                        label: '本期支出',
                        value: _formatWidgetMoney(
                          sym,
                          snapshot.expenseFormatted,
                        ),
                        palette: palette,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _BarMetric(
                        label: '本期收入',
                        value: _formatWidgetMoney(
                          sym,
                          snapshot.incomeFormatted,
                        ),
                        palette: palette,
                      ),
                    ),
                  ],
                ),
              ],
            );
          }
          return Row(
            children: [
              Expanded(
                child: _BarMetric(
                  label: '${snapshot.bookName}支出',
                  value: _formatWidgetMoney(sym, snapshot.expenseFormatted),
                  palette: palette,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _BarMetric(
                  label: '本期收入',
                  value: _formatWidgetMoney(sym, snapshot.incomeFormatted),
                  palette: palette,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _BarMetric(
                  label: '今日支出',
                  value: _formatWidgetMoney(
                    sym,
                    snapshot.todayExpenseFormatted,
                  ),
                  palette: palette,
                ),
              ),
              const SizedBox(width: 8),
              quickAddPill,
            ],
          );
        },
      ),
    );
  }
}

class _SmartQuickPreviewCard extends StatelessWidget {
  const _SmartQuickPreviewCard({required this.snapshot});

  final WidgetSnapshotPayload snapshot;

  @override
  Widget build(BuildContext context) {
    final palette = _WidgetPreviewPalette.of(context);
    final badgeText = snapshot.pendingDraftCount > 0
        ? '待确认 ${snapshot.pendingDraftCount}'
        : '无待确认';

    return Container(
      key: const Key('widget_preview_smart_quick'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: palette.widgetSurfaceColor,
        borderRadius: BorderRadius.circular(kTallyCardRadius),
        border: Border.all(color: palette.widgetBorderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  snapshot.bookName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: palette.primaryTextColor,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                badgeText,
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: palette.accentColor,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: _SmartActionPill(label: '+ 记一笔', palette: palette),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _SmartActionPill(label: '口语粘贴', palette: palette),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _SmartActionPill(label: '识图', palette: palette),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SmartActionPill extends StatelessWidget {
  const _SmartActionPill({required this.label, required this.palette});

  final String label;
  final _WidgetPreviewPalette palette;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
    decoration: BoxDecoration(
      color: palette.pillBgColor,
      borderRadius: BorderRadius.circular(10),
    ),
    alignment: Alignment.center,
    child: FittedBox(
      fit: BoxFit.scaleDown,
      child: Text(
        label,
        maxLines: 1,
        softWrap: false,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: palette.accentColor,
        ),
      ),
    ),
  );
}

class _BarMetric extends StatelessWidget {
  const _BarMetric({
    required this.label,
    required this.value,
    required this.palette,
  });

  final String label;
  final String value;
  final _WidgetPreviewPalette palette;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 11, color: palette.secondaryTextColor),
      ),
      const SizedBox(height: 2),
      FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Text(
          value,
          maxLines: 1,
          softWrap: false,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.bold,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: palette.primaryTextColor,
          ),
        ),
      ),
    ],
  );
}
