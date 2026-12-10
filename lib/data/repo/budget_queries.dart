import 'package:drift/drift.dart';

import '../../domain/model/codes.dart';
import '../../domain/rules/budget_rules.dart';
import '../db/database.dart';

/// Read-only queries for budgets and budget calculations (ADR-014).
final class BudgetQueries {
  BudgetQueries(this.db);
  final AppDatabase db;

  Stream<BudgetMode> watchBudgetMode(int bookId) {
    return (db.select(db.preferences)
          ..where((t) => t.key.equals('budget_mode_$bookId')))
        .watchSingleOrNull()
        .map(
          (p) => BudgetMode.fromInt(p == null ? 0 : int.tryParse(p.value) ?? 0),
        );
  }

  Future<BudgetMode> getBudgetMode(int bookId) async {
    final p = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals('budget_mode_$bookId'))).getSingleOrNull();
    return BudgetMode.fromInt(p == null ? 0 : int.tryParse(p.value) ?? 0);
  }

  Stream<List<Budget>> watchBudgets(int bookId, String section) {
    return (db.select(db.budgets)
          ..where(
            (t) =>
                t.bookId.equals(bookId) &
                t.section.equals(section) &
                t.budgetType.equals(BudgetTypeCode.special).not(),
          )
          ..orderBy([
            (t) => OrderingTerm(expression: t.budgetType),
            (t) => OrderingTerm(expression: t.sort),
            (t) => OrderingTerm(expression: t.id),
          ]))
        .watch();
  }

  Future<List<Budget>> getBudgets(int bookId, String section) {
    return (db.select(db.budgets)
          ..where(
            (t) =>
                t.bookId.equals(bookId) &
                t.section.equals(section) &
                t.budgetType.equals(BudgetTypeCode.special).not(),
          )
          ..orderBy([
            (t) => OrderingTerm(expression: t.budgetType),
            (t) => OrderingTerm(expression: t.sort),
            (t) => OrderingTerm(expression: t.id),
          ]))
        .get();
  }

  /// Watches all special budgets (`budget_type == 3`) belonging to [bookId].
  Stream<List<Budget>> watchSpecialBudgets(int bookId) {
    return (db.select(db.budgets)
          ..where(
            (t) =>
                t.bookId.equals(bookId) &
                t.budgetType.equals(BudgetTypeCode.special),
          )
          ..orderBy([
            (t) => OrderingTerm(expression: t.sort),
            (t) =>
                OrderingTerm(expression: t.createDate, mode: OrderingMode.desc),
            (t) => OrderingTerm(expression: t.id, mode: OrderingMode.desc),
          ]))
        .watch();
  }

  /// Fetches all special budgets (`budget_type == 3`) belonging to [bookId].
  Future<List<Budget>> getSpecialBudgets(int bookId) {
    return (db.select(db.budgets)
          ..where(
            (t) =>
                t.bookId.equals(bookId) &
                t.budgetType.equals(BudgetTypeCode.special),
          )
          ..orderBy([
            (t) => OrderingTerm(expression: t.sort),
            (t) =>
                OrderingTerm(expression: t.createDate, mode: OrderingMode.desc),
            (t) => OrderingTerm(expression: t.id, mode: OrderingMode.desc),
          ]))
        .get();
  }

  SimpleSelectStatement<$RecordsTable, LedgerRecord> _buildRangeRecordsQuery(
    int bookId, {
    int? startMs,
    int? endMs,
  }) {
    return db.select(db.records)
      ..where((t) {
        Expression<bool> pred =
            t.accountBookId.equals(bookId) &
            t.type.isNotIn([
              RecordType.balanceAdjust,
              RecordType.reimburseReceipt,
            ]);
        if (startMs != null) {
          pred = pred & t.recordTime.isBiggerOrEqualValue(startMs);
        }
        if (endMs != null) {
          pred = pred & t.recordTime.isSmallerOrEqualValue(endMs);
        }
        return pred;
      })
      ..orderBy([
        (t) => OrderingTerm(expression: t.recordTime, mode: OrderingMode.desc),
      ]);
  }

  /// Watches book bills within optional closed bounds `[startMs, endMs]`,
  /// excluding balance adjustment (type 4) and reimbursement receipt (type 15).
  Stream<List<LedgerRecord>> watchBudgetRangeRecords(
    int bookId, {
    int? startMs,
    int? endMs,
  }) => _buildRangeRecordsQuery(bookId, startMs: startMs, endMs: endMs).watch();

  /// Fetches book bills within optional closed bounds `[startMs, endMs]`,
  /// excluding balance adjustment (type 4) and reimbursement receipt (type 15).
  Future<List<LedgerRecord>> getBudgetRangeRecords(
    int bookId, {
    int? startMs,
    int? endMs,
  }) => _buildRangeRecordsQuery(bookId, startMs: startMs, endMs: endMs).get();

  Selectable<QueryRow> _buildRecordTagIdsSelect(
    int bookId, {
    int? startMs,
    int? endMs,
  }) {
    final sql = StringBuffer(
      'SELECT tr.record_id AS rid, tr.tag_id AS tid '
      'FROM tag_record tr '
      'INNER JOIN record r ON r.record_id = tr.record_id '
      'WHERE r.account_book_id = ? '
      'AND r.type NOT IN (?, ?)',
    );
    final vars = <Variable<Object>>[
      Variable.withInt(bookId),
      Variable.withInt(RecordType.balanceAdjust),
      Variable.withInt(RecordType.reimburseReceipt),
    ];
    if (startMs != null) {
      sql.write(' AND r.record_time >= ?');
      vars.add(Variable.withInt(startMs));
    }
    if (endMs != null) {
      sql.write(' AND r.record_time <= ?');
      vars.add(Variable.withInt(endMs));
    }
    return db.customSelect(
      sql.toString(),
      variables: vars,
      readsFrom: {db.tagRecords, db.records},
    );
  }

  static Map<String, Set<String>> _groupRecordTagRows(List<QueryRow> rows) {
    if (rows.isEmpty) return const <String, Set<String>>{};
    final map = <String, Set<String>>{};
    for (final row in rows) {
      final rid = row.read<String>('rid');
      final tid = row.read<String>('tid');
      if (rid.isNotEmpty && tid.isNotEmpty) {
        map.putIfAbsent(rid, () => <String>{}).add(tid);
      }
    }
    return map;
  }

  /// Watches `record_id -> Set<tag_id>` associations for [bookId] within
  /// optional `[startMs, endMs]` bounds.
  Stream<Map<String, Set<String>>> watchRecordTagIdsForBookRange(
    int bookId, {
    int? startMs,
    int? endMs,
  }) => _buildRecordTagIdsSelect(
    bookId,
    startMs: startMs,
    endMs: endMs,
  ).watch().map(_groupRecordTagRows);

  /// Fetches `record_id -> Set<tag_id>` associations for [bookId] within
  /// optional `[startMs, endMs]` bounds.
  Future<Map<String, Set<String>>> getRecordTagIdsForBookRange(
    int bookId, {
    int? startMs,
    int? endMs,
  }) async => _groupRecordTagRows(
    await _buildRecordTagIdsSelect(
      bookId,
      startMs: startMs,
      endMs: endMs,
    ).get(),
  );

  /// Period bills excluding balance adjustment (type 4) and reimbursement receipt (type 15).
  Stream<List<LedgerRecord>> watchBudgetPeriodRecords(
    int bookId,
    int startMs,
    int endMs,
  ) {
    return (db.select(db.records)
          ..where(
            (t) =>
                t.accountBookId.equals(bookId) &
                t.recordTime.isBiggerOrEqualValue(startMs) &
                t.recordTime.isSmallerOrEqualValue(endMs) &
                t.type.isNotIn([
                  RecordType.balanceAdjust,
                  RecordType.reimburseReceipt,
                ]),
          )
          ..orderBy([
            (t) =>
                OrderingTerm(expression: t.recordTime, mode: OrderingMode.desc),
          ]))
        .watch();
  }

  Future<List<LedgerRecord>> getBudgetPeriodRecords(
    int bookId,
    int startMs,
    int endMs,
  ) {
    return (db.select(db.records)
          ..where(
            (t) =>
                t.accountBookId.equals(bookId) &
                t.recordTime.isBiggerOrEqualValue(startMs) &
                t.recordTime.isSmallerOrEqualValue(endMs) &
                t.type.isNotIn([
                  RecordType.balanceAdjust,
                  RecordType.reimburseReceipt,
                ]),
          )
          ..orderBy([
            (t) =>
                OrderingTerm(expression: t.recordTime, mode: OrderingMode.desc),
          ]))
        .get();
  }

  Stream<List<RecordCategory>> watchBookCategories(int bookId) {
    return (db.select(db.recordCategories)
          ..where((t) => t.accountBookId.equals(bookId))
          ..orderBy([
            (t) => OrderingTerm(expression: t.sort),
            (t) => OrderingTerm(expression: t.id),
          ]))
        .watch();
  }

  Future<List<RecordCategory>> getBookCategories(int bookId) {
    return (db.select(db.recordCategories)
          ..where((t) => t.accountBookId.equals(bookId))
          ..orderBy([
            (t) => OrderingTerm(expression: t.sort),
            (t) => OrderingTerm(expression: t.id),
          ]))
        .get();
  }
}
