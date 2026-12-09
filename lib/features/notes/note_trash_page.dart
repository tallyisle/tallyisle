import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../app/adaptive.dart';
import '../../data/db/database.dart';
import '../../domain/rules/wish_note_rules.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'note_providers.dart';

const _uuid = Uuid();

/// Recycle bin page for trashed notes (`docs/modules/wish-and-note.md` R5, R6).
class NoteTrashPage extends ConsumerWidget {
  const NoteTrashPage({super.key});

  Future<void> _restore(BuildContext context, WidgetRef ref, Note note) async {
    try {
      final service = await ref.read(noteServiceProvider.future);
      await service.restoreFromTrash(commandId: _uuid.v4(), id: note.id);
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('便签已恢复')));
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
      }
    }
  }

  Future<void> _deletePermanently(
    BuildContext context,
    WidgetRef ref,
    Note note,
  ) async {
    final displayTitle = resolveNoteDisplayTitle(
      title: note.title,
      content: note.content,
    );
    final ok = await confirm(
      context,
      title: '确认彻底删除？',
      message: '「$displayTitle」将被永久删除，无法恢复。',
      ok: '彻底删除',
    );
    if (!ok || !context.mounted) return;
    try {
      final service = await ref.read(noteServiceProvider.future);
      await service.deletePermanently(commandId: _uuid.v4(), id: note.id);
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('便签已彻底删除')));
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
      }
    }
  }

  Future<void> _emptyTrash(
    BuildContext context,
    WidgetRef ref,
    int count,
  ) async {
    final ok = await confirm(
      context,
      title: '确认清空回收站？',
      message: '回收站内的 $count 条便签将被永久删除，无法恢复。',
      ok: '清空',
    );
    if (!ok || !context.mounted) return;
    try {
      final service = await ref.read(noteServiceProvider.future);
      final removed = await service.emptyTrash(commandId: _uuid.v4());
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('已清空回收站（共删除 $removed 条）')));
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(safeMessage(e))));
      }
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final trashedAsync = ref.watch(trashedNotesProvider);
    final trashedList = trashedAsync.value ?? const <Note>[];

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final content = asyncBody(trashedAsync, (notes) {
      if (notes.isEmpty) {
        return const TallyEmptyState(
          key: Key('note_trash_empty_state'),
          icon: Icons.delete_outline_rounded,
          title: '回收站为空',
          subtitle: '移入回收站的便签会暂存于此，可随时恢复或彻底清理',
        );
      }

      return ListView.separated(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        itemCount: notes.length,
        separatorBuilder: (_, _) => const SizedBox(height: 8),
        itemBuilder: (context, index) {
          final note = notes[index];
          return _TrashedNoteCard(
            note: note,
            onRestore: () => _restore(context, ref, note),
            onDeletePermanently: () => _deletePermanently(context, ref, note),
          );
        },
      );
    });

    final isPopupModal = isCenteredModalPopupRoute(context);
    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        key: const Key('note_trash_page'),
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('便签回收站'),
          actions: buildModalAppBarActions(
            context,
            isModal: isPopupModal,
            actions: [
              TallySoftButton.icon(
                key: const Key('empty_note_trash_button'),
                compact: true,
                onPressed: trashedList.isEmpty
                    ? null
                    : () => _emptyTrash(context, ref, trashedList.length),
                icon: const Icon(Icons.delete_forever_outlined, size: 18),
                label: const Text('清空回收站'),
              ),
              if (!isPopupModal) const SizedBox(width: 12),
            ],
          ),
        ),
        body: isDesktop
            ? Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 760),
                  child: content,
                ),
              )
            : content,
      ),
    );
  }
}

class _TrashedNoteCard extends StatelessWidget {
  const _TrashedNoteCard({
    required this.note,
    required this.onRestore,
    required this.onDeletePermanently,
  });

  final Note note;
  final VoidCallback onRestore;
  final VoidCallback onDeletePermanently;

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
      key: Key('trash_note_card_${note.id}'),
      child: Padding(
        padding: const EdgeInsets.all(14),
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
            Row(
              children: [
                Expanded(
                  child: Text(
                    '删除于 ${formatDateTime(DateTime.fromMillisecondsSinceEpoch(note.trashTime))}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: cs.outline,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                TallySoftButton.icon(
                  key: Key('restore_note_${note.id}'),
                  compact: true,
                  onPressed: onRestore,
                  icon: const Icon(Icons.restore_from_trash_outlined, size: 16),
                  label: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('恢复', maxLines: 1, softWrap: false),
                  ),
                ),
                const SizedBox(width: 6),
                TallySoftButton.icon(
                  key: Key('delete_note_permanently_${note.id}'),
                  compact: true,
                  onPressed: onDeletePermanently,
                  style: FilledButton.styleFrom(
                    elevation: 0,
                    shadowColor: Colors.transparent,
                    surfaceTintColor: Colors.transparent,
                    side: BorderSide.none,
                    backgroundColor: cs.errorContainer.withValues(
                      alpha: theme.brightness == Brightness.dark ? 0.45 : 0.72,
                    ),
                    foregroundColor: cs.error,
                    iconColor: cs.error,
                    minimumSize: const Size(0, 34),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.compact,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(kTallyNestedRadius),
                    ),
                  ),
                  icon: const Icon(Icons.delete_forever_outlined, size: 16),
                  label: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('彻底删除', maxLines: 1, softWrap: false),
                  ),
                ),
              ],
            ),
          ],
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
