import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';

Widget _buildDesktopModalDialogShell({
  required BuildContext dialogContext,
  required Widget child,
  required double maxWidth,
  required double maxHeight,
}) {
  return Focus(
    autofocus: true,
    onKeyEvent: (_, event) {
      if (event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.escape &&
          (ModalRoute.of(dialogContext)?.isCurrent ?? true)) {
        Navigator.of(dialogContext).maybePop();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    },
    child: Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        key: const Key('desktop-modal-dialog-surface'),
        constraints: BoxConstraints(maxWidth: maxWidth, maxHeight: maxHeight),
        child: child,
      ),
    ),
  );
}

/// Returns `true` when the enclosing [ModalRoute] is currently rendered as a
/// popup modal overlay (as opposed to an opaque full-screen page).
bool isActivePopupModalRoute(BuildContext context) {
  final route = ModalRoute.of(context);
  if (route is AdaptiveModalPopupRoute<dynamic>) {
    return route.isCurrentlyModal(context);
  }
  return route is PopupRoute<dynamic>;
}

/// Returns `true` when the enclosing route is currently presented as a poppable
/// centered modal dialog (`>= 720px` on desktop or tablet landscape), so
/// `AppBar.actions` should render a trailing [CloseButton] (`×`) while
/// `AppBar.leading` stays empty (`automaticallyImplyLeading: false`).
bool isCenteredModalPopupRoute(BuildContext context) {
  final route = ModalRoute.of(context);
  if (route == null) return false;
  final isImperative = route.settings is! Page<dynamic>;
  final canPop = isImperative
      ? Navigator.of(context).canPop()
      : ((GoRouter.maybeOf(context)?.canPop() ?? false) ||
            Navigator.of(context).canPop());
  if (!canPop) return false;
  if (route is AdaptiveModalPopupRoute<dynamic>) {
    return route.isCurrentlyModal(context);
  }
  return DesktopAdaptive.useCenteredModalDialog(context) &&
      route is PopupRoute<dynamic>;
}

/// Appends a right-aligned [CloseButton] to [AppBar.actions] when presented
/// inside a centered modal popup dialog (`>= 720px`), keeping `AppBar.leading`
/// empty so modal close buttons always live on the top-right.
///
/// Inserts a safety gap before `×` when [actions] is non-empty so adjacent
/// buttons (such as Save, Reset, or Add) cannot be mis-tapped.
List<Widget>? buildModalAppBarActions(
  BuildContext context, {
  List<Widget> actions = const <Widget>[],
  Key? closeButtonKey,
  VoidCallback? onClose,
  bool? isModal,
}) {
  final showClose = isModal ?? isCenteredModalPopupRoute(context);
  if (!showClose) {
    return actions.isEmpty ? null : actions;
  }
  return <Widget>[
    ...actions,
    if (actions.isNotEmpty) const SizedBox(width: 12),
    Padding(
      padding: const EdgeInsets.only(right: 8),
      child: CloseButton(key: closeButtonKey, onPressed: onClose),
    ),
  ];
}

/// A single [PopupRoute] that dynamically switches between a centered modal
/// [Dialog] shell and an opaque full-screen page across viewport resizes (e.g.
/// tablet split-screen or desktop window crossing `720px`) while preserving the
/// child subtree's [State] via a stable [GlobalKey].
class AdaptiveModalPopupRoute<T> extends PopupRoute<T> {
  AdaptiveModalPopupRoute({
    super.settings,
    required this.child,
    required this.modalShellBuilder,
    this.modalPredicate,
    bool barrierDismissible = false,
    this.modalBarrierColor = Colors.black54,
    String? barrierLabel,
    this.noPageTransition = false,
  }) : _modalBarrierDismissible = barrierDismissible,
       _customBarrierLabel = barrierLabel;

  final Widget child;
  final Widget Function(BuildContext context, Widget keyedChild)
  modalShellBuilder;
  final bool Function(BuildContext context)? modalPredicate;
  final bool _modalBarrierDismissible;
  final Color? modalBarrierColor;
  final String? _customBarrierLabel;
  final bool noPageTransition;

  final GlobalKey _childKey = GlobalKey();
  bool _isModalActive = true;

  bool _evaluateModal(BuildContext context) =>
      modalPredicate == null ? true : modalPredicate!(context);

  bool isCurrentlyModal([BuildContext? context]) {
    if (context != null) return _evaluateModal(context);
    final nav = navigator;
    if (nav != null && nav.mounted) return _evaluateModal(nav.context);
    return _isModalActive;
  }

  @override
  void install() {
    final nav = navigator;
    if (nav != null && nav.mounted) {
      _isModalActive = _evaluateModal(nav.context);
    }
    super.install();
  }

  @override
  bool get opaque => !_isModalActive;

  @override
  bool get barrierDismissible => _isModalActive && _modalBarrierDismissible;

  @override
  Color? get barrierColor => _isModalActive ? modalBarrierColor : null;

  @override
  String? get barrierLabel => _isModalActive ? _customBarrierLabel : null;

  @override
  Duration get transitionDuration {
    if (!_isModalActive && noPageTransition) return Duration.zero;
    return _isModalActive
        ? const Duration(milliseconds: 150)
        : const Duration(milliseconds: 200);
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    // Subscribe to MediaQuery size so window/split-screen resizes rebuild here.
    MediaQuery.sizeOf(context);
    final nextModal = _evaluateModal(context);
    if (nextModal != _isModalActive) {
      _isModalActive = nextModal;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!isActive || overlayEntries.isEmpty) return;
        overlayEntries.first.opaque =
            (this.animation?.isCompleted ?? false) && opaque;
        changedInternalState();
        for (final entry in overlayEntries) {
          entry.markNeedsBuild();
        }
      });
    }
    final keyedChild = KeyedSubtree(key: _childKey, child: child);
    return Semantics(
      scopesRoute: true,
      explicitChildNodes: true,
      child: nextModal ? modalShellBuilder(context, keyedChild) : keyedChild,
    );
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (animation.status == AnimationStatus.completed) {
      return child;
    }
    if (!_isModalActive && noPageTransition) {
      return child;
    }
    return FadeTransition(
      opacity: CurvedAnimation(parent: animation, curve: Curves.linear),
      child: child,
    );
  }
}

/// Centered modal [Page] used on desktop/tablet viewports (`maxWidth: 560`,
/// `maxHeight: 700`, `20px` rounded corners, `barrierDismissible: false`) so
/// compact create/edit forms open in-place over the active workspace while
/// transparently forwarding `Navigator.pop(result)` return values and
/// preserving form state across `720px` split-screen resizes.
class DesktopModalDialogPage<T> extends Page<T> {
  const DesktopModalDialogPage({
    required this.child,
    this.maxWidth = 560,
    this.maxHeight = 700,
    this.barrierDismissible = false,
    this.barrierColor = Colors.black54,
    this.barrierLabel,
    this.modalPredicate,
    this.noPageTransition = false,
    super.key,
    super.name,
    super.arguments,
    super.restorationId,
  });

  final Widget child;
  final double maxWidth;
  final double maxHeight;
  final bool barrierDismissible;
  final Color? barrierColor;
  final String? barrierLabel;
  final bool Function(BuildContext context)? modalPredicate;
  final bool noPageTransition;

  @override
  Route<T> createRoute(BuildContext context) {
    return AdaptiveModalPopupRoute<T>(
      settings: this,
      modalPredicate: modalPredicate,
      barrierDismissible: barrierDismissible,
      modalBarrierColor: barrierColor,
      barrierLabel:
          barrierLabel ??
          MaterialLocalizations.of(context).modalBarrierDismissLabel,
      noPageTransition: noPageTransition,
      modalShellBuilder: (dialogContext, keyedChild) =>
          _buildDesktopModalDialogShell(
            dialogContext: dialogContext,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            child: keyedChild,
          ),
      child: child,
    );
  }
}

/// Pushes an adaptive modal/full-screen route on the **root** navigator so
/// pushing from Branch 4 (`/workspace`) never traps sub-pages inside a nested
/// branch navigator, and resizing across `720px` preserves form state.
Future<T?> pushDesktopModalOrMaterialRoute<T>(
  BuildContext context, {
  required Widget child,
  double maxWidth = 560,
  double maxHeight = 700,
  bool barrierDismissible = false,
}) {
  final nav = Navigator.of(context, rootNavigator: true);
  final navContext = nav.context;
  return nav.push<T>(
    AdaptiveModalPopupRoute<T>(
      modalPredicate: DesktopAdaptive.useCenteredModalDialog,
      barrierDismissible: barrierDismissible,
      modalBarrierColor: Colors.black54,
      barrierLabel: MaterialLocalizations.of(
        navContext,
      ).modalBarrierDismissLabel,
      modalShellBuilder: (dialogContext, keyedChild) =>
          _buildDesktopModalDialogShell(
            dialogContext: dialogContext,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            child: keyedChild,
          ),
      child: child,
    ),
  );
}

/// Returns a unified [DesktopModalDialogPage] with [modalPredicate] bound to
/// [DesktopAdaptive.useCenteredModalDialog], so `Page.canUpdate` remains `true`
/// across `720px` resizes without destroying in-progress form edits.
Page<T> buildDesktopModalOrMaterialPage<T>({
  required BuildContext context,
  required LocalKey key,
  String? name,
  Object? arguments,
  String? restorationId,
  required Widget child,
  double maxWidth = 560,
  double maxHeight = 700,
  bool Function(BuildContext context)? modalPredicate,
  bool noPageTransition = false,
}) {
  return DesktopModalDialogPage<T>(
    key: key,
    name: name,
    arguments: arguments,
    restorationId: restorationId,
    maxWidth: maxWidth,
    maxHeight: maxHeight,
    modalPredicate: modalPredicate ?? DesktopAdaptive.useCenteredModalDialog,
    noPageTransition: noPageTransition,
    child: child,
  );
}

/// Handles physical `Escape` key dismissal on desktop editor forms when the
/// enclosing route is topmost (yielding cleanly to child pickers or dialogs).
class DesktopModalEscapeScope extends StatelessWidget {
  const DesktopModalEscapeScope({
    super.key,
    required this.enabled,
    required this.child,
  });

  final bool enabled;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child;
    return Focus(
      canRequestFocus: false,
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape &&
            (ModalRoute.of(context)?.isCurrent ?? true)) {
          Navigator.of(context).maybePop();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: child,
    );
  }
}
