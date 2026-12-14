import 'package:drift/drift.dart';

import '../../domain/model/codes.dart';
import '../../domain/rules/debt_rules.dart' show LoanInfo;
import '../db/database.dart';

/// Data access queries for account bill list and reconciliation mode
/// (docs/modules/reconciliation.md R1, R2).
final class AssetFlowQueries {
  AssetFlowQueries(this.db);
  final AppDatabase db;

  /// All records associated with [assetId] across all books (R1), ordered
  /// newest first (`record_time DESC, record_id DESC`).
  ///
  /// Re-emits whenever either `record` or `asset` changes (R7).
  Stream<List<LedgerRecord>> watchAssetRecords(int assetId) {
    return db
        .customSelect(
          'SELECT * FROM record '
          'WHERE asset_id = ? OR from_asset_id = ? OR to_asset_id = ? '
          'ORDER BY record_time DESC, record_id DESC',
          variables: [
            Variable.withInt(assetId),
            Variable.withInt(assetId),
            Variable.withInt(assetId),
          ],
          readsFrom: {db.records, db.assets},
        )
        .watch()
        .map((rows) => rows.map((row) => db.records.map(row.data)).toList());
  }

  /// Watches `record_id -> record_time` for surviving deposit deduction /
  /// converted-expense bills referenced by [assetId]'s `loan_info` (`ded_rid`
  /// and `ded_list`).
  Stream<Map<String, int>> watchDepositDeductionRecordTimes(int assetId) {
    return db
        .customSelect(
          'SELECT loan_info FROM asset WHERE id = ? AND type = ?',
          variables: [
            Variable.withInt(assetId),
            Variable.withInt(AssetType.debt),
          ],
          readsFrom: {db.assets, db.records},
        )
        .watch()
        .asyncMap((rows) async {
          if (rows.isEmpty) return const <String, int>{};
          final rawLoan = rows.first.read<String?>('loan_info');
          if (rawLoan == null || rawLoan.trim().isEmpty) {
            return const <String, int>{};
          }
          final Set<String> dedIds;
          try {
            dedIds = LoanInfo.parse(rawLoan).allDeductionRecordIds;
          } on Object {
            return const <String, int>{};
          }
          if (dedIds.isEmpty) return const <String, int>{};
          final recRows = await (db.select(
            db.records,
          )..where((t) => t.recordId.isIn(dedIds))).get();
          return <String, int>{
            for (final r in recRows)
              if (r.recordTime > 0) r.recordId: r.recordTime,
          };
        });
  }

  /// All categories across all books, ordered by sort and id.
  Stream<List<RecordCategory>> watchAllCategories() =>
      (db.select(db.recordCategories)..orderBy([
            (t) => OrderingTerm.asc(t.sort),
            (t) => OrderingTerm.asc(t.id),
          ]))
          .watch();
}
