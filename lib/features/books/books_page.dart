import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../automation/automation_providers.dart'
    show syncDesktopWidgetsBestEffort;
import '../common/common.dart';
import '../common/desktop_modal_page.dart';

class BooksPage extends ConsumerStatefulWidget {
  const BooksPage({super.key});

  @override
  ConsumerState<BooksPage> createState() => _BooksPageState();
}

class _BooksPageState extends ConsumerState<BooksPage> {
  final _ids = CommandIds();

  Future<void> _addBook() async {
    final result =
        await showTallyAdaptiveSheetOrDialog<({String name, int startDay})>(
          context: context,
          builder: (_) => const _BookEditorModal(
            title: '新建账本',
            confirmLabel: '创建',
            nameKey: Key('book-name'),
            dayKey: Key('book-start-day'),
            saveKey: Key('book-save'),
          ),
        );

    if (result == null || !mounted) return;
    try {
      final service = await ref.read(catalogServiceProvider.future);
      await service.createBook(
        commandId: _ids.forPayload(['add-book', result.name, result.startDay]),
        name: result.name,
        startDay: result.startDay,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _editBook(AccountBook book) async {
    final result =
        await showTallyAdaptiveSheetOrDialog<({String name, int startDay})>(
          context: context,
          builder: (_) => _BookEditorModal(
            title: '编辑“${book.name}”',
            confirmLabel: '保存',
            initialName: book.name,
            initialStartDay: book.startDay,
            nameKey: const Key('edit-book-name'),
            dayKey: const Key('edit-book-start-day'),
            saveKey: const Key('edit-book-save'),
          ),
        );

    if (result == null || !mounted) return;
    try {
      final service = await ref.read(catalogServiceProvider.future);
      await service.updateBook(
        commandId: _ids.forPayload([
          'update-book',
          book.id,
          result.name,
          result.startDay,
        ]),
        bookId: book.id,
        name: result.name,
        startDay: result.startDay,
      );
      await syncDesktopWidgetsBestEffort(ref);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _deleteBook(AccountBook book) async {
    final confirmed = await confirm(
      context,
      title: '删除账本',
      message: '确定删除账本“${book.name}”吗？若该账本下已有账单，将无法删除。',
      ok: '删除',
    );
    if (!confirmed || !mounted) return;
    try {
      final service = await ref.read(catalogServiceProvider.future);
      await service.deleteBook(
        commandId: _ids.forPayload(['delete-book', book.id]),
        bookId: book.id,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('账本“${book.name}”已删除')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _setCurrentBook(int bookId) async {
    try {
      final service = await ref.read(catalogServiceProvider.future);
      await service.setCurrentBook(
        commandId: _ids.forPayload(['set-current-book', bookId]),
        bookId: bookId,
      );
      await syncDesktopWidgetsBestEffort(ref);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  Future<void> _reorderBooks(
    List<AccountBook> books,
    int oldIndex,
    int newIndex,
  ) async {
    final updated = List<AccountBook>.from(books);
    final item = updated.removeAt(oldIndex);
    updated.insert(newIndex, item);
    try {
      final service = await ref.read(catalogServiceProvider.future);
      await service.reorderBooks(
        commandId: _ids.forPayload([
          'reorder-books',
          updated.map((b) => b.id).toList(),
        ]),
        bookIds: updated.map((b) => b.id).toList(),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final booksAsync = ref.watch(booksProvider);
    final currentBookIdAsync = ref.watch(currentBookIdProvider);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: !isPopupModal,
        title: const Text('账本管理'),
        actions: buildModalAppBarActions(
          context,
          isModal: isPopupModal,
          actions: isDesktop
              ? [
                  TallySoftButton.icon(
                    key: const Key('add-book'),
                    compact: true,
                    onPressed: _addBook,
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('新建账本'),
                  ),
                  if (!isPopupModal) const SizedBox(width: 12),
                ]
              : const <Widget>[],
        ),
      ),
      body: asyncBody(booksAsync, (books) {
        final currentBookId = currentBookIdAsync.value ?? 1;
        if (books.isEmpty) {
          return const TallyEmptyState(
            icon: Icons.menu_book_outlined,
            title: '暂无账本',
            subtitle: '按生活、旅行或专项创建独立账本，清晰分开管理收支',
          );
        }

        final theme = Theme.of(context);
        final scheme = theme.colorScheme;
        final cardColor = theme.brightness == Brightness.dark
            ? scheme.surfaceContainerLow
            : Color.lerp(
                scheme.surfaceContainerLow,
                scheme.surfaceContainer,
                0.55,
              )!;
        final cardShape = RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        );

        final listView = ReorderableListView.builder(
          padding: isDesktop
              ? const EdgeInsets.symmetric(vertical: 8)
              : const EdgeInsets.fromLTRB(0, 8, 0, 96),
          buildDefaultDragHandles: false,
          itemCount: books.length,
          onReorderItem: (oldIndex, newIndex) =>
              _reorderBooks(books, oldIndex, newIndex),
          itemBuilder: (context, index) {
            final b = books[index];
            return Card(
              key: ValueKey(b.id),
              margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
              elevation: 0,
              surfaceTintColor: Colors.transparent,
              color: cardColor,
              clipBehavior: Clip.antiAlias,
              shape: cardShape,
              child: ListTile(
                contentPadding: const EdgeInsets.only(left: 16, right: 8),
                horizontalTitleGap: 12,
                onTap: b.id == currentBookId
                    ? null
                    : () => _setCurrentBook(b.id),
                leading: Icon(
                  b.id == currentBookId
                      ? Icons.bookmark
                      : Icons.bookmark_outline,
                  color: b.id == currentBookId ? scheme.primary : null,
                ),
                title: Row(
                  children: [
                    Flexible(
                      child: Text(
                        b.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (b.id == currentBookId) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.primaryContainer,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          '当前',
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onPrimaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                subtitle: Text(
                  '每月 ${b.startDay} 日起始',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    PopupMenuButton<String>(
                      key: Key('book-menu-${b.id}'),
                      padding: EdgeInsets.zero,
                      iconSize: 20,
                      onSelected: (val) {
                        if (val == 'set_current') {
                          _setCurrentBook(b.id);
                        } else if (val == 'edit') {
                          _editBook(b);
                        } else if (val == 'delete') {
                          _deleteBook(b);
                        }
                      },
                      itemBuilder: (context) => [
                        if (b.id != currentBookId)
                          PopupMenuItem(
                            key: Key('book-set-current-${b.id}'),
                            value: 'set_current',
                            child: const Text('切到此本'),
                          ),
                        const PopupMenuItem(value: 'edit', child: Text('编辑')),
                        const PopupMenuItem(value: 'delete', child: Text('删除')),
                      ],
                    ),
                    ReorderableDragStartListener(
                      index: index,
                      child: const Padding(
                        padding: EdgeInsets.all(4),
                        child: Icon(Icons.drag_handle_rounded, size: 20),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
        if (!isDesktop) return listView;
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 820),
            child: listView,
          ),
        );
      }),
      floatingActionButton: isDesktop
          ? null
          : FloatingActionButton.extended(
              key: const Key('add-book'),
              heroTag: 'fab-add-book',
              onPressed: _addBook,
              icon: const Icon(Icons.add),
              label: const Text('新建账本'),
            ),
    );
  }
}

class _BookEditorModal extends StatefulWidget {
  const _BookEditorModal({
    required this.title,
    required this.confirmLabel,
    required this.nameKey,
    required this.dayKey,
    required this.saveKey,
    this.initialName = '',
    this.initialStartDay = 1,
  });

  final String title;
  final String confirmLabel;
  final Key nameKey;
  final Key dayKey;
  final Key saveKey;
  final String initialName;
  final int initialStartDay;

  @override
  State<_BookEditorModal> createState() => _BookEditorModalState();
}

class _BookEditorModalState extends State<_BookEditorModal> {
  late final TextEditingController _nameController;
  late final TextEditingController _dayController;

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: widget.initialName);
    _dayController = TextEditingController(text: '${widget.initialStartDay}');
  }

  @override
  void dispose() {
    _nameController.dispose();
    _dayController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TallyModalScaffold(
      title: widget.title,
      body: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            key: widget.nameKey,
            controller: _nameController,
            autofocus: true,
            decoration: const InputDecoration(labelText: '账本名称'),
          ),
          const SizedBox(height: 12),
          TextField(
            key: widget.dayKey,
            controller: _dayController,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: const InputDecoration(
              labelText: '月起始日 (1-28)',
              helperText: '账期统计从每月该日开始',
            ),
          ),
        ],
      ),
      actions: [
        TallySoftButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: widget.saveKey,
          onPressed: () => Navigator.pop(context, (
            name: _nameController.text.trim(),
            startDay: int.tryParse(_dayController.text) ?? 1,
          )),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}
