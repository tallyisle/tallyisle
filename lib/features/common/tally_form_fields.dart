import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app/adaptive.dart';
import '../../domain/ledger/asset_json.dart' show endOfMonthDay;
import 'tally_button.dart';
import 'tally_card.dart';
import 'tally_sheet_or_dialog.dart';

/// Borderless/ring 12dp [OutlineInputBorder] subclass whose [isOutline] is
/// `false`, so Flutter's [InputDecorator] places floating `labelText` cleanly
/// inside the 12dp tonal fill box (matching [TallySelectField]) while painting
/// a complete 12dp rounded-rectangle focus/error ring with no bottom underline
/// and no top cutout gap.
class TallyFilledInputBorder extends OutlineInputBorder {
  const TallyFilledInputBorder({
    super.borderSide = BorderSide.none,
    super.borderRadius = const BorderRadius.all(
      Radius.circular(kTallyNestedRadius),
    ),
    super.gapPadding = 0.0,
  });

  @override
  bool get isOutline => false;

  @override
  TallyFilledInputBorder copyWith({
    BorderSide? borderSide,
    BorderRadius? borderRadius,
    double? gapPadding,
  }) => TallyFilledInputBorder(
    borderSide: borderSide ?? this.borderSide,
    borderRadius: borderRadius ?? this.borderRadius,
    gapPadding: gapPadding ?? this.gapPadding,
  );

  @override
  TallyFilledInputBorder scale(double t) => TallyFilledInputBorder(
    borderSide: borderSide.scale(t),
    borderRadius: borderRadius * t,
    gapPadding: gapPadding * t,
  );

  @override
  ShapeBorder? lerpFrom(ShapeBorder? a, double t) {
    if (a is OutlineInputBorder) {
      return TallyFilledInputBorder(
        borderRadius: BorderRadius.lerp(a.borderRadius, borderRadius, t)!,
        borderSide: BorderSide.lerp(a.borderSide, borderSide, t),
        gapPadding: a.gapPadding + (gapPadding - a.gapPadding) * t,
      );
    }
    return super.lerpFrom(a, t);
  }

  @override
  ShapeBorder? lerpTo(ShapeBorder? b, double t) {
    if (b is OutlineInputBorder) {
      return TallyFilledInputBorder(
        borderRadius: BorderRadius.lerp(borderRadius, b.borderRadius, t)!,
        borderSide: BorderSide.lerp(borderSide, b.borderSide, t),
        gapPadding: gapPadding + (b.gapPadding - gapPadding) * t,
      );
    }
    return super.lerpTo(b, t);
  }

  @override
  void paint(
    Canvas canvas,
    Rect rect, {
    double? gapStart,
    double gapExtent = 0.0,
    double gapPercentage = 0.0,
    TextDirection? textDirection,
  }) {
    if (borderSide.style == BorderStyle.none || borderSide.width <= 0.0) {
      return;
    }
    final paint = borderSide.toPaint();
    final outer = borderRadius.resolve(textDirection).toRRect(rect);
    final center = outer.inflate(borderSide.strokeOffset / 2);
    canvas.drawRRect(center, paint);
  }
}

/// Global borderless 12dp tonal [InputDecorationTheme] for [TextField] and
/// [TextFormField] inputs across mobile and desktop.
InputDecorationTheme tallyInputDecorationTheme(
  ColorScheme s, {
  required bool isDesktop,
}) {
  const borderless = TallyFilledInputBorder();
  final focused = TallyFilledInputBorder(
    borderSide: BorderSide(
      color: s.primary.withValues(alpha: 0.65),
      width: 1.2,
    ),
  );
  final error = TallyFilledInputBorder(
    borderSide: BorderSide(color: s.error, width: 1.2),
  );
  return InputDecorationTheme(
    filled: true,
    fillColor: tallyNestedSurfaceColor(s),
    border: borderless,
    enabledBorder: borderless,
    disabledBorder: borderless,
    focusedBorder: focused,
    errorBorder: error,
    focusedErrorBorder: error,
    contentPadding: EdgeInsets.symmetric(
      horizontal: 14,
      vertical: isDesktop ? 8 : 7,
    ),
  );
}

/// Global borderless 10dp tonal [ChipThemeData] for [Chip], [ChoiceChip],
/// [FilterChip], [ActionChip], and [InputChip].
ChipThemeData tallyChipTheme(ColorScheme s, {required bool isDesktop}) =>
    ChipThemeData(
      side: BorderSide.none,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      showCheckmark: false,
      checkmarkColor: s.onPrimaryContainer,
      backgroundColor: tallyNestedSurfaceColor(s),
      selectedColor: tallySoftButtonFillColor(s),
      secondarySelectedColor: tallySoftButtonFillColor(s),
      disabledColor: s.onSurface.withValues(alpha: 0.06),
      surfaceTintColor: Colors.transparent,
      shadowColor: Colors.transparent,
      selectedShadowColor: Colors.transparent,
      elevation: 0,
      pressElevation: 0,
      padding: EdgeInsets.symmetric(
        horizontal: isDesktop ? 10 : 8,
        vertical: isDesktop ? 4 : 2,
      ),
    );

/// Global borderless 12dp tonal [SegmentedButtonThemeData] with soft primary
/// tint for the active segment and nested surface fill for inactive segments.
SegmentedButtonThemeData tallySegmentedButtonTheme(
  ColorScheme s, {
  required bool isDesktop,
}) => SegmentedButtonThemeData(
  style: ButtonStyle(
    side: const WidgetStatePropertyAll<BorderSide>(BorderSide.none),
    shape: WidgetStatePropertyAll<OutlinedBorder>(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
      ),
    ),
    elevation: const WidgetStatePropertyAll<double>(0),
    surfaceTintColor: const WidgetStatePropertyAll<Color>(Colors.transparent),
    shadowColor: const WidgetStatePropertyAll<Color>(Colors.transparent),
    backgroundColor: WidgetStateProperty.resolveWith<Color>((states) {
      if (states.contains(WidgetState.disabled)) {
        return s.onSurface.withValues(alpha: 0.05);
      }
      if (states.contains(WidgetState.selected)) {
        return tallySoftButtonFillColor(s);
      }
      return tallyNestedSurfaceColor(s);
    }),
    foregroundColor: WidgetStateProperty.resolveWith<Color>((states) {
      if (states.contains(WidgetState.disabled)) {
        return s.onSurface.withValues(alpha: 0.38);
      }
      if (states.contains(WidgetState.selected)) {
        return s.onPrimaryContainer;
      }
      return s.onSurfaceVariant;
    }),
    iconColor: WidgetStateProperty.resolveWith<Color>((states) {
      if (states.contains(WidgetState.disabled)) {
        return s.onSurface.withValues(alpha: 0.38);
      }
      if (states.contains(WidgetState.selected)) {
        return s.brightness == Brightness.dark
            ? s.onPrimaryContainer
            : s.primary;
      }
      return s.onSurfaceVariant;
    }),
    visualDensity: isDesktop ? VisualDensity.standard : VisualDensity.compact,
    minimumSize: WidgetStatePropertyAll<Size>(Size(0, isDesktop ? 38 : 36)),
    padding: WidgetStatePropertyAll<EdgeInsetsGeometry>(
      EdgeInsets.symmetric(horizontal: 10, vertical: isDesktop ? 6 : 0),
    ),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  ),
);

/// Declarative option item for [TallySelectField] and
/// [showTallySelectSheetOrDialog].
class TallySelectOption<T> {
  const TallySelectOption({
    required this.value,
    required this.label,
    this.subtitle,
    this.leading,
    this.showLeadingInField = true,
    this.searchKeywords,
    this.enabled = true,
    this.optionKey,
  });

  final T value;
  final String label;
  final String? subtitle;
  final Widget? leading;
  final bool showLeadingInField;
  final String? searchKeywords;
  final bool enabled;
  final Key? optionKey;

  /// Returns a copy of this option with the specified fields replaced.
  TallySelectOption<T> copyWith({
    T? value,
    String? label,
    String? subtitle,
    Widget? leading,
    bool? showLeadingInField,
    String? searchKeywords,
    bool? enabled,
    Key? optionKey,
  }) {
    return TallySelectOption<T>(
      value: value ?? this.value,
      label: label ?? this.label,
      subtitle: subtitle ?? this.subtitle,
      leading: leading ?? this.leading,
      showLeadingInField: showLeadingInField ?? this.showLeadingInField,
      searchKeywords: searchKeywords ?? this.searchKeywords,
      enabled: enabled ?? this.enabled,
      optionKey: optionKey ?? this.optionKey,
    );
  }
}

/// Borderless 12dp tonal selector field replacing Material [DropdownButton] /
/// [DropdownButtonFormField]. Opens a centered [Dialog] on desktop and a
/// modal bottom sheet on mobile.
class TallySelectField<T> extends StatelessWidget {
  const TallySelectField({
    super.key,
    this.label,
    this.value,
    this.options = const [],
    this.onChanged,
    this.hintText,
    this.helperText,
    this.errorText,
    this.leading,
    this.displayText,
    this.onCustomTap,
    this.enabled = true,
    this.searchable = false,
    this.sheetTitle,
    this.isDense = false,
  });

  final String? label;
  final T? value;
  final List<TallySelectOption<T>> options;
  final ValueChanged<T>? onChanged;
  final String? hintText;
  final String? helperText;
  final String? errorText;
  final Widget? leading;
  final String? displayText;
  final VoidCallback? onCustomTap;
  final bool enabled;
  final bool searchable;
  final String? sheetTitle;
  final bool isDense;

  TallySelectOption<T>? _findSelectedOption() {
    for (final opt in options) {
      if (opt.value == value) return opt;
    }
    return null;
  }

  Future<void> _handleTap(BuildContext context) async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (onCustomTap != null) {
      onCustomTap!();
      return;
    }
    if (onChanged == null || options.isEmpty) return;
    final picked = await showTallySelectSheetOrDialog<T>(
      context,
      title: sheetTitle ?? label ?? hintText ?? '请选择',
      options: options,
      currentValue: value,
      searchable: searchable,
    );
    if (picked != null && context.mounted) {
      onChanged!(picked.value);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final selectedOption = _findSelectedOption();
    final hasCustomText = displayText != null && displayText!.isNotEmpty;
    final hasValueText = hasCustomText || selectedOption != null;
    final resolvedText = hasCustomText
        ? displayText!
        : (selectedOption?.label ?? hintText ?? '');
    final isPlaceholder = !hasValueText;
    final hasLabel = label != null && label!.trim().isNotEmpty;
    final hasError = errorText != null && errorText!.trim().isNotEmpty;
    final hasHelper =
        !hasError && helperText != null && helperText!.trim().isNotEmpty;
    final interactive = enabled && (onChanged != null || onCustomTap != null);
    final effectiveLeading =
        leading ??
        ((selectedOption != null && selectedOption.showLeadingInField)
            ? selectedOption.leading
            : null);

    final densityDy = theme.visualDensity.baseSizeAdjustment.dy;
    final minHeight = hasLabel
        ? (isDense
              ? (isDesktop ? 42.0 : 40.0)
              : math.max(44.0, (isDesktop ? 56.0 : 54.0) + densityDy))
        : (isDense
              ? (isDesktop ? 38.0 : 36.0)
              : math.max(36.0, (isDesktop ? 40.0 : 38.0) + densityDy));

    final fillColor = enabled
        ? tallyNestedSurfaceColor(scheme)
        : scheme.onSurface.withValues(alpha: 0.05);

    final labelColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : (hasError ? scheme.error : scheme.onSurfaceVariant);

    final valueColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : (isPlaceholder ? scheme.onSurfaceVariant : scheme.onSurface);

    final chevronColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : scheme.onSurfaceVariant;

    const hPad = 12.0;
    final vPad = hasLabel
        ? (isDense
              ? 4.0
              : math.max(4.0, (isDesktop ? 8.0 : 7.0) + densityDy / 2.0))
        : (isDense
              ? 6.0
              : math.max(5.0, (isDesktop ? 8.0 : 7.0) + densityDy / 2.0));

    final fieldBox = Material(
      color: fillColor,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
        side: hasError
            ? BorderSide(color: scheme.error, width: 1.2)
            : BorderSide.none,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
        onTap: interactive ? () => _handleTap(context) : null,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: minHeight),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: hPad, vertical: vPad),
            child: Row(
              children: [
                if (effectiveLeading != null) ...[
                  ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: 40,
                      maxHeight: 40,
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: effectiveLeading,
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (hasLabel) ...[
                        Text(
                          label!,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            height: 1.15,
                            color: labelColor,
                          ),
                        ),
                        const SizedBox(height: 2),
                      ],
                      Text(
                        resolvedText,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style:
                            (isDense
                                    ? theme.textTheme.bodyMedium
                                    : theme.textTheme.bodyLarge)
                                ?.copyWith(height: 1.25, color: valueColor),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  Icons.keyboard_arrow_down_rounded,
                  size: 20,
                  color: chevronColor,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    if (!hasError && !hasHelper) {
      return fieldBox;
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        fieldBox,
        Padding(
          padding: const EdgeInsets.only(left: 14, right: 14, top: 6),
          child: Text(
            hasError ? errorText! : helperText!,
            style: theme.textTheme.bodySmall?.copyWith(
              color: hasError ? scheme.error : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}

/// Borderless 12dp tonal date/time selector field matching [TallySelectField]
/// height, padding, and typography, with zero decorative leading icon and an
/// optional inline clear action.
class TallyDateFormField extends StatelessWidget {
  const TallyDateFormField({
    super.key,
    required this.label,
    this.valueText,
    this.valueTextKey,
    this.placeholder = '请选择',
    this.onTap,
    this.onClear,
    this.clearButtonKey,
    this.clearTooltip = '清除',
    this.helperText,
    this.errorText,
    this.enabled = true,
    this.isDense = false,
  });

  final String label;
  final String? valueText;
  final Key? valueTextKey;
  final String placeholder;
  final VoidCallback? onTap;
  final VoidCallback? onClear;
  final Key? clearButtonKey;
  final String clearTooltip;
  final String? helperText;
  final String? errorText;
  final bool enabled;
  final bool isDense;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final hasLabel = label.trim().isNotEmpty;
    final hasValue = valueText != null && valueText!.isNotEmpty;
    final resolvedText = hasValue ? valueText! : placeholder;
    final isPlaceholder = !hasValue;
    final hasError = errorText != null && errorText!.trim().isNotEmpty;
    final hasHelper =
        !hasError && helperText != null && helperText!.trim().isNotEmpty;
    final interactive = enabled && onTap != null;
    final showClear = enabled && hasValue && onClear != null;

    final densityDy = theme.visualDensity.baseSizeAdjustment.dy;
    final minHeight = hasLabel
        ? (isDense
              ? (isDesktop ? 42.0 : 40.0)
              : math.max(44.0, (isDesktop ? 56.0 : 54.0) + densityDy))
        : (isDense
              ? (isDesktop ? 38.0 : 36.0)
              : math.max(36.0, (isDesktop ? 40.0 : 38.0) + densityDy));

    final fillColor = enabled
        ? tallyNestedSurfaceColor(scheme)
        : scheme.onSurface.withValues(alpha: 0.05);

    final labelColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : (hasError ? scheme.error : scheme.onSurfaceVariant);

    final valueColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : (isPlaceholder ? scheme.onSurfaceVariant : scheme.onSurface);

    final chevronColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : scheme.onSurfaceVariant;

    const hPad = 12.0;
    final vPad = hasLabel
        ? (isDense
              ? 4.0
              : math.max(4.0, (isDesktop ? 8.0 : 7.0) + densityDy / 2.0))
        : (isDense
              ? 6.0
              : math.max(5.0, (isDesktop ? 8.0 : 7.0) + densityDy / 2.0));

    final fieldBox = Material(
      color: fillColor,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
        side: hasError
            ? BorderSide(color: scheme.error, width: 1.2)
            : BorderSide.none,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
        onTap: interactive
            ? () {
                FocusManager.instance.primaryFocus?.unfocus();
                onTap!();
              }
            : null,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: minHeight),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: hPad, vertical: vPad),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (hasLabel) ...[
                        Text(
                          label,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            height: 1.15,
                            color: labelColor,
                          ),
                        ),
                        const SizedBox(height: 2),
                      ],
                      Text(
                        resolvedText,
                        key: valueTextKey,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style:
                            (isDense
                                    ? theme.textTheme.bodyMedium
                                    : theme.textTheme.bodyLarge)
                                ?.copyWith(height: 1.25, color: valueColor),
                      ),
                    ],
                  ),
                ),
                if (showClear) ...[
                  const SizedBox(width: 2),
                  IconButton(
                    key: clearButtonKey,
                    tooltip: clearTooltip,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    style: const ButtonStyle(
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: Icon(
                      Icons.clear_rounded,
                      size: 18,
                      color: chevronColor,
                    ),
                    onPressed: onClear,
                  ),
                ],
                const SizedBox(width: 4),
                Icon(
                  Icons.keyboard_arrow_down_rounded,
                  size: 20,
                  color: chevronColor,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    if (!hasError && !hasHelper) {
      return fieldBox;
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        fieldBox,
        Padding(
          padding: const EdgeInsets.only(left: 14, right: 14, top: 6),
          child: Text(
            hasError ? errorText! : helperText!,
            style: theme.textTheme.bodySmall?.copyWith(
              color: hasError ? scheme.error : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}

/// Shows an adaptive option picker: centered 18dp [Dialog] on desktop and a
/// 20dp modal bottom sheet with `AnimationStyle.noAnimation` on mobile.
///
/// Returns `({T value})` when an option is selected, or `null` when dismissed,
/// so nullable option values (`TallySelectField<int?>`) round-trip cleanly.
Future<({T value})?> showTallySelectSheetOrDialog<T>(
  BuildContext context, {
  required String title,
  required List<TallySelectOption<T>> options,
  T? currentValue,
  bool searchable = false,
  String searchHint = '搜索选项…',
}) {
  final isDesktop = DesktopAdaptive.useCenteredModalDialog(context);
  if (isDesktop) {
    return showDialog<({T value})>(
      context: context,
      builder: (dialogContext) {
        final scheme = Theme.of(dialogContext).colorScheme;
        return Dialog(
          elevation: 0,
          surfaceTintColor: Colors.transparent,
          backgroundColor: scheme.surfaceContainerHigh,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 24,
            vertical: 24,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
          ),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440, maxHeight: 540),
            child: _TallySelectContent<T>(
              title: title,
              options: options,
              currentValue: currentValue,
              searchable: searchable,
              searchHint: searchHint,
              showCloseButton: true,
            ),
          ),
        );
      },
    );
  }

  final screenHeight = MediaQuery.sizeOf(context).height;
  return showModalBottomSheet<({T value})>(
    context: context,
    useRootNavigator: true,
    showDragHandle: true,
    isScrollControlled: true,
    sheetAnimationStyle: AnimationStyle.noAnimation,
    elevation: 0,
    backgroundColor: Theme.of(context).colorScheme.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    constraints: BoxConstraints(maxHeight: screenHeight * 0.72),
    builder: (sheetContext) {
      final viewInsetsBottom = MediaQuery.viewInsetsOf(sheetContext).bottom;
      final safeBottom = MediaQuery.paddingOf(sheetContext).bottom;
      return Padding(
        padding: EdgeInsets.only(
          bottom: math.max(viewInsetsBottom, safeBottom),
        ),
        child: _TallySelectContent<T>(
          title: title,
          options: options,
          currentValue: currentValue,
          searchable: searchable,
          searchHint: searchHint,
          showCloseButton: false,
        ),
      );
    },
  );
}

class _TallySelectContent<T> extends StatefulWidget {
  const _TallySelectContent({
    required this.title,
    required this.options,
    required this.currentValue,
    required this.searchable,
    required this.searchHint,
    required this.showCloseButton,
  });

  final String title;
  final List<TallySelectOption<T>> options;
  final T? currentValue;
  final bool searchable;
  final String searchHint;
  final bool showCloseButton;

  @override
  State<_TallySelectContent<T>> createState() => _TallySelectContentState<T>();
}

class _TallySelectContentState<T> extends State<_TallySelectContent<T>> {
  final TextEditingController _searchController = TextEditingController();
  String _query = '';

  bool get _showSearch => widget.searchable || widget.options.length > 15;

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<TallySelectOption<T>> _filteredOptions() {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return widget.options;
    return widget.options
        .where((opt) {
          if (opt.label.toLowerCase().contains(q)) return true;
          if (opt.subtitle != null && opt.subtitle!.toLowerCase().contains(q)) {
            return true;
          }
          if (opt.searchKeywords != null &&
              opt.searchKeywords!.toLowerCase().contains(q)) {
            return true;
          }
          return false;
        })
        .toList(growable: false);
  }

  Widget _buildOptionTile(
    BuildContext context,
    TallySelectOption<T> opt,
    ColorScheme scheme,
    ThemeData theme,
  ) {
    final isSelected = opt.value == widget.currentValue;
    final enabled = opt.enabled;
    final bgColor = isSelected
        ? tallySoftButtonFillColor(scheme)
        : Colors.transparent;
    final fgColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : (isSelected ? scheme.onPrimaryContainer : scheme.onSurface);
    final subColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.30)
        : (isSelected
              ? scheme.onPrimaryContainer.withValues(alpha: 0.78)
              : scheme.onSurfaceVariant);

    return Material(
      color: bgColor,
      borderRadius: BorderRadius.circular(kTallyNestedRadius),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: opt.optionKey,
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
        onTap: enabled
            ? () => Navigator.of(context).pop((value: opt.value))
            : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          child: Row(
            children: [
              if (opt.leading != null) ...[
                Opacity(opacity: enabled ? 1.0 : 0.45, child: opt.leading),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      opt.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        color: fgColor,
                        fontWeight: isSelected
                            ? FontWeight.w600
                            : FontWeight.w400,
                      ),
                    ),
                    if (opt.subtitle != null && opt.subtitle!.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        opt.subtitle!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: subColor,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (isSelected) ...[
                const SizedBox(width: 8),
                Icon(
                  Icons.check_rounded,
                  size: 20,
                  color: scheme.brightness == Brightness.dark
                      ? scheme.onPrimaryContainer
                      : scheme.primary,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final filtered = _filteredOptions();
    final borderlessInput = OutlineInputBorder(
      borderRadius: BorderRadius.circular(kTallyNestedRadius),
      borderSide: BorderSide.none,
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            18,
            widget.showCloseButton ? 12 : 0,
            widget.showCloseButton ? 10 : 18,
            8,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (widget.showCloseButton) const CloseButton(),
            ],
          ),
        ),
        if (_showSearch)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: TextField(
              key: const Key('tally-select-search-input'),
              controller: _searchController,
              onChanged: (v) => setState(() => _query = v),
              decoration: InputDecoration(
                hintText: widget.searchHint,
                filled: true,
                fillColor: tallyNestedSurfaceColor(scheme),
                border: borderlessInput,
                enabledBorder: borderlessInput,
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(kTallyNestedRadius),
                  borderSide: BorderSide(
                    color: scheme.primary.withValues(alpha: 0.65),
                    width: 1.2,
                  ),
                ),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                prefixIcon: const Icon(Icons.search_rounded, size: 20),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.clear_rounded, size: 18),
                        onPressed: () {
                          _searchController.clear();
                          setState(() => _query = '');
                        },
                      ),
              ),
            ),
          ),
        if (filtered.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
            child: Center(
              child: Text(
                '无匹配选项',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          )
        else if (filtered.length <= 35)
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 14),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < filtered.length; i++) ...[
                    if (i > 0) const SizedBox(height: 4),
                    _buildOptionTile(context, filtered[i], scheme, theme),
                  ],
                ],
              ),
            ),
          )
        else
          Flexible(
            child: ListView.separated(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 14),
              itemCount: filtered.length,
              separatorBuilder: (_, _) => const SizedBox(height: 4),
              itemBuilder: (context, index) =>
                  _buildOptionTile(context, filtered[index], scheme, theme),
            ),
          ),
      ],
    );
  }
}

/// Shows a 7-column calendar-day grid (`1..30`) plus a full-width bottom
/// `'月底（每月最后一天）'` option returning [endOfMonthDay].
///
/// Uses a centered 18dp [Dialog] on desktop and a modal bottom sheet with
/// `AnimationStyle.noAnimation` on mobile.
Future<int?> showCreditDayPickerSheetOrDialog(
  BuildContext context, {
  required String title,
  required int currentDay,
}) {
  final isDesktop = DesktopAdaptive.useCenteredModalDialog(context);
  if (isDesktop) {
    return showDialog<int>(
      context: context,
      builder: (dialogContext) {
        final scheme = Theme.of(dialogContext).colorScheme;
        return Dialog(
          elevation: 0,
          surfaceTintColor: Colors.transparent,
          backgroundColor: scheme.surfaceContainerHigh,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 24,
            vertical: 24,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
          ),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: _CreditDayPickerContent(
              title: title,
              currentDay: currentDay,
              showCloseButton: true,
            ),
          ),
        );
      },
    );
  }

  final screenHeight = MediaQuery.sizeOf(context).height;
  return showModalBottomSheet<int>(
    context: context,
    useRootNavigator: true,
    showDragHandle: true,
    isScrollControlled: true,
    sheetAnimationStyle: AnimationStyle.noAnimation,
    elevation: 0,
    backgroundColor: Theme.of(context).colorScheme.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    constraints: BoxConstraints(
      maxHeight: math.max(360.0, screenHeight * 0.78),
    ),
    builder: (sheetContext) {
      final safeBottom = MediaQuery.paddingOf(sheetContext).bottom;
      return Padding(
        padding: EdgeInsets.only(bottom: safeBottom),
        child: _CreditDayPickerContent(
          title: title,
          currentDay: currentDay,
          showCloseButton: false,
        ),
      );
    },
  );
}

class _CreditDayPickerContent extends StatelessWidget {
  const _CreditDayPickerContent({
    required this.title,
    required this.currentDay,
    required this.showCloseButton,
  });

  final String title;
  final int currentDay;
  final bool showCloseButton;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isEndSelected = currentDay == endOfMonthDay;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            18,
            showCloseButton ? 12 : 0,
            showCloseButton ? 10 : 18,
            10,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (showCloseButton) const CloseButton(),
            ],
          ),
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var row = 0; row < 5; row++) ...[
                  if (row > 0) const SizedBox(height: 6),
                  Row(
                    children: [
                      for (var col = 0; col < 7; col++) ...[
                        if (col > 0) const SizedBox(width: 6),
                        if (row * 7 + col + 1 <= 30)
                          Expanded(
                            child: _buildDayCell(
                              context,
                              day: row * 7 + col + 1,
                              scheme: scheme,
                              theme: theme,
                            ),
                          )
                        else
                          const Expanded(child: SizedBox.shrink()),
                      ],
                    ],
                  ),
                ],
                const SizedBox(height: 10),
                Material(
                  color: isEndSelected
                      ? tallySoftButtonFillColor(scheme)
                      : tallyNestedSurfaceColor(scheme),
                  borderRadius: BorderRadius.circular(kTallyNestedRadius),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: const Key('credit-day-option-end'),
                    borderRadius: BorderRadius.circular(kTallyNestedRadius),
                    onTap: () => Navigator.of(context).pop(endOfMonthDay),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Flexible(
                            child: Text(
                              '月底（每月最后一天）',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: isEndSelected
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                color: isEndSelected
                                    ? scheme.onPrimaryContainer
                                    : scheme.onSurface,
                              ),
                            ),
                          ),
                          if (isEndSelected) ...[
                            const SizedBox(width: 8),
                            Icon(
                              Icons.check_rounded,
                              size: 18,
                              color: scheme.brightness == Brightness.dark
                                  ? scheme.onPrimaryContainer
                                  : scheme.primary,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDayCell(
    BuildContext context, {
    required int day,
    required ColorScheme scheme,
    required ThemeData theme,
  }) {
    final isSelected = currentDay == day;
    return Semantics(
      label: '每月 $day 日',
      button: true,
      selected: isSelected,
      excludeSemantics: true,
      child: Material(
        color: isSelected
            ? tallySoftButtonFillColor(scheme)
            : tallyNestedSurfaceColor(scheme),
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: Key('credit-day-option-$day'),
          borderRadius: BorderRadius.circular(10),
          onTap: () => Navigator.of(context).pop(day),
          child: SizedBox(
            height: 42,
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: Text(
                    '$day日',
                    maxLines: 1,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: isSelected
                          ? FontWeight.w600
                          : FontWeight.w500,
                      color: isSelected
                          ? scheme.onPrimaryContainer
                          : scheme.onSurface,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Borderless 16dp tonal [Card] (`tallyCardColor(context)`) with optional
/// section [title] / [subtitle] header for grouping editor fields without
/// horizontal dividers.
class TallyFormCard extends StatelessWidget {
  const TallyFormCard({
    super.key,
    this.title,
    this.subtitle,
    this.trailing,
    required this.children,
    this.padding = const EdgeInsets.all(16),
    this.margin = EdgeInsets.zero,
    this.spacing = 0,
  });

  final String? title;
  final String? subtitle;
  final Widget? trailing;
  final List<Widget> children;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry margin;
  final double spacing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hasTitle = title != null && title!.trim().isNotEmpty;
    final hasSubtitle = subtitle != null && subtitle!.trim().isNotEmpty;
    final hasHeader = hasTitle || hasSubtitle || trailing != null;

    return Card(
      margin: margin,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      color: tallyCardColor(context),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyCardRadius),
      ),
      child: Padding(
        padding: padding,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (hasHeader) ...[
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (hasTitle)
                          Text(
                            title!,
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        if (hasSubtitle) ...[
                          if (hasTitle) const SizedBox(height: 2),
                          Text(
                            subtitle!,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (trailing != null) ...[
                    const SizedBox(width: 8),
                    trailing!,
                  ],
                ],
              ),
              if (children.isNotEmpty) const SizedBox(height: 12),
            ],
            for (var i = 0; i < children.length; i++) ...[
              if (i > 0 && spacing > 0) SizedBox(height: spacing),
              children[i],
            ],
          ],
        ),
      ),
    );
  }
}

/// Borderless 12dp nested tonal (`tallyNestedSurfaceColor`) [Material] +
/// [InkWell] row for date/time/visual pickers inside [TallyFormCard].
class TallyFormTile extends StatelessWidget {
  const TallyFormTile({
    super.key,
    this.tileKey,
    this.leading,
    required this.title,
    this.subtitle,
    this.subtitleMaxLines = 2,
    this.trailing,
    this.onTap,
    this.enabled = true,
    this.padding = const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
  });

  final Key? tileKey;
  final Widget? leading;
  final String title;
  final String? subtitle;
  final int subtitleMaxLines;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool enabled;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fillColor = enabled
        ? tallyNestedSurfaceColor(scheme)
        : scheme.onSurface.withValues(alpha: 0.05);
    final titleColor = enabled
        ? scheme.onSurface
        : scheme.onSurface.withValues(alpha: 0.38);
    final subtitleColor = enabled
        ? scheme.onSurfaceVariant
        : scheme.onSurface.withValues(alpha: 0.30);
    final effectiveTrailing =
        trailing ??
        (onTap != null
            ? Icon(Icons.chevron_right_rounded, size: 20, color: subtitleColor)
            : null);

    return Material(
      color: fillColor,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      borderRadius: BorderRadius.circular(kTallyNestedRadius),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: tileKey,
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: padding,
          child: Row(
            children: [
              if (leading != null) ...[
                Opacity(opacity: enabled ? 1.0 : 0.45, child: leading),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w500,
                        color: titleColor,
                      ),
                    ),
                    if (subtitle != null && subtitle!.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle!,
                        maxLines: subtitleMaxLines,
                        softWrap: subtitleMaxLines != 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: subtitleColor,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (effectiveTrailing != null) ...[
                const SizedBox(width: 8),
                effectiveTrailing,
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Shows an adaptive multi-select picker: 20dp bottom sheet on mobile and 20dp
/// centered dialog on desktop/tablet, with `清空` / `全选` quick buttons, optional
/// search field (`enableSearch ?? (options.length > 12)`), checkmark rows, and
/// bottom `取消` / `确定` action buttons.
Future<Set<T>?> showTallyMultiSelectSheetOrDialog<T>({
  required BuildContext context,
  required String title,
  required List<TallySelectOption<T>> options,
  required Set<T> initialValues,
  bool? enableSearch,
  String searchHintText = '搜索选项…',
  Key? modalKey,
}) {
  return showTallyAdaptiveSheetOrDialog<Set<T>>(
    context: context,
    maxDialogWidth: 460,
    builder: (ctx) => _TallyMultiSelectContent<T>(
      key: modalKey,
      title: title,
      options: options,
      initialValues: initialValues,
      enableSearch: enableSearch,
      searchHintText: searchHintText,
      showCloseButton: DesktopAdaptive.useCenteredModalDialog(ctx),
    ),
  );
}

class _TallyMultiSelectContent<T> extends StatefulWidget {
  const _TallyMultiSelectContent({
    super.key,
    required this.title,
    required this.options,
    required this.initialValues,
    required this.enableSearch,
    required this.searchHintText,
    required this.showCloseButton,
  });

  final String title;
  final List<TallySelectOption<T>> options;
  final Set<T> initialValues;
  final bool? enableSearch;
  final String searchHintText;
  final bool showCloseButton;

  @override
  State<_TallyMultiSelectContent<T>> createState() =>
      _TallyMultiSelectContentState<T>();
}

class _TallyMultiSelectContentState<T>
    extends State<_TallyMultiSelectContent<T>> {
  final TextEditingController _searchController = TextEditingController();
  late Set<T> _selected;
  String _query = '';

  bool get _showSearch => widget.enableSearch ?? (widget.options.length > 12);

  @override
  void initState() {
    super.initState();
    _selected = Set<T>.of(widget.initialValues);
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<TallySelectOption<T>> _filteredOptions() {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return widget.options;
    return widget.options
        .where((opt) {
          if (opt.label.toLowerCase().contains(q)) return true;
          if (opt.subtitle != null && opt.subtitle!.toLowerCase().contains(q)) {
            return true;
          }
          if (opt.searchKeywords != null &&
              opt.searchKeywords!.toLowerCase().contains(q)) {
            return true;
          }
          return false;
        })
        .toList(growable: false);
  }

  void _toggleOption(T value) {
    setState(() {
      if (_selected.contains(value)) {
        _selected.remove(value);
      } else {
        _selected.add(value);
      }
    });
  }

  void _clearAll() {
    if (_selected.isEmpty) return;
    setState(() {
      _selected = <T>{};
    });
  }

  void _selectAll() {
    setState(() {
      for (final opt in widget.options) {
        if (opt.enabled) {
          _selected.add(opt.value);
        }
      }
    });
  }

  Widget _buildOptionTile(
    TallySelectOption<T> opt,
    ColorScheme scheme,
    ThemeData theme,
  ) {
    final isSelected = _selected.contains(opt.value);
    final enabled = opt.enabled;
    final bgColor = isSelected
        ? tallySoftButtonFillColor(scheme)
        : Colors.transparent;
    final fgColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : (isSelected ? scheme.onPrimaryContainer : scheme.onSurface);
    final subColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.30)
        : (isSelected
              ? scheme.onPrimaryContainer.withValues(alpha: 0.78)
              : scheme.onSurfaceVariant);

    return Material(
      color: bgColor,
      borderRadius: BorderRadius.circular(kTallyNestedRadius),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: opt.optionKey,
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
        onTap: enabled ? () => _toggleOption(opt.value) : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          child: Row(
            children: [
              if (opt.leading != null) ...[
                Opacity(opacity: enabled ? 1.0 : 0.45, child: opt.leading),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      opt.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        color: fgColor,
                        fontWeight: isSelected
                            ? FontWeight.w600
                            : FontWeight.w400,
                      ),
                    ),
                    if (opt.subtitle != null && opt.subtitle!.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        opt.subtitle!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: subColor,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (isSelected)
                Icon(
                  Icons.check_rounded,
                  size: 20,
                  color: scheme.brightness == Brightness.dark
                      ? scheme.onPrimaryContainer
                      : scheme.primary,
                )
              else
                const SizedBox(width: 20, height: 20),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final filtered = _filteredOptions();
    final enabledOptions = widget.options.where((o) => o.enabled).toList();
    final allEnabledSelected =
        enabledOptions.isNotEmpty &&
        enabledOptions.every((o) => _selected.contains(o.value));
    final borderlessInput = OutlineInputBorder(
      borderRadius: BorderRadius.circular(kTallyNestedRadius),
      borderSide: BorderSide.none,
    );

    final cancelButton = TallySoftButton(
      key: const Key('tally-multiselect-cancel-btn'),
      onPressed: () => Navigator.of(context).pop(),
      child: const Text('取消'),
    );
    final confirmButton = FilledButton(
      key: const Key('tally-multiselect-confirm-btn'),
      onPressed: () => Navigator.of(context).pop(Set<T>.of(_selected)),
      child: const Text('确定'),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            18,
            widget.showCloseButton ? 12 : 4,
            widget.showCloseButton ? 10 : 12,
            8,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(
                key: const Key('tally-multiselect-clear-btn'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: _selected.isEmpty ? null : _clearAll,
                child: const Text('清空'),
              ),
              TextButton(
                key: const Key('tally-multiselect-select-all-btn'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: enabledOptions.isEmpty || allEnabledSelected
                    ? null
                    : _selectAll,
                child: const Text('全选'),
              ),
              if (widget.showCloseButton) ...[
                const SizedBox(width: 4),
                CloseButton(onPressed: () => Navigator.of(context).pop()),
              ],
            ],
          ),
        ),
        if (_showSearch)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: TextField(
              key: const Key('tally-multiselect-search-input'),
              controller: _searchController,
              onChanged: (v) => setState(() => _query = v),
              decoration: InputDecoration(
                hintText: widget.searchHintText,
                filled: true,
                fillColor: tallyNestedSurfaceColor(scheme),
                border: borderlessInput,
                enabledBorder: borderlessInput,
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(kTallyNestedRadius),
                  borderSide: BorderSide(
                    color: scheme.primary.withValues(alpha: 0.65),
                    width: 1.2,
                  ),
                ),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                prefixIcon: const Icon(Icons.search_rounded, size: 20),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.clear_rounded, size: 18),
                        onPressed: () {
                          _searchController.clear();
                          setState(() => _query = '');
                        },
                      ),
              ),
            ),
          ),
        if (filtered.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
            child: Center(
              child: Text(
                widget.options.isEmpty ? '暂无可选项' : '无匹配选项',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          )
        else if (filtered.length <= 35)
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < filtered.length; i++) ...[
                    if (i > 0) const SizedBox(height: 4),
                    _buildOptionTile(filtered[i], scheme, theme),
                  ],
                ],
              ),
            ),
          )
        else
          Flexible(
            child: ListView.separated(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              itemCount: filtered.length,
              separatorBuilder: (_, _) => const SizedBox(height: 4),
              itemBuilder: (context, index) =>
                  _buildOptionTile(filtered[index], scheme, theme),
            ),
          ),
        Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            8,
            16,
            widget.showCloseButton ? 16 : 14,
          ),
          child: widget.showCloseButton
              ? Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    cancelButton,
                    const SizedBox(width: 10),
                    confirmButton,
                  ],
                )
              : Row(
                  children: [
                    Expanded(child: cancelButton),
                    const SizedBox(width: 12),
                    Expanded(child: confirmButton),
                  ],
                ),
        ),
      ],
    );
  }
}

/// Borderless 12dp tonal multi-select trigger matching [TallySelectField],
/// replacing flat `FilterChip` `Wrap` blocks across forms and filter sheets.
class TallyMultiSelectField<T> extends StatelessWidget {
  const TallyMultiSelectField({
    super.key,
    required this.label,
    required this.options,
    required this.values,
    required this.onChanged,
    this.placeholder = '未选择',
    this.enabled = true,
    this.isDense = false,
    this.enableSearch,
    this.maxSummaryItems = 3,
    this.sheetTitle,
    this.searchHintText = '搜索选项…',
    this.leading,
    this.helperText,
    this.errorText,
    this.modalKey,
  });

  final String label;
  final List<TallySelectOption<T>> options;
  final Set<T> values;
  final ValueChanged<Set<T>>? onChanged;
  final String placeholder;
  final bool enabled;
  final bool isDense;
  final bool? enableSearch;
  final int maxSummaryItems;
  final String? sheetTitle;
  final String searchHintText;
  final Widget? leading;
  final String? helperText;
  final String? errorText;
  final Key? modalKey;

  String _resolveSummaryText() {
    if (values.isEmpty) return placeholder;
    final matched = options
        .where((opt) => values.contains(opt.value))
        .toList(growable: false);
    if (matched.isEmpty) {
      return '已选 ${values.length} 项';
    }
    if (matched.length <= maxSummaryItems) {
      return matched.map((opt) => opt.label).join('、');
    }
    return '已选 ${matched.length} 项';
  }

  Future<void> _handleTap(BuildContext context) async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (onChanged == null) return;
    final resolvedTitle =
        sheetTitle ?? (label.trim().isNotEmpty ? label : '请选择');
    final picked = await showTallyMultiSelectSheetOrDialog<T>(
      context: context,
      title: resolvedTitle,
      options: options,
      initialValues: values,
      enableSearch: enableSearch,
      searchHintText: searchHintText,
      modalKey: modalKey,
    );
    if (picked != null && context.mounted) {
      onChanged!(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final hasLabel = label.trim().isNotEmpty;
    final isPlaceholder = values.isEmpty;
    final resolvedText = _resolveSummaryText();
    final hasError = errorText != null && errorText!.trim().isNotEmpty;
    final hasHelper =
        !hasError && helperText != null && helperText!.trim().isNotEmpty;
    final interactive = enabled && onChanged != null;

    final densityDy = theme.visualDensity.baseSizeAdjustment.dy;
    final minHeight = hasLabel
        ? (isDense
              ? (isDesktop ? 42.0 : 40.0)
              : math.max(44.0, (isDesktop ? 56.0 : 54.0) + densityDy))
        : (isDense
              ? (isDesktop ? 38.0 : 36.0)
              : math.max(36.0, (isDesktop ? 40.0 : 38.0) + densityDy));

    final fillColor = enabled
        ? tallyNestedSurfaceColor(scheme)
        : scheme.onSurface.withValues(alpha: 0.05);
    final labelColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : (hasError ? scheme.error : scheme.onSurfaceVariant);
    final valueColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : (isPlaceholder ? scheme.onSurfaceVariant : scheme.onSurface);
    final chevronColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : scheme.onSurfaceVariant;

    const hPad = 12.0;
    final vPad = hasLabel
        ? (isDense
              ? 4.0
              : math.max(4.0, (isDesktop ? 8.0 : 7.0) + densityDy / 2.0))
        : (isDense
              ? 6.0
              : math.max(5.0, (isDesktop ? 8.0 : 7.0) + densityDy / 2.0));

    final fieldBox = Material(
      color: fillColor,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
        side: hasError
            ? BorderSide(color: scheme.error, width: 1.2)
            : BorderSide.none,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
        onTap: interactive ? () => _handleTap(context) : null,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: minHeight),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: hPad, vertical: vPad),
            child: Row(
              children: [
                if (leading != null) ...[
                  ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: 40,
                      maxHeight: 40,
                    ),
                    child: FittedBox(fit: BoxFit.scaleDown, child: leading),
                  ),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (hasLabel) ...[
                        Text(
                          label,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            height: 1.15,
                            color: labelColor,
                          ),
                        ),
                        const SizedBox(height: 2),
                      ],
                      Text(
                        resolvedText,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style:
                            (isDense
                                    ? theme.textTheme.bodyMedium
                                    : theme.textTheme.bodyLarge)
                                ?.copyWith(height: 1.25, color: valueColor),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  Icons.keyboard_arrow_down_rounded,
                  size: 20,
                  color: chevronColor,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    if (!hasError && !hasHelper) return fieldBox;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        fieldBox,
        Padding(
          padding: const EdgeInsets.only(left: 14, right: 14, top: 6),
          child: Text(
            hasError ? errorText! : helperText!,
            style: theme.textTheme.bodySmall?.copyWith(
              color: hasError ? scheme.error : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}

/// Strict 7-column equal-width monthly calendar-day grid (`'1'`..`'31'` plus a
/// 4-column wide `'月末'` button for [endOfMonthToken]).
class TallyMonthDayGrid extends StatelessWidget {
  const TallyMonthDayGrid({
    super.key,
    required this.selectedTokens,
    required this.onToggleToken,
    this.enabled = true,
    this.endOfMonthToken = '-12',
    this.dayKeyBuilder,
    this.endOfMonthKey,
  });

  final Set<String> selectedTokens;
  final ValueChanged<String> onToggleToken;
  final bool enabled;
  final String endOfMonthToken;
  final Key Function(int day)? dayKeyBuilder;
  final Key? endOfMonthKey;

  Widget _buildCell({
    required ThemeData theme,
    required ColorScheme scheme,
    required String token,
    required String label,
    required String semanticsLabel,
    Key? cellKey,
  }) {
    final isSelected = selectedTokens.contains(token);
    final bgColor = !enabled
        ? (isSelected
              ? scheme.primaryContainer.withValues(alpha: 0.45)
              : scheme.onSurface.withValues(alpha: 0.05))
        : (isSelected
              ? scheme.primaryContainer
              : tallyNestedSurfaceColor(scheme));
    final fgColor = !enabled
        ? (isSelected
              ? scheme.onPrimaryContainer.withValues(alpha: 0.45)
              : scheme.onSurface.withValues(alpha: 0.38))
        : (isSelected ? scheme.onPrimaryContainer : scheme.onSurface);

    return Semantics(
      label: semanticsLabel,
      button: true,
      selected: isSelected,
      enabled: enabled,
      excludeSemantics: true,
      child: Material(
        color: bgColor,
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: cellKey,
          borderRadius: BorderRadius.circular(10),
          onTap: enabled ? () => onToggleToken(token) : null,
          child: SizedBox(
            height: 40,
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    label,
                    maxLines: 1,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: isSelected
                          ? FontWeight.w600
                          : FontWeight.w500,
                      color: fgColor,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    const gap = 6.0;

    return LayoutBuilder(
      builder: (context, constraints) {
        final hasFiniteWidth = constraints.maxWidth.isFinite;
        final cellWidth = hasFiniteWidth
            ? math.max(0.0, (constraints.maxWidth - 6 * gap) / 7.0)
            : 0.0;
        final endWidth = hasFiniteWidth ? (4 * cellWidth + 3 * gap) : 0.0;

        Widget wrapSingle(Widget child) => hasFiniteWidth
            ? SizedBox(width: cellWidth, child: child)
            : Expanded(child: child);

        Widget wrapEnd(Widget child) => hasFiniteWidth
            ? SizedBox(width: endWidth, child: child)
            : Expanded(flex: 4, child: child);

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var row = 0; row < 4; row++) ...[
              if (row > 0) const SizedBox(height: gap),
              Row(
                children: [
                  for (var col = 0; col < 7; col++) ...[
                    if (col > 0) const SizedBox(width: gap),
                    wrapSingle(
                      _buildCell(
                        theme: theme,
                        scheme: scheme,
                        token: '${row * 7 + col + 1}',
                        label: '${row * 7 + col + 1}',
                        semanticsLabel: '每月 ${row * 7 + col + 1} 日',
                        cellKey: dayKeyBuilder?.call(row * 7 + col + 1),
                      ),
                    ),
                  ],
                ],
              ),
            ],
            const SizedBox(height: gap),
            Row(
              children: [
                for (var day = 29; day <= 31; day++) ...[
                  if (day > 29) const SizedBox(width: gap),
                  wrapSingle(
                    _buildCell(
                      theme: theme,
                      scheme: scheme,
                      token: '$day',
                      label: '$day',
                      semanticsLabel: '每月 $day 日',
                      cellKey: dayKeyBuilder?.call(day),
                    ),
                  ),
                ],
                const SizedBox(width: gap),
                wrapEnd(
                  _buildCell(
                    theme: theme,
                    scheme: scheme,
                    token: endOfMonthToken,
                    label: '月末',
                    semanticsLabel: '每月月末',
                    cellKey: endOfMonthKey,
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

/// Pinned editor bottom submission bar with an optional inline error banner
/// anchored directly above the full-width primary Save button (`UI_GUIDE` §2,
/// Decision 4A).
class TallyEditorBottomBar extends StatelessWidget {
  const TallyEditorBottomBar({
    super.key,
    required this.isDesktop,
    required this.onSave,
    required this.busy,
    this.enabled = true,
    this.saveLabel = '保存',
    this.busyLabel = '保存中…',
    this.saveButtonKey,
    this.errorText,
    this.errorKey,
  });

  final bool isDesktop;
  final VoidCallback? onSave;
  final bool busy;
  final bool enabled;
  final String saveLabel;
  final String busyLabel;
  final Key? saveButtonKey;
  final String? errorText;
  final Key? errorKey;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final trimmedError = errorText?.trim();
    final hasError = trimmedError != null && trimmedError.isNotEmpty;

    return SafeArea(
      top: false,
      child: Center(
        heightFactor: 1.0,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: Padding(
            padding: isDesktop
                ? const EdgeInsets.fromLTRB(20, 8, 20, 14)
                : const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (hasError) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.errorContainer,
                      borderRadius: BorderRadius.circular(kTallyNestedRadius),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 1),
                          child: Icon(
                            Icons.error_outline_rounded,
                            size: 18,
                            color: scheme.onErrorContainer,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            trimmedError,
                            key: errorKey,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onErrorContainer,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    key: saveButtonKey,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(double.infinity, 48),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(kTallyNestedRadius),
                      ),
                    ),
                    onPressed: (busy || !enabled) ? null : onSave,
                    child: Text(busy ? busyLabel : saveLabel),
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

/// Smoothly scrolls the first mounted [GlobalKey] in [orderedFieldKeys] into
/// the upper-middle area of its enclosing [Scrollable] so the user immediately
/// sees the missing or invalid field (`UI_GUIDE` §2, Decision 4A).
Future<void> scrollToFirstFormError(
  Iterable<GlobalKey> orderedFieldKeys,
) async {
  for (final key in orderedFieldKeys) {
    final ctx = key.currentContext;
    if (ctx != null && ctx.mounted) {
      await Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        alignment: 0.18,
      );
      return;
    }
  }
}
