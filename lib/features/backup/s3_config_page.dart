import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../data/backup/s3_client.dart';
import '../../domain/rules/s3_sigv4_rules.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'backup_providers.dart';

class S3ConfigPage extends StatefulWidget {
  const S3ConfigPage({super.key, this.initialConfig});

  final S3Config? initialConfig;

  @override
  State<S3ConfigPage> createState() => _S3ConfigPageState();
}

class _S3ConfigPageState extends State<S3ConfigPage> {
  final GlobalKey<S3ConfigFormBodyState> _formKey =
      GlobalKey<S3ConfigFormBodyState>();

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
      child: S3ConfigFormBody(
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
          key: const Key('s3_config_page'),
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: const Text('S3 对象存储配置'),
            actions: buildModalAppBarActions(
              context,
              isModal: isPopupModal,
              actions: [
                if (isConfigured)
                  TextButton(
                    key: const Key('s3_clear_config_button'),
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
                    child: _S3ConfigActionButtons(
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
                const LinearProgressIndicator(key: Key('s3_config_busy')),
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

class _S3ConfigActionButtons extends StatelessWidget {
  const _S3ConfigActionButtons({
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
            key: const Key('s3_test_connection_button'),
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
            key: const Key('s3_save_config_button'),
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

/// Reusable S3-compatible object storage connection form body shared by
/// standalone [S3ConfigPage] (`/backup/s3`) and inline sub-pages inside
/// `_BackupStrategySettingsSheet` (`TallyInlineStackModal`).
class S3ConfigFormBody extends ConsumerStatefulWidget {
  const S3ConfigFormBody({
    super.key,
    this.initialConfig,
    this.embeddedInModal = false,
    this.showActionButtons = true,
    this.onConfigChanged,
    this.onStateChanged,
  });

  final S3Config? initialConfig;
  final bool embeddedInModal;
  final bool showActionButtons;
  final void Function({required bool cleared})? onConfigChanged;
  final VoidCallback? onStateChanged;

  @override
  ConsumerState<S3ConfigFormBody> createState() => S3ConfigFormBodyState();
}

class S3ConfigFormBodyState extends ConsumerState<S3ConfigFormBody> {
  late S3Config _baseConfig;
  late final TextEditingController _endpointController;
  late final TextEditingController _regionController;
  late final TextEditingController _bucketController;
  late final TextEditingController _accessKeyController;
  late final TextEditingController _secretKeyController;
  late final TextEditingController _prefixController;

  late bool _forcePathStyle;
  ProviderSubscription<AsyncValue<S3Config>>? _configSub;
  bool _userTouched = false;
  bool _obscureSecretKey = true;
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
    final cfg = widget.initialConfig ?? const S3Config.unconfigured();
    _baseConfig = cfg;
    _endpointController = TextEditingController(text: cfg.endpoint);
    _regionController = TextEditingController(
      text: cfg.region.isEmpty ? defaultS3Region : cfg.region,
    );
    _bucketController = TextEditingController(text: cfg.bucket);
    _accessKeyController = TextEditingController(text: cfg.accessKeyId);
    _secretKeyController = TextEditingController(text: cfg.secretAccessKey);
    _prefixController = TextEditingController(
      text: cfg.remotePrefix.isEmpty ? defaultS3RemotePrefix : cfg.remotePrefix,
    );
    _forcePathStyle = cfg.forcePathStyle;

    if (widget.initialConfig == null) {
      _configSub = ref.listenManual<AsyncValue<S3Config>>(s3ConfigProvider, (
        _,
        next,
      ) {
        final loaded = next.value;
        if (loaded != null) {
          _applyLoadedConfigIfUntouched(loaded);
        }
      });
      unawaited(_loadStoredConfig());
    }
  }

  void _applyLoadedConfigIfUntouched(S3Config loaded) {
    if (!mounted || _userTouched || _busy) return;
    setState(() {
      _baseConfig = loaded;
      _endpointController.text = loaded.endpoint;
      _regionController.text = loaded.region.isEmpty
          ? defaultS3Region
          : loaded.region;
      _bucketController.text = loaded.bucket;
      _accessKeyController.text = loaded.accessKeyId;
      _secretKeyController.text = loaded.secretAccessKey;
      _prefixController.text = loaded.remotePrefix.isEmpty
          ? defaultS3RemotePrefix
          : loaded.remotePrefix;
      _forcePathStyle = loaded.forcePathStyle;
    });
    _notifyParentState();
  }

  Future<void> _loadStoredConfig() async {
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      final fresh = await service.getS3Config();
      if (!mounted) return;
      _applyLoadedConfigIfUntouched(fresh);
    } catch (_) {}
  }

  @override
  void dispose() {
    _configSub?.close();
    _endpointController.dispose();
    _regionController.dispose();
    _bucketController.dispose();
    _accessKeyController.dispose();
    _secretKeyController.dispose();
    _prefixController.dispose();
    super.dispose();
  }

  S3Config _buildDraftConfig() {
    final regionText = _regionController.text.trim().isEmpty
        ? defaultS3Region
        : _regionController.text.trim();
    final prefixText = _prefixController.text.trim().isEmpty
        ? defaultS3RemotePrefix
        : _prefixController.text.trim();
    return _baseConfig.copyWith(
      endpoint: _endpointController.text.trim(),
      region: regionText,
      bucket: _bucketController.text.trim(),
      accessKeyId: _accessKeyController.text.trim(),
      secretAccessKey: _secretKeyController.text,
      remotePrefix: prefixText,
      forcePathStyle: _forcePathStyle,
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
      await service.testS3Connection(_buildDraftConfig());
      if (!mounted) return;
      setState(() {
        _testSucceeded = true;
        _testStatusMessage = '连接成功，S3 签名认证与对象读写删除验证通过';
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
      _showToast('请填写有效的 Endpoint、Bucket、Access Key ID 与 Secret Key');
      return;
    }
    setState(() => _busy = true);
    _notifyParentState();
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.saveS3Config(draft);
      ref
        ..invalidate(s3ConfigProvider)
        ..invalidate(cloudSyncSettingsProvider)
        ..invalidate(cloudSyncCursorProvider)
        ..invalidate(s3BackupsProvider)
        ..invalidate(activeCloudBackupsProvider);
      if (!mounted) return;
      if (widget.embeddedInModal) {
        widget.onConfigChanged?.call(cleared: false);
        _showToast('S3 对象存储配置已更新');
        TallyInlineStackScope.maybeOf(context)?.pop();
      } else if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop(true);
      } else {
        setState(() => _baseConfig = draft);
        _notifyParentState();
        _showToast('S3 对象存储配置已更新');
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
      title: '清除 S3 对象存储配置？',
      message: '清除后将停止自动同步与自动云备份，存储桶内已有的数据不会被删除。',
      ok: '清除',
    );
    if (!confirmed || !mounted) return;
    setState(() => _busy = true);
    _notifyParentState();
    try {
      final service = await ref.read(tallyBackupServiceProvider.future);
      await service.clearS3Config();
      ref
        ..invalidate(s3ConfigProvider)
        ..invalidate(cloudSyncSettingsProvider)
        ..invalidate(cloudSyncCursorProvider)
        ..invalidate(s3BackupsProvider)
        ..invalidate(activeCloudBackupsProvider);
      if (!mounted) return;
      if (widget.embeddedInModal) {
        widget.onConfigChanged?.call(cleared: true);
        _showToast('S3 对象存储配置已清除');
        TallyInlineStackScope.maybeOf(context)?.pop();
      } else if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop(true);
      } else {
        setState(() {
          _baseConfig = S3Config(
            includeAttachments: _baseConfig.includeAttachments,
            keepCount: _baseConfig.keepCount,
            forcePathStyle: _forcePathStyle,
          );
          _endpointController.clear();
          _regionController.text = defaultS3Region;
          _bucketController.clear();
          _accessKeyController.clear();
          _secretKeyController.clear();
          _prefixController.text = defaultS3RemotePrefix;
        });
        _notifyParentState();
        _showToast('S3 对象存储配置已清除');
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
      key: widget.embeddedInModal ? const Key('s3_config_page') : null,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.embeddedInModal && _busy)
          const Padding(
            padding: EdgeInsets.only(bottom: 12),
            child: LinearProgressIndicator(key: Key('s3_config_busy')),
          ),
        TallyFormCard(
          title: '对象存储连接',
          subtitle:
              '兼容 AWS S3、Cloudflare R2、阿里云 OSS、腾讯云 COS、MinIO 与 Backblaze B2。',
          spacing: 12,
          children: [
            TextField(
              key: const Key('s3_endpoint_input'),
              controller: _endpointController,
              enabled: !_busy,
              keyboardType: TextInputType.url,
              onChanged: (_) => _userTouched = true,
              decoration: const InputDecoration(
                labelText: 'Endpoint 地址',
                hintText: 'https://<account>.r2.cloudflarestorage.com',
              ),
            ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('s3_region_input'),
                    controller: _regionController,
                    enabled: !_busy,
                    onChanged: (_) => _userTouched = true,
                    decoration: const InputDecoration(
                      labelText: 'Region 区域',
                      hintText: 'auto / us-east-1',
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    key: const Key('s3_bucket_input'),
                    controller: _bucketController,
                    enabled: !_busy,
                    onChanged: (_) => _userTouched = true,
                    decoration: const InputDecoration(
                      labelText: 'Bucket 桶名称',
                      hintText: 'tallyisle-data',
                    ),
                  ),
                ),
              ],
            ),
            TextField(
              key: const Key('s3_access_key_input'),
              controller: _accessKeyController,
              enabled: !_busy,
              onChanged: (_) => _userTouched = true,
              decoration: const InputDecoration(labelText: 'Access Key ID'),
            ),
            TextField(
              key: const Key('s3_secret_key_input'),
              controller: _secretKeyController,
              enabled: !_busy,
              obscureText: _obscureSecretKey,
              onChanged: (_) => _userTouched = true,
              decoration: InputDecoration(
                labelText: 'Secret Access Key',
                suffixIcon: IconButton(
                  visualDensity: isDesktop ? VisualDensity.compact : null,
                  icon: Icon(
                    _obscureSecretKey ? Icons.visibility : Icons.visibility_off,
                  ),
                  onPressed: () =>
                      setState(() => _obscureSecretKey = !_obscureSecretKey),
                ),
              ),
            ),
            TextField(
              key: const Key('s3_prefix_input'),
              controller: _prefixController,
              enabled: !_busy,
              onChanged: (_) => _userTouched = true,
              decoration: const InputDecoration(
                labelText: '远端对象前缀（Prefix）',
                hintText: 'TallyIsle',
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        TallySettingsCard(
          children: [
            TallySwitchRow(
              switchKey: const Key('s3_path_style_switch'),
              title: 'Path-Style 路径寻址模式',
              subtitle: _forcePathStyle
                  ? '默认开启（endpoint/bucket/key），广泛兼容 MinIO、R2 与自建服务'
                  : 'Virtual-Hosted 虚拟主机模式（bucket.endpoint/key），适用于强制子域名的对象存储',
              value: _forcePathStyle,
              enabled: !_busy,
              onChanged: (val) {
                _userTouched = true;
                setState(() => _forcePathStyle = val);
              },
            ),
          ],
        ),
        if (_testStatusMessage != null) ...[
          const SizedBox(height: 12),
          Container(
            key: const Key('s3_test_result_banner'),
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
          _S3ConfigActionButtons(
            busy: _busy,
            onTestConnection: handleTestConnection,
            onSave: handleSave,
          ),
        ],
      ],
    );
  }
}
