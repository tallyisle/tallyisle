import 'dart:convert';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../ledger/asset_json.dart' show CreditInfo;
import '../model/codes.dart';

/// Exchange rates as stored in the `currency` table: `rate_to_anchor` is the
/// amount of that currency per 1 anchor (base) unit (1 USD = 8 CNY -> 0.125).
final class RateTable {
  RateTable(Map<String, String> rates, {this.base = 'CNY'})
    : _rates = {
        for (final e in rates.entries)
          if (normalizeCurrency(e.key) != null)
            normalizeCurrency(e.key)!: DecimalValue.parse(e.value),
      };

  /// Builds a [RateTable] from `currency` table rows, accepting any currency
  /// (regardless of `enable`) that carries a valid decimal `rate_to_anchor`.
  /// Non-positive rates remain in the table so read-side [convert] honours
  /// `docs/modules/asset-overview.md` R3 (`0`), while write-side [hasValidPositiveRate],
  /// [requireValidRate], and [convertStrict] reject missing, corrupt, and
  /// `<= 0` rates explicitly.
  factory RateTable.usable(
    Iterable<({String code, String rateToAnchor})> rows, {
    String base = 'CNY',
  }) {
    final normBase = normalizeCurrency(base) ?? 'CNY';
    final map = <String, String>{normBase: '1'};
    for (final row in rows) {
      final code = normalizeCurrency(row.code);
      if (code == null) continue;
      final trimmed = row.rateToAnchor.trim();
      if (trimmed.isEmpty) continue;
      try {
        final parsed = DecimalValue.parse(trimmed);
        if (code == normBase && parsed.coefficient <= BigInt.zero) {
          map[code] = '1';
        } else {
          map[code] = trimmed;
        }
      } on Failure {
        // Skip corrupt rate strings so strict write entrypoints reject them.
      }
    }
    return RateTable(map, base: normBase);
  }

  final String base;
  final Map<String, DecimalValue> _rates;

  /// Returns `true` when [code] is the base currency (with an implicit or
  /// positive rate) or has an explicit strictly positive `rate_to_anchor`.
  bool hasValidPositiveRate(String? code) {
    final normBase = normalizeCurrency(base) ?? 'CNY';
    final c = normalizeCurrency(code) ?? normBase;
    if (c == normBase) {
      final r = _rates[c];
      return r == null || r.coefficient > BigInt.zero;
    }
    final r = _rates[c];
    return r != null && r.coefficient > BigInt.zero;
  }

  /// Ensures [code] has a valid positive exchange rate, throwing a
  /// user-facing [FailureCode.validation] error when missing or `<= 0`.
  void requireValidRate(String? code) {
    final normBase = normalizeCurrency(base) ?? 'CNY';
    final c = normalizeCurrency(code) ?? normBase;
    if (!hasValidPositiveRate(c)) {
      throw Failure(FailureCode.validation, '请先设置 $c 的有效汇率');
    }
  }

  /// Strict write-side conversion:
  /// - Rejects missing or `<= 0` rates for either [from] or [to].
  /// - When [requirePositiveWhenNonZero] is true and `minor != 0`, rejects
  ///   cross-currency conversions that round down to `0.00`.
  BigInt convertStrict(
    BigInt minor,
    String? from,
    String? to, {
    bool requirePositiveWhenNonZero = true,
  }) {
    final normBase = normalizeCurrency(base) ?? 'CNY';
    final src = normalizeCurrency(from) ?? normBase;
    final dst = normalizeCurrency(to) ?? normBase;
    requireValidRate(src);
    requireValidRate(dst);
    if (src == dst || minor == BigInt.zero) return minor;
    final s = _rates[src] ?? DecimalValue(BigInt.one, 0);
    final d = _rates[dst] ?? DecimalValue(BigInt.one, 0);
    final numerator = minor * d.coefficient * powerOfTen(s.scale);
    final denominator = s.coefficient * powerOfTen(d.scale);
    final converted = divideRounded(
      numerator,
      denominator,
      RoundingMode.halfUp,
    );
    if (requirePositiveWhenNonZero && converted == BigInt.zero) {
      throw const Failure(
        FailureCode.validation,
        '跨币种折算后入账金额过小（0.00），请调整金额或汇率',
      );
    }
    return converted;
  }

  /// Converts [minor] from [from] to [to] with HALF_UP to 2 decimals.
  /// Same/blank currency or a missing rate falls back to 1:1 and is reported
  /// through [missing]; a non-positive source rate yields 0 (docs/modules/asset-overview.md R3).
  BigInt convert(
    BigInt minor,
    String? from,
    String to, {
    Set<String>? missing,
  }) {
    final normBase = normalizeCurrency(base) ?? 'CNY';
    final src = normalizeCurrency(from) ?? normBase;
    final dst = normalizeCurrency(to) ?? normBase;
    if (src == dst || minor == BigInt.zero) return minor;
    final s =
        _rates[src] ?? (src == normBase ? DecimalValue(BigInt.one, 0) : null);
    final d =
        _rates[dst] ?? (dst == normBase ? DecimalValue(BigInt.one, 0) : null);
    if (s == null || d == null) {
      missing?.add(s == null ? src : dst);
      return minor;
    }
    if (s.coefficient <= BigInt.zero) return BigInt.zero;
    // minor * d / s, both rates exact decimals.
    final numerator = minor * d.coefficient * powerOfTen(s.scale);
    final denominator = s.coefficient * powerOfTen(d.scale);
    return divideRounded(numerator, denominator, RoundingMode.halfUp);
  }
}

/// P-02 (docs/modules/asset-overview.md R3): currency codes are compared trimmed and upper-cased.
String? normalizeCurrency(String? code) {
  final c = code?.trim().toUpperCase();
  return c == null || c.isEmpty ? null : c;
}

/// Account data needed by the overview.
final class OverviewAccount {
  const OverviewAccount({
    required this.id,
    required this.type,
    this.subType = -1,
    required this.balanceMinor,
    required this.isEffectiveAsset,
    this.status = AssetStatus.active,
    this.currency,
    this.creditInfo,
  });
  final int id;
  final int type;
  final int subType;
  final BigInt balanceMinor;
  final int isEffectiveAsset;
  final int status;
  final String? currency;
  final String? creditInfo;

  /// Inclusion gate: `type == 4 ? !eff : eff` (ledger-catalog §3).
  bool get counted =>
      type == AssetType.debt ? isEffectiveAsset == 0 : isEffectiveAsset == 1;
}

final class AssetOverview {
  const AssetOverview({
    required this.totalAsset,
    required this.totalLiabilities,
    required this.totalInstallment,
    required this.missingRates,
  });
  final BigInt totalAsset;
  final BigInt totalLiabilities;
  final BigInt totalInstallment;
  final Set<String> missingRates;
  BigInt get netAsset => totalAsset - totalLiabilities;
}

/// Uncredited installment amount of a credit card (docs/modules/asset-overview.md R4):
/// `inst` present -> Σ(b + i) regardless of cb/ci; `inst == []` -> 0;
/// only when `inst` is absent the legacy `installment` value is used.
/// Amounts inside our JSON are minor-unit strings.
BigInt uncreditedInstallment(String? creditInfoJson) {
  if (creditInfoJson == null || creditInfoJson.isEmpty) return BigInt.zero;
  final Object? decoded;
  try {
    decoded = jsonDecode(creditInfoJson);
  } on FormatException {
    return BigInt.zero;
  }
  if (decoded is! Map) return BigInt.zero;
  BigInt minor(Object? v) => v is String
      ? (BigInt.tryParse(v) ?? BigInt.zero)
      : (v is int ? BigInt.from(v) : BigInt.zero);
  final inst = decoded['inst'];
  if (inst is List) {
    var total = BigInt.zero;
    for (final item in inst) {
      if (item is Map) total += minor(item['b']) + minor(item['i']);
    }
    return total;
  }
  return minor(decoded['installment']);
}

/// Net worth summary (docs/modules/asset-overview.md R2..R5). The caller has
/// already selected the candidate accounts for the current book (R1).
AssetOverview computeAssetOverview(
  Iterable<OverviewAccount> accounts,
  RateTable rates,
) {
  var asset = BigInt.zero, liabilities = BigInt.zero, installment = BigInt.zero;
  final missing = <String>{};
  for (final a in accounts) {
    if (a.status != AssetStatus.active) continue;
    var balance = a.balanceMinor;
    if (a.type == AssetType.debt) {
      // R2: debts with a currency are pre-converted; settled or non-positive -> 0.
      if (normalizeCurrency(a.currency) != null) {
        balance = rates.convert(
          balance,
          a.currency,
          rates.base,
          missing: missing,
        );
        if (a.status == AssetStatus.settled || balance <= BigInt.zero) {
          balance = BigInt.zero;
        }
      }
    }
    if (!a.counted) continue;
    if (a.type != AssetType.debt) {
      balance = rates.convert(
        balance,
        a.currency,
        rates.base,
        missing: missing,
      );
    }
    if (a.type == AssetType.credit) {
      final inst = rates.convert(
        uncreditedInstallment(a.creditInfo),
        a.currency,
        rates.base,
        missing: missing,
      );
      installment += inst;
      liabilities += inst;
    }
    final borrowed =
        a.type == AssetType.debt && a.subType == AssetType.debtBorrow;
    if (borrowed) {
      if (balance > BigInt.zero) {
        liabilities += balance;
      } else {
        asset += -balance;
      }
    } else {
      if (balance > BigInt.zero) {
        asset += balance;
      } else {
        liabilities += -balance;
      }
    }
  }
  return AssetOverview(
    totalAsset: asset,
    totalLiabilities: liabilities,
    totalInstallment: installment,
    missingRates: missing,
  );
}

/// `ti_preference` key storing local display & grouping preferences for `/assets`.
const String prefKeyAssetListDisplayPrefs = 'asset_list_display_prefs';

/// Canonical asset group keys on `/assets`.
const List<String> kStandardAssetGroupKeys = <String>[
  'normal',
  'credit',
  'debts',
];

/// Normalizes an arbitrary group key sequence into a deterministic permutation
/// of [kStandardAssetGroupKeys] (`['normal', 'credit', 'debts']`), filtering
/// out unknown keys, removing duplicates, and appending any missing standard
/// groups in canonical order.
List<String> normalizeAssetGroupOrder(Iterable<Object?>? raw) {
  final result = <String>[];
  if (raw != null) {
    for (final item in raw) {
      if (item is! String) continue;
      final key = item.trim();
      if (kStandardAssetGroupKeys.contains(key) && !result.contains(key)) {
        result.add(key);
      }
    }
  }
  for (final std in kStandardAssetGroupKeys) {
    if (!result.contains(std)) {
      result.add(std);
    }
  }
  return List<String>.unmodifiable(result);
}

Set<String> _normalizeCollapsedGroups(Iterable<Object?>? raw) {
  if (raw == null) return const <String>{};
  final set = <String>{};
  for (final item in raw) {
    if (item is! String) continue;
    final key = item.trim();
    if (kStandardAssetGroupKeys.contains(key)) {
      set.add(key);
    }
  }
  return Set<String>.unmodifiable(set);
}

Set<int> _normalizeHiddenAssetIds(Iterable<Object?>? raw) {
  if (raw == null) return const <int>{};
  final set = <int>{};
  for (final item in raw) {
    final id = switch (item) {
      final int v => v,
      final String s => int.tryParse(s.trim()),
      _ => null,
    };
    if (id != null && id > 0) {
      set.add(id);
    }
  }
  return Set<int>.unmodifiable(set);
}

/// Local display preferences for the Assets overview page (`/assets`), stored
/// as JSON under [prefKeyAssetListDisplayPrefs] in `ti_preference`.
final class AssetListDisplayPrefs {
  factory AssetListDisplayPrefs({
    Iterable<String>? groupOrder,
    Iterable<String>? collapsedGroups,
    Iterable<int>? hiddenAmountAssetIds,
    bool hideOverviewHeader = false,
    bool collapseZeroBalanceAssets = false,
  }) {
    return AssetListDisplayPrefs._(
      groupOrder: normalizeAssetGroupOrder(groupOrder),
      collapsedGroups: _normalizeCollapsedGroups(collapsedGroups),
      hiddenAmountAssetIds: _normalizeHiddenAssetIds(hiddenAmountAssetIds),
      hideOverviewHeader: hideOverviewHeader,
      collapseZeroBalanceAssets: collapseZeroBalanceAssets,
    );
  }

  const AssetListDisplayPrefs._({
    required this.groupOrder,
    required this.collapsedGroups,
    required this.hiddenAmountAssetIds,
    required this.hideOverviewHeader,
    required this.collapseZeroBalanceAssets,
  });

  static const AssetListDisplayPrefs defaults = AssetListDisplayPrefs._(
    groupOrder: kStandardAssetGroupKeys,
    collapsedGroups: <String>{},
    hiddenAmountAssetIds: <int>{},
    hideOverviewHeader: false,
    collapseZeroBalanceAssets: false,
  );

  final List<String> groupOrder;
  final Set<String> collapsedGroups;
  final Set<int> hiddenAmountAssetIds;
  final bool hideOverviewHeader;
  final bool collapseZeroBalanceAssets;

  bool get hasCustomHiddenAmounts =>
      hideOverviewHeader || hiddenAmountAssetIds.isNotEmpty;

  bool isGroupCollapsed(String groupKey) => collapsedGroups.contains(groupKey);

  bool isOverviewHeaderHidden({required bool globalHideAssetMoney}) =>
      globalHideAssetMoney || hideOverviewHeader;

  bool isAssetAmountHidden(int assetId, {required bool globalHideAssetMoney}) =>
      globalHideAssetMoney || hiddenAmountAssetIds.contains(assetId);

  static AssetListDisplayPrefs parse(String? rawJson) {
    if (rawJson == null || rawJson.trim().isEmpty) {
      return defaults;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(rawJson);
    } on FormatException {
      return defaults;
    }
    if (decoded is! Map) return defaults;

    final rawOrder = decoded['groupOrder'];
    final rawCollapsed = decoded['collapsedGroups'];
    final rawHiddenIds = decoded['hiddenAmountAssetIds'];
    final rawHideHeader = decoded['hideOverviewHeader'];
    final rawCollapseZero = decoded['collapseZeroBalanceAssets'];

    final hideHeader = switch (rawHideHeader) {
      final bool b => b,
      final int n => n != 0,
      _ => false,
    };
    final collapseZero = switch (rawCollapseZero) {
      final bool b => b,
      final int n => n != 0,
      _ => false,
    };

    return AssetListDisplayPrefs._(
      groupOrder: normalizeAssetGroupOrder(
        rawOrder is Iterable ? rawOrder : null,
      ),
      collapsedGroups: _normalizeCollapsedGroups(
        rawCollapsed is Iterable ? rawCollapsed : null,
      ),
      hiddenAmountAssetIds: _normalizeHiddenAssetIds(
        rawHiddenIds is Iterable ? rawHiddenIds : null,
      ),
      hideOverviewHeader: hideHeader,
      collapseZeroBalanceAssets: collapseZero,
    );
  }

  AssetListDisplayPrefs copyWith({
    Iterable<String>? groupOrder,
    Iterable<String>? collapsedGroups,
    Iterable<int>? hiddenAmountAssetIds,
    bool? hideOverviewHeader,
    bool? collapseZeroBalanceAssets,
  }) {
    return AssetListDisplayPrefs(
      groupOrder: groupOrder ?? this.groupOrder,
      collapsedGroups: collapsedGroups ?? this.collapsedGroups,
      hiddenAmountAssetIds: hiddenAmountAssetIds ?? this.hiddenAmountAssetIds,
      hideOverviewHeader: hideOverviewHeader ?? this.hideOverviewHeader,
      collapseZeroBalanceAssets:
          collapseZeroBalanceAssets ?? this.collapseZeroBalanceAssets,
    );
  }

  AssetListDisplayPrefs toggleGroupCollapsed(String groupKey) {
    if (!kStandardAssetGroupKeys.contains(groupKey)) return this;
    final next = Set<String>.of(collapsedGroups);
    if (!next.remove(groupKey)) {
      next.add(groupKey);
    }
    return copyWith(collapsedGroups: next);
  }

  AssetListDisplayPrefs toggleAssetHidden(int assetId) {
    if (assetId <= 0) return this;
    final next = Set<int>.of(hiddenAmountAssetIds);
    if (!next.remove(assetId)) {
      next.add(assetId);
    }
    return copyWith(hiddenAmountAssetIds: next);
  }

  AssetListDisplayPrefs showAllAmounts() =>
      copyWith(hideOverviewHeader: false, hiddenAmountAssetIds: const <int>{});

  Map<String, Object?> toJson() {
    final sortedCollapsed = collapsedGroups.toList()..sort();
    final sortedHiddenIds = hiddenAmountAssetIds.toList()..sort();
    return <String, Object?>{
      'groupOrder': groupOrder,
      'collapsedGroups': sortedCollapsed,
      'hiddenAmountAssetIds': sortedHiddenIds,
      'hideOverviewHeader': hideOverviewHeader,
      'collapseZeroBalanceAssets': collapseZeroBalanceAssets,
    };
  }

  String encode() => jsonEncode(toJson());

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! AssetListDisplayPrefs) return false;
    if (hideOverviewHeader != other.hideOverviewHeader ||
        collapseZeroBalanceAssets != other.collapseZeroBalanceAssets ||
        groupOrder.length != other.groupOrder.length ||
        collapsedGroups.length != other.collapsedGroups.length ||
        hiddenAmountAssetIds.length != other.hiddenAmountAssetIds.length) {
      return false;
    }
    for (var i = 0; i < groupOrder.length; i++) {
      if (groupOrder[i] != other.groupOrder[i]) return false;
    }
    return collapsedGroups.containsAll(other.collapsedGroups) &&
        hiddenAmountAssetIds.containsAll(other.hiddenAmountAssetIds);
  }

  @override
  int get hashCode => Object.hash(
    Object.hashAll(groupOrder),
    Object.hashAll(collapsedGroups.toList()..sort()),
    Object.hashAll(hiddenAmountAssetIds.toList()..sort()),
    hideOverviewHeader,
    collapseZeroBalanceAssets,
  );
}

/// Returns `true` when the global/book net-worth, total-asset, and
/// total-liability summary must be masked as `'***'`.
///
/// Anti-deduction rule (`docs/modules/asset-overview.md` R6, `A-03`):
/// Masked whenever global [hideAssetMoney] is enabled, [hideOverviewHeader] is
/// enabled, OR **any** active counted account in [accounts] has its ID in
/// [hiddenAmountAssetIds] (preventing subtraction from revealing the hidden
/// account's balance).
bool shouldMaskAssetOverviewSummary({
  required Iterable<OverviewAccount> accounts,
  required bool hideAssetMoney,
  required bool hideOverviewHeader,
  required Set<int> hiddenAmountAssetIds,
}) {
  if (hideAssetMoney || hideOverviewHeader) return true;
  if (hiddenAmountAssetIds.isEmpty) return false;
  for (final a in accounts) {
    if (a.status == AssetStatus.active &&
        a.counted &&
        hiddenAmountAssetIds.contains(a.id)) {
      return true;
    }
  }
  return false;
}

/// Returns `true` when a group header subtotal must be masked as `'***'`.
///
/// Anti-deduction rule (`docs/modules/asset-overview.md` R6):
/// Masked whenever global [hideAssetMoney] is enabled OR **any** active account
/// in the group has its ID in [hiddenAmountAssetIds] (preventing subtraction
/// from revealing the hidden account's balance).
bool shouldMaskAssetGroupSubtotal({
  required Iterable<int> activeGroupAssetIds,
  required bool hideAssetMoney,
  required Set<int> hiddenAmountAssetIds,
}) {
  if (hideAssetMoney) return true;
  if (hiddenAmountAssetIds.isEmpty) return false;
  for (final id in activeGroupAssetIds) {
    if (hiddenAmountAssetIds.contains(id)) return true;
  }
  return false;
}

/// Computes the base-currency net subtotal (in integer minor units, `BigInt`)
/// for an asset group using [RateTable.convert] (`HALF_UP`, zero `double`).
///
/// Reuses [computeAssetOverview] per-account net-worth rules so the sum of all
/// three active group subtotals (`normal + credit + debts`) equals `netAsset`.
BigInt computeAssetGroupSubtotalMinor(
  Iterable<OverviewAccount> groupAccounts,
  RateTable rates,
) {
  return computeAssetOverview(groupAccounts, rates).netAsset;
}

/// Formats an asset group's base-currency net subtotal, returning `'***'` when
/// [shouldMaskAssetGroupSubtotal] applies, or 2-decimal `Money` string otherwise.
String formatAssetGroupSubtotal({
  required Iterable<OverviewAccount> groupAccounts,
  required RateTable rates,
  required bool hideAssetMoney,
  required Set<int> hiddenAmountAssetIds,
}) {
  final active = groupAccounts
      .where((a) => a.status == AssetStatus.active)
      .toList(growable: false);
  if (shouldMaskAssetGroupSubtotal(
    activeGroupAssetIds: active.map((a) => a.id),
    hideAssetMoney: hideAssetMoney,
    hiddenAmountAssetIds: hiddenAmountAssetIds,
  )) {
    return '***';
  }
  final subtotalMinor = computeAssetGroupSubtotalMinor(active, rates);
  return Money.minor(subtotalMinor).decimal;
}

/// Propagates [baseMaskedAssetIds] transitively across shared-limit credit
/// pools (`share_amt_asset`), covering primary <-> supplementary, peer
/// supplementary (`S1 <-> M <-> S2`), and multi-hop or cyclic links regardless
/// of asset ID ordering (`[P1-09.1/2]`).
Set<int> propagateSharedCreditPoolMaskedAssetIds({
  required Set<int> baseMaskedAssetIds,
  required Iterable<({int id, int type, int status, String? creditInfo})>
  accounts,
}) {
  final effective = <int>{...baseMaskedAssetIds};
  final edges = <(int, int)>[];
  for (final a in accounts) {
    if (a.status == AssetStatus.hidden) {
      effective.add(a.id);
    }
    if (a.type != AssetType.credit) continue;
    try {
      final masterId = CreditInfo.parse(a.creditInfo).sharedLimitAssetId;
      if (masterId != null && masterId > 0 && masterId != a.id) {
        edges.add((a.id, masterId));
      }
    } catch (_) {}
  }
  if (effective.isEmpty || edges.isEmpty) return effective;
  var changed = true;
  while (changed) {
    changed = false;
    for (final (childId, masterId) in edges) {
      if (effective.contains(masterId) && effective.add(childId)) {
        changed = true;
      }
      if (effective.contains(childId) && effective.add(masterId)) {
        changed = true;
      }
    }
  }
  return effective;
}
