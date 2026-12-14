import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../../domain/ledger/effects.dart';
import '../../domain/ledger/record_extra.dart';
import '../../domain/ledger/record_relations.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart';
import '../../domain/rules/currency_rates.dart';
import '../../domain/rules/debt_rules.dart';
import '../db/database.dart';
import '../db/failures.dart';
import '../ledger/ledger_service.dart'
    show factsOf, isAssetVisibleInBook, removeDeletedAssetFromDisplayPrefs;

const _uuid = Uuid();
final _maxAmountMinor = BigInt.parse('8888888888800');

/// Write boundary for docs/modules/debt.md R1..R5 Debt Management (Lending & Borrowing).
///
/// Every command runs inside a single idempotent transaction (`ADR-009`),
/// updates funding account balances via `netEffects` (`ADR-012`), and
/// recomputes debt principal & `loan_info` from live `{5, 6, 7, 8}` records.
final class DebtService {
  DebtService(this.db);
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

  /// Creates a lending (`subType = 99`) or borrowing (`subType = 100`) project,
  /// binds `asset_book` (`docs/modules/debt.md` R1), writes the initial `{5|6}` principal
  /// record (`startDate + 1ms`), updates the optional funding account, and
  /// stores `is_effective_asset = 0` when [countedInNetWorth] is `true`
  /// (`docs/modules/debt.md` R1).
  Future<int> createDebt({
    required String commandId,
    required int subType,
    required String name,
    required Money principal,
    required int bookId,
    List<int>? bookIds,
    required int startDate,
    int endDate = noRef,
    int fundingAssetId = noRef,
    Money? fundingAmount,
    bool countedInNetWorth = true,
    bool isDeposit = false,
    String? currency,
    String? remark,
  }) => _command(
    commandId,
    [
      'debt-create-v1',
      subType,
      name,
      principal.toJson(),
      bookId,
      bookIds,
      startDate,
      endDate,
      fundingAssetId,
      fundingAmount?.toJson(),
      countedInNetWorth,
      currency,
      remark,
      if (isDeposit) isDeposit,
    ],
    () async {
      _validateSubType(subType);
      if (isDeposit && subType != AssetType.debtLend) {
        throw const Failure(FailureCode.validation, '押金仅支持应收方向');
      }
      final trimmedName = _validateDebtName(name, isDeposit: isDeposit);
      _validatePositiveMoney(principal, isDeposit ? '押金金额须大于 0' : '本金金额须大于 0');
      final effectiveEndDate = _alignSameDayEndDate(startDate, endDate);
      _validateDates(startDate, effectiveEndDate, isDeposit: isDeposit);
      final trimmedRemark = _normalizeRemark(remark);

      final resolvedBooks = _resolveBookIds(bookId, bookIds);
      for (final bId in resolvedBooks) {
        await _requireBook(bId);
      }
      final primaryBookId = resolvedBooks.first;

      final normDebtCurr = normalizeCurrency(currency);
      final effectiveDebtCurr = normDebtCurr ?? baseCurrency;
      final rates = await _loadValidatedRates({effectiveDebtCurr});

      final resolvedAmounts = await _resolveAmounts(
        debtCurrency: effectiveDebtCurr,
        sourceMinor: principal.storageMinor,
        fundingAssetId: fundingAssetId,
        explicitFundingAmount: fundingAmount,
        rates: rates,
        requireActiveFunding: true,
        bookId: primaryBookId,
      );

      final minSortRow = await db
          .customSelect('SELECT COALESCE(MIN(sort), 0) AS s FROM asset')
          .getSingle();
      final nextSort = minSortRow.read<int>('s') - 1;
      final now = _now();

      final initialInfo = LoanInfo(
        schemaVersion: 2,
        startDate: startDate,
        endDate: effectiveEndDate,
        totalDebtMoneyMinor: principal.storageMinor,
        manualSettled: false,
        positionsUpdatedAtMs: now,
        isDeposit: isDeposit,
        currencyPositions: [
          LoanCurrencyPosition(
            currencyCode: effectiveDebtCurr,
            principalBalanceMinor: principal.storageMinor,
            totalPrincipalMinor: principal.storageMinor,
          ),
        ],
      );

      final debtId = await db
          .into(db.assets)
          .insert(
            AssetsCompanion.insert(
              name: trimmedName,
              balanceMinor: principal.storageMinor,
              initMoneyMinor: principal.storageMinor,
              type: AssetType.debt,
              subType: Value(subType),
              createDate: now,
              sort: Value(nextSort),
              remark: Value(trimmedRemark.isEmpty ? null : trimmedRemark),
              status: const Value(AssetStatus.active),
              isEffectiveAsset: Value(
                debtEffectiveAssetFlag(countedInNetWorth: countedInNetWorth),
              ),
              currency: Value(normDebtCurr),
              loanInfo: Value(initialInfo.encode()),
            ),
          );

      for (final bId in resolvedBooks) {
        await db
            .into(db.assetBooks)
            .insertOnConflictUpdate(
              AssetBooksCompanion.insert(assetId: debtId, bookId: bId),
            );
      }

      final spec = buildPrincipalRecordSpec(
        debtSubType: subType,
        debtId: debtId,
        fundingAssetId: fundingAssetId,
        isRepayment: false,
      );
      final recId = _uuid.v4();
      final recRow = RecordsCompanion(
        recordId: Value(recId),
        type: Value(spec.type),
        subType: Value(spec.subType),
        moneyMinor: Value(resolvedAmounts.recordMoneyMinor),
        remark: Value(trimmedRemark),
        recordTime: Value(principalRecordTimestamp(startDate)),
        recordCatId: const Value(noRef),
        assetId: const Value(noRef),
        fromAssetId: Value(spec.fromAssetId),
        toAssetId: Value(spec.toAssetId),
        accountBookId: Value(primaryBookId),
        excludeBudget: const Value(false),
        excludeExIn: const Value(false),
        extraInfo: Value(resolvedAmounts.extraInfo),
        createDate: Value(now),
      );

      final recFacts = _factsOfCompanion(recRow);
      await _applyNet(netEffects(after: [recFacts]));
      await _touchAssets([recFacts]);
      await db.into(db.records).insert(recRow);

      await _recomputeAndSaveDebt(debtId);
      return '$debtId';
    },
    int.parse,
  );

  /// Updates debt metadata (`name`, `remark`, `startDate`, `endDate`,
  /// `countedInNetWorth`, and `asset_book` bindings).
  Future<void> updateDebt({
    required String commandId,
    required int debtId,
    required String name,
    int? startDate,
    int? endDate,
    required bool countedInNetWorth,
    String? remark,
    int? bookId,
    List<int>? bookIds,
  }) => _command(
    commandId,
    [
      'debt-update-v1',
      debtId,
      name,
      startDate,
      endDate,
      countedInNetWorth,
      remark,
      bookId,
      bookIds,
    ],
    () async {
      final debt = await _requireDebt(debtId);
      final info = LoanInfo.parse(debt.loanInfo);
      final trimmedName = _validateDebtName(name, isDeposit: info.isDeposit);
      final trimmedRemark = _normalizeRemark(remark);

      final nextStart = startDate ?? info.startDate;
      final nextEnd = _alignSameDayEndDate(
        nextStart,
        endDate ?? info.endDate,
        previousAlignedStartDate: endDate == null ? info.startDate : null,
      );
      _validateDates(nextStart, nextEnd, isDeposit: info.isDeposit);

      final updatedInfo = info.copyWith(
        schemaVersion: 2,
        startDate: nextStart,
        endDate: nextEnd,
      );

      await (db.update(db.assets)..where((t) => t.id.equals(debtId))).write(
        AssetsCompanion(
          name: Value(trimmedName),
          remark: Value(trimmedRemark.isEmpty ? null : trimmedRemark),
          isEffectiveAsset: Value(
            debtEffectiveAssetFlag(countedInNetWorth: countedInNetWorth),
          ),
          loanInfo: Value(updatedInfo.encode()),
        ),
      );

      if (startDate != null) {
        final incRecords = await _loadLiveIncreaseRecords(debt);
        final initialRec = _findInitialPrincipalRecord(
          debt,
          info,
          incRecords,
          startDateChanged: nextStart != info.startDate,
        );
        final targetRecordTime = principalRecordTimestamp(nextStart);
        if (initialRec != null && initialRec.recordTime != targetRecordTime) {
          await (db.update(db.records)
                ..where((t) => t.recordId.equals(initialRec.recordId)))
              .write(RecordsCompanion(recordTime: Value(targetRecordTime)));
        }
      }

      if (bookId != null || bookIds != null) {
        final resolvedBooks = _resolveBookIds(
          bookId ?? (bookIds!.isNotEmpty ? bookIds.first : 1),
          bookIds,
        );
        for (final bId in resolvedBooks) {
          await _requireBook(bId);
        }
        await (db.delete(
          db.assetBooks,
        )..where((t) => t.assetId.equals(debtId))).go();
        for (final bId in resolvedBooks) {
          await db
              .into(db.assetBooks)
              .insert(AssetBooksCompanion.insert(assetId: debtId, bookId: bId));
        }
      }
      return '$debtId';
    },
    (_) {},
  );

  /// Records additional principal (`type=5` 借入 or `type=6` 借出) at
  /// `operateDate + 1ms` and recomputes the debt balance.
  Future<String> addPrincipal({
    required String commandId,
    required int debtId,
    required Money amount,
    required int operateDate,
    required int bookId,
    int fundingAssetId = noRef,
    Money? fundingAmount,
    String remark = '',
  }) => _command(
    commandId,
    [
      'debt-add-principal-v1',
      debtId,
      amount.toJson(),
      operateDate,
      bookId,
      fundingAssetId,
      fundingAmount?.toJson(),
      remark,
    ],
    () async {
      final debt = await _requireDebt(debtId);
      if (debt.status == AssetStatus.settled) {
        throw const Failure(FailureCode.validation, '该借贷已结清，请先重新开启后再追加本金');
      }
      _validatePositiveMoney(amount, '追加本金须大于 0');
      await _requireBook(bookId);
      final trimmedRemark = _normalizeRemark(remark);

      final effectiveDebtCurr =
          normalizeCurrency(debt.currency) ?? baseCurrency;
      final rates = await _loadValidatedRates({effectiveDebtCurr});
      final resolved = await _resolveAmounts(
        debtCurrency: effectiveDebtCurr,
        sourceMinor: amount.storageMinor,
        fundingAssetId: fundingAssetId,
        explicitFundingAmount: fundingAmount,
        rates: rates,
        requireActiveFunding: true,
        bookId: bookId,
      );

      final spec = buildPrincipalRecordSpec(
        debtSubType: debt.subType,
        debtId: debtId,
        fundingAssetId: fundingAssetId,
        isRepayment: false,
      );
      final recId = _uuid.v4();
      final row = RecordsCompanion(
        recordId: Value(recId),
        type: Value(spec.type),
        subType: Value(spec.subType),
        moneyMinor: Value(resolved.recordMoneyMinor),
        remark: Value(trimmedRemark),
        recordTime: Value(principalRecordTimestamp(operateDate)),
        recordCatId: const Value(noRef),
        assetId: const Value(noRef),
        fromAssetId: Value(spec.fromAssetId),
        toAssetId: Value(spec.toAssetId),
        accountBookId: Value(bookId),
        excludeBudget: const Value(false),
        excludeExIn: const Value(false),
        extraInfo: Value(resolved.extraInfo),
        createDate: Value(_now()),
      );

      final facts = _factsOfCompanion(row);
      await _applyNet(netEffects(after: [facts]));
      await _touchAssets([facts]);
      await db.into(db.records).insert(row);

      await _recomputeAndSaveDebt(debtId);
      return recId;
    },
    (id) => id,
  );

  /// Records repayment (`type=7`) / collection (`type=8`) at `operateDate + 1ms`
  /// and/or interest (`type=10`) at `operateDate + 2ms` (R2).
  ///
  /// When `principal == 0 && interest > 0`, writes ONLY `type=10` and updates
  /// the funding account WITHOUT recomputing debt principal!
  ///
  /// Optional [discount] (in funding account currency) applies strictly to
  /// borrowing principal repayment (`debtBorrow` / `type=7`) when a funding
  /// account is selected and `principal > 0` (`0 <= discount <= fundingGross`).
  Future<String> recordRepayment({
    required String commandId,
    required int debtId,
    required Money principal,
    Money? interest,
    Money? discount,
    required int operateDate,
    required int bookId,
    int fundingAssetId = noRef,
    Money? fundingPrincipalAmount,
    Money? fundingInterestAmount,
    bool interestExcludeBudget = false,
    String remark = '',
  }) => _command(
    commandId,
    [
      'debt-repay-v1',
      debtId,
      principal.toJson(),
      interest?.toJson(),
      operateDate,
      bookId,
      fundingAssetId,
      fundingPrincipalAmount?.toJson(),
      fundingInterestAmount?.toJson(),
      interestExcludeBudget,
      remark,
      if (discount != null) discount.toJson(),
    ],
    () async {
      final debt = await _requireDebt(debtId);
      final effInterest =
          interest ?? Money.zero(normalizeCurrency(debt.currency) ?? 'CNY');
      _validateNonNegativeMoney(principal, '本金金额不能为负数');
      _validateNonNegativeMoney(effInterest, '利息金额不能为负数');
      if (discount != null) {
        _validateNonNegativeMoney(discount, '优惠金额不能为负数');
        if (!discount.isZero) {
          if (debt.subType != AssetType.debtBorrow || principal.isZero) {
            throw const Failure(FailureCode.validation, '仅归还借入债务本金支持填写还款优惠');
          }
          if (fundingAssetId == noRef) {
            throw const Failure(FailureCode.validation, '填写还款优惠时须选择扣款资金账户');
          }
        }
      }
      if (principal.isZero && effInterest.isZero) {
        throw const Failure(FailureCode.validation, '本金与利息不能同时为 0');
      }
      if (!principal.isZero && debt.status == AssetStatus.settled) {
        throw const Failure(FailureCode.validation, '该借贷已结清，请先重新开启后再记录本金收还');
      }
      await _requireBook(bookId);
      final trimmedRemark = _normalizeRemark(remark);

      final effectiveDebtCurr =
          normalizeCurrency(debt.currency) ?? baseCurrency;
      final rates = await _loadValidatedRates({effectiveDebtCurr});
      final now = _now();

      final companions = <RecordsCompanion>[];
      String? primaryId;

      if (!principal.isZero) {
        final resolvedPrincipal = await _resolveAmounts(
          debtCurrency: effectiveDebtCurr,
          sourceMinor: principal.storageMinor,
          fundingAssetId: fundingAssetId,
          explicitFundingAmount: fundingPrincipalAmount,
          discount: discount,
          allowDiscount: debt.subType == AssetType.debtBorrow,
          rates: rates,
          requireActiveFunding: true,
          bookId: bookId,
        );
        final pSpec = buildPrincipalRecordSpec(
          debtSubType: debt.subType,
          debtId: debtId,
          fundingAssetId: fundingAssetId,
          isRepayment: true,
        );
        final pId = _uuid.v4();
        primaryId = pId;
        companions.add(
          RecordsCompanion(
            recordId: Value(pId),
            type: Value(pSpec.type),
            subType: Value(pSpec.subType),
            moneyMinor: Value(resolvedPrincipal.recordMoneyMinor),
            discountMinor: Value(resolvedPrincipal.discountMinor),
            remark: Value(trimmedRemark),
            recordTime: Value(principalRecordTimestamp(operateDate)),
            recordCatId: const Value(noRef),
            assetId: const Value(noRef),
            fromAssetId: Value(pSpec.fromAssetId),
            toAssetId: Value(pSpec.toAssetId),
            accountBookId: Value(bookId),
            excludeBudget: const Value(false),
            excludeExIn: const Value(false),
            extraInfo: Value(resolvedPrincipal.extraInfo),
            createDate: Value(now),
          ),
        );
      }

      if (!effInterest.isZero) {
        final resolvedInterest = await _resolveAmounts(
          debtCurrency: effectiveDebtCurr,
          sourceMinor: effInterest.storageMinor,
          fundingAssetId: fundingAssetId,
          explicitFundingAmount: fundingInterestAmount,
          rates: rates,
          requireActiveFunding: true,
          bookId: bookId,
        );
        final iSpec = buildInterestRecordSpec(
          debtSubType: debt.subType,
          debtId: debtId,
          fundingAssetId: fundingAssetId,
          interestExcludeBudget: interestExcludeBudget,
        );
        final iId = _uuid.v4();
        primaryId ??= iId;
        companions.add(
          RecordsCompanion(
            recordId: Value(iId),
            type: Value(iSpec.type),
            subType: Value(iSpec.subType),
            moneyMinor: Value(resolvedInterest.recordMoneyMinor),
            remark: Value(trimmedRemark),
            recordTime: Value(interestRecordTimestamp(operateDate)),
            recordCatId: const Value(noRef),
            assetId: const Value(noRef),
            fromAssetId: Value(iSpec.fromAssetId),
            toAssetId: Value(iSpec.toAssetId),
            accountBookId: Value(bookId),
            excludeBudget: Value(iSpec.excludeBudget),
            excludeExIn: const Value(false),
            extraInfo: Value(resolvedInterest.extraInfo),
            createDate: Value(now),
          ),
        );
      }

      final afterFacts = companions.map(_factsOfCompanion).toList();
      await _applyNet(netEffects(after: afterFacts));
      await _touchAssets(afterFacts);
      for (final c in companions) {
        await db.into(db.records).insert(c);
      }

      // R2: Pure interest (principal == 0 && interest > 0) MUST NOT recompute principal!
      if (!principal.isZero) {
        await _recomputeAndSaveDebt(debtId);
      }
      return primaryId!;
    },
    (id) => id,
  );

  /// Updates an existing single debt record (`type` in `{5, 6, 7, 8, 10}`),
  /// reversing old funding delta and applying new funding delta via `netEffects`.
  Future<void> updateDebtRecord({
    required String commandId,
    required String recordId,
    required Money amount,
    Money? discount,
    int? operateDate,
    int? fundingAssetId,
    Money? fundingAmount,
    int? bookId,
    bool? interestExcludeBudget,
    String? remark,
  }) => _command(
    commandId,
    [
      'debt-update-record-v1',
      recordId,
      amount.toJson(),
      operateDate,
      fundingAssetId,
      fundingAmount?.toJson(),
      bookId,
      interestExcludeBudget,
      remark,
      if (discount != null) discount.toJson(),
    ],
    () async {
      _validatePositiveMoney(amount, '流水金额须大于 0');
      final old = await _requireDebtRecord(recordId);
      final debt = await _findAssociatedDebt(old);
      final nextBookId = bookId ?? old.accountBookId;
      await _requireBook(nextBookId);

      final oldFundingId = _extractFundingAssetId(old, debt.id);
      final nextFundingId = fundingAssetId ?? oldFundingId;
      final keptHistoricalFunding =
          nextFundingId == oldFundingId && nextBookId == old.accountBookId;
      final effectiveDebtCurr =
          normalizeCurrency(debt.currency) ?? baseCurrency;
      final isBorrowRepay =
          debt.subType == AssetType.debtBorrow && old.type == RecordType.repay;
      if (discount != null) {
        _validateNonNegativeMoney(discount, '优惠金额不能为负数');
        if (!discount.isZero) {
          if (!isBorrowRepay) {
            throw const Failure(FailureCode.validation, '仅归还借入债务本金支持填写还款优惠');
          }
          if (nextFundingId == noRef) {
            throw const Failure(FailureCode.validation, '填写还款优惠时须选择扣款资金账户');
          }
        }
      }
      final oldExtra = RecordExtra.parse(old.extraInfo);
      final oldSnap = oldExtra.currency;
      final oldSourceMinor =
          (oldSnap != null &&
              oldSnap.isValid &&
              normalizeCurrency(oldSnap.sourceCode) == effectiveDebtCurr)
          ? oldSnap.sourceGross
          : old.moneyMinor;
      if (old.type != RecordType.debtInterest &&
          amount.storageMinor != oldSourceMinor &&
          debt.status != AssetStatus.active) {
        final existingInfo = LoanInfo.parse(debt.loanInfo);
        final lockedStatus =
            debt.status == AssetStatus.settled ||
            (debt.status == AssetStatus.hidden && existingInfo.manualSettled);
        if (lockedStatus &&
            existingInfo.isDeposit &&
            existingInfo.hasAnyDeduction) {
          throw const Failure(
            FailureCode.validation,
            '该押金已存在转支出或扣损结清记录，请先重新开启或撤回转支出账单后再修改本金金额',
          );
        }
      }
      final oldDiscMinor =
          (old.discountMinor != null && old.discountMinor! > BigInt.zero)
          ? old.discountMinor!
          : ((oldSnap?.assetDiscount != null &&
                    oldSnap!.assetDiscount! > BigInt.zero)
                ? oldSnap.assetDiscount!
                : BigInt.zero);
      final nextDiscMinor = discount?.storageMinor ?? BigInt.zero;
      final unchangedMonetary =
          fundingAmount == null &&
          nextFundingId == oldFundingId &&
          amount.storageMinor == oldSourceMinor &&
          nextDiscMinor == oldDiscMinor;

      final ({
        BigInt recordMoneyMinor,
        BigInt? discountMinor,
        CurrencySnapshot? currencySnapshot,
        String? extraInfo,
      })
      resolved;
      if (unchangedMonetary) {
        if (!keptHistoricalFunding && nextFundingId != noRef) {
          await _requireFundingAccount(
            nextFundingId,
            requireActive: nextFundingId != oldFundingId,
            bookId: nextBookId,
          );
        }
        resolved = (
          recordMoneyMinor: old.moneyMinor,
          discountMinor: old.discountMinor,
          currencySnapshot: oldSnap,
          extraInfo: old.extraInfo,
        );
      } else {
        final rates = await _loadValidatedRates({effectiveDebtCurr});
        resolved = await _resolveAmounts(
          debtCurrency: effectiveDebtCurr,
          sourceMinor: amount.storageMinor,
          fundingAssetId: nextFundingId,
          explicitFundingAmount: fundingAmount,
          discount: discount,
          allowDiscount: isBorrowRepay,
          rates: rates,
          requireActiveFunding: !keptHistoricalFunding,
          bookId: keptHistoricalFunding ? null : nextBookId,
        );
      }

      final int nextFrom;
      final int nextTo;
      final bool nextExcludeBudget;
      if (old.type == RecordType.debtInterest) {
        final spec = buildInterestRecordSpec(
          debtSubType: debt.subType,
          debtId: debt.id,
          fundingAssetId: nextFundingId,
          interestExcludeBudget: interestExcludeBudget ?? old.excludeBudget,
        );
        nextFrom = spec.fromAssetId;
        nextTo = spec.toAssetId;
        nextExcludeBudget = spec.excludeBudget;
      } else {
        final isRepay =
            old.type == RecordType.repay || old.type == RecordType.collect;
        final spec = buildPrincipalRecordSpec(
          debtSubType: debt.subType,
          debtId: debt.id,
          fundingAssetId: nextFundingId,
          isRepayment: isRepay,
        );
        nextFrom = spec.fromAssetId;
        nextTo = spec.toAssetId;
        nextExcludeBudget = old.excludeBudget;
      }

      final int nextRecordTime;
      if (operateDate == null) {
        nextRecordTime = old.recordTime;
      } else if (old.type == RecordType.debtInterest) {
        nextRecordTime = interestRecordTimestamp(operateDate);
      } else {
        nextRecordTime = principalRecordTimestamp(operateDate);
      }

      final nextRemark = remark == null ? old.remark : _normalizeRemark(remark);
      final nextExtra = RecordExtra.parse(old.extraInfo)
        ..currency = resolved.currencySnapshot;

      final updated = RecordsCompanion(
        recordId: Value(old.recordId),
        type: Value(old.type),
        subType: Value(old.subType),
        moneyMinor: Value(resolved.recordMoneyMinor),
        discountMinor: Value(resolved.discountMinor),
        remark: Value(nextRemark),
        recordTime: Value(nextRecordTime),
        recordCatId: Value(old.recordCatId),
        assetId: Value(old.assetId),
        fromAssetId: Value(nextFrom),
        toAssetId: Value(nextTo),
        accountBookId: Value(nextBookId),
        excludeBudget: Value(nextExcludeBudget),
        excludeExIn: Value(old.excludeExIn),
        extraInfo: Value(nextExtra.encode()),
        relInfo: Value(old.relInfo),
        createDate: Value(old.createDate ?? _now()),
      );

      int? syncedStartDate;
      int? syncedEndDate;
      final increaseType = debt.subType == AssetType.debtBorrow
          ? RecordType.borrowIn
          : RecordType.lendOut;
      if (operateDate != null && old.type == increaseType) {
        final currentInfo = LoanInfo.parse(debt.loanInfo);
        final incRecords = await _loadLiveIncreaseRecords(debt);
        final initialRec = _findInitialPrincipalRecord(
          debt,
          currentInfo,
          incRecords,
          startDateChanged: true,
        );
        if (initialRec != null && initialRec.recordId == old.recordId) {
          if (currentInfo.endDate == noRef ||
              operateDate <= currentInfo.endDate) {
            syncedStartDate = operateDate;
          } else {
            final opDt = DateTime.fromMillisecondsSinceEpoch(operateDate);
            final endDt = DateTime.fromMillisecondsSinceEpoch(
              currentInfo.endDate,
            );
            final sameDay =
                opDt.year == endDt.year &&
                opDt.month == endDt.month &&
                opDt.day == endDt.day;
            if (sameDay) {
              syncedStartDate = operateDate;
              syncedEndDate = operateDate;
            } else {
              _validateDates(
                operateDate,
                currentInfo.endDate,
                isDeposit: currentInfo.isDeposit,
              );
            }
          }
        }
      }

      await _applyNet(
        netEffects(before: [factsOf(old)], after: [_factsOfCompanion(updated)]),
      );
      await db.into(db.records).insertOnConflictUpdate(updated);

      if (syncedStartDate != null) {
        final currentInfo = LoanInfo.parse(debt.loanInfo);
        final syncedInfo = currentInfo.copyWith(
          schemaVersion: 2,
          startDate: syncedStartDate,
          endDate: syncedEndDate ?? currentInfo.endDate,
        );
        await (db.update(db.assets)..where((t) => t.id.equals(debt.id))).write(
          AssetsCompanion(loanInfo: Value(syncedInfo.encode())),
        );
      }

      if (old.type != RecordType.debtInterest) {
        await _recomputeAndSaveDebt(debt.id, rejectDepositOverSettled: true);
      }
      return old.recordId;
    },
    (_) {},
  );

  /// Deletes a single debt record (`{5, 6, 7, 8, 10}`), reversing its funding
  /// account effect via `netEffects(before: ...)` (`docs/modules/debt.md` R5) and
  /// recomputing debt principal when a principal record was deleted.
  Future<void> deleteDebtRecord({
    required String commandId,
    required String recordId,
  }) => _command(commandId, ['debt-delete-record-v1', recordId], () async {
    final old = await _requireDebtRecord(recordId);
    final debt = await _findAssociatedDebtOrNull(old);
    if (debt != null &&
        old.type != RecordType.debtInterest &&
        debt.status != AssetStatus.active) {
      final existingInfo = LoanInfo.parse(debt.loanInfo);
      final lockedStatus =
          debt.status == AssetStatus.settled ||
          (debt.status == AssetStatus.hidden && existingInfo.manualSettled);
      if (lockedStatus &&
          existingInfo.isDeposit &&
          existingInfo.hasAnyDeduction) {
        throw const Failure(
          FailureCode.validation,
          '该押金已存在转支出或扣损结清记录，请先重新开启或撤回转支出账单后再删除本金流水',
        );
      }
    }

    await _applyNet(netEffects(before: [factsOf(old)]));
    await (db.delete(
      db.tagRecords,
    )..where((t) => t.recordId.equals(recordId))).go();
    await (db.delete(
      db.records,
    )..where((t) => t.recordId.equals(recordId))).go();

    if (debt != null && old.type != RecordType.debtInterest) {
      await _recomputeAndSaveDebt(debt.id, rejectDepositOverSettled: true);
    }
    return recordId;
  }, (_) {});

  /// Manually marks a debt project as settled (`status = 2, balanceMinor = 0,
  /// loan_info.s = true`) without creating a synthetic record (`docs/modules/debt.md` R3).
  Future<void> settleDebt({required String commandId, required int debtId}) =>
      _command(commandId, ['debt-manual-settle-v1', debtId], () async {
        final debt = await _requireDebt(debtId);
        final info = LoanInfo.parse(debt.loanInfo);
        final snapshot = debt.balanceMinor > BigInt.zero
            ? debt.balanceMinor
            : (info.settledSnapshotMinor ?? BigInt.zero);
        final updatedInfo = info.copyWith(
          schemaVersion: 2,
          manualSettled: true,
          settledSnapshotMinor: snapshot,
          settledCurrencyCode: normalizeCurrency(debt.currency) ?? baseCurrency,
          settledAtMs: _now(),
        );

        await (db.update(db.assets)..where((t) => t.id.equals(debtId))).write(
          AssetsCompanion(
            status: const Value(AssetStatus.settled),
            balanceMinor: Value(BigInt.zero),
            loanInfo: Value(updatedInfo.encode()),
          ),
        );
        return '$debtId';
      }, (_) {});

  /// Records a deposit refund (full or partial) or settles a deposit by
  /// converting any unreturned difference (`remaining - refund`) into a formal
  /// categorized expense record (`type = 0, asset_id = noRef`) in one atomic
  /// transaction without twice-deducting the funding account.
  Future<String> settleDeposit({
    required String commandId,
    required int debtId,
    required Money refundPrincipal,
    required int operateDate,
    required int bookId,
    int fundingAssetId = noRef,
    Money? fundingRefundAmount,
    bool recordDiffAsExpense = false,
    int expenseCategoryId = noRef,
    bool expenseExcludeBudget = false,
    String remark = '',
  }) => _command(
    commandId,
    [
      'deposit-settle-v1',
      debtId,
      refundPrincipal.toJson(),
      operateDate,
      bookId,
      fundingAssetId,
      fundingRefundAmount?.toJson(),
      recordDiffAsExpense,
      expenseCategoryId,
      expenseExcludeBudget,
      remark,
    ],
    () async {
      final debt = await _requireDebt(debtId);
      final currentInfo = LoanInfo.parse(debt.loanInfo);
      if (debt.subType != AssetType.debtLend || !currentInfo.isDeposit) {
        throw const Failure(FailureCode.validation, '该项目不是押金项目');
      }
      if (debt.status != AssetStatus.active) {
        throw const Failure(FailureCode.validation, '该押金已结清，请先重新开启后再结算');
      }
      _validateNonNegativeMoney(refundPrincipal, '退回金额不能为负数');
      await _requireBook(bookId);
      final trimmedRemark = _normalizeRemark(remark);

      final effectiveDebtCurr =
          normalizeCurrency(debt.currency) ?? baseCurrency;
      final rates = await _loadValidatedRates({effectiveDebtCurr});
      final now = _now();

      final preEntries = await _loadLivePrincipalEntries(debtId);
      final preRecomputed = recomputeDebtPrincipal(
        debtSubType: debt.subType,
        currentStatus: debt.status,
        currentLoanInfo: currentInfo,
        records: preEntries,
        debtCurrency: effectiveDebtCurr,
        rates: rates,
        allowReopen: false,
        nowMs: now,
      );
      final remainingMinor = preRecomputed.remainingPrincipalMinor;
      if (remainingMinor <= BigInt.zero) {
        throw const Failure(FailureCode.validation, '当前待退押金为 0，无需重复结算');
      }
      final refundMinor = refundPrincipal.storageMinor;
      if (refundMinor > remainingMinor) {
        throw const Failure(FailureCode.validation, '退回金额不能超过当前待退押金');
      }

      // Full refund OR partial refund without converting difference to expense.
      if (refundMinor == remainingMinor || !recordDiffAsExpense) {
        if (refundMinor <= BigInt.zero) {
          throw const Failure(
            FailureCode.validation,
            '退回金额为 0 时，请开启未退差额记为支出后再结清',
          );
        }
        final resolvedRefund = await _resolveAmounts(
          debtCurrency: effectiveDebtCurr,
          sourceMinor: refundMinor,
          fundingAssetId: fundingAssetId,
          explicitFundingAmount: fundingRefundAmount,
          rates: rates,
          requireActiveFunding: true,
          bookId: bookId,
        );
        final pSpec = buildPrincipalRecordSpec(
          debtSubType: AssetType.debtLend,
          debtId: debtId,
          fundingAssetId: fundingAssetId,
          isRepayment: true,
        );
        final refundRecId = _uuid.v4();
        final refundRow = RecordsCompanion(
          recordId: Value(refundRecId),
          type: Value(pSpec.type),
          subType: Value(pSpec.subType),
          moneyMinor: Value(resolvedRefund.recordMoneyMinor),
          remark: Value(trimmedRemark),
          recordTime: Value(principalRecordTimestamp(operateDate)),
          recordCatId: const Value(noRef),
          assetId: const Value(noRef),
          fromAssetId: Value(pSpec.fromAssetId),
          toAssetId: Value(pSpec.toAssetId),
          accountBookId: Value(bookId),
          excludeBudget: const Value(false),
          excludeExIn: const Value(false),
          extraInfo: Value(resolvedRefund.extraInfo),
          createDate: Value(now),
        );
        final facts = _factsOfCompanion(refundRow);
        await _applyNet(netEffects(after: [facts]));
        await _touchAssets([facts]);
        await db.into(db.records).insert(refundRow);

        await _recomputeAndSaveDebt(debtId);
        return refundRecId;
      }

      // Deducted-deposit-to-expense (`refundMinor < remainingMinor && recordDiffAsExpense`).
      final diffMinor = remainingMinor - refundMinor;
      if (expenseCategoryId == noRef || expenseCategoryId < 0) {
        throw const Failure(FailureCode.validation, '请选择扣损支出分类');
      }
      final cat = await (db.select(
        db.recordCategories,
      )..where((t) => t.id.equals(expenseCategoryId))).getSingleOrNull();
      if (cat == null ||
          cat.type != RecordType.expense ||
          cat.accountBookId != bookId ||
          cat.isHide) {
        throw const Failure(FailureCode.validation, '请选择当前账本下的有效支出分类');
      }

      final BigInt deductionMoneyMinor;
      final String? deductionExtraInfo;
      if (effectiveDebtCurr == baseCurrency) {
        deductionMoneyMinor = diffMinor;
        deductionExtraInfo = null;
      } else {
        final baseDiffMinor = rates.convertStrict(
          diffMinor,
          effectiveDebtCurr,
          baseCurrency,
        );
        final snap = billSnapshot(
          source: effectiveDebtCurr,
          sourceMinor: diffMinor,
          account: baseCurrency,
          assetMinor: baseDiffMinor,
          rates: rates,
          strict: true,
        );
        final extra = RecordExtra()..currency = snap;
        deductionMoneyMinor = baseDiffMinor;
        deductionExtraInfo = extra.encode();
      }

      if (refundMinor > BigInt.zero) {
        final resolvedRefund = await _resolveAmounts(
          debtCurrency: effectiveDebtCurr,
          sourceMinor: refundMinor,
          fundingAssetId: fundingAssetId,
          explicitFundingAmount: fundingRefundAmount,
          rates: rates,
          requireActiveFunding: true,
          bookId: bookId,
        );
        final pSpec = buildPrincipalRecordSpec(
          debtSubType: AssetType.debtLend,
          debtId: debtId,
          fundingAssetId: fundingAssetId,
          isRepayment: true,
        );
        final refundRecId = _uuid.v4();
        final refundRow = RecordsCompanion(
          recordId: Value(refundRecId),
          type: Value(pSpec.type),
          subType: Value(pSpec.subType),
          moneyMinor: Value(resolvedRefund.recordMoneyMinor),
          remark: Value(trimmedRemark),
          recordTime: Value(principalRecordTimestamp(operateDate)),
          recordCatId: const Value(noRef),
          assetId: const Value(noRef),
          fromAssetId: Value(pSpec.fromAssetId),
          toAssetId: Value(pSpec.toAssetId),
          accountBookId: Value(bookId),
          excludeBudget: const Value(false),
          excludeExIn: const Value(false),
          extraInfo: Value(resolvedRefund.extraInfo),
          createDate: Value(now),
        );
        final refundFacts = _factsOfCompanion(refundRow);
        await _applyNet(netEffects(after: [refundFacts]));
        await _touchAssets([refundFacts]);
        await db.into(db.records).insert(refundRow);
      }

      final rDedId = _uuid.v4();
      final deductionRemark = trimmedRemark.isEmpty
          ? '${debt.name}押金扣损'
          : trimmedRemark;
      final dedRow = RecordsCompanion(
        recordId: Value(rDedId),
        type: const Value(RecordType.expense),
        subType: const Value(RecordDirection.none),
        moneyMinor: Value(deductionMoneyMinor),
        remark: Value(deductionRemark),
        recordTime: Value(depositDeductionRecordTimestamp(operateDate)),
        recordCatId: Value(expenseCategoryId),
        assetId: const Value(noRef),
        fromAssetId: const Value(noRef),
        toAssetId: const Value(noRef),
        accountBookId: Value(bookId),
        excludeBudget: Value(expenseExcludeBudget),
        excludeExIn: const Value(false),
        extraInfo: Value(deductionExtraInfo),
        createDate: Value(now),
      );
      await db.into(db.records).insert(dedRow);

      final postEntries = await _loadLivePrincipalEntries(debtId);
      final postRecomputed = recomputeDebtPrincipal(
        debtSubType: debt.subType,
        currentStatus: AssetStatus.active,
        currentLoanInfo: currentInfo,
        records: postEntries,
        debtCurrency: effectiveDebtCurr,
        rates: rates,
        allowReopen: false,
        nowMs: now,
      );
      final settledLoanInfo = postRecomputed.loanInfo.copyWith(
        schemaVersion: 2,
        isDeposit: true,
        manualSettled: true,
        settledSnapshotMinor: diffMinor,
        settledCurrencyCode: effectiveDebtCurr,
        settledAtMs: now,
        deductionRecordId: rDedId,
        deductionMinor: diffMinor,
      );
      await (db.update(db.assets)..where((t) => t.id.equals(debtId))).write(
        AssetsCompanion(
          status: const Value(AssetStatus.settled),
          balanceMinor: Value(BigInt.zero),
          loanInfo: Value(settledLoanInfo.encode()),
        ),
      );
      return rDedId;
    },
    (id) => id,
  );

  /// Converts all or part of an active deposit's remaining principal into a
  /// formal categorized expense record (`type = 0, asset_id = noRef`) without
  /// twice-deducting any funding account (`docs/modules/debt.md` R6).
  ///
  /// Appends `{rid, m, t}` to `loan_info.ded_list` and recomputes remaining
  /// deposit principal: keeps `status = active` when partial (`amount < remaining`)
  /// and automatically settles (`status = settled, balance_minor = 0`) when
  /// full (`amount == remaining`).
  Future<String> convertDepositToExpense({
    required String commandId,
    required int debtId,
    required Money amount,
    required int operateDate,
    required int bookId,
    required int expenseCategoryId,
    List<String> tagIds = const [],
    bool excludeBudget = false,
    bool excludeExIn = false,
    String remark = '',
  }) => _command(
    commandId,
    [
      'deposit-convert-expense-v1',
      debtId,
      amount.toJson(),
      operateDate,
      bookId,
      expenseCategoryId,
      [...tagIds]..sort(),
      excludeBudget,
      excludeExIn,
      remark,
    ],
    () async {
      final debt = await _requireDebt(debtId);
      final currentInfo = LoanInfo.parse(debt.loanInfo);
      if (debt.subType != AssetType.debtLend || !currentInfo.isDeposit) {
        throw const Failure(FailureCode.validation, '该项目不是押金项目');
      }
      if (debt.status != AssetStatus.active) {
        throw const Failure(FailureCode.validation, '该押金已结清，请先重新开启后再转为支出');
      }
      _validatePositiveMoney(amount, '转支出金额须大于 0');
      await _requireBook(bookId);
      final trimmedRemark = _normalizeRemark(remark);

      if (expenseCategoryId == noRef || expenseCategoryId < 0) {
        throw const Failure(FailureCode.validation, '请选择支出分类');
      }
      final cat = await (db.select(
        db.recordCategories,
      )..where((t) => t.id.equals(expenseCategoryId))).getSingleOrNull();
      if (cat == null ||
          cat.type != RecordType.expense ||
          cat.accountBookId != bookId ||
          cat.isHide) {
        throw const Failure(FailureCode.validation, '请选择当前账本下的有效支出分类');
      }

      final normalizedTags = <String>{
        for (final rawTag in tagIds)
          if (rawTag.trim().isNotEmpty) rawTag.trim(),
      }.toList()..sort();
      if (normalizedTags.isNotEmpty) {
        final foundTags = await (db.select(
          db.tags,
        )..where((t) => t.tagId.isIn(normalizedTags))).get();
        if (foundTags.length != normalizedTags.length) {
          throw const Failure(FailureCode.validation, '所选标签不存在或已删除');
        }
        if (foundTags.any((t) => t.parent == 1)) {
          throw const Failure(FailureCode.validation, '不能直接选择标签组');
        }
      }

      final effectiveDebtCurr =
          normalizeCurrency(debt.currency) ?? baseCurrency;
      final rates = await _loadValidatedRates({effectiveDebtCurr});
      final now = _now();

      final preEntries = await _loadLivePrincipalEntries(debtId);
      final preRecomputed = recomputeDebtPrincipal(
        debtSubType: debt.subType,
        currentStatus: debt.status,
        currentLoanInfo: currentInfo,
        records: preEntries,
        debtCurrency: effectiveDebtCurr,
        rates: rates,
        allowReopen: false,
        nowMs: now,
      );
      final remainingMinor = preRecomputed.remainingPrincipalMinor;
      if (remainingMinor <= BigInt.zero) {
        throw const Failure(FailureCode.validation, '当前待退押金为 0，无需重复转为支出');
      }
      final convertMinor = amount.storageMinor;
      if (convertMinor > remainingMinor) {
        throw const Failure(FailureCode.validation, '转支出金额不能超过当前待退押金');
      }

      final BigInt expenseMoneyMinor;
      final String? expenseExtraInfo;
      if (effectiveDebtCurr == baseCurrency) {
        expenseMoneyMinor = convertMinor;
        expenseExtraInfo = null;
      } else {
        final baseConvMinor = rates.convertStrict(
          convertMinor,
          effectiveDebtCurr,
          baseCurrency,
        );
        final snap = billSnapshot(
          source: effectiveDebtCurr,
          sourceMinor: convertMinor,
          account: baseCurrency,
          assetMinor: baseConvMinor,
          rates: rates,
          strict: true,
        );
        final extra = RecordExtra()..currency = snap;
        expenseMoneyMinor = baseConvMinor;
        expenseExtraInfo = extra.encode();
      }

      final rExpId = _uuid.v4();
      final effectiveRemark = trimmedRemark.isEmpty
          ? '${debt.name}转为支出'
          : trimmedRemark;
      final expRow = RecordsCompanion(
        recordId: Value(rExpId),
        type: const Value(RecordType.expense),
        subType: const Value(RecordDirection.none),
        moneyMinor: Value(expenseMoneyMinor),
        remark: Value(effectiveRemark),
        recordTime: Value(depositDeductionRecordTimestamp(operateDate)),
        recordCatId: Value(expenseCategoryId),
        assetId: const Value(noRef),
        fromAssetId: const Value(noRef),
        toAssetId: const Value(noRef),
        accountBookId: Value(bookId),
        excludeBudget: Value(excludeBudget),
        excludeExIn: Value(excludeExIn),
        extraInfo: Value(expenseExtraInfo),
        createDate: Value(now),
      );
      await db.into(db.records).insert(expRow);
      for (final tid in normalizedTags) {
        await db
            .into(db.tagRecords)
            .insert(TagRecordsCompanion.insert(tagId: tid, recordId: rExpId));
      }

      final updatedInfo = currentInfo.copyWith(
        schemaVersion: 2,
        isDeposit: true,
        expenseEntries: [
          ...currentInfo.expenseEntries,
          DepositExpenseEntry(
            recordId: rExpId,
            amountMinor: convertMinor,
            timeMs: operateDate,
          ),
        ],
      );
      await (db.update(db.assets)..where((t) => t.id.equals(debtId))).write(
        AssetsCompanion(loanInfo: Value(updatedInfo.encode())),
      );
      await _recomputeAndSaveDebt(debtId);
      return rExpId;
    },
    (id) => id,
  );

  /// Explicitly reopens a settled debt or deposit (`allowReopen: true`),
  /// symmetrically removing any surviving final settlement deduction record
  /// (`ded_rid`)—or `ded_list` conversion records when the deposit was
  /// auto-settled solely by full expense conversion—and restoring its remaining
  /// principal from live records.
  Future<void> reopenDebt({required String commandId, required int debtId}) =>
      _command(commandId, ['debt-reopen-v1', debtId], () async {
        final debt = await _requireDebt(debtId);
        LoanInfo? info;
        try {
          info = LoanInfo.parse(debt.loanInfo);
        } on Failure {
          info = null;
        }
        if (info != null &&
            info.isDeposit &&
            !info.manualSettled &&
            info.deductionRecordId == null &&
            info.expenseEntries.isNotEmpty) {
          await _deleteDepositDeductionRecordsByIds(info.allDeductionRecordIds);
          final cleared = info.copyWith(clearExpenseEntries: true);
          await (db.update(db.assets)..where((t) => t.id.equals(debtId))).write(
            AssetsCompanion(loanInfo: Value(cleared.encode())),
          );
        } else {
          await _deleteFinalDepositDeductionRecordIfLive(debt.loanInfo);
        }
        await _recomputeAndSaveDebt(debtId, allowReopen: true);
        return '$debtId';
      }, (_) {});

  /// Recalibrates debt balance from live `{5, 6, 7, 8}` records while strictly
  /// preserving manual-settlement lock (`docs/modules/debt.md` R3).
  Future<void> recalibrateDebt({
    required String commandId,
    required int debtId,
  }) => _command(commandId, ['debt-recalibrate-v1', debtId], () async {
    await _requireDebt(debtId);
    await _recomputeAndSaveDebt(debtId, allowReopen: false);
    return '$debtId';
  }, (_) {});

  /// Deletes an entire debt project and all its associated records (including
  /// any surviving deposit deduction / expense conversion records), reversing
  /// funding account balances strictly via `netEffects(before: ...)`
  /// (R5 / `docs/modules/debt.md` R5, R6).
  Future<void> deleteDebt({required String commandId, required int debtId}) =>
      _command(commandId, ['debt-delete-project-v1', debtId], () async {
        final debt = await _requireDebt(debtId);
        await _deleteAllDepositDeductionRecordsIfLive(debt.loanInfo);
        final rows = await db
            .customSelect(
              'SELECT * FROM record '
              'WHERE asset_id = ?1 OR from_asset_id = ?1 OR to_asset_id = ?1',
              variables: [Variable.withInt(debtId)],
            )
            .get();
        final records = [for (final r in rows) db.records.map(r.data)];

        await _applyNet(
          netEffects(before: records.map(factsOf)),
          skipDebtId: debtId,
        );

        for (final r in records) {
          await (db.delete(
            db.tagRecords,
          )..where((t) => t.recordId.equals(r.recordId))).go();
          await (db.delete(
            db.records,
          )..where((t) => t.recordId.equals(r.recordId))).go();
        }
        await (db.delete(
          db.assetBooks,
        )..where((t) => t.assetId.equals(debtId))).go();
        await (db.delete(db.assets)..where((t) => t.id.equals(debtId))).go();
        await removeDeletedAssetFromDisplayPrefs(db, debtId);
        return '$debtId';
      }, (_) {});

  // ---- Internal helpers ----

  Future<List<LedgerRecord>> _loadLiveIncreaseRecords(Asset debt) async {
    final increaseType = debt.subType == AssetType.debtBorrow
        ? RecordType.borrowIn
        : RecordType.lendOut;
    final rows = await db
        .customSelect(
          'SELECT * FROM record '
          'WHERE type = ?1 AND (from_asset_id = ?2 OR to_asset_id = ?2) '
          'ORDER BY record_time ASC, create_date ASC, record_id ASC',
          variables: [
            Variable.withInt(increaseType),
            Variable.withInt(debt.id),
          ],
        )
        .get();
    return [for (final row in rows) db.records.map(row.data)];
  }

  LedgerRecord? _findInitialPrincipalRecord(
    Asset debt,
    LoanInfo info,
    List<LedgerRecord> incRecords, {
    required bool startDateChanged,
  }) {
    if (incRecords.isEmpty) return null;
    final byCreateDate = incRecords
        .where((r) => r.createDate != null && r.createDate == debt.createDate)
        .firstOrNull;
    if (byCreateDate != null) return byCreateDate;
    if (info.startDate > 0) {
      final expectedTs = principalRecordTimestamp(info.startDate);
      final byTimestamp = incRecords
          .where((r) => r.recordTime == expectedTs)
          .firstOrNull;
      if (byTimestamp != null) return byTimestamp;
    }
    if (startDateChanged && incRecords.length == 1) {
      return incRecords.single;
    }
    return null;
  }

  Future<List<DebtRecordEntry>> _loadLivePrincipalEntries(int debtId) async {
    final rows = await db
        .customSelect(
          'SELECT * FROM record '
          'WHERE (from_asset_id = ?1 OR to_asset_id = ?1) '
          'AND type IN (5, 6, 7, 8) '
          'ORDER BY record_time ASC, create_date ASC, record_id ASC',
          variables: [Variable.withInt(debtId)],
        )
        .get();
    return [
      for (final row in rows) _toDebtRecordEntry(db.records.map(row.data)),
    ];
  }

  Future<void> _deleteFinalDepositDeductionRecordIfLive(
    String? rawLoanInfo,
  ) async {
    if (rawLoanInfo == null || rawLoanInfo.trim().isEmpty) return;
    final LoanInfo info;
    try {
      info = LoanInfo.parse(rawLoanInfo);
    } on Failure {
      return;
    }
    final dedRid = info.deductionRecordId;
    if (dedRid == null || dedRid.isEmpty) return;
    await _deleteDepositDeductionRecordsByIds({dedRid});
  }

  Future<void> _deleteAllDepositDeductionRecordsIfLive(
    String? rawLoanInfo,
  ) async {
    if (rawLoanInfo == null || rawLoanInfo.trim().isEmpty) return;
    final LoanInfo info;
    try {
      info = LoanInfo.parse(rawLoanInfo);
    } on Failure {
      return;
    }
    await _deleteDepositDeductionRecordsByIds(info.allDeductionRecordIds);
  }

  Future<void> _deleteDepositDeductionRecordsByIds(
    Set<String> targetRecordIds,
  ) async {
    for (final dedRid in targetRecordIds) {
      if (dedRid.isEmpty) continue;
      final rec = await (db.select(
        db.records,
      )..where((t) => t.recordId.equals(dedRid))).getSingleOrNull();
      if (rec == null) continue;
      if ((rec.type != RecordType.expense &&
              rec.type != RecordType.reimbursable) ||
          rec.assetId != noRef ||
          rec.fromAssetId != noRef) {
        continue;
      }

      final rel = RecordRelations.parse(rec.relInfo);
      final linkedChildIds = <String>{
        for (final c in rel.refunds?.children ?? const <LinkedBill>[])
          if (c.billId.trim().isNotEmpty) c.billId.trim(),
        for (final c in rel.reimbursements?.children ?? const <LinkedBill>[])
          if (c.billId.trim().isNotEmpty) c.billId.trim(),
      };
      if (linkedChildIds.isNotEmpty) {
        final childRows = await (db.select(
          db.records,
        )..where((t) => t.recordId.isIn(linkedChildIds))).get();
        if (childRows.isNotEmpty) {
          await _applyNet(netEffects(before: childRows.map(factsOf)));
          for (final child in childRows) {
            await (db.delete(
              db.tagRecords,
            )..where((t) => t.recordId.equals(child.recordId))).go();
            await (db.delete(
              db.records,
            )..where((t) => t.recordId.equals(child.recordId))).go();
          }
        }
      }

      await (db.delete(
        db.tagRecords,
      )..where((t) => t.recordId.equals(dedRid))).go();
      await (db.delete(
        db.records,
      )..where((t) => t.recordId.equals(dedRid))).go();
    }
  }

  Future<void> _recomputeAndSaveDebt(
    int debtId, {
    bool allowReopen = false,
    bool rejectDepositOverSettled = false,
  }) async {
    final debt = await _requireDebt(debtId);
    final entries = await _loadLivePrincipalEntries(debtId);
    final currencies = await db.select(db.currencies).get();
    final rates = RateTable.usable([
      for (final c in currencies) (code: c.code, rateToAnchor: c.rateToAnchor),
    ]);

    final currentInfo = LoanInfo.parse(debt.loanInfo);
    final result = recomputeDebtPrincipal(
      debtSubType: debt.subType,
      currentStatus: debt.status,
      currentLoanInfo: currentInfo,
      records: entries,
      debtCurrency: debt.currency,
      rates: rates,
      allowReopen: allowReopen,
      nowMs: _now(),
    );
    if (rejectDepositOverSettled &&
        currentInfo.isDeposit &&
        currentInfo.expenseEntries.isNotEmpty &&
        result.isOverSettled) {
      throw const Failure(
        FailureCode.validation,
        '调整后累计押金不能低于已退回与已转支出之和，请先删除关联转支出账单',
      );
    }

    await (db.update(db.assets)..where((t) => t.id.equals(debtId))).write(
      AssetsCompanion(
        balanceMinor: Value(result.balanceMinor),
        status: Value(result.status),
        loanInfo: Value(result.loanInfo.encode()),
      ),
    );
  }

  DebtRecordEntry _toDebtRecordEntry(LedgerRecord r) => DebtRecordEntry(
    recordId: r.recordId,
    type: r.type,
    subType: r.subType,
    moneyMinor: r.moneyMinor,
    recordTime: r.recordTime,
    currency: RecordExtra.parse(r.extraInfo).currency,
  );

  Future<
    ({
      BigInt recordMoneyMinor,
      BigInt? discountMinor,
      CurrencySnapshot? currencySnapshot,
      String? extraInfo,
    })
  >
  _resolveAmounts({
    required String debtCurrency,
    required BigInt sourceMinor,
    required int fundingAssetId,
    required Money? explicitFundingAmount,
    Money? discount,
    bool allowDiscount = false,
    required RateTable rates,
    bool requireActiveFunding = false,
    int? bookId,
  }) async {
    final BigInt discMinor;
    if (discount != null) {
      _validateNonNegativeMoney(discount, '优惠金额不能为负数');
      discMinor = discount.storageMinor;
    } else {
      discMinor = BigInt.zero;
    }
    if (discMinor > BigInt.zero) {
      if (!allowDiscount) {
        throw const Failure(FailureCode.validation, '仅归还借入债务本金支持填写还款优惠');
      }
      if (fundingAssetId == noRef) {
        throw const Failure(FailureCode.validation, '填写还款优惠时须选择扣款资金账户');
      }
    }

    final sc = normalizeCurrency(debtCurrency) ?? baseCurrency;
    if (fundingAssetId == noRef) {
      if (sc == baseCurrency) {
        return (
          recordMoneyMinor: sourceMinor,
          discountMinor: null,
          currencySnapshot: null,
          extraInfo: null,
        );
      }
      final baseMinor = rates.convertStrict(sourceMinor, sc, baseCurrency);
      final snap = CurrencySnapshot(
        sourceCode: sc,
        sourceGross: sourceMinor,
        assetCode: sc,
        assetNet: sourceMinor,
        baseCode: baseCurrency,
        baseAmount: baseMinor,
      );
      final extra = RecordExtra()..currency = snap;
      return (
        recordMoneyMinor: sourceMinor,
        discountMinor: null,
        currencySnapshot: snap,
        extraInfo: extra.encode(),
      );
    }

    final funding = await _requireFundingAccount(
      fundingAssetId,
      requireActive: requireActiveFunding,
      bookId: bookId,
    );
    final ac = normalizeCurrency(funding.currency) ?? baseCurrency;
    await _loadValidatedRates({sc, ac});

    final BigInt fundingGross;
    if (explicitFundingAmount != null) {
      _validatePositiveMoney(explicitFundingAmount, '入账金额须大于 0');
      fundingGross = explicitFundingAmount.storageMinor;
    } else if (sc == ac) {
      fundingGross = sourceMinor;
    } else {
      fundingGross = rates.convertStrict(sourceMinor, sc, ac);
      if (fundingGross > _maxAmountMinor) {
        throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
      }
    }

    if (discMinor > fundingGross) {
      throw const Failure(FailureCode.validation, '优惠金额不能大于应付本金金额');
    }

    if (discMinor > BigInt.zero) {
      final actualFunding = fundingGross - discMinor;
      final actualFundingInBase = ac == baseCurrency
          ? actualFunding
          : rates.convertStrict(
              actualFunding,
              ac,
              baseCurrency,
              requirePositiveWhenNonZero: false,
            );
      final discountInBase = ac == baseCurrency
          ? discMinor
          : rates.convertStrict(
              discMinor,
              ac,
              baseCurrency,
              requirePositiveWhenNonZero: false,
            );
      final snap = CurrencySnapshot(
        sourceCode: sc,
        sourceGross: sourceMinor,
        assetCode: ac,
        assetNet: actualFunding,
        baseCode: baseCurrency,
        baseAmount: actualFundingInBase,
        assetDiscount: discMinor,
        baseDiscount: discountInBase,
      );
      final extra = RecordExtra()..currency = snap;
      return (
        recordMoneyMinor: actualFunding,
        discountMinor: discMinor,
        currencySnapshot: snap,
        extraInfo: extra.encode(),
      );
    }

    if (sc == baseCurrency && ac == baseCurrency) {
      return (
        recordMoneyMinor: fundingGross,
        discountMinor: null,
        currencySnapshot: null,
        extraInfo: null,
      );
    }

    final BigInt baseMinor;
    if (ac == baseCurrency) {
      baseMinor = fundingGross;
    } else if (explicitFundingAmount != null) {
      baseMinor = rates.convertStrict(
        fundingGross,
        ac,
        baseCurrency,
        requirePositiveWhenNonZero: false,
      );
    } else if (sc == baseCurrency) {
      baseMinor = sourceMinor;
    } else {
      baseMinor = rates.convertStrict(sourceMinor, sc, baseCurrency);
    }

    final snap = CurrencySnapshot(
      sourceCode: sc,
      sourceGross: sourceMinor,
      assetCode: ac,
      assetNet: fundingGross,
      baseCode: baseCurrency,
      baseAmount: baseMinor,
    );
    final extra = RecordExtra()..currency = snap;
    return (
      recordMoneyMinor: fundingGross,
      discountMinor: null,
      currencySnapshot: snap,
      extraInfo: extra.encode(),
    );
  }

  Future<RateTable> _loadValidatedRates(Set<String> requiredCodes) async {
    final rows = await db.select(db.currencies).get();
    final byCode = <String, Currency>{
      for (final r in rows)
        if (normalizeCurrency(r.code) != null) normalizeCurrency(r.code)!: r,
    };
    for (final code in requiredCodes) {
      final norm = normalizeCurrency(code) ?? baseCurrency;
      if (norm == baseCurrency) continue;
      final row = byCode[norm];
      if (row == null) {
        throw Failure(FailureCode.validation, '缺少币种汇率：$norm');
      }
      final parsed = DecimalValue.parse(row.rateToAnchor);
      if (parsed.coefficient <= BigInt.zero) {
        throw Failure(FailureCode.validation, '币种汇率无效：$norm');
      }
    }
    return RateTable.usable([
      for (final r in rows) (code: r.code, rateToAnchor: r.rateToAnchor),
    ]);
  }

  void _validateSubType(int subType) {
    if (subType != AssetType.debtLend && subType != AssetType.debtBorrow) {
      throw const Failure(FailureCode.validation, '借贷类型无效');
    }
  }

  String _validateDebtName(String name, {bool isDeposit = false}) {
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.length > 50) {
      throw Failure(
        FailureCode.validation,
        isDeposit ? '押金名称须为 1–50 字' : '借贷对象名称须为 1–50 字',
      );
    }
    return trimmed;
  }

  void _validatePositiveMoney(Money m, String message) {
    if (m.scale != Money.ledgerScale) {
      throw const Failure(FailureCode.scaleMismatch, '金额须为两位小数');
    }
    if (m.units <= BigInt.zero) {
      throw Failure(FailureCode.validation, message);
    }
    if (m.units > _maxAmountMinor) {
      throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
    }
  }

  void _validateNonNegativeMoney(Money m, String message) {
    if (m.scale != Money.ledgerScale) {
      throw const Failure(FailureCode.scaleMismatch, '金额须为两位小数');
    }
    if (m.isNegative) {
      throw Failure(FailureCode.validation, message);
    }
    if (m.units > _maxAmountMinor) {
      throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
    }
  }

  int _alignSameDayEndDate(
    int startDate,
    int endDate, {
    int? previousAlignedStartDate,
  }) {
    if (endDate == noRef || endDate >= startDate) return endDate;
    final startDt = DateTime.fromMillisecondsSinceEpoch(startDate);
    final endDt = DateTime.fromMillisecondsSinceEpoch(endDate);
    final isMidnightEnd =
        endDt.hour == 0 &&
        endDt.minute == 0 &&
        endDt.second == 0 &&
        endDt.millisecond == 0;
    final wasAlignedToPriorStart =
        previousAlignedStartDate != null && endDate == previousAlignedStartDate;
    if ((isMidnightEnd || wasAlignedToPriorStart) &&
        startDt.year == endDt.year &&
        startDt.month == endDt.month &&
        startDt.day == endDt.day) {
      return startDate;
    }
    return endDate;
  }

  void _validateDates(int startDate, int endDate, {bool isDeposit = false}) {
    if (endDate != noRef && endDate < startDate) {
      throw Failure(
        FailureCode.validation,
        isDeposit ? '预计退回日期不能早于交押金日期' : '到期日期不能早于借款日期',
      );
    }
  }

  String _normalizeRemark(String? remark) {
    final t = (remark ?? '').trim();
    if (t.length > 2000) {
      throw const Failure(FailureCode.validation, '备注过长');
    }
    return t;
  }

  List<int> _resolveBookIds(int primaryBookId, List<int>? bookIds) {
    final ordered = <int>[];
    final candidates = (bookIds != null && bookIds.isNotEmpty)
        ? bookIds
        : <int>[primaryBookId];
    for (final id in candidates) {
      if (!ordered.contains(id)) ordered.add(id);
    }
    if (ordered.isEmpty) {
      throw const Failure(FailureCode.validation, '请至少选择一个关联账本');
    }
    return ordered;
  }

  Future<AccountBook> _requireBook(int bookId) async {
    final book = await (db.select(
      db.accountBooks,
    )..where((t) => t.id.equals(bookId))).getSingleOrNull();
    if (book == null) throw const Failure(FailureCode.validation, '账本不存在');
    return book;
  }

  Future<Asset> _requireDebt(int debtId) async {
    final asset = await (db.select(
      db.assets,
    )..where((t) => t.id.equals(debtId))).getSingleOrNull();
    if (asset == null || asset.type != AssetType.debt) {
      throw const Failure(FailureCode.validation, '借贷项目不存在');
    }
    return asset;
  }

  Future<Asset> _requireFundingAccount(
    int assetId, {
    bool requireActive = false,
    int? bookId,
  }) async {
    final asset = await (db.select(
      db.assets,
    )..where((t) => t.id.equals(assetId))).getSingleOrNull();
    if (asset == null) throw const Failure(FailureCode.validation, '资金账户不存在');
    if (asset.type == AssetType.debt) {
      throw const Failure(FailureCode.validation, '不能选择借贷账户作为资金账户');
    }
    if (requireActive) {
      if (asset.status == AssetStatus.settled) {
        throw const Failure(FailureCode.validation, '该资金账户已结清，请更换账户');
      }
      if (asset.status == AssetStatus.hidden) {
        throw const Failure(FailureCode.validation, '该资金账户已隐藏，请更换账户');
      }
    }
    if (bookId != null && !await isAssetVisibleInBook(db, assetId, bookId)) {
      throw const Failure(FailureCode.validation, '所选资金账户未绑定到当前账本');
    }
    return asset;
  }

  Future<Asset> _existingAsset(int assetId) async {
    final asset = await (db.select(
      db.assets,
    )..where((t) => t.id.equals(assetId))).getSingleOrNull();
    if (asset == null) throw const Failure(FailureCode.validation, '账户不存在');
    return asset;
  }

  Future<LedgerRecord> _requireDebtRecord(String recordId) async {
    final rec = await (db.select(
      db.records,
    )..where((t) => t.recordId.equals(recordId))).getSingleOrNull();
    if (rec == null) {
      throw const Failure(FailureCode.conflict, '借贷流水不存在或已删除');
    }
    if (!const {
      RecordType.borrowIn,
      RecordType.lendOut,
      RecordType.repay,
      RecordType.collect,
      RecordType.debtInterest,
    }.contains(rec.type)) {
      throw const Failure(FailureCode.validation, '该记录不是借贷流水');
    }
    return rec;
  }

  Future<Asset> _findAssociatedDebt(LedgerRecord rec) async {
    final debt = await _findAssociatedDebtOrNull(rec);
    if (debt == null) {
      throw const Failure(FailureCode.validation, '未找到关联的借贷项目');
    }
    return debt;
  }

  Future<Asset?> _findAssociatedDebtOrNull(LedgerRecord rec) async {
    for (final candidateId in [rec.fromAssetId, rec.toAssetId]) {
      if (candidateId == noRef) continue;
      final a = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(candidateId))).getSingleOrNull();
      if (a != null && a.type == AssetType.debt) return a;
    }
    return null;
  }

  int _extractFundingAssetId(LedgerRecord rec, int debtId) {
    if (rec.type == RecordType.borrowIn ||
        rec.type == RecordType.collect ||
        (rec.type == RecordType.debtInterest &&
            rec.subType == RecordDirection.income)) {
      return rec.toAssetId == debtId ? noRef : rec.toAssetId;
    }
    return rec.fromAssetId == debtId ? noRef : rec.fromAssetId;
  }

  EntryFacts _factsOfCompanion(RecordsCompanion c) => EntryFacts(
    type: c.type.value,
    subType: c.subType.present ? c.subType.value : RecordDirection.none,
    moneyMinor: c.moneyMinor.value,
    assetId: c.assetId.present ? c.assetId.value : noRef,
    fromAssetId: c.fromAssetId.present ? c.fromAssetId.value : noRef,
    toAssetId: c.toAssetId.present ? c.toAssetId.value : noRef,
    currency: c.extraInfo.present
        ? RecordExtra.parse(c.extraInfo.value).currency
        : null,
  );

  Future<void> _applyNet(Map<int, BigInt> net, {int? skipDebtId}) async {
    for (final entry in net.entries) {
      if (entry.key == skipDebtId) continue;
      final asset = await _existingAsset(entry.key);
      if (asset.type == AssetType.debt) continue;
      final balance = Money.minor(asset.balanceMinor + entry.value);
      await (db.update(db.assets)..where((t) => t.id.equals(entry.key))).write(
        AssetsCompanion(balanceMinor: Value(balance.storageMinor)),
      );
    }
  }

  Future<void> _touchAssets(Iterable<EntryFacts> facts) async {
    final ids = <int>{
      for (final f in facts)
        for (final id in [f.assetId, f.fromAssetId, f.toAssetId])
          if (id != noRef) id,
    };
    for (final id in ids) {
      await db.customUpdate(
        'UPDATE asset SET used_times = used_times + 1 WHERE id = ?',
        variables: [Variable.withInt(id)],
        updates: {db.assets},
      );
    }
  }
}
