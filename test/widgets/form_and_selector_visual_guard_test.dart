import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/money.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/ledger/ledger_service.dart';
import 'package:tallyisle/data/tools/bank_card_service.dart';
import 'package:tallyisle/data/tools/note_service.dart';
import 'package:tallyisle/data/tools/template_remark_service.dart';
import 'package:tallyisle/data/tools/wish_service.dart';
import 'package:tallyisle/domain/ledger/asset_json.dart' show endOfMonthDay;
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/template_card_rules.dart'
    show BankCardType;
import 'package:tallyisle/features/assets/asset_editor_page.dart';
import 'package:tallyisle/features/bank_cards/bank_cards_page.dart';
import 'package:tallyisle/features/common/catalog_icons.dart';
import 'package:tallyisle/features/common/tally_account_picker.dart';
import 'package:tallyisle/features/common/tally_button.dart';
import 'package:tallyisle/features/common/tally_card.dart';
import 'package:tallyisle/features/common/tally_form_fields.dart';
import 'package:tallyisle/features/currencies/currencies_page.dart';
import 'package:tallyisle/features/notes/note_trash_page.dart';
import 'package:tallyisle/features/notes/notes_page.dart';
import 'package:tallyisle/features/periodic/periodic_editor_page.dart';
import 'package:tallyisle/features/reminder/reminder_providers.dart';
import 'package:tallyisle/features/templates/templates_page.dart';
import 'package:tallyisle/features/wishes/wishes_page.dart';
import 'package:tallyisle/platform/notifications.dart';

/// Strips `//` line comments and nested `/* ... */` block comments from Dart
/// source while preserving string literals and line breaks for accurate line
/// reporting.
String _stripDartComments(String source) {
  final out = StringBuffer();
  final n = source.length;
  var i = 0;

  while (i < n) {
    final c = source.codeUnitAt(i);

    if (c == 0x2F /* / */ && i + 1 < n && source.codeUnitAt(i + 1) == 0x2F) {
      i += 2;
      while (i < n && source.codeUnitAt(i) != 0x0A) {
        i++;
      }
      continue;
    }

    if (c == 0x2F /* / */ && i + 1 < n && source.codeUnitAt(i + 1) == 0x2A) {
      var depth = 1;
      i += 2;
      while (i < n && depth > 0) {
        final cur = source.codeUnitAt(i);
        if (cur == 0x0A) {
          out.write('\n');
          i++;
        } else if (cur == 0x2F &&
            i + 1 < n &&
            source.codeUnitAt(i + 1) == 0x2A) {
          depth++;
          i += 2;
        } else if (cur == 0x2A &&
            i + 1 < n &&
            source.codeUnitAt(i + 1) == 0x2F) {
          depth--;
          i += 2;
        } else {
          i++;
        }
      }
      continue;
    }

    final isRawString =
        c == 0x72 /* r */ &&
        i + 1 < n &&
        (source.codeUnitAt(i + 1) == 0x27 || source.codeUnitAt(i + 1) == 0x22);
    if (isRawString || c == 0x27 /* ' */ || c == 0x22 /* " */ ) {
      final raw = isRawString;
      if (raw) {
        out.writeCharCode(c);
        i++;
      }
      final quote = source.codeUnitAt(i);
      final isTriple =
          i + 2 < n &&
          source.codeUnitAt(i + 1) == quote &&
          source.codeUnitAt(i + 2) == quote;
      if (isTriple) {
        out.write(source.substring(i, i + 3));
        i += 3;
        while (i < n) {
          final cur = source.codeUnitAt(i);
          if (!raw && cur == 0x5C /* \ */ && i + 1 < n) {
            out.write(source.substring(i, i + 2));
            i += 2;
            continue;
          }
          if (cur == quote &&
              i + 2 < n &&
              source.codeUnitAt(i + 1) == quote &&
              source.codeUnitAt(i + 2) == quote) {
            out.write(source.substring(i, i + 3));
            i += 3;
            break;
          }
          out.writeCharCode(cur);
          i++;
        }
      } else {
        out.writeCharCode(quote);
        i++;
        while (i < n) {
          final cur = source.codeUnitAt(i);
          if (!raw && cur == 0x5C /* \ */ && i + 1 < n) {
            out.write(source.substring(i, i + 2));
            i += 2;
            continue;
          }
          out.writeCharCode(cur);
          i++;
          if (cur == quote || cur == 0x0A) {
            break;
          }
        }
      }
      continue;
    }

    out.writeCharCode(c);
    i++;
  }

  return out.toString();
}

List<File> _listDartFiles(String dirPath) {
  final dir = Directory(dirPath);
  if (!dir.existsSync()) return const [];
  final files =
      dir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  return files;
}

String _normalizePath(String path) => path.replaceAll('\\', '/');

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  for (var i = 0; i < 14; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

ThemeData _guardTheme(Brightness brightness, {required bool isDesktop}) {
  final scheme = ColorScheme.fromSeed(
    seedColor: const Color(0xFF2E7D6B),
    brightness: brightness,
  );
  return ThemeData(
    colorScheme: scheme,
    useMaterial3: true,
    cardTheme: tallyCardTheme(scheme),
    inputDecorationTheme: tallyInputDecorationTheme(
      scheme,
      isDesktop: isDesktop,
    ),
    chipTheme: tallyChipTheme(scheme, isDesktop: isDesktop),
    segmentedButtonTheme: tallySegmentedButtonTheme(
      scheme,
      isDesktop: isDesktop,
    ),
    filledButtonTheme: tallyPrimaryButtonTheme(scheme, isDesktop: isDesktop),
    outlinedButtonTheme: tallySoftOutlinedButtonTheme(
      scheme,
      isDesktop: isDesktop,
    ),
    textButtonTheme: tallyTextButtonTheme(scheme),
    floatingActionButtonTheme: tallyFabTheme(scheme),
  );
}

void _expectZeroDropdownButtons({required String label}) {
  final dropdownFinder = find.byWidgetPredicate((w) {
    final typeName = w.runtimeType.toString();
    return typeName.startsWith('DropdownButton');
  });
  expect(
    dropdownFinder,
    findsNothing,
    reason: '$label must not render any Material DropdownButton widget',
  );
}

const _viewports = <(String, Size, bool)>[
  ('mobile-390x844', Size(390, 844), false),
  ('desktop-1280x800', Size(1280, 800), true),
];

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('Static source guards for borderless 12dp forms & selectors', () {
    final dropdownCallPattern = RegExp(
      r'\bDropdownButton(?:FormField)?\s*(?:<[^>]*>)?\s*\(',
    );
    final outlineBorderCallPattern = RegExp(
      r'\bOutlineInputBorder\s*(?:\.\w+)?\s*\(',
    );
    final nativeDateTimePickerCallPattern = RegExp(
      r'\bshow(?:Date|Time|DateRange)Picker\s*\(',
    );

    test(
      'lib/ has 0 non-comment occurrences of showDatePicker(, showTimePicker(, or showDateRangePicker(',
      () {
        final files = _listDartFiles('lib');
        expect(files, isNotEmpty);
        final violations = <String>[];

        for (final file in files) {
          final normalized = _normalizePath(file.path);
          final stripped = _stripDartComments(file.readAsStringSync());
          final lines = stripped.split('\n');
          for (var i = 0; i < lines.length; i++) {
            final line = lines[i];
            if (line.contains('showDatePicker(') ||
                line.contains('showTimePicker(') ||
                line.contains('showDateRangePicker(') ||
                nativeDateTimePickerCallPattern.hasMatch(line)) {
              violations.add('$normalized:${i + 1}: ${line.trim()}');
            }
          }
        }

        expect(
          violations,
          isEmpty,
          reason:
              'Use showTallyDatePickerSheetOrDialog / showTallyTimePickerSheetOrDialog / '
              'showTallyDateRangePickerSheetOrDialog / showRecordDateTimeDialog / '
              'EmbeddedRecordDateTimePicker instead of native Material pickers:\n'
              '${violations.join('\n')}',
        );
      },
    );

    test(
      'lib/ has 0 non-comment occurrences of DropdownButton( or DropdownButtonFormField(',
      () {
        final files = _listDartFiles('lib');
        expect(files, isNotEmpty);
        final violations = <String>[];

        for (final file in files) {
          final normalized = _normalizePath(file.path);
          final stripped = _stripDartComments(file.readAsStringSync());
          final lines = stripped.split('\n');
          for (var i = 0; i < lines.length; i++) {
            final line = lines[i];
            if (line.contains('DropdownButton(') ||
                line.contains('DropdownButtonFormField(') ||
                dropdownCallPattern.hasMatch(line)) {
              violations.add('$normalized:${i + 1}: ${line.trim()}');
            }
          }
        }

        expect(
          violations,
          isEmpty,
          reason:
              'Use TallySelectField instead of DropdownButton / DropdownButtonFormField:\n'
              '${violations.join('\n')}',
        );
      },
    );

    test(
      'lib/ (excluding tally_form_fields.dart) has 0 non-comment occurrences of OutlineInputBorder(',
      () {
        const allowedFile = 'lib/features/common/tally_form_fields.dart';
        final files = _listDartFiles('lib');
        expect(files, isNotEmpty);
        final violations = <String>[];

        for (final file in files) {
          final normalized = _normalizePath(file.path);
          if (normalized == allowedFile ||
              normalized.endsWith('/$allowedFile')) {
            continue;
          }
          final stripped = _stripDartComments(file.readAsStringSync());
          final lines = stripped.split('\n');
          for (var i = 0; i < lines.length; i++) {
            final line = lines[i];
            if (line.contains('OutlineInputBorder(') ||
                outlineBorderCallPattern.hasMatch(line)) {
              violations.add('$normalized:${i + 1}: ${line.trim()}');
            }
          }
        }

        expect(
          violations,
          isEmpty,
          reason:
              'Rely on global tallyInputDecorationTheme (TallyFilledInputBorder) instead of OutlineInputBorder(:\n'
              '${violations.join('\n')}',
        );
      },
    );
  });

  group('Widget & responsive layout guards (390x844 mobile & 1280x800 desktop)', () {
    testWidgets(
      'AssetEditorPage(credit): bill-day opens showCreditDayPickerSheetOrDialog and selects 月底 cleanly',
      (tester) async {
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        late final AppDatabase db;
        await tester.runAsync(() async {
          db = AppDatabase(NativeDatabase.memory());
        });
        final scheduler = InMemoryReminderScheduler();
        var closed = false;
        Future<void> disposeDb() async {
          if (closed) return;
          closed = true;
          await tester.pumpWidget(const SizedBox());
          await _settle(tester);
          await tester.pump(const Duration(seconds: 1));
          await tester.runAsync(scheduler.dispose);
          await tester.runAsync(db.close);
        }

        addTearDown(disposeDb);

        for (final brightness in Brightness.values) {
          for (final (vpLabel, size, isDesktop) in _viewports) {
            tester.view.physicalSize = size;
            tester.view.devicePixelRatio = 1.0;
            final tag = 'AssetEditorPage(credit) $brightness $vpLabel';

            await tester.pumpWidget(
              ProviderScope(
                key: ValueKey('asset-editor-$brightness-$vpLabel'),
                retry: (_, _) => null,
                overrides: [
                  databaseProvider.overrideWith((ref) async => db),
                  reminderSchedulerProvider.overrideWithValue(scheduler),
                ],
                child: DesktopAdaptiveScope(
                  isDesktop: isDesktop,
                  child: MaterialApp(
                    theme: _guardTheme(brightness, isDesktop: isDesktop),
                    home: const AssetEditorPage(initialType: AssetType.credit),
                  ),
                ),
              ),
            );
            await _settle(tester);
            expect(tester.takeException(), isNull, reason: tag);
            _expectZeroDropdownButtons(label: tag);

            final billDayFinder = find.byKey(const Key('bill-day'));
            await tester.ensureVisible(billDayFinder);
            await _settle(tester);
            expect(billDayFinder, findsOneWidget, reason: tag);

            await tester.tap(billDayFinder);
            await _settle(tester);
            expect(tester.takeException(), isNull, reason: '$tag picker open');
            _expectZeroDropdownButtons(label: '$tag picker open');

            if (isDesktop) {
              expect(find.byType(Dialog), findsOneWidget, reason: tag);
            }
            expect(find.text('选择账单日'), findsOneWidget, reason: tag);
            expect(
              find.byKey(const Key('credit-day-option-1')),
              findsOneWidget,
              reason: tag,
            );
            expect(
              find.byKey(const Key('credit-day-option-28')),
              findsOneWidget,
              reason: tag,
            );

            final endOption = find.byKey(const Key('credit-day-option-end'));
            await tester.ensureVisible(endOption);
            await _settle(tester);
            expect(endOption, findsOneWidget, reason: tag);

            await tester.tap(endOption);
            await _settle(tester);
            expect(tester.takeException(), isNull, reason: '$tag picked end');

            final updatedField = tester.widget<TallySelectField<int>>(
              find.byKey(const Key('bill-day')),
            );
            expect(updatedField.value, endOfMonthDay, reason: tag);
            expect(updatedField.displayText, '月底', reason: tag);
            expect(find.text('月底'), findsOneWidget, reason: tag);
          }
        }

        await disposeDb();
      },
    );

    testWidgets(
      'CurrenciesPage: add-currency -> currency-preset opens searchable sheet/dialog without DropdownButton and selects preset cleanly',
      (tester) async {
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        late final AppDatabase db;
        await tester.runAsync(() async {
          db = AppDatabase(NativeDatabase.memory());
        });
        final scheduler = InMemoryReminderScheduler();
        var closed = false;
        Future<void> disposeDb() async {
          if (closed) return;
          closed = true;
          await tester.pumpWidget(const SizedBox());
          await _settle(tester);
          await tester.pump(const Duration(seconds: 1));
          await tester.runAsync(scheduler.dispose);
          await tester.runAsync(db.close);
        }

        addTearDown(disposeDb);

        for (final brightness in Brightness.values) {
          for (final (vpLabel, size, isDesktop) in _viewports) {
            tester.view.physicalSize = size;
            tester.view.devicePixelRatio = 1.0;
            final tag = 'CurrenciesPage $brightness $vpLabel';

            await tester.pumpWidget(
              ProviderScope(
                key: ValueKey('currencies-$brightness-$vpLabel'),
                retry: (_, _) => null,
                overrides: [
                  databaseProvider.overrideWith((ref) async => db),
                  reminderSchedulerProvider.overrideWithValue(scheduler),
                ],
                child: DesktopAdaptiveScope(
                  isDesktop: isDesktop,
                  child: MaterialApp(
                    theme: _guardTheme(brightness, isDesktop: isDesktop),
                    home: const CurrenciesPage(),
                  ),
                ),
              ),
            );
            await _settle(tester);
            expect(tester.takeException(), isNull, reason: tag);
            _expectZeroDropdownButtons(label: tag);

            final addBtn = find.byKey(const Key('add-currency'));
            expect(addBtn, findsOneWidget, reason: tag);
            await tester.tap(addBtn);
            await _settle(tester);
            expect(tester.takeException(), isNull, reason: '$tag add dialog');
            _expectZeroDropdownButtons(label: '$tag add dialog');

            final presetField = find.byKey(const Key('currency-preset'));
            await tester.ensureVisible(presetField);
            await _settle(tester);
            expect(presetField, findsOneWidget, reason: tag);

            await tester.tap(presetField);
            await _settle(tester);
            expect(tester.takeException(), isNull, reason: '$tag preset open');
            _expectZeroDropdownButtons(label: '$tag preset open');

            final searchInput = find.byKey(
              const Key('tally-select-search-input'),
            );
            expect(searchInput, findsOneWidget, reason: tag);
            if (isDesktop) {
              expect(find.byType(Dialog), findsNWidgets(2), reason: tag);
            }

            await tester.enterText(searchInput, 'TRY');
            await _settle(tester);
            expect(
              tester.takeException(),
              isNull,
              reason: '$tag preset search TRY',
            );

            final tryOption = find.textContaining('（TRY）');
            expect(tryOption, findsWidgets, reason: tag);
            await tester.tap(tryOption.last);
            await _settle(tester);
            expect(
              tester.takeException(),
              isNull,
              reason: '$tag preset selected TRY',
            );

            final codeField = tester.widget<TextField>(
              find.byKey(const Key('currency-code')),
            );
            expect(codeField.controller?.text, 'TRY', reason: tag);

            await tester.tap(find.text('取消'));
            await _settle(tester);
            expect(
              tester.takeException(),
              isNull,
              reason: '$tag dialog closed',
            );
          }
        }

        await disposeDb();
      },
    );

    testWidgets(
      'WishesPage, NotesPage, NoteTrashPage, TemplatesPage, RemarksPage, and BankCardsPage render empty states with 0 exceptions / 0 overflows',
      (tester) async {
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final fixedNow = DateTime(2026, 11, 26, 12, 0).millisecondsSinceEpoch;
        late final AppDatabase db;
        await tester.runAsync(() async {
          db = AppDatabase(NativeDatabase.memory(), nowMs: () => fixedNow);
        });
        final scheduler = InMemoryReminderScheduler();
        var closed = false;
        Future<void> disposeDb() async {
          if (closed) return;
          closed = true;
          await tester.pumpWidget(const SizedBox());
          await _settle(tester);
          await tester.pump(const Duration(seconds: 1));
          await tester.runAsync(scheduler.dispose);
          await tester.runAsync(db.close);
        }

        addTearDown(disposeDb);

        final pages = <(String, Widget Function())>[
          ('WishesPage', () => const WishesPage()),
          ('NotesPage', () => const NotesPage()),
          ('NoteTrashPage', () => const NoteTrashPage()),
          ('TemplatesPage', () => const TemplatesPage()),
          ('RemarksPage', () => const RemarksPage()),
          ('BankCardsPage', () => const BankCardsPage()),
        ];

        var firstMount = true;
        for (final brightness in Brightness.values) {
          for (final (vpLabel, size, isDesktop) in _viewports) {
            tester.view.physicalSize = size;
            tester.view.devicePixelRatio = 1.0;

            for (final (pageName, builder) in pages) {
              final tag = 'empty $pageName $brightness $vpLabel';
              await tester.pumpWidget(
                ProviderScope(
                  retry: (_, _) => null,
                  overrides: [
                    databaseProvider.overrideWith((ref) async => db),
                    reminderSchedulerProvider.overrideWithValue(scheduler),
                  ],
                  child: DesktopAdaptiveScope(
                    isDesktop: isDesktop,
                    child: MaterialApp(
                      key: ValueKey('empty-$pageName-$brightness-$vpLabel'),
                      theme: _guardTheme(brightness, isDesktop: isDesktop),
                      home: builder(),
                    ),
                  ),
                ),
              );
              if (firstMount) {
                await _settle(tester);
                firstMount = false;
              } else {
                await tester.pump();
                for (var i = 0; i < 6; i++) {
                  await tester.runAsync(
                    () =>
                        Future<void>.delayed(const Duration(milliseconds: 15)),
                  );
                  await tester.pump(const Duration(milliseconds: 40));
                }
              }
              expect(tester.takeException(), isNull, reason: tag);
              _expectZeroDropdownButtons(label: tag);
            }
          }
        }

        await disposeDb();
      },
    );

    testWidgets(
      'WishesPage, NotesPage, NoteTrashPage, TemplatesPage, RemarksPage, and BankCardsPage render populated cards with 0 exceptions / 0 overflows',
      (tester) async {
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final fixedNow = DateTime(2026, 11, 26, 12, 0).millisecondsSinceEpoch;
        late final AppDatabase db;
        await tester.runAsync(() async {
          db = AppDatabase(NativeDatabase.memory(), nowMs: () => fixedNow);
          final ledger = LedgerService(db);
          final accountId = await ledger.createAsset(
            commandId: 'guard-seed-asset',
            name: '招商银行储蓄卡',
            initial: Money.parse('12000.00'),
          );
          final books = await db.select(db.accountBooks).get();
          final bookId = books.first.id;
          final cats = await (db.select(
            db.recordCategories,
          )..where((c) => c.accountBookId.equals(bookId))).get();
          final expenseCat = cats
              .where((c) => c.type == RecordType.expense)
              .firstOrNull;

          final wishSvc = WishService(db);
          await wishSvc.createWish(
            commandId: 'guard-seed-wish-1',
            content: '年度家庭旅行心愿与长标题自适应排版验证',
            value: Money.parse('18800.00'),
            targetDate: DateTime(2026, 12, 20).millisecondsSinceEpoch,
            icon: 'travel',
          );
          final realizedId = await wishSvc.createWish(
            commandId: 'guard-seed-wish-2',
            content: '降噪耳机',
            value: Money.parse('1999.00'),
            icon: 'digital',
          );
          await wishSvc.markRealized(
            commandId: 'guard-seed-wish-2-done',
            id: realizedId,
          );

          final noteSvc = NoteService(db);
          await noteSvc.createNote(
            commandId: 'guard-seed-note-active',
            title: '月底对账清单',
            content: '核对信用卡账单日、水电燃气代扣以及定存到期结息记录。',
          );
          final trashedNoteId = await noteSvc.createNote(
            commandId: 'guard-seed-note-trash',
            title: '旧购物清单',
            content: '已完成的采购备忘，移入回收站测试恢复与彻底删除按钮排版。',
          );
          await noteSvc.moveToTrash(
            commandId: 'guard-seed-note-trash-move',
            id: trashedNoteId,
          );

          final tplSvc = TemplateRemarkService(db);
          await tplSvc.saveTemplate(
            commandId: 'guard-seed-template',
            draft: TemplateDraft(
              type: RecordType.expense,
              money: Money.parse('28.50'),
              bookId: bookId,
              name: '工作日早餐咖啡',
              categoryId: expenseCat?.id,
              assetId: accountId,
              remark: '美式咖啡 + 全麦三明治',
              autoSave: true,
            ),
          );
          await tplSvc.createRemark(
            commandId: 'guard-seed-remark',
            content: '公司园区食堂午餐补贴后实付',
            recordCatId: expenseCat?.id ?? noRef,
            usedTimes: 12,
          );

          final cardSvc = BankCardService(db);
          await cardSvc.saveBankCard(
            commandId: 'guard-seed-card-debit',
            draft: BankCardDraft(
              cardType: BankCardType.debit,
              cardName: '招商银行工资储蓄卡',
              cardNo: '6225880123456789',
              cardOwner: '张三',
              remark: '代发工资与房贷扣款卡',
              cardAssetId: accountId,
            ),
          );
          await cardSvc.saveBankCard(
            commandId: 'guard-seed-card-credit',
            draft: const BankCardDraft(
              cardType: BankCardType.credit,
              cardName: '交通银行标准白金信用卡',
              cardNo: '5201520012345678',
              cardOwner: '张三',
              remark: '超市周五满减活动卡',
            ),
          );
        });

        final scheduler = InMemoryReminderScheduler();
        var closed = false;
        Future<void> disposeDb() async {
          if (closed) return;
          closed = true;
          await tester.pumpWidget(const SizedBox());
          await _settle(tester);
          await tester.pump(const Duration(seconds: 1));
          await tester.runAsync(scheduler.dispose);
          await tester.runAsync(db.close);
        }

        addTearDown(disposeDb);

        final pages = <(String, Widget Function())>[
          ('WishesPage', () => const WishesPage()),
          ('NotesPage', () => const NotesPage()),
          ('NoteTrashPage', () => const NoteTrashPage()),
          ('TemplatesPage', () => const TemplatesPage()),
          ('RemarksPage', () => const RemarksPage()),
          ('BankCardsPage', () => const BankCardsPage()),
        ];

        var firstMount = true;
        for (final brightness in Brightness.values) {
          for (final (vpLabel, size, isDesktop) in _viewports) {
            tester.view.physicalSize = size;
            tester.view.devicePixelRatio = 1.0;

            for (final (pageName, builder) in pages) {
              final tag = 'populated $pageName $brightness $vpLabel';
              await tester.pumpWidget(
                ProviderScope(
                  retry: (_, _) => null,
                  overrides: [
                    databaseProvider.overrideWith((ref) async => db),
                    reminderSchedulerProvider.overrideWithValue(scheduler),
                  ],
                  child: DesktopAdaptiveScope(
                    isDesktop: isDesktop,
                    child: MaterialApp(
                      key: ValueKey('populated-$pageName-$brightness-$vpLabel'),
                      theme: _guardTheme(brightness, isDesktop: isDesktop),
                      home: builder(),
                    ),
                  ),
                ),
              );
              if (firstMount) {
                await _settle(tester);
                firstMount = false;
              } else {
                await tester.pump();
                for (var i = 0; i < 6; i++) {
                  await tester.runAsync(
                    () =>
                        Future<void>.delayed(const Duration(milliseconds: 15)),
                  );
                  await tester.pump(const Duration(milliseconds: 40));
                }
              }
              expect(tester.takeException(), isNull, reason: tag);
              _expectZeroDropdownButtons(label: tag);
            }
          }
        }

        await disposeDb();
      },
    );

    testWidgets(
      'TallyAccountSelectField, buildNullableCategorySelectOptions, and TallyDateFormField enforce unselected zero-icon rule and height parity',
      (tester) async {
        final sampleAsset = Asset(
          id: 10,
          name: '招商银行卡',
          icon: 'builtin:bank.cmb',
          type: AssetType.normal,
          subType: noRef,
          balanceMinor: BigInt.from(100000),
          initMoneyMinor: BigInt.from(100000),
          currency: 'CNY',
          sort: 0,
          status: AssetStatus.active,
          isDefault: false,
          isEffectiveAsset: 1,
          usedTimes: 0,
          createDate: 1000,
        );
        const sampleCategory = RecordCategory(
          id: 20,
          name: '餐饮',
          icon: 'food',
          type: RecordType.expense,
          sort: 0,
          parentCatId: noRef,
          platformId: noRef,
          accountBookId: 1,
          isHide: false,
        );

        int? selectedAssetId;
        int? selectedCategoryId;
        String? selectedDate;

        await tester.pumpWidget(
          ProviderScope(
            child: StatefulBuilder(
              builder: (context, setState) => MaterialApp(
                theme: _guardTheme(Brightness.light, isDesktop: false),
                home: Scaffold(
                  body: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      children: [
                        TallyAccountSelectField(
                          key: const Key('guard_account_field'),
                          label: '扣款账户',
                          assets: [sampleAsset],
                          value: selectedAssetId,
                          allowNone: false,
                          noneLabel: '请选择扣款账户',
                          onChanged: (v) => setState(() => selectedAssetId = v),
                        ),
                        const SizedBox(height: 12),
                        TallySelectField<int?>(
                          key: const Key('guard_category_field'),
                          label: '支出分类',
                          value: selectedCategoryId,
                          options: buildNullableCategorySelectOptions(const [
                            sampleCategory,
                          ], noneLabel: '不选分类'),
                          onChanged: (v) =>
                              setState(() => selectedCategoryId = v),
                        ),
                        const SizedBox(height: 12),
                        TallyDateFormField(
                          key: const Key('guard_date_field'),
                          label: '开始日期',
                          valueText: selectedDate,
                          placeholder: '请选择开始日期',
                          clearButtonKey: const Key('guard_date_clear'),
                          onTap: () =>
                              setState(() => selectedDate = '2026-06-01'),
                          onClear: selectedDate == null
                              ? null
                              : () => setState(() => selectedDate = null),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final accountField = find.byKey(const Key('guard_account_field'));
        final categoryField = find.byKey(const Key('guard_category_field'));
        final dateField = find.byKey(const Key('guard_date_field'));

        // Unselected closed fields have zero placeholder/decorative icons
        expect(find.text('请选择扣款账户'), findsOneWidget);
        expect(
          find.descendant(
            of: accountField,
            matching: find.byType(AssetIconAvatar),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: accountField,
            matching: find.byIcon(Icons.account_balance_wallet_outlined),
          ),
          findsNothing,
        );
        expect(find.text('不选分类'), findsOneWidget);
        expect(
          find.descendant(
            of: categoryField,
            matching: find.byType(CategoryIconAvatar),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: categoryField,
            matching: find.byIcon(Icons.remove_circle_outline_rounded),
          ),
          findsNothing,
        );
        expect(find.text('请选择开始日期'), findsOneWidget);
        expect(find.byKey(const Key('guard_date_clear')), findsNothing);

        // Height parity between TallySelectField and TallyDateFormField
        final selectHeight = tester.getSize(categoryField).height;
        final dateHeight = tester.getSize(dateField).height;
        expect((selectHeight - dateHeight).abs(), lessThanOrEqualTo(1.0));

        // Selecting account & category shows entity avatars
        await tester.tap(accountField);
        await tester.pumpAndSettle();
        await tester.tap(find.text('招商银行卡').last);
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: accountField,
            matching: find.byType(AssetIconAvatar),
          ),
          findsOneWidget,
        );

        await tester.tap(categoryField);
        await tester.pumpAndSettle();
        await tester.tap(find.text('餐饮').last);
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: categoryField,
            matching: find.byType(CategoryIconAvatar),
          ),
          findsOneWidget,
        );

        // Selecting and clearing date works cleanly
        await tester.tap(dateField);
        await tester.pump();
        expect(find.text('2026-06-01'), findsOneWidget);
        expect(find.byKey(const Key('guard_date_clear')), findsOneWidget);
        await tester.tap(find.byKey(const Key('guard_date_clear')));
        await tester.pump();
        expect(find.text('请选择开始日期'), findsOneWidget);
        expect(find.byKey(const Key('guard_date_clear')), findsNothing);
      },
    );

    testWidgets(
      'TallyAccountSelectField, TallyMultiSelectField, TallyEditorBottomBar, and scrollToFirstFormError enforce error rings, pinned banner, and auto-scroll',
      (tester) async {
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final sampleAsset = Asset(
          id: 10,
          name: '招商银行卡',
          icon: 'builtin:bank.cmb',
          type: AssetType.normal,
          subType: noRef,
          balanceMinor: BigInt.from(100000),
          initMoneyMinor: BigInt.from(100000),
          currency: 'CNY',
          sort: 0,
          status: AssetStatus.active,
          isDefault: false,
          isEffectiveAsset: 1,
          usedTimes: 0,
          createDate: 1000,
        );

        for (final brightness in Brightness.values) {
          for (final (vpLabel, size, isDesktop) in _viewports) {
            tester.view.physicalSize = size;
            tester.view.devicePixelRatio = 1.0;
            final tag = 'TallyEditorBottomBar $brightness $vpLabel';
            final theme = _guardTheme(brightness, isDesktop: isDesktop);
            final offscreenKey = GlobalKey();
            var showError = true;

            await tester.pumpWidget(
              ProviderScope(
                key: ValueKey('bottom-bar-guard-$brightness-$vpLabel'),
                child: DesktopAdaptiveScope(
                  isDesktop: isDesktop,
                  child: MaterialApp(
                    theme: theme,
                    home: StatefulBuilder(
                      builder: (context, setState) => Scaffold(
                        bottomNavigationBar: TallyEditorBottomBar(
                          isDesktop: isDesktop,
                          busy: false,
                          saveButtonKey: const Key('guard_bottom_save_btn'),
                          errorKey: const Key('guard_bottom_error_text'),
                          errorText: showError ? '请补充必填字段' : null,
                          onSave: () {
                            scrollToFirstFormError([offscreenKey]);
                          },
                        ),
                        body: SingleChildScrollView(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              TallyAccountSelectField(
                                key: const Key('guard_err_account'),
                                label: '宿主账户',
                                errorText: showError ? '请先选择账户' : null,
                                assets: [sampleAsset],
                                value: null,
                                allowNone: false,
                                noneLabel: '请选择账户',
                                onChanged: (_) {},
                              ),
                              const SizedBox(height: 12),
                              TallyMultiSelectField<String>(
                                key: const Key('guard_err_multi'),
                                label: '关联标签',
                                errorText: showError ? '请至少选择一项' : null,
                                options: const [
                                  TallySelectOption<String>(
                                    value: 'a',
                                    label: '#日常',
                                  ),
                                ],
                                values: const <String>{},
                                onChanged: (_) {},
                              ),
                              const SizedBox(height: 1200),
                              KeyedSubtree(
                                key: offscreenKey,
                                child: TallyDateFormField(
                                  key: const Key('guard_offscreen_date'),
                                  label: '目标日期',
                                  errorText: showError ? '请选择日期' : null,
                                  onTap: () =>
                                      setState(() => showError = false),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            expect(tester.takeException(), isNull, reason: tag);

            // Account and MultiSelect fields render 1.2dp scheme.error border ring + inline caption
            for (final (fieldKey, errMsg) in const [
              (Key('guard_err_account'), '请先选择账户'),
              (Key('guard_err_multi'), '请至少选择一项'),
            ]) {
              final fieldFinder = find.byKey(fieldKey);
              expect(
                find.descendant(of: fieldFinder, matching: find.text(errMsg)),
                findsOneWidget,
                reason: '$tag $fieldKey caption',
              );
              final materials = tester
                  .widgetList<Material>(
                    find.descendant(
                      of: fieldFinder,
                      matching: find.byType(Material),
                    ),
                  )
                  .toList();
              expect(
                materials.any((m) {
                  final shape = m.shape;
                  return shape is RoundedRectangleBorder &&
                      shape.side.color == theme.colorScheme.error &&
                      (shape.side.width - 1.2).abs() < 0.01;
                }),
                isTrue,
                reason: '$tag $fieldKey 1.2dp error ring',
              );
            }

            // Pinned error banner sits directly above full-width Save button (maxWidth <= 640)
            final errTextFinder = find.byKey(
              const Key('guard_bottom_error_text'),
            );
            final saveBtnFinder = find.byKey(
              const Key('guard_bottom_save_btn'),
            );
            expect(errTextFinder, findsOneWidget, reason: tag);
            expect(
              find.descendant(
                of: find.byType(TallyEditorBottomBar),
                matching: find.byIcon(Icons.error_outline_rounded),
              ),
              findsOneWidget,
              reason: tag,
            );
            final errRect = tester.getRect(errTextFinder);
            final saveRect = tester.getRect(saveBtnFinder);
            expect(errRect.bottom, lessThan(saveRect.top), reason: tag);
            expect(saveRect.height, greaterThanOrEqualTo(48.0), reason: tag);
            expect(saveRect.width, lessThanOrEqualTo(640.0), reason: tag);

            // Tapping Save triggers scrollToFirstFormError -> scrolls off-screen field into viewport
            final scrollable = tester.state<ScrollableState>(
              find.byType(Scrollable).first,
            );
            expect(scrollable.position.pixels, 0.0, reason: tag);
            await tester.tap(saveBtnFinder);
            await tester.pumpAndSettle();
            expect(scrollable.position.pixels, greaterThan(0.0), reason: tag);
            final offscreenRect = tester.getRect(
              find.byKey(const Key('guard_offscreen_date')),
            );
            final bottomBarTop = tester
                .getRect(find.byType(TallyEditorBottomBar))
                .top;
            expect(offscreenRect.top, greaterThanOrEqualTo(0), reason: tag);
            expect(
              offscreenRect.bottom,
              lessThanOrEqualTo(bottomBarTop),
              reason: tag,
            );
          }
        }
      },
    );

    testWidgets(
      'PeriodicEditorPage ListView single-Column body mounts below-the-fold Card 2 fields on 360x640 @ 1.35x so scrollToFirstFormError scrolls down from top',
      (tester) async {
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          tester.platformDispatcher.clearTextScaleFactorTestValue();
        });
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        tester.platformDispatcher.textScaleFactorTestValue = 1.35;

        final db = AppDatabase(NativeDatabase.memory());
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: MaterialApp(
              theme: _guardTheme(Brightness.light, isDesktop: false),
              home: const PeriodicEditorPage(),
            ),
          ),
        );
        await _settle(tester);

        // Fill valid amount in Card 1, then clear below-the-fold frequency in Card 2
        await tester.enterText(
          find.byKey(const Key('periodic_amount_input')),
          '88.00',
        );
        await tester.pump();
        final freqField = find.byKey(const Key('periodic_frequency_input'));
        await tester.enterText(freqField, '');
        await tester.pump();

        // Jump back to top (`pixels == 0.0`) so Card 2 is completely below the 640px fold
        final scrollable = tester.state<ScrollableState>(
          find.byType(Scrollable).first,
        );
        scrollable.position.jumpTo(0.0);
        await tester.pump();
        expect(scrollable.position.pixels, 0.0);

        await tester.tap(find.byKey(const Key('save_periodic_button')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('periodic_form_error')), findsOneWidget);
        expect(scrollable.position.pixels, greaterThan(0.0));

        await tester.pumpWidget(const SizedBox());
        await _settle(tester);
        await tester.runAsync(() => db.close());
      },
    );
  });
}
