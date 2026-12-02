import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../../domain/ledger/record_extra.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart'
    show RateTable, normalizeCurrency;
import '../../domain/rules/currency_rates.dart' show baseCurrency, billSnapshot;
import '../../domain/rules/record_keypad_calc.dart' show maxKeypadAmountMinor;
import '../../domain/rules/url_scheme_rules.dart';
import '../../platform/auto_bill_bridge.dart';
import '../../platform/files.dart' show CapabilityState;
import '../db/database.dart';
import '../db/failures.dart';
import '../ledger/ledger_service.dart';
import 'auto_bill_service.dart';
import 'widget_snapshot_service.dart';

/// Outcome of executing a `tallyisle://` URI (`F-033`).
final class UrlSchemeExecutionResult {
  const UrlSchemeExecutionResult({
    required this.rawUri,
    required this.action,
    this.targetRoute,
    this.createdRecordId,
    this.resolvedBookId,
    this.createdDraftId,
    this.smartBillOutcome,
  });

  final String rawUri;
  final UrlSchemeAction action;
  final String? targetRoute;
  final String? createdRecordId;
  final int? resolvedBookId;

  /// Draft id queued (or matched as duplicate) by `smartbill`.
  final int? createdDraftId;

  /// Full tiered ingestion outcome for `smartbill` auto/draft modes.
  final AutoBillIngestOutcome? smartBillOutcome;

  bool get wroteRecord => createdRecordId != null;
}

/// Resolves books/categories/assets/tags and executes URL Scheme commands (`F-033`, `ADR-009`).
final class UrlSchemeService {
  UrlSchemeService(
    this.db, {
    LedgerService? ledgerService,
    AutoBillBridge? bridge,
    AutoBillService? autoBillService,
    WidgetSnapshotService? widgetSnapshotService,
  }) : _ledger = ledgerService ?? LedgerService(db),
       _bridge = bridge,
       _autoBillService = autoBillService,
       _widgetService = widgetSnapshotService;

  final AppDatabase db;
  final LedgerService _ledger;
  final AutoBillBridge? _bridge;
  AutoBillService? _autoBillService;
  final WidgetSnapshotService? _widgetService;

  Future<void> _syncWidgetBestEffort() async {
    try {
      final explicit = _widgetService;
      if (explicit != null) {
        await explicit.syncToPlatform();
        return;
      }
      final fallback = WidgetSnapshotService(db);
      if (fallback.capability.state == CapabilityState.available) {
        await fallback.syncToPlatform();
      }
    } on Object {
      // Widget refresh is best-effort.
    }
  }

  /// Never constructs a second native channel bridge (that would steal the
  /// shared `com.tallyisle/automation` handler).
  AutoBillService get _autoBill => _autoBillService ??= AutoBillService(
    db,
    ledgerService: _ledger,
    bridge: _bridge ?? InMemoryAutoBillBridge(),
  );

  Stream<String>? get onDeepLink => _bridge?.onDeepLink;

  /// Consumes any cold-start pending deep link from [AutoBillBridge] and executes it.
  Future<UrlSchemeExecutionResult?> consumeAndExecutePendingDeepLink({
    String? commandId,
  }) async {
    final bridge = _bridge;
    if (bridge == null) return null;
    final pending = await bridge.consumePendingDeepLink();
    if (pending == null || pending.trim().isEmpty) return null;
    final effectiveCommandId =
        commandId ??
        'deeplink:${sha256.convert(utf8.encode('${db.nowMs()}:$pending')).toString().substring(0, 32)}';
    return executeUri(pending, commandId: effectiveCommandId);
  }

  /// Parses and executes a `tallyisle://` URI (`F-033`).
  ///
  /// - Navigation & `showsheet` URIs return `targetRoute` (and switch `current_book_id`
  ///   when a valid `book` parameter is supplied).
  /// - Direct `addbill` URIs resolve book/category/asset/tags by ID or name and
  ///   write idempotently via `LedgerService.saveRecord` (`ADR-009`).
  Future<UrlSchemeExecutionResult> executeUri(
    String rawUri, {
    required String commandId,
    int? nowMs,
  }) async {
    if (commandId.isEmpty || commandId.length > 128) {
      throw const Failure(FailureCode.validation, '提交标识无效');
    }
    final parsed = parseUrlScheme(rawUri);

    final smart = parsed.smartBill;
    if (smart != null) {
      final mode = smart.effectiveMode;
      final text = smart.text;
      if (mode == SmartBillUrlMode.confirm || text == null || text.isEmpty) {
        return UrlSchemeExecutionResult(
          rawUri: parsed.rawUri,
          action: parsed.action,
          targetRoute: parsed.targetRoute,
        );
      }
      final outcome = await _autoBill.ingestSmartText(
        commandId: commandId,
        text: text,
        sourceApp: smart.sourceApp,
        autoConfirm: mode == SmartBillUrlMode.auto,
      );
      if (outcome.created) {
        await _syncWidgetBestEffort();
      }
      return UrlSchemeExecutionResult(
        rawUri: parsed.rawUri,
        action: parsed.action,
        createdRecordId: outcome.kind == AutoBillIngestKind.autoConfirmed
            ? outcome.recordId
            : null,
        createdDraftId: outcome.draftId,
        smartBillOutcome: outcome,
      );
    }

    if (!parsed.writesDirectly) {
      return guardDatabase(() async {
        AccountBook? resolvedBook;
        if (parsed.bookRef != null) {
          resolvedBook = await _tryFindBook(parsed.bookRef!);
          if (resolvedBook != null) {
            await db
                .into(db.preferences)
                .insertOnConflictUpdate(
                  PreferencesCompanion.insert(
                    key: prefKeyCurrentBookId,
                    value: '${resolvedBook.id}',
                  ),
                );
          }
        }
        var route = parsed.targetRoute;
        if (parsed.action == UrlSchemeAction.stat &&
            parsed.year != null &&
            parsed.month == null &&
            resolvedBook != null) {
          route = Uri(
            path: '/stats/annual',
            queryParameters: {
              'year': '${parsed.year}',
              'bookId': '${resolvedBook.id}',
            },
          ).toString();
        } else if (route != null && route.startsWith('/record/new')) {
          route = await _resolveNewBillRouteRefs(
            route,
            preferredBook: resolvedBook,
          );
        }
        return UrlSchemeExecutionResult(
          rawUri: parsed.rawUri,
          action: parsed.action,
          targetRoute: route,
          resolvedBookId: resolvedBook?.id,
        );
      });
    }

    final params = parsed.addBill!;
    final payloadHash = sha256
        .convert(utf8.encode(jsonEncode(['url-addbill-v1', parsed.rawUri])))
        .toString();

    return guardDatabase(
      () => db.transaction(() async {
        final previous = await (db.select(
          db.writeCommands,
        )..where((t) => t.commandId.equals(commandId))).getSingleOrNull();
        if (previous != null) {
          if (previous.payloadHash != payloadHash) {
            throw const Failure(FailureCode.conflict, '同一提交标识的内容发生变化');
          }
          final sep = previous.resultId.indexOf(':');
          final prevBookId = sep > 0
              ? int.tryParse(previous.resultId.substring(0, sep))
              : null;
          final prevRecordId = sep > 0
              ? previous.resultId.substring(sep + 1)
              : previous.resultId;
          return UrlSchemeExecutionResult(
            rawUri: parsed.rawUri,
            action: parsed.action,
            createdRecordId: prevRecordId,
            resolvedBookId: prevBookId,
          );
        }

        final book = await _resolveBookOrThrow(params.bookRef);
        final categoryId = await _resolveCategoryForAddBill(
          book: book,
          recordType: params.type,
          categoryRef: params.categoryRef,
        );

        final asset1 = await _resolveFundingAsset(
          ref: params.asset1Ref,
          bookId: book.id,
          label: params.type == RecordType.transfer ? '转出账户' : '账户',
        );
        final asset2 = params.type == RecordType.transfer
            ? await _resolveFundingAsset(
                ref: params.asset2Ref,
                bookId: book.id,
                label: '转入账户',
              )
            : null;

        if (params.type == RecordType.transfer) {
          if (asset1 == null || asset2 == null) {
            throw const Failure(
              FailureCode.validation,
              '转账 addbill 必须提供有效的转出账户与转入账户',
            );
          }
          if (asset1.id == asset2.id) {
            throw const Failure(FailureCode.validation, '转出和转入账户不能相同');
          }
        }

        final tagIds = await _resolveTags(params.tagRefs);
        final effectiveTimeMs = params.recordTimeMs ?? nowMs ?? db.nowMs();

        final (
          bookedNetMoney,
          bookedDiscount,
          extra,
        ) = await _buildCurrencyExtra(
          recordType: params.type,
          grossMoney: params.money,
          netMoney: params.netMoney,
          discount: params.discount,
          explicitSourceCurrency: params.sourceCurrency,
          primaryAsset: asset1,
          secondaryAsset: asset2,
        );

        final draft = RecordDraft(
          type: params.type,
          money: bookedNetMoney,
          bookId: book.id,
          recordTime: effectiveTimeMs,
          categoryId: categoryId,
          assetId:
              (params.type == RecordType.transfer ||
                  params.type == RecordType.reimbursable)
              ? noRef
              : (asset1?.id ?? noRef),
          fromAssetId: params.type == RecordType.transfer
              ? asset1!.id
              : (params.type == RecordType.reimbursable
                    ? (asset1?.id ?? noRef)
                    : noRef),
          toAssetId: params.type == RecordType.transfer ? asset2!.id : noRef,
          remark: params.remark,
          excludeBudget: params.excludeBudget,
          excludeExIn: params.excludeExIn,
          discount: bookedDiscount,
          extra: extra,
          fee: params.type == RecordType.transfer ? params.fee : null,
          feeFromTarget: params.feeFromTarget,
          tagIds: tagIds,
        );

        final innerCommandId =
            'url-rec:${sha256.convert(utf8.encode(commandId)).toString()}';
        final recordId = await _ledger.saveRecord(
          commandId: innerCommandId,
          draft: draft,
        );

        await db
            .into(db.writeCommands)
            .insert(
              WriteCommandsCompanion.insert(
                commandId: commandId,
                payloadHash: payloadHash,
                resultId: '${book.id}:$recordId',
                committedAt: db.nowMs(),
              ),
            );

        return UrlSchemeExecutionResult(
          rawUri: parsed.rawUri,
          action: parsed.action,
          createdRecordId: recordId,
          resolvedBookId: book.id,
        );
      }),
    ).then((res) async {
      await _syncWidgetBestEffort();
      return res;
    });
  }

  Future<AccountBook?> _tryFindBook(String ref) async {
    final trimmed = ref.trim();
    if (trimmed.isEmpty) return null;
    final books =
        await (db.select(db.accountBooks)..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.id),
            ]))
            .get();
    final id = int.tryParse(trimmed);
    if (id != null) {
      final byId = books.where((b) => b.id == id).firstOrNull;
      if (byId != null) return byId;
    }
    final lower = trimmed.toLowerCase();
    return books.where((b) => b.name.trim().toLowerCase() == lower).firstOrNull;
  }

  Future<AccountBook> _resolveBookOrThrow(String? bookRef) async {
    if (bookRef != null && bookRef.trim().isNotEmpty) {
      final found = await _tryFindBook(bookRef);
      if (found == null) {
        throw Failure(FailureCode.validation, '找不到账本：$bookRef');
      }
      return found;
    }
    final pref = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(prefKeyCurrentBookId))).getSingleOrNull();
    final currentId = int.tryParse(pref?.value ?? '') ?? 1;
    final byCurrent = await (db.select(
      db.accountBooks,
    )..where((t) => t.id.equals(currentId))).getSingleOrNull();
    if (byCurrent != null) return byCurrent;

    final first =
        await (db.select(db.accountBooks)
              ..orderBy([(t) => OrderingTerm.asc(t.id)])
              ..limit(1))
            .getSingleOrNull();
    if (first == null) {
      throw const Failure(FailureCode.validation, '当前尚无可用账本');
    }
    return first;
  }

  Future<int> _resolveCategoryForAddBill({
    required AccountBook book,
    required int recordType,
    required String? categoryRef,
  }) async {
    if (recordType == RecordType.transfer) return noRef;
    final wantCatType =
        (recordType == RecordType.income ||
            recordType == RecordType.advanceIncome)
        ? RecordType.income
        : RecordType.expense;

    final categories =
        await (db.select(db.recordCategories)
              ..where(
                (t) =>
                    t.accountBookId.equals(book.id) &
                    t.type.equals(wantCatType),
              )
              ..orderBy([
                (t) => OrderingTerm.asc(t.sort),
                (t) => OrderingTerm.asc(t.id),
              ]))
            .get();

    if (categoryRef != null && categoryRef.trim().isNotEmpty) {
      final matched = matchCategoryByRef(categories, categoryRef);
      if (matched == null) {
        throw Failure(
          FailureCode.validation,
          '在账本“${book.name}”中找不到分类：$categoryRef',
        );
      }
      return matched.id;
    }

    final visible = filterVisibleCategories(categories);
    final fallback = visible.firstOrNull ?? categories.firstOrNull;
    if (fallback == null) {
      throw Failure(FailureCode.validation, '账本“${book.name}”下暂无可用分类');
    }
    return fallback.id;
  }

  Future<String> _resolveNewBillRouteRefs(
    String route, {
    AccountBook? preferredBook,
  }) async {
    final uri = Uri.parse(route);
    final q = Map<String, String>.of(uri.queryParameters);
    AccountBook? book = preferredBook;
    if (book == null) {
      try {
        book = await _resolveBookOrThrow(null);
      } on Failure {
        book = null;
      }
    }
    if (book != null) {
      final assets =
          await (db.select(db.assets)..orderBy([
                (t) => OrderingTerm.asc(t.sort),
                (t) => OrderingTerm.asc(t.id),
              ]))
              .get();
      final links = await db.select(db.assetBooks).get();
      void resolveAssetQueryKey(String key) {
        final raw = q[key];
        if (raw == null || raw.trim().isEmpty) return;
        if (int.tryParse(raw.trim()) != null) return;
        final matched =
            matchFundingAssetByRef(
              assets: assets,
              links: links,
              bookId: book!.id,
              rawRef: raw,
            ) ??
            matchFundingAssetByHint(
              assets: assets,
              links: links,
              bookId: book.id,
              rawHint: raw,
            );
        if (matched != null) {
          q[key] = '${matched.id}';
        } else {
          q.remove(key);
        }
      }

      resolveAssetQueryKey('asset');
      resolveAssetQueryKey('from');
      resolveAssetQueryKey('to');

      final rawCategory = q.remove('category');
      if (q['cat'] == null &&
          rawCategory != null &&
          rawCategory.trim().isNotEmpty) {
        final recordType = int.tryParse(q['type'] ?? '') ?? RecordType.expense;
        if (recordType != RecordType.transfer) {
          final wantCatType =
              (recordType == RecordType.income ||
                  recordType == RecordType.advanceIncome)
              ? RecordType.income
              : RecordType.expense;
          final allBookCats =
              await (db.select(db.recordCategories)
                    ..where((t) => t.accountBookId.equals(book!.id))
                    ..orderBy([
                      (t) => OrderingTerm.asc(t.sort),
                      (t) => OrderingTerm.asc(t.id),
                    ]))
                  .get();
          final visibleTyped = filterVisibleCategories(
            allBookCats,
            type: wantCatType,
          );
          final typedAll = allBookCats
              .where((c) => c.type == wantCatType)
              .toList(growable: false);
          final matched =
              matchCategoryByRef(
                visibleTyped,
                rawCategory,
                includeHidden: false,
              ) ??
              matchCategoryByRef(typedAll, rawCategory);
          if (matched != null) {
            q['cat'] = '${matched.id}';
          }
        }
      }
    } else {
      q.remove('category');
      for (final key in const ['asset', 'from', 'to']) {
        final raw = q[key];
        if (raw != null && int.tryParse(raw.trim()) == null) {
          q.remove(key);
        }
      }
    }

    final rawTags = q['tags'];
    if (rawTags != null && rawTags.trim().isNotEmpty) {
      final parts = rawTags
          .split(RegExp(r'[,，]'))
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
      final resolvedIds = await _resolveTags(parts);
      if (resolvedIds.isNotEmpty) {
        q['tags'] = resolvedIds.join(',');
      } else {
        q.remove('tags');
      }
    }

    return Uri(
      path: uri.path,
      queryParameters: q.isEmpty ? null : q,
    ).toString();
  }

  Future<Asset?> _resolveFundingAsset({
    required String? ref,
    required int bookId,
    required String label,
  }) async {
    if (ref == null || ref.trim().isEmpty) return null;
    final assets =
        await (db.select(db.assets)..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.id),
            ]))
            .get();
    final links = await db.select(db.assetBooks).get();
    final matched = matchFundingAssetByRef(
      assets: assets,
      links: links,
      bookId: bookId,
      rawRef: ref,
    );
    if (matched == null) {
      throw Failure(FailureCode.validation, '找不到可用$label：$ref');
    }
    return matched;
  }

  Future<List<String>> _resolveTags(List<String> tagRefs) async {
    if (tagRefs.isEmpty) return const [];
    final allTags = await (db.select(
      db.tags,
    )..where((t) => t.parent.equals(0))).get();
    final out = <String>[];
    for (final rawRef in tagRefs) {
      final trimmed = rawRef.trim();
      if (trimmed.isEmpty) continue;
      final lower = trimmed.toLowerCase();
      final hit =
          allTags.where((t) => t.tagId == trimmed).firstOrNull ??
          allTags
              .where((t) => !t.hidden && t.name.trim().toLowerCase() == lower)
              .firstOrNull ??
          allTags
              .where((t) => t.name.trim().toLowerCase() == lower)
              .firstOrNull;
      if (hit != null && !out.contains(hit.tagId)) {
        out.add(hit.tagId);
      }
    }
    return out;
  }

  Future<(Money, Money?, RecordExtra)> _buildCurrencyExtra({
    required int recordType,
    required Money grossMoney,
    required Money netMoney,
    required Money? discount,
    required String? explicitSourceCurrency,
    required Asset? primaryAsset,
    required Asset? secondaryAsset,
  }) async {
    final extra = RecordExtra();
    final primaryCurrency =
        normalizeCurrency(primaryAsset?.currency) ?? baseCurrency;
    final secondaryCurrency =
        normalizeCurrency(secondaryAsset?.currency) ?? baseCurrency;
    final sourceCurrency = explicitSourceCurrency ?? primaryCurrency;

    if (recordType == RecordType.transfer) {
      final hasTransferDiscount =
          discount != null && discount.storageMinor > BigInt.zero;
      final allBaseCurrency =
          sourceCurrency == baseCurrency &&
          primaryCurrency == baseCurrency &&
          secondaryCurrency == baseCurrency;
      if (!hasTransferDiscount && allBaseCurrency) {
        return (
          Money.minor(netMoney.storageMinor, primaryCurrency),
          null,
          extra,
        );
      }
      final RateTable? rates = allBaseCurrency ? null : await _loadRateTable();
      if (rates != null) {
        if (sourceCurrency != baseCurrency) {
          rates.requireValidRate(sourceCurrency);
        }
        if (primaryCurrency != baseCurrency) {
          rates.requireValidRate(primaryCurrency);
        }
        if (secondaryCurrency != baseCurrency) {
          rates.requireValidRate(secondaryCurrency);
        }
      }
      final grossInFromAc = sourceCurrency == primaryCurrency
          ? grossMoney.storageMinor
          : rates!.convertStrict(
              grossMoney.storageMinor,
              sourceCurrency,
              primaryCurrency,
            );
      if (grossInFromAc > maxKeypadAmountMinor) {
        throw const Failure(FailureCode.validation, '折算后金额超出上限');
      }
      final BigInt discountInFromAc;
      if (!hasTransferDiscount) {
        discountInFromAc = BigInt.zero;
      } else if (sourceCurrency == primaryCurrency) {
        discountInFromAc = discount.storageMinor;
      } else if (discount.storageMinor >= grossMoney.storageMinor) {
        discountInFromAc = grossInFromAc;
      } else {
        final converted = rates!.convertStrict(
          discount.storageMinor,
          sourceCurrency,
          primaryCurrency,
          requirePositiveWhenNonZero: false,
        );
        discountInFromAc = converted > grossInFromAc
            ? grossInFromAc
            : converted;
      }
      final actualOutMinor = grossInFromAc - discountInFromAc;
      final targetInMinor = primaryCurrency == secondaryCurrency
          ? grossInFromAc
          : rates!.convertStrict(
              grossInFromAc,
              primaryCurrency,
              secondaryCurrency,
            );
      if (targetInMinor > maxKeypadAmountMinor) {
        throw const Failure(FailureCode.validation, '折算后目标金额超出上限');
      }
      if (discountInFromAc > BigInt.zero) {
        final actualOutInBase = actualOutMinor == BigInt.zero
            ? BigInt.zero
            : (primaryCurrency == baseCurrency
                  ? actualOutMinor
                  : rates!.convertStrict(
                      actualOutMinor,
                      primaryCurrency,
                      baseCurrency,
                    ));
        final discountInToAc = primaryCurrency == secondaryCurrency
            ? discountInFromAc
            : rates!.convertStrict(
                discountInFromAc,
                primaryCurrency,
                secondaryCurrency,
                requirePositiveWhenNonZero: false,
              );
        final discountInBase = primaryCurrency == baseCurrency
            ? discountInFromAc
            : (secondaryCurrency == baseCurrency
                  ? discountInToAc
                  : rates!.convertStrict(
                      discountInFromAc,
                      primaryCurrency,
                      baseCurrency,
                      requirePositiveWhenNonZero: false,
                    ));
        extra.currency = CurrencySnapshot(
          sourceCode: primaryCurrency,
          sourceGross: actualOutMinor,
          assetCode: secondaryCurrency,
          assetNet: targetInMinor,
          baseCode: baseCurrency,
          baseAmount: actualOutInBase,
          assetDiscount: discountInToAc,
          baseDiscount: discountInBase,
        );
        return (
          Money.minor(actualOutMinor, primaryCurrency),
          Money.minor(discountInFromAc, primaryCurrency),
          extra,
        );
      }
      if (primaryCurrency != baseCurrency ||
          secondaryCurrency != baseCurrency) {
        extra.currency = billSnapshot(
          source: primaryCurrency,
          sourceMinor: actualOutMinor,
          account: secondaryCurrency,
          assetMinor: targetInMinor,
          rates: rates!,
          strict: true,
        );
      }
      return (Money.minor(actualOutMinor, primaryCurrency), null, extra);
    }

    if (sourceCurrency == baseCurrency && primaryCurrency == baseCurrency) {
      return (
        Money.minor(netMoney.storageMinor, primaryCurrency),
        discount,
        extra,
      );
    }

    final rates = await _loadRateTable();
    final discMinor =
        (recordType == RecordType.expense || recordType == RecordType.income) &&
            discount != null &&
            discount.storageMinor > BigInt.zero
        ? discount.storageMinor
        : null;
    final assetNetMinor = sourceCurrency == primaryCurrency
        ? netMoney.storageMinor
        : (netMoney.storageMinor == BigInt.zero
              ? BigInt.zero
              : rates.convertStrict(
                  netMoney.storageMinor,
                  sourceCurrency,
                  primaryCurrency,
                ));
    if (assetNetMinor > maxKeypadAmountMinor) {
      throw const Failure(FailureCode.validation, '折算后金额超出上限');
    }
    extra.currency = billSnapshot(
      source: sourceCurrency,
      sourceMinor: grossMoney.storageMinor,
      account: primaryCurrency,
      assetMinor: assetNetMinor,
      discountMinor: discMinor,
      rates: rates,
      strict: true,
    );
    return (Money.minor(assetNetMinor, primaryCurrency), discount, extra);
  }

  Future<RateTable> _loadRateTable() async {
    final rows = await db.select(db.currencies).get();
    return RateTable.usable([
      for (final c in rows) (code: c.code, rateToAnchor: c.rateToAnchor),
    ]);
  }
}

/// Filters [categories] to effectively visible entries, cascading parent
/// `isHide` to subcategories and dropping orphaned subcategories whose
/// `parentCatId > 0` has no visible parent in [categories].
List<RecordCategory> filterVisibleCategories(
  List<RecordCategory> categories, {
  int? type,
}) {
  final byId = <int, RecordCategory>{for (final c in categories) c.id: c};
  final out = <RecordCategory>[];
  for (final c in categories) {
    if (type != null && c.type != type) continue;
    if (c.isHide) continue;
    if (c.parentCatId > 0) {
      final parent = byId[c.parentCatId];
      if (parent == null || parent.isHide) continue;
      if (type != null && parent.type != type) continue;
    }
    out.add(c);
  }
  return out;
}

/// Shared category resolver supporting numeric `id`, `"父分类>子分类"` path, or name.
RecordCategory? matchCategoryByRef(
  List<RecordCategory> categories,
  String rawRef, {
  bool includeHidden = true,
}) {
  final trimmed = rawRef.trim();
  if (trimmed.isEmpty) return null;

  final visible = filterVisibleCategories(categories);
  final pool = includeHidden ? categories : visible;

  final numericId = int.tryParse(trimmed);
  if (numericId != null) {
    final byId = pool.where((c) => c.id == numericId).firstOrNull;
    if (byId != null) return byId;
  }

  final pathMatch = RegExp(r'^(.+?)\s*[>/／\-]\s*(.+)$').firstMatch(trimmed);
  if (pathMatch != null) {
    final parentName = pathMatch.group(1)!.trim().toLowerCase();
    final childName = pathMatch.group(2)!.trim().toLowerCase();
    final visibleParents = visible
        .where(
          (c) =>
              c.parentCatId <= 0 && c.name.trim().toLowerCase() == parentName,
        )
        .map((c) => c.id)
        .toSet();
    if (visibleParents.isNotEmpty) {
      final visibleChild = visible
          .where(
            (c) =>
                visibleParents.contains(c.parentCatId) &&
                c.name.trim().toLowerCase() == childName,
          )
          .firstOrNull;
      if (visibleChild != null) return visibleChild;
    }
    if (includeHidden) {
      final parents = categories
          .where(
            (c) =>
                c.parentCatId <= 0 && c.name.trim().toLowerCase() == parentName,
          )
          .map((c) => c.id)
          .toSet();
      if (parents.isNotEmpty) {
        final childHit = categories
            .where(
              (c) =>
                  parents.contains(c.parentCatId) &&
                  c.name.trim().toLowerCase() == childName,
            )
            .firstOrNull;
        if (childHit != null) return childHit;
      }
    }
  }

  final lower = trimmed.toLowerCase();
  final visibleHit = visible
      .where((c) => c.name.trim().toLowerCase() == lower)
      .firstOrNull;
  if (visibleHit != null || !includeHidden) return visibleHit;
  return categories
      .where((c) => c.name.trim().toLowerCase() == lower)
      .firstOrNull;
}

/// Shared non-debt funding asset resolver supporting numeric `id` or exact name.
Asset? matchFundingAssetByRef({
  required List<Asset> assets,
  required List<AssetBook> links,
  required int bookId,
  required String rawRef,
}) => _matchAssetInternal(
  assets: assets,
  links: links,
  bookId: bookId,
  ref: rawRef,
  allowSubstringFallback: false,
);

/// Fuzzy funding asset resolver used by payment text & OCR hint pre-matching.
Asset? matchFundingAssetByHint({
  required List<Asset> assets,
  required List<AssetBook> links,
  required int bookId,
  required String? rawHint,
}) {
  if (rawHint == null || rawHint.trim().isEmpty) return null;
  return _matchAssetInternal(
    assets: assets,
    links: links,
    bookId: bookId,
    ref: rawHint,
    allowSubstringFallback: true,
  );
}

Asset? _matchAssetInternal({
  required List<Asset> assets,
  required List<AssetBook> links,
  required int bookId,
  required String ref,
  required bool allowSubstringFallback,
}) {
  final trimmed = ref.trim();
  if (trimmed.isEmpty) return null;

  final boundBooks = <int, Set<int>>{};
  for (final l in links) {
    boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
  }
  bool visibleInBook(Asset a) =>
      boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId);

  final eligible = assets
      .where(
        (a) =>
            a.type != AssetType.debt &&
            a.status == AssetStatus.active &&
            visibleInBook(a),
      )
      .toList(growable: false);

  final numericId = int.tryParse(trimmed);
  if (numericId != null) {
    final byId = eligible.where((a) => a.id == numericId).firstOrNull;
    if (byId != null) return byId;
  }

  final lower = trimmed.toLowerCase();
  final exactCandidates = eligible
      .where((a) => a.name.trim().toLowerCase() == lower)
      .toList(growable: false);
  if (exactCandidates.isNotEmpty) {
    return exactCandidates.first;
  }

  if (!allowSubstringFallback) return null;

  final fuzzyCandidates = eligible
      .where((a) {
        final nameLower = a.name.trim().toLowerCase();
        return nameLower.isNotEmpty &&
            (lower.contains(nameLower) || nameLower.contains(lower));
      })
      .toList(growable: false);
  if (fuzzyCandidates.isEmpty) return null;
  fuzzyCandidates.sort((a, b) => b.name.length.compareTo(a.name.length));
  return fuzzyCandidates.first;
}
