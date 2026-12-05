import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/auto_map_rules.dart';
import 'package:tallyisle/domain/rules/category_lexicon_rules.dart';
import 'package:tallyisle/domain/rules/ocr_bill_rules.dart';
import 'package:tallyisle/domain/rules/smart_bill_nlp_rules.dart';
import 'package:tallyisle/domain/rules/template_card_rules.dart'
    show BankCardType;

typedef _MockCat = ({int id, String name, int parentId, int type, bool hide});

void main() {
  group('P0-1 / P1-1 / P1-4: Custom Regex safety, dialect parity & discount math', () {
    test(
      'ReDoS nested quantifiers, backreferences, and empty-match patterns are blocked fast',
      () {
        const evilPatterns = <String>[
          r'消费\s*(?<amount>(a+)+)$',
          r'(?<amount>((a|a)+))$',
          r'(?<amount>((?:a)|(?:a))+)',
          r'(?<amount>([0-9]+)*)$',
          r'(?<tag>\w+)消费(?<amount>\d+)\1',
          r'(?<tag>\w+)消费(?<amount>\d+)\k<tag>',
          r'(?<=消费\s+)(?<amount>\d+\.\d{2})',
          r'.*a.*b.*c.*d.*(?<amount>\d+)',
          r'(?<amount>\d*)',
          r'(?<amount>.*)',
        ];
        for (final p in evilPatterns) {
          expect(
            () => validateCustomRegexExtractRule(
              CustomRegexExtractRule(id: 'evil', name: 'Evil', pattern: p),
            ),
            throwsA(isA<Failure>()),
            reason: 'Pattern should be rejected: $p',
          );
        }

        // Dialect parity between Dart ECMA-262 and Android java.util.regex.Pattern
        const divergentPatterns = <String>[
          r'(?<pay_amount>\d+\.\d{2})', // underscore in group name rejected by ICU
          r'(?<金额>\d+\.\d{2})', // non-ASCII group name rejected by ICU
          r'消费{(?<amount>\d+\.\d{2})}', // unescaped literal { rejected by ICU
          r'商户(?<merchant>[^]+)金额(?<amount>\d+)', // JS-only [^]
          r'\[(?<merchant>[^]]+)\](?<amount>\d+)', // unescaped ] inside [...] diverges
          r'(?i)usd\s*(?<amount>\d+\.\d{2})', // inline flag rejected by Dart RegExp
        ];
        for (final p in divergentPatterns) {
          expect(
            () => validateCustomRegexExtractRule(
              CustomRegexExtractRule(id: 'div', name: 'Divergent', pattern: p),
            ),
            throwsA(isA<Failure>()),
            reason: 'Cross-engine divergent pattern should be rejected: $p',
          );
        }

        expect(maxCustomRegexSampleInputLength, 2000);
      },
    );

    test(
      'P1-1: explicit discount group upgrades net paid to gross instead of double-deducting',
      () {
        final now = DateTime(2026, 12, 5, 12, 0).millisecondsSinceEpoch;
        const netRule = CustomRegexExtractRule(
          id: 'canteen_net',
          name: '餐补实付通知',
          pattern: r'实付金额：¥(?<amount>\d+\.\d{2})，餐补优惠：¥(?<discount>\d+\.\d{2})',
          fixedRecordType: 'expense',
        );
        final netRes = testCustomRegexRule(
          netRule,
          '实付金额：¥15.00，餐补优惠：¥5.00',
          nowMs: now,
        );
        expect(netRes.matched, isTrue);
        // Gross upgraded to 20.00 so net = 20.00 - 5.00 = 15.00 (never 10.00!)
        expect(netRes.parsed!.money.storageMinor, BigInt.from(2000));
        expect(netRes.parsed!.discount!.storageMinor, BigInt.from(500));

        const grossRule = CustomRegexExtractRule(
          id: 'canteen_gross',
          name: '餐卡消费原价通知',
          pattern: r'消费金额：¥(?<amount>\d+\.\d{2})，餐补优惠：¥(?<discount>\d+\.\d{2})',
          fixedRecordType: 'expense',
        );
        final grossRes = testCustomRegexRule(
          grossRule,
          '智慧餐卡通知：档口：川湘小炒，消费金额：¥20.00，餐补优惠：¥5.00',
          nowMs: now,
        );
        expect(grossRes.matched, isTrue);
        expect(grossRes.parsed!.money.storageMinor, BigInt.from(2000));
        expect(grossRes.parsed!.discount!.storageMinor, BigInt.from(500));
      },
    );

    test(
      'P1-1: myriad comma grouping 1,2345.67 is parsed accurately without truncation',
      () {
        final now = DateTime(2026, 12, 5, 12, 0).millisecondsSinceEpoch;
        const rule = CustomRegexExtractRule(
          id: 'myriad',
          name: '万位分节金额',
          pattern: r'实扣[：:]\s*(?<amount>[\d,]+\.\d{2})',
          fixedRecordType: 'expense',
        );
        final ok = testCustomRegexRule(rule, '大额采购实扣：1,2345.67元', nowMs: now);
        expect(ok.matched, isTrue);
        expect(ok.parsed!.money.storageMinor, BigInt.from(1234567));

        final corrupt = testCustomRegexRule(
          rule,
          '损坏数字实扣：1,23.45元',
          nowMs: now,
        );
        expect(corrupt.matched, isFalse);
      },
    );

    test(
      'P1-1 & P1-4: anti-noise gates block WeChat chat & unpaid text before custom regex, and sandbox reports source mismatch',
      () {
        final now = DateTime(2026, 12, 5, 12, 0).millisecondsSinceEpoch;
        const broadRule = CustomRegexExtractRule(
          id: 'broad_amt',
          name: '宽泛消费提取',
          pattern: r'消费\s*(?<amount>\d+(?:\.\d{1,2})?)\s*元',
          fixedRecordType: 'expense',
        );
        // Ordinary WeChat friend chat must never trigger custom regex
        expect(
          parsePaymentText(
            '张三\n今天中午消费 50.00 元真贵',
            packageOrApp: 'com.tencent.mm',
            fallbackNowMs: now,
            customRegexRules: const [broadRule],
          ),
          isNull,
        );
        // Unpaid order reminder must never trigger custom regex
        expect(
          parsePaymentText(
            '订单待付款：请在15分钟内完成支付，消费 50.00 元',
            packageOrApp: 'com.company.canteen',
            fallbackNowMs: now,
            customRegexRules: const [broadRule],
            customRegexOnly: true,
          ),
          isNull,
        );
        expect(
          canCustomRegexInspectUnlistedPackage('com.company.canteen', const [
            broadRule,
          ]),
          isTrue,
        );
        expect(
          canCustomRegexInspectUnlistedPackage('com.tencent.mm', const [
            broadRule,
          ]),
          isFalse,
        );
        expect(
          canCustomRegexInspectUnlistedPackage('com.tallyisle.app', const [
            broadRule,
          ]),
          isFalse,
        );

        const filteredRule = CustomRegexExtractRule(
          id: 'filtered',
          name: '限定包名',
          sourceFilter: 'com.company.canteen',
          pattern: r'消费\s*(?<amount>\d+(?:\.\d{1,2})?)\s*元',
        );
        final noSourceSample = testCustomRegexRule(
          filteredRule,
          '消费 18.00 元',
          nowMs: now,
        );
        expect(noSourceSample.matched, isTrue);
        expect(noSourceSample.sourceMatched, isFalse);

        final wrongSourceSample = testCustomRegexRule(
          filteredRule,
          '消费 18.00 元',
          sourceApp: 'com.other.app',
          nowMs: now,
        );
        expect(wrongSourceSample.matched, isFalse);
        expect(wrongSourceSample.sourceMatched, isFalse);

        // Package-scoped sourceFilter only allows matching unlisted package, not unrelated apps
        expect(
          canCustomRegexInspectUnlistedPackage('com.company.canteen', const [
            filteredRule,
          ]),
          isTrue,
        );
        expect(
          canCustomRegexInspectUnlistedPackage('com.other.app', const [
            filteredRule,
          ]),
          isFalse,
        );
        expect(
          canCustomRegexInspectUnlistedPackage(
            'com.other.app',
            const <CustomRegexExtractRule>[
              CustomRegexExtractRule(
                id: 'cmb_only',
                name: '仅招行',
                sourceFilter: 'cmb.pb',
                pattern: r'消费(?<amount>\d+\.\d{2})元',
              ),
            ],
          ),
          isFalse,
        );

        // Trailing loyalty tail is stripped before anti-noise gates in customRegexOnly mode
        const canteenTitleRule = CustomRegexExtractRule(
          id: 'canteen_loyalty',
          name: '智慧餐卡积分尾缀',
          sourceFilter: '智慧餐卡',
          pattern: r'消费(?<amount>\d+\.\d{2})元',
          fixedRecordType: 'expense',
        );
        final withLoyalty = parsePaymentText(
          '智慧餐卡\n消费15.00元，点击领取2个消费积分！',
          packageOrApp: 'com.company.canteen',
          fallbackNowMs: now,
          customRegexRules: const [canteenTitleRule],
          customRegexOnly: true,
        );
        expect(withLoyalty, isNotNull);
        expect(withLoyalty!.money.storageMinor, BigInt.from(1500));

        // Credit-bill due reminder is blocked before custom regex in strict mode
        expect(
          parsePaymentText(
            '招商银行\n本期账单应还1280.00元，最后还款日12月10日',
            packageOrApp: 'cmb.pb',
            fallbackNowMs: now,
            customRegexRules: const [broadRule],
          ),
          isNull,
        );

        // Explicit WeChat sourceFilter rule is permitted on com.tencent.mm
        const wxExplicitRule = CustomRegexExtractRule(
          id: 'wx_explicit',
          name: '小程序专属',
          sourceFilter: 'com.tencent.mm',
          pattern: r'实扣(?<amount>\d+\.\d{2})元',
          fixedRecordType: 'expense',
        );
        final wxHit = parsePaymentText(
          '园区小程序\n实扣18.00元',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
          customRegexRules: const [wxExplicitRule],
        );
        expect(wxHit, isNotNull);
        expect(wxHit!.money.storageMinor, BigInt.from(1800));
      },
    );
  });

  group(
    'P0-4 / P1-3 / P2-3: Merchant labels, card tail disambiguation, colloquial transfer & lexicon',
    () {
      test('P0-4: 收单机构 and 商品 labels are never mistaken for merchant name', () {
        final now = DateTime(2026, 12, 5, 12, 0).millisecondsSinceEpoch;
        final parsed = parsePaymentText(
          '账单详情\n瑞幸咖啡\n-18.18\n当前状态：支付成功\n商户全称：收单机构\n收单机构：财付通支付科技有限公司\n支付时间：2026-12-05 09:10:00\n交易单号：420001',
          packageOrApp: 'com.tencent.mm',
          fallbackNowMs: now,
        );
        expect(parsed, isNotNull);
        expect(parsed!.money.storageMinor, BigInt.from(1818));
        expect(parsed.merchant, '瑞幸咖啡');
      });

      test(
        'P1-3 & P2-3.4: duplicate spoken card tail leaves assetHint null + pickup code never claims single card',
        () {
          final now = DateTime(2026, 12, 5, 12, 0).millisecondsSinceEpoch;
          final dupTail = parseNaturalLanguageBill(
            '尾号8821买咖啡25',
            nowMs: now,
            categoryNames: const ['餐饮'],
            assetNames: const ['招行卡8821', '工行信用卡8821'],
          );
          expect(dupTail, isNotNull);
          expect(dupTail!.assetHint, isNull);
          expect(dupTail.assetAmbiguous, isTrue);

          // Single card ledger must NEVER be claimed by pickup/verification 4-digit code
          expect(extractFourDigitCardTail('肯德基取餐号尾号1234消费35.00元'), isNull);
          expect(
            matchBankCardOrAssetByTail(
              rawText: '肯德基取餐号尾号1234消费35.00元',
              bankCards: const [
                BankCardTailCandidate(
                  id: 1,
                  cardType: BankCardType.debit,
                  cardName: '招商银行',
                  cardNo: '622588001234',
                  cardAssetId: 10,
                ),
              ],
              assets: const [
                AssetTailCandidate(
                  id: 10,
                  name: '招行储蓄卡',
                  type: AssetType.normal,
                ),
              ],
            ),
            isNull,
          );
        },
      );

      test(
        'P2-3.3: colloquial transfer vs third-party payee expense & ASR comma repayment',
        () {
          final now = DateTime(2026, 12, 5, 12, 0).millisecondsSinceEpoch;
          const assets = ['微信零钱', '招行卡', '招行储蓄卡', '招行工资储蓄卡', '招行信用卡'];

          // Paying landlord is an EXPENSE, not an internal transfer between user's own accounts!
          final payLandlord = parseNaturalLanguageBill(
            '微信转招行卡500给房东',
            nowMs: now,
            categoryNames: const ['住房', '餐饮'],
            assetNames: assets,
          )!;
          expect(payLandlord.recordType, RecordType.expense);
          expect(payLandlord.money.storageMinor, BigInt.from(50000));

          // ASR comma pause + bank name between 还 and 信用卡 is a TRANSFER
          final commaRepay = parseNaturalLanguageBill(
            '招行储蓄卡，还招行信用卡3500',
            nowMs: now,
            categoryNames: const ['餐饮'],
            assetNames: assets,
          )!;
          expect(commaRepay.recordType, RecordType.transfer);
          expect(commaRepay.assetHint, '招行储蓄卡');
          expect(commaRepay.toAssetHint, '招行信用卡');
          expect(commaRepay.money.storageMinor, BigInt.from(350000));

          // Longest asset name wins when both '招行卡' and '招行工资储蓄卡' exist
          final longestHit = parseNaturalLanguageBill(
            '招行工资储蓄卡买菜50',
            nowMs: now,
            categoryNames: const ['餐饮'],
            assetNames: assets,
          )!;
          expect(longestHit.assetHint, '招行工资储蓄卡');
        },
      );

      test(
        'P2-3.4: lexicon prioritizes 火锅 over 夜宵 clock slot and medical over ecommerce',
        () {
          final nightMs = DateTime(2026, 12, 5, 21, 45).millisecondsSinceEpoch;
          const cats = <_MockCat>[
            (
              id: 1,
              name: '餐饮',
              parentId: 0,
              type: RecordType.expense,
              hide: false,
            ),
            (
              id: 2,
              name: '夜宵',
              parentId: 1,
              type: RecordType.expense,
              hide: false,
            ),
            (
              id: 3,
              name: '火锅',
              parentId: 1,
              type: RecordType.expense,
              hide: false,
            ),
            (
              id: 4,
              name: '购物',
              parentId: 0,
              type: RecordType.expense,
              hide: false,
            ),
            (
              id: 5,
              name: '医疗',
              parentId: 0,
              type: RecordType.expense,
              hide: false,
            ),
          ];
          final hotpotId = matchVisibleCategoryFromLexicon<_MockCat>(
            '海底捞 198',
            cats,
            recordTimeMs: nightMs,
            recordType: RecordType.expense,
            idOf: (c) => c.id,
            nameOf: (c) => c.name,
            parentIdOf: (c) => c.parentId,
            typeOf: (c) => c.type,
            isHideOf: (c) => c.hide,
          );
          expect(hotpotId, 3); // 火锅 beats 夜宵 when brand is explicitly hotpot

          final chineseRestId = matchVisibleCategoryFromLexicon<_MockCat>(
            '外婆家 128',
            cats,
            recordTimeMs: nightMs,
            recordType: RecordType.expense,
            idOf: (c) => c.id,
            nameOf: (c) => c.name,
            parentIdOf: (c) => c.parentId,
            typeOf: (c) => c.type,
            isHideOf: (c) => c.hide,
          );
          expect(
            chineseRestId,
            2,
          ); // Non-hotpot restaurant at 21:45 still uses 夜宵

          final medId = matchVisibleCategoryFromLexicon<_MockCat>(
            '京东买感冒药35',
            cats,
            recordTimeMs: nightMs,
            recordType: RecordType.expense,
            idOf: (c) => c.id,
            nameOf: (c) => c.name,
            parentIdOf: (c) => c.parentId,
            typeOf: (c) => c.type,
            isHideOf: (c) => c.hide,
          );
          expect(medId, 5); // 医疗 beats 购物 ('京东')
        },
      );
    },
  );

  group(
    'P1-7 / P2-4 / P3-1 / P3-2: AI JSON lexical scanner, query-param URLs, OCR paths & long screenshots',
    () {
      test(
        'resolveEndpointUri and transcriptionsUri preserve query parameters',
        () {
          const aiCfg = AiBillParserConfig(
            enabled: true,
            protocol: AiApiProtocol.openaiCompatible,
            baseUrl: 'https://gw.example.com/openai?api-version=2024-10-21',
            model: 'gpt-4o-mini',
          );
          expect(
            aiCfg.resolveEndpointUri().toString(),
            'https://gw.example.com/openai/chat/completions?api-version=2024-10-21',
          );

          const speechCfg = SpeechEngineConfig(
            mode: SpeechEngineMode.customHttp,
            endpointUrl: 'https://gw.example.com/v1?tenant=corp',
            model: 'whisper-1',
          );
          expect(
            speechCfg.transcriptionsUri.toString(),
            'https://gw.example.com/v1/audio/transcriptions?tenant=corp',
          );

          expect(maxAiCustomPromptLength, 1000);
          final longPromptCfg = AiBillParserConfig(
            enabled: true,
            baseUrl: 'https://api.example.com/v1',
            model: 'gpt-4o-mini',
            customPrompt: '偏' * 800,
          ).validated();
          expect(longPromptCfg.customPrompt.length, 800);
        },
      );

      test(
        'parseAiBillJsonResponse handles <think>[...]</think>, \\u0061mount, embedded quotes, scientific notation & currency',
        () {
          final now = DateTime(2026, 12, 5, 12, 0).millisecondsSinceEpoch;

          // 1. <think> containing [...] + $ currency symbol
          final fromThink = parseAiBillJsonResponse(
            '<think>用户[昨天]在星巴克买了咖啡[1]杯</think>{"bills":[{"type":"expense","amount":"\$18.50","currency":"USD","remark":"Starbucks"}]}',
            nowMs: now,
          );
          expect(fromThink, hasLength(1));
          expect(fromThink.single.money.storageMinor, BigInt.from(1850));
          expect(fromThink.single.explicitCurrency, 'USD');
          expect(fromThink.single.rawText.contains('"bills"'), isFalse);

          // 2. Unicode-escaped key \u0061mount + scientific notation + embedded escaped quote in remark
          const trickyJson =
              r'{"bills":[{"type":"expense","\u0061mount":1.5e2,"discount":5e-1,"remark":"小票印有 \"price\":19.99 字样"}]}';
          final fromTricky = parseAiBillJsonResponse(trickyJson, nowMs: now);
          expect(fromTricky, hasLength(1));
          // Gross 150.00, discount 0.50 -> exact BigInt minor without double!
          expect(fromTricky.single.money.storageMinor, BigInt.from(15000));
          expect(fromTricky.single.discount!.storageMinor, BigInt.from(50));
          expect(fromTricky.single.remark, '小票印有 "price":19.99 字样');
        },
      );

      test(
        'extractTextByJsonPath supports multidimensional indices and ignores num/bool coordinates',
        () {
          const paddleBody = '''
      {
        "result": [
          [
            [[12, 34], [120, 34], [120, 60], [12, 60]],
            ["瑞幸咖啡", 0.99]
          ],
          [
            [[12, 80], [120, 80], [120, 106], [12, 106]],
            ["实付 ¥18.50", 0.98]
          ]
        ]
      }
      ''';
          final byRoot = extractTextFromOcrJsonResponse(
            paddleBody,
            responseTextPath: 'result',
          );
          expect(byRoot, '瑞幸咖啡\n实付 ¥18.50');
          expect(byRoot.contains('0.99'), isFalse);
          expect(byRoot.contains('120'), isFalse);

          final byMultiIdx = extractTextFromOcrJsonResponse(
            paddleBody,
            responseTextPath: 'result[][1][0]',
          );
          expect(byMultiIdx, '瑞幸咖啡\n实付 ¥18.50');

          final bySingleRow = extractTextFromOcrJsonResponse(
            paddleBody,
            responseTextPath: 'result[0][1]',
          );
          expect(bySingleRow, '瑞幸咖啡');
        },
      );

      test(
        'computeVisionTargetDimensions preserves readable >=720px width on 1080x12000 long screenshots',
        () {
          final (w, h) = computeVisionTargetDimensions(1080, 12000);
          expect(w, isNotNull);
          expect(h, isNotNull);
          expect(w!, greaterThanOrEqualTo(720));
          expect(h!, lessThanOrEqualTo(8192));
        },
      );
    },
  );

  group(
    'Round-2 closure: Fibonacci ReDoS, 1:1 ICU dialect, fullwidth digits & sandbox anti-noise',
    () {
      test(
        'blocks Fibonacci variable-length inner quantifiers while allowing fixed-length inner groups and outer ?',
        () {
          const fibEvilPatterns = <String>[
            r'消费\s*(?<amount>(?:aa?)+)$',
            r'(?<amount>(?:\d\d?)+)$',
            r'(?<amount>(?:a{0,1}a)+)$',
            r'(?<amount>(?:a{1,2})+)$',
            r'(?<amount>((?:aa?))+)$',
            r'(?<amount>(?:a|)+)$',
            r'(?<amount>((?:a|aa))+)$',
          ];
          for (final p in fibEvilPatterns) {
            expect(
              inspectCustomRegexSafetyAndDialect(p),
              isNotNull,
              reason: 'Fibonacci ReDoS pattern must be rejected: $p',
            );
            expect(
              () => validateCustomRegexExtractRule(
                CustomRegexExtractRule(id: 'fib', name: 'Fib', pattern: p),
              ),
              throwsA(isA<Failure>()),
            );
            final sw = Stopwatch()..start();
            final res = testCustomRegexRule(
              CustomRegexExtractRule(id: 'fib', name: 'Fib', pattern: p),
              '消费 ${'a' * 45}!',
            );
            sw.stop();
            expect(res.matched, isFalse);
            expect(sw.elapsedMilliseconds, lessThan(50));
          }

          // Valid patterns must continue to pass cleanly:
          const validPatterns = <String>[
            r'消费(?<amount>(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)元',
            r'\[(?<merchant>[^\]]+)](?<amount>\d+\.\d{2})',
            r'商户：\s*(?<merchant>.+?)\s+金额：(?<amount>\d+\.\d{2})',
          ];
          for (final p in validPatterns) {
            expect(
              inspectCustomRegexSafetyAndDialect(p),
              isNull,
              reason: 'Valid pattern should be accepted: $p',
            );
            final validated = validateCustomRegexExtractRule(
              CustomRegexExtractRule(id: 'ok', name: 'OK', pattern: p),
            );
            expect(validated.pattern, p);
          }

          // Unescaped closing `]` outside `[...]` matches identically:
          final bracketHit = testCustomRegexRule(
            const CustomRegexExtractRule(
              id: 'bracket_ok',
              name: '方括号商户',
              pattern: r'\[(?<merchant>[^\]]+)](?<amount>\d+\.\d{2})',
              fixedRecordType: 'expense',
            ),
            '[瑞幸咖啡]18.50',
          );
          expect(bracketHit.matched, isTrue);
          expect(bracketHit.parsed!.merchant, '瑞幸咖啡');
          expect(bracketHit.parsed!.money.storageMinor, BigInt.from(1850));

          // Cross-engine divergent anchors / escapes / consecutive wildcards are rejected:
          const divergentEscapesAndWildcards = <String>[
            r'\A消费(?<amount>\d+\.\d{2})',
            r'消费(?<amount>\d+\.\d{2})\Z',
            r'消费(?<amount>\d+\.\d{2})\z',
            r'\G消费(?<amount>\d+\.\d{2})',
            r'\Q消费\E(?<amount>\d+\.\d{2})',
            r'\p{Sc}(?<amount>\d+\.\d{2})',
            r'消费\x1(?<amount>\d+\.\d{2})',
            r'消费\u123(?<amount>\d+\.\d{2})',
            r'商户(?<merchant>[a-z&&[^m]]+)(?<amount>\d+\.\d{2})',
            r'.* .*(?<amount>\d+\.\d{2})',
            r'[\s\S]*[\s\S]*(?<amount>\d+\.\d{2})',
          ];
          for (final p in divergentEscapesAndWildcards) {
            expect(
              inspectCustomRegexSafetyAndDialect(p),
              isNotNull,
              reason: 'Divergent pattern should be rejected: $p',
            );
          }
        },
      );

      test(
        'fullwidth digits match \\d+\\.\\d{2} consistently and sandbox enforces OTP & anti-noise gates',
        () {
          final now = DateTime(2026, 12, 5, 12, 0).millisecondsSinceEpoch;
          const rule = CustomRegexExtractRule(
            id: 'fw_amt',
            name: '消费提取',
            pattern: r'消费\s*(?<amount>\d+\.\d{2})\s*元',
            fixedRecordType: 'expense',
          );

          // Fullwidth digits `消费１５.００元` match in both sandbox and parsePaymentText!
          final fwSandbox = testCustomRegexRule(rule, '消费１５.００元', nowMs: now);
          expect(fwSandbox.matched, isTrue);
          expect(fwSandbox.parsed!.money.storageMinor, BigInt.from(1500));

          final fwParsed = parsePaymentText(
            '餐卡通知：消费１５.００元',
            packageOrApp: 'com.company.canteen',
            fallbackNowMs: now,
            customRegexRules: const [rule],
            customRegexOnly: true,
          );
          expect(fwParsed, isNotNull);
          expect(fwParsed!.money.storageMinor, BigInt.from(1500));

          // OTP verification codes are rejected in sandbox across ALL strictness modes:
          for (final mode in AutoBillCaptureStrictness.values) {
            final otpRes = testCustomRegexRule(
              rule,
              '验证码 123456，消费 50.00 元',
              strictness: mode,
              nowMs: now,
            );
            expect(otpRes.matched, isFalse);
            expect(otpRes.errorMessage, contains('验证码'));
          }

          // Credit card due statement reminder rejected in strict/balanced sandbox, allowed in relaxed:
          const dueRule = CustomRegexExtractRule(
            id: 'due_test',
            name: '应还测试',
            pattern: r'应还(?<amount>\d+\.\d{2})元',
          );
          final dueStrict = testCustomRegexRule(
            dueRule,
            '本期账单应还1280.00元，最后还款日12月10日',
            strictness: AutoBillCaptureStrictness.strict,
            nowMs: now,
          );
          expect(dueStrict.matched, isFalse);
          expect(dueStrict.errorMessage, contains('防扰门禁'));

          final dueRelaxed = testCustomRegexRule(
            dueRule,
            '本期账单应还1280.00元，最后还款日12月10日',
            strictness: AutoBillCaptureStrictness.relaxed,
            nowMs: now,
          );
          expect(dueRelaxed.matched, isTrue);

          // Excluded keywords & ordinary WeChat friend chat blocked in sandbox:
          final excludedHit = testCustomRegexRule(
            rule,
            '测试演练 消费 50.00 元',
            excludedKeywords: const ['测试演练'],
            nowMs: now,
          );
          expect(excludedHit.matched, isFalse);

          final wxChatHit = testCustomRegexRule(
            rule,
            '张三\n今天消费 50.00 元',
            sourceApp: 'com.tencent.mm',
            nowMs: now,
          );
          expect(wxChatHit.matched, isFalse);
          final wxFriendlyChatHit = testCustomRegexRule(
            rule,
            '张三\n今天消费 50.00 元',
            sourceApp: '微信',
            nowMs: now,
          );
          expect(wxFriendlyChatHit.matched, isFalse);
        },
      );

      test(
        'Reviewer Round-3: blocks escape-aliased/adjacent-unbounded ReDoS & ICU set-diff while accepting fixed-length groups, cross-table duplicate tail isolation, and multi-discount detail pages',
        () {
          // 1. Escape-aliased branch overlap & ungrouped adjacent unbounded quantifiers & ICU `--`/`~~`
          for (final bad in const [
            r'消费\s*(?<amount>(?:\x61|aa)+)$',
            r'消费\s*(?<amount>(?:\u0061|aa)+)$',
            r'消费\s*(?<amount>(?:\:|::)+)$',
            r'消费\s*(?<amount>\d+\d+)$',
            r'消费\s*(?<amount>a+a+)$',
            r'(?<a1>\d+)(?<a2>\d+)$',
            r'消费(?<amount>\d+\w+[0-9]+\S+)$',
            r'商户(?<merchant>[a--z]+)(?<amount>\d+)',
            r'商户(?<merchant>[a~~z]+)(?<amount>\d+)',
          ]) {
            expect(
              inspectCustomRegexSafetyAndDialect(bad),
              isNotNull,
              reason: 'Expected unsafe/divergent pattern to be rejected: $bad',
            );
          }

          // 2. Single-branch fixed-length groups & literal-separated unbounded groups remain valid
          for (final good in const [
            r'消费(?<amount>(?:\d{3})+)',
            r'消费(?<amount>(?:[,\s]\d{3})+)',
            r'(?<a1>\d+)(?:元)(?<a2>\d+)',
          ]) {
            expect(
              inspectCustomRegexSafetyAndDialect(good),
              isNull,
              reason: 'Expected safe pattern to be accepted: $good',
            );
          }

          // 3. Cross-table duplicate 4-digit tail (`bank_card` row + `Asset.name` row) never picks blindly
          const card1 = BankCardTailCandidate(
            id: 1,
            cardType: 1,
            cardName: '招商银行储蓄卡',
            cardNo: '621483008821',
            cardAssetId: 101,
          );
          const asset1 = AssetTailCandidate(
            id: 101,
            name: '工资卡',
            type: 2,
            status: 0,
            visibleInBook: true,
          );
          const asset2 = AssetTailCandidate(
            id: 102,
            name: '工商银行储蓄卡(8821)',
            type: 2,
            status: 0,
            visibleInBook: true,
          );
          expect(
            countDistinctAssetsWithCardTail(
              tail: '8821',
              bankCards: const [card1],
              assets: const [asset1, asset2],
            ),
            2,
          );
          // Bare tail without bank cue -> ambiguous -> null
          expect(
            matchBankCardOrAssetByTail(
              cardTail: '8821',
              rawHint: '尾号8821',
              rawText: '您的账户8821于12月05日消费35.00元',
              bankCards: const [card1],
              assets: const [asset1, asset2],
            ),
            isNull,
          );
          // Explicit ICBC cue disambiguates to asset2 (102); explicit CMB cue disambiguates to asset1 (101)
          expect(
            matchBankCardOrAssetByTail(
              cardTail: '8821',
              rawHint: '工商银行(8821)',
              rawText: '【工商银行】尾号8821消费35.00元',
              bankCards: const [card1],
              assets: const [asset1, asset2],
            ),
            102,
          );
          expect(
            matchBankCardOrAssetByTail(
              cardTail: '8821',
              rawHint: '招商银行(8821)',
              rawText: '【招商银行】尾号8821消费35.00元',
              bankCards: const [card1],
              assets: const [asset1, asset2],
            ),
            101,
          );

          // 4. Multi-discount detail page (商品金额 18.00 / 优惠 2.00 / 立减金抵扣 1.00 / 支付金额 15.00)
          final multiDisc = parsePaymentText(
            '微信支付\n账单详情\n当前状态：支付成功\n商户全称：瑞幸咖啡\n商品金额：¥18.00\n优惠：¥2.00\n立减金抵扣：¥1.00\n支付金额：¥15.00',
            packageOrApp: 'com.tencent.mm',
            fallbackNowMs: 1765000000000,
          );
          expect(multiDisc, isNotNull);
          expect(multiDisc!.money.storageMinor, BigInt.from(1800));
          expect(multiDisc.discount?.storageMinor, BigInt.from(300));
        },
      );
    },
  );
}
