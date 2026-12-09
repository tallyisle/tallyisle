import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../data/repo/installment_queries.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart'
    show RateTable, normalizeCurrency;
import '../../domain/rules/currency_rates.dart' show baseCurrency;
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../records/record_labels.dart' show assetName, categoryName;
import 'installment_detail_page.dart';
import 'installment_editor_page.dart';
import 'installment_providers.dart';

/// Installment management list page (docs/modules/installment.md R1..R6).
class InstallmentPage extends ConsumerStatefulWidget {
  const InstallmentPage({
    super.key,
    this.autoCatchUpOnOpen = true,
    this.onRecordTap,
  });

  final bool autoCatchUpOnOpen;
  final void Function(String recordId)? onRecordTap;

  @override
  ConsumerState<InstallmentPage> createState() => _InstallmentPageState();
}

class _InstallmentPageState extends ConsumerState<InstallmentPage> {
  bool _catchingUp = false;

  @override
  void initState() {
    super.initState();
    if (widget.autoCatchUpOnOpen) {
      unawaited(_runCatchUp(silent: true));
    }
  }

  Future<void> _runCatchUp({required bool silent}) async {
    if (_catchingUp) return;
    setState(() => _catchingUp = true);
    try {
      final service = await ref.read(installmentServiceProvider.future);
      final res = await service.runCatchUp();
      if (res.postedPeriodsCount > 0) {
        await syncDesktopWidgetsBestEffort(ref);
      }
      if (!mounted) return;
      if (!silent || res.postedPeriodsCount > 0) {
        final msg = res.postedPeriodsCount > 0
            ? '已自动入账 ${res.postedPeriodsCount} 期到期分期'
            : '暂无到期未入账分期';
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(msg)));
      }
    } catch (e) {
      if (!silent && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
      }
    } finally {
      if (mounted) setState(() => _catchingUp = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);
    final showAllBooks = ref.watch(installmentAllBooksProvider);
    final currentBookName =
        ref.watch(currentBookProvider).value?.name ?? '当前账本';
    final books = ref.watch(booksProvider).value ?? const <AccountBook>[];
    final bookNamesById = <int, String>{for (final b in books) b.id: b.name};
    final activeAsync = ref.watch(activeInstallmentsProvider);
    final finishedAsync = ref.watch(finishedInstallmentsProvider);
    final assets = ref.watch(assetsProvider).value ?? const <Asset>[];
    final rates = ref.watch(rateTableProvider).value;

    return DefaultTabController(
      length: 2,
      child: DesktopModalEscapeScope(
        enabled: isPopupModal,
        child: Scaffold(
          key: const Key('installment_page'),
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            title: const Text('分期管理'),
            actions: buildModalAppBarActions(
              context,
              isModal: isPopupModal,
              actions: [
                Center(
                  child: Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: TallyTopBarPill(
                      key: const Key('installment_book_scope_button'),
                      label: showAllBooks ? '全部账本' : currentBookName,
                      highlighted: showAllBooks,
                      onTap: () => ref
                          .read(installmentAllBooksProvider.notifier)
                          .toggle(),
                    ),
                  ),
                ),
                IconButton(
                  key: const Key('installment_catchup_button'),
                  tooltip: '检查到期入账',
                  onPressed: _catchingUp
                      ? null
                      : () => _runCatchUp(silent: false),
                  icon: const Icon(Icons.sync),
                ),
                if (isDesktop)
                  Padding(
                    padding: EdgeInsets.only(right: isPopupModal ? 0 : 8),
                    child: TallySoftButton.icon(
                      key: const Key('add_installment_fab'),
                      compact: true,
                      onPressed: () => pushDesktopModalOrMaterialRoute<Object?>(
                        context,
                        child: const InstallmentEditorPage(),
                      ),
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('新建分期'),
                    ),
                  ),
              ],
            ),
            bottom: isDesktop
                ? PreferredSize(
                    preferredSize: const Size.fromHeight(46),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 800),
                        child: const TabBar(
                          tabs: [
                            Tab(
                              key: Key('installment_tab_active'),
                              text: '进行中',
                            ),
                            Tab(
                              key: Key('installment_tab_finished'),
                              text: '已完结',
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                : const TabBar(
                    tabs: [
                      Tab(key: Key('installment_tab_active'), text: '进行中'),
                      Tab(key: Key('installment_tab_finished'), text: '已完结'),
                    ],
                  ),
          ),
          body: TabBarView(
            children: [
              asyncBody(
                activeAsync,
                (items) => _InstallmentTabList(
                  items: items,
                  isFinishedTab: false,
                  assets: assets,
                  showAllBooks: showAllBooks,
                  bookNamesById: bookNamesById,
                  rates: rates,
                  onRecordTap: widget.onRecordTap,
                ),
              ),
              asyncBody(
                finishedAsync,
                (items) => _InstallmentTabList(
                  items: items,
                  isFinishedTab: true,
                  assets: assets,
                  showAllBooks: showAllBooks,
                  bookNamesById: bookNamesById,
                  rates: rates,
                  onRecordTap: widget.onRecordTap,
                ),
              ),
            ],
          ),
          floatingActionButton: isDesktop
              ? null
              : FloatingActionButton.extended(
                  key: const Key('add_installment_fab'),
                  heroTag: 'fab-installment',
                  onPressed: () => pushDesktopModalOrMaterialRoute<Object?>(
                    context,
                    child: const InstallmentEditorPage(),
                  ),
                  icon: const Icon(Icons.add),
                  label: const Text('新建分期'),
                ),
        ),
      ),
    );
  }
}

class _InstallmentTabList extends ConsumerWidget {
  const _InstallmentTabList({
    required this.items,
    required this.isFinishedTab,
    required this.assets,
    required this.showAllBooks,
    required this.bookNamesById,
    this.rates,
    this.onRecordTap,
  });

  final List<InstallmentSummaryView> items;
  final bool isFinishedTab;
  final List<Asset> assets;
  final bool showAllBooks;
  final Map<int, String> bookNamesById;
  final RateTable? rates;
  final void Function(String recordId)? onRecordTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hideGlobal = watchHideAssetMoney(ref);
    final displayPrefs = watchAssetListDisplayPrefs(ref);
    final hideSummary =
        hideGlobal ||
        displayPrefs.hideOverviewHeader ||
        items.any(
          (i) =>
              i.installment.assetId > 0 &&
              displayPrefs.hiddenAmountAssetIds.contains(i.installment.assetId),
        );
    final totals = InstallmentTabTotals.fromItems(
      items,
      assetCurrenciesById: <int, String?>{
        for (final a in assets) a.id: a.currency,
      },
      rates: rates,
    );
    if (items.isEmpty) {
      return Center(
        key: Key(
          isFinishedTab
              ? 'installment_empty_finished'
              : 'installment_empty_active',
        ),
        child: isFinishedTab
            ? const TallyEmptyState(
                icon: Icons.task_alt_rounded,
                title: '暂无已完结分期',
              )
            : const TallyEmptyState(
                icon: Icons.calendar_view_month_rounded,
                title: '暂无进行中的分期计划',
                subtitle: '新建信用卡或账单分期后，可按期跟踪待还本金与手续费',
              ),
      );
    }

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final list = ListView(
      padding: EdgeInsets.fromLTRB(16, 12, 16, isDesktop ? 24 : 88),
      children: [
        _TabSummaryCard(
          totals: totals,
          isFinishedTab: isFinishedTab,
          masked: hideSummary,
        ),
        const SizedBox(height: 8),
        for (final item in items)
          _InstallmentCard(
            item: item,
            assets: assets,
            bookName: showAllBooks
                ? (bookNamesById[item.installment.bookId] ?? '已删账本')
                : null,
            onTap: () => pushDesktopModalOrMaterialRoute<void>(
              context,
              child: InstallmentDetailPage(
                installmentId: item.installment.id,
                onRecordTap: onRecordTap,
              ),
            ),
          ),
      ],
    );
    if (!isDesktop) return list;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 800),
        child: list,
      ),
    );
  }
}

class _TabSummaryCard extends StatelessWidget {
  const _TabSummaryCard({
    required this.totals,
    required this.isFinishedTab,
    this.masked = false,
  });

  final InstallmentTabTotals totals;
  final bool isFinishedTab;
  final bool masked;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      key: Key(
        isFinishedTab
            ? 'installment_finished_summary_card'
            : 'installment_active_summary_card',
      ),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _tonalCardColor(Theme.of(context)),
      shape: _tonalCardShape,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              isFinishedTab
                  ? '共 ${totals.count} 笔已完结分期'
                  : '待入账总额（${totals.count} 笔进行中）',
              style: theme.textTheme.labelLarge?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              masked
                  ? '***'
                  : formatCurrencyMinor(
                      isFinishedTab
                          ? totals.totalPrincipalMinor + totals.totalChargeMinor
                          : totals.remainingTotalMinor,
                    ),
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 16,
              runSpacing: 4,
              children: [
                Text(
                  isFinishedTab
                      ? '累计本金: ${masked ? '***' : formatCurrencyMinor(totals.totalPrincipalMinor)}'
                      : '剩余本金: ${masked ? '***' : formatCurrencyMinor(totals.remainingPrincipalMinor)}',
                  style: theme.textTheme.bodySmall,
                ),
                Text(
                  isFinishedTab
                      ? '原总手续费: ${masked ? '***' : formatCurrencyMinor(totals.totalChargeMinor)}'
                      : '剩余手续费: ${masked ? '***' : formatCurrencyMinor(totals.remainingFeeMinor)}',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _InstallmentCard extends ConsumerWidget {
  const _InstallmentCard({
    required this.item,
    required this.assets,
    this.bookName,
    required this.onTap,
  });

  final InstallmentSummaryView item;
  final List<Asset> assets;
  final String? bookName;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final inst = item.installment;
    final hideItem = watchIsAssetAmountHidden(ref, inst.assetId);
    final progress = item.progress;
    final categories =
        ref.watch(categoriesProvider(inst.bookId)).value ??
        const <RecordCategory>[];
    final catText = inst.catId == noRef
        ? '账单分期'
        : categoryName(categories, inst.catId);
    final accText = assetName(assets, inst.assetId);
    final ac =
        normalizeCurrency(
          assets.where((a) => a.id == inst.assetId).firstOrNull?.currency,
        ) ??
        baseCurrency;
    final currPrefix = ac == baseCurrency ? '¥' : '$ac ';

    return Card(
      key: Key('installment_card_${inst.id}'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _tonalCardColor(Theme.of(context)),
      shape: _tonalCardShape,
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      inst.name,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: item.isFinished
                          ? theme.colorScheme.tertiaryContainer
                          : theme.colorScheme.primaryContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      item.extra.settledEarly
                          ? '已提前结清'
                          : '${progress.creditedCount}/${progress.periods}期',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: item.isFinished
                            ? theme.colorScheme.onTertiaryContainer
                            : theme.colorScheme.onPrimaryContainer,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                bookName != null
                    ? '$bookName · $catText · $accText'
                    : '$catText · $accText',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 10),
              InstallmentIntProgressBar(
                creditedCount: progress.creditedCount,
                remainingCount: progress.remainingCount,
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      item.isFinished
                          ? '总本金 ${hideItem ? '***' : _formatInstallmentCurrency(currPrefix, inst.principalMinor)}'
                          : '待还 ${hideItem ? '***' : _formatInstallmentCurrency(currPrefix, progress.remainingTotalMinor)}',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (!item.isFinished)
                    Text(
                      '下期: ${formatDate(DateTime.fromMillisecondsSinceEpoch(progress.nextPeriodDateMs))}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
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

String _formatInstallmentCurrency(String prefix, BigInt minor) =>
    minor.isNegative
    ? '-$prefix${formatMinor(minor.abs())}'
    : '$prefix${formatMinor(minor)}';

/// Pure integer-flex progress bar (zero floating-point `double` math).
class InstallmentIntProgressBar extends StatelessWidget {
  const InstallmentIntProgressBar({
    super.key,
    required this.creditedCount,
    required this.remainingCount,
  });

  final int creditedCount;
  final int remainingCount;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final left = creditedCount < 0 ? 0 : creditedCount;
    final right = remainingCount < 0 ? 0 : remainingCount;
    if (left == 0 && right == 0) {
      return const SizedBox(height: 6);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: SizedBox(
        height: 6,
        child: Row(
          children: [
            if (left > 0)
              Expanded(
                flex: left,
                child: ColoredBox(color: scheme.primary),
              ),
            if (right > 0)
              Expanded(
                flex: right,
                child: ColoredBox(color: scheme.surfaceContainerHighest),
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
