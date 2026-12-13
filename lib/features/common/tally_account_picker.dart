import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart'
    show appSettingsProvider, databaseProvider, ledgerServiceProvider;
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/automation/url_scheme_service.dart'
    show filterVisibleCategories;
import '../../data/db/database.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/currency_rates.dart' show baseCurrency;
import '../assets/assets_page.dart'
    show AssetsPage, assetListDisplayPrefsProvider;
import 'catalog_icons.dart';
import 'desktop_modal_page.dart'
    show isActivePopupModalRoute, pushDesktopModalOrMaterialRoute;
import 'tally_form_fields.dart';

export '../../data/automation/url_scheme_service.dart'
    show filterVisibleCategories;

const _pickerUuid = Uuid();

/// Shows the unified account picker as a centered 18dp [Dialog] (`420x520`) on
/// desktop or a 20dp modal bottom sheet (`maxHeight: height * 0.65`) on mobile.
///
/// Preserves inline drag-to-reorder (`排序` / `完成`), `管理账户` navigation,
/// [AssetIconAvatar], currency/balance subtitle, and the `'默认'` badge.
///
/// When [onOpenManager] is omitted and the user taps `'管理账户'`, navigates to
/// `'/assets/manage'` via `GoRouter.maybeOf(context)` after closing the picker.
Future<({int? selectedId, bool openedManager, bool didReorder})>
showTallyAccountPickerSheetOrDialog(
  BuildContext context, {
  required String title,
  required List<Asset> assets,
  required int currentId,
  required bool allowNone,
  String noneLabel = '不选账户',
  int defaultAccountId = noRef,
  Future<void> Function(List<int> orderedIds)? onReorderPersist,
  Future<void> Function()? onOpenManager,
}) async {
  final useCenteredDialog = DesktopAdaptive.useCenteredModalDialog(context);
  var openedManager = false;
  var didReorder = false;

  Future<void> Function(List<int> orderedIds)? handleReorderPersist;
  if (onReorderPersist != null) {
    handleReorderPersist = (List<int> orderedIds) async {
      await onReorderPersist(orderedIds);
      didReorder = true;
    };
  }

  final int? chosen;
  if (useCenteredDialog) {
    chosen = await showDialog<int>(
      context: context,
      builder: (dialogCtx) {
        return Dialog(
          key: const Key('desktop-account-picker-dialog'),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
          ),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420, maxHeight: 520),
            child: _AccountPickerBody(
              title: title,
              initialAssets: assets,
              currentId: currentId,
              allowNone: allowNone,
              noneLabel: noneLabel,
              defaultAccountId: defaultAccountId,
              isDesktop: true,
              onSelect: (id) => Navigator.of(dialogCtx).pop(id),
              onOpenManager: () {
                openedManager = true;
                Navigator.of(dialogCtx).pop();
              },
              onClose: () => Navigator.of(dialogCtx).pop(),
              onReorderPersist: handleReorderPersist,
            ),
          ),
        );
      },
    );
  } else {
    chosen = await showModalBottomSheet<int>(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      sheetAnimationStyle: AnimationStyle.noAnimation,
      builder: (sheetCtx) {
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.65,
            ),
            child: _AccountPickerBody(
              title: title,
              initialAssets: assets,
              currentId: currentId,
              allowNone: allowNone,
              noneLabel: noneLabel,
              defaultAccountId: defaultAccountId,
              isDesktop: false,
              onSelect: (id) => Navigator.pop(sheetCtx, id),
              onOpenManager: () {
                openedManager = true;
                Navigator.pop(sheetCtx);
              },
              onReorderPersist: handleReorderPersist,
            ),
          ),
        );
      },
    );
  }

  if (!context.mounted) {
    return (
      selectedId: chosen,
      openedManager: openedManager,
      didReorder: didReorder,
    );
  }
  if (openedManager) {
    if (onOpenManager != null) {
      await onOpenManager();
    } else if (!isActivePopupModalRoute(context) &&
        GoRouter.maybeOf(context) != null) {
      await GoRouter.of(context).push<void>('/assets/manage');
    } else if (DesktopAdaptive.useCenteredModalDialog(context)) {
      await pushDesktopModalOrMaterialRoute<void>(
        context,
        maxWidth: 860,
        maxHeight: 740,
        child: const AssetsPage(standaloneManagement: true),
      );
    } else {
      await Navigator.of(context, rootNavigator: true).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const AssetsPage(standaloneManagement: true),
        ),
      );
    }
    return (selectedId: null, openedManager: true, didReorder: didReorder);
  }
  return (selectedId: chosen, openedManager: false, didReorder: didReorder);
}

class _AccountPickerBody extends StatefulWidget {
  const _AccountPickerBody({
    required this.title,
    required this.initialAssets,
    required this.currentId,
    required this.allowNone,
    required this.noneLabel,
    required this.defaultAccountId,
    required this.isDesktop,
    required this.onSelect,
    required this.onOpenManager,
    this.onClose,
    required this.onReorderPersist,
  });

  final String title;
  final List<Asset> initialAssets;
  final int currentId;
  final bool allowNone;
  final String noneLabel;
  final int defaultAccountId;
  final bool isDesktop;
  final ValueChanged<int> onSelect;
  final VoidCallback onOpenManager;
  final VoidCallback? onClose;
  final Future<void> Function(List<int> orderedIds)? onReorderPersist;

  @override
  State<_AccountPickerBody> createState() => _AccountPickerBodyState();
}

class _AccountPickerBodyState extends State<_AccountPickerBody> {
  late List<Asset> _items = List<Asset>.of(widget.initialAssets);
  bool _reordering = false;
  bool _savingOrder = false;

  bool _hasProviderScope(BuildContext context) {
    try {
      ProviderScope.containerOf(context, listen: false);
      return true;
    } on StateError {
      return false;
    }
  }

  String _subtitleOf(
    Asset a, {
    required bool hideGlobal,
    required Set<int> hiddenIds,
  }) {
    final ccy = normalizeCurrency(a.currency) ?? baseCurrency;
    final masked = hideGlobal || hiddenIds.contains(a.id);
    final bal = masked ? '***' : Money.minor(a.balanceMinor).decimal;
    if (a.type == AssetType.credit) {
      return '信用账户 · $ccy · $bal';
    }
    return '$ccy · $bal';
  }

  Widget _buildAccountTitle(BuildContext ctx, Asset a) {
    final isDefault =
        widget.defaultAccountId != noRef &&
        a.id == widget.defaultAccountId &&
        a.status == AssetStatus.active &&
        a.type != AssetType.debt;
    if (!isDefault) {
      return Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis);
    }
    final itemCs = Theme.of(ctx).colorScheme;
    return Row(
      children: [
        Flexible(
          child: Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        const SizedBox(width: 6),
        Container(
          key: Key('account-default-badge-${a.id}'),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
          decoration: BoxDecoration(
            color: itemCs.secondaryContainer,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            '默认',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: itemCs.onSecondaryContainer,
              height: 1.2,
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _handleReorder(int oldIndex, int newIndex) async {
    final persist = widget.onReorderPersist;
    if (persist == null ||
        oldIndex < 0 ||
        oldIndex >= _items.length ||
        newIndex < 0 ||
        newIndex >= _items.length ||
        oldIndex == newIndex) {
      return;
    }
    final previous = List<Asset>.of(_items);
    final updated = List<Asset>.of(_items);
    final moved = updated.removeAt(oldIndex);
    updated.insert(newIndex, moved);
    setState(() {
      _items = updated;
      _savingOrder = true;
    });
    try {
      await persist([for (final a in updated) a.id]);
    } catch (e) {
      if (!mounted) return;
      setState(() => _items = previous);
      final msg = e is Failure ? e.message : '操作未完成，请重试。';
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text(msg)));
    } finally {
      if (mounted) {
        setState(() => _savingOrder = false);
      }
    }
  }

  Widget _buildListArea(
    BuildContext context, {
    required ColorScheme cs,
    required double avatarSize,
    required bool hideGlobal,
    required Set<int> hiddenIds,
  }) {
    if (_reordering) {
      return ReorderableListView.builder(
        key: const Key('account-picker-reorder-list'),
        shrinkWrap: true,
        buildDefaultDragHandles: false,
        padding: widget.isDesktop
            ? const EdgeInsets.symmetric(horizontal: 8, vertical: 6)
            : EdgeInsets.zero,
        onReorderStart: (_) {
          if (!widget.isDesktop) {
            HapticFeedback.selectionClick();
          }
        },
        proxyDecorator: (child, index, animation) => Material(
          elevation: 6,
          color: cs.surface,
          borderRadius: BorderRadius.circular(12),
          clipBehavior: Clip.antiAlias,
          child: child,
        ),
        itemCount: _items.length,
        onReorderItem: (oldIndex, newIndex) =>
            unawaited(_handleReorder(oldIndex, newIndex)),
        itemBuilder: (ctx, index) {
          final a = _items[index];
          final dragHandle = ReorderableDragStartListener(
            index: index,
            child: MouseRegion(
              cursor: SystemMouseCursors.grab,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                child: Icon(
                  Icons.drag_handle_rounded,
                  key: Key('account-picker-drag-${a.id}'),
                  size: 20,
                  color: cs.outline,
                ),
              ),
            ),
          );
          final tile = ListTile(
            shape: widget.isDesktop
                ? RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  )
                : null,
            leading: AssetIconAvatar(
              iconKey: a.icon,
              colorHex: a.color,
              name: a.name,
              assetType: a.type,
              subType: a.subType,
              size: avatarSize,
              selected: widget.currentId == a.id,
            ),
            title: _buildAccountTitle(ctx, a),
            subtitle: Text(
              _subtitleOf(a, hideGlobal: hideGlobal, hiddenIds: hiddenIds),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12),
            ),
            trailing: dragHandle,
          );
          if (widget.isDesktop) {
            return KeyedSubtree(
              key: ValueKey('picker-account-item-${a.id}'),
              child: tile,
            );
          }
          return ReorderableDelayedDragStartListener(
            key: ValueKey('picker-account-item-${a.id}'),
            index: index,
            child: tile,
          );
        },
      );
    }

    return ListView(
      shrinkWrap: true,
      padding: widget.isDesktop
          ? const EdgeInsets.symmetric(horizontal: 8, vertical: 6)
          : EdgeInsets.zero,
      children: [
        if (widget.allowNone)
          ListTile(
            shape: widget.isDesktop
                ? RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  )
                : null,
            leading: Container(
              width: avatarSize,
              height: avatarSize,
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest,
                shape: BoxShape.circle,
              ),
              alignment: Alignment.center,
              child: Icon(
                Icons.remove_circle_outline_rounded,
                size: 18,
                color: cs.onSurfaceVariant,
              ),
            ),
            title: Text(widget.noneLabel),
            trailing: widget.currentId == noRef
                ? Icon(Icons.check_rounded, color: cs.primary)
                : null,
            onTap: () => widget.onSelect(noRef),
          ),
        for (final a in _items)
          ListTile(
            key: ValueKey('picker-account-row-${a.id}'),
            shape: widget.isDesktop
                ? RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  )
                : null,
            leading: AssetIconAvatar(
              iconKey: a.icon,
              colorHex: a.color,
              name: a.name,
              assetType: a.type,
              subType: a.subType,
              size: avatarSize,
              selected: widget.currentId == a.id,
            ),
            title: _buildAccountTitle(context, a),
            subtitle: Text(
              _subtitleOf(a, hideGlobal: hideGlobal, hiddenIds: hiddenIds),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12),
            ),
            trailing: widget.currentId == a.id
                ? Icon(Icons.check_rounded, color: cs.primary)
                : null,
            onTap: () => widget.onSelect(a.id),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final canReorder = widget.onReorderPersist != null && _items.length >= 2;
    final avatarSize = widget.isDesktop ? 34.0 : 36.0;
    final hasScope = _hasProviderScope(context);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: widget.isDesktop
              ? const EdgeInsets.fromLTRB(20, 14, 10, 10)
              : const EdgeInsets.fromLTRB(16, 0, 12, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: widget.isDesktop
                      ? theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        )
                      : theme.textTheme.titleMedium,
                ),
              ),
              if (canReorder)
                TextButton(
                  key: const Key('toggle-account-picker-reorder-btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: _savingOrder
                      ? null
                      : () => setState(() => _reordering = !_reordering),
                  child: Text(_reordering ? '完成' : '排序'),
                ),
              TextButton.icon(
                key: const Key('manage-assets-sheet-btn'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                onPressed: _savingOrder ? null : widget.onOpenManager,
                icon: const Icon(Icons.settings_outlined, size: 16),
                label: const Text('管理账户'),
              ),
              if (widget.isDesktop && widget.onClose != null) ...[
                const SizedBox(width: 8),
                CloseButton(onPressed: widget.onClose),
              ],
            ],
          ),
        ),
        if (widget.isDesktop) const SizedBox(height: 4),
        Flexible(
          child: hasScope
              ? Consumer(
                  builder: (ctx, ref, _) {
                    final hasSettings =
                        ref.exists(databaseProvider) ||
                        ref.exists(appSettingsProvider);
                    final hideGlobal = hasSettings
                        ? (ref
                                  .watch(appSettingsProvider)
                                  .value
                                  ?.hideAssetMoney ??
                              false)
                        : false;
                    final hasDisplayPrefs =
                        ref.exists(databaseProvider) ||
                        ref.exists(assetListDisplayPrefsProvider);
                    final hiddenIds = hasDisplayPrefs
                        ? (ref
                                  .watch(assetListDisplayPrefsProvider)
                                  .value
                                  ?.hiddenAmountAssetIds ??
                              const <int>{})
                        : const <int>{};
                    return _buildListArea(
                      ctx,
                      cs: cs,
                      avatarSize: avatarSize,
                      hideGlobal: hideGlobal,
                      hiddenIds: hiddenIds,
                    );
                  },
                )
              : _buildListArea(
                  context,
                  cs: cs,
                  avatarSize: avatarSize,
                  hideGlobal: false,
                  hiddenIds: const <int>{},
                ),
        ),
      ],
    );
  }
}

const String _defaultAccountNoneLabel = '不指定账户';

/// Account selector field backed by [TallySelectField] and
/// [showTallyAccountPickerSheetOrDialog], displaying the selected account's
/// [AssetIconAvatar] and opening the full account picker sheet/dialog.
class TallyAccountSelectField extends ConsumerStatefulWidget {
  const TallyAccountSelectField({
    super.key,
    this.label,
    this.helperText,
    this.errorText,
    required this.assets,
    required this.value,
    required this.onChanged,
    this.allowNone = true,
    this.noneLabel = _defaultAccountNoneLabel,
    this.defaultAccountId = noRef,
    this.sheetTitle,
    this.enabled = true,
    this.isDense = false,
  });

  final String? label;
  final String? helperText;
  final String? errorText;
  final List<Asset> assets;
  final int? value;
  final ValueChanged<int?> onChanged;
  final bool allowNone;
  final String noneLabel;
  final int defaultAccountId;
  final String? sheetTitle;
  final bool enabled;
  final bool isDense;

  @override
  ConsumerState<TallyAccountSelectField> createState() =>
      _TallyAccountSelectFieldState();
}

class _TallyAccountSelectFieldState
    extends ConsumerState<TallyAccountSelectField> {
  Asset? _findSelectedAsset() {
    final targetId = widget.value;
    if (targetId == null) return null;
    for (final a in widget.assets) {
      if (a.id == targetId) return a;
    }
    return null;
  }

  Future<void> _openPicker() async {
    final selectedAsset = _findSelectedAsset();
    final result = await showTallyAccountPickerSheetOrDialog(
      context,
      title: widget.sheetTitle ?? widget.label ?? '选择账户',
      assets: widget.assets,
      currentId: selectedAsset?.id ?? noRef,
      allowNone: widget.allowNone,
      noneLabel: widget.noneLabel,
      defaultAccountId: widget.defaultAccountId,
      onReorderPersist: (orderedIds) async {
        final service = await ref.read(ledgerServiceProvider.future);
        await service.reorderAssets(
          commandId: _pickerUuid.v4(),
          orderedAssetIds: orderedIds,
        );
      },
    );
    if (!mounted) return;
    final chosen = result.selectedId;
    if (chosen != null) {
      widget.onChanged(chosen == noRef ? null : chosen);
    }
  }

  @override
  Widget build(BuildContext context) {
    final selectedAsset = _findSelectedAsset();
    final leading = selectedAsset != null
        ? AssetIconAvatar(
            iconKey: selectedAsset.icon,
            colorHex: selectedAsset.color,
            name: selectedAsset.name,
            assetType: selectedAsset.type,
            subType: selectedAsset.subType,
            size: 26,
            selected: false,
          )
        : null;
    final emptyPlaceholder =
        !widget.allowNone && widget.noneLabel == _defaultAccountNoneLabel
        ? '请选择账户'
        : widget.noneLabel;

    return TallySelectField<int?>(
      label: widget.label,
      helperText: widget.helperText,
      errorText: widget.errorText,
      leading: leading,
      displayText:
          selectedAsset?.name ?? (widget.allowNone ? widget.noneLabel : null),
      hintText: selectedAsset == null && !widget.allowNone
          ? emptyPlaceholder
          : null,
      enabled: widget.enabled,
      isDense: widget.isDense,
      onCustomTap: widget.enabled ? () => unawaited(_openPicker()) : null,
    );
  }
}

class _NoneCategoryIcon extends StatelessWidget {
  const _NoneCategoryIcon();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: Icon(
        Icons.remove_circle_outline_rounded,
        size: 16,
        color: scheme.onSurfaceVariant,
      ),
    );
  }
}

/// Builds hierarchically ordered [TallySelectOption] entries for [categories],
/// pairing each top-level category (`parentCatId <= 0`) with its direct
/// subcategories and attaching a [CategoryIconAvatar] leading badge.
List<TallySelectOption<int>> buildCategorySelectOptions(
  List<RecordCategory> categories,
) {
  final visible = filterVisibleCategories(categories);
  final byId = <int, RecordCategory>{for (final c in visible) c.id: c};
  final topLevel = <RecordCategory>[];
  final childrenByParent = <int, List<RecordCategory>>{};
  for (final c in visible) {
    if (c.parentCatId <= 0) {
      topLevel.add(c);
    } else {
      childrenByParent
          .putIfAbsent(c.parentCatId, () => <RecordCategory>[])
          .add(c);
    }
  }

  final ordered = <RecordCategory>[];
  final visited = <int>{};
  for (final parent in topLevel) {
    if (visited.add(parent.id)) {
      ordered.add(parent);
    }
    final children = childrenByParent[parent.id];
    if (children != null) {
      for (final child in children) {
        if (visited.add(child.id)) {
          ordered.add(child);
        }
      }
    }
  }

  return <TallySelectOption<int>>[
    for (final c in ordered)
      () {
        final parent = c.parentCatId > 0 ? byId[c.parentCatId] : null;
        final colorHex = (c.colorFill != null && c.colorFill!.trim().isNotEmpty)
            ? c.colorFill
            : parent?.colorFill;
        return TallySelectOption<int>(
          value: c.id,
          label: parent != null && parent.id != c.id
              ? '${parent.name} · ${c.name}'
              : c.name,
          searchKeywords: '${parent?.name ?? ''} ${c.name}',
          leading: CategoryIconAvatar(
            iconKey: c.icon,
            parentIconKey: parent?.icon,
            colorHex: colorHex,
            name: c.name,
            type: c.type,
            size: 28,
            selected: false,
          ),
        );
      }(),
  ];
}

/// Builds nullable [TallySelectOption] entries for [categories] with a leading
/// `null` option labeled [noneLabel].
List<TallySelectOption<int?>> buildNullableCategorySelectOptions(
  List<RecordCategory> categories, {
  String noneLabel = '不指定分类',
}) {
  final base = buildCategorySelectOptions(categories);
  return <TallySelectOption<int?>>[
    TallySelectOption<int?>(
      value: null,
      label: noneLabel,
      leading: const _NoneCategoryIcon(),
      showLeadingInField: false,
    ),
    for (final opt in base)
      TallySelectOption<int?>(
        value: opt.value,
        label: opt.label,
        subtitle: opt.subtitle,
        leading: opt.leading,
        showLeadingInField: opt.showLeadingInField,
        searchKeywords: opt.searchKeywords,
        enabled: opt.enabled,
        optionKey: opt.optionKey,
      ),
  ];
}
