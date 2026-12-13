import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../data/db/database.dart' show Asset;
import '../../domain/rules/asset_overview.dart'
    show propagateSharedCreditPoolMaskedAssetIds;
import '../../domain/rules/data_health_rules.dart';
import '../attachments/attachment_providers.dart'
    show orphanAttachmentScanProvider;
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../savings/savings_providers.dart'
    show
        activeSavingsPlansProvider,
        archivedSavingsPlansProvider,
        isSavingsPlanAmountMasked,
        savingsHistoricalAssetIdsByPlanProvider;
import 'settings_providers.dart';

const _uuid = Uuid();

/// ADR-012 Data Health Check ("数据体检") & atomic safe repair page.
class DataHealthPage extends ConsumerStatefulWidget {
  const DataHealthPage({super.key});

  @override
  ConsumerState<DataHealthPage> createState() => _DataHealthPageState();
}

class _DataHealthPageState extends ConsumerState<DataHealthPage> {
  bool _repairing = false;

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  void _recheck() {
    ref.invalidate(dataHealthReportProvider);
  }

  Future<void> _confirmAndRepair(DataHealthReport report) async {
    final confirmed = await showTallyAdaptiveSheetOrDialog<bool>(
      context: context,
      builder: (dialogContext) => TallyModalScaffold(
        title: '确认执行一键校准修复',
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('将严格依据现有真实账单流水，在单个数据库事务内完成以下安全修复：'),
            const SizedBox(height: 12),
            if (report.ordinaryRepairs.isNotEmpty)
              Text('• 普通/储蓄/投资账户缓存余额校准：${report.ordinaryRepairs.length} 项'),
            if (report.debtRepairs.isNotEmpty)
              Text('• 借贷账户剩余本金与结清状态重算：${report.debtRepairs.length} 项'),
            if (report.orphanTagRepairs.isNotEmpty)
              Text('• 清理指向缺失记录或标签的孤立关联：${report.orphanTagRepairs.length} 项'),
            if (report.savingsRepairs.isNotEmpty)
              Text('• 存钱计划已存金额汇总校准：${report.savingsRepairs.length} 项'),
            if (report.creditInstallmentRepairs.isNotEmpty)
              Text(
                '• 信用账户未入账分期负债校准：${report.creditInstallmentRepairs.length} 项',
              ),
            if (report.orphanAttachmentRepairs.isNotEmpty)
              Text(
                '• 清理未关联账单的孤儿图片附件：${report.orphanAttachmentRepairs.length} 项',
              ),
            const SizedBox(height: 12),
            Text(
              '说明：不会修改或删除任何账单流水记录，也不会改动信用账户余额或授信额度。',
              style: Theme.of(dialogContext).textTheme.bodySmall?.copyWith(
                color: Theme.of(dialogContext).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        actions: [
          TallySoftButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('data_health_confirm_repair_button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('立即修复'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    setState(() => _repairing = true);
    try {
      final svc = await ref.read(dataHealthServiceProvider.future);
      final result = await svc.repairDataHealth(commandId: _uuid.v4());
      await syncDesktopWidgetsBestEffort(ref);
      ref.invalidate(dataHealthReportProvider);
      ref.invalidate(assetsProvider);
      if (result.removedOrphanAttachmentCount > 0) {
        ref.invalidate(orphanAttachmentScanProvider);
      }
      final detailParts = <String>[
        '余额 ${result.repairedOrdinaryCount}',
        '借贷 ${result.repairedDebtCount}',
        '孤立标签 ${result.removedOrphanTagCount}',
        if (result.repairedSavingsCount > 0)
          '存钱 ${result.repairedSavingsCount}',
        if (result.repairedCreditInstallmentCount > 0)
          '分期负债 ${result.repairedCreditInstallmentCount}',
        if (result.removedOrphanAttachmentCount > 0)
          '孤儿附件 ${result.removedOrphanAttachmentCount}',
      ];
      _toast(
        '已完成安全修复 ${result.totalRepairedCount} 项（${detailParts.join(' / ')}）',
      );
    } on Failure catch (f) {
      _toast(f.message);
    } finally {
      if (mounted) setState(() => _repairing = false);
    }
  }

  static bool _shouldMaskHealthIssue(
    DataHealthIssue issue, {
    required bool hideGlobal,
    required bool privacyContextPending,
    required bool savingsPrivacyPending,
    required Set<int> maskedAssetIds,
    required Set<int> maskedSavingsPlanIds,
  }) {
    if (hideGlobal || privacyContextPending) return true;
    if (issue.assetId != null && maskedAssetIds.contains(issue.assetId)) {
      return true;
    }
    for (final aid in issue.relatedAssetIds) {
      if (maskedAssetIds.contains(aid)) return true;
    }
    if (issue.kind == DataHealthIssueKind.savingsProgressDrift) {
      if (savingsPrivacyPending) return true;
      if (issue.planId != null) {
        return maskedSavingsPlanIds.contains(issue.planId);
      }
      return maskedSavingsPlanIds.isNotEmpty;
    }
    return false;
  }

  Widget _buildMetricsGrid(DataHealthReport report) {
    final tiles = <Widget>[
      _MetricTile(label: '已检账户', value: '${report.checkedAssetCount}'),
      _MetricTile(label: '已检流水', value: '${report.checkedRecordCount}'),
      _MetricTile(label: '可自动修复', value: '${report.repairableCount}'),
      _MetricTile(label: '提示信息', value: '${report.infoCount}'),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 460) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(child: tiles[0]),
                  const SizedBox(width: 8),
                  Expanded(child: tiles[1]),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(child: tiles[2]),
                  const SizedBox(width: 8),
                  Expanded(child: tiles[3]),
                ],
              ),
            ],
          );
        }
        return Row(
          children: [
            Expanded(child: tiles[0]),
            const SizedBox(width: 8),
            Expanded(child: tiles[1]),
            const SizedBox(width: 8),
            Expanded(child: tiles[2]),
            const SizedBox(width: 8),
            Expanded(child: tiles[3]),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final reportAsync = ref.watch(dataHealthReportProvider);
    final hasDbScope = ref.exists(databaseProvider);
    final hideGlobal = watchHideAssetMoney(ref);
    final displayPrefs = watchAssetListDisplayPrefs(ref);
    final assetsAsync = ref.watch(assetsProvider);
    final assets = assetsAsync.value ?? const <Asset>[];
    final activePlansAsync = ref.watch(activeSavingsPlansProvider);
    final archivedPlansAsync = ref.watch(archivedSavingsPlansProvider);
    final histByPlanAsync = ref.watch(savingsHistoricalAssetIdsByPlanProvider);
    final activePlans = activePlansAsync.value ?? const [];
    final archivedPlans = archivedPlansAsync.value ?? const [];
    final histByPlan = histByPlanAsync.value ?? const <int, Set<int>>{};
    final privacyContextPending =
        hasDbScope &&
        ((!assetsAsync.hasValue && !assetsAsync.hasError) ||
            (ref.exists(appSettingsProvider) &&
                !ref.watch(appSettingsProvider).hasValue &&
                !ref.watch(appSettingsProvider).hasError) ||
            (ref.exists(assetListDisplayPrefsProvider) &&
                !ref.watch(assetListDisplayPrefsProvider).hasValue &&
                !ref.watch(assetListDisplayPrefsProvider).hasError));
    final savingsPrivacyPending =
        hasDbScope &&
        ((!activePlansAsync.hasValue && !activePlansAsync.hasError) ||
            (!archivedPlansAsync.hasValue && !archivedPlansAsync.hasError) ||
            (!histByPlanAsync.hasValue && !histByPlanAsync.hasError));
    final effectiveMaskedAssetIds = propagateSharedCreditPoolMaskedAssetIds(
      baseMaskedAssetIds: displayPrefs.hiddenAmountAssetIds,
      accounts: <({int id, int type, int status, String? creditInfo})>[
        for (final a in assets)
          (id: a.id, type: a.type, status: a.status, creditInfo: a.creditInfo),
      ],
    );
    final maskedSavingsPlanIds = <int>{
      for (final p in [...activePlans, ...archivedPlans])
        if (isSavingsPlanAmountMasked(
          p,
          hideGlobal: hideGlobal,
          hiddenAmountAssetIds: effectiveMaskedAssetIds,
          historicalPlanAssetIds: histByPlan[p.id] ?? const <int>{},
        ))
          p.id,
    };
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('数据体检'),
          actions: buildModalAppBarActions(
            context,
            isModal: isPopupModal,
            actions: [
              IconButton(
                key: const Key('data_health_recheck_button'),
                tooltip: '重新体检',
                onPressed: _repairing ? null : _recheck,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
        ),
        body: reportAsync.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (err, _) => Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.error_outline, size: 48, color: scheme.error),
                  const SizedBox(height: 12),
                  Text('体检读取失败：$err', textAlign: TextAlign.center),
                  const SizedBox(height: 16),
                  TallySoftButton.icon(
                    onPressed: _recheck,
                    icon: const Icon(Icons.refresh),
                    label: const Text('重试'),
                  ),
                ],
              ),
            ),
          ),
          data: (report) {
            final Widget listView;
            if (report.issues.isEmpty) {
              listView = ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                children: [
                  Card(
                    key: const Key('data_health_status_banner'),
                    margin: EdgeInsets.zero,
                    elevation: 0,
                    surfaceTintColor: Colors.transparent,
                    clipBehavior: Clip.antiAlias,
                    shape: _softCardShape,
                    color: _softCardColor(theme),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 28, 20, 24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 56,
                            height: 56,
                            decoration: BoxDecoration(
                              color: scheme.primaryContainer.withValues(
                                alpha: 0.65,
                              ),
                              shape: BoxShape.circle,
                            ),
                            alignment: Alignment.center,
                            child: Icon(
                              Icons.verified_user_outlined,
                              size: 30,
                              color: scheme.primary,
                            ),
                          ),
                          const SizedBox(height: 14),
                          Text(
                            '账本数据健康',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '已核对 ${report.checkedAssetCount} 个账户、${report.checkedRecordCount} 条流水与 ${report.checkedTagRecordCount} 条标签关联，所有余额与引用均一致。',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: scheme.onSurfaceVariant,
                              height: 1.45,
                            ),
                          ),
                          const SizedBox(height: 18),
                          TallySoftButton.icon(
                            compact: true,
                            onPressed: _repairing ? null : _recheck,
                            icon: const Icon(Icons.refresh, size: 17),
                            label: const Text('重新体检'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              );
            } else {
              final healthy = report.isHealthy;
              final bannerBg = healthy
                  ? scheme.secondaryContainer
                  : (report.errorCount > 0
                        ? scheme.errorContainer
                        : scheme.tertiaryContainer);
              final bannerFg = healthy
                  ? scheme.onSecondaryContainer
                  : (report.errorCount > 0
                        ? scheme.onErrorContainer
                        : scheme.onTertiaryContainer);

              listView = ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                children: [
                  Card(
                    key: const Key('data_health_status_banner'),
                    margin: EdgeInsets.zero,
                    elevation: 0,
                    surfaceTintColor: Colors.transparent,
                    clipBehavior: Clip.antiAlias,
                    shape: _softCardShape,
                    color: bannerBg,
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                healthy
                                    ? Icons.verified_user_outlined
                                    : Icons.warning_amber_rounded,
                                size: 30,
                                color: bannerFg,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      healthy
                                          ? '账本数据健康'
                                          : '发现 ${report.errorCount} 项错误 · ${report.warningCount} 项警告',
                                      style: theme.textTheme.titleMedium
                                          ?.copyWith(
                                            color: bannerFg,
                                            fontWeight: FontWeight.w700,
                                          ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      healthy
                                          ? '已核对 ${report.checkedAssetCount} 个账户与 ${report.checkedRecordCount} 条流水，派生余额均一致（含 ${report.infoCount} 项说明提示）。'
                                          : '已扫描 ${report.checkedAssetCount} 个账户与 ${report.checkedRecordCount} 条流水；其中 ${report.repairableCount} 项偏差支持一键校准。',
                                      style: theme.textTheme.bodyMedium
                                          ?.copyWith(color: bannerFg),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          if (report.repairableCount > 0) ...[
                            const SizedBox(height: 12),
                            TallySoftButton.icon(
                              key: const Key('data_health_repair_button'),
                              onPressed: _repairing
                                  ? null
                                  : () => _confirmAndRepair(report),
                              icon: _repairing
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.build_circle_outlined),
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  '一键修复可自动校准项 (${report.repairableCount})',
                                  maxLines: 1,
                                  softWrap: false,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  _buildMetricsGrid(report),
                  const SizedBox(height: 16),
                  Padding(
                    padding: const EdgeInsets.only(left: 4, bottom: 8),
                    child: Text(
                      '诊断明细（共 ${report.issues.length} 项）',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  for (var i = 0; i < report.issues.length; i++)
                    _IssueCard(
                      key: Key('data_health_issue_$i'),
                      issue: report.issues[i],
                      masked: _shouldMaskHealthIssue(
                        report.issues[i],
                        hideGlobal: hideGlobal,
                        privacyContextPending: privacyContextPending,
                        savingsPrivacyPending: savingsPrivacyPending,
                        maskedAssetIds: effectiveMaskedAssetIds,
                        maskedSavingsPlanIds: maskedSavingsPlanIds,
                      ),
                    ),
                ],
              );
            }

            if (isDesktop) {
              return Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 820),
                  child: listView,
                ),
              );
            }
            return listView;
          },
        ),
      ),
    );
  }
}

final _softCardShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.circular(16),
);

Color _softCardColor(ThemeData theme) {
  final scheme = theme.colorScheme;
  return theme.brightness == Brightness.dark
      ? scheme.surfaceContainerLow
      : Color.lerp(scheme.surfaceContainerLow, scheme.surfaceContainer, 0.55)!;
}

class _MetricTile extends StatelessWidget {
  const _MetricTile({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      shape: _softCardShape,
      color: _softCardColor(theme),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
        child: Column(
          children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                value,
                maxLines: 1,
                softWrap: false,
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(height: 2),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _IssueCard extends StatelessWidget {
  const _IssueCard({super.key, required this.issue, this.masked = false});

  final DataHealthIssue issue;
  final bool masked;

  static final RegExp _moneyTokenPattern = RegExp(
    r'[A-Z]{3,8}\s+-?\d+(?:\.\d+)?|-?\d+\.\d{2,}|(?<=discount_minor\s*\()-?\d+(?=\))',
  );

  static String _maskIssueDescription(String text) =>
      text.replaceAll(_moneyTokenPattern, '***');

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final (
      IconData icon,
      Color badgeBg,
      Color badgeFg,
      String severityLabel,
    ) = switch (issue.severity) {
      DataHealthSeverity.error => (
        Icons.error_outline,
        scheme.errorContainer,
        scheme.onErrorContainer,
        '错误',
      ),
      DataHealthSeverity.warning => (
        Icons.warning_amber_rounded,
        scheme.tertiaryContainer,
        scheme.onTertiaryContainer,
        '警告',
      ),
      DataHealthSeverity.info => (
        Icons.info_outline,
        scheme.secondaryContainer,
        scheme.onSecondaryContainer,
        '提示',
      ),
    };

    final actionLabel = issue.repairable
        ? '可自动校准'
        : (issue.severity == DataHealthSeverity.info ? '说明信息' : '需人工核查');

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      shape: _softCardShape,
      color: _softCardColor(Theme.of(context)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 20, color: badgeFg),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: badgeBg,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    severityLabel,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: badgeFg,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    actionLabel,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              issue.title,
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              masked
                  ? _IssueCard._maskIssueDescription(issue.description)
                  : issue.description,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
