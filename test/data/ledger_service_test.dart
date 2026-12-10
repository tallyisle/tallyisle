import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/catalog/currency_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/deposit/fixed_deposit_service.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/repo/ledger_queries.dart';
import 'package:tallyisle/data/settings/data_health_service.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/fixed_deposit.dart';
import 'package:tallyisle/domain/rules/income_expense.dart';
import 'package:tallyisle/domain/rules/reconciliation.dart';

Money m(String s) => Money.parse(s);

void main() {
  late AppDatabase db;
  late LedgerService ledger;
  late LedgerQueries queries;
  var n = 0;
  String cmd() => 'cmd-${n++}';

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    ledger = LedgerService(db);
    queries = LedgerQueries(db);
  });
  tearDown(() => db.close());

  Future<BigInt> balance(int id) async => (await (db.select(
    db.assets,
  )..where((t) => t.id.equals(id))).getSingle()).balanceMinor;

  Future<int> category(String name) async => (await (db.select(
    db.recordCategories,
  )..where((t) => t.name.equals(name))).getSingle()).id;

  Future<int> account(String name, String initial) =>
      ledger.createAsset(commandId: cmd(), name: name, initial: m(initial));

  test('first run seeds book 1, 16 categories and no accounts', () async {
    final books = await db.select(db.accountBooks).get();
    expect(books.single.id, defaultBookId);
    expect(books.single.name, '日常账本');
    final cats = await db.select(db.recordCategories).get();
    expect(cats.where((c) => c.type == 0), hasLength(12));
    expect(cats.where((c) => c.type == 1), hasLength(4));
    expect(await db.select(db.assets).get(), isEmpty);
    expect(await queries.watchCurrentBookId().first, 1);
  });

  test(
    'docs/modules/core-ledger-flow.md R2, R3, R6: 1000.00 -> expense 85.50 -> edit 100.00 -> delete',
    () async {
      final cash = await account('现金', '1000.00');
      final food = await category('餐饮');
      final id = await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: m('85.50'),
          bookId: 1,
          recordTime: DateTime(2026, 11, 6, 12).millisecondsSinceEpoch,
          categoryId: food,
          assetId: cash,
        ),
      );
      expect(await balance(cash), BigInt.from(91450));

      await ledger.saveRecord(
        commandId: cmd(),
        recordId: id,
        draft: RecordDraft(
          type: RecordType.expense,
          money: m('100.00'),
          bookId: 1,
          recordTime: DateTime(2026, 11, 6, 12).millisecondsSinceEpoch,
          categoryId: food,
          assetId: cash,
        ),
      );
      expect(await balance(cash), BigInt.from(90000));

      await ledger.deleteRecord(commandId: cmd(), recordId: id);
      expect(await balance(cash), BigInt.from(100000));
      expect(await db.select(db.records).get(), isEmpty);
    },
  );

  test(
    'retrying the same command is idempotent; changed payload conflicts',
    () async {
      final cash = await account('现金', '100.00');
      final food = await category('餐饮');
      RecordDraft draft(String amount) => RecordDraft(
        type: RecordType.expense,
        money: m(amount),
        bookId: 1,
        recordTime: 1,
        categoryId: food,
        assetId: cash,
      );
      final a = await ledger.saveRecord(
        commandId: 'same',
        draft: draft('10.00'),
      );
      final b = await ledger.saveRecord(
        commandId: 'same',
        draft: draft('10.00'),
      );
      expect(a, b);
      expect(await balance(cash), BigInt.from(9000));
      await expectLater(
        ledger.saveRecord(commandId: 'same', draft: draft('11.00')),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', FailureCode.conflict),
        ),
      );
    },
  );

  test(
    'transfer with fee writes a type=12 child and balances both sides',
    () async {
      final bank = await account('银行卡', '1000.00');
      final wallet = await account('钱包', '0.00');
      final time = DateTime(2026, 11, 6, 9).millisecondsSinceEpoch;
      final id = await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.transfer,
          money: m('200.00'),
          bookId: 1,
          recordTime: time,
          fromAssetId: bank,
          toAssetId: wallet,
          fee: m('2.00'),
        ),
      );
      expect(await balance(bank), BigInt.from(79800));
      expect(await balance(wallet), BigInt.from(20000));
      final fee = await queries.feeChildOf(id);
      expect(fee, isNotNull);
      expect(fee!.type, RecordType.fee);
      expect(fee.subType, 0);
      expect(fee.assetId, bank);
      expect(fee.recordTime, time + 1);

      // Edit: fee paid by the target, amount 300.
      await ledger.saveRecord(
        commandId: cmd(),
        recordId: id,
        draft: RecordDraft(
          type: RecordType.transfer,
          money: m('300.00'),
          bookId: 1,
          recordTime: time,
          fromAssetId: bank,
          toAssetId: wallet,
          fee: m('1.00'),
          feeFromTarget: true,
        ),
      );
      expect(await balance(bank), BigInt.from(70000));
      expect(await balance(wallet), BigInt.from(29900));

      // Edit: fee removed -> child deleted.
      await ledger.saveRecord(
        commandId: cmd(),
        recordId: id,
        draft: RecordDraft(
          type: RecordType.transfer,
          money: m('300.00'),
          bookId: 1,
          recordTime: time,
          fromAssetId: bank,
          toAssetId: wallet,
        ),
      );
      expect(await queries.feeChildOf(id), isNull);
      expect(await balance(wallet), BigInt.from(30000));

      await ledger.deleteRecord(commandId: cmd(), recordId: id);
      expect(await balance(bank), BigInt.from(100000));
      expect(await balance(wallet), BigInt.zero);
    },
  );

  test('fee at 23:59:59.999 moves the parent 1 ms earlier', () async {
    final a = await account('A', '10.00');
    final b = await account('B', '0.00');
    final time = DateTime(2026, 11, 6, 23, 59, 59, 999).millisecondsSinceEpoch;
    final id = await ledger.saveRecord(
      commandId: cmd(),
      draft: RecordDraft(
        type: RecordType.transfer,
        money: m('1.00'),
        bookId: 1,
        recordTime: time,
        fromAssetId: a,
        toAssetId: b,
        fee: m('0.10'),
      ),
    );
    final parent = await queries.watchRecord(id).first;
    expect(parent!.recordTime, time - 1);
    expect((await queries.feeChildOf(id))!.recordTime, time);
  });

  test('a failure inside the transaction leaves balances untouched', () async {
    final cash = await account('现金', '50.00');
    await expectLater(
      ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.transfer,
          money: m('10.00'),
          bookId: 1,
          recordTime: 1,
          fromAssetId: cash,
          toAssetId: 999,
        ),
      ),
      throwsA(isA<Failure>()),
    );
    expect(await balance(cash), BigInt.from(5000));
    expect(await db.select(db.records).get(), isEmpty);
  });

  test(
    'adjustBalance writes a type=4 record with the signed difference',
    () async {
      final cash = await account('现金', '100.00');
      await ledger.adjustBalance(
        commandId: cmd(),
        assetId: cash,
        target: m('80.00'),
        bookId: 1,
      );
      expect(await balance(cash), BigInt.from(8000));
      final r = (await db.select(db.records).get()).single;
      expect(r.type, RecordType.balanceAdjust);
      expect(r.fromAssetId, cash);
      expect(r.moneyMinor, BigInt.from(-2000));
    },
  );

  test(
    'period query is closed on both ends and hides type 4 by default',
    () async {
      final cash = await account('现金', '0.00');
      final food = await category('餐饮');
      Future<void> at(DateTime t) => ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: m('1.00'),
          bookId: 1,
          recordTime: t.millisecondsSinceEpoch,
          categoryId: food,
          assetId: cash,
        ),
      );
      await at(DateTime(2026, 11, 1));
      await at(DateTime(2026, 11, 30, 23, 59, 59, 999));
      await at(DateTime(2026, 12, 1));
      await ledger.adjustBalance(
        commandId: cmd(),
        assetId: cash,
        target: m('5.00'),
        bookId: 1,
      );
      final rows = await queries
          .watchRecords(
            1,
            DateTime(2026, 11).millisecondsSinceEpoch,
            DateTime(2026, 11, 30, 23, 59, 59, 999).millisecondsSinceEpoch,
          )
          .first;
      expect(rows, hasLength(2));
    },
  );

  test('money columns are stored as SQLite integers', () async {
    await account('现金', '12.34');
    final row = await db
        .customSelect(
          'SELECT typeof(balance_minor) AS t, balance_minor AS v FROM asset',
        )
        .getSingle();
    expect(row.read<String>('t'), 'integer');
    expect(row.read<int>('v'), 1234);
  });

  test('used_times increments on create and edit only', () async {
    final cash = await account('现金', '10.00');
    final food = await category('餐饮');
    RecordDraft d() => RecordDraft(
      type: 0,
      money: m('1.00'),
      bookId: 1,
      recordTime: 1,
      categoryId: food,
      assetId: cash,
    );
    final id = await ledger.saveRecord(commandId: cmd(), draft: d());
    await ledger.saveRecord(commandId: cmd(), recordId: id, draft: d());
    await ledger.deleteRecord(commandId: cmd(), recordId: id);
    final asset = await (db.select(
      db.assets,
    )..where((t) => t.id.equals(cash))).getSingle();
    expect(asset.usedTimes, 2);
    expect(asset.createDate, isNonZero);
    expect(const Constant(1), isNotNull);
  });

  group('refunds and reimbursements', () {
    test('refund adds money back, links both ways, nets home stats', () async {
      final cash = await account('现金', '500.00');
      final food = await category('餐饮');
      final id = await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.expense,
          money: m('200.00'),
          bookId: 1,
          recordTime: 1000,
          categoryId: food,
          assetId: cash,
        ),
      );
      final refundId = await ledger.addRefund(
        commandId: cmd(),
        originId: id,
        amount: m('60.00'),
        assetId: cash,
        recordTime: 2000,
      );
      expect(await balance(cash), BigInt.from(36000));
      final child = (await queries.watchRecord(refundId).first)!;
      expect(child.type, RecordType.expense);
      expect(child.moneyMinor, BigInt.from(-6000));
      expect(child.recordCatId, food);
      final rows = await queries.watchRecords(1, 0, 10000).first;
      final s = aggregateIncomeExpense(rows.map(statEntryOf));
      expect(
        s.expense,
        BigInt.from(14000),
      ); // 200 - 60, counted on the original

      // Editing the original keeps the link.
      await ledger.saveRecord(
        commandId: cmd(),
        recordId: id,
        draft: RecordDraft(
          type: RecordType.expense,
          money: m('210.00'),
          bookId: 1,
          recordTime: 1000,
          categoryId: food,
          assetId: cash,
        ),
      );
      final again = await queries.watchRecords(1, 0, 10000).first;
      expect(
        aggregateIncomeExpense(again.map(statEntryOf)).expense,
        BigInt.from(15000),
      );

      // The child cannot be edited through the form.
      await expectLater(
        ledger.saveRecord(
          commandId: cmd(),
          recordId: refundId,
          draft: RecordDraft(
            type: 0,
            money: m('1.00'),
            bookId: 1,
            recordTime: 1,
            categoryId: food,
          ),
        ),
        throwsA(isA<Failure>()),
      );

      // Deleting the child unlinks it and takes the money back out.
      await ledger.deleteRecord(commandId: cmd(), recordId: refundId);
      expect(await balance(cash), BigInt.from(29000));
      final origin = (await queries.watchRecord(id).first)!;
      expect(RecordRelations.parse(origin.relInfo).refunds, isNull);
    });

    test('deleting the original cascades its refunds', () async {
      final cash = await account('现金', '100.00');
      final food = await category('餐饮');
      final id = await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: 0,
          money: m('50.00'),
          bookId: 1,
          recordTime: 1,
          categoryId: food,
          assetId: cash,
        ),
      );
      await ledger.addRefund(
        commandId: cmd(),
        originId: id,
        amount: m('20.00'),
        assetId: cash,
        recordTime: 2,
      );
      expect(await balance(cash), BigInt.from(7000));
      await ledger.deleteRecord(commandId: cmd(), recordId: id);
      expect(await balance(cash), BigInt.from(10000));
      expect(await db.select(db.records).get(), isEmpty);
    });

    test('reimbursable 120: receipt 50 then 70; stats 0 -> 70 -> 0', () async {
      final card = await account('信用卡', '0.00');
      final wallet = await account('钱包', '0.00');
      final food = await category('餐饮');
      final id = await ledger.saveRecord(
        commandId: cmd(),
        draft: RecordDraft(
          type: RecordType.reimbursable,
          money: m('120.00'),
          bookId: 1,
          recordTime: 5000,
          categoryId: food,
          fromAssetId: card,
        ),
      );
      expect(await balance(card), BigInt.from(-12000));
      Future<BigInt> expense() async => aggregateIncomeExpense(
        (await queries.watchRecords(1, 0, 100000).first).map(statEntryOf),
      ).expense;
      expect(await expense(), BigInt.zero);

      final r1 = await ledger.addReimbursement(
        commandId: cmd(),
        originId: id,
        amount: m('50.00'),
        assetId: wallet,
        recordTime: 100,
      );
      expect(await expense(), BigInt.from(7000));
      final receipt = (await queries.watchRecord(r1).first)!;
      expect(receipt.type, RecordType.reimburseReceipt);
      expect(receipt.recordTime, 5001); // clamped after the original
      expect(await balance(wallet), BigInt.from(5000));

      await ledger.addReimbursement(
        commandId: cmd(),
        originId: id,
        amount: m('70.00'),
        assetId: wallet,
        recordTime: 9000,
      );
      expect(await expense(), BigInt.zero);
      expect(await balance(wallet), BigInt.from(12000));

      await ledger.deleteRecord(commandId: cmd(), recordId: id);
      expect(await balance(card), BigInt.zero);
      expect(await balance(wallet), BigInt.zero);
    });
  });

  group('advance bills (type 9 / 16)', () {
    test(
      'pending advance expense is zero-balance memo; partial then full settlement creates expense bills',
      () async {
        final cash = await account('现金', '500.00');
        final food = await category('餐饮');
        final id = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.advanceExpense,
            money: m('120.00'),
            bookId: 1,
            recordTime: 2000,
            categoryId: food,
            assetId: cash,
            remark: '团建预支',
          ),
        );
        expect(await balance(cash), BigInt.from(50000));
        Future<IncomeExpense> summary() async => aggregateIncomeExpense(
          (await queries.watchRecords(1, 0, 100000).first).map(statEntryOf),
        );
        expect((await summary()).expense, BigInt.zero);

        // Partial settlement of 50.00 (finish = false) leaves 70.00 pending.
        final s1 = await ledger.settleAdvance(
          commandId: cmd(),
          originId: id,
          amount: m('50.00'),
          assetId: cash,
          recordTime: 3000,
          finish: false,
        );
        expect(await balance(cash), BigInt.from(45000));
        expect((await summary()).expense, BigInt.from(5000));
        final s1Row = (await queries.watchRecord(s1).first)!;
        expect(s1Row.type, RecordType.expense);
        expect(
          RecordExtra.parse(s1Row.extraInfo).advance?.partialInclude,
          isTrue,
        );
        final afterPartial = (await queries.watchRecord(id).first)!;
        expect(afterPartial.moneyMinor, BigInt.from(7000));
        expect(RecordExtra.parse(afterPartial.extraInfo).advance, isNull);

        // Final settlement of 65.00 (finish = true) marks advance bill settled.
        await ledger.settleAdvance(
          commandId: cmd(),
          originId: id,
          amount: m('65.00'),
          assetId: cash,
          recordTime: 4000,
          finish: true,
        );
        expect(await balance(cash), BigInt.from(38500));
        expect((await summary()).expense, BigInt.from(11500));
        final afterFinish = (await queries.watchRecord(id).first)!;
        final adbi = RecordExtra.parse(afterFinish.extraInfo).advance!;
        expect(adbi.partialInclude, isFalse);
        expect(adbi.advanceDiffMoney, BigInt.from(-500));

        // Settled advance bill cannot be settled or edited again.
        await expectLater(
          ledger.settleAdvance(
            commandId: cmd(),
            originId: id,
            amount: m('10.00'),
            assetId: cash,
            recordTime: 5000,
          ),
          throwsA(isA<Failure>()),
        );
      },
    );

    test(
      'custom recordTime & remark on addRefund (including earlier than origin), addReimbursement, and settleAdvance',
      () async {
        final cash = await account('现金', '1000.00');
        final food = await category('餐饮');
        final marTime = DateTime(2026, 3, 15, 10, 30).millisecondsSinceEpoch;
        final aprTime = DateTime(2026, 4, 2, 18, 0).millisecondsSinceEpoch;

        // 1) Refund dated earlier than origin bill is NOT clamped or blocked
        final expId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: m('300.00'),
            bookId: 1,
            recordTime: aprTime,
            categoryId: food,
            assetId: cash,
            remark: '网购外套',
          ),
        );
        final refundId = await ledger.addRefund(
          commandId: cmd(),
          originId: expId,
          amount: m('50.00'),
          assetId: cash,
          recordTime: marTime,
          remark: '补记3月账期价保退款',
        );
        final refundRow = (await queries.watchRecord(refundId).first)!;
        expect(refundRow.recordTime, marTime);
        expect(refundRow.remark, '补记3月账期价保退款');
        expect(refundRow.moneyMinor, BigInt.from(-5000));

        // 2) Reimbursement with custom future time & remark
        final reimbId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.reimbursable,
            money: m('80.00'),
            bookId: 1,
            recordTime: marTime,
            categoryId: food,
            fromAssetId: cash,
            remark: '打车垫付',
          ),
        );
        final receiptId = await ledger.addReimbursement(
          commandId: cmd(),
          originId: reimbId,
          amount: m('80.00'),
          assetId: cash,
          recordTime: aprTime,
          remark: '4月财务打款',
        );
        final receiptRow = (await queries.watchRecord(receiptId).first)!;
        expect(receiptRow.recordTime, aprTime);
        expect(receiptRow.remark, '4月财务打款');

        // 3) settleAdvance: non-empty remark overrides origin remark; empty/null retains origin remark
        final advId = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.advanceExpense,
            money: m('200.00'),
            bookId: 1,
            recordTime: marTime,
            categoryId: food,
            assetId: cash,
            remark: '出差备用金原备注',
          ),
        );
        final sPartial = await ledger.settleAdvance(
          commandId: cmd(),
          originId: advId,
          amount: m('80.00'),
          assetId: cash,
          recordTime: marTime + 3600000,
          finish: false,
          remark: '首期住宿结算',
        );
        expect((await queries.watchRecord(sPartial).first)!.remark, '首期住宿结算');

        final sFinal = await ledger.settleAdvance(
          commandId: cmd(),
          originId: advId,
          amount: m('120.00'),
          assetId: cash,
          recordTime: aprTime,
          finish: true,
          remark: '   ',
        );
        final sFinalRow = (await queries.watchRecord(sFinal).first)!;
        expect(sFinalRow.recordTime, aprTime);
        expect(sFinalRow.remark, '出差备用金原备注');
      },
    );
  });

  group('discounted transfer & credit card repayment (type 2)', () {
    test(
      'same-currency partial discount, full-waiver coupon, edit/clear discount, cross-currency docs/modules/record-entry.md R4, delete & DataHealth',
      () async {
        await CurrencyService(db).saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        final debit = await account('储蓄卡', '2000.00');
        final credit = await ledger.createAsset(
          commandId: cmd(),
          name: '招行信用卡',
          type: AssetType.credit,
          initial: m('-1200.00'),
          limit: m('30000.00'),
        );

        // 1) Partial discount: gross 1000.00, discount 2.00 -> money=998.00, debit -998, credit +1000
        final tx1 = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.transfer,
            money: m('998.00'),
            discount: m('2.00'),
            bookId: 1,
            recordTime: 10000,
            fromAssetId: debit,
            toAssetId: credit,
            remark: '云闪付还款立减',
          ),
        );
        expect(
          await balance(debit),
          BigInt.from(100200),
        ); // 2000 - 998 = 1002.00
        expect(
          await balance(credit),
          BigInt.from(-20000),
        ); // -1200 + 1000 = -200.00
        final row1 = (await queries.watchRecord(tx1).first)!;
        expect(row1.moneyMinor, BigInt.from(99800));
        expect(row1.discountMinor, BigInt.from(200));
        final snap1 = RecordExtra.parse(row1.extraInfo).currency!;
        expect(snap1.sourceCode, 'CNY');
        expect(snap1.sourceGross, BigInt.from(99800));
        expect(snap1.assetCode, 'CNY');
        expect(snap1.assetNet, BigInt.from(100000));
        expect(snap1.baseAmount, BigInt.from(99800));
        expect(snap1.assetDiscount, BigInt.from(200));
        expect(snap1.baseDiscount, BigInt.from(200));

        // 2) Full-waiver coupon: gross 200.00, discount 200.00 -> money=0.00, debit unchanged, credit +200 -> 0.00!
        final txFree = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.transfer,
            money: m('0.00'),
            discount: m('200.00'),
            bookId: 1,
            recordTime: 20000,
            fromAssetId: debit,
            toAssetId: credit,
            remark: '还款免单券',
          ),
        );
        expect(await balance(debit), BigInt.from(100200));
        expect(await balance(credit), BigInt.zero);
        final rowFree = (await queries.watchRecord(txFree).first)!;
        expect(rowFree.moneyMinor, BigInt.zero);
        expect(rowFree.discountMinor, BigInt.from(20000));
        expect(
          RecordExtra.parse(rowFree.extraInfo).currency!.assetNet,
          BigInt.from(20000),
        );

        // Zero transfer WITHOUT discount is still rejected!
        await expectLater(
          ledger.saveRecord(
            commandId: cmd(),
            draft: RecordDraft(
              type: RecordType.transfer,
              money: m('0.00'),
              bookId: 1,
              recordTime: 25000,
              fromAssetId: debit,
              toAssetId: credit,
            ),
          ),
          throwsA(isA<Failure>()),
        );

        // 3) Edit tx1 to clear discount (gross 1000.00, discount null): debit -2.00 more -> 1000.00, curr cleared to null!
        await ledger.saveRecord(
          commandId: cmd(),
          recordId: tx1,
          draft: RecordDraft(
            type: RecordType.transfer,
            money: m('1000.00'),
            bookId: 1,
            recordTime: 10000,
            fromAssetId: debit,
            toAssetId: credit,
            remark: '取消优惠',
          ),
        );
        expect(await balance(debit), BigInt.from(100000));
        expect(await balance(credit), BigInt.zero);
        final row1Cleared = (await queries.watchRecord(tx1).first)!;
        expect(row1Cleared.discountMinor, isNull);
        expect(RecordExtra.parse(row1Cleared.extraInfo).currency, isNull);

        // 4) Cross-currency discounted transfer + docs/modules/record-entry.md R4 historical bm preservation
        final usdWallet = await ledger.createAsset(
          commandId: cmd(),
          name: '美元钱包',
          currency: 'USD',
          initial: m('500.00'),
        );
        final fxTx = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.transfer,
            money: m('95.00'),
            discount: m('5.00'),
            bookId: 1,
            recordTime: 30000,
            fromAssetId: usdWallet,
            toAssetId: credit,
            extra: RecordExtra()
              ..currency = CurrencySnapshot(
                sourceCode: 'USD',
                sourceGross: BigInt.from(9500),
                assetCode: 'CNY',
                assetNet: BigInt.from(72000),
              ),
          ),
        );
        expect(await balance(usdWallet), BigInt.from(40500)); // 500 - 95
        expect(await balance(credit), BigInt.from(72000)); // 0 + 720
        final fxBefore = RecordExtra.parse(
          (await queries.watchRecord(fxTx).first)!.extraInfo,
        ).currency!;
        expect(fxBefore.baseAmount, BigInt.from(68400)); // 95 * 7.20 = 684.00

        // Update USD rate to 8.00 and edit only remark -> historical bm 684.00 preserved!
        await CurrencyService(db).saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '8.00',
        );
        await ledger.saveRecord(
          commandId: cmd(),
          recordId: fxTx,
          draft: RecordDraft(
            type: RecordType.transfer,
            money: m('95.00'),
            discount: m('5.00'),
            bookId: 1,
            recordTime: 30000,
            fromAssetId: usdWallet,
            toAssetId: credit,
            remark: '仅改备注不漂移',
            extra: RecordExtra()..currency = fxBefore,
          ),
        );
        final fxAfter = RecordExtra.parse(
          (await queries.watchRecord(fxTx).first)!.extraInfo,
        ).currency!;
        expect(fxAfter.baseAmount, BigInt.from(68400));

        // Monthly income/expense stats remain 0
        final stats = aggregateIncomeExpense(
          (await queries.watchRecords(1, 0, 100000).first).map(statEntryOf),
        );
        expect(stats.income, BigInt.zero);
        expect(stats.expense, BigInt.zero);

        // DataHealthService reports 0 errors & 0 warnings
        final health = await DataHealthService(db).checkHealth();
        expect(health.errorCount, 0);
        expect(health.warningCount, 0);

        // Deleting full-waiver & FX transfers reverses both sides cleanly
        await ledger.deleteRecord(commandId: cmd(), recordId: txFree);
        await ledger.deleteRecord(commandId: cmd(), recordId: fxTx);
        expect(await balance(usdWallet), BigInt.from(50000));
        expect(await balance(credit), BigInt.from(-20000));
      },
    );
  });

  group('Standalone balance adjustment edit (core-ledger-flow.md R7)', () {
    test(
      'targetBalance & signedDelta edits, timestamp moves, idempotency, edit->delete equivalence, legacy asset_id normalization & fixed-deposit lock',
      () async {
        await db
            .into(db.tags)
            .insert(TagsCompanion.insert(tagId: 'tag-audit', name: '盘点'));

        final bank = await account('招行储蓄卡', '1000.00');
        final credit = await ledger.createAsset(
          commandId: cmd(),
          name: '招行信用卡',
          type: AssetType.credit,
          initial: m('0.00'),
          limit: m('30000.00'),
        );

        // Timeline on bank:
        // t=1000: expense 100.00 -> 900.00
        // t=2000: adjustBalance to 950.00 (+50.00) -> 950.00
        // t=3000: expense 200.00 -> 750.00
        await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: m('100.00'),
            bookId: defaultBookId,
            recordTime: 1000,
            categoryId: 1,
            assetId: bank,
          ),
        );
        final adjId = (await ledger.adjustBalance(
          commandId: cmd(),
          assetId: bank,
          target: m('950.00'),
          bookId: defaultBookId,
          recordTime: 2000,
          remark: '初次对账',
        ))!;
        final exp2Id = await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: m('200.00'),
            bookId: defaultBookId,
            recordTime: 3000,
            categoryId: 1,
            assetId: bank,
          ),
        );
        expect(await balance(bank), BigInt.from(75000));

        // Reject 0 delta (at t=2000, before-balance is 900.00 -> targetBalance 900.00 yields 0 delta)
        await expectLater(
          ledger.updateBalanceAdjustment(
            commandId: cmd(),
            recordId: adjId,
            mode: BalanceAdjustEditMode.targetBalance,
            targetBalance: m('900.00'),
            recordTime: 2000,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );
        await expectLater(
          ledger.updateBalanceAdjustment(
            commandId: cmd(),
            recordId: adjId,
            mode: BalanceAdjustEditMode.signedDelta,
            signedDelta: m('0.00'),
            recordTime: 2000,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );

        // Reject calling updateBalanceAdjustment on ordinary non-type-4 record
        await expectLater(
          ledger.updateBalanceAdjustment(
            commandId: cmd(),
            recordId: exp2Id,
            mode: BalanceAdjustEditMode.signedDelta,
            signedDelta: m('50.00'),
            recordTime: 3000,
          ),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.validation,
            ),
          ),
        );

        // 1) Edit adjId in targetBalance mode AND move timestamp AFTER t=3000 to t=4000 with target = 1200.00!
        // At t=4000, before-balance (without adjId) is 1000 - 100 - 200 = 700.00 -> newDiff = +500.00!
        const idemCmd = 'idem-upd-adj-1';
        final ret1 = await ledger.updateBalanceAdjustment(
          commandId: idemCmd,
          recordId: adjId,
          mode: BalanceAdjustEditMode.targetBalance,
          targetBalance: m('1200.00'),
          recordTime: 4000,
          remark: '挪到消费后盘点',
          tagIds: const ['tag-audit'],
        );
        // Replay with identical commandId -> strict idempotency, zero double application!
        final ret2 = await ledger.updateBalanceAdjustment(
          commandId: idemCmd,
          recordId: adjId,
          mode: BalanceAdjustEditMode.targetBalance,
          targetBalance: m('1200.00'),
          recordTime: 4000,
          remark: '挪到消费后盘点',
          tagIds: const ['tag-audit'],
        );
        expect(ret1, adjId);
        expect(ret2, adjId);
        expect(await balance(bank), BigInt.from(120000));

        // Replay same commandId with altered payload -> conflict
        await expectLater(
          ledger.updateBalanceAdjustment(
            commandId: idemCmd,
            recordId: adjId,
            mode: BalanceAdjustEditMode.targetBalance,
            targetBalance: m('1300.00'),
            recordTime: 4000,
            remark: '挪到消费后盘点',
            tagIds: const ['tag-audit'],
          ),
          throwsA(
            isA<Failure>().having((f) => f.code, 'code', FailureCode.conflict),
          ),
        );

        final updatedAdj = (await queries.watchRecord(adjId).first)!;
        expect(updatedAdj.moneyMinor, BigInt.from(50000));
        expect(updatedAdj.recordTime, 4000);
        expect(updatedAdj.remark, '挪到消费后盘点');
        expect(updatedAdj.fromAssetId, bank);
        expect(updatedAdj.assetId, noRef);
        final linkedTags = await (db.select(
          db.tagRecords,
        )..where((t) => t.recordId.equals(adjId))).get();
        expect(linkedTags.map((t) => t.tagId).toList(), ['tag-audit']);

        // 2) Edit adjId in signedDelta mode to -80.00 at t=1500 -> bank becomes 700.00 - 80.00 = 620.00;
        //    then delete adjId -> bank returns to exact 700.00 (identical to deleting original adjId directly)!
        await ledger.updateBalanceAdjustment(
          commandId: cmd(),
          recordId: adjId,
          mode: BalanceAdjustEditMode.signedDelta,
          signedDelta: m('-80.00'),
          recordTime: 1500,
          remark: '改为扣减差额',
          tagIds: const <String>[],
        );
        expect(await balance(bank), BigInt.from(62000));
        expect(
          await (db.select(
            db.tagRecords,
          )..where((t) => t.recordId.equals(adjId))).get(),
          isEmpty,
        );

        await ledger.deleteRecord(commandId: cmd(), recordId: adjId);
        expect(await balance(bank), BigInt.from(70000));

        // 3) Credit card standalone adjustment + legacy `asset_id`-only row normalization
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: 'legacy-cc-adj',
                accountBookId: defaultBookId,
                type: RecordType.balanceAdjust,
                moneyMinor: BigInt.from(-20000), // -200.00 debt
                recordTime: 1000,
                assetId: Value(
                  credit,
                ), // legacy assetId instead of fromAssetId!
                fromAssetId: const Value(noRef),
              ),
            );
        await (db.update(db.assets)..where((t) => t.id.equals(credit))).write(
          AssetsCompanion(balanceMinor: Value(BigInt.from(-20000))),
        );
        await ledger.saveRecord(
          commandId: cmd(),
          draft: RecordDraft(
            type: RecordType.expense,
            money: m('50.00'),
            bookId: defaultBookId,
            recordTime: 2000,
            categoryId: 1,
            assetId: credit,
          ),
        );
        expect(await balance(credit), BigInt.from(-25000));

        // Edit legacy-cc-adj at t=1000 to targetBalance -350.00 (debt 350.00) -> current becomes -400.00!
        await ledger.updateBalanceAdjustment(
          commandId: cmd(),
          recordId: 'legacy-cc-adj',
          mode: BalanceAdjustEditMode.targetBalance,
          targetBalance: m('-350.00'),
          recordTime: 1000,
          remark: '补齐历史欠款',
        );
        expect(await balance(credit), BigInt.from(-40000));
        final normCcAdj = (await queries.watchRecord('legacy-cc-adj').first)!;
        expect(normCcAdj.fromAssetId, credit);
        expect(normCcAdj.assetId, noRef);
        expect(normCcAdj.moneyMinor, BigInt.from(-35000));

        // 4) Fixed-deposit Mode B1 linked `adjust_record_id` MUST be locked against updateBalanceAdjustment!
        await FixedDepositService(db).createDeposit(
          commandId: cmd(),
          draft: FixedDepositDraft(
            targetAssetId: bank,
            fromAssetId: noRef,
            updateAssetBalance:
                true, // Mode B1 creates linked type=4 adjust_record_id
            principal: m('5000.00'),
            annualRate: DecimalValue.parse('2.10'),
            periodUnit: DepositPeriodUnit.year,
            periodCount: 1,
            depositDate: 5000,
            bookId: defaultBookId,
          ),
        );
        final bankRow = await (db.select(
          db.assets,
        )..where((t) => t.id.equals(bank))).getSingle();
        final fdItem = decodeFixedDepositList(bankRow.fixedDepositInfo).single;
        expect(fdItem.adjustRecordId, isNotNull);

        await expectLater(
          ledger.updateBalanceAdjustment(
            commandId: cmd(),
            recordId: fdItem.adjustRecordId!,
            mode: BalanceAdjustEditMode.signedDelta,
            signedDelta: m('6000.00'),
            recordTime: 5000,
          ),
          throwsA(isA<Failure>()),
        );

        final health = await DataHealthService(db).checkHealth();
        expect(health.errorCount, 0);
        expect(health.warningCount, 0);
      },
    );

    test(
      'Foreign-currency balanceAdjust: non-amount edit preserves historical curr.bm while amount edit recomputes signed billSnapshot and preserves loc/raw',
      () async {
        await CurrencyService(db).saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '7.20',
        );
        final usdAcc = await ledger.createAsset(
          commandId: cmd(),
          name: '美元账户',
          currency: 'USD',
          initial: Money.parse('100.00', currency: 'USD'),
        );

        // Adjust USD account from 100.00 -> 150.00 (+50.00 USD; bm = +360.00 CNY at 7.20)
        final usdAdjId = (await ledger.adjustBalance(
          commandId: cmd(),
          assetId: usdAcc,
          target: Money.parse('150.00', currency: 'USD'),
          bookId: defaultBookId,
          recordTime: 1000,
          remark: '初始外币平账',
        ))!;

        // Attach `loc` & unknown custom key into extra_info to verify lossless preservation
        final row0 = (await queries.watchRecord(usdAdjId).first)!;
        final ex0 = RecordExtra.parse(row0.extraInfo)
          ..raw['loc'] = <String, Object?>{'address': '上海陆家嘴'}
          ..raw['custom_flag'] = 'keep_me';
        await (db.update(db.records)..where((t) => t.recordId.equals(usdAdjId)))
            .write(RecordsCompanion(extraInfo: Value(ex0.encode())));
        expect(ex0.currency!.baseAmount, BigInt.from(36000));

        // Change USD rate to 8.00 and edit ONLY timestamp & remark (newDiff == +50.00 == oldDiff)
        await CurrencyService(db).saveCurrency(
          commandId: cmd(),
          code: 'USD',
          name: '美元',
          symbol: r'$',
          price: '8.00',
        );
        await ledger.updateBalanceAdjustment(
          commandId: cmd(),
          recordId: usdAdjId,
          mode: BalanceAdjustEditMode.signedDelta,
          signedDelta: Money.parse('50.00', currency: 'USD'),
          recordTime: 2000,
          remark: '仅改时间不漂移汇率',
        );
        final exSameAmt = RecordExtra.parse(
          (await queries.watchRecord(usdAdjId).first)!.extraInfo,
        );
        expect(exSameAmt.currency!.baseAmount, BigInt.from(36000));
        expect((exSameAmt.raw['loc'] as Map?)?['address'], '上海陆家嘴');
        expect(exSameAmt.raw['custom_flag'], 'keep_me');

        // Now change signedDelta to -20.00 USD -> recomputes signed snapshot at 8.00 (-160.00 CNY) & preserves loc/raw!
        await ledger.updateBalanceAdjustment(
          commandId: cmd(),
          recordId: usdAdjId,
          mode: BalanceAdjustEditMode.signedDelta,
          signedDelta: Money.parse('-20.00', currency: 'USD'),
          recordTime: 2500,
          remark: '改为负向平账',
        );
        expect(
          await balance(usdAcc),
          BigInt.from(8000),
        ); // 100.00 - 20.00 = 80.00
        final exNewAmt = RecordExtra.parse(
          (await queries.watchRecord(usdAdjId).first)!.extraInfo,
        );
        expect(exNewAmt.currency!.sourceCode, 'USD');
        expect(exNewAmt.currency!.sourceGross, BigInt.from(-2000));
        expect(exNewAmt.currency!.assetCode, 'USD');
        expect(exNewAmt.currency!.assetNet, BigInt.from(-2000));
        expect(exNewAmt.currency!.baseAmount, BigInt.from(-16000));
        expect((exNewAmt.raw['loc'] as Map?)?['address'], '上海陆家嘴');
        expect(exNewAmt.raw['custom_flag'], 'keep_me');

        // Delete/zero USD exchange rate from `currency`:
        // - Amount-changing edit MUST be rejected cleanly with FailureCode.validation;
        // - Timestamp/remark/tag-only edit (`newDiffMinor == old.moneyMinor`) MUST STILL SUCCEED
        //   using the preserved historical `extra_info.curr`!
        await (db.delete(
          db.currencies,
        )..where((t) => t.code.equals('USD'))).go();

        await expectLater(
          ledger.updateBalanceAdjustment(
            commandId: cmd(),
            recordId: usdAdjId,
            mode: BalanceAdjustEditMode.signedDelta,
            signedDelta: Money.parse('-30.00', currency: 'USD'),
            recordTime: 2600,
            remark: '无汇率改额应拦截',
          ),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.validation)
                .having((f) => f.message, 'message', contains('汇率')),
          ),
        );

        await ledger.updateBalanceAdjustment(
          commandId: cmd(),
          recordId: usdAdjId,
          mode: BalanceAdjustEditMode.signedDelta,
          signedDelta: Money.parse('-20.00', currency: 'USD'),
          recordTime: 3000,
          remark: '无汇率仅改时间与备注正常保留历史快照',
        );
        final afterMissingRateRow = (await queries
            .watchRecord(usdAdjId)
            .first)!;
        expect(afterMissingRateRow.recordTime, 3000);
        expect(afterMissingRateRow.remark, '无汇率仅改时间与备注正常保留历史快照');
        expect(
          RecordExtra.parse(afterMissingRateRow.extraInfo).currency!.baseAmount,
          BigInt.from(-16000),
        );

        final health = await DataHealthService(db).checkHealth();
        expect(health.errorCount, 0);
        expect(health.warningCount, 0);
      },
    );
  });
}
