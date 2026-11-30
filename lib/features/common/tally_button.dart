import 'package:flutter/material.dart';

import '../../app/adaptive.dart';
import 'tally_card.dart';

/// Soft tonal fill color used by secondary / functional action buttons.
Color tallySoftButtonFillColor(ColorScheme s) => s.brightness == Brightness.dark
    ? Color.lerp(s.surfaceContainerHigh, s.primaryContainer, 0.42)!
    : Color.lerp(s.surfaceContainerLowest, s.primaryContainer, 0.55)!;

/// Shared Material 3 `labelLarge`-aligned button text style (`14sp`, `w600`)
/// preserving the desktop Simplified Chinese font fallback chain so Windows
/// DirectWrite does not fall back to Japanese glyphs when `ButtonStyleButton`
/// replaces `defaultStyleOf` with `themeStyle.textStyle`.
TextStyle _tallyButtonTextStyle({required bool isDesktop}) => TextStyle(
  fontSize: 14,
  fontWeight: FontWeight.w600,
  fontFamilyFallback: isDesktop ? desktopCjkFontFallback : null,
);

/// Borderless 12dp rounded-rectangle style for soft tonal action buttons.
ButtonStyle tallySoftButtonStyle(
  ColorScheme s, {
  bool compact = false,
  bool isDesktop = false,
  EdgeInsetsGeometry? padding,
  Size? minimumSize,
}) => FilledButton.styleFrom(
  elevation: 0,
  shadowColor: Colors.transparent,
  surfaceTintColor: Colors.transparent,
  backgroundColor: tallySoftButtonFillColor(s),
  foregroundColor: s.onPrimaryContainer,
  iconColor: s.brightness == Brightness.dark ? s.onPrimaryContainer : s.primary,
  disabledBackgroundColor: s.onSurface.withValues(alpha: 0.06),
  disabledForegroundColor: s.onSurface.withValues(alpha: 0.38),
  disabledIconColor: s.onSurface.withValues(alpha: 0.38),
  minimumSize: minimumSize ?? Size(0, compact ? 34 : (isDesktop ? 40 : 42)),
  padding:
      padding ??
      EdgeInsets.symmetric(
        horizontal: compact ? 10 : 14,
        vertical: compact ? 6 : 10,
      ),
  tapTargetSize: compact ? MaterialTapTargetSize.shrinkWrap : null,
  visualDensity: compact ? VisualDensity.compact : VisualDensity.standard,
  textStyle: _tallyButtonTextStyle(isDesktop: isDesktop),
  shape: RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(kTallyNestedRadius),
  ),
);

/// Global primary solid [FilledButtonThemeData] for form submit and dialog
/// confirmation actions (keeps M3 primary fill, unifies 12dp corner radius).
FilledButtonThemeData tallyPrimaryButtonTheme(
  ColorScheme s, {
  required bool isDesktop,
}) => FilledButtonThemeData(
  style: FilledButton.styleFrom(
    elevation: 0,
    shadowColor: Colors.transparent,
    surfaceTintColor: Colors.transparent,
    minimumSize: Size(0, isDesktop ? 40 : 42),
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    visualDensity: VisualDensity.standard,
    textStyle: _tallyButtonTextStyle(isDesktop: isDesktop),
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(kTallyNestedRadius),
    ),
  ),
);

/// Global fallback [OutlinedButtonThemeData] mapping remaining outlined buttons
/// to borderless 12dp soft primary-tinted blocks.
OutlinedButtonThemeData tallySoftOutlinedButtonTheme(
  ColorScheme s, {
  required bool isDesktop,
}) => OutlinedButtonThemeData(
  style: OutlinedButton.styleFrom(
    elevation: 0,
    shadowColor: Colors.transparent,
    surfaceTintColor: Colors.transparent,
    side: BorderSide.none,
    backgroundColor: tallySoftButtonFillColor(s),
    foregroundColor: s.onPrimaryContainer,
    iconColor: s.brightness == Brightness.dark
        ? s.onPrimaryContainer
        : s.primary,
    disabledBackgroundColor: s.onSurface.withValues(alpha: 0.06),
    disabledForegroundColor: s.onSurface.withValues(alpha: 0.38),
    disabledIconColor: s.onSurface.withValues(alpha: 0.38),
    minimumSize: Size(0, isDesktop ? 40 : 42),
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
    visualDensity: VisualDensity.standard,
    textStyle: _tallyButtonTextStyle(isDesktop: isDesktop),
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(kTallyNestedRadius),
    ),
  ),
);

/// Global [TextButtonThemeData] aligned to the 12dp rounded-rectangle radius
/// and matching `40dp` (desktop) / `42dp` (mobile) height with [TallySoftButton].
TextButtonThemeData tallyTextButtonTheme(
  ColorScheme s, {
  bool isDesktop = false,
}) => TextButtonThemeData(
  style: TextButton.styleFrom(
    minimumSize: Size(0, isDesktop ? 40 : 42),
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
    visualDensity: VisualDensity.standard,
    textStyle: _tallyButtonTextStyle(isDesktop: isDesktop),
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(kTallyNestedRadius),
    ),
  ),
);

/// Global [FloatingActionButtonThemeData] aligned to the 16dp card radius.
FloatingActionButtonThemeData tallyFabTheme(ColorScheme s) =>
    FloatingActionButtonThemeData(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyCardRadius),
      ),
    );

/// Borderless 12dp soft tonal action button that directly subclasses
/// [FilledButton] so `widget is FilledButton` remains `true`.
class TallySoftButton extends FilledButton {
  const TallySoftButton({
    super.key,
    required super.onPressed,
    super.onLongPress,
    super.style,
    super.focusNode,
    super.autofocus = false,
    super.clipBehavior,
    this.compact = false,
    this.padding,
    this.minimumSize,
    required Widget super.child,
  });

  TallySoftButton.icon({
    super.key,
    required super.onPressed,
    super.onLongPress,
    super.style,
    super.focusNode,
    super.autofocus = false,
    super.clipBehavior,
    this.compact = false,
    this.padding,
    this.minimumSize,
    required Widget icon,
    required Widget label,
  }) : super(
         child: _TallySoftButtonWithIconChild(icon: icon, label: label),
       );

  final bool compact;
  final EdgeInsetsGeometry? padding;
  final Size? minimumSize;

  @override
  ButtonStyle defaultStyleOf(BuildContext context) {
    final base = super.defaultStyleOf(context);
    final theme = Theme.of(context);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final labelLarge = theme.textTheme.labelLarge;
    final existingFallback = labelLarge?.fontFamilyFallback;
    final resolvedFallback = isDesktop
        ? (existingFallback != null && existingFallback.isNotEmpty
              ? existingFallback
              : desktopCjkFontFallback)
        : existingFallback;
    final resolvedTextStyle =
        labelLarge?.copyWith(
          fontSize: labelLarge.fontSize ?? 14,
          fontWeight: FontWeight.w600,
          fontFamilyFallback: resolvedFallback,
        ) ??
        _tallyButtonTextStyle(isDesktop: isDesktop);

    return tallySoftButtonStyle(
          theme.colorScheme,
          compact: compact,
          isDesktop: isDesktop,
          padding: padding,
          minimumSize: minimumSize,
        )
        .copyWith(
          mouseCursor: base.mouseCursor,
          textStyle: WidgetStatePropertyAll<TextStyle?>(resolvedTextStyle),
        )
        .merge(base);
  }

  @override
  ButtonStyle? themeStyleOf(BuildContext context) => null;
}

class _TallySoftButtonWithIconChild extends StatelessWidget {
  const _TallySoftButtonWithIconChild({
    required this.icon,
    required this.label,
  });

  final Widget icon;
  final Widget label;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      icon,
      const SizedBox(width: 8),
      Flexible(child: label),
    ],
  );
}
