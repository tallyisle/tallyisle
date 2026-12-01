import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';
import '../../app/desktop_shell.dart' show DesktopNavigationScaffold;
import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/annual_report.dart';
import '../../domain/rules/billing_period.dart';
import '../../domain/rules/category_stats.dart';
import '../../domain/rules/tag_stats.dart';
import '../books/book_switcher_modal.dart';
import '../budget/budget_widgets.dart' show tonalCardColor;
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../common/year_month_picker_dialog.dart';
import 'annual_report_providers.dart';
import 'asset_trend_page.dart';
import 'category_stats_page.dart';
import 'category_stats_providers.dart';
import 'tag_stats_page.dart' show TagColorDot, parseTagColor;
import 'tag_stats_providers.dart'
    show
        TagStatsPeriodMode,
        tagRankingsBucketProvider,
        tagStatsOffsetProvider,
        tagStatsPeriodModeProvider;

/// Interactive bottom "统计" Tab hub supporting month/year period switching,
/// expense/income dimension switching, trend overview, category donut+ranking,
/// top single bills, monthly bill summary table, tag & account rankings, and
/// asset trend overview.
class StatsPage extends ConsumerStatefulWidget {
  const StatsPage({super.key});

  @override
  ConsumerState<StatsPage> createState() => _StatsPageState();
}

class _StatsPageState extends ConsumerState<StatsPage> {
  bool _pickingBook = false;

  void _syncCategoryStatsState() {
    final granularity = ref.read(statsHubGranularityProvider);
    final offset = ref.read(statsHubOffsetProvider);
    final dimension = ref.read(statsHubDimensionProvider);
    ref.read(categoryStatsRangeKindProvider.notifier).setRangeKind(granularity);
    ref.read(categoryStatsOffsetProvider.notifier).setOffset(offset);
    ref.read(categoryStatsDimensionProvider.notifier).setDimension(dimension);
    ref.read(categoryStatsFilterConfigProvider.notifier).reset();
  }

  void _openCategoryStatsDetail() {
    _syncCategoryStatsState();
    context.push('/stats/category');
  }

  void _openCategoryDrilldownFromHub(int categoryId) {
    _syncCategoryStatsState();
    context.push('/stats/category/$categoryId');
  }

  void _syncTagStatsState() {
    final granularity = ref.read(statsHubGranularityProvider);
    final offset = ref.read(statsHubOffsetProvider);
    final dimension = ref.read(statsHubDimensionProvider);
    ref
        .read(tagStatsPeriodModeProvider.notifier)
        .setMode(
          granularity == StatRangeKind.year
              ? TagStatsPeriodMode.year
              : TagStatsPeriodMode.month,
        );
    ref.read(tagStatsOffsetProvider.notifier).setOffset(offset);
    ref
        .read(tagRankingsBucketProvider.notifier)
        .setBucket(StatBucket.fromStatDimension(dimension));
  }

  void _openTagRankings() {
    _syncTagStatsState();
    context.push('/stats/tags');
  }

  void _openTagDetail(TagRankingItem item) {
    _syncTagStatsState();
    context.push('/stats/tag/${item.tagId}');
  }

  void _switchGranularity(StatRangeKind target, BillingPeriod activePeriod) {
    final current = ref.read(statsHubGranularityProvider);
    if (current == target) return;
    final startDay = ref.read(currentBookProvider).value?.startDay ?? 1;
    final now = DateTime.now();
    ref.read(statsHubGranularityProvider.notifier).setGranularity(target);
    if (target == StatRangeKind.year) {
      final curYear = BillingPeriod.containingYear(now, startDay);
      ref
          .read(statsHubOffsetProvider.notifier)
          .setOffset(activePeriod.year - curYear.year);
    } else {
      final curMonth = BillingPeriod.containing(now, startDay);
      if (activePeriod.year == curMonth.year) {
        ref.read(statsHubOffsetProvider.notifier).reset();
      } else {
        ref
            .read(statsHubOffsetProvider.notifier)
            .setOffset((activePeriod.year - curMonth.year) * 12);
      }
    }
  }

  void _jumpToMonth(int year, int month) {
    final startDay = ref.read(currentBookProvider).value?.startDay ?? 1;
    final curMonth = BillingPeriod.containing(DateTime.now(), startDay);
    final newOffset = (year - curMonth.year) * 12 + (month - curMonth.month);
    ref
        .read(statsHubGranularityProvider.notifier)
        .setGranularity(StatRangeKind.month);
    ref.read(statsHubOffsetProvider.notifier).setOffset(newOffset);
  }

  Future<void> _pickPeriod(
    BillingPeriod activePeriod,
    StatRangeKind granularity,
    int startDay,
  ) async {
    final now = DateTime.now();
    if (granularity == StatRangeKind.year) {
      final curYear = BillingPeriod.containingYear(now, startDay);
      final picked = await showYearOnlyPickerDialog(
        context,
        initialYear: activePeriod.year,
        currentYear: curYear.year,
      );
      if (picked != null && mounted) {
        ref
            .read(statsHubOffsetProvider.notifier)
            .setOffset(picked - curYear.year);
      }
    } else {
      final curMonth = BillingPeriod.containing(now, startDay);
      final picked = await showYearMonthPickerDialog(
        context,
        initialYear: activePeriod.year,
        initialMonth: activePeriod.month,
        currentYear: curMonth.year,
        currentMonth: curMonth.month,
      );
      if (picked != null && mounted) {
        final newOffset =
            (picked.year - curMonth.year) * 12 +
            (picked.month - curMonth.month);
        ref.read(statsHubOffsetProvider.notifier).setOffset(newOffset);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bookAsync = ref.watch(currentBookProvider);
    final book = bookAsync.value;
    final startDay = book?.startDay ?? 1;
    final currentBookId = ref.watch(currentBookIdProvider).value ?? 1;
    final granularity = ref.watch(statsHubGranularityProvider);
    final offset = ref.watch(statsHubOffsetProvider);
    final dimension = ref.watch(statsHubDimensionProvider);
    final activePeriodAsync = ref.watch(statsHubActivePeriodProvider);

    final now = DateTime.now();
    final fallbackPeriod = granularity == StatRangeKind.year
        ? BillingPeriod.year(
            BillingPeriod.containingYear(now, startDay).year + offset,
            startDay,
          )
        : BillingPeriod.starting(
            BillingPeriod.containing(now, startDay).year,
            BillingPeriod.containing(now, startDay).month + offset,
            startDay,
          );
    final activePeriod = activePeriodAsync.value ?? fallbackPeriod;

    final isExpandedDesktop = DesktopAdaptive.isExpandedDesktop(context);
    final hasExpandedSidebar =
        isExpandedDesktop &&
        context.findAncestorWidgetOfExactType<DesktopNavigationScaffold>() !=
            null;

    final overviewTrendCard = _StatsOverviewTrendCard(
      key: const Key('stats-overview-trend-card'),
      dimension: dimension,
      granularity: granularity,
    );
    final categoryCard = _StatsCategoryOverviewCard(
      key: const Key('stats-category-overview-card'),
      dimension: dimension,
      onOpenDetail: _openCategoryStatsDetail,
      onTapCategory: _openCategoryDrilldownFromHub,
    );
    final topBillsCard = _StatsTopBillsCard(
      key: const Key('stats-top-bills-card'),
      dimension: dimension,
      onTapBill: (recordId) => context.push('/record/$recordId'),
    );
    final monthlyBillsCard = _StatsMonthlyBillsCard(
      key: const Key('stats-monthly-bills-card'),
      selectedYear: activePeriod.year,
      selectedMonth: granularity == StatRangeKind.month
          ? activePeriod.month
          : null,
      bookId: currentBookId,
      startDay: startDay,
      onOpenAnnualReport: () =>
          context.push('/stats/annual?year=${activePeriod.year}'),
      onSelectMonth: (m) => _jumpToMonth(m.year, m.month),
    );
    final tagCard = _TagStatsOverviewCard(
      key: const Key('stats-tag-overview-card'),
      dimension: dimension,
      onOpenAll: _openTagRankings,
      onTapTag: _openTagDetail,
    );
    final accountRankingCard = _StatsAccountRankingCard(
      key: const Key('stats-account-ranking-card'),
      dimension: dimension,
      onTapAccount: (assetId) => context.push('/assets/$assetId'),
    );
    final trendCard = AssetTrendOverviewCard(
      onTap: () => context.push('/stats/trend'),
    );

    Widget gutter(Widget card) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: card,
    );

    Widget buildControlBar({required EdgeInsetsGeometry padding}) =>
        _StatsStickyControlBar(
          key: const Key('stats-sticky-control-bar'),
          granularity: granularity,
          dimension: dimension,
          padding: padding,
          onSelectGranularity: (kind) => _switchGranularity(kind, activePeriod),
          onSelectDimension: (dim) =>
              ref.read(statsHubDimensionProvider.notifier).setDimension(dim),
        );

    final stackedList = ListView(
      key: const Key('stats-hub-list'),
      padding: const EdgeInsets.only(top: 4, bottom: 32),
      children: [
        buildControlBar(padding: const EdgeInsets.symmetric(horizontal: 16)),
        gutter(overviewTrendCard),
        gutter(categoryCard),
        gutter(topBillsCard),
        gutter(monthlyBillsCard),
        gutter(tagCard),
        gutter(accountRankingCard),
        gutter(trendCard),
      ],
    );

    final periodLabel = granularity == StatRangeKind.year
        ? '${activePeriod.year}年'
        : '${activePeriod.year}年${activePeriod.month}月';
    final appBarTitleStyle =
        (theme.appBarTheme.titleTextStyle ?? theme.textTheme.titleMedium)
            ?.copyWith(
              fontSize: 18,
              fontWeight: FontWeight.w600,
              color: scheme.onSurface,
            );

    final desktopPeriodStrip = Container(
      decoration: BoxDecoration(
        color: tallyCardColorFromScheme(scheme),
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            key: const Key('stats-period-prev'),
            tooltip: '上一期',
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints.tightFor(width: 32, height: 32),
            padding: EdgeInsets.zero,
            style: const ButtonStyle(
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () =>
                ref.read(statsHubOffsetProvider.notifier).previous(),
            icon: const Icon(Icons.chevron_left, size: 20),
          ),
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 92),
            child: InkWell(
              key: const Key('stats-period-picker-trigger'),
              borderRadius: BorderRadius.circular(8),
              onTap: () => _pickPeriod(activePeriod, granularity, startDay),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                child: Text(
                  periodLabel,
                  key: const Key('stats-period-label'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
          IconButton(
            key: const Key('stats-period-next'),
            tooltip: '下一期',
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints.tightFor(width: 32, height: 32),
            padding: EdgeInsets.zero,
            style: const ButtonStyle(
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () => ref.read(statsHubOffsetProvider.notifier).next(),
            icon: const Icon(Icons.chevron_right, size: 20),
          ),
          if (offset != 0) ...[
            const SizedBox(width: 2),
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: PeriodResetPill(
                key: const Key('stats-period-reset'),
                label: granularity == StatRangeKind.year ? '回今年' : '回本月',
                onTap: () => ref.read(statsHubOffsetProvider.notifier).reset(),
              ),
            ),
          ],
        ],
      ),
    );

    final appBarActions = <Widget>[
      TallyAppBarIconButton(
        key: const Key('stats-annual-action'),
        tooltip: '年度统计',
        icon: const Icon(Icons.summarize_outlined),
        onPressed: () =>
            context.push('/stats/annual?year=${activePeriod.year}'),
      ),
      TallyAppBarIconButton(
        key: const Key('stats-trend-action'),
        tooltip: '资产趋势',
        icon: const Icon(Icons.show_chart_rounded),
        onPressed: () => context.push('/stats/trend'),
      ),
      const SizedBox(width: kTallyAppBarActionsTrailingGap),
    ];

    final Widget scrollBody = isExpandedDesktop
        ? SingleChildScrollView(
            key: const Key('stats-hub-list'),
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: Center(
              child: ConstrainedBox(
                key: const Key('stats-desktop-grid'),
                constraints: const BoxConstraints(maxWidth: 1360),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    buildControlBar(padding: EdgeInsets.zero),
                    const SizedBox(height: 8),
                    overviewTrendCard,
                    const SizedBox(height: 16),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(child: categoryCard),
                        const SizedBox(width: 16),
                        Expanded(child: topBillsCard),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(child: monthlyBillsCard),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              tagCard,
                              const SizedBox(height: 16),
                              accountRankingCard,
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    trendCard,
                  ],
                ),
              ),
            ),
          )
        : (DesktopAdaptive.useSideNavigation(context)
              ? Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 760),
                    child: stackedList,
                  ),
                )
              : stackedList);

    return Scaffold(
      key: const Key('stats-hub-page'),
      appBar: hasExpandedSidebar
          ? AppBar(
              backgroundColor: scheme.surface,
              surfaceTintColor: Colors.transparent,
              scrolledUnderElevation: 0,
              titleSpacing: 16,
              title: Row(
                children: [
                  Text('统计总览', style: appBarTitleStyle),
                  const SizedBox(width: 12),
                  Flexible(child: desktopPeriodStrip),
                ],
              ),
              actions: appBarActions,
            )
          : AppBar(
              backgroundColor: scheme.surface,
              surfaceTintColor: Colors.transparent,
              scrolledUnderElevation: 0,
              titleSpacing: 16,
              title: Row(
                children: [
                  Flexible(
                    child: Material(
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(10),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        key: const Key('stats-book-switcher'),
                        borderRadius: BorderRadius.circular(10),
                        onTap: _pickBook,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Text(
                            book?.name ?? '统计',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: appBarTitleStyle,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  TallyTopBarPill(
                    key: const Key('stats-period-picker-trigger'),
                    label: periodLabel,
                    labelKey: const Key('stats-period-label'),
                    highlighted: offset != 0,
                    onTap: () =>
                        _pickPeriod(activePeriod, granularity, startDay),
                  ),
                ],
              ),
              actions: appBarActions,
            ),
      body: scrollBody,
    );
  }

  Future<void> _pickBook() async {
    if (_pickingBook) return;
    _pickingBook = true;
    try {
      await showBookSwitcher(context, ref, mobileManageLabel: '管理账本…');
    } finally {
      _pickingBook = false;
    }
  }
}

// ---------------------------------------------------------------------------
// Inline Control Bar (scrolls naturally with content)
// ---------------------------------------------------------------------------

class _StatsStickyControlBar extends StatelessWidget {
  const _StatsStickyControlBar({
    super.key,
    required this.granularity,
    required this.dimension,
    required this.onSelectGranularity,
    required this.onSelectDimension,
    this.padding = const EdgeInsets.symmetric(horizontal: 16),
  });

  final StatRangeKind granularity;
  final StatDimension dimension;
  final ValueChanged<StatRangeKind> onSelectGranularity;
  final ValueChanged<StatDimension> onSelectDimension;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isYear = granularity == StatRangeKind.year;
    final isExpense = dimension == StatDimension.expense;

    final rowContent = Row(
      children: [
        _CompactCapsuleSwitch(
          leftKey: const Key('stats-granularity-month'),
          rightKey: const Key('stats-granularity-year'),
          leftLabel: '月',
          rightLabel: '年',
          leftSelected: !isYear,
          onTapLeft: () => onSelectGranularity(StatRangeKind.month),
          onTapRight: () => onSelectGranularity(StatRangeKind.year),
        ),
        const Spacer(),
        _CompactCapsuleSwitch(
          leftKey: const Key('stats-dim-expense'),
          rightKey: const Key('stats-dim-income'),
          leftLabel: '支出',
          rightLabel: '收入',
          leftSelected: isExpense,
          activeColor: isExpense ? scheme.error : scheme.primary,
          activeForeground: isExpense ? scheme.onError : scheme.onPrimary,
          onTapLeft: () => onSelectDimension(StatDimension.expense),
          onTapRight: () => onSelectDimension(StatDimension.income),
        ),
      ],
    );

    return Material(
      color: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      child: SizedBox(
        height: 36,
        child: Padding(padding: padding, child: rowContent),
      ),
    );
  }
}

class _CompactCapsuleSwitch extends StatelessWidget {
  const _CompactCapsuleSwitch({
    required this.leftKey,
    required this.rightKey,
    required this.leftLabel,
    required this.rightLabel,
    required this.leftSelected,
    required this.onTapLeft,
    required this.onTapRight,
    this.activeColor,
    this.activeForeground,
  });

  final Key leftKey;
  final Key rightKey;
  final String leftLabel;
  final String rightLabel;
  final bool leftSelected;
  final VoidCallback onTapLeft;
  final VoidCallback onTapRight;
  final Color? activeColor;
  final Color? activeForeground;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final selectedBg = activeColor ?? scheme.primary;
    final selectedFg = activeForeground ?? scheme.onPrimary;

    Widget buildOption({
      required Key itemKey,
      required String label,
      required bool selected,
      required VoidCallback onTap,
    }) {
      return InkWell(
        key: itemKey,
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(
            color: selected ? selectedBg : Colors.transparent,
            borderRadius: BorderRadius.circular(999),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              label,
              maxLines: 1,
              softWrap: false,
              style: theme.textTheme.labelSmall?.copyWith(
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: selected ? selectedFg : scheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          buildOption(
            itemKey: leftKey,
            label: leftLabel,
            selected: leftSelected,
            onTap: onTapLeft,
          ),
          buildOption(
            itemKey: rightKey,
            label: rightLabel,
            selected: !leftSelected,
            onTap: onTapRight,
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Card 1: Period Income/Expense Overview & Trend Chart Card
// ---------------------------------------------------------------------------

class _StatsOverviewTrendCard extends ConsumerStatefulWidget {
  const _StatsOverviewTrendCard({
    super.key,
    required this.dimension,
    required this.granularity,
  });

  final StatDimension dimension;
  final StatRangeKind granularity;

  @override
  ConsumerState<_StatsOverviewTrendCard> createState() =>
      _StatsOverviewTrendCardState();
}

class _StatsOverviewTrendCardState
    extends ConsumerState<_StatsOverviewTrendCard> {
  int? _hoveredIndex;

  @override
  void didUpdateWidget(covariant _StatsOverviewTrendCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dimension != widget.dimension ||
        oldWidget.granularity != widget.granularity) {
      _hoveredIndex = null;
    }
  }

  void _handleChartTouch(Offset localPosition, List<TrendBucket> buckets) {
    if (buckets.isEmpty) return;
    const paddingLeft = 18.0;
    const paddingRight = 14.0;
    final box = context.findRenderObject() as RenderBox?;
    final chartWidth = (box?.size.width ?? 320.0) - 32.0;
    final usableWidth = chartWidth - paddingLeft - paddingRight;
    if (usableWidth <= 0) return;
    final x = (localPosition.dx - paddingLeft).clamp(0.0, usableWidth);
    final count = buckets.length;
    if (count <= 1) {
      setState(() => _hoveredIndex = 0);
      return;
    }
    final step = usableWidth / (count - 1);
    final idx = (x / step).round().clamp(0, count - 1);
    if (_hoveredIndex != idx) {
      setState(() => _hoveredIndex = idx);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final summaryAsync = ref.watch(statsHubSummaryProvider);
    final catAsync = ref.watch(statsHubCategoryOverviewProvider);
    final isExpense = widget.dimension == StatDimension.expense;
    final chartColor = isExpense ? scheme.error : scheme.primary;
    final expenseColor = scheme.error;
    final incomeColor = isDark ? Colors.teal.shade300 : Colors.teal.shade700;

    return Card(
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: tonalCardColor(context),
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            summaryAsync.when(
              loading: () => const SizedBox(
                height: 52,
                child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
              ),
              error: (e, _) => Text('加载收支概览失败：${safeMessage(e)}'),
              data: (summary) {
                final balance = summary.balance;
                final balanceText = balance < BigInt.zero
                    ? '-¥${formatMinor(balance.abs())}'
                    : '¥${formatMinor(balance)}';
                return Row(
                  children: [
                    Expanded(
                      child: InkWell(
                        key: const Key('stats-overview-tap-expense'),
                        borderRadius: BorderRadius.circular(10),
                        onTap: () => ref
                            .read(statsHubDimensionProvider.notifier)
                            .setDimension(StatDimension.expense),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 4,
                          ),
                          child: _MetricColumn(
                            label: '总支出',
                            value: '¥${formatMinor(summary.expense)}',
                            valueColor: expenseColor,
                            emphasized: isExpense,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: InkWell(
                        key: const Key('stats-overview-tap-income'),
                        borderRadius: BorderRadius.circular(10),
                        onTap: () => ref
                            .read(statsHubDimensionProvider.notifier)
                            .setDimension(StatDimension.income),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 4,
                          ),
                          child: _MetricColumn(
                            label: '总收入',
                            value: '¥${formatMinor(summary.income)}',
                            valueColor: incomeColor,
                            emphasized: !isExpense,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 4,
                        ),
                        child: _MetricColumn(
                          label: '结余',
                          value: balanceText,
                          valueColor: balance < BigInt.zero
                              ? expenseColor
                              : scheme.onSurface,
                          emphasized: false,
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
            const SizedBox(height: 10),
            catAsync.when(
              loading: () => const SizedBox(height: 164),
              error: (e, _) => Text('加载趋势失败：${safeMessage(e)}'),
              data: (result) {
                final String growthText;
                if (result.growthBasisPoints != null) {
                  final bp = result.growthBasisPoints!;
                  final whole = bp.abs() ~/ 100;
                  final tenth = (bp.abs() % 100) ~/ 10;
                  if (bp > 0) {
                    growthText = '+$whole.$tenth%';
                  } else if (bp < 0) {
                    growthText = '-$whole.$tenth%';
                  } else {
                    growthText = '0.0%';
                  }
                } else {
                  growthText = '--';
                }

                final dimLabel = isExpense ? '支出' : '收入';
                final metricStrip =
                    '$dimLabel共 ${result.headerCount} 笔 · 日均 ¥${formatMinor(result.dailyAverageMinor)} · 较上期 $growthText';

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 2,
                      ),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          metricStrip,
                          key: const Key('stats-overview-metric-strip'),
                          maxLines: 1,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      height: 152,
                      child: MouseRegion(
                        onHover: (e) {
                          if (DesktopAdaptive.isDesktop(context)) {
                            _handleChartTouch(
                              e.localPosition,
                              result.trendBuckets,
                            );
                          }
                        },
                        onExit: (_) {
                          if (DesktopAdaptive.isDesktop(context) &&
                              _hoveredIndex != null) {
                            setState(() => _hoveredIndex = null);
                          }
                        },
                        child: GestureDetector(
                          onPanDown: (d) => _handleChartTouch(
                            d.localPosition,
                            result.trendBuckets,
                          ),
                          onPanUpdate: (d) => _handleChartTouch(
                            d.localPosition,
                            result.trendBuckets,
                          ),
                          onPanEnd: (_) => setState(() => _hoveredIndex = null),
                          onTapUp: (_) => setState(() => _hoveredIndex = null),
                          child: CustomPaint(
                            size: Size.infinite,
                            painter: _StatsHubTrendPainter(
                              buckets: result.trendBuckets,
                              hoveredIndex: _hoveredIndex,
                              chartColor: chartColor,
                              theme: theme,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _MetricColumn extends StatelessWidget {
  const _MetricColumn({
    required this.label,
    required this.value,
    required this.valueColor,
    required this.emphasized,
  });

  final String label;
  final String value;
  final Color valueColor;
  final bool emphasized;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
            fontWeight: emphasized ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
        const SizedBox(height: 4),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            value,
            maxLines: 1,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.bold,
              color: valueColor,
            ),
          ),
        ),
      ],
    );
  }
}

class _StatsHubTrendPainter extends CustomPainter {
  const _StatsHubTrendPainter({
    required this.buckets,
    required this.hoveredIndex,
    required this.chartColor,
    required this.theme,
  });

  final List<TrendBucket> buckets;
  final int? hoveredIndex;
  final Color chartColor;
  final ThemeData theme;

  @override
  void paint(Canvas canvas, Size size) {
    const paddingLeft = 18.0;
    const paddingRight = 14.0;
    const paddingTop = 22.0;
    const paddingBottom = 22.0;

    final w = size.width - paddingLeft - paddingRight;
    final h = size.height - paddingTop - paddingBottom;
    if (w <= 0 || h <= 0 || buckets.isEmpty) return;

    var maxVal = BigInt.zero;
    for (final b in buckets) {
      if (b.displayMinor > maxVal) maxVal = b.displayMinor;
    }
    if (maxVal == BigInt.zero) maxVal = BigInt.from(100);
    final maxValDouble = maxVal.toDouble();

    final gridPaint = Paint()
      ..color = theme.dividerColor.withValues(alpha: 0.35)
      ..strokeWidth = 1;
    canvas.drawLine(
      Offset(paddingLeft, size.height - paddingBottom),
      Offset(size.width - paddingRight, size.height - paddingBottom),
      gridPaint,
    );
    canvas.drawLine(
      Offset(paddingLeft, paddingTop + h * 0.5),
      Offset(size.width - paddingRight, paddingTop + h * 0.5),
      gridPaint..color = theme.dividerColor.withValues(alpha: 0.18),
    );

    final n = buckets.length;
    final stepX = n > 1 ? w / (n - 1) : 0.0;

    final points = <Offset>[];
    for (var i = 0; i < n; i++) {
      final x = paddingLeft + (n > 1 ? i * stepX : w / 2);
      final ratio = (buckets[i].displayMinor.toDouble() / maxValDouble).clamp(
        0.0,
        1.0,
      );
      final y = size.height - paddingBottom - ratio * h;
      points.add(Offset(x, y));
    }

    final fillPath = Path()
      ..moveTo(points.first.dx, size.height - paddingBottom);
    for (final p in points) {
      fillPath.lineTo(p.dx, p.dy);
    }
    fillPath.lineTo(points.last.dx, size.height - paddingBottom);
    fillPath.close();

    final fillPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          chartColor.withValues(alpha: 0.28),
          chartColor.withValues(alpha: 0.0),
        ],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height))
      ..style = PaintingStyle.fill;
    canvas.drawPath(fillPath, fillPaint);

    final linePath = Path()..moveTo(points.first.dx, points.first.dy);
    for (var i = 1; i < points.length; i++) {
      linePath.lineTo(points[i].dx, points[i].dy);
    }
    final linePaint = Paint()
      ..color = chartColor
      ..strokeWidth = 2.2
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(linePath, linePaint);

    if (n <= 15) {
      final dotPaint = Paint()..color = chartColor;
      for (final p in points) {
        canvas.drawCircle(p, 3.0, dotPaint);
      }
    }

    // X-axis tick labels (start, mid, end)
    final labelIndices = <int>{0, n ~/ 2, n - 1}.toList()..sort();
    for (final idx in labelIndices) {
      final labelPainter = TextPainter(
        text: TextSpan(
          text: buckets[idx].label,
          style: TextStyle(
            color: theme.colorScheme.onSurfaceVariant,
            fontSize: 10,
            fontFamilyFallback: desktopCjkFontFallback,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final dx = (points[idx].dx - labelPainter.width / 2)
          .clamp(0.0, math.max(0.0, size.width - labelPainter.width))
          .toDouble();
      labelPainter.paint(canvas, Offset(dx, size.height - paddingBottom + 5));
    }

    if (hoveredIndex != null &&
        hoveredIndex! >= 0 &&
        hoveredIndex! < points.length) {
      final hp = points[hoveredIndex!];
      final bucket = buckets[hoveredIndex!];

      canvas.drawLine(
        Offset(hp.dx, paddingTop),
        Offset(hp.dx, size.height - paddingBottom),
        Paint()
          ..color = theme.colorScheme.onSurface.withValues(alpha: 0.3)
          ..strokeWidth = 1.2,
      );
      canvas.drawCircle(hp, 5.5, Paint()..color = theme.colorScheme.surface);
      canvas.drawCircle(
        hp,
        5.5,
        Paint()
          ..color = chartColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2,
      );

      final tp = TextPainter(
        text: TextSpan(
          children: [
            TextSpan(
              text: '${bucket.label}\n',
              style: theme.textTheme.labelSmall?.copyWith(
                color: Colors.white,
                fontFamilyFallback: desktopCjkFontFallback,
              ),
            ),
            TextSpan(
              text: '¥${formatMinor(bucket.actualMinor)}',
              style: theme.textTheme.labelMedium?.copyWith(
                color: Colors.white,
                fontWeight: FontWeight.bold,
                fontFamilyFallback: desktopCjkFontFallback,
              ),
            ),
          ],
        ),
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
      )..layout();

      final bubbleW = tp.width + 16;
      final bubbleH = tp.height + 8;
      var bx = hp.dx - bubbleW / 2;
      var by = hp.dy - bubbleH - 10;
      if (bx < 4) bx = 4;
      if (bx + bubbleW > size.width - 4) bx = size.width - bubbleW - 4;
      if (by < 2) by = hp.dy + 10;

      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(bx, by, bubbleW, bubbleH),
          const Radius.circular(8),
        ),
        Paint()..color = Colors.black.withValues(alpha: 0.82),
      );
      tp.paint(canvas, Offset(bx + 8, by + 4));
    }
  }

  @override
  bool shouldRepaint(covariant _StatsHubTrendPainter oldDelegate) =>
      oldDelegate.buckets != buckets ||
      oldDelegate.hoveredIndex != hoveredIndex ||
      oldDelegate.chartColor != chartColor ||
      oldDelegate.theme.brightness != theme.brightness;
}

// ---------------------------------------------------------------------------
// Card 2: Category Donut Chart + Ranking Card
// ---------------------------------------------------------------------------

class _StatsCategoryOverviewCard extends ConsumerStatefulWidget {
  const _StatsCategoryOverviewCard({
    super.key,
    required this.dimension,
    required this.onOpenDetail,
    required this.onTapCategory,
  });

  final StatDimension dimension;
  final VoidCallback onOpenDetail;
  final void Function(int categoryId) onTapCategory;

  @override
  ConsumerState<_StatsCategoryOverviewCard> createState() =>
      _StatsCategoryOverviewCardState();
}

class _StatsCategoryOverviewCardState
    extends ConsumerState<_StatsCategoryOverviewCard> {
  bool _expanded = false;

  static const _fallbackPalette = <Color>[
    Color(0xFF3F51B5),
    Color(0xFF009688),
    Color(0xFFFF9800),
    Color(0xFFE91E63),
    Color(0xFF2196F3),
    Color(0xFF8BC34A),
    Color(0xFF9C27B0),
    Color(0xFF795548),
  ];

  @override
  void didUpdateWidget(covariant _StatsCategoryOverviewCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dimension != widget.dimension) {
      _expanded = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final resultAsync = ref.watch(statsHubCategoryOverviewProvider);
    final bookId = ref.watch(currentBookIdProvider).value ?? 1;
    final categories =
        ref.watch(categoriesProvider(bookId)).value ?? const <RecordCategory>[];
    final catById = <int, RecordCategory>{for (final c in categories) c.id: c};
    final isExpense = widget.dimension == StatDimension.expense;
    final catType = isExpense ? RecordType.expense : RecordType.income;

    return Card(
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: tonalCardColor(context),
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: resultAsync.when(
          loading: () => const SizedBox(
            height: 120,
            child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
          ),
          error: (e, _) => Text('加载分类排行失败：${safeMessage(e)}'),
          data: (result) {
            final rows = result.firstLevelRows;
            final uncat = result.uncategorizedRow;
            final hasUncat = uncat != null && uncat.count > 0;
            final totalItemCount = rows.length + (hasUncat ? 1 : 0);

            final slices = <_HubDonutSlice>[];
            var totalSliceMinor = BigInt.zero;
            for (var i = 0; i < rows.length; i++) {
              final r = rows[i];
              if (r.moneyMinor <= BigInt.zero) continue;
              final dbCat = catById[r.categoryId];
              final catIcon =
                  (dbCat?.icon != null && dbCat!.icon.trim().isNotEmpty)
                  ? dbCat.icon
                  : (r.icon.isNotEmpty ? r.icon : null);
              final catColor =
                  (dbCat?.colorFill != null &&
                      dbCat!.colorFill!.trim().isNotEmpty)
                  ? dbCat.colorFill
                  : null;
              var color = resolveCategoryVisual(
                iconKey: catIcon,
                colorHex: catColor,
                name: r.name,
                type: catType,
              ).color;
              if (slices.isNotEmpty && slices.last.color == color) {
                color = _fallbackPalette[i % _fallbackPalette.length];
              }
              totalSliceMinor += r.moneyMinor;
              slices.add(
                _HubDonutSlice(
                  name: r.name,
                  moneyMinor: r.moneyMinor,
                  ratioText: r.ratioText,
                  color: color,
                ),
              );
            }
            if (hasUncat && uncat.moneyMinor > BigInt.zero) {
              totalSliceMinor += uncat.moneyMinor;
              slices.add(
                _HubDonutSlice(
                  name: uncat.name,
                  moneyMinor: uncat.moneyMinor,
                  ratioText: uncat.ratioText,
                  color: scheme.outline,
                ),
              );
            }

            final visibleRows = _expanded ? rows : rows.take(6).toList();
            final showUncatRow =
                hasUncat && (_expanded || visibleRows.length < 6);

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      child: Text(
                        isExpense ? '支出分类排行' : '收入分类排行',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      key: const Key('stats-category-full-btn'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: widget.onOpenDetail,
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('完整分析'),
                          Icon(Icons.chevron_right, size: 16),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (totalItemCount == 0)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Center(
                      child: Text(
                        isExpense ? '当期暂无分类支出' : '当期暂无分类收入',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  )
                else ...[
                  if (slices.isNotEmpty) ...[
                    LayoutBuilder(
                      builder: (context, constraints) {
                        final donut = SizedBox(
                          width: 120,
                          height: 120,
                          child: CustomPaint(
                            painter: _HubDonutPainter(
                              slices: slices,
                              totalSliceMinor: totalSliceMinor,
                              centerLabel: isExpense ? '总支出' : '总收入',
                              centerAmountText:
                                  '¥${formatMinor(result.headerTotalMinor)}',
                              textColor: scheme.onSurface,
                              trackColor: scheme.surfaceContainerHighest,
                            ),
                          ),
                        );
                        final topLegend = slices.take(4).toList();
                        final legendCol = Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (final s in topLegend)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 3,
                                ),
                                child: Row(
                                  children: [
                                    Container(
                                      width: 8,
                                      height: 8,
                                      decoration: BoxDecoration(
                                        color: s.color,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        s.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.bodySmall,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      s.ratioText,
                                      style: theme.textTheme.labelSmall
                                          ?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        );

                        if (constraints.maxWidth >= 280) {
                          return Row(
                            children: [
                              donut,
                              const SizedBox(width: 14),
                              Expanded(child: legendCol),
                            ],
                          );
                        }
                        return Column(
                          children: [
                            Center(child: donut),
                            const SizedBox(height: 10),
                            legendCol,
                          ],
                        );
                      },
                    ),
                    const SizedBox(height: 12),
                  ],
                  for (final row in visibleRows)
                    _buildCategoryRow(
                      context,
                      row: row,
                      dbCat: catById[row.categoryId],
                      catType: catType,
                    ),
                  if (showUncatRow)
                    InkWell(
                      key: const Key('stats-cat-row--1'),
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => widget.onTapCategory(-1),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Column(
                          children: [
                            Row(
                              children: [
                                CircleAvatar(
                                  radius: 13,
                                  backgroundColor:
                                      scheme.surfaceContainerHighest,
                                  child: Icon(
                                    Icons.help_outline,
                                    size: 15,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    '${uncat.name} (${uncat.count} 笔)',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                ConstrainedBox(
                                  constraints: const BoxConstraints(
                                    maxWidth: 148,
                                  ),
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerRight,
                                    child: Text(
                                      '¥${formatMinor(uncat.moneyMinor)} (${uncat.ratioText})',
                                      maxLines: 1,
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(2),
                              child: LinearProgressIndicator(
                                value: (uncat.ratioBasisPoints / 10000.0).clamp(
                                  0.01,
                                  1.0,
                                ),
                                minHeight: 4,
                                color: scheme.outline,
                                backgroundColor: scheme.surfaceContainerHighest,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (totalItemCount > 6) ...[
                    const SizedBox(height: 4),
                    Center(
                      child: TextButton(
                        key: const Key('stats-category-expand-btn'),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () => setState(() => _expanded = !_expanded),
                        child: Text(
                          _expanded ? '收起' : '展开全部 ($totalItemCount 项)',
                        ),
                      ),
                    ),
                  ],
                ],
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildCategoryRow(
    BuildContext context, {
    required CategoryRowItem row,
    required RecordCategory? dbCat,
    required int catType,
  }) {
    final theme = Theme.of(context);
    final catIcon = (dbCat?.icon != null && dbCat!.icon.trim().isNotEmpty)
        ? dbCat.icon
        : (row.icon.isNotEmpty ? row.icon : null);
    final catColor =
        (dbCat?.colorFill != null && dbCat!.colorFill!.trim().isNotEmpty)
        ? dbCat.colorFill
        : null;
    final visual = resolveCategoryVisual(
      iconKey: catIcon,
      colorHex: catColor,
      name: row.name,
      type: catType,
    );

    return InkWell(
      key: Key('stats-cat-row-${row.categoryId}'),
      borderRadius: BorderRadius.circular(8),
      onTap: () => widget.onTapCategory(row.categoryId),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(
          children: [
            Row(
              children: [
                CategoryIconAvatar(
                  iconKey: catIcon,
                  colorHex: catColor,
                  name: row.name,
                  type: catType,
                  size: 26,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          row.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '${row.count}笔',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 148),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Text(
                      '¥${formatMinor(row.moneyMinor)} (${row.ratioText})',
                      maxLines: 1,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(
                value: (row.ratioBasisPoints / 10000.0).clamp(0.01, 1.0),
                minHeight: 4,
                color: visual.color,
                backgroundColor: theme.colorScheme.surfaceContainerHighest,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HubDonutSlice {
  const _HubDonutSlice({
    required this.name,
    required this.moneyMinor,
    required this.ratioText,
    required this.color,
  });

  final String name;
  final BigInt moneyMinor;
  final String ratioText;
  final Color color;
}

class _HubDonutPainter extends CustomPainter {
  const _HubDonutPainter({
    required this.slices,
    required this.totalSliceMinor,
    required this.centerLabel,
    required this.centerAmountText,
    required this.textColor,
    required this.trackColor,
  });

  final List<_HubDonutSlice> slices;
  final BigInt totalSliceMinor;
  final String centerLabel;
  final String centerAmountText;
  final Color textColor;
  final Color trackColor;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2 - 10;
    const strokeWidth = 18.0;

    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..color = trackColor,
    );

    if (slices.isNotEmpty && totalSliceMinor > BigInt.zero) {
      if (slices.length == 1) {
        canvas.drawCircle(
          center,
          radius,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = strokeWidth
            ..color = slices.first.color,
        );
      } else {
        var startAngle = -math.pi / 2;
        var consumedBp = 0;
        for (var i = 0; i < slices.length; i++) {
          final slice = slices[i];
          final bp = i == slices.length - 1
              ? (10000 - consumedBp).clamp(0, 10000)
              : ((slice.moneyMinor * BigInt.from(10000)) ~/ totalSliceMinor)
                    .toInt()
                    .clamp(0, 10000);
          consumedBp += bp;
          if (bp <= 0) continue;
          final sweep = 2 * math.pi * (bp / 10000.0);
          canvas.drawArc(
            Rect.fromCircle(center: center, radius: radius),
            startAngle,
            sweep,
            false,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = strokeWidth
              ..color = slice.color,
          );
          startAngle += sweep;
        }
      }
    }

    final tp = TextPainter(
      text: TextSpan(
        children: [
          TextSpan(
            text: '$centerLabel\n',
            style: TextStyle(
              color: textColor.withValues(alpha: 0.7),
              fontSize: 10,
              fontFamilyFallback: desktopCjkFontFallback,
            ),
          ),
          TextSpan(
            text: centerAmountText,
            style: TextStyle(
              color: textColor,
              fontSize: 11.5,
              fontWeight: FontWeight.bold,
              fontFamilyFallback: desktopCjkFontFallback,
            ),
          ),
        ],
      ),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: math.max(36.0, size.width - 44.0));

    tp.paint(
      canvas,
      Offset(center.dx - tp.width / 2, center.dy - tp.height / 2),
    );
  }

  @override
  bool shouldRepaint(covariant _HubDonutPainter oldDelegate) =>
      oldDelegate.slices != slices ||
      oldDelegate.totalSliceMinor != totalSliceMinor ||
      oldDelegate.centerAmountText != centerAmountText ||
      oldDelegate.textColor != textColor;
}

// ---------------------------------------------------------------------------
// Card 3: Top Single Bills Ranking Card
// ---------------------------------------------------------------------------

class _StatsTopBillsCard extends ConsumerStatefulWidget {
  const _StatsTopBillsCard({
    super.key,
    required this.dimension,
    required this.onTapBill,
  });

  final StatDimension dimension;
  final void Function(String recordId) onTapBill;

  @override
  ConsumerState<_StatsTopBillsCard> createState() => _StatsTopBillsCardState();
}

class _StatsTopBillsCardState extends ConsumerState<_StatsTopBillsCard> {
  bool _expanded = false;

  @override
  void didUpdateWidget(covariant _StatsTopBillsCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dimension != widget.dimension) {
      _expanded = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final topBillsAsync = ref.watch(statsHubTopBillsProvider);
    final bookId = ref.watch(currentBookIdProvider).value ?? 1;
    final categories =
        ref.watch(categoriesProvider(bookId)).value ?? const <RecordCategory>[];
    final assets = ref.watch(assetsProvider).value ?? const <Asset>[];
    final catById = <int, RecordCategory>{for (final c in categories) c.id: c};
    final assetById = <int, Asset>{for (final a in assets) a.id: a};
    final isExpense = widget.dimension == StatDimension.expense;
    final amountColor = isExpense ? scheme.error : scheme.primary;

    return Card(
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: tonalCardColor(context),
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              isExpense ? '当期单笔支出排行' : '当期单笔收入排行',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            topBillsAsync.when(
              loading: () => const SizedBox(
                height: 100,
                child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
              ),
              error: (e, _) => Text('加载单笔排行失败：${safeMessage(e)}'),
              data: (items) {
                if (items.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Center(
                      child: Text(
                        isExpense ? '当期暂无单笔支出记录' : '当期暂无单笔收入记录',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  );
                }

                final visible = _expanded ? items : items.take(10).toList();
                return Column(
                  children: [
                    for (final ranked in visible)
                      _buildBillRow(
                        context,
                        ranked: ranked,
                        catById: catById,
                        assetById: assetById,
                        amountColor: amountColor,
                      ),
                    if (items.length > 10) ...[
                      const SizedBox(height: 4),
                      Center(
                        child: TextButton(
                          key: const Key('stats-top-bills-expand-btn'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: () =>
                              setState(() => _expanded = !_expanded),
                          child: Text(
                            _expanded ? '收起' : '展开至前 ${items.length} 笔',
                          ),
                        ),
                      ),
                    ],
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBillRow(
    BuildContext context, {
    required RankedPeriodBill ranked,
    required Map<int, RecordCategory> catById,
    required Map<int, Asset> assetById,
    required Color amountColor,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bill = ranked.bill;
    final entry = bill.entry;
    final cat = catById[entry.recordCatId];
    final parentCat = (cat != null && cat.parentCatId != noRef)
        ? catById[cat.parentCatId]
        : null;
    final catName = cat != null
        ? (parentCat != null ? '${parentCat.name} · ${cat.name}' : cat.name)
        : (RecordType.names[entry.type] ?? '未分类');
    final catColor =
        (cat?.colorFill != null && cat!.colorFill!.trim().isNotEmpty)
        ? cat.colorFill
        : parentCat?.colorFill;
    final title = bill.remark.trim().isNotEmpty ? bill.remark.trim() : catName;

    final dt = DateTime.fromMillisecondsSinceEpoch(bill.recordTime);
    final datePart =
        '${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
    final resolvedAssetId = resolveStatEntryAccountId(entry);
    final assetName = assetById[resolvedAssetId]?.name;
    final subtitle = assetName != null && assetName.isNotEmpty
        ? '$datePart · $assetName'
        : datePart;

    final isTop3 = ranked.rank <= 3;
    final badgeBg = isTop3
        ? scheme.primaryContainer
        : scheme.surfaceContainerHighest;
    final badgeFg = isTop3
        ? scheme.onPrimaryContainer
        : scheme.onSurfaceVariant;

    return InkWell(
      key: Key('stats-top-bill-${bill.recordId}'),
      borderRadius: BorderRadius.circular(10),
      onTap: () => widget.onTapBill(bill.recordId),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(
          children: [
            Container(
              width: 22,
              height: 22,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: badgeBg,
                borderRadius: BorderRadius.circular(7),
              ),
              child: Text(
                '${ranked.rank}',
                style: theme.textTheme.labelSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: badgeFg,
                ),
              ),
            ),
            const SizedBox(width: 8),
            RecordTypeIconAvatar(
              recordType: entry.type,
              subType: entry.subType,
              categoryName: catName,
              categoryIcon: cat?.icon,
              parentCategoryIcon: parentCat?.icon,
              categoryColor: catColor,
              size: 30,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 112),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Text(
                      '¥${formatMinor(bill.netMinor)}',
                      maxLines: 1,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                        color: amountColor,
                      ),
                    ),
                  ),
                  Text(
                    ranked.ratioText,
                    maxLines: 1,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Card 4: Monthly Bills Summary Table Card
// ---------------------------------------------------------------------------

class _StatsMonthlyBillsCard extends ConsumerStatefulWidget {
  const _StatsMonthlyBillsCard({
    super.key,
    required this.selectedYear,
    required this.selectedMonth,
    required this.bookId,
    required this.startDay,
    required this.onOpenAnnualReport,
    required this.onSelectMonth,
  });

  final int selectedYear;
  final int? selectedMonth;
  final int bookId;
  final int startDay;
  final VoidCallback onOpenAnnualReport;
  final ValueChanged<MonthlyBucketSummary> onSelectMonth;

  @override
  ConsumerState<_StatsMonthlyBillsCard> createState() =>
      _StatsMonthlyBillsCardState();
}

class _StatsMonthlyBillsCardState
    extends ConsumerState<_StatsMonthlyBillsCard> {
  bool _showAllMonths = false;

  @override
  void didUpdateWidget(covariant _StatsMonthlyBillsCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedYear != widget.selectedYear) {
      _showAllMonths = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final incomeColor = isDark ? Colors.teal.shade300 : Colors.teal.shade700;
    final expenseColor = scheme.error;

    final reportAsync = ref.watch(
      annualReportDataProvider((
        year: widget.selectedYear,
        bookId: widget.bookId,
        startDay: widget.startDay,
      )),
    );

    final nowBilling = BillingPeriod.containing(
      DateTime.now(),
      widget.startDay,
    );

    return Card(
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: tonalCardColor(context),
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(
                  child: Text(
                    '${widget.selectedYear}年账单统计',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                TextButton(
                  key: const Key('stats-monthly-annual-btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: widget.onOpenAnnualReport,
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('年度报告'),
                      Icon(Icons.chevron_right, size: 16),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            reportAsync.when(
              loading: () => const SizedBox(
                height: 120,
                child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
              ),
              error: (e, _) => Text('加载账单统计失败：${safeMessage(e)}'),
              data: (report) {
                final isCurrentYear = widget.selectedYear == nowBilling.year;
                final allMonths = report.monthlySummaries;
                final filteredMonths = (_showAllMonths || !isCurrentYear)
                    ? allMonths
                    : allMonths
                          .where(
                            (m) =>
                                m.month <= nowBilling.month ||
                                m.billCount > 0 ||
                                m.month == widget.selectedMonth,
                          )
                          .toList();
                final displayMonths = filteredMonths.reversed.toList();
                final hasHiddenMonths =
                    isCurrentYear && filteredMonths.length < allMonths.length;

                final totalBalance = report.totalBalance;
                final totalBalText = totalBalance < BigInt.zero
                    ? '-¥${formatMinor(totalBalance.abs())}'
                    : '¥${formatMinor(totalBalance)}';

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 4,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: _CompactAnnualTotalCell(
                              label: '年收入',
                              value: '¥${formatMinor(report.totalIncome)}',
                              color: incomeColor,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: _CompactAnnualTotalCell(
                              label: '年支出',
                              value: '¥${formatMinor(report.totalExpense)}',
                              color: expenseColor,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: _CompactAnnualTotalCell(
                              label: '年结余',
                              value: totalBalText,
                              color: totalBalance < BigInt.zero
                                  ? expenseColor
                                  : scheme.onSurface,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            flex: 16,
                            child: Text(
                              '月份',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Expanded(
                            flex: 28,
                            child: Text(
                              '收入',
                              textAlign: TextAlign.right,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Expanded(
                            flex: 28,
                            child: Text(
                              '支出',
                              textAlign: TextAlign.right,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Expanded(
                            flex: 28,
                            child: Text(
                              '结余',
                              textAlign: TextAlign.right,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 2),
                    for (final m in displayMonths)
                      _buildMonthRow(
                        context,
                        m: m,
                        isSelected: widget.selectedMonth == m.month,
                        incomeColor: incomeColor,
                        expenseColor: expenseColor,
                      ),
                    if (hasHiddenMonths || (_showAllMonths && isCurrentYear))
                      Center(
                        child: TextButton(
                          key: const Key('stats-monthly-toggle-all-btn'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: () =>
                              setState(() => _showAllMonths = !_showAllMonths),
                          child: Text(
                            _showAllMonths ? '仅看已发生月份' : '查看全年 12 个月',
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMonthRow(
    BuildContext context, {
    required MonthlyBucketSummary m,
    required bool isSelected,
    required Color incomeColor,
    required Color expenseColor,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bal = m.balance;
    final balText = bal < BigInt.zero
        ? '-${formatMinor(bal.abs())}'
        : formatMinor(bal);

    return Material(
      color: isSelected
          ? scheme.primaryContainer.withValues(alpha: 0.45)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        key: Key('stats-monthly-row-${m.month}'),
        borderRadius: BorderRadius.circular(8),
        onTap: () => widget.onSelectMonth(m),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          child: Row(
            children: [
              Expanded(
                flex: 16,
                child: Text(
                  '${m.month}月',
                  maxLines: 1,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: isSelected ? FontWeight.w700 : FontWeight.w600,
                    color: isSelected
                        ? scheme.onPrimaryContainer
                        : scheme.onSurface,
                  ),
                ),
              ),
              Expanded(
                flex: 28,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    formatMinor(m.income),
                    maxLines: 1,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: m.income > BigInt.zero
                          ? incomeColor
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                flex: 28,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    formatMinor(m.expense),
                    maxLines: 1,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: m.expense > BigInt.zero
                          ? expenseColor
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                flex: 28,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    balText,
                    maxLines: 1,
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: bal < BigInt.zero
                          ? expenseColor
                          : scheme.onSurface,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CompactAnnualTotalCell extends StatelessWidget {
  const _CompactAnnualTotalCell({
    required this.label,
    required this.value,
    required this.color,
  });

  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 2),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            value,
            maxLines: 1,
            style: theme.textTheme.bodySmall?.copyWith(
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Card 5a: Tag Ranking Overview Card (linked to hub period & dimension)
// ---------------------------------------------------------------------------

class _TagStatsOverviewCard extends ConsumerWidget {
  const _TagStatsOverviewCard({
    super.key,
    required this.dimension,
    required this.onOpenAll,
    required this.onTapTag,
  });

  final StatDimension dimension;
  final VoidCallback onOpenAll;
  final void Function(TagRankingItem item) onTapTag;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final rankingsAsync = ref.watch(statsHubLinkedTagRankingsProvider);
    final isExpense = dimension == StatDimension.expense;

    return Card(
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: tonalCardColor(context),
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: rankingsAsync.when(
          loading: () => Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Text(
                  '标签统计',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ],
          ),
          error: (e, _) => Text('加载标签统计失败：${safeMessage(e)}'),
          data: (rankings) {
            final top5 = rankings.items.take(5).toList();

            if (top5.isEmpty) {
              return Row(
                children: [
                  Text(
                    '标签统计',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      isExpense ? '当期暂无标签支出' : '当期暂无标签收入',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  TextButton(
                    key: const Key('stats-tag-all-rankings-btn'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: onOpenAll,
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('全部排行'),
                        Icon(Icons.chevron_right, size: 16),
                      ],
                    ),
                  ),
                ],
              );
            }

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      child: Text(
                        isExpense ? '标签支出 Top 5' : '标签收入 Top 5',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    TextButton(
                      key: const Key('stats-tag-all-rankings-btn'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: onOpenAll,
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('全部排行'),
                          Icon(Icons.chevron_right, size: 16),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                for (final item in top5)
                  InkWell(
                    key: Key('stats-tag-row-${item.tagId}'),
                    onTap: () => onTapTag(item),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Column(
                        children: [
                          Row(
                            children: [
                              TagColorDot(colorHex: item.color, size: 8),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  '#${item.name} (${item.count} 笔)',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              const SizedBox(width: 8),
                              ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: 150,
                                ),
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: Alignment.centerRight,
                                  child: Text(
                                    '¥${formatMinor(item.moneyMinor)} (${item.ratioText})',
                                    maxLines: 1,
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(2),
                            child: LinearProgressIndicator(
                              value: (item.ratioBasisPoints / 10000.0).clamp(
                                0.01,
                                1.0,
                              ),
                              minHeight: 4,
                              backgroundColor:
                                  theme.colorScheme.surfaceContainerHighest,
                              color:
                                  parseTagColor(item.color) ??
                                  (isExpense
                                      ? theme.colorScheme.error
                                      : theme.colorScheme.primary),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Card 5b: Account Income/Expense Ranking Card
// ---------------------------------------------------------------------------

class _StatsAccountRankingCard extends ConsumerWidget {
  const _StatsAccountRankingCard({
    super.key,
    required this.dimension,
    required this.onTapAccount,
  });

  final StatDimension dimension;
  final void Function(int assetId) onTapAccount;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final rankingAsync = ref.watch(statsHubAccountRankingProvider);
    final isExpense = dimension == StatDimension.expense;
    final barFallbackColor = isExpense ? scheme.error : scheme.primary;

    return Card(
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: tonalCardColor(context),
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: rankingAsync.when(
          loading: () => Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Text(
                  isExpense ? '账户支出排行' : '账户收入排行',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ],
          ),
          error: (e, _) => Text('加载账户排行失败：${safeMessage(e)}'),
          data: (ranking) {
            final top5 = ranking.rows.take(5).toList();
            if (top5.isEmpty) {
              return Row(
                children: [
                  Text(
                    isExpense ? '账户支出排行' : '账户收入排行',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      isExpense ? '当期暂无账户支出' : '当期暂无账户收入',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              );
            }

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isExpense ? '账户支出排行 Top 5' : '账户收入排行 Top 5',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 8),
                for (final row in top5)
                  Builder(
                    builder: (context) {
                      final visual = resolveAssetVisual(
                        iconKey: row.icon.isEmpty ? null : row.icon,
                        colorHex: row.colorFill,
                        name: row.name,
                        assetType: row.assetType,
                        subType: row.assetSubType,
                      );
                      final canOpen = !row.isUnlinked && row.assetId > 0;
                      return InkWell(
                        key: Key('stats-account-row-${row.assetId}'),
                        borderRadius: BorderRadius.circular(8),
                        onTap: canOpen ? () => onTapAccount(row.assetId) : null,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 5),
                          child: Column(
                            children: [
                              Row(
                                children: [
                                  if (row.isUnlinked)
                                    CircleAvatar(
                                      radius: 13,
                                      backgroundColor:
                                          scheme.surfaceContainerHighest,
                                      child: Icon(
                                        Icons.account_balance_wallet_outlined,
                                        size: 14,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    )
                                  else
                                    AssetIconAvatar(
                                      iconKey: row.icon.isEmpty
                                          ? null
                                          : row.icon,
                                      colorHex: row.colorFill,
                                      name: row.name,
                                      assetType: row.assetType,
                                      subType: row.assetSubType,
                                      size: 26,
                                    ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      '${row.name} (${row.count} 笔)',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 150,
                                    ),
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      alignment: Alignment.centerRight,
                                      child: Text(
                                        '¥${formatMinor(row.amountMinor)} (${row.ratioText})',
                                        maxLines: 1,
                                        style: theme.textTheme.bodySmall
                                            ?.copyWith(
                                              fontWeight: FontWeight.w600,
                                            ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              ClipRRect(
                                borderRadius: BorderRadius.circular(2),
                                child: LinearProgressIndicator(
                                  value: (row.ratioBasisPoints / 10000.0).clamp(
                                    0.01,
                                    1.0,
                                  ),
                                  minHeight: 4,
                                  backgroundColor:
                                      scheme.surfaceContainerHighest,
                                  color: row.isUnlinked
                                      ? barFallbackColor
                                      : visual.color,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Route-addressable wrapper for `/stats/category/:id` that resolves the active
/// [CategoryStatsResult] from providers and renders [CategoryDrilldownPage].
class CategoryRouteDrilldownPage extends ConsumerWidget {
  const CategoryRouteDrilldownPage({super.key, required this.categoryId});

  final int categoryId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final resultAsync = ref.watch(categoryStatsResultProvider);
    final isFlatten = ref.watch(categoryStatsFlattenProvider);
    final bookId = ref.watch(currentBookIdProvider).value ?? 1;
    final categories =
        ref.watch(categoriesProvider(bookId)).value ?? const <RecordCategory>[];
    final catById = <int, RecordCategory>{for (final c in categories) c.id: c};
    return resultAsync.when(
      loading: () => Scaffold(
        appBar: AppBar(title: const Text('分类明细')),
        body: const Loading(),
      ),
      error: (err, _) => Scaffold(
        appBar: AppBar(title: const Text('分类明细')),
        body: ErrorView(err),
      ),
      data: (result) {
        if (categoryId == -1) {
          final uncat = result.uncategorizedRow;
          return CategoryDrilldownPage(
            categoryId: -1,
            categoryName: uncat?.name ?? '未分类',
            uncategorizedRow: uncat,
            result: result,
            categoriesById: catById,
          );
        }

        CategoryRowItem? findInFirstLevel() {
          for (final r in result.firstLevelRows) {
            if (r.categoryId == categoryId) {
              return r;
            }
            for (final child in r.children) {
              if (child.categoryId == categoryId) {
                return child;
              }
            }
          }
          return null;
        }

        final matched = isFlatten
            ? (result.flattenRows
                      .where((r) => r.categoryId == categoryId)
                      .firstOrNull ??
                  findInFirstLevel())
            : (findInFirstLevel() ??
                  result.flattenRows
                      .where((r) => r.categoryId == categoryId)
                      .firstOrNull);

        return CategoryDrilldownPage(
          categoryId: categoryId,
          categoryName: matched?.name ?? '分类明细',
          categoryIcon: matched?.icon ?? '',
          isDirectChild: matched?.isDirectChild ?? false,
          isFirstLevel: matched?.isFirstLevel ?? true,
          rowItem: matched,
          result: result,
          categoriesById: catById,
        );
      },
    );
  }
}
