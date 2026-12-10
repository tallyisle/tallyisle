import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/budget_rules.dart';
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'budget_providers.dart';

const _specialBudgetEditorUuid = Uuid();

/// Modal editor page for creating or editing a Special Budget (`budget_type == 3`).
///
/// Follows the borderless 16dp [TallyFormCard] + 12dp [TallyDateFormField] /
/// [TallyMultiSelectField] design language (`docs/UI_GUIDE.md` §2).
class SpecialBudgetEditorPage extends ConsumerStatefulWidget {
  const SpecialBudgetEditorPage({
    super.key,
    required this.bookId,
    this.existing,
  });

  final int bookId;
  final Budget? existing;

  @override
  ConsumerState<SpecialBudgetEditorPage> createState() =>
      _SpecialBudgetEditorPageState();
}

class _SpecialBudgetEditorPageState
    extends ConsumerState<SpecialBudgetEditorPage> {
  final _nameCtrl = TextEditingController();
  final _amountCtrl = TextEditingController();
  final _remarkCtrl = TextEditingController();
  final _commandIds = CommandIds();

  String? _startDate;
  String? _endDate;
  Set<int> _selectedCatIds = <int>{};
  Set<String> _selectedTagIds = <String>{};
  bool _archived = false;
  bool _busy = false;
  String? _error;

  bool get _editing => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    if (existing != null) {
      final meta = SpecialBudgetMeta.fromBudgetRow(
        extraInfo: existing.extraInfo,
        remark: existing.remark,
        section: existing.section,
      );
      _nameCtrl.text = meta.name;
      _amountCtrl.text = formatMinor(existing.amountMinor);
      _remarkCtrl.text = existing.remark ?? '';
      _startDate = meta.startDate;
      _endDate = meta.endDate;
      _selectedCatIds = Set<int>.of(meta.categoryIds);
      _selectedTagIds = Set<String>.of(meta.tagIds);
      _archived = meta.archived;
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _amountCtrl.dispose();
    _remarkCtrl.dispose();
    super.dispose();
  }

  DateTime _parseOrToday(String? dateKey) {
    final parts = parseSpecialBudgetDateParts(dateKey);
    if (parts != null) {
      return DateTime(parts.year, parts.month, parts.day);
    }
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }

  Future<void> _pickDate({required bool isStart}) async {
    final initial = isStart
        ? _parseOrToday(_startDate)
        : _parseOrToday(_endDate ?? _startDate);
    final firstYear = initial.year < 2000 ? initial.year : 2000;
    final lastYear = initial.year > 2100 ? initial.year : 2100;
    final picked = await showTallyDatePickerSheetOrDialog(
      context: context,
      initialDate: initial,
      firstDate: DateTime(firstYear, 1, 1),
      lastDate: DateTime(lastYear, 12, 31),
    );
    if (picked == null || !mounted) return;
    final formatted = formatSpecialBudgetDateKey(picked);
    setState(() {
      _error = null;
      if (isStart) {
        _startDate = formatted;
        if (_endDate != null && _endDate!.compareTo(formatted) < 0) {
          _endDate = formatted;
        }
      } else {
        _endDate = formatted;
      }
    });
  }

  List<TallySelectOption<int>> _buildExpenseCategoryOptions(
    List<RecordCategory> allBookCategories,
  ) {
    final eligible = <RecordCategory>[
      for (final c in allBookCategories)
        if (c.type == RecordDirection.expense &&
            (!c.isHide || _selectedCatIds.contains(c.id)))
          c,
    ];
    final byId = <int, RecordCategory>{for (final c in eligible) c.id: c};
    final topLevel = <RecordCategory>[];
    final childrenByParent = <int, List<RecordCategory>>{};
    for (final c in eligible) {
      if (c.parentCatId <= 0 || !byId.containsKey(c.parentCatId)) {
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
          final colorHex =
              (c.colorFill != null && c.colorFill!.trim().isNotEmpty)
              ? c.colorFill
              : parent?.colorFill;
          final labelBase = parent != null && parent.id != c.id
              ? '${parent.name} · ${c.name}'
              : c.name;
          final label = c.isHide ? '$labelBase（已隐藏）' : labelBase;
          return TallySelectOption<int>(
            value: c.id,
            label: label,
            subtitle:
                c.parentCatId <= 0 &&
                    (childrenByParent[c.id]?.isNotEmpty ?? false)
                ? '包含下属二级分类'
                : null,
            searchKeywords: '${parent?.name ?? ''} ${c.name}',
            optionKey: Key('special_budget_cat_option_${c.id}'),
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

  List<TallySelectOption<String>> _buildTagOptions(List<Tag> allTags) {
    final visibleTags = <Tag>[
      for (final t in allTags)
        if (!t.hidden || _selectedTagIds.contains(t.tagId)) t,
    ];
    final byId = <String, Tag>{for (final t in visibleTags) t.tagId: t};
    final allById = <String, Tag>{for (final t in allTags) t.tagId: t};
    final rootTags = <Tag>[];
    final childrenByParent = <String, List<Tag>>{};

    for (final t in visibleTags) {
      final p = t.parentTagId?.trim();
      final hasParent =
          p != null &&
          p.isNotEmpty &&
          p != '-1' &&
          p != t.tagId &&
          byId.containsKey(p);
      if (hasParent) {
        childrenByParent.putIfAbsent(p, () => <Tag>[]).add(t);
      } else {
        rootTags.add(t);
      }
    }

    final options = <TallySelectOption<String>>[];
    for (final root in rootTags) {
      final children = childrenByParent[root.tagId] ?? const <Tag>[];
      final isGroup = root.parent == 1 || children.isNotEmpty;
      options.add(
        TallySelectOption<String>(
          value: root.tagId,
          label: '#${root.name}',
          subtitle: isGroup && children.isNotEmpty
              ? '标签组（包含 ${children.length} 个子标签）'
              : null,
          searchKeywords: root.name,
          optionKey: Key('special_budget_tag_option_${root.tagId}'),
        ),
      );
      for (final child in children) {
        options.add(
          TallySelectOption<String>(
            value: child.tagId,
            label: '#${root.name} · ${child.name}',
            searchKeywords: '${root.name} ${child.name}',
            optionKey: Key('special_budget_tag_option_${child.tagId}'),
          ),
        );
      }
    }

    for (final selectedId in _selectedTagIds) {
      if (!allById.containsKey(selectedId)) {
        options.add(
          TallySelectOption<String>(
            value: selectedId,
            label: '原关联标签（已删除）',
            subtitle: '取消勾选后可重新选择有效标签',
            optionKey: Key('special_budget_tag_option_$selectedId'),
          ),
        );
      }
    }

    return options;
  }

  Future<void> _confirmDelete() async {
    final existing = widget.existing;
    if (existing == null || _busy) return;
    final confirmed = await showTallyConfirmSheetOrDialog(
      context,
      title: '删除专项预算？',
      message: '删除后该专项预算不可恢复，已记账单不受影响。',
      okLabel: '删除',
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final service = await ref.read(budgetServiceProvider.future);
      await service.deleteBudget(
        commandId: _commandIds.forPayload([
          'del-special-budget',
          existing.id,
          _specialBudgetEditorUuid.v4(),
        ]),
        budgetId: existing.id,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (!mounted) return;
      Navigator.of(context).pop();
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

  Future<void> _submit(Set<int> validBookExpenseCatIds) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final trimmedName = _nameCtrl.text.trim();
      if (trimmedName.isEmpty) {
        throw const Failure(FailureCode.validation, '请输入专项名称');
      }
      if (trimmedName.runes.length > 40) {
        throw const Failure(FailureCode.validation, '专项名称不能超过 40 个字');
      }
      final rawAmount = _amountCtrl.text.trim();
      if (rawAmount.isEmpty) {
        throw const Failure(FailureCode.validation, '请输入预算金额');
      }
      final parsedMoney = Money.parse(rawAmount, rounding: RoundingMode.halfUp);
      if (parsedMoney.units <= BigInt.zero) {
        throw const Failure(FailureCode.validation, '预算金额须大于 0');
      }
      final startDate = _startDate;
      if (startDate == null || startDate.isEmpty) {
        throw const Failure(FailureCode.validation, '请选择开始日期');
      }
      final endDate = _endDate;
      if (endDate != null && endDate.compareTo(startDate) < 0) {
        throw const Failure(FailureCode.validation, '截止日期不能早于开始日期');
      }

      final cleanCats = <int>[
        for (final id in _selectedCatIds)
          if (validBookExpenseCatIds.contains(id)) id,
      ]..sort();

      final cleanTags = _selectedTagIds.toList();
      final service = await ref.read(budgetServiceProvider.future);
      final savedId = await service.upsertSpecialBudget(
        commandId: _commandIds.forPayload([
          'upsert-special-budget',
          widget.bookId,
          widget.existing?.id,
          trimmedName,
          parsedMoney.storageMinor.toString(),
          startDate,
          endDate,
          cleanCats,
          cleanTags,
          _remarkCtrl.text.trim(),
          _archived,
        ]),
        bookId: widget.bookId,
        budgetId: widget.existing?.id,
        name: trimmedName,
        amountMinor: parsedMoney.storageMinor,
        startDate: startDate,
        endDate: endDate,
        categoryIds: cleanCats,
        tagIds: cleanTags,
        remark: _remarkCtrl.text.trim(),
        archived: _archived,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (!mounted) return;
      Navigator.of(context).pop(savedId);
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

  @override
  Widget build(BuildContext context) {
    final categoriesAsync = ref.watch(categoriesProvider(widget.bookId));
    final tagsAsync = ref.watch(specialBudgetAllTagsProvider);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    final allBookCategories = categoriesAsync.value ?? const <RecordCategory>[];
    final allTags = tagsAsync.value ?? const <Tag>[];
    final validExpenseCatIds = <int>{
      for (final c in allBookCategories)
        if (c.type == RecordDirection.expense) c.id,
    };
    final effectiveSelectedCats = <int>{
      for (final id in _selectedCatIds)
        if (validExpenseCatIds.contains(id)) id,
    };

    final categoryOptions = _buildExpenseCategoryOptions(allBookCategories);
    final tagOptions = _buildTagOptions(allTags);

    final formList = ListView(
      padding: isDesktop
          ? const EdgeInsets.fromLTRB(20, 12, 20, 16)
          : const EdgeInsets.all(16),
      children: [
        if (_error != null) ...[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: scheme.errorContainer,
              borderRadius: BorderRadius.circular(kTallyNestedRadius),
            ),
            child: Text(
              _error!,
              key: const Key('special_budget_editor_error'),
              style: TextStyle(color: scheme.onErrorContainer),
            ),
          ),
          const SizedBox(height: 12),
        ],
        TallyFormCard(
          title: '基本信息与周期',
          spacing: 12,
          children: [
            TextField(
              key: const Key('special_budget_name_input'),
              controller: _nameCtrl,
              enabled: !_busy,
              decoration: const InputDecoration(
                labelText: '专项名称',
                hintText: '例如：旅行、装修、备婚',
              ),
            ),
            TextField(
              key: const Key('special_budget_amount_input'),
              controller: _amountCtrl,
              enabled: !_busy,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: const InputDecoration(
                labelText: '预算金额',
                prefixText: '¥ ',
              ),
            ),
            Row(
              children: [
                Expanded(
                  child: TallyDateFormField(
                    key: const Key('special_budget_start_date_field'),
                    label: '开始日期',
                    valueText: _startDate,
                    placeholder: '请选择',
                    enabled: !_busy,
                    onTap: () => _pickDate(isStart: true),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TallyDateFormField(
                    key: const Key('special_budget_end_date_field'),
                    label: '截止日期（可选）',
                    valueText: _endDate,
                    placeholder: '不限',
                    enabled: !_busy,
                    onTap: () => _pickDate(isStart: false),
                    clearButtonKey: const Key('clear_special_budget_end_date'),
                    clearTooltip: '清除截止日期',
                    onClear: _endDate == null
                        ? null
                        : () => setState(() => _endDate = null),
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 12),
        TallyFormCard(
          title: '统计范围与备注',
          spacing: 12,
          children: [
            TallyMultiSelectField<int>(
              key: const Key('special_budget_categories_field'),
              label: '支出分类',
              placeholder: '全部分类',
              searchHintText: '搜索分类…',
              enabled: !_busy,
              options: categoryOptions,
              values: effectiveSelectedCats,
              onChanged: (picked) =>
                  setState(() => _selectedCatIds = Set<int>.of(picked)),
            ),
            TallyMultiSelectField<String>(
              key: const Key('special_budget_tags_field'),
              label: '关联标签',
              placeholder: '不限标签',
              searchHintText: '搜索标签…',
              enabled: !_busy,
              options: tagOptions,
              values: _selectedTagIds,
              onChanged: (picked) =>
                  setState(() => _selectedTagIds = Set<String>.of(picked)),
            ),
            TextField(
              key: const Key('special_budget_remark_input'),
              controller: _remarkCtrl,
              enabled: !_busy,
              maxLines: 2,
              decoration: const InputDecoration(labelText: '备注（可选）'),
            ),
            if (_editing)
              Material(
                color: tallyNestedSurfaceColor(scheme),
                borderRadius: BorderRadius.circular(kTallyNestedRadius),
                clipBehavior: Clip.antiAlias,
                child: TallySwitchRow(
                  switchKey: const Key('special_budget_archived_switch'),
                  title: '归档此专项预算',
                  value: _archived,
                  enabled: !_busy,
                  onChanged: _busy
                      ? null
                      : (val) => setState(() => _archived = val),
                ),
              ),
          ],
        ),
      ],
    );

    return PopScope(
      canPop: !_busy,
      child: DesktopModalEscapeScope(
        enabled: isPopupModal,
        child: Scaffold(
          key: const Key('special_budget_editor_page'),
          appBar: AppBar(
            automaticallyImplyLeading: !isPopupModal,
            scrolledUnderElevation: isDesktop ? 0 : null,
            title: Text(_editing ? '编辑专项预算' : '新建专项预算'),
            actions: buildModalAppBarActions(
              context,
              isModal: isPopupModal,
              actions: [
                if (_editing)
                  TextButton(
                    key: const Key('delete_special_budget_button'),
                    style: TextButton.styleFrom(foregroundColor: scheme.error),
                    onPressed: _busy ? null : _confirmDelete,
                    child: const Text('删除'),
                  ),
              ],
            ),
          ),
          bottomNavigationBar: SafeArea(
            child: Padding(
              padding: isDesktop
                  ? const EdgeInsets.fromLTRB(20, 8, 20, 14)
                  : const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: FilledButton(
                key: const Key('save_special_budget_button'),
                onPressed: _busy ? null : () => _submit(validExpenseCatIds),
                child: Text(_busy ? '保存中…' : '保存'),
              ),
            ),
          ),
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: formList,
            ),
          ),
        ),
      ),
    );
  }
}
