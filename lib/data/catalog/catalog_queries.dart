import 'package:drift/drift.dart';

import '../../domain/model/codes.dart';
import '../db/database.dart';

/// Read side queries for account books, categories, and tags (docs/modules/books-categories-tags.md R1..R6, R8).
final class CatalogQueries {
  CatalogQueries(this.db);
  final AppDatabase db;

  // ---------------------------------------------------------------------------
  // Books (docs/modules/books-categories-tags.md R1, R2)
  // ---------------------------------------------------------------------------

  Stream<int> watchCurrentBookId() =>
      (db.select(db.preferences)
            ..where((t) => t.key.equals(prefKeyCurrentBookId)))
          .watchSingleOrNull()
          .map((p) => int.tryParse(p?.value ?? '') ?? 1);

  Future<int> getCurrentBookId() async {
    final p = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(prefKeyCurrentBookId))).getSingleOrNull();
    final parsed = int.tryParse(p?.value ?? '');
    if (parsed != null) return parsed;
    final books = await getBooks();
    return books.isNotEmpty ? books.first.id : 1;
  }

  Stream<List<AccountBook>> watchBooks() =>
      (db.select(db.accountBooks)..orderBy([
            (t) => OrderingTerm.asc(t.sort),
            (t) => OrderingTerm.asc(t.id),
          ]))
          .watch();

  Future<List<AccountBook>> getBooks() =>
      (db.select(db.accountBooks)..orderBy([
            (t) => OrderingTerm.asc(t.sort),
            (t) => OrderingTerm.asc(t.id),
          ]))
          .get();

  Stream<AccountBook?> watchBook(int id) => (db.select(
    db.accountBooks,
  )..where((t) => t.id.equals(id))).watchSingleOrNull();

  Future<AccountBook?> getBook(int id) => (db.select(
    db.accountBooks,
  )..where((t) => t.id.equals(id))).getSingleOrNull();

  Future<int> countRecordsInBook(int bookId) async {
    final row = await db
        .customSelect(
          'SELECT COUNT(*) AS c FROM record WHERE account_book_id = ?',
          variables: [Variable.withInt(bookId)],
        )
        .getSingle();
    return (row.data['c'] as int?) ?? 0;
  }

  // ---------------------------------------------------------------------------
  // Categories (docs/modules/books-categories-tags.md R3, R4, R6)
  // ---------------------------------------------------------------------------

  Stream<List<RecordCategory>> watchCategories(int bookId) =>
      (db.select(db.recordCategories)
            ..where((t) => t.accountBookId.equals(bookId))
            ..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.id),
            ]))
          .watch();

  Future<List<RecordCategory>> getCategories(int bookId) =>
      (db.select(db.recordCategories)
            ..where((t) => t.accountBookId.equals(bookId))
            ..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.id),
            ]))
          .get();

  Stream<List<RecordCategory>> watchActiveCategories(int bookId) =>
      (db.select(db.recordCategories)
            ..where(
              (t) => t.accountBookId.equals(bookId) & t.isHide.equals(false),
            )
            ..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.id),
            ]))
          .watch();

  Future<List<RecordCategory>> getActiveCategories(int bookId) =>
      (db.select(db.recordCategories)
            ..where(
              (t) => t.accountBookId.equals(bookId) & t.isHide.equals(false),
            )
            ..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.id),
            ]))
          .get();

  Future<int> countRecordsInCategory(int categoryId) async {
    final cat = await (db.select(
      db.recordCategories,
    )..where((t) => t.id.equals(categoryId))).getSingleOrNull();
    if (cat == null) return 0;

    final List<int> ids;
    if (cat.parentCatId == -1) {
      final subs = await (db.select(
        db.recordCategories,
      )..where((t) => t.parentCatId.equals(categoryId))).get();
      ids = [categoryId, ...subs.map((s) => s.id)];
    } else {
      ids = [categoryId];
    }

    final row = await db
        .customSelect(
          'SELECT COUNT(*) AS c FROM record WHERE record_cat_id IN (${ids.join(',')})',
        )
        .getSingle();
    return (row.data['c'] as int?) ?? 0;
  }

  /// Counts ALL references to [categoryId] (and its subcategories) across
  /// `record`, `installment`, `record_period`, `record_template`, `budget`,
  /// `remark`, and `auto_map` (`P-04.2`).
  Future<int> countCategoryReferences(int categoryId) async {
    final cat = await (db.select(
      db.recordCategories,
    )..where((t) => t.id.equals(categoryId))).getSingleOrNull();
    if (cat == null) return 0;

    final List<int> ids;
    if (cat.parentCatId == -1) {
      final subs = await (db.select(
        db.recordCategories,
      )..where((t) => t.parentCatId.equals(categoryId))).get();
      ids = [categoryId, ...subs.map((s) => s.id)];
    } else {
      ids = [categoryId];
    }

    final inClause = ids.join(',');
    final row = await db
        .customSelect(
          'SELECT ('
          '(SELECT COUNT(*) FROM record WHERE record_cat_id IN ($inClause)) + '
          '(SELECT COUNT(*) FROM installment WHERE cat_id IN ($inClause)) + '
          '(SELECT COUNT(*) FROM record_period WHERE cat_id IN ($inClause)) + '
          '(SELECT COUNT(*) FROM record_template WHERE record_cat_id IN ($inClause)) + '
          '(SELECT COUNT(*) FROM budget WHERE record_cat_id IN ($inClause)) + '
          '(SELECT COUNT(*) FROM remark WHERE record_cat_id IN ($inClause))'
          ') AS c',
        )
        .getSingle();
    var total = (row.data['c'] as int?) ?? 0;
    final idSet = ids.toSet();
    final autoRows = await db.select(db.autoMaps).get();
    for (final r in autoRows) {
      final haystack = '${r.mapInfo ?? ''}\n${r.draft ?? ''}';
      if (haystack.trim().isEmpty) continue;
      for (final id in idSet) {
        if (haystack.contains('"mapCategoryId":$id') ||
            haystack.contains('"mapCategoryId": $id') ||
            haystack.contains('"categoryId":$id') ||
            haystack.contains('"categoryId": $id')) {
          total++;
          break;
        }
      }
    }
    return total;
  }

  // ---------------------------------------------------------------------------
  // Tags (docs/modules/books-categories-tags.md R5, R8)
  // ---------------------------------------------------------------------------

  Stream<List<Tag>> watchTags() =>
      (db.select(db.tags)..orderBy([
            (t) => OrderingTerm.asc(t.sort),
            (t) => OrderingTerm.asc(t.name),
          ]))
          .watch();

  Future<List<Tag>> getTags() =>
      (db.select(db.tags)..orderBy([
            (t) => OrderingTerm.asc(t.sort),
            (t) => OrderingTerm.asc(t.name),
          ]))
          .get();

  Stream<List<Tag>> watchActiveTags() =>
      (db.select(db.tags)
            ..where((t) => t.hidden.equals(false))
            ..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.name),
            ]))
          .watch();

  Future<List<Tag>> getActiveTags() =>
      (db.select(db.tags)
            ..where((t) => t.hidden.equals(false))
            ..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.name),
            ]))
          .get();

  Future<List<String>> getTagIdsForRecord(String recordId) async {
    final rows = await (db.select(
      db.tagRecords,
    )..where((t) => t.recordId.equals(recordId))).get();
    return rows.map((r) => r.tagId).toList();
  }

  JoinedSelectStatement<HasResultSet, dynamic> _tagsForRecordQuery(
    String recordId,
  ) =>
      db.select(db.tagRecords).join([
          innerJoin(db.tags, db.tags.tagId.equalsExp(db.tagRecords.tagId)),
        ])
        ..where(db.tagRecords.recordId.equals(recordId))
        ..orderBy([OrderingTerm.asc(db.tags.sort)]);

  Stream<List<Tag>> watchTagsForRecord(String recordId) => _tagsForRecordQuery(
    recordId,
  ).watch().map((rows) => rows.map((r) => r.readTable(db.tags)).toList());

  Future<List<Tag>> getTagsForRecord(String recordId) async {
    final rows = await _tagsForRecordQuery(recordId).get();
    return rows.map((r) => r.readTable(db.tags)).toList();
  }

  Future<List<Tag>> getRecordTags(String recordId) =>
      getTagsForRecord(recordId);
}
