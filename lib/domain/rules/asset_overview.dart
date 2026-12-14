import 'dart:convert';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../ledger/asset_json.dart'
    show CreditDebtAllocationMode, CreditInfo, endOfMonthDay, unsetDay;
import '../ledger/record_extra.dart';
import '../ledger/record_relations.dart';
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
  'deposits',
];

/// Normalizes an arbitrary group key sequence into a deterministic permutation
/// of [kStandardAssetGroupKeys] (`['normal', 'credit', 'debts', 'deposits']`), filtering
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

// ===========================================================================
// Shared-limit topology sanitization & single-source credit cycle kernel
// (Pure Dart, zero IO / Flutter / double; shared across credit_cycle.dart,
// reminder_rules.dart, data_health_rules.dart, and cloud_sync_merge_rules.dart)
// ===========================================================================

/// Lightweight account node projection for shared-limit topology validation
/// and convergence (`docs/modules/credit-account.md` R6).
final class SharedTopologyNode {
  const SharedTopologyNode({
    required this.id,
    required this.type,
    this.status = AssetStatus.active,
    this.sharedLimitAssetId,
  });

  final int id;
  final int type;
  final int status;
  final int? sharedLimitAssetId;
}

/// Converges arbitrary `share_amt_asset` pointers (including dangling targets,
/// non-credit targets, self-references, concurrent offline mutual cycles
/// `A <-> B`, and multi-hop chains `C -> B -> A`) into a deterministic
/// single-level acyclic forest (`docs/modules/credit-account.md` R6,
/// `docs/modules/cloud-sync-and-s3.md` R5.4):
///
/// 1. Drops `share_amt_asset` on non-credit accounts, `<= 0`, self-links, and
///    links pointing to missing or non-credit accounts.
/// 2. For any pure cycle (`A <-> B` or `k`-cycle), elects `min(cycleIds)` as
///    primary (`null`) and points the other cycle members directly to `rootId`.
/// 3. Detaches any multi-hop secondary link (`C -> B` where `B` itself points
///    to a valid primary `A`), resetting `C` to independent (`null`) rather
///    than silently merging `C` into `A`'s credit pool.
Map<int, int?> sanitizeSharedLimitTopology(Iterable<SharedTopologyNode> nodes) {
  final list = nodes.toList(growable: false);
  final byId = <int, SharedTopologyNode>{for (final n in list) n.id: n};
  final rawParent = <int, int?>{};

  for (final n in list) {
    if (n.type != AssetType.credit) {
      rawParent[n.id] = null;
      continue;
    }
    final p = n.sharedLimitAssetId;
    if (p == null || p <= 0 || p == n.id) {
      rawParent[n.id] = null;
      continue;
    }
    final target = byId[p];
    if (target == null || target.type != AssetType.credit) {
      rawParent[n.id] = null;
      continue;
    }
    rawParent[n.id] = p;
  }

  // Detect directed cycles in the out-degree <= 1 functional graph.
  final visitState = <int, int>{}; // 1 = visiting, 2 = done
  final cycleOverrides = <int, int?>{};

  for (final n in list) {
    final startId = n.id;
    if ((visitState[startId] ?? 0) != 0) continue;
    final path = <int>[];
    final indexInPath = <int, int>{};
    int? curr = startId;

    while (curr != null && (visitState[curr] ?? 0) == 0) {
      visitState[curr] = 1;
      indexInPath[curr] = path.length;
      path.add(curr);
      curr = rawParent[curr];
    }

    if (curr != null && visitState[curr] == 1) {
      final cycleStart = indexInPath[curr]!;
      final cycleIds = path.sublist(cycleStart);
      if (cycleIds.length >= 2) {
        var rootId = cycleIds.first;
        for (final cid in cycleIds) {
          if (cid < rootId) rootId = cid;
        }
        cycleOverrides[rootId] = null;
        for (final cid in cycleIds) {
          if (cid != rootId) {
            cycleOverrides[cid] = rootId;
          }
        }
      }
    }

    for (final visited in path) {
      visitState[visited] = 2;
    }
  }

  for (final entry in cycleOverrides.entries) {
    rawParent[entry.key] = entry.value;
  }

  // Enforce single-level depth: if `p` itself is a supplementary card, detach
  // the multi-hop child back to independent (`null`).
  final sanitized = <int, int?>{};
  for (final n in list) {
    final p = rawParent[n.id];
    if (p == null) {
      sanitized[n.id] = null;
    } else if (rawParent[p] != null) {
      sanitized[n.id] = null;
    } else {
      sanitized[n.id] = p;
    }
  }
  return sanitized;
}

/// Plain Dart model of a record touching a credit account
/// (`docs/modules/credit-account.md` R3, R4).
final class CreditCardRecord {
  const CreditCardRecord({
    required this.id,
    required this.recordTime,
    required this.type,
    this.subType = RecordDirection.none,
    required this.moneyMinor,
    this.discountMinor,
    this.assetId,
    this.fromAssetId,
    this.toAssetId,
    this.excludeBudget = false,
    this.excludeExIn = false,
    this.installment,
    this.currencySnapshot,
    this.relations,
  });

  final String id;
  final int recordTime; // epoch milliseconds
  final int type;
  final int subType;
  final BigInt moneyMinor;
  final BigInt? discountMinor;
  final int? assetId;
  final int? fromAssetId;
  final int? toAssetId;
  final bool excludeBudget;
  final bool excludeExIn;
  final String? installment;
  final CurrencySnapshot? currencySnapshot;
  final RecordRelations? relations;

  /// Converted minor units for this card (`docs/modules/credit-account.md` R3).
  BigInt amountForCard(int cardId) {
    if (type == RecordType.transfer && fromAssetId == cardId) {
      return currencySnapshot?.sourceGross ?? moneyMinor;
    }
    if (type == RecordType.transfer && toAssetId == cardId) {
      if (currencySnapshot != null &&
          currencySnapshot!.isValid &&
          currencySnapshot!.assetNet != null) {
        return currencySnapshot!.assetNet!;
      }
      final disc = discountMinor != null && discountMinor! > BigInt.zero
          ? discountMinor!
          : BigInt.zero;
      return moneyMinor + disc;
    }
    return currencySnapshot?.assetNet ?? moneyMinor;
  }

  /// Forward balance delta applied to [cardId]'s `balance_minor` by this record
  /// (aligned 1:1 with `balanceEffects` and `reconciliation.dart` `recordForwardDelta`).
  BigInt forwardBalanceDeltaForCard(int cardId) {
    final netAmt =
        (currencySnapshot != null &&
            currencySnapshot!.isValid &&
            currencySnapshot!.assetNet != null)
        ? currencySnapshot!.assetNet!
        : moneyMinor;

    switch (type) {
      case RecordType.expense:
      case RecordType.installmentPrincipal:
        return assetId == cardId ? -netAmt : BigInt.zero;
      case RecordType.fee:
        final feeAssetId = (assetId != null && assetId != noRef)
            ? assetId
            : fromAssetId;
        return feeAssetId == cardId ? -netAmt : BigInt.zero;
      case RecordType.income:
      case RecordType.depositInterest:
        return assetId == cardId ? netAmt : BigInt.zero;
      case RecordType.reimburseReceipt:
        final receiptAssetId = (assetId != null && assetId != noRef)
            ? assetId
            : toAssetId;
        return receiptAssetId == cardId ? netAmt : BigInt.zero;
      case RecordType.transfer:
        if (fromAssetId == toAssetId) return BigInt.zero;
        if (fromAssetId == cardId) {
          return -(currencySnapshot?.sourceGross ?? moneyMinor);
        }
        if (toAssetId == cardId) {
          return amountForCard(cardId);
        }
        return BigInt.zero;
      case RecordType.reimbursable:
        final payerId = (fromAssetId != null && fromAssetId != noRef)
            ? fromAssetId
            : assetId;
        return payerId == cardId ? -netAmt : BigInt.zero;
      case RecordType.balanceAdjust:
        final targetId = (fromAssetId != null && fromAssetId != noRef)
            ? fromAssetId
            : assetId;
        return targetId == cardId ? moneyMinor : BigInt.zero;
      case RecordType.borrowIn:
      case RecordType.collect:
        return toAssetId == cardId ? netAmt : BigInt.zero;
      case RecordType.lendOut:
      case RecordType.repay:
        return fromAssetId == cardId ? -netAmt : BigInt.zero;
      case RecordType.debtInterest:
        if (subType == RecordDirection.expense && fromAssetId == cardId) {
          return -netAmt;
        }
        if (subType == RecordDirection.income && toAssetId == cardId) {
          return netAmt;
        }
        return BigInt.zero;
      case RecordType.reimburseDiff:
        if (assetId == cardId) {
          if (subType == RecordDirection.expense) return -netAmt;
          if (subType == RecordDirection.income) return netAmt;
        }
        return BigInt.zero;
      case RecordType.advanceIncome:
      case RecordType.advanceExpense:
      case RecordType.billInstallment:
      default:
        return BigInt.zero;
    }
  }
}

/// Returns the number of days in [month] of [year].
int daysInMonth(int year, int month) => DateTime(year, month + 1, 0).day;

/// Clamps [billDay] to the valid day range in [year]/[month] (R1).
/// [endOfMonthDay] (-2) evaluates to the last day of the month.
int anchorDay(int year, int month, int billDay) {
  final last = daysInMonth(year, month);
  if (billDay == endOfMonthDay) return last;
  if (billDay > last) return last;
  if (billDay < 1) return 1;
  return billDay;
}

int _clampRepaymentDayInMonth(int repaymentDay, int year, int month) {
  final lastDay = daysInMonth(year, month);
  if (repaymentDay == endOfMonthDay) return lastDay;
  if (repaymentDay > lastDay) return lastDay;
  if (repaymentDay < 1) return 1;
  return repaymentDay;
}

/// Calculates the safe repayment due date for a given [statementDate]
/// (`docs/modules/credit-account.md` R1, R2).
DateTime computeDueDate({
  required DateTime statementDate,
  required int repaymentDay,
  required bool repaymentAfterBillDay,
}) {
  if (repaymentAfterBillDay) {
    final offset = repaymentDay > 0 ? repaymentDay : 0;
    return DateTime(
      statementDate.year,
      statementDate.month,
      statementDate.day + offset,
    );
  }

  final lastDayOfStmtMonth = daysInMonth(
    statementDate.year,
    statementDate.month,
  );
  final isEndOfMonthStmt = statementDate.day >= lastDayOfStmtMonth;

  if (repaymentDay == endOfMonthDay) {
    if (isEndOfMonthStmt) {
      final nextYear = statementDate.month == 12
          ? statementDate.year + 1
          : statementDate.year;
      final nextMonth = statementDate.month == 12 ? 1 : statementDate.month + 1;
      final lastDay = daysInMonth(nextYear, nextMonth);
      return DateTime(nextYear, nextMonth, lastDay);
    } else {
      return DateTime(
        statementDate.year,
        statementDate.month,
        lastDayOfStmtMonth,
      );
    }
  }

  if (repaymentDay <= statementDate.day) {
    final nextYear = statementDate.month == 12
        ? statementDate.year + 1
        : statementDate.year;
    final nextMonth = statementDate.month == 12 ? 1 : statementDate.month + 1;
    final clamped = _clampRepaymentDayInMonth(
      repaymentDay,
      nextYear,
      nextMonth,
    );
    return DateTime(nextYear, nextMonth, clamped);
  } else {
    final clamped = _clampRepaymentDayInMonth(
      repaymentDay,
      statementDate.year,
      statementDate.month,
    );
    if (clamped <= statementDate.day) {
      final nextYear = statementDate.month == 12
          ? statementDate.year + 1
          : statementDate.year;
      final nextMonth = statementDate.month == 12 ? 1 : statementDate.month + 1;
      final nextClamped = _clampRepaymentDayInMonth(
        repaymentDay,
        nextYear,
        nextMonth,
      );
      return DateTime(nextYear, nextMonth, nextClamped);
    }
    return DateTime(statementDate.year, statementDate.month, clamped);
  }
}

/// Calculates the safe repayment due date (and optional range end date) for a
/// given [statementDate] (R2).
({DateTime? dueDate, DateTime? dueEndDate}) computeDueDateRange({
  required DateTime statementDate,
  required int repaymentDay,
  int repaymentDayEnd = unsetDay,
  required bool repaymentAfterBillDay,
}) {
  if (repaymentDay == unsetDay) {
    return (dueDate: null, dueEndDate: null);
  }

  if (repaymentAfterBillDay) {
    final startOffset = repaymentDay > 0 ? repaymentDay : 0;
    final dueStart = DateTime(
      statementDate.year,
      statementDate.month,
      statementDate.day + startOffset,
    );
    if (repaymentDayEnd != unsetDay && repaymentDayEnd > startOffset) {
      final dueEnd = DateTime(
        statementDate.year,
        statementDate.month,
        statementDate.day + repaymentDayEnd,
      );
      return (dueDate: dueStart, dueEndDate: dueEnd);
    }
    return (dueDate: dueStart, dueEndDate: null);
  }

  final dueStart = computeDueDate(
    statementDate: statementDate,
    repaymentDay: repaymentDay,
    repaymentAfterBillDay: false,
  );
  if (repaymentDayEnd == unsetDay || repaymentDayEnd == repaymentDay) {
    return (dueDate: dueStart, dueEndDate: null);
  }

  final DateTime dueEnd;
  if (repaymentDay == endOfMonthDay ||
      (repaymentDayEnd != endOfMonthDay && repaymentDayEnd < repaymentDay)) {
    final nextYear = dueStart.month == 12 ? dueStart.year + 1 : dueStart.year;
    final nextMonth = dueStart.month == 12 ? 1 : dueStart.month + 1;
    final clampedEnd = _clampRepaymentDayInMonth(
      repaymentDayEnd,
      nextYear,
      nextMonth,
    );
    dueEnd = DateTime(nextYear, nextMonth, clampedEnd);
  } else {
    final clampedEnd = _clampRepaymentDayInMonth(
      repaymentDayEnd,
      dueStart.year,
      dueStart.month,
    );
    dueEnd = DateTime(dueStart.year, dueStart.month, clampedEnd);
  }

  return (dueDate: dueStart, dueEndDate: dueEnd);
}

/// A single credit statement period with bounds and key dates (R1, R2).
final class CreditStatementPeriod {
  const CreditStatementPeriod({
    required this.year,
    required this.periodIndex,
    required this.start,
    required this.end,
    required this.statementDate,
    required this.dueDate,
    this.dueEndDate,
    this.hasRepaymentSchedule = true,
  });

  final int year;
  final int periodIndex;
  final DateTime start;
  final DateTime end;
  final DateTime statementDate;
  final DateTime dueDate;
  final DateTime? dueEndDate;
  final bool hasRepaymentSchedule;

  int get startMs => start.millisecondsSinceEpoch;
  int get endMs => end.millisecondsSinceEpoch;

  bool isIssued(DateTime today) {
    final t0 = DateTime(today.year, today.month, today.day);
    final s0 = DateTime(
      statementDate.year,
      statementDate.month,
      statementDate.day,
    );
    return !t0.isBefore(s0);
  }

  bool contains(int epochMs) => epochMs >= startMs && epochMs <= endMs;
}

/// Computes the [CreditStatementPeriod] for [year] and [month] (1..12) (R1, R2).
CreditStatementPeriod sharedComputeCreditPeriod({
  required int year,
  required int month,
  required int billDay,
  required int repaymentDay,
  int repaymentDayEnd = unsetDay,
  required bool repaymentAfterBillDay,
  required bool billDayCounted,
}) {
  final isWholeNaturalMonth =
      (billDay == 1 && !billDayCounted) ||
      (billDay == endOfMonthDay && billDayCounted);

  final DateTime start;
  final DateTime end;
  final DateTime statementDate;

  if (isWholeNaturalMonth) {
    start = DateTime(year, month, 1, 0, 0, 0, 0);
    final lastDay = daysInMonth(year, month);
    end = DateTime(year, month, lastDay, 23, 59, 59, 999);
    statementDate = billDayCounted
        ? DateTime(year, month, lastDay)
        : (month == 12
              ? DateTime(year + 1, 1, 1)
              : DateTime(year, month + 1, 1));
  } else {
    final prevYear = month == 1 ? year - 1 : year;
    final prevMonth = month == 1 ? 12 : month - 1;
    final prevAnchor = anchorDay(prevYear, prevMonth, billDay);
    final currAnchor = anchorDay(year, month, billDay);

    if (billDayCounted) {
      start = DateTime(prevYear, prevMonth, prevAnchor + 1, 0, 0, 0, 0);
      end = DateTime(year, month, currAnchor, 23, 59, 59, 999);
      statementDate = DateTime(year, month, currAnchor);
    } else {
      start = DateTime(prevYear, prevMonth, prevAnchor, 0, 0, 0, 0);
      end = DateTime(year, month, currAnchor - 1, 23, 59, 59, 999);
      statementDate = DateTime(year, month, currAnchor);
    }
  }

  final dueRange = computeDueDateRange(
    statementDate: statementDate,
    repaymentDay: repaymentDay,
    repaymentDayEnd: repaymentDayEnd,
    repaymentAfterBillDay: repaymentAfterBillDay,
  );
  final hasRepaymentSchedule = dueRange.dueDate != null;

  return CreditStatementPeriod(
    year: year,
    periodIndex: month,
    start: start,
    end: end,
    statementDate: statementDate,
    dueDate: dueRange.dueDate ?? statementDate,
    dueEndDate: dueRange.dueEndDate,
    hasRepaymentSchedule: hasRepaymentSchedule,
  );
}

/// Steps [delta] statement periods from [current] (`-1` previous, `+1` next).
CreditStatementPeriod adjacentCreditPeriod({
  required CreditStatementPeriod current,
  required CreditInfo creditInfo,
  required int delta,
}) {
  final totalMonths = current.year * 12 + (current.periodIndex - 1) + delta;
  final zeroBasedMonth = totalMonths % 12;
  final targetYear = (totalMonths - zeroBasedMonth) ~/ 12;
  return sharedComputeCreditPeriod(
    year: targetYear,
    month: zeroBasedMonth + 1,
    billDay: creditInfo.billDay,
    repaymentDay: creditInfo.repaymentDay,
    repaymentDayEnd: creditInfo.repaymentDayEnd,
    repaymentAfterBillDay: creditInfo.repaymentAfterBillDay,
    billDayCounted: creditInfo.billDayCounted,
  );
}

/// Returns the active [CreditStatementPeriod] containing [today] for [creditInfo].
CreditStatementPeriod currentCreditPeriodForToday({
  required CreditInfo creditInfo,
  required DateTime today,
}) {
  final targetMs = DateTime(
    today.year,
    today.month,
    today.day,
    12,
  ).millisecondsSinceEpoch;
  final base = sharedComputeCreditPeriod(
    year: today.year,
    month: today.month,
    billDay: creditInfo.billDay,
    repaymentDay: creditInfo.repaymentDay,
    repaymentDayEnd: creditInfo.repaymentDayEnd,
    repaymentAfterBillDay: creditInfo.repaymentAfterBillDay,
    billDayCounted: creditInfo.billDayCounted,
  );
  if (base.contains(targetMs)) return base;

  final next = adjacentCreditPeriod(
    current: base,
    creditInfo: creditInfo,
    delta: 1,
  );
  if (next.contains(targetMs)) return next;

  final prev = adjacentCreditPeriod(
    current: base,
    creditInfo: creditInfo,
    delta: -1,
  );
  if (prev.contains(targetMs)) return prev;

  return base;
}

bool _touchesCard(CreditCardRecord r, int cardId) =>
    r.assetId == cardId || r.fromAssetId == cardId || r.toAssetId == cardId;

bool _recordTargetsCard(CreditCardRecord r, int cardId) {
  switch (r.type) {
    case RecordType.expense:
    case RecordType.income:
    case RecordType.reimburseDiff:
    case RecordType.billInstallment:
    case RecordType.installmentPrincipal:
    case RecordType.depositInterest:
      return r.assetId == cardId;
    case RecordType.fee:
      final feeAssetId = (r.assetId != null && r.assetId != noRef)
          ? r.assetId
          : r.fromAssetId;
      return feeAssetId == cardId;
    case RecordType.reimburseReceipt:
      final receiptAssetId = (r.assetId != null && r.assetId != noRef)
          ? r.assetId
          : r.toAssetId;
      return receiptAssetId == cardId;
    case RecordType.transfer:
      return r.fromAssetId != r.toAssetId &&
          (r.fromAssetId == cardId || r.toAssetId == cardId);
    case RecordType.reimbursable:
    case RecordType.balanceAdjust:
      final targetId = (r.fromAssetId != null && r.fromAssetId != noRef)
          ? r.fromAssetId
          : r.assetId;
      return targetId == cardId;
    case RecordType.borrowIn:
    case RecordType.collect:
      return r.toAssetId == cardId || r.fromAssetId == cardId;
    case RecordType.lendOut:
    case RecordType.repay:
      return r.fromAssetId == cardId;
    case RecordType.debtInterest:
      if (r.subType == RecordDirection.expense) return r.fromAssetId == cardId;
      if (r.subType == RecordDirection.income) return r.toAssetId == cardId;
      return false;
    case RecordType.advanceIncome:
    case RecordType.advanceExpense:
      return false;
    default:
      return _touchesCard(r, cardId);
  }
}

BigInt _linkedFallbackMinorForParent(CreditCardRecord parent, LinkedBill link) {
  if (link.assetAmount != null) {
    final parentAc = normalizeCurrency(parent.currencySnapshot?.assetCode);
    final linkAc = normalizeCurrency(link.assetCode);
    if (parentAc == null || linkAc == null || linkAc == parentAc) {
      return link.assetAmount!.abs();
    }
  }
  return link.amount.abs();
}

BigInt sumLinkedCardRefunds(
  CreditCardRecord r,
  Map<String, CreditCardRecord> recordsById,
  int cardId, {
  CreditStatementPeriod? samePeriodOnly,
}) {
  final links = r.relations?.refunds?.children;
  if (links == null || links.isEmpty) return BigInt.zero;
  final seenBillIds = <String>{};
  var sum = BigInt.zero;
  for (final link in links) {
    final billId = link.billId.trim();
    if (billId.isNotEmpty && !seenBillIds.add(billId)) continue;
    final child = recordsById[link.billId] ?? recordsById[billId];
    if (samePeriodOnly != null) {
      if (child != null &&
          _touchesCard(child, cardId) &&
          samePeriodOnly.contains(child.recordTime)) {
        sum += child.amountForCard(cardId).abs();
      }
      continue;
    }
    if (child != null && _touchesCard(child, cardId)) {
      sum += child.amountForCard(cardId).abs();
    } else {
      sum += _linkedFallbackMinorForParent(r, link);
    }
  }
  return sum;
}

BigInt _sumLinkedCardReimbursements(
  CreditCardRecord r,
  Map<String, CreditCardRecord> recordsById,
  int cardId, {
  CreditStatementPeriod? samePeriodOnly,
}) {
  final links = r.relations?.reimbursements?.children;
  if (links == null || links.isEmpty) return BigInt.zero;
  final seenBillIds = <String>{};
  var sum = BigInt.zero;
  for (final link in links) {
    final billId = link.billId.trim();
    if (billId.isNotEmpty && !seenBillIds.add(billId)) continue;
    final child = recordsById[link.billId] ?? recordsById[billId];
    if (samePeriodOnly != null) {
      final childReceiptId = (child?.assetId != null && child?.assetId != noRef)
          ? child?.assetId
          : child?.toAssetId;
      if (child != null &&
          childReceiptId == cardId &&
          samePeriodOnly.contains(child.recordTime)) {
        sum += child.amountForCard(cardId).abs();
      }
      continue;
    }
    if (child != null && _touchesCard(child, cardId)) {
      sum += child.amountForCard(cardId).abs();
    } else {
      sum += _linkedFallbackMinorForParent(r, link);
    }
  }
  return sum;
}

/// Computes the statement amount and breakdown for a single period using the
/// 8-accumulator formula (`docs/modules/credit-account.md` R3 / P-02).
({
  BigInt statementAmount,
  BigInt installmentAmount,
  BigInt normalAmount,
  int billCount,
})
calculatePeriodStatementKernel({
  required CreditStatementPeriod period,
  required Iterable<CreditCardRecord> recordsInWindow,
  required Map<String, CreditCardRecord> recordsById,
  required int cardId,
}) {
  var bMain = BigInt.zero;
  var cExtra = BigInt.zero;
  var dOffset = BigInt.zero;
  var eParentRf = BigInt.zero;
  var fChildRf = BigInt.zero;
  var gParentRb = BigInt.zero;
  var hChildRb = BigInt.zero;
  var instTotal = BigInt.zero;
  var count = 0;

  for (final r in recordsInWindow) {
    if (!period.contains(r.recordTime)) continue;
    if (!_recordTargetsCard(r, cardId)) continue;

    if (r.type == RecordType.transfer && r.toAssetId == cardId) {
      continue;
    }
    if (r.type == RecordType.advanceIncome ||
        r.type == RecordType.advanceExpense) {
      continue;
    }

    count++;
    final amt = r.amountForCard(cardId);
    final isNativeInstallment =
        r.installment != null && r.installment!.trim().isNotEmpty;

    if (r.type == RecordType.reimburseReceipt) {
      hChildRb += amt.abs();
      continue;
    }

    final hasRefundOrigin =
        r.relations?.refunds?.originId != null &&
        r.relations!.refunds!.originId!.trim().isNotEmpty;
    if (hasRefundOrigin) {
      if (r.type == RecordType.income) {
        fChildRf -= amt.abs();
      } else {
        fChildRf += amt.abs();
      }
      continue;
    }
    if (r.type == RecordType.expense &&
        amt.isNegative &&
        !isNativeInstallment) {
      fChildRf += amt.abs();
      continue;
    }

    if (r.type == RecordType.billInstallment) {
      instTotal += amt.abs();
      continue;
    }

    if (r.type == RecordType.balanceAdjust) {
      if (amt >= BigInt.zero) {
        dOffset += amt.abs();
      } else {
        cExtra += amt.abs();
      }
      continue;
    }

    if (r.type == RecordType.fee) {
      if (isNativeInstallment) {
        instTotal += amt;
      }
      if (amt.isNegative) {
        cExtra -= amt.abs();
      } else {
        bMain += amt;
      }
      continue;
    }

    if (r.excludeExIn &&
        (r.type == RecordType.expense || r.type == RecordType.income)) {
      if (isNativeInstallment && r.type == RecordType.expense) {
        instTotal += amt;
      }
      if (amt.isNegative) {
        if (r.type == RecordType.expense) {
          cExtra -= amt.abs();
        } else {
          dOffset -= amt.abs();
        }
      } else {
        final linkedRf = sumLinkedCardRefunds(r, recordsById, cardId);
        final net = amt - linkedRf;
        if (r.type == RecordType.expense) {
          if (net > BigInt.zero) {
            cExtra += net;
          } else if (net < BigInt.zero) {
            dOffset += -net;
          }
          if (linkedRf > BigInt.zero) {
            eParentRf += linkedRf;
          }
        } else {
          if (net > BigInt.zero) {
            dOffset += net;
          } else if (net < BigInt.zero) {
            cExtra += -net;
          }
          if (linkedRf > BigInt.zero) {
            eParentRf -= linkedRf;
          }
        }
      }
      continue;
    }

    if (r.type == RecordType.expense || r.type == RecordType.income) {
      if (isNativeInstallment && r.type == RecordType.expense) {
        instTotal += amt;
      }
      if (amt.isNegative) {
        if (r.type == RecordType.expense) {
          bMain -= amt.abs();
        } else {
          dOffset -= amt.abs();
        }
      } else {
        final linkedRf = sumLinkedCardRefunds(r, recordsById, cardId);
        final net = amt - linkedRf;
        if (r.type == RecordType.expense) {
          if (net >= BigInt.zero) {
            bMain += net;
          } else {
            dOffset += -net;
          }
          if (linkedRf > BigInt.zero) {
            eParentRf += linkedRf;
          }
        } else {
          if (net >= BigInt.zero) {
            dOffset += net;
          } else {
            bMain += -net;
          }
          if (linkedRf > BigInt.zero) {
            eParentRf -= linkedRf;
          }
        }
      }
    } else if (r.type == RecordType.reimbursable) {
      final linkedRf = sumLinkedCardRefunds(r, recordsById, cardId);
      final linkedRb = _sumLinkedCardReimbursements(r, recordsById, cardId);
      if (linkedRb == BigInt.zero && linkedRf == BigInt.zero) {
        cExtra += amt.abs();
      } else {
        final afterRf = amt - linkedRf;
        final net = afterRf - linkedRb;
        if (net > BigInt.zero) {
          bMain += net;
        } else if (net < BigInt.zero) {
          dOffset += -net;
        }
        if (linkedRf > BigInt.zero) {
          eParentRf += linkedRf;
        }
        if (linkedRb > BigInt.zero) {
          gParentRb += linkedRb;
        }
      }
    } else if (r.type == RecordType.installmentPrincipal) {
      if (isNativeInstallment) {
        instTotal += amt;
      }
      bMain += amt;
    } else if ((r.type == RecordType.transfer ||
            r.type == RecordType.lendOut ||
            r.type == RecordType.repay ||
            (r.type == RecordType.debtInterest &&
                r.subType == RecordDirection.expense)) &&
        r.fromAssetId == cardId) {
      cExtra += amt.abs();
    } else if ((r.type == RecordType.borrowIn ||
            r.type == RecordType.collect ||
            (r.type == RecordType.debtInterest &&
                r.subType == RecordDirection.income)) &&
        r.toAssetId == cardId) {
      dOffset += amt.abs();
    } else if ((r.type == RecordType.borrowIn ||
            r.type == RecordType.collect) &&
        r.fromAssetId == cardId) {
      cExtra += amt.abs();
    } else {
      if (r.subType == RecordDirection.expense) {
        bMain += amt.abs();
      } else if (r.subType == RecordDirection.income) {
        dOffset += amt.abs();
      }
    }
  }

  final normalFormula =
      bMain + cExtra - dOffset + eParentRf - fChildRf + gParentRb - hChildRb;
  final statementAmount = normalFormula > BigInt.zero
      ? normalFormula
      : BigInt.zero;
  final effectiveInst = instTotal > BigInt.zero ? instTotal : BigInt.zero;
  final normalAmount = statementAmount >= effectiveInst
      ? statementAmount - effectiveInst
      : BigInt.zero;

  return (
    statementAmount: statementAmount,
    installmentAmount: effectiveInst,
    normalAmount: normalAmount,
    billCount: count,
  );
}

/// Computes the FIFO period charge obligation (`fifoCharge`) for [period]
/// (`docs/modules/credit-account.md` R4 FIFO mode):
/// - Same-period linked refunds and same-period card reimbursement receipts
///   offset their parent consumption in place;
/// - Repayments, cross-period refunds/reimbursements, standalone negative
///   expenses, positive balance adjustments, and card inflows enter the global
///   FIFO offset pool rather than reducing new period obligations.
({BigInt fifoCharge, BigInt installmentAmount, int billCount})
_calculateFifoPeriodObligation({
  required CreditStatementPeriod period,
  required Iterable<CreditCardRecord> recordsInPeriod,
  required Map<String, CreditCardRecord> recordsById,
  required int cardId,
}) {
  var charge = BigInt.zero;
  var instTotal = BigInt.zero;
  var count = 0;

  for (final r in recordsInPeriod) {
    if (!period.contains(r.recordTime)) continue;
    if (!_recordTargetsCard(r, cardId)) continue;

    if (r.type == RecordType.transfer && r.toAssetId == cardId) {
      continue;
    }
    if (r.type == RecordType.advanceIncome ||
        r.type == RecordType.advanceExpense) {
      continue;
    }

    count++;
    final amt = r.amountForCard(cardId);
    final isNativeInstallment =
        r.installment != null && r.installment!.trim().isNotEmpty;

    if (r.type == RecordType.reimburseReceipt) {
      // Same-period linked receipts are already deducted on their parent
      // `type == 3` record; cross-period or external receipts enter global C.
      continue;
    }

    final hasRefundOrigin =
        r.relations?.refunds?.originId != null &&
        r.relations!.refunds!.originId!.trim().isNotEmpty;
    if (hasRefundOrigin) {
      if (r.type == RecordType.income) {
        // Income refund clawback flows out of card -> increases obligation.
        final originId = r.relations!.refunds!.originId!.trim();
        final parent = recordsById[originId];
        if (parent == null || !period.contains(parent.recordTime)) {
          charge += amt.abs();
        }
      }
      continue;
    }

    if (r.type == RecordType.expense &&
        amt.isNegative &&
        !isNativeInstallment) {
      // Unlinked negative expense acts as a credit offset in global C.
      continue;
    }

    if (r.type == RecordType.billInstallment) {
      instTotal += amt.abs();
      continue;
    }

    if (r.type == RecordType.balanceAdjust) {
      if (amt < BigInt.zero) {
        charge += amt.abs();
      }
      continue;
    }

    if (r.type == RecordType.fee) {
      if (isNativeInstallment) {
        instTotal += amt;
      }
      charge += amt;
      continue;
    }

    if (r.type == RecordType.expense) {
      if (isNativeInstallment) {
        instTotal += amt;
      }
      if (amt.isNegative) {
        // Native installment negative remainder adjustment.
        charge += amt;
      } else {
        final samePeriodRf = sumLinkedCardRefunds(
          r,
          recordsById,
          cardId,
          samePeriodOnly: period,
        );
        final net = amt - samePeriodRf;
        if (net > BigInt.zero) {
          charge += net;
        }
      }
      continue;
    }

    if (r.type == RecordType.income) {
      if (amt.isNegative) {
        charge += amt.abs();
      } else {
        // Positive income on card enters global offset pool C, unless a
        // same-period clawback exceeded it.
        final samePeriodClawback = sumLinkedCardRefunds(
          r,
          recordsById,
          cardId,
          samePeriodOnly: period,
        );
        if (samePeriodClawback > amt) {
          charge += samePeriodClawback - amt;
        }
      }
      continue;
    }

    if (r.type == RecordType.reimbursable) {
      final payerId = (r.fromAssetId != null && r.fromAssetId != noRef)
          ? r.fromAssetId
          : r.assetId;
      if (payerId != cardId) continue;
      final samePeriodRf = sumLinkedCardRefunds(
        r,
        recordsById,
        cardId,
        samePeriodOnly: period,
      );
      final samePeriodRb = _sumLinkedCardReimbursements(
        r,
        recordsById,
        cardId,
        samePeriodOnly: period,
      );
      final net = amt.abs() - samePeriodRf - samePeriodRb;
      if (net > BigInt.zero) {
        charge += net;
      }
      continue;
    }

    if (r.type == RecordType.installmentPrincipal) {
      if (isNativeInstallment) {
        instTotal += amt;
      }
      charge += amt;
      continue;
    }

    if ((r.type == RecordType.transfer ||
            r.type == RecordType.lendOut ||
            r.type == RecordType.repay ||
            (r.type == RecordType.debtInterest &&
                r.subType == RecordDirection.expense)) &&
        r.fromAssetId == cardId) {
      charge += amt.abs();
      continue;
    }

    if ((r.type == RecordType.borrowIn || r.type == RecordType.collect) &&
        r.fromAssetId == cardId &&
        r.toAssetId != cardId) {
      charge += amt.abs();
      continue;
    }

    if (r.type == RecordType.reimburseDiff && r.assetId == cardId) {
      if (r.subType == RecordDirection.expense) {
        charge += amt.abs();
      }
      continue;
    }
  }

  return (
    fifoCharge: charge > BigInt.zero ? charge : BigInt.zero,
    installmentAmount: instTotal > BigInt.zero ? instTotal : BigInt.zero,
    billCount: count,
  );
}

/// A statement card presentation item after debt pool allocation (R4).
final class CreditStatementItem {
  const CreditStatementItem({
    required this.period,
    required this.statementAmount,
    required this.installmentAmount,
    required this.normalAmount,
    required this.remainingAmount,
    required this.repaidAmount,
    required this.billCount,
    required this.isIssued,
  });

  final CreditStatementPeriod period;
  final BigInt statementAmount;
  final BigInt installmentAmount;
  final BigInt normalAmount;
  final BigInt remainingAmount;
  final BigInt repaidAmount;
  final int billCount;
  final bool isIssued;

  bool get isPaidOff =>
      statementAmount > BigInt.zero && remainingAmount == BigInt.zero;
}

int _findContainingPeriodIndex(
  List<CreditStatementPeriod> sortedPeriods,
  int epochMs,
) {
  var low = 0;
  var high = sortedPeriods.length - 1;
  while (low <= high) {
    final mid = (low + high) >> 1;
    final p = sortedPeriods[mid];
    if (epochMs < p.startMs) {
      high = mid - 1;
    } else if (epochMs > p.endMs) {
      low = mid + 1;
    } else {
      return mid;
    }
  }
  return -1;
}

/// Single-source dual-mode (`newestFirst` / `fifo`) credit statement allocator
/// across all constructed statement cycles `[minYear .. maxYear]`, ordered by
/// `statementDate ASC` (`docs/modules/credit-account.md` R4).
///
/// Drives all five credit repayment surfaces identically:
/// 1. Credit detail pending banner (`findPendingRepaymentBanner`)
/// 2. Annual statement accordion (`calculateCreditStatements` / `CreditSection`)
/// 3. Assets list row summary (`buildCreditCardListSummary`)
/// 4. Bill calendar repayment badge (`resolveCalendarPendingRepaymentDays`)
/// 5. Financial due system reminders (`computeDueScheduledReminders`)
List<CreditStatementItem> sharedAllocateAllCreditStatements({
  required CreditInfo creditInfo,
  required BigInt cardBalanceMinor,
  required Iterable<CreditCardRecord> records,
  required int cardId,
  required DateTime today,
  int? minIncludeYear,
  int? maxIncludeYear,
  int? cardCreateDateMs,
}) {
  if (!creditInfo.configured) return const [];

  final recordsList = records.toList(growable: false);
  final recordsById = <String, CreditCardRecord>{
    for (final r in recordsList) r.id: r,
  };
  final cardRecordsList = <CreditCardRecord>[
    for (final r in recordsList)
      if (_recordTargetsCard(r, cardId)) r,
  ];
  final mode = creditInfo.allocationMode;

  var minYear = today.year - 1;
  if (minIncludeYear != null && minIncludeYear < minYear) {
    minYear = minIncludeYear;
  }
  int? earliestRecordMs;
  for (final r in cardRecordsList) {
    if (earliestRecordMs == null || r.recordTime < earliestRecordMs) {
      earliestRecordMs = r.recordTime;
    }
    final y = DateTime.fromMillisecondsSinceEpoch(r.recordTime).year;
    if (y < minYear) minYear = y;
  }

  final todayEndMs = DateTime(
    today.year,
    today.month,
    today.day,
    23,
    59,
    59,
    999,
  ).millisecondsSinceEpoch;

  if (mode == CreditDebtAllocationMode.fifo &&
      cardCreateDateMs != null &&
      cardCreateDateMs > 0) {
    final clampedAnchorMs = cardCreateDateMs > todayEndMs
        ? todayEndMs
        : cardCreateDateMs;
    final createYear = DateTime.fromMillisecondsSinceEpoch(
      clampedAnchorMs,
    ).year;
    final safeCreateYear = createYear < today.year - 25
        ? today.year - 25
        : createYear;
    if (safeCreateYear - 1 < minYear) {
      minYear = safeCreateYear - 1;
    }
  }

  var maxYear = today.year + 1;
  if (maxIncludeYear != null && maxIncludeYear + 1 > maxYear) {
    maxYear = maxIncludeYear + 1;
  }

  final allPeriods = <CreditStatementPeriod>[];
  for (var y = minYear; y <= maxYear; y++) {
    for (var m = 1; m <= 12; m++) {
      allPeriods.add(
        sharedComputeCreditPeriod(
          year: y,
          month: m,
          billDay: creditInfo.billDay,
          repaymentDay: creditInfo.repaymentDay,
          repaymentDayEnd: creditInfo.repaymentDayEnd,
          repaymentAfterBillDay: creditInfo.repaymentAfterBillDay,
          billDayCounted: creditInfo.billDayCounted,
        ),
      );
    }
  }

  allPeriods.sort((a, b) {
    final cmp = a.statementDate.compareTo(b.statementDate);
    return cmp != 0 ? cmp : a.periodIndex.compareTo(b.periodIndex);
  });

  // Bucket records into disjoint periods in O(R log P).
  final bucketed = List<List<CreditCardRecord>>.generate(
    allPeriods.length,
    (_) => <CreditCardRecord>[],
    growable: false,
  );
  for (final r in cardRecordsList) {
    final idx = _findContainingPeriodIndex(allPeriods, r.recordTime);
    if (idx >= 0) {
      bucketed[idx].add(r);
    }
  }

  if (mode == CreditDebtAllocationMode.newestFirst) {
    final periodStatements = [
      for (var i = 0; i < allPeriods.length; i++)
        (
          period: allPeriods[i],
          amounts: calculatePeriodStatementKernel(
            period: allPeriods[i],
            recordsInWindow: bucketed[i],
            recordsById: recordsById,
            cardId: cardId,
          ),
        ),
    ];

    var pool = cardBalanceMinor.isNegative ? -cardBalanceMinor : BigInt.zero;
    final allocatedDesc = <CreditStatementItem>[];
    for (var i = periodStatements.length - 1; i >= 0; i--) {
      final item = periodStatements[i];
      final stmt = item.amounts.statementAmount;
      final remaining = pool < stmt ? pool : stmt;
      final repaid = stmt - remaining;
      pool -= remaining;

      allocatedDesc.add(
        CreditStatementItem(
          period: item.period,
          statementAmount: stmt,
          installmentAmount: item.amounts.installmentAmount,
          normalAmount: item.amounts.normalAmount,
          remainingAmount: remaining,
          repaidAmount: repaid,
          billCount: item.amounts.billCount,
          isIssued: item.period.isIssued(today),
        ),
      );
    }
    return allocatedDesc.reversed.toList(growable: false);
  }

  // ---- FIFO Mode (`CreditDebtAllocationMode.fifo`) ----
  var effectsSum = BigInt.zero;
  for (final r in recordsList) {
    effectsSum += r.forwardBalanceDeltaForCard(cardId);
  }
  final initialBalance = cardBalanceMinor - effectsSum;
  final initialDebt = initialBalance.isNegative ? -initialBalance : BigInt.zero;

  final obligations = List<BigInt>.filled(allPeriods.length, BigInt.zero);
  final instAmounts = List<BigInt>.filled(allPeriods.length, BigInt.zero);
  final billCounts = List<int>.filled(allPeriods.length, 0);

  for (var i = 0; i < allPeriods.length; i++) {
    final res = _calculateFifoPeriodObligation(
      period: allPeriods[i],
      recordsInPeriod: bucketed[i],
      recordsById: recordsById,
      cardId: cardId,
    );
    obligations[i] = res.fifoCharge;
    instAmounts[i] = res.installmentAmount;
    billCounts[i] = res.billCount;
  }

  int resolveAnchorIdx() {
    final rawAnchorMs = (cardCreateDateMs != null && cardCreateDateMs > 0)
        ? cardCreateDateMs
        : (earliestRecordMs ?? todayEndMs);
    final anchorMs = rawAnchorMs > todayEndMs ? todayEndMs : rawAnchorMs;
    if (anchorMs < allPeriods.first.startMs) return 0;
    final idx = _findContainingPeriodIndex(allPeriods, anchorMs);
    if (idx >= 0) {
      return idx > 0 ? idx - 1 : 0;
    }
    for (var i = allPeriods.length - 1; i >= 0; i--) {
      if (allPeriods[i].isIssued(today)) return i;
    }
    return 0;
  }

  final anchorIdx = resolveAnchorIdx();
  if (initialDebt > BigInt.zero && allPeriods.isNotEmpty) {
    obligations[anchorIdx] = obligations[anchorIdx] + initialDebt;
  }

  final totalDebt = cardBalanceMinor.isNegative
      ? -cardBalanceMinor
      : BigInt.zero;

  if (totalDebt == BigInt.zero) {
    return <CreditStatementItem>[
      for (var i = 0; i < allPeriods.length; i++)
        () {
          final stmt = obligations[i];
          final inst = instAmounts[i];
          final normal = stmt >= inst ? stmt - inst : BigInt.zero;
          return CreditStatementItem(
            period: allPeriods[i],
            statementAmount: stmt,
            installmentAmount: inst,
            normalAmount: normal,
            remainingAmount: BigInt.zero,
            repaidAmount: stmt,
            billCount: billCounts[i],
            isIssued: allPeriods[i].isIssued(today),
          );
        }(),
    ];
  }

  var obligationSum = BigInt.zero;
  for (final o in obligations) {
    obligationSum += o;
  }
  if (obligationSum < totalDebt && allPeriods.isNotEmpty) {
    obligations[anchorIdx] =
        obligations[anchorIdx] + (totalDebt - obligationSum);
    obligationSum = totalDebt;
  }

  var offsetPool = obligationSum - totalDebt;
  final allocatedAsc = <CreditStatementItem>[];
  for (var i = 0; i < allPeriods.length; i++) {
    final stmt = obligations[i];
    final repaid = offsetPool < stmt ? offsetPool : stmt;
    final remaining = stmt - repaid;
    offsetPool -= repaid;
    final inst = instAmounts[i];
    final normal = stmt >= inst ? stmt - inst : BigInt.zero;

    allocatedAsc.add(
      CreditStatementItem(
        period: allPeriods[i],
        statementAmount: stmt,
        installmentAmount: inst,
        normalAmount: normal,
        remainingAmount: remaining,
        repaidAmount: repaid,
        billCount: billCounts[i],
        isIssued: allPeriods[i].isIssued(today),
      ),
    );
  }

  return allocatedAsc;
}
