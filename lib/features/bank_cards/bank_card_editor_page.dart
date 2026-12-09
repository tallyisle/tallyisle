import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../data/db/database.dart';
import '../../data/tools/bank_card_service.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/template_card_rules.dart';
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'bank_card_providers.dart';

Color? parseCardColorOrNull(String? hex) {
  final cleanHex = tryParseBankCardVisualMeta(hex).colorHex;
  if (cleanHex == null) return null;
  final trimmed = cleanHex.trim();
  if (trimmed.isEmpty) return null;
  final digits = trimmed.startsWith('#') ? trimmed.substring(1) : trimmed;
  if (digits.length == 6) {
    final v = int.tryParse('FF$digits', radix: 16);
    return v == null ? null : Color(v);
  }
  if (digits.length == 8) {
    final v = int.tryParse(digits, radix: 16);
    return v == null ? null : Color(v);
  }
  return null;
}

/// Add / edit page for `BankCard` (`docs/modules/templates-and-cards.md` R5, R6).
class BankCardEditorPage extends ConsumerStatefulWidget {
  const BankCardEditorPage({
    super.key,
    this.cardId,
    @visibleForTesting this.debugInitialIconKey,
  });

  final int? cardId;
  final String? debugInitialIconKey;

  @override
  ConsumerState<BankCardEditorPage> createState() => _BankCardEditorPageState();
}

class _BankCardEditorPageState extends ConsumerState<BankCardEditorPage> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _noController = TextEditingController();
  final TextEditingController _ownerController = TextEditingController();
  final TextEditingController _remarkController = TextEditingController();
  final CommandIds _ids = CommandIds();

  int _cardType = BankCardType.debit;
  String? _explicitColorHex;
  String? _manualIconKey;
  int _cardAssetId = noRef;
  bool _loading = true;
  bool _busy = false;
  String? _error;

  bool get _editing => widget.cardId != null;

  static String? _sanitizeIconKeyForPreview(String? raw) {
    if (raw == null) return null;
    final cleaned = raw
        .replaceAll('|', '')
        .replaceAll(RegExp(r'[\s\x00-\x1F]'), '')
        .trim();
    if (cleaned.isEmpty || cleaned == assetTextIconPrefix) return null;
    return cleaned.length > 96 ? cleaned.substring(0, 96) : cleaned;
  }

  /// Non-throwing visual metadata encoder for live UI preview inside `build()`.
  String? _encodedCardColorMeta() {
    String? safeColor;
    final rawColor = _explicitColorHex?.trim();
    if (rawColor != null && rawColor.isNotEmpty) {
      try {
        safeColor = encodeBankCardVisualMeta(colorHex: rawColor);
      } on Object {
        safeColor = null;
      }
    }
    final safeIcon = _sanitizeIconKeyForPreview(_manualIconKey);
    if (safeIcon == null) return safeColor;
    try {
      return encodeBankCardVisualMeta(colorHex: safeColor, iconKey: safeIcon);
    } on Object {
      return safeColor;
    }
  }

  /// Strict visual metadata encoder validated during `_submit()`.
  String? _strictEncodedCardColorMeta() {
    final rawIcon = _manualIconKey?.trim();
    if (rawIcon != null && rawIcon.isNotEmpty) {
      if (rawIcon.contains('|') ||
          rawIcon.length > 96 ||
          RegExp(r'[\s\x00-\x1F]').hasMatch(rawIcon)) {
        throw const Failure(FailureCode.validation, '卡片图标标识无效');
      }
    }
    return encodeBankCardVisualMeta(
      colorHex: _explicitColorHex,
      iconKey: rawIcon,
    );
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      if (_editing) {
        final svc = await ref.read(bankCardServiceProvider.future);
        final card = await svc.getBankCard(widget.cardId!);
        if (card == null) {
          _error = '银行卡记录不存在或已删除';
        } else {
          final meta = tryParseBankCardVisualMeta(card.cardColor);
          _cardType = card.cardType;
          _nameController.text = card.cardName;
          _noController.text = formatCardNumberGrouped(card.cardNo);
          _ownerController.text = card.cardOwner;
          _remarkController.text = card.remark;
          _explicitColorHex = meta.colorHex;
          _manualIconKey = meta.iconKey;
          _cardAssetId = card.cardAssetId;
        }
      }
      if (widget.debugInitialIconKey != null) {
        _manualIconKey = widget.debugInitialIconKey;
      }
    } catch (e) {
      _error = safeMessage(e);
    }
    if (mounted) {
      setState(() => _loading = false);
    }
  }

  Future<void> _pickCardIcon() async {
    final safeInitialColor = parseCardColorOrNull(_explicitColorHex) == null
        ? null
        : _explicitColorHex?.trim();
    final picked = await showBankCardVisualPicker(
      context,
      initialIcon: _sanitizeIconKeyForPreview(_manualIconKey),
      initialColor: safeInitialColor,
      cardType: _cardType,
      previewName: _nameController.text.trim(),
    );
    if (picked == null || !mounted) return;
    setState(() {
      final chosenColor = picked.colorHex.trim();
      _explicitColorHex = chosenColor.isEmpty
          ? null
          : chosenColor.toUpperCase();
      if (picked.icon.isEmpty) {
        _manualIconKey = null;
      } else {
        _manualIconKey = picked.icon;
      }
    });
  }

  @override
  void dispose() {
    _nameController.dispose();
    _noController.dispose();
    _ownerController.dispose();
    _remarkController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final encodedCardColor = _strictEncodedCardColorMeta();
      final draft = BankCardDraft(
        cardType: _cardType,
        cardName: _nameController.text,
        cardNo: _noController.text,
        cardOwner: _ownerController.text,
        remark: _remarkController.text,
        cardColor: encodedCardColor,
        cardAssetId: _cardAssetId,
      );
      final svc = await ref.read(bankCardServiceProvider.future);
      final savedId = await svc.saveBankCard(
        commandId: _ids.forPayload(<Object?>[widget.cardId, ...draft.payload]),
        cardId: widget.cardId,
        draft: draft,
      );
      if (!mounted) return;
      Navigator.of(context).maybePop(savedId);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final assets = (ref.watch(assetsProvider).value ?? const <Asset>[])
        .where((a) => a.type != AssetType.debt)
        .toList();
    final validAssetId = assets.any((a) => a.id == _cardAssetId)
        ? _cardAssetId
        : noRef;
    final groupedPreview = formatCardNumberGrouped(_noController.text);

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    return PopScope(
      canPop: !_busy,
      child: DesktopModalEscapeScope(
        enabled: isPopupModal,
        child: Scaffold(
          key: const Key('bank_card_editor_page'),
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: Text(_editing ? '编辑银行卡' : '添加银行卡'),
            actions: buildModalAppBarActions(context, isModal: isPopupModal),
          ),
          bottomNavigationBar: SafeArea(
            child: Padding(
              padding: isDesktop
                  ? const EdgeInsets.fromLTRB(20, 8, 20, 14)
                  : const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: FilledButton(
                key: const Key('save_bank_card_button'),
                onPressed: _busy || _loading ? null : _submit,
                child: Text(_busy ? '保存中…' : '保存'),
              ),
            ),
          ),
          body: _loading
              ? const Loading()
              : Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 640),
                    child: ListView(
                      padding: isDesktop
                          ? const EdgeInsets.fromLTRB(20, 12, 20, 16)
                          : const EdgeInsets.all(16),
                      children: [
                        TallyFormCard(
                          title: '卡片信息',
                          spacing: 12,
                          children: [
                            SizedBox(
                              width: double.infinity,
                              child: SegmentedButton<int>(
                                showSelectedIcon: false,
                                style: const ButtonStyle(
                                  visualDensity: VisualDensity.compact,
                                  padding: WidgetStatePropertyAll(
                                    EdgeInsets.symmetric(horizontal: 12),
                                  ),
                                ),
                                segments: const [
                                  ButtonSegment<int>(
                                    value: BankCardType.debit,
                                    label: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        '储蓄卡',
                                        key: Key('bank_card_type_0'),
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                    ),
                                  ),
                                  ButtonSegment<int>(
                                    value: BankCardType.credit,
                                    label: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        '信用卡',
                                        key: Key('bank_card_type_1'),
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                    ),
                                  ),
                                ],
                                selected: {_cardType},
                                onSelectionChanged: _busy
                                    ? null
                                    : (s) =>
                                          setState(() => _cardType = s.first),
                              ),
                            ),
                            TextField(
                              key: const Key('bank_card_name_input'),
                              controller: _nameController,
                              enabled: !_busy,
                              maxLength: maxBankCardNameLength,
                              onChanged: (_) => setState(() {}),
                              decoration: const InputDecoration(
                                labelText: '银行与卡片名称（如：招商银行储蓄卡）',
                              ),
                            ),
                            Builder(
                              builder: (context) {
                                final theme = Theme.of(context);
                                final cardVisual = resolveBankCardVisual(
                                  cardColorMeta: _encodedCardColorMeta(),
                                  cardName: _nameController.text.trim(),
                                  cardType: _cardType,
                                );
                                final String? visualSubtitle;
                                if (cardVisual.isInstitutionMatched) {
                                  visualSubtitle =
                                      '${cardVisual.visual.label}（已按名称自动关联）';
                                } else if (cardVisual.manualIconKey != null) {
                                  visualSubtitle = cardVisual.visual.label;
                                } else if (cardVisual.visual.label == '银行卡' ||
                                    cardVisual.visual.label == '信用卡') {
                                  visualSubtitle = null;
                                } else {
                                  visualSubtitle = cardVisual.visual.label;
                                }
                                return Material(
                                  color: tallyNestedSurfaceColor(
                                    theme.colorScheme,
                                  ),
                                  elevation: 0,
                                  surfaceTintColor: Colors.transparent,
                                  borderRadius: BorderRadius.circular(
                                    kTallyNestedRadius,
                                  ),
                                  clipBehavior: Clip.antiAlias,
                                  child: InkWell(
                                    key: const Key(
                                      'bank_card_icon_picker_trigger',
                                    ),
                                    borderRadius: BorderRadius.circular(
                                      kTallyNestedRadius,
                                    ),
                                    onTap: _busy ? null : _pickCardIcon,
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 10,
                                      ),
                                      child: Row(
                                        children: [
                                          BankCardIconAvatar(
                                            cardColorMeta:
                                                _encodedCardColorMeta(),
                                            cardName: _nameController.text
                                                .trim(),
                                            cardType: _cardType,
                                            size: 38,
                                          ),
                                          const SizedBox(width: 12),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Text(
                                                  '银行行标',
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: theme
                                                      .textTheme
                                                      .bodyMedium,
                                                ),
                                                if (visualSubtitle != null)
                                                  Text(
                                                    visualSubtitle,
                                                    maxLines: 1,
                                                    softWrap: false,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: theme
                                                        .textTheme
                                                        .bodySmall
                                                        ?.copyWith(
                                                          color: theme
                                                              .colorScheme
                                                              .onSurfaceVariant,
                                                        ),
                                                  ),
                                              ],
                                            ),
                                          ),
                                          Icon(
                                            Icons.chevron_right_rounded,
                                            size: 20,
                                            color: theme
                                                .colorScheme
                                                .onSurfaceVariant,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                            TextField(
                              key: const Key('bank_card_no_input'),
                              controller: _noController,
                              enabled: !_busy,
                              keyboardType: TextInputType.number,
                              inputFormatters: <TextInputFormatter>[
                                FilteringTextInputFormatter.allow(
                                  RegExp(r'[0-9\s\-]'),
                                ),
                              ],
                              onChanged: (_) => setState(() {}),
                              decoration: const InputDecoration(
                                labelText: '银行卡号',
                                hintText: '支持输入或粘贴带空格/连字符的卡号',
                              ),
                            ),
                            if (groupedPreview.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(left: 4),
                                child: Text(
                                  groupedPreview,
                                  key: const Key('editor_grouped_preview'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.bodySmall
                                      ?.copyWith(
                                        color: Theme.of(
                                          context,
                                        ).colorScheme.onSurfaceVariant,
                                        fontFeatures: const <FontFeature>[
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        TallyFormCard(
                          title: '归属与备注',
                          spacing: 12,
                          children: [
                            TextField(
                              key: const Key('bank_card_owner_input'),
                              controller: _ownerController,
                              enabled: !_busy,
                              maxLength: maxBankCardOwnerLength,
                              decoration: const InputDecoration(
                                labelText: '持卡人（可选）',
                              ),
                            ),
                            TallySelectField<int>(
                              key: const Key('bank_card_asset_dropdown'),
                              label: '关联资产账户（可选）',
                              enabled: !_busy,
                              value: validAssetId,
                              options: [
                                const TallySelectOption<int>(
                                  value: noRef,
                                  label: '不关联账户',
                                ),
                                for (final a in assets)
                                  TallySelectOption<int>(
                                    value: a.id,
                                    label: a.name,
                                  ),
                              ],
                              onChanged: (v) =>
                                  setState(() => _cardAssetId = v),
                            ),
                            TextField(
                              key: const Key('bank_card_remark_input'),
                              controller: _remarkController,
                              enabled: !_busy,
                              maxLength: maxBankCardRemarkLength,
                              maxLines: 2,
                              decoration: const InputDecoration(
                                labelText: '开户支行 / 备注（可选）',
                              ),
                            ),
                          ],
                        ),
                        if (_error != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Text(
                              _error!,
                              key: const Key('bank_card_form_error'),
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.error,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
        ),
      ),
    );
  }
}
