import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../core/failure.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/app_settings_rules.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../receipt/diy_toolbar_settings_page.dart';
import 'settings_providers.dart';

const _uuid = Uuid();

const List<String> _shortcutMonoFallback = <String>[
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

/// System & Home Settings page (`F-038`, `P-03`).
class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  bool _busy = false;

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _updateSettings(
    AppSettings next, {
    String? successMessage,
  }) async {
    setState(() => _busy = true);
    try {
      final svc = await ref.read(appSettingsServiceProvider.future);
      await svc.saveSettings(commandId: _uuid.v4(), settings: next);
      if (successMessage != null) {
        _toast(successMessage);
      }
    } on Failure catch (f) {
      _toast(f.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openCustomHexDialog(AppSettings current) async {
    final hex = await showTallyAdaptiveSheetOrDialog<String>(
      context: context,
      maxDialogWidth: 420,
      builder: (_) => _CustomThemeHexDialog(initialHex: current.themeSeedHex),
    );
    if (hex == null || !mounted) return;
    try {
      final updated = current.copyWith(themeSeedHex: hex);
      await _updateSettings(
        updated,
        successMessage: '主题色已更新为 #${updated.themeSeedHex}',
      );
    } on Failure catch (f) {
      _toast(f.message);
    }
  }

  Future<void> _confirmResetDefaults() async {
    final confirmed = await showTallyConfirmSheetOrDialog(
      context,
      title: '恢复默认设置',
      message: '将首页展示开关、默认记账类型与外观主题恢复为初始状态（不会影响账本数据或应用安全锁）。',
      okLabel: '恢复默认',
    );
    if (!confirmed || !mounted) return;
    setState(() => _busy = true);
    try {
      final svc = await ref.read(appSettingsServiceProvider.future);
      final current = await svc.getSettings();
      // Record budget hint prefs live in 记账工具栏自定义; keep them untouched.
      await svc.saveSettings(
        commandId: _uuid.v4(),
        settings: AppSettings.defaults.copyWith(
          showRecordBudgetHint: current.showRecordBudgetHint,
          recordBudgetHintMode: current.recordBudgetHintMode,
        ),
      );
      _toast('已恢复默认设置');
    } on Failure catch (f) {
      _toast(f.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settingsAsync = ref.watch(appSettingsProvider);
    final theme = Theme.of(context);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('系统与首页设置'),
          actions: buildModalAppBarActions(context, isModal: isPopupModal),
        ),
        body: settingsAsync.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (err, _) => Center(child: Text('读取设置失败：$err')),
          data: (settings) {
            final isPreset = themeSeedPresets.any(
              (p) => p.hex == settings.themeSeedHex,
            );

            final listView = ListView(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 32),
              children: [
                const _SectionHeader(title: '首页展示'),
                Card(
                  margin: EdgeInsets.zero,
                  elevation: 0,
                  surfaceTintColor: Colors.transparent,
                  clipBehavior: Clip.antiAlias,
                  color: _softCardColor(theme),
                  shape: _softCardShape,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SwitchListTile(
                        key: const Key('setting_show_asset_banner_switch'),
                        dense: true,
                        visualDensity: VisualDensity.compact,
                        contentPadding: const EdgeInsets.fromLTRB(14, 2, 12, 0),
                        secondary: const _SettingsIconBadge(
                          icon: Icons.account_balance_wallet_outlined,
                        ),
                        title: const Text('首页展示净资产概览卡片'),
                        subtitle: const Text('明细顶部展示净资产与负债汇总'),
                        value: settings.showHomeAssetSummaryBanner,
                        onChanged: _busy
                            ? null
                            : (val) => _updateSettings(
                                settings.copyWith(
                                  showHomeAssetSummaryBanner: val,
                                ),
                              ),
                      ),
                      SwitchListTile(
                        key: const Key('setting_show_budget_card_switch'),
                        dense: true,
                        visualDensity: VisualDensity.compact,
                        contentPadding: const EdgeInsets.fromLTRB(14, 0, 12, 0),
                        secondary: const _SettingsIconBadge(
                          icon: Icons.donut_large_outlined,
                        ),
                        title: const Text('首页展示本期预算进度'),
                        subtitle: const Text('明细顶部展示当期总预算进度'),
                        value: settings.showHomeBudgetCard,
                        onChanged: _busy
                            ? null
                            : (val) => _updateSettings(
                                settings.copyWith(showHomeBudgetCard: val),
                              ),
                      ),
                      SwitchListTile(
                        key: const Key('setting_show_balance_change_switch'),
                        dense: true,
                        visualDensity: VisualDensity.compact,
                        contentPadding: const EdgeInsets.fromLTRB(14, 0, 12, 0),
                        secondary: const _SettingsIconBadge(
                          icon: Icons.tune_rounded,
                        ),
                        title: const Text('首页显示余额调整记录'),
                        subtitle: const Text('流水中展示余额调整，不计入收支'),
                        value: settings.showBalanceChangeRecordOnHome,
                        onChanged: _busy
                            ? null
                            : (val) => _updateSettings(
                                settings.copyWith(
                                  showBalanceChangeRecordOnHome: val,
                                ),
                              ),
                      ),
                      SwitchListTile(
                        key: const Key('setting_show_badge_dots_switch'),
                        dense: true,
                        visualDensity: VisualDensity.compact,
                        contentPadding: const EdgeInsets.fromLTRB(14, 0, 12, 4),
                        secondary: const _SettingsIconBadge(
                          icon: Icons.notifications_none_rounded,
                        ),
                        title: const Text('显示角标红点'),
                        subtitle: const Text('导航栏与待处理项展示提示角标'),
                        value: settings.showBadgeDots,
                        onChanged: _busy
                            ? null
                            : (val) => _updateSettings(
                                settings.copyWith(showBadgeDots: val),
                              ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                const _SectionHeader(title: '记账偏好'),
                Card(
                  margin: EdgeInsets.zero,
                  elevation: 0,
                  surfaceTintColor: Colors.transparent,
                  clipBehavior: Clip.antiAlias,
                  color: _softCardColor(theme),
                  shape: _softCardShape,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                const _SettingsIconBadge(
                                  icon: Icons.edit_note_rounded,
                                ),
                                const SizedBox(width: 14),
                                Expanded(
                                  child: Text(
                                    '“记一笔”默认类型',
                                    style: theme.textTheme.bodyLarge?.copyWith(
                                      fontSize: 15,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            SizedBox(
                              width: double.infinity,
                              child: SegmentedButton<int>(
                                key: const Key(
                                  'setting_default_record_type_segmented',
                                ),
                                showSelectedIcon: false,
                                segments: const [
                                  ButtonSegment<int>(
                                    value: RecordType.expense,
                                    label: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        '支出',
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                    ),
                                    icon: Icon(
                                      Icons.remove_circle_outline,
                                      size: 18,
                                    ),
                                  ),
                                  ButtonSegment<int>(
                                    value: RecordType.income,
                                    label: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        '收入',
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                    ),
                                    icon: Icon(
                                      Icons.add_circle_outline,
                                      size: 18,
                                    ),
                                  ),
                                  ButtonSegment<int>(
                                    value: RecordType.transfer,
                                    label: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        '转账',
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                    ),
                                    icon: Icon(Icons.swap_horiz, size: 18),
                                  ),
                                ],
                                selected: <int>{settings.defaultRecordType},
                                onSelectionChanged: _busy
                                    ? null
                                    : (selected) => _updateSettings(
                                        settings.copyWith(
                                          defaultRecordType: selected.first,
                                        ),
                                      ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      SwitchListTile(
                        key: const Key('setting_launch_quick_record_switch'),
                        dense: true,
                        visualDensity: VisualDensity.compact,
                        contentPadding: const EdgeInsets.fromLTRB(14, 0, 12, 4),
                        secondary: const _SettingsIconBadge(
                          icon: Icons.bolt_outlined,
                        ),
                        title: const Text('启动时直接打开记账页'),
                        subtitle: const Text('冷启动直达记一笔，返回后回首页'),
                        value: settings.launchToQuickRecord,
                        onChanged: _busy
                            ? null
                            : (val) => _updateSettings(
                                settings.copyWith(launchToQuickRecord: val),
                              ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                        child: TallyFormTile(
                          key: const Key('nav_diy_toolbar_tile'),
                          leading: const _SettingsIconBadge(
                            icon: Icons.dashboard_customize_outlined,
                          ),
                          title: '记账工具栏自定义',
                          subtitle: '调整工具栏顺序，管理模板、常用备注与预算提示',
                          onTap: () {
                            if (DesktopAdaptive.useCenteredModalDialog(
                                  context,
                                ) ||
                                GoRouter.maybeOf(context) == null) {
                              pushDesktopModalOrMaterialRoute<void>(
                                context,
                                maxWidth: 760,
                                maxHeight: 700,
                                child: const DiyToolbarSettingsPage(),
                              );
                            } else {
                              context.push('/settings/diy-toolbar');
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                const _SectionHeader(title: '外观与主题'),
                Card(
                  margin: EdgeInsets.zero,
                  elevation: 0,
                  surfaceTintColor: Colors.transparent,
                  clipBehavior: Clip.antiAlias,
                  color: _softCardColor(theme),
                  shape: _softCardShape,
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            const _SettingsIconBadge(
                              icon: Icons.contrast_rounded,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                '深浅色模式',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: SegmentedButton<AppThemeModePreference>(
                            key: const Key('setting_theme_mode_segmented'),
                            showSelectedIcon: false,
                            segments: [
                              for (final mode in AppThemeModePreference.values)
                                ButtonSegment<AppThemeModePreference>(
                                  value: mode,
                                  label: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text(
                                      mode.label,
                                      maxLines: 1,
                                      softWrap: false,
                                    ),
                                  ),
                                ),
                            ],
                            selected: <AppThemeModePreference>{
                              settings.themeMode,
                            },
                            onSelectionChanged: _busy
                                ? null
                                : (selected) => _updateSettings(
                                    settings.copyWith(
                                      themeMode: selected.first,
                                    ),
                                  ),
                          ),
                        ),
                        const SizedBox(height: 16),
                        Row(
                          children: [
                            const _SettingsIconBadge(
                              icon: Icons.palette_outlined,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                '品牌与主题色板',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        LayoutBuilder(
                          builder: (context, constraints) {
                            const columns = 4;
                            const gap = 8.0;
                            final tileWidth =
                                ((constraints.maxWidth - gap * (columns - 1)) /
                                            columns -
                                        0.01)
                                    .clamp(0.0, double.infinity);
                            return Wrap(
                              key: const Key('theme_swatch_grid'),
                              spacing: gap,
                              runSpacing: gap,
                              children: [
                                for (final preset in themeSeedPresets)
                                  SizedBox(
                                    width: tileWidth,
                                    child: _ThemeSwatchTile(
                                      key: Key('theme_preset_${preset.hex}'),
                                      label: preset.name,
                                      color: Color(preset.argb32),
                                      selected:
                                          settings.themeSeedHex == preset.hex,
                                      onTap: _busy
                                          ? null
                                          : () => _updateSettings(
                                              settings.copyWith(
                                                themeSeedHex: preset.hex,
                                              ),
                                            ),
                                    ),
                                  ),
                                SizedBox(
                                  width: tileWidth,
                                  child: _ThemeSwatchTile(
                                    key: const Key('theme_custom_hex_chip'),
                                    label: '自定义',
                                    color: isPreset
                                        ? null
                                        : Color(settings.themeSeedArgb32),
                                    selected: !isPreset,
                                    custom: true,
                                    onTap: _busy
                                        ? null
                                        : () => _openCustomHexDialog(settings),
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                ),
                if (isDesktop) ...[
                  const SizedBox(height: 16),
                  const _SectionHeader(title: '桌面键盘快捷键'),
                  _DesktopShortcutsCard(
                    primaryMod: DesktopAdaptive.primaryModifierLabel(context),
                    altMod: DesktopAdaptive.altModifierLabel(context),
                  ),
                ],
                const SizedBox(height: 20),
                Center(
                  child: TallySoftButton.icon(
                    key: const Key('setting_reset_defaults_button'),
                    compact: true,
                    onPressed: _busy ? null : _confirmResetDefaults,
                    icon: const Icon(Icons.restart_alt_rounded, size: 17),
                    label: const Text('恢复默认设置'),
                  ),
                ),
              ],
            );

            if (isDesktop) {
              return Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 800),
                  child: listView,
                ),
              );
            }
            return listView;
          },
        ),
      ),
    );
  }
}

class _SettingsIconBadge extends StatelessWidget {
  const _SettingsIconBadge({required this.icon});

  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    return Container(
      width: 32,
      height: 32,
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: isDark ? 0.18 : 0.12),
        borderRadius: BorderRadius.circular(9),
      ),
      alignment: Alignment.center,
      child: Icon(icon, size: 18, color: scheme.primary),
    );
  }
}

final _softCardShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.circular(16),
);

Color _softCardColor(ThemeData theme) {
  final scheme = theme.colorScheme;
  return theme.brightness == Brightness.dark
      ? scheme.surfaceContainerLow
      : Color.lerp(scheme.surfaceContainerLow, scheme.surfaceContainer, 0.55)!;
}

class _DesktopShortcutsCard extends StatelessWidget {
  const _DesktopShortcutsCard({required this.primaryMod, required this.altMod});

  final String primaryMod;
  final String altMod;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final monoFamily = switch (theme.platform) {
      TargetPlatform.macOS || TargetPlatform.iOS => 'Menlo',
      TargetPlatform.windows => 'Consolas',
      _ => 'DejaVu Sans Mono',
    };
    final items = <({String label, String keys})>[
      (label: '新建记一笔', keys: '$primaryMod + N'),
      (label: '搜索账单', keys: '$primaryMod + F / K'),
      (label: '切换四大主栏目', keys: '$primaryMod + 1 .. 4'),
      (label: '切换账期（明细 / 日历 / 预算 / 统计）', keys: '$altMod + ← / → 或 [ / ]'),
      (label: '回到当期（明细 / 日历 / 预算 / 统计）', keys: 'T'),
      (label: '关闭弹窗 / 清空搜索返回', keys: 'Esc'),
      (label: '应用安全锁解锁', keys: '数字键 0–9 / Backspace'),
    ];

    return Card(
      key: const Key('desktop_shortcuts_card'),
      margin: EdgeInsets.zero,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _softCardColor(theme),
      shape: _softCardShape,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Column(
          children: [
            for (var i = 0; i < items.length; i++) ...[
              if (i > 0) const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        items[i].label,
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: tallyNestedSurfaceColor(scheme),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        items[i].keys,
                        style: theme.textTheme.labelMedium?.copyWith(
                          fontFamily: monoFamily,
                          fontFamilyFallback: _shortcutMonoFallback,
                          color: scheme.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Borderless 12dp swatch cell used by the 4x2 theme color grid.
class _ThemeSwatchTile extends StatelessWidget {
  const _ThemeSwatchTile({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.color,
    this.custom = false,
  });

  final String label;

  /// Swatch color; `null` renders the neutral multi-color custom dot.
  final Color? color;
  final bool selected;
  final bool custom;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final nested = tallyNestedSurfaceColor(scheme);
    final accent = color ?? scheme.primary;
    final background = selected
        ? Color.alphaBlend(
            accent.withValues(
              alpha: theme.brightness == Brightness.dark ? 0.28 : 0.16,
            ),
            nested,
          )
        : nested;
    final onDot = color == null
        ? scheme.onSurface
        : (ThemeData.estimateBrightnessForColor(color!) == Brightness.dark
              ? Colors.white
              : Colors.black87);
    const dotSize = 32.0;
    final dot = Container(
      width: dotSize,
      height: dotSize,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: color,
        gradient: color == null
            ? const SweepGradient(
                colors: <Color>[
                  Color(0xFFEF5350),
                  Color(0xFFFFCA28),
                  Color(0xFF66BB6A),
                  Color(0xFF42A5F5),
                  Color(0xFFAB47BC),
                  Color(0xFFEF5350),
                ],
              )
            : null,
      ),
      child: selected
          ? Icon(Icons.check_rounded, size: 20, color: onDot)
          : null,
    );
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: Material(
        color: background,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: dotSize + 4,
                  height: dotSize + 4,
                  child: Stack(
                    clipBehavior: Clip.none,
                    alignment: Alignment.center,
                    children: [
                      dot,
                      if (custom)
                        Positioned(
                          right: -2,
                          bottom: -2,
                          child: Container(
                            width: 16,
                            height: 16,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: scheme.surface,
                            ),
                            child: Icon(
                              Icons.palette_outlined,
                              size: 11,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 6),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    label,
                    maxLines: 1,
                    softWrap: false,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected
                          ? scheme.onSurface
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
      child: Text(
        title,
        style: theme.textTheme.labelMedium?.copyWith(
          color: scheme.onSurfaceVariant,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.3,
        ),
      ),
    );
  }
}

class _CustomThemeHexDialog extends StatefulWidget {
  const _CustomThemeHexDialog({required this.initialHex});

  final String initialHex;

  @override
  State<_CustomThemeHexDialog> createState() => _CustomThemeHexDialogState();
}

class _CustomThemeHexDialogState extends State<_CustomThemeHexDialog> {
  late final TextEditingController _hexCtrl;
  String? _errorText;
  Color? _previewColor;

  static Color? _tryParseHex(String raw) {
    try {
      final hex = normalizeThemeSeedHex(raw);
      return Color(0xFF000000 | int.parse(hex, radix: 16));
    } on Failure {
      return null;
    }
  }

  @override
  void initState() {
    super.initState();
    _hexCtrl = TextEditingController(text: widget.initialHex);
    _previewColor = _tryParseHex(widget.initialHex);
  }

  @override
  void dispose() {
    _hexCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    try {
      final normalized = normalizeThemeSeedHex(_hexCtrl.text);
      Navigator.of(context).pop(normalized);
    } on Failure catch (f) {
      setState(() => _errorText = f.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final field = TextField(
      key: const Key('theme_custom_hex_input'),
      controller: _hexCtrl,
      maxLength: 7,
      decoration: InputDecoration(
        labelText: '6 位十六进制颜色码',
        hintText: '例如 138EAA 或 #2E7D32',
        errorText: _errorText,
      ),
      onChanged: (value) => setState(() {
        _previewColor = _tryParseHex(value);
        _errorText = null;
      }),
      onSubmitted: (_) => _submit(),
    );
    final scheme = theme.colorScheme;
    final preview = Container(
      key: const Key('theme_custom_hex_preview'),
      width: 38,
      height: 38,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: _previewColor ?? tallyNestedSurfaceColor(scheme),
      ),
      child: _previewColor == null
          ? Icon(
              Icons.palette_outlined,
              size: 20,
              color: scheme.onSurfaceVariant,
            )
          : null,
    );
    final fieldRow = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(padding: const EdgeInsets.only(top: 9), child: preview),
        const SizedBox(width: 12),
        Expanded(child: field),
      ],
    );
    final cancelButton = TallySoftButton(
      onPressed: () => Navigator.of(context).pop(),
      child: const Text('取消'),
    );
    final confirmButton = FilledButton(
      key: const Key('theme_custom_hex_confirm_button'),
      onPressed: _submit,
      child: const Text('应用'),
    );

    return Padding(
      padding: EdgeInsets.fromLTRB(20, isDialog ? 16 : 12, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isDialog)
            Row(
              children: [
                Expanded(
                  child: Text(
                    '自定义主题色',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                CloseButton(onPressed: () => Navigator.of(context).pop()),
              ],
            )
          else
            Text(
              '自定义主题色',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          const SizedBox(height: 16),
          Flexible(child: SingleChildScrollView(child: fieldRow)),
          const SizedBox(height: 16),
          if (isDialog)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                cancelButton,
                const SizedBox(width: 10),
                confirmButton,
              ],
            )
          else
            Row(
              children: [
                Expanded(child: cancelButton),
                const SizedBox(width: 12),
                Expanded(child: confirmButton),
              ],
            ),
        ],
      ),
    );
  }
}
