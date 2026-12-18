import 'dart:async';
import 'dart:convert' show jsonDecode;
import 'dart:io' show Directory;
import 'dart:math' as math;

import 'package:drift/drift.dart' show OrderingTerm;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/adaptive.dart';
import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../data/db/database.dart';
import '../../data/debt/debt_service.dart';
import '../../data/ledger/ledger_service.dart';
import '../../data/repo/ledger_queries.dart';
import '../../data/tools/template_remark_service.dart';
import '../../domain/ledger/effects.dart' show effectiveReimburseAssetId;
import '../../domain/ledger/record_extra.dart';
import '../../domain/ledger/record_relations.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/app_settings_rules.dart';
import '../../domain/rules/asset_overview.dart'
    show RateTable, normalizeCurrency;
import '../../domain/rules/batch_edit_rules.dart'
    show isAdvanceSettlementChildRecord, isInstallmentGeneratedRecord;
import '../../domain/rules/currency_rates.dart';
import '../../domain/rules/debt_rules.dart' show LoanInfo, isDebtVisibleInBook;
import '../../domain/rules/record_keypad_calc.dart';
import '../assets/assets_page.dart';
import '../attachments/attachment_providers.dart';
import '../automation/automation_providers.dart'
    show widgetSnapshotServiceProvider;
import '../automation/smart_quick_sheet.dart'
    show SmartQuickPrefillResult, showSmartQuickPrefillDialogOrSheet;
import '../budget/budget_widgets.dart';
import '../categories/categories_page.dart';
import '../common/catalog_icons.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import '../receipt/diy_toolbar_settings_page.dart';
import '../receipt/receipt_diy_providers.dart';
import '../stats/tag_stats_page.dart' show TagColorDot, parseTagColor;
import '../tags/tags_page.dart';
import '../templates/template_providers.dart';
import '../templates/templates_page.dart'
    show TemplatePrefill, TemplateQuickBar, TemplatesPage;
import 'desktop_record_editor_dialog.dart';
import 'record_keypad.dart';

/// Keypad upper bound (`docs/reference/ledger-catalog.md` §5).
final maxAmount = Money.parse('88888888888.00');

final amountInputFormatters = <TextInputFormatter>[
  FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d{0,2}')),
];

final _keypadExpressionFormatters = <TextInputFormatter>[
  TextInputFormatter.withFunction((oldValue, newValue) {
    final normalized = newValue.text
        .replaceAll('*', '×')
        .replaceAll('/', '÷')
        .replaceAll('−', '-');
    if (!RegExp(r'^[0-9.+\-×÷]*$').hasMatch(normalized)) {
      return oldValue;
    }
    if (normalized == newValue.text) return newValue;
    return newValue.copyWith(
      text: normalized,
      selection: TextSelection.collapsed(
        offset: newValue.selection.end.clamp(0, normalized.length),
      ),
    );
  }),
];

Money parseAmount(String text) {
  final t = text.trim();
  if (t.isEmpty) return Money.zero();
  final normalized = t.endsWith('.') ? t.substring(0, t.length - 1) : t;
  final money = Money.parse(
    normalized.startsWith('.') ? '0$normalized' : normalized,
  );
  if (money.units > maxAmount.units) {
    throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
  }
  return money;
}

enum _BottomPanelMode { customKeypad, osKeyboard, frequentRemarks }

/// Virtual create-only editor mode for in-place lending/borrowing quick entry.
const int kQuickEditorTypeDebt = 101;

/// Virtual create-only editor mode for in-place deposit quick entry.
const int kQuickEditorTypeDeposit = 102;

enum _QuickDebtAction { lendOut, collect, borrowIn, repay }

enum _QuickDepositAction { payDeposit, refundDeposit }

const String _followAccountCurrencySentinel = '__FOLLOW_ACCOUNT__';

/// Returns `true` when [cat] (or its [parent] when [cat] does not specify `nib`)
/// carries `extra_info.nib == true / 1` ("default exclude from budget", `C-08.6`).
bool categoryDefaultsExcludeBudget(
  RecordCategory? cat, {
  RecordCategory? parent,
}) {
  bool? parseNib(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map || !decoded.containsKey('nib')) return null;
      final v = decoded['nib'];
      if (v is bool) return v;
      if (v is int) return v != 0;
      if (v is String) {
        final s = v.trim().toLowerCase();
        if (s == '1' || s == 'true') return true;
        if (s == '0' || s == 'false') return false;
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  return parseNib(cat?.extraInfo) ?? parseNib(parent?.extraInfo) ?? false;
}

final class _AggregatedRemark {
  _AggregatedRemark({
    required this.representative,
    required this.totalUsedTimes,
    required this.latestId,
    required this.hasExactCategory,
  });

  Remark representative;
  int totalUsedTimes;
  int latestId;
  bool hasExactCategory;
}

List<Remark> _deduplicateAndSortRemarks(
  Iterable<Remark> rows, {
  int? prioritizeExactCategoryId,
}) {
  final byContent = <String, _AggregatedRemark>{};
  for (final r in rows) {
    final text = r.content.trim();
    if (text.isEmpty) continue;
    final isExact =
        prioritizeExactCategoryId != null &&
        r.recordCatId == prioritizeExactCategoryId;
    final existing = byContent[text];
    if (existing == null) {
      byContent[text] = _AggregatedRemark(
        representative: r,
        totalUsedTimes: r.usedTimes,
        latestId: r.id,
        hasExactCategory: isExact,
      );
    } else {
      existing.totalUsedTimes += r.usedTimes;
      if (r.id > existing.latestId) {
        existing.latestId = r.id;
      }
      final repIsExact =
          prioritizeExactCategoryId != null &&
          existing.representative.recordCatId == prioritizeExactCategoryId;
      final shouldReplaceRep = isExact != repIsExact
          ? isExact
          : (r.usedTimes > existing.representative.usedTimes ||
                (r.usedTimes == existing.representative.usedTimes &&
                    r.id > existing.representative.id));
      if (shouldReplaceRep) {
        existing.representative = r;
      }
      if (isExact) {
        existing.hasExactCategory = true;
      }
    }
  }
  final list = byContent.values.toList()
    ..sort((a, b) {
      if (a.hasExactCategory != b.hasExactCategory) {
        return a.hasExactCategory ? -1 : 1;
      }
      final cmpUsed = b.totalUsedTimes.compareTo(a.totalUsedTimes);
      if (cmpUsed != 0) return cmpUsed;
      return b.latestId.compareTo(a.latestId);
    });
  return [for (final item in list) item.representative];
}

class RecordEditorPage extends ConsumerStatefulWidget {
  const RecordEditorPage({
    super.key,
    this.recordId,
    this.copyFromRecordId,
    this.initialType,
    this.initialCategory,
    this.initialTemplateId,
    this.initialAsset,
    this.initialFrom,
    this.initialTo,
    this.initialAmount,
    this.initialTargetAmount,
    this.initialDiscount,
    this.initialSourceCurrency,
    this.initialFee,
    this.initialFeeFromTarget,
    this.initialTagIds,
    this.initialExcludeBudget,
    this.initialExcludeExIn,
    this.initialRemark,
    this.initialRecordTimeMs,
    this.embeddedInDesktopDialog = false,
  });

  final String? recordId;
  final String? copyFromRecordId;
  final int? initialType;
  final int? initialCategory;
  final int? initialTemplateId;

  /// Prefill for new bills (e.g. "还款" from a credit card opens a transfer).
  final int? initialAsset;
  final int? initialFrom;
  final int? initialTo;
  final String? initialAmount;
  final String? initialTargetAmount;
  final String? initialDiscount;
  final String? initialSourceCurrency;
  final String? initialFee;
  final bool? initialFeeFromTarget;
  final List<String>? initialTagIds;
  final bool? initialExcludeBudget;
  final bool? initialExcludeExIn;
  final String? initialRemark;
  final int? initialRecordTimeMs;
  final bool embeddedInDesktopDialog;

  @override
  ConsumerState<RecordEditorPage> createState() => _RecordEditorPageState();
}

class _RecordEditorPageState extends ConsumerState<RecordEditorPage>
    with WidgetsBindingObserver {
  final amount = TextEditingController();
  final converted = TextEditingController();
  final discount = TextEditingController();
  final fee = TextEditingController();
  final remark = TextEditingController();
  final _quickTargetName = TextEditingController();
  late final FocusNode _amountFocus = FocusNode(
    debugLabel: 'record-editor-amount',
    onKeyEvent: _handleAmountFieldKeyEvent,
  );
  late final FocusNode _remarkFocus = FocusNode(
    debugLabel: 'record-editor-remark',
    onKeyEvent: _handleAuxFieldKeyEvent,
  );
  late final FocusNode _feeFocus = FocusNode(
    debugLabel: 'record-editor-fee',
    onKeyEvent: _handleAuxFieldKeyEvent,
  );
  late final FocusNode _quickTargetNameFocus = FocusNode(
    debugLabel: 'record-editor-quick-target-name',
    onKeyEvent: _handleAuxFieldKeyEvent,
  );
  late final FocusNode _desktopScopeFocus = FocusNode(
    debugLabel: 'record-editor-desktop-scope',
    onKeyEvent: _handleDesktopScopeKeyEvent,
  );
  final ids = CommandIds();
  final imageIds = CommandIds();
  final remarkIds = CommandIds();
  final diyStyleIds = CommandIds();

  int _draftNonce = 0;
  int _diyStyleSeq = 0;
  int _inFlightStyleSaves = 0;
  Future<void> _diyStyleSaveChain = Future<void>.value();
  RecordDatePickerStyle? _localDatePickerStyle;
  RecordTimePickerStyle? _localTimePickerStyle;
  int? _copiedSourceBookId;
  int? _resolvedBookId;
  int? _initialCategoriesBookId;
  List<RecordCategory> _initialCategories = const <RecordCategory>[];
  List<Asset> _initialAssets = const <Asset>[];
  List<AssetBook> _initialAssetBooks = const <AssetBook>[];
  static const List<int> _creatableRecordTypes = <int>[
    RecordType.expense,
    RecordType.income,
    RecordType.transfer,
    RecordType.reimbursable,
    kQuickEditorTypeDebt,
    kQuickEditorTypeDeposit,
    RecordType.advanceExpense,
    RecordType.advanceIncome,
  ];

  int type = RecordType.expense;
  _QuickDebtAction _quickDebtAction = _QuickDebtAction.lendOut;
  _QuickDepositAction _quickDepositAction = _QuickDepositAction.payDeposit;
  int _quickSelectedDebtId = noRef;
  DateTime? _quickEndDate;
  bool _userTouchedType = false;
  int? categoryId;
  int? parentCatId;
  bool _userTouchedCategory = false;
  bool _bookSwitchedInSession = false;
  bool _userTouchedAsset = false;
  bool _assetAutoLinked = false;
  int? _categoryHistoryBookId;
  Map<int, List<int>> _categoryRecentAccountIds = const <int, List<int>>{};
  int _categoryHistoryLoadSeq = 0;
  int? _middleActivePointer;
  int? _lastBlockedMiddlePointer;
  Offset? _middlePointerDownPos;
  Duration? _middlePointerDownTime;
  Offset _middleTotalDelta = Offset.zero;
  double _middleDragDx = 0.0;
  bool _middleSwipeBlockedByChild = false;
  bool _middleDragHandledByArena = false;
  Set<String> selectedTagIds = {};
  List<String> imageNames = const <String>[];
  final Set<String> _sessionStagedImageNames = <String>{};
  BillAttachmentService? _cachedAttachmentService;
  AppDatabase? _cachedDatabase;
  Future<Directory> Function()? _cachedAttachmentsDirOverride;
  BillLocationInfo? location;
  int assetId = noRef, fromAssetId = noRef, toAssetId = noRef;

  /// Currency the amount is entered in; null = follow the selected account currency.
  String? sourceCurrency;

  /// The user typed the converted amount themselves (stop auto-filling).
  bool convertedEdited = false;

  /// True while preserving an existing FX bill's loaded converted amount until
  /// the user edits amount/discount/currency/account.
  bool _preservingLoadedConversion = false;
  int _pickerReorderSeq = 0;
  bool feeFromTarget = false;
  bool excludeBudget = false, excludeExIn = false;
  bool _userTouchedExcludeBudget = false;
  bool _attachmentsExpanded = false;
  bool _savedAndResetBanner = false;
  bool _remarksShowAllScope = false;
  _BottomPanelMode _panelMode = _BottomPanelMode.customKeypad;
  bool _desktopKeypadExpanded = false;
  bool _desktopRemarksExpanded = false;
  bool _didAutoFocusDesktopAmount = false;
  bool _imeWasVisible = false;
  DateTime time = DateTime.now();
  LedgerRecord? original;
  bool loading = true, busy = false;
  String? error;

  bool get editing => widget.recordId != null;

  bool get _isQuickDebtMode => !editing && type == kQuickEditorTypeDebt;

  bool get _isQuickDepositMode => !editing && type == kQuickEditorTypeDeposit;

  bool get _isQuickDebtOrDepositMode => _isQuickDebtMode || _isQuickDepositMode;

  bool get _isNonCategoryMode =>
      type == RecordType.transfer || _isQuickDebtOrDepositMode;

  bool get _isQuickDebtRepay =>
      _isQuickDebtMode && _quickDebtAction == _QuickDebtAction.repay;

  static bool _isDepositDebtAsset(Asset a) {
    if (a.type != AssetType.debt || a.subType != AssetType.debtLend) {
      return false;
    }
    try {
      return LoanInfo.parse(a.loanInfo).isDeposit;
    } on Object {
      return false;
    }
  }

  List<Asset> _quickEligibleDebts({
    required int wantSubType,
    required bool wantDeposit,
    int? bookId,
    Iterable<Asset>? sourceAssets,
    Map<int, Set<int>>? bindings,
  }) {
    final all =
        sourceAssets ?? (ref.read(assetsProvider).value ?? _initialAssets);
    final map =
        bindings ??
        _buildAssetBookBindings(
          ref.read(assetBooksProvider).value ?? _initialAssetBooks,
        );
    final resolvedBook =
        bookId ?? (ref.read(currentBookIdProvider).value ?? _resolvedBookId);
    return [
      for (final a in all)
        if (a.type == AssetType.debt &&
            a.status == AssetStatus.active &&
            a.subType == wantSubType &&
            _isDepositDebtAsset(a) == wantDeposit &&
            (resolvedBook == null ||
                isDebtVisibleInBook(
                  boundBookIds: map[a.id] ?? const <int>{},
                  queryBookId: resolvedBook,
                )))
          a,
    ];
  }

  Asset? _resolveActiveQuickTargetDebt({
    int? bookId,
    Iterable<Asset>? sourceAssets,
    Map<int, Set<int>>? bindings,
  }) {
    if (_isQuickDebtMode) {
      switch (_quickDebtAction) {
        case _QuickDebtAction.lendOut:
          if (_quickSelectedDebtId == noRef) return null;
          return _quickEligibleDebts(
            wantSubType: AssetType.debtLend,
            wantDeposit: false,
            bookId: bookId,
            sourceAssets: sourceAssets,
            bindings: bindings,
          ).where((d) => d.id == _quickSelectedDebtId).firstOrNull;
        case _QuickDebtAction.borrowIn:
          if (_quickSelectedDebtId == noRef) return null;
          return _quickEligibleDebts(
            wantSubType: AssetType.debtBorrow,
            wantDeposit: false,
            bookId: bookId,
            sourceAssets: sourceAssets,
            bindings: bindings,
          ).where((d) => d.id == _quickSelectedDebtId).firstOrNull;
        case _QuickDebtAction.collect:
          final list = _quickEligibleDebts(
            wantSubType: AssetType.debtLend,
            wantDeposit: false,
            bookId: bookId,
            sourceAssets: sourceAssets,
            bindings: bindings,
          );
          return list.where((d) => d.id == _quickSelectedDebtId).firstOrNull ??
              list.firstOrNull;
        case _QuickDebtAction.repay:
          final list = _quickEligibleDebts(
            wantSubType: AssetType.debtBorrow,
            wantDeposit: false,
            bookId: bookId,
            sourceAssets: sourceAssets,
            bindings: bindings,
          );
          return list.where((d) => d.id == _quickSelectedDebtId).firstOrNull ??
              list.firstOrNull;
      }
    }
    if (_isQuickDepositMode) {
      final list = _quickEligibleDebts(
        wantSubType: AssetType.debtLend,
        wantDeposit: true,
        bookId: bookId,
        sourceAssets: sourceAssets,
        bindings: bindings,
      );
      if (_quickDepositAction == _QuickDepositAction.payDeposit) {
        if (_quickSelectedDebtId == noRef) return null;
        return list.where((d) => d.id == _quickSelectedDebtId).firstOrNull;
      }
      return list.where((d) => d.id == _quickSelectedDebtId).firstOrNull ??
          list.firstOrNull;
    }
    return null;
  }

  bool get _isDesktopActive => mounted && DesktopAdaptive.isDesktop(context);

  bool get _isEmbeddedInDesktopDialog =>
      widget.embeddedInDesktopDialog ||
      (mounted && DesktopRecordDialogScope.isEmbedded(context));

  bool get _isCenteredModalPopup =>
      mounted &&
      (_isEmbeddedInDesktopDialog || isCenteredModalPopupRoute(context));

  bool get _isImperativeDialogRoute {
    if (!mounted) return false;
    final route = ModalRoute.of(context);
    return route is PopupRoute && route.settings is! Page;
  }

  bool get _isTopmostRoute =>
      mounted && (ModalRoute.of(context)?.isCurrent ?? true);

  bool get _canSubmitNow => !busy && !loading && (!editing || original != null);

  bool get _hasOsKeyboardFieldFocus =>
      _remarkFocus.hasFocus ||
      _feeFocus.hasFocus ||
      _quickTargetNameFocus.hasFocus;

  String? _quickDepositAutoPrefilledText;

  void _setAmountText(String text, {bool isQuickDepositAutoPrefill = false}) {
    _quickDepositAutoPrefilledText =
        isQuickDepositAutoPrefill && text.isNotEmpty ? text : null;
    amount.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  void _unfocusOsKeyboardFields() {
    if (_remarkFocus.hasFocus) _remarkFocus.unfocus();
    if (_feeFocus.hasFocus) _feeFocus.unfocus();
    if (_quickTargetNameFocus.hasFocus) _quickTargetNameFocus.unfocus();
  }

  void _ensureInitialDesktopFocusScheduled() {
    if (_didAutoFocusDesktopAmount || loading || busy || !_isDesktopActive) {
      return;
    }
    _didAutoFocusDesktopAmount = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || busy || loading || _hasOsKeyboardFieldFocus) return;
      if (!_amountFocus.hasFocus) {
        _amountFocus.requestFocus();
      }
    });
  }

  void _focusDesktopAmountIfIdle() {
    if (!_isDesktopActive ||
        !_isTopmostRoute ||
        busy ||
        loading ||
        _hasOsKeyboardFieldFocus) {
      return;
    }
    if (!_amountFocus.hasFocus) {
      _amountFocus.requestFocus();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_isTopmostRoute ||
          busy ||
          loading ||
          _hasOsKeyboardFieldFocus) {
        return;
      }
      if (!_amountFocus.hasFocus) {
        _amountFocus.requestFocus();
      }
    });
  }

  void _cleanupSessionStagedImages({required bool canReadProviders}) {
    if (_sessionStagedImageNames.isEmpty) return;
    final orphanCandidates = _sessionStagedImageNames.toList(growable: false);
    for (final name in orphanCandidates) {
      BillAttachmentService.unpinDraftAttachment(name);
    }
    _sessionStagedImageNames.clear();
    final cachedSvc = _cachedAttachmentService;
    if (cachedSvc != null) {
      unawaited(
        cachedSvc
            .deleteUnreferencedAttachmentFiles(orphanCandidates)
            .catchError((_) => 0),
      );
      return;
    }
    final cachedDb = _cachedDatabase;
    if (cachedDb != null) {
      final fallbackSvc = BillAttachmentService(
        cachedDb,
        attachmentsDirectoryProvider: _cachedAttachmentsDirOverride,
      );
      _cachedAttachmentService = fallbackSvc;
      unawaited(
        fallbackSvc
            .deleteUnreferencedAttachmentFiles(orphanCandidates)
            .catchError((_) => 0),
      );
      return;
    }
    if (canReadProviders && mounted) {
      final dirOverride = ref.read(attachmentDirectoryOverrideProvider);
      final svcFuture = ref.read(billAttachmentServiceProvider.future);
      final dbFuture = ref.read(databaseProvider.future);
      unawaited(() async {
        try {
          final svc = await svcFuture;
          await svc.deleteUnreferencedAttachmentFiles(orphanCandidates);
        } catch (_) {
          try {
            final db = await dbFuture;
            await BillAttachmentService(
              db,
              attachmentsDirectoryProvider: dirOverride,
            ).deleteUnreferencedAttachmentFiles(orphanCandidates);
          } catch (_) {}
        }
      }());
    }
  }

  void _closeEditor([String? result]) {
    if (result == null) {
      _cleanupSessionStagedImages(canReadProviders: true);
    }
    _unfocusOsKeyboardFields();
    if (_isImperativeDialogRoute) {
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop(result);
      }
      return;
    }
    final router = GoRouter.maybeOf(context);
    if (router != null) {
      if (context.canPop()) {
        context.pop(result);
      } else {
        context.go('/');
      }
    } else if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop(result);
    }
  }

  void _toggleDesktopKeypadPanel() {
    if (busy) return;
    setState(() {
      _desktopKeypadExpanded = !_desktopKeypadExpanded;
      if (_desktopKeypadExpanded) {
        _desktopRemarksExpanded = false;
      }
    });
    _focusDesktopAmountIfIdle();
  }

  void _toggleDesktopRemarksPanel() {
    if (busy) return;
    setState(() {
      _desktopRemarksExpanded = !_desktopRemarksExpanded;
      if (_desktopRemarksExpanded) {
        _desktopKeypadExpanded = false;
      }
    });
    if (!_desktopRemarksExpanded) {
      _focusDesktopAmountIfIdle();
    }
  }

  static bool _isEnterKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter;

  bool _isPrimarySubmitModifierPressed(HardwareKeyboard hw) {
    if (hw.isAltPressed) return false;
    if (DesktopAdaptive.isMacOS(context)) {
      return hw.isControlPressed || hw.isMetaPressed;
    }
    return hw.isControlPressed && !hw.isMetaPressed;
  }

  static String? _mapDesktopKeyToKeypadToken(
    KeyEvent event,
    HardwareKeyboard hw,
  ) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return null;
    }
    if (hw.isControlPressed || hw.isMetaPressed || hw.isAltPressed) {
      return null;
    }
    final key = event.logicalKey;
    final shift = hw.isShiftPressed;

    if (shift) {
      if (key == LogicalKeyboardKey.equal ||
          key == LogicalKeyboardKey.add ||
          key == LogicalKeyboardKey.numpadAdd ||
          event.character == '+') {
        return '+';
      }
      if (key == LogicalKeyboardKey.digit8 ||
          key == LogicalKeyboardKey.asterisk ||
          key == LogicalKeyboardKey.numpadMultiply ||
          event.character == '*') {
        return '×';
      }
      return null;
    }

    return switch (key) {
      LogicalKeyboardKey.digit0 || LogicalKeyboardKey.numpad0 => '0',
      LogicalKeyboardKey.digit1 || LogicalKeyboardKey.numpad1 => '1',
      LogicalKeyboardKey.digit2 || LogicalKeyboardKey.numpad2 => '2',
      LogicalKeyboardKey.digit3 || LogicalKeyboardKey.numpad3 => '3',
      LogicalKeyboardKey.digit4 || LogicalKeyboardKey.numpad4 => '4',
      LogicalKeyboardKey.digit5 || LogicalKeyboardKey.numpad5 => '5',
      LogicalKeyboardKey.digit6 || LogicalKeyboardKey.numpad6 => '6',
      LogicalKeyboardKey.digit7 || LogicalKeyboardKey.numpad7 => '7',
      LogicalKeyboardKey.digit8 || LogicalKeyboardKey.numpad8 => '8',
      LogicalKeyboardKey.digit9 || LogicalKeyboardKey.numpad9 => '9',
      LogicalKeyboardKey.period || LogicalKeyboardKey.numpadDecimal => '.',
      LogicalKeyboardKey.add || LogicalKeyboardKey.numpadAdd => '+',
      LogicalKeyboardKey.minus || LogicalKeyboardKey.numpadSubtract => '-',
      LogicalKeyboardKey.asterisk || LogicalKeyboardKey.numpadMultiply => '×',
      LogicalKeyboardKey.slash || LogicalKeyboardKey.numpadDivide => '/',
      LogicalKeyboardKey.backspace => '⌫',
      LogicalKeyboardKey.delete => event is KeyDownEvent ? 'CLEAR' : null,
      LogicalKeyboardKey.equal ||
      LogicalKeyboardKey.numpadEqual => event is KeyDownEvent ? '=' : null,
      _ => switch (event.character) {
        '+' => '+',
        '-' || '−' => '-',
        '*' => '×',
        '/' => '/',
        '.' => '.',
        '=' => event is KeyDownEvent ? '=' : null,
        _ => null,
      },
    };
  }

  void _cycleDesktopFieldFocus({required bool reverse}) {
    if (busy || loading) return;
    final showQuickTargetField =
        (_isQuickDebtMode &&
            (_quickDebtAction == _QuickDebtAction.lendOut ||
                _quickDebtAction == _QuickDebtAction.borrowIn) &&
            _resolveActiveQuickTargetDebt() == null) ||
        (_isQuickDepositMode &&
            _quickDepositAction == _QuickDepositAction.payDeposit &&
            _resolveActiveQuickTargetDebt() == null);
    final ring = <FocusNode>[
      _amountFocus,
      if (showQuickTargetField) _quickTargetNameFocus,
      if (type == RecordType.transfer) _feeFocus,
      _remarkFocus,
    ];
    final currentIdx = ring.indexWhere((n) => n.hasFocus);
    final int nextIdx;
    if (currentIdx < 0) {
      nextIdx = reverse ? ring.length - 1 : 0;
    } else if (reverse) {
      nextIdx = (currentIdx - 1 + ring.length) % ring.length;
    } else {
      nextIdx = (currentIdx + 1) % ring.length;
    }
    final target = ring[nextIdx];
    target.requestFocus();
    if (identical(target, _remarkFocus)) {
      remark.selection = TextSelection.collapsed(offset: remark.text.length);
    } else if (identical(target, _feeFocus)) {
      fee.selection = TextSelection.collapsed(offset: fee.text.length);
    } else if (identical(target, _quickTargetNameFocus)) {
      _quickTargetName.selection = TextSelection.collapsed(
        offset: _quickTargetName.text.length,
      );
    } else if (identical(target, _amountFocus)) {
      amount.selection = TextSelection.collapsed(offset: amount.text.length);
    }
  }

  void _triggerDesktopEnter() {
    if (!_canSubmitNow) return;
    if (hasOperator(amount.text)) {
      _evaluateInPlace();
      return;
    }
    unawaited(_save(stayAndReset: false));
  }

  void _triggerDesktopSaveAndAgain() {
    if (!_canSubmitNow) return;
    unawaited(_save(stayAndReset: true));
  }

  void _applyDesktopKeypadToken(String token) {
    if (busy || loading) return;
    if (token == '=') {
      _evaluateInPlace();
      return;
    }
    ScaffoldMessenger.maybeOf(context)?.clearSnackBars();
    _unfocusOsKeyboardFields();
    final nextValue = applyCustomKeypadValue(
      amount.value,
      token,
      allowMultiplyDivide: true,
    );
    setState(() {
      error = null;
      _savedAndResetBanner = false;
      if (_desktopRemarksExpanded) {
        _desktopRemarksExpanded = false;
      }
      _quickDepositAutoPrefilledText = null;
      amount.value = nextValue;
      if (_preservingLoadedConversion) {
        _preservingLoadedConversion = false;
        convertedEdited = false;
      }
      _autoConvert();
    });
    if (!_amountFocus.hasFocus) {
      _amountFocus.requestFocus();
    }
  }

  bool _isAnyTextFieldComposing() {
    for (final c in <TextEditingController>[
      remark,
      fee,
      _quickTargetName,
      discount,
      converted,
      amount,
    ]) {
      if (c.value.composing.isValid && !c.value.composing.isCollapsed) {
        return true;
      }
    }
    return false;
  }

  KeyEventResult _handleSharedDesktopShortcuts(
    KeyEvent event, {
    required bool isTextFieldComposing,
  }) {
    if (!_isTopmostRoute) {
      return KeyEventResult.ignored;
    }
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    final hw = HardwareKeyboard.instance;
    final key = event.logicalKey;

    if ((_isDesktopActive || _isCenteredModalPopup) &&
        key == LogicalKeyboardKey.escape &&
        !hw.isControlPressed &&
        !hw.isAltPressed &&
        !hw.isMetaPressed &&
        !hw.isShiftPressed) {
      if (isTextFieldComposing) return KeyEventResult.ignored;
      if (!busy) {
        _closeEditor();
      }
      return KeyEventResult.handled;
    }

    if (!_isDesktopActive) {
      return KeyEventResult.ignored;
    }

    if (key == LogicalKeyboardKey.tab &&
        !hw.isControlPressed &&
        !hw.isAltPressed &&
        !hw.isMetaPressed) {
      if (isTextFieldComposing) return KeyEventResult.ignored;
      _cycleDesktopFieldFocus(reverse: hw.isShiftPressed);
      return KeyEventResult.handled;
    }

    if (_isEnterKey(key) &&
        _isPrimarySubmitModifierPressed(hw) &&
        !hw.isShiftPressed) {
      if (isTextFieldComposing) return KeyEventResult.ignored;
      _triggerDesktopSaveAndAgain();
      return KeyEventResult.handled;
    }

    if (_isEnterKey(key) &&
        !hw.isControlPressed &&
        !hw.isMetaPressed &&
        !hw.isAltPressed &&
        !hw.isShiftPressed) {
      if (isTextFieldComposing) return KeyEventResult.ignored;
      _triggerDesktopEnter();
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  KeyEventResult _handleAmountFieldKeyEvent(FocusNode node, KeyEvent event) {
    if (!_isTopmostRoute) {
      return KeyEventResult.ignored;
    }
    final shared = _handleSharedDesktopShortcuts(
      event,
      isTextFieldComposing: false,
    );
    if (shared != KeyEventResult.ignored) {
      return shared;
    }
    if (!_isDesktopActive) {
      return KeyEventResult.ignored;
    }
    final token = _mapDesktopKeyToKeypadToken(event, HardwareKeyboard.instance);
    if (token != null) {
      _applyDesktopKeypadToken(token);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _handleAuxFieldKeyEvent(FocusNode node, KeyEvent event) {
    if (!_isTopmostRoute) {
      return KeyEventResult.ignored;
    }
    final activeCtrl = identical(node, _feeFocus)
        ? fee
        : (identical(node, _quickTargetNameFocus) ? _quickTargetName : remark);
    final composing =
        activeCtrl.value.composing.isValid &&
        !activeCtrl.value.composing.isCollapsed;
    return _handleSharedDesktopShortcuts(
      event,
      isTextFieldComposing: composing,
    );
  }

  KeyEventResult _handleDesktopScopeKeyEvent(FocusNode node, KeyEvent event) {
    if (!_isTopmostRoute) {
      return KeyEventResult.ignored;
    }
    if (!_isDesktopActive) {
      return _handleSharedDesktopShortcuts(
        event,
        isTextFieldComposing: _isAnyTextFieldComposing(),
      );
    }
    if (_hasOsKeyboardFieldFocus) {
      return KeyEventResult.ignored;
    }
    final shared = _handleSharedDesktopShortcuts(
      event,
      isTextFieldComposing: false,
    );
    if (shared != KeyEventResult.ignored) {
      return shared;
    }
    final token = _mapDesktopKeyToKeypadToken(event, HardwareKeyboard.instance);
    if (token != null) {
      _applyDesktopKeypadToken(token);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _activateCustomKeypad() {
    if (busy) return;
    _imeWasVisible = false;
    _unfocusOsKeyboardFields();
    if (_isDesktopActive) {
      if (_desktopRemarksExpanded) {
        setState(() => _desktopRemarksExpanded = false);
      }
      if (!_amountFocus.hasFocus) {
        _amountFocus.requestFocus();
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !busy && !_hasOsKeyboardFieldFocus) {
          if (!_amountFocus.hasFocus) {
            _amountFocus.requestFocus();
          }
        }
      });
      return;
    }
    unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
    if (_panelMode != _BottomPanelMode.customKeypad) {
      setState(() => _panelMode = _BottomPanelMode.customKeypad);
    }
    if (!_amountFocus.hasFocus) {
      _amountFocus.requestFocus();
    }
  }

  void _toggleFrequentRemarksPanel() {
    if (busy) return;
    if (_isDesktopActive) {
      _toggleDesktopRemarksPanel();
      return;
    }
    if (_panelMode == _BottomPanelMode.frequentRemarks) {
      _activateCustomKeypad();
      return;
    }
    _imeWasVisible = false;
    setState(() => _panelMode = _BottomPanelMode.frequentRemarks);
    _unfocusOsKeyboardFields();
    if (_amountFocus.hasFocus) _amountFocus.unfocus();
    unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
  }

  @override
  void didChangeMetrics() {
    if (!mounted) return;
    final view = View.maybeOf(context);
    if (view == null) return;
    final imeBottom = view.viewInsets.bottom / view.devicePixelRatio;
    if (_hasOsKeyboardFieldFocus && imeBottom > 40) {
      _imeWasVisible = true;
    } else if (_imeWasVisible && imeBottom <= 0) {
      // Android System Back gesture or IME '⌄' hide key closed the soft keyboard
      // without firing onSubmitted/unfocus: restore custom keypad automatically.
      _imeWasVisible = false;
      _activateCustomKeypad();
    }
  }

  /// Direct one-shot lookup of the active book id on [db] (`ti_preference`
  /// `'current_book_id'` -> fallback first `account_book` row -> `1`), avoiding
  /// cold-start `StreamProvider.future` waits.
  Future<int> _readCurrentBookId(AppDatabase db) async {
    final pref = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(prefKeyCurrentBookId))).getSingleOrNull();
    final parsed = int.tryParse(pref?.value ?? '');
    if (parsed != null && parsed > 0) {
      final exists = await (db.select(
        db.accountBooks,
      )..where((t) => t.id.equals(parsed))).getSingleOrNull();
      if (exists != null) return parsed;
    }
    final firstBook =
        await (db.select(db.accountBooks)
              ..orderBy([
                (t) => OrderingTerm.asc(t.sort),
                (t) => OrderingTerm.asc(t.id),
              ])
              ..limit(1))
            .getSingleOrNull();
    return firstBook?.id ?? 1;
  }

  static int? _categoryTypeForRecordType(int targetType) {
    if (targetType == RecordType.transfer ||
        targetType == kQuickEditorTypeDebt ||
        targetType == kQuickEditorTypeDeposit) {
      return null;
    }
    return (targetType == RecordType.income ||
            targetType == RecordType.advanceIncome)
        ? RecordType.income
        : RecordType.expense;
  }

  static RecordCategory? _firstTopCategoryForType(
    int targetType,
    List<RecordCategory> cats,
  ) {
    final wantCatType = _categoryTypeForRecordType(targetType);
    if (wantCatType == null) return null;
    for (final c in cats) {
      if (c.type == wantCatType &&
          !c.isHide &&
          (c.parentCatId == noRef || c.parentCatId == -1)) {
        return c;
      }
    }
    return null;
  }

  Future<DiyToolbarConfig> _resolveLatestDiyConfig(AppDatabase db) async {
    final row = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(prefKeyRecordDiyToolbar))).getSingleOrNull();
    if (row != null) {
      return DiyToolbarConfig.decode(row.value);
    }
    final fromProvider = mounted
        ? ref.read(diyToolbarConfigProvider).value
        : null;
    return fromProvider ?? DiyToolbarConfig.defaults();
  }

  Future<int> _resolveDefaultRecordType(AppDatabase db) async {
    final row = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(appSettingsPreferenceKey))).getSingleOrNull();
    if (row != null) {
      try {
        return AppSettings.parse(row.value).defaultRecordType;
      } on Failure {
        // Fall back to provider or expense default.
      }
    }
    final fromProvider = mounted
        ? ref.read(appSettingsProvider).value?.defaultRecordType
        : null;
    if (fromProvider != null &&
        allowedDefaultRecordTypes.contains(fromProvider)) {
      return fromProvider;
    }
    return RecordType.expense;
  }

  void _persistDateTimePickerStyles({
    required RecordDatePickerStyle datePickerStyle,
    required RecordTimePickerStyle timePickerStyle,
  }) {
    if (!mounted) return;
    final providerSnapshot = ref.read(diyToolbarConfigProvider).value;
    final serviceFuture = ref.read(billAttachmentServiceProvider.future);
    final seq = _diyStyleSeq++;
    _inFlightStyleSaves++;
    _diyStyleSaveChain = _diyStyleSaveChain.then((_) async {
      try {
        final service = await serviceFuture;
        DiyToolbarConfig base;
        try {
          base = await service.getDiyToolbarConfig();
        } catch (_) {
          base = providerSnapshot ?? DiyToolbarConfig.defaults();
        }
        final updated = base.copyWithStyles(
          datePickerStyle: datePickerStyle,
          timePickerStyle: timePickerStyle,
        );
        await service.saveDiyToolbarConfig(
          commandId: diyStyleIds.forPayload([
            'editor-dt-style',
            seq,
            updated.toJson(),
          ]),
          config: updated,
        );
      } catch (_) {
        // Non-blocking date/time picker style preference persistence.
      } finally {
        _inFlightStyleSaves--;
      }
    });
  }

  static Map<int, Set<int>> _buildAssetBookBindings(Iterable<AssetBook> links) {
    final bound = <int, Set<int>>{};
    for (final l in links) {
      bound.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    return bound;
  }

  static bool _isAssetVisibleInBook(
    int candidateId,
    int? bookId,
    Map<int, Set<int>> assetBookBindings,
  ) {
    final bound = assetBookBindings[candidateId];
    if (bound == null || bound.isEmpty) return true;
    return bookId != null && bound.contains(bookId);
  }

  static bool _isSelectableBookAsset(
    int candidateId, {
    required int? bookId,
    required Iterable<Asset> assets,
    required Map<int, Set<int>> assetBookBindings,
  }) {
    if (candidateId == noRef || candidateId <= 0) return false;
    final asset = assets.where((a) => a.id == candidateId).firstOrNull;
    if (asset == null) return false;
    if (asset.status != AssetStatus.active || asset.type == AssetType.debt) {
      return false;
    }
    return _isAssetVisibleInBook(asset.id, bookId, assetBookBindings);
  }

  static int _computeEffectiveDefaultAccountId({
    required DiyToolbarConfig config,
    required int? bookId,
    required Iterable<Asset> assets,
    required Map<int, Set<int>> assetBookBindings,
  }) {
    if (bookId == null) return noRef;
    return resolveEffectiveDefaultAccountId(
      config: config,
      bookId: bookId,
      assets: assets.map((a) => (id: a.id, type: a.type, status: a.status)),
      assetBookBindings: assetBookBindings,
    );
  }

  Map<int, List<int>> _categoryRecentAccountIdsForBook(int? bookId) {
    if (bookId == null || _categoryHistoryBookId != bookId) {
      return const <int, List<int>>{};
    }
    return _categoryRecentAccountIds;
  }

  int _computeCategoryLinkedAccountId({
    required DiyToolbarConfig config,
    required int? catId,
    required int? bookId,
    required Iterable<Asset> assets,
    required Map<int, Set<int>> assetBookBindings,
  }) {
    if (bookId == null || catId == null) return noRef;
    return resolveCategoryLinkedAccountId(
      config: config,
      categoryId: catId,
      bookId: bookId,
      categoryRecentAccountIds: _categoryRecentAccountIdsForBook(bookId),
      assets: assets.map((a) => (id: a.id, type: a.type, status: a.status)),
      assetBookBindings: assetBookBindings,
    );
  }

  Future<Map<int, List<int>>> _loadCategoryAccountHistory(
    AppDatabase db,
    int bookId, {
    required DiyToolbarConfig diyConfig,
  }) async {
    final seq = ++_categoryHistoryLoadSeq;
    if (editing ||
        !diyConfig.isEnabled(DiyToolbarAction.autoLinkCategoryAccount)) {
      _categoryHistoryBookId = null;
      _categoryRecentAccountIds = const <int, List<int>>{};
      return const <int, List<int>>{};
    }
    final map = await LedgerQueries(db).getCategoryRecentAccountIds(bookId);
    if (mounted && seq == _categoryHistoryLoadSeq) {
      _categoryHistoryBookId = bookId;
      _categoryRecentAccountIds = map;
    }
    return map;
  }

  Future<void> _refreshCategoryAccountHistoryAsync(
    int bookId, {
    required bool applyIfCategorySelected,
  }) async {
    if (editing) return;
    final seq = ++_categoryHistoryLoadSeq;
    try {
      final AppDatabase db =
          _cachedDatabase ?? await ref.read(databaseProvider.future);
      _cachedDatabase = db;
      final map = await LedgerQueries(db).getCategoryRecentAccountIds(bookId);
      if (!mounted || editing || seq != _categoryHistoryLoadSeq) return;
      final activeBookId =
          (_copiedSourceBookId != null && !_bookSwitchedInSession)
          ? _copiedSourceBookId
          : (ref.read(currentBookIdProvider).value ?? _resolvedBookId);
      if (activeBookId != bookId) return;
      _categoryHistoryBookId = bookId;
      _categoryRecentAccountIds = map;
      if (!applyIfCategorySelected) return;
      final latestConfig =
          ref.read(diyToolbarConfigProvider).value ??
          DiyToolbarConfig.defaults();
      if (!latestConfig.isEnabled(DiyToolbarAction.autoLinkCategoryAccount)) {
        return;
      }
      if (_userTouchedAsset || _isNonCategoryMode || categoryId == null) return;
      final latestAssets = ref.read(assetsProvider).value ?? _initialAssets;
      final latestAssetBooks =
          ref.read(assetBooksProvider).value ?? _initialAssetBooks;
      final bindings = _buildAssetBookBindings(latestAssetBooks);
      final effectiveDefaultId = _computeEffectiveDefaultAccountId(
        config: latestConfig,
        bookId: bookId,
        assets: latestAssets,
        assetBookBindings: bindings,
      );
      final linkedId = _computeCategoryLinkedAccountId(
        config: latestConfig,
        catId: categoryId,
        bookId: bookId,
        assets: latestAssets,
        assetBookBindings: bindings,
      );
      final desired = linkedId != noRef ? linkedId : effectiveDefaultId;
      final nextAutoLinked = linkedId != noRef;
      if (assetId != desired || _assetAutoLinked != nextAutoLinked) {
        setState(() {
          _applyAutoAccountSelection(desired, autoLinked: nextAutoLinked);
        });
      }
    } catch (_) {
      // Non-blocking background category-history sync.
    }
  }

  void _applyAutoAccountSelection(int nextAssetId, {required bool autoLinked}) {
    final prevAssetId = assetId;
    final prevAc = _currencyOf(prevAssetId);
    final nextAc = _currencyOf(nextAssetId);
    if (prevAssetId != nextAssetId &&
        (_preservingLoadedConversion || prevAc != nextAc)) {
      _preservingLoadedConversion = false;
      convertedEdited = false;
    }
    assetId = nextAssetId;
    _assetAutoLinked = autoLinked;
    _autoConvert();
  }

  /// Syncs [assetId] when [catId] is selected in create mode
  /// (`docs/modules/record-entry.md` R1).
  void _syncAssetForCategory(
    int? catId, {
    required int? bookId,
    required DiyToolbarConfig diyConfig,
    required Iterable<Asset> assets,
    required Map<int, Set<int>> assetBookBindings,
    int? effectiveDefaultAccountId,
  }) {
    if (editing || _userTouchedAsset || _isNonCategoryMode) return;
    final fallbackDefault =
        effectiveDefaultAccountId ??
        _computeEffectiveDefaultAccountId(
          config: diyConfig,
          bookId: bookId,
          assets: assets,
          assetBookBindings: assetBookBindings,
        );
    if (!diyConfig.isEnabled(DiyToolbarAction.autoLinkCategoryAccount)) {
      if (_assetAutoLinked) {
        _applyAutoAccountSelection(fallbackDefault, autoLinked: false);
      }
      return;
    }
    final linkedId = _computeCategoryLinkedAccountId(
      config: diyConfig,
      catId: catId,
      bookId: bookId,
      assets: assets,
      assetBookBindings: assetBookBindings,
    );
    if (linkedId != noRef) {
      _applyAutoAccountSelection(linkedId, autoLinked: true);
    } else if (_assetAutoLinked || assetId == noRef) {
      _applyAutoAccountSelection(fallbackDefault, autoLinked: false);
    } else if (diyConfig.autoSelectDefaultAccount &&
        assetId != fallbackDefault) {
      _applyAutoAccountSelection(fallbackDefault, autoLinked: false);
    }
  }

  ({
    int assetId,
    int fromAssetId,
    int toAssetId,
    bool assetAutoLinked,
    bool changed,
  })
  _computeReconciledCreateModeAccounts({
    required int? bookId,
    required Iterable<Asset> latestAssets,
    required Map<int, Set<int>> latestBindings,
    required DiyToolbarConfig latestConfig,
    int? previousEffectiveDefaultId,
    bool? previousAutoLinkEnabled,
    bool allowCategoryAutoLinkWhenCurrentEligible = true,
  }) {
    bool isEligible(int id) => _isSelectableBookAsset(
      id,
      bookId: bookId,
      assets: latestAssets,
      assetBookBindings: latestBindings,
    );

    final effectiveDefaultId = _computeEffectiveDefaultAccountId(
      config: latestConfig,
      bookId: bookId,
      assets: latestAssets,
      assetBookBindings: latestBindings,
    );

    var nextAssetId = assetId;
    var nextFromAssetId = fromAssetId;
    var nextToAssetId = toAssetId;
    var nextAssetAutoLinked = _assetAutoLinked;

    if (nextToAssetId != noRef && !isEligible(nextToAssetId)) {
      nextToAssetId = noRef;
    }

    if (nextFromAssetId != noRef && !isEligible(nextFromAssetId)) {
      nextFromAssetId =
          (!_userTouchedAsset &&
              effectiveDefaultId != noRef &&
              effectiveDefaultId != nextToAssetId)
          ? effectiveDefaultId
          : noRef;
    } else if (!_userTouchedAsset && type == RecordType.transfer) {
      final shouldApplyDefault =
          nextFromAssetId == noRef ||
          (previousEffectiveDefaultId != null &&
              previousEffectiveDefaultId != noRef &&
              nextFromAssetId == previousEffectiveDefaultId);
      if (shouldApplyDefault) {
        nextFromAssetId =
            (effectiveDefaultId != noRef && effectiveDefaultId != nextToAssetId)
            ? effectiveDefaultId
            : noRef;
      }
    }
    if (nextFromAssetId != noRef && nextFromAssetId == nextToAssetId) {
      nextFromAssetId = noRef;
    }

    final canAutoLinkCategory =
        !_isNonCategoryMode &&
        categoryId != null &&
        latestConfig.isEnabled(DiyToolbarAction.autoLinkCategoryAccount);
    final categoryLinkedId = canAutoLinkCategory
        ? _computeCategoryLinkedAccountId(
            config: latestConfig,
            catId: categoryId,
            bookId: bookId,
            assets: latestAssets,
            assetBookBindings: latestBindings,
          )
        : noRef;
    final desiredAutoAssetId = categoryLinkedId != noRef
        ? categoryLinkedId
        : effectiveDefaultId;

    if (nextAssetId != noRef && !isEligible(nextAssetId)) {
      if (!_userTouchedAsset) {
        nextAssetId = desiredAutoAssetId;
        nextAssetAutoLinked =
            desiredAutoAssetId != noRef &&
            desiredAutoAssetId == categoryLinkedId;
      } else {
        nextAssetId = noRef;
        nextAssetAutoLinked = false;
      }
    } else if (!_userTouchedAsset && type != RecordType.transfer) {
      final toggledAutoLinkOn =
          previousAutoLinkEnabled == false &&
          latestConfig.isEnabled(DiyToolbarAction.autoLinkCategoryAccount);
      final shouldReapplyAuto =
          nextAssetId == noRef ||
          _assetAutoLinked ||
          (previousEffectiveDefaultId != null &&
              previousEffectiveDefaultId != noRef &&
              nextAssetId == previousEffectiveDefaultId) ||
          (allowCategoryAutoLinkWhenCurrentEligible &&
              categoryLinkedId != noRef &&
              (toggledAutoLinkOn ||
                  (previousEffectiveDefaultId == null &&
                      nextAssetId == effectiveDefaultId)));
      if (shouldReapplyAuto) {
        if (allowCategoryAutoLinkWhenCurrentEligible) {
          nextAssetId = desiredAutoAssetId;
          nextAssetAutoLinked =
              desiredAutoAssetId != noRef &&
              desiredAutoAssetId == categoryLinkedId;
        } else if (nextAssetId == noRef && effectiveDefaultId != noRef) {
          nextAssetId = effectiveDefaultId;
          nextAssetAutoLinked = false;
        }
      }
    }

    final changed =
        nextAssetId != assetId ||
        nextFromAssetId != fromAssetId ||
        nextToAssetId != toAssetId;
    return (
      assetId: nextAssetId,
      fromAssetId: nextFromAssetId,
      toAssetId: nextToAssetId,
      assetAutoLinked: nextAssetAutoLinked,
      changed: changed,
    );
  }

  Future<void> _refreshAndReconcileAccountsFromDb() async {
    if (!mounted || editing) return;
    try {
      final db = await ref.read(databaseProvider.future);
      final latestAssets = await LedgerQueries(db).getAssets();
      final latestAssetBooks = await db.select(db.assetBooks).get();
      final latestBookId =
          (_copiedSourceBookId != null && !_bookSwitchedInSession)
          ? _copiedSourceBookId!
          : await _readCurrentBookId(db);
      final latestConfig = await _resolveLatestDiyConfig(db);
      if (!mounted || editing) return;
      _resolvedBookId = latestBookId;
      _initialAssets = latestAssets;
      _initialAssetBooks = latestAssetBooks;
      final reconciled = _computeReconciledCreateModeAccounts(
        bookId: latestBookId,
        latestAssets: latestAssets,
        latestBindings: _buildAssetBookBindings(latestAssetBooks),
        latestConfig: latestConfig,
      );
      if (reconciled.changed) {
        setState(() {
          final prevAc = _currencyOf(assetId);
          final nextAc = _currencyOf(reconciled.assetId);
          assetId = reconciled.assetId;
          fromAssetId = reconciled.fromAssetId;
          toAssetId = reconciled.toAssetId;
          _assetAutoLinked = reconciled.assetAutoLinked;
          if (_preservingLoadedConversion || prevAc != nextAc) {
            _preservingLoadedConversion = false;
            convertedEdited = false;
          }
          _autoConvert();
        });
      } else {
        setState(() {
          _assetAutoLinked = reconciled.assetAutoLinked;
          _autoConvert();
        });
      }
    } catch (_) {
      // Non-blocking post-navigation catalog sync.
    }
  }

  String _currencyOf(int id) {
    if (id == noRef) return baseCurrency;
    final assets = ref.read(assetsProvider).value ?? _initialAssets;
    final a = assets.where((x) => x.id == id).firstOrNull;
    return normalizeCurrency(a?.currency) ?? baseCurrency;
  }

  String _symbolForCurrency(String code, List<Currency> currencies) {
    final norm = normalizeCurrency(code) ?? baseCurrency;
    final fromDb = currencies.where((c) => c.code == norm).firstOrNull;
    if (fromDb != null && fromDb.symbol.trim().isNotEmpty) {
      return fromDb.symbol.trim();
    }
    return defaultCurrencySymbol(norm);
  }

  /// (entered currency, booked currency) for the current form.
  (String, String) _currencies() {
    if (type == RecordType.transfer) {
      return (_currencyOf(fromAssetId), _currencyOf(toAssetId));
    }
    if (_isQuickDebtOrDepositMode) {
      final targetDebt = _resolveActiveQuickTargetDebt();
      if (targetDebt != null) {
        final debtCurr = normalizeCurrency(targetDebt.currency) ?? baseCurrency;
        final ac = assetId == noRef ? debtCurr : _currencyOf(assetId);
        return (debtCurr, ac);
      }
      final ac = _currencyOf(assetId);
      final sc = sourceCurrency ?? ac;
      return (sc, assetId == noRef ? sc : ac);
    }
    final ac = _currencyOf(assetId);
    return (sourceCurrency ?? ac, ac);
  }

  BigInt _currentDiscountMinor() {
    if (type != RecordType.expense &&
        type != RecordType.income &&
        type != RecordType.transfer &&
        !_isQuickDebtRepay) {
      return BigInt.zero;
    }
    final raw = discount.text.trim();
    if (raw.isEmpty) return BigInt.zero;
    try {
      final parsed = parseAmount(raw);
      return parsed.storageMinor > BigInt.zero
          ? parsed.storageMinor
          : BigInt.zero;
    } on Failure {
      return BigInt.zero;
    }
  }

  BigInt _netSourceMinorFromGross(BigInt grossMinor) {
    final disc = _currentDiscountMinor();
    if (disc <= BigInt.zero) return grossMinor;
    return grossMinor > disc ? grossMinor - disc : BigInt.zero;
  }

  /// Fills [converted] from manual rates using exact calculator evaluation
  /// (after subtracting discount for expense/income; transfer converts gross
  /// transfer-out amount) unless the user edited [converted] manually.
  void _autoConvert() {
    if (convertedEdited) return;
    final (sc, ac) = _currencies();
    if (sc == ac) {
      converted.text = '';
      return;
    }
    final rates = ref.read(rateTableProvider).value;
    final text = amount.text.trim();
    if (rates == null || text.isEmpty) {
      converted.text = '';
      return;
    }
    try {
      final grossMinor = evaluateKeypadExpression(text).clampedMinor;
      final netMinor =
          (type == RecordType.transfer || _isQuickDebtOrDepositMode)
          ? grossMinor
          : _netSourceMinorFromGross(grossMinor);
      converted.text = formatMinor(rates.convert(netMinor, sc, ac));
    } on Failure {
      converted.text = '';
    }
  }

  String _previewConvertedAmount(String sc, String ac) {
    final explicit = converted.text.trim();
    if (explicit.isNotEmpty) {
      try {
        return parseAmount(explicit).decimal;
      } on Failure {
        return explicit;
      }
    }
    final rates = ref.read(rateTableProvider).value;
    final text = amount.text.trim();
    if (rates == null || text.isEmpty) return '0.00';
    try {
      final grossMinor = evaluateKeypadExpression(text).clampedMinor;
      final netMinor =
          (type == RecordType.transfer || _isQuickDebtOrDepositMode)
          ? grossMinor
          : _netSourceMinorFromGross(grossMinor);
      return formatMinor(rates.convert(netMinor, sc, ac));
    } on Failure {
      return '0.00';
    }
  }

  void _syncExcludeBudgetForCategory(int? catId, List<RecordCategory> cats) {
    if (_userTouchedExcludeBudget || _isNonCategoryMode) return;
    if (catId == null) return;
    final cat = cats.where((c) => c.id == catId).firstOrNull;
    if (cat == null) return;
    final parent = (cat.parentCatId != noRef && cat.parentCatId != -1)
        ? cats.where((c) => c.id == cat.parentCatId).firstOrNull
        : null;
    excludeBudget = categoryDefaultsExcludeBudget(cat, parent: parent);
  }

  void _handleImagesChanged(List<String> next) {
    final prevSet = imageNames.toSet();
    final nextSet = next.toSet();
    Set<String> originalImages = const <String>{};
    if (original != null) {
      try {
        originalImages = parseRecordImages(original!.images).toSet();
      } on Failure {
        originalImages = const <String>{};
      }
    }
    for (final added in nextSet.difference(prevSet)) {
      if (!originalImages.contains(added)) {
        if (_sessionStagedImageNames.add(added)) {
          BillAttachmentService.pinDraftAttachment(added);
        }
      }
    }
    final removedStaged = <String>[];
    for (final removed in prevSet.difference(nextSet)) {
      if (_sessionStagedImageNames.remove(removed)) {
        BillAttachmentService.unpinDraftAttachment(removed);
        removedStaged.add(removed);
      }
    }
    _cachedDatabase ??= ref.read(databaseProvider).value;
    _cachedAttachmentsDirOverride = ref.read(
      attachmentDirectoryOverrideProvider,
    );
    _cachedAttachmentService ??= ref.read(billAttachmentServiceProvider).value;
    setState(() => imageNames = next);
    if (removedStaged.isNotEmpty) {
      final dirOverride = _cachedAttachmentsDirOverride;
      unawaited(() async {
        try {
          final BillAttachmentService svc =
              _cachedAttachmentService ??
              await ref.read(billAttachmentServiceProvider.future);
          _cachedAttachmentService = svc;
          await svc.deleteUnreferencedAttachmentFiles(removedStaged);
          if (mounted) ref.invalidate(orphanAttachmentScanProvider);
        } catch (_) {
          try {
            final AppDatabase db =
                _cachedDatabase ?? await ref.read(databaseProvider.future);
            await BillAttachmentService(
              db,
              attachmentsDirectoryProvider: dirOverride,
            ).deleteUnreferencedAttachmentFiles(removedStaged);
          } catch (_) {}
        }
      }());
    } else if (_cachedAttachmentService == null) {
      unawaited(
        ref
            .read(billAttachmentServiceProvider.future)
            .then((svc) {
              _cachedAttachmentService = svc;
            })
            .catchError((_) {}),
      );
    }
  }

  void _applyTemplatePrefill(
    TemplatePrefill prefill, {
    RecordCategory? fallbackFirstCategory,
    bool? autoSelectFirstOverride,
    DiyToolbarConfig? diyConfigOverride,
  }) {
    final effectiveConfig =
        diyConfigOverride ??
        ref.read(diyToolbarConfigProvider).value ??
        DiyToolbarConfig.defaults();
    final currentBookId = editing
        ? (original?.accountBookId ?? _resolvedBookId)
        : ((_copiedSourceBookId != null && !_bookSwitchedInSession)
              ? _copiedSourceBookId
              : (ref.read(currentBookIdProvider).value ??
                    _resolvedBookId ??
                    (prefill.bookExists ? prefill.bookId : null)));
    RecordCategory? resolvedFallback = fallbackFirstCategory;
    if (prefill.categoryId == null && prefill.type != RecordType.transfer) {
      final autoSelectEnabled =
          autoSelectFirstOverride ??
          effectiveConfig.isEnabled(DiyToolbarAction.autoSelectFirstCategory);
      if (autoSelectEnabled && resolvedFallback == null) {
        final currentCats = currentBookId == null
            ? const <RecordCategory>[]
            : (ref.read(categoriesProvider(currentBookId)).value ??
                  (currentBookId == _initialCategoriesBookId
                      ? _initialCategories
                      : const <RecordCategory>[]));
        resolvedFallback = _firstTopCategoryForType(prefill.type, currentCats);
      }
    }

    final currentAssets = ref.read(assetsProvider).value ?? _initialAssets;
    final currentAssetBooks =
        ref.read(assetBooksProvider).value ?? _initialAssetBooks;
    final bindings = _buildAssetBookBindings(currentAssetBooks);
    final effectiveDefaultId = editing
        ? noRef
        : _computeEffectiveDefaultAccountId(
            config: effectiveConfig,
            bookId: currentBookId,
            assets: currentAssets,
            assetBookBindings: bindings,
          );

    int nextAssetId = noRef;
    int nextFromAssetId = noRef;
    int nextToAssetId = noRef;
    bool nextUserTouchedAsset = false;
    bool nextAssetAutoLinked = false;

    if (prefill.type == RecordType.transfer) {
      final validFrom = _isSelectableBookAsset(
        prefill.fromAssetId,
        bookId: currentBookId,
        assets: currentAssets,
        assetBookBindings: bindings,
      );
      final validTo = _isSelectableBookAsset(
        prefill.toAssetId,
        bookId: currentBookId,
        assets: currentAssets,
        assetBookBindings: bindings,
      );
      nextToAssetId = validTo ? prefill.toAssetId : noRef;
      if (validFrom && prefill.fromAssetId != nextToAssetId) {
        nextFromAssetId = prefill.fromAssetId;
        nextUserTouchedAsset = true;
      } else {
        nextFromAssetId =
            (effectiveDefaultId != noRef && effectiveDefaultId != nextToAssetId)
            ? effectiveDefaultId
            : noRef;
        nextUserTouchedAsset = validTo;
      }
    } else {
      final validAsset = _isSelectableBookAsset(
        prefill.assetId,
        bookId: currentBookId,
        assets: currentAssets,
        assetBookBindings: bindings,
      );
      if (validAsset) {
        nextAssetId = prefill.assetId;
        nextUserTouchedAsset = true;
      } else {
        final targetCatId = prefill.categoryId ?? resolvedFallback?.id;
        final linkedId = editing
            ? noRef
            : _computeCategoryLinkedAccountId(
                config: effectiveConfig,
                catId: targetCatId,
                bookId: currentBookId,
                assets: currentAssets,
                assetBookBindings: bindings,
              );
        nextAssetId = linkedId != noRef ? linkedId : effectiveDefaultId;
        nextAssetAutoLinked = linkedId != noRef;
        nextUserTouchedAsset = false;
      }
    }

    setState(() {
      type = prefill.type;
      _userTouchedType = true;
      if (prefill.type == RecordType.transfer) {
        categoryId = null;
        parentCatId = null;
        _userTouchedCategory = false;
      } else if (prefill.categoryId != null) {
        categoryId = prefill.categoryId;
        parentCatId = prefill.parentCategoryId;
        _userTouchedCategory = true;
      } else {
        categoryId = resolvedFallback?.id;
        parentCatId = resolvedFallback?.id;
        _userTouchedCategory = false;
      }
      _remarksShowAllScope = false;
      assetId = nextAssetId;
      fromAssetId = nextFromAssetId;
      toAssetId = nextToAssetId;
      _userTouchedAsset = nextUserTouchedAsset;
      _assetAutoLinked = nextAssetAutoLinked;
      _setAmountText(prefill.amountText);
      discount.clear();
      fee.text = prefill.feeText;
      feeFromTarget = prefill.feeFromTarget;
      remark.text = prefill.remark;
      excludeBudget = prefill.excludeBudget;
      _userTouchedExcludeBudget = prefill.excludeBudget;
      excludeExIn = prefill.excludeExIn;
      selectedTagIds = prefill.tagIds.toSet();
      sourceCurrency = prefill.type == RecordType.transfer
          ? null
          : prefill.sourceCurrency;
      if (_panelMode == _BottomPanelMode.frequentRemarks &&
          prefill.type == RecordType.transfer) {
        _panelMode = _BottomPanelMode.customKeypad;
      }
      _preservingLoadedConversion = false;
      convertedEdited = false;
      _autoConvert();
    });
  }

  Future<void> _openSmartQuickPrefill() async {
    if (busy || editing) return;
    _unfocusOsKeyboardFields();
    final prefill = await showSmartQuickPrefillDialogOrSheet(context);
    if (!mounted) return;
    if (prefill == null) {
      _focusDesktopAmountIfIdle();
      return;
    }
    _applySmartQuickPrefill(prefill);
    _activateCustomKeypad();
  }

  void _applySmartQuickPrefill(SmartQuickPrefillResult prefill) {
    final effectiveConfig =
        ref.read(diyToolbarConfigProvider).value ?? DiyToolbarConfig.defaults();
    final currentBookId = editing
        ? (original?.accountBookId ?? _resolvedBookId)
        : (_copiedSourceBookId != null && !_bookSwitchedInSession
              ? _copiedSourceBookId
              : (ref.read(currentBookIdProvider).value ?? _resolvedBookId));
    final currentCats = currentBookId == null
        ? const <RecordCategory>[]
        : (ref.read(categoriesProvider(currentBookId)).value ??
              (currentBookId == _initialCategoriesBookId
                  ? _initialCategories
                  : const <RecordCategory>[]));
    final currentAssets = ref.read(assetsProvider).value ?? _initialAssets;
    final currentAssetBooks =
        ref.read(assetBooksProvider).value ?? _initialAssetBooks;
    final bindings = _buildAssetBookBindings(currentAssetBooks);
    final effectiveDefaultId = _computeEffectiveDefaultAccountId(
      config: effectiveConfig,
      bookId: currentBookId,
      assets: currentAssets,
      assetBookBindings: bindings,
    );

    int? nextCategoryId;
    int? nextParentCatId;
    var nextUserTouchedCategory = false;
    if (prefill.type != RecordType.transfer) {
      final matchedCat = prefill.categoryId == null
          ? null
          : currentCats.where((c) => c.id == prefill.categoryId).firstOrNull;
      if (matchedCat != null) {
        nextCategoryId = matchedCat.id;
        nextParentCatId =
            (matchedCat.parentCatId != noRef && matchedCat.parentCatId != -1)
            ? matchedCat.parentCatId
            : matchedCat.id;
        nextUserTouchedCategory = true;
      } else {
        final fallback = _firstTopCategoryForType(prefill.type, currentCats);
        nextCategoryId = fallback?.id;
        nextParentCatId = fallback?.id;
      }
    }

    var nextAssetId = noRef;
    var nextFromAssetId = noRef;
    var nextToAssetId = noRef;
    var nextUserTouchedAsset = false;
    var nextAssetAutoLinked = false;

    if (prefill.type == RecordType.transfer) {
      final fromCandidate = prefill.assetId ?? noRef;
      final toCandidate = prefill.toAssetId ?? noRef;
      final validFrom = _isSelectableBookAsset(
        fromCandidate,
        bookId: currentBookId,
        assets: currentAssets,
        assetBookBindings: bindings,
      );
      final validTo = _isSelectableBookAsset(
        toCandidate,
        bookId: currentBookId,
        assets: currentAssets,
        assetBookBindings: bindings,
      );
      nextToAssetId = validTo ? toCandidate : noRef;
      if (validFrom && fromCandidate != nextToAssetId) {
        nextFromAssetId = fromCandidate;
        nextUserTouchedAsset = true;
      } else {
        nextFromAssetId =
            (effectiveDefaultId != noRef && effectiveDefaultId != nextToAssetId)
            ? effectiveDefaultId
            : noRef;
        nextUserTouchedAsset = validTo;
      }
    } else {
      final candidate = prefill.assetId ?? noRef;
      final validAsset = _isSelectableBookAsset(
        candidate,
        bookId: currentBookId,
        assets: currentAssets,
        assetBookBindings: bindings,
      );
      if (validAsset) {
        nextAssetId = candidate;
        nextUserTouchedAsset = true;
      } else {
        final linkedId = _computeCategoryLinkedAccountId(
          config: effectiveConfig,
          catId: nextCategoryId,
          bookId: currentBookId,
          assets: currentAssets,
          assetBookBindings: bindings,
        );
        nextAssetId = linkedId != noRef ? linkedId : effectiveDefaultId;
        nextAssetAutoLinked = linkedId != noRef;
        nextUserTouchedAsset = false;
      }
    }

    setState(() {
      type = prefill.type;
      _userTouchedType = true;
      categoryId = nextCategoryId;
      parentCatId = nextParentCatId;
      _userTouchedCategory = nextUserTouchedCategory;
      _syncExcludeBudgetForCategory(nextCategoryId, currentCats);
      assetId = nextAssetId;
      fromAssetId = nextFromAssetId;
      toAssetId = nextToAssetId;
      _userTouchedAsset = nextUserTouchedAsset;
      _assetAutoLinked = nextAssetAutoLinked;
      _setAmountText(prefill.money.decimal);
      sourceCurrency = prefill.type == RecordType.transfer
          ? null
          : normalizeCurrency(prefill.sourceCurrency);
      discount.text =
          (prefill.discount != null &&
              !prefill.discount!.isZero &&
              (prefill.type == RecordType.expense ||
                  prefill.type == RecordType.income ||
                  prefill.type == RecordType.transfer))
          ? prefill.discount!.decimal
          : '';
      remark.text = prefill.remark;
      time = DateTime.fromMillisecondsSinceEpoch(prefill.recordTimeMs);
      if (_panelMode == _BottomPanelMode.frequentRemarks &&
          prefill.type == RecordType.transfer) {
        _panelMode = _BottomPanelMode.customKeypad;
      }
      _preservingLoadedConversion = false;
      convertedEdited = false;
      _savedAndResetBanner = false;
      error = null;
      _autoConvert();
    });
  }

  Future<void> _pickLocation() async {
    _unfocusOsKeyboardFields();
    final res = await showTallyAdaptiveSheetOrDialog<BillLocationInfo>(
      context: context,
      maxDialogWidth: 440,
      builder: (_) => _LocationEditSheetOrDialog(initial: location),
    );
    if (!mounted) return;
    if (res != null) {
      setState(() => location = res.isEmpty ? null : res);
    }
    _focusDesktopAmountIfIdle();
  }

  Future<void> _openDiscountDialog({
    required String currencyCode,
    required String currencySymbol,
  }) async {
    _unfocusOsKeyboardFields();
    BigInt? maxGrossMinor;
    final rawAmt = amount.text.trim();
    if (rawAmt.isNotEmpty) {
      try {
        final eval = evaluateKeypadExpression(rawAmt);
        if (!eval.dividedByZero && !eval.isNegative) {
          final (sc, ac) = _currencies();
          if (_isQuickDebtRepay && sc != ac) {
            if (convertedEdited && converted.text.trim().isNotEmpty) {
              maxGrossMinor = parseAmount(converted.text).storageMinor;
            } else {
              final rates = ref.read(rateTableProvider).value;
              maxGrossMinor = rates?.convert(eval.clampedMinor, sc, ac);
            }
          } else {
            maxGrossMinor = eval.clampedMinor;
          }
        }
      } on Failure {
        maxGrossMinor = null;
      }
    }
    final result = await showTallyAdaptiveSheetOrDialog<String>(
      context: context,
      maxDialogWidth: 420,
      builder: (_) => _DiscountEditDialog(
        initialText: discount.text,
        currencyCode: currencyCode,
        currencySymbol: currencySymbol,
        maxGrossMinor: maxGrossMinor,
      ),
    );
    if (!mounted) return;
    if (result != null) {
      setState(() {
        discount.text = result;
        error = null;
        if (_preservingLoadedConversion) {
          _preservingLoadedConversion = false;
          convertedEdited = false;
        }
        _autoConvert();
        _savedAndResetBanner = false;
      });
    }
    if (!_hasOsKeyboardFieldFocus &&
        _panelMode == _BottomPanelMode.osKeyboard) {
      _activateCustomKeypad();
    }
    _focusDesktopAmountIfIdle();
  }

  Future<void> _openConversionDialog({
    required String sc,
    required String ac,
    required List<Currency> currencies,
  }) async {
    _unfocusOsKeyboardFields();
    final rates = ref.read(rateTableProvider).value;
    final discMinor = _currentDiscountMinor();
    final res =
        await showTallyAdaptiveSheetOrDialog<({String text, bool edited})>(
          context: context,
          maxDialogWidth: 420,
          builder: (_) => _ConversionEditDialog(
            initialText: converted.text.trim().isNotEmpty
                ? converted.text.trim()
                : _previewConvertedAmount(sc, ac),
            initialEdited: convertedEdited,
            isTransfer: type == RecordType.transfer,
            convertsGrossAmount:
                type == RecordType.transfer || _isQuickDebtOrDepositMode,
            sourceCurrency: sc,
            sourceSymbol: _symbolForCurrency(sc, currencies),
            targetCurrency: ac,
            amountText: amount.text,
            discountMinor: discMinor,
            rates: rates,
          ),
        );
    if (!mounted) return;
    if (res != null) {
      setState(() {
        _preservingLoadedConversion = false;
        converted.text = res.text;
        convertedEdited = res.edited && res.text.isNotEmpty;
        if (!convertedEdited) {
          _autoConvert();
        }
        _savedAndResetBanner = false;
      });
    }
    if (!_hasOsKeyboardFieldFocus &&
        _panelMode == _BottomPanelMode.osKeyboard) {
      _activateCustomKeypad();
    }
    _focusDesktopAmountIfIdle();
  }

  void _onAmountFocusChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _onOsKeyboardFieldFocusChanged() {
    if (!mounted) return;
    if (_hasOsKeyboardFieldFocus) {
      final view = View.maybeOf(context);
      final imeBottom = view == null
          ? 0.0
          : view.viewInsets.bottom / view.devicePixelRatio;
      if (imeBottom > 40) {
        _imeWasVisible = true;
      }
      setState(() => _panelMode = _BottomPanelMode.osKeyboard);
      if (_feeFocus.hasFocus && !_isDesktopActive) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final focusCtx = _feeFocus.context;
          if (mounted && _feeFocus.hasFocus && focusCtx != null) {
            unawaited(
              Scrollable.ensureVisible(
                focusCtx,
                alignment: 0.5,
                duration: Duration.zero,
              ),
            );
          }
        });
      }
    } else {
      _imeWasVisible = false;
      setState(() {
        if (_panelMode == _BottomPanelMode.osKeyboard) {
          _panelMode = _BottomPanelMode.customKeypad;
        }
      });
    }
  }

  void _showCalcError(String message) {
    if (!mounted) return;
    final mq = MediaQuery.of(context);
    final double slotHeight;
    if (_isDesktopActive) {
      slotHeight = _desktopKeypadExpanded
          ? RecordCustomKeypad.desktopDefaultPanelHeight + 48.0
          : 52.0;
    } else {
      slotHeight = math.max(
        RecordCustomKeypad.panelHeight + mq.padding.bottom,
        mq.viewInsets.bottom,
      );
    }
    final targetMargin = slotHeight + 118.0;
    final bottomMargin = mq.size.height - mq.padding.top > targetMargin + 96
        ? targetMargin
        : 8.0;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: SnackBarBehavior.floating,
          margin: EdgeInsets.fromLTRB(16, 0, 16, bottomMargin),
          duration: const Duration(seconds: 2),
        ),
      );
  }

  void _onKeypadKey(String key) {
    if (busy) return;
    ScaffoldMessenger.maybeOf(context)?.clearSnackBars();
    _unfocusOsKeyboardFields();
    final nextValue = applyCustomKeypadValue(amount.value, key);
    setState(() {
      error = null;
      _savedAndResetBanner = false;
      _panelMode = _BottomPanelMode.customKeypad;
      _quickDepositAutoPrefilledText = null;
      amount.value = nextValue;
      if (_preservingLoadedConversion) {
        _preservingLoadedConversion = false;
        convertedEdited = false;
      }
      _autoConvert();
    });
    if (!_amountFocus.hasFocus) {
      _amountFocus.requestFocus();
    }
  }

  void _evaluateInPlace() {
    if (busy) return;
    final hadFocus = _amountFocus.hasFocus;
    try {
      final res = evaluateKeypadExpression(amount.text);
      if (res.dividedByZero) {
        _showCalcError('算式无效或除数不能为 0');
        return;
      }
      if (res.isNegative) {
        _showCalcError('计算结果不能小于 0');
        return;
      }
      if (res.exceededMax) {
        _showCalcError('金额不能超过 88888888888.00');
        return;
      }
      final evaluated = res.money;
      ScaffoldMessenger.maybeOf(context)?.clearSnackBars();
      setState(() {
        error = null;
        _savedAndResetBanner = false;
        _setAmountText(evaluated.decimal);
        if (_preservingLoadedConversion) {
          _preservingLoadedConversion = false;
          convertedEdited = false;
        }
        _autoConvert();
      });
    } on Failure {
      _showCalcError('算式无效或除数不能为 0');
    } finally {
      if (hadFocus && !_amountFocus.hasFocus && mounted) {
        _amountFocus.requestFocus();
      }
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _amountFocus.addListener(_onAmountFocusChanged);
    _remarkFocus.addListener(_onOsKeyboardFieldFocusChanged);
    _feeFocus.addListener(_onOsKeyboardFieldFocusChanged);
    _quickTargetNameFocus.addListener(_onOsKeyboardFieldFocusChanged);
    final hasCopySource =
        widget.copyFromRecordId != null &&
        widget.copyFromRecordId!.trim().isNotEmpty;
    if (!editing &&
        !hasCopySource &&
        widget.initialType == null &&
        widget.initialCategory == null) {
      final cachedDefaultType = ref
          .read(appSettingsProvider)
          .value
          ?.defaultRecordType;
      if (cachedDefaultType != null &&
          allowedDefaultRecordTypes.contains(cachedDefaultType)) {
        type = cachedDefaultType;
      } else {
        type = RecordType.expense;
      }
    } else {
      final candidateType = widget.initialType;
      type =
          (!editing &&
              candidateType != null &&
              _creatableRecordTypes.contains(candidateType))
          ? candidateType
          : (editing
                ? (candidateType ?? RecordType.expense)
                : RecordType.expense);
    }
    categoryId = widget.initialCategory;
    assetId = widget.initialAsset ?? noRef;
    fromAssetId = widget.initialFrom ?? noRef;
    toAssetId = widget.initialTo ?? noRef;
    if (!editing &&
        type == RecordType.transfer &&
        fromAssetId == noRef &&
        widget.initialFrom == null &&
        widget.initialAsset != null) {
      fromAssetId = widget.initialAsset!;
      assetId = noRef;
    }
    _userTouchedAsset =
        widget.initialAsset != null ||
        widget.initialFrom != null ||
        widget.initialTo != null;
    if (widget.initialAmount != null) _setAmountText(widget.initialAmount!);
    if (!editing &&
        widget.initialDiscount != null &&
        widget.initialDiscount!.trim().isNotEmpty) {
      discount.text = widget.initialDiscount!.trim();
    }
    if (!editing &&
        type != RecordType.transfer &&
        widget.initialSourceCurrency != null &&
        widget.initialSourceCurrency!.trim().isNotEmpty) {
      sourceCurrency = normalizeCurrency(widget.initialSourceCurrency);
    }
    if (!editing &&
        widget.initialFee != null &&
        widget.initialFee!.trim().isNotEmpty) {
      fee.text = widget.initialFee!.trim();
    }
    if (!editing && widget.initialFeeFromTarget != null) {
      feeFromTarget = widget.initialFeeFromTarget!;
    }
    if (!editing &&
        widget.initialTagIds != null &&
        widget.initialTagIds!.isNotEmpty) {
      selectedTagIds = {...widget.initialTagIds!};
    }
    if (!editing && widget.initialExcludeBudget != null) {
      excludeBudget = widget.initialExcludeBudget!;
      _userTouchedExcludeBudget = true;
    }
    if (!editing && widget.initialExcludeExIn != null) {
      excludeExIn = widget.initialExcludeExIn!;
    }
    if (widget.initialRemark != null) remark.text = widget.initialRemark!;
    if (!editing && widget.initialRecordTimeMs != null) {
      time = DateTime.fromMillisecondsSinceEpoch(widget.initialRecordTimeMs!);
    }
    unawaited(_load());
  }

  Future<void> _loadExisting(AppDatabase db, String id) async {
    final r = await (db.select(
      db.records,
    )..where((t) => t.recordId.equals(id))).getSingleOrNull();
    if (r == null) {
      throw const Failure(FailureCode.conflict, '账单不存在或已删除');
    }
    if (!const {
      RecordType.expense,
      RecordType.income,
      RecordType.transfer,
      RecordType.reimbursable,
      RecordType.advanceIncome,
      RecordType.advanceExpense,
    }.contains(r.type)) {
      throw const Failure(FailureCode.validation, '该类型账单不支持在此编辑，请前往对应功能模块管理');
    }
    final rel = RecordRelations.parse(r.relInfo);
    final childOf = rel.refunds?.originId ?? rel.reimbursements?.originId;
    if (childOf != null && childOf.trim().isNotEmpty) {
      throw const Failure(FailureCode.validation, '这是退款/报销记录，请删除后在原账单上重新添加');
    }
    if (r.moneyMinor < BigInt.zero) {
      throw const Failure(FailureCode.validation, '导入的负额冲减账单不支持编辑，请删除后重记');
    }
    if (isInstallmentGeneratedRecord(r.installment)) {
      throw const Failure(FailureCode.validation, '分期生成的账单不支持直接编辑，请前往分期详情管理');
    }
    final parsedExtraCheck = RecordExtra.parse(r.extraInfo);
    if (isAdvanceSettlementChildRecord(parsedExtraCheck)) {
      throw const Failure(
        FailureCode.validation,
        '预收/预支结算生成的账单不支持直接编辑，请删除后重新结算',
      );
    }
    if (r.type == RecordType.advanceIncome ||
        r.type == RecordType.advanceExpense) {
      final advChildren = await findAdvanceSettlementChildIds(db, r.recordId);
      if (parsedExtraCheck.advance != null || advChildren.isNotEmpty) {
        throw const Failure(
          FailureCode.validation,
          '已产生结算记录的预收/预支不支持直接编辑，请先删除结算账单',
        );
      }
    }
    if ((await findSavingsPlanIdForRecord(db, r.recordId)) != null) {
      throw const Failure(
        FailureCode.validation,
        '存钱计划打卡生成的转账不支持直接编辑，请前往存钱计划详情管理',
      );
    }
    if ((await findFixedDepositHostForRecord(db, r.recordId)) != null) {
      throw const Failure(
        FailureCode.validation,
        '定期存款关联账单不支持直接编辑，请前往定期存款页面管理',
      );
    }

    final feeRow = await LedgerQueries(db).feeChildOf(r.recordId);
    final tagRows = await (db.select(
      db.tagRecords,
    )..where((t) => t.recordId.equals(r.recordId))).get();
    final allTags = await db.select(db.tags).get();
    final validLeafTagIds = <String>{
      for (final t in allTags)
        if (t.parent != 1) t.tagId,
    };

    original = r;
    _resolvedBookId = r.accountBookId;
    type = r.type;
    categoryId = r.recordCatId == noRef ? null : r.recordCatId;
    assetId = r.type == RecordType.reimbursable
        ? effectiveReimburseAssetId(r.fromAssetId, r.assetId)
        : r.assetId;
    fromAssetId = r.type == RecordType.reimbursable
        ? effectiveReimburseAssetId(r.fromAssetId, r.assetId)
        : r.fromAssetId;
    toAssetId = r.toAssetId;
    _userTouchedExcludeBudget = true;
    final discMinor =
        (r.type == RecordType.expense ||
                r.type == RecordType.income ||
                r.type == RecordType.transfer) &&
            r.discountMinor != null &&
            r.discountMinor! > BigInt.zero
        ? r.discountMinor!
        : BigInt.zero;
    _setAmountText(formatMinor(r.moneyMinor + discMinor));
    if (discMinor > BigInt.zero) {
      discount.text = formatMinor(discMinor);
    }
    remark.text = r.remark;
    excludeBudget = r.excludeBudget;
    excludeExIn = r.excludeExIn;
    time = DateTime.fromMillisecondsSinceEpoch(r.recordTime);
    try {
      imageNames = parseRecordImages(r.images);
    } on Failure {
      imageNames = const <String>[];
    }
    _attachmentsExpanded = imageNames.isNotEmpty;

    final parsedExtra = RecordExtra.parse(r.extraInfo);
    try {
      location = parsedExtra.location;
    } on Failure {
      location = null;
    }
    final snap = parsedExtra.currency;
    if (snap != null && snap.isValid && snap.assetNet != null) {
      final sc = normalizeCurrency(snap.sourceCode) ?? baseCurrency;
      final ac = normalizeCurrency(snap.assetCode) ?? baseCurrency;
      if (r.type == RecordType.transfer) {
        if (sc != ac) {
          converted.text = formatMinor(snap.assetNet!);
          convertedEdited = true;
          _preservingLoadedConversion = true;
        }
      } else if (sc != ac) {
        sourceCurrency = sc;
        _setAmountText(formatMinor(snap.sourceGross));
        converted.text = formatMinor(snap.assetNet!);
        convertedEdited = true;
        _preservingLoadedConversion = true;
      }
    }
    if (feeRow != null) {
      fee.text = formatMinor(feeRow.moneyMinor);
      feeFromTarget =
          RecordRelations.parse(r.relInfo).transferFee?.feeFromTarget ?? false;
      if (feeRow.recordTime == r.recordTime + 1) {
        time = DateTime.fromMillisecondsSinceEpoch(r.recordTime);
      } else {
        time = DateTime.fromMillisecondsSinceEpoch(feeRow.recordTime);
      }
    }
    selectedTagIds = {
      for (final row in tagRows)
        if (validLeafTagIds.contains(row.tagId)) row.tagId,
    };
  }

  Future<void> _loadCopyFrom(
    AppDatabase db,
    String copyId, {
    required List<Asset> loadedAssets,
    required List<AssetBook> loadedAssetBooks,
    required DiyToolbarConfig diyConfig,
  }) async {
    final r = await (db.select(
      db.records,
    )..where((t) => t.recordId.equals(copyId))).getSingleOrNull();
    if (r == null) {
      throw const Failure(FailureCode.conflict, '原账单不存在或已删除');
    }
    if (!const {
      RecordType.expense,
      RecordType.income,
      RecordType.transfer,
      RecordType.reimbursable,
      RecordType.advanceIncome,
      RecordType.advanceExpense,
    }.contains(r.type)) {
      throw const Failure(FailureCode.validation, '该类型账单不支持复制');
    }
    if (r.moneyMinor < BigInt.zero) {
      throw const Failure(FailureCode.validation, '退款或报销收款记录不支持复制');
    }
    final rel = RecordRelations.parse(r.relInfo);
    final childOf = rel.refunds?.originId ?? rel.reimbursements?.originId;
    if (childOf != null && childOf.trim().isNotEmpty) {
      throw const Failure(FailureCode.validation, '退款或报销收款记录不支持复制');
    }
    if (isInstallmentGeneratedRecord(r.installment)) {
      throw const Failure(FailureCode.validation, '分期生成的账单不支持复制');
    }
    final parsedExtra = RecordExtra.parse(r.extraInfo);
    if (isAdvanceSettlementChildRecord(parsedExtra)) {
      throw const Failure(FailureCode.validation, '预收/预支结算子单不支持复制');
    }
    if ((await findSavingsPlanIdForRecord(db, r.recordId)) != null) {
      throw const Failure(FailureCode.validation, '存钱计划打卡生成的转账不支持复制');
    }
    if ((await findFixedDepositHostForRecord(db, r.recordId)) != null) {
      throw const Failure(FailureCode.validation, '定期存款关联账单不支持复制');
    }

    final bookRow = await (db.select(
      db.accountBooks,
    )..where((b) => b.id.equals(r.accountBookId))).getSingleOrNull();
    final targetBookId = bookRow?.id ?? await _readCurrentBookId(db);
    _copiedSourceBookId = targetBookId;
    _resolvedBookId = targetBookId;
    final cats = await LedgerQueries(db).getCategories(targetBookId);
    _initialCategoriesBookId = targetBookId;
    _initialCategories = cats;
    await _loadCategoryAccountHistory(db, targetBookId, diyConfig: diyConfig);

    final feeRow = r.type == RecordType.transfer
        ? await LedgerQueries(db).feeChildOf(r.recordId)
        : null;
    final tagRows = await (db.select(
      db.tagRecords,
    )..where((t) => t.recordId.equals(r.recordId))).get();
    final allTags = await db.select(db.tags).get();
    final validLeafTagIds = <String>{
      for (final t in allTags)
        if (t.parent != 1) t.tagId,
    };

    type = r.type;
    _userTouchedType = true;
    if (r.type == RecordType.transfer) {
      categoryId = null;
      parentCatId = null;
      _userTouchedCategory = false;
      if (_panelMode == _BottomPanelMode.frequentRemarks) {
        _panelMode = _BottomPanelMode.customKeypad;
      }
      _desktopRemarksExpanded = false;
    } else {
      final wantCatType = _categoryTypeForRecordType(r.type);
      final matchedCat = r.recordCatId == noRef
          ? null
          : cats
                .where(
                  (c) =>
                      c.id == r.recordCatId &&
                      c.type == wantCatType &&
                      !c.isHide,
                )
                .firstOrNull;
      if (matchedCat != null) {
        categoryId = matchedCat.id;
        parentCatId =
            (matchedCat.parentCatId != noRef && matchedCat.parentCatId != -1)
            ? matchedCat.parentCatId
            : matchedCat.id;
        _userTouchedCategory = true;
      } else if (diyConfig.isEnabled(
        DiyToolbarAction.autoSelectFirstCategory,
      )) {
        final first = _firstTopCategoryForType(r.type, cats);
        categoryId = first?.id;
        parentCatId = first?.id;
        _userTouchedCategory = false;
      } else {
        categoryId = null;
        parentCatId = null;
        _userTouchedCategory = false;
      }
    }

    final bindings = _buildAssetBookBindings(loadedAssetBooks);
    final effectiveDefaultId = _computeEffectiveDefaultAccountId(
      config: diyConfig,
      bookId: targetBookId,
      assets: loadedAssets,
      assetBookBindings: bindings,
    );
    if (r.type == RecordType.transfer) {
      final validFrom = _isSelectableBookAsset(
        r.fromAssetId,
        bookId: targetBookId,
        assets: loadedAssets,
        assetBookBindings: bindings,
      );
      final validTo = _isSelectableBookAsset(
        r.toAssetId,
        bookId: targetBookId,
        assets: loadedAssets,
        assetBookBindings: bindings,
      );
      toAssetId = validTo ? r.toAssetId : noRef;
      if (validFrom && r.fromAssetId != toAssetId) {
        fromAssetId = r.fromAssetId;
        _userTouchedAsset = true;
      } else {
        fromAssetId =
            (effectiveDefaultId != noRef && effectiveDefaultId != toAssetId)
            ? effectiveDefaultId
            : noRef;
        _userTouchedAsset = validTo;
      }
      assetId = noRef;
    } else {
      final origAcctId = r.type == RecordType.reimbursable
          ? effectiveReimburseAssetId(r.fromAssetId, r.assetId)
          : r.assetId;
      if (origAcctId == noRef) {
        assetId = noRef;
        _userTouchedAsset = true;
        _assetAutoLinked = false;
      } else if (_isSelectableBookAsset(
        origAcctId,
        bookId: targetBookId,
        assets: loadedAssets,
        assetBookBindings: bindings,
      )) {
        assetId = origAcctId;
        _userTouchedAsset = true;
        _assetAutoLinked = false;
      } else {
        final linkedId = _computeCategoryLinkedAccountId(
          config: diyConfig,
          catId: categoryId,
          bookId: targetBookId,
          assets: loadedAssets,
          assetBookBindings: bindings,
        );
        assetId = linkedId != noRef ? linkedId : effectiveDefaultId;
        _assetAutoLinked = linkedId != noRef;
        _userTouchedAsset = false;
      }
      fromAssetId = noRef;
      toAssetId = noRef;
    }

    final discMinor =
        (r.type == RecordType.expense ||
                r.type == RecordType.income ||
                r.type == RecordType.transfer) &&
            r.discountMinor != null &&
            r.discountMinor! > BigInt.zero
        ? r.discountMinor!
        : BigInt.zero;
    _setAmountText(formatMinor(r.moneyMinor + discMinor));
    discount.text = discMinor > BigInt.zero ? formatMinor(discMinor) : '';

    sourceCurrency = null;
    converted.clear();
    convertedEdited = false;
    _preservingLoadedConversion = false;
    final snap = parsedExtra.currency;
    if (snap != null && snap.isValid && snap.assetNet != null) {
      final snapSc = normalizeCurrency(snap.sourceCode) ?? baseCurrency;
      final snapAc = normalizeCurrency(snap.assetCode) ?? baseCurrency;
      if (r.type == RecordType.transfer) {
        final (curSc, curAc) = _currencies();
        if (snapSc != snapAc && curSc == snapSc && curAc == snapAc) {
          converted.text = formatMinor(snap.assetNet!);
          convertedEdited = true;
          _preservingLoadedConversion = true;
        }
      } else if (snapSc != snapAc) {
        sourceCurrency = snapSc;
        _setAmountText(formatMinor(snap.sourceGross));
        final (curSc, curAc) = _currencies();
        if (curSc != curAc && curAc == snapAc) {
          converted.text = formatMinor(snap.assetNet!);
          convertedEdited = true;
          _preservingLoadedConversion = true;
        }
      }
    }
    _autoConvert();

    if (feeRow != null && feeRow.moneyMinor > BigInt.zero) {
      fee.text = formatMinor(feeRow.moneyMinor);
      feeFromTarget = rel.transferFee?.feeFromTarget ?? false;
    } else {
      fee.clear();
      feeFromTarget = false;
    }

    remark.text = r.remark;
    try {
      location = parsedExtra.location;
    } on Failure {
      location = null;
    }
    excludeBudget = r.excludeBudget;
    _userTouchedExcludeBudget = true;
    excludeExIn = r.excludeExIn;
    selectedTagIds = {
      for (final row in tagRows)
        if (validLeafTagIds.contains(row.tagId)) row.tagId,
    };
    time = DateTime.now();
    imageNames = const <String>[];
    _attachmentsExpanded = false;
  }

  Future<void> _load() async {
    try {
      final db = await ref.read(databaseProvider.future);
      _cachedDatabase = db;
      _cachedAttachmentsDirOverride = ref.read(
        attachmentDirectoryOverrideProvider,
      );
      try {
        _cachedAttachmentService = await ref.read(
          billAttachmentServiceProvider.future,
        );
      } catch (_) {}
      final loadedAssets = await LedgerQueries(db).getAssets();
      final loadedAssetBooks = await db.select(db.assetBooks).get();
      _initialAssets = loadedAssets;
      _initialAssetBooks = loadedAssetBooks;
      if (editing) {
        await _loadExisting(db, widget.recordId!);
        if (_resolvedBookId != null) {
          final cats = await LedgerQueries(db).getCategories(_resolvedBookId!);
          _initialCategoriesBookId = _resolvedBookId;
          _initialCategories = cats;
        }
      } else if (widget.copyFromRecordId != null &&
          widget.copyFromRecordId!.trim().isNotEmpty) {
        final diyConfig = await _resolveLatestDiyConfig(db);
        await _loadCopyFrom(
          db,
          widget.copyFromRecordId!.trim(),
          loadedAssets: loadedAssets,
          loadedAssetBooks: loadedAssetBooks,
          diyConfig: diyConfig,
        );
      } else {
        _resolvedBookId = await _readCurrentBookId(db);
        final cats = await LedgerQueries(db).getCategories(_resolvedBookId!);
        _initialCategoriesBookId = _resolvedBookId;
        _initialCategories = cats;
        final diyConfig = await _resolveLatestDiyConfig(db);
        await _loadCategoryAccountHistory(
          db,
          _resolvedBookId!,
          diyConfig: diyConfig,
        );
        if (widget.initialTemplateId != null) {
          final prefill = await TemplateRemarkService(
            db,
          ).buildTemplatePrefill(widget.initialTemplateId!);
          final autoSelect = diyConfig.isEnabled(
            DiyToolbarAction.autoSelectFirstCategory,
          );
          final fallbackCat =
              autoSelect &&
                  prefill.categoryId == null &&
                  prefill.type != RecordType.transfer
              ? _firstTopCategoryForType(prefill.type, cats)
              : null;
          if (mounted) {
            _applyTemplatePrefill(
              prefill,
              fallbackFirstCategory: fallbackCat,
              autoSelectFirstOverride: autoSelect,
              diyConfigOverride: diyConfig,
            );
          }
        } else {
          if (widget.initialType == null && !_userTouchedType) {
            if (widget.initialCategory != null) {
              final targetCat = cats
                  .where((c) => c.id == widget.initialCategory)
                  .firstOrNull;
              if (targetCat != null && targetCat.type == RecordType.income) {
                type = RecordType.income;
              }
            } else {
              final resolvedDefaultType = await _resolveDefaultRecordType(db);
              if (mounted && !_userTouchedType) {
                type = resolvedDefaultType;
                if (type == RecordType.transfer) {
                  categoryId = null;
                  parentCatId = null;
                  if (fromAssetId == noRef &&
                      widget.initialFrom == null &&
                      widget.initialAsset != null) {
                    fromAssetId = widget.initialAsset!;
                    assetId = noRef;
                  }
                }
              }
            }
          }
          if (widget.initialCategory == null &&
              !_isNonCategoryMode &&
              categoryId == null &&
              !_userTouchedCategory) {
            if (diyConfig.isEnabled(DiyToolbarAction.autoSelectFirstCategory)) {
              final first = _firstTopCategoryForType(type, cats);
              if (first != null &&
                  mounted &&
                  categoryId == null &&
                  !_userTouchedCategory &&
                  !_isNonCategoryMode) {
                categoryId = first.id;
                parentCatId = first.id;
                _syncExcludeBudgetForCategory(first.id, cats);
              }
            }
          } else if (categoryId != null && !_isNonCategoryMode) {
            _syncExcludeBudgetForCategory(categoryId, cats);
          }
          if (mounted) {
            final bindings = _buildAssetBookBindings(loadedAssetBooks);
            final reconciled = _computeReconciledCreateModeAccounts(
              bookId: _resolvedBookId,
              latestAssets: loadedAssets,
              latestBindings: bindings,
              latestConfig: diyConfig,
            );
            assetId = reconciled.assetId;
            fromAssetId = reconciled.fromAssetId;
            toAssetId = reconciled.toAssetId;
            _assetAutoLinked = reconciled.assetAutoLinked;
            if (type == RecordType.transfer &&
                widget.initialTargetAmount != null &&
                widget.initialTargetAmount!.trim().isNotEmpty) {
              final targetStr = widget.initialTargetAmount!.trim();
              final (sc, ac) = _currencies();
              if (sc != ac) {
                converted.text = targetStr;
                convertedEdited = true;
                if (widget.initialAmount == widget.initialTargetAmount) {
                  final currencyRows = await db.select(db.currencies).get();
                  final rates = RateTable.usable([
                    for (final c in currencyRows)
                      (code: c.code, rateToAnchor: c.rateToAnchor),
                  ]);
                  if (rates.hasValidPositiveRate(ac) &&
                      rates.hasValidPositiveRate(sc)) {
                    try {
                      final targetMinor = parseAmount(targetStr).storageMinor;
                      if (targetMinor > BigInt.zero) {
                        _setAmountText(
                          formatMinor(rates.convert(targetMinor, ac, sc)),
                        );
                      }
                    } on Failure {
                      // Keep initial amount text when parsing fails.
                    }
                  } else {
                    _setAmountText('');
                  }
                }
              }
            }
            _autoConvert();
          }
        }
      }
    } catch (e) {
      error = safeMessage(e);
    }
    if (mounted) setState(() => loading = false);
  }

  @override
  void dispose() {
    _cleanupSessionStagedImages(canReadProviders: false);
    WidgetsBinding.instance.removeObserver(this);
    _amountFocus.removeListener(_onAmountFocusChanged);
    _remarkFocus.removeListener(_onOsKeyboardFieldFocusChanged);
    _feeFocus.removeListener(_onOsKeyboardFieldFocusChanged);
    _quickTargetNameFocus.removeListener(_onOsKeyboardFieldFocusChanged);
    amount.dispose();
    converted.dispose();
    discount.dispose();
    fee.dispose();
    remark.dispose();
    _quickTargetName.dispose();
    _amountFocus.dispose();
    _remarkFocus.dispose();
    _feeFocus.dispose();
    _quickTargetNameFocus.dispose();
    _desktopScopeFocus.dispose();
    super.dispose();
  }

  Future<void> _save({required bool stayAndReset}) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final db = await ref.read(databaseProvider.future);
      _cachedDatabase = db;
      LedgerRecord? old = original;
      if (editing) {
        final liveRow = await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(widget.recordId!))).getSingleOrNull();
        if (liveRow == null) {
          if (mounted) setState(() => original = null);
          throw const Failure(FailureCode.conflict, '账单不存在或已删除');
        }
        final bookChangedExternally =
            old != null && liveRow.accountBookId != old.accountBookId;
        old = liveRow;
        original = liveRow;
        _resolvedBookId = liveRow.accountBookId;
        if (bookChangedExternally &&
            type != RecordType.transfer &&
            categoryId != null) {
          final wantCatType = _categoryTypeForRecordType(type);
          final catRow = await (db.select(
            db.recordCategories,
          )..where((t) => t.id.equals(categoryId!))).getSingleOrNull();
          if (catRow == null ||
              catRow.accountBookId != liveRow.accountBookId ||
              catRow.type != wantCatType) {
            if (mounted) {
              setState(() {
                categoryId = null;
                parentCatId = null;
                _userTouchedCategory = false;
              });
            }
            throw const Failure(
              FailureCode.validation,
              '账单所属账本已变更，请重新选择新账本下的分类',
            );
          }
        }
      }
      final int bookId = old != null
          ? old.accountBookId
          : (_copiedSourceBookId != null && !_bookSwitchedInSession
                ? _copiedSourceBookId!
                : await _readCurrentBookId(db));

      // Auto-evaluate any pending expression (e.g. `12+8` -> `20.00`) or
      // trailing operator (`12.5+` -> `12.50`) before validating & saving.
      final evalRes = evaluateKeypadExpression(amount.text);
      if (evalRes.dividedByZero) {
        throw const Failure(FailureCode.validation, '算式无效或除数不能为 0');
      }
      final money = confirmKeypadAmount(amount.text);
      if (amount.text.trim().isNotEmpty) {
        amount.value = TextEditingValue(
          text: money.decimal,
          selection: TextSelection.collapsed(offset: money.decimal.length),
        );
      }

      if (_isQuickDebtOrDepositMode) {
        if (money.units <= BigInt.zero) {
          throw const Failure(FailureCode.validation, '金额须大于 0');
        }
        final effectiveDiyConfig = await _resolveLatestDiyConfig(db);
        final liveAssets = await LedgerQueries(db).getAssets();
        final liveAssetBooks = await db.select(db.assetBooks).get();
        _initialAssets = liveAssets;
        _initialAssetBooks = liveAssetBooks;
        final liveBindings = _buildAssetBookBindings(liveAssetBooks);
        final reconciledBeforeSave = _computeReconciledCreateModeAccounts(
          bookId: bookId,
          latestAssets: liveAssets,
          latestBindings: liveBindings,
          latestConfig: effectiveDiyConfig,
          allowCategoryAutoLinkWhenCurrentEligible: false,
        );
        if (reconciledBeforeSave.changed) {
          final prevAc = _currencyOf(assetId);
          assetId = reconciledBeforeSave.assetId;
          fromAssetId = reconciledBeforeSave.fromAssetId;
          toAssetId = reconciledBeforeSave.toAssetId;
          _assetAutoLinked = reconciledBeforeSave.assetAutoLinked;
          if (_isQuickDebtRepay &&
              (assetId == noRef || prevAc != _currencyOf(assetId))) {
            discount.clear();
          }
          convertedEdited = false;
          _preservingLoadedConversion = false;
          _autoConvert();
        }

        final targetExisting = _resolveActiveQuickTargetDebt(
          bookId: bookId,
          sourceAssets: liveAssets,
          bindings: liveBindings,
        );
        final (sc, ac) = _currencies();
        Money? explicitFundingAmount;
        if (assetId != noRef &&
            sc != ac &&
            convertedEdited &&
            converted.text.trim().isNotEmpty) {
          final parsedConv = parseAmount(converted.text);
          if (parsedConv.units <= BigInt.zero) {
            throw const Failure(FailureCode.validation, '折算金额须大于 0');
          }
          explicitFundingAmount = Money.minor(parsedConv.storageMinor, ac);
        }

        final operateDateMs = time.millisecondsSinceEpoch;
        final debtSvc = DebtService(db);
        late final String quickSavedId;

        if (_isQuickDebtMode) {
          if (_quickDebtAction == _QuickDebtAction.lendOut ||
              _quickDebtAction == _QuickDebtAction.borrowIn) {
            if (targetExisting == null) {
              final trimmedName = _quickTargetName.text.trim();
              if (trimmedName.isEmpty) {
                throw const Failure(FailureCode.validation, '请填写借贷名称');
              }
              final subType = _quickDebtAction == _QuickDebtAction.lendOut
                  ? AssetType.debtLend
                  : AssetType.debtBorrow;
              final principalMoney = Money.minor(money.storageMinor, sc);
              final endDateMs = _quickEndDate == null
                  ? noRef
                  : _quickEndDate!.millisecondsSinceEpoch;
              final createdDebtId = await debtSvc.createDebt(
                commandId: ids.forPayload([
                  'quick-create-debt',
                  _draftNonce,
                  subType,
                  trimmedName,
                  principalMoney.toJson(),
                  bookId,
                  operateDateMs,
                  endDateMs,
                  assetId,
                  explicitFundingAmount?.toJson(),
                  sc,
                  remark.text,
                ]),
                subType: subType,
                name: trimmedName,
                principal: principalMoney,
                bookId: bookId,
                startDate: operateDateMs,
                endDate: endDateMs,
                fundingAssetId: assetId,
                fundingAmount: explicitFundingAmount,
                isDeposit: false,
                currency: sc == baseCurrency ? null : sc,
                remark: remark.text,
              );
              quickSavedId = 'debt:$createdDebtId';
            } else {
              final debtCurr =
                  normalizeCurrency(targetExisting.currency) ?? baseCurrency;
              quickSavedId = await debtSvc.addPrincipal(
                commandId: ids.forPayload([
                  'quick-add-principal',
                  _draftNonce,
                  targetExisting.id,
                  money.storageMinor.toString(),
                  operateDateMs,
                  bookId,
                  assetId,
                  explicitFundingAmount?.toJson(),
                  remark.text,
                ]),
                debtId: targetExisting.id,
                amount: Money.minor(money.storageMinor, debtCurr),
                operateDate: operateDateMs,
                bookId: bookId,
                fundingAssetId: assetId,
                fundingAmount: explicitFundingAmount,
                remark: remark.text,
              );
            }
          } else {
            if (targetExisting == null) {
              throw Failure(
                FailureCode.validation,
                _quickDebtAction == _QuickDebtAction.collect
                    ? '请选择要收款的借出项目'
                    : '请选择要还款的借入项目',
              );
            }
            final debtCurr =
                normalizeCurrency(targetExisting.currency) ?? baseCurrency;
            Money? repayDiscount;
            if (_quickDebtAction == _QuickDebtAction.repay &&
                discount.text.trim().isNotEmpty) {
              final parsedDisc = parseAmount(discount.text);
              if (parsedDisc.isNegative) {
                throw const Failure(FailureCode.validation, '优惠金额不能为负数');
              }
              if (!parsedDisc.isZero) {
                if (assetId == noRef) {
                  throw const Failure(
                    FailureCode.validation,
                    '填写还款优惠时须选择扣款资金账户',
                  );
                }
                final fundingCurr = _currencyOf(assetId);
                repayDiscount = Money.minor(
                  parsedDisc.storageMinor,
                  fundingCurr,
                );
              }
            }
            quickSavedId = await debtSvc.recordRepayment(
              commandId: ids.forPayload([
                'quick-repay',
                _draftNonce,
                targetExisting.id,
                money.storageMinor.toString(),
                repayDiscount?.toJson(),
                operateDateMs,
                bookId,
                assetId,
                explicitFundingAmount?.toJson(),
                remark.text,
              ]),
              debtId: targetExisting.id,
              principal: Money.minor(money.storageMinor, debtCurr),
              discount: repayDiscount,
              operateDate: operateDateMs,
              bookId: bookId,
              fundingAssetId: assetId,
              fundingPrincipalAmount: explicitFundingAmount,
              remark: remark.text,
            );
          }
        } else {
          if (_quickDepositAction == _QuickDepositAction.payDeposit) {
            if (targetExisting == null) {
              final trimmedName = _quickTargetName.text.trim();
              if (trimmedName.isEmpty) {
                throw const Failure(FailureCode.validation, '请填写押金名称');
              }
              final principalMoney = Money.minor(money.storageMinor, sc);
              final endDateMs = _quickEndDate == null
                  ? noRef
                  : _quickEndDate!.millisecondsSinceEpoch;
              final createdDepositId = await debtSvc.createDebt(
                commandId: ids.forPayload([
                  'quick-create-deposit',
                  _draftNonce,
                  trimmedName,
                  principalMoney.toJson(),
                  bookId,
                  operateDateMs,
                  endDateMs,
                  assetId,
                  explicitFundingAmount?.toJson(),
                  sc,
                  remark.text,
                ]),
                subType: AssetType.debtLend,
                name: trimmedName,
                principal: principalMoney,
                bookId: bookId,
                startDate: operateDateMs,
                endDate: endDateMs,
                fundingAssetId: assetId,
                fundingAmount: explicitFundingAmount,
                isDeposit: true,
                currency: sc == baseCurrency ? null : sc,
                remark: remark.text,
              );
              quickSavedId = 'deposit:$createdDepositId';
            } else {
              final debtCurr =
                  normalizeCurrency(targetExisting.currency) ?? baseCurrency;
              quickSavedId = await debtSvc.addPrincipal(
                commandId: ids.forPayload([
                  'quick-add-deposit',
                  _draftNonce,
                  targetExisting.id,
                  money.storageMinor.toString(),
                  operateDateMs,
                  bookId,
                  assetId,
                  explicitFundingAmount?.toJson(),
                  remark.text,
                ]),
                debtId: targetExisting.id,
                amount: Money.minor(money.storageMinor, debtCurr),
                operateDate: operateDateMs,
                bookId: bookId,
                fundingAssetId: assetId,
                fundingAmount: explicitFundingAmount,
                remark: remark.text,
              );
            }
          } else {
            if (targetExisting == null) {
              throw const Failure(FailureCode.validation, '请选择要退回的押金项目');
            }
            final debtCurr =
                normalizeCurrency(targetExisting.currency) ?? baseCurrency;
            quickSavedId = await debtSvc.settleDeposit(
              commandId: ids.forPayload([
                'quick-refund-deposit',
                _draftNonce,
                targetExisting.id,
                money.storageMinor.toString(),
                operateDateMs,
                bookId,
                assetId,
                explicitFundingAmount?.toJson(),
                remark.text,
              ]),
              debtId: targetExisting.id,
              refundPrincipal: Money.minor(money.storageMinor, debtCurr),
              operateDate: operateDateMs,
              bookId: bookId,
              fundingAssetId: assetId,
              fundingRefundAmount: explicitFundingAmount,
              recordDiffAsExpense: false,
              remark: remark.text,
            );
          }
        }

        try {
          final widgetSvc = await ref.read(
            widgetSnapshotServiceProvider.future,
          );
          await widgetSvc.syncToPlatform();
        } catch (_) {
          // Non-blocking desktop widget refresh.
        }

        if (!mounted) return;
        if (stayAndReset) {
          _cleanupSessionStagedImages(canReadProviders: true);
          final refreshedAssets = await LedgerQueries(db).getAssets();
          final refreshedAssetBooks = await db.select(db.assetBooks).get();
          final refreshedBindings = _buildAssetBookBindings(
            refreshedAssetBooks,
          );
          final nextDefaultAccountId = _computeEffectiveDefaultAccountId(
            config: effectiveDiyConfig,
            bookId: bookId,
            assets: refreshedAssets,
            assetBookBindings: refreshedBindings,
          );
          final initialAssetStillEligible =
              widget.initialAsset != null &&
              _isSelectableBookAsset(
                widget.initialAsset!,
                bookId: bookId,
                assets: refreshedAssets,
                assetBookBindings: refreshedBindings,
              );
          if (!mounted) return;
          setState(() {
            busy = false;
            _draftNonce++;
            _initialAssets = refreshedAssets;
            _initialAssetBooks = refreshedAssetBooks;
            _setAmountText('');
            converted.clear();
            convertedEdited = false;
            _preservingLoadedConversion = false;
            discount.clear();
            fee.clear();
            feeFromTarget = false;
            remark.clear();
            selectedTagIds.clear();
            excludeBudget = false;
            _userTouchedExcludeBudget = false;
            excludeExIn = false;
            _quickTargetName.clear();
            _quickEndDate = null;
            _quickSelectedDebtId = noRef;
            sourceCurrency = null;
            imageNames = const <String>[];
            _sessionStagedImageNames.clear();
            location = null;
            _attachmentsExpanded = false;
            _remarksShowAllScope = false;
            _userTouchedAsset = initialAssetStillEligible;
            _assetAutoLinked = false;
            if (initialAssetStillEligible) {
              assetId =
                  _isSelectableBookAsset(
                    assetId,
                    bookId: bookId,
                    assets: refreshedAssets,
                    assetBookBindings: refreshedBindings,
                  )
                  ? assetId
                  : widget.initialAsset!;
            } else if (effectiveDiyConfig.autoSelectDefaultAccount) {
              assetId = nextDefaultAccountId;
            } else if (assetId != noRef &&
                !_isSelectableBookAsset(
                  assetId,
                  bookId: bookId,
                  assets: refreshedAssets,
                  assetBookBindings: refreshedBindings,
                )) {
              assetId = noRef;
            }
            _autoConvert();
            _panelMode = _BottomPanelMode.customKeypad;
            _desktopRemarksExpanded = false;
            _savedAndResetBanner = true;
            error = null;
          });
          _activateCustomKeypad();
          return;
        }

        _cleanupSessionStagedImages(canReadProviders: true);
        _closeEditor(quickSavedId);
        return;
      }

      if (type == RecordType.transfer) {
        if (money.units <= BigInt.zero) {
          throw const Failure(FailureCode.validation, '转账金额须大于 0');
        }
      } else {
        if (categoryId == null) {
          throw const Failure(FailureCode.validation, '请选择分类');
        }
        final wantCatType = _categoryTypeForRecordType(type);
        final catRow = await (db.select(
          db.recordCategories,
        )..where((t) => t.id.equals(categoryId!))).getSingleOrNull();
        if (catRow == null ||
            catRow.accountBookId != bookId ||
            catRow.type != wantCatType) {
          if (mounted) {
            setState(() {
              categoryId = null;
              parentCatId = null;
              _userTouchedCategory = false;
            });
          }
          throw const Failure(
            FailureCode.validation,
            '所选分类已失效或不属于当前账本，请重新选择分类',
          );
        }
        if (type == RecordType.reimbursable ||
            type == RecordType.advanceIncome ||
            type == RecordType.advanceExpense) {
          if (money.units <= BigInt.zero) {
            throw const Failure(FailureCode.validation, '金额须大于 0');
          }
        } else if (money.isZero) {
          if (!mounted) return;
          final ok = await confirm(
            context,
            title: '金额为 0',
            message: '确定保存一笔 0.00 的账单吗？',
          );
          if (!ok || !mounted) return;
        }
      }

      final keepOldExtra = original != null && original!.type == type
          ? original
          : null;
      final extra = RecordExtra.parse(keepOldExtra?.extraInfo);
      extra.location = location;

      final parsedDiscount =
          (type == RecordType.expense ||
                  type == RecordType.income ||
                  type == RecordType.transfer) &&
              discount.text.trim().isNotEmpty
          ? parseAmount(discount.text)
          : null;
      if (parsedDiscount != null && parsedDiscount.isNegative) {
        throw const Failure(FailureCode.validation, '优惠金额不能为负数');
      }
      final effectiveDiscount = parsedDiscount != null && !parsedDiscount.isZero
          ? parsedDiscount
          : null;
      if (effectiveDiscount != null &&
          effectiveDiscount.storageMinor > money.storageMinor) {
        throw const Failure(FailureCode.validation, '优惠金额不能大于原金额');
      }
      final netSourceMinor = effectiveDiscount != null
          ? money.storageMinor - effectiveDiscount.storageMinor
          : money.storageMinor;
      final netSourceMoney = Money.minor(netSourceMinor);

      final effectiveDiyConfig = await _resolveLatestDiyConfig(db);
      if (!editing) {
        final liveAssets = await LedgerQueries(db).getAssets();
        final liveAssetBooks = await db.select(db.assetBooks).get();
        _initialAssets = liveAssets;
        _initialAssetBooks = liveAssetBooks;
        final reconciledBeforeSave = _computeReconciledCreateModeAccounts(
          bookId: bookId,
          latestAssets: liveAssets,
          latestBindings: _buildAssetBookBindings(liveAssetBooks),
          latestConfig: effectiveDiyConfig,
          allowCategoryAutoLinkWhenCurrentEligible: false,
        );
        if (reconciledBeforeSave.changed) {
          final prevAc = _currencyOf(assetId);
          assetId = reconciledBeforeSave.assetId;
          fromAssetId = reconciledBeforeSave.fromAssetId;
          toAssetId = reconciledBeforeSave.toAssetId;
          _assetAutoLinked = reconciledBeforeSave.assetAutoLinked;
          if (_isQuickDebtRepay &&
              (assetId == noRef || prevAc != _currencyOf(assetId))) {
            discount.clear();
          }
          convertedEdited = false;
          _preservingLoadedConversion = false;
          _autoConvert();
        }
      }

      // Multi-currency (`ledger-catalog.md` §4 `curr`) via direct DB read.
      // docs/modules/record-entry.md R4: Keypad enters gross; discount applies to expense/income/transfer.
      final (sc, ac) = _currencies();
      var booked = netSourceMoney;
      final oldSnap = (old != null && old.type == type)
          ? RecordExtra.parse(old.extraInfo).currency
          : null;
      final oldDisc = old?.discountMinor ?? BigInt.zero;
      final newDisc = effectiveDiscount?.storageMinor ?? BigInt.zero;
      if (type == RecordType.transfer) {
        if (sc == baseCurrency &&
            ac == baseCurrency &&
            newDisc == BigInt.zero) {
          extra.currency = null;
        } else if (sc == baseCurrency && ac == baseCurrency) {
          extra.currency = CurrencySnapshot(
            sourceCode: baseCurrency,
            sourceGross: netSourceMinor,
            assetCode: baseCurrency,
            assetNet: money.storageMinor,
            baseCode: baseCurrency,
            baseAmount: netSourceMinor,
            assetDiscount: newDisc,
            baseDiscount: newDisc,
          );
        } else if (sc != ac) {
          final text = converted.text.trim();
          final CurrencySnapshot? preservedCrossSnap =
              (oldSnap != null &&
                  oldSnap.isValid &&
                  text.isNotEmpty &&
                  normalizeCurrency(oldSnap.sourceCode) == sc &&
                  oldSnap.sourceGross == netSourceMinor &&
                  normalizeCurrency(oldSnap.assetCode) == ac &&
                  oldSnap.assetNet == parseAmount(text).storageMinor &&
                  oldDisc == newDisc)
              ? oldSnap
              : null;
          if (preservedCrossSnap != null) {
            extra.currency = preservedCrossSnap;
          } else {
            final currencyRows = await db.select(db.currencies).get();
            final rates = RateTable.usable([
              for (final c in currencyRows)
                (code: c.code, rateToAnchor: c.rateToAnchor),
            ]);
            rates.requireValidRate(sc);
            rates.requireValidRate(ac);
            final target = text.isEmpty
                ? Money.minor(
                    rates.convertStrict(money.storageMinor, sc, ac),
                    ac,
                  )
                : parseAmount(text);
            if (money.storageMinor > BigInt.zero &&
                target.units <= BigInt.zero) {
              throw const Failure(FailureCode.validation, '折算金额须大于 0');
            }
            final BigInt baseMinor;
            if (sc == baseCurrency) {
              baseMinor = netSourceMinor;
            } else if (ac == baseCurrency && newDisc == BigInt.zero) {
              baseMinor = target.storageMinor;
            } else {
              baseMinor = netSourceMinor == BigInt.zero
                  ? BigInt.zero
                  : rates.convertStrict(
                      netSourceMinor,
                      sc,
                      baseCurrency,
                      requirePositiveWhenNonZero: false,
                    );
            }
            BigInt? dam;
            BigInt? dbm;
            if (newDisc > BigInt.zero) {
              dam = rates.convertStrict(
                newDisc,
                sc,
                ac,
                requirePositiveWhenNonZero: false,
              );
              dbm = sc == baseCurrency
                  ? newDisc
                  : (ac == baseCurrency
                        ? dam
                        : rates.convertStrict(
                            newDisc,
                            sc,
                            baseCurrency,
                            requirePositiveWhenNonZero: false,
                          ));
            }
            extra.currency = CurrencySnapshot(
              sourceCode: sc,
              sourceGross: netSourceMinor,
              assetCode: ac,
              assetNet: target.storageMinor,
              baseCode: baseCurrency,
              baseAmount: baseMinor,
              assetDiscount: dam,
              baseDiscount: dbm,
            );
          }
        } else {
          // Same foreign currency (`sc == ac != baseCurrency`)
          final bool canReuseHistoricalSameForeign =
              oldSnap != null &&
              oldSnap.isValid &&
              normalizeCurrency(oldSnap.sourceCode) == sc &&
              oldSnap.sourceGross == netSourceMinor &&
              normalizeCurrency(oldSnap.assetCode) == ac &&
              (oldSnap.assetNet ?? (old!.moneyMinor + oldDisc)) ==
                  money.storageMinor &&
              oldDisc == newDisc;
          if (canReuseHistoricalSameForeign) {
            extra.currency = oldSnap;
          } else {
            final currencyRows = await db.select(db.currencies).get();
            final rates = RateTable.usable([
              for (final c in currencyRows)
                (code: c.code, rateToAnchor: c.rateToAnchor),
            ]);
            rates.requireValidRate(sc);
            final baseMinor = netSourceMinor == BigInt.zero
                ? BigInt.zero
                : rates.convertStrict(
                    netSourceMinor,
                    sc,
                    baseCurrency,
                    requirePositiveWhenNonZero: false,
                  );
            final dam = newDisc > BigInt.zero ? newDisc : null;
            final dbm = newDisc > BigInt.zero
                ? rates.convertStrict(
                    newDisc,
                    sc,
                    baseCurrency,
                    requirePositiveWhenNonZero: false,
                  )
                : null;
            extra.currency = CurrencySnapshot(
              sourceCode: sc,
              sourceGross: netSourceMinor,
              assetCode: ac,
              assetNet: money.storageMinor,
              baseCode: baseCurrency,
              baseAmount: baseMinor,
              assetDiscount: dam,
              baseDiscount: dbm,
            );
          }
        }
      } else if (sc != ac) {
        final text = converted.text.trim();
        final CurrencySnapshot? preservedCrossSnap =
            (oldSnap != null &&
                oldSnap.isValid &&
                text.isNotEmpty &&
                normalizeCurrency(oldSnap.sourceCode) == sc &&
                oldSnap.sourceGross == money.storageMinor &&
                normalizeCurrency(oldSnap.assetCode) == ac &&
                oldSnap.assetNet == parseAmount(text).storageMinor &&
                oldDisc == newDisc)
            ? oldSnap
            : null;
        if (preservedCrossSnap != null) {
          booked = Money.minor(preservedCrossSnap.assetNet!, ac);
          extra.currency = preservedCrossSnap;
        } else {
          final currencyRows = await db.select(db.currencies).get();
          final rates = RateTable.usable([
            for (final c in currencyRows)
              (code: c.code, rateToAnchor: c.rateToAnchor),
          ]);
          final target = text.isEmpty
              ? Money.minor(
                  netSourceMinor == BigInt.zero
                      ? BigInt.zero
                      : rates.convertStrict(netSourceMinor, sc, ac),
                  ac,
                )
              : parseAmount(text);
          if (netSourceMinor > BigInt.zero && target.units <= BigInt.zero) {
            throw const Failure(FailureCode.validation, '折算金额须大于 0');
          }
          booked = target;
          extra.currency = billSnapshot(
            source: sc,
            sourceMinor: money.storageMinor,
            account: ac,
            assetMinor: target.storageMinor,
            discountMinor: effectiveDiscount?.storageMinor,
            rates: rates,
            strict: true,
          );
        }
      } else if (sc != baseCurrency) {
        final bool canReuseHistoricalSameForeign =
            oldSnap != null &&
            oldSnap.isValid &&
            normalizeCurrency(oldSnap.sourceCode) == sc &&
            oldSnap.sourceGross == money.storageMinor &&
            normalizeCurrency(oldSnap.assetCode) == ac &&
            (oldSnap.assetNet ?? old!.moneyMinor) == booked.storageMinor &&
            oldDisc == newDisc;
        if (canReuseHistoricalSameForeign) {
          extra.currency = oldSnap;
        } else {
          final currencyRows = await db.select(db.currencies).get();
          final rates = RateTable.usable([
            for (final c in currencyRows)
              (code: c.code, rateToAnchor: c.rateToAnchor),
          ]);
          extra.currency = billSnapshot(
            source: sc,
            sourceMinor: money.storageMinor,
            account: ac,
            assetMinor: booked.storageMinor,
            discountMinor: effectiveDiscount?.storageMinor,
            rates: rates,
            strict: true,
          );
        }
      } else {
        extra.currency = null;
      }

      final draft = RecordDraft(
        type: type,
        money: booked,
        bookId: bookId,
        recordTime: time.millisecondsSinceEpoch,
        categoryId: type == RecordType.transfer ? noRef : categoryId!,
        assetId:
            (type == RecordType.transfer || type == RecordType.reimbursable)
            ? noRef
            : assetId,
        fromAssetId: type == RecordType.transfer
            ? fromAssetId
            : (type == RecordType.reimbursable ? assetId : noRef),
        toAssetId: type == RecordType.transfer ? toAssetId : noRef,
        remark: remark.text.trim(),
        excludeBudget: excludeBudget,
        excludeExIn: excludeExIn,
        discount: effectiveDiscount,
        extra: extra,
        relations: RecordRelations.parse(keepOldExtra?.relInfo),
        fee: type == RecordType.transfer ? parseAmount(fee.text) : null,
        feeFromTarget: feeFromTarget,
        tagIds: selectedTagIds.toList(),
        images: imageNames,
      );

      final service = LedgerService(db);
      final id = await service.saveRecord(
        commandId: ids.forPayload([
          _draftNonce,
          widget.recordId,
          ...draft.payload,
        ]),
        recordId: widget.recordId,
        draft: draft,
      );

      for (final savedPinned in _sessionStagedImageNames) {
        BillAttachmentService.unpinDraftAttachment(savedPinned);
      }
      _sessionStagedImageNames.clear();
      List<String> oldImages = const <String>[];
      if (old != null) {
        try {
          oldImages = parseRecordImages(old.images);
        } on Failure {
          oldImages = const <String>[];
        }
      }
      final removedOldImages = oldImages
          .where((name) => !imageNames.contains(name))
          .toList(growable: false);
      if (removedOldImages.isNotEmpty) {
        try {
          final BillAttachmentService attSvc =
              _cachedAttachmentService ??
              await ref.read(billAttachmentServiceProvider.future);
          _cachedAttachmentService = attSvc;
          await attSvc.deleteUnreferencedAttachmentFiles(removedOldImages);
          if (mounted) ref.invalidate(orphanAttachmentScanProvider);
        } catch (_) {
          // Best-effort physical cleanup of detached attachments.
        }
      }

      final remarksEnabled = effectiveDiyConfig.isEnabled(
        DiyToolbarAction.frequentRemarks,
      );

      if (remarksEnabled &&
          type != RecordType.transfer &&
          draft.remark.isNotEmpty) {
        try {
          await TemplateRemarkService(db).recordRemarkUsage(
            commandId: remarkIds.forPayload([
              'editor-remark-usage',
              _draftNonce,
              id,
              draft.categoryId,
              draft.remark,
            ]),
            recordCatId: draft.categoryId,
            content: draft.remark,
          );
          if (mounted) {
            ref.invalidate(remarksForCategoryProvider(draft.categoryId));
            ref.invalidate(remarksForCategoryProvider(noRef));
            ref.invalidate(allRemarksProvider);
          }
        } catch (_) {
          // Non-blocking frequent-remark counter update.
        }
      }

      try {
        final widgetSvc = await ref.read(widgetSnapshotServiceProvider.future);
        await widgetSvc.syncToPlatform();
      } catch (_) {
        // Non-blocking desktop widget refresh.
      }

      if (!mounted) return;
      if (stayAndReset) {
        if (!editing) {
          RecordCategory? nextAutoFirstCat;
          final resetToFirstCat =
              type != RecordType.transfer &&
              effectiveDiyConfig.isEnabled(
                DiyToolbarAction.autoSelectFirstCategory,
              );
          if (resetToFirstCat) {
            final currentCategories =
                (mounted ? ref.read(categoriesProvider(bookId)).value : null) ??
                await LedgerQueries(db).getCategories(bookId);
            nextAutoFirstCat = _firstTopCategoryForType(
              type,
              currentCategories,
            );
          }
          final refreshedAssets = await LedgerQueries(db).getAssets();
          final refreshedAssetBooks = await db.select(db.assetBooks).get();
          final refreshedBindings = _buildAssetBookBindings(
            refreshedAssetBooks,
          );
          await _loadCategoryAccountHistory(
            db,
            bookId,
            diyConfig: effectiveDiyConfig,
          );
          final resetToDefaultAccount =
              effectiveDiyConfig.autoSelectDefaultAccount;
          final nextDefaultAccountId = _computeEffectiveDefaultAccountId(
            config: effectiveDiyConfig,
            bookId: bookId,
            assets: refreshedAssets,
            assetBookBindings: refreshedBindings,
          );
          final initialAssetStillEligible =
              widget.initialAsset != null &&
              _isSelectableBookAsset(
                widget.initialAsset!,
                bookId: bookId,
                assets: refreshedAssets,
                assetBookBindings: refreshedBindings,
              );
          if (!mounted) return;
          setState(() {
            busy = false;
            _draftNonce++;
            _initialAssets = refreshedAssets;
            _initialAssetBooks = refreshedAssetBooks;
            _setAmountText('');
            converted.clear();
            convertedEdited = false;
            _preservingLoadedConversion = false;
            discount.clear();
            fee.clear();
            feeFromTarget = false;
            remark.clear();
            selectedTagIds.clear();
            excludeBudget = false;
            _userTouchedExcludeBudget = false;
            excludeExIn = false;
            sourceCurrency = null;
            imageNames = const <String>[];
            _sessionStagedImageNames.clear();
            location = null;
            _attachmentsExpanded = false;
            _remarksShowAllScope = false;
            if (resetToFirstCat) {
              categoryId = nextAutoFirstCat?.id;
              parentCatId = nextAutoFirstCat?.id;
              _userTouchedCategory = false;
              if (nextAutoFirstCat != null) {
                excludeBudget = categoryDefaultsExcludeBudget(nextAutoFirstCat);
              }
            }
            _userTouchedAsset = initialAssetStillEligible;
            _assetAutoLinked = false;
            if (initialAssetStillEligible) {
              if (type == RecordType.transfer) {
                toAssetId = noRef;
                fromAssetId =
                    _isSelectableBookAsset(
                      fromAssetId,
                      bookId: bookId,
                      assets: refreshedAssets,
                      assetBookBindings: refreshedBindings,
                    )
                    ? fromAssetId
                    : widget.initialAsset!;
                assetId = noRef;
              } else {
                assetId =
                    _isSelectableBookAsset(
                      assetId,
                      bookId: bookId,
                      assets: refreshedAssets,
                      assetBookBindings: refreshedBindings,
                    )
                    ? assetId
                    : widget.initialAsset!;
                fromAssetId = noRef;
                toAssetId = noRef;
              }
            } else if (!_isNonCategoryMode &&
                effectiveDiyConfig.isEnabled(
                  DiyToolbarAction.autoLinkCategoryAccount,
                )) {
              final linkedId = _computeCategoryLinkedAccountId(
                config: effectiveDiyConfig,
                catId: categoryId,
                bookId: bookId,
                assets: refreshedAssets,
                assetBookBindings: refreshedBindings,
              );
              assetId = linkedId != noRef
                  ? linkedId
                  : (resetToDefaultAccount ? nextDefaultAccountId : noRef);
              _assetAutoLinked = linkedId != noRef;
              fromAssetId = noRef;
              toAssetId = noRef;
            } else if (resetToDefaultAccount) {
              if (type == RecordType.transfer) {
                toAssetId = noRef;
                fromAssetId = nextDefaultAccountId;
                assetId = noRef;
              } else {
                assetId = nextDefaultAccountId;
                fromAssetId = noRef;
                toAssetId = noRef;
              }
            } else {
              if (assetId != noRef &&
                  !_isSelectableBookAsset(
                    assetId,
                    bookId: bookId,
                    assets: refreshedAssets,
                    assetBookBindings: refreshedBindings,
                  )) {
                assetId = noRef;
              }
              if (fromAssetId != noRef &&
                  !_isSelectableBookAsset(
                    fromAssetId,
                    bookId: bookId,
                    assets: refreshedAssets,
                    assetBookBindings: refreshedBindings,
                  )) {
                fromAssetId = noRef;
              }
              if (toAssetId != noRef &&
                  !_isSelectableBookAsset(
                    toAssetId,
                    bookId: bookId,
                    assets: refreshedAssets,
                    assetBookBindings: refreshedBindings,
                  )) {
                toAssetId = noRef;
              }
              if (fromAssetId != noRef && fromAssetId == toAssetId) {
                toAssetId = noRef;
              }
            }
            _autoConvert();
            _panelMode = _BottomPanelMode.customKeypad;
            _desktopRemarksExpanded = false;
            _savedAndResetBanner = true;
            error = null;
          });
          _activateCustomKeypad();
          return;
        }

        final nextDefaultType = await _resolveDefaultRecordType(db);
        if (!mounted) return;
        _unfocusOsKeyboardFields();
        if (_isImperativeDialogRoute) {
          unawaited(
            Navigator.of(context).pushReplacement(
              createDesktopRecordEditorDialogRoute(
                context,
                initialType: nextDefaultType,
              ),
            ),
          );
          return;
        }
        final router = GoRouter.maybeOf(context);
        if (router != null) {
          final nextLocation = nextDefaultType == RecordType.expense
              ? '/record/new'
              : '/record/new?type=$nextDefaultType';
          final canReplace =
              router.routerDelegate.currentConfiguration.matches.length > 1 &&
              context.canPop();
          if (canReplace) {
            context.pushReplacement(nextLocation);
          } else {
            unawaited(context.push(nextLocation));
          }
        } else {
          unawaited(
            Navigator.of(context).pushReplacement(
              MaterialPageRoute<void>(
                builder: (_) => RecordEditorPage(initialType: nextDefaultType),
              ),
            ),
          );
        }
        return;
      }

      _closeEditor(id);
    } catch (e) {
      if (mounted) setState(() => error = safeMessage(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _pickTime() async {
    _unfocusOsKeyboardFields();
    var diyConfig = ref.read(diyToolbarConfigProvider).value;
    if (diyConfig == null) {
      try {
        final service = await ref.read(billAttachmentServiceProvider.future);
        diyConfig = await service.getDiyToolbarConfig();
      } catch (_) {
        diyConfig = DiyToolbarConfig.defaults();
      }
    }
    if (!mounted) return;
    final effectiveDateStyle =
        _localDatePickerStyle ?? diyConfig.datePickerStyle;
    final effectiveTimeStyle =
        _localTimePickerStyle ?? diyConfig.timePickerStyle;
    final res = await showRecordDateTimeDialog(
      context: context,
      initialDateTime: time,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100, 12, 31),
      initialDateWheelStyle: effectiveDateStyle == RecordDatePickerStyle.wheel,
      initialTimeDialStyle: effectiveTimeStyle == RecordTimePickerStyle.dial,
      onStyleChanged: ({required dateWheelStyle, required timeDialStyle}) {
        final nextDateStyle = dateWheelStyle
            ? RecordDatePickerStyle.wheel
            : RecordDatePickerStyle.calendar;
        final nextTimeStyle = timeDialStyle
            ? RecordTimePickerStyle.dial
            : RecordTimePickerStyle.wheel;
        _localDatePickerStyle = nextDateStyle;
        _localTimePickerStyle = nextTimeStyle;
        _persistDateTimePickerStyles(
          datePickerStyle: nextDateStyle,
          timePickerStyle: nextTimeStyle,
        );
      },
    );
    if (!mounted) return;
    if (res != null) {
      setState(() {
        time = res.dateTime;
        _savedAndResetBanner = false;
      });
    }
    if (!_hasOsKeyboardFieldFocus &&
        _panelMode != _BottomPanelMode.frequentRemarks) {
      _activateCustomKeypad();
    }
  }

  String _formatDatePillLabel(DateTime dt) {
    final now = DateTime.now();
    final hhmm = '${two(dt.hour)}:${two(dt.minute)}';
    if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
      return '今天 $hhmm';
    }
    if (dt.year == now.year) {
      return '${two(dt.month)}-${two(dt.day)} $hhmm';
    }
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} $hhmm';
  }

  void _openCategoriesManager() {
    if (_isDesktopActive) {
      unawaited(
        pushDesktopModalOrMaterialRoute<void>(
          context,
          maxWidth: 820,
          maxHeight: 720,
          child: const CategoriesPage(),
        ),
      );
      return;
    }
    if (!_isImperativeDialogRoute && GoRouter.maybeOf(context) != null) {
      unawaited(context.push('/categories'));
    } else {
      unawaited(
        Navigator.of(
          context,
        ).push(MaterialPageRoute<void>(builder: (_) => const CategoriesPage())),
      );
    }
  }

  void _openTagsManager() {
    if (_isDesktopActive) {
      unawaited(
        pushDesktopModalOrMaterialRoute<void>(
          context,
          maxWidth: 780,
          maxHeight: 700,
          child: const TagsPage(),
        ),
      );
      return;
    }
    if (!_isImperativeDialogRoute && GoRouter.maybeOf(context) != null) {
      unawaited(context.push('/tags'));
    } else {
      unawaited(
        Navigator.of(
          context,
        ).push(MaterialPageRoute<void>(builder: (_) => const TagsPage())),
      );
    }
  }

  void _openTemplatesManager() {
    if (_isDesktopActive) {
      unawaited(
        pushDesktopModalOrMaterialRoute<void>(
          context,
          maxWidth: 820,
          maxHeight: 720,
          child: const TemplatesPage(),
        ),
      );
      return;
    }
    if (!_isImperativeDialogRoute && GoRouter.maybeOf(context) != null) {
      unawaited(context.push('/templates'));
    } else {
      unawaited(
        Navigator.of(
          context,
        ).push(MaterialPageRoute<void>(builder: (_) => const TemplatesPage())),
      );
    }
  }

  void _openRemarksManager() {
    _unfocusOsKeyboardFields();
    if (_isDesktopActive) {
      unawaited(
        pushDesktopModalOrMaterialRoute<void>(
          context,
          maxWidth: 820,
          maxHeight: 720,
          child: TemplatesPage(
            initialTab: 1,
            initialRemarkCategoryId: categoryId,
          ),
        ),
      );
      return;
    }
    if (!_isImperativeDialogRoute && GoRouter.maybeOf(context) != null) {
      unawaited(
        context.push(
          categoryId == null ? '/remarks' : '/remarks?categoryId=$categoryId',
        ),
      );
    } else {
      unawaited(
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => TemplatesPage(
              initialTab: 1,
              initialRemarkCategoryId: categoryId,
            ),
          ),
        ),
      );
    }
  }

  Widget? _buildRemarkSuffixIcon({required bool remarksEnabled}) {
    final cs = Theme.of(context).colorScheme;
    final hasText = remark.text.isNotEmpty;
    final clearBtn = hasText
        ? TextFieldTapRegion(
            child: ExcludeFocus(
              child: IconButton(
                key: const Key('editor-remark-clear-btn'),
                tooltip: '清空备注',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(
                  width: 26,
                  height: 26,
                ),
                icon: const Icon(Icons.cancel, size: 16),
                onPressed: busy
                    ? null
                    : () => setState(() {
                        remark.clear();
                        _savedAndResetBanner = false;
                      }),
              ),
            ),
          )
        : null;

    final showRemarksToggle = remarksEnabled && !_isNonCategoryMode;
    final inRemarksMode = _isDesktopActive
        ? _desktopRemarksExpanded
        : (_panelMode == _BottomPanelMode.frequentRemarks);
    final remarksToggleBtn = showRemarksToggle
        ? TextFieldTapRegion(
            child: ExcludeFocus(
              child: IconButton(
                key: const Key('editor-remarks-toggle-btn'),
                tooltip: inRemarksMode
                    ? (_isDesktopActive ? '收起常用备注' : '切换数字键盘')
                    : '常用备注',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(
                  width: 28,
                  height: 28,
                ),
                icon: Icon(
                  inRemarksMode
                      ? Icons.dialpad_rounded
                      : Icons.speaker_notes_outlined,
                  size: 18,
                  color: inRemarksMode ? cs.primary : cs.onSurfaceVariant,
                ),
                onPressed: busy ? null : _toggleFrequentRemarksPanel,
              ),
            ),
          )
        : null;

    if (clearBtn == null && remarksToggleBtn == null) return null;
    if (clearBtn != null && remarksToggleBtn != null) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [clearBtn, remarksToggleBtn],
      );
    }
    return clearBtn ?? remarksToggleBtn;
  }

  Future<void> _openAssetsManager() {
    if (!_isImperativeDialogRoute && GoRouter.maybeOf(context) != null) {
      return context.push<void>('/assets/manage');
    }
    if (_isDesktopActive) {
      return pushDesktopModalOrMaterialRoute<void>(
        context,
        maxWidth: 860,
        maxHeight: 740,
        child: const AssetsPage(standaloneManagement: true),
      );
    }
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => const AssetsPage(standaloneManagement: true),
      ),
    );
  }

  Future<void> _openAccountPickerSheet({
    required String title,
    required List<Asset> assets,
    required int currentId,
    required bool allowNone,
    int defaultAccountId = noRef,
    required ValueChanged<int> onSelected,
  }) async {
    _unfocusOsKeyboardFields();

    Future<void> persistReorder(List<int> orderedIds) async {
      final service = await ref.read(ledgerServiceProvider.future);
      final seq = ++_pickerReorderSeq;
      await service.reorderAssets(
        commandId: ids.forPayload(['picker-reorder', orderedIds, seq]),
        orderedAssetIds: orderedIds,
      );
    }

    final result = await showTallyAccountPickerSheetOrDialog(
      context,
      title: title,
      assets: assets,
      currentId: currentId,
      allowNone: allowNone,
      defaultAccountId: defaultAccountId,
      onReorderPersist: persistReorder,
      onOpenManager: _openAssetsManager,
    );
    if (!mounted) return;
    if (result.openedManager) {
      await _refreshAndReconcileAccountsFromDb();
      if (!mounted) return;
      _focusDesktopAmountIfIdle();
      return;
    }
    if (result.didReorder) {
      await _refreshAndReconcileAccountsFromDb();
      if (!mounted) return;
    }
    if (result.selectedId != null) {
      onSelected(result.selectedId!);
    }
    _focusDesktopAmountIfIdle();
  }

  Future<void> _openTagPickerSheet(List<Tag> tags) async {
    _unfocusOsKeyboardFields();
    if (DesktopAdaptive.useCenteredModalDialog(context)) {
      await showDialog<void>(
        context: context,
        builder: (dialogCtx) {
          return Dialog(
            key: const Key('desktop-tag-picker-dialog'),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
            ),
            clipBehavior: Clip.antiAlias,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420, maxHeight: 500),
              child: StatefulBuilder(
                builder: (dialogCtx, setDialogState) {
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(20, 14, 16, 16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Text(
                              '选择标签',
                              style: Theme.of(dialogCtx).textTheme.titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                            const Spacer(),
                            TextButton.icon(
                              key: const Key('manage-tags-sheet-btn'),
                              onPressed: () {
                                Navigator.of(dialogCtx).pop();
                                _openTagsManager();
                              },
                              icon: const Icon(Icons.sell_outlined, size: 16),
                              label: const Text('管理标签'),
                            ),
                            const SizedBox(width: 8),
                            CloseButton(
                              onPressed: () => Navigator.of(dialogCtx).pop(),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        if (tags.isEmpty)
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 20),
                            child: Text(
                              '暂无可用标签，可通过「管理标签」新建。',
                              textAlign: TextAlign.center,
                            ),
                          )
                        else
                          Flexible(
                            child: SingleChildScrollView(
                              child: Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  for (final t in tags)
                                    FilterChip(
                                      key: Key('tag-${t.name}'),
                                      avatar:
                                          t.color != null && t.color!.isNotEmpty
                                          ? TagColorDot(
                                              colorHex: t.color,
                                              size: 8,
                                            )
                                          : null,
                                      selectedColor: parseTagColor(
                                        t.color,
                                      )?.withValues(alpha: 0.22),
                                      label: Text(t.name),
                                      selected: selectedTagIds.contains(
                                        t.tagId,
                                      ),
                                      onSelected: (sel) {
                                        setState(() {
                                          if (sel) {
                                            selectedTagIds.add(t.tagId);
                                          } else {
                                            selectedTagIds.remove(t.tagId);
                                          }
                                        });
                                        setDialogState(() {});
                                      },
                                    ),
                                ],
                              ),
                            ),
                          ),
                        const SizedBox(height: 14),
                        TallySoftButton(
                          compact: true,
                          onPressed: () => Navigator.of(dialogCtx).pop(),
                          child: const Text('完成'),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          );
        },
      );
      if (mounted) {
        _focusDesktopAmountIfIdle();
      }
      return;
    }

    await showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      sheetAnimationStyle: AnimationStyle.noAnimation,
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (sheetCtx, setSheetState) {
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Text(
                          '选择标签',
                          style: Theme.of(sheetCtx).textTheme.titleMedium,
                        ),
                        const Spacer(),
                        TextButton.icon(
                          key: const Key('manage-tags-sheet-btn'),
                          onPressed: () {
                            Navigator.pop(sheetCtx);
                            _openTagsManager();
                          },
                          icon: const Icon(Icons.sell_outlined, size: 16),
                          label: const Text('管理标签'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (tags.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 16),
                        child: Text(
                          '暂无可用标签，可通过「管理标签」新建。',
                          textAlign: TextAlign.center,
                        ),
                      )
                    else
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.45,
                        ),
                        child: SingleChildScrollView(
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final t in tags)
                                FilterChip(
                                  key: Key('tag-${t.name}'),
                                  label: Text(t.name),
                                  selected: selectedTagIds.contains(t.tagId),
                                  onSelected: (sel) {
                                    setState(() {
                                      if (sel) {
                                        selectedTagIds.add(t.tagId);
                                      } else {
                                        selectedTagIds.remove(t.tagId);
                                      }
                                    });
                                    setSheetState(() {});
                                  },
                                ),
                            ],
                          ),
                        ),
                      ),
                    const SizedBox(height: 12),
                    TallySoftButton(
                      compact: true,
                      onPressed: () => Navigator.pop(sheetCtx),
                      child: const Text('完成'),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _openCurrencyPickerSheet(List<Currency> currencies) async {
    if (type == RecordType.transfer ||
        (_isQuickDebtOrDepositMode &&
            _resolveActiveQuickTargetDebt() != null)) {
      return;
    }
    _unfocusOsKeyboardFields();
    final ac = _currencyOf(assetId);
    final String? chosen;
    if (DesktopAdaptive.useCenteredModalDialog(context)) {
      chosen = await showDialog<String>(
        context: context,
        builder: (dialogCtx) {
          final cs = Theme.of(dialogCtx).colorScheme;
          return Dialog(
            key: const Key('desktop-currency-picker-dialog'),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
            ),
            clipBehavior: Clip.antiAlias,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420, maxHeight: 520),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 14, 10, 10),
                    child: Row(
                      children: [
                        Text(
                          '选择记账币种',
                          style: Theme.of(dialogCtx).textTheme.titleMedium
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        const Spacer(),
                        CloseButton(
                          onPressed: () => Navigator.of(dialogCtx).pop(),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 4),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 6,
                      ),
                      children: [
                        ListTile(
                          key: const Key('currency-option-follow-account'),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                          leading: CircleAvatar(
                            radius: 15,
                            backgroundColor: cs.primaryContainer,
                            child: Icon(
                              Icons.account_balance_wallet_outlined,
                              size: 15,
                              color: cs.onPrimaryContainer,
                            ),
                          ),
                          title: Text('跟随账户币种（当前：$ac）'),
                          subtitle: const Text(
                            '切换资产账户时自动同步该账户币种',
                            style: TextStyle(fontSize: 12),
                          ),
                          trailing: sourceCurrency == null
                              ? Icon(Icons.check_rounded, color: cs.primary)
                              : null,
                          onTap: () => Navigator.of(
                            dialogCtx,
                          ).pop(_followAccountCurrencySentinel),
                        ),
                        const SizedBox(height: 4),
                        for (final c in currencies)
                          ListTile(
                            key: Key('currency-option-${c.code}'),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                            leading: CircleAvatar(
                              radius: 15,
                              backgroundColor: cs.secondaryContainer,
                              child: Text(
                                c.symbol,
                                style: TextStyle(
                                  fontSize: 13,
                                  color: cs.onSecondaryContainer,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            title: Text('${c.code} · ${c.name}'),
                            trailing: sourceCurrency == c.code
                                ? Icon(Icons.check_rounded, color: cs.primary)
                                : null,
                            onTap: () => Navigator.of(dialogCtx).pop(c.code),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );
    } else {
      chosen = await showModalBottomSheet<String>(
        context: context,
        useRootNavigator: true,
        showDragHandle: true,
        isScrollControlled: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        sheetAnimationStyle: AnimationStyle.noAnimation,
        builder: (sheetCtx) {
          final cs = Theme.of(sheetCtx).colorScheme;
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.65,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Text(
                      '选择记账币种',
                      style: Theme.of(sheetCtx).textTheme.titleMedium,
                    ),
                  ),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        ListTile(
                          key: const Key('currency-option-follow-account'),
                          leading: CircleAvatar(
                            radius: 15,
                            backgroundColor: cs.primaryContainer,
                            child: Icon(
                              Icons.account_balance_wallet_outlined,
                              size: 15,
                              color: cs.onPrimaryContainer,
                            ),
                          ),
                          title: Text('跟随账户币种（当前：$ac）'),
                          subtitle: const Text(
                            '切换资产账户时自动同步该账户币种',
                            style: TextStyle(fontSize: 12),
                          ),
                          trailing: sourceCurrency == null
                              ? Icon(Icons.check_rounded, color: cs.primary)
                              : null,
                          onTap: () => Navigator.pop(
                            sheetCtx,
                            _followAccountCurrencySentinel,
                          ),
                        ),
                        const SizedBox(height: 4),
                        for (final c in currencies)
                          ListTile(
                            key: Key('currency-option-${c.code}'),
                            leading: CircleAvatar(
                              radius: 15,
                              backgroundColor: cs.secondaryContainer,
                              child: Text(
                                c.symbol,
                                style: TextStyle(
                                  fontSize: 13,
                                  color: cs.onSecondaryContainer,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            title: Text('${c.code} · ${c.name}'),
                            trailing: sourceCurrency == c.code
                                ? Icon(Icons.check_rounded, color: cs.primary)
                                : null,
                            onTap: () => Navigator.pop(sheetCtx, c.code),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );
    }
    if (!mounted) return;
    if (chosen != null) {
      setState(() {
        sourceCurrency = chosen == _followAccountCurrencySentinel
            ? null
            : chosen;
        convertedEdited = false;
        _autoConvert();
      });
    }
    _focusDesktopAmountIfIdle();
  }

  @override
  Widget build(BuildContext context) {
    _cachedDatabase = ref.watch(databaseProvider).value ?? _cachedDatabase;
    _cachedAttachmentsDirOverride = ref.watch(
      attachmentDirectoryOverrideProvider,
    );
    _cachedAttachmentService =
        ref.watch(billAttachmentServiceProvider).value ??
        _cachedAttachmentService;

    final bookId = editing
        ? (original?.accountBookId ?? _resolvedBookId)
        : (_copiedSourceBookId != null && !_bookSwitchedInSession
              ? _copiedSourceBookId
              : (ref.watch(currentBookIdProvider).value ?? _resolvedBookId));
    final categoriesAsync = bookId == null
        ? null
        : ref.watch(categoriesProvider(bookId));
    final categoriesLoaded =
        bookId != null &&
        ((categoriesAsync?.hasValue ?? false) ||
            bookId == _initialCategoriesBookId);
    final categories = bookId == null
        ? const <RecordCategory>[]
        : (categoriesAsync?.value ??
              (bookId == _initialCategoriesBookId
                  ? _initialCategories
                  : const <RecordCategory>[]));
    final allTagsAsync = ref.watch(tagsProvider);
    final rawAssets = ref.watch(assetsProvider).value ?? _initialAssets;
    final rawAssetBooks =
        ref.watch(assetBooksProvider).value ?? _initialAssetBooks;
    final assetBookBindings = _buildAssetBookBindings(rawAssetBooks);
    final preservedEditAssetIds = <int>{
      if (editing && original != null) ...[
        if (original!.assetId != noRef) original!.assetId,
        if (original!.fromAssetId != noRef) original!.fromAssetId,
        if (original!.toAssetId != noRef) original!.toAssetId,
      ],
    };
    final assets = rawAssets.where((a) {
      if (preservedEditAssetIds.contains(a.id)) {
        return a.type != AssetType.debt;
      }
      return a.status == AssetStatus.active &&
          a.type != AssetType.debt &&
          _isAssetVisibleInBook(a.id, bookId, assetBookBindings);
    }).toList();
    final tags = (ref.watch(activeTagsProvider).value ?? const <Tag>[])
        .where((t) => t.parent != 1)
        .toList();
    final currencies =
        [...(ref.watch(currenciesProvider).value ?? const <Currency>[])]..sort(
          (a, b) => a.code == b.code
              ? 0
              : a.code == baseCurrency
              ? -1
              : b.code == baseCurrency
              ? 1
              : a.code.compareTo(b.code),
        );
    ref.watch(rateTableProvider);
    final diyConfig =
        ref.watch(diyToolbarConfigProvider).value ??
        DiyToolbarConfig.defaults();
    final effectiveDefaultAccountId = editing
        ? noRef
        : _computeEffectiveDefaultAccountId(
            config: diyConfig,
            bookId: bookId,
            assets: rawAssets,
            assetBookBindings: assetBookBindings,
          );

    void reconcileCreateModeAccountsFromLiveCatalog({
      required List<Asset> latestAssets,
      required List<AssetBook> latestAssetBooks,
      int? latestBookId,
      DiyToolbarConfig? prevConfig,
      DiyToolbarConfig? latestConfig,
    }) {
      if (loading || editing) return;
      final currentBookId =
          latestBookId ??
          original?.accountBookId ??
          (_copiedSourceBookId != null && !_bookSwitchedInSession
              ? _copiedSourceBookId
              : (ref.read(currentBookIdProvider).value ?? _resolvedBookId));
      final latestBindings = _buildAssetBookBindings(latestAssetBooks);
      final currentCfg =
          latestConfig ??
          ref.read(diyToolbarConfigProvider).value ??
          DiyToolbarConfig.defaults();
      final prevEffective = prevConfig == null
          ? null
          : _computeEffectiveDefaultAccountId(
              config: prevConfig,
              bookId: currentBookId,
              assets: latestAssets,
              assetBookBindings: latestBindings,
            );
      _initialAssets = latestAssets;
      _initialAssetBooks = latestAssetBooks;
      final reconciled = _computeReconciledCreateModeAccounts(
        bookId: currentBookId,
        latestAssets: latestAssets,
        latestBindings: latestBindings,
        latestConfig: currentCfg,
        previousEffectiveDefaultId: prevEffective,
        previousAutoLinkEnabled: prevConfig?.isEnabled(
          DiyToolbarAction.autoLinkCategoryAccount,
        ),
      );
      if (reconciled.changed) {
        setState(() {
          final prevAc = _currencyOf(assetId);
          final nextAc = _currencyOf(reconciled.assetId);
          assetId = reconciled.assetId;
          fromAssetId = reconciled.fromAssetId;
          toAssetId = reconciled.toAssetId;
          _assetAutoLinked = reconciled.assetAutoLinked;
          if (_preservingLoadedConversion || prevAc != nextAc) {
            _preservingLoadedConversion = false;
            convertedEdited = false;
          }
          _autoConvert();
        });
      } else {
        _assetAutoLinked = reconciled.assetAutoLinked;
      }
    }

    ref.listen<AsyncValue<List<Asset>>>(assetsProvider, (_, next) {
      if (!next.hasValue) return;
      reconcileCreateModeAccountsFromLiveCatalog(
        latestAssets: next.value!,
        latestAssetBooks:
            ref.read(assetBooksProvider).value ?? _initialAssetBooks,
      );
    });

    ref.listen<AsyncValue<List<AssetBook>>>(assetBooksProvider, (_, next) {
      if (!next.hasValue) return;
      reconcileCreateModeAccountsFromLiveCatalog(
        latestAssets: ref.read(assetsProvider).value ?? _initialAssets,
        latestAssetBooks: next.value!,
      );
    });

    ref.listen<AsyncValue<int>>(currentBookIdProvider, (prev, next) {
      if (editing || !next.hasValue) return;
      final int nextBookId = next.value!;
      if (_copiedSourceBookId != null &&
          !_bookSwitchedInSession &&
          (prev?.hasValue != true || prev!.value == nextBookId)) {
        return;
      }
      final switchedBook =
          _resolvedBookId != null && _resolvedBookId != nextBookId;
      _resolvedBookId = nextBookId;
      if (switchedBook) {
        _bookSwitchedInSession = true;
        _categoryHistoryLoadSeq++;
        _categoryHistoryBookId = null;
        _categoryRecentAccountIds = const <int, List<int>>{};
        final nextCats =
            ref.read(categoriesProvider(nextBookId)).value ??
            const <RecordCategory>[];
        final autoFirst =
            !_isNonCategoryMode &&
            diyConfig.isEnabled(DiyToolbarAction.autoSelectFirstCategory);
        final fallback = autoFirst
            ? _firstTopCategoryForType(type, nextCats)
            : null;
        setState(() {
          categoryId = fallback?.id;
          parentCatId = fallback?.id;
          _userTouchedCategory = false;
          _remarksShowAllScope = false;
          if (!_userTouchedExcludeBudget) {
            excludeBudget = fallback == null
                ? false
                : categoryDefaultsExcludeBudget(fallback);
          }
        });
        if (diyConfig.isEnabled(DiyToolbarAction.autoLinkCategoryAccount)) {
          unawaited(
            _refreshCategoryAccountHistoryAsync(
              nextBookId,
              applyIfCategorySelected: true,
            ),
          );
        }
      }
      reconcileCreateModeAccountsFromLiveCatalog(
        latestAssets: ref.read(assetsProvider).value ?? _initialAssets,
        latestAssetBooks:
            ref.read(assetBooksProvider).value ?? _initialAssetBooks,
        latestBookId: next.value,
      );
    });

    if (editing && widget.recordId != null) {
      ref.listen<AsyncValue<LedgerRecord?>>(recordProvider(widget.recordId!), (
        prev,
        next,
      ) {
        if (loading || busy || !next.hasValue) return;
        final latest = next.value;
        if (latest == null) {
          if (original != null) {
            setState(() {
              original = null;
              error = '账单不存在或已删除';
            });
          }
          return;
        }
        final prevOrig = original;
        if (prevOrig == null) return;
        if (latest.accountBookId != prevOrig.accountBookId) {
          final nextBookId = latest.accountBookId;
          final loadedNextCats = ref.read(categoriesProvider(nextBookId)).value;
          final wantCatType = _categoryTypeForRecordType(type);
          int? nextCatId = categoryId;
          int? nextParentCatId = parentCatId;
          if (type != RecordType.transfer) {
            if (!_userTouchedCategory &&
                latest.recordCatId != noRef &&
                latest.type == type) {
              nextCatId = latest.recordCatId;
              final matched = loadedNextCats
                  ?.where((c) => c.id == nextCatId && c.type == wantCatType)
                  .firstOrNull;
              if (loadedNextCats != null && matched == null) {
                nextCatId = null;
                nextParentCatId = null;
              } else if (matched != null) {
                nextParentCatId =
                    (matched.parentCatId != noRef && matched.parentCatId != -1)
                    ? matched.parentCatId
                    : matched.id;
              }
            } else if (loadedNextCats != null) {
              if (nextCatId != null &&
                  !loadedNextCats.any(
                    (c) => c.id == nextCatId && c.type == wantCatType,
                  )) {
                nextCatId = null;
                nextParentCatId = null;
              }
            } else {
              nextCatId = null;
              nextParentCatId = null;
            }
          }
          setState(() {
            original = latest;
            _resolvedBookId = nextBookId;
            categoryId = nextCatId;
            parentCatId = nextParentCatId;
            _userTouchedCategory = false;
            _remarksShowAllScope = false;
          });
        } else if (latest.recordCatId != prevOrig.recordCatId &&
            !_userTouchedCategory &&
            latest.type == type &&
            type != RecordType.transfer) {
          final wantCatType = _categoryTypeForRecordType(type);
          final nextCatId = latest.recordCatId == noRef
              ? null
              : latest.recordCatId;
          final matched = nextCatId == null
              ? null
              : categories
                    .where((c) => c.id == nextCatId && c.type == wantCatType)
                    .firstOrNull;
          final validInLoaded =
              nextCatId != null && (!categoriesLoaded || matched != null);
          final nextParentId = !validInLoaded
              ? null
              : (matched != null &&
                        matched.parentCatId != noRef &&
                        matched.parentCatId != -1
                    ? matched.parentCatId
                    : nextCatId);
          setState(() {
            original = latest;
            categoryId = validInLoaded ? nextCatId : null;
            parentCatId = nextParentId;
          });
        } else {
          original = latest;
        }
      });
    }

    ref.listen<AsyncValue<List<Tag>>>(tagsProvider, (_, next) {
      if (!next.hasValue || selectedTagIds.isEmpty) return;
      final validLeafIds = <String>{
        for (final t in next.value!)
          if (t.parent != 1) t.tagId,
      };
      if (selectedTagIds.any((id) => !validLeafIds.contains(id))) {
        setState(() {
          selectedTagIds.removeWhere((id) => !validLeafIds.contains(id));
        });
      }
    });

    ref.listen<AsyncValue<AppSettings>>(appSettingsProvider, (prev, next) {
      if (editing ||
          (widget.copyFromRecordId != null &&
              widget.copyFromRecordId!.trim().isNotEmpty) ||
          widget.initialType != null ||
          widget.initialTemplateId != null ||
          widget.initialCategory != null ||
          _userTouchedType ||
          _userTouchedCategory ||
          amount.text.isNotEmpty ||
          remark.text.isNotEmpty) {
        return;
      }
      if (prev?.hasValue == true || !next.hasValue) return;
      final nextDefaultType = next.value!.defaultRecordType;
      if (!allowedDefaultRecordTypes.contains(nextDefaultType) ||
          nextDefaultType == type) {
        return;
      }
      if (!loading) {
        _switchRecordTypeTo(
          nextDefaultType,
          categories: categories,
          diyConfig: diyConfig,
          effectiveDefaultAccountId: effectiveDefaultAccountId,
          markUserTouchedType: false,
        );
      } else {
        setState(() {
          type = nextDefaultType;
          if (type == RecordType.transfer &&
              fromAssetId == noRef &&
              widget.initialFrom == null &&
              widget.initialAsset != null) {
            fromAssetId = widget.initialAsset!;
            assetId = noRef;
          }
        });
      }
    });

    ref.listen<AsyncValue<DiyToolbarConfig>>(diyToolbarConfigProvider, (
      prev,
      next,
    ) {
      if (_inFlightStyleSaves == 0 && next.hasValue) {
        _localDatePickerStyle = null;
        _localTimePickerStyle = null;
      }
      final wasEnabled =
          prev?.value?.isEnabled(DiyToolbarAction.autoSelectFirstCategory) ??
          false;
      final nowEnabled =
          next.value?.isEnabled(DiyToolbarAction.autoSelectFirstCategory) ??
          false;
      if (!wasEnabled &&
          nowEnabled &&
          !loading &&
          !editing &&
          !_isNonCategoryMode &&
          categoryId == null &&
          !_userTouchedCategory) {
        final currentBookId =
            original?.accountBookId ??
            (_copiedSourceBookId != null && !_bookSwitchedInSession
                ? _copiedSourceBookId
                : (ref.read(currentBookIdProvider).value ?? _resolvedBookId));
        final currentCats = currentBookId == null
            ? const <RecordCategory>[]
            : (ref.read(categoriesProvider(currentBookId)).value ??
                  (currentBookId == _initialCategoriesBookId
                      ? _initialCategories
                      : const <RecordCategory>[]));
        final first = _firstTopCategoryForType(type, currentCats);
        if (first != null) {
          final latestAssets = ref.read(assetsProvider).value ?? _initialAssets;
          final latestBindings = _buildAssetBookBindings(
            ref.read(assetBooksProvider).value ?? _initialAssetBooks,
          );
          final latestCfg = next.value ?? DiyToolbarConfig.defaults();
          setState(() {
            categoryId = first.id;
            parentCatId = first.id;
            _remarksShowAllScope = false;
            if (!_userTouchedExcludeBudget) {
              excludeBudget = categoryDefaultsExcludeBudget(first);
            }
            _syncAssetForCategory(
              first.id,
              bookId: currentBookId,
              diyConfig: latestCfg,
              assets: latestAssets,
              assetBookBindings: latestBindings,
            );
          });
        }
      }
      final wasAutoLink =
          prev?.value?.isEnabled(DiyToolbarAction.autoLinkCategoryAccount) ??
          false;
      final nowAutoLink =
          next.value?.isEnabled(DiyToolbarAction.autoLinkCategoryAccount) ??
          false;
      if (wasAutoLink && !nowAutoLink && !editing) {
        _categoryHistoryLoadSeq++;
        _categoryHistoryBookId = null;
        _categoryRecentAccountIds = const <int, List<int>>{};
      }
      if (!wasAutoLink && nowAutoLink && !loading && !editing) {
        final currentBookId =
            (_copiedSourceBookId != null && !_bookSwitchedInSession)
            ? _copiedSourceBookId
            : (ref.read(currentBookIdProvider).value ?? _resolvedBookId);
        if (currentBookId != null) {
          unawaited(
            _refreshCategoryAccountHistoryAsync(
              currentBookId,
              applyIfCategorySelected: true,
            ),
          );
        }
      }
      if (!loading && !editing && next.hasValue) {
        reconcileCreateModeAccountsFromLiveCatalog(
          latestAssets: ref.read(assetsProvider).value ?? _initialAssets,
          latestAssetBooks:
              ref.read(assetBooksProvider).value ?? _initialAssetBooks,
          prevConfig: prev?.value,
          latestConfig: next.value!,
        );
      }
    });

    final wantCategoryType = _categoryTypeForRecordType(type);
    if (!loading && !_isNonCategoryMode && categoriesLoaded) {
      final matchedCategory = categoryId == null
          ? null
          : categories
                .where((c) => c.id == categoryId && c.type == wantCategoryType)
                .firstOrNull;
      if (categoryId != null && matchedCategory == null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || loading || _isNonCategoryMode) return;
          final curWant = _categoryTypeForRecordType(type);
          if (categoryId == null ||
              categories.any((c) => c.id == categoryId && c.type == curWant)) {
            return;
          }
          final autoFirst =
              !editing &&
              diyConfig.isEnabled(DiyToolbarAction.autoSelectFirstCategory);
          final fallback = autoFirst
              ? _firstTopCategoryForType(type, categories)
              : null;
          setState(() {
            categoryId = fallback?.id;
            parentCatId = fallback?.id;
            _userTouchedCategory = false;
            if (!_userTouchedExcludeBudget) {
              excludeBudget = fallback == null
                  ? false
                  : categoryDefaultsExcludeBudget(fallback);
            }
            if (!editing) {
              _syncAssetForCategory(
                fallback?.id,
                bookId: bookId,
                diyConfig: diyConfig,
                assets: rawAssets,
                assetBookBindings: assetBookBindings,
                effectiveDefaultAccountId: effectiveDefaultAccountId,
              );
            }
          });
        });
      } else if (matchedCategory != null) {
        final expectedParentId =
            (matchedCategory.parentCatId != noRef &&
                matchedCategory.parentCatId != -1)
            ? matchedCategory.parentCatId
            : matchedCategory.id;
        if (parentCatId != expectedParentId) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || loading || _isNonCategoryMode) return;
            final curWant = _categoryTypeForRecordType(type);
            final curMatched = categoryId == null
                ? null
                : categories
                      .where((c) => c.id == categoryId && c.type == curWant)
                      .firstOrNull;
            if (curMatched == null) return;
            final nextParent =
                (curMatched.parentCatId != noRef &&
                    curMatched.parentCatId != -1)
                ? curMatched.parentCatId
                : curMatched.id;
            if (parentCatId != nextParent) {
              setState(() => parentCatId = nextParent);
            }
          });
        }
      } else if (!editing &&
          categoryId == null &&
          !_userTouchedCategory &&
          (widget.initialCategory == null || _bookSwitchedInSession) &&
          diyConfig.isEnabled(DiyToolbarAction.autoSelectFirstCategory)) {
        final fallbackFirst = _firstTopCategoryForType(type, categories);
        if (fallbackFirst != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted ||
                loading ||
                editing ||
                _isNonCategoryMode ||
                categoryId != null ||
                _userTouchedCategory) {
              return;
            }
            final first = _firstTopCategoryForType(type, categories);
            if (first == null) return;
            setState(() {
              categoryId = first.id;
              parentCatId = first.id;
              if (!_userTouchedExcludeBudget) {
                excludeBudget = categoryDefaultsExcludeBudget(first);
              }
              _syncAssetForCategory(
                first.id,
                bookId: bookId,
                diyConfig: diyConfig,
                assets: rawAssets,
                assetBookBindings: assetBookBindings,
                effectiveDefaultAccountId: effectiveDefaultAccountId,
              );
            });
          });
        }
      }
    }

    if (!loading && allTagsAsync.hasValue && selectedTagIds.isNotEmpty) {
      final validLeafIds = <String>{
        for (final t in allTagsAsync.value!)
          if (t.parent != 1) t.tagId,
      };
      if (selectedTagIds.any((id) => !validLeafIds.contains(id))) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || loading || selectedTagIds.isEmpty) return;
          if (selectedTagIds.any((id) => !validLeafIds.contains(id))) {
            setState(() {
              selectedTagIds.removeWhere((id) => !validLeafIds.contains(id));
            });
          }
        });
      }
    }

    if (!loading && !editing) {
      final hasStaleHeldAsset =
          (assetId != noRef && !assets.any((a) => a.id == assetId)) ||
          (fromAssetId != noRef && !assets.any((a) => a.id == fromAssetId)) ||
          (toAssetId != noRef && !assets.any((a) => a.id == toAssetId));
      if (hasStaleHeldAsset) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || loading || editing) return;
          reconcileCreateModeAccountsFromLiveCatalog(
            latestAssets: ref.read(assetsProvider).value ?? _initialAssets,
            latestAssetBooks:
                ref.read(assetBooksProvider).value ?? _initialAssetBooks,
          );
        });
      }
    }

    final isDesktop = DesktopAdaptive.isDesktop(context);
    final embeddedInDialog = _isEmbeddedInDesktopDialog;
    final canSubmit = !busy && !loading && (!editing || original != null);
    final canPopRoute =
        embeddedInDialog ||
        (GoRouter.maybeOf(context)?.canPop() ?? false) ||
        Navigator.of(context).canPop();

    if (isDesktop && !loading) {
      _ensureInitialDesktopFocusScheduled();
    }

    Widget buildEditorContent() {
      final column = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Zone 1: Compact Type Bar (primary tabs + secondary pills)
          _buildTypeSwitcherBar(
            context,
            categories: categories,
            diyConfig: diyConfig,
            effectiveDefaultAccountId: effectiveDefaultAccountId,
          ),
          // Zone 2 + Zone 3: Scrollable middle zone + unified bottom dock & slot
          Expanded(
            child: LayoutBuilder(
              builder: (context, areaConstraints) {
                return _buildMiddleAndBottomZones(
                  context,
                  areaConstraints: areaConstraints,
                  bookId: bookId,
                  categories: categories,
                  assets: assets,
                  tags: tags,
                  currencies: currencies,
                  diyConfig: diyConfig,
                  effectiveDefaultAccountId: effectiveDefaultAccountId,
                  canSubmit: canSubmit,
                );
              },
            ),
          ),
        ],
      );
      if (isDesktop && embeddedInDialog) {
        return column;
      }
      return Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: isDesktop ? 620 : 680),
          child: column,
        ),
      );
    }

    final showModalClose =
        embeddedInDialog || isCenteredModalPopupRoute(context);

    final scaffold = Scaffold(
      resizeToAvoidBottomInset: false,
      appBar: AppBar(
        toolbarHeight: 48,
        automaticallyImplyLeading: false,
        leading: (canPopRoute && !showModalClose)
            ? BackButton(onPressed: busy ? null : _closeEditor)
            : null,
        title: Text(editing ? '编辑账单' : '记一笔'),
        actions: [
          if (!editing && diyConfig.isEnabled(DiyToolbarAction.templates))
            IconButton(
              key: const Key('editor-templates-btn'),
              tooltip: '账单模板',
              icon: const Icon(Icons.bookmarks_outlined, size: 21),
              onPressed: busy ? null : _openTemplatesManager,
            ),
          if (!editing)
            IconButton(
              key: const Key('record_editor_smart_fill_button'),
              visualDensity: VisualDensity.compact,
              tooltip: '智能识账速填',
              icon: const Icon(Icons.auto_awesome_outlined, size: 21),
              onPressed: busy ? null : _openSmartQuickPrefill,
            ),
          IconButton(
            key: const Key('editor-diy-toolbar-btn'),
            tooltip: '记账偏好',
            icon: const Icon(Icons.tune, size: 21),
            onPressed: busy
                ? null
                : () {
                    if (_isDesktopActive) {
                      unawaited(
                        pushDesktopModalOrMaterialRoute<void>(
                          context,
                          maxWidth: 760,
                          maxHeight: 700,
                          child: const DiyToolbarSettingsPage(),
                        ),
                      );
                    } else if (!_isImperativeDialogRoute &&
                        GoRouter.maybeOf(context) != null) {
                      unawaited(context.push('/settings/diy-toolbar'));
                    } else {
                      unawaited(
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const DiyToolbarSettingsPage(),
                          ),
                        ),
                      );
                    }
                  },
          ),
          IconButton(
            key: const Key('editor-quick-save-btn'),
            tooltip: '保存',
            icon: const Icon(Icons.check_rounded, size: 22),
            onPressed: canSubmit
                ? () => unawaited(_save(stayAndReset: false))
                : null,
          ),
          if (canPopRoute && showModalClose) ...[
            const SizedBox(width: 6),
            Container(
              width: 1,
              height: 18,
              color: Theme.of(
                context,
              ).colorScheme.outlineVariant.withValues(alpha: 0.45),
            ),
            const SizedBox(width: 6),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: CloseButton(
                key: const Key('desktop-editor-close-btn'),
                onPressed: busy ? null : _closeEditor,
              ),
            ),
          ],
        ],
      ),
      body: loading ? const Loading() : buildEditorContent(),
    );

    return PopScope(
      canPop:
          !busy && (isDesktop || _panelMode == _BottomPanelMode.customKeypad),
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) {
          if (result == null) {
            _cleanupSessionStagedImages(canReadProviders: true);
          }
        } else if (!busy && !isDesktop) {
          _activateCustomKeypad();
        }
      },
      child: (isDesktop || showModalClose)
          ? Focus(
              focusNode: _desktopScopeFocus,
              autofocus: !isDesktop && showModalClose,
              child: scaffold,
            )
          : scaffold,
    );
  }

  int _countVisibleToolbarPills(
    DiyToolbarConfig diyConfig,
    List<Currency> currencies,
  ) {
    var count = 1 + (type != RecordType.transfer ? 1 : 0);
    if (_isQuickDebtOrDepositMode) {
      for (final item in diyConfig.items) {
        if (item.action == DiyToolbarAction.discount &&
            _isQuickDebtRepay &&
            (item.enabled || discount.text.trim().isNotEmpty)) {
          count++;
        } else if (item.action == DiyToolbarAction.currency &&
            _resolveActiveQuickTargetDebt() == null) {
          final acctCurr = _currencyOf(assetId);
          final (sc, _) = _currencies();
          if ((item.enabled && currencies.length > 1) ||
              (sourceCurrency != null && sc != acctCurr)) {
            count++;
          }
        }
      }
      return count;
    }
    for (final item in diyConfig.items) {
      switch (item.action) {
        case DiyToolbarAction.tags:
          if (item.enabled || selectedTagIds.isNotEmpty) count++;
        case DiyToolbarAction.discount:
          if ((type == RecordType.expense ||
                  type == RecordType.income ||
                  type == RecordType.transfer) &&
              (item.enabled || discount.text.trim().isNotEmpty)) {
            count++;
          }
        case DiyToolbarAction.images:
          if (item.enabled || imageNames.isNotEmpty) count++;
        case DiyToolbarAction.location:
          if (item.enabled || (location != null && !location!.isEmpty)) {
            count++;
          }
        case DiyToolbarAction.currency:
          if (type != RecordType.transfer) {
            final (sc, acctCurr) = _currencies();
            if ((item.enabled && currencies.length > 1) ||
                (sourceCurrency != null && sc != acctCurr)) {
              count++;
            }
          }
        case DiyToolbarAction.excludeExIn:
          if (type != RecordType.transfer && (item.enabled || excludeExIn)) {
            count++;
          }
        case DiyToolbarAction.excludeBudget:
          if (type != RecordType.transfer && (item.enabled || excludeBudget)) {
            count++;
          }
        case DiyToolbarAction.templates:
        case DiyToolbarAction.frequentRemarks:
        case DiyToolbarAction.keypadMultiplyDivide:
        case DiyToolbarAction.autoSelectFirstCategory:
        case DiyToolbarAction.autoLinkCategoryAccount:
          break;
      }
    }
    return count;
  }

  Widget _buildMiddleAndBottomZones(
    BuildContext context, {
    required BoxConstraints areaConstraints,
    required int? bookId,
    required List<RecordCategory> categories,
    required List<Asset> assets,
    required List<Tag> tags,
    required List<Currency> currencies,
    required DiyToolbarConfig diyConfig,
    required int effectiveDefaultAccountId,
    required bool canSubmit,
  }) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final mediaQuery = MediaQuery.of(context);
    final trayColor = isDark
        ? cs.surfaceContainerLowest
        : cs.surfaceContainerLow;

    if (isDesktop) {
      final rawTextScale = MediaQuery.textScalerOf(context).scale(1.0);
      final textScale = rawTextScale.clamp(1.0, 2.0);
      final scaleDelta = textScale - 1.0;
      final compactViewport = areaConstraints.maxHeight < 580.0;
      final minMiddleZoneHeight = areaConstraints.maxHeight < 260.0
          ? (areaConstraints.maxHeight * 0.45).clamp(0.0, 120.0)
          : (compactViewport
                ? (scaleDelta > 0.05 ? 124.0 : 132.0)
                : math.min(
                    186.0,
                    math.max(146.0, areaConstraints.maxHeight * 0.26),
                  ));
      final maxDockHeight = math.max(
        0.0,
        areaConstraints.maxHeight - minMiddleZoneHeight,
      );

      final (sc, ac) = _currencies();
      final isExpenseSideBudgetType =
          type == RecordType.expense ||
          type == RecordType.reimbursable ||
          type == RecordType.advanceExpense;
      final isIncomeSideBudgetType =
          type == RecordType.income || type == RecordType.advanceIncome;
      final showBudgetHint =
          bookId != null &&
          !excludeBudget &&
          (isExpenseSideBudgetType ||
              (isIncomeSideBudgetType && categoryId != null));
      final showAttachments =
          !_isQuickDebtOrDepositMode &&
          (_attachmentsExpanded || imageNames.isNotEmpty) &&
          (diyConfig.isEnabled(DiyToolbarAction.images) ||
              imageNames.isNotEmpty);
      final pillCount = _countVisibleToolbarPills(diyConfig, currencies);
      final innerWidth = math.max(200.0, areaConstraints.maxWidth - 24.0);
      final avgPillWidth = 78.0 * textScale;
      final pillRows = pillCount <= 1
          ? 1
          : ((pillCount * avgPillWidth) / innerWidth).ceil().clamp(1, 4);
      final singlePillHeight = scaleDelta > 0.02
          ? math.max(24.0, (7.0 + 17.5 * textScale).ceilToDouble())
          : 24.0;
      final minPillToolbarVisibleHeight = math.max(
        30.0,
        singlePillHeight + 6.0,
      );

      final summaryAmountReserve =
          43.0 +
          28.0 * scaleDelta +
          (hasPendingOperator(amount.text) ? 15.0 * textScale + 2.0 : 0.0) +
          (sc != ac ? 17.0 * textScale + 2.0 : 0.0);
      final budgetBannerReserve = showBudgetHint
          ? (12.0 + 18.0 * textScale)
          : 0.0;
      final savedBannerReserve = (_savedAndResetBanner && error == null)
          ? (26.0 + 16.0 * scaleDelta)
          : 0.0;
      double errorBannerReserve = 0.0;
      if (error != null) {
        final errorAvailW = math.max(120.0, areaConstraints.maxWidth - 68.0);
        final estErrorW = error!.runes.length * 12.5 * textScale;
        final isTwoLineError =
            error!.contains('\n') || estErrorW > errorAvailW * 0.80;
        errorBannerReserve = isTwoLineError
            ? (14.0 + 36.0 * textScale)
            : (12.0 + 18.0 * textScale);
      }
      final remarkRowReserve =
          (scaleDelta > 0.02
              ? (20.0 + 18.0 * textScale).ceilToDouble()
              : 38.0) +
          6.0;

      final showRemarksActionBtn =
          diyConfig.isEnabled(DiyToolbarAction.frequentRemarks) &&
          !_isNonCategoryMode;
      final compactActionBar = areaConstraints.maxWidth < 550.0 * textScale;
      final estLeftActionW =
          (41.0 + 39.0 * textScale) +
          (showRemarksActionBtn ? (47.0 + 52.0 * textScale) : 0.0);
      final estRightActionW = compactActionBar
          ? (60.0 + 70.0 * textScale)
          : (60.0 + 220.0 * textScale);
      final actionBarInnerW = math.max(120.0, areaConstraints.maxWidth - 24.0);
      final actionBarWraps =
          (estLeftActionW + 8.0 + estRightActionW) > actionBarInnerW * 0.94;
      final singleActionRowH = scaleDelta > 0.02
          ? math.max(34.0, (14.0 + 19.0 * textScale).ceilToDouble())
          : 34.0;
      final actionBarReserve = actionBarWraps
          ? (15.0 + singleActionRowH * 2.0 + 6.0)
          : (15.0 + singleActionRowH);

      final pinnedDockReserve =
          summaryAmountReserve +
          budgetBannerReserve +
          savedBannerReserve +
          errorBannerReserve +
          remarkRowReserve +
          actionBarReserve +
          (scaleDelta > 0.02 ? 4.0 * scaleDelta : 0.0);
      final pillAndAttachmentReserve =
          (pillRows * singlePillHeight + (pillRows - 1) * 4.0 + 6.0) +
          (showAttachments ? 72.0 : 0.0);
      final idealAvailableForPanel = math.max(
        0.0,
        maxDockHeight - pinnedDockReserve - pillAndAttachmentReserve,
      );
      final hardMaxPanelHeight = math.max(
        0.0,
        maxDockHeight - pinnedDockReserve - minPillToolbarVisibleHeight,
      );

      double? desktopKeypadKeyHeight;
      double desktopPanelSlotHeight = 0.0;
      if (_desktopKeypadExpanded) {
        final maxKeyH = compactViewport
            ? 40.0
            : RecordCustomKeypad.desktopDefaultKeyRowHeight;
        final minStandardPanelH =
            RecordCustomKeypad.desktopPanelHeightForKeyHeight(
              RecordCustomKeypad.desktopMinKeyRowHeight,
            );
        if (idealAvailableForPanel >= minStandardPanelH) {
          desktopKeypadKeyHeight = RecordCustomKeypad.resolveDesktopKeyHeight(
            idealAvailableForPanel,
            maxKeyHeight: maxKeyH,
            minKeyHeight: RecordCustomKeypad.desktopMinKeyRowHeight,
          );
        } else {
          final targetPanelAvail = idealAvailableForPanel > 0
              ? idealAvailableForPanel
              : hardMaxPanelHeight;
          final safeMinKeyH = math.min(
            22.0,
            math.max(18.0, (hardMaxPanelHeight - 25.0) / 4.0),
          );
          desktopKeypadKeyHeight = RecordCustomKeypad.resolveDesktopKeyHeight(
            targetPanelAvail,
            maxKeyHeight: maxKeyH,
            minKeyHeight: safeMinKeyH,
          );
        }
        desktopPanelSlotHeight = math.min(
          RecordCustomKeypad.desktopPanelHeightForKeyHeight(
            desktopKeypadKeyHeight,
          ),
          hardMaxPanelHeight,
        );
      } else if (_desktopRemarksExpanded && !_isNonCategoryMode) {
        desktopPanelSlotHeight = math.min(
          compactViewport ? 156.0 : 184.0,
          hardMaxPanelHeight,
        );
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: _buildScrollableMiddleZone(
              context,
              bookId: bookId,
              categories: categories,
              assets: assets,
              diyConfig: diyConfig,
              effectiveDefaultAccountId: effectiveDefaultAccountId,
            ),
          ),
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxDockHeight),
            child: _buildBottomDock(
              context,
              bookId: bookId,
              categories: categories,
              assets: assets,
              tags: tags,
              currencies: currencies,
              diyConfig: diyConfig,
              canSubmit: canSubmit,
              panelSlotHeight: desktopPanelSlotHeight,
              desktopKeypadKeyHeight: desktopKeypadKeyHeight,
              bottomSafePadding: 0.0,
            ),
          ),
        ],
      );
    }

    final imeHeight = mediaQuery.viewInsets.bottom;
    final basePanelHeight =
        RecordCustomKeypad.panelHeight + mediaQuery.padding.bottom;
    final rawTargetSlotHeight = math.max(basePanelHeight, imeHeight);

    final double minMiddleHeight;
    if (areaConstraints.maxHeight >= 240.0) {
      final baseMinMiddle = (areaConstraints.maxHeight * 0.22).clamp(
        84.0,
        132.0,
      );
      minMiddleHeight = imeHeight > 0
          ? math.min(
              baseMinMiddle,
              math.max(84.0, areaConstraints.maxHeight - imeHeight - 112.0),
            )
          : baseMinMiddle;
    } else {
      minMiddleHeight = math
          .max(48.0, areaConstraints.maxHeight * 0.30)
          .clamp(0.0, areaConstraints.maxHeight * 0.45);
    }
    final maxBottomHeight = math.max(
      0.0,
      areaConstraints.maxHeight - minMiddleHeight,
    );

    final minDockHeaderReserve = math.min(112.0, maxBottomHeight * 0.48);
    final maxAllowedSlotHeight = math.max(
      0.0,
      maxBottomHeight - minDockHeaderReserve,
    );
    final targetSlotHeight = math.min(
      rawTargetSlotHeight,
      maxAllowedSlotHeight,
    );
    final panelSlotHeight = math.min(basePanelHeight, targetSlotHeight);
    final extraImeSpacer = math.max(0.0, targetSlotHeight - panelSlotHeight);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: _buildScrollableMiddleZone(
            context,
            bookId: bookId,
            categories: categories,
            assets: assets,
            diyConfig: diyConfig,
            effectiveDefaultAccountId: effectiveDefaultAccountId,
          ),
        ),
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxBottomHeight),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Flexible(
                fit: FlexFit.loose,
                child: _buildBottomDock(
                  context,
                  bookId: bookId,
                  categories: categories,
                  assets: assets,
                  tags: tags,
                  currencies: currencies,
                  diyConfig: diyConfig,
                  canSubmit: canSubmit,
                  panelSlotHeight: panelSlotHeight,
                  bottomSafePadding: mediaQuery.padding.bottom,
                ),
              ),
              if (_panelMode == _BottomPanelMode.osKeyboard)
                Container(
                  key: const Key('editor-bottom-panel-slot'),
                  height: targetSlotHeight,
                  color: trayColor,
                )
              else if (extraImeSpacer > 0)
                Container(height: extraImeSpacer, color: trayColor),
            ],
          ),
        ),
      ],
    );
  }

  void _switchRecordTypeTo(
    int nextType, {
    required List<RecordCategory> categories,
    required DiyToolbarConfig diyConfig,
    required int effectiveDefaultAccountId,
    bool markUserTouchedType = true,
  }) {
    if (busy || editing || type == nextType) return;
    if (nextType != RecordType.transfer) {
      if (_feeFocus.hasFocus) _feeFocus.unfocus();
    }
    if (nextType != kQuickEditorTypeDebt &&
        nextType != kQuickEditorTypeDeposit) {
      if (_quickTargetNameFocus.hasFocus) _quickTargetNameFocus.unfocus();
    }
    final prevType = type;
    final currentBookId =
        (_copiedSourceBookId != null && !_bookSwitchedInSession)
        ? _copiedSourceBookId
        : (ref.read(currentBookIdProvider).value ?? _resolvedBookId);
    final currentRawAssets = ref.read(assetsProvider).value ?? _initialAssets;
    final currentBindings = _buildAssetBookBindings(
      ref.read(assetBooksProvider).value ?? _initialAssetBooks,
    );
    setState(() {
      type = nextType;
      if (markUserTouchedType) {
        _userTouchedType = true;
      }
      _userTouchedCategory = false;
      if (prevType == kQuickEditorTypeDebt ||
          nextType == kQuickEditorTypeDebt ||
          (nextType != RecordType.expense &&
              nextType != RecordType.income &&
              nextType != RecordType.transfer)) {
        discount.clear();
      }
      if (nextType == RecordType.transfer) {
        categoryId = null;
        parentCatId = null;
        sourceCurrency = null;
        _preservingLoadedConversion = false;
        convertedEdited = false;
        _desktopRemarksExpanded = false;
        if (_panelMode == _BottomPanelMode.frequentRemarks) {
          _panelMode = _BottomPanelMode.customKeypad;
        }
        if (!_userTouchedAsset && _assetAutoLinked) {
          assetId = effectiveDefaultAccountId;
          _assetAutoLinked = false;
        }
        if (!_userTouchedAsset && fromAssetId == noRef) {
          fromAssetId =
              (effectiveDefaultAccountId != noRef &&
                  effectiveDefaultAccountId != toAssetId)
              ? effectiveDefaultAccountId
              : noRef;
        }
      } else if (nextType == kQuickEditorTypeDebt ||
          nextType == kQuickEditorTypeDeposit) {
        categoryId = null;
        parentCatId = null;
        _preservingLoadedConversion = false;
        convertedEdited = false;
        _attachmentsExpanded = false;
        _desktopRemarksExpanded = false;
        if (_panelMode == _BottomPanelMode.frequentRemarks) {
          _panelMode = _BottomPanelMode.customKeypad;
        }
        if (!_userTouchedAsset && (_assetAutoLinked || assetId == noRef)) {
          _applyAutoAccountSelection(
            effectiveDefaultAccountId,
            autoLinked: false,
          );
        }
      } else {
        if (diyConfig.isEnabled(DiyToolbarAction.autoSelectFirstCategory)) {
          final first = _firstTopCategoryForType(nextType, categories);
          categoryId = first?.id;
          parentCatId = first?.id;
          _syncExcludeBudgetForCategory(first?.id, categories);
          _syncAssetForCategory(
            first?.id,
            bookId: currentBookId,
            diyConfig: diyConfig,
            assets: currentRawAssets,
            assetBookBindings: currentBindings,
            effectiveDefaultAccountId: effectiveDefaultAccountId,
          );
        } else {
          categoryId = null;
          parentCatId = null;
          if (!_userTouchedExcludeBudget) {
            excludeBudget = false;
          }
          if (!_userTouchedAsset && (_assetAutoLinked || assetId == noRef)) {
            _applyAutoAccountSelection(
              effectiveDefaultAccountId,
              autoLinked: false,
            );
          }
        }
      }
      _remarksShowAllScope = false;
      _autoConvert();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final chipFinder = Key('type-$nextType');
      Element? targetElement;
      void visit(Element el) {
        if (targetElement != null) return;
        if (el.widget.key == chipFinder) {
          targetElement = el;
          return;
        }
        el.visitChildren(visit);
      }

      context.visitChildElements(visit);
      if (targetElement != null) {
        unawaited(
          Scrollable.ensureVisible(
            targetElement!,
            alignment: 0.5,
            duration: Duration.zero,
          ),
        );
      }
    });
    _focusDesktopAmountIfIdle();
  }

  void _stepRecordTypeBySwipe(
    int delta, {
    required List<RecordCategory> categories,
    required DiyToolbarConfig diyConfig,
    required int effectiveDefaultAccountId,
  }) {
    if (busy || editing || loading) return;
    final currentIdx = _creatableRecordTypes.indexOf(type);
    if (currentIdx < 0) return;
    final targetIdx = (currentIdx + delta).clamp(
      0,
      _creatableRecordTypes.length - 1,
    );
    if (targetIdx == currentIdx) return;
    _switchRecordTypeTo(
      _creatableRecordTypes[targetIdx],
      categories: categories,
      diyConfig: diyConfig,
      effectiveDefaultAccountId: effectiveDefaultAccountId,
    );
  }

  Widget _buildHorizontalSwipeShield({required Widget child}) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) {
        _lastBlockedMiddlePointer = event.pointer;
        _middleSwipeBlockedByChild = true;
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragStart: (_) {},
        onHorizontalDragUpdate: (_) {},
        onHorizontalDragEnd: (_) {},
        child: child,
      ),
    );
  }

  Widget _buildTypeSwitcherBar(
    BuildContext context, {
    required List<RecordCategory> categories,
    required DiyToolbarConfig diyConfig,
    required int effectiveDefaultAccountId,
  }) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final unselectedBg = isDark
        ? cs.surfaceContainerHigh.withAlpha(155)
        : cs.surfaceContainerLow;

    final compactEight = !isDesktop && !editing;

    ChoiceChip buildChip(int value, String label, {required bool primary}) {
      final selected = type == value;
      return ChoiceChip(
        key: Key('type-$value'),
        showCheckmark: false,
        visualDensity: isDesktop
            ? VisualDensity.compact
            : (compactEight
                  ? (primary
                        ? const VisualDensity(horizontal: -2, vertical: -2)
                        : const VisualDensity(horizontal: -3, vertical: -3))
                  : (primary
                        ? const VisualDensity(horizontal: -1, vertical: -2)
                        : const VisualDensity(horizontal: -2, vertical: -3))),
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: isDesktop
            ? const EdgeInsets.symmetric(horizontal: 10, vertical: 4)
            : EdgeInsets.symmetric(
                horizontal: compactEight
                    ? (primary ? 6 : 3.5)
                    : (primary ? 8 : 5),
                vertical: 0,
              ),
        shape: const StadiumBorder(),
        side: BorderSide.none,
        selectedColor: primary ? cs.primary : cs.secondaryContainer,
        backgroundColor: unselectedBg,
        labelStyle: TextStyle(
          fontSize: isDesktop ? 13 : (primary ? 13 : 11.5),
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          color: selected
              ? (primary ? cs.onPrimary : cs.onSecondaryContainer)
              : (primary ? cs.onSurface : cs.onSurfaceVariant),
        ),
        label: Text(label),
        selected: selected,
        onSelected: busy || editing
            ? null
            : (_) => _switchRecordTypeTo(
                value,
                categories: categories,
                diyConfig: diyConfig,
                effectiveDefaultAccountId: effectiveDefaultAccountId,
              ),
      );
    }

    final gap = compactEight ? 4.0 : 6.0;
    final groupGap = compactEight ? 7.0 : 10.0;

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: EdgeInsets.fromLTRB(
        compactEight ? 10 : 12,
        4,
        compactEight ? 10 : 12,
        6,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          buildChip(RecordType.expense, '支出', primary: true),
          SizedBox(width: gap),
          buildChip(RecordType.income, '收入', primary: true),
          SizedBox(width: gap),
          buildChip(RecordType.transfer, '转账', primary: true),
          SizedBox(width: groupGap),
          buildChip(RecordType.reimbursable, '报销', primary: false),
          if (!editing) ...[
            SizedBox(width: gap),
            buildChip(kQuickEditorTypeDebt, '借贷', primary: false),
            SizedBox(width: gap),
            buildChip(kQuickEditorTypeDeposit, '押金', primary: false),
          ],
          SizedBox(width: gap),
          buildChip(RecordType.advanceExpense, '预支', primary: false),
          SizedBox(width: gap),
          buildChip(RecordType.advanceIncome, '预收', primary: false),
        ],
      ),
    );
  }

  Widget _buildScrollableMiddleZone(
    BuildContext context, {
    required int? bookId,
    required List<RecordCategory> categories,
    required List<Asset> assets,
    required DiyToolbarConfig diyConfig,
    required int effectiveDefaultAccountId,
  }) {
    if (categoryId != null && parentCatId == null) {
      final chosen = categories.where((c) => c.id == categoryId).firstOrNull;
      if (chosen != null) {
        if (chosen.parentCatId == noRef || chosen.parentCatId == -1) {
          parentCatId = chosen.id;
        } else {
          parentCatId = chosen.parentCatId;
        }
      }
    }

    final wantCatType =
        (type == RecordType.income || type == RecordType.advanceIncome)
        ? RecordType.income
        : RecordType.expense;
    final topCats = categories
        .where(
          (c) => c.type == wantCatType && !c.isHide && c.parentCatId == noRef,
        )
        .toList();
    final selectedParent = parentCatId == null
        ? null
        : topCats.where((c) => c.id == parentCatId).firstOrNull;
    final subCats = parentCatId == null
        ? const <RecordCategory>[]
        : categories
              .where((c) => c.parentCatId == parentCatId && !c.isHide)
              .toList();

    final scrollView = CustomScrollView(
      key: const Key('editor-zone2-scroll'),
      slivers: [
        if (!editing &&
            !_isQuickDebtOrDepositMode &&
            bookId != null &&
            diyConfig.isEnabled(DiyToolbarAction.templates))
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
            sliver: SliverToBoxAdapter(
              child: _buildHorizontalSwipeShield(
                child: TemplateQuickBar(
                  bookId: bookId,
                  recordType: type,
                  enabled: !busy,
                  recordTimeMs: time.millisecondsSinceEpoch,
                  onPrefill: _applyTemplatePrefill,
                  onInstantSaved: (savedId) {
                    if (!mounted) return;
                    _closeEditor(savedId);
                  },
                ),
              ),
            ),
          ),
        if (type == RecordType.transfer)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
            sliver: SliverToBoxAdapter(
              child: _buildTransferCard(context, assets, diyConfig: diyConfig),
            ),
          )
        else if (_isQuickDebtMode)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
            sliver: SliverToBoxAdapter(
              child: _buildQuickDebtCard(context, bookId: bookId),
            ),
          )
        else if (_isQuickDepositMode)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
            sliver: SliverToBoxAdapter(
              child: _buildQuickDepositCard(context, bookId: bookId),
            ),
          )
        else ...[
          if (subCats.isNotEmpty)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              sliver: SliverToBoxAdapter(
                child: _buildHorizontalSwipeShield(
                  child: RecordSubcategoryStrip(
                    parentCategory: selectedParent,
                    subCategories: subCats,
                    selectedCategoryId: categoryId,
                    enabled: !busy,
                    onSelectCategoryId: (id) {
                      final liveRawAssets =
                          ref.read(assetsProvider).value ?? _initialAssets;
                      final liveBindings = _buildAssetBookBindings(
                        ref.read(assetBooksProvider).value ??
                            _initialAssetBooks,
                      );
                      setState(() {
                        _userTouchedCategory = true;
                        categoryId = id;
                        _remarksShowAllScope = false;
                        if (!editing) {
                          _syncExcludeBudgetForCategory(id, categories);
                          _syncAssetForCategory(
                            id,
                            bookId: bookId,
                            diyConfig: diyConfig,
                            assets: liveRawAssets,
                            assetBookBindings: liveBindings,
                            effectiveDefaultAccountId:
                                effectiveDefaultAccountId,
                          );
                        }
                      });
                      _focusDesktopAmountIfIdle();
                    },
                  ),
                ),
              ),
            ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
            sliver: RecordCategorySliverGrid(
              categories: topCats,
              selectedParentId: parentCatId,
              enabled: !busy,
              onSelectCategory: (cat) {
                final liveRawAssets =
                    ref.read(assetsProvider).value ?? _initialAssets;
                final liveBindings = _buildAssetBookBindings(
                  ref.read(assetBooksProvider).value ?? _initialAssetBooks,
                );
                setState(() {
                  _userTouchedCategory = true;
                  parentCatId = cat.id;
                  categoryId = cat.id;
                  _remarksShowAllScope = false;
                  if (!editing) {
                    _syncExcludeBudgetForCategory(cat.id, categories);
                    _syncAssetForCategory(
                      cat.id,
                      bookId: bookId,
                      diyConfig: diyConfig,
                      assets: liveRawAssets,
                      assetBookBindings: liveBindings,
                      effectiveDefaultAccountId: effectiveDefaultAccountId,
                    );
                  }
                });
                _focusDesktopAmountIfIdle();
              },
              onManageCategories: _openCategoriesManager,
            ),
          ),
        ],
      ],
    );

    if (editing) {
      return scrollView;
    }

    void resetMiddleSwipeTracking() {
      _middleActivePointer = null;
      _middlePointerDownPos = null;
      _middlePointerDownTime = null;
      _middleTotalDelta = Offset.zero;
      _middleDragDx = 0.0;
      _middleSwipeBlockedByChild = false;
      _middleDragHandledByArena = false;
    }

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) {
        _middleActivePointer = event.pointer;
        _middlePointerDownPos = event.position;
        _middlePointerDownTime = event.timeStamp;
        _middleTotalDelta = Offset.zero;
        _middleSwipeBlockedByChild = _lastBlockedMiddlePointer == event.pointer;
        _middleDragHandledByArena = false;
      },
      onPointerMove: (event) {
        if (event.pointer != _middleActivePointer) return;
        final start = _middlePointerDownPos;
        if (start != null) {
          _middleTotalDelta = event.position - start;
        }
      },
      onPointerUp: (event) {
        if (event.pointer != _middleActivePointer) return;
        if (_middleDragHandledByArena) {
          // GestureDetector won the arena; let onHorizontalDragEnd/Cancel read
          // _middlePointerDownPos & _middleTotalDelta and reset state there.
          return;
        }
        final start = _middlePointerDownPos;
        final downTime = _middlePointerDownTime;
        final delta = start != null
            ? (event.position - start)
            : _middleTotalDelta;
        final blocked = _middleSwipeBlockedByChild;
        resetMiddleSwipeTracking();
        if (blocked) {
          return;
        }
        final dx = delta.dx;
        final dy = delta.dy;
        if (dx.abs() <= dy.abs() * 1.5) {
          return;
        }
        final elapsedUs = downTime == null
            ? 0
            : (event.timeStamp - downTime).inMicroseconds;
        final vx = elapsedUs > 0 ? dx * 1000000.0 / elapsedUs : 0.0;
        final vy = elapsedUs > 0 ? dy * 1000000.0 / elapsedUs : 0.0;
        final validDistance = dx.abs() > 48.0;
        final validFling =
            dx.abs() > 24.0 &&
            vx.abs() > 360.0 &&
            vx.abs() > vy.abs() * 1.5 &&
            vx.sign == dx.sign;
        if (!validDistance && !validFling) {
          return;
        }
        _stepRecordTypeBySwipe(
          dx < 0 ? 1 : -1,
          categories: categories,
          diyConfig: diyConfig,
          effectiveDefaultAccountId: effectiveDefaultAccountId,
        );
      },
      onPointerCancel: (event) {
        if (event.pointer == _middleActivePointer) {
          resetMiddleSwipeTracking();
        }
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragStart: (_) {
          _middleDragHandledByArena = true;
          _middleDragDx = 0.0;
        },
        onHorizontalDragUpdate: (details) {
          _middleDragDx += details.primaryDelta ?? details.delta.dx;
        },
        onHorizontalDragCancel: () {
          // A child recognizer (e.g. unfocused TextField's eager drag recognizer)
          // may reject our HorizontalDragGestureRecognizer mid-move; keep pointer
          // tracking alive until onPointerUp / onPointerCancel decides.
          _middleDragDx = 0.0;
          _middleDragHandledByArena = false;
        },
        onHorizontalDragEnd: (details) {
          final blocked = _middleSwipeBlockedByChild;
          final dx = _middlePointerDownPos != null
              ? _middleTotalDelta.dx
              : _middleDragDx;
          final dy = _middlePointerDownPos != null ? _middleTotalDelta.dy : 0.0;
          resetMiddleSwipeTracking();
          if (blocked || dx.abs() <= dy.abs() * 1.5) {
            return;
          }
          final vx =
              details.primaryVelocity ?? details.velocity.pixelsPerSecond.dx;
          final vy = details.velocity.pixelsPerSecond.dy;
          final validDistance = dx.abs() > 48.0;
          final validFling =
              dx.abs() > 24.0 &&
              vx.abs() > 360.0 &&
              vx.abs() > vy.abs() * 1.5 &&
              vx.sign == dx.sign;
          if (!validDistance && !validFling) {
            return;
          }
          _stepRecordTypeBySwipe(
            dx < 0 ? 1 : -1,
            categories: categories,
            diyConfig: diyConfig,
            effectiveDefaultAccountId: effectiveDefaultAccountId,
          );
        },
        child: scrollView,
      ),
    );
  }

  Future<void> _pickQuickEndDate() async {
    _unfocusOsKeyboardFields();
    var diyConfig = ref.read(diyToolbarConfigProvider).value;
    if (diyConfig == null) {
      try {
        final service = await ref.read(billAttachmentServiceProvider.future);
        diyConfig = await service.getDiyToolbarConfig();
      } catch (_) {
        diyConfig = DiyToolbarConfig.defaults();
      }
    }
    if (!mounted) return;
    final effectiveDateStyle =
        _localDatePickerStyle ?? diyConfig.datePickerStyle;
    final baseDay = DateTime(time.year, time.month, time.day);
    final initialDay =
        _quickEndDate != null && !_quickEndDate!.isBefore(baseDay)
        ? _quickEndDate!
        : baseDay;
    final picked = await showTallyDatePickerSheetOrDialog(
      context: context,
      initialDate: initialDay,
      firstDate: baseDay,
      lastDate: DateTime(2100, 12, 31),
      initialDateWheelStyle: effectiveDateStyle == RecordDatePickerStyle.wheel,
      onDateWheelStyleChanged: (dateWheelStyle) {
        final nextDateStyle = dateWheelStyle
            ? RecordDatePickerStyle.wheel
            : RecordDatePickerStyle.calendar;
        final nextTimeStyle =
            _localTimePickerStyle ?? diyConfig!.timePickerStyle;
        _localDatePickerStyle = nextDateStyle;
        _persistDateTimePickerStyles(
          datePickerStyle: nextDateStyle,
          timePickerStyle: nextTimeStyle,
        );
      },
    );
    if (!mounted) return;
    if (picked != null) {
      setState(() {
        _quickEndDate = DateTime(picked.year, picked.month, picked.day);
        _savedAndResetBanner = false;
      });
    }
    if (!_hasOsKeyboardFieldFocus &&
        _panelMode != _BottomPanelMode.frequentRemarks) {
      _activateCustomKeypad();
    }
  }

  String _quickDebtBalanceText(Asset debt) {
    final debtCurr = normalizeCurrency(debt.currency) ?? baseCurrency;
    final prefix = debtCurr == baseCurrency ? '' : '$debtCurr ';
    if (watchIsAssetAmountHidden(ref, debt.id)) {
      return '$prefix***';
    }
    final displayMinor = debt.balanceMinor < BigInt.zero
        ? BigInt.zero
        : debt.balanceMinor;
    return '$prefix${formatMinor(displayMinor)}';
  }

  Widget _buildQuickDebtCard(BuildContext context, {required int? bookId}) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final rawAssets = ref.watch(assetsProvider).value ?? _initialAssets;
    final rawAssetBooks =
        ref.watch(assetBooksProvider).value ?? _initialAssetBooks;
    final bindings = _buildAssetBookBindings(rawAssetBooks);

    final activeLend = _quickEligibleDebts(
      wantSubType: AssetType.debtLend,
      wantDeposit: false,
      bookId: bookId,
      sourceAssets: rawAssets,
      bindings: bindings,
    );
    final activeBorrow = _quickEligibleDebts(
      wantSubType: AssetType.debtBorrow,
      wantDeposit: false,
      bookId: bookId,
      sourceAssets: rawAssets,
      bindings: bindings,
    );

    final isCreateOrAppend =
        _quickDebtAction == _QuickDebtAction.lendOut ||
        _quickDebtAction == _QuickDebtAction.borrowIn;
    final isLendSide =
        _quickDebtAction == _QuickDebtAction.lendOut ||
        _quickDebtAction == _QuickDebtAction.collect;
    final candidates = isLendSide ? activeLend : activeBorrow;

    final Asset? selectedExisting = isCreateOrAppend
        ? (_quickSelectedDebtId == noRef
              ? null
              : candidates
                    .where((d) => d.id == _quickSelectedDebtId)
                    .firstOrNull)
        : (candidates.where((d) => d.id == _quickSelectedDebtId).firstOrNull ??
              candidates.firstOrNull);

    return Container(
      key: const Key('quick_debt_editor_card'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: isDark ? cs.surfaceContainerLow : cs.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant.withAlpha(120)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<_QuickDebtAction>(
              key: const Key('quick_debt_action_segmented'),
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(
                  value: _QuickDebtAction.lendOut,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '借出',
                      key: Key('quick_debt_seg_lend'),
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
                ButtonSegment(
                  value: _QuickDebtAction.collect,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '收款',
                      key: Key('quick_debt_seg_collect'),
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
                ButtonSegment(
                  value: _QuickDebtAction.borrowIn,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '借入',
                      key: Key('quick_debt_seg_borrow'),
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
                ButtonSegment(
                  value: _QuickDebtAction.repay,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '还款',
                      key: Key('quick_debt_seg_repay'),
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
              ],
              selected: {_quickDebtAction},
              onSelectionChanged: busy
                  ? null
                  : (s) {
                      final next = s.first;
                      if (next == _quickDebtAction) return;
                      _unfocusOsKeyboardFields();
                      setState(() {
                        _quickDebtAction = next;
                        _quickSelectedDebtId = noRef;
                        if (next != _QuickDebtAction.repay) {
                          discount.clear();
                        }
                        convertedEdited = false;
                        error = null;
                        _savedAndResetBanner = false;
                        _autoConvert();
                      });
                      _activateCustomKeypad();
                    },
            ),
          ),
          const SizedBox(height: 12),
          if (isCreateOrAppend) ...[
            if (candidates.isNotEmpty) ...[
              TallySelectField<int>(
                key: const Key('quick_debt_existing_selector'),
                label: isLendSide ? '借出项目' : '借入项目',
                value: selectedExisting?.id ?? noRef,
                enabled: !busy,
                isDense: true,
                options: [
                  TallySelectOption<int>(
                    value: noRef,
                    label: isLendSide ? '+ 新建借出项目' : '+ 新建借入项目',
                  ),
                  for (final d in candidates)
                    TallySelectOption<int>(
                      value: d.id,
                      label: d.name,
                      subtitle:
                          '追加本金 · 当前${isLendSide ? '应收' : '待还'} ${_quickDebtBalanceText(d)}',
                    ),
                ],
                onChanged: (v) {
                  _unfocusOsKeyboardFields();
                  setState(() {
                    _quickSelectedDebtId = v;
                    convertedEdited = false;
                    error = null;
                    _autoConvert();
                  });
                  _activateCustomKeypad();
                },
              ),
              const SizedBox(height: 10),
            ],
            if (selectedExisting == null) ...[
              TextField(
                key: const Key('quick_debt_name_input'),
                controller: _quickTargetName,
                focusNode: _quickTargetNameFocus,
                enabled: !busy,
                textInputAction: TextInputAction.done,
                onChanged: (_) => setState(() {
                  error = null;
                  _savedAndResetBanner = false;
                }),
                onEditingComplete: () {
                  if (!_isDesktopActive) _activateCustomKeypad();
                },
                onSubmitted: (_) {
                  if (_isDesktopActive) {
                    _focusDesktopAmountIfIdle();
                  } else {
                    _activateCustomKeypad();
                  }
                },
                decoration: InputDecoration(
                  isDense: true,
                  labelText: isLendSide ? '借款方 / 项目名称' : '出借方 / 项目名称',
                  hintText: isLendSide ? '如：借给朋友、项目周转' : '如：向家人周转、朋友借款',
                ),
              ),
              const SizedBox(height: 10),
              TallyDateFormField(
                key: const Key('quick_debt_end_date_field'),
                label: '到期日期（可选）',
                placeholder: '不设置',
                valueText: _quickEndDate == null
                    ? null
                    : formatDate(_quickEndDate!),
                enabled: !busy,
                isDense: true,
                onTap: () => unawaited(_pickQuickEndDate()),
                onClear: _quickEndDate == null
                    ? null
                    : () => setState(() => _quickEndDate = null),
              ),
            ],
          ] else if (candidates.isEmpty) ...[
            Container(
              key: const Key('quick_debt_empty_hint'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              decoration: BoxDecoration(
                color: tallyNestedSurfaceColor(cs),
                borderRadius: BorderRadius.circular(kTallyNestedRadius),
              ),
              child: Text(
                isLendSide
                    ? '当前没有进行中的借出项目，请先切到“借出”新建一笔。'
                    : '当前没有进行中的借入项目，请先切到“借入”新建一笔。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ),
          ] else ...[
            TallySelectField<int>(
              key: const Key('quick_debt_target_selector'),
              label: isLendSide ? '收回哪笔借出' : '归还哪笔借入',
              value: selectedExisting!.id,
              enabled: !busy,
              isDense: true,
              options: [
                for (final d in candidates)
                  TallySelectOption<int>(
                    value: d.id,
                    label: d.name,
                    subtitle:
                        '剩余${isLendSide ? '应收' : '待还'} ${_quickDebtBalanceText(d)}',
                  ),
              ],
              onChanged: (v) {
                setState(() {
                  _quickSelectedDebtId = v;
                  convertedEdited = false;
                  error = null;
                  _autoConvert();
                });
                _activateCustomKeypad();
              },
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '剩余${isLendSide ? '应收' : '待还'} ${_quickDebtBalanceText(selectedExisting)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                if (!watchIsAssetAmountHidden(ref, selectedExisting.id) &&
                    selectedExisting.balanceMinor > BigInt.zero)
                  TallySoftButton(
                    key: const Key('quick_debt_fill_remaining_btn'),
                    compact: true,
                    minimumSize: const Size(0, 28),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    onPressed: busy
                        ? null
                        : () {
                            setState(() {
                              _setAmountText(
                                formatMinor(selectedExisting.balanceMinor),
                              );
                              convertedEdited = false;
                              error = null;
                              _autoConvert();
                            });
                            _activateCustomKeypad();
                          },
                    child: const Text('填入全额', style: TextStyle(fontSize: 12)),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildQuickDepositCard(BuildContext context, {required int? bookId}) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    watchHideAssetMoney(ref);
    watchAssetListDisplayPrefs(ref);
    final rawAssets = ref.watch(assetsProvider).value ?? _initialAssets;
    final rawAssetBooks =
        ref.watch(assetBooksProvider).value ?? _initialAssetBooks;
    final bindings = _buildAssetBookBindings(rawAssetBooks);

    final activeDeposits = _quickEligibleDebts(
      wantSubType: AssetType.debtLend,
      wantDeposit: true,
      bookId: bookId,
      sourceAssets: rawAssets,
      bindings: bindings,
    );

    final isPay = _quickDepositAction == _QuickDepositAction.payDeposit;
    final Asset? selectedExisting = isPay
        ? (_quickSelectedDebtId == noRef
              ? null
              : activeDeposits
                    .where((d) => d.id == _quickSelectedDebtId)
                    .firstOrNull)
        : (activeDeposits
                  .where((d) => d.id == _quickSelectedDebtId)
                  .firstOrNull ??
              activeDeposits.firstOrNull);
    if (!isPay &&
        selectedExisting != null &&
        _quickDepositAutoPrefilledText != null &&
        amount.text == _quickDepositAutoPrefilledText &&
        watchIsAssetAmountHidden(ref, selectedExisting.id)) {
      _setAmountText('');
      if (!convertedEdited) {
        converted.text = '';
      }
    }

    return Container(
      key: const Key('quick_deposit_editor_card'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: isDark ? cs.surfaceContainerLow : cs.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant.withAlpha(120)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<_QuickDepositAction>(
              key: const Key('quick_deposit_action_segmented'),
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(
                  value: _QuickDepositAction.payDeposit,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '交押金',
                      key: Key('quick_deposit_seg_pay'),
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
                ButtonSegment(
                  value: _QuickDepositAction.refundDeposit,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '退押金',
                      key: Key('quick_deposit_seg_refund'),
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
              ],
              selected: {_quickDepositAction},
              onSelectionChanged: busy
                  ? null
                  : (s) {
                      final next = s.first;
                      if (next == _quickDepositAction) return;
                      _unfocusOsKeyboardFields();
                      setState(() {
                        _quickDepositAction = next;
                        _quickSelectedDebtId = noRef;
                        if (next == _QuickDepositAction.refundDeposit &&
                            amount.text.trim().isEmpty &&
                            activeDeposits.isNotEmpty) {
                          final firstDep = activeDeposits.first;
                          if (!readIsAssetAmountHidden(ref, firstDep.id) &&
                              firstDep.balanceMinor > BigInt.zero) {
                            _setAmountText(
                              formatMinor(firstDep.balanceMinor),
                              isQuickDepositAutoPrefill: true,
                            );
                          }
                        }
                        convertedEdited = false;
                        error = null;
                        _savedAndResetBanner = false;
                        _autoConvert();
                      });
                      _activateCustomKeypad();
                    },
            ),
          ),
          const SizedBox(height: 12),
          if (isPay) ...[
            if (activeDeposits.isNotEmpty) ...[
              TallySelectField<int>(
                key: const Key('quick_deposit_existing_selector'),
                label: '押金项目',
                value: selectedExisting?.id ?? noRef,
                enabled: !busy,
                isDense: true,
                options: [
                  const TallySelectOption<int>(value: noRef, label: '+ 新建押金项目'),
                  for (final d in activeDeposits)
                    TallySelectOption<int>(
                      value: d.id,
                      label: d.name,
                      subtitle: '追加押金 · 当前待退 ${_quickDebtBalanceText(d)}',
                    ),
                ],
                onChanged: (v) {
                  _unfocusOsKeyboardFields();
                  setState(() {
                    _quickSelectedDebtId = v;
                    convertedEdited = false;
                    error = null;
                    _autoConvert();
                  });
                  _activateCustomKeypad();
                },
              ),
              const SizedBox(height: 10),
            ],
            if (selectedExisting == null) ...[
              TextField(
                key: const Key('quick_deposit_name_input'),
                controller: _quickTargetName,
                focusNode: _quickTargetNameFocus,
                enabled: !busy,
                textInputAction: TextInputAction.done,
                onChanged: (_) => setState(() {
                  error = null;
                  _savedAndResetBanner = false;
                }),
                onEditingComplete: () {
                  if (!_isDesktopActive) _activateCustomKeypad();
                },
                onSubmitted: (_) {
                  if (_isDesktopActive) {
                    _focusDesktopAmountIfIdle();
                  } else {
                    _activateCustomKeypad();
                  }
                },
                decoration: const InputDecoration(
                  isDense: true,
                  labelText: '押金 / 定金名称',
                  hintText: '如：租房押金、酒店押金、购物定金',
                ),
              ),
              const SizedBox(height: 10),
              TallyDateFormField(
                key: const Key('quick_deposit_end_date_field'),
                label: '预计退回日期（可选）',
                placeholder: '不设置',
                valueText: _quickEndDate == null
                    ? null
                    : formatDate(_quickEndDate!),
                enabled: !busy,
                isDense: true,
                onTap: () => unawaited(_pickQuickEndDate()),
                onClear: _quickEndDate == null
                    ? null
                    : () => setState(() => _quickEndDate = null),
              ),
            ],
          ] else if (activeDeposits.isEmpty) ...[
            Container(
              key: const Key('quick_deposit_empty_hint'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              decoration: BoxDecoration(
                color: tallyNestedSurfaceColor(cs),
                borderRadius: BorderRadius.circular(kTallyNestedRadius),
              ),
              child: Text(
                '当前没有进行中的押金项目，请先切到“交押金”新建一笔。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ),
          ] else ...[
            TallySelectField<int>(
              key: const Key('quick_deposit_target_selector'),
              label: '退回哪笔押金',
              value: selectedExisting!.id,
              enabled: !busy,
              isDense: true,
              options: [
                for (final d in activeDeposits)
                  TallySelectOption<int>(
                    value: d.id,
                    label: d.name,
                    subtitle: '待退 ${_quickDebtBalanceText(d)}',
                  ),
              ],
              onChanged: (v) {
                final picked = activeDeposits
                    .where((d) => d.id == v)
                    .firstOrNull;
                setState(() {
                  _quickSelectedDebtId = v;
                  if (picked != null &&
                      !readIsAssetAmountHidden(ref, picked.id) &&
                      picked.balanceMinor > BigInt.zero) {
                    _setAmountText(
                      formatMinor(picked.balanceMinor),
                      isQuickDepositAutoPrefill: true,
                    );
                  } else if (_quickDepositAutoPrefilledText != null &&
                      amount.text == _quickDepositAutoPrefilledText) {
                    _setAmountText('');
                  }
                  convertedEdited = false;
                  error = null;
                  _autoConvert();
                });
                _activateCustomKeypad();
              },
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '待退押金 ${_quickDebtBalanceText(selectedExisting)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                if (!watchIsAssetAmountHidden(ref, selectedExisting.id) &&
                    selectedExisting.balanceMinor > BigInt.zero)
                  TallySoftButton(
                    key: const Key('quick_deposit_fill_remaining_btn'),
                    compact: true,
                    minimumSize: const Size(0, 28),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    onPressed: busy
                        ? null
                        : () {
                            setState(() {
                              _setAmountText(
                                formatMinor(selectedExisting.balanceMinor),
                              );
                              convertedEdited = false;
                              error = null;
                              _autoConvert();
                            });
                            _activateCustomKeypad();
                          },
                    child: const Text('填入全额', style: TextStyle(fontSize: 12)),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTransferCard(
    BuildContext context,
    List<Asset> assets, {
    required DiyToolbarConfig diyConfig,
  }) {
    final cs = Theme.of(context).colorScheme;
    final fromAsset = assets.where((a) => a.id == fromAssetId).firstOrNull;
    final toAsset = assets.where((a) => a.id == toAssetId).firstOrNull;
    final configuredDefaultId = diyConfig.autoSelectDefaultAccount
        ? diyConfig.defaultAccountId
        : noRef;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    final desktopTransferRowHeight = math.max(
      44.0,
      (24.0 + 18.0 * textScale).ceilToDouble(),
    );

    Widget accountSlot({
      required Key key,
      required String roleLabel,
      required Asset? asset,
      required String sheetTitle,
      required ValueChanged<int> onPick,
    }) {
      return Expanded(
        child: Material(
          color: cs.surfaceContainerLow,
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: key,
            onTap: busy
                ? null
                : () => unawaited(
                    _openAccountPickerSheet(
                      title: sheetTitle,
                      assets: assets,
                      currentId: asset?.id ?? noRef,
                      allowNone: false,
                      defaultAccountId: configuredDefaultId,
                      onSelected: (v) => setState(() {
                        _userTouchedAsset = true;
                        _assetAutoLinked = false;
                        onPick(v);
                        convertedEdited = false;
                        _autoConvert();
                      }),
                    ),
                  ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      if (asset != null)
                        AssetIconAvatar(
                          iconKey: asset.icon,
                          colorHex: asset.color,
                          name: asset.name,
                          assetType: asset.type,
                          subType: asset.subType,
                          size: 18,
                        )
                      else
                        Icon(
                          Icons.account_balance_wallet_outlined,
                          size: 15,
                          color: cs.primary,
                        ),
                      const SizedBox(width: 4),
                      Text(
                        roleLabel,
                        style: TextStyle(
                          fontSize: 11,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    asset?.name ?? '选择账户',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: asset == null ? cs.outline : cs.onSurface,
                    ),
                  ),
                  if (asset != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      '${normalizeCurrency(asset.currency) ?? baseCurrency} ${watchIsAssetAmountHidden(ref, asset.id) ? '***' : formatMinor(asset.balanceMinor)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (assets.length < 2)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: cs.secondaryContainer.withAlpha(110),
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Text(
              '转账至少需要两个账户，请先在“资产”页添加账户。',
              style: TextStyle(fontSize: 12),
            ),
          ),
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: cs.outlineVariant.withAlpha(140)),
          ),
          child: Row(
            children: [
              accountSlot(
                key: const Key('from'),
                roleLabel: '转出账户',
                asset: fromAsset,
                sheetTitle: '选择转出账户',
                onPick: (v) => fromAssetId = v,
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: IconButton.filledTonal(
                  key: const Key('transfer-swap-btn'),
                  tooltip: '互换转出与转入账户',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.swap_horiz_rounded, size: 20),
                  onPressed: busy
                      ? null
                      : () => setState(() {
                          _userTouchedAsset = true;
                          _assetAutoLinked = false;
                          final tmp = fromAssetId;
                          fromAssetId = toAssetId;
                          toAssetId = tmp;
                          convertedEdited = false;
                          _autoConvert();
                        }),
                ),
              ),
              accountSlot(
                key: const Key('to'),
                roleLabel: '转入账户',
                asset: toAsset,
                sheetTitle: '选择转入账户',
                onPick: (v) => toAssetId = v,
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: isDesktop ? desktopTransferRowHeight : 42,
                ),
                child: Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: (event) {
                    if (_feeFocus.hasFocus) {
                      _lastBlockedMiddlePointer = event.pointer;
                      _middleSwipeBlockedByChild = true;
                    }
                  },
                  child: TextField(
                    key: const Key('fee'),
                    controller: fee,
                    focusNode: _feeFocus,
                    enabled: !busy,
                    enableInteractiveSelection: _feeFocus.hasFocus,
                    scrollPhysics: _feeFocus.hasFocus
                        ? null
                        : const NeverScrollableScrollPhysics(),
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    textInputAction: TextInputAction.done,
                    onEditingComplete: () {
                      if (!_isDesktopActive) {
                        _activateCustomKeypad();
                      }
                    },
                    onSubmitted: (_) {
                      if (_isDesktopActive) {
                        _triggerDesktopEnter();
                      } else {
                        _activateCustomKeypad();
                      }
                    },
                    inputFormatters: amountInputFormatters,
                    style: const TextStyle(fontSize: 14),
                    decoration: InputDecoration(
                      labelText: '手续费（可选）',
                      prefixText:
                          '${feeFromTarget ? _currencies().$2 : _currencies().$1} ',
                      isDense: !isDesktop,
                      constraints: isDesktop
                          ? BoxConstraints.tightFor(
                              height: desktopTransferRowHeight,
                            )
                          : null,
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: isDesktop ? 10 : 10,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              height: isDesktop ? desktopTransferRowHeight : null,
              child: FilterChip(
                key: const Key('transfer-fee-side-toggle'),
                visualDensity: isDesktop
                    ? VisualDensity.standard
                    : VisualDensity.compact,
                materialTapTargetSize: isDesktop
                    ? MaterialTapTargetSize.shrinkWrap
                    : null,
                padding: isDesktop
                    ? const EdgeInsets.symmetric(horizontal: 10, vertical: 6)
                    : null,
                label: Text(
                  feeFromTarget ? '转入方扣费' : '转出方扣费',
                  style: const TextStyle(fontSize: 12),
                ),
                selected: feeFromTarget,
                onSelected: busy
                    ? null
                    : (v) => setState(() => feeFromTarget = v),
              ),
            ),
          ],
        ),
        if (_currentDiscountMinor() > BigInt.zero)
          Builder(
            builder: (context) {
              final discMinor = _currentDiscountMinor();
              final (sc, ac) = _currencies();
              BigInt? grossMinor;
              final rawAmt = amount.text.trim();
              if (rawAmt.isNotEmpty) {
                try {
                  final eval = evaluateKeypadExpression(rawAmt);
                  if (!eval.dividedByZero &&
                      !eval.isNegative &&
                      !eval.exceededMax) {
                    grossMinor = eval.clampedMinor;
                  }
                } on Failure {
                  grossMinor = null;
                }
              }
              final exceedsGross =
                  grossMinor != null &&
                  grossMinor > BigInt.zero &&
                  discMinor > grossMinor;
              final effectiveGross = grossMinor ?? BigInt.zero;
              final actualOutMinor = effectiveGross > discMinor
                  ? effectiveGross - discMinor
                  : BigInt.zero;
              final actualOutStr = formatMinor(actualOutMinor);
              final targetInStr = sc == ac
                  ? formatMinor(effectiveGross)
                  : _previewConvertedAmount(sc, ac);
              final summaryText = exceedsGross
                  ? '优惠金额不能大于转账金额'
                  : (sc == baseCurrency && ac == baseCurrency
                        ? '转出实扣 $actualOutStr · 转入到账 $targetInStr'
                        : '转出实扣 $sc $actualOutStr · 转入到账 $ac $targetInStr');
              return Padding(
                padding: const EdgeInsets.fromLTRB(4, 6, 4, 0),
                child: Text(
                  summaryText,
                  key: const Key('transfer-discount-summary'),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: exceedsGross ? cs.error : cs.primary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              );
            },
          ),
      ],
    );
  }

  Widget _buildBottomDock(
    BuildContext context, {
    required int? bookId,
    required List<RecordCategory> categories,
    required List<Asset> assets,
    required List<Tag> tags,
    required List<Currency> currencies,
    required DiyToolbarConfig diyConfig,
    required bool canSubmit,
    required double panelSlotHeight,
    required double bottomSafePadding,
    double? desktopKeypadKeyHeight,
  }) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final trayColor = isDark
        ? cs.surfaceContainerLowest
        : cs.surfaceContainerLow;
    final (sc, ac) = _currencies();
    final pendingOp = hasPendingOperator(amount.text);
    final remarksEnabled = diyConfig.isEnabled(
      DiyToolbarAction.frequentRemarks,
    );
    final enableMulDiv = diyConfig.isEnabled(
      DiyToolbarAction.keypadMultiplyDivide,
    );

    String? livePreview;
    if (pendingOp) {
      try {
        final previewRes = evaluateKeypadExpression(amount.text);
        if (!previewRes.dividedByZero &&
            !previewRes.isNegative &&
            !previewRes.exceededMax) {
          livePreview = previewRes.formatted;
        }
      } on Failure {
        livePreview = null;
      }
    }

    final lookupAssets = editing
        ? (ref.watch(assetsProvider).value ??
              (_initialAssets.isNotEmpty ? _initialAssets : assets))
        : assets;
    final currentAsset = lookupAssets.where((a) => a.id == assetId).firstOrNull;
    final fromAsset = lookupAssets
        .where((a) => a.id == fromAssetId)
        .firstOrNull;
    final toAsset = lookupAssets.where((a) => a.id == toAssetId).firstOrNull;
    final selectedCat = categoryId == null
        ? null
        : categories.where((c) => c.id == categoryId).firstOrNull;

    final Widget summaryLeft;
    if (type == RecordType.transfer) {
      final transferSummary =
          '${fromAsset?.name ?? '转出账户'} → ${toAsset?.name ?? '转入账户'}';
      summaryLeft = Row(
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: cs.primary,
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: Icon(
              Icons.swap_horiz_rounded,
              size: 16,
              color: cs.onPrimary,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              transferSummary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
          ),
        ],
      );
    } else if (_isQuickDebtOrDepositMode) {
      final targetDebt = _resolveActiveQuickTargetDebt(bookId: bookId);
      final String quickLabel;
      final IconData quickIcon;
      if (_isQuickDebtMode) {
        quickIcon = Icons.swap_horiz_rounded;
        final actionText = switch (_quickDebtAction) {
          _QuickDebtAction.lendOut => '借出',
          _QuickDebtAction.collect => '收款',
          _QuickDebtAction.borrowIn => '借入',
          _QuickDebtAction.repay => '还款',
        };
        if (targetDebt != null) {
          quickLabel = '$actionText · ${targetDebt.name}';
        } else {
          final typed = _quickTargetName.text.trim();
          quickLabel = typed.isNotEmpty
              ? '$actionText · $typed'
              : '$actionText · 新建项目';
        }
      } else {
        quickIcon = Icons.assignment_return_outlined;
        final actionText = _quickDepositAction == _QuickDepositAction.payDeposit
            ? '交押金'
            : '退押金';
        if (targetDebt != null) {
          quickLabel = '$actionText · ${targetDebt.name}';
        } else {
          final typed = _quickTargetName.text.trim();
          quickLabel = typed.isNotEmpty
              ? '$actionText · $typed'
              : '$actionText · 新建押金';
        }
      }
      summaryLeft = Row(
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: cs.primary,
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: Icon(quickIcon, size: 16, color: cs.onPrimary),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              quickLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
          ),
        ],
      );
    } else {
      final parentCat = selectedCat == null
          ? null
          : (selectedCat.parentCatId == noRef || selectedCat.parentCatId == -1)
          ? selectedCat
          : categories
                .where((c) => c.id == selectedCat.parentCatId)
                .firstOrNull;
      if (selectedCat != null) {
        final effectiveColorHex =
            (selectedCat.colorFill != null &&
                selectedCat.colorFill!.trim().isNotEmpty)
            ? selectedCat.colorFill
            : parentCat?.colorFill;
        final catLabel = parentCat != null && selectedCat.id != parentCat.id
            ? '${parentCat.name} · ${selectedCat.name}'
            : selectedCat.name;
        summaryLeft = Row(
          children: [
            CategoryIconAvatar(
              iconKey: selectedCat.icon,
              parentIconKey: parentCat?.icon,
              colorHex: effectiveColorHex,
              name: selectedCat.name,
              type: selectedCat.type,
              size: 28,
              selected: true,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                catLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurface,
                ),
              ),
            ),
          ],
        );
      } else {
        summaryLeft = Row(
          children: [
            Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest,
                shape: BoxShape.circle,
              ),
              alignment: Alignment.center,
              child: Icon(
                Icons.category_outlined,
                size: 15,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '请选择分类',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w500,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          ],
        );
      }
    }

    final amountColor =
        type == RecordType.income || type == RecordType.advanceIncome
        ? (isDark ? const Color(0xFF81C784) : const Color(0xFF2E7D32))
        : (type == RecordType.transfer ? cs.primary : cs.onSurface);

    final Widget currencyPrefixWidget;
    if (sc == baseCurrency) {
      currencyPrefixWidget = Text(
        '¥',
        key: const Key('amount-currency-symbol'),
        style: TextStyle(
          fontSize: 16,
          fontWeight: FontWeight.w700,
          color: amount.text.isEmpty ? cs.outlineVariant : amountColor,
        ),
      );
    } else {
      final sym = _symbolForCurrency(sc, currencies);
      currencyPrefixWidget = Container(
        key: const Key('amount-currency-badge'),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: cs.secondaryContainer,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              sc,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: cs.onSecondaryContainer,
              ),
            ),
            if (sym.isNotEmpty && sym != sc) ...[
              const SizedBox(width: 2.5),
              Text(
                sym,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: cs.onSecondaryContainer,
                ),
              ),
            ],
          ],
        ),
      );
    }

    Widget? conversionSummaryWidget;
    if (sc != ac) {
      final acSym = _symbolForCurrency(ac, currencies);
      final convDec = _previewConvertedAmount(sc, ac);
      final String targetLabel;
      if (type == RecordType.transfer) {
        targetLabel = toAsset != null ? '转入${toAsset.name}' : '转入$ac';
      } else if (currentAsset != null) {
        targetLabel = '入账${currentAsset.name}';
      } else {
        final acName =
            currencies.where((c) => c.code == ac).firstOrNull?.name ??
            (ac == baseCurrency ? '人民币' : ac);
        targetLabel = '折算$acName';
      }
      conversionSummaryWidget = Padding(
        padding: const EdgeInsets.only(top: 1),
        child: GestureDetector(
          key: const Key('converted-summary-tap'),
          behavior: HitTestBehavior.opaque,
          onTap: busy
              ? null
              : () => unawaited(
                  _openConversionDialog(sc: sc, ac: ac, currencies: currencies),
                ),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 1),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    '≈ $acSym $convDec $targetLabel',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: convertedEdited
                          ? cs.primary
                          : cs.onSurfaceVariant.withAlpha(210),
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                const SizedBox(width: 3),
                Icon(
                  Icons.edit_outlined,
                  size: 11,
                  color: convertedEdited ? cs.primary : cs.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      );
    }

    final dockDecoration = BoxDecoration(
      color: isDark ? cs.surfaceContainerLow : cs.surface,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
      boxShadow: [
        BoxShadow(
          color: Colors.black.withAlpha(isDark ? 28 : 10),
          blurRadius: 12,
          offset: const Offset(0, -3),
        ),
      ],
    );

    final isExpenseSideBudgetType =
        type == RecordType.expense ||
        type == RecordType.reimbursable ||
        type == RecordType.advanceExpense;
    final isIncomeSideBudgetType =
        type == RecordType.income || type == RecordType.advanceIncome;

    final topBanners = <Widget>[
      // Live budget hint bar (0px when no budget set)
      if (bookId != null &&
          (isExpenseSideBudgetType ||
              (isIncomeSideBudgetType && categoryId != null)))
        RecordBudgetHintBar(
          bookId: bookId,
          recordTime: time.millisecondsSinceEpoch,
          categoryId: categoryId ?? noRef,
          excludeBudget: excludeBudget,
          recordDirection: isIncomeSideBudgetType
              ? RecordDirection.income
              : RecordDirection.expense,
        ),

      // Non-blocking save-and-new confirmation banner
      if (_savedAndResetBanner && error == null)
        Container(
          key: const Key('save-and-new-banner'),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          color: cs.primaryContainer.withAlpha(160),
          child: Row(
            children: [
              Icon(
                Icons.check_circle_outline_rounded,
                size: 15,
                color: cs.primary,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '已保存，可继续记下一笔',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: cs.onPrimaryContainer,
                  ),
                ),
              ),
              InkWell(
                onTap: () => setState(() => _savedAndResetBanner = false),
                child: Icon(
                  Icons.close,
                  size: 15,
                  color: cs.onPrimaryContainer,
                ),
              ),
            ],
          ),
        ),

      // Validation / conflict error banner
      if (error != null)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          color: cs.errorContainer.withAlpha(180),
          child: Row(
            children: [
              Icon(Icons.error_outline, size: 15, color: cs.error),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  error!,
                  key: const Key('form-error'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: cs.error),
                ),
              ),
              InkWell(
                onTap: () => setState(() => error = null),
                child: Icon(Icons.close, size: 15, color: cs.error),
              ),
            ],
          ),
        ),
    ];

    Widget buildSummaryAmountRow({required bool isDesktopLayout}) {
      return Padding(
        key: const Key('editor-summary-amount-row'),
        padding: isDesktopLayout
            ? const EdgeInsets.fromLTRB(14, 6, 14, 4)
            : const EdgeInsets.fromLTRB(14, 10, 14, 6),
        child: LayoutBuilder(
          builder: (context, rowConstraints) {
            final maxAmountWidth = math.max(
              124.0,
              rowConstraints.maxWidth * 0.62,
            );
            return Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(child: summaryLeft),
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxAmountWidth),
                  child: GestureDetector(
                    key: const Key('amount-tap-area'),
                    behavior: HitTestBehavior.opaque,
                    onTap: busy ? null : _activateCustomKeypad,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        if (livePreview != null)
                          Text(
                            '= $livePreview',
                            key: const Key('amount-live-preview'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: cs.primary,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.end,
                          crossAxisAlignment: CrossAxisAlignment.baseline,
                          textBaseline: TextBaseline.alphabetic,
                          children: [
                            currencyPrefixWidget,
                            SizedBox(width: sc == baseCurrency ? 2 : 5),
                            Flexible(
                              child: IntrinsicWidth(
                                child: TextField(
                                  key: const Key('amount'),
                                  controller: amount,
                                  focusNode: _amountFocus,
                                  enabled: !busy,
                                  readOnly: false,
                                  showCursor: true,
                                  keyboardType: TextInputType.none,
                                  textInputAction: TextInputAction.done,
                                  textAlign: TextAlign.right,
                                  inputFormatters: _keypadExpressionFormatters,
                                  onTapOutside: isDesktopLayout ? (_) {} : null,
                                  onTap: busy ? null : _activateCustomKeypad,
                                  onChanged: (_) {
                                    ScaffoldMessenger.maybeOf(
                                      context,
                                    )?.clearSnackBars();
                                    setState(() {
                                      error = null;
                                      _savedAndResetBanner = false;
                                      _quickDepositAutoPrefilledText = null;
                                      if (_preservingLoadedConversion) {
                                        _preservingLoadedConversion = false;
                                        convertedEdited = false;
                                      }
                                      _autoConvert();
                                    });
                                  },
                                  onSubmitted: (_) {
                                    if (hasPendingOperator(amount.text)) {
                                      try {
                                        final res = evaluateKeypadExpression(
                                          amount.text,
                                        );
                                        if (res.dividedByZero) {
                                          _showCalcError('算式无效或除数不能为 0');
                                          return;
                                        }
                                        if (res.isNegative) {
                                          _showCalcError('计算结果不能小于 0');
                                          return;
                                        }
                                        if (res.exceededMax) {
                                          _showCalcError(
                                            '金额不能超过 88888888888.00',
                                          );
                                          return;
                                        }
                                        final next = res.money.decimal;
                                        setState(() {
                                          error = null;
                                          _setAmountText(next);
                                          if (_preservingLoadedConversion) {
                                            _preservingLoadedConversion = false;
                                            convertedEdited = false;
                                          }
                                          _autoConvert();
                                        });
                                      } on Failure catch (e) {
                                        _showCalcError(safeMessage(e));
                                        return;
                                      }
                                    }
                                  },
                                  style: TextStyle(
                                    fontSize: 22,
                                    fontWeight: FontWeight.w800,
                                    color: amountColor,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                  decoration: InputDecoration(
                                    isCollapsed: isDesktopLayout,
                                    isDense: !isDesktopLayout,
                                    filled: false,
                                    constraints: isDesktopLayout
                                        ? const BoxConstraints(minHeight: 32)
                                        : null,
                                    hintText: amount.text.isEmpty
                                        ? '0.00'
                                        : null,
                                    hintStyle: TextStyle(
                                      fontSize: 22,
                                      fontWeight: FontWeight.w700,
                                      color: cs.outlineVariant,
                                    ),
                                    contentPadding: const EdgeInsets.symmetric(
                                      vertical: 4,
                                    ),
                                    border: InputBorder.none,
                                    enabledBorder: InputBorder.none,
                                    focusedBorder: InputBorder.none,
                                    disabledBorder: InputBorder.none,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (conversionSummaryWidget != null)
                          conversionSummaryWidget,
                      ],
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      );
    }

    if (DesktopAdaptive.isDesktop(context)) {
      final desktopTextScale = MediaQuery.textScalerOf(
        context,
      ).scale(1.0).clamp(1.0, 2.0);
      final desktopRemarkRowHeight = desktopTextScale > 1.02
          ? (20.0 + 18.0 * desktopTextScale).ceilToDouble()
          : 38.0;
      final remarkSuffix = _buildRemarkSuffixIcon(
        remarksEnabled: remarksEnabled,
      );
      final showAttachmentStrip =
          !_isQuickDebtOrDepositMode &&
          (_attachmentsExpanded || imageNames.isNotEmpty) &&
          (diyConfig.isEnabled(DiyToolbarAction.images) ||
              imageNames.isNotEmpty);

      return Container(
        key: const Key('editor-bottom-dock'),
        clipBehavior: Clip.antiAlias,
        decoration: dockDecoration,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ...topBanners,
            // Pinned Row 1: Category / Transfer Summary + Amount Bar (never scrolled out!)
            buildSummaryAmountRow(isDesktopLayout: true),
            // Pinned Row 2: Explicit Horizontally-Centered Desktop Remark Row
            Container(
              key: const Key('editor-remark-row'),
              height: desktopRemarkRowHeight,
              margin: const EdgeInsets.fromLTRB(12, 2, 12, 4),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: isDark
                    ? cs.surfaceContainerHighest.withAlpha(115)
                    : cs.surfaceContainerLow,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: busy ? null : () => _remarkFocus.requestFocus(),
                    child: Icon(
                      Icons.edit_note_rounded,
                      size: 18,
                      color: cs.onSurfaceVariant.withAlpha(185),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      key: const Key('remark'),
                      controller: remark,
                      focusNode: _remarkFocus,
                      enabled: !busy,
                      maxLength: 200,
                      textInputAction: TextInputAction.done,
                      onEditingComplete: () {},
                      onSubmitted: (_) => _triggerDesktopEnter(),
                      buildCounter:
                          (
                            _, {
                            required currentLength,
                            required isFocused,
                            required maxLength,
                          }) => null,
                      onChanged: (_) =>
                          setState(() => _savedAndResetBanner = false),
                      textAlignVertical: TextAlignVertical.center,
                      style: const TextStyle(fontSize: 13.5, height: 1.25),
                      decoration: InputDecoration(
                        isCollapsed: true,
                        filled: false,
                        hintText: '输入备注...',
                        hintStyle: TextStyle(
                          fontSize: 13.5,
                          height: 1.25,
                          color: cs.onSurfaceVariant.withAlpha(160),
                        ),
                        contentPadding: const EdgeInsets.symmetric(vertical: 8),
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        disabledBorder: InputBorder.none,
                      ),
                    ),
                  ),
                  if (remarkSuffix != null) ...[
                    const SizedBox(width: 4),
                    remarkSuffix,
                  ],
                ],
              ),
            ),
            // Flexible Row 3: Optional Attachment Strip + Compact Pill Toolbar
            Flexible(
              fit: FlexFit.loose,
              child: SingleChildScrollView(
                physics: const ClampingScrollPhysics(),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (showAttachmentStrip)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 4, 12, 2),
                        child: BillAttachmentStrip(
                          key: const Key('record-attachment-strip'),
                          imageNames: imageNames,
                          readOnly: busy,
                          pinDraftsInStrip: false,
                          onChanged: _handleImagesChanged,
                        ),
                      ),
                    _buildPillToolbar(
                      context,
                      assets: assets,
                      tags: tags,
                      currencies: currencies,
                      diyConfig: diyConfig,
                    ),
                  ],
                ),
              ),
            ),
            // Row 4: Optional Compact Adaptive Keypad or Frequent Remarks Panel
            if (panelSlotHeight > 0 &&
                (_desktopKeypadExpanded ||
                    (_desktopRemarksExpanded && !_isNonCategoryMode)))
              Container(
                key: const Key('editor-bottom-panel-slot'),
                height: panelSlotHeight,
                color: trayColor,
                child: _desktopRemarksExpanded && !_isNonCategoryMode
                    ? _buildFrequentRemarksPanel(
                        context,
                        categories: categories,
                        selectedCategory: selectedCat,
                        bottomSafePadding: 0,
                      )
                    : SingleChildScrollView(
                        physics: const ClampingScrollPhysics(),
                        child: RecordCustomKeypad(
                          amountText: amount.text,
                          enabled: canSubmit,
                          busy: busy,
                          enableMultiplyDivide: true,
                          desktopCompact: true,
                          keyHeightOverride: desktopKeypadKeyHeight,
                          onKeyTap: _onKeypadKey,
                          onBackspace: () => _onKeypadKey('BACKSPACE'),
                          onClearAll: () => _onKeypadKey('CLEAR'),
                          onEvaluate: _evaluateInPlace,
                          onSave: () => unawaited(_save(stayAndReset: false)),
                          onSaveAndNew: () =>
                              unawaited(_save(stayAndReset: true)),
                        ),
                      ),
              ),
            // Pinned Row 5: Desktop Action Bar
            _buildDesktopActionBar(
              context,
              trayColor: trayColor,
              remarksEnabled: remarksEnabled && !_isNonCategoryMode,
              pendingOp: pendingOp,
              canSubmit: canSubmit,
            ),
          ],
        ),
      );
    }

    return Container(
      key: const Key('editor-bottom-dock'),
      clipBehavior: Clip.antiAlias,
      decoration: dockDecoration,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            fit: FlexFit.loose,
            child: SingleChildScrollView(
              reverse: true,
              physics: const ClampingScrollPhysics(),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ...topBanners,

                  // Collapsible image attachment strip
                  if (!_isQuickDebtOrDepositMode &&
                      (_attachmentsExpanded || imageNames.isNotEmpty) &&
                      (diyConfig.isEnabled(DiyToolbarAction.images) ||
                          imageNames.isNotEmpty))
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
                      child: BillAttachmentStrip(
                        key: const Key('record-attachment-strip'),
                        imageNames: imageNames,
                        readOnly: busy,
                        pinDraftsInStrip: false,
                        onChanged: _handleImagesChanged,
                      ),
                    ),

                  // Row 1: Category / Transfer Summary + Tight Left-Prefixed Amount Bar
                  buildSummaryAmountRow(isDesktopLayout: false),

                  // Row 2: Borderless Tonal Remark Input Row (tags live exclusively in pill toolbar)
                  Container(
                    key: const Key('editor-remark-row'),
                    margin: const EdgeInsets.fromLTRB(12, 2, 12, 6),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    decoration: BoxDecoration(
                      color: isDark
                          ? cs.surfaceContainerHighest.withAlpha(115)
                          : cs.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: TextField(
                      key: const Key('remark'),
                      controller: remark,
                      focusNode: _remarkFocus,
                      enabled: !busy,
                      maxLength: 200,
                      textInputAction: TextInputAction.done,
                      onEditingComplete: () {
                        if (!_isDesktopActive) {
                          _activateCustomKeypad();
                        }
                      },
                      onSubmitted: (_) {
                        if (_isDesktopActive) {
                          _triggerDesktopEnter();
                        } else {
                          _activateCustomKeypad();
                        }
                      },
                      buildCounter:
                          (
                            _, {
                            required currentLength,
                            required isFocused,
                            required maxLength,
                          }) => null,
                      onChanged: (_) =>
                          setState(() => _savedAndResetBanner = false),
                      style: const TextStyle(fontSize: 13.5),
                      decoration: InputDecoration(
                        isDense: true,
                        filled: false,
                        hintText: '输入备注...',
                        hintStyle: TextStyle(
                          fontSize: 13,
                          color: cs.onSurfaceVariant.withAlpha(160),
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 8,
                        ),
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        disabledBorder: InputBorder.none,
                        prefixIcon: Icon(
                          Icons.edit_note_rounded,
                          size: 18,
                          color: cs.onSurfaceVariant.withAlpha(185),
                        ),
                        prefixIconConstraints: const BoxConstraints(
                          minWidth: 26,
                          minHeight: 26,
                        ),
                        suffixIcon: _buildRemarkSuffixIcon(
                          remarksEnabled: remarksEnabled,
                        ),
                        suffixIconConstraints: const BoxConstraints(
                          minWidth: 26,
                          minHeight: 26,
                        ),
                      ),
                    ),
                  ),

                  // Row 3: Persistent Horizontal Scrollable Pill Toolbar (zero height jump!)
                  _buildPillToolbar(
                    context,
                    assets: assets,
                    tags: tags,
                    currencies: currencies,
                    diyConfig: diyConfig,
                  ),
                ],
              ),
            ),
          ),

          // Unified Bottom Panel Slot (Mobile)
          if (_panelMode != _BottomPanelMode.osKeyboard)
            Container(
              key: const Key('editor-bottom-panel-slot'),
              height: panelSlotHeight,
              color: trayColor,
              child: _panelMode == _BottomPanelMode.frequentRemarks
                  ? _buildFrequentRemarksPanel(
                      context,
                      categories: categories,
                      selectedCategory: selectedCat,
                      bottomSafePadding: bottomSafePadding,
                    )
                  : SingleChildScrollView(
                      physics: const ClampingScrollPhysics(),
                      child: Padding(
                        padding: EdgeInsets.only(bottom: bottomSafePadding),
                        child: RecordCustomKeypad(
                          amountText: amount.text,
                          enabled: canSubmit,
                          busy: busy,
                          enableMultiplyDivide: enableMulDiv,
                          onKeyTap: _onKeypadKey,
                          onBackspace: () => _onKeypadKey('BACKSPACE'),
                          onClearAll: () => _onKeypadKey('CLEAR'),
                          onEvaluate: _evaluateInPlace,
                          onSave: () => unawaited(_save(stayAndReset: false)),
                          onSaveAndNew: () =>
                              unawaited(_save(stayAndReset: true)),
                        ),
                      ),
                    ),
            ),
        ],
      ),
    );
  }

  Widget _buildDesktopActionBar(
    BuildContext context, {
    required Color trayColor,
    required bool remarksEnabled,
    required bool pendingOp,
    required bool canSubmit,
  }) {
    final cs = Theme.of(context).colorScheme;
    final modLabel = DesktopAdaptive.primaryModifierLabel(context);
    final fullSaveAndAgainLabel = '再记 ($modLabel+Enter)';
    final fullSaveLabel = pendingOp
        ? '= (Enter)'
        : (busy ? '保存中…' : '保存 (Enter)');
    final compactSaveLabel = pendingOp ? '=' : (busy ? '保存中…' : '保存');

    final leftButtons = <Widget>[
      if (remarksEnabled)
        _DesktopActionToggleChip(
          buttonKey: const Key('desktop-toggle-remarks'),
          icon: Icons.speaker_notes_outlined,
          label: '常用备注',
          active: _desktopRemarksExpanded,
          onTap: busy ? null : _toggleDesktopRemarksPanel,
        ),
      _DesktopActionToggleChip(
        buttonKey: const Key('desktop-toggle-keypad'),
        icon: Icons.calculate_outlined,
        label: '小键盘',
        active: _desktopKeypadExpanded,
        onTap: busy ? null : _toggleDesktopKeypadPanel,
      ),
    ];

    return TextFieldTapRegion(
      child: ExcludeFocus(
        child: LayoutBuilder(
          builder: (context, barConstraints) {
            final textScale = MediaQuery.textScalerOf(
              context,
            ).scale(1.0).clamp(1.0, 2.0);
            final compactBar = barConstraints.maxWidth < 550.0 * textScale;
            final saveAndAgainButton = TallySoftButton(
              key: const Key('desktop-save-and-again'),
              compact: true,
              minimumSize: const Size(0, 34),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              onPressed: canSubmit ? _triggerDesktopSaveAndAgain : null,
              child: Text(
                compactBar ? '再记' : fullSaveAndAgainLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            );
            final saveButton = FilledButton(
              key: const Key('desktop-save-button'),
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                minimumSize: const Size(0, 34),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              onPressed: canSubmit
                  ? (pendingOp
                        ? _evaluateInPlace
                        : () => unawaited(_save(stayAndReset: false)))
                  : null,
              child: Text(
                compactBar ? compactSaveLabel : fullSaveLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
            );
            final rightButtons = <Widget>[
              compactBar
                  ? Tooltip(
                      message: fullSaveAndAgainLabel,
                      child: saveAndAgainButton,
                    )
                  : saveAndAgainButton,
              compactBar
                  ? Tooltip(message: fullSaveLabel, child: saveButton)
                  : saveButton,
            ];

            return Container(
              key: const Key('desktop-editor-action-bar'),
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
              decoration: BoxDecoration(
                color: trayColor,
                border: Border(
                  top: BorderSide(
                    color: cs.outlineVariant.withValues(alpha: 0.35),
                    width: 0.6,
                  ),
                ),
              ),
              child: OverflowBar(
                alignment: MainAxisAlignment.spaceBetween,
                overflowAlignment: OverflowBarAlignment.end,
                spacing: 8,
                overflowSpacing: 6,
                children: [
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: leftButtons,
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    alignment: WrapAlignment.end,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: rightButtons,
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildFrequentRemarksPanel(
    BuildContext context, {
    required List<RecordCategory> categories,
    required RecordCategory? selectedCategory,
    required double bottomSafePadding,
  }) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final trayColor = isDark
        ? cs.surfaceContainerLowest
        : cs.surfaceContainerLow;
    final remarksAsync = ref.watch(allRemarksProvider(null));
    final allBookCatsMap = ref.watch(allBookCategoriesMapProvider).value;
    final knownCategoriesById = <int, RecordCategory>{
      for (final c in categories) c.id: c,
      ...?allBookCatsMap,
    };
    final effectiveSelectedCat =
        selectedCategory ??
        (categoryId == null ? null : knownCategoriesById[categoryId!]);

    final rows = remarksAsync.value;
    var displayedRemarks = const <Remark>[];
    var scopeLabel = effectiveSelectedCat?.name ?? '全部';
    var canToggleScope = false;

    if (rows != null) {
      final allDeduped = _deduplicateAndSortRemarks(rows);
      final allUnique = allDeduped.take(36).toList();

      if (categoryId == null || effectiveSelectedCat == null) {
        displayedRemarks = allUnique;
        scopeLabel = '全部';
      } else {
        final selCat = effectiveSelectedCat;
        final selName = selCat.name.trim();
        final familyCatIds = <int>{categoryId!, noRef};
        if (selCat.parentCatId != noRef && selCat.parentCatId != -1) {
          familyCatIds.add(selCat.parentCatId);
        }
        for (final c in knownCategoriesById.values) {
          if (c.parentCatId == selCat.id || c.name.trim() == selName) {
            familyCatIds.add(c.id);
          }
        }
        final familyDeduped = _deduplicateAndSortRemarks(
          rows.where((r) => familyCatIds.contains(r.recordCatId)),
          prioritizeExactCategoryId: categoryId,
        );
        final familyUnique = familyDeduped.take(36).toList();
        canToggleScope =
            familyUnique.isNotEmpty && allDeduped.length > familyDeduped.length;

        if (familyUnique.isEmpty && allUnique.isNotEmpty) {
          displayedRemarks = allUnique;
          scopeLabel = '全部';
        } else if (_remarksShowAllScope && canToggleScope) {
          displayedRemarks = allUnique;
          scopeLabel = '全部';
        } else {
          displayedRemarks = familyUnique;
          scopeLabel = selCat.name;
        }
      }
    }

    final scopeBadgeBg = cs.secondaryContainer.withAlpha(isDark ? 165 : 150);
    final Widget scopeBadgeWidget = canToggleScope
        ? Material(
            color: scopeBadgeBg,
            shape: const StadiumBorder(side: BorderSide.none),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: const Key('editor-remarks-scope-toggle'),
              onTap: busy
                  ? null
                  : () => setState(
                      () => _remarksShowAllScope = !_remarksShowAllScope,
                    ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        scopeLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: cs.onSecondaryContainer,
                        ),
                      ),
                    ),
                    const SizedBox(width: 3),
                    Icon(
                      Icons.swap_horiz_rounded,
                      size: 12,
                      color: cs.onSecondaryContainer,
                    ),
                  ],
                ),
              ),
            ),
          )
        : Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
            decoration: ShapeDecoration(
              color: scopeBadgeBg,
              shape: const StadiumBorder(side: BorderSide.none),
            ),
            child: Text(
              scopeLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: cs.onSecondaryContainer,
              ),
            ),
          );

    return TextFieldTapRegion(
      child: ExcludeFocus(
        child: Container(
          key: const Key('editor-frequent-remarks-panel'),
          padding: EdgeInsets.only(bottom: bottomSafePadding),
          decoration: BoxDecoration(color: trayColor),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 6, 8, 4),
                child: Row(
                  children: [
                    Icon(
                      Icons.speaker_notes_outlined,
                      size: 16,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '常用备注',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      fit: FlexFit.tight,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: scopeBadgeWidget,
                      ),
                    ),
                    TextButton.icon(
                      key: const Key('editor-remarks-btn'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      onPressed: busy ? null : _openRemarksManager,
                      icon: const Icon(Icons.settings_outlined, size: 15),
                      label: const Text('管理', style: TextStyle(fontSize: 12)),
                    ),
                    IconButton(
                      key: const Key('editor-remarks-back-keypad-btn'),
                      tooltip: DesktopAdaptive.isDesktop(context)
                          ? '收起常用备注'
                          : '返回数字键盘',
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                        DesktopAdaptive.isDesktop(context)
                            ? Icons.keyboard_arrow_down_rounded
                            : Icons.dialpad_rounded,
                        size: 18,
                      ),
                      onPressed: busy ? null : _activateCustomKeypad,
                    ),
                  ],
                ),
              ),
              Expanded(
                child: remarksAsync.when(
                  loading: () => const Center(
                    child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                  error: (_, _) => Center(
                    child: Text(
                      '常用备注加载失败',
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                  data: (_) {
                    if (displayedRemarks.isEmpty) {
                      return Center(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 24,
                            vertical: 4,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '暂无常用备注，记账后自动统计，也可手动添加',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(height: 10),
                              TallySoftButton.icon(
                                key: const Key('editor-remarks-empty-add-btn'),
                                compact: true,
                                onPressed: busy ? null : _openRemarksManager,
                                icon: const Icon(Icons.add_rounded, size: 16),
                                label: const Text(
                                  '去添加',
                                  style: TextStyle(fontSize: 12.5),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    }
                    return SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
                      child: Wrap(
                        key: const Key('frequent_remark_chips'),
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final r in displayedRemarks)
                            ActionChip(
                              key: Key('remark_chip_${r.id}'),
                              visualDensity: VisualDensity.compact,
                              side: BorderSide.none,
                              shape: const StadiumBorder(),
                              backgroundColor: isDark
                                  ? cs.surfaceContainerHigh
                                  : cs.surface,
                              avatar: remark.text.trim() == r.content.trim()
                                  ? const Icon(Icons.check, size: 15)
                                  : null,
                              label: Text(
                                r.content,
                                style: const TextStyle(fontSize: 12.5),
                              ),
                              onPressed: busy
                                  ? null
                                  : () {
                                      setState(() {
                                        remark.value = TextEditingValue(
                                          text: r.content,
                                          selection: TextSelection.collapsed(
                                            offset: r.content.length,
                                          ),
                                        );
                                        _savedAndResetBanner = false;
                                      });
                                      _activateCustomKeypad();
                                    },
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPillToolbar(
    BuildContext context, {
    required List<Asset> assets,
    required List<Tag> tags,
    required List<Currency> currencies,
    required DiyToolbarConfig diyConfig,
  }) {
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final currentAsset = assets.where((a) => a.id == assetId).firstOrNull;
    final configuredDefaultId = diyConfig.autoSelectDefaultAccount
        ? diyConfig.defaultAccountId
        : noRef;
    final selectedTags = tags
        .where((t) => selectedTagIds.contains(t.tagId))
        .toList();

    Widget pill({
      Key? key,
      IconData? icon,
      Widget? leading,
      Color? accentColor,
      required String label,
      bool active = false,
      VoidCallback? onTap,
    }) {
      final bgColor = active
          ? (accentColor != null
                ? accentColor.withValues(alpha: isDark ? 0.22 : 0.14)
                : cs.secondaryContainer)
          : (isDark
                ? cs.surfaceContainerHighest.withAlpha(115)
                : cs.surfaceContainerLow);
      final textColor = active
          ? (accentColor != null ? cs.onSurface : cs.onSecondaryContainer)
          : cs.onSurface;
      return Padding(
        padding: EdgeInsets.only(right: isDesktop ? 0 : 6),
        child: Material(
          color: bgColor,
          shape: const StadiumBorder(side: BorderSide.none),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: key,
            canRequestFocus: !isDesktop,
            onTap: busy ? null : onTap,
            child: Padding(
              padding: isDesktop
                  ? const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5)
                  : const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (leading != null)
                    leading
                  else if (icon != null)
                    Icon(
                      icon,
                      size: 14,
                      color: active ? cs.onSecondaryContainer : cs.primary,
                    ),
                  const SizedBox(width: 4),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                      color: textColor,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final currentAssetVisual = currentAsset == null
        ? null
        : resolveAssetVisual(
            iconKey: currentAsset.icon,
            colorHex: currentAsset.color,
            name: currentAsset.name,
            assetType: currentAsset.type,
            subType: currentAsset.subType,
          );

    final pills = <Widget>[
      if (type != RecordType.transfer)
        pill(
          key: const Key('asset'),
          icon: currentAsset == null
              ? Icons.account_balance_wallet_outlined
              : null,
          leading: currentAsset == null
              ? null
              : AssetIconAvatar(
                  iconKey: currentAsset.icon,
                  colorHex: currentAsset.color,
                  name: currentAsset.name,
                  assetType: currentAsset.type,
                  subType: currentAsset.subType,
                  size: 18,
                  selected: true,
                ),
          accentColor: currentAssetVisual?.color,
          label: currentAsset?.name ?? '不选账户',
          active: currentAsset != null,
          onTap: () => unawaited(
            _openAccountPickerSheet(
              title: '选择账户',
              assets: assets,
              currentId: currentAsset?.id ?? noRef,
              allowNone: true,
              defaultAccountId: configuredDefaultId,
              onSelected: (v) => setState(() {
                _userTouchedAsset = true;
                _assetAutoLinked = false;
                final prevAssetId = assetId;
                final prevAc = _currencyOf(prevAssetId);
                final nextAc = _currencyOf(v);
                if (prevAssetId != v &&
                    (_preservingLoadedConversion || prevAc != nextAc)) {
                  _preservingLoadedConversion = false;
                  convertedEdited = false;
                }
                if (_isQuickDebtRepay && (v == noRef || prevAc != nextAc)) {
                  discount.clear();
                }
                assetId = v;
                _autoConvert();
              }),
            ),
          ),
        ),
      pill(
        key: const Key('editor-date-pill'),
        icon: Icons.schedule_rounded,
        label: _formatDatePillLabel(time),
        onTap: () => unawaited(_pickTime()),
      ),
    ];

    final (sc, _) = _currencies();
    final scSymbol = _symbolForCurrency(sc, currencies);
    final acForQuickDisc = _currencyOf(assetId);
    final acSymbolForQuickDisc = _symbolForCurrency(acForQuickDisc, currencies);

    for (final item in diyConfig.items) {
      switch (item.action) {
        case DiyToolbarAction.tags:
          if (!_isQuickDebtOrDepositMode &&
              (item.enabled || selectedTagIds.isNotEmpty)) {
            final String tagLabel;
            if (selectedTags.isEmpty) {
              tagLabel = '标签';
            } else if (selectedTags.length == 1) {
              tagLabel = selectedTags.first.name;
            } else {
              tagLabel =
                  '${selectedTags.first.name} +${selectedTags.length - 1}';
            }
            pills.add(
              pill(
                key: const Key('editor-tags-pill'),
                icon: Icons.tag_rounded,
                label: tagLabel,
                active: selectedTagIds.isNotEmpty,
                onTap: () => unawaited(_openTagPickerSheet(tags)),
              ),
            );
          }

        case DiyToolbarAction.discount:
          if ((type == RecordType.expense ||
                  type == RecordType.income ||
                  type == RecordType.transfer ||
                  _isQuickDebtRepay) &&
              (item.enabled || discount.text.trim().isNotEmpty)) {
            final discCurr = _isQuickDebtRepay ? acForQuickDisc : sc;
            final discSym = _isQuickDebtRepay ? acSymbolForQuickDisc : scSymbol;
            final discRaw = discount.text.trim();
            final hasDisc = discRaw.isNotEmpty;
            String discLabel = '优惠';
            if (hasDisc) {
              try {
                discLabel = '优惠 $discSym${parseAmount(discRaw).decimal}';
              } on Failure {
                discLabel = '优惠 $discSym$discRaw';
              }
            }
            pills.add(
              pill(
                key: const Key('editor-discount-pill'),
                icon: Icons.local_offer_outlined,
                label: discLabel,
                active: hasDisc,
                onTap: () {
                  if (_isQuickDebtRepay && assetId == noRef) {
                    if (discount.text.trim().isNotEmpty) {
                      setState(() {
                        discount.clear();
                        error = null;
                      });
                    }
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      const SnackBar(content: Text('填写还款优惠前请先选择扣款账户')),
                    );
                    return;
                  }
                  unawaited(
                    _openDiscountDialog(
                      currencyCode: discCurr,
                      currencySymbol: discSym,
                    ),
                  );
                },
              ),
            );
          }

        case DiyToolbarAction.images:
          if (!_isQuickDebtOrDepositMode &&
              (item.enabled || imageNames.isNotEmpty)) {
            pills.add(
              pill(
                key: const Key('editor-images-pill'),
                icon: Icons.photo_camera_back_outlined,
                label: imageNames.isEmpty ? '图片' : '图片(${imageNames.length})',
                active: _attachmentsExpanded || imageNames.isNotEmpty,
                onTap: () => setState(
                  () => _attachmentsExpanded = !_attachmentsExpanded,
                ),
              ),
            );
          }

        case DiyToolbarAction.location:
          if (!_isQuickDebtOrDepositMode &&
              (item.enabled || (location != null && !location!.isEmpty))) {
            final hasLoc = location != null && !location!.isEmpty;
            pills.add(
              pill(
                key: const Key('record-location-tile'),
                icon: Icons.place_outlined,
                label: hasLoc ? location!.displayLabel : '地点',
                active: hasLoc,
                onTap: () => unawaited(_pickLocation()),
              ),
            );
          }

        case DiyToolbarAction.currency:
          if (type != RecordType.transfer &&
              (!_isQuickDebtOrDepositMode ||
                  _resolveActiveQuickTargetDebt() == null)) {
            final acctCurr = _currencyOf(assetId);
            if ((item.enabled && currencies.length > 1) ||
                (sourceCurrency != null && sc != acctCurr)) {
              pills.add(
                pill(
                  key: const Key('editor-currency-pill'),
                  icon: Icons.currency_exchange_rounded,
                  label: sc,
                  active: sc != acctCurr,
                  onTap: () => unawaited(_openCurrencyPickerSheet(currencies)),
                ),
              );
            }
          }

        case DiyToolbarAction.excludeExIn:
          if (!_isNonCategoryMode && (item.enabled || excludeExIn)) {
            pills.add(
              pill(
                key: const Key('editor-exclude-exin-pill'),
                icon: excludeExIn
                    ? Icons.visibility_off_outlined
                    : Icons.analytics_outlined,
                label: '不计收支',
                active: excludeExIn,
                onTap: () => setState(() => excludeExIn = !excludeExIn),
              ),
            );
          }

        case DiyToolbarAction.excludeBudget:
          if (!_isNonCategoryMode && (item.enabled || excludeBudget)) {
            pills.add(
              pill(
                key: const Key('editor-exclude-budget-pill'),
                icon: excludeBudget
                    ? Icons.do_not_disturb_on_outlined
                    : Icons.pie_chart_outline_rounded,
                label: '不计预算',
                active: excludeBudget,
                onTap: () => setState(() {
                  _userTouchedExcludeBudget = true;
                  excludeBudget = !excludeBudget;
                }),
              ),
            );
          }

        case DiyToolbarAction.templates:
        case DiyToolbarAction.frequentRemarks:
        case DiyToolbarAction.keypadMultiplyDivide:
        case DiyToolbarAction.autoSelectFirstCategory:
        case DiyToolbarAction.autoLinkCategoryAccount:
          break;
      }
    }

    if (isDesktop) {
      return ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 30),
        child: Padding(
          key: const Key('editor-pill-toolbar'),
          padding: const EdgeInsets.fromLTRB(12, 2, 12, 4),
          child: Wrap(spacing: 5, runSpacing: 4, children: pills),
        ),
      );
    }

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 38),
      child: SingleChildScrollView(
        key: const Key('editor-pill-toolbar'),
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
        child: Row(children: pills),
      ),
    );
  }
}

class _DiscountEditDialog extends StatefulWidget {
  const _DiscountEditDialog({
    required this.initialText,
    required this.currencyCode,
    required this.currencySymbol,
    this.maxGrossMinor,
  });

  final String initialText;
  final String currencyCode;
  final String currencySymbol;
  final BigInt? maxGrossMinor;

  @override
  State<_DiscountEditDialog> createState() => _DiscountEditDialogState();
}

class _DiscountEditDialogState extends State<_DiscountEditDialog> {
  late final TextEditingController _ctrl;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialText);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final trimmed = _ctrl.text.trim();
    if (trimmed.isEmpty) {
      Navigator.of(context).pop('');
      return;
    }
    try {
      final parsed = parseAmount(trimmed);
      if (parsed.isNegative) {
        setState(() => _errorText = '优惠金额不能为负数');
        return;
      }
      if (widget.maxGrossMinor != null &&
          widget.maxGrossMinor! > BigInt.zero &&
          parsed.storageMinor > widget.maxGrossMinor!) {
        setState(() => _errorText = '优惠金额不能大于原金额');
        return;
      }
      Navigator.of(context).pop(parsed.isZero ? '' : parsed.decimal);
    } on Failure catch (e) {
      setState(() => _errorText = safeMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final showClear =
        widget.initialText.trim().isNotEmpty || _ctrl.text.trim().isNotEmpty;

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20, isDialog ? 16 : 12, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '设置优惠金额',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (isDialog) ...[
                const SizedBox(width: 8),
                CloseButton(onPressed: () => Navigator.of(context).pop()),
              ] else if (showClear)
                TextButton(
                  key: const Key('discount-clear-btn'),
                  onPressed: () => Navigator.of(context).pop(''),
                  child: const Text('清空'),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '记录立减、红包或满减优惠（单位：${widget.currencyCode}）',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            key: const Key('discount'),
            controller: _ctrl,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            textInputAction: TextInputAction.done,
            inputFormatters: amountInputFormatters,
            onChanged: (_) {
              setState(() {
                _errorText = null;
              });
            },
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              labelText: '优惠金额',
              hintText: '0.00',
              prefixText: '${widget.currencySymbol} ',
              errorText: _errorText,
            ),
          ),
          const SizedBox(height: 20),
          if (isDialog)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (showClear) ...[
                  TextButton(
                    key: const Key('discount-clear-btn'),
                    onPressed: () => Navigator.of(context).pop(''),
                    child: const Text('清空'),
                  ),
                  const Spacer(),
                ],
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  key: const Key('discount-confirm-btn'),
                  onPressed: _submit,
                  child: const Text('确定'),
                ),
              ],
            )
          else
            Row(
              children: [
                Expanded(
                  child: TallySoftButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    key: const Key('discount-confirm-btn'),
                    onPressed: _submit,
                    child: const Text('确定'),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _LocationEditSheetOrDialog extends StatefulWidget {
  const _LocationEditSheetOrDialog({this.initial});

  final BillLocationInfo? initial;

  @override
  State<_LocationEditSheetOrDialog> createState() =>
      _LocationEditSheetOrDialogState();
}

class _LocationEditSheetOrDialogState
    extends State<_LocationEditSheetOrDialog> {
  late final TextEditingController _simpleController;
  late final TextEditingController _detailController;
  String? _error;

  @override
  void initState() {
    super.initState();
    _simpleController = TextEditingController(
      text: widget.initial?.simpleName ?? '',
    );
    _detailController = TextEditingController(text: widget.initial?.name ?? '');
  }

  @override
  void dispose() {
    _simpleController.dispose();
    _detailController.dispose();
    super.dispose();
  }

  void _save() {
    try {
      final loc = BillLocationInfo(
        simpleName: _simpleController.text,
        name: _detailController.text,
        latitude: widget.initial?.latitude,
        longitude: widget.initial?.longitude,
      );
      Navigator.pop(context, loc);
    } on Failure catch (e) {
      setState(() => _error = e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final fieldGap = isDialog ? 12.0 : 10.0;

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20, isDialog ? 16 : 12, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '设置消费地点',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (isDialog) ...[
                const SizedBox(width: 8),
                CloseButton(onPressed: () => Navigator.pop(context)),
              ] else
                TextButton(
                  key: const Key('loc-clear-btn'),
                  onPressed: () => Navigator.pop(context, BillLocationInfo()),
                  child: const Text('清除地点'),
                ),
            ],
          ),
          const SizedBox(height: 14),
          TextField(
            key: const Key('loc-simple-name'),
            controller: _simpleController,
            decoration: const InputDecoration(labelText: '地点简称（如：人民广场）'),
          ),
          SizedBox(height: fieldGap),
          TextField(
            key: const Key('loc-detail-name'),
            controller: _detailController,
            decoration: const InputDecoration(labelText: '详细地址（选填）'),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
          ],
          const SizedBox(height: 20),
          if (isDialog)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  key: const Key('loc-clear-btn'),
                  onPressed: () => Navigator.pop(context, BillLocationInfo()),
                  child: const Text('清除地点'),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  key: const Key('loc-save-btn'),
                  onPressed: _save,
                  child: const Text('确定'),
                ),
              ],
            )
          else
            Row(
              children: [
                Expanded(
                  child: TallySoftButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('取消'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    key: const Key('loc-save-btn'),
                    onPressed: _save,
                    child: const Text('确定'),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _ConversionEditDialog extends StatefulWidget {
  const _ConversionEditDialog({
    required this.initialText,
    required this.initialEdited,
    required this.isTransfer,
    this.convertsGrossAmount = false,
    required this.sourceCurrency,
    required this.sourceSymbol,
    required this.targetCurrency,
    required this.amountText,
    this.discountMinor,
    required this.rates,
  });

  final String initialText;
  final bool initialEdited;
  final bool isTransfer;
  final bool convertsGrossAmount;
  final String sourceCurrency;
  final String sourceSymbol;
  final String targetCurrency;
  final String amountText;
  final BigInt? discountMinor;
  final RateTable? rates;

  @override
  State<_ConversionEditDialog> createState() => _ConversionEditDialogState();
}

class _ConversionEditDialogState extends State<_ConversionEditDialog> {
  late final TextEditingController _ctrl;
  late bool _edited;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialText);
    _edited = widget.initialEdited;
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _recalcFromRates() {
    final rates = widget.rates;
    final rawAmt = widget.amountText.trim();
    String next = '';
    if (rates != null && rawAmt.isNotEmpty) {
      try {
        final grossMinor = evaluateKeypadExpression(rawAmt).clampedMinor;
        final disc = widget.discountMinor ?? BigInt.zero;
        final convertsGross = widget.isTransfer || widget.convertsGrossAmount;
        final netMinor = !convertsGross && disc > BigInt.zero
            ? (grossMinor > disc ? grossMinor - disc : BigInt.zero)
            : grossMinor;
        next = formatMinor(
          rates.convert(netMinor, widget.sourceCurrency, widget.targetCurrency),
        );
      } on Failure {
        next = '';
      }
    }
    setState(() {
      _ctrl.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: next.length),
      );
      _edited = false;
      _errorText = null;
    });
  }

  void _submit() {
    final trimmed = _ctrl.text.trim();
    if (trimmed.isEmpty) {
      Navigator.of(context).pop((text: '', edited: false));
      return;
    }
    try {
      final parsed = parseAmount(trimmed);
      Navigator.of(context).pop((text: parsed.decimal, edited: _edited));
    } on Failure catch (e) {
      setState(() => _errorText = safeMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDialog = DesktopAdaptive.useCenteredModalDialog(context);
    final srcDisplay = widget.amountText.trim().isEmpty
        ? '0.00'
        : widget.amountText.trim();
    final fieldLabel = widget.isTransfer
        ? '转入金额（${widget.targetCurrency}）'
        : '折合入账（${widget.targetCurrency}）';

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20, isDialog ? 16 : 12, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isDialog)
            Row(
              children: [
                Expanded(
                  child: Text(
                    fieldLabel,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                CloseButton(onPressed: () => Navigator.of(context).pop()),
              ],
            )
          else
            Text(
              fieldLabel,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          const SizedBox(height: 6),
          Text(
            '原币金额：${widget.sourceCurrency} ${widget.sourceSymbol} $srcDisplay',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            key: const Key('converted'),
            controller: _ctrl,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            textInputAction: TextInputAction.done,
            inputFormatters: amountInputFormatters,
            onChanged: (_) => setState(() {
              _edited = true;
              _errorText = null;
            }),
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              labelText: fieldLabel,
              prefixText: '${widget.targetCurrency} ',
              errorText: _errorText,
            ),
          ),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              key: const Key('auto-convert-btn'),
              onPressed: _recalcFromRates,
              icon: const Icon(Icons.sync_rounded, size: 16),
              label: const Text('按汇率算'),
            ),
          ),
          const SizedBox(height: 14),
          if (isDialog)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  key: const Key('converted-confirm-btn'),
                  onPressed: _submit,
                  child: const Text('确定'),
                ),
              ],
            )
          else
            Row(
              children: [
                Expanded(
                  child: TallySoftButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    key: const Key('converted-confirm-btn'),
                    onPressed: _submit,
                    child: const Text('确定'),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _DesktopActionToggleChip extends StatelessWidget {
  const _DesktopActionToggleChip({
    required this.buttonKey,
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final Key buttonKey;
  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bgColor = active
        ? cs.secondaryContainer
        : (isDark ? cs.surfaceContainerHigh : cs.surface);
    final fgColor = active ? cs.onSecondaryContainer : cs.onSurfaceVariant;

    return Material(
      color: bgColor,
      borderRadius: BorderRadius.circular(10),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: buttonKey,
        canRequestFocus: false,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: fgColor),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  color: fgColor,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
