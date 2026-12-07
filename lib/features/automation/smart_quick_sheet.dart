import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show Uint8List, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/automation/url_scheme_service.dart'
    show matchCategoryByRef, matchFundingAssetByHint;
import '../../data/db/database.dart';
import '../../data/ledger/ledger_service.dart';
import '../../domain/ledger/record_extra.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart'
    show RateTable, normalizeCurrency;
import '../../domain/rules/auto_map_rules.dart';
import '../../domain/rules/category_lexicon_rules.dart';
import '../../domain/rules/currency_rates.dart'
    show baseCurrency, billSnapshot, transferSnapshot;
import '../../domain/rules/ocr_bill_rules.dart';
import '../../domain/rules/record_keypad_calc.dart' show maxKeypadAmountMinor;
import '../../domain/rules/smart_bill_nlp_rules.dart';
import '../../domain/rules/url_scheme_rules.dart' show parseUrlMoney;
import '../../platform/auto_bill_bridge.dart';
import '../../platform/speech_bridge.dart' show MethodChannelSpeechBridge;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../receipt/receipt_diy_providers.dart';
import 'automation_providers.dart';
import 'ocr_ai_settings_page.dart';
import 'voice_record_sheet.dart';

/// Typed in-place prefill payload returned to `RecordEditorPage`.
final class SmartQuickPrefillResult {
  const SmartQuickPrefillResult({
    required this.type,
    required this.money,
    this.discount,
    this.sourceCurrency,
    this.categoryId,
    this.assetId,
    this.toAssetId,
    required this.remark,
    required this.recordTimeMs,
  });

  final int type;
  final Money money;
  final Money? discount;
  final String? sourceCurrency;
  final int? categoryId;
  final int? assetId;
  final int? toAssetId;
  final String remark;
  final int recordTimeMs;
}

/// Opens the Smart Quick recognition UI as a centered [Dialog] on desktop or
/// a rounded modal bottom sheet on mobile, returning a [SmartQuickPrefillResult]
/// to populate `RecordEditorPage` in-place.
Future<SmartQuickPrefillResult?> showSmartQuickPrefillDialogOrSheet(
  BuildContext context,
) {
  if (DesktopAdaptive.useCenteredModalDialog(context)) {
    return showDialog<SmartQuickPrefillResult>(
      context: context,
      useRootNavigator: true,
      builder: (dialogCtx) {
        final scheme = Theme.of(dialogCtx).colorScheme;
        return Dialog(
          key: const Key('smart_quick_dialog'),
          backgroundColor: scheme.surface,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 540, maxHeight: 720),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 10, 10),
                  child: Row(
                    children: [
                      Icon(
                        Icons.auto_awesome_outlined,
                        size: 20,
                        color: scheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '智能识账速填',
                          style: Theme.of(dialogCtx).textTheme.titleMedium
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      CloseButton(
                        onPressed: () => Navigator.of(dialogCtx).pop(),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 4),
                Flexible(
                  child: SmartQuickContent(
                    prefillMode: true,
                    embeddedInSheet: true,
                    onPrefilled: (res) => Navigator.of(dialogCtx).pop(res),
                    onStandaloneDone: () => Navigator.of(dialogCtx).pop(),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  return showModalBottomSheet<SmartQuickPrefillResult>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    elevation: 0,
    backgroundColor: Theme.of(context).colorScheme.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    sheetAnimationStyle: AnimationStyle.noAnimation,
    builder: (sheetCtx) {
      final viewInsets = MediaQuery.viewInsetsOf(sheetCtx);
      final maxHeight =
          (MediaQuery.sizeOf(sheetCtx).height - viewInsets.bottom - 72.0).clamp(
            260.0,
            680.0,
          );
      return Padding(
        key: const Key('smart_quick_sheet'),
        padding: EdgeInsets.only(bottom: viewInsets.bottom),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
                child: Row(
                  children: [
                    Icon(
                      Icons.auto_awesome_outlined,
                      size: 20,
                      color: Theme.of(sheetCtx).colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '智能识账速填',
                        style: Theme.of(sheetCtx).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 4),
              Flexible(
                child: SmartQuickContent(
                  prefillMode: true,
                  embeddedInSheet: true,
                  onPrefilled: (res) => Navigator.of(sheetCtx).pop(res),
                  onStandaloneDone: () => Navigator.of(sheetCtx).pop(),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// Standalone page mounted at `/automation/smart-bill` for shortcuts, quick
/// tiles, `ACTION_PROCESS_TEXT`, system shares, and `tallyisle://smartbill`.
class SmartQuickBillPage extends ConsumerWidget {
  const SmartQuickBillPage({
    super.key,
    this.initialText,
    this.readClipboardOnOpen = false,
    this.sourceApp,
  });

  final String? initialText;
  final bool readClipboardOnOpen;
  final String? sourceApp;

  void _closeOrGoHome(BuildContext context) {
    final router = GoRouter.maybeOf(context);
    if (router != null) {
      if (context.canPop()) {
        context.pop();
      } else {
        context.go('/');
      }
      return;
    }
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);
    final body = SmartQuickContent(
      prefillMode: false,
      initialText: initialText,
      readClipboardOnOpen: readClipboardOnOpen,
      sourceApp: sourceApp,
      consumeSharedQueue: true,
      onStandaloneDone: () => _closeOrGoHome(context),
    );
    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        key: const Key('smart_quick_bill_page'),
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('智能识账'),
          actions: buildModalAppBarActions(
            context,
            isModal: isPopupModal,
            actions: [
              IconButton(
                key: const Key('smart_quick_ocr_settings_button'),
                tooltip: '智能识别引擎设置',
                icon: const Icon(Icons.tune_rounded),
                onPressed: () {
                  unawaited(
                    pushDesktopModalOrMaterialRoute<bool>(
                      context,
                      maxWidth: 560,
                      maxHeight: 720,
                      child: const OcrAiSettingsPage(),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
        body: isDesktop
            ? Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 640),
                  child: body,
                ),
              )
            : body,
      ),
    );
  }
}

final class _SingleReviewDraft {
  const _SingleReviewDraft({
    required this.type,
    required this.money,
    this.discount,
    this.sourceCurrency,
    required this.recordTimeMs,
    this.categoryId,
    this.assetId,
    this.toAssetId,
    required this.remark,
    required this.merchantKeyword,
    required this.sourceLabel,
  });

  final int type;
  final Money money;
  final Money? discount;
  final String? sourceCurrency;
  final int recordTimeMs;
  final int? categoryId;
  final int? assetId;
  final int? toAssetId;
  final String remark;
  final String merchantKeyword;
  final String sourceLabel;
}

/// Reusable Smart Bill recognition content shared across `AutoBillPage` Tab 0,
/// [SmartQuickBillPage], and [showSmartQuickPrefillDialogOrSheet].
class SmartQuickContent extends ConsumerStatefulWidget {
  const SmartQuickContent({
    super.key,
    this.prefillMode = false,
    this.embeddedInSheet = false,
    this.initialText,
    this.readClipboardOnOpen = false,
    this.sourceApp,
    this.consumeSharedQueue = false,
    this.header,
    this.onPrefilled,
    this.onStandaloneDone,
  });

  final bool prefillMode;
  final bool embeddedInSheet;
  final String? initialText;
  final bool readClipboardOnOpen;
  final String? sourceApp;
  final bool consumeSharedQueue;
  final Widget? header;
  final ValueChanged<SmartQuickPrefillResult>? onPrefilled;
  final VoidCallback? onStandaloneDone;

  @override
  ConsumerState<SmartQuickContent> createState() => _SmartQuickContentState();
}

class _SmartQuickContentState extends ConsumerState<SmartQuickContent> {
  final TextEditingController _textController = TextEditingController();
  final TextEditingController _amountController = TextEditingController();
  final TextEditingController _discountController = TextEditingController();
  final TextEditingController _remarkController = TextEditingController();
  final CommandIds _commandIds = CommandIds();
  int _nonce = 0;

  bool _parsing = false;
  bool _submitting = false;
  String? _error;
  String? _infoMessage;

  // Single-candidate state
  bool _hasSingleCandidate = false;
  int _singleType = RecordType.expense;
  int? _singleCategoryId;
  int? _singleAssetId;
  int? _singleToAssetId;
  String? _singleSourceCurrency;
  int _singleTimeMs = 0;
  String _merchantKeyword = '';
  String _sourceLabel = '';
  bool _learnRule = false;

  // Multi-candidate state
  List<OcrBillCandidate> _multiCandidates = const [];
  int? _defaultBatchAssetId;

  @override
  void initState() {
    super.initState();
    _singleTimeMs = DateTime.now().millisecondsSinceEpoch;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_bootstrapInitialInput());
    });
  }

  @override
  void dispose() {
    _textController.dispose();
    _amountController.dispose();
    _discountController.dispose();
    _remarkController.dispose();
    super.dispose();
  }

  Future<void> _bootstrapInitialInput() async {
    if (widget.consumeSharedQueue) {
      final shared = ref.read(pendingSharedPayloadProvider.notifier).consume();
      if (shared != null) {
        await _processSharedPayload(shared);
        return;
      }
    }
    final initial = widget.initialText?.trim();
    if (initial != null && initial.isNotEmpty) {
      _textController.text = initial;
      await _parseInputText(sourceOverride: widget.sourceApp);
      return;
    }
    // Privacy rule: ONLY read clipboard when explicitly requested (`clipboard=1`).
    if (widget.readClipboardOnOpen) {
      await _pasteFromClipboardAndParse();
    }
  }

  Future<void> _processSharedPayload(AutoBillSharedPayload payload) async {
    switch (payload.kind) {
      case AutoBillSharedPayloadKind.text:
        final text = payload.text?.trim() ?? '';
        if (text.isNotEmpty) {
          _textController.text = text;
          await _parseInputText(sourceOverride: payload.source);
        }
      case AutoBillSharedPayloadKind.image:
        if (payload.imagePaths.isNotEmpty) {
          await _recognizeSharedImageFiles(payload.imagePaths);
        }
      case AutoBillSharedPayloadKind.shortcut:
        break;
    }
  }

  Future<void> _pasteFromClipboardAndParse() async {
    if (_parsing || _submitting) return;
    setState(() {
      _error = null;
      _infoMessage = null;
    });
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!mounted) return;
      final text = data?.text?.trim() ?? '';
      if (text.isEmpty) {
        setState(() => _error = '剪贴板中暂无可识别的文本内容');
        return;
      }
      _textController.text = text;
      await _parseInputText(sourceOverride: widget.sourceApp);
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    }
  }

  Future<void> _openVoiceInput() async {
    if (_parsing || _submitting) return;
    final saved = await showVoiceRecordSheet(
      context,
      ref,
      widget.prefillMode ? widget.onPrefilled : null,
    );
    if (saved == true && !widget.prefillMode && mounted) {
      widget.onStandaloneDone?.call();
    }
  }

  Future<void> _pickAndRecognizeImage() async {
    if (_parsing || _submitting) return;
    setState(() {
      _parsing = true;
      _error = null;
      _infoMessage = null;
    });
    try {
      final ocrService = await ref.read(ocrServiceProvider.future);
      final provider = await ocrService.getProvider();
      if (!provider.isConfigured) {
        await provider.recognizeImage(Uint8List(0));
      }
      final fileAccess = ref.read(ocrFileAccessProvider);
      final selected = await fileAccess.pickBytes(
        allowedExtensions: const ['png', 'jpg', 'jpeg', 'webp', 'heic', 'heif'],
      );
      await _runImageBytesOcr([(selected.name, selected.bytes)]);
    } on Failure catch (f) {
      if (!mounted) return;
      if (f.code == FailureCode.cancelled) return;
      setState(() => _error = f.message);
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _parsing = false);
    }
  }

  Future<void> _recognizeSharedImageFiles(List<String> paths) async {
    if (kIsWeb || paths.isEmpty) return;
    setState(() {
      _parsing = true;
      _error = null;
      _infoMessage = null;
    });
    try {
      final files = <(String, Uint8List)>[];
      for (final path in paths) {
        final f = File(path);
        if (await f.exists()) {
          final bytes = await f.readAsBytes();
          if (bytes.isNotEmpty) {
            files.add((f.uri.pathSegments.lastOrNull ?? 'shared.png', bytes));
          }
        }
      }
      if (files.isEmpty) {
        throw const Failure(FailureCode.validation, '未能读取分享的账单图片，请重新选择图片识别');
      }
      await _runImageBytesOcr(files);
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _parsing = false);
    }
  }

  Future<void> _runImageBytesOcr(List<(String, Uint8List)> images) async {
    final ocrService = await ref.read(ocrServiceProvider.future);
    final provider = await ocrService.getProvider();
    final providerBadge = switch (provider.id) {
      'ai_vision' => 'AI 识图',
      'configurable_http' => 'HTTP 识图',
      _ => '离线识图',
    };
    final providerVerb = switch (provider.id) {
      'ai_vision' => 'AI 识别',
      'configurable_http' => '接口识别',
      _ => '离线识别',
    };
    final bookId = ref.read(currentBookIdProvider).value;
    final combinedTexts = <String>[];
    final allCandidates = <OcrBillCandidate>[];

    for (final (name, bytes) in images) {
      final (recognizedText, parsed) = await ocrService
          .recognizeImageToCandidates(bytes, fileName: name, bookId: bookId);
      if (recognizedText.trim().isNotEmpty) {
        combinedTexts.add(recognizedText.trim());
      }
      for (final c in parsed) {
        allCandidates.add(
          OcrBillCandidate(
            index: allCandidates.length,
            type: c.type,
            money: c.money,
            discount: c.discount,
            sourceCurrency: c.sourceCurrency,
            recordTimeMs: c.recordTimeMs,
            merchant: c.merchant,
            remark: c.remark,
            categoryHint: c.categoryHint,
            accountHint: c.accountHint,
            categoryId: c.categoryId,
            assetId: c.assetId,
            selected: c.selected,
          ),
        );
      }
    }

    final fullText = combinedTexts.join('\n');
    if (mounted) {
      _textController.text = fullText;
    }

    if (allCandidates.length >= 2) {
      if (!mounted) return;
      setState(() {
        _hasSingleCandidate = false;
        _multiCandidates = allCandidates;
        _infoMessage = '已$providerVerb图片，共提取 ${allCandidates.length} 笔账单';
      });
      return;
    }

    if (allCandidates.length == 1) {
      final single = allCandidates.single;
      _applySingleDraft(
        _SingleReviewDraft(
          type: single.type,
          money: single.money,
          discount: single.discount,
          sourceCurrency: single.sourceCurrency,
          recordTimeMs: single.recordTimeMs,
          categoryId: single.categoryId,
          assetId: single.assetId,
          remark: single.remark,
          merchantKeyword: single.merchant.trim(),
          sourceLabel: providerBadge,
        ),
        info: '已从图片$providerVerb出 1 笔账单，请核对后确认',
      );
      return;
    }

    // Fallback: try colloquial/payment single-bill parser on extracted OCR text
    // without re-triggering `parseTextToCandidates` / duplicate LLM requests.
    if (fullText.trim().isNotEmpty) {
      await _parseInputText(
        sourceOverride: providerBadge,
        fromOcrFallback: true,
      );
      return;
    }

    if (!mounted) return;
    setState(() {
      _error = '已提取图片文字，但未识别出有效金额，请在文本框微调后点击识别';
    });
  }

  void _applySingleDraft(_SingleReviewDraft draft, {String? info}) {
    if (!mounted) return;
    final cleanKeyword = draft.merchantKeyword.trim();
    setState(() {
      _multiCandidates = const [];
      _hasSingleCandidate = true;
      _singleType = draft.type;
      _singleCategoryId = draft.categoryId;
      _singleAssetId = draft.assetId;
      _singleToAssetId = draft.toAssetId;
      _singleSourceCurrency = draft.sourceCurrency;
      _singleTimeMs = draft.recordTimeMs;
      _merchantKeyword = cleanKeyword;
      _sourceLabel = draft.sourceLabel;
      _learnRule = false;
      _amountController.text = draft.money.decimal;
      _discountController.text =
          draft.discount != null && !draft.discount!.isZero
          ? draft.discount!.decimal
          : '';
      _remarkController.text = draft.remark;
      _infoMessage = info;
      _error = null;
    });
  }

  Future<void> _parseInputText({
    String? sourceOverride,
    bool fromOcrFallback = false,
  }) async {
    final raw = _textController.text.trim();
    if (raw.isEmpty) {
      setState(() {
        _error = '请输入一句记账口语（如“早饭买煎饼微信花了9块5”）或粘贴支付通知';
        _infoMessage = null;
      });
      return;
    }
    setState(() {
      _parsing = true;
      _error = null;
      _infoMessage = null;
    });
    try {
      final db = await ref.read(databaseProvider.future);
      final ocrService = await ref.read(ocrServiceProvider.future);
      final autoService = await ref.read(autoBillServiceProvider.future);
      final bookId = ref.read(currentBookIdProvider).value ?? 1;
      final nowMs = db.nowMs();

      // 1. Multi-line ledger screenshot or multi-item note -> checklist mode
      if (!fromOcrFallback && raw.contains('\n')) {
        final multi = await ocrService.parseTextToCandidates(
          raw,
          bookId: bookId,
        );
        if (multi.length >= 2) {
          if (!mounted) return;
          setState(() {
            _hasSingleCandidate = false;
            _multiCandidates = multi;
            _infoMessage = '已识别出 ${multi.length} 笔待核对账单';
          });
          return;
        }
      }

      final categories =
          ref.read(categoriesProvider(bookId)).value ??
          await (db.select(
            db.recordCategories,
          )..where((t) => t.accountBookId.equals(bookId))).get();
      final allAssets =
          ref.read(assetsProvider).value ?? await db.select(db.assets).get();
      final links =
          ref.read(assetBooksProvider).value ??
          await db.select(db.assetBooks).get();
      final bankCards = await db.select(db.bankCards).get();
      final rules = await autoService.listRules();
      final customRegexRules = await autoService.getCustomRegexRules();

      final visibleCategories = filterVisibleCategories(categories);
      final activeCategoryNames = [for (final c in visibleCategories) c.name];
      final boundBooks = <int, Set<int>>{};
      for (final l in links) {
        boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
      }
      final fundingAssets = [
        for (final a in allAssets)
          if (a.type != AssetType.debt &&
              a.status == AssetStatus.active &&
              (boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId)))
            a,
      ];
      final assetNames = [for (final a in fundingAssets) a.name];

      // 2. Payment notification / SMS parser
      final settings = await autoService.getSettings();
      final excludedKeywords = normalizeAutoBillExcludedKeywords(
        settings.excludedKeywords,
      );
      if (matchesAutoBillExcludedKeywords(raw, excludedKeywords)) {
        if (!mounted) return;
        setState(() {
          _error = '当前文本命中排除词规则，已跳过识别';
        });
        return;
      }
      final payment = parsePaymentText(
        raw,
        packageOrApp: sourceOverride ?? widget.sourceApp,
        fallbackNowMs: nowMs,
        strictness: settings.captureStrictness,
        excludedKeywords: excludedKeywords,
        customRegexRules: customRegexRules,
      );
      if (payment != null) {
        final draft = _enrichParsedSingle(
          recordType: payment.recordType,
          money: payment.money,
          discount: payment.discount,
          recordTimeMs: payment.recordTimeMs,
          merchant: payment.merchant,
          accountHint1: payment.accountHint1,
          accountHint2: payment.accountHint2,
          categoryHint: payment.categoryHint,
          cardTail: payment.cardTail,
          explicitCurrency: payment.explicitCurrency,
          isPaymentParse: true,
          sourceApp: payment.sourceApp,
          rawText: raw,
          bookId: bookId,
          rules: rules,
          categories: categories,
          fundingAssets: fundingAssets,
          links: links,
          bankCards: bankCards,
        );
        _applySingleDraft(draft, info: '已识别支付文本（${draft.sourceLabel}）');
        return;
      }

      if (isExplicitlyRejectedPaymentNoise(
        raw,
        strictness: settings.captureStrictness,
      )) {
        if (!mounted) return;
        setState(() {
          _error = '检测到验证码、未完成交易或周期汇总通知，已拦截入账';
        });
        return;
      }

      // 3. Pure-offline colloquial Chinese NLP
      var nlp = parseNaturalLanguageBill(
        raw,
        nowMs: nowMs,
        categoryNames: activeCategoryNames,
        assetNames: assetNames,
      );

      // 4. Optional user-configured AI parser when enabled
      final aiConfig = await autoService.getAiParserConfig();
      if (!fromOcrFallback &&
          aiConfig.isConfigured &&
          (!aiConfig.fallbackOnly ||
              nlp == null ||
              nlp.confidence == SmartBillConfidence.low)) {
        try {
          final aiClient = ref.read(aiBillParserClientProvider);
          final aiBills = await aiClient.parseText(
            raw,
            config: aiConfig,
            nowMs: nowMs,
            categoryNames: activeCategoryNames,
            assetNames: assetNames,
          );
          if (aiBills.length >= 2) {
            final multi = <OcrBillCandidate>[];
            for (var i = 0; i < aiBills.length; i++) {
              final b = aiBills[i];
              final enriched = _enrichParsedSingle(
                recordType: b.recordType,
                money: b.money,
                discount: b.discount,
                recordTimeMs: b.recordTimeMs,
                merchant: b.remark,
                accountHint1: b.assetHint,
                accountHint2: b.toAssetHint,
                categoryHint: b.categoryHint,
                sourceApp: 'AI 智能解析',
                rawText: raw,
                bookId: bookId,
                rules: rules,
                categories: categories,
                fundingAssets: fundingAssets,
                links: links,
                bankCards: bankCards,
              );
              multi.add(
                OcrBillCandidate(
                  index: i,
                  type: enriched.type == RecordType.transfer
                      ? RecordType.expense
                      : enriched.type,
                  money: enriched.money,
                  discount: enriched.discount,
                  sourceCurrency: enriched.sourceCurrency,
                  recordTimeMs: enriched.recordTimeMs,
                  merchant: enriched.merchantKeyword.isEmpty
                      ? 'AI 识账'
                      : enriched.merchantKeyword,
                  remark: enriched.remark,
                  categoryId: enriched.categoryId,
                  assetId: enriched.assetId,
                ),
              );
            }
            if (!mounted) return;
            setState(() {
              _hasSingleCandidate = false;
              _multiCandidates = multi;
              _infoMessage = 'AI 已识别出 ${multi.length} 笔待核对账单';
            });
            return;
          }
          if (aiBills.length == 1) {
            nlp = aiBills.single;
          }
        } on Failure {
          // Gracefully fall back to offline NLP result if AI fails.
        }
      }

      if (nlp != null) {
        final draft = _enrichParsedSingle(
          recordType: nlp.recordType,
          money: nlp.money,
          discount: nlp.discount,
          recordTimeMs: nlp.recordTimeMs,
          merchant: nlp.remark,
          accountHint1: nlp.assetHint,
          accountHint2: nlp.toAssetHint,
          categoryHint: nlp.categoryHint,
          sourceApp: nlp.source == 'ai' ? 'AI 智能解析' : '口语离线识账',
          rawText: raw,
          bookId: bookId,
          rules: rules,
          categories: categories,
          fundingAssets: fundingAssets,
          links: links,
          bankCards: bankCards,
        );
        _applySingleDraft(draft, info: '已识别（${draft.sourceLabel}），请核对后确认');
        return;
      }

      // 5. Final fallback: single receipt line via OCR candidate parser
      final ocrSingle = await ocrService.parseTextToCandidates(
        raw,
        bookId: bookId,
      );
      if (ocrSingle.isNotEmpty) {
        if (ocrSingle.length >= 2) {
          if (!mounted) return;
          setState(() {
            _hasSingleCandidate = false;
            _multiCandidates = ocrSingle;
            _infoMessage = '已识别出 ${ocrSingle.length} 笔待核对账单';
          });
          return;
        }
        final single = ocrSingle.single;
        _applySingleDraft(
          _SingleReviewDraft(
            type: single.type,
            money: single.money,
            discount: single.discount,
            sourceCurrency: single.sourceCurrency,
            recordTimeMs: single.recordTimeMs,
            categoryId: single.categoryId,
            assetId: single.assetId,
            remark: single.remark,
            merchantKeyword: single.merchant,
            sourceLabel: '账单文本解析',
          ),
        );
        return;
      }

      if (!mounted) return;
      setState(() {
        _error = '未能从内容中提取有效金额，请包含数字或中文金额（如“早饭9块5”或“消费 18.50 元”）';
      });
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _parsing = false);
    }
  }

  _SingleReviewDraft _enrichParsedSingle({
    required int recordType,
    required Money money,
    required Money? discount,
    required int recordTimeMs,
    required String merchant,
    required String? accountHint1,
    required String? accountHint2,
    required String? categoryHint,
    String? cardTail,
    String? explicitCurrency,
    bool isPaymentParse = false,
    required String sourceApp,
    required String rawText,
    required int bookId,
    required List<AutoMapRule> rules,
    required List<RecordCategory> categories,
    required List<Asset> fundingAssets,
    required List<AssetBook> links,
    required List<BankCard> bankCards,
  }) {
    final matched = matchAutoMapRules(rules, [
      merchant,
      ?accountHint1,
      ?accountHint2,
      ?categoryHint,
      sourceApp,
      rawText,
    ]);
    final effectiveType = matched.recordType ?? recordType;
    final wantCatType = effectiveType == RecordType.income
        ? RecordType.income
        : RecordType.expense;
    final dirCats = filterVisibleCategories(categories, type: wantCatType);

    int? resolvedCatId;
    if (effectiveType != RecordType.transfer) {
      if (matched.categoryId != null) {
        resolvedCatId = dirCats
            .where((c) => c.id == matched.categoryId)
            .firstOrNull
            ?.id;
      }
      if (resolvedCatId == null) {
        final byHint = categoryHint != null
            ? matchCategoryByRef(dirCats, categoryHint, includeHidden: false)
            : null;
        if (!isPaymentParse && byHint != null && byHint.parentCatId > 0) {
          resolvedCatId = byHint.id;
        } else {
          final lexiconId = matchVisibleCategoryFromLexicon<RecordCategory>(
            '$merchant\n$rawText',
            categories,
            recordTimeMs: recordTimeMs,
            recordType: wantCatType,
            idOf: (c) => c.id,
            nameOf: (c) => c.name,
            parentIdOf: (c) => c.parentCatId,
            typeOf: (c) => c.type,
            isHideOf: (c) => c.isHide,
          );
          final lexCat = lexiconId == null
              ? null
              : dirCats.where((c) => c.id == lexiconId).firstOrNull;
          if (!isPaymentParse &&
              byHint != null &&
              (lexCat == null || lexCat.parentCatId <= 0) &&
              rawText.contains(byHint.name)) {
            resolvedCatId = byHint.id;
          } else {
            resolvedCatId = lexiconId ?? byHint?.id;
          }
        }
      }
      resolvedCatId ??= dirCats.firstOrNull?.id;
    }

    int? resolvedAssetId;
    if (matched.assetId != null) {
      resolvedAssetId = fundingAssets
          .where((a) => a.id == matched.assetId)
          .firstOrNull
          ?.id;
    }
    resolvedAssetId ??= _matchAssetByHintOrTail(
      assets: fundingAssets,
      links: links,
      bankCards: bankCards,
      bookId: bookId,
      rawHint: accountHint1 ?? sourceApp,
      cardTail: cardTail,
      rawText: rawText,
      sourceApp: sourceApp,
    )?.id;

    int? resolvedToAssetId;
    if (effectiveType == RecordType.transfer) {
      if (matched.toAssetId != null) {
        resolvedToAssetId = fundingAssets
            .where((a) => a.id == matched.toAssetId)
            .firstOrNull
            ?.id;
      }
      resolvedToAssetId ??= _matchAssetByHintOrTail(
        assets: fundingAssets,
        links: links,
        bankCards: bankCards,
        bookId: bookId,
        rawHint: accountHint2,
      )?.id;
    }

    final cleanMerchant = merchant.trim();
    final effectiveRemark =
        (matched.remark != null && matched.remark!.trim().isNotEmpty
                ? matched.remark!.trim()
                : cleanMerchant)
            .trim();

    return _SingleReviewDraft(
      type: effectiveType,
      money: money,
      discount: discount,
      sourceCurrency:
          explicitCurrency ?? detectExplicitPaymentCurrency(rawText),
      recordTimeMs: recordTimeMs,
      categoryId: resolvedCatId,
      assetId: resolvedAssetId,
      toAssetId: resolvedToAssetId,
      remark: effectiveRemark,
      merchantKeyword: cleanMerchant.isNotEmpty
          ? cleanMerchant
          : effectiveRemark,
      sourceLabel: friendlyAutoBillAppName(sourceApp),
    );
  }

  Asset? _matchAssetByHintOrTail({
    required List<Asset> assets,
    required List<AssetBook> links,
    required List<BankCard> bankCards,
    required int bookId,
    required String? rawHint,
    String? cardTail,
    String? rawText,
    String? sourceApp,
  }) {
    final direct = matchFundingAssetByHint(
      assets: assets,
      links: links,
      bookId: bookId,
      rawHint: rawHint,
    );
    if (direct != null) return direct;
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    final tailId = matchBankCardOrAssetByTail(
      cardTail: cardTail,
      rawHint: rawHint,
      rawText: rawText,
      sourceApp: sourceApp,
      bankCards: [
        for (final c in bankCards)
          BankCardTailCandidate(
            id: c.id,
            cardType: c.cardType,
            cardName: c.cardName,
            cardNo: c.cardNo,
            cardAssetId: c.cardAssetId,
            remark: c.remark,
          ),
      ],
      assets: [
        for (final a in assets)
          AssetTailCandidate(
            id: a.id,
            name: a.name,
            type: a.type,
            status: a.status,
            visibleInBook:
                boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId),
          ),
      ],
    );
    if (tailId == null) return null;
    return assets.where((a) => a.id == tailId).firstOrNull;
  }

  Future<void> _pickDateTime() async {
    final current = DateTime.fromMillisecondsSinceEpoch(_singleTimeMs);
    final date = await showDatePicker(
      context: context,
      initialDate: current,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (date == null || !mounted) return;
    final tod = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(current),
    );
    if (!mounted) return;
    final next = DateTime(
      date.year,
      date.month,
      date.day,
      tod?.hour ?? current.hour,
      tod?.minute ?? current.minute,
    );
    setState(() => _singleTimeMs = next.millisecondsSinceEpoch);
  }

  Future<void> _maybePersistLearnedRule({
    required int bookId,
    required int type,
    required int? categoryId,
    required int? assetId,
    required int? toAssetId,
    required String keyword,
  }) async {
    if (!_learnRule) return;
    final cleanKey = keyword.trim();
    if (cleanKey.isEmpty ||
        cleanKey.length > 100 ||
        !isAutoMapRuleKey(cleanKey)) {
      return;
    }
    final info = AutoMapInfo(
      recordType: type,
      mapCategoryId: type == RecordType.transfer ? null : categoryId,
      mapAssetId: assetId,
      toAssetId: type == RecordType.transfer ? toAssetId : null,
      bookId: bookId,
    );
    if (!info.hasAnyMapping) return;
    try {
      final autoService = await ref.read(autoBillServiceProvider.future);
      final rules = await autoService.listRules();
      final existing = rules
          .where((r) => r.key.trim().toLowerCase() == cleanKey.toLowerCase())
          .firstOrNull;
      final merged = existing == null
          ? info
          : AutoMapInfo(
              raw: existing.info.raw,
              recordType: info.recordType ?? existing.info.recordType,
              mapCategoryId: info.mapCategoryId ?? existing.info.mapCategoryId,
              mapAssetId: info.mapAssetId ?? existing.info.mapAssetId,
              toAssetId: info.toAssetId ?? existing.info.toAssetId,
              bookId: info.bookId ?? existing.info.bookId,
              remark: existing.info.remark,
              allowAutoConfirm: existing.info.allowAutoConfirm,
            );
      await autoService.saveRule(
        commandId: _commandIds.forPayload([
          'smart-quick-learn',
          _nonce++,
          existing?.id,
          cleanKey,
          merged.encode(),
        ]),
        id: existing?.id,
        key: cleanKey,
        info: merged,
      );
      unawaited(autoService.syncNativeConfig());
    } catch (_) {
      // Learning a convenience rule is non-blocking.
    }
  }

  Future<void> _confirmSingle(
    List<RecordCategory> categories,
    List<Asset> assets,
    int bookId,
  ) async {
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final grossMoney = parseUrlMoney(
        _amountController.text,
        fieldLabel: '金额',
      );
      Money? discount;
      final discRaw = _discountController.text.trim();
      if (discRaw.isNotEmpty) {
        final parsedDisc = parseUrlMoney(
          discRaw,
          fieldLabel: '优惠金额',
          allowZero: true,
        );
        if (parsedDisc.units > grossMoney.units) {
          throw const Failure(FailureCode.validation, '优惠金额不能大于账单金额');
        }
        if (!parsedDisc.isZero) discount = parsedDisc;
      }

      final wantCatType = _singleType == RecordType.income
          ? RecordType.income
          : RecordType.expense;
      final dirCats = filterVisibleCategories(categories, type: wantCatType);
      final validCatId = _singleType == RecordType.transfer
          ? null
          : (dirCats.any((c) => c.id == _singleCategoryId)
                ? _singleCategoryId
                : dirCats.firstOrNull?.id);
      final validAssetId = assets.any((a) => a.id == _singleAssetId)
          ? _singleAssetId
          : null;
      final validToAssetId = assets.any((a) => a.id == _singleToAssetId)
          ? _singleToAssetId
          : null;

      if (_singleType == RecordType.transfer) {
        if (validAssetId == null || validToAssetId == null) {
          throw const Failure(FailureCode.validation, '转账必须同时选择转出账户与转入账户');
        }
        if (validAssetId == validToAssetId) {
          throw const Failure(FailureCode.validation, '转出账户和转入账户不能相同');
        }
      } else if (validCatId == null) {
        throw const Failure(FailureCode.validation, '请选择账单分类');
      }

      final cleanRemark = _remarkController.text.trim();
      final learnKeyword = _merchantKeyword.trim().isNotEmpty
          ? _merchantKeyword.trim()
          : cleanRemark;

      await _maybePersistLearnedRule(
        bookId: bookId,
        type: _singleType,
        categoryId: validCatId,
        assetId: validAssetId,
        toAssetId: validToAssetId,
        keyword: learnKeyword,
      );

      if (widget.prefillMode) {
        widget.onPrefilled?.call(
          SmartQuickPrefillResult(
            type: _singleType,
            money: grossMoney,
            discount: discount,
            sourceCurrency: _singleSourceCurrency,
            categoryId: validCatId,
            assetId: validAssetId,
            toAssetId: validToAssetId,
            remark: cleanRemark,
            recordTimeMs: _singleTimeMs,
          ),
        );
        return;
      }

      // Standalone mode: write directly through LedgerService with FX snapshot support.
      final db = await ref.read(databaseProvider.future);
      final ledger = await ref.read(ledgerServiceProvider.future);
      final netMoney = discount != null ? grossMoney - discount : grossMoney;
      final primaryAsset = assets
          .where((a) => a.id == validAssetId)
          .firstOrNull;
      final secondaryAsset = _singleType == RecordType.transfer
          ? assets.where((a) => a.id == validToAssetId).firstOrNull
          : null;
      final (bookedNetMoney, bookedDiscount, extra) = await _buildCurrencyExtra(
        db: db,
        recordType: _singleType,
        grossMoney: grossMoney,
        netMoney: netMoney,
        discount: discount,
        explicitSourceCurrency: _singleSourceCurrency,
        primaryAsset: primaryAsset,
        secondaryAsset: secondaryAsset,
      );

      final cmdSeed = _commandIds.forPayload([
        'smart-quick-save',
        _nonce++,
        bookId,
        _singleType,
        grossMoney.toJson(),
        discount?.toJson(),
        _singleSourceCurrency,
        validCatId,
        validAssetId,
        validToAssetId,
        cleanRemark,
        _singleTimeMs,
      ]);
      final innerHash = sha256
          .convert(utf8.encode(cmdSeed))
          .toString()
          .substring(0, 48);

      await ledger.saveRecord(
        commandId: 'smart-q:$innerHash',
        draft: RecordDraft(
          type: _singleType,
          money: bookedNetMoney,
          bookId: bookId,
          recordTime: _singleTimeMs,
          categoryId: _singleType == RecordType.transfer ? noRef : validCatId!,
          assetId: _singleType == RecordType.transfer
              ? noRef
              : (validAssetId ?? noRef),
          fromAssetId: _singleType == RecordType.transfer
              ? validAssetId!
              : noRef,
          toAssetId: _singleType == RecordType.transfer
              ? validToAssetId!
              : noRef,
          remark: cleanRemark,
          discount: bookedDiscount,
          extra: extra,
        ),
      );

      final bookedCode =
          normalizeCurrency(primaryAsset?.currency) ?? baseCurrency;
      final String bookedSymbol;
      if (bookedCode == 'CNY') {
        bookedSymbol = '¥';
      } else {
        final curRow = await (db.select(
          db.currencies,
        )..where((t) => t.code.equals(bookedCode))).getSingleOrNull();
        final sym = curRow?.symbol.trim();
        bookedSymbol = sym == null || sym.isEmpty ? '$bookedCode ' : sym;
      }

      final widgetSvc = await ref.read(widgetSnapshotServiceProvider.future);
      await widgetSvc.syncToPlatform();
      ref.invalidate(widgetSnapshotProvider);

      if (!mounted) return;
      final confirmToast = '已确认入账 $bookedSymbol${bookedNetMoney.decimal}';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(confirmToast)));
      if (widget.onStandaloneDone != null) {
        widget.onStandaloneDone!();
      } else {
        setState(() {
          _textController.clear();
          _amountController.clear();
          _discountController.clear();
          _remarkController.clear();
          _hasSingleCandidate = false;
          _singleSourceCurrency = null;
          _infoMessage = confirmToast;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<(Money, Money?, RecordExtra)> _buildCurrencyExtra({
    required AppDatabase db,
    required int recordType,
    required Money grossMoney,
    required Money netMoney,
    required Money? discount,
    required String? explicitSourceCurrency,
    required Asset? primaryAsset,
    required Asset? secondaryAsset,
  }) async {
    final extra = RecordExtra();
    final primaryCurrency =
        normalizeCurrency(primaryAsset?.currency) ?? baseCurrency;
    final secondaryCurrency =
        normalizeCurrency(secondaryAsset?.currency) ?? baseCurrency;
    final sourceCurrency =
        normalizeCurrency(explicitSourceCurrency) ?? primaryCurrency;
    if (recordType == RecordType.transfer) {
      final hasTransferDiscount =
          discount != null && discount.storageMinor > BigInt.zero;
      final allBaseCurrency =
          sourceCurrency == baseCurrency &&
          primaryCurrency == baseCurrency &&
          secondaryCurrency == baseCurrency;
      if (!hasTransferDiscount && allBaseCurrency) {
        return (
          Money.minor(netMoney.storageMinor, primaryCurrency),
          null,
          extra,
        );
      }
      final RateTable? rates;
      if (allBaseCurrency) {
        rates = null;
      } else {
        final rows = await db.select(db.currencies).get();
        rates = RateTable.usable([
          for (final c in rows) (code: c.code, rateToAnchor: c.rateToAnchor),
        ]);
        if (sourceCurrency != baseCurrency) {
          rates.requireValidRate(sourceCurrency);
        }
        if (primaryCurrency != baseCurrency) {
          rates.requireValidRate(primaryCurrency);
        }
        if (secondaryCurrency != baseCurrency) {
          rates.requireValidRate(secondaryCurrency);
        }
      }
      final grossInFromAc = sourceCurrency == primaryCurrency
          ? grossMoney.storageMinor
          : rates!.convertStrict(
              grossMoney.storageMinor,
              sourceCurrency,
              primaryCurrency,
            );
      if (grossInFromAc > maxKeypadAmountMinor) {
        throw const Failure(FailureCode.validation, '折算后金额超出上限');
      }
      final BigInt discountInFromAc;
      if (!hasTransferDiscount) {
        discountInFromAc = BigInt.zero;
      } else if (sourceCurrency == primaryCurrency) {
        discountInFromAc = discount.storageMinor;
      } else if (discount.storageMinor >= grossMoney.storageMinor) {
        discountInFromAc = grossInFromAc;
      } else {
        final converted = rates!.convertStrict(
          discount.storageMinor,
          sourceCurrency,
          primaryCurrency,
          requirePositiveWhenNonZero: false,
        );
        discountInFromAc = converted > grossInFromAc
            ? grossInFromAc
            : converted;
      }
      final actualOutMinor = grossInFromAc - discountInFromAc;
      final targetMinor = primaryCurrency == secondaryCurrency
          ? grossInFromAc
          : rates!.convertStrict(
              grossInFromAc,
              primaryCurrency,
              secondaryCurrency,
            );
      if (targetMinor > maxKeypadAmountMinor) {
        throw const Failure(FailureCode.validation, '折算后目标金额超出上限');
      }
      extra.currency = transferSnapshot(
        source: primaryCurrency,
        actualOutMinor: actualOutMinor,
        target: secondaryCurrency,
        targetInMinor: targetMinor,
        discountMinor: discountInFromAc,
        rates: rates ?? RateTable.usable(const []),
        strict: true,
      );
      return (
        Money.minor(actualOutMinor, primaryCurrency),
        discountInFromAc > BigInt.zero
            ? Money.minor(discountInFromAc, primaryCurrency)
            : null,
        extra,
      );
    }
    if (sourceCurrency == baseCurrency && primaryCurrency == baseCurrency) {
      return (
        Money.minor(netMoney.storageMinor, primaryCurrency),
        discount,
        extra,
      );
    }
    final rows = await db.select(db.currencies).get();
    final rates = RateTable.usable([
      for (final c in rows) (code: c.code, rateToAnchor: c.rateToAnchor),
    ]);
    final discMinor =
        (recordType == RecordType.expense || recordType == RecordType.income) &&
            discount != null &&
            discount.storageMinor > BigInt.zero
        ? discount.storageMinor
        : null;
    final assetNetMinor = sourceCurrency == primaryCurrency
        ? netMoney.storageMinor
        : (netMoney.storageMinor == BigInt.zero
              ? BigInt.zero
              : rates.convertStrict(
                  netMoney.storageMinor,
                  sourceCurrency,
                  primaryCurrency,
                ));
    if (assetNetMinor > maxKeypadAmountMinor) {
      throw const Failure(FailureCode.validation, '折算后金额超出上限');
    }
    extra.currency = billSnapshot(
      source: sourceCurrency,
      sourceMinor: grossMoney.storageMinor,
      account: primaryCurrency,
      assetMinor: assetNetMinor,
      discountMinor: discMinor,
      rates: rates,
      strict: true,
    );
    return (Money.minor(assetNetMinor, primaryCurrency), discount, extra);
  }

  void _updateMultiCandidate(int index, OcrBillCandidate updated) {
    setState(() {
      _multiCandidates = [
        for (final c in _multiCandidates)
          if (c.index == index) updated else c,
      ];
    });
  }

  Future<void> _editMultiCandidate(OcrBillCandidate candidate) async {
    final edited = await showCandidateEditSheetOrDialog(context, candidate);
    if (edited != null && mounted) {
      _updateMultiCandidate(candidate.index, edited);
    }
  }

  Future<void> _confirmBatch(int bookId, int? defaultBatchAssetId) async {
    final selected = _multiCandidates.where((c) => c.selected).toList();
    if (selected.isEmpty) {
      setState(() => _error = '请至少勾选一笔需要入账的记录');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final ocrService = await ref.read(ocrServiceProvider.future);
      final cmdId = _commandIds.forPayload([
        'smart-quick-batch',
        _nonce++,
        bookId,
        defaultBatchAssetId,
        for (final c in selected)
          [
            c.index,
            c.type,
            c.money.toJson(),
            c.categoryId,
            c.assetId,
            c.remark,
          ],
      ]);
      final ids = await ocrService.confirmCandidates(
        commandId: cmdId,
        bookId: bookId,
        candidates: _multiCandidates,
        defaultAssetId: defaultBatchAssetId,
      );
      final widgetSvc = await ref.read(widgetSnapshotServiceProvider.future);
      await widgetSvc.syncToPlatform();
      ref.invalidate(widgetSnapshotProvider);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已成功批量入账 ${ids.length} 笔账单')));
      if (widget.onStandaloneDone != null) {
        widget.onStandaloneDone!();
      } else {
        setState(() {
          _multiCandidates = _multiCandidates
              .where((c) => !c.selected)
              .toList(growable: false);
          if (_multiCandidates.isEmpty) {
            _textController.clear();
          }
          _infoMessage = '已成功批量入账 ${ids.length} 笔账单';
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.consumeSharedQueue) {
      ref.listen<AutoBillSharedPayload?>(pendingSharedPayloadProvider, (
        _,
        next,
      ) {
        if (next != null) {
          final consumed = ref
              .read(pendingSharedPayloadProvider.notifier)
              .consume();
          if (consumed != null) {
            unawaited(_processSharedPayload(consumed));
          }
        }
      });
    }

    final bookId = ref.watch(currentBookIdProvider).value ?? 1;
    final categories =
        ref.watch(categoriesProvider(bookId)).value ?? const <RecordCategory>[];
    final links = ref.watch(assetBooksProvider).value ?? const <AssetBook>[];
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    final assets = (ref.watch(assetsProvider).value ?? const <Asset>[])
        .where(
          (a) =>
              a.type != AssetType.debt &&
              a.status == AssetStatus.active &&
              (boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId)),
        )
        .toList(growable: false);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final diyConfig =
        ref.watch(diyToolbarConfigProvider).value ??
        DiyToolbarConfig.defaults();
    final configuredDefaultId = diyConfig.autoSelectDefaultAccount
        ? diyConfig.defaultAccountId
        : noRef;

    final catMap = {for (final c in categories) c.id: c.name};
    final assetMap = {for (final a in assets) a.id: a.name};

    final wantCatType = _singleType == RecordType.income
        ? RecordType.income
        : RecordType.expense;
    final dirCats = filterVisibleCategories(categories, type: wantCatType);
    final validSingleCatId = dirCats.any((c) => c.id == _singleCategoryId)
        ? _singleCategoryId
        : dirCats.firstOrNull?.id;
    final validSingleAssetId = assets.any((a) => a.id == _singleAssetId)
        ? _singleAssetId
        : null;
    final validSingleToAssetId = assets.any((a) => a.id == _singleToAssetId)
        ? _singleToAssetId
        : null;
    final selectedSingleAssetCurr = normalizeCurrency(
      assets.where((a) => a.id == validSingleAssetId).firstOrNull?.currency,
    );
    final effectiveSingleCurr =
        normalizeCurrency(_singleSourceCurrency) ??
        selectedSingleAssetCurr ??
        baseCurrency;
    final singleAmountLabel = effectiveSingleCurr == 'CNY'
        ? '金额（元）'
        : '金额（$effectiveSingleCurr）';
    final singleDiscountLabel = effectiveSingleCurr == 'CNY'
        ? '优惠减免（元，可选）'
        : '优惠减免（$effectiveSingleCurr，可选）';
    final validDefaultBatchAssetId =
        assets.any((a) => a.id == _defaultBatchAssetId)
        ? _defaultBatchAssetId
        : null;

    final learnKeywordDisplay = _merchantKeyword.trim().isNotEmpty
        ? _merchantKeyword.trim()
        : _remarkController.text.trim();
    final canShowLearnToggle =
        learnKeywordDisplay.isNotEmpty && isAutoMapRuleKey(learnKeywordDisplay);
    final targetSummary = _singleType == RecordType.transfer
        ? '${assetMap[validSingleAssetId] ?? '转出'} → ${assetMap[validSingleToAssetId] ?? '转入'}'
        : [
            if (validSingleCatId != null && catMap[validSingleCatId] != null)
              catMap[validSingleCatId]!,
            assetMap[validSingleAssetId] ?? '未选账户',
          ].join(' · ');

    final selectedBatchCount = _multiCandidates.where((c) => c.selected).length;
    final hasInputText = _textController.text.trim().isNotEmpty;
    final speechCfg =
        ref.watch(speechEngineConfigProvider).value ??
        const SpeechEngineConfig();
    final speechBridge = ref.watch(speechBridgeProvider);
    final speechAvailAsync = ref.watch(speechInputAvailableProvider);
    final bool showVoiceButton;
    if (speechCfg.mode == SpeechEngineMode.customHttp) {
      showVoiceButton =
          speechCfg.isCustomHttpConfigured &&
          (speechAvailAsync.value ?? !isDesktop);
    } else if (isDesktop && speechBridge is MethodChannelSpeechBridge) {
      showVoiceButton = false;
    } else {
      showVoiceButton = speechAvailAsync.value ?? !isDesktop;
    }
    final actionBtnMinSize = Size(0, isDesktop ? 40 : 38);
    final actionBtnPad = EdgeInsets.symmetric(
      horizontal: showVoiceButton ? 6 : 8,
      vertical: 6,
    );
    final actionGap = showVoiceButton ? 6.0 : 8.0;

    Widget buildParseButtonChild() => FittedBox(
      fit: BoxFit.scaleDown,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.auto_awesome, size: 16),
          const SizedBox(width: 4),
          Text(_parsing ? '识别中…' : '智能识别', maxLines: 1, softWrap: false),
        ],
      ),
    );

    final inputAndActions = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
          key: const Key('smart_quick_text_input'),
          controller: _textController,
          maxLines: 2,
          minLines: 1,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _parseInputText(sourceOverride: widget.sourceApp),
          decoration: InputDecoration(
            labelText: '记账口语或支付文本',
            hintText: '例：早饭买煎饼微信花了9块5 / 昨天打车32元招行卡',
            suffixIcon: _textController.text.isNotEmpty
                ? IconButton(
                    tooltip: '清空输入',
                    icon: const Icon(Icons.clear, size: 18),
                    onPressed: () => setState(_textController.clear),
                  )
                : null,
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: TallySoftButton(
                key: const Key('smart_quick_pick_image_button'),
                compact: !isDesktop,
                minimumSize: actionBtnMinSize,
                padding: actionBtnPad,
                onPressed: _parsing ? null : _pickAndRecognizeImage,
                child: const FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.document_scanner_outlined, size: 16),
                      SizedBox(width: 4),
                      Text('选图识账', maxLines: 1, softWrap: false),
                    ],
                  ),
                ),
              ),
            ),
            if (showVoiceButton) ...[
              SizedBox(width: actionGap),
              Expanded(
                child: TallySoftButton(
                  key: const Key('smart_quick_voice_button'),
                  compact: !isDesktop,
                  minimumSize: actionBtnMinSize,
                  padding: actionBtnPad,
                  onPressed: _parsing ? null : _openVoiceInput,
                  child: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.mic_none_rounded, size: 16),
                        SizedBox(width: 4),
                        Text('语音输入', maxLines: 1, softWrap: false),
                      ],
                    ),
                  ),
                ),
              ),
            ],
            SizedBox(width: actionGap),
            Expanded(
              child: TallySoftButton(
                key: const Key('smart_quick_paste_button'),
                compact: !isDesktop,
                minimumSize: actionBtnMinSize,
                padding: actionBtnPad,
                onPressed: _parsing ? null : _pasteFromClipboardAndParse,
                child: const FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.content_paste_go_rounded, size: 16),
                      SizedBox(width: 4),
                      Text('粘贴识别', maxLines: 1, softWrap: false),
                    ],
                  ),
                ),
              ),
            ),
            SizedBox(width: actionGap),
            Expanded(
              child: hasInputText
                  ? FilledButton(
                      key: const Key('smart_quick_parse_button'),
                      style: FilledButton.styleFrom(
                        elevation: 0,
                        minimumSize: actionBtnMinSize,
                        padding: actionBtnPad,
                        tapTargetSize: isDesktop
                            ? null
                            : MaterialTapTargetSize.shrinkWrap,
                        visualDensity: isDesktop
                            ? VisualDensity.standard
                            : VisualDensity.compact,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(
                            kTallyNestedRadius,
                          ),
                        ),
                      ),
                      onPressed: _parsing
                          ? null
                          : () => _parseInputText(
                              sourceOverride: widget.sourceApp,
                            ),
                      child: buildParseButtonChild(),
                    )
                  : TallySoftButton(
                      key: const Key('smart_quick_parse_button'),
                      compact: !isDesktop,
                      minimumSize: actionBtnMinSize,
                      padding: actionBtnPad,
                      onPressed: _parsing
                          ? null
                          : () => _parseInputText(
                              sourceOverride: widget.sourceApp,
                            ),
                      child: buildParseButtonChild(),
                    ),
            ),
          ],
        ),
      ],
    );

    return SingleChildScrollView(
      key: const Key('smart_quick_list_view'),
      padding: widget.embeddedInSheet
          ? EdgeInsets.fromLTRB(isDesktop ? 20 : 16, 4, isDesktop ? 20 : 16, 16)
          : const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.header != null) ...[
            widget.header!,
            const SizedBox(height: 12),
          ],
          if (widget.embeddedInSheet)
            inputAndActions
          else
            _TonalCard(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: inputAndActions,
              ),
            ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Container(
              key: const Key('smart_quick_error_banner'),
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
          if (_infoMessage != null) ...[
            const SizedBox(height: 12),
            Container(
              key: const Key('smart_quick_info_banner'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: scheme.secondaryContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                _infoMessage!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSecondaryContainer,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
          if (_hasSingleCandidate) ...[
            const SizedBox(height: 14),
            _TonalCard(
              key: const Key('smart_quick_single_card'),
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '核对识别结果',
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        if (_sourceLabel.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.primaryContainer,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              _sourceLabel,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onPrimaryContainer,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<int>(
                        key: const Key('smart_quick_type_segment'),
                        showSelectedIcon: false,
                        segments: const [
                          ButtonSegment(
                            value: RecordType.expense,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text('支出', maxLines: 1, softWrap: false),
                            ),
                          ),
                          ButtonSegment(
                            value: RecordType.income,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text('收入', maxLines: 1, softWrap: false),
                            ),
                          ),
                          ButtonSegment(
                            value: RecordType.transfer,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text('转账', maxLines: 1, softWrap: false),
                            ),
                          ),
                        ],
                        selected: {_singleType},
                        onSelectionChanged: (s) =>
                            setState(() => _singleType = s.first),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      key: const Key('smart_quick_amount_input'),
                      controller: _amountController,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      decoration: InputDecoration(labelText: singleAmountLabel),
                    ),
                    if (_discountController.text.trim().isNotEmpty) ...[
                      const SizedBox(height: 12),
                      TextField(
                        key: const Key('smart_quick_discount_input'),
                        controller: _discountController,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        decoration: InputDecoration(
                          labelText: singleDiscountLabel,
                        ),
                      ),
                    ],
                    if (_singleType != RecordType.transfer) ...[
                      const SizedBox(height: 12),
                      LayoutBuilder(
                        builder: (context, constraints) {
                          final catSelect = TallySelectField<int>(
                            key: const Key('smart_quick_category_dropdown'),
                            label: '分类',
                            value: validSingleCatId,
                            options: buildCategorySelectOptions(dirCats),
                            onChanged: (v) =>
                                setState(() => _singleCategoryId = v),
                          );
                          final assetSelect = TallyAccountSelectField(
                            key: const Key('smart_quick_asset_dropdown'),
                            label: '资金账户',
                            assets: assets,
                            value: validSingleAssetId,
                            allowNone: true,
                            noneLabel: '不指定账户',
                            defaultAccountId: configuredDefaultId,
                            onChanged: (v) =>
                                setState(() => _singleAssetId = v),
                          );
                          if (constraints.maxWidth < 440) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                catSelect,
                                const SizedBox(height: 10),
                                assetSelect,
                              ],
                            );
                          }
                          return Row(
                            children: [
                              Expanded(child: catSelect),
                              const SizedBox(width: 10),
                              Expanded(child: assetSelect),
                            ],
                          );
                        },
                      ),
                    ] else ...[
                      const SizedBox(height: 12),
                      TallyAccountSelectField(
                        key: const Key('smart_quick_asset_dropdown'),
                        label: '转出账户',
                        assets: assets,
                        value: validSingleAssetId,
                        allowNone: false,
                        defaultAccountId: configuredDefaultId,
                        onChanged: (v) => setState(() => _singleAssetId = v),
                      ),
                      const SizedBox(height: 12),
                      TallyAccountSelectField(
                        key: const Key('smart_quick_to_asset_dropdown'),
                        label: '转入账户',
                        assets: assets,
                        value: validSingleToAssetId,
                        allowNone: false,
                        defaultAccountId: configuredDefaultId,
                        onChanged: (v) => setState(() => _singleToAssetId = v),
                      ),
                    ],
                    const SizedBox(height: 12),
                    TextField(
                      key: const Key('smart_quick_remark_input'),
                      controller: _remarkController,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(labelText: '备注'),
                    ),
                    const SizedBox(height: 10),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TallySoftButton.icon(
                        key: const Key('smart_quick_datetime_button'),
                        compact: true,
                        onPressed: _pickDateTime,
                        icon: const Icon(Icons.schedule, size: 16),
                        label: Text(
                          formatDateTime(
                            DateTime.fromMillisecondsSinceEpoch(_singleTimeMs),
                          ),
                        ),
                      ),
                    ),
                    if (canShowLearnToggle) ...[
                      const SizedBox(height: 4),
                      CheckboxListTile(
                        key: const Key('smart_quick_learn_rule_toggle'),
                        contentPadding: EdgeInsets.zero,
                        controlAffinity: ListTileControlAffinity.leading,
                        value: _learnRule,
                        onChanged: (v) =>
                            setState(() => _learnRule = v ?? false),
                        title: Text(
                          '记住「$learnKeywordDisplay → $targetSummary」',
                          style: theme.textTheme.bodyMedium,
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        key: const Key('smart_quick_confirm_button'),
                        onPressed: _submitting
                            ? null
                            : () => _confirmSingle(categories, assets, bookId),
                        icon: Icon(
                          widget.prefillMode
                              ? Icons.edit_note_rounded
                              : Icons.check_circle_outline,
                          size: 18,
                        ),
                        label: Text(
                          _submitting
                              ? '提交中…'
                              : (widget.prefillMode ? '填入记账单' : '确认入账'),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          if (_multiCandidates.isNotEmpty) ...[
            const SizedBox(height: 14),
            Column(
              key: const Key('smart_quick_multi_section'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '多笔账单核对（已选 $selectedBatchCount / ${_multiCandidates.length} 笔）',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const Key('smart_quick_confirm_batch_button'),
                      style: FilledButton.styleFrom(
                        visualDensity: isDesktop ? null : VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                      ),
                      onPressed: _submitting || selectedBatchCount == 0
                          ? null
                          : () =>
                                _confirmBatch(bookId, validDefaultBatchAssetId),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          _submitting ? '入账中…' : '批量入账 ($selectedBatchCount)',
                          maxLines: 1,
                          softWrap: false,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TallyAccountSelectField(
                  label: '默认资金账户',
                  helperText: '单笔未指定账户时生效',
                  assets: assets,
                  value: validDefaultBatchAssetId,
                  allowNone: true,
                  noneLabel: '不指定默认账户',
                  defaultAccountId: configuredDefaultId,
                  onChanged: (v) => setState(() => _defaultBatchAssetId = v),
                ),
                const SizedBox(height: 10),
                for (final candidate in _multiCandidates) ...[
                  MultiCandidateCard(
                    candidate: candidate,
                    categories: categories,
                    assets: assets,
                    prefillMode: widget.prefillMode,
                    onChanged: (next) =>
                        _updateMultiCandidate(candidate.index, next),
                    onEditDetail: () => _editMultiCandidate(candidate),
                    onFillSingle: widget.prefillMode
                        ? () {
                            final candCats = filterVisibleCategories(
                              categories,
                              type: candidate.type,
                            );
                            final fillCatId =
                                candCats.any(
                                  (c) => c.id == candidate.categoryId,
                                )
                                ? candidate.categoryId
                                : candCats.firstOrNull?.id;
                            widget.onPrefilled?.call(
                              SmartQuickPrefillResult(
                                type: candidate.type,
                                money: candidate.money,
                                discount: candidate.discount,
                                sourceCurrency: candidate.sourceCurrency,
                                categoryId: fillCatId,
                                assetId:
                                    candidate.assetId ?? _defaultBatchAssetId,
                                remark: candidate.remark,
                                recordTimeMs: candidate.recordTimeMs,
                              ),
                            );
                          }
                        : null,
                  ),
                  const SizedBox(height: 8),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Shared multi-bill candidate review card with responsive `< 440dp` vertical
/// selector stacking and inline amount/remark edit trigger.
class MultiCandidateCard extends StatelessWidget {
  const MultiCandidateCard({
    super.key,
    required this.candidate,
    required this.categories,
    required this.assets,
    required this.onChanged,
    required this.onEditDetail,
    this.prefillMode = false,
    this.onFillSingle,
    this.keyPrefix = 'smart_quick',
    this.showTimestamp = false,
  });

  final OcrBillCandidate candidate;
  final List<RecordCategory> categories;
  final List<Asset> assets;
  final ValueChanged<OcrBillCandidate> onChanged;
  final VoidCallback onEditDetail;
  final bool prefillMode;
  final VoidCallback? onFillSingle;
  final String keyPrefix;
  final bool showTimestamp;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final dirCats = filterVisibleCategories(categories, type: candidate.type);
    final validCatId = dirCats.any((c) => c.id == candidate.categoryId)
        ? candidate.categoryId
        : dirCats.firstOrNull?.id;
    final validAssetId = assets.any((a) => a.id == candidate.assetId)
        ? candidate.assetId
        : null;
    final candCurr =
        normalizeCurrency(candidate.sourceCurrency) ??
        normalizeCurrency(
          assets.where((a) => a.id == validAssetId).firstOrNull?.currency,
        ) ??
        baseCurrency;
    final candSymbol = switch (candCurr) {
      'CNY' => '¥',
      'USD' => r'$',
      'EUR' => '€',
      'GBP' => '£',
      'HKD' => r'HK$',
      'JPY' => 'JP¥',
      _ => '$candCurr ',
    };

    return _TonalCard(
      key: Key('${keyPrefix}_candidate_${candidate.index}'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Checkbox(
                  key: Key('${keyPrefix}_candidate_check_${candidate.index}'),
                  visualDensity: VisualDensity.compact,
                  value: candidate.selected,
                  onChanged: (v) =>
                      onChanged(candidate.copyWith(selected: v ?? false)),
                ),
                ActionChip(
                  visualDensity: isDesktop ? null : VisualDensity.compact,
                  padding: EdgeInsets.symmetric(
                    horizontal: isDesktop ? 8 : 4,
                    vertical: isDesktop ? 4 : 0,
                  ),
                  label: Text(
                    candidate.type == RecordType.income ? '收入' : '支出',
                  ),
                  onPressed: () {
                    final nextType = candidate.type == RecordType.income
                        ? RecordType.expense
                        : RecordType.income;
                    final nextCat = filterVisibleCategories(
                      categories,
                      type: nextType,
                    ).firstOrNull?.id;
                    onChanged(
                      candidate.copyWith(type: nextType, categoryId: nextCat),
                    );
                  },
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    candidate.remark,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '$candSymbol${candidate.money.decimal}',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
                IconButton(
                  key: Key('${keyPrefix}_candidate_edit_${candidate.index}'),
                  visualDensity: VisualDensity.compact,
                  tooltip: '修改金额与备注',
                  onPressed: onEditDetail,
                  icon: const Icon(Icons.edit_outlined, size: 20),
                ),
                if (prefillMode && onFillSingle != null) ...[
                  const SizedBox(width: 2),
                  TextButton(
                    key: Key('${keyPrefix}_candidate_fill_${candidate.index}'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    onPressed: onFillSingle,
                    child: const Text('填入'),
                  ),
                ],
              ],
            ),
            if (showTimestamp)
              Padding(
                padding: const EdgeInsets.only(left: 12, right: 12, bottom: 8),
                child: Text(
                  formatDateTime(
                    DateTime.fromMillisecondsSinceEpoch(candidate.recordTimeMs),
                  ),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.outline,
                  ),
                ),
              )
            else
              const SizedBox(height: 8),
            LayoutBuilder(
              builder: (context, constraints) {
                final catSelect = TallySelectField<int>(
                  label: '分类',
                  value: validCatId,
                  options: buildCategorySelectOptions(dirCats),
                  onChanged: (v) =>
                      onChanged(candidate.copyWith(categoryId: v)),
                );
                final assetSelect = TallyAccountSelectField(
                  label: '资金账户',
                  assets: assets,
                  value: validAssetId,
                  allowNone: true,
                  noneLabel: '跟随默认',
                  onChanged: (v) => onChanged(
                    OcrBillCandidate(
                      index: candidate.index,
                      type: candidate.type,
                      money: candidate.money,
                      discount: candidate.discount,
                      sourceCurrency: candidate.sourceCurrency,
                      recordTimeMs: candidate.recordTimeMs,
                      merchant: candidate.merchant,
                      remark: candidate.remark,
                      categoryHint: candidate.categoryHint,
                      accountHint: candidate.accountHint,
                      categoryId: validCatId,
                      assetId: v,
                      selected: candidate.selected,
                    ),
                  ),
                );
                if (constraints.maxWidth < 440) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      catSelect,
                      const SizedBox(height: 10),
                      assetSelect,
                    ],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: catSelect),
                    const SizedBox(width: 10),
                    Expanded(child: assetSelect),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// 无边框柔和色调卡片（16dp 圆角）。
class _TonalCard extends StatelessWidget {
  const _TonalCard({
    super.key,
    this.margin = const EdgeInsets.symmetric(vertical: 4),
    required this.child,
  });

  final EdgeInsetsGeometry margin;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: margin,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      color: tallyCardColor(context),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyCardRadius),
      ),
      child: child,
    );
  }
}
