import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../../domain/ledger/record_extra.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart'
    show RateTable, normalizeCurrency;
import '../../domain/rules/auto_map_rules.dart';
import '../../domain/rules/category_lexicon_rules.dart';
import '../../domain/rules/currency_rates.dart'
    show baseCurrency, billSnapshot, transferSnapshot;
import '../../domain/rules/record_keypad_calc.dart' show maxKeypadAmountMinor;
import '../../domain/rules/smart_bill_nlp_rules.dart';
import '../../domain/rules/url_scheme_rules.dart' show autoBillHubRoute;
import '../../platform/auto_bill_bridge.dart';
import '../db/database.dart';
import '../db/failures.dart';
import '../ledger/ledger_service.dart';
import 'ocr_service.dart' show AiBillParserClient;
import 'url_scheme_service.dart'
    show filterVisibleCategories, matchCategoryByRef, matchFundingAssetByHint;

/// `ti_preference` key holding the recent capture log used for cross-channel
/// 15 s dedup and auto-confirm undo bookkeeping (zero DDL).
const String prefKeyAutoBillRecentCaptures = 'auto_bill_recent_captures';
const String _recentCapturesPreferenceKey = prefKeyAutoBillRecentCaptures;

/// Data & application service for `docs/modules/auto-bill-ocr.md` R1, R2 auto-bookkeeping keyword rules,
/// payment notification text ingestion, tiered auto-confirmation, draft inbox,
/// prompt actions and native capture bridges.
final class AutoBillService {
  AutoBillService(
    this.db, {
    LedgerService? ledgerService,
    AutoBillBridge? bridge,
    AiBillParserClient? aiClient,
    Future<void> Function()? afterChange,
  }) : _ledger = ledgerService ?? LedgerService(db),
       _bridge = bridge ?? createAutoBillBridge(),
       _aiClient = aiClient,
       _afterChange = afterChange;

  final AppDatabase db;
  final LedgerService _ledger;
  final AutoBillBridge _bridge;
  final AiBillParserClient? _aiClient;
  final Future<void> Function()? _afterChange;

  /// Async FIFO single-flight mutex serializing native capture queue drains
  /// and single-event ingestion so fast-track notification taps, lifecycle Step
  /// ③ catch-up, and manual page pulls never race or double-consume
  /// `_bridge.consumeCapturedEvents()`.
  Future<void> _captureIngestChain = Future<void>.value();

  Future<T> _runCaptureIngestExclusive<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _captureIngestChain = _captureIngestChain.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  AutoBillBridge get bridge => _bridge;

  /// Queries honest Android `AccessibilityService` status (`已开启` / `未开启` / `当前平台不支持`).
  Future<AccessibilityBridgeStatus> getAccessibilityStatus() =>
      _bridge.getAccessibilityStatus();

  /// Opens Android system accessibility settings when supported.
  Future<bool> openAccessibilitySettings() =>
      _bridge.openAccessibilitySettings();

  /// Android notification-listener status (`已开启` / `未开启` / `当前平台不支持`).
  Future<AutoBillPermissionStatus> getNotificationListenerStatus() =>
      _bridge.getNotificationListenerStatus();

  Future<bool> openNotificationListenerSettings() =>
      _bridge.openNotificationListenerSettings();

  /// Android overlay permission (`已授权` / `未授权` / `当前平台不支持`).
  Future<AutoBillPermissionStatus> getOverlayPermissionStatus() =>
      _bridge.getOverlayPermissionStatus();

  Future<bool> openOverlaySettings() => _bridge.openOverlaySettings();

  /// Watches all user-defined `auto_map` keyword rules (`key != KEY_DRAFT && key != KEY_CONFIG`).
  Stream<List<AutoMapRule>> watchRules() =>
      (db.select(
        db.autoMaps,
      )..orderBy([(t) => OrderingTerm.desc(t.id)])).watch().map(
        (rows) => [
          for (final row in rows)
            if (isAutoMapRuleKey(row.key))
              AutoMapRule(
                id: row.id,
                key: row.key,
                info: AutoMapInfo.parse(row.mapInfo),
              ),
        ],
      );

  /// Loads all user-defined `auto_map` keyword rules once.
  Future<List<AutoMapRule>> listRules() => guardDatabase(() async {
    final rows = await (db.select(
      db.autoMaps,
    )..orderBy([(t) => OrderingTerm.desc(t.id)])).get();
    return [
      for (final row in rows)
        if (isAutoMapRuleKey(row.key))
          AutoMapRule(
            id: row.id,
            key: row.key,
            info: AutoMapInfo.parse(row.mapInfo),
          ),
    ];
  });

  /// Watches all pending drafts (`auto_map.key == 'KEY_DRAFT'`), including `.penny` imported drafts.
  Stream<List<AutoBillDraft>> watchDrafts() =>
      (db.select(db.autoMaps)
            ..where((t) => t.key.equals(autoMapDraftKey))
            ..orderBy([(t) => OrderingTerm.desc(t.id)]))
          .watch()
          .map((rows) {
            final now = db.nowMs();
            final out = <AutoBillDraft>[];
            for (final row in rows) {
              try {
                out.add(
                  AutoBillDraft.parse(
                    row.draft,
                    id: row.id,
                    fallbackNowMs: now,
                  ),
                );
              } on Failure {
                // Skip structurally corrupt draft JSON without crashing the inbox stream.
              }
            }
            return out;
          });

  /// Loads all pending drafts once.
  Future<List<AutoBillDraft>> listDrafts() => guardDatabase(() async {
    final rows =
        await (db.select(db.autoMaps)
              ..where((t) => t.key.equals(autoMapDraftKey))
              ..orderBy([(t) => OrderingTerm.desc(t.id)]))
            .get();
    final now = db.nowMs();
    final out = <AutoBillDraft>[];
    for (final row in rows) {
      try {
        out.add(AutoBillDraft.parse(row.draft, id: row.id, fallbackNowMs: now));
      } on Failure {
        // Skip corrupt rows.
      }
    }
    return out;
  });

  Future<T> _command<T>(
    String commandId,
    List<Object?> payload,
    Future<String> Function() body,
    T Function(String resultId) decodeResult,
  ) async {
    if (commandId.isEmpty || commandId.length > 128) {
      throw const Failure(FailureCode.validation, '提交标识无效');
    }
    final hash = sha256.convert(utf8.encode(jsonEncode(payload))).toString();
    return guardDatabase(
      () => db.transaction(() async {
        final prev = await (db.select(
          db.writeCommands,
        )..where((t) => t.commandId.equals(commandId))).getSingleOrNull();
        if (prev != null) {
          if (prev.payloadHash != hash) {
            throw const Failure(FailureCode.conflict, '同一提交标识的内容发生变化');
          }
          return decodeResult(prev.resultId);
        }
        final resultId = await body();
        await db
            .into(db.writeCommands)
            .insert(
              WriteCommandsCompanion.insert(
                commandId: commandId,
                payloadHash: hash,
                resultId: resultId,
                committedAt: db.nowMs(),
              ),
            );
        return decodeResult(resultId);
      }),
    );
  }

  /// Creates or updates a keyword mapping rule in `auto_map` (`docs/modules/auto-bill-ocr.md` R2).
  Future<int> saveRule({
    required String commandId,
    int? id,
    required String key,
    required AutoMapInfo info,
  }) => _command(
    commandId,
    ['auto-map-save-rule-v1', id, key, info.encode()],
    () async {
      final cleanKey = validateAutoMapRuleKey(key);
      if (!info.hasAnyMapping) {
        throw const Failure(FailureCode.validation, '请至少配置一项映射目标（账户或分类）');
      }
      await _validateRuleTargets(info);

      final existingRows = await db.select(db.autoMaps).get();
      final duplicate = existingRows
          .where(
            (r) =>
                isAutoMapRuleKey(r.key) &&
                r.id != id &&
                r.key.trim().toLowerCase() == cleanKey.toLowerCase(),
          )
          .firstOrNull;
      if (duplicate != null) {
        throw Failure(FailureCode.conflict, '关键词“$cleanKey”已存在映射规则，请直接编辑原有规则');
      }

      if (id != null) {
        final target = existingRows
            .where((r) => r.id == id && isAutoMapRuleKey(r.key))
            .firstOrNull;
        if (target == null) {
          throw const Failure(FailureCode.conflict, '该映射规则不存在或已删除');
        }
        await (db.update(db.autoMaps)..where((t) => t.id.equals(id))).write(
          AutoMapsCompanion(
            key: Value(cleanKey),
            mapInfo: Value(info.encode()),
          ),
        );
        return '$id';
      }

      final insertedId = await db
          .into(db.autoMaps)
          .insert(
            AutoMapsCompanion.insert(
              key: cleanKey,
              mapInfo: Value(info.encode()),
            ),
          );
      return '$insertedId';
    },
    int.parse,
  );

  /// Deletes a user mapping rule from `auto_map`.
  Future<void> deleteRule({required String commandId, required int id}) =>
      _command(commandId, ['auto-map-delete-rule-v1', id], () async {
        await (db.delete(db.autoMaps)..where(
              (t) =>
                  t.id.equals(id) &
                  t.key.isNotIn(const [autoMapDraftKey, autoMapConfigKey]),
            ))
            .go();
        return '$id';
      }, (_) {});

  /// Watches [AutoBillSettings] (`ti_preference['auto_bill_settings']`).
  Stream<AutoBillSettings> watchSettings() =>
      (db.select(db.preferences)
            ..where((t) => t.key.equals(autoBillSettingsPreferenceKey)))
          .watchSingleOrNull()
          .map((row) => AutoBillSettings.parse(row?.value));

  /// Reads [AutoBillSettings] once.
  Future<AutoBillSettings> getSettings() => guardDatabase(
    () => _readPreference(autoBillSettingsPreferenceKey),
  ).then(AutoBillSettings.parse);

  /// Persists [settings] and pushes capture switches / prompt mode / pick
  /// lists to native (`syncAndroidAutoBillConfig`, best-effort).
  Future<AutoBillSettings> saveSettings({
    required String commandId,
    required AutoBillSettings settings,
  }) async {
    final encodedSettings = settings.encode();
    final saved = await _command(
      commandId,
      ['auto-bill-save-settings-v1', encodedSettings],
      () async {
        var jsonToStore = encodedSettings;
        final prevRaw = await _readPreference(autoBillSettingsPreferenceKey);
        if (prevRaw != null && prevRaw.trim().isNotEmpty) {
          try {
            final prevMap = jsonDecode(prevRaw);
            final nextMap = jsonDecode(encodedSettings);
            if (prevMap is Map &&
                nextMap is Map &&
                prevMap.containsKey('customRegexRules') &&
                !nextMap.containsKey('customRegexRules')) {
              jsonToStore = jsonEncode(<String, Object?>{
                for (final e in nextMap.entries) '${e.key}': e.value,
                'customRegexRules': prevMap['customRegexRules'],
              });
            }
          } on FormatException {
            // Keep encodedSettings as-is.
          }
        }
        await _writePreference(autoBillSettingsPreferenceKey, jsonToStore);
        return jsonToStore;
      },
      AutoBillSettings.parse,
    );
    await syncNativeConfig(settings: saved);
    return saved;
  }

  /// Reads normalized user custom offline regex rules from
  /// `ti_preference['auto_bill_settings']`.
  Future<List<CustomRegexExtractRule>> getCustomRegexRules() => guardDatabase(
    () => _readPreference(autoBillSettingsPreferenceKey),
  ).then(parseCustomRegexRulesFromSettingsJson);

  /// Validates, persists [rules] into `ti_preference['auto_bill_settings']`
  /// (`customRegexRules` JSON array), and syncs native Android capture config.
  Future<List<CustomRegexExtractRule>> saveCustomRegexRules({
    required String commandId,
    required List<CustomRegexExtractRule> rules,
  }) async {
    final normalized = normalizeCustomRegexExtractRules(rules, strict: true);
    final rulesJson = [for (final r in normalized) r.toJson()];
    final saved = await _command(
      commandId,
      ['auto-bill-save-custom-regex-v1', rulesJson],
      () async {
        final prevRaw = await _readPreference(autoBillSettingsPreferenceKey);
        Map<String, Object?> merged;
        try {
          final decoded = prevRaw == null || prevRaw.trim().isEmpty
              ? null
              : jsonDecode(prevRaw);
          if (decoded is Map) {
            merged = <String, Object?>{
              for (final e in decoded.entries) '${e.key}': e.value,
            };
          } else {
            merged =
                jsonDecode(const AutoBillSettings().encode())
                    as Map<String, Object?>;
          }
        } on FormatException {
          merged =
              jsonDecode(const AutoBillSettings().encode())
                  as Map<String, Object?>;
        }
        merged['customRegexRules'] = rulesJson;
        await _writePreference(
          autoBillSettingsPreferenceKey,
          jsonEncode(merged),
        );
        return jsonEncode(rulesJson);
      },
      (raw) => normalizeCustomRegexExtractRules(jsonDecode(raw) as List),
    );
    await syncNativeConfig();
    return saved;
  }

  /// Pushes current settings + category/asset pick lists to native.
  Future<bool> syncNativeConfig({AutoBillSettings? settings}) async {
    try {
      final rawPref = await guardDatabase(
        () => _readPreference(autoBillSettingsPreferenceKey),
      );
      final effective = settings ?? AutoBillSettings.parse(rawPref);
      final customRegexRules = parseCustomRegexRulesFromSettingsJson(rawPref);
      final config = await guardDatabase(() async {
        final book = await _resolveBook(null);
        final cats =
            await (db.select(db.recordCategories)
                  ..where((t) => t.accountBookId.equals(book.id))
                  ..orderBy([
                    (t) => OrderingTerm.asc(t.sort),
                    (t) => OrderingTerm.asc(t.id),
                  ]))
                .get();
        final assets =
            await (db.select(db.assets)..orderBy([
                  (t) => OrderingTerm.asc(t.sort),
                  (t) => OrderingTerm.asc(t.id),
                ]))
                .get();
        final links = await db.select(db.assetBooks).get();
        final boundBooks = <int, Set<int>>{};
        for (final l in links) {
          boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
        }
        final visibleCats = filterVisibleCategories(cats);
        return AutoBillNativeConfig(
          enableNotificationCapture: effective.enableNotificationCapture,
          enableAccessibilityCapture: effective.enableAccessibilityCapture,
          promptMode: effective.promptMode.wireKey,
          captureStrictness: effective.captureStrictness.wireKey,
          excludedKeywords: normalizeAutoBillExcludedKeywords(
            effective.excludedKeywords,
          ),
          monitoredPackages: effective.effectiveMonitoredPackages,
          customRegexRules: [for (final r in customRegexRules) r.toJson()],
          categories: [
            for (final c in visibleCats)
              if (c.type == RecordType.expense || c.type == RecordType.income)
                {
                  'id': c.id,
                  'name': c.name,
                  'type': c.type,
                  'parentId': c.parentCatId,
                },
          ],
          assets: [
            for (final a in assets)
              if (a.type != AssetType.debt &&
                  a.status == AssetStatus.active &&
                  (boundBooks[a.id] == null ||
                      boundBooks[a.id]!.contains(book.id)))
                {'id': a.id, 'name': a.name},
          ],
        );
      });
      return await _bridge.syncAndroidAutoBillConfig(config);
    } on Failure {
      return false;
    }
  }

  /// Watches the optional user AI parser config (`ai_bill_parser_config`).
  Stream<AiBillParserConfig> watchAiParserConfig() =>
      (db.select(db.preferences)
            ..where((t) => t.key.equals(aiBillParserConfigPreferenceKey)))
          .watchSingleOrNull()
          .map((row) => AiBillParserConfig.parse(row?.value));

  Future<AiBillParserConfig> getAiParserConfig() => guardDatabase(
    () => _readPreference(aiBillParserConfigPreferenceKey),
  ).then(AiBillParserConfig.parse);

  /// Validates and persists [config] (`ti_preference`, zero DDL).
  /// Never writes plaintext `apiKey` or `customHeaders` into `ti_write_command`.
  Future<AiBillParserConfig> saveAiParserConfig({
    required String commandId,
    required AiBillParserConfig config,
  }) async {
    final validated = config.validated();
    return _command(
      commandId,
      ['ai-parser-save-config-v1', validated.encode()],
      () async {
        await _scrubSecretWriteCommandResults();
        if (validated == const AiBillParserConfig()) {
          await (db.delete(
            db.preferences,
          )..where((t) => t.key.equals(aiBillParserConfigPreferenceKey))).go();
        } else {
          await _writePreference(
            aiBillParserConfigPreferenceKey,
            validated.encode(),
          );
        }
        return 'ok';
      },
      (_) => validated,
    );
  }

  Future<void> _scrubSecretWriteCommandResults() =>
      (db.update(db.writeCommands)..where(
            (t) =>
                t.resultId.like('%"apiKey"%') |
                t.resultId.like('%"customHeaders"%'),
          ))
          .write(const WriteCommandsCompanion(resultId: Value('redacted')));

  Future<String?> _readPreference(String key) async {
    final row = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(key))).getSingleOrNull();
    return row?.value;
  }

  Future<void> _writePreference(String key, String value) => db
      .into(db.preferences)
      .insertOnConflictUpdate(
        PreferencesCompanion.insert(key: key, value: value),
      );

  /// Parses payment text (WeChat/Alipay/UnionPay/SMS), applies `auto_map` rules,
  /// and inserts a pending draft into `auto_map` (`key = 'KEY_DRAFT'`).
  ///
  /// Backward-compatible wrapper: never auto-confirms and returns the draft id
  /// (existing or new), or `null` when [allowNonPaymentSkip] skipped non-payment
  /// text. Use [ingestPaymentTextWithOutcome] for tiered auto-confirmation.
  Future<int?> ingestPaymentText({
    required String commandId,
    required String rawText,
    String? packageName,
    int? capturedAtMs,
    bool allowNonPaymentSkip = false,
  }) async {
    final outcome = await ingestPaymentTextWithOutcome(
      commandId: commandId,
      rawText: rawText,
      packageName: packageName,
      capturedAtMs: capturedAtMs,
      allowNonPaymentSkip: allowNonPaymentSkip,
      allowAutoConfirm: false,
      dispatchPrompt: false,
    );
    return outcome.draftId;
  }

  /// Tiered ingestion (decisions 1 / 2 / 7 / 9):
  /// 1. Parse with `parsePaymentText`; when that fails on user-supplied text
  ///    (not background captures) fall back to `parseNaturalLanguageBill`,
  ///    then the optional user AI endpoint.
  /// 2. Apply `auto_map` rules; dedupe against pending drafts and recent
  ///    captures (same fingerprint, or cross-channel within 15 s).
  /// 3. When [allowAutoConfirm], `AutoBillSettings.autoConfirmMatchedRules` and
  ///    `AutoMapMatchResult.canAutoConfirm` all pass, book directly via
  ///    `LedgerService.saveRecord` in the same transaction; otherwise queue a
  ///    `KEY_DRAFT`.
  /// 4. When [dispatchPrompt], ask native to show the configured prompt.
  Future<AutoBillIngestOutcome> ingestPaymentTextWithOutcome({
    required String commandId,
    required String rawText,
    String? packageName,
    int? capturedAtMs,
    bool allowNonPaymentSkip = false,
    bool? allowColloquialFallback,
    String? channel,
    String? captureId,
    bool allowAutoConfirm = true,
    bool dispatchPrompt = true,
    bool customRegexOnly = false,
    bool allowAiFallback = true,
  }) async {
    final normalizedChannel = channel?.trim().isEmpty ?? true
        ? null
        : channel!.trim();
    final cleanCaptureId = captureId?.trim().isEmpty ?? true
        ? null
        : captureId!.trim();
    final effectiveAllowColloquial =
        !customRegexOnly && (allowColloquialFallback ?? !allowNonPaymentSkip);
    // P3-02: Background `app_intent` must NEVER invoke external AI endpoints on
    // rejected/missed texts; AI fallback is reserved for interactive smart parse.
    final effectiveAllowAi =
        allowAiFallback &&
        effectiveAllowColloquial &&
        normalizedChannel != captureChannelAppIntent &&
        !allowNonPaymentSkip;
    final rawSettingsJson = await guardDatabase(
      () => _readPreference(autoBillSettingsPreferenceKey),
    );
    final settings = AutoBillSettings.parse(rawSettingsJson);
    final customRegexRules = parseCustomRegexRulesFromSettingsJson(
      rawSettingsJson,
    );
    final normalizedExcluded = normalizeAutoBillExcludedKeywords(
      settings.excludedKeywords,
    );
    final payload = <Object?>[
      'auto-bill-ingest-v2',
      rawText,
      packageName,
      capturedAtMs,
      allowNonPaymentSkip,
      normalizedChannel,
      allowAutoConfirm,
      settings.captureStrictness.wireKey,
      if (normalizedExcluded.isNotEmpty) normalizedExcluded,
      if (customRegexRules.isNotEmpty)
        [for (final r in customRegexRules) r.toJson()],
      if (allowColloquialFallback != null)
        'colloquial:$allowColloquialFallback',
      if (customRegexOnly) 'customOnly',
      if (!allowAiFallback) 'noAi',
    ];
    final replay = await _replayIfCommitted(commandId, payload);
    if (replay != null) return AutoBillIngestOutcome.decode(replay);

    final fallbackMs = capturedAtMs ?? db.nowMs();
    final candidate = await _preParse(
      rawText,
      packageName: packageName,
      fallbackMs: fallbackMs,
      allowColloquialFallback: effectiveAllowColloquial,
      allowAiFallback: effectiveAllowAi,
      strictness: settings.captureStrictness,
      excludedKeywords: normalizedExcluded,
      customRegexRules: customRegexRules,
      customRegexOnly: customRegexOnly,
    );

    var executed = false;
    AutoBillPromptRequest? prompt;
    final outcome = await _command<AutoBillIngestOutcome>(
      commandId,
      payload,
      () async {
        executed = true;
        if (candidate == null) {
          if (allowNonPaymentSkip) return '';
          throw const Failure(FailureCode.validation, '未从文本中识别出有效收支金额，请检查粘贴内容');
        }
        final (result, request) = await _ingestCandidate(
          candidate,
          innerCommandSeed: commandId,
          channel: normalizedChannel,
          captureId: cleanCaptureId,
          captureMs: capturedAtMs ?? candidate.recordTimeMs,
          allowAutoConfirm: allowAutoConfirm,
        );
        prompt = request;
        return result.encode();
      },
      AutoBillIngestOutcome.decode,
    );

    if (executed && outcome.created) {
      final request = prompt;
      if (dispatchPrompt && request != null) {
        try {
          await _bridge.showAutoBillPrompt(request);
        } on Object {
          // Prompts are best-effort; the draft / record is already committed.
        }
      }
      await _notifyChanged();
    }
    return outcome;
  }

  /// Ingests text from `tallyisle://smartbill`, the smart quick sheet, a
  /// share, or an iOS shortcut. [autoConfirm] `false` always queues a draft.
  Future<AutoBillIngestOutcome> ingestSmartText({
    required String commandId,
    required String text,
    String? sourceApp,
    bool autoConfirm = true,
    bool dispatchPrompt = true,
  }) => ingestPaymentTextWithOutcome(
    commandId: commandId,
    rawText: text,
    packageName: sourceApp,
    allowAutoConfirm: autoConfirm,
    dispatchPrompt: dispatchPrompt,
  );

  Future<void> _notifyChanged() async {
    final hook = _afterChange;
    if (hook == null) return;
    try {
      await hook();
    } on Object {
      // Widget refresh is best-effort.
    }
  }

  Future<String?> _replayIfCommitted(
    String commandId,
    List<Object?> payload,
  ) async {
    if (commandId.isEmpty || commandId.length > 128) return null;
    final prev = await guardDatabase(
      () => (db.select(
        db.writeCommands,
      )..where((t) => t.commandId.equals(commandId))).getSingleOrNull(),
    );
    if (prev == null) return null;
    final hash = sha256.convert(utf8.encode(jsonEncode(payload))).toString();
    if (prev.payloadHash != hash) {
      throw const Failure(FailureCode.conflict, '同一提交标识的内容发生变化');
    }
    return prev.resultId;
  }

  Future<_IngestCandidate?> _preParse(
    String rawText, {
    required String? packageName,
    required int fallbackMs,
    required bool allowColloquialFallback,
    required bool allowAiFallback,
    required AutoBillCaptureStrictness strictness,
    List<String> excludedKeywords = const [],
    List<CustomRegexExtractRule> customRegexRules = const [],
    bool customRegexOnly = false,
  }) async {
    final normalized = rawText.replaceAll('\r\n', '\n').trim();
    if (normalized.isEmpty) return null;
    if (matchesAutoBillExcludedKeywords(normalized, excludedKeywords)) {
      return null;
    }
    final parsed = parsePaymentText(
      rawText,
      packageOrApp: packageName,
      fallbackNowMs: fallbackMs,
      strictness: strictness,
      excludedKeywords: excludedKeywords,
      customRegexRules: customRegexRules,
      customRegexOnly: customRegexOnly,
    );
    if (parsed != null) return _IngestCandidate.fromPayment(parsed);
    if (customRegexOnly || !allowColloquialFallback) return null;
    if (isExplicitlyRejectedPaymentNoise(rawText, strictness: strictness)) {
      return null;
    }

    final (categoryNames, assetNames) = await guardDatabase(_pickListNames);
    final nlp = parseNaturalLanguageBill(
      rawText,
      nowMs: fallbackMs,
      categoryNames: categoryNames,
      assetNames: assetNames,
    );

    final client = _aiClient;
    if (allowAiFallback &&
        client != null &&
        (nlp == null || nlp.confidence == SmartBillConfidence.low)) {
      final aiConfig = await getAiParserConfig();
      if (aiConfig.isConfigured) {
        try {
          final bills = await client.parseText(
            rawText,
            config: aiConfig,
            nowMs: fallbackMs,
            categoryNames: categoryNames,
            assetNames: assetNames,
          );
          if (bills.isNotEmpty) {
            return _IngestCandidate.fromSmart(
              bills.first,
              sourceApp: friendlyAutoBillAppName(packageName),
            );
          }
        } on Failure {
          // Fall through to the offline result.
        }
      }
    }
    if (nlp == null) return null;
    return _IngestCandidate.fromSmart(
      nlp,
      sourceApp: packageName == null || packageName.trim().isEmpty
          ? '口语识账'
          : friendlyAutoBillAppName(packageName),
    );
  }

  Future<(List<String>, List<String>)> _pickListNames() async {
    final book = await _resolveBook(null);
    final cats = await (db.select(
      db.recordCategories,
    )..where((t) => t.accountBookId.equals(book.id))).get();
    final assets = await db.select(db.assets).get();
    final links = await db.select(db.assetBooks).get();
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    final visibleCats = filterVisibleCategories(cats);
    return (
      [for (final c in visibleCats) c.name],
      [
        for (final a in assets)
          if (a.type != AssetType.debt &&
              a.status == AssetStatus.active &&
              (boundBooks[a.id] == null || boundBooks[a.id]!.contains(book.id)))
            a.name,
      ],
    );
  }

  /// Core decision inside the caller's transaction.
  Future<(AutoBillIngestOutcome, AutoBillPromptRequest?)> _ingestCandidate(
    _IngestCandidate parsed, {
    required String innerCommandSeed,
    required String? channel,
    String? captureId,
    required int captureMs,
    required bool allowAutoConfirm,
  }) async {
    if (parsed.money.units <= BigInt.zero ||
        parsed.money.storageMinor > maxKeypadAmountMinor) {
      throw const Failure(
        FailureCode.validation,
        '入账金额须大于 0 且不能超过 88888888888.00',
      );
    }
    if (parsed.discount != null &&
        (parsed.discount!.isNegative ||
            parsed.discount!.storageMinor > maxKeypadAmountMinor)) {
      throw const Failure(FailureCode.validation, '优惠金额无效');
    }
    final settings = AutoBillSettings.parse(
      await _readPreference(autoBillSettingsPreferenceKey),
    );
    final rules = await _loadRulesInternal();
    final matched = matchAutoMapRules(rules, [
      parsed.merchant,
      ?parsed.accountHint1,
      ?parsed.accountHint2,
      ?parsed.categoryHint,
      parsed.sourceApp,
      parsed.rawText,
    ]);

    final book = await _resolveBook(matched.bookId);
    final recordType = matched.recordType ?? parsed.recordType;

    // Strict prefill isolation: `ruleCategoryId` ONLY comes from explicit user
    // `auto_map` keyword rules so `canAutoConfirm` NEVER triggers from lexicon.
    final ruleCategoryId = await _tryPreMatchCategory(
      bookId: book.id,
      recordType: recordType,
      explicitId: matched.categoryId,
      hint: null,
    );
    final resolvedCatId =
        ruleCategoryId ??
        await _inferDraftPrefillCategory(
          bookId: book.id,
          recordType: recordType,
          parsed: parsed,
        );

    final assets =
        await (db.select(db.assets)..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.id),
            ]))
            .get();
    final links = await db.select(db.assetBooks).get();
    final bankCards = await db.select(db.bankCards).get();

    final ruleAssetId = _verifyFundingAssetId(
      assets,
      links: links,
      bookId: book.id,
      id: matched.assetId,
    );
    final hint1Tail =
        parsed.cardTail ?? extractFourDigitCardTail(parsed.accountHint1);
    final directHintAssetId = hint1Tail != null
        ? null
        : matchFundingAssetByHint(
            assets: assets,
            links: links,
            bookId: book.id,
            rawHint: parsed.accountHint1 ?? parsed.sourceApp,
          )?.id;
    final tailClaimedAssetId =
        (ruleAssetId == null && directHintAssetId == null)
        ? (_claimAssetByBankCardOrTail(
                bankCards: bankCards,
                assets: assets,
                links: links,
                bookId: book.id,
                cardTail: parsed.cardTail,
                rawHint: parsed.accountHint1,
                rawText: parsed.rawText,
                sourceApp: parsed.sourceApp,
              ) ??
              (hint1Tail != null &&
                      _countTailMatches(
                            bankCards: bankCards,
                            assets: assets,
                            links: links,
                            bookId: book.id,
                            tail: hint1Tail,
                          ) ==
                          0
                  ? matchFundingAssetByHint(
                      assets: assets,
                      links: links,
                      bookId: book.id,
                      rawHint: parsed.accountHint1,
                    )?.id
                  : null))
        : null;
    // `autoConfirmAssetId` strictly excludes `tailClaimedAssetId` so tail
    // inference only prefills pending drafts and NEVER triggers auto-booking.
    final autoConfirmAssetId = ruleAssetId ?? directHintAssetId;
    final resolvedAssetId = autoConfirmAssetId ?? tailClaimedAssetId;

    final ruleToAssetId = _verifyFundingAssetId(
      assets,
      links: links,
      bookId: book.id,
      id: matched.toAssetId,
    );
    final hint2Tail = extractFourDigitCardTail(parsed.accountHint2);
    final directHintToAssetId = hint2Tail != null
        ? null
        : matchFundingAssetByHint(
            assets: assets,
            links: links,
            bookId: book.id,
            rawHint: parsed.accountHint2,
          )?.id;
    final tailClaimedToAssetId =
        (ruleToAssetId == null &&
            directHintToAssetId == null &&
            parsed.accountHint2 != null)
        ? (_claimAssetByBankCardOrTail(
                bankCards: bankCards,
                assets: assets,
                links: links,
                bookId: book.id,
                cardTail: null,
                rawHint: parsed.accountHint2,
                rawText: null,
                sourceApp: null,
              ) ??
              (hint2Tail != null &&
                      _countTailMatches(
                            bankCards: bankCards,
                            assets: assets,
                            links: links,
                            bookId: book.id,
                            tail: hint2Tail,
                          ) ==
                          0
                  ? matchFundingAssetByHint(
                      assets: assets,
                      links: links,
                      bookId: book.id,
                      rawHint: parsed.accountHint2,
                    )?.id
                  : null))
        : null;
    final autoConfirmToAssetId = ruleToAssetId ?? directHintToAssetId;
    final resolvedToAssetId = autoConfirmToAssetId ?? tailClaimedToAssetId;

    final remark =
        (matched.remark != null && matched.remark!.trim().isNotEmpty
                ? matched.remark!.trim()
                : parsed.merchant.trim())
            .trim();

    final effectiveNetMinor =
        parsed.discount != null &&
            !parsed.discount!.isZero &&
            parsed.discount!.units <= parsed.money.units
        ? (parsed.money - parsed.discount!).storageMinor
        : parsed.money.storageMinor;
    final timeBucket = captureMs ~/ 15000;
    final fingerprint = sha256
        .convert(
          utf8.encode(
            '${parsed.sourceApp}|$recordType|$effectiveNetMinor|${parsed.money.storageMinor}|${parsed.merchant}|$timeBucket',
          ),
        )
        .toString()
        .substring(0, 32);
    final crossFingerprint = computeCrossChannelPaymentFingerprint(
      sourceAppOrPackage: parsed.sourceApp,
      recordType: recordType,
      money: Money.minor(effectiveNetMinor, parsed.money.currency),
    );

    final log = _RecentCaptureLog.parse(
      await _readPreference(_recentCapturesPreferenceKey),
    );

    // 1. Pending drafts: identical fingerprint, cross-channel twin, or cross-app
    //    gateway+bank twin within 15 s (enriching the existing draft in place).
    final existingDraftRows = await (db.select(
      db.autoMaps,
    )..where((t) => t.key.equals(autoMapDraftKey))).get();
    for (final row in existingDraftRows) {
      try {
        final existing = AutoBillDraft.parse(
          row.draft,
          id: row.id,
          fallbackNowMs: captureMs,
        );
        final isSameFp = existing.fingerprint == fingerprint;
        final isCrossTwin =
            !isSameFp &&
            _areMerchantsCompatibleFor90sDetail(
              incomingRemark: remark,
              incomingRawText: parsed.rawText,
              incomingSourceApp: parsed.sourceApp,
              existingRemark: existing.primaryRemark,
              existingRawText: existing.rawText ?? '',
              existingSourceApp: existing.sourceApp,
            ) &&
            (_isCrossChannelTwin(
                  crossFingerprint,
                  channel,
                  captureMs,
                  effectiveNetMinor,
                  existing.raw['xcfp'],
                  existing.raw['channel'],
                  existing.raw['capturedAtMs'],
                  existing.netMoney.storageMinor,
                ) ||
                _isCrossAppPaymentTwin(
                  sourceApp: parsed.sourceApp,
                  rawText: parsed.rawText,
                  recordType: recordType,
                  grossMinor: parsed.money.storageMinor,
                  netMinor: effectiveNetMinor,
                  channel: channel,
                  captureMs: captureMs,
                  otherSourceApp: existing.sourceApp,
                  otherRawText: existing.rawText ?? '',
                  otherRecordType: existing.recordType,
                  otherGrossMinor: existing.money.storageMinor,
                  otherNetMinor: existing.netMoney.storageMinor,
                  otherChannel: existing.raw['channel'],
                  otherAtMs: existing.raw['capturedAtMs'],
                ));
        if (isSameFp || isCrossTwin) {
          await _maybeEnrichExistingDraft(
            existingRowId: row.id,
            existing: existing,
            incoming: parsed,
            incomingRemark: remark,
            incomingCatId: resolvedCatId,
            incomingAssetId: resolvedAssetId,
            incomingToAssetId: resolvedToAssetId,
            incomingRuleMatchedAsset: matched.assetId != null,
            incomingCaptureId: captureId,
          );
          if (captureId != null &&
              log.bindCaptureIdToDraft(captureId, row.id)) {
            await _writePreference(_recentCapturesPreferenceKey, log.encode());
          }
          return (AutoBillIngestOutcome.duplicate(draftId: row.id), null);
        }
      } on Failure {
        // Ignore malformed rows.
      }
    }

    // 1b. 90 s accessibility detail-page dedup & gross/discount/merchant
    //     enrichment against active drafts (both directions) & booked records.
    for (final row in existingDraftRows) {
      try {
        final existing = AutoBillDraft.parse(
          row.draft,
          id: row.id,
          fallbackNowMs: captureMs,
        );
        final involvesAccessibility =
            channel == captureChannelAccessibility ||
            existing.raw['channel'] == captureChannelAccessibility;
        if (!involvesAccessibility) continue;
        if (existing.recordType == recordType &&
            _isSameDayWithin90s(parsed.recordTimeMs, existing.recordTimeMs) &&
            _areSourcesCompatibleFor90sDetail(
              parsed.sourceApp,
              existing.sourceApp,
            ) &&
            _areMerchantsCompatibleFor90sDetail(
              incomingRemark: remark,
              incomingRawText: parsed.rawText,
              incomingSourceApp: parsed.sourceApp,
              existingRemark: existing.primaryRemark,
              existingRawText: existing.rawText ?? '',
              existingSourceApp: existing.sourceApp,
            ) &&
            existing.netMoney.storageMinor == effectiveNetMinor) {
          await _maybeEnrichExistingDraft(
            existingRowId: row.id,
            existing: existing,
            incoming: parsed,
            incomingRemark: remark,
            incomingCatId: resolvedCatId,
            incomingAssetId: resolvedAssetId,
            incomingToAssetId: resolvedToAssetId,
            incomingRuleMatchedAsset: matched.assetId != null,
            incomingCaptureId: captureId,
          );
          if (captureId != null &&
              log.bindCaptureIdToDraft(captureId, row.id)) {
            await _writePreference(_recentCapturesPreferenceKey, log.encode());
          }
          return (AutoBillIngestOutcome.duplicate(draftId: row.id), null);
        }
      } on Failure {
        // Ignore malformed rows.
      }
    }

    if (channel == captureChannelAccessibility) {
      final minTime = parsed.recordTimeMs - 90000;
      final maxTime = parsed.recordTimeMs + 90000;
      final nearbyRecords =
          await (db.select(db.records)..where(
                (t) =>
                    t.type.equals(recordType) &
                    t.recordTime.isBetweenValues(minTime, maxTime),
              ))
              .get();
      final incomingHasDiscount =
          effectiveNetMinor != parsed.money.storageMinor;
      for (final rec in nearbyRecords) {
        if (!_isSameDayWithin90s(parsed.recordTimeMs, rec.recordTime)) continue;
        final loggedEntry = log.entries
            .where((e) => !e.undone && e.recordId == rec.recordId)
            .lastOrNull;
        final loggedSourceApp = loggedEntry?.sourceApp?.trim() ?? '';
        if (loggedSourceApp.isNotEmpty &&
            !_areSourcesCompatibleFor90sDetail(
              parsed.sourceApp,
              loggedSourceApp,
            )) {
          continue;
        }
        if (!_areMerchantsCompatibleFor90sDetail(
          incomingRemark: remark,
          incomingRawText: parsed.rawText,
          incomingSourceApp: parsed.sourceApp,
          existingRemark: rec.remark,
          existingRawText: '',
          existingSourceApp: loggedSourceApp,
        )) {
          continue;
        }
        final recHasDiscount =
            rec.discountMinor != null && rec.discountMinor! > BigInt.zero;
        final snap = RecordExtra.parse(rec.extraInfo).currency;
        final snapMatch =
            snap != null &&
            snap.isValid &&
            ((!recHasDiscount && snap.sourceGross == effectiveNetMinor) ||
                (recHasDiscount &&
                    incomingHasDiscount &&
                    snap.sourceGross == parsed.money.storageMinor));
        if (rec.moneyMinor == effectiveNetMinor || snapMatch) {
          // Only backfill remark on auto-confirmed records (`loggedEntry != null`),
          // never mutating a user's manually entered record with an intentionally empty remark.
          if (loggedEntry != null &&
              _normalizeMerchantForTwin(rec.remark).isEmpty &&
              _normalizeMerchantForTwin(remark).isNotEmpty) {
            final upgradeCatId =
                ruleCategoryId != null &&
                    rec.type != RecordType.transfer &&
                    rec.accountBookId == book.id
                ? ruleCategoryId
                : null;
            await (db.update(
              db.records,
            )..where((t) => t.recordId.equals(rec.recordId))).write(
              RecordsCompanion(
                remark: Value(remark),
                recordCatId: upgradeCatId != null
                    ? Value(upgradeCatId)
                    : const Value.absent(),
              ),
            );
          }
          return (
            AutoBillIngestOutcome.duplicate(recordId: rec.recordId),
            null,
          );
        }
      }
    }

    // 2. Recent captures (covers already auto-confirmed bills).
    for (final entry in log.entries) {
      if (entry.undone) continue;
      final isSameFp = entry.fingerprint == fingerprint;
      final isCrossTwin =
          !isSameFp &&
          _areMerchantsCompatibleFor90sDetail(
            incomingRemark: remark,
            incomingRawText: parsed.rawText,
            incomingSourceApp: parsed.sourceApp,
            existingRemark: entry.merchant ?? '',
            existingRawText: '',
            existingSourceApp: entry.sourceApp ?? '',
          ) &&
          (_isCrossChannelTwin(
                crossFingerprint,
                channel,
                captureMs,
                effectiveNetMinor,
                entry.crossFingerprint,
                entry.channel,
                entry.atMs,
                entry.netMinor ?? entry.moneyMinor,
              ) ||
              (entry.recordType != null &&
                  entry.moneyMinor != null &&
                  _isCrossAppPaymentTwin(
                    sourceApp: parsed.sourceApp,
                    rawText: parsed.rawText,
                    recordType: recordType,
                    grossMinor: parsed.money.storageMinor,
                    netMinor: effectiveNetMinor,
                    channel: channel,
                    captureMs: captureMs,
                    otherSourceApp: entry.sourceApp ?? '',
                    otherRawText: '',
                    otherRecordType: entry.recordType!,
                    otherGrossMinor: entry.moneyMinor!,
                    otherNetMinor: entry.netMinor ?? entry.moneyMinor!,
                    otherChannel: entry.channel,
                    otherAtMs: entry.atMs,
                  )));
      if (isSameFp || isCrossTwin) {
        final recordId = entry.recordId;
        if (recordId != null) {
          final existingRec = await (db.select(
            db.records,
          )..where((t) => t.recordId.equals(recordId))).getSingleOrNull();
          if (existingRec != null) {
            if (_normalizeMerchantForTwin(existingRec.remark).isEmpty &&
                _normalizeMerchantForTwin(remark).isNotEmpty) {
              final upgradeCatId =
                  ruleCategoryId != null &&
                      existingRec.type != RecordType.transfer &&
                      existingRec.accountBookId == book.id
                  ? ruleCategoryId
                  : null;
              await (db.update(
                db.records,
              )..where((t) => t.recordId.equals(recordId))).write(
                RecordsCompanion(
                  remark: Value(remark),
                  recordCatId: upgradeCatId != null
                      ? Value(upgradeCatId)
                      : const Value.absent(),
                ),
              );
            }
            return (AutoBillIngestOutcome.duplicate(recordId: recordId), null);
          }
        } else if (entry.draftId != null) {
          // Draft already handled (confirmed / ignored) — never resurrect it.
          if (captureId != null &&
              log.bindCaptureIdToDraft(captureId, entry.draftId!)) {
            await _writePreference(_recentCapturesPreferenceKey, log.encode());
          }
          return (
            AutoBillIngestOutcome.duplicate(draftId: entry.draftId),
            null,
          );
        }
      }
    }

    final canAuto =
        allowAutoConfirm &&
        matched.canAutoConfirm(
          globalAutoConfirmEnabled: settings.autoConfirmMatchedRules,
          resolvedRecordType: recordType,
          resolvedRuleCategoryId: ruleCategoryId,
          resolvedPrimaryAssetId: autoConfirmAssetId,
          resolvedSecondaryAssetId: autoConfirmToAssetId,
        );

    final primaryAsset = assets
        .where((a) => a.id == resolvedAssetId)
        .firstOrNull;
    final secondaryAsset = assets
        .where((a) => a.id == resolvedToAssetId)
        .firstOrNull;
    final categoryName = resolvedCatId == null
        ? null
        : (await (db.select(
            db.recordCategories,
          )..where((t) => t.id.equals(resolvedCatId))).getSingleOrNull())?.name;
    final currencySymbol = await _currencySymbolFor(primaryAsset);
    final explicitSourceCurrency =
        parsed.explicitCurrency ??
        detectExplicitPaymentCurrency(parsed.rawText);

    if (canAuto) {
      final discount = parsed.discount;
      final useDiscount =
          discount != null &&
          !discount.isZero &&
          discount.units <= parsed.money.units &&
          (recordType == RecordType.expense ||
              recordType == RecordType.income ||
              recordType == RecordType.transfer);
      final netMoney = useDiscount ? parsed.money - discount : parsed.money;
      final (bookedNetMoney, bookedDiscount, extra) = await _buildCurrencyExtra(
        recordType: recordType,
        grossMoney: parsed.money,
        netMoney: netMoney,
        discount: useDiscount ? discount : null,
        explicitSourceCurrency: explicitSourceCurrency,
        primaryAsset: primaryAsset,
        secondaryAsset: recordType == RecordType.transfer
            ? secondaryAsset
            : null,
      );
      final recordId = await _ledger.saveRecord(
        commandId:
            'auto-rec:${sha256.convert(utf8.encode(innerCommandSeed)).toString()}',
        draft: RecordDraft(
          type: recordType,
          money: bookedNetMoney,
          bookId: book.id,
          recordTime: parsed.recordTimeMs,
          categoryId: recordType == RecordType.transfer
              ? noRef
              : ruleCategoryId!,
          assetId: recordType == RecordType.transfer ? noRef : resolvedAssetId!,
          fromAssetId: recordType == RecordType.transfer
              ? resolvedAssetId!
              : noRef,
          toAssetId: recordType == RecordType.transfer
              ? resolvedToAssetId!
              : noRef,
          remark: remark,
          discount: bookedDiscount,
          extra: extra,
        ),
      );
      log.add(
        _RecentCaptureEntry(
          fingerprint: fingerprint,
          crossFingerprint: crossFingerprint,
          channel: channel,
          captureId: captureId,
          atMs: captureMs,
          recordId: recordId,
          sourceApp: parsed.sourceApp,
          recordType: recordType,
          moneyMinor: parsed.money.storageMinor,
          netMinor: effectiveNetMinor,
          merchant: remark,
        ),
      );
      await _writePreference(_recentCapturesPreferenceKey, log.encode());
      return (
        AutoBillIngestOutcome.autoConfirmed(
          recordId: recordId,
          recordType: recordType,
          money: bookedNetMoney,
          merchant: remark,
          categoryId: ruleCategoryId,
          assetId: resolvedAssetId,
          toAssetId: recordType == RecordType.transfer
              ? resolvedToAssetId
              : null,
          parseSource: parsed.source,
        ),
        AutoBillPromptRequest(
          promptKind: AutoBillPromptRequest.kindAutoConfirmed,
          promptMode: settings.promptMode.wireKey,
          recordId: recordId,
          recordType: recordType,
          amountFormatted: bookedNetMoney.decimal,
          currencySymbol: currencySymbol,
          merchant: remark,
          categoryId: recordType == RecordType.transfer ? null : ruleCategoryId,
          categoryName: recordType == RecordType.transfer ? null : categoryName,
          assetId: resolvedAssetId,
          assetName: primaryAsset?.name,
          toAssetId: recordType == RecordType.transfer
              ? resolvedToAssetId
              : null,
          toAssetName: recordType == RecordType.transfer
              ? secondaryAsset?.name
              : null,
        ),
      );
    }

    final draftCurrencySymbol = explicitSourceCurrency != null
        ? await _currencySymbolForCode(explicitSourceCurrency)
        : currencySymbol;
    final draft = AutoBillDraft(
      recordType: recordType,
      money: parsed.money,
      discount: parsed.discount,
      recordTimeMs: parsed.recordTimeMs,
      sourceApp: parsed.sourceApp,
      remarks: [if (remark.isNotEmpty) remark],
      accountHint1: parsed.accountHint1,
      accountHint2: parsed.accountHint2,
      categoryHint: parsed.categoryHint,
      bookId: book.id,
      categoryId: resolvedCatId,
      assetId: resolvedAssetId,
      toAssetId: resolvedToAssetId,
      rawText: parsed.rawText,
      fingerprint: fingerprint,
      captureId: captureId,
      isRefund: parsed.isRefund,
      raw: {
        'xcfp': crossFingerprint,
        'channel': ?channel,
        'capturedAtMs': captureMs,
        'parseSource': parsed.source,
        if (captureId != null) 'cids': <String>[captureId],
        if (explicitSourceCurrency != null)
          'sourceCurrency': explicitSourceCurrency,
      },
    );
    final insertedId = await db
        .into(db.autoMaps)
        .insert(
          AutoMapsCompanion.insert(
            key: autoMapDraftKey,
            draft: Value(draft.encode()),
          ),
        );
    log.add(
      _RecentCaptureEntry(
        fingerprint: fingerprint,
        crossFingerprint: crossFingerprint,
        channel: channel,
        captureId: captureId,
        atMs: captureMs,
        draftId: insertedId,
        sourceApp: parsed.sourceApp,
        recordType: recordType,
        moneyMinor: parsed.money.storageMinor,
        netMinor: effectiveNetMinor,
        merchant: remark,
      ),
    );
    await _writePreference(_recentCapturesPreferenceKey, log.encode());
    return (
      AutoBillIngestOutcome.draftQueued(
        draftId: insertedId,
        recordType: recordType,
        money: parsed.money,
        merchant: remark,
        categoryId: resolvedCatId,
        assetId: resolvedAssetId,
        toAssetId: resolvedToAssetId,
        parseSource: parsed.source,
      ),
      AutoBillPromptRequest(
        promptKind: AutoBillPromptRequest.kindDraft,
        promptMode: settings.promptMode.wireKey,
        draftId: insertedId,
        recordType: recordType,
        amountFormatted: parsed.money.decimal,
        currencySymbol: draftCurrencySymbol,
        merchant: remark,
        categoryId: resolvedCatId,
        categoryName: categoryName,
        assetId: resolvedAssetId,
        assetName: primaryAsset?.name,
        toAssetId: recordType == RecordType.transfer ? resolvedToAssetId : null,
        toAssetName: recordType == RecordType.transfer
            ? secondaryAsset?.name
            : null,
      ),
    );
  }

  static bool _isCrossChannelTwin(
    String crossFingerprint,
    String? channel,
    int captureMs,
    BigInt netMinor,
    Object? otherFingerprint,
    Object? otherChannel,
    Object? otherAtMs,
    BigInt? otherNetMinor,
  ) {
    if (channel == null || otherChannel is! String || otherChannel.isEmpty) {
      return false;
    }
    if (otherChannel == channel) return false;
    if (otherNetMinor != null && otherNetMinor != netMinor) return false;
    if (otherFingerprint != crossFingerprint) return false;
    final at = otherAtMs is int ? otherAtMs : int.tryParse('$otherAtMs');
    return at != null && isWithinCrossChannelWindow(at, captureMs);
  }

  static final RegExp _bareSenderAppLabelInTwin = RegExp(
    r'^(?:(?:中国)?(?:招商|工商|建设|农业|中国|交通|邮储|邮政储蓄|中信|光大|浦发|民生|兴业|平安|华夏|广发|浙商|渤海|恒丰|北京|上海|江苏|宁波|南京|杭州|徽商|众安|微众|网商)银行(?:信用卡|掌上生活|买单吧|动卡空间|发现精彩|口袋银行|缤纷生活)?|掌上生活|买单吧|动卡空间|发现精彩|平安口袋银行|缤纷生活|微信|微信支付|支付宝|云闪付|数字人民币)$',
  );

  static String _normalizeMerchantForTwin(String raw) {
    final trimmed = raw.trim().toLowerCase();
    if (trimmed.isEmpty) return '';
    if (const {'商户', '消费', '支出', '收款', '收入', '转账'}.contains(trimmed)) {
      return '';
    }
    if (_bareSenderAppLabelInTwin.hasMatch(raw.trim())) {
      return '';
    }
    return trimmed;
  }

  static bool _areMerchantsCompatibleForTwin(String a, String b) {
    final na = _normalizeMerchantForTwin(a);
    final nb = _normalizeMerchantForTwin(b);
    if (na.isEmpty || nb.isEmpty) return true;
    return na == nb || na.contains(nb) || nb.contains(na);
  }

  static bool _isGatewaySourceApp(String app) {
    final clean = app.trim();
    return const {'微信', '支付宝', '云闪付', '抖音', '美团', '京东', '拼多多'}.contains(clean);
  }

  static bool _isBankOrSmsSourceApp(String app) {
    final clean = app.trim();
    if (clean == '短信') return true;
    return clean.contains('银行') ||
        const {
          '招行',
          '工行',
          '建行',
          '农行',
          '中行',
          '交行',
          '邮储',
          '掌上生活',
          '买单吧',
          '发现精彩',
          '动卡空间',
          '缤纷生活',
          '口袋银行',
        }.any(clean.contains);
  }

  static final RegExp _detailPageTitleCue = RegExp(r'账单详情|交易详情|收款详情|红包详情|退款详情');
  static final RegExp _detailExplicitMerchantFieldCue = RegExp(
    r'(?:收款方|收款方全称|商户名称|商户全称|商户|对方账户|交易对象)[：:\s]+\S',
  );
  static final RegExp _detailItemOnlyFieldCue = RegExp(
    r'(?:商品说明|商品名称|商品详情)[：:\s]+\S',
  );

  static bool _isItemOnlyDetailText(String rawText) =>
      rawText.isNotEmpty &&
      _detailPageTitleCue.hasMatch(rawText) &&
      _detailItemOnlyFieldCue.hasMatch(rawText) &&
      !_detailExplicitMerchantFieldCue.hasMatch(rawText);

  static bool _areMerchantsCompatibleFor90sDetail({
    required String incomingRemark,
    required String incomingRawText,
    required String incomingSourceApp,
    required String existingRemark,
    String existingRawText = '',
    required String existingSourceApp,
  }) {
    if (_areMerchantsCompatibleForTwin(incomingRemark, existingRemark)) {
      return true;
    }
    // In WeChat / Alipay historical `账单详情` views, `商品说明：伯牙绝弦` is the item
    // name whereas the OS notification carries merchant `霸王茶姬`. When both come
    // from the same app and one side is an item-only `账单详情` view without an
    // explicit conflicting `商户全称/收款方`, treat them as the same payment.
    final sameApp =
        existingSourceApp.isEmpty ||
        incomingSourceApp.isEmpty ||
        incomingSourceApp == existingSourceApp;
    if (sameApp &&
        (_isItemOnlyDetailText(incomingRawText) ||
            _isItemOnlyDetailText(existingRawText))) {
      return true;
    }
    return false;
  }

  static bool _areSourcesCompatibleFor90sDetail(
    String incomingSourceApp,
    String existingSourceApp,
  ) {
    final a = incomingSourceApp.trim();
    final b = existingSourceApp.trim();
    if (a.isEmpty || b.isEmpty || a == b) return true;
    final aGateway = _isGatewaySourceApp(a);
    final bGateway = _isGatewaySourceApp(b);
    final aBank = _isBankOrSmsSourceApp(a);
    final bBank = _isBankOrSmsSourceApp(b);
    return (aGateway && bBank) || (aBank && bGateway);
  }

  static bool _isCrossAppPaymentTwin({
    required String sourceApp,
    required String rawText,
    required int recordType,
    required BigInt grossMinor,
    required BigInt netMinor,
    required String? channel,
    required int captureMs,
    required String otherSourceApp,
    required String otherRawText,
    required int otherRecordType,
    required BigInt otherGrossMinor,
    required BigInt otherNetMinor,
    required Object? otherChannel,
    required Object? otherAtMs,
  }) {
    if (channel == null || otherChannel is! String || otherChannel.isEmpty) {
      return false;
    }
    if (sourceApp == otherSourceApp) return false;
    if (recordType != otherRecordType) return false;
    final at = otherAtMs is int ? otherAtMs : int.tryParse('$otherAtMs');
    if (at == null || !isWithinCrossChannelWindow(at, captureMs)) return false;

    final aGateway = _isGatewaySourceApp(sourceApp);
    final bGateway = _isGatewaySourceApp(otherSourceApp);
    final aBank = _isBankOrSmsSourceApp(sourceApp);
    final bBank = _isBankOrSmsSourceApp(otherSourceApp);
    if (!((aGateway && bBank) || (aBank && bGateway))) return false;

    return netMinor == otherNetMinor;
  }

  static bool _isSameDayWithin90s(int aMs, int bMs) {
    if ((aMs - bMs).abs() > 90000) return false;
    final a = DateTime.fromMillisecondsSinceEpoch(aMs);
    final b = DateTime.fromMillisecondsSinceEpoch(bMs);
    return a.year == b.year && a.month == b.month && a.day == b.day;
  }

  Future<void> _maybeEnrichExistingDraft({
    required int existingRowId,
    required AutoBillDraft existing,
    required _IngestCandidate incoming,
    required String incomingRemark,
    required int? incomingCatId,
    required int? incomingAssetId,
    required int? incomingToAssetId,
    required bool incomingRuleMatchedAsset,
    String? incomingCaptureId,
  }) async {
    final existingRemark = existing.primaryRemark;
    final incomingNormRemark = _normalizeMerchantForTwin(incomingRemark);
    final existingNormRemark = _normalizeMerchantForTwin(existingRemark);
    final incomingReplacesItemOnlyDetail =
        existing.sourceApp == incoming.sourceApp &&
        _isItemOnlyDetailText(existing.rawText ?? '') &&
        !_isItemOnlyDetailText(incoming.rawText) &&
        incomingNormRemark.isNotEmpty;
    final nextRemarks =
        ((existingNormRemark.isEmpty && incomingNormRemark.isNotEmpty) ||
            incomingReplacesItemOnlyDetail)
        ? <String>[incomingRemark]
        : existing.remarks;

    // P1-NEW-02 & P1-2: When `existing` captured the net amount without discount
    // (e.g. bare notification / bank SMS ¥15.00) and `incoming` brings gross +
    // discount whose net matches `existing.money` (e.g. gross ¥18.00, discount
    // ¥3.00 -> net ¥15.00), upgrade `money` to gross + `discount` together so
    // `netMoney` stays ¥15.00. Never attach a discount without matching net!
    var nextMoney = existing.money;
    var nextDiscount = existing.discount;
    if (existing.discount == null &&
        incoming.discount != null &&
        !incoming.discount!.isZero &&
        incoming.discount!.units <= incoming.money.units &&
        (incoming.money - incoming.discount!).storageMinor ==
            existing.money.storageMinor) {
      nextMoney = incoming.money;
      nextDiscount = incoming.discount;
    }

    final nextCatId = existing.categoryId ?? incomingCatId;
    final nextCatHint = existing.categoryHint ?? incoming.categoryHint;
    final incomingIsBank =
        _isBankOrSmsSourceApp(incoming.sourceApp) &&
        _isGatewaySourceApp(existing.sourceApp);
    final incomingUpgradesGenericGatewayHint =
        existing.sourceApp == incoming.sourceApp &&
        (existing.accountHint1 == '微信零钱' || existing.accountHint1 == '支付宝') &&
        incoming.accountHint1 != null &&
        incoming.accountHint1 != existing.accountHint1;
    final nextAssetId =
        existing.assetId == null ||
            ((incomingIsBank || incomingUpgradesGenericGatewayHint) &&
                incomingAssetId != null &&
                !incomingRuleMatchedAsset)
        ? (incomingAssetId ?? existing.assetId)
        : existing.assetId;
    final nextHint1 =
        (existing.accountHint1 == null ||
            ((incomingIsBank || incomingUpgradesGenericGatewayHint) &&
                incoming.accountHint1 != null))
        ? (incoming.accountHint1 ?? existing.accountHint1)
        : existing.accountHint1;
    final nextToAssetId = existing.toAssetId ?? incomingToAssetId;
    final nextHint2 = existing.accountHint2 ?? incoming.accountHint2;

    final nextCaptureId = existing.captureId ?? incomingCaptureId;
    var rawChanged = false;
    var nextRaw = existing.raw;
    if (incomingCaptureId != null && incomingCaptureId.isNotEmpty) {
      final prevCids = <String>[
        if (existing.captureId != null && existing.captureId!.isNotEmpty)
          existing.captureId!,
        if (existing.raw['cids'] is List)
          for (final item in existing.raw['cids'] as List)
            if (item is String && item.trim().isNotEmpty) item.trim(),
      ];
      if (!prevCids.contains(incomingCaptureId)) {
        nextRaw = <String, Object?>{
          ...existing.raw,
          'cids': <String>[...prevCids, incomingCaptureId],
        };
        rawChanged = true;
      }
    }

    if (identical(nextRemarks, existing.remarks) &&
        nextMoney == existing.money &&
        nextDiscount == existing.discount &&
        nextCatId == existing.categoryId &&
        nextCatHint == existing.categoryHint &&
        nextAssetId == existing.assetId &&
        nextHint1 == existing.accountHint1 &&
        nextToAssetId == existing.toAssetId &&
        nextHint2 == existing.accountHint2 &&
        nextCaptureId == existing.captureId &&
        !rawChanged) {
      return;
    }

    final updated = existing.copyWith(
      money: nextMoney,
      remarks: nextRemarks,
      discount: nextDiscount,
      categoryId: nextCatId,
      categoryHint: nextCatHint,
      assetId: nextAssetId,
      accountHint1: nextHint1,
      toAssetId: nextToAssetId,
      accountHint2: nextHint2,
      captureId: nextCaptureId,
      raw: nextRaw,
    );
    await (db.update(db.autoMaps)..where((t) => t.id.equals(existingRowId)))
        .write(AutoMapsCompanion(draft: Value(updated.encode())));
  }

  Future<String> _currencySymbolFor(Asset? asset) async {
    final code = normalizeCurrency(asset?.currency) ?? baseCurrency;
    return _currencySymbolForCode(code);
  }

  Future<String> _currencySymbolForCode(String rawCode) async {
    final code = normalizeCurrency(rawCode) ?? baseCurrency;
    if (code == 'CNY') return '¥';
    final row = await (db.select(
      db.currencies,
    )..where((t) => t.code.equals(code))).getSingleOrNull();
    final symbol = row?.symbol.trim();
    return symbol == null || symbol.isEmpty ? code : symbol;
  }

  /// Resolves a cold-background notification's [captureId] to an active pending
  /// `KEY_DRAFT` row ID (including drafts merged via the 15 s cross-app twin
  /// window). Returns `null` if no matching pending draft exists.
  Future<int?> resolveDraftIdForCaptureId(String captureId) =>
      guardDatabase(() async {
        final target = captureId.trim();
        if (target.isEmpty) return null;
        final draftRows =
            await (db.select(db.autoMaps)
                  ..where((t) => t.key.equals(autoMapDraftKey))
                  ..orderBy([(t) => OrderingTerm.desc(t.id)]))
                .get();
        final activeDraftIds = <int>{for (final r in draftRows) r.id};
        if (activeDraftIds.isEmpty) return null;

        final now = db.nowMs();
        for (final row in draftRows) {
          try {
            final draft = AutoBillDraft.parse(
              row.draft,
              id: row.id,
              fallbackNowMs: now,
            );
            if (draft.captureId == target) return row.id;
            final rawCids = draft.raw['cids'];
            if (rawCids is List &&
                rawCids.any((c) => c is String && c.trim() == target)) {
              return row.id;
            }
          } on Failure {
            // Skip malformed draft rows.
          }
        }

        final log = _RecentCaptureLog.parse(
          await _readPreference(_recentCapturesPreferenceKey),
        );
        for (final entry in log.entries.reversed) {
          final did = entry.draftId;
          if (did == null || !activeDraftIds.contains(did)) continue;
          if (entry.captureId == target ||
              entry.mergedCaptureIds.contains(target)) {
            return did;
          }
        }
        return null;
      });

  /// Pulls any queued events from [AutoBillBridge] and ingests valid payment
  /// bills (draft or auto-confirmed). Returns the number created.
  ///
  /// Serialized via [_captureIngestChain] so concurrent callers never race on
  /// `_bridge.consumeCapturedEvents()`. When [prioritizeCaptureId] is set,
  /// matching event(s) are stably moved to index `0` and
  /// [onPrioritizedCaptureIngested] fires right after the prioritized event(s)
  /// finish writing to SQLite, before processing any remaining backlog.
  Future<int> ingestCapturedEvents({
    bool forceDraftOnly = false,
    Set<String>? suppressNotificationCaptureIds,
    String? prioritizeCaptureId,
    void Function()? onPrioritizedCaptureIngested,
    void Function(Set<String> consumedCaptureIds)? onSuppressedCapturesConsumed,
    Future<T> Function<T>(Future<T> Function() action)? draftOnlyWriteScope,
    bool allowAiFallback = true,
  }) async {
    final outcomes = await ingestCapturedEventsWithOutcomes(
      forceDraftOnly: forceDraftOnly,
      suppressNotificationCaptureIds: suppressNotificationCaptureIds,
      prioritizeCaptureId: prioritizeCaptureId,
      onPrioritizedCaptureIngested: onPrioritizedCaptureIngested,
      onSuppressedCapturesConsumed: onSuppressedCapturesConsumed,
      draftOnlyWriteScope: draftOnlyWriteScope,
      allowAiFallback: allowAiFallback,
    );
    return outcomes.where((o) => o.created).length;
  }

  /// Like [ingestCapturedEvents] but returns every outcome.
  Future<List<AutoBillIngestOutcome>> ingestCapturedEventsWithOutcomes({
    bool forceDraftOnly = false,
    Set<String>? suppressNotificationCaptureIds,
    String? prioritizeCaptureId,
    void Function()? onPrioritizedCaptureIngested,
    void Function(Set<String> consumedCaptureIds)? onSuppressedCapturesConsumed,
    Future<T> Function<T>(Future<T> Function() action)? draftOnlyWriteScope,
    bool allowAiFallback = true,
  }) => _runCaptureIngestExclusive(
    () => _ingestCapturedEventsWithOutcomesInternal(
      forceDraftOnly: forceDraftOnly,
      suppressNotificationCaptureIds: suppressNotificationCaptureIds,
      prioritizeCaptureId: prioritizeCaptureId,
      onPrioritizedCaptureIngested: onPrioritizedCaptureIngested,
      onSuppressedCapturesConsumed: onSuppressedCapturesConsumed,
      draftOnlyWriteScope: draftOnlyWriteScope,
      allowAiFallback: allowAiFallback,
    ),
  );

  Future<List<AutoBillIngestOutcome>>
  _ingestCapturedEventsWithOutcomesInternal({
    required bool forceDraftOnly,
    required Set<String>? suppressNotificationCaptureIds,
    required String? prioritizeCaptureId,
    required void Function()? onPrioritizedCaptureIngested,
    required void Function(Set<String> consumedCaptureIds)?
    onSuppressedCapturesConsumed,
    required Future<T> Function<T>(Future<T> Function() action)?
    draftOnlyWriteScope,
    required bool allowAiFallback,
  }) async {
    final rawEvents = await _bridge.consumeCapturedEvents();
    if (rawEvents.isEmpty) return const <AutoBillIngestOutcome>[];
    final targetPrioritizedCid = prioritizeCaptureId?.trim();
    final hasPrioritizedCid =
        targetPrioritizedCid != null && targetPrioritizedCid.isNotEmpty;
    final List<CapturedPaymentEvent> events;
    var prioritizedCount = 0;
    if (hasPrioritizedCid) {
      final prioritized = <CapturedPaymentEvent>[];
      final rest = <CapturedPaymentEvent>[];
      for (final ev in rawEvents) {
        if (ev.captureId?.trim() == targetPrioritizedCid) {
          prioritized.add(ev);
        } else {
          rest.add(ev);
        }
      }
      prioritizedCount = prioritized.length;
      events = prioritized.isEmpty
          ? rawEvents
          : <CapturedPaymentEvent>[...prioritized, ...rest];
    } else {
      events = rawEvents;
    }
    final rawSettingsJson = await guardDatabase(
      () => _readPreference(autoBillSettingsPreferenceKey),
    );
    final settings = AutoBillSettings.parse(rawSettingsJson);
    final customRegexRules = parseCustomRegexRulesFromSettingsJson(
      rawSettingsJson,
    );
    final normalizedExcluded = normalizeAutoBillExcludedKeywords(
      settings.excludedKeywords,
    );
    final suppressed = suppressNotificationCaptureIds == null
        ? const <String>{}
        : <String>{
            for (final id in suppressNotificationCaptureIds)
              if (id.trim().isNotEmpty) id.trim(),
          };
    final suppressedIndices = <int>{};
    final consumedSuppressedIds = <String>{};
    for (var i = 0; i < events.length; i++) {
      final cid = events[i].captureId?.trim();
      if (cid != null && suppressed.contains(cid)) {
        suppressedIndices.add(i);
        consumedSuppressedIds.add(cid);
      }
    }
    if (suppressedIndices.isNotEmpty && events.length > 1) {
      final parsedBatch = <ParsedPaymentNotification?>[
        for (final ev in events)
          parsePaymentText(
            ev.rawText,
            packageOrApp: ev.packageName,
            fallbackNowMs: ev.capturedAtMs,
            strictness: settings.captureStrictness,
            excludedKeywords: normalizedExcluded,
            customRegexRules: customRegexRules,
            customRegexOnly:
                !settings.isPackageMonitored(ev.packageName) &&
                canCustomRegexInspectUnlistedPackage(
                  ev.packageName,
                  customRegexRules,
                ),
          ),
      ];
      BigInt netOf(ParsedPaymentNotification p) =>
          p.discount != null &&
              !p.discount!.isZero &&
              p.discount!.units <= p.money.units
          ? (p.money - p.discount!).storageMinor
          : p.money.storageMinor;
      final seedIndices = List<int>.of(suppressedIndices);
      for (final sIdx in seedIndices) {
        final sEv = events[sIdx];
        final sParsed = parsedBatch[sIdx];
        if (sParsed == null) continue;
        final sNet = netOf(sParsed);
        for (var j = 0; j < events.length; j++) {
          if (j == sIdx || suppressedIndices.contains(j)) continue;
          final jEv = events[j];
          final jParsed = parsedBatch[j];
          if (jParsed == null || jParsed.recordType != sParsed.recordType) {
            continue;
          }
          final involvesA11yDetail =
              jEv.channel == captureChannelAccessibility ||
              sEv.channel == captureChannelAccessibility;
          final within15s = isWithinCrossChannelWindow(
            jEv.capturedAtMs,
            sEv.capturedAtMs,
          );
          final within90sDetail =
              involvesA11yDetail &&
              _isSameDayWithin90s(jParsed.recordTimeMs, sParsed.recordTimeMs);
          if (!within15s && !within90sDetail) {
            continue;
          }
          final jNet = netOf(jParsed);
          final sameChannelTwin =
              jEv.channel != sEv.channel &&
              jParsed.sourceApp == sParsed.sourceApp &&
              jNet == sNet &&
              _areMerchantsCompatibleFor90sDetail(
                incomingRemark: jParsed.merchant,
                incomingRawText: jParsed.rawText,
                incomingSourceApp: jParsed.sourceApp,
                existingRemark: sParsed.merchant,
                existingRawText: sParsed.rawText,
                existingSourceApp: sParsed.sourceApp,
              );
          final crossAppTwin =
              within15s &&
              _areMerchantsCompatibleForTwin(
                jParsed.merchant,
                sParsed.merchant,
              ) &&
              _isCrossAppPaymentTwin(
                sourceApp: jParsed.sourceApp,
                rawText: jParsed.rawText,
                recordType: jParsed.recordType,
                grossMinor: jParsed.money.storageMinor,
                netMinor: jNet,
                channel: jEv.channel,
                captureMs: jEv.capturedAtMs,
                otherSourceApp: sParsed.sourceApp,
                otherRawText: sParsed.rawText,
                otherRecordType: sParsed.recordType,
                otherGrossMinor: sParsed.money.storageMinor,
                otherNetMinor: sNet,
                otherChannel: sEv.channel,
                otherAtMs: sEv.capturedAtMs,
              );
          if (sameChannelTwin || crossAppTwin) {
            suppressedIndices.add(j);
          }
        }
      }
    }
    final out = <AutoBillIngestOutcome>[];
    for (var i = 0; i < events.length; i++) {
      final ev = events[i];
      final isSuppressed = suppressedIndices.contains(i);
      final effectiveDraftOnly = forceDraftOnly || isSuppressed;
      Future<AutoBillIngestOutcome> runOne() => _ingestCapturedEventInternal(
        ev,
        index: i,
        settings: settings,
        forceDraftOnly: effectiveDraftOnly,
        suppressPrompt: isSuppressed,
        allowAiFallback: allowAiFallback && !isSuppressed,
      );
      out.add(
        effectiveDraftOnly && draftOnlyWriteScope != null
            ? await draftOnlyWriteScope(runOne)
            : await runOne(),
      );
      if (prioritizedCount > 0 && i == prioritizedCount - 1) {
        try {
          onPrioritizedCaptureIngested?.call();
        } catch (_) {
          // Callback errors must never abort remaining backlog ingestion.
        }
      }
    }
    if (consumedSuppressedIds.isNotEmpty) {
      try {
        onSuppressedCapturesConsumed?.call(
          Set<String>.unmodifiable(consumedSuppressedIds),
        );
      } catch (_) {}
    }
    return out;
  }

  /// Ingests one live or queued capture, honoring per-channel switches.
  ///
  /// When [forceDraftOnly] is `true` (e.g. non-foreground mobile notification
  /// capture), keyword rules still prefill book/category/assets/remark and the
  /// notification prompt still fires, but auto-confirmation is suppressed so
  /// the event always queues into `auto_map` (`KEY_DRAFT`) without mutating
  /// `record` or `asset.balance_minor`.
  Future<AutoBillIngestOutcome> ingestCapturedEvent(
    CapturedPaymentEvent ev, {
    int index = 0,
    AutoBillSettings? settings,
    bool forceDraftOnly = false,
    bool suppressPrompt = false,
    bool allowAiFallback = true,
  }) => _runCaptureIngestExclusive(
    () => _ingestCapturedEventInternal(
      ev,
      index: index,
      settings: settings,
      forceDraftOnly: forceDraftOnly,
      suppressPrompt: suppressPrompt,
      allowAiFallback: allowAiFallback,
    ),
  );

  Future<AutoBillIngestOutcome> _ingestCapturedEventInternal(
    CapturedPaymentEvent ev, {
    int index = 0,
    AutoBillSettings? settings,
    bool forceDraftOnly = false,
    bool suppressPrompt = false,
    bool allowAiFallback = true,
  }) async {
    final effective = settings ?? await getSettings();
    final isAppIntent = ev.channel == captureChannelAppIntent;
    var customRegexOnly = false;
    if (!isAppIntent) {
      if (ev.channel == captureChannelNotification &&
          !effective.enableNotificationCapture) {
        return const AutoBillIngestOutcome.skipped();
      }
      if (ev.channel == captureChannelAccessibility &&
          !effective.enableAccessibilityCapture) {
        return const AutoBillIngestOutcome.skipped();
      }
      if (!effective.isPackageMonitored(ev.packageName)) {
        final customRules = await getCustomRegexRules();
        if (canCustomRegexInspectUnlistedPackage(ev.packageName, customRules)) {
          customRegexOnly = true;
        } else {
          return const AutoBillIngestOutcome.skipped();
        }
      }
    }
    final normalizedExcluded = normalizeAutoBillExcludedKeywords(
      effective.excludedKeywords,
    );
    final cmdHash = sha256
        .convert(
          utf8.encode(
            '${ev.packageName}|${ev.capturedAtMs}|${ev.rawText}|$index|'
            '${effective.captureStrictness.wireKey}'
            '${normalizedExcluded.isEmpty ? '' : '|ex:${normalizedExcluded.join('\u0000')}'}'
            '${forceDraftOnly || isAppIntent || suppressPrompt ? '|draft' : ''}'
            '${isAppIntent ? '|intent' : ''}'
            '${customRegexOnly ? '|customOnly' : ''}',
          ),
        )
        .toString()
        .substring(0, 40);
    return ingestPaymentTextWithOutcome(
      commandId: 'acc-ev:$cmdHash',
      rawText: ev.rawText,
      packageName: ev.packageName,
      capturedAtMs: ev.capturedAtMs,
      allowNonPaymentSkip: true,
      allowColloquialFallback: isAppIntent ? true : null,
      channel: ev.channel,
      captureId: ev.captureId,
      allowAutoConfirm: !isAppIntent && !forceDraftOnly && !suppressPrompt,
      dispatchPrompt: !isAppIntent && !suppressPrompt,
      customRegexOnly: customRegexOnly,
      allowAiFallback: allowAiFallback,
    );
  }

  /// Updates an existing pending draft in `auto_map`.
  Future<int> saveDraft({
    required String commandId,
    required AutoBillDraft draft,
  }) => _command(
    commandId,
    ['auto-bill-save-draft-v1', draft.id, draft.encode()],
    () async {
      if (draft.money.units <= BigInt.zero ||
          draft.money.storageMinor > maxKeypadAmountMinor) {
        throw const Failure(
          FailureCode.validation,
          '待确认账单金额须大于 0 且不能超过 88888888888.00',
        );
      }
      if (draft.discount != null) {
        if (draft.discount!.isNegative ||
            draft.discount!.storageMinor > maxKeypadAmountMinor) {
          throw const Failure(FailureCode.validation, '优惠金额无效');
        }
        if (draft.discount!.units > draft.money.units) {
          throw const Failure(FailureCode.validation, '优惠金额不能大于待确认账单金额');
        }
      }
      if (draft.id != null) {
        final existing =
            await (db.select(db.autoMaps)..where(
                  (t) => t.id.equals(draft.id!) & t.key.equals(autoMapDraftKey),
                ))
                .getSingleOrNull();
        if (existing == null) {
          throw const Failure(FailureCode.conflict, '该待确认账单不存在或已处理');
        }
        await (db.update(db.autoMaps)..where((t) => t.id.equals(draft.id!)))
            .write(AutoMapsCompanion(draft: Value(draft.encode())));
        return '${draft.id}';
      }
      final newId = await db
          .into(db.autoMaps)
          .insert(
            AutoMapsCompanion.insert(
              key: autoMapDraftKey,
              draft: Value(draft.encode()),
            ),
          );
      return '$newId';
    },
    int.parse,
  );

  /// Deletes a single pending draft from `auto_map`.
  Future<void> deleteDraft({required String commandId, required int draftId}) =>
      _command(commandId, ['auto-bill-delete-draft-v1', draftId], () async {
        await (db.delete(db.autoMaps)..where(
              (t) => t.id.equals(draftId) & t.key.equals(autoMapDraftKey),
            ))
            .go();
        return '$draftId';
      }, (_) {});

  /// Clears all pending drafts (`key == 'KEY_DRAFT'`) without touching user rules.
  Future<int> clearDrafts({required String commandId}) =>
      _command(commandId, const ['auto-bill-clear-drafts-v1'], () async {
        final deleted = await (db.delete(
          db.autoMaps,
        )..where((t) => t.key.equals(autoMapDraftKey))).go();
        return '$deleted';
      }, int.parse);

  /// Confirms a pending draft into `record` via `LedgerService.saveRecord`,
  /// atomically deleting the `KEY_DRAFT` row and optionally learning a keyword rule (`docs/modules/auto-bill-ocr.md` R4).
  Future<String> confirmDraft({
    required String commandId,
    required int draftId,
    int? bookId,
    int? recordType,
    Money? money,
    Money? discount,
    bool clearDiscount = false,
    int? categoryId,
    int? assetId,
    int? toAssetId,
    String? remark,
    int? recordTimeMs,
    bool learnRule = false,
    String? ruleKeyword,
  }) => _command(
    commandId,
    [
      'auto-bill-confirm-draft-v1',
      draftId,
      bookId,
      recordType,
      money?.toJson(),
      discount?.toJson(),
      categoryId,
      assetId,
      toAssetId,
      remark,
      recordTimeMs,
      learnRule,
      ruleKeyword,
      if (clearDiscount) 'clearDiscount',
    ],
    () async {
      final row =
          await (db.select(db.autoMaps)..where(
                (t) => t.id.equals(draftId) & t.key.equals(autoMapDraftKey),
              ))
              .getSingleOrNull();
      if (row == null) {
        throw const Failure(FailureCode.conflict, '该待确认账单已处理或已删除');
      }

      final parsedDraft = AutoBillDraft.parse(
        row.draft,
        id: row.id,
        fallbackNowMs: db.nowMs(),
      );
      final rules = await _loadRulesInternal();
      final ruleMatch = matchAutoMapRules(rules, [
        parsedDraft.primaryRemark,
        ?parsedDraft.accountHint1,
        ?parsedDraft.accountHint2,
        ?parsedDraft.categoryHint,
        parsedDraft.sourceApp,
        ?parsedDraft.rawText,
      ]);

      final effectiveType =
          recordType ?? ruleMatch.recordType ?? parsedDraft.recordType;
      final grossMoney = money ?? parsedDraft.money;
      if (grossMoney.units <= BigInt.zero ||
          grossMoney.storageMinor > maxKeypadAmountMinor) {
        throw const Failure(
          FailureCode.validation,
          '入账金额须大于 0 且不能超过 88888888888.00',
        );
      }
      final effectiveDiscount = clearDiscount
          ? discount
          : (discount ?? parsedDraft.discount);
      if (effectiveDiscount != null) {
        if (effectiveDiscount.isNegative ||
            effectiveDiscount.storageMinor > maxKeypadAmountMinor) {
          throw const Failure(FailureCode.validation, '优惠金额无效');
        }
        if (effectiveDiscount.units > grossMoney.units) {
          throw const Failure(FailureCode.validation, '优惠金额不能大于账单金额');
        }
      }
      final supportsDiscount =
          effectiveType == RecordType.expense ||
          effectiveType == RecordType.income ||
          effectiveType == RecordType.transfer;
      final cleanDiscount =
          supportsDiscount &&
              effectiveDiscount != null &&
              !effectiveDiscount.isZero
          ? effectiveDiscount
          : null;
      final netMoney = cleanDiscount != null
          ? grossMoney - cleanDiscount
          : grossMoney;

      final book = await _resolveBook(
        bookId ?? parsedDraft.bookId ?? ruleMatch.bookId,
      );

      final resolvedCategoryId = effectiveType == RecordType.transfer
          ? noRef
          : await _resolveCategoryRequired(
              book: book,
              recordType: effectiveType,
              explicitId:
                  categoryId ?? parsedDraft.categoryId ?? ruleMatch.categoryId,
              hint: parsedDraft.categoryHint,
            );

      final assets =
          await (db.select(db.assets)..orderBy([
                (t) => OrderingTerm.asc(t.sort),
                (t) => OrderingTerm.asc(t.id),
              ]))
              .get();
      final links = await db.select(db.assetBooks).get();
      final bankCards = await db.select(db.bankCards).get();

      final primaryAsset = await _resolveAssetOptionalOrExplicit(
        assets: assets,
        links: links,
        bankCards: bankCards,
        bookId: book.id,
        explicitId: assetId,
        fallbackId: parsedDraft.assetId ?? ruleMatch.assetId,
        hint: parsedDraft.accountHint1 ?? parsedDraft.sourceApp,
        rawText: parsedDraft.rawText,
        sourceApp: parsedDraft.sourceApp,
        label: effectiveType == RecordType.transfer ? '转出账户' : '账户',
      );
      final secondaryAsset = effectiveType == RecordType.transfer
          ? await _resolveAssetOptionalOrExplicit(
              assets: assets,
              links: links,
              bankCards: bankCards,
              bookId: book.id,
              explicitId: toAssetId,
              fallbackId: parsedDraft.toAssetId ?? ruleMatch.toAssetId,
              hint: parsedDraft.accountHint2,
              rawText: null,
              sourceApp: null,
              label: '转入账户',
            )
          : null;

      if (effectiveType == RecordType.transfer) {
        if (primaryAsset == null || secondaryAsset == null) {
          throw const Failure(FailureCode.validation, '转账入账必须选择有效的转出账户与转入账户');
        }
        if (primaryAsset.id == secondaryAsset.id) {
          throw const Failure(FailureCode.validation, '转出和转入账户不能相同');
        }
      }

      final effectiveRemark =
          (remark ?? ruleMatch.remark ?? parsedDraft.primaryRemark).trim();
      final effectiveTimeMs = recordTimeMs ?? parsedDraft.recordTimeMs;

      final rawSourceCurr = parsedDraft.raw['sourceCurrency'];
      final explicitSourceCurrency =
          (rawSourceCurr is String ? normalizeCurrency(rawSourceCurr) : null) ??
          detectExplicitPaymentCurrency(parsedDraft.rawText);
      final (bookedNetMoney, bookedDiscount, extra) = await _buildCurrencyExtra(
        recordType: effectiveType,
        grossMoney: grossMoney,
        netMoney: netMoney,
        discount: cleanDiscount,
        explicitSourceCurrency: explicitSourceCurrency,
        primaryAsset: primaryAsset,
        secondaryAsset: secondaryAsset,
      );

      final recordDraft = RecordDraft(
        type: effectiveType,
        money: bookedNetMoney,
        bookId: book.id,
        recordTime: effectiveTimeMs,
        categoryId: resolvedCategoryId,
        assetId:
            (effectiveType == RecordType.transfer ||
                effectiveType == RecordType.reimbursable)
            ? noRef
            : (primaryAsset?.id ?? noRef),
        fromAssetId: effectiveType == RecordType.transfer
            ? primaryAsset!.id
            : (effectiveType == RecordType.reimbursable
                  ? (primaryAsset?.id ?? noRef)
                  : noRef),
        toAssetId: effectiveType == RecordType.transfer
            ? secondaryAsset!.id
            : noRef,
        remark: effectiveRemark,
        discount: bookedDiscount,
        extra: extra,
      );

      final innerCmdId =
          'draft-rec:${sha256.convert(utf8.encode(commandId)).toString()}';
      final createdRecordId = await _ledger.saveRecord(
        commandId: innerCmdId,
        draft: recordDraft,
      );

      await (db.delete(db.autoMaps)..where((t) => t.id.equals(draftId))).go();

      if (learnRule) {
        final candidateKey = (ruleKeyword ?? effectiveRemark).trim();
        if (candidateKey.isNotEmpty &&
            candidateKey.length <= 100 &&
            isAutoMapRuleKey(candidateKey)) {
          final learnedInfo = AutoMapInfo(
            mapAssetId: primaryAsset?.id,
            toAssetId: secondaryAsset?.id,
            mapCategoryId: resolvedCategoryId == noRef
                ? null
                : resolvedCategoryId,
            bookId: book.id,
            recordType: effectiveType,
          );
          if (learnedInfo.hasAnyMapping) {
            await _upsertLearnedRule(candidateKey, learnedInfo);
          }
        }
      }

      return createdRecordId;
    },
    (id) => id,
  );

  /// Confirms several pending drafts atomically (all-or-nothing) and returns
  /// the created record ids in [draftIds] order.
  Future<List<String>> confirmDraftsBatch({
    required String commandId,
    required List<int> draftIds,
  }) {
    final ids = draftIds.toSet().toList(growable: false);
    if (ids.isEmpty) {
      throw const Failure(FailureCode.validation, '请至少勾选一条待确认账单');
    }
    return _command<List<String>>(
      commandId,
      ['auto-bill-confirm-batch-v1', ids],
      () async {
        final created = <String>[];
        for (var i = 0; i < ids.length; i++) {
          final innerCmd =
              'draft-batch:${sha256.convert(utf8.encode('$commandId:${ids[i]}')).toString().substring(0, 48)}';
          try {
            created.add(
              await confirmDraft(commandId: innerCmd, draftId: ids[i]),
            );
          } on Failure catch (e) {
            throw Failure(e.code, '第 ${i + 1} 条待确认账单无法入账：${e.message}');
          }
        }
        return jsonEncode(created);
      },
      (json) => [for (final id in jsonDecode(json) as List) '$id'],
    ).whenComplete(_notifyChanged);
  }

  /// Undoes an auto-confirmed bill (notification “撤销”): deletes the record
  /// through `LedgerService.deleteRecord` (balances restored) and restores it
  /// as a `KEY_DRAFT` so nothing is lost. Idempotent: a second undo of the same
  /// record returns the already restored draft id.
  Future<int> undoAutoConfirmedRecord({
    required String commandId,
    required String recordId,
  }) => _command<int>(
    commandId,
    ['auto-bill-undo-record-v1', recordId],
    () async {
      final drafts = await (db.select(
        db.autoMaps,
      )..where((t) => t.key.equals(autoMapDraftKey))).get();
      for (final row in drafts) {
        try {
          final d = AutoBillDraft.parse(
            row.draft,
            id: row.id,
            fallbackNowMs: db.nowMs(),
          );
          if (d.raw['undoneRecordId'] == recordId) return '${row.id}';
        } on Failure {
          // Ignore malformed rows.
        }
      }

      final rec = await (db.select(
        db.records,
      )..where((t) => t.recordId.equals(recordId))).getSingleOrNull();
      if (rec == null) {
        throw const Failure(FailureCode.conflict, '该账单已删除或已撤销');
      }
      if (rec.type != RecordType.expense &&
          rec.type != RecordType.income &&
          rec.type != RecordType.transfer) {
        throw const Failure(FailureCode.validation, '仅支持撤销自动入账的收支或转账账单');
      }

      final log = _RecentCaptureLog.parse(
        await _readPreference(_recentCapturesPreferenceKey),
      );
      final entry = log.entries
          .where((e) => e.recordId == recordId)
          .firstOrNull;

      final discountMinor = rec.discountMinor ?? BigInt.zero;
      final hasDiscount = discountMinor > BigInt.zero;
      final isTransfer = rec.type == RecordType.transfer;
      final snap = RecordExtra.parse(rec.extraInfo).currency;
      final hasValidSnap = snap != null && snap.isValid;
      final hasValidNonTransferSnap = !isTransfer && hasValidSnap;
      final restoredGrossMinor = hasValidNonTransferSnap
          ? snap.sourceGross
          : (hasDiscount ? rec.moneyMinor + discountMinor : rec.moneyMinor);
      final restoredSourceCode = hasValidSnap
          ? normalizeCurrency(snap.sourceCode)
          : baseCurrency;
      int? positive(int id) => id > 0 ? id : null;
      final restored = AutoBillDraft(
        recordType: rec.type,
        money: Money.minor(restoredGrossMinor),
        discount: hasDiscount ? Money.minor(discountMinor) : null,
        recordTimeMs: rec.recordTime,
        sourceApp: entry?.sourceApp ?? '',
        remarks: [if (rec.remark.trim().isNotEmpty) rec.remark.trim()],
        bookId: rec.accountBookId,
        categoryId: isTransfer ? null : positive(rec.recordCatId),
        assetId: isTransfer ? positive(rec.fromAssetId) : positive(rec.assetId),
        toAssetId: isTransfer ? positive(rec.toAssetId) : null,
        fingerprint: entry?.fingerprint,
        raw: {
          'undoneRecordId': recordId,
          if (restoredSourceCode != null) 'sourceCurrency': restoredSourceCode,
        },
      );

      await _ledger.deleteRecord(
        commandId:
            'undo-rec:${sha256.convert(utf8.encode(commandId)).toString()}',
        recordId: recordId,
      );
      final draftId = await db
          .into(db.autoMaps)
          .insert(
            AutoMapsCompanion.insert(
              key: autoMapDraftKey,
              draft: Value(restored.encode()),
            ),
          );
      if (entry != null) {
        log.markUndone(recordId);
        await _writePreference(_recentCapturesPreferenceKey, log.encode());
      }
      return '$draftId';
    },
    int.parse,
  ).whenComplete(_notifyChanged);

  /// Watches recent auto-confirmed bills eligible for one-tap in-app undo (`F-16`).
  Stream<List<RecentAutoConfirmedBill>> watchRecentAutoConfirmedBills({
    int limit = 10,
  }) => db
      .customSelect(
        'SELECT 1',
        readsFrom: {db.preferences, db.records, db.assets, db.recordCategories},
      )
      .watch()
      .asyncMap((_) => listRecentAutoConfirmedBills(limit: limit));

  /// Loads recent auto-confirmed bills that still exist in `record` and have not
  /// been undone (`F-16`).
  Future<List<RecentAutoConfirmedBill>> listRecentAutoConfirmedBills({
    int limit = 10,
  }) => guardDatabase(() async {
    final log = _RecentCaptureLog.parse(
      await _readPreference(_recentCapturesPreferenceKey),
    );
    final activeEntries = log.entries.reversed
        .where((e) => e.recordId != null && !e.undone)
        .toList(growable: false);
    if (activeEntries.isEmpty) return const [];

    final candidateIds = <String>{
      for (final e in activeEntries) e.recordId!,
    }.toList(growable: false);
    final records = await (db.select(
      db.records,
    )..where((t) => t.recordId.isIn(candidateIds))).get();
    if (records.isEmpty) return const [];
    final recById = <String, LedgerRecord>{
      for (final r in records) r.recordId: r,
    };

    final assets = await db.select(db.assets).get();
    final assetById = <int, Asset>{for (final a in assets) a.id: a};
    final cats = await db.select(db.recordCategories).get();
    final catById = <int, RecordCategory>{for (final c in cats) c.id: c};
    final currencies = await db.select(db.currencies).get();
    final symbolByCode = <String, String>{
      'CNY': '¥',
      for (final c in currencies)
        if (c.symbol.trim().isNotEmpty) c.code.toUpperCase(): c.symbol.trim(),
    };

    final seen = <String>{};
    final out = <RecentAutoConfirmedBill>[];
    for (final entry in activeEntries) {
      final rid = entry.recordId!;
      if (!seen.add(rid)) continue;
      final rec = recById[rid];
      if (rec == null) continue;
      final primaryAsset = rec.type == RecordType.transfer
          ? assetById[rec.fromAssetId]
          : assetById[rec.assetId];
      final secondaryAsset = rec.type == RecordType.transfer
          ? assetById[rec.toAssetId]
          : null;
      final cat = rec.type == RecordType.transfer
          ? null
          : catById[rec.recordCatId];
      final code = normalizeCurrency(primaryAsset?.currency) ?? baseCurrency;
      final symbol = symbolByCode[code] ?? code;
      out.add(
        RecentAutoConfirmedBill(
          recordId: rid,
          recordType: rec.type,
          money: Money.minor(rec.moneyMinor, code),
          currencySymbol: symbol,
          remark: rec.remark.trim(),
          recordTimeMs: rec.recordTime,
          capturedAtMs: entry.atMs,
          sourceApp: entry.sourceApp ?? '',
          categoryName: cat?.name,
          assetName: primaryAsset?.name,
          toAssetName: secondaryAsset?.name,
        ),
      );
      if (out.length >= limit) break;
    }
    return out;
  });

  /// Executes a native prompt action (notification button / overlay card).
  Future<AutoBillPromptActionResult> executePromptAction(
    AutoBillPromptActionEvent event, {
    String? commandId,
  }) async {
    final toSuffix = event.toAssetId != null ? '|${event.toAssetId}' : '';
    final cmd =
        commandId ??
        'prompt:${sha256.convert(utf8.encode('${event.action}|${event.draftId}|${event.recordId}|${event.actionAtMs}|${event.categoryId}|${event.assetId}|${event.remark}$toSuffix')).toString().substring(0, 48)}';
    switch (event.action) {
      case AutoBillPromptActionKind.confirmDraft:
        final recordId = await confirmDraft(
          commandId: cmd,
          draftId: event.draftId!,
          categoryId: event.categoryId,
          assetId: event.assetId,
          toAssetId: event.toAssetId,
          remark: event.remark,
        );
        await _notifyChanged();
        return AutoBillPromptActionResult(
          action: event.action,
          draftId: event.draftId,
          recordId: recordId,
        );
      case AutoBillPromptActionKind.ignoreDraft:
        await deleteDraft(commandId: cmd, draftId: event.draftId!);
        await _notifyChanged();
        return AutoBillPromptActionResult(
          action: event.action,
          draftId: event.draftId,
        );
      case AutoBillPromptActionKind.editDraft:
        return AutoBillPromptActionResult(
          action: event.action,
          draftId: event.draftId,
          targetRoute: Uri(
            path: autoBillHubRoute,
            queryParameters: {'draftId': '${event.draftId}'},
          ).toString(),
        );
      case AutoBillPromptActionKind.undoRecord:
        final draftId = await undoAutoConfirmedRecord(
          commandId: cmd,
          recordId: event.recordId!,
        );
        return AutoBillPromptActionResult(
          action: event.action,
          draftId: draftId,
          recordId: event.recordId,
        );
      case AutoBillPromptActionKind.editRecord:
        return AutoBillPromptActionResult(
          action: event.action,
          recordId: event.recordId,
          targetRoute: '/record/${Uri.encodeComponent(event.recordId!)}',
        );
      default:
        throw Failure(FailureCode.validation, '不支持的提醒操作：${event.action}');
    }
  }

  /// Drains queued prompt actions (tapped while Flutter was detached) and
  /// executes them; failures are reported per item instead of aborting.
  Future<List<AutoBillPromptActionResult>>
  consumeAndExecutePendingPromptActions() async {
    final events = await _bridge.consumePendingPromptActions();
    final out = <AutoBillPromptActionResult>[];
    for (final e in events) {
      try {
        out.add(await executePromptAction(e));
      } on Failure catch (f) {
        out.add(
          AutoBillPromptActionResult(
            action: e.action,
            draftId: e.draftId,
            recordId: e.recordId,
            error: f.message,
          ),
        );
      }
    }
    return out;
  }

  Future<void> _upsertLearnedRule(String key, AutoMapInfo info) async {
    final rows = await db.select(db.autoMaps).get();
    final existing = rows
        .where(
          (r) =>
              isAutoMapRuleKey(r.key) &&
              r.key.trim().toLowerCase() == key.toLowerCase(),
        )
        .firstOrNull;
    if (existing != null) {
      await (db.update(db.autoMaps)..where((t) => t.id.equals(existing.id)))
          .write(AutoMapsCompanion(mapInfo: Value(info.encode())));
    } else {
      await db
          .into(db.autoMaps)
          .insert(
            AutoMapsCompanion.insert(key: key, mapInfo: Value(info.encode())),
          );
    }
  }

  Future<List<AutoMapRule>> _loadRulesInternal() async {
    final rows = await db.select(db.autoMaps).get();
    return [
      for (final row in rows)
        if (isAutoMapRuleKey(row.key))
          AutoMapRule(
            id: row.id,
            key: row.key,
            info: AutoMapInfo.parse(row.mapInfo),
          ),
    ];
  }

  Future<void> _validateRuleTargets(AutoMapInfo info) async {
    if (info.bookId != null) {
      final book = await (db.select(
        db.accountBooks,
      )..where((t) => t.id.equals(info.bookId!))).getSingleOrNull();
      if (book == null) {
        throw const Failure(FailureCode.validation, '映射的目标账本不存在');
      }
    }
    if (info.mapAssetId != null) {
      final asset = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(info.mapAssetId!))).getSingleOrNull();
      if (asset == null || asset.type == AssetType.debt) {
        throw const Failure(FailureCode.validation, '映射的目标账户无效');
      }
    }
    if (info.toAssetId != null) {
      final asset2 = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(info.toAssetId!))).getSingleOrNull();
      if (asset2 == null || asset2.type == AssetType.debt) {
        throw const Failure(FailureCode.validation, '映射的目标转入账户无效');
      }
    }
    if (info.mapCategoryId != null) {
      final cat = await (db.select(
        db.recordCategories,
      )..where((t) => t.id.equals(info.mapCategoryId!))).getSingleOrNull();
      if (cat == null) {
        throw const Failure(FailureCode.validation, '映射的目标分类不存在');
      }
    }
  }

  Future<AccountBook> _resolveBook(int? preferredBookId) async {
    if (preferredBookId != null) {
      final byPreferred = await (db.select(
        db.accountBooks,
      )..where((t) => t.id.equals(preferredBookId))).getSingleOrNull();
      if (byPreferred != null) return byPreferred;
    }
    final pref = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(prefKeyCurrentBookId))).getSingleOrNull();
    final currentId = int.tryParse(pref?.value ?? '') ?? 1;
    final current = await (db.select(
      db.accountBooks,
    )..where((t) => t.id.equals(currentId))).getSingleOrNull();
    if (current != null) return current;

    final fallback =
        await (db.select(db.accountBooks)
              ..orderBy([(t) => OrderingTerm.asc(t.id)])
              ..limit(1))
            .getSingleOrNull();
    if (fallback == null) {
      throw const Failure(FailureCode.validation, '当前尚无可用账本');
    }
    return fallback;
  }

  Future<int?> _inferDraftPrefillCategory({
    required int bookId,
    required int recordType,
    required _IngestCandidate parsed,
  }) async {
    if (recordType == RecordType.transfer) return null;
    final wantType = recordType == RecordType.income
        ? RecordType.income
        : RecordType.expense;
    final categories =
        await (db.select(db.recordCategories)
              ..where(
                (t) => t.accountBookId.equals(bookId) & t.type.equals(wantType),
              )
              ..orderBy([
                (t) => OrderingTerm.asc(t.sort),
                (t) => OrderingTerm.asc(t.id),
              ]))
            .get();
    final visible = filterVisibleCategories(categories);
    if (visible.isEmpty) return null;

    // If NLP / AI explicitly picked a category path or user-custom category, honor it first.
    final rawHint = parsed.categoryHint?.trim();
    if (parsed.source != 'payment' && rawHint != null && rawHint.isNotEmpty) {
      final byExplicitHint = matchCategoryByRef(
        visible,
        rawHint,
        includeHidden: false,
      );
      if (byExplicitHint != null && byExplicitHint.parentCatId > 0) {
        return byExplicitHint.id;
      }
    }

    // Match 1,900+ offline brand/consumption lexicon + meal time-slot subdivision.
    final lexiconId = matchVisibleCategoryFromLexicon<RecordCategory>(
      '${parsed.merchant}\n${parsed.rawText}',
      categories,
      recordTimeMs: parsed.recordTimeMs,
      recordType: wantType,
      idOf: (c) => c.id,
      nameOf: (c) => c.name,
      parentIdOf: (c) => c.parentCatId,
      typeOf: (c) => c.type,
      isHideOf: (c) => c.isHide,
    );
    if (lexiconId != null) return lexiconId;

    if (rawHint != null && rawHint.isNotEmpty) {
      final byHint = matchCategoryByRef(visible, rawHint, includeHidden: false);
      if (byHint != null) return byHint.id;
    }
    return null;
  }

  Future<int?> _tryPreMatchCategory({
    required int bookId,
    required int recordType,
    required int? explicitId,
    required String? hint,
  }) async {
    if (recordType == RecordType.transfer) return null;
    final wantType = recordType == RecordType.income
        ? RecordType.income
        : RecordType.expense;
    final categories =
        await (db.select(db.recordCategories)
              ..where(
                (t) => t.accountBookId.equals(bookId) & t.type.equals(wantType),
              )
              ..orderBy([
                (t) => OrderingTerm.asc(t.sort),
                (t) => OrderingTerm.asc(t.id),
              ]))
            .get();
    final visible = filterVisibleCategories(categories);
    if (explicitId != null) {
      final byId = visible.where((c) => c.id == explicitId).firstOrNull;
      if (byId != null) return byId.id;
    }
    if (hint != null && hint.trim().isNotEmpty) {
      final byHint = matchCategoryByRef(visible, hint, includeHidden: false);
      if (byHint != null) return byHint.id;
    }
    return null;
  }

  Future<int> _resolveCategoryRequired({
    required AccountBook book,
    required int recordType,
    required int? explicitId,
    required String? hint,
  }) async {
    final wantType =
        (recordType == RecordType.income ||
            recordType == RecordType.advanceIncome)
        ? RecordType.income
        : RecordType.expense;
    final categories =
        await (db.select(db.recordCategories)
              ..where(
                (t) =>
                    t.accountBookId.equals(book.id) & t.type.equals(wantType),
              )
              ..orderBy([
                (t) => OrderingTerm.asc(t.sort),
                (t) => OrderingTerm.asc(t.id),
              ]))
            .get();

    final visible = filterVisibleCategories(categories);
    if (explicitId != null) {
      final byId = visible.where((c) => c.id == explicitId).firstOrNull;
      if (byId != null) return byId.id;
    }
    if (hint != null && hint.trim().isNotEmpty) {
      final byHint = matchCategoryByRef(visible, hint, includeHidden: false);
      if (byHint != null) return byHint.id;
    }
    final fallback =
        visible.firstOrNull ??
        (explicitId == null
            ? null
            : categories.where((c) => c.id == explicitId).firstOrNull) ??
        categories.firstOrNull;
    if (fallback == null) {
      throw Failure(FailureCode.validation, '账本“${book.name}”下暂无可用分类');
    }
    return fallback.id;
  }

  int? _verifyFundingAssetId(
    List<Asset> assets, {
    required List<AssetBook> links,
    required int bookId,
    required int? id,
  }) {
    if (id == null || id <= 0) return null;
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    final hit = assets
        .where(
          (a) =>
              a.id == id &&
              a.type != AssetType.debt &&
              a.status == AssetStatus.active &&
              (boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId)),
        )
        .firstOrNull;
    return hit?.id;
  }

  int? _claimAssetByBankCardOrTail({
    required List<BankCard> bankCards,
    required List<Asset> assets,
    required List<AssetBook> links,
    required int bookId,
    required String? cardTail,
    required String? rawHint,
    required String? rawText,
    required String? sourceApp,
  }) {
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    return matchBankCardOrAssetByTail(
      cardTail: cardTail,
      rawHint: rawHint,
      rawText: rawText,
      sourceApp: sourceApp,
      bankCards: [
        for (final c in bankCards)
          BankCardTailCandidate(
            id: c.id,
            cardType: c.cardType,
            cardName: c.cardName,
            cardNo: c.cardNo,
            cardAssetId: c.cardAssetId,
            remark: c.remark,
          ),
      ],
      assets: [
        for (final a in assets)
          AssetTailCandidate(
            id: a.id,
            name: a.name,
            type: a.type,
            status: a.status,
            visibleInBook:
                boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId),
          ),
      ],
    );
  }

  int _countTailMatches({
    required List<BankCard> bankCards,
    required List<Asset> assets,
    required List<AssetBook> links,
    required int bookId,
    required String tail,
  }) {
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    return countDistinctAssetsWithCardTail(
      tail: tail,
      bankCards: [
        for (final c in bankCards)
          BankCardTailCandidate(
            id: c.id,
            cardType: c.cardType,
            cardName: c.cardName,
            cardNo: c.cardNo,
            cardAssetId: c.cardAssetId,
            remark: c.remark,
          ),
      ],
      assets: [
        for (final a in assets)
          AssetTailCandidate(
            id: a.id,
            name: a.name,
            type: a.type,
            status: a.status,
            visibleInBook:
                boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId),
          ),
      ],
    );
  }

  Future<Asset?> _resolveAssetOptionalOrExplicit({
    required List<Asset> assets,
    required List<AssetBook> links,
    required List<BankCard> bankCards,
    required int bookId,
    required int? explicitId,
    required int? fallbackId,
    required String? hint,
    required String? rawText,
    required String? sourceApp,
    required String label,
  }) async {
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    bool visibleInBook(Asset a) =>
        boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId);

    if (explicitId != null) {
      if (explicitId == noRef) return null;
      final exact = assets
          .where(
            (a) =>
                a.id == explicitId &&
                a.type != AssetType.debt &&
                a.status == AssetStatus.active &&
                visibleInBook(a),
          )
          .firstOrNull;
      if (exact == null) {
        throw Failure(FailureCode.validation, '所选$label不存在或不可用');
      }
      return exact;
    }
    if (fallbackId != null && fallbackId > 0) {
      final byFallback = assets
          .where(
            (a) =>
                a.id == fallbackId &&
                a.type != AssetType.debt &&
                a.status == AssetStatus.active &&
                visibleInBook(a),
          )
          .firstOrNull;
      if (byFallback != null) return byFallback;
    }
    final hintTail = extractFourDigitCardTail(hint);
    if (hintTail == null) {
      final direct = matchFundingAssetByHint(
        assets: assets,
        links: links,
        bookId: bookId,
        rawHint: hint,
      );
      if (direct != null) return direct;
    }
    final tailId = _claimAssetByBankCardOrTail(
      bankCards: bankCards,
      assets: assets,
      links: links,
      bookId: bookId,
      cardTail: hintTail,
      rawHint: hint,
      rawText: rawText,
      sourceApp: sourceApp,
    );
    if (tailId != null) {
      return assets.where((a) => a.id == tailId).firstOrNull;
    }
    if (hintTail != null &&
        _countTailMatches(
              bankCards: bankCards,
              assets: assets,
              links: links,
              bookId: bookId,
              tail: hintTail,
            ) ==
            0) {
      return matchFundingAssetByHint(
        assets: assets,
        links: links,
        bookId: bookId,
        rawHint: hint,
      );
    }
    return null;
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
      extra.currency = transferSnapshot(
        source: primaryCurrency,
        actualOutMinor: actualOutMinor,
        target: secondaryCurrency,
        targetInMinor: targetInMinor,
        discountMinor: discountInFromAc,
        rates: rates ?? RateTable.usable(const []),
        strict: true,
      );
      return (
        Money.minor(actualOutMinor, primaryCurrency),
        discountInFromAc > BigInt.zero
            ? Money.minor(discountInFromAc, primaryCurrency)
            : null,
        extra,
      );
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

/// Kind of [AutoBillIngestOutcome].
enum AutoBillIngestKind { draftQueued, autoConfirmed, duplicate, skipped }

/// Result of tiered ingestion (`AutoBillService.ingestPaymentTextWithOutcome`).
final class AutoBillIngestOutcome {
  const AutoBillIngestOutcome._({
    required this.kind,
    this.draftId,
    this.recordId,
    this.recordType,
    this.money,
    this.merchant,
    this.categoryId,
    this.assetId,
    this.toAssetId,
    this.parseSource,
  });

  const AutoBillIngestOutcome.draftQueued({
    required int draftId,
    required int recordType,
    required Money money,
    String merchant = '',
    int? categoryId,
    int? assetId,
    int? toAssetId,
    String? parseSource,
  }) : this._(
         kind: AutoBillIngestKind.draftQueued,
         draftId: draftId,
         recordType: recordType,
         money: money,
         merchant: merchant,
         categoryId: categoryId,
         assetId: assetId,
         toAssetId: toAssetId,
         parseSource: parseSource,
       );

  const AutoBillIngestOutcome.autoConfirmed({
    required String recordId,
    required int recordType,
    required Money money,
    String merchant = '',
    int? categoryId,
    int? assetId,
    int? toAssetId,
    String? parseSource,
  }) : this._(
         kind: AutoBillIngestKind.autoConfirmed,
         recordId: recordId,
         recordType: recordType,
         money: money,
         merchant: merchant,
         categoryId: categoryId,
         assetId: assetId,
         toAssetId: toAssetId,
         parseSource: parseSource,
       );

  const AutoBillIngestOutcome.duplicate({int? draftId, String? recordId})
    : this._(
        kind: AutoBillIngestKind.duplicate,
        draftId: draftId,
        recordId: recordId,
      );

  const AutoBillIngestOutcome.skipped()
    : this._(kind: AutoBillIngestKind.skipped);

  final AutoBillIngestKind kind;
  final int? draftId;
  final String? recordId;
  final int? recordType;

  /// Draft gross amount or booked net amount (`BigInt` minor units).
  final Money? money;
  final String? merchant;
  final int? categoryId;
  final int? assetId;
  final int? toAssetId;

  /// `'payment'` | `'nlp'` | `'ai'`.
  final String? parseSource;

  /// `true` when a new draft or record was written.
  bool get created =>
      kind == AutoBillIngestKind.draftQueued ||
      kind == AutoBillIngestKind.autoConfirmed;

  String encode() => jsonEncode({
    'k': kind.name,
    'd': draftId,
    'r': recordId,
    't': recordType,
    'm': money?.storageMinor.toString(),
    'n': merchant,
    'c': categoryId,
    'a': assetId,
    'b': toAssetId,
    's': parseSource,
  });

  static AutoBillIngestOutcome decode(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return const AutoBillIngestOutcome.skipped();
    final legacyId = int.tryParse(text);
    if (legacyId != null) {
      return AutoBillIngestOutcome.duplicate(draftId: legacyId);
    }
    final map = jsonDecode(text) as Map<String, Object?>;
    final kind = AutoBillIngestKind.values.firstWhere(
      (k) => k.name == map['k'],
      orElse: () => AutoBillIngestKind.skipped,
    );
    final minor = BigInt.tryParse('${map['m'] ?? ''}');
    return AutoBillIngestOutcome._(
      kind: kind,
      draftId: map['d'] as int?,
      recordId: map['r'] as String?,
      recordType: map['t'] as int?,
      money: minor == null ? null : Money.minor(minor),
      merchant: map['n'] as String?,
      categoryId: map['c'] as int?,
      assetId: map['a'] as int?,
      toAssetId: map['b'] as int?,
      parseSource: map['s'] as String?,
    );
  }
}

/// Summary of a recent auto-confirmed bill shown in the Auto-Bill hub for
/// one-tap in-app undo (`F-16`).
final class RecentAutoConfirmedBill {
  const RecentAutoConfirmedBill({
    required this.recordId,
    required this.recordType,
    required this.money,
    required this.currencySymbol,
    required this.remark,
    required this.recordTimeMs,
    required this.capturedAtMs,
    required this.sourceApp,
    this.categoryName,
    this.assetName,
    this.toAssetName,
  });

  final String recordId;
  final int recordType;
  final Money money;
  final String currencySymbol;
  final String remark;
  final int recordTimeMs;
  final int capturedAtMs;
  final String sourceApp;
  final String? categoryName;
  final String? assetName;
  final String? toAssetName;
}

/// Result of [AutoBillService.executePromptAction].
final class AutoBillPromptActionResult {
  const AutoBillPromptActionResult({
    required this.action,
    this.draftId,
    this.recordId,
    this.targetRoute,
    this.error,
  });

  final String action;
  final int? draftId;
  final String? recordId;

  /// Route the UI should open (`edit_draft` / `edit_record`).
  final String? targetRoute;

  /// Failure message when the action could not be executed.
  final String? error;

  bool get succeeded => error == null;
}

/// Normalized parse candidate fed into the rule / gate pipeline.
final class _IngestCandidate {
  const _IngestCandidate({
    required this.recordType,
    required this.money,
    this.discount,
    required this.recordTimeMs,
    required this.sourceApp,
    required this.merchant,
    this.accountHint1,
    this.accountHint2,
    this.categoryHint,
    this.cardTail,
    this.explicitCurrency,
    required this.rawText,
    this.isRefund = false,
    required this.source,
  });

  factory _IngestCandidate.fromPayment(ParsedPaymentNotification p) =>
      _IngestCandidate(
        recordType: p.recordType,
        money: p.money,
        discount: p.discount,
        recordTimeMs: p.recordTimeMs,
        sourceApp: p.sourceApp,
        merchant: p.merchant,
        accountHint1: p.accountHint1,
        accountHint2: p.accountHint2,
        categoryHint: p.categoryHint,
        cardTail: p.cardTail,
        explicitCurrency: p.explicitCurrency,
        rawText: p.rawText,
        isRefund: p.isRefund,
        source: 'payment',
      );

  factory _IngestCandidate.fromSmart(
    SmartBillParseResult r, {
    required String sourceApp,
  }) => _IngestCandidate(
    recordType: r.recordType,
    money: r.money,
    discount: r.discount,
    recordTimeMs: r.recordTimeMs,
    sourceApp: sourceApp,
    merchant: r.remark,
    accountHint1: r.assetHint,
    accountHint2: r.toAssetHint,
    categoryHint: r.categoryHint,
    explicitCurrency: r.explicitCurrency,
    rawText: r.rawText,
    source: r.source,
  );

  final int recordType;
  final Money money;
  final Money? discount;
  final int recordTimeMs;
  final String sourceApp;
  final String merchant;
  final String? accountHint1;
  final String? accountHint2;
  final String? categoryHint;
  final String? cardTail;
  final String? explicitCurrency;
  final String rawText;
  final bool isRefund;
  final String source;
}

final class _RecentCaptureEntry {
  _RecentCaptureEntry({
    required this.fingerprint,
    required this.crossFingerprint,
    this.channel,
    this.captureId,
    List<String>? mergedCaptureIds,
    required this.atMs,
    this.recordId,
    this.draftId,
    this.sourceApp,
    this.recordType,
    this.moneyMinor,
    this.netMinor,
    this.merchant,
    this.undone = false,
  }) : mergedCaptureIds = [...?mergedCaptureIds];

  static _RecentCaptureEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final fp = raw['fp'];
    final xc = raw['xc'];
    final at = raw['at'];
    if (fp is! String || xc is! String || at is! int) return null;
    final rawCids = raw['cids'];
    return _RecentCaptureEntry(
      fingerprint: fp,
      crossFingerprint: xc,
      channel: raw['ch'] as String?,
      captureId: raw['cid'] as String?,
      mergedCaptureIds: [
        if (rawCids is List)
          for (final c in rawCids)
            if (c is String && c.trim().isNotEmpty) c.trim(),
      ],
      atMs: at,
      recordId: raw['rid'] as String?,
      draftId: raw['did'] as int?,
      sourceApp: raw['app'] as String?,
      recordType: raw['rt'] as int?,
      moneyMinor: raw['mm'] is String
          ? BigInt.tryParse(raw['mm'] as String)
          : null,
      netMinor: raw['nm'] is String
          ? BigInt.tryParse(raw['nm'] as String)
          : null,
      merchant: raw['mer'] as String?,
      undone: raw['undone'] == true,
    );
  }

  final String fingerprint;
  final String crossFingerprint;
  final String? channel;
  final String? captureId;
  final List<String> mergedCaptureIds;
  final int atMs;
  final String? recordId;
  final int? draftId;
  final String? sourceApp;
  final int? recordType;
  final BigInt? moneyMinor;
  final BigInt? netMinor;
  final String? merchant;
  bool undone;

  Map<String, Object?> toJson() => {
    'fp': fingerprint,
    'xc': crossFingerprint,
    'ch': ?channel,
    'cid': ?captureId,
    if (mergedCaptureIds.isNotEmpty) 'cids': mergedCaptureIds,
    'at': atMs,
    'rid': ?recordId,
    'did': ?draftId,
    'app': ?sourceApp,
    'rt': ?recordType,
    if (moneyMinor != null) 'mm': moneyMinor.toString(),
    if (netMinor != null) 'nm': netMinor.toString(),
    'mer': ?merchant,
    if (undone) 'undone': true,
  };
}

/// Bounded FIFO log in `ti_preference['auto_bill_recent_captures']`.
final class _RecentCaptureLog {
  _RecentCaptureLog(this.entries);

  static const int maxEntries = 60;

  factory _RecentCaptureLog.parse(String? raw) {
    if (raw == null || raw.trim().isEmpty) return _RecentCaptureLog([]);
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return _RecentCaptureLog([]);
      return _RecentCaptureLog([
        for (final item in decoded) ?_RecentCaptureEntry.fromJson(item),
      ]);
    } on FormatException {
      return _RecentCaptureLog([]);
    }
  }

  final List<_RecentCaptureEntry> entries;

  void add(_RecentCaptureEntry entry) {
    entries.add(entry);
    if (entries.length > maxEntries) {
      entries.removeRange(0, entries.length - maxEntries);
    }
  }

  /// Associates [captureId] with an existing [draftId] entry (or appends a
  /// lightweight mapping entry when the draft predates the log).
  bool bindCaptureIdToDraft(String captureId, int draftId) {
    final clean = captureId.trim();
    if (clean.isEmpty) return false;
    for (final e in entries.reversed) {
      if (e.draftId == draftId) {
        if (e.captureId == clean || e.mergedCaptureIds.contains(clean)) {
          return false;
        }
        e.mergedCaptureIds.add(clean);
        return true;
      }
    }
    add(
      _RecentCaptureEntry(
        fingerprint: 'cid:$clean',
        crossFingerprint: 'cid:$clean',
        captureId: clean,
        atMs: 0,
        draftId: draftId,
      ),
    );
    return true;
  }

  void markUndone(String recordId) {
    for (final e in entries) {
      if (e.recordId == recordId) e.undone = true;
    }
  }

  String encode() => jsonEncode([for (final e in entries) e.toJson()]);
}
