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

  static String _recordTypeLabel(int type) => switch (type) {
    RecordType.income => '收入',
    RecordType.transfer => '转账',
    _ => '支出',
  };

  static ThemeSeedPreset? _matchedThemePreset(String hex) {
    for (final preset in themeSeedPresets) {
      if (preset.hex == hex) return preset;
    }
    return null;
  }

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

  Future<void> _saveThemeSeedHex(String hex, {String? successMessage}) async {
    final current = ref.read(appSettingsProvider).value ?? AppSettings.defaults;
    await _updateSettings(
      current.copyWith(themeSeedHex: hex),
      successMessage: successMessage,
    );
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
    final isDesktop = DesktopAdaptive.isDesktop(context);

    return TallyInlineStackScaffold(
      rootTitle: '系统与首页设置',
      subPageMaxContentWidth: 800,
      body: settingsAsync.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (err, _) => Center(child: Text('读取设置失败：$err')),
        data: (settings) {
          final matchedPreset = _matchedThemePreset(settings.themeSeedHex);
          final listView = ListView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 32),
            children: [
              TallySettingsSection(
                title: '首页与启动',
                children: [
                  TallySwitchRow(
                    switchKey: const Key('setting_show_asset_banner_switch'),
                    title: '首页展示净资产概览卡片',
                    subtitle: '明细顶部展示净资产与负债汇总',
                    value: settings.showHomeAssetSummaryBanner,
                    onChanged: _busy
                        ? null
                        : (val) => _updateSettings(
                            settings.copyWith(showHomeAssetSummaryBanner: val),
                          ),
                  ),
                  TallySwitchRow(
                    switchKey: const Key('setting_show_budget_card_switch'),
                    title: '首页展示本期预算进度',
                    subtitle: '明细顶部展示当期总预算进度',
                    value: settings.showHomeBudgetCard,
                    onChanged: _busy
                        ? null
                        : (val) => _updateSettings(
                            settings.copyWith(showHomeBudgetCard: val),
                          ),
                  ),
                  TallySwitchRow(
                    switchKey: const Key('setting_show_balance_change_switch'),
                    title: '首页显示余额调整记录',
                    subtitle: '流水中展示余额调整，不计入收支',
                    value: settings.showBalanceChangeRecordOnHome,
                    onChanged: _busy
                        ? null
                        : (val) => _updateSettings(
                            settings.copyWith(
                              showBalanceChangeRecordOnHome: val,
                            ),
                          ),
                  ),
                  TallySwitchRow(
                    switchKey: const Key('setting_show_badge_dots_switch'),
                    title: '显示角标红点',
                    subtitle: '导航栏与待处理项展示提示角标',
                    value: settings.showBadgeDots,
                    onChanged: _busy
                        ? null
                        : (val) => _updateSettings(
                            settings.copyWith(showBadgeDots: val),
                          ),
                  ),
                  TallySwitchRow(
                    switchKey: const Key('setting_launch_quick_record_switch'),
                    title: '启动时直接打开记账页',
                    subtitle: '冷启动直达记一笔，返回后回首页',
                    value: settings.launchToQuickRecord,
                    onChanged: _busy
                        ? null
                        : (val) => _updateSettings(
                            settings.copyWith(launchToQuickRecord: val),
                          ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              TallySettingsSection(
                title: '记账偏好',
                children: [
                  TallyValueNavRow(
                    rowKey: const Key('setting_default_record_type_segmented'),
                    title: '“记一笔”默认类型',
                    value: _recordTypeLabel(settings.defaultRecordType),
                    enabled: !_busy,
                    subPageBuilder: (_) => TallyInlineSubPage(
                      id: 'default-record-type',
                      title: '“记一笔”默认类型',
                      builder: (_) => Consumer(
                        builder: (context, ref, _) {
                          final live =
                              ref.watch(appSettingsProvider).value ?? settings;
                          return TallyOptionListPage<int>(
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
                            selectedValue: live.defaultRecordType,
                            onSelected: (selected) {
                              if (selected == live.defaultRecordType) return;
                              _updateSettings(
                                live.copyWith(defaultRecordType: selected),
                              );
                            },
                          );
                        },
                      ),
                    ),
                  ),
                  TallyValueNavRow(
                    rowKey: const Key('nav_diy_toolbar_tile'),
                    title: '记账工具栏自定义',
                    subtitle: '调整工具栏顺序，管理模板、常用备注与预算提示',
                    onTap: () {
                      if (DesktopAdaptive.useCenteredModalDialog(context) ||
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
                ],
              ),
              const SizedBox(height: 16),
              TallySettingsSection(
                title: '外观与主题',
                children: [
                  TallyValueNavRow(
                    rowKey: const Key('setting_theme_mode_segmented'),
                    title: '深浅色模式',
                    value: settings.themeMode.label,
                    enabled: !_busy,
                    subPageBuilder: (_) => TallyInlineSubPage(
                      id: 'theme-mode',
                      title: '深浅色模式',
                      builder: (_) => Consumer(
                        builder: (context, ref, _) {
                          final live =
                              ref.watch(appSettingsProvider).value ?? settings;
                          return TallyOptionListPage<AppThemeModePreference>(
                            options: [
                              for (final mode in AppThemeModePreference.values)
                                TallyOptionItem<AppThemeModePreference>(
                                  key: Key('theme_mode_option_${mode.code}'),
                                  value: mode,
                                  label: mode.label,
                                ),
                            ],
                            selectedValue: live.themeMode,
                            onSelected: (mode) {
                              if (mode == live.themeMode) return;
                              _updateSettings(live.copyWith(themeMode: mode));
                            },
                          );
                        },
                      ),
                    ),
                  ),
                  TallyValueNavRow(
                    rowKey: const Key('setting_theme_color_row'),
                    title: '主题配色',
                    valueDotColor: Color(settings.themeSeedArgb32),
                    value:
                        matchedPreset?.name ?? '自定义 #${settings.themeSeedHex}',
                    enabled: !_busy,
                    subPageBuilder: (_) => TallyInlineSubPage(
                      id: 'theme-color',
                      title: '主题配色',
                      builder: (_) =>
                          _ThemeColorSubPage(onSaveHex: _saveThemeSeedHex),
                    ),
                  ),
                ],
              ),
              if (isDesktop) ...[
                const SizedBox(height: 16),
                TallySettingsSection.cards(
                  title: '桌面键盘快捷键',
                  cards: [
                    _DesktopShortcutsCard(
                      primaryMod: DesktopAdaptive.primaryModifierLabel(context),
                      altMod: DesktopAdaptive.altModifierLabel(context),
                    ),
                  ],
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
    );
  }
}

class _ThemeColorSubPage extends ConsumerStatefulWidget {
  const _ThemeColorSubPage({required this.onSaveHex});

  final Future<void> Function(String hex, {String? successMessage}) onSaveHex;

  @override
  ConsumerState<_ThemeColorSubPage> createState() => _ThemeColorSubPageState();
}

class _ThemeColorSubPageState extends ConsumerState<_ThemeColorSubPage> {
  late final TextEditingController _hexCtrl;
  final FocusNode _hexFocusNode = FocusNode();
  String? _errorText;
  Color? _previewColor;
  bool _saving = false;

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
    final initialHex =
        ref.read(appSettingsProvider).value?.themeSeedHex ??
        defaultThemeSeedHex;
    _hexCtrl = TextEditingController(text: initialHex);
    _previewColor = _tryParseHex(initialHex);
  }

  @override
  void dispose() {
    _hexFocusNode.dispose();
    _hexCtrl.dispose();
    super.dispose();
  }

  Future<void> _selectPreset(ThemeSeedPreset preset) async {
    if (_saving) return;
    _hexFocusNode.unfocus();
    setState(() {
      _saving = true;
      _hexCtrl.text = preset.hex;
      _previewColor = Color(preset.argb32);
      _errorText = null;
    });
    try {
      await widget.onSaveHex(preset.hex);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _focusCustomHex() {
    _hexFocusNode.requestFocus();
    _hexCtrl.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _hexCtrl.text.length,
    );
  }

  Future<void> _submitCustomHex() async {
    if (_saving) return;
    final String normalized;
    try {
      normalized = normalizeThemeSeedHex(_hexCtrl.text);
    } on Failure catch (f) {
      setState(() => _errorText = f.message);
      return;
    }
    setState(() {
      _saving = true;
      _errorText = null;
      _previewColor = Color(0xFF000000 | int.parse(normalized, radix: 16));
    });
    try {
      await widget.onSaveHex(
        normalized,
        successMessage: '主题色已更新为 #$normalized',
      );
      if (mounted) {
        _hexCtrl.text = normalized;
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings =
        ref.watch(appSettingsProvider).value ?? AppSettings.defaults;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isPreset = themeSeedPresets.any(
      (p) => p.hex == settings.themeSeedHex,
    );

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

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
      children: [
        TallySettingsSection.cards(
          title: '品牌与主题色板',
          cards: [
            TallySettingsCard.child(
              padding: const EdgeInsets.all(14),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  const columns = 4;
                  const gap = 8.0;
                  final tileWidth =
                      ((constraints.maxWidth - gap * (columns - 1)) / columns -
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
                            selected: settings.themeSeedHex == preset.hex,
                            onTap: _saving ? null : () => _selectPreset(preset),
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
                          onTap: _saving ? null : _focusCustomHex,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        TallySettingsSection.cards(
          title: '自定义色号',
          cards: [
            TallySettingsCard.child(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 9),
                        child: preview,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          key: const Key('theme_custom_hex_input'),
                          controller: _hexCtrl,
                          focusNode: _hexFocusNode,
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
                          onSubmitted: (_) => _submitCustomHex(),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton(
                      key: const Key('theme_custom_hex_confirm_button'),
                      onPressed: _saving ? null : _submitCustomHex,
                      child: const Text('应用'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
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

    return TallySettingsCard.child(
      key: const Key('desktop_shortcuts_card'),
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
    );
  }
}

/// Flat transparent swatch item used by the 4x2 theme color grid.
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
    final ringColor = color ?? scheme.primary;
    final onDot = color == null
        ? scheme.onSurface
        : (ThemeData.estimateBrightnessForColor(color!) == Brightness.dark
              ? Colors.white
              : Colors.black87);
    const dotSize = 32.0;
    const ringSize = 40.0;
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
        border: Border.all(
          color: scheme.outline.withValues(alpha: 0.16),
          width: 0.75,
        ),
      ),
      child: selected
          ? Icon(Icons.check_rounded, size: 18, color: onDot)
          : null,
    );
    final customBadgeFill = theme.brightness == Brightness.dark
        ? scheme.surfaceContainerHigh
        : scheme.surface;

    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: ringSize,
                  height: ringSize,
                  child: Stack(
                    clipBehavior: Clip.none,
                    alignment: Alignment.center,
                    children: [
                      Container(
                        width: ringSize,
                        height: ringSize,
                        alignment: Alignment.center,
                        decoration: selected
                            ? BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(color: ringColor, width: 2),
                              )
                            : null,
                        child: dot,
                      ),
                      if (custom)
                        Positioned(
                          right: 0,
                          bottom: 0,
                          child: Container(
                            width: 16,
                            height: 16,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: customBadgeFill,
                              border: Border.all(
                                color: scheme.outlineVariant.withValues(
                                  alpha: 0.55,
                                ),
                                width: 0.75,
                              ),
                            ),
                            child: Icon(
                              Icons.palette_outlined,
                              size: 10,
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
