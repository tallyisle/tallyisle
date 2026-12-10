import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/credit_cycle.dart'
    show calculateCardDisplayBalance;
import 'package:tallyisle/domain/rules/data_health_rules.dart';
import 'package:tallyisle/domain/rules/installment_rules.dart';

void main() {
  BigInt m(int minor) => BigInt.from(minor);

  group('R1 per-period schedule golden vectors & exact conservation', () {
    test(
      'FLOOR2 (calWay=0) + perPeriod (chargeWay=1) + first/last remainder',
      () {
        final startMs = DateTime(2026, 3, 15).millisecondsSinceEpoch;
        final firstRem = buildInstallmentSchedule(
          installmentId: 1,
          principalMinor: m(100000), // 1000.00
          periods: 6,
          chargeMinor: m(3100), // 31.00
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.floor2,
          remainderIn: InstallmentRemainderIn.firstPeriod,
          startDateMs: startMs,
        );
        expect(firstRem.map((e) => e.principalMinor).toList(), [
          m(16670),
          m(16666),
          m(16666),
          m(16666),
          m(16666),
          m(16666),
        ]);
        expect(firstRem.map((e) => e.feeMinor).toList(), [
          m(520),
          m(516),
          m(516),
          m(516),
          m(516),
          m(516),
        ]);

        final lastRem = buildInstallmentSchedule(
          installmentId: 1,
          principalMinor: m(100000),
          periods: 6,
          chargeMinor: m(3100),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.floor2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
        );
        expect(lastRem.map((e) => e.principalMinor).toList(), [
          m(16666),
          m(16666),
          m(16666),
          m(16666),
          m(16666),
          m(16670),
        ]);
        expect(lastRem.map((e) => e.feeMinor).toList(), [
          m(516),
          m(516),
          m(516),
          m(516),
          m(516),
          m(520),
        ]);
      },
    );

    test(
      'HALF_UP0 (calWay=1) negative principal remainder + positive fee remainder',
      () {
        final startMs = DateTime(2026, 3, 15).millisecondsSinceEpoch;
        final s = buildInstallmentSchedule(
          installmentId: 2,
          principalMinor: m(100000), // 1000.00 -> base 167.00, rem -2.00
          periods: 6,
          chargeMinor: m(3100), // 31.00 -> base 5.00, rem +1.00
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp0,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
        );
        expect(s.map((e) => e.principalMinor).toList(), [
          m(16700),
          m(16700),
          m(16700),
          m(16700),
          m(16700),
          m(16500),
        ]);
        expect(s.map((e) => e.feeMinor).toList(), [
          m(500),
          m(500),
          m(500),
          m(500),
          m(500),
          m(600),
        ]);
      },
    );

    test(
      'HALF_UP2 (calWay=2) + lastPeriod remainder (1000.00 & 31.00 / 6)',
      () {
        final startMs = DateTime(2026, 3, 15).millisecondsSinceEpoch;
        final s = buildInstallmentSchedule(
          installmentId: 3,
          principalMinor: m(100000),
          periods: 6,
          chargeMinor: m(3100),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
        );
        expect(s.map((e) => e.principalMinor).toList(), [
          m(16667),
          m(16667),
          m(16667),
          m(16667),
          m(16667),
          m(16665),
        ]);
        expect(s.map((e) => e.feeMinor).toList(), [
          m(517),
          m(517),
          m(517),
          m(517),
          m(517),
          m(515),
        ]);
      },
    );

    test(
      'FLOOR0 (calWay=3) + chargeWay=0 (firstPeriod) and chargeWay=2 (lastPeriod)',
      () {
        final startMs = DateTime(2026, 3, 15).millisecondsSinceEpoch;
        final firstFee = buildInstallmentSchedule(
          installmentId: 4,
          principalMinor: m(100000),
          periods: 6,
          chargeMinor: m(3100),
          chargeWay: InstallmentChargeWay.firstPeriod,
          calWay: InstallmentCalWay.floor0,
          remainderIn: InstallmentRemainderIn.firstPeriod,
          startDateMs: startMs,
        );
        expect(firstFee.map((e) => e.principalMinor).toList(), [
          m(17000),
          m(16600),
          m(16600),
          m(16600),
          m(16600),
          m(16600),
        ]);
        expect(firstFee.map((e) => e.feeMinor).toList(), [
          m(3100),
          m(0),
          m(0),
          m(0),
          m(0),
          m(0),
        ]);

        final lastFee = buildInstallmentSchedule(
          installmentId: 4,
          principalMinor: m(100100), // 1001.00 -> base 166.00, rem 5.00
          periods: 6,
          chargeMinor: m(3100),
          chargeWay: InstallmentChargeWay.lastPeriod,
          calWay: InstallmentCalWay.floor0,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
        );
        expect(lastFee.map((e) => e.principalMinor).toList(), [
          m(16600),
          m(16600),
          m(16600),
          m(16600),
          m(16600),
          m(17100),
        ]);
        expect(lastFee.map((e) => e.feeMinor).toList(), [
          m(0),
          m(0),
          m(0),
          m(0),
          m(0),
          m(3100),
        ]);
      },
    );

    test(
      'docs/modules/installment.md R1 tiny-amount negative remainder golden vectors',
      () {
        final startMs = DateTime(2026, 5, 1).millisecondsSinceEpoch;
        // docs/modules/installment.md R1: principal 0.03 over 6 periods, HALF_UP2, remainder in last period
        final al29 = buildInstallmentSchedule(
          installmentId: 29,
          principalMinor: m(3),
          periods: 6,
          chargeMinor: m(0),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
        );
        expect(al29.map((e) => e.principalMinor).toList(), [
          m(1),
          m(1),
          m(1),
          m(1),
          m(1),
          m(-2),
        ]);
        expect(
          al29.fold<BigInt>(BigInt.zero, (s, e) => s + e.principalMinor),
          m(3),
        );

        // docs/modules/installment.md R1: principal 6.00, fee 0.03 over 6 periods, HALF_UP2, remainder in first period
        final al30 = buildInstallmentSchedule(
          installmentId: 30,
          principalMinor: m(600),
          periods: 6,
          chargeMinor: m(3),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.firstPeriod,
          startDateMs: startMs,
        );
        expect(al30.map((e) => e.feeMinor).toList(), [
          m(-2),
          m(1),
          m(1),
          m(1),
          m(1),
          m(1),
        ]);
        expect(al30.fold<BigInt>(BigInt.zero, (s, e) => s + e.feeMinor), m(3));
      },
    );

    test(
      'exhaustive conservation across calWay, chargeWay, remainderIn, periods, and large BigInt',
      () {
        final startMs = DateTime(2026, 1, 10).millisecondsSinceEpoch;
        final principals = <BigInt>[
          m(1),
          m(3),
          m(7),
          m(100),
          m(99999),
          BigInt.parse('8888888888800'),
        ];
        final charges = <BigInt>[m(0), m(3), m(29), m(3100), m(123456)];
        final periodCounts = <int>[1, 2, 3, 6, 12, 24];

        for (final p in principals) {
          for (final c in charges) {
            for (final n in periodCounts) {
              for (final calWay in InstallmentCalWay.valid) {
                for (final chargeWay in InstallmentChargeWay.valid) {
                  for (final remIn in InstallmentRemainderIn.valid) {
                    final s = buildInstallmentSchedule(
                      installmentId: 1,
                      principalMinor: p,
                      periods: n,
                      chargeMinor: c,
                      chargeWay: chargeWay,
                      calWay: calWay,
                      remainderIn: remIn,
                      startDateMs: startMs,
                    );
                    final sumP = s.fold<BigInt>(
                      BigInt.zero,
                      (acc, item) => acc + item.principalMinor,
                    );
                    final sumF = s.fold<BigInt>(
                      BigInt.zero,
                      (acc, item) => acc + item.feeMinor,
                    );
                    expect(sumP, p);
                    expect(sumF, c);
                  }
                }
              }
            }
          }
        }
      },
    );
  });

  group('R2 month-end date clamping & out-of-order cursor progression', () {
    test(
      'month-end clamping restores original anchor day in longer months',
      () {
        final jan31 = DateTime(2026, 1, 31);
        expect(installmentPeriodLocalDate(jan31, 1), DateTime(2026, 1, 31));
        expect(installmentPeriodLocalDate(jan31, 2), DateTime(2026, 2, 28));
        expect(installmentPeriodLocalDate(jan31, 3), DateTime(2026, 3, 31));
        expect(installmentPeriodLocalDate(jan31, 4), DateTime(2026, 4, 30));
        expect(installmentPeriodLocalDate(jan31, 5), DateTime(2026, 5, 31));

        // Leap-year February 29 clamping
        final leapJan31 = DateTime(2024, 1, 31);
        expect(installmentPeriodLocalDate(leapJan31, 2), DateTime(2024, 2, 29));
        expect(installmentPeriodLocalDate(leapJan31, 3), DateTime(2024, 3, 31));
      },
    );

    test('LC out-of-order credited progression jumps contiguous prefix', () {
      final startMs = DateTime(2026, 1, 15).millisecondsSinceEpoch;

      // Post period 3 early -> nextPeriod stays 1
      final step1 = advanceNextPeriod(
        currentNextPeriod: 1,
        periods: 6,
        creditedPeriods: [3],
        startDateMs: startMs,
      );
      expect(step1.nextPeriod, 1);
      expect(step1.isFinished, isFalse);

      // Post period 1 -> nextPeriod advances to 2
      final step2 = advanceNextPeriod(
        currentNextPeriod: step1.nextPeriod,
        periods: 6,
        creditedPeriods: [1, 3],
        startDateMs: startMs,
      );
      expect(step2.nextPeriod, 2);
      expect(step2.isFinished, isFalse);

      // Post period 2 -> skips already-credited 3 and jumps to 4!
      final step3 = advanceNextPeriod(
        currentNextPeriod: step2.nextPeriod,
        periods: 6,
        creditedPeriods: [1, 2, 3],
        startDateMs: startMs,
      );
      expect(step3.nextPeriod, 4);
      expect(
        DateTime.fromMillisecondsSinceEpoch(step3.nextPeriodDateMs),
        DateTime(2026, 4, 15),
      );

      // Post remaining 4, 5, 6 -> nextPeriod = 7, isFinished = true
      final step4 = advanceNextPeriod(
        currentNextPeriod: step3.nextPeriod,
        periods: 6,
        creditedPeriods: [1, 2, 3, 4, 5, 6],
        startDateMs: startMs,
      );
      expect(step4.nextPeriod, 7);
      expect(step4.isFinished, isTrue);
    });

    test(
      'docs/modules/installment.md R2 deduplicates and bounds-filters dirty credited JSON',
      () {
        final cleaned = parseCreditedPeriods(
          '[-1, 0, 3, 1, 3, 99, "2"]',
          maxPeriod: 6,
        );
        expect(cleaned, [1, 2, 3]);
        expect(encodeCreditedPeriods([3, 1, 3, 0, 8], maxPeriod: 6), '[1,3]');

        final startMs = DateTime(2026, 1, 10).millisecondsSinceEpoch;
        final schedule = buildInstallmentSchedule(
          installmentId: 5,
          principalMinor: m(60000),
          periods: 6,
          chargeMinor: m(600),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.firstPeriod,
          startDateMs: startMs,
          creditedPeriods: cleaned,
        );
        final progress = computeInstallmentProgress(
          schedule: schedule,
          principalMinor: m(60000),
          chargeMinor: m(600),
          startDateMs: startMs,
        );
        expect(progress.creditedPrincipalMinor, m(30000));
        expect(progress.remainingPrincipalMinor, m(30000));
        expect(progress.creditedFeeMinor, m(300));
        expect(progress.remainingFeeMinor, m(300));
        expect(progress.nextPeriod, 4);
      },
    );
  });

  group('Record key, extra JSON & CreditInfo.installments sync', () {
    test('parseInstallmentRecordKey avoids prefix collision (1-1 vs 10-1)', () {
      expect(formatInstallmentRecordKey(1, 2), '1-2');
      expect(parseInstallmentRecordKey('1-2'), (installmentId: 1, period: 2));
      expect(parseInstallmentRecordKey('10-2'), (installmentId: 10, period: 2));
      expect(parseInstallmentRecordKey('0-1'), isNull);
      expect(parseInstallmentRecordKey('1-0'), isNull);
      expect(parseInstallmentRecordKey('abc'), isNull);
      expect(parseInstallmentRecordKey(null), isNull);
    });

    test(
      'InstallmentExtra preserves unknown keys and round-trips settlement fields',
      () {
        final ex = InstallmentExtra.parse(
          '{"custom_flag":42,"cb":true,"ci":true}',
        );
        expect(ex.principalCounted, isTrue);
        expect(ex.interestCounted, isTrue);

        ex
          ..settledEarly = true
          ..settledPeriod = 2
          ..settledPrincipalMinor = m(80000)
          ..settledFeeMinor = m(0)
          ..waivedFeeMinor = m(4000);

        final reparsed = InstallmentExtra.parse(ex.encode());
        expect(reparsed.raw['custom_flag'], 42);
        expect(reparsed.settledEarly, isTrue);
        expect(reparsed.settledPeriod, 2);
        expect(reparsed.settledPrincipalMinor, m(80000));
        expect(reparsed.settledFeeMinor, m(0));
        expect(reparsed.waivedFeeMinor, m(4000));
      },
    );

    test(
      'syncCreditInfoInstallment keeps uncreditedInstallment & calculateCardDisplayBalance exact & suppresses legacy fallback',
      () {
        // Legacy card that had old scalar `installment: "99900"` and bill_day=10
        final initial = CreditInfo({
          'bill_day': 10,
          'repayment_day': 28,
          'installment': '99900',
        }).encode();

        // Add installment #1 (remaining 1200.00 principal + 60.00 fee, cb=true, ci=true)
        final withInst1 = syncCreditInfoInstallment(
          currentCreditInfoJson: initial,
          installmentId: 1,
          remainingPrincipalMinor: m(120000),
          remainingFeeMinor: m(6000),
          isFinished: false,
          principalCounted: true,
          interestCounted: true,
        );
        expect(uncreditedInstallment(withInst1), m(126000));
        expect(
          calculateCardDisplayBalance(
            BigInt.zero,
            CreditInfo.parse(withInst1).installments,
          ),
          m(-126000),
        );

        // Add installment #2 on same card (remaining 500.00 principal + 30.00 fee, cb=true, ci=false)
        final withBoth = syncCreditInfoInstallment(
          currentCreditInfoJson: withInst1,
          installmentId: 2,
          remainingPrincipalMinor: m(50000),
          remainingFeeMinor: m(3000),
          isFinished: false,
          principalCounted: true,
          interestCounted: false,
        );
        // uncreditedInstallment sums all (b + i) = 1260 + 530 = 1790.00
        expect(uncreditedInstallment(withBoth), m(179000));
        // calculateCardDisplayBalance respects cb/ci = -(1260 + 500) = -1760.00
        expect(
          calculateCardDisplayBalance(
            BigInt.zero,
            CreditInfo.parse(withBoth).installments,
          ),
          m(-176000),
        );

        // Finish #1 -> only #2 remains (500.00 + 30.00 = 530.00 uncredited; -500.00 display balance)
        final afterFinish1 = syncCreditInfoInstallment(
          currentCreditInfoJson: withBoth,
          installmentId: 1,
          remainingPrincipalMinor: BigInt.zero,
          remainingFeeMinor: BigInt.zero,
          isFinished: true,
        );
        expect(uncreditedInstallment(afterFinish1), m(53000));
        expect(
          calculateCardDisplayBalance(
            BigInt.zero,
            CreditInfo.parse(afterFinish1).installments,
          ),
          m(-50000),
        );

        // Remove #2 -> `inst` stays `[]`, so uncreditedInstallment returns 0 (does NOT fallback to 99900!)
        final afterRemove2 = syncCreditInfoInstallment(
          currentCreditInfoJson: afterFinish1,
          installmentId: 2,
          remainingPrincipalMinor: BigInt.zero,
          remainingFeeMinor: BigInt.zero,
          isFinished: true,
          remove: true,
        );
        expect(uncreditedInstallment(afterRemove2), BigInt.zero);
        expect(CreditInfo.parse(afterRemove2).billDay, 10);
      },
    );

    test('validateInstallmentInput rejects invalid parameters', () {
      expect(
        () => validateInstallmentInput(
          name: '   ',
          principal: Money.parse('100.00'),
          periods: 3,
          charge: Money.zero(),
          chargeWay: 1,
          calWay: 2,
          remainderIn: 0,
          assetId: 1,
        ),
        throwsA(isA<Failure>()),
      );
      expect(
        () => validateInstallmentInput(
          name: '测试',
          principal: Money.zero(),
          periods: 3,
          charge: Money.zero(),
          chargeWay: 1,
          calWay: 2,
          remainderIn: 0,
          assetId: 1,
        ),
        throwsA(isA<Failure>()),
      );
      expect(
        () => validateInstallmentInput(
          name: '测试',
          principal: Money.parse('100.00'),
          periods: 0,
          charge: Money.zero(),
          chargeWay: 1,
          calWay: 2,
          remainderIn: 0,
          assetId: 1,
        ),
        throwsA(isA<Failure>()),
      );
      expect(
        () => validateInstallmentInput(
          name: '测试',
          principal: Money.parse('100.00'),
          periods: 3,
          charge: Money.zero(),
          chargeWay: 1,
          calWay: 2,
          remainderIn: 0,
          assetId: noRef,
        ),
        throwsA(isA<Failure>()),
      );
    });
  });

  group('R8 single-period manual override (exi.ov), conservation & DataHealth', () {
    test(
      'InstallmentExtra.periodOverrides JSON round-trip, empty omission, unknown raw preservation & corrupt ov rejection',
      () {
        final empty = InstallmentExtra();
        expect(empty.encode(), isNull);

        // Empty InstallmentPeriodOverride entry is automatically pruned on encode
        final emptyEntry = InstallmentExtra({'cb': true})
          ..periodOverrides = {2: const InstallmentPeriodOverride()};
        expect(emptyEntry.encode()!.contains('"ov"'), isFalse);

        final d2 = DateTime(2026, 4, 20).millisecondsSinceEpoch;
        final ex = InstallmentExtra.parse('{"custom_ext":"keep","cb":true}')
          ..periodOverrides = {
            6: InstallmentPeriodOverride(
              principalMinor: m(16465),
              feeMinor: m(432),
            ),
            2: InstallmentPeriodOverride(
              principalMinor: m(16867),
              feeMinor: m(600),
              plannedDateMs: d2,
            ),
          };
        final encoded = ex.encode();
        final reparsed = InstallmentExtra.parse(encoded);
        expect(reparsed.raw['custom_ext'], 'keep');
        expect(reparsed.principalCounted, isTrue);
        expect(reparsed.periodOverrides.keys.toList(), [2, 6]);
        expect(reparsed.periodOverrides[2]!.principalMinor, m(16867));
        expect(reparsed.periodOverrides[2]!.feeMinor, m(600));
        expect(reparsed.periodOverrides[2]!.plannedDateMs, d2);
        expect(reparsed.periodOverrides[6]!.principalMinor, m(16465));
        expect(reparsed.periodOverrides[6]!.feeMinor, m(432));
        expect(reparsed.periodOverrides[6]!.plannedDateMs, isNull);

        for (final badJson in <String>[
          '{"ov":[]}',
          '{"ov":{"0":{"p":"100"}}}',
          '{"ov":{"-1":{"p":"100"}}}',
          '{"ov":{"abc":{"p":"100"}}}',
          '{"ov":{"1":"bad"}}',
          '{"ov":{"1":{"p":"-1"}}}',
          '{"ov":{"1":{"f":-5}}}',
          '{"ov":{"1":{"p":12.34}}}',
          '{"ov":{"1":{"d":"2026-04-20"}}}',
        ]) {
          expect(
            () => InstallmentExtra.parse(badJson),
            throwsA(
              isA<Failure>().having(
                (f) => f.code,
                'code',
                FailureCode.corruptData,
              ),
            ),
            reason: 'Expected corruptData for $badJson',
          );
        }
      },
    );

    test(
      'Golden vectors: middle-period override absorbed by last unlocked, last-period override absorbed by second-to-last, multi-period cumulative overrides & single reset',
      () {
        final startMs = DateTime(2026, 3, 15).millisecondsSinceEpoch;

        // 1. Middle period (k=2) override absorbed by period 6; non-midnight timestamp normalized to local 00:00:00.000
        final res2 = applyInstallmentPeriodOverride(
          installmentId: 10,
          principalMinor: m(100000), // 1000.00 -> [16667*5, 16665]
          periods: 6,
          chargeMinor: m(3100), // 31.00 -> [517*5, 515]
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[],
          extra: InstallmentExtra(),
          period: 2,
          newPrincipalMinor: m(16867), // +200
          newFeeMinor: m(600), // +83
          newPlannedDateMs: DateTime(
            2026,
            4,
            20,
            15,
            42,
            19,
          ).millisecondsSinceEpoch,
        );
        expect(res2.absorberPeriod, 6);
        expect(res2.schedule.map((e) => e.principalMinor).toList(), [
          m(16667),
          m(16867),
          m(16667),
          m(16667),
          m(16667),
          m(16465),
        ]);
        expect(res2.schedule.map((e) => e.feeMinor).toList(), [
          m(517),
          m(600),
          m(517),
          m(517),
          m(517),
          m(432),
        ]);
        expect(
          res2.schedule[1].plannedDateMs,
          DateTime(2026, 4, 20).millisecondsSinceEpoch,
        );
        expect(res2.schedule[1].isOverridden, isTrue);
        expect(res2.schedule[1].isPrincipalOverridden, isTrue);
        expect(res2.schedule[1].isFeeOverridden, isTrue);
        expect(res2.schedule[1].isDateOverridden, isTrue);
        expect(res2.schedule[5].isOverridden, isTrue);
        expect(res2.schedule[0].isOverridden, isFalse);
        expect(res2.progress.remainingPrincipalMinor, m(100000));
        expect(res2.progress.remainingFeeMinor, m(3100));

        // 2. Cumulative override on period 3 (+300 principal) preserves period 2 override and absorbs cumulatively in period 6
        final res2And3 = applyInstallmentPeriodOverride(
          installmentId: 10,
          principalMinor: m(100000),
          periods: 6,
          chargeMinor: m(3100),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[],
          extra: res2.extra,
          period: 3,
          newPrincipalMinor: m(16967), // +300
          newFeeMinor: m(517),
          newPlannedDateMs: DateTime(2026, 5, 15).millisecondsSinceEpoch,
        );
        expect(res2And3.absorberPeriod, 6);
        expect(res2And3.schedule.map((e) => e.principalMinor).toList(), [
          m(16667),
          m(16867),
          m(16967),
          m(16667),
          m(16667),
          m(16165), // 16665 - 200 - 300
        ]);

        // 3. Reset period 2 only -> period 2 returns to default 16667 & Apr 15, period 3 stays 16967, period 6 becomes 16365
        final afterReset2 = resetSingleInstallmentPeriodOverride(
          installmentId: 10,
          principalMinor: m(100000),
          periods: 6,
          chargeMinor: m(3100),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[],
          extra: res2And3.extra,
          period: 2,
        );
        expect(afterReset2.schedule[1].principalMinor, m(16667));
        expect(afterReset2.schedule[1].feeMinor, m(517));
        expect(
          afterReset2.schedule[1].plannedDateMs,
          DateTime(2026, 4, 15).millisecondsSinceEpoch,
        );
        expect(afterReset2.schedule[1].isOverridden, isFalse);
        expect(afterReset2.schedule[2].principalMinor, m(16967));
        expect(afterReset2.schedule[5].principalMinor, m(16365));
        expect(afterReset2.schedule[5].feeMinor, m(515));

        // Reset period 3 as well -> period 6 returns to exact default, so `ov` is completely pruned!
        final afterReset3 = resetSingleInstallmentPeriodOverride(
          installmentId: 10,
          principalMinor: m(100000),
          periods: 6,
          chargeMinor: m(3100),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[],
          extra: afterReset2.extra,
          period: 3,
        );
        expect(afterReset3.extra.periodOverrides, isEmpty);
        expect(afterReset3.extra.encode(), isNull);

        // 4. Editing the last unlocked period (k=6) automatically uses period 5 as absorber!
        final resLast = applyInstallmentPeriodOverride(
          installmentId: 10,
          principalMinor: m(100000),
          periods: 6,
          chargeMinor: m(3100),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[],
          extra: InstallmentExtra(),
          period: 6,
          newPrincipalMinor: m(16000), // -665 -> period 5 absorbs +665 = 17332
          newFeeMinor: m(400), // -115 -> period 5 absorbs +115 = 632
          newPlannedDateMs: DateTime(2026, 8, 15).millisecondsSinceEpoch,
        );
        expect(resLast.absorberPeriod, 5);
        expect(resLast.schedule[4].principalMinor, m(17332));
        expect(resLast.schedule[4].feeMinor, m(632));
        expect(resLast.schedule[5].principalMinor, m(16000));
        expect(resLast.schedule[5].feeMinor, m(400));
      },
    );

    test(
      'post-credit resetAllUncreditedInstallmentOverrides conserves totals and clamps around out-of-order locked dates',
      () {
        final startMs = DateTime(2026, 3, 15).millisecondsSinceEpoch;
        // Override period 2 to 180.00 principal (+13.33) & 6.00 fee (+0.83), and move date to 2026-05-20;
        // move period 3 date to 2026-05-25 so monotonic order holds before posting.
        var step = applyInstallmentPeriodOverride(
          installmentId: 11,
          principalMinor: m(100000),
          periods: 6,
          chargeMinor: m(3100),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[],
          extra: InstallmentExtra(),
          period: 3,
          newPrincipalMinor: m(16667),
          newFeeMinor: m(517),
          newPlannedDateMs: DateTime(2026, 5, 25).millisecondsSinceEpoch,
        );
        step = applyInstallmentPeriodOverride(
          installmentId: 11,
          principalMinor: m(100000),
          periods: 6,
          chargeMinor: m(3100),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[],
          extra: step.extra,
          period: 2,
          newPrincipalMinor: m(18000),
          newFeeMinor: m(600),
          newPlannedDateMs: DateTime(2026, 5, 20).millisecondsSinceEpoch,
        );
        // Also override period 4 principal so there are multiple uncredited overrides
        step = applyInstallmentPeriodOverride(
          installmentId: 11,
          principalMinor: m(100000),
          periods: 6,
          chargeMinor: m(3100),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[],
          extra: step.extra,
          period: 4,
          newPrincipalMinor: m(17000),
          newFeeMinor: m(517),
          newPlannedDateMs: DateTime(2026, 6, 15).millisecondsSinceEpoch,
        );

        // Now periods 1 and 2 have been posted (`creditedPeriods = [1, 2]`)!
        // Period 2 is locked at principal 18000, fee 600, date 2026-05-20 (which is AFTER period 3's default 2026-05-15!).
        final resetAll = resetAllUncreditedInstallmentOverrides(
          installmentId: 11,
          principalMinor: m(100000),
          periods: 6,
          chargeMinor: m(3100),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[1, 2],
          livePeriods: const <int>{1, 2},
          extra: step.extra,
        );

        expect(resetAll.schedule.map((e) => e.principalMinor).toList(), [
          m(16667),
          m(18000), // locked posted period 2 untouched!
          m(16667),
          m(16667), // period 4 restored to default!
          m(16667),
          m(
            15332,
          ), // period 6 absorbs locked period 2's +1333 delta so total == 100000!
        ]);
        expect(resetAll.schedule.map((e) => e.feeMinor).toList(), [
          m(517),
          m(600),
          m(517),
          m(517),
          m(517),
          m(432),
        ]);
        // Period 3 default date (2026-05-15) was clamped to locked period 2's 2026-05-20 to preserve monotonicity!
        expect(
          resetAll.schedule[2].plannedDateMs,
          DateTime(2026, 5, 20).millisecondsSinceEpoch,
        );
        for (var i = 1; i < resetAll.schedule.length; i++) {
          expect(
            resetAll.schedule[i].plannedDateMs >=
                resetAll.schedule[i - 1].plannedDateMs,
            isTrue,
          );
        }
      },
    );

    test(
      'boundary guards: negative absorber, single-unlocked-period amount lock + date edit, monotonic date range & advanceNextPeriod',
      () {
        final startMs = DateTime(2026, 3, 15).millisecondsSinceEpoch;
        final baseSchedule = buildInstallmentSchedule(
          installmentId: 12,
          principalMinor: m(30000),
          periods: 3,
          chargeMinor: m(300),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
        );

        // Allowed date ranges
        final r1 = computeInstallmentPeriodAllowedDateRange(
          schedule: baseSchedule,
          period: 1,
        );
        expect(r1.minDate, DateTime(2000, 1, 1));
        expect(r1.maxDate, DateTime(2026, 4, 15));

        final r2 = computeInstallmentPeriodAllowedDateRange(
          schedule: baseSchedule,
          period: 2,
        );
        expect(r2.minDate, DateTime(2026, 3, 15));
        expect(r2.maxDate, DateTime(2026, 5, 15));

        final r3 = computeInstallmentPeriodAllowedDateRange(
          schedule: baseSchedule,
          period: 3,
        );
        expect(r3.minDate, DateTime(2026, 4, 15));
        expect(r3.maxDate, DateTime(2100, 12, 31));

        // Date inversion (< prev or > next) rejected
        expect(
          () => applyInstallmentPeriodOverride(
            installmentId: 12,
            principalMinor: m(30000),
            periods: 3,
            chargeMinor: m(300),
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.lastPeriod,
            startDateMs: startMs,
            creditedPeriods: const <int>[],
            extra: InstallmentExtra(),
            period: 2,
            newPrincipalMinor: m(10000),
            newFeeMinor: m(100),
            newPlannedDateMs: DateTime(2026, 3, 14).millisecondsSinceEpoch,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );
        expect(
          () => applyInstallmentPeriodOverride(
            installmentId: 12,
            principalMinor: m(30000),
            periods: 3,
            chargeMinor: m(300),
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.lastPeriod,
            startDateMs: startMs,
            creditedPeriods: const <int>[],
            extra: InstallmentExtra(),
            period: 2,
            newPrincipalMinor: m(10000),
            newFeeMinor: m(100),
            newPlannedDateMs: DateTime(2026, 5, 16).millisecondsSinceEpoch,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );

        // Absorber would become negative (period 2 principal = 200.01 > 100.00 + 100.00 = 200.00) -> rejected
        expect(
          () => applyInstallmentPeriodOverride(
            installmentId: 12,
            principalMinor: m(30000),
            periods: 3,
            chargeMinor: m(300),
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.lastPeriod,
            startDateMs: startMs,
            creditedPeriods: const <int>[1],
            livePeriods: const <int>{1},
            extra: InstallmentExtra(),
            period: 2,
            newPrincipalMinor: m(20001),
            newFeeMinor: m(100),
            newPlannedDateMs: DateTime(2026, 4, 15).millisecondsSinceEpoch,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );

        // Editing locked period -> rejected
        expect(
          () => applyInstallmentPeriodOverride(
            installmentId: 12,
            principalMinor: m(30000),
            periods: 3,
            chargeMinor: m(300),
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.lastPeriod,
            startDateMs: startMs,
            creditedPeriods: const <int>[1],
            livePeriods: const <int>{1},
            extra: InstallmentExtra(),
            period: 1,
            newPrincipalMinor: m(9000),
            newFeeMinor: m(100),
            newPlannedDateMs: DateTime(2026, 3, 15).millisecondsSinceEpoch,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );

        // Only 1 unlocked period remaining (periods 1 & 2 locked): amount change rejected, date change allowed!
        expect(
          () => applyInstallmentPeriodOverride(
            installmentId: 12,
            principalMinor: m(30000),
            periods: 3,
            chargeMinor: m(300),
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.lastPeriod,
            startDateMs: startMs,
            creditedPeriods: const <int>[1, 2],
            livePeriods: const <int>{1, 2},
            extra: InstallmentExtra(),
            period: 3,
            newPrincipalMinor: m(9999),
            newFeeMinor: m(100),
            newPlannedDateMs: DateTime(2026, 5, 15).millisecondsSinceEpoch,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );

        final lastDateOnly = applyInstallmentPeriodOverride(
          installmentId: 12,
          principalMinor: m(30000),
          periods: 3,
          chargeMinor: m(300),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[1, 2],
          livePeriods: const <int>{1, 2},
          extra: InstallmentExtra(),
          period: 3,
          newPrincipalMinor: m(10000),
          newFeeMinor: m(100),
          newPlannedDateMs: DateTime(2026, 5, 28).millisecondsSinceEpoch,
        );
        expect(lastDateOnly.absorberPeriod, isNull);
        expect(
          lastDateOnly.progress.nextPeriodDateMs,
          DateTime(2026, 5, 28).millisecondsSinceEpoch,
        );
        final cursor = advanceNextPeriod(
          currentNextPeriod: 2,
          periods: 3,
          creditedPeriods: const <int>[1, 2],
          startDateMs: startMs,
          extra: lastDateOnly.extra,
        );
        expect(cursor.nextPeriod, 3);
        expect(
          cursor.nextPeriodDateMs,
          DateTime(2026, 5, 28).millisecondsSinceEpoch,
        );
      },
    );

    test(
      'evaluateDataHealth validates installment.exi.ov conservation & date monotonicity across ordinary and credit accounts',
      () {
        final startMs = DateTime(2026, 3, 15).millisecondsSinceEpoch;
        final validOverride = applyInstallmentPeriodOverride(
          installmentId: 2,
          principalMinor: m(30000),
          periods: 3,
          chargeMinor: m(300),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[],
          extra: InstallmentExtra(),
          period: 1,
          newPrincipalMinor: m(12000),
          newFeeMinor: m(100),
          newPlannedDateMs: startMs,
        );

        final assets = <HealthAssetRow>[
          HealthAssetRow(
            id: 1,
            name: '储蓄卡',
            type: AssetType.normal,
            subType: -1,
            status: AssetStatus.active,
            balanceMinor: m(100000),
            initMoneyMinor: m(100000),
          ),
          HealthAssetRow(
            id: 2,
            name: '信用卡',
            type: AssetType.credit,
            subType: 0,
            status: AssetStatus.active,
            balanceMinor: BigInt.zero,
            initMoneyMinor: m(2000000),
            creditInfo: syncCreditInfoInstallment(
              currentCreditInfoJson: (CreditInfo()..billDay = 10).encode(),
              installmentId: 2,
              remainingPrincipalMinor: m(30000),
              remainingFeeMinor: m(300),
              isFinished: false,
            ),
          ),
        ];

        // 1. Valid conserving override -> healthy!
        final healthyReport = evaluateDataHealth(
          books: const [HealthBookRow(id: 1, name: '默认账本')],
          assets: assets,
          categories: const [],
          tags: const [],
          tagRecords: const [],
          records: const [],
          installments: [
            HealthInstallmentRow(
              id: 2,
              name: '信用卡分期',
              assetId: 2,
              principalMinor: m(30000),
              periods: 3,
              chargeMinor: m(300),
              chargeWay: InstallmentChargeWay.perPeriod,
              remainderIn: InstallmentRemainderIn.lastPeriod,
              calWay: InstallmentCalWay.halfUp2,
              startDate: startMs,
              nextPeriod: 1,
              exi: validOverride.extra.encode(),
            ),
          ],
          rates: RateTable(const {'CNY': '1'}),
          nowMs: startMs + 1000,
        );
        expect(healthyReport.isHealthy, isTrue);

        // 2. Tampered non-conserving ov on ordinary account & inverted date ov on credit card -> malformedJson!
        final tamperedReport = evaluateDataHealth(
          books: const [HealthBookRow(id: 1, name: '默认账本')],
          assets: assets,
          categories: const [],
          tags: const [],
          tagRecords: const [],
          records: const [],
          installments: [
            HealthInstallmentRow(
              id: 1,
              name: '储蓄卡篡改分期',
              assetId: 1,
              principalMinor: m(30000),
              periods: 3,
              chargeMinor: m(300),
              chargeWay: InstallmentChargeWay.perPeriod,
              remainderIn: InstallmentRemainderIn.lastPeriod,
              calWay: InstallmentCalWay.halfUp2,
              startDate: startMs,
              nextPeriod: 1,
              exi: '{"ov":{"1":{"p":"15000"}}}', // sum becomes 35000 != 30000!
            ),
            HealthInstallmentRow(
              id: 2,
              name: '信用卡倒挂分期',
              assetId: 2,
              principalMinor: m(30000),
              periods: 3,
              chargeMinor: m(300),
              chargeWay: InstallmentChargeWay.perPeriod,
              remainderIn: InstallmentRemainderIn.lastPeriod,
              calWay: InstallmentCalWay.halfUp2,
              startDate: startMs,
              nextPeriod: 1,
              exi:
                  '{"ov":{"2":{"d":${DateTime(2026, 2, 1).millisecondsSinceEpoch}}}}', // < period 1 date!
            ),
          ],
          rates: RateTable(const {'CNY': '1'}),
          nowMs: startMs + 1000,
        );
        final jsonIssues = tamperedReport.issues
            .where((i) => i.kind == DataHealthIssueKind.malformedJson)
            .toList();
        expect(jsonIssues, hasLength(2));
        // Must NOT emit bogus creditInstallmentDrift repair patch when exi is corrupt!
        expect(
          tamperedReport.issues.where(
            (i) => i.kind == DataHealthIssueKind.creditInstallmentDrift,
          ),
          isEmpty,
        );
      },
    );

    test(
      'R1 negative-remainder installments (AL-29 / AL-30 / HALF_UP0) date-only override, single reset & cross-timezone DataHealth monotonicity',
      () {
        final startMs = DateTime(2026, 3, 15).millisecondsSinceEpoch;

        // 1. AL-30 (principal 6.00, fee 0.03, 6 periods, perPeriod, halfUp2, firstPeriod):
        //    Period 1 baseline is principal 1.00 (100) + fee -0.02 (-2); Periods 2..6 are 1.00 + 0.01 (1).
        //    Editing Period 1's principal to 1.20 (120) and planned date while keeping its untouched
        //    -0.02 fee MUST succeed without fabricating a fee override or crashing!
        final al30Ov = applyInstallmentPeriodOverride(
          installmentId: 30,
          principalMinor: m(600),
          periods: 6,
          chargeMinor: m(3),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.firstPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[],
          extra: InstallmentExtra(),
          period: 1,
          newPrincipalMinor: m(120),
          newFeeMinor: m(-2),
          newPlannedDateMs: DateTime(2026, 3, 20).millisecondsSinceEpoch,
        );
        expect(al30Ov.schedule[0].principalMinor, m(120));
        expect(al30Ov.schedule[0].feeMinor, m(-2));
        expect(al30Ov.schedule[0].isFeeOverridden, isFalse);
        expect(al30Ov.schedule[5].principalMinor, m(80));
        expect(al30Ov.schedule[5].feeMinor, m(1));
        expect(al30Ov.extra.periodOverrides[1]!.feeMinor, isNull);

        // Trying to manually change Period 1's fee to a DIFFERENT negative value (-0.01) is rejected!
        expect(
          () => applyInstallmentPeriodOverride(
            installmentId: 30,
            principalMinor: m(600),
            periods: 6,
            chargeMinor: m(3),
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.firstPeriod,
            startDateMs: startMs,
            creditedPeriods: const <int>[],
            extra: InstallmentExtra(),
            period: 1,
            newPrincipalMinor: m(100),
            newFeeMinor: m(-1),
            newPlannedDateMs: startMs,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.message,
              'message',
              contains('不能为负数'),
            ),
          ),
        );

        // Single-period reset on AL-30 Period 1 restores principal 1.00 & date while keeping -0.02 fee, clearing ov!
        final al30Reset = resetSingleInstallmentPeriodOverride(
          installmentId: 30,
          principalMinor: m(600),
          periods: 6,
          chargeMinor: m(3),
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.firstPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[],
          extra: al30Ov.extra,
          period: 1,
        );
        expect(al30Reset.extra.encode(), isNull);
        expect(al30Reset.schedule[0].principalMinor, m(100));
        expect(al30Reset.schedule[0].feeMinor, m(-2));

        // 2. AL-29 (principal 0.03, fee 0, 6 periods, halfUp2, lastPeriod -> P1..P5 = 0.01, P6 = -0.02):
        //    When P1..P5 are posted (`credited = [1,2,3,4,5]`), Period 6 is the sole unlocked period.
        //    Date-only override and single-period date reset on Period 6 MUST both succeed!
        final p6NewDateMs = DateTime(2026, 8, 22).millisecondsSinceEpoch;
        final al29DateOv = applyInstallmentPeriodOverride(
          installmentId: 29,
          principalMinor: m(3),
          periods: 6,
          chargeMinor: BigInt.zero,
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[1, 2, 3, 4, 5],
          extra: InstallmentExtra(),
          period: 6,
          newPrincipalMinor: m(-2),
          newFeeMinor: BigInt.zero,
          newPlannedDateMs: p6NewDateMs,
          currentNextPeriod: 6,
        );
        expect(al29DateOv.schedule[5].plannedDateMs, p6NewDateMs);
        expect(al29DateOv.schedule[5].principalMinor, m(-2));
        expect(al29DateOv.extra.periodOverrides[6]!.principalMinor, isNull);

        final al29DateReset = resetSingleInstallmentPeriodOverride(
          installmentId: 29,
          principalMinor: m(3),
          periods: 6,
          chargeMinor: BigInt.zero,
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp2,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[1, 2, 3, 4, 5],
          extra: al29DateOv.extra,
          period: 6,
          currentNextPeriod: 6,
        );
        expect(al29DateReset.extra.encode(), isNull);

        // 3. HALF_UP0 (principal 9.00 / 6 periods -> P1..P5 = 2.00, P6 = -1.00):
        //    Override P5 to 1.00 (P6 absorbs +1.00 -> 0.00): single-period reset on P6 rejects cleanly
        //    directing to `全部恢复默认`, and `resetAllUncreditedInstallmentOverrides` with P1 posted at 2.10
        //    falls back to `_reallocateNonNegativePool` (`floor2`) so every unlocked period stays >= 0!
        final hu0Ov = applyInstallmentPeriodOverride(
          installmentId: 31,
          principalMinor: m(900),
          periods: 6,
          chargeMinor: BigInt.zero,
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp0,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[],
          extra: InstallmentExtra(),
          period: 5,
          newPrincipalMinor: m(100),
          newFeeMinor: BigInt.zero,
          newPlannedDateMs: DateTime(2026, 7, 15).millisecondsSinceEpoch,
        );
        expect(hu0Ov.schedule[5].principalMinor, BigInt.zero);
        expect(
          () => resetSingleInstallmentPeriodOverride(
            installmentId: 31,
            principalMinor: m(900),
            periods: 6,
            chargeMinor: BigInt.zero,
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp0,
            remainderIn: InstallmentRemainderIn.lastPeriod,
            startDateMs: startMs,
            creditedPeriods: const <int>[],
            extra: hu0Ov.extra,
            period: 6,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.message,
              'message',
              contains('全部恢复默认'),
            ),
          ),
        );

        final hu0OvP1 = applyInstallmentPeriodOverride(
          installmentId: 31,
          principalMinor: m(900),
          periods: 6,
          chargeMinor: BigInt.zero,
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp0,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[],
          extra: hu0Ov.extra,
          period: 1,
          newPrincipalMinor: m(
            140,
          ), // remP after P1 posted = 760 across 5 periods -> halfUp0 would yield -40 on P6, so falls back to floor2 (152 each)!
          newFeeMinor: BigInt.zero,
          newPlannedDateMs: startMs,
        );
        final hu0ResetAll = resetAllUncreditedInstallmentOverrides(
          installmentId: 31,
          principalMinor: m(900),
          periods: 6,
          chargeMinor: BigInt.zero,
          chargeWay: InstallmentChargeWay.perPeriod,
          calWay: InstallmentCalWay.halfUp0,
          remainderIn: InstallmentRemainderIn.lastPeriod,
          startDateMs: startMs,
          creditedPeriods: const <int>[1],
          extra: hu0OvP1.extra,
          currentNextPeriod: 2,
        );
        expect(
          hu0ResetAll.schedule.map((s) => s.principalMinor).toList(),
          <BigInt>[m(140), m(152), m(152), m(152), m(152), m(152)],
        );

        // 4. Cross-timezone DataHealth monotonicity:
        //    Construct an installment created in a timezone 4 hours EAST of the test host's local timezone
        //    (when host offset <= +10h; otherwise 4 hours WEST) starting on 2026-03-01 00:00 in creator TZ
        //    with Period 1 legally overridden to 2026-03-31 00:00 (<= Period 2's 2026-04-01 in creator TZ).
        //    In the host's local TZ (4h earlier), start_date is 2026-02-28 20:00 -> Period 2 default is 2026-03-28,
        //    while Period 1 override is 2026-03-30 (<-> local schedule appears inverted: Mar 30 > Mar 28),
        //    yet evaluateDataHealth MUST recognize it is valid in the creator's UTC offset and report 0 errors!
        final hostOffsetMin = DateTime(2026, 3, 15).timeZoneOffset.inMinutes;
        if (hostOffsetMin <= 600) {
          final creatorOffsetMs = (hostOffsetMin + 240) * 60000;
          final tzStartMs =
              DateTime.utc(2026, 3, 1).millisecondsSinceEpoch - creatorOffsetMs;
          final tzOvP1Ms =
              DateTime.utc(2026, 3, 31).millisecondsSinceEpoch -
              creatorOffsetMs;
          final tzExtra = InstallmentExtra()
            ..periodOverrides = <int, InstallmentPeriodOverride>{
              1: InstallmentPeriodOverride(plannedDateMs: tzOvP1Ms),
            };
          final localSched = buildInstallmentSchedule(
            installmentId: 99,
            principalMinor: m(20000),
            periods: 2,
            chargeMinor: BigInt.zero,
            chargeWay: InstallmentChargeWay.perPeriod,
            calWay: InstallmentCalWay.halfUp2,
            remainderIn: InstallmentRemainderIn.lastPeriod,
            startDateMs: tzStartMs,
            extra: tzExtra,
          );
          expect(
            localSched[1].plannedDateMs < localSched[0].plannedDateMs,
            isTrue,
          );
          final tzHealth = evaluateDataHealth(
            books: const [HealthBookRow(id: 1, name: '默认账本')],
            assets: <HealthAssetRow>[
              HealthAssetRow(
                id: 1,
                name: '储蓄卡',
                type: AssetType.normal,
                status: AssetStatus.active,
                balanceMinor: m(100000),
                initMoneyMinor: m(100000),
                currency: 'CNY',
              ),
            ],
            categories: const [],
            tags: const [],
            tagRecords: const [],
            records: const [],
            installments: <HealthInstallmentRow>[
              HealthInstallmentRow(
                id: 99,
                name: '跨时区分期',
                assetId: 1,
                principalMinor: m(20000),
                periods: 2,
                chargeMinor: BigInt.zero,
                chargeWay: InstallmentChargeWay.perPeriod,
                remainderIn: InstallmentRemainderIn.lastPeriod,
                calWay: InstallmentCalWay.halfUp2,
                startDate: tzStartMs,
                nextPeriod: 1,
                exi: tzExtra.encode(),
              ),
            ],
            rates: RateTable(const {'CNY': '1'}),
            nowMs: tzStartMs + 1000,
          );
          expect(tzHealth.isHealthy, isTrue, reason: '${tzHealth.issues}');
        }
      },
    );
  });
}
