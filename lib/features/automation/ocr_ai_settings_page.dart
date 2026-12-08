import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../data/automation/ocr_service.dart';
import '../../domain/rules/ocr_bill_rules.dart';
import '../../domain/rules/smart_bill_nlp_rules.dart';
import '../../domain/rules/url_scheme_rules.dart' show parseUrlMoney;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'automation_providers.dart';

/// Opens a centered borderless `20dp` [Dialog] (`maxWidth: 520`) on desktop/tablet
/// or a `20dp` modal bottom sheet with drag handle and keyboard-inset padding on
/// mobile.
Future<T?> showAutomationAdaptiveSheetOrDialog<T>(
  BuildContext context, {
  Key? panelKey,
  required Widget Function(BuildContext panelContext) builder,
}) {
  if (DesktopAdaptive.useCenteredModalDialog(context)) {
    return showDialog<T>(
      context: context,
      useRootNavigator: true,
      builder: (dialogCtx) {
        final scheme = Theme.of(dialogCtx).colorScheme;
        final isDesktop = DesktopAdaptive.isDesktop(dialogCtx);
        final maxHeight = (MediaQuery.sizeOf(dialogCtx).height - 48.0).clamp(
          240.0,
          720.0,
        );
        Widget content = builder(dialogCtx);
        if (isDesktop) {
          content = DefaultTextStyle.merge(
            style: const TextStyle(fontFamilyFallback: desktopCjkFontFallback),
            child: content,
          );
        }
        return Dialog(
          key: panelKey,
          elevation: 0,
          backgroundColor: scheme.surface,
          surfaceTintColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 24,
            vertical: 24,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 520, maxHeight: maxHeight),
            child: content,
          ),
        );
      },
    );
  }

  return showModalBottomSheet<T>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    elevation: 0,
    backgroundColor: Theme.of(context).colorScheme.surface,
    clipBehavior: Clip.antiAlias,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) {
      final bottomInset = MediaQuery.viewInsetsOf(ctx).bottom;
      return Padding(
        key: panelKey,
        padding: EdgeInsets.only(bottom: bottomInset),
        child: builder(ctx),
      );
    },
  );
}

/// Shared layout shell for panels presented via
/// [showAutomationAdaptiveSheetOrDialog]: pinned header row (with right-aligned
/// [CloseButton] on centered dialogs and drag-handle-only on mobile sheets),
/// cleanly clipped scrollable body, and optional bottom action row.
class AutomationAdaptivePanel extends StatelessWidget {
  const AutomationAdaptivePanel({
    super.key,
    required this.title,
    required this.body,
    this.actions = const [],
    this.onClose,
  });

  final String title;
  final Widget body;
  final List<Widget> actions;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final horizontalPad = isDialog ? 20.0 : 16.0;
    final closeCallback = onClose ?? () => Navigator.of(context).maybePop();

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            horizontalPad,
            isDialog ? 14 : 2,
            isDialog ? 10 : horizontalPad,
            10,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (isDialog) ...[
                const SizedBox(width: 8),
                CloseButton(onPressed: closeCallback),
              ],
            ],
          ),
        ),
        Flexible(
          child: ClipRect(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(
                horizontalPad,
                6,
                horizontalPad,
                actions.isEmpty ? (isDialog ? 20 : 20) : 12,
              ),
              child: body,
            ),
          ),
        ),
        if (actions.isNotEmpty)
          SafeArea(
            top: false,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                horizontalPad,
                4,
                horizontalPad,
                isDialog ? 16 : 14,
              ),
              child: Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: actions,
              ),
            ),
          ),
      ],
    );
  }
}

/// Opens the adaptive candidate amount/remark editor sheet or dialog.
Future<OcrBillCandidate?> showCandidateEditSheetOrDialog(
  BuildContext context,
  OcrBillCandidate candidate,
) {
  return showAutomationAdaptiveSheetOrDialog<OcrBillCandidate>(
    context,
    panelKey: const Key('ocr_edit_candidate_dialog'),
    builder: (_) => _EditCandidatePanel(candidate: candidate),
  );
}

class _EditCandidatePanel extends StatefulWidget {
  const _EditCandidatePanel({required this.candidate});

  final OcrBillCandidate candidate;

  @override
  State<_EditCandidatePanel> createState() => _EditCandidatePanelState();
}

class _EditCandidatePanelState extends State<_EditCandidatePanel> {
  late final TextEditingController _amountController;
  late final TextEditingController _remarkController;
  String? _error;

  @override
  void initState() {
    super.initState();
    _amountController = TextEditingController(
      text: widget.candidate.money.decimal,
    );
    _remarkController = TextEditingController(text: widget.candidate.remark);
  }

  @override
  void dispose() {
    _amountController.dispose();
    _remarkController.dispose();
    super.dispose();
  }

  void _submit() {
    try {
      final money = parseUrlMoney(_amountController.text, fieldLabel: '金额');
      Navigator.of(context).pop(
        widget.candidate.copyWith(
          money: money,
          remark: _remarkController.text.trim(),
        ),
      );
    } catch (e) {
      setState(() => _error = safeMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AutomationAdaptivePanel(
      title: '修改识别记录',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: const Key('ocr_edit_amount_input'),
            controller: _amountController,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(
              labelText:
                  widget.candidate.sourceCurrency == null ||
                      widget.candidate.sourceCurrency == 'CNY'
                  ? '金额（元）'
                  : '金额（${widget.candidate.sourceCurrency}）',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('ocr_edit_remark_input'),
            controller: _remarkController,
            decoration: const InputDecoration(labelText: '备注'),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(_error!, style: TextStyle(color: scheme.error)),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('ocr_edit_save_button'),
          onPressed: _submit,
          child: const Text('确定'),
        ),
      ],
    );
  }
}

/// Shared `16dp` borderless single-line status strip summarizing the active OCR
/// channel, speech channel, and AI parser status, with a compact [TallySoftButton]
/// (`ocr_config_button`) opening [OcrAiSettingsPage].
class OcrProviderStatusCard extends StatelessWidget {
  const OcrProviderStatusCard({
    super.key,
    required this.provider,
    required this.config,
    required this.aiConfig,
    this.speechConfig,
    required this.onConfigure,
  });

  final OcrProvider provider;
  final OcrEndpointConfig config;
  final AiBillParserConfig aiConfig;
  final SpeechEngineConfig? speechConfig;
  final VoidCallback onConfigure;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final configured = provider.isConfigured;
    final titleLabel = switch (provider.id) {
      'ai_vision' => 'AI 识图',
      'configurable_http' => 'HTTP 识图',
      _ => '识图与解析',
    };
    final showAiPill = aiConfig.isConfigured && provider.id != 'ai_vision';
    final showSpeechPill = speechConfig?.isCustomHttpConfigured == true;

    return Card(
      key: const Key('ocr_provider_status_card'),
      margin: EdgeInsets.zero,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: tallyCardColor(context),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyCardRadius),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            Icon(
              provider.id == 'native_offline'
                  ? Icons.offline_bolt_outlined
                  : (configured
                        ? Icons.cloud_done_outlined
                        : Icons.cloud_off_outlined),
              size: 18,
              color: configured ? scheme.primary : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        titleLabel,
                        maxLines: 1,
                        softWrap: false,
                        style: theme.textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        key: const Key('ocr_provider_status_badge'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: configured
                              ? scheme.primaryContainer
                              : scheme.tertiaryContainer,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          provider.statusLabel,
                          maxLines: 1,
                          softWrap: false,
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: configured
                                ? scheme.onPrimaryContainer
                                : scheme.onTertiaryContainer,
                          ),
                        ),
                      ),
                      if (showSpeechPill) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.secondaryContainer,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            '自定义语音',
                            maxLines: 1,
                            softWrap: false,
                            style: theme.textTheme.labelSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                              color: scheme.onSecondaryContainer,
                            ),
                          ),
                        ),
                      ],
                      if (showAiPill) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.secondaryContainer,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            'AI 增强',
                            maxLines: 1,
                            softWrap: false,
                            style: theme.textTheme.labelSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                              color: scheme.onSecondaryContainer,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            TallySoftButton(
              key: const Key('ocr_config_button'),
              compact: true,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              onPressed: onConfigure,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  configured ? '识别设置' : '配置接口',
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

/// Adaptive unified recognition engine settings page (`maxWidth: 680` on desktop,
/// `560×720` centered modal when pushed via [pushDesktopModalOrMaterialRoute])
/// configuring image OCR, speech STT, and multi-protocol AI parsing (`ADR-017`).
class OcrAiSettingsPage extends ConsumerStatefulWidget {
  const OcrAiSettingsPage({
    super.key,
    this.initialOcr,
    this.initialAi,
    this.initialSpeech,
  });

  final OcrEndpointConfig? initialOcr;
  final AiBillParserConfig? initialAi;
  final SpeechEngineConfig? initialSpeech;

  @override
  ConsumerState<OcrAiSettingsPage> createState() => _OcrAiSettingsPageState();
}

class _OcrAiSettingsPageState extends ConsumerState<OcrAiSettingsPage> {
  late OcrEndpointConfig _baseOcr;
  late AiBillParserConfig _baseAi;
  late SpeechEngineConfig _baseSpeech;

  // 1. Image OCR fields
  late OcrModePreference _mode;
  late OcrHttpPayloadFormat _ocrPayloadFormat;
  late final TextEditingController _urlController;
  late final TextEditingController _apiKeyController;
  late final TextEditingController _ocrFileFieldController;
  late final TextEditingController _ocrResponsePathController;
  late final TextEditingController _ocrHeadersController;

  // 2. Speech STT fields
  late SpeechEngineMode _speechMode;
  late final TextEditingController _speechUrlController;
  late final TextEditingController _speechModelController;
  late final TextEditingController _speechApiKeyController;
  late final TextEditingController _speechPromptController;
  late final TextEditingController _speechHeadersController;

  // 3. Multi-protocol AI fields
  late bool _aiEnabled;
  late AiApiProtocol _aiProtocol;
  late bool _aiUseForImages;
  late bool _aiFallbackOnly;
  late final TextEditingController _aiBaseUrlController;
  late final TextEditingController _aiModelController;
  late final TextEditingController _aiApiKeyController;
  late final TextEditingController _aiCustomPromptController;
  late final TextEditingController _aiHeadersController;

  ProviderSubscription<AsyncValue<OcrEndpointConfig>>? _ocrSub;
  ProviderSubscription<AsyncValue<AiBillParserConfig>>? _aiSub;
  ProviderSubscription<AsyncValue<SpeechEngineConfig>>? _speechSub;
  final CommandIds _commandIds = CommandIds();

  bool _userTouched = false;
  bool _saving = false;
  String? _error;

  bool _testingOcr = false;
  String? _ocrTestMessage;
  bool _ocrTestSuccess = false;

  bool _testingSpeech = false;
  String? _speechTestMessage;
  bool _speechTestSuccess = false;

  bool _testingAi = false;
  String? _aiTestMessage;
  bool _aiTestSuccess = false;

  bool _hideOcrHeaders = true;
  bool _hideSpeechHeaders = true;
  bool _hideAiHeaders = true;

  @override
  void initState() {
    super.initState();
    final seedOcr =
        widget.initialOcr ??
        ref.read(ocrConfigProvider).value ??
        const OcrEndpointConfig();
    final seedAi =
        widget.initialAi ??
        ref.read(aiBillParserConfigProvider).value ??
        const AiBillParserConfig();
    final seedSpeech =
        widget.initialSpeech ??
        ref.read(speechEngineConfigProvider).value ??
        const SpeechEngineConfig();

    _baseOcr = seedOcr;
    _baseAi = seedAi;
    _baseSpeech = seedSpeech;

    _mode = seedOcr.effectiveMode;
    _ocrPayloadFormat = seedOcr.payloadFormat;
    _urlController = TextEditingController(text: seedOcr.endpointUrl);
    _apiKeyController = TextEditingController(text: seedOcr.apiKey);
    _ocrFileFieldController = TextEditingController(
      text: seedOcr.fileFieldName,
    );
    _ocrResponsePathController = TextEditingController(
      text: seedOcr.responseTextPath,
    );
    _ocrHeadersController = TextEditingController(
      text: formatHttpCustomHeadersText(seedOcr.customHeaders),
    );

    _speechMode = seedSpeech.mode;
    _speechUrlController = TextEditingController(text: seedSpeech.endpointUrl);
    _speechModelController = TextEditingController(text: seedSpeech.model);
    _speechApiKeyController = TextEditingController(text: seedSpeech.apiKey);
    _speechPromptController = TextEditingController(text: seedSpeech.prompt);
    _speechHeadersController = TextEditingController(
      text: formatHttpCustomHeadersText(seedSpeech.customHeaders),
    );

    _aiEnabled = seedAi.enabled;
    _aiProtocol = seedAi.protocol;
    _aiUseForImages = seedAi.useForImages;
    _aiFallbackOnly = seedAi.fallbackOnly;
    _aiBaseUrlController = TextEditingController(text: seedAi.baseUrl);
    _aiModelController = TextEditingController(text: seedAi.model);
    _aiApiKeyController = TextEditingController(text: seedAi.apiKey);
    _aiCustomPromptController = TextEditingController(
      text: seedAi.customPrompt,
    );
    _aiHeadersController = TextEditingController(
      text: formatHttpCustomHeadersText(seedAi.customHeaders),
    );

    if (widget.initialOcr == null) {
      _ocrSub = ref.listenManual<AsyncValue<OcrEndpointConfig>>(
        ocrConfigProvider,
        (_, next) {
          final loaded = next.value;
          if (loaded != null) {
            _applyLoadedOcrIfUntouched(loaded);
          }
        },
      );
    }
    if (widget.initialAi == null) {
      _aiSub = ref.listenManual<AsyncValue<AiBillParserConfig>>(
        aiBillParserConfigProvider,
        (_, next) {
          final loaded = next.value;
          if (loaded != null) {
            _applyLoadedAiIfUntouched(loaded);
          }
        },
      );
    }
    if (widget.initialSpeech == null) {
      _speechSub = ref.listenManual<AsyncValue<SpeechEngineConfig>>(
        speechEngineConfigProvider,
        (_, next) {
          final loaded = next.value;
          if (loaded != null) {
            _applyLoadedSpeechIfUntouched(loaded);
          }
        },
      );
    }
    if (widget.initialOcr == null ||
        widget.initialAi == null ||
        widget.initialSpeech == null) {
      unawaited(_loadStoredConfigs());
    }
  }

  void _applyLoadedOcrIfUntouched(OcrEndpointConfig loaded) {
    if (!mounted || _userTouched || _saving) return;
    setState(() {
      _baseOcr = loaded;
      _mode = loaded.effectiveMode;
      _ocrPayloadFormat = loaded.payloadFormat;
      _urlController.text = loaded.endpointUrl;
      _apiKeyController.text = loaded.apiKey;
      _ocrFileFieldController.text = loaded.fileFieldName;
      _ocrResponsePathController.text = loaded.responseTextPath;
      _ocrHeadersController.text = formatHttpCustomHeadersText(
        loaded.customHeaders,
      );
    });
  }

  void _applyLoadedSpeechIfUntouched(SpeechEngineConfig loaded) {
    if (!mounted || _userTouched || _saving) return;
    setState(() {
      _baseSpeech = loaded;
      _speechMode = loaded.mode;
      _speechUrlController.text = loaded.endpointUrl;
      _speechModelController.text = loaded.model;
      _speechApiKeyController.text = loaded.apiKey;
      _speechPromptController.text = loaded.prompt;
      _speechHeadersController.text = formatHttpCustomHeadersText(
        loaded.customHeaders,
      );
    });
  }

  void _applyLoadedAiIfUntouched(AiBillParserConfig loaded) {
    if (!mounted || _userTouched || _saving) return;
    setState(() {
      _baseAi = loaded;
      _aiEnabled = loaded.enabled;
      _aiProtocol = loaded.protocol;
      _aiUseForImages = loaded.useForImages;
      _aiFallbackOnly = loaded.fallbackOnly;
      _aiBaseUrlController.text = loaded.baseUrl;
      _aiModelController.text = loaded.model;
      _aiApiKeyController.text = loaded.apiKey;
      _aiCustomPromptController.text = loaded.customPrompt;
      _aiHeadersController.text = formatHttpCustomHeadersText(
        loaded.customHeaders,
      );
    });
  }

  Future<void> _loadStoredConfigs() async {
    try {
      if (widget.initialOcr == null || widget.initialSpeech == null) {
        final ocrService = await ref.read(ocrServiceProvider.future);
        if (widget.initialOcr == null) {
          final freshOcr = await ocrService.getConfig();
          if (mounted) _applyLoadedOcrIfUntouched(freshOcr);
        }
        if (widget.initialSpeech == null) {
          final freshSpeech = await ocrService.getSpeechConfig();
          if (mounted) _applyLoadedSpeechIfUntouched(freshSpeech);
        }
      }
      if (widget.initialAi == null) {
        final autoService = await ref.read(autoBillServiceProvider.future);
        final freshAi = await autoService.getAiParserConfig();
        if (mounted) _applyLoadedAiIfUntouched(freshAi);
      }
    } catch (_) {
      // Keep default unconfigured values if read fails before user edits.
    }
  }

  @override
  void dispose() {
    _ocrSub?.close();
    _aiSub?.close();
    _speechSub?.close();
    _urlController.dispose();
    _apiKeyController.dispose();
    _ocrFileFieldController.dispose();
    _ocrResponsePathController.dispose();
    _ocrHeadersController.dispose();
    _speechUrlController.dispose();
    _speechModelController.dispose();
    _speechApiKeyController.dispose();
    _speechPromptController.dispose();
    _speechHeadersController.dispose();
    _aiBaseUrlController.dispose();
    _aiModelController.dispose();
    _aiApiKeyController.dispose();
    _aiCustomPromptController.dispose();
    _aiHeadersController.dispose();
    super.dispose();
  }

  OcrEndpointConfig _buildDraftOcr() {
    final effectiveMode =
        _mode == OcrModePreference.nativeOffline &&
            _urlController.text.trim().isNotEmpty
        ? OcrModePreference.customHttp
        : _mode;
    final isHttp = effectiveMode == OcrModePreference.customHttp;
    return OcrEndpointConfig(
      mode: effectiveMode,
      endpointUrl: effectiveMode == OcrModePreference.nativeOffline
          ? ''
          : _urlController.text,
      apiKey: effectiveMode == OcrModePreference.nativeOffline
          ? ''
          : _apiKeyController.text,
      timeoutSeconds: _baseOcr.timeoutSeconds,
      payloadFormat: isHttp
          ? _ocrPayloadFormat
          : OcrHttpPayloadFormat.base64Json,
      fileFieldName: isHttp ? _ocrFileFieldController.text : '',
      responseTextPath: isHttp ? _ocrResponsePathController.text : '',
      customHeaders: isHttp
          ? parseHttpCustomHeadersText(_ocrHeadersController.text)
          : const <String, String>{},
    );
  }

  SpeechEngineConfig _buildDraftSpeech() {
    final isHttp = _speechMode == SpeechEngineMode.customHttp;
    return SpeechEngineConfig(
      mode: _speechMode,
      endpointUrl: isHttp ? _speechUrlController.text : '',
      apiKey: isHttp ? _speechApiKeyController.text : '',
      model: isHttp ? _speechModelController.text : '',
      language: _baseSpeech.language,
      prompt: isHttp ? _speechPromptController.text : '',
      customHeaders: isHttp
          ? parseHttpCustomHeadersText(_speechHeadersController.text)
          : const <String, String>{},
      timeoutSeconds: _baseSpeech.timeoutSeconds,
    );
  }

  AiBillParserConfig _buildDraftAi({
    required OcrModePreference effectiveOcrMode,
  }) {
    final wantAiEnabled =
        _aiEnabled || effectiveOcrMode == OcrModePreference.aiVision;
    final wantAiImages =
        _aiUseForImages || effectiveOcrMode == OcrModePreference.aiVision;
    return AiBillParserConfig(
      enabled: wantAiEnabled,
      protocol: _aiProtocol,
      baseUrl: _aiBaseUrlController.text,
      apiKey: _aiApiKeyController.text,
      model: _aiModelController.text,
      useForImages: wantAiImages,
      fallbackOnly: _aiFallbackOnly,
      timeoutSeconds: _baseAi.timeoutSeconds,
      customPrompt: _aiCustomPromptController.text,
      customHeaders: wantAiEnabled
          ? parseHttpCustomHeadersText(_aiHeadersController.text)
          : _baseAi.customHeaders,
    );
  }

  Future<void> _testOcrEndpoint() async {
    if (_testingOcr || _saving) return;
    setState(() {
      _testingOcr = true;
      _ocrTestMessage = null;
      _error = null;
    });
    try {
      final ocrService = await ref.read(ocrServiceProvider.future);
      final draft = _buildDraftOcr().copyWith(
        mode: OcrModePreference.customHttp,
      );
      final msg = await ocrService.testHttpEndpoint(draft);
      if (!mounted) return;
      setState(() {
        _ocrTestSuccess = true;
        _ocrTestMessage = msg;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _ocrTestSuccess = false;
        _ocrTestMessage = safeMessage(e);
      });
    } finally {
      if (mounted) setState(() => _testingOcr = false);
    }
  }

  Future<void> _testSpeechConnection() async {
    if (_testingSpeech || _saving) return;
    setState(() {
      _testingSpeech = true;
      _speechTestMessage = null;
      _error = null;
    });
    try {
      final transcriber = ref.read(speechTranscriberProvider);
      final draft = _buildDraftSpeech().copyWith(
        mode: SpeechEngineMode.customHttp,
      );
      final msg = await transcriber.testConnection(draft);
      if (!mounted) return;
      setState(() {
        _speechTestSuccess = true;
        _speechTestMessage = msg;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _speechTestSuccess = false;
        _speechTestMessage = safeMessage(e);
      });
    } finally {
      if (mounted) setState(() => _testingSpeech = false);
    }
  }

  Future<void> _testAiConnection() async {
    if (_testingAi || _saving) return;
    setState(() {
      _testingAi = true;
      _aiTestMessage = null;
      _error = null;
    });
    try {
      final aiClient = ref.read(aiBillParserClientProvider);
      final draft = AiBillParserConfig(
        enabled: true,
        protocol: _aiProtocol,
        baseUrl: _aiBaseUrlController.text,
        apiKey: _aiApiKeyController.text,
        model: _aiModelController.text,
        useForImages: _aiUseForImages,
        fallbackOnly: _aiFallbackOnly,
        timeoutSeconds: _baseAi.timeoutSeconds,
        customPrompt: _aiCustomPromptController.text,
        customHeaders: parseHttpCustomHeadersText(_aiHeadersController.text),
      );
      final msg = await aiClient.testConnection(draft);
      if (!mounted) return;
      setState(() {
        _aiTestSuccess = true;
        _aiTestMessage = msg;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _aiTestSuccess = false;
        _aiTestMessage = safeMessage(e);
      });
    } finally {
      if (mounted) setState(() => _testingAi = false);
    }
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final ocrService = await ref.read(ocrServiceProvider.future);
      final autoService = await ref.read(autoBillServiceProvider.future);

      final nextOcr = _buildDraftOcr();
      final nextSpeech = _buildDraftSpeech();
      final nextAi = _buildDraftAi(effectiveOcrMode: nextOcr.mode);

      await ocrService.saveConfig(
        commandId: _commandIds.forPayload(['save-ocr-cfg', nextOcr.encode()]),
        config: nextOcr,
      );
      await ocrService.saveSpeechConfig(
        commandId: _commandIds.forPayload([
          'save-speech-cfg',
          nextSpeech.encode(),
        ]),
        config: nextSpeech,
      );
      await autoService.saveAiParserConfig(
        commandId: _commandIds.forPayload(['save-ai-cfg', nextAi.encode()]),
        config: nextAi,
      );
      if (!mounted) return;
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop(true);
      } else {
        setState(() {
          _baseOcr = nextOcr;
          _baseSpeech = nextSpeech;
          _baseAi = nextAi;
          _userTouched = false;
        });
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('智能识别引擎设置已保存')));
      }
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _clear() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final ocrService = await ref.read(ocrServiceProvider.future);
      final autoService = await ref.read(autoBillServiceProvider.future);
      final ts = DateTime.now().millisecondsSinceEpoch;
      await ocrService.clearConfig(
        commandId: _commandIds.forPayload(['clear-ocr-cfg', ts]),
      );
      await ocrService.clearSpeechConfig(
        commandId: _commandIds.forPayload(['clear-speech-cfg', ts]),
      );
      await autoService.saveAiParserConfig(
        commandId: _commandIds.forPayload(['clear-ai-cfg', ts]),
        config: const AiBillParserConfig(),
      );
      if (!mounted) return;
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop(true);
      } else {
        setState(() {
          _baseOcr = const OcrEndpointConfig();
          _baseSpeech = const SpeechEngineConfig();
          _baseAi = const AiBillParserConfig();
          _mode = OcrModePreference.nativeOffline;
          _ocrPayloadFormat = OcrHttpPayloadFormat.base64Json;
          _urlController.clear();
          _apiKeyController.clear();
          _ocrFileFieldController.clear();
          _ocrResponsePathController.clear();
          _ocrHeadersController.clear();
          _speechMode = SpeechEngineMode.nativeOffline;
          _speechUrlController.clear();
          _speechModelController.clear();
          _speechApiKeyController.clear();
          _speechPromptController.clear();
          _speechHeadersController.clear();
          _aiEnabled = false;
          _aiProtocol = AiApiProtocol.openaiCompatible;
          _aiUseForImages = false;
          _aiFallbackOnly = true;
          _aiBaseUrlController.clear();
          _aiModelController.clear();
          _aiApiKeyController.clear();
          _aiCustomPromptController.clear();
          _aiHeadersController.clear();
          _ocrTestMessage = null;
          _speechTestMessage = null;
          _aiTestMessage = null;
          _userTouched = false;
        });
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('已恢复默认识别引擎设置')));
      }
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _buildProbeResultBanner({
    required Key key,
    required bool success,
    required String message,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: success ? scheme.secondaryContainer : scheme.errorContainer,
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
      ),
      child: Text(
        message,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          color: success
              ? scheme.onSecondaryContainer
              : scheme.onErrorContainer,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  String? _matchedSpeechPresetId() {
    final url = _speechUrlController.text.trim();
    final model = _speechModelController.text.trim();
    for (final preset in speechProviderPresets) {
      if (preset.endpointUrl == url && preset.model == model) {
        return preset.id;
      }
    }
    return null;
  }

  String? _matchedAiPresetId() {
    final url = _aiBaseUrlController.text.trim();
    final model = _aiModelController.text.trim();
    for (final preset in aiProviderPresets) {
      if (preset.protocol == _aiProtocol &&
          preset.baseUrl == url &&
          preset.exampleModel == model) {
        return preset.id;
      }
    }
    return null;
  }

  Future<void> _pickSpeechPreset() async {
    if (_saving) return;
    final currentId = _matchedSpeechPresetId() ?? '';
    final pickedId = await showTallyOptionSheetOrDialog<String>(
      context: context,
      title: '选择语音服务商预设',
      selectedValue: currentId,
      options: [
        for (final preset in speechProviderPresets)
          TallyOptionItem<String>(
            key: Key('speech_preset_${preset.id}'),
            value: preset.id,
            label: preset.name,
            subtitle: '${preset.model} · ${preset.endpointUrl}',
          ),
      ],
    );
    if (pickedId == null || !mounted) return;
    final preset = speechProviderPresets
        .where((p) => p.id == pickedId)
        .firstOrNull;
    if (preset == null) return;
    setState(() {
      _userTouched = true;
      _speechUrlController.text = preset.endpointUrl;
      _speechModelController.text = preset.model;
    });
  }

  Future<void> _pickAiPreset() async {
    if (_saving) return;
    final currentId = _matchedAiPresetId() ?? '';
    final pickedId = await showTallyOptionSheetOrDialog<String>(
      context: context,
      title: '选择 AI 服务商预设',
      selectedValue: currentId,
      options: [
        for (final preset in aiProviderPresets)
          TallyOptionItem<String>(
            key: Key('ocr_ai_preset_${preset.id}'),
            value: preset.id,
            label: preset.name,
            subtitle: '${preset.exampleModel} · ${preset.baseUrl}',
          ),
      ],
    );
    if (pickedId == null || !mounted) return;
    final preset = aiProviderPresets.where((p) => p.id == pickedId).firstOrNull;
    if (preset == null) return;
    setState(() {
      _userTouched = true;
      _aiProtocol = preset.protocol;
      _aiBaseUrlController.text = preset.baseUrl;
      _aiModelController.text = preset.exampleModel;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);
    final hasCustomConfig =
        !_baseOcr.isDefault ||
        !_baseSpeech.isDefault ||
        _baseAi != const AiBillParserConfig();
    final showAiFields = _aiEnabled || _mode == OcrModePreference.aiVision;

    final modeStatusHint = switch (_mode) {
      OcrModePreference.nativeOffline =>
        'Android / iOS / HarmonyOS 默认调用系统本机离线识别引擎，无需联网与密钥；桌面端可直接解析文本或切换在线通道。',
      OcrModePreference.customHttp =>
        '将账单图片发送至自定义 HTTP 识别接口（支持 Base64 JSON 与表单文件上传）提取文字。',
      OcrModePreference.aiVision => '直接调用下方支持视觉能力的 AI 模型识别账单截图并提取金额、分类与商户。',
    };

    final speechStatusHint = switch (_speechMode) {
      SpeechEngineMode.nativeOffline =>
        'Android / iOS / HarmonyOS 默认调用系统端侧语音识别；桌面端或追求更高方言准确率可切换自定义语音接口。',
      SpeechEngineMode.customHttp =>
        '录音采集为 16kHz 单声道 WAV 后调用兼容 Whisper / SenseVoice 的语音识别接口，全平台可用。',
    };

    final actionButtons = isDesktop && hasCustomConfig
        ? Row(
            children: [
              TallySoftButton(
                key: const Key('ocr_config_clear_button'),
                onPressed: _saving ? null : _clear,
                child: const FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text('恢复默认', maxLines: 1, softWrap: false),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  key: const Key('ocr_config_save_button'),
                  onPressed: _saving ? null : _save,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      _saving ? '保存中…' : '保存配置',
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
              ),
            ],
          )
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  key: const Key('ocr_config_save_button'),
                  onPressed: _saving ? null : _save,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      _saving ? '保存中…' : '保存配置',
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
              ),
              if (hasCustomConfig) ...[
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: TallySoftButton(
                    key: const Key('ocr_config_clear_button'),
                    onPressed: _saving ? null : _clear,
                    child: const FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('恢复默认', maxLines: 1, softWrap: false),
                    ),
                  ),
                ),
              ],
            ],
          );

    final matchedSpeechPreset = speechProviderPresets
        .where((p) => p.id == _matchedSpeechPresetId())
        .firstOrNull;
    final matchedAiPreset = aiProviderPresets
        .where((p) => p.id == _matchedAiPresetId())
        .firstOrNull;

    final scrollForm = SingleChildScrollView(
      padding: isDesktop
          ? const EdgeInsets.fromLTRB(20, 12, 20, 16)
          : const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TallySettingsSection.cards(
            title: '图片识别引擎',
            cards: [
              TallyFormCard(
                spacing: 12,
                children: [
                  SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<OcrModePreference>(
                      key: const Key('ocr_mode_segment'),
                      showSelectedIcon: false,
                      segments: const [
                        ButtonSegment(
                          value: OcrModePreference.nativeOffline,
                          label: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text('本机离线', maxLines: 1, softWrap: false),
                          ),
                        ),
                        ButtonSegment(
                          value: OcrModePreference.customHttp,
                          label: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              'HTTP OCR',
                              maxLines: 1,
                              softWrap: false,
                            ),
                          ),
                        ),
                        ButtonSegment(
                          value: OcrModePreference.aiVision,
                          label: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text('AI 识图', maxLines: 1, softWrap: false),
                          ),
                        ),
                      ],
                      selected: {_mode},
                      onSelectionChanged: _saving
                          ? null
                          : (s) => setState(() {
                              _userTouched = true;
                              _mode = s.first;
                              if (_mode == OcrModePreference.aiVision) {
                                _aiEnabled = true;
                                _aiUseForImages = true;
                              }
                            }),
                    ),
                  ),
                  Text(
                    modeStatusHint,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  if (_mode == OcrModePreference.customHttp) ...[
                    TextField(
                      key: const Key('ocr_endpoint_input'),
                      controller: _urlController,
                      enabled: !_saving,
                      keyboardType: TextInputType.url,
                      onChanged: (_) => _userTouched = true,
                      decoration: const InputDecoration(
                        labelText: 'OCR 接口地址',
                        hintText: 'https://ocr.example.com/v1/recognize',
                      ),
                    ),
                    TextField(
                      key: const Key('ocr_apikey_input'),
                      controller: _apiKeyController,
                      enabled: !_saving,
                      obscureText: true,
                      onChanged: (_) => _userTouched = true,
                      decoration: const InputDecoration(
                        label: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            'Bearer API Key（可选）',
                            maxLines: 1,
                            softWrap: false,
                          ),
                        ),
                      ),
                    ),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<OcrHttpPayloadFormat>(
                        key: const Key('ocr_payload_format_segment'),
                        showSelectedIcon: false,
                        segments: const [
                          ButtonSegment(
                            value: OcrHttpPayloadFormat.base64Json,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                'Base64 JSON',
                                maxLines: 1,
                                softWrap: false,
                              ),
                            ),
                          ),
                          ButtonSegment(
                            value: OcrHttpPayloadFormat.multipartForm,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text('表单文件', maxLines: 1, softWrap: false),
                            ),
                          ),
                        ],
                        selected: {_ocrPayloadFormat},
                        onSelectionChanged: _saving
                            ? null
                            : (s) => setState(() {
                                _userTouched = true;
                                _ocrPayloadFormat = s.first;
                              }),
                      ),
                    ),
                    TextField(
                      key: const Key('ocr_file_field_input'),
                      controller: _ocrFileFieldController,
                      enabled: !_saving,
                      onChanged: (_) => _userTouched = true,
                      decoration: const InputDecoration(
                        labelText: '图片字段名',
                        hintText: '可选，默认 image_base64（JSON）或 file（表单）',
                      ),
                    ),
                    TextField(
                      key: const Key('ocr_response_path_input'),
                      controller: _ocrResponsePathController,
                      enabled: !_saving,
                      onChanged: (_) => _userTouched = true,
                      decoration: const InputDecoration(
                        labelText: '响应文本路径',
                        hintText: '可选，例：data.text 或 results[].words',
                      ),
                    ),
                    TextField(
                      key: const Key('ocr_custom_headers_input'),
                      controller: _ocrHeadersController,
                      enabled: !_saving,
                      obscureText: _hideOcrHeaders,
                      maxLines: _hideOcrHeaders ? 1 : 2,
                      minLines: 1,
                      onChanged: (_) => _userTouched = true,
                      decoration: InputDecoration(
                        labelText: '自定义请求头',
                        hintText: '可选，每行一条 Header-Name: 值',
                        suffixIcon: IconButton(
                          key: const Key(
                            'ocr_custom_headers_visibility_toggle',
                          ),
                          tooltip: _hideOcrHeaders ? '显示请求头' : '隐藏请求头',
                          onPressed: _saving
                              ? null
                              : () => setState(
                                  () => _hideOcrHeaders = !_hideOcrHeaders,
                                ),
                          icon: Icon(
                            _hideOcrHeaders
                                ? Icons.visibility_off_outlined
                                : Icons.visibility_outlined,
                            size: 18,
                          ),
                        ),
                      ),
                    ),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TallySoftButton.icon(
                        key: const Key('ocr_test_endpoint_button'),
                        compact: true,
                        onPressed: _saving || _testingOcr
                            ? null
                            : _testOcrEndpoint,
                        icon: const Icon(Icons.network_check_rounded, size: 16),
                        label: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            _testingOcr ? '测试中…' : '测试接口',
                            maxLines: 1,
                            softWrap: false,
                          ),
                        ),
                      ),
                    ),
                    if (_ocrTestMessage != null)
                      _buildProbeResultBanner(
                        key: const Key('ocr_test_result_banner'),
                        success: _ocrTestSuccess,
                        message: _ocrTestMessage!,
                      ),
                  ],
                ],
              ),
            ],
          ),
          const SizedBox(height: 16),
          TallySettingsSection.cards(
            title: '语音识别引擎',
            cards: [
              TallyFormCard(
                spacing: 12,
                children: [
                  SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<SpeechEngineMode>(
                      key: const Key('speech_mode_segment'),
                      showSelectedIcon: false,
                      segments: const [
                        ButtonSegment(
                          value: SpeechEngineMode.nativeOffline,
                          label: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text('系统端侧离线', maxLines: 1, softWrap: false),
                          ),
                        ),
                        ButtonSegment(
                          value: SpeechEngineMode.customHttp,
                          label: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              '自定义语音接口',
                              maxLines: 1,
                              softWrap: false,
                            ),
                          ),
                        ),
                      ],
                      selected: {_speechMode},
                      onSelectionChanged: _saving
                          ? null
                          : (s) => setState(() {
                              _userTouched = true;
                              _speechMode = s.first;
                            }),
                    ),
                  ),
                  Text(
                    speechStatusHint,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  if (_speechMode == SpeechEngineMode.customHttp) ...[
                    TallyFormTile(
                      key: const Key('speech_preset_picker_button'),
                      title: '快速填入服务商预设',
                      trailing: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 136),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                matchedSpeechPreset?.name ?? '选择预设',
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontSize: 13,
                                  fontWeight: matchedSpeechPreset != null
                                      ? FontWeight.w500
                                      : FontWeight.w400,
                                  color: matchedSpeechPreset != null
                                      ? scheme.primary
                                      : scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                            const SizedBox(width: 2),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 20,
                              color: scheme.onSurfaceVariant,
                            ),
                          ],
                        ),
                      ),
                      onTap: _saving ? null : _pickSpeechPreset,
                    ),
                    TextField(
                      key: const Key('speech_endpoint_input'),
                      controller: _speechUrlController,
                      enabled: !_saving,
                      keyboardType: TextInputType.url,
                      onChanged: (_) => setState(() => _userTouched = true),
                      decoration: const InputDecoration(
                        labelText: '语音接口地址',
                        hintText: 'https://api.siliconflow.cn/v1',
                      ),
                    ),
                    TextField(
                      key: const Key('speech_model_input'),
                      controller: _speechModelController,
                      enabled: !_saving,
                      onChanged: (_) => setState(() => _userTouched = true),
                      decoration: const InputDecoration(
                        labelText: '语音模型名称',
                        hintText: 'FunAudioLLM/SenseVoiceSmall 或 whisper-1',
                      ),
                    ),
                    TextField(
                      key: const Key('speech_apikey_input'),
                      controller: _speechApiKeyController,
                      enabled: !_saving,
                      obscureText: true,
                      onChanged: (_) => _userTouched = true,
                      decoration: const InputDecoration(
                        labelText: 'API Key（可选）',
                        hintText: '本地 faster-whisper 服务可留空',
                      ),
                    ),
                    TextField(
                      key: const Key('speech_prompt_input'),
                      controller: _speechPromptController,
                      enabled: !_saving,
                      maxLength: maxSpeechPromptLength,
                      onChanged: (_) => _userTouched = true,
                      decoration: const InputDecoration(
                        labelText: '识别提示词',
                        hintText: '可选，常用账户名或方言词汇（最长 200 字）',
                      ),
                    ),
                    TextField(
                      key: const Key('speech_headers_input'),
                      controller: _speechHeadersController,
                      enabled: !_saving,
                      obscureText: _hideSpeechHeaders,
                      maxLines: _hideSpeechHeaders ? 1 : 2,
                      minLines: 1,
                      onChanged: (_) => _userTouched = true,
                      decoration: InputDecoration(
                        labelText: '自定义请求头',
                        hintText: '可选，每行一条 Header-Name: 值',
                        suffixIcon: IconButton(
                          key: const Key('speech_headers_visibility_toggle'),
                          tooltip: _hideSpeechHeaders ? '显示请求头' : '隐藏请求头',
                          onPressed: _saving
                              ? null
                              : () => setState(
                                  () =>
                                      _hideSpeechHeaders = !_hideSpeechHeaders,
                                ),
                          icon: Icon(
                            _hideSpeechHeaders
                                ? Icons.visibility_off_outlined
                                : Icons.visibility_outlined,
                            size: 18,
                          ),
                        ),
                      ),
                    ),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TallySoftButton.icon(
                        key: const Key('speech_test_connection_button'),
                        compact: true,
                        onPressed: _saving || _testingSpeech
                            ? null
                            : _testSpeechConnection,
                        icon: const Icon(Icons.network_check_rounded, size: 16),
                        label: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            _testingSpeech ? '测试中…' : '测试连接',
                            maxLines: 1,
                            softWrap: false,
                          ),
                        ),
                      ),
                    ),
                    if (_speechTestMessage != null)
                      _buildProbeResultBanner(
                        key: const Key('speech_test_result_banner'),
                        success: _speechTestSuccess,
                        message: _speechTestMessage!,
                      ),
                  ],
                ],
              ),
            ],
          ),
          const SizedBox(height: 16),
          TallySettingsSection.cards(
            title: 'AI 大模型智能解析',
            cards: [
              TallySettingsCard(
                children: [
                  TallySwitchRow(
                    switchKey: const Key('ocr_ai_enable_switch'),
                    title: '启用 AI 智能解析',
                    value: showAiFields,
                    enabled: !_saving && _mode != OcrModePreference.aiVision,
                    onChanged: (v) => setState(() {
                      _userTouched = true;
                      _aiEnabled = v;
                    }),
                  ),
                  if (showAiFields) ...[
                    TallySwitchRow(
                      switchKey: const Key('ocr_ai_vision_switch'),
                      title: '允许用于多模态图片直识',
                      value:
                          _aiUseForImages ||
                          _mode == OcrModePreference.aiVision,
                      enabled: !_saving && _mode != OcrModePreference.aiVision,
                      onChanged: (v) => setState(() {
                        _userTouched = true;
                        _aiUseForImages = v;
                      }),
                    ),
                    TallySwitchRow(
                      switchKey: const Key('ocr_ai_fallback_switch'),
                      title: '仅在离线规则置信度不足时调用',
                      value: _aiFallbackOnly,
                      enabled: !_saving,
                      onChanged: (v) => setState(() {
                        _userTouched = true;
                        _aiFallbackOnly = v;
                      }),
                    ),
                  ],
                ],
              ),
              if (showAiFields)
                TallyFormCard(
                  spacing: 12,
                  children: [
                    TallyFormTile(
                      key: const Key('ocr_ai_preset_picker_button'),
                      title: '快速填入服务商预设',
                      trailing: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 136),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                matchedAiPreset?.name ?? '选择预设',
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontSize: 13,
                                  fontWeight: matchedAiPreset != null
                                      ? FontWeight.w500
                                      : FontWeight.w400,
                                  color: matchedAiPreset != null
                                      ? scheme.primary
                                      : scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                            const SizedBox(width: 2),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 20,
                              color: scheme.onSurfaceVariant,
                            ),
                          ],
                        ),
                      ),
                      onTap: _saving ? null : _pickAiPreset,
                    ),
                    TallySelectField<AiApiProtocol>(
                      key: const Key('ocr_ai_protocol_select'),
                      label: '接口协议',
                      value: _aiProtocol,
                      options: [
                        for (final proto in AiApiProtocol.values)
                          TallySelectOption(value: proto, label: proto.label),
                      ],
                      onChanged: _saving
                          ? null
                          : (v) {
                              setState(() {
                                _userTouched = true;
                                _aiProtocol = v;
                              });
                            },
                    ),
                    TextField(
                      key: const Key('ocr_ai_baseurl_input'),
                      controller: _aiBaseUrlController,
                      enabled: !_saving,
                      keyboardType: TextInputType.url,
                      onChanged: (_) => setState(() => _userTouched = true),
                      decoration: InputDecoration(
                        labelText: 'Base URL 地址',
                        helperText: '按当前所选协议（${_aiProtocol.label}）自动补全请求路径',
                        helperMaxLines: 2,
                        hintText: 'https://api.deepseek.com/v1',
                      ),
                    ),
                    TextField(
                      key: const Key('ocr_ai_model_input'),
                      controller: _aiModelController,
                      enabled: !_saving,
                      onChanged: (_) => setState(() => _userTouched = true),
                      decoration: const InputDecoration(
                        labelText: '模型名称',
                        hintText: '例如：deepseek-chat、claude-3-5-haiku-latest',
                      ),
                    ),
                    TextField(
                      key: const Key('ocr_ai_apikey_input'),
                      controller: _aiApiKeyController,
                      enabled: !_saving,
                      obscureText: true,
                      onChanged: (_) => _userTouched = true,
                      decoration: const InputDecoration(
                        labelText: 'API Key（可选）',
                        helperText: '本地模型可留空',
                        helperMaxLines: 2,
                      ),
                    ),
                    TextField(
                      key: const Key('ocr_ai_custom_prompt_input'),
                      controller: _aiCustomPromptController,
                      enabled: !_saving,
                      maxLength: maxAiCustomPromptLength,
                      maxLines: 3,
                      minLines: 1,
                      onChanged: (_) => _userTouched = true,
                      decoration: const InputDecoration(
                        labelText: '记账偏好提示词',
                        hintText: '可选，例：咖啡归入零食饮料，默认优先选招行卡（最长 1000 字）',
                      ),
                    ),
                    TextField(
                      key: const Key('ocr_ai_headers_input'),
                      controller: _aiHeadersController,
                      enabled: !_saving,
                      obscureText: _hideAiHeaders,
                      maxLines: _hideAiHeaders ? 1 : 2,
                      minLines: 1,
                      onChanged: (_) => _userTouched = true,
                      decoration: InputDecoration(
                        labelText: '自定义请求头',
                        hintText: '可选，每行一条 Header-Name: 值',
                        suffixIcon: IconButton(
                          key: const Key('ocr_ai_headers_visibility_toggle'),
                          tooltip: _hideAiHeaders ? '显示请求头' : '隐藏请求头',
                          onPressed: _saving
                              ? null
                              : () => setState(
                                  () => _hideAiHeaders = !_hideAiHeaders,
                                ),
                          icon: Icon(
                            _hideAiHeaders
                                ? Icons.visibility_off_outlined
                                : Icons.visibility_outlined,
                            size: 18,
                          ),
                        ),
                      ),
                    ),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TallySoftButton.icon(
                        key: const Key('ocr_ai_test_connection_button'),
                        compact: true,
                        onPressed: _saving || _testingAi
                            ? null
                            : _testAiConnection,
                        icon: const Icon(Icons.network_check_rounded, size: 16),
                        label: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            _testingAi ? '测试中…' : '测试连接',
                            maxLines: 1,
                            softWrap: false,
                          ),
                        ),
                      ),
                    ),
                    if (_aiTestMessage != null)
                      _buildProbeResultBanner(
                        key: const Key('ocr_ai_test_result_banner'),
                        success: _aiTestSuccess,
                        message: _aiTestMessage!,
                      ),
                  ],
                ),
            ],
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Container(
              key: const Key('ocr_config_error_banner'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: scheme.errorContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                _error!,
                style: TextStyle(color: scheme.onErrorContainer),
              ),
            ),
          ],
          if (!isDesktop) ...[
            const SizedBox(height: 16),
            TallyFormCard(children: [actionButtons]),
          ],
        ],
      ),
    );

    return PopScope(
      canPop: !_saving,
      child: DesktopModalEscapeScope(
        enabled: isPopupModal,
        child: Scaffold(
          key: const Key('ocr_config_dialog'),
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: const FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text('智能识别引擎设置'),
            ),
            actions: buildModalAppBarActions(context, isModal: isPopupModal),
          ),
          bottomNavigationBar: isDesktop
              ? SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 14),
                    child: Center(
                      heightFactor: 1,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 640),
                        child: actionButtons,
                      ),
                    ),
                  ),
                )
              : null,
          body: Column(
            children: [
              if (_saving)
                const LinearProgressIndicator(key: Key('ocr_config_busy')),
              Expanded(
                child: isDesktop
                    ? Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 680),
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
