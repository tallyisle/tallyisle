import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../../domain/ledger/asset_json.dart' show AssetExtra, CreditInfo;
import '../../domain/ledger/effects.dart';
import '../../domain/ledger/record_extra.dart';
import '../../domain/ledger/record_relations.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart'
    show
        AssetListDisplayPrefs,
        RateTable,
        SharedTopologyNode,
        normalizeCurrency,
        prefKeyAssetListDisplayPrefs;
import '../../domain/rules/credit_cycle.dart'
    show validateSharedLimitBinding, validateSharedLimitMemberSelection;
import '../../domain/rules/auto_map_rules.dart'
    show AutoMapInfo, autoMapConfigKey, isAutoMapRuleKey;
import '../../domain/rules/batch_edit_rules.dart'
    show isAdvanceSettlementChildRecord, isInstallmentGeneratedRecord;
import '../../domain/rules/currency_rates.dart'
    show
        baseCurrency,
        billSnapshot,
        computeAnchoredLinkedBaseMinor,
        transferSnapshot;
import '../../domain/rules/debt_rules.dart'
    show
        DebtRecordEntry,
        LoanInfo,
        recomputeDebtPrincipal,
        stripDeletedDeductionRecordsDetailed;
import '../../domain/rules/fixed_deposit.dart' show decodeFixedDepositList;
import '../../domain/rules/installment_rules.dart'
    show
        InstallmentExtra,
        computeEffectiveLiveInstallmentLiability,
        parseCreditedPeriods,
        parseInstallmentRecordKey,
        syncCreditInfoInstallment;
import '../../domain/rules/record_keypad_calc.dart' show maxKeypadAmountMinor;
import '../../domain/rules/reconciliation.dart'
    show BalanceAdjustEditMode, ReconRecord, evaluateBalanceAdjustEdit;
import '../../domain/rules/receipt_diy_rules.dart'
    show DiyToolbarConfig, encodeRecordImages, prefKeyRecordDiyToolbar;
import '../../domain/rules/template_card_rules.dart' show TemplateExtra;
import '../db/database.dart';
import '../db/failures.dart';

const _uuid = Uuid();

/// Everything the user entered for one bill. Amounts are 2-decimal [Money].
final class RecordDraft {
  RecordDraft({
    required this.type,
    this.subType = RecordDirection.none,
    required this.money,
    required this.bookId,
    required this.recordTime,
    this.categoryId = noRef,
    this.assetId = noRef,
    this.fromAssetId = noRef,
    this.toAssetId = noRef,
    this.remark = '',
    this.excludeBudget = false,
    this.excludeExIn = false,
    this.discount,
    RecordExtra? extra,
    RecordRelations? relations,
    this.fee,
    this.feeFromTarget = false,
    this.tagIds = const [],
    this.images,
  }) : extra = extra ?? RecordExtra(),
       relations = relations ?? RecordRelations();

  final int type;
  final int subType;

  /// Net amount in the asset currency (income/expense) or the source amount
  /// (transfer).
  final Money money;
  final int bookId;
  final int recordTime;
  final int categoryId;
  final int assetId;
  final int fromAssetId;
  final int toAssetId;
  final String remark;
  final bool excludeBudget;
  final bool excludeExIn;
  final Money? discount;
  final RecordExtra extra;
  final RecordRelations relations;

  /// Transfer fee; a separate type=12 child record is written when > 0.
  final Money? fee;
  final bool feeFromTarget;
  final List<String> tagIds;

  /// Optional atomic attachment list (`null` preserves existing `record.images`).
  final List<String>? images;

  List<Object?> get payload => [
    type,
    subType,
    money.toJson(),
    bookId,
    recordTime,
    categoryId,
    assetId,
    fromAssetId,
    toAssetId,
    remark,
    excludeBudget,
    excludeExIn,
    discount?.toJson(),
    extra.encode(),
    relations.encode(),
    fee?.toJson(),
    feeFromTarget,
    tagIds,
    if (images != null) images,
  ];
}

EntryFacts factsOf(LedgerRecord r) => EntryFacts(
  type: r.type,
  subType: r.subType,
  moneyMinor: r.moneyMinor,
  assetId: r.assetId,
  fromAssetId: r.fromAssetId,
  toAssetId: r.toAssetId,
  currency: RecordExtra.parse(r.extraInfo).currency,
);

/// The single write boundary for bills and balances (ADR-009, ADR-012).
///
/// Every command runs in one transaction: idempotency check, record rows,
/// child rows, tag links and incremental balance deltas.
final class LedgerService {
  LedgerService(this.db);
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

  /// Creates ([recordId] null) or replaces a bill. Returns the record id.
  Future<String> saveRecord({
    required String commandId,
    String? recordId,
    required RecordDraft draft,
  }) => _command(
    commandId,
    ['save-record-v1', recordId, ...draft.payload],
    () async {
      final old = recordId == null ? null : await _liveRecord(recordId);
      await _validate(draft, old: old);
      final id = recordId ?? _uuid.v4();
      if (recordId == null &&
          await (db.select(
                db.records,
              )..where((t) => t.recordId.equals(id))).getSingleOrNull() !=
              null) {
        throw const Failure(FailureCode.conflict, '账单标识已存在');
      }
      if (old != null) {
        if (!const {
          RecordType.expense,
          RecordType.income,
          RecordType.transfer,
          RecordType.reimbursable,
          RecordType.advanceIncome,
          RecordType.advanceExpense,
        }.contains(old.type)) {
          throw const Failure(FailureCode.validation, '该类型账单不支持直接编辑');
        }
        if (_isLinkedChild(old)) {
          throw const Failure(
            FailureCode.validation,
            '这是退款/报销记录，请删除后在原账单上重新添加',
          );
        }
        if (old.moneyMinor < BigInt.zero) {
          throw const Failure(FailureCode.validation, '导入的负额冲减账单不支持编辑，请删除后重记');
        }
        if (isInstallmentGeneratedRecord(old.installment)) {
          throw const Failure(
            FailureCode.validation,
            '分期生成的账单不支持直接编辑，请前往分期详情管理',
          );
        }
        final oldExtra = RecordExtra.parse(old.extraInfo);
        if (isAdvanceSettlementChildRecord(oldExtra)) {
          throw const Failure(
            FailureCode.validation,
            '预收/预支结算生成的账单不支持直接编辑，请删除后重新结算',
          );
        }
        if (old.type == RecordType.advanceIncome ||
            old.type == RecordType.advanceExpense) {
          final childIds = await findAdvanceSettlementChildIds(
            db,
            old.recordId,
          );
          if (oldExtra.advance != null || childIds.isNotEmpty) {
            throw const Failure(FailureCode.validation, '已结算或部分结算的预收/预支不能再编辑');
          }
        }
        if (await findSavingsPlanIdForRecord(db, old.recordId) != null) {
          throw const Failure(
            FailureCode.validation,
            '存钱计划生成的转账账单不支持直接编辑，请前往存钱计划管理',
          );
        }
        if (await findFixedDepositHostForRecord(db, old.recordId) != null) {
          throw const Failure(
            FailureCode.validation,
            '定期存款关联账单不支持直接编辑，请前往定期存款管理',
          );
        }
      }
      final depositDeductionHost = old == null
          ? null
          : await findDepositDeductionHostForRecord(db, old.recordId);
      final oldFee = old == null ? null : await _feeChild(old.recordId);

      // Discount applies to expense, income & transfer/credit-repayment bills.
      final BigInt? effectiveDiscountMinor =
          (draft.type == RecordType.expense ||
                  draft.type == RecordType.income ||
                  draft.type == RecordType.transfer) &&
              draft.discount != null &&
              draft.discount!.storageMinor > BigInt.zero
          ? draft.discount!.storageMinor
          : null;

      final effectiveReimbFromId = draft.type == RecordType.reimbursable
          ? effectiveReimburseAssetId(draft.fromAssetId, draft.assetId)
          : draft.fromAssetId;
      final canonicalAssetId =
          (draft.type == RecordType.transfer ||
              draft.type == RecordType.reimbursable)
          ? noRef
          : draft.assetId;
      final canonicalFromAssetId = draft.type == RecordType.transfer
          ? draft.fromAssetId
          : (draft.type == RecordType.reimbursable
                ? effectiveReimbFromId
                : noRef);
      final canonicalToAssetId = draft.type == RecordType.transfer
          ? draft.toAssetId
          : noRef;

      if (depositDeductionHost != null && old != null) {
        if (draft.type != RecordType.expense &&
            draft.type != RecordType.reimbursable) {
          throw const Failure(FailureCode.validation, '押金扣损账单仅支持记为支出或报销垫付');
        }
        if (canonicalAssetId != noRef ||
            canonicalFromAssetId != noRef ||
            canonicalToAssetId != noRef) {
          throw const Failure(
            FailureCode.validation,
            '押金扣损支出已在交退押金时计入资金账户，不能再关联账户，以免重复扣减余额',
          );
        }
        if (effectiveDiscountMinor != null) {
          throw const Failure(
            FailureCode.validation,
            '押金扣损账单不支持填写优惠或修改扣损金额，请前往押金详情重新开启后再结算',
          );
        }
        final oldDedSnap = RecordExtra.parse(old.extraInfo).currency;
        final newDedSnap = draft.extra.currency;
        final expectedDedSourceMinor =
            depositDeductionHost.deductionMinor ??
            ((oldDedSnap != null &&
                    oldDedSnap.isValid &&
                    normalizeCurrency(oldDedSnap.sourceCode) ==
                        depositDeductionHost.debtCurrency)
                ? oldDedSnap.sourceGross
                : old.moneyMinor);
        final bool sameDeductionAmount;
        if (newDedSnap != null && newDedSnap.isValid) {
          final snapAc =
              normalizeCurrency(newDedSnap.assetCode) ?? baseCurrency;
          final snapBc = normalizeCurrency(newDedSnap.baseCode) ?? baseCurrency;
          sameDeductionAmount =
              normalizeCurrency(newDedSnap.sourceCode) ==
                  depositDeductionHost.debtCurrency &&
              newDedSnap.sourceGross == expectedDedSourceMinor &&
              snapAc == baseCurrency &&
              snapBc == baseCurrency &&
              draft.money.storageMinor == old.moneyMinor &&
              (newDedSnap.assetNet == null ||
                  newDedSnap.assetNet == old.moneyMinor) &&
              (newDedSnap.baseAmount == null ||
                  newDedSnap.baseAmount == old.moneyMinor) &&
              newDedSnap.assetDiscount == null &&
              newDedSnap.baseDiscount == null;
        } else if (depositDeductionHost.debtCurrency != baseCurrency &&
            oldDedSnap != null &&
            oldDedSnap.isValid) {
          sameDeductionAmount = false;
        } else {
          sameDeductionAmount =
              draft.money.storageMinor == expectedDedSourceMinor &&
              draft.money.storageMinor == old.moneyMinor;
        }
        if (!sameDeductionAmount) {
          throw const Failure(
            FailureCode.validation,
            '押金扣损账单不支持切换币种或直接修改扣损金额，请前往押金详情重新开启后再结算',
          );
        }
      }

      // Guard edits to parent bills that already have linked refunds or
      // reimbursements (docs/modules/core-ledger-flow.md R3..R6).
      final oldRel = old == null ? null : RecordRelations.parse(old.relInfo);
      final hasLinkedRefunds = oldRel?.refunds?.children.isNotEmpty == true;
      final hasLinkedReimbursements =
          oldRel?.reimbursements?.children.isNotEmpty == true;
      if (old != null && (hasLinkedRefunds || hasLinkedReimbursements)) {
        if (draft.type != old.type) {
          throw const Failure(FailureCode.validation, '已关联退款或报销的账单不能修改类型');
        }
        final oldAc = await _recordAccountCurrency(old);
        final nextAssetId = draft.type == RecordType.reimbursable
            ? effectiveReimbFromId
            : canonicalAssetId;
        final nextAc =
            normalizeCurrency(draft.extra.currency?.assetCode) ??
            await _currencyOfAsset(nextAssetId);
        if (oldAc != nextAc) {
          throw Failure(
            FailureCode.validation,
            '已关联退款或报销的账单不能切换币种（当前为 $oldAc）',
          );
        }
        var totalSettled = BigInt.zero;
        for (final link in <LinkedBill>[
          ...?oldRel?.refunds?.children,
          ...?oldRel?.reimbursements?.children,
        ]) {
          final amt =
              (normalizeCurrency(link.assetCode) == oldAc &&
                  link.assetAmount != null)
              ? link.assetAmount!.abs()
              : link.amount.abs();
          totalSettled += amt;
        }
        final oldSnapForFloor = RecordExtra.parse(old.extraInfo).currency;
        final oldNet =
            (oldSnapForFloor != null &&
                oldSnapForFloor.isValid &&
                oldSnapForFloor.assetNet != null)
            ? oldSnapForFloor.assetNet!.abs()
            : old.moneyMinor.abs();
        final minAllowedNet = oldNet < totalSettled ? oldNet : totalSettled;
        final newNet =
            (draft.extra.currency != null &&
                draft.extra.currency!.isValid &&
                draft.extra.currency!.assetNet != null)
            ? draft.extra.currency!.assetNet!
            : draft.money.storageMinor;
        if (newNet < minAllowedNet) {
          throw Failure(
            FailureCode.validation,
            hasLinkedReimbursements ? '账单金额不能小于已退款及已报销总额' : '账单金额不能小于已退款总额',
          );
        }
      }

      // Preserve historical FX `bm` on non-amount edits and ensure foreign
      // bills carry CurrencySnapshot (docs/modules/record-entry.md R4).
      final effectiveExtra = RecordExtra(draft.extra.raw);
      final primaryAssetId = draft.type == RecordType.transfer
          ? canonicalToAssetId
          : (draft.type == RecordType.reimbursable
                ? effectiveReimbFromId
                : canonicalAssetId);
      final primaryAc = await _currencyOfAsset(primaryAssetId);

      if (old != null && old.type == draft.type) {
        final oldSnap = RecordExtra.parse(old.extraInfo).currency;
        if (oldSnap != null && oldSnap.isValid) {
          final newSnap = effectiveExtra.currency;
          final oldDisc = old.discountMinor ?? BigInt.zero;
          final newDisc = effectiveDiscountMinor ?? BigInt.zero;
          if (draft.type == RecordType.transfer) {
            final fromAc = await _currencyOfAsset(draft.fromAssetId);
            final toAc = await _currencyOfAsset(draft.toAssetId);
            final sameExplicitTransfer =
                newSnap != null &&
                newSnap.isValid &&
                normalizeCurrency(newSnap.sourceCode) ==
                    normalizeCurrency(oldSnap.sourceCode) &&
                newSnap.sourceGross == oldSnap.sourceGross &&
                normalizeCurrency(newSnap.assetCode) ==
                    normalizeCurrency(oldSnap.assetCode) &&
                newSnap.assetNet == oldSnap.assetNet &&
                draft.money.storageMinor == old.moneyMinor &&
                newDisc == oldDisc;
            final sameImplicitTransfer =
                newSnap == null &&
                fromAc == toAc &&
                fromAc == normalizeCurrency(oldSnap.sourceCode) &&
                toAc == normalizeCurrency(oldSnap.assetCode) &&
                draft.money.storageMinor == old.moneyMinor &&
                newDisc == oldDisc &&
                (fromAc != baseCurrency || newDisc > BigInt.zero);
            if (sameExplicitTransfer || sameImplicitTransfer) {
              effectiveExtra.currency = oldSnap;
            }
          } else {
            final oldNet = oldSnap.assetNet ?? old.moneyMinor;
            final newNet =
                (newSnap != null && newSnap.isValid && newSnap.assetNet != null)
                ? newSnap.assetNet!
                : draft.money.storageMinor;
            final sameExplicitSnap =
                newSnap != null &&
                newSnap.isValid &&
                normalizeCurrency(newSnap.sourceCode) ==
                    normalizeCurrency(oldSnap.sourceCode) &&
                newSnap.sourceGross == oldSnap.sourceGross &&
                normalizeCurrency(newSnap.assetCode) ==
                    normalizeCurrency(oldSnap.assetCode) &&
                newNet == oldNet &&
                newDisc == oldDisc;
            final sameImplicitForeign =
                newSnap == null &&
                primaryAc == normalizeCurrency(oldSnap.assetCode) &&
                primaryAc == normalizeCurrency(oldSnap.sourceCode) &&
                draft.money.storageMinor == oldNet &&
                newDisc == oldDisc;
            if (sameExplicitSnap || sameImplicitForeign) {
              effectiveExtra.currency = oldSnap;
            }
          }
        }
      }
      if (old != null &&
          depositDeductionHost != null &&
          effectiveExtra.currency == null &&
          draft.money.storageMinor == old.moneyMinor) {
        final oldDedSnap = RecordExtra.parse(old.extraInfo).currency;
        if (oldDedSnap != null && oldDedSnap.isValid) {
          effectiveExtra.currency = oldDedSnap;
        }
      }
      if (effectiveExtra.currency == null &&
          draft.type != RecordType.transfer &&
          primaryAc != baseCurrency) {
        final rates = await _loadRates();
        final gross =
            draft.money.storageMinor + (effectiveDiscountMinor ?? BigInt.zero);
        effectiveExtra.currency = billSnapshot(
          source: primaryAc,
          sourceMinor: gross,
          account: primaryAc,
          assetMinor: draft.money.storageMinor,
          discountMinor: effectiveDiscountMinor,
          rates: rates,
          strict: true,
        );
      } else if (draft.type == RecordType.transfer) {
        final fromAc = await _currencyOfAsset(draft.fromAssetId);
        final toAc = await _currencyOfAsset(draft.toAssetId);
        final discMinor = effectiveDiscountMinor ?? BigInt.zero;
        final actualOut = draft.money.storageMinor;
        final grossOut = actualOut + discMinor;
        if (fromAc == baseCurrency &&
            toAc == baseCurrency &&
            discMinor <= BigInt.zero) {
          effectiveExtra.currency = null;
        } else {
          final preservedOld =
              old != null &&
              old.type == RecordType.transfer &&
              effectiveExtra.currency != null &&
              RecordExtra.parse(old.extraInfo).currency?.toJson().toString() ==
                  effectiveExtra.currency!.toJson().toString();
          if (!preservedOld) {
            final snap = effectiveExtra.currency;
            final hasCompleteExplicitSnap =
                snap != null &&
                snap.isValid &&
                snap.assetNet != null &&
                snap.baseAmount != null &&
                normalizeCurrency(snap.sourceCode) == fromAc &&
                normalizeCurrency(snap.assetCode) == toAc &&
                snap.sourceGross == actualOut &&
                (discMinor <= BigInt.zero ||
                    (snap.assetDiscount != null && snap.baseDiscount != null));
            if (hasCompleteExplicitSnap) {
              if (snap.assetNet! <= BigInt.zero ||
                  snap.baseAmount! < BigInt.zero) {
                throw const Failure(
                  FailureCode.validation,
                  '跨币种折算后入账金额过小（0.00），请调整金额或汇率',
                );
              }
            } else if (fromAc == baseCurrency && toAc == baseCurrency) {
              effectiveExtra.currency = CurrencySnapshot(
                sourceCode: fromAc,
                sourceGross: actualOut,
                assetCode: toAc,
                assetNet: grossOut,
                baseCode: baseCurrency,
                baseAmount: actualOut,
                assetDiscount: discMinor > BigInt.zero ? discMinor : null,
                baseDiscount: discMinor > BigInt.zero ? discMinor : null,
              );
            } else {
              final rates = await _loadRates();
              final BigInt targetMinor;
              if (fromAc == toAc) {
                rates.requireValidRate(fromAc);
                targetMinor = grossOut;
              } else if (snap != null &&
                  snap.isValid &&
                  snap.assetNet != null &&
                  normalizeCurrency(snap.assetCode) == toAc) {
                rates.requireValidRate(fromAc);
                rates.requireValidRate(toAc);
                if (snap.assetNet! <= BigInt.zero) {
                  throw const Failure(
                    FailureCode.validation,
                    '跨币种折算后入账金额过小（0.00），请调整金额或汇率',
                  );
                }
                targetMinor = snap.assetNet!;
              } else {
                targetMinor = rates.convertStrict(grossOut, fromAc, toAc);
              }
              effectiveExtra.currency = transferSnapshot(
                source: fromAc,
                actualOutMinor: actualOut,
                target: toAc,
                targetInMinor: targetMinor,
                discountMinor: discMinor,
                rates: rates,
                strict: true,
              );
            }
          }
        }
      } else if (effectiveExtra.currency != null &&
          effectiveExtra.currency!.isValid) {
        final snap = effectiveExtra.currency!;
        final explicitSnapAc = normalizeCurrency(snap.assetCode);
        final sc = normalizeCurrency(snap.sourceCode) ?? primaryAc;
        final ac = explicitSnapAc ?? primaryAc;
        final preservedOld =
            old != null &&
            old.type == draft.type &&
            RecordExtra.parse(old.extraInfo).currency?.toJson().toString() ==
                snap.toJson().toString();
        if (!preservedOld &&
            primaryAssetId != noRef &&
            explicitSnapAc != null &&
            explicitSnapAc != primaryAc) {
          throw Failure(
            FailureCode.validation,
            '账单多币种快照账户币种（$explicitSnapAc）与所选账户币种（$primaryAc）不一致',
          );
        }
        if (!preservedOld && (sc != baseCurrency || ac != baseCurrency)) {
          final discMinor = effectiveDiscountMinor ?? BigInt.zero;
          final netSource = snap.sourceGross > discMinor
              ? snap.sourceGross - discMinor
              : BigInt.zero;
          final effectiveAssetNet = snap.assetNet ?? draft.money.storageMinor;
          if (sc != ac &&
              netSource > BigInt.zero &&
              effectiveAssetNet <= BigInt.zero) {
            throw const Failure(
              FailureCode.validation,
              '跨币种折算后入账金额过小（0.00），请调整金额或汇率',
            );
          }
          final hasCompleteExplicitSnap =
              snap.baseAmount != null &&
              (discMinor <= BigInt.zero ||
                  (snap.assetDiscount != null && snap.baseDiscount != null));
          if (hasCompleteExplicitSnap) {
            if (snap.baseAmount! < BigInt.zero) {
              throw const Failure(
                FailureCode.validation,
                '跨币种折算后入账金额过小（0.00），请调整金额或汇率',
              );
            }
            if (snap.assetNet == null) {
              effectiveExtra.currency = CurrencySnapshot(
                sourceCode: sc,
                sourceGross: snap.sourceGross,
                assetCode: ac,
                assetNet: effectiveAssetNet,
                baseCode: snap.baseCode ?? baseCurrency,
                baseAmount: snap.baseAmount,
                assetDiscount: snap.assetDiscount,
                baseDiscount: snap.baseDiscount,
              );
            }
          } else if (ac == baseCurrency && discMinor <= BigInt.zero) {
            effectiveExtra.currency = CurrencySnapshot(
              sourceCode: sc,
              sourceGross: snap.sourceGross,
              assetCode: baseCurrency,
              assetNet: effectiveAssetNet,
              baseCode: baseCurrency,
              baseAmount: effectiveAssetNet,
            );
          } else {
            final rates = await _loadRates();
            effectiveExtra.currency = billSnapshot(
              source: sc,
              sourceMinor: snap.sourceGross,
              account: ac,
              assetMinor: effectiveAssetNet,
              discountMinor: effectiveDiscountMinor,
              rates: rates,
              strict: true,
            );
          }
        }
      }

      var parentTime = draft.recordTime;
      int? feeTime;
      final hasFee =
          draft.type == RecordType.transfer &&
          draft.fee != null &&
          !draft.fee!.isZero;
      if (hasFee) {
        final ts = computeTransferWithFeeTimestamps(parentTime);
        parentTime = ts.parentTime;
        feeTime = ts.feeTime;
      }

      final relations = RecordRelations(draft.relations.raw);
      List<({String recordId, bool isRefund, BigInt baseAmount})>
      reanchoredChildSnaps = const [];
      if (old != null) {
        // Child links are owned by addRefund/addReimbursement, never by the form.
        relations.refunds = oldRel!.refunds;
        relations.reimbursements = oldRel.reimbursements;
        if (hasLinkedRefunds || hasLinkedReimbursements) {
          reanchoredChildSnaps = await _reanchorLinkedChildrenIfParentChanged(
            old: old,
            newMoneyMinor: draft.money.storageMinor,
            newSnap: effectiveExtra.currency,
            relations: relations,
          );
        }
      } else {
        relations.refunds = null;
        relations.reimbursements = null;
      }
      if (draft.type == RecordType.transfer) {
        relations.transferFee = hasFee
            ? TransferFeeLink(feeFromTarget: draft.feeFromTarget)
            : null;
      }

      final main = RecordsCompanion(
        recordId: Value(id),
        type: Value(draft.type),
        subType: Value(draft.subType),
        moneyMinor: Value(draft.money.storageMinor),
        remark: Value(draft.remark),
        recordTime: Value(parentTime),
        recordCatId: Value(draft.categoryId),
        assetId: Value(canonicalAssetId),
        fromAssetId: Value(canonicalFromAssetId),
        toAssetId: Value(canonicalToAssetId),
        accountBookId: Value(draft.bookId),
        excludeBudget: Value(draft.excludeBudget),
        excludeExIn: Value(draft.excludeExIn),
        discountMinor: Value(effectiveDiscountMinor),
        extraInfo: Value(effectiveExtra.encode()),
        relInfo: Value(relations.encode()),
        createDate: Value(old?.createDate ?? _now()),
        platformId: Value(old?.platformId ?? noRef),
        periodId: Value(old?.periodId ?? noRef),
        installment: Value(old?.installment),
        images: Value(
          draft.images == null
              ? old?.images
              : encodeRecordImages(draft.images!),
        ),
      );

      RecordsCompanion? feeRow;
      if (hasFee) {
        final payer = draft.feeFromTarget
            ? canonicalToAssetId
            : canonicalFromAssetId;
        final feeId = oldFee?.recordId ?? _uuid.v4();
        final feeRel = RecordRelations()
          ..transferFee = TransferFeeLink(
            feeFromTarget: draft.feeFromTarget,
            parentId: id,
          );
        // Foreign fee account FX (docs/modules/core-ledger-flow.md R4, R5).
        final payerCurrency = await _currencyOfAsset(payer);
        final feeExtra = RecordExtra();
        if (payerCurrency != baseCurrency) {
          final oldFeeSnap = oldFee == null
              ? null
              : RecordExtra.parse(oldFee.extraInfo).currency;
          if (oldFeeSnap != null &&
              oldFeeSnap.isValid &&
              normalizeCurrency(oldFeeSnap.assetCode) == payerCurrency &&
              oldFee!.moneyMinor == draft.fee!.storageMinor) {
            feeExtra.currency = oldFeeSnap;
          } else {
            final rates = await _loadRates();
            feeExtra.currency = billSnapshot(
              source: payerCurrency,
              sourceMinor: draft.fee!.storageMinor,
              account: payerCurrency,
              assetMinor: draft.fee!.storageMinor,
              rates: rates,
              strict: true,
            );
          }
        }
        feeRow = RecordsCompanion(
          recordId: Value(feeId),
          type: const Value(RecordType.fee),
          subType: const Value(RecordDirection.expense),
          moneyMinor: Value(draft.fee!.storageMinor),
          remark: Value(draft.remark),
          recordTime: Value(feeTime!),
          assetId: Value(payer),
          accountBookId: Value(draft.bookId),
          excludeBudget: Value(draft.excludeBudget),
          excludeExIn: Value(draft.excludeExIn),
          extraInfo: Value(feeExtra.encode()),
          relInfo: Value(feeRel.encode()),
          createDate: Value(oldFee?.createDate ?? _now()),
        );
      }

      final before = [?old, ?oldFee].map(factsOf);
      final after = [
        _factsOfCompanion(main),
        if (feeRow != null) _factsOfCompanion(feeRow),
      ];
      await _applyNet(netEffects(before: before, after: after));
      await _touchAssets(after);

      await db.into(db.records).insertOnConflictUpdate(main);
      if (feeRow != null) {
        await db.into(db.records).insertOnConflictUpdate(feeRow);
      } else if (oldFee != null) {
        await (db.delete(
          db.tagRecords,
        )..where((t) => t.recordId.equals(oldFee.recordId))).go();
        await (db.delete(
          db.records,
        )..where((t) => t.recordId.equals(oldFee.recordId))).go();
      }
      await _replaceTags(id, draft.tagIds);
      if (feeRow != null) {
        await _replaceTags(feeRow.recordId.value, draft.tagIds);
      }
      await _applyReanchoredChildSnapshots(reanchoredChildSnaps);
      if (old != null &&
          depositDeductionHost != null &&
          old.recordTime != draft.recordTime) {
        await syncDepositExpenseEntryTimestampIfNeeded(
          db,
          id,
          draft.recordTime,
          hintDebtId: depositDeductionHost.debtId,
        );
      }
      if (old != null &&
          (old.accountBookId != draft.bookId ||
              old.recordCatId != draft.categoryId ||
              old.excludeBudget != draft.excludeBudget ||
              old.excludeExIn != draft.excludeExIn)) {
        // Cascade parent book/category/stat-exclusion flags to linked
        // refund and reimbursement children (docs/modules/core-ledger-flow.md R3..R6).
        for (final childId in _childIds(relations)) {
          await (db.update(
            db.records,
          )..where((t) => t.recordId.equals(childId))).write(
            RecordsCompanion(
              accountBookId: Value(draft.bookId),
              recordCatId: Value(draft.categoryId),
              excludeBudget: Value(draft.excludeBudget),
              excludeExIn: Value(draft.excludeExIn),
            ),
          );
        }
      }
      return id;
    },
    (id) => id,
  );

  /// Deletes a bill and its transfer-fee child, reversing balance effects.
  Future<void> deleteRecord({
    required String commandId,
    required String recordId,
  }) => _command(commandId, ['delete-record-v1', recordId], () async {
    final old = await _liveRecord(recordId);
    await ensureRecordDeletableInLedger(db, old);
    if (await hasSiblingInstallmentRecord(db, old)) {
      throw const Failure(
        FailureCode.validation,
        '该期分期包含本金与手续费两笔关联账单，不能只删除半边；请前往分期详情统一管理，或整期一并删除',
      );
    }
    final fee = await _feeChild(recordId);
    final children = <LedgerRecord>[
      for (final id in _childIds(RecordRelations.parse(old.relInfo)))
        ?await (db.select(
          db.records,
        )..where((t) => t.recordId.equals(id))).getSingleOrNull(),
    ];
    final rows = [old, ?fee, ...children];
    final deletedIds = <String>{for (final r in rows) r.recordId};
    await _applyNet(netEffects(before: rows.map(factsOf)));
    if (_isLinkedChild(old)) await _unlinkFromOrigin(old);
    if (old.type == RecordType.fee) {
      await _unlinkFeeFromTransfer(old);
    }
    await handleAdvanceLinksForDeletedRecords(db, rows, deletedIds);
    for (final r in rows) {
      await (db.delete(
        db.tagRecords,
      )..where((t) => t.recordId.equals(r.recordId))).go();
      await (db.delete(
        db.records,
      )..where((t) => t.recordId.equals(r.recordId))).go();
    }
    await _stripDeletedDepositDeductionLinksAfterDelete(deletedIds);
    await _recomputeAffectedDebtsAfterDelete(rows);
    await syncAffectedInstallmentCreditInfoAfterDelete(db, rows);
    return recordId;
  }, (_) => true);

  /// Creates an account; its balance starts at [initial].
  ///
  /// For credit cards (type 6) [initial] is the signed balance (debt < 0) and
  /// [limit] the fixed credit limit stored in `init_money`.
  Future<int> createAsset({
    required String commandId,
    required String name,
    required Money initial,
    int type = AssetType.normal,
    int? subType,
    String? icon,
    String? color,
    String? currency,
    String? groupName,
    String? remark,
    bool countedInNetWorth = true,
    Money? limit,
    String? creditInfo,
    String? extraInfo,
    bool? setAsDefaultAccount,
    Set<int>? sharedMemberAssetIds,
  }) {
    final effectiveSubType = subType ?? RecordDirection.none;
    final effectiveIcon = icon ?? '';
    final normalizedColor = (color == null || color.trim().isEmpty)
        ? null
        : color.trim();
    final sortedSharedMembers = sharedMemberAssetIds == null
        ? null
        : (sharedMemberAssetIds.toList()..sort());
    return _command(
      commandId,
      [
        'create-asset-v2',
        name,
        initial.toJson(),
        type,
        effectiveSubType,
        effectiveIcon,
        normalizedColor,
        currency,
        groupName,
        remark,
        countedInNetWorth,
        limit?.toJson(),
        creditInfo,
        extraInfo,
        if (setAsDefaultAccount != null) setAsDefaultAccount,
        if (sortedSharedMembers != null) sortedSharedMembers,
      ],
      () async {
        final trimmed = _assetName(name);
        if (limit != null && limit.isNegative) {
          throw const Failure(FailureCode.validation, '额度不能为负数');
        }
        int? nextSharedParentId;
        if (type == AssetType.credit) {
          await _validateCreditAssetPayloadInTx(
            selfId: null,
            creditInfoRaw: creditInfo,
            extraInfoRaw: extraInfo,
            previousPrimaryId: null,
          );
          if (creditInfo != null && creditInfo.trim().isNotEmpty) {
            nextSharedParentId = CreditInfo.parse(
              creditInfo,
            ).sharedLimitAssetId;
          }
          if (sharedMemberAssetIds != null &&
              nextSharedParentId != null &&
              sharedMemberAssetIds.isNotEmpty) {
            throw const Failure(
              FailureCode.validation,
              '当前账户自身为附属卡，不能再绑定其他附属卡',
            );
          }
        }
        final minSort = await db
            .customSelect('SELECT COALESCE(MIN(sort), 0) AS s FROM asset')
            .getSingle();
        final id = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: trimmed,
                balanceMinor: initial.storageMinor,
                initMoneyMinor: (limit ?? initial).storageMinor,
                type: type,
                subType: Value(effectiveSubType),
                icon: Value(effectiveIcon),
                color: Value(normalizedColor),
                createDate: _now(),
                sort: Value(minSort.read<int>('s') - 1),
                currency: Value(normalizeCurrency(currency)),
                groupName: Value(groupName),
                remark: Value(remark),
                creditInfo: Value(creditInfo),
                extraInfo: Value(extraInfo),
                isEffectiveAsset: Value(
                  _effectiveFlag(type, countedInNetWorth),
                ),
              ),
            );
        if (type == AssetType.credit &&
            nextSharedParentId == null &&
            sharedMemberAssetIds != null) {
          final created = await _asset(id);
          await _applySharedLimitMembersInTx(
            primary: created,
            memberAssetIds: sharedMemberAssetIds,
          );
        }
        if (setAsDefaultAccount != null) {
          await _applyDefaultAccountPreference(
            assetId: id,
            type: type,
            status: AssetStatus.active,
            setAsDefault: setAsDefaultAccount,
          );
        }
        return '$id';
      },
      int.parse,
    );
  }

  /// Edits account properties. The balance is never changed here: use
  /// [adjustBalance] so the change is recorded as a type=4 bill.
  Future<void> updateAsset({
    required String commandId,
    required int assetId,
    required String name,
    String? icon,
    String? color,
    int? subType,
    String? remark,
    String? groupName,
    String? currency,
    required bool countedInNetWorth,
    Money? limit,
    String? creditInfo,
    String? extraInfo,
    bool? setAsDefaultAccount,
    Set<int>? sharedMemberAssetIds,
  }) {
    final sortedSharedMembers = sharedMemberAssetIds == null
        ? null
        : (sharedMemberAssetIds.toList()..sort());
    return _command(
      commandId,
      [
        'update-asset-v1',
        assetId,
        name,
        icon,
        color,
        subType,
        remark,
        groupName,
        currency,
        countedInNetWorth,
        limit?.toJson(),
        creditInfo,
        extraInfo,
        if (setAsDefaultAccount != null) setAsDefaultAccount,
        if (sortedSharedMembers != null) sortedSharedMembers,
      ],
      () async {
        final asset = await _asset(assetId);
        final trimmed = _assetName(name);
        if (limit != null && limit.isNegative) {
          throw const Failure(FailureCode.validation, '额度不能为负数');
        }
        int? nextSharedParentId;
        if (asset.type == AssetType.credit) {
          int? previousPrimaryId;
          try {
            previousPrimaryId = CreditInfo.parse(
              asset.creditInfo,
            ).sharedLimitAssetId;
          } on Failure {
            previousPrimaryId = null;
          }
          if (creditInfo != null && creditInfo.trim().isNotEmpty) {
            nextSharedParentId = CreditInfo.parse(
              creditInfo,
            ).sharedLimitAssetId;
          }
          if (sharedMemberAssetIds != null && nextSharedParentId != null) {
            if (sharedMemberAssetIds.isNotEmpty) {
              throw const Failure(
                FailureCode.validation,
                '当前账户自身为附属卡，不能再绑定其他附属卡',
              );
            }
            // User explicitly unbound all sub-cards before switching this
            // primary card into a supplementary card: clear existing child
            // links first inside the same transaction so topology validation
            // succeeds (rolls back automatically if validation fails).
            await _unbindAllSharedLimitMembersOfPrimaryInTx(assetId);
          }
          await _validateCreditAssetPayloadInTx(
            selfId: assetId,
            creditInfoRaw: creditInfo,
            extraInfoRaw: extraInfo,
            previousPrimaryId: previousPrimaryId,
          );
        }
        final oldCurrency = normalizeCurrency(asset.currency) ?? baseCurrency;
        final nextNormalizedCurrency = normalizeCurrency(currency);
        final nextCurrencyCode = nextNormalizedCurrency ?? baseCurrency;
        if (oldCurrency != nextCurrencyCode) {
          final refReason = await findAssetReferenceReason(
            db,
            assetId,
            preloadedAsset: asset,
          );
          if (refReason != null) {
            throw const Failure(FailureCode.validation, '该账户已有流水或计划关联，不能修改币种');
          }
        }
        final nextIcon = icon ?? asset.icon;
        final nextColor = color == null
            ? asset.color
            : (color.trim().isEmpty ? null : color.trim());
        final nextSubType = subType ?? asset.subType;
        await (db.update(db.assets)..where((t) => t.id.equals(assetId))).write(
          AssetsCompanion(
            name: Value(trimmed),
            icon: Value(nextIcon),
            color: Value(nextColor),
            subType: Value(nextSubType),
            remark: Value(remark),
            groupName: Value(groupName),
            currency: Value(normalizeCurrency(currency)),
            isEffectiveAsset: Value(
              _effectiveFlag(asset.type, countedInNetWorth),
            ),
            initMoneyMinor: limit == null
                ? const Value.absent()
                : Value(limit.storageMinor),
            creditInfo: Value(creditInfo),
            extraInfo: Value(extraInfo),
          ),
        );
        if (asset.type == AssetType.credit &&
            nextSharedParentId == null &&
            sharedMemberAssetIds != null) {
          final updatedPrimary = await _asset(assetId);
          await _applySharedLimitMembersInTx(
            primary: updatedPrimary,
            memberAssetIds: sharedMemberAssetIds,
          );
        }
        if (setAsDefaultAccount != null) {
          await _applyDefaultAccountPreference(
            assetId: assetId,
            type: asset.type,
            status: asset.status,
            setAsDefault: setAsDefaultAccount,
          );
        }
        return '$assetId';
      },
      (_) {},
    );
  }

  /// Atomically updates the set of supplementary credit cards bound to
  /// [primaryAssetId] (`docs/modules/credit-account.md` R6).
  ///
  /// Preserves every card's `init_money_minor`, `balance_minor`, and billing
  /// schedule—only updating `CreditInfo.sharedLimitAssetId`.
  Future<void> updateSharedLimitMembers({
    required String commandId,
    required int primaryAssetId,
    required Set<int> memberAssetIds,
  }) {
    final sortedIds = memberAssetIds.toList()..sort();
    return _command(
      commandId,
      ['update-shared-limit-members-v1', primaryAssetId, sortedIds],
      () async {
        final primary = await _asset(primaryAssetId);
        if (primary.type != AssetType.credit) {
          throw const Failure(FailureCode.validation, '共享额度主卡须为有效的信用账户');
        }
        await _applySharedLimitMembersInTx(
          primary: primary,
          memberAssetIds: memberAssetIds,
        );
        return '$primaryAssetId';
      },
      (_) {},
    );
  }

  /// Reorders the positions occupied by [orderedAssetIds] within the global
  /// `(sort ASC, id ASC)` asset list while keeping all other assets in place,
  /// normalizing `sort` to `0..N-1`.
  Future<void> reorderAssets({
    required String commandId,
    required List<int> orderedAssetIds,
  }) => _command(commandId, ['reorder-assets-v1', orderedAssetIds], () async {
    final seen = <int>{};
    final deduped = <int>[
      for (final id in orderedAssetIds)
        if (seen.add(id)) id,
    ];
    final all =
        await (db.select(db.assets)..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.id),
            ]))
            .get();
    final byId = <int, Asset>{for (final a in all) a.id: a};
    for (final id in deduped) {
      if (!byId.containsKey(id)) {
        throw const Failure(FailureCode.validation, '账户不存在');
      }
    }
    var cursor = 0;
    final reorderedIds = <int>[
      for (final a in all)
        if (seen.contains(a.id)) deduped[cursor++] else a.id,
    ];
    for (var i = 0; i < reorderedIds.length; i++) {
      final asset = byId[reorderedIds[i]]!;
      if (asset.sort != i) {
        await (db.update(db.assets)..where((t) => t.id.equals(asset.id))).write(
          AssetsCompanion(sort: Value(i)),
        );
      }
    }
    return 'ok';
  }, (_) {});

  Future<void> _applyDefaultAccountPreference({
    required int assetId,
    required int type,
    required int status,
    required bool setAsDefault,
  }) async {
    final row = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(prefKeyRecordDiyToolbar))).getSingleOrNull();
    final current = DiyToolbarConfig.decode(row?.value);
    final effectiveSetDefault =
        setAsDefault && status == AssetStatus.active && type != AssetType.debt;
    if (effectiveSetDefault) {
      if (!current.autoSelectDefaultAccount ||
          current.defaultAccountId != assetId) {
        final updated = current.copyWithDefaultAccount(
          autoSelectDefaultAccount: true,
          defaultAccountId: assetId,
        );
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: prefKeyRecordDiyToolbar,
                value: updated.encode(),
              ),
            );
      }
    } else if (current.defaultAccountId == assetId) {
      final cleared = current.copyWithDefaultAccount(
        autoSelectDefaultAccount: false,
        defaultAccountId: noRef,
      );
      await db
          .into(db.preferences)
          .insertOnConflictUpdate(
            PreferencesCompanion.insert(
              key: prefKeyRecordDiyToolbar,
              value: cleared.encode(),
            ),
          );
    }
  }

  Future<void> _clearDefaultAccountIfMatches(int assetId) async {
    final row = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(prefKeyRecordDiyToolbar))).getSingleOrNull();
    if (row == null) return;
    final current = DiyToolbarConfig.decode(row.value);
    if (current.defaultAccountId == assetId) {
      final cleared = current.copyWithDefaultAccount(
        autoSelectDefaultAccount: false,
        defaultAccountId: noRef,
      );
      await db
          .into(db.preferences)
          .insertOnConflictUpdate(
            PreferencesCompanion.insert(
              key: prefKeyRecordDiyToolbar,
              value: cleared.encode(),
            ),
          );
    }
  }

  Future<void> _validateCreditAssetPayloadInTx({
    required int? selfId,
    required String? creditInfoRaw,
    required String? extraInfoRaw,
    required int? previousPrimaryId,
  }) async {
    int? targetPrimaryId;
    if (creditInfoRaw != null && creditInfoRaw.trim().isNotEmpty) {
      final parsedCi = CreditInfo.parse(creditInfoRaw);
      parsedCi.allocationMode;
      targetPrimaryId = parsedCi.sharedLimitAssetId;
    }
    if (extraInfoRaw != null && extraInfoRaw.trim().isNotEmpty) {
      AssetExtra.parse(extraInfoRaw).annualFee;
    }
    if (targetPrimaryId != null) {
      final allAssets = await db.select(db.assets).get();
      validateSharedLimitBinding(
        selfId: selfId,
        targetPrimaryId: targetPrimaryId,
        previousPrimaryId: previousPrimaryId,
        allAssets: <SharedTopologyNode>[
          for (final a in allAssets)
            SharedTopologyNode(
              id: a.id,
              type: a.type,
              status: a.status,
              sharedLimitAssetId: () {
                if (a.creditInfo == null || a.creditInfo!.trim().isEmpty) {
                  return null;
                }
                try {
                  return CreditInfo.parse(a.creditInfo).sharedLimitAssetId;
                } on Failure {
                  return null;
                }
              }(),
            ),
        ],
      );
    }
  }

  int? _safeSharedLimitParentId(String? creditInfoRaw) {
    if (creditInfoRaw == null || creditInfoRaw.trim().isEmpty) return null;
    try {
      return CreditInfo.parse(creditInfoRaw).sharedLimitAssetId;
    } on Failure {
      return null;
    }
  }

  Future<void> _unbindAllSharedLimitMembersOfPrimaryInTx(
    int primaryAssetId,
  ) async {
    final creditRows = await (db.select(
      db.assets,
    )..where((t) => t.type.equals(AssetType.credit))).get();
    for (final row in creditRows) {
      if (row.id == primaryAssetId) continue;
      if (_safeSharedLimitParentId(row.creditInfo) == primaryAssetId) {
        final ci = CreditInfo.parse(row.creditInfo)..sharedLimitAssetId = null;
        await (db.update(db.assets)..where((t) => t.id.equals(row.id))).write(
          AssetsCompanion(creditInfo: Value(ci.encode())),
        );
      }
    }
  }

  Future<void> _applySharedLimitMembersInTx({
    required Asset primary,
    required Set<int> memberAssetIds,
  }) async {
    final allAssets = await db.select(db.assets).get();
    final primaryParentId = _safeSharedLimitParentId(primary.creditInfo);
    validateSharedLimitMemberSelection(
      primaryId: primary.id,
      primaryStatus: primary.status,
      primarySharedParentId: primaryParentId,
      desiredMemberIds: memberAssetIds,
      allAssets: <SharedTopologyNode>[
        for (final a in allAssets)
          SharedTopologyNode(
            id: a.id,
            type: a.type,
            status: a.status,
            sharedLimitAssetId: _safeSharedLimitParentId(a.creditInfo),
          ),
      ],
    );

    for (final a in allAssets) {
      if (a.type != AssetType.credit || a.id == primary.id) continue;
      final currentParent = _safeSharedLimitParentId(a.creditInfo);
      final shouldBind = memberAssetIds.contains(a.id);
      if (currentParent == primary.id && !shouldBind) {
        final ci = CreditInfo.parse(a.creditInfo)..sharedLimitAssetId = null;
        await (db.update(db.assets)..where((t) => t.id.equals(a.id))).write(
          AssetsCompanion(creditInfo: Value(ci.encode())),
        );
      } else if (shouldBind && currentParent != primary.id) {
        final ci = CreditInfo.parse(a.creditInfo)
          ..sharedLimitAssetId = primary.id;
        await (db.update(db.assets)..where((t) => t.id.equals(a.id))).write(
          AssetsCompanion(creditInfo: Value(ci.encode())),
        );
      }
    }
  }

  /// Sets `asset.status` (0 active / 1 hidden / 2 settled).
  Future<void> setAssetStatus({
    required String commandId,
    required int assetId,
    required int status,
  }) => _command(commandId, ['set-asset-status-v1', assetId, status], () async {
    final asset = await _asset(assetId);
    if (!const {
      AssetStatus.active,
      AssetStatus.hidden,
      AssetStatus.settled,
    }.contains(status)) {
      throw const Failure(FailureCode.validation, '账户状态无效');
    }
    if (status == AssetStatus.active && asset.type == AssetType.credit) {
      int? primaryId;
      try {
        primaryId = CreditInfo.parse(asset.creditInfo).sharedLimitAssetId;
      } on Failure {
        primaryId = null;
      }
      if (primaryId != null && primaryId > 0 && primaryId != assetId) {
        final primary = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(primaryId!))).getSingleOrNull();
        if (primary != null &&
            primary.type == AssetType.credit &&
            primary.status != AssetStatus.active) {
          throw const Failure(
            FailureCode.validation,
            '该附属卡绑定的共享额度主卡已隐藏或已结清，请先恢复主卡或解绑共享额度',
          );
        }
      }
    }
    if (status != AssetStatus.active && asset.type == AssetType.credit) {
      final activeCreditPeers =
          await (db.select(db.assets)..where(
                (t) =>
                    t.type.equals(AssetType.credit) &
                    t.status.equals(AssetStatus.active) &
                    t.id.isNotValue(assetId),
              ))
              .get();
      for (final other in activeCreditPeers) {
        try {
          if (CreditInfo.parse(other.creditInfo).sharedLimitAssetId ==
              assetId) {
            throw const Failure(
              FailureCode.validation,
              '该主卡下仍有使用中的共享额度附属卡，请先解绑或归档附属卡',
            );
          }
        } on Failure catch (e) {
          if (e.code == FailureCode.validation) rethrow;
        }
      }
    }
    await (db.update(db.assets)..where((t) => t.id.equals(assetId))).write(
      AssetsCompanion(status: Value(status)),
    );
    if (status != AssetStatus.active) {
      await _clearDefaultAccountIfMatches(assetId);
    }
    return '$assetId';
  }, (_) {});

  /// Deletes an account that no bill or plan references (otherwise hide it
  /// instead, so history keeps its account name).
  Future<void> deleteAsset({required String commandId, required int assetId}) =>
      _command(commandId, ['delete-asset-v1', assetId], () async {
        final asset = await _asset(assetId);
        final reason = await findAssetReferenceReason(
          db,
          assetId,
          preloadedAsset: asset,
        );
        if (reason != null) {
          throw Failure(FailureCode.validation, reason);
        }

        await _cleanDanglingAssetReferencesInTx(assetId);
        await (db.delete(
          db.assetBooks,
        )..where((t) => t.assetId.equals(assetId))).go();
        await (db.delete(db.assets)..where((t) => t.id.equals(assetId))).go();
        await _clearDefaultAccountIfMatches(assetId);
        await removeDeletedAssetFromDisplayPrefs(db, assetId);
        return '$assetId';
      }, (_) {});

  String _assetName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.length > 50) {
      throw const Failure(FailureCode.validation, '账户名称须为 1–50 字');
    }
    return trimmed;
  }

  // Inclusion flag: 1 = counted, inverted for type 4 (ledger-catalog §3).
  int _effectiveFlag(int type, bool counted) =>
      type == AssetType.debt ? (counted ? 0 : 1) : (counted ? 1 : 0);

  /// Sets an account to [target] by writing a type=4 balance-change record.
  Future<String?> adjustBalance({
    required String commandId,
    required int assetId,
    required Money target,
    required int bookId,
    String remark = '',
    int? recordTime,
  }) => _command<String?>(
    commandId,
    [
      'adjust-balance-v1',
      assetId,
      target.toJson(),
      bookId,
      remark,
      if (recordTime != null) recordTime,
    ],
    () async {
      final asset = await _asset(assetId);
      if (asset.type == AssetType.debt) {
        throw const Failure(FailureCode.validation, '借贷账户不支持直接余额变更');
      }
      final diff = target.storageMinor - asset.balanceMinor;
      if (diff == BigInt.zero) return '';
      final ac = normalizeCurrency(asset.currency) ?? baseCurrency;
      String? extraEncoded;
      if (ac != baseCurrency) {
        final rates = await _loadRates();
        final snap = billSnapshot(
          source: ac,
          sourceMinor: diff,
          account: ac,
          assetMinor: diff,
          rates: rates,
          strict: true,
        );
        extraEncoded = (RecordExtra()..currency = snap).encode();
      }
      final id = _uuid.v4();
      final now = _now();
      final row = RecordsCompanion(
        recordId: Value(id),
        type: const Value(RecordType.balanceAdjust),
        moneyMinor: Value(diff),
        remark: Value(remark),
        recordTime: Value(recordTime ?? now),
        fromAssetId: Value(assetId),
        accountBookId: Value(bookId),
        extraInfo: Value(extraEncoded),
        createDate: Value(now),
      );
      await _applyNet(netEffects(after: [_factsOfCompanion(row)]));
      await db.into(db.records).insert(row);
      return id;
    },
    (id) => id.isEmpty ? null : id,
  );

  /// Updates an existing standalone `type = 4` (`RecordType.balanceAdjust`)
  /// record in one atomic transaction (`docs/modules/core-ledger-flow.md` R7).
  ///
  /// - Supports both [BalanceAdjustEditMode.targetBalance] (recalculating
  ///   `newDiffMinor` from `B_before(recordTime)` under the exact
  ///   `(record_time DESC, record_id DESC)` reconciliation order) and
  ///   [BalanceAdjustEditMode.signedDelta].
  /// - Blocks fixed-deposit Mode B1 linked adjustments (`adjust_record_id`),
  ///   savings-plan links, installment records, debt accounts, and `0` delta.
  /// - Preserves foreign-currency `extra_info.curr` on non-amount edits so
  ///   exchange-rate changes never drift historical `curr.bm`, and recomputes
  ///   signed `billSnapshot` when `newDiffMinor != old.moneyMinor`.
  Future<String> updateBalanceAdjustment({
    required String commandId,
    required String recordId,
    required BalanceAdjustEditMode mode,
    Money? targetBalance,
    Money? signedDelta,
    required int recordTime,
    String remark = '',
    int? bookId,
    List<String>? tagIds,
    bool? excludeBudget,
    bool? excludeExIn,
  }) => _command(
    commandId,
    [
      'update-balance-adjust-v1',
      recordId,
      mode.name,
      targetBalance?.toJson(),
      signedDelta?.toJson(),
      recordTime,
      remark,
      bookId,
      tagIds,
      excludeBudget,
      excludeExIn,
    ],
    () async {
      if (recordTime.abs() > 8640000000000000) {
        throw const Failure(FailureCode.validation, '记账时间超出有效范围');
      }
      if (remark.length > 2000) {
        throw const Failure(FailureCode.validation, '备注过长');
      }
      switch (mode) {
        case BalanceAdjustEditMode.targetBalance:
          if (targetBalance == null) {
            throw const Failure(FailureCode.validation, '请填写调整后的余额');
          }
          if (targetBalance.scale != Money.ledgerScale) {
            throw const Failure(FailureCode.scaleMismatch, '金额须为两位小数');
          }
        case BalanceAdjustEditMode.signedDelta:
          if (signedDelta == null) {
            throw const Failure(FailureCode.validation, '请填写变更差额');
          }
          if (signedDelta.scale != Money.ledgerScale) {
            throw const Failure(FailureCode.scaleMismatch, '金额须为两位小数');
          }
      }

      final old = await _liveRecord(recordId);
      if (old.type != RecordType.balanceAdjust) {
        throw const Failure(FailureCode.validation, '该记录不是余额变更流水');
      }
      if (isInstallmentGeneratedRecord(old.installment)) {
        throw const Failure(FailureCode.validation, '分期生成的账单不支持直接编辑，请前往分期详情管理');
      }
      if (await findSavingsPlanIdForRecord(db, old.recordId) != null) {
        throw const Failure(
          FailureCode.validation,
          '存钱计划生成的转账账单不支持直接编辑，请前往存钱计划管理',
        );
      }
      if (await findFixedDepositHostForRecord(db, old.recordId) != null) {
        throw const Failure(
          FailureCode.validation,
          '定期存款关联账单不支持直接编辑，请前往定期存款管理',
        );
      }

      final assetId = effectiveBalanceAdjustAssetId(
        old.fromAssetId,
        old.assetId,
      );
      if (assetId == noRef || assetId <= 0) {
        throw const Failure(FailureCode.validation, '余额变更记录缺少关联账户');
      }
      final asset = await _asset(assetId);
      if (asset.type == AssetType.debt) {
        throw const Failure(FailureCode.validation, '借贷账户不支持直接余额变更');
      }

      final targetBookId = bookId ?? old.accountBookId;
      final book = await (db.select(
        db.accountBooks,
      )..where((t) => t.id.equals(targetBookId))).getSingleOrNull();
      if (book == null) {
        throw const Failure(FailureCode.validation, '账本不存在');
      }
      if (targetBookId != old.accountBookId &&
          !await isAssetVisibleInBook(db, assetId, targetBookId)) {
        throw const Failure(FailureCode.validation, '所选账户未绑定到目标账本');
      }
      if (tagIds != null) {
        await _validateTags(tagIds);
      }

      final BigInt newDiffMinor;
      if (mode == BalanceAdjustEditMode.targetBalance) {
        final liveRows =
            await (db.select(db.records)..where(
                  (t) =>
                      t.assetId.equals(assetId) |
                      t.fromAssetId.equals(assetId) |
                      t.toAssetId.equals(assetId),
                ))
                .get();
        final reconRecords = <ReconRecord>[
          for (final r in liveRows)
            ReconRecord(
              id: r.recordId,
              type: r.type,
              subType: r.subType,
              moneyMinor: r.moneyMinor,
              discountMinor: r.discountMinor,
              recordTime: r.recordTime,
              assetId: r.assetId,
              fromAssetId: r.fromAssetId,
              toAssetId: r.toAssetId,
              currency: RecordExtra.parse(r.extraInfo).currency,
            ),
        ];
        final evaluated = evaluateBalanceAdjustEdit(
          accountId: assetId,
          accountCurrency: asset.currency,
          fixedDepositInfo: asset.fixedDepositInfo,
          currentAssetBalanceMinor: asset.balanceMinor,
          editingRecordId: old.recordId,
          oldDiffMinor: old.moneyMinor,
          targetRecordTimeMs: recordTime,
          accountRecords: reconRecords,
          mode: BalanceAdjustEditMode.targetBalance,
          targetBalanceMinor: targetBalance!.storageMinor,
        );
        newDiffMinor = evaluated.newDiffMinor;
      } else {
        newDiffMinor = signedDelta!.storageMinor;
      }

      if (newDiffMinor == BigInt.zero) {
        throw const Failure(
          FailureCode.validation,
          '变更差额不能为 0，若无需此次平账可直接删除该记录',
        );
      }
      if (newDiffMinor.abs() > maxKeypadAmountMinor) {
        throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
      }

      final ac = normalizeCurrency(asset.currency) ?? baseCurrency;
      final extra = RecordExtra.parse(old.extraInfo);
      final oldSnap = extra.currency;
      if (ac == baseCurrency) {
        extra.currency = null;
      } else if (newDiffMinor == old.moneyMinor &&
          oldSnap != null &&
          oldSnap.isValid &&
          normalizeCurrency(oldSnap.assetCode) == ac &&
          normalizeCurrency(oldSnap.sourceCode) == ac) {
        // Preserve historical currency snapshot on time/remark/tag-only edits.
      } else {
        final rates = await _loadRates();
        extra.currency = billSnapshot(
          source: ac,
          sourceMinor: newDiffMinor,
          account: ac,
          assetMinor: newDiffMinor,
          rates: rates,
          strict: true,
        );
      }

      final updatedCompanion = RecordsCompanion(
        type: const Value(RecordType.balanceAdjust),
        subType: Value(old.subType),
        moneyMinor: Value(newDiffMinor),
        remark: Value(remark),
        recordTime: Value(recordTime),
        recordCatId: const Value(noRef),
        assetId: const Value(noRef),
        fromAssetId: Value(assetId),
        toAssetId: const Value(noRef),
        accountBookId: Value(targetBookId),
        excludeBudget: Value(excludeBudget ?? old.excludeBudget),
        excludeExIn: Value(excludeExIn ?? old.excludeExIn),
        extraInfo: Value(extra.encode()),
      );

      final afterFact = _factsOfCompanion(updatedCompanion);
      await _applyNet(netEffects(before: [factsOf(old)], after: [afterFact]));
      await _touchAssets([afterFact]);
      await (db.update(
        db.records,
      )..where((t) => t.recordId.equals(old.recordId))).write(updatedCompanion);

      if (tagIds != null) {
        final cleanedTags = <String>[
          for (final t in tagIds)
            if (t.trim().isNotEmpty) t.trim(),
        ];
        await _replaceTags(old.recordId, cleanedTags);
      }
      return old.recordId;
    },
    (id) => id,
  );

  /// Adds a refund to an expense/income/reimbursable bill (ledger-catalog §1/§4):
  /// a child bill of the same direction with negative money, linked both ways.
  Future<String> addRefund({
    required String commandId,
    required String originId,
    required Money amount,
    required int assetId,
    required int recordTime,
    String remark = '',
  }) => _command(
    commandId,
    ['add-refund-v1', originId, amount.toJson(), assetId, recordTime, remark],
    () async {
      final origin = await _liveRecord(originId);
      if (!const {
            RecordType.expense,
            RecordType.income,
            RecordType.reimbursable,
          }.contains(origin.type) ||
          _isLinkedChild(origin)) {
        throw const Failure(FailureCode.validation, '这笔账单不能退款');
      }
      if (origin.moneyMinor <= BigInt.zero) {
        throw const Failure(FailureCode.validation, '负额冲减账单不支持添加退款');
      }
      if (isInstallmentGeneratedRecord(origin.installment)) {
        throw const Failure(FailureCode.validation, '分期生成的账单不支持添加退款');
      }
      if (isAdvanceSettlementChildRecord(RecordExtra.parse(origin.extraInfo))) {
        throw const Failure(FailureCode.validation, '预收/预支结算生成的账单不支持添加退款');
      }
      if (await findSavingsPlanIdForRecord(db, origin.recordId) != null ||
          await findFixedDepositHostForRecord(db, origin.recordId) != null) {
        throw const Failure(FailureCode.validation, '计划关联账单不支持添加退款');
      }
      if (amount.units <= BigInt.zero) {
        throw const Failure(FailureCode.validation, '退款金额须大于 0');
      }
      if (amount.storageMinor > maxKeypadAmountMinor) {
        throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
      }
      final originCurrency = await _recordAccountCurrency(origin);
      if (assetId != noRef) {
        final targetAsset = await _fundingAsset(
          assetId,
          requireActive: true,
          bookId: origin.accountBookId,
        );
        final targetCurrency =
            normalizeCurrency(targetAsset.currency) ?? baseCurrency;
        if (targetCurrency != originCurrency) {
          throw Failure(
            FailureCode.validation,
            '退款账户币种（$targetCurrency）须与原账单账户币种（$originCurrency）一致',
          );
        }
      }

      // docs/modules/core-ledger-flow.md R4, R5 & P1-4: Attach signed FX snapshot on foreign-currency refund child
      // and populate LinkedBill foreign currency fields anchored to origin's
      // historical base rate with 100% tail cap.
      final originSnap = RecordExtra.parse(origin.extraInfo).currency;
      final originSourceCode = (originSnap != null && originSnap.isValid)
          ? (normalizeCurrency(originSnap.sourceCode) ?? originCurrency)
          : originCurrency;
      final rel = RecordRelations.parse(origin.relInfo);
      CurrencySnapshot? childSnap;
      BigInt? linkedBaseAmount;
      if (originCurrency != baseCurrency ||
          originSourceCode != originCurrency) {
        final rates = await _loadRates();
        var childSourceMinor = -amount.storageMinor;
        if (originSourceCode != originCurrency &&
            originSnap != null &&
            originSnap.isValid) {
          final origAssetAbs = (originSnap.assetNet ?? origin.moneyMinor).abs();
          final origDisc =
              (origin.discountMinor != null &&
                  origin.discountMinor! > BigInt.zero)
              ? origin.discountMinor!
              : BigInt.zero;
          final origGrossAbs = originSnap.sourceGross.abs();
          final origNetSource = origGrossAbs > origDisc
              ? origGrossAbs - origDisc
              : origGrossAbs;
          final scaledSource = origAssetAbs > BigInt.zero
              ? divideRounded(
                  origNetSource * amount.storageMinor,
                  origAssetAbs,
                  RoundingMode.halfUp,
                )
              : amount.storageMinor;
          childSourceMinor = -scaledSource;
        }
        linkedBaseAmount = _computeOriginAnchoredChildBaseMinor(
          origin: origin,
          originCurrency: originCurrency,
          originSnap: originSnap,
          existingRel: rel,
          childAssetMinor: amount.storageMinor,
          rates: rates,
        );
        childSnap = CurrencySnapshot(
          sourceCode: originSourceCode,
          sourceGross: childSourceMinor,
          assetCode: originCurrency,
          assetNet: -amount.storageMinor,
          baseCode: baseCurrency,
          baseAmount: -linkedBaseAmount,
        );
      }
      final childExtra = childSnap == null
          ? null
          : (RecordExtra()..currency = childSnap).encode();

      final childId = _uuid.v4();
      final row = RecordsCompanion(
        recordId: Value(childId),
        type: Value(
          origin.type == RecordType.income
              ? RecordType.income
              : RecordType.expense,
        ),
        moneyMinor: Value(-amount.storageMinor),
        remark: Value(remark),
        recordTime: Value(recordTime),
        recordCatId: Value(origin.recordCatId),
        assetId: Value(assetId),
        accountBookId: Value(origin.accountBookId),
        excludeBudget: Value(origin.excludeBudget),
        excludeExIn: Value(origin.excludeExIn),
        extraInfo: Value(childExtra),
        relInfo: Value(
          (RecordRelations()..refunds = BillLinks(originId: originId)).encode(),
        ),
        createDate: Value(_now()),
      );
      await _applyNet(netEffects(after: [_factsOfCompanion(row)]));
      await _touchAssets([_factsOfCompanion(row)]);
      await db.into(db.records).insert(row);
      final links = rel.refunds ?? const BillLinks();
      rel.refunds = BillLinks(
        children: [
          ...links.children,
          LinkedBill(
            billId: childId,
            amount: amount.storageMinor,
            assetCode: childSnap?.assetCode,
            assetAmount: childSnap?.assetNet?.abs(),
            baseCode: childSnap?.baseCode,
            baseAmount: linkedBaseAmount,
          ),
        ],
        originId: links.originId,
      );
      await _writeRelations(originId, rel);
      return childId;
    },
    (id) => id,
  );

  /// Records money received for a reimbursable (type 3) bill: a type 15 bill
  /// on the receiving account, linked both ways (ledger-catalog §1).
  Future<String> addReimbursement({
    required String commandId,
    required String originId,
    required Money amount,
    required int assetId,
    required int recordTime,
    String remark = '',
  }) => _command(
    commandId,
    [
      'add-reimbursement-v1',
      originId,
      amount.toJson(),
      assetId,
      recordTime,
      remark,
    ],
    () => _addSingleReimbursementInTx(
      originId: originId,
      amount: amount,
      assetId: assetId,
      recordTime: recordTime,
      remark: remark,
    ),
    (id) => id,
  );

  /// Atomically records reimbursement receipts for multiple reimbursable bills
  /// in a single SQLite transaction and idempotency scope (`P-07`).
  Future<List<String>> addReimbursementsBatch({
    required String commandId,
    required List<({String originId, Money amount})> items,
    required int assetId,
    required int recordTime,
    String remark = '',
  }) => _command(
    commandId,
    [
      'add-reimbursement-batch-v1',
      [
        for (final item in items) [item.originId, item.amount.toJson()],
      ],
      assetId,
      recordTime,
      remark,
    ],
    () async {
      if (items.isEmpty) {
        throw const Failure(FailureCode.validation, '请至少选择一笔待报销账单');
      }
      String? batchOriginCurrency;
      for (final item in items) {
        final origin = await _liveRecord(item.originId);
        final ccy = await _recordAccountCurrency(origin);
        if (batchOriginCurrency == null) {
          batchOriginCurrency = ccy;
        } else if (batchOriginCurrency != ccy) {
          throw Failure(
            FailureCode.validation,
            '不同币种的报销账单（$batchOriginCurrency 与 $ccy）不能合并报销，请分币种操作',
          );
        }
      }
      final createdIds = <String>[];
      for (final item in items) {
        final id = await _addSingleReimbursementInTx(
          originId: item.originId,
          amount: item.amount,
          assetId: assetId,
          recordTime: recordTime,
          remark: remark,
        );
        createdIds.add(id);
      }
      return jsonEncode(createdIds);
    },
    (raw) => (jsonDecode(raw) as List<Object?>).cast<String>(),
  );

  Future<String> _addSingleReimbursementInTx({
    required String originId,
    required Money amount,
    required int assetId,
    required int recordTime,
    required String remark,
  }) async {
    final origin = await _liveRecord(originId);
    if (origin.type != RecordType.reimbursable) {
      throw const Failure(FailureCode.validation, '只有报销账单可以登记报销款');
    }
    if (amount.units <= BigInt.zero) {
      throw const Failure(FailureCode.validation, '报销金额须大于 0');
    }
    if (amount.storageMinor > maxKeypadAmountMinor) {
      throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
    }
    final originCurrency = await _recordAccountCurrency(origin);
    if (assetId != noRef) {
      final targetAsset = await _fundingAsset(
        assetId,
        requireActive: true,
        bookId: origin.accountBookId,
      );
      final targetCurrency =
          normalizeCurrency(targetAsset.currency) ?? baseCurrency;
      if (targetCurrency != originCurrency) {
        throw Failure(
          FailureCode.validation,
          '报销入账账户币种（$targetCurrency）须与原账单账户币种（$originCurrency）一致',
        );
      }
    }

    // docs/modules/core-ledger-flow.md R4, R5 & P1-4: Attach FX snapshot on foreign-currency reimbursement receipt
    // and populate LinkedBill foreign currency fields anchored to origin's
    // historical base rate with 100% tail cap.
    final originSnap = RecordExtra.parse(origin.extraInfo).currency;
    final rel = RecordRelations.parse(origin.relInfo);
    CurrencySnapshot? childSnap;
    BigInt? linkedBaseAmount;
    if (originCurrency != baseCurrency) {
      final rates = await _loadRates();
      linkedBaseAmount = _computeOriginAnchoredChildBaseMinor(
        origin: origin,
        originCurrency: originCurrency,
        originSnap: originSnap,
        existingRel: rel,
        childAssetMinor: amount.storageMinor,
        rates: rates,
      );
      childSnap = CurrencySnapshot(
        sourceCode: originCurrency,
        sourceGross: amount.storageMinor,
        assetCode: originCurrency,
        assetNet: amount.storageMinor,
        baseCode: baseCurrency,
        baseAmount: linkedBaseAmount,
      );
    }
    final childExtra = childSnap == null
        ? null
        : (RecordExtra()..currency = childSnap).encode();

    // A receipt dated before the original bill is clamped to origin + 1 ms.
    final time = recordTime <= origin.recordTime
        ? origin.recordTime + 1
        : recordTime;
    final childId = _uuid.v4();
    final row = RecordsCompanion(
      recordId: Value(childId),
      type: const Value(RecordType.reimburseReceipt),
      subType: const Value(RecordDirection.income),
      moneyMinor: Value(amount.storageMinor),
      remark: Value(remark),
      recordTime: Value(time),
      recordCatId: Value(origin.recordCatId),
      assetId: Value(assetId),
      accountBookId: Value(origin.accountBookId),
      excludeBudget: Value(origin.excludeBudget),
      excludeExIn: Value(origin.excludeExIn),
      extraInfo: Value(childExtra),
      relInfo: Value(
        (RecordRelations()..reimbursements = BillLinks(originId: originId))
            .encode(),
      ),
      createDate: Value(_now()),
    );
    await _applyNet(netEffects(after: [_factsOfCompanion(row)]));
    await _touchAssets([_factsOfCompanion(row)]);
    await db.into(db.records).insert(row);
    final links = rel.reimbursements ?? const BillLinks();
    rel.reimbursements = BillLinks(
      children: [
        ...links.children,
        LinkedBill(
          billId: childId,
          amount: amount.storageMinor,
          assetCode: childSnap?.assetCode,
          assetAmount: childSnap?.assetNet,
          baseCode: childSnap?.baseCode,
          baseAmount: linkedBaseAmount,
        ),
      ],
      originId: links.originId,
    );
    await _writeRelations(originId, rel);
    return childId;
  }

  /// Settles a pending advance bill (`type=9` 预收 -> `type=1` 收入,
  /// `type=16` 预支 -> `type=0` 支出) onto [assetId] at [recordTime].
  Future<String> settleAdvance({
    required String commandId,
    required String originId,
    required Money amount,
    required int assetId,
    required int recordTime,
    bool finish = true,
    String? remark,
  }) => _command(
    commandId,
    [
      'settle-advance-v1',
      originId,
      amount.toJson(),
      assetId,
      recordTime,
      finish,
      remark?.trim() ?? '',
    ],
    () async {
      final origin = await _liveRecord(originId);
      if (origin.type != RecordType.advanceIncome &&
          origin.type != RecordType.advanceExpense) {
        throw const Failure(FailureCode.validation, '只有预收/预支账单可以结算');
      }
      final originExtra = RecordExtra.parse(origin.extraInfo);
      if (originExtra.advance != null) {
        throw const Failure(FailureCode.validation, '该预收/预支已结算');
      }
      if (amount.units <= BigInt.zero) {
        throw const Failure(FailureCode.validation, '结算金额须大于 0');
      }
      if (amount.storageMinor > maxKeypadAmountMinor) {
        throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
      }
      final originCurrency = await _recordAccountCurrency(origin);
      if (assetId != noRef) {
        final targetAsset = await _fundingAsset(
          assetId,
          requireActive: true,
          bookId: origin.accountBookId,
        );
        final targetCurrency =
            normalizeCurrency(targetAsset.currency) ?? baseCurrency;
        if (targetCurrency != originCurrency) {
          throw Failure(
            FailureCode.validation,
            '结算账户币种（$targetCurrency）须与原预收/预支账户币种（$originCurrency）一致',
          );
        }
      }

      // docs/modules/core-ledger-flow.md R4, R5: Attach FX snapshot on foreign-currency settled bill and scale
      // remaining FX snapshot on partial settlement.
      CurrencySnapshot? settledSnap;
      RateTable? rates;
      if (originCurrency != baseCurrency || originExtra.currency != null) {
        rates = await _loadRates();
      }
      if (originCurrency != baseCurrency) {
        settledSnap = billSnapshot(
          source: originCurrency,
          sourceMinor: amount.storageMinor,
          account: originCurrency,
          assetMinor: amount.storageMinor,
          rates: rates!,
          strict: true,
        );
      }

      final settledType = origin.type == RecordType.advanceIncome
          ? RecordType.income
          : RecordType.expense;
      final settledId = _uuid.v4();
      final isPartial = !finish && amount.storageMinor < origin.moneyMinor;

      final settledExtra = RecordExtra()
        ..currency = settledSnap
        ..advance = AdvanceBillInfo(
          advanceDate: origin.recordTime,
          advanceMoney: origin.moneyMinor,
          advanceDiffMoney: isPartial
              ? BigInt.zero
              : amount.storageMinor - origin.moneyMinor,
          partialInclude: isPartial,
        );
      settledExtra.raw['adbi_origin_id'] = originId;

      if (isPartial) {
        final remaining = origin.moneyMinor - amount.storageMinor;
        settledExtra.raw['adbi_partial_deducted'] = amount.storageMinor
            .toString();
        final origSnap = originExtra.currency;
        if (origSnap != null && origSnap.isValid) {
          final origAsset = origSnap.assetNet ?? origin.moneyMinor;
          final newSourceGross = origAsset > BigInt.zero
              ? divideRounded(
                  origSnap.sourceGross * remaining,
                  origAsset,
                  RoundingMode.halfUp,
                )
              : remaining;
          final deductedSource = origSnap.sourceGross - newSourceGross;
          final settledBase =
              settledSnap?.baseAmount ??
              rates!.convert(amount.storageMinor, originCurrency, baseCurrency);
          final origBase = origSnap.baseAmount ?? BigInt.zero;
          final proRataBase = origAsset > BigInt.zero
              ? divideRounded(
                  origBase * remaining,
                  origAsset,
                  RoundingMode.halfUp,
                )
              : BigInt.zero;
          final minRemainingBase =
              remaining > BigInt.zero && origBase > BigInt.zero
              ? (proRataBase > BigInt.zero ? proRataBase : BigInt.one)
              : BigInt.zero;
          final rawDiffBase = origBase - settledBase;
          final newBase = rawDiffBase >= minRemainingBase
              ? rawDiffBase
              : (minRemainingBase <= origBase ? minRemainingBase : origBase);
          final deductedBase = origBase - newBase;
          settledExtra.raw['adbi_partial_source'] = deductedSource.toString();
          settledExtra.raw['adbi_partial_base'] = deductedBase.toString();
          originExtra.currency = CurrencySnapshot(
            sourceCode: origSnap.sourceCode,
            sourceGross: newSourceGross,
            assetCode: origSnap.assetCode,
            assetNet: remaining,
            baseCode: origSnap.baseCode,
            baseAmount: newBase,
          );
        }
      }

      final settledRow = RecordsCompanion(
        recordId: Value(settledId),
        type: Value(settledType),
        moneyMinor: Value(amount.storageMinor),
        remark: Value(
          (remark == null || remark.trim().isEmpty)
              ? origin.remark
              : remark.trim(),
        ),
        recordTime: Value(recordTime),
        recordCatId: Value(origin.recordCatId),
        assetId: Value(assetId),
        accountBookId: Value(origin.accountBookId),
        excludeBudget: Value(origin.excludeBudget),
        excludeExIn: Value(origin.excludeExIn),
        extraInfo: Value(settledExtra.encode()),
        createDate: Value(_now()),
      );

      await _applyNet(netEffects(after: [_factsOfCompanion(settledRow)]));
      await _touchAssets([_factsOfCompanion(settledRow)]);
      await db.into(db.records).insert(settledRow);

      final originTags = await (db.select(
        db.tagRecords,
      )..where((t) => t.recordId.equals(originId))).get();
      if (originTags.isNotEmpty) {
        await _replaceTags(
          settledId,
          originTags.map((t) => t.tagId).toList(growable: false),
        );
      }

      if (isPartial) {
        final remaining = origin.moneyMinor - amount.storageMinor;
        await (db.update(
          db.records,
        )..where((t) => t.recordId.equals(originId))).write(
          RecordsCompanion(
            moneyMinor: Value(remaining),
            extraInfo: Value(originExtra.encode()),
          ),
        );
      } else {
        originExtra.advance = AdvanceBillInfo(
          advanceDate: recordTime,
          advanceMoney: origin.moneyMinor,
          advanceDiffMoney: amount.storageMinor - origin.moneyMinor,
          partialInclude: false,
        );
        originExtra.raw['adbi_settled_id'] = settledId;
        await (db.update(
          db.records,
        )..where((t) => t.recordId.equals(originId))).write(
          RecordsCompanion(
            subType: const Value(RecordDirection.none),
            extraInfo: Value(originExtra.encode()),
          ),
        );
      }
      return settledId;
    },
    (id) => id,
  );

  // ---- helpers ----

  bool _isLinkedChild(LedgerRecord r) {
    final rel = RecordRelations.parse(r.relInfo);
    bool has(String? id) => id != null && id.trim().isNotEmpty;
    return has(rel.refunds?.originId) || has(rel.reimbursements?.originId);
  }

  Iterable<String> _childIds(RecordRelations rel) => [
    for (final c in rel.refunds?.children ?? const <LinkedBill>[]) c.billId,
    for (final c in rel.reimbursements?.children ?? const <LinkedBill>[])
      c.billId,
  ];

  Future<void> _writeRelations(String recordId, RecordRelations rel) =>
      (db.update(db.records)..where((t) => t.recordId.equals(recordId))).write(
        RecordsCompanion(relInfo: Value(rel.encode())),
      );

  Future<void> _unlinkFromOrigin(LedgerRecord child) async {
    final childRel = RecordRelations.parse(child.relInfo);
    final originId =
        childRel.refunds?.originId ?? childRel.reimbursements?.originId;
    if (originId == null) return;
    await unlinkAndReanchorSurvivingOrigin(
      db,
      originId: originId,
      deletedChildIds: <String>{child.recordId},
    );
  }

  Future<void> _unlinkFeeFromTransfer(LedgerRecord feeChild) async {
    final feeLink = RecordRelations.parse(feeChild.relInfo).transferFee;
    final parentId = feeLink?.parentId.trim();
    if (parentId == null || parentId.isEmpty) return;
    final parent = await (db.select(
      db.records,
    )..where((t) => t.recordId.equals(parentId))).getSingleOrNull();
    if (parent == null) return;
    final parentRel = RecordRelations.parse(parent.relInfo);
    if (parentRel.transferFee != null) {
      parentRel.transferFee = null;
      await _writeRelations(parentId, parentRel);
    }
  }

  Future<RateTable> _loadRates() async {
    final rows = await db.select(db.currencies).get();
    return RateTable.usable([
      for (final c in rows) (code: c.code, rateToAnchor: c.rateToAnchor),
    ]);
  }

  Future<String> _currencyOfAsset(int assetId) async {
    if (assetId == noRef) return baseCurrency;
    final asset = await (db.select(
      db.assets,
    )..where((t) => t.id.equals(assetId))).getSingleOrNull();
    return normalizeCurrency(asset?.currency) ?? baseCurrency;
  }

  Future<String> _recordAccountCurrency(LedgerRecord r) =>
      resolveRecordAccountCurrencyInDb(db, r);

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

  Future<void> _validateTags(List<String> tagIds) async {
    final cleaned = <String>{
      for (final t in tagIds)
        if (t.trim().isNotEmpty) t.trim(),
    };
    if (cleaned.isEmpty) return;
    final existing = await (db.select(
      db.tags,
    )..where((t) => t.tagId.isIn(cleaned))).get();
    if (existing.length != cleaned.length) {
      throw const Failure(FailureCode.validation, '所选标签不存在或已删除');
    }
    if (existing.any((t) => t.parent == 1)) {
      throw const Failure(FailureCode.validation, '不能直接绑定标签组，请选择具体标签');
    }
  }

  Future<void> _validate(RecordDraft d, {LedgerRecord? old}) async {
    if (d.recordTime.abs() > 8640000000000000) {
      throw const Failure(FailureCode.validation, '记账时间超出有效范围');
    }
    if (d.money.scale != Money.ledgerScale) {
      throw const Failure(FailureCode.scaleMismatch, '金额须为两位小数');
    }
    if (d.money.storageMinor > maxKeypadAmountMinor) {
      throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
    }
    final snap = d.extra.currency;
    if (snap != null && snap.isValid) {
      if (snap.sourceGross.abs() > maxKeypadAmountMinor ||
          (snap.assetNet != null &&
              snap.assetNet!.abs() > maxKeypadAmountMinor)) {
        throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
      }
    }
    if (d.remark.length > 2000) {
      throw const Failure(FailureCode.validation, '备注过长');
    }
    final book = await (db.select(
      db.accountBooks,
    )..where((t) => t.id.equals(d.bookId))).getSingleOrNull();
    if (book == null) throw const Failure(FailureCode.validation, '账本不存在');

    await _validateTags(d.tagIds);

    final preservedAssetIds = <int>{
      if (old != null) ...[
        if (old.assetId != noRef) old.assetId,
        if (old.fromAssetId != noRef) old.fromAssetId,
        if (old.toAssetId != noRef) old.toAssetId,
      ],
    };

    Future<void> checkAccount(
      int id, {
      required bool requiredSelection,
      required String label,
    }) async {
      if (id == noRef) {
        if (requiredSelection) {
          throw Failure(FailureCode.validation, '请选择$label');
        }
        return;
      }
      final keptHistorical =
          old != null &&
          old.accountBookId == d.bookId &&
          preservedAssetIds.contains(id);
      await _fundingAsset(
        id,
        requireActive: !keptHistorical,
        bookId: keptHistorical ? null : d.bookId,
      );
    }

    switch (d.type) {
      case RecordType.reimbursable:
        if (d.money.units <= BigInt.zero) {
          throw const Failure(FailureCode.validation, '报销金额须大于 0');
        }
        if (d.discount != null && !d.discount!.isZero) {
          throw const Failure(FailureCode.validation, '报销账单不支持设置优惠');
        }
        if (d.fee != null && !d.fee!.isZero) {
          throw const Failure(FailureCode.validation, '仅转账账单支持设置手续费');
        }
        final cat = await (db.select(
          db.recordCategories,
        )..where((t) => t.id.equals(d.categoryId))).getSingleOrNull();
        if (cat == null ||
            cat.type != RecordType.expense ||
            cat.accountBookId != d.bookId) {
          throw const Failure(FailureCode.validation, '请选择当前账本的支出分类');
        }
        await checkAccount(
          effectiveReimburseAssetId(d.fromAssetId, d.assetId),
          requiredSelection: false,
          label: '垫付账户',
        );
      case RecordType.expense:
      case RecordType.income:
        if (d.money.isNegative) {
          throw const Failure(FailureCode.validation, '金额不能为负数');
        }
        if (d.fee != null && !d.fee!.isZero) {
          throw const Failure(FailureCode.validation, '仅转账账单支持设置手续费');
        }
        final cat = await (db.select(
          db.recordCategories,
        )..where((t) => t.id.equals(d.categoryId))).getSingleOrNull();
        if (cat == null ||
            cat.type != d.type ||
            cat.accountBookId != d.bookId) {
          throw const Failure(FailureCode.validation, '请选择当前账本的分类');
        }
        // Schema allows bills without an account (asset_id = -1).
        await checkAccount(d.assetId, requiredSelection: false, label: '账户');
        if (d.discount != null) {
          if (d.discount!.isNegative ||
              d.discount!.storageMinor > maxKeypadAmountMinor) {
            throw const Failure(FailureCode.validation, '优惠金额无效');
          }
          final snap = d.extra.currency;
          if (snap != null && snap.isValid) {
            if (snap.sourceGross > maxKeypadAmountMinor) {
              throw const Failure(
                FailureCode.validation,
                '金额不能超过 88888888888.00',
              );
            }
            if (d.discount!.storageMinor > snap.sourceGross) {
              throw const Failure(FailureCode.validation, '优惠金额不能大于原金额');
            }
          } else if (d.money.storageMinor + d.discount!.storageMinor >
              maxKeypadAmountMinor) {
            throw const Failure(
              FailureCode.validation,
              '金额不能超过 88888888888.00',
            );
          }
        }
      case RecordType.advanceIncome:
      case RecordType.advanceExpense:
        if (d.money.units <= BigInt.zero) {
          throw const Failure(FailureCode.validation, '预收/预支金额须大于 0');
        }
        if (d.discount != null && !d.discount!.isZero) {
          throw const Failure(FailureCode.validation, '预收/预支账单不支持设置优惠');
        }
        if (d.fee != null && !d.fee!.isZero) {
          throw const Failure(FailureCode.validation, '仅转账账单支持设置手续费');
        }
        final wantCatType = d.type == RecordType.advanceIncome
            ? RecordType.income
            : RecordType.expense;
        final cat = await (db.select(
          db.recordCategories,
        )..where((t) => t.id.equals(d.categoryId))).getSingleOrNull();
        if (cat == null ||
            cat.type != wantCatType ||
            cat.accountBookId != d.bookId) {
          throw const Failure(FailureCode.validation, '请选择当前账本的对应分类');
        }
        await checkAccount(d.assetId, requiredSelection: false, label: '账户');
      case RecordType.transfer:
        if (d.money.isNegative) {
          throw const Failure(FailureCode.validation, '转账金额不能为负数');
        }
        var transferDiscMinor = BigInt.zero;
        if (d.discount != null) {
          if (d.discount!.isNegative ||
              d.discount!.storageMinor > maxKeypadAmountMinor) {
            throw const Failure(FailureCode.validation, '优惠金额无效');
          }
          transferDiscMinor = d.discount!.storageMinor;
        }
        final transferGrossMinor = d.money.storageMinor + transferDiscMinor;
        if (transferGrossMinor <= BigInt.zero) {
          throw const Failure(FailureCode.validation, '转账金额须大于 0');
        }
        if (transferGrossMinor > maxKeypadAmountMinor) {
          throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
        }
        await checkAccount(
          d.fromAssetId,
          requiredSelection: true,
          label: '转出账户',
        );
        await checkAccount(d.toAssetId, requiredSelection: true, label: '转入账户');
        if (d.fromAssetId == d.toAssetId) {
          throw const Failure(FailureCode.validation, '转出和转入账户不能相同');
        }
        if (d.fee != null) {
          if (d.fee!.isNegative) {
            throw const Failure(FailureCode.validation, '手续费不能为负数');
          }
          if (d.fee!.storageMinor > maxKeypadAmountMinor) {
            throw const Failure(
              FailureCode.validation,
              '手续费不能超过 88888888888.00',
            );
          }
        }
      default:
        throw Failure(
          FailureCode.unsupportedCapability,
          '${RecordType.names[d.type] ?? d.type} 尚未开放',
        );
    }
  }

  Future<Asset> _asset(int id) async {
    final asset = await (db.select(
      db.assets,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    if (asset == null) throw const Failure(FailureCode.validation, '账户不存在');
    return asset;
  }

  Future<Asset> _fundingAsset(
    int id, {
    bool requireActive = false,
    int? bookId,
  }) async {
    final asset = await _asset(id);
    if (asset.type == AssetType.debt) {
      throw const Failure(FailureCode.validation, '不能选择借贷账户作为普通资金账户');
    }
    if (requireActive) {
      if (asset.status == AssetStatus.settled) {
        throw const Failure(FailureCode.validation, '该账户已结清，请更换账户');
      }
      if (asset.status == AssetStatus.hidden) {
        throw const Failure(FailureCode.validation, '该账户已隐藏，请更换账户');
      }
    }
    if (bookId != null && !await isAssetVisibleInBook(db, id, bookId)) {
      throw const Failure(FailureCode.validation, '所选账户未绑定到当前账本');
    }
    return asset;
  }

  Future<void> _stripDeletedDepositDeductionLinksAfterDelete(
    Set<String> deletedRecordIds,
  ) => stripAndRecomputeDepositDeductionLinks(db, deletedRecordIds);

  Future<void> _recomputeAffectedDebtsAfterDelete(
    Iterable<LedgerRecord> deletedRows,
  ) async {
    const debtPrincipalTypes = {
      RecordType.borrowIn,
      RecordType.lendOut,
      RecordType.repay,
      RecordType.collect,
    };
    final candidateIds = <int>{
      for (final r in deletedRows)
        if (debtPrincipalTypes.contains(r.type)) ...[
          if (r.fromAssetId != noRef) r.fromAssetId,
          if (r.toAssetId != noRef) r.toAssetId,
        ],
    };
    if (candidateIds.isEmpty) return;

    final debtAssets = <Asset>[];
    for (final id in candidateIds) {
      final asset = await (db.select(
        db.assets,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (asset != null && asset.type == AssetType.debt) {
        debtAssets.add(asset);
      }
    }
    if (debtAssets.isEmpty) return;

    final rates = await _loadRates();
    final now = _now();

    for (final debt in debtAssets) {
      final liveRows = await db
          .customSelect(
            'SELECT * FROM record '
            'WHERE (from_asset_id = ?1 OR to_asset_id = ?1) '
            'AND type IN (5, 6, 7, 8) '
            'ORDER BY record_time ASC, create_date ASC, record_id ASC',
            variables: [Variable.withInt(debt.id)],
          )
          .get();
      final entries = [
        for (final row in liveRows)
          _toDebtRecordEntry(db.records.map(row.data)),
      ];
      final currentInfo = LoanInfo.parse(debt.loanInfo);
      final result = recomputeDebtPrincipal(
        debtSubType: debt.subType,
        currentStatus: debt.status,
        currentLoanInfo: currentInfo,
        records: entries,
        debtCurrency: debt.currency,
        rates: rates,
        allowReopen: false,
        nowMs: now,
      );
      if (currentInfo.isDeposit &&
          currentInfo.expenseEntries.isNotEmpty &&
          result.isOverSettled) {
        throw const Failure(
          FailureCode.validation,
          '删除后累计押金不能低于已退回与已转支出之和，请先删除关联转支出账单',
        );
      }
      await (db.update(db.assets)..where((t) => t.id.equals(debt.id))).write(
        AssetsCompanion(
          balanceMinor: Value(result.balanceMinor),
          status: Value(result.status),
          loanInfo: Value(result.loanInfo.encode()),
        ),
      );
    }
  }

  DebtRecordEntry _toDebtRecordEntry(LedgerRecord r) => DebtRecordEntry(
    recordId: r.recordId,
    type: r.type,
    subType: r.subType,
    moneyMinor: r.moneyMinor,
    recordTime: r.recordTime,
    currency: RecordExtra.parse(r.extraInfo).currency,
  );

  Future<LedgerRecord> _liveRecord(String id) async {
    final r = await (db.select(
      db.records,
    )..where((t) => t.recordId.equals(id))).getSingleOrNull();
    if (r == null) throw const Failure(FailureCode.conflict, '账单不存在或已删除');
    return r;
  }

  Future<LedgerRecord?> _feeChild(String parentId) async {
    final rows = await db
        .customSelect(
          "SELECT record_id FROM record WHERE type = ? "
          "AND json_extract(rel_info, '\$.ltfeei.tfobid') = ?",
          variables: [
            Variable.withInt(RecordType.fee),
            Variable.withString(parentId),
          ],
        )
        .get();
    if (rows.isEmpty) return null;
    return _liveRecord(rows.first.read<String>('record_id'));
  }

  Future<void> _applyNet(Map<int, BigInt> net) async {
    for (final entry in net.entries) {
      final asset = await _asset(entry.key);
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

  Future<void> _replaceTags(String recordId, List<String> tagIds) async {
    await (db.delete(
      db.tagRecords,
    )..where((t) => t.recordId.equals(recordId))).go();
    for (final tag in tagIds.toSet()) {
      await db
          .into(db.tagRecords)
          .insert(TagRecordsCompanion.insert(tagId: tag, recordId: recordId));
    }
  }

  BigInt _computeOriginAnchoredChildBaseMinor({
    required LedgerRecord origin,
    required String originCurrency,
    required CurrencySnapshot? originSnap,
    required RecordRelations existingRel,
    required BigInt childAssetMinor,
    required RateTable rates,
  }) {
    final originAssetNet =
        (originSnap != null &&
            originSnap.isValid &&
            normalizeCurrency(originSnap.assetCode) == originCurrency &&
            originSnap.assetNet != null)
        ? originSnap.assetNet!.abs()
        : origin.moneyMinor.abs();
    final BigInt originBaseNet;
    if (originCurrency == baseCurrency) {
      originBaseNet = originAssetNet;
    } else if (originSnap != null &&
        originSnap.isValid &&
        normalizeCurrency(originSnap.baseCode) == baseCurrency &&
        originSnap.baseAmount != null) {
      originBaseNet = originSnap.baseAmount!.abs();
    } else {
      originBaseNet = rates.convertStrict(
        originAssetNet,
        originCurrency,
        baseCurrency,
        requirePositiveWhenNonZero: false,
      );
    }

    var prevSettledAsset = BigInt.zero;
    var prevSettledBase = BigInt.zero;
    for (final link in <LinkedBill>[
      ...?existingRel.refunds?.children,
      ...?existingRel.reimbursements?.children,
    ]) {
      final linkAsset =
          (normalizeCurrency(link.assetCode) == originCurrency &&
              link.assetAmount != null)
          ? link.assetAmount!.abs()
          : link.amount.abs();
      final BigInt linkBase;
      if (originCurrency == baseCurrency) {
        linkBase = linkAsset;
      } else if (normalizeCurrency(link.baseCode) == baseCurrency &&
          link.baseAmount != null) {
        linkBase = link.baseAmount!.abs();
      } else if (originAssetNet > BigInt.zero) {
        linkBase = divideRounded(
          originBaseNet * linkAsset,
          originAssetNet,
          RoundingMode.halfUp,
        );
      } else {
        linkBase = rates.convertStrict(
          linkAsset,
          originCurrency,
          baseCurrency,
          requirePositiveWhenNonZero: false,
        );
      }
      prevSettledAsset += linkAsset;
      prevSettledBase += linkBase;
    }

    final fallbackLiveBaseMinor =
        originAssetNet <= BigInt.zero && originCurrency != baseCurrency
        ? rates.convertStrict(
            childAssetMinor,
            originCurrency,
            baseCurrency,
            requirePositiveWhenNonZero: false,
          )
        : childAssetMinor;

    return computeAnchoredLinkedBaseMinor(
      childAssetMinor: childAssetMinor,
      originAssetNet: originAssetNet,
      originBaseNet: originBaseNet,
      prevSettledAssetMinor: prevSettledAsset,
      prevSettledBaseMinor: prevSettledBase,
      fallbackLiveBaseMinor: fallbackLiveBaseMinor,
    );
  }

  /// Re-anchors existing refund/reimbursement `LinkedBill.baseAmount` entries
  /// in chronological order when editing a foreign-currency parent bill alters
  /// its net or base amount (`P1-4`).
  Future<List<({String recordId, bool isRefund, BigInt baseAmount})>>
  _reanchorLinkedChildrenIfParentChanged({
    required LedgerRecord old,
    required BigInt newMoneyMinor,
    required CurrencySnapshot? newSnap,
    required RecordRelations relations,
  }) async {
    final originCurrency = await _recordAccountCurrency(old);
    final oldSnap = RecordExtra.parse(old.extraInfo).currency;
    final hasFxSnap =
        originCurrency != baseCurrency ||
        (newSnap != null && newSnap.isValid && newSnap.baseAmount != null);
    if (!hasFxSnap) return const [];

    final oldAssetNet =
        (oldSnap != null &&
            oldSnap.isValid &&
            normalizeCurrency(oldSnap.assetCode) == originCurrency &&
            oldSnap.assetNet != null)
        ? oldSnap.assetNet!.abs()
        : old.moneyMinor.abs();
    final newAssetNet =
        (newSnap != null &&
            newSnap.isValid &&
            normalizeCurrency(newSnap.assetCode) == originCurrency &&
            newSnap.assetNet != null)
        ? newSnap.assetNet!.abs()
        : newMoneyMinor.abs();

    BigInt? resolveBaseNet(CurrencySnapshot? snap, BigInt fallbackAssetNet) {
      if (snap != null &&
          snap.isValid &&
          normalizeCurrency(snap.baseCode) == baseCurrency &&
          snap.baseAmount != null) {
        return snap.baseAmount!.abs();
      }
      if (originCurrency == baseCurrency) return fallbackAssetNet;
      return null;
    }

    final oldBaseNet = resolveBaseNet(oldSnap, oldAssetNet);
    final newBaseNet = resolveBaseNet(newSnap, newAssetNet);
    if (newBaseNet == null ||
        (newAssetNet == oldAssetNet && newBaseNet == oldBaseNet)) {
      return const [];
    }

    return _reanchorLinkedChildrenInRelations(
      originCurrency: originCurrency,
      originAssetNet: newAssetNet,
      originBaseNet: newBaseNet,
      relations: relations,
    );
  }

  Future<List<({String recordId, bool isRefund, BigInt baseAmount})>>
  _reanchorLinkedChildrenInRelations({
    required String originCurrency,
    required BigInt originAssetNet,
    required BigInt originBaseNet,
    required RecordRelations relations,
  }) => reanchorLinkedChildrenInRelationsDb(
    db,
    originCurrency: originCurrency,
    originAssetNet: originAssetNet,
    originBaseNet: originBaseNet,
    relations: relations,
  );

  Future<void> _applyReanchoredChildSnapshots(
    List<({String recordId, bool isRefund, BigInt baseAmount})>
    reanchoredChildSnaps,
  ) => applyReanchoredChildSnapshotsDb(db, reanchoredChildSnaps);

  /// Cleans optional non-blocking references (`P3-1`: `bank_card`,
  /// `record_template`, `auto_map`, and other credit cards' `repay_asset` /
  /// `share_amt_asset`) before deleting [assetId] inside a transaction.
  Future<void> _cleanDanglingAssetReferencesInTx(int assetId) async {
    await (db.update(db.bankCards)..where((t) => t.cardAssetId.equals(assetId)))
        .write(const BankCardsCompanion(cardAssetId: Value(noRef)));

    final templates =
        await (db.select(db.recordTemplates)..where(
              (t) => t.assetId.equals(assetId) | t.assetId2.equals(assetId),
            ))
            .get();
    for (final tpl in templates) {
      final nextA1 = tpl.assetId == assetId ? noRef : tpl.assetId;
      final nextA2 = tpl.assetId2 == assetId ? noRef : tpl.assetId2;
      String? nextExi = tpl.exi;
      try {
        final ex = TemplateExtra.parse(tpl.exi)..unboundAsset = true;
        nextExi = ex.encode();
      } on Failure {
        // Preserve unparseable legacy exi untouched.
      }
      await (db.update(
        db.recordTemplates,
      )..where((t) => t.id.equals(tpl.id))).write(
        RecordTemplatesCompanion(
          assetId: Value(nextA1),
          assetId2: Value(nextA2),
          autoSave: tpl.autoSave ? const Value(false) : const Value.absent(),
          exi: Value(nextExi),
        ),
      );
    }

    final autoRows = await db.select(db.autoMaps).get();
    for (final row in autoRows) {
      if (row.key.trim().toUpperCase() == autoMapConfigKey) continue;
      String? cleanAssetJson(String? raw) {
        if (raw == null || raw.trim().isEmpty) return null;
        try {
          final decoded = jsonDecode(raw);
          if (decoded is! Map) return null;
          final map = <String, Object?>{
            for (final e in decoded.entries) '${e.key}': e.value,
          };
          var changed = false;
          for (final key in const [
            'mapAssetId',
            'assetId',
            'toAssetId',
            'mapAssetId2',
          ]) {
            final v = map[key];
            final parsed = v is int
                ? v
                : (v is String ? int.tryParse(v.trim()) : null);
            if (parsed == assetId) {
              map.remove(key);
              changed = true;
            }
          }
          return changed ? jsonEncode(map) : null;
        } on FormatException {
          return null;
        }
      }

      final nextMapInfo = cleanAssetJson(row.mapInfo);
      final nextDraft = cleanAssetJson(row.draft);
      if (nextMapInfo == null && nextDraft == null) continue;
      if (isAutoMapRuleKey(row.key)) {
        final effectiveInfo = AutoMapInfo.parse(nextMapInfo ?? row.mapInfo);
        if (!effectiveInfo.hasAnyMapping) {
          await (db.delete(
            db.autoMaps,
          )..where((t) => t.id.equals(row.id))).go();
          continue;
        }
      }
      await (db.update(db.autoMaps)..where((t) => t.id.equals(row.id))).write(
        AutoMapsCompanion(
          mapInfo: nextMapInfo != null
              ? Value(nextMapInfo)
              : const Value.absent(),
          draft: nextDraft != null ? Value(nextDraft) : const Value.absent(),
        ),
      );
    }

    final otherAssets = await (db.select(
      db.assets,
    )..where((t) => t.id.isNotValue(assetId))).get();
    for (final other in otherAssets) {
      String? nextExtraInfo;
      var extraChanged = false;
      if (other.extraInfo != null && other.extraInfo!.trim().isNotEmpty) {
        try {
          final ex = AssetExtra.parse(other.extraInfo);
          if (ex.repayAssetId == assetId) {
            ex.repayAssetId = null;
            nextExtraInfo = ex.encode();
            extraChanged = true;
          }
        } on Failure {
          // Leave malformed legacy JSON untouched.
        }
      }
      String? nextCreditInfo;
      var creditChanged = false;
      if (other.creditInfo != null && other.creditInfo!.trim().isNotEmpty) {
        try {
          final ci = CreditInfo.parse(other.creditInfo);
          if (ci.sharedLimitAssetId == assetId) {
            ci.sharedLimitAssetId = null;
            nextCreditInfo = ci.encode();
            creditChanged = true;
          }
        } on Failure {
          // Leave malformed legacy JSON untouched.
        }
      }
      if (extraChanged || creditChanged) {
        await (db.update(db.assets)..where((t) => t.id.equals(other.id))).write(
          AssetsCompanion(
            extraInfo: extraChanged
                ? Value(nextExtraInfo)
                : const Value.absent(),
            creditInfo: creditChanged
                ? Value(nextCreditInfo)
                : const Value.absent(),
          ),
        );
      }
    }
  }
}

/// Computes parent transfer and fee child timestamps (`02o §2.2`):
/// child is placed at `parent + 1 ms`; if `requestedTime + 1` crosses local
/// midnight (`23:59:59.999`), parent moves to `requestedTime - 1` and fee child
/// stays at `requestedTime` on the same calendar day.
({int parentTime, int feeTime}) computeTransferWithFeeTimestamps(
  int requestedTime,
) {
  final local = DateTime.fromMillisecondsSinceEpoch(requestedTime);
  final next = DateTime.fromMillisecondsSinceEpoch(requestedTime + 1);
  if (next.day != local.day) {
    return (parentTime: requestedTime - 1, feeTime: requestedTime);
  }
  return (parentTime: requestedTime, feeTime: requestedTime + 1);
}

/// Checks whether an ordinary/credit account [assetId] is visible in [bookId]
/// (`docs/modules/asset-overview.md` R1: unbound accounts are visible in all
/// books; bound accounts require a matching `asset_book` row).
Future<bool> isAssetVisibleInBook(
  AppDatabase db,
  int assetId,
  int bookId,
) async {
  if (assetId == noRef) return true;
  final links = await (db.select(
    db.assetBooks,
  )..where((t) => t.assetId.equals(assetId))).get();
  if (links.isEmpty) return true;
  return links.any((l) => l.bookId == bookId);
}

/// Returns the owning `money_save_plan.id` when [recordId] is a savings
/// check-in transfer (`money_save_plan_record.record_id`), else `null`.
Future<int?> findSavingsPlanIdForRecord(AppDatabase db, String recordId) async {
  final trimmed = recordId.trim();
  if (trimmed.isEmpty) return null;
  final rows = await db
      .customSelect(
        'SELECT plan_id FROM money_save_plan_record '
        'WHERE record_id = ? LIMIT 1',
        variables: [Variable.withString(trimmed)],
      )
      .get();
  if (rows.isEmpty) return null;
  return rows.first.read<int>('plan_id');
}

/// Metadata for a fixed-deposit record reference (`fixed_deposit_info`).
typedef FixedDepositRecordHost = ({
  int hostAssetId,
  String hostAssetName,
  int depositIndex,
  String depositRemark,
});

/// Returns the owning fixed-deposit host when [recordId] is referenced as
/// `transfer_record_id`, `adjust_record_id`, or `income_record_id`.
Future<FixedDepositRecordHost?> findFixedDepositHostForRecord(
  AppDatabase db,
  String recordId,
) async {
  final trimmed = recordId.trim();
  if (trimmed.isEmpty) return null;
  final rows = await db
      .customSelect(
        'SELECT id, name, fixed_deposit_info FROM asset '
        'WHERE fixed_deposit_info IS NOT NULL '
        "AND TRIM(fixed_deposit_info) != ''",
      )
      .get();
  for (final row in rows) {
    final raw = row.read<String?>('fixed_deposit_info');
    try {
      final items = decodeFixedDepositList(raw);
      for (var i = 0; i < items.length; i++) {
        final item = items[i];
        if (item.transferRecordId == trimmed ||
            item.adjustRecordId == trimmed ||
            item.incomeRecordId == trimmed) {
          return (
            hostAssetId: row.read<int>('id'),
            hostAssetName: row.read<String>('name'),
            depositIndex: i,
            depositRemark: item.remark,
          );
        }
      }
    } on Failure {
      continue;
    }
  }
  return null;
}

/// Metadata for a settled deposit item referencing a deduction expense bill via
/// `loan_info.ded_rid` (`docs/modules/debt.md` R6).
typedef DepositDeductionRecordHost = ({
  int debtId,
  String debtName,
  String debtCurrency,
  BigInt? deductionMinor,
});

/// Strips deleted deposit-to-expense record IDs (`ded_list` / `ded_rid`) across
/// all deposit projects and recomputes remaining deposit principal when any
/// `ded_list` conversion bill was removed (`docs/modules/debt.md` R6).
Future<void> stripAndRecomputeDepositDeductionLinks(
  AppDatabase db,
  Set<String> deletedRecordIds,
) async {
  if (deletedRecordIds.isEmpty) return;
  final debtAssets = await (db.select(
    db.assets,
  )..where((t) => t.type.equals(AssetType.debt))).get();
  final candidateSurvivingFinalRids = <String>{};
  for (final debt in debtAssets) {
    final raw = debt.loanInfo;
    if (raw == null || raw.trim().isEmpty) continue;
    try {
      final info = LoanInfo.parse(raw);
      final dedRid = info.deductionRecordId;
      if (dedRid != null && !deletedRecordIds.contains(dedRid)) {
        candidateSurvivingFinalRids.add(dedRid);
      }
    } on Failure {
      continue;
    }
  }
  final liveRecordTimesById = <String, int>{};
  if (candidateSurvivingFinalRids.isNotEmpty) {
    final rows =
        await (db.select(db.records)..where(
              (t) => t.recordId.isIn(candidateSurvivingFinalRids.toList()),
            ))
            .get();
    for (final r in rows) {
      liveRecordTimesById[r.recordId] = r.recordTime;
    }
  }
  RateTable? cachedRates;
  for (final debt in debtAssets) {
    final stripped = stripDeletedDeductionRecordsDetailed(
      debt.loanInfo,
      deletedRecordIds,
      liveRecordTimesById: liveRecordTimesById,
    );
    if (stripped == null) continue;
    if (!stripped.strippedFromExpenseList) {
      await (db.update(db.assets)..where((t) => t.id.equals(debt.id))).write(
        AssetsCompanion(loanInfo: Value(stripped.encodedLoanInfo)),
      );
      continue;
    }
    if (cachedRates == null) {
      final currencies = await db.select(db.currencies).get();
      cachedRates = RateTable.usable([
        for (final c in currencies)
          (code: c.code, rateToAnchor: c.rateToAnchor),
      ]);
    }
    final liveRows = await db
        .customSelect(
          'SELECT * FROM record '
          'WHERE (from_asset_id = ?1 OR to_asset_id = ?1) '
          'AND type IN (5, 6, 7, 8) '
          'ORDER BY record_time ASC, create_date ASC, record_id ASC',
          variables: [Variable.withInt(debt.id)],
        )
        .get();
    final entries = [
      for (final row in liveRows)
        () {
          final rec = db.records.map(row.data);
          return DebtRecordEntry(
            recordId: rec.recordId,
            type: rec.type,
            subType: rec.subType,
            moneyMinor: rec.moneyMinor,
            recordTime: rec.recordTime,
            currency: RecordExtra.parse(rec.extraInfo).currency,
          );
        }(),
    ];
    final recomputed = recomputeDebtPrincipal(
      debtSubType: debt.subType,
      currentStatus: debt.status,
      currentLoanInfo: LoanInfo.parse(stripped.encodedLoanInfo),
      records: entries,
      debtCurrency: debt.currency,
      rates: cachedRates,
      allowReopen: false,
      nowMs: db.nowMs(),
    );
    await (db.update(db.assets)..where((t) => t.id.equals(debt.id))).write(
      AssetsCompanion(
        balanceMinor: Value(recomputed.balanceMinor),
        status: Value(recomputed.status),
        loanInfo: Value(recomputed.loanInfo.encode()),
      ),
    );
  }
}

/// Returns the owning deposit debt item when [recordId] is referenced by
/// `asset.loan_info.ded_rid` or `asset.loan_info.ded_list`.
Future<DepositDeductionRecordHost?> findDepositDeductionHostForRecord(
  AppDatabase db,
  String recordId,
) async {
  final trimmed = recordId.trim();
  if (trimmed.isEmpty) return null;
  final rows = await db
      .customSelect(
        'SELECT id, name, currency, loan_info FROM asset '
        'WHERE type = ? AND loan_info IS NOT NULL '
        "AND TRIM(loan_info) != ''",
        variables: [Variable.withInt(AssetType.debt)],
      )
      .get();
  for (final row in rows) {
    try {
      final info = LoanInfo.parse(row.read<String?>('loan_info'));
      if (info.referencesDeductionRecord(trimmed)) {
        return (
          debtId: row.read<int>('id'),
          debtName: row.read<String>('name'),
          debtCurrency:
              normalizeCurrency(row.read<String?>('currency')) ?? baseCurrency,
          deductionMinor: info.deductionAmountForRecord(trimmed),
        );
      }
    } on Failure {
      continue;
    }
  }
  return null;
}

/// Syncs `asset.loan_info.ded_list[i].t` when a deposit-to-expense conversion
/// bill's `record_time` is edited via `LedgerService.saveRecord` or
/// `BatchRecordService.batchEdit` (`shiftToDate`).
Future<void> syncDepositExpenseEntryTimestampIfNeeded(
  AppDatabase db,
  String recordId,
  int newRecordTime, {
  int? hintDebtId,
}) async {
  final trimmed = recordId.trim();
  if (trimmed.isEmpty || newRecordTime <= 0) return;
  final List<Asset> candidates;
  if (hintDebtId != null && hintDebtId != noRef) {
    final hit = await (db.select(
      db.assets,
    )..where((t) => t.id.equals(hintDebtId))).getSingleOrNull();
    candidates = hit == null ? const <Asset>[] : <Asset>[hit];
  } else {
    candidates = await (db.select(
      db.assets,
    )..where((t) => t.type.equals(AssetType.debt))).get();
  }
  for (final debt in candidates) {
    final raw = debt.loanInfo;
    if (raw == null || raw.trim().isEmpty) continue;
    try {
      final updated = LoanInfo.parse(
        raw,
      ).withUpdatedExpenseEntryTime(trimmed, newRecordTime);
      if (updated != null) {
        await (db.update(db.assets)..where((t) => t.id.equals(debt.id))).write(
          AssetsCompanion(loanInfo: Value(updated.encode())),
        );
      }
    } on Failure {
      continue;
    }
  }
}

/// Returns live settlement child `record_id`s pointing to [originId] via
/// `extra_info.adbi_origin_id`.
Future<List<String>> findAdvanceSettlementChildIds(
  AppDatabase db,
  String originId,
) async {
  final trimmed = originId.trim();
  if (trimmed.isEmpty) return const [];
  final rows = await db
      .customSelect(
        "SELECT record_id FROM record "
        "WHERE json_extract(extra_info, '\$.adbi_origin_id') = ? "
        'ORDER BY record_time ASC, create_date ASC, record_id ASC',
        variables: [Variable.withString(trimmed)],
      )
      .get();
  return List<String>.unmodifiable([
    for (final row in rows) row.read<String>('record_id'),
  ]);
}

/// Returns `true` when [r] is an installment-generated bill (`installment`
/// non-empty) and another live record shares the exact same period key
/// (`"<installmentId>-<period>"`).
Future<bool> hasSiblingInstallmentRecord(AppDatabase db, LedgerRecord r) async {
  if (!isInstallmentGeneratedRecord(r.installment)) return false;
  final key = r.installment!.trim();
  final rows = await db
      .customSelect(
        'SELECT 1 FROM record WHERE installment = ?1 AND record_id != ?2 LIMIT 1',
        variables: [Variable.withString(key), Variable.withString(r.recordId)],
      )
      .get();
  return rows.isNotEmpty;
}

/// Returns `true` when [r] is the early-settlement bill of a `settled_early`
/// installment plan (`P1-5`).
Future<bool> isEarlySettledInstallmentRecord(
  AppDatabase db,
  LedgerRecord r,
) async {
  final parsed = parseInstallmentRecordKey(r.installment);
  if (parsed == null) return false;
  final inst = await (db.select(
    db.installments,
  )..where((t) => t.id.equals(parsed.installmentId))).getSingleOrNull();
  if (inst == null) return false;
  try {
    final exi = InstallmentExtra.parse(inst.exi);
    if (!exi.settledEarly) return false;
    return exi.settledPeriod == null || parsed.period >= exi.settledPeriod!;
  } on Failure {
    return false;
  }
}

/// Returns `true` when [r] is a principal record (`type ∈ {5, 6, 7, 8}`)
/// belonging to a settled deposit that recorded a deduction expense
/// (`loan_info.ded_rid != null || loan_info.ded_m != null`, `docs/modules/debt.md` R6).
Future<bool> isDeductionSettledDepositPrincipalRecord(
  AppDatabase db,
  LedgerRecord r,
) async {
  if (r.type != RecordType.borrowIn &&
      r.type != RecordType.lendOut &&
      r.type != RecordType.repay &&
      r.type != RecordType.collect) {
    return false;
  }
  final candidateIds = <int>{
    if (r.fromAssetId != noRef) r.fromAssetId,
    if (r.toAssetId != noRef) r.toAssetId,
    if (r.assetId != noRef) r.assetId,
  };
  if (candidateIds.isEmpty) return false;
  final assets =
      await (db.select(db.assets)..where(
            (t) => t.id.isIn(candidateIds) & t.type.equals(AssetType.debt),
          ))
          .get();
  for (final debt in assets) {
    if (debt.status == AssetStatus.active) continue;
    try {
      final info = LoanInfo.parse(debt.loanInfo);
      final lockedStatus =
          debt.status == AssetStatus.settled ||
          (debt.status == AssetStatus.hidden && info.manualSettled);
      if (lockedStatus && info.isDeposit && info.hasAnyDeduction) {
        return true;
      }
    } on Failure {
      continue;
    }
  }
  return false;
}

/// Enforces plan-derived deletion locks (`P1-5`, `P1-6`) across single delete,
/// batch delete, and CSV batch undo: blocks early-settled installment bills,
/// savings check-in transfers, fixed-deposit linked bills, and principal
/// records of deduction-settled deposits.
Future<void> ensureRecordDeletableInLedger(
  AppDatabase db,
  LedgerRecord r,
) async {
  if (await isEarlySettledInstallmentRecord(db, r)) {
    throw const Failure(FailureCode.validation, '提前结清生成的分期账单不支持直接删除，请前往分期详情管理');
  }
  if (await findSavingsPlanIdForRecord(db, r.recordId) != null) {
    throw const Failure(FailureCode.validation, '存钱计划打卡转账单不支持直接删除，请前往存钱计划管理');
  }
  if (await findFixedDepositHostForRecord(db, r.recordId) != null) {
    throw const Failure(FailureCode.validation, '定期存款关联账单不支持直接删除，请前往定期存款详情管理');
  }
  if (await isDeductionSettledDepositPrincipalRecord(db, r)) {
    throw const Failure(FailureCode.validation, '该押金已按扣损支出结清，请先重新开启后再删除本金流水');
  }
}

/// Removes [assetId] from `hiddenAmountAssetIds` in
/// `prefKeyAssetListDisplayPrefs` when an account/debt is deleted (`P2-3`).
Future<void> removeDeletedAssetFromDisplayPrefs(
  AppDatabase db,
  int assetId,
) async {
  final pref =
      await (db.select(db.preferences)
            ..where((t) => t.key.equals(prefKeyAssetListDisplayPrefs)))
          .getSingleOrNull();
  if (pref == null) return;
  final parsed = AssetListDisplayPrefs.parse(pref.value);
  if (!parsed.hiddenAmountAssetIds.contains(assetId)) return;
  final nextHidden = Set<int>.of(parsed.hiddenAmountAssetIds)..remove(assetId);
  final nextPrefs = parsed.copyWith(hiddenAmountAssetIds: nextHidden);
  await db
      .into(db.preferences)
      .insertOnConflictUpdate(
        PreferencesCompanion.insert(
          key: prefKeyAssetListDisplayPrefs,
          value: nextPrefs.encode(),
        ),
      );
}

/// Returns a user-facing rejection message if [assetId] is referenced by any
/// record, periodic rule, installment, savings plan, or fixed deposit; `null`
/// when unreferenced (`C-01`, `deleteAsset`).
Future<String?> findAssetReferenceReason(
  AppDatabase db,
  int assetId, {
  Asset? preloadedAsset,
}) async {
  final used = await db
      .customSelect(
        'SELECT COUNT(*) AS n FROM record '
        'WHERE asset_id = ?1 OR from_asset_id = ?1 OR to_asset_id = ?1',
        variables: [Variable.withInt(assetId)],
      )
      .getSingle();
  if (used.read<int>('n') > 0) {
    return '该账户已有账单，不能删除；可以改为“隐藏”或“已结清”';
  }

  final periodRef = await db
      .customSelect(
        'SELECT COUNT(*) AS n FROM record_period '
        'WHERE asset_id = ?1 OR asset_id2 = ?1',
        variables: [Variable.withInt(assetId)],
      )
      .getSingle();
  if (periodRef.read<int>('n') > 0) {
    return '该账户已关联周期记账规则，不能删除；请先修改或删除对应周期规则，或改为“隐藏”';
  }

  final instRef = await db
      .customSelect(
        'SELECT COUNT(*) AS n FROM installment WHERE asset_id = ?1',
        variables: [Variable.withInt(assetId)],
      )
      .getSingle();
  if (instRef.read<int>('n') > 0) {
    return '该账户已关联分期计划，不能删除；请先删除对应分期计划，或改为“隐藏”';
  }

  final savePlanRef = await db
      .customSelect(
        'SELECT ('
        '(SELECT COUNT(*) FROM money_save_plan '
        'WHERE from_asset_id = ?1 OR to_asset_id = ?1) + '
        '(SELECT COUNT(*) FROM money_save_plan_record '
        'WHERE from_asset_id = ?1 OR to_asset_id = ?1)'
        ') AS n',
        variables: [Variable.withInt(assetId)],
      )
      .getSingle();
  if (savePlanRef.read<int>('n') > 0) {
    return '该账户已关联存钱计划，不能删除；请先修改或删除对应存钱计划，或改为“隐藏”';
  }

  final asset =
      preloadedAsset ??
      await (db.select(
        db.assets,
      )..where((t) => t.id.equals(assetId))).getSingleOrNull();
  if (asset != null &&
      asset.fixedDepositInfo != null &&
      asset.fixedDepositInfo!.trim().isNotEmpty) {
    bool nonEmpty = false;
    try {
      nonEmpty = decodeFixedDepositList(asset.fixedDepositInfo).isNotEmpty;
    } on Failure {
      nonEmpty = true;
    }
    if (nonEmpty) {
      return '该账户下存在定期存款记录，不能删除；请先删除对应定期存款，或改为“隐藏”';
    }
  }

  final otherDepositHosts = await db
      .customSelect(
        'SELECT fixed_deposit_info FROM asset '
        'WHERE id != ?1 AND fixed_deposit_info IS NOT NULL '
        "AND TRIM(fixed_deposit_info) != ''",
        variables: [Variable.withInt(assetId)],
      )
      .get();
  for (final row in otherDepositHosts) {
    final raw = row.read<String?>('fixed_deposit_info');
    try {
      final items = decodeFixedDepositList(raw);
      if (items.any((item) => item.fromAssetId == assetId)) {
        return '该账户已被定期存款关联为转出账户，不能删除；请先删除对应定期存款，或改为“隐藏”';
      }
    } on Failure catch (e) {
      if (e.code == FailureCode.validation) rethrow;
    }
  }
  return null;
}

/// Maintains bidirectional advance (`adbi`) invariants when deleting one or
/// more records (`deleteRecord`, `batchDelete`, `undoBatch`) (`C-03`, 盲区 2):
/// - Deleting an advance origin clears `adbi_origin_id` / `adbi_partial_*` on
///   all remaining partial and final settlement children.
/// - Deleting settlement children reopens settled origins and restores partial
///   deducted principal + FX snapshot in any deletion order (including deleting
///   an early partial child after full settlement).
Future<void> handleAdvanceLinksForDeletedRecords(
  AppDatabase db,
  Iterable<LedgerRecord> deletedRows,
  Set<String> deletedIds,
) async {
  final deletedChildrenByOrigin = <String, List<LedgerRecord>>{};
  final deletedAdvanceOrigins = <LedgerRecord>[];

  for (final deleted in deletedRows) {
    if (deleted.type == RecordType.advanceIncome ||
        deleted.type == RecordType.advanceExpense) {
      deletedAdvanceOrigins.add(deleted);
    }
    RecordExtra deletedExtra;
    try {
      deletedExtra = RecordExtra.parse(deleted.extraInfo);
    } on Failure {
      continue;
    }
    final originId = deletedExtra.raw['adbi_origin_id'];
    if (originId is String &&
        originId.trim().isNotEmpty &&
        !deletedIds.contains(originId.trim())) {
      deletedChildrenByOrigin
          .putIfAbsent(originId.trim(), () => <LedgerRecord>[])
          .add(deleted);
    }
  }

  // 1. Deleted advance origins: clear back-references on all remaining children.
  for (final deletedOrigin in deletedAdvanceOrigins) {
    final childIds = await findAdvanceSettlementChildIds(
      db,
      deletedOrigin.recordId,
    );
    final settledIdRaw = (() {
      try {
        return RecordExtra.parse(
          deletedOrigin.extraInfo,
        ).raw['adbi_settled_id'];
      } on Failure {
        return null;
      }
    })();
    final allCandidateIds = <String>{
      ...childIds,
      if (settledIdRaw is String && settledIdRaw.trim().isNotEmpty)
        settledIdRaw.trim(),
    };
    for (final cid in allCandidateIds) {
      if (deletedIds.contains(cid)) continue;
      final child = await (db.select(
        db.records,
      )..where((t) => t.recordId.equals(cid))).getSingleOrNull();
      if (child == null) continue;
      try {
        final childExtra = RecordExtra.parse(child.extraInfo);
        final removedOrigin = childExtra.raw.remove('adbi_origin_id') != null;
        final removedDeducted =
            childExtra.raw.remove('adbi_partial_deducted') != null;
        final removedSource =
            childExtra.raw.remove('adbi_partial_source') != null;
        final removedBase = childExtra.raw.remove('adbi_partial_base') != null;
        var removedAdbi = false;
        if (child.type != RecordType.advanceIncome &&
            child.type != RecordType.advanceExpense &&
            childExtra.advance != null) {
          childExtra.advance = null;
          removedAdbi = true;
        }
        if (removedOrigin ||
            removedDeducted ||
            removedSource ||
            removedBase ||
            removedAdbi) {
          await (db.update(db.records)
                ..where((t) => t.recordId.equals(child.recordId)))
              .write(RecordsCompanion(extraInfo: Value(childExtra.encode())));
        }
      } on Failure {
        continue;
      }
    }
  }

  // 2. Deleted settlement children: reopen / restore live advance origins.
  for (final entry in deletedChildrenByOrigin.entries) {
    final originId = entry.key;
    final children = entry.value;
    final origin = await (db.select(
      db.records,
    )..where((t) => t.recordId.equals(originId))).getSingleOrNull();
    if (origin == null ||
        (origin.type != RecordType.advanceIncome &&
            origin.type != RecordType.advanceExpense)) {
      continue;
    }
    final RecordExtra originExtra;
    try {
      originExtra = RecordExtra.parse(origin.extraInfo);
    } on Failure {
      continue;
    }

    var partialDeducted = BigInt.zero;
    var partialSource = BigInt.zero;
    var partialBase = BigInt.zero;
    var hasNonPartialDeletedChild = false;
    for (final child in children) {
      final childExtra = RecordExtra.parse(child.extraInfo);
      final deductedRaw = childExtra.raw['adbi_partial_deducted'];
      final deducted = deductedRaw == null
          ? null
          : BigInt.tryParse(deductedRaw.toString());
      if (deducted != null && deducted > BigInt.zero) {
        partialDeducted += deducted;
        partialSource +=
            BigInt.tryParse(
              childExtra.raw['adbi_partial_source']?.toString() ?? '',
            ) ??
            deducted;
        partialBase +=
            BigInt.tryParse(
              childExtra.raw['adbi_partial_base']?.toString() ?? '',
            ) ??
            deducted;
      } else {
        hasNonPartialDeletedChild = true;
      }
    }

    final settledIdRaw = originExtra.raw['adbi_settled_id'];
    final settledId = (settledIdRaw is String && settledIdRaw.trim().isNotEmpty)
        ? settledIdRaw.trim()
        : null;
    final deletedFinalSettled =
        (settledId != null && children.any((c) => c.recordId == settledId)) ||
        (settledId == null &&
            originExtra.advance != null &&
            hasNonPartialDeletedChild);

    if (originExtra.advance != null) {
      if (deletedFinalSettled) {
        // Reopen final settlement + restore any deleted partial children.
        originExtra.advance = null;
        originExtra.raw.remove('adbi_settled_id');
        final nextMoney = origin.moneyMinor + partialDeducted;
        final origSnap = originExtra.currency;
        if (partialDeducted > BigInt.zero &&
            origSnap != null &&
            origSnap.isValid) {
          originExtra.currency = CurrencySnapshot(
            sourceCode: origSnap.sourceCode,
            sourceGross: origSnap.sourceGross + partialSource,
            assetCode: origSnap.assetCode,
            assetNet:
                (origSnap.assetNet ?? origin.moneyMinor) + partialDeducted,
            baseCode: origSnap.baseCode,
            baseAmount: (origSnap.baseAmount ?? BigInt.zero) + partialBase,
          );
        }
        await (db.update(
          db.records,
        )..where((t) => t.recordId.equals(origin.recordId))).write(
          RecordsCompanion(
            moneyMinor: Value(nextMoney),
            extraInfo: Value(originExtra.encode()),
          ),
        );
      } else if (partialDeducted > BigInt.zero) {
        // C-03.1: Early partial child deleted AFTER final completion while the
        // final completion child (`settledId`) remains live! Promote `settledId`
        // to carry the remaining principal (`origin.moneyMinor`) and reopen
        // `origin` with `partialDeducted` so total advance principal is conserved
        // regardless of future deletion order.
        final origSnap = originExtra.currency;
        String? promoteChildId =
            (settledId != null && !deletedIds.contains(settledId))
            ? settledId
            : null;
        if (promoteChildId == null && settledId == null) {
          final allChildIds = await findAdvanceSettlementChildIds(
            db,
            origin.recordId,
          );
          for (final cid in allChildIds) {
            if (deletedIds.contains(cid)) continue;
            final cand = await (db.select(
              db.records,
            )..where((t) => t.recordId.equals(cid))).getSingleOrNull();
            if (cand == null) continue;
            final candExtra = RecordExtra.parse(cand.extraInfo);
            final candPartial = BigInt.tryParse(
              candExtra.raw['adbi_partial_deducted']?.toString() ?? '',
            );
            if (candPartial == null || candPartial <= BigInt.zero) {
              promoteChildId = cid;
              break;
            }
          }
        }
        if (promoteChildId != null) {
          final targetChildId = promoteChildId;
          final liveFinal = await (db.select(
            db.records,
          )..where((t) => t.recordId.equals(targetChildId))).getSingleOrNull();
          if (liveFinal != null) {
            final liveFinalExtra = RecordExtra.parse(liveFinal.extraInfo);
            liveFinalExtra.raw['adbi_partial_deducted'] = origin.moneyMinor
                .toString();
            if (origSnap != null && origSnap.isValid) {
              liveFinalExtra.raw['adbi_partial_source'] = origSnap.sourceGross
                  .toString();
              liveFinalExtra.raw['adbi_partial_base'] =
                  (origSnap.baseAmount ?? BigInt.zero).toString();
            }
            final existingAdbi = liveFinalExtra.advance;
            if (existingAdbi != null) {
              liveFinalExtra.advance = AdvanceBillInfo(
                advanceDate: existingAdbi.advanceDate,
                advanceMoney: origin.moneyMinor,
                advanceDiffMoney: BigInt.zero,
                partialInclude: true,
              );
            }
            await (db.update(
              db.records,
            )..where((t) => t.recordId.equals(liveFinal.recordId))).write(
              RecordsCompanion(extraInfo: Value(liveFinalExtra.encode())),
            );
          }
        }
        originExtra.advance = null;
        originExtra.raw.remove('adbi_settled_id');
        if (origSnap != null && origSnap.isValid) {
          originExtra.currency = CurrencySnapshot(
            sourceCode: origSnap.sourceCode,
            sourceGross: partialSource,
            assetCode: origSnap.assetCode,
            assetNet: partialDeducted,
            baseCode: origSnap.baseCode,
            baseAmount: partialBase,
          );
        }
        await (db.update(
          db.records,
        )..where((t) => t.recordId.equals(origin.recordId))).write(
          RecordsCompanion(
            moneyMinor: Value(partialDeducted),
            extraInfo: Value(originExtra.encode()),
          ),
        );
      }
    } else if (partialDeducted > BigInt.zero) {
      // Origin is currently pending/partially-settled: add back deleted partial.
      final restoredMoney = origin.moneyMinor + partialDeducted;
      final origSnap = originExtra.currency;
      if (origSnap != null && origSnap.isValid) {
        originExtra.currency = CurrencySnapshot(
          sourceCode: origSnap.sourceCode,
          sourceGross: origSnap.sourceGross + partialSource,
          assetCode: origSnap.assetCode,
          assetNet: (origSnap.assetNet ?? origin.moneyMinor) + partialDeducted,
          baseCode: origSnap.baseCode,
          baseAmount: (origSnap.baseAmount ?? BigInt.zero) + partialBase,
        );
      }
      await (db.update(
        db.records,
      )..where((t) => t.recordId.equals(origin.recordId))).write(
        RecordsCompanion(
          moneyMinor: Value(restoredMoney),
          extraInfo: Value(originExtra.encode()),
        ),
      );
    }
  }
}

/// Re-synchronizes `credit_info.inst` on affected credit cards after deleting
/// installment-generated bill(s) so uncredited installment debt stays conserved
/// (`盲区 2 ③`), while preserving `installment.credited` for UI repost detection.
Future<void> syncAffectedInstallmentCreditInfoAfterDelete(
  AppDatabase db,
  Iterable<LedgerRecord> deletedRows,
) async {
  final affectedInstallmentIds = <int>{
    for (final r in deletedRows)
      if (parseInstallmentRecordKey(r.installment) case final parsed?)
        parsed.installmentId,
  };
  if (affectedInstallmentIds.isEmpty) return;

  for (final instId in affectedInstallmentIds) {
    final inst = await (db.select(
      db.installments,
    )..where((t) => t.id.equals(instId))).getSingleOrNull();
    if (inst == null) continue;
    final InstallmentExtra exi;
    try {
      exi = InstallmentExtra.parse(inst.exi);
    } on Failure {
      continue;
    }
    final asset = await (db.select(
      db.assets,
    )..where((t) => t.id.equals(inst.assetId))).getSingleOrNull();
    if (asset == null || asset.type != AssetType.credit) continue;

    final liveRows = await db
        .customSelect(
          'SELECT installment FROM record WHERE installment LIKE ?',
          variables: [Variable.withString('$instId-%')],
        )
        .get();
    final livePeriods = <int>{
      for (final row in liveRows)
        if (parseInstallmentRecordKey(row.read<String?>('installment'))
            case final p? when p.installmentId == instId)
          p.period,
    };
    final List<int> credited;
    try {
      credited = parseCreditedPeriods(inst.credited, maxPeriod: inst.periods);
    } on Failure {
      continue;
    }
    final effective = computeEffectiveLiveInstallmentLiability(
      installmentId: inst.id,
      principalMinor: inst.principalMinor,
      periods: inst.periods,
      chargeMinor: inst.chargeMinor,
      chargeWay: inst.chargeWay,
      calWay: inst.calWay,
      remainderIn: inst.remainderIn,
      startDateMs: inst.startDate,
      creditedPeriods: credited,
      livePeriods: livePeriods,
      extra: exi,
    );
    try {
      final nextCreditInfo = syncCreditInfoInstallment(
        currentCreditInfoJson: asset.creditInfo,
        installmentId: inst.id,
        remainingPrincipalMinor: effective.remainingPrincipalMinor,
        remainingFeeMinor: effective.remainingFeeMinor,
        isFinished: effective.isFinished,
        principalCounted: exi.principalCounted,
        interestCounted: exi.interestCounted,
      );
      await (db.update(db.assets)..where((t) => t.id.equals(asset.id))).write(
        AssetsCompanion(creditInfo: Value(nextCreditInfo)),
      );
    } on Failure {
      continue;
    }
  }
}

/// Resolves the account currency of [r] in [db], falling back to
/// `extra.currency.sourceCode` for accountless (`noRef`) foreign-currency bills
/// (`P1-01`).
Future<String> resolveRecordAccountCurrencyInDb(
  AppDatabase db,
  LedgerRecord r,
) async {
  final snap = RecordExtra.parse(r.extraInfo).currency;
  final ac = normalizeCurrency(snap?.assetCode);
  if (ac != null) return ac;
  final aid = r.type == RecordType.reimbursable
      ? effectiveReimburseAssetId(r.fromAssetId, r.assetId)
      : r.assetId;
  if (aid == noRef) {
    return normalizeCurrency(snap?.sourceCode) ?? baseCurrency;
  }
  final asset = await (db.select(
    db.assets,
  )..where((t) => t.id.equals(aid))).getSingleOrNull();
  return normalizeCurrency(asset?.currency) ??
      normalizeCurrency(snap?.sourceCode) ??
      baseCurrency;
}

/// Removes [deletedChildIds] from [originId]'s `rel_info.{lrefundi,lreimbursei}`
/// and re-anchors surviving sibling linked children's `LinkedBill.baseAmount` &
/// child `extra_info.curr.bm` (`P1-03`).
Future<void> unlinkAndReanchorSurvivingOrigin(
  AppDatabase db, {
  required String originId,
  required Set<String> deletedChildIds,
}) async {
  final origin = await (db.select(
    db.records,
  )..where((t) => t.recordId.equals(originId))).getSingleOrNull();
  if (origin == null) return;
  final rel = RecordRelations.parse(origin.relInfo);
  BillLinks? without(BillLinks? links) => links == null
      ? null
      : BillLinks(
          children: [
            for (final c in links.children)
              if (!deletedChildIds.contains(c.billId)) c,
          ],
          originId: links.originId,
        );
  rel.refunds = without(rel.refunds);
  rel.reimbursements = without(rel.reimbursements);
  final remainingRefunds = rel.refunds?.children ?? const <LinkedBill>[];
  final remainingReimbs = rel.reimbursements?.children ?? const <LinkedBill>[];
  List<({String recordId, bool isRefund, BigInt baseAmount})> reanchoredSnaps =
      const [];
  if (remainingRefunds.isNotEmpty || remainingReimbs.isNotEmpty) {
    final originCurrency = await resolveRecordAccountCurrencyInDb(db, origin);
    final originSnap = RecordExtra.parse(origin.extraInfo).currency;
    final hasFxSnap =
        originCurrency != baseCurrency ||
        (originSnap != null &&
            originSnap.isValid &&
            originSnap.baseAmount != null);
    if (hasFxSnap) {
      final originAssetNet =
          (originSnap != null &&
              originSnap.isValid &&
              normalizeCurrency(originSnap.assetCode) == originCurrency &&
              originSnap.assetNet != null)
          ? originSnap.assetNet!.abs()
          : origin.moneyMinor.abs();
      BigInt? originBaseNet;
      if (originSnap != null &&
          originSnap.isValid &&
          normalizeCurrency(originSnap.baseCode) == baseCurrency &&
          originSnap.baseAmount != null) {
        originBaseNet = originSnap.baseAmount!.abs();
      } else if (originCurrency == baseCurrency) {
        originBaseNet = originAssetNet;
      }
      if (originBaseNet != null) {
        reanchoredSnaps = await reanchorLinkedChildrenInRelationsDb(
          db,
          originCurrency: originCurrency,
          originAssetNet: originAssetNet,
          originBaseNet: originBaseNet,
          relations: rel,
        );
      }
    }
  }
  await (db.update(db.records)..where((t) => t.recordId.equals(originId)))
      .write(RecordsCompanion(relInfo: Value(rel.encode())));
  await applyReanchoredChildSnapshotsDb(db, reanchoredSnaps);
}

/// Re-anchors surviving refund/reimbursement `LinkedBill.baseAmount` entries in
/// [relations] in chronological order against `(originAssetNet, originBaseNet)`.
Future<List<({String recordId, bool isRefund, BigInt baseAmount})>>
reanchorLinkedChildrenInRelationsDb(
  AppDatabase db, {
  required String originCurrency,
  required BigInt originAssetNet,
  required BigInt originBaseNet,
  required RecordRelations relations,
}) async {
  final refundList = List<LinkedBill>.of(
    relations.refunds?.children ?? const [],
  );
  final reimbList = List<LinkedBill>.of(
    relations.reimbursements?.children ?? const [],
  );
  final allChildIds = <String>[
    for (final l in refundList)
      if (l.billId.trim().isNotEmpty) l.billId.trim(),
    for (final l in reimbList)
      if (l.billId.trim().isNotEmpty) l.billId.trim(),
  ];
  final childTimeById = <String, int>{};
  if (allChildIds.isNotEmpty) {
    final rows = await (db.select(
      db.records,
    )..where((t) => t.recordId.isIn(allChildIds))).get();
    for (final r in rows) {
      childTimeById[r.recordId] = r.recordTime;
    }
  }

  final ordered =
      <({bool isRefund, int idx, int time, int order})>[
        for (var i = 0; i < refundList.length; i++)
          (
            isRefund: true,
            idx: i,
            time: childTimeById[refundList[i].billId.trim()] ?? 0,
            order: i,
          ),
        for (var i = 0; i < reimbList.length; i++)
          (
            isRefund: false,
            idx: i,
            time: childTimeById[reimbList[i].billId.trim()] ?? 0,
            order: refundList.length + i,
          ),
      ]..sort((a, b) {
        final cmp = a.time.compareTo(b.time);
        return cmp != 0 ? cmp : a.order.compareTo(b.order);
      });

  var prevAsset = BigInt.zero;
  var prevBase = BigInt.zero;
  final updates = <({String recordId, bool isRefund, BigInt baseAmount})>[];
  for (final slot in ordered) {
    final link = slot.isRefund ? refundList[slot.idx] : reimbList[slot.idx];
    final linkAsset =
        (normalizeCurrency(link.assetCode) == originCurrency &&
            link.assetAmount != null)
        ? link.assetAmount!.abs()
        : link.amount.abs();
    final anchoredBm = computeAnchoredLinkedBaseMinor(
      childAssetMinor: linkAsset,
      originAssetNet: originAssetNet,
      originBaseNet: originBaseNet,
      prevSettledAssetMinor: prevAsset,
      prevSettledBaseMinor: prevBase,
      fallbackLiveBaseMinor: link.baseAmount?.abs(),
    );
    prevAsset += linkAsset;
    prevBase += anchoredBm;
    final updatedLink = LinkedBill(
      billId: link.billId,
      amount: link.amount,
      assetCode: link.assetCode ?? originCurrency,
      assetAmount: link.assetAmount ?? linkAsset,
      baseCode: baseCurrency,
      baseAmount: anchoredBm,
    );
    if (slot.isRefund) {
      refundList[slot.idx] = updatedLink;
    } else {
      reimbList[slot.idx] = updatedLink;
    }
    if (link.billId.trim().isNotEmpty) {
      updates.add((
        recordId: link.billId.trim(),
        isRefund: slot.isRefund,
        baseAmount: anchoredBm,
      ));
    }
  }

  if (relations.refunds != null) {
    relations.refunds = BillLinks(
      children: refundList,
      originId: relations.refunds!.originId,
    );
  }
  if (relations.reimbursements != null) {
    relations.reimbursements = BillLinks(
      children: reimbList,
      originId: relations.reimbursements!.originId,
    );
  }
  return updates;
}

/// Updates surviving linked child records' `extra_info.curr.bm` after
/// [reanchorLinkedChildrenInRelationsDb].
Future<void> applyReanchoredChildSnapshotsDb(
  AppDatabase db,
  List<({String recordId, bool isRefund, BigInt baseAmount})>
  reanchoredChildSnaps,
) async {
  for (final item in reanchoredChildSnaps) {
    final childRow = await (db.select(
      db.records,
    )..where((t) => t.recordId.equals(item.recordId))).getSingleOrNull();
    if (childRow == null) continue;
    final childExtra = RecordExtra.parse(childRow.extraInfo);
    final curSnap = childExtra.currency;
    if (curSnap == null || !curSnap.isValid) continue;
    childExtra.currency = CurrencySnapshot(
      sourceCode: curSnap.sourceCode,
      sourceGross: curSnap.sourceGross,
      assetCode: curSnap.assetCode,
      assetNet: curSnap.assetNet,
      baseCode: baseCurrency,
      baseAmount: item.isRefund ? -item.baseAmount : item.baseAmount,
      assetDiscount: curSnap.assetDiscount,
      baseDiscount: curSnap.baseDiscount,
    );
    await (db.update(db.records)
          ..where((t) => t.recordId.equals(item.recordId)))
        .write(RecordsCompanion(extraInfo: Value(childExtra.encode())));
  }
}
