import '../../core/failure.dart';
import '../../core/money.dart';
import '../model/codes.dart';
import 'asset_overview.dart' show normalizeCurrency;
import 'auto_map_rules.dart' show detectExplicitPaymentCurrency;

/// Maximum single bill amount accepted by URL Scheme (`88,888,888,888.00`).
final BigInt maxUrlSchemeAmountMinor = BigInt.parse('8888888888800');

/// Supported URL scheme (`BRAND-001`).
const Set<String> supportedUrlSchemes = {'tallyisle'};

/// Semantic actions resolved from an incoming deep-link URI (`docs/modules/url-scheme-widgets.md` R1..R3).
enum UrlSchemeAction {
  home,
  calendar,
  stat,
  newBill,
  addBill,
  internalReminder,

  /// `tallyisle://smartbill?text=…&clipboard=1&mode=auto|draft|confirm&app=…`
  smartBill,

  /// `tallyisle://drafts` → pending-draft inbox.
  drafts,

  /// `tallyisle://ocr` → image / text bill recognition page.
  ocr,
}

/// Base route of the smart-bill & auto-bookkeeping 3-tab hub.
const String autoBillHubRoute = '/automation/auto-bill';

/// Route of the auto-bill pending-draft inbox tab (`?tab=drafts`).
const String autoBillDraftsRoute = '/automation/auto-bill?tab=drafts';

/// Route of the OCR bill recognition page.
const String ocrBillRoute = '/automation/ocr';

/// Route the UI layer should register to open the smart-bill quick sheet in
/// confirm mode (query: `text`, `clipboard`, `app`).
const String smartBillConfirmRoute = '/automation/smart-bill';

/// Maximum accepted smart-bill text length.
const int maxSmartBillTextLength = 5000;

/// How a `smartbill` URI should be handled.
enum SmartBillUrlMode {
  /// Tiered: auto-confirm when the 熟店 gate passes, otherwise queue a draft.
  auto('auto'),

  /// Always queue a pending draft.
  draft('draft'),

  /// Open TallyIsle's prefilled confirm sheet (no silent write).
  confirm('confirm');

  const SmartBillUrlMode(this.wireKey);
  final String wireKey;

  static SmartBillUrlMode? fromWireKey(String? raw) {
    final key = raw?.trim().toLowerCase();
    for (final m in SmartBillUrlMode.values) {
      if (m.wireKey == key) return m;
    }
    return null;
  }
}

/// Validated parameters of a `tallyisle://smartbill` URI.
final class UrlSmartBillParams {
  const UrlSmartBillParams({
    this.text,
    this.readClipboard = false,
    this.mode = SmartBillUrlMode.auto,
    this.sourceApp,
  });

  /// Payment / SMS / colloquial text (may be `null` when [readClipboard]).
  final String? text;

  /// `clipboard=1`: the user explicitly asked to read the clipboard (only the
  /// UI layer may read it, after this explicit trigger; never in background).
  final bool readClipboard;
  final SmartBillUrlMode mode;
  final String? sourceApp;

  /// Clipboard reads always require the foreground confirm UI.
  SmartBillUrlMode get effectiveMode =>
      readClipboard && (text == null || text!.isEmpty)
      ? SmartBillUrlMode.confirm
      : mode;
}

/// Validated parameters for a direct `addbill` execution (`docs/modules/url-scheme-widgets.md` R2, R3).
final class UrlAddBillParams {
  const UrlAddBillParams({
    required this.type,
    required this.money,
    this.discount,
    this.fee,
    this.feeFromTarget = false,
    this.sourceCurrency,
    this.bookRef,
    this.categoryRef,
    this.asset1Ref,
    this.asset2Ref,
    this.remark = '',
    this.recordTimeMs,
    this.excludeBudget = false,
    this.excludeExIn = false,
    this.tagRefs = const [],
  });

  final int type;

  /// Gross amount entered in the URL (`> 0`).
  final Money money;

  /// Optional discount for expense/income/transfer (`>= 0` and `<= money`).
  final Money? discount;

  /// Optional transfer fee (`>= 0`, `type == RecordType.transfer`).
  final Money? fee;
  final bool feeFromTarget;

  /// Explicit source currency code (`CNY`, `USD`, `HKD`, ...) if specified via
  /// `currency`/`sc` or currency symbol in `money` (`F-10`).
  final String? sourceCurrency;
  final String? bookRef;
  final String? categoryRef;
  final String? asset1Ref;
  final String? asset2Ref;
  final String remark;
  final int? recordTimeMs;
  final bool excludeBudget;
  final bool excludeExIn;
  final List<String> tagRefs;

  /// Net booked amount (`money - discount` for expense/income/transfer, `money` otherwise).
  Money get netMoney {
    final d = discount;
    if (d != null &&
        !d.isZero &&
        (type == RecordType.expense ||
            type == RecordType.income ||
            type == RecordType.transfer)) {
      return money - d;
    }
    return money;
  }
}

/// Result of parsing a `tallyisle://` URI (`docs/modules/url-scheme-widgets.md` R1).
final class ParsedUrlSchemeCommand {
  const ParsedUrlSchemeCommand({
    required this.rawUri,
    required this.scheme,
    required this.action,
    this.targetRoute,
    this.addBill,
    this.year,
    this.month,
    this.bookRef,
    this.smartBill,
  });

  final String rawUri;
  final String scheme;
  final UrlSchemeAction action;

  /// GoRouter path to navigate to when this URI is a navigation or `showsheet` action.
  final String? targetRoute;

  /// Direct ledger write payload when `action == UrlSchemeAction.addBill` and `showsheet` is false.
  final UrlAddBillParams? addBill;

  final int? year;
  final int? month;
  final String? bookRef;

  /// Present when `action == UrlSchemeAction.smartBill`.
  final UrlSmartBillParams? smartBill;

  bool get writesDirectly => addBill != null;
}

/// Ready-to-use URL Scheme template shown in the in-app documentation & tester.
final class UrlSchemeTemplate {
  const UrlSchemeTemplate({
    required this.title,
    required this.description,
    required this.tallyIsleUri,
  });

  final String title;
  final String description;
  final String tallyIsleUri;
}

const List<UrlSchemeTemplate> urlSchemeTemplates = [
  UrlSchemeTemplate(
    title: '打开账单明细',
    description: '直接拉起帐屿并定位至明细列表。',
    tallyIsleUri: 'tallyisle://home',
  ),
  UrlSchemeTemplate(
    title: '打开日历视图',
    description: '直接进入月度收支日历页。',
    tallyIsleUri: 'tallyisle://calendar',
  ),
  UrlSchemeTemplate(
    title: '打开统计总览（可指定年月）',
    description: '进入统计页，支持可选 year 与 month 参数。',
    tallyIsleUri: 'tallyisle://stat?year=2026&month=11',
  ),
  UrlSchemeTemplate(
    title: '拉起新建记账页（预填参数）',
    description: '打开“记一笔”表单并预填金额与备注，确认后保存。',
    tallyIsleUri: 'tallyisle://newbill?type=0&money=25.50&remark=工作午餐',
  ),
  UrlSchemeTemplate(
    title: '直接记一笔支出（静默入账）',
    description: '按分类名/账户名或 ID 解析并通过账务引擎直接幂等入账。',
    tallyIsleUri:
        'tallyisle://addbill?type=0&money=18.50&category=餐饮&remark=瑞幸咖啡',
  ),
  UrlSchemeTemplate(
    title: '直接记一笔转账（含手续费）',
    description: '在两个资金账户间记一笔转账，可选附带手续费。',
    tallyIsleUri:
        'tallyisle://addbill?type=2&money=1000.00&fee=1.00&asset1=储蓄卡&asset2=信用卡&remark=信用卡还款',
  ),
  UrlSchemeTemplate(
    title: '智能识账（一句话 / 通知文本）',
    description:
        'iOS 快捷指令或鸿蒙场景把截屏文字、短信或口语传入 text；熟店规则满足“分类+账户”时自动入账，否则进入待确认账单。',
    tallyIsleUri: 'tallyisle://smartbill?text=早饭包子8.5微信&mode=auto&app=shortcut',
  ),
  UrlSchemeTemplate(
    title: '智能识账（静默暂存待确认）',
    description: '后台静默把文本收进待确认账单，稍后在帐屿中核对入账。',
    tallyIsleUri: 'tallyisle://smartbill?text=瑞幸咖啡18.50元微信&mode=draft',
  ),
  UrlSchemeTemplate(
    title: '粘贴剪贴板识账（打开核对）',
    description: '点击后打开帐屿核对面板并读取一次剪贴板（仅在你主动触发时读取）。',
    tallyIsleUri: 'tallyisle://smartbill?clipboard=1&mode=confirm',
  ),
  UrlSchemeTemplate(
    title: '打开待确认账单',
    description: '直达自动记账待确认账单列表。',
    tallyIsleUri: 'tallyisle://drafts',
  ),
  UrlSchemeTemplate(
    title: '打开识图记账',
    description: '直达账单图片 / 文本识别页。',
    tallyIsleUri: 'tallyisle://ocr',
  ),
];

/// Parses a decimal money string into 2-decimal `Money` using `BigInt` (`HALF_UP`),
/// never touching `double` (`ADR-011`).
Money parseUrlMoney(
  String raw, {
  required String fieldLabel,
  bool allowZero = false,
  String currency = 'CNY',
}) {
  var cleaned = raw.trim();
  if (cleaned.startsWith('¥') || cleaned.startsWith('￥')) {
    cleaned = cleaned.substring(1).trim();
  } else if (cleaned.toUpperCase().startsWith('CNY') ||
      cleaned.toUpperCase().startsWith('RMB')) {
    cleaned = cleaned.substring(3).trim();
  }
  if (cleaned.endsWith('元')) {
    cleaned = cleaned.substring(0, cleaned.length - 1).trim();
  }
  cleaned = cleaned.replaceAll(',', '');
  if (cleaned.startsWith('+')) {
    cleaned = cleaned.substring(1).trim();
  }
  if (cleaned.isEmpty) {
    throw Failure(FailureCode.validation, '$fieldLabel不能为空');
  }
  if (cleaned.startsWith('.')) {
    cleaned = '0$cleaned';
  }
  if (cleaned.endsWith('.') && cleaned.length > 1) {
    cleaned = cleaned.substring(0, cleaned.length - 1);
  }
  final DecimalValue decimal;
  try {
    decimal = DecimalValue.parse(cleaned);
  } on Failure {
    throw Failure(FailureCode.validation, '$fieldLabel格式无效：$raw');
  }
  final minor = decimal.unitsAt(
    Money.ledgerScale,
    rounding: RoundingMode.halfUp,
  );
  if (minor.isNegative || (!allowZero && minor == BigInt.zero)) {
    throw Failure(
      FailureCode.validation,
      allowZero ? '$fieldLabel不能为负数' : '$fieldLabel须大于 0',
    );
  }
  if (minor > maxUrlSchemeAmountMinor) {
    throw Failure(FailureCode.validation, '$fieldLabel不能超过 88888888888.00');
  }
  return Money.minor(minor, currency);
}

/// Parses `type` parameter (numeric code or Chinese/English alias).
int parseUrlRecordType(String? raw) {
  final v = raw?.trim();
  if (v == null || v.isEmpty) return RecordType.expense;
  switch (v.toLowerCase()) {
    case '0':
    case '支出':
    case 'expense':
    case 'out':
      return RecordType.expense;
    case '1':
    case '收入':
    case 'income':
    case 'in':
      return RecordType.income;
    case '2':
    case '转账':
    case 'transfer':
      return RecordType.transfer;
    case '3':
    case '报销':
    case 'reimbursable':
    case 'reimburse':
      return RecordType.reimbursable;
    case '9':
    case '预收':
    case 'advance_income':
    case 'advanceincome':
      return RecordType.advanceIncome;
    case '16':
    case '预支':
    case 'advance_expense':
    case 'advanceexpense':
      return RecordType.advanceExpense;
    default:
      throw Failure(FailureCode.validation, '不支持的账单类型：$v');
  }
}

/// Parses flexible URL `datetime` parameter into local epoch milliseconds.
int? parseUrlDateTimeMs(String? raw) {
  final text = raw?.trim();
  if (text == null || text.isEmpty) return null;

  if (RegExp(r'^\d{13}$').hasMatch(text)) {
    return int.parse(text);
  }
  if (RegExp(r'^\d{10}$').hasMatch(text)) {
    return int.parse(text) * 1000;
  }

  final compact14 = RegExp(
    r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})$',
  ).firstMatch(text);
  if (compact14 != null) {
    return _validatedLocalDateTime(
      int.parse(compact14.group(1)!),
      int.parse(compact14.group(2)!),
      int.parse(compact14.group(3)!),
      int.parse(compact14.group(4)!),
      int.parse(compact14.group(5)!),
      int.parse(compact14.group(6)!),
      text,
    );
  }

  final compact12 = RegExp(
    r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})$',
  ).firstMatch(text);
  if (compact12 != null) {
    return _validatedLocalDateTime(
      int.parse(compact12.group(1)!),
      int.parse(compact12.group(2)!),
      int.parse(compact12.group(3)!),
      int.parse(compact12.group(4)!),
      int.parse(compact12.group(5)!),
      0,
      text,
    );
  }

  final compact8 = RegExp(r'^(\d{4})(\d{2})(\d{2})$').firstMatch(text);
  if (compact8 != null) {
    return _validatedLocalDateTime(
      int.parse(compact8.group(1)!),
      int.parse(compact8.group(2)!),
      int.parse(compact8.group(3)!),
      12,
      0,
      0,
      text,
    );
  }

  final standard = RegExp(
    r'^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})(?:[ T](\d{1,2}):(\d{1,2})(?::(\d{1,2}))?)?$',
  ).firstMatch(text);
  if (standard != null) {
    return _validatedLocalDateTime(
      int.parse(standard.group(1)!),
      int.parse(standard.group(2)!),
      int.parse(standard.group(3)!),
      standard.group(4) == null ? 12 : int.parse(standard.group(4)!),
      standard.group(5) == null ? 0 : int.parse(standard.group(5)!),
      standard.group(6) == null ? 0 : int.parse(standard.group(6)!),
      text,
    );
  }

  final iso = DateTime.tryParse(text);
  if (iso != null) {
    return iso.millisecondsSinceEpoch;
  }

  throw Failure(FailureCode.validation, '日期时间格式无效：$text');
}

int _validatedLocalDateTime(
  int year,
  int month,
  int day,
  int hour,
  int minute,
  int second,
  String raw,
) {
  if (year < 1970 ||
      year > 2100 ||
      month < 1 ||
      month > 12 ||
      day < 1 ||
      day > 31 ||
      hour < 0 ||
      hour > 23 ||
      minute < 0 ||
      minute > 59 ||
      second < 0 ||
      second > 59) {
    throw Failure(FailureCode.validation, '日期时间超出有效范围：$raw');
  }
  final dt = DateTime(year, month, day, hour, minute, second);
  if (dt.year != year || dt.month != month || dt.day != day) {
    throw Failure(FailureCode.validation, '不存在的日历日期：$raw');
  }
  return dt.millisecondsSinceEpoch;
}

bool _parseBoolFlag(String? raw) {
  if (raw == null) return false;
  final v = raw.trim().toLowerCase();
  return v == '1' || v == 'true' || v == 'yes';
}

String? _firstNonBlank(Map<String, String> q, List<String> keys) {
  for (final k in keys) {
    final v = q[k]?.trim();
    if (v != null && v.isNotEmpty) return v;
  }
  return null;
}

final RegExp _reminderAssetRoutePattern = RegExp(r'^/assets/([1-9]\d{0,17})$');
final RegExp _reminderDebtRoutePattern = RegExp(r'^/debts/([1-9]\d{0,17})$');
final RegExp _reminderDepositRoutePattern = RegExp(
  r'^/deposits\?assetId=([1-9]\d{0,17})$',
);
final RegExp _externalAutoBillDraftRoutePattern = RegExp(
  r'^/automation/auto-bill\?draftId=([1-9]\d{0,17})$',
);
final RegExp _externalAutoBillCaptureRoutePattern = RegExp(
  r'^/automation/auto-bill\?captureId=([A-Za-z0-9._:%-]{1,128})$',
);
final RegExp _externalRecordRoutePattern = RegExp(
  r'^/record/([A-Za-z0-9_-]{1,128})(/edit)?$',
);

const Set<String> _exactExternalLaunchRoutes = <String>{
  '/',
  '/calendar',
  '/record/new',
  '/reminders',
  '/periodic',
  autoBillHubRoute,
  autoBillDraftsRoute,
  smartBillConfirmRoute,
  ocrBillRoute,
};

/// Validates an internal target route carried by `tallyisle://reminder-open?route=...`.
///
/// Only the six reminder-owned navigation routes are permitted:
/// `/record/new`, `/reminders`, `/periodic`, `/assets/<positiveInt>`,
/// `/deposits?assetId=<positiveInt>`, and `/debts/<positiveInt>`.
String validateReminderOpenRoute(String? rawRoute) {
  final route = rawRoute?.trim() ?? '';
  if (route == '/record/new' || route == '/reminders' || route == '/periodic') {
    return route;
  }
  for (final pattern in <RegExp>[
    _reminderAssetRoutePattern,
    _reminderDebtRoutePattern,
    _reminderDepositRoutePattern,
  ]) {
    final match = pattern.firstMatch(route);
    if (match != null) {
      final id = int.tryParse(match.group(1)!);
      if (id != null && id > 0) {
        return route;
      }
    }
  }
  throw Failure(FailureCode.validation, '不支持的提醒跳转路由：$route');
}

/// Validates and returns a sanitized internal target route delivered via
/// native `EXTRA_LAUNCH_ROUTE` / `launch_route` (`com.tallyisle/reminders`),
/// or `null` when [rawRoute] is outside the controlled notification/widget
/// route whitelist (`P2-6` defense-in-depth).
String? sanitizeExternalLaunchRoute(String? rawRoute) {
  final route = rawRoute?.trim();
  if (route == null || route.isEmpty || route.length > 256) {
    return null;
  }
  if (!route.startsWith('/') || route.startsWith('//')) {
    return null;
  }
  for (var i = 0; i < route.length; i++) {
    final code = route.codeUnitAt(i);
    if (code <= 0x20 || code == 0x7F) {
      return null;
    }
  }
  if (_exactExternalLaunchRoutes.contains(route)) {
    return route;
  }
  for (final pattern in <RegExp>[
    _reminderAssetRoutePattern,
    _reminderDebtRoutePattern,
    _reminderDepositRoutePattern,
    _externalAutoBillDraftRoutePattern,
  ]) {
    final match = pattern.firstMatch(route);
    if (match != null) {
      final id = int.tryParse(match.group(1)!);
      if (id != null && id > 0) {
        return route;
      }
    }
  }
  if (_externalAutoBillCaptureRoutePattern.hasMatch(route)) {
    return route;
  }
  final recMatch = _externalRecordRoutePattern.firstMatch(route);
  if (recMatch != null && recMatch.group(1) != 'new') {
    return route;
  }
  return null;
}

/// Parses and validates a `tallyisle://` URI (`docs/modules/url-scheme-widgets.md` R1..R3).
ParsedUrlSchemeCommand parseUrlScheme(String rawUri) {
  final trimmed = rawUri.trim();
  if (trimmed.isEmpty) {
    throw const Failure(FailureCode.validation, 'URL 链接不能为空');
  }
  final Uri uri;
  try {
    uri = Uri.parse(trimmed);
  } on FormatException {
    throw Failure(FailureCode.validation, 'URL 链接格式无效：$trimmed');
  }

  final scheme = uri.scheme.toLowerCase();
  if (!supportedUrlSchemes.contains(scheme)) {
    throw Failure(
      FailureCode.validation,
      '不支持的协议头：${uri.scheme.isEmpty ? trimmed : uri.scheme}（仅支持 tallyisle://）',
    );
  }

  var actionToken = uri.host.trim().toLowerCase();
  if (actionToken.isEmpty && uri.pathSegments.isNotEmpty) {
    actionToken = uri.pathSegments.first.trim().toLowerCase();
  }
  if (actionToken.isEmpty) {
    throw const Failure(FailureCode.validation, 'URL 链接缺少动作名称');
  }

  final q = <String, String>{
    for (final entry in uri.queryParameters.entries)
      entry.key.toLowerCase(): entry.value,
  };

  switch (actionToken) {
    case 'reminder':
      return ParsedUrlSchemeCommand(
        rawUri: trimmed,
        scheme: scheme,
        action: UrlSchemeAction.internalReminder,
      );
    case 'reminder-open':
      final route = q.containsKey('route')
          ? validateReminderOpenRoute(q['route'])
          : '/record/new';
      return ParsedUrlSchemeCommand(
        rawUri: trimmed,
        scheme: scheme,
        action: route == '/record/new'
            ? UrlSchemeAction.newBill
            : UrlSchemeAction.internalReminder,
        targetRoute: route,
      );
    case 'home':
    case 'main':
      return ParsedUrlSchemeCommand(
        rawUri: trimmed,
        scheme: scheme,
        action: UrlSchemeAction.home,
        targetRoute: '/',
      );
    case 'calendar':
      return ParsedUrlSchemeCommand(
        rawUri: trimmed,
        scheme: scheme,
        action: UrlSchemeAction.calendar,
        targetRoute: '/calendar',
      );
    case 'stat':
    case 'stats':
      final yearStr = _firstNonBlank(q, const ['year']);
      final monthStr = _firstNonBlank(q, const ['month']);
      final bookRef = _firstNonBlank(q, const ['book', 'bookid']);
      int? year;
      int? month;
      if (yearStr != null) {
        year = int.tryParse(yearStr);
        if (year == null || year < 1970 || year > 2100) {
          throw Failure(FailureCode.validation, '年份参数无效：$yearStr');
        }
      }
      if (monthStr != null) {
        month = int.tryParse(monthStr);
        if (month == null || month < 1 || month > 12) {
          throw Failure(FailureCode.validation, '月份参数无效：$monthStr');
        }
      }
      final String route;
      if (year != null && month == null) {
        final bookId = int.tryParse(bookRef ?? '');
        final query = <String, String>{
          'year': '$year',
          if (bookId != null) 'bookId': '$bookId',
        };
        route = Uri(path: '/stats/annual', queryParameters: query).toString();
      } else if (year != null && month != null) {
        route = Uri(
          path: '/stats',
          queryParameters: {'year': '$year', 'month': '$month'},
        ).toString();
      } else {
        route = '/stats';
      }
      return ParsedUrlSchemeCommand(
        rawUri: trimmed,
        scheme: scheme,
        action: UrlSchemeAction.stat,
        targetRoute: route,
        year: year,
        month: month,
        bookRef: bookRef,
      );
    case 'smartbill':
    case 'smart-bill':
    case 'smart':
      return _buildSmartBill(rawUri: trimmed, scheme: scheme, q: q);
    case 'drafts':
    case 'draft':
      return ParsedUrlSchemeCommand(
        rawUri: trimmed,
        scheme: scheme,
        action: UrlSchemeAction.drafts,
        targetRoute: autoBillDraftsRoute,
      );
    case 'ocr':
      return ParsedUrlSchemeCommand(
        rawUri: trimmed,
        scheme: scheme,
        action: UrlSchemeAction.ocr,
        targetRoute: ocrBillRoute,
      );
    case 'newbill':
      return _buildNewBillNavigation(
        rawUri: trimmed,
        scheme: scheme,
        q: q,
        action: UrlSchemeAction.newBill,
      );
    case 'addbill':
      if (_parseBoolFlag(_firstNonBlank(q, const ['showsheet']))) {
        return _buildNewBillNavigation(
          rawUri: trimmed,
          scheme: scheme,
          q: q,
          action: UrlSchemeAction.addBill,
        );
      }
      final type = parseUrlRecordType(_firstNonBlank(q, const ['type']));
      final moneyRaw = _firstNonBlank(q, const ['money', 'amount']);
      if (moneyRaw == null) {
        throw const Failure(FailureCode.validation, 'addbill 缺少金额参数 money');
      }
      final money = parseUrlMoney(moneyRaw, fieldLabel: '金额');

      final discountRaw = _firstNonBlank(q, const ['discount']);
      Money? discount;
      if (discountRaw != null) {
        discount = parseUrlMoney(
          discountRaw,
          fieldLabel: '优惠金额',
          allowZero: true,
        );
        if (!discount.isZero &&
            type != RecordType.expense &&
            type != RecordType.income &&
            type != RecordType.transfer) {
          throw const Failure(FailureCode.validation, '仅支出、收入或转账账单支持设置优惠金额');
        }
        if (discount.units > money.units) {
          throw const Failure(FailureCode.validation, '优惠金额不能大于账单金额');
        }
        if (discount.isZero) discount = null;
      }

      final feeRaw = _firstNonBlank(q, const ['fee']);
      Money? fee;
      if (feeRaw != null) {
        fee = parseUrlMoney(feeRaw, fieldLabel: '手续费', allowZero: true);
        if (!fee.isZero && type != RecordType.transfer) {
          throw const Failure(FailureCode.validation, '仅转账账单支持设置手续费');
        }
        if (fee.isZero) fee = null;
      }

      final asset1Ref = _firstNonBlank(q, const [
        'asset1',
        'asset',
        'from',
        'assetid',
        'fromasset',
      ]);
      final asset2Ref = _firstNonBlank(q, const [
        'asset2',
        'to',
        'toasset',
        'toassetid',
      ]);
      if (type == RecordType.transfer) {
        if (asset1Ref == null || asset2Ref == null) {
          throw const Failure(
            FailureCode.validation,
            '转账 addbill 必须同时提供转出账户（asset1）与转入账户（asset2）',
          );
        }
      }

      final remark = (_firstNonBlank(q, const ['remark', 'note']) ?? '').trim();
      if (remark.length > 2000) {
        throw const Failure(FailureCode.validation, '备注长度不能超过 2000 字');
      }

      final recordTimeMs = parseUrlDateTimeMs(
        _firstNonBlank(q, const ['datetime', 'time', 'date']),
      );

      final tagsRaw = _firstNonBlank(q, const ['tags', 'tag']);
      final tagRefs = tagsRaw == null
          ? const <String>[]
          : tagsRaw
                .split(RegExp(r'[,，]'))
                .map((s) => s.trim())
                .where((s) => s.isNotEmpty)
                .toList(growable: false);

      final bookRef = _firstNonBlank(q, const ['book', 'bookid']);
      final categoryRef = _firstNonBlank(q, const [
        'category',
        'cat',
        'categoryid',
      ]);

      final explicitSourceCurrency =
          normalizeCurrency(
            _firstNonBlank(q, const [
              'currency',
              'curr',
              'sc',
              'sourcecurrency',
            ]),
          ) ??
          detectExplicitPaymentCurrency(moneyRaw);

      return ParsedUrlSchemeCommand(
        rawUri: trimmed,
        scheme: scheme,
        action: UrlSchemeAction.addBill,
        bookRef: bookRef,
        addBill: UrlAddBillParams(
          type: type,
          money: money,
          discount: discount,
          fee: fee,
          feeFromTarget: _parseBoolFlag(
            _firstNonBlank(q, const ['feefromtarget']),
          ),
          sourceCurrency: explicitSourceCurrency,
          bookRef: bookRef,
          categoryRef: categoryRef,
          asset1Ref: asset1Ref,
          asset2Ref: asset2Ref,
          remark: remark,
          recordTimeMs: recordTimeMs,
          excludeBudget: _parseBoolFlag(
            _firstNonBlank(q, const ['exbudget', 'excludebudget']),
          ),
          excludeExIn: _parseBoolFlag(
            _firstNonBlank(q, const ['exstat', 'excludeexin']),
          ),
          tagRefs: tagRefs,
        ),
      );
    default:
      throw Failure(FailureCode.validation, '不支持的 URL 动作：$actionToken');
  }
}

ParsedUrlSchemeCommand _buildSmartBill({
  required String rawUri,
  required String scheme,
  required Map<String, String> q,
}) {
  final text = _firstNonBlank(q, const ['text', 'content', 't'])?.trim();
  final clipboard = _parseBoolFlag(_firstNonBlank(q, const ['clipboard']));
  if ((text == null || text.isEmpty) && !clipboard) {
    throw const Failure(
      FailureCode.validation,
      'smartbill 需要 text 参数，或使用 clipboard=1 主动读取剪贴板',
    );
  }
  if (text != null && text.length > maxSmartBillTextLength) {
    throw const Failure(FailureCode.validation, '识别文本过长（最多 5000 字）');
  }
  final modeRaw = _firstNonBlank(q, const ['mode']);
  final mode = modeRaw == null
      ? SmartBillUrlMode.auto
      : SmartBillUrlMode.fromWireKey(modeRaw);
  if (mode == null) {
    throw Failure(FailureCode.validation, '不支持的 smartbill 模式：$modeRaw');
  }
  final app = _firstNonBlank(q, const ['app', 'source']);
  final params = UrlSmartBillParams(
    text: text,
    readClipboard: clipboard,
    mode: mode,
    sourceApp: app,
  );
  String? route;
  if (params.effectiveMode == SmartBillUrlMode.confirm) {
    route = Uri(
      path: smartBillConfirmRoute,
      queryParameters: {
        'text': ?text,
        if (clipboard) 'clipboard': '1',
        'app': ?app,
      },
    ).toString();
  }
  return ParsedUrlSchemeCommand(
    rawUri: rawUri,
    scheme: scheme,
    action: UrlSchemeAction.smartBill,
    targetRoute: route,
    smartBill: params,
  );
}

ParsedUrlSchemeCommand _buildNewBillNavigation({
  required String rawUri,
  required String scheme,
  required Map<String, String> q,
  required UrlSchemeAction action,
}) {
  final routeParams = <String, String>{};
  final typeRaw = _firstNonBlank(q, const ['type']);
  int? resolvedType;
  if (typeRaw != null) {
    resolvedType = parseUrlRecordType(typeRaw);
    routeParams['type'] = '$resolvedType';
  }
  final moneyRaw = _firstNonBlank(q, const ['money', 'amount']);
  Money? parsedMoney;
  if (moneyRaw != null) {
    parsedMoney = parseUrlMoney(moneyRaw, fieldLabel: '金额', allowZero: true);
    routeParams['amount'] = parsedMoney.decimal;
  }
  final explicitSc =
      normalizeCurrency(
        _firstNonBlank(q, const ['currency', 'curr', 'sc', 'sourcecurrency']),
      ) ??
      detectExplicitPaymentCurrency(moneyRaw);
  if (explicitSc != null) {
    routeParams['sc'] = explicitSc;
  }
  final discountRaw = _firstNonBlank(q, const ['discount']);
  if (discountRaw != null) {
    final parsedDiscount = parseUrlMoney(
      discountRaw,
      fieldLabel: '优惠金额',
      allowZero: true,
    );
    if (!parsedDiscount.isZero &&
        resolvedType != null &&
        resolvedType != RecordType.expense &&
        resolvedType != RecordType.income &&
        resolvedType != RecordType.transfer) {
      throw const Failure(FailureCode.validation, '仅支出、收入或转账账单支持设置优惠金额');
    }
    if (parsedMoney != null && parsedDiscount.units > parsedMoney.units) {
      throw const Failure(FailureCode.validation, '优惠金额不能大于账单金额');
    }
    if (!parsedDiscount.isZero) {
      routeParams['discount'] = parsedDiscount.decimal;
    }
  }
  final feeRaw = _firstNonBlank(q, const ['fee']);
  if (feeRaw != null) {
    final parsedFee = parseUrlMoney(feeRaw, fieldLabel: '手续费', allowZero: true);
    if (!parsedFee.isZero &&
        resolvedType != null &&
        resolvedType != RecordType.transfer) {
      throw const Failure(FailureCode.validation, '仅转账账单支持设置手续费');
    }
    if (!parsedFee.isZero) {
      routeParams['fee'] = parsedFee.decimal;
    }
  }
  if (_parseBoolFlag(_firstNonBlank(q, const ['feefromtarget']))) {
    routeParams['feefromtarget'] = '1';
  }
  final categoryRef = _firstNonBlank(q, const [
    'category',
    'cat',
    'categoryid',
  ]);
  if (categoryRef != null) {
    if (int.tryParse(categoryRef) != null) {
      routeParams['cat'] = categoryRef;
    } else {
      routeParams['category'] = categoryRef;
    }
  }
  final asset1 = _firstNonBlank(q, const [
    'asset1',
    'asset',
    'from',
    'assetid',
    'fromasset',
  ]);
  final asset2 = _firstNonBlank(q, const [
    'asset2',
    'to',
    'toasset',
    'toassetid',
  ]);
  if (asset1 != null) {
    if (resolvedType == RecordType.transfer) {
      routeParams['from'] = asset1;
    } else {
      routeParams['asset'] = asset1;
    }
  }
  if (asset2 != null) {
    routeParams['to'] = asset2;
  }
  final remark = _firstNonBlank(q, const ['remark', 'note']);
  if (remark != null) {
    routeParams['remark'] = remark;
  }
  final dtMs = parseUrlDateTimeMs(
    _firstNonBlank(q, const ['datetime', 'time', 'date']),
  );
  if (dtMs != null) {
    routeParams['time'] = '$dtMs';
  }
  final tagsRaw = _firstNonBlank(q, const ['tags', 'tag']);
  if (tagsRaw != null) {
    final cleanedTags = tagsRaw
        .split(RegExp(r'[,，]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .join(',');
    if (cleanedTags.isNotEmpty) {
      routeParams['tags'] = cleanedTags;
    }
  }
  if (_parseBoolFlag(_firstNonBlank(q, const ['exbudget', 'excludebudget']))) {
    routeParams['exbudget'] = '1';
  }
  if (_parseBoolFlag(_firstNonBlank(q, const ['exstat', 'excludeexin']))) {
    routeParams['exstat'] = '1';
  }
  final route = routeParams.isEmpty
      ? '/record/new'
      : Uri(path: '/record/new', queryParameters: routeParams).toString();
  return ParsedUrlSchemeCommand(
    rawUri: rawUri,
    scheme: scheme,
    action: action,
    targetRoute: route,
    bookRef: _firstNonBlank(q, const ['book', 'bookid']),
  );
}

/// Returns the target `GoRouter` route when [rawUri] is a valid `tallyisle://`
/// command that neither mutates SQLite nor depends on post-sync books,
/// categories, assets, tags, or exchange rates (`A-10`).
///
/// Returns `null` when [rawUri] is invalid, writes directly (`addbill`),
/// ingests smart text (`smartbill` in `auto`/`draft` mode), switches or
/// resolves `bookRef`, or requires post-sync catalog/FX resolution on
/// `/record/new`.
String? tryResolvePureUiUrlSchemeRoute(String rawUri) {
  final ParsedUrlSchemeCommand parsed;
  try {
    parsed = parseUrlScheme(rawUri);
  } on Object {
    return null;
  }
  if (parsed.writesDirectly || parsed.bookRef != null) {
    return null;
  }
  final smart = parsed.smartBill;
  if (smart != null) {
    if (smart.effectiveMode == SmartBillUrlMode.confirm ||
        smart.text == null ||
        smart.text!.isEmpty) {
      return parsed.targetRoute;
    }
    return null;
  }
  final route = parsed.targetRoute;
  if (route == null || route.isEmpty) {
    return null;
  }
  if (route.startsWith('/record/new')) {
    final q = Uri.parse(route).queryParameters;
    if (q.containsKey('category') ||
        q.containsKey('tags') ||
        q.containsKey('sc')) {
      return null;
    }
    for (final key in const ['asset', 'from', 'to']) {
      final v = q[key];
      if (v != null && int.tryParse(v.trim()) == null) {
        return null;
      }
    }
  }
  return route;
}
