import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/smart_bill_nlp_rules.dart';

void main() {
  // 2026-11-11 14:00 local.
  final now = DateTime(2026, 11, 11, 14, 0);
  final nowMs = now.millisecondsSinceEpoch;
  BigInt minor(SmartBillParseResult? r) => r!.money.storageMinor;

  group('parseChineseInteger', () {
    test('standard and colloquial numerals', () {
      expect(parseChineseInteger('三十二'), BigInt.from(32));
      expect(parseChineseInteger('十五'), BigInt.from(15));
      expect(parseChineseInteger('一百零五'), BigInt.from(105));
      expect(parseChineseInteger('两千五'), BigInt.from(2500));
      expect(parseChineseInteger('三万五'), BigInt.from(35000));
      expect(parseChineseInteger('二十万'), BigInt.from(200000));
      expect(parseChineseInteger('一千二百三'), BigInt.from(1230));
      expect(parseChineseInteger('三四'), isNull);
      expect(parseChineseInteger('abc'), isNull);
    });
  });

  group('parseNaturalLanguageBill amounts (exact Money, zero double)', () {
    test('arabic, 块/毛 colloquial and chinese numerals', () {
      expect(
        minor(parseNaturalLanguageBill('午饭18.5', nowMs: nowMs)),
        BigInt.from(1850),
      );
      expect(
        minor(parseNaturalLanguageBill('奶茶18块5', nowMs: nowMs)),
        BigInt.from(1850),
      );
      expect(
        minor(parseNaturalLanguageBill('矿泉水9毛5', nowMs: nowMs)),
        BigInt.from(95),
      );
      expect(
        minor(parseNaturalLanguageBill('打车三十二块八', nowMs: nowMs)),
        BigInt.from(3280),
      );
      expect(
        minor(parseNaturalLanguageBill('收到工资8,500元', nowMs: nowMs)),
        BigInt.from(850000),
      );
      expect(
        minor(parseNaturalLanguageBill('超市 ¥ 66.66', nowMs: nowMs)),
        BigInt.from(6666),
      );
      expect(
        minor(parseNaturalLanguageBill('房租两千五百块', nowMs: nowMs)),
        BigInt.from(250000),
      );
    });

    test('ignores time/card digits and rejects text without amount', () {
      final r = parseNaturalLanguageBill('昨晚9点半吃火锅花了128', nowMs: nowMs)!;
      expect(r.money.storageMinor, BigInt.from(12800));
      final card = parseNaturalLanguageBill('尾号1234消费 买菜 35', nowMs: nowMs)!;
      expect(card.money.storageMinor, BigInt.from(3500));
      expect(parseNaturalLanguageBill('今天天气不错', nowMs: nowMs), isNull);
      expect(parseNaturalLanguageBill('', nowMs: nowMs), isNull);
    });
  });

  group('parseNaturalLanguageBill semantics', () {
    test('spec vector: 昨天早饭买煎饼微信花了9块5', () {
      final r = parseNaturalLanguageBill(
        '昨天早饭买煎饼微信花了9块5',
        nowMs: nowMs,
        categoryNames: const ['餐饮', '交通'],
        assetNames: const ['微信钱包', '招商银行储蓄卡'],
      )!;
      expect(r.recordType, RecordType.expense);
      expect(r.money, Money.minor(BigInt.from(950)));
      expect(
        r.recordTimeMs,
        DateTime(2026, 11, 10, 8, 0).millisecondsSinceEpoch,
      );
      expect(r.hasExplicitTime, isTrue);
      expect(r.assetHint, '微信钱包');
      expect(r.categoryHint, '餐饮');
      expect(r.remark, '买煎饼');
      expect(r.confidence, SmartBillConfidence.high);
    });

    test('早饭包子8.5微信 keeps now time and extracts remark', () {
      final r = parseNaturalLanguageBill(
        '早饭包子8.5微信',
        nowMs: nowMs,
        assetNames: const ['微信'],
      )!;
      expect(r.money.storageMinor, BigInt.from(850));
      expect(r.recordTimeMs, nowMs);
      expect(r.hasExplicitTime, isFalse);
      expect(r.assetHint, '微信');
      expect(r.categoryHint, '餐饮');
      expect(r.remark, '包子');
    });

    test('relative time words', () {
      int at(String text) =>
          parseNaturalLanguageBill(text, nowMs: nowMs)!.recordTimeMs;
      expect(at('今早8点豆浆5元'), DateTime(2026, 11, 11, 8).millisecondsSinceEpoch);
      expect(
        at('昨晚9点半烧烤88元'),
        DateTime(2026, 11, 10, 21, 30).millisecondsSinceEpoch,
      );
      expect(
        at('前天下午3点电影票45元'),
        DateTime(2026, 11, 9, 15).millisecondsSinceEpoch,
      );
      expect(at('今天买菜30元'), DateTime(2026, 11, 11, 14).millisecondsSinceEpoch);
      expect(
        at('11月3日 加油300元'),
        DateTime(2026, 11, 3, 14).millisecondsSinceEpoch,
      );
    });

    test('direction: income, refund and transfer with from/to assets', () {
      final income = parseNaturalLanguageBill(
        '收到工资8500元',
        nowMs: nowMs,
        categoryNames: const ['工资', '奖金'],
      )!;
      expect(income.recordType, RecordType.income);
      expect(income.categoryHint, '工资');

      final refund = parseNaturalLanguageBill('淘宝退回23.5', nowMs: nowMs)!;
      expect(refund.recordType, RecordType.income);

      final transfer = parseNaturalLanguageBill(
        '从招行转到余额宝500元',
        nowMs: nowMs,
        assetNames: const ['招商银行储蓄卡', '余额宝'],
      )!;
      expect(transfer.recordType, RecordType.transfer);
      expect(transfer.assetHint, '招商银行储蓄卡');
      expect(transfer.toAssetHint, '余额宝');
      expect(transfer.money.storageMinor, BigInt.from(50000));
    });

    test('bank colloquial alias maps onto real asset name', () {
      final r = parseNaturalLanguageBill(
        '招行卡刷了加油费300',
        nowMs: nowMs,
        assetNames: const ['招商银行信用卡', '现金'],
      )!;
      expect(r.assetHint, '招商银行信用卡');
      expect(r.categoryHint, '交通');
      expect(r.remark, '加油费');
    });
  });

  group('AutoBillSettings & AiBillParserConfig codecs', () {
    test('settings defaults and roundtrip', () {
      const defaults = AutoBillSettings();
      expect(defaults.enableNotificationCapture, isTrue);
      expect(defaults.enableAccessibilityCapture, isTrue);
      expect(defaults.promptMode, AutoBillPromptMode.notification);
      expect(defaults.autoConfirmMatchedRules, isFalse);
      expect(defaults.showHomeDraftBanner, isTrue);
      expect(AutoBillSettings.parse(null), defaults);
      expect(AutoBillSettings.parse('not json'), defaults);

      final custom = defaults.copyWith(
        promptMode: AutoBillPromptMode.overlay,
        autoConfirmMatchedRules: true,
        enableAccessibilityCapture: false,
        excludedKeywords: [
          ' 收款分析 ',
          '',
          '生意兴隆',
          '收款分析',
          'PromoTag',
          'promotag',
        ],
      );
      expect(custom.excludedKeywords, ['收款分析', '生意兴隆', 'PromoTag']);
      expect(AutoBillSettings.parse(custom.encode()), custom);
      expect(custom.encode(), contains('"androidPromptMode":"overlay"'));
      expect(
        custom.encode(),
        contains('"excludedKeywords":["收款分析","生意兴隆","PromoTag"]'),
      );

      // Backward compatibility when excludedKeywords is absent in legacy JSON
      final legacy = AutoBillSettings.parse(
        '{"v":1,"enableNotificationCapture":true,"androidPromptMode":"silent"}',
      );
      expect(legacy.excludedKeywords, isEmpty);
      expect(legacy.promptMode, AutoBillPromptMode.silent);

      // Max 40 runes per keyword and max 50 keywords enforced
      final overlong = '甲' * 55;
      final sixty = [overlong, for (var i = 0; i < 60; i++) 'kw_$i'];
      final normalized = normalizeAutoBillExcludedKeywords(sixty);
      expect(normalized, hasLength(50));
      expect(normalized.first.runes.length, 40);
      expect(normalized.last, 'kw_48');
    });

    test('AI config validation and chat completions URI', () {
      const off = AiBillParserConfig();
      expect(off.isConfigured, isFalse);
      expect(off.fallbackOnly, isTrue);
      const on = AiBillParserConfig(
        enabled: true,
        baseUrl: 'https://api.deepseek.com/v1/',
        apiKey: 'k',
        model: 'deepseek-chat',
      );
      expect(on.isConfigured, isTrue);
      expect(
        on.chatCompletionsUri.toString(),
        'https://api.deepseek.com/v1/chat/completions',
      );
      expect(AiBillParserConfig.parse(on.encode()), on.validated());
      expect(
        () => const AiBillParserConfig(enabled: true, model: 'x').validated(),
        throwsA(isA<Failure>()),
      );
      expect(
        () => const AiBillParserConfig(baseUrl: 'ftp://x').validated(),
        throwsA(isA<Failure>()),
      );
    });

    test('AI JSON response: exact amounts, fences, invalid items skipped', () {
      const reply = '''```json
{"bills":[
  {"type":"expense","amount":18.50,"time":"2026-11-10 09:15","category":"餐饮","account":"微信","remark":"瑞幸咖啡"},
  {"type":"income","amount":"8,500.00","remark":"工资"},
  {"type":"expense","amount":"-0"},
  {"type":"expense","amount":"abc"}
]}
```''';
      final bills = parseAiBillJsonResponse(reply, nowMs: nowMs);
      expect(bills, hasLength(2));
      expect(bills[0].money, Money.minor(BigInt.from(1850)));
      expect(bills[0].recordType, RecordType.expense);
      expect(
        bills[0].recordTimeMs,
        DateTime(2026, 11, 10, 9, 15).millisecondsSinceEpoch,
      );
      expect(bills[0].assetHint, '微信');
      expect(bills[0].categoryHint, '餐饮');
      expect(bills[0].source, 'ai');
      expect(bills[1].recordType, RecordType.income);
      expect(bills[1].money.storageMinor, BigInt.from(850000));
      expect(bills[1].recordTimeMs, nowMs);

      // 0.1 + 0.2 style float literals stay exact (no double round-trip).
      final exact = parseAiBillJsonResponse(
        '{"amount":0.30,"type":"expense"}',
        nowMs: nowMs,
      );
      expect(exact.single.money.storageMinor, BigInt.from(30));

      expect(
        () => parseAiBillJsonResponse('{"bills":[]}', nowMs: nowMs),
        throwsA(isA<Failure>()),
      );
      expect(
        () => parseAiBillJsonResponse('no json here', nowMs: nowMs),
        throwsA(isA<Failure>()),
      );
      expect(
        () => parseAiBillJsonResponse(
          '{"amount":"88888888888.01"}',
          nowMs: nowMs,
        ),
        throwsA(isA<Failure>()),
      );
    });

    test('buildAiBillParserMessages embeds pick lists', () {
      final msgs = buildAiBillParserMessages(
        '早饭8元',
        nowMs: nowMs,
        categoryNames: const ['餐饮'],
        assetNames: const ['微信'],
      );
      expect(msgs, hasLength(2));
      expect(msgs.first['role'], 'system');
      expect(msgs.first['content'], contains('餐饮'));
      expect(msgs.first['content'], contains('2026-11-11 14:00'));
      expect(msgs.first['content'], contains('卡包'));
      expect(msgs.first['content'], contains('{"bills":[]}'));
      expect(msgs.last['content'], '早饭8元');
    });

    test(
      'F-13 regressions: 万/千 multipliers, 五角场 place-name guard, 零/半 fractions, and interest/advance directions',
      () {
        final bonus = parseNaturalLanguageBill('发年终奖3.5万元', nowMs: nowMs);
        expect(bonus, isNotNull);
        expect(bonus!.recordType, RecordType.income);
        expect(bonus.money.storageMinor, BigInt.from(3500000));

        final shorthandWan = parseNaturalLanguageBill('装修款付了3万5', nowMs: nowMs);
        expect(shorthandWan, isNotNull);
        expect(shorthandWan!.recordType, RecordType.expense);
        expect(shorthandWan.money.storageMinor, BigInt.from(3500000));

        final shorthandQian = parseNaturalLanguageBill(
          '买手机花了2千5',
          nowMs: nowMs,
        );
        expect(shorthandQian, isNotNull);
        expect(shorthandQian!.money.storageMinor, BigInt.from(250000));

        final decimalQian = parseNaturalLanguageBill('房租1.2千元', nowMs: nowMs);
        expect(decimalQian, isNotNull);
        expect(decimalQian!.money.storageMinor, BigInt.from(120000));

        final wujiaochang = parseNaturalLanguageBill('五角场吃面 28', nowMs: nowMs);
        expect(wujiaochang, isNotNull);
        expect(wujiaochang!.money.storageMinor, BigInt.from(2800));
        expect(wujiaochang.remark, contains('五角场'));

        final starAnise = parseNaturalLanguageBill('买八角2.5元', nowMs: nowMs);
        expect(starAnise, isNotNull);
        expect(starAnise!.money.storageMinor, BigInt.from(250));

        final zeroFen = parseNaturalLanguageBill('早饭9块零5分', nowMs: nowMs);
        expect(zeroFen, isNotNull);
        expect(zeroFen!.money.storageMinor, BigInt.from(905));

        final chineseZeroFen = parseNaturalLanguageBill(
          '买水九块零五分',
          nowMs: nowMs,
        );
        expect(chineseZeroFen, isNotNull);
        expect(chineseZeroFen!.money.storageMinor, BigInt.from(905));

        final halfYuan = parseNaturalLanguageBill('煎饼9块半', nowMs: nowMs);
        expect(halfYuan, isNotNull);
        expect(halfYuan!.money.storageMinor, BigInt.from(950));

        final chineseHalf = parseNaturalLanguageBill('豆浆九块半', nowMs: nowMs);
        expect(chineseHalf, isNotNull);
        expect(chineseHalf!.money.storageMinor, BigInt.from(950));

        final mortgageInterest = parseNaturalLanguageBill(
          '还房贷利息 1850元',
          nowMs: nowMs,
        );
        expect(mortgageInterest, isNotNull);
        expect(mortgageInterest!.recordType, RecordType.expense);

        final advanceExpense = parseNaturalLanguageBill(
          '出差垫付报销款 320元',
          nowMs: nowMs,
        );
        expect(advanceExpense, isNotNull);
        expect(advanceExpense!.recordType, RecordType.expense);

        final sendRedPacket = parseNaturalLanguageBill(
          '过年发红包 200元',
          nowMs: nowMs,
        );
        expect(sendRedPacket, isNotNull);
        expect(sendRedPacket!.recordType, RecordType.expense);

        final taobaoRefund = parseNaturalLanguageBill(
          '淘宝退回 23.5元',
          nowMs: nowMs,
        );
        expect(taobaoRefund, isNotNull);
        expect(taobaoRefund!.recordType, RecordType.income);

        final cnCompoundWan = parseNaturalLanguageBill(
          '发年终奖两万三千五',
          nowMs: nowMs,
        );
        expect(cnCompoundWan, isNotNull);
        expect(cnCompoundWan!.recordType, RecordType.income);
        expect(cnCompoundWan.money.storageMinor, BigInt.from(2350000));

        final mixedWanQian = parseNaturalLanguageBill(
          '装修款付了1万2千5',
          nowMs: nowMs,
        );
        expect(mixedWanQian, isNotNull);
        expect(mixedWanQian!.money.storageMinor, BigInt.from(1250000));

        final stepsNotMoney = parseNaturalLanguageBill(
          '今天走了1.5万步买水花了3块',
          nowMs: nowMs,
        );
        expect(stepsNotMoney, isNotNull);
        expect(stepsNotMoney!.money.storageMinor, BigInt.from(300));

        final wandaMall = parseNaturalLanguageBill('万达广场吃饭 120', nowMs: nowMs);
        expect(wandaMall, isNotNull);
        expect(wandaMall!.money.storageMinor, BigInt.from(12000));

        final bareStarAnise = parseNaturalLanguageBill('买八角 12', nowMs: nowMs);
        expect(bareStarAnise, isNotNull);
        expect(bareStarAnise!.money.storageMinor, BigInt.from(1200));

        final landlordRefundToMe = parseNaturalLanguageBill(
          '房东退回押金给我 500',
          nowMs: nowMs,
        );
        expect(landlordRefundToMe, isNotNull);
        expect(landlordRefundToMe!.recordType, RecordType.income);

        final refundDepositToTenant = parseNaturalLanguageBill(
          '退回押金给租客 500',
          nowMs: nowMs,
        );
        expect(refundDepositToTenant, isNotNull);
        expect(refundDepositToTenant!.recordType, RecordType.expense);

        final paySalaryOut = parseNaturalLanguageBill(
          '发工资给阿姨 5000',
          nowMs: nowMs,
        );
        expect(paySalaryOut, isNotNull);
        expect(paySalaryOut!.recordType, RecordType.expense);
      },
    );

    test(
      'colloquial dual-account spoken transfer syntax (forward, 把, preposition repay/top-up, target-first repay)',
      () {
        const assets = <String>[
          '招商银行储蓄卡',
          '招商银行信用卡',
          '工商银行储蓄卡',
          '建设银行储蓄卡',
          '微信零钱',
          '零钱通',
          '余额宝',
        ];

        final fwd1 = parseNaturalLanguageBill(
          '招行储蓄卡转零钱通1000',
          nowMs: nowMs,
          assetNames: assets,
        )!;
        expect(fwd1.recordType, RecordType.transfer);
        expect(fwd1.assetHint, '招商银行储蓄卡');
        expect(fwd1.toAssetHint, '零钱通');
        expect(fwd1.money.storageMinor, BigInt.from(100000));

        final fwdBa = parseNaturalLanguageBill(
          '把余额宝的500转微信',
          nowMs: nowMs,
          assetNames: assets,
        )!;
        expect(fwdBa.recordType, RecordType.transfer);
        expect(fwdBa.assetHint, '余额宝');
        expect(fwdBa.toAssetHint, '微信零钱');
        expect(fwdBa.money.storageMinor, BigInt.from(50000));

        final fwdFromTo = parseNaturalLanguageBill(
          '从工行卡转2000到建行卡',
          nowMs: nowMs,
          assetNames: assets,
        )!;
        expect(fwdFromTo.recordType, RecordType.transfer);
        expect(fwdFromTo.assetHint, '工商银行储蓄卡');
        expect(fwdFromTo.toAssetHint, '建设银行储蓄卡');
        expect(fwdFromTo.money.storageMinor, BigInt.from(200000));

        final withdraw = parseNaturalLanguageBill(
          '微信零钱提现800到招行卡',
          nowMs: nowMs,
          assetNames: const ['微信零钱', '招商银行储蓄卡'],
        )!;
        expect(withdraw.recordType, RecordType.transfer);
        expect(withdraw.assetHint, '微信零钱');
        expect(withdraw.toAssetHint, '招商银行储蓄卡');
        expect(withdraw.money.storageMinor, BigInt.from(80000));

        final prepRepay = parseNaturalLanguageBill(
          '用招行储蓄卡还招行信用卡3500',
          nowMs: nowMs,
          assetNames: assets,
        )!;
        expect(prepRepay.recordType, RecordType.transfer);
        expect(prepRepay.assetHint, '招商银行储蓄卡');
        expect(prepRepay.toAssetHint, '招商银行信用卡');
        expect(prepRepay.money.storageMinor, BigInt.from(350000));

        final prepTopUp = parseNaturalLanguageBill(
          '拿微信给零钱通充200',
          nowMs: nowMs,
          assetNames: assets,
        )!;
        expect(prepTopUp.recordType, RecordType.transfer);
        expect(prepTopUp.assetHint, '微信零钱');
        expect(prepTopUp.toAssetHint, '零钱通');
        expect(prepTopUp.money.storageMinor, BigInt.from(20000));

        final targetFirstRepay = parseNaturalLanguageBill(
          '招行信用卡还款3500从招行储蓄卡扣',
          nowMs: nowMs,
          assetNames: assets,
        )!;
        expect(targetFirstRepay.recordType, RecordType.transfer);
        expect(targetFirstRepay.assetHint, '招商银行储蓄卡');
        expect(targetFirstRepay.toAssetHint, '招商银行信用卡');
        expect(targetFirstRepay.money.storageMinor, BigInt.from(350000));

        // Without user assetNames list, raw spoken hints still disambiguate cleanly.
        final rawRepay = parseNaturalLanguageBill(
          '招行信用卡还款3500从招行储蓄卡扣',
          nowMs: nowMs,
        )!;
        expect(rawRepay.recordType, RecordType.transfer);
        expect(rawRepay.assetHint, '招行储蓄卡');
        expect(rawRepay.toAssetHint, '招行信用卡');
      },
    );

    test(
      'AutoBillSettings voice fields, VoiceLongPressMode dual modes, and forward-compatible customRegexRules round-trip',
      () {
        const defaults = AutoBillSettings();
        expect(defaults.voiceLongPressQuickRecord, isFalse);
        expect(defaults.voiceLongPressMode, VoiceLongPressMode.holdToTalk);
        expect(defaults.voiceAutoConfirmWhenComplete, isFalse);
        expect(defaults.voiceKeepRawTranscriptRemark, isFalse);
        expect(VoiceLongPressMode.holdToTalk.label, '按住直接录音');
        expect(VoiceLongPressMode.openSheetFirst.label, '弹出面板再录');
        expect(
          VoiceLongPressMode.fromWireKey('openSheetFirst'),
          VoiceLongPressMode.openSheetFirst,
        );
        expect(
          VoiceLongPressMode.fromWireKey('open_sheet_first'),
          VoiceLongPressMode.openSheetFirst,
        );
        expect(
          VoiceLongPressMode.fromWireKey('unknown_mode'),
          VoiceLongPressMode.holdToTalk,
        );
        expect(
          VoiceLongPressMode.fromWireKey(null),
          VoiceLongPressMode.holdToTalk,
        );

        // Legacy saved JSON lacking voiceLongPressMode falls back to holdToTalk
        const rawWithCustomRegex =
            '{"v":1,"enableNotificationCapture":true,"voiceLongPressQuickRecord":true,"customRegexRules":[{"id":"cmb1","name":"招行专属","pattern":"消费(?<amount>\\\\d+\\\\.\\\\d{2})"}]}';
        final parsed = AutoBillSettings.parse(rawWithCustomRegex);
        expect(parsed.voiceLongPressQuickRecord, isTrue);
        expect(parsed.voiceLongPressMode, VoiceLongPressMode.holdToTalk);
        expect(parsed.extraJson.containsKey('voiceLongPressMode'), isFalse);

        final updated = parsed.copyWith(
          voiceLongPressQuickRecord: true,
          voiceLongPressMode: VoiceLongPressMode.openSheetFirst,
          voiceAutoConfirmWhenComplete: true,
          voiceKeepRawTranscriptRemark: true,
        );
        expect(updated, isNot(equals(parsed)));
        expect(updated.hashCode, isNot(equals(parsed.hashCode)));

        final reEncoded = updated.encode();
        expect(reEncoded, contains('"voiceLongPressMode":"openSheetFirst"'));
        expect(reEncoded, contains('"customRegexRules"'));
        expect(reEncoded, contains('"id":"cmb1"'));
        final roundTripped = AutoBillSettings.parse(reEncoded);
        expect(roundTripped, equals(updated));
        expect(roundTripped.hashCode, equals(updated.hashCode));
        expect(roundTripped.voiceLongPressQuickRecord, isTrue);
        expect(
          roundTripped.voiceLongPressMode,
          VoiceLongPressMode.openSheetFirst,
        );
        expect(roundTripped.voiceAutoConfirmWhenComplete, isTrue);
        expect(roundTripped.voiceKeepRawTranscriptRemark, isTrue);
        expect(
          AutoBillSettings.fromJson(updated.toJson()),
          equals(roundTripped),
        );

        final disabledRoundTrip = AutoBillSettings.parse(
          roundTripped.copyWith(voiceLongPressQuickRecord: false).encode(),
        );
        expect(disabledRoundTrip.voiceLongPressQuickRecord, isFalse);
        expect(
          disabledRoundTrip.voiceLongPressMode,
          VoiceLongPressMode.openSheetFirst,
        );
      },
    );

    test(
      'Multi-protocol AiBillParserConfig, 8 presets, customHeaders, and customPrompt',
      () {
        expect(aiProviderPresets, hasLength(8));
        for (final preset in aiProviderPresets) {
          expect(preset.baseUrl, startsWith('http'));
          expect(preset.exampleModel, isNotEmpty);
        }

        const claudeCfg = AiBillParserConfig(
          enabled: true,
          protocol: AiApiProtocol.anthropicMessages,
          baseUrl: 'https://api.anthropic.com/',
          apiKey: 'sk-ant-test',
          model: 'claude-3-5-haiku-latest',
          customPrompt: '  瑞幸咖啡归入零食饮料  ',
          customHeaders: {'X-Trace-Id': 'trace-1'},
        );
        expect(
          claudeCfg.resolveEndpointUri().toString(),
          'https://api.anthropic.com/v1/messages',
        );
        expect(
          AiBillParserConfig.parse(claudeCfg.encode()),
          claudeCfg.validated(),
        );

        const geminiCfg = AiBillParserConfig(
          enabled: true,
          protocol: AiApiProtocol.geminiGenerateContent,
          baseUrl: 'https://generativelanguage.googleapis.com',
          apiKey: 'gm-key',
          model: 'models/gemini-2.0-flash',
        );
        expect(
          geminiCfg.resolveEndpointUri().toString(),
          'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.0-flash:generateContent',
        );

        const ollamaCfg = AiBillParserConfig(
          enabled: true,
          protocol: AiApiProtocol.ollamaChat,
          baseUrl: 'http://127.0.0.1:11434',
          model: 'qwen2.5:7b',
        );
        expect(ollamaCfg.isConfigured, isTrue);
        expect(
          ollamaCfg.resolveEndpointUri().toString(),
          'http://127.0.0.1:11434/api/chat',
        );

        final msgs = buildAiBillParserMessages(
          '瑞幸生椰拿铁 9.9',
          nowMs: nowMs,
          customPrompt: '瑞幸一律归为咖啡茶饮，默认微信零钱',
        );
        expect(msgs.first['content'], contains('瑞幸一律归为咖啡茶饮'));
        expect(msgs.first['content'], contains('{"bills":[]}'));
      },
    );
  });
}
