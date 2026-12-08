import 'dart:async';
import 'dart:convert' show jsonDecode;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart'
    show
        appSettingsProvider,
        assetListDisplayPrefsProvider,
        assetsProvider,
        databaseProvider;
import '../../core/failure.dart';
import '../../data/backup/s3_client.dart';
import '../../data/backup/tally_backup_service.dart';
import '../../data/backup/webdav_client.dart';
import '../../data/db/database.dart' show Asset;
import '../../domain/model/codes.dart' show AssetStatus;
import '../../domain/rules/cloud_sync_merge_rules.dart';
import '../../domain/rules/cloud_sync_rules.dart';
import '../../domain/rules/tally_backup.dart';
import '../../platform/files.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'backup_history_sheet.dart';
import 'backup_providers.dart';
import 'post_restore_refresh.dart';
import 's3_config_page.dart';
import 'webdav_config_page.dart';

/// Shows the shared multi-device conflict comparison & resolution dialog
/// across `BackupPage` and `MobileSyncBackupQuickSheet`.
Future<SyncConflictResolution?> showCloudSyncConflictResolutionDialog(
  BuildContext context,
  WidgetRef ref, {
  CloudSyncOutcome? conflict,
  String? fallbackBackupFileName,
}) {
  SyncConflictComparison? cachedInitial;
  final cursor = ref.read(cloudSyncCursorProvider).value;
  final rawCached = cursor?.lastConflictSummaryJson;
  if (rawCached != null && rawCached.trim().isNotEmpty) {
    try {
      final decoded = jsonDecode(rawCached);
      if (decoded is Map<String, Object?>) {
        cachedInitial = SyncConflictComparison.fromJson(decoded);
      }
    } catch (_) {}
  }

  final backupName =
      conflict?.conflictBackupFileName ??
      fallbackBackupFileName ??
      cursor?.lastConflictFileName ??
      '本机冲突快照';

  return showTallyAdaptiveSheetOrDialog<SyncConflictResolution?>(
    context: context,
    maxDialogWidth: 520,
    builder: (ctx) => _CloudSyncConflictComparisonDialog(
      conflict: conflict,
      backupName: backupName,
      initialComparison: cachedInitial,
    ),
  );
}

class _CloudSyncConflictComparisonDialog extends ConsumerStatefulWidget {
  const _CloudSyncConflictComparisonDialog({
    required this.conflict,
    required this.backupName,
    required this.initialComparison,
  });

  final CloudSyncOutcome? conflict;
  final String backupName;
  final SyncConflictComparison? initialComparison;

  @override
  ConsumerState<_CloudSyncConflictComparisonDialog> createState() =>
      _CloudSyncConflictComparisonDialogState();
}

class _CloudSyncConflictComparisonDialogState
    extends ConsumerState<_CloudSyncConflictComparisonDialog> {
  SyncConflictComparison? _comparison;

  @override
  void initState() {
    super.initState();
    _comparison = widget.initialComparison;
    if (_comparison == null ||
        (_comparison!.remoteAssetCount == 0 &&
            _comparison!.remoteRecordCount > 0)) {
      unawaited(_loadLiveComparison());
    }
  }

  Future<void> _loadLiveComparison() async {
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      final loaded = await service.inspectCurrentConflictComparison(
        conflictOutcome: widget.conflict,
      );
      if (mounted) {
        setState(() => _comparison = loaded);
      }
    } catch (_) {}
  }

  static bool _shouldMaskSampleBill(
    SyncConflictSampleBill bill, {
    required bool hideGlobal,
    required Set<int> maskedAssetIds,
  }) {
    if (hideGlobal || bill.touchesHiddenAsset) return true;
    if (maskedAssetIds.isEmpty) return false;
    if (!bill.hasAssetMeta) return true;
    return (bill.assetId > 0 && maskedAssetIds.contains(bill.assetId)) ||
        (bill.fromAssetId > 0 && maskedAssetIds.contains(bill.fromAssetId)) ||
        (bill.toAssetId > 0 && maskedAssetIds.contains(bill.toAssetId));
  }

  static String _formatSampleBill(
    SyncConflictSampleBill bill, {
    required bool masked,
  }) {
    final dt = formatDateTime(
      DateTime.fromMillisecondsSinceEpoch(bill.recordTime),
    );
    final amt = masked
        ? '${bill.currencyCode} ***'
        : '${bill.currencyCode} ${formatMinor(bill.moneyMinor)}';
    final rem = bill.remark.trim().isEmpty ? '无备注' : bill.remark.trim();
    return '$dt · $amt · $rem';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final head = widget.conflict?.remoteHead;
    final cmp = _comparison;
    final hasDbScope = ref.exists(databaseProvider);
    final rawHideGlobal = watchHideAssetMoney(ref);
    final displayPrefs = watchAssetListDisplayPrefs(ref);
    final assetsAsync = ref.watch(assetsProvider);
    final privacyPending =
        hasDbScope &&
        ((!assetsAsync.hasValue && !assetsAsync.hasError) ||
            (ref.exists(appSettingsProvider) &&
                !ref.watch(appSettingsProvider).hasValue &&
                !ref.watch(appSettingsProvider).hasError) ||
            (ref.exists(assetListDisplayPrefsProvider) &&
                !ref.watch(assetListDisplayPrefsProvider).hasValue &&
                !ref.watch(assetListDisplayPrefsProvider).hasError));
    final hideGlobal = rawHideGlobal || privacyPending;
    final assets = assetsAsync.value ?? const <Asset>[];
    final effectiveMaskedAssetIds = <int>{
      ...displayPrefs.hiddenAmountAssetIds,
      for (final a in assets)
        if (a.status == AssetStatus.hidden) a.id,
    };

    final remoteDesc = head != null
        ? '设备「${head.deviceName}」于 ${formatDateTime(DateTime.fromMillisecondsSinceEpoch(head.updatedAtMs))} 推送的云端数据（账单 ${head.recordCount} 条）'
        : (cmp != null && cmp.remoteRevision > 0
              ? '设备「${cmp.remoteDeviceName}」${cmp.remoteUpdatedAtMs != null ? '于 ${formatDateTime(DateTime.fromMillisecondsSinceEpoch(cmp.remoteUpdatedAtMs!))} ' : ''}推送的云端数据（账单 ${cmp.remoteRecordCount} 条）'
              : '云端新版本');

    return TallyModalScaffold(
      key: const Key('cloud_sync_conflict_dialog'),
      title: '检测到多端同步冲突',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '本机与云端存在无法自动合并的同行或平账冲突，已停止静默覆盖并保留完整快照供您对比选择。',
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 12),
          if (cmp != null) ...[
            Container(
              key: const Key('conflict_comparison_summary_card'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: tallyNestedSurfaceColor(scheme),
                borderRadius: BorderRadius.circular(kTallyNestedRadius),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '本机（${cmp.localDeviceName}）',
                    style: theme.textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '账单 ${cmp.localRecordCount} 笔 · 账户 ${cmp.localAssetCount} 个 · 便签 ${cmp.localNoteCount} 条'
                    '${cmp.localOnlyRecordCount > 0 ? ' · 本机独有 +${cmp.localOnlyRecordCount} 笔' : ''}',
                    style: theme.textTheme.bodySmall,
                  ),
                  if (cmp.localSampleBills.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    for (final b in cmp.localSampleBills.take(3))
                      Text(
                        '  · ${_formatSampleBill(
                          b,
                          masked: _shouldMaskSampleBill(b, hideGlobal: hideGlobal, maskedAssetIds: effectiveMaskedAssetIds),
                        )}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                  const SizedBox(height: 12),
                  Text(
                    '云端（${cmp.remoteDeviceName}）',
                    style: theme.textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '账单 ${cmp.remoteRecordCount} 笔'
                    '${cmp.remoteAssetCount > 0 ? ' · 账户 ${cmp.remoteAssetCount} 个 · 便签 ${cmp.remoteNoteCount} 条' : ''}'
                    '${cmp.remoteOnlyRecordCount > 0 ? ' · 云端独有 +${cmp.remoteOnlyRecordCount} 笔' : ''}'
                    '${cmp.modifiedRecordCount > 0 ? ' · 同笔改动 ${cmp.modifiedRecordCount} 笔' : ''}',
                    style: theme.textTheme.bodySmall,
                  ),
                  if (cmp.remoteUpdatedAtMs != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      '推送时间：${formatDateTime(DateTime.fromMillisecondsSinceEpoch(cmp.remoteUpdatedAtMs!))}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  if (cmp.remoteSampleBills.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    for (final b in cmp.remoteSampleBills.take(3))
                      Text(
                        '  · ${_formatSampleBill(
                          b,
                          masked: _shouldMaskSampleBill(b, hideGlobal: hideGlobal, maskedAssetIds: effectiveMaskedAssetIds),
                        )}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 10),
          ] else ...[
            Text('• 云端状态：$remoteDesc'),
            const SizedBox(height: 6),
          ],
          Text(
            '• 冲突自动留档：已自动将本机当前数据归档保存为「${widget.backupName}」，同时留存于本机与云端备份列表。',
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          Text(
            '请选择如何处理当前同步冲突：',
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          key: const Key('conflict_resolve_later_button'),
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('稍后处理'),
        ),
        TallySoftButton(
          key: const Key('conflict_use_remote_button'),
          onPressed: () =>
              Navigator.of(context).pop(SyncConflictResolution.useRemote),
          child: const Text('采用云端版本'),
        ),
        FilledButton(
          key: const Key('conflict_use_local_button'),
          onPressed: () =>
              Navigator.of(context).pop(SyncConflictResolution.useLocal),
          child: const Text('以本机覆盖云端'),
        ),
      ],
    );
  }
}

class BackupPage extends ConsumerStatefulWidget {
  const BackupPage({super.key});

  @override
  ConsumerState<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends ConsumerState<BackupPage>
    with WidgetsBindingObserver {
  bool _busy = false;
  String? _progressLabel;
  int _transferredBytes = 0;
  int _totalBytes = 0;
  CloudSyncOutcome? _pendingConflict;
  String? _pendingConflictTargetFingerprint;

  void _clearPendingConflict() {
    _pendingConflict = null;
    _pendingConflictTargetFingerprint = null;
  }

  Future<String> _resolveActiveTargetFingerprint(
    TallyBackupService service,
  ) async {
    final settings = await service.getCloudSyncSettings();
    switch (settings.backend) {
      case CloudBackendType.webdav:
        final dav = await service.getWebDavConfig();
        return dav.isConfigured ? dav.targetFingerprint : '';
      case CloudBackendType.s3:
        final s3 = await service.getS3Config();
        return s3.isConfigured ? s3.targetFingerprint : '';
      case CloudBackendType.none:
        return '';
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted && !_busy) {
      unawaited(_checkSilentTasksOnResume());
    }
  }

  Future<void> _checkSilentTasksOnResume() async {
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      if (service.isSyncInProgress || _busy || !mounted) return;
      if (!service.hasAttachedScheduler) {
        final syncOutcome = await service.runCloudAutoSyncForTrigger(
          AutoTriggerSource.windowFocus,
        );
        if (syncOutcome != null && mounted) {
          if (syncOutcome.didReplaceLocalDatabase) {
            setState(_clearPendingConflict);
            await _refreshAfterRestore();
          } else if (syncOutcome.isConflict) {
            final fp = await _resolveActiveTargetFingerprint(service);
            if (!mounted) return;
            setState(() {
              _pendingConflict = syncOutcome;
              _pendingConflictTargetFingerprint = fp;
            });
            _refreshAfterBackupChange();
          } else {
            _refreshAfterBackupChange();
          }
        }
        final localSaved = await service.runLocalAutoBackupForTrigger(
          AutoTriggerSource.windowFocus,
        );
        if (localSaved != null && mounted) {
          _refreshAfterBackupChange();
        }
        final uploaded = await service.runSilentAutoBackupIfNeeded();
        if (uploaded != null && mounted) {
          _refreshAfterBackupChange();
        }
      }
    } catch (_) {
      // Silent background check never interrupts foreground workflow.
    }
  }

  void _refreshAfterBackupChange() {
    ref
      ..invalidate(localBackupsProvider)
      ..invalidate(externalBackupDirBindingProvider)
      ..invalidate(externalBackupNeedsRebindProvider)
      ..invalidate(webDavBackupsProvider)
      ..invalidate(s3BackupsProvider)
      ..invalidate(activeCloudBackupsProvider)
      ..invalidate(cloudSyncCursorProvider)
      ..invalidate(lastBackupAtMsProvider);
  }

  Future<void> _refreshAfterRestore() async {
    await invalidateAllAfterDatabaseReplace(ref);
  }

  void _showMessage(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _toggleIncludeAttachments(bool value) async {
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.setIncludeAttachments(value);
      ref
        ..invalidate(webDavConfigProvider)
        ..invalidate(s3ConfigProvider);
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _selectCloudBackend(CloudBackendType backend) async {
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.setCloudBackend(backend);
      if (!mounted) return;
      setState(_clearPendingConflict);
      ref
        ..invalidate(cloudSyncSettingsProvider)
        ..invalidate(activeCloudBackupsProvider)
        ..invalidate(cloudSyncCursorProvider);
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _toggleAutoSync(bool value) async {
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.setAutoSyncEnabled(value);
      ref.invalidate(cloudSyncSettingsProvider);
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _updateCloudSyncTriggers({
    bool? syncOnStartup,
    bool? syncOnExit,
    bool? syncOnIdle,
    int? idleMinutes,
    bool? syncOnSchedule,
    int? scheduleIntervalMinutes,
  }) async {
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.updateCloudSyncTriggers(
        syncOnStartup: syncOnStartup,
        syncOnExit: syncOnExit,
        syncOnIdle: syncOnIdle,
        idleMinutes: idleMinutes,
        syncOnSchedule: syncOnSchedule,
        scheduleIntervalMinutes: scheduleIntervalMinutes,
      );
      ref.invalidate(cloudSyncSettingsProvider);
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _updateQuickEntryVisibility({
    bool? showHome,
    bool? showMe,
  }) async {
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.updateQuickEntryVisibility(
        showHomeQuickEntry: showHome,
        showMeQuickEntry: showMe,
      );
      ref.invalidate(cloudSyncSettingsProvider);
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _updateLocalAutoBackupPolicy(
    LocalAutoBackupPolicy nextPolicy,
  ) async {
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.saveLocalAutoBackupPolicy(nextPolicy);
      ref.invalidate(localAutoBackupPolicyProvider);
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _toggleAutoBackup(bool value) async {
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.setAutoBackupEnabled(value);
      ref
        ..invalidate(webDavConfigProvider)
        ..invalidate(s3ConfigProvider);
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _updateCloudBackupKeepCount(int keepCount) async {
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.setCloudBackupKeepCount(keepCount);
      ref
        ..invalidate(webDavConfigProvider)
        ..invalidate(s3ConfigProvider);
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _openWebDavConfig(WebDavConfig current) async {
    final changed = await pushDesktopModalOrMaterialRoute<bool>(
      context,
      child: WebDavConfigPage(initialConfig: current),
    );
    if (changed == true && mounted) {
      setState(_clearPendingConflict);
      _refreshAfterBackupChange();
      ref
        ..invalidate(cloudSyncSettingsProvider)
        ..invalidate(cloudSyncCursorProvider);
      _showMessage('WebDAV 配置已更新');
    }
  }

  Future<void> _openS3Config(S3Config current) async {
    final changed = await pushDesktopModalOrMaterialRoute<bool>(
      context,
      child: S3ConfigPage(initialConfig: current),
    );
    if (changed == true && mounted) {
      setState(_clearPendingConflict);
      _refreshAfterBackupChange();
      ref
        ..invalidate(cloudSyncSettingsProvider)
        ..invalidate(cloudSyncCursorProvider);
      _showMessage('S3 对象存储配置已更新');
    }
  }

  Future<void> _handleSyncNow({SyncConflictResolution? resolution}) async {
    setState(() {
      _busy = true;
      _progressLabel = switch (resolution) {
        SyncConflictResolution.useRemote => '正在拉取云端版本解决冲突…',
        SyncConflictResolution.useLocal => '正在以本机版本覆盖推送…',
        null => '正在执行多端云同步…',
      };
      _transferredBytes = 0;
      _totalBytes = 0;
    });
    CloudSyncOutcome? conflictToPrompt;
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      final outcome = await service.syncNow(
        resolution: resolution,
        onProgress: (transferred, total) {
          if (!mounted) return;
          setState(() {
            _transferredBytes = transferred;
            _totalBytes = total;
          });
        },
      );
      if (!mounted) return;
      switch (outcome.status) {
        case CloudSyncStatus.alreadyUpToDate:
          setState(_clearPendingConflict);
          _refreshAfterBackupChange();
          _showMessage('多端数据已是最新');
        case CloudSyncStatus.pushed:
          setState(_clearPendingConflict);
          ref
            ..read(
              syncBackoffStateProvider.notifier,
            ).updateState(SyncBackoffState.healthy);
          if (outcome.didMerge) {
            await _refreshAfterRestore();
            _showMessage('已智能合并双端账单并同步');
          } else {
            _refreshAfterBackupChange();
            _showMessage('已推送最新数据至云端');
          }
        case CloudSyncStatus.pulled:
          setState(_clearPendingConflict);
          ref
            ..read(
              syncBackoffStateProvider.notifier,
            ).updateState(SyncBackoffState.healthy);
          await _refreshAfterRestore();
          _showMessage('已从云端同步最新数据');
        case CloudSyncStatus.conflict:
          final fp = await _resolveActiveTargetFingerprint(service);
          if (!mounted) return;
          setState(() {
            _pendingConflict = outcome;
            _pendingConflictTargetFingerprint = fp;
          });
          _refreshAfterBackupChange();
          conflictToPrompt = outcome;
      }
    } catch (e) {
      _showMessage(safeMessage(e));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progressLabel = null;
        });
      }
    }

    if (conflictToPrompt != null && mounted) {
      await _showConflictResolutionDialog(conflictToPrompt);
    }
  }

  Future<bool> _saveSyncDeviceName(String nextName) async {
    final trimmed = nextName.trim();
    if (trimmed.isEmpty) {
      _showMessage('设备名称不能为空');
      return false;
    }
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.updateSyncDeviceName(trimmed);
      if (!mounted) return false;
      ref.invalidate(cloudSyncSettingsProvider);
      _showMessage('已更新本机标识：$trimmed');
      return true;
    } catch (e) {
      _showMessage(safeMessage(e));
      return false;
    }
  }

  Future<void> _showConflictResolutionDialog(
    CloudSyncOutcome? conflict, {
    String? fallbackBackupFileName,
  }) async {
    final choice = await showCloudSyncConflictResolutionDialog(
      context,
      ref,
      conflict: conflict,
      fallbackBackupFileName: fallbackBackupFileName,
    );

    if (choice != null && mounted) {
      await _handleSyncNow(resolution: choice);
    }
  }

  Future<void> _handleBindOrChangeExternalDir() async {
    setState(() {
      _busy = true;
      _progressLabel = '正在绑定外部备份目录…';
      _transferredBytes = 0;
      _totalBytes = 0;
    });
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      final fileAccess = ref.read(backupFileAccessProvider);
      final binding = await service.bindExternalBackupDirectory(
        fileAccess: fileAccess,
      );
      if (!mounted) return;
      _refreshAfterBackupChange();
      _showMessage('已绑定外部备份目录：${binding.displayPath}');
    } on Failure catch (e) {
      if (e.code != FailureCode.cancelled) {
        _showMessage(e.message);
      }
    } catch (e) {
      _showMessage(safeMessage(e));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progressLabel = null;
        });
      }
    }
  }

  Future<void> _handleOpenExternalBackupDir() async {
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      final fileAccess = ref.read(backupFileAccessProvider);
      await service.openBoundExternalBackupDirectory(fileAccess: fileAccess);
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _handleCreateLocalBackup() async {
    setState(() {
      _busy = true;
      _progressLabel = '正在打包本地备份…';
      _transferredBytes = 0;
      _totalBytes = 0;
    });
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      final fileAccess = ref.read(backupFileAccessProvider);
      final currentBinding = await service.getExternalBackupDirBinding();
      if (currentBinding == null && !service.hasCustomLocalDirOverride) {
        try {
          await service.bindExternalBackupDirectory(fileAccess: fileAccess);
        } on Failure catch (e) {
          if (e.code == FailureCode.cancelled) {
            return;
          }
          if (e.code != FailureCode.unsupportedCapability) {
            rethrow;
          }
        }
      }
      final saved = await service.createLocalBackup();
      if (!mounted) return;
      _refreshAfterBackupChange();
      _showMessage('已生成本地备份：${saved.fileName}');
    } catch (e) {
      _showMessage(safeMessage(e));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progressLabel = null;
        });
      }
    }
  }

  Future<void> _handleExportSaveAs() async {
    setState(() {
      _busy = true;
      _progressLabel = '正在导出备份文件…';
      _transferredBytes = 0;
      _totalBytes = 0;
    });
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      final fileAccess = ref.read(backupFileAccessProvider);
      final name = await service.exportBackupToSaveLocation(
        fileAccess: fileAccess,
      );
      _refreshAfterBackupChange();
      _showMessage('已保存备份文件：$name');
    } on Failure catch (e) {
      if (e.code != FailureCode.cancelled) {
        _showMessage(e.message);
      }
    } catch (e) {
      _showMessage(safeMessage(e));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progressLabel = null;
        });
      }
    }
  }

  Future<void> _handleShareBackup() async {
    setState(() {
      _busy = true;
      _progressLabel = '正在准备系统分享…';
      _transferredBytes = 0;
      _totalBytes = 0;
    });
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      final fileAccess = ref.read(backupFileAccessProvider);
      await service.shareBackup(fileAccess: fileAccess);
    } on Failure catch (e) {
      if (e.code != FailureCode.cancelled) {
        _showMessage(e.message);
      }
    } catch (e) {
      _showMessage(safeMessage(e));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progressLabel = null;
        });
      }
    }
  }

  Future<void> _handleImportAndRestore() async {
    final fileAccess = ref.read(backupFileAccessProvider);
    final SelectedBytes selected;
    try {
      selected = await fileAccess.pickBytes(
        allowedExtensions: const <String>['tally', 'tallyzip', 'zip'],
      );
    } on Failure catch (e) {
      if (e.code != FailureCode.cancelled) {
        _showMessage(e.message);
      }
      return;
    } catch (e) {
      _showMessage(safeMessage(e));
      return;
    }

    if (!mounted) return;
    final ok = await confirm(
      context,
      title: '确认从文件恢复？',
      message: '将先校验「${selected.name}」完整性，校验通过后覆盖当前全部账务与配置数据。',
      ok: '确认恢复',
    );
    if (!ok || !mounted) return;

    setState(() {
      _busy = true;
      _progressLabel = '正在校验并恢复备份…';
      _transferredBytes = 0;
      _totalBytes = 0;
    });
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      TallyManifest manifest;
      try {
        manifest = await service.restoreFromBytes(
          selected.bytes,
          sourceFileName: selected.name,
        );
      } catch (e) {
        if (!isRestoreProtectionArchiveFailure(e) || !mounted) rethrow;
        final forceOk = await confirm(
          context,
          title: '保护包保存失败，仍要强制恢复？',
          message: '${safeMessage(e)}\n\n如选择“强制覆盖”，当前本机未备份的增量数据将无法找回。',
          ok: '强制覆盖',
        );
        if (!forceOk || !mounted) return;
        manifest = await service.restoreFromBytes(
          selected.bytes,
          sourceFileName: selected.name,
          allowOverwriteWithoutProtection: true,
        );
      }
      if (!mounted) return;
      setState(_clearPendingConflict);
      await _refreshAfterRestore();
      _showMessage(
        _formatRestoreDoneMessage(
          prefix: '恢复完成',
          totalRows: manifest.totalRows,
          missingAttachments: manifest.missingHydratedAttachmentCount,
        ),
      );
    } catch (e) {
      _showMessage(safeMessage(e));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progressLabel = null;
        });
      }
    }
  }

  static String _formatRestoreDoneMessage({
    required String prefix,
    required int totalRows,
    required int missingAttachments,
  }) {
    if (missingAttachments > 0) {
      return '$prefix：共导入 $totalRows 条数据（有 $missingAttachments 张远端账单图片离线或缺失未拉回）';
    }
    return '$prefix：共导入 $totalRows 条数据';
  }

  Future<void> _handleRestoreLocalItem(BackupFileMetadata item) async {
    final ok = await confirm(
      context,
      title: '确认恢复此本地备份？',
      message: '将校验「${item.fileName}」完整性并覆盖当前全部账务、便签与配置数据。',
      ok: '确认恢复',
    );
    if (!ok || !mounted) return;

    setState(() {
      _busy = true;
      _progressLabel = '正在恢复本地备份…';
      _transferredBytes = 0;
      _totalBytes = 0;
    });
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      TallyManifest manifest;
      try {
        manifest = await service.restoreLocalBackup(item.fileName);
      } catch (e) {
        if (!isRestoreProtectionArchiveFailure(e) || !mounted) rethrow;
        final forceOk = await confirm(
          context,
          title: '保护包保存失败，仍要强制恢复？',
          message: '${safeMessage(e)}\n\n如选择“强制覆盖”，当前本机未备份的增量数据将无法找回。',
          ok: '强制覆盖',
        );
        if (!forceOk || !mounted) return;
        manifest = await service.restoreLocalBackup(
          item.fileName,
          allowOverwriteWithoutProtection: true,
        );
      }
      if (!mounted) return;
      setState(_clearPendingConflict);
      await _refreshAfterRestore();
      _showMessage(
        _formatRestoreDoneMessage(
          prefix: '恢复完成',
          totalRows: manifest.totalRows,
          missingAttachments: manifest.missingHydratedAttachmentCount,
        ),
      );
    } catch (e) {
      _showMessage(safeMessage(e));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progressLabel = null;
        });
      }
    }
  }

  Future<void> _handleDeleteLocalItem(BackupFileMetadata item) async {
    final ok = await confirm(
      context,
      title: '删除本地备份？',
      message: '确认删除本地备份文件「${item.fileName}」？',
      ok: '删除',
    );
    if (!ok || !mounted) return;

    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.deleteLocalBackup(item.fileName);
      if (!mounted) return;
      if (_pendingConflict?.conflictBackupFileName == item.fileName) {
        setState(_clearPendingConflict);
      }
      _refreshAfterBackupChange();
      _showMessage('已删除本地备份：${item.fileName}');
    } catch (e) {
      _showMessage(safeMessage(e));
    }
  }

  Future<void> _openLocalBackupHistoryDialog() async {
    final outcome = await showBackupHistoryManagementDialog(
      context,
      source: BackupHistorySource.local,
    );
    if (!mounted || outcome == null) return;
    if (outcome.didRestore) {
      setState(_clearPendingConflict);
      _showMessage(
        _formatRestoreDoneMessage(
          prefix: '恢复完成',
          totalRows: outcome.restoredTotalRows,
          missingAttachments: outcome.missingAttachmentsCount,
        ),
      );
      return;
    }
    if (outcome.deletedLocalFileNames.isNotEmpty) {
      final pendingName = _pendingConflict?.conflictBackupFileName;
      if (pendingName != null &&
          outcome.deletedLocalFileNames.contains(pendingName)) {
        setState(_clearPendingConflict);
      }
      _refreshAfterBackupChange();
    }
  }

  Future<void> _openCloudBackupHistoryDialog(
    CloudBackendType activeBackend,
  ) async {
    final outcome = await showBackupHistoryManagementDialog(
      context,
      source: BackupHistorySource.cloud,
      cloudBackend: activeBackend,
    );
    if (!mounted || outcome == null) return;
    if (outcome.didRestore) {
      setState(_clearPendingConflict);
      _showMessage(
        _formatRestoreDoneMessage(
          prefix: '云端恢复完成',
          totalRows: outcome.restoredTotalRows,
          missingAttachments: outcome.missingAttachmentsCount,
        ),
      );
    }
  }

  Future<void> _handleCloudBackupUpload(CloudBackendType activeBackend) async {
    setState(() {
      _busy = true;
      _progressLabel = activeBackend == CloudBackendType.s3
          ? '正在上传至 S3 对象存储…'
          : '正在上传至 WebDAV…';
      _transferredBytes = 0;
      _totalBytes = 0;
    });
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      final uploaded = await service.uploadToActiveCloudBackup(
        onProgress: (sent, total) {
          if (!mounted) return;
          setState(() {
            _transferredBytes = sent;
            _totalBytes = total;
          });
        },
      );
      _refreshAfterBackupChange();
      _showMessage('已上传云端备份：${uploaded.fileName}');
    } catch (e) {
      _showMessage(safeMessage(e));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progressLabel = null;
        });
      }
    }
  }

  Future<void> _handleRestoreCloudItem(
    BackupFileMetadata item,
    CloudBackendType activeBackend,
  ) async {
    final backendTitle = activeBackend == CloudBackendType.s3 ? 'S3' : 'WebDAV';
    final ok = await confirm(
      context,
      title: '确认从 $backendTitle 恢复？',
      message: '将下载「${item.fileName}」至隔离暂存区完成哈希校验，再原子替换当前数据。',
      ok: '确认恢复',
    );
    if (!ok || !mounted) return;

    setState(() {
      _busy = true;
      _progressLabel = '正在下载并校验远端备份…';
      _transferredBytes = 0;
      _totalBytes = item.sizeBytes;
    });
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      TallyManifest manifest;
      try {
        manifest = await service.restoreActiveCloudBackup(
          item.fileName,
          onProgress: (received, total) {
            if (!mounted) return;
            setState(() {
              _transferredBytes = received;
              _totalBytes = total;
            });
          },
        );
      } catch (e) {
        if (!isRestoreProtectionArchiveFailure(e) || !mounted) rethrow;
        final forceOk = await confirm(
          context,
          title: '保护包保存失败，仍要强制恢复？',
          message: '${safeMessage(e)}\n\n如选择“强制覆盖”，当前本机未备份的增量数据将无法找回。',
          ok: '强制覆盖',
        );
        if (!forceOk || !mounted) return;
        manifest = await service.restoreActiveCloudBackup(
          item.fileName,
          allowOverwriteWithoutProtection: true,
          onProgress: (received, total) {
            if (!mounted) return;
            setState(() {
              _transferredBytes = received;
              _totalBytes = total;
            });
          },
        );
      }
      if (!mounted) return;
      setState(_clearPendingConflict);
      await _refreshAfterRestore();
      _showMessage(
        _formatRestoreDoneMessage(
          prefix: '云端恢复完成',
          totalRows: manifest.totalRows,
          missingAttachments: manifest.missingHydratedAttachmentCount,
        ),
      );
    } catch (e) {
      _showMessage(safeMessage(e));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progressLabel = null;
        });
      }
    }
  }

  Future<void> _handleDeleteCloudItem(
    BackupFileMetadata item,
    CloudBackendType activeBackend,
  ) async {
    final backendLabel = activeBackend == CloudBackendType.s3
        ? 'S3 对象存储'
        : 'WebDAV 服务器';
    final ok = await confirm(
      context,
      title: '删除远端备份？',
      message: '确认从$backendLabel删除「${item.fileName}」？',
      ok: '删除',
    );
    if (!ok || !mounted) return;

    setState(() {
      _busy = true;
      _progressLabel = '正在删除远端备份…';
      _transferredBytes = 0;
      _totalBytes = 0;
    });
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.deleteActiveCloudBackup(item.fileName);
      _refreshAfterBackupChange();
      _showMessage('已删除远端备份：${item.fileName}');
    } catch (e) {
      _showMessage(safeMessage(e));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progressLabel = null;
        });
      }
    }
  }

  static const int _maxInlineBackupItems = 3;

  static Widget _singleLineText(String text) => FittedBox(
    fit: BoxFit.scaleDown,
    child: Text(text, maxLines: 1, softWrap: false),
  );

  static String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      final tenths = (bytes * 10) ~/ 1024;
      return '${tenths ~/ 10}.${tenths % 10} KB';
    }
    final tenths = (bytes * 10) ~/ (1024 * 1024);
    return '${tenths ~/ 10}.${tenths % 10} MB';
  }

  static String _formatManifestSummary(TallyManifest? m) {
    if (m == null) return '';
    final count = m.effectiveAttachmentCount;
    final attSuffix = count > 0 ? ' · 附件 $count' : '';
    return '共 ${m.totalRows} 条 · 账单 ${m.recordCount} · 便签 ${m.noteCount} · 币种 ${m.currencyCount}$attSuffix';
  }

  Widget _buildExternalBackupDirRow({
    required BuildContext context,
    required ExternalBackupDirBinding? binding,
    required bool needsRebind,
    required bool effectiveBusy,
    required bool canBind,
    required bool canOpenFolder,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    if (needsRebind) {
      final pathHint = binding == null ? '' : '（${binding.displayPath}）';
      return Container(
        key: const Key('external_backup_dir_banner'),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: scheme.errorContainer,
          borderRadius: BorderRadius.circular(kTallyNestedRadius),
        ),
        child: Row(
          children: [
            Icon(
              Icons.folder_off_outlined,
              size: 16,
              color: scheme.onErrorContainer,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '外部目录不可访问$pathHint，近期备份已暂存应用沙盒',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onErrorContainer,
                ),
              ),
            ),
            const SizedBox(width: 8),
            TallySoftButton(
              key: const Key('rebind_external_backup_dir_button'),
              compact: true,
              onPressed: !effectiveBusy && canBind
                  ? _handleBindOrChangeExternalDir
                  : null,
              child: _singleLineText('重新绑定'),
            ),
          ],
        ),
      );
    }

    if (binding != null) {
      return Row(
        key: const Key('external_backup_dir_banner'),
        children: [
          Icon(Icons.folder_special_outlined, size: 16, color: scheme.primary),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '外部安全目录：${binding.displayPath}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(width: 6),
          if (canOpenFolder) ...[
            TallySoftButton(
              key: const Key('open_external_backup_dir_button'),
              compact: true,
              onPressed: effectiveBusy ? null : _handleOpenExternalBackupDir,
              child: _singleLineText('打开目录'),
            ),
            const SizedBox(width: 6),
          ],
          TallySoftButton(
            key: const Key('change_external_backup_dir_button'),
            compact: true,
            onPressed: !effectiveBusy && canBind
                ? _handleBindOrChangeExternalDir
                : null,
            child: _singleLineText('更改目录'),
          ),
        ],
      );
    }

    return Row(
      key: const Key('external_backup_dir_banner'),
      children: [
        Icon(Icons.folder_outlined, size: 16, color: scheme.onSurfaceVariant),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            '未绑定外部目录（默认保存在应用沙盒）',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(width: 8),
        TallySoftButton(
          key: const Key('bind_external_backup_dir_button'),
          compact: true,
          onPressed: !effectiveBusy && canBind
              ? _handleBindOrChangeExternalDir
              : null,
          child: _singleLineText('选择目录'),
        ),
      ],
    );
  }

  static String _buildSyncStatusSummary({
    required CloudSyncSettings settings,
    required LocalSyncCursor cursor,
    required bool isActiveReady,
  }) {
    if (settings.backend == CloudBackendType.none) {
      return '未启用';
    }
    if (!isActiveReady) {
      return '${settings.backend.displayLabel} 待配置';
    }
    if (cursor.isNeverSynced || cursor.lastSyncedAtMs == null) {
      return '${settings.backend.displayLabel} 就绪 · 待首次同步';
    }
    final syncTime = formatDateTime(
      DateTime.fromMillisecondsSinceEpoch(cursor.lastSyncedAtMs!),
    );
    return '已同步 · $syncTime';
  }

  Future<void> _openStrategySettingsSheet() async {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    await showTallyAdaptiveSheetOrDialog<void>(
      context: context,
      maxDialogWidth: 520,
      builder: (_) => _BackupStrategySettingsSheet(
        isDesktop: isDesktop,
        isPageBusy: _busy,
        onToggleIncludeAttachments: _toggleIncludeAttachments,
        onUpdateQuickEntryVisibility: _updateQuickEntryVisibility,
        onSaveSyncDeviceName: _saveSyncDeviceName,
        onToggleAutoSync: _toggleAutoSync,
        onUpdateCloudSyncTriggers: _updateCloudSyncTriggers,
        onUpdateLocalAutoBackupPolicy: _updateLocalAutoBackupPolicy,
        onToggleAutoBackup: _toggleAutoBackup,
        onUpdateCloudBackupKeepCount: _updateCloudBackupKeepCount,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final davConfigAsync = ref.watch(webDavConfigProvider);
    final s3ConfigAsync = ref.watch(s3ConfigProvider);
    final syncSettingsAsync = ref.watch(cloudSyncSettingsProvider);
    final syncCursorAsync = ref.watch(cloudSyncCursorProvider);
    final serviceSyncing =
        ref.watch(cloudSyncInProgressProvider).value ?? false;
    final effectiveBusy = _busy || serviceSyncing;
    final localListAsync = ref.watch(localBackupsProvider);
    final externalBinding = ref.watch(externalBackupDirBindingProvider).value;
    final externalNeedsRebind =
        ref.watch(externalBackupNeedsRebindProvider).value ?? false;
    final backoffState = ref.watch(syncBackoffStateProvider);
    final lastBackupAsync = ref.watch(lastBackupAtMsProvider);
    final fileAccess = ref.watch(backupFileAccessProvider);

    final davConfig = davConfigAsync.maybeWhen(
      data: (c) => c,
      orElse: WebDavConfig.unconfigured,
    );
    final s3Config = s3ConfigAsync.maybeWhen(
      data: (c) => c,
      orElse: S3Config.unconfigured,
    );
    final syncSettings =
        syncSettingsAsync.value ??
        CloudSyncSettings(
          backend: davConfig.isConfigured
              ? CloudBackendType.webdav
              : CloudBackendType.none,
          deviceId: 'pending',
        );
    final syncCursor = syncCursorAsync.maybeWhen(
      data: (c) => c,
      orElse: LocalSyncCursor.initial,
    );

    final activeBackend = syncSettings.backend;
    final isActiveCloudReady = switch (activeBackend) {
      CloudBackendType.webdav => davConfig.isConfigured,
      CloudBackendType.s3 => s3Config.isConfigured,
      CloudBackendType.none => false,
    };
    final activeTargetFingerprint = switch (activeBackend) {
      CloudBackendType.webdav when davConfig.isConfigured =>
        davConfig.targetFingerprint,
      CloudBackendType.s3 when s3Config.isConfigured =>
        s3Config.targetFingerprint,
      _ => '',
    };
    final scopedCursor = activeTargetFingerprint.isEmpty
        ? const LocalSyncCursor.initial()
        : syncCursor.scopedToTarget(activeTargetFingerprint);
    final effectiveIncludeAttachments = switch (activeBackend) {
      CloudBackendType.s3 => s3Config.includeAttachments,
      CloudBackendType.webdav ||
      CloudBackendType.none => davConfig.includeAttachments,
    };
    final effectivePendingConflict =
        activeTargetFingerprint.isNotEmpty &&
            _pendingConflictTargetFingerprint == activeTargetFingerprint
        ? _pendingConflict
        : null;
    final activeConflictFileName =
        effectivePendingConflict?.conflictBackupFileName ??
        scopedCursor.lastConflictFileName;
    final hasPersistentConflict =
        isActiveCloudReady &&
        ((activeConflictFileName != null &&
                activeConflictFileName.isNotEmpty) ||
            effectivePendingConflict != null);
    final AsyncValue<List<BackupFileMetadata>> remoteListAsync =
        isActiveCloudReady
        ? ref.watch(activeCloudBackupsProvider)
        : const AsyncValue.data(<BackupFileMetadata>[]);
    final activeBadgeText = switch (activeBackend) {
      CloudBackendType.webdav => davConfig.capability.reason,
      CloudBackendType.s3 => s3Config.capability.reason,
      CloudBackendType.none =>
        (davConfig.isConfigured || s3Config.isConfigured) ? '已停用' : '未配置',
    };
    final activeCloudSubtitle = switch (activeBackend) {
      CloudBackendType.webdav when davConfig.isConfigured =>
        '${davConfig.serverUrl} · 目录 ${davConfig.remoteDirectory} · 保留最近 ${davConfig.keepCount} 份',
      CloudBackendType.s3 when s3Config.isConfigured =>
        '${s3Config.endpoint} · Bucket ${s3Config.bucket}/${s3Config.normalizedPrefix} · 保留最近 ${s3Config.keepCount} 份',
      _ => '',
    };

    final cloudStripLabel = switch (activeBackend) {
      CloudBackendType.none => '云同步：未启用',
      CloudBackendType.webdav => '云同步：WebDAV',
      CloudBackendType.s3 => '云同步：S3',
    };
    final backupModeLabel = effectiveIncludeAttachments ? '含图片' : '纯数据';

    final lastBackupText = lastBackupAsync.maybeWhen(
      data: (ms) => ms == null
          ? '尚未执行过备份'
          : '上次备份：${formatDateTime(DateTime.fromMillisecondsSinceEpoch(ms))}',
      orElse: () => '正在读取备份状态…',
    );

    final canSaveExternal =
        fileAccess.saveLocationCapability.state == CapabilityState.available;
    final canShareExternal =
        fileAccess.shareCapability.state == CapabilityState.available;
    final canBindExternalDir =
        fileAccess.externalBackupDirCapability.state ==
        CapabilityState.available;
    final canOpenExternalDir =
        isDesktop &&
        fileAccess.openDirectoryCapability.state == CapabilityState.available;

    final cardColor = _backupCardColor(theme);
    final cardShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(kTallyCardRadius),
    );
    final titleStyle = theme.textTheme.titleMedium?.copyWith(
      fontWeight: FontWeight.w600,
    );

    return Scaffold(
      key: const Key('backup_page'),
      appBar: AppBar(title: const Text('云同步与备份')),
      body: Column(
        children: [
          if (effectiveBusy)
            Material(
              key: const Key('webdav_transfer_progress'),
              elevation: 1,
              color: scheme.surfaceContainerHighest,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _progressLabel ??
                          (serviceSyncing ? '正在执行多端云同步…' : '正在处理…'),
                    ),
                    const SizedBox(height: 6),
                    LinearProgressIndicator(
                      value: _totalBytes > 0
                          ? _transferredBytes / _totalBytes
                          : null,
                    ),
                    if (_totalBytes > 0) ...[
                      const SizedBox(height: 4),
                      Text(
                        '${_formatSize(_transferredBytes)} / ${_formatSize(_totalBytes)}',
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: isDesktop ? 780 : double.infinity,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Top Compact Status & Strategy Bar
                      Card(
                        key: const Key('backup_status_strip'),
                        margin: EdgeInsets.zero,
                        elevation: 0,
                        surfaceTintColor: Colors.transparent,
                        clipBehavior: Clip.antiAlias,
                        shape: cardShape,
                        color: cardColor,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 10,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 4,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        _TonalPill(
                                          label: cloudStripLabel,
                                          backgroundColor: isActiveCloudReady
                                              ? scheme.primaryContainer
                                              : scheme.surfaceContainerHighest,
                                          foregroundColor: isActiveCloudReady
                                              ? scheme.onPrimaryContainer
                                              : scheme.onSurfaceVariant,
                                        ),
                                        _TonalPill(
                                          label: backupModeLabel,
                                          backgroundColor:
                                              tallyNestedSurfaceColor(scheme),
                                          foregroundColor:
                                              scheme.onSurfaceVariant,
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      lastBackupText,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              TallySoftButton(
                                key: const Key(
                                  'backup_open_strategy_sheet_button',
                                ),
                                compact: true,
                                onPressed: _openStrategySettingsSheet,
                                child: _singleLineText('同步与备份策略'),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),

                      // Card 1 — 多端云同步
                      Card(
                        key: const Key('cloud_sync_card'),
                        margin: EdgeInsets.zero,
                        elevation: 0,
                        surfaceTintColor: Colors.transparent,
                        clipBehavior: Clip.antiAlias,
                        shape: cardShape,
                        color: cardColor,
                        child: Padding(
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.baseline,
                                textBaseline: TextBaseline.alphabetic,
                                children: [
                                  Text('多端云同步', style: titleStyle),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      _buildSyncStatusSummary(
                                        settings: syncSettings,
                                        cursor: scopedCursor,
                                        isActiveReady: isActiveCloudReady,
                                      ),
                                      key: const Key(
                                        'cloud_sync_status_summary',
                                      ),
                                      textAlign: TextAlign.end,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                          ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 10),
                              SizedBox(
                                width: double.infinity,
                                child: SegmentedButton<CloudBackendType>(
                                  key: const Key('cloud_backend_selector'),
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
                                            EdgeInsets.symmetric(
                                              horizontal: 10,
                                            ),
                                          ),
                                        ),
                                  segments: <ButtonSegment<CloudBackendType>>[
                                    ButtonSegment<CloudBackendType>(
                                      value: CloudBackendType.none,
                                      label: _singleLineText('未启用'),
                                    ),
                                    ButtonSegment<CloudBackendType>(
                                      value: CloudBackendType.webdav,
                                      label: _singleLineText('WebDAV'),
                                    ),
                                    ButtonSegment<CloudBackendType>(
                                      value: CloudBackendType.s3,
                                      label: _singleLineText('S3 存储'),
                                    ),
                                  ],
                                  selected: <CloudBackendType>{activeBackend},
                                  onSelectionChanged: effectiveBusy
                                      ? null
                                      : (selected) =>
                                            _selectCloudBackend(selected.first),
                                ),
                              ),
                              if (activeBackend != CloudBackendType.none) ...[
                                const SizedBox(height: 10),
                                Row(
                                  children: [
                                    if (activeBackend ==
                                        CloudBackendType.webdav)
                                      Expanded(
                                        child: TallySoftButton(
                                          key: const Key(
                                            'open_webdav_config_button',
                                          ),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 10,
                                          ),
                                          onPressed: effectiveBusy
                                              ? null
                                              : () => _openWebDavConfig(
                                                  davConfig,
                                                ),
                                          child: _singleLineText('WebDAV 配置'),
                                        ),
                                      )
                                    else
                                      Expanded(
                                        child: TallySoftButton(
                                          key: const Key(
                                            'open_s3_config_button',
                                          ),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 10,
                                          ),
                                          onPressed: effectiveBusy
                                              ? null
                                              : () => _openS3Config(s3Config),
                                          child: _singleLineText('S3 配置'),
                                        ),
                                      ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: FilledButton(
                                        key: const Key('cloud_sync_now_button'),
                                        style: FilledButton.styleFrom(
                                          elevation: 0,
                                          shadowColor: Colors.transparent,
                                          surfaceTintColor: Colors.transparent,
                                          minimumSize: Size(
                                            0,
                                            isDesktop ? 40 : 42,
                                          ),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 10,
                                          ),
                                          shape: RoundedRectangleBorder(
                                            borderRadius: BorderRadius.circular(
                                              kTallyNestedRadius,
                                            ),
                                          ),
                                        ),
                                        onPressed:
                                            !effectiveBusy && isActiveCloudReady
                                            ? _handleSyncNow
                                            : null,
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            if (effectiveBusy)
                                              const SizedBox(
                                                width: 14,
                                                height: 14,
                                                child:
                                                    CircularProgressIndicator(
                                                      strokeWidth: 2,
                                                    ),
                                              )
                                            else
                                              const Icon(Icons.sync, size: 16),
                                            const SizedBox(width: 4),
                                            Flexible(
                                              child: _singleLineText(
                                                effectiveBusy ? '同步中…' : '立即同步',
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                              if (isActiveCloudReady &&
                                  (backoffState.isAuthCircuitOpen ||
                                      backoffState.nextRetryAtMs != null)) ...[
                                const SizedBox(height: 10),
                                Container(
                                  key: const Key('cloud_sync_backoff_banner'),
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: backoffState.isAuthCircuitOpen
                                        ? scheme.errorContainer
                                        : tallyNestedSurfaceColor(scheme),
                                    borderRadius: BorderRadius.circular(
                                      kTallyNestedRadius,
                                    ),
                                  ),
                                  child: Text(
                                    backoffState.isAuthCircuitOpen
                                        ? '云端鉴权异常已暂停后台自动重试：${backoffState.lastFailureMessage ?? '请检查密钥或账号密码'}。修复配置或点击「立即同步」后恢复。'
                                        : '云端繁忙或网络波动，后台自动同步退避等待中${backoffState.nextRetryAtMs != null ? '（下次重试 ${formatDateTime(DateTime.fromMillisecondsSinceEpoch(backoffState.nextRetryAtMs!))}）' : ''}。可随时点击「立即同步」手动重试。',
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: backoffState.isAuthCircuitOpen
                                          ? scheme.onErrorContainer
                                          : scheme.onSurface,
                                    ),
                                  ),
                                ),
                              ],
                              if (hasPersistentConflict) ...[
                                const SizedBox(height: 10),
                                Container(
                                  key: const Key('cloud_sync_conflict_banner'),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 8,
                                  ),
                                  decoration: BoxDecoration(
                                    color: scheme.errorContainer,
                                    borderRadius: BorderRadius.circular(
                                      kTallyNestedRadius,
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          '检测到同步冲突，本机快照已保护存为 ${activeConflictFileName ?? ''}',
                                          style: theme.textTheme.bodySmall
                                              ?.copyWith(
                                                color: scheme.onErrorContainer,
                                              ),
                                        ),
                                      ),
                                      TextButton(
                                        key: const Key(
                                          'reopen_conflict_dialog_button',
                                        ),
                                        onPressed: effectiveBusy
                                            ? null
                                            : () =>
                                                  _showConflictResolutionDialog(
                                                    effectivePendingConflict,
                                                    fallbackBackupFileName:
                                                        activeConflictFileName,
                                                  ),
                                        child: const Text('处理冲突'),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),

                      // Card 2 — 本地备份（.tally）
                      Card(
                        margin: EdgeInsets.zero,
                        elevation: 0,
                        surfaceTintColor: Colors.transparent,
                        clipBehavior: Clip.antiAlias,
                        shape: cardShape,
                        color: cardColor,
                        child: Padding(
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('本地备份（.tally）', style: titleStyle),
                              const SizedBox(height: 8),
                              _buildExternalBackupDirRow(
                                context: context,
                                binding: externalBinding,
                                needsRebind: externalNeedsRebind,
                                effectiveBusy: effectiveBusy,
                                canBind: canBindExternalDir,
                                canOpenFolder: canOpenExternalDir,
                              ),
                              const SizedBox(height: 10),
                              Builder(
                                builder: (context) {
                                  final isNarrow =
                                      MediaQuery.sizeOf(context).width < 420;
                                  final showShare =
                                      !isDesktop || canShareExternal;
                                  final createBtn = TallySoftButton(
                                    key: const Key(
                                      'local_backup_create_button',
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 10,
                                    ),
                                    onPressed: effectiveBusy
                                        ? null
                                        : _handleCreateLocalBackup,
                                    child: _singleLineText('新建备份'),
                                  );
                                  final importBtn = TallySoftButton(
                                    key: const Key(
                                      'local_backup_import_button',
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 10,
                                    ),
                                    onPressed: effectiveBusy
                                        ? null
                                        : _handleImportAndRestore,
                                    child: _singleLineText('导入恢复'),
                                  );
                                  final exportBtn = TallySoftButton(
                                    key: const Key(
                                      'local_backup_export_button',
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 10,
                                    ),
                                    onPressed: !effectiveBusy && canSaveExternal
                                        ? _handleExportSaveAs
                                        : null,
                                    child: _singleLineText('导出文件'),
                                  );
                                  final shareBtn = showShare
                                      ? TallySoftButton(
                                          key: const Key(
                                            'local_backup_share_button',
                                          ),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 10,
                                          ),
                                          onPressed:
                                              !effectiveBusy && canShareExternal
                                              ? _handleShareBackup
                                              : null,
                                          child: _singleLineText('系统分享'),
                                        )
                                      : null;
                                  if (isNarrow) {
                                    return Column(
                                      children: [
                                        Row(
                                          children: [
                                            Expanded(child: createBtn),
                                            const SizedBox(width: 8),
                                            Expanded(child: importBtn),
                                          ],
                                        ),
                                        const SizedBox(height: 8),
                                        Row(
                                          children: [
                                            Expanded(child: exportBtn),
                                            if (shareBtn != null) ...[
                                              const SizedBox(width: 8),
                                              Expanded(child: shareBtn),
                                            ],
                                          ],
                                        ),
                                      ],
                                    );
                                  }
                                  return Row(
                                    children: [
                                      Expanded(child: createBtn),
                                      const SizedBox(width: 6),
                                      Expanded(child: importBtn),
                                      const SizedBox(width: 6),
                                      Expanded(child: exportBtn),
                                      if (shareBtn != null) ...[
                                        const SizedBox(width: 6),
                                        Expanded(child: shareBtn),
                                      ],
                                    ],
                                  );
                                },
                              ),
                              const SizedBox(height: 10),
                              localListAsync.when(
                                loading: () => const Padding(
                                  padding: EdgeInsets.all(12),
                                  child: Center(
                                    child: CircularProgressIndicator(),
                                  ),
                                ),
                                error: (e, _) => Text(safeMessage(e)),
                                data: (items) {
                                  if (items.isEmpty) {
                                    return Padding(
                                      key: const Key('local_backups_empty'),
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 6,
                                      ),
                                      child: Text(
                                        '暂无应用内本地备份',
                                        style: theme.textTheme.bodySmall
                                            ?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                            ),
                                      ),
                                    );
                                  }
                                  final inlineItems = items
                                      .take(_maxInlineBackupItems)
                                      .toList();
                                  return Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      for (final item in inlineItems)
                                        ListTile(
                                          key: Key(
                                            'local_backup_item_${item.fileName}',
                                          ),
                                          dense: true,
                                          contentPadding: EdgeInsets.zero,
                                          title: Row(
                                            children: [
                                              if (isConflictBackupFileName(
                                                item.fileName,
                                              )) ...[
                                                const ConflictBackupBadge(),
                                                const SizedBox(width: 6),
                                              ],
                                              Expanded(
                                                child: Text(
                                                  item.fileName,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                ),
                                              ),
                                            ],
                                          ),
                                          subtitle: Text(
                                            <String>[
                                              '${formatDateTime(DateTime.fromMillisecondsSinceEpoch(item.modifiedAtMs))} · ${_formatSize(item.sizeBytes)}',
                                              if (item.manifest != null)
                                                _formatManifestSummary(
                                                  item.manifest,
                                                ),
                                            ].join('\n'),
                                          ),
                                          isThreeLine: item.manifest != null,
                                          trailing: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              TextButton(
                                                key: Key(
                                                  'local_restore_${item.fileName}',
                                                ),
                                                style: TextButton.styleFrom(
                                                  visualDensity:
                                                      VisualDensity.compact,
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 8,
                                                      ),
                                                ),
                                                onPressed: effectiveBusy
                                                    ? null
                                                    : () =>
                                                          _handleRestoreLocalItem(
                                                            item,
                                                          ),
                                                child: const Text('恢复'),
                                              ),
                                              IconButton(
                                                key: Key(
                                                  'local_delete_${item.fileName}',
                                                ),
                                                visualDensity:
                                                    VisualDensity.compact,
                                                tooltip: '删除',
                                                onPressed: effectiveBusy
                                                    ? null
                                                    : () =>
                                                          _handleDeleteLocalItem(
                                                            item,
                                                          ),
                                                icon: const Icon(
                                                  Icons.delete_outline,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      const SizedBox(height: 6),
                                      SizedBox(
                                        width: double.infinity,
                                        child: TallySoftButton.icon(
                                          key: const Key(
                                            'open_all_local_backups_button',
                                          ),
                                          onPressed: effectiveBusy
                                              ? null
                                              : _openLocalBackupHistoryDialog,
                                          icon: const Icon(
                                            Icons.manage_search_rounded,
                                            size: 18,
                                          ),
                                          label: _singleLineText(
                                            '查看全部（共 ${items.length} 份）/ 批量管理',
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
                      ),
                      if (activeBackend != CloudBackendType.none) ...[
                        const SizedBox(height: 12),

                        // Card 3 — 云端历史版本备份
                        Card(
                          margin: EdgeInsets.zero,
                          elevation: 0,
                          surfaceTintColor: Colors.transparent,
                          clipBehavior: Clip.antiAlias,
                          shape: cardShape,
                          color: cardColor,
                          child: Padding(
                            padding: const EdgeInsets.all(14),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Builder(
                                  builder: (context) {
                                    final isNarrow =
                                        MediaQuery.sizeOf(context).width < 420;
                                    final statusPill = _TonalPill(
                                      key: const Key('webdav_status_badge'),
                                      label: activeBadgeText,
                                      backgroundColor: isActiveCloudReady
                                          ? scheme.primaryContainer
                                          : scheme.surfaceContainerHighest,
                                      foregroundColor: isActiveCloudReady
                                          ? scheme.onPrimaryContainer
                                          : scheme.onSurfaceVariant,
                                    );
                                    final uploadBtn = TallySoftButton(
                                      key: const Key(
                                        'webdav_backup_now_button',
                                      ),
                                      compact: !isNarrow,
                                      padding: isNarrow
                                          ? const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 9,
                                            )
                                          : null,
                                      onPressed:
                                          !effectiveBusy && isActiveCloudReady
                                          ? () => _handleCloudBackupUpload(
                                              activeBackend,
                                            )
                                          : null,
                                      child: _singleLineText('立即云备份'),
                                    );
                                    final refreshBtn = TallySoftButton(
                                      key: const Key('webdav_refresh_button'),
                                      compact: !isNarrow,
                                      padding: isNarrow
                                          ? const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 9,
                                            )
                                          : null,
                                      onPressed:
                                          !effectiveBusy && isActiveCloudReady
                                          ? _refreshAfterBackupChange
                                          : null,
                                      child: _singleLineText('刷新'),
                                    );
                                    if (isNarrow) {
                                      return Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            children: [
                                              Flexible(
                                                child: Text(
                                                  '云端历史备份',
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: titleStyle,
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                              statusPill,
                                            ],
                                          ),
                                          if (activeCloudSubtitle
                                              .isNotEmpty) ...[
                                            const SizedBox(height: 4),
                                            Text(
                                              activeCloudSubtitle,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: theme.textTheme.bodySmall
                                                  ?.copyWith(
                                                    color:
                                                        scheme.onSurfaceVariant,
                                                  ),
                                            ),
                                          ],
                                          const SizedBox(height: 10),
                                          Row(
                                            children: [
                                              Expanded(child: uploadBtn),
                                              const SizedBox(width: 8),
                                              Expanded(child: refreshBtn),
                                            ],
                                          ),
                                        ],
                                      );
                                    }
                                    return Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Expanded(
                                              child: Row(
                                                children: [
                                                  Flexible(
                                                    child: Text(
                                                      '云端历史备份',
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: titleStyle,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 8),
                                                  statusPill,
                                                ],
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                uploadBtn,
                                                const SizedBox(width: 6),
                                                refreshBtn,
                                              ],
                                            ),
                                          ],
                                        ),
                                        if (activeCloudSubtitle.isNotEmpty) ...[
                                          const SizedBox(height: 4),
                                          Text(
                                            activeCloudSubtitle,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.bodySmall
                                                ?.copyWith(
                                                  color:
                                                      scheme.onSurfaceVariant,
                                                ),
                                          ),
                                        ],
                                      ],
                                    );
                                  },
                                ),
                                const SizedBox(height: 10),
                                if (!isActiveCloudReady)
                                  Padding(
                                    key: const Key('webdav_unconfigured_hint'),
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 6,
                                    ),
                                    child: Text(
                                      activeBackend == CloudBackendType.s3
                                          ? 'S3 对象存储尚未完成配置，请点击上方「S3 配置」。'
                                          : 'WebDAV 尚未完成配置，请点击上方「WebDAV 配置」。',
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                          ),
                                    ),
                                  )
                                else
                                  remoteListAsync.when(
                                    loading: () => const Padding(
                                      padding: EdgeInsets.all(12),
                                      child: Center(
                                        child: CircularProgressIndicator(),
                                      ),
                                    ),
                                    error: (e, _) => Text(safeMessage(e)),
                                    data: (items) {
                                      if (items.isEmpty) {
                                        return Padding(
                                          key: const Key(
                                            'webdav_backups_empty',
                                          ),
                                          padding: const EdgeInsets.symmetric(
                                            vertical: 6,
                                          ),
                                          child: Text(
                                            '远端目录暂无备份文件',
                                            style: theme.textTheme.bodySmall
                                                ?.copyWith(
                                                  color:
                                                      scheme.onSurfaceVariant,
                                                ),
                                          ),
                                        );
                                      }
                                      final inlineItems = items
                                          .take(_maxInlineBackupItems)
                                          .toList();
                                      return Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          for (final item in inlineItems)
                                            ListTile(
                                              key: Key(
                                                'webdav_backup_item_${item.fileName}',
                                              ),
                                              dense: true,
                                              contentPadding: EdgeInsets.zero,
                                              title: Row(
                                                children: [
                                                  if (isConflictBackupFileName(
                                                    item.fileName,
                                                  )) ...[
                                                    const ConflictBackupBadge(),
                                                    const SizedBox(width: 6),
                                                  ],
                                                  Expanded(
                                                    child: Text(
                                                      item.fileName,
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                              subtitle: Text(
                                                isConflictBackupFileName(
                                                      item.fileName,
                                                    )
                                                    ? '${formatDateTime(DateTime.fromMillisecondsSinceEpoch(item.modifiedAtMs))} · ${_formatSize(item.sizeBytes)} · 冲突保护快照'
                                                    : '${formatDateTime(DateTime.fromMillisecondsSinceEpoch(item.modifiedAtMs))} · ${_formatSize(item.sizeBytes)}',
                                              ),
                                              trailing: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  TextButton(
                                                    key: Key(
                                                      'webdav_restore_${item.fileName}',
                                                    ),
                                                    style: TextButton.styleFrom(
                                                      visualDensity:
                                                          VisualDensity.compact,
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                            horizontal: 8,
                                                          ),
                                                    ),
                                                    onPressed: effectiveBusy
                                                        ? null
                                                        : () =>
                                                              _handleRestoreCloudItem(
                                                                item,
                                                                activeBackend,
                                                              ),
                                                    child: const Text('恢复'),
                                                  ),
                                                  IconButton(
                                                    key: Key(
                                                      'webdav_delete_${item.fileName}',
                                                    ),
                                                    visualDensity:
                                                        VisualDensity.compact,
                                                    tooltip: '删除',
                                                    onPressed: effectiveBusy
                                                        ? null
                                                        : () =>
                                                              _handleDeleteCloudItem(
                                                                item,
                                                                activeBackend,
                                                              ),
                                                    icon: const Icon(
                                                      Icons.delete_outline,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          const SizedBox(height: 6),
                                          SizedBox(
                                            width: double.infinity,
                                            child: TallySoftButton.icon(
                                              key: const Key(
                                                'open_all_cloud_backups_button',
                                              ),
                                              onPressed: effectiveBusy
                                                  ? null
                                                  : () =>
                                                        _openCloudBackupHistoryDialog(
                                                          activeBackend,
                                                        ),
                                              icon: const Icon(
                                                Icons.manage_search_rounded,
                                                size: 18,
                                              ),
                                              label: _singleLineText(
                                                '查看全部（共 ${items.length} 份）/ 批量管理',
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
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TonalPill extends StatelessWidget {
  const _TonalPill({
    super.key,
    required this.label,
    required this.backgroundColor,
    required this.foregroundColor,
  });

  final String label;
  final Color backgroundColor;
  final Color foregroundColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        label,
        maxLines: 1,
        softWrap: false,
        style: theme.textTheme.labelSmall?.copyWith(
          color: foregroundColor,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _BackupStrategySettingsSheet extends ConsumerWidget {
  const _BackupStrategySettingsSheet({
    required this.isDesktop,
    required this.isPageBusy,
    required this.onToggleIncludeAttachments,
    required this.onUpdateQuickEntryVisibility,
    required this.onSaveSyncDeviceName,
    required this.onToggleAutoSync,
    required this.onUpdateCloudSyncTriggers,
    required this.onUpdateLocalAutoBackupPolicy,
    required this.onToggleAutoBackup,
    required this.onUpdateCloudBackupKeepCount,
  });

  static const List<int> _cloudKeepCountChoices = <int>[5, 10, 20, 30, 50];

  final bool isDesktop;
  final bool isPageBusy;
  final Future<void> Function(bool value) onToggleIncludeAttachments;
  final Future<void> Function({bool? showHome, bool? showMe})
  onUpdateQuickEntryVisibility;
  final Future<bool> Function(String nextName) onSaveSyncDeviceName;
  final Future<void> Function(bool value) onToggleAutoSync;
  final Future<void> Function({
    bool? syncOnStartup,
    bool? syncOnExit,
    bool? syncOnIdle,
    int? idleMinutes,
    bool? syncOnSchedule,
    int? scheduleIntervalMinutes,
  })
  onUpdateCloudSyncTriggers;
  final Future<void> Function(LocalAutoBackupPolicy nextPolicy)
  onUpdateLocalAutoBackupPolicy;
  final Future<void> Function(bool value) onToggleAutoBackup;
  final Future<void> Function(int keepCount) onUpdateCloudBackupKeepCount;

  static String _formatIntervalMinutes(int minutes) {
    if (minutes >= 60 && minutes % 60 == 0) {
      return '${minutes ~/ 60} 小时';
    }
    return '$minutes 分钟';
  }

  static CloudSyncSettings _readSyncSettings(
    WidgetRef ref,
    WebDavConfig davConfig,
  ) =>
      ref.watch(cloudSyncSettingsProvider).value ??
      CloudSyncSettings(
        backend: davConfig.isConfigured
            ? CloudBackendType.webdav
            : CloudBackendType.none,
        deviceId: 'pending',
      );

  static LocalAutoBackupPolicy _readLocalPolicy(WidgetRef ref) => ref
      .watch(localAutoBackupPolicyProvider)
      .maybeWhen(data: (p) => p, orElse: () => LocalAutoBackupPolicy.defaults);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final effectiveIsDesktop = isDesktop || DesktopAdaptive.isDesktop(context);

    final davConfig = ref
        .watch(webDavConfigProvider)
        .maybeWhen(data: (c) => c, orElse: WebDavConfig.unconfigured);
    final s3Config = ref
        .watch(s3ConfigProvider)
        .maybeWhen(data: (c) => c, orElse: S3Config.unconfigured);
    final syncSettings = _readSyncSettings(ref, davConfig);
    final localPolicy = _readLocalPolicy(ref);
    final serviceSyncing =
        ref.watch(cloudSyncInProgressProvider).value ?? false;
    final effectiveBusy = isPageBusy || serviceSyncing;

    final activeBackend = syncSettings.backend;
    final isActiveCloudReady = switch (activeBackend) {
      CloudBackendType.webdav => davConfig.isConfigured,
      CloudBackendType.s3 => s3Config.isConfigured,
      CloudBackendType.none => false,
    };
    final effectiveIncludeAttachments = switch (activeBackend) {
      CloudBackendType.s3 => s3Config.includeAttachments,
      CloudBackendType.webdav ||
      CloudBackendType.none => davConfig.includeAttachments,
    };
    final activeAutoBackupEnabled = switch (activeBackend) {
      CloudBackendType.s3 => s3Config.autoBackupEnabled,
      CloudBackendType.webdav => davConfig.autoBackupEnabled,
      CloudBackendType.none => false,
    };
    final rawCloudKeepCount = switch (activeBackend) {
      CloudBackendType.s3 => s3Config.keepCount,
      CloudBackendType.webdav || CloudBackendType.none => davConfig.keepCount,
    };
    final activeCloudKeepCount = rawCloudKeepCount > 0
        ? rawCloudKeepCount
        : defaultWebDavKeepCount;
    final showCloudSubTriggers =
        isActiveCloudReady && syncSettings.autoSyncEnabled;

    return TallyInlineStackModal(
      key: const Key('backup_strategy_sheet'),
      rootTitle: '同步与备份策略',
      bodyBuilder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // 1. 备份内容与入口
          TallySettingsSection(
            title: effectiveIsDesktop ? '备份内容' : '备份内容与入口',
            children: [
              TallySwitchRow(
                switchKey: const Key('include_attachments_switch'),
                title: '包含账单图片附件',
                subtitle: effectiveIncludeAttachments
                    ? '同时备份账单图片附件'
                    : '仅备份账务数据，不含图片',
                value: effectiveIncludeAttachments,
                enabled: !effectiveBusy,
                onChanged: effectiveBusy ? null : onToggleIncludeAttachments,
              ),
              if (!effectiveIsDesktop) ...[
                TallySwitchRow(
                  switchKey: const Key('backup_show_home_quick_entry_switch'),
                  title: '明细页顶栏快捷按钮',
                  subtitle: '在明细页右上角显示同步与备份图标按钮',
                  value: syncSettings.showHomeQuickEntry,
                  enabled: !effectiveBusy,
                  onChanged: effectiveBusy
                      ? null
                      : (v) => onUpdateQuickEntryVisibility(showHome: v),
                ),
                TallySwitchRow(
                  switchKey: const Key('backup_show_me_quick_entry_switch'),
                  title: '更多页顶部快捷卡片',
                  subtitle: '在更多页顶部常驻一键同步与备份卡片',
                  value: syncSettings.showMeQuickEntry,
                  enabled: !effectiveBusy,
                  onChanged: effectiveBusy
                      ? null
                      : (v) => onUpdateQuickEntryVisibility(showMe: v),
                ),
              ],
            ],
          ),
          const SizedBox(height: 16),

          // 2. 云同步
          TallySettingsSection.cards(
            title: '云同步',
            caption: !isActiveCloudReady ? '配置并启用 WebDAV 或 S3 后可开启自动云同步' : null,
            cards: [
              TallySettingsCard(
                children: [
                  TallySwitchRow(
                    switchKey: const Key('auto_cloud_sync_switch'),
                    title: '自动多端同步策略',
                    subtitle: '按需独立开启各自动同步时机，未开启时不会后台联网',
                    value: showCloudSubTriggers,
                    enabled: !effectiveBusy && isActiveCloudReady,
                    onChanged: !effectiveBusy && isActiveCloudReady
                        ? onToggleAutoSync
                        : null,
                  ),
                  if (showCloudSubTriggers) ...[
                    TallySwitchRow(
                      switchKey: const Key('cloud_sync_trigger_startup'),
                      title: '启动 / 窗口激活时自动同步',
                      subtitle: '桌面获焦或回到前台时自动拉取或推送，预防多端陈旧冲突',
                      value: syncSettings.syncOnStartup,
                      enabled: !effectiveBusy && isActiveCloudReady,
                      onChanged: !effectiveBusy && isActiveCloudReady
                          ? (v) => onUpdateCloudSyncTriggers(syncOnStartup: v)
                          : null,
                    ),
                    TallySwitchRow(
                      switchKey: const Key('cloud_sync_trigger_exit'),
                      title: '退出 / 切入后台时自动同步',
                      subtitle: '切入后台或桌面关窗时自动同步（超时 5 秒自动跳过，断网不影响关窗）',
                      value: syncSettings.syncOnExit,
                      enabled: !effectiveBusy && isActiveCloudReady,
                      onChanged: !effectiveBusy && isActiveCloudReady
                          ? (v) => onUpdateCloudSyncTriggers(syncOnExit: v)
                          : null,
                    ),
                  ],
                ],
              ),
              TallySettingsCard(
                children: [
                  if (showCloudSubTriggers) ...[
                    TallyValueNavRow(
                      rowKey: const Key('cloud_sync_idle_minutes_selector'),
                      title: '记账变更静置后自动同步',
                      subtitle: '连续记账结束后静置指定时长合并推送一次',
                      value: syncSettings.syncOnIdle
                          ? '${syncSettings.idleMinutes} 分钟'
                          : '已关闭',
                      enabled: !effectiveBusy && isActiveCloudReady,
                      subPageBuilder: (_) => TallyInlineSubPage(
                        id: 'cloud-sync-idle',
                        title: '记账变更静置后自动同步',
                        builder: (_) => Consumer(
                          builder: (context, ref, _) {
                            final liveDav = ref
                                .watch(webDavConfigProvider)
                                .maybeWhen(
                                  data: (c) => c,
                                  orElse: WebDavConfig.unconfigured,
                                );
                            final liveSync = _readSyncSettings(ref, liveDav);
                            final options = <int>{
                              ...autoIdleMinutesChoices,
                              liveSync.idleMinutes,
                            }.toList()..sort();
                            return TallyOptionListPage<int?>(
                              selectedValue: liveSync.syncOnIdle
                                  ? liveSync.idleMinutes
                                  : null,
                              options: [
                                const TallyOptionItem<int?>(
                                  value: null,
                                  label: '已关闭',
                                  subtitle: '不按静置时长触发自动同步',
                                ),
                                for (final m in options)
                                  TallyOptionItem<int?>(
                                    value: m,
                                    label: '$m 分钟',
                                  ),
                              ],
                              onSelected: (val) {
                                if (val == null) {
                                  onUpdateCloudSyncTriggers(syncOnIdle: false);
                                } else {
                                  onUpdateCloudSyncTriggers(
                                    syncOnIdle: true,
                                    idleMinutes: val,
                                  );
                                }
                              },
                            );
                          },
                        ),
                      ),
                    ),
                    TallyValueNavRow(
                      rowKey: const Key(
                        'cloud_sync_schedule_interval_selector',
                      ),
                      title: '定时周期自动同步',
                      subtitle: '应用运行期间按固定间隔自动检查同步',
                      value: syncSettings.syncOnSchedule
                          ? _formatIntervalMinutes(
                              syncSettings.scheduleIntervalMinutes,
                            )
                          : '已关闭',
                      enabled: !effectiveBusy && isActiveCloudReady,
                      subPageBuilder: (_) => TallyInlineSubPage(
                        id: 'cloud-sync-schedule',
                        title: '定时周期自动同步',
                        builder: (_) => Consumer(
                          builder: (context, ref, _) {
                            final liveDav = ref
                                .watch(webDavConfigProvider)
                                .maybeWhen(
                                  data: (c) => c,
                                  orElse: WebDavConfig.unconfigured,
                                );
                            final liveSync = _readSyncSettings(ref, liveDav);
                            final options = <int>{
                              ...cloudScheduleIntervalMinutesChoices,
                              liveSync.scheduleIntervalMinutes,
                            }.toList()..sort();
                            return TallyOptionListPage<int?>(
                              selectedValue: liveSync.syncOnSchedule
                                  ? liveSync.scheduleIntervalMinutes
                                  : null,
                              options: [
                                const TallyOptionItem<int?>(
                                  value: null,
                                  label: '已关闭',
                                  subtitle: '不按固定周期触发自动同步',
                                ),
                                for (final m in options)
                                  TallyOptionItem<int?>(
                                    value: m,
                                    label: _formatIntervalMinutes(m),
                                  ),
                              ],
                              onSelected: (val) {
                                if (val == null) {
                                  onUpdateCloudSyncTriggers(
                                    syncOnSchedule: false,
                                  );
                                } else {
                                  onUpdateCloudSyncTriggers(
                                    syncOnSchedule: true,
                                    scheduleIntervalMinutes: val,
                                  );
                                }
                              },
                            );
                          },
                        ),
                      ),
                    ),
                  ],
                  KeyedSubtree(
                    key: const Key('cloud_sync_device_name_row'),
                    child: TallyValueNavRow(
                      rowKey: const Key('edit_sync_device_name_button'),
                      title: '本机设备标识',
                      value: syncSettings.deviceName,
                      enabled: !effectiveBusy,
                      subPageBuilder: (_) => TallyInlineSubPage(
                        id: 'rename-device',
                        title: '修改本机设备标识',
                        builder: (_) => _RenameSyncDeviceSubPage(
                          initialName: syncSettings.deviceName,
                          onSave: onSaveSyncDeviceName,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 16),

          // 3. 云端自动备份
          TallySettingsSection.cards(
            title: '云端自动备份',
            caption: !isActiveCloudReady
                ? '配置并启用 WebDAV 或 S3 后可开启自动云端归档'
                : null,
            cards: [
              TallySettingsCard(
                children: [
                  TallySwitchRow(
                    switchKey: const Key('auto_backup_switch'),
                    title: '24 小时自动云端归档备份',
                    subtitle: '距上次云端备份满 24 小时且本地有新账单变动时自动上传',
                    value: isActiveCloudReady && activeAutoBackupEnabled,
                    enabled: !effectiveBusy && isActiveCloudReady,
                    onChanged: !effectiveBusy && isActiveCloudReady
                        ? onToggleAutoBackup
                        : null,
                  ),
                ],
              ),
              TallySettingsCard(
                children: [
                  TallyValueNavRow(
                    rowKey: const Key('cloud_backup_keep_count_selector'),
                    title: '云端备份保留份数',
                    value: '$activeCloudKeepCount 份',
                    enabled: !effectiveBusy && isActiveCloudReady,
                    subPageBuilder: (_) => TallyInlineSubPage(
                      id: 'cloud-backup-keep-count',
                      title: '云端备份保留份数',
                      builder: (_) => Consumer(
                        builder: (context, ref, _) {
                          final liveDav = ref
                              .watch(webDavConfigProvider)
                              .maybeWhen(
                                data: (c) => c,
                                orElse: WebDavConfig.unconfigured,
                              );
                          final liveS3 = ref
                              .watch(s3ConfigProvider)
                              .maybeWhen(
                                data: (c) => c,
                                orElse: S3Config.unconfigured,
                              );
                          final liveSync = _readSyncSettings(ref, liveDav);
                          final rawKeep = switch (liveSync.backend) {
                            CloudBackendType.s3 => liveS3.keepCount,
                            CloudBackendType.webdav ||
                            CloudBackendType.none => liveDav.keepCount,
                          };
                          final currentKeep = rawKeep > 0
                              ? rawKeep
                              : defaultWebDavKeepCount;
                          final options = <int>{
                            ..._cloudKeepCountChoices,
                            currentKeep,
                          }.toList()..sort();
                          return TallyOptionListPage<int>(
                            selectedValue: currentKeep,
                            options: [
                              for (final n in options)
                                TallyOptionItem<int>(value: n, label: '$n 份'),
                            ],
                            onSelected: onUpdateCloudBackupKeepCount,
                          );
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 16),

          // 4. 本地自动备份
          TallySettingsSection.cards(
            title: '本地自动备份',
            cards: [
              TallySettingsCard(
                children: [
                  TallySwitchRow(
                    switchKey: const Key('local_backup_trigger_startup'),
                    title: '启动 App 时自动备份',
                    subtitle: '仅在本地账务数据有变更时生成新快照',
                    value: localPolicy.backupOnStartup,
                    enabled: !effectiveBusy,
                    onChanged: effectiveBusy
                        ? null
                        : (v) => onUpdateLocalAutoBackupPolicy(
                            localPolicy.copyWith(backupOnStartup: v),
                          ),
                  ),
                  TallySwitchRow(
                    switchKey: const Key('local_backup_trigger_exit'),
                    title: '退出 / 切入后台时自动备份',
                    subtitle: '切入后台或关闭桌面窗口时保存变更快照',
                    value: localPolicy.backupOnExit,
                    enabled: !effectiveBusy,
                    onChanged: effectiveBusy
                        ? null
                        : (v) => onUpdateLocalAutoBackupPolicy(
                            localPolicy.copyWith(backupOnExit: v),
                          ),
                  ),
                ],
              ),
              TallySettingsCard(
                children: [
                  TallyValueNavRow(
                    rowKey: const Key('local_backup_idle_minutes_selector'),
                    title: '记账变更静置后自动备份',
                    subtitle: '连续记账结束后静置指定分钟数自动打包备份',
                    value: localPolicy.backupOnIdle
                        ? '${localPolicy.idleMinutes} 分钟'
                        : '已关闭',
                    enabled: !effectiveBusy,
                    subPageBuilder: (_) => TallyInlineSubPage(
                      id: 'local-backup-idle',
                      title: '记账变更静置后自动备份',
                      builder: (_) => Consumer(
                        builder: (context, ref, _) {
                          final livePolicy = _readLocalPolicy(ref);
                          final options = <int>{
                            ...autoIdleMinutesChoices,
                            livePolicy.idleMinutes,
                          }.toList()..sort();
                          return TallyOptionListPage<int?>(
                            selectedValue: livePolicy.backupOnIdle
                                ? livePolicy.idleMinutes
                                : null,
                            options: [
                              const TallyOptionItem<int?>(
                                value: null,
                                label: '已关闭',
                                subtitle: '不按静置时长触发本地备份',
                              ),
                              for (final m in options)
                                TallyOptionItem<int?>(value: m, label: '$m 分钟'),
                            ],
                            onSelected: (val) {
                              if (val == null) {
                                onUpdateLocalAutoBackupPolicy(
                                  livePolicy.copyWith(backupOnIdle: false),
                                );
                              } else {
                                onUpdateLocalAutoBackupPolicy(
                                  livePolicy.copyWith(
                                    backupOnIdle: true,
                                    idleMinutes: val,
                                  ),
                                );
                              }
                            },
                          );
                        },
                      ),
                    ),
                  ),
                  TallyValueNavRow(
                    rowKey: const Key(
                      'local_backup_schedule_interval_selector',
                    ),
                    title: '定时周期自动备份',
                    subtitle: '距上次本地备份满设定周期且有数据变更时生成',
                    value: localPolicy.backupOnSchedule
                        ? _formatIntervalMinutes(
                            localPolicy.scheduleIntervalMinutes,
                          )
                        : '已关闭',
                    enabled: !effectiveBusy,
                    subPageBuilder: (_) => TallyInlineSubPage(
                      id: 'local-backup-schedule',
                      title: '定时周期自动备份',
                      builder: (_) => Consumer(
                        builder: (context, ref, _) {
                          final livePolicy = _readLocalPolicy(ref);
                          final options = <int>{
                            ...localScheduleIntervalMinutesChoices,
                            livePolicy.scheduleIntervalMinutes,
                          }.toList()..sort();
                          return TallyOptionListPage<int?>(
                            selectedValue: livePolicy.backupOnSchedule
                                ? livePolicy.scheduleIntervalMinutes
                                : null,
                            options: [
                              const TallyOptionItem<int?>(
                                value: null,
                                label: '已关闭',
                                subtitle: '不按固定周期触发本地备份',
                              ),
                              for (final m in options)
                                TallyOptionItem<int?>(
                                  value: m,
                                  label: _formatIntervalMinutes(m),
                                ),
                            ],
                            onSelected: (val) {
                              if (val == null) {
                                onUpdateLocalAutoBackupPolicy(
                                  livePolicy.copyWith(backupOnSchedule: false),
                                );
                              } else {
                                onUpdateLocalAutoBackupPolicy(
                                  livePolicy.copyWith(
                                    backupOnSchedule: true,
                                    scheduleIntervalMinutes: val,
                                  ),
                                );
                              }
                            },
                          );
                        },
                      ),
                    ),
                  ),
                  TallyValueNavRow(
                    rowKey: const Key('local_backup_keep_count_selector'),
                    title: '本地备份保留份数',
                    value: '${localPolicy.keepCount} 份',
                    enabled: !effectiveBusy,
                    subPageBuilder: (_) => TallyInlineSubPage(
                      id: 'local-backup-keep-count',
                      title: '本地备份保留份数',
                      builder: (_) => Consumer(
                        builder: (context, ref, _) {
                          final livePolicy = _readLocalPolicy(ref);
                          final options = <int>{
                            ...localBackupKeepCountChoices,
                            livePolicy.keepCount,
                          }.toList()..sort();
                          return TallyOptionListPage<int>(
                            selectedValue: livePolicy.keepCount,
                            options: [
                              for (final n in options)
                                TallyOptionItem<int>(value: n, label: '$n 份'),
                            ],
                            onSelected: (val) => onUpdateLocalAutoBackupPolicy(
                              livePolicy.copyWith(keepCount: val),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 14),
          Padding(
            key: const Key('cloud_sync_single_device_notice'),
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              '建议单设备主力记账，换设备前先同步；产生冲突时会自动另存本机冲突快照供对比选择。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

Color _backupCardColor(ThemeData theme) {
  final scheme = theme.colorScheme;
  return theme.brightness == Brightness.dark
      ? scheme.surfaceContainerLow
      : Color.lerp(scheme.surfaceContainerLow, scheme.surfaceContainer, 0.55)!;
}

final class _RenameSyncDeviceSubPage extends StatefulWidget {
  const _RenameSyncDeviceSubPage({
    required this.initialName,
    required this.onSave,
  });

  final String initialName;
  final Future<bool> Function(String nextName) onSave;

  @override
  State<_RenameSyncDeviceSubPage> createState() =>
      _RenameSyncDeviceSubPageState();
}

final class _RenameSyncDeviceSubPageState
    extends State<_RenameSyncDeviceSubPage> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialName,
  );
  bool _saving = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    setState(() => _saving = true);
    final ok = await widget.onSave(_controller.text);
    if (!mounted) return;
    setState(() => _saving = false);
    if (ok) {
      TallyInlineStackScope.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      key: const Key('rename_sync_device_dialog'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        TallySettingsCard.child(
          child: TextField(
            key: const Key('sync_device_name_input'),
            controller: _controller,
            autofocus: true,
            enabled: !_saving,
            maxLength: 40,
            textInputAction: TextInputAction.done,
            decoration: const InputDecoration(
              labelText: '设备名称',
              hintText: '例如：家用台式机 / 随身手机',
            ),
            onSubmitted: (_) => _submit(),
          ),
        ),
        const SizedBox(height: 16),
        FilledButton(
          key: const Key('save_sync_device_name_button'),
          onPressed: _saving ? null : _submit,
          child: Text(_saving ? '保存中…' : '保存'),
        ),
      ],
    );
  }
}
