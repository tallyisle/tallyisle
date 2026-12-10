import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../domain/rules/annual_report.dart';
import '../../domain/rules/billing_period.dart';
import '../../platform/files.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../receipt/receipt_diy_providers.dart';
import 'annual_report_page.dart' show formatAnnualSavingsRate;

/// Fixed offscreen logical width (in dp) for capturing the annual report long
/// poster. At `pixelRatio = 2.5`, every exported PNG renders at `950px` width
/// consistently across narrow phones and desktop displays.
const double kAnnualPosterLogicalWidth = 380.0;

/// Opens the centered annual report long poster preview, save, and share dialog.
Future<void> showAnnualReportPosterDialog(
  BuildContext context, {
  required AnnualReportResult data,
  required String scopeLabel,
}) => showDialog<void>(
  context: context,
  builder: (_) => AnnualReportPosterDialog(data: data, scopeLabel: scopeLabel),
);

/// Centered preview dialog for exporting an [AnnualReportResult] as a high-res
/// long PNG poster via [RepaintBoundary] and [FileAccess].
class AnnualReportPosterDialog extends ConsumerStatefulWidget {
  const AnnualReportPosterDialog({
    super.key,
    required this.data,
    required this.scopeLabel,
  });

  final AnnualReportResult data;
  final String scopeLabel;

  @override
  ConsumerState<AnnualReportPosterDialog> createState() =>
      _AnnualReportPosterDialogState();
}

class _AnnualReportPosterDialogState
    extends ConsumerState<AnnualReportPosterDialog> {
  final GlobalKey _boundaryKey = GlobalKey();
  Brightness? _posterBrightness;
  bool _busy = false;
  String? _feedback;
  bool _feedbackIsError = false;

  String get _suggestedFileName =>
      'tallyisle_annual_report_${widget.data.year}.png';

  Color _resolveSeedColor(BuildContext context) {
    if (ref.exists(appSettingsProvider) || ref.exists(databaseProvider)) {
      final settings = ref.watch(appSettingsProvider).value;
      if (settings != null) {
        return Color(settings.themeSeedArgb32);
      }
    }
    return Theme.of(context).colorScheme.primary;
  }

  Future<void> _exportPng({required bool share}) async {
    setState(() {
      _busy = true;
      _feedback = null;
    });
    try {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      final capturer = ref.read(annualPosterPngCapturerProvider);
      final fileAccess = ref.read(receiptFileAccessProvider);
      final pngBytes = await capturer(_boundaryKey);
      if (share) {
        await fileAccess.shareBytes(
          _suggestedFileName,
          pngBytes,
          mimeType: 'image/png',
          subject: '帐屿 ${widget.data.year} 年度财务报告',
        );
      } else {
        await fileAccess.saveBytes(
          _suggestedFileName,
          pngBytes,
          mimeType: 'image/png',
        );
      }
      if (!mounted) return;
      setState(() {
        _feedbackIsError = false;
        _feedback = share ? '已调起系统分享' : '年度长图已保存：$_suggestedFileName';
      });
    } on Failure catch (e) {
      if (e.code == FailureCode.cancelled) return;
      if (!mounted) return;
      setState(() {
        _feedbackIsError = true;
        _feedback = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _feedbackIsError = true;
        _feedback = safeMessage(e);
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final posterBrightness = _posterBrightness ?? theme.brightness;
    final seedColor = _resolveSeedColor(context);
    final fileAccess = ref.watch(receiptFileAccessProvider);
    final saveCap = fileAccess.saveLocationCapability;
    final shareCap = fileAccess.shareCapability;
    final hideUnavailableShare =
        DesktopAdaptive.isDesktop(context) &&
        shareCap.state != CapabilityState.available;
    final maxDialogHeight = (MediaQuery.sizeOf(context).height - 40).clamp(
      320.0,
      860.0,
    );

    final saveBtn = TallySoftButton.icon(
      key: const Key('annual-poster-save-btn'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      onPressed: _busy || saveCap.state != CapabilityState.available
          ? null
          : () => _exportPng(share: false),
      icon: const Icon(Icons.save_alt_outlined, size: 18),
      label: const FittedBox(
        fit: BoxFit.scaleDown,
        child: Text('保存长图', maxLines: 1, softWrap: false),
      ),
    );

    final shareBtn = TallySoftButton.icon(
      key: const Key('annual-poster-share-btn'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      onPressed: _busy || shareCap.state != CapabilityState.available
          ? null
          : () => _exportPng(share: true),
      icon: const Icon(Icons.share_outlined, size: 18),
      label: const FittedBox(
        fit: BoxFit.scaleDown,
        child: Text('分享海报', maxLines: 1, softWrap: false),
      ),
    );

    return PopScope(
      canPop: !_busy,
      child: DesktopModalEscapeScope(
        enabled: true,
        child: Focus(
          autofocus: true,
          child: Dialog(
            backgroundColor: Colors.transparent,
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 20,
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 416,
                maxHeight: maxDialogHeight,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(16),
                      child: SingleChildScrollView(
                        key: const Key('annual-poster-preview-scroll'),
                        child: Center(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: SizedBox(
                              width: kAnnualPosterLogicalWidth,
                              child: RepaintBoundary(
                                key: _boundaryKey,
                                child: AnnualReportPosterCard(
                                  data: widget.data,
                                  scopeLabel: widget.scopeLabel,
                                  brightness: posterBrightness,
                                  seedColor: seedColor,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: scheme.surface,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          width: double.infinity,
                          child: SegmentedButton<Brightness>(
                            key: const Key('annual-poster-theme-toggle'),
                            showSelectedIcon: false,
                            style: const ButtonStyle(
                              visualDensity: VisualDensity.compact,
                              padding: WidgetStatePropertyAll(
                                EdgeInsets.symmetric(horizontal: 10),
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            segments: const [
                              ButtonSegment<Brightness>(
                                value: Brightness.light,
                                icon: Icon(Icons.light_mode_outlined, size: 16),
                                label: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    '浅色',
                                    maxLines: 1,
                                    softWrap: false,
                                  ),
                                ),
                              ),
                              ButtonSegment<Brightness>(
                                value: Brightness.dark,
                                icon: Icon(Icons.dark_mode_outlined, size: 16),
                                label: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    '深色',
                                    maxLines: 1,
                                    softWrap: false,
                                  ),
                                ),
                              ),
                            ],
                            selected: {posterBrightness},
                            onSelectionChanged: _busy
                                ? null
                                : (selection) {
                                    setState(
                                      () => _posterBrightness = selection.first,
                                    );
                                  },
                          ),
                        ),
                        if (_feedback != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(
                              _feedback!,
                              key: const Key('annual-poster-feedback-text'),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12,
                                color: _feedbackIsError
                                    ? scheme.error
                                    : scheme.primary,
                              ),
                            ),
                          ),
                        const SizedBox(height: 10),
                        if (hideUnavailableShare)
                          SizedBox(width: double.infinity, child: saveBtn)
                        else
                          Row(
                            children: [
                              Expanded(child: saveBtn),
                              const SizedBox(width: 8),
                              Expanded(child: shareBtn),
                            ],
                          ),
                        const SizedBox(height: 4),
                        Center(
                          child: TextButton(
                            key: const Key('annual-poster-close-btn'),
                            onPressed: _busy
                                ? null
                                : () => Navigator.pop(context),
                            child: const Text('关闭'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Pure visual long-poster widget designed for offscreen PNG capture at a fixed
/// `380dp` width with Light (warm paper `#FAF9F5`) and Dark (obsidian
/// `#121518`) palettes and desktop CJK font fallbacks.
class AnnualReportPosterCard extends StatelessWidget {
  const AnnualReportPosterCard({
    super.key,
    required this.data,
    required this.scopeLabel,
    required this.brightness,
    required this.seedColor,
  });

  final AnnualReportResult data;
  final String scopeLabel;
  final Brightness brightness;
  final Color seedColor;

  static const Color lightBackgroundColor = Color(0xFFFAF9F5);
  static const Color darkBackgroundColor = Color(0xFF121518);

  static String _formatDotDate(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}.${two(d.month)}.${two(d.day)}';

  static TextStyle _textStyle({
    double? fontSize,
    FontWeight? fontWeight,
    Color? color,
    double? height,
    double? letterSpacing,
  }) => TextStyle(
    fontSize: fontSize,
    fontWeight: fontWeight,
    color: color,
    height: height,
    letterSpacing: letterSpacing,
    fontFamilyFallback: desktopCjkFontFallback,
  );

  @override
  Widget build(BuildContext context) {
    final isDark = brightness == Brightness.dark;
    final scheme = ColorScheme.fromSeed(
      seedColor: seedColor,
      brightness: brightness,
    );
    final bgColor = isDark ? darkBackgroundColor : lightBackgroundColor;
    final cardColor = isDark
        ? Color.lerp(const Color(0xFF1B2026), scheme.surfaceContainerLow, 0.45)!
        : Color.lerp(
            const Color(0xFFFFFFFF),
            scheme.surfaceContainerLow,
            0.45,
          )!;
    final nestedColor = isDark
        ? scheme.surfaceContainerHigh.withValues(alpha: 0.55)
        : scheme.surfaceContainerHighest.withValues(alpha: 0.42);
    final inkPrimary = isDark
        ? const Color(0xFFF2F4F7)
        : const Color(0xFF1B1F23);
    final inkMuted = isDark ? const Color(0xFFA0A8B0) : const Color(0xFF5F6770);
    final expenseColor = isDark ? Colors.red.shade300 : Colors.red.shade700;
    final incomeColor = isDark ? Colors.green.shade300 : Colors.green.shade700;
    final positiveBalanceColor = isDark
        ? Colors.teal.shade300
        : Colors.teal.shade700;
    final chartIncomeColor = isDark
        ? Colors.green.shade400
        : Colors.green.shade600;
    final chartExpenseColor = isDark
        ? Colors.red.shade400
        : Colors.red.shade600;
    final amberAccent = isDark ? Colors.amber.shade300 : Colors.amber.shade700;
    final gridColor = isDark
        ? Colors.white.withValues(alpha: 0.14)
        : Colors.black.withValues(alpha: 0.10);

    final period = BillingPeriod.year(data.year, data.startDay);
    final periodText =
        '${_formatDotDate(period.start)} - ${_formatDotDate(period.end)}';
    final hasRecords = data.totalBillCount > 0;
    final showAccountDiscountBlock =
        data.mostUsedAsset != null || data.totalDiscount > BigInt.zero;
    final topCategories = data.topExpenseCategories.take(5).toList();

    return DefaultTextStyle.merge(
      style: _textStyle(color: inkPrimary, fontSize: 13),
      child: Container(
        key: const Key('annual-poster-card-root'),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(16),
        ),
        padding: const EdgeInsets.fromLTRB(18, 22, 18, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 1. Header
            _buildHeader(
              scheme: scheme,
              inkPrimary: inkPrimary,
              inkMuted: inkMuted,
              periodText: periodText,
            ),
            const SizedBox(height: 14),

            // 2. Core Totals Block
            _buildPosterBlock(
              color: cardColor,
              child: _buildCoreTotals(
                nestedColor: nestedColor,
                inkPrimary: inkPrimary,
                inkMuted: inkMuted,
                incomeColor: incomeColor,
                expenseColor: expenseColor,
                positiveBalanceColor: positiveBalanceColor,
              ),
            ),
            const SizedBox(height: 12),

            // 3. 12-Month Dual-Bar Trend Chart Block
            _buildPosterBlock(
              color: cardColor,
              child: _buildTrendChartBlock(
                inkPrimary: inkPrimary,
                inkMuted: inkMuted,
                chartIncomeColor: chartIncomeColor,
                chartExpenseColor: chartExpenseColor,
                gridColor: gridColor,
              ),
            ),
            const SizedBox(height: 12),

            // 4. Footprint & Peaks Block
            _buildPosterBlock(
              color: cardColor,
              child: _buildFootprintAndPeaksBlock(
                scheme: scheme,
                nestedColor: nestedColor,
                inkPrimary: inkPrimary,
                inkMuted: inkMuted,
                incomeColor: incomeColor,
                expenseColor: expenseColor,
                amberAccent: amberAccent,
                isDark: isDark,
                hasRecords: hasRecords,
              ),
            ),
            const SizedBox(height: 12),

            // 5. Top 5 Expense Categories Block
            _buildPosterBlock(
              color: cardColor,
              child: _buildTopCategoriesBlock(
                scheme: scheme,
                nestedColor: nestedColor,
                inkPrimary: inkPrimary,
                inkMuted: inkMuted,
                positiveBalanceColor: positiveBalanceColor,
                amberAccent: amberAccent,
                topCategories: topCategories,
              ),
            ),

            // 6. Account & Discount Block (conditional)
            if (showAccountDiscountBlock) ...[
              const SizedBox(height: 12),
              _buildPosterBlock(
                color: cardColor,
                child: _buildAccountDiscountBlock(
                  scheme: scheme,
                  inkPrimary: inkPrimary,
                  inkMuted: inkMuted,
                ),
              ),
            ],
            const SizedBox(height: 12),

            // 7. Closing Quote & Brand Stamp
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: scheme.primaryContainer.withValues(
                  alpha: isDark ? 0.28 : 0.42,
                ),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.format_quote, color: amberAccent, size: 22),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      hasRecords
                          ? '点滴汇聚成海，每一笔收支都是生活的真实印记。${data.year}年你用心管理财务，新的一年继续保持良好记账习惯！'
                          : '${data.year}年尚无有效记账数据，期待新的一年与你一起记录每一份精彩！',
                      style: _textStyle(
                        fontSize: 12.5,
                        height: 1.45,
                        color: inkPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            Center(
              child: Text(
                '帐屿 · TallyIsle',
                key: const Key('annual-poster-brand-stamp'),
                style: _textStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: inkMuted,
                  letterSpacing: 1.6,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPosterBlock({required Color color, required Widget child}) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(16),
      ),
      child: child,
    );
  }

  Widget _buildHeader({
    required ColorScheme scheme,
    required Color inkPrimary,
    required Color inkMuted,
    required String periodText,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 4,
              height: 20,
              decoration: BoxDecoration(
                color: scheme.primary,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  '${data.year} 年度财务报告',
                  maxLines: 1,
                  style: _textStyle(
                    fontSize: 21,
                    fontWeight: FontWeight.w800,
                    color: inkPrimary,
                    letterSpacing: 0.3,
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Flexible(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: scheme.primaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  scopeLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _textStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: scheme.onPrimaryContainer,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              periodText,
              maxLines: 1,
              style: _textStyle(fontSize: 11.5, color: inkMuted),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildCoreTotals({
    required Color nestedColor,
    required Color inkPrimary,
    required Color inkMuted,
    required Color incomeColor,
    required Color expenseColor,
    required Color positiveBalanceColor,
  }) {
    final balanceColor = data.totalBalance >= BigInt.zero
        ? positiveBalanceColor
        : expenseColor;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('总结余', style: _textStyle(fontSize: 12, color: inkMuted)),
        const SizedBox(height: 4),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            formatCurrencyMinor(data.totalBalance),
            maxLines: 1,
            style: _textStyle(
              fontSize: 28,
              fontWeight: FontWeight.w800,
              color: balanceColor,
            ),
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  color: nestedColor,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '总收入',
                      style: _textStyle(fontSize: 11, color: inkMuted),
                    ),
                    const SizedBox(height: 3),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        formatCurrencyMinor(data.totalIncome),
                        maxLines: 1,
                        style: _textStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: incomeColor,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  color: nestedColor,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '总支出',
                      style: _textStyle(fontSize: 11, color: inkMuted),
                    ),
                    const SizedBox(height: 3),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        formatCurrencyMinor(data.totalExpense),
                        maxLines: 1,
                        style: _textStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: expenseColor,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: _buildSubMetric(
                label: '月均收入',
                value: formatCurrencyMinor(data.averageMonthIncome),
                inkPrimary: inkPrimary,
                inkMuted: inkMuted,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: _buildSubMetric(
                label: '月均支出',
                value: formatCurrencyMinor(data.averageMonthExpense),
                inkPrimary: inkPrimary,
                inkMuted: inkMuted,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: _buildSubMetric(
                label: '年度储蓄率',
                value: formatAnnualSavingsRate(data.savingsRate),
                inkPrimary: inkPrimary,
                inkMuted: inkMuted,
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildSubMetric({
    required String label,
    required String value,
    required Color inkPrimary,
    required Color inkMuted,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            label,
            maxLines: 1,
            style: _textStyle(fontSize: 11, color: inkMuted),
          ),
        ),
        const SizedBox(height: 3),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            value,
            maxLines: 1,
            style: _textStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: inkPrimary,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTrendChartBlock({
    required Color inkPrimary,
    required Color inkMuted,
    required Color chartIncomeColor,
    required Color chartExpenseColor,
    required Color gridColor,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Flexible(
              child: Text(
                '12个月收支趋势',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _textStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: inkPrimary,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildLegend(chartIncomeColor, '收入', inkMuted),
                const SizedBox(width: 10),
                _buildLegend(chartExpenseColor, '支出', inkMuted),
              ],
            ),
          ],
        ),
        const SizedBox(height: 12),
        SizedBox(
          height: 132,
          width: double.infinity,
          child: CustomPaint(
            painter: _PosterTrendBarChartPainter(
              months: data.monthlySummaries,
              incomeColor: chartIncomeColor,
              expenseColor: chartExpenseColor,
              gridColor: gridColor,
              labelColor: inkMuted,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildLegend(Color color, String label, Color inkMuted) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 4),
        Text(label, style: _textStyle(fontSize: 11, color: inkMuted)),
      ],
    );
  }

  Widget _buildFootprintAndPeaksBlock({
    required ColorScheme scheme,
    required Color nestedColor,
    required Color inkPrimary,
    required Color inkMuted,
    required Color incomeColor,
    required Color expenseColor,
    required Color amberAccent,
    required bool isDark,
    required bool hasRecords,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.auto_stories, color: scheme.primary, size: 18),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '记账足迹与年度之最',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _textStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: inkPrimary,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: nestedColor,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '活跃记账天',
                      style: _textStyle(fontSize: 11, color: inkMuted),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${data.activeDays} 天',
                      style: _textStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: inkPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: nestedColor,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '记账总笔数',
                      style: _textStyle(fontSize: 11, color: inkMuted),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${data.totalBillCount} 笔',
                      style: _textStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: inkPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        if (!hasRecords) ...[
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: nestedColor,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              '本年度暂无有效收支记录',
              textAlign: TextAlign.center,
              style: _textStyle(fontSize: 12, color: inkMuted),
            ),
          ),
        ] else ...[
          if (data.maxBillDayDate != null) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: scheme.primaryContainer.withValues(
                  alpha: isDark ? 0.28 : 0.40,
                ),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  Icon(Icons.star_rounded, color: amberAccent, size: 16),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '最忙碌的一天：${data.maxBillDayDate}，共 ${data.maxBillDayCount} 笔',
                      style: _textStyle(fontSize: 12, color: inkPrimary),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (data.maxExpenseRecord != null) ...[
            const SizedBox(height: 8),
            _buildPeakRecordRow(
              label: '单笔最高支出',
              record: data.maxExpenseRecord!,
              amountText: '-¥${formatMinor(data.maxExpenseRecord!.amount)}',
              accentColor: expenseColor,
              tintColor: Colors.red.withValues(alpha: isDark ? 0.12 : 0.06),
              inkPrimary: inkPrimary,
              inkMuted: inkMuted,
            ),
          ],
          if (data.maxIncomeRecord != null) ...[
            const SizedBox(height: 8),
            _buildPeakRecordRow(
              label: '单笔最高收入',
              record: data.maxIncomeRecord!,
              amountText: '+¥${formatMinor(data.maxIncomeRecord!.amount)}',
              accentColor: incomeColor,
              tintColor: Colors.green.withValues(alpha: isDark ? 0.12 : 0.06),
              inkPrimary: inkPrimary,
              inkMuted: inkMuted,
            ),
          ],
          if (data.maxExpenseMonth != null || data.maxIncomeMonth != null) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _buildPeakMonthTile(
                    title: '支出最多月',
                    month: data.maxExpenseMonth,
                    amount: data.maxExpenseMonthAmount,
                    color: expenseColor,
                    inkPrimary: inkPrimary,
                    inkMuted: inkMuted,
                    isDark: isDark,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildPeakMonthTile(
                    title: '收入最多月',
                    month: data.maxIncomeMonth,
                    amount: data.maxIncomeMonthAmount,
                    color: incomeColor,
                    inkPrimary: inkPrimary,
                    inkMuted: inkMuted,
                    isDark: isDark,
                  ),
                ),
              ],
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildPeakRecordRow({
    required String label,
    required AnnualRecordHighlight record,
    required String amountText,
    required Color accentColor,
    required Color tintColor,
    required Color inkPrimary,
    required Color inkMuted,
  }) {
    final dateStr = formatDate(
      DateTime.fromMillisecondsSinceEpoch(record.recordTime),
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: tintColor,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$label · $dateStr',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _textStyle(fontSize: 11, color: inkMuted),
                ),
                const SizedBox(height: 2),
                Text(
                  record.categoryName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _textStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: inkPrimary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 120),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(
                amountText,
                maxLines: 1,
                style: _textStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                  color: accentColor,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPeakMonthTile({
    required String title,
    required int? month,
    required BigInt amount,
    required Color color,
    required Color inkPrimary,
    required Color inkMuted,
    required bool isDark,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: isDark ? 0.12 : 0.06),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: _textStyle(fontSize: 11, color: inkMuted),
          ),
          const SizedBox(height: 2),
          Text(
            month != null ? '$month月' : '-',
            maxLines: 1,
            style: _textStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: inkPrimary,
            ),
          ),
          const SizedBox(height: 1),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              amount > BigInt.zero ? formatCurrencyMinor(amount) : '-',
              maxLines: 1,
              style: _textStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTopCategoriesBlock({
    required ColorScheme scheme,
    required Color nestedColor,
    required Color inkPrimary,
    required Color inkMuted,
    required Color positiveBalanceColor,
    required Color amberAccent,
    required List<AnnualCategoryItem> topCategories,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              Icons.pie_chart_outline,
              color: positiveBalanceColor,
              size: 18,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '支出构成 Top 5',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _textStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: inkPrimary,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (topCategories.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Center(
              child: Text(
                '暂无支出分类数据',
                style: _textStyle(fontSize: 12, color: inkMuted),
              ),
            ),
          )
        else
          for (var i = 0; i < topCategories.length; i++) ...[
            if (i > 0) const SizedBox(height: 10),
            _buildCategoryRankRow(
              rank: i + 1,
              category: topCategories[i],
              scheme: scheme,
              nestedColor: nestedColor,
              inkPrimary: inkPrimary,
              inkMuted: inkMuted,
              amberAccent: amberAccent,
            ),
          ],
      ],
    );
  }

  Widget _buildCategoryRankRow({
    required int rank,
    required AnnualCategoryItem category,
    required ColorScheme scheme,
    required Color nestedColor,
    required Color inkPrimary,
    required Color inkMuted,
    required Color amberAccent,
  }) {
    final isTop3 = rank <= 3;
    return Column(
      children: [
        Row(
          children: [
            Container(
              width: 20,
              height: 20,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: isTop3 ? amberAccent : nestedColor,
                shape: BoxShape.circle,
              ),
              child: Text(
                '$rank',
                style: _textStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: isTop3 ? Colors.black87 : inkMuted,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                category.categoryName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _textStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: inkPrimary,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '${(category.ratio * 100).toStringAsFixed(1)}%',
              style: _textStyle(fontSize: 11.5, color: inkMuted),
            ),
            const SizedBox(width: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 106),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  formatCurrencyMinor(category.amount),
                  maxLines: 1,
                  style: _textStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: inkPrimary,
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 5),
        LinearProgressIndicator(
          value: category.ratio.clamp(0.0, 1.0),
          backgroundColor: nestedColor,
          color: rank == 1 ? amberAccent : scheme.primary,
          borderRadius: BorderRadius.circular(4),
          minHeight: 5,
        ),
      ],
    );
  }

  Widget _buildAccountDiscountBlock({
    required ColorScheme scheme,
    required Color inkPrimary,
    required Color inkMuted,
  }) {
    final asset = data.mostUsedAsset;
    final hasDiscount = data.totalDiscount > BigInt.zero;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              Icons.account_balance_wallet_outlined,
              color: scheme.primary,
              size: 18,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '账户与优惠',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _textStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: inkPrimary,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (asset != null)
          Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: scheme.primaryContainer,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.credit_card,
                  size: 16,
                  color: scheme.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '最常用账户：${asset.assetName}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _textStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: inkPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '记账 ${asset.count} 笔 · 占比 ${(asset.ratio * 100).toStringAsFixed(1)}%',
                      style: _textStyle(fontSize: 11.5, color: inkMuted),
                    ),
                  ],
                ),
              ),
            ],
          ),
        if (asset != null && hasDiscount) const SizedBox(height: 10),
        if (hasDiscount)
          Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: scheme.tertiaryContainer,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.local_offer_outlined,
                  size: 16,
                  color: scheme.onTertiaryContainer,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '全年优惠立减',
                      style: _textStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: inkPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '共计省下 ${formatCurrencyMinor(data.totalDiscount)}',
                      style: _textStyle(fontSize: 11.5, color: inkMuted),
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

class _PosterTrendBarChartPainter extends CustomPainter {
  const _PosterTrendBarChartPainter({
    required this.months,
    required this.incomeColor,
    required this.expenseColor,
    required this.gridColor,
    required this.labelColor,
  });

  final List<MonthlyBucketSummary> months;
  final Color incomeColor;
  final Color expenseColor;
  final Color gridColor;
  final Color labelColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (months.isEmpty) return;

    const bottomPadding = 22.0;
    const topPadding = 8.0;
    final chartHeight = size.height - bottomPadding - topPadding;
    final chartWidth = size.width;
    if (chartHeight <= 0 || chartWidth <= 0) return;

    var maxVal = BigInt.zero;
    for (final m in months) {
      if (m.income > maxVal) maxVal = m.income;
      if (m.expense > maxVal) maxVal = m.expense;
    }
    final maxDouble = maxVal > BigInt.zero ? maxVal.toDouble() : 10000.0;

    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 1.0;

    canvas.drawLine(
      const Offset(0, topPadding),
      Offset(chartWidth, topPadding),
      gridPaint,
    );
    canvas.drawLine(
      Offset(0, topPadding + chartHeight / 2),
      Offset(chartWidth, topPadding + chartHeight / 2),
      gridPaint,
    );
    canvas.drawLine(
      Offset(0, topPadding + chartHeight),
      Offset(chartWidth, topPadding + chartHeight),
      gridPaint,
    );

    final monthWidth = chartWidth / 12;
    final barWidth = ((monthWidth - 6) / 2).clamp(2.0, 12.0);
    final incomePaint = Paint()..color = incomeColor;
    final expensePaint = Paint()..color = expenseColor;

    final textPainter = TextPainter(
      textDirection: TextDirection.ltr,
      textAlign: TextAlign.center,
    );

    for (var i = 0; i < months.length && i < 12; i++) {
      final m = months[i];
      final monthCenterX = i * monthWidth + monthWidth / 2;

      if (m.income > BigInt.zero) {
        final incomeH = (m.income.toDouble() / maxDouble) * chartHeight;
        final left = monthCenterX - barWidth - 1;
        final top = topPadding + chartHeight - incomeH;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(left, top, barWidth, incomeH),
            const Radius.circular(2),
          ),
          incomePaint,
        );
      }

      if (m.expense > BigInt.zero) {
        final expenseH = (m.expense.toDouble() / maxDouble) * chartHeight;
        final left = monthCenterX + 1;
        final top = topPadding + chartHeight - expenseH;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(left, top, barWidth, expenseH),
            const Radius.circular(2),
          ),
          expensePaint,
        );
      }

      textPainter.text = TextSpan(
        text: '${m.month}',
        style: TextStyle(
          color: labelColor,
          fontSize: 10,
          fontFamilyFallback: desktopCjkFontFallback,
        ),
      );
      textPainter.layout();
      textPainter.paint(
        canvas,
        Offset(
          monthCenterX - textPainter.width / 2,
          size.height - bottomPadding + 5,
        ),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _PosterTrendBarChartPainter oldDelegate) =>
      oldDelegate.months != months ||
      oldDelegate.incomeColor != incomeColor ||
      oldDelegate.expenseColor != expenseColor ||
      oldDelegate.gridColor != gridColor ||
      oldDelegate.labelColor != labelColor;
}
