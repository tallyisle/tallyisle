import 'dart:convert';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../model/codes.dart';

/// User-selectable payment capture & parsing strictness (`F-020`).
enum AutoBillCaptureStrictness {
  /// Only recognizes notifications with explicit transaction actions and blocks
  /// promos, unpaid states, verification codes, periodic summaries, and bill reminders.
  strict(
    'strict',
    '严格防扰',
    '仅识别有明确成交动作的动账消息，拦截优惠抽奖、借贷广告、出账及周期汇总提醒；措辞非标的冷门通知可能跳过',
  ),

  /// Blocks verification codes, unpaid states, marketing/lottery/loan promos,
  /// periodic summary digests, and unpaid bill reminders while allowing `¥`/`元`
  /// amounts accompanied by transaction or account context cues.
  balanced('balanced', '标准均衡', '过滤优惠抽奖、满减领券、借贷广告、未成交及周期经营汇总，兼容带交易或账户线索的金额通知'),

  /// Captures nearly any notification containing an amount except verification codes.
  relaxed('relaxed', '宽松防漏', '除验证码外尽可能收入所有含金额通知，不易遗漏非标渠道消息，但促销活动或广告可能混入待确认账单');

  const AutoBillCaptureStrictness(
    this.wireKey,
    this.label,
    this.impactDescription,
  );

  final String wireKey;
  final String label;
  final String impactDescription;

  static AutoBillCaptureStrictness fromWireKey(Object? raw) {
    final key = raw?.toString().trim().toLowerCase();
    for (final mode in AutoBillCaptureStrictness.values) {
      if (mode.wireKey == key) return mode;
    }
    return AutoBillCaptureStrictness.strict;
  }
}

/// Reserved `auto_map.key` sentinel for draft inbox rows (`F-020`).
const String autoMapDraftKey = 'KEY_DRAFT';

/// Reserved `auto_map.key` sentinel for cloud accessibility node config (`F-020`).
const String autoMapConfigKey = 'KEY_CONFIG';

/// Returns true when [key] represents a user mapping rule row in `auto_map`.
bool isAutoMapRuleKey(String key) {
  final normalized = key.trim().toUpperCase();
  return normalized.isNotEmpty &&
      normalized != autoMapDraftKey &&
      normalized != autoMapConfigKey;
}

/// Validates and trims a user-defined `auto_map` rule keyword (`F-020` R2).
String validateAutoMapRuleKey(String rawKey) {
  final trimmed = rawKey.trim();
  if (trimmed.isEmpty || trimmed.length > 100) {
    throw const Failure(FailureCode.validation, '匹配关键词须为 1–100 字');
  }
  final upper = trimmed.toUpperCase();
  if (upper == autoMapDraftKey || upper == autoMapConfigKey) {
    throw const Failure(FailureCode.validation, '该关键词为系统保留标识，请更换关键词');
  }
  return trimmed;
}

int? _normalizeOptionalId(Object? value) {
  if (value == null) return null;
  final int? parsed = switch (value) {
    final int v => v,
    final String s => int.tryParse(s.trim()),
    _ => null,
  };
  if (parsed == null || parsed <= 0) return null;
  return parsed;
}

int? _normalizeRecordType(Object? value) {
  if (value == null) return null;
  final int? parsed = switch (value) {
    final int v => v,
    final String s => int.tryParse(s.trim()),
    _ => null,
  };
  if (parsed == null) return null;
  if (parsed == RecordType.expense ||
      parsed == RecordType.income ||
      parsed == RecordType.transfer) {
    return parsed;
  }
  return null;
}

/// Parses an integer minor-unit field or legacy decimal yuan JSON field into `Money`
/// using pure string / `BigInt` math (`ADR-011`, zero `double` arithmetic).
Money? _parseDraftMoney({
  required Object? minorField,
  required Object? legacyYuanField,
  String currency = 'CNY',
}) {
  if (minorField != null) {
    final text = minorField.toString().trim();
    if (text.isNotEmpty) {
      final parsed = BigInt.tryParse(text);
      if (parsed == null) {
        throw const Failure(FailureCode.corruptData, '待确认账单金额数据损坏');
      }
      return Money.minor(parsed.abs(), currency);
    }
  }
  if (legacyYuanField != null) {
    final rawText = legacyYuanField.toString().trim();
    if (rawText.isEmpty) return null;
    final minor = _decimalOrScientificToMinor(rawText);
    return Money.minor(minor.abs(), currency);
  }
  return null;
}

BigInt _decimalOrScientificToMinor(String rawText) {
  var text = rawText.trim().replaceAll(',', '');
  if (text.startsWith('+')) text = text.substring(1).trim();
  final expMatch = RegExp(
    r'^(-?)(\d+)(?:\.(\d+))?[eE]([+-]?\d+)$',
  ).firstMatch(text);
  if (expMatch != null) {
    final neg = expMatch.group(1) == '-';
    final intPart = expMatch.group(2)!;
    final fracPart = expMatch.group(3) ?? '';
    final exp = int.parse(expMatch.group(4)!);
    final coeff =
        BigInt.parse('$intPart$fracPart') *
        (neg ? BigInt.from(-1) : BigInt.one);
    final netScale = fracPart.length - exp;
    if (netScale <= 0) {
      final shift = -netScale + Money.ledgerScale;
      if (shift > 30) {
        throw const Failure(FailureCode.validation, '金额超出可存储范围');
      }
      return coeff * powerOfTen(shift);
    }
    return DecimalValue(
      coeff,
      netScale,
    ).unitsAt(Money.ledgerScale, rounding: RoundingMode.halfUp);
  }
  return DecimalValue.parse(
    text,
  ).unitsAt(Money.ledgerScale, rounding: RoundingMode.halfUp);
}

/// Typed representation of `auto_map.map_info` JSON (`F-020`).
///
/// Preserves original Room/Gson keys `mapAssetId` and `mapCategoryId` so `.penny`
/// imported rows round-trip seamlessly.
final class AutoMapInfo {
  AutoMapInfo({
    this.mapAssetId,
    this.mapCategoryId,
    this.bookId,
    this.recordType,
    this.toAssetId,
    this.remark,
    this.allowAutoConfirm = true,
    Map<String, Object?>? raw,
  }) : raw = {...?raw};

  final int? mapAssetId;
  final int? mapCategoryId;
  final int? bookId;
  final int? recordType;
  final int? toAssetId;
  final String? remark;

  /// Per-rule switch “允许熟店自动入账” (JSON key `allowAutoConfirm`, default
  /// `true` for backward compatibility with `.penny` / older rows).
  final bool allowAutoConfirm;
  final Map<String, Object?> raw;

  /// Returns a copy with the given fields replaced (unknown keys preserved).
  AutoMapInfo copyWith({
    int? mapAssetId,
    int? mapCategoryId,
    int? bookId,
    int? recordType,
    int? toAssetId,
    String? remark,
    bool? allowAutoConfirm,
  }) => AutoMapInfo(
    mapAssetId: mapAssetId ?? this.mapAssetId,
    mapCategoryId: mapCategoryId ?? this.mapCategoryId,
    bookId: bookId ?? this.bookId,
    recordType: recordType ?? this.recordType,
    toAssetId: toAssetId ?? this.toAssetId,
    remark: remark ?? this.remark,
    allowAutoConfirm: allowAutoConfirm ?? this.allowAutoConfirm,
    raw: raw,
  );

  bool get hasAnyMapping =>
      mapAssetId != null ||
      mapCategoryId != null ||
      toAssetId != null ||
      bookId != null ||
      recordType != null ||
      (remark != null && remark!.trim().isNotEmpty);

  factory AutoMapInfo.parse(String? jsonText) {
    if (jsonText == null || jsonText.trim().isEmpty) {
      return AutoMapInfo();
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(jsonText);
    } on FormatException {
      return AutoMapInfo();
    }
    if (decoded is! Map) return AutoMapInfo();
    final map = <String, Object?>{
      for (final e in decoded.entries) '${e.key}': e.value,
    };
    final remarkVal = map['remark'];
    return AutoMapInfo(
      mapAssetId: _normalizeOptionalId(map['mapAssetId'] ?? map['assetId']),
      mapCategoryId: _normalizeOptionalId(
        map['mapCategoryId'] ?? map['categoryId'],
      ),
      bookId: _normalizeOptionalId(map['bookId']),
      recordType: _normalizeRecordType(map['recordType'] ?? map['type']),
      toAssetId: _normalizeOptionalId(map['toAssetId'] ?? map['mapAssetId2']),
      remark: remarkVal is String && remarkVal.trim().isNotEmpty
          ? remarkVal.trim()
          : null,
      allowAutoConfirm: _parseAllowFlag(map['allowAutoConfirm']),
      raw: map,
    );
  }

  static bool _parseAllowFlag(Object? v) {
    if (v is bool) return v;
    if (v is int) return v != 0;
    if (v is String) {
      final s = v.trim().toLowerCase();
      if (s == 'false' || s == '0' || s == 'no') return false;
    }
    return true;
  }

  String encode() {
    final out = <String, Object?>{...raw};
    out
      ..remove('assetId')
      ..remove('categoryId')
      ..remove('type')
      ..remove('mapAssetId2');
    if (mapAssetId != null) {
      out['mapAssetId'] = mapAssetId;
    } else {
      out.remove('mapAssetId');
    }
    if (mapCategoryId != null) {
      out['mapCategoryId'] = mapCategoryId;
    } else {
      out.remove('mapCategoryId');
    }
    if (bookId != null) {
      out['bookId'] = bookId;
    } else {
      out.remove('bookId');
    }
    if (recordType != null) {
      out['recordType'] = recordType;
    } else {
      out.remove('recordType');
    }
    if (toAssetId != null) {
      out['toAssetId'] = toAssetId;
    } else {
      out.remove('toAssetId');
    }
    if (remark != null && remark!.trim().isNotEmpty) {
      out['remark'] = remark!.trim();
    } else {
      out.remove('remark');
    }
    out['allowAutoConfirm'] = allowAutoConfirm;
    return jsonEncode(out);
  }
}

/// Domain entity for a keyword mapping rule stored in `auto_map`.
final class AutoMapRule {
  const AutoMapRule({required this.id, required this.key, required this.info});

  final int id;
  final String key;
  final AutoMapInfo info;
}

/// Combined mapping result resolved across all matching [AutoMapRule]s.
final class AutoMapMatchResult {
  const AutoMapMatchResult({
    this.matchedRules = const [],
    this.assetId,
    this.toAssetId,
    this.categoryId,
    this.bookId,
    this.recordType,
    this.remark,
    this.categoryRule,
    this.assetRule,
    this.toAssetRule,
  });

  final List<AutoMapRule> matchedRules;
  final int? assetId;
  final int? toAssetId;
  final int? categoryId;
  final int? bookId;
  final int? recordType;
  final String? remark;

  /// The highest-priority rule that supplied [categoryId].
  final AutoMapRule? categoryRule;

  /// The highest-priority rule that supplied [assetId].
  final AutoMapRule? assetRule;

  /// The highest-priority rule that supplied [toAssetId].
  final AutoMapRule? toAssetRule;

  bool get isMatched => matchedRules.isNotEmpty;

  /// Pure gate for “熟店自动入账” (decision 9). Returns `true` only when ALL hold:
  /// - [globalAutoConfirmEnabled] (`AutoBillSettings.autoConfirmMatchedRules`);
  /// - [resolvedRecordType] is expense / income / transfer;
  /// - every contributing rule (category / account rules) has
  ///   `allowAutoConfirm == true`;
  /// - non-transfer: an explicit rule-matched category
  ///   ([resolvedRuleCategoryId] equals the [categoryRule] mapping) AND a
  ///   resolved funding account [resolvedPrimaryAssetId];
  /// - transfer: distinct resolved from/to accounts with at least one account
  ///   supplied by a rule.
  /// Anything missing falls back to the draft inbox.
  bool canAutoConfirm({
    required bool globalAutoConfirmEnabled,
    required int resolvedRecordType,
    required int? resolvedRuleCategoryId,
    required int? resolvedPrimaryAssetId,
    required int? resolvedSecondaryAssetId,
  }) {
    if (!globalAutoConfirmEnabled || !isMatched) return false;
    bool allows(AutoMapRule? r) => r == null || r.info.allowAutoConfirm;
    if (!allows(assetRule) || !allows(toAssetRule)) return false;
    bool validId(int? id) => id != null && id > 0;
    switch (resolvedRecordType) {
      case RecordType.expense:
      case RecordType.income:
        final rule = categoryRule;
        if (rule == null || !rule.info.allowAutoConfirm) return false;
        if (!validId(resolvedRuleCategoryId) ||
            resolvedRuleCategoryId != rule.info.mapCategoryId) {
          return false;
        }
        return validId(resolvedPrimaryAssetId);
      case RecordType.transfer:
        if (assetRule == null && toAssetRule == null) return false;
        if (!allows(categoryRule)) return false;
        return validId(resolvedPrimaryAssetId) &&
            validId(resolvedSecondaryAssetId) &&
            resolvedPrimaryAssetId != resolvedSecondaryAssetId;
      default:
        return false;
    }
  }
}

/// Sorts rules longest-keyword-first (ties broken by ascending `id`) per `F-020` R2.
List<AutoMapRule> sortAutoMapRulesForMatching(Iterable<AutoMapRule> rules) {
  final list = rules.where((r) => isAutoMapRuleKey(r.key)).toList();
  list.sort((a, b) {
    final lenCmp = b.key.trim().length.compareTo(a.key.trim().length);
    if (lenCmp != 0) return lenCmp;
    return a.id.compareTo(b.id);
  });
  return list;
}

/// Matches [candidateTexts] against [rules] (case-insensitive substring match)
/// and merges non-null target IDs in priority order.
AutoMapMatchResult matchAutoMapRules(
  Iterable<AutoMapRule> rules,
  Iterable<String> candidateTexts,
) {
  final normalizedHaystacks = candidateTexts
      .map((t) => t.trim().toLowerCase())
      .where((t) => t.isNotEmpty)
      .toList(growable: false);
  if (normalizedHaystacks.isEmpty) return const AutoMapMatchResult();

  final ordered = sortAutoMapRulesForMatching(rules);
  final matched = <AutoMapRule>[];
  int? assetId;
  int? toAssetId;
  int? categoryId;
  int? bookId;
  int? recordType;
  String? remark;
  AutoMapRule? categoryRule;
  AutoMapRule? assetRule;
  AutoMapRule? toAssetRule;

  for (final rule in ordered) {
    final needle = rule.key.trim().toLowerCase();
    if (needle.isEmpty) continue;
    final hit = normalizedHaystacks.any((h) => h.contains(needle));
    if (!hit) continue;
    matched.add(rule);
    if (assetId == null && rule.info.mapAssetId != null) assetRule = rule;
    if (toAssetId == null && rule.info.toAssetId != null) toAssetRule = rule;
    if (categoryId == null && rule.info.mapCategoryId != null) {
      categoryRule = rule;
    }
    assetId ??= rule.info.mapAssetId;
    toAssetId ??= rule.info.toAssetId;
    categoryId ??= rule.info.mapCategoryId;
    bookId ??= rule.info.bookId;
    recordType ??= rule.info.recordType;
    remark ??= rule.info.remark;
  }

  return AutoMapMatchResult(
    matchedRules: matched,
    assetId: assetId,
    toAssetId: toAssetId,
    categoryId: categoryId,
    bookId: bookId,
    recordType: recordType,
    remark: remark,
    categoryRule: categoryRule,
    assetRule: assetRule,
    toAssetRule: toAssetRule,
  );
}

/// Core payment wallet packages (default monitored: ON).
const Set<String> autoBillPaymentCorePackages = {
  'com.tencent.mm',
  'com.eg.android.AlipayGphone',
  'com.unionpay',
  'cn.gov.pbc.dcep',
};

/// Major bank & credit-card client packages (default monitored: ON).
const Set<String> autoBillBankAppPackages = {
  'com.icbc',
  'com.chinamworld.main',
  'com.android.bankabc',
  'com.chinamworld.bocmbci',
  'cmb.pb',
  'com.cmbchina.ccd.pluto.cmbActivity',
  'com.bankcomm.Bankcomm',
  'com.bankcomm.maidanba',
  'com.yitong.mbank.psbc',
  'com.ecitic.bank.mobile',
  'com.citiccard.mobilebank',
  'com.cebbank.mobile.cemb',
  'cn.com.spdb.mobilebank.per',
  'cn.com.cmbc.newmbank',
  'com.cib.cibmb',
  'com.pingan.paces.ccms',
  'com.cgbchina.xpt',
  'com.zabank.app',
};

/// System SMS packages across major Android OEMs (default monitored: ON).
const Set<String> autoBillSmsAppPackages = {
  'com.android.mms',
  'com.google.android.apps.messaging',
  'com.samsung.android.messaging',
  'com.huawei.message',
  'com.hihonor.mms',
  'com.oplus.mms',
  'com.coloros.mms',
  'com.vivo.message',
  'com.xiaomi.mms',
  'com.miui.mms',
};

/// E-commerce & lifestyle packages (default monitored: OFF due to high promo noise).
const Set<String> autoBillEcommercePackages = {
  'com.jingdong.app.mall',
  'com.jd.jrapp',
  'com.sankuai.meituan',
  'com.sankuai.meituan.takeoutnew',
  'com.xunmeng.pinduoduo',
  'com.taobao.taobao',
  'com.ss.android.ugc.aweme',
  'com.ss.android.ugc.aweme.lite',
};

/// Known Android payment / bank / SMS packages → friendly Chinese names.
///
/// Native capture whitelists (`AutoBillNotificationListenerService`,
/// `AutoBillAccessibilityService`) should stay aligned with these keys.
const Map<String, String> autoBillKnownAppPackages = {
  'com.tencent.mm': '微信',
  'com.eg.android.AlipayGphone': '支付宝',
  'com.unionpay': '云闪付',
  'cn.gov.pbc.dcep': '数字人民币',
  'com.jingdong.app.mall': '京东',
  'com.jd.jrapp': '京东',
  'com.sankuai.meituan': '美团',
  'com.sankuai.meituan.takeoutnew': '美团',
  'com.xunmeng.pinduoduo': '拼多多',
  'com.taobao.taobao': '淘宝',
  'com.ss.android.ugc.aweme': '抖音',
  'com.ss.android.ugc.aweme.lite': '抖音',
  'com.icbc': '工商银行',
  'com.chinamworld.main': '建设银行',
  'com.android.bankabc': '农业银行',
  'com.chinamworld.bocmbci': '中国银行',
  'cmb.pb': '招商银行',
  'com.cmbchina.ccd.pluto.cmbActivity': '招商银行掌上生活',
  'com.bankcomm.Bankcomm': '交通银行',
  'com.bankcomm.maidanba': '交通银行买单吧',
  'com.yitong.mbank.psbc': '邮储银行',
  'com.ecitic.bank.mobile': '中信银行',
  'com.citiccard.mobilebank': '中信银行动卡空间',
  'com.cebbank.mobile.cemb': '光大银行',
  'cn.com.spdb.mobilebank.per': '浦发银行',
  'cn.com.cmbc.newmbank': '民生银行',
  'com.cib.cibmb': '兴业银行',
  'com.pingan.paces.ccms': '平安口袋银行',
  'com.cgbchina.xpt': '广发银行发现精彩',
  'com.zabank.app': '众安银行',
  'com.android.mms': '短信',
  'com.google.android.apps.messaging': '短信',
  'com.samsung.android.messaging': '短信',
  'com.huawei.message': '短信',
  'com.hihonor.mms': '短信',
  'com.oplus.mms': '短信',
  'com.coloros.mms': '短信',
  'com.vivo.message': '短信',
  'com.xiaomi.mms': '短信',
  'com.miui.mms': '短信',
};

/// Logical app toggle option in `监控应用范围` (`id` is the primary package name).
final class AutoBillAppOption {
  const AutoBillAppOption({
    required this.id,
    required this.label,
    required this.packages,
  });

  final String id;
  final String label;
  final List<String> packages;
}

/// Category grouping of [AutoBillAppOption]s for per-category and per-app monitoring toggles.
final class AutoBillAppCategory {
  const AutoBillAppCategory({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.defaultEnabled,
    required this.options,
  });

  final String id;
  final String title;
  final String subtitle;
  final bool defaultEnabled;
  final List<AutoBillAppOption> options;

  List<String> get allPackages => [
    for (final option in options) ...option.packages,
  ];
}

/// Structured 4-category monitoring catalog (`支付工具`, `银行客户端`, `系统短信`, `电商与生活娱乐`).
const List<AutoBillAppCategory> autoBillAppCategories = [
  AutoBillAppCategory(
    id: 'payment',
    title: '支付工具',
    subtitle: '微信、支付宝、云闪付、数字人民币',
    defaultEnabled: true,
    options: [
      AutoBillAppOption(
        id: 'com.tencent.mm',
        label: '微信',
        packages: ['com.tencent.mm'],
      ),
      AutoBillAppOption(
        id: 'com.eg.android.AlipayGphone',
        label: '支付宝',
        packages: ['com.eg.android.AlipayGphone'],
      ),
      AutoBillAppOption(
        id: 'com.unionpay',
        label: '云闪付',
        packages: ['com.unionpay'],
      ),
      AutoBillAppOption(
        id: 'cn.gov.pbc.dcep',
        label: '数字人民币',
        packages: ['cn.gov.pbc.dcep'],
      ),
    ],
  ),
  AutoBillAppCategory(
    id: 'bank',
    title: '银行客户端',
    subtitle: '招商银行、掌上生活、工商银行等 18 款银行与信用卡应用',
    defaultEnabled: true,
    options: [
      AutoBillAppOption(id: 'com.icbc', label: '工商银行', packages: ['com.icbc']),
      AutoBillAppOption(
        id: 'com.chinamworld.main',
        label: '建设银行',
        packages: ['com.chinamworld.main'],
      ),
      AutoBillAppOption(
        id: 'com.android.bankabc',
        label: '农业银行',
        packages: ['com.android.bankabc'],
      ),
      AutoBillAppOption(
        id: 'com.chinamworld.bocmbci',
        label: '中国银行',
        packages: ['com.chinamworld.bocmbci'],
      ),
      AutoBillAppOption(id: 'cmb.pb', label: '招商银行', packages: ['cmb.pb']),
      AutoBillAppOption(
        id: 'com.cmbchina.ccd.pluto.cmbActivity',
        label: '招商银行掌上生活',
        packages: ['com.cmbchina.ccd.pluto.cmbActivity'],
      ),
      AutoBillAppOption(
        id: 'com.bankcomm.Bankcomm',
        label: '交通银行',
        packages: ['com.bankcomm.Bankcomm'],
      ),
      AutoBillAppOption(
        id: 'com.bankcomm.maidanba',
        label: '交通银行买单吧',
        packages: ['com.bankcomm.maidanba'],
      ),
      AutoBillAppOption(
        id: 'com.yitong.mbank.psbc',
        label: '邮储银行',
        packages: ['com.yitong.mbank.psbc'],
      ),
      AutoBillAppOption(
        id: 'com.ecitic.bank.mobile',
        label: '中信银行',
        packages: ['com.ecitic.bank.mobile'],
      ),
      AutoBillAppOption(
        id: 'com.citiccard.mobilebank',
        label: '中信银行动卡空间',
        packages: ['com.citiccard.mobilebank'],
      ),
      AutoBillAppOption(
        id: 'com.cebbank.mobile.cemb',
        label: '光大银行',
        packages: ['com.cebbank.mobile.cemb'],
      ),
      AutoBillAppOption(
        id: 'cn.com.spdb.mobilebank.per',
        label: '浦发银行',
        packages: ['cn.com.spdb.mobilebank.per'],
      ),
      AutoBillAppOption(
        id: 'cn.com.cmbc.newmbank',
        label: '民生银行',
        packages: ['cn.com.cmbc.newmbank'],
      ),
      AutoBillAppOption(
        id: 'com.cib.cibmb',
        label: '兴业银行',
        packages: ['com.cib.cibmb'],
      ),
      AutoBillAppOption(
        id: 'com.pingan.paces.ccms',
        label: '平安口袋银行',
        packages: ['com.pingan.paces.ccms'],
      ),
      AutoBillAppOption(
        id: 'com.cgbchina.xpt',
        label: '广发银行发现精彩',
        packages: ['com.cgbchina.xpt'],
      ),
      AutoBillAppOption(
        id: 'com.zabank.app',
        label: '众安银行',
        packages: ['com.zabank.app'],
      ),
    ],
  ),
  AutoBillAppCategory(
    id: 'sms',
    title: '系统短信',
    subtitle: '银行动账与交易短信通知',
    defaultEnabled: true,
    options: [
      AutoBillAppOption(
        id: 'com.android.mms',
        label: '短信',
        packages: [
          'com.android.mms',
          'com.google.android.apps.messaging',
          'com.samsung.android.messaging',
          'com.huawei.message',
          'com.hihonor.mms',
          'com.oplus.mms',
          'com.coloros.mms',
          'com.vivo.message',
          'com.xiaomi.mms',
          'com.miui.mms',
        ],
      ),
    ],
  ),
  AutoBillAppCategory(
    id: 'ecommerce',
    title: '电商与生活娱乐',
    subtitle: '京东、美团、拼多多、淘宝、抖音，默认未开启，可按需勾选',
    defaultEnabled: false,
    options: [
      AutoBillAppOption(
        id: 'com.jingdong.app.mall',
        label: '京东',
        packages: ['com.jingdong.app.mall', 'com.jd.jrapp'],
      ),
      AutoBillAppOption(
        id: 'com.sankuai.meituan',
        label: '美团',
        packages: ['com.sankuai.meituan', 'com.sankuai.meituan.takeoutnew'],
      ),
      AutoBillAppOption(
        id: 'com.xunmeng.pinduoduo',
        label: '拼多多',
        packages: ['com.xunmeng.pinduoduo'],
      ),
      AutoBillAppOption(
        id: 'com.taobao.taobao',
        label: '淘宝',
        packages: ['com.taobao.taobao'],
      ),
      AutoBillAppOption(
        id: 'com.ss.android.ugc.aweme',
        label: '抖音',
        packages: ['com.ss.android.ugc.aweme', 'com.ss.android.ugc.aweme.lite'],
      ),
    ],
  ),
];

/// Default monitored package whitelist (`支付工具` + `银行客户端` + `系统短信`; excludes `电商与生活娱乐`).
const List<String> defaultAutoBillMonitoredPackages = [
  'com.tencent.mm',
  'com.eg.android.AlipayGphone',
  'com.unionpay',
  'cn.gov.pbc.dcep',
  'com.icbc',
  'com.chinamworld.main',
  'com.android.bankabc',
  'com.chinamworld.bocmbci',
  'cmb.pb',
  'com.cmbchina.ccd.pluto.cmbActivity',
  'com.bankcomm.Bankcomm',
  'com.bankcomm.maidanba',
  'com.yitong.mbank.psbc',
  'com.ecitic.bank.mobile',
  'com.citiccard.mobilebank',
  'com.cebbank.mobile.cemb',
  'cn.com.spdb.mobilebank.per',
  'cn.com.cmbc.newmbank',
  'com.cib.cibmb',
  'com.pingan.paces.ccms',
  'com.cgbchina.xpt',
  'com.zabank.app',
  'com.android.mms',
  'com.google.android.apps.messaging',
  'com.samsung.android.messaging',
  'com.huawei.message',
  'com.hihonor.mms',
  'com.oplus.mms',
  'com.coloros.mms',
  'com.vivo.message',
  'com.xiaomi.mms',
  'com.miui.mms',
];

/// Normalizes a user-configured `monitoredPackages` list:
/// - `null` returns `null` (meaning follow [defaultAutoBillMonitoredPackages]);
/// - non-null trims, filters to known packages in [autoBillKnownAppPackages],
///   and deduplicates while allowing an explicit empty list `const <String>[]`.
List<String>? normalizeAutoBillMonitoredPackages(Iterable<Object?>? raw) {
  if (raw == null) return null;
  final out = <String>[];
  final seen = <String>{};
  for (final item in raw) {
    if (item == null) continue;
    final pkg = '$item'.trim();
    if (pkg.isEmpty || !autoBillKnownAppPackages.containsKey(pkg)) continue;
    if (seen.add(pkg)) {
      out.add(pkg);
    }
  }
  return out.isEmpty ? const <String>[] : List<String>.unmodifiable(out);
}

/// Friendly Chinese app name for known Android payment packages & iOS Shortcuts.
String friendlyAutoBillAppName(String? appOrPackage) {
  final raw = appOrPackage?.trim() ?? '';
  if (raw.isEmpty) return '自动识别';
  final lower = raw.toLowerCase();
  if (lower == 'shortcuts' || lower == 'com.apple.shortcuts') {
    return '快捷指令';
  }
  return autoBillKnownAppPackages[raw] ?? raw;
}

/// Cross-channel dedup window (decision 2): the notification listener and the
/// accessibility reader capturing the same payment within 15 s are merged.
const int crossChannelDedupWindowMs = 15000;

/// Semantic fingerprint shared by notification / accessibility captures of the
/// same payment: normalized channel (friendly app name), direction and exact
/// minor amount. Merchant text is intentionally excluded because the two
/// channels render it differently. Combine with [isWithinCrossChannelWindow].
String computeCrossChannelPaymentFingerprint({
  required String sourceAppOrPackage,
  required int recordType,
  required Money money,
}) {
  final channel = friendlyAutoBillAppName(
    sourceAppOrPackage,
  ).replaceAll(RegExp(r'\s+'), '').toLowerCase();
  return 'xc1|$channel|$recordType|${money.storageMinor}';
}

/// Whether two capture timestamps fall inside [crossChannelDedupWindowMs].
bool isWithinCrossChannelWindow(int aMs, int bMs) =>
    (aMs - bMs).abs() <= crossChannelDedupWindowMs;

/// Typed representation of a pending draft stored in `auto_map` (`key = 'KEY_DRAFT'`).
///
/// Compatible with both TallyIsle integer-minor JSON (`moneyMinor`) and `.penny`
/// imported `AutoBillInfo` JSON (`bt`, `money`, `discf`, `date`, `app`, `remark`,
/// `a1`, `a2`, `cate`, `isrefund`).
final class AutoBillDraft {
  AutoBillDraft({
    this.id,
    this.recordType = RecordType.expense,
    required this.money,
    this.discount,
    required this.recordTimeMs,
    this.sourceApp = '',
    this.remarks = const [],
    this.accountHint1,
    this.accountHint2,
    this.categoryHint,
    this.bookId,
    this.categoryId,
    this.assetId,
    this.toAssetId,
    this.rawText,
    this.fingerprint,
    this.isRefund = false,
    Map<String, Object?>? raw,
  }) : raw = {...?raw};

  final int? id;
  final int recordType;
  final Money money;
  final Money? discount;
  final int recordTimeMs;
  final String sourceApp;
  final List<String> remarks;
  final String? accountHint1;
  final String? accountHint2;
  final String? categoryHint;
  final int? bookId;
  final int? categoryId;
  final int? assetId;
  final int? toAssetId;
  final String? rawText;
  final String? fingerprint;
  final bool isRefund;
  final Map<String, Object?> raw;

  String get displayApp => friendlyAutoBillAppName(sourceApp);

  String get primaryRemark {
    final cleaned = remarks
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    return cleaned.join(' · ');
  }

  Money get netMoney {
    final d = discount;
    if (d != null &&
        !d.isZero &&
        d.units <= money.units &&
        (recordType == RecordType.expense || recordType == RecordType.income)) {
      return money - d;
    }
    return money;
  }

  AutoBillDraft copyWith({
    int? id,
    int? recordType,
    Money? money,
    Money? discount,
    int? recordTimeMs,
    String? sourceApp,
    List<String>? remarks,
    String? accountHint1,
    String? accountHint2,
    String? categoryHint,
    int? bookId,
    int? categoryId,
    int? assetId,
    int? toAssetId,
    String? rawText,
    String? fingerprint,
  }) => AutoBillDraft(
    id: id ?? this.id,
    recordType: recordType ?? this.recordType,
    money: money ?? this.money,
    discount: discount ?? this.discount,
    recordTimeMs: recordTimeMs ?? this.recordTimeMs,
    sourceApp: sourceApp ?? this.sourceApp,
    remarks: remarks ?? this.remarks,
    accountHint1: accountHint1 ?? this.accountHint1,
    accountHint2: accountHint2 ?? this.accountHint2,
    categoryHint: categoryHint ?? this.categoryHint,
    bookId: bookId ?? this.bookId,
    categoryId: categoryId ?? this.categoryId,
    assetId: assetId ?? this.assetId,
    toAssetId: toAssetId ?? this.toAssetId,
    rawText: rawText ?? this.rawText,
    fingerprint: fingerprint ?? this.fingerprint,
    isRefund: isRefund,
    raw: raw,
  );

  factory AutoBillDraft.parse(
    String? jsonText, {
    int? id,
    required int fallbackNowMs,
  }) {
    if (jsonText == null || jsonText.trim().isEmpty) {
      throw const Failure(FailureCode.corruptData, '自动记账待确认账单为空');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(jsonText);
    } on FormatException {
      throw const Failure(FailureCode.corruptData, '自动记账待确认账单 JSON 格式损坏');
    }
    if (decoded is! Map) {
      throw const Failure(FailureCode.corruptData, '自动记账待确认账单结构无效');
    }
    final map = <String, Object?>{
      for (final e in decoded.entries) '${e.key}': e.value,
    };

    final bt =
        _normalizeRecordType(map['bt'] ?? map['type']) ?? RecordType.expense;
    final money =
        _parseDraftMoney(
          minorField: map['moneyMinor'],
          legacyYuanField: map['money'],
        ) ??
        Money.zero();
    final discount = _parseDraftMoney(
      minorField: map['discountMinor'],
      legacyYuanField: map['discf'],
    );

    final rawDate = map['date'];
    final dateMs = switch (rawDate) {
      final int v when v > 0 => v,
      final String s => int.tryParse(s.trim()) ?? fallbackNowMs,
      _ => fallbackNowMs,
    };

    final rawRemark = map['remark'];
    final remarks = <String>[
      if (rawRemark is List) ...[
        for (final item in rawRemark)
          if (item != null && '$item'.trim().isNotEmpty) '$item'.trim(),
      ] else if (rawRemark is String && rawRemark.trim().isNotEmpty)
        rawRemark.trim(),
    ];

    String? optStr(String key) {
      final v = map[key];
      if (v == null) return null;
      final s = '$v'.trim();
      return s.isEmpty ? null : s;
    }

    return AutoBillDraft(
      id: id,
      recordType: bt,
      money: money,
      discount: discount != null && !discount.isZero ? discount : null,
      recordTimeMs: dateMs,
      sourceApp: optStr('app') ?? '',
      remarks: remarks,
      accountHint1: optStr('a1'),
      accountHint2: optStr('a2'),
      categoryHint: optStr('cate'),
      bookId: _normalizeOptionalId(map['bookId']),
      categoryId:
          _normalizeOptionalId(map['categoryId']) ??
          _normalizeOptionalId(map['cate']),
      assetId:
          _normalizeOptionalId(map['assetId']) ??
          _normalizeOptionalId(map['a1']),
      toAssetId:
          _normalizeOptionalId(map['toAssetId']) ??
          _normalizeOptionalId(map['a2']),
      rawText: optStr('rawText'),
      fingerprint: optStr('fingerprint'),
      isRefund: map['isrefund'] == true,
      raw: map,
    );
  }

  String encode() {
    final out = <String, Object?>{
      ...raw,
      'v': 1,
      'bt': recordType,
      'moneyMinor': money.storageMinor.toString(),
      'date': recordTimeMs,
      'app': sourceApp,
      'remark': remarks,
    };
    out
      ..remove('money')
      ..remove('discf');
    if (discount != null && !discount!.isZero) {
      out['discountMinor'] = discount!.storageMinor.toString();
    } else {
      out.remove('discountMinor');
    }
    void putOrRemove(String key, Object? val) {
      if (val != null) {
        out[key] = val;
      } else {
        out.remove(key);
      }
    }

    putOrRemove('a1', accountHint1);
    putOrRemove('a2', accountHint2);
    putOrRemove('cate', categoryHint);
    putOrRemove('bookId', bookId);
    putOrRemove('categoryId', categoryId);
    putOrRemove('assetId', assetId);
    putOrRemove('toAssetId', toAssetId);
    putOrRemove('rawText', rawText);
    putOrRemove('fingerprint', fingerprint);
    if (isRefund) {
      out['isrefund'] = true;
    }
    return jsonEncode(out);
  }
}

/// Structured result of parsing a payment notification, SMS, or screen text (`F-020` R3).
final class ParsedPaymentNotification {
  const ParsedPaymentNotification({
    required this.recordType,
    required this.money,
    this.discount,
    required this.recordTimeMs,
    required this.sourceApp,
    required this.merchant,
    this.accountHint1,
    this.accountHint2,
    this.categoryHint,
    required this.rawText,
    this.isRefund = false,
    this.cardTail,
  });

  final int recordType;
  final Money money;
  final Money? discount;
  final int recordTimeMs;
  final String sourceApp;
  final String merchant;
  final String? accountHint1;
  final String? accountHint2;
  final String? categoryHint;
  final String rawText;

  /// Refund / 退款到账 direction (booked as income).
  final bool isRefund;

  /// Bank card tail digits (`尾号1234` → `'1234'`) when present.
  final String? cardTail;
}

/// Detects an explicit currency marker in a payment notification / SMS text
/// (e.g. `¥36.50` -> `'CNY'`, `USD 12.00` -> `'USD'`, `HK$80` -> `'HKD'`), or
/// returns `null` when no unambiguous currency marker is present (`盲区 3.1`).
String? detectExplicitPaymentCurrency(String? rawText) {
  if (rawText == null || rawText.trim().isEmpty) return null;
  final text = rawText.trim();
  if (RegExp(r'(?:HK\$|HKD|港币|港元)', caseSensitive: false).hasMatch(text)) {
    return 'HKD';
  }
  if (RegExp(r'(?:US\$|USD|美元)', caseSensitive: false).hasMatch(text) ||
      RegExp(r'(?<![A-Za-z])\$\s*\d').hasMatch(text)) {
    return 'USD';
  }
  if (RegExp(r'(?:EUR|€|欧元)', caseSensitive: false).hasMatch(text)) {
    return 'EUR';
  }
  if (RegExp(r'(?:GBP|£|英镑)', caseSensitive: false).hasMatch(text)) {
    return 'GBP';
  }
  if (RegExp(r'(?:JPY|JP¥|日元)', caseSensitive: false).hasMatch(text)) {
    return 'JPY';
  }
  if (RegExp(r'(?:人民币|CNY|RMB)', caseSensitive: false).hasMatch(text) ||
      RegExp(r'[¥￥]\s*[+-]?\s*\d').hasMatch(text) ||
      RegExp(
        r'(?:\d(?:\.\d+)?|[零〇一二两三四五六七八九十百千万壹贰叁肆伍陆柒捌玖拾佰仟])\s*(?:元|块|圆|毛|角)(?![场星洲形度架楼院落色演衣巾毯线笔刷肚豆血])',
      ).hasMatch(text)) {
    return 'CNY';
  }
  return null;
}

/// Maximum character length of each user-configured excluded keyword.
const int maxAutoBillExcludedKeywordLength = 40;

/// Maximum number of user-configured excluded keywords.
const int maxAutoBillExcludedKeywordCount = 50;

/// Normalizes user-configured excluded keywords: trims whitespace, drops empty
/// entries, caps each keyword at [maxAutoBillExcludedKeywordLength] runes,
/// deduplicates case-insensitively (preserving first-seen casing), and caps the
/// list at [maxAutoBillExcludedKeywordCount].
List<String> normalizeAutoBillExcludedKeywords(Iterable<Object?>? raw) {
  if (raw == null) return const [];
  final out = <String>[];
  final seen = <String>{};
  for (final item in raw) {
    if (item == null) continue;
    var kw = '$item'.trim();
    if (kw.isEmpty) continue;
    final runes = kw.runes;
    if (runes.length > maxAutoBillExcludedKeywordLength) {
      kw = String.fromCharCodes(
        runes.take(maxAutoBillExcludedKeywordLength),
      ).trim();
      if (kw.isEmpty) continue;
    }
    if (seen.add(kw.toLowerCase())) {
      out.add(kw);
      if (out.length >= maxAutoBillExcludedKeywordCount) break;
    }
  }
  return out.isEmpty ? const [] : List<String>.unmodifiable(out);
}

/// Returns `true` when [normalizedText] contains any keyword in
/// [excludedKeywords] (case-insensitive substring match).
bool matchesAutoBillExcludedKeywords(
  String normalizedText,
  Iterable<String> excludedKeywords,
) {
  if (normalizedText.isEmpty) return false;
  String? lowerText;
  for (final rawKw in excludedKeywords) {
    final kw = rawKw.trim().toLowerCase();
    if (kw.isEmpty) continue;
    lowerText ??= normalizedText.toLowerCase();
    if (lowerText.contains(kw)) return true;
  }
  return false;
}

final RegExp _otpNoisePattern = RegExp(r'验证码|动态码|校验码');

final RegExp _trailingLoyaltyTailPattern = RegExp(
  r'[，,。；;！!\s]*(?:点击|立即|去|点此)?领取\s*\d*\s*(?:个|份|笔)?(?:支付宝|微信|支付|会员|消费)?(?:积分|能量|奖励金|立减金)(?:吧)?[。！!>》\s]*$',
);

final RegExp _completedCheckoutAnchorPattern = RegExp(
  r'付款成功|支付成功|成功付款|交易成功|扣款成功|消费成功|收款成功|成功收款|收款到账|二维码收款到账|转账成功|还款成功|提现成功|充值成功',
);

final RegExp _postCheckoutPromoLinePattern = RegExp(
  r'^(?:(?:恭喜(?:您|你)?[，,\s]*)?(?:本单|本次|支付)?(?:获得|赠送|返|得)[^\n]{0,20}(?:支付券|立减券|优惠券|代金券|消费券|返现券|券|立减金|奖励金|体验金|红包|积分|能量)[^\n]*|(?:立即领取|点击领取|去领取|快去领取|开心收下)[>》！!\s]*)$',
);

/// Layer 2a: Non-ledger sub-module sender titles (`支付宝卡包`, `微信卡包`, `支付宝会员`, `消费圈`, etc.),
/// while preserving retail merchants (`京东商城`, `小米商城`, `天猫商城`, `山姆会员店`, `菜鸟驿站`).
final RegExp _nonLedgerTitlePattern = RegExp(
  r'^(?:【[^】]{1,12}】)?[^\n\d：:]{0,10}(?:卡包|会员(?!店|商店|超市|卖场)|积分|消费圈|生活号|芭芭农场|农场|蚂蚁森林|蚂蚁庄园|运动|玩赚|福利|权益|(?:积分|金币|京豆|里程|福利|权益|会员|兑换)商城|直播|视频|游戏|蚂蚁保|菜鸟(?!驿站)|客服|安全中心)(?:中心|商城|助手|通知|提醒|号|间|社|官|频道|乐园|大厅)?(?:\s*[：:\-—·|]\s*(?!.*(?:付款成功|支付成功|交易成功|扣款成功|收款到账|退款成功)).*)?$',
);

final RegExp _unpaidOrFailedPattern = RegExp(
  r'待付款|等待付款|等待买家付款|未付款|请尽快支付|请在.{0,12}内(?:完成)?支付|支付失败|付款失败|扣款失败|交易失败|交易关闭|订单已?关闭|订单已?取消|取消支付',
);

/// Layer 2b: Generalized coupons & promo funds (`消费返现券`, `闪购券`, `立减金`, `体验金`, `津贴`, etc.).
final RegExp _generalizedCouponOrFundPattern = RegExp(
  r'''[^\s，,。；;：:“”"''（）()【】]{0,8}(?:优惠券|代金券|消费券|立减券|折扣券|返现券|支付券|还款券|免息券|抵扣券|出行券|打车券|外卖券|话费券|流量券|酒店券|机票券|闪购券|神券|好券|礼券|卡券|券包|立减金|体验金|消费金|奖励金|福利金|备用金|鼓励金|淘礼金|津贴)''',
);

/// Layer 2b: Red-packet / coupon possession & expiry reminder (`你有淘宝闪购无门槛5元红包今晚失效`),
/// preserving real transaction sentences (`你有一笔13.20元的支出` / `好利来礼品店的消费`).
final RegExp _inventoryReminderPattern = RegExp(
  r'(?:你|您)有(?!一笔\s*(?:人民币|CNY|RMB)?\s*[+-]?\s*[¥￥]?\s*[\d,.]+\s*元的?(?:转账)?(?:支出|消费|付款|扣款|转出|转账|收款|收入|入账|到账|退款|还款))[^\n。！!？?]{0,30}(?:红包(?!入账|到账|收款)|券|立减金|体验金|消费金|奖励金|福利金|备用金|鼓励金|淘礼金|好礼|礼包|礼金|礼品卡|礼遇|新人礼|专属礼|礼券|福利|权益|免单|津贴|失效|到期|过期|待领|待用|可用(?!余额|额度))',
);

final RegExp _marketingOrLoanPromoPattern = RegExp(
  r'玩赚中心|活动邀请|任务达标|抽奖|立抽|抽最高|赢最高|最高可?(?:抽|赢|减|领|享|得|借)|瓜分|中奖|您的?奖品|奖品|今晚失效|即将失效|已失效|到期失效|过期失效|即将到期|快到期|即将过期|已过期|无门槛|满\s*\d+(?:\.\d+)?\s*元?\s*(?:可用|使用|可抵|抵扣|立减|起用|减|返|赠|抽|送)|请及时使用|尽快使用|如已使用|请忽略|点我|点击领取|立即领取|免费领|待领取|快去领取|去使用|立即使用|限时抢|秒杀|拼团|0元购|免单机会|定金膨胀|膨胀|签到领|达标可领|积分兑|领券|送您一张|获得.{0,12}(?:券|红包|机会|资格)|消费满\s*\d|仅差\s*\d|低至\s*\d|\d+(?:\.\d+)?\s*折起|到手价|补贴价|降价\s*\d|最高可借|可借额度|授信额度|年化收益|七日年化|昨日收益|万份收益|免费保额|赠险|生意兴隆|财源不断|财源广进|已发货|派送中|已签收|取件码|(?:已到达|到达|放至|送至|存入).{0,10}驿站|待取件|套餐余量|剩余流量|通用流量|(?:\d+(?:\.\d+)?\s*元起)\s*(?:优惠券|代金券|消费券|立减券|折扣券|住|订|飞|游|抢|享)|(?:送您|赠送您?|送你|免费送).{0,12}(?:优惠券|代金券|消费券|立减券|折扣券|出行券|酒店券|机票券|红包)|真划算|限时特惠|拒收请?回复|退订请?回|回\s*[A-Za-z0-9]{1,4}\s*退订|回复\s*[A-Za-z0-9]{1,4}\s*(?:退订|拒收)?$',
);

final RegExp _repaymentCompletedPattern = RegExp(r'还款成功|已自动还款|已还款');

final RegExp _periodicSummaryDigestPattern = RegExp(
  r'周账单|月账单|月度账单|季度账单|年账单|年度账单|日账单|账单汇总|收款汇总|经营汇总|日汇总|(?:月度|季度|年度|今日|每日|昨日|本周|上周|本月|上月|本季|本年)[^\n，,。；;]{0,8}(?:汇总|总览|概览|统计|报表)|收款分析|经营分析|账单分析|消费分析|收支分析|资产分析|消费周报|消费月报|消费季报|消费年报|收支周报|收支月报|收支季报|收支年报|记账周报|记账月报|收款日报|收款周报|收款月报|经营日报|经营周报|经营月报|查看更多.{0,10}(?:分析|周报|月报|季报|日报|年报|报表|账单|汇总)|(?:近|最近|过去)\s*(?:一?周|七天|7天|半个月|一?个月|30天|一?个?季度|一年).{0,16}(?:月付|二维码|经营|商家|累计|共|总计)?(?:收款|消费|支出|入账|收入|账单)|(?:上周|上月|上季度|本季|本季度|本周|本月|今年|本年|昨日|昨天|今日|今天|月度|季度|年度|每日)[^\n，,。；;]{0,14}(?:(?:二维码|经营|商家|门店)(?:累计|共|合计|总计)?|(?:累计|共|合计|总计))(?:收款|消费|支出|收入|入账|收益|\d+\s*笔)|(?:上周|上月|本周|本月|本季|本季度)(?!\s*\d)[^\n\d，,。；;]{0,10}(?:收款|消费|支出|收入|入账|收益)|(?<!\d)\d{4}年度?(?!\d|\s*\d{1,2}月)[^\n，,。；;]{0,16}(?:累计|共|合计|总计|全年|年度)(?:收款|消费|支出|收入|入账|收益|账单|汇总)|(?:\d{4}年)?(?<!\d)\d{1,2}月(?!\s*(?:\d|[日号]|份?(?:电费|水费|燃气|话费|宽带|物业|房租)))[^\n，,。；;！!？?]{0,16}(?:二维码|经营|商家|个人|门店)?(?:累计|共|合计|总计)?(?:收款(?!到账|成功)|消费|支出|收入|入账|进账|交易(?!成功|提醒)|账单|月报|汇总)',
);

final RegExp _creditBillReminderPattern = RegExp(
  r'(?:本期|当期|本月|\d{1,2}月)账单.{0,20}(?:应还|最低还款|已出)|月付.{0,8}账单提醒|花呗.{0,8}账单|白条.{0,8}账单|最低还款|距离还款日|最后还款日|到期还款日|还款提醒|账单日提醒',
);

/// Layer 3b: Official WeChat Pay / receipt / service notification markers (`com.tencent.mm`).
final RegExp _wechatOfficialChannelPattern = RegExp(
  r'微信支付|微信支付凭证|微信收款助手|微信收款商业版|服务通知|二维码收款到账|收款到账|微信转账|微信红包|收到红包|零钱提现|付款金额|收款金额|支付方式|收款方',
);

/// Layer 3b: Bank client account / card / ledger header cues (`BANK_APP_PACKAGES`).
final RegExp _bankChannelHeaderOrAccountPattern = RegExp(
  r'尾号|末四位|账户|卡号|一卡通|储蓄卡|借记卡|信用卡|活期|电子账户|动账通知|动账提醒|交易提醒|消费提醒|扣款通知|扣款提醒|入账通知|入账提醒|还款通知|还款成功|已自动还款|转账成功|支付成功|付款成功|扣款成功',
);

/// Layer 3b: E-commerce explicit checkout / deduction / refund completion cues (`ECOMMERCE_PACKAGES`).
final RegExp _ecommerceCompletionPattern = RegExp(
  r'支付成功|付款成功|成功付款|交易成功|扣款成功|消费成功|免密支付|自动扣款|月付[^\n]{0,16}(?:成功|扣款|已付|支付)|白条[^\n]{0,16}(?:成功|扣款|已付|支付)|极速付|先用后付[^\n]{0,16}(?:扣款|成功|支付)|退款成功|退款到账|已退款|已原路退回',
);

/// Layer 3a: Strict completed transaction predicate (zero standalone app names or vague nouns).
final RegExp _strictVoucherContextPattern = RegExp(
  r'付款金额|支付金额|实付金额|消费金额|扣款金额|支出金额|收款金额|入账金额|到账金额|退款金额|转账金额|交易金额|微信支付凭证|付款成功|支付成功|成功付款|交易成功|扣款成功|消费成功|自动扣款|免密支付|收款成功|成功收款|收款到账|二维码收款到账|已收钱|收到红包|红包入账|红包到账|转账成功|提现成功|提现到账|充值成功|退款成功|退款到账|已退款|已原路退回|原路退回|还款成功|已自动还款|入账成功|到账成功|交易提醒|动账通知|动账提醒|付款方式|支付方式|扣款账户|收款账户|入账账户|收款方|商户名称|(?:[(（](?:微信支付|支付宝|云闪付|银联|京东支付|美团支付|抖音支付)[)）])|(?:(?:HK\$|US\$|[€£])|(?<![A-Za-z])\$|(?:USD|EUR|GBP|HKD|JPY|CAD|AUD|SGD|CHF|KRW|THB|MYR|TWD|MOP)(?![A-Za-z]))[ \t]*[+-]?[ \t]*\d|(?:尾号|末四位|账户|卡号|一卡通|储蓄卡|借记卡|信用卡|活期)[^\n]{0,40}(?:消费(?!满|券|金|返)|扣款|支出|支取|付款|支付(?!宝|方式|券)|转出|转入|入账|存入|收款|到账|代发|工资|结息|退款|退回|还款(?!券|日|提醒))',
  caseSensitive: false,
);

/// Layer 3a: Balanced completed movement predicate (no standalone app names or vague nouns).
final RegExp _balancedPaymentContextPattern = RegExp(
  r'(?:尾号|末四位|账户|卡号|一卡通|储蓄卡|借记卡|信用卡|活期)[^\n]{0,40}(?:变动|发生额)|(?<!累计|最高|预计|最低|满额|单笔|日均|待还|应还|可借|未还)(?:实付|付款|扣款|支出|支取|转出|收款(?!汇总|分析|日报|周报|月报)|转入|入账|到账|存入|提现|退回|退款|已支付|已付款|已收款|扫码付|自动扣费)',
);

final RegExp _wechatConciseActionPattern = RegExp(r'微信支付(?:收款|付款)');

bool _isWeChatConciseVoucher(List<String> lines, String sanitized) {
  if (_wechatConciseActionPattern.hasMatch(sanitized)) return true;
  if (lines.isNotEmpty && lines.first == '微信支付') {
    return lines.any(_strictStandaloneLinePattern.hasMatch);
  }
  return false;
}

String _stripTrailingLoyaltyTail(String text) {
  final hasCompletedCheckout = _completedCheckoutAnchorPattern.hasMatch(text);
  final rawLines = text.split('\n');
  final cleanedLines = <String>[];
  for (var i = 0; i < rawLines.length; i++) {
    final trimmed = rawLines[i]
        .replaceAll(_trailingLoyaltyTailPattern, '')
        .trimRight();
    if (trimmed.trim().isEmpty) continue;
    if (hasCompletedCheckout &&
        i > 0 &&
        _postCheckoutPromoLinePattern.hasMatch(trimmed.trim())) {
      continue;
    }
    cleanedLines.add(trimmed);
  }
  return cleanedLines.join('\n').trim();
}

/// Returns `true` when [rawText] is an explicit OTP verification code, failed /
/// unpaid order, non-ledger sub-module promo, coupon/expiry reminder, or
/// periodic digest that must **never** be bypassed by colloquial NLP or AI
/// fallback (`F-06`).
bool isExplicitlyRejectedPaymentNoise(
  String rawText, {
  AutoBillCaptureStrictness strictness = AutoBillCaptureStrictness.strict,
}) {
  final normalized = rawText.replaceAll('\r\n', '\n').trim();
  if (normalized.isEmpty) return false;
  if (_otpNoisePattern.hasMatch(normalized)) return true;
  final sanitized = _stripTrailingLoyaltyTail(normalized);
  if (sanitized.isEmpty) return false;
  if (_unpaidOrFailedPattern.hasMatch(sanitized)) return true;
  if (strictness == AutoBillCaptureStrictness.relaxed) return false;

  final lines = sanitized
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList(growable: false);
  if (lines.isEmpty) return false;
  if (_nonLedgerTitlePattern.hasMatch(lines.first)) return true;

  final scrubbedForGuard = sanitized
      .replaceAll(_scrubInterferencePattern, ' ')
      .replaceAll(_scrubSuffixCouponPattern, ' ');
  if (_generalizedCouponOrFundPattern.hasMatch(scrubbedForGuard) ||
      _inventoryReminderPattern.hasMatch(sanitized) ||
      _marketingOrLoanPromoPattern.hasMatch(sanitized)) {
    return true;
  }
  if (!_repaymentCompletedPattern.hasMatch(sanitized) &&
      (_periodicSummaryDigestPattern.hasMatch(sanitized) ||
          _creditBillReminderPattern.hasMatch(sanitized))) {
    return true;
  }
  return false;
}

/// Parses WeChat Pay, Alipay, UnionPay, and bank SMS payment texts into a
/// structured draft candidate (`F-020` R3). Returns `null` when filtered by
/// [strictness], [excludedKeywords], or when no valid positive payment amount is
/// present.
ParsedPaymentNotification? parsePaymentText(
  String rawText, {
  String? packageOrApp,
  required int fallbackNowMs,
  AutoBillCaptureStrictness strictness = AutoBillCaptureStrictness.strict,
  List<String> excludedKeywords = const [],
}) {
  final normalized = rawText.replaceAll('\r\n', '\n').trim();
  if (normalized.isEmpty) return null;

  if (matchesAutoBillExcludedKeywords(normalized, excludedKeywords)) {
    return null;
  }
  if (_otpNoisePattern.hasMatch(normalized)) return null;
  final sanitized = _stripTrailingLoyaltyTail(normalized);
  if (sanitized.isEmpty) return null;

  final lines = sanitized
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList(growable: false);
  if (lines.isEmpty) return null;

  // Scrub balance, quota, discount/deduction, and suffix-coupon clauses BEFORE
  // generalized coupon rejection so genuine bills carrying 立减金/支付券 deductions pass.
  final scrubbedForGuard = sanitized
      .replaceAll(_scrubInterferencePattern, ' ')
      .replaceAll(_scrubSuffixCouponPattern, ' ');

  if (strictness != AutoBillCaptureStrictness.relaxed) {
    if (_nonLedgerTitlePattern.hasMatch(lines.first)) {
      return null;
    }
    if (_unpaidOrFailedPattern.hasMatch(sanitized) ||
        _generalizedCouponOrFundPattern.hasMatch(scrubbedForGuard) ||
        _inventoryReminderPattern.hasMatch(sanitized) ||
        _marketingOrLoanPromoPattern.hasMatch(sanitized)) {
      return null;
    }
    if (!_repaymentCompletedPattern.hasMatch(sanitized) &&
        (_periodicSummaryDigestPattern.hasMatch(sanitized) ||
            _creditBillReminderPattern.hasMatch(sanitized))) {
      return null;
    }

    final pkg = packageOrApp?.trim() ?? '';
    if (pkg == 'com.tencent.mm') {
      if (!_wechatOfficialChannelPattern.hasMatch(sanitized)) {
        return null;
      }
    } else if (autoBillBankAppPackages.contains(pkg)) {
      if (!_bankChannelHeaderOrAccountPattern.hasMatch(sanitized)) {
        return null;
      }
    } else if (autoBillEcommercePackages.contains(pkg)) {
      if (!_ecommerceCompletionPattern.hasMatch(sanitized)) {
        return null;
      }
    }
  }

  final sourceApp = _detectSourceApp(normalized, packageOrApp);
  final rawDiscount = _extractDiscount(sanitized);
  final extractedAmount = _extractPrimaryAmount(
    sanitized,
    lines,
    strictness: strictness,
  );
  if (extractedAmount == null || extractedAmount.$1.units <= BigInt.zero) {
    return null;
  }
  final (grossMoney, discount) = _reconcileGrossAndDiscount(
    sanitized,
    extractedAmount.$1,
    rawDiscount,
  );

  final recordType = _detectDirection(
    sanitized,
    hasNegativeSign: extractedAmount.$2,
    hasPositiveSign: extractedAmount.$3,
  );
  final recordTimeMs = _extractDateTimeMs(sanitized, fallbackNowMs);
  final accounts = _extractAccountHints(sanitized, lines, sourceApp);
  final merchant = _extractMerchant(sanitized, lines, account1: accounts.$1);

  return ParsedPaymentNotification(
    recordType: recordType,
    money: grossMoney,
    discount: discount,
    recordTimeMs: recordTimeMs,
    sourceApp: sourceApp,
    merchant: merchant,
    accountHint1: accounts.$1,
    accountHint2: accounts.$2,
    categoryHint: _inferCategoryKeyword(merchant, sanitized),
    rawText: normalized,
    isRefund: recordType == RecordType.income && _refundCue.hasMatch(sanitized),
    cardTail:
        RegExp(
          r'(?:(?:尾号|末四位)(?:为|是)?|账户|卡号)\s*[*＊]*\s*(\d{4})(?!\d)',
        ).firstMatch(sanitized)?.group(1) ??
        RegExp(
          r'(?:银行|储蓄卡|借记卡|信用卡|银行卡|一卡通)[^\n（(]{0,8}[（(]\s*[*＊]*\s*(\d{4})\s*[)）]',
        ).firstMatch(sanitized)?.group(1),
  );
}

final RegExp _refundCue = RegExp(
  r'退款成功|退款到账|已退款|退货退款|已原路退回|原路退回|款项已?退回|已退回|退回(?:至|到|零钱|账户|卡|原支付)|退款.{0,12}(?:到账|退回|原路)',
);

String _detectSourceApp(String text, String? packageOrApp) {
  final rawPkg = packageOrApp?.trim() ?? '';
  final isGenericShortcut =
      rawPkg.toLowerCase() == 'shortcuts' ||
      rawPkg.toLowerCase() == 'com.apple.shortcuts';
  if (rawPkg.isNotEmpty && !isGenericShortcut) {
    return friendlyAutoBillAppName(rawPkg);
  }
  final lower = text.toLowerCase();
  if (text.contains('微信支付') ||
      text.contains('微信红包') ||
      text.contains('微信转账') ||
      lower.contains('wechat')) {
    return '微信';
  }
  if (text.contains('支付宝') ||
      text.contains('花呗') ||
      text.contains('余额宝') ||
      lower.contains('alipay')) {
    return '支付宝';
  }
  if (text.contains('云闪付') || lower.contains('unionpay')) {
    return '云闪付';
  }
  if (text.contains('数字人民币')) {
    return '数字人民币';
  }
  if (text.contains('抖音支付') || text.contains('抖音月付')) {
    return '抖音';
  }
  final bankTag = RegExp(
    r'【([^】]{0,12}(?:银行|农信|信用社|信用卡|邮储))】',
  ).firstMatch(text);
  if (bankTag != null) {
    return '短信';
  }
  if (isGenericShortcut) {
    return '快捷指令';
  }
  return '自动识别';
}

final RegExp _scrubInterferencePattern = RegExp(
  r'''(?:可用余额|账户余额|当前余额|余额|可用额度|信用额度|总额度|额度|保额|保障额度|最低还款额|最低还款金额|最低还款|[^\s，,。；;：:“”"''（）()【】\d]{0,6}(?:优惠券|代金券|消费券|立减券|折扣券|返现券|支付券|还款券|免息券|抵扣券|出行券|打车券|外卖券|话费券|流量券|酒店券|机票券|闪购券|神券|好券|礼券|卡券|券包|立减金|体验金|消费金|奖励金|福利金|备用金|鼓励金|淘礼金|津贴)(?:抵扣|立减|优惠|减免|直减)?|随机立减|红包抵扣|立减|优惠|消费满|满减|立抽|抽最高|手续费)[：: \t]*(?:人民币|CNY|RMB)?[ \t]*[+-]?[¥￥]?[ \t]*\d[\d,]*(?:\.\d+)?[ \t]*元?''',
);

/// Layer 2c: Scrubs amounts immediately followed ON THE SAME LINE by promo/coupon/non-cash nouns
/// (`0.8元消费返现券`, `无门槛5元红包`, `10元可用`), using `[ \t]*` so newlines never swallow the main bill amount.
final RegExp _scrubSuffixCouponPattern = RegExp(
  r'''[+-]?[ \t]*[¥￥]?[ \t]*\d[\d,]*(?:\.\d+)?[ \t]*(?:元|块)?[ \t]*(?:起|无门槛|专属|大额|闪购|通用)?[ \t]*(?:[^\s，,。；;：:“”"''（）()【】\d]{0,8}(?:券|卡券|券包|立减金|体验金|消费金|奖励金|福利金|备用金|鼓励金|淘礼金|津贴)|红包(?!入账|到账|收款)|礼包|礼金|好礼|礼券|积分|能量|金币|京豆|淘金币|豆|折(?![算扣])|可用(?!余额|额度)|封顶|保额)''',
);

final RegExp _scrubBalanceOnlyPattern = RegExp(
  r'(?:可用余额|账户余额|当前余额|余额)[：: \t]*(?:人民币|CNY|RMB)?[ \t]*[+-]?[¥￥]?[ \t]*\d[\d,]*(?:\.\d+)?[ \t]*元?',
);

final RegExp _explicitActionAmountPattern = RegExp(
  r'''(?<!累计|最高|预计|最低|满额|单笔|日均|待还|应还|可借|未还)(?:(?:付款|实付|消费(?!满|券|金|返)|支付(?!宝|方式|券)|扣款|支出|支取|转出|转入|转账|收款(?!方|人|码)|收到|收入|入账|到账|存入|代发(?:工资)?|工资|结息|充值|还款(?!券|日|提醒)|提现|退回|退款)(?:金额|成功|到账)?(?:[（(][^）)\n]{1,16}[)）])?|交易金额|入账金额|支付金额)[：:\s]*(?:人民币|CNY|RMB|美元|USD|港币|港元|HKD|欧元|EUR|英镑|GBP|日元|JPY)?[ \t]*([+-])?[ \t]*(?:HK\$|US\$|[¥￥$€£])?[ \t]*(?:USD|HKD|EUR|GBP|JPY|CNY|RMB)?[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])(?:[ \t]*(?:元|美元|港币|港元|欧元|英镑|日元))?(?![ \t]*元|[ \t]*(?:起|无门槛|专属|大额|闪购|通用)?[ \t]*(?:[^\s，,。；;：:“”"''（）()【】\d]{0,8}(?:券|卡券|券包|立减金|体验金|消费金|奖励金|福利金|备用金|鼓励金|淘礼金|津贴)|红包(?!入账|到账|收款)|礼包|礼金|好礼|礼券|积分|能量|金币|京豆|淘金币|豆|折(?![算扣])|可用(?!余额|额度)|封顶|保额)|起(?!点))''',
  caseSensitive: false,
);

final RegExp _amountBeforeActionPattern = RegExp(
  r'(?:有一笔|发生一笔|完成一笔|新增一笔)\s*(?:人民币|CNY|RMB|美元|USD|港币|港元|HKD|欧元|EUR|英镑|GBP|日元|JPY)?\s*([+-])?\s*(?:HK\$|US\$|[¥￥$€£])?\s*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])\s*(?:元|美元|港币|港元|欧元|英镑|日元)的?(?:转账)?(?:支出|消费|付款|扣款|转出|转账|收款(?!方|人|码)|收入|入账|到账|退款|还款)',
  caseSensitive: false,
);

final RegExp _currencySymbolAmountPattern = RegExp(
  r'(?:([+-])[ \t]*[¥￥]|[¥￥][ \t]*([+-])?)[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])',
);

final RegExp _foreignCurrencyAmountPattern = RegExp(
  r'([+-])?[ \t]*(?:HK\$|US\$|[€£]|(?<![A-Za-z])\$|(?:USD|HKD|EUR|GBP|JPY|CAD|AUD|SGD|CHF|KRW|THB|MYR|TWD|MOP)(?![A-Za-z]))[ \t]*([+-])?[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])',
  caseSensitive: false,
);

final RegExp _signedDecimalAmountPattern = RegExp(
  r'([+-])[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)\.\d{2})(?![\d.])',
);

final RegExp _broadYuanAmountPattern = RegExp(
  r'((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])[ \t]*(?:元|美元|港币|港元|欧元|英镑|日元)(?!起(?!点))',
);

final RegExp _strictStandaloneLinePattern = RegExp(
  r'^(?:([+-])[ \t]*[¥￥]?|[¥￥][ \t]*([+-])?)[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)\.\d{1,2})(?![\d.])[ \t]*元?$|^([+-])?[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)\.\d{1,2})(?![\d.])[ \t]*元$',
);

final RegExp _relaxedStandaloneLinePattern = RegExp(
  r'^(?:([+-])[ \t]*[¥￥]?|[¥￥][ \t]*([+-])?)?[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)\.\d{1,2})(?![\d.])[ \t]*元?$',
);

(Money, bool, bool)? _extractPrimaryAmount(
  String fullText,
  List<String> lines, {
  required AutoBillCaptureStrictness strictness,
}) {
  // Filter out balance, quota, discount, coupon, promo-threshold, and fee clauses before scanning.
  final scrubbed = fullText
      .replaceAll(_scrubInterferencePattern, ' ')
      .replaceAll(_scrubSuffixCouponPattern, ' ');

  for (final p in [_explicitActionAmountPattern, _amountBeforeActionPattern]) {
    final m = p.firstMatch(scrubbed);
    if (m != null) {
      final sign = m.group(1);
      final money = _tryParsePositiveMoney(m.group(2)!);
      if (money != null) {
        return (money, sign == '-', sign == '+');
      }
    }
  }

  final hasStrictContext =
      _strictVoucherContextPattern.hasMatch(fullText) ||
      _isWeChatConciseVoucher(lines, fullText);
  final hasContext = switch (strictness) {
    AutoBillCaptureStrictness.strict => hasStrictContext,
    AutoBillCaptureStrictness.balanced =>
      hasStrictContext || _balancedPaymentContextPattern.hasMatch(fullText),
    AutoBillCaptureStrictness.relaxed => true,
  };

  if (hasContext) {
    final symMatch = _currencySymbolAmountPattern.firstMatch(scrubbed);
    if (symMatch != null) {
      final sign = symMatch.group(1) ?? symMatch.group(2);
      final money = _tryParsePositiveMoney(symMatch.group(3)!);
      if (money != null) {
        return (money, sign == '-', sign == '+');
      }
    }

    final fxMatch = _foreignCurrencyAmountPattern.firstMatch(scrubbed);
    if (fxMatch != null) {
      final sign = fxMatch.group(1) ?? fxMatch.group(2);
      final money = _tryParsePositiveMoney(fxMatch.group(3)!);
      if (money != null) {
        return (money, sign == '-', sign == '+');
      }
    }

    final signedMatch = _signedDecimalAmountPattern.firstMatch(scrubbed);
    if (signedMatch != null) {
      final sign = signedMatch.group(1);
      final money = _tryParsePositiveMoney(signedMatch.group(2)!);
      if (money != null) {
        return (money, sign == '-', sign == '+');
      }
    }

    if (strictness != AutoBillCaptureStrictness.strict) {
      final broadMatch = _broadYuanAmountPattern.firstMatch(scrubbed);
      if (broadMatch != null) {
        final money = _tryParsePositiveMoney(broadMatch.group(1)!);
        if (money != null) {
          return (money, false, false);
        }
      }
    }

    // Standalone decimal line fallback:
    // `strict` and `balanced` require an explicit +/- sign, ¥/￥ symbol, or trailing 元;
    // bare unsigned decimal lines (e.g. "12.05") are reserved for `relaxed`.
    final useStrictLine = strictness != AutoBillCaptureStrictness.relaxed;
    final linePattern = useStrictLine
        ? _strictStandaloneLinePattern
        : _relaxedStandaloneLinePattern;
    for (final rawLine in scrubbed.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final m = linePattern.firstMatch(line);
      if (m != null) {
        final String? sign;
        final String digits;
        if (useStrictLine) {
          if (m.group(3) != null) {
            sign = m.group(1) ?? m.group(2);
            digits = m.group(3)!;
          } else {
            sign = m.group(4);
            digits = m.group(5)!;
          }
        } else {
          sign = m.group(1) ?? m.group(2);
          digits = m.group(3)!;
        }
        final money = _tryParsePositiveMoney(digits);
        if (money != null) {
          return (money, sign == '-', sign == '+');
        }
      }
    }
  }

  // In `relaxed` mode, allow notifications whose only amount sits inside a coupon/promo clause.
  if (strictness == AutoBillCaptureStrictness.relaxed) {
    final balanceScrubbed = fullText.replaceAll(_scrubBalanceOnlyPattern, ' ');
    final sym = _currencySymbolAmountPattern.firstMatch(balanceScrubbed);
    if (sym != null) {
      final sign = sym.group(1) ?? sym.group(2);
      final money = _tryParsePositiveMoney(sym.group(3)!);
      if (money != null) {
        return (money, sign == '-', sign == '+');
      }
    }
    final fx = _foreignCurrencyAmountPattern.firstMatch(balanceScrubbed);
    if (fx != null) {
      final sign = fx.group(1) ?? fx.group(2);
      final money = _tryParsePositiveMoney(fx.group(3)!);
      if (money != null) {
        return (money, sign == '-', sign == '+');
      }
    }
    final yuan = _broadYuanAmountPattern.firstMatch(balanceScrubbed);
    if (yuan != null) {
      final money = _tryParsePositiveMoney(yuan.group(1)!);
      if (money != null) {
        return (money, false, false);
      }
    }
  }

  return null;
}

final RegExp _explicitOrderGrossPattern = RegExp(
  r'(?:订单金额|商品金额|商品总价|应付金额|原价)[：:\s]*(?:人民币|CNY|RMB|美元|USD|港币|港元|HKD|欧元|EUR|英镑|GBP|日元|JPY)?[ \t]*[+-]?[ \t]*(?:HK\$|US\$|[¥￥$€£])?[ \t]*(?:USD|HKD|EUR|GBP|JPY|CNY|RMB)?[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])',
  caseSensitive: false,
);

final RegExp _explicitNetPaidPattern = RegExp(
  r'(?:实付|实际支付|实扣|实际扣款)(?:金额)?[：:\s]*(?:人民币|CNY|RMB|美元|USD|港币|港元|HKD|欧元|EUR|英镑|GBP|日元|JPY)?[ \t]*[+-]?[ \t]*(?:HK\$|US\$|[¥￥$€£])?[ \t]*(?:USD|HKD|EUR|GBP|JPY|CNY|RMB)?[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])',
  caseSensitive: false,
);

final BigInt _maxAutoBillAmountMinor = BigInt.parse('8888888888800');

(Money, Money?) _reconcileGrossAndDiscount(
  String sanitized,
  Money primaryMoney,
  Money? rawDiscount,
) {
  if (rawDiscount == null || rawDiscount.isZero) {
    return (primaryMoney, null);
  }
  final orderGrossMatch = _explicitOrderGrossPattern.firstMatch(sanitized);
  if (orderGrossMatch != null) {
    final orderGross = _tryParsePositiveMoney(orderGrossMatch.group(1)!);
    if (orderGross != null &&
        orderGross.units == (primaryMoney + rawDiscount).units) {
      return (orderGross, rawDiscount);
    }
  }
  final netPaidMatch = _explicitNetPaidPattern.firstMatch(sanitized);
  if (netPaidMatch != null) {
    final netPaid = _tryParsePositiveMoney(netPaidMatch.group(1)!);
    if (netPaid != null && netPaid.units == primaryMoney.units) {
      final sumUnits = (primaryMoney + rawDiscount).units;
      if (sumUnits <= _maxAutoBillAmountMinor) {
        return (Money.minor(sumUnits), rawDiscount);
      }
    }
  }
  if (rawDiscount.units > primaryMoney.units) {
    return (primaryMoney, null);
  }
  return (primaryMoney, rawDiscount);
}

Money? _extractDiscount(String fullText) {
  final m = RegExp(
    r'''(?:优惠|立减|随机立减|红包抵扣|[^\s，,。；;：:“”"''（）()【】\d]{0,6}(?:优惠券|代金券|消费券|立减券|折扣券|返现券|支付券|立减金|消费金|奖励金|福利金|鼓励金|津贴)(?:抵扣|立减|优惠|减免|直减)?)[：: \t]*[+-]?[¥￥]?[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])[ \t]*元?''',
  ).firstMatch(fullText);
  if (m == null) return null;
  return _tryParsePositiveMoney(m.group(1)!);
}

Money? _tryParsePositiveMoney(String rawDigits) {
  final cleaned = rawDigits.replaceAll(',', '').trim();
  try {
    final units = DecimalValue.parse(
      cleaned,
    ).unitsAt(Money.ledgerScale, rounding: RoundingMode.halfUp);
    if (units <= BigInt.zero || units > _maxAutoBillAmountMinor) return null;
    final money = Money.minor(units);
    money.storageMinor;
    return money;
  } on Failure {
    return null;
  }
}

final RegExp _transferCuePattern = RegExp(
  r'信用卡还款|零钱提现|提现到|提现至|转入余额宝|转入零钱通|向.{1,20}转账.*转入|储蓄卡向.*转账',
);

final RegExp _incomeAmountBeforeCuePattern = RegExp(
  r'(?:元|美元|港币|港元|欧元|英镑|日元)的?(?:转账)?(?:收款(?!方|人|码)|收入|入账|到账|退款)',
);

final RegExp _expenseAmountBeforeCuePattern = RegExp(
  r'(?:元|美元|港币|港元|欧元|英镑|日元)的?(?:支出|消费|付款|扣款|转出|支付)',
);

final RegExp _incomeCuePattern = RegExp(
  r'收款(?!方|人|码)|收到|转入(?!余额宝|零钱通)|收入|代发(?:工资)?|工资|奖金|退款到账|收益|红包入账|红包到账|入账',
);

final RegExp _payeeFieldPattern = RegExp(r'(?:收款方|收款人|商户名称|商户)[：:\s]');

int _detectDirection(
  String text, {
  required bool hasNegativeSign,
  required bool hasPositiveSign,
}) {
  if (_transferCuePattern.hasMatch(text)) {
    return RecordType.transfer;
  }
  if (hasNegativeSign && !hasPositiveSign) {
    return RecordType.expense;
  }
  if (_refundCue.hasMatch(text)) {
    return RecordType.income;
  }
  if (_incomeAmountBeforeCuePattern.hasMatch(text)) {
    return RecordType.income;
  }
  if (_expenseAmountBeforeCuePattern.hasMatch(text)) {
    return RecordType.expense;
  }
  if (_incomeCuePattern.hasMatch(text)) {
    if (!_payeeFieldPattern.hasMatch(text) || hasPositiveSign) {
      return RecordType.income;
    }
  }
  if (hasPositiveSign && !hasNegativeSign) {
    return RecordType.income;
  }
  return RecordType.expense;
}

int _extractDateTimeMs(String text, int fallbackNowMs) {
  final fullDt = RegExp(
    r'(\d{4})[-年/.](\d{1,2})[-月/.](\d{1,2})日?\s*(\d{1,2})(?::|时)(\d{1,2})(?:(?::|分)(\d{1,2})秒?|分)?',
  ).firstMatch(text);
  if (fullDt != null) {
    final dt = DateTime(
      int.parse(fullDt.group(1)!),
      int.parse(fullDt.group(2)!),
      int.parse(fullDt.group(3)!),
      int.parse(fullDt.group(4)!),
      int.parse(fullDt.group(5)!),
      fullDt.group(6) == null ? 0 : int.parse(fullDt.group(6)!),
    );
    return dt.millisecondsSinceEpoch;
  }

  final fallback = DateTime.fromMillisecondsSinceEpoch(fallbackNowMs);
  final mdDt = RegExp(
    r'(\d{1,2})(?:月|[-/])(\d{1,2})日?\s*(\d{1,2})(?::|时)(\d{1,2})(?:(?::|分)(\d{1,2})秒?|分)?',
  ).firstMatch(text);
  if (mdDt != null) {
    final m = int.parse(mdDt.group(1)!);
    final d = int.parse(mdDt.group(2)!);
    final h = int.parse(mdDt.group(3)!);
    final min = int.parse(mdDt.group(4)!);
    if (m >= 1 && m <= 12 && d >= 1 && d <= 31 && h <= 23 && min <= 59) {
      return DateTime(
        fallback.year,
        m,
        d,
        h,
        min,
        mdDt.group(5) == null ? 0 : int.parse(mdDt.group(5)!),
      ).millisecondsSinceEpoch;
    }
  }

  final dayOnlyDt = RegExp(
    r'(?<!\d)(\d{1,2})日\s*(\d{1,2})(?:时|:)(\d{1,2})(?:分(?:\s*(\d{1,2})秒?)?|:(\d{1,2}))?',
  ).firstMatch(text);
  if (dayOnlyDt != null) {
    final d = int.parse(dayOnlyDt.group(1)!);
    final h = int.parse(dayOnlyDt.group(2)!);
    final min = int.parse(dayOnlyDt.group(3)!);
    final secRaw = dayOnlyDt.group(4) ?? dayOnlyDt.group(5);
    final sec = secRaw == null ? 0 : int.parse(secRaw);
    if (d >= 1 && d <= 31 && h <= 23 && min <= 59 && sec <= 59) {
      final sameMonth = DateTime(fallback.year, fallback.month, d, h, min, sec);
      if (sameMonth.month == fallback.month && sameMonth.day == d) {
        return sameMonth.millisecondsSinceEpoch;
      }
      final prevMonth = DateTime(
        fallback.year,
        fallback.month - 1,
        d,
        h,
        min,
        sec,
      );
      if (prevMonth.day == d) {
        return prevMonth.millisecondsSinceEpoch;
      }
    }
  }
  return fallbackNowMs;
}

(String?, String?) _extractAccountHints(
  String text,
  List<String> lines,
  String sourceApp,
) {
  String? a1;
  String? a2;

  final payMethod = RegExp(
    r'(?:支付方式|付款方式|扣款账户|交易方式|收款账户|入账账户)[：:\s]+([^\n，,。；;]+)',
  ).firstMatch(text);
  if (payMethod != null) {
    a1 = payMethod.group(1)!.trim();
    if (sourceApp == '微信' && a1 == '零钱') {
      a1 = '微信零钱';
    }
  }

  if (a1 == null) {
    final bankSms = RegExp(
      r'【([^】]{2,12}银行)】.*?(?:(?:尾号|末四位)(?:为|是)?|账户)\s*[*＊]*\s*(\d{4})(?!\d)',
    ).firstMatch(text);
    if (bankSms != null) {
      a1 = '${bankSms.group(1)}(${bankSms.group(2)})';
    } else {
      final tailOnly = RegExp(
        r'尾号(?:为|是)?\s*[*＊]*\s*(\d{4})(?!\d)(?:的?(?:银行卡|储蓄卡|借记卡|信用卡|卡))?',
      ).firstMatch(text);
      final bankHeader = RegExp(
        r'【([^】]{2,12}(?:银行|农信|信用社|信用卡|邮储))】',
      ).firstMatch(text);
      if (tailOnly != null && bankHeader != null) {
        a1 = '${bankHeader.group(1)}(${tailOnly.group(1)})';
      } else if (tailOnly != null) {
        a1 = '尾号${tailOnly.group(1)}';
      }
    }
  }

  final transferTo = RegExp(
    r'(?:向尾号|转入尾号|转至|提现到|提现至)[：:\s]*([^\n，,。；;0-9]*\d{4}|余额宝|零钱通|微信零钱|[^\n，,。；;]{2,12}(?:银行|储蓄卡|借记卡|一卡通)(?:[（(]\d{4}[)）])?)',
  ).firstMatch(text);
  if (transferTo != null) {
    a2 = transferTo.group(1)!.trim();
  }

  if (a1 == null) {
    if (text.contains('花呗')) {
      a1 = '花呗';
    } else if (text.contains('余额宝')) {
      a1 = '余额宝';
    } else if (text.contains('零钱通')) {
      a1 = '零钱通';
    } else if (sourceApp == '微信') {
      a1 = '微信零钱';
    } else if (sourceApp == '支付宝') {
      a1 = '支付宝';
    }
  }

  return (a1, a2);
}

const Set<String> _genericMerchantNoiseTokens = {
  '微信支付',
  '微信',
  '微信红包',
  '微信转账',
  '微信卡包',
  '微信会员',
  '微信运动',
  '微信游戏',
  '视频号',
  '支付宝',
  '支付宝通知',
  '支付宝卡包',
  '支付宝会员',
  '支付宝积分',
  '支付宝运动',
  '支付宝生活号',
  '卡包',
  '消费圈',
  '生活号',
  '芭芭农场',
  '蚂蚁森林',
  '蚂蚁庄园',
  '蚂蚁保',
  '菜鸟',
  '会员中心',
  '积分商城',
  '福利中心',
  '权益中心',
  '客服中心',
  '安全中心',
  '云闪付',
  '云闪付通知',
  '数字人民币',
  '抖音支付',
  '抖音月付',
  '京东支付',
  '美团支付',
  '多多支付',
  '自动识别',
  '短信',
  '支付助手',
  '玩赚中心',
  '消息通知',
  '消息中心',
  '交易提醒',
  '动账通知',
  '动账提醒',
  '消费提醒',
  '消费通知',
  '付款通知',
  '付款提醒',
  '收款通知',
  '收款提醒',
  '服务通知',
  '服务提醒',
  '账户通知',
  '账户变动提醒',
  '账单详情',
  '交易详情',
  '账单提醒',
  '还款提醒',
  '账单日提醒',
  '入账通知',
  '入账提醒',
  '扣款通知',
  '扣款提醒',
  '转账通知',
  '退款通知',
  '活动邀请',
  '任务达标提醒',
  '支付成功',
  '交易成功',
  '付款成功',
  '扣款成功',
  '消费成功',
  '收款成功',
  '转账成功',
  '退款成功',
  '还款成功',
  '充值成功',
  '提现成功',
  '入账成功',
  '到账成功',
  '已支付',
  '已付款',
  '已收款',
  '二维码收款到账',
  '收款到账',
};

final RegExp _compoundModuleStatusPattern = RegExp(
  r'^(?:支付助手|微信支付|微信|支付宝通知|支付宝|云闪付通知|云闪付|数字人民币|抖音支付|京东支付|美团支付|玩赚中心|消息通知|消息中心|交易提醒|动账通知|动账提醒|消费提醒|消费通知|付款通知|付款提醒|收款通知|收款提醒|服务通知|服务提醒|账户通知|账户变动提醒|账单提醒|还款提醒|入账通知|扣款通知|转账通知|退款通知)\s*[：:\-—·|]\s*(?:付款成功|支付成功|交易成功|扣款成功|消费成功|收款成功|收款到账|二维码收款到账|转账成功|退款成功|还款成功|充值成功|提现成功|入账成功|到账成功|已支付|已付款|已收款|消费提醒|动账提醒|动账通知|交易提醒|付款通知|收款通知|还款提醒|账单提醒|活动邀请|任务达标提醒|消息通知)$',
);

bool _isGenericTitleOrStatus(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return true;
  if (_genericMerchantNoiseTokens.contains(trimmed)) return true;
  if (_nonLedgerTitlePattern.hasMatch(trimmed)) return true;
  if (_compoundModuleStatusPattern.hasMatch(trimmed)) return true;
  final sep = RegExp(r'[：:\-—·|]').firstMatch(trimmed);
  if (sep != null) {
    final left = trimmed.substring(0, sep.start).trim();
    final right = trimmed.substring(sep.end).trim();
    if (_genericMerchantNoiseTokens.contains(left) &&
        _genericMerchantNoiseTokens.contains(right)) {
      return true;
    }
  }
  return false;
}

final RegExp _genericTransactionNarrativePattern = RegExp(
  r'^(?:你|您)?(?:刚)?(?:有一笔|发生一笔|完成一笔|新增一笔).*的?(?:支出|消费|付款|扣款|转出|收款|收入|入账|到账|退款).*$',
);

bool _isBankCardNarrativeWithoutMerchant(String line) {
  if (_genericTransactionNarrativePattern.hasMatch(line)) {
    return true;
  }
  if (RegExp(
    r'^(?:尊敬的[^，,：:]*[，,：:\s]*)?(?:您的?|本行)?(?:尾号|末四位|账户|卡号|借记卡|储蓄卡|信用卡|银行卡|活期账户|电子账户)',
  ).hasMatch(line)) {
    return true;
  }
  if (RegExp(
    r'(?:尾号|末四位|借记卡|储蓄卡|信用卡|银行卡).*(?:消费|付款|支付|扣款|支出|转出|转账|收款|收到|收入|入账|到账|存入|还款|提现|退回|退款)',
  ).hasMatch(line)) {
    return true;
  }
  final scrubbedLine = line
      .replaceAll(_scrubInterferencePattern, ' ')
      .replaceAll(_scrubSuffixCouponPattern, ' ');
  if (_periodicSummaryDigestPattern.hasMatch(line) ||
      _creditBillReminderPattern.hasMatch(line) ||
      _generalizedCouponOrFundPattern.hasMatch(scrubbedLine) ||
      _inventoryReminderPattern.hasMatch(line) ||
      _marketingOrLoanPromoPattern.hasMatch(line)) {
    return true;
  }
  return false;
}

final RegExp _inlineAmountTokenPattern = RegExp(
  r'(?:人民币|CNY|RMB)?\s*[+-]?\s*(?:[¥￥]\s*\d[\d,]*(?:\.\d+)?\s*元?|\d[\d,]*(?:\.\d+)?\s*元)',
);

final RegExp _edgeGenericPaymentPhrasePattern = RegExp(
  r'^(?:[\s：:，,。；;·\-—]|微信支付|微信|支付宝通知|支付宝|云闪付通知|云闪付|抖音支付|数字人民币|支付助手|二维码收款到账|收款到账|付款成功|支付成功|交易成功|扣款成功|收款成功|退款成功|还款成功|已自动还款|已还款|已原路退回|原路退回|付款金额|实付金额|消费金额|订单金额|交易金额|入账金额|支付金额|付款|实付|消费|支付|收款|扣款|入账|到账)+|(?:[\s：:，,。；;·\-—]|微信支付|微信|支付宝通知|支付宝|云闪付通知|云闪付|抖音支付|数字人民币|支付助手|二维码收款到账|收款到账|付款成功|支付成功|交易成功|扣款成功|收款成功|退款成功|还款成功|已自动还款|已还款|已原路退回|原路退回|付款金额|实付金额|消费金额|订单金额|交易金额|入账金额|支付金额|付款|实付|消费|支付|收款|扣款|入账|到账)+$',
);

String _extractMerchant(
  String text,
  List<String> lines, {
  required String? account1,
}) {
  final explicit = RegExp(
    r'(?:收款方|商户名称|商户|商品说明|交易对象|摘要)[：:\s]+([^\n，,。；;]+)',
  ).firstMatch(text);
  if (explicit != null) {
    final candidate = explicit.group(1)!.trim();
    if (candidate.isNotEmpty && !_isGenericTitleOrStatus(candidate)) {
      return candidate;
    }
  }

  final smsAt = RegExp(
    r'(?:(?<!正)在|于(?:\d{1,2}月)?\d{1,2}日(?:\s*\d{1,2}(?::|时)\d{1,2}分?)?在)([^\n，,。；;]{2,24}?)(?:消费|支付|扣款)',
  ).firstMatch(text);
  if (smsAt != null) {
    final candidate = smsAt.group(1)!.trim();
    if (candidate.isNotEmpty && !_isGenericTitleOrStatus(candidate)) {
      return candidate;
    }
  }

  final transferTarget = RegExp(
    r'向(?!您)([^\n，,。；;0-9]{1,16})转账',
  ).firstMatch(text);
  if (transferTarget != null) {
    return '转账给${transferTarget.group(1)!.trim()}';
  }

  for (final line in lines) {
    var cleaned = line.replaceAll(RegExp(r'^【[^】]+】'), '').trim();
    if (cleaned.isEmpty || _isGenericTitleOrStatus(cleaned)) continue;
    if (RegExp(
      r'^(?:[+-]?\s*(?:HK\$|US\$|[¥￥$€£])?\s*[+-]?\s*|(?:USD|HKD|EUR|GBP|JPY)\s+)\d[\d,]*(?:\.\d+)?\s*(?:元|美元|港币|港元|欧元|英镑|日元)?$',
      caseSensitive: false,
    ).hasMatch(cleaned)) {
      continue;
    }
    if (cleaned.replaceAll(_scrubInterferencePattern, '').trim().isEmpty) {
      continue;
    }
    if (RegExp(
      r'^(?:支付方式|付款方式|扣款账户|交易方式|收款账户|入账账户|交易时间|支付时间|创建时间|到账时间|订单号|交易单号|商户单号|当前状态|交易状态|账单分类|可用余额|账户余额|当前余额|余额|优惠|立减|随机立减|红包抵扣)',
    ).hasMatch(cleaned)) {
      continue;
    }
    if (account1 != null && cleaned == account1) continue;
    if (_isBankCardNarrativeWithoutMerchant(cleaned)) continue;

    if (_inlineAmountTokenPattern.hasMatch(cleaned)) {
      cleaned = cleaned
          .replaceAll(_scrubInterferencePattern, ' ')
          .replaceAll(_scrubSuffixCouponPattern, ' ')
          .replaceAll(_inlineAmountTokenPattern, ' ')
          .replaceAll(_edgeGenericPaymentPhrasePattern, '')
          .trim();
      if (cleaned.isEmpty ||
          _isGenericTitleOrStatus(cleaned) ||
          _isBankCardNarrativeWithoutMerchant(cleaned)) {
        continue;
      }
      if (account1 != null && cleaned == account1) continue;
    }

    if (cleaned.length <= 40) return cleaned;
    return cleaned.substring(0, 40);
  }
  return '';
}

String? _inferCategoryKeyword(String merchant, String fullText) {
  final combined = '$merchant $fullText';
  if (RegExp(
    r'咖啡|瑞幸|星巴克|美团外卖|饿了么|餐饮|麦当劳|肯德基|奶茶|喜茶|霸王茶姬|早餐|午餐|晚餐|食堂|火锅',
  ).hasMatch(combined)) {
    return '餐饮';
  }
  if (RegExp(r'地铁|公交|滴滴|打车|出行|高铁|12306|停车|加油|交通').hasMatch(combined)) {
    return '交通';
  }
  if (RegExp(r'超市|便利店|全家|罗森|7-11|沃尔玛|山姆|盒马|京东|淘宝|拼多多|购物').hasMatch(combined)) {
    return '购物';
  }
  if (RegExp(r'话费|流量|中国移动|中国联通|中国电信|宽带').hasMatch(combined)) {
    return '话费';
  }
  if (RegExp(r'医院|药房|药店|门诊|医保|医疗').hasMatch(combined)) {
    return '医疗';
  }
  if (RegExp(r'工资|代发工资|薪资').hasMatch(combined)) {
    return '工资';
  }
  return null;
}
