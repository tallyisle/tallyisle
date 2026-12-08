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

/// Create / edit page for a Wish (`F-014`).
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

  DateTime? _targetDate;
  String? _selectedIcon = 'star';
  int? _existingSort;

  bool _loading = true;
  bool _busy = false;
  String? _error;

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
    setState(() {
      _busy = true;
      _error = null;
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
        if (_error != null) ...[
          Container(
            key: const Key('wish_editor_error'),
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
          const SizedBox(height: 16),
        ],
        TallyFormCard(
          title: '心愿信息',
          spacing: 12,
          children: [
            TextField(
              key: const Key('wish_content_input'),
              controller: _contentCtrl,
              maxLength: maxWishContentLength,
              decoration: const InputDecoration(
                labelText: '心愿内容',
                hintText: '例如：降噪耳机、海岛旅行',
              ),
            ),
            TextField(
              key: const Key('wish_amount_input'),
              controller: _amountCtrl,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: const InputDecoration(
                labelText: '目标金额（元）',
                prefixText: '¥ ',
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
            Material(
              color: tallyNestedSurfaceColor(theme.colorScheme),
              elevation: 0,
              surfaceTintColor: Colors.transparent,
              borderRadius: BorderRadius.circular(kTallyNestedRadius),
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.event_outlined,
                      size: 20,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '目标日期（可选）',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _targetDate == null
                                ? '未设置'
                                : formatDate(_targetDate!),
                            key: const Key('wish_target_date_text'),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (_targetDate != null)
                      IconButton(
                        key: const Key('wish_clear_target_date'),
                        visualDensity: VisualDensity.compact,
                        tooltip: '清除目标日期',
                        onPressed: () => setState(() => _targetDate = null),
                        icon: const Icon(Icons.clear, size: 18),
                      ),
                    const SizedBox(width: 4),
                    TallySoftButton(
                      key: const Key('wish_pick_target_date'),
                      compact: true,
                      onPressed: _pickTargetDate,
                      child: Text(_targetDate == null ? '选择日期' : '修改'),
                    ),
                  ],
                ),
              ),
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
              : SafeArea(
                  child: Padding(
                    padding: isDesktop
                        ? const EdgeInsets.fromLTRB(20, 8, 20, 14)
                        : const EdgeInsets.fromLTRB(16, 8, 16, 16),
                    child: FilledButton.icon(
                      key: const Key('save_wish_button'),
                      onPressed: _busy ? null : _save,
                      icon: const Icon(Icons.check),
                      label: Text(_busy ? '保存中…' : '保存心愿'),
                    ),
                  ),
                ),
        ),
      ),
    );
  }
}
