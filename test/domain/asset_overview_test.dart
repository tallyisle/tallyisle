import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/asset_overview.dart';

BigInt y(num yuan) => BigInt.from((yuan * 100).round());

/// Vectors: docs/modules/asset-overview.md §4 & R6 display prefs.
void main() {
  final rates = RateTable({
    'CNY': '1',
    'USD': '0.125',
    'HKD': '1.25',
    'EUR': '0.15',
  });

  OverviewAccount acc(
    int id,
    num balance, {
    int type = AssetType.normal,
    int sub = -1,
    int? eff,
    int status = AssetStatus.active,
    String? currency = 'CNY',
    Object? credit,
  }) => OverviewAccount(
    id: id,
    type: type,
    subType: sub,
    balanceMinor: y(balance),
    isEffectiveAsset: eff ?? (type == AssetType.debt ? 0 : 1),
    status: status,
    currency: currency,
    creditInfo: credit == null ? null : jsonEncode(credit),
  );

  AssetOverview one(OverviewAccount a) => computeAssetOverview([a], rates);

  final book101 = <String, OverviewAccount>{
    'A01': acc(1, 1000),
    'A02': acc(2, 250.5, currency: ''),
    'A03': acc(3, -80),
    'A04': acc(
      4,
      -1200,
      type: AssetType.credit,
      credit: {
        'inst': [
          {'b': '30000', 'i': '1500'},
          {'b': '20000', 'i': '1000', 'cb': false},
        ],
      },
    ),
    'A05': acc(5, 150, type: AssetType.credit),
    'A06': acc(6, 300, type: AssetType.debt, sub: 100),
    'A07': acc(7, 500, type: AssetType.debt, sub: 99),
    'A08': acc(8, -40, type: AssetType.debt, sub: 100, currency: null),
    'A09': acc(9, 5000, eff: 0),
    'A10': acc(
      10,
      -600,
      type: AssetType.credit,
      eff: 0,
      credit: {'installment': '42000'},
    ),
    'A11': acc(11, 900, type: AssetType.debt, sub: 100, eff: 1),
    'A12': acc(12, 100, currency: ' usd '),
    'A13': acc(
      13,
      -250,
      type: AssetType.credit,
      currency: 'HKD',
      credit: {'installment': '10000'},
    ),
    'A14': acc(14, 50, type: AssetType.debt, sub: 100, currency: 'USD'),
    'A15': acc(15, 1, currency: 'EUR'),
    'A16': acc(16, 1, currency: 'EUR'),
    'A17': acc(17, 1000, currency: 'JPY'),
    'A22': acc(22, -40, type: AssetType.debt, sub: 100, currency: 'CNY'),
  };

  void expectDelta(String id, num asset, num liabilities) {
    final o = one(book101[id]!);
    expect(
      (o.totalAsset, o.totalLiabilities),
      (y(asset), y(liabilities)),
      reason: id,
    );
  }

  test('single-account deltas', () {
    expectDelta('A01', 1000, 0);
    expectDelta('A02', 250.5, 0);
    expectDelta('A03', 0, 80);
    expectDelta('A04', 0, 1725);
    expectDelta('A05', 150, 0);
    expectDelta('A06', 0, 300);
    expectDelta('A07', 500, 0);
    expectDelta('A08', 40, 0);
    expectDelta('A09', 0, 0);
    expectDelta('A10', 0, 0);
    expectDelta('A11', 0, 0);
    expectDelta(
      'A12',
      800,
      0,
    ); // docs/modules/asset-overview.md R3: " usd " normalised
    expectDelta('A13', 0, 280);
    expectDelta('A14', 0, 400);
    expectDelta('A17', 1000, 0);
    expectDelta('A22', 0, 0);
  });

  test('per-account rounding: 2 x 1 EUR = 13.34, not 13.33', () {
    final o = computeAssetOverview([book101['A15']!, book101['A16']!], rates);
    expect(o.totalAsset, y(13.34));
  });

  test('missing JPY rate falls back 1:1 and is reported', () {
    expect(one(book101['A17']!).missingRates, {'JPY'});
  });

  test('book 101 totals', () {
    final o = computeAssetOverview(book101.values, rates);
    expect(o.totalAsset, y(3753.84));
    expect(o.totalLiabilities, y(2785));
    expect(o.netAsset, y(968.84));
  });

  test('hidden and settled accounts are excluded', () {
    final hidden = OverviewAccount(
      id: 1,
      type: 0,
      balanceMinor: y(10),
      isEffectiveAsset: 1,
      status: AssetStatus.hidden,
    );
    expect(computeAssetOverview([hidden], rates).totalAsset, BigInt.zero);
  });

  group('AssetListDisplayPrefs & group subtotal anti-deduction (R6)', () {
    test('preference key and defaults are deterministic and backward-safe', () {
      expect(prefKeyAssetListDisplayPrefs, 'asset_list_display_prefs');
      expect(AssetListDisplayPrefs.parse(null), AssetListDisplayPrefs.defaults);
      expect(AssetListDisplayPrefs.parse(''), AssetListDisplayPrefs.defaults);
      expect(
        AssetListDisplayPrefs.parse('!!!corrupt-json'),
        AssetListDisplayPrefs.defaults,
      );
      expect(AssetListDisplayPrefs.parse('[]'), AssetListDisplayPrefs.defaults);

      expect(AssetListDisplayPrefs.defaults.groupOrder, <String>[
        'normal',
        'credit',
        'debts',
        'deposits',
      ]);
      expect(AssetListDisplayPrefs.defaults.collapsedGroups, isEmpty);
      expect(AssetListDisplayPrefs.defaults.hiddenAmountAssetIds, isEmpty);
      expect(AssetListDisplayPrefs.defaults.hideOverviewHeader, isFalse);
      expect(AssetListDisplayPrefs.defaults.collapseZeroBalanceAssets, isFalse);
    });

    test(
      'collapseZeroBalanceAssets parses bool/int/missing backward-safely, round-trips, affects equality/hashCode, and is preserved by showAllAmounts',
      () {
        // Legacy JSON without collapseZeroBalanceAssets -> defaults to false
        final legacy = AssetListDisplayPrefs.parse(
          jsonEncode({'hideOverviewHeader': true}),
        );
        expect(legacy.collapseZeroBalanceAssets, isFalse);

        // bool true / false
        final fromBoolTrue = AssetListDisplayPrefs.parse(
          jsonEncode({'collapseZeroBalanceAssets': true}),
        );
        expect(fromBoolTrue.collapseZeroBalanceAssets, isTrue);

        // int != 0 -> true, 0 -> false, invalid -> false
        expect(
          AssetListDisplayPrefs.parse(
            jsonEncode({'collapseZeroBalanceAssets': 1}),
          ).collapseZeroBalanceAssets,
          isTrue,
        );
        expect(
          AssetListDisplayPrefs.parse(
            jsonEncode({'collapseZeroBalanceAssets': -2}),
          ).collapseZeroBalanceAssets,
          isTrue,
        );
        expect(
          AssetListDisplayPrefs.parse(
            jsonEncode({'collapseZeroBalanceAssets': 0}),
          ).collapseZeroBalanceAssets,
          isFalse,
        );
        expect(
          AssetListDisplayPrefs.parse(
            jsonEncode({'collapseZeroBalanceAssets': 'true'}),
          ).collapseZeroBalanceAssets,
          isFalse,
        );

        // copyWith, toJson, encode/parse round-trip, == & hashCode
        final enabled = AssetListDisplayPrefs.defaults.copyWith(
          hideOverviewHeader: true,
          hiddenAmountAssetIds: const <int>{7},
          collapseZeroBalanceAssets: true,
        );
        expect(enabled.toJson()['collapseZeroBalanceAssets'], isTrue);
        final roundTripped = AssetListDisplayPrefs.parse(enabled.encode());
        expect(roundTripped, enabled);
        expect(roundTripped.hashCode, enabled.hashCode);

        final disabled = enabled.copyWith(collapseZeroBalanceAssets: false);
        expect(disabled, isNot(enabled));
        expect(disabled.toJson()['collapseZeroBalanceAssets'], isFalse);

        // showAllAmounts clears hidden masks while preserving collapseZeroBalanceAssets
        final afterShowAll = enabled.showAllAmounts();
        expect(afterShowAll.hideOverviewHeader, isFalse);
        expect(afterShowAll.hiddenAmountAssetIds, isEmpty);
        expect(afterShowAll.collapseZeroBalanceAssets, isTrue);

        // Group subtotals & computeAssetOverview remain invariant with zero-balance accounts present
        final groupWithZero = <OverviewAccount>[
          acc(1, 1000),
          acc(2, 0),
          acc(3, -250),
        ];
        final overview = computeAssetOverview(groupWithZero, rates);
        expect(overview.netAsset, y(750));
        expect(computeAssetGroupSubtotalMinor(groupWithZero, rates), y(750));
        expect(
          formatAssetGroupSubtotal(
            groupAccounts: groupWithZero,
            rates: rates,
            hideAssetMoney: false,
            hiddenAmountAssetIds: const <int>{},
          ),
          '750.00',
        );
      },
    );

    test(
      'filters invalid group keys, deduplicates, fills missing standard groups, and round-trips idempotently',
      () {
        final parsed = AssetListDisplayPrefs.parse(
          jsonEncode({
            'groupOrder': ['debts', 'invalid_group', 'debts', '  credit  '],
            'collapsedGroups': ['credit', 'bogus'],
            'hiddenAmountAssetIds': [12, '5', -3, 0, 'bad'],
            'hideOverviewHeader': true,
          }),
        );

        expect(parsed.groupOrder, <String>[
          'debts',
          'credit',
          'normal',
          'deposits',
        ]);
        expect(parsed.collapsedGroups, <String>{'credit'});
        expect(parsed.hiddenAmountAssetIds, <int>{5, 12});
        expect(parsed.hideOverviewHeader, isTrue);
        expect(parsed.hasCustomHiddenAmounts, isTrue);

        // Idempotent encode -> parse round-trip
        final roundTripped = AssetListDisplayPrefs.parse(parsed.encode());
        expect(roundTripped, parsed);
        expect(roundTripped.hashCode, parsed.hashCode);

        // Toggle helpers & showAllAmounts reset
        final toggled = roundTripped
            .toggleGroupCollapsed('normal')
            .toggleGroupCollapsed('credit')
            .toggleAssetHidden(5)
            .toggleAssetHidden(99);
        expect(toggled.collapsedGroups, <String>{'normal'});
        expect(toggled.hiddenAmountAssetIds, <int>{12, 99});

        final cleared = toggled.showAllAmounts();
        expect(cleared.hideOverviewHeader, isFalse);
        expect(cleared.hiddenAmountAssetIds, isEmpty);
        expect(cleared.hasCustomHiddenAmounts, isFalse);
        // Preserves groupOrder and collapsedGroups when showing all amounts!
        expect(cleared.groupOrder, <String>[
          'debts',
          'credit',
          'normal',
          'deposits',
        ]);
        expect(cleared.collapsedGroups, <String>{'normal'});
      },
    );

    test(
      'group subtotals conserve netAsset across all 3 groups and mask to *** when any active account in group is hidden',
      () {
        final all = book101.values.toList();
        final normalGroup = all
            .where(
              (a) => a.type != AssetType.credit && a.type != AssetType.debt,
            )
            .toList();
        final creditGroup = all
            .where((a) => a.type == AssetType.credit)
            .toList();
        final debtsGroup = all.where((a) => a.type == AssetType.debt).toList();

        final normalSub = computeAssetGroupSubtotalMinor(normalGroup, rates);
        final creditSub = computeAssetGroupSubtotalMinor(creditGroup, rates);
        final debtsSub = computeAssetGroupSubtotalMinor(debtsGroup, rates);
        final totalOverview = computeAssetOverview(all, rates);

        // Exact BigInt cent conservation across all 3 groups (HALF_UP, zero double)
        expect(normalSub + creditSub + debtsSub, totalOverview.netAsset);

        // No hidden accounts -> formatted 2-decimal Money strings
        expect(
          formatAssetGroupSubtotal(
            groupAccounts: normalGroup,
            rates: rates,
            hideAssetMoney: false,
            hiddenAmountAssetIds: const <int>{},
          ),
          '2983.84',
        );
        expect(
          formatAssetGroupSubtotal(
            groupAccounts: creditGroup,
            rates: rates,
            hideAssetMoney: false,
            hiddenAmountAssetIds: const <int>{},
          ),
          '-1855.00',
        );
        expect(
          formatAssetGroupSubtotal(
            groupAccounts: debtsGroup,
            rates: rates,
            hideAssetMoney: false,
            hiddenAmountAssetIds: const <int>{},
          ),
          '-160.00',
        );

        // Hide ONE normal account (id=1) -> normal group subtotal masks to '***'
        // to prevent subtraction deduction, while credit & debts stay visible!
        expect(
          formatAssetGroupSubtotal(
            groupAccounts: normalGroup,
            rates: rates,
            hideAssetMoney: false,
            hiddenAmountAssetIds: const <int>{1},
          ),
          '***',
        );
        expect(
          formatAssetGroupSubtotal(
            groupAccounts: creditGroup,
            rates: rates,
            hideAssetMoney: false,
            hiddenAmountAssetIds: const <int>{1},
          ),
          '-1855.00',
        );

        // Archived account ID in hiddenAmountAssetIds does NOT mask active group!
        final normalWithArchived = <OverviewAccount>[
          ...normalGroup,
          acc(999, 500, status: AssetStatus.hidden),
        ];
        expect(
          formatAssetGroupSubtotal(
            groupAccounts: normalWithArchived,
            rates: rates,
            hideAssetMoney: false,
            hiddenAmountAssetIds: const <int>{999},
          ),
          '2983.84',
        );

        // Global hideAssetMoney == true -> masks all groups regardless of custom IDs
        expect(
          formatAssetGroupSubtotal(
            groupAccounts: creditGroup,
            rates: rates,
            hideAssetMoney: true,
            hiddenAmountAssetIds: const <int>{},
          ),
          '***',
        );
      },
    );

    test(
      'shouldMaskAssetOverviewSummary prevents subtraction deduction when any active counted account is hidden (A-03)',
      () {
        final candidates = <OverviewAccount>[
          acc(1, 1000), // active counted normal
          acc(2, 500, eff: 0), // active uncounted normal
          acc(
            3,
            300,
            type: AssetType.debt,
            sub: AssetType.debtBorrow,
            eff: 0,
          ), // active counted debt
          acc(
            4,
            200,
            type: AssetType.debt,
            sub: AssetType.debtLend,
            eff: 1,
          ), // active uncounted debt
          acc(5, 800, status: AssetStatus.hidden), // archived
          acc(6, 400, status: AssetStatus.settled), // settled
        ];

        // Clean baseline -> visible
        expect(
          shouldMaskAssetOverviewSummary(
            accounts: candidates,
            hideAssetMoney: false,
            hideOverviewHeader: false,
            hiddenAmountAssetIds: const <int>{},
          ),
          isFalse,
        );

        // Global hideAssetMoney -> masked
        expect(
          shouldMaskAssetOverviewSummary(
            accounts: candidates,
            hideAssetMoney: true,
            hideOverviewHeader: false,
            hiddenAmountAssetIds: const <int>{},
          ),
          isTrue,
        );

        // Explicit hideOverviewHeader -> masked
        expect(
          shouldMaskAssetOverviewSummary(
            accounts: candidates,
            hideAssetMoney: false,
            hideOverviewHeader: true,
            hiddenAmountAssetIds: const <int>{},
          ),
          isTrue,
        );

        // Active counted normal (id=1) or active counted debt (id=3) in hiddenAmountAssetIds -> masked
        expect(
          shouldMaskAssetOverviewSummary(
            accounts: candidates,
            hideAssetMoney: false,
            hideOverviewHeader: false,
            hiddenAmountAssetIds: const <int>{1},
          ),
          isTrue,
        );
        expect(
          shouldMaskAssetOverviewSummary(
            accounts: candidates,
            hideAssetMoney: false,
            hideOverviewHeader: false,
            hiddenAmountAssetIds: const <int>{3},
          ),
          isTrue,
        );

        // Uncounted (id=2, 4) or archived/settled (id=5, 6) do NOT contribute to net worth -> not masked
        expect(
          shouldMaskAssetOverviewSummary(
            accounts: candidates,
            hideAssetMoney: false,
            hideOverviewHeader: false,
            hiddenAmountAssetIds: const <int>{2, 4, 5, 6, 999},
          ),
          isFalse,
        );
      },
    );
  });
}
