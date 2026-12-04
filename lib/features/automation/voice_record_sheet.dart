import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/automation/url_scheme_service.dart'
    show filterVisibleCategories, matchCategoryByRef, matchFundingAssetByHint;
import '../../data/db/database.dart';
import '../../data/ledger/ledger_service.dart';
import '../../domain/ledger/record_extra.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart'
    show RateTable, normalizeCurrency;
import '../../domain/rules/auto_map_rules.dart';
import '../../domain/rules/category_lexicon_rules.dart';
import '../../domain/rules/currency_rates.dart'
    show baseCurrency, billSnapshot, transferSnapshot;
import '../../domain/rules/ocr_bill_rules.dart';
import '../../domain/rules/record_keypad_calc.dart' show maxKeypadAmountMinor;
import '../../domain/rules/smart_bill_nlp_rules.dart';
import '../../domain/rules/url_scheme_rules.dart' show parseUrlMoney;
import '../../platform/speech_bridge.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../receipt/receipt_diy_providers.dart';
import '../security/app_lock_providers.dart';
import 'automation_providers.dart';
import 'ocr_ai_settings_page.dart';
import 'smart_quick_sheet.dart' show SmartQuickPrefillResult;

/// Opens the Hold-to-Talk / Tap-to-Speak voice bookkeeping surface (`20dp`
/// centered borderless dialog on desktop/tablet, `20dp` drag-handle bottom
/// sheet on mobile).
Future<bool?> showVoiceRecordSheet(
  BuildContext context, [
  WidgetRef? ref,
  ValueChanged<SmartQuickPrefillResult>? onPrefilled,
]) {
  // ignore: unused_local_variable
  final _ = ref;
  final callerMessenger = ScaffoldMessenger.maybeOf(context);

  if (DesktopAdaptive.useCenteredModalDialog(context)) {
    return showDialog<bool>(
      context: context,
      builder: (dialogCtx) {
        final scheme = Theme.of(dialogCtx).colorScheme;
        final isDesktop = DesktopAdaptive.isDesktop(dialogCtx);
        final maxHeight = (MediaQuery.sizeOf(dialogCtx).height - 48.0).clamp(
          280.0,
          720.0,
        );
        Widget child = _VoiceRecordSheetBody(
          callerMessenger: callerMessenger,
          onPrefilled: onPrefilled,
          onClose: ([saved]) => Navigator.of(dialogCtx).pop(saved),
        );
        if (isDesktop) {
          child = DefaultTextStyle.merge(
            style: const TextStyle(fontFamilyFallback: desktopCjkFontFallback),
            child: child,
          );
        }
        return Dialog(
          key: const Key('voice_record_sheet'),
          elevation: 0,
          backgroundColor: scheme.surface,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 520, maxHeight: maxHeight),
            child: child,
          ),
        );
      },
    );
  }

  return showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    elevation: 0,
    backgroundColor: Theme.of(context).colorScheme.surface,
    sheetAnimationStyle: AnimationStyle.noAnimation,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (sheetCtx) {
      final viewInsets = MediaQuery.viewInsetsOf(sheetCtx);
      final maxHeight =
          (MediaQuery.sizeOf(sheetCtx).height - viewInsets.bottom - 56.0).clamp(
            280.0,
            700.0,
          );
      return Padding(
        key: const Key('voice_record_sheet'),
        padding: EdgeInsets.only(bottom: viewInsets.bottom),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: _VoiceRecordSheetBody(
            callerMessenger: callerMessenger,
            onPrefilled: onPrefilled,
            onClose: ([saved]) => Navigator.of(sheetCtx).pop(saved),
          ),
        ),
      );
    },
  );
}

class _VoiceRecordSheetBody extends ConsumerStatefulWidget {
  const _VoiceRecordSheetBody({
    required this.callerMessenger,
    required this.onClose,
    this.onPrefilled,
  });

  final ScaffoldMessengerState? callerMessenger;
  final void Function([bool? saved]) onClose;
  final ValueChanged<SmartQuickPrefillResult>? onPrefilled;

  @override
  ConsumerState<_VoiceRecordSheetBody> createState() =>
      _VoiceRecordSheetBodyState();
}

class _VoiceRecordSheetBodyState extends ConsumerState<_VoiceRecordSheetBody>
    with WidgetsBindingObserver {
  final TextEditingController _amountController = TextEditingController();
  final TextEditingController _discountController = TextEditingController();
  final TextEditingController _remarkController = TextEditingController();
  final CommandIds _commandIds = CommandIds();
  int _nonce = 0;

  late final SpeechBridge _speechBridge;
  StreamSubscription<String>? _partialSub;
  StreamSubscription<String>? _finalSub;
  StreamSubscription<SpeechErrorEvent>? _errorSub;
  Completer<String>? _nativeFinalCompleter;

  bool _recording = false;
  bool _recordingViaWav = false;
  bool _slideCancelActive = false;
  bool _processing = false;
  bool _submitting = false;

  String _liveTranscript = '';
  String? _error;
  String? _infoMessage;
  bool _showEngineSettingsShortcut = false;

  // Parsed confirm state
  bool _hasConfirmDraft = false;
  int _draftType = RecordType.expense;
  int? _draftCategoryId;
  int? _draftAssetId;
  int? _draftToAssetId;
  String? _draftSourceCurrency;
  int _draftTimeMs = 0;
  String _merchantKeyword = '';
  String _sourceBadge = '';
  bool _learnRule = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _draftTimeMs = DateTime.now().millisecondsSinceEpoch;
    _speechBridge = ref.read(speechBridgeProvider);
    _partialSub = _speechBridge.onSpeechPartial.listen(_onNativePartial);
    _finalSub = _speechBridge.onSpeechFinal.listen(_onNativeFinal);
    _errorSub = _speechBridge.onSpeechError.listen(_onNativeError);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.inactive) {
      if (_recording) {
        unawaited(_cancelCapture());
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_recording) {
      if (_recordingViaWav) {
        unawaited(_speechBridge.cancelWavRecording());
      } else {
        unawaited(_speechBridge.cancelListening());
      }
    }
    _partialSub?.cancel();
    _finalSub?.cancel();
    _errorSub?.cancel();
    _amountController.dispose();
    _discountController.dispose();
    _remarkController.dispose();
    super.dispose();
  }

  void _onNativePartial(String text) {
    if (!mounted || !_recording || _recordingViaWav) return;
    setState(() {
      _liveTranscript = text;
    });
  }

  void _onNativeFinal(String text) {
    final trimmed = text.trim();
    if (trimmed.isNotEmpty) {
      _liveTranscript = trimmed;
    }
    final completer = _nativeFinalCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete(_liveTranscript);
      return;
    }
    if (!mounted || !_recording || _recordingViaWav) return;
    setState(() {
      _recording = false;
    });
    if (_liveTranscript.trim().isNotEmpty) {
      unawaited(_parseAndApplyTranscript(_liveTranscript));
    }
  }

  void _onNativeError(SpeechErrorEvent event) {
    final completer = _nativeFinalCompleter;
    if (completer != null && !completer.isCompleted) {
      if (_liveTranscript.trim().isNotEmpty) {
        completer.complete(_liveTranscript);
      } else {
        completer.completeError(Failure(FailureCode.validation, event.message));
      }
      return;
    }
    if (!mounted) return;
    setState(() {
      _recording = false;
      _processing = false;
      _error = event.message;
      _showEngineSettingsShortcut =
          event.code.contains('PERMISSION') ||
          event.code.contains('UNSUPPORTED');
    });
  }

  bool _isLifecycleInactiveForMic() {
    final lc = WidgetsBinding.instance.lifecycleState;
    return lc == AppLifecycleState.paused ||
        lc == AppLifecycleState.hidden ||
        lc == AppLifecycleState.inactive ||
        lc == AppLifecycleState.detached;
  }

  Future<bool> _isAppLockedForMic() async {
    final lockCheck = ref
        .read(appLockSessionProvider.notifier)
        .evaluateEffectiveLockedOrAsync();
    return lockCheck is Future<bool> ? await lockCheck : lockCheck;
  }

  Future<void> _startCapture() async {
    if (_recording || _processing || _submitting) return;
    if (_isLifecycleInactiveForMic() || await _isAppLockedForMic()) {
      return;
    }
    if (!mounted) return;
    setState(() {
      _error = null;
      _infoMessage = null;
      _showEngineSettingsShortcut = false;
      _slideCancelActive = false;
      _liveTranscript = '';
    });

    try {
      final ocrSvc = await ref.read(ocrServiceProvider.future);
      final speechCfg = await ocrSvc.getSpeechConfig();
      if (!mounted ||
          _isLifecycleInactiveForMic() ||
          await _isAppLockedForMic()) {
        return;
      }
      final bridge = ref.read(speechBridgeProvider);

      if (speechCfg.mode == SpeechEngineMode.customHttp) {
        if (!speechCfg.isCustomHttpConfigured) {
          if (!mounted) return;
          setState(() {
            _error = '尚未配置自定义语音接口地址与模型名称';
            _showEngineSettingsShortcut = true;
          });
          return;
        }
        final ok = await bridge.startWavRecording();
        if (!ok) {
          throw const Failure(FailureCode.validation, '无法启动麦克风录音，请检查权限');
        }
        if (!mounted ||
            _isLifecycleInactiveForMic() ||
            await _isAppLockedForMic()) {
          await bridge.cancelWavRecording();
          return;
        }
        setState(() {
          _recording = true;
          _recordingViaWav = true;
        });
      } else {
        final ok = await bridge.startListening(locale: 'zh-CN');
        if (!ok) {
          throw const Failure(FailureCode.validation, '无法启动语音识别，请检查麦克风权限');
        }
        if (!mounted ||
            _isLifecycleInactiveForMic() ||
            await _isAppLockedForMic()) {
          await bridge.cancelListening();
          return;
        }
        setState(() {
          _recording = true;
          _recordingViaWav = false;
        });
      }
    } on Failure catch (f) {
      if (!mounted) return;
      setState(() {
        _recording = false;
        _error = f.message;
        _showEngineSettingsShortcut =
            f.code == FailureCode.permissionDenied ||
            f.code == FailureCode.unsupportedCapability;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _recording = false;
        _error = safeMessage(e);
      });
    }
  }

  Future<void> _cancelCapture({bool bySlideUp = false}) async {
    if (!_recording) return;
    final viaWav = _recordingViaWav;
    setState(() {
      _recording = false;
      _slideCancelActive = false;
      _liveTranscript = '';
      _infoMessage = bySlideUp ? '已上滑取消本次语音' : '已取消本次录音';
    });
    final bridge = ref.read(speechBridgeProvider);
    if (viaWav) {
      await bridge.cancelWavRecording();
    } else {
      await bridge.cancelListening();
    }
  }

  Future<void> _finishCaptureAndParse() async {
    if (!_recording || _processing) return;
    final viaWav = _recordingViaWav;
    setState(() {
      _recording = false;
      _slideCancelActive = false;
      _processing = true;
      _error = null;
    });

    final bridge = ref.read(speechBridgeProvider);
    try {
      String transcript;
      if (viaWav) {
        final wavBytes = await bridge.stopWavRecording();
        final ocrSvc = await ref.read(ocrServiceProvider.future);
        final speechCfg = await ocrSvc.getSpeechConfig();
        final transcriber = ref.read(speechTranscriberProvider);
        transcript = await transcriber.transcribeWav(
          wavBytes,
          config: speechCfg,
        );
      } else {
        final completer = Completer<String>();
        _nativeFinalCompleter = completer;
        await bridge.stopListening();
        try {
          transcript = await completer.future.timeout(
            const Duration(milliseconds: 900),
            onTimeout: () => _liveTranscript,
          );
        } finally {
          _nativeFinalCompleter = null;
        }
      }
      if (!mounted) return;
      final cleanTranscript = transcript.trim();
      if (cleanTranscript.isEmpty) {
        setState(() {
          _processing = false;
          _error = '未识别到有效语音内容，请靠近麦克风再试一次';
        });
        return;
      }
      setState(() => _liveTranscript = cleanTranscript);
      await _parseAndApplyTranscript(cleanTranscript);
    } on Failure catch (f) {
      if (!mounted) return;
      setState(() {
        _processing = false;
        _error = f.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _processing = false;
        _error = safeMessage(e);
      });
    }
  }

  Future<void> _parseAndApplyTranscript(String rawTranscript) async {
    final raw = rawTranscript.trim();
    if (raw.isEmpty) return;
    setState(() {
      _processing = true;
      _error = null;
      _infoMessage = null;
    });

    try {
      final db = await ref.read(databaseProvider.future);
      final autoService = await ref.read(autoBillServiceProvider.future);
      final bookId = ref.read(currentBookIdProvider).value ?? 1;
      final nowMs = db.nowMs();

      final settings = await autoService.getSettings();
      final excluded = normalizeAutoBillExcludedKeywords(
        settings.excludedKeywords,
      );
      if (matchesAutoBillExcludedKeywords(raw, excluded)) {
        if (!mounted) return;
        setState(() {
          _processing = false;
          _error = '当前语音内容命中排除词规则，已跳过识别';
        });
        return;
      }

      final categories =
          ref.read(categoriesProvider(bookId)).value ??
          await (db.select(
            db.recordCategories,
          )..where((t) => t.accountBookId.equals(bookId))).get();
      final allAssets =
          ref.read(assetsProvider).value ?? await db.select(db.assets).get();
      final links =
          ref.read(assetBooksProvider).value ??
          await db.select(db.assetBooks).get();
      final bankCards = await db.select(db.bankCards).get();
      final rules = await autoService.listRules();
      final customRegexRules = await autoService.getCustomRegexRules();
      final diyConfig =
          ref.read(diyToolbarConfigProvider).value ??
          DiyToolbarConfig.defaults();
      final configuredDefaultAssetId = diyConfig.autoSelectDefaultAccount
          ? diyConfig.defaultAccountId
          : noRef;

      final visibleCategories = filterVisibleCategories(categories);
      final activeCategoryNames = [for (final c in visibleCategories) c.name];
      final boundBooks = <int, Set<int>>{};
      for (final l in links) {
        boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
      }
      final fundingAssets = [
        for (final a in allAssets)
          if (a.type != AssetType.debt &&
              a.status == AssetStatus.active &&
              (boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId)))
            a,
      ];
      final assetNames = [for (final a in fundingAssets) a.name];

      int parsedType;
      Money parsedMoney;
      Money? parsedDiscount;
      int parsedTimeMs;
      String parsedMerchant;
      String? hintAsset1;
      String? hintAsset2;
      String? hintCategory;
      String badge;

      final payment = parsePaymentText(
        raw,
        fallbackNowMs: nowMs,
        strictness: settings.captureStrictness,
        excludedKeywords: excluded,
        customRegexRules: customRegexRules,
      );
      if (payment != null) {
        parsedType = payment.recordType;
        parsedMoney = payment.money;
        parsedDiscount = payment.discount;
        parsedTimeMs = payment.recordTimeMs;
        parsedMerchant = payment.merchant;
        hintAsset1 = payment.accountHint1;
        hintAsset2 = payment.accountHint2;
        hintCategory = payment.categoryHint;
        badge = '语音支付解析';
      } else {
        var nlp = parseNaturalLanguageBill(
          raw,
          nowMs: nowMs,
          categoryNames: activeCategoryNames,
          assetNames: assetNames,
        );
        final aiConfig = await autoService.getAiParserConfig();
        if (aiConfig.isConfigured &&
            (!aiConfig.fallbackOnly ||
                nlp == null ||
                nlp.confidence == SmartBillConfidence.low)) {
          try {
            final aiClient = ref.read(aiBillParserClientProvider);
            final aiBills = await aiClient.parseText(
              raw,
              config: aiConfig,
              nowMs: nowMs,
              categoryNames: activeCategoryNames,
              assetNames: assetNames,
            );
            if (aiBills.isNotEmpty) {
              nlp = aiBills.first;
            }
          } on Failure {
            // Fall back to offline NLP result.
          }
        }
        if (nlp == null) {
          if (!mounted) return;
          setState(() {
            _processing = false;
            _error = '未能从“$raw”中识别出金额，请包含数字或中文金额（如“早饭9块5”）';
          });
          return;
        }
        parsedType = nlp.recordType;
        parsedMoney = nlp.money;
        parsedDiscount = nlp.discount;
        parsedTimeMs = nlp.recordTimeMs;
        parsedMerchant = nlp.remark;
        hintAsset1 = nlp.assetHint;
        hintAsset2 = nlp.toAssetHint;
        hintCategory = nlp.categoryHint;
        badge = nlp.source == 'ai' ? 'AI 语音解析' : '口语离线识账';
      }

      final matched = matchAutoMapRules(rules, [
        parsedMerchant,
        ?hintAsset1,
        ?hintAsset2,
        ?hintCategory,
        raw,
      ]);
      final effectiveType = matched.recordType ?? parsedType;
      final wantCatType = effectiveType == RecordType.income
          ? RecordType.income
          : RecordType.expense;
      final dirCats = filterVisibleCategories(categories, type: wantCatType);

      int? resolvedCatId;
      if (effectiveType != RecordType.transfer) {
        if (matched.categoryId != null) {
          resolvedCatId = dirCats
              .where((c) => c.id == matched.categoryId)
              .firstOrNull
              ?.id;
        }
        if (resolvedCatId == null) {
          final byHint = hintCategory != null
              ? matchCategoryByRef(dirCats, hintCategory, includeHidden: false)
              : null;
          if (payment == null && byHint != null && byHint.parentCatId > 0) {
            resolvedCatId = byHint.id;
          } else {
            final lexiconId = matchVisibleCategoryFromLexicon<RecordCategory>(
              '$parsedMerchant\n$raw',
              categories,
              recordTimeMs: parsedTimeMs,
              recordType: wantCatType,
              idOf: (c) => c.id,
              nameOf: (c) => c.name,
              parentIdOf: (c) => c.parentCatId,
              typeOf: (c) => c.type,
              isHideOf: (c) => c.isHide,
            );
            final lexCat = lexiconId == null
                ? null
                : dirCats.where((c) => c.id == lexiconId).firstOrNull;
            if (payment == null &&
                byHint != null &&
                (lexCat == null || lexCat.parentCatId <= 0) &&
                raw.contains(byHint.name)) {
              resolvedCatId = byHint.id;
            } else {
              resolvedCatId = lexiconId ?? byHint?.id;
            }
          }
        }
        resolvedCatId ??= dirCats.firstOrNull?.id;
      }

      int? resolvedAssetId;
      if (matched.assetId != null) {
        resolvedAssetId = fundingAssets
            .where((a) => a.id == matched.assetId)
            .firstOrNull
            ?.id;
      }
      resolvedAssetId ??= _matchAssetOrTail(
        assets: fundingAssets,
        links: links,
        bankCards: bankCards,
        bookId: bookId,
        rawHint: hintAsset1,
        cardTail: payment?.cardTail,
        rawText: raw,
        sourceApp: payment?.sourceApp,
      )?.id;
      if (resolvedAssetId == null &&
          effectiveType != RecordType.transfer &&
          configuredDefaultAssetId != noRef) {
        resolvedAssetId = fundingAssets
            .where((a) => a.id == configuredDefaultAssetId)
            .firstOrNull
            ?.id;
      }

      int? resolvedToAssetId;
      if (effectiveType == RecordType.transfer) {
        if (matched.toAssetId != null) {
          resolvedToAssetId = fundingAssets
              .where((a) => a.id == matched.toAssetId)
              .firstOrNull
              ?.id;
        }
        resolvedToAssetId ??= _matchAssetOrTail(
          assets: fundingAssets,
          links: links,
          bankCards: bankCards,
          bookId: bookId,
          rawHint: hintAsset2,
        )?.id;
      }

      final cleanMerchant = parsedMerchant.trim();
      final String finalRemark;
      if (settings.voiceKeepRawTranscriptRemark) {
        finalRemark = truncateRunes(raw, 120);
      } else if (matched.remark != null && matched.remark!.trim().isNotEmpty) {
        finalRemark = matched.remark!.trim();
      } else {
        finalRemark = cleanMerchant;
      }
      final sourceCurr =
          payment?.explicitCurrency ?? detectExplicitPaymentCurrency(raw);

      // Direct auto-confirm path when opted in and all required elements + FX rates are complete.
      if (settings.voiceAutoConfirmWhenComplete && widget.onPrefilled == null) {
        final canDirectSave = _areAllVoiceElementsComplete(
          type: effectiveType,
          money: parsedMoney,
          discount: parsedDiscount,
          categoryId: resolvedCatId,
          assetId: resolvedAssetId,
          toAssetId: resolvedToAssetId,
        );
        if (canDirectSave) {
          final booked = await _tryDirectSaveAndShowUndo(
            db: db,
            bookId: bookId,
            type: effectiveType,
            grossMoney: parsedMoney,
            discount: parsedDiscount,
            sourceCurrency: sourceCurr,
            categoryId: resolvedCatId,
            assetId: resolvedAssetId,
            toAssetId: resolvedToAssetId,
            remark: finalRemark,
            recordTimeMs: parsedTimeMs,
            fundingAssets: fundingAssets,
          );
          if (booked) return;
        }
      }

      if (!mounted) return;
      setState(() {
        _processing = false;
        _hasConfirmDraft = true;
        _draftType = effectiveType;
        _draftCategoryId = resolvedCatId;
        _draftAssetId = resolvedAssetId;
        _draftToAssetId = resolvedToAssetId;
        _draftSourceCurrency = sourceCurr;
        _draftTimeMs = parsedTimeMs;
        _merchantKeyword = cleanMerchant.isNotEmpty
            ? cleanMerchant
            : finalRemark;
        _sourceBadge = badge;
        _learnRule = false;
        _amountController.text = parsedMoney.decimal;
        _discountController.text =
            parsedDiscount != null && !parsedDiscount.isZero
            ? parsedDiscount.decimal
            : '';
        _remarkController.text = finalRemark;
        _infoMessage = settings.voiceAutoConfirmWhenComplete
            ? '请补充缺失的账户或汇率信息后确认入账'
            : '已识别语音账单，请核对后确认入账';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _processing = false;
        _error = safeMessage(e);
      });
    }
  }

  bool _areAllVoiceElementsComplete({
    required int type,
    required Money money,
    required Money? discount,
    required int? categoryId,
    required int? assetId,
    required int? toAssetId,
  }) {
    if (money.units <= BigInt.zero ||
        money.storageMinor > maxKeypadAmountMinor) {
      return false;
    }
    if (discount != null && discount.units > money.units) {
      return false;
    }
    if (type == RecordType.transfer) {
      return assetId != null && toAssetId != null && assetId != toAssetId;
    }
    return categoryId != null && assetId != null;
  }

  Future<bool> _tryDirectSaveAndShowUndo({
    required AppDatabase db,
    required int bookId,
    required int type,
    required Money grossMoney,
    required Money? discount,
    required String? sourceCurrency,
    required int? categoryId,
    required int? assetId,
    required int? toAssetId,
    required String remark,
    required int recordTimeMs,
    required List<Asset> fundingAssets,
  }) async {
    try {
      final lockCheck = ref
          .read(appLockSessionProvider.notifier)
          .evaluateEffectiveLockedOrAsync();
      if (lockCheck is Future<bool> ? await lockCheck : lockCheck) {
        return false;
      }
      final ledger = await ref.read(ledgerServiceProvider.future);
      final netMoney = discount != null && !discount.isZero
          ? grossMoney - discount
          : grossMoney;
      final primaryAsset = fundingAssets
          .where((a) => a.id == assetId)
          .firstOrNull;
      final secondaryAsset = type == RecordType.transfer
          ? fundingAssets.where((a) => a.id == toAssetId).firstOrNull
          : null;
      final (bookedNetMoney, bookedDiscount, extra) = await _buildCurrencyExtra(
        db: db,
        recordType: type,
        grossMoney: grossMoney,
        netMoney: netMoney,
        discount: discount,
        explicitSourceCurrency: sourceCurrency,
        primaryAsset: primaryAsset,
        secondaryAsset: secondaryAsset,
      );

      final seed = _commandIds.forPayload([
        'voice-auto-save',
        _nonce++,
        bookId,
        type,
        grossMoney.toJson(),
        discount?.toJson(),
        categoryId,
        assetId,
        toAssetId,
        remark,
        recordTimeMs,
      ]);
      final cmdHash = sha256
          .convert(utf8.encode(seed))
          .toString()
          .substring(0, 48);
      final recordId = await ledger.saveRecord(
        commandId: 'voice-a:$cmdHash',
        draft: RecordDraft(
          type: type,
          money: bookedNetMoney,
          bookId: bookId,
          recordTime: recordTimeMs,
          categoryId: type == RecordType.transfer ? noRef : categoryId!,
          assetId: type == RecordType.transfer ? noRef : (assetId ?? noRef),
          fromAssetId: type == RecordType.transfer ? assetId! : noRef,
          toAssetId: type == RecordType.transfer ? toAssetId! : noRef,
          remark: remark,
          discount: bookedDiscount,
          extra: extra,
        ),
      );

      final bookedCode =
          normalizeCurrency(primaryAsset?.currency) ?? baseCurrency;
      final symbol = await _resolveCurrencySymbol(db, bookedCode);

      await syncDesktopWidgetsBestEffort(ref);
      if (mounted) {
        ref.invalidate(widgetSnapshotProvider);
      }

      if (!mounted) return true;
      final messenger = widget.callerMessenger;
      widget.onClose(true);
      messenger
        ?..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            content: Text('语音已入账 $symbol${bookedNetMoney.decimal}'),
            action: SnackBarAction(
              label: '撤销',
              onPressed: () {
                unawaited(() async {
                  try {
                    await ledger.deleteRecord(
                      commandId: 'voice-undo:$recordId',
                      recordId: recordId,
                    );
                  } catch (_) {
                    // Ignore duplicate undo click.
                  }
                }());
              },
            ),
          ),
        );
      return true;
    } on Failure {
      // Incomplete FX rate or validation failure -> fall back to manual confirm card.
      return false;
    }
  }

  Asset? _matchAssetOrTail({
    required List<Asset> assets,
    required List<AssetBook> links,
    required List<BankCard> bankCards,
    required int bookId,
    required String? rawHint,
    String? cardTail,
    String? rawText,
    String? sourceApp,
  }) {
    final direct = matchFundingAssetByHint(
      assets: assets,
      links: links,
      bookId: bookId,
      rawHint: rawHint,
    );
    if (direct != null) return direct;
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    final tailId = matchBankCardOrAssetByTail(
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
    if (tailId == null) return null;
    return assets.where((a) => a.id == tailId).firstOrNull;
  }

  Future<String> _resolveCurrencySymbol(AppDatabase db, String code) async {
    if (code == 'CNY') return '¥';
    final row = await (db.select(
      db.currencies,
    )..where((t) => t.code.equals(code))).getSingleOrNull();
    final sym = row?.symbol.trim();
    return sym == null || sym.isEmpty ? '$code ' : sym;
  }

  Future<(Money, Money?, RecordExtra)> _buildCurrencyExtra({
    required AppDatabase db,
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
    final sourceCurrency =
        normalizeCurrency(explicitSourceCurrency) ?? primaryCurrency;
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
      final RateTable? rates;
      if (allBaseCurrency) {
        rates = null;
      } else {
        final rows = await db.select(db.currencies).get();
        rates = RateTable.usable([
          for (final c in rows) (code: c.code, rateToAnchor: c.rateToAnchor),
        ]);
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
      final targetMinor = primaryCurrency == secondaryCurrency
          ? grossInFromAc
          : rates!.convertStrict(
              grossInFromAc,
              primaryCurrency,
              secondaryCurrency,
            );
      if (targetMinor > maxKeypadAmountMinor) {
        throw const Failure(FailureCode.validation, '折算后目标金额超出上限');
      }
      extra.currency = transferSnapshot(
        source: primaryCurrency,
        actualOutMinor: actualOutMinor,
        target: secondaryCurrency,
        targetInMinor: targetMinor,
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
    final rows = await db.select(db.currencies).get();
    final rates = RateTable.usable([
      for (final c in rows) (code: c.code, rateToAnchor: c.rateToAnchor),
    ]);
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

  Future<void> _pickDateTime() async {
    final current = DateTime.fromMillisecondsSinceEpoch(_draftTimeMs);
    final date = await showDatePicker(
      context: context,
      initialDate: current,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (date == null || !mounted) return;
    final tod = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(current),
    );
    if (!mounted) return;
    final next = DateTime(
      date.year,
      date.month,
      date.day,
      tod?.hour ?? current.hour,
      tod?.minute ?? current.minute,
    );
    setState(() => _draftTimeMs = next.millisecondsSinceEpoch);
  }

  Future<void> _maybeSaveLearnedRule({
    required int bookId,
    required int type,
    required int? categoryId,
    required int? assetId,
    required int? toAssetId,
    required String keyword,
  }) async {
    if (!_learnRule) return;
    final cleanKey = keyword.trim();
    if (cleanKey.isEmpty ||
        cleanKey.length > 100 ||
        !isAutoMapRuleKey(cleanKey)) {
      return;
    }
    final info = AutoMapInfo(
      recordType: type,
      mapCategoryId: type == RecordType.transfer ? null : categoryId,
      mapAssetId: assetId,
      toAssetId: type == RecordType.transfer ? toAssetId : null,
      bookId: bookId,
    );
    if (!info.hasAnyMapping) return;
    try {
      final autoService = await ref.read(autoBillServiceProvider.future);
      final rules = await autoService.listRules();
      final existing = rules
          .where((r) => r.key.trim().toLowerCase() == cleanKey.toLowerCase())
          .firstOrNull;
      final merged = existing == null
          ? info
          : AutoMapInfo(
              raw: existing.info.raw,
              recordType: info.recordType ?? existing.info.recordType,
              mapCategoryId: info.mapCategoryId ?? existing.info.mapCategoryId,
              mapAssetId: info.mapAssetId ?? existing.info.mapAssetId,
              toAssetId: info.toAssetId ?? existing.info.toAssetId,
              bookId: info.bookId ?? existing.info.bookId,
              remark: existing.info.remark,
              allowAutoConfirm: existing.info.allowAutoConfirm,
            );
      await autoService.saveRule(
        commandId: _commandIds.forPayload([
          'voice-learn-rule',
          _nonce++,
          existing?.id,
          cleanKey,
          merged.encode(),
        ]),
        id: existing?.id,
        key: cleanKey,
        info: merged,
      );
      unawaited(autoService.syncNativeConfig());
    } catch (_) {
      // Non-blocking convenience rule persistence.
    }
  }

  Future<void> _confirmSave(
    List<RecordCategory> categories,
    List<Asset> assets,
    int bookId,
  ) async {
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _error = null;
    });

    try {
      final grossMoney = parseUrlMoney(
        _amountController.text,
        fieldLabel: '金额',
      );
      Money? discount;
      final discRaw = _discountController.text.trim();
      if (discRaw.isNotEmpty) {
        final parsedDisc = parseUrlMoney(
          discRaw,
          fieldLabel: '优惠金额',
          allowZero: true,
        );
        if (parsedDisc.units > grossMoney.units) {
          throw const Failure(FailureCode.validation, '优惠金额不能大于账单金额');
        }
        if (!parsedDisc.isZero) discount = parsedDisc;
      }

      final wantCatType = _draftType == RecordType.income
          ? RecordType.income
          : RecordType.expense;
      final dirCats = filterVisibleCategories(categories, type: wantCatType);
      final validCatId = _draftType == RecordType.transfer
          ? null
          : (dirCats.any((c) => c.id == _draftCategoryId)
                ? _draftCategoryId
                : dirCats.firstOrNull?.id);
      final validAssetId = assets.any((a) => a.id == _draftAssetId)
          ? _draftAssetId
          : null;
      final validToAssetId = assets.any((a) => a.id == _draftToAssetId)
          ? _draftToAssetId
          : null;

      if (_draftType == RecordType.transfer) {
        if (validAssetId == null || validToAssetId == null) {
          throw const Failure(FailureCode.validation, '转账必须同时选择转出账户与转入账户');
        }
        if (validAssetId == validToAssetId) {
          throw const Failure(FailureCode.validation, '转出账户和转入账户不能相同');
        }
      } else if (validCatId == null) {
        throw const Failure(FailureCode.validation, '请选择账单分类');
      }

      final cleanRemark = _remarkController.text.trim();
      final learnKeyword = _merchantKeyword.trim().isNotEmpty
          ? _merchantKeyword.trim()
          : cleanRemark;
      await _maybeSaveLearnedRule(
        bookId: bookId,
        type: _draftType,
        categoryId: validCatId,
        assetId: validAssetId,
        toAssetId: validToAssetId,
        keyword: learnKeyword,
      );

      if (widget.onPrefilled != null) {
        widget.onPrefilled!(
          SmartQuickPrefillResult(
            type: _draftType,
            money: grossMoney,
            discount: discount,
            sourceCurrency: _draftSourceCurrency,
            categoryId: validCatId,
            assetId: validAssetId,
            toAssetId: validToAssetId,
            remark: cleanRemark,
            recordTimeMs: _draftTimeMs,
          ),
        );
        if (mounted) widget.onClose(true);
        return;
      }

      final db = await ref.read(databaseProvider.future);
      final ledger = await ref.read(ledgerServiceProvider.future);
      final netMoney = discount != null ? grossMoney - discount : grossMoney;
      final primaryAsset = assets
          .where((a) => a.id == validAssetId)
          .firstOrNull;
      final secondaryAsset = _draftType == RecordType.transfer
          ? assets.where((a) => a.id == validToAssetId).firstOrNull
          : null;
      final (bookedNetMoney, bookedDiscount, extra) = await _buildCurrencyExtra(
        db: db,
        recordType: _draftType,
        grossMoney: grossMoney,
        netMoney: netMoney,
        discount: discount,
        explicitSourceCurrency: _draftSourceCurrency,
        primaryAsset: primaryAsset,
        secondaryAsset: secondaryAsset,
      );

      final seed = _commandIds.forPayload([
        'voice-manual-save',
        _nonce++,
        bookId,
        _draftType,
        grossMoney.toJson(),
        discount?.toJson(),
        validCatId,
        validAssetId,
        validToAssetId,
        cleanRemark,
        _draftTimeMs,
      ]);
      final cmdHash = sha256
          .convert(utf8.encode(seed))
          .toString()
          .substring(0, 48);
      await ledger.saveRecord(
        commandId: 'voice-m:$cmdHash',
        draft: RecordDraft(
          type: _draftType,
          money: bookedNetMoney,
          bookId: bookId,
          recordTime: _draftTimeMs,
          categoryId: _draftType == RecordType.transfer ? noRef : validCatId!,
          assetId: _draftType == RecordType.transfer
              ? noRef
              : (validAssetId ?? noRef),
          fromAssetId: _draftType == RecordType.transfer
              ? validAssetId!
              : noRef,
          toAssetId: _draftType == RecordType.transfer
              ? validToAssetId!
              : noRef,
          remark: cleanRemark,
          discount: bookedDiscount,
          extra: extra,
        ),
      );

      final bookedCode =
          normalizeCurrency(primaryAsset?.currency) ?? baseCurrency;
      final symbol = await _resolveCurrencySymbol(db, bookedCode);
      await syncDesktopWidgetsBestEffort(ref);
      if (mounted) {
        ref.invalidate(widgetSnapshotProvider);
      }

      if (!mounted) return;
      widget.callerMessenger
        ?..clearSnackBars()
        ..showSnackBar(
          SnackBar(content: Text('已确认入账 $symbol${bookedNetMoney.decimal}')),
        );
      widget.onClose(true);
    } catch (e) {
      if (mounted) setState(() => _error = safeMessage(e));
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  void _openEngineSettings() {
    unawaited(
      pushDesktopModalOrMaterialRoute<bool>(
        context,
        maxWidth: 560,
        maxHeight: 720,
        child: const OcrAiSettingsPage(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<AppLockSessionState>(appLockSessionProvider, (prev, next) {
      if (next.isLocked && _recording) {
        unawaited(_cancelCapture());
      }
    });
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final horizontalPad = isDesktop ? 20.0 : 16.0;

    final bookId = ref.watch(currentBookIdProvider).value ?? 1;
    final categories =
        ref.watch(categoriesProvider(bookId)).value ?? const <RecordCategory>[];
    final links = ref.watch(assetBooksProvider).value ?? const <AssetBook>[];
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    final assets = (ref.watch(assetsProvider).value ?? const <Asset>[])
        .where(
          (a) =>
              a.type != AssetType.debt &&
              a.status == AssetStatus.active &&
              (boundBooks[a.id] == null || boundBooks[a.id]!.contains(bookId)),
        )
        .toList(growable: false);
    final diyConfig =
        ref.watch(diyToolbarConfigProvider).value ??
        DiyToolbarConfig.defaults();
    final configuredDefaultId = diyConfig.autoSelectDefaultAccount
        ? diyConfig.defaultAccountId
        : noRef;
    final speechCfg =
        ref.watch(speechEngineConfigProvider).value ??
        const SpeechEngineConfig();

    final wantCatType = _draftType == RecordType.income
        ? RecordType.income
        : RecordType.expense;
    final dirCats = filterVisibleCategories(categories, type: wantCatType);
    final validCatId = dirCats.any((c) => c.id == _draftCategoryId)
        ? _draftCategoryId
        : dirCats.firstOrNull?.id;
    final validAssetId = assets.any((a) => a.id == _draftAssetId)
        ? _draftAssetId
        : null;
    final validToAssetId = assets.any((a) => a.id == _draftToAssetId)
        ? _draftToAssetId
        : null;

    final selectedAssetCurr = normalizeCurrency(
      assets.where((a) => a.id == validAssetId).firstOrNull?.currency,
    );
    final effectiveCurr =
        normalizeCurrency(_draftSourceCurrency) ??
        selectedAssetCurr ??
        baseCurrency;
    final amountLabel = effectiveCurr == 'CNY' ? '金额（元）' : '金额（$effectiveCurr）';
    final discountLabel = effectiveCurr == 'CNY'
        ? '优惠减免（元，可选）'
        : '优惠减免（$effectiveCurr，可选）';

    final catMap = {for (final c in categories) c.id: c.name};
    final assetMap = {for (final a in assets) a.id: a.name};
    final learnKeywordDisplay = _merchantKeyword.trim().isNotEmpty
        ? _merchantKeyword.trim()
        : _remarkController.text.trim();
    final canShowLearnToggle =
        learnKeywordDisplay.isNotEmpty && isAutoMapRuleKey(learnKeywordDisplay);
    final targetSummary = _draftType == RecordType.transfer
        ? '${assetMap[validAssetId] ?? '转出'} → ${assetMap[validToAssetId] ?? '转入'}'
        : [
            if (validCatId != null && catMap[validCatId] != null)
              catMap[validCatId]!,
            assetMap[validAssetId] ?? '未选账户',
          ].join(' · ');

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            horizontalPad,
            isDesktop ? 14 : 0,
            isDesktop ? 10 : 8,
            8,
          ),
          child: Row(
            children: [
              Icon(Icons.mic_rounded, size: 20, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '语音记账',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: tallyNestedSurfaceColor(scheme),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  speechCfg.mode == SpeechEngineMode.customHttp
                      ? '自定义接口'
                      : '系统端侧',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              if (isDesktop)
                CloseButton(onPressed: () => widget.onClose())
              else
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '关闭',
                  onPressed: () => widget.onClose(),
                  icon: const Icon(Icons.close),
                ),
            ],
          ),
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(horizontalPad, 4, horizontalPad, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!_hasConfirmDraft) ...[
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: tallyNestedSurfaceColor(scheme),
                      borderRadius: BorderRadius.circular(kTallyNestedRadius),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '支持一句话说出金额、账户、分类与双账户转账：',
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '· 支出：“早饭买煎饼微信花了9块5”\n'
                          '· 收入：“发工资招行储蓄卡入账8500”\n'
                          '· 转账：“用招行储蓄卡还招行信用卡3500”',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            height: 1.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                ],
                if (_liveTranscript.isNotEmpty) ...[
                  Container(
                    key: const Key('voice_live_transcript'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: tallyNestedSurfaceColor(scheme),
                      borderRadius: BorderRadius.circular(kTallyNestedRadius),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.graphic_eq_rounded,
                          size: 18,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _liveTranscript,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (_error != null) ...[
                  Container(
                    key: const Key('voice_permission_banner'),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: scheme.errorContainer,
                      borderRadius: BorderRadius.circular(kTallyNestedRadius),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _error!,
                          style: TextStyle(color: scheme.onErrorContainer),
                        ),
                        if (_showEngineSettingsShortcut) ...[
                          const SizedBox(height: 8),
                          TallySoftButton.icon(
                            key: const Key('voice_open_engine_settings_button'),
                            compact: true,
                            onPressed: _openEngineSettings,
                            icon: const Icon(Icons.tune_rounded, size: 16),
                            label: const Text('打开智能识别引擎设置'),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (_infoMessage != null) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(kTallyNestedRadius),
                    ),
                    child: Text(
                      _infoMessage!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSecondaryContainer,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (!_hasConfirmDraft) ...[
                  Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GestureDetector(
                          key: const Key('voice_record_hold_button'),
                          onTap: _processing
                              ? null
                              : (_recording
                                    ? _finishCaptureAndParse
                                    : _startCapture),
                          onLongPressStart: _processing
                              ? null
                              : (_) => unawaited(_startCapture()),
                          onLongPressMoveUpdate: !_recording
                              ? null
                              : (details) {
                                  final cancel =
                                      details.localOffsetFromOrigin.dy < -36.0;
                                  if (cancel != _slideCancelActive) {
                                    setState(() => _slideCancelActive = cancel);
                                  }
                                },
                          onLongPressEnd: !_recording
                              ? null
                              : (_) {
                                  if (_slideCancelActive) {
                                    unawaited(_cancelCapture(bySlideUp: true));
                                  } else {
                                    unawaited(_finishCaptureAndParse());
                                  }
                                },
                          onLongPressCancel: !_recording
                              ? null
                              : () => unawaited(_cancelCapture()),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 140),
                            width: 84,
                            height: 84,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: _slideCancelActive
                                  ? scheme.errorContainer
                                  : (_recording
                                        ? scheme.primary
                                        : tallySoftButtonFillColor(scheme)),
                            ),
                            child: Icon(
                              _slideCancelActive
                                  ? Icons.close_rounded
                                  : (_recording
                                        ? Icons.mic_rounded
                                        : Icons.mic_none_rounded),
                              size: 36,
                              color: _slideCancelActive
                                  ? scheme.onErrorContainer
                                  : (_recording
                                        ? scheme.onPrimary
                                        : scheme.primary),
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          _processing
                              ? '正在解析语音内容…'
                              : (_slideCancelActive
                                    ? '松开手指取消本次语音'
                                    : (_recording
                                          ? '正在聆听… 松开解析，上滑取消'
                                          : '按住说话，或轻点开始录音')),
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: _slideCancelActive
                                ? scheme.error
                                : scheme.onSurface,
                          ),
                        ),
                        if (_recording) ...[
                          const SizedBox(height: 12),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              TallySoftButton.icon(
                                key: const Key('voice_record_cancel_button'),
                                compact: true,
                                onPressed: _cancelCapture,
                                icon: const Icon(Icons.close_rounded, size: 16),
                                label: const Text('取消'),
                              ),
                              const SizedBox(width: 12),
                              FilledButton.icon(
                                key: const Key('voice_record_finish_button'),
                                onPressed: _finishCaptureAndParse,
                                icon: const Icon(Icons.check_rounded, size: 16),
                                label: const Text('说完了'),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ] else ...[
                  Column(
                    key: const Key('voice_confirm_card'),
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '核对语音识别结果',
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (_sourceBadge.isNotEmpty)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.primaryContainer,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                _sourceBadge,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onPrimaryContainer,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<int>(
                          key: const Key('voice_confirm_type_segment'),
                          showSelectedIcon: false,
                          segments: const [
                            ButtonSegment(
                              value: RecordType.expense,
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text('支出', maxLines: 1, softWrap: false),
                              ),
                            ),
                            ButtonSegment(
                              value: RecordType.income,
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text('收入', maxLines: 1, softWrap: false),
                              ),
                            ),
                            ButtonSegment(
                              value: RecordType.transfer,
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text('转账', maxLines: 1, softWrap: false),
                              ),
                            ),
                          ],
                          selected: {_draftType},
                          onSelectionChanged: (s) =>
                              setState(() => _draftType = s.first),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        key: const Key('voice_confirm_amount_input'),
                        controller: _amountController,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        decoration: InputDecoration(labelText: amountLabel),
                      ),
                      if (_discountController.text.trim().isNotEmpty) ...[
                        const SizedBox(height: 12),
                        TextField(
                          key: const Key('voice_confirm_discount_input'),
                          controller: _discountController,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          decoration: InputDecoration(labelText: discountLabel),
                        ),
                      ],
                      if (_draftType != RecordType.transfer) ...[
                        const SizedBox(height: 12),
                        LayoutBuilder(
                          builder: (context, constraints) {
                            final catSelect = TallySelectField<int>(
                              key: const Key('voice_confirm_category_field'),
                              label: '分类',
                              value: validCatId,
                              options: buildCategorySelectOptions(dirCats),
                              onChanged: (v) =>
                                  setState(() => _draftCategoryId = v),
                            );
                            final assetSelect = TallyAccountSelectField(
                              key: const Key('voice_confirm_asset_field'),
                              label: '资金账户',
                              assets: assets,
                              value: validAssetId,
                              allowNone: true,
                              noneLabel: '不指定账户',
                              defaultAccountId: configuredDefaultId,
                              onChanged: (v) =>
                                  setState(() => _draftAssetId = v),
                            );
                            if (constraints.maxWidth < 440) {
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  catSelect,
                                  const SizedBox(height: 10),
                                  assetSelect,
                                ],
                              );
                            }
                            return Row(
                              children: [
                                Expanded(child: catSelect),
                                const SizedBox(width: 10),
                                Expanded(child: assetSelect),
                              ],
                            );
                          },
                        ),
                      ] else ...[
                        const SizedBox(height: 12),
                        TallyAccountSelectField(
                          key: const Key('voice_confirm_asset_field'),
                          label: '转出账户',
                          assets: assets,
                          value: validAssetId,
                          allowNone: false,
                          defaultAccountId: configuredDefaultId,
                          onChanged: (v) => setState(() => _draftAssetId = v),
                        ),
                        const SizedBox(height: 12),
                        TallyAccountSelectField(
                          key: const Key('voice_confirm_to_asset_field'),
                          label: '转入账户',
                          assets: assets,
                          value: validToAssetId,
                          allowNone: false,
                          defaultAccountId: configuredDefaultId,
                          onChanged: (v) => setState(() => _draftToAssetId = v),
                        ),
                      ],
                      const SizedBox(height: 12),
                      TextField(
                        key: const Key('voice_confirm_remark_input'),
                        controller: _remarkController,
                        onChanged: (_) => setState(() {}),
                        decoration: const InputDecoration(labelText: '备注'),
                      ),
                      const SizedBox(height: 10),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TallySoftButton.icon(
                          key: const Key('voice_confirm_time_button'),
                          compact: true,
                          onPressed: _pickDateTime,
                          icon: const Icon(Icons.schedule, size: 16),
                          label: Text(
                            formatDateTime(
                              DateTime.fromMillisecondsSinceEpoch(_draftTimeMs),
                            ),
                          ),
                        ),
                      ),
                      if (canShowLearnToggle) ...[
                        const SizedBox(height: 4),
                        CheckboxListTile(
                          key: const Key('voice_confirm_learn_rule_toggle'),
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          value: _learnRule,
                          onChanged: (v) =>
                              setState(() => _learnRule = v ?? false),
                          title: Text(
                            '记住「$learnKeywordDisplay → $targetSummary」',
                            style: theme.textTheme.bodyMedium,
                          ),
                        ),
                      ],
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          TallySoftButton.icon(
                            key: const Key('voice_retry_button'),
                            onPressed: _submitting
                                ? null
                                : () {
                                    setState(() {
                                      _hasConfirmDraft = false;
                                      _error = null;
                                      _infoMessage = null;
                                    });
                                  },
                            icon: const Icon(Icons.mic_none_rounded, size: 18),
                            label: const Text('重说'),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: FilledButton.icon(
                              key: const Key('voice_confirm_save_button'),
                              onPressed: _submitting
                                  ? null
                                  : () => _confirmSave(
                                      categories,
                                      assets,
                                      bookId,
                                    ),
                              icon: const Icon(
                                Icons.check_circle_outline,
                                size: 18,
                              ),
                              label: Text(
                                _submitting
                                    ? '保存中…'
                                    : (widget.onPrefilled != null
                                          ? '填入记账单'
                                          : '确认入账'),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}
