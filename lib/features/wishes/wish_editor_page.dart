import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../core/failure.dart';
import '../../domain/rules/wish_note_rules.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'wish_providers.dart';

const _uuid = Uuid();

/// Create / edit page for a Wish (`docs/modules/wish-and-note.md` R1..R4).
class WishEditorPage extends ConsumerStatefulWidget {
  const WishEditorPage({this.wishId, super.key});

  final String? wishId;

  @override
  ConsumerState<WishEditorPage> createState() => _WishEditorPageState();
}

class _WishEditorPageState extends ConsumerState<WishEditorPage> {
  final _contentCtrl = TextEditingController();
  final _amountCtrl = TextEditingController(text: '0.00');
  final _ids = CommandIds();

  final _contentFieldKey = GlobalKey();
  final _amountFieldKey = GlobalKey();

  DateTime? _targetDate;
  String? _selectedIcon = 'star';
  int? _existingSort;

  bool _loading = true;
  bool _busy = false;
  String? _error;
  String? _contentError;
  String? _amountError;

  bool get _editing => widget.wishId != null;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!_editing) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    try {
      final service = await ref.read(wishServiceProvider.future);
      final existing = await service.getWish(widget.wishId!);
      if (existing == null) {
        throw const Failure(FailureCode.conflict, '心愿不存在或已删除');
      }
      _contentCtrl.text = existing.content;
      _amountCtrl.text = formatMinor(existing.valueMinor);
      _existingSort = existing.sort;
      _selectedIcon = existing.icon;
      if (existing.targetDate > 0) {
        final dt = DateTime.fromMillisecondsSinceEpoch(existing.targetDate);
        _targetDate = DateTime(dt.year, dt.month, dt.day);
      } else {
        _targetDate = null;
      }
    } catch (e) {
      _error = safeMessage(e);
    }
    if (mounted) setState(() => _loading = false);
  }

  @override
  void dispose() {
    _contentCtrl.dispose();
    _amountCtrl.dispose();
    super.dispose();
  }

  String _selectedIconLabel() {
    final key = _selectedIcon?.trim();
    if (key != null && key.isNotEmpty) {
      for (final opt in presetWishIcons) {
        if (opt.key == key) return opt.label;
      }
      return '默认图标';
    }
    return presetWishIcons.first.label;
  }

  Future<void> _pickIcon() async {
    final picked = await showTallyAdaptiveSheetOrDialog<String>(
      context: context,
      builder: (sheetCtx) {
        final theme = Theme.of(sheetCtx);
        final scheme = theme.colorScheme;
        return TallyModalScaffold(
          title: '选择心愿图标',
          body: GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 4,
              mainAxisSpacing: 10,
              crossAxisSpacing: 10,
              childAspectRatio: 1.05,
            ),
            itemCount: presetWishIcons.length,
            itemBuilder: (_, index) {
              final option = presetWishIcons[index];
              final selected = _selectedIcon == option.key;
              return Material(
                color: selected
                    ? tallySoftButtonFillColor(scheme)
                    : tallyNestedSurfaceColor(scheme),
                borderRadius: BorderRadius.circular(kTallyNestedRadius),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: Key('wish_icon_chip_${option.key}'),
                  borderRadius: BorderRadius.circular(kTallyNestedRadius),
                  onTap: () => Navigator.of(sheetCtx).pop(option.key),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        wishIconData(option.key),
                        size: 22,
                        color: selected
                            ? scheme.onPrimaryContainer
                            : scheme.onSurfaceVariant,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        option.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: selected
                              ? scheme.onPrimaryContainer
                              : scheme.onSurface,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        );
      },
    );
    if (picked != null && mounted) {
      setState(() => _selectedIcon = picked);
    }
  }

  Future<void> _pickTargetDate() async {
    final now = DateTime.now();
    final initial = _targetDate ?? DateTime(now.year, now.month, now.day);
    final picked = await showTallyDatePickerSheetOrDialog(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100, 12, 31),
    );
    if (picked != null && mounted) {
      setState(() {
        _targetDate = DateTime(picked.year, picked.month, picked.day);
      });
    }
  }

  Future<void> _save() async {
    if (_busy) return;

    String? contentErr;
    String? amountErr;
    String? firstBanner;
    final errorKeys = <GlobalKey>[];

    final trimmedContent = _contentCtrl.text.trim();
    final contentLen = trimmedContent.runes.length;
    if (contentLen == 0) {
      contentErr = '必填项';
      firstBanner ??= '请输入心愿内容';
      errorKeys.add(_contentFieldKey);
    } else if (contentLen > maxWishContentLength) {
      contentErr = '不能超过 $maxWishContentLength 个字符';
      firstBanner ??= '心愿内容不能超过 $maxWishContentLength 个字符';
      errorKeys.add(_contentFieldKey);
    }

    try {
      parseWishAmount(_amountCtrl.text);
    } on Failure catch (f) {
      amountErr = '请输入有效非负金额';
      firstBanner ??= f.message;
      errorKeys.add(_amountFieldKey);
    }

    if (firstBanner != null) {
      setState(() {
        _contentError = contentErr;
        _amountError = amountErr;
        _error = firstBanner;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          scrollToFirstFormError(errorKeys);
        }
      });
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
      _contentError = null;
      _amountError = null;
    });
    try {
      final value = parseWishAmount(_amountCtrl.text);
      final resolvedSort = _editing ? _existingSort : 0;
      final targetMs = _targetDate == null
          ? unsetWishTargetDate
          : DateTime(
              _targetDate!.year,
              _targetDate!.month,
              _targetDate!.day,
            ).millisecondsSinceEpoch;

      final service = await ref.read(wishServiceProvider.future);
      final payload = [
        _editing ? 'edit' : 'new',
        widget.wishId,
        _contentCtrl.text,
        value.toJson(),
        targetMs,
        _selectedIcon,
        resolvedSort,
      ];
      final commandId = _ids.forPayload(payload);

      if (_editing) {
        await service.updateWish(
          commandId: commandId,
          id: widget.wishId!,
          content: _contentCtrl.text,
          value: value,
          targetDate: targetMs,
          icon: _selectedIcon,
          sort: resolvedSort,
        );
      } else {
        await service.createWish(
          commandId: commandId,
          content: _contentCtrl.text,
          value: value,
          targetDate: targetMs,
          icon: _selectedIcon,
          sort: resolvedSort,
        );
      }
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        setState(() => _error = safeMessage(e));
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _deleteCurrent() async {
    if (!_editing || _busy) return;
    final ok = await confirm(
      context,
      title: '确认删除此心愿？',
      message: '删除后不可恢复。',
      ok: '删除',
    );
    if (!ok || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final service = await ref.read(wishServiceProvider.future);
      await service.deleteWish(commandId: _uuid.v4(), id: widget.wishId!);
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final formBody = ListView(
      padding: isDesktop
          ? const EdgeInsets.fromLTRB(20, 12, 20, 16)
          : const EdgeInsets.all(16),
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TallyFormCard(
              title: '心愿信息',
              spacing: 12,
              children: [
                KeyedSubtree(
                  key: _contentFieldKey,
                  child: TextField(
                    key: const Key('wish_content_input'),
                    controller: _contentCtrl,
                    maxLength: maxWishContentLength,
                    onChanged: (_) {
                      if (_contentError != null || _error != null) {
                        setState(() {
                          _contentError = null;
                          _error = null;
                        });
                      }
                    },
                    decoration: InputDecoration(
                      labelText: '心愿内容',
                      hintText: '例如：降噪耳机、海岛旅行',
                      errorText: _contentError,
                    ),
                  ),
                ),
                KeyedSubtree(
                  key: _amountFieldKey,
                  child: TextField(
                    key: const Key('wish_amount_input'),
                    controller: _amountCtrl,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    onChanged: (_) {
                      if (_amountError != null || _error != null) {
                        setState(() {
                          _amountError = null;
                          _error = null;
                        });
                      }
                    },
                    decoration: InputDecoration(
                      labelText: '目标金额（元）',
                      prefixText: '¥ ',
                      errorText: _amountError,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TallyFormCard(
              title: '图标与目标日期',
              spacing: 12,
              children: [
                TallyFormTile(
                  tileKey: const Key('wish_icon_picker_trigger'),
                  leading: Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: tallySoftButtonFillColor(theme.colorScheme),
                      shape: BoxShape.circle,
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      wishIconData(_selectedIcon),
                      size: 18,
                      color: theme.colorScheme.onPrimaryContainer,
                    ),
                  ),
                  title: '心愿图标',
                  subtitle: _selectedIconLabel(),
                  onTap: _pickIcon,
                ),
                TallyDateFormField(
                  key: const Key('wish_pick_target_date'),
                  label: '目标日期（可选）',
                  valueText: _targetDate == null
                      ? null
                      : formatDate(_targetDate!),
                  valueTextKey: const Key('wish_target_date_text'),
                  placeholder: '未设置',
                  enabled: !_busy,
                  onTap: _pickTargetDate,
                  clearButtonKey: const Key('wish_clear_target_date'),
                  clearTooltip: '清除目标日期',
                  onClear: _targetDate == null
                      ? null
                      : () => setState(() => _targetDate = null),
                ),
              ],
            ),
          ],
        ),
      ],
    );

    final isPopupModal = isCenteredModalPopupRoute(context);
    return PopScope(
      canPop: !_busy,
      child: DesktopModalEscapeScope(
        enabled: isPopupModal,
        child: Scaffold(
          key: const Key('wish_editor_page'),
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: Text(_editing ? '编辑心愿' : '新建心愿'),
            actions: buildModalAppBarActions(
              context,
              isModal: isPopupModal,
              actions: [
                if (_editing)
                  IconButton(
                    key: const Key('editor_delete_wish'),
                    tooltip: '删除心愿',
                    onPressed: _busy ? null : _deleteCurrent,
                    icon: const Icon(Icons.delete_outline),
                  ),
              ],
            ),
          ),
          body: _loading
              ? const Loading()
              : (isDesktop
                    ? Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 640),
                          child: formBody,
                        ),
                      )
                    : formBody),
          bottomNavigationBar: _loading
              ? null
              : TallyEditorBottomBar(
                  isDesktop: isDesktop,
                  onSave: _save,
                  busy: _busy,
                  saveLabel: '保存心愿',
                  saveButtonKey: const Key('save_wish_button'),
                  errorText: _error,
                  errorKey: const Key('wish_editor_error'),
                ),
        ),
      ),
    );
  }
}
