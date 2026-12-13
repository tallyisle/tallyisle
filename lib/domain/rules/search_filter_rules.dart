import '../../core/failure.dart';
import '../ledger/effects.dart'
    show effectiveBalanceAdjustAssetId, effectiveReimburseAssetId;
import '../ledger/record_extra.dart';
import '../ledger/record_relations.dart';
import '../model/codes.dart';
import 'asset_overview.dart' show RateTable, normalizeCurrency;
import 'currency_rates.dart' show baseCurrency, defaultCurrencySymbol;
import 'income_expense.dart';

/// Pure domain input representing a `record_category` row for building search
/// filter options (single-book or cross-book smart-merged).
final class SearchCategoryInput {
  const SearchCategoryInput({
    required this.id,
    required this.bookId,
    required this.name,
    required this.type,
    this.parentCatId = noRef,
    this.isHide = false,
    this.sort = 0,
    this.icon,
    this.colorFill,
  });

  final int id;
  final int bookId;
  final String name;
  final int type;
  final int parentCatId;
  final bool isHide;
  final int sort;
  final String? icon;
  final String? colorFill;
}

/// Pure domain option produced by [buildMergedSearchCategoryGroups] for the
/// multi-category search filter.
final class MergedSearchCategoryOption {
  const MergedSearchCategoryOption({
    required this.key,
    required this.label,
    required this.type,
    required this.categoryIds,
    required this.bookIds,
    required this.displayName,
    this.subtitle,
    this.iconKey,
    this.parentIconKey,
    this.colorHex,
    this.searchKeywords,
  });

  /// Stable option key used by `TallyMultiSelectField<String>`.
  final String key;

  /// Display label (`parent` or `parent · child`).
  final String label;

  /// Category type (`RecordType.expense` = 0, `RecordType.income` = 1, etc.).
  final int type;

  /// All constituent `record_category.id`s matched when this option is selected.
  final Set<int> categoryIds;

  /// Distinct `account_book.id`s containing this category within `activeBookIds`.
  final Set<int> bookIds;

  /// Leaf category name for icon resolution fallback.
  final String displayName;

  /// Book name subtitle when in multi-book scope (`activeBookIds.length > 1`)
  /// and this option exists in ONLY 1 active book; `null` otherwise.
  final String? subtitle;

  /// Representative icon key (current book first, else first sorted book).
  final String? iconKey;

  /// Representative parent icon key for subcategory icon fallback.
  final String? parentIconKey;

  /// Representative color hex (category's own color, else parent's color).
  final String? colorHex;

  /// Combined search keywords (parent name, child name, book subtitle).
  final String? searchKeywords;
}

/// Currency row projection used to resolve the anchor base currency code and
/// display symbol without depending on Drift.
typedef SearchCurrencyMeta = ({String code, String symbol, String anchorCode});

/// Resolves the normalized base currency code from currency rows (defaults to
/// [baseCurrency] `'CNY'`).
String resolveSearchBaseCurrencyCode(Iterable<SearchCurrencyMeta> currencies) {
  var code = baseCurrency;
  for (final c in currencies) {
    final anchor = normalizeCurrency(c.anchorCode);
    if (anchor != null) {
      code = anchor;
    }
  }
  return code;
}

/// Resolves the display symbol for [baseCode] from currency rows, falling back
/// to [defaultCurrencySymbol] and `'¥'`.
String resolveSearchBaseCurrencySymbol(
  Iterable<SearchCurrencyMeta> currencies,
  String baseCode,
) {
  final normBase = normalizeCurrency(baseCode) ?? baseCurrency;
  for (final c in currencies) {
    final code = normalizeCurrency(c.code);
    if (code == normBase && c.symbol.trim().isNotEmpty) {
      return c.symbol.trim();
    }
  }
  final fallback = defaultCurrencySymbol(normBase);
  return fallback.isNotEmpty ? fallback : '¥';
}

/// Builds category filter options for [activeBookIds]:
/// - Excludes hidden categories (`isHide == true`) and orphaned/hidden-parent
///   subcategories.
/// - When [selectedType] is [RecordType.expense] (`0`) or [RecordType.income]
///   (`1`), keeps only categories with matching `type`.
/// - Single-book scope (`activeBookIds.length == 1`): standard hierarchical
///   order (`parent` followed by `parent · child`), with `subtitle == null`.
/// - Multi-book / all-books scope (`activeBookIds.length > 1`): merges
///   categories sharing `(type, normalizedParentName, normalizedChildName)`;
///   icon and color prefer [currentBookId] first (else earliest sorted book);
///   sets `subtitle` to the book's name ONLY when the option exists in 1 book
///   within [activeBookIds], omitting `subtitle` when shared by 2+ books.
List<MergedSearchCategoryOption> buildMergedSearchCategoryGroups({
  required Iterable<SearchCategoryInput> categories,
  required Set<int> activeBookIds,
  required Map<int, String> bookNamesById,
  int? currentBookId,
  List<int>? orderedBookIds,
  int? selectedType,
}) {
  if (activeBookIds.isEmpty) return const <MergedSearchCategoryOption>[];

  final filterByType =
      selectedType == RecordType.expense || selectedType == RecordType.income;

  final inActiveBooks = <SearchCategoryInput>[
    for (final c in categories)
      if (activeBookIds.contains(c.bookId)) c,
  ];
  if (inActiveBooks.isEmpty) return const <MergedSearchCategoryOption>[];

  final byId = <int, SearchCategoryInput>{
    for (final c in inActiveBooks) c.id: c,
  };

  // Keep effectively visible categories (cascading parent isHide & type).
  final visible = <SearchCategoryInput>[];
  for (final c in inActiveBooks) {
    if (c.isHide) continue;
    if (filterByType && c.type != selectedType) continue;
    if (c.parentCatId > 0) {
      final parent = byId[c.parentCatId];
      if (parent == null || parent.isHide || parent.bookId != c.bookId) {
        continue;
      }
      if (filterByType && parent.type != selectedType) continue;
    }
    visible.add(c);
  }
  if (visible.isEmpty) return const <MergedSearchCategoryOption>[];

  final bookRank = <int, int>{};
  if (orderedBookIds != null) {
    for (var i = 0; i < orderedBookIds.length; i++) {
      bookRank.putIfAbsent(orderedBookIds[i], () => i);
    }
  }
  int rankOfBook(int bookId) => bookRank[bookId] ?? (1 << 30) + bookId;

  int compareCategoryOrder(SearchCategoryInput a, SearchCategoryInput b) {
    final byType = a.type.compareTo(b.type);
    if (byType != 0) return byType;
    final bySort = a.sort.compareTo(b.sort);
    if (bySort != 0) return bySort;
    return a.id.compareTo(b.id);
  }

  // Single-book scope: preserve hierarchical parent -> child tree without
  // book-name subtitles.
  if (activeBookIds.length == 1) {
    final topLevel = <SearchCategoryInput>[];
    final childrenByParent = <int, List<SearchCategoryInput>>{};
    for (final c in visible) {
      if (c.parentCatId <= 0) {
        topLevel.add(c);
      } else {
        childrenByParent
            .putIfAbsent(c.parentCatId, () => <SearchCategoryInput>[])
            .add(c);
      }
    }
    topLevel.sort(compareCategoryOrder);
    for (final children in childrenByParent.values) {
      children.sort(compareCategoryOrder);
    }

    final seenKeys = <String>{};
    final out = <MergedSearchCategoryOption>[];

    void emit(SearchCategoryInput c, SearchCategoryInput? parent) {
      final normParent = parent == null ? c.name.trim() : parent.name.trim();
      final normChild = parent == null ? '' : c.name.trim();
      final baseKey = '${c.type}|$normParent|$normChild';
      final key = seenKeys.add(baseKey) ? baseKey : '$baseKey#${c.id}';
      final label = parent == null ? normParent : '$normParent · $normChild';
      final colorHex = _nonEmpty(c.colorFill) ?? _nonEmpty(parent?.colorFill);
      final iconKey = _nonEmpty(c.icon);
      final parentIconKey = _nonEmpty(parent?.icon);
      out.add(
        MergedSearchCategoryOption(
          key: key,
          label: label,
          type: c.type,
          categoryIds: <int>{c.id},
          bookIds: <int>{c.bookId},
          displayName: c.name.trim(),
          subtitle: null,
          iconKey: iconKey,
          parentIconKey: parentIconKey,
          colorHex: colorHex,
          searchKeywords: parent == null
              ? normParent
              : '$normParent $normChild',
        ),
      );
    }

    for (final parent in topLevel) {
      emit(parent, null);
      final children = childrenByParent[parent.id];
      if (children != null) {
        for (final child in children) {
          emit(child, parent);
        }
      }
    }
    return out;
  }

  // Multi-book / all-books scope: smart-merge by
  // (type, normalizedParentName, normalizedChildName).
  int compareVisualPreference(SearchCategoryInput a, SearchCategoryInput b) {
    final aIsCurrent = currentBookId != null && a.bookId == currentBookId;
    final bIsCurrent = currentBookId != null && b.bookId == currentBookId;
    if (aIsCurrent != bIsCurrent) return aIsCurrent ? -1 : 1;
    final byBook = rankOfBook(a.bookId).compareTo(rankOfBook(b.bookId));
    if (byBook != 0) return byBook;
    final bySort = a.sort.compareTo(b.sort);
    if (bySort != 0) return bySort;
    return a.id.compareTo(b.id);
  }

  final parentBuckets = <String, _MergedBucket>{};
  final childBucketsByParentKey = <String, Map<String, _MergedBucket>>{};

  for (final c in visible) {
    if (c.parentCatId <= 0) {
      final normName = c.name.trim();
      final key = '${c.type}|$normName|';
      parentBuckets
          .putIfAbsent(
            key,
            () => _MergedBucket(
              key: key,
              type: c.type,
              parentName: normName,
              childName: '',
            ),
          )
          .add(c, null);
    } else {
      final parent = byId[c.parentCatId];
      if (parent == null) continue;
      final normParent = parent.name.trim();
      final normChild = c.name.trim();
      final parentKey = '${c.type}|$normParent|';
      final childKey = '${c.type}|$normParent|$normChild';
      // Ensure parent bucket exists even if only encountered through children.
      parentBuckets.putIfAbsent(
        parentKey,
        () => _MergedBucket(
          key: parentKey,
          type: c.type,
          parentName: normParent,
          childName: '',
        ),
      );
      final childrenMap = childBucketsByParentKey.putIfAbsent(
        parentKey,
        () => <String, _MergedBucket>{},
      );
      childrenMap
          .putIfAbsent(
            childKey,
            () => _MergedBucket(
              key: childKey,
              type: c.type,
              parentName: normParent,
              childName: normChild,
            ),
          )
          .add(c, parent);
    }
  }

  int compareBuckets(_MergedBucket a, _MergedBucket b) {
    final byType = a.type.compareTo(b.type);
    if (byType != 0) return byType;
    final repA = a.pickRepresentative(compareVisualPreference);
    final repB = b.pickRepresentative(compareVisualPreference);
    if (repA == null && repB == null) return a.key.compareTo(b.key);
    if (repA == null) return 1;
    if (repB == null) return -1;
    return compareVisualPreference(repA.category, repB.category);
  }

  final sortedParents = parentBuckets.values.toList()..sort(compareBuckets);

  MergedSearchCategoryOption buildOption(_MergedBucket bucket) {
    final orderedMembers = bucket.sortedMembers(compareVisualPreference);
    final rep = orderedMembers.first;
    final iconKey =
        _nonEmpty(rep.category.icon) ??
        orderedMembers
            .map((m) => _nonEmpty(m.category.icon))
            .whereType<String>()
            .firstOrNull;
    final parentIconKey =
        _nonEmpty(rep.parent?.icon) ??
        orderedMembers
            .map((m) => _nonEmpty(m.parent?.icon))
            .whereType<String>()
            .firstOrNull;
    final colorHex =
        _nonEmpty(rep.category.colorFill) ??
        _nonEmpty(rep.parent?.colorFill) ??
        orderedMembers
            .map(
              (m) =>
                  _nonEmpty(m.category.colorFill) ??
                  _nonEmpty(m.parent?.colorFill),
            )
            .whereType<String>()
            .firstOrNull;

    final String? subtitle;
    if (bucket.bookIds.length == 1) {
      final onlyBookId = bucket.bookIds.single;
      final name = bookNamesById[onlyBookId]?.trim();
      subtitle = (name != null && name.isNotEmpty) ? name : null;
    } else {
      subtitle = null;
    }

    final isChild = bucket.childName.isNotEmpty;
    final label = isChild
        ? '${bucket.parentName} · ${bucket.childName}'
        : bucket.parentName;
    final displayName = isChild ? bucket.childName : bucket.parentName;
    final keywords = <String>[
      bucket.parentName,
      if (isChild) bucket.childName,
      if (subtitle != null) subtitle,
    ].join(' ');

    return MergedSearchCategoryOption(
      key: bucket.key,
      label: label,
      type: bucket.type,
      categoryIds: Set<int>.unmodifiable(bucket.categoryIds),
      bookIds: Set<int>.unmodifiable(bucket.bookIds),
      displayName: displayName,
      subtitle: subtitle,
      iconKey: iconKey,
      parentIconKey: parentIconKey,
      colorHex: colorHex,
      searchKeywords: keywords,
    );
  }

  final out = <MergedSearchCategoryOption>[];
  for (final parentBucket in sortedParents) {
    if (parentBucket.members.isNotEmpty) {
      out.add(buildOption(parentBucket));
    }
    final childMap = childBucketsByParentKey[parentBucket.key];
    if (childMap != null && childMap.isNotEmpty) {
      final sortedChildren = childMap.values.toList()..sort(compareBuckets);
      for (final childBucket in sortedChildren) {
        if (childBucket.members.isNotEmpty) {
          out.add(buildOption(childBucket));
        }
      }
    }
  }
  return out;
}

/// Expands selected merged category option keys into the union of all underlying
/// `record_category.id`s (returning `null` when nothing is selected).
Set<int>? resolveSelectedSearchCategoryIds(
  Iterable<MergedSearchCategoryOption> options,
  Set<String> selectedKeys,
) {
  if (selectedKeys.isEmpty) return null;
  final ids = <int>{};
  for (final opt in options) {
    if (selectedKeys.contains(opt.key)) {
      ids.addAll(opt.categoryIds);
    }
  }
  return ids.isEmpty ? null : ids;
}

/// Resolves the primary account ID associated with a record for currency
/// fallback when `extra_info.curr` is absent.
int resolveRecordPrimaryAssetId({
  required int type,
  int subType = RecordDirection.none,
  required int assetId,
  required int fromAssetId,
  required int toAssetId,
}) {
  return switch (type) {
    RecordType.transfer => fromAssetId,
    RecordType.balanceAdjust => effectiveBalanceAdjustAssetId(
      fromAssetId,
      assetId,
    ),
    RecordType.reimbursable => effectiveReimburseAssetId(fromAssetId, assetId),
    RecordType.borrowIn || RecordType.collect =>
      toAssetId != noRef
          ? toAssetId
          : (fromAssetId != noRef ? fromAssetId : assetId),
    RecordType.lendOut || RecordType.repay =>
      fromAssetId != noRef
          ? fromAssetId
          : (toAssetId != noRef ? toAssetId : assetId),
    RecordType.debtInterest =>
      subType == RecordDirection.income
          ? (toAssetId != noRef
                ? toAssetId
                : (fromAssetId != noRef ? fromAssetId : assetId))
          : (fromAssetId != noRef
                ? fromAssetId
                : (toAssetId != noRef ? toAssetId : assetId)),
    _ =>
      assetId != noRef
          ? assetId
          : (fromAssetId != noRef ? fromAssetId : toAssetId),
  };
}

/// Resolved currency display metadata for a record row in `SearchPage` and
/// base-currency amount range filtering in `SearchQueries`.
final class RecordSearchCurrencyDisplay {
  const RecordSearchCurrencyDisplay({
    required this.bookedCurrency,
    required this.baseCode,
    required this.baseMinor,
    required this.showBaseEquivalent,
  });

  /// Normalized currency code in which the record was booked (e.g. `'USD'`).
  final String bookedCurrency;

  /// Normalized base currency code (e.g. `'CNY'`).
  final String baseCode;

  /// Non-negative magnitude of the record expressed in [baseCode] minor units.
  final BigInt baseMinor;

  /// `true` iff [bookedCurrency] != [baseCode], signaling the row to display a
  /// secondary `≈ <symbol><amount>` line below the booked amount.
  final bool showBaseEquivalent;
}

CurrencySnapshot? _parseCurrencySnapshotSafe(String? extraInfo) {
  if (extraInfo == null || extraInfo.isEmpty) return null;
  try {
    return RecordExtra.parse(extraInfo).currency;
  } on Failure {
    return null;
  } on FormatException {
    return null;
  }
}

RecordRelations? _parseRelationsSafe(String? relInfo) {
  if (relInfo == null || relInfo.isEmpty) return null;
  try {
    return RecordRelations.parse(relInfo);
  } on Failure {
    return null;
  } on FormatException {
    return null;
  }
}

String _resolveBookedCurrencyForRecord({
  required int type,
  int subType = RecordDirection.none,
  required int assetId,
  required int fromAssetId,
  required int toAssetId,
  required CurrencySnapshot? snap,
  required Map<int, String?> assetCurrenciesById,
  required String targetBase,
}) {
  if (type == RecordType.transfer) {
    if (snap != null && snap.isValid) {
      return normalizeCurrency(snap.sourceCode) ?? targetBase;
    }
    return normalizeCurrency(assetCurrenciesById[fromAssetId]) ?? targetBase;
  }
  if (snap != null && snap.isValid) {
    final ac = normalizeCurrency(snap.assetCode);
    if (ac != null) return ac;
  }
  final primaryAssetId = resolveRecordPrimaryAssetId(
    type: type,
    subType: subType,
    assetId: assetId,
    fromAssetId: fromAssetId,
    toAssetId: toAssetId,
  );
  if (primaryAssetId == noRef) return targetBase;
  return normalizeCurrency(assetCurrenciesById[primaryAssetId]) ?? targetBase;
}

/// Resolves booked currency and base-currency equivalent for a record:
/// - Prefers `extra_info.curr` (`curr.bc == baseCode` -> `curr.bm`);
/// - Falls back to `RateTable.convert` (`HALF_UP`) using the booked account's
///   currency for legacy/imported foreign-account records lacking `curr`.
RecordSearchCurrencyDisplay resolveRecordSearchCurrencyDisplay({
  required int type,
  int subType = RecordDirection.none,
  required BigInt moneyMinor,
  BigInt? discountMinor,
  String? extraInfo,
  required int assetId,
  required int fromAssetId,
  required int toAssetId,
  required Map<int, String?> assetCurrenciesById,
  required RateTable rates,
  String baseCode = baseCurrency,
}) {
  final targetBase = normalizeCurrency(baseCode) ?? baseCurrency;
  final snap = _parseCurrencySnapshotSafe(extraInfo);
  final bookedCurrency = _resolveBookedCurrencyForRecord(
    type: type,
    subType: subType,
    assetId: assetId,
    fromAssetId: fromAssetId,
    toAssetId: toAssetId,
    snap: snap,
    assetCurrenciesById: assetCurrenciesById,
    targetBase: targetBase,
  );

  final BigInt baseMinor;
  if (snap != null && snap.isValid) {
    final snapBase = normalizeCurrency(snap.baseCode);
    final snapAsset = normalizeCurrency(snap.assetCode);
    final snapSource = normalizeCurrency(snap.sourceCode);
    if (snapBase == targetBase && snap.baseAmount != null) {
      baseMinor = snap.baseAmount!.abs();
    } else if (snapAsset == targetBase && snap.assetNet != null) {
      baseMinor = snap.assetNet!.abs();
    } else if (snapSource == targetBase) {
      baseMinor = (snap.sourceGross - (discountMinor ?? BigInt.zero)).abs();
    } else {
      final rawMinor = type == RecordType.transfer
          ? moneyMinor.abs()
          : (snap.assetNet ?? moneyMinor).abs();
      final srcCode = type == RecordType.transfer
          ? (snapSource ?? bookedCurrency)
          : (snapAsset ?? snapSource ?? bookedCurrency);
      baseMinor = rates.convert(rawMinor, srcCode, targetBase).abs();
    }
  } else if (bookedCurrency == targetBase) {
    baseMinor = moneyMinor.abs();
  } else {
    baseMinor = rates
        .convert(moneyMinor.abs(), bookedCurrency, targetBase)
        .abs();
  }

  return RecordSearchCurrencyDisplay(
    bookedCurrency: bookedCurrency,
    baseCode: targetBase,
    baseMinor: baseMinor,
    showBaseEquivalent: bookedCurrency != targetBase,
  );
}

/// Builds a [StatEntry] with unified multi-currency conversion to [baseCode]:
/// - Prefers `extra_info.curr` when it already carries a [baseCode] amount;
/// - Otherwise converts foreign-currency records via [rates.convert] (`HALF_UP`)
///   so `aggregateIncomeExpense(entries, target: baseCode)` never mixes
///   unconverted foreign minor units 1:1 into the base currency total.
StatEntry statEntryWithRateFallback({
  required int type,
  int subType = RecordDirection.none,
  required BigInt moneyMinor,
  BigInt? discountMinor,
  String? extraInfo,
  String? relInfo,
  String? installment,
  bool excludeExIn = false,
  bool excludeBudget = false,
  required int assetId,
  required int fromAssetId,
  required int toAssetId,
  required Map<int, String?> assetCurrenciesById,
  required RateTable rates,
  String baseCode = baseCurrency,
}) {
  final targetBase = normalizeCurrency(baseCode) ?? baseCurrency;
  final snap = _parseCurrencySnapshotSafe(extraInfo);
  final relations = _parseRelationsSafe(relInfo);

  CurrencySnapshot? effectiveSnap = snap;
  if (snap != null && snap.isValid) {
    final snapSource = normalizeCurrency(snap.sourceCode);
    final snapAsset = normalizeCurrency(snap.assetCode);
    final snapBase = normalizeCurrency(snap.baseCode);
    final alreadyHasTarget =
        snapSource == targetBase ||
        (snapAsset == targetBase && snap.assetNet != null) ||
        (snapBase == targetBase && snap.baseAmount != null);
    if (!alreadyHasTarget) {
      final bookedCurrency = _resolveBookedCurrencyForRecord(
        type: type,
        subType: subType,
        assetId: assetId,
        fromAssetId: fromAssetId,
        toAssetId: toAssetId,
        snap: snap,
        assetCurrenciesById: assetCurrenciesById,
        targetBase: targetBase,
      );
      final rawMinor = snap.assetNet ?? moneyMinor;
      final srcCode = snapAsset ?? snapSource ?? bookedCurrency;
      final converted = rates.convert(rawMinor, srcCode, targetBase);
      effectiveSnap = CurrencySnapshot(
        sourceCode: snap.sourceCode,
        sourceGross: snap.sourceGross,
        assetCode: snap.assetCode ?? bookedCurrency,
        assetNet: snap.assetNet ?? moneyMinor,
        baseCode: targetBase,
        baseAmount: converted,
        assetDiscount: snap.assetDiscount,
        baseDiscount: snap.baseDiscount,
      );
    }
  } else {
    final bookedCurrency = _resolveBookedCurrencyForRecord(
      type: type,
      subType: subType,
      assetId: assetId,
      fromAssetId: fromAssetId,
      toAssetId: toAssetId,
      snap: null,
      assetCurrenciesById: assetCurrenciesById,
      targetBase: targetBase,
    );
    if (bookedCurrency != targetBase) {
      final converted = rates.convert(moneyMinor, bookedCurrency, targetBase);
      effectiveSnap = CurrencySnapshot(
        sourceCode: bookedCurrency,
        sourceGross: moneyMinor + (discountMinor ?? BigInt.zero),
        assetCode: bookedCurrency,
        assetNet: moneyMinor,
        baseCode: targetBase,
        baseAmount: converted,
      );
    }
  }

  return StatEntry(
    type: type,
    subType: subType,
    moneyMinor: moneyMinor,
    discountMinor: discountMinor,
    currency: effectiveSnap,
    relations: relations,
    installment: installment,
    excludeExIn: excludeExIn,
    excludeBudget: excludeBudget,
  );
}

String? _nonEmpty(String? value) {
  if (value == null) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

final class _CategoryWithParent {
  const _CategoryWithParent(this.category, this.parent);
  final SearchCategoryInput category;
  final SearchCategoryInput? parent;
}

final class _MergedBucket {
  _MergedBucket({
    required this.key,
    required this.type,
    required this.parentName,
    required this.childName,
  });

  final String key;
  final int type;
  final String parentName;
  final String childName;
  final Set<int> categoryIds = <int>{};
  final Set<int> bookIds = <int>{};
  final List<_CategoryWithParent> members = <_CategoryWithParent>[];

  void add(SearchCategoryInput c, SearchCategoryInput? parent) {
    categoryIds.add(c.id);
    bookIds.add(c.bookId);
    members.add(_CategoryWithParent(c, parent));
  }

  _CategoryWithParent? pickRepresentative(
    int Function(SearchCategoryInput a, SearchCategoryInput b) compare,
  ) {
    if (members.isEmpty) return null;
    var best = members.first;
    for (var i = 1; i < members.length; i++) {
      if (compare(members[i].category, best.category) < 0) {
        best = members[i];
      }
    }
    return best;
  }

  List<_CategoryWithParent> sortedMembers(
    int Function(SearchCategoryInput a, SearchCategoryInput b) compare,
  ) {
    final copy = List<_CategoryWithParent>.of(members);
    copy.sort((a, b) => compare(a.category, b.category));
    return copy;
  }
}
