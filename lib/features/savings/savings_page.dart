import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../domain/model/codes.dart' show AssetStatus;
import '../../domain/rules/savings_plan.dart';
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../backup/backup_providers.dart' show initialStartupSyncPendingProvider;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'savings_detail_page.dart';
import 'savings_editor_page.dart';
import 'savings_providers.dart';

/// Standalone Savings Plan management page (docs/modules/savings-plan.md R1..R7).
///
/// Embedded inside [SavingsDepositHubPage] via [SavingsBodyView]; also kept
/// directly mountable for standalone widget tests.
class SavingsPage extends ConsumerStatefulWidget {
  const SavingsPage({super.key});

  @override
  ConsumerState<SavingsPage> createState() => _SavingsPageState();
}

class _SavingsPageState extends ConsumerState<SavingsPage> {
  final GlobalKey<SavingsBodyViewState> _bodyKey =
      GlobalKey<SavingsBodyViewState>();

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    return Scaffold(
      appBar: AppBar(
        scrolledUnderElevation: isDesktop ? 0 : null,
        title: const Text('存钱计划'),
        actions: isDesktop
            ? [
                Padding(
                  padding: const EdgeInsets.only(right: 12),
                  child: TallySoftButton.icon(
                    key: const Key('add_savings_plan_fab'),
                    compact: true,
                    onPressed: () => _bodyKey.currentState?.openEditor(),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('新建计划'),
                  ),
                ),
              ]
            : null,
      ),
      body: SavingsBodyView(key: _bodyKey),
      floatingActionButton: !isDesktop
          ? FloatingActionButton.extended(
              key: const Key('add_savings_plan_fab'),
              heroTag: 'fab-savings',
              onPressed: () => _bodyKey.currentState?.openEditor(),
              icon: const Icon(Icons.add),
              label: const Text('新建计划'),
            )
          : null,
    );
  }
}

/// Reusable Savings Plan body with an inline `36dp` active/archived segmented
/// filter bar so embedding inside [SavingsDepositHubPage] never stacks two
/// `AppBar` `TabBar`s.
class SavingsBodyView extends ConsumerStatefulWidget {
  const SavingsBodyView({super.key});

  @override
  ConsumerState<SavingsBodyView> createState() => SavingsBodyViewState();
}

bool _isSavingsPlanHidden(
  MoneySavePlan plan, {
  required bool hideGlobal,
  required Set<int> hiddenAssetIds,
  Set<int> historicalAssetIds = const <int>{},
}) => isSavingsPlanAmountMasked(
  plan,
  hideGlobal: hideGlobal,
  hiddenAmountAssetIds: hiddenAssetIds,
  historicalPlanAssetIds: historicalAssetIds,
);

class SavingsBodyViewState extends ConsumerState<SavingsBodyView>
    with AutomaticKeepAliveClientMixin {
  int _statusIndex = 0;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ref.read(initialStartupSyncPendingProvider)) return;
      unawaited(_triggerAutoSave());
    });
  }

  Future<void> _triggerAutoSave() async {
    try {
      final service = await ref.read(savingsServiceProvider.future);
      final res = await service.runAutoSave();
      if (res.createdRecordCount > 0) {
        await syncDesktopWidgetsBestEffort(ref);
      }
    } catch (_) {
      // Non-blocking background compensation; individual errors stay out of UI.
    }
  }

  Future<void> openEditor() async {
    await pushDesktopModalOrMaterialRoute<int>(
      context,
      child: const SavingsEditorPage(),
    );
  }

  Future<void> _openDetail(int planId) async {
    await pushDesktopModalOrMaterialRoute<void>(
      context,
      child: SavingsDetailPage(planId: planId),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final hasDbScope = ref.exists(databaseProvider);
    final rawHideGlobal = watchHideAssetMoney(ref);
    final displayPrefs = watchAssetListDisplayPrefs(ref);
    final assetsAsync = ref.watch(assetsProvider);
    final histByPlanAsync = ref.watch(savingsHistoricalAssetIdsByPlanProvider);
    final privacyPending =
        hasDbScope &&
        ((!assetsAsync.hasValue && !assetsAsync.hasError) ||
            (!histByPlanAsync.hasValue && !histByPlanAsync.hasError) ||
            (ref.exists(appSettingsProvider) &&
                !ref.watch(appSettingsProvider).hasValue &&
                !ref.watch(appSettingsProvider).hasError) ||
            (ref.exists(assetListDisplayPrefsProvider) &&
                !ref.watch(assetListDisplayPrefsProvider).hasValue &&
                !ref.watch(assetListDisplayPrefsProvider).hasError));
    final hideGlobal = rawHideGlobal || privacyPending;
    final assets = assetsAsync.value ?? const <Asset>[];
    final histByPlan = histByPlanAsync.value ?? const <int, Set<int>>{};
    final effectiveHiddenAssetIds = <int>{
      ...displayPrefs.hiddenAmountAssetIds,
      for (final a in assets)
        if (a.status == AssetStatus.hidden) a.id,
    };
    final activeAsync = ref.watch(activeSavingsPlansProvider);
    final archivedAsync = ref.watch(archivedSavingsPlansProvider);
    final summaryAsync = ref.watch(savingsActiveSummaryProvider);
    final lowBalancePauseByPlan =
        ref.watch(savingsLowBalancePauseByPlanProvider).value ??
        const <int, SavingsLowBalancePauseState>{};
    final currenciesAsync = ref.watch(currenciesProvider);
    final currencies = currenciesAsync.value ?? const <Currency>[];

    final segmentedBar = Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: _SavingsStatusSegmentBar(
        selectedIndex: _statusIndex,
        onChanged: (next) {
          if (_statusIndex != next) {
            setState(() => _statusIndex = next);
          }
        },
      ),
    );

    return KeyedSubtree(
      key: const Key('savings_page'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isDesktop)
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 800),
                child: segmentedBar,
              ),
            )
          else
            segmentedBar,
          Expanded(
            child: _statusIndex == 0
                ? _ActivePlansTab(
                    plansAsync: activeAsync,
                    summaryAsync: summaryAsync,
                    currencies: currencies,
                    hideGlobal: hideGlobal,
                    hideOverviewHeader: displayPrefs.hideOverviewHeader,
                    hiddenAssetIds: effectiveHiddenAssetIds,
                    historicalAssetIdsByPlan: histByPlan,
                    lowBalancePauseByPlan: lowBalancePauseByPlan,
                    onTapPlan: _openDetail,
                  )
                : _ArchivedPlansTab(
                    plansAsync: archivedAsync,
                    currencies: currencies,
                    hideGlobal: hideGlobal,
                    hiddenAssetIds: effectiveHiddenAssetIds,
                    historicalAssetIdsByPlan: histByPlan,
                    onTapPlan: _openDetail,
                  ),
          ),
        ],
      ),
    );
  }
}

class _SavingsStatusSegmentBar extends StatelessWidget {
  const _SavingsStatusSegmentBar({
    required this.selectedIndex,
    required this.onChanged,
  });

  final int selectedIndex;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final selectedBg = isDark
        ? Color.lerp(
            scheme.surfaceContainerHigh,
            scheme.primaryContainer,
            0.52,
          )!
        : scheme.surface;

    Widget buildSegment({
      required Key segmentKey,
      required String label,
      required bool selected,
      required VoidCallback onTap,
    }) {
      return Expanded(
        child: Semantics(
          selected: selected,
          button: true,
          child: Material(
            color: selected ? selectedBg : Colors.transparent,
            borderRadius: BorderRadius.circular(9),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: segmentKey,
              splashFactory: NoSplash.splashFactory,
              borderRadius: BorderRadius.circular(9),
              onTap: onTap,
              child: Center(
                child: Text(
                  label,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected
                        ? (isDark ? scheme.onPrimaryContainer : scheme.primary)
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      height: 36,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: tallyNestedSurfaceColor(scheme),
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
      ),
      child: Row(
        children: [
          buildSegment(
            segmentKey: const Key('savings_tab_active'),
            label: '进行中',
            selected: selectedIndex == 0,
            onTap: () => onChanged(0),
          ),
          const SizedBox(width: 4),
          buildSegment(
            segmentKey: const Key('savings_tab_archived'),
            label: '已归档',
            selected: selectedIndex == 1,
            onTap: () => onChanged(1),
          ),
        ],
      ),
    );
  }
}

class _ActivePlansTab extends StatelessWidget {
  const _ActivePlansTab({
    required this.plansAsync,
    required this.summaryAsync,
    required this.currencies,
    required this.hideGlobal,
    required this.hideOverviewHeader,
    required this.hiddenAssetIds,
    required this.historicalAssetIdsByPlan,
    required this.lowBalancePauseByPlan,
    required this.onTapPlan,
  });

  final AsyncValue<List<MoneySavePlan>> plansAsync;
  final AsyncValue<SavingsActiveSummary> summaryAsync;
  final List<Currency> currencies;
  final bool hideGlobal;
  final bool hideOverviewHeader;
  final Set<int> hiddenAssetIds;
  final Map<int, Set<int>> historicalAssetIdsByPlan;
  final Map<int, SavingsLowBalancePauseState> lowBalancePauseByPlan;
  final ValueChanged<int> onTapPlan;

  @override
  Widget build(BuildContext context) => asyncBody(plansAsync, (plans) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final today = LocalCalendarDate.fromDateTime(DateTime.now());
    final hideSummary =
        hideGlobal ||
        hideOverviewHeader ||
        plans.any(
          (p) => _isSavingsPlanHidden(
            p,
            hideGlobal: hideGlobal,
            hiddenAssetIds: hiddenAssetIds,
            historicalAssetIds: historicalAssetIdsByPlan[p.id] ?? const <int>{},
          ),
        );
    final list = ListView(
      padding: EdgeInsets.fromLTRB(16, 12, 16, isDesktop ? 24 : 88),
      children: [
        _ActiveSummaryCard(summaryAsync: summaryAsync, masked: hideSummary),
        const SizedBox(height: 12),
        if (plans.isEmpty)
          const TallyEmptyState(
            icon: Icons.savings_outlined,
            title: '暂无进行中的存钱计划',
            titleKey: Key('empty_active_savings_text'),
            subtitle: '支持定额、递增与自由存钱模式，稳步积累目标金额',
          )
        else
          for (final plan in plans) ...[
            _SavingsPlanCard(
              plan: plan,
              currencies: currencies,
              today: today,
              masked: _isSavingsPlanHidden(
                plan,
                hideGlobal: hideGlobal,
                hiddenAssetIds: hiddenAssetIds,
                historicalAssetIds:
                    historicalAssetIdsByPlan[plan.id] ?? const <int>{},
              ),
              lowBalancePaused:
                  lowBalancePauseByPlan[plan.id]?.isPaused ?? false,
              onTap: () => onTapPlan(plan.id),
            ),
            const SizedBox(height: 10),
          ],
      ],
    );
    if (!isDesktop) return list;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 800),
        child: list,
      ),
    );
  });
}

class _ArchivedPlansTab extends StatelessWidget {
  const _ArchivedPlansTab({
    required this.plansAsync,
    required this.currencies,
    required this.hideGlobal,
    required this.hiddenAssetIds,
    required this.historicalAssetIdsByPlan,
    required this.onTapPlan,
  });

  final AsyncValue<List<MoneySavePlan>> plansAsync;
  final List<Currency> currencies;
  final bool hideGlobal;
  final Set<int> hiddenAssetIds;
  final Map<int, Set<int>> historicalAssetIdsByPlan;
  final ValueChanged<int> onTapPlan;

  @override
  Widget build(BuildContext context) => asyncBody(plansAsync, (plans) {
    if (plans.isEmpty) {
      return const Center(
        child: TallyEmptyState(
          icon: Icons.archive_outlined,
          title: '暂无已归档的存钱计划',
          titleKey: Key('empty_archived_savings_text'),
        ),
      );
    }
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final today = LocalCalendarDate.fromDateTime(DateTime.now());
    final list = ListView.separated(
      padding: EdgeInsets.fromLTRB(16, 16, 16, isDesktop ? 24 : 88),
      itemCount: plans.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, index) {
        final plan = plans[index];
        return _SavingsPlanCard(
          plan: plan,
          currencies: currencies,
          today: today,
          masked: _isSavingsPlanHidden(
            plan,
            hideGlobal: hideGlobal,
            hiddenAssetIds: hiddenAssetIds,
            historicalAssetIds:
                historicalAssetIdsByPlan[plan.id] ?? const <int>{},
          ),
          onTap: () => onTapPlan(plan.id),
        );
      },
    );
    if (!isDesktop) return list;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 800),
        child: list,
      ),
    );
  });
}

class _ActiveSummaryCard extends StatelessWidget {
  const _ActiveSummaryCard({required this.summaryAsync, this.masked = false});

  final AsyncValue<SavingsActiveSummary> summaryAsync;
  final bool masked;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      key: const Key('savings_active_summary_card'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _tonalCardColor(Theme.of(context)),
      shape: _tonalCardShape,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: summaryAsync.when(
          loading: () => const SizedBox(
            height: 48,
            child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
          ),
          error: (e, _) => Text(safeMessage(e)),
          data: (summary) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('你已经存下了', style: theme.textTheme.bodyMedium),
              const SizedBox(height: 6),
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  masked
                      ? '***'
                      : formatCurrencyMinor(summary.totalSavedBaseMinor),
                  key: const Key('savings_total_saved_text'),
                  maxLines: 1,
                  softWrap: false,
                  style: theme.textTheme.headlineMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              if (summary.missingRates.isNotEmpty) ...[
                const SizedBox(height: 8),
                Container(
                  key: const Key('savings_missing_rate_banner'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.errorContainer,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 16,
                        color: theme.colorScheme.onErrorContainer,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '缺少有效汇率（${summary.missingRates.join('、')}），外币计划未计入折算汇总',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onErrorContainer,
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
      ),
    );
  }
}

class _SavingsPlanCard extends StatelessWidget {
  const _SavingsPlanCard({
    required this.plan,
    required this.currencies,
    required this.today,
    this.masked = false,
    this.lowBalancePaused = false,
    required this.onTap,
  });

  final MoneySavePlan plan;
  final List<Currency> currencies;
  final LocalCalendarDate today;
  final bool masked;
  final bool lowBalancePaused;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final curr = SavingsPlanExtra.parse(plan.extraInfo).currency;
    final symbol = resolveCurrencySymbol(curr, currencies);
    final permille = clampedProgressPermille(
      plan.savedMoneyMinor,
      plan.planMoneyMinor,
    );
    final percentText = formatProgressPercent(
      plan.savedMoneyMinor,
      plan.planMoneyMinor,
    );
    final tip = formatConductTip(
      startDateMs: plan.startDate,
      endDateMs: plan.endDate,
      status: plan.status,
      today: today,
    );
    final typeLabel = SavingsPlanType.labelOf(plan.planType);
    final cycleLabel = plan.planType == SavingsPlanType.free
        ? ''
        : ' · ${SavingsCycleType.labelOf(plan.cycleType)}';

    return Card(
      key: Key('savings_plan_card_${plan.id}'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _tonalCardColor(Theme.of(context)),
      shape: _tonalCardShape,
      margin: EdgeInsets.zero,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      plan.name,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  if (plan.autoPlan &&
                      plan.status == SavingsPlanStatus.active) ...[
                    const SizedBox(width: 8),
                    Container(
                      key: lowBalancePaused
                          ? Key('savings_low_balance_badge_${plan.id}')
                          : null,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: lowBalancePaused
                            ? theme.colorScheme.errorContainer
                            : theme.colorScheme.primaryContainer,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        lowBalancePaused ? '余额不足已暂停' : '自动存钱',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: lowBalancePaused
                              ? theme.colorScheme.onErrorContainer
                              : theme.colorScheme.onPrimaryContainer,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '$typeLabel$cycleLabel${tip.isEmpty ? '' : '  $tip'}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              SavingsProgressBar(
                barKey: Key('savings_plan_progress_${plan.id}'),
                permille: masked ? 0 : permille,
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        masked
                            ? '已存 *** / 目标 ***'
                            : '已存 ${formatCurrencyMinor(plan.savedMoneyMinor, symbol)} / 目标 ${formatCurrencyMinor(plan.planMoneyMinor, symbol)}',
                        maxLines: 1,
                        softWrap: false,
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    masked ? '***' : percentText,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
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

/// Pure integer-flex progress bar (`permille` in `0..1000`) with zero float math.
class SavingsProgressBar extends StatelessWidget {
  const SavingsProgressBar({required this.permille, this.barKey, super.key});

  final int permille;
  final Key? barKey;

  @override
  Widget build(BuildContext context) {
    final clamped = permille.clamp(0, 1000);
    final fillColor = Theme.of(context).colorScheme.primary;
    final bgColor = Theme.of(context).colorScheme.surfaceContainerHighest;

    return ClipRRect(
      key: barKey,
      borderRadius: BorderRadius.circular(4),
      child: SizedBox(
        height: 8,
        child: Row(
          children: [
            if (clamped > 0)
              Expanded(
                flex: clamped,
                child: ColoredBox(
                  color: fillColor,
                  child: const SizedBox.expand(),
                ),
              ),
            if (clamped < 1000)
              Expanded(
                flex: 1000 - clamped,
                child: ColoredBox(
                  color: bgColor,
                  child: const SizedBox.expand(),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Borderless soft tonal card surface (16dp) shared by this feature's cards.
Color _tonalCardColor(ThemeData theme) {
  final scheme = theme.colorScheme;
  return theme.brightness == Brightness.dark
      ? scheme.surfaceContainerLow
      : Color.lerp(scheme.surfaceContainerLow, scheme.surfaceContainer, 0.55)!;
}

const RoundedRectangleBorder _tonalCardShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.all(Radius.circular(16)),
);
