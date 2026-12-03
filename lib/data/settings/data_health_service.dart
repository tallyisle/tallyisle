import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart';
import '../../domain/rules/data_health_rules.dart';
import '../db/database.dart';
import '../db/failures.dart';
import '../tools/bill_attachment_service.dart';

/// Summary returned after an atomic `repairDataHealth` execution (`ADR-012`).
final class DataHealthRepairResult {
  const DataHealthRepairResult({
    required this.repairedOrdinaryCount,
    required this.repairedDebtCount,
    required this.removedOrphanTagCount,
    required this.remainingManualIssueCount,
    this.repairedSavingsCount = 0,
    this.repairedCreditInstallmentCount = 0,
    this.removedOrphanAttachmentCount = 0,
  });

  final int repairedOrdinaryCount;
  final int repairedDebtCount;
  final int removedOrphanTagCount;
  final int remainingManualIssueCount;
  final int repairedSavingsCount;
  final int repairedCreditInstallmentCount;
  final int removedOrphanAttachmentCount;

  int get totalRepairedCount =>
      repairedOrdinaryCount +
      repairedDebtCount +
      removedOrphanTagCount +
      repairedSavingsCount +
      repairedCreditInstallmentCount +
      removedOrphanAttachmentCount;

  Map<String, Object> toJson() => <String, Object>{
    'repairedOrdinaryCount': repairedOrdinaryCount,
    'repairedDebtCount': repairedDebtCount,
    'removedOrphanTagCount': removedOrphanTagCount,
    'remainingManualIssueCount': remainingManualIssueCount,
    'repairedSavingsCount': repairedSavingsCount,
    'repairedCreditInstallmentCount': repairedCreditInstallmentCount,
    'removedOrphanAttachmentCount': removedOrphanAttachmentCount,
  };

  static DataHealthRepairResult fromJsonString(String raw) {
    final decoded = jsonDecode(raw) as Map<String, Object?>;
    return DataHealthRepairResult(
      repairedOrdinaryCount: (decoded['repairedOrdinaryCount'] as int?) ?? 0,
      repairedDebtCount: (decoded['repairedDebtCount'] as int?) ?? 0,
      removedOrphanTagCount: (decoded['removedOrphanTagCount'] as int?) ?? 0,
      remainingManualIssueCount:
          (decoded['remainingManualIssueCount'] as int?) ?? 0,
      repairedSavingsCount: (decoded['repairedSavingsCount'] as int?) ?? 0,
      repairedCreditInstallmentCount:
          (decoded['repairedCreditInstallmentCount'] as int?) ?? 0,
      removedOrphanAttachmentCount:
          (decoded['removedOrphanAttachmentCount'] as int?) ?? 0,
    );
  }
}

/// On-demand full ledger verification and atomic safe repair service (`ADR-012`).
final class DataHealthService {
  DataHealthService(this.db, {BillAttachmentService? attachmentService})
    : _attachmentService = attachmentService;
  final AppDatabase db;
  final BillAttachmentService? _attachmentService;

  int _now() => db.nowMs();

  Future<DataHealthReport> _evaluateCurrentSnapshot({
    List<String> orphanAttachmentNames = const [],
  }) async {
    final assets = await db.select(db.assets).get();
    final records = await db.select(db.records).get();
    final books = await db.select(db.accountBooks).get();
    final categories = await db.select(db.recordCategories).get();
    final tags = await db.select(db.tags).get();
    final tagRecords = await db.select(db.tagRecords).get();
    final currencies = await db.select(db.currencies).get();
    final budgets = await db.select(db.budgets).get();
    final savePlans = await db.select(db.moneySavePlans).get();
    final savePlanRecords = await db.select(db.moneySavePlanRecords).get();
    final installments = await db.select(db.installments).get();

    final rates = RateTable.usable([
      for (final c in currencies) (code: c.code, rateToAnchor: c.rateToAnchor),
    ]);

    final auxJsonRows = <HealthAuxJsonRow>[
      for (final b in budgets)
        if (b.extraInfo != null && b.extraInfo!.trim().isNotEmpty)
          HealthAuxJsonRow(
            table: 'budget',
            rowKey: 'id=${b.id}',
            column: 'extra_info',
            rawJson: b.extraInfo,
          ),
      for (final p in savePlans)
        if (p.extraInfo != null && p.extraInfo!.trim().isNotEmpty)
          HealthAuxJsonRow(
            table: 'money_save_plan',
            rowKey: 'id=${p.id}',
            column: 'extra_info',
            rawJson: p.extraInfo,
          ),
    ];

    return evaluateDataHealth(
      assets: <HealthAssetRow>[
        for (final a in assets)
          HealthAssetRow(
            id: a.id,
            name: a.name,
            type: a.type,
            subType: a.subType,
            status: a.status,
            balanceMinor: a.balanceMinor,
            initMoneyMinor: a.initMoneyMinor,
            currency: a.currency,
            extraInfo: a.extraInfo,
            loanInfo: a.loanInfo,
            creditInfo: a.creditInfo,
            fixedDepositInfo: a.fixedDepositInfo,
          ),
      ],
      records: <HealthRecordRow>[
        for (final r in records)
          HealthRecordRow(
            recordId: r.recordId,
            type: r.type,
            subType: r.subType,
            moneyMinor: r.moneyMinor,
            discountMinor: r.discountMinor,
            recordTime: r.recordTime,
            createDate: r.createDate,
            recordCatId: r.recordCatId,
            assetId: r.assetId,
            fromAssetId: r.fromAssetId,
            toAssetId: r.toAssetId,
            accountBookId: r.accountBookId,
            installment: r.installment,
            relInfo: r.relInfo,
            extraInfo: r.extraInfo,
          ),
      ],
      books: <HealthBookRow>[
        for (final b in books)
          HealthBookRow(id: b.id, name: b.name, extraInfo: b.extraInfo),
      ],
      categories: <HealthCategoryRow>[
        for (final c in categories)
          HealthCategoryRow(
            id: c.id,
            name: c.name,
            accountBookId: c.accountBookId,
            parentCatId: c.parentCatId,
            extraInfo: c.extraInfo,
          ),
      ],
      tags: <HealthTagRow>[
        for (final t in tags)
          HealthTagRow(tagId: t.tagId, name: t.name, extraInfo: t.extraInfo),
      ],
      tagRecords: <HealthTagRecordRow>[
        for (final tr in tagRecords)
          HealthTagRecordRow(tagId: tr.tagId, recordId: tr.recordId),
      ],
      auxJsonRows: auxJsonRows,
      savingsPlans: <HealthSavingsPlanRow>[
        for (final p in savePlans)
          HealthSavingsPlanRow(
            id: p.id,
            name: p.name,
            savedMoneyMinor: p.savedMoneyMinor,
            extraInfo: p.extraInfo,
          ),
      ],
      savingsPlanRecords: <HealthSavingsPlanRecordRow>[
        for (final pr in savePlanRecords)
          HealthSavingsPlanRecordRow(
            id: pr.id,
            planId: pr.planId,
            recordMoneyMinor: pr.recordMoneyMinor,
            recordId: pr.recordId,
          ),
      ],
      installments: <HealthInstallmentRow>[
        for (final inst in installments)
          HealthInstallmentRow(
            id: inst.id,
            name: inst.name,
            assetId: inst.assetId,
            principalMinor: inst.principalMinor,
            chargeMinor: inst.chargeMinor,
            periods: inst.periods,
            chargeWay: inst.chargeWay,
            calWay: inst.calWay,
            remainderIn: inst.remainderIn,
            startDate: inst.startDate,
            nextPeriod: inst.nextPeriod,
            credited: inst.credited,
            exi: inst.exi,
          ),
      ],
      orphanAttachmentNames: orphanAttachmentNames,
      rates: rates,
      nowMs: _now(),
    );
  }

  Future<List<String>> _scanOrphanNamesIfAvailable() async {
    final svc = _attachmentService;
    if (svc == null) return const <String>[];
    try {
      final scan = await svc.scanOrphanAttachments();
      return scan.orphanFileNames;
    } on Object {
      return const <String>[];
    }
  }

  /// Runs a consistent read-only health check across all ledger tables (`ADR-012`).
  Future<DataHealthReport> checkHealth() async {
    final orphans = await _scanOrphanNamesIfAvailable();
    return guardDatabase(
      () => db.transaction(
        () => _evaluateCurrentSnapshot(orphanAttachmentNames: orphans),
      ),
    );
  }

  /// Atomically repairs drifted non-credit cached balances, drifted debt
  /// principals/statuses, and orphan `tag_record` rows (`ADR-009`, `ADR-012`).
  ///
  /// Never modifies credit card (`asset.type == 6`) balances or `init_money_minor`,
  /// and never alters user bill records.
  Future<DataHealthRepairResult> repairDataHealth({
    required String commandId,
  }) async {
    if (commandId.isEmpty || commandId.length > 128) {
      throw const Failure(FailureCode.validation, '提交标识无效');
    }
    const payload = <Object?>['repair-data-health-v1'];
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
          return DataHealthRepairResult.fromJsonString(previous.resultId);
        }

        final preOrphans = await _scanOrphanNamesIfAvailable();
        final report = await _evaluateCurrentSnapshot(
          orphanAttachmentNames: preOrphans,
        );

        // 1. Repair ordinary / savings / investment cached balances (strictly non-credit, non-debt).
        for (final patch in report.ordinaryRepairs) {
          final live = await (db.select(
            db.assets,
          )..where((t) => t.id.equals(patch.assetId))).getSingleOrNull();
          if (live == null ||
              live.type == AssetType.credit ||
              live.type == AssetType.debt) {
            continue;
          }
          final checkedMinor = Money.minor(
            patch.expectedBalanceMinor,
            patch.currency,
          ).storageMinor;
          await (db.update(db.assets)..where((t) => t.id.equals(patch.assetId)))
              .write(AssetsCompanion(balanceMinor: Value(checkedMinor)));
        }

        // 2. Repair debt principals, statuses, and `loan_info` snapshots.
        for (final patch in report.debtRepairs) {
          final live = await (db.select(
            db.assets,
          )..where((t) => t.id.equals(patch.assetId))).getSingleOrNull();
          if (live == null || live.type != AssetType.debt) {
            continue;
          }
          final checkedMinor = Money.minor(
            patch.expectedBalanceMinor,
            patch.currency,
          ).storageMinor;
          await (db.update(
            db.assets,
          )..where((t) => t.id.equals(patch.assetId))).write(
            AssetsCompanion(
              balanceMinor: Value(checkedMinor),
              status: Value(patch.expectedStatus),
              loanInfo: Value(patch.encodedLoanInfo),
            ),
          );
        }

        // 3. Delete orphan `tag_record` rows.
        for (final patch in report.orphanTagRepairs) {
          await (db.delete(db.tagRecords)..where(
                (t) =>
                    t.tagId.equals(patch.tagId) &
                    t.recordId.equals(patch.recordId),
              ))
              .go();
        }

        // 4. Heal drifted `money_save_plan.saved_money_minor`.
        for (final patch in report.savingsRepairs) {
          final checkedMinor = Money.minor(
            patch.expectedSavedMinor,
          ).storageMinor;
          await (db.update(
            db.moneySavePlans,
          )..where((t) => t.id.equals(patch.planId))).write(
            MoneySavePlansCompanion(savedMoneyMinor: Value(checkedMinor)),
          );
        }

        // 5. Sync drifted `asset.credit_info` uncredited installment liability.
        for (final patch in report.creditInstallmentRepairs) {
          final live = await (db.select(
            db.assets,
          )..where((t) => t.id.equals(patch.assetId))).getSingleOrNull();
          if (live == null || live.type != AssetType.credit) continue;
          await (db.update(
            db.assets,
          )..where((t) => t.id.equals(patch.assetId))).write(
            AssetsCompanion(creditInfo: Value(patch.encodedCreditInfo)),
          );
        }

        var removedOrphanAttCount = 0;
        if (report.orphanAttachmentRepairs.isNotEmpty &&
            _attachmentService != null) {
          removedOrphanAttCount = await _attachmentService
              .deleteUnreferencedAttachmentFiles(
                report.orphanAttachmentRepairs,
              );
        }

        final postOrphans = await _scanOrphanNamesIfAvailable();
        final postReport = await _evaluateCurrentSnapshot(
          orphanAttachmentNames: postOrphans,
        );
        final manualIssues = postReport.issues
            .where((i) => i.severity != DataHealthSeverity.info)
            .length;
        final result = DataHealthRepairResult(
          repairedOrdinaryCount: report.ordinaryRepairs.length,
          repairedDebtCount: report.debtRepairs.length,
          removedOrphanTagCount: report.orphanTagRepairs.length,
          remainingManualIssueCount: manualIssues,
          repairedSavingsCount: report.savingsRepairs.length,
          repairedCreditInstallmentCount:
              report.creditInstallmentRepairs.length,
          removedOrphanAttachmentCount: removedOrphanAttCount,
        );

        await db
            .into(db.writeCommands)
            .insert(
              WriteCommandsCompanion.insert(
                commandId: commandId,
                payloadHash: hash,
                resultId: jsonEncode(result.toJson()),
                committedAt: _now(),
              ),
            );
        return result;
      }),
    );
  }
}
