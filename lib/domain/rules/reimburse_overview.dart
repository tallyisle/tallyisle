import '../../core/money.dart';
import '../ledger/record_extra.dart';
import '../ledger/record_relations.dart';
import '../model/codes.dart';
import 'asset_overview.dart';

/// Pure input fact for a `type == RecordType.reimbursable` (`3`) bill.
final class ReimburseBillInput {
  const ReimburseBillInput({
    required this.recordId,
    required this.bookId,
    this.type = RecordType.reimbursable,
    required this.moneyMinor,
    required this.recordTime,
    this.createDate,
    this.categoryId = noRef,
    this.assetId = noRef,
    this.fromAssetId = noRef,
    this.remark = '',
    this.relInfo,
    this.extraInfo,
    this.fallbackCurrencyCode,
    this.tagIds = const <String>[],
  });

  final String recordId;
  final int bookId;
  final int type;
  final BigInt moneyMinor;
  final int recordTime;
  final int? createDate;
  final int categoryId;
  final int assetId;
  final int fromAssetId;
  final String remark;
  final String? relInfo;
  final String? extraInfo;
  final String? fallbackCurrencyCode;
  final List<String> tagIds;
}

/// Pure input fact for a live `type == RecordType.reimburseReceipt` (`15`) bill.
final class ReimburseReceiptInput {
  const ReimburseReceiptInput({
    required this.recordId,
    required this.moneyMinor,
    this.recordTime = 0,
    this.assetId = noRef,
    this.remark = '',
    this.relInfo,
    this.extraInfo,
  });

  final String recordId;
  final BigInt moneyMinor;
  final int recordTime;
  final int assetId;
  final String remark;
  final String? relInfo;
  final String? extraInfo;
}

/// Computed reimbursement status for a single `RecordType.reimbursable` bill.
final class ReimburseBillItem {
  ReimburseBillItem({
    required this.recordId,
    required this.bookId,
    required this.recordTime,
    required this.createDate,
    required this.categoryId,
    required this.fundingAssetId,
    required this.remark,
    required this.currencyCode,
    required this.originMinor,
    required this.reimbursedMinor,
    required List<String> receiptIds,
    List<String> tagIds = const <String>[],
  }) : remainingMinor = originMinor > reimbursedMinor
           ? originMinor - reimbursedMinor
           : BigInt.zero,
       overageMinor = reimbursedMinor > originMinor
           ? reimbursedMinor - originMinor
           : BigInt.zero,
       isSettled = reimbursedMinor >= originMinor,
       isPartial =
           reimbursedMinor > BigInt.zero && reimbursedMinor < originMinor,
       receiptIds = List<String>.unmodifiable(receiptIds),
       tagIds = List<String>.unmodifiable(tagIds);

  final String recordId;
  final int bookId;
  final int recordTime;
  final int? createDate;
  final int categoryId;
  final int fundingAssetId;
  final String remark;
  final String currencyCode;

  final BigInt originMinor;
  final BigInt reimbursedMinor;
  final BigInt remainingMinor;
  final BigInt overageMinor;
  final bool isSettled;
  final bool isPartial;
  final List<String> receiptIds;
  final List<String> tagIds;
}

/// Aggregated overview across all scoped reimbursable bills.
final class ReimburseOverview {
  ReimburseOverview({
    required List<ReimburseBillItem> pendingItems,
    required List<ReimburseBillItem> settledItems,
    required this.pendingTotalMinor,
    required this.reimbursedTotalMinor,
    required this.totalOriginMinor,
  }) : pendingItems = List<ReimburseBillItem>.unmodifiable(pendingItems),
       settledItems = List<ReimburseBillItem>.unmodifiable(settledItems);

  final List<ReimburseBillItem> pendingItems;
  final List<ReimburseBillItem> settledItems;
  final BigInt pendingTotalMinor;
  final BigInt reimbursedTotalMinor;
  final BigInt totalOriginMinor;

  int get pendingCount => pendingItems.length;
  int get settledCount => settledItems.length;
  bool get isEmpty => pendingItems.isEmpty && settledItems.isEmpty;

  static final empty = ReimburseOverview(
    pendingItems: const <ReimburseBillItem>[],
    settledItems: const <ReimburseBillItem>[],
    pendingTotalMinor: BigInt.zero,
    reimbursedTotalMinor: BigInt.zero,
    totalOriginMinor: BigInt.zero,
  );
}

/// Classification for a live reimbursement input amount preview.
enum ReimbursePreviewKind { partial, full, overage }

/// Live preview of what happens after applying [inputMinor] to a bill.
final class ReimburseAmountPreview {
  const ReimburseAmountPreview({
    required this.kind,
    required this.afterRemainingMinor,
    required this.overageMinor,
    required this.hintText,
  });

  final ReimbursePreviewKind kind;
  final BigInt afterRemainingMinor;
  final BigInt overageMinor;
  final String hintText;
}

/// Computes the live hint for a single-bill reimbursement amount input.
ReimburseAmountPreview computeReimbursePreview({
  required BigInt originMinor,
  required BigInt alreadyReimbursedMinor,
  required BigInt inputMinor,
  String currencySymbol = '¥',
}) {
  final totalAfter = alreadyReimbursedMinor + inputMinor;
  if (totalAfter < originMinor) {
    final rem = originMinor - totalAfter;
    return ReimburseAmountPreview(
      kind: ReimbursePreviewKind.partial,
      afterRemainingMinor: rem,
      overageMinor: BigInt.zero,
      hintText: '报销后剩余待报 $currencySymbol${Money.minor(rem).decimal}',
    );
  }
  if (totalAfter == originMinor) {
    return ReimburseAmountPreview(
      kind: ReimbursePreviewKind.full,
      afterRemainingMinor: BigInt.zero,
      overageMinor: BigInt.zero,
      hintText: '全额结清',
    );
  }
  final over = totalAfter - originMinor;
  return ReimburseAmountPreview(
    kind: ReimbursePreviewKind.overage,
    afterRemainingMinor: BigInt.zero,
    overageMinor: over,
    hintText: '超出垫付 +$currencySymbol${Money.minor(over).decimal}',
  );
}

/// Computes [ReimburseOverview] from [bills] (`type == RecordType.reimbursable`)
/// and optional [liveReceipts] (`type == RecordType.reimburseReceipt`).
///
/// When [rates] is provided, top-level totals (`pendingTotalMinor`,
/// `reimbursedTotalMinor`, `totalOriginMinor`) are converted to
/// [baseCurrencyCode].
ReimburseOverview computeReimburseOverview(
  Iterable<ReimburseBillInput> bills, {
  Map<String, ReimburseReceiptInput>? liveReceipts,
  String baseCurrencyCode = 'CNY',
  RateTable? rates,
}) {
  final base = normalizeCurrency(baseCurrencyCode) ?? 'CNY';

  BigInt toBase(BigInt minor, String code) {
    if (rates == null || code == base) return minor;
    return rates.convert(minor, code, base);
  }

  // Index reverse links (`riobid`) from live receipts if provided so receipts
  // linked via `rel_info.lreimbursei.riobid` reconcile cleanly even if missing
  // from a parent's child array.
  final reverseReceiptsByOrigin = <String, List<ReimburseReceiptInput>>{};
  if (liveReceipts != null) {
    for (final receipt in liveReceipts.values) {
      final originId = _parseRelationsSafe(
        receipt.relInfo,
      ).reimbursements?.originId?.trim();
      if (originId != null && originId.isNotEmpty) {
        reverseReceiptsByOrigin
            .putIfAbsent(originId, () => <ReimburseReceiptInput>[])
            .add(receipt);
      }
    }
  }

  final pending = <ReimburseBillItem>[];
  final settled = <ReimburseBillItem>[];
  var pendingTotalMinor = BigInt.zero;
  var reimbursedTotalMinor = BigInt.zero;
  var totalOriginMinor = BigInt.zero;

  for (final bill in bills) {
    if (bill.type != RecordType.reimbursable) continue;

    final rel = _parseRelationsSafe(bill.relInfo);
    final snap = _parseCurrencySafe(bill.extraInfo);
    final currencyCode = _resolveCurrencyCode(
      snap: snap,
      fallbackCurrencyCode: bill.fallbackCurrencyCode,
      baseCurrencyCode: base,
    );

    final rawOriginMinor =
        (snap != null && snap.isValid && snap.assetNet != null)
        ? snap.assetNet!
        : bill.moneyMinor;

    // Deduct linked refunds so refunded reimbursable bills reduce pending
    // amounts rather than overstating what still awaits reimbursement.
    final seenRefundIds = <String>{};
    var refundedMinor = BigInt.zero;
    for (final refund in rel.refunds?.children ?? const <LinkedBill>[]) {
      final id = refund.billId.trim();
      if (id.isNotEmpty && !seenRefundIds.add(id)) continue;
      final rAmt =
          (normalizeCurrency(refund.assetCode) == currencyCode &&
              refund.assetAmount != null)
          ? refund.assetAmount!.abs()
          : refund.amount.abs();
      refundedMinor += rAmt;
    }
    final effectiveOriginMinor = rawOriginMinor > refundedMinor
        ? rawOriginMinor - refundedMinor
        : BigInt.zero;

    final children = rel.reimbursements?.children ?? const <LinkedBill>[];
    final seenReceiptIds = <String>{};
    final receiptIds = <String>[];
    var reimbursedMinor = BigInt.zero;

    for (final link in children) {
      final id = link.billId.trim();
      if (id.isNotEmpty && !seenReceiptIds.add(id)) {
        continue;
      }
      final live = (liveReceipts != null && id.isNotEmpty)
          ? liveReceipts[id]
          : null;
      final BigInt receiptMinor;
      if (live != null) {
        final liveSnap = _parseCurrencySafe(live.extraInfo);
        receiptMinor =
            (liveSnap != null && liveSnap.isValid && liveSnap.assetNet != null)
            ? liveSnap.assetNet!.abs()
            : live.moneyMinor.abs();
      } else if (normalizeCurrency(link.assetCode) == currencyCode &&
          link.assetAmount != null) {
        receiptMinor = link.assetAmount!.abs();
      } else {
        receiptMinor = link.amount.abs();
      }
      reimbursedMinor += receiptMinor;
      if (id.isNotEmpty) {
        receiptIds.add(id);
      }
    }

    final reverseList = reverseReceiptsByOrigin[bill.recordId];
    if (reverseList != null) {
      for (final receipt in reverseList) {
        final id = receipt.recordId.trim();
        if (id.isNotEmpty && seenReceiptIds.add(id)) {
          final liveSnap = _parseCurrencySafe(receipt.extraInfo);
          final receiptMinor =
              (liveSnap != null &&
                  liveSnap.isValid &&
                  liveSnap.assetNet != null)
              ? liveSnap.assetNet!.abs()
              : receipt.moneyMinor.abs();
          reimbursedMinor += receiptMinor;
          receiptIds.add(id);
        }
      }
    }

    final fundingAssetId = bill.fromAssetId != noRef
        ? bill.fromAssetId
        : bill.assetId;

    final item = ReimburseBillItem(
      recordId: bill.recordId,
      bookId: bill.bookId,
      recordTime: bill.recordTime,
      createDate: bill.createDate,
      categoryId: bill.categoryId,
      fundingAssetId: fundingAssetId,
      remark: bill.remark,
      currencyCode: currencyCode,
      originMinor: effectiveOriginMinor,
      reimbursedMinor: reimbursedMinor,
      receiptIds: receiptIds,
      tagIds: bill.tagIds,
    );

    totalOriginMinor += toBase(item.originMinor, item.currencyCode);
    reimbursedTotalMinor += toBase(item.reimbursedMinor, item.currencyCode);

    if (item.isSettled) {
      settled.add(item);
    } else {
      pending.add(item);
      pendingTotalMinor += toBase(item.remainingMinor, item.currencyCode);
    }
  }

  pending.sort(_compareReimburseItemsDesc);
  settled.sort(_compareReimburseItemsDesc);

  return ReimburseOverview(
    pendingItems: pending,
    settledItems: settled,
    pendingTotalMinor: pendingTotalMinor,
    reimbursedTotalMinor: reimbursedTotalMinor,
    totalOriginMinor: totalOriginMinor,
  );
}

int _compareReimburseItemsDesc(ReimburseBillItem a, ReimburseBillItem b) {
  final byTime = b.recordTime.compareTo(a.recordTime);
  if (byTime != 0) return byTime;
  final byCreate = (b.createDate ?? 0).compareTo(a.createDate ?? 0);
  if (byCreate != 0) return byCreate;
  return b.recordId.compareTo(a.recordId);
}

RecordRelations _parseRelationsSafe(String? relInfo) {
  try {
    return RecordRelations.parse(relInfo);
  } on Object {
    return RecordRelations();
  }
}

CurrencySnapshot? _parseCurrencySafe(String? extraInfo) {
  try {
    return RecordExtra.parse(extraInfo).currency;
  } on Object {
    return null;
  }
}

String _resolveCurrencyCode({
  required CurrencySnapshot? snap,
  required String? fallbackCurrencyCode,
  required String baseCurrencyCode,
}) {
  // Funding account currency (`ac`) governs booked balance & settlement.
  final ac = normalizeCurrency(snap?.assetCode);
  if (ac != null) return ac;
  final fb = normalizeCurrency(fallbackCurrencyCode);
  if (fb != null) return fb;
  final sc = normalizeCurrency(snap?.sourceCode);
  if (sc != null) return sc;
  return normalizeCurrency(baseCurrencyCode) ?? 'CNY';
}

/// Synthetic filter token matching reimbursable bills that carry no tags.
const String kReimburseUntaggedFilterToken = '__untagged__';

/// Pure domain metadata for a tag or parent tag group (`docs/modules/reimburse-center.md` R5).
final class ReimburseTagMeta {
  const ReimburseTagMeta({
    required this.tagId,
    required this.name,
    this.parentTagId,
    this.isGroup = false,
    this.color,
    this.sort = 0,
    this.hidden = false,
  });

  final String tagId;
  final String name;
  final String? parentTagId;
  final bool isGroup;
  final String? color;
  final int sort;
  final bool hidden;

  /// Normalized parent tag ID (`null` for root/standalone tags).
  String? get normalizedParentTagId {
    final p = parentTagId?.trim();
    if (p == null || p.isEmpty || p == '-1') return null;
    return p;
  }
}

/// One candidate option in the reimbursement tag/project multi-select filter.
final class ReimburseTagOptionStat {
  const ReimburseTagOptionStat({
    required this.token,
    required this.label,
    required this.shortLabel,
    this.subtitle,
    this.colorHex,
    required this.pendingCount,
    required this.settledCount,
    this.isUntagged = false,
    this.isGroup = false,
    this.enabled = true,
    this.searchKeywords,
  });

  final String token;
  final String label;
  final String shortLabel;
  final String? subtitle;
  final String? colorHex;
  final int pendingCount;
  final int settledCount;
  final bool isUntagged;
  final bool isGroup;
  final bool enabled;
  final String? searchKeywords;

  int get totalCount => pendingCount + settledCount;
}

String? _formatReimburseTagSubtitle(int pendingCount, int settledCount) {
  if (pendingCount > 0 && settledCount > 0) {
    return '待报 $pendingCount 笔 · 已报 $settledCount 笔';
  }
  if (pendingCount > 0) {
    return '待报 $pendingCount 笔';
  }
  if (settledCount > 0) {
    return '已报 $settledCount 笔';
  }
  return null;
}

int _compareTagMetaOrder(ReimburseTagMeta a, ReimburseTagMeta b) {
  final bySort = a.sort.compareTo(b.sort);
  if (bySort != 0) return bySort;
  return a.tagId.compareTo(b.tagId);
}

/// Computes prioritized tag/group/untagged filter options and bill counts from
/// the book-scoped (pre-tag-filter) [overview] and all [tags].
///
/// Ordering (`docs/modules/reimburse-center.md` R5):
/// 1. `'无标签'` ([kReimburseUntaggedFilterToken]), enabled when there is at
///    least one untagged bill or it is already present in [selectedTokens].
/// 2. Used tags / parent tag groups (`pendingCount + settledCount > 0`,
///    including hidden tags still attached to a scoped bill): `pendingCount > 0`
///    first, then `pendingCount DESC`, `totalCount DESC`, `sort ASC`, `tagId ASC`.
/// 3. Remaining unused active tags (`!hidden`, or already in [selectedTokens]),
///    in hierarchical order (parent group followed by `parent · child`).
List<ReimburseTagOptionStat> computeReimburseTagOptionStats({
  required ReimburseOverview overview,
  required Iterable<ReimburseTagMeta> tags,
  Set<String> selectedTokens = const <String>{},
}) {
  final tagById = <String, ReimburseTagMeta>{};
  for (final t in tags) {
    tagById[t.tagId] = t;
  }

  final childrenByParentId = <String, List<ReimburseTagMeta>>{};
  final rootTags = <ReimburseTagMeta>[];
  for (final t in tagById.values) {
    final pid = t.normalizedParentTagId;
    if (pid != null && pid != t.tagId && tagById.containsKey(pid)) {
      childrenByParentId.putIfAbsent(pid, () => <ReimburseTagMeta>[]).add(t);
    } else {
      rootTags.add(t);
    }
  }
  rootTags.sort(_compareTagMetaOrder);
  for (final children in childrenByParentId.values) {
    children.sort(_compareTagMetaOrder);
  }

  final untaggedPendingIds = <String>{};
  final untaggedSettledIds = <String>{};
  final pendingIdsByTag = <String, Set<String>>{};
  final settledIdsByTag = <String, Set<String>>{};

  void recordBucket(
    List<ReimburseBillItem> items,
    Set<String> untaggedSink,
    Map<String, Set<String>> byTagSink,
  ) {
    for (final item in items) {
      if (item.tagIds.isEmpty) {
        untaggedSink.add(item.recordId);
        continue;
      }
      for (final tid in item.tagIds) {
        final meta = tagById[tid];
        if (meta == null) continue;
        byTagSink.putIfAbsent(tid, () => <String>{}).add(item.recordId);
        final pid = meta.normalizedParentTagId;
        if (pid != null && pid != tid && tagById.containsKey(pid)) {
          byTagSink.putIfAbsent(pid, () => <String>{}).add(item.recordId);
        }
      }
    }
  }

  recordBucket(overview.pendingItems, untaggedPendingIds, pendingIdsByTag);
  recordBucket(overview.settledItems, untaggedSettledIds, settledIdsByTag);

  final result = <ReimburseTagOptionStat>[];

  // 1. Fixed first item: '无标签'.
  final untaggedPending = untaggedPendingIds.length;
  final untaggedSettled = untaggedSettledIds.length;
  result.add(
    ReimburseTagOptionStat(
      token: kReimburseUntaggedFilterToken,
      label: '无标签',
      shortLabel: '无标签',
      subtitle: _formatReimburseTagSubtitle(untaggedPending, untaggedSettled),
      pendingCount: untaggedPending,
      settledCount: untaggedSettled,
      isUntagged: true,
      enabled:
          untaggedPending + untaggedSettled > 0 ||
          selectedTokens.contains(kReimburseUntaggedFilterToken),
      searchKeywords: '无标签 未标记',
    ),
  );

  ReimburseTagOptionStat buildTagOption(
    ReimburseTagMeta meta, {
    required int pendingCount,
    required int settledCount,
  }) {
    final pid = meta.normalizedParentTagId;
    final parent = (pid != null && pid != meta.tagId) ? tagById[pid] : null;
    final label = parent != null ? '${parent.name} · ${meta.name}' : meta.name;
    final colorHex = (meta.color != null && meta.color!.trim().isNotEmpty)
        ? meta.color
        : parent?.color;
    final isGroup = meta.isGroup || childrenByParentId.containsKey(meta.tagId);
    return ReimburseTagOptionStat(
      token: meta.tagId,
      label: label,
      shortLabel: meta.name,
      subtitle: _formatReimburseTagSubtitle(pendingCount, settledCount),
      colorHex: colorHex,
      pendingCount: pendingCount,
      settledCount: settledCount,
      isGroup: isGroup,
      enabled: true,
      searchKeywords: parent != null
          ? '${parent.name} ${meta.name}'
          : meta.name,
    );
  }

  // 2. Used tags / parent tag groups (pendingCount + settledCount > 0).
  final usedEntries = <({ReimburseTagMeta meta, int pending, int settled})>[];
  final usedIds = <String>{};
  for (final meta in tagById.values) {
    final pCount = pendingIdsByTag[meta.tagId]?.length ?? 0;
    final sCount = settledIdsByTag[meta.tagId]?.length ?? 0;
    if (pCount + sCount > 0) {
      usedIds.add(meta.tagId);
      usedEntries.add((meta: meta, pending: pCount, settled: sCount));
    }
  }
  usedEntries.sort((a, b) {
    final aHasPending = a.pending > 0 ? 1 : 0;
    final bHasPending = b.pending > 0 ? 1 : 0;
    if (aHasPending != bHasPending) {
      return bHasPending.compareTo(aHasPending);
    }
    final byPending = b.pending.compareTo(a.pending);
    if (byPending != 0) return byPending;
    final byTotal = (b.pending + b.settled).compareTo(a.pending + a.settled);
    if (byTotal != 0) return byTotal;
    return _compareTagMetaOrder(a.meta, b.meta);
  });
  for (final entry in usedEntries) {
    result.add(
      buildTagOption(
        entry.meta,
        pendingCount: entry.pending,
        settledCount: entry.settled,
      ),
    );
  }

  // 3. Remaining unused active tags in hierarchical parent -> children order.
  for (final root in rootTags) {
    if (!usedIds.contains(root.tagId) &&
        (!root.hidden || selectedTokens.contains(root.tagId))) {
      result.add(buildTagOption(root, pendingCount: 0, settledCount: 0));
    }
    final children = childrenByParentId[root.tagId];
    if (children != null) {
      for (final child in children) {
        if (!usedIds.contains(child.tagId) &&
            (!child.hidden || selectedTokens.contains(child.tagId))) {
          result.add(buildTagOption(child, pendingCount: 0, settledCount: 0));
        }
      }
    }
  }

  return List<ReimburseTagOptionStat>.unmodifiable(result);
}

/// Filters [bills] by [selectedTokens] via OR semantics, expanding any selected
/// parent tag group to include all of its child tag IDs.
List<ReimburseBillInput> filterReimburseBillsByTags(
  Iterable<ReimburseBillInput> bills, {
  required Set<String> selectedTokens,
  required Iterable<ReimburseTagMeta> tags,
}) {
  if (selectedTokens.isEmpty) {
    return List<ReimburseBillInput>.of(bills);
  }

  final includeUntagged = selectedTokens.contains(
    kReimburseUntaggedFilterToken,
  );
  final baseTagIds = <String>{
    for (final token in selectedTokens)
      if (token != kReimburseUntaggedFilterToken) token,
  };

  final effectiveTagIds = <String>{...baseTagIds};
  if (baseTagIds.isNotEmpty) {
    final childrenByParentId = <String, List<String>>{};
    for (final t in tags) {
      final pid = t.normalizedParentTagId;
      if (pid != null && pid != t.tagId) {
        childrenByParentId.putIfAbsent(pid, () => <String>[]).add(t.tagId);
      }
    }
    for (final tid in baseTagIds) {
      final children = childrenByParentId[tid];
      if (children != null) {
        effectiveTagIds.addAll(children);
      }
    }
  }

  return bills
      .where((bill) {
        if (includeUntagged && bill.tagIds.isEmpty) {
          return true;
        }
        if (effectiveTagIds.isNotEmpty &&
            bill.tagIds.any(effectiveTagIds.contains)) {
          return true;
        }
        return false;
      })
      .toList(growable: false);
}
