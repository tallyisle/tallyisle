import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../deposit/fixed_deposit_page.dart';
import 'savings_page.dart';

/// Multi-tab hub consolidating Savings Plans (`存钱计划`) and Fixed Deposits
/// (`定期存款`) (`docs/modules/savings-plan.md` R1..R7; `docs/modules/fixed-deposit.md` R1..R6).
class SavingsDepositHubPage extends ConsumerStatefulWidget {
  const SavingsDepositHubPage({
    super.key,
    this.initialTab = 0, // 0: 存钱计划, 1: 定期存款
    this.initialDepositAssetId,
    this.onRecordTap,
  });

  final int initialTab;
  final int? initialDepositAssetId;
  final void Function(String recordId)? onRecordTap;

  @override
  ConsumerState<SavingsDepositHubPage> createState() =>
      _SavingsDepositHubPageState();
}

class _SavingsDepositHubPageState extends ConsumerState<SavingsDepositHubPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  final GlobalKey<SavingsBodyViewState> _savingsBodyKey =
      GlobalKey<SavingsBodyViewState>();
  final GlobalKey<FixedDepositBodyViewState> _depositBodyKey =
      GlobalKey<FixedDepositBodyViewState>();
  int _activeTabIndex = 0;
  bool _depositSettling = false;

  @override
  void initState() {
    super.initState();
    _activeTabIndex = widget.initialTab.clamp(0, 1);
    _tabController = TabController(
      length: 2,
      vsync: this,
      initialIndex: _activeTabIndex,
    );
    _tabController.addListener(_handleTabChanged);
  }

  void _handleTabChanged() {
    final next = _tabController.index;
    if (next != _activeTabIndex && mounted) {
      setState(() => _activeTabIndex = next);
    }
  }

  @override
  void didUpdateWidget(covariant SavingsDepositHubPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final tabChanged = oldWidget.initialTab != widget.initialTab;
    final assetChanged =
        oldWidget.initialDepositAssetId != widget.initialDepositAssetId;
    if (tabChanged || (assetChanged && widget.initialDepositAssetId != null)) {
      final next = (assetChanged && widget.initialDepositAssetId != null)
          ? 1
          : widget.initialTab.clamp(0, 1);
      if (_tabController.index != next) {
        _tabController.animateTo(next);
      }
      if (_activeTabIndex != next) {
        _activeTabIndex = next;
      }
    }
  }

  @override
  void dispose() {
    _tabController.removeListener(_handleTabChanged);
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    final tabBar = TabBar(
      controller: _tabController,
      tabs: const [
        Tab(
          key: Key('savings_hub_tab_plans'),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('存钱计划', maxLines: 1, softWrap: false),
          ),
        ),
        Tab(
          key: Key('savings_hub_tab_deposits'),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('定期存款', maxLines: 1, softWrap: false),
          ),
        ),
      ],
    );

    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        key: const Key('savings_deposit_hub_page'),
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('储蓄与定存'),
          actions: buildModalAppBarActions(
            context,
            isModal: isPopupModal,
            actions: [
              if (_activeTabIndex == 1)
                IconButton(
                  key: const Key('deposit_refresh_button'),
                  tooltip: '结算并刷新',
                  onPressed: _depositSettling
                      ? null
                      : () => _depositBodyKey.currentState?.triggerSettle(),
                  icon: const Icon(Icons.refresh),
                ),
              if (isDesktop) ...[
                if (_activeTabIndex == 0)
                  TallySoftButton.icon(
                    key: const Key('add_savings_plan_fab'),
                    compact: true,
                    onPressed: () => _savingsBodyKey.currentState?.openEditor(),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('新建计划'),
                  )
                else
                  TallySoftButton.icon(
                    key: const Key('add_deposit_fab'),
                    compact: true,
                    onPressed: () => _depositBodyKey.currentState?.openCreate(),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('新建定存'),
                  ),
                if (!isPopupModal) const SizedBox(width: 12),
              ],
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
        body: TabBarView(
          controller: _tabController,
          children: [
            SavingsBodyView(key: _savingsBodyKey),
            FixedDepositBodyView(
              key: _depositBodyKey,
              initialAssetId: widget.initialDepositAssetId,
              onRecordTap: widget.onRecordTap,
              onSettlingChanged: (v) {
                if (_depositSettling != v && mounted) {
                  setState(() => _depositSettling = v);
                }
              },
            ),
          ],
        ),
        floatingActionButton: isDesktop
            ? null
            : (_activeTabIndex == 0
                  ? FloatingActionButton.extended(
                      key: const Key('add_savings_plan_fab'),
                      heroTag: 'fab-savings',
                      onPressed: () =>
                          _savingsBodyKey.currentState?.openEditor(),
                      icon: const Icon(Icons.add),
                      label: const Text('新建计划'),
                    )
                  : FloatingActionButton.extended(
                      key: const Key('add_deposit_fab'),
                      heroTag: 'fab-fixed-deposit',
                      onPressed: () =>
                          _depositBodyKey.currentState?.openCreate(),
                      icon: const Icon(Icons.add),
                      label: const Text('新建定存'),
                    )),
      ),
    );
  }
}
