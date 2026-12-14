import 'dart:async' show unawaited;

import 'package:drift/drift.dart' show Variable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';
import '../../app/desktop_shell.dart'
    show DesktopNavigationScaffold, PeriodSwipeRegion, topmostRouterLocation;
import '../../app/providers.dart';
import '../../core/failure.dart';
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
import '../../domain/rules/debt_rules.dart' show LoanInfo;
import '../../domain/rules/fixed_deposit.dart' show decodeFixedDepositList;
import '../../domain/rules/income_expense.dart';
import '../../domain/rules/installment_rules.dart'
    show InstallmentExtra, parseInstallmentRecordKey;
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
import '../periodic/periodic_page.dart' show PeriodicCatchUpSummaryBanner;
import '../periodic/periodic_providers.dart' show periodicCatchUpNoticeProvider;
import '../receipt/record_receipt_dialog.dart' show showRecordReceiptDialog;
import '../records/balance_adjust_editor_sheet.dart'
    show showBalanceAdjustEditSheetOrDialog;
import '../records/record_detail_page.dart'
    show
        RecordDetailPage,
        isGeneratedTransferFeeRecord,
        isRecordEditable,
        isStandaloneBalanceAdjustEditable;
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

bool isDesktopHomeRecordDeletable(
  LedgerRecord r, {
  bool hasSiblingInstallment = false,
  bool isEarlySettledInstallment = false,
  bool hasSavingsLink = false,
  bool hasFixedDepositLink = false,
  bool isDeductionSettledDepositPrincipal = false,
}) {
  return !isGeneratedTransferFeeRecord(r) &&
      !hasSiblingInstallment &&
      !isEarlySettledInstallment &&
      !hasSavingsLink &&
      !hasFixedDepositLink &&
      !isDeductionSettledDepositPrincipal;
}

bool _isPrincipalRecordOfDepositSet(
  LedgerRecord r,
  Set<int> deductionSettledDepositAssetIds,
) {
  if (deductionSettledDepositAssetIds.isEmpty) return false;
  if (r.type != RecordType.borrowIn &&
      r.type != RecordType.lendOut &&
      r.type != RecordType.repay &&
      r.type != RecordType.collect) {
    return false;
  }
  return (r.fromAssetId != noRef &&
          deductionSettledDepositAssetIds.contains(r.fromAssetId)) ||
      (r.toAssetId != noRef &&
          deductionSettledDepositAssetIds.contains(r.toAssetId)) ||
      (r.assetId != noRef &&
          deductionSettledDepositAssetIds.contains(r.assetId));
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
    final grossTransfer = r.moneyMinor + discMinor;
    if (grossTransfer > BigInt.zero) {
      amountStr = formatMinor(grossTransfer);
    }
    if (snap != null && snap.isValid && snap.assetNet != null) {
      toAmountStr = formatMinor(snap.assetNet!);
    }
  } else if (snap != null && snap.isValid) {
    final sc = normalizeCurrency(snap.sourceCode);
    final ac = normalizeCurrency(snap.assetCode);
    if (snap.sourceGross > BigInt.zero) {
      amountStr = formatMinor(snap.sourceGross);
    }
    if (sc != null && ac != null && sc != ac) {
      scStr = sc;
    }
  } else if (r.moneyMinor > BigInt.zero || discMinor > BigInt.zero) {
    amountStr = formatMinor(r.moneyMinor + discMinor);
  }

  final query = <String, String>{
    'copyFrom': r.recordId,
    'type': '$targetType',
    if (amountStr != null) 'amount': amountStr,
    if (toAmountStr != null) 'toAmount': toAmountStr,
    if (discMinor > BigInt.zero &&
        (targetType == RecordType.expense ||
            targetType == RecordType.income ||
            targetType == RecordType.transfer))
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
    final hasExpandedSidebar =
        isExpandedDesktop &&
        context.findAncestorWidgetOfExactType<DesktopNavigationScaffold>() !=
            null;
    final period = ref.watch(currentPeriodProvider);
    final periodTitle = period.value == null
        ? ''
        : '${period.value!.year}年${period.value!.month}月';
    final settings =
        ref.watch(appSettingsProvider).value ?? AppSettings.defaults;
    final assetOverview = ref.watch(assetOverviewProvider).value;
    final offsetNotifier = ref.read(periodOffsetProvider.notifier);
    final quickEntryVis =
        (ref.exists(databaseProvider) || ref.exists(cloudSyncSettingsProvider))
        ? ref.watch(quickSyncEntryVisibilityProvider)
        : (showHome: false, showMe: false);

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    Widget body;
    if (!isDesktop && !isExpandedDesktop) {
      body = const _HomeBody();
    } else {
      final selectedId = isExpandedDesktop ? _selectedRecordId : null;
      final masterPane = _DesktopHomeBody(
        isExpandedDesktop: isExpandedDesktop,
        showExpandedAssetBannerInBody: !hasExpandedSidebar,
        selectedRecordId: selectedId,
        onOpenRecordDetail: _handleOpenRecordDetail,
        onDeleteRecord: _handleDeleteRecordFromMenu,
      );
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

    final desktopPeriodStrip = Container(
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
            onPressed: offsetNotifier.previous,
            icon: const Icon(Icons.chevron_left, size: 20),
          ),
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 92),
            child: InkWell(
              key: const Key('home-period-picker-trigger'),
              borderRadius: BorderRadius.circular(8),
              onTap: () => _openHomePeriodPicker(context, ref),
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
            onPressed: offsetNotifier.next,
            icon: const Icon(Icons.chevron_right, size: 20),
          ),
          if (currentPeriodOffset != 0) ...[
            const SizedBox(width: 2),
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: PeriodResetPill(
                key: const Key('home-reset-period-btn'),
                label: '回本月',
                onTap: offsetNotifier.reset,
              ),
            ),
          ],
        ],
      ),
    );

    final scaffold = Scaffold(
      appBar: hasExpandedSidebar
          ? AppBar(
              backgroundColor: scheme.surface,
              surfaceTintColor: Colors.transparent,
              scrolledUnderElevation: 0,
              titleSpacing: 16,
              title: Row(
                children: [
                  Text(
                    '账单明细',
                    style:
                        (theme.appBarTheme.titleTextStyle ??
                                theme.textTheme.titleMedium)
                            ?.copyWith(
                              fontSize: kTallyMainTabTitleFontSize,
                              fontWeight: FontWeight.w600,
                              color: scheme.onSurface,
                            ),
                  ),
                  const SizedBox(width: 12),
                  Flexible(child: desktopPeriodStrip),
                ],
              ),
              actions: [
                if (settings.showHomeAssetSummaryBanner)
                  Padding(
                    padding: const EdgeInsets.only(right: 16),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 420),
                        child: _DesktopAssetSummaryPill(
                          overview: assetOverview,
                          hideMoney: settings.hideAssetMoney,
                          onTap: () => context.go('/assets'),
                        ),
                      ),
                    ),
                  ),
              ],
            )
          : AppBar(
              backgroundColor: scheme.surface,
              surfaceTintColor: Colors.transparent,
              scrolledUnderElevation: 0,
              titleSpacing: 16,
              title: Row(
                children: [
                  Flexible(
                    child: Material(
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(10),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        key: const Key('book-picker'),
                        borderRadius: BorderRadius.circular(10),
                        onTap: _pickBook,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Text(
                            book.value?.name ??
                                (Localizations.localeOf(context).languageCode ==
                                        'zh'
                                    ? '帐屿'
                                    : 'TallyIsle'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style:
                                (theme.appBarTheme.titleTextStyle ??
                                        theme.textTheme.titleMedium)
                                    ?.copyWith(
                                      fontSize: kTallyMainTabTitleFontSize,
                                      fontWeight: FontWeight.w600,
                                      color: scheme.onSurface,
                                    ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  TallyTopBarPeriodButton(
                    key: const Key('home-period-picker-trigger'),
                    label: periodTitle,
                    highlighted: currentPeriodOffset != 0,
                    onTap: () => _openHomePeriodPicker(context, ref),
                  ),
                ],
              ),
              actions: [
                if (!isDesktop && quickEntryVis.showHome)
                  TallyAppBarIconButton(
                    key: const Key('home-sync-backup-button'),
                    tooltip: '同步与备份',
                    icon: const Icon(Icons.cloud_sync_outlined),
                    onPressed: () => showMobileSyncBackupQuickSheet(context),
                  ),
                TallyAppBarIconButton(
                  key: const Key('home-calendar-button'),
                  tooltip: '日历',
                  icon: const Icon(Icons.calendar_month),
                  onPressed: () => context.push('/calendar'),
                ),
                TallyAppBarIconButton(
                  key: const Key('home-search-button'),
                  tooltip: '搜索',
                  icon: const Icon(Icons.search),
                  onPressed: () => context.push('/search'),
                ),
                const SizedBox(width: kTallyAppBarActionsTrailingGap),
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
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
      child: Material(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(kTallyCardRadius),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const Key('home_pending_drafts_action'),
          borderRadius: BorderRadius.circular(kTallyCardRadius),
          onTap: () => context.push('/automation/auto-bill?tab=drafts'),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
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
              ],
            ),
          ),
        ),
      ),
    );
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
    final summary = ref.watch(periodSummaryProvider);
    final records = ref.watch(periodRecordsProvider);
    final bookId = ref.watch(currentBookIdProvider).value;
    final categories = bookId == null
        ? const <RecordCategory>[]
        : ref.watch(categoriesProvider(bookId)).value ?? const [];
    final assetsAsync = ref.watch(assetsProvider);
    final assets = assetsAsync.value ?? const <Asset>[];
    final settings =
        ref.watch(appSettingsProvider).value ?? AppSettings.defaults;
    final draftCount = ref.watch(autoBillDraftCountProvider);
    final showDraftBanner =
        draftCount > 0 &&
        (ref.watch(autoBillSettingsProvider).value?.showHomeDraftBanner ??
            true);
    final periodicCatchUpCount = ref.watch(periodicCatchUpNoticeProvider);
    final showPeriodicCatchUpBanner =
        periodicCatchUpCount > 0 && settings.showPeriodicCatchUpBanner;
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

    return PeriodSwipeRegion(
      onPrevious: offset.previous,
      onNext: offset.next,
      child: CustomScrollView(
        controller: _scrollController,
        slivers: [
          if (showDraftBanner)
            SliverToBoxAdapter(
              child: HomePendingDraftsBanner(draftCount: draftCount),
            ),
          if (showPeriodicCatchUpBanner)
            SliverToBoxAdapter(
              child: PeriodicCatchUpSummaryBanner(
                count: periodicCatchUpCount,
                onTap: () {
                  ref.read(periodicCatchUpNoticeProvider.notifier).dismiss();
                  context.push('/periodic');
                },
                onDismiss: () {
                  ref.read(periodicCatchUpNoticeProvider.notifier).dismiss();
                },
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
  Map<int, int?> earlySettledInstallments,
  Set<int> deductionSettledDepositAssetIds,
});

const _emptyDesktopRecordLocks = (
  savingsRecordIds: <String>{},
  advanceOriginsWithChildren: <String>{},
  siblingInstallmentKeys: <String>{},
  earlySettledInstallments: <int, int?>{},
  deductionSettledDepositAssetIds: <int>{},
);

final desktopRecordLocksProvider = StreamProvider<_DesktopRecordLocks>((
  ref,
) async* {
  final db = await ref.watch(databaseProvider.future);
  yield* db
      .customSelect(
        'SELECT 1',
        readsFrom: {
          db.records,
          db.moneySavePlanRecords,
          db.installments,
          db.assets,
        },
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
        final earlySettled = <int, int?>{};
        for (final inst in await db.select(db.installments).get()) {
          try {
            final exi = InstallmentExtra.parse(inst.exi);
            if (exi.settledEarly) {
              earlySettled[inst.id] = exi.settledPeriod;
            }
          } on Failure {
            continue;
          }
        }
        final settledDepositIds = <int>{};
        final debtRows = await db
            .customSelect(
              'SELECT id, status, loan_info FROM asset '
              'WHERE type = ?1 AND status != ?2 '
              "AND loan_info IS NOT NULL AND TRIM(loan_info) != ''",
              variables: [
                Variable.withInt(AssetType.debt),
                Variable.withInt(AssetStatus.active),
              ],
            )
            .get();
        for (final row in debtRows) {
          try {
            final info = LoanInfo.parse(row.read<String?>('loan_info'));
            final st = row.read<int>('status');
            final lockedStatus =
                st == AssetStatus.settled ||
                (st == AssetStatus.hidden && info.manualSettled);
            if (lockedStatus &&
                info.isDeposit &&
                (info.deductionRecordId != null ||
                    info.deductionMinor != null)) {
              settledDepositIds.add(row.read<int>('id'));
            }
          } on Failure {
            continue;
          }
        }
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
          earlySettledInstallments: earlySettled,
          deductionSettledDepositAssetIds: settledDepositIds,
        );
      });
});

class _DesktopHomeBody extends ConsumerStatefulWidget {
  const _DesktopHomeBody({
    required this.isExpandedDesktop,
    required this.showExpandedAssetBannerInBody,
    required this.selectedRecordId,
    required this.onOpenRecordDetail,
    required this.onDeleteRecord,
  });

  final bool isExpandedDesktop;
  final bool showExpandedAssetBannerInBody;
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
    final summary = ref.watch(periodSummaryProvider);
    final records = ref.watch(periodRecordsProvider);
    final bookId = ref.watch(currentBookIdProvider).value;
    final categories = bookId == null
        ? const <RecordCategory>[]
        : ref.watch(categoriesProvider(bookId)).value ?? const [];
    final assetsAsync = ref.watch(assetsProvider);
    final assets = assetsAsync.value ?? const <Asset>[];
    final locks = ref.exists(databaseProvider)
        ? (ref.watch(desktopRecordLocksProvider).value ??
              _emptyDesktopRecordLocks)
        : _emptyDesktopRecordLocks;
    final settings =
        ref.watch(appSettingsProvider).value ?? AppSettings.defaults;
    final draftCount = ref.watch(autoBillDraftCountProvider);
    final showDraftBanner =
        draftCount > 0 &&
        (ref.watch(autoBillSettingsProvider).value?.showHomeDraftBanner ??
            true);
    final periodicCatchUpCount = ref.watch(periodicCatchUpNoticeProvider);
    final showPeriodicCatchUpBanner =
        periodicCatchUpCount > 0 && settings.showPeriodicCatchUpBanner;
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

    return PeriodSwipeRegion(
      onPrevious: offset.previous,
      onNext: offset.next,
      child: CustomScrollView(
        controller: _scrollController,
        slivers: [
          if (showDraftBanner)
            SliverToBoxAdapter(
              child: HomePendingDraftsBanner(draftCount: draftCount),
            ),
          if (showPeriodicCatchUpBanner)
            SliverToBoxAdapter(
              child: PeriodicCatchUpSummaryBanner(
                count: periodicCatchUpCount,
                onTap: () {
                  ref.read(periodicCatchUpNoticeProvider.notifier).dismiss();
                  context.push('/periodic');
                },
                onDismiss: () {
                  ref.read(periodicCatchUpNoticeProvider.notifier).dismiss();
                },
              ),
            ),
          if (widget.isExpandedDesktop)
            SliverToBoxAdapter(
              child: _DesktopExpandedOverviewHeader(
                summary: summary.value ?? IncomeExpense.zero,
                showNarrowAssetBanner:
                    widget.showExpandedAssetBannerInBody &&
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
                  hasLoadedAssets: assetsAsync.hasValue,
                  locks: locks,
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
      ),
    );
  }

  List<Widget> _buildDesktopGrouped(
    BuildContext context,
    List<LedgerRecord> records,
    List<RecordCategory> categories,
    List<Asset> assets, {
    required bool hasLoadedAssets,
    required _DesktopRecordLocks locks,
  }) {
    final fdRecordIds = <String>{};
    final deductionSettledDepositIds = hasLoadedAssets
        ? <int>{}
        : <int>{...locks.deductionSettledDepositAssetIds};
    for (final a in assets) {
      if (a.type == AssetType.debt && a.status != AssetStatus.active) {
        try {
          final info = LoanInfo.parse(a.loanInfo);
          final lockedStatus =
              a.status == AssetStatus.settled ||
              (a.status == AssetStatus.hidden && info.manualSettled);
          if (lockedStatus &&
              info.isDeposit &&
              (info.deductionRecordId != null || info.deductionMinor != null)) {
            deductionSettledDepositIds.add(a.id);
          }
        } on Object {
          // Ignore malformed JSON on display path.
        }
      }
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
                final instKey = parseInstallmentRecordKey(r.installment);
                final isEarlySettled =
                    instKey != null &&
                    locks.earlySettledInstallments.containsKey(
                      instKey.installmentId,
                    ) &&
                    (locks.earlySettledInstallments[instKey.installmentId] ==
                            null ||
                        instKey.period >=
                            locks.earlySettledInstallments[instKey
                                .installmentId]!);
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
                  isEarlySettledInstallment: isEarlySettled,
                  isDeductionSettledDepositPrincipal:
                      _isPrincipalRecordOfDepositSet(
                        r,
                        deductionSettledDepositIds,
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

OverviewAccount _homeOverviewAccountOf(Asset a) => OverviewAccount(
  id: a.id,
  type: a.type,
  subType: a.subType,
  balanceMinor: a.balanceMinor,
  isEffectiveAsset: a.isEffectiveAsset,
  status: a.status,
  currency: a.currency,
  creditInfo: a.creditInfo,
);

bool _watchShouldMaskHomeAssetSummary(WidgetRef ref, bool explicitHideMoney) {
  if (explicitHideMoney || watchHideAssetMoney(ref)) return true;
  final prefs = watchAssetListDisplayPrefs(ref);
  if (prefs.hideOverviewHeader) return true;
  if (prefs.hiddenAmountAssetIds.isEmpty) return false;
  if (!ref.exists(databaseProvider) && !ref.exists(bookAssetsProvider)) {
    return false;
  }
  final bookAssets = ref.watch(bookAssetsProvider).value ?? const <Asset>[];
  return shouldMaskAssetOverviewSummary(
    accounts: bookAssets.map(_homeOverviewAccountOf),
    hideAssetMoney: false,
    hideOverviewHeader: false,
    hiddenAmountAssetIds: prefs.hiddenAmountAssetIds,
  );
}

class _DesktopAssetSummaryPill extends ConsumerWidget {
  const _DesktopAssetSummaryPill({
    required this.overview,
    this.hideMoney = false,
    required this.onTap,
  });

  final AssetOverview? overview;
  final bool hideMoney;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final masked = _watchShouldMaskHomeAssetSummary(ref, hideMoney);
    final net = overview?.netAsset ?? BigInt.zero;
    final totalAsset = overview?.totalAsset ?? BigInt.zero;
    final totalLiability = overview?.totalLiabilities ?? BigInt.zero;
    final summaryText = masked
        ? '净资产 ***  ·  资产 *** · 负债 ***'
        : '净资产 ${formatCurrencyMinor(net)}  ·  资产 ${formatCurrencyMinor(totalAsset)} · 负债 ${formatCurrencyMinor(totalLiability)}';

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
    this.isEarlySettledInstallment = false,
    this.isDeductionSettledDepositPrincipal = false,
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
  final bool isEarlySettledInstallment;
  final bool isDeductionSettledDepositPrincipal;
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
    final standaloneAdjustEditable = isStandaloneBalanceAdjustEditable(
      r,
      hasSavingsLink: widget.hasSavingsLink,
      hasFixedDepositLink: widget.hasFixedDepositLink,
    );
    final anyEditable = editable || standaloneAdjustEditable;
    final duplicable = canDuplicateRecord(
      r,
      hasSavingsLink: widget.hasSavingsLink,
      hasFixedDepositLink: widget.hasFixedDepositLink,
    );
    final deletable = isDesktopHomeRecordDeletable(
      r,
      hasSiblingInstallment: widget.hasSiblingInstallment,
      isEarlySettledInstallment: widget.isEarlySettledInstallment,
      hasSavingsLink: widget.hasSavingsLink,
      hasFixedDepositLink: widget.hasFixedDepositLink,
      isDeductionSettledDepositPrincipal:
          widget.isDeductionSettledDepositPrincipal,
    );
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
        if (anyEditable)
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
        if (standaloneAdjustEditable) {
          await showBalanceAdjustEditSheetOrDialog(
            context: context,
            ref: ref,
            record: r,
          );
        } else if (editable) {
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
    final standaloneAdjustEditable = isStandaloneBalanceAdjustEditable(
      record,
      hasSavingsLink: widget.hasSavingsLink,
      hasFixedDepositLink: widget.hasFixedDepositLink,
    );
    final anyEditable = editable || standaloneAdjustEditable;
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
                      if (anyEditable)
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
                          onPressed: () {
                            if (standaloneAdjustEditable) {
                              unawaited(
                                showBalanceAdjustEditSheetOrDialog(
                                  context: context,
                                  ref: ref,
                                  record: record,
                                ),
                              );
                            } else {
                              unawaited(
                                context.push('/record/${record.recordId}/edit'),
                              );
                            }
                          },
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
            Text(
              label,
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 4),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                formatMinor(v),
                key: key,
                maxLines: 1,
                softWrap: false,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
      ),
    );
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 6),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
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

class _HomeAssetSummaryBanner extends ConsumerWidget {
  const _HomeAssetSummaryBanner({
    required this.overview,
    this.hideMoney = false,
    required this.onTap,
  });

  final AssetOverview? overview;
  final bool hideMoney;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final masked = _watchShouldMaskHomeAssetSummary(ref, hideMoney);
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
              Flexible(
                flex: 0,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 156),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      masked ? '净资产 ***' : '净资产 ${formatCurrencyMinor(net)}',
                      maxLines: 1,
                      softWrap: false,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Text(
                      masked
                          ? '资产 *** · 负债 ***'
                          : '资产 ${formatCurrencyMinor(totalAsset)} · 负债 ${formatCurrencyMinor(totalLiability)}',
                      maxLines: 1,
                      softWrap: false,
                      textAlign: TextAlign.end,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
