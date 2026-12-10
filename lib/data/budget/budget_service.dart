import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/failure.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/billing_period.dart';
import '../../domain/rules/budget_rules.dart';
import '../db/database.dart';
import '../db/failures.dart';
import '../repo/ledger_queries.dart' show statEntryOf;

final BigInt _maxBudgetSqliteInt64 = BigInt.parse('9223372036854775807');
const _budgetUuid = Uuid();

/// Mutating write service for budgets (docs/modules/budget.md R1, R4, R6..R8, ADR-009).
final class BudgetService {
  BudgetService(this.db);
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

  /// Sets the budget mode (monthly = 0, yearly = 1) for the book in `ti_preference`.
  Future<void> setBudgetMode({
    required String commandId,
    required int bookId,
    required BudgetMode mode,
  }) =>
      _command(commandId, ['budget-set-mode-v1', bookId, mode.value], () async {
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              Preference(
                key: 'budget_mode_$bookId',
                value: mode.value.toString(),
              ),
            );
        return mode.value.toString();
      }, (id) {});

  /// Upserts book-wide total budget for [section].
  Future<int> upsertTotalBudget({
    required String commandId,
    required int bookId,
    required String section,
    required BigInt amountMinor,
    bool autoCopy = false,
    bool forward = false,
  }) {
    if (amountMinor.isNegative) {
      throw const Failure(FailureCode.validation, '预算金额不能为负');
    }
    if (amountMinor > _maxBudgetSqliteInt64) {
      throw const Failure(FailureCode.validation, '预算金额超出系统上限');
    }
    return _command(
      commandId,
      [
        'budget-upsert-total-v1',
        bookId,
        section,
        amountMinor.toString(),
        autoCopy,
        forward,
      ],
      () async {
        final book = await (db.select(
          db.accountBooks,
        )..where((t) => t.id.equals(bookId))).getSingleOrNull();
        if (book == null) {
          throw const Failure(FailureCode.validation, '账本不存在');
        }

        final existing =
            await (db.select(db.budgets)..where(
                  (t) =>
                      t.bookId.equals(bookId) &
                      t.section.equals(section) &
                      t.budgetType.equals(BudgetTypeCode.total) &
                      t.recordCatId.equals(-1),
                ))
                .getSingleOrNull();

        final extra = BudgetExtra(
          autoCopy: autoCopy,
          forward: forward,
          baseMinor: amountMinor,
        ).toJsonString();

        if (existing != null) {
          await (db.update(
            db.budgets,
          )..where((t) => t.id.equals(existing.id))).write(
            BudgetsCompanion(
              amountMinor: Value(amountMinor),
              extraInfo: Value(extra),
            ),
          );
          return existing.id.toString();
        } else {
          final maxIdRow = await db
              .customSelect('SELECT MAX(id) AS m FROM budget')
              .getSingleOrNull();
          final newId = ((maxIdRow?.data['m'] as int?) ?? 0) + 1;

          await db
              .into(db.budgets)
              .insert(
                BudgetsCompanion.insert(
                  id: Value(newId),
                  budgetType: BudgetTypeCode.total,
                  recordCatId: -1,
                  amountMinor: amountMinor,
                  bookId: bookId,
                  section: section,
                  sort: const Value(0),
                  createDate: _now(),
                  extraInfo: Value(extra),
                ),
              );
          return newId.toString();
        }
      },
      (id) => int.parse(id),
    );
  }

  /// Upserts category budget (expense = 1, saving = 2).
  ///
  /// For expense category budgets (`budgetType == 1`), automatically triggers
  /// R7 in the same transaction: recalculates the sum of all expense category
  /// budgets for the same book and section, and auto-creates or upscales the
  /// total budget (`budget_type == 0`) and updates its `extraInfo.base`!
  Future<int> upsertCategoryBudget({
    required String commandId,
    required int bookId,
    required String section,
    required int categoryId,
    required int budgetType,
    required BigInt amountMinor,
    bool autoCopy = false,
    bool forward = false,
  }) {
    if (amountMinor.isNegative) {
      throw const Failure(FailureCode.validation, '预算金额不能为负');
    }
    if (amountMinor > _maxBudgetSqliteInt64) {
      throw const Failure(FailureCode.validation, '预算金额超出系统上限');
    }
    return _command(
      commandId,
      [
        'budget-upsert-category-v1',
        bookId,
        section,
        categoryId,
        budgetType,
        amountMinor.toString(),
        autoCopy,
        forward,
      ],
      () async {
        if (budgetType != BudgetTypeCode.expenseCategory &&
            budgetType != BudgetTypeCode.savingCategory) {
          throw const Failure(FailureCode.validation, '分类预算类型无效');
        }
        final book = await (db.select(
          db.accountBooks,
        )..where((t) => t.id.equals(bookId))).getSingleOrNull();
        if (book == null) {
          throw const Failure(FailureCode.validation, '账本不存在');
        }
        final category = await (db.select(
          db.recordCategories,
        )..where((t) => t.id.equals(categoryId))).getSingleOrNull();
        if (category == null) {
          throw const Failure(FailureCode.validation, '分类不存在');
        }
        if (category.accountBookId != bookId) {
          throw const Failure(FailureCode.validation, '所选分类不属于当前账本');
        }
        final expectedCatType = budgetType == BudgetTypeCode.savingCategory
            ? RecordDirection.income
            : RecordDirection.expense;
        if (category.type != expectedCatType) {
          throw const Failure(FailureCode.validation, '分类收支方向与预算类型不匹配');
        }

        final existing =
            await (db.select(db.budgets)..where(
                  (t) =>
                      t.bookId.equals(bookId) &
                      t.section.equals(section) &
                      t.budgetType.equals(budgetType) &
                      t.recordCatId.equals(categoryId),
                ))
                .getSingleOrNull();

        final extra = BudgetExtra(
          autoCopy: autoCopy,
          forward: forward,
          baseMinor: amountMinor,
        ).toJsonString();

        final int catBudgetId;
        if (existing != null) {
          await (db.update(
            db.budgets,
          )..where((t) => t.id.equals(existing.id))).write(
            BudgetsCompanion(
              amountMinor: Value(amountMinor),
              extraInfo: Value(extra),
            ),
          );
          catBudgetId = existing.id;
        } else {
          final maxIdRow = await db
              .customSelect('SELECT MAX(id) AS m FROM budget')
              .getSingleOrNull();
          catBudgetId = ((maxIdRow?.data['m'] as int?) ?? 0) + 1;

          await db
              .into(db.budgets)
              .insert(
                BudgetsCompanion.insert(
                  id: Value(catBudgetId),
                  budgetType: budgetType,
                  recordCatId: categoryId,
                  amountMinor: amountMinor,
                  bookId: bookId,
                  section: section,
                  sort: const Value(0),
                  createDate: _now(),
                  extraInfo: Value(extra),
                ),
              );
        }

        // R7: When setting expense category budget, upscale total budget using
        // per-tree `max(parentBudget, Σ childBudgets)` (`P-10`).
        if (budgetType == BudgetTypeCode.expenseCategory) {
          final expenseBudgets =
              await (db.select(db.budgets)..where(
                    (t) =>
                        t.bookId.equals(bookId) &
                        t.section.equals(section) &
                        t.budgetType.equals(BudgetTypeCode.expenseCategory),
                  ))
                  .get();
          final bookCats = await (db.select(
            db.recordCategories,
          )..where((t) => t.accountBookId.equals(bookId))).get();
          final parentByCatId = <int, int>{
            for (final c in bookCats) c.id: c.parentCatId,
          };

          final sumMinor = sumCategoryTreeBudgets(
            budgetsByCategoryId: <int, BigInt>{
              for (final b in expenseBudgets) b.recordCatId: b.amountMinor,
            },
            parentByCategoryId: parentByCatId,
          );
          final sumBaseMinor = sumCategoryTreeBudgets(
            budgetsByCategoryId: <int, BigInt>{
              for (final b in expenseBudgets)
                b.recordCatId: BudgetExtra.fromJson(
                  b.extraInfo,
                  fallbackAmountMinor: b.amountMinor,
                ).baseMinor,
            },
            parentByCategoryId: parentByCatId,
          );
          if (sumMinor > _maxBudgetSqliteInt64 ||
              sumBaseMinor > _maxBudgetSqliteInt64) {
            throw const Failure(FailureCode.validation, '分类预算累计总额超出系统上限');
          }

          final totalBudget =
              await (db.select(db.budgets)..where(
                    (t) =>
                        t.bookId.equals(bookId) &
                        t.section.equals(section) &
                        t.budgetType.equals(BudgetTypeCode.total) &
                        t.recordCatId.equals(-1),
                  ))
                  .getSingleOrNull();

          if (totalBudget == null) {
            final maxIdRow = await db
                .customSelect('SELECT MAX(id) AS m FROM budget')
                .getSingleOrNull();
            final newTotalId = ((maxIdRow?.data['m'] as int?) ?? 0) + 1;
            final totalExtra = BudgetExtra(
              autoCopy: false,
              forward: false,
              baseMinor: sumBaseMinor,
            ).toJsonString();

            await db
                .into(db.budgets)
                .insert(
                  BudgetsCompanion.insert(
                    id: Value(newTotalId),
                    budgetType: BudgetTypeCode.total,
                    recordCatId: -1,
                    amountMinor: sumMinor,
                    bookId: bookId,
                    section: section,
                    sort: const Value(0),
                    createDate: _now(),
                    extraInfo: Value(totalExtra),
                  ),
                );
          } else {
            final currentExtra = BudgetExtra.fromJson(
              totalBudget.extraInfo,
              fallbackAmountMinor: totalBudget.amountMinor,
            );
            if (sumMinor > totalBudget.amountMinor ||
                sumBaseMinor > currentExtra.baseMinor) {
              final nextTotalMinor = sumMinor > totalBudget.amountMinor
                  ? sumMinor
                  : totalBudget.amountMinor;
              final nextBaseMinor = sumBaseMinor > currentExtra.baseMinor
                  ? sumBaseMinor
                  : currentExtra.baseMinor;
              final updatedExtra = currentExtra
                  .copyWith(baseMinor: nextBaseMinor)
                  .toJsonString();

              await (db.update(
                db.budgets,
              )..where((t) => t.id.equals(totalBudget.id))).write(
                BudgetsCompanion(
                  amountMinor: Value(nextTotalMinor),
                  extraInfo: Value(updatedExtra),
                ),
              );
            }
          }
        }

        return catBudgetId.toString();
      },
      (id) => int.parse(id),
    );
  }

  /// Creates or updates a special budget (`budget_type == 3`, `record_cat_id == -1`)
  /// with an immutable unique `sp_<12hex>` `section`, strictly isolated from
  /// regular period budgets and R7 total budget upscaling.
  Future<int> upsertSpecialBudget({
    required String commandId,
    required int bookId,
    int? budgetId,
    required String name,
    required BigInt amountMinor,
    required String startDate,
    String? endDate,
    List<int> categoryIds = const <int>[],
    List<String> tagIds = const <String>[],
    String? remark,
    bool archived = false,
  }) {
    final trimmedName = name.trim();
    if (trimmedName.isEmpty) {
      throw const Failure(FailureCode.validation, '请输入专项名称');
    }
    if (trimmedName.runes.length > 40) {
      throw const Failure(FailureCode.validation, '专项名称不能超过 40 个字');
    }
    if (amountMinor <= BigInt.zero) {
      throw const Failure(FailureCode.validation, '预算金额须大于 0');
    }
    if (amountMinor > _maxBudgetSqliteInt64) {
      throw const Failure(FailureCode.validation, '预算金额超出系统上限');
    }
    final normStart = normalizeSpecialBudgetDate(startDate);
    if (normStart == null) {
      throw const Failure(FailureCode.validation, '请选择有效的开始日期');
    }
    String? normEnd;
    if (endDate != null && endDate.trim().isNotEmpty) {
      normEnd = normalizeSpecialBudgetDate(endDate);
      if (normEnd == null) {
        throw const Failure(FailureCode.validation, '请选择有效的截止日期');
      }
      if (normEnd.compareTo(normStart) < 0) {
        throw const Failure(FailureCode.validation, '截止日期不能早于开始日期');
      }
    }
    if (categoryIds.any((id) => id <= 0)) {
      throw const Failure(FailureCode.validation, '分类无效');
    }
    final cleanCatIds = categoryIds.toSet().toList()..sort();
    final seenTagIds = <String>{};
    final cleanTagIds = <String>[];
    for (final rawTag in tagIds) {
      final t = rawTag.trim();
      if (t.isNotEmpty && seenTagIds.add(t)) {
        cleanTagIds.add(t);
      }
    }
    final trimmedRemark = remark?.trim() ?? '';
    final effectiveRemark = trimmedRemark.isEmpty ? null : trimmedRemark;

    return _command(
      commandId,
      [
        'budget-upsert-special-v1',
        bookId,
        budgetId,
        trimmedName,
        amountMinor.toString(),
        normStart,
        normEnd,
        cleanCatIds,
        cleanTagIds,
        effectiveRemark,
        archived,
      ],
      () async {
        final book = await (db.select(
          db.accountBooks,
        )..where((t) => t.id.equals(bookId))).getSingleOrNull();
        if (book == null) {
          throw const Failure(FailureCode.validation, '账本不存在');
        }

        Budget? existing;
        SpecialBudgetMeta? existingMeta;
        if (budgetId != null) {
          existing = await (db.select(
            db.budgets,
          )..where((t) => t.id.equals(budgetId))).getSingleOrNull();
          if (existing == null ||
              existing.budgetType != BudgetTypeCode.special) {
            throw const Failure(FailureCode.validation, '专项预算不存在');
          }
          if (existing.bookId != bookId) {
            throw const Failure(FailureCode.validation, '专项预算不属于当前账本');
          }
          existingMeta = SpecialBudgetMeta.fromBudgetRow(
            extraInfo: existing.extraInfo,
            remark: existing.remark,
            section: existing.section,
          );
        }

        if (cleanCatIds.isNotEmpty) {
          final cats = await (db.select(
            db.recordCategories,
          )..where((t) => t.id.isIn(cleanCatIds))).get();
          if (cats.length != cleanCatIds.length) {
            throw const Failure(FailureCode.validation, '存在无效或已删除的分类');
          }
          for (final cat in cats) {
            if (cat.accountBookId != bookId) {
              throw const Failure(FailureCode.validation, '所选分类不属于当前账本');
            }
            if (cat.type != RecordDirection.expense) {
              throw const Failure(FailureCode.validation, '专项预算仅支持选择支出分类');
            }
          }
        }

        if (cleanTagIds.isNotEmpty) {
          final previouslyStoredTags =
              existingMeta?.tagIds.toSet() ?? const <String>{};
          final newlySelectedTags = <String>[
            for (final tid in cleanTagIds)
              if (!previouslyStoredTags.contains(tid)) tid,
          ];
          if (newlySelectedTags.isNotEmpty) {
            final dbTags = await (db.select(
              db.tags,
            )..where((t) => t.tagId.isIn(newlySelectedTags))).get();
            if (dbTags.length != newlySelectedTags.length) {
              throw const Failure(FailureCode.validation, '所选标签不存在');
            }
          }
        }

        String resolvedSection = existing?.section.trim() ?? '';
        if (resolvedSection.isEmpty) {
          while (true) {
            final candidate =
                'sp_${_budgetUuid.v4().replaceAll('-', '').substring(0, 12)}';
            final dup =
                await (db.select(db.budgets)
                      ..where((t) => t.section.equals(candidate))
                      ..limit(1))
                    .getSingleOrNull();
            if (dup == null) {
              resolvedSection = candidate;
              break;
            }
          }
        }

        final meta = SpecialBudgetMeta(
          name: trimmedName,
          startDate: normStart,
          endDate: normEnd,
          categoryIds: cleanCatIds,
          tagIds: cleanTagIds,
          archived: archived,
          raw: existingMeta?.raw ?? const <String, Object?>{},
        );

        final existingRow = existing;
        if (existingRow != null) {
          await (db.update(
            db.budgets,
          )..where((t) => t.id.equals(existingRow.id))).write(
            BudgetsCompanion(
              amountMinor: Value(amountMinor),
              section: Value(resolvedSection),
              remark: Value(effectiveRemark),
              extraInfo: Value(meta.toJsonString()),
            ),
          );
          return existingRow.id.toString();
        } else {
          final maxIdRow = await db
              .customSelect('SELECT MAX(id) AS m FROM budget')
              .getSingleOrNull();
          final newId = ((maxIdRow?.data['m'] as int?) ?? 0) + 1;

          await db
              .into(db.budgets)
              .insert(
                BudgetsCompanion.insert(
                  id: Value(newId),
                  budgetType: BudgetTypeCode.special,
                  recordCatId: -1,
                  amountMinor: amountMinor,
                  bookId: bookId,
                  section: resolvedSection,
                  sort: const Value(0),
                  createDate: _now(),
                  remark: Value(effectiveRemark),
                  extraInfo: Value(meta.toJsonString()),
                ),
              );
          return newId.toString();
        }
      },
      (id) => int.parse(id),
    );
  }

  /// Archives or unarchives an existing special budget (`budget_type == 3`).
  Future<void> setSpecialBudgetArchived({
    required String commandId,
    required int budgetId,
    required bool archived,
  }) => _command(
    commandId,
    ['budget-archive-special-v1', budgetId, archived],
    () async {
      final existing = await (db.select(
        db.budgets,
      )..where((t) => t.id.equals(budgetId))).getSingleOrNull();
      if (existing == null || existing.budgetType != BudgetTypeCode.special) {
        throw const Failure(FailureCode.validation, '专项预算不存在');
      }
      final meta = SpecialBudgetMeta.fromBudgetRow(
        extraInfo: existing.extraInfo,
        remark: existing.remark,
        section: existing.section,
      );
      await (db.update(db.budgets)..where((t) => t.id.equals(budgetId))).write(
        BudgetsCompanion(
          extraInfo: Value(meta.copyWith(archived: archived).toJsonString()),
        ),
      );
      return budgetId.toString();
    },
    (_) {},
  );

  /// Physically deletes a budget row.
  Future<void> deleteBudget({
    required String commandId,
    required int budgetId,
  }) => _command(commandId, ['budget-delete-v1', budgetId], () async {
    await (db.delete(db.budgets)..where((t) => t.id.equals(budgetId))).go();
    return budgetId.toString();
  }, (id) {});

  /// Automatically copies / carries over budgets from the previous period to
  /// [currentPeriod] when the current period has no budgets and the previous period
  /// has at least one budget with `acopy == true`.
  ///
  /// Allows arbitrary numbers of
  /// category budgets and total budget to be copied/carried over simultaneously.
  Future<int> ensureAutoCarryoverIfNeeded({
    required String commandId,
    required int bookId,
    required BudgetMode mode,
    required BillingPeriod currentPeriod,
    required int startDay,
  }) => _command(
    commandId,
    [
      'budget-auto-carryover-v1',
      bookId,
      mode.value,
      currentPeriod.monthlySection,
      currentPeriod.yearlySection,
      startDay,
    ],
    () async {
      final currentSection = mode == BudgetMode.yearly
          ? currentPeriod.yearlySection
          : currentPeriod.monthlySection;

      // Check if currentSection has ANY regular period budgets (exclude special budgets)
      final existingCurrent =
          await (db.select(db.budgets)..where(
                (t) =>
                    t.bookId.equals(bookId) &
                    t.section.equals(currentSection) &
                    t.budgetType.equals(BudgetTypeCode.special).not(),
              ))
              .get();
      if (existingCurrent.isNotEmpty) {
        return '0';
      }

      // Determine previous period and section
      final BillingPeriod prevPeriod = mode == BudgetMode.yearly
          ? currentPeriod.previousYear(startDay)
          : currentPeriod.previous(startDay);
      final String prevSection = mode == BudgetMode.yearly
          ? prevPeriod.yearlySection
          : prevPeriod.monthlySection;

      // Query regular period budgets from previous period (exclude special budgets)
      final prevBudgets =
          await (db.select(db.budgets)..where(
                (t) =>
                    t.bookId.equals(bookId) &
                    t.section.equals(prevSection) &
                    t.budgetType.equals(BudgetTypeCode.special).not(),
              ))
              .get();

      final copyCandidates = <Budget>[];
      for (final b in prevBudgets) {
        final extra = BudgetExtra.fromJson(
          b.extraInfo,
          fallbackAmountMinor: b.amountMinor,
        );
        if (extra.autoCopy) {
          copyCandidates.add(b);
        }
      }

      if (copyCandidates.isEmpty) {
        return '0';
      }

      final hasForward = copyCandidates.any(
        (b) => BudgetExtra.fromJson(
          b.extraInfo,
          fallbackAmountMinor: b.amountMinor,
        ).forward,
      );

      List<BudgetRecordInput> prevRecordInputs = const [];
      List<BudgetCategoryNode> allCategoryNodes = const [];

      if (hasForward) {
        final rawRecords =
            await (db.select(db.records)..where(
                  (t) =>
                      t.accountBookId.equals(bookId) &
                      t.recordTime.isBiggerOrEqualValue(prevPeriod.startMs) &
                      t.recordTime.isSmallerOrEqualValue(prevPeriod.endMs) &
                      t.type.isNotIn([
                        RecordType.balanceAdjust,
                        RecordType.reimburseReceipt,
                      ]),
                ))
                .get();

        prevRecordInputs = rawRecords
            .map(
              (r) => BudgetRecordInput(
                recordId: r.recordId,
                recordCatId: r.recordCatId,
                entry: statEntryOf(r),
              ),
            )
            .toList();

        final dbCats = await (db.select(
          db.recordCategories,
        )..where((t) => t.accountBookId.equals(bookId))).get();

        allCategoryNodes = dbCats
            .map(
              (c) => BudgetCategoryNode(
                id: c.id,
                name: c.name,
                icon: c.icon,
                type: c.type,
                parentCatId: c.parentCatId,
              ),
            )
            .toList();
      }

      final maxIdRow = await db
          .customSelect('SELECT MAX(id) AS m FROM budget')
          .getSingleOrNull();
      var nextId = ((maxIdRow?.data['m'] as int?) ?? 0) + 1;

      var copiedCount = 0;
      for (final b in copyCandidates) {
        final extra = BudgetExtra.fromJson(
          b.extraInfo,
          fallbackAmountMinor: b.amountMinor,
        );
        final BigInt newAmount;
        if (!extra.forward) {
          newAmount = extra.baseMinor;
        } else {
          final BigInt rawPrevUsed;
          if (b.budgetType == BudgetTypeCode.total) {
            final usage = computeTotalBudgetUsage(
              amountMinor: b.amountMinor,
              records: prevRecordInputs,
            );
            rawPrevUsed = usage.rawUsedMinor;
          } else {
            final catNode = allCategoryNodes.firstWhere(
              (c) => c.id == b.recordCatId,
              orElse: () => BudgetCategoryNode(
                id: b.recordCatId,
                name: '',
                type: b.budgetType == BudgetTypeCode.savingCategory ? 1 : 0,
              ),
            );
            final usage = computeCategoryBudgetUsage(
              category: catNode,
              allCategories: allCategoryNodes,
              amountMinor: b.amountMinor,
              budgetType: b.budgetType,
              records: prevRecordInputs,
            );
            rawPrevUsed = usage.rawUsedMinor;
          }
          newAmount = computeNextPeriodCarryover(
            baseAmountMinor: extra.baseMinor,
            prevAmountMinor: b.amountMinor,
            rawPrevUsedMinor: rawPrevUsed,
            forward: true,
          );
        }

        final newExtra = extra.copyWith(autoCopy: true).toJsonString();

        await db
            .into(db.budgets)
            .insert(
              BudgetsCompanion.insert(
                id: Value(nextId),
                budgetType: b.budgetType,
                recordCatId: b.recordCatId,
                amountMinor: newAmount,
                bookId: bookId,
                section: currentSection,
                sort: Value(b.sort),
                createDate: _now(),
                remark: Value(b.remark),
                extraInfo: Value(newExtra),
              ),
            );
        nextId++;
        copiedCount++;
      }

      // Check R7 after all copied (`P-10`: per-tree `max(parent, Σ children)`,
      // and NEVER overwrite `totalBudget.extraInfo.base` when carryover raises `amountMinor`).
      final expenseBudgets =
          await (db.select(db.budgets)..where(
                (t) =>
                    t.bookId.equals(bookId) &
                    t.section.equals(currentSection) &
                    t.budgetType.equals(BudgetTypeCode.expenseCategory),
              ))
              .get();
      if (expenseBudgets.isNotEmpty) {
        final parentByCatId = allCategoryNodes.isNotEmpty
            ? <int, int>{for (final c in allCategoryNodes) c.id: c.parentCatId}
            : <int, int>{
                for (final c in await (db.select(
                  db.recordCategories,
                )..where((t) => t.accountBookId.equals(bookId))).get())
                  c.id: c.parentCatId,
              };
        final sumMinor = sumCategoryTreeBudgets(
          budgetsByCategoryId: <int, BigInt>{
            for (final b in expenseBudgets) b.recordCatId: b.amountMinor,
          },
          parentByCategoryId: parentByCatId,
        );
        final sumBaseMinor = sumCategoryTreeBudgets(
          budgetsByCategoryId: <int, BigInt>{
            for (final b in expenseBudgets)
              b.recordCatId: BudgetExtra.fromJson(
                b.extraInfo,
                fallbackAmountMinor: b.amountMinor,
              ).baseMinor,
          },
          parentByCategoryId: parentByCatId,
        );
        final totalBudget =
            await (db.select(db.budgets)..where(
                  (t) =>
                      t.bookId.equals(bookId) &
                      t.section.equals(currentSection) &
                      t.budgetType.equals(BudgetTypeCode.total) &
                      t.recordCatId.equals(-1),
                ))
                .getSingleOrNull();

        if (totalBudget == null) {
          final totalExtra = BudgetExtra(
            autoCopy: false,
            forward: false,
            baseMinor: sumBaseMinor,
          ).toJsonString();

          await db
              .into(db.budgets)
              .insert(
                BudgetsCompanion.insert(
                  id: Value(nextId),
                  budgetType: BudgetTypeCode.total,
                  recordCatId: -1,
                  amountMinor: sumMinor,
                  bookId: bookId,
                  section: currentSection,
                  sort: const Value(0),
                  createDate: _now(),
                  extraInfo: Value(totalExtra),
                ),
              );
        } else if (sumMinor > totalBudget.amountMinor) {
          final currentExtra = BudgetExtra.fromJson(
            totalBudget.extraInfo,
            fallbackAmountMinor: totalBudget.amountMinor,
          );
          final updatedExtra = currentExtra.toJsonString();

          await (db.update(
            db.budgets,
          )..where((t) => t.id.equals(totalBudget.id))).write(
            BudgetsCompanion(
              amountMinor: Value(sumMinor),
              extraInfo: Value(updatedExtra),
            ),
          );
        }
      }

      return copiedCount.toString();
    },
    (res) => int.parse(res),
  );
}
