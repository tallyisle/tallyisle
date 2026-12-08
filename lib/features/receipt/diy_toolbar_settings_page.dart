import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/app_settings_rules.dart';
import '../attachments/attachment_providers.dart'
    show billAttachmentServiceProvider;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../settings/settings_providers.dart'
    show appSettingsProvider, appSettingsServiceProvider;
import 'receipt_diy_providers.dart';

enum _BudgetHintChoice { off, auto, monthly, yearly }

/// Recording preferences & toolbar customization page ("记账偏好", `F-036` / `F-038`).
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

  static String _recordTypeLabel(int type) => switch (type) {
    RecordType.income => '收入',
    RecordType.transfer => '转账',
    _ => '支出',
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
          'ui-diy-app-settings',
          _saveSeq++,
          next.toJson(),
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
      final nextSettings = currentSettings.copyWith(
        defaultRecordType: RecordType.expense,
        launchToQuickRecord: false,
        showBalanceChangeRecordOnHome: false,
        showRecordBudgetHint: true,
        recordBudgetHintMode: RecordBudgetHintMode.auto,
      );
      if (nextSettings != currentSettings) {
        await settingsService.saveSettings(
          commandId: _ids.forPayload(['ui-diy-prefs-reset', _saveSeq++]),
          settings: nextSettings,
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

  Future<void> _pickDefaultRecordType(AppSettings current) async {
    final picked = await showTallyOptionSheetOrDialog<int>(
      context: context,
      title: '“记一笔”默认类型',
      selectedValue: current.defaultRecordType,
      options: const [
        TallyOptionItem<int>(
          key: Key('default_record_type_expense'),
          value: RecordType.expense,
          label: '支出',
        ),
        TallyOptionItem<int>(
          key: Key('default_record_type_income'),
          value: RecordType.income,
          label: '收入',
        ),
        TallyOptionItem<int>(
          key: Key('default_record_type_transfer'),
          value: RecordType.transfer,
          label: '转账',
        ),
      ],
    );
    if (picked == null || picked == current.defaultRecordType || !mounted) {
      return;
    }
    await _saveAppSettings(current.copyWith(defaultRecordType: picked));
  }

  Future<void> _pickBudgetHintMode(AppSettings current) async {
    final picked = await showTallyOptionSheetOrDialog<_BudgetHintChoice>(
      context: context,
      title: '记账页预算提示',
      selectedValue: _choiceFor(current),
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
          subtitle: _budgetModeDescription(RecordBudgetHintMode.auto),
        ),
        TallyOptionItem<_BudgetHintChoice>(
          key: const Key('budget_hint_option_monthly'),
          value: _BudgetHintChoice.monthly,
          label: RecordBudgetHintMode.monthly.label,
          subtitle: _budgetModeDescription(RecordBudgetHintMode.monthly),
        ),
        TallyOptionItem<_BudgetHintChoice>(
          key: const Key('budget_hint_option_yearly'),
          value: _BudgetHintChoice.yearly,
          label: RecordBudgetHintMode.yearly.label,
          subtitle: _budgetModeDescription(RecordBudgetHintMode.yearly),
        ),
      ],
    );
    if (picked == null || !mounted) return;
    _applyBudgetHintChoice(current, picked);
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

  Widget _buildDefaultsAndDisplaySection(
    BuildContext context,
    AppSettings? settings,
  ) {
    final effective = settings ?? AppSettings.defaults;
    final canEditSettings = !_busy && settings != null;
    final budgetEnabled = effective.showRecordBudgetHint;
    final budgetMode = effective.recordBudgetHintMode;

    return TallySettingsSection.cards(
      title: '默认与显示',
      cards: [
        TallySettingsCard(
          children: [
            TallySwitchRow(
              switchKey: const Key('setting_launch_quick_record_switch'),
              title: '启动时直接打开记账页',
              subtitle: '冷启动直达记一笔，返回后回到明细',
              value: effective.launchToQuickRecord,
              onChanged: !canEditSettings
                  ? null
                  : (val) => _saveAppSettings(
                      effective.copyWith(launchToQuickRecord: val),
                    ),
            ),
            TallySwitchRow(
              switchKey: const Key('setting_show_balance_change_switch'),
              title: '明细显示余额调整记录',
              subtitle: '流水中展示余额调整，不计入收支',
              value: effective.showBalanceChangeRecordOnHome,
              onChanged: !canEditSettings
                  ? null
                  : (val) => _saveAppSettings(
                      effective.copyWith(showBalanceChangeRecordOnHome: val),
                    ),
            ),
          ],
        ),
        TallySettingsCard(
          children: [
            TallyValueNavRow(
              rowKey: const Key('setting_default_record_type_segmented'),
              title: '“记一笔”默认类型',
              value: _recordTypeLabel(effective.defaultRecordType),
              enabled: canEditSettings,
              onTap: () => _pickDefaultRecordType(effective),
            ),
            TallyValueNavRow(
              rowKey: const Key('setting_show_record_budget_hint_switch'),
              title: '记账页预算提示',
              subtitle: budgetEnabled
                  ? _budgetModeDescription(budgetMode)
                  : '已关闭记一笔面板实时预算进度提示',
              value: !budgetEnabled ? '已关闭' : budgetMode.label,
              valueTone: !budgetEnabled
                  ? TallyValueTone.muted
                  : TallyValueTone.neutral,
              enabled: canEditSettings,
              onTap: () => _pickBudgetHintMode(effective),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final configAsync = ref.watch(diyToolbarConfigProvider);
    final settings = ref.watch(appSettingsProvider).value;

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('记账偏好'),
          actions: buildModalAppBarActions(
            context,
            isModal: isPopupModal,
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

          final list = SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildDefaultsAndDisplaySection(context, settings),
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
              ],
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
      ),
    );
  }
}
