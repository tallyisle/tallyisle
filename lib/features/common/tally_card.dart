import 'package:flutter/material.dart';

import '../../data/db/database.dart';
import '../../data/repo/ledger_queries.dart' show statEntryOf;
import '../../domain/rules/income_expense.dart';
import 'common.dart' show formatCurrencyMinor, formatDate;

/// Outer horizontal page gutter shared by every borderless tonal card.
const double kTallyPageHorizontalPadding = 16.0;

/// Trailing gap appended after a row of [TallyAppBarIconButton] actions so the
/// rightmost 24dp icon glyph (7px inner padding inside a 38x38 target) aligns
/// its visual right edge with [kTallyPageHorizontalPadding] (`7 + 9 = 16`).
const double kTallyAppBarActionsTrailingGap = 9.0;

/// Corner radius of top-level borderless tonal cards.
const double kTallyCardRadius = 16.0;

/// Corner radius of nested tonal sub-blocks inside a card.
const double kTallyNestedRadius = 12.0;

/// Primary top-bar title font size (`20sp`) shared by the 4 main tabs
/// (`明细`, `统计`, `资产`, `更多`), while secondary pages keep `18sp` via
/// [tallyAppBarTheme].
const double kTallyMainTabTitleFontSize = 20.0;

/// Default outer margin of a [TallyDailyRecordCard].
const EdgeInsets kTallyDailyCardMargin = EdgeInsets.fromLTRB(
  kTallyPageHorizontalPadding,
  0,
  kTallyPageHorizontalPadding,
  10,
);

/// Tonal fill of a top-level borderless card for [s].
Color tallyCardColorFromScheme(ColorScheme s) => s.brightness == Brightness.dark
    ? s.surfaceContainerLow
    : Color.lerp(s.surfaceContainerLow, s.surfaceContainer, 0.55)!;

/// Tonal fill of a top-level borderless card for the ambient theme.
Color tallyCardColor(BuildContext context) =>
    tallyCardColorFromScheme(Theme.of(context).colorScheme);

/// Tonal fill of a nested sub-block (12dp radius, no border) inside a card.
Color tallyNestedSurfaceColor(ColorScheme s) => s.brightness == Brightness.dark
    ? s.surfaceContainerHigh.withValues(alpha: 0.65)
    : s.surfaceContainerHighest.withValues(alpha: 0.45);

/// Global borderless tonal [CardThemeData] (zero margin, 16dp radius).
CardThemeData tallyCardTheme(ColorScheme s) => CardThemeData(
  elevation: 0,
  surfaceTintColor: Colors.transparent,
  color: tallyCardColorFromScheme(s),
  margin: EdgeInsets.zero,
  clipBehavior: Clip.antiAlias,
  shape: RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(kTallyCardRadius),
  ),
);

/// Global flat 18sp SemiBold zero-tint [AppBarThemeData] shared by mobile and
/// desktop themes so top bars never shift tone while scrolling.
AppBarThemeData tallyAppBarTheme(
  ColorScheme scheme, {
  List<String>? fontFamilyFallback,
}) => AppBarThemeData(
  backgroundColor: scheme.surface,
  surfaceTintColor: Colors.transparent,
  scrolledUnderElevation: 0,
  elevation: 0,
  centerTitle: false,
  titleSpacing: kTallyPageHorizontalPadding,
  titleTextStyle: TextStyle(
    fontSize: 18,
    fontWeight: FontWeight.w600,
    color: scheme.onSurface,
    fontFamilyFallback: fontFamilyFallback,
  ),
);

/// Compact 38x38 AppBar action icon button whose 24dp icon glyph sits 7px from
/// each horizontal edge, aligning the rightmost action with
/// [kTallyPageHorizontalPadding] (`7 + 9 = 16`) when followed by
/// [kTallyAppBarActionsTrailingGap].
class TallyAppBarIconButton extends StatelessWidget {
  const TallyAppBarIconButton({
    super.key,
    required this.icon,
    this.tooltip,
    this.onPressed,
  });

  final Widget icon;
  final String? tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      // Keep VisualDensity.standard so Material 3 does not subtract 8dp from
      // the explicit 38x38 box (which would shrink it to 30x30 and shift the
      // 24dp icon 4px off the 16px right gutter).
      visualDensity: VisualDensity.standard,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 38, height: 38),
      style: const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
      icon: icon,
      onPressed: onPressed,
    );
  }
}

/// Custom-painted rounded shirt silhouette icon (`👚/👕` outline without a coat
/// hanger) for the "外观与主题" quick action.
///
/// Matches Material Outlined icons' `24×24` geometry with `2.0` stroke width,
/// round caps, and round joins, and inherits ambient [IconTheme] sizing/color.
class TallyThemeShirtIcon extends StatelessWidget {
  const TallyThemeShirtIcon({super.key, this.size, this.color});

  final double? size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final iconTheme = IconTheme.of(context);
    final resolvedSize = size ?? iconTheme.size ?? 22.0;
    final resolvedColor =
        color ??
        iconTheme.color ??
        Theme.of(context).colorScheme.onSurfaceVariant;
    return SizedBox.square(
      dimension: resolvedSize,
      child: CustomPaint(
        painter: _TallyThemeShirtIconPainter(
          color: resolvedColor,
          strokeWidth: 2.0 * (resolvedSize / 24.0),
        ),
      ),
    );
  }
}

class _TallyThemeShirtIconPainter extends CustomPainter {
  const _TallyThemeShirtIconPainter({
    required this.color,
    required this.strokeWidth,
  });

  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final sx = size.width / 24.0;
    final sy = size.height / 24.0;

    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final path = Path()
      // Rounded crew neckline across the top center.
      ..moveTo(8.5 * sx, 3.5 * sy)
      ..quadraticBezierTo(12.0 * sx, 9.0 * sy, 15.5 * sx, 3.5 * sy)
      // Right shoulder & short sleeve down to the underarm.
      ..lineTo(21.2 * sx, 6.8 * sy)
      ..lineTo(19.3 * sx, 11.2 * sy)
      ..lineTo(17.0 * sx, 10.2 * sy)
      // Gently contoured right torso to a rounded bottom hem.
      ..quadraticBezierTo(16.6 * sx, 14.8 * sy, 17.2 * sx, 19.3 * sy)
      ..quadraticBezierTo(17.2 * sx, 20.5 * sy, 16.0 * sx, 20.5 * sy)
      ..lineTo(8.0 * sx, 20.5 * sy)
      // Rounded bottom-left corner & gently contoured left torso.
      ..quadraticBezierTo(6.8 * sx, 20.5 * sy, 6.8 * sx, 19.3 * sy)
      ..quadraticBezierTo(7.4 * sx, 14.8 * sy, 7.0 * sx, 10.2 * sy)
      // Left underarm, short sleeve & shoulder back to collar.
      ..lineTo(4.7 * sx, 11.2 * sy)
      ..lineTo(2.8 * sx, 6.8 * sy)
      ..close();

    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_TallyThemeShirtIconPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.strokeWidth != strokeWidth;
}

/// Borderless arrow-free soft tonal capsule for top-bar period/filter triggers.
class TallyTopBarPill extends StatelessWidget {
  const TallyTopBarPill({
    super.key,
    required this.label,
    this.labelKey,
    this.highlighted = false,
    this.maxWidth = 148,
    required this.onTap,
  });

  final String label;
  final Key? labelKey;
  final bool highlighted;
  final double maxWidth;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bg = highlighted
        ? scheme.secondaryContainer
        : tallyNestedSurfaceColor(scheme);
    final fg = highlighted ? scheme.onSecondaryContainer : scheme.onSurface;
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Text(
              label,
              key: labelKey,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelLarge?.copyWith(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Capsule-free plain-text top-bar period trigger for main tabs (`明细` & `统计`).
class TallyTopBarPeriodButton extends StatelessWidget {
  const TallyTopBarPeriodButton({
    super.key,
    required this.label,
    this.labelKey,
    this.highlighted = false,
    this.maxWidth = 148,
    required this.onTap,
  });

  final String label;
  final Key? labelKey;
  final bool highlighted;
  final double maxWidth;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fg = highlighted ? scheme.primary : scheme.onSurfaceVariant;
    final weight = highlighted ? FontWeight.w600 : FontWeight.w500;
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Text(
              label,
              key: labelKey,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleSmall?.copyWith(
                fontSize: 15,
                fontWeight: weight,
                color: fg,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

const List<String> _weekdayNames = <String>[
  '周一',
  '周二',
  '周三',
  '周四',
  '周五',
  '周六',
  '周日',
];

/// "2026-11-25 周三": keeps the [formatDate] prefix and appends the weekday.
String formatDateWithWeekday(DateTime d) =>
    '${formatDate(d)} ${_weekdayNames[d.weekday - 1]}';

/// One calendar day of records, in the order they were supplied.
typedef TallyRecordDayGroup = ({DateTime day, List<LedgerRecord> records});

/// Groups consecutive [records] that share a local calendar day.
List<TallyRecordDayGroup> groupRecordsByDay(Iterable<LedgerRecord> records) {
  final groups = <TallyRecordDayGroup>[];
  String? currentKey;
  for (final r in records) {
    final time = DateTime.fromMillisecondsSinceEpoch(r.recordTime);
    final key = formatDate(time);
    if (key != currentKey || groups.isEmpty) {
      currentKey = key;
      groups.add((
        day: DateTime(time.year, time.month, time.day),
        records: <LedgerRecord>[],
      ));
    }
    groups.last.records.add(r);
  }
  return groups;
}

/// Borderless 16dp tonal card holding one day of records: a header row with
/// the date + weekday on the left and the day's expense / income subtotal on
/// the right, followed by [children] with no dividers in between.
class TallyDailyRecordCard extends StatelessWidget {
  const TallyDailyRecordCard({
    super.key,
    required this.day,
    required this.records,
    required this.children,
    this.margin = kTallyDailyCardMargin,
    this.showSubtotal = true,
    this.summaryOverride,
    this.currencySymbol,
  });

  final DateTime day;

  /// Records of [day] used for the subtotal (same rules as the period summary).
  final List<LedgerRecord> records;

  /// Record widgets of the day, rendered without dividers.
  final List<Widget> children;

  final EdgeInsetsGeometry margin;

  /// Hide the subtotal when [records] may be an incomplete slice of the day
  /// (e.g. a paginated search result), so a partial sum is never shown.
  final bool showSubtotal;

  /// Optional precomputed daily summary (e.g. converted with `RateTable`
  /// fallback). Falls back to `aggregateIncomeExpense(records.map(statEntryOf))`
  /// when `null`.
  final IncomeExpense? summaryOverride;

  /// Optional base currency symbol for subtotal display (defaults to `'¥'`).
  final String? currencySymbol;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final summary = showSubtotal
        ? (summaryOverride ?? aggregateIncomeExpense(records.map(statEntryOf)))
        : IncomeExpense.zero;
    final symbol = (currencySymbol != null && currencySymbol!.isNotEmpty)
        ? currencySymbol!
        : '¥';
    final subtotalStyle = theme.textTheme.labelMedium?.copyWith(
      color: scheme.onSurfaceVariant,
    );
    final dayKey = formatDate(day);

    return Card(
      key: Key('daily-card-$dayKey'),
      margin: margin,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      formatDateWithWeekday(day),
                      key: Key('daily-card-date-$dayKey'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelLarge?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (summary.expense != BigInt.zero)
                    Padding(
                      padding: const EdgeInsets.only(left: 10),
                      child: Text(
                        '支 ${formatCurrencyMinor(summary.expense, symbol)}',
                        key: Key('daily-card-expense-$dayKey'),
                        maxLines: 1,
                        style: subtotalStyle,
                      ),
                    ),
                  if (summary.income != BigInt.zero)
                    Padding(
                      padding: const EdgeInsets.only(left: 10),
                      child: Text(
                        '收 ${formatCurrencyMinor(summary.income, symbol)}',
                        key: Key('daily-card-income-$dayKey'),
                        maxLines: 1,
                        style: subtotalStyle,
                      ),
                    ),
                ],
              ),
            ),
            ...children,
          ],
        ),
      ),
    );
  }
}
