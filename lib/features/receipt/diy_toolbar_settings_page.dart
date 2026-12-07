import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../domain/rules/app_settings_rules.dart';
import '../attachments/attachment_providers.dart'
    show billAttachmentServiceProvider;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../settings/settings_providers.dart'
    show appSettingsProvider, appSettingsServiceProvider;
import 'receipt_diy_providers.dart';

/// Settings page for customizing the record-editor function toolbar (`F-036`, `/bkp/ARPFDAct`).
class DiyToolbarSettingsPage extends ConsumerStatefulWidget {
  const DiyToolbarSettingsPage({super.key});

  @override
  ConsumerState<DiyToolbarSettingsPage> createState() =>
      _DiyToolbarSettingsPageState();
}

class _DiyToolbarSettingsPageState
    extends ConsumerState<DiyToolbarSettingsPage> {
  final _ids = CommandIds();
  bool _busy = false;
  int _saveSeq = 0;
  DiyToolbarConfig? _optimisticConfig;

  static IconData _iconFor(DiyToolbarAction action) => switch (action) {
    DiyToolbarAction.tags => Icons.sell_outlined,
    DiyToolbarAction.images => Icons.photo_camera_back_outlined,
    DiyToolbarAction.discount => Icons.local_offer_outlined,
    DiyToolbarAction.location => Icons.place_outlined,
    DiyToolbarAction.excludeBudget => Icons.pie_chart_outline,
    DiyToolbarAction.excludeExIn => Icons.visibility_off_outlined,
    DiyToolbarAction.currency => Icons.currency_exchange,
    DiyToolbarAction.templates => Icons.bookmarks_outlined,
    DiyToolbarAction.frequentRemarks => Icons.comment_outlined,
    DiyToolbarAction.keypadMultiplyDivide => Icons.calculate_outlined,
    DiyToolbarAction.autoSelectFirstCategory => Icons.category_outlined,
  };

  Future<void> _persist(DiyToolbarConfig next) async {
    setState(() {
      _busy = true;
      _optimisticConfig = next;
    });
    try {
      final service = await ref.read(billAttachmentServiceProvider.future);
      final seq = _saveSeq++;
      await service.saveDiyToolbarConfig(
        commandId: _ids.forPayload(['ui-diy-toolbar', seq, next.toJson()]),
        config: next,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _optimisticConfig = null);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _optimisticConfig = null;
        });
      }
    }
  }

  Future<void> _saveAppSettings(AppSettings next) async {
    setState(() => _busy = true);
    try {
      final service = await ref.read(appSettingsServiceProvider.future);
      await service.saveSettings(
        commandId: _ids.forPayload([
          'ui-diy-budget-hint',
          _saveSeq++,
          next.recordBudgetHintMode.code,
          next.showRecordBudgetHint,
        ]),
        settings: next,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _resetAll(DiyToolbarConfig current) async {
    final reset = DiyToolbarConfig.defaults()
        .copyWithStyles(
          datePickerStyle: current.datePickerStyle,
          timePickerStyle: current.timePickerStyle,
        )
        .copyWithDefaultAccount(
          autoSelectDefaultAccount: current.autoSelectDefaultAccount,
          defaultAccountId: current.defaultAccountId,
        );
    setState(() {
      _busy = true;
      _optimisticConfig = reset;
    });
    try {
      final settingsService = await ref.read(appSettingsServiceProvider.future);
      final currentSettings = await settingsService.getSettings();
      if (!currentSettings.showRecordBudgetHint ||
          currentSettings.recordBudgetHintMode != RecordBudgetHintMode.auto) {
        await settingsService.saveSettings(
          commandId: _ids.forPayload(['ui-diy-budget-hint-reset', _saveSeq++]),
          settings: currentSettings.copyWith(
            showRecordBudgetHint: true,
            recordBudgetHintMode: RecordBudgetHintMode.auto,
          ),
        );
      }
      final service = await ref.read(billAttachmentServiceProvider.future);
      final seq = _saveSeq++;
      await service.saveDiyToolbarConfig(
        commandId: _ids.forPayload(['ui-diy-toolbar', seq, reset.toJson()]),
        config: reset,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _optimisticConfig = null);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _optimisticConfig = null;
        });
      }
    }
  }

  static String _budgetModeDescription(RecordBudgetHintMode mode) =>
      switch (mode) {
        RecordBudgetHintMode.auto => '优先显示月预算，未设月预算时自动回退年预算',
        RecordBudgetHintMode.monthly => '固定显示当前账期的月度分类或总预算进度',
        RecordBudgetHintMode.yearly => '固定显示当前账期的年度分类或总预算进度',
      };

  Widget _buildBudgetHintRows(BuildContext context, {required bool isDesktop}) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final settings = ref.watch(appSettingsProvider).value;
    final enabled = settings?.showRecordBudgetHint ?? true;
    final mode = settings?.recordBudgetHintMode ?? RecordBudgetHintMode.auto;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          visualDensity: isDesktop ? null : const VisualDensity(vertical: -1),
          contentPadding: const EdgeInsets.only(left: 16, right: 12),
          leading: const Icon(Icons.donut_small_outlined),
          title: const Text('记账页显示预算提示'),
          subtitle: const Text('在记一笔面板实时显示当前分类或总预算剩余进度'),
          onTap: _busy || settings == null
              ? null
              : () => _saveAppSettings(
                  settings.copyWith(showRecordBudgetHint: !enabled),
                ),
          trailing: Switch(
            key: const Key('setting_show_record_budget_hint_switch'),
            value: enabled,
            onChanged: _busy || settings == null
                ? null
                : (val) => _saveAppSettings(
                    settings.copyWith(showRecordBudgetHint: val),
                  ),
          ),
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: enabled
              ? Container(
                  key: const Key('setting_record_budget_panel'),
                  width: double.infinity,
                  margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: tallyNestedSurfaceColor(scheme),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SegmentedButton<RecordBudgetHintMode>(
                        key: const Key('setting_record_budget_mode_segmented'),
                        showSelectedIcon: false,
                        segments: [
                          for (final m in RecordBudgetHintMode.values)
                            ButtonSegment<RecordBudgetHintMode>(
                              value: m,
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  m.label,
                                  maxLines: 1,
                                  softWrap: false,
                                ),
                              ),
                            ),
                        ],
                        selected: <RecordBudgetHintMode>{mode},
                        onSelectionChanged: _busy || settings == null
                            ? null
                            : (selected) => _saveAppSettings(
                                settings.copyWith(
                                  recordBudgetHintMode: selected.first,
                                ),
                              ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _budgetModeDescription(mode),
                        key: const Key('setting_record_budget_mode_desc'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                )
              : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }

  static Color _groupColor(ColorScheme scheme, bool isDark) => isDark
      ? scheme.surfaceContainerLow
      : Color.lerp(scheme.surfaceContainerLow, scheme.surfaceContainer, 0.55)!;

  Widget _buildSectionHeader(
    BuildContext context, {
    required String title,
    String? subtitle,
    EdgeInsetsGeometry padding = const EdgeInsets.fromLTRB(20, 4, 20, 8),
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: padding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w600,
              color: scheme.onSurface,
            ),
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 2),
            Text(
              subtitle,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSortableRow(
    BuildContext context, {
    required DiyToolbarConfig config,
    required List<DiyToolbarItem> sortableItems,
    required int index,
    required bool isDesktop,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final item = sortableItems[index];
    final action = item.action;
    final isFirst = index == 0;
    final isLast = index == sortableItems.length - 1;
    const radius = Radius.circular(16);

    final tile = ListTile(
      visualDensity: isDesktop ? null : const VisualDensity(vertical: -1),
      contentPadding: const EdgeInsets.only(left: 16, right: 12),
      leading: isDesktop
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                MouseRegion(
                  cursor: _busy
                      ? SystemMouseCursors.basic
                      : SystemMouseCursors.grab,
                  child: Icon(
                    Icons.drag_handle_rounded,
                    key: Key('diy-drag-handle-${action.key}'),
                    size: 20,
                    color: scheme.outline,
                  ),
                ),
                const SizedBox(width: 10),
                Icon(_iconFor(action)),
              ],
            )
          : Icon(_iconFor(action)),
      title: Text(action.label),
      subtitle: Text(action.description),
      trailing: Switch(
        key: Key('diy-switch-${action.key}'),
        value: item.enabled,
        onChanged: _busy
            ? null
            : (enabled) => _persist(config.setEnabled(action, enabled)),
      ),
    );

    final grouped = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 1),
      child: Material(
        color: _groupColor(scheme, isDark),
        borderRadius: BorderRadius.vertical(
          top: isFirst ? radius : Radius.zero,
          bottom: isLast ? radius : Radius.zero,
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(mainAxisSize: MainAxisSize.min, children: [tile]),
      ),
    );

    if (isDesktop) {
      return ReorderableDragStartListener(
        key: ValueKey('diy-row-${action.key}'),
        index: index,
        enabled: !_busy,
        child: grouped,
      );
    }
    return ReorderableDelayedDragStartListener(
      key: ValueKey('diy-row-${action.key}'),
      index: index,
      enabled: !_busy,
      child: grouped,
    );
  }

  Widget _buildFixedSwitchesSection(
    BuildContext context, {
    required DiyToolbarConfig config,
    required List<DiyToolbarItem> fixedItems,
    required bool isDesktop,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    return Column(
      key: const Key('diy-fixed-switches-section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildSectionHeader(
          context,
          title: '记账辅助开关',
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Material(
            key: const Key('diy-fixed-switches-card'),
            color: _groupColor(scheme, isDark),
            borderRadius: BorderRadius.circular(16),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < fixedItems.length; i++) ...[
                  ListTile(
                    key: ValueKey('diy-row-${fixedItems[i].action.key}'),
                    visualDensity: isDesktop
                        ? null
                        : const VisualDensity(vertical: -1),
                    contentPadding: const EdgeInsets.only(left: 16, right: 12),
                    leading: Icon(_iconFor(fixedItems[i].action)),
                    title: Text(fixedItems[i].action.label),
                    subtitle: Text(fixedItems[i].action.description),
                    trailing: Switch(
                      key: Key('diy-switch-${fixedItems[i].action.key}'),
                      value: fixedItems[i].enabled,
                      onChanged: _busy
                          ? null
                          : (enabled) => _persist(
                              config.setEnabled(fixedItems[i].action, enabled),
                            ),
                    ),
                  ),
                ],
                _buildBudgetHintRows(context, isDesktop: isDesktop),
              ],
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final configAsync = ref.watch(diyToolbarConfigProvider);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isDesktopModal = isCenteredModalPopupRoute(context);

    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: !isDesktopModal,
        title: const Text('记账工具栏自定义'),
        scrolledUnderElevation: 0,
        actions: buildModalAppBarActions(
          context,
          isModal: isDesktopModal,
          actions: [
            TextButton(
              key: const Key('diy-toolbar-reset-btn'),
              onPressed: _busy || !configAsync.hasValue
                  ? null
                  : () => _resetAll(configAsync.requireValue),
              child: const Text('恢复默认'),
            ),
          ],
        ),
      ),
      body: asyncBody(configAsync, (rawConfig) {
        final config = _optimisticConfig ?? rawConfig;
        final sortableItems = config.sortableItems;
        final fixedItems = config.fixedSwitchItems;

        final list = ReorderableListView.builder(
          key: const Key('diy-toolbar-list'),
          buildDefaultDragHandles: false,
          padding: const EdgeInsets.only(top: 12, bottom: 24),
          header: _buildSectionHeader(
            context,
            title: '工具栏项目（可拖拽排序）',
            subtitle: '账户与日期时间固定在工具栏最前常驻',
          ),
          footer: _buildFixedSwitchesSection(
            context,
            config: config,
            fixedItems: fixedItems,
            isDesktop: isDesktop,
          ),
          onReorderStart: (_) {
            if (!isDesktop) {
              HapticFeedback.selectionClick();
            }
          },
          proxyDecorator: (child, index, animation) => Material(
            elevation: 6,
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(16),
            child: child,
          ),
          itemCount: sortableItems.length,
          onReorderItem: (oldIndex, newIndex) {
            if (_busy || oldIndex == newIndex) return;
            _persist(config.moveSortableItem(oldIndex, newIndex));
          },
          itemBuilder: (context, index) => _buildSortableRow(
            context,
            config: config,
            sortableItems: sortableItems,
            index: index,
            isDesktop: isDesktop,
          ),
        );
        if (!isDesktop) {
          return list;
        }
        return Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: list,
          ),
        );
      }),
    );
  }
}
