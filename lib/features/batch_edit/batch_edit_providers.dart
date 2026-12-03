import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../data/db/database.dart';
import '../../data/tools/batch_record_service.dart';
import '../../domain/ledger/record_extra.dart';
import '../../domain/ledger/record_relations.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/fixed_deposit.dart' show decodeFixedDepositList;
import '../../domain/rules/installment_rules.dart' show InstallmentExtra;

export '../../data/tools/batch_record_service.dart';

final batchRecordServiceProvider = FutureProvider<BatchRecordService>(
  (ref) async => BatchRecordService(await ref.watch(databaseProvider.future)),
);

/// Streams selectable records in [bookId] newest-first (filtering out internal
/// transfer-fee children and reimbursement receipt sub-rows).
final batchBookRecordsProvider = StreamProvider.family<List<LedgerRecord>, int>(
  (ref, bookId) async* {
    final db = await ref.watch(databaseProvider.future);
    final query = db.select(db.records)
      ..where(
        (t) =>
            t.accountBookId.equals(bookId) &
            t.type.equals(RecordType.reimburseReceipt).not(),
      )
      ..orderBy([
        (t) => OrderingTerm.desc(t.recordTime),
        (t) => OrderingTerm.desc(t.createDate),
        (t) => OrderingTerm.desc(t.recordId),
      ]);
    yield* query.watch().map((rows) {
      return [
        for (final r in rows)
          if (!isTransferFeeChildRecord(
            type: r.type,
            relations: RecordRelations.parse(r.relInfo),
          ))
            r,
      ];
    });
  },
);

typedef BatchPlanLockSet = ({
  Set<String> savingsRecordIds,
  Set<String> fixedDepositRecordIds,
  Set<String> advanceOriginsWithChildren,
  Map<int, int?> earlySettledInstallments,
});

const BatchPlanLockSet emptyBatchPlanLockSet = (
  savingsRecordIds: <String>{},
  fixedDepositRecordIds: <String>{},
  advanceOriginsWithChildren: <String>{},
  earlySettledInstallments: <int, int?>{},
);

/// Watches plan-linked record IDs (`money_save_plan_record`, `fixed_deposit_info`,
/// `installment` early-settle state, and `adbi_origin_id` children) so
/// `BatchEditPage` reflects anti-tampering locks immediately.
final batchPlanLockSetProvider = StreamProvider<BatchPlanLockSet>((ref) async* {
  final db = await ref.watch(databaseProvider.future);
  yield* db
      .customSelect(
        'SELECT 1',
        readsFrom: {
          db.moneySavePlanRecords,
          db.assets,
          db.records,
          db.installments,
        },
      )
      .watch()
      .asyncMap((_) async {
        final saveRows = await db
            .customSelect(
              'SELECT record_id FROM money_save_plan_record '
              "WHERE record_id IS NOT NULL AND TRIM(record_id) != ''",
            )
            .get();
        final savingsIds = <String>{
          for (final row in saveRows) row.read<String>('record_id').trim(),
        };

        final assetRows = await db
            .customSelect(
              'SELECT fixed_deposit_info FROM asset '
              'WHERE fixed_deposit_info IS NOT NULL '
              "AND TRIM(fixed_deposit_info) != ''",
            )
            .get();
        final depositIds = <String>{};
        for (final row in assetRows) {
          try {
            final items = decodeFixedDepositList(
              row.read<String?>('fixed_deposit_info'),
            );
            for (final item in items) {
              for (final id in [
                item.transferRecordId,
                item.adjustRecordId,
                item.incomeRecordId,
              ]) {
                if (id != null && id.trim().isNotEmpty) {
                  depositIds.add(id.trim());
                }
              }
            }
          } on Failure {
            continue;
          }
        }

        final advRows = await db
            .customSelect(
              "SELECT json_extract(extra_info, '\$.adbi_origin_id') AS oid "
              'FROM record '
              "WHERE json_extract(extra_info, '\$.adbi_origin_id') IS NOT NULL",
            )
            .get();
        final advOrigins = <String>{
          for (final row in advRows)
            if (row.read<String?>('oid') case final oid?
                when oid.trim().isNotEmpty)
              oid.trim(),
        };
        for (final row
            in await (db.select(db.records)..where(
                  (t) => t.type.isIn(const [
                    RecordType.advanceIncome,
                    RecordType.advanceExpense,
                  ]),
                ))
                .get()) {
          try {
            if (RecordExtra.parse(row.extraInfo).advance != null) {
              advOrigins.add(row.recordId);
            }
          } on Failure {
            continue;
          }
        }

        final earlySettled = <int, int?>{};
        for (final inst in await db.select(db.installments).get()) {
          try {
            final exi = InstallmentExtra.parse(inst.exi);
            if (exi.settledEarly) {
              earlySettled[inst.id] = exi.settledPeriod;
            }
          } on Failure {
            continue;
          }
        }

        return (
          savingsRecordIds: savingsIds,
          fixedDepositRecordIds: depositIds,
          advanceOriginsWithChildren: advOrigins,
          earlySettledInstallments: earlySettled,
        );
      });
});
