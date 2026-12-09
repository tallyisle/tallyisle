import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../data/automation/ocr_service.dart';
import '../../data/automation/url_scheme_service.dart'
    show matchCategoryByRef, matchFundingAssetByHint;
import '../../data/db/database.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/auto_map_rules.dart';
import '../../domain/rules/ocr_bill_rules.dart';
import '../../domain/rules/smart_bill_nlp_rules.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../receipt/receipt_diy_providers.dart';
import 'automation_providers.dart';
import 'ocr_ai_settings_page.dart';
import 'smart_quick_sheet.dart' show MultiCandidateCard;

/// Standalone bill screenshot OCR & text parsing review page (`docs/modules/auto-bill-ocr.md` R3, R4, `ADR-017`),
/// sharing [OcrProviderStatusCard], [OcrAiSettingsPage], [MultiCandidateCard],
/// and [showCandidateEditSheetOrDialog] with the unified Smart-Bill hub.
class OcrBillPage extends ConsumerStatefulWidget {
  const OcrBillPage({super.key});

  @override
  ConsumerState<OcrBillPage> createState() => _OcrBillPageState();
}

class _OcrBillPageState extends ConsumerState<OcrBillPage> {
  final TextEditingController _textController = TextEditingController();
  final CommandIds _commandIds = CommandIds();
  int _nonce = 0;

  bool _recognizing = false;
  bool _confirming = false;
  String? _error;
  String? _infoMessage;
  int? _defaultAssetId;
  List<OcrBillCandidate> _candidates = const [];

  @override
  void dispose() {
    _textController.dispose();
    super.dispose();
  }

  Future<void> _openSettingsPage(
    OcrEndpointConfig currentOcr,
    AiBillParserConfig currentAi,
  ) async {
    final updated = await pushDesktopModalOrMaterialRoute<bool>(
      context,
      maxWidth: 560,
      maxHeight: 720,
      child: OcrAiSettingsPage(initialOcr: currentOcr, initialAi: currentAi),
    );
    if (updated == true && mounted) {
      setState(() => _error = null);
    }
  }

  Future<void> _pickAndRecognizeImage() async {
    setState(() {
      _recognizing = true;
      _error = null;
      _infoMessage = null;
    });
    try {
      final service = await ref.read(ocrServiceProvider.future);
      final provider = await service.getProvider();
      if (!provider.isConfigured) {
        // Delegate to UnconfiguredOcrProvider so ADR-017 rejection is uniform and immediate.
        await provider.recognizeImage(Uint8List(0));
      }

      final fileAccess = ref.read(ocrFileAccessProvider);
      final selected = await fileAccess.pickBytes(
        allowedExtensions: const ['png', 'jpg', 'jpeg', 'webp', 'heic', 'heif'],
      );
      final bookId = ref.read(currentBookIdProvider).value;
      final (recognizedText, parsed) = await service.recognizeImageToCandidates(
        selected.bytes,
        fileName: selected.name,
        bookId: bookId,
      );
      if (!mounted) return;
      setState(() {
        _textController.text = recognizedText;
        _candidates = parsed;
        if (parsed.isEmpty) {
          _error = '已提取图片文字，但未识别出有效账单金额，可在下方文本框调整后重新解析';
        } else {
          _infoMessage = '已从图片识别出 ${parsed.length} 条待核对账单';
        }
      });
    } on Failure catch (f) {
      if (!mounted) return;
      if (f.code == FailureCode.cancelled) return;
      setState(() => _error = f.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _recognizing = false);
    }
  }

  Future<void> _pasteAndParseClipboard() async {
    if (_recognizing) return;
    setState(() {
      _error = null;
      _infoMessage = null;
    });
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!mounted) return;
      final text = data?.text?.trim() ?? '';
      if (text.isEmpty) {
        setState(() => _error = '剪贴板中暂无可识别文本');
        return;
      }
      _textController.text = text;
      await _parseTextLocally();
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    }
  }

  Future<void> _parseTextLocally() async {
    final raw = _textController.text.trim();
    if (raw.isEmpty) {
      setState(() {
        _error = '请先粘贴或输入微信/支付宝账单文本、口语或小票内容';
        _infoMessage = null;
      });
      return;
    }
    setState(() {
      _recognizing = true;
      _error = null;
      _infoMessage = null;
    });
    try {
      final service = await ref.read(ocrServiceProvider.future);
      final autoService = await ref.read(autoBillServiceProvider.future);
      final bookId = ref.read(currentBookIdProvider).value ?? 1;
      var parsed = await service.parseTextToCandidates(raw, bookId: bookId);

      final aiConfig = await autoService.getAiParserConfig();
      if (aiConfig.isConfigured &&
          !isExplicitlyRejectedPaymentNoise(raw) &&
          (!aiConfig.fallbackOnly || parsed.isEmpty)) {
        try {
          final aiCandidates = await _parseWithAi(raw, aiConfig, bookId);
          if (aiCandidates.isNotEmpty) {
            parsed = aiCandidates;
          }
        } on Failure {
          if (parsed.isEmpty) rethrow;
        }
      }

      if (!mounted) return;
      setState(() {
        _candidates = parsed;
        if (parsed.isEmpty) {
          _error = '未从文本中提取到有效金额，请包含如“-18.50”、“实付 36.00”或“早饭9块5”的金额';
        } else {
          _infoMessage = '解析成功：共识别出 ${parsed.length} 条待核对账单';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _recognizing = false);
    }
  }

  Future<List<OcrBillCandidate>> _parseWithAi(
    String rawText,
    AiBillParserConfig aiConfig,
    int bookId,
  ) async {
    final db = await ref.read(databaseProvider.future);
    final autoService = await ref.read(autoBillServiceProvider.future);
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
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    final rules = await autoService.listRules();
    final fundingAssets = [
      for (final a in allAssets)
        if (a.type != AssetType.debt &&
            a.status == AssetStatus.active &&
            (boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId)))
          a,
    ];

    final visibleAllCats = filterVisibleCategories(categories);
    final aiClient = ref.read(aiBillParserClientProvider);
    final bills = await aiClient.parseText(
      rawText,
      config: aiConfig,
      nowMs: db.nowMs(),
      categoryNames: [for (final c in visibleAllCats) c.name],
      assetNames: [for (final a in fundingAssets) a.name],
    );

    final out = <OcrBillCandidate>[];
    for (var i = 0; i < bills.length; i++) {
      final b = bills[i];
      final effectiveType = b.recordType == RecordType.income
          ? RecordType.income
          : RecordType.expense;
      final matched = matchAutoMapRules(rules, [
        b.remark,
        ?b.categoryHint,
        ?b.assetHint,
      ]);
      final dirCats = filterVisibleCategories(categories, type: effectiveType);
      final catId =
          dirCats.where((c) => c.id == matched.categoryId).firstOrNull?.id ??
          (b.categoryHint == null
              ? null
              : matchCategoryByRef(
                  dirCats,
                  b.categoryHint!,
                  includeHidden: false,
                )?.id) ??
          dirCats.firstOrNull?.id;
      final assetId =
          fundingAssets.where((a) => a.id == matched.assetId).firstOrNull?.id ??
          matchFundingAssetByHint(
            assets: fundingAssets,
            links: links,
            bookId: bookId,
            rawHint: b.assetHint,
          )?.id;
      final remark = matched.remark ?? (b.remark.isEmpty ? 'AI 识账' : b.remark);
      out.add(
        OcrBillCandidate(
          index: i,
          type: effectiveType,
          money: b.money,
          discount: b.discount,
          sourceCurrency: detectExplicitPaymentCurrency(b.rawText),
          recordTimeMs: b.recordTimeMs,
          merchant: remark,
          remark: remark,
          categoryHint: b.categoryHint,
          accountHint: b.assetHint,
          categoryId: catId,
          assetId: assetId,
        ),
      );
    }
    return out;
  }

  void _updateCandidate(int index, OcrBillCandidate updated) {
    setState(() {
      _candidates = [
        for (final c in _candidates)
          if (c.index == index) updated else c,
      ];
    });
  }

  Future<void> _editCandidateDialog(OcrBillCandidate candidate) async {
    final edited = await showCandidateEditSheetOrDialog(context, candidate);
    if (edited != null && mounted) {
      _updateCandidate(candidate.index, edited);
    }
  }

  Future<void> _confirmBatch(int? defaultAssetId) async {
    final selectedCount = _candidates.where((c) => c.selected).length;
    if (selectedCount == 0) {
      setState(() => _error = '请至少勾选一条需要入账的记录');
      return;
    }
    setState(() {
      _confirming = true;
      _error = null;
    });
    try {
      final service = await ref.read(ocrServiceProvider.future);
      final bookId = ref.read(currentBookIdProvider).value;
      final cmdId = _commandIds.forPayload([
        'ocr-batch',
        _nonce++,
        bookId,
        defaultAssetId,
        for (final c in _candidates)
          if (c.selected)
            [
              c.index,
              c.type,
              c.money.toJson(),
              c.categoryId,
              c.assetId,
              c.remark,
            ],
      ]);
      final ids = await service.confirmCandidates(
        commandId: cmdId,
        bookId: bookId,
        candidates: _candidates,
        defaultAssetId: defaultAssetId,
      );
      final widgetService = await ref.read(
        widgetSnapshotServiceProvider.future,
      );
      await widgetService.syncToPlatform();
      ref.invalidate(widgetSnapshotProvider);

      if (!mounted) return;
      setState(() {
        _candidates = _candidates
            .where((c) => !c.selected)
            .toList(growable: false);
        _infoMessage = '已成功批量入账 ${ids.length} 笔账单';
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已成功入账 ${ids.length} 笔账单')));
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final providerAsync = ref.watch(ocrProviderInstanceProvider);
    final config =
        ref.watch(ocrConfigProvider).value ?? const OcrEndpointConfig();
    final aiConfig =
        ref.watch(aiBillParserConfigProvider).value ??
        const AiBillParserConfig();
    final provider = providerAsync.value ?? const UnconfiguredOcrProvider();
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

    final validDefaultAssetId = assets.any((a) => a.id == _defaultAssetId)
        ? _defaultAssetId
        : null;
    final diyConfig =
        ref.watch(diyToolbarConfigProvider).value ??
        DiyToolbarConfig.defaults();
    final configuredDefaultId = diyConfig.autoSelectDefaultAccount
        ? diyConfig.defaultAccountId
        : noRef;
    final selectedCount = _candidates.where((c) => c.selected).length;
    final theme = Theme.of(context);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final hasInputText = _textController.text.trim().isNotEmpty;
    final actionBtnMinSize = Size(0, isDesktop ? 40 : 38);
    const actionBtnPad = EdgeInsets.symmetric(horizontal: 8, vertical: 6);

    Widget buildParseButtonChild() => FittedBox(
      fit: BoxFit.scaleDown,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.auto_awesome, size: 16),
          const SizedBox(width: 4),
          Text(_recognizing ? '识别中…' : '智能识别', maxLines: 1, softWrap: false),
        ],
      ),
    );

    final listView = ListView(
      key: const Key('ocr_list_view'),
      padding: const EdgeInsets.all(16),
      children: [
        OcrProviderStatusCard(
          provider: provider,
          config: config,
          aiConfig: aiConfig,
          onConfigure: () => unawaited(_openSettingsPage(config, aiConfig)),
        ),
        const SizedBox(height: 12),
        Card(
          margin: EdgeInsets.zero,
          elevation: 0,
          surfaceTintColor: Colors.transparent,
          clipBehavior: Clip.antiAlias,
          color: tallyCardColor(context),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(kTallyCardRadius),
          ),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  key: const Key('ocr_text_input'),
                  controller: _textController,
                  maxLines: 3,
                  minLines: 1,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    labelText: '账单小票或口语文本',
                    hintText: '例如：\n11月10日 09:15\n瑞幸咖啡\n-18.50',
                    suffixIcon: _textController.text.isNotEmpty
                        ? IconButton(
                            tooltip: '清空输入',
                            icon: const Icon(Icons.clear, size: 18),
                            onPressed: () => setState(_textController.clear),
                          )
                        : null,
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TallySoftButton(
                        key: const Key('ocr_pick_image_button'),
                        compact: !isDesktop,
                        minimumSize: actionBtnMinSize,
                        padding: actionBtnPad,
                        onPressed: _recognizing ? null : _pickAndRecognizeImage,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.document_scanner_outlined,
                                size: 16,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                _recognizing ? '识别中…' : '选图识账',
                                maxLines: 1,
                                softWrap: false,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TallySoftButton(
                        key: const Key('ocr_paste_parse_button'),
                        compact: !isDesktop,
                        minimumSize: actionBtnMinSize,
                        padding: actionBtnPad,
                        onPressed: _recognizing
                            ? null
                            : _pasteAndParseClipboard,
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
                    const SizedBox(width: 8),
                    Expanded(
                      child: hasInputText
                          ? FilledButton(
                              key: const Key('ocr_parse_text_button'),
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
                              onPressed: _recognizing
                                  ? null
                                  : _parseTextLocally,
                              child: buildParseButtonChild(),
                            )
                          : TallySoftButton(
                              key: const Key('ocr_parse_text_button'),
                              compact: !isDesktop,
                              minimumSize: actionBtnMinSize,
                              padding: actionBtnPad,
                              onPressed: _recognizing
                                  ? null
                                  : _parseTextLocally,
                              child: buildParseButtonChild(),
                            ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Container(
            key: const Key('ocr_error_banner'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: theme.colorScheme.errorContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              _error!,
              style: TextStyle(color: theme.colorScheme.onErrorContainer),
            ),
          ),
        ],
        if (_infoMessage != null) ...[
          const SizedBox(height: 12),
          Container(
            key: const Key('ocr_info_banner'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: theme.colorScheme.secondaryContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              _infoMessage!,
              style: TextStyle(color: theme.colorScheme.onSecondaryContainer),
            ),
          ),
        ],
        if (_candidates.isNotEmpty) ...[
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: Text(
                  '识别结果核对（已选 $selectedCount / ${_candidates.length} 笔）',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 168),
                child: FilledButton(
                  key: const Key('ocr_confirm_batch_button'),
                  style: FilledButton.styleFrom(
                    visualDensity: isDesktop ? null : VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                  ),
                  onPressed: _confirming || selectedCount == 0
                      ? null
                      : () => _confirmBatch(validDefaultAssetId),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      _confirming ? '入账中…' : '批量确认入账 ($selectedCount)',
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          TallyAccountSelectField(
            key: const Key('ocr_default_asset_dropdown'),
            label: '默认资金账户',
            helperText: '单笔未指定账户时生效',
            assets: assets,
            value: validDefaultAssetId,
            allowNone: true,
            noneLabel: '不指定默认账户',
            defaultAccountId: configuredDefaultId,
            onChanged: (v) => setState(() => _defaultAssetId = v),
          ),
          const SizedBox(height: 12),
          for (final candidate in _candidates) ...[
            MultiCandidateCard(
              keyPrefix: 'ocr',
              showTimestamp: true,
              candidate: candidate,
              categories: categories,
              assets: assets,
              onChanged: (next) => _updateCandidate(candidate.index, next),
              onEditDetail: () => _editCandidateDialog(candidate),
            ),
            const SizedBox(height: 8),
          ],
        ],
      ],
    );

    return Scaffold(
      key: const Key('ocr_bill_page'),
      appBar: AppBar(
        scrolledUnderElevation: isDesktop ? 0 : null,
        title: const Text('账单图 / 文本识别'),
        actions: [
          IconButton(
            tooltip: '识图与 AI 解析设置',
            icon: const Icon(Icons.tune_rounded),
            onPressed: () => unawaited(_openSettingsPage(config, aiConfig)),
          ),
        ],
      ),
      body: isDesktop
          ? Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: listView,
              ),
            )
          : listView,
    );
  }
}
