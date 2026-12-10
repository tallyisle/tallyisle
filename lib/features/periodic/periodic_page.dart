import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../data/periodic/periodic_service.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/app_settings_rules.dart';
import '../../domain/rules/periodic_records.dart';
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../backup/backup_providers.dart' show initialStartupSyncPendingProvider;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../records/record_detail_page.dart';
import '../records/record_labels.dart';
import 'periodic_editor_page.dart';
import 'periodic_providers.dart';

const _uuid = Uuid();

/// Compact borderless `16dp` tonal strip summarizing newly caught-up periodic
/// bills during the current session (`docs/modules/periodic-records.md`).
class PeriodicCatchUpSummaryBanner extends StatelessWidget {
  const PeriodicCatchUpSummaryBanner({
    super.key = const Key('periodic_catchup_summary_banner'),
    required this.count,
    required this.onTap,
    required this.onDismiss,
    this.padding = const EdgeInsets.fromLTRB(16, 8, 16, 2),
  });

  final int count;
  final VoidCallback onTap;
  final VoidCallback onDismiss;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    if (count <= 0) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: padding,
      child: Material(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(kTallyCardRadius),
        clipBehavior: Clip.antiAlias,
        child: Row(
          children: [
            Expanded(
              child: InkWell(
                key: const Key('periodic_catchup_banner_action'),
                onTap: onTap,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 4, 10),
                  child: Row(
                    children: [
                      Icon(
                        Icons.autorenew_rounded,
                        size: 18,
                        color: scheme.onSecondaryContainer,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '已自动补记 $count 笔到期周期账单',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSecondaryContainer,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            IconButton(
              key: const Key('periodic_catchup_banner_dismiss'),
              tooltip: '关闭提示',
              onPressed: onDismiss,
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.all(6),
              constraints: const BoxConstraints.tightFor(width: 34, height: 34),
              style: const ButtonStyle(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              icon: Icon(
                Icons.close_rounded,
                size: 18,
                color: scheme.onSecondaryContainer,
              ),
            ),
            const SizedBox(width: 6),
          ],
        ),
      ),
    );
  }
}

/// Management page for periodic bookkeeping rules across 3 state tabs (docs/modules/periodic-records.md R1..R5).
class PeriodicPage extends ConsumerStatefulWidget {
  const PeriodicPage({super.key, this.onRecordTap});

  final void Function(String recordId)? onRecordTap;

  @override
  ConsumerState<PeriodicPage> createState() => _PeriodicPageState();
}

class _PeriodicPageState extends ConsumerState<PeriodicPage> {
  static const List<int> _tabs = <int>[
    PeriodState.active,
    PeriodState.ended,
    PeriodState.paused,
  ];

  final _commandIds = CommandIds();
  CatchUpResult? _lastCatchUp;
  late PageController _pageController;
  int? _targetPage;

  static int _pageForTab(int tab) => switch (tab) {
    PeriodState.ended => 1,
    PeriodState.paused => 2,
    _ => 0,
  };

  @override
  void initState() {
    super.initState();
    _pageController = PageController(
      initialPage: _pageForTab(ref.read(periodicTabProvider)),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ref.read(initialStartupSyncPendingProvider)) return;
      _triggerCatchUp(force: true, recordNotice: true);
    });
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _syncControllerToTab(int nextTab) {
    final targetPage = _pageForTab(nextTab);
    if (!_pageController.hasClients) {
      if (_pageController.initialPage != targetPage) {
        _pageController.dispose();
        _pageController = PageController(initialPage: targetPage);
      }
      return;
    }
    if (_pageController.page?.round() != targetPage) {
      _targetPage = targetPage;
      unawaited(
        _pageController
            .animateToPage(
              targetPage,
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
            )
            .whenComplete(() {
              if (_targetPage == targetPage) _targetPage = null;
            }),
      );
    }
  }

  void _onPageChanged(int page) {
    if (_targetPage != null && page != _targetPage) return;
    _targetPage = null;
    final nextTab = _tabs[page];
    if (ref.read(periodicTabProvider) != nextTab) {
      ref.read(periodicTabProvider.notifier).select(nextTab);
    }
  }

  Future<void> _triggerCatchUp({
    required bool force,
    bool notify = false,
    bool recordNotice = false,
  }) async {
    try {
      final service = await ref.read(periodicServiceProvider.future);
      final result = await service.runCatchUp(force: force);
      if (result.generatedCount > 0) {
        await syncDesktopWidgetsBestEffort(ref);
      }
      if (!mounted) return;
      if (recordNotice && result.generatedCount > 0) {
        final settings =
            ref.read(appSettingsProvider).value ??
            await (await ref.read(
              appSettingsServiceProvider.future,
            )).getSettings();
        if (!mounted) return;
        if (settings.showPeriodicCatchUpBanner) {
          ref
              .read(periodicCatchUpNoticeProvider.notifier)
              .recordAutoCatchUp(result.generatedCount);
        }
      } else if (notify) {
        ref.read(periodicCatchUpNoticeProvider.notifier).dismiss();
      }
      if (!result.throttled) {
        setState(() => _lastCatchUp = result);
      }
      if (notify && mounted) {
        final message = result.generatedCount > 0
            ? '已自动补记 ${result.generatedCount} 笔到期周期账单'
            : (result.skippedCount > 0
                  ? '有 ${result.skippedCount} 条到期规则因账户或汇率不可用已跳过'
                  : '暂无需要补记的到期账单');
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
    } catch (e) {
      if (notify && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('补记失败: ${safeMessage(e)}')));
      }
    }
  }

  void _showPeriodicSettingsSheet(BuildContext context) {
    final pageContext = context;
    showTallyAdaptiveSheetOrDialog<void>(
      context: context,
      maxDialogWidth: 440,
      builder: (_) => Consumer(
        builder: (sheetCtx, ref, _) {
          final settingsAsync = ref.watch(appSettingsProvider);
          final settings = settingsAsync.value ?? AppSettings.defaults;
          return TallyModalScaffold(
            title: '周期记账设置',
            body: TallySettingsCard(
              children: [
                TallySwitchRow(
                  switchKey: const Key(
                    'setting_show_periodic_catchup_banner_switch',
                  ),
                  title: '自动补记后展示汇总提示',
                  subtitle: '在明细页顶部轻提示本次自动入账笔数',
                  value: settings.showPeriodicCatchUpBanner,
                  onChanged: !settingsAsync.hasValue
                      ? null
                      : (val) async {
                          try {
                            final svc = await ref.read(
                              appSettingsServiceProvider.future,
                            );
                            await svc.saveSettings(
                              commandId: _commandIds.forPayload([
                                'periodic-catchup-banner',
                                val,
                                _uuid.v4(),
                              ]),
                              settings: settings.copyWith(
                                showPeriodicCatchUpBanner: val,
                              ),
                            );
                            if (!val) {
                              ref
                                  .read(periodicCatchUpNoticeProvider.notifier)
                                  .dismiss();
                            }
                          } catch (e) {
                            if (pageContext.mounted) {
                              ScaffoldMessenger.of(pageContext).showSnackBar(
                                SnackBar(content: Text(safeMessage(e))),
                              );
                            }
                          }
                        },
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _openEditor({int? periodId}) async {
    final savedId = await pushDesktopModalOrMaterialRoute<int>(
      context,
      child: PeriodicEditorPage(periodId: periodId),
    );
    if (savedId != null && mounted) {
      await _triggerCatchUp(force: true);
    }
  }

  void _openHistory(int periodId) {
    unawaited(
      pushDesktopModalOrMaterialRoute<void>(
        context,
        child: PeriodicHistoryPage(
          periodId: periodId,
          onRecordTap: widget.onRecordTap,
        ),
      ),
    );
  }

  Future<void> _handleRuleAction(String action, RecordPeriod rule) async {
    switch (action) {
      case 'history':
        _openHistory(rule.id);
      case 'edit':
        await _openEditor(periodId: rule.id);
      case 'pause':
        try {
          final service = await ref.read(periodicServiceProvider.future);
          await service.pausePeriod(
            commandId: _commandIds.forPayload(['pause', rule.id, _uuid.v4()]),
            periodId: rule.id,
          );
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
          }
        }
      case 'resume':
        try {
          final service = await ref.read(periodicServiceProvider.future);
          await service.resumePeriod(
            commandId: _commandIds.forPayload(['resume', rule.id, _uuid.v4()]),
            periodId: rule.id,
          );
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
          }
        }
      case 'delete':
        final confirmed = await confirm(
          context,
          title: '删除周期记账',
          message: '确认删除该周期记账规则？已生成的历史账单和账户余额将完整保留。',
          ok: '删除',
        );
        if (!confirmed || !mounted) return;
        try {
          final service = await ref.read(periodicServiceProvider.future);
          await service.deletePeriod(
            commandId: _commandIds.forPayload(['delete', rule.id, _uuid.v4()]),
            periodId: rule.id,
          );
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
          }
        }
    }
  }

  String? _accountIssue(RecordPeriod rule, List<Asset> assets) {
    Asset? findAsset(int id) => assets.where((a) => a.id == id).firstOrNull;

    if (rule.recordType == RecordType.transfer) {
      final from = findAsset(rule.assetId);
      final to = findAsset(rule.assetId2);
      if (from == null || to == null) return '关联账户已删除，暂停补记';
      if (from.status != AssetStatus.active ||
          to.status != AssetStatus.active) {
        return '关联账户已隐藏或归档，暂停补记';
      }
      return null;
    }
    if (rule.assetId != noRef) {
      final a = findAsset(rule.assetId);
      if (a == null) return '关联账户已删除，暂停补记';
      if (a.status != AssetStatus.active) return '关联账户已隐藏或归档，暂停补记';
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(periodicTabProvider, (_, next) {
      _syncControllerToTab(next);
    });

    final selectedTab = ref.watch(periodicTabProvider);
    final countsAsync = ref.watch(periodicStateCountsProvider);
    final allCategories =
        ref.watch(periodicAllCategoriesProvider).value ??
        const <RecordCategory>[];
    final allAssets = ref.watch(assetsProvider).value ?? const <Asset>[];
    final books = ref.watch(booksProvider).value ?? const <AccountBook>[];

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final counts = countsAsync.value;
    final skippedCount = _lastCatchUp?.skippedCount ?? 0;
    final appSettings =
        ref.watch(appSettingsProvider).value ?? AppSettings.defaults;
    final catchUpNoticeCount = ref.watch(periodicCatchUpNoticeProvider);
    final showCatchUpBanner =
        catchUpNoticeCount > 0 && appSettings.showPeriodicCatchUpBanner;

    final activeTab = switch (selectedTab) {
      PeriodState.ended => PeriodState.ended,
      PeriodState.paused => PeriodState.paused,
      _ => PeriodState.active,
    };
    final wantPage = _pageForTab(activeTab);
    if (!_pageController.hasClients &&
        _pageController.initialPage != wantPage) {
      _pageController.dispose();
      _pageController = PageController(initialPage: wantPage);
    }

    Widget buildTabPage(int tabState) {
      final rulesAsync = ref.watch(periodicRulesByStateProvider(tabState));
      return rulesAsync.when(
        loading: () => const Loading(),
        error: (e, _) => ErrorView(e),
        data: (rules) {
          if (rules.isEmpty) {
            final (emptyIcon, emptyTitle, emptySubtitle) = switch (tabState) {
              PeriodState.active => (
                Icons.autorenew_rounded,
                '暂无进行中的周期记账',
                '房租、订阅会员或固定工资可设为周期自动入账',
              ),
              PeriodState.ended => (Icons.task_alt_rounded, '暂无已结束的周期记账', null),
              PeriodState.paused => (
                Icons.pause_circle_outline_rounded,
                '暂无已停用的周期记账',
                null,
              ),
              _ => (Icons.autorenew_rounded, '暂无周期记账', null),
            };
            return RefreshIndicator(
              onRefresh: () => _triggerCatchUp(force: true),
              child: ListView(
                children: [
                  const SizedBox(height: 56),
                  TallyEmptyState(
                    icon: emptyIcon,
                    title: emptyTitle,
                    subtitle: emptySubtitle,
                  ),
                ],
              ),
            );
          }

          return RefreshIndicator(
            onRefresh: () => _triggerCatchUp(force: true),
            child: ListView.builder(
              padding: EdgeInsets.only(top: 4, bottom: isDesktop ? 24 : 88),
              itemCount: rules.length,
              itemBuilder: (context, index) {
                final rule = rules[index];
                return _buildRuleCard(
                  context,
                  rule: rule,
                  categories: allCategories,
                  assets: allAssets,
                  books: books,
                );
              },
            ),
          );
        },
      );
    }

    final bodyContent = Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: SizedBox(
            width: double.infinity,
            child: SegmentedButton<int>(
              key: const Key('periodic_state_tabs'),
              showSelectedIcon: false,
              style: isDesktop
                  ? const ButtonStyle(
                      padding: WidgetStatePropertyAll(
                        EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      ),
                    )
                  : const ButtonStyle(
                      visualDensity: VisualDensity.compact,
                      padding: WidgetStatePropertyAll(
                        EdgeInsets.symmetric(horizontal: 8),
                      ),
                    ),
              segments: [
                ButtonSegment<int>(
                  value: PeriodState.active,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      counts == null ? '进行中' : '进行中 (${counts.active})',
                      key: const Key('periodic_tab_0'),
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
                ButtonSegment<int>(
                  value: PeriodState.ended,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      counts == null ? '已结束' : '已结束 (${counts.ended})',
                      key: const Key('periodic_tab_1'),
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
                ButtonSegment<int>(
                  value: PeriodState.paused,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      counts == null ? '已停用' : '已停用 (${counts.paused})',
                      key: const Key('periodic_tab_2'),
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
              ],
              selected: {activeTab},
              onSelectionChanged: (selection) {
                ref.read(periodicTabProvider.notifier).select(selection.first);
              },
            ),
          ),
        ),
        if (showCatchUpBanner)
          PeriodicCatchUpSummaryBanner(
            count: catchUpNoticeCount,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            onTap: () {
              ref.read(periodicCatchUpNoticeProvider.notifier).dismiss();
            },
            onDismiss: () {
              ref.read(periodicCatchUpNoticeProvider.notifier).dismiss();
            },
          ),
        if (skippedCount > 0)
          Container(
            key: const Key('periodic_skipped_banner'),
            width: double.infinity,
            margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: Colors.amber.withValues(alpha: isDark ? 0.16 : 0.16),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: isDark ? Colors.amber.shade300 : Colors.amber,
              ),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  color: isDark
                      ? Colors.amber.shade300
                      : Colors.orange.shade800,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '有 $skippedCount 条到期周期规则因关联账户不可用或外币汇率缺失已跳过自动入账。',
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
              ],
            ),
          ),
        Expanded(
          child: PageView(
            key: const Key('periodic_page_view'),
            controller: _pageController,
            onPageChanged: _onPageChanged,
            children: [for (final tabState in _tabs) buildTabPage(tabState)],
          ),
        ),
      ],
    );

    return Scaffold(
      key: const Key('periodic_page'),
      appBar: AppBar(
        title: const Text('周期记账'),
        actions: [
          IconButton(
            key: const Key('periodic_catchup_button'),
            tooltip: '立即检查补记',
            onPressed: () => _triggerCatchUp(force: true, notify: true),
            icon: const Icon(Icons.sync),
          ),
          TallyAppBarIconButton(
            key: const Key('periodic_display_settings_button'),
            tooltip: '周期记账设置',
            icon: const Icon(Icons.tune_rounded),
            onPressed: () => _showPeriodicSettingsSheet(context),
          ),
          if (isDesktop)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Tooltip(
                message: '新建周期记账',
                child: TallySoftButton.icon(
                  key: const Key('add_periodic_button'),
                  compact: true,
                  onPressed: () => _openEditor(),
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('新建周期'),
                ),
              ),
            )
          else
            const SizedBox(width: kTallyAppBarActionsTrailingGap),
        ],
      ),
      floatingActionButton: isDesktop
          ? null
          : FloatingActionButton.extended(
              key: const Key('add_periodic_button'),
              heroTag: 'fab-periodic',
              onPressed: () => _openEditor(),
              icon: const Icon(Icons.add),
              label: const Text('新建周期'),
            ),
      body: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: isDesktop ? 800 : double.infinity,
          ),
          child: bodyContent,
        ),
      ),
    );
  }

  Widget _buildRuleCard(
    BuildContext context, {
    required RecordPeriod rule,
    required List<RecordCategory> categories,
    required List<Asset> assets,
    required List<AccountBook> books,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final String title;
    final String accountSummary;
    final String amountText;
    final Color? amountColor;

    if (rule.recordType == RecordType.transfer) {
      title = '转账';
      accountSummary =
          '${assetName(assets, rule.assetId)} → ${assetName(assets, rule.assetId2)}';
      amountText = '¥${formatMinor(rule.moneyMinor)}';
      amountColor = null;
    } else if (rule.recordType == RecordType.income) {
      title = categoryName(categories, rule.catId);
      accountSummary = assetName(assets, rule.assetId);
      amountText = '+¥${formatMinor(rule.moneyMinor)}';
      amountColor = isDark ? Colors.green.shade300 : Colors.green[700];
    } else {
      title = categoryName(categories, rule.catId);
      accountSummary = assetName(assets, rule.assetId);
      amountText = '-¥${formatMinor(rule.moneyMinor)}';
      amountColor = isDark ? Colors.red.shade300 : Colors.red[700];
    }

    final cycleText = formatPeriodCycleSummary(
      periodType: rule.periodType,
      periodTypeDateJson: rule.periodTypeDate,
      frequency: rule.frequency,
    );
    final endText = formatPeriodEndSummary(rule.periodEndDate);
    final spec = scheduleSpecOf(rule);
    final nextDue = rule.state == PeriodState.active
        ? computeNextDueDate(spec)
        : null;
    final bookName = books.where((b) => b.id == rule.bookId).firstOrNull?.name;
    final issue = _accountIssue(rule, assets);

    final cardTheme = Theme.of(context);
    final cardScheme = cardTheme.colorScheme;
    return Card(
      key: Key('periodic_card_${rule.id}'),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: cardTheme.brightness == Brightness.dark
          ? cardScheme.surfaceContainerLow
          : Color.lerp(
              cardScheme.surfaceContainerLow,
              cardScheme.surfaceContainer,
              0.55,
            )!,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => _openHistory(rule.id),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 16,
                            ),
                          ),
                        ),
                        Text(
                          amountText,
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                            color: amountColor,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      [
                        accountSummary,
                        if (rule.feeMinor > BigInt.zero)
                          '手续费 ¥${formatMinor(rule.feeMinor)}',
                        if (bookName != null) bookName,
                        if (rule.remark.isNotEmpty) rule.remark,
                      ].join(' · '),
                      style: TextStyle(
                        fontSize: 13,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        Text(
                          '$cycleText · $endText · 已记 ${rule.periodAddTimes} 次',
                          style: const TextStyle(fontSize: 12),
                        ),
                        if (nextDue != null)
                          Text(
                            '下次: ${nextDue.formatIso()}',
                            style: TextStyle(
                              fontSize: 12,
                              color: Theme.of(context).colorScheme.primary,
                            ),
                          ),
                      ],
                    ),
                    if (issue != null) ...[
                      const SizedBox(height: 6),
                      Text(
                        issue,
                        key: Key('periodic_issue_${rule.id}'),
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              PopupMenuButton<String>(
                key: Key('periodic_menu_${rule.id}'),
                onSelected: (action) => _handleRuleAction(action, rule),
                itemBuilder: (context) => [
                  const PopupMenuItem(value: 'history', child: Text('查看历史账单')),
                  const PopupMenuItem(value: 'edit', child: Text('编辑')),
                  if (rule.state == PeriodState.active)
                    const PopupMenuItem(value: 'pause', child: Text('停用')),
                  if (rule.state == PeriodState.paused)
                    const PopupMenuItem(value: 'resume', child: Text('设为进行中')),
                  const PopupMenuItem(value: 'delete', child: Text('删除')),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Generated bill history drilldown page for a periodic rule (`record.period_id`).
class PeriodicHistoryPage extends ConsumerWidget {
  const PeriodicHistoryPage({
    super.key,
    required this.periodId,
    this.onRecordTap,
  });

  final int periodId;
  final void Function(String recordId)? onRecordTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final ruleAsync = ref.watch(periodicRuleProvider(periodId));
    final historyAsync = ref.watch(periodicHistoryProvider(periodId));
    final categories =
        ref.watch(periodicAllCategoriesProvider).value ??
        const <RecordCategory>[];
    final assets = ref.watch(assetsProvider).value ?? const <Asset>[];

    final isPopupModal = isCenteredModalPopupRoute(context);
    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        key: const Key('periodic_history_page'),
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('周期历史账单'),
          actions: buildModalAppBarActions(context, isModal: isPopupModal),
        ),
        body: historyAsync.when(
          loading: () => const Loading(),
          error: (e, _) => ErrorView(e),
          data: (records) {
            final rule = ruleAsync.value;
            final theme = Theme.of(context);
            final scheme = theme.colorScheme;
            final isDark = theme.brightness == Brightness.dark;
            final cardColor = isDark
                ? scheme.surfaceContainerLow
                : Color.lerp(
                    scheme.surfaceContainerLow,
                    scheme.surfaceContainer,
                    0.55,
                  )!;
            final cardShape = RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            );
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Card(
                      elevation: 0,
                      surfaceTintColor: Colors.transparent,
                      clipBehavior: Clip.antiAlias,
                      color: cardColor,
                      shape: cardShape,
                      margin: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                        child: Text(
                          rule == null
                              ? '规则已删除 · 历史保留 ${records.length} 笔记录'
                              : '${formatPeriodCycleSummary(periodType: rule.periodType, periodTypeDateJson: rule.periodTypeDate, frequency: rule.frequency)} · 共生成 ${records.length} 笔记录',
                          key: const Key('periodic_history_summary'),
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                    ),
                    Expanded(
                      child: records.isEmpty
                          ? const Center(
                              child: TallyEmptyState(
                                icon: Icons.receipt_long_outlined,
                                title: '暂无已生成的周期账单',
                              ),
                            )
                          : ListView(
                              padding: const EdgeInsets.only(bottom: 24),
                              children: [
                                Card(
                                  elevation: 0,
                                  surfaceTintColor: Colors.transparent,
                                  clipBehavior: Clip.antiAlias,
                                  color: cardColor,
                                  shape: cardShape,
                                  margin: const EdgeInsets.symmetric(
                                    horizontal: 16,
                                  ),
                                  child: Column(
                                    children: [
                                      for (final r in records)
                                        _buildHistoryTile(
                                          context,
                                          r,
                                          categories,
                                          assets,
                                          isDesktop,
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildHistoryTile(
    BuildContext context,
    LedgerRecord r,
    List<RecordCategory> categories,
    List<Asset> assets,
    bool isDesktop,
  ) {
    final label = recordLabel(r, categories, assets);
    final timeStr = formatDateTime(
      DateTime.fromMillisecondsSinceEpoch(r.recordTime),
    );
    return ListTile(
      key: Key('periodic_history_item_${r.recordId}'),
      title: Text(label.title),
      subtitle: Text(
        label.subtitle.isEmpty ? timeStr : '${label.subtitle} · $timeStr',
      ),
      trailing: Text(
        label.amount,
        style: const TextStyle(fontWeight: FontWeight.bold),
      ),
      onTap: onRecordTap != null
          ? () => onRecordTap!(r.recordId)
          : isDesktop
          ? () => unawaited(
              pushDesktopModalOrMaterialRoute<void>(
                context,
                child: RecordDetailPage(recordId: r.recordId),
              ),
            )
          : () {
              final router = GoRouter.maybeOf(context);
              if (router != null) {
                unawaited(router.push('/record/${r.recordId}'));
              } else {
                unawaited(
                  Navigator.of(context).push<void>(
                    MaterialPageRoute<void>(
                      builder: (_) => RecordDetailPage(recordId: r.recordId),
                    ),
                  ),
                );
              }
            },
    );
  }
}
