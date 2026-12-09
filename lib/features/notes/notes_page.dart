import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../data/db/database.dart';
import '../../domain/rules/wish_note_rules.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'note_editor_page.dart';
import 'note_providers.dart';
import 'note_trash_page.dart';

const _uuid = Uuid();

/// Standalone Notes management page (`docs/modules/wish-and-note.md` R5, R6).
///
/// Embedded inside `NotesWishesHubPage` via [NotesBodyView]; also kept
/// directly mountable for standalone widget tests.
class NotesPage extends ConsumerStatefulWidget {
  const NotesPage({super.key});

  @override
  ConsumerState<NotesPage> createState() => _NotesPageState();
}

class _NotesPageState extends ConsumerState<NotesPage> {
  final GlobalKey<NotesBodyViewState> _bodyKey =
      GlobalKey<NotesBodyViewState>();

  @override
  Widget build(BuildContext context) {
    final trashCount = ref.watch(trashedNotesProvider).value?.length ?? 0;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final compactActions = isDesktop && MediaQuery.sizeOf(context).width < 480;

    return Scaffold(
      appBar: AppBar(
        scrolledUnderElevation: isDesktop ? 0 : null,
        title: const Text('便签'),
        actions: [
          if (compactActions)
            IconButton(
              key: const Key('open_note_trash_button'),
              tooltip: trashCount > 0 ? '回收站 ($trashCount)' : '回收站',
              onPressed: () => _bodyKey.currentState?.openTrash(),
              icon: Badge(
                isLabelVisible: trashCount > 0,
                label: Text('$trashCount'),
                child: const Icon(Icons.delete_sweep_outlined, size: 20),
              ),
            )
          else
            TallySoftButton.icon(
              key: const Key('open_note_trash_button'),
              compact: true,
              onPressed: () => _bodyKey.currentState?.openTrash(),
              icon: const Icon(Icons.delete_sweep_outlined, size: 18),
              label: Text(trashCount > 0 ? '回收站 ($trashCount)' : '回收站'),
            ),
          if (isDesktop) ...[
            const SizedBox(width: 8),
            TallySoftButton.icon(
              key: const Key('add_note_fab'),
              compact: true,
              onPressed: () => _bodyKey.currentState?.openEditor(),
              icon: const Icon(Icons.edit_note, size: 18),
              label: const Text('新建便签'),
            ),
            const SizedBox(width: 12),
          ] else
            const SizedBox(width: 12),
        ],
      ),
      body: NotesBodyView(key: _bodyKey),
      floatingActionButton: isDesktop
          ? null
          : FloatingActionButton.extended(
              key: const Key('add_note_fab'),
              heroTag: 'fab-notes',
              onPressed: () => _bodyKey.currentState?.openEditor(),
              icon: const Icon(Icons.edit_note),
              label: const Text('新建便签'),
            ),
    );
  }
}

/// Reusable Notes body view shared by [NotesPage] and `NotesWishesHubPage`.
class NotesBodyView extends ConsumerStatefulWidget {
  const NotesBodyView({super.key});

  @override
  ConsumerState<NotesBodyView> createState() => NotesBodyViewState();
}

class NotesBodyViewState extends ConsumerState<NotesBodyView>
    with AutomaticKeepAliveClientMixin {
  late final TextEditingController _searchCtrl;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _searchCtrl = TextEditingController(
      text: ref.read(noteSearchQueryProvider),
    );
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> openEditor({int? noteId}) async {
    await pushDesktopModalOrMaterialRoute<void>(
      context,
      child: NoteEditorPage(noteId: noteId),
    );
  }

  Future<void> openTrash() async {
    await pushDesktopModalOrMaterialRoute<void>(
      context,
      child: const NoteTrashPage(),
    );
  }

  Future<void> _moveToTrash(Note note) async {
    try {
      final service = await ref.read(noteServiceProvider.future);
      await service.moveToTrash(commandId: _uuid.v4(), id: note.id);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('便签已移入回收站')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final query = ref.watch(noteSearchQueryProvider);
    final notesAsync = ref.watch(filteredActiveNotesProvider);

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final bodyColumn = Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: TextField(
            key: const Key('note_search_input'),
            controller: _searchCtrl,
            onChanged: (value) =>
                ref.read(noteSearchQueryProvider.notifier).setQuery(value),
            decoration: InputDecoration(
              hintText: '搜索便签标题或正文…',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: query.isEmpty
                  ? null
                  : IconButton(
                      key: const Key('clear_note_search_button'),
                      tooltip: '清除搜索',
                      onPressed: () {
                        _searchCtrl.clear();
                        ref.read(noteSearchQueryProvider.notifier).clear();
                      },
                      icon: const Icon(Icons.clear),
                    ),
              isDense: !isDesktop,
              contentPadding: isDesktop
                  ? const EdgeInsets.symmetric(horizontal: 14, vertical: 12)
                  : const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            ),
          ),
        ),
        Expanded(
          child: asyncBody(notesAsync, (notes) {
            if (notes.isEmpty) {
              final searching = query.trim().isNotEmpty;
              return Center(
                child: SingleChildScrollView(
                  child: TallyEmptyState(
                    key: Key(
                      searching
                          ? 'notes_search_empty_state'
                          : 'notes_empty_state',
                    ),
                    icon: searching
                        ? Icons.search_off_rounded
                        : Icons.sticky_note_2_outlined,
                    title: searching ? '未找到匹配的便签' : '还没有便签',
                    subtitle: searching
                        ? '换个关键词试试，或清空搜索查看全部便签'
                        : '随手记录账务备忘、购物清单或日常灵感',
                  ),
                ),
              );
            }

            return ListView.separated(
              padding: EdgeInsets.fromLTRB(16, 4, 16, isDesktop ? 24 : 88),
              itemCount: notes.length,
              separatorBuilder: (_, _) => const SizedBox(height: 8),
              itemBuilder: (context, index) {
                final note = notes[index];
                return _NoteCard(
                  note: note,
                  onTap: () => openEditor(noteId: note.id),
                  onMoveToTrash: () => _moveToTrash(note),
                );
              },
            );
          }),
        ),
      ],
    );

    return KeyedSubtree(
      key: const Key('notes_page'),
      child: isDesktop
          ? Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 800),
                child: bodyColumn,
              ),
            )
          : bodyColumn,
    );
  }
}

class _NoteCard extends StatelessWidget {
  const _NoteCard({
    required this.note,
    required this.onTap,
    required this.onMoveToTrash,
  });

  final Note note;
  final VoidCallback onTap;
  final VoidCallback onMoveToTrash;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final displayTitle = resolveNoteDisplayTitle(
      title: note.title,
      content: note.content,
    );
    final snippet = buildNoteSnippet(note.content);

    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      shape: _tonalCardShape,
      color: _tonalCardColor(Theme.of(context)),
      key: Key('note_card_${note.id}'),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      displayTitle,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      snippet,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      formatDateTime(
                        DateTime.fromMillisecondsSinceEpoch(note.updateTime),
                      ),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: cs.outline,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                key: Key('trash_note_${note.id}'),
                tooltip: '移入回收站',
                onPressed: onMoveToTrash,
                icon: const Icon(Icons.delete_outline),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Color _tonalCardColor(ThemeData theme) {
  final scheme = theme.colorScheme;
  return theme.brightness == Brightness.dark
      ? scheme.surfaceContainerLow
      : Color.lerp(scheme.surfaceContainerLow, scheme.surfaceContainer, 0.55)!;
}

const _tonalCardShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.all(Radius.circular(16)),
);
