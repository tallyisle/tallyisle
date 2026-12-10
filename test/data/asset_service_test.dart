import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart';
import 'package:tallyisle/domain/model/codes.dart';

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

      // Restore both, then delete unused primaryId -> cascades clearing subId.share_amt_asset!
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
}
