import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../core/failure.dart';
import '../../domain/rules/app_settings_rules.dart';
import '../common/common.dart';
import 'settings_providers.dart';

const _uuid = Uuid();

/// Opens the adaptive "外观与主题" settings sheet (20dp bottom sheet on mobile,
/// 20dp centered dialog on desktop/tablet) with inline sub-page transitions.
Future<void> showAppearanceSettingsSheet(BuildContext context) {
  return showTallyAdaptiveSheetOrDialog<void>(
    context: context,
    maxDialogWidth: 480,
    builder: (_) => const AppearanceSettingsSheet(),
  );
}

/// Inline-stack modal body for "外观与主题" (`深浅色模式`, `主题配色`, `显示角标红点`).
class AppearanceSettingsSheet extends ConsumerStatefulWidget {
  const AppearanceSettingsSheet({super.key});

  @override
  ConsumerState<AppearanceSettingsSheet> createState() =>
      _AppearanceSettingsSheetState();
}

class _AppearanceSettingsSheetState
    extends ConsumerState<AppearanceSettingsSheet> {
  bool _busy = false;

  static ThemeSeedPreset? _matchedThemePreset(String hex) {
    for (final preset in themeSeedPresets) {
      if (preset.hex == hex) return preset;
    }
    return null;
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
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

  @override
  Widget build(BuildContext context) {
    final settingsAsync = ref.watch(appSettingsProvider);

    return TallyInlineStackModal(
      key: const Key('appearance_settings_sheet'),
      rootTitle: '外观与主题',
      body: settingsAsync.when(
        loading: () => const Padding(
          padding: EdgeInsets.symmetric(vertical: 32),
          child: Center(child: CircularProgressIndicator()),
        ),
        error: (err, _) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 24),
          child: Center(child: Text('读取设置失败：$err')),
        ),
        data: (settings) {
          final matchedPreset = _matchedThemePreset(settings.themeSeedHex);
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TallySettingsSection(
                title: '外观',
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
              const SizedBox(height: 16),
              TallySettingsSection(
                title: '界面显示',
                children: [
                  TallySwitchRow(
                    switchKey: const Key('setting_show_badge_dots_switch'),
                    title: '显示角标红点',
                    subtitle: '导航栏与待处理项展示数字或红点提示',
                    value: settings.showBadgeDots,
                    onChanged: _busy
                        ? null
                        : (val) => _updateSettings(
                            settings.copyWith(showBadgeDots: val),
                          ),
                  ),
                ],
              ),
            ],
          );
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

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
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
