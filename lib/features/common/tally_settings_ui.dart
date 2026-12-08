import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/adaptive.dart';
import 'desktop_modal_page.dart';
import 'tally_card.dart';
import 'tally_sheet_or_dialog.dart';

/// Semantic tone for the trailing current-value label in [TallyValueNavRow].
enum TallyValueTone { neutral, primary, warning, muted }

/// Borderless `16dp` tonal card container for a block of homogeneous settings
/// rows (either all switches or all choice/navigation/action rows), with zero
/// horizontal dividers and zero nested dark surface boxes.
class TallySettingsCard extends StatelessWidget {
  const TallySettingsCard({
    super.key,
    required this.children,
    this.padding = const EdgeInsets.symmetric(vertical: 4),
    this.margin = EdgeInsets.zero,
  });

  /// Convenience constructor for wrapping a single custom widget inside a
  /// borderless `16dp` settings card.
  TallySettingsCard.child({
    super.key,
    required Widget child,
    this.padding = const EdgeInsets.all(16),
    this.margin = EdgeInsets.zero,
  }) : children = <Widget>[child];

  final List<Widget> children;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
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
          children: children,
        ),
      ),
    );
  }
}

/// Functional settings section with a compact header, one or more `16dp`
/// [TallySettingsCard] blocks separated by an `8dp` gap, and an optional bottom
/// [caption] or custom [footer].
///
/// Either supply [children] (wrapped automatically in a single
/// [TallySettingsCard]) or supply [cards] (for sections containing both a
/// switch block and a choice/navigation block under the same functional
/// heading).
class TallySettingsSection extends StatelessWidget {
  const TallySettingsSection({
    super.key,
    required this.title,
    this.trailing,
    this.children,
    this.cards,
    this.caption,
    this.footer,
    this.cardGap = 8.0,
    this.cardPadding = const EdgeInsets.symmetric(vertical: 4),
    this.margin = EdgeInsets.zero,
  }) : assert(
         (children != null) ^ (cards != null),
         'Provide either children (for a single card) or cards (for multiple cards).',
       );

  /// Explicit multi-card constructor for sections that split switches and
  /// choice/navigation rows into separate `16dp` cards with an `8dp` gap.
  const TallySettingsSection.cards({
    super.key,
    required this.title,
    required List<Widget> this.cards,
    this.trailing,
    this.caption,
    this.footer,
    this.cardGap = 8.0,
    this.margin = EdgeInsets.zero,
  }) : children = null,
       cardPadding = const EdgeInsets.symmetric(vertical: 4);

  final String title;
  final Widget? trailing;
  final List<Widget>? children;
  final List<Widget>? cards;
  final String? caption;
  final Widget? footer;
  final double cardGap;
  final EdgeInsetsGeometry cardPadding;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final resolvedCards =
        cards ??
        <Widget>[TallySettingsCard(padding: cardPadding, children: children!)];

    final titleText = Text(
      title,
      style: theme.textTheme.labelMedium?.copyWith(
        fontWeight: FontWeight.w600,
        color: scheme.onSurfaceVariant,
        letterSpacing: 0.3,
      ),
    );

    final Widget headerWidget;
    if (trailing == null) {
      headerWidget = Padding(
        padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
        child: titleText,
      );
    } else {
      headerWidget = Padding(
        padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final maxTrailingWidth = constraints.maxWidth.isFinite
                ? math.max(48.0, constraints.maxWidth * 0.6)
                : 220.0;
            return Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(child: titleText),
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxTrailingWidth),
                  child: trailing!,
                ),
              ],
            );
          },
        ),
      );
    }

    final hasCaption = caption != null && caption!.isNotEmpty;

    return Padding(
      padding: margin,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          headerWidget,
          for (var i = 0; i < resolvedCards.length; i++) ...[
            if (i > 0) SizedBox(height: cardGap),
            resolvedCards[i],
          ],
          if (hasCaption)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 4, 0),
              child: Text(
                caption!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ),
          if (footer != null)
            Padding(padding: const EdgeInsets.only(top: 6), child: footer!),
        ],
      ),
    );
  }
}

/// Icon-free left-label, right-[Switch] row for settings cards.
///
/// Tapping anywhere on the row toggles [onChanged] when enabled. Horizontal
/// padding (`16px` left, `12px` right) and typography match [TallyValueNavRow].
class TallySwitchRow extends StatelessWidget {
  const TallySwitchRow({
    super.key,
    this.rowKey,
    this.switchKey,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
    this.dense = true,
    this.enabled = true,
  });

  final Key? rowKey;
  final Key? switchKey;
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final bool dense;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final effectiveOnChanged = enabled ? onChanged : null;
    final isEnabled = effectiveOnChanged != null;
    final hasSubtitle = subtitle != null && subtitle!.isNotEmpty;
    final verticalPad = dense
        ? (hasSubtitle ? 8.0 : 6.0)
        : (hasSubtitle ? 12.0 : 10.0);

    return InkWell(
      key: rowKey,
      onTap: isEnabled ? () => effectiveOnChanged(!value) : null,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: dense ? 48.0 : 54.0),
        child: Padding(
          padding: EdgeInsets.fromLTRB(16, verticalPad, 12, verticalPad),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: _SettingsRowTitleColumn(
                  title: title,
                  subtitle: subtitle,
                  enabled: isEnabled,
                  titleColor: scheme.onSurface,
                ),
              ),
              const SizedBox(width: 12),
              Switch(
                key: switchKey,
                value: value,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                onChanged: effectiveOnChanged,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Icon-free left-label, right-value + `›` navigation/choice row for settings
/// cards.
///
/// Constrains the trailing value cluster relative to available row width so
/// narrow viewports (`320px` at `1.8x` text scale) never overflow [RenderBox].
class TallyValueNavRow extends StatelessWidget {
  const TallyValueNavRow({
    super.key,
    this.rowKey,
    this.valueKey,
    required this.title,
    this.subtitle,
    this.value,
    this.valueTone = TallyValueTone.neutral,
    this.valueDotColor,
    this.onTap,
    this.subPageBuilder,
    this.enabled = true,
    this.showChevron = true,
    this.dense = true,
  });

  final Key? rowKey;
  final Key? valueKey;
  final String title;
  final String? subtitle;
  final String? value;
  final TallyValueTone valueTone;
  final Color? valueDotColor;
  final VoidCallback? onTap;

  /// Optional inline sub-page builder pushed via [TallyInlineStackScope] using
  /// this row's own [BuildContext] (eliminating the need for an extra
  /// [Builder] when calling from a parent `State.build` method).
  final TallyInlineSubPage Function(BuildContext context)? subPageBuilder;

  final bool enabled;
  final bool showChevron;
  final bool dense;

  Color _resolveValueColor(ColorScheme scheme) {
    if (!enabled) {
      return scheme.onSurfaceVariant.withValues(alpha: 0.45);
    }
    return switch (valueTone) {
      TallyValueTone.neutral => scheme.onSurfaceVariant,
      TallyValueTone.primary => scheme.primary,
      TallyValueTone.warning => scheme.error,
      TallyValueTone.muted => scheme.onSurfaceVariant.withValues(alpha: 0.6),
    };
  }

  FontWeight _resolveValueWeight() {
    return switch (valueTone) {
      TallyValueTone.primary || TallyValueTone.warning => FontWeight.w600,
      TallyValueTone.neutral || TallyValueTone.muted => FontWeight.w400,
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hasSubtitle = subtitle != null && subtitle!.isNotEmpty;
    final hasValue = value != null && value!.isNotEmpty;
    final hasDot = valueDotColor != null;
    final verticalPad = dense
        ? (hasSubtitle ? 8.0 : 10.0)
        : (hasSubtitle ? 12.0 : 13.0);

    final VoidCallback? effectiveOnTap;
    if (!enabled) {
      effectiveOnTap = null;
    } else if (onTap != null) {
      effectiveOnTap = onTap;
    } else if (subPageBuilder != null) {
      effectiveOnTap = () =>
          TallyInlineStackScope.of(context).push(subPageBuilder!(context));
    } else {
      effectiveOnTap = null;
    }

    return InkWell(
      key: rowKey,
      onTap: effectiveOnTap,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: dense ? 48.0 : 54.0),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            verticalPad,
            showChevron ? 12 : 16,
            verticalPad,
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final avail = constraints.maxWidth.isFinite
                  ? constraints.maxWidth
                  : 360.0;
              final fixedTrailing =
                  (hasDot ? 18.0 : 0.0) + (showChevron ? 22.0 : 0.0);
              final maxValueWidth = (avail * 0.46 - fixedTrailing).clamp(
                36.0,
                156.0,
              );

              final hasTrailingCluster = hasDot || hasValue || showChevron;

              return Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: _SettingsRowTitleColumn(
                      title: title,
                      subtitle: subtitle,
                      enabled: enabled,
                      titleColor: scheme.onSurface,
                    ),
                  ),
                  if (hasTrailingCluster) ...[
                    const SizedBox(width: 12),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (hasDot) ...[
                          Container(
                            width: 12,
                            height: 12,
                            decoration: BoxDecoration(
                              color: enabled
                                  ? valueDotColor
                                  : valueDotColor!.withValues(alpha: 0.45),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: scheme.outlineVariant.withValues(
                                  alpha: 0.55,
                                ),
                                width: 1,
                              ),
                            ),
                          ),
                          if (hasValue || showChevron) const SizedBox(width: 6),
                        ],
                        if (hasValue)
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: maxValueWidth,
                            ),
                            child: Text(
                              value!,
                              key: valueKey,
                              maxLines: 1,
                              softWrap: false,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.end,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontSize: 14,
                                fontWeight: _resolveValueWeight(),
                                color: _resolveValueColor(scheme),
                              ),
                            ),
                          ),
                        if (showChevron) ...[
                          if (hasValue) const SizedBox(width: 2),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 20,
                            color: enabled
                                ? scheme.onSurfaceVariant.withValues(
                                    alpha: 0.72,
                                  )
                                : scheme.onSurfaceVariant.withValues(
                                    alpha: 0.32,
                                  ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Icon-free action row WITHOUT a navigation `›` chevron (used for immediate
/// in-place actions such as locking the app or triggering a one-shot task).
class TallyActionRow extends StatelessWidget {
  const TallyActionRow({
    super.key,
    this.rowKey,
    required this.title,
    this.subtitle,
    this.trailing,
    this.destructive = false,
    this.onTap,
    this.enabled = true,
    this.dense = true,
  });

  final Key? rowKey;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final bool destructive;
  final VoidCallback? onTap;
  final bool enabled;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hasSubtitle = subtitle != null && subtitle!.isNotEmpty;
    final verticalPad = dense
        ? (hasSubtitle ? 8.0 : 10.0)
        : (hasSubtitle ? 12.0 : 13.0);
    final baseTitleColor = destructive ? scheme.error : scheme.onSurface;

    return InkWell(
      key: rowKey,
      onTap: enabled ? onTap : null,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: dense ? 48.0 : 54.0),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            verticalPad,
            trailing == null ? 16 : 12,
            verticalPad,
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final maxTrailingWidth = constraints.maxWidth.isFinite
                  ? math.max(48.0, constraints.maxWidth * 0.48)
                  : 180.0;
              return Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: _SettingsRowTitleColumn(
                      title: title,
                      subtitle: subtitle,
                      enabled: enabled,
                      titleColor: baseTitleColor,
                    ),
                  ),
                  if (trailing != null) ...[
                    const SizedBox(width: 12),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxTrailingWidth),
                      child: trailing!,
                    ),
                  ],
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _SettingsRowTitleColumn extends StatelessWidget {
  const _SettingsRowTitleColumn({
    required this.title,
    required this.subtitle,
    required this.enabled,
    required this.titleColor,
  });

  final String title;
  final String? subtitle;
  final bool enabled;
  final Color titleColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hasSubtitle = subtitle != null && subtitle!.isNotEmpty;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyLarge?.copyWith(
            fontSize: 15,
            fontWeight: FontWeight.w500,
            color: enabled ? titleColor : titleColor.withValues(alpha: 0.38),
          ),
        ),
        if (hasSubtitle)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              subtitle!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: enabled
                    ? scheme.onSurfaceVariant
                    : scheme.onSurfaceVariant.withValues(alpha: 0.45),
                height: 1.35,
              ),
            ),
          ),
      ],
    );
  }
}

/// Option descriptor for [TallyOptionListPage].
class TallyOptionItem<T> {
  const TallyOptionItem({
    required this.value,
    required this.label,
    this.subtitle,
    this.dotColor,
    this.key,
    this.enabled = true,
  });

  final T value;
  final String label;
  final String? subtitle;
  final Color? dotColor;
  final Key? key;
  final bool enabled;
}

/// Reusable single-select option list body for [TallyInlineStackScaffold] and
/// [TallyInlineStackModal] sub-pages.
///
/// Renders options inside a borderless `16dp` [TallySettingsCard], highlighting
/// the selected item with `scheme.primary` and a trailing checkmark. Selecting
/// an item calls [onSelected] and, when [popOnSelect] is `true`, automatically
/// pops the enclosing [TallyInlineStackScope].
class TallyOptionListPage<T> extends StatelessWidget {
  const TallyOptionListPage({
    super.key,
    required this.options,
    required this.selectedValue,
    required this.onSelected,
    this.popOnSelect = true,
    this.sectionTitle,
    this.caption,
    this.header,
    this.footer,
    this.cardKey,
    this.padding,
    this.scrollable,
  });

  final List<TallyOptionItem<T>> options;
  final T selectedValue;
  final ValueChanged<T> onSelected;
  final bool popOnSelect;
  final String? sectionTitle;
  final String? caption;
  final Widget? header;
  final Widget? footer;
  final Key? cardKey;
  final EdgeInsetsGeometry? padding;
  final bool? scrollable;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    final card = TallySettingsCard(
      key: cardKey,
      children: [
        for (final item in options)
          _buildOptionRow(
            context: context,
            theme: theme,
            scheme: scheme,
            item: item,
            isSelected: item.value == selectedValue,
          ),
      ],
    );

    final hasSectionTitle = sectionTitle != null && sectionTitle!.isNotEmpty;
    final hasCaption = caption != null && caption!.isNotEmpty;

    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (header != null) ...[header!, const SizedBox(height: 12)],
        if (hasSectionTitle)
          TallySettingsSection(
            title: sectionTitle!,
            caption: caption,
            cards: <Widget>[card],
          )
        else ...[
          card,
          if (hasCaption)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 4, 0),
              child: Text(
                caption!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ),
        ],
        if (footer != null) ...[const SizedBox(height: 12), footer!],
      ],
    );

    final insideModalScrollHost = _TallyInlineModalScrollHost.isActive(context);

    return LayoutBuilder(
      builder: (context, constraints) {
        final shouldScroll =
            scrollable ??
            (!insideModalScrollHost && constraints.hasBoundedHeight);
        if (!shouldScroll) {
          final resolvedPadding = padding ?? EdgeInsets.zero;
          if (resolvedPadding == EdgeInsets.zero) {
            return content;
          }
          return Padding(padding: resolvedPadding, child: content);
        }
        return SingleChildScrollView(
          primary: false,
          padding:
              padding ??
              const EdgeInsets.fromLTRB(
                kTallyPageHorizontalPadding,
                10,
                kTallyPageHorizontalPadding,
                32,
              ),
          child: content,
        );
      },
    );
  }

  Widget _buildOptionRow({
    required BuildContext context,
    required ThemeData theme,
    required ColorScheme scheme,
    required TallyOptionItem<T> item,
    required bool isSelected,
  }) {
    final hasSubtitle = item.subtitle != null && item.subtitle!.isNotEmpty;
    final labelColor = !item.enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : (isSelected ? scheme.primary : scheme.onSurface);

    return InkWell(
      key: item.key,
      onTap: !item.enabled
          ? null
          : () {
              final scope = popOnSelect
                  ? TallyInlineStackScope.maybeOf(context)
                  : null;
              onSelected(item.value);
              scope?.pop();
            },
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48.0),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            hasSubtitle ? 8 : 10,
            14,
            hasSubtitle ? 8 : 10,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (item.dotColor != null) ...[
                Container(
                  width: 14,
                  height: 14,
                  decoration: BoxDecoration(
                    color: item.enabled
                        ? item.dotColor
                        : item.dotColor!.withValues(alpha: 0.45),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: scheme.outlineVariant.withValues(alpha: 0.55),
                      width: 1,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.label,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        fontSize: 15,
                        fontWeight: isSelected
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: labelColor,
                      ),
                    ),
                    if (hasSubtitle)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          item.subtitle!,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: item.enabled
                                ? scheme.onSurfaceVariant
                                : scheme.onSurfaceVariant.withValues(
                                    alpha: 0.45,
                                  ),
                            height: 1.35,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              if (isSelected)
                Icon(
                  Icons.check_rounded,
                  size: 20,
                  color: item.enabled
                      ? scheme.primary
                      : scheme.primary.withValues(alpha: 0.45),
                )
              else
                const SizedBox(width: 20, height: 20),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shows an adaptive single-select option sheet (20dp bottom sheet with drag
/// handle and no `×` on mobile; 20dp centered dialog with right [CloseButton]
/// on desktop/tablet) backed by [TallyOptionListPage].
Future<T?> showTallyOptionSheetOrDialog<T>({
  required BuildContext context,
  required String title,
  required List<TallyOptionItem<T>> options,
  required T selectedValue,
  Key? modalKey,
  double maxDialogWidth = 460,
}) {
  return showTallyAdaptiveSheetOrDialog<T>(
    context: context,
    maxDialogWidth: maxDialogWidth,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      final isDialog = DesktopAdaptive.useCenteredModalDialog(ctx);
      final horizontalPad = isDialog ? 20.0 : 16.0;

      return Column(
        key: modalKey,
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              horizontalPad,
              isDialog ? 14 : 6,
              isDialog ? 10 : horizontalPad,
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
                if (isDialog) ...[
                  const SizedBox(width: 8),
                  CloseButton(onPressed: () => Navigator.of(ctx).pop()),
                ],
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              primary: false,
              padding: EdgeInsets.fromLTRB(
                horizontalPad,
                4,
                horizontalPad,
                isDialog ? 20 : 16,
              ),
              child: TallyOptionListPage<T>(
                options: options,
                selectedValue: selectedValue,
                popOnSelect: false,
                scrollable: false,
                onSelected: (v) => Navigator.of(ctx).pop(v),
              ),
            ),
          ),
        ],
      );
    },
  );
}

/// Descriptor for an inline sub-page pushed onto a [TallyInlineStackController]
/// inside [TallyInlineStackScaffold] or [TallyInlineStackModal].
class TallyInlineSubPage {
  const TallyInlineSubPage({
    required this.id,
    required this.title,
    required this.builder,
    this.actions = const <Widget>[],
  });

  final String id;
  final String title;
  final WidgetBuilder builder;
  final List<Widget> actions;
}

/// Imperative navigation stack controller for in-frame settings sub-pages.
class TallyInlineStackController extends ChangeNotifier {
  TallyInlineStackController();

  final List<TallyInlineSubPage> _stack = <TallyInlineSubPage>[];

  /// Unmodifiable snapshot of currently pushed sub-pages (bottom to top).
  List<TallyInlineSubPage> get stack =>
      List<TallyInlineSubPage>.unmodifiable(_stack);

  /// Number of pushed inline sub-pages (`0` at root).
  int get depth => _stack.length;

  /// Whether the stack is currently at root (`depth == 0`).
  bool get isEmpty => _stack.isEmpty;

  /// Whether at least one inline sub-page can be popped (`depth > 0`).
  bool get canPop => _stack.isNotEmpty;

  /// Active topmost sub-page, or `null` when at root.
  TallyInlineSubPage? get current => _stack.isEmpty ? null : _stack.last;

  /// Pushes [page] onto the inline stack. If the current top sub-page already
  /// has the same [TallyInlineSubPage.id], updates it in place so rapid double
  /// taps never stack duplicate copies of the same sub-page.
  void push(TallyInlineSubPage page) {
    if (_stack.isNotEmpty && _stack.last.id == page.id) {
      _stack[_stack.length - 1] = page;
      notifyListeners();
      return;
    }
    _stack.add(page);
    notifyListeners();
  }

  /// Pops the topmost inline sub-page, returning `true` if a sub-page was
  /// popped or `false` if already at root.
  bool pop() {
    if (_stack.isEmpty) return false;
    _stack.removeLast();
    notifyListeners();
    return true;
  }

  /// Clears all pushed sub-pages and returns directly to root.
  void popToRoot() {
    if (_stack.isEmpty) return;
    _stack.clear();
    notifyListeners();
  }
}

/// Inherited scope exposing inline sub-page navigation (`push`, `pop`,
/// `canPop`, `depth`) to descendants of [TallyInlineStackScaffold] and
/// [TallyInlineStackModal].
class TallyInlineStackScope
    extends InheritedNotifier<TallyInlineStackController> {
  const TallyInlineStackScope({
    super.key,
    required TallyInlineStackController controller,
    required super.child,
  }) : super(notifier: controller);

  TallyInlineStackController get controller => notifier!;

  int get depth => controller.depth;

  bool get canPop => controller.canPop;

  TallyInlineSubPage? get current => controller.current;

  void push(TallyInlineSubPage page) => controller.push(page);

  bool pop() => controller.pop();

  void popToRoot() => controller.popToRoot();

  static TallyInlineStackScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TallyInlineStackScope>();

  static TallyInlineStackScope of(BuildContext context) {
    final scope = maybeOf(context);
    assert(
      scope != null,
      'TallyInlineStackScope.of() called with a context that does not contain a '
      'TallyInlineStackScaffold or TallyInlineStackModal.',
    );
    return scope!;
  }
}

class _TallyInlineModalScrollHost extends InheritedWidget {
  const _TallyInlineModalScrollHost({required super.child});

  static bool isActive(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_TallyInlineModalScrollHost>() !=
      null;

  @override
  bool updateShouldNotify(_TallyInlineModalScrollHost oldWidget) => false;
}

class _InlineStackEntry {
  _InlineStackEntry({required this.seq, required this.page});

  final int seq;
  TallyInlineSubPage page;
  final GlobalKey subtreeKey = GlobalKey();
  final ScrollController scrollController = ScrollController();

  void dispose() {
    scrollController.dispose();
  }
}

/// Back-button key shared by [TallyInlineStackScaffold] and
/// [TallyInlineStackModal] when an inline sub-page is active.
const Key kTallyInlineBackButtonKey = Key('tally_inline_back_button');

/// Host A: Standalone page / desktop-modal-page scaffold with an inline
/// sub-page stack (`SettingsPage`, `DiyToolbarSettingsPage`,
/// `AppLockSettingsPage`, `ReminderPage`, `McpSettingsPage`).
///
/// - Intercepts system back (`PopScope`) and physical `Escape` key so pushed
///   sub-pages pop first before closing the page or centered desktop modal.
/// - Switches `AppBar` title, leading `←` (`Key('tally_inline_back_button')`),
///   and actions while preserving the rightmost `×` on desktop centered modal
///   routes (`>= 720px`).
/// - Keeps root [body] mounted inside [Offstage] so root scroll offset is
///   preserved across sub-page navigation, with a horizontal slide+fade
///   transition.
class TallyInlineStackScaffold extends StatefulWidget {
  const TallyInlineStackScaffold({
    super.key,
    this.scaffoldKey,
    this.controller,
    required this.rootTitle,
    this.rootTitleWidget,
    this.body,
    this.bodyBuilder,
    this.rootActions = const <Widget>[],
    this.rootLeading,
    this.rootBottom,
    this.floatingActionButton,
    this.automaticallyImplyLeading,
    this.isModal,
    this.closeButtonKey,
    this.onClose,
    this.subPageMaxContentWidth,
  }) : assert(
         (body != null) ^ (bodyBuilder != null),
         'Provide either body or bodyBuilder.',
       );

  final Key? scaffoldKey;
  final TallyInlineStackController? controller;
  final String rootTitle;
  final Widget? rootTitleWidget;
  final Widget? body;

  /// Builder whose [BuildContext] is already inside [TallyInlineStackScope], so
  /// callbacks can call `TallyInlineStackScope.of(ctx).push(...)` directly.
  final WidgetBuilder? bodyBuilder;

  final List<Widget> rootActions;
  final Widget? rootLeading;
  final PreferredSizeWidget? rootBottom;
  final Widget? floatingActionButton;
  final bool? automaticallyImplyLeading;
  final bool? isModal;
  final Key? closeButtonKey;
  final VoidCallback? onClose;
  final double? subPageMaxContentWidth;

  @override
  State<TallyInlineStackScaffold> createState() =>
      _TallyInlineStackScaffoldState();
}

class _TallyInlineStackScaffoldState extends State<TallyInlineStackScaffold>
    with SingleTickerProviderStateMixin {
  TallyInlineStackController? _internalController;
  final GlobalKey _rootSubtreeKey = GlobalKey();
  final List<_InlineStackEntry> _entries = <_InlineStackEntry>[];
  late final AnimationController _animController;
  late final CurvedAnimation _curvedAnim;
  int _seqCounter = 0;
  int _lastDepth = 0;
  bool _isPushTransition = true;

  TallyInlineStackController get _controller =>
      widget.controller ??
      (_internalController ??= TallyInlineStackController());

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
      value: 1.0,
    );
    _curvedAnim = CurvedAnimation(
      parent: _animController,
      curve: Curves.easeOutCubic,
    );
    _syncEntriesWithController(animate: false);
    _controller.addListener(_handleStackChanged);
  }

  @override
  void didUpdateWidget(covariant TallyInlineStackScaffold oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      (oldWidget.controller ?? _internalController)?.removeListener(
        _handleStackChanged,
      );
      if (widget.controller != null) {
        _internalController?.dispose();
        _internalController = null;
      }
      _syncEntriesWithController(animate: false);
      _controller.addListener(_handleStackChanged);
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_handleStackChanged);
    _internalController?.dispose();
    for (final entry in _entries) {
      entry.dispose();
    }
    _curvedAnim.dispose();
    _animController.dispose();
    super.dispose();
  }

  void _handleStackChanged() {
    if (!mounted) return;
    setState(() {
      _syncEntriesWithController(animate: true);
    });
  }

  void _syncEntriesWithController({required bool animate}) {
    final target = _controller.stack;
    var common = 0;
    while (common < _entries.length &&
        common < target.length &&
        _entries[common].page.id == target[common].id) {
      _entries[common].page = target[common];
      common++;
    }
    for (var i = _entries.length - 1; i >= common; i--) {
      _entries[i].dispose();
      _entries.removeAt(i);
    }
    for (var i = common; i < target.length; i++) {
      _entries.add(_InlineStackEntry(seq: ++_seqCounter, page: target[i]));
    }

    final nextDepth = _entries.length;
    if (animate && nextDepth != _lastDepth) {
      _isPushTransition = nextDepth > _lastDepth;
      _animController.forward(from: 0.0);
    }
    _lastDepth = nextDepth;
  }

  void _handleModalClose(BuildContext context) {
    if (widget.onClose != null) {
      widget.onClose!();
      return;
    }
    final nav = Navigator.of(context);
    if (_controller.canPop && nav.canPop()) {
      nav.pop();
    } else {
      nav.maybePop();
    }
  }

  Widget _wrapSubPageContent(BuildContext context, Widget child) {
    final maxWidth = widget.subPageMaxContentWidth;
    if (maxWidth == null || !DesktopAdaptive.isDesktop(context)) {
      return child;
    }
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: child,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = widget.isModal ?? isCenteredModalPopupRoute(context);
    final activePage = _entries.isEmpty ? null : _entries.last.page;
    final hasSubPage = activePage != null;

    final activeSlideAnimation = Tween<Offset>(
      begin: Offset(_isPushTransition ? 0.07 : -0.04, 0.0),
      end: Offset.zero,
    ).animate(_curvedAnim);
    final activeFadeAnimation = Tween<double>(
      begin: _isPushTransition ? 0.0 : 0.72,
      end: 1.0,
    ).animate(_curvedAnim);

    const idleSlide = AlwaysStoppedAnimation<Offset>(Offset.zero);
    const idleFade = AlwaysStoppedAnimation<double>(1.0);

    final scaffold = Scaffold(
      key: widget.scaffoldKey,
      appBar: AppBar(
        leading: hasSubPage
            ? IconButton(
                key: kTallyInlineBackButtonKey,
                icon: const Icon(Icons.arrow_back_rounded),
                tooltip: '返回',
                onPressed: _controller.pop,
              )
            : widget.rootLeading,
        automaticallyImplyLeading: hasSubPage
            ? false
            : (widget.automaticallyImplyLeading ?? !isPopupModal),
        scrolledUnderElevation: isDesktop ? 0 : null,
        title: hasSubPage
            ? Text(activePage.title)
            : (widget.rootTitleWidget ?? Text(widget.rootTitle)),
        bottom: hasSubPage ? null : widget.rootBottom,
        actions: buildModalAppBarActions(
          context,
          isModal: isPopupModal,
          actions: hasSubPage ? activePage.actions : widget.rootActions,
          closeButtonKey: widget.closeButtonKey,
          onClose: hasSubPage
              ? () => _handleModalClose(context)
              : widget.onClose,
        ),
      ),
      floatingActionButton: hasSubPage ? null : widget.floatingActionButton,
      body: ClipRect(
        child: Stack(
          fit: StackFit.expand,
          children: [
            _buildStageLayer(
              isActive: !hasSubPage,
              slide: !hasSubPage ? activeSlideAnimation : idleSlide,
              fade: !hasSubPage ? activeFadeAnimation : idleFade,
              child: KeyedSubtree(
                key: _rootSubtreeKey,
                child: widget.bodyBuilder != null
                    ? Builder(builder: widget.bodyBuilder!)
                    : widget.body!,
              ),
            ),
            for (var i = 0; i < _entries.length; i++)
              _buildStageLayer(
                key: ValueKey<int>(_entries[i].seq),
                isActive: i == _entries.length - 1,
                slide: i == _entries.length - 1
                    ? activeSlideAnimation
                    : idleSlide,
                fade: i == _entries.length - 1 ? activeFadeAnimation : idleFade,
                child: PrimaryScrollController.none(
                  child: KeyedSubtree(
                    key: _entries[i].subtreeKey,
                    child: Builder(
                      builder: (subCtx) => _wrapSubPageContent(
                        subCtx,
                        _entries[i].page.builder(subCtx),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );

    return TallyInlineStackScope(
      controller: _controller,
      child: PopScope<Object?>(
        canPop: !hasSubPage,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _controller.canPop) {
            _controller.pop();
          }
        },
        child: Focus(
          canRequestFocus: false,
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape &&
                (ModalRoute.of(context)?.isCurrent ?? true)) {
              if (_controller.canPop) {
                _controller.pop();
                return KeyEventResult.handled;
              }
              if (isPopupModal) {
                Navigator.of(context).maybePop();
                return KeyEventResult.handled;
              }
            }
            return KeyEventResult.ignored;
          },
          child: FocusScope(autofocus: true, child: scaffold),
        ),
      ),
    );
  }
}

/// Host B: Adaptive bottom-sheet / centered-dialog panel with an inline
/// sub-page stack (for panels presented inside [showTallyAdaptiveSheetOrDialog]
/// or `showAutomationAdaptiveSheetOrDialog`).
///
/// - Pinned header row: shows [rootTitle] + optional [rootHeaderActions] at
///   root, or `←` (`Key('tally_inline_back_button')`) + sub-page title +
///   sub-page actions when a sub-page is pushed. Renders a trailing
///   [CloseButton] (`×`) ONLY when `DesktopAdaptive.useCenteredModalDialog` is
///   `true` (never on mobile bottom sheets).
/// - Intercepts system back (`PopScope`) and physical `Escape` key so sub-pages
///   pop first without dismissing the sheet or dialog.
/// - Wraps the scrollable body in [AnimatedSize] (`220ms`,
///   [Curves.easeOutCubic], [Alignment.topCenter]) + `Flexible(child: ClipRect)`
///   while keeping the root scroll view alive inside [Offstage] so scroll
///   offset is preserved on pop.
class TallyInlineStackModal extends StatefulWidget {
  const TallyInlineStackModal({
    super.key,
    this.controller,
    required this.rootTitle,
    this.body,
    this.bodyBuilder,
    this.rootHeaderActions = const <Widget>[],
    this.rootFooterActions = const <Widget>[],
    this.scrollableRoot = true,
    this.rootScrollController,
    this.horizontalPadding,
    this.showDialogCloseButton = true,
    this.closeButtonKey,
    this.onClose,
  }) : assert(
         (body != null) ^ (bodyBuilder != null),
         'Provide either body or bodyBuilder.',
       );

  final TallyInlineStackController? controller;
  final String rootTitle;
  final Widget? body;

  /// Builder whose [BuildContext] is already inside [TallyInlineStackScope], so
  /// callbacks can call `TallyInlineStackScope.of(ctx).push(...)` directly.
  final WidgetBuilder? bodyBuilder;

  final List<Widget> rootHeaderActions;
  final List<Widget> rootFooterActions;
  final bool scrollableRoot;
  final ScrollController? rootScrollController;
  final double? horizontalPadding;
  final bool showDialogCloseButton;
  final Key? closeButtonKey;
  final VoidCallback? onClose;

  @override
  State<TallyInlineStackModal> createState() => _TallyInlineStackModalState();
}

class _TallyInlineStackModalState extends State<TallyInlineStackModal>
    with SingleTickerProviderStateMixin {
  TallyInlineStackController? _internalController;
  ScrollController? _internalRootScrollController;
  final GlobalKey _rootSubtreeKey = GlobalKey();
  final List<_InlineStackEntry> _entries = <_InlineStackEntry>[];
  late final AnimationController _animController;
  late final CurvedAnimation _curvedAnim;
  int _seqCounter = 0;
  int _lastDepth = 0;
  bool _isPushTransition = true;

  TallyInlineStackController get _controller =>
      widget.controller ??
      (_internalController ??= TallyInlineStackController());

  ScrollController get _rootScrollController =>
      widget.rootScrollController ??
      (_internalRootScrollController ??= ScrollController());

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
      value: 1.0,
    );
    _curvedAnim = CurvedAnimation(
      parent: _animController,
      curve: Curves.easeOutCubic,
    );
    _syncEntriesWithController(animate: false);
    _controller.addListener(_handleStackChanged);
  }

  @override
  void didUpdateWidget(covariant TallyInlineStackModal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      (oldWidget.controller ?? _internalController)?.removeListener(
        _handleStackChanged,
      );
      if (widget.controller != null) {
        _internalController?.dispose();
        _internalController = null;
      }
      _syncEntriesWithController(animate: false);
      _controller.addListener(_handleStackChanged);
    }
    if (oldWidget.rootScrollController != widget.rootScrollController &&
        widget.rootScrollController != null) {
      _internalRootScrollController?.dispose();
      _internalRootScrollController = null;
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_handleStackChanged);
    _internalController?.dispose();
    _internalRootScrollController?.dispose();
    for (final entry in _entries) {
      entry.dispose();
    }
    _curvedAnim.dispose();
    _animController.dispose();
    super.dispose();
  }

  void _handleStackChanged() {
    if (!mounted) return;
    setState(() {
      _syncEntriesWithController(animate: true);
    });
  }

  void _syncEntriesWithController({required bool animate}) {
    final target = _controller.stack;
    var common = 0;
    while (common < _entries.length &&
        common < target.length &&
        _entries[common].page.id == target[common].id) {
      _entries[common].page = target[common];
      common++;
    }
    for (var i = _entries.length - 1; i >= common; i--) {
      _entries[i].dispose();
      _entries.removeAt(i);
    }
    for (var i = common; i < target.length; i++) {
      _entries.add(_InlineStackEntry(seq: ++_seqCounter, page: target[i]));
    }

    final nextDepth = _entries.length;
    if (animate && nextDepth != _lastDepth) {
      _isPushTransition = nextDepth > _lastDepth;
      _animController.forward(from: 0.0);
    }
    _lastDepth = nextDepth;
  }

  void _handleClose(BuildContext context) {
    if (widget.onClose != null) {
      widget.onClose!();
      return;
    }
    final nav = Navigator.of(context);
    if (_controller.canPop && nav.canPop()) {
      nav.pop();
    } else {
      nav.maybePop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final horizontalPad = widget.horizontalPadding ?? (isDialog ? 20.0 : 16.0);
    final activePage = _entries.isEmpty ? null : _entries.last.page;
    final hasSubPage = activePage != null;
    final headerActions = hasSubPage
        ? activePage.actions
        : widget.rootHeaderActions;
    final showClose = isDialog && widget.showDialogCloseButton;
    final showFooterActions =
        !hasSubPage && widget.rootFooterActions.isNotEmpty;

    final activeSlideAnimation = Tween<Offset>(
      begin: Offset(_isPushTransition ? 0.07 : -0.04, 0.0),
      end: Offset.zero,
    ).animate(_curvedAnim);
    final activeFadeAnimation = Tween<double>(
      begin: _isPushTransition ? 0.0 : 0.72,
      end: 1.0,
    ).animate(_curvedAnim);

    const idleSlide = AlwaysStoppedAnimation<Offset>(Offset.zero);
    const idleFade = AlwaysStoppedAnimation<double>(1.0);

    final bodyBottomPad = showFooterActions ? 12.0 : 20.0;
    final rootKeyed = KeyedSubtree(
      key: _rootSubtreeKey,
      child: widget.bodyBuilder != null
          ? Builder(builder: widget.bodyBuilder!)
          : widget.body!,
    );
    final Widget rootScrollLayer = widget.scrollableRoot
        ? SingleChildScrollView(
            controller: _rootScrollController,
            primary: false,
            padding: EdgeInsets.fromLTRB(
              horizontalPad,
              6,
              horizontalPad,
              bodyBottomPad,
            ),
            child: rootKeyed,
          )
        : rootKeyed;

    final leftHeaderPad = hasSubPage
        ? math.max(8.0, horizontalPad - 8.0)
        : horizontalPad;
    final rightHeaderPad = showClose ? 10.0 : horizontalPad;

    final panel = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            leftHeaderPad,
            isDialog ? 14 : 6,
            rightHeaderPad,
            10,
          ),
          child: Row(
            children: [
              if (hasSubPage) ...[
                IconButton(
                  key: kTallyInlineBackButtonKey,
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(
                    width: 36,
                    height: 36,
                  ),
                  style: const ButtonStyle(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: const Icon(Icons.arrow_back_rounded, size: 22),
                  tooltip: '返回',
                  onPressed: _controller.pop,
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(
                  hasSubPage ? activePage.title : widget.rootTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              for (final action in headerActions) ...[
                const SizedBox(width: 6),
                action,
              ],
              if (showClose) ...[
                SizedBox(width: headerActions.isNotEmpty ? 12 : 8),
                CloseButton(
                  key: widget.closeButtonKey,
                  onPressed: () => _handleClose(context),
                ),
              ],
            ],
          ),
        ),
        Flexible(
          child: ClipRect(
            child: AnimatedSize(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: Stack(
                children: [
                  _buildStageLayer(
                    isActive: !hasSubPage,
                    slide: !hasSubPage ? activeSlideAnimation : idleSlide,
                    fade: !hasSubPage ? activeFadeAnimation : idleFade,
                    child: rootScrollLayer,
                  ),
                  for (var i = 0; i < _entries.length; i++)
                    _buildStageLayer(
                      key: ValueKey<int>(_entries[i].seq),
                      isActive: i == _entries.length - 1,
                      slide: i == _entries.length - 1
                          ? activeSlideAnimation
                          : idleSlide,
                      fade: i == _entries.length - 1
                          ? activeFadeAnimation
                          : idleFade,
                      child: PrimaryScrollController.none(
                        child: _TallyInlineModalScrollHost(
                          child: SingleChildScrollView(
                            controller: _entries[i].scrollController,
                            primary: false,
                            padding: EdgeInsets.fromLTRB(
                              horizontalPad,
                              6,
                              horizontalPad,
                              20,
                            ),
                            child: KeyedSubtree(
                              key: _entries[i].subtreeKey,
                              child: Builder(
                                builder: (subCtx) =>
                                    _entries[i].page.builder(subCtx),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        if (showFooterActions)
          SafeArea(
            top: false,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                horizontalPad,
                4,
                horizontalPad,
                isDialog ? 16 : 14,
              ),
              child: Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: widget.rootFooterActions,
              ),
            ),
          ),
      ],
    );

    return TallyInlineStackScope(
      controller: _controller,
      child: PopScope<Object?>(
        canPop: !hasSubPage,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _controller.canPop) {
            _controller.pop();
          }
        },
        child: Focus(
          canRequestFocus: false,
          onKeyEvent: (_, event) {
            if (_controller.canPop &&
                event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape &&
                (ModalRoute.of(context)?.isCurrent ?? true)) {
              _controller.pop();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: FocusScope(autofocus: true, child: panel),
        ),
      ),
    );
  }
}

Widget _buildStageLayer({
  Key? key,
  required bool isActive,
  required Animation<Offset> slide,
  required Animation<double> fade,
  required Widget child,
}) {
  return Offstage(
    key: key,
    offstage: !isActive,
    child: TickerMode(
      enabled: isActive,
      child: ExcludeSemantics(
        excluding: !isActive,
        child: ExcludeFocus(
          excluding: !isActive,
          child: FadeTransition(
            opacity: fade,
            child: SlideTransition(position: slide, child: child),
          ),
        ),
      ),
    ),
  );
}
