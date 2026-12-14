import 'dart:convert';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../ledger/asset_json.dart';
import '../ledger/effects.dart';
import '../ledger/record_extra.dart';
import '../ledger/record_relations.dart';
import '../model/codes.dart';
import 'asset_overview.dart';
import 'debt_rules.dart';
import 'fixed_deposit.dart';
import 'installment_rules.dart';

/// Severity level for an ADR-012 Data Health Check finding.
enum DataHealthSeverity { error, warning, info }

/// Classification of an ADR-012 Data Health Check finding.
enum DataHealthIssueKind {
  ordinaryBalanceDrift,
  debtPrincipalDrift,
  creditNegativeLimit,
  creditInitialOffsetInfo,
  creditInstallmentDrift,
  savingsProgressDrift,
  orphanTagRecord,
  orphanAttachment,
  missingBookRef,
  missingCategoryRef,
  missingAssetRef,
  brokenRelationLink,
  malformedJson,
  invalidRecord,
}

/// Asset projection used by pure ADR-012 Data Health Check rules.
final class HealthAssetRow {
  const HealthAssetRow({
    required this.id,
    required this.name,
    required this.type,
    this.subType = RecordDirection.none,
    this.status = AssetStatus.active,
    required this.balanceMinor,
    required this.initMoneyMinor,
    this.currency,
    this.extraInfo,
    this.loanInfo,
    this.creditInfo,
    this.fixedDepositInfo,
  });

  final int id;
  final String name;
  final int type;
  final int subType;
  final int status;
  final BigInt balanceMinor;
  final BigInt initMoneyMinor;
  final String? currency;
  final String? extraInfo;
  final String? loanInfo;
  final String? creditInfo;
  final String? fixedDepositInfo;
}

/// Record projection used by pure ADR-012 Data Health Check rules.
final class HealthRecordRow {
  const HealthRecordRow({
    required this.recordId,
    required this.type,
    this.subType = RecordDirection.none,
    required this.moneyMinor,
    this.discountMinor,
    required this.recordTime,
    this.createDate,
    this.recordCatId = noRef,
    this.assetId = noRef,
    this.fromAssetId = noRef,
    this.toAssetId = noRef,
    required this.accountBookId,
    this.installment,
    this.relInfo,
    this.extraInfo,
  });

  final String recordId;
  final int type;
  final int subType;
  final BigInt moneyMinor;
  final BigInt? discountMinor;
  final int recordTime;
  final int? createDate;
  final int recordCatId;
  final int assetId;
  final int fromAssetId;
  final int toAssetId;
  final int accountBookId;
  final String? installment;
  final String? relInfo;
  final String? extraInfo;
}

/// Account book projection for reference & JSON checks.
final class HealthBookRow {
  const HealthBookRow({required this.id, required this.name, this.extraInfo});

  final int id;
  final String name;
  final String? extraInfo;
}

/// Category projection for reference & JSON checks.
final class HealthCategoryRow {
  const HealthCategoryRow({
    required this.id,
    required this.name,
    required this.accountBookId,
    this.parentCatId = noRef,
    this.extraInfo,
  });

  final int id;
  final String name;
  final int accountBookId;
  final int parentCatId;
  final String? extraInfo;
}

/// Tag projection for orphan `tag_record` & JSON checks.
final class HealthTagRow {
  const HealthTagRow({required this.tagId, required this.name, this.extraInfo});

  final String tagId;
  final String name;
  final String? extraInfo;
}

/// `tag_record` join row projection.
final class HealthTagRecordRow {
  const HealthTagRecordRow({required this.tagId, required this.recordId});

  final String tagId;
  final String recordId;
}

/// Optional JSON column projection for auxiliary tables (`budget`, `money_save_plan`, etc.).
final class HealthAuxJsonRow {
  const HealthAuxJsonRow({
    required this.table,
    required this.rowKey,
    required this.column,
    this.rawJson,
  });

  final String table;
  final String rowKey;
  final String column;
  final String? rawJson;
}

/// Single diagnostic finding produced by [evaluateDataHealth].
final class DataHealthIssue {
  const DataHealthIssue({
    required this.kind,
    required this.severity,
    required this.title,
    required this.description,
    required this.repairable,
    this.assetId,
    this.relatedAssetIds = const <int>[],
    this.planId,
    this.recordId,
    this.tagId,
    this.cachedMinor,
    this.expectedMinor,
    this.currency,
  });

  final DataHealthIssueKind kind;
  final DataHealthSeverity severity;
  final String title;
  final String description;
  final bool repairable;
  final int? assetId;
  final List<int> relatedAssetIds;
  final int? planId;
  final String? recordId;
  final String? tagId;
  final BigInt? cachedMinor;
  final BigInt? expectedMinor;
  final String? currency;
}

/// Exact balance repair patch for an ordinary/savings/investment account
/// (`asset.type != 4 && asset.type != 6`).
final class OrdinaryBalanceRepairPatch {
  const OrdinaryBalanceRepairPatch({
    required this.assetId,
    required this.assetName,
    required this.previousBalanceMinor,
    required this.expectedBalanceMinor,
    required this.currency,
  });

  final int assetId;
  final String assetName;
  final BigInt previousBalanceMinor;
  final BigInt expectedBalanceMinor;
  final String currency;
}

/// Exact principal & status repair patch for a debt account (`asset.type == 4`).
final class DebtPrincipalRepairPatch {
  const DebtPrincipalRepairPatch({
    required this.assetId,
    required this.assetName,
    required this.previousBalanceMinor,
    required this.expectedBalanceMinor,
    required this.previousStatus,
    required this.expectedStatus,
    required this.encodedLoanInfo,
    required this.currency,
  });

  final int assetId;
  final String assetName;
  final BigInt previousBalanceMinor;
  final BigInt expectedBalanceMinor;
  final int previousStatus;
  final int expectedStatus;
  final String encodedLoanInfo;
  final String currency;
}

/// Exact cleanup patch for an orphan `tag_record` join row.
final class OrphanTagRecordRepairPatch {
  const OrphanTagRecordRepairPatch({
    required this.tagId,
    required this.recordId,
  });

  final String tagId;
  final String recordId;
}

/// Savings plan projection for `saved_money_minor` drift inspection (`P-11`).
final class HealthSavingsPlanRow {
  const HealthSavingsPlanRow({
    required this.id,
    required this.name,
    required this.savedMoneyMinor,
    this.extraInfo,
  });

  final int id;
  final String name;
  final BigInt savedMoneyMinor;
  final String? extraInfo;
}

/// Savings plan check-in row projection (`money_save_plan_record`).
final class HealthSavingsPlanRecordRow {
  const HealthSavingsPlanRecordRow({
    required this.id,
    required this.planId,
    required this.recordMoneyMinor,
    this.recordId,
  });

  final int id;
  final int planId;
  final BigInt recordMoneyMinor;
  final String? recordId;
}

/// Installment plan projection for `credit_info.inst` conservation checks (`P-11`).
final class HealthInstallmentRow {
  const HealthInstallmentRow({
    required this.id,
    required this.name,
    required this.assetId,
    required this.principalMinor,
    required this.chargeMinor,
    required this.periods,
    required this.chargeWay,
    required this.calWay,
    required this.remainderIn,
    required this.startDate,
    required this.nextPeriod,
    this.credited,
    this.exi,
  });

  final int id;
  final String name;
  final int assetId;
  final BigInt principalMinor;
  final BigInt chargeMinor;
  final int periods;
  final int chargeWay;
  final int calWay;
  final int remainderIn;
  final int startDate;
  final int nextPeriod;
  final String? credited;
  final String? exi;
}

/// Repair patch for drifted `money_save_plan.saved_money_minor`.
final class SavingsProgressRepairPatch {
  const SavingsProgressRepairPatch({
    required this.planId,
    required this.planName,
    required this.previousSavedMinor,
    required this.expectedSavedMinor,
  });

  final int planId;
  final String planName;
  final BigInt previousSavedMinor;
  final BigInt expectedSavedMinor;
}

/// Repair patch for drifted `asset.credit_info` `inst[]` array on a credit card.
final class CreditInstallmentRepairPatch {
  const CreditInstallmentRepairPatch({
    required this.assetId,
    required this.assetName,
    required this.encodedCreditInfo,
  });

  final int assetId;
  final String assetName;
  final String? encodedCreditInfo;
}

/// Complete ADR-012 Data Health Check report and deterministic repair plan.
final class DataHealthReport {
  const DataHealthReport({
    required this.checkedAtMs,
    required this.checkedAssetCount,
    required this.checkedRecordCount,
    required this.checkedTagRecordCount,
    required this.issues,
    required this.ordinaryRepairs,
    required this.debtRepairs,
    required this.orphanTagRepairs,
    this.savingsRepairs = const [],
    this.creditInstallmentRepairs = const [],
    this.orphanAttachmentRepairs = const [],
  });

  final int checkedAtMs;
  final int checkedAssetCount;
  final int checkedRecordCount;
  final int checkedTagRecordCount;
  final List<DataHealthIssue> issues;
  final List<OrdinaryBalanceRepairPatch> ordinaryRepairs;
  final List<DebtPrincipalRepairPatch> debtRepairs;
  final List<OrphanTagRecordRepairPatch> orphanTagRepairs;
  final List<SavingsProgressRepairPatch> savingsRepairs;
  final List<CreditInstallmentRepairPatch> creditInstallmentRepairs;
  final List<String> orphanAttachmentRepairs;

  int get errorCount =>
      issues.where((i) => i.severity == DataHealthSeverity.error).length;

  int get warningCount =>
      issues.where((i) => i.severity == DataHealthSeverity.warning).length;

  int get infoCount =>
      issues.where((i) => i.severity == DataHealthSeverity.info).length;

  int get repairableCount =>
      ordinaryRepairs.length +
      debtRepairs.length +
      orphanTagRepairs.length +
      savingsRepairs.length +
      creditInstallmentRepairs.length +
      orphanAttachmentRepairs.length;

  bool get isHealthy => errorCount == 0 && warningCount == 0;
}

String _fmtMoney(BigInt minor, String currency) {
  final safeCode = RegExp(r'^[A-Z]{3,8}$').hasMatch(currency)
      ? currency
      : 'CNY';
  return '$safeCode ${Money.minor(minor, safeCode).decimal}';
}

bool _isValidJsonMapText(String? raw) {
  if (raw == null || raw.trim().isEmpty) return true;
  try {
    final decoded = jsonDecode(raw);
    return decoded is Map<String, Object?>;
  } on FormatException {
    return false;
  }
}

bool _hasTimezoneInvariantInstallmentDateInversion({
  required HealthInstallmentRow inst,
  required Map<int, InstallmentPeriodOverride> overrides,
  required List<InstallmentPeriodItem> localSchedule,
}) {
  var localInverted = false;
  for (var i = 1; i < localSchedule.length; i++) {
    if (localSchedule[i].plannedDateMs < localSchedule[i - 1].plannedDateMs) {
      localInverted = true;
      break;
    }
  }
  if (!localInverted) return false;

  // Verify whether any standard UTC offset (-12:00..+14:00 in 15-min steps)
  // makes the `start_date`-anchored schedule monotonic, preventing false
  // `malformedJson` errors when a valid snapshot is inspected across timezones.
  for (var quarter = -48; quarter <= 56; quarter++) {
    final offsetMs = quarter * 15 * 60000;
    final startUtc = DateTime.fromMillisecondsSinceEpoch(
      inst.startDate + offsetMs,
      isUtc: true,
    );
    final y0 = startUtc.year;
    final m0 = startUtc.month;
    final d0 = startUtc.day;
    var prevDayKey = -1;
    var monotonic = true;
    for (var p = 1; p <= inst.periods; p++) {
      final ovDateMs = overrides[p]?.plannedDateMs;
      final int dayKey;
      if (ovDateMs != null) {
        final dt = DateTime.fromMillisecondsSinceEpoch(
          ovDateMs + offsetMs,
          isUtc: true,
        );
        dayKey = dt.year * 10000 + dt.month * 100 + dt.day;
      } else {
        final zeroBasedMonth = y0 * 12 + (m0 - 1) + (p - 1);
        final y = zeroBasedMonth ~/ 12;
        final m = (zeroBasedMonth % 12) + 1;
        final maxDay = DateTime.utc(y, m + 1, 0).day;
        final d = d0 > maxDay ? maxDay : d0;
        dayKey = y * 10000 + m * 100 + d;
      }
      if (dayKey < prevDayKey) {
        monotonic = false;
        break;
      }
      prevDayKey = dayKey;
    }
    if (monotonic) return false;
  }
  return true;
}

/// Runs the pure ADR-012 Data Health Check over a ledger snapshot (`R1..R5`).
///
/// Key invariants:
/// - Ordinary/Savings/Investment (`asset.type != 4 && asset.type != 6`):
///   compares `balanceMinor` vs `initMoneyMinor + sum(balanceEffects)`.
/// - Debt (`asset.type == 4`): compares `balanceMinor` and `status` vs
///   `recomputeDebtPrincipal`.
/// - Credit Card (`asset.type == 6`): `initMoneyMinor` is fixed credit limit,
///   NEVER initial balance! Never adds `initMoneyMinor` into credit card
///   balance, never auto-mutates credit card `balanceMinor`, validates
///   `initMoneyMinor >= 0` & `credit_info` JSON, and reports
///   `sum(balanceEffects)` vs `balanceMinor` as `info` if initial debt/surplus
///   existed at card creation.
/// - Checks orphan `tag_record`, missing book/category/asset refs, broken
///   `rel_info` links, and malformed JSON columns.
DataHealthReport evaluateDataHealth({
  required List<HealthAssetRow> assets,
  required List<HealthRecordRow> records,
  required List<HealthBookRow> books,
  required List<HealthCategoryRow> categories,
  required List<HealthTagRow> tags,
  required List<HealthTagRecordRow> tagRecords,
  List<HealthAuxJsonRow> auxJsonRows = const [],
  List<HealthSavingsPlanRow>? savingsPlans,
  List<HealthSavingsPlanRecordRow>? savingsPlanRecords,
  List<HealthInstallmentRow>? installments,
  List<String> orphanAttachmentNames = const [],
  RateTable? rates,
  required int nowMs,
}) {
  final effectiveRates = rates ?? RateTable(const {});
  final sortedAssets = [...assets]..sort((a, b) => a.id.compareTo(b.id));
  final assetsById = <int, HealthAssetRow>{
    for (final a in sortedAssets) a.id: a,
  };
  final booksById = <int, HealthBookRow>{for (final b in books) b.id: b};
  final categoriesById = <int, HealthCategoryRow>{
    for (final c in categories) c.id: c,
  };
  final tagsById = <String, HealthTagRow>{for (final t in tags) t.tagId: t};
  final recordsById = <String, HealthRecordRow>{
    for (final r in records) r.recordId: r,
  };
  final depositAssetIdsByDeductionRecordId = <String, List<int>>{};
  for (final a in sortedAssets) {
    if (a.type != AssetType.debt) continue;
    if (a.loanInfo == null || a.loanInfo!.trim().isEmpty) continue;
    try {
      for (final dedRid in LoanInfo.parse(a.loanInfo).allDeductionRecordIds) {
        final list = depositAssetIdsByDeductionRecordId.putIfAbsent(
          dedRid,
          () => <int>[],
        );
        if (!list.contains(a.id)) list.add(a.id);
      }
    } catch (_) {}
  }

  final issues = <DataHealthIssue>[];
  final ordinaryRepairs = <OrdinaryBalanceRepairPatch>[];
  final debtRepairs = <DebtPrincipalRepairPatch>[];
  final orphanTagRepairs = <OrphanTagRecordRepairPatch>[];
  final savingsRepairs = <SavingsProgressRepairPatch>[];
  final creditInstallmentRepairs = <CreditInstallmentRepairPatch>[];
  final orphanAttachmentRepairs = <String>[];

  // Track assets touched by records whose JSON or type could not be parsed cleanly
  // so auto-repair never overwrites an account balance from an incomplete sum.
  final taintedAssetIds = <int>{};
  void taintRecordAssets(HealthRecordRow r) {
    if (r.assetId != noRef) taintedAssetIds.add(r.assetId);
    if (r.fromAssetId != noRef) taintedAssetIds.add(r.fromAssetId);
    if (r.toAssetId != noRef) taintedAssetIds.add(r.toAssetId);
  }

  // 1. Validate auxiliary JSON columns on books, categories, tags, and plans.
  for (final b in books) {
    if (!_isValidJsonMapText(b.extraInfo)) {
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.malformedJson,
          severity: DataHealthSeverity.error,
          title: '账本「${b.name}」扩展 JSON 损坏',
          description: 'account_book(id=${b.id}).extra_info 不是合法的 JSON 对象。',
          repairable: false,
        ),
      );
    }
  }
  for (final c in categories) {
    if (!_isValidJsonMapText(c.extraInfo)) {
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.malformedJson,
          severity: DataHealthSeverity.error,
          title: '分类「${c.name}」扩展 JSON 损坏',
          description: 'record_category(id=${c.id}).extra_info 不是合法的 JSON 对象。',
          repairable: false,
        ),
      );
    }
  }
  for (final t in tags) {
    if (!_isValidJsonMapText(t.extraInfo)) {
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.malformedJson,
          severity: DataHealthSeverity.error,
          title: '标签「${t.name}」扩展 JSON 损坏',
          description: 'tag(tag_id=${t.tagId}).extra_info 不是合法的 JSON 对象。',
          repairable: false,
          tagId: t.tagId,
        ),
      );
    }
  }
  for (final aux in auxJsonRows) {
    if (!_isValidJsonMapText(aux.rawJson)) {
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.malformedJson,
          severity: DataHealthSeverity.error,
          title: '${aux.table} 扩展 JSON 损坏',
          description:
              '${aux.table}(${aux.rowKey}).${aux.column} 不是合法的 JSON 对象。',
          repairable: false,
        ),
      );
    }
  }

  // 2. Scan all records: check refs, JSON columns, broken rel_info links, and accumulate balanceEffects.
  final effectsByAsset = <int, BigInt>{};
  final parsedCurrencyByRecordId = <String, CurrencySnapshot?>{};

  for (final r in records) {
    if (!booksById.containsKey(r.accountBookId)) {
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.missingBookRef,
          severity: DataHealthSeverity.error,
          title: '账单缺失所属账本引用',
          description:
              '账单 ${r.recordId} 引用的账本 ID (${r.accountBookId}) 在 account_book 表中不存在。',
          repairable: false,
          recordId: r.recordId,
        ),
      );
    }

    if (r.recordCatId != noRef && !categoriesById.containsKey(r.recordCatId)) {
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.missingCategoryRef,
          severity: DataHealthSeverity.warning,
          title: '账单引用了不存在的分类',
          description:
              '账单 ${r.recordId} 引用的分类 ID (${r.recordCatId}) 在 record_category 表中不存在。',
          repairable: false,
          recordId: r.recordId,
        ),
      );
    }

    for (final refEntry in <(String, int)>[
      ('asset_id', r.assetId),
      ('from_asset_id', r.fromAssetId),
      ('to_asset_id', r.toAssetId),
    ]) {
      final col = refEntry.$1;
      final aid = refEntry.$2;
      if (aid != noRef && !assetsById.containsKey(aid)) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.missingAssetRef,
            severity: DataHealthSeverity.warning,
            title: '账单引用了不存在的账户',
            description: '账单 ${r.recordId} 的 $col ($aid) 在 asset 表中不存在。',
            repairable: false,
            recordId: r.recordId,
            assetId: aid,
          ),
        );
      }
    }

    CurrencySnapshot? currSnapshot;
    if (r.extraInfo != null && r.extraInfo!.trim().isNotEmpty) {
      try {
        final parsedExtra = RecordExtra.parse(r.extraInfo);
        currSnapshot = parsedExtra.currency;
        // Force validation of advance bill info if present.
        parsedExtra.advance;

        final adbiOriginId = parsedExtra.raw['adbi_origin_id'];
        if (adbiOriginId is String &&
            adbiOriginId.trim().isNotEmpty &&
            !recordsById.containsKey(adbiOriginId.trim())) {
          issues.add(
            DataHealthIssue(
              kind: DataHealthIssueKind.brokenRelationLink,
              severity: DataHealthSeverity.warning,
              title: '账单关联关系断链（预收/预支原单）',
              description:
                  '账单 ${r.recordId} 的 adbi_origin_id 指向不存在的原预收/预支账单 ${adbiOriginId.trim()}。',
              repairable: false,
              recordId: r.recordId,
            ),
          );
        }
        final adbiSettledId = parsedExtra.raw['adbi_settled_id'];
        if (adbiSettledId is String &&
            adbiSettledId.trim().isNotEmpty &&
            !recordsById.containsKey(adbiSettledId.trim())) {
          issues.add(
            DataHealthIssue(
              kind: DataHealthIssueKind.brokenRelationLink,
              severity: DataHealthSeverity.warning,
              title: '账单关联关系断链（预收/预支结算子单）',
              description:
                  '账单 ${r.recordId} 的 adbi_settled_id 指向不存在的结算账单 ${adbiSettledId.trim()}。',
              repairable: false,
              recordId: r.recordId,
            ),
          );
        }
      } catch (_) {
        taintRecordAssets(r);
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.malformedJson,
            severity: DataHealthSeverity.error,
            title: '账单扩展信息 JSON 损坏',
            description: '账单 ${r.recordId} 的 extra_info 无法解析，已跳过涉及账户的自动余额改写。',
            repairable: false,
            recordId: r.recordId,
          ),
        );
      }
    }
    parsedCurrencyByRecordId[r.recordId] = currSnapshot;

    final recordRelatedAssetIds = <int>[
      if (r.assetId != noRef) r.assetId,
      if (r.fromAssetId != noRef && r.fromAssetId != r.assetId) r.fromAssetId,
      if (r.toAssetId != noRef &&
          r.toAssetId != r.assetId &&
          r.toAssetId != r.fromAssetId)
        r.toAssetId,
    ];
    final directDepositHosts = depositAssetIdsByDeductionRecordId[r.recordId];
    if (directDepositHosts != null) {
      for (final hid in directDepositHosts) {
        if (!recordRelatedAssetIds.contains(hid)) {
          recordRelatedAssetIds.add(hid);
        }
      }
    }
    void addLinkedRecordAssets(String? targetId) {
      if (targetId == null || targetId.trim().isEmpty) return;
      final trimmedTarget = targetId.trim();
      final linkedDepositHosts =
          depositAssetIdsByDeductionRecordId[trimmedTarget];
      if (linkedDepositHosts != null) {
        for (final hid in linkedDepositHosts) {
          if (!recordRelatedAssetIds.contains(hid)) {
            recordRelatedAssetIds.add(hid);
          }
        }
      }
      final target = recordsById[trimmedTarget];
      if (target == null) return;
      for (final aid in <int>[
        target.assetId,
        target.fromAssetId,
        target.toAssetId,
      ]) {
        if (aid != noRef && !recordRelatedAssetIds.contains(aid)) {
          recordRelatedAssetIds.add(aid);
        }
      }
    }

    if (r.extraInfo != null && r.extraInfo!.trim().isNotEmpty) {
      try {
        final parsedExtra = RecordExtra.parse(r.extraInfo);
        if (parsedExtra.raw['adbi_origin_id'] case final String aoid) {
          addLinkedRecordAssets(aoid);
        }
        if (parsedExtra.raw['adbi_settled_id'] case final String asid) {
          addLinkedRecordAssets(asid);
        }
      } catch (_) {}
    }
    if (r.relInfo != null && r.relInfo!.trim().isNotEmpty) {
      try {
        final rel = RecordRelations.parse(r.relInfo);
        addLinkedRecordAssets(rel.refunds?.originId);
        addLinkedRecordAssets(rel.reimbursements?.originId);
        addLinkedRecordAssets(rel.transferFee?.parentId);
      } catch (_) {}
    }
    final recordPrimaryAssetId = recordRelatedAssetIds.isEmpty
        ? null
        : recordRelatedAssetIds.first;
    final primaryAssetRow = recordPrimaryAssetId != null
        ? assetsById[recordPrimaryAssetId]
        : null;
    final recordCurr =
        normalizeCurrency(currSnapshot?.sourceCode) ??
        normalizeCurrency(primaryAssetRow?.currency) ??
        effectiveRates.base;

    if (r.discountMinor != null && r.discountMinor! < BigInt.zero) {
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.invalidRecord,
          severity: DataHealthSeverity.error,
          title: '账单优惠金额为负数',
          description:
              '账单 ${r.recordId} 的 discount_minor (${_fmtMoney(r.discountMinor!, recordCurr)}) 小于 0。',
          repairable: false,
          assetId: recordPrimaryAssetId,
          relatedAssetIds: recordRelatedAssetIds,
          recordId: r.recordId,
          cachedMinor: r.discountMinor,
          currency: recordCurr,
        ),
      );
    } else if (r.discountMinor != null &&
        r.discountMinor! > BigInt.zero &&
        r.type != RecordType.expense &&
        r.type != RecordType.income &&
        r.type != RecordType.transfer &&
        r.type != RecordType.repay) {
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.invalidRecord,
          severity: DataHealthSeverity.warning,
          title: '非优惠账单类型携带优惠金额',
          description:
              '账单 ${r.recordId} (type=${r.type}) 不支持优惠，但存在正 discount_minor (${_fmtMoney(r.discountMinor!, recordCurr)})。',
          repairable: false,
          assetId: recordPrimaryAssetId,
          relatedAssetIds: recordRelatedAssetIds,
          recordId: r.recordId,
          cachedMinor: r.discountMinor,
          currency: recordCurr,
        ),
      );
    } else if (r.discountMinor != null &&
        r.discountMinor! > BigInt.zero &&
        ((r.type == RecordType.transfer &&
                (currSnapshot == null ||
                    !currSnapshot.isValid ||
                    currSnapshot.assetNet == null)) ||
            (r.type == RecordType.repay &&
                (currSnapshot == null || !currSnapshot.isValid)))) {
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.invalidRecord,
          severity: DataHealthSeverity.warning,
          title: '立减转账/还款账单缺失到账快照',
          description:
              '账单 ${r.recordId} 含正立减金额但缺失有效的 extra_info.curr 快照，可能影响转入到账或债务冲抵核对。',
          repairable: false,
          assetId: recordPrimaryAssetId,
          relatedAssetIds: recordRelatedAssetIds,
          recordId: r.recordId,
        ),
      );
    }

    if (r.relInfo != null && r.relInfo!.trim().isNotEmpty) {
      try {
        final rel = RecordRelations.parse(r.relInfo);
        final refunds = rel.refunds;
        final reimbursements = rel.reimbursements;
        final transferFee = rel.transferFee;

        void checkLinkedRecord(String? targetId, String relationName) {
          if (targetId == null || targetId.trim().isEmpty) return;
          if (!recordsById.containsKey(targetId)) {
            issues.add(
              DataHealthIssue(
                kind: DataHealthIssueKind.brokenRelationLink,
                severity: DataHealthSeverity.warning,
                title: '账单关联关系断链（$relationName）',
                description:
                    '账单 ${r.recordId} 的 rel_info 指向不存在的关联账单 $targetId。',
                repairable: false,
                recordId: r.recordId,
              ),
            );
          }
        }

        checkLinkedRecord(refunds?.originId, '退款原单');
        for (final child in refunds?.children ?? const <LinkedBill>[]) {
          checkLinkedRecord(child.billId, '退款子单');
        }
        checkLinkedRecord(reimbursements?.originId, '报销原单');
        for (final child in reimbursements?.children ?? const <LinkedBill>[]) {
          checkLinkedRecord(child.billId, '报销收款子单');
        }
        checkLinkedRecord(transferFee?.parentId, '转账手续费父单');
      } catch (_) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.malformedJson,
            severity: DataHealthSeverity.error,
            title: '账单关联信息 JSON 损坏',
            description: '账单 ${r.recordId} 的 rel_info 格式损坏无法解析。',
            repairable: false,
            recordId: r.recordId,
          ),
        );
      }
    }

    try {
      final deltas = balanceEffects(
        EntryFacts(
          type: r.type,
          subType: r.subType,
          moneyMinor: r.moneyMinor,
          assetId: r.assetId,
          fromAssetId: r.fromAssetId,
          toAssetId: r.toAssetId,
          currency: currSnapshot,
        ),
      );
      for (final d in deltas) {
        effectsByAsset[d.assetId] =
            (effectsByAsset[d.assetId] ?? BigInt.zero) + d.minor;
      }
    } on Failure catch (e) {
      taintRecordAssets(r);
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.invalidRecord,
          severity: DataHealthSeverity.error,
          title: '账单余额影响异常',
          description: '账单 ${r.recordId} 无法计算余额变动：${e.message}',
          repairable: false,
          assetId: recordPrimaryAssetId,
          relatedAssetIds: recordRelatedAssetIds,
          recordId: r.recordId,
        ),
      );
    }
  }

  // 3. Check each asset by category (Credit Card / Debt / Ordinary).
  // Pre-index debt principal records by asset ID in a single O(R) pass so
  // 100k-record snapshots with many debt accounts never degrade to O(D * R).
  const debtPrincipalTypes = <int>{
    RecordType.borrowIn,
    RecordType.lendOut,
    RecordType.repay,
    RecordType.collect,
  };
  final debtRecordsByAssetId = <int, List<HealthRecordRow>>{};
  for (final r in records) {
    if (!debtPrincipalTypes.contains(r.type)) continue;
    final fromId = r.fromAssetId;
    final toId = r.toAssetId;
    if (fromId != noRef) {
      (debtRecordsByAssetId[fromId] ??= <HealthRecordRow>[]).add(r);
    }
    if (toId != noRef && toId != fromId) {
      (debtRecordsByAssetId[toId] ??= <HealthRecordRow>[]).add(r);
    }
  }

  // Pre-validate installment JSON (`exi` / `credited`) and `exi.ov` period
  // override conservation invariants so malformed or externally tampered
  // installments are always surfaced and never produce bogus credit repairs.
  final invalidInstallmentIds = <int>{};
  final installmentHealthIssues = <DataHealthIssue>[];
  if (installments != null) {
    final reportedAuxInstIds = <int>{
      for (final aux in auxJsonRows)
        if (aux.table == 'installment' && !_isValidJsonMapText(aux.rawJson))
          if (int.tryParse(aux.rowKey.replaceFirst('id=', '')) case final id?)
            id,
    };
    for (final inst in installments) {
      final boundAid = inst.assetId != noRef ? inst.assetId : null;
      try {
        if (inst.periods < 1) {
          throw const Failure(FailureCode.corruptData, '分期期数无效');
        }
        final credited = parseCreditedPeriods(
          inst.credited,
          maxPeriod: inst.periods,
        );
        final extra = InstallmentExtra.parse(inst.exi);
        extra.principalCounted;
        extra.interestCounted;
        extra.settledEarly;
        extra.settledAt;
        extra.settledPeriod;
        extra.settledPrincipalMinor;
        extra.settledFeeMinor;
        extra.waivedFeeMinor;
        extra.settledMergedPeriods;
        final overrides = extra.periodOverrides;

        if (overrides.isNotEmpty) {
          final outOfRange = overrides.keys.any(
            (p) => p < 1 || p > inst.periods,
          );
          final negativeOverride = overrides.values.any(
            (ov) =>
                (ov.principalMinor != null &&
                    ov.principalMinor! < BigInt.zero) ||
                (ov.feeMinor != null && ov.feeMinor! < BigInt.zero),
          );
          final schedule = buildInstallmentSchedule(
            installmentId: inst.id,
            principalMinor: inst.principalMinor,
            periods: inst.periods,
            chargeMinor: inst.chargeMinor,
            chargeWay: inst.chargeWay,
            calWay: inst.calWay,
            remainderIn: inst.remainderIn,
            startDateMs: inst.startDate,
            creditedPeriods: credited,
            extra: extra,
          );
          var sumP = BigInt.zero;
          var sumF = BigInt.zero;
          for (final item in schedule) {
            sumP += item.principalMinor;
            sumF += item.feeMinor;
          }
          final hasDateInversion =
              overrides.values.any((ov) => ov.plannedDateMs != null) &&
              _hasTimezoneInvariantInstallmentDateInversion(
                inst: inst,
                overrides: overrides,
                localSchedule: schedule,
              );
          if (outOfRange ||
              negativeOverride ||
              sumP != inst.principalMinor ||
              sumF != inst.chargeMinor ||
              hasDateInversion) {
            invalidInstallmentIds.add(inst.id);
            installmentHealthIssues.add(
              DataHealthIssue(
                kind: DataHealthIssueKind.malformedJson,
                severity: DataHealthSeverity.error,
                title: '分期计划「${inst.name}」期次覆盖数据异常',
                description:
                    'installment(id=${inst.id}).exi.ov 存在期号越界、负数金额、计划日期倒挂或全期本息和与分期总额不守恒。',
                repairable: false,
                planId: inst.id,
                assetId: boundAid,
              ),
            );
          }
        }
      } on Failure {
        invalidInstallmentIds.add(inst.id);
        if (!reportedAuxInstIds.contains(inst.id)) {
          installmentHealthIssues.add(
            DataHealthIssue(
              kind: DataHealthIssueKind.malformedJson,
              severity: DataHealthSeverity.error,
              title: '分期计划「${inst.name}」扩展 JSON 损坏',
              description:
                  'installment(id=${inst.id}) 的 exi 或 credited 格式损坏无法解析。',
              repairable: false,
              planId: inst.id,
              assetId: boundAid,
            ),
          );
        }
      }
    }
  }

  for (final asset in sortedAssets) {
    final curr = normalizeCurrency(asset.currency) ?? effectiveRates.base;

    if (asset.type == AssetType.credit) {
      // REDLINE (ADR-012 / docs/modules/settings-and-health.md R3): init_money_minor is fixed credit limit,
      // NEVER initial balance! Never add initMoneyMinor into credit balance!
      if (asset.initMoneyMinor < BigInt.zero) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.creditNegativeLimit,
            severity: DataHealthSeverity.error,
            title: '信用账户「${asset.name}」授信额度为负数',
            description:
                '信用账户固定授信额度（init_money）不能为负，当前值：${_fmtMoney(asset.initMoneyMinor, curr)}。请在账户编辑中修正额度。',
            repairable: false,
            assetId: asset.id,
            cachedMinor: asset.initMoneyMinor,
            currency: curr,
          ),
        );
      }

      CreditInfo? validCi;
      try {
        final ci = CreditInfo.parse(asset.creditInfo);
        final bd = ci.billDay;
        final rd = ci.repaymentDay;
        final rdEnd = ci.repaymentDayEnd;
        final afterBd = ci.repaymentAfterBillDay;
        ci.billDayCounted;
        ci.interestFreeReminder;
        ci.installments;
        ci.sharedLimitAssetId;
        ci.allocationMode;
        final validBd =
            bd == unsetDay || bd == endOfMonthDay || (bd >= 1 && bd <= 31);
        final validRd = afterBd
            ? (rd == unsetDay || (rd >= 0 && rd <= 365))
            : (rd == unsetDay || rd == endOfMonthDay || (rd >= 1 && rd <= 31));
        final validRdEnd = rdEnd == unsetDay
            ? true
            : (rd == unsetDay
                  ? false
                  : (afterBd
                        ? (rdEnd >= rd && rdEnd <= 365)
                        : (rdEnd == endOfMonthDay ||
                              (rdEnd >= 1 && rdEnd <= 31))));
        if (!validBd || !validRd || !validRdEnd) {
          throw const FormatException('invalid credit cycle day');
        }
        validCi = ci;
      } catch (_) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.malformedJson,
            severity: DataHealthSeverity.error,
            title: '信用账户「${asset.name}」配置 JSON 损坏',
            description: 'asset(id=${asset.id}).credit_info 存在非法字段类型或语法错误。',
            repairable: false,
            assetId: asset.id,
          ),
        );
      }

      final sharedPrimaryId = validCi?.sharedLimitAssetId;
      if (sharedPrimaryId != null) {
        final target = assetsById[sharedPrimaryId];
        if (sharedPrimaryId <= 0 || target == null) {
          issues.add(
            DataHealthIssue(
              kind: DataHealthIssueKind.missingAssetRef,
              severity: DataHealthSeverity.warning,
              title: '信用账户「${asset.name}」共享额度主卡不存在',
              description:
                  '信用账户「${asset.name}」绑定的共享主卡 ID ($sharedPrimaryId) 在账户表中不存在，已自动回退为单卡独立额度。',
              repairable: false,
              assetId: asset.id,
              relatedAssetIds: <int>[
                asset.id,
                if (sharedPrimaryId > 0) sharedPrimaryId,
              ],
            ),
          );
        } else if (sharedPrimaryId == asset.id) {
          issues.add(
            DataHealthIssue(
              kind: DataHealthIssueKind.brokenRelationLink,
              severity: DataHealthSeverity.warning,
              title: '信用账户「${asset.name}」共享额度自绑定异常',
              description: '信用账户「${asset.name}」的共享主卡指向自身，已自动回退为单卡独立额度。',
              repairable: false,
              assetId: asset.id,
              relatedAssetIds: <int>[asset.id],
            ),
          );
        } else if (target.type != AssetType.credit) {
          issues.add(
            DataHealthIssue(
              kind: DataHealthIssueKind.brokenRelationLink,
              severity: DataHealthSeverity.warning,
              title: '信用账户「${asset.name}」共享额度主卡类型无效',
              description:
                  '信用账户「${asset.name}」绑定的共享主卡「${target.name}」不是信用账户，已自动回退为单卡独立额度。',
              repairable: false,
              assetId: asset.id,
              relatedAssetIds: <int>[asset.id, target.id],
            ),
          );
        } else {
          int? targetParentId;
          try {
            targetParentId = CreditInfo.parse(
              target.creditInfo,
            ).sharedLimitAssetId;
          } catch (_) {
            targetParentId = null;
          }
          if (targetParentId != null) {
            final visited = <int>{asset.id};
            var isCycle = false;
            int? cursor = sharedPrimaryId;
            while (cursor != null) {
              if (!visited.add(cursor)) {
                isCycle = true;
                break;
              }
              final node = assetsById[cursor];
              if (node == null || node.type != AssetType.credit) break;
              try {
                cursor = CreditInfo.parse(node.creditInfo).sharedLimitAssetId;
              } catch (_) {
                break;
              }
            }
            issues.add(
              DataHealthIssue(
                kind: DataHealthIssueKind.brokenRelationLink,
                severity: DataHealthSeverity.warning,
                title: isCycle
                    ? '信用账户「${asset.name}」共享额度存在循环绑定'
                    : '信用账户「${asset.name}」共享额度存在多级嵌套',
                description: isCycle
                    ? '信用账户「${asset.name}」与「${target.name}」形成共享额度环路，读侧已自动回退为单卡独立额度，请在账户编辑中重新指定主卡。'
                    : '信用账户「${asset.name}」绑定的主卡「${target.name}」自身也是附属卡，读侧已自动回退为单卡独立额度，请在账户编辑中直接绑定顶层主卡。',
                repairable: false,
                assetId: asset.id,
                relatedAssetIds: visited.toList(growable: false),
              ),
            );
          }
        }
      }

      try {
        final extra = AssetExtra.parse(asset.extraInfo);
        extra.repayAssetId;
        extra.tempAmounts;
        extra.annualFee;
      } catch (_) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.malformedJson,
            severity: DataHealthSeverity.error,
            title: '信用账户「${asset.name}」扩展 JSON 损坏',
            description: 'asset(id=${asset.id}).extra_info 格式损坏无法解析。',
            repairable: false,
            assetId: asset.id,
          ),
        );
      }

      final effectsSum = effectsByAsset[asset.id] ?? BigInt.zero;
      if (effectsSum != asset.balanceMinor) {
        final initialOffset = asset.balanceMinor - effectsSum;
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.creditInitialOffsetInfo,
            severity: DataHealthSeverity.info,
            title: '信用账户「${asset.name}」含建卡期初差额（仅提示）',
            description:
                '信用卡授信额度为 ${_fmtMoney(asset.initMoneyMinor, curr)}（不计入余额）；'
                '历史流水净变动为 ${_fmtMoney(effectsSum, curr)}，当前账面余额为 '
                '${_fmtMoney(asset.balanceMinor, curr)}，期初建卡差额为 '
                '${_fmtMoney(initialOffset, curr)}。数据体检不会改写信用卡余额，如需校准请使用账户详情「调整余额」。',
            repairable: false,
            assetId: asset.id,
            cachedMinor: asset.balanceMinor,
            expectedMinor: effectsSum,
            currency: curr,
          ),
        );
      }

      if (installments != null) {
        try {
          final parsedCi = CreditInfo.parse(asset.creditInfo);
          final cardInstallments = installments
              .where((inst) => inst.assetId == asset.id)
              .toList(growable: false);
          if (!cardInstallments.any(
                (inst) => invalidInstallmentIds.contains(inst.id),
              ) &&
              (cardInstallments.isNotEmpty ||
                  (parsedCi.installments != null &&
                      parsedCi.installments!.isNotEmpty))) {
            final livePeriodsByInst = <int, Set<int>>{};
            for (final r in records) {
              final parsedKey = parseInstallmentRecordKey(r.installment);
              if (parsedKey != null) {
                (livePeriodsByInst[parsedKey.installmentId] ??= <int>{}).add(
                  parsedKey.period,
                );
              }
            }
            var expectedCiJson = (CreditInfo.parse(
              asset.creditInfo,
            )..installments = const <UncreditedInstallment>[]).encode();
            var expectedUncredited = BigInt.zero;
            for (final inst in cardInstallments) {
              final extra = InstallmentExtra.parse(inst.exi);
              final credited = parseCreditedPeriods(
                inst.credited,
                maxPeriod: inst.periods,
              );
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
                livePeriods: livePeriodsByInst[inst.id] ?? const <int>{},
                extra: extra,
              );
              if (!effective.isFinished) {
                expectedUncredited += effective.remainingTotalMinor;
              }
              expectedCiJson = syncCreditInfoInstallment(
                currentCreditInfoJson: expectedCiJson,
                installmentId: inst.id,
                remainingPrincipalMinor: effective.remainingPrincipalMinor,
                remainingFeeMinor: effective.remainingFeeMinor,
                isFinished: effective.isFinished,
                principalCounted: extra.principalCounted,
                interestCounted: extra.interestCounted,
              );
            }
            final cachedUncredited = uncreditedInstallment(asset.creditInfo);
            if (cachedUncredited != expectedUncredited) {
              issues.add(
                DataHealthIssue(
                  kind: DataHealthIssueKind.creditInstallmentDrift,
                  severity: DataHealthSeverity.warning,
                  title: '信用账户「${asset.name}」未入账分期负债不一致',
                  description:
                      '当前缓存未入账分期为 ${_fmtMoney(cachedUncredited, curr)}，'
                      '按分期计划与已入账期次核算出应为 ${_fmtMoney(expectedUncredited, curr)}。',
                  repairable: true,
                  assetId: asset.id,
                  cachedMinor: cachedUncredited,
                  expectedMinor: expectedUncredited,
                  currency: curr,
                ),
              );
              creditInstallmentRepairs.add(
                CreditInstallmentRepairPatch(
                  assetId: asset.id,
                  assetName: asset.name,
                  encodedCreditInfo: expectedCiJson,
                ),
              );
            }
          }
        } catch (_) {
          // Malformed credit_info / exi already reported above.
        }
      }
      continue;
    }

    if (asset.type == AssetType.debt) {
      if (asset.subType != AssetType.debtBorrow &&
          asset.subType != AssetType.debtLend) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.malformedJson,
            severity: DataHealthSeverity.error,
            title: '借贷账户「${asset.name}」子类型无效',
            description:
                'asset(id=${asset.id}).sub_type=${asset.subType}，须为 99（借出）或 100（借入）。',
            repairable: false,
            assetId: asset.id,
          ),
        );
        continue;
      }

      final LoanInfo currentLoanInfo;
      try {
        currentLoanInfo = LoanInfo.parse(asset.loanInfo);
      } catch (_) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.malformedJson,
            severity: DataHealthSeverity.error,
            title: '借贷账户「${asset.name}」loan_info 损坏',
            description: 'asset(id=${asset.id}).loan_info 格式损坏，无法自动校准本金。',
            repairable: false,
            assetId: asset.id,
          ),
        );
        continue;
      }

      if (currentLoanInfo.isDeposit && asset.subType != AssetType.debtLend) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.malformedJson,
            severity: DataHealthSeverity.error,
            title: '押金项目「${asset.name}」借贷方向无效',
            description:
                'asset(id=${asset.id}).sub_type=${asset.subType}，押金项目（loan_info.dep=true）须为 99（借出）。',
            repairable: false,
            assetId: asset.id,
          ),
        );
        continue;
      }

      final principalRecords = [...?debtRecordsByAssetId[asset.id]]
        ..sort((a, b) {
          final t = a.recordTime.compareTo(b.recordTime);
          if (t != 0) return t;
          final c = (a.createDate ?? 0).compareTo(b.createDate ?? 0);
          if (c != 0) return c;
          return a.recordId.compareTo(b.recordId);
        });

      final entries = [
        for (final r in principalRecords)
          DebtRecordEntry(
            recordId: r.recordId,
            type: r.type,
            subType: r.subType,
            moneyMinor: r.moneyMinor,
            recordTime: r.recordTime,
            currency: parsedCurrencyByRecordId[r.recordId],
          ),
      ];

      final canRepair = !taintedAssetIds.contains(asset.id);
      final liveExpenseEntries = <DepositExpenseEntry>[];
      final danglingExpenseEntries = <DepositExpenseEntry>[];
      for (final expEntry in currentLoanInfo.expenseEntries) {
        if (recordsById.containsKey(expEntry.recordId)) {
          liveExpenseEntries.add(expEntry);
        } else {
          danglingExpenseEntries.add(expEntry);
        }
      }
      for (final dangling in danglingExpenseEntries) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.brokenRelationLink,
            severity: DataHealthSeverity.warning,
            title: '押金项目「${asset.name}」转支出账单断链',
            description:
                'asset(id=${asset.id}).loan_info.ded_list 指向不存在的支出账单 ${dangling.recordId}，安全修复将清理该失效关联并重算待退押金。',
            repairable: canRepair,
            assetId: asset.id,
            recordId: dangling.recordId,
            currency: curr,
          ),
        );
      }
      for (final live in liveExpenseEntries) {
        final expRec = recordsById[live.recordId]!;
        final owners =
            depositAssetIdsByDeductionRecordId[live.recordId] ?? const <int>[];
        if (owners.length > 1) {
          issues.add(
            DataHealthIssue(
              kind: DataHealthIssueKind.brokenRelationLink,
              severity: DataHealthSeverity.error,
              title: '押金项目「${asset.name}」转支出账单被重复绑定',
              description:
                  '账单 ${live.recordId} 被多个押金项目（asset ids=${owners.join(",")}）同时引用。',
              repairable: false,
              assetId: asset.id,
              recordId: live.recordId,
              currency: curr,
            ),
          );
        }
        if ((expRec.type != RecordType.expense &&
                expRec.type != RecordType.reimbursable) ||
            expRec.assetId != noRef ||
            expRec.fromAssetId != noRef ||
            expRec.toAssetId != noRef ||
            (expRec.discountMinor != null &&
                expRec.discountMinor! > BigInt.zero)) {
          issues.add(
            DataHealthIssue(
              kind: DataHealthIssueKind.brokenRelationLink,
              severity: DataHealthSeverity.error,
              title: '押金项目「${asset.name}」转支出账单关联异常',
              description:
                  'asset(id=${asset.id}).loan_info.ded_list 指向的账单 ${live.recordId} 须为无关联账户且无优惠的支出或报销垫付（当前 type=${expRec.type}, asset_id=${expRec.assetId}, from_asset_id=${expRec.fromAssetId}, to_asset_id=${expRec.toAssetId}, discount_minor=${expRec.discountMinor ?? BigInt.zero}）。',
              repairable: false,
              assetId: asset.id,
              recordId: live.recordId,
              currency: curr,
            ),
          );
        } else {
          final expCurr = parsedCurrencyByRecordId[live.recordId];
          final BigInt? actualSourceMinor =
              (expCurr != null &&
                  expCurr.isValid &&
                  normalizeCurrency(expCurr.sourceCode) == curr)
              ? expCurr.sourceGross
              : (curr == effectiveRates.base ? expRec.moneyMinor : null);
          if (actualSourceMinor == null ||
              actualSourceMinor != live.amountMinor) {
            issues.add(
              DataHealthIssue(
                kind: DataHealthIssueKind.debtPrincipalDrift,
                severity: DataHealthSeverity.warning,
                title: '押金项目「${asset.name}」转支出金额与账单不一致',
                description:
                    'ded_list 记录转支出金额 ${_fmtMoney(live.amountMinor, curr)}，'
                    '关联账单 ${live.recordId} 实际原币金额为 ${actualSourceMinor == null ? "缺失外币快照" : _fmtMoney(actualSourceMinor, curr)}。',
                repairable: false,
                assetId: asset.id,
                recordId: live.recordId,
                cachedMinor: live.amountMinor,
                expectedMinor: actualSourceMinor,
                currency: curr,
              ),
            );
          }
        }
      }

      LoanInfo effectiveInputLoanInfo = currentLoanInfo;
      if (danglingExpenseEntries.isNotEmpty) {
        final danglingIds = <String>{
          for (final d in danglingExpenseEntries) d.recordId,
        };
        final curDedRid = currentLoanInfo.deductionRecordId;
        if (curDedRid != null && !recordsById.containsKey(curDedRid)) {
          danglingIds.add(curDedRid);
        }
        final stripped = stripDeletedDeductionRecordsDetailed(
          asset.loanInfo,
          danglingIds,
          liveRecordTimesById: <String, int>{
            if (curDedRid != null && recordsById.containsKey(curDedRid))
              curDedRid: recordsById[curDedRid]!.recordTime,
          },
        );
        effectiveInputLoanInfo = stripped != null
            ? LoanInfo.parse(stripped.encodedLoanInfo)
            : currentLoanInfo.copyWith(expenseEntries: liveExpenseEntries);
      }

      final recomputed = recomputeDebtPrincipal(
        debtSubType: asset.subType,
        currentStatus: asset.status,
        currentLoanInfo: effectiveInputLoanInfo,
        records: entries,
        debtCurrency: curr,
        rates: effectiveRates,
        allowReopen: false,
        nowMs: nowMs,
      );

      final balanceDrifted = asset.balanceMinor != recomputed.balanceMinor;
      final statusDrifted = asset.status != recomputed.status;
      final origDedRid = currentLoanInfo.deductionRecordId;
      final rawDedRid = recomputed.loanInfo.deductionRecordId;
      final origDedMissing =
          origDedRid != null && !recordsById.containsKey(origDedRid);
      final hasDanglingDeduction =
          danglingExpenseEntries.isNotEmpty || origDedMissing;
      final sanitizedLoanInfo =
          (rawDedRid != null && !recordsById.containsKey(rawDedRid))
          ? recomputed.loanInfo.copyWith(clearDeduction: true)
          : recomputed.loanInfo;
      if (origDedMissing) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.brokenRelationLink,
            severity: DataHealthSeverity.warning,
            title: '押金项目「${asset.name}」扣损支出账单断链',
            description:
                'asset(id=${asset.id}).loan_info.ded_rid 指向不存在的支出账单 $origDedRid，安全修复将清理该失效关联。',
            repairable: canRepair,
            assetId: asset.id,
            recordId: origDedRid,
            currency: curr,
          ),
        );
      } else if (rawDedRid != null) {
        final dedRec = recordsById[rawDedRid]!;
        final dedOwners =
            depositAssetIdsByDeductionRecordId[rawDedRid] ?? const <int>[];
        if (dedOwners.length > 1) {
          issues.add(
            DataHealthIssue(
              kind: DataHealthIssueKind.brokenRelationLink,
              severity: DataHealthSeverity.error,
              title: '押金项目「${asset.name}」扣损支出账单被重复绑定',
              description:
                  '账单 $rawDedRid 被多个押金项目（asset ids=${dedOwners.join(",")}）同时引用。',
              repairable: false,
              assetId: asset.id,
              recordId: rawDedRid,
              currency: curr,
            ),
          );
        }
        if ((dedRec.type != RecordType.expense &&
                dedRec.type != RecordType.reimbursable) ||
            dedRec.assetId != noRef ||
            dedRec.fromAssetId != noRef ||
            dedRec.toAssetId != noRef ||
            (dedRec.discountMinor != null &&
                dedRec.discountMinor! > BigInt.zero)) {
          issues.add(
            DataHealthIssue(
              kind: DataHealthIssueKind.brokenRelationLink,
              severity: DataHealthSeverity.error,
              title: '押金项目「${asset.name}」扣损支出账单关联异常',
              description:
                  'asset(id=${asset.id}).loan_info.ded_rid 指向的账单 $rawDedRid 须为无关联账户且无优惠的支出或报销垫付（当前 type=${dedRec.type}, asset_id=${dedRec.assetId}, from_asset_id=${dedRec.fromAssetId}, to_asset_id=${dedRec.toAssetId}, discount_minor=${dedRec.discountMinor ?? BigInt.zero}），请重新开启该押金后再结算。',
              repairable: false,
              assetId: asset.id,
              recordId: rawDedRid,
              currency: curr,
            ),
          );
        } else if (sanitizedLoanInfo.isDeposit &&
            sanitizedLoanInfo.deductionMinor != null) {
          final dedCurr = parsedCurrencyByRecordId[rawDedRid];
          final BigInt? actualDedSourceMinor =
              (dedCurr != null &&
                  dedCurr.isValid &&
                  normalizeCurrency(dedCurr.sourceCode) == curr)
              ? dedCurr.sourceGross
              : (curr == effectiveRates.base ? dedRec.moneyMinor : null);
          if (actualDedSourceMinor == null ||
              actualDedSourceMinor != sanitizedLoanInfo.deductionMinor) {
            issues.add(
              DataHealthIssue(
                kind: DataHealthIssueKind.debtPrincipalDrift,
                severity: DataHealthSeverity.warning,
                title: '押金项目「${asset.name}」扣损金额与账单不一致',
                description:
                    'ded_m 记录扣损金额 ${_fmtMoney(sanitizedLoanInfo.deductionMinor!, curr)}，'
                    '关联账单 $rawDedRid 实际原币金额为 ${actualDedSourceMinor == null ? "缺失外币快照" : _fmtMoney(actualDedSourceMinor, curr)}，请重新开启该押金后再结算。',
                repairable: false,
                assetId: asset.id,
                recordId: rawDedRid,
                cachedMinor: sanitizedLoanInfo.deductionMinor,
                expectedMinor: actualDedSourceMinor,
                currency: curr,
              ),
            );
          }
        }
        if (sanitizedLoanInfo.isDeposit &&
            recomputed.status == AssetStatus.settled &&
            sanitizedLoanInfo.deductionMinor != null &&
            recomputed.remainingPrincipalMinor !=
                sanitizedLoanInfo.deductionMinor) {
          issues.add(
            DataHealthIssue(
              kind: DataHealthIssueKind.debtPrincipalDrift,
              severity: DataHealthSeverity.warning,
              title: '押金项目「${asset.name}」扣损金额与未退本金不一致',
              description:
                  '当前记录扣损金额 ${_fmtMoney(sanitizedLoanInfo.deductionMinor!, curr)}，'
                  '按存活本金流水计算未退差额为 ${_fmtMoney(recomputed.remainingPrincipalMinor, curr)}，请重新开启该押金后再结算。',
              repairable: false,
              assetId: asset.id,
              recordId: rawDedRid,
              cachedMinor: sanitizedLoanInfo.deductionMinor,
              expectedMinor: recomputed.remainingPrincipalMinor,
              currency: curr,
            ),
          );
        }
      }
      if (sanitizedLoanInfo.isDeposit &&
          sanitizedLoanInfo.expenseEntries.isNotEmpty &&
          recomputed.isOverSettled) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.debtPrincipalDrift,
            severity: DataHealthSeverity.warning,
            title: '押金项目「${asset.name}」已退回与已转支出总额超过累计本金',
            description:
                '累计交纳 ${_fmtMoney(recomputed.totalPrincipalMinor, curr)}，'
                '累计退回 ${_fmtMoney(recomputed.totalRepaidMinor, curr)}、'
                '已转支出 ${_fmtMoney(sanitizedLoanInfo.expenseEntriesTotalMinor, curr)}，请核查关联流水。',
            repairable: false,
            assetId: asset.id,
            cachedMinor:
                recomputed.totalRepaidMinor +
                sanitizedLoanInfo.expenseEntriesTotalMinor,
            expectedMinor: recomputed.totalPrincipalMinor,
            currency: curr,
          ),
        );
      }
      if (balanceDrifted || statusDrifted) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.debtPrincipalDrift,
            severity: DataHealthSeverity.warning,
            title: '借贷账户「${asset.name}」剩余本金或结清状态不一致',
            description:
                '当前缓存余额 ${_fmtMoney(asset.balanceMinor, curr)}（状态 ${asset.status}），'
                '按历史本金流水重算应为 ${_fmtMoney(recomputed.balanceMinor, curr)}（状态 ${recomputed.status}）。',
            repairable: canRepair,
            assetId: asset.id,
            cachedMinor: asset.balanceMinor,
            expectedMinor: recomputed.balanceMinor,
            currency: curr,
          ),
        );
      }
      if (canRepair &&
          (balanceDrifted || statusDrifted || hasDanglingDeduction)) {
        debtRepairs.add(
          DebtPrincipalRepairPatch(
            assetId: asset.id,
            assetName: asset.name,
            previousBalanceMinor: asset.balanceMinor,
            expectedBalanceMinor: recomputed.balanceMinor,
            previousStatus: asset.status,
            expectedStatus: recomputed.status,
            encodedLoanInfo: sanitizedLoanInfo.encode(),
            currency: curr,
          ),
        );
      }
      continue;
    }

    // Ordinary / Savings / Investment account (asset.type != 4 && asset.type != 6).
    var assetJsonCorrupt = false;
    try {
      final extra = AssetExtra.parse(asset.extraInfo);
      extra.repayAssetId;
      extra.tempAmounts;
      extra.annualFee;
    } catch (_) {
      assetJsonCorrupt = true;
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.malformedJson,
          severity: DataHealthSeverity.error,
          title: '账户「${asset.name}」扩展 JSON 损坏',
          description: 'asset(id=${asset.id}).extra_info 格式损坏无法解析。',
          repairable: false,
          assetId: asset.id,
        ),
      );
    }

    if (asset.fixedDepositInfo != null &&
        asset.fixedDepositInfo!.trim().isNotEmpty) {
      try {
        final depositItems = decodeFixedDepositList(asset.fixedDepositInfo);
        for (final dep in depositItems) {
          for (final link in <(String, String?)>[
            ('转入流水', dep.transferRecordId),
            ('平账流水', dep.adjustRecordId),
            ('结息流水', dep.incomeRecordId),
          ]) {
            final rid = link.$2?.trim();
            if (rid != null &&
                rid.isNotEmpty &&
                !recordsById.containsKey(rid)) {
              issues.add(
                DataHealthIssue(
                  kind: DataHealthIssueKind.brokenRelationLink,
                  severity: DataHealthSeverity.warning,
                  title: '账户「${asset.name}」定期存款${link.$1}断链',
                  description: '定期存款记录引用的${link.$1} $rid 在 record 表中已不存在。',
                  repairable: false,
                  assetId: asset.id,
                  recordId: rid,
                ),
              );
            }
          }
        }
      } catch (_) {
        assetJsonCorrupt = true;
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.malformedJson,
            severity: DataHealthSeverity.error,
            title: '账户「${asset.name}」定期存款 JSON 损坏',
            description: 'asset(id=${asset.id}).fixed_deposit_info 格式损坏无法解析。',
            repairable: false,
            assetId: asset.id,
          ),
        );
      }
    }

    final effectsSum = effectsByAsset[asset.id] ?? BigInt.zero;
    final recordlessDepositMinor = assetJsonCorrupt
        ? BigInt.zero
        : recordlessFixedDepositPrincipalMinor(asset.fixedDepositInfo);
    final expectedBalance =
        asset.initMoneyMinor + effectsSum + recordlessDepositMinor;
    if (asset.balanceMinor != expectedBalance) {
      final diff = expectedBalance - asset.balanceMinor;
      final canRepair =
          !taintedAssetIds.contains(asset.id) && !assetJsonCorrupt;
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.ordinaryBalanceDrift,
          severity: DataHealthSeverity.warning,
          title: '账户「${asset.name}」缓存余额漂移',
          description:
              '期初金额 ${_fmtMoney(asset.initMoneyMinor, curr)} + 流水净变动 '
              '${_fmtMoney(effectsSum, curr)}'
              '${recordlessDepositMinor != BigInt.zero ? ' + 定存本金 ${_fmtMoney(recordlessDepositMinor, curr)}' : ''}'
              ' = 理论余额 ${_fmtMoney(expectedBalance, curr)}；'
              '当前缓存余额为 ${_fmtMoney(asset.balanceMinor, curr)}（差额 ${_fmtMoney(diff, curr)}）。',
          repairable: canRepair,
          assetId: asset.id,
          cachedMinor: asset.balanceMinor,
          expectedMinor: expectedBalance,
          currency: curr,
        ),
      );
      if (canRepair) {
        ordinaryRepairs.add(
          OrdinaryBalanceRepairPatch(
            assetId: asset.id,
            assetName: asset.name,
            previousBalanceMinor: asset.balanceMinor,
            expectedBalanceMinor: expectedBalance,
            currency: curr,
          ),
        );
      }
    }
  }

  // 4. Check orphan `tag_record` rows.
  final sortedTagRecords = [...tagRecords]
    ..sort((a, b) {
      final c = a.recordId.compareTo(b.recordId);
      return c != 0 ? c : a.tagId.compareTo(b.tagId);
    });
  for (final tr in sortedTagRecords) {
    final missingTag = !tagsById.containsKey(tr.tagId);
    final missingRecord = !recordsById.containsKey(tr.recordId);
    if (missingTag || missingRecord) {
      final reason = missingTag && missingRecord
          ? '标签与账单均已不存在'
          : (missingRecord ? '关联账单已不存在' : '关联标签已不存在');
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.orphanTagRecord,
          severity: DataHealthSeverity.warning,
          title: '孤立的标签关联记录',
          description:
              'tag_record(tag_id=${tr.tagId}, record_id=${tr.recordId})：$reason。',
          repairable: true,
          tagId: tr.tagId,
          recordId: tr.recordId,
        ),
      );
      orphanTagRepairs.add(
        OrphanTagRecordRepairPatch(tagId: tr.tagId, recordId: tr.recordId),
      );
    }
  }

  // 5. Check savings plan `saved_money_minor` drift and broken transfer links (`P-11`).
  if (savingsPlans != null && savingsPlanRecords != null) {
    final byPlan = <int, List<HealthSavingsPlanRecordRow>>{};
    for (final pr in savingsPlanRecords) {
      (byPlan[pr.planId] ??= <HealthSavingsPlanRecordRow>[]).add(pr);
      final rid = pr.recordId?.trim();
      if (rid != null && rid.isNotEmpty && !recordsById.containsKey(rid)) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.brokenRelationLink,
            severity: DataHealthSeverity.warning,
            title: '存钱计划打卡转账流水断链',
            description: '存钱打卡记录(id=${pr.id})引用的转账账单 $rid 已不存在。',
            repairable: false,
            recordId: rid,
          ),
        );
      }
    }
    for (final plan in savingsPlans) {
      final sum = (byPlan[plan.id] ?? const <HealthSavingsPlanRecordRow>[])
          .fold<BigInt>(BigInt.zero, (acc, r) => acc + r.recordMoneyMinor);
      if (plan.savedMoneyMinor != sum) {
        issues.add(
          DataHealthIssue(
            kind: DataHealthIssueKind.savingsProgressDrift,
            severity: DataHealthSeverity.warning,
            title: '存钱计划「${plan.name}」已存金额漂移',
            description:
                '计划缓存已存金额为 ${Money.minor(plan.savedMoneyMinor).decimal}，'
                '按打卡明细汇总应为 ${Money.minor(sum).decimal}。',
            repairable: true,
            planId: plan.id,
            cachedMinor: plan.savedMoneyMinor,
            expectedMinor: sum,
          ),
        );
        savingsRepairs.add(
          SavingsProgressRepairPatch(
            planId: plan.id,
            planName: plan.name,
            previousSavedMinor: plan.savedMoneyMinor,
            expectedSavedMinor: sum,
          ),
        );
      }
    }
  }

  // 5b. Check installment JSON/override health and early-settled surviving record (`P1-5`).
  if (installments != null) {
    issues.addAll(installmentHealthIssues);
    final allLivePeriodsByInst = <int, Set<int>>{};
    for (final r in records) {
      final parsedKey = parseInstallmentRecordKey(r.installment);
      if (parsedKey != null) {
        (allLivePeriodsByInst[parsedKey.installmentId] ??= <int>{}).add(
          parsedKey.period,
        );
      }
    }
    for (final inst in installments) {
      if (invalidInstallmentIds.contains(inst.id)) continue;
      try {
        final extra = InstallmentExtra.parse(inst.exi);
        final sp = extra.settledPeriod;
        if (extra.settledEarly &&
            sp != null &&
            allLivePeriodsByInst[inst.id]?.contains(sp) != true) {
          issues.add(
            DataHealthIssue(
              kind: DataHealthIssueKind.brokenRelationLink,
              severity: DataHealthSeverity.warning,
              title: '提前结清分期「${inst.name}」结清账单缺失',
              description:
                  '分期计划(id=${inst.id}) 已标记于第 $sp 期提前结清，但未找到对应的结清入账流水 (${inst.id}-$sp)。',
              repairable: false,
              assetId: inst.assetId != noRef ? inst.assetId : null,
            ),
          );
        }
      } on Failure {
        // Already surfaced in `installmentHealthIssues`.
      }
    }
  }

  // 6. Check unreferenced disk orphan attachments (`P-11`).
  if (orphanAttachmentNames.isNotEmpty) {
    final sortedOrphans = orphanAttachmentNames.toSet().toList()..sort();
    for (final name in sortedOrphans) {
      issues.add(
        DataHealthIssue(
          kind: DataHealthIssueKind.orphanAttachment,
          severity: DataHealthSeverity.warning,
          title: '未关联账单的孤儿图片附件',
          description: '本地附件目录中的文件 $name 未被任何账单、周期规则或分期计划引用。',
          repairable: true,
        ),
      );
      orphanAttachmentRepairs.add(name);
    }
  }

  return DataHealthReport(
    checkedAtMs: nowMs,
    checkedAssetCount: sortedAssets.length,
    checkedRecordCount: records.length,
    checkedTagRecordCount: sortedTagRecords.length,
    issues: List<DataHealthIssue>.unmodifiable(issues),
    ordinaryRepairs: List<OrdinaryBalanceRepairPatch>.unmodifiable(
      ordinaryRepairs,
    ),
    debtRepairs: List<DebtPrincipalRepairPatch>.unmodifiable(debtRepairs),
    orphanTagRepairs: List<OrphanTagRecordRepairPatch>.unmodifiable(
      orphanTagRepairs,
    ),
    savingsRepairs: List<SavingsProgressRepairPatch>.unmodifiable(
      savingsRepairs,
    ),
    creditInstallmentRepairs: List<CreditInstallmentRepairPatch>.unmodifiable(
      creditInstallmentRepairs,
    ),
    orphanAttachmentRepairs: List<String>.unmodifiable(orphanAttachmentRepairs),
  );
}
