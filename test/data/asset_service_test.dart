import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/credit_cycle.dart';
import 'package:tallyisle/features/assets/credit_providers.dart';

Money m(String s) => Money.parse(s);

void main() {
  late AppDatabase db;
  late LedgerService ledger;
  var n = 0;
  String cmd() => 'asset-cmd-${n++}';

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    ledger = LedgerService(db);
  });
  tearDown(() => db.close());

  Future<Asset> load(int id) =>
      (db.select(db.assets)..where((t) => t.id.equals(id))).getSingle();

  test(
    'credit card stores limit in init_money and debt as negative balance',
    () async {
      final info = CreditInfo()
        ..billDay = 10
        ..repaymentDay = 28
        ..billDayCounted = true;
      final id = await ledger.createAsset(
        commandId: cmd(),
        name: '招行信用卡',
        initial: -m('1500.00'),
        type: AssetType.credit,
        limit: m('20000.00'),
        creditInfo: info.encode(),
        currency: ' usd ',
      );
      final a = await load(id);
      expect(a.type, AssetType.credit);
      expect(a.balanceMinor, BigInt.from(-150000));
      expect(a.initMoneyMinor, BigInt.from(2000000));
      expect(a.currency, 'USD');
      final parsed = CreditInfo.parse(a.creditInfo);
      expect(parsed.billDay, 10);
      expect(parsed.repaymentDay, 28);
      expect(parsed.repaymentAfterBillDay, isFalse);
      expect(parsed.billDayCounted, isTrue);
    },
  );

  test('updateAsset edits properties but never the balance', () async {
    final id = await ledger.createAsset(
      commandId: cmd(),
      name: '现金',
      initial: m('100.00'),
    );
    await ledger.updateAsset(
      commandId: cmd(),
      assetId: id,
      name: '钱包',
      remark: '日常',
      countedInNetWorth: false,
    );
    final a = await load(id);
    expect(a.name, '钱包');
    expect(a.remark, '日常');
    expect(a.isEffectiveAsset, 0);
    expect(a.balanceMinor, BigInt.from(10000));
    expect(a.initMoneyMinor, BigInt.from(10000));
  });

  test('status changes and delete is refused once bills exist', () async {
    final id = await ledger.createAsset(
      commandId: cmd(),
      name: '现金',
      initial: m('100.00'),
    );
    await ledger.setAssetStatus(
      commandId: cmd(),
      assetId: id,
      status: AssetStatus.hidden,
    );
    expect((await load(id)).status, AssetStatus.hidden);

    await ledger.adjustBalance(
      commandId: cmd(),
      assetId: id,
      target: m('90.00'),
      bookId: 1,
    );
    await expectLater(
      ledger.deleteAsset(commandId: cmd(), assetId: id),
      throwsA(isA<Failure>()),
    );

    final unused = await ledger.createAsset(
      commandId: cmd(),
      name: '空账户',
      initial: m('0.00'),
    );
    await ledger.deleteAsset(commandId: cmd(), assetId: unused);
    expect(
      await (db.select(
        db.assets,
      )..where((t) => t.id.equals(unused))).getSingleOrNull(),
      isNull,
    );
  });

  test('asset JSON keeps unknown keys and sums active temporary limits', () {
    final info = CreditInfo.parse('{"bill_day":-2,"x_future":1}')
      ..repaymentDay = 5;
    expect(info.billDay, endOfMonthDay);
    expect(info.encode(), contains('"x_future":1'));

    final extra = AssetExtra()
      ..tempAmounts = [
        TempAmount(amount: BigInt.from(100000), deadline: 2000),
        TempAmount(amount: BigInt.from(50000), deadline: 500),
      ];
    expect(extra.activeTempAmount(1000), BigInt.from(100000));
    expect(() => CreditInfo.parse('[1]'), throwsA(isA<Failure>()));
  });

  test(
    'LedgerService enforces shared-limit topology, blocks archiving active primary card, cascades delete cleanup, and validates alloc_mode/ann_fee',
    () async {
      final baseInfo = CreditInfo()
        ..billDay = 10
        ..repaymentDay = 25
        ..billDayCounted = true;

      final cashId = await ledger.createAsset(
        commandId: cmd(),
        name: '储蓄卡',
        initial: m('1000.00'),
      );
      final primaryId = await ledger.createAsset(
        commandId: cmd(),
        name: '主卡-经典白',
        type: AssetType.credit,
        limit: m('50000.00'),
        initial: m('0.00'),
        creditInfo: baseInfo.encode(),
      );
      final archivedPrimaryId = await ledger.createAsset(
        commandId: cmd(),
        name: '已隐藏卡',
        type: AssetType.credit,
        limit: m('10000.00'),
        initial: m('0.00'),
        creditInfo: baseInfo.encode(),
      );
      await ledger.setAssetStatus(
        commandId: cmd(),
        assetId: archivedPrimaryId,
        status: AssetStatus.hidden,
      );

      // 1. Reject binding to non-credit account
      await expectLater(
        ledger.createAsset(
          commandId: cmd(),
          name: '误绑储蓄卡',
          type: AssetType.credit,
          limit: m('0.00'),
          initial: m('0.00'),
          creditInfo: (CreditInfo.parse(
            baseInfo.encode(),
          )..sharedLimitAssetId = cashId).encode(),
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // 2. Reject newly binding to archived primary card
      await expectLater(
        ledger.createAsset(
          commandId: cmd(),
          name: '误绑隐藏主卡',
          type: AssetType.credit,
          limit: m('0.00'),
          initial: m('0.00'),
          creditInfo: (CreditInfo.parse(
            baseInfo.encode(),
          )..sharedLimitAssetId = archivedPrimaryId).encode(),
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // 3. Reject self-bind on updateAsset
      await expectLater(
        ledger.updateAsset(
          commandId: cmd(),
          assetId: primaryId,
          name: '主卡-经典白',
          countedInNetWorth: true,
          creditInfo: (CreditInfo.parse(
            baseInfo.encode(),
          )..sharedLimitAssetId = primaryId).encode(),
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // 4. Create valid supplementary card bound to primaryId (with FIFO & annual fee)
      final subInfo = CreditInfo.parse(baseInfo.encode())
        ..sharedLimitAssetId = primaryId
        ..allocationMode = CreditDebtAllocationMode.fifo;
      final subExtra = AssetExtra()
        ..annualFee = AnnualFeeConfig(
          rule: AnnualFeeWaiverRule.count,
          feeMinor: BigInt.from(30000),
          targetCount: 6,
        );
      final subId = await ledger.createAsset(
        commandId: cmd(),
        name: '附属卡-全币种',
        type: AssetType.credit,
        limit: m('0.00'),
        initial: m('0.00'),
        currency: 'USD',
        creditInfo: subInfo.encode(),
        extraInfo: subExtra.encode(),
      );

      // 5. Reject mutual cycle (primaryId -> subId) and 2-level nesting (third -> subId)
      await expectLater(
        ledger.updateAsset(
          commandId: cmd(),
          assetId: primaryId,
          name: '主卡-经典白',
          countedInNetWorth: true,
          creditInfo: (CreditInfo.parse(
            baseInfo.encode(),
          )..sharedLimitAssetId = subId).encode(),
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );
      await expectLater(
        ledger.createAsset(
          commandId: cmd(),
          name: '二级嵌套卡',
          type: AssetType.credit,
          limit: m('0.00'),
          initial: m('0.00'),
          creditInfo: (CreditInfo.parse(
            baseInfo.encode(),
          )..sharedLimitAssetId = subId).encode(),
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // 6. Reject corrupt alloc_mode or ann_fee on updateAsset
      await expectLater(
        ledger.updateAsset(
          commandId: cmd(),
          assetId: primaryId,
          name: '主卡-经典白',
          countedInNetWorth: true,
          creditInfo: '{"bill_day":10,"repayment_day":25,"alloc_mode":"bad"}',
        ),
        throwsA(isA<Failure>()),
      );
      await expectLater(
        ledger.updateAsset(
          commandId: cmd(),
          assetId: primaryId,
          name: '主卡-经典白',
          countedInNetWorth: true,
          extraInfo: '{"ann_fee":{"rule":"count","cnt":0,"fee":"100"}}',
        ),
        throwsA(isA<Failure>()),
      );

      // 7. Block archiving (hidden / settled) primaryId while subId is active
      for (final targetStatus in [AssetStatus.hidden, AssetStatus.settled]) {
        await expectLater(
          ledger.setAssetStatus(
            commandId: cmd(),
            assetId: primaryId,
            status: targetStatus,
          ),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.validation)
                .having((f) => f.message, 'message', contains('附属卡')),
          ),
        );
      }

      // Archiving supplementary card first allows archiving primary card
      await ledger.setAssetStatus(
        commandId: cmd(),
        assetId: subId,
        status: AssetStatus.hidden,
      );
      await ledger.setAssetStatus(
        commandId: cmd(),
        assetId: primaryId,
        status: AssetStatus.hidden,
      );
      expect((await load(primaryId)).status, AssetStatus.hidden);

      // Symmetric guard: block reactivating supplementary card while primary card is still hidden/settled!
      await expectLater(
        ledger.setAssetStatus(
          commandId: cmd(),
          assetId: subId,
          status: AssetStatus.active,
        ),
        throwsA(
          isA<Failure>()
              .having((f) => f.code, 'code', FailureCode.validation)
              .having((f) => f.message, 'message', contains('主卡')),
        ),
      );
      await ledger.setAssetStatus(
        commandId: cmd(),
        assetId: primaryId,
        status: AssetStatus.settled,
      );
      await expectLater(
        ledger.setAssetStatus(
          commandId: cmd(),
          assetId: subId,
          status: AssetStatus.active,
        ),
        throwsA(
          isA<Failure>()
              .having((f) => f.code, 'code', FailureCode.validation)
              .having((f) => f.message, 'message', contains('主卡')),
        ),
      );

      // Restore both (primary first, then supplementary), then delete unused primaryId -> cascades clearing subId.share_amt_asset!
      await ledger.setAssetStatus(
        commandId: cmd(),
        assetId: primaryId,
        status: AssetStatus.active,
      );
      await ledger.setAssetStatus(
        commandId: cmd(),
        assetId: subId,
        status: AssetStatus.active,
      );
      await ledger.deleteAsset(commandId: cmd(), assetId: primaryId);
      expect(
        CreditInfo.parse((await load(subId)).creditInfo).sharedLimitAssetId,
        isNull,
      );
    },
  );

  test(
    'multi-currency USD FIFO credit card receiving cross-currency CNY repayment transfer with non-zero discount_minor preserves cent-exact conservation',
    () async {
      await CurrencyService(db).saveCurrency(
        commandId: cmd(),
        code: 'USD',
        name: '美元',
        symbol: r'$',
        price: '7.20',
      );
      final cnyBankId = await ledger.createAsset(
        commandId: cmd(),
        name: '人民币储蓄卡',
        initial: m('10000.00'),
      );
      final fifoInfo = CreditInfo()
        ..billDay = 10
        ..repaymentDay = 25
        ..billDayCounted = true
        ..allocationMode = CreditDebtAllocationMode.fifo;
      final usdCardId = await ledger.createAsset(
        commandId: cmd(),
        name: '美元FIFO信用卡',
        type: AssetType.credit,
        currency: 'USD',
        limit: m('5000.00'),
        initial: m('0.00'),
        creditInfo: fifoInfo.encode(),
      );

      // Period 4 (03-11..04-10, issued): swipe $100.00 USD
      await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          bookId: 1,
          type: RecordType.expense,
          money: m('100.00'),
          assetId: usdCardId,
          categoryId: 1,
          recordTime: DateTime(2026, 3, 20, 12).millisecondsSinceEpoch,
          remark: 'Period 4 USD swipe',
        ),
      );
      // Period 5 (04-11..05-10, unissued): swipe $60.00 USD
      await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          bookId: 1,
          type: RecordType.expense,
          money: m('60.00'),
          assetId: usdCardId,
          categoryId: 1,
          recordTime: DateTime(2026, 4, 15, 12).millisecondsSinceEpoch,
          remark: 'Period 5 USD swipe',
        ),
      );
      // Cross-currency repayment from CNY bank -> USD card:
      // actualOut = 700.00 CNY + discount = 20.00 CNY -> grossOut = 720.00 CNY == $100.00 USD!
      await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          bookId: 1,
          type: RecordType.transfer,
          money: m('700.00'),
          discount: m('20.00'),
          fromAssetId: cnyBankId,
          toAssetId: usdCardId,
          recordTime: DateTime(2026, 4, 18, 12).millisecondsSinceEpoch,
          remark: 'CNY discounted FX repayment',
        ),
      );

      final updatedCard = await load(usdCardId);
      // -$100 - $60 + $100 = -$60.00 (-6000 minor)
      expect(updatedCard.balanceMinor, BigInt.from(-6000));

      final rawRows = await db.select(db.records).get();
      final mapped = rawRows.map(toCreditCardRecord).toList(growable: false);
      var effectsSum = BigInt.zero;
      for (final r in mapped) {
        effectsSum += r.forwardBalanceDeltaForCard(usdCardId);
      }
      expect(effectsSum, updatedCard.balanceMinor);

      final today = DateTime(2026, 4, 20);
      final allocated = allocateAllCreditStatements(
        creditInfo: fifoInfo,
        cardBalanceMinor: updatedCard.balanceMinor,
        records: mapped,
        cardId: usdCardId,
        today: today,
        cardCreateDateMs: updatedCard.createDate,
      );
      var totalRemaining = BigInt.zero;
      for (final item in allocated) {
        expect(item.repaidAmount + item.remainingAmount, item.statementAmount);
        totalRemaining += item.remainingAmount;
      }
      expect(totalRemaining, BigInt.from(6000));

      // Period 4 ($100 issued) is 100% paid off by FIFO; Period 5 ($60 unissued) retains $60 remaining!
      final p4 = allocated.singleWhere(
        (i) => i.period.year == 2026 && i.period.periodIndex == 4,
      );
      final p5 = allocated.singleWhere(
        (i) => i.period.year == 2026 && i.period.periodIndex == 5,
      );
      expect(p4.repaidAmount, BigInt.from(10000));
      expect(p4.remainingAmount, BigInt.zero);
      expect(p5.repaidAmount, BigInt.zero);
      expect(p5.remainingAmount, BigInt.from(6000));
    },
  );

  test(
    'LedgerService.updateSharedLimitMembers and createAsset/updateAsset sharedMemberAssetIds handle binding, rebinding, full unbinding, field preservation, and idempotency atomically',
    () async {
      final baseCi = CreditInfo()
        ..billDay = 12
        ..repaymentDay = 26
        ..billDayCounted = true;

      final sub1Id = await ledger.createAsset(
        commandId: cmd(),
        name: '独立卡A',
        type: AssetType.credit,
        limit: m('15000.00'),
        initial: -m('300.00'),
        creditInfo: (CreditInfo.parse(
          baseCi.encode(),
        )..allocationMode = CreditDebtAllocationMode.fifo).encode(),
      );
      final sub2Id = await ledger.createAsset(
        commandId: cmd(),
        name: '独立卡B',
        type: AssetType.credit,
        currency: 'USD',
        limit: m('2000.00'),
        initial: -m('50.00'),
        creditInfo: baseCi.encode(),
      );
      final otherPrimaryId = await ledger.createAsset(
        commandId: cmd(),
        name: '他行主卡',
        type: AssetType.credit,
        limit: m('30000.00'),
        initial: m('0.00'),
        creditInfo: baseCi.encode(),
      );

      // 1. createAsset with sharedMemberAssetIds atomically binds sub1Id
      final primaryId = await ledger.createAsset(
        commandId: cmd(),
        name: '主卡-旗舰',
        type: AssetType.credit,
        limit: m('50000.00'),
        initial: -m('1000.00'),
        creditInfo: baseCi.encode(),
        sharedMemberAssetIds: {sub1Id},
      );
      expect(
        CreditInfo.parse((await load(sub1Id)).creditInfo).sharedLimitAssetId,
        primaryId,
      );
      expect((await load(sub1Id)).balanceMinor, BigInt.from(-30000));
      expect((await load(sub1Id)).initMoneyMinor, BigInt.from(1500000));

      // 2. updateSharedLimitMembers rebinds {sub2Id} (unbinding sub1Id) with idempotency
      final rebindCmdId = cmd();
      await ledger.updateSharedLimitMembers(
        commandId: rebindCmdId,
        primaryAssetId: primaryId,
        memberAssetIds: {sub2Id},
      );
      // Idempotent replay succeeds
      await ledger.updateSharedLimitMembers(
        commandId: rebindCmdId,
        primaryAssetId: primaryId,
        memberAssetIds: {sub2Id},
      );
      // Conflicting payload under same commandId throws conflict
      await expectLater(
        ledger.updateSharedLimitMembers(
          commandId: rebindCmdId,
          primaryAssetId: primaryId,
          memberAssetIds: {sub1Id},
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.conflict),
        ),
      );

      final unboundSub1 = await load(sub1Id);
      final unboundCi1 = CreditInfo.parse(unboundSub1.creditInfo);
      expect(unboundCi1.sharedLimitAssetId, isNull);
      // Unbinding preserves balance, initMoneyMinor, bill/repay days, and alloc_mode!
      expect(unboundSub1.balanceMinor, BigInt.from(-30000));
      expect(unboundSub1.initMoneyMinor, BigInt.from(1500000));
      expect(unboundCi1.billDay, 12);
      expect(unboundCi1.repaymentDay, 26);
      expect(unboundCi1.allocationMode, CreditDebtAllocationMode.fifo);

      final boundSub2 = await load(sub2Id);
      expect(
        CreditInfo.parse(boundSub2.creditInfo).sharedLimitAssetId,
        primaryId,
      );
      expect(boundSub2.balanceMinor, BigInt.from(-5000));

      // 3. updateAsset with sharedMemberAssetIds = {} AND switching to supplementary of otherPrimaryId works atomically
      await ledger.updateAsset(
        commandId: cmd(),
        assetId: primaryId,
        name: '主卡-旗舰',
        countedInNetWorth: true,
        creditInfo: (CreditInfo.parse(
          baseCi.encode(),
        )..sharedLimitAssetId = otherPrimaryId).encode(),
        sharedMemberAssetIds: const <int>{},
      );
      expect(
        CreditInfo.parse((await load(sub2Id)).creditInfo).sharedLimitAssetId,
        isNull,
      );
      expect(
        CreditInfo.parse((await load(primaryId)).creditInfo).sharedLimitAssetId,
        otherPrimaryId,
      );

      // 4. Reject updateSharedLimitMembers on supplementary card
      await expectLater(
        ledger.updateSharedLimitMembers(
          commandId: cmd(),
          primaryAssetId: primaryId,
          memberAssetIds: {sub1Id},
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );

      // 5. Full unbind from otherPrimaryId dissolves pool cleanly
      await ledger.updateSharedLimitMembers(
        commandId: cmd(),
        primaryAssetId: otherPrimaryId,
        memberAssetIds: const <int>{},
      );
      expect(
        CreditInfo.parse((await load(primaryId)).creditInfo).sharedLimitAssetId,
        isNull,
      );

      // 6. createAsset rolls back completely if sharedMemberAssetIds fails validation
      final countBefore = (await db.select(db.assets).get()).length;
      await expectLater(
        ledger.createAsset(
          commandId: cmd(),
          name: '回滚测试卡',
          type: AssetType.credit,
          limit: m('10000.00'),
          initial: m('0.00'),
          creditInfo: baseCi.encode(),
          sharedMemberAssetIds: const {999999},
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.validation),
        ),
      );
      expect((await db.select(db.assets).get()).length, countBefore);
    },
  );
}
