import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';
import '../../app/desktop_shell.dart'
    show DesktopNavigationScaffold, PeriodSwipeRegion, topmostRouterLocation;
import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../domain/ledger/effects.dart' show effectiveReimburseAssetId;
import '../../domain/ledger/record_extra.dart';
import '../../domain/ledger/record_relations.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/app_settings_rules.dart';
import '../../domain/rules/asset_overview.dart';
import '../../domain/rules/batch_edit_rules.dart'
    show isAdvanceSettlementChildRecord, isInstallmentGeneratedRecord;
import '../../domain/rules/billing_period.dart';
import '../../domain/rules/fixed_deposit.dart' show decodeFixedDepositList;
import '../../domain/rules/income_expense.dart';
import '../books/book_switcher_modal.dart';
import '../automation/automation_providers.dart'
    show
        autoBillDraftCountProvider,
        autoBillSettingsProvider,
        syncDesktopWidgetsBestEffort;
import '../backup/backup_providers.dart';
import '../backup/mobile_sync_backup_quick_sheet.dart';
import '../budget/budget_providers.dart'
    show budgetOffsetProvider, budgetOverviewForOffsetProvider;
import '../budget/budget_widgets.dart';
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../common/year_month_picker_dialog.dart';
import '../receipt/record_receipt_dialog.dart' show showRecordReceiptDialog;
import '../records/record_detail_page.dart'
    show RecordDetailPage, isGeneratedTransferFeeRecord, isRecordEditable;
import '../records/record_labels.dart';

bool _isHomeTopmostActive(BuildContext context) {
  if (!TickerMode.valuesOf(context).enabled) return false;
  BuildContext? cursor = context;
  while (cursor != null) {
    final route = ModalRoute.of(cursor);
    if (route != null && !route.isCurrent) {
      return false;
    }
    final nav = Navigator.maybeOf(cursor);
    if (nav == null) break;
    final nextContext = nav.context;
    final parentNav = Navigator.maybeOf(nextContext);
    if (identical(parentNav, nav)) break;
    cursor = nextContext;
  }
  final router = GoRouter.maybeOf(context);
  if (router != null) {
    final path = topmostRouterLocation(router);
    if (path != '/') return false;
  }
  return true;
}

bool canDuplicateRecord(
  LedgerRecord r, {
  bool hasSavingsLink = false,
  bool hasFixedDepositLink = false,
}) {
  if (hasSavingsLink || hasFixedDepositLink) return false;
  const supportedTypes = <int>{
    RecordType.expense,
    RecordType.income,
    RecordType.transfer,
    RecordType.reimbursable,
    RecordType.advanceIncome,
    RecordType.advanceExpense,
  };
  if (!supportedTypes.contains(r.type)) return false;
  if (r.moneyMinor < BigInt.zero) return false;
  if (isInstallmentGeneratedRecord(r.installment)) return false;
  final rel = RecordRelations.parse(r.relInfo);
  final childOf = rel.refunds?.originId ?? rel.reimbursements?.originId;
  if (childOf != null && childOf.isNotEmpty) return false;
  final extra = RecordExtra.parse(r.extraInfo);
  if (isAdvanceSettlementChildRecord(extra)) return false;
  return true;
}

String _buildDuplicateRecordRoute(LedgerRecord r) {
  final targetType = r.type;
  final extra = RecordExtra.parse(r.extraInfo);
  final snap = extra.currency;
  final discMinor = (r.discountMinor != null && r.discountMinor! > BigInt.zero)
      ? r.discountMinor!
      : BigInt.zero;

  String? amountStr;
  String? toAmountStr;
  String? scStr;
  if (targetType == RecordType.transfer) {
    if (r.moneyMinor > BigInt.zero) {
      amountStr = formatMinor(r.moneyMinor);
    }
    if (snap != null && snap.isValid && snap.assetNet != null) {
      toAmountStr = formatMinor(snap.assetNet!);
    }
  } else if (snap != null && snap.isValid) {
    final sc = normalizeCurrency(snap.sourceCode);
    final ac = normalizeCurrency(snap.assetCode);
    final netSource = snap.sourceGross > discMinor
        ? snap.sourceGross - discMinor
        : BigInt.zero;
    if (netSource > BigInt.zero || discMinor > BigInt.zero) {
      amountStr = formatMinor(netSource);
    }
    if (sc != null && ac != null && sc != ac) {
      scStr = sc;
    }
  } else if (r.moneyMinor > BigInt.zero || discMinor > BigInt.zero) {
    amountStr = formatMinor(r.moneyMinor);
  }

  final query = <String, String>{
    'copyFrom': r.recordId,
    'type': '$targetType',
    if (amountStr != null) 'amount': amountStr,
    if (toAmountStr != null) 'toAmount': toAmountStr,
    if (discMinor > BigInt.zero &&
        (targetType == RecordType.expense || targetType == RecordType.income))
      'discount': formatMinor(discMinor),
    if (scStr != null) 'sc': scStr,
    if (r.remark.trim().isNotEmpty) 'remark': r.remark.trim(),
  };
  if (targetType == RecordType.transfer) {
    if (r.fromAssetId > 0) query['from'] = '${r.fromAssetId}';
    if (r.toAssetId > 0) query['to'] = '${r.toAssetId}';
  } else {
    if (r.recordCatId > 0) query['cat'] = '${r.recordCatId}';
    final effectiveAsset = targetType == RecordType.reimbursable
        ? effectiveReimburseAssetId(r.fromAssetId, r.assetId)
        : (r.assetId > 0 ? r.assetId : r.fromAssetId);
    if (effectiveAsset > 0) {
      query['asset'] = '$effectiveAsset';
      query['assetId'] = '$effectiveAsset';
    }
  }
  return Uri(path: '/record/new', queryParameters: query).toString();
}

class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key});

  @override
  ConsumerState<HomePage> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage> {
  final _deleteCommandIds = CommandIds();
  final _homeFocusNode = FocusNode(debugLabel: 'HomeDesktopFocus');
  bool _pickingBook = false;
  String? _selectedRecordId;
  bool _selectedViaRelatedJump = false;
  int? _lastBookId;
  int? _lastPeriodOffset;

  @override
  void dispose() {
    _homeFocusNode.dispose();
    super.dispose();
  }

  KeyEventResult _handleFocusKeyEvent(FocusNode node, KeyEvent event) {
    if (!mounted) return KeyEventResult.ignored;
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    if (_selectedRecordId == null) return KeyEventResult.ignored;
    if (!DesktopAdaptive.isExpandedDesktop(context)) {
      return KeyEventResult.ignored;
    }

    final hw = HardwareKeyboard.instance;
    if (hw.isControlPressed ||
        hw.isAltPressed ||
        hw.isMetaPressed ||
        hw.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    if (!_isHomeTopmostActive(context)) {
      return KeyEventResult.ignored;
    }
    setState(() {
      _selectedRecordId = null;
      _selectedViaRelatedJump = false;
    });
    return KeyEventResult.handled;
  }

  void _handleOpenRecordDetail(String recordId) {
    if (DesktopAdaptive.isExpandedDesktop(context)) {
      setState(() {
        _selectedRecordId = recordId;
        _selectedViaRelatedJump = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _selectedRecordId == null) return;
        if (!_homeFocusNode.hasFocus && _isHomeTopmostActive(context)) {
          _homeFocusNode.requestFocus();
        }
      });
    } else {
      context.push('/record/$recordId');
    }
  }

  Future<void> _handleDeleteRecordFromMenu(LedgerRecord r) async {
    if (isGeneratedTransferFeeRecord(r)) return;
    final ok = await confirm(
      context,
      title: '删除这笔账单？',
      message: r.type == RecordType.transfer
          ? '转账及其手续费会一并删除，账户余额会恢复。'
          : '删除后账户余额会恢复。',
      ok: '删除',
    );
    if (!ok || !mounted) return;
    try {
      final service = await ref.read(ledgerServiceProvider.future);
      await service.deleteRecord(
        commandId: _deleteCommandIds.forPayload(['home-delete', r.recordId]),
        recordId: r.recordId,
      );
      await syncDesktopWidgetsBestEffort(ref);
      if (mounted && _selectedRecordId == r.recordId) {
        setState(() {
          _selectedRecordId = null;
          _selectedViaRelatedJump = false;
        });
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text(safeMessage(e))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final book = ref.watch(currentBookProvider);
    final bookId = book.value?.id;
    if (_lastBookId != null && bookId != null && _lastBookId != bookId) {
      _selectedRecordId = null;
      _selectedViaRelatedJump = false;
    }
    if (bookId != null) {
      _lastBookId = bookId;
    }

    final currentPeriodOffset = ref.watch(periodOffsetProvider);
    if (_lastPeriodOffset != null && _lastPeriodOffset != currentPeriodOffset) {
      _selectedRecordId = null;
      _selectedViaRelatedJump = false;
    }
    _lastPeriodOffset = currentPeriodOffset;

    final periodRecords = ref.watch(periodRecordsProvider);
    if (_selectedRecordId != null) {
      if (!_selectedViaRelatedJump) {
        if (periodRecords is AsyncData<List<LedgerRecord>> &&
            !periodRecords.value.any((r) => r.recordId == _selectedRecordId)) {
          _selectedRecordId = null;
        }
      } else if (ref.exists(databaseProvider)) {
        final selectedAsync = ref.watch(recordProvider(_selectedRecordId!));
        if (selectedAsync is AsyncData<LedgerRecord?> &&
            selectedAsync.value == null) {
          _selectedRecordId = null;
          _selectedViaRelatedJump = false;
        }
      }
    }

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isExpandedDesktop = DesktopAdaptive.isExpandedDesktop(context);
    final quickEntryVis =
        (ref.exists(databaseProvider) || ref.exists(cloudSyncSettingsProvider))
        ? ref.watch(quickSyncEntryVisibilityProvider)
        : (showHome: false, showMe: false);

    Widget body;
    if (!isDesktop && !isExpandedDesktop) {
      body = const _HomeBody();
    } else {
      final selectedId = isExpandedDesktop ? _selectedRecordId : null;
      final masterPane = _DesktopHomeBody(
        isExpandedDesktop: isExpandedDesktop,
        selectedRecordId: selectedId,
        onOpenRecordDetail: _handleOpenRecordDetail,
        onDeleteRecord: _handleDeleteRecordFromMenu,
      );
      final scheme = Theme.of(context).colorScheme;
      body = Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: masterPane),
          if (selectedId != null) ...[
            VerticalDivider(
              width: 1,
              thickness: 1,
              color: scheme.outlineVariant.withValues(alpha: 0.45),
            ),
            SizedBox(
              key: const Key('home-record-detail-pane'),
              width: 392,
              child: HeroMode(
                enabled: false,
                child: RecordDetailPage(
                  key: ValueKey('pane-record-$selectedId'),
                  recordId: selectedId,
                  embeddedInPane: true,
                  onClosePane: () => setState(() {
                    _selectedRecordId = null;
                    _selectedViaRelatedJump = false;
                  }),
                  onSelectRelatedRecord: (id) => setState(() {
                    _selectedRecordId = id;
                    _selectedViaRelatedJump = true;
                  }),
                ),
              ),
            ),
          ],
        ],
      );
    }

    final hasExpandedSidebar =
        isExpandedDesktop &&
        context.findAncestorWidgetOfExactType<DesktopNavigationScaffold>() !=
            null;

    final scaffold = Scaffold(
      appBar: hasExpandedSidebar
          ? AppBar(title: const Text('账单明细'))
          : AppBar(
              title: InkWell(
                key: const Key('book-picker'),
                borderRadius: BorderRadius.circular(8),
                onTap: _pickBook,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 2,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          book.value?.name ??
                              (Localizations.localeOf(context).languageCode ==
                                      'zh'
                                  ? '帐屿'
                                  : 'TallyIsle'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const Icon(Icons.arrow_drop_down),
                    ],
                  ),
                ),
              ),
              actions: [
                if (!isDesktop && quickEntryVis.showHome)
                  IconButton(
                    key: const Key('home-sync-backup-button'),
                    tooltip: '同步与备份',
                    icon: const Icon(Icons.cloud_sync_outlined),
                    onPressed: () => showMobileSyncBackupQuickSheet(context),
                  ),
                IconButton(
                  key: const Key('home-calendar-button'),
                  tooltip: '日历',
                  icon: const Icon(Icons.calendar_month),
                  onPressed: () => context.push('/calendar'),
                ),
                IconButton(
                  key: const Key('home-search-button'),
                  tooltip: '搜索',
                  icon: const Icon(Icons.search),
                  onPressed: () => context.push('/search'),
                ),
              ],
            ),
      body: body,
    );

    if (!isDesktop && !isExpandedDesktop) {
      return scaffold;
    }
    return Focus(
      focusNode: _homeFocusNode,
      autofocus: isExpandedDesktop && _selectedRecordId != null,
      onKeyEvent: _handleFocusKeyEvent,
      child: scaffold,
    );
  }

  Future<void> _pickBook() async {
    if (_pickingBook) return;
    _pickingBook = true;
    try {
      await showBookSwitcher(context, ref);
    } finally {
      _pickingBook = false;
    }
  }
}

Future<void> _openHomePeriodPicker(BuildContext context, WidgetRef ref) async {
  final book = ref.read(currentBookProvider).value;
  final startDay = book?.startDay ?? 1;
  final activeNowPeriod = BillingPeriod.containing(DateTime.now(), startDay);
  final currentPeriod =
      ref.read(currentPeriodProvider).value ?? activeNowPeriod;
  final picked = await showYearMonthPickerDialog(
    context,
    initialYear: currentPeriod.year,
    initialMonth: currentPeriod.month,
    currentYear: activeNowPeriod.year,
    currentMonth: activeNowPeriod.month,
  );
  if (picked == null || !context.mounted) return;
  final nowPeriod = BillingPeriod.containing(DateTime.now(), startDay);
  final newOffset =
      (picked.year - nowPeriod.year) * 12 + (picked.month - nowPeriod.month);
  ref.read(periodOffsetProvider.notifier).setOffset(newOffset);
}

class _HomeResetPeriodPill extends StatelessWidget {
  const _HomeResetPeriodPill({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      color: scheme.secondaryContainer,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const Key('home-reset-period-btn'),
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          child: Text(
            '回本月',
            maxLines: 1,
            softWrap: false,
            style: theme.textTheme.labelSmall?.copyWith(
              color: scheme.onSecondaryContainer,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact borderless rounded strip displayed at the top of the home record
/// list when pending smart/auto-captured drafts await user review.
class HomePendingDraftsBanner extends StatelessWidget {
  const HomePendingDraftsBanner({
    super.key = const Key('home_pending_drafts_banner'),
    required this.draftCount,
    this.showBanner = true,
  });

  final int draftCount;
  final bool showBanner;

  @override
  Widget build(BuildContext context) {
    if (draftCount <= 0 || !showBanner) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
      child: Material(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(kTallyCardRadius),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              Icon(
                Icons.bolt_rounded,
                size: 18,
                color: scheme.onSecondaryContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '有 $draftCount 笔智能识别账单待确认',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSecondaryContainer,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              TallySoftButton(
                key: const Key('home_pending_drafts_action'),
                compact: true,
                minimumSize: const Size(0, 30),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
                onPressed: () =>
                    context.push('/automation/auto-bill?tab=drafts'),
                child: const FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text('去核对', maxLines: 1, softWrap: false),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PinnedHomePeriodHeaderDelegate extends SliverPersistentHeaderDelegate {
  const _PinnedHomePeriodHeaderDelegate({
    required this.surfaceColor,
    required this.periodTitle,
    required this.periodOffset,
    required this.isExpandedDesktop,
    required this.showWideAssetPill,
    required this.hideAssetMoney,
    required this.assetOverview,
    required this.onPreviousPeriod,
    required this.onNextPeriod,
    required this.onPickPeriod,
    required this.onResetPeriod,
    required this.onOpenAssets,
    required this.textScale,
    required this.colorScheme,
    required this.textTheme,
  });

  static const double kHeight = 48.0;

  final Color surfaceColor;
  final String periodTitle;
  final int periodOffset;
  final bool isExpandedDesktop;
  final bool showWideAssetPill;
  final bool hideAssetMoney;
  final AssetOverview? assetOverview;
  final VoidCallback onPreviousPeriod;
  final VoidCallback onNextPeriod;
  final VoidCallback onPickPeriod;
  final VoidCallback onResetPeriod;
  final VoidCallback? onOpenAssets;
  final TextScaler textScale;
  final ColorScheme colorScheme;
  final TextTheme textTheme;

  @override
  double get minExtent => kHeight;

  @override
  double get maxExtent => kHeight;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      key: const Key('home-pinned-period-header'),
      color: scheme.surface,
      child: SizedBox(
        height: kHeight,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: isExpandedDesktop
              ? _buildExpandedContent(theme, scheme)
              : _buildCompactContent(theme),
        ),
      ),
    );
  }

  Widget _buildCompactContent(ThemeData theme) {
    return Row(
      children: [
        IconButton(
          tooltip: '上一期',
          visualDensity: VisualDensity.compact,
          constraints: const BoxConstraints.tightFor(width: 40, height: 40),
          padding: EdgeInsets.zero,
          style: const ButtonStyle(
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onPressed: onPreviousPeriod,
          icon: const Icon(Icons.chevron_left),
        ),
        Expanded(
          child: Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: InkWell(
                    key: const Key('home-period-picker-trigger'),
                    borderRadius: BorderRadius.circular(8),
                    onTap: onPickPeriod,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      child: Text(
                        periodTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                  ),
                ),
                if (periodOffset != 0) ...[
                  const SizedBox(width: 6),
                  _HomeResetPeriodPill(onTap: onResetPeriod),
                ],
              ],
            ),
          ),
        ),
        IconButton(
          tooltip: '下一期',
          visualDensity: VisualDensity.compact,
          constraints: const BoxConstraints.tightFor(width: 40, height: 40),
          padding: EdgeInsets.zero,
          style: const ButtonStyle(
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onPressed: onNextPeriod,
          icon: const Icon(Icons.chevron_right),
        ),
      ],
    );
  }

  Widget _buildExpandedContent(ThemeData theme, ColorScheme scheme) {
    final periodStrip = Container(
      decoration: BoxDecoration(
        color: tallyCardColorFromScheme(scheme),
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '上一期',
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints.tightFor(width: 32, height: 32),
            padding: EdgeInsets.zero,
            style: const ButtonStyle(
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: onPreviousPeriod,
            icon: const Icon(Icons.chevron_left, size: 20),
          ),
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 96),
            child: InkWell(
              key: const Key('home-period-picker-trigger'),
              borderRadius: BorderRadius.circular(8),
              onTap: onPickPeriod,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                child: Text(
                  periodTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: '下一期',
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints.tightFor(width: 32, height: 32),
            padding: EdgeInsets.zero,
            style: const ButtonStyle(
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: onNextPeriod,
            icon: const Icon(Icons.chevron_right, size: 20),
          ),
          if (periodOffset != 0) ...[
            const SizedBox(width: 2),
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: _HomeResetPeriodPill(onTap: onResetPeriod),
            ),
          ],
        ],
      ),
    );

    if (showWideAssetPill && onOpenAssets != null) {
      return Row(
        children: [
          periodStrip,
          const SizedBox(width: 12),
          Expanded(
            child: Align(
              alignment: Alignment.centerRight,
              child: _DesktopAssetSummaryPill(
                overview: assetOverview,
                hideMoney: hideAssetMoney,
                onTap: onOpenAssets!,
              ),
            ),
          ),
        ],
      );
    }

    return Row(children: [Flexible(child: periodStrip)]);
  }

  @override
  bool shouldRebuild(covariant _PinnedHomePeriodHeaderDelegate oldDelegate) {
    return surfaceColor != oldDelegate.surfaceColor ||
        periodTitle != oldDelegate.periodTitle ||
        periodOffset != oldDelegate.periodOffset ||
        isExpandedDesktop != oldDelegate.isExpandedDesktop ||
        showWideAssetPill != oldDelegate.showWideAssetPill ||
        hideAssetMoney != oldDelegate.hideAssetMoney ||
        assetOverview?.netAsset != oldDelegate.assetOverview?.netAsset ||
        assetOverview?.totalAsset != oldDelegate.assetOverview?.totalAsset ||
        assetOverview?.totalLiabilities !=
            oldDelegate.assetOverview?.totalLiabilities ||
        textScale != oldDelegate.textScale ||
        colorScheme != oldDelegate.colorScheme ||
        textTheme != oldDelegate.textTheme;
  }
}

class _HomeBody extends ConsumerStatefulWidget {
  const _HomeBody();

  @override
  ConsumerState<_HomeBody> createState() => _HomeBodyState();
}

class _HomeBodyState extends ConsumerState<_HomeBody> {
  final ScrollController _scrollController = ScrollController();
  int? _lastBookId;
  int? _lastPeriodOffset;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _resetScrollToTop() {
    if (_scrollController.hasClients && _scrollController.offset > 0) {
      _scrollController.jumpTo(0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final period = ref.watch(currentPeriodProvider);
    final summary = ref.watch(periodSummaryProvider);
    final records = ref.watch(periodRecordsProvider);
    final bookId = ref.watch(currentBookIdProvider).value;
    final categories = bookId == null
        ? const <RecordCategory>[]
        : ref.watch(categoriesProvider(bookId)).value ?? const [];
    final assets = ref.watch(assetsProvider).value ?? const <Asset>[];
    final settings =
        ref.watch(appSettingsProvider).value ?? AppSettings.defaults;
    final draftCount = ref.watch(autoBillDraftCountProvider);
    final showDraftBanner =
        draftCount > 0 &&
        (ref.watch(autoBillSettingsProvider).value?.showHomeDraftBanner ??
            true);
    final assetOverview = ref.watch(assetOverviewProvider).value;
    final periodOffset = ref.watch(periodOffsetProvider);
    final offset = ref.read(periodOffsetProvider.notifier);

    _lastPeriodOffset ??= periodOffset;
    if (bookId != null) {
      _lastBookId ??= bookId;
    }

    ref.listen<int>(periodOffsetProvider, (prev, next) {
      if (_lastPeriodOffset != null && _lastPeriodOffset != next) {
        _resetScrollToTop();
      }
      _lastPeriodOffset = next;
    });
    ref.listen<AsyncValue<int>>(currentBookIdProvider, (prev, next) {
      final nextId = next.value;
      if (nextId == null) return;
      if (_lastBookId != null && _lastBookId != nextId) {
        _resetScrollToTop();
      }
      _lastBookId = nextId;
    });

    final periodTitle = period.value == null
        ? ''
        : '${period.value!.year}年${period.value!.month}月';
    final theme = Theme.of(context);

    return PeriodSwipeRegion(
      onPrevious: offset.previous,
      onNext: offset.next,
      child: CustomScrollView(
        controller: _scrollController,
        slivers: [
          SliverPersistentHeader(
            pinned: true,
            delegate: _PinnedHomePeriodHeaderDelegate(
              surfaceColor: theme.colorScheme.surface,
              periodTitle: periodTitle,
              periodOffset: periodOffset,
              isExpandedDesktop: false,
              showWideAssetPill: false,
              hideAssetMoney: settings.hideAssetMoney,
              assetOverview: assetOverview,
              onPreviousPeriod: offset.previous,
              onNextPeriod: offset.next,
              onPickPeriod: () => _openHomePeriodPicker(context, ref),
              onResetPeriod: offset.reset,
              onOpenAssets: null,
              textScale: MediaQuery.textScalerOf(context),
              colorScheme: theme.colorScheme,
              textTheme: theme.textTheme,
            ),
          ),
          if (settings.showHomeAssetSummaryBanner)
            SliverToBoxAdapter(
              child: _HomeAssetSummaryBanner(
                overview: assetOverview,
                hideMoney: settings.hideAssetMoney,
                onTap: () => context.go('/assets'),
              ),
            ),
          SliverToBoxAdapter(
            child: _SummaryCard(summary.value ?? IncomeExpense.zero),
          ),
          if (settings.showHomeBudgetCard && periodOffset == 0)
            SliverToBoxAdapter(
              child: BudgetSummaryCard(
                fixedOffset: 0,
                hideWhenEmpty: true,
                onTap: () {
                  ref.read(budgetOffsetProvider.notifier).reset();
                  context.push('/budget');
                },
              ),
            ),
          if (showDraftBanner)
            SliverToBoxAdapter(
              child: HomePendingDraftsBanner(draftCount: draftCount),
            ),
          ...switch (records) {
            AsyncData(:final value) when value.isEmpty => [
              const SliverFillRemaining(
                hasScrollBody: false,
                child: TallyEmptyState(
                  icon: Icons.receipt_long_outlined,
                  title: '本期暂无账单',
                  subtitle: '记下一笔日常收支，清晰掌握本期账目流向',
                ),
              ),
            ],
            AsyncData(:final value) => [
              SliverList.list(
                children: _grouped(context, value, categories, assets),
              ),
              const SliverToBoxAdapter(child: SizedBox(height: 96)),
            ],
            AsyncError(:final error) => [
              SliverFillRemaining(child: ErrorView(error)),
            ],
            _ => [const SliverFillRemaining(child: Loading())],
          },
        ],
      ),
    );
  }

  List<Widget> _grouped(
    BuildContext context,
    List<LedgerRecord> records,
    List<RecordCategory> categories,
    List<Asset> assets,
  ) {
    return <Widget>[
      const SizedBox(height: 4),
      for (final group in groupRecordsByDay(records))
        TallyDailyRecordCard(
          day: group.day,
          records: group.records,
          children: [
            for (final r in group.records)
              () {
                final info = _resolveRecordDisplayInfo(r, categories, assets);
                return _HomeRecordTile(
                  record: r,
                  label: info.label,
                  categoryName: info.categoryName,
                  categoryIcon: info.categoryIcon,
                  parentCategoryIcon: info.parentCategoryIcon,
                  categoryColor: info.categoryColor,
                );
              }(),
          ],
        ),
    ];
  }
}

final class _RecordDisplayInfo {
  const _RecordDisplayInfo({
    required this.label,
    this.categoryName,
    this.categoryIcon,
    this.parentCategoryIcon,
    this.categoryColor,
  });

  final RecordLabel label;
  final String? categoryName;
  final String? categoryIcon;
  final String? parentCategoryIcon;
  final String? categoryColor;
}

_RecordDisplayInfo _resolveRecordDisplayInfo(
  LedgerRecord r,
  List<RecordCategory> categories,
  List<Asset> assets,
) {
  final label = recordLabel(r, categories, assets);
  final cat = r.recordCatId == noRef
      ? null
      : categories.where((c) => c.id == r.recordCatId).firstOrNull;
  final parentCat = (cat != null && cat.parentCatId != noRef)
      ? categories.where((c) => c.id == cat.parentCatId).firstOrNull
      : null;
  final catDisplayName = cat == null
      ? null
      : (parentCat != null ? '${parentCat.name} · ${cat.name}' : cat.name);
  final catColor = (cat?.colorFill != null && cat!.colorFill!.trim().isNotEmpty)
      ? cat.colorFill
      : parentCat?.colorFill;
  return _RecordDisplayInfo(
    label: label,
    categoryName: catDisplayName,
    categoryIcon: cat?.icon,
    parentCategoryIcon: parentCat?.icon,
    categoryColor: catColor,
  );
}

typedef _DesktopRecordLocks = ({
  Set<String> savingsRecordIds,
  Set<String> advanceOriginsWithChildren,
  Set<String> siblingInstallmentKeys,
});

const _emptyDesktopRecordLocks = (
  savingsRecordIds: <String>{},
  advanceOriginsWithChildren: <String>{},
  siblingInstallmentKeys: <String>{},
);

final _desktopRecordLocksProvider = StreamProvider<_DesktopRecordLocks>((
  ref,
) async* {
  final db = await ref.watch(databaseProvider.future);
  yield* db
      .customSelect(
        'SELECT 1',
        readsFrom: {db.records, db.moneySavePlanRecords},
      )
      .watch()
      .asyncMap((_) async {
        final savRows = await db
            .customSelect(
              'SELECT record_id FROM money_save_plan_record '
              "WHERE record_id IS NOT NULL AND TRIM(record_id) != ''",
            )
            .get();
        final advRows = await db
            .customSelect(
              "SELECT DISTINCT json_extract(extra_info, '\$.adbi_origin_id') AS oid "
              'FROM record '
              "WHERE json_extract(extra_info, '\$.adbi_origin_id') IS NOT NULL",
            )
            .get();
        final instRows = await db
            .customSelect(
              'SELECT installment FROM record '
              "WHERE installment IS NOT NULL AND TRIM(installment) != '' "
              'GROUP BY installment HAVING COUNT(*) > 1',
            )
            .get();
        return (
          savingsRecordIds: {
            for (final row in savRows) row.read<String>('record_id').trim(),
          },
          advanceOriginsWithChildren: {
            for (final row in advRows)
              if ((row.read<String?>('oid') ?? '').trim().isNotEmpty)
                row.read<String>('oid').trim(),
          },
          siblingInstallmentKeys: {
            for (final row in instRows) row.read<String>('installment').trim(),
          },
        );
      });
});

class _DesktopHomeBody extends ConsumerStatefulWidget {
  const _DesktopHomeBody({
    required this.isExpandedDesktop,
    required this.selectedRecordId,
    required this.onOpenRecordDetail,
    required this.onDeleteRecord,
  });

  final bool isExpandedDesktop;
  final String? selectedRecordId;
  final ValueChanged<String> onOpenRecordDetail;
  final Future<void> Function(LedgerRecord) onDeleteRecord;

  @override
  ConsumerState<_DesktopHomeBody> createState() => _DesktopHomeBodyState();
}

class _DesktopHomeBodyState extends ConsumerState<_DesktopHomeBody> {
  final ScrollController _scrollController = ScrollController();
  int? _lastBookId;
  int? _lastPeriodOffset;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _resetScrollToTop() {
    if (_scrollController.hasClients && _scrollController.offset > 0) {
      _scrollController.jumpTo(0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final period = ref.watch(currentPeriodProvider);
    final summary = ref.watch(periodSummaryProvider);
    final records = ref.watch(periodRecordsProvider);
    final bookId = ref.watch(currentBookIdProvider).value;
    final categories = bookId == null
        ? const <RecordCategory>[]
        : ref.watch(categoriesProvider(bookId)).value ?? const [];
    final assets = ref.watch(assetsProvider).value ?? const <Asset>[];
    final locks = ref.exists(databaseProvider)
        ? (ref.watch(_desktopRecordLocksProvider).value ??
              _emptyDesktopRecordLocks)
        : _emptyDesktopRecordLocks;
    final settings =
        ref.watch(appSettingsProvider).value ?? AppSettings.defaults;
    final draftCount = ref.watch(autoBillDraftCountProvider);
    final showDraftBanner =
        draftCount > 0 &&
        (ref.watch(autoBillSettingsProvider).value?.showHomeDraftBanner ??
            true);
    final assetOverview = ref.watch(assetOverviewProvider).value;
    final periodOffset = ref.watch(periodOffsetProvider);
    final offset = ref.read(periodOffsetProvider.notifier);

    _lastPeriodOffset ??= periodOffset;
    if (bookId != null) {
      _lastBookId ??= bookId;
    }

    ref.listen<int>(periodOffsetProvider, (prev, next) {
      if (_lastPeriodOffset != null && _lastPeriodOffset != next) {
        _resetScrollToTop();
      }
      _lastPeriodOffset = next;
    });
    ref.listen<AsyncValue<int>>(currentBookIdProvider, (prev, next) {
      final nextId = next.value;
      if (nextId == null) return;
      if (_lastBookId != null && _lastBookId != nextId) {
        _resetScrollToTop();
      }
      _lastBookId = nextId;
    });

    final periodTitle = period.value == null
        ? ''
        : '${period.value!.year}年${period.value!.month}月';
    final theme = Theme.of(context);

    return PeriodSwipeRegion(
      onPrevious: offset.previous,
      onNext: offset.next,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wideExpandedHeader =
              widget.isExpandedDesktop && constraints.maxWidth >= 560;
          return CustomScrollView(
            controller: _scrollController,
            slivers: [
              SliverPersistentHeader(
                pinned: true,
                delegate: _PinnedHomePeriodHeaderDelegate(
                  surfaceColor: theme.colorScheme.surface,
                  periodTitle: periodTitle,
                  periodOffset: periodOffset,
                  isExpandedDesktop: widget.isExpandedDesktop,
                  showWideAssetPill:
                      wideExpandedHeader && settings.showHomeAssetSummaryBanner,
                  hideAssetMoney: settings.hideAssetMoney,
                  assetOverview: assetOverview,
                  onPreviousPeriod: offset.previous,
                  onNextPeriod: offset.next,
                  onPickPeriod: () => _openHomePeriodPicker(context, ref),
                  onResetPeriod: offset.reset,
                  onOpenAssets: () => context.go('/assets'),
                  textScale: MediaQuery.textScalerOf(context),
                  colorScheme: theme.colorScheme,
                  textTheme: theme.textTheme,
                ),
              ),
              if (widget.isExpandedDesktop)
                SliverToBoxAdapter(
                  child: _DesktopExpandedOverviewHeader(
                    summary: summary.value ?? IncomeExpense.zero,
                    showNarrowAssetBanner:
                        !wideExpandedHeader &&
                        settings.showHomeAssetSummaryBanner,
                    hideAssetMoney: settings.hideAssetMoney,
                    assetOverview: assetOverview,
                    onOpenAssets: () => context.go('/assets'),
                    showBudgetCard:
                        settings.showHomeBudgetCard && periodOffset == 0,
                    onOpenBudget: () {
                      ref.read(budgetOffsetProvider.notifier).reset();
                      context.push('/budget');
                    },
                  ),
                )
              else ...[
                if (settings.showHomeAssetSummaryBanner)
                  SliverToBoxAdapter(
                    child: _HomeAssetSummaryBanner(
                      overview: assetOverview,
                      hideMoney: settings.hideAssetMoney,
                      onTap: () => context.go('/assets'),
                    ),
                  ),
                SliverToBoxAdapter(
                  child: _SummaryCard(summary.value ?? IncomeExpense.zero),
                ),
                if (settings.showHomeBudgetCard && periodOffset == 0)
                  SliverToBoxAdapter(
                    child: BudgetSummaryCard(
                      fixedOffset: 0,
                      hideWhenEmpty: true,
                      onTap: () {
                        ref.read(budgetOffsetProvider.notifier).reset();
                        context.push('/budget');
                      },
                    ),
                  ),
              ],
              if (showDraftBanner)
                SliverToBoxAdapter(
                  child: HomePendingDraftsBanner(draftCount: draftCount),
                ),
              ...switch (records) {
                AsyncData(:final value) when value.isEmpty => [
                  const SliverFillRemaining(
                    hasScrollBody: false,
                    child: TallyEmptyState(
                      icon: Icons.receipt_long_outlined,
                      title: '本期暂无账单',
                      subtitle: '记下一笔日常收支，清晰掌握本期账目流向',
                    ),
                  ),
                ],
                AsyncData(:final value) => [
                  SliverList.list(
                    children: _buildDesktopGrouped(
                      context,
                      value,
                      categories,
                      assets,
                      locks,
                    ),
                  ),
                  const SliverToBoxAdapter(child: SizedBox(height: 64)),
                ],
                AsyncError(:final error) => [
                  SliverFillRemaining(child: ErrorView(error)),
                ],
                _ => [const SliverFillRemaining(child: Loading())],
              },
            ],
          );
        },
      ),
    );
  }

  List<Widget> _buildDesktopGrouped(
    BuildContext context,
    List<LedgerRecord> records,
    List<RecordCategory> categories,
    List<Asset> assets,
    _DesktopRecordLocks locks,
  ) {
    final fdRecordIds = <String>{};
    for (final a in assets) {
      final raw = a.fixedDepositInfo;
      if (raw == null || raw.trim().isEmpty) continue;
      try {
        for (final item in decodeFixedDepositList(raw)) {
          final tr = item.transferRecordId;
          final adj = item.adjustRecordId;
          final inc = item.incomeRecordId;
          if (tr != null && tr.isNotEmpty) fdRecordIds.add(tr);
          if (adj != null && adj.isNotEmpty) fdRecordIds.add(adj);
          if (inc != null && inc.isNotEmpty) fdRecordIds.add(inc);
        }
      } on Object {
        // Ignore malformed JSON on display path.
      }
    }
    return <Widget>[
      const SizedBox(height: 4),
      for (final group in groupRecordsByDay(records))
        TallyDailyRecordCard(
          day: group.day,
          records: group.records,
          children: [
            for (final r in group.records)
              () {
                final info = _resolveRecordDisplayInfo(r, categories, assets);
                return _DesktopHomeRecordTile(
                  record: r,
                  label: info.label,
                  categoryName: info.categoryName,
                  categoryIcon: info.categoryIcon,
                  parentCategoryIcon: info.parentCategoryIcon,
                  categoryColor: info.categoryColor,
                  selected: widget.selectedRecordId == r.recordId,
                  hasSavingsLink: locks.savingsRecordIds.contains(r.recordId),
                  hasFixedDepositLink: fdRecordIds.contains(r.recordId),
                  hasAdvanceChildren: locks.advanceOriginsWithChildren.contains(
                    r.recordId,
                  ),
                  hasSiblingInstallment:
                      r.installment != null &&
                      locks.siblingInstallmentKeys.contains(
                        r.installment!.trim(),
                      ),
                  onOpenDetail: () => widget.onOpenRecordDetail(r.recordId),
                  onDelete: () => widget.onDeleteRecord(r),
                );
              }(),
          ],
        ),
    ];
  }
}

class _DesktopExpandedOverviewHeader extends ConsumerWidget {
  const _DesktopExpandedOverviewHeader({
    required this.summary,
    required this.showNarrowAssetBanner,
    this.hideAssetMoney = false,
    required this.assetOverview,
    required this.onOpenAssets,
    required this.showBudgetCard,
    required this.onOpenBudget,
  });

  final IncomeExpense summary;
  final bool showNarrowAssetBanner;
  final bool hideAssetMoney;
  final AssetOverview? assetOverview;
  final VoidCallback onOpenAssets;
  final bool showBudgetCard;
  final VoidCallback onOpenBudget;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final budgetOverview = showBudgetCard
        ? ref.watch(budgetOverviewForOffsetProvider(0)).value
        : null;
    final hasPopulatedBudget =
        showBudgetCard &&
        budgetOverview?.totalBudget != null &&
        budgetOverview?.totalUsage != null;

    final budgetCardWidget = showBudgetCard
        ? BudgetSummaryCard(
            fixedOffset: 0,
            hideWhenEmpty: true,
            onTap: onOpenBudget,
          )
        : null;

    return LayoutBuilder(
      key: const Key('home-desktop-overview'),
      builder: (context, constraints) {
        final sideBySideBudget =
            hasPopulatedBudget && constraints.maxWidth >= 680;

        return Padding(
          padding: const EdgeInsets.only(top: 2, bottom: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (showNarrowAssetBanner)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
                  child: _DesktopAssetSummaryPill(
                    overview: assetOverview,
                    hideMoney: hideAssetMoney,
                    onTap: onOpenAssets,
                  ),
                ),
              if (sideBySideBudget && budgetCardWidget != null)
                IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        flex: 11,
                        child: _DesktopCompactSummaryCard(
                          summary: summary,
                          margin: const EdgeInsets.fromLTRB(16, 6, 0, 6),
                        ),
                      ),
                      Expanded(flex: 10, child: budgetCardWidget),
                    ],
                  ),
                )
              else ...[
                _DesktopCompactSummaryCard(
                  summary: summary,
                  margin: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 4,
                  ),
                ),
                ?budgetCardWidget,
              ],
            ],
          ),
        );
      },
    );
  }
}

class _DesktopAssetSummaryPill extends StatelessWidget {
  const _DesktopAssetSummaryPill({
    required this.overview,
    this.hideMoney = false,
    required this.onTap,
  });

  final AssetOverview? overview;
  final bool hideMoney;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final net = overview?.netAsset ?? BigInt.zero;
    final totalAsset = overview?.totalAsset ?? BigInt.zero;
    final totalLiability = overview?.totalLiabilities ?? BigInt.zero;
    final summaryText = hideMoney
        ? '净资产 ***  ·  资产 *** · 负债 ***'
        : '净资产 ¥${formatMinor(net)}  ·  资产 ¥${formatMinor(totalAsset)} · 负债 ¥${formatMinor(totalLiability)}';

    return Material(
      key: const Key('home-asset-summary-banner'),
      color: tallyCardColorFromScheme(scheme),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kTallyNestedRadius),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.account_balance_wallet_outlined,
                size: 17,
                color: scheme.primary,
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  summaryText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.chevron_right_rounded,
                size: 16,
                color: scheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DesktopCompactSummaryCard extends StatelessWidget {
  const _DesktopCompactSummaryCard({
    required this.summary,
    required this.margin,
  });

  final IncomeExpense summary;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    Widget metricCell(String label, BigInt v, Key key) => Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 4),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                formatMinor(v),
                key: key,
                maxLines: 1,
                softWrap: false,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );

    return Card(
      margin: margin,
      child: Center(
        heightFactor: 1.0,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 14),
          child: Row(
            children: [
              metricCell('结余', summary.balance, const Key('sum-balance')),
              SizedBox(
                height: 32,
                child: VerticalDivider(
                  width: 1,
                  thickness: 0.6,
                  color: scheme.outlineVariant.withValues(alpha: 0.45),
                ),
              ),
              metricCell('支出', summary.expense, const Key('sum-expense')),
              SizedBox(
                height: 32,
                child: VerticalDivider(
                  width: 1,
                  thickness: 0.6,
                  color: scheme.outlineVariant.withValues(alpha: 0.45),
                ),
              ),
              metricCell('收入', summary.income, const Key('sum-income')),
            ],
          ),
        ),
      ),
    );
  }
}

enum _RecordContextAction { detail, edit, duplicate, receipt, delete }

class _DesktopHomeRecordTile extends ConsumerStatefulWidget {
  const _DesktopHomeRecordTile({
    required this.record,
    required this.label,
    this.categoryName,
    this.categoryIcon,
    this.parentCategoryIcon,
    this.categoryColor,
    required this.selected,
    this.hasSavingsLink = false,
    this.hasFixedDepositLink = false,
    this.hasAdvanceChildren = false,
    this.hasSiblingInstallment = false,
    required this.onOpenDetail,
    required this.onDelete,
  });

  final LedgerRecord record;
  final RecordLabel label;
  final String? categoryName;
  final String? categoryIcon;
  final String? parentCategoryIcon;
  final String? categoryColor;
  final bool selected;
  final bool hasSavingsLink;
  final bool hasFixedDepositLink;
  final bool hasAdvanceChildren;
  final bool hasSiblingInstallment;
  final VoidCallback onOpenDetail;
  final Future<void> Function() onDelete;

  @override
  ConsumerState<_DesktopHomeRecordTile> createState() =>
      _DesktopHomeRecordTileState();
}

class _DesktopHomeRecordTileState
    extends ConsumerState<_DesktopHomeRecordTile> {
  bool _hovered = false;

  Future<void> _showContextMenu(Offset globalPosition) async {
    final r = widget.record;
    final editable = isRecordEditable(
      r,
      hasSavingsLink: widget.hasSavingsLink,
      hasFixedDepositLink: widget.hasFixedDepositLink,
      hasAdvanceChildren: widget.hasAdvanceChildren,
    );
    final duplicable = canDuplicateRecord(
      r,
      hasSavingsLink: widget.hasSavingsLink,
      hasFixedDepositLink: widget.hasFixedDepositLink,
    );
    final deletable =
        !isGeneratedTransferFeeRecord(r) && !widget.hasSiblingInstallment;
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    final localPos = overlay?.globalToLocal(globalPosition) ?? globalPosition;
    final position = RelativeRect.fromRect(
      localPos & const Size(1, 1),
      Offset.zero & (overlay?.size ?? const Size(1280, 800)),
    );

    final selected = await showMenu<_RecordContextAction>(
      context: context,
      position: position,
      items: <PopupMenuEntry<_RecordContextAction>>[
        const PopupMenuItem<_RecordContextAction>(
          value: _RecordContextAction.detail,
          child: Text('查看详情'),
        ),
        if (editable)
          const PopupMenuItem<_RecordContextAction>(
            value: _RecordContextAction.edit,
            child: Text('编辑'),
          ),
        if (duplicable)
          const PopupMenuItem<_RecordContextAction>(
            value: _RecordContextAction.duplicate,
            child: Text('复制再记一笔'),
          ),
        const PopupMenuItem<_RecordContextAction>(
          value: _RecordContextAction.receipt,
          child: Text('生成小票'),
        ),
        const PopupMenuDivider(),
        PopupMenuItem<_RecordContextAction>(
          value: _RecordContextAction.delete,
          enabled: deletable,
          child: const Text('删除'),
        ),
      ],
    );
    if (selected == null || !mounted) return;
    switch (selected) {
      case _RecordContextAction.detail:
        widget.onOpenDetail();
      case _RecordContextAction.edit:
        if (editable) {
          await context.push('/record/${r.recordId}/edit');
        }
      case _RecordContextAction.duplicate:
        await context.push(_buildDuplicateRecordRoute(r));
      case _RecordContextAction.receipt:
        await showRecordReceiptDialog(
          context,
          recordId: r.recordId,
          initialRecord: r,
        );
      case _RecordContextAction.delete:
        if (deletable) {
          await widget.onDelete();
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    final record = widget.record;
    final label = widget.label;
    final tags =
        ref.watch(recordTagsProvider(record.recordId)).value ?? const <Tag>[];
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final editable = isRecordEditable(
      record,
      hasSavingsLink: widget.hasSavingsLink,
      hasFixedDepositLink: widget.hasFixedDepositLink,
      hasAdvanceChildren: widget.hasAdvanceChildren,
    );
    final isRefund =
        (record.type == RecordType.expense ||
            record.type == RecordType.income) &&
        record.moneyMinor < BigInt.zero &&
        !isInstallmentGeneratedRecord(record.installment);

    Widget? subtitle;
    if (label.subtitle.isNotEmpty && tags.isEmpty) {
      subtitle = Text(
        label.subtitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(
          color: scheme.onSurfaceVariant,
        ),
      );
    } else if (label.subtitle.isNotEmpty || tags.isNotEmpty) {
      subtitle = Wrap(
        spacing: 6,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (label.subtitle.isNotEmpty)
            Text(
              label.subtitle,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          for (final t in tags)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: scheme.secondaryContainer.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                '#${t.name}',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.onSecondaryContainer,
                ),
              ),
            ),
        ],
      );
    }

    final bgColor = widget.selected
        ? scheme.secondaryContainer.withValues(alpha: _hovered ? 0.62 : 0.45)
        : (_hovered
              ? scheme.surfaceContainerHighest.withValues(alpha: 0.45)
              : Colors.transparent);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onSecondaryTapUp: (details) =>
              _showContextMenu(details.globalPosition),
          child: Material(
            color: bgColor,
            borderRadius: BorderRadius.circular(10),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: Key('record-${record.recordId}'),
              onTap: widget.onOpenDetail,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    RecordTypeIconAvatar(
                      recordType: record.type,
                      subType: record.subType,
                      isRefund: isRefund,
                      categoryName: widget.categoryName,
                      categoryIcon: widget.categoryIcon,
                      parentCategoryIcon: widget.parentCategoryIcon,
                      categoryColor: widget.categoryColor,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            label.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyLarge,
                          ),
                          if (subtitle != null) ...[
                            const SizedBox(height: 2),
                            subtitle,
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (_hovered) ...[
                      if (editable)
                        IconButton(
                          key: Key('record-hover-edit-${record.recordId}'),
                          tooltip: '编辑',
                          visualDensity: VisualDensity.compact,
                          constraints: const BoxConstraints.tightFor(
                            width: 30,
                            height: 30,
                          ),
                          padding: EdgeInsets.zero,
                          iconSize: 17,
                          icon: const Icon(Icons.edit_outlined),
                          onPressed: () =>
                              context.push('/record/${record.recordId}/edit'),
                        ),
                      IconButton(
                        key: Key('record-hover-detail-${record.recordId}'),
                        tooltip: '查看详情',
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints.tightFor(
                          width: 30,
                          height: 30,
                        ),
                        padding: EdgeInsets.zero,
                        iconSize: 17,
                        icon: const Icon(Icons.info_outline_rounded),
                        onPressed: widget.onOpenDetail,
                      ),
                      const SizedBox(width: 6),
                    ],
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 160),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Text(
                          label.amount,
                          maxLines: 1,
                          softWrap: false,
                          style: TextStyle(
                            color: record.type == RecordType.income
                                ? (theme.brightness == Brightness.dark
                                      ? Colors.green.shade300
                                      : Colors.green.shade700)
                                : null,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _HomeRecordTile extends ConsumerWidget {
  const _HomeRecordTile({
    required this.record,
    required this.label,
    this.categoryName,
    this.categoryIcon,
    this.parentCategoryIcon,
    this.categoryColor,
  });

  final LedgerRecord record;
  final RecordLabel label;
  final String? categoryName;
  final String? categoryIcon;
  final String? parentCategoryIcon;
  final String? categoryColor;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tags =
        ref.watch(recordTagsProvider(record.recordId)).value ?? const <Tag>[];
    final theme = Theme.of(context);
    final isRefund =
        (record.type == RecordType.expense ||
            record.type == RecordType.income) &&
        record.moneyMinor < BigInt.zero &&
        !isInstallmentGeneratedRecord(record.installment);

    Widget? subtitle;
    if (label.subtitle.isNotEmpty && tags.isEmpty) {
      subtitle = Text(label.subtitle);
    } else if (label.subtitle.isNotEmpty || tags.isNotEmpty) {
      subtitle = Wrap(
        spacing: 6,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (label.subtitle.isNotEmpty) Text(label.subtitle),
          for (final t in tags)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: theme.colorScheme.secondaryContainer.withValues(
                  alpha: 0.7,
                ),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                '#${t.name}',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSecondaryContainer,
                ),
              ),
            ),
        ],
      );
    }

    return ListTile(
      key: Key('record-${record.recordId}'),
      leading: RecordTypeIconAvatar(
        recordType: record.type,
        subType: record.subType,
        isRefund: isRefund,
        categoryName: categoryName,
        categoryIcon: categoryIcon,
        parentCategoryIcon: parentCategoryIcon,
        categoryColor: categoryColor,
      ),
      title: Text(label.title),
      subtitle: subtitle,
      trailing: Text(
        label.amount,
        style: TextStyle(
          color: record.type == RecordType.income
              ? (theme.brightness == Brightness.dark
                    ? Colors.green.shade300
                    : Colors.green.shade700)
              : null,
          fontWeight: FontWeight.w600,
        ),
      ),
      onTap: () => context.push('/record/${record.recordId}'),
    );
  }
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard(this.s);
  final IncomeExpense s;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget cell(String label, BigInt v, Key key) => Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Column(
          children: [
            Text(label, style: theme.textTheme.labelMedium),
            const SizedBox(height: 4),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                formatMinor(v),
                key: key,
                maxLines: 1,
                softWrap: false,
                style: theme.textTheme.titleMedium,
              ),
            ),
          ],
        ),
      ),
    );
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 20),
        child: Row(
          children: [
            cell('结余', s.balance, const Key('sum-balance')),
            cell('支出', s.expense, const Key('sum-expense')),
            cell('收入', s.income, const Key('sum-income')),
          ],
        ),
      ),
    );
  }
}

class _HomeAssetSummaryBanner extends StatelessWidget {
  const _HomeAssetSummaryBanner({
    required this.overview,
    this.hideMoney = false,
    required this.onTap,
  });

  final AssetOverview? overview;
  final bool hideMoney;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final net = overview?.netAsset ?? BigInt.zero;
    final totalAsset = overview?.totalAsset ?? BigInt.zero;
    final totalLiability = overview?.totalLiabilities ?? BigInt.zero;

    return Card(
      key: const Key('home-asset-summary-banner'),
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: InkWell(
        borderRadius: BorderRadius.circular(kTallyCardRadius),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(
            children: [
              Icon(
                Icons.account_balance_wallet_outlined,
                size: 18,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  hideMoney ? '净资产 ***' : '净资产 ¥${formatMinor(net)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  hideMoney
                      ? '资产 *** · 负债 ***'
                      : '资产 ¥${formatMinor(totalAsset)} · 负债 ¥${formatMinor(totalLiability)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: theme.textTheme.bodySmall,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
