import 'dart:convert';

import '../../core/failure.dart';
import '../model/codes.dart';

/// `ti_preference` key storing serialized [AppSettings] JSON (`docs/modules/settings-and-health.md` R1..R6).
const String appSettingsPreferenceKey = 'app_settings';

/// Default brand seed hex matching `Color(0xff138eaa)` (`BRAND-001`).
const String defaultThemeSeedHex = '138EAA';

/// Allowed default record types when opening "记一笔" (`0` 支出, `1` 收入, `2` 转账).
const Set<int> allowedDefaultRecordTypes = <int>{
  RecordType.expense,
  RecordType.income,
  RecordType.transfer,
};

const _corruptSettings = Failure(FailureCode.corruptData, '应用设置格式损坏');

/// Pure Dart theme mode preference (`docs/modules/settings-and-health.md` R1..R6, `P-03`).
enum AppThemeModePreference {
  system('system', '跟随系统'),
  light('light', '浅色模式'),
  dark('dark', '深色模式');

  const AppThemeModePreference(this.code, this.label);
  final String code;
  final String label;

  static AppThemeModePreference fromCode(String? code) => switch (code) {
    'light' => AppThemeModePreference.light,
    'dark' => AppThemeModePreference.dark,
    'system' || null || '' => AppThemeModePreference.system,
    _ => throw _corruptSettings,
  };
}

/// Preferred budget period for the real-time record editor budget hint (`docs/modules/budget.md` R1, R4, R6..R8; `docs/modules/settings-and-health.md` R1..R6).
enum RecordBudgetHintMode {
  auto('auto', '自动'),
  monthly('monthly', '月预算'),
  yearly('yearly', '年预算');

  const RecordBudgetHintMode(this.code, this.label);
  final String code;
  final String label;

  static RecordBudgetHintMode fromCode(String? code) => switch (code) {
    'auto' || null || '' => RecordBudgetHintMode.auto,
    'monthly' => RecordBudgetHintMode.monthly,
    'yearly' => RecordBudgetHintMode.yearly,
    _ => throw _corruptSettings,
  };
}

/// Curated free theme color swatches (`P-03`: zero VIP gating).
final class ThemeSeedPreset {
  const ThemeSeedPreset({required this.hex, required this.name});

  final String hex;
  final String name;

  int get argb32 => 0xFF000000 | int.parse(hex, radix: 16);
}

const List<ThemeSeedPreset> themeSeedPresets = <ThemeSeedPreset>[
  ThemeSeedPreset(hex: '138EAA', name: '海岛青'),
  ThemeSeedPreset(hex: '2E7D32', name: '松林绿'),
  ThemeSeedPreset(hex: '1565C0', name: '深海蓝'),
  ThemeSeedPreset(hex: '6A1B9A', name: '暮光紫'),
  ThemeSeedPreset(hex: 'C62828', name: '珊瑚红'),
  ThemeSeedPreset(hex: 'EF6C00', name: '暖阳橙'),
  ThemeSeedPreset(hex: '455A64', name: '岩灰蓝'),
];

/// Validates and normalizes a 6-digit RGB hex string (accepts optional `#`).
String normalizeThemeSeedHex(String raw) {
  var trimmed = raw.trim();
  if (trimmed.startsWith('#')) {
    trimmed = trimmed.substring(1);
  }
  if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(trimmed)) {
    throw const Failure(FailureCode.validation, '主题色须为 6 位十六进制颜色码（如 138EAA）');
  }
  return trimmed.toUpperCase();
}

/// Validates that [recordType] is allowed as a default new-bill tab (`{0, 1, 2}`).
void validateDefaultRecordType(int recordType) {
  if (!allowedDefaultRecordTypes.contains(recordType)) {
    throw const Failure(FailureCode.validation, '默认记账类型仅支持支出、收入或转账');
  }
}

/// Catalog metadata for a module route that can be pinned to the desktop /
/// tablet left navigation sidebar (`ADR-013`, `docs/modules/settings-and-health.md` R1..R6).
final class SidebarPinnableItem {
  const SidebarPinnableItem({
    required this.route,
    required this.title,
    required this.shortLabel,
    required this.groupTitle,
  });

  final String route;
  final String title;
  final String shortLabel;
  final String groupTitle;
}

/// Canonical ordered catalog of all `MePage` modules eligible for pinning into
/// the PC / Pad left sidebar.
const List<SidebarPinnableItem> sidebarPinnableCatalog = <SidebarPinnableItem>[
  // 基础管理
  SidebarPinnableItem(
    route: '/books',
    title: '账本管理',
    shortLabel: '账本',
    groupTitle: '基础管理',
  ),
  SidebarPinnableItem(
    route: '/categories',
    title: '分类管理',
    shortLabel: '分类',
    groupTitle: '基础管理',
  ),
  SidebarPinnableItem(
    route: '/tags',
    title: '标签管理',
    shortLabel: '标签',
    groupTitle: '基础管理',
  ),
  SidebarPinnableItem(
    route: '/currencies',
    title: '币种与汇率',
    shortLabel: '汇率',
    groupTitle: '基础管理',
  ),
  SidebarPinnableItem(
    route: '/settings/diy-toolbar',
    title: '记账偏好',
    shortLabel: '偏好',
    groupTitle: '基础管理',
  ),
  // 计划与提醒
  SidebarPinnableItem(
    route: '/budget',
    title: '预算管理',
    shortLabel: '预算',
    groupTitle: '计划与提醒',
  ),
  SidebarPinnableItem(
    route: '/reimburse',
    title: '报销管理',
    shortLabel: '报销',
    groupTitle: '计划与提醒',
  ),
  SidebarPinnableItem(
    route: '/periodic',
    title: '周期记账',
    shortLabel: '周期',
    groupTitle: '计划与提醒',
  ),
  SidebarPinnableItem(
    route: '/installments',
    title: '分期管理',
    shortLabel: '分期',
    groupTitle: '计划与提醒',
  ),
  SidebarPinnableItem(
    route: '/debts',
    title: '借贷与押金',
    shortLabel: '借贷',
    groupTitle: '计划与提醒',
  ),
  SidebarPinnableItem(
    route: '/savings',
    title: '储蓄与定存',
    shortLabel: '储蓄',
    groupTitle: '计划与提醒',
  ),
  SidebarPinnableItem(
    route: '/reminders',
    title: '记账提醒',
    shortLabel: '提醒',
    groupTitle: '计划与提醒',
  ),
  // 数据与备份
  SidebarPinnableItem(
    route: '/backup',
    title: '云同步与备份',
    shortLabel: '备份',
    groupTitle: '数据与备份',
  ),
  SidebarPinnableItem(
    route: '/import/csv',
    title: '账单导入与导出',
    shortLabel: '导入',
    groupTitle: '数据与备份',
  ),
  SidebarPinnableItem(
    route: '/settings/data-health',
    title: '数据体检',
    shortLabel: '体检',
    groupTitle: '数据与备份',
  ),
  // 常用工具
  SidebarPinnableItem(
    route: '/notes',
    title: '便签与心愿',
    shortLabel: '便签',
    groupTitle: '常用工具',
  ),
  SidebarPinnableItem(
    route: '/templates',
    title: '账单模板',
    shortLabel: '模板',
    groupTitle: '常用工具',
  ),
  SidebarPinnableItem(
    route: '/bank-cards',
    title: '银行卡备忘',
    shortLabel: '卡包',
    groupTitle: '常用工具',
  ),
  SidebarPinnableItem(
    route: '/records/batch',
    title: '账单批量操作',
    shortLabel: '批量',
    groupTitle: '常用工具',
  ),
  SidebarPinnableItem(
    route: '/attachments',
    title: '账单图片库',
    shortLabel: '图片',
    groupTitle: '常用工具',
  ),
  // 智能与外部联动
  SidebarPinnableItem(
    route: '/automation/auto-bill',
    title: '智能记账',
    shortLabel: '智能',
    groupTitle: '智能与外部联动',
  ),
  SidebarPinnableItem(
    route: '/automation/url-scheme',
    title: '外部联动与组件',
    shortLabel: '联动',
    groupTitle: '智能与外部联动',
  ),
  // 安全与系统设置
  SidebarPinnableItem(
    route: '/security/app-lock',
    title: '应用安全锁',
    shortLabel: '安全',
    groupTitle: '安全与系统设置',
  ),
  SidebarPinnableItem(
    route: '/about',
    title: '帮助与关于',
    shortLabel: '关于',
    groupTitle: '安全与系统设置',
  ),
];

/// Default pinned sidebar routes on desktop (`Windows` / `Linux` / `macOS`).
const List<String> defaultDesktopSidebarPinnedRoutes = <String>[
  '/budget',
  '/reimburse',
  '/periodic',
  '/installments',
  '/debts',
];

/// Default pinned sidebar routes on tablets (`Android` / `iPadOS` / `HarmonyOS`).
const List<String> defaultTabletSidebarPinnedRoutes = <String>[
  '/budget',
  '/reimburse',
  '/periodic',
  '/installments',
  '/debts',
  '/automation/auto-bill',
];

final Map<String, SidebarPinnableItem> _sidebarPinnableByRoute =
    <String, SidebarPinnableItem>{
      for (final item in sidebarPinnableCatalog) item.route: item,
    };

/// Resolves [raw] (including legacy pre-consolidation route aliases) to a
/// canonical pinnable sidebar route, or `null` if unsupported.
String? canonicalizeSidebarPinnedRoute(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final candidate = trimmed.startsWith('/') ? trimmed : '/$trimmed';
  final path = Uri.tryParse(candidate)?.path ?? candidate;
  final mapped = switch (path) {
    '/deposits' => '/savings',
    '/wishes' => '/notes',
    '/automation/mcp' || '/automation/widgets' => '/automation/url-scheme',
    '/export/csv' || '/import/batches' => '/import/csv',
    '/remarks' => '/templates',
    '/automation/ocr' => '/automation/auto-bill',
    '/settings' => '/settings/diy-toolbar',
    _ => path,
  };
  return _sidebarPinnableByRoute.containsKey(mapped) ? mapped : null;
}

/// Returns the [SidebarPinnableItem] metadata for [route] (accepting legacy
/// aliases), or `null` if unknown.
SidebarPinnableItem? sidebarPinnableItemForRoute(String? route) {
  final canonical = canonicalizeSidebarPinnedRoute(route);
  if (canonical == null) return null;
  return _sidebarPinnableByRoute[canonical];
}

/// Normalizes, deduplicates (preserving first-seen order), and filters unknown
/// entries from a raw sidebar pinned route list.
List<String> normalizeSidebarPinnedRoutes(Iterable<Object?>? raw) {
  if (raw == null) return const <String>[];
  final seen = <String>{};
  final normalized = <String>[];
  for (final item in raw) {
    if (item is! String) continue;
    final canonical = canonicalizeSidebarPinnedRoute(item);
    if (canonical != null && seen.add(canonical)) {
      normalized.add(canonical);
    }
  }
  return List<String>.unmodifiable(normalized);
}

bool _stringListsEqual(List<String>? a, List<String>? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// System & Home page configuration model (`docs/modules/settings-and-health.md` R1..R6).
final class AppSettings {
  const AppSettings({
    this.showBalanceChangeRecordOnHome = false,
    this.showHomeAssetSummaryBanner = true,
    this.showHomeBudgetCard = true,
    this.showRecordBudgetHint = true,
    this.recordBudgetHintMode = RecordBudgetHintMode.auto,
    this.defaultRecordType = RecordType.expense,
    this.themeMode = AppThemeModePreference.system,
    this.themeSeedHex = defaultThemeSeedHex,
    this.hideAssetMoney = false,
    this.showBadgeDots = true,
    this.launchToQuickRecord = false,
    this.showPeriodicCatchUpBanner = false,
    this.showCalendarLunar = false,
    this.sidebarPinnedRoutes,
  });

  static const AppSettings defaults = AppSettings();

  /// `home-and-period.md` R2: whether `type=4` balance adjustments appear on Home.
  final bool showBalanceChangeRecordOnHome;

  /// Whether Home shows the net-worth / asset summary banner card.
  final bool showHomeAssetSummaryBanner;

  /// Whether Home shows the current-period budget progress card.
  final bool showHomeBudgetCard;

  /// Whether the record editor shows the real-time budget hint bar (`docs/modules/budget.md` R1, R4, R6..R8).
  final bool showRecordBudgetHint;

  /// Preferred budget period mode for the record editor budget hint (`auto` / `monthly` / `yearly`).
  final RecordBudgetHintMode recordBudgetHintMode;

  /// Default record type (`0` expense, `1` income, `2` transfer).
  final int defaultRecordType;

  /// Appearance mode (`system` / `light` / `dark`).
  final AppThemeModePreference themeMode;

  /// Normalized 6-char uppercase RGB hex seed color (`138EAA` by default).
  final String themeSeedHex;

  /// `asset-overview.md` R6: whether net-worth and account figures are masked as `***`.
  final bool hideAssetMoney;

  /// Whether navigation, feature entry, and credit statement pending badge dots are shown.
  final bool showBadgeDots;

  /// Whether cold-starting the app opens the "记一笔" record editor directly.
  final bool launchToQuickRecord;

  /// Whether automatic periodic bookkeeping catch-up shows a lightweight
  /// summary banner on Home / Periodic pages (`docs/modules/periodic-records.md`).
  final bool showPeriodicCatchUpBanner;

  /// Whether the calendar grid shows offline Chinese lunar dates, 24 solar
  /// terms, and festival/holiday subtitles (`docs/modules/calendar.md`).
  final bool showCalendarLunar;

  /// User-customized left sidebar pinned module routes (`null` = follow
  /// platform defaults via [effectiveSidebarPinnedRoutes]; non-null, including
  /// `[]`, = explicit user customization).
  final List<String>? sidebarPinnedRoutes;

  /// Resolves the active pinned module routes for the current device class.
  List<String> effectiveSidebarPinnedRoutes({required bool isTablet}) {
    final custom = sidebarPinnedRoutes;
    if (custom != null) {
      return normalizeSidebarPinnedRoutes(custom);
    }
    return isTablet
        ? defaultTabletSidebarPinnedRoutes
        : defaultDesktopSidebarPinnedRoutes;
  }

  /// ARGB 32-bit integer (`0xFFRRGGBB`) ready for `Color(...)`.
  int get themeSeedArgb32 => 0xFF000000 | int.parse(themeSeedHex, radix: 16);

  AppSettings validated() {
    validateDefaultRecordType(defaultRecordType);
    final normalizedHex = normalizeThemeSeedHex(themeSeedHex);
    return AppSettings(
      showBalanceChangeRecordOnHome: showBalanceChangeRecordOnHome,
      showHomeAssetSummaryBanner: showHomeAssetSummaryBanner,
      showHomeBudgetCard: showHomeBudgetCard,
      showRecordBudgetHint: showRecordBudgetHint,
      recordBudgetHintMode: recordBudgetHintMode,
      defaultRecordType: defaultRecordType,
      themeMode: themeMode,
      themeSeedHex: normalizedHex,
      hideAssetMoney: hideAssetMoney,
      showBadgeDots: showBadgeDots,
      launchToQuickRecord: launchToQuickRecord,
      showPeriodicCatchUpBanner: showPeriodicCatchUpBanner,
      showCalendarLunar: showCalendarLunar,
      sidebarPinnedRoutes: sidebarPinnedRoutes == null
          ? null
          : normalizeSidebarPinnedRoutes(sidebarPinnedRoutes),
    );
  }

  AppSettings copyWith({
    bool? showBalanceChangeRecordOnHome,
    bool? showHomeAssetSummaryBanner,
    bool? showHomeBudgetCard,
    bool? showRecordBudgetHint,
    RecordBudgetHintMode? recordBudgetHintMode,
    int? defaultRecordType,
    AppThemeModePreference? themeMode,
    String? themeSeedHex,
    bool? hideAssetMoney,
    bool? showBadgeDots,
    bool? launchToQuickRecord,
    bool? showPeriodicCatchUpBanner,
    bool? showCalendarLunar,
    List<String>? sidebarPinnedRoutes,
    bool clearSidebarPinnedRoutes = false,
  }) => AppSettings(
    showBalanceChangeRecordOnHome:
        showBalanceChangeRecordOnHome ?? this.showBalanceChangeRecordOnHome,
    showHomeAssetSummaryBanner:
        showHomeAssetSummaryBanner ?? this.showHomeAssetSummaryBanner,
    showHomeBudgetCard: showHomeBudgetCard ?? this.showHomeBudgetCard,
    showRecordBudgetHint: showRecordBudgetHint ?? this.showRecordBudgetHint,
    recordBudgetHintMode: recordBudgetHintMode ?? this.recordBudgetHintMode,
    defaultRecordType: defaultRecordType ?? this.defaultRecordType,
    themeMode: themeMode ?? this.themeMode,
    themeSeedHex: themeSeedHex != null
        ? normalizeThemeSeedHex(themeSeedHex)
        : this.themeSeedHex,
    hideAssetMoney: hideAssetMoney ?? this.hideAssetMoney,
    showBadgeDots: showBadgeDots ?? this.showBadgeDots,
    launchToQuickRecord: launchToQuickRecord ?? this.launchToQuickRecord,
    showPeriodicCatchUpBanner:
        showPeriodicCatchUpBanner ?? this.showPeriodicCatchUpBanner,
    showCalendarLunar: showCalendarLunar ?? this.showCalendarLunar,
    sidebarPinnedRoutes: clearSidebarPinnedRoutes
        ? null
        : (sidebarPinnedRoutes != null
              ? normalizeSidebarPinnedRoutes(sidebarPinnedRoutes)
              : this.sidebarPinnedRoutes),
  );

  Map<String, Object> toJson() => <String, Object>{
    'showBalanceChangeRecordOnHome': showBalanceChangeRecordOnHome,
    'showHomeAssetSummaryBanner': showHomeAssetSummaryBanner,
    'showHomeBudgetCard': showHomeBudgetCard,
    'showRecordBudgetHint': showRecordBudgetHint,
    'recordBudgetHintMode': recordBudgetHintMode.code,
    'defaultRecordType': defaultRecordType,
    'themeMode': themeMode.code,
    'themeSeedHex': themeSeedHex,
    'hideAssetMoney': hideAssetMoney,
    'showBadgeDots': showBadgeDots,
    'launchToQuickRecord': launchToQuickRecord,
    'showPeriodicCatchUpBanner': showPeriodicCatchUpBanner,
    'showCalendarLunar': showCalendarLunar,
    if (sidebarPinnedRoutes != null)
      'sidebarPinnedRoutes': List<String>.of(sidebarPinnedRoutes!),
  };

  String encode() => jsonEncode(toJson());

  static AppSettings parse(String? text) {
    if (text == null || text.trim().isEmpty) return defaults;
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      throw _corruptSettings;
    }
    if (decoded is! Map<String, Object?>) throw _corruptSettings;

    final showBalanceChange = decoded['showBalanceChangeRecordOnHome'] ?? false;
    final showAssetBanner = decoded['showHomeAssetSummaryBanner'] ?? true;
    final showBudgetCard = decoded['showHomeBudgetCard'] ?? true;
    final showRecordBudgetHint = decoded['showRecordBudgetHint'] ?? true;
    final rawRecordBudgetHintMode = decoded['recordBudgetHintMode'];
    final defaultType = decoded['defaultRecordType'] ?? RecordType.expense;
    final rawMode = decoded['themeMode'] as String?;
    final rawHex = (decoded['themeSeedHex'] as String?) ?? defaultThemeSeedHex;
    final hideAssetMoney = decoded['hideAssetMoney'] ?? false;
    final showBadgeDots = decoded['showBadgeDots'] ?? true;
    final launchToQuickRecord = decoded['launchToQuickRecord'] ?? false;
    final rawShowPeriodicCatchUpBanner = decoded['showPeriodicCatchUpBanner'];
    final showPeriodicCatchUpBanner = rawShowPeriodicCatchUpBanner is bool
        ? rawShowPeriodicCatchUpBanner
        : false;
    final rawShowCalendarLunar = decoded['showCalendarLunar'];
    final showCalendarLunar = rawShowCalendarLunar is bool
        ? rawShowCalendarLunar
        : false;
    final rawSidebarPinnedRoutes = decoded['sidebarPinnedRoutes'];

    if (showBalanceChange is! bool ||
        showAssetBanner is! bool ||
        showBudgetCard is! bool ||
        showRecordBudgetHint is! bool ||
        hideAssetMoney is! bool ||
        showBadgeDots is! bool ||
        launchToQuickRecord is! bool ||
        (rawRecordBudgetHintMode != null &&
            rawRecordBudgetHintMode is! String) ||
        (rawSidebarPinnedRoutes != null && rawSidebarPinnedRoutes is! List) ||
        defaultType is! int ||
        !allowedDefaultRecordTypes.contains(defaultType)) {
      throw _corruptSettings;
    }

    final String cleanHex;
    try {
      cleanHex = normalizeThemeSeedHex(rawHex);
    } on Failure {
      throw _corruptSettings;
    }

    final List<String>? parsedPinnedRoutes = rawSidebarPinnedRoutes == null
        ? null
        : normalizeSidebarPinnedRoutes(rawSidebarPinnedRoutes as List<Object?>);

    return AppSettings(
      showBalanceChangeRecordOnHome: showBalanceChange,
      showHomeAssetSummaryBanner: showAssetBanner,
      showHomeBudgetCard: showBudgetCard,
      showRecordBudgetHint: showRecordBudgetHint,
      recordBudgetHintMode: RecordBudgetHintMode.fromCode(
        rawRecordBudgetHintMode as String?,
      ),
      defaultRecordType: defaultType,
      themeMode: AppThemeModePreference.fromCode(rawMode),
      themeSeedHex: cleanHex,
      hideAssetMoney: hideAssetMoney,
      showBadgeDots: showBadgeDots,
      launchToQuickRecord: launchToQuickRecord,
      showPeriodicCatchUpBanner: showPeriodicCatchUpBanner,
      showCalendarLunar: showCalendarLunar,
      sidebarPinnedRoutes: parsedPinnedRoutes,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AppSettings &&
          showBalanceChangeRecordOnHome ==
              other.showBalanceChangeRecordOnHome &&
          showHomeAssetSummaryBanner == other.showHomeAssetSummaryBanner &&
          showHomeBudgetCard == other.showHomeBudgetCard &&
          showRecordBudgetHint == other.showRecordBudgetHint &&
          recordBudgetHintMode == other.recordBudgetHintMode &&
          defaultRecordType == other.defaultRecordType &&
          themeMode == other.themeMode &&
          themeSeedHex == other.themeSeedHex &&
          hideAssetMoney == other.hideAssetMoney &&
          showBadgeDots == other.showBadgeDots &&
          launchToQuickRecord == other.launchToQuickRecord &&
          showPeriodicCatchUpBanner == other.showPeriodicCatchUpBanner &&
          showCalendarLunar == other.showCalendarLunar &&
          _stringListsEqual(sidebarPinnedRoutes, other.sidebarPinnedRoutes);

  @override
  int get hashCode => Object.hash(
    showBalanceChangeRecordOnHome,
    showHomeAssetSummaryBanner,
    showHomeBudgetCard,
    showRecordBudgetHint,
    recordBudgetHintMode,
    defaultRecordType,
    themeMode,
    themeSeedHex,
    hideAssetMoney,
    showBadgeDots,
    launchToQuickRecord,
    showPeriodicCatchUpBanner,
    showCalendarLunar,
    sidebarPinnedRoutes == null ? null : Object.hashAll(sidebarPinnedRoutes!),
  );
}
