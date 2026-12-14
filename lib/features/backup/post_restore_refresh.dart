import 'package:flutter/painting.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart'
    show ProviderBase, ProviderListenable, ProviderOrFamily, Refreshable;

import '../../app/providers.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_trend.dart';
import '../../domain/rules/category_stats.dart'
    show StatDimension, StatRangeKind;
import '../../domain/rules/periodic_records.dart';
import '../assets/asset_flow_providers.dart';
import '../assets/credit_providers.dart';
import '../attachments/attachment_providers.dart';
import '../automation/automation_providers.dart';
import '../bank_cards/bank_card_providers.dart';
import '../batch_edit/batch_edit_providers.dart';
import '../budget/budget_providers.dart';
import '../csv_transfer/csv_transfer_providers.dart';
import '../currencies/currency_rate_providers.dart';
import '../debt/debt_providers.dart';
import '../deposit/fixed_deposit_providers.dart';
import '../home/home_page.dart' show desktopRecordLocksProvider;
import '../installment/installment_providers.dart';
import '../notes/note_providers.dart';
import '../periodic/periodic_providers.dart';
import '../receipt/receipt_diy_providers.dart';
import '../records/record_detail_page.dart' show recordDetailLinkStateProvider;
import '../reimburse/reimburse_providers.dart';
import '../reminder/reminder_providers.dart';
import '../savings/savings_providers.dart';
import '../search/search_page.dart'
    show searchAllCategoriesProvider, searchRecordTagsMapProvider;
import '../settings/settings_providers.dart';
import '../stats/annual_report_page.dart' show annualReportYearProvider;
import '../stats/annual_report_providers.dart';
import '../stats/asset_trend_providers.dart';
import '../stats/category_stats_providers.dart';
import '../stats/tag_stats_providers.dart';
import '../templates/template_providers.dart';
import '../wishes/wish_providers.dart';
import 'backup_providers.dart';

final class _DatabaseReplaceRefreshMemo {
  int lastHandledGeneration = 0;
  Future<void>? inFlight;
}

final _databaseReplaceRefreshMemoProvider =
    Provider<_DatabaseReplaceRefreshMemo>((_) => _DatabaseReplaceRefreshMemo());

/// Unified post-restore & post-sync-pull cache refresh (`docs/modules/cloud-sync-and-s3.md` R5, `P1-10`, `P2-05`):
/// 1. Clears Flutter's decoded & live image caches so replaced receipt photos
///    with identical filenames reload immediately from disk;
/// 2. Resets period offsets, custom ranges, card-number reveal overrides, and
///    transient stats/plan/story filters;
/// 3. Invalidates all cached Riverpod providers (books, accounts, categories,
///    plans, cards, notes, wishes, budget alerts, data health, DIY toolbar
///    config, stats/trend/reimburse, backup lists, and desktop widget previews);
/// 4. Re-syncs system reminders, MCP server listener, and platform home-screen
///    widgets.
Future<void> invalidateAllAfterDatabaseReplace(
  WidgetRef ref, {
  bool syncPlatformWidgets = true,
  int? forReplaceGeneration,
}) => _invalidateAllAfterDatabaseReplaceDeduplicated(
  invalidate: ref.invalidate,
  read: ref.read,
  exists: ref.exists,
  syncPlatformWidgets: syncPlatformWidgets,
  forReplaceGeneration: forReplaceGeneration,
);

/// Container-scoped variant of [invalidateAllAfterDatabaseReplace] for headless
/// service/provider tests and non-widget callers.
Future<void> invalidateAllAfterDatabaseReplaceForContainer(
  ProviderContainer container, {
  bool syncPlatformWidgets = true,
  int? forReplaceGeneration,
}) => _invalidateAllAfterDatabaseReplaceDeduplicated(
  invalidate: container.invalidate,
  read: container.read,
  exists: container.exists,
  syncPlatformWidgets: syncPlatformWidgets,
  forReplaceGeneration: forReplaceGeneration,
);

Future<void> _invalidateAllAfterDatabaseReplaceDeduplicated({
  required void Function(ProviderOrFamily provider) invalidate,
  required T Function<T>(ProviderListenable<T> provider) read,
  required bool Function(ProviderBase<Object?> provider) exists,
  required bool syncPlatformWidgets,
  int? forReplaceGeneration,
}) async {
  final memo = read(_databaseReplaceRefreshMemoProvider);
  final dbGen = exists(databaseProvider)
      ? (read(databaseProvider).value?.databaseReplaceGeneration ?? 0)
      : 0;
  final effectiveGen = forReplaceGeneration ?? dbGen;
  if (effectiveGen > 0) {
    if (memo.lastHandledGeneration >= effectiveGen) {
      await memo.inFlight;
      return;
    }
    memo.lastHandledGeneration = effectiveGen;
  }

  final future = _invalidateAllAfterDatabaseReplaceImpl(
    invalidate: invalidate,
    read: read,
    exists: exists,
    syncPlatformWidgets: syncPlatformWidgets,
  );
  memo.inFlight = future;
  try {
    await future;
  } finally {
    if (identical(memo.inFlight, future)) {
      memo.inFlight = null;
    }
  }
}

Future<void> _invalidateAllAfterDatabaseReplaceImpl({
  required void Function(ProviderOrFamily provider) invalidate,
  required T Function<T>(ProviderListenable<T> provider) read,
  required bool Function(ProviderBase<Object?> provider) exists,
  required bool syncPlatformWidgets,
}) async {
  try {
    final imageCache = PaintingBinding.instance.imageCache;
    imageCache.clear();
    imageCache.clearLiveImages();
  } catch (_) {
    // Safe when PaintingBinding is not initialized in pure Dart unit tests.
  }

  void safeReset<N>(Refreshable<N> notifierProvider, void Function(N) reset) {
    try {
      reset(read(notifierProvider));
    } catch (_) {}
  }

  safeReset(periodOffsetProvider.notifier, (n) => n.reset());
  safeReset(calendarMonthOffsetProvider.notifier, (n) => n.reset());
  safeReset(budgetOffsetProvider.notifier, (n) => n.reset());
  safeReset(categoryStatsOffsetProvider.notifier, (n) => n.reset());
  safeReset(categoryStatsCustomRangeProvider.notifier, (n) => n.clear());
  safeReset(categoryStatsFilterConfigProvider.notifier, (n) => n.reset());
  safeReset(statsHubOffsetProvider.notifier, (n) => n.reset());
  safeReset(
    statsHubGranularityProvider.notifier,
    (n) => n.setGranularity(StatRangeKind.month),
  );
  safeReset(
    statsHubDimensionProvider.notifier,
    (n) => n.setDimension(StatDimension.expense),
  );
  safeReset(tagStatsOffsetProvider.notifier, (n) => n.reset());
  safeReset(
    trendFilterProvider.notifier,
    (n) => n.setFilter(const AssetTrendFilter.allEffective()),
  );
  safeReset(
    trendPerspectiveProvider.notifier,
    (n) => n.setPerspective(AssetTrendPerspective.netWorth),
  );
  safeReset(
    trendSelectedYearProvider.notifier,
    (n) => n.setYear(DateTime.now().year),
  );
  safeReset(
    trendUseOriginalCurrencyProvider.notifier,
    (n) => n.setUseOriginalCurrency(false),
  );
  safeReset(creditSelectedYearProvider.notifier, (n) => n.reset());
  safeReset(fundSelectedYearProvider.notifier, (n) => n.reset());
  safeReset(annualReportYearProvider.notifier, (n) => n.reset());
  safeReset(bankCardMaskProvider.notifier, (n) => n.reset());
  safeReset(bankCardFilterProvider.notifier, (n) => n.select(null));
  safeReset(templateTypeFilterProvider.notifier, (n) => n.select(null));
  safeReset(noteSearchQueryProvider.notifier, (n) => n.clear());
  safeReset(periodicTabProvider.notifier, (n) => n.select(PeriodState.active));
  safeReset(periodicCatchUpNoticeProvider.notifier, (n) => n.dismiss());
  safeReset(installmentAllBooksProvider.notifier, (n) => n.setAllBooks(false));
  safeReset(debtAllBooksScopeProvider.notifier, (n) => n.setAllBooks(false));
  safeReset(
    debtStatusTabProvider.notifier,
    (n) => n.select(AssetStatus.active),
  );
  safeReset(
    depositStatusTabProvider.notifier,
    (n) => n.select(AssetStatus.active),
  );
  safeReset(
    reimburseScopeAllBooksProvider.notifier,
    (n) => n.setAllBooks(false),
  );
  safeReset(reimburseSelectedTagTokensProvider.notifier, (n) => n.clear());

  final providersToInvalidate = <ProviderOrFamily>[
    // Backup & sync state
    localBackupsProvider,
    webDavBackupsProvider,
    s3BackupsProvider,
    activeCloudBackupsProvider,
    backupEncryptionStatusProvider,
    cloudSyncCursorProvider,
    lastBackupAtMsProvider,
    // Core books, accounts, categories, currencies & tags
    currentBookIdProvider,
    booksProvider,
    currentBookProvider,
    assetsProvider,
    assetProvider,
    assetBooksProvider,
    bookAssetsProvider,
    assetOverviewProvider,
    assetListDisplayPrefsProvider,
    assetRecordsProvider,
    crossBookCategoriesProvider,
    creditCardRecordsProvider,
    allCreditCardRecordsProvider,
    cardInstallmentsProvider,
    allCreditCardsProvider,
    creditStatementsProvider,
    creditPendingBannerProvider,
    creditAnnualFeeProgressProvider,
    creditSharedLimitProvider,
    creditCardListSummaryProvider,
    calendarPendingRepaymentDaysProvider,
    categoriesProvider,
    allCategoriesProvider,
    activeCategoriesProvider,
    allBookCategoriesMapProvider,
    currenciesProvider,
    onlineRateSettingsProvider,
    rateTableProvider,
    tagsProvider,
    activeTagsProvider,
    recordTagsProvider,
    recordProvider,
    recordDetailLinkStateProvider,
    desktopRecordLocksProvider,
    searchAllCategoriesProvider,
    searchRecordTagsMapProvider,
    searchRecordsProvider,
    searchSummaryProvider,
    batchBookRecordsProvider,
    batchPlanLockSetProvider,
    // Home & calendar records
    currentPeriodProvider,
    periodRecordsProvider,
    periodSummaryProvider,
    calendarRecordsForOffsetProvider,
    calendarRecordsProvider,
    // Plans, debts, cards, notes, wishes & import batches
    periodicRulesByStateProvider,
    periodicStateCountsProvider,
    periodicRuleProvider,
    periodicHistoryProvider,
    periodicAllCategoriesProvider,
    periodicCatchUpNoticeProvider,
    activeInstallmentsProvider,
    finishedInstallmentsProvider,
    installmentRowProvider,
    installmentRecordsProvider,
    installmentDetailProvider,
    activeSavingsPlansProvider,
    archivedSavingsPlansProvider,
    topActiveSavingsPlanProvider,
    savingsPlanProvider,
    savingsPlanRecordsProvider,
    savingsHistoricalAssetIdsByPlanProvider,
    savingsSavedDatesByPlanProvider,
    savingsLowBalancePauseByPlanProvider,
    savingsLiveTransfersProvider,
    savingsActiveSummaryProvider,
    savingsDetailViewProvider,
    eligibleDepositAssetsProvider,
    fixedDepositOverviewProvider,
    scopedDebtsProvider,
    debtFundingAccountsProvider,
    debtAssetStreamProvider,
    debtBoundBookIdsProvider,
    debtRecordsStreamProvider,
    debtConvertedRecordsStreamProvider,
    debtAllCategoriesStreamProvider,
    debtListViewProvider,
    debtDetailViewProvider,
    bankCardsProvider,
    bankCardByIdProvider,
    allActiveNotesProvider,
    trashedNotesProvider,
    noteProvider,
    allWishesProvider,
    unrealizedWishesProvider,
    realizedWishesProvider,
    wishProvider,
    visibleImportBatchesProvider,
    hiddenImportBatchesProvider,
    importBatchProvider,
    importBatchRecordsProvider,
    // Attachments & DIY toolbar config
    attachmentBytesProvider,
    recordsWithImagesProvider,
    orphanAttachmentScanProvider,
    diyToolbarConfigProvider,
    transferFeeChildProvider,
    // Budget overviews & real-time record editor budget alert hints
    budgetModeProvider,
    budgetPeriodForOffsetProvider,
    budgetPeriodProvider,
    budgetSectionForOffsetProvider,
    budgetSectionProvider,
    budgetsForOffsetProvider,
    currentBudgetsProvider,
    budgetPeriodRecordsForOffsetProvider,
    budgetPeriodRecordsProvider,
    budgetOverviewForOffsetProvider,
    budgetOverviewProvider,
    resolvedRecordBudgetHintProvider,
    recordBudgetHintProvider,
    specialBudgetsByBookProvider,
    specialBudgetRangeRecordsProvider,
    specialBudgetRecordTagIdsProvider,
    specialBudgetAllTagsProvider,
    specialBudgetsOverviewProvider,
    // Data health & settings
    dataHealthReportProvider,
    appSettingsProvider,
    // Category / Tag / Trend / Annual stats & Reimburse
    categoryStatsActivePeriodProvider,
    categoryStatsAnalyzeFilterProvider,
    categoryStatsPreviousPeriodProvider,
    categoryStatsRecordsProvider,
    categoryStatsPreviousPeriodRecordsProvider,
    categoryStatsCategoriesProvider,
    categoryStatsResultProvider,
    statsHubActivePeriodProvider,
    statsHubPreviousPeriodProvider,
    statsHubCategoryOverviewProvider,
    trendAccountsProvider,
    trendBooksProvider,
    trendBookStartDaysProvider,
    trendRateTableProvider,
    trendRecordsProvider,
    trendModePreferenceProvider,
    assetDistributionProvider,
    assetTrendResultProvider,
    tagStatsCurrentBookIdProvider,
    tagStatsCurrentBookProvider,
    tagStatsAllTagsProvider,
    tagStatsCategoriesProvider,
    tagStatsAssetsProvider,
    tagStatsBaseCurrencyProvider,
    tagRecordCountsProvider,
    tagRankingsViewProvider,
    statsHubTagRankingsProvider,
    tagDetailViewProvider,
    annualAvailableYearsProvider,
    annualReportDataProvider,
    reimburseRawRecordsProvider,
    reimburseAllCategoriesProvider,
    reimburseAllTagsProvider,
    reimburseTagRecordsProvider,
    reimburseViewProvider,
    // Templates, remarks, reminders & automation widgets
    templatesQueryProvider,
    templatesByBookProvider,
    templateByIdProvider,
    remarksForCategoryProvider,
    allRemarksProvider,
    remindersProvider,
    reminderCountProvider,
    reminderNotificationPermissionProvider,
    reminderDeliveryDiagnosticsProvider,
    dueReminderSettingsProvider,
    dueReminderCountsProvider,
    reminderColdStartSyncProvider,
    widgetSnapshotProvider,
    activeWidgetCountsProvider,
    autoBillSettingsProvider,
    customRegexRulesProvider,
    aiBillParserConfigProvider,
    ocrConfigProvider,
    ocrProviderInstanceProvider,
    speechEngineConfigProvider,
    speechInputAvailableProvider,
    autoMapRulesProvider,
    autoBillDraftsProvider,
    recentAutoConfirmedBillsProvider,
    mcpServerConfigProvider,
    mcpRuntimeStatusProvider,
  ];

  for (final p in providersToInvalidate) {
    try {
      invalidate(p);
    } catch (_) {}
  }

  if (exists(databaseProvider)) {
    try {
      final reminderService = await read(reminderServiceProvider.future);
      await reminderService.resyncAll();
    } catch (_) {
      // Non-blocking reminder resync after database replace.
    }
  }

  if (exists(databaseProvider) && exists(mcpServerServiceProvider)) {
    try {
      final mcpService = await read(mcpServerServiceProvider.future);
      await mcpService.syncWithStoredConfig();
    } catch (_) {
      // Non-blocking MCP listener sync after database replace.
    }
  }

  if (exists(databaseProvider)) {
    try {
      final autoBillService = await read(autoBillServiceProvider.future);
      await autoBillService.syncNativeConfig();
    } catch (_) {
      // Non-blocking native AutoBill config sync after database replace.
    }
  }

  if (syncPlatformWidgets && exists(databaseProvider)) {
    try {
      final widgetService = await read(widgetSnapshotServiceProvider.future);
      await widgetService.syncToPlatform();
    } catch (_) {
      // Non-blocking widget snapshot sync.
    }
  }
}
