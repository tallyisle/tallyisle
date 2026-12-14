import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart' show currentBookProvider;
import '../../domain/model/codes.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'debt_detail_page.dart';
import 'debt_editor_page.dart';
import 'debt_providers.dart';

/// Dual-tab Debt & Deposit Hub (`借贷与押金`, `docs/modules/debt.md` R1..R6):
/// - Tab 0 (`借贷`): lending & borrowing projects (`isDeposit == false`)
/// - Tab 1 (`押金`): deposits, security deposits & earnest money (`isDeposit == true`)
class DebtPage extends ConsumerStatefulWidget {
  const DebtPage({
    super.key,
    this.initialTab = 0, // 0: 借贷, 1: 押金
  });

  final int initialTab;

  @override
  ConsumerState<DebtPage> createState() => _DebtPageState();
}

class _DebtPageState extends ConsumerState<DebtPage>
    with SingleTickerProviderStateMixin {
  late final TabController _hubTabController;
  int _activeHubTab = 0;

  late PageController _loanPageController;
  int? _loanTargetPage;

  late PageController _depositPageController;
  int? _depositTargetPage;

  static int _pageForStatus(int status) =>
      status == AssetStatus.settled ? 1 : 0;

  static int _statusForPage(int page) =>
      page == 1 ? AssetStatus.settled : AssetStatus.active;

  @override
  void initState() {
    super.initState();
    _activeHubTab = widget.initialTab.clamp(0, 1);
    _hubTabController = TabController(
      length: 2,
      vsync: this,
      initialIndex: _activeHubTab,
    );
    _hubTabController.addListener(_handleHubTabChanged);

    final initialLoanStatus = ref.read(debtStatusTabProvider);
    _loanPageController = PageController(
      initialPage: _pageForStatus(initialLoanStatus),
    );
    final initialDepositStatus = ref.read(depositStatusTabProvider);
    _depositPageController = PageController(
      initialPage: _pageForStatus(initialDepositStatus),
    );
  }

  void _handleHubTabChanged() {
    final next = _hubTabController.index;
    if (next != _activeHubTab && mounted) {
      setState(() => _activeHubTab = next);
    }
  }

  @override
  void didUpdateWidget(covariant DebtPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialTab != widget.initialTab) {
      final next = widget.initialTab.clamp(0, 1);
      if (_hubTabController.index != next) {
        _hubTabController.animateTo(next);
      }
      if (_activeHubTab != next) {
        _activeHubTab = next;
      }
    }
  }

  @override
  void dispose() {
    _hubTabController.removeListener(_handleHubTabChanged);
    _hubTabController.dispose();
    _loanPageController.dispose();
    _depositPageController.dispose();
    super.dispose();
  }

  void _switchHubTab(int nextTab) {
    final clamped = nextTab.clamp(0, 1);
    if (_hubTabController.index != clamped) {
      _hubTabController.animateTo(clamped);
    }
    if (_activeHubTab != clamped && mounted) {
      setState(() => _activeHubTab = clamped);
    }
  }

  void _syncLoanControllerToStatus(int nextStatus) {
    final targetPage = _pageForStatus(nextStatus);
    if (!_loanPageController.hasClients) {
      if (_loanPageController.initialPage != targetPage) {
        _loanPageController.dispose();
        _loanPageController = PageController(initialPage: targetPage);
      }
      return;
    }
    if (_loanPageController.page?.round() != targetPage) {
      _loanTargetPage = targetPage;
      unawaited(
        _loanPageController
            .animateToPage(
              targetPage,
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
            )
            .whenComplete(() {
              if (_loanTargetPage == targetPage) _loanTargetPage = null;
            }),
      );
    }
  }

  void _syncDepositControllerToStatus(int nextStatus) {
    final targetPage = _pageForStatus(nextStatus);
    if (!_depositPageController.hasClients) {
      if (_depositPageController.initialPage != targetPage) {
        _depositPageController.dispose();
        _depositPageController = PageController(initialPage: targetPage);
      }
      return;
    }
    if (_depositPageController.page?.round() != targetPage) {
      _depositTargetPage = targetPage;
      unawaited(
        _depositPageController
            .animateToPage(
              targetPage,
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
            )
            .whenComplete(() {
              if (_depositTargetPage == targetPage) _depositTargetPage = null;
            }),
      );
    }
  }

  void _onLoanPageChanged(int page) {
    if (_loanTargetPage != null && page != _loanTargetPage) return;
    _loanTargetPage = null;
    final nextStatus = _statusForPage(page);
    if (ref.read(debtStatusTabProvider) != nextStatus) {
      ref.read(debtStatusTabProvider.notifier).select(nextStatus);
    }
  }

  void _onDepositPageChanged(int page) {
    if (_depositTargetPage != null && page != _depositTargetPage) return;
    _depositTargetPage = null;
    final nextStatus = _statusForPage(page);
    if (ref.read(depositStatusTabProvider) != nextStatus) {
      ref.read(depositStatusTabProvider.notifier).select(nextStatus);
    }
  }

  Future<void> _openCreateEditor() async {
    final initialIsDeposit = _activeHubTab == 1;
    bool? savedAsDeposit;
    await pushDesktopModalOrMaterialRoute<bool>(
      context,
      child: DebtEditorPage(
        initialIsDeposit: initialIsDeposit,
        onSavedWithDepositFlag: (isDep) => savedAsDeposit = isDep,
      ),
    );
    if (!mounted || savedAsDeposit == null) return;
    _switchHubTab(savedAsDeposit! ? 1 : 0);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(debtStatusTabProvider, (_, next) {
      _syncLoanControllerToStatus(next);
    });
    ref.listen<int>(depositStatusTabProvider, (_, next) {
      _syncDepositControllerToStatus(next);
    });

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final allBooks = ref.watch(debtAllBooksScopeProvider);
    final currentBookName =
        ref.watch(currentBookProvider).value?.name ?? '当前账本';
    final selectedLoanStatus = ref.watch(debtStatusTabProvider);
    final selectedDepositStatus = ref.watch(depositStatusTabProvider);
    final viewAsync = ref.watch(debtListViewProvider);

    final isPopupModal = isCenteredModalPopupRoute(context);
    final hideGlobal = watchHideAssetMoney(ref);
    final displayPrefs = watchAssetListDisplayPrefs(ref);
    final addLabel = _activeHubTab == 1 ? '新建押金' : '新建借贷';

    final tabBar = TabBar(
      controller: _hubTabController,
      tabs: const [
        Tab(
          key: Key('debt_hub_tab_loans'),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('借贷', maxLines: 1, softWrap: false),
          ),
        ),
        Tab(
          key: Key('debt_hub_tab_deposits'),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('押金', maxLines: 1, softWrap: false),
          ),
        ),
      ],
    );

    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        key: const Key('debt_page'),
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('借贷与押金'),
          actions: buildModalAppBarActions(
            context,
            isModal: isPopupModal,
            actions: [
              Center(
                child: Padding(
                  padding: EdgeInsets.only(
                    right: isDesktop ? 8 : (isPopupModal ? 0 : 12),
                  ),
                  child: TallyTopBarPill(
                    key: const Key('debt_scope_toggle'),
                    label: allBooks ? '全部账本' : currentBookName,
                    highlighted: allBooks,
                    onTap: () =>
                        ref.read(debtAllBooksScopeProvider.notifier).toggle(),
                  ),
                ),
              ),
              if (isDesktop)
                Padding(
                  padding: EdgeInsets.only(right: isPopupModal ? 0 : 12),
                  child: TallySoftButton.icon(
                    key: const Key('add_debt_button'),
                    compact: true,
                    onPressed: _openCreateEditor,
                    icon: const Icon(Icons.add, size: 18),
                    label: Text(addLabel),
                  ),
                ),
            ],
          ),
          bottom: isDesktop
              ? PreferredSize(
                  preferredSize: tabBar.preferredSize,
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 800),
                      child: tabBar,
                    ),
                  ),
                )
              : tabBar,
        ),
        body: asyncBody(viewAsync, (view) {
          final activeLoanTab = selectedLoanStatus == AssetStatus.settled
              ? AssetStatus.settled
              : AssetStatus.active;
          final wantLoanPage = _pageForStatus(activeLoanTab);
          if (!_loanPageController.hasClients &&
              _loanPageController.initialPage != wantLoanPage) {
            _loanPageController.dispose();
            _loanPageController = PageController(initialPage: wantLoanPage);
          }

          final activeDepositTab = selectedDepositStatus == AssetStatus.settled
              ? AssetStatus.settled
              : AssetStatus.active;
          final wantDepositPage = _pageForStatus(activeDepositTab);
          if (!_depositPageController.hasClients &&
              _depositPageController.initialPage != wantDepositPage) {
            _depositPageController.dispose();
            _depositPageController = PageController(
              initialPage: wantDepositPage,
            );
          }

          final hideLoanSummary =
              hideGlobal ||
              displayPrefs.hideOverviewHeader ||
              view.activeItems.any(
                (i) => displayPrefs.hiddenAmountAssetIds.contains(i.debt.id),
              );
          final hideDepositSummary =
              hideGlobal ||
              displayPrefs.hideOverviewHeader ||
              view.activeDeposits.any(
                (i) => displayPrefs.hiddenAmountAssetIds.contains(i.debt.id),
              ) ||
              view.settledDeposits.any(
                (i) => displayPrefs.hiddenAmountAssetIds.contains(i.debt.id),
              );

          Widget buildSectionPane({
            required Card summaryCard,
            required Key stateTabsKey,
            required Key activeTabKey,
            required Key settledTabKey,
            required int activeStatus,
            required ValueChanged<int> onStatusSelected,
            required Key pageViewKey,
            required PageController pageController,
            required ValueChanged<int> onPageChanged,
            required List<DebtListItem> activeList,
            required List<DebtListItem> settledList,
            required bool isDepositPane,
          }) {
            final pane = Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      summaryCard,
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<int>(
                          key: stateTabsKey,
                          showSelectedIcon: false,
                          style: isDesktop
                              ? const ButtonStyle(
                                  padding: WidgetStatePropertyAll(
                                    EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 6,
                                    ),
                                  ),
                                )
                              : const ButtonStyle(
                                  visualDensity: VisualDensity.compact,
                                  padding: WidgetStatePropertyAll(
                                    EdgeInsets.symmetric(horizontal: 10),
                                  ),
                                ),
                          segments: [
                            ButtonSegment<int>(
                              value: AssetStatus.active,
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  '进行中 (${activeList.length})',
                                  key: activeTabKey,
                                  maxLines: 1,
                                  softWrap: false,
                                ),
                              ),
                            ),
                            ButtonSegment<int>(
                              value: AssetStatus.settled,
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  '已结清 (${settledList.length})',
                                  key: settledTabKey,
                                  maxLines: 1,
                                  softWrap: false,
                                ),
                              ),
                            ),
                          ],
                          selected: {activeStatus},
                          onSelectionChanged: (selection) =>
                              onStatusSelected(selection.first),
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: PageView(
                    key: pageViewKey,
                    controller: pageController,
                    onPageChanged: onPageChanged,
                    children: [
                      _DebtTabList(
                        items: activeList,
                        isSettledTab: false,
                        isDepositPane: isDepositPane,
                        isDesktop: isDesktop,
                      ),
                      _DebtTabList(
                        items: settledList,
                        isSettledTab: true,
                        isDepositPane: isDepositPane,
                        isDesktop: isDesktop,
                      ),
                    ],
                  ),
                ),
              ],
            );

            return Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: isDesktop ? 800 : double.infinity,
                ),
                child: pane,
              ),
            );
          }

          final loanSummaryCard = Card(
            key: const Key('debt_summary_card'),
            elevation: 0,
            surfaceTintColor: Colors.transparent,
            clipBehavior: Clip.antiAlias,
            color: _tonalCardColor(Theme.of(context)),
            shape: _tonalCardShape,
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
              child: Row(
                children: [
                  Expanded(
                    child: _SummaryCell(
                      label: '借出应收',
                      value: hideLoanSummary
                          ? '***'
                          : formatMinor(view.summary.totalReceivableMinor),
                      valueKey: const Key('debt_total_receivable'),
                    ),
                  ),
                  Expanded(
                    child: _SummaryCell(
                      label: '借入应付',
                      value: hideLoanSummary
                          ? '***'
                          : formatMinor(view.summary.totalPayableMinor),
                      valueKey: const Key('debt_total_payable'),
                    ),
                  ),
                  Expanded(
                    child: _SummaryCell(
                      label: '净债权',
                      value: hideLoanSummary
                          ? '***'
                          : formatMinor(view.summary.netReceivableMinor),
                      valueKey: const Key('debt_net_receivable'),
                    ),
                  ),
                ],
              ),
            ),
          );

          final depositSummaryCard = Card(
            key: const Key('deposit_summary_card'),
            elevation: 0,
            surfaceTintColor: Colors.transparent,
            clipBehavior: Clip.antiAlias,
            color: _tonalCardColor(Theme.of(context)),
            shape: _tonalCardShape,
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
              child: Row(
                children: [
                  Expanded(
                    child: _SummaryCell(
                      label: '待退押金',
                      value: hideDepositSummary
                          ? '***'
                          : formatMinor(view.depositSummary.pendingRefundMinor),
                      valueKey: const Key('deposit_total_pending'),
                    ),
                  ),
                  Expanded(
                    child: _SummaryCell(
                      label: '已退金额',
                      value: hideDepositSummary
                          ? '***'
                          : formatMinor(view.depositSummary.refundedMinor),
                      valueKey: const Key('deposit_total_refunded'),
                    ),
                  ),
                  Expanded(
                    child: _SummaryCell(
                      label: '已转支出',
                      value: hideDepositSummary
                          ? '***'
                          : formatMinor(
                              view.depositSummary.convertedExpenseMinor,
                            ),
                      valueKey: const Key('deposit_total_converted'),
                    ),
                  ),
                ],
              ),
            ),
          );

          return TabBarView(
            controller: _hubTabController,
            children: [
              buildSectionPane(
                summaryCard: loanSummaryCard,
                stateTabsKey: const Key('debt_state_tabs'),
                activeTabKey: const Key('debt_tab_active'),
                settledTabKey: const Key('debt_tab_settled'),
                activeStatus: activeLoanTab,
                onStatusSelected: (s) =>
                    ref.read(debtStatusTabProvider.notifier).select(s),
                pageViewKey: const Key('debt_page_view'),
                pageController: _loanPageController,
                onPageChanged: _onLoanPageChanged,
                activeList: view.activeItems,
                settledList: view.settledItems,
                isDepositPane: false,
              ),
              buildSectionPane(
                summaryCard: depositSummaryCard,
                stateTabsKey: const Key('deposit_state_tabs'),
                activeTabKey: const Key('deposit_tab_active'),
                settledTabKey: const Key('deposit_tab_settled'),
                activeStatus: activeDepositTab,
                onStatusSelected: (s) =>
                    ref.read(depositStatusTabProvider.notifier).select(s),
                pageViewKey: const Key('deposit_page_view'),
                pageController: _depositPageController,
                onPageChanged: _onDepositPageChanged,
                activeList: view.activeDeposits,
                settledList: view.settledDeposits,
                isDepositPane: true,
              ),
            ],
          );
        }),
        floatingActionButton: isDesktop
            ? null
            : FloatingActionButton.extended(
                key: const Key('add_debt_button'),
                heroTag: 'fab-debt',
                onPressed: _openCreateEditor,
                icon: const Icon(Icons.add),
                label: Text(addLabel),
              ),
      ),
    );
  }
}

class _DebtTabList extends StatelessWidget {
  const _DebtTabList({
    required this.items,
    required this.isSettledTab,
    required this.isDepositPane,
    required this.isDesktop,
  });

  final List<DebtListItem> items;
  final bool isSettledTab;
  final bool isDepositPane;
  final bool isDesktop;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) {
      return ListView(
        padding: EdgeInsets.fromLTRB(16, 0, 16, isDesktop ? 24 : 88),
        children: [
          if (isDepositPane)
            if (isSettledTab)
              const TallyEmptyState(
                icon: Icons.task_alt_rounded,
                title: '暂无已结清的押金项目',
              )
            else
              const TallyEmptyState(
                icon: Icons.shield_outlined,
                title: '暂无进行中的押金项目',
                subtitle: '日常交纳的租房、酒店押金或购物定金，可在此跟踪退回与转支出进度',
              )
          else if (isSettledTab)
            const TallyEmptyState(
              icon: Icons.task_alt_rounded,
              title: '暂无已结清的借贷项目',
            )
          else
            const TallyEmptyState(
              icon: Icons.swap_horiz_rounded,
              title: '暂无进行中的借贷项目',
              subtitle: '借出周转或日常借入后，可在此跟踪本息与收还款进度',
            ),
        ],
      );
    }

    return ListView.builder(
      padding: EdgeInsets.fromLTRB(16, 0, 16, isDesktop ? 24 : 88),
      itemCount: items.length,
      itemBuilder: (context, index) => _DebtItemCard(item: items[index]),
    );
  }
}

class _SummaryCell extends StatelessWidget {
  const _SummaryCell({
    required this.label,
    required this.value,
    required this.valueKey,
  });

  final String label;
  final String value;
  final Key valueKey;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Column(
        children: [
          Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              value,
              key: valueKey,
              maxLines: 1,
              softWrap: false,
              style: theme.textTheme.titleMedium,
            ),
          ),
        ],
      ),
    );
  }
}

class _DebtItemCard extends ConsumerWidget {
  const _DebtItemCard({required this.item});

  final DebtListItem item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final debt = item.debt;
    final hideDebt = watchIsAssetAmountHidden(ref, debt.id);
    final isBorrow = debt.subType == AssetType.debtBorrow;
    final isDeposit = !isBorrow && item.loanInfo.isDeposit;
    final dueText = item.loanInfo.endDate != noRef && item.loanInfo.endDate > 0
        ? '${isDeposit ? '预计退回' : '到期'} ${formatDate(DateTime.fromMillisecondsSinceEpoch(item.loanInfo.endDate))}'
        : null;

    return Card(
      key: Key('debt_item_${debt.id}'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: _tonalCardColor(Theme.of(context)),
      shape: _tonalCardShape,
      margin: const EdgeInsets.symmetric(vertical: 6),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () async {
          await pushDesktopModalOrMaterialRoute<bool>(
            context,
            child: DebtDetailPage(debtId: debt.id),
          );
        },
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    isDeposit
                        ? Icons.shield_outlined
                        : (isBorrow ? Icons.call_received : Icons.call_made),
                    size: 18,
                    color: isBorrow
                        ? colorScheme.tertiary
                        : colorScheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Row(
                      children: [
                        Flexible(
                          child: Text(
                            debt.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium,
                          ),
                        ),
                        if (isDeposit) ...[
                          const SizedBox(width: 6),
                          Container(
                            key: Key('debt_deposit_badge_${debt.id}'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: colorScheme.secondaryContainer,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              '押金',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: colorScheme.onSecondaryContainer,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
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
                        hideDebt
                            ? '***'
                            : formatMinor(item.remainingPrincipalMinor),
                        key: Key('debt_item_balance_${debt.id}'),
                        maxLines: 1,
                        softWrap: false,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      [
                        if (isDeposit) ...[
                          '累计交纳 ${hideDebt ? '***' : formatMinor(item.totalPrincipalMinor)}',
                          if (!hideDebt &&
                              item.convertedExpenseMinor > BigInt.zero)
                            '已转支出 ${formatMinor(item.convertedExpenseMinor)}',
                        ] else ...[
                          isBorrow ? '借入' : '借出',
                          '总额 ${hideDebt ? '***' : formatMinor(item.totalPrincipalMinor)}',
                        ],
                        if (debt.currency != null) debt.currency!,
                        if (!item.countedInNetWorth) '不计入资产',
                        ?dueText,
                      ].join(' · '),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${isDeposit ? '退回' : '进度'} ${hideDebt ? '***' : item.progressLabel}',
                    key: Key('debt_item_progress_${debt.id}'),
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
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
