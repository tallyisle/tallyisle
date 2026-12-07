import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../domain/rules/app_settings_rules.dart';
import '../attachments/attachment_providers.dart'
    show billAttachmentServiceProvider;
import '../common/common.dart';
import '../settings/settings_providers.dart'
    show appSettingsProvider, appSettingsServiceProvider;
import 'receipt_diy_providers.dart';

enum _BudgetHintChoice { off, auto, monthly, yearly }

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
  bool _isReordering = false;
  int _saveSeq = 0;
  DiyToolbarConfig? _optimisticConfig;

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
      _isReordering = false;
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

  static _BudgetHintChoice _choiceFor(AppSettings? settings) {
    final enabled = settings?.showRecordBudgetHint ?? true;
    if (!enabled) return _BudgetHintChoice.off;
    final mode = settings?.recordBudgetHintMode ?? RecordBudgetHintMode.auto;
    return switch (mode) {
      RecordBudgetHintMode.auto => _BudgetHintChoice.auto,
      RecordBudgetHintMode.monthly => _BudgetHintChoice.monthly,
      RecordBudgetHintMode.yearly => _BudgetHintChoice.yearly,
    };
  }

  void _applyBudgetHintChoice(AppSettings current, _BudgetHintChoice choice) {
    final next = switch (choice) {
      _BudgetHintChoice.off => current.copyWith(showRecordBudgetHint: false),
      _BudgetHintChoice.auto => current.copyWith(
        showRecordBudgetHint: true,
        recordBudgetHintMode: RecordBudgetHintMode.auto,
      ),
      _BudgetHintChoice.monthly => current.copyWith(
        showRecordBudgetHint: true,
        recordBudgetHintMode: RecordBudgetHintMode.monthly,
      ),
      _BudgetHintChoice.yearly => current.copyWith(
        showRecordBudgetHint: true,
        recordBudgetHintMode: RecordBudgetHintMode.yearly,
      ),
    };
    if (next == current) return;
    _saveAppSettings(next);
  }

  Widget _buildReorderableRow(
    BuildContext context, {
    required DiyToolbarItem item,
    required int index,
    required bool isDesktop,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final action = item.action;

    final dragHandle = ReorderableDragStartListener(
      index: index,
      enabled: !_busy,
      child: MouseRegion(
        cursor: _busy ? SystemMouseCursors.basic : SystemMouseCursors.grab,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
          child: Icon(
            Icons.drag_handle_rounded,
            key: Key('diy-drag-handle-${action.key}'),
            size: 20,
            color: scheme.onSurfaceVariant,
          ),
        ),
      ),
    );

    final rowContent = Material(
      color: Colors.transparent,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    action.label,
                    style: theme.textTheme.bodyLarge?.copyWith(
                      fontSize: 15,
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    action.description,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            dragHandle,
          ],
        ),
      ),
    );

    if (isDesktop) {
      return ReorderableDragStartListener(
        key: ValueKey('diy-row-${action.key}'),
        index: index,
        enabled: !_busy,
        child: rowContent,
      );
    }
    return ReorderableDelayedDragStartListener(
      key: ValueKey('diy-row-${action.key}'),
      index: index,
      enabled: !_busy,
      child: rowContent,
    );
  }

  Widget _buildSortableCard(
    BuildContext context, {
    required DiyToolbarConfig config,
    required List<DiyToolbarItem> sortableItems,
    required bool isDesktop,
  }) {
    if (!_isReordering) {
      return TallySettingsCard(
        key: const Key('diy-toolbar-list'),
        children: [
          for (final item in sortableItems)
            TallySwitchRow(
              rowKey: ValueKey('diy-row-${item.action.key}'),
              switchKey: Key('diy-switch-${item.action.key}'),
              title: item.action.label,
              subtitle: item.action.description,
              value: item.enabled,
              onChanged: _busy
                  ? null
                  : (enabled) =>
                        _persist(config.setEnabled(item.action, enabled)),
            ),
        ],
      );
    }

    return TallySettingsCard.child(
      key: const Key('diy-toolbar-list'),
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: ReorderableListView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        buildDefaultDragHandles: false,
        onReorderStart: (_) {
          if (!isDesktop) {
            HapticFeedback.selectionClick();
          }
        },
        proxyDecorator: (child, index, animation) => Material(
          elevation: 4,
          color: tallyCardColor(context),
          borderRadius: BorderRadius.circular(12),
          child: child,
        ),
        itemCount: sortableItems.length,
        onReorderItem: (oldIndex, newIndex) {
          if (_busy || oldIndex == newIndex) return;
          _persist(config.moveSortableItem(oldIndex, newIndex));
        },
        itemBuilder: (context, index) => _buildReorderableRow(
          context,
          item: sortableItems[index],
          index: index,
          isDesktop: isDesktop,
        ),
      ),
    );
  }

  Widget _buildBudgetHintSection(BuildContext context) {
    final settings = ref.watch(appSettingsProvider).value;
    final enabled = settings?.showRecordBudgetHint ?? true;
    final mode = settings?.recordBudgetHintMode ?? RecordBudgetHintMode.auto;

    return TallySettingsSection(
      title: '预算提示',
      children: [
        TallyValueNavRow(
          rowKey: const Key('setting_show_record_budget_hint_switch'),
          title: '记账页预算提示',
          subtitle: enabled ? _budgetModeDescription(mode) : '已关闭记一笔面板实时预算进度提示',
          value: !enabled ? '已关闭' : mode.label,
          valueTone: !enabled ? TallyValueTone.muted : TallyValueTone.neutral,
          enabled: !_busy && settings != null,
          subPageBuilder: (_) => TallyInlineSubPage(
            id: 'record-budget-hint',
            title: '记账页预算提示',
            builder: (_) => Consumer(
              builder: (context, ref, _) {
                final live = ref.watch(appSettingsProvider).value ?? settings;
                return TallyOptionListPage<_BudgetHintChoice>(
                  options: [
                    const TallyOptionItem<_BudgetHintChoice>(
                      key: Key('budget_hint_option_off'),
                      value: _BudgetHintChoice.off,
                      label: '已关闭',
                      subtitle: '已关闭记一笔面板实时预算进度提示',
                    ),
                    TallyOptionItem<_BudgetHintChoice>(
                      key: const Key('budget_hint_option_auto'),
                      value: _BudgetHintChoice.auto,
                      label: RecordBudgetHintMode.auto.label,
                      subtitle: _budgetModeDescription(
                        RecordBudgetHintMode.auto,
                      ),
                    ),
                    TallyOptionItem<_BudgetHintChoice>(
                      key: const Key('budget_hint_option_monthly'),
                      value: _BudgetHintChoice.monthly,
                      label: RecordBudgetHintMode.monthly.label,
                      subtitle: _budgetModeDescription(
                        RecordBudgetHintMode.monthly,
                      ),
                    ),
                    TallyOptionItem<_BudgetHintChoice>(
                      key: const Key('budget_hint_option_yearly'),
                      value: _BudgetHintChoice.yearly,
                      label: RecordBudgetHintMode.yearly.label,
                      subtitle: _budgetModeDescription(
                        RecordBudgetHintMode.yearly,
                      ),
                    ),
                  ],
                  selectedValue: _choiceFor(live),
                  onSelected: (choice) {
                    if (live == null) return;
                    _applyBudgetHintChoice(live, choice);
                  },
                );
              },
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

    return TallyInlineStackScaffold(
      rootTitle: '记账工具栏自定义',
      subPageMaxContentWidth: 760,
      rootActions: [
        TextButton(
          key: const Key('diy-toolbar-reset-btn'),
          onPressed: _busy || !configAsync.hasValue
              ? null
              : () => _resetAll(configAsync.requireValue),
          child: const Text('恢复默认'),
        ),
      ],
      body: asyncBody(configAsync, (rawConfig) {
        final config = _optimisticConfig ?? rawConfig;
        final sortableItems = config.sortableItems;
        final fixedItems = config.fixedSwitchItems;

        final list = ListView(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 28),
          children: [
            TallySettingsSection.cards(
              title: '工具栏项目',
              trailing: TallySoftButton(
                key: const Key('diy-toolbar-reorder-toggle-btn'),
                compact: true,
                onPressed: _busy
                    ? null
                    : () => setState(() => _isReordering = !_isReordering),
                child: Text(_isReordering ? '完成' : '调整顺序'),
              ),
              caption: '账户与日期时间固定在工具栏最前常驻',
              cards: [
                _buildSortableCard(
                  context,
                  config: config,
                  sortableItems: sortableItems,
                  isDesktop: isDesktop,
                ),
              ],
            ),
            const SizedBox(height: 16),
            TallySettingsSection.cards(
              key: const Key('diy-fixed-switches-section'),
              title: '记账辅助',
              cards: [
                TallySettingsCard(
                  key: const Key('diy-fixed-switches-card'),
                  children: [
                    for (final item in fixedItems)
                      TallySwitchRow(
                        rowKey: ValueKey('diy-row-${item.action.key}'),
                        switchKey: Key('diy-switch-${item.action.key}'),
                        title: item.action.label,
                        subtitle: item.action.description,
                        value: item.enabled,
                        onChanged: _busy
                            ? null
                            : (enabled) => _persist(
                                config.setEnabled(item.action, enabled),
                              ),
                      ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 16),
            _buildBudgetHintSection(context),
          ],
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
