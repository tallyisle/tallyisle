import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/auto_map_rules.dart'
    show AutoMapInfo, autoMapConfigKey, autoMapDraftKey, isAutoMapRuleKey;
import '../../domain/rules/budget_rules.dart'
    show
        BudgetExtra,
        BudgetTypeCode,
        SpecialBudgetMeta,
        computeMergedCategoryTargetBudget,
        sumCategoryTreeBudgets;
import '../../domain/rules/installment_rules.dart'
    show encodeInstallmentTags, parseInstallmentTags;
import '../../domain/rules/periodic_records.dart'
    show encodePeriodTagTokens, parsePeriodTagTokens;
import '../../domain/rules/template_card_rules.dart'
    show encodeTemplateTagsCsv, parseTemplateTagsCsv;
import '../db/database.dart';
import '../db/failures.dart';
import '../db/seed.dart';

const _uuid = Uuid();

/// Write boundary for account books, categories, and tags (docs/modules/books-categories-tags.md R1..R6, R8).
///
/// Every mutating command executes within an idempotent database transaction.
final class CatalogService {
  CatalogService(this.db);
  final AppDatabase db;

  int _now() => db.nowMs();

  Future<T> _command<T>(
    String commandId,
    List<Object?> payload,
    Future<String> Function() body,
    T Function(String resultId) result,
  ) async {
    if (commandId.isEmpty || commandId.length > 128) {
      throw const Failure(FailureCode.validation, '提交标识无效');
    }
    final hash = sha256.convert(utf8.encode(jsonEncode(payload))).toString();
    return guardDatabase(
      () => db.transaction(() async {
        final previous = await (db.select(
          db.writeCommands,
        )..where((t) => t.commandId.equals(commandId))).getSingleOrNull();
        if (previous != null) {
          if (previous.payloadHash != hash) {
            throw const Failure(FailureCode.conflict, '同一提交标识的内容发生变化');
          }
          return result(previous.resultId);
        }
        final id = await body();
        await db
            .into(db.writeCommands)
            .insert(
              WriteCommandsCompanion.insert(
                commandId: commandId,
                payloadHash: hash,
                resultId: id,
                committedAt: _now(),
              ),
            );
        return result(id);
      }),
    );
  }

  // ---------------------------------------------------------------------------
  // Books (docs/modules/books-categories-tags.md R1, R2)
  // ---------------------------------------------------------------------------

  /// Creates a new book and copies the 16 preset categories into it.
  Future<int> createBook({
    required String commandId,
    required String name,
    int startDay = 1,
    int? sort,
  }) {
    final trimmedName = name.trim();
    return _command(
      commandId,
      ['catalog-create-book-v1', trimmedName, startDay, sort],
      () async {
        if (trimmedName.isEmpty) {
          throw const Failure(FailureCode.validation, '账本名称不能为空');
        }
        if (startDay < 1 || startDay > 28) {
          throw const Failure(FailureCode.validation, '月起始日须在 1 到 28 之间');
        }

        final maxIdRow = await db
            .customSelect('SELECT MAX(id) AS m FROM account_book')
            .getSingleOrNull();
        final newBookId = ((maxIdRow?.data['m'] as int?) ?? 0) + 1;

        final maxSortRow = await db
            .customSelect('SELECT MAX(sort) AS m FROM account_book')
            .getSingleOrNull();
        final effectiveSort =
            sort ?? (((maxSortRow?.data['m'] as int?) ?? 0) + 1);

        await db
            .into(db.accountBooks)
            .insert(
              AccountBooksCompanion.insert(
                id: Value(newBookId),
                name: trimmedName,
                startDay: Value(startDay),
                sort: Value(effectiveSort),
                createDate: _now(),
              ),
            );

        // Seed 16 preset categories for the new book (12 expense + 4 income).
        var catSort = 0;
        for (final (type, names) in [
          (0, presetExpenseCategories),
          (1, presetIncomeCategories),
        ]) {
          for (final catName in names) {
            await db
                .into(db.recordCategories)
                .insert(
                  RecordCategoriesCompanion.insert(
                    name: catName,
                    type: type,
                    sort: Value(catSort++),
                    accountBookId: newBookId,
                    parentCatId: const Value(-1),
                  ),
                );
          }
        }

        return '$newBookId';
      },
      int.parse,
    );
  }

  /// Updates book name and start day.
  Future<int> updateBook({
    required String commandId,
    required int bookId,
    required String name,
    required int startDay,
  }) {
    final trimmedName = name.trim();
    return _command(
      commandId,
      ['catalog-update-book-v1', bookId, trimmedName, startDay],
      () async {
        if (trimmedName.isEmpty) {
          throw const Failure(FailureCode.validation, '账本名称不能为空');
        }
        if (startDay < 1 || startDay > 28) {
          throw const Failure(FailureCode.validation, '月起始日须在 1 到 28 之间');
        }
        final existing = await (db.select(
          db.accountBooks,
        )..where((t) => t.id.equals(bookId))).getSingleOrNull();
        if (existing == null) {
          throw const Failure(FailureCode.validation, '账本不存在');
        }

        await (db.update(
          db.accountBooks,
        )..where((t) => t.id.equals(bookId))).write(
          AccountBooksCompanion(
            name: Value(trimmedName),
            startDay: Value(startDay),
          ),
        );
        return '$bookId';
      },
      int.parse,
    );
  }

  /// Reorders books by setting sort according to the given order.
  Future<void> reorderBooks({
    required String commandId,
    required List<int> bookIds,
  }) => _command(commandId, ['catalog-reorder-books-v1', bookIds], () async {
    for (final (index, id) in bookIds.indexed) {
      await (db.update(db.accountBooks)..where((t) => t.id.equals(id))).write(
        AccountBooksCompanion(sort: Value(index)),
      );
    }
    return 'ok';
  }, (_) {});

  /// Deletes a book.
  ///
  /// Enforces:
  /// - At least one book must remain.
  /// - Cannot delete if the book contains records.
  /// - If the deleted book was the current book, switches current_book_id to
  ///   the first remaining book.
  Future<void> deleteBook({
    required String commandId,
    required int bookId,
  }) => _command(commandId, ['catalog-delete-book-v1', bookId], () async {
    final totalRow = await db
        .customSelect('SELECT COUNT(*) AS c FROM account_book')
        .getSingle();
    final totalCount = (totalRow.data['c'] as int?) ?? 0;
    if (totalCount <= 1) {
      throw const Failure(FailureCode.validation, '至少保留一个账本');
    }

    final recCountRow = await db
        .customSelect(
          'SELECT COUNT(*) AS c FROM record WHERE account_book_id = ?',
          variables: [Variable.withInt(bookId)],
        )
        .getSingle();
    final recordCount = (recCountRow.data['c'] as int?) ?? 0;
    if (recordCount > 0) {
      throw const Failure(FailureCode.validation, '账本下有账单，无法删除');
    }

    final instCountRow = await db
        .customSelect(
          'SELECT COUNT(*) AS c FROM installment WHERE book_id = ?',
          variables: [Variable.withInt(bookId)],
        )
        .getSingle();
    if (((instCountRow.data['c'] as int?) ?? 0) > 0) {
      throw const Failure(FailureCode.validation, '账本下有关联分期计划，请先删除分期后再删除账本');
    }

    final periodCountRow = await db
        .customSelect(
          'SELECT COUNT(*) AS c FROM record_period WHERE book_id = ?',
          variables: [Variable.withInt(bookId)],
        )
        .getSingle();
    if (((periodCountRow.data['c'] as int?) ?? 0) > 0) {
      throw const Failure(
        FailureCode.validation,
        '账本下有关联周期记账规则，请先迁移或删除对应规则后再删除账本',
      );
    }

    final savePlanCountRow = await db
        .customSelect(
          'SELECT COUNT(*) AS c FROM money_save_plan WHERE book_id = ?',
          variables: [Variable.withInt(bookId)],
        )
        .getSingle();
    if (((savePlanCountRow.data['c'] as int?) ?? 0) > 0) {
      throw const Failure(
        FailureCode.validation,
        '账本下有关联存钱计划，请先修改或删除对应存钱计划后再删除账本',
      );
    }

    final debtCountRow = bookId == defaultBookId
        ? await db
              .customSelect(
                'SELECT COUNT(*) AS c FROM asset WHERE type = ?1 '
                'AND (id IN (SELECT asset_id FROM asset_book WHERE book_id = ?2) '
                'OR id NOT IN (SELECT asset_id FROM asset_book))',
                variables: [
                  Variable.withInt(AssetType.debt),
                  Variable.withInt(bookId),
                ],
              )
              .getSingle()
        : await db
              .customSelect(
                'SELECT COUNT(*) AS c FROM asset WHERE type = ?1 '
                'AND id IN (SELECT asset_id FROM asset_book WHERE book_id = ?2)',
                variables: [
                  Variable.withInt(AssetType.debt),
                  Variable.withInt(bookId),
                ],
              )
              .getSingle();
    if (((debtCountRow.data['c'] as int?) ?? 0) > 0) {
      throw const Failure(
        FailureCode.validation,
        '账本下有关联借贷项目，请先迁移或删除对应借贷后再删除账本',
      );
    }

    final exclusiveAssetRow = await db
        .customSelect(
          'SELECT COUNT(*) AS c FROM asset a '
          'WHERE a.type != ?1 '
          'AND EXISTS (SELECT 1 FROM asset_book ab '
          'WHERE ab.asset_id = a.id AND ab.book_id = ?2) '
          'AND NOT EXISTS (SELECT 1 FROM asset_book ab2 '
          'WHERE ab2.asset_id = a.id AND ab2.book_id != ?2)',
          variables: [
            Variable.withInt(AssetType.debt),
            Variable.withInt(bookId),
          ],
        )
        .getSingle();
    if (((exclusiveAssetRow.data['c'] as int?) ?? 0) > 0) {
      throw const Failure(
        FailureCode.validation,
        '账本下有专属绑定账户，请先修改账户所属账本或删除对应账户后再删除账本',
      );
    }

    final bookCatIds = <int>{
      for (final c in await (db.select(
        db.recordCategories,
      )..where((t) => t.accountBookId.equals(bookId))).get())
        c.id,
    };
    if (bookCatIds.isNotEmpty) {
      await (db.delete(
        db.remarks,
      )..where((t) => t.recordCatId.isIn(bookCatIds))).go();
    }
    await _cleanBookFromAutoMap(bookId, bookCatIds);

    await (db.delete(db.budgets)..where((t) => t.bookId.equals(bookId))).go();
    await (db.delete(
      db.recordTemplates,
    )..where((t) => t.bookId.equals(bookId))).go();
    await (db.delete(
      db.statStories,
    )..where((t) => t.bookId.equals(bookId))).go();
    await (db.delete(
      db.preferences,
    )..where((t) => t.key.equals('budget_mode_$bookId'))).go();
    await (db.delete(db.accountBooks)..where((t) => t.id.equals(bookId))).go();
    await (db.delete(
      db.recordCategories,
    )..where((t) => t.accountBookId.equals(bookId))).go();
    await (db.delete(
      db.assetBooks,
    )..where((t) => t.bookId.equals(bookId))).go();

    final currentPref = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(prefKeyCurrentBookId))).getSingleOrNull();
    if (currentPref?.value == '$bookId') {
      final remaining =
          await (db.select(db.accountBooks)
                ..orderBy([
                  (t) => OrderingTerm.asc(t.sort),
                  (t) => OrderingTerm.asc(t.id),
                ])
                ..limit(1))
              .getSingle();
      await db
          .into(db.preferences)
          .insertOnConflictUpdate(
            PreferencesCompanion.insert(
              key: prefKeyCurrentBookId,
              value: '${remaining.id}',
            ),
          );
    }

    return '$bookId';
  }, (_) {});

  /// Switches the active book in preferences.
  Future<void> setCurrentBook({
    required String commandId,
    required int bookId,
  }) => _command(commandId, ['catalog-set-current-book-v1', bookId], () async {
    final book = await (db.select(
      db.accountBooks,
    )..where((t) => t.id.equals(bookId))).getSingleOrNull();
    if (book == null) {
      throw const Failure(FailureCode.validation, '账本不存在');
    }
    await db
        .into(db.preferences)
        .insertOnConflictUpdate(
          PreferencesCompanion.insert(
            key: prefKeyCurrentBookId,
            value: '$bookId',
          ),
        );
    return '$bookId';
  }, (_) {});

  // ---------------------------------------------------------------------------
  // Categories (docs/modules/books-categories-tags.md R3, R4, R6)
  // ---------------------------------------------------------------------------

  /// Creates a top-level (parentCatId = -1) or secondary category.
  Future<int> createCategory({
    required String commandId,
    required int accountBookId,
    required String name,
    required int type,
    int parentCatId = -1,
    String? icon,
    String? colorFill,
  }) {
    final trimmedName = name.trim();
    return _command(
      commandId,
      [
        'catalog-create-category-v1',
        accountBookId,
        trimmedName,
        type,
        parentCatId,
        icon,
        colorFill,
      ],
      () async {
        if (trimmedName.isEmpty) {
          throw const Failure(FailureCode.validation, '分类名称不能为空');
        }
        if (type != 0 && type != 1) {
          throw const Failure(FailureCode.validation, '分类类型无效');
        }

        if (parentCatId != -1) {
          final parent = await (db.select(
            db.recordCategories,
          )..where((t) => t.id.equals(parentCatId))).getSingleOrNull();
          if (parent == null) {
            throw const Failure(FailureCode.validation, '父分类不存在');
          }
          if (parent.accountBookId != accountBookId) {
            throw const Failure(FailureCode.validation, '父分类属于不同账本');
          }
          if (parent.type != type) {
            throw const Failure(FailureCode.validation, '父分类类型不匹配');
          }
          if (parent.parentCatId != -1) {
            throw const Failure(FailureCode.validation, '仅支持两级分类，无法在子分类下创建分类');
          }
        }

        final maxSortRow = await db
            .customSelect(
              'SELECT MAX(sort) AS m FROM record_category '
              'WHERE account_book_id = ? AND parent_cat_id = ? AND type = ?',
              variables: [
                Variable.withInt(accountBookId),
                Variable.withInt(parentCatId),
                Variable.withInt(type),
              ],
            )
            .getSingleOrNull();
        final sort = ((maxSortRow?.data['m'] as int?) ?? 0) + 1;

        final id = await db
            .into(db.recordCategories)
            .insert(
              RecordCategoriesCompanion.insert(
                name: trimmedName,
                icon: Value(icon ?? ''),
                type: type,
                sort: Value(sort),
                parentCatId: Value(parentCatId),
                colorFill: Value(colorFill),
                accountBookId: accountBookId,
              ),
            );
        return '$id';
      },
      int.parse,
    );
  }

  /// Renames or edits a category.
  Future<int> updateCategory({
    required String commandId,
    required int categoryId,
    required String name,
    String? icon,
    String? colorFill,
  }) {
    final trimmedName = name.trim();
    return _command(
      commandId,
      ['catalog-update-category-v1', categoryId, trimmedName, icon, colorFill],
      () async {
        if (trimmedName.isEmpty) {
          throw const Failure(FailureCode.validation, '分类名称不能为空');
        }
        final existing = await (db.select(
          db.recordCategories,
        )..where((t) => t.id.equals(categoryId))).getSingleOrNull();
        if (existing == null) {
          throw const Failure(FailureCode.validation, '分类不存在');
        }

        await (db.update(
          db.recordCategories,
        )..where((t) => t.id.equals(categoryId))).write(
          RecordCategoriesCompanion(
            name: Value(trimmedName),
            icon: icon == null ? const Value.absent() : Value(icon),
            colorFill: colorFill == null
                ? const Value.absent()
                : Value(colorFill),
          ),
        );
        return '$categoryId';
      },
      int.parse,
    );
  }

  /// Reorders categories within the same level/type.
  Future<void> reorderCategories({
    required String commandId,
    required List<int> categoryIds,
  }) => _command(
    commandId,
    ['catalog-reorder-categories-v1', categoryIds],
    () async {
      for (final (index, id) in categoryIds.indexed) {
        await (db.update(db.recordCategories)..where((t) => t.id.equals(id)))
            .write(RecordCategoriesCompanion(sort: Value(index)));
      }
      return 'ok';
    },
    (_) {},
  );

  /// Toggles is_hide on a category.
  Future<void> setCategoryHidden({
    required String commandId,
    required int categoryId,
    required bool isHide,
  }) => _command(
    commandId,
    ['catalog-set-category-hidden-v1', categoryId, isHide],
    () async {
      final existing = await (db.select(
        db.recordCategories,
      )..where((t) => t.id.equals(categoryId))).getSingleOrNull();
      if (existing == null) {
        throw const Failure(FailureCode.validation, '分类不存在');
      }

      await (db.update(db.recordCategories)
            ..where((t) => t.id.equals(categoryId)))
          .write(RecordCategoriesCompanion(isHide: Value(isHide)));
      return '$categoryId';
    },
    (_) {},
  );

  /// Deletes a category.
  ///
  /// If the category (or its children) has bills:
  /// - [targetCategoryId] is required, must belong to the same book and type,
  ///   and cannot be inside the subtree to be deleted.
  /// - All referencing records have their `record_cat_id` moved to [targetCategoryId].
  ///
  /// If the category has no bills, it is deleted directly (a top-level category
  /// also deletes its subcategories).
  Future<void> deleteCategory({
    required String commandId,
    required int categoryId,
    int? targetCategoryId,
  }) => _command(
    commandId,
    ['catalog-delete-category-v1', categoryId, targetCategoryId],
    () async {
      final cat = await (db.select(
        db.recordCategories,
      )..where((t) => t.id.equals(categoryId))).getSingleOrNull();
      if (cat == null) {
        throw const Failure(FailureCode.validation, '分类不存在');
      }

      final List<int> affectedIds;
      if (cat.parentCatId == -1) {
        final subs = await (db.select(
          db.recordCategories,
        )..where((t) => t.parentCatId.equals(categoryId))).get();
        affectedIds = [categoryId, ...subs.map((s) => s.id)];
      } else {
        affectedIds = [categoryId];
      }

      final inClause = affectedIds.join(',');
      final affectedSet = affectedIds.toSet();
      final refCountRow = await db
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
      final autoMapRefs = await _countAutoMapCategoryRefs(affectedSet);
      final specialBudgetRefs = await _countSpecialBudgetCategoryRefs(
        bookId: cat.accountBookId,
        affectedIds: affectedSet,
      );
      final totalRefs =
          ((refCountRow.data['c'] as int?) ?? 0) +
          autoMapRefs +
          specialBudgetRefs;

      if (totalRefs > 0 || targetCategoryId != null) {
        if (targetCategoryId == null) {
          throw const Failure(
            FailureCode.validation,
            '该分类下存在关联账单、预算、备注、规则、分期、周期或模板，请选择迁移目标分类',
          );
        }
        if (affectedIds.contains(targetCategoryId)) {
          throw const Failure(FailureCode.validation, '不能迁移到即将被删除的分类');
        }
        final target = await (db.select(
          db.recordCategories,
        )..where((t) => t.id.equals(targetCategoryId))).getSingleOrNull();
        if (target == null) {
          throw const Failure(FailureCode.validation, '目标分类不存在');
        }
        if (target.accountBookId != cat.accountBookId) {
          throw const Failure(FailureCode.validation, '目标分类属于不同账本');
        }
        if (target.type != cat.type) {
          throw const Failure(FailureCode.validation, '目标分类类型不匹配');
        }

        await db.customUpdate(
          'UPDATE record SET record_cat_id = ? WHERE record_cat_id IN ($inClause)',
          variables: [Variable.withInt(targetCategoryId)],
          updates: {db.records},
        );
        await db.customUpdate(
          'UPDATE installment SET cat_id = ? WHERE cat_id IN ($inClause)',
          variables: [Variable.withInt(targetCategoryId)],
          updates: {db.installments},
        );
        await db.customUpdate(
          'UPDATE record_period SET cat_id = ? WHERE cat_id IN ($inClause)',
          variables: [Variable.withInt(targetCategoryId)],
          updates: {db.recordPeriods},
        );
        await db.customUpdate(
          'UPDATE record_template SET record_cat_id = ? WHERE record_cat_id IN ($inClause)',
          variables: [Variable.withInt(targetCategoryId)],
          updates: {db.recordTemplates},
        );
        await _migrateRemarksAtomic(
          affectedIds: affectedIds,
          targetCategoryId: targetCategoryId,
        );
        await migrateAutoMapCategoriesAtomic(
          db,
          affectedIds: affectedSet,
          targetCategoryId: targetCategoryId,
        );
        await _migrateBudgetsAtomic(
          deletedRootCategory: cat,
          affectedIds: affectedIds,
          targetCategoryId: targetCategoryId,
        );
      } else {
        await _stripShadowedDraftCategoriesAtomic(db, affectedIds: affectedSet);
      }

      await (db.delete(
        db.recordCategories,
      )..where((t) => t.id.isIn(affectedIds))).go();

      return '$categoryId';
    },
    (_) {},
  );

  /// Migrates budgets from [affectedIds] to [targetCategoryId], computing
  /// per-tree `max(parentBudget, Σ childBudgets)` to prevent parent+child
  /// inflation (`P-04.2` / Rule 3) and keeping R7 total budget consistent.
  Future<void> _migrateBudgetsAtomic({
    required RecordCategory deletedRootCategory,
    required List<int> affectedIds,
    required int targetCategoryId,
  }) async {
    final affectedSet = affectedIds.toSet();
    await migrateSpecialBudgetCategoriesAtomic(
      db,
      bookId: deletedRootCategory.accountBookId,
      affectedIds: affectedSet,
      targetCategoryId: targetCategoryId,
    );

    final sourceBudgets =
        await (db.select(db.budgets)
              ..where((t) => t.recordCatId.isIn(affectedIds))
              ..orderBy([(t) => OrderingTerm.asc(t.id)]))
            .get();
    if (sourceBudgets.isEmpty) return;
    final bookCats =
        await (db.select(db.recordCategories)..where(
              (t) => t.accountBookId.equals(deletedRootCategory.accountBookId),
            ))
            .get();
    final parentByCatIdAfterDelete = <int, int>{
      for (final c in bookCats)
        if (!affectedSet.contains(c.id)) c.id: c.parentCatId,
    };
    final targetCategory = bookCats
        .where((c) => c.id == targetCategoryId)
        .firstOrNull;
    final targetParentCatId = targetCategory?.parentCatId ?? -1;
    final survivingChildIdsOfTarget = <int>{
      if (targetParentCatId == -1)
        for (final c in bookCats)
          if (c.parentCatId == targetCategoryId && !affectedSet.contains(c.id))
            c.id,
    };

    final groups = <(int, String, int), List<Budget>>{};
    for (final b in sourceBudgets) {
      groups
          .putIfAbsent((b.bookId, b.section, b.budgetType), () => <Budget>[])
          .add(b);
    }

    for (final entry in groups.entries) {
      final (bookId, section, budgetType) = entry.key;
      final groupRows = entry.value;

      // Compute effective budget of the deleted subtree via `max(parent, Σ children)`.
      BigInt subtreeAmount = BigInt.zero;
      BigInt subtreeBase = BigInt.zero;
      var autoCopy = false;
      var forward = false;
      Budget? parentRow;

      if (deletedRootCategory.parentCatId == -1) {
        var childAmountSum = BigInt.zero;
        var childBaseSum = BigInt.zero;
        var parentAmount = BigInt.zero;
        var parentBase = BigInt.zero;
        for (final row in groupRows) {
          final ex = BudgetExtra.fromJson(
            row.extraInfo,
            fallbackAmountMinor: row.amountMinor,
          );
          autoCopy = autoCopy || ex.autoCopy;
          forward = forward || ex.forward;
          if (row.recordCatId == deletedRootCategory.id) {
            parentRow = row;
            parentAmount = row.amountMinor;
            parentBase = ex.baseMinor;
          } else {
            childAmountSum += row.amountMinor;
            childBaseSum += ex.baseMinor;
          }
        }
        subtreeAmount = parentAmount >= childAmountSum
            ? parentAmount
            : childAmountSum;
        subtreeBase = parentBase >= childBaseSum ? parentBase : childBaseSum;
      } else {
        for (final row in groupRows) {
          final ex = BudgetExtra.fromJson(
            row.extraInfo,
            fallbackAmountMinor: row.amountMinor,
          );
          autoCopy = autoCopy || ex.autoCopy;
          forward = forward || ex.forward;
          subtreeAmount += row.amountMinor;
          subtreeBase += ex.baseMinor;
        }
      }

      final existingTarget =
          await (db.select(db.budgets)
                ..where(
                  (t) =>
                      t.bookId.equals(bookId) &
                      t.section.equals(section) &
                      t.budgetType.equals(budgetType) &
                      t.recordCatId.equals(targetCategoryId),
                )
                ..orderBy([(t) => OrderingTerm.asc(t.id)])
                ..limit(1))
              .getSingleOrNull();

      final survivingChildRows = survivingChildIdsOfTarget.isEmpty
          ? const <Budget>[]
          : await (db.select(db.budgets)..where(
                  (t) =>
                      t.bookId.equals(bookId) &
                      t.section.equals(section) &
                      t.budgetType.equals(budgetType) &
                      t.recordCatId.isIn(survivingChildIdsOfTarget),
                ))
                .get();
      var survivingChildAmt = BigInt.zero;
      var survivingChildBase = BigInt.zero;
      for (final cb in survivingChildRows) {
        survivingChildAmt += cb.amountMinor;
        survivingChildBase += BudgetExtra.fromJson(
          cb.extraInfo,
          fallbackAmountMinor: cb.amountMinor,
        ).baseMinor;
      }

      final BigInt oldTargetAmt;
      final BigInt oldTargetBase;
      if (existingTarget != null) {
        final targetExtra = BudgetExtra.fromJson(
          existingTarget.extraInfo,
          fallbackAmountMinor: existingTarget.amountMinor,
        );
        autoCopy = autoCopy || targetExtra.autoCopy;
        forward = forward || targetExtra.forward;
        oldTargetAmt = existingTarget.amountMinor;
        oldTargetBase = targetExtra.baseMinor;
      } else {
        oldTargetAmt = BigInt.zero;
        oldTargetBase = BigInt.zero;
      }

      if (subtreeAmount <= BigInt.zero && subtreeBase <= BigInt.zero) {
        await (db.delete(
          db.budgets,
        )..where((t) => t.id.isIn([for (final r in groupRows) r.id]))).go();
      } else {
        final merged = computeMergedCategoryTargetBudget(
          sourceCategoryId: deletedRootCategory.id,
          sourceParentCatId: deletedRootCategory.parentCatId,
          targetCategoryId: targetCategoryId,
          targetParentCatId: targetParentCatId,
          subtreeAmountMinor: subtreeAmount,
          subtreeBaseMinor: subtreeBase,
          oldTargetAmountMinor: oldTargetAmt,
          oldTargetBaseMinor: oldTargetBase,
          survivingChildAmountMinor: survivingChildAmt,
          survivingChildBaseMinor: survivingChildBase,
        );
        final mergedAmount = Money.minor(merged.amountMinor).storageMinor;
        final mergedBase = Money.minor(merged.baseMinor).storageMinor;
        final mergedExtra = BudgetExtra(
          autoCopy: autoCopy,
          forward: forward,
          baseMinor: mergedBase,
        ).toJsonString();

        if (existingTarget != null) {
          await (db.update(
            db.budgets,
          )..where((t) => t.id.equals(existingTarget.id))).write(
            BudgetsCompanion(
              amountMinor: Value(mergedAmount),
              extraInfo: Value(mergedExtra),
            ),
          );
          await (db.delete(
            db.budgets,
          )..where((t) => t.id.isIn([for (final r in groupRows) r.id]))).go();
        } else {
          final survivor = parentRow ?? groupRows.first;
          await (db.update(
            db.budgets,
          )..where((t) => t.id.equals(survivor.id))).write(
            BudgetsCompanion(
              recordCatId: Value(targetCategoryId),
              amountMinor: Value(mergedAmount),
              extraInfo: Value(mergedExtra),
            ),
          );

          final idsToDelete = [
            for (final r in groupRows)
              if (r.id != survivor.id) r.id,
          ];
          if (idsToDelete.isNotEmpty) {
            await (db.delete(
              db.budgets,
            )..where((t) => t.id.isIn(idsToDelete))).go();
          }
        }
      }

      if (budgetType == BudgetTypeCode.expenseCategory) {
        final allExpenseCatBudgets =
            await (db.select(db.budgets)..where(
                  (t) =>
                      t.bookId.equals(bookId) &
                      t.section.equals(section) &
                      t.budgetType.equals(BudgetTypeCode.expenseCategory),
                ))
                .get();
        final sumMinor = sumCategoryTreeBudgets(
          budgetsByCategoryId: <int, BigInt>{
            for (final b in allExpenseCatBudgets) b.recordCatId: b.amountMinor,
          },
          parentByCategoryId: parentByCatIdAfterDelete,
        );
        final sumBaseMinor = sumCategoryTreeBudgets(
          budgetsByCategoryId: <int, BigInt>{
            for (final b in allExpenseCatBudgets)
              b.recordCatId: BudgetExtra.fromJson(
                b.extraInfo,
                fallbackAmountMinor: b.amountMinor,
              ).baseMinor,
          },
          parentByCategoryId: parentByCatIdAfterDelete,
        );
        final totalBudgetRow =
            await (db.select(db.budgets)..where(
                  (t) =>
                      t.bookId.equals(bookId) &
                      t.section.equals(section) &
                      t.budgetType.equals(BudgetTypeCode.total) &
                      t.recordCatId.equals(-1),
                ))
                .getSingleOrNull();
        if (totalBudgetRow != null) {
          final tExtra = BudgetExtra.fromJson(
            totalBudgetRow.extraInfo,
            fallbackAmountMinor: totalBudgetRow.amountMinor,
          );
          if (sumMinor > totalBudgetRow.amountMinor ||
              sumBaseMinor > tExtra.baseMinor) {
            final nextTotalAmt = sumMinor > totalBudgetRow.amountMinor
                ? sumMinor
                : totalBudgetRow.amountMinor;
            final nextBase = sumBaseMinor > tExtra.baseMinor
                ? sumBaseMinor
                : tExtra.baseMinor;
            await (db.update(
              db.budgets,
            )..where((t) => t.id.equals(totalBudgetRow.id))).write(
              BudgetsCompanion(
                amountMinor: Value(nextTotalAmt),
                extraInfo: Value(
                  tExtra.copyWith(baseMinor: nextBase).toJsonString(),
                ),
              ),
            );
          }
        }
      }
    }
  }

  Future<void> _migrateRemarksAtomic({
    required List<int> affectedIds,
    required int targetCategoryId,
  }) async {
    final srcRemarks = await (db.select(
      db.remarks,
    )..where((t) => t.recordCatId.isIn(affectedIds))).get();
    if (srcRemarks.isEmpty) return;
    final existingTargetRemarks = await (db.select(
      db.remarks,
    )..where((t) => t.recordCatId.equals(targetCategoryId))).get();
    final targetByContent = <String, Remark>{
      for (final r in existingTargetRemarks) r.content: r,
    };
    for (final srcRemark in srcRemarks) {
      final match = targetByContent[srcRemark.content];
      if (match != null) {
        final mergedUsedTimes = match.usedTimes + srcRemark.usedTimes;
        await (db.update(db.remarks)..where((t) => t.id.equals(match.id)))
            .write(RemarksCompanion(usedTimes: Value(mergedUsedTimes)));
        await (db.delete(
          db.remarks,
        )..where((t) => t.id.equals(srcRemark.id))).go();
        targetByContent[srcRemark.content] = Remark(
          id: match.id,
          content: match.content,
          recordCatId: targetCategoryId,
          usedTimes: mergedUsedTimes,
        );
      } else {
        await (db.update(db.remarks)..where((t) => t.id.equals(srcRemark.id)))
            .write(RemarksCompanion(recordCatId: Value(targetCategoryId)));
        targetByContent[srcRemark.content] = Remark(
          id: srcRemark.id,
          content: srcRemark.content,
          recordCatId: targetCategoryId,
          usedTimes: srcRemark.usedTimes,
        );
      }
    }
  }

  Future<int> _countSpecialBudgetCategoryRefs({
    required int bookId,
    required Set<int> affectedIds,
  }) async {
    if (affectedIds.isEmpty) return 0;
    final rows =
        await (db.select(db.budgets)..where(
              (t) =>
                  t.bookId.equals(bookId) &
                  t.budgetType.equals(BudgetTypeCode.special),
            ))
            .get();
    var count = 0;
    for (final row in rows) {
      final meta = SpecialBudgetMeta.fromBudgetRow(
        extraInfo: row.extraInfo,
        remark: row.remark,
        section: row.section,
      );
      if (meta.categoryIds.any(affectedIds.contains)) {
        count++;
      }
    }
    return count;
  }

  Future<int> _countAutoMapCategoryRefs(Set<int> affectedIds) async {
    if (affectedIds.isEmpty) return 0;
    final rows = await db.select(db.autoMaps).get();
    var count = 0;
    for (final row in rows) {
      if (row.key.trim().toUpperCase() == autoMapConfigKey) continue;
      if (isAutoMapRuleKey(row.key)) {
        final info = AutoMapInfo.parse(row.mapInfo);
        if (info.mapCategoryId != null &&
            affectedIds.contains(info.mapCategoryId)) {
          count++;
        }
      } else if (row.key.trim().toUpperCase() == autoMapDraftKey) {
        final catId =
            _extractDraftCategoryId(row.draft) ??
            _extractDraftCategoryId(row.mapInfo);
        if (catId != null && affectedIds.contains(catId)) {
          count++;
        }
      }
    }
    return count;
  }

  Future<void> _cleanBookFromAutoMap(
    int deletedBookId,
    Set<int> deletedCatIds,
  ) async {
    final rows = await db.select(db.autoMaps).get();
    for (final row in rows) {
      if (row.key.trim().toUpperCase() == autoMapConfigKey) continue;
      String? cleanJsonBlob(String? raw) {
        if (raw == null || raw.trim().isEmpty) return null;
        try {
          final decoded = jsonDecode(raw);
          if (decoded is! Map) return null;
          final map = <String, Object?>{
            for (final e in decoded.entries) '${e.key}': e.value,
          };
          var changed = false;
          final bVal = map['bookId'];
          final bId = bVal is int
              ? bVal
              : (bVal is String ? int.tryParse(bVal.trim()) : null);
          if (bId == deletedBookId) {
            map.remove('bookId');
            changed = true;
          }
          for (final key in const ['mapCategoryId', 'categoryId', 'cate']) {
            final cId = _parsePositiveCategoryId(map[key]);
            if (cId != null && deletedCatIds.contains(cId)) {
              map.remove(key);
              changed = true;
            }
          }
          return changed ? jsonEncode(map) : null;
        } on FormatException {
          return null;
        }
      }

      final nextMapInfo = cleanJsonBlob(row.mapInfo);
      final nextDraft = cleanJsonBlob(row.draft);
      if (nextMapInfo != null || nextDraft != null) {
        await (db.update(db.autoMaps)..where((t) => t.id.equals(row.id))).write(
          AutoMapsCompanion(
            mapInfo: nextMapInfo != null
                ? Value(nextMapInfo)
                : const Value.absent(),
            draft: nextDraft != null ? Value(nextDraft) : const Value.absent(),
          ),
        );
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Tags (docs/modules/books-categories-tags.md R5, R8)
  // ---------------------------------------------------------------------------

  /// Creates a tag or tag group. Returns the generated tagId (UUID).
  Future<String> createTag({
    required String commandId,
    required String name,
    String? parentTagId,
    bool isGroup = false,
    String? color,
    int? sort,
  }) {
    final trimmedName = name.trim();
    return _command(
      commandId,
      ['catalog-create-tag-v1', trimmedName, parentTagId, isGroup, color, sort],
      () async {
        if (trimmedName.isEmpty) {
          throw const Failure(FailureCode.validation, '标签名称不能为空');
        }

        if (parentTagId != null) {
          final parentTag = await (db.select(
            db.tags,
          )..where((t) => t.tagId.equals(parentTagId))).getSingleOrNull();
          if (parentTag == null) {
            throw const Failure(FailureCode.validation, '父标签不存在');
          }
          if (parentTag.parent != 1) {
            throw const Failure(FailureCode.validation, '父标签不是标签组');
          }
        }

        final maxSortRow = await db
            .customSelect('SELECT MAX(sort) AS m FROM tag')
            .getSingleOrNull();
        final effectiveSort =
            sort ?? (((maxSortRow?.data['m'] as int?) ?? 0) + 1);

        final tagId = _uuid.v4();
        await db
            .into(db.tags)
            .insert(
              TagsCompanion.insert(
                tagId: tagId,
                name: trimmedName,
                sort: Value(effectiveSort),
                hidden: const Value(false),
                parentTagId: Value(isGroup ? null : parentTagId),
                parent: Value(isGroup ? 1 : 0),
                color: Value(color),
              ),
            );
        return tagId;
      },
      (id) => id,
    );
  }

  /// Renames or updates the color of a tag.
  Future<String> updateTag({
    required String commandId,
    required String tagId,
    required String name,
    String? color,
  }) {
    final trimmedName = name.trim();
    return _command(
      commandId,
      ['catalog-update-tag-v1', tagId, trimmedName, color],
      () async {
        if (trimmedName.isEmpty) {
          throw const Failure(FailureCode.validation, '标签名称不能为空');
        }
        final existing = await (db.select(
          db.tags,
        )..where((t) => t.tagId.equals(tagId))).getSingleOrNull();
        if (existing == null) {
          throw const Failure(FailureCode.validation, '标签不存在');
        }

        await (db.update(db.tags)..where((t) => t.tagId.equals(tagId))).write(
          TagsCompanion(
            name: Value(trimmedName),
            color: color == null ? const Value.absent() : Value(color),
          ),
        );
        return tagId;
      },
      (id) => id,
    );
  }

  /// Reorders tags according to the given order.
  Future<void> reorderTags({
    required String commandId,
    required List<String> tagIds,
  }) => _command(commandId, ['catalog-reorder-tags-v1', tagIds], () async {
    for (final (index, id) in tagIds.indexed) {
      await (db.update(db.tags)..where((t) => t.tagId.equals(id))).write(
        TagsCompanion(sort: Value(index)),
      );
    }
    return 'ok';
  }, (_) {});

  /// Toggles hidden on a tag.
  Future<void> setTagHidden({
    required String commandId,
    required String tagId,
    required bool hidden,
  }) => _command(
    commandId,
    ['catalog-set-tag-hidden-v1', tagId, hidden],
    () async {
      final existing = await (db.select(
        db.tags,
      )..where((t) => t.tagId.equals(tagId))).getSingleOrNull();
      if (existing == null) {
        throw const Failure(FailureCode.validation, '标签不存在');
      }

      await (db.update(db.tags)..where((t) => t.tagId.equals(tagId))).write(
        TagsCompanion(hidden: Value(hidden)),
      );
      return tagId;
    },
    (_) {},
  );

  /// Deletes a tag, deleting its children if it is a tag group,
  /// and cleaning up all tag_record links.
  Future<void> deleteTag({
    required String commandId,
    required String tagId,
  }) => _command(commandId, ['catalog-delete-tag-v1', tagId], () async {
    final tag = await (db.select(
      db.tags,
    )..where((t) => t.tagId.equals(tagId))).getSingleOrNull();
    if (tag == null) return tagId;

    final List<String> affectedIds;
    if (tag.parent == 1) {
      final children = await (db.select(
        db.tags,
      )..where((t) => t.parentTagId.equals(tagId))).get();
      affectedIds = [tagId, ...children.map((c) => c.tagId)];
    } else {
      affectedIds = [tagId];
    }

    final affectedSet = affectedIds.toSet();
    await (db.delete(
      db.tagRecords,
    )..where((t) => t.tagId.isIn(affectedIds))).go();

    // C-06: Strip deleted tag IDs from installment, periodic, and template rows
    // so future postings never insert orphan `tag_record` rows.
    final installments = await (db.select(
      db.installments,
    )..where((t) => t.tags.isNotNull())).get();
    for (final inst in installments) {
      final existingTags = parseInstallmentTags(inst.tags);
      if (existingTags.any(affectedSet.contains)) {
        final filtered = [
          for (final id in existingTags)
            if (!affectedSet.contains(id)) id,
        ];
        await (db.update(
          db.installments,
        )..where((t) => t.id.equals(inst.id))).write(
          InstallmentsCompanion(tags: Value(encodeInstallmentTags(filtered))),
        );
      }
    }

    final periods = await (db.select(
      db.recordPeriods,
    )..where((t) => t.tags.isNotNull())).get();
    for (final period in periods) {
      final existingTags = parsePeriodTagTokens(period.tags);
      if (existingTags.any(affectedSet.contains)) {
        final filtered = [
          for (final id in existingTags)
            if (!affectedSet.contains(id)) id,
        ];
        await (db.update(
          db.recordPeriods,
        )..where((t) => t.id.equals(period.id))).write(
          RecordPeriodsCompanion(tags: Value(encodePeriodTagTokens(filtered))),
        );
      }
    }

    final templates = await (db.select(
      db.recordTemplates,
    )..where((t) => t.tags.isNotNull())).get();
    for (final tpl in templates) {
      final existingTags = parseTemplateTagsCsv(tpl.tags);
      if (existingTags.any(affectedSet.contains)) {
        final filtered = [
          for (final id in existingTags)
            if (!affectedSet.contains(id)) id,
        ];
        await (db.update(
          db.recordTemplates,
        )..where((t) => t.id.equals(tpl.id))).write(
          RecordTemplatesCompanion(
            tags: Value(encodeTemplateTagsCsv(filtered)),
          ),
        );
      }
    }

    await (db.delete(db.tags)..where((t) => t.tagId.isIn(affectedIds))).go();

    return tagId;
  }, (_) {});
}

int? _parsePositiveCategoryId(Object? val) {
  if (val is int) return val > 0 ? val : null;
  if (val is String) {
    final parsed = int.tryParse(val.trim());
    return (parsed != null && parsed > 0) ? parsed : null;
  }
  return null;
}

int? _extractDraftCategoryId(String? rawJson) {
  if (rawJson == null || rawJson.trim().isEmpty) return null;
  try {
    final decoded = jsonDecode(rawJson);
    if (decoded is! Map) return null;
    return _parsePositiveCategoryId(decoded['categoryId']) ??
        _parsePositiveCategoryId(decoded['cate']);
  } on FormatException {
    return null;
  }
}

Future<void> _stripShadowedDraftCategoriesAtomic(
  AppDatabase db, {
  required Set<int> affectedIds,
}) async {
  if (affectedIds.isEmpty) return;
  final rows = await db.select(db.autoMaps).get();
  for (final row in rows) {
    if (row.key.trim().toUpperCase() != autoMapDraftKey) continue;
    String? cleanBlob(String? raw) {
      if (raw == null || raw.trim().isEmpty) return null;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map) return null;
        final map = <String, Object?>{
          for (final e in decoded.entries) '${e.key}': e.value,
        };
        var changed = false;
        for (final key in const ['categoryId', 'cate']) {
          final cId = _parsePositiveCategoryId(map[key]);
          if (cId != null && affectedIds.contains(cId)) {
            map.remove(key);
            changed = true;
          }
        }
        return changed ? jsonEncode(map) : null;
      } on FormatException {
        return null;
      }
    }

    final nextMapInfo = cleanBlob(row.mapInfo);
    final nextDraft = cleanBlob(row.draft);
    if (nextMapInfo != null || nextDraft != null) {
      await (db.update(db.autoMaps)..where((t) => t.id.equals(row.id))).write(
        AutoMapsCompanion(
          mapInfo: nextMapInfo != null
              ? Value(nextMapInfo)
              : const Value.absent(),
          draft: nextDraft != null ? Value(nextDraft) : const Value.absent(),
        ),
      );
    }
  }
}

/// Rewrites `extra_info.cat_ids` on same-book `budget_type == 3` rows when
/// migrating [affectedIds] -> [targetCategoryId], deduplicating and sorting
/// the resulting category IDs. Returns the number of special budget rows updated.
Future<int> migrateSpecialBudgetCategoriesAtomic(
  AppDatabase db, {
  required int bookId,
  required Set<int> affectedIds,
  required int targetCategoryId,
}) async {
  if (affectedIds.isEmpty) return 0;
  final rows =
      await (db.select(db.budgets)..where(
            (t) =>
                t.bookId.equals(bookId) &
                t.budgetType.equals(BudgetTypeCode.special),
          ))
          .get();
  var updatedCount = 0;
  for (final row in rows) {
    final meta = SpecialBudgetMeta.fromBudgetRow(
      extraInfo: row.extraInfo,
      remark: row.remark,
      section: row.section,
    );
    final migrated = meta.migrateCategories(affectedIds, targetCategoryId);
    if (migrated != null) {
      await (db.update(db.budgets)..where((t) => t.id.equals(row.id))).write(
        BudgetsCompanion(extraInfo: Value(migrated.toJsonString())),
      );
      updatedCount++;
    }
  }
  return updatedCount;
}

/// Migrates `auto_map` rule `mapCategoryId` and draft `categoryId` references
/// from [affectedIds] to [targetCategoryId] (`P-04.2`).
Future<void> migrateAutoMapCategoriesAtomic(
  AppDatabase db, {
  required Set<int> affectedIds,
  required int targetCategoryId,
}) async {
  if (affectedIds.isEmpty) return;
  final rows = await db.select(db.autoMaps).get();
  for (final row in rows) {
    final upperKey = row.key.trim().toUpperCase();
    if (upperKey == autoMapConfigKey) continue;
    if (isAutoMapRuleKey(row.key)) {
      final info = AutoMapInfo.parse(row.mapInfo);
      if (info.mapCategoryId != null &&
          affectedIds.contains(info.mapCategoryId)) {
        final updated = info.copyWith(mapCategoryId: targetCategoryId);
        await (db.update(db.autoMaps)..where((t) => t.id.equals(row.id))).write(
          AutoMapsCompanion(mapInfo: Value(updated.encode())),
        );
      }
    } else if (upperKey == autoMapDraftKey) {
      String? migrateDraftBlob(String? raw) {
        if (raw == null || raw.trim().isEmpty) return null;
        try {
          final decoded = jsonDecode(raw);
          if (decoded is! Map) return null;
          final map = <String, Object?>{
            for (final e in decoded.entries) '${e.key}': e.value,
          };
          final explicitCatId = _parsePositiveCategoryId(map['categoryId']);
          final cateCatId = _parsePositiveCategoryId(map['cate']);
          final resolvedCatId = explicitCatId ?? cateCatId;
          var changed = false;
          if (resolvedCatId != null && affectedIds.contains(resolvedCatId)) {
            map['categoryId'] = targetCategoryId;
            changed = true;
          }
          if (cateCatId != null && affectedIds.contains(cateCatId)) {
            map.remove('cate');
            changed = true;
          }
          return changed ? jsonEncode(map) : null;
        } on FormatException {
          return null;
        }
      }

      final nextMapInfo = migrateDraftBlob(row.mapInfo);
      final nextDraft = migrateDraftBlob(row.draft);
      if (nextMapInfo != null || nextDraft != null) {
        await (db.update(db.autoMaps)..where((t) => t.id.equals(row.id))).write(
          AutoMapsCompanion(
            mapInfo: nextMapInfo != null
                ? Value(nextMapInfo)
                : const Value.absent(),
            draft: nextDraft != null ? Value(nextDraft) : const Value.absent(),
          ),
        );
      }
    }
  }
}
