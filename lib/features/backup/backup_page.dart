import 'dart:async';
import 'dart:convert' show jsonDecode;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../core/failure.dart';
import '../../data/backup/s3_client.dart';
import '../../data/backup/tally_backup_service.dart';
import '../../data/backup/webdav_client.dart';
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
      'conflict_*.tally';

  return showDialog<SyncConflictResolution?>(
    context: context,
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

  static String _formatSampleBill(SyncConflictSampleBill bill) {
    final dt = formatDateTime(
      DateTime.fromMillisecondsSinceEpoch(bill.recordTime),
    );
    final amt = '${bill.currencyCode} ${formatMinor(bill.moneyMinor)}';
    final rem = bill.remark.trim().isEmpty ? '无备注' : bill.remark.trim();
    return '$dt · $amt · $rem';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final head = widget.conflict?.remoteHead;
    final cmp = _comparison;

    final remoteDesc = head != null
        ? '设备「${head.deviceName}」于 ${formatDateTime(DateTime.fromMillisecondsSinceEpoch(head.updatedAtMs))} 推送的版本 r${head.revision}（账单 ${head.recordCount} 条）'
        : (cmp != null && cmp.remoteRevision > 0
              ? '设备「${cmp.remoteDeviceName}」${cmp.remoteUpdatedAtMs != null ? '于 ${formatDateTime(DateTime.fromMillisecondsSinceEpoch(cmp.remoteUpdatedAtMs!))} ' : ''}推送的版本 r${cmp.remoteRevision}（账单 ${cmp.remoteRecordCount} 条）'
              : '云端新版本');

    return AlertDialog(
      key: const Key('cloud_sync_conflict_dialog'),
      title: const Text('检测到多端同步冲突'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: SingleChildScrollView(
          child: Column(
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
                            '  · ${_formatSampleBill(b)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                      const SizedBox(height: 12),
                      Text(
                        '云端（${cmp.remoteDeviceName}${cmp.remoteRevision > 0 ? ' · r${cmp.remoteRevision}' : ''}）',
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
                            '  · ${_formatSampleBill(b)}',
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
        ),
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
          _showMessage('多端数据已是最新（版本 r${outcome.revision}）');
        case CloudSyncStatus.pushed:
          setState(_clearPendingConflict);
          ref
            ..read(
              syncBackoffStateProvider.notifier,
            ).updateState(SyncBackoffState.healthy);
          if (outcome.didMerge) {
            await _refreshAfterRestore();
            _showMessage('已智能合并双端账单并同步（版本 r${outcome.revision}）');
          } else {
            _refreshAfterBackupChange();
            _showMessage('已推送最新快照至云端（版本 r${outcome.revision}）');
          }
        case CloudSyncStatus.pulled:
          setState(_clearPendingConflict);
          ref
            ..read(
              syncBackoffStateProvider.notifier,
            ).updateState(SyncBackoffState.healthy);
          await _refreshAfterRestore();
          _showMessage('已从云端同步最新数据（版本 r${outcome.revision}）');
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

  Future<void> _handleRenameSyncDevice(CloudSyncSettings current) async {
    final nextName = await showDialog<String?>(
      context: context,
      builder: (_) => _RenameSyncDeviceDialog(initialName: current.deviceName),
    );
    if (nextName == null || !mounted) return;
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.updateSyncDeviceName(nextName);
      if (!mounted) return;
      ref.invalidate(cloudSyncSettingsProvider);
      _showMessage('已更新本机标识：${nextName.trim()}');
    } catch (e) {
      _showMessage(safeMessage(e));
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
      message: '将先校验「${selected.name}」完整性，校验通过后覆盖当前全部 22 张业务数据表。',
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
      final manifest = await service.restoreFromBytes(
        selected.bytes,
        sourceFileName: selected.name,
      );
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
      final manifest = await service.restoreLocalBackup(item.fileName);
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
      final manifest = await service.restoreActiveCloudBackup(
        item.fileName,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            _transferredBytes = received;
            _totalBytes = total;
          });
        },
      );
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

  static String _formatIntervalMinutes(int minutes) {
    if (minutes >= 60 && minutes % 60 == 0) {
      return '${minutes ~/ 60} 小时';
    }
    return '$minutes 分钟';
  }

  Widget _buildExternalBackupDirBanner({
    required BuildContext context,
    required ExternalBackupDirBinding? binding,
    required bool needsRebind,
    required bool effectiveBusy,
    required bool canBind,
    required bool canOpenFolder,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    final Color bgColor;
    final Color borderColor;
    final Color fgColor;
    final IconData icon;
    final String messageText;
    final List<Widget> actions;

    if (needsRebind) {
      bgColor = scheme.errorContainer;
      borderColor = scheme.error.withValues(alpha: isDark ? 0.5 : 0.35);
      fgColor = scheme.onErrorContainer;
      icon = Icons.folder_off_outlined;
      final pathHint = binding == null ? '' : '（${binding.displayPath}）';
      messageText = '外部备份目录不可访问$pathHint，近期自动备份已回退保存在应用沙盒，请重新绑定以免卸载丢失。';
      actions = <Widget>[
        TallySoftButton(
          key: const Key('rebind_external_backup_dir_button'),
          compact: true,
          onPressed: !effectiveBusy && canBind
              ? _handleBindOrChangeExternalDir
              : null,
          child: _singleLineText('重新绑定'),
        ),
      ];
    } else if (binding != null) {
      bgColor = isDark
          ? scheme.secondaryContainer.withValues(alpha: 0.38)
          : scheme.secondaryContainer.withValues(alpha: 0.6);
      borderColor = scheme.secondary.withValues(alpha: isDark ? 0.45 : 0.28);
      fgColor = scheme.onSecondaryContainer;
      icon = Icons.folder_special_outlined;
      messageText = '外部安全目录：${binding.displayPath}';
      actions = <Widget>[
        if (canOpenFolder)
          TallySoftButton(
            key: const Key('open_external_backup_dir_button'),
            compact: true,
            onPressed: effectiveBusy ? null : _handleOpenExternalBackupDir,
            child: _singleLineText('打开文件夹'),
          ),
        TallySoftButton(
          key: const Key('change_external_backup_dir_button'),
          compact: true,
          onPressed: !effectiveBusy && canBind
              ? _handleBindOrChangeExternalDir
              : null,
          child: _singleLineText('更改目录'),
        ),
      ];
    } else {
      bgColor = isDark
          ? scheme.tertiaryContainer.withValues(alpha: 0.34)
          : scheme.tertiaryContainer.withValues(alpha: 0.62);
      borderColor = scheme.tertiary.withValues(alpha: isDark ? 0.45 : 0.3);
      fgColor = scheme.onTertiaryContainer;
      icon = Icons.folder_outlined;
      messageText = '尚未绑定外部目录：未绑定时备份保存在应用沙盒（卸载即清除），建议选择外部文件夹持久保存。';
      actions = <Widget>[
        TallySoftButton(
          key: const Key('bind_external_backup_dir_button'),
          compact: true,
          onPressed: !effectiveBusy && canBind
              ? _handleBindOrChangeExternalDir
              : null,
          child: _singleLineText('选择目录'),
        ),
      ];
    }

    return Container(
      key: const Key('external_backup_dir_banner'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderColor),
      ),
      child: LayoutBuilder(
        builder: (ctx, constraints) {
          final textWidget = Text(
            messageText,
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: fgColor,
              height: 1.35,
              fontWeight: binding != null && !needsRebind
                  ? FontWeight.w600
                  : null,
            ),
          );

          if (constraints.maxWidth >= 460) {
            return Row(
              children: [
                Icon(icon, size: 18, color: fgColor),
                const SizedBox(width: 8),
                Expanded(child: textWidget),
                const SizedBox(width: 8),
                for (var i = 0; i < actions.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  actions[i],
                ],
              ],
            );
          }

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(icon, size: 18, color: fgColor),
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: textWidget),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 6, children: actions),
            ],
          );
        },
      ),
    );
  }

  static String _buildSyncStatusSummary({
    required CloudSyncSettings settings,
    required LocalSyncCursor cursor,
    required bool isActiveReady,
  }) {
    if (settings.backend == CloudBackendType.none) {
      return '当前多端同步未启用；可选择 WebDAV 或 S3 对象存储实现跨设备快照同步。';
    }
    if (!isActiveReady) {
      return '已选择 ${settings.backend.displayLabel} 通道，请先完成连接参数配置。';
    }
    if (cursor.isNeverSynced || cursor.lastSyncedAtMs == null) {
      return '当前通道：${settings.backend.displayLabel}（就绪）· 尚未执行过多端同步';
    }
    final syncTime = formatDateTime(
      DateTime.fromMillisecondsSinceEpoch(cursor.lastSyncedAtMs!),
    );
    return '当前通道：${settings.backend.displayLabel} · 已同步版本 r${cursor.lastSyncedRevision} · $syncTime';
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final davConfigAsync = ref.watch(webDavConfigProvider);
    final s3ConfigAsync = ref.watch(s3ConfigProvider);
    final syncSettingsAsync = ref.watch(cloudSyncSettingsProvider);
    final localPolicyAsync = ref.watch(localAutoBackupPolicyProvider);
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
    final localPolicy = localPolicyAsync.maybeWhen(
      data: (p) => p,
      orElse: () => LocalAutoBackupPolicy.defaults,
    );
    final syncCursor = syncCursorAsync.maybeWhen(
      data: (c) => c,
      orElse: LocalSyncCursor.initial,
    );

    final cloudIdleOptions = <int>{
      ...autoIdleMinutesChoices,
      syncSettings.idleMinutes,
    }.toList()..sort();
    final cloudScheduleOptions = <int>{
      ...cloudScheduleIntervalMinutesChoices,
      syncSettings.scheduleIntervalMinutes,
    }.toList()..sort();
    final localKeepOptions = <int>{
      ...localBackupKeepCountChoices,
      localPolicy.keepCount,
    }.toList()..sort();
    final localIdleOptions = <int>{
      ...autoIdleMinutesChoices,
      localPolicy.idleMinutes,
    }.toList()..sort();
    final localScheduleOptions = <int>{
      ...localScheduleIntervalMinutesChoices,
      localPolicy.scheduleIntervalMinutes,
    }.toList()..sort();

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
    final activeAutoBackupEnabled = switch (activeBackend) {
      CloudBackendType.s3 => s3Config.autoBackupEnabled,
      CloudBackendType.webdav => davConfig.autoBackupEnabled,
      CloudBackendType.none => false,
    };
    final activeCloudSubtitle = switch (activeBackend) {
      CloudBackendType.webdav when davConfig.isConfigured =>
        '${davConfig.serverUrl} · 目录 ${davConfig.remoteDirectory} · 保留最近 ${davConfig.keepCount} 份',
      CloudBackendType.s3 when s3Config.isConfigured =>
        '${s3Config.endpoint} · Bucket ${s3Config.bucket}/${s3Config.normalizedPrefix} · 保留最近 ${s3Config.keepCount} 份',
      _ =>
        '支持 WebDAV（坚果云 / Nextcloud）或 S3 对象存储（R2 / OSS / COS / MinIO）保留多版本历史备份。',
    };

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

    return Scaffold(
      key: const Key('backup_page'),
      appBar: AppBar(title: const Text('云同步与备份')),
      body: Column(
        children: [
          if (effectiveBusy)
            Material(
              key: const Key('webdav_transfer_progress'),
              elevation: 1,
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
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
                        style: Theme.of(context).textTheme.bodySmall,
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
                      Card(
                        margin: EdgeInsets.zero,
                        elevation: 0,
                        surfaceTintColor: Colors.transparent,
                        clipBehavior: Clip.antiAlias,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                        color: _backupCardColor(Theme.of(context)),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            ListTile(
                              dense: isDesktop ? null : true,
                              leading: const Icon(Icons.shield_outlined),
                              title: const Text('备份导出模式'),
                              subtitle: Text(lastBackupText),
                            ),
                            SwitchListTile(
                              key: const Key('include_attachments_switch'),
                              dense: isDesktop ? null : true,
                              title: const Text('完整备份（包含账单图片附件）'),
                              subtitle: Text(
                                effectiveIncludeAttachments
                                    ? '打包全部 22 张业务表及原图附件并写入 SHA-256 校验清单'
                                    : '纯数据轻量备份（仅打包 22 张业务表，不含图片附件）',
                              ),
                              value: effectiveIncludeAttachments,
                              onChanged: effectiveBusy
                                  ? null
                                  : _toggleIncludeAttachments,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      Card(
                        margin: EdgeInsets.zero,
                        elevation: 0,
                        surfaceTintColor: Colors.transparent,
                        clipBehavior: Clip.antiAlias,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                        color: _backupCardColor(Theme.of(context)),
                        key: const Key('cloud_sync_card'),
                        child: Padding(
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '多端云同步（WebDAV / S3）',
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                              const SizedBox(height: 8),
                              Builder(
                                builder: (context) {
                                  final theme = Theme.of(context);
                                  final scheme = theme.colorScheme;
                                  final isDark =
                                      theme.brightness == Brightness.dark;
                                  return Container(
                                    key: const Key(
                                      'cloud_sync_single_device_notice',
                                    ),
                                    padding: const EdgeInsets.all(12),
                                    decoration: BoxDecoration(
                                      color: isDark
                                          ? scheme.tertiaryContainer.withValues(
                                              alpha: 0.34,
                                            )
                                          : scheme.tertiaryContainer.withValues(
                                              alpha: 0.62,
                                            ),
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Icon(
                                          Icons.warning_amber_rounded,
                                          size: 20,
                                          color: scheme.onTertiaryContainer,
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                '使用前提：单设备主力记账 · 换设备前同步接力',
                                                style: theme
                                                    .textTheme
                                                    .labelLarge
                                                    ?.copyWith(
                                                      fontWeight:
                                                          FontWeight.w700,
                                                      color: scheme
                                                          .onTertiaryContainer,
                                                    ),
                                              ),
                                              const SizedBox(height: 4),
                                              Text(
                                                '当前云同步采用整库快照接力机制（非逐笔实时合并），适用于同一时段固定在一台主力设备记账、换用另一台设备前先同步接力。请勿在多台设备离线或未同步状态下同时记账，以免产生快照冲突（若触发冲突，系统会自动归档 conflict_*.tally 保护本机数据零丢失）。',
                                                style: theme.textTheme.bodySmall
                                                    ?.copyWith(
                                                      height: 1.38,
                                                      color: scheme
                                                          .onTertiaryContainer,
                                                    ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  );
                                },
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
                              const SizedBox(height: 8),
                              Text(
                                _buildSyncStatusSummary(
                                  settings: syncSettings,
                                  cursor: scopedCursor,
                                  isActiveReady: isActiveCloudReady,
                                ),
                                key: const Key('cloud_sync_status_summary'),
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                              const SizedBox(height: 6),
                              Row(
                                key: const Key('cloud_sync_device_name_row'),
                                children: [
                                  Icon(
                                    Icons.devices_outlined,
                                    size: 16,
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      '本机标识：${syncSettings.deviceName}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: Theme.of(
                                        context,
                                      ).textTheme.bodySmall,
                                    ),
                                  ),
                                  TallySoftButton(
                                    key: const Key(
                                      'edit_sync_device_name_button',
                                    ),
                                    compact: true,
                                    onPressed: effectiveBusy
                                        ? null
                                        : () => _handleRenameSyncDevice(
                                            syncSettings,
                                          ),
                                    child: _singleLineText('修改名称'),
                                  ),
                                ],
                              ),
                              if (isActiveCloudReady &&
                                  (backoffState.isAuthCircuitOpen ||
                                      backoffState.nextRetryAtMs != null)) ...[
                                const SizedBox(height: 8),
                                Container(
                                  key: const Key('cloud_sync_backoff_banner'),
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: backoffState.isAuthCircuitOpen
                                        ? Theme.of(
                                            context,
                                          ).colorScheme.errorContainer
                                        : tallyNestedSurfaceColor(
                                            Theme.of(context).colorScheme,
                                          ),
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    backoffState.isAuthCircuitOpen
                                        ? '云端鉴权异常已暂停后台自动重试：${backoffState.lastFailureMessage ?? '请检查密钥或账号密码'}。修复配置或点击「立即多端同步」后恢复。'
                                        : '云端繁忙或网络波动，后台自动同步退避等待中${backoffState.nextRetryAtMs != null ? '（下次重试 ${formatDateTime(DateTime.fromMillisecondsSinceEpoch(backoffState.nextRetryAtMs!))}）' : ''}。可随时点击「立即多端同步」手动重试。',
                                    style: Theme.of(context).textTheme.bodySmall
                                        ?.copyWith(
                                          color: backoffState.isAuthCircuitOpen
                                              ? Theme.of(
                                                  context,
                                                ).colorScheme.onErrorContainer
                                              : Theme.of(
                                                  context,
                                                ).colorScheme.onSurface,
                                        ),
                                  ),
                                ),
                              ],
                              const SizedBox(height: 10),
                              Row(
                                children: [
                                  Expanded(
                                    child: TallySoftButton.icon(
                                      key: const Key(
                                        'open_webdav_config_button',
                                      ),
                                      onPressed: effectiveBusy
                                          ? null
                                          : () => _openWebDavConfig(davConfig),
                                      icon: const Icon(
                                        Icons.settings_outlined,
                                        size: 18,
                                      ),
                                      label: _singleLineText(
                                        davConfig.isConfigured
                                            ? 'WebDAV 配置'
                                            : '配置 WebDAV',
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: TallySoftButton.icon(
                                      key: const Key('open_s3_config_button'),
                                      onPressed: effectiveBusy
                                          ? null
                                          : () => _openS3Config(s3Config),
                                      icon: const Icon(
                                        Icons.cloud_outlined,
                                        size: 18,
                                      ),
                                      label: _singleLineText(
                                        s3Config.isConfigured
                                            ? 'S3 配置'
                                            : '配置 S3',
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              SizedBox(
                                width: double.infinity,
                                child: TallySoftButton.icon(
                                  key: const Key('cloud_sync_now_button'),
                                  onPressed:
                                      !effectiveBusy && isActiveCloudReady
                                      ? _handleSyncNow
                                      : null,
                                  icon: effectiveBusy
                                      ? const SizedBox(
                                          width: 16,
                                          height: 16,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        )
                                      : const Icon(Icons.sync, size: 18),
                                  label: _singleLineText(
                                    effectiveBusy ? '正在多端同步…' : '立即多端同步',
                                  ),
                                ),
                              ),
                              const SizedBox(height: 12),
                              SwitchListTile(
                                key: const Key('auto_cloud_sync_switch'),
                                contentPadding: EdgeInsets.zero,
                                dense: isDesktop ? null : true,
                                title: const Text('自动多端同步策略'),
                                subtitle: const Text(
                                  '按需独立开启各自动同步时机（默认全部关闭，零静默联网）',
                                ),
                                value: syncSettings.autoSyncEnabled,
                                onChanged: !effectiveBusy && isActiveCloudReady
                                    ? _toggleAutoSync
                                    : null,
                              ),
                              SwitchListTile(
                                key: const Key('cloud_sync_trigger_startup'),
                                contentPadding: EdgeInsets.zero,
                                dense: isDesktop ? null : true,
                                title: const Text('启动 / 窗口激活时自动同步'),
                                subtitle: const Text(
                                  '桌面获焦或回到前台时自动拉取或推送，预防多端陈旧冲突',
                                ),
                                value: syncSettings.syncOnStartup,
                                onChanged: !effectiveBusy && isActiveCloudReady
                                    ? (v) => _updateCloudSyncTriggers(
                                        syncOnStartup: v,
                                      )
                                    : null,
                              ),
                              SwitchListTile(
                                key: const Key('cloud_sync_trigger_exit'),
                                contentPadding: EdgeInsets.zero,
                                dense: isDesktop ? null : true,
                                title: const Text('退出 / 切入后台时自动同步'),
                                subtitle: const Text(
                                  '切入后台或桌面关窗时自动同步（超时 5 秒自动跳过，断网不影响关窗）',
                                ),
                                value: syncSettings.syncOnExit,
                                onChanged: !effectiveBusy && isActiveCloudReady
                                    ? (v) => _updateCloudSyncTriggers(
                                        syncOnExit: v,
                                      )
                                    : null,
                              ),
                              SwitchListTile(
                                key: const Key('cloud_sync_trigger_idle'),
                                contentPadding: EdgeInsets.zero,
                                dense: isDesktop ? null : true,
                                title: const Text('记账变更静置后自动同步'),
                                subtitle: const Text('连续记账结束后静置指定时长合并推送一次'),
                                value: syncSettings.syncOnIdle,
                                onChanged: !effectiveBusy && isActiveCloudReady
                                    ? (v) => _updateCloudSyncTriggers(
                                        syncOnIdle: v,
                                      )
                                    : null,
                              ),
                              Padding(
                                padding: EdgeInsets.only(
                                  top: isDesktop ? 6 : 0,
                                  bottom: 8,
                                ),
                                child: TallySelectField<int>(
                                  key: const Key(
                                    'cloud_sync_idle_minutes_selector',
                                  ),
                                  label: '记账静置同步等待时长',
                                  value: syncSettings.idleMinutes,
                                  enabled: !effectiveBusy,
                                  options: [
                                    for (final m in cloudIdleOptions)
                                      TallySelectOption<int>(
                                        value: m,
                                        label: '$m 分钟',
                                      ),
                                  ],
                                  onChanged: effectiveBusy
                                      ? null
                                      : (val) => _updateCloudSyncTriggers(
                                          idleMinutes: val,
                                        ),
                                ),
                              ),
                              SwitchListTile(
                                key: const Key('cloud_sync_trigger_schedule'),
                                contentPadding: EdgeInsets.zero,
                                dense: isDesktop ? null : true,
                                title: const Text('定时周期自动同步'),
                                subtitle: const Text('应用运行期间按固定间隔自动检查同步'),
                                value: syncSettings.syncOnSchedule,
                                onChanged: !effectiveBusy && isActiveCloudReady
                                    ? (v) => _updateCloudSyncTriggers(
                                        syncOnSchedule: v,
                                      )
                                    : null,
                              ),
                              Padding(
                                padding: EdgeInsets.only(
                                  top: isDesktop ? 6 : 0,
                                  bottom: 4,
                                ),
                                child: TallySelectField<int>(
                                  key: const Key(
                                    'cloud_sync_schedule_interval_selector',
                                  ),
                                  label: '定时自动同步周期',
                                  value: syncSettings.scheduleIntervalMinutes,
                                  enabled: !effectiveBusy,
                                  options: [
                                    for (final m in cloudScheduleOptions)
                                      TallySelectOption<int>(
                                        value: m,
                                        label: _formatIntervalMinutes(m),
                                      ),
                                  ],
                                  onChanged: effectiveBusy
                                      ? null
                                      : (val) => _updateCloudSyncTriggers(
                                          scheduleIntervalMinutes: val,
                                        ),
                                ),
                              ),
                              if (hasPersistentConflict) ...[
                                const SizedBox(height: 8),
                                Container(
                                  key: const Key('cloud_sync_conflict_banner'),
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.errorContainer,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          '检测到同步冲突，本机快照已保护存为 ${activeConflictFileName ?? ''}',
                                          style: TextStyle(
                                            color: Theme.of(
                                              context,
                                            ).colorScheme.onErrorContainer,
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
                      Card(
                        margin: EdgeInsets.zero,
                        elevation: 0,
                        surfaceTintColor: Colors.transparent,
                        clipBehavior: Clip.antiAlias,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                        color: _backupCardColor(Theme.of(context)),
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '本地备份（.tally）',
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                              const SizedBox(height: 4),
                              Text(
                                '离线单机可用，采用开放标准 ZIP 容器与三阶段原子校验恢复。',
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                              const SizedBox(height: 10),
                              _buildExternalBackupDirBanner(
                                context: context,
                                binding: externalBinding,
                                needsRebind: externalNeedsRebind,
                                effectiveBusy: effectiveBusy,
                                canBind: canBindExternalDir,
                                canOpenFolder: canOpenExternalDir,
                              ),
                              const SizedBox(height: 12),
                              Row(
                                children: [
                                  Expanded(
                                    child: TallySoftButton.icon(
                                      key: const Key(
                                        'local_backup_create_button',
                                      ),
                                      onPressed: effectiveBusy
                                          ? null
                                          : _handleCreateLocalBackup,
                                      icon: const Icon(
                                        Icons.archive_outlined,
                                        size: 18,
                                      ),
                                      label: _singleLineText('生成本地备份'),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: TallySoftButton.icon(
                                      key: const Key(
                                        'local_backup_import_button',
                                      ),
                                      onPressed: effectiveBusy
                                          ? null
                                          : _handleImportAndRestore,
                                      icon: const Icon(
                                        Icons.folder_open_outlined,
                                        size: 18,
                                      ),
                                      label: _singleLineText('从文件恢复'),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  Expanded(
                                    child: TallySoftButton.icon(
                                      key: const Key(
                                        'local_backup_export_button',
                                      ),
                                      onPressed:
                                          !effectiveBusy && canSaveExternal
                                          ? _handleExportSaveAs
                                          : null,
                                      icon: const Icon(
                                        Icons.save_alt,
                                        size: 18,
                                      ),
                                      label: _singleLineText('另存为文件'),
                                    ),
                                  ),
                                  if (!isDesktop || canShareExternal) ...[
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: TallySoftButton.icon(
                                        key: const Key(
                                          'local_backup_share_button',
                                        ),
                                        onPressed:
                                            !effectiveBusy && canShareExternal
                                            ? _handleShareBackup
                                            : null,
                                        icon: const Icon(
                                          Icons.share_outlined,
                                          size: 18,
                                        ),
                                        label: _singleLineText('系统分享'),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              const SizedBox(height: 12),
                              Text(
                                '本地自动备份策略',
                                style: Theme.of(context).textTheme.titleSmall,
                              ),
                              const SizedBox(height: 8),
                              TallySelectField<int>(
                                key: const Key(
                                  'local_backup_keep_count_selector',
                                ),
                                label: '本地备份保留份数',
                                value: localPolicy.keepCount,
                                enabled: !effectiveBusy,
                                options: [
                                  for (final n in localKeepOptions)
                                    TallySelectOption<int>(
                                      value: n,
                                      label: '$n 份',
                                    ),
                                ],
                                onChanged: effectiveBusy
                                    ? null
                                    : (val) => _updateLocalAutoBackupPolicy(
                                        localPolicy.copyWith(keepCount: val),
                                      ),
                              ),
                              const SizedBox(height: 4),
                              SwitchListTile(
                                key: const Key('local_backup_trigger_startup'),
                                contentPadding: EdgeInsets.zero,
                                dense: isDesktop ? null : true,
                                title: const Text('启动 App 时自动备份'),
                                subtitle: const Text('仅在本地账务数据有变更时生成新快照'),
                                value: localPolicy.backupOnStartup,
                                onChanged: effectiveBusy
                                    ? null
                                    : (v) => _updateLocalAutoBackupPolicy(
                                        localPolicy.copyWith(
                                          backupOnStartup: v,
                                        ),
                                      ),
                              ),
                              SwitchListTile(
                                key: const Key('local_backup_trigger_exit'),
                                contentPadding: EdgeInsets.zero,
                                dense: isDesktop ? null : true,
                                title: const Text('退出 / 切入后台时自动备份'),
                                subtitle: const Text('切入后台或关闭桌面窗口时保存变更快照'),
                                value: localPolicy.backupOnExit,
                                onChanged: effectiveBusy
                                    ? null
                                    : (v) => _updateLocalAutoBackupPolicy(
                                        localPolicy.copyWith(backupOnExit: v),
                                      ),
                              ),
                              SwitchListTile(
                                key: const Key('local_backup_trigger_idle'),
                                contentPadding: EdgeInsets.zero,
                                dense: isDesktop ? null : true,
                                title: const Text('记账变更静置后自动备份'),
                                subtitle: const Text('连续记账结束后静置指定分钟数自动打包备份'),
                                value: localPolicy.backupOnIdle,
                                onChanged: effectiveBusy
                                    ? null
                                    : (v) => _updateLocalAutoBackupPolicy(
                                        localPolicy.copyWith(backupOnIdle: v),
                                      ),
                              ),
                              Padding(
                                padding: EdgeInsets.only(
                                  top: isDesktop ? 6 : 0,
                                  bottom: 8,
                                ),
                                child: TallySelectField<int>(
                                  key: const Key(
                                    'local_backup_idle_minutes_selector',
                                  ),
                                  label: '本地静置备份等待时长',
                                  value: localPolicy.idleMinutes,
                                  enabled: !effectiveBusy,
                                  options: [
                                    for (final m in localIdleOptions)
                                      TallySelectOption<int>(
                                        value: m,
                                        label: '$m 分钟',
                                      ),
                                  ],
                                  onChanged: effectiveBusy
                                      ? null
                                      : (val) => _updateLocalAutoBackupPolicy(
                                          localPolicy.copyWith(
                                            idleMinutes: val,
                                          ),
                                        ),
                                ),
                              ),
                              SwitchListTile(
                                key: const Key('local_backup_trigger_schedule'),
                                contentPadding: EdgeInsets.zero,
                                dense: isDesktop ? null : true,
                                title: const Text('定时周期自动备份'),
                                subtitle: const Text('距上次本地备份满设定周期且有数据变更时生成'),
                                value: localPolicy.backupOnSchedule,
                                onChanged: effectiveBusy
                                    ? null
                                    : (v) => _updateLocalAutoBackupPolicy(
                                        localPolicy.copyWith(
                                          backupOnSchedule: v,
                                        ),
                                      ),
                              ),
                              Padding(
                                padding: EdgeInsets.only(
                                  top: isDesktop ? 6 : 0,
                                  bottom: 4,
                                ),
                                child: TallySelectField<int>(
                                  key: const Key(
                                    'local_backup_schedule_interval_selector',
                                  ),
                                  label: '本地定时备份周期',
                                  value: localPolicy.scheduleIntervalMinutes,
                                  enabled: !effectiveBusy,
                                  options: [
                                    for (final m in localScheduleOptions)
                                      TallySelectOption<int>(
                                        value: m,
                                        label: _formatIntervalMinutes(m),
                                      ),
                                  ],
                                  onChanged: effectiveBusy
                                      ? null
                                      : (val) => _updateLocalAutoBackupPolicy(
                                          localPolicy.copyWith(
                                            scheduleIntervalMinutes: val,
                                          ),
                                        ),
                                ),
                              ),
                              const SizedBox(height: 12),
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
                                    return const Padding(
                                      key: Key('local_backups_empty'),
                                      padding: EdgeInsets.symmetric(
                                        vertical: 8,
                                      ),
                                      child: Text('暂无应用内本地备份'),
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
                      const SizedBox(height: 12),
                      Card(
                        margin: EdgeInsets.zero,
                        elevation: 0,
                        surfaceTintColor: Colors.transparent,
                        clipBehavior: Clip.antiAlias,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                        color: _backupCardColor(Theme.of(context)),
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      '云端历史版本备份',
                                      style: Theme.of(
                                        context,
                                      ).textTheme.titleMedium,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Chip(
                                    key: const Key('webdav_status_badge'),
                                    label: Text(activeBadgeText),
                                    visualDensity: isDesktop
                                        ? null
                                        : VisualDensity.compact,
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Text(
                                activeCloudSubtitle,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                              const SizedBox(height: 12),
                              if (!isActiveCloudReady)
                                SizedBox(
                                  width: double.infinity,
                                  child: TallySoftButton.icon(
                                    key: const Key('webdav_backup_now_button'),
                                    onPressed: null,
                                    icon: const Icon(
                                      Icons.cloud_upload_outlined,
                                      size: 18,
                                    ),
                                    label: _singleLineText('立即云端备份'),
                                  ),
                                )
                              else
                                Row(
                                  children: [
                                    Expanded(
                                      child: TallySoftButton.icon(
                                        key: const Key(
                                          'webdav_backup_now_button',
                                        ),
                                        onPressed: effectiveBusy
                                            ? null
                                            : () => _handleCloudBackupUpload(
                                                activeBackend,
                                              ),
                                        icon: const Icon(
                                          Icons.cloud_upload_outlined,
                                          size: 18,
                                        ),
                                        label: _singleLineText('立即云端备份'),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: TallySoftButton.icon(
                                        key: const Key('webdav_refresh_button'),
                                        onPressed: effectiveBusy
                                            ? null
                                            : _refreshAfterBackupChange,
                                        icon: const Icon(
                                          Icons.refresh,
                                          size: 18,
                                        ),
                                        label: _singleLineText('刷新列表'),
                                      ),
                                    ),
                                  ],
                                ),
                              if (isActiveCloudReady) ...[
                                const SizedBox(height: 8),
                                SwitchListTile(
                                  key: const Key('auto_backup_switch'),
                                  contentPadding: EdgeInsets.zero,
                                  title: const Text('自动静默云备份'),
                                  subtitle: const Text(
                                    '距上次备份满 24 小时且本地有新账单变动时自动上传',
                                  ),
                                  value: activeAutoBackupEnabled,
                                  onChanged: effectiveBusy
                                      ? null
                                      : _toggleAutoBackup,
                                ),
                              ],
                              const SizedBox(height: 12),
                              if (!isActiveCloudReady)
                                Padding(
                                  key: const Key('webdav_unconfigured_hint'),
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 8,
                                  ),
                                  child: Text(
                                    activeBackend == CloudBackendType.s3
                                        ? 'S3 对象存储尚未完成配置，请点击上方「配置 S3」。'
                                        : '云备份尚未启用或配置，请在上方配置 WebDAV 或 S3 对象存储。',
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
                                      return const Padding(
                                        key: Key('webdav_backups_empty'),
                                        padding: EdgeInsets.symmetric(
                                          vertical: 8,
                                        ),
                                        child: Text('远端目录暂无备份文件'),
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
                      if (!isDesktop) ...[
                        const SizedBox(height: 12),
                        Card(
                          margin: EdgeInsets.zero,
                          elevation: 0,
                          surfaceTintColor: Colors.transparent,
                          clipBehavior: Clip.antiAlias,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                          color: _backupCardColor(Theme.of(context)),
                          key: const Key('quick_entry_visibility_card'),
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '快捷入口显示',
                                  style: Theme.of(
                                    context,
                                  ).textTheme.titleMedium,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  '开启后在移动端对应页面顶部显示一键同步与本地备份入口。',
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                                const SizedBox(height: 8),
                                SwitchListTile(
                                  key: const Key(
                                    'backup_show_home_quick_entry_switch',
                                  ),
                                  contentPadding: EdgeInsets.zero,
                                  dense: true,
                                  title: const Text('明细页顶栏快捷按钮'),
                                  subtitle: const Text('在明细页右上角显示同步与备份图标按钮'),
                                  value: syncSettings.showHomeQuickEntry,
                                  onChanged: effectiveBusy
                                      ? null
                                      : (v) => _updateQuickEntryVisibility(
                                          showHome: v,
                                        ),
                                ),
                                SwitchListTile(
                                  key: const Key(
                                    'backup_show_me_quick_entry_switch',
                                  ),
                                  contentPadding: EdgeInsets.zero,
                                  dense: true,
                                  title: const Text('更多页顶部快捷卡片'),
                                  subtitle: const Text('在更多页顶部常驻一键同步与备份卡片'),
                                  value: syncSettings.showMeQuickEntry,
                                  onChanged: effectiveBusy
                                      ? null
                                      : (v) => _updateQuickEntryVisibility(
                                          showMe: v,
                                        ),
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

Color _backupCardColor(ThemeData theme) {
  final scheme = theme.colorScheme;
  return theme.brightness == Brightness.dark
      ? scheme.surfaceContainerLow
      : Color.lerp(scheme.surfaceContainerLow, scheme.surfaceContainer, 0.55)!;
}

final class _RenameSyncDeviceDialog extends StatefulWidget {
  const _RenameSyncDeviceDialog({required this.initialName});

  final String initialName;

  @override
  State<_RenameSyncDeviceDialog> createState() =>
      _RenameSyncDeviceDialogState();
}

final class _RenameSyncDeviceDialogState
    extends State<_RenameSyncDeviceDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialName,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    key: const Key('rename_sync_device_dialog'),
    title: const Text('修改本机设备标识'),
    content: TextField(
      key: const Key('sync_device_name_input'),
      controller: _controller,
      autofocus: true,
      maxLength: 40,
      decoration: const InputDecoration(
        labelText: '设备名称',
        hintText: '例如：家用台式机 / 随身手机',
      ),
      onSubmitted: (v) => Navigator.of(context).pop(v),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(null),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const Key('save_sync_device_name_button'),
        onPressed: () => Navigator.of(context).pop(_controller.text),
        child: const Text('保存'),
      ),
    ],
  );
}
