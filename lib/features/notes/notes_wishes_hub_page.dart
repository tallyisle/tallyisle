import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../wishes/wishes_page.dart';
import 'note_providers.dart';
import 'notes_page.dart';

/// Multi-tab hub consolidating Notes (`便签`) and Wish List (`心愿单`)
/// (`docs/modules/wish-and-note.md` R1..R6).
class NotesWishesHubPage extends ConsumerStatefulWidget {
  const NotesWishesHubPage({
    super.key,
    this.initialTab = 0, // 0: 便签, 1: 心愿单
  });

  final int initialTab;

  @override
  ConsumerState<NotesWishesHubPage> createState() => _NotesWishesHubPageState();
}

class _NotesWishesHubPageState extends ConsumerState<NotesWishesHubPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  final GlobalKey<NotesBodyViewState> _notesBodyKey =
      GlobalKey<NotesBodyViewState>();
  final GlobalKey<WishesBodyViewState> _wishesBodyKey =
      GlobalKey<WishesBodyViewState>();
  int _activeTabIndex = 0;

  @override
  void initState() {
    super.initState();
    _activeTabIndex = widget.initialTab.clamp(0, 1);
    _tabController = TabController(
      length: 2,
      vsync: this,
      initialIndex: _activeTabIndex,
    );
    _tabController.addListener(_handleTabChanged);
  }

  void _handleTabChanged() {
    final next = _tabController.index;
    if (next != _activeTabIndex && mounted) {
      setState(() => _activeTabIndex = next);
    }
  }

  @override
  void didUpdateWidget(covariant NotesWishesHubPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialTab != widget.initialTab) {
      final next = widget.initialTab.clamp(0, 1);
      if (_tabController.index != next) {
        _tabController.animateTo(next);
      }
      if (_activeTabIndex != next) {
        _activeTabIndex = next;
      }
    }
  }

  @override
  void dispose() {
    _tabController.removeListener(_handleTabChanged);
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);
    final compactActions = isDesktop && MediaQuery.sizeOf(context).width < 480;
    final trashCount = ref.watch(trashedNotesProvider).value?.length ?? 0;

    final tabBar = TabBar(
      controller: _tabController,
      tabs: const [
        Tab(
          key: Key('notes_hub_tab_notes'),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('便签', maxLines: 1, softWrap: false),
          ),
        ),
        Tab(
          key: Key('notes_hub_tab_wishes'),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('心愿单', maxLines: 1, softWrap: false),
          ),
        ),
      ],
    );

    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        key: const Key('notes_wishes_hub_page'),
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('便签与心愿'),
          actions: buildModalAppBarActions(
            context,
            isModal: isPopupModal,
            actions: [
              if (_activeTabIndex == 0) ...[
                if (compactActions)
                  IconButton(
                    key: const Key('open_note_trash_button'),
                    tooltip: trashCount > 0 ? '回收站 ($trashCount)' : '回收站',
                    onPressed: () => _notesBodyKey.currentState?.openTrash(),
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
                    onPressed: () => _notesBodyKey.currentState?.openTrash(),
                    icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                    label: Text(trashCount > 0 ? '回收站 ($trashCount)' : '回收站'),
                  ),
                if (isDesktop) ...[
                  const SizedBox(width: 8),
                  TallySoftButton.icon(
                    key: const Key('add_note_fab'),
                    compact: true,
                    onPressed: () => _notesBodyKey.currentState?.openEditor(),
                    icon: const Icon(Icons.edit_note, size: 18),
                    label: const Text('新建便签'),
                  ),
                ],
                if (!isPopupModal) const SizedBox(width: 12),
              ] else if (isDesktop) ...[
                TallySoftButton.icon(
                  key: const Key('add_wish_fab'),
                  compact: true,
                  onPressed: () => _wishesBodyKey.currentState?.openEditor(),
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('新建心愿'),
                ),
                if (!isPopupModal) const SizedBox(width: 12),
              ],
            ],
          ),
          bottom: isDesktop
              ? PreferredSize(
                  preferredSize: tabBar.preferredSize,
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 800),
                      child: tabBar,
                    ),
                  ),
                )
              : tabBar,
        ),
        body: TabBarView(
          controller: _tabController,
          children: [
            NotesBodyView(key: _notesBodyKey),
            WishesBodyView(key: _wishesBodyKey),
          ],
        ),
        floatingActionButton: isDesktop
            ? null
            : (_activeTabIndex == 0
                  ? FloatingActionButton.extended(
                      key: const Key('add_note_fab'),
                      heroTag: 'fab-notes',
                      onPressed: () => _notesBodyKey.currentState?.openEditor(),
                      icon: const Icon(Icons.edit_note),
                      label: const Text('新建便签'),
                    )
                  : FloatingActionButton.extended(
                      key: const Key('add_wish_fab'),
                      heroTag: 'fab-wishes',
                      onPressed: () =>
                          _wishesBodyKey.currentState?.openEditor(),
                      icon: const Icon(Icons.add),
                      label: const Text('新建心愿'),
                    )),
      ),
    );
  }
}
