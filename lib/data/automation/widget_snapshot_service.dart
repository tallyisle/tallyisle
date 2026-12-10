import 'dart:async' show FutureOr;

import 'package:drift/drift.dart';

import '../../domain/model/codes.dart';
import '../../domain/rules/app_settings_rules.dart'
    show AppSettings, appSettingsPreferenceKey;
import '../../domain/rules/auto_map_rules.dart' show autoMapDraftKey;
import '../../domain/rules/billing_period.dart';
import '../../domain/rules/budget_rules.dart' show BudgetMode, BudgetTypeCode;
import '../../domain/rules/income_expense.dart';
import '../../platform/app_widgets.dart';
import '../../platform/files.dart';
import '../budget/budget_service.dart';
import '../db/database.dart';
import '../db/failures.dart';
import '../repo/ledger_queries.dart' show statEntryOf;

/// Computes exact `BigInt` period/today/budget snapshots and synchronizes them to
/// Android home-screen `AppWidgetProvider`s (`docs/modules/url-scheme-widgets.md` R4, R5, `ADR-008`, `ADR-011`).
final class WidgetSnapshotService {
  WidgetSnapshotService(
    this.db, {
    AppWidgetBridge? bridge,
    FutureOr<bool> Function()? isAppLocked,
  }) : _bridge = bridge ?? createAppWidgetBridge(),
       _isAppLocked = isAppLocked;

  final AppDatabase db;
  final AppWidgetBridge _bridge;
  final FutureOr<bool> Function()? _isAppLocked;
  bool _pendingDeferredSync = false;

  FutureOr<bool> _checkLocked() {
    final fn = _isAppLocked;
    if (fn == null) return false;
    return fn();
  }

  /// `true` when at least one widget sync was intercepted while `AppLock` was
  /// locked and is waiting to be flushed once unlocked (`P1-08`).
  bool get hasPendingDeferredSync => _pendingDeferredSync;

  Capability get capability => _bridge.capability;

  /// Computes the live widget snapshot for `current_book_id` as of [now].
  Future<WidgetSnapshotPayload> computeCurrentSnapshot({
    DateTime? now,
  }) => guardDatabase(() async {
    final moment = (now ?? DateTime.fromMillisecondsSinceEpoch(db.nowMs()))
        .toLocal();

    final pref = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(prefKeyCurrentBookId))).getSingleOrNull();
    final currentBookId = int.tryParse(pref?.value ?? '') ?? 1;

    final book =
        await (db.select(
          db.accountBooks,
        )..where((t) => t.id.equals(currentBookId))).getSingleOrNull() ??
        await (db.select(db.accountBooks)
              ..orderBy([(t) => OrderingTerm.asc(t.id)])
              ..limit(1))
            .getSingleOrNull();

    final draftCountExpr = db.autoMaps.id.count();
    final pendingDraftCount =
        await (db.selectOnly(db.autoMaps)
              ..addColumns([draftCountExpr])
              ..where(db.autoMaps.key.equals(autoMapDraftKey)))
            .map((row) => row.read(draftCountExpr) ?? 0)
            .getSingle();

    final appSettingsRow = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(appSettingsPreferenceKey))).getSingleOrNull();
    // Privacy policy: widgets mask amounts ONLY when global `hideAssetMoney` is
    // enabled, and do NOT permanently mask merely because AppLock is configured.
    final hideMoney = AppSettings.parse(appSettingsRow?.value).hideAssetMoney;

    if (book == null) {
      return WidgetSnapshotPayload.empty(
        updatedAtMs: moment.millisecondsSinceEpoch,
        pendingDraftCount: pendingDraftCount,
        hideMoney: hideMoney,
      );
    }

    final period = BillingPeriod.containing(moment, book.startDay);
    final periodRecords =
        await (db.select(db.records)..where(
              (t) =>
                  t.accountBookId.equals(book.id) &
                  t.recordTime.isBetweenValues(period.startMs, period.endMs) &
                  t.type.equals(RecordType.reimburseReceipt).not() &
                  t.type.equals(RecordType.balanceAdjust).not(),
            ))
            .get();

    final periodSummary = aggregateIncomeExpense(
      periodRecords.map(statEntryOf),
      scope: StatScope.home,
    );

    final todayStart = DateTime(moment.year, moment.month, moment.day);
    final todayEnd = DateTime(
      moment.year,
      moment.month,
      moment.day + 1,
    ).subtract(const Duration(milliseconds: 1));
    final todayStartMs = todayStart.millisecondsSinceEpoch;
    final todayEndMs = todayEnd.millisecondsSinceEpoch;

    final List<LedgerRecord> todayRecords;
    if (todayStartMs >= period.startMs && todayEndMs <= period.endMs) {
      todayRecords = periodRecords
          .where(
            (r) => r.recordTime >= todayStartMs && r.recordTime <= todayEndMs,
          )
          .toList(growable: false);
    } else {
      todayRecords =
          await (db.select(db.records)..where(
                (t) =>
                    t.accountBookId.equals(book.id) &
                    t.recordTime.isBetweenValues(todayStartMs, todayEndMs) &
                    t.type.equals(RecordType.reimburseReceipt).not() &
                    t.type.equals(RecordType.balanceAdjust).not(),
              ))
              .get();
    }
    final todaySummary = aggregateIncomeExpense(
      todayRecords.map(statEntryOf),
      scope: StatScope.home,
    );

    final modePref = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals('budget_mode_${book.id}'))).getSingleOrNull();
    final budgetMode = BudgetMode.fromInt(int.tryParse(modePref?.value ?? ''));
    final budgetPeriod = budgetMode == BudgetMode.yearly
        ? BillingPeriod.containingYear(moment, book.startDay)
        : period;
    final budgetSection = budgetMode.sectionFor(budgetPeriod);

    // P-10.2: Ensure cross-period budget auto-copy / carryover has run even
    // if the user hasn't opened the Budget page yet this period.
    final existingSectionBudgets =
        await (db.select(db.budgets)
              ..where(
                (t) =>
                    t.bookId.equals(book.id) &
                    t.section.equals(budgetSection) &
                    t.budgetType.equals(BudgetTypeCode.special).not(),
              )
              ..limit(1))
            .get();
    if (existingSectionBudgets.isEmpty) {
      try {
        await BudgetService(db).ensureAutoCarryoverIfNeeded(
          commandId:
              'widget-carryover-${book.id}-${budgetMode.value}-$budgetSection',
          bookId: book.id,
          mode: budgetMode,
          currentPeriod: budgetPeriod,
          startDay: book.startDay,
        );
      } catch (_) {
        // Non-fatal if concurrent transaction is active.
      }
    }

    final totalBudget =
        await (db.select(db.budgets)
              ..where(
                (t) =>
                    t.bookId.equals(book.id) &
                    t.budgetType.equals(BudgetTypeCode.total) &
                    t.recordCatId.equals(noRef) &
                    t.section.equals(budgetSection),
              )
              ..limit(1))
            .getSingleOrNull();

    BigInt? budgetRemainingMinor;
    if (totalBudget != null && totalBudget.amountMinor > BigInt.zero) {
      final List<LedgerRecord> budgetRecords;
      if (budgetMode == BudgetMode.monthly) {
        budgetRecords = periodRecords;
      } else {
        budgetRecords =
            await (db.select(db.records)..where(
                  (t) =>
                      t.accountBookId.equals(book.id) &
                      t.recordTime.isBetweenValues(
                        budgetPeriod.startMs,
                        budgetPeriod.endMs,
                      ) &
                      t.type.equals(RecordType.reimburseReceipt).not() &
                      t.type.equals(RecordType.balanceAdjust).not(),
                ))
                .get();
      }
      final rawBudgetUsed = aggregateIncomeExpense(
        budgetRecords.map(statEntryOf),
        scope: StatScope.budget,
      ).expense;
      final effectiveBudgetUsed = rawBudgetUsed < BigInt.zero
          ? BigInt.zero
          : rawBudgetUsed;
      budgetRemainingMinor = totalBudget.amountMinor - effectiveBudgetUsed;
    }

    final periodLabel = book.startDay == 1
        ? '${period.year}年${period.month}月'
        : '${period.month}月账期';

    return WidgetSnapshotPayload(
      bookName: book.name,
      periodLabel: periodLabel,
      expenseMinor: periodSummary.expense,
      incomeMinor: periodSummary.income,
      balanceMinor: periodSummary.balance,
      todayExpenseMinor: todaySummary.expense,
      budgetRemainingMinor: budgetRemainingMinor,
      updatedAtMs: moment.millisecondsSinceEpoch,
      pendingDraftCount: pendingDraftCount,
      hideMoney: hideMoney,
    );
  });

  /// Computes the latest snapshot from SQLite and pushes it to Android `AppWidgetManager`.
  ///
  /// When [isAppLocked] evaluates to `true`, never pushes plaintext financial
  /// figures to home-screen widgets; instead marks [hasPendingDeferredSync] so
  /// [flushDeferredSyncIfNeeded] refreshes the widget once upon unlock (`P1-08`).
  Future<(WidgetSnapshotPayload, Map<DesktopWidgetKind, int>)> syncToPlatform({
    DateTime? now,
  }) async {
    final preLock = _checkLocked();
    if (preLock is Future<bool> ? await preLock : preLock) {
      _pendingDeferredSync = true;
      return (
        WidgetSnapshotPayload.empty(
          updatedAtMs: (now ?? DateTime.fromMillisecondsSinceEpoch(db.nowMs()))
              .millisecondsSinceEpoch,
          hideMoney: true,
        ),
        const <DesktopWidgetKind, int>{},
      );
    }
    final snapshot = await computeCurrentSnapshot(now: now);
    final postLock = _checkLocked();
    if (postLock is Future<bool> ? await postLock : postLock) {
      _pendingDeferredSync = true;
      return (
        WidgetSnapshotPayload.empty(
          updatedAtMs: snapshot.updatedAtMs,
          hideMoney: true,
        ),
        const <DesktopWidgetKind, int>{},
      );
    }
    _pendingDeferredSync = false;
    final counts = await _bridge.updateSnapshot(snapshot);
    return (snapshot, counts);
  }

  /// Pushes a fresh snapshot to platform widgets if an earlier [syncToPlatform]
  /// call was suppressed while `AppLock` was locked.
  Future<bool> flushDeferredSyncIfNeeded({DateTime? now}) async {
    if (!_pendingDeferredSync) return false;
    final locked = _checkLocked();
    if (locked is Future<bool> ? await locked : locked) return false;
    _pendingDeferredSync = false;
    await syncToPlatform(now: now);
    return !_pendingDeferredSync;
  }

  /// Queries placed instance counts per [DesktopWidgetKind].
  Future<Map<DesktopWidgetKind, int>> getActiveWidgetCounts() =>
      _bridge.getActiveWidgetCounts();

  /// Syncs fresh data first, then requests Android 8.0+ widget pinning for [kind].
  Future<bool> requestPinWidget(DesktopWidgetKind kind, {DateTime? now}) async {
    await syncToPlatform(now: now);
    return _bridge.requestPinWidget(kind);
  }
}
