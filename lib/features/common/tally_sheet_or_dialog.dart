import 'package:flutter/material.dart';

import '../../app/adaptive.dart';
import 'tally_button.dart';

/// Shows an adaptive modal surface:
/// - Desktop & medium/expanded tablet (`DesktopAdaptive.useCenteredModalDialog`):
///   borderless centered [Dialog] with `20dp` rounded corners.
/// - Mobile phone: `20dp` top-rounded [showModalBottomSheet] with an optional
///   subtle drag handle, automatic keyboard/gesture-bar avoidance, and `88%`
///   viewport height cap.
Future<T?> showTallyAdaptiveSheetOrDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  double maxDialogWidth = 440,
  double? maxDialogHeight,
  bool barrierDismissible = true,
  bool enableDrag = true,
  bool showDragHandle = true,
  bool useRootNavigator = true,
  EdgeInsetsGeometry? padding,
}) {
  if (DesktopAdaptive.useCenteredModalDialog(context)) {
    return showDialog<T>(
      context: context,
      useRootNavigator: useRootNavigator,
      barrierDismissible: barrierDismissible,
      builder: (dialogCtx) {
        final theme = Theme.of(dialogCtx);
        final cs = theme.colorScheme;
        final isDark = theme.brightness == Brightness.dark;
        final isDesktop = DesktopAdaptive.isDesktop(dialogCtx);

        Widget content = builder(dialogCtx);
        if (padding != null) {
          content = Padding(padding: padding, child: content);
        }
        if (isDesktop) {
          content = DefaultTextStyle.merge(
            style: const TextStyle(fontFamilyFallback: desktopCjkFontFallback),
            child: content,
          );
        }

        return Dialog(
          elevation: 0,
          surfaceTintColor: Colors.transparent,
          backgroundColor: isDark ? cs.surfaceContainer : cs.surface,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: maxDialogWidth,
              maxHeight: maxDialogHeight ?? 680,
            ),
            child: content,
          ),
        );
      },
    );
  }

  final theme = Theme.of(context);
  final cs = theme.colorScheme;
  final isDark = theme.brightness == Brightness.dark;

  return showModalBottomSheet<T>(
    context: context,
    useRootNavigator: useRootNavigator,
    isScrollControlled: true,
    isDismissible: barrierDismissible,
    enableDrag: enableDrag,
    sheetAnimationStyle: AnimationStyle.noAnimation,
    elevation: 0,
    backgroundColor: isDark ? cs.surfaceContainer : cs.surface,
    clipBehavior: Clip.antiAlias,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (sheetCtx) {
      final sheetCs = Theme.of(sheetCtx).colorScheme;
      final bottomInset =
          MediaQuery.viewInsetsOf(sheetCtx).bottom +
          MediaQuery.viewPaddingOf(sheetCtx).bottom;
      final maxSheetHeight = MediaQuery.sizeOf(sheetCtx).height * 0.88;

      Widget content = builder(sheetCtx);
      if (padding != null) {
        content = Padding(padding: padding, child: content);
      }

      return Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxSheetHeight),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (showDragHandle)
                Center(
                  child: Container(
                    margin: const EdgeInsets.only(top: 10, bottom: 4),
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: sheetCs.onSurfaceVariant.withValues(alpha: 0.28),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              Flexible(child: content),
            ],
          ),
        ),
      );
    },
  );
}

/// Shows an adaptive confirmation prompt (mobile bottom sheet / desktop dialog)
/// returning `true` only when the confirm button is pressed.
Future<bool> showTallyConfirmSheetOrDialog(
  BuildContext context, {
  required String title,
  required String message,
  String okLabel = '确认',
  String cancelLabel = '取消',
  bool destructive = false,
}) async {
  final result = await showTallyAdaptiveSheetOrDialog<bool>(
    context: context,
    maxDialogWidth: 400,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      final cs = theme.colorScheme;
      final isDialog = DesktopAdaptive.useCenteredModalDialog(ctx);
      final okStyle = destructive
          ? FilledButton.styleFrom(
              backgroundColor: cs.error,
              foregroundColor: cs.onError,
            )
          : null;

      final cancelButton = TallySoftButton(
        onPressed: () => Navigator.pop(ctx, false),
        child: Text(cancelLabel),
      );
      final okButton = FilledButton(
        style: okStyle,
        onPressed: () => Navigator.pop(ctx, true),
        child: Text(okLabel),
      );

      return Padding(
        padding: EdgeInsets.fromLTRB(20, isDialog ? 16 : 12, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (isDialog)
              Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  CloseButton(onPressed: () => Navigator.pop(ctx, false)),
                ],
              )
            else
              Text(
                title,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            if (message.isNotEmpty) ...[
              const SizedBox(height: 10),
              Flexible(
                child: SingleChildScrollView(
                  child: Text(
                    message,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 20),
            if (isDialog)
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [cancelButton, const SizedBox(width: 10), okButton],
              )
            else
              Row(
                children: [
                  Expanded(child: cancelButton),
                  const SizedBox(width: 12),
                  Expanded(child: okButton),
                ],
              ),
          ],
        ),
      );
    },
  );
  return result == true;
}

/// Consistent adaptive content layout for form and information modals inside
/// [showTallyAdaptiveSheetOrDialog] (mobile bottom sheet & desktop dialog).
class TallyModalScaffold extends StatelessWidget {
  const TallyModalScaffold({
    super.key,
    required this.title,
    required this.body,
    this.actions = const <Widget>[],
    this.scrollable = true,
    this.showDialogCloseButton = true,
  });

  final String title;
  final Widget body;
  final List<Widget> actions;
  final bool scrollable;
  final bool showDialogCloseButton;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);

    Widget? actionBar;
    if (actions.isNotEmpty) {
      if (isDialog) {
        if (actions.length <= 2) {
          actionBar = Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              for (var i = 0; i < actions.length; i++) ...[
                if (i > 0) const SizedBox(width: 10),
                actions[i],
              ],
            ],
          );
        } else {
          actionBar = Wrap(
            alignment: WrapAlignment.end,
            spacing: 10,
            runSpacing: 8,
            children: actions,
          );
        }
      } else {
        if (actions.length == 1) {
          actionBar = SizedBox(width: double.infinity, child: actions.first);
        } else if (actions.length == 2) {
          actionBar = Row(
            children: [
              Expanded(child: actions[0]),
              const SizedBox(width: 12),
              Expanded(child: actions[1]),
            ],
          );
        } else {
          actionBar = Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 8,
            children: actions,
          );
        }
      }
    }

    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        isDialog ? 16 : 8,
        20,
        isDialog ? 20 : 14,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isDialog && showDialogCloseButton)
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                CloseButton(onPressed: () => Navigator.of(context).maybePop()),
              ],
            )
          else
            Text(
              title,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          SizedBox(height: isDialog ? 12 : 10),
          Flexible(
            child: scrollable ? SingleChildScrollView(child: body) : body,
          ),
          if (actionBar != null) ...[
            SizedBox(height: isDialog ? 20 : 12),
            actionBar,
          ],
        ],
      ),
    );
  }
}
