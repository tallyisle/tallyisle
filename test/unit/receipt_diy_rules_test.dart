import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/receipt_diy_rules.dart';

void main() {
  group(
    'DiyToolbarConfig & DiyToolbarAction (frequentRemarks + keypadMultiplyDivide + autoSelectFirstCategory + autoLinkCategoryAccount + picker styles)',
    () {
      test(
        'frequentRemarks, keypadMultiplyDivide, autoSelectFirstCategory, and autoLinkCategoryAccount default to disabled while the other 8 actions default to enabled',
        () {
          expect(DiyToolbarAction.values, hasLength(12));
          expect(DiyToolbarAction.frequentRemarks.key, 'frequent_remarks');
          expect(DiyToolbarAction.frequentRemarks.label, '常用备注');
          expect(
            DiyToolbarAction.frequentRemarks.description,
            '展示分类常用备注候选条并自动统计备注词频',
          );
          expect(DiyToolbarAction.frequentRemarks.defaultEnabled, isFalse);

          expect(DiyToolbarAction.keypadMultiplyDivide.key, 'keypad_mul_div');
          expect(DiyToolbarAction.keypadMultiplyDivide.label, '乘除运算');
          expect(
            DiyToolbarAction.keypadMultiplyDivide.description,
            '开启后在记账数字键盘长按 + / − 可输入 × / ÷',
          );
          expect(DiyToolbarAction.keypadMultiplyDivide.defaultEnabled, isFalse);

          expect(
            DiyToolbarAction.autoSelectFirstCategory.key,
            'auto_select_first_cat',
          );
          expect(DiyToolbarAction.autoSelectFirstCategory.label, '默认选中首个分类');
          expect(
            DiyToolbarAction.autoSelectFirstCategory.description,
            '每次进入记一笔或切换类型时，自动选中排在第一位的分类',
          );
          expect(
            DiyToolbarAction.autoSelectFirstCategory.defaultEnabled,
            isFalse,
          );

          expect(
            DiyToolbarAction.autoLinkCategoryAccount.key,
            'auto_link_category_account',
          );
          expect(DiyToolbarAction.autoLinkCategoryAccount.label, '分类关联上次账户');
          expect(
            DiyToolbarAction.autoLinkCategoryAccount.description,
            '选分类时自动带出该分类上一笔的账户',
          );
          expect(
            DiyToolbarAction.autoLinkCategoryAccount.defaultEnabled,
            isFalse,
          );

          for (final action in DiyToolbarAction.values) {
            if (action == DiyToolbarAction.frequentRemarks ||
                action == DiyToolbarAction.keypadMultiplyDivide ||
                action == DiyToolbarAction.autoSelectFirstCategory ||
                action == DiyToolbarAction.autoLinkCategoryAccount) {
              expect(
                action.defaultEnabled,
                isFalse,
                reason: '${action.key} should default OFF',
              );
            } else {
              expect(
                action.defaultEnabled,
                isTrue,
                reason: '${action.key} should default ON',
              );
            }
          }

          final defaults = DiyToolbarConfig.defaults();
          expect(defaults.items, hasLength(12));
          expect(defaults.datePickerStyle, RecordDatePickerStyle.calendar);
          expect(defaults.timePickerStyle, RecordTimePickerStyle.wheel);
          expect(defaults.isEnabled(DiyToolbarAction.frequentRemarks), isFalse);
          expect(
            defaults.isEnabled(DiyToolbarAction.keypadMultiplyDivide),
            isFalse,
          );
          expect(
            defaults.isEnabled(DiyToolbarAction.autoSelectFirstCategory),
            isFalse,
          );
          expect(
            defaults.isEnabled(DiyToolbarAction.autoLinkCategoryAccount),
            isFalse,
          );
          expect(defaults.visibleActions, hasLength(8));
          expect(
            defaults.visibleActions.contains(DiyToolbarAction.frequentRemarks),
            isFalse,
          );
          expect(
            defaults.visibleActions.contains(
              DiyToolbarAction.keypadMultiplyDivide,
            ),
            isFalse,
          );
          expect(
            defaults.visibleActions.contains(
              DiyToolbarAction.autoSelectFirstCategory,
            ),
            isFalse,
          );
          expect(
            defaults.visibleActions.contains(
              DiyToolbarAction.autoLinkCategoryAccount,
            ),
            isFalse,
          );
        },
      );

      test(
        'decode(null/empty/corrupt) and legacy 8/10/11-item or list JSON normalize all 12 actions & default styles safely',
        () {
          for (final raw in <String?>[null, '', '   ', '{corrupt-json', '42']) {
            final cfg = DiyToolbarConfig.decode(raw);
            expect(cfg.items, hasLength(12));
            expect(cfg.datePickerStyle, RecordDatePickerStyle.calendar);
            expect(cfg.timePickerStyle, RecordTimePickerStyle.wheel);
            expect(cfg.isEnabled(DiyToolbarAction.frequentRemarks), isFalse);
            expect(
              cfg.isEnabled(DiyToolbarAction.keypadMultiplyDivide),
              isFalse,
            );
            expect(
              cfg.isEnabled(DiyToolbarAction.autoSelectFirstCategory),
              isFalse,
            );
            expect(
              cfg.isEnabled(DiyToolbarAction.autoLinkCategoryAccount),
              isFalse,
            );
          }

          // Simulate an upgraded user whose saved preference JSON only had the original 8 actions.
          final legacyEightItemsJson = jsonEncode({
            'version': 1,
            'items': [
              {'key': 'location', 'enabled': true},
              {'key': 'tags', 'enabled': false},
              {'key': 'images', 'enabled': true},
              {'key': 'discount', 'enabled': true},
              {'key': 'exclude_budget', 'enabled': true},
              {'key': 'exclude_ex_in', 'enabled': false},
              {'key': 'currency', 'enabled': true},
              {'key': 'templates', 'enabled': true},
            ],
          });
          final migrated = DiyToolbarConfig.decode(legacyEightItemsJson);
          expect(migrated.items, hasLength(12));
          expect(migrated.items.first.action, DiyToolbarAction.location);
          expect(migrated.isEnabled(DiyToolbarAction.tags), isFalse);
          expect(migrated.isEnabled(DiyToolbarAction.excludeExIn), isFalse);
          expect(migrated.isEnabled(DiyToolbarAction.frequentRemarks), isFalse);
          expect(
            migrated.isEnabled(DiyToolbarAction.keypadMultiplyDivide),
            isFalse,
          );
          expect(
            migrated.isEnabled(DiyToolbarAction.autoSelectFirstCategory),
            isFalse,
          );
          expect(
            migrated.isEnabled(DiyToolbarAction.autoLinkCategoryAccount),
            isFalse,
          );
          expect(migrated.datePickerStyle, RecordDatePickerStyle.calendar);
          expect(migrated.timePickerStyle, RecordTimePickerStyle.wheel);

          // Simulate an 11-item upgraded user omitting auto_link_category_account.
          final legacyElevenItemsJson = jsonEncode({
            'version': 1,
            'items': [
              for (final a in DiyToolbarAction.values)
                if (a != DiyToolbarAction.autoLinkCategoryAccount)
                  {'key': a.key, 'enabled': true},
            ],
          });
          final migratedEleven = DiyToolbarConfig.decode(legacyElevenItemsJson);
          expect(migratedEleven.items, hasLength(12));
          expect(
            migratedEleven.isEnabled(DiyToolbarAction.autoSelectFirstCategory),
            isTrue,
          );
          expect(
            migratedEleven.isEnabled(DiyToolbarAction.autoLinkCategoryAccount),
            isFalse,
          );

          // Simulate a 10-item upgraded user with frequent_remarks & keypad_mul_div ON, omitting newer items & styles.
          final legacyTenItemsJson = jsonEncode({
            'version': 1,
            'items': [
              for (final a in DiyToolbarAction.values)
                if (a != DiyToolbarAction.autoSelectFirstCategory &&
                    a != DiyToolbarAction.autoLinkCategoryAccount)
                  {'key': a.key, 'enabled': true},
            ],
          });
          final migratedTen = DiyToolbarConfig.decode(legacyTenItemsJson);
          expect(migratedTen.items, hasLength(12));
          expect(
            migratedTen.isEnabled(DiyToolbarAction.frequentRemarks),
            isTrue,
          );
          expect(
            migratedTen.isEnabled(DiyToolbarAction.keypadMultiplyDivide),
            isTrue,
          );
          expect(
            migratedTen.isEnabled(DiyToolbarAction.autoSelectFirstCategory),
            isFalse,
          );
          expect(
            migratedTen.isEnabled(DiyToolbarAction.autoLinkCategoryAccount),
            isFalse,
          );
          expect(migratedTen.datePickerStyle, RecordDatePickerStyle.calendar);
          expect(migratedTen.timePickerStyle, RecordTimePickerStyle.wheel);

          // Legacy raw List JSON safely defaults picker styles and normalizes missing items.
          final legacyListJson = jsonEncode(['location', 'tags']);
          final legacyListDecoded = DiyToolbarConfig.decode(legacyListJson);
          expect(legacyListDecoded.items, hasLength(12));
          expect(
            legacyListDecoded.items.first.action,
            DiyToolbarAction.location,
          );
          expect(
            legacyListDecoded.isEnabled(
              DiyToolbarAction.autoSelectFirstCategory,
            ),
            isFalse,
          );
          expect(
            legacyListDecoded.isEnabled(
              DiyToolbarAction.autoLinkCategoryAccount,
            ),
            isFalse,
          );
          expect(
            legacyListDecoded.datePickerStyle,
            RecordDatePickerStyle.calendar,
          );
          expect(
            legacyListDecoded.timePickerStyle,
            RecordTimePickerStyle.wheel,
          );

          // Missing boolean `enabled` field in map entry falls back to action.defaultEnabled.
          final missingBoolFieldJson = jsonEncode({
            'items': [
              {'key': 'frequent_remarks'},
              {'key': 'keypad_mul_div'},
              {'key': 'auto_select_first_cat'},
              {'key': 'auto_link_category_account'},
              {'key': 'tags'},
            ],
          });
          final missingBoolDecoded = DiyToolbarConfig.decode(
            missingBoolFieldJson,
          );
          expect(
            missingBoolDecoded.isEnabled(DiyToolbarAction.frequentRemarks),
            isFalse,
          );
          expect(
            missingBoolDecoded.isEnabled(DiyToolbarAction.keypadMultiplyDivide),
            isFalse,
          );
          expect(
            missingBoolDecoded.isEnabled(
              DiyToolbarAction.autoSelectFirstCategory,
            ),
            isFalse,
          );
          expect(
            missingBoolDecoded.isEnabled(
              DiyToolbarAction.autoLinkCategoryAccount,
            ),
            isFalse,
          );
          expect(missingBoolDecoded.isEnabled(DiyToolbarAction.tags), isTrue);
        },
      );

      test(
        'toggling frequentRemarks, keypadMultiplyDivide, autoSelectFirstCategory, and autoLinkCategoryAccount ON and OFF round-trips cleanly through JSON',
        () {
          final enabledCfg = DiyToolbarConfig.defaults()
              .setEnabled(DiyToolbarAction.frequentRemarks, true)
              .setEnabled(DiyToolbarAction.keypadMultiplyDivide, true)
              .setEnabled(DiyToolbarAction.autoSelectFirstCategory, true)
              .setEnabled(DiyToolbarAction.autoLinkCategoryAccount, true);
          expect(
            enabledCfg.isEnabled(DiyToolbarAction.frequentRemarks),
            isTrue,
          );
          expect(
            enabledCfg.isEnabled(DiyToolbarAction.keypadMultiplyDivide),
            isTrue,
          );
          expect(
            enabledCfg.isEnabled(DiyToolbarAction.autoSelectFirstCategory),
            isTrue,
          );
          expect(
            enabledCfg.isEnabled(DiyToolbarAction.autoLinkCategoryAccount),
            isTrue,
          );
          expect(enabledCfg.visibleActions, hasLength(12));

          final decodedOn = DiyToolbarConfig.decode(enabledCfg.encode());
          expect(decodedOn, equals(enabledCfg));
          expect(decodedOn.isEnabled(DiyToolbarAction.frequentRemarks), isTrue);
          expect(
            decodedOn.isEnabled(DiyToolbarAction.keypadMultiplyDivide),
            isTrue,
          );
          expect(
            decodedOn.isEnabled(DiyToolbarAction.autoSelectFirstCategory),
            isTrue,
          );
          expect(
            decodedOn.isEnabled(DiyToolbarAction.autoLinkCategoryAccount),
            isTrue,
          );
          expect(decodedOn.items, enabledCfg.items);

          final disabledAgain = decodedOn
              .setEnabled(DiyToolbarAction.frequentRemarks, false)
              .setEnabled(DiyToolbarAction.keypadMultiplyDivide, false)
              .setEnabled(DiyToolbarAction.autoSelectFirstCategory, false)
              .setEnabled(DiyToolbarAction.autoLinkCategoryAccount, false);
          final decodedOff = DiyToolbarConfig.decode(disabledAgain.encode());
          expect(
            decodedOff.isEnabled(DiyToolbarAction.frequentRemarks),
            isFalse,
          );
          expect(
            decodedOff.isEnabled(DiyToolbarAction.keypadMultiplyDivide),
            isFalse,
          );
          expect(
            decodedOff.isEnabled(DiyToolbarAction.autoSelectFirstCategory),
            isFalse,
          );
          expect(
            decodedOff.isEnabled(DiyToolbarAction.autoLinkCategoryAccount),
            isFalse,
          );
          expect(decodedOff.visibleActions, hasLength(8));
        },
      );

      test(
        'RecordDatePickerStyle & RecordTimePickerStyle round-trip in JSON, survive setEnabled/moveItem/reorderForListView/normalize, and reset on defaults()',
        () {
          expect(
            RecordDatePickerStyle.fromKey('wheel'),
            RecordDatePickerStyle.wheel,
          );
          expect(
            RecordDatePickerStyle.fromKey('calendar'),
            RecordDatePickerStyle.calendar,
          );
          expect(
            RecordDatePickerStyle.fromKey(null),
            RecordDatePickerStyle.calendar,
          );
          expect(
            RecordDatePickerStyle.fromKey('unknown'),
            RecordDatePickerStyle.calendar,
          );

          expect(
            RecordTimePickerStyle.fromKey('dial'),
            RecordTimePickerStyle.dial,
          );
          expect(
            RecordTimePickerStyle.fromKey('wheel'),
            RecordTimePickerStyle.wheel,
          );
          expect(
            RecordTimePickerStyle.fromKey(null),
            RecordTimePickerStyle.wheel,
          );
          expect(
            RecordTimePickerStyle.fromKey(123),
            RecordTimePickerStyle.wheel,
          );

          final base = DiyToolbarConfig.defaults();
          final styled = base.copyWithStyles(
            datePickerStyle: RecordDatePickerStyle.wheel,
            timePickerStyle: RecordTimePickerStyle.dial,
          );
          expect(styled.datePickerStyle, RecordDatePickerStyle.wheel);
          expect(styled.timePickerStyle, RecordTimePickerStyle.dial);
          expect(styled.items, base.items);
          expect(styled == base, isFalse);

          // Partial copyWithStyles preserves the other style field.
          final partialDate = styled.copyWithStyles(
            datePickerStyle: RecordDatePickerStyle.calendar,
          );
          expect(partialDate.datePickerStyle, RecordDatePickerStyle.calendar);
          expect(partialDate.timePickerStyle, RecordTimePickerStyle.dial);

          final jsonMap = styled.toJson();
          expect(jsonMap['version'], 1);
          expect(jsonMap['datePickerStyle'], 'wheel');
          expect(jsonMap['timePickerStyle'], 'dial');
          expect(jsonMap['items'], isA<List<Object?>>());

          final roundTripped = DiyToolbarConfig.decode(styled.encode());
          expect(roundTripped, equals(styled));
          expect(roundTripped.hashCode, styled.hashCode);
          expect(roundTripped.datePickerStyle, RecordDatePickerStyle.wheel);
          expect(roundTripped.timePickerStyle, RecordTimePickerStyle.dial);

          // setEnabled, moveItem, reorderForListView, and normalize preserve styles.
          final afterSetEnabled = roundTripped.setEnabled(
            DiyToolbarAction.autoSelectFirstCategory,
            true,
          );
          expect(afterSetEnabled.datePickerStyle, RecordDatePickerStyle.wheel);
          expect(afterSetEnabled.timePickerStyle, RecordTimePickerStyle.dial);

          final afterMoveSame = afterSetEnabled.moveItem(2, 2);
          expect(afterMoveSame.datePickerStyle, RecordDatePickerStyle.wheel);
          expect(afterMoveSame.timePickerStyle, RecordTimePickerStyle.dial);

          final afterMove = afterSetEnabled.moveItem(10, 0);
          expect(
            afterMove.items.first.action,
            DiyToolbarAction.autoSelectFirstCategory,
          );
          expect(afterMove.datePickerStyle, RecordDatePickerStyle.wheel);
          expect(afterMove.timePickerStyle, RecordTimePickerStyle.dial);

          final afterReorder = afterMove.reorderForListView(0, 3);
          expect(afterReorder.datePickerStyle, RecordDatePickerStyle.wheel);
          expect(afterReorder.timePickerStyle, RecordTimePickerStyle.dial);

          final afterNormalize = DiyToolbarConfig.normalize(
            afterReorder.items.take(4),
            datePickerStyle: afterReorder.datePickerStyle,
            timePickerStyle: afterReorder.timePickerStyle,
          );
          expect(afterNormalize.items, hasLength(12));
          expect(afterNormalize.datePickerStyle, RecordDatePickerStyle.wheel);
          expect(afterNormalize.timePickerStyle, RecordTimePickerStyle.dial);

          // Reset via defaults() restores calendar + wheel.
          final reset = DiyToolbarConfig.defaults();
          expect(reset.datePickerStyle, RecordDatePickerStyle.calendar);
          expect(reset.timePickerStyle, RecordTimePickerStyle.wheel);
          expect(
            reset.isEnabled(DiyToolbarAction.autoSelectFirstCategory),
            isFalse,
          );
          expect(
            reset.isEnabled(DiyToolbarAction.autoLinkCategoryAccount),
            isFalse,
          );
        },
      );
    },
  );

  group('Category-linked last account pure rules (record-entry.md R1)', () {
    CategoryAccountHistoryRecord rec({
      required String id,
      int type = RecordType.expense,
      int catId = 10,
      int assetId = 1,
      int fromAssetId = noRef,
      BigInt? moneyMinor,
      required int time,
      int? createDate,
      String? installment,
      String? relInfo,
      String? extraInfo,
    }) => (
      recordId: id,
      type: type,
      recordCatId: catId,
      assetId: assetId,
      fromAssetId: fromAssetId,
      moneyMinor: moneyMinor ?? BigInt.from(1000),
      recordTime: time,
      createDate: createDate,
      installment: installment,
      relInfo: relInfo,
      extraInfo: extraInfo,
    );

    test(
      'buildCategoryRecentAccountIds sorts by recordTime DESC then createDate DESC then recordId DESC, shares cross-type history, excludes children/installments/unassigned/corrupt rows, and deduplicates per exact category',
      () {
        final history = buildCategoryRecentAccountIds([
          // Backdated bill created later (createDate=5000) must NOT outrank newer recordTime.
          rec(
            id: 'r-backdated',
            catId: 10,
            assetId: 2,
            time: 1000,
            createDate: 5000,
          ),
          // Reimbursable bill uses fromAssetId (or legacy assetId fallback) and shares history with expense.
          rec(
            id: 'r-reimb',
            type: RecordType.reimbursable,
            catId: 10,
            assetId: noRef,
            fromAssetId: 3,
            time: 2000,
            createDate: 2000,
          ),
          // Legacy migrated reimbursable bill with fromAssetId=-1 falls back to assetId.
          rec(
            id: 'r-reimb-legacy',
            type: RecordType.reimbursable,
            catId: 10,
            assetId: 4,
            fromAssetId: noRef,
            time: 1500,
            createDate: 1500,
          ),
          // Newest regular expense on asset 1 (repeated older occurrence should deduplicate).
          rec(
            id: 'r-newest',
            catId: 10,
            assetId: 1,
            time: 3000,
            createDate: 3000,
          ),
          rec(
            id: 'r-older-dup',
            catId: 10,
            assetId: 1,
            time: 500,
            createDate: 500,
          ),
          // Same recordTime tie-breaker: higher createDate wins, then higher recordId.
          rec(
            id: 'r-tie-a',
            catId: 20,
            assetId: 5,
            time: 4000,
            createDate: 4001,
          ),
          rec(
            id: 'r-tie-b',
            catId: 20,
            assetId: 6,
            time: 4000,
            createDate: 4002,
          ),
          rec(
            id: 'r-tie-c',
            catId: 21,
            assetId: 7,
            time: 4000,
            createDate: 4000,
          ),
          rec(
            id: 'r-tie-d',
            catId: 21,
            assetId: 8,
            time: 4000,
            createDate: 4000,
          ),
          // Advance income/expense are eligible.
          rec(
            id: 'r-adv-in',
            type: RecordType.advanceIncome,
            catId: 30,
            assetId: 9,
            time: 6000,
          ),
          rec(
            id: 'r-adv-ex',
            type: RecordType.advanceExpense,
            catId: 31,
            assetId: 10,
            time: 6100,
          ),
          // Excluded records even with newer recordTime:
          // 1. Refund child
          rec(
            id: 'r-refund',
            catId: 10,
            assetId: 99,
            time: 9000,
            relInfo: jsonEncode({
              'lrefundi': {'rfobid': 'r-newest'},
            }),
          ),
          // 2. Reimbursement receipt child (both type=15 and riobid)
          rec(
            id: 'r-reimb-receipt',
            type: RecordType.reimburseReceipt,
            catId: 10,
            assetId: 98,
            time: 9100,
            relInfo: jsonEncode({
              'lreimbursei': {'riobid': 'r-reimb'},
            }),
          ),
          // 3. Advance settlement child (adbi_origin_id)
          rec(
            id: 'r-adv-child',
            type: RecordType.expense,
            catId: 10,
            assetId: 97,
            time: 9200,
            extraInfo: jsonEncode({'adbi_origin_id': 'r-adv-ex'}),
          ),
          // 4. Installment-generated bill
          rec(
            id: 'r-inst',
            type: RecordType.expense,
            catId: 10,
            assetId: 96,
            time: 9300,
            installment: 'inst-1-1',
          ),
          // 5. Unassigned account (including deposit deduction expense assetId=-1)
          rec(id: 'r-no-acct', catId: 10, assetId: noRef, time: 9400),
          // 6. Transfer & fee child & balance adjust & debt types
          rec(
            id: 'r-transfer',
            type: RecordType.transfer,
            catId: 10,
            assetId: 95,
            fromAssetId: 95,
            time: 9500,
          ),
          rec(
            id: 'r-fee',
            type: RecordType.fee,
            catId: 10,
            assetId: 94,
            time: 9600,
            relInfo: jsonEncode({
              'ltfeei': {'tff': 0, 'tfrepay': false, 'tfobid': 'r-transfer'},
            }),
          ),
          // 7. Corrupt JSON metadata is safely skipped without throwing.
          rec(
            id: 'r-corrupt-rel',
            catId: 10,
            assetId: 93,
            time: 9700,
            relInfo: '{corrupt',
          ),
          rec(
            id: 'r-corrupt-extra',
            catId: 10,
            assetId: 92,
            time: 9800,
            extraInfo: '[not-a-map]',
          ),
          // 8. Missing category
          rec(id: 'r-no-cat', catId: noRef, assetId: 1, time: 9900),
          // 9. Standalone negative refund/clawback without rfobid (e.g. CSV/converter import)
          rec(
            id: 'r-standalone-neg-expense',
            type: RecordType.expense,
            catId: 10,
            assetId: 91,
            moneyMinor: BigInt.from(-500),
            time: 9950,
          ),
          rec(
            id: 'r-standalone-neg-income',
            type: RecordType.income,
            catId: 10,
            assetId: 90,
            moneyMinor: BigInt.from(-800),
            time: 9960,
          ),
          // 10. Zero-amount (e.g. 100% discounted) valid bill IS eligible, and an excluded
          // newer row on the SAME account must NOT poison pre-dedup short-circuiting.
          rec(
            id: 'r-excluded-same-acct-newer',
            type: RecordType.expense,
            catId: 32,
            assetId: 11,
            time: 9970,
            extraInfo: jsonEncode({'adbi_origin_id': 'r-adv-ex'}),
          ),
          rec(
            id: 'r-zero-net-valid',
            type: RecordType.expense,
            catId: 32,
            assetId: 11,
            moneyMinor: BigInt.zero,
            time: 6200,
          ),
        ]);

        expect(history[10], const <int>[1, 3, 4, 2]);
        expect(history[20], const <int>[6, 5]);
        expect(history[21], const <int>[8, 7]);
        expect(history[30], const <int>[9]);
        expect(history[31], const <int>[10]);
        expect(history[32], const <int>[11]);
        expect(history.containsKey(noRef), isFalse);
      },
    );

    test(
      'resolveCategoryLinkedAccountId checks switch, exact category only, and skips hidden/settled/debt/deleted/cross-book accounts',
      () {
        final assets = <({int id, int type, int status})>[
          (id: 1, type: AssetType.normal, status: AssetStatus.hidden),
          (id: 2, type: AssetType.normal, status: AssetStatus.settled),
          (id: 3, type: AssetType.debt, status: AssetStatus.active),
          (id: 4, type: AssetType.normal, status: AssetStatus.active),
          (id: 5, type: AssetType.credit, status: AssetStatus.active),
        ];
        final bindings = <int, Set<int>>{
          4: <int>{2}, // visible ONLY in book 2
          5: <int>{1, 2}, // visible in book 1 & 2
        };
        final history = <int, List<int>>{
          10: const <int>[
            999,
            1,
            2,
            3,
            4,
            5,
          ], // only 5 eligible in book 1; 4 in book 2
          11: const <int>[1, 2, 3], // none eligible
        };

        final disabledCfg = DiyToolbarConfig.defaults();
        final enabledCfg = disabledCfg.setEnabled(
          DiyToolbarAction.autoLinkCategoryAccount,
          true,
        );

        // Disabled -> noRef
        expect(
          resolveCategoryLinkedAccountId(
            config: disabledCfg,
            categoryId: 10,
            bookId: 1,
            categoryRecentAccountIds: history,
            assets: assets,
            assetBookBindings: bindings,
          ),
          noRef,
        );

        // Enabled in book 1 -> skips missing(999), hidden(1), settled(2), debt(3), book2-only(4) -> hits 5.
        expect(
          resolveCategoryLinkedAccountId(
            config: enabledCfg,
            categoryId: 10,
            bookId: 1,
            categoryRecentAccountIds: history,
            assets: assets,
            assetBookBindings: bindings,
          ),
          5,
        );

        // Enabled in book 2 -> hits 4 before 5.
        expect(
          resolveCategoryLinkedAccountId(
            config: enabledCfg,
            categoryId: 10,
            bookId: 2,
            categoryRecentAccountIds: history,
            assets: assets,
            assetBookBindings: bindings,
          ),
          4,
        );

        // All historical accounts ineligible -> noRef (caller falls back to default/none).
        expect(
          resolveCategoryLinkedAccountId(
            config: enabledCfg,
            categoryId: 11,
            bookId: 1,
            categoryRecentAccountIds: history,
            assets: assets,
            assetBookBindings: bindings,
          ),
          noRef,
        );

        // Exact category only (subcategory 101 with no history does NOT fall back to parent 10).
        expect(
          resolveCategoryLinkedAccountId(
            config: enabledCfg,
            categoryId: 101,
            bookId: 1,
            categoryRecentAccountIds: history,
            assets: assets,
            assetBookBindings: bindings,
          ),
          noRef,
        );
        expect(
          resolveCategoryLinkedAccountId(
            config: enabledCfg,
            categoryId: null,
            bookId: 1,
            categoryRecentAccountIds: history,
            assets: assets,
            assetBookBindings: bindings,
          ),
          noRef,
        );
      },
    );
  });
}
