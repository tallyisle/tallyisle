import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/auto_map_rules.dart';
import 'package:tallyisle/domain/rules/ocr_bill_rules.dart';
import 'package:tallyisle/domain/rules/smart_bill_nlp_rules.dart';
import 'package:tallyisle/domain/rules/template_card_rules.dart'
    show BankCardType;
import 'package:tallyisle/domain/rules/url_scheme_rules.dart';

void main() {
  group('docs/modules/url-scheme-widgets.md R1..R3 url_scheme_rules', () {
    test('parses tallyisle:// navigation actions', () {
      final home = parseUrlScheme('tallyisle://home');
      expect(home.action, UrlSchemeAction.home);
      expect(home.targetRoute, '/');
      expect(home.writesDirectly, isFalse);

      final cal = parseUrlScheme('tallyisle://calendar');
      expect(cal.action, UrlSchemeAction.calendar);
      expect(cal.targetRoute, '/calendar');

      final statMonth = parseUrlScheme('tallyisle://stat?year=2026&month=11');
      expect(statMonth.action, UrlSchemeAction.stat);
      expect(statMonth.targetRoute, '/stats?year=2026&month=11');

      final statAnnual = parseUrlScheme('tallyisle://stat?year=2026&book=2');
      expect(statAnnual.action, UrlSchemeAction.stat);
      expect(statAnnual.targetRoute, '/stats/annual?year=2026&bookId=2');
    });

    test('parses newbill and addbill?showsheet=1 as editor prefill routes', () {
      final newBill = parseUrlScheme(
        'tallyisle://newbill?type=1&money=128.5&asset1=3&remark=兼职稿费',
      );
      expect(newBill.writesDirectly, isFalse);
      expect(newBill.action, UrlSchemeAction.newBill);
      expect(Uri.parse(newBill.targetRoute!).queryParameters, {
        'type': '1',
        'amount': '128.50',
        'asset': '3',
        'remark': '兼职稿费',
      });

      final sheetAdd = parseUrlScheme(
        'tallyisle://addbill?type=2&money=500&asset1=1&asset2=2&showsheet=true',
      );
      expect(sheetAdd.writesDirectly, isFalse);
      expect(Uri.parse(sheetAdd.targetRoute!).queryParameters, {
        'type': '2',
        'amount': '500.00',
        'from': '1',
        'to': '2',
      });
    });

    test(
      'parses direct addbill with exact BigInt money, discount, fee, tags, and datetime',
      () {
        final cmd = parseUrlScheme(
          'tallyisle://addbill?type=0&money=¥1,234.56元&discount=34.56'
          '&book=家庭账本&category=餐饮>咖啡&asset1=招商卡&remark=下午茶'
          '&datetime=20261111143000&exbudget=1&exstat=true&tags=咖啡,下午茶',
        );
        expect(cmd.writesDirectly, isTrue);
        final add = cmd.addBill!;
        expect(add.type, RecordType.expense);
        expect(add.money, Money.minor(BigInt.from(123456)));
        expect(add.discount, Money.minor(BigInt.from(3456)));
        expect(add.netMoney, Money.minor(BigInt.from(120000)));
        expect(add.bookRef, '家庭账本');
        expect(add.categoryRef, '餐饮>咖啡');
        expect(add.asset1Ref, '招商卡');
        expect(add.remark, '下午茶');
        expect(
          add.recordTimeMs,
          DateTime(2026, 11, 11, 14, 30, 0).millisecondsSinceEpoch,
        );
        expect(add.excludeBudget, isTrue);
        expect(add.excludeExIn, isTrue);
        expect(add.tagRefs, ['咖啡', '下午茶']);
      },
    );

    test(
      'parseUrlMoney enforces HALF_UP rounding, cap 88888888888.00, and rejects invalid values',
      () {
        expect(
          parseUrlMoney('18.505', fieldLabel: '金额').storageMinor,
          BigInt.from(1851),
        );
        expect(
          parseUrlMoney('88888888888.00', fieldLabel: '金额').storageMinor,
          BigInt.parse('8888888888800'),
        );
        expect(
          () => parseUrlMoney('88888888888.01', fieldLabel: '金额'),
          throwsA(isA<Failure>()),
        );
        expect(
          () => parseUrlMoney('0', fieldLabel: '金额'),
          throwsA(isA<Failure>()),
        );
        expect(
          () => parseUrlMoney('-12.00', fieldLabel: '金额', allowZero: true),
          throwsA(isA<Failure>()),
        );
      },
    );

    test(
      'rejects unsupported scheme (including legacy yyjz://), discount > money, transfer missing asset2, and invalid dates',
      () {
        expect(
          () => parseUrlScheme('https://tallyisle.dev/addbill?money=10'),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.validation)
                .having(
                  (f) => f.message,
                  'message',
                  contains('仅支持 tallyisle://'),
                ),
          ),
        );
        expect(
          () => parseUrlScheme('yyjz://home'),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.validation)
                .having(
                  (f) => f.message,
                  'message',
                  contains('仅支持 tallyisle://'),
                ),
          ),
        );
        expect(
          () => parseUrlScheme('yyjz://addbill?type=0&money=18.50'),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.validation)
                .having(
                  (f) => f.message,
                  'message',
                  contains('仅支持 tallyisle://'),
                ),
          ),
        );
        expect(
          () => parseUrlScheme('tallyisle://addbill?money=10&discount=10.01'),
          throwsA(isA<Failure>()),
        );
        expect(
          () =>
              parseUrlScheme('tallyisle://addbill?type=2&money=100&asset1=储蓄卡'),
          throwsA(isA<Failure>()),
        );
        expect(
          () => parseUrlDateTimeMs('2026-02-30 12:00:00'),
          throwsA(isA<Failure>()),
        );
      },
    );
  });

  group('docs/modules/auto-bill-ocr.md R1, R2 auto_map_rules', () {
    test(
      'AutoMapInfo preserves mapAssetId/mapCategoryId and unknown passthrough keys',
      () {
        final parsed = AutoMapInfo.parse(
          '{"mapAssetId":5,"mapCategoryId":12,"legacyExtra":"keep-me"}',
        );
        expect(parsed.mapAssetId, 5);
        expect(parsed.mapCategoryId, 12);
        expect(parsed.hasAnyMapping, isTrue);

        final reencoded = AutoMapInfo.parse(
          AutoMapInfo(
            raw: parsed.raw,
            mapAssetId: 8,
            mapCategoryId: 12,
            recordType: RecordType.expense,
          ).encode(),
        );
        expect(reencoded.mapAssetId, 8);
        expect(reencoded.mapCategoryId, 12);
        expect(reencoded.recordType, RecordType.expense);
        expect(reencoded.raw['legacyExtra'], 'keep-me');
      },
    );

    test(
      'validateAutoMapRuleKey rejects reserved sentinels KEY_DRAFT and KEY_CONFIG',
      () {
        expect(
          () => validateAutoMapRuleKey('KEY_DRAFT'),
          throwsA(isA<Failure>()),
        );
        expect(
          () => validateAutoMapRuleKey('key_config'),
          throwsA(isA<Failure>()),
        );
        expect(() => validateAutoMapRuleKey('   '), throwsA(isA<Failure>()));
        expect(validateAutoMapRuleKey(' 瑞幸咖啡 '), '瑞幸咖啡');
      },
    );

    test(
      'matchAutoMapRules orders longest keyword first and merges complementary fields',
      () {
        final rules = [
          AutoMapRule(
            id: 1,
            key: '瑞幸',
            info: AutoMapInfo(mapCategoryId: 10, mapAssetId: 2),
          ),
          AutoMapRule(
            id: 2,
            key: '瑞幸咖啡生椰',
            info: AutoMapInfo(mapCategoryId: 99),
          ),
          AutoMapRule(
            id: 3,
            key: '招商银行(8888)',
            info: AutoMapInfo(mapAssetId: 7),
          ),
        ];

        final res = matchAutoMapRules(rules, ['瑞幸咖啡生椰拿铁', '支付方式：招商银行(8888)']);
        expect(res.isMatched, isTrue);
        // Longest keyword "招商银行(8888)" (len 10) -> assetId 7; "瑞幸咖啡生椰" (len 6) -> categoryId 99
        expect(res.assetId, 7);
        expect(res.categoryId, 99);
      },
    );

    test(
      'AutoBillDraft parses legacy .penny AutoBillInfo JSON losslessly without double',
      () {
        const pennyDraftJson =
            '{"bt":0,"money":36.5,"discf":2.05,"date":1762848000000,'
            '"app":"com.tencent.mm","remark":["美团外卖","工作午餐"],'
            '"a1":"招商银行(8888)","cate":"餐饮","isrefund":false,"extraPassthrough":1}';
        final draft = AutoBillDraft.parse(
          pennyDraftJson,
          id: 42,
          fallbackNowMs: 1700000000000,
        );
        expect(draft.id, 42);
        expect(draft.recordType, RecordType.expense);
        expect(draft.money.storageMinor, BigInt.from(3650));
        expect(draft.discount?.storageMinor, BigInt.from(205));
        expect(draft.netMoney.storageMinor, BigInt.from(3445));
        expect(draft.displayApp, '微信');
        expect(draft.primaryRemark, '美团外卖 · 工作午餐');
        expect(draft.accountHint1, '招商银行(8888)');
        expect(draft.categoryHint, '餐饮');

        // Scientific notation in legacy Gson float/double export
        final sciDraft = AutoBillDraft.parse(
          '{"bt":1,"money":1.25E2,"date":1762848000000,"remark":"奖金"}',
          fallbackNowMs: 1700000000000,
        );
        expect(sciDraft.money.storageMinor, BigInt.from(12500));
      },
    );

    test(
      'parsePaymentText extracts WeChat, Alipay, bank SMS, and ignores balance noise',
      () {
        const sms =
            '【招商银行】您账户8888于11月11日12:30消费人民币36.50元，余额12,345.67元，商户：星巴克咖啡。';
        final parsedSms = parsePaymentText(sms, fallbackNowMs: 1762840000000)!;
        expect(parsedSms.sourceApp, '短信');
        expect(parsedSms.recordType, RecordType.expense);
        expect(parsedSms.money.storageMinor, BigInt.from(3650));
        expect(parsedSms.accountHint1, '招商银行(8888)');
        expect(parsedSms.merchant, '星巴克咖啡');
        expect(parsedSms.categoryHint, '餐饮');

        const wechatIncome = '微信支付\n二维码收款到账 ¥88.00\n收款账户：零钱';
        final parsedIn = parsePaymentText(
          wechatIncome,
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: 1762840000000,
        )!;
        expect(parsedIn.sourceApp, '微信');
        expect(parsedIn.recordType, RecordType.income);
        expect(parsedIn.money.storageMinor, BigInt.from(8800));
        expect(parsedIn.accountHint1, '微信零钱');

        expect(
          parsePaymentText('今天天气不错，没有任何收支信息', fallbackNowMs: 1762840000000),
          isNull,
        );
      },
    );

    test(
      'AutoBillDraft.parse reports 待确认账单 corruptData messages consistently',
      () {
        expect(
          () => AutoBillDraft.parse('', fallbackNowMs: 1700000000000),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.corruptData)
                .having((f) => f.message, 'message', '自动记账待确认账单为空'),
          ),
        );
        expect(
          () => AutoBillDraft.parse('{bad', fallbackNowMs: 1700000000000),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.corruptData)
                .having((f) => f.message, 'message', '自动记账待确认账单 JSON 格式损坏'),
          ),
        );
        expect(
          () => AutoBillDraft.parse('[1,2]', fallbackNowMs: 1700000000000),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.corruptData)
                .having((f) => f.message, 'message', '自动记账待确认账单结构无效'),
          ),
        );
        expect(
          () => AutoBillDraft.parse(
            '{"bt":0,"moneyMinor":"not-an-int"}',
            fallbackNowMs: 1700000000000,
          ),
          throwsA(
            isA<Failure>()
                .having((f) => f.code, 'code', FailureCode.corruptData)
                .having((f) => f.message, 'message', '待确认账单金额数据损坏'),
          ),
        );
      },
    );

    test(
      'AutoBillCaptureStrictness & AutoBillSettings.captureStrictness codecs and 3-tier filtering',
      () {
        expect(
          AutoBillCaptureStrictness.fromWireKey(null),
          AutoBillCaptureStrictness.strict,
        );
        expect(
          AutoBillCaptureStrictness.fromWireKey('unknown'),
          AutoBillCaptureStrictness.strict,
        );
        expect(
          AutoBillCaptureStrictness.fromWireKey(' BALANCED '),
          AutoBillCaptureStrictness.balanced,
        );
        expect(
          AutoBillCaptureStrictness.fromWireKey('relaxed'),
          AutoBillCaptureStrictness.relaxed,
        );
        expect(AutoBillCaptureStrictness.strict.label, '严格防扰');
        expect(AutoBillCaptureStrictness.balanced.label, '标准均衡');
        expect(AutoBillCaptureStrictness.relaxed.label, '宽松防漏');

        const defaultSettings = AutoBillSettings();
        expect(
          defaultSettings.captureStrictness,
          AutoBillCaptureStrictness.strict,
        );
        expect(
          AutoBillSettings.parse(
            '{"v":1,"enableNotificationCapture":true}',
          ).captureStrictness,
          AutoBillCaptureStrictness.strict,
        );
        final balancedSettings = defaultSettings.copyWith(
          captureStrictness: AutoBillCaptureStrictness.balanced,
        );
        expect(
          AutoBillSettings.parse(balancedSettings.encode()),
          balancedSettings,
        );

        final fallbackMs = DateTime(2026, 11, 15, 12, 0).millisecondsSinceEpoch;

        // 1. Verification codes are blocked in ALL 3 strictness tiers.
        const otpText = '【云闪付】验证码 628491，您正在支付 100.00 元，切勿泄露动态码';
        for (final tier in AutoBillCaptureStrictness.values) {
          expect(
            parsePaymentText(
              otpText,
              packageOrApp: 'com.unionpay',
              fallbackNowMs: fallbackMs,
              strictness: tier,
            ),
            isNull,
            reason: 'OTP must be rejected under ${tier.wireKey}',
          );
        }

        // 2. UnionPay lottery / full-reduction / loan / unpaid messages:
        //    blocked in strict & balanced, allowed in relaxed.
        const unionPayLotteryInvite = '玩赚中心：活动邀请\n消费满0.62元，立抽620元！';
        const unionPayTaskLottery = '玩赚中心：任务达标提醒\n恭喜您获得1次抽奖机会，抽最高620元立减券，点我抽奖~';
        const loanPromo = '微粒贷授信额度提醒：您最高可借 120,000 元，点击领取备用金';
        const unpaidReminder = '订单待付款 88.00 元，请在15分钟内完成支付';

        for (final promo in [
          unionPayLotteryInvite,
          unionPayTaskLottery,
          loanPromo,
          unpaidReminder,
        ]) {
          expect(
            parsePaymentText(
              promo,
              packageOrApp: 'com.unionpay',
              fallbackNowMs: fallbackMs,
              strictness: AutoBillCaptureStrictness.strict,
            ),
            isNull,
            reason: 'strict must block: $promo',
          );
          expect(
            parsePaymentText(
              promo,
              packageOrApp: 'com.unionpay',
              fallbackNowMs: fallbackMs,
              strictness: AutoBillCaptureStrictness.balanced,
            ),
            isNull,
            reason: 'balanced must block: $promo',
          );
          expect(
            parsePaymentText(
              promo,
              packageOrApp: 'com.unionpay',
              fallbackNowMs: fallbackMs,
              strictness: AutoBillCaptureStrictness.relaxed,
            ),
            isNotNull,
            reason: 'relaxed should capture: $promo',
          );
        }

        // 3. Credit card statement reminder (unpaid) vs actual repayment:
        const statementReminder =
            '【招商银行】您11月账单已出，本期账单应还3,280.50元，最低还款328.05元，最后还款日12月05日';
        expect(
          parsePaymentText(
            statementReminder,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.strict,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            statementReminder,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.balanced,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            statementReminder,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.relaxed,
          )?.money.storageMinor,
          BigInt.from(328050),
        );

        const repaymentSuccess = '【招商银行】您本期账单已自动还款人民币3,280.50元，还款成功';
        expect(
          parsePaymentText(
            repaymentSuccess,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.strict,
          )?.money.storageMinor,
          BigInt.from(328050),
        );
        const monthlyBillRepayment = '【招商银行】您11月账单已自动还款人民币3,280.50元，还款成功';
        expect(
          parsePaymentText(
            monthlyBillRepayment,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.balanced,
          )?.money.storageMinor,
          BigInt.from(328050),
        );

        // 3b. Real Alipay payment with trailing loyalty points prompt:
        //     captured cleanly across all 3 tiers with empty merchant.
        const alipayPointsExpense = '交易提醒\n你有一笔13.20元的支出，点击领取2个支付宝积分。';
        for (final tier in AutoBillCaptureStrictness.values) {
          final parsed = parsePaymentText(
            alipayPointsExpense,
            packageOrApp: 'com.eg.android.AlipayGphone',
            fallbackNowMs: fallbackMs,
            strictness: tier,
          )!;
          expect(parsed.sourceApp, '支付宝');
          expect(parsed.recordType, RecordType.expense);
          expect(parsed.money.storageMinor, BigInt.from(1320));
          expect(parsed.merchant, '');
        }
        final alipayPointsIncome = parsePaymentText(
          '交易提醒\n你有一笔58.80元的收款，点击领取3个支付宝积分！',
          packageOrApp: 'com.eg.android.AlipayGphone',
          fallbackNowMs: fallbackMs,
          strictness: AutoBillCaptureStrictness.strict,
        )!;
        expect(alipayPointsIncome.recordType, RecordType.income);
        expect(alipayPointsIncome.money.storageMinor, BigInt.from(5880));
        expect(alipayPointsIncome.merchant, '');

        // Pure red-packet / coupon click-to-claim promo still blocked in strict & balanced.
        const pureRedPacketPromo = '最高可领88元红包，点击领取';
        expect(
          parsePaymentText(
            pureRedPacketPromo,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.strict,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            pureRedPacketPromo,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.balanced,
          ),
          isNull,
        );

        // 3c. Periodic summary digest (e.g. Meituan weekly statement) & credit bills:
        //     blocked in both strict and balanced, allowed only in relaxed.
        const meituanWeeklySummary = '美团月付周账单提醒\n您近一周月付消费22.31元，点击查看>>';
        expect(
          parsePaymentText(
            meituanWeeklySummary,
            packageOrApp: 'com.sankuai.meituan',
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.strict,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            meituanWeeklySummary,
            packageOrApp: 'com.sankuai.meituan',
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.balanced,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            meituanWeeklySummary,
            packageOrApp: 'com.sankuai.meituan',
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.relaxed,
          )?.money.storageMinor,
          BigInt.from(2231),
        );

        // 3d. Commercial promo SMS with coupon-threshold & unsubscribe tail:
        //     blocked in strict and balanced.
        const fliggyPromoSms =
            '【飞猪】飞猪订酒店真划算，送您15元起优惠券，去杭州寻芳！西湖+龙井>https://a.feizhu.com/46NEzR 拒收请回复R';
        expect(
          parsePaymentText(
            fliggyPromoSms,
            packageOrApp: 'com.miui.mms',
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.strict,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            fliggyPromoSms,
            packageOrApp: 'com.miui.mms',
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.balanced,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            '【某航司】限时特惠机票来袭，支付199元起飞三亚，回复TD退订',
            packageOrApp: 'com.oplus.mms',
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.balanced,
          ),
          isNull,
        );

        // Broad non-standard wording without transaction verb: skipped in strict, parsed in balanced/relaxed.
        const vagueNotice = '【某地方农信】账户2700变动 56.00 元';
        expect(
          parsePaymentText(
            vagueNotice,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.strict,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            vagueNotice,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.balanced,
          )?.money.storageMinor,
          BigInt.from(5600),
        );

        // 4. Real UnionPay card expense with generic header & pure card narrative:
        //    cleans merchant to '', extracts cardTail/accountHint1 & day+hour+minute time.
        const unionPayReal = '支付助手：付款成功\n您尾号为2700的银行卡于30日09时46分消费1.00元';
        for (final tier in AutoBillCaptureStrictness.values) {
          final parsed = parsePaymentText(
            unionPayReal,
            packageOrApp: 'com.unionpay',
            fallbackNowMs: fallbackMs,
            strictness: tier,
          )!;
          expect(parsed.sourceApp, '云闪付');
          expect(parsed.recordType, RecordType.expense);
          expect(parsed.money.storageMinor, BigInt.from(100));
          expect(parsed.merchant, '');
          expect(parsed.cardTail, '2700');
          expect(parsed.accountHint1, '尾号2700');
          expect(
            parsed.recordTimeMs,
            DateTime(2026, 11, 30, 9, 46).millisecondsSinceEpoch,
          );
        }

        // Generic module/status headers & card narratives without merchant yield ''.
        final cardNarrative = parsePaymentText(
          '动账通知: 扣款成功\n您的借记卡账户8888于11月12日08:15消费25.00元',
          fallbackNowMs: fallbackMs,
        )!;
        expect(cardNarrative.merchant, '');
        expect(cardNarrative.cardTail, '8888');

        // 5. Real bills carrying discounts (`优惠`/`随机立减`/`红包抵扣`) are never false-blocked.
        final discounted = parsePaymentText(
          '云闪付\n商户：瑞幸咖啡\n消费 18.00元，随机立减0.50元，可用余额 500.00元',
          packageOrApp: 'com.unionpay',
          fallbackNowMs: fallbackMs,
          strictness: AutoBillCaptureStrictness.strict,
        )!;
        expect(discounted.money.storageMinor, BigInt.from(1800));
        expect(discounted.discount?.storageMinor, BigInt.from(50));
        expect(discounted.merchant, '瑞幸咖啡');

        final redPacketDisc = parsePaymentText(
          '支付宝\n收款方：全家便利店\n付款 ¥12.00\n红包抵扣1.00元，优惠2.00元',
          packageOrApp: 'com.eg.android.AlipayGphone',
          fallbackNowMs: fallbackMs,
          strictness: AutoBillCaptureStrictness.strict,
        )!;
        expect(redPacketDisc.money.storageMinor, BigInt.from(1200));
        expect(redPacketDisc.discount?.storageMinor, BigInt.from(100));
        expect(redPacketDisc.merchant, '全家便利店');

        // 6. Alipay monthly QR receipt summary & merchant analysis noise:
        //    100% blocked in strict and balanced; in relaxed, parses exact ¥3012.90 (never truncated to ¥301.00!).
        const alipayMonthlySummary =
            '你11月二维码收款¥3012.90\n祝你生意兴隆，财源不断，点击查看更多收款分析';
        expect(
          parsePaymentText(
            alipayMonthlySummary,
            packageOrApp: 'com.eg.android.AlipayGphone',
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.strict,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            alipayMonthlySummary,
            packageOrApp: 'com.eg.android.AlipayGphone',
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.balanced,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            alipayMonthlySummary,
            packageOrApp: 'com.eg.android.AlipayGphone',
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.relaxed,
          )?.money.storageMinor,
          BigInt.from(301290),
        );

        // Even single-line natural-month digest without greeting tail is blocked in strict & balanced:
        for (final summaryNoise in [
          '你11月二维码收款¥3012.90',
          '2026年11月累计消费¥4520.80',
          '收款月报：本月共收款¥12800.00，点击查看经营分析',
          '昨日二维码收款¥520.00，查看更多收款汇总',
          '您的订单¥188.00商品已到达菜鸟驿站，凭取件码1-2-301取件',
          '本月套餐余量提醒：通用流量剩余12.50元等值权益',
          '余额宝昨日收益1.28元，万份收益0.45元',
        ]) {
          expect(
            parsePaymentText(
              summaryNoise,
              fallbackNowMs: fallbackMs,
              strictness: AutoBillCaptureStrictness.strict,
            ),
            isNull,
            reason: 'strict must block summary/logistics noise: $summaryNoise',
          );
          expect(
            parsePaymentText(
              summaryNoise,
              fallbackNowMs: fallbackMs,
              strictness: AutoBillCaptureStrictness.balanced,
            ),
            isNull,
            reason:
                'balanced must block summary/logistics noise: $summaryNoise',
          );
        }

        // 7. Uncomma'd >= 1000 amounts & real-time month+day payments pass cleanly with exact minor units:
        final realDec1Qr = parsePaymentText(
          '支付宝通知\n12月1日二维码收款到账 ¥3012.90',
          packageOrApp: 'com.eg.android.AlipayGphone',
          fallbackNowMs: fallbackMs,
          strictness: AutoBillCaptureStrictness.strict,
        )!;
        expect(realDec1Qr.recordType, RecordType.income);
        expect(realDec1Qr.money.storageMinor, BigInt.from(301290));

        final uncommaThousand = parsePaymentText(
          '【招商银行】您尾号8888卡于11月11日12:30消费1000.00元，商户：数码专卖店',
          fallbackNowMs: fallbackMs,
          strictness: AutoBillCaptureStrictness.strict,
        )!;
        expect(uncommaThousand.money.storageMinor, BigInt.from(100000));
        expect(uncommaThousand.merchant, '数码专卖店');

        final uncommaTenThousand = parsePaymentText(
          '微信支付\n京东商城\n-¥12345.67',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: fallbackMs,
          strictness: AutoBillCaptureStrictness.strict,
        )!;
        expect(uncommaTenThousand.money.storageMinor, BigInt.from(1234567));

        // 8. Re-calibrated strict vs balanced vs relaxed tiers:
        //    - Multi-line WeChat voucher with unsigned ¥ still passes strict:
        final wechatUnsignedVoucher = parsePaymentText(
          '微信支付\n瑞幸咖啡\n¥18.50',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: fallbackMs,
          strictness: AutoBillCaptureStrictness.strict,
        )!;
        expect(wechatUnsignedVoucher.money.storageMinor, BigInt.from(1850));
        expect(wechatUnsignedVoucher.merchant, '瑞幸咖啡');

        //    - Context-free ¥XX or XX元 or bare unsigned decimal lines are blocked in BOTH strict and balanced:
        for (final contextFree in ['热搜商品参考价 ¥299.00', '本月套餐月租59元', '12.05']) {
          expect(
            parsePaymentText(
              contextFree,
              fallbackNowMs: fallbackMs,
              strictness: AutoBillCaptureStrictness.strict,
            ),
            isNull,
            reason: 'strict must reject context-free: $contextFree',
          );
          expect(
            parsePaymentText(
              contextFree,
              fallbackNowMs: fallbackMs,
              strictness: AutoBillCaptureStrictness.balanced,
            ),
            isNull,
            reason: 'balanced must reject context-free: $contextFree',
          );
          expect(
            parsePaymentText(
              contextFree,
              fallbackNowMs: fallbackMs,
              strictness: AutoBillCaptureStrictness.relaxed,
            ),
            isNotNull,
            reason: 'relaxed catch-all accepts: $contextFree',
          );
        }

        //    - Bare unsigned decimal line even under WeChat title is rejected in strict & balanced:
        expect(
          parsePaymentText(
            '微信支付\n版本说明\n12.05',
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.balanced,
          ),
          isNull,
        );

        //    - E-commerce order line without completed action verb is rejected in BOTH strict and balanced (accepted only in relaxed):
        const orderContextNotice = '京东订单商品 ¥1089.50';
        expect(
          parsePaymentText(
            orderContextNotice,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.strict,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            orderContextNotice,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.balanced,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            orderContextNotice,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.relaxed,
          )?.money.storageMinor,
          BigInt.from(108950),
        );

        //    - Completed scan-pay wording without strict voucher header is skipped in strict, accepted in balanced:
        const scanPayNotice = '便利店扫码付 ¥1089.50';
        expect(
          parsePaymentText(
            scanPayNotice,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.strict,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            scanPayNotice,
            fallbackNowMs: fallbackMs,
            strictness: AutoBillCaptureStrictness.balanced,
          )?.money.storageMinor,
          BigInt.from(108950),
        );

        // 9. User-configured excludedKeywords reject matching texts case-insensitively across ALL tiers:
        for (final tier in AutoBillCaptureStrictness.values) {
          expect(
            parsePaymentText(
              '微信支付\n公司内部测试商户 InternalPay\n付款 ¥128.00',
              fallbackNowMs: fallbackMs,
              strictness: tier,
              excludedKeywords: const ['internalpay', '测试红包'],
            ),
            isNull,
          );
        }
      },
    );

    test(
      '4-layer positive ledger recognition blocks CMB prize coupon, Alipay card-pack expiry, chat/sub-module noise, and preserves genuine bills',
      () {
        final fallbackMs = DateTime(2026, 12, 2, 10, 0).millisecondsSinceEpoch;

        // Real-world false positive Case A (CMB prize cashback coupon expiry):
        const caseACmbCoupon =
            '招商银行\n您的奖品“0.8元消费返现券（满10元可用）”即将到期，请及时使用（如已使用，请忽略）';
        // Real-world false positive Case B (Alipay card-pack flash-sale red-packet expiry):
        const caseBAlipayCardPack = '支付宝卡包\n你有淘宝闪购无门槛5元红包今晚失效';

        for (final tier in const [
          AutoBillCaptureStrictness.strict,
          AutoBillCaptureStrictness.balanced,
        ]) {
          expect(
            parsePaymentText(
              caseACmbCoupon,
              packageOrApp: 'cmb.pb',
              fallbackNowMs: fallbackMs,
              strictness: tier,
            ),
            isNull,
            reason: 'Case A CMB coupon must be rejected in ${tier.wireKey}',
          );
          expect(
            parsePaymentText(
              caseACmbCoupon,
              fallbackNowMs: fallbackMs,
              strictness: tier,
            ),
            isNull,
            reason:
                'Case A without package must be rejected in ${tier.wireKey}',
          );
          expect(
            parsePaymentText(
              caseBAlipayCardPack,
              packageOrApp: 'com.eg.android.AlipayGphone',
              fallbackNowMs: fallbackMs,
              strictness: tier,
            ),
            isNull,
            reason:
                'Case B Alipay card-pack red-packet expiry must be rejected in ${tier.wireKey}',
          );
          expect(
            parsePaymentText(
              caseBAlipayCardPack,
              fallbackNowMs: fallbackMs,
              strictness: tier,
            ),
            isNull,
            reason:
                'Case B without package must be rejected in ${tier.wireKey}',
          );
        }

        // Even in `relaxed` catch-all mode, `支付宝卡包` / `微信卡包` are NEVER extracted as merchant:
        final relaxedCaseB = parsePaymentText(
          '支付宝卡包\n商户直减 ¥5.00',
          packageOrApp: 'com.eg.android.AlipayGphone',
          fallbackNowMs: fallbackMs,
          strictness: AutoBillCaptureStrictness.relaxed,
        );
        expect(relaxedCaseB?.merchant, isNot('支付宝卡包'));

        // Layer 2a + 2b + 2c: sub-module titles, coupon/red-packet action traps, and promo notices:
        final blockedVectors = <(String?, String)>[
          ('com.eg.android.AlipayGphone', '支付宝卡包\n付款 ¥5.00'),
          ('com.tencent.mm', '微信卡包\n你有3元代金券即将过期'),
          ('com.eg.android.AlipayGphone', '支付宝会员\n你有200积分即将过期，可兑5元福利金'),
          ('com.eg.android.AlipayGphone', '消费圈\n附近美食立减15元，快去看看'),
          ('com.eg.android.AlipayGphone', '生活号\n冬季保暖穿搭低至59元'),
          ('com.eg.android.AlipayGphone', '芭芭农场\n仅差0.5元即可免费领一箱水果'),
          ('com.eg.android.AlipayGphone', '蚂蚁森林\n你有52g绿色能量待收取'),
          ('cmb.pb', '收到 0.8元消费返现券'),
          ('cmb.pb', '收到5元返现券'),
          ('com.eg.android.AlipayGphone', '到账 5元红包'),
          ('com.eg.android.AlipayGphone', '到账 ¥5 红包'),
          ('com.eg.android.AlipayGphone', '支付宝\n花呗免息券到账，满100元可用'),
          ('com.tencent.mm', '张三\n今晚聚餐我先付款 180.00 元，回头AA'),
          ('com.tencent.mm', '相亲相爱一家人\n老妈：早市买菜花了 56.50 元'),
          ('com.tencent.mm', '房东\n收到 ¥2500.00 谢谢'),
          ('cmb.pb', '招商银行\n周五五折美食日，消费50元享好礼'),
          ('com.taobao.taobao', '淘宝\n您关注的商品降价15.00元，到手价89.00元'),
          ('com.jingdong.app.mall', '京东\n购物车商品 ¥299.00 库存紧张'),
        ];

        for (final (pkg, raw) in blockedVectors) {
          for (final tier in const [
            AutoBillCaptureStrictness.strict,
            AutoBillCaptureStrictness.balanced,
          ]) {
            expect(
              parsePaymentText(
                raw,
                packageOrApp: pkg,
                fallbackNowMs: fallbackMs,
                strictness: tier,
              ),
              isNull,
              reason: '${tier.wireKey} must block [$pkg]: $raw',
            );
          }
        }

        // Genuine completed WeChat, Alipay, Bank app/SMS, and E-commerce bills pass cleanly:
        final wechatVoucher = parsePaymentText(
          '微信支付凭证\n付款金额：¥36.50\n收款方：星巴克咖啡\n支付方式：招商银行储蓄卡(8888)',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: fallbackMs,
          strictness: AutoBillCaptureStrictness.strict,
        )!;
        expect(wechatVoucher.recordType, RecordType.expense);
        expect(wechatVoucher.money.storageMinor, BigInt.from(3650));
        expect(wechatVoucher.merchant, '星巴克咖啡');
        expect(wechatVoucher.cardTail, '8888');

        final wechatRedPacketIn = parsePaymentText(
          '微信红包\n收到红包 ¥8.88',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: fallbackMs,
          strictness: AutoBillCaptureStrictness.strict,
        )!;
        expect(wechatRedPacketIn.recordType, RecordType.income);
        expect(wechatRedPacketIn.money.storageMinor, BigInt.from(888));

        final cmbAppExpense = parsePaymentText(
          '招商银行\n动账通知\n您尾号8888一卡通于12月02日09:30消费人民币36.50元，商户：星巴克咖啡',
          packageOrApp: 'cmb.pb',
          fallbackNowMs: fallbackMs,
          strictness: AutoBillCaptureStrictness.strict,
        )!;
        expect(cmbAppExpense.sourceApp, '招商银行');
        expect(cmbAppExpense.money.storageMinor, BigInt.from(3650));
        expect(cmbAppExpense.merchant, '星巴克咖啡');
        expect(cmbAppExpense.cardTail, '8888');

        final meituanPaid = parsePaymentText(
          '美团\n美团月付支付成功 ¥24.50\n商户：霸王茶姬',
          packageOrApp: 'com.sankuai.meituan',
          fallbackNowMs: fallbackMs,
          strictness: AutoBillCaptureStrictness.strict,
        )!;
        expect(meituanPaid.sourceApp, '美团');
        expect(meituanPaid.money.storageMinor, BigInt.from(2450));
        expect(meituanPaid.merchant, '霸王茶姬');
      },
    );

    test(
      'autoBillAppCategories & AutoBillSettings.monitoredPackages default ecommerce OFF and support per-app toggles',
      () {
        expect(autoBillAppCategories.map((c) => c.id).toList(), [
          'payment',
          'bank',
          'sms',
          'ecommerce',
        ]);
        final allCatalogPackages = {
          for (final cat in autoBillAppCategories) ...cat.allPackages,
        };
        expect(
          allCatalogPackages,
          equals(autoBillKnownAppPackages.keys.toSet()),
        );

        // CMB app (`cmb.pb`) and CMB Pocket Life (`com.cmbchina.ccd.pluto.cmbActivity`) are distinct options:
        final bankCat = autoBillAppCategories.firstWhere((c) => c.id == 'bank');
        expect(bankCat.options, hasLength(18));
        expect(
          bankCat.options.map((o) => o.id),
          containsAll(['cmb.pb', 'com.cmbchina.ccd.pluto.cmbActivity']),
        );

        // Multi-package apps are grouped cleanly:
        final smsCat = autoBillAppCategories.firstWhere((c) => c.id == 'sms');
        expect(smsCat.options.single.packages, hasLength(10));
        final ecomCat = autoBillAppCategories.firstWhere(
          (c) => c.id == 'ecommerce',
        );
        expect(ecomCat.defaultEnabled, isFalse);
        expect(ecomCat.options, hasLength(5));

        // Default settings monitor payment + bank + sms (32 packages) and exclude all ecommerce packages:
        const defaults = AutoBillSettings();
        expect(defaults.monitoredPackages, isNull);
        expect(defaults.effectiveMonitoredPackages, hasLength(32));
        expect(defaults.isPackageMonitored('com.tencent.mm'), isTrue);
        expect(defaults.isPackageMonitored('cmb.pb'), isTrue);
        expect(
          defaults.isPackageMonitored('com.cmbchina.ccd.pluto.cmbActivity'),
          isTrue,
        );
        expect(defaults.isPackageMonitored('com.miui.mms'), isTrue);
        for (final ecomPkg in autoBillEcommercePackages) {
          expect(defaults.isPackageMonitored(ecomPkg), isFalse);
          expect(isAutoBillPackageMonitored(ecomPkg, defaults), isFalse);
        }
        expect(defaults.isPackageMonitored(null), isFalse);
        expect(defaults.isPackageMonitored(''), isFalse);

        // Toggling off `cmb.pb` keeps `com.cmbchina.ccd.pluto.cmbActivity` monitored:
        final withoutCmb = defaults.copyWith(
          monitoredPackages: [
            for (final p in defaultAutoBillMonitoredPackages)
              if (p != 'cmb.pb') p,
          ],
        );
        expect(withoutCmb.isPackageMonitored('cmb.pb'), isFalse);
        expect(
          withoutCmb.isPackageMonitored('com.cmbchina.ccd.pluto.cmbActivity'),
          isTrue,
        );
        expect(AutoBillSettings.parse(withoutCmb.encode()), withoutCmb);

        // Explicit empty list `[]` disables all packages and round-trips cleanly:
        final noneMonitored = withoutCmb.copyWith(monitoredPackages: const []);
        expect(noneMonitored.monitoredPackages, isEmpty);
        expect(noneMonitored.effectiveMonitoredPackages, isEmpty);
        expect(noneMonitored.isPackageMonitored('com.tencent.mm'), isFalse);
        expect(AutoBillSettings.parse(noneMonitored.encode()), noneMonitored);

        // Resetting restores `null` (default whitelist):
        final reset = noneMonitored.copyWith(resetMonitoredPackages: true);
        expect(reset, defaults);
      },
    );
  });

  group('docs/modules/auto-bill-ocr.md R3, R4 ocr_bill_rules (ADR-017)', () {
    test('OcrEndpointConfig reports explicit 未配置 when empty or non-HTTP', () {
      const emptyCfg = OcrEndpointConfig();
      expect(emptyCfg.isConfigured, isFalse);
      expect(emptyCfg.statusLabel, '未配置');

      const badCfg = OcrEndpointConfig(endpointUrl: 'ftp://example.com/ocr');
      expect(badCfg.isConfigured, isFalse);
      expect(badCfg.statusLabel, '未配置');
      expect(badCfg.validated, throwsA(isA<Failure>()));

      const okCfg = OcrEndpointConfig(
        endpointUrl: 'https://ocr.example.com/v1/parse',
        apiKey: 'secret-token',
      );
      expect(okCfg.isConfigured, isTrue);
      expect(okCfg.statusLabel, '已配置');
    });

    test('extractTextFromOcrJsonResponse supports standard JSON shapes', () {
      expect(
        extractTextFromOcrJsonResponse('{"text":"瑞幸咖啡\\n-18.50"}'),
        '瑞幸咖啡\n-18.50',
      );
      expect(
        extractTextFromOcrJsonResponse(
          '{"words_result":[{"words":"11月10日 09:15"},{"words":"地铁出行 -4.00"}]}',
        ),
        '11月10日 09:15\n地铁出行 -4.00',
      );
      expect(
        () => extractTextFromOcrJsonResponse('{}'),
        throwsA(isA<Failure>()),
      );
    });

    test(
      'parseOcrBillCandidates parses multi-item ledger lists and retail receipts',
      () {
        const ledgerText = '''
2026年11月
本月支出 ¥22.50 收入 ¥300.00
11月10日 09:15
瑞幸咖啡
-18.50
交易成功
11月11日 18:20 地铁出行 -4.00
11月11日 20:00
兼职稿费收入
+300.00
''';
        final items = parseOcrBillCandidates(
          ledgerText,
          defaultYear: 2026,
          fallbackTimeMs: 1762800000000,
        );
        expect(items, hasLength(3));
        expect(items[0].merchant, '瑞幸咖啡');
        expect(items[0].type, RecordType.expense);
        expect(items[0].money.storageMinor, BigInt.from(1850));
        expect(items[0].categoryHint, '餐饮');

        expect(items[1].merchant, '地铁出行');
        expect(items[1].type, RecordType.expense);
        expect(items[1].money.storageMinor, BigInt.from(400));
        expect(items[1].categoryHint, '交通');

        expect(items[2].merchant, '兼职稿费收入');
        expect(items[2].type, RecordType.income);
        expect(items[2].money.storageMinor, BigInt.from(30000));

        const receiptText = '''
全家便利店 FamilyMart
2026-11-11 08:35
鲜奶吐司   8.50
美式咖啡  12.00
应付金额: 20.50
实付金额: ¥18.50
谢谢惠顾
''';
        final receiptItems = parseOcrBillCandidates(
          receiptText,
          defaultYear: 2026,
          fallbackTimeMs: 1762800000000,
        );
        expect(receiptItems, hasLength(1));
        expect(receiptItems.single.merchant, '全家便利店 FamilyMart');
        expect(receiptItems.single.money.storageMinor, BigInt.from(1850));
        expect(receiptItems.single.categoryHint, '购物');
      },
    );
  });

  group('Smart auto-bookkeeping upgrade (decisions 2 / 9 / 10)', () {
    AutoMapRule rule(int id, String key, AutoMapInfo info) =>
        AutoMapRule(id: id, key: key, info: info);

    test('AutoMapInfo.allowAutoConfirm defaults true and roundtrips', () {
      expect(AutoMapInfo.parse('{"mapCategoryId":3}').allowAutoConfirm, isTrue);
      expect(
        AutoMapInfo.parse(
          '{"mapCategoryId":3,"allowAutoConfirm":false}',
        ).allowAutoConfirm,
        isFalse,
      );
      final info = AutoMapInfo(
        mapCategoryId: 3,
        allowAutoConfirm: false,
        raw: {'keep': 1},
      );
      final back = AutoMapInfo.parse(info.encode());
      expect(back.allowAutoConfirm, isFalse);
      expect(back.raw['keep'], 1);
      expect(back.copyWith(allowAutoConfirm: true).allowAutoConfirm, isTrue);
    });

    test('canAutoConfirm requires global switch + rule category + account', () {
      final rules = [
        rule(1, '瑞幸', AutoMapInfo(mapCategoryId: 10, mapAssetId: 2)),
        rule(2, '星巴克', AutoMapInfo(mapCategoryId: 10)),
        rule(
          3,
          '肯德基',
          AutoMapInfo(
            mapCategoryId: 11,
            mapAssetId: 2,
            allowAutoConfirm: false,
          ),
        ),
        rule(4, '还信用卡', AutoMapInfo(mapAssetId: 2, toAssetId: 5)),
      ];
      final luckin = matchAutoMapRules(rules, ['瑞幸咖啡']);
      expect(luckin.categoryRule?.id, 1);
      bool gate(
        AutoMapMatchResult m, {
        bool global = true,
        int type = RecordType.expense,
        int? cat = 10,
        int? a1 = 2,
        int? a2,
      }) => m.canAutoConfirm(
        globalAutoConfirmEnabled: global,
        resolvedRecordType: type,
        resolvedRuleCategoryId: cat,
        resolvedPrimaryAssetId: a1,
        resolvedSecondaryAssetId: a2,
      );

      expect(gate(luckin), isTrue);
      expect(gate(luckin, global: false), isFalse);
      expect(gate(luckin, a1: null), isFalse, reason: 'missing account');
      expect(gate(luckin, cat: null), isFalse, reason: 'missing category');
      expect(gate(luckin, cat: 99), isFalse, reason: 'not the rule category');

      // Category from rule, account only recognized from text hint → allowed.
      final sbux = matchAutoMapRules(rules, ['星巴克咖啡']);
      expect(gate(sbux, a1: 7), isTrue);
      expect(gate(sbux, a1: null), isFalse);

      // Per-rule switch off → draft.
      final kfc = matchAutoMapRules(rules, ['肯德基']);
      expect(gate(kfc, cat: 11), isFalse);

      // No rule at all → never auto.
      expect(gate(matchAutoMapRules(rules, ['无名小店'])), isFalse);

      // Transfer needs distinct from/to accounts.
      final tr = matchAutoMapRules(rules, ['还信用卡']);
      expect(
        gate(tr, type: RecordType.transfer, cat: null, a1: 2, a2: 5),
        isTrue,
      );
      expect(
        gate(tr, type: RecordType.transfer, cat: null, a1: 2, a2: 2),
        isFalse,
      );
      expect(
        gate(tr, type: RecordType.transfer, cat: null, a1: 2, a2: null),
        isFalse,
      );
    });

    test('bank / Douyin packages, refund cue, card tail', () {
      expect(friendlyAutoBillAppName('com.icbc'), '工商银行');
      expect(friendlyAutoBillAppName('cmb.pb'), '招商银行');
      expect(friendlyAutoBillAppName('com.ss.android.ugc.aweme'), '抖音');
      expect(friendlyAutoBillAppName('com.ss.android.ugc.aweme.lite'), '抖音');
      expect(friendlyAutoBillAppName('com.taobao.taobao'), '淘宝');
      expect(friendlyAutoBillAppName('com.bankcomm.maidanba'), '交通银行买单吧');
      expect(friendlyAutoBillAppName('com.citiccard.mobilebank'), '中信银行动卡空间');
      expect(friendlyAutoBillAppName('com.zabank.app'), '众安银行');
      expect(friendlyAutoBillAppName('com.miui.mms'), '短信');
      expect(friendlyAutoBillAppName('com.oplus.mms'), '短信');
      expect(friendlyAutoBillAppName('com.coloros.mms'), '短信');
      expect(friendlyAutoBillAppName('com.vivo.message'), '短信');
      expect(friendlyAutoBillAppName('com.xiaomi.mms'), '短信');
      expect(friendlyAutoBillAppName('com.cgbchina.xpt'), '广发银行发现精彩');
      expect(friendlyAutoBillAppName('com.unknown.app'), 'com.unknown.app');

      const sms = '【工商银行】您尾号5678卡11月10日14:20收入人民币8,500.00元，摘要：代发工资';
      final income = parsePaymentText(sms, fallbackNowMs: 1762840000000)!;
      expect(income.recordType, RecordType.income);
      expect(income.money.storageMinor, BigInt.from(850000));
      expect(income.accountHint1, '工商银行(5678)');
      expect(income.cardTail, '5678');

      final refund = parsePaymentText(
        '支付宝 退款成功 ¥23.50 已原路退回 商户：淘宝',
        packageOrApp: 'com.eg.android.AlipayGphone',
        fallbackNowMs: 1762840000000,
      )!;
      expect(refund.recordType, RecordType.income);
      expect(refund.isRefund, isTrue);

      final douyin = parsePaymentText(
        '抖音支付 付款成功 ¥39.90',
        fallbackNowMs: 1762840000000,
      )!;
      expect(douyin.sourceApp, '抖音');
      expect(douyin.recordType, RecordType.expense);
    });

    test('cross-channel fingerprint ignores merchant and uses 15s window', () {
      final a = computeCrossChannelPaymentFingerprint(
        sourceAppOrPackage: 'com.tencent.mm',
        recordType: RecordType.expense,
        money: Money.minor(BigInt.from(1850)),
      );
      final b = computeCrossChannelPaymentFingerprint(
        sourceAppOrPackage: '微信',
        recordType: RecordType.expense,
        money: Money.minor(BigInt.from(1850)),
      );
      final c = computeCrossChannelPaymentFingerprint(
        sourceAppOrPackage: '微信',
        recordType: RecordType.expense,
        money: Money.minor(BigInt.from(1851)),
      );
      expect(a, b);
      expect(a, isNot(c));
      expect(isWithinCrossChannelWindow(1000, 16000), isTrue);
      expect(isWithinCrossChannelWindow(1000, 16001), isFalse);
    });

    test('tallyisle://smartbill, drafts, ocr parsing and templates', () {
      final auto = parseUrlScheme(
        'tallyisle://smartbill?text=早饭8元&app=shortcut',
      );
      expect(auto.action, UrlSchemeAction.smartBill);
      expect(auto.smartBill!.mode, SmartBillUrlMode.auto);
      expect(auto.smartBill!.text, '早饭8元');
      expect(auto.smartBill!.sourceApp, 'shortcut');
      expect(auto.targetRoute, isNull);
      expect(auto.writesDirectly, isFalse);

      final draft = parseUrlScheme('tallyisle://smartbill?text=x9元&mode=draft');
      expect(draft.smartBill!.effectiveMode, SmartBillUrlMode.draft);

      final clip = parseUrlScheme(
        'tallyisle://smartbill?clipboard=1&mode=auto',
      );
      expect(clip.smartBill!.readClipboard, isTrue);
      expect(clip.smartBill!.effectiveMode, SmartBillUrlMode.confirm);
      expect(Uri.parse(clip.targetRoute!).path, smartBillConfirmRoute);
      expect(Uri.parse(clip.targetRoute!).queryParameters['clipboard'], '1');

      final confirm = parseUrlScheme(
        'tallyisle://smartbill?text=午饭25&mode=confirm',
      );
      expect(Uri.parse(confirm.targetRoute!).queryParameters['text'], '午饭25');

      expect(
        () => parseUrlScheme('tallyisle://smartbill'),
        throwsA(isA<Failure>()),
      );
      expect(
        () => parseUrlScheme('tallyisle://smartbill?text=a&mode=boom'),
        throwsA(isA<Failure>()),
      );

      expect(
        parseUrlScheme('tallyisle://drafts').targetRoute,
        '/automation/auto-bill?tab=drafts',
      );
      expect(
        parseUrlScheme('tallyisle://drafts').action,
        UrlSchemeAction.drafts,
      );
      expect(parseUrlScheme('tallyisle://ocr').targetRoute, '/automation/ocr');

      for (final t in urlSchemeTemplates) {
        expect(
          () => parseUrlScheme(t.tallyIsleUri),
          returnsNormally,
          reason: t.title,
        );
      }
      expect(
        urlSchemeTemplates.where((t) => t.tallyIsleUri.contains('smartbill')),
        hasLength(greaterThanOrEqualTo(2)),
      );
    });

    test(
      'OcrEndpointConfig mode: default native, legacy HTTP rows, override',
      () {
        const def = OcrEndpointConfig();
        expect(def.mode, OcrModePreference.nativeOffline);
        expect(def.effectiveMode, OcrModePreference.nativeOffline);
        expect(def.isDefault, isTrue);

        final legacy = OcrEndpointConfig.parse(
          '{"endpointUrl":"https://ocr.example.com/v1","apiKey":"k","timeoutSeconds":30}',
        );
        expect(legacy.mode, OcrModePreference.customHttp);

        const override = OcrEndpointConfig(
          endpointUrl: 'https://ocr.example.com',
        );
        expect(override.effectiveMode, OcrModePreference.customHttp);

        const ai = OcrEndpointConfig(mode: OcrModePreference.aiVision);
        expect(
          OcrEndpointConfig.parse(ai.encode()).mode,
          OcrModePreference.aiVision,
        );
        expect(
          const OcrEndpointConfig(mode: OcrModePreference.customHttp).validated,
          throwsA(isA<Failure>()),
        );
      },
    );

    test('parseOcrBillCandidates: bill detail page, 合计 N件, colloquial lines', () {
      const detail = """
账单详情
瑞幸咖啡
-18.50
当前状态 支付成功
支付时间 2026年11月10日 09:15:22
商品 生椰拿铁
支付方式 招商银行储蓄卡(1234)
""";
      final d = parseOcrBillCandidates(
        detail,
        defaultYear: 2026,
        fallbackTimeMs: 1762800000000,
      );
      expect(d, hasLength(1));
      expect(d.single.merchant, '瑞幸咖啡');
      expect(d.single.money.storageMinor, BigInt.from(1850));
      expect(d.single.accountHint, '招商银行储蓄卡(1234)');
      expect(d.single.remark, '瑞幸咖啡 生椰拿铁');
      expect(d.single.categoryHint, '餐饮');
      expect(
        d.single.recordTimeMs,
        DateTime(2026, 11, 10, 9, 15, 22).millisecondsSinceEpoch,
      );

      const receipt = """
永辉超市
2026-11-11 10:20
苹果 12.80
牛奶 9.90
合计 2件 22.70
""";
      final r = parseOcrBillCandidates(
        receipt,
        defaultYear: 2026,
        fallbackTimeMs: 1762800000000,
      );
      expect(r.single.money.storageMinor, BigInt.from(2270));

      // Uncomma'd >= 1000 amounts in OCR detail, ledger list, and receipt never truncate:
      const largeLedger = """
2026年11月
11月10日 09:15
家电卖场
-3012.90
11月11日 14:00 数码商城 -1000.00
""";
      final largeItems = parseOcrBillCandidates(
        largeLedger,
        defaultYear: 2026,
        fallbackTimeMs: 1762800000000,
      );
      expect(largeItems.map((e) => e.money.storageMinor).toList(), [
        BigInt.from(301290),
        BigInt.from(100000),
      ]);

      const largeReceipt = """
顺电家电
2026-11-11 16:00
实付金额: ¥3012.90
""";
      final lr = parseOcrBillCandidates(
        largeReceipt,
        defaultYear: 2026,
        fallbackTimeMs: 1762800000000,
      );
      expect(lr.single.money.storageMinor, BigInt.from(301290));

      const notes = "早饭包子8.5元\n午饭外卖25元\n打车三十二块\n随便写写";
      final n = parseOcrBillCandidates(
        notes,
        defaultYear: 2026,
        fallbackTimeMs: 1762800000000,
      );
      expect(n.map((c) => c.money.storageMinor), [
        BigInt.from(850),
        BigInt.from(2500),
        BigInt.from(3200),
      ]);
      expect(n[2].categoryHint, '交通');
    });

    test(
      'audit regressions F-01, F-05, F-06, F-07, F-15, F-16: direction, 4-layer order, multiline coupon safety, foreign currency, wrapped OCR, and URL newbill params',
      () {
        const now = 1762845000000;

        // F-01: Payee field with spaces/newline, 收款码, bare 退回 in product name, explicit negative sign, and 零钱提现/提现至
        final spacedPayee = parsePaymentText(
          '微信支付\n收款方  星巴克咖啡\n付款金额 ¥32.00',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
        );
        expect(spacedPayee, isNotNull);
        expect(spacedPayee!.recordType, RecordType.expense);
        expect(spacedPayee.merchant, '星巴克咖啡');

        final qrCodePay = parsePaymentText(
          '支付宝通知：通过收款码付款 ¥15.00，商户：早餐铺',
          packageOrApp: 'com.eg.android.AlipayGphone',
          fallbackNowMs: now,
        );
        expect(qrCodePay, isNotNull);
        expect(qrCodePay!.recordType, RecordType.expense);

        final nonReturnableItem = parsePaymentText(
          '微信支付\n付款成功\n商品说明：特价盲盒拆封不退回\n实付金额：¥28.00',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
        );
        expect(nonReturnableItem, isNotNull);
        expect(nonReturnableItem!.recordType, RecordType.expense);

        final explicitNegativeWins = parsePaymentText(
          '微信支付\n工资补贴餐卡扣费\n-¥18.50',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
        );
        expect(explicitNegativeWins, isNotNull);
        expect(explicitNegativeWins!.recordType, RecordType.expense);

        final cashOut = parsePaymentText(
          '微信支付\n零钱提现到账通知\n提现金额：¥1000.00\n提现至：工商银行(8888)',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
        );
        expect(cashOut, isNotNull);
        expect(cashOut!.recordType, RecordType.transfer);
        expect(cashOut.accountHint1, '微信零钱');
        expect(cashOut.accountHint2, contains('工商银行'));

        // F-05: Real payment with 立减金/优惠券 deduction or post-checkout promo line is NOT killed
        final withCouponDeduct = parsePaymentText(
          '微信支付\n付款成功\n收款方：瑞幸咖啡\n订单金额：¥18.00\n支付立减金抵扣：-¥3.00\n实付金额：¥15.00',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
        );
        expect(withCouponDeduct, isNotNull);
        expect(withCouponDeduct!.money.storageMinor, BigInt.from(1800));
        expect(withCouponDeduct.discount?.storageMinor, BigInt.from(300));

        final postCheckoutPromo = parsePaymentText(
          '支付宝通知：付款成功 ¥28.50，商户：全家便利店，点击查看详情\n恭喜获得5元优惠券下次可用',
          packageOrApp: 'com.eg.android.AlipayGphone',
          fallbackNowMs: now,
        );
        expect(postCheckoutPromo, isNotNull);
        expect(postCheckoutPromo!.money.storageMinor, BigInt.from(2850));

        // F-05: Multiline suffix coupon scrub does NOT cross newline to swallow main amount
        final multilineMainThenLabel = parsePaymentText(
          '微信支付\n山姆会员商店\n-¥128.50\n支付方式：招商银行信用卡',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
        );
        expect(multilineMainThenLabel, isNotNull);
        expect(multilineMainThenLabel!.money.storageMinor, BigInt.from(12850));
        expect(multilineMainThenLabel.merchant, '山姆会员商店');

        final cainiao = parsePaymentText(
          '支付宝\n付款成功\n商户名称：菜鸟驿站寄件\n实付金额：12.00元',
          packageOrApp: 'com.eg.android.AlipayGphone',
          fallbackNowMs: now,
        );
        expect(cainiao, isNotNull);
        expect(cainiao!.money.storageMinor, BigInt.from(1200));

        // F-05 & F-07: Strict bank verbs, parenthesized channel, foreign currency, post-symbol sign, PSBC SMS
        final strictWithdraw = parsePaymentText(
          '【邮储】您尾号1234账户支取500.00元，余额1200.00元。',
          fallbackNowMs: now,
        );
        expect(strictWithdraw, isNotNull);
        expect(strictWithdraw!.money.storageMinor, BigInt.from(50000));
        expect(strictWithdraw.sourceApp, '短信');

        final parenthesizedChannel = parsePaymentText(
          '您尾号8888卡11月11日(微信支付)¥-18.5，可用额度5000元',
          packageOrApp: 'cmb.pb',
          fallbackNowMs: now,
        );
        expect(parenthesizedChannel, isNotNull);
        expect(parenthesizedChannel!.money.storageMinor, BigInt.from(1850));
        expect(parenthesizedChannel.recordType, RecordType.expense);

        final foreignBank = parsePaymentText(
          '【招商银行】您尾号8888信用卡境外消费 USD 12.50，商户：OPENAI',
          packageOrApp: 'cmb.pb',
          fallbackNowMs: now,
        );
        expect(foreignBank, isNotNull);
        expect(foreignBank!.money.storageMinor, BigInt.from(1250));
        expect(detectExplicitPaymentCurrency(foreignBank.rawText), 'USD');
        expect(detectExplicitPaymentCurrency(r'境外消费 $19.99'), 'USD');
        expect(detectExplicitPaymentCurrency(r'八达通充值 HK$100.00'), 'HKD');
        expect(detectExplicitPaymentCurrency('早饭 9块5'), 'CNY');
        expect(detectExplicitPaymentCurrency('10.00'), isNull);
        expect(friendlyAutoBillAppName('Shortcuts'), '快捷指令');

        // F-06: Periodic summary digests and explicit payment noise guard
        expect(
          parsePaymentText(
            '支付宝月度账单：上月共支出 3280.50 元',
            packageOrApp: 'com.eg.android.AlipayGphone',
            fallbackNowMs: now,
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            '微信支付今日累计收款 560.00 元（共18笔）',
            packageOrApp: 'com.tencent.mm',
            fallbackNowMs: now,
          ),
          isNull,
        );
        expect(
          parsePaymentText('2026年年度账单：2026年共消费 68000.00 元', fallbackNowMs: now),
          isNull,
        );
        expect(
          isExplicitlyRejectedPaymentNoise('【招商银行】验证码839201，消费288.00元'),
          isTrue,
        );
        expect(isExplicitlyRejectedPaymentNoise('微信支付失败 88.00元'), isTrue);
        expect(isExplicitlyRejectedPaymentNoise('午饭买煎饼 12块'), isFalse);

        // F-15: Wrapped multi-line OCR detail fields + foreign currency
        const wrappedDetail = '''
OPENAI
-USD 20.00
当前状态
支付成功
商品说明
ChatGPT Plus 订阅
支付方式
招商银行信用卡(8888)
支付时间
2026-11-11
14:30:00
交易单号
4200001234567890
''';
        final wrappedCandidates = parseOcrBillCandidates(
          wrappedDetail,
          defaultYear: 2026,
          fallbackTimeMs: now,
        );
        expect(wrappedCandidates, hasLength(1));
        expect(wrappedCandidates.single.money.storageMinor, BigInt.from(2000));
        expect(wrappedCandidates.single.sourceCurrency, 'USD');
        expect(wrappedCandidates.single.accountHint, '招商银行信用卡(8888)');
        expect(wrappedCandidates.single.merchant, 'OPENAI');
        expect(wrappedCandidates.single.remark, contains('ChatGPT Plus'));

        // F-10 & F-16: URL Scheme newbill / showsheet parameter passthrough & transfer discount
        final newBill = parseUrlScheme(
          'tallyisle://newbill?type=2&money=100&discount=5&fee=1.5&feefromtarget=1&asset1=微信&asset2=招行卡&currency=CNY&datetime=2026-11-11%2012:30&tags=还款,日常&exbudget=1&exstat=1&remark=信用卡还款',
        );
        final routeUri = Uri.parse(newBill.targetRoute!);
        expect(routeUri.path, '/record/new');
        expect(routeUri.queryParameters['from'], '微信');
        expect(routeUri.queryParameters['to'], '招行卡');
        expect(routeUri.queryParameters['discount'], '5.00');
        expect(routeUri.queryParameters['fee'], '1.50');
        expect(routeUri.queryParameters['feefromtarget'], '1');
        expect(routeUri.queryParameters['sc'], 'CNY');
        expect(routeUri.queryParameters['tags'], '还款,日常');
        expect(routeUri.queryParameters['exbudget'], '1');
        expect(routeUri.queryParameters['exstat'], '1');
        expect(routeUri.queryParameters['time'], isNotNull);

        final transferAdd = parseUrlScheme(
          'tallyisle://addbill?type=2&money=100.00&discount=5.00&asset1=1&asset2=2&currency=CNY',
        );
        expect(transferAdd.addBill!.netMoney.storageMinor, BigInt.from(9500));
        expect(transferAdd.addBill!.sourceCurrency, 'CNY');

        final currAliasAdd = parseUrlScheme(
          'tallyisle://addbill?type=0&money=20.00&curr=USD&asset1=1',
        );
        expect(currAliasAdd.addBill!.sourceCurrency, 'USD');

        final currAliasNew = parseUrlScheme(
          'tallyisle://newbill?type=0&money=20.00&curr=HKD&asset1=1',
        );
        expect(
          Uri.parse(currAliasNew.targetRoute!).queryParameters['sc'],
          'HKD',
        );
      },
    );

    test(
      'Dart <-> Kotlin AutoBillNativeInbox.kt regex & pipeline symmetry vectors (F-01, F-05, F-06, F-07)',
      () {
        final dartSrc = File(
          'lib/domain/rules/auto_map_rules.dart',
        ).readAsStringSync();
        final ktSrc = File(
          'android/app/src/main/kotlin/com/tallyisle/app/AutoBillNativeInbox.kt',
        ).readAsStringSync();

        (String, bool) extractDartRegex(String name) {
          final m = RegExp(
            "final RegExp $name = RegExp\\(\\s*r('''([\\s\\S]*?)'''|'([^']*?)')(\\s*,\\s*caseSensitive:\\s*false)?\\s*,?\\s*\\);",
          ).firstMatch(dartSrc);
          expect(m, isNotNull, reason: 'Missing Dart regex $name');
          final pattern = m!.group(2) ?? m.group(3)!;
          return (pattern, m.group(4) != null);
        }

        (String, bool) extractKtRegex(String name) {
          final m = RegExp(
            'private val $name = Regex\\(\\s*"""([\\s\\S]*?)"""(\\s*,\\s*RegexOption\\.IGNORE_CASE)?\\s*,?\\s*\\)',
          ).firstMatch(ktSrc);
          expect(m, isNotNull, reason: 'Missing Kotlin regex $name');
          return (m!.group(1)!, m.group(2) != null);
        }

        const mirroredPairs = <(String, String)>[
          ('_otpNoisePattern', 'OTP_NOISE_REGEX'),
          ('_trailingLoyaltyTailPattern', 'TRAILING_LOYALTY_TAIL_REGEX'),
          (
            '_completedCheckoutAnchorPattern',
            'CHECKOUT_COMPLETION_ANCHOR_REGEX',
          ),
          ('_postCheckoutPromoLinePattern', 'POST_CHECKOUT_PROMO_LINE_REGEX'),
          ('_nonLedgerTitlePattern', 'NON_LEDGER_TITLE_REGEX'),
          ('_unpaidOrFailedPattern', 'UNPAID_OR_FAILED_REGEX'),
          ('_generalizedCouponOrFundPattern', 'GENERALIZED_COUPON_FUND_REGEX'),
          ('_inventoryReminderPattern', 'INVENTORY_REMINDER_REGEX'),
          ('_marketingOrLoanPromoPattern', 'MARKETING_PROMO_REGEX'),
          ('_repaymentCompletedPattern', 'REPAYMENT_COMPLETED_REGEX'),
          ('_periodicSummaryDigestPattern', 'PERIODIC_SUMMARY_DIGEST_REGEX'),
          ('_creditBillReminderPattern', 'CREDIT_BILL_REMINDER_REGEX'),
          ('_wechatOfficialChannelPattern', 'WECHAT_OFFICIAL_CHANNEL_REGEX'),
          (
            '_bankChannelHeaderOrAccountPattern',
            'BANK_CHANNEL_HEADER_OR_ACCOUNT_REGEX',
          ),
          ('_ecommerceCompletionPattern', 'ECOMMERCE_COMPLETION_REGEX'),
          ('_strictVoucherContextPattern', 'STRICT_VOUCHER_CONTEXT_REGEX'),
          ('_balancedPaymentContextPattern', 'BALANCED_PAYMENT_CONTEXT_REGEX'),
          ('_wechatConciseActionPattern', 'WECHAT_CONCISE_ACTION_REGEX'),
          ('_scrubInterferencePattern', 'SCRUB_INTERFERENCE_REGEX'),
          ('_scrubSuffixCouponPattern', 'SCRUB_SUFFIX_COUPON_REGEX'),
          ('_scrubBalanceOnlyPattern', 'SCRUB_BALANCE_ONLY_REGEX'),
          ('_explicitActionAmountPattern', 'EXPLICIT_ACTION_AMOUNT_REGEX'),
          ('_foreignCurrencyAmountPattern', 'FOREIGN_CURRENCY_AMOUNT_REGEX'),
          ('_amountBeforeActionPattern', 'AMOUNT_BEFORE_ACTION_REGEX'),
          ('_currencySymbolAmountPattern', 'AMOUNT_AFTER_SYMBOL'),
          ('_signedDecimalAmountPattern', 'SIGNED_DECIMAL_AMOUNT_REGEX'),
          ('_broadYuanAmountPattern', 'AMOUNT_BEFORE_YUAN'),
          ('_strictStandaloneLinePattern', 'STRICT_STANDALONE_LINE_REGEX'),
          ('_relaxedStandaloneLinePattern', 'RELAXED_STANDALONE_LINE_REGEX'),
          ('_refundCue', 'REFUND_CUE_REGEX'),
          ('_transferCuePattern', 'TRANSFER_CUE_REGEX'),
          ('_incomeAmountBeforeCuePattern', 'INCOME_AMOUNT_BEFORE_CUE_REGEX'),
          ('_expenseAmountBeforeCuePattern', 'EXPENSE_AMOUNT_BEFORE_CUE_REGEX'),
          (
            '_explicitExpenseCompletionPattern',
            'EXPLICIT_EXPENSE_COMPLETION_REGEX',
          ),
          ('_explicitIncomingNoticePattern', 'EXPLICIT_INCOMING_NOTICE_REGEX'),
          ('_incomeCuePattern', 'INCOME_CUE_REGEX'),
          ('_payeeFieldPattern', 'PAYEE_FIELD_REGEX'),
        ];

        for (final (dartName, ktName) in mirroredPairs) {
          final (dartPat, dartIgnoreCase) = extractDartRegex(dartName);
          final (ktPat, ktIgnoreCase) = extractKtRegex(ktName);
          expect(
            ktPat,
            dartPat,
            reason:
                'Regex literal drift between Dart $dartName and Kotlin $ktName',
          );
          expect(
            ktIgnoreCase,
            dartIgnoreCase,
            reason:
                'Case-sensitivity drift between Dart $dartName and Kotlin $ktName',
          );
        }

        RegExp ktRegex(String name) {
          final (pat, ignoreCase) = extractKtRegex(name);
          return RegExp(pat, caseSensitive: !ignoreCase);
        }

        final otpNoise = ktRegex('OTP_NOISE_REGEX');
        final loyaltyTail = ktRegex('TRAILING_LOYALTY_TAIL_REGEX');
        final checkoutAnchor = ktRegex('CHECKOUT_COMPLETION_ANCHOR_REGEX');
        final postPromoLine = ktRegex('POST_CHECKOUT_PROMO_LINE_REGEX');
        final nonLedgerTitle = ktRegex('NON_LEDGER_TITLE_REGEX');
        final unpaidOrFailed = ktRegex('UNPAID_OR_FAILED_REGEX');
        final generalizedCoupon = ktRegex('GENERALIZED_COUPON_FUND_REGEX');
        final inventoryReminder = ktRegex('INVENTORY_REMINDER_REGEX');
        final marketingPromo = ktRegex('MARKETING_PROMO_REGEX');
        final repaymentCompleted = ktRegex('REPAYMENT_COMPLETED_REGEX');
        final periodicSummary = ktRegex('PERIODIC_SUMMARY_DIGEST_REGEX');
        final creditBillReminder = ktRegex('CREDIT_BILL_REMINDER_REGEX');
        final wechatOfficial = ktRegex('WECHAT_OFFICIAL_CHANNEL_REGEX');
        final bankHeader = ktRegex('BANK_CHANNEL_HEADER_OR_ACCOUNT_REGEX');
        final ecommerceCompletion = ktRegex('ECOMMERCE_COMPLETION_REGEX');
        final strictContext = ktRegex('STRICT_VOUCHER_CONTEXT_REGEX');
        final balancedContext = ktRegex('BALANCED_PAYMENT_CONTEXT_REGEX');
        final wechatConcise = ktRegex('WECHAT_CONCISE_ACTION_REGEX');
        final scrubInterference = ktRegex('SCRUB_INTERFERENCE_REGEX');
        final scrubSuffixCoupon = ktRegex('SCRUB_SUFFIX_COUPON_REGEX');
        final scrubBalanceOnly = ktRegex('SCRUB_BALANCE_ONLY_REGEX');
        final explicitActionAmt = ktRegex('EXPLICIT_ACTION_AMOUNT_REGEX');
        final foreignAmt = ktRegex('FOREIGN_CURRENCY_AMOUNT_REGEX');
        final amtBeforeAction = ktRegex('AMOUNT_BEFORE_ACTION_REGEX');
        final amtAfterSymbol = ktRegex('AMOUNT_AFTER_SYMBOL');
        final signedDecAmt = ktRegex('SIGNED_DECIMAL_AMOUNT_REGEX');
        final amtBeforeYuan = ktRegex('AMOUNT_BEFORE_YUAN');
        final strictStandalone = ktRegex('STRICT_STANDALONE_LINE_REGEX');
        final relaxedStandalone = ktRegex('RELAXED_STANDALONE_LINE_REGEX');
        final refundCue = ktRegex('REFUND_CUE_REGEX');
        final transferCue = ktRegex('TRANSFER_CUE_REGEX');
        final incomeBeforeCue = ktRegex('INCOME_AMOUNT_BEFORE_CUE_REGEX');
        final expenseBeforeCue = ktRegex('EXPENSE_AMOUNT_BEFORE_CUE_REGEX');
        final explicitExpenseCompletion = ktRegex(
          'EXPLICIT_EXPENSE_COMPLETION_REGEX',
        );
        final explicitIncomingNotice = ktRegex(
          'EXPLICIT_INCOMING_NOTICE_REGEX',
        );
        final incomeCue = ktRegex('INCOME_CUE_REGEX');
        final payeeField = ktRegex('PAYEE_FIELD_REGEX');

        String ktSanitize(String raw) {
          final normalized = raw.replaceAll('\r\n', '\n').trim();
          final hasCompletedCheckout = checkoutAnchor.hasMatch(normalized);
          final rawLines = normalized.split('\n');
          final cleaned = <String>[];
          for (var i = 0; i < rawLines.length; i++) {
            final trimmed = rawLines[i].replaceAll(loyaltyTail, '').trimRight();
            if (trimmed.trim().isEmpty) continue;
            if (hasCompletedCheckout &&
                i > 0 &&
                postPromoLine.hasMatch(trimmed.trim())) {
              continue;
            }
            cleaned.add(trimmed);
          }
          return cleaned.join('\n').trim();
        }

        (String, bool, bool)? ktExtractAmount(
          String sanitized,
          List<String> lines,
          AutoBillCaptureStrictness tier,
        ) {
          String? validDec(String? d) {
            if (d == null || d.trim().isEmpty) return null;
            final cleaned = d.replaceAll(',', '').trim();
            try {
              final m = Money.parse(cleaned, rounding: RoundingMode.halfUp);
              if (m.units <= BigInt.zero ||
                  m.storageMinor > BigInt.parse('8888888888800')) {
                return null;
              }
              return m.decimal;
            } on Failure {
              return null;
            }
          }

          final scrubbed = sanitized
              .replaceAll(scrubInterference, ' ')
              .replaceAll(scrubSuffixCoupon, ' ');
          for (final r in [explicitActionAmt, amtBeforeAction]) {
            final m = r.firstMatch(scrubbed);
            if (m != null) {
              final f = validDec(m.group(2));
              if (f != null) {
                final sign = m.group(1) ?? '';
                return (f, sign == '-', sign == '+');
              }
            }
          }
          final hasStrict =
              strictContext.hasMatch(sanitized) ||
              wechatConcise.hasMatch(sanitized) ||
              (lines.isNotEmpty &&
                  lines.first == '微信支付' &&
                  lines.any(strictStandalone.hasMatch));
          final hasCtx = switch (tier) {
            AutoBillCaptureStrictness.strict => hasStrict,
            AutoBillCaptureStrictness.balanced =>
              hasStrict || balancedContext.hasMatch(sanitized),
            AutoBillCaptureStrictness.relaxed => true,
          };
          if (hasCtx) {
            final sym = amtAfterSymbol.firstMatch(scrubbed);
            if (sym != null) {
              final f = validDec(sym.group(3));
              if (f != null) {
                final sign = sym.group(1) ?? sym.group(2) ?? '';
                return (f, sign == '-', sign == '+');
              }
            }
            final fx = foreignAmt.firstMatch(scrubbed);
            if (fx != null) {
              final f = validDec(fx.group(3));
              if (f != null) {
                final sign = fx.group(1) ?? fx.group(2) ?? '';
                return (f, sign == '-', sign == '+');
              }
            }
            final sd = signedDecAmt.firstMatch(scrubbed);
            if (sd != null) {
              final f = validDec(sd.group(2));
              if (f != null) {
                final sign = sd.group(1) ?? '';
                return (f, sign == '-', sign == '+');
              }
            }
            if (tier != AutoBillCaptureStrictness.strict) {
              final b = amtBeforeYuan.firstMatch(scrubbed);
              if (b != null) {
                final f = validDec(b.group(1));
                if (f != null) return (f, false, false);
              }
            }
            for (final rawLine in scrubbed.split('\n')) {
              final line = rawLine.trim();
              if (line.isEmpty) continue;
              if (tier != AutoBillCaptureStrictness.relaxed) {
                final m1 = strictStandalone.firstMatch(line);
                if (m1 != null) {
                  final digits = m1.group(3) ?? m1.group(5);
                  final sign = m1.group(3) != null
                      ? (m1.group(1) ?? m1.group(2) ?? '')
                      : (m1.group(4) ?? '');
                  final f = validDec(digits);
                  if (f != null) {
                    return (f, sign == '-', sign == '+');
                  }
                }
              } else {
                final mr = relaxedStandalone.firstMatch(line);
                if (mr != null) {
                  final f = validDec(mr.group(3));
                  if (f != null) {
                    final sign = mr.group(1) ?? mr.group(2) ?? '';
                    return (f, sign == '-', sign == '+');
                  }
                }
              }
            }
          }
          if (tier == AutoBillCaptureStrictness.relaxed) {
            final bal = sanitized.replaceAll(scrubBalanceOnly, ' ');
            final s = amtAfterSymbol.firstMatch(bal);
            if (s != null) {
              final f = validDec(s.group(3));
              if (f != null) {
                final sign = s.group(1) ?? s.group(2) ?? '';
                return (f, sign == '-', sign == '+');
              }
            }
            final fx = foreignAmt.firstMatch(bal);
            if (fx != null) {
              final f = validDec(fx.group(3));
              if (f != null) {
                final sign = fx.group(1) ?? fx.group(2) ?? '';
                return (f, sign == '-', sign == '+');
              }
            }
            final y = amtBeforeYuan.firstMatch(bal);
            if (y != null) {
              final f = validDec(y.group(1));
              if (f != null) return (f, false, false);
            }
          }
          return null;
        }

        (bool, bool) evalKotlin(
          String rawText,
          String? pkg,
          AutoBillCaptureStrictness tier,
        ) {
          final normalized = rawText.replaceAll('\r\n', '\n').trim();
          if (normalized.isEmpty || otpNoise.hasMatch(normalized)) {
            return (false, false);
          }
          final sanitized = ktSanitize(normalized);
          if (sanitized.isEmpty || !RegExp(r'\d').hasMatch(sanitized)) {
            return (false, false);
          }
          final lines = sanitized
              .split('\n')
              .map((l) => l.trim())
              .where((l) => l.isNotEmpty)
              .toList();
          if (lines.isEmpty) return (false, false);
          if (tier != AutoBillCaptureStrictness.relaxed) {
            if (nonLedgerTitle.hasMatch(lines.first)) return (false, false);
            final scrubbedGuard = sanitized
                .replaceAll(scrubInterference, ' ')
                .replaceAll(scrubSuffixCoupon, ' ');
            if (unpaidOrFailed.hasMatch(sanitized) ||
                generalizedCoupon.hasMatch(scrubbedGuard) ||
                inventoryReminder.hasMatch(sanitized) ||
                marketingPromo.hasMatch(sanitized)) {
              return (false, false);
            }
            if (!repaymentCompleted.hasMatch(sanitized) &&
                (periodicSummary.hasMatch(sanitized) ||
                    creditBillReminder.hasMatch(sanitized))) {
              return (false, false);
            }
            final p = pkg?.trim() ?? '';
            if (p == 'com.tencent.mm' && !wechatOfficial.hasMatch(sanitized)) {
              return (false, false);
            }
            if (autoBillBankAppPackages.contains(p) &&
                !bankHeader.hasMatch(sanitized)) {
              return (false, false);
            }
            if (autoBillEcommercePackages.contains(p) &&
                !ecommerceCompletion.hasMatch(sanitized)) {
              return (false, false);
            }
          }
          final ext = ktExtractAmount(sanitized, lines, tier);
          if (ext == null) return (false, false);
          final (_, neg, pos) = ext;
          bool isIncome = false;
          if (!transferCue.hasMatch(sanitized)) {
            if (neg && !pos) {
              isIncome = false;
            } else if (refundCue.hasMatch(sanitized) ||
                incomeBeforeCue.hasMatch(sanitized)) {
              isIncome = true;
            } else if (expenseBeforeCue.hasMatch(sanitized)) {
              isIncome = false;
            } else if (explicitExpenseCompletion.hasMatch(sanitized)) {
              isIncome = false;
            } else if (explicitIncomingNotice.hasMatch(sanitized)) {
              isIncome = true;
            } else if (incomeCue.hasMatch(sanitized) &&
                (!payeeField.hasMatch(sanitized) || pos)) {
              isIncome = true;
            } else {
              isIncome = pos && !neg;
            }
          }
          return (true, isIncome);
        }

        const now = 1762845000000;
        const vectors = <(String?, String)>[
          ('com.tencent.mm', '微信支付\n收款方  星巴克咖啡\n付款金额 ¥32.00'),
          ('com.eg.android.AlipayGphone', '支付宝通知：通过收款码付款 ¥15.00，商户：早餐铺'),
          ('com.tencent.mm', '微信支付\n付款成功\n商品说明：特价盲盒拆封不退回\n实付金额：¥28.00'),
          ('com.tencent.mm', '微信支付\n工资补贴餐卡扣费\n-¥18.50'),
          ('com.tencent.mm', '微信支付\n零钱提现到账通知\n提现金额：¥1000.00\n提现至：工商银行(8888)'),
          (
            'com.tencent.mm',
            '微信支付\n付款成功\n收款方：瑞幸咖啡\n订单金额：¥18.00\n支付立减金抵扣：-¥3.00\n实付金额：¥15.00',
          ),
          ('com.tencent.mm', '微信支付\n支付成功\n使用立减金 ¥2.00，实付 ¥18.00'),
          ('cmb.pb', '【招商银行】您有一笔在好利来礼品店的消费 ¥28.00，尾号1234信用卡'),
          ('cmb.pb', '【招商银行】您尾号1234储蓄卡工资人民币8000.00元'),
          ('com.icbc', '【工商银行】您尾号1234账户结息人民币3.25元'),
          ('cmb.pb', r'【招商银行】您尾号8888信用卡Apple Store消费 $12.99'),
          ('cmb.pb', '【招商银行】您尾号8888信用卡境外交易 USD -12.50'),
          (
            'com.eg.android.AlipayGphone',
            '支付宝通知：付款成功 ¥28.50，商户：全家便利店，点击查看详情\n恭喜获得5元优惠券下次可用',
          ),
          ('com.tencent.mm', '微信支付\n山姆会员商店\n-¥128.50\n支付方式：招商银行信用卡'),
          (
            'com.eg.android.AlipayGphone',
            '支付宝\n付款成功\n商户名称：菜鸟驿站寄件\n实付金额：12.00元',
          ),
          (null, '【妈妈驿站】您的包裹已到达妈妈驿站，请凭手机尾号1234领取，超时收费1元'),
          (null, '【邮储】您尾号1234账户支取500.00元，余额1200.00元。'),
          ('cmb.pb', '您尾号8888卡11月11日(微信支付)¥-18.5，可用额度5000元'),
          ('cmb.pb', '【招商银行】您尾号8888信用卡境外消费 USD 12.50，商户：OPENAI'),
          ('com.tencent.mm', '微信红包\n收到红包 ¥8.88'),
          ('com.tencent.mm', '微信红包\n红包到账 ¥8.88'),
          ('com.tencent.mm', '微信支付\n你有一笔50.00元的转账收款'),
          ('com.tencent.mm', '微信支付\n退款到账\n商户：肯德基\n退款金额：¥28.50'),
          ('com.eg.android.AlipayGphone', '支付宝月度账单：上月共支出 3280.50 元'),
          ('com.eg.android.AlipayGphone', '支付宝账单：月度支出汇总 3250.00元'),
          ('com.eg.android.AlipayGphone', '支付宝：季度消费总览，共支出 8800.00元'),
          ('com.tencent.mm', '微信支付今日累计收款 560.00 元（共18笔）'),
          ('com.tencent.mm', '微信收款商业版：今日累计12笔，共358.00元'),
          (null, '2026年年度账单：2026年共消费 68000.00 元'),
          (null, '2026年度累计支出 ¥12,345.00'),
          ('cmb.pb', '【招商银行】验证码839201，消费288.00元'),
          ('com.eg.android.AlipayGphone', '支付宝卡包\n你有淘宝闪购无门槛5元红包今晚失效'),
          ('cmb.pb', '招商银行\n您的奖品“0.8元消费返现券（满10元可用）”即将到期，请及时使用（如已使用，请忽略）'),
          ('com.tencent.mm', '张三\n今晚聚餐我先付款 180.00 元，回头AA'),
          ('com.eg.android.AlipayGphone', '交易提醒\n你有一笔13.20元的支出，点击领取2个支付宝积分。'),
          // P2-RES-01: unsigned direction disambiguation
          ('com.tencent.mm', '微信支付\n付款成功\n商品说明：工资条密封袋\n实付金额：¥15.00'),
          ('com.tencent.mm', '微信收款商业版\n商家收款 ¥25.00\n商户名称：老张包子铺\n收款人：张三'),
          ('com.eg.android.AlipayGphone', '支付宝通知\n二维码收款到账 ¥18.50\n商户名称：社区便利店'),
          ('com.eg.android.AlipayGphone', '支付宝通知：通过商家收款码付款 ¥15.00，商户：早餐铺'),
          ('cmb.pb', '【招商银行】您尾号8888储蓄卡转入人民币500.00元，收款人：王五'),
          // Accessibility detail-page merged key-value cues
          (
            'com.tencent.mm',
            '账单详情\n瑞幸咖啡\n-18.50\n当前状态：支付成功\n商品说明：生椰拿铁\n商户全称：瑞幸咖啡（北京）有限公司\n支付时间：2026-12-04 08:35:12\n支付方式：招商银行信用卡(8888)\n交易单号：4200001234',
          ),
          ('com.tencent.mm', '红包详情\n李四的红包\n8.88元\n当前状态：已存入零钱'),
          (
            'com.tencent.mm',
            '收款详情\n+66.00\n当前状态：已收款\n创建时间：2026-12-04 10:20:00\n交易单号：100005678',
          ),
          (
            'com.tencent.mm',
            '退款详情\n瑞幸咖啡\n+18.50\n当前状态：已全额退款\n到账时间：2026-12-04 11:00:00\n交易单号：4200009999',
          ),
        ];

        for (final (pkg, raw) in vectors) {
          for (final tier in AutoBillCaptureStrictness.values) {
            final dartParsed = parsePaymentText(
              raw,
              packageOrApp: pkg,
              fallbackNowMs: now,
              strictness: tier,
            );
            final (ktAccepted, ktIncome) = evalKotlin(raw, pkg, tier);
            expect(
              ktAccepted,
              dartParsed != null,
              reason: 'Dart/Kotlin accept mismatch (${tier.wireKey}) on: $raw',
            );
            if (dartParsed != null) {
              expect(
                ktIncome,
                dartParsed.recordType == RecordType.income,
                reason:
                    'Dart/Kotlin direction mismatch (${tier.wireKey}) on: $raw',
              );
            }
          }
        }
      },
    );

    test(
      'tryResolvePureUiUrlSchemeRoute classifies pure-UI routes vs DB/FX-dependent URIs (A-10)',
      () {
        expect(tryResolvePureUiUrlSchemeRoute('tallyisle://home'), '/');
        expect(
          tryResolvePureUiUrlSchemeRoute('tallyisle://calendar'),
          '/calendar',
        );
        expect(
          tryResolvePureUiUrlSchemeRoute('tallyisle://drafts'),
          autoBillDraftsRoute,
        );
        expect(tryResolvePureUiUrlSchemeRoute('tallyisle://ocr'), ocrBillRoute);
        expect(
          tryResolvePureUiUrlSchemeRoute('tallyisle://stat?year=2026&month=11'),
          '/stats?year=2026&month=11',
        );
        expect(
          tryResolvePureUiUrlSchemeRoute(
            'tallyisle://smartbill?clipboard=1&mode=confirm',
          ),
          '/automation/smart-bill?clipboard=1',
        );
        expect(
          tryResolvePureUiUrlSchemeRoute(
            'tallyisle://newbill?type=0&money=25.50&remark=工作午餐',
          ),
          '/record/new?type=0&amount=25.50&remark=%E5%B7%A5%E4%BD%9C%E5%8D%88%E9%A4%90',
        );

        // DB-mutating or post-sync catalog/FX-dependent URIs must return null:
        expect(
          tryResolvePureUiUrlSchemeRoute(
            'tallyisle://addbill?type=0&money=18.50&remark=午餐',
          ),
          isNull,
        );
        expect(
          tryResolvePureUiUrlSchemeRoute(
            'tallyisle://smartbill?text=瑞幸咖啡18.50元&mode=auto',
          ),
          isNull,
        );
        expect(
          tryResolvePureUiUrlSchemeRoute(
            'tallyisle://smartbill?text=瑞幸咖啡18.50元&mode=draft',
          ),
          isNull,
        );
        expect(
          tryResolvePureUiUrlSchemeRoute(
            'tallyisle://stat?year=2026&book=家庭账本',
          ),
          isNull,
        );
        expect(
          tryResolvePureUiUrlSchemeRoute(
            'tallyisle://newbill?type=0&money=10.00&curr=USD',
          ),
          isNull,
        );
        expect(
          tryResolvePureUiUrlSchemeRoute(
            'tallyisle://newbill?type=0&money=18.50&asset1=云端储蓄卡',
          ),
          isNull,
        );
        expect(
          tryResolvePureUiUrlSchemeRoute(
            'tallyisle://newbill?type=0&money=18.50&category=餐饮',
          ),
          isNull,
        );
        expect(
          tryResolvePureUiUrlSchemeRoute(
            'tallyisle://newbill?type=0&money=18.50&tags=早餐',
          ),
          isNull,
        );
        expect(tryResolvePureUiUrlSchemeRoute('tallyisle://unknown'), isNull);
      },
    );

    test(
      'P2-RES-01 unsigned direction disambiguation & accessibility detail-page cues',
      () {
        final now = DateTime(2026, 12, 4, 12, 0).millisecondsSinceEpoch;

        // 1. Explicit payment completion header locks to expense even when item contains "工资"
        final salaryBag = parsePaymentText(
          '微信支付\n付款成功\n商品说明：工资条密封袋\n实付金额：¥15.00',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
        )!;
        expect(salaryBag.recordType, RecordType.expense);
        expect(salaryBag.money.storageMinor, BigInt.from(1500));
        expect(salaryBag.merchant, '工资条密封袋');

        // 2. Explicit merchant collection / QR incoming / bank transfer-in stay income even with 商户名称： / 收款人：
        final merchantCollect = parsePaymentText(
          '微信收款助手\n商家收款 ¥25.00\n商户名称：老张早餐铺\n收款人：张三',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
        )!;
        expect(merchantCollect.recordType, RecordType.income);
        expect(merchantCollect.money.storageMinor, BigInt.from(2500));
        expect(merchantCollect.merchant, '老张早餐铺');

        final qrCollect = parsePaymentText(
          '二维码收款到账\n商户名称：便民小店\n收款金额：¥18.50',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
        )!;
        expect(qrCollect.recordType, RecordType.income);
        expect(qrCollect.money.storageMinor, BigInt.from(1850));

        final transferIn = parsePaymentText(
          '【招商银行】您尾号8888账户转入人民币500.00元，收款人：王五',
          packageOrApp: 'cmb.pb',
          fallbackNowMs: now,
        )!;
        expect(transferIn.recordType, RecordType.income);
        expect(transferIn.money.storageMinor, BigInt.from(50000));

        // Paying via merchant QR code ("商家收款码") remains expense!
        final payViaQrCode = parsePaymentText(
          '支付宝通知：通过商家收款码付款 ¥15.00，商户：早餐铺',
          packageOrApp: 'com.eg.android.AlipayGphone',
          fallbackNowMs: now,
        )!;
        expect(payViaQrCode.recordType, RecordType.expense);

        // 3. Accessibility detail-page merged key-value lines & completion statuses
        final detailExpense = parsePaymentText(
          '账单详情\n-18.50\n当前状态：支付成功\n商品说明：生椰拿铁\n商户全称：瑞幸咖啡（北京）有限公司\n支付方式：招商银行信用卡(8888)\n支付时间：2026-12-04 08:35:12\n交易单号：4200001234',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
        )!;
        expect(detailExpense.recordType, RecordType.expense);
        expect(detailExpense.money.storageMinor, BigInt.from(1850));
        expect(detailExpense.merchant, '生椰拿铁');
        expect(detailExpense.accountHint1, '招商银行信用卡(8888)');
        expect(detailExpense.cardTail, '8888');
        expect(
          detailExpense.recordTimeMs,
          DateTime(2026, 12, 4, 8, 35, 12).millisecondsSinceEpoch,
        );

        final redPacketDetail = parsePaymentText(
          '红包详情\n李四的红包\n8.88元\n当前状态：已存入零钱',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
        )!;
        expect(redPacketDetail.recordType, RecordType.income);
        expect(redPacketDetail.money.storageMinor, BigInt.from(888));

        final fullRefundDetail = parsePaymentText(
          '退款详情\n商户全称：肯德基餐厅\n+28.50\n当前状态：已全额退款\n到账时间：2026-12-04 11:20:00\n交易单号：4200009999',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
        )!;
        expect(fullRefundDetail.recordType, RecordType.income);
        expect(fullRefundDetail.isRefund, isTrue);
        expect(fullRefundDetail.merchant, '肯德基餐厅');

        // Native XML / Kotlin / Swift guard checks
        final a11yXml = File(
          'android/app/src/main/res/xml/accessibility_service_config.xml',
        ).readAsStringSync();
        expect(a11yXml, contains('flagRetrieveInteractiveWindows'));
        expect(
          a11yXml,
          contains('android:canRequestEnhancedWebAccessibility="true"'),
        );

        final a11yKt = File(
          'android/app/src/main/kotlin/com/tallyisle/app/AutoBillAccessibilityService.kt',
        ).readAsStringSync();
        expect(a11yKt, contains('MAX_COLLECTED_LINES = 140'));
        expect(a11yKt, contains('isEligibleAccessibilityWindow'));
        expect(a11yKt, contains('isBillListWindow'));

        final notifierKt = File(
          'android/app/src/main/kotlin/com/tallyisle/app/AutoBillPromptNotifier.kt',
        ).readAsStringSync();
        expect(
          notifierKt,
          contains(
            r'$ROUTE_AUTO_BILL?captureId=${android.net.Uri.encode(event.captureId)}',
          ),
        );

        final intentsSwift = File(
          'ios/Runner/TallyAppIntents.swift',
        ).readAsStringSync();
        expect(intentsSwift.contains('UNMutableNotificationContent'), isFalse);
      },
    );

    test(
      'CustomRegexExtractRule engine: named/indexed groups, sandbox tester, validation, and pre-Layer-2 priority',
      () {
        final now = DateTime(2026, 12, 4, 15, 0).millisecondsSinceEpoch;
        const namedRule = CustomRegexExtractRule(
          id: 'rural_credit_1',
          name: '地方农信专属动账',
          sourceFilter: 'com.android.mms,短信',
          pattern:
              r'农信快讯：卡(?<account>\d{4})在【(?<merchant>[^】]+)】发生(?<currency>USD|CNY)?(?<amount>\d+(?:\.\d{1,2})?)，减免(?<discount>\d+(?:\.\d{1,2})?)，时点(?<time>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})',
          fixedRecordType: 'expense',
        );

        final jsonRoundTrip = CustomRegexExtractRule.fromJson(
          namedRule.toJson(),
        );
        expect(jsonRoundTrip, namedRule);

        // Sandbox tester succeeds without sourceApp or with matching sourceApp
        const sample =
            '农信快讯：卡6688在【老乡鸡快餐】发生CNY25.00，减免3.50，时点2026-12-04 12:15:30';
        final testHit = testCustomRegexRule(namedRule, sample, nowMs: now);
        expect(testHit.matched, isTrue);
        expect(testHit.parsed!.money.storageMinor, BigInt.from(2500));
        expect(testHit.parsed!.discount?.storageMinor, BigInt.from(350));
        expect(testHit.parsed!.merchant, '老乡鸡快餐');
        expect(testHit.parsed!.accountHint1, '6688');
        expect(testHit.parsed!.cardTail, '6688');
        expect(
          testHit.parsed!.recordTimeMs,
          DateTime(2026, 12, 4, 12, 15, 30).millisecondsSinceEpoch,
        );

        // Non-matching text failed by built-in strict parser succeeds when custom rule is active
        const obscureBankText = '内部饭卡扣费回执#商户=园区一食堂#扣款=14.80';
        expect(
          parsePaymentText(
            obscureBankText,
            packageOrApp: 'com.icbc',
            fallbackNowMs: now,
            strictness: AutoBillCaptureStrictness.strict,
          ),
          isNull,
        );
        const indexedRule = CustomRegexExtractRule(
          id: 'canteen_idx',
          name: '饭卡回执',
          pattern: r'商户=([^#]+)#扣款=(\d+\.\d{2})',
          fixedRecordType: 'expense',
          merchantGroup: 1,
          amountGroup: 2,
        );
        final viaCustom = parsePaymentText(
          obscureBankText,
          packageOrApp: 'com.icbc',
          fallbackNowMs: now,
          strictness: AutoBillCaptureStrictness.strict,
          customRegexRules: const [indexedRule],
        )!;
        expect(viaCustom.money.storageMinor, BigInt.from(1480));
        expect(viaCustom.merchant, '园区一食堂');

        // OTP & excludedKeywords still block BEFORE customRegexRules!
        expect(
          parsePaymentText(
            '验证码123456 商户=园区一食堂#扣款=14.80',
            fallbackNowMs: now,
            customRegexRules: const [indexedRule],
          ),
          isNull,
        );
        expect(
          parsePaymentText(
            obscureBankText,
            fallbackNowMs: now,
            excludedKeywords: const ['内部饭卡'],
            customRegexRules: const [indexedRule],
          ),
          isNull,
        );

        // Validation & normalization caps (max 50 rules, <= 500 pattern len, invalid syntax skipped)
        expect(
          () => validateCustomRegexExtractRule(
            const CustomRegexExtractRule(
              id: 'bad',
              name: '坏正则',
              pattern: '[unclosed',
            ),
          ),
          throwsA(isA<Failure>()),
        );
        expect(
          () => validateCustomRegexExtractRule(
            CustomRegexExtractRule(
              id: 'long',
              name: '超长正则',
              pattern: 'a' * 501,
            ),
          ),
          throwsA(isA<Failure>()),
        );
        final many = List.generate(
          60,
          (i) => CustomRegexExtractRule(
            id: 'r_$i',
            name: 'Rule $i',
            pattern: 'amt=(\\d+)',
          ).toJson(),
        );
        final normalized = normalizeCustomRegexExtractRules([
          ...many,
          {'id': 'broken', 'name': 'Broken', 'pattern': '(unclosed'},
        ]);
        expect(normalized, hasLength(maxCustomRegexRuleCount));
      },
    );

    test(
      'matchBankCardOrAssetByTail claims via bank_card (Priority 1) & Asset name (Priority 2) with bank-alias & card-kind disambiguation',
      () {
        const assets = <AssetTailCandidate>[
          AssetTailCandidate(id: 1, name: '日常工资卡', type: AssetType.normal),
          AssetTailCandidate(id: 2, name: '招行生活卡', type: AssetType.credit),
          AssetTailCandidate(id: 3, name: '工行备用卡', type: AssetType.normal),
          AssetTailCandidate(
            id: 4,
            name: '建设银行储蓄卡(6677)',
            type: AssetType.normal,
          ),
          AssetTailCandidate(
            id: 5,
            name: '建设银行信用卡(6677)',
            type: AssetType.credit,
          ),
        ];
        const bankCards = <BankCardTailCandidate>[
          BankCardTailCandidate(
            id: 101,
            cardType: BankCardType.debit,
            cardName: '招商银行一卡通',
            cardNo: '6225 8810 1234 8888',
            cardAssetId: 1,
          ),
          BankCardTailCandidate(
            id: 102,
            cardType: BankCardType.credit,
            cardName: '招商银行经典白',
            cardNo: '4392-2500-9999-8888',
            cardAssetId: 2,
          ),
          BankCardTailCandidate(
            id: 103,
            cardType: BankCardType.debit,
            cardName: '工商银行储蓄卡',
            cardNo: '6222020011118888',
            cardAssetId: 3,
          ),
        ];

        // Priority 1a: Disambiguates 3 cards sharing tail 8888 using bank alias ("招行" <-> "招商银行") + card kind ("信用卡")
        expect(
          matchBankCardOrAssetByTail(
            rawHint: '招行信用卡(8888)',
            bankCards: bankCards,
            assets: assets,
          ),
          2,
        );
        expect(
          matchBankCardOrAssetByTail(
            rawHint: '招行储蓄卡(8888)',
            bankCards: bankCards,
            assets: assets,
          ),
          1,
        );
        expect(
          matchBankCardOrAssetByTail(
            rawHint: '工行(8888)',
            bankCards: bankCards,
            assets: assets,
          ),
          3,
        );

        // Priority 1b: Still ambiguous (both CMB debit & credit end in 8888, no card kind cue) -> returns null!
        expect(
          matchBankCardOrAssetByTail(
            rawHint: '招商银行(8888)',
            bankCards: bankCards,
            assets: assets,
          ),
          isNull,
        );

        // Bank conflict -> returns null instead of claiming wrong bank's card
        expect(
          matchBankCardOrAssetByTail(
            rawHint: '中国银行(6677)',
            bankCards: bankCards,
            assets: assets,
          ),
          isNull,
        );

        // Priority 2: Asset name containing tail 6677 disambiguated by card kind
        expect(
          matchBankCardOrAssetByTail(
            rawHint: '建行信用卡(6677)',
            bankCards: bankCards,
            assets: assets,
          ),
          5,
        );
        expect(
          matchBankCardOrAssetByTail(
            rawHint: '建行借记卡(6677)',
            bankCards: bankCards,
            assets: assets,
          ),
          4,
        );
        // Ambiguous without card kind -> null
        expect(
          matchBankCardOrAssetByTail(
            rawHint: '尾号6677',
            bankCards: bankCards,
            assets: assets,
          ),
          isNull,
        );

        // AutoBillDraft.captureId ('cid') round-trip
        final draft = AutoBillDraft(
          money: Money.minor(BigInt.from(1850)),
          recordTimeMs: 1762845000000,
          sourceApp: 'com.tencent.mm',
          captureId: 'cap_1762845000000_1_abc',
        );
        final parsedDraft = AutoBillDraft.parse(
          draft.encode(),
          fallbackNowMs: 1762845000000,
        );
        expect(parsedDraft.captureId, 'cap_1762845000000_1_abc');
      },
    );
  });
}
