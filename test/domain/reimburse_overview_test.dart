import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/domain/ledger/record_extra.dart';
import 'package:tallyisle/domain/ledger/record_relations.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';
import 'package:tallyisle/domain/rules/currency_rates.dart';
import 'package:tallyisle/domain/rules/reimburse_overview.dart';

void main() {
  // 1 USD = 7.20 CNY
  final rates = RateTable({'CNY': '1', 'USD': rateToAnchorFromPrice('7.20')});

  group(
    'docs/modules/reimburse-center.md R1, R4 reimburse_overview refunds & multi-currency',
    () {
      test('subtracts linked refunds from pending reimbursable amount', () {
        final rel = RecordRelations()
          ..refunds = BillLinks(
            children: [LinkedBill(billId: 'ref-1', amount: BigInt.from(3000))],
          )
          ..reimbursements = BillLinks(
            children: [LinkedBill(billId: 'rec-1', amount: BigInt.from(2000))],
          );

        final overview = computeReimburseOverview([
          ReimburseBillInput(
            recordId: 'b-1',
            bookId: 1,
            moneyMinor: BigInt.from(10000), // ¥100 origin
            recordTime: 1000,
            fromAssetId: 1,
            relInfo: rel.encode(),
          ),
        ], rates: rates);

        // Effective origin = 100 - 30 = 70; reimbursed = 20; remaining = 50
        expect(overview.pendingItems, hasLength(1));
        final item = overview.pendingItems.single;
        expect(item.originMinor, BigInt.from(7000));
        expect(item.reimbursedMinor, BigInt.from(2000));
        expect(item.remainingMinor, BigInt.from(5000));
        expect(overview.pendingTotalMinor, BigInt.from(5000));
        expect(overview.reimbursedTotalMinor, BigInt.from(2000));
        expect(overview.totalOriginMinor, BigInt.from(7000));
      });

      test('fully refunded reimbursable bill is settled with 0 pending', () {
        final rel = RecordRelations()
          ..refunds = BillLinks(
            children: [
              LinkedBill(billId: 'ref-full', amount: BigInt.from(10000)),
            ],
          );

        final overview = computeReimburseOverview([
          ReimburseBillInput(
            recordId: 'b-full-refund',
            bookId: 1,
            moneyMinor: BigInt.from(10000),
            recordTime: 1000,
            fromAssetId: 1,
            relInfo: rel.encode(),
          ),
        ], rates: rates);

        expect(overview.pendingItems, isEmpty);
        expect(overview.settledItems, hasLength(1));
        expect(overview.pendingTotalMinor, BigInt.zero);
      });

      test(
        'resolves currency from funding account (ac) instead of source (sc) and converts totals to base CNY',
        () {
          // Bill 1: entered in USD ($10), booked on CNY card (¥72) -> ac == CNY
          final usdToCnyExtra = RecordExtra()
            ..currency = CurrencySnapshot(
              sourceCode: 'USD',
              sourceGross: BigInt.from(1000),
              assetCode: 'CNY',
              assetNet: BigInt.from(7200),
              baseCode: 'CNY',
              baseAmount: BigInt.from(7200),
            );

          // Bill 2: booked on USD card ($50), partial refund $10 -> effective $40,
          // reimbursed $15 -> remaining $25 ($25 * 7.20 = ¥180.00)
          final usdCardExtra = RecordExtra()
            ..currency = CurrencySnapshot(
              sourceCode: 'USD',
              sourceGross: BigInt.from(5000),
              assetCode: 'USD',
              assetNet: BigInt.from(5000),
              baseCode: 'CNY',
              baseAmount: BigInt.from(36000),
            );
          final usdRel = RecordRelations()
            ..refunds = BillLinks(
              children: [
                LinkedBill(
                  billId: 'usd-ref',
                  amount: BigInt.from(1000),
                  assetCode: 'USD',
                  assetAmount: BigInt.from(1000),
                  baseCode: 'CNY',
                  baseAmount: BigInt.from(7200),
                ),
              ],
            )
            ..reimbursements = BillLinks(
              children: [
                LinkedBill(
                  billId: 'usd-rec',
                  amount: BigInt.from(1500),
                  assetCode: 'USD',
                  assetAmount: BigInt.from(1500),
                  baseCode: 'CNY',
                  baseAmount: BigInt.from(10800),
                ),
              ],
            );

          final overview = computeReimburseOverview([
            ReimburseBillInput(
              recordId: 'b-cny-card',
              bookId: 1,
              moneyMinor: BigInt.from(7200),
              recordTime: 2000,
              fromAssetId: 1,
              extraInfo: usdToCnyExtra.encode(),
              fallbackCurrencyCode: 'CNY',
            ),
            ReimburseBillInput(
              recordId: 'b-usd-card',
              bookId: 1,
              moneyMinor: BigInt.from(5000),
              recordTime: 1000,
              fromAssetId: 2,
              extraInfo: usdCardExtra.encode(),
              relInfo: usdRel.encode(),
              fallbackCurrencyCode: 'USD',
            ),
          ], rates: rates);

          expect(overview.pendingItems, hasLength(2));
          final cnyItem = overview.pendingItems.firstWhere(
            (i) => i.recordId == 'b-cny-card',
          );
          expect(cnyItem.currencyCode, 'CNY');
          expect(cnyItem.originMinor, BigInt.from(7200));
          expect(cnyItem.remainingMinor, BigInt.from(7200));

          final usdItem = overview.pendingItems.firstWhere(
            (i) => i.recordId == 'b-usd-card',
          );
          expect(usdItem.currencyCode, 'USD');
          expect(usdItem.originMinor, BigInt.from(4000)); // $50 - $10 refund
          expect(usdItem.reimbursedMinor, BigInt.from(1500)); // $15
          expect(usdItem.remainingMinor, BigInt.from(2500)); // $25

          // Totals in CNY:
          // pending = ¥72 + ($25 * 7.20 = ¥180) = ¥252.00 (25200)
          // reimbursed = ¥0 + ($15 * 7.20 = ¥108) = ¥108.00 (10800)
          // totalOrigin = ¥72 + ($40 * 7.20 = ¥288) = ¥360.00 (36000)
          expect(overview.pendingTotalMinor, BigInt.from(25200));
          expect(overview.reimbursedTotalMinor, BigInt.from(10800));
          expect(overview.totalOriginMinor, BigInt.from(36000));
        },
      );
    },
  );

  group(
    'docs/modules/reimburse-center.md R5 tag/group/untagged option stats and filtering',
    () {
      const tags = <ReimburseTagMeta>[
        ReimburseTagMeta(
          tagId: 'g-trip',
          name: '差旅项目',
          isGroup: true,
          color: '#1E88E5',
          sort: 1,
        ),
        ReimburseTagMeta(
          tagId: 't-flight',
          name: '机票',
          parentTagId: 'g-trip',
          sort: 2,
        ),
        ReimburseTagMeta(
          tagId: 't-hotel',
          name: '酒店',
          parentTagId: 'g-trip',
          color: '#00897B',
          sort: 3,
        ),
        ReimburseTagMeta(
          tagId: 't-meal',
          name: '餐饮补贴',
          parentTagId: 'g-trip',
          sort: 4,
        ),
        ReimburseTagMeta(
          tagId: 't-client',
          name: '客户招待',
          color: '#FB8C00',
          sort: 5,
        ),
        ReimburseTagMeta(
          tagId: 't-hidden-used',
          name: '旧项目',
          hidden: true,
          sort: 6,
        ),
        ReimburseTagMeta(
          tagId: 't-hidden-unused',
          name: '隐藏闲置',
          hidden: true,
          sort: 7,
        ),
        ReimburseTagMeta(
          tagId: 'g-unused',
          name: '常驻活动',
          isGroup: true,
          sort: 8,
        ),
        ReimburseTagMeta(
          tagId: 't-unused-child',
          name: '团建',
          parentTagId: 'g-unused',
          sort: 9,
        ),
      ];

      test(
        'deduplicates parent group counts by recordId and prioritizes used tags over unused active tags',
        () {
          final settledRel = RecordRelations()
            ..reimbursements = BillLinks(
              children: [LinkedBill(billId: 'rc-1', amount: BigInt.from(5000))],
            );
          final bills = <ReimburseBillInput>[
            // Pending bill carrying BOTH child tags of g-trip -> g-trip pendingCount must be 1 (not 2)
            ReimburseBillInput(
              recordId: 'b-dual-child',
              bookId: 1,
              moneyMinor: BigInt.from(10000),
              recordTime: 4000,
              tagIds: const ['t-flight', 't-hotel'],
            ),
            // Pending bill carrying group directly + hidden tag
            ReimburseBillInput(
              recordId: 'b-group-and-hidden',
              bookId: 1,
              moneyMinor: BigInt.from(6000),
              recordTime: 3000,
              tagIds: const ['g-trip', 't-hidden-used'],
            ),
            // Settled bill carrying t-hotel -> g-trip settledCount = 1, t-hotel settledCount = 1
            ReimburseBillInput(
              recordId: 'b-settled-hotel',
              bookId: 1,
              moneyMinor: BigInt.from(5000),
              recordTime: 2000,
              relInfo: settledRel.encode(),
              tagIds: const ['t-hotel'],
            ),
            // Settled-only standalone tag t-client
            ReimburseBillInput(
              recordId: 'b-settled-client',
              bookId: 1,
              moneyMinor: BigInt.from(5000),
              recordTime: 1500,
              relInfo: settledRel.encode(),
              tagIds: const ['t-client'],
            ),
            // Untagged pending USD bill ($10 = ¥72.00)
            ReimburseBillInput(
              recordId: 'b-untagged-usd',
              bookId: 1,
              moneyMinor: BigInt.from(1000),
              recordTime: 1000,
              fallbackCurrencyCode: 'USD',
            ),
          ];

          final unfiltered = computeReimburseOverview(bills, rates: rates);
          final stats = computeReimburseTagOptionStats(
            overview: unfiltered,
            tags: tags,
          );

          // 1. First item is always '无标签', enabled because 1 untagged pending bill exists
          expect(stats.first.token, kReimburseUntaggedFilterToken);
          expect(stats.first.label, '无标签');
          expect(stats.first.enabled, isTrue);
          expect(stats.first.pendingCount, 1);
          expect(stats.first.settledCount, 0);
          expect(stats.first.subtitle, '待报 1 笔');

          // 2. Used tags ordering:
          // - g-trip: pending 2 (b-dual-child + b-group-and-hidden), settled 1 (b-settled-hotel)
          // - t-hotel: pending 1, settled 1 (total 2)
          // - t-flight: pending 1, settled 0 (total 1, sort 2)
          // - t-hidden-used: pending 1, settled 0 (total 1, sort 6; hidden but still included!)
          // - t-client: pending 0, settled 1 (settled-only comes after pending > 0)
          // 3. Unused active tags (hierarchical, no subtitle, hidden unused excluded):
          // - t-meal ('差旅项目 · 餐饮补贴')
          // - g-unused ('常驻活动')
          // - t-unused-child ('常驻活动 · 团建')
          expect(
            stats.map((s) => s.token).toList(),
            equals([
              kReimburseUntaggedFilterToken,
              'g-trip',
              't-hotel',
              't-flight',
              't-hidden-used',
              't-client',
              't-meal',
              'g-unused',
              't-unused-child',
            ]),
          );

          final byToken = <String, ReimburseTagOptionStat>{
            for (final s in stats) s.token: s,
          };
          expect(byToken['g-trip']!.subtitle, '待报 2 笔 · 已报 1 笔');
          expect(byToken['t-hotel']!.label, '差旅项目 · 酒店');
          expect(byToken['t-hotel']!.shortLabel, '酒店');
          expect(byToken['t-hotel']!.subtitle, '待报 1 笔 · 已报 1 笔');
          expect(byToken['t-flight']!.label, '差旅项目 · 机票');
          expect(
            byToken['t-flight']!.colorHex,
            '#1E88E5',
          ); // inherits parent color
          expect(byToken['t-flight']!.subtitle, '待报 1 笔');
          expect(byToken['t-client']!.subtitle, '已报 1 笔');
          expect(byToken['t-meal']!.label, '差旅项目 · 餐饮补贴');
          expect(byToken['t-meal']!.subtitle, isNull);
          expect(byToken['g-unused']!.subtitle, isNull);
          expect(byToken['t-unused-child']!.label, '常驻活动 · 团建');
          expect(byToken['t-unused-child']!.subtitle, isNull);
          expect(byToken.containsKey('t-hidden-unused'), isFalse);
        },
      );

      test(
        'disables untagged when 0 untagged bills unless already selected',
        () {
          final overview = computeReimburseOverview([
            ReimburseBillInput(
              recordId: 'b-tagged',
              bookId: 1,
              moneyMinor: BigInt.from(5000),
              recordTime: 1000,
              tagIds: const ['t-client'],
            ),
          ]);

          final statsDefault = computeReimburseTagOptionStats(
            overview: overview,
            tags: tags,
          );
          expect(statsDefault.first.token, kReimburseUntaggedFilterToken);
          expect(statsDefault.first.enabled, isFalse);
          expect(statsDefault.first.subtitle, isNull);

          final statsWhenSelected = computeReimburseTagOptionStats(
            overview: overview,
            tags: tags,
            selectedTokens: const {kReimburseUntaggedFilterToken},
          );
          expect(statsWhenSelected.first.enabled, isTrue);
          expect(statsWhenSelected.first.subtitle, isNull);
        },
      );

      test(
        'filterReimburseBillsByTags expands parent groups, supports untagged OR matching, and recalculates cross-currency totals',
        () {
          final settledRel = RecordRelations()
            ..reimbursements = BillLinks(
              children: [
                LinkedBill(billId: 'rc-s1', amount: BigInt.from(5000)),
              ],
            );
          final bills = <ReimburseBillInput>[
            ReimburseBillInput(
              recordId: 'b-flight',
              bookId: 1,
              moneyMinor: BigInt.from(10000), // ¥100
              recordTime: 3000,
              tagIds: const ['t-flight', 't-hotel'],
            ),
            ReimburseBillInput(
              recordId: 'b-hotel-settled',
              bookId: 1,
              moneyMinor: BigInt.from(5000), // ¥50 settled
              recordTime: 2000,
              relInfo: settledRel.encode(),
              tagIds: const ['t-hotel'],
            ),
            ReimburseBillInput(
              recordId: 'b-untagged-usd',
              bookId: 1,
              moneyMinor: BigInt.from(1000), // $10 = ¥72
              recordTime: 1000,
              fallbackCurrencyCode: 'USD',
            ),
            ReimburseBillInput(
              recordId: 'b-client',
              bookId: 1,
              moneyMinor: BigInt.from(8000), // ¥80
              recordTime: 500,
              tagIds: const ['t-client'],
            ),
          ];

          // Empty selection returns all bills unchanged.
          expect(
            filterReimburseBillsByTags(
              bills,
              selectedTokens: const {},
              tags: tags,
            ).map((b) => b.recordId),
            equals([
              'b-flight',
              'b-hotel-settled',
              'b-untagged-usd',
              'b-client',
            ]),
          );

          // Selecting parent group 'g-trip' expands to t-flight & t-hotel.
          final byGroup = filterReimburseBillsByTags(
            bills,
            selectedTokens: const {'g-trip'},
            tags: tags,
          );
          expect(
            byGroup.map((b) => b.recordId),
            equals(['b-flight', 'b-hotel-settled']),
          );
          final groupOverview = computeReimburseOverview(byGroup, rates: rates);
          expect(groupOverview.pendingCount, 1);
          expect(groupOverview.settledCount, 1);
          expect(groupOverview.pendingTotalMinor, BigInt.from(10000));
          expect(groupOverview.reimbursedTotalMinor, BigInt.from(5000));

          // Selecting '无标签' matches only b-untagged-usd ($10 -> ¥72.00).
          final byUntagged = filterReimburseBillsByTags(
            bills,
            selectedTokens: const {kReimburseUntaggedFilterToken},
            tags: tags,
          );
          expect(byUntagged.map((b) => b.recordId), equals(['b-untagged-usd']));
          final untaggedOverview = computeReimburseOverview(
            byUntagged,
            rates: rates,
          );
          expect(untaggedOverview.pendingCount, 1);
          expect(untaggedOverview.settledCount, 0);
          expect(untaggedOverview.pendingTotalMinor, BigInt.from(7200));

          // OR matching: t-client OR untagged -> ¥80 + ¥72 = ¥152.00.
          final byOr = filterReimburseBillsByTags(
            bills,
            selectedTokens: const {'t-client', kReimburseUntaggedFilterToken},
            tags: tags,
          );
          expect(
            byOr.map((b) => b.recordId),
            equals(['b-untagged-usd', 'b-client']),
          );
          final orOverview = computeReimburseOverview(byOr, rates: rates);
          expect(orOverview.pendingCount, 2);
          expect(orOverview.pendingTotalMinor, BigInt.from(15200));
        },
      );
    },
  );
}
