import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/failure.dart';
import '../../data/backup/tally_backup_service.dart'
    show isRestoreProtectionArchiveFailure;
import '../../domain/rules/tally_backup.dart';
import '../../domain/rules/tally_backup_crypto.dart';
import '../common/common.dart';
import 'backup_providers.dart';

/// Compact tonal pill badge marking encrypted `.tally` archives (`已加密`),
/// matching `ConflictBackupBadge` dimensions and borderless styling.
class EncryptedBackupBadge extends StatelessWidget {
  const EncryptedBackupBadge({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        '已加密',
        maxLines: 1,
        softWrap: false,
        style: theme.textTheme.labelSmall?.copyWith(
          fontSize: 10.5,
          height: 1.15,
          fontWeight: FontWeight.w600,
          color: scheme.onSecondaryContainer,
        ),
      ),
    );
  }
}

/// Inline settings sub-page pushed inside `_BackupStrategySettingsSheet`'s
/// [TallyInlineStackModal] for enabling, resetting, or disabling local `.tally`
/// backup passphrase encryption without ever echoing stored passphrases.
class BackupEncryptionSubPage extends ConsumerStatefulWidget {
  const BackupEncryptionSubPage({super.key});

  @override
  ConsumerState<BackupEncryptionSubPage> createState() =>
      _BackupEncryptionSubPageState();
}

class _BackupEncryptionSubPageState
    extends ConsumerState<BackupEncryptionSubPage> {
  final TextEditingController _primaryController = TextEditingController();
  final TextEditingController _confirmController = TextEditingController();

  bool _editingPassphrase = false;
  bool _revealPrimary = false;
  bool _revealConfirm = false;
  bool _acknowledged = false;
  bool _saving = false;
  String? _primaryError;
  String? _confirmError;

  @override
  void dispose() {
    _primaryController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  void _resetForm() {
    _primaryController.clear();
    _confirmController.clear();
    _revealPrimary = false;
    _revealConfirm = false;
    _acknowledged = false;
    _primaryError = null;
    _confirmError = null;
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _handleSave({required bool isReset}) async {
    if (_saving || !_acknowledged) return;
    final primary = _primaryController.text;
    final confirmed = _confirmController.text;

    try {
      validateBackupPassphrase(primary);
    } on Failure catch (e) {
      setState(() {
        _primaryError = e.message;
        _confirmError = null;
      });
      return;
    }

    if (primary != confirmed) {
      setState(() {
        _primaryError = null;
        _confirmError = '两次输入的口令不一致';
      });
      return;
    }

    setState(() {
      _saving = true;
      _primaryError = null;
      _confirmError = null;
    });
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.enableOrUpdateBackupEncryption(primary);
      if (!mounted) return;
      ref.invalidate(backupEncryptionStatusProvider);
      setState(() {
        _saving = false;
        _resetForm();
        _editingPassphrase = false;
      });
      _showSnack(isReset ? '已更新备份加密口令' : '已开启备份口令加密');
      TallyInlineStackScope.maybeOf(context)?.pop();
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      _showSnack(safeMessage(e));
    }
  }

  Future<void> _handleDisable() async {
    if (_saving) return;
    final ok = await showTallyConfirmSheetOrDialog(
      context,
      title: '关闭备份口令加密？',
      message: '关闭后后续新建、导出与自动生成的备份将不再加密；此前已生成的加密备份仍需凭原口令恢复。',
      okLabel: '确认关闭',
      destructive: true,
    );
    if (!ok || !mounted) return;

    setState(() => _saving = true);
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.disableBackupEncryption();
      if (!mounted) return;
      ref.invalidate(backupEncryptionStatusProvider);
      setState(() {
        _saving = false;
        _resetForm();
        _editingPassphrase = false;
      });
      _showSnack('已关闭备份口令加密');
      TallyInlineStackScope.maybeOf(context)?.pop();
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      _showSnack(safeMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final status = ref
        .watch(backupEncryptionStatusProvider)
        .maybeWhen(
          data: (s) => s,
          orElse: () => BackupEncryptionStatus.disabled,
        );

    if (status.enabled && !_editingPassphrase) {
      return Column(
        key: const Key('backup_encryption_summary_subpage'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TallySettingsCard(
            children: [
              TallyValueNavRow(
                rowKey: const Key('backup_encryption_reset_row'),
                title: '重设加密口令',
                enabled: !_saving,
                onTap: () => setState(() {
                  _resetForm();
                  _editingPassphrase = true;
                }),
              ),
              TallyActionRow(
                rowKey: const Key('backup_encryption_disable_row'),
                title: '关闭口令加密',
                destructive: true,
                enabled: !_saving,
                onTap: _handleDisable,
              ),
            ],
          ),
        ],
      );
    }

    final isReset = status.enabled && _editingPassphrase;
    final canSubmit = _acknowledged && !_saving;

    return Column(
      key: const Key('backup_encryption_form_subpage'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TallySettingsCard(
          padding: const EdgeInsets.all(16),
          children: [
            TextField(
              key: const Key('backup_passphrase_input'),
              controller: _primaryController,
              autofocus: true,
              enabled: !_saving,
              obscureText: !_revealPrimary,
              autocorrect: false,
              enableSuggestions: false,
              textInputAction: TextInputAction.next,
              onChanged: (_) {
                if (_primaryError != null) {
                  setState(() => _primaryError = null);
                }
              },
              decoration: InputDecoration(
                labelText: isReset ? '新备份口令' : '设置备份口令',
                hintText: '不少于 6 位字符',
                errorText: _primaryError,
                errorMaxLines: 2,
                suffixIcon: IconButton(
                  key: const Key('backup_passphrase_visibility_toggle'),
                  tooltip: _revealPrimary ? '隐藏口令' : '显示口令',
                  onPressed: _saving
                      ? null
                      : () => setState(() => _revealPrimary = !_revealPrimary),
                  icon: Icon(
                    _revealPrimary
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                    size: 20,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('backup_passphrase_confirm_input'),
              controller: _confirmController,
              enabled: !_saving,
              obscureText: !_revealConfirm,
              autocorrect: false,
              enableSuggestions: false,
              textInputAction: TextInputAction.done,
              onChanged: (_) {
                if (_confirmError != null) {
                  setState(() => _confirmError = null);
                }
              },
              onSubmitted: (_) {
                if (canSubmit) {
                  _handleSave(isReset: isReset);
                }
              },
              decoration: InputDecoration(
                labelText: '再次确认口令',
                hintText: '请再次输入备份口令',
                errorText: _confirmError,
                errorMaxLines: 2,
                suffixIcon: IconButton(
                  key: const Key('backup_passphrase_confirm_visibility_toggle'),
                  tooltip: _revealConfirm ? '隐藏口令' : '显示口令',
                  onPressed: _saving
                      ? null
                      : () => setState(() => _revealConfirm = !_revealConfirm),
                  icon: Icon(
                    _revealConfirm
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                    size: 20,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            InkWell(
              key: const Key('backup_encryption_ack_row'),
              borderRadius: BorderRadius.circular(8),
              onTap: _saving
                  ? null
                  : () => setState(() => _acknowledged = !_acknowledged),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Checkbox(
                      key: const Key('backup_encryption_ack_checkbox'),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      value: _acknowledged,
                      onChanged: _saving
                          ? null
                          : (v) => setState(() => _acknowledged = v ?? false),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(top: 3),
                        child: Text(
                          '我已知晓口令仅保存在本机，遗忘后无法远程找回，加密备份将无法恢复',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            height: 1.35,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        if (isReset)
          Row(
            children: [
              Expanded(
                child: TallySoftButton(
                  key: const Key('backup_encryption_cancel_reset_button'),
                  onPressed: _saving
                      ? null
                      : () => setState(() {
                          _resetForm();
                          _editingPassphrase = false;
                        }),
                  child: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('取消', maxLines: 1, softWrap: false),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  key: const Key('backup_encryption_save_button'),
                  onPressed: canSubmit
                      ? () => _handleSave(isReset: true)
                      : null,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      _saving ? '保存中…' : '保存新口令',
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
              ),
            ],
          )
        else
          FilledButton(
            key: const Key('backup_encryption_save_button'),
            onPressed: canSubmit ? () => _handleSave(isReset: false) : null,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                _saving ? '保存中…' : '开启口令加密',
                maxLines: 1,
                softWrap: false,
              ),
            ),
          ),
      ],
    );
  }
}

/// Opens the adaptive passphrase unlock sheet (`20dp` bottom sheet on mobile,
/// `20dp` centered dialog on desktop) for an encrypted `.tally` backup.
///
/// Runs [onDecryptAndVerify] outside any database mutex; keeps the sheet open
/// with inline error text on wrong passphrase or corrupted content, and returns
/// the verified inner `.tally` ZIP bytes upon success (`null` if cancelled).
Future<Uint8List?> showEncryptedBackupPassphraseSheet(
  BuildContext context, {
  required String fileName,
  required Future<Uint8List> Function(String passphrase) onDecryptAndVerify,
}) {
  return showTallyAdaptiveSheetOrDialog<Uint8List>(
    context: context,
    maxDialogWidth: 440,
    enableDrag: false,
    builder: (_) => _EncryptedBackupPassphraseSheet(
      fileName: fileName,
      onDecryptAndVerify: onDecryptAndVerify,
    ),
  );
}

class _EncryptedBackupPassphraseSheet extends StatefulWidget {
  const _EncryptedBackupPassphraseSheet({
    required this.fileName,
    required this.onDecryptAndVerify,
  });

  final String fileName;
  final Future<Uint8List> Function(String passphrase) onDecryptAndVerify;

  @override
  State<_EncryptedBackupPassphraseSheet> createState() =>
      _EncryptedBackupPassphraseSheetState();
}

class _EncryptedBackupPassphraseSheetState
    extends State<_EncryptedBackupPassphraseSheet> {
  final TextEditingController _controller = TextEditingController();
  bool _reveal = false;
  bool _verifying = false;
  String? _errorText;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_verifying) return;
    final passphrase = _controller.text;
    if (passphrase.isEmpty) {
      setState(() => _errorText = '请输入备份口令');
      return;
    }

    setState(() {
      _verifying = true;
      _errorText = null;
    });
    try {
      final verifiedBytes = await widget.onDecryptAndVerify(passphrase);
      if (!mounted) return;
      Navigator.of(context).pop(verifiedBytes);
    } on Failure catch (e) {
      if (!mounted) return;
      setState(() {
        _verifying = false;
        _errorText = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _verifying = false;
        _errorText = safeMessage(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return PopScope(
      canPop: !_verifying,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onVerticalDragEnd: _verifying
            ? null
            : (details) {
                if ((details.primaryVelocity ?? 0) > 280) {
                  Navigator.of(context).maybePop();
                }
              },
        child: TallyModalScaffold(
          key: const Key('encrypted_backup_passphrase_sheet'),
          title: '解锁并恢复备份',
          showDialogCloseButton: !_verifying,
          body: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '「${widget.fileName}」受口令保护，验证通过后将覆盖当前账本数据（本机未备份改动会自动另存保护）。',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 14),
              TextField(
                key: const Key('restore_passphrase_input'),
                controller: _controller,
                autofocus: true,
                enabled: !_verifying,
                obscureText: !_reveal,
                autocorrect: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.done,
                onChanged: (_) {
                  if (_errorText != null) {
                    setState(() => _errorText = null);
                  }
                },
                onSubmitted: (_) => _submit(),
                decoration: InputDecoration(
                  labelText: '备份口令',
                  hintText: '请输入创建备份时设置的口令',
                  errorText: _errorText,
                  errorMaxLines: 2,
                  suffixIcon: IconButton(
                    key: const Key('restore_passphrase_visibility_toggle'),
                    tooltip: _reveal ? '隐藏口令' : '显示口令',
                    onPressed: _verifying
                        ? null
                        : () => setState(() => _reveal = !_reveal),
                    icon: Icon(
                      _reveal
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                      size: 20,
                    ),
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TallySoftButton(
              key: const Key('restore_passphrase_cancel_button'),
              onPressed: _verifying
                  ? null
                  : () => Navigator.of(context).pop(null),
              child: const FittedBox(
                fit: BoxFit.scaleDown,
                child: Text('取消', maxLines: 1, softWrap: false),
              ),
            ),
            FilledButton(
              key: const Key('restore_passphrase_submit_button'),
              onPressed: _verifying ? null : _submit,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  _verifying ? '校验中…' : '解密并恢复',
                  maxLines: 1,
                  softWrap: false,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Shared non-blocking restore orchestrator reused across `BackupPage` (external
/// file import, local list item, cloud list item) and
/// `BackupHistoryManagementDialog` (local & cloud full-history single restore).
///
/// Returns the restored [TallyManifest], or `null` if the user cancels.
Future<TallyManifest?> runUnifiedBackupRestoreFlow({
  required BuildContext context,
  required WidgetRef ref,
  required String fileName,
  required String plainConfirmTitle,
  required String plainConfirmMessage,
  required void Function(bool busy, {String? label, int transferred, int total})
  onBusyChanged,
  Uint8List? preloadedBytes,
  bool isCloud = false,
  int expectedSizeBytes = 0,
  bool knownUnencryptedLocalWithManifest = false,
}) async {
  Future<TallyManifest?> commitPlainBytesWithProtectionFallback(
    Uint8List verifiedPlainBytes, {
    required bool fromCloud,
  }) async {
    final service = await ref.read(tallyBackupServiceProvider.future);
    try {
      return fromCloud
          ? await service.restoreDownloadedCloudBackupBytes(
              verifiedPlainBytes,
              sourceFileName: fileName,
            )
          : await service.restoreFromBytes(
              verifiedPlainBytes,
              sourceFileName: fileName,
            );
    } catch (e) {
      if (!isRestoreProtectionArchiveFailure(e) || !context.mounted) rethrow;
      onBusyChanged(false);
      final forceOk = await confirm(
        context,
        title: '保护包保存失败，仍要强制恢复？',
        message: '${safeMessage(e)}\n\n如选择“强制覆盖”，当前本机未备份的增量数据将无法找回。',
        ok: '强制覆盖',
      );
      if (!forceOk || !context.mounted) return null;
      onBusyChanged(true, label: fromCloud ? '正在恢复远端备份…' : '正在恢复本地备份…');
      return fromCloud
          ? await service.restoreDownloadedCloudBackupBytes(
              verifiedPlainBytes,
              sourceFileName: fileName,
              allowOverwriteWithoutProtection: true,
            )
          : await service.restoreFromBytes(
              verifiedPlainBytes,
              sourceFileName: fileName,
              allowOverwriteWithoutProtection: true,
            );
    }
  }

  try {
    if (isCloud) {
      final ok = await confirm(
        context,
        title: plainConfirmTitle,
        message: plainConfirmMessage,
        ok: '确认恢复',
      );
      if (!ok || !context.mounted) return null;

      onBusyChanged(
        true,
        label: '正在下载并校验远端备份…',
        transferred: 0,
        total: expectedSizeBytes,
      );
      final service = await ref.read(tallyBackupServiceProvider.future);
      final downloadedBytes = await service.downloadActiveCloudBackupBytes(
        fileName,
        onProgress: (received, total) {
          onBusyChanged(
            true,
            label: '正在下载并校验远端备份…',
            transferred: received,
            total: total,
          );
        },
      );

      final Uint8List plainBytes;
      if (isEncryptedTallyBytes(downloadedBytes)) {
        inspectEncryptedTallyEnvelope(downloadedBytes);
        onBusyChanged(false);
        if (!context.mounted) return null;
        final decrypted = await showEncryptedBackupPassphraseSheet(
          context,
          fileName: fileName,
          onDecryptAndVerify: (passphrase) =>
              service.decryptAndVerifyBackupBytes(
                downloadedBytes,
                passphrase: passphrase,
              ),
        );
        if (decrypted == null || !context.mounted) {
          ref
            ..invalidate(activeCloudBackupsProvider)
            ..invalidate(webDavBackupsProvider)
            ..invalidate(s3BackupsProvider);
          return null;
        }
        plainBytes = decrypted;
        onBusyChanged(true, label: '正在恢复远端备份…');
      } else {
        plainBytes = downloadedBytes;
      }

      return await commitPlainBytesWithProtectionFallback(
        plainBytes,
        fromCloud: true,
      );
    }

    if (knownUnencryptedLocalWithManifest && preloadedBytes == null) {
      final ok = await confirm(
        context,
        title: plainConfirmTitle,
        message: plainConfirmMessage,
        ok: '确认恢复',
      );
      if (!ok || !context.mounted) return null;

      onBusyChanged(true, label: '正在恢复本地备份…');
      final service = await ref.read(tallyBackupServiceProvider.future);
      final localBytes = await service.readLocalBackupBytes(fileName);
      Uint8List plainBytes = localBytes;
      if (isEncryptedTallyBytes(localBytes)) {
        inspectEncryptedTallyEnvelope(localBytes);
        onBusyChanged(false);
        if (!context.mounted) return null;
        final decrypted = await showEncryptedBackupPassphraseSheet(
          context,
          fileName: fileName,
          onDecryptAndVerify: (passphrase) => service
              .decryptAndVerifyBackupBytes(localBytes, passphrase: passphrase),
        );
        if (decrypted == null || !context.mounted) return null;
        plainBytes = decrypted;
        onBusyChanged(true, label: '正在恢复本地备份…');
      }
      return await commitPlainBytesWithProtectionFallback(
        plainBytes,
        fromCloud: false,
      );
    }

    final Uint8List rawBytes;
    if (preloadedBytes != null) {
      rawBytes = preloadedBytes;
    } else {
      onBusyChanged(true, label: '正在读取本地备份…');
      final service = await ref.read(tallyBackupServiceProvider.future);
      rawBytes = await service.readLocalBackupBytes(fileName);
      onBusyChanged(false);
    }

    final Uint8List plainBytes;
    if (isEncryptedTallyBytes(rawBytes)) {
      inspectEncryptedTallyEnvelope(rawBytes);
      final service = await ref.read(tallyBackupServiceProvider.future);
      if (!context.mounted) return null;
      final decrypted = await showEncryptedBackupPassphraseSheet(
        context,
        fileName: fileName,
        onDecryptAndVerify: (passphrase) => service.decryptAndVerifyBackupBytes(
          rawBytes,
          passphrase: passphrase,
        ),
      );
      if (decrypted == null || !context.mounted) {
        if (preloadedBytes == null) {
          ref.invalidate(localBackupsProvider);
        }
        return null;
      }
      plainBytes = decrypted;
    } else {
      if (!context.mounted) return null;
      final ok = await confirm(
        context,
        title: plainConfirmTitle,
        message: plainConfirmMessage,
        ok: '确认恢复',
      );
      if (!ok || !context.mounted) return null;
      plainBytes = rawBytes;
    }

    onBusyChanged(
      true,
      label: preloadedBytes != null ? '正在校验并恢复备份…' : '正在恢复本地备份…',
    );
    return await commitPlainBytesWithProtectionFallback(
      plainBytes,
      fromCloud: false,
    );
  } finally {
    onBusyChanged(false);
  }
}
