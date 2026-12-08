import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../data/backup/webdav_client.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'backup_providers.dart';

class WebDavConfigPage extends StatefulWidget {
  const WebDavConfigPage({super.key, this.initialConfig});

  final WebDavConfig? initialConfig;

  @override
  State<WebDavConfigPage> createState() => _WebDavConfigPageState();
}

class _WebDavConfigPageState extends State<WebDavConfigPage> {
  final GlobalKey<WebDavConfigFormBodyState> _formKey =
      GlobalKey<WebDavConfigFormBodyState>();

  void _handleFormStateChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);
    final formState = _formKey.currentState;
    final isBusy = formState?.isBusy ?? false;
    final isConfigured =
        formState?.isConfigured ??
        (widget.initialConfig?.isConfigured ?? false);

    final scrollForm = SingleChildScrollView(
      padding: isDesktop
          ? const EdgeInsets.fromLTRB(20, 12, 20, 16)
          : const EdgeInsets.all(16),
      child: WebDavConfigFormBody(
        key: _formKey,
        initialConfig: widget.initialConfig,
        embeddedInModal: false,
        showActionButtons: !isDesktop,
        onStateChanged: _handleFormStateChanged,
      ),
    );

    return PopScope(
      canPop: !isBusy,
      child: DesktopModalEscapeScope(
        enabled: isPopupModal,
        child: Scaffold(
          key: const Key('webdav_config_page'),
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: const Text('WebDAV 配置'),
            actions: buildModalAppBarActions(
              context,
              isModal: isPopupModal,
              actions: [
                if (isConfigured)
                  TextButton(
                    key: const Key('webdav_clear_config_button'),
                    onPressed: isBusy
                        ? null
                        : () => _formKey.currentState?.handleClear(),
                    child: const Text('清除配置'),
                  ),
              ],
            ),
          ),
          bottomNavigationBar: isDesktop
              ? SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 14),
                    child: _WebDavConfigActionButtons(
                      busy: isBusy,
                      onTestConnection: () =>
                          _formKey.currentState?.handleTestConnection(),
                      onSave: () => _formKey.currentState?.handleSave(),
                    ),
                  ),
                )
              : null,
          body: Column(
            children: [
              if (isBusy)
                const LinearProgressIndicator(key: Key('webdav_config_busy')),
              Expanded(
                child: isDesktop
                    ? Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 640),
                          child: scrollForm,
                        ),
                      )
                    : scrollForm,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _WebDavConfigActionButtons extends StatelessWidget {
  const _WebDavConfigActionButtons({
    required this.busy,
    required this.onTestConnection,
    required this.onSave,
  });

  final bool busy;
  final VoidCallback onTestConnection;
  final VoidCallback onSave;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: TallySoftButton.icon(
            key: const Key('webdav_test_connection_button'),
            onPressed: busy ? null : onTestConnection,
            icon: const Icon(Icons.wifi_tethering, size: 18),
            label: const FittedBox(
              fit: BoxFit.scaleDown,
              child: Text('测试连接', maxLines: 1, softWrap: false),
            ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: FilledButton.icon(
            key: const Key('webdav_save_config_button'),
            onPressed: busy ? null : onSave,
            icon: const Icon(Icons.save_outlined, size: 18),
            label: const FittedBox(
              fit: BoxFit.scaleDown,
              child: Text('保存配置', maxLines: 1, softWrap: false),
            ),
          ),
        ),
      ],
    );
  }
}

/// Reusable WebDAV server connection form body shared by standalone
/// [WebDavConfigPage] (`/backup/webdav`) and inline sub-pages inside
/// `_BackupStrategySettingsSheet` (`TallyInlineStackModal`).
class WebDavConfigFormBody extends ConsumerStatefulWidget {
  const WebDavConfigFormBody({
    super.key,
    this.initialConfig,
    this.embeddedInModal = false,
    this.showActionButtons = true,
    this.onConfigChanged,
    this.onStateChanged,
  });

  final WebDavConfig? initialConfig;
  final bool embeddedInModal;
  final bool showActionButtons;
  final void Function({required bool cleared})? onConfigChanged;
  final VoidCallback? onStateChanged;

  @override
  ConsumerState<WebDavConfigFormBody> createState() =>
      WebDavConfigFormBodyState();
}

class WebDavConfigFormBodyState extends ConsumerState<WebDavConfigFormBody> {
  late WebDavConfig _baseConfig;
  late final TextEditingController _urlController;
  late final TextEditingController _usernameController;
  late final TextEditingController _passwordController;
  late final TextEditingController _remoteDirController;

  ProviderSubscription<AsyncValue<WebDavConfig>>? _configSub;
  bool _userTouched = false;
  bool _obscurePassword = true;
  bool _busy = false;
  String? _testStatusMessage;
  bool _testSucceeded = false;

  bool get isBusy => _busy;
  bool get isConfigured => _baseConfig.isConfigured;

  void _notifyParentState() {
    widget.onStateChanged?.call();
  }

  @override
  void initState() {
    super.initState();
    final cfg = widget.initialConfig ?? const WebDavConfig.unconfigured();
    _baseConfig = cfg;
    _urlController = TextEditingController(text: cfg.serverUrl);
    _usernameController = TextEditingController(text: cfg.username);
    _passwordController = TextEditingController(text: cfg.password);
    _remoteDirController = TextEditingController(
      text: cfg.remoteDirectory.isEmpty ? '/TallyIsle' : cfg.remoteDirectory,
    );
    if (widget.initialConfig == null) {
      _configSub = ref.listenManual<AsyncValue<WebDavConfig>>(
        webDavConfigProvider,
        (_, next) {
          final loaded = next.value;
          if (loaded != null) {
            _applyLoadedConfigIfUntouched(loaded);
          }
        },
      );
      unawaited(_loadStoredConfig());
    }
  }

  void _applyLoadedConfigIfUntouched(WebDavConfig loaded) {
    if (!mounted || _userTouched || _busy) return;
    setState(() {
      _baseConfig = loaded;
      _urlController.text = loaded.serverUrl;
      _usernameController.text = loaded.username;
      _passwordController.text = loaded.password;
      _remoteDirController.text = loaded.remoteDirectory.isEmpty
          ? '/TallyIsle'
          : loaded.remoteDirectory;
    });
    _notifyParentState();
  }

  Future<void> _loadStoredConfig() async {
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      final fresh = await service.getWebDavConfig();
      if (!mounted) return;
      _applyLoadedConfigIfUntouched(fresh);
    } catch (_) {
      // Keep unconfigured defaults if provider fails before user interaction.
    }
  }

  @override
  void dispose() {
    _configSub?.close();
    _urlController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _remoteDirController.dispose();
    super.dispose();
  }

  WebDavConfig _buildDraftConfig() {
    final remoteDir = _remoteDirController.text.trim().isEmpty
        ? '/TallyIsle'
        : _remoteDirController.text.trim();
    return _baseConfig.copyWith(
      serverUrl: _urlController.text.trim(),
      username: _usernameController.text.trim(),
      password: _passwordController.text,
      remoteDirectory: remoteDir,
    );
  }

  void _showToast(String text) {
    ScaffoldMessenger.maybeOf(context)
      ?..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> handleTestConnection() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _testStatusMessage = null;
    });
    _notifyParentState();
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.testWebDavConnection(_buildDraftConfig());
      if (!mounted) return;
      setState(() {
        _testSucceeded = true;
        _testStatusMessage = '连接成功，远端目录读写权限验证通过';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _testSucceeded = false;
        _testStatusMessage = safeMessage(e);
      });
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _notifyParentState();
      }
    }
  }

  Future<void> handleSave() async {
    if (_busy) return;
    final draft = _buildDraftConfig();
    if (!draft.isConfigured) {
      _showToast('请填写有效的 http/https 服务器地址、用户名与密码');
      return;
    }
    setState(() => _busy = true);
    _notifyParentState();
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.saveWebDavConfig(draft);
      ref
        ..invalidate(webDavConfigProvider)
        ..invalidate(cloudSyncSettingsProvider)
        ..invalidate(cloudSyncCursorProvider)
        ..invalidate(webDavBackupsProvider)
        ..invalidate(activeCloudBackupsProvider);
      if (!mounted) return;
      if (widget.embeddedInModal) {
        widget.onConfigChanged?.call(cleared: false);
        _showToast('WebDAV 配置已更新');
        TallyInlineStackScope.maybeOf(context)?.pop();
      } else if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop(true);
      } else {
        setState(() => _baseConfig = draft);
        _notifyParentState();
        _showToast('WebDAV 配置已更新');
      }
    } catch (e) {
      if (!mounted) return;
      _showToast(safeMessage(e));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _notifyParentState();
      }
    }
  }

  Future<void> handleClear() async {
    if (_busy) return;
    final confirmed = await confirm(
      context,
      title: '清除 WebDAV 配置？',
      message: '清除后将停止自动云备份，远端已上传的备份文件不会被删除。',
      ok: '清除',
    );
    if (!confirmed || !mounted) return;
    setState(() => _busy = true);
    _notifyParentState();
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.clearWebDavConfig();
      ref
        ..invalidate(webDavConfigProvider)
        ..invalidate(cloudSyncSettingsProvider)
        ..invalidate(cloudSyncCursorProvider)
        ..invalidate(webDavBackupsProvider)
        ..invalidate(activeCloudBackupsProvider);
      if (!mounted) return;
      if (widget.embeddedInModal) {
        widget.onConfigChanged?.call(cleared: true);
        _showToast('WebDAV 配置已清除');
        TallyInlineStackScope.maybeOf(context)?.pop();
      } else if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop(true);
      } else {
        setState(() {
          _baseConfig = WebDavConfig(
            includeAttachments: _baseConfig.includeAttachments,
            keepCount: _baseConfig.keepCount,
          );
          _urlController.clear();
          _usernameController.clear();
          _passwordController.clear();
          _remoteDirController.text = '/TallyIsle';
        });
        _notifyParentState();
        _showToast('WebDAV 配置已清除');
      }
    } catch (e) {
      if (!mounted) return;
      _showToast(safeMessage(e));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _notifyParentState();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Column(
      key: widget.embeddedInModal ? const Key('webdav_config_page') : null,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.embeddedInModal && _busy)
          const Padding(
            padding: EdgeInsets.only(bottom: 12),
            child: LinearProgressIndicator(key: Key('webdav_config_busy')),
          ),
        TallyFormCard(
          title: '服务器连接',
          spacing: 12,
          children: [
            TextField(
              key: const Key('webdav_url_input'),
              controller: _urlController,
              enabled: !_busy,
              keyboardType: TextInputType.url,
              onChanged: (_) => _userTouched = true,
              decoration: const InputDecoration(
                labelText: '服务器地址',
                hintText: 'https://dav.jianguoyun.com/dav/',
              ),
            ),
            TextField(
              key: const Key('webdav_username_input'),
              controller: _usernameController,
              enabled: !_busy,
              onChanged: (_) => _userTouched = true,
              decoration: const InputDecoration(labelText: '用户名 / 账号'),
            ),
            TextField(
              key: const Key('webdav_password_input'),
              controller: _passwordController,
              enabled: !_busy,
              obscureText: _obscurePassword,
              onChanged: (_) => _userTouched = true,
              decoration: InputDecoration(
                labelText: '密码 / 应用专用密码',
                suffixIcon: IconButton(
                  visualDensity: isDesktop ? VisualDensity.compact : null,
                  icon: Icon(
                    _obscurePassword ? Icons.visibility : Icons.visibility_off,
                  ),
                  onPressed: () =>
                      setState(() => _obscurePassword = !_obscurePassword),
                ),
              ),
            ),
            TextField(
              key: const Key('webdav_remote_dir_input'),
              controller: _remoteDirController,
              enabled: !_busy,
              onChanged: (_) => _userTouched = true,
              decoration: const InputDecoration(
                labelText: '远端存储目录',
                hintText: '/TallyIsle',
              ),
            ),
          ],
        ),
        if (_testStatusMessage != null) ...[
          const SizedBox(height: 12),
          Container(
            key: const Key('webdav_test_result_banner'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: _testSucceeded
                  ? Colors.green.withValues(alpha: isDark ? 0.18 : 0.12)
                  : Theme.of(context).colorScheme.errorContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              _testStatusMessage!,
              style: TextStyle(
                color: _testSucceeded
                    ? (isDark ? Colors.green.shade300 : Colors.green.shade800)
                    : Theme.of(context).colorScheme.onErrorContainer,
              ),
            ),
          ),
        ],
        if (widget.showActionButtons) ...[
          const SizedBox(height: 16),
          _WebDavConfigActionButtons(
            busy: _busy,
            onTestConnection: handleTestConnection,
            onSave: handleSave,
          ),
        ],
      ],
    );
  }
}
