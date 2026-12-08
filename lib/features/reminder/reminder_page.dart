import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../core/failure.dart';
import '../../domain/rules/reminder_rules.dart';
import '../../platform/notifications.dart';
import '../common/common.dart';
import 'reminder_providers.dart';

const _uuid = Uuid();

class ReminderPage extends ConsumerStatefulWidget {
  const ReminderPage({super.key});

  @override
  ConsumerState<ReminderPage> createState() => _ReminderPageState();
}

class _ReminderPageState extends ConsumerState<ReminderPage>
    with WidgetsBindingObserver {
  final _ids = CommandIds();
  bool _savingDueSettings = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      ref
        ..invalidate(reminderNotificationPermissionProvider)
        ..invalidate(reminderDeliveryDiagnosticsProvider);
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _handleEnablePermission() async {
    try {
      final service = await ref.read(reminderServiceProvider.future);
      final granted = await service.requestNotificationPermission();
      if (!granted) {
        await service.openNotificationSettings();
      }
      if (mounted) {
        ref
          ..invalidate(reminderNotificationPermissionProvider)
          ..invalidate(reminderDeliveryDiagnosticsProvider);
      }
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _handleOpenExactAlarmSettings() async {
    try {
      final service = await ref.read(reminderServiceProvider.future);
      await service.openExactAlarmSettings();
      if (mounted) {
        ref.invalidate(reminderDeliveryDiagnosticsProvider);
      }
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _handleOpenBatterySettings() async {
    try {
      final service = await ref.read(reminderServiceProvider.future);
      await service.openBatteryOptimizationSettings();
      if (mounted) {
        ref.invalidate(reminderDeliveryDiagnosticsProvider);
      }
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _handleOpenAutostartSettings() async {
    try {
      final service = await ref.read(reminderServiceProvider.future);
      await service.openAutostartSettings();
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _openEditor({ReminderItem? existing}) async {
    await showTallyAdaptiveSheetOrDialog<bool>(
      context: context,
      builder: (_) => _ReminderEditorDialog(existing: existing),
    );
  }

  Future<void> _openDueScheduleSheet(DueReminderSettings current) async {
    await showTallyAdaptiveSheetOrDialog<bool>(
      context: context,
      builder: (_) => _DueScheduleSheet(initialSettings: current),
    );
  }

  Future<void> _updateDueSettings(DueReminderSettings next) async {
    if (_savingDueSettings) return;
    setState(() => _savingDueSettings = true);
    try {
      final service = await ref.read(reminderServiceProvider.future);
      await service.saveDueReminderSettings(
        commandId: _uuid.v4(),
        settings: next,
      );
    } catch (e) {
      _showMessage(safeMessage(e));
    } finally {
      if (mounted) {
        setState(() => _savingDueSettings = false);
      }
    }
  }

  Future<void> _confirmAndDelete(ReminderItem item) async {
    final confirmed = await confirm(
      context,
      title: '确认删除此提醒？',
      message: '删除后将不再按时发送「${item.displayTime}」的记账提醒。',
      ok: '删除',
    );
    if (!confirmed || !mounted) return;
    try {
      final service = await ref.read(reminderServiceProvider.future);
      await service.deleteReminder(
        commandId: _ids.forPayload(['delete-reminder', item.id]),
        id: item.id,
      );
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final remindersAsync = ref.watch(remindersProvider);
    final permissionAsync = ref.watch(reminderNotificationPermissionProvider);
    final diagnosticsAsync = ref.watch(reminderDeliveryDiagnosticsProvider);
    final dueSettingsAsync = ref.watch(dueReminderSettingsProvider);
    final dueCountsAsync = ref.watch(dueReminderCountsProvider);

    final diagnostics =
        diagnosticsAsync.value ?? const ReminderDeliveryDiagnostics();
    final notificationsEnabled = permissionAsync.maybeWhen(
      data: (enabled) => enabled,
      orElse: () => diagnostics.notificationsEnabled,
    );
    final showPermissionBanner = !notificationsEnabled;
    final dueSettings = dueSettingsAsync.value ?? DueReminderSettings.defaults;
    final dueCounts = dueCountsAsync.value ?? DueReminderCounts.zero;

    final bodyContent = asyncBody(remindersAsync, (items) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(
          kTallyPageHorizontalPadding,
          12,
          kTallyPageHorizontalPadding,
          28,
        ),
        children: [
          if (showPermissionBanner) ...[
            _PermissionBanner(onEnablePressed: _handleEnablePermission),
            const SizedBox(height: 12),
          ],
          if (diagnostics.needsAndroidDeliveryProtection) ...[
            _AndroidDeliveryProtectionCard(
              diagnostics: diagnostics,
              onOpenExactAlarm: _handleOpenExactAlarmSettings,
              onOpenBatteryOptimization: _handleOpenBatterySettings,
              onOpenAutostart: _handleOpenAutostartSettings,
            ),
            const SizedBox(height: 12),
          ],
          if (diagnostics.hasLimitedDeliveryNotice) ...[
            _LimitedEnvironmentBanner(diagnostics: diagnostics),
            const SizedBox(height: 12),
          ],
          _DailyReminderSectionCard(
            items: items,
            onAdd: () => unawaited(_openEditor()),
            onEdit: (item) => unawaited(_openEditor(existing: item)),
            onDelete: (item) => unawaited(_confirmAndDelete(item)),
          ),
          const SizedBox(height: 16),
          _DueReminderSectionCard(
            settings: dueSettings,
            counts: dueCounts,
            busy: _savingDueSettings,
            onChanged: (next) => unawaited(_updateDueSettings(next)),
            onOpenSchedule: () => unawaited(_openDueScheduleSheet(dueSettings)),
          ),
        ],
      );
    });

    return Scaffold(
      key: const Key('reminder_page'),
      appBar: AppBar(title: const Text('记账提醒')),
      body: isDesktop
          ? Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 780),
                child: bodyContent,
              ),
            )
          : bodyContent,
    );
  }
}

class _DailyReminderSectionCard extends StatelessWidget {
  const _DailyReminderSectionCard({
    required this.items,
    required this.onAdd,
    required this.onEdit,
    required this.onDelete,
  });

  final List<ReminderItem> items;
  final VoidCallback onAdd;
  final ValueChanged<ReminderItem> onEdit;
  final ValueChanged<ReminderItem> onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return TallySettingsSection(
      key: const Key('daily_reminder_card'),
      title: '每日记账提醒',
      trailing: TallySoftButton.icon(
        key: const Key('add_reminder_fab'),
        compact: true,
        onPressed: onAdd,
        icon: const Icon(Icons.add, size: 18),
        label: const Text('新建提醒'),
      ),
      children: items.isEmpty
          ? [
              InkWell(
                key: const Key('reminder_empty_state'),
                onTap: onAdd,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 54),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '暂未添加每日定时提醒',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodyLarge?.copyWith(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w500,
                                  color: scheme.onSurface,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '点此添加每日定时记账提醒',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  height: 1.35,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Icon(
                          Icons.chevron_right_rounded,
                          size: 20,
                          color: scheme.onSurfaceVariant.withValues(
                            alpha: 0.72,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ]
          : [
              for (final item in items)
                _DailyReminderTile(
                  item: item,
                  onEdit: () => onEdit(item),
                  onDelete: () => onDelete(item),
                ),
            ],
    );
  }
}

class _DailyReminderTile extends StatelessWidget {
  const _DailyReminderTile({
    required this.item,
    required this.onEdit,
    required this.onDelete,
  });

  final ReminderItem item;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return InkWell(
      key: Key('reminder_item_${item.id}'),
      onTap: onEdit,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 54),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 6, 10),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.displayTime,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      item.displayTip,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    key: Key('edit_reminder_${item.id}'),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.edit_outlined, size: 20),
                    tooltip: '编辑',
                    onPressed: onEdit,
                  ),
                  IconButton(
                    key: Key('delete_reminder_${item.id}'),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.delete_outline, size: 20),
                    tooltip: '删除',
                    onPressed: onDelete,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DueReminderSectionCard extends StatelessWidget {
  const _DueReminderSectionCard({
    required this.settings,
    required this.counts,
    required this.busy,
    required this.onChanged,
    required this.onOpenSchedule,
  });

  final DueReminderSettings settings;
  final DueReminderCounts counts;
  final bool busy;
  final ValueChanged<DueReminderSettings> onChanged;
  final VoidCallback onOpenSchedule;

  String _creditSubtitle() {
    final n = counts.pendingCreditAccountCount;
    if (n > 0) {
      return '当前 $n 个信用账户有已出账待还账单';
    }
    return '账单出账且未还清时提醒，还清后自动取消';
  }

  String _depositSubtitle() {
    final n = counts.runningFixedDepositCount;
    if (n > 0) {
      return '当前 $n 笔定期存款进行中';
    }
    return '进行中的定期存款临近到期日时提醒';
  }

  String _debtSubtitle() {
    final n = counts.datedActiveDebtCount;
    if (n > 0) {
      return '当前 $n 笔未结清借贷已设到期日';
    }
    return '已设置约定到期日且未结清时提醒';
  }

  String _periodicSubtitle() {
    final n = counts.activePeriodicRuleCount;
    if (n > 0) {
      return '当前 $n 条周期规则进行中，打开应用也会自动补记';
    }
    return '到达计划执行日时提醒，打开应用也会自动补记';
  }

  @override
  Widget build(BuildContext context) {
    return TallySettingsSection.cards(
      key: const Key('due_reminder_card'),
      title: '账务到期提醒',
      caption: '退回后台或关闭窗口后仍由系统准点提醒；开启隐私隐藏时通知正文不显示具体金额',
      cards: [
        TallySettingsCard(
          children: [
            TallySwitchRow(
              switchKey: const Key('due_credit_repay_switch'),
              title: '信用账户还款提醒',
              subtitle: _creditSubtitle(),
              value: settings.creditRepayEnabled,
              enabled: !busy,
              onChanged: (val) =>
                  onChanged(settings.copyWith(creditRepayEnabled: val)),
            ),
            TallySwitchRow(
              switchKey: const Key('due_fixed_deposit_switch'),
              title: '定期存款到期提醒',
              subtitle: _depositSubtitle(),
              value: settings.fixedDepositEnabled,
              enabled: !busy,
              onChanged: (val) =>
                  onChanged(settings.copyWith(fixedDepositEnabled: val)),
            ),
            TallySwitchRow(
              switchKey: const Key('due_debt_switch'),
              title: '借贷到期提醒',
              subtitle: _debtSubtitle(),
              value: settings.debtDueEnabled,
              enabled: !busy,
              onChanged: (val) =>
                  onChanged(settings.copyWith(debtDueEnabled: val)),
            ),
            TallySwitchRow(
              switchKey: const Key('due_periodic_switch'),
              title: '周期记账执行提醒',
              subtitle: _periodicSubtitle(),
              value: settings.periodicEnabled,
              enabled: !busy,
              onChanged: (val) =>
                  onChanged(settings.copyWith(periodicEnabled: val)),
            ),
          ],
        ),
        TallySettingsCard(
          children: [
            TallyValueNavRow(
              rowKey: const Key('due_reminder_schedule_tile'),
              title: '提醒时间与提前天数',
              value: settings.scheduleSummaryLabel,
              enabled: !busy,
              onTap: onOpenSchedule,
            ),
          ],
        ),
      ],
    );
  }
}

class _PermissionBanner extends StatelessWidget {
  const _PermissionBanner({required this.onEnablePressed});

  final Future<void> Function() onEnablePressed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: const Key('reminder_permission_banner'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
      ),
      child: Row(
        children: [
          Icon(
            Icons.notifications_off_outlined,
            color: scheme.onSecondaryContainer,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              '系统通知权限未开启，到点后可能无法收到记账或到期提醒',
              style: TextStyle(
                color: scheme.onSecondaryContainer,
                fontSize: 13,
              ),
            ),
          ),
          const SizedBox(width: 8),
          TallySoftButton(
            key: const Key('reminder_permission_action'),
            compact: true,
            onPressed: () => unawaited(onEnablePressed()),
            child: const Text('去开启'),
          ),
        ],
      ),
    );
  }
}

class _AndroidDeliveryProtectionCard extends StatelessWidget {
  const _AndroidDeliveryProtectionCard({
    required this.diagnostics,
    required this.onOpenExactAlarm,
    required this.onOpenBatteryOptimization,
    required this.onOpenAutostart,
  });

  final ReminderDeliveryDiagnostics diagnostics;
  final Future<void> Function() onOpenExactAlarm;
  final Future<void> Function() onOpenBatteryOptimization;
  final Future<void> Function() onOpenAutostart;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Card(
      key: const Key('reminder_android_protection_card'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: tallyCardColor(context),
      shape: _tonalCardShape,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.shield_outlined, size: 20, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '后台准时送达保护',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '开启系统精确闹钟与电池无限制策略后，划掉后台进程仍可准点发出提醒。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (!diagnostics.exactAlarmGranted)
                  TallySoftButton.icon(
                    key: const Key('reminder_exact_alarm_action'),
                    compact: true,
                    onPressed: () => unawaited(onOpenExactAlarm()),
                    icon: const Icon(Icons.alarm_on_outlined, size: 16),
                    label: const Text('开启精确闹钟'),
                  ),
                if (!diagnostics.ignoringBatteryOptimizations)
                  TallySoftButton.icon(
                    key: const Key('reminder_battery_opt_action'),
                    compact: true,
                    onPressed: () => unawaited(onOpenBatteryOptimization()),
                    icon: const Icon(Icons.battery_saver_outlined, size: 16),
                    label: const Text('设为电池无限制'),
                  ),
                if (diagnostics.canOpenOemAutostart)
                  TallySoftButton.icon(
                    key: const Key('reminder_autostart_action'),
                    compact: true,
                    onPressed: () => unawaited(onOpenAutostart()),
                    icon: const Icon(Icons.rocket_launch_outlined, size: 16),
                    label: const Text('自启动设置'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _LimitedEnvironmentBanner extends StatelessWidget {
  const _LimitedEnvironmentBanner({required this.diagnostics});

  final ReminderDeliveryDiagnostics diagnostics;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final copy = diagnostics.isSandboxedLinux
        ? '当前运行在受限沙箱环境中，关闭窗口后可能无法调用宿主系统定时器；安装系统原生包可支持退出后准点提醒。'
        : '系统尚未授予后台代理提醒权限，退出后台后可能无法准点弹窗；可在系统设置中检查提醒权限。';

    return Container(
      key: const Key('reminder_limited_env_banner'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
      ),
      child: Row(
        children: [
          Icon(Icons.info_outline, size: 20, color: scheme.onSurfaceVariant),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              copy,
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}

class _DueScheduleSheet extends ConsumerStatefulWidget {
  const _DueScheduleSheet({required this.initialSettings});

  final DueReminderSettings initialSettings;

  @override
  ConsumerState<_DueScheduleSheet> createState() => _DueScheduleSheetState();
}

class _DueScheduleSheetState extends ConsumerState<_DueScheduleSheet> {
  final _ids = CommandIds();
  late int _advanceDaysMode;
  late final TextEditingController _hourController;
  late final TextEditingController _minuteController;
  String? _errorMessage;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    final current =
        ref.read(dueReminderSettingsProvider).value ?? widget.initialSettings;
    _advanceDaysMode = current.advanceDaysMode;
    final t = current.remindTime;
    _hourController = TextEditingController(text: two(t.hour));
    _minuteController = TextEditingController(text: two(t.minute));
  }

  @override
  void dispose() {
    _hourController.dispose();
    _minuteController.dispose();
    super.dispose();
  }

  Future<void> _pickViaSystemClock() async {
    final currentHour = (int.tryParse(_hourController.text.trim()) ?? 9).clamp(
      0,
      23,
    );
    final currentMinute = (int.tryParse(_minuteController.text.trim()) ?? 0)
        .clamp(0, 59);
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: currentHour, minute: currentMinute),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: true),
        child: child ?? const SizedBox.shrink(),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _hourController.text = two(picked.hour);
      _minuteController.text = two(picked.minute);
      _errorMessage = null;
    });
  }

  Future<void> _save() async {
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _errorMessage = null;
    });

    try {
      final parsedHour = int.tryParse(_hourController.text.trim());
      final parsedMinute = int.tryParse(_minuteController.text.trim());
      if (parsedHour == null || parsedMinute == null) {
        throw const Failure(FailureCode.validation, '到期提醒时间无效');
      }
      final validTime = ReminderTime(parsedHour, parsedMinute);
      final latest =
          ref.read(dueReminderSettingsProvider).value ?? widget.initialSettings;
      final updated = latest
          .copyWith(
            remindMinuteOfDay: validTime.minuteOfDay,
            advanceDaysMode: _advanceDaysMode,
          )
          .validated();

      final service = await ref.read(reminderServiceProvider.future);
      await service.saveDueReminderSettings(
        commandId: _ids.forPayload([
          'save-due-schedule',
          updated.remindMinuteOfDay,
          updated.advanceDaysMode,
        ]),
        settings: updated,
      );

      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _errorMessage = safeMessage(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final scheme = Theme.of(context).colorScheme;

    return TallyModalScaffold(
      key: const Key('due_schedule_sheet'),
      title: '提醒时间与提前天数',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TallyOptionListPage<int>(
            sectionTitle: '提前提醒时机',
            scrollable: false,
            popOnSelect: false,
            padding: EdgeInsets.zero,
            selectedValue: _advanceDaysMode,
            options: [
              TallyOptionItem<int>(
                key: const Key('due_advance_days_option_0'),
                value: 0,
                label: '到期当天',
                subtitle: '仅在还款日或到期日当天发送一次提醒',
                enabled: !_submitting,
              ),
              TallyOptionItem<int>(
                key: const Key('due_advance_days_option_1'),
                value: 1,
                label: '提前 1 天与当天',
                subtitle: '在提前 1 天与到期日当天各提醒一次',
                enabled: !_submitting,
              ),
              TallyOptionItem<int>(
                key: const Key('due_advance_days_option_3'),
                value: 3,
                label: '提前 3 天与当天',
                subtitle: '在提前 3 天与到期日当天各提醒一次',
                enabled: !_submitting,
              ),
            ],
            onSelected: (mode) {
              setState(() {
                _advanceDaysMode = mode;
                _errorMessage = null;
              });
            },
          ),
          const SizedBox(height: 14),
          Text(
            '统一提醒时间（24 小时制）',
            style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Flexible(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minWidth: 52,
                          maxWidth: isDesktop ? 84 : 72,
                        ),
                        child: TextField(
                          key: const Key('due_hour_input'),
                          controller: _hourController,
                          enabled: !_submitting,
                          keyboardType: TextInputType.number,
                          textAlign: TextAlign.center,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly,
                            LengthLimitingTextInputFormatter(2),
                          ],
                          decoration: isDesktop
                              ? const InputDecoration(labelText: '时')
                              : const InputDecoration(
                                  labelText: '时',
                                  isDense: true,
                                ),
                          onChanged: (_) {
                            if (_errorMessage != null) {
                              setState(() => _errorMessage = null);
                            }
                          },
                        ),
                      ),
                    ),
                    Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: isDesktop ? 10 : 8,
                      ),
                      child: Text(
                        ':',
                        style: TextStyle(
                          fontSize: isDesktop ? 20 : 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    Flexible(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minWidth: 52,
                          maxWidth: isDesktop ? 84 : 72,
                        ),
                        child: TextField(
                          key: const Key('due_minute_input'),
                          controller: _minuteController,
                          enabled: !_submitting,
                          keyboardType: TextInputType.number,
                          textAlign: TextAlign.center,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly,
                            LengthLimitingTextInputFormatter(2),
                          ],
                          decoration: isDesktop
                              ? const InputDecoration(labelText: '分')
                              : const InputDecoration(
                                  labelText: '分',
                                  isDense: true,
                                ),
                          onChanged: (_) {
                            if (_errorMessage != null) {
                              setState(() => _errorMessage = null);
                            }
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                key: const Key('due_clock_picker_button'),
                icon: const Icon(Icons.access_time),
                tooltip: '拨盘选择时间',
                onPressed: _submitting
                    ? null
                    : () => unawaited(_pickViaSystemClock()),
              ),
            ],
          ),
          if (_errorMessage != null) ...[
            const SizedBox(height: 10),
            Text(
              _errorMessage!,
              key: const Key('due_schedule_dialog_error'),
              style: TextStyle(color: scheme.error, fontSize: 13),
            ),
          ],
        ],
      ),
      actions: [
        TallySoftButton(
          key: const Key('cancel_due_schedule_button'),
          onPressed: _submitting ? null : () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('save_due_schedule_button'),
          onPressed: _submitting ? null : () => unawaited(_save()),
          child: Text(_submitting ? '保存中…' : '保存'),
        ),
      ],
    );
  }
}

class _ReminderEditorDialog extends ConsumerStatefulWidget {
  const _ReminderEditorDialog({this.existing});

  final ReminderItem? existing;

  @override
  ConsumerState<_ReminderEditorDialog> createState() =>
      _ReminderEditorDialogState();
}

class _ReminderEditorDialogState extends ConsumerState<_ReminderEditorDialog> {
  final _ids = CommandIds();
  late final TextEditingController _hourController;
  late final TextEditingController _minuteController;
  late final TextEditingController _tipController;
  String? _errorMessage;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    final initialHour = widget.existing?.time.hour ?? 20;
    final initialMinute = widget.existing?.time.minute ?? 0;
    _hourController = TextEditingController(text: two(initialHour));
    _minuteController = TextEditingController(text: two(initialMinute));
    // CE-RE-05: preserve blank customTip as '' in edit dialog rather than prefilling default copy.
    _tipController = TextEditingController(
      text: widget.existing?.customTip ?? '',
    );
  }

  @override
  void dispose() {
    _hourController.dispose();
    _minuteController.dispose();
    _tipController.dispose();
    super.dispose();
  }

  Future<void> _pickViaSystemClock() async {
    final currentHour = (int.tryParse(_hourController.text.trim()) ?? 20).clamp(
      0,
      23,
    );
    final currentMinute = (int.tryParse(_minuteController.text.trim()) ?? 0)
        .clamp(0, 59);
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: currentHour, minute: currentMinute),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: true),
        child: child ?? const SizedBox.shrink(),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _hourController.text = two(picked.hour);
      _minuteController.text = two(picked.minute);
      _errorMessage = null;
    });
  }

  Future<void> _save() async {
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _errorMessage = null;
    });

    try {
      final parsedHour = int.tryParse(_hourController.text.trim());
      final parsedMinute = int.tryParse(_minuteController.text.trim());
      if (parsedHour == null || parsedMinute == null) {
        throw const Failure(FailureCode.validation, '提醒时间无效');
      }
      final validTime = ReminderTime(parsedHour, parsedMinute);

      final service = await ref.read(reminderServiceProvider.future);
      final rawTip = _tipController.text;
      final existing = widget.existing;

      if (existing == null) {
        await service.createReminder(
          commandId: _ids.forPayload([
            'create-reminder',
            validTime.hour,
            validTime.minute,
            rawTip,
          ]),
          hour: validTime.hour,
          minute: validTime.minute,
          tip: rawTip,
        );
      } else {
        await service.updateReminder(
          commandId: _ids.forPayload([
            'update-reminder',
            existing.id,
            validTime.hour,
            validTime.minute,
            rawTip,
          ]),
          id: existing.id,
          hour: validTime.hour,
          minute: validTime.minute,
          tip: rawTip,
        );
      }

      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _errorMessage = safeMessage(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isEdit = widget.existing != null;
    return TallyModalScaffold(
      title: isEdit ? '编辑记账提醒' : '新建记账提醒',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '提醒时间（每天 24 小时制）',
            style: TextStyle(
              fontSize: 13,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              SizedBox(
                width: isDesktop ? 84 : 68,
                child: TextField(
                  key: const Key('reminder_hour_input'),
                  controller: _hourController,
                  enabled: !_submitting,
                  keyboardType: TextInputType.number,
                  textAlign: TextAlign.center,
                  inputFormatters: [
                    FilteringTextInputFormatter.digitsOnly,
                    LengthLimitingTextInputFormatter(2),
                  ],
                  decoration: isDesktop
                      ? const InputDecoration(labelText: '时')
                      : const InputDecoration(labelText: '时', isDense: true),
                  onChanged: (_) {
                    if (_errorMessage != null) {
                      setState(() => _errorMessage = null);
                    }
                  },
                ),
              ),
              if (isDesktop)
                const SizedBox(
                  height: 48,
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 10),
                    child: Center(
                      child: Text(
                        ':',
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                )
              else
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8),
                  child: Text(
                    ':',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                  ),
                ),
              SizedBox(
                width: isDesktop ? 84 : 68,
                child: TextField(
                  key: const Key('reminder_minute_input'),
                  controller: _minuteController,
                  enabled: !_submitting,
                  keyboardType: TextInputType.number,
                  textAlign: TextAlign.center,
                  inputFormatters: [
                    FilteringTextInputFormatter.digitsOnly,
                    LengthLimitingTextInputFormatter(2),
                  ],
                  decoration: isDesktop
                      ? const InputDecoration(labelText: '分')
                      : const InputDecoration(labelText: '分', isDense: true),
                  onChanged: (_) {
                    if (_errorMessage != null) {
                      setState(() => _errorMessage = null);
                    }
                  },
                ),
              ),
              const Spacer(),
              IconButton(
                key: const Key('reminder_clock_picker_button'),
                icon: const Icon(Icons.access_time),
                tooltip: '拨盘选择时间',
                onPressed: _submitting
                    ? null
                    : () => unawaited(_pickViaSystemClock()),
              ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('reminder_tip_input'),
            controller: _tipController,
            enabled: !_submitting,
            maxLength: 60,
            decoration: const InputDecoration(
              labelText: '提醒文案（可选）',
              hintText: defaultReminderTip,
              counterText: '',
            ),
            onChanged: (_) {
              if (_errorMessage != null) {
                setState(() => _errorMessage = null);
              }
            },
          ),
          if (_errorMessage != null) ...[
            const SizedBox(height: 10),
            Text(
              _errorMessage!,
              key: const Key('reminder_dialog_error'),
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
                fontSize: 13,
              ),
            ),
          ],
        ],
      ),
      actions: [
        TallySoftButton(
          key: const Key('cancel_reminder_button'),
          onPressed: _submitting ? null : () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('save_reminder_button'),
          onPressed: _submitting ? null : () => unawaited(_save()),
          child: Text(_submitting ? '保存中…' : '保存'),
        ),
      ],
    );
  }
}

const RoundedRectangleBorder _tonalCardShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.all(Radius.circular(kTallyCardRadius)),
);
