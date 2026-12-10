import 'package:drift/drift.dart';

import '../../domain/model/codes.dart';
import '../db/database.dart';

/// Read queries for credit card accounts, statements, and shared groups (docs/modules/credit-account.md R1, R3, R4, R6, R7).
final class CreditQueries {
  CreditQueries(this.db);
  final AppDatabase db;

  /// Stream of all records touching the card across all books (docs/modules/credit-account.md R3).
  ///
  /// Matching criteria: `asset_id = id OR from_asset_id = id OR to_asset_id = id`.
  /// Preserves all books, exclude_ex_in, and exclude_budget flags.
  /// Ordered newest first: record_time DESC, create_date DESC, record_id DESC.
  Stream<List<LedgerRecord>> watchCardRecords(int cardId) {
    final query = db.select(db.records)
      ..where(
        (t) =>
            t.assetId.equals(cardId) |
            t.fromAssetId.equals(cardId) |
            t.toAssetId.equals(cardId),
      )
      ..orderBy([
        (t) => OrderingTerm.desc(t.recordTime),
        (t) => OrderingTerm.desc(t.createDate),
        (t) => OrderingTerm.desc(t.recordId),
      ]);
    return query.watch();
  }

  /// Stream of all credit cards (`type == AssetType.credit`).
  Stream<List<Asset>> watchCreditCards() {
    return (db.select(db.assets)
          ..where((t) => t.type.equals(AssetType.credit))
          ..orderBy([
            (t) => OrderingTerm.asc(t.sort),
            (t) => OrderingTerm.asc(t.id),
          ]))
        .watch();
  }

  /// Reactive stream of all records touching any credit account (`type == 6`),
  /// avoiding per-card/per-month N+1 queries on `/calendar`.
  Stream<List<LedgerRecord>> watchAllCreditCardRecords() {
    final creditIdsQuery = db.selectOnly(db.assets)
      ..addColumns([db.assets.id])
      ..where(db.assets.type.equals(AssetType.credit));
    final query = db.select(db.records)
      ..where(
        (t) =>
            t.assetId.isInQuery(creditIdsQuery) |
            t.fromAssetId.isInQuery(creditIdsQuery) |
            t.toAssetId.isInQuery(creditIdsQuery),
      )
      ..orderBy([
        (t) => OrderingTerm.desc(t.recordTime),
        (t) => OrderingTerm.desc(t.createDate),
        (t) => OrderingTerm.desc(t.recordId),
      ]);
    return query.watch();
  }

  /// Reactive stream of native installment plans bound to [cardId]
  /// (`docs/modules/credit-account.md` R8 annual fee progress).
  Stream<List<Installment>> watchCardInstallments(int cardId) {
    return (db.select(db.installments)
          ..where((t) => t.assetId.equals(cardId))
          ..orderBy([
            (t) => OrderingTerm.desc(t.startDate),
            (t) => OrderingTerm.desc(t.id),
          ]))
        .watch();
  }
}
