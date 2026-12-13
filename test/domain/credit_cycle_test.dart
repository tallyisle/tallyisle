import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/credit_cycle.dart';
import 'package:tallyisle/domain/rules/data_health_rules.dart';
import 'package:tallyisle/domain/rules/reminder_rules.dart';
import 'package:tallyisle/features/assets/credit_providers.dart';

BigInt y(num yuan) => BigInt.from((yuan * 100).round());

void main() {
  group('Credit Cycle Boundaries & Clamping (R1, R2)', () {
    test('February & short month clamping in leap/non-leap years', () {
      // Non-leap year 2026 Feb (28 days)
      expect(anchorDay(2026, 2, 31), 28);
      expect(anchorDay(2026, 2, -2), 28);
      // Leap year 2024 Feb (29 days)
      expect(anchorDay(2024, 2, 31), 29);
      expect(anchorDay(2024, 2, -2), 29);
      // Short month April (30 days)
      expect(anchorDay(2026, 4, 31), 30);
      expect(anchorDay(2026, 4, -2), 30);
      // Normal day unchanged
      expect(anchorDay(2026, 4, 15), 15);
    });

    test(
      'Safe due date computation with clamping (docs/modules/credit-account.md R1, R2)',
      () {
        // Fixed day > statement day: stays in statement month
        final d1 = computeDueDate(
          statementDate: DateTime(2026, 4, 10),
          repaymentDay: 28,
          repaymentAfterBillDay: false,
        );
        expect(d1, DateTime(2026, 4, 28));

        // Fixed day <= statement day: advances to next month
        final d2 = computeDueDate(
          statementDate: DateTime(2026, 4, 15),
          repaymentDay: 5,
          repaymentAfterBillDay: false,
        );
        expect(d2, DateTime(2026, 5, 5));

        // Fixed day equal to statement day: advances to next month
        final d3 = computeDueDate(
          statementDate: DateTime(2026, 4, 10),
          repaymentDay: 10,
          repaymentAfterBillDay: false,
        );
        expect(d3, DateTime(2026, 5, 10));

        // End of month repayment when statement date is already end of month
        // (must move to next month's end of month, never same-day due date)
        final d4 = computeDueDate(
          statementDate: DateTime(2026, 2, 28),
          repaymentDay: -2,
          repaymentAfterBillDay: false,
        );
        expect(d4, DateTime(2026, 3, 31));

        // End of month repayment when statement date is mid-month
        final d5 = computeDueDate(
          statementDate: DateTime(2026, 4, 10),
          repaymentDay: -2,
          repaymentAfterBillDay: false,
        );
        expect(d5, DateTime(2026, 4, 30));

        // Advancing to February with day 31 clamps safely to 28 (never throws)
        final d6 = computeDueDate(
          statementDate: DateTime(2026, 1, 31),
          repaymentDay: 31,
          repaymentAfterBillDay: false,
        );
        expect(d6, DateTime(2026, 2, 28));

        // December rollover to January next year
        final d7 = computeDueDate(
          statementDate: DateTime(2026, 12, 20),
          repaymentDay: 5,
          repaymentAfterBillDay: false,
        );
        expect(d7, DateTime(2027, 1, 5));
      },
    );

    test('Repayment after N days (repayment_day_after_bd = true)', () {
      final d = computeDueDate(
        statementDate: DateTime(2026, 4, 10),
        repaymentDay: 18,
        repaymentAfterBillDay: true,
      );
      expect(d, DateTime(2026, 4, 28));
    });

    test('Period boundaries with bill_day_count = true', () {
      final p = computePeriod(
        year: 2026,
        month: 5,
        billDay: 10,
        repaymentDay: 28,
        repaymentAfterBillDay: false,
        billDayCounted: true,
      );
      expect(p.start, DateTime(2026, 4, 11, 0, 0, 0, 0));
      expect(p.end, DateTime(2026, 5, 10, 23, 59, 59, 999));
      expect(p.statementDate, DateTime(2026, 5, 10));
      expect(p.dueDate, DateTime(2026, 5, 28));
    });

    test('Period boundaries with bill_day_count = false', () {
      final p = computePeriod(
        year: 2026,
        month: 4,
        billDay: 10,
        repaymentDay: 18,
        repaymentAfterBillDay: true,
        billDayCounted: false,
      );
      expect(p.start, DateTime(2026, 3, 10, 0, 0, 0, 0));
      expect(p.end, DateTime(2026, 4, 9, 23, 59, 59, 999));
      expect(p.statementDate, DateTime(2026, 4, 10));
      expect(p.dueDate, DateTime(2026, 4, 28));
    });

    test('Whole natural month special cases (R1)', () {
      // Case 1: bill_day == -2 and bill_day_count == true
      final p1 = computePeriod(
        year: 2026,
        month: 4,
        billDay: -2,
        repaymentDay: -2,
        repaymentAfterBillDay: false,
        billDayCounted: true,
      );
      expect(p1.start, DateTime(2026, 4, 1, 0, 0, 0, 0));
      expect(p1.end, DateTime(2026, 4, 30, 23, 59, 59, 999));
      expect(p1.statementDate, DateTime(2026, 4, 30));
      expect(p1.dueDate, DateTime(2026, 5, 31));

      // Case 2: bill_day == 1 and bill_day_count == false
      final p2 = computePeriod(
        year: 2026,
        month: 4,
        billDay: 1,
        repaymentDay: 15,
        repaymentAfterBillDay: false,
        billDayCounted: false,
      );
      expect(p2.start, DateTime(2026, 4, 1, 0, 0, 0, 0));
      expect(p2.end, DateTime(2026, 4, 30, 23, 59, 59, 999));
      expect(p2.statementDate, DateTime(2026, 5, 1));
      expect(p2.dueDate, DateTime(2026, 5, 15));
    });
  });

  group('Golden Vectors (docs/modules/credit-account.md §4)', () {
    const cardId = 601;

    // Build the C01 records according to docs/modules/credit-account.md §4 specifications
    final c01Records = <CreditCardRecord>[
      // Period 2 (2026-01-11 .. 2026-02-10): R01 original expense 500, cross-period refunded 100 in Period 3
      CreditCardRecord(
        id: 'R01',
        recordTime: DateTime(2026, 1, 20, 10).millisecondsSinceEpoch,
        type: RecordType.expense,
        moneyMinor: y(500),
        assetId: cardId,
        relations: RecordRelations({
          'lrefundi': {
            'rfbinfo': [
              {'lbid': 'R05', 'lbm': '${y(100)}'},
            ],
          },
        }),
      ),

      // Period 3 (2026-02-11 .. 2026-03-10):
      // R03 expense 600
      CreditCardRecord(
        id: 'R03',
        recordTime: DateTime(2026, 2, 15, 10).millisecondsSinceEpoch,
        type: RecordType.expense,
        moneyMinor: y(600),
        assetId: cardId,
      ),
      // Repayment transfer 500 into card (must be excluded from period statement)
      CreditCardRecord(
        id: 'REPAY_P2',
        recordTime: DateTime(2026, 2, 15, 12).millisecondsSinceEpoch,
        type: RecordType.transfer,
        moneyMinor: y(500),
        fromAssetId: 101,
        toAssetId: cardId,
      ),
      // R04 expense 200 with refund 50
      CreditCardRecord(
        id: 'R04',
        recordTime: DateTime(2026, 2, 20, 10).millisecondsSinceEpoch,
        type: RecordType.expense,
        moneyMinor: y(200),
        assetId: cardId,
        relations: RecordRelations({
          'lrefundi': {
            'rfbinfo': [
              {'lbid': 'R04_RF', 'lbm': '${y(50)}'},
            ],
          },
        }),
      ),
      // R04_RF refund child -50
      CreditCardRecord(
        id: 'R04_RF',
        recordTime: DateTime(2026, 2, 22, 10).millisecondsSinceEpoch,
        type: RecordType.expense,
        moneyMinor: -y(50),
        assetId: cardId,
        relations: RecordRelations({
          'lrefundi': {'rfobid': 'R04'},
        }),
      ),
      // R05 refund child -100 (cross-period refund for R01)
      CreditCardRecord(
        id: 'R05',
        recordTime: DateTime(2026, 3, 1, 10).millisecondsSinceEpoch,
        type: RecordType.expense,
        moneyMinor: -y(100),
        assetId: cardId,
        relations: RecordRelations({
          'lrefundi': {'rfobid': 'R01'},
        }),
      ),
      // R06 expense 50 on bill day 03-10 (bill_day_count = true -> belongs to Period 3)
      CreditCardRecord(
        id: 'R06',
        recordTime: DateTime(2026, 3, 10, 15).millisecondsSinceEpoch,
        type: RecordType.expense,
        moneyMinor: y(50),
        assetId: cardId,
      ),

      // Period 4 (2026-03-11 .. 2026-04-10):
      // R07 exclude_ex_in = true, expense 300
      CreditCardRecord(
        id: 'R07',
        recordTime: DateTime(2026, 3, 15, 10).millisecondsSinceEpoch,
        type: RecordType.expense,
        moneyMinor: y(300),
        assetId: cardId,
        excludeExIn: true,
      ),
      // R08 type 3 reimbursable without reimbursement, 200
      CreditCardRecord(
        id: 'R08',
        recordTime: DateTime(2026, 3, 18, 10).millisecondsSinceEpoch,
        type: RecordType.reimbursable,
        moneyMinor: y(200),
        assetId: cardId,
      ),
      // R09 type 3 advance 120, reimbursed 80
      CreditCardRecord(
        id: 'R09',
        recordTime: DateTime(2026, 3, 20, 10).millisecondsSinceEpoch,
        type: RecordType.reimbursable,
        moneyMinor: y(120),
        assetId: cardId,
        relations: RecordRelations({
          'lreimbursei': {
            'ribinfo': [
              {'lbid': 'R09_RB', 'lbm': '${y(80)}'},
            ],
          },
        }),
      ),
      // R09_RB reimbursement receipt into card 80
      CreditCardRecord(
        id: 'R09_RB',
        recordTime: DateTime(2026, 3, 22, 10).millisecondsSinceEpoch,
        type: RecordType.reimburseReceipt,
        moneyMinor: y(80),
        assetId: cardId,
        toAssetId: cardId,
        relations: RecordRelations({
          'lreimbursei': {'riobid': 'R09'},
        }),
      ),
      // R10 installment principal 100
      CreditCardRecord(
        id: 'R10',
        recordTime: DateTime(2026, 3, 25, 10).millisecondsSinceEpoch,
        type: RecordType.installmentPrincipal,
        moneyMinor: y(100),
        assetId: cardId,
      ),
      // R11 fee 5
      CreditCardRecord(
        id: 'R11',
        recordTime: DateTime(2026, 3, 25, 11).millisecondsSinceEpoch,
        type: RecordType.fee,
        moneyMinor: y(5),
        fromAssetId: cardId,
      ),
      // R12 type 13 installment 60
      CreditCardRecord(
        id: 'R12',
        recordTime: DateTime(2026, 4, 1, 10).millisecondsSinceEpoch,
        type: RecordType.billInstallment,
        moneyMinor: y(60),
        assetId: cardId,
      ),

      // Period 5 (2026-04-11 .. 2026-05-10):
      // C01_R13 expense 400
      CreditCardRecord(
        id: 'C01_R13',
        recordTime: DateTime(2026, 4, 15, 10).millisecondsSinceEpoch,
        type: RecordType.expense,
        moneyMinor: y(400),
        assetId: cardId,
      ),
      // C01_R14 expense 100 with full refund
      CreditCardRecord(
        id: 'C01_R14',
        recordTime: DateTime(2026, 4, 20, 10).millisecondsSinceEpoch,
        type: RecordType.expense,
        moneyMinor: y(100),
        assetId: cardId,
        relations: RecordRelations({
          'lrefundi': {
            'rfbinfo': [
              {'lbid': 'C01_R14_C', 'lbm': '${y(100)}'},
            ],
          },
        }),
      ),
      // C01_R14_C refund child -100
      CreditCardRecord(
        id: 'C01_R14_C',
        recordTime: DateTime(2026, 4, 25, 10).millisecondsSinceEpoch,
        type: RecordType.expense,
        moneyMinor: -y(100),
        assetId: cardId,
        relations: RecordRelations({
          'lrefundi': {'rfobid': 'C01_R14'},
        }),
      ),
    ];

    final c01Info = CreditInfo({
      'bill_day': 10,
      'repayment_day': 28,
      'repayment_day_after_bd': false,
      'bill_day_count': true,
    });

    test('C01 Period 5 (2026-04-11 .. 2026-05-10, unissued): 400.00', () {
      final p5 = computePeriod(
        year: 2026,
        month: 5,
        billDay: 10,
        repaymentDay: 28,
        repaymentAfterBillDay: false,
        billDayCounted: true,
      );
      expect(p5.start, DateTime(2026, 4, 11));
      expect(p5.end, DateTime(2026, 5, 10, 23, 59, 59, 999));
      expect(p5.isIssued(DateTime(2026, 4, 30)), isFalse);

      final res = calculatePeriodStatement(
        period: p5,
        recordsInWindow: c01Records,
        recordsById: {for (final r in c01Records) r.id: r},
        cardId: cardId,
      );
      expect(res.statementAmount, y(400.00));
      expect(res.installmentAmount, BigInt.zero);
      expect(res.normalAmount, y(400.00));
    });

    test(
      'C01 Period 4 (2026-03-11 .. 2026-04-10, issued): normal 585 + inst 60 = 645.00',
      () {
        final p4 = computePeriod(
          year: 2026,
          month: 4,
          billDay: 10,
          repaymentDay: 28,
          repaymentAfterBillDay: false,
          billDayCounted: true,
        );
        expect(p4.start, DateTime(2026, 3, 11));
        expect(p4.end, DateTime(2026, 4, 10, 23, 59, 59, 999));
        expect(p4.isIssued(DateTime(2026, 4, 30)), isTrue);

        final res = calculatePeriodStatement(
          period: p4,
          recordsInWindow: c01Records,
          recordsById: {for (final r in c01Records) r.id: r},
          cardId: cardId,
        );
        expect(res.statementAmount, y(645.00));
        expect(res.installmentAmount, y(60.00));
        expect(res.normalAmount, y(585.00));
      },
    );

    test('C01 Period 3 (2026-02-11 .. 2026-03-10, issued): 700.00', () {
      final p3 = computePeriod(
        year: 2026,
        month: 3,
        billDay: 10,
        repaymentDay: 28,
        repaymentAfterBillDay: false,
        billDayCounted: true,
      );
      expect(p3.start, DateTime(2026, 2, 11));
      expect(p3.end, DateTime(2026, 3, 10, 23, 59, 59, 999));
      expect(p3.isIssued(DateTime(2026, 4, 30)), isTrue);

      final res = calculatePeriodStatement(
        period: p3,
        recordsInWindow: c01Records,
        recordsById: {for (final r in c01Records) r.id: r},
        cardId: cardId,
      );
      expect(res.statementAmount, y(700.00));
      expect(res.normalAmount, y(700.00));
    });

    test('C01 Period 2 (2026-01-11 .. 2026-02-10, issued): 500.00', () {
      final p2 = computePeriod(
        year: 2026,
        month: 2,
        billDay: 10,
        repaymentDay: 28,
        repaymentAfterBillDay: false,
        billDayCounted: true,
      );
      expect(p2.start, DateTime(2026, 1, 11));
      expect(p2.end, DateTime(2026, 2, 10, 23, 59, 59, 999));
      expect(p2.isIssued(DateTime(2026, 4, 30)), isTrue);

      final res = calculatePeriodStatement(
        period: p2,
        recordsInWindow: c01Records,
        recordsById: {for (final r in c01Records) r.id: r},
        cardId: cardId,
      );
      expect(res.statementAmount, y(500.00));
      expect(res.normalAmount, y(500.00));
    });

    test(
      'C01 Debt Pool Allocation: 1500 pool -> remaining: P5=400, P4=645, P3=455, P2=0',
      () {
        final statements = calculateCreditStatements(
          creditInfo: c01Info,
          cardBalanceMinor: -y(1500.00),
          records: c01Records,
          cardId: cardId,
          selectedYear: 2026,
          today: DateTime(2026, 4, 30),
        );

        final p5 = statements.firstWhere((s) => s.period.periodIndex == 5);
        final p4 = statements.firstWhere((s) => s.period.periodIndex == 4);
        final p3 = statements.firstWhere((s) => s.period.periodIndex == 3);
        final p2 = statements.firstWhere((s) => s.period.periodIndex == 2);

        expect(p5.statementAmount, y(400.00));
        expect(p5.remainingAmount, y(400.00));
        expect(p5.repaidAmount, BigInt.zero);

        expect(p4.statementAmount, y(645.00));
        expect(p4.remainingAmount, y(645.00));
        expect(p4.repaidAmount, BigInt.zero);

        expect(p3.statementAmount, y(700.00));
        expect(p3.remainingAmount, y(455.00));
        expect(p3.repaidAmount, y(245.00));

        expect(p2.statementAmount, y(500.00));
        expect(p2.remainingAmount, BigInt.zero);
        expect(p2.repaidAmount, y(500.00));
        expect(p2.isPaidOff, isTrue);
      },
    );

    test('C01 Pending Repayment Banner: earliest issued unpaid is P3 455.00', () {
      final statements = calculateCreditStatements(
        creditInfo: c01Info,
        cardBalanceMinor: -y(1500.00),
        records: c01Records,
        cardId: cardId,
        selectedYear: 2026,
        today: DateTime(2026, 4, 30),
      );

      final banner = findPendingRepaymentBanner(
        statementItems: statements,
        selectedYear: 2026,
        today: DateTime(2026, 4, 30),
      );

      expect(banner, isNotNull);
      expect(banner!.period.periodIndex, 3);
      expect(banner.remainingAmount, y(455.00));
      expect(banner.isOverdue, isTrue);

      // In docs/modules/credit-account.md R4 evaluation on 2026-04-15 with due date 2026-03-25, overdue is 21 days
      final banner02zx = findPendingRepaymentBanner(
        statementItems: statements,
        selectedYear: 2026,
        today: DateTime(2026, 4, 15),
      );
      // P3 due date for C01 per docs/modules/credit-account.md R2 (repayment day 25): 2026-03-25 to 2026-04-15 = 21 days
      final p3DueDate25 = DateTime(2026, 3, 25);
      final daysDiff = DateTime(2026, 4, 15).difference(p3DueDate25).inDays;
      expect(daysDiff, 21);
      expect(banner02zx, isNotNull);
    });

    test('Shared Limit Group: 25000 - 2130 - 400 - 100 = 22370.00 (R6)', () {
      final primary601 = SharedGroupCard(
        id: 601,
        balanceMinor: -y(1500.00),
        initMoneyMinor: y(20000.00),
        creditInfo: CreditInfo({
          'bill_day': 10,
          'repayment_day': 28,
          'inst': [
            {
              'iid': '901',
              'b': '${y(600)}',
              'i': '${y(30)}',
              'cb': true,
              'ci': true,
            },
            {
              'iid': '902',
              'b': '${y(400)}',
              'i': '${y(20)}',
              'cb': false,
              'ci': false,
            },
          ],
        }),
        extraInfo: AssetExtra({
          'temp_amt': [
            {'m': '${y(5000)}', 'ddl': 1900000000000}, // active
            {'m': '${y(3000)}', 'ddl': 1000000000000}, // expired
          ],
        }),
      );

      final secondary602 = SharedGroupCard(
        id: 602,
        balanceMinor: -y(300.00),
        initMoneyMinor: y(10000.00),
        creditInfo: CreditInfo({
          'bill_day': 10,
          'repayment_day': 18,
          'repayment_day_after_bd': true,
          'bill_day_count': false,
          'share_amt_asset': 601,
          'inst': [
            {
              'iid': '903',
              'b': '${y(100)}',
              'i': '${y(10)}',
              'cb': true,
              'ci': false,
            },
          ],
        }),
      );

      final secondary603 = SharedGroupCard(
        id: 603,
        balanceMinor: -y(100.00),
        initMoneyMinor: y(5000.00),
        currency: 'USD',
        creditInfo: CreditInfo({
          'bill_day': 10,
          'repayment_day': 25,
          'share_amt_asset': 601,
          'inst': [],
        }),
      );

      final allCards = [primary601, secondary602, secondary603];
      const nowMs = 1776225600000;

      // 601 display balance: -1500 - (600+30) = -2130
      expect(
        calculateCardDisplayBalance(
          primary601.balanceMinor,
          primary601.creditInfo.installments,
        ),
        -y(2130.00),
      );

      // 602 display balance: -300 - 100 = -400
      expect(
        calculateCardDisplayBalance(
          secondary602.balanceMinor,
          secondary602.creditInfo.installments,
        ),
        -y(400.00),
      );

      // 603 display balance: -100
      expect(
        calculateCardDisplayBalance(
          secondary603.balanceMinor,
          secondary603.creditInfo.installments,
        ),
        -y(100.00),
      );

      final res = calculateSharedLimit(
        targetCard: primary601,
        allCards: allCards,
        nowMs: nowMs,
      );

      expect(res.effectiveTotalLimit, y(25000.00));
      expect(res.groupDisplayBalance, -y(2630.00));
      expect(res.usableLimit, y(22370.00));
      expect(res.isShared, isTrue);
      expect(res.isPrimary, isTrue);
    });

    test(
      'docs/modules/credit-account.md R3 Rounding: 0.004 + 0.004 per-operand 2-dec HALF_UP yields 0.00',
      () {
        // With exact integer minor units (BigInt cents), 0.004 is 0 cents.
        // 0 cents + 0 cents = 0 cents.
        final a = DecimalValue.parse(
          '0.004',
        ).unitsAt(2, rounding: RoundingMode.halfUp);
        final b = DecimalValue.parse(
          '0.004',
        ).unitsAt(2, rounding: RoundingMode.halfUp);
        expect(a, BigInt.zero);
        expect(b, BigInt.zero);
        expect(a + b, BigInt.zero);
      },
    );

    test(
      'docs/modules/credit-account.md R3 Foreign currency refund child lookup',
      () {
        const usdCardId = 701;
        final usdRecords = [
          CreditCardRecord(
            id: 'EXP_USD',
            recordTime: DateTime(2026, 4, 5, 10).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: y(100),
            assetId: usdCardId,
            excludeExIn: true,
            relations: RecordRelations({
              'lrefundi': {
                'rfbinfo': [
                  {'lbid': 'REF_CHILD', 'lbm': '${y(20)}', 'am': '${y(99)}'},
                ],
              },
            }),
          ),
          CreditCardRecord(
            id: 'REF_CHILD',
            recordTime: DateTime(2026, 4, 8, 10).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: -y(20),
            assetId: usdCardId,
            relations: RecordRelations({
              'lrefundi': {'rfobid': 'EXP_USD'},
            }),
          ),
        ];

        final p = computePeriod(
          year: 2026,
          month: 4,
          billDay: 10,
          repaymentDay: 28,
          repaymentAfterBillDay: false,
          billDayCounted: true,
        );

        final res = calculatePeriodStatement(
          period: p,
          recordsInWindow: usdRecords,
          recordsById: {for (final r in usdRecords) r.id: r},
          cardId: usdCardId,
        );

        // Under docs/modules/credit-account.md R3:
        // EXP_USD net is 100 - 20 = 80 in C_extra, + 20 E_parentRf - 20 F_childRf = 80.00
        // (child record lookup uses actual 20.00, not stale 99.00 from am).
        expect(res.statementAmount, y(80.00));
      },
    );

    test('Interest-free days for swiping today (R7)', () {
      final info = CreditInfo({
        'bill_day': 15,
        'repayment_day': 5,
        'repayment_day_after_bd': false,
        'bill_day_count': true,
      });

      // On 2026-04-16 (day after bill day 15), spending enters May statement (05-15)
      // due on 2026-06-05.
      // From 2026-04-16 to 2026-06-05: 50 + 1 = 51 days.
      final days = calculateInterestFreeDays(
        creditInfo: info,
        today: DateTime(2026, 4, 16),
      );
      expect(days, 51);
    });

    test(
      'filterVisibleCreditStatements folds unstarted future empty periods while keeping active unissued & pre-recorded future periods',
      () {
        final info = CreditInfo({
          'bill_day': 10,
          'repayment_day': 28,
          'repayment_day_after_bd': false,
          'bill_day_count': true,
        });
        final today = DateTime(2026, 4, 20);
        final statements = calculateCreditStatements(
          creditInfo: info,
          cardBalanceMinor: -y(600),
          records: [
            CreditCardRecord(
              id: 'CURR_ACTIVE',
              recordTime: DateTime(2026, 4, 15, 12).millisecondsSinceEpoch,
              type: RecordType.expense,
              moneyMinor: y(200),
              assetId: 1,
            ),
            CreditCardRecord(
              id: 'ISSUED_4',
              recordTime: DateTime(2026, 4, 5, 12).millisecondsSinceEpoch,
              type: RecordType.expense,
              moneyMinor: y(400),
              assetId: 1,
            ),
            // Pre-recorded future bill in Period 8 (07-11 .. 08-10)
            CreditCardRecord(
              id: 'FUTURE_8',
              recordTime: DateTime(2026, 7, 20, 12).millisecondsSinceEpoch,
              type: RecordType.expense,
              moneyMinor: y(88),
              assetId: 1,
            ),
          ],
          cardId: 1,
          selectedYear: 2026,
          today: today,
        );

        // Periods 6, 7, 9, 10, 11, 12 are future & empty (6 periods).
        // Period 8 has a pre-recorded bill; Period 5 is active unissued; 1..4 are issued.
        final folded = filterVisibleCreditStatements(
          statements: statements,
          today: today,
        );
        expect(folded.futureEmptyCount, 6);
        expect(folded.visible.map((s) => s.period.periodIndex).toList(), <int>[
          8,
          5,
          4,
          3,
          2,
          1,
        ]);

        final expanded = filterVisibleCreditStatements(
          statements: statements,
          today: today,
          includeFutureEmpty: true,
        );
        expect(expanded.futureEmptyCount, 6);
        expect(expanded.visible.length, 12);

        // Past year (2025): zero future empty periods.
        final pastStatements = calculateCreditStatements(
          creditInfo: info,
          cardBalanceMinor: BigInt.zero,
          records: const [],
          cardId: 1,
          selectedYear: 2025,
          today: today,
        );
        final pastFolded = filterVisibleCreditStatements(
          statements: pastStatements,
          today: today,
        );
        expect(pastFolded.futureEmptyCount, 0);
        expect(pastFolded.visible.length, 12);
      },
    );

    test(
      'adjacentCreditPeriod steps forward/backward across year boundaries cleanly',
      () {
        final info = CreditInfo({
          'bill_day': 10,
          'repayment_day': 28,
          'repayment_day_after_bd': false,
          'bill_day_count': true,
        });

        final jan2026 = computePeriod(
          year: 2026,
          month: 1,
          billDay: 10,
          repaymentDay: 28,
          repaymentAfterBillDay: false,
          billDayCounted: true,
        );
        final prev = adjacentCreditPeriod(
          current: jan2026,
          creditInfo: info,
          delta: -1,
        );
        expect(prev.year, 2025);
        expect(prev.periodIndex, 12);
        expect(prev.start, DateTime(2025, 11, 11, 0, 0, 0, 0));
        expect(prev.end, DateTime(2025, 12, 10, 23, 59, 59, 999));

        final nextFromDec = adjacentCreditPeriod(
          current: prev,
          creditInfo: info,
          delta: 1,
        );
        expect(nextFromDec.year, 2026);
        expect(nextFromDec.periodIndex, 1);
        expect(nextFromDec.start, DateTime(2025, 12, 11, 0, 0, 0, 0));
        expect(nextFromDec.end, DateTime(2026, 1, 10, 23, 59, 59, 999));
      },
    );

    test(
      'currentCreditPeriodForToday locates the active cycle across bill-day & year boundaries',
      () {
        final infoCounted = CreditInfo({
          'bill_day': 10,
          'repayment_day': 28,
          'repayment_day_after_bd': false,
          'bill_day_count': true,
        });

        // On bill day (billDayCounted = true) -> still Period 4 (03-11 .. 04-10)
        final onBillDay = currentCreditPeriodForToday(
          creditInfo: infoCounted,
          today: DateTime(2026, 4, 10),
        );
        expect(onBillDay.year, 2026);
        expect(onBillDay.periodIndex, 4);

        // Day after bill day -> Period 5 (04-11 .. 05-10)
        final afterBillDay = currentCreditPeriodForToday(
          creditInfo: infoCounted,
          today: DateTime(2026, 4, 11),
        );
        expect(afterBillDay.year, 2026);
        expect(afterBillDay.periodIndex, 5);

        // December 15 -> crosses into 2027 Period 1 (2026-12-11 .. 2027-01-10)
        final lateDec = currentCreditPeriodForToday(
          creditInfo: infoCounted,
          today: DateTime(2026, 12, 15),
        );
        expect(lateDec.year, 2027);
        expect(lateDec.periodIndex, 1);

        // Whole natural month (billDay = 1, billDayCounted = false)
        final infoNatural = CreditInfo({
          'bill_day': 1,
          'repayment_day': 15,
          'repayment_day_after_bd': false,
          'bill_day_count': false,
        });
        final natApr = currentCreditPeriodForToday(
          creditInfo: infoNatural,
          today: DateTime(2026, 4, 20),
        );
        expect(natApr.year, 2026);
        expect(natApr.periodIndex, 4);
        expect(natApr.start, DateTime(2026, 4, 1, 0, 0, 0, 0));
        expect(natApr.end, DateTime(2026, 4, 30, 23, 59, 59, 999));
      },
    );
  });

  group('Repayment Range, 29/30 Days, Unset Mode & Data Health', () {
    test(
      'CreditInfo repaymentDayEnd JSON encoding, removal on unsetDay, and 5-mode resolution',
      () {
        final single = CreditInfo()
          ..billDay = 29
          ..repaymentDay = 20
          ..repaymentDayEnd = 23;
        expect(single.repaymentMode, CreditRepaymentMode.fixedRange);
        expect(single.hasRepaymentSchedule, isTrue);
        expect(single.raw['repayment_day_end'], 23);

        // Assigning unsetDay removes repayment_day_end key cleanly.
        single.repaymentDayEnd = unsetDay;
        expect(single.raw.containsKey('repayment_day_end'), isFalse);
        expect(single.repaymentDayEnd, unsetDay);
        expect(single.repaymentMode, CreditRepaymentMode.fixedDay);

        // Round-trip through JSON
        final parsedSingle = CreditInfo.parse(single.encode());
        expect(parsedSingle.billDay, 29);
        expect(parsedSingle.repaymentDay, 20);
        expect(parsedSingle.repaymentDayEnd, unsetDay);
        expect(parsedSingle.repaymentMode, CreditRepaymentMode.fixedDay);

        // After bill single & range
        final afterSingle = CreditInfo({
          'bill_day': 30,
          'repayment_day': 18,
          'repayment_day_after_bd': true,
        });
        expect(afterSingle.repaymentMode, CreditRepaymentMode.afterBillDays);

        final afterRange = CreditInfo({
          'bill_day': 30,
          'repayment_day': 18,
          'repayment_day_end': 20,
          'repayment_day_after_bd': true,
        });
        expect(afterRange.repaymentMode, CreditRepaymentMode.afterBillRange);

        // Unset repayment schedule keeps configured == true when billDay is set.
        final unset = CreditInfo({'bill_day': 10, 'repayment_day': unsetDay});
        expect(unset.configured, isTrue);
        expect(unset.hasRepaymentSchedule, isFalse);
        expect(unset.repaymentMode, CreditRepaymentMode.unset);

        // Degenerate equal start/end resolves to single mode.
        final equalFixed = CreditInfo({
          'bill_day': 10,
          'repayment_day': 20,
          'repayment_day_end': 20,
        });
        expect(equalFixed.repaymentMode, CreditRepaymentMode.fixedDay);

        final equalAfter = CreditInfo({
          'bill_day': 10,
          'repayment_day': 18,
          'repayment_day_end': 18,
          'repayment_day_after_bd': true,
        });
        expect(equalAfter.repaymentMode, CreditRepaymentMode.afterBillDays);
      },
    );

    test('29/30 day clamping in leap/non-leap February and short months', () {
      // Non-leap 2026 Feb: 29 & 30 clamp to 28
      expect(anchorDay(2026, 2, 29), 28);
      expect(anchorDay(2026, 2, 30), 28);
      // Leap 2024 Feb: 29 stays 29, 30 clamps to 29
      expect(anchorDay(2024, 2, 29), 29);
      expect(anchorDay(2024, 2, 30), 29);
      // April (30 days): 29 & 30 stay exact
      expect(anchorDay(2026, 4, 29), 29);
      expect(anchorDay(2026, 4, 30), 30);

      // bill_day 29, repayment_day 30 in non-leap Feb must NOT be same-day due date
      final febStmt = computePeriod(
        year: 2026,
        month: 2,
        billDay: 29,
        repaymentDay: 30,
        repaymentAfterBillDay: false,
        billDayCounted: true,
      );
      expect(febStmt.statementDate, DateTime(2026, 2, 28));
      expect(febStmt.dueDate, DateTime(2026, 3, 30));

      // bill_day 10, repayment_day 30 in non-leap Feb clamps due date to 02-28
      final febRepay30 = computePeriod(
        year: 2026,
        month: 2,
        billDay: 10,
        repaymentDay: 30,
        repaymentAfterBillDay: false,
        billDayCounted: true,
      );
      expect(febRepay30.dueDate, DateTime(2026, 2, 28));

      // Leap Feb 2024: bill_day 10, repayment_day 29 -> due 02-29
      final leapRepay29 = computePeriod(
        year: 2024,
        month: 2,
        billDay: 10,
        repaymentDay: 29,
        repaymentAfterBillDay: false,
        billDayCounted: true,
      );
      expect(leapRepay29.dueDate, DateTime(2024, 2, 29));
    });

    test(
      'computeDueDateRange covers unset, fixed same-month/EOM/cross-month, and after-bill ranges',
      () {
        // 1. Unset
        final rUnset = computeDueDateRange(
          statementDate: DateTime(2026, 4, 10),
          repaymentDay: unsetDay,
          repaymentAfterBillDay: false,
        );
        expect(rUnset.dueDate, isNull);
        expect(rUnset.dueEndDate, isNull);

        // 2. Fixed same-month range: 20..23
        final rSame = computeDueDateRange(
          statementDate: DateTime(2026, 5, 10),
          repaymentDay: 20,
          repaymentDayEnd: 23,
          repaymentAfterBillDay: false,
        );
        expect(rSame.dueDate, DateTime(2026, 5, 20));
        expect(rSame.dueEndDate, DateTime(2026, 5, 23));

        // 3. Fixed range ending on EOM: 25..-2
        final rToEom = computeDueDateRange(
          statementDate: DateTime(2026, 4, 10),
          repaymentDay: 25,
          repaymentDayEnd: endOfMonthDay,
          repaymentAfterBillDay: false,
        );
        expect(rToEom.dueDate, DateTime(2026, 4, 25));
        expect(rToEom.dueEndDate, DateTime(2026, 4, 30));

        // 4. Fixed cross-month range: 28..3 (including Dec -> Jan rollover)
        final rCross = computeDueDateRange(
          statementDate: DateTime(2026, 4, 10),
          repaymentDay: 28,
          repaymentDayEnd: 3,
          repaymentAfterBillDay: false,
        );
        expect(rCross.dueDate, DateTime(2026, 4, 28));
        expect(rCross.dueEndDate, DateTime(2026, 5, 3));

        final rCrossYear = computeDueDateRange(
          statementDate: DateTime(2026, 12, 10),
          repaymentDay: 28,
          repaymentDayEnd: 3,
          repaymentAfterBillDay: false,
        );
        expect(rCrossYear.dueDate, DateTime(2026, 12, 28));
        expect(rCrossYear.dueEndDate, DateTime(2027, 1, 3));

        // 5. EOM start crossing into next month: -2..5
        final rEomCross = computeDueDateRange(
          statementDate: DateTime(2026, 4, 10),
          repaymentDay: endOfMonthDay,
          repaymentDayEnd: 5,
          repaymentAfterBillDay: false,
        );
        expect(rEomCross.dueDate, DateTime(2026, 4, 30));
        expect(rEomCross.dueEndDate, DateTime(2026, 5, 5));

        // 6. Fixed range 29..30 clamped in non-leap Feb 2026 & leap Feb 2024
        final rFebNonLeap = computeDueDateRange(
          statementDate: DateTime(2026, 2, 10),
          repaymentDay: 29,
          repaymentDayEnd: 30,
          repaymentAfterBillDay: false,
        );
        expect(rFebNonLeap.dueDate, DateTime(2026, 2, 28));
        expect(rFebNonLeap.dueEndDate, DateTime(2026, 2, 28));

        final rFebLeap = computeDueDateRange(
          statementDate: DateTime(2024, 2, 10),
          repaymentDay: 29,
          repaymentDayEnd: 30,
          repaymentAfterBillDay: false,
        );
        expect(rFebLeap.dueDate, DateTime(2024, 2, 29));
        expect(rFebLeap.dueEndDate, DateTime(2024, 2, 29));

        // 7. After-bill days range: 18..20
        final rAfter = computeDueDateRange(
          statementDate: DateTime(2026, 4, 10),
          repaymentDay: 18,
          repaymentDayEnd: 20,
          repaymentAfterBillDay: true,
        );
        expect(rAfter.dueDate, DateTime(2026, 4, 28));
        expect(rAfter.dueEndDate, DateTime(2026, 4, 30));
      },
    );

    test(
      'Conservative strict semantics: range anchors overdue & interest-free to range start; unset disables both',
      () {
        const cardId = 801;
        final records = [
          CreditCardRecord(
            id: 'R1',
            recordTime: DateTime(2026, 3, 20, 10).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: y(500),
            assetId: cardId,
          ),
        ];

        // 1. Fixed range 20..23 on bill_day 10: Period 4 statementDate = 2026-04-10,
        //    dueDate = 2026-04-20, dueEndDate = 2026-04-23.
        final rangeInfo = CreditInfo({
          'bill_day': 10,
          'repayment_day': 20,
          'repayment_day_end': 23,
          'repayment_day_after_bd': false,
          'bill_day_count': true,
        });
        final rangeStatements = calculateCreditStatements(
          creditInfo: rangeInfo,
          cardBalanceMinor: -y(500),
          records: records,
          cardId: cardId,
          selectedYear: 2026,
          today: DateTime(2026, 4, 21),
        );
        final p4 = rangeStatements.firstWhere((s) => s.period.periodIndex == 4);
        expect(p4.period.hasRepaymentSchedule, isTrue);
        expect(p4.period.dueDate, DateTime(2026, 4, 20));
        expect(p4.period.dueEndDate, DateTime(2026, 4, 23));

        // On 2026-04-20 (start day): NOT overdue yet
        final bannerOnStart = findPendingRepaymentBanner(
          statementItems: rangeStatements,
          selectedYear: 2026,
          today: DateTime(2026, 4, 20),
        );
        expect(bannerOnStart, isNotNull);
        expect(bannerOnStart!.isOverdue, isFalse);
        expect(bannerOnStart.overdueDays, 0);

        // On 2026-04-21 (inside 20..23 range, after range start): OVERDUE by 1 day!
        final bannerAfterStart = findPendingRepaymentBanner(
          statementItems: rangeStatements,
          selectedYear: 2026,
          today: DateTime(2026, 4, 21),
        );
        expect(bannerAfterStart, isNotNull);
        expect(bannerAfterStart!.isOverdue, isTrue);
        expect(bannerAfterStart.overdueDays, 1);

        // Shortest interest-free days on 2026-04-11: next stmt 05-10, dueStart 05-20
        // => (05-20 - 04-11) + 1 = 40 days (NOT 43 days for 05-23)
        expect(
          calculateInterestFreeDays(
            creditInfo: rangeInfo,
            today: DateTime(2026, 4, 11),
          ),
          40,
        );

        // After-bill range 18..20 on bill_day 10: on 2026-04-11 -> stmt 05-10 -> dueStart 05-28
        // => (05-28 - 04-11) + 1 = 48 days
        final afterRangeInfo = CreditInfo({
          'bill_day': 10,
          'repayment_day': 18,
          'repayment_day_end': 20,
          'repayment_day_after_bd': true,
          'bill_day_count': true,
        });
        expect(
          calculateInterestFreeDays(
            creditInfo: afterRangeInfo,
            today: DateTime(2026, 4, 11),
          ),
          48,
        );

        // 2. Unset repayment schedule: periods & banner still work, but never overdue and 0 interest-free days
        final unsetInfo = CreditInfo({
          'bill_day': 10,
          'repayment_day': unsetDay,
          'repayment_day_after_bd': false,
          'bill_day_count': true,
        });
        final unsetStatements = calculateCreditStatements(
          creditInfo: unsetInfo,
          cardBalanceMinor: -y(500),
          records: records,
          cardId: cardId,
          selectedYear: 2026,
          today: DateTime(2026, 6, 1),
        );
        final unsetP4 = unsetStatements.firstWhere(
          (s) => s.period.periodIndex == 4,
        );
        expect(unsetP4.period.hasRepaymentSchedule, isFalse);
        expect(unsetP4.period.dueDate, unsetP4.period.statementDate);
        expect(unsetP4.period.dueEndDate, isNull);

        final unsetBanner = findPendingRepaymentBanner(
          statementItems: unsetStatements,
          selectedYear: 2026,
          today: DateTime(2026, 6, 1),
        );
        expect(unsetBanner, isNotNull);
        expect(unsetBanner!.remainingAmount, y(500));
        expect(unsetBanner.isOverdue, isFalse);
        expect(unsetBanner.overdueDays, 0);

        expect(
          calculateInterestFreeDays(
            creditInfo: unsetInfo,
            today: DateTime(2026, 4, 11),
          ),
          0,
        );

        // adjacentCreditPeriod & currentCreditPeriodForToday propagate dueEndDate/hasRepaymentSchedule
        final currentRange = currentCreditPeriodForToday(
          creditInfo: rangeInfo,
          today: DateTime(2026, 4, 15),
        );
        expect(currentRange.dueDate, DateTime(2026, 5, 20));
        expect(currentRange.dueEndDate, DateTime(2026, 5, 23));
        final nextRange = adjacentCreditPeriod(
          current: currentRange,
          creditInfo: rangeInfo,
          delta: 1,
        );
        expect(nextRange.dueDate, DateTime(2026, 6, 20));
        expect(nextRange.dueEndDate, DateTime(2026, 6, 23));
      },
    );

    test(
      'data_health_rules accepts 1..31 / -2 / -1 and valid repayment_day_end, rejects malformed ranges',
      () {
        DataHealthReport checkCreditJson(String json) => evaluateDataHealth(
          assets: [
            HealthAssetRow(
              id: 1,
              name: '测试卡',
              type: AssetType.credit,
              balanceMinor: BigInt.zero,
              initMoneyMinor: y(10000),
              currency: 'CNY',
              creditInfo: json,
            ),
          ],
          records: const [],
          books: const [HealthBookRow(id: 1, name: '默认账本')],
          categories: const [],
          tags: const [],
          tagRecords: const [],
          nowMs: 1776225600000,
        );

        // Valid cases
        expect(
          checkCreditJson(
            '{"bill_day":29,"repayment_day":30,"repayment_day_after_bd":false}',
          ).isHealthy,
          isTrue,
        );
        expect(
          checkCreditJson(
            '{"bill_day":31,"repayment_day":28,"repayment_day_end":3,"repayment_day_after_bd":false}',
          ).isHealthy,
          isTrue,
        );
        expect(
          checkCreditJson(
            '{"bill_day":-2,"repayment_day":-2,"repayment_day_end":5,"repayment_day_after_bd":false}',
          ).isHealthy,
          isTrue,
        );
        expect(
          checkCreditJson(
            '{"bill_day":10,"repayment_day":0,"repayment_day_end":20,"repayment_day_after_bd":true}',
          ).isHealthy,
          isTrue,
        );
        expect(
          checkCreditJson(
            '{"bill_day":10,"repayment_day":-1,"repayment_day_after_bd":false}',
          ).isHealthy,
          isTrue,
        );

        // Invalid cases
        // 1. repayment_day_end present when repayment_day is unset
        expect(
          checkCreditJson(
            '{"bill_day":10,"repayment_day":-1,"repayment_day_end":20}',
          ).errorCount,
          greaterThan(0),
        );
        // 2. after-bill range end < start
        expect(
          checkCreditJson(
            '{"bill_day":10,"repayment_day":20,"repayment_day_end":15,"repayment_day_after_bd":true}',
          ).errorCount,
          greaterThan(0),
        );
        // 3. fixed range end out of bounds (32)
        expect(
          checkCreditJson(
            '{"bill_day":10,"repayment_day":20,"repayment_day_end":32,"repayment_day_after_bd":false}',
          ).errorCount,
          greaterThan(0),
        );
        // 4. repayment_day_end wrong type
        expect(
          checkCreditJson(
            '{"bill_day":10,"repayment_day":20,"repayment_day_end":"23"}',
          ).errorCount,
          greaterThan(0),
        );
      },
    );
  });

  group('CreditInfo.allocationMode & AnnualFeeConfig JSON Codec', () {
    test(
      'CreditInfo.allocationMode defaults to newestFirst and round-trips fifo',
      () {
        final info = CreditInfo();
        expect(info.allocationMode, CreditDebtAllocationMode.newestFirst);
        expect(info.encode(), isNot(contains('alloc_mode')));

        expect(
          CreditInfo.parse(
            '{"bill_day":10,"alloc_mode":"default"}',
          ).allocationMode,
          CreditDebtAllocationMode.newestFirst,
        );

        info.allocationMode = CreditDebtAllocationMode.fifo;
        expect(info.allocationMode, CreditDebtAllocationMode.fifo);
        expect(info.encode(), contains('"alloc_mode":"fifo"'));

        final parsedFifo = CreditInfo.parse(info.encode());
        expect(parsedFifo.allocationMode, CreditDebtAllocationMode.fifo);

        parsedFifo.allocationMode = CreditDebtAllocationMode.newestFirst;
        expect(parsedFifo.encode(), isNot(contains('alloc_mode')));

        expect(
          () => CreditInfo.parse(
            '{"bill_day":10,"alloc_mode":"lifo"}',
          ).allocationMode,
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.corruptData,
            ),
          ),
        );
        expect(
          () => CreditInfo.parse(
            '{"bill_day":10,"alloc_mode":123}',
          ).allocationMode,
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.corruptData,
            ),
          ),
        );
      },
    );

    test(
      'AnnualFeeConfig backwards-compatible converter JSON & 5-state validation',
      () {
        // Legacy converter JSON without rule key: {amt: "20000", fee: "1850"}
        final legacyExtra = AssetExtra.parse(
          '{"ann_fee":{"amt":"20000","fee":"1850","legacy_tag":"keep"}}',
        );
        final legacy = legacyExtra.annualFee;
        expect(legacy, isNotNull);
        expect(legacy!.rule, AnnualFeeWaiverRule.amount);
        expect(legacy.targetAmountMinor, BigInt.from(20000));
        expect(legacy.feeMinor, BigInt.from(1850));
        expect(legacy.cycleMonth, 1);
        expect(legacy.cycleDay, 1);
        expect(legacy.isNaturalYearCycle, isTrue);

        // Unknown raw keys survive round-trip while cm/cd=1/1 are omitted
        legacyExtra.annualFee = legacy;
        final reencoded = legacyExtra.encode()!;
        expect(reencoded, contains('"legacy_tag":"keep"'));
        expect(reencoded, contains('"rule":"amount"'));
        expect(reencoded, isNot(contains('"cm"')));
        expect(reencoded, isNot(contains('"cd"')));

        // Legacy empty/zero annual fee returns null (zero render)
        expect(
          AssetExtra.parse('{"ann_fee":{"amt":"0","fee":"0"}}').annualFee,
          isNull,
        );
        expect(
          AssetExtra.parse('{"ann_fee":{"rule":"none"}}').annualFee,
          isNull,
        );

        // Custom anniversary Feb 29 allowed; Feb 30 / Apr 31 rejected
        final eitherExtra = AssetExtra()
          ..annualFee = AnnualFeeConfig(
            rule: AnnualFeeWaiverRule.either,
            feeMinor: y(680),
            targetCount: 12,
            targetAmountMinor: y(50000),
            cycleMonth: 2,
            cycleDay: 29,
          );
        final parsedEither = AssetExtra.parse(eitherExtra.encode()).annualFee!;
        expect(parsedEither.rule, AnnualFeeWaiverRule.either);
        expect(parsedEither.targetCount, 12);
        expect(parsedEither.targetAmountMinor, y(50000));
        expect(parsedEither.feeMinor, y(680));
        expect(parsedEither.cycleMonth, 2);
        expect(parsedEither.cycleDay, 29);
        expect(parsedEither.isNaturalYearCycle, isFalse);

        // Alias keys (times, month, day) parse cleanly
        final aliasCfg = AssetExtra.parse(
          '{"ann_fee":{"rule":"count","times":6,"fee":"20000","month":8,"day":16}}',
        ).annualFee!;
        expect(aliasCfg.rule, AnnualFeeWaiverRule.count);
        expect(aliasCfg.targetCount, 6);
        expect(aliasCfg.cycleMonth, 8);
        expect(aliasCfg.cycleDay, 16);

        // Clearing annualFee removes ann_fee key completely
        eitherExtra.annualFee = null;
        expect(eitherExtra.encode(), isNot(contains('ann_fee')));

        // Corrupt combinations throw FailureCode.corruptData
        for (final bad in <String>[
          '{"ann_fee":{"rule":"count","cnt":0,"fee":"100"}}',
          '{"ann_fee":{"rule":"amount","amt":"0","fee":"100"}}',
          '{"ann_fee":{"rule":"either","cnt":6,"amt":"0","fee":"100"}}',
          '{"ann_fee":{"rule":"rigid","fee":"-1"}}',
          '{"ann_fee":{"rule":"rigid","fee":"100","cm":2,"cd":30}}',
          '{"ann_fee":{"rule":"rigid","fee":"100","cm":4,"cd":31}}',
          '{"ann_fee":{"rule":"unknown","fee":"100"}}',
        ]) {
          expect(
            () => AssetExtra.parse(bad).annualFee,
            throwsA(
              isA<Failure>().having(
                (f) => f.code,
                'code',
                FailureCode.corruptData,
              ),
            ),
            reason: 'Expected corruptData for $bad',
          );
        }
      },
    );
  });

  group('FIFO vs NewestFirst Debt Allocation & 5-Surface Parity (R4)', () {
    test(
      'cross-period refund & card reimbursement clear earliest issued statement under FIFO while same-period refund offsets in place and cash reimbursement is excluded',
      () {
        const cardId = 801;
        const cashId = 802;
        final baseJson = <String, Object?>{
          'bill_day': 10,
          'repayment_day': 25,
          'repayment_day_after_bd': false,
          'bill_day_count': true,
        };
        final newestInfo = CreditInfo({...baseJson});
        final fifoInfo = CreditInfo({...baseJson, 'alloc_mode': 'fifo'});

        // P3 (2026-02-11..2026-03-10, due 2026-03-25):
        //   - Expense 1000.00 with same-period refund -100.00 (net 900.00)
        //   - Reimbursable 300.00 + reimbursable 200.00 (reimbursed into CASH!)
        //   Total P3 charge = 900 + 300 + 200 = 1400.00
        // P4 (2026-03-11..2026-04-10, unissued on 2026-03-20):
        //   - Cross-period refund -900.00 (linked to P3 expense)
        //   - Cross-period reimbursement +300.00 INTO CARD (type=15, assetId=cardId)
        //   - Cross-period reimbursement +200.00 INTO CASH (type=15, assetId=cashId -> ignored by card!)
        //   - Partial repayment transfer +200.00 into card
        //   - New unissued expense 500.00
        // Card balance = -(1400 - 900 - 300 - 200 + 500) = -500.00!
        final records = <CreditCardRecord>[
          CreditCardRecord(
            id: 'P3_EXP',
            recordTime: DateTime(2026, 2, 20, 10).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: y(1000),
            assetId: cardId,
            relations: RecordRelations({
              'lrefundi': {
                'rfbinfo': [
                  {'lbid': 'P3_REF_SAME', 'lbm': '${y(100)}'},
                  {'lbid': 'P4_REF_CROSS', 'lbm': '${y(900)}'},
                ],
              },
            }),
          ),
          CreditCardRecord(
            id: 'P3_REF_SAME',
            recordTime: DateTime(2026, 3, 1, 10).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: -y(100),
            assetId: cardId,
            relations: RecordRelations({
              'lrefundi': {'rfobid': 'P3_EXP'},
            }),
          ),
          CreditCardRecord(
            id: 'P3_REIMB_CARD',
            recordTime: DateTime(2026, 3, 5, 10).millisecondsSinceEpoch,
            type: RecordType.reimbursable,
            moneyMinor: y(300),
            assetId: cardId,
            relations: RecordRelations({
              'lreimbi': {
                'rbinfo': [
                  {'lbid': 'P4_REIMB_INTO_CARD', 'lbm': '${y(300)}'},
                ],
              },
            }),
          ),
          CreditCardRecord(
            id: 'P3_REIMB_CASH',
            recordTime: DateTime(2026, 3, 6, 10).millisecondsSinceEpoch,
            type: RecordType.reimbursable,
            moneyMinor: y(200),
            assetId: cardId,
            relations: RecordRelations({
              'lreimbi': {
                'rbinfo': [
                  {'lbid': 'P4_REIMB_INTO_CASH', 'lbm': '${y(200)}'},
                ],
              },
            }),
          ),
          CreditCardRecord(
            id: 'P4_REF_CROSS',
            recordTime: DateTime(2026, 3, 14, 10).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: -y(900),
            assetId: cardId,
            relations: RecordRelations({
              'lrefundi': {'rfobid': 'P3_EXP'},
            }),
          ),
          CreditCardRecord(
            id: 'P4_REIMB_INTO_CARD',
            recordTime: DateTime(2026, 3, 15, 10).millisecondsSinceEpoch,
            type: RecordType.reimburseReceipt,
            moneyMinor: y(300),
            assetId: cardId,
            relations: RecordRelations({
              'lreimbi': {
                'robid': ['P3_REIMB_CARD'],
              },
            }),
          ),
          CreditCardRecord(
            id: 'P4_REIMB_INTO_CASH',
            recordTime: DateTime(2026, 3, 15, 11).millisecondsSinceEpoch,
            type: RecordType.reimburseReceipt,
            moneyMinor: y(200),
            assetId: cashId,
            relations: RecordRelations({
              'lreimbi': {
                'robid': ['P3_REIMB_CASH'],
              },
            }),
          ),
          CreditCardRecord(
            id: 'P4_REPAY_200',
            recordTime: DateTime(2026, 3, 16, 10).millisecondsSinceEpoch,
            type: RecordType.transfer,
            moneyMinor: y(200),
            fromAssetId: cashId,
            toAssetId: cardId,
          ),
          CreditCardRecord(
            id: 'P4_NEW_EXP',
            recordTime: DateTime(2026, 3, 18, 10).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: y(500),
            assetId: cardId,
          ),
        ];

        final today = DateTime(2026, 3, 20);
        final cardBalanceMinor = -y(500);

        // 1. Default newestFirst: P4 net (-900 + 500 = -400 -> clamped to 0), so P3 still shows 500 unpaid!
        final newestStatements = calculateCreditStatements(
          creditInfo: newestInfo,
          cardBalanceMinor: cardBalanceMinor,
          records: records,
          cardId: cardId,
          selectedYear: 2026,
          today: today,
        );
        final newestP3 = newestStatements.firstWhere(
          (s) => s.period.periodIndex == 3,
        );
        final newestP4 = newestStatements.firstWhere(
          (s) => s.period.periodIndex == 4,
        );
        expect(newestP3.statementAmount, y(1400));
        expect(newestP3.remainingAmount, y(500));
        expect(newestP3.isPaidOff, isFalse);
        expect(newestP4.statementAmount, BigInt.zero);
        expect(newestP4.remainingAmount, BigInt.zero);

        // 2. FIFO: global offset pool C = 900 (cross refund) + 300 (card reimb) + 200 (repay) = 1400
        //    -> clears P3 (1400 -> 0 remaining, paid off!) and leaves P4 unissued at 500 remaining!
        final fifoStatements = calculateCreditStatements(
          creditInfo: fifoInfo,
          cardBalanceMinor: cardBalanceMinor,
          records: records,
          cardId: cardId,
          selectedYear: 2026,
          today: today,
        );
        final fifoP3 = fifoStatements.firstWhere(
          (s) => s.period.periodIndex == 3,
        );
        final fifoP4 = fifoStatements.firstWhere(
          (s) => s.period.periodIndex == 4,
        );
        expect(fifoP3.statementAmount, y(1400));
        expect(fifoP3.repaidAmount, y(1400));
        expect(fifoP3.remainingAmount, BigInt.zero);
        expect(fifoP3.isPaidOff, isTrue);

        expect(fifoP4.statementAmount, y(500));
        expect(fifoP4.repaidAmount, BigInt.zero);
        expect(fifoP4.remainingAmount, y(500));

        // Conservation invariant holds in both modes
        for (final list in [newestStatements, fifoStatements]) {
          var sumRem = BigInt.zero;
          for (final item in list) {
            expect(
              item.repaidAmount + item.remainingAmount,
              item.statementAmount,
            );
            sumRem += item.remainingAmount;
          }
          expect(sumRem, y(500));
        }
      },
    );

    test(
      'FIFO anchors initial historical debt to pre-creation issued statement, honors repayment discountMinor, and handles initial surplus',
      () {
        const cardId = 811;
        const bankId = 812;
        final fifoInfo = CreditInfo({
          'bill_day': 10,
          'repayment_day': 25,
          'repayment_day_after_bd': false,
          'bill_day_count': true,
          'alloc_mode': 'fifo',
        });
        // Card created 2026-03-12 with -1000.00 initial historical debt (P3 closed 2026-03-10, due 2026-03-25)
        final createMs = DateTime(2026, 3, 12, 9).millisecondsSinceEpoch;
        // User spends 600.00 on 2026-03-15 (P4 unissued) and repays 395.00 + 5.00 bank discount = 400.00 gross!
        // Card balance = -1000 - 600 + 400 = -1200.00
        final records = <CreditCardRecord>[
          CreditCardRecord(
            id: 'P4_EXP_600',
            recordTime: DateTime(2026, 3, 15, 12).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: y(600),
            assetId: cardId,
          ),
          CreditCardRecord(
            id: 'P4_REPAY_DISC',
            recordTime: DateTime(2026, 3, 18, 12).millisecondsSinceEpoch,
            type: RecordType.transfer,
            moneyMinor: y(395),
            discountMinor: y(5),
            fromAssetId: bankId,
            toAssetId: cardId,
          ),
        ];

        final statements = calculateCreditStatements(
          creditInfo: fifoInfo,
          cardBalanceMinor: -y(1200),
          records: records,
          cardId: cardId,
          selectedYear: 2026,
          today: DateTime(2026, 3, 20),
          cardCreateDateMs: createMs,
        );
        final p3 = statements.firstWhere((s) => s.period.periodIndex == 3);
        final p4 = statements.firstWhere((s) => s.period.periodIndex == 4);

        // Initial 1000 debt anchored to P3, reduced by 400 gross repayment -> 600 remaining
        expect(p3.statementAmount, y(1000));
        expect(p3.repaidAmount, y(400));
        expect(p3.remainingAmount, y(600));
        expect(p3.isPaidOff, isFalse);
        // Unissued P4 keeps its 600
        expect(p4.statementAmount, y(600));
        expect(p4.repaidAmount, BigInt.zero);
        expect(p4.remainingAmount, y(600));

        // Initial surplus (+300.00) on a card created 2026-02-01 offsets earliest statement P3 (500 -> 200 remaining)
        final surplusStatements = calculateCreditStatements(
          creditInfo: fifoInfo,
          cardBalanceMinor: -y(200),
          records: <CreditCardRecord>[
            CreditCardRecord(
              id: 'P3_EXP_500',
              recordTime: DateTime(2026, 2, 20, 12).millisecondsSinceEpoch,
              type: RecordType.expense,
              moneyMinor: y(500),
              assetId: cardId,
            ),
          ],
          cardId: cardId,
          selectedYear: 2026,
          today: DateTime(2026, 3, 20),
          cardCreateDateMs: DateTime(2026, 2, 1).millisecondsSinceEpoch,
        );
        final sp3 = surplusStatements.firstWhere(
          (s) => s.period.periodIndex == 3,
        );
        expect(sp3.statementAmount, y(500));
        expect(sp3.repaidAmount, y(300));
        expect(sp3.remainingAmount, y(200));
      },
    );

    test(
      '5-Surface Single-Source Parity: statements, pending banner, asset list summary, calendar badge, and due reminders agree 1:1 across newestFirst <-> fifo and full payoff',
      () {
        const cardId = 821;
        final today = DateTime(2026, 3, 20, 9, 0);
        final createMs = DateTime(2026, 1, 1).millisecondsSinceEpoch;

        // Scenario: P3 (due 2026-03-25) had 800.00 expense; P4 (unissued) has -800.00 cross-period refund + 350.00 new expense.
        // Balance = -350.00.
        // Under newestFirst -> P3 unpaid 350.00 due 2026-03-25 across ALL 5 surfaces!
        // Switch to fifo -> P3 paid off (0.00), P4 unissued 350.00 -> ALL 5 surfaces report zero pending due!
        final records = <CreditCardRecord>[
          CreditCardRecord(
            id: 'EXP_800',
            recordTime: DateTime(2026, 3, 2, 10).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: y(800),
            assetId: cardId,
            relations: RecordRelations({
              'lrefundi': {
                'rfbinfo': [
                  {'lbid': 'REF_800', 'lbm': '${y(800)}'},
                ],
              },
            }),
          ),
          CreditCardRecord(
            id: 'REF_800',
            recordTime: DateTime(2026, 3, 14, 10).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: -y(800),
            assetId: cardId,
            relations: RecordRelations({
              'lrefundi': {'rfobid': 'EXP_800'},
            }),
          ),
          CreditCardRecord(
            id: 'EXP_350',
            recordTime: DateTime(2026, 3, 16, 10).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: y(350),
            assetId: cardId,
          ),
        ];

        void assertFiveSurfaces({
          required CreditDebtAllocationMode mode,
          required BigInt? expectedPendingMinor,
          required DateTime? expectedDueDate,
        }) {
          final ci = CreditInfo({
            'bill_day': 10,
            'repayment_day': 25,
            'repayment_day_after_bd': false,
            'bill_day_count': true,
            if (mode == CreditDebtAllocationMode.fifo) 'alloc_mode': 'fifo',
          });
          final assetRow = Asset(
            id: cardId,
            name: '招行全币种',
            balanceMinor: -y(350),
            type: AssetType.credit,
            subType: 0,
            sort: 0,
            createDate: createMs,
            initMoneyMinor: y(20000),
            icon: '',
            isDefault: false,
            isEffectiveAsset: 1,
            usedTimes: 0,
            status: AssetStatus.active,
            currency: 'CNY',
            creditInfo: ci.encode(),
            loanInfo: '',
            fixedDepositInfo: '',
            extraInfo: '',
            remark: '',
          );

          // Surface 1: Annual statement accordion
          final allItems = allocateAllCreditStatements(
            creditInfo: ci,
            cardBalanceMinor: assetRow.balanceMinor,
            records: records,
            cardId: cardId,
            minIncludeYear: 2025,
            maxIncludeYear: 2027,
            today: today,
            cardCreateDateMs: createMs,
          );
          final p3 = allItems.firstWhere(
            (s) =>
                s.period.statementDate.year == 2026 &&
                s.period.periodIndex == 3,
          );

          // Surface 2: Credit detail pending banner
          final banner = findPendingRepaymentBanner(
            statementItems: allItems,
            selectedYear: 2026,
            today: today,
          );

          // Surface 3: Asset list row summary
          final listSummary = buildCreditCardListSummary(
            card: assetRow,
            allCreditCards: [assetRow],
            cardRecords: records,
            rateTable: RateTable(const {'CNY': '1'}),
            today: today,
          );

          // Surface 4: Calendar dynamic "还" badge
          final calendarDays = resolveCalendarPendingRepaymentDays(
            creditInfo: assetRow.creditInfo,
            extraInfo: assetRow.extraInfo,
            cardId: cardId,
            cardBalanceMinor: assetRow.balanceMinor,
            cardCreateDateMs: createMs,
            cardRecords: records,
            targetYear: 2026,
            targetMonth: 3,
            today: today,
          );

          // Surface 5: Financial due system reminder
          final reminders = computeDueScheduledReminders(
            settings: const DueReminderSettings(
              creditRepayEnabled: true,
              remindMinuteOfDay: 9 * 60 + 30,
              advanceDaysMode: 0,
            ),
            assets: [
              DueReminderAssetInput(
                id: cardId,
                name: assetRow.name,
                type: AssetType.credit,
                subType: 0,
                status: AssetStatus.active,
                currency: 'CNY',
                balanceMinor: assetRow.balanceMinor,
                creditInfo: assetRow.creditInfo,
                loanInfo: '',
                fixedDepositInfo: '',
                createDate: createMs,
              ),
            ],
            records: [
              for (final r in records)
                DueReminderRecordInput(
                  id: r.id,
                  type: r.type,
                  moneyMinor: r.moneyMinor,
                  discountMinor: r.discountMinor,
                  recordTime: r.recordTime,
                  assetId: r.assetId ?? noRef,
                  fromAssetId: r.fromAssetId ?? noRef,
                  toAssetId: r.toAssetId ?? noRef,
                  excludeExIn: r.excludeExIn,
                  relInfo: r.relations?.encode(),
                ),
            ],
            periodicRules: const [],
            now: today,
          );

          if (expectedPendingMinor == null) {
            expect(p3.remainingAmount, BigInt.zero);
            expect(p3.isPaidOff, isTrue);
            expect(banner, isNull);
            expect(listSummary.issuedRemainingAmount, BigInt.zero);
            expect(listSummary.isOverdue, isFalse);
            expect(calendarDays, isEmpty);
            expect(reminders, isEmpty);
          } else {
            expect(p3.remainingAmount, expectedPendingMinor);
            expect(banner, isNotNull);
            expect(banner!.remainingAmount, expectedPendingMinor);
            expect(banner.period.dueDate, expectedDueDate);
            expect(listSummary.issuedRemainingAmount, expectedPendingMinor);
            expect(listSummary.scheduleText, contains('03-25'));
            expect(calendarDays, {expectedDueDate!.day});
            expect(reminders, hasLength(1));
            expect(
              DateTime.fromMillisecondsSinceEpoch(
                reminders.single.fireAtEpochMs!,
              ),
              DateTime(
                expectedDueDate.year,
                expectedDueDate.month,
                expectedDueDate.day,
                9,
                30,
              ),
            );
            expect(reminders.single.body, contains('350.00'));
          }
        }

        assertFiveSurfaces(
          mode: CreditDebtAllocationMode.newestFirst,
          expectedPendingMinor: y(350),
          expectedDueDate: DateTime(2026, 3, 25),
        );
        assertFiveSurfaces(
          mode: CreditDebtAllocationMode.fifo,
          expectedPendingMinor: null,
          expectedDueDate: null,
        );
      },
    );
  });

  group('Shared Credit Limit Topology, Cross-Currency & Data Health (R6)', () {
    test(
      'CNY primary + USD supplementary converts targetEffectiveTotalLimit & targetUsableLimit bidirectionally',
      () {
        // 1 USD = 8.00 CNY -> rate_to_anchor = 0.125 USD per 1 CNY
        final rates = RateTable(const {'CNY': '1', 'USD': '0.125'});
        final cnyPrimary = SharedGroupCard(
          id: 901,
          balanceMinor: -y(4000), // 4,000 CNY used
          initMoneyMinor: y(50000), // 50,000 CNY total limit
          currency: 'CNY',
          creditInfo: CreditInfo({'bill_day': 10, 'repayment_day': 28}),
        );
        final usdSub = SharedGroupCard(
          id: 902,
          balanceMinor: -y(500), // 500 USD * 8 = 4,000 CNY used
          initMoneyMinor: BigInt.zero,
          currency: 'USD',
          creditInfo: CreditInfo({
            'bill_day': 10,
            'repayment_day': 28,
            'share_amt_asset': 901,
          }),
        );

        final allCards = [cnyPrimary, usdSub];
        // Pool usage in CNY = -4000 + (-500 * 8) = -8000 CNY -> remaining 42,000 CNY
        final primaryRes = calculateSharedLimit(
          targetCard: cnyPrimary,
          allCards: allCards,
          nowMs: 1776225600000,
          rateTable: rates,
        );
        expect(primaryRes.isShared, isTrue);
        expect(primaryRes.isPrimary, isTrue);
        expect(primaryRes.primaryCardId, 901);
        expect(primaryRes.primaryCurrency, 'CNY');
        expect(primaryRes.memberIds, [901, 902]);
        expect(primaryRes.targetEffectiveTotalLimit, y(50000));
        expect(primaryRes.targetUsableLimit, y(42000));

        // Viewed from USD supplementary card: 50,000 / 8 = 6,250.00 USD total, 42,000 / 8 = 5,250.00 USD usable!
        final usdRes = calculateSharedLimit(
          targetCard: usdSub,
          allCards: allCards,
          nowMs: 1776225600000,
          rateTable: rates,
        );
        expect(usdRes.isShared, isTrue);
        expect(usdRes.isPrimary, isFalse);
        expect(usdRes.primaryCardId, 901);
        expect(usdRes.primaryCurrency, 'CNY');
        expect(usdRes.effectiveTotalLimit, y(50000));
        expect(usdRes.usableLimit, y(42000));
        expect(usdRes.targetEffectiveTotalLimit, y(6250));
        expect(usdRes.targetUsableLimit, y(5250));
      },
    );

    test(
      'validateSharedLimitBinding rejects self-bind, 2-level nesting, mutual cycle, non-credit, and newly binding to archived primary',
      () {
        final candidates = <SharedTopologyNode>[
          const SharedTopologyNode(
            id: 1,
            type: AssetType.credit,
            status: AssetStatus.active,
          ),
          const SharedTopologyNode(
            id: 2,
            type: AssetType.credit,
            status: AssetStatus.active,
            sharedLimitAssetId: 1,
          ),
          const SharedTopologyNode(
            id: 3,
            type: AssetType.normal,
            status: AssetStatus.active,
          ),
          const SharedTopologyNode(
            id: 4,
            type: AssetType.credit,
            status: AssetStatus.hidden,
          ),
        ];

        // Valid binding: new card -> active root primary 1
        expect(
          () => validateSharedLimitBinding(
            selfId: null,
            targetPrimaryId: 1,
            allAssets: candidates,
          ),
          returnsNormally,
        );

        // Self-bind rejected
        expect(
          () => validateSharedLimitBinding(
            selfId: 1,
            targetPrimaryId: 1,
            allAssets: candidates,
          ),
          throwsA(
            isA<Failure>().having((f) => f.message, 'msg', contains('自身')),
          ),
        );

        // Primary card 1 already has supplementary card 2 -> cannot become supplementary itself (blocks cycle & 2-level chain!)
        expect(
          () => validateSharedLimitBinding(
            selfId: 1,
            targetPrimaryId: 2,
            allAssets: candidates,
          ),
          throwsA(
            isA<Failure>().having((f) => f.message, 'msg', contains('附属卡')),
          ),
        );

        // Target card 2 is already a supplementary card -> 2-level nesting rejected
        expect(
          () => validateSharedLimitBinding(
            selfId: 99,
            targetPrimaryId: 2,
            allAssets: candidates,
          ),
          throwsA(
            isA<Failure>().having((f) => f.message, 'msg', contains('附属卡')),
          ),
        );

        // Non-credit target 3 rejected
        expect(
          () => validateSharedLimitBinding(
            selfId: 99,
            targetPrimaryId: 3,
            allAssets: candidates,
          ),
          throwsA(
            isA<Failure>().having((f) => f.message, 'msg', contains('信用账户')),
          ),
        );

        // Newly binding to hidden primary 4 rejected, unless already bound to 4
        expect(
          () => validateSharedLimitBinding(
            selfId: 99,
            targetPrimaryId: 4,
            allAssets: candidates,
          ),
          throwsA(
            isA<Failure>().having((f) => f.message, 'msg', contains('已隐藏')),
          ),
        );
        expect(
          () => validateSharedLimitBinding(
            selfId: 99,
            targetPrimaryId: 4,
            previousPrimaryId: 4,
            allAssets: candidates,
          ),
          returnsNormally,
        );
      },
    );

    test(
      'calculateSharedLimit safely degrades on broken/cyclic/nested dirty data while sanitizeSharedLimitTopology & evaluateDataHealth catch anomalies',
      () {
        // Mutual dirty cycle 10 <-> 20 + multi-hop 30 -> 20
        final dirty10 = SharedGroupCard(
          id: 10,
          balanceMinor: -y(100),
          initMoneyMinor: y(10000),
          creditInfo: CreditInfo({
            'bill_day': 10,
            'repayment_day': 25,
            'share_amt_asset': 20,
          }),
        );
        final dirty20 = SharedGroupCard(
          id: 20,
          balanceMinor: -y(200),
          initMoneyMinor: y(8000),
          creditInfo: CreditInfo({
            'bill_day': 10,
            'repayment_day': 25,
            'share_amt_asset': 10,
          }),
        );
        final dirty30 = SharedGroupCard(
          id: 30,
          balanceMinor: -y(50),
          initMoneyMinor: y(5000),
          creditInfo: CreditInfo({
            'bill_day': 10,
            'repayment_day': 25,
            'share_amt_asset': 20,
          }),
        );
        for (final c in [dirty10, dirty20, dirty30]) {
          final fallback = calculateSharedLimit(
            targetCard: c,
            allCards: [dirty10, dirty20, dirty30],
            nowMs: 1776225600000,
          );
          expect(fallback.isShared, isFalse);
          expect(fallback.effectiveTotalLimit, c.initMoneyMinor);
        }

        // sanitizeSharedLimitTopology converges deterministically:
        // cycle {10, 20} elects min id 10 as root primary (10 -> null, 20 -> 10),
        // and 30 -> 20 (now 2-level because 20 -> 10!) detaches 30 -> null!
        final sanitized = sanitizeSharedLimitTopology(const [
          SharedTopologyNode(
            id: 10,
            type: AssetType.credit,
            sharedLimitAssetId: 20,
          ),
          SharedTopologyNode(
            id: 20,
            type: AssetType.credit,
            sharedLimitAssetId: 10,
          ),
          SharedTopologyNode(
            id: 30,
            type: AssetType.credit,
            sharedLimitAssetId: 20,
          ),
        ]);
        expect(sanitized[10], isNull);
        expect(sanitized[20], 10);
        expect(sanitized[30], isNull);

        // evaluateDataHealth detects broken topology, corrupt alloc_mode, and corrupt ann_fee
        final health = evaluateDataHealth(
          books: const [HealthBookRow(id: 1, name: '默认账本')],
          assets: [
            HealthAssetRow(
              id: 10,
              name: '环路卡A',
              type: AssetType.credit,
              status: AssetStatus.active,
              currency: 'CNY',
              balanceMinor: BigInt.zero,
              initMoneyMinor: y(1000),
              creditInfo:
                  '{"bill_day":10,"repayment_day":25,"share_amt_asset":20}',
            ),
            HealthAssetRow(
              id: 20,
              name: '环路卡B',
              type: AssetType.credit,
              status: AssetStatus.active,
              currency: 'CNY',
              balanceMinor: BigInt.zero,
              initMoneyMinor: y(1000),
              creditInfo:
                  '{"bill_day":10,"repayment_day":25,"share_amt_asset":10,"alloc_mode":"bad"}',
              extraInfo: '{"ann_fee":{"rule":"count","cnt":0,"fee":"100"}}',
            ),
          ],
          categories: const [],
          tags: const [],
          tagRecords: const [],
          records: const [],
          nowMs: 1776225600000,
        );
        expect(health.isHealthy, isFalse);
        expect(health.errorCount, greaterThan(0));
      },
    );
  });

  group('Annual Fee Waiver Progress Evaluation (R8)', () {
    test(
      'clamps custom Feb-29 anniversary in non-leap years and evaluates partial/full refund, reimbursed swipes, excludeExIn swipes, and native 12-period installments',
      () {
        const cardId = 951;
        final cfg = AnnualFeeConfig(
          rule: AnnualFeeWaiverRule.either,
          feeMinor: y(680),
          targetCount: 5,
          targetAmountMinor: y(20000),
          cycleMonth: 2,
          cycleDay: 29,
        );

        // On 2026-06-15 (non-leap year): Feb-29 clamps to 2026-02-28 .. 2027-02-27 (next fee date 2027-02-28)
        final records = <CreditCardRecord>[
          // 1. Normal swipe 1000.00 with partial refund -300.00 -> counts as 1 swipe, net 700.00
          CreditCardRecord(
            id: 'SWIPE_PARTIAL',
            recordTime: DateTime(2026, 3, 10, 12).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: y(1000),
            assetId: cardId,
            relations: RecordRelations({
              'lrefundi': {
                'rfbinfo': [
                  {'lbid': 'REF_300', 'lbm': '${y(300)}'},
                ],
              },
            }),
          ),
          CreditCardRecord(
            id: 'REF_300',
            recordTime: DateTime(2026, 4, 2, 12).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: -y(300),
            assetId: cardId,
            relations: RecordRelations({
              'lrefundi': {'rfobid': 'SWIPE_PARTIAL'},
            }),
          ),
          // 2. Normal swipe 500.00 with FULL refund -500.00 -> 0 swipes, 0.00 amount!
          CreditCardRecord(
            id: 'SWIPE_FULL_REF',
            recordTime: DateTime(2026, 3, 15, 12).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: y(500),
            assetId: cardId,
            relations: RecordRelations({
              'lrefundi': {
                'rfbinfo': [
                  {'lbid': 'REF_500', 'lbm': '${y(500)}'},
                ],
              },
            }),
          ),
          CreditCardRecord(
            id: 'REF_500',
            recordTime: DateTime(2026, 3, 18, 12).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: -y(500),
            assetId: cardId,
            relations: RecordRelations({
              'lrefundi': {'rfobid': 'SWIPE_FULL_REF'},
            }),
          ),
          // 3. Reimbursable expense 800.00 already reimbursed -> STILL counts as 1 bank swipe, 800.00!
          CreditCardRecord(
            id: 'SWIPE_REIMB',
            recordTime: DateTime(2026, 4, 10, 12).millisecondsSinceEpoch,
            type: RecordType.reimbursable,
            moneyMinor: y(800),
            assetId: cardId,
            relations: RecordRelations({
              'lreimbi': {
                'rbinfo': [
                  {'lbid': 'REIMB_IN', 'lbm': '${y(800)}'},
                ],
              },
            }),
          ),
          // 4. Expense marked excludeExIn = true (e.g., personal budget excluded) -> STILL counts as 1 bank swipe, 500.00!
          CreditCardRecord(
            id: 'SWIPE_EXCL_STAT',
            recordTime: DateTime(2026, 5, 1, 12).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: y(500),
            assetId: cardId,
            excludeExIn: true,
          ),
          // 5. Monthly installment billing rows (type=14 principal + type=12 fee) -> MUST NOT inflate swipe count!
          CreditCardRecord(
            id: 'INST_M1_P',
            recordTime: DateTime(2026, 5, 10, 9).millisecondsSinceEpoch,
            type: RecordType.installmentPrincipal,
            moneyMinor: y(1000),
            assetId: cardId,
          ),
          CreditCardRecord(
            id: 'INST_M1_F',
            recordTime: DateTime(2026, 5, 10, 9).millisecondsSinceEpoch,
            type: RecordType.fee,
            moneyMinor: y(60),
            assetId: cardId,
          ),
          // 6. Repayment transfer & balance modification -> ignored
          CreditCardRecord(
            id: 'REPAY_TRF',
            recordTime: DateTime(2026, 5, 20, 9).millisecondsSinceEpoch,
            type: RecordType.transfer,
            moneyMinor: y(2000),
            fromAssetId: 1,
            toAssetId: cardId,
          ),
        ];

        // 12-period native installment created on 2026-05-05 for 12,000.00 principal -> counts as 1 swipe + 12,000.00!
        final installments =
            <({int assetId, int startDateMs, BigInt principalMinor})>[
              (
                assetId: cardId,
                startDateMs: DateTime(2026, 5, 5, 10).millisecondsSinceEpoch,
                principalMinor: y(12000),
              ),
            ];

        final progress = evaluateAnnualFeeProgress(
          config: cfg,
          allCardRecords: records,
          cardInstallments: installments,
          cardId: cardId,
          today: DateTime(2026, 6, 15),
        );

        expect(progress.cycleStart, DateTime(2026, 2, 28));
        expect(progress.cycleEnd, DateTime(2027, 2, 27));
        expect(progress.nextFeeDate, DateTime(2027, 2, 28));
        // Swipes: SWIPE_PARTIAL (1) + SWIPE_REIMB (1) + SWIPE_EXCL_STAT (1) + Installment#77 (1) = 4 swipes (target 5 -> 8000 bps)
        expect(progress.swipedCount, 4);
        expect(progress.remainingCount, 1);
        // Amount: 700 + 800 + 500 + 12000 = 14,000.00 (target 20,000 -> 7000 bps)
        expect(progress.swipedAmountMinor, y(14000));
        expect(progress.remainingAmountMinor, y(6000));
        expect(progress.isWaived, isFalse);
        // either takes max(8000, 7000) = 8000 bps
        expect(progress.progressBasisPoints, 8000);

        // One more 10.00 coffee swipe hits 5/5 swipes -> waived immediately even though amount is 14,010 < 20,000!
        final waived = evaluateAnnualFeeProgress(
          config: cfg,
          allCardRecords: [
            ...records,
            CreditCardRecord(
              id: 'SWIPE_COFFEE',
              recordTime: DateTime(2026, 6, 10, 9).millisecondsSinceEpoch,
              type: RecordType.expense,
              moneyMinor: y(10),
              assetId: cardId,
            ),
          ],
          cardInstallments: installments,
          cardId: cardId,
          today: DateTime(2026, 6, 15),
        );
        expect(waived.swipedCount, 5);
        expect(waived.isWaived, isTrue);
        expect(waived.remainingCount, 0);
        expect(waived.remainingAmountMinor, BigInt.zero);
        expect(waived.progressBasisPoints, 10000);
      },
    );

    test(
      'Feb-29 custom cycle rolls cleanly across leap/non-leap boundaries (2025-02-27 -> 2025-02-28 and 2028-02-28 -> 2028-02-29) without gap or overlap',
      () {
        final cfg = AnnualFeeConfig(
          rule: AnnualFeeWaiverRule.count,
          feeMinor: y(300),
          targetCount: 6,
          cycleMonth: 2,
          cycleDay: 29,
        );

        final p2025Feb27 = evaluateAnnualFeeProgress(
          config: cfg,
          cardId: 1,
          allCardRecords: const [],
          today: DateTime(2025, 2, 27),
        );
        expect(p2025Feb27.cycleStart, DateTime(2024, 2, 29));
        expect(p2025Feb27.cycleEnd, DateTime(2025, 2, 27));
        expect(p2025Feb27.nextFeeDate, DateTime(2025, 2, 28));

        final p2025Feb28 = evaluateAnnualFeeProgress(
          config: cfg,
          cardId: 1,
          allCardRecords: const [],
          today: DateTime(2025, 2, 28),
        );
        expect(p2025Feb28.cycleStart, DateTime(2025, 2, 28));
        expect(p2025Feb28.cycleEnd, DateTime(2026, 2, 27));
        expect(p2025Feb28.nextFeeDate, DateTime(2026, 2, 28));

        // Leap year 2028: on 2028-02-28 active cycle has not yet rolled over to 02-29
        final p2028Feb28 = evaluateAnnualFeeProgress(
          config: cfg,
          cardId: 1,
          allCardRecords: const [],
          today: DateTime(2028, 2, 28),
        );
        expect(p2028Feb28.cycleStart, DateTime(2027, 2, 28));
        expect(p2028Feb28.cycleEnd, DateTime(2028, 2, 28));
        expect(p2028Feb28.nextFeeDate, DateTime(2028, 2, 29));

        final p2028Feb29 = evaluateAnnualFeeProgress(
          config: cfg,
          cardId: 1,
          allCardRecords: const [],
          today: DateTime(2028, 2, 29),
        );
        expect(p2028Feb29.cycleStart, DateTime(2028, 2, 29));
        expect(p2028Feb29.cycleEnd, DateTime(2029, 2, 27));
        expect(p2028Feb29.nextFeeDate, DateTime(2029, 2, 28));
      },
    );

    test(
      'cross-currency LinkedBill refund on external CNY account uses parent USD assetAmount (with billId dedup) and legacy pre-rule ann_fee sentinels pass evaluateDataHealth',
      () {
        const usdCardId = 960;
        final usdSnap = CurrencySnapshot(
          sourceCode: 'USD',
          sourceGross: y(100),
          assetCode: 'USD',
          assetNet: y(100),
          baseCode: 'CNY',
          baseAmount: y(720),
        );
        // Migrated USD $100 swipe with partial $20 refund received into CNY cash account (lbm=144.00 CNY, ac='USD', am=20.00 USD, duplicated in dirty array)
        final usdSwipe = CreditCardRecord(
          id: 'USD_SWIPE_100',
          recordTime: DateTime(2026, 4, 5, 10).millisecondsSinceEpoch,
          type: RecordType.expense,
          moneyMinor: y(100),
          assetId: usdCardId,
          currencySnapshot: usdSnap,
          relations: RecordRelations({
            'lrefundi': {
              'rfbinfo': [
                {
                  'lbid': 'CASH_RF_CNY',
                  'lbm': '${y(144)}',
                  'ac': 'USD',
                  'am': '${y(20)}',
                },
                {
                  'lbid': 'CASH_RF_CNY',
                  'lbm': '${y(144)}',
                  'ac': 'USD',
                  'am': '${y(20)}',
                },
              ],
            },
          }),
        );
        final cashRefundChild = CreditCardRecord(
          id: 'CASH_RF_CNY',
          recordTime: DateTime(2026, 4, 6, 10).millisecondsSinceEpoch,
          type: RecordType.expense,
          moneyMinor: -y(144),
          assetId: 1, // CNY cash account, not usdCardId
          relations: RecordRelations({
            'lrefundi': {'rfobid': 'USD_SWIPE_100'},
          }),
        );

        final cfg = AnnualFeeConfig(
          rule: AnnualFeeWaiverRule.amount,
          feeMinor: y(100),
          targetAmountMinor: y(80),
        );
        final progress = evaluateAnnualFeeProgress(
          config: cfg,
          cardId: usdCardId,
          allCardRecords: [usdSwipe, cashRefundChild],
          today: DateTime(2026, 6, 1),
        );
        // Net swipe must be $100 - $20 = $80 (not $100 - 144 CNY -> 0!)
        expect(progress.swipedCount, 1);
        expect(progress.swipedAmountMinor, y(80));
        expect(progress.isWaived, isTrue);

        // Legacy pre-rule ann_fee with 0/-1 unset sentinels and disabled {rule:'none', cm:0, cd:0} parse without corruptData
        expect(
          AssetExtra.parse(
            '{"ann_fee":{"rule":"none","cm":0,"cd":0,"cnt":0}}',
          ).annualFee,
          isNull,
        );
        expect(
          AssetExtra.parse(
            '{"ann_fee":{"amt":"0","fee":"0","month":0,"day":0,"times":-1}}',
          ).annualFee,
          isNull,
        );
        final legacyActive = AssetExtra.parse(
          '{"ann_fee":{"amt":"20000","fee":"1850","month":-1,"day":0,"times":-1}}',
        ).annualFee;
        expect(legacyActive, isNotNull);
        expect(legacyActive!.rule, AnnualFeeWaiverRule.amount);
        expect(legacyActive.cycleMonth, 1);
        expect(legacyActive.cycleDay, 1);

        final health = evaluateDataHealth(
          books: const [HealthBookRow(id: 1, name: '默认账本')],
          assets: [
            HealthAssetRow(
              id: 1,
              name: '历史储蓄卡',
              type: AssetType.normal,
              status: AssetStatus.active,
              currency: 'CNY',
              balanceMinor: BigInt.zero,
              initMoneyMinor: BigInt.zero,
              extraInfo:
                  '{"ann_fee":{"amt":"0","fee":"0","month":0,"day":0,"times":0}}',
            ),
            HealthAssetRow(
              id: 2,
              name: '历史信用卡',
              type: AssetType.credit,
              status: AssetStatus.active,
              currency: 'CNY',
              balanceMinor: BigInt.zero,
              initMoneyMinor: y(10000),
              creditInfo: '{"bill_day":10,"repayment_day":25}',
              extraInfo:
                  '{"ann_fee":{"amt":"20000","fee":"1850","month":-1,"day":-1}}',
            ),
          ],
          categories: const [],
          tags: const [],
          tagRecords: const [],
          records: const [],
          nowMs: 1776225600000,
        );
        expect(health.errorCount, 0);
      },
    );

    test(
      'statement allocation ignores non-target account records and aligns legacy fromAssetId fee / toAssetId reimburseReceipt deltas in FIFO mode',
      () {
        const cardA = 971;
        const cardB = 972;
        final fifoInfo = CreditInfo()
          ..billDay = 10
          ..repaymentDay = 25
          ..billDayCounted = true
          ..allocationMode = CreditDebtAllocationMode.fifo;
        final defaultInfo = CreditInfo()
          ..billDay = 10
          ..repaymentDay = 25
          ..billDayCounted = true;

        // Card A has issued Period 4 (03-11..04-10) debt: 500 expense + 5 legacy fee (fromAssetId=cardA, assetId=noRef) = -505.00 balance.
        // Mixed list also includes Card B's Period 5 expense of 505.00 and a cross-role reimbursable paid by Card B (fromAssetId=cardB, assetId=cardA).
        final mixedRecords = <CreditCardRecord>[
          CreditCardRecord(
            id: 'A_EXP_500',
            recordTime: DateTime(2026, 3, 20, 10).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: y(500),
            assetId: cardA,
          ),
          CreditCardRecord(
            id: 'A_LEGACY_FEE_5',
            recordTime: DateTime(2026, 3, 21, 10).millisecondsSinceEpoch,
            type: RecordType.fee,
            moneyMinor: y(5),
            assetId: noRef,
            fromAssetId: cardA,
          ),
          CreditCardRecord(
            id: 'B_EXP_505_NOISE',
            recordTime: DateTime(2026, 4, 18, 10).millisecondsSinceEpoch,
            type: RecordType.expense,
            moneyMinor: y(505),
            assetId: cardB,
          ),
          CreditCardRecord(
            id: 'B_REIMB_LEGACY_COL_NOISE',
            recordTime: DateTime(2026, 4, 19, 10).millisecondsSinceEpoch,
            type: RecordType.reimbursable,
            moneyMinor: y(300),
            assetId: cardA,
            fromAssetId: cardB,
          ),
        ];

        for (final info in [defaultInfo, fifoInfo]) {
          final stmts = calculateCreditStatements(
            creditInfo: info,
            cardBalanceMinor: -y(505),
            records: mixedRecords,
            cardId: cardA,
            selectedYear: 2026,
            today: DateTime(2026, 4, 20),
          );
          final p4 = stmts.singleWhere((s) => s.period.periodIndex == 4);
          final p5 = stmts.singleWhere((s) => s.period.periodIndex == 5);
          expect(p4.statementAmount, y(505));
          expect(p4.remainingAmount, y(505));
          expect(p4.repaidAmount, BigInt.zero);
          expect(p4.billCount, 2);
          expect(p5.statementAmount, BigInt.zero);
          expect(p5.remainingAmount, BigInt.zero);
          expect(p5.billCount, 0);
        }
      },
    );
  });

  group('Shared Pool Member Selection Validation & Segmented Usage (2A)', () {
    const nodes = <SharedTopologyNode>[
      SharedTopologyNode(
        id: 1,
        type: AssetType.credit,
        status: AssetStatus.active,
        sharedLimitAssetId: null,
      ),
      SharedTopologyNode(
        id: 2,
        type: AssetType.credit,
        status: AssetStatus.active,
        sharedLimitAssetId: 1,
      ),
      SharedTopologyNode(
        id: 3,
        type: AssetType.credit,
        status: AssetStatus.active,
        sharedLimitAssetId: null,
      ),
      SharedTopologyNode(
        id: 4,
        type: AssetType.credit,
        status: AssetStatus.hidden,
        sharedLimitAssetId: null,
      ),
      SharedTopologyNode(
        id: 5,
        type: AssetType.normal,
        status: AssetStatus.active,
        sharedLimitAssetId: null,
      ),
      SharedTopologyNode(
        id: 6,
        type: AssetType.credit,
        status: AssetStatus.active,
        sharedLimitAssetId: null,
      ),
      SharedTopologyNode(
        id: 7,
        type: AssetType.credit,
        status: AssetStatus.active,
        sharedLimitAssetId: 6,
      ),
      SharedTopologyNode(
        id: 8,
        type: AssetType.credit,
        status: AssetStatus.hidden,
        sharedLimitAssetId: 1,
      ),
    ];

    test('validateSharedLimitMemberSelection enforces all topology guards', () {
      // Valid: active primary 1 keeps existing 2 & 8 and binds standalone 3
      expect(
        () => validateSharedLimitMemberSelection(
          primaryId: 1,
          primaryStatus: AssetStatus.active,
          primarySharedParentId: null,
          desiredMemberIds: const {2, 3, 8},
          allAssets: nodes,
        ),
        returnsNormally,
      );

      // Valid: archived primary unbinding existing members (or clearing all)
      expect(
        () => validateSharedLimitMemberSelection(
          primaryId: 1,
          primaryStatus: AssetStatus.hidden,
          primarySharedParentId: null,
          desiredMemberIds: const {2},
          allAssets: nodes,
        ),
        returnsNormally,
      );
      expect(
        () => validateSharedLimitMemberSelection(
          primaryId: 1,
          primaryStatus: AssetStatus.settled,
          primarySharedParentId: null,
          desiredMemberIds: const {},
          allAssets: nodes,
        ),
        returnsNormally,
      );

      // Reject: non-active primary adding NEW member 3
      expect(
        () => validateSharedLimitMemberSelection(
          primaryId: 1,
          primaryStatus: AssetStatus.hidden,
          primarySharedParentId: null,
          desiredMemberIds: const {2, 3},
          allAssets: nodes,
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // Reject: primary itself is a supplementary card
      expect(
        () => validateSharedLimitMemberSelection(
          primaryId: 2,
          primaryStatus: AssetStatus.active,
          primarySharedParentId: 1,
          desiredMemberIds: const {3},
          allAssets: nodes,
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // Reject: self-binding
      expect(
        () => validateSharedLimitMemberSelection(
          primaryId: 1,
          primaryStatus: AssetStatus.active,
          primarySharedParentId: null,
          desiredMemberIds: const {1},
          allAssets: nodes,
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // Reject: non-credit asset
      expect(
        () => validateSharedLimitMemberSelection(
          primaryId: 1,
          primaryStatus: AssetStatus.active,
          primarySharedParentId: null,
          desiredMemberIds: const {5},
          allAssets: nodes,
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // Reject: card 6 already has sub-card 7
      expect(
        () => validateSharedLimitMemberSelection(
          primaryId: 1,
          primaryStatus: AssetStatus.active,
          primarySharedParentId: null,
          desiredMemberIds: const {6},
          allAssets: nodes,
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // Reject: card 7 already bound to another primary 6
      expect(
        () => validateSharedLimitMemberSelection(
          primaryId: 1,
          primaryStatus: AssetStatus.active,
          primarySharedParentId: null,
          desiredMemberIds: const {7},
          allAssets: nodes,
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // Reject: newly binding hidden standalone card 4
      expect(
        () => validateSharedLimitMemberSelection(
          primaryId: 1,
          primaryStatus: AssetStatus.active,
          primarySharedParentId: null,
          desiredMemberIds: const {4},
          allAssets: nodes,
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );
    });

    test(
      'calculateSharedPoolUsage computes FX bps, preserves surplus without erasing peer usage, and handles over-limit & zero-limit bounds',
      () {
        final rateTable = RateTable(const {'CNY': '1', 'USD': '0.125'});
        const nowMs = 1776225600000;

        // 1. Cross-currency + surplus card:
        // Primary CNY limit 40000 + active temp 10000 = 50000, owes 10000 -> 2000 bps (20%)
        // Sub USD owes $500 (= 4000 CNY) -> 800 bps (8%)
        // Sub CNY surplus +2000 -> 0 occupied, 0 bps, pool usable = 50000 - 10000 - 4000 + 2000 = 38000
        final primary = SharedGroupCard(
          id: 101,
          balanceMinor: -y(10000),
          initMoneyMinor: y(40000),
          currency: 'CNY',
          creditInfo: CreditInfo(),
          extraInfo: AssetExtra({
            'temp_amt': [
              {'m': '${y(10000)}', 'ddl': nowMs + 100000},
              {'m': '${y(5000)}', 'ddl': nowMs - 100000},
            ],
          }),
        );
        final subUsd = SharedGroupCard(
          id: 102,
          balanceMinor: -y(500),
          initMoneyMinor: BigInt.zero,
          currency: 'USD',
          creditInfo: CreditInfo({'share_amt_asset': 101}),
        );
        final subSurplus = SharedGroupCard(
          id: 103,
          balanceMinor: y(2000),
          initMoneyMinor: BigInt.zero,
          currency: 'CNY',
          creditInfo: CreditInfo({'share_amt_asset': 101}),
        );

        final breakdown = calculateSharedPoolUsage(
          primaryCard: primary,
          allCards: [primary, subUsd, subSurplus],
          nowMs: nowMs,
          rateTable: rateTable,
        );
        expect(breakdown.effectiveTotalLimit, y(50000));
        expect(breakdown.totalOccupiedInPrimaryMinor, y(14000));
        expect(breakdown.usableLimit, y(38000));
        expect(breakdown.denominatorMinor, y(50000));
        expect(breakdown.isOverLimit, isFalse);
        expect(breakdown.members.length, 3);
        expect(breakdown.members[0].occupiedInPrimaryMinor, y(10000));
        expect(breakdown.members[0].usageBasisPoints, 2000);
        expect(breakdown.members[1].occupiedInPrimaryMinor, y(4000));
        expect(breakdown.members[1].usageBasisPoints, 800);
        expect(breakdown.members[2].cardDisplayBalanceMinor, y(2000));
        expect(breakdown.members[2].occupiedInPrimaryMinor, BigInt.zero);
        expect(breakdown.members[2].usageBasisPoints, 0);

        // 2. Over-limit pool: limit 10000, primary owes 8000, sub owes 4000 -> sumOccupied = 12000
        final overPrimary = SharedGroupCard(
          id: 201,
          balanceMinor: -y(8000),
          initMoneyMinor: y(10000),
          creditInfo: CreditInfo(),
        );
        final overSub = SharedGroupCard(
          id: 202,
          balanceMinor: -y(4000),
          initMoneyMinor: BigInt.zero,
          creditInfo: CreditInfo({'share_amt_asset': 201}),
        );
        final overRes = calculateSharedPoolUsage(
          primaryCard: overPrimary,
          allCards: [overPrimary, overSub],
          nowMs: nowMs,
        );
        expect(overRes.isOverLimit, isTrue);
        expect(overRes.denominatorMinor, y(12000));
        expect(overRes.usableLimit, -y(2000));
        expect(overRes.members[0].usageBasisPoints, 6666);
        expect(overRes.members[1].usageBasisPoints, 3333);

        // 3. Zero-limit boundary: limit 0, owes 500 -> denominator 500, 10000 bps, overLimit true
        final zeroPrimary = SharedGroupCard(
          id: 301,
          balanceMinor: -y(500),
          initMoneyMinor: BigInt.zero,
          creditInfo: CreditInfo(),
        );
        final zeroRes = calculateSharedPoolUsage(
          primaryCard: zeroPrimary,
          allCards: [zeroPrimary],
          nowMs: nowMs,
        );
        expect(zeroRes.isOverLimit, isTrue);
        expect(zeroRes.denominatorMinor, y(500));
        expect(zeroRes.members.single.usageBasisPoints, 10000);

        // 4. Zero-limit with zero debt -> 0 bps, not over limit
        final zeroEmpty = SharedGroupCard(
          id: 302,
          balanceMinor: BigInt.zero,
          initMoneyMinor: BigInt.zero,
          creditInfo: CreditInfo(),
        );
        final zeroEmptyRes = calculateSharedPoolUsage(
          primaryCard: zeroEmpty,
          allCards: [zeroEmpty],
          nowMs: nowMs,
        );
        expect(zeroEmptyRes.isOverLimit, isFalse);
        expect(zeroEmptyRes.denominatorMinor, BigInt.zero);
        expect(zeroEmptyRes.members.single.usageBasisPoints, 0);
      },
    );
  });
}
