import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/category_lexicon_rules.dart';

void main() {
  group('Offline category lexicon & meal time-slot rules', () {
    test(
      'contains 1,000+ unique entries across 25+ subcategories with zero double',
      () {
        expect(categoryLexiconEntryCount, greaterThanOrEqualTo(1000));
        expect(categoryLexiconSubcategoryCount, greaterThanOrEqualTo(25));

        final src = File(
          'lib/domain/rules/category_lexicon_rules.dart',
        ).readAsStringSync();
        final codeOnly = src.replaceAll(RegExp(r'//.*$', multiLine: true), '');
        expect(RegExp(r'\bdouble\b').hasMatch(codeOnly), isFalse);
        expect(codeOnly.contains("import 'dart:io'"), isFalse);
      },
    );

    test(
      'infers ordered candidates across major expense & income verticals',
      () {
        expect(
          inferCategoryCandidatesFromLexicon('瑞幸咖啡 生椰拿铁'),
          containsAllInOrder(<String>['咖啡', '餐饮']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('霸王茶姬 伯牙绝弦'),
          containsAllInOrder(<String>['奶茶', '餐饮']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('好利来半熟芝士'),
          containsAllInOrder(<String>['烘焙', '零食']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('盒马鲜生 生鲜采购'),
          containsAllInOrder(<String>['买菜', '生鲜', '餐饮']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('山姆会员商店'),
          containsAllInOrder(<String>['超市', '购物']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('名创优品抽纸收纳'),
          containsAllInOrder(<String>['日用百货', '日用品']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('京东商城自营订单'),
          containsAllInOrder(<String>['网购', '购物']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('Apple Store iPhone 配件'),
          containsAllInOrder(<String>['数码', '购物']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('优衣库男装卫衣'),
          containsAllInOrder(<String>['服饰', '购物']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('深圳地铁乘车码'),
          containsAllInOrder(<String>['地铁', '交通']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('滴滴快车车费'),
          containsAllInOrder(<String>['打车', '交通']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('铁路12306高铁票'),
          containsAllInOrder(<String>['高铁火车', '交通']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('特来电充电桩缴费'),
          containsAllInOrder(<String>['加油充电', '交通']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('国家电网电费充值'),
          containsAllInOrder(<String>['电费', '生活居家']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('自如租房月度房租'),
          containsAllInOrder(<String>['房租', '生活居家']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('中国移动手机话费充值'),
          containsAllInOrder(<String>['手机话费', '话费']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('哔哩哔哩大会员续费'),
          containsAllInOrder(<String>['影音会员', '娱乐']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('全季酒店住宿'),
          containsAllInOrder(<String>['酒店住宿', '娱乐']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('乐刻运动月卡'),
          containsAllInOrder(<String>['运动健身', '运动']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('益丰大药房购药'),
          containsAllInOrder(<String>['买药', '医疗']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('顺丰速运寄件费'),
          containsAllInOrder(<String>['快递物流', '生活居家']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('瑞鹏宠物医院洗护'),
          containsAllInOrder(<String>['宠物消费', '生活居家']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('婚礼随礼份子'),
          containsAllInOrder(<String>['随礼礼金', '发红包']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('腾讯公益捐款'),
          containsAllInOrder(<String>['爱心捐赠', '捐款']),
        );

        // Income verticals
        expect(
          inferCategoryCandidatesFromLexicon('代发工资人民币12000元', isIncome: true),
          containsAllInOrder(<String>['工资薪水', '工资']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('年终奖金发放', isIncome: true),
          containsAllInOrder(<String>['年终奖金', '奖金']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('差旅费报销入账', isIncome: true),
          containsAllInOrder(<String>['报销', '零花钱']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('设计外包费劳务', isIncome: true),
          containsAllInOrder(<String>['兼职', '零花钱']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('活期存款结息', isIncome: true),
          containsAllInOrder(<String>['利息', '零花钱']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('闲鱼卖出收款', isIncome: true),
          containsAllInOrder(<String>['闲置转让', '零花钱']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('退货退款到账', isIncome: true),
          containsAllInOrder(<String>['退款', '零花钱']),
        );
        expect(
          inferCategoryCandidatesFromLexicon('收到红包', isIncome: true),
          containsAllInOrder(<String>['红包礼金', '收红包']),
        );
      },
    );

    test(
      'subdivides generic dining/fast-food/takeout into 4 meal time-slots',
      () {
        int at(int h, int m) =>
            DateTime(2026, 12, 4, h, m).millisecondsSinceEpoch;

        expect(
          inferCategoryCandidatesFromLexicon(
            '沙县小吃',
            recordTimeMs: at(8, 15),
          ).first,
          '早餐',
        );
        expect(
          inferCategoryCandidatesFromLexicon(
            '肯德基',
            recordTimeMs: at(10, 29),
          ).first,
          '早餐',
        );
        expect(
          inferCategoryCandidatesFromLexicon(
            '老乡鸡',
            recordTimeMs: at(10, 30),
          ).first,
          '午餐',
        );
        expect(
          inferCategoryCandidatesFromLexicon(
            '美团外卖',
            recordTimeMs: at(14, 29),
          ).first,
          '午餐',
        );
        // 14:30-16:29 gap does not force breakfast/lunch/dinner/late-night
        final afternoon = inferCategoryCandidatesFromLexicon(
          '麦当劳',
          recordTimeMs: at(15, 30),
        );
        expect(afternoon.first, isNot(anyOf('早餐', '午餐', '晚餐', '夜宵')));
        expect(afternoon.last, '餐饮');

        expect(
          inferCategoryCandidatesFromLexicon(
            '海底捞',
            recordTimeMs: at(18, 45),
          ).first,
          '晚餐',
        );
        expect(
          inferCategoryCandidatesFromLexicon(
            '外婆家',
            recordTimeMs: at(20, 59),
          ).first,
          '晚餐',
        );
        expect(
          inferCategoryCandidatesFromLexicon(
            '杨国福麻辣烫',
            recordTimeMs: at(21, 0),
          ).first,
          '夜宵',
        );
        expect(
          inferCategoryCandidatesFromLexicon(
            '海底捞',
            recordTimeMs: at(2, 10),
          ).first,
          '夜宵',
        );

        // Explicit meal keyword in text overrides clock time
        expect(
          inferCategoryCandidatesFromLexicon(
            '肯德基早餐帕尼尼',
            recordTimeMs: at(22, 0),
          ).first,
          '早餐',
        );
      },
    );

    test(
      'matchVisibleCategoryFromLexicon respects parent/child visibility & bank scrubbing',
      () {
        final categories = <CategoryLexiconItem>[
          const CategoryLexiconItem(
            id: 1,
            name: '餐饮',
            type: RecordType.expense,
          ),
          const CategoryLexiconItem(
            id: 2,
            name: '交通',
            type: RecordType.expense,
          ),
          const CategoryLexiconItem(
            id: 11,
            name: '早餐',
            type: RecordType.expense,
            parentId: 1,
          ),
          const CategoryLexiconItem(
            id: 12,
            name: '咖啡',
            type: RecordType.expense,
            parentId: 1,
            isHide: true,
          ),
          const CategoryLexiconItem(
            id: 20,
            name: '娱乐',
            type: RecordType.expense,
            isHide: true,
          ),
          // Child of a hidden parent must NEVER match!
          const CategoryLexiconItem(
            id: 21,
            name: '影音会员',
            type: RecordType.expense,
            parentId: 20,
          ),
          const CategoryLexiconItem(
            id: 30,
            name: '工资',
            type: RecordType.income,
          ),
        ];

        final morningMs = DateTime(2026, 12, 4, 8, 35).millisecondsSinceEpoch;

        // Matches visible '早餐' child at 08:35
        expect(
          matchVisibleCategoryFromLexicon(
            '永和大王',
            categories,
            recordTimeMs: morningMs,
            recordType: RecordType.expense,
          ),
          11,
        );

        // Falls back to visible parent '餐饮' when '午餐' child does not exist
        final noonMs = DateTime(2026, 12, 4, 12, 10).millisecondsSinceEpoch;
        expect(
          matchVisibleCategoryFromLexicon(
            '永和大王',
            categories,
            recordTimeMs: noonMs,
            recordType: RecordType.expense,
          ),
          1,
        );

        // '咖啡' child is hidden -> falls back to parent '餐饮'; '交通银行' in payment
        // method must NOT falsely match '交通' (id 2)!
        expect(
          matchVisibleCategoryFromLexicon(
            '瑞幸咖啡\n支付方式：交通银行信用卡(8888)',
            categories,
            recordTimeMs: noonMs,
            recordType: RecordType.expense,
          ),
          1,
        );

        // Child of hidden parent '娱乐' (id 20) must return null
        expect(
          matchVisibleCategoryFromLexicon(
            '腾讯视频VIP',
            categories,
            recordType: RecordType.expense,
          ),
          isNull,
        );

        // Transfer always returns null; income matches income categories only
        expect(
          matchVisibleCategoryFromLexicon(
            '代发工资',
            categories,
            recordType: RecordType.transfer,
          ),
          isNull,
        );
        expect(
          matchVisibleCategoryFromLexicon(
            '代发工资',
            categories,
            recordType: RecordType.income,
          ),
          30,
        );
      },
    );
  });
}
