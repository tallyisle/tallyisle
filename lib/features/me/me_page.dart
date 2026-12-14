import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';
import '../../app/desktop_shell.dart' show showCustomizeSidebarPinsSheet;
import '../../app/providers.dart';
import '../../domain/rules/app_settings_rules.dart';
import '../attachments/bill_images_page.dart';
import '../automation/auto_bill_page.dart';
import '../automation/automation_providers.dart'
    show autoBillDraftCountProvider;
import '../automation/external_integration_hub_page.dart';
import '../backup/backup_page.dart';
import '../backup/backup_providers.dart';
import '../backup/mobile_sync_backup_quick_sheet.dart';
import '../bank_cards/bank_cards_page.dart';
import '../batch_edit/batch_edit_page.dart';
import '../books/books_page.dart';
import '../budget/budget_page.dart';
import '../categories/categories_page.dart';
import '../common/common.dart';
import '../csv_transfer/csv_import_page.dart';
import '../currencies/currencies_page.dart';
import '../debt/debt_page.dart';
import '../installment/installment_page.dart';
import '../notes/notes_wishes_hub_page.dart';
import '../periodic/periodic_page.dart';
import '../receipt/diy_toolbar_settings_page.dart';
import '../reimburse/reimburse_page.dart';
import '../reminder/reminder_page.dart';
import '../savings/savings_deposit_hub_page.dart';
import '../security/app_lock_settings_page.dart';
import '../settings/about_help_page.dart';
import '../settings/appearance_settings_sheet.dart';
import '../settings/data_health_page.dart';
import '../tags/tags_page.dart';
import '../templates/templates_page.dart';

final class _SectionAccent {
  const _SectionAccent({required this.light, required this.dark});

  final Color light;
  final Color dark;

  static const basic = _SectionAccent(
    light: Color(0xFF0D7A6F),
    dark: Color(0xFF5EEAD4),
  );
  static const plan = _SectionAccent(
    light: Color(0xFF2B6CB0),
    dark: Color(0xFF93C5FD),
  );
  static const data = _SectionAccent(
    light: Color(0xFF1F7A53),
    dark: Color(0xFF6EE7B7),
  );
  static const tools = _SectionAccent(
    light: Color(0xFFB76E1D),
    dark: Color(0xFFFCD34D),
  );
  static const smart = _SectionAccent(
    light: Color(0xFF6355C7),
    dark: Color(0xFFC4B5FD),
  );
}

final class _MeMenuEntry {
  const _MeMenuEntry({
    required this.key,
    required this.icon,
    required this.title,
    required this.route,
    this.badgeCount = 0,
  });

  final Key key;
  final IconData icon;
  final String title;
  final String route;
  final int badgeCount;
}

final class _MeSectionData {
  const _MeSectionData({
    required this.title,
    required this.accent,
    required this.entries,
  });

  final String title;
  final _SectionAccent accent;
  final List<_MeMenuEntry> entries;
}

List<_MeSectionData> _buildMeSections({
  required int draftCount,
  Set<String> excludedRoutes = const <String>{},
}) {
  final rawSections = <_MeSectionData>[
    const _MeSectionData(
      title: '基础管理',
      accent: _SectionAccent.basic,
      entries: [
        _MeMenuEntry(
          key: Key('me-books'),
          icon: Icons.book_outlined,
          title: '账本管理',
          route: '/books',
        ),
        _MeMenuEntry(
          key: Key('me-categories'),
          icon: Icons.category_outlined,
          title: '分类管理',
          route: '/categories',
        ),
        _MeMenuEntry(
          key: Key('me-tags'),
          icon: Icons.label_outlined,
          title: '标签管理',
          route: '/tags',
        ),
        _MeMenuEntry(
          key: Key('me-currencies'),
          icon: Icons.currency_exchange,
          title: '币种与汇率',
          route: '/currencies',
        ),
        _MeMenuEntry(
          key: Key('me-diy-toolbar'),
          icon: Icons.tune_outlined,
          title: '记账偏好',
          route: '/settings/diy-toolbar',
        ),
      ],
    ),
    const _MeSectionData(
      title: '计划与提醒',
      accent: _SectionAccent.plan,
      entries: [
        _MeMenuEntry(
          key: Key('me-budget'),
          icon: Icons.account_balance_wallet_outlined,
          title: '预算管理',
          route: '/budget',
        ),
        _MeMenuEntry(
          key: Key('me-reimburse'),
          icon: Icons.request_quote_outlined,
          title: '报销管理',
          route: '/reimburse',
        ),
        _MeMenuEntry(
          key: Key('me-periodic'),
          icon: Icons.event_repeat_outlined,
          title: '周期记账',
          route: '/periodic',
        ),
        _MeMenuEntry(
          key: Key('me-installments'),
          icon: Icons.calendar_view_month_outlined,
          title: '分期管理',
          route: '/installments',
        ),
        _MeMenuEntry(
          key: Key('me-debts'),
          icon: Icons.swap_horiz_outlined,
          title: '借贷与押金',
          route: '/debts',
        ),
        _MeMenuEntry(
          key: Key('me-savings'),
          icon: Icons.savings_outlined,
          title: '储蓄与定存',
          route: '/savings',
        ),
        _MeMenuEntry(
          key: Key('me-reminders'),
          icon: Icons.notifications_active_outlined,
          title: '记账提醒',
          route: '/reminders',
        ),
      ],
    ),
    const _MeSectionData(
      title: '数据与备份',
      accent: _SectionAccent.data,
      entries: [
        _MeMenuEntry(
          key: Key('me-backup'),
          icon: Icons.cloud_sync_outlined,
          title: '云同步与备份',
          route: '/backup',
        ),
        _MeMenuEntry(
          key: Key('me-import-csv'),
          icon: Icons.upload_file_outlined,
          title: '账单导入与导出',
          route: '/import/csv',
        ),
        _MeMenuEntry(
          key: Key('me-data-health'),
          icon: Icons.health_and_safety_outlined,
          title: '数据体检',
          route: '/settings/data-health',
        ),
      ],
    ),
    const _MeSectionData(
      title: '常用工具',
      accent: _SectionAccent.tools,
      entries: [
        _MeMenuEntry(
          key: Key('me-notes'),
          icon: Icons.sticky_note_2_outlined,
          title: '便签与心愿',
          route: '/notes',
        ),
        _MeMenuEntry(
          key: Key('me-templates'),
          icon: Icons.bookmarks_outlined,
          title: '账单模板',
          route: '/templates',
        ),
        _MeMenuEntry(
          key: Key('me-bank-cards'),
          icon: Icons.credit_card_outlined,
          title: '银行卡备忘',
          route: '/bank-cards',
        ),
        _MeMenuEntry(
          key: Key('me-batch-records'),
          icon: Icons.checklist_rtl_outlined,
          title: '账单批量操作',
          route: '/records/batch',
        ),
        _MeMenuEntry(
          key: Key('me-attachments'),
          icon: Icons.photo_library_outlined,
          title: '账单图片库',
          route: '/attachments',
        ),
      ],
    ),
    _MeSectionData(
      title: '智能与外部联动',
      accent: _SectionAccent.smart,
      entries: [
        _MeMenuEntry(
          key: const Key('me-auto-bill'),
          icon: Icons.bolt_outlined,
          title: '智能记账',
          route: '/automation/auto-bill',
          badgeCount: draftCount,
        ),
        const _MeMenuEntry(
          key: Key('me-url-scheme'),
          icon: Icons.hub_outlined,
          title: '外部联动与组件',
          route: '/automation/url-scheme',
        ),
      ],
    ),
  ];

  if (excludedRoutes.isEmpty) {
    return rawSections;
  }

  final filtered = <_MeSectionData>[];
  for (final section in rawSections) {
    final visibleEntries = section.entries
        .where((e) => !excludedRoutes.contains(e.route))
        .toList();
    if (visibleEntries.isNotEmpty) {
      filtered.add(
        _MeSectionData(
          title: section.title,
          accent: section.accent,
          entries: visibleEntries,
        ),
      );
    }
  }
  return filtered;
}

const Set<String> _meHeaderSystemRoutes = <String>{
  '/security/app-lock',
  '/about',
};

const Set<String> _supportedEmbeddedRoutes = <String>{
  '/books',
  '/categories',
  '/tags',
  '/currencies',
  '/settings/diy-toolbar',
  '/budget',
  '/reimburse',
  '/periodic',
  '/installments',
  '/debts',
  '/savings',
  '/deposits',
  '/reminders',
  '/backup',
  '/import/csv',
  '/wishes',
  '/notes',
  '/templates',
  '/bank-cards',
  '/records/batch',
  '/attachments',
  '/automation/auto-bill',
  '/automation/widgets',
  '/automation/url-scheme',
  '/automation/mcp',
  '/security/app-lock',
  '/settings',
  '/settings/data-health',
  '/about',
};

final class _NormalizedEmbeddedTarget {
  const _NormalizedEmbeddedTarget({
    required this.route,
    this.csvTab = 0,
    this.templatesTab = 0,
    this.remarkCategoryId,
    this.autoBillTab,
    this.autoBillDraftId,
    this.autoBillCaptureId,
    this.savingsTab = 0,
    this.depositAssetId,
    this.debtsTab = 0,
    this.notesTab = 0,
    this.externalTab = 0,
  });

  final String route;
  final int csvTab;
  final int templatesTab;
  final int? remarkCategoryId;
  final String? autoBillTab;
  final int? autoBillDraftId;
  final String? autoBillCaptureId;
  final int savingsTab;
  final int? depositAssetId;
  final int debtsTab;
  final int notesTab;
  final int externalTab;

  @override
  bool operator ==(Object other) =>
      other is _NormalizedEmbeddedTarget &&
      other.route == route &&
      other.csvTab == csvTab &&
      other.templatesTab == templatesTab &&
      other.remarkCategoryId == remarkCategoryId &&
      other.autoBillTab == autoBillTab &&
      other.autoBillDraftId == autoBillDraftId &&
      other.autoBillCaptureId == autoBillCaptureId &&
      other.savingsTab == savingsTab &&
      other.depositAssetId == depositAssetId &&
      other.debtsTab == debtsTab &&
      other.notesTab == notesTab &&
      other.externalTab == externalTab;

  @override
  int get hashCode => Object.hash(
    route,
    csvTab,
    templatesTab,
    remarkCategoryId,
    autoBillTab,
    autoBillDraftId,
    autoBillCaptureId,
    savingsTab,
    depositAssetId,
    debtsTab,
    notesTab,
    externalTab,
  );
}

_NormalizedEmbeddedTarget? _resolveEmbeddedTarget(
  String? raw, {
  required bool showAndroidWidgets,
}) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final candidate = trimmed.startsWith('/') ? trimmed : '/$trimmed';
  final uri = Uri.tryParse(candidate);
  if (uri == null || uri.path.isEmpty) return null;
  final path = uri.path;
  final q = uri.queryParameters;

  switch (path) {
    case '/export/csv':
      return const _NormalizedEmbeddedTarget(route: '/import/csv', csvTab: 1);
    case '/import/batches':
      return const _NormalizedEmbeddedTarget(route: '/import/csv', csvTab: 2);
    case '/import/csv':
      return _NormalizedEmbeddedTarget(
        route: '/import/csv',
        csvTab: (int.tryParse(q['tab'] ?? '') ?? 0).clamp(0, 2),
      );
    case '/remarks':
      return _NormalizedEmbeddedTarget(
        route: '/templates',
        templatesTab: 1,
        remarkCategoryId: int.tryParse(q['categoryId'] ?? ''),
      );
    case '/templates':
      return _NormalizedEmbeddedTarget(
        route: '/templates',
        templatesTab: (int.tryParse(q['tab'] ?? '') ?? 0).clamp(0, 1),
        remarkCategoryId: int.tryParse(q['categoryId'] ?? ''),
      );
    case '/savings':
      return _NormalizedEmbeddedTarget(
        route: '/savings',
        savingsTab: (int.tryParse(q['tab'] ?? '') ?? 0).clamp(0, 1),
      );
    case '/debts':
      final rawTab = q['tab'];
      final tabIndex = (rawTab == 'deposit' || rawTab == '1') ? 1 : 0;
      return _NormalizedEmbeddedTarget(route: '/debts', debtsTab: tabIndex);
    case '/deposits':
      return _NormalizedEmbeddedTarget(
        route: '/savings',
        savingsTab: 1,
        depositAssetId: int.tryParse(q['assetId'] ?? ''),
      );
    case '/notes':
      return _NormalizedEmbeddedTarget(
        route: '/notes',
        notesTab: (int.tryParse(q['tab'] ?? '') ?? 0).clamp(0, 1),
      );
    case '/wishes':
      return const _NormalizedEmbeddedTarget(route: '/notes', notesTab: 1);
    case '/automation/ocr':
      return const _NormalizedEmbeddedTarget(
        route: '/automation/auto-bill',
        autoBillTab: 'smart',
      );
    case '/automation/auto-bill':
      return _NormalizedEmbeddedTarget(
        route: '/automation/auto-bill',
        autoBillTab: q['tab'],
        autoBillDraftId: int.tryParse(q['draftId'] ?? ''),
        autoBillCaptureId: q['captureId'],
      );
    case '/automation/url-scheme':
      return _NormalizedEmbeddedTarget(
        route: '/automation/url-scheme',
        externalTab: (int.tryParse(q['tab'] ?? '') ?? 0).clamp(
          0,
          showAndroidWidgets ? 2 : 1,
        ),
      );
    case '/automation/mcp':
      return const _NormalizedEmbeddedTarget(
        route: '/automation/url-scheme',
        externalTab: 1,
      );
    case '/automation/widgets':
      return _NormalizedEmbeddedTarget(
        route: '/automation/url-scheme',
        externalTab: showAndroidWidgets ? 2 : 0,
      );
    case '/settings':
      return const _NormalizedEmbeddedTarget(route: '/settings/diy-toolbar');
    default:
      if (!_supportedEmbeddedRoutes.contains(path)) return null;
      return _NormalizedEmbeddedTarget(route: path);
  }
}

/// Scope exposed by [MePage] when rendering its expanded two-column desktop
/// workspace (`>= 1080px`), allowing embedded subpages to switch sibling
/// directory routes in-place without pushing full-screen routes over the
/// directory sidebar.
class MeEmbeddedNavigationScope extends InheritedWidget {
  const MeEmbeddedNavigationScope({
    super.key,
    required this.selectedRoute,
    required this.onSelectRoute,
    required super.child,
  });

  final String selectedRoute;
  final ValueChanged<String> onSelectRoute;

  static MeEmbeddedNavigationScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MeEmbeddedNavigationScope>();

  static bool isSupportedRoute(String route) =>
      _supportedEmbeddedRoutes.contains(route);

  @override
  bool updateShouldNotify(MeEmbeddedNavigationScope oldWidget) =>
      selectedRoute != oldWidget.selectedRoute ||
      onSelectRoute != oldWidget.onSelectRoute;
}

Widget _buildEmbeddedMePage(
  BuildContext context,
  _NormalizedEmbeddedTarget target,
) => switch (target.route) {
  '/books' => const BooksPage(),
  '/categories' => const CategoriesPage(),
  '/tags' => const TagsPage(),
  '/currencies' => const CurrenciesPage(),
  '/budget' => const BudgetPage(),
  '/reimburse' => ReimbursePage(
    onRecordTap: (id) => context.push('/record/$id'),
  ),
  '/periodic' => PeriodicPage(onRecordTap: (id) => context.push('/record/$id')),
  '/installments' => InstallmentPage(
    onRecordTap: (id) => context.push('/record/$id'),
  ),
  '/debts' => DebtPage(initialTab: target.debtsTab),
  '/savings' => SavingsDepositHubPage(
    initialTab: target.savingsTab,
    initialDepositAssetId: target.depositAssetId,
    onRecordTap: (id) => context.push('/record/$id'),
  ),
  '/reminders' => const ReminderPage(),
  '/backup' => const BackupPage(),
  '/import/csv' => CsvImportPage(initialTab: target.csvTab),
  '/notes' => NotesWishesHubPage(initialTab: target.notesTab),
  '/templates' => TemplatesPage(
    initialTab: target.templatesTab,
    initialRemarkCategoryId: target.remarkCategoryId,
  ),
  '/bank-cards' => const BankCardsPage(),
  '/records/batch' => const BatchEditPage(),
  '/attachments' => const BillImagesPage(),
  '/automation/auto-bill' => AutoBillPage(
    initialDraftId: target.autoBillDraftId,
    initialCaptureId: target.autoBillCaptureId,
    initialTab: target.autoBillTab,
  ),
  '/automation/url-scheme' => ExternalIntegrationHubPage(
    initialTab: target.externalTab,
  ),
  '/security/app-lock' => const AppLockSettingsPage(),
  '/settings/diy-toolbar' || '/settings' => const DiyToolbarSettingsPage(),
  '/settings/data-health' => const DataHealthPage(),
  '/about' => const AboutHelpPage(),
  _ => const BooksPage(),
};

/// Renders a canonical module full-width inside the 5th shell branch
/// (`/workspace?target=<route>`) with `HeroMode(enabled: false)` and
/// `KeyedSubtree` isolation.
Widget buildEmbeddedWorkspaceModule(
  BuildContext context,
  String? rawTarget, {
  String? fallbackRoute,
}) {
  return Consumer(
    builder: (context, ref, _) {
      final showAndroidWidgets = DesktopAdaptive.supportsMobileHomeWidgets(
        context,
      );
      String effectiveFallback = fallbackRoute ?? '/budget';
      if (fallbackRoute == null &&
          (rawTarget == null || rawTarget.trim().isEmpty)) {
        final hasSettings =
            ref.exists(databaseProvider) || ref.exists(appSettingsProvider);
        final settings = hasSettings
            ? (ref.watch(appSettingsProvider).value ?? AppSettings.defaults)
            : AppSettings.defaults;
        final pinned = settings.effectiveSidebarPinnedRoutes(
          isTablet: DesktopAdaptive.isTablet(context),
        );
        if (pinned.isNotEmpty) {
          effectiveFallback = pinned.first;
        }
      }
      final resolved =
          _resolveEmbeddedTarget(
            rawTarget,
            showAndroidWidgets: showAndroidWidgets,
          ) ??
          _resolveEmbeddedTarget(
            effectiveFallback,
            showAndroidWidgets: showAndroidWidgets,
          ) ??
          const _NormalizedEmbeddedTarget(route: '/budget');
      return KeyedSubtree(
        key: ValueKey<String>('workspace:${resolved.route}'),
        child: HeroMode(
          enabled: false,
          child: _buildEmbeddedMePage(context, resolved),
        ),
      );
    },
  );
}

class MePage extends ConsumerStatefulWidget {
  const MePage({super.key});

  @override
  ConsumerState<MePage> createState() => _MePageState();
}

class _MePageState extends ConsumerState<MePage> {
  _NormalizedEmbeddedTarget _selectedTarget = const _NormalizedEmbeddedTarget(
    route: '/books',
  );
  String? _lastSyncedSectionParam;
  String? _lastRedirectedNarrowSectionParam;
  final ScrollController _directoryScrollController = ScrollController();

  static String? _normalizeSectionRoute(
    String? raw, {
    required bool showAndroidWidgets,
  }) => _resolveEmbeddedTarget(
    raw,
    showAndroidWidgets: showAndroidWidgets,
  )?.route;

  static Uri? _activeTopRouterUri(BuildContext context) {
    final router = GoRouter.maybeOf(context);
    if (router == null) return null;
    return router.routerDelegate.currentConfiguration.uri;
  }

  static Uri? _currentRouterUri(BuildContext context) {
    if (GoRouter.maybeOf(context) == null) return null;
    try {
      return GoRouterState.of(context).uri;
    } catch (_) {
      return GoRouter.maybeOf(context)?.routerDelegate.currentConfiguration.uri;
    }
  }

  void _selectEmbeddedRoute(BuildContext context, String route) {
    final showAndroidWidgets = DesktopAdaptive.supportsMobileHomeWidgets(
      context,
    );
    final resolved = _resolveEmbeddedTarget(
      route,
      showAndroidWidgets: showAndroidWidgets,
    );
    if (resolved == null) return;
    final normalized = _normalizeSectionRoute(
      route,
      showAndroidWidgets: showAndroidWidgets,
    )!;
    if (_selectedTarget != resolved) {
      setState(() => _selectedTarget = resolved);
    }
    final currentUri = _currentRouterUri(context);
    final router = GoRouter.maybeOf(context);
    if (router != null &&
        currentUri != null &&
        currentUri.path == '/me' &&
        currentUri.queryParameters.containsKey('section') &&
        currentUri.queryParameters['section'] != normalized) {
      _lastSyncedSectionParam = normalized;
      router.go('/me?section=${Uri.encodeComponent(normalized)}');
    }
  }

  @override
  void dispose() {
    _directoryScrollController.dispose();
    super.dispose();
  }

  Widget _buildCardSection(
    BuildContext context, {
    required _MeSectionData section,
    required Color sectionCardColor,
    bool isFirst = false,
    double horizontalPadding = 16,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final baseTone = isDark ? section.accent.dark : section.accent.light;
    final fgTone = Color.lerp(baseTone, scheme.primary, 0.22)!;
    final badgeBg = fgTone.withValues(alpha: isDark ? 0.18 : 0.13);
    final badgeIconColor = isDark ? fgTone.withValues(alpha: 0.96) : fgTone;
    final headerHorizontal = horizontalPadding + 4;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            headerHorizontal,
            isFirst ? 6 : 16,
            headerHorizontal,
            7,
          ),
          child: Text(
            section.title,
            style: theme.textTheme.labelMedium?.copyWith(
              color: scheme.onSurfaceVariant.withValues(
                alpha: isDark ? 0.82 : 0.88,
              ),
              fontWeight: FontWeight.w600,
              letterSpacing: 0.35,
            ),
          ),
        ),
        Padding(
          padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
          child: Material(
            color: sectionCardColor,
            borderRadius: BorderRadius.circular(16),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                for (var i = 0; i < section.entries.length; i++) ...[
                  _MeMenuRow(
                    entry: section.entries[i],
                    badgeBg: badgeBg,
                    badgeIconColor: badgeIconColor,
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDirectorySection(
    BuildContext context, {
    required _MeSectionData section,
    required String selectedRoute,
    bool isFirst = false,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final baseTone = isDark ? section.accent.dark : section.accent.light;
    final fgTone = Color.lerp(baseTone, scheme.primary, 0.18)!;
    final badgeBg = fgTone.withValues(alpha: isDark ? 0.18 : 0.13);
    final badgeIconColor = isDark ? fgTone.withValues(alpha: 0.95) : fgTone;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(10, isFirst ? 4 : 14, 10, 4),
          child: Text(
            section.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(
              fontSize: 11.5,
              color: scheme.onSurfaceVariant.withValues(
                alpha: isDark ? 0.8 : 0.88,
              ),
              fontWeight: FontWeight.w600,
              letterSpacing: 0.3,
            ),
          ),
        ),
        for (final entry in section.entries)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 1),
            child: _DesktopDirectoryTile(
              entry: entry,
              badgeBg: badgeBg,
              badgeIconColor: badgeIconColor,
              selected: selectedRoute == entry.route,
              onTap: () => _selectEmbeddedRoute(context, entry.route),
            ),
          ),
      ],
    );
  }

  Widget _buildDirectoryHeaderAction(
    BuildContext context, {
    required Key actionKey,
    required String tooltip,
    required IconData icon,
    required IconData selectedIcon,
    required String route,
    required bool selected,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      child: Material(
        color: selected ? scheme.secondaryContainer : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: TallyAppBarIconButton(
          key: actionKey,
          tooltip: tooltip,
          icon: Icon(
            selected ? selectedIcon : icon,
            size: 20,
            color: selected
                ? scheme.onSecondaryContainer
                : scheme.onSurfaceVariant,
          ),
          onPressed: () => _selectEmbeddedRoute(context, route),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final draftCount = ref.watch(autoBillDraftCountProvider);
    final hasSettingsProvider =
        ref.exists(databaseProvider) || ref.exists(appSettingsProvider);
    final appSettings = hasSettingsProvider
        ? (ref.watch(appSettingsProvider).value ?? AppSettings.defaults)
        : AppSettings.defaults;
    final showBadgeDots = appSettings.showBadgeDots;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isTablet = DesktopAdaptive.isTablet(context);
    final useSideNav = DesktopAdaptive.useSideNavigation(context);
    final showAndroidWidgets = DesktopAdaptive.supportsMobileHomeWidgets(
      context,
    );
    final quickEntryVis =
        (ref.exists(databaseProvider) || ref.exists(cloudSyncSettingsProvider))
        ? ref.watch(quickSyncEntryVisibilityProvider)
        : (showHome: false, showMe: false);
    final rawSection = _currentRouterUri(context)?.queryParameters['section'];
    final hasExplicitSection =
        rawSection != null && rawSection.trim().isNotEmpty;
    final isFreshSectionParam = rawSection != _lastSyncedSectionParam;
    if (isFreshSectionParam) {
      _lastSyncedSectionParam = rawSection;
      final target = _resolveEmbeddedTarget(
        rawSection,
        showAndroidWidgets: showAndroidWidgets,
      );
      if (target != null && target != _selectedTarget) {
        _selectedTarget = target;
      }
    }
    final isExpandedDesktop = DesktopAdaptive.isExpandedDesktop(context);
    final excludedRoutes = useSideNav
        ? appSettings.effectiveSidebarPinnedRoutes(isTablet: isTablet).toSet()
        : const <String>{};
    final sections = _buildMeSections(
      draftCount: showBadgeDots ? draftCount : 0,
      excludedRoutes: excludedRoutes,
    );

    final activeTopUri = _activeTopRouterUri(context);
    final isActiveMeRoute = activeTopUri != null && activeTopUri.path == '/me';
    if (hasExplicitSection && isActiveMeRoute) {
      final resolvedExplicit = _resolveEmbeddedTarget(
        rawSection,
        showAndroidWidgets: showAndroidWidgets,
      );
      if (resolvedExplicit != null) {
        if (useSideNav && excludedRoutes.contains(resolvedExplicit.route)) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            final router = GoRouter.maybeOf(context);
            if (router == null) return;
            if (router.routerDelegate.currentConfiguration.uri.path != '/me') {
              return;
            }
            // Clear stale `?section=` on Branch 3 before switching to `/workspace`.
            context.go('/me');
            context.go(
              Uri(
                path: '/workspace',
                queryParameters: <String, String>{'target': rawSection.trim()},
              ).toString(),
            );
          });
        } else if (!isExpandedDesktop &&
            isFreshSectionParam &&
            _lastRedirectedNarrowSectionParam != rawSection) {
          _lastRedirectedNarrowSectionParam = rawSection;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            final router = GoRouter.maybeOf(context);
            if (router == null) return;
            if (router.routerDelegate.currentConfiguration.uri.path != '/me') {
              return;
            }
            context.go('/me');
            context.push(rawSection.trim());
          });
        }
      }
    } else if (!hasExplicitSection) {
      _lastRedirectedNarrowSectionParam = null;
    }

    if (isExpandedDesktop) {
      final directoryBg = isDark
          ? scheme.surfaceContainerLowest
          : Color.lerp(scheme.surface, scheme.surfaceContainerLow, 0.65)!;

      final visibleDirectoryRoutes = <String>{
        for (final section in sections)
          for (final entry in section.entries) entry.route,
      };
      var effectiveTarget = _selectedTarget;
      if (!visibleDirectoryRoutes.contains(effectiveTarget.route) &&
          !_meHeaderSystemRoutes.contains(effectiveTarget.route)) {
        final fallbackRoute = sections.isNotEmpty
            ? sections.first.entries.first.route
            : '/about';
        effectiveTarget = _NormalizedEmbeddedTarget(route: fallbackRoute);
      }

      return MeEmbeddedNavigationScope(
        selectedRoute: effectiveTarget.route,
        onSelectRoute: (route) => _selectEmbeddedRoute(context, route),
        child: Scaffold(
          body: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                key: const Key('me-desktop-directory'),
                width: 236,
                child: Material(
                  color: directoryBg,
                  child: SafeArea(
                    right: false,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Container(
                          height: kToolbarHeight,
                          padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '管理与设置',
                                  maxLines: 1,
                                  softWrap: false,
                                  overflow: TextOverflow.ellipsis,
                                  style:
                                      (theme.appBarTheme.titleTextStyle ??
                                              theme.textTheme.titleMedium)
                                          ?.copyWith(
                                            fontSize:
                                                kTallyMainTabTitleFontSize,
                                            fontWeight: FontWeight.w600,
                                            color: scheme.onSurface,
                                          ),
                                ),
                              ),
                              TallyAppBarIconButton(
                                key: const Key('me-appearance'),
                                tooltip: '外观与主题',
                                icon: TallyThemeShirtIcon(
                                  size: 20,
                                  color: scheme.onSurfaceVariant,
                                ),
                                onPressed: () =>
                                    showAppearanceSettingsSheet(context),
                              ),
                              _buildDirectoryHeaderAction(
                                context,
                                actionKey: const Key('me-app-lock'),
                                tooltip: '应用安全锁',
                                icon: Icons.lock_outline,
                                selectedIcon: Icons.lock_rounded,
                                route: '/security/app-lock',
                                selected:
                                    effectiveTarget.route ==
                                    '/security/app-lock',
                              ),
                              _buildDirectoryHeaderAction(
                                context,
                                actionKey: const Key('me-about'),
                                tooltip: '帮助与关于',
                                icon: Icons.help_outline,
                                selectedIcon: Icons.help_rounded,
                                route: '/about',
                                selected: effectiveTarget.route == '/about',
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 4),
                        Expanded(
                          child: SingleChildScrollView(
                            controller: _directoryScrollController,
                            padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
                            child: sections.isEmpty
                                ? Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 20,
                                    ),
                                    child: Text(
                                      '常用功能已全部固定到最左栏，可点击下方按钮随时调整。',
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                          ),
                                    ),
                                  )
                                : Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      for (var i = 0; i < sections.length; i++)
                                        _buildDirectorySection(
                                          context,
                                          section: sections[i],
                                          selectedRoute: effectiveTarget.route,
                                          isFirst: i == 0,
                                        ),
                                    ],
                                  ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
                          child: TallySoftButton.icon(
                            key: const Key('me-customize-sidebar-pins'),
                            compact: true,
                            onPressed: () =>
                                showCustomizeSidebarPinsSheet(context, ref),
                            icon: const Icon(Icons.push_pin_outlined, size: 16),
                            label: const Text('管理常用功能'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              VerticalDivider(
                width: 1,
                thickness: 1,
                color: scheme.outlineVariant.withValues(alpha: 0.45),
              ),
              Expanded(
                key: const Key('me-desktop-content-pane'),
                child: KeyedSubtree(
                  key: ValueKey<String>(effectiveTarget.route),
                  child: HeroMode(
                    enabled: false,
                    child: _buildEmbeddedMePage(context, effectiveTarget),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final sectionCardColor = isDark
        ? scheme.surfaceContainerLow
        : Color.lerp(
            scheme.surfaceContainerLow,
            scheme.surfaceContainer,
            0.55,
          )!;

    final cardAppBar = AppBar(
      backgroundColor: scheme.surface,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
      titleSpacing: 16,
      title: Text(
        '更多',
        style: (theme.appBarTheme.titleTextStyle ?? theme.textTheme.titleMedium)
            ?.copyWith(
              fontSize: kTallyMainTabTitleFontSize,
              fontWeight: FontWeight.w600,
              color: scheme.onSurface,
            ),
      ),
      actions: [
        TallyAppBarIconButton(
          key: const Key('me-appearance'),
          tooltip: '外观与主题',
          icon: const TallyThemeShirtIcon(),
          onPressed: () => showAppearanceSettingsSheet(context),
        ),
        TallyAppBarIconButton(
          key: const Key('me-app-lock'),
          tooltip: '应用安全锁',
          icon: const Icon(Icons.lock_outline),
          onPressed: () => context.push('/security/app-lock'),
        ),
        TallyAppBarIconButton(
          key: const Key('me-about'),
          tooltip: '帮助与关于',
          icon: const Icon(Icons.help_outline),
          onPressed: () => context.push('/about'),
        ),
        const SizedBox(width: kTallyAppBarActionsTrailingGap),
      ],
    );

    if (useSideNav &&
        DesktopAdaptive.sizeClassOf(context) == DesktopWindowSizeClass.medium) {
      final splitAt = sections.length >= 4 ? 2 : (sections.length / 2).ceil();
      final leftSections = sections.sublist(0, splitAt);
      final rightSections = sections.sublist(splitAt);

      return Scaffold(
        appBar: cardAppBar,
        body: SingleChildScrollView(
          key: const Key('me-desktop-card-grid'),
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 980),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (sections.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 32),
                      child: TallyEmptyState(
                        icon: Icons.push_pin_outlined,
                        title: '功能入口已全部固定到左侧栏',
                        subtitle: '可在左侧栏直接切换，或点击下方按钮调整固定项',
                      ),
                    )
                  else
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (var i = 0; i < leftSections.length; i++)
                                _buildCardSection(
                                  context,
                                  section: leftSections[i],
                                  sectionCardColor: sectionCardColor,
                                  isFirst: i == 0,
                                  horizontalPadding: 0,
                                ),
                            ],
                          ),
                        ),
                        if (rightSections.isNotEmpty) ...[
                          const SizedBox(width: 16),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (var i = 0; i < rightSections.length; i++)
                                  _buildCardSection(
                                    context,
                                    section: rightSections[i],
                                    sectionCardColor: sectionCardColor,
                                    isFirst: i == 0,
                                    horizontalPadding: 0,
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  const SizedBox(height: 16),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TallySoftButton.icon(
                      key: const Key('me-customize-sidebar-pins'),
                      compact: true,
                      onPressed: () =>
                          showCustomizeSidebarPinsSheet(context, ref),
                      icon: const Icon(Icons.push_pin_outlined, size: 16),
                      label: const Text('管理常用功能'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Scaffold(
      appBar: cardAppBar,
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(0, 2, 0, 28),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!isDesktop && quickEntryVis.showMe)
              MobileMeSyncQuickCard(cardColor: sectionCardColor),
            for (var i = 0; i < sections.length; i++)
              _buildCardSection(
                context,
                section: sections[i],
                sectionCardColor: sectionCardColor,
                isFirst: i == 0 && (isDesktop || !quickEntryVis.showMe),
              ),
          ],
        ),
      ),
    );
  }
}

class _DesktopDirectoryTile extends StatelessWidget {
  const _DesktopDirectoryTile({
    required this.entry,
    required this.badgeBg,
    required this.badgeIconColor,
    required this.selected,
    required this.onTap,
  });

  final _MeMenuEntry entry;
  final Color badgeBg;
  final Color badgeIconColor;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    final isDark = scheme.brightness == Brightness.dark;
    final selectedBg = scheme.secondaryContainer;
    final activeFg = scheme.onSecondaryContainer;

    Widget iconBadge = Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        color: selected
            ? activeFg.withValues(alpha: isDark ? 0.20 : 0.14)
            : badgeBg,
        borderRadius: BorderRadius.circular(8),
      ),
      alignment: Alignment.center,
      child: Icon(
        entry.icon,
        size: 17,
        color: selected ? activeFg : badgeIconColor,
      ),
    );

    if (entry.badgeCount > 0) {
      iconBadge = Badge(label: Text('${entry.badgeCount}'), child: iconBadge);
    }

    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        color: selected ? selectedBg : Colors.transparent,
        borderRadius: BorderRadius.circular(11),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: entry.key,
          splashFactory: NoSplash.splashFactory,
          borderRadius: BorderRadius.circular(11),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 40),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Row(
                children: [
                  iconBadge,
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      entry.title,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontSize: 13.5,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: selected ? activeFg : scheme.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MeMenuRow extends StatelessWidget {
  const _MeMenuRow({
    required this.entry,
    required this.badgeBg,
    required this.badgeIconColor,
  });

  final _MeMenuEntry entry;
  final Color badgeBg;
  final Color badgeIconColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    Widget iconBadge = Container(
      width: 32,
      height: 32,
      decoration: BoxDecoration(
        color: badgeBg,
        borderRadius: BorderRadius.circular(9),
      ),
      alignment: Alignment.center,
      child: Icon(entry.icon, size: 18, color: badgeIconColor),
    );

    if (entry.badgeCount > 0) {
      iconBadge = Badge(label: Text('${entry.badgeCount}'), child: iconBadge);
    }

    return InkWell(
      key: entry.key,
      onTap: () => context.push(entry.route),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 50),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 9, 12, 9),
          child: Row(
            children: [
              iconBadge,
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  entry.title,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyLarge?.copyWith(
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                    color: scheme.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
