import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodCall, SystemChannels;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/app/app.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/data/automation/auto_bill_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/domain/rules/smart_bill_nlp_rules.dart';
import 'package:tallyisle/features/automation/automation_providers.dart';
import 'package:tallyisle/features/backup/backup_providers.dart';
import 'package:tallyisle/features/reminder/reminder_providers.dart';
import 'package:tallyisle/features/security/app_lock_providers.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';
import 'package:tallyisle/platform/biometrics.dart';
import 'package:tallyisle/platform/notifications.dart';
import 'package:tallyisle/platform/speech_bridge.dart';

Future<void> _settle(WidgetTester tester, [int ticks = 12]) async {
  await tester.pump();
  for (var i = 0; i < ticks; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  testWidgets(
    'DesktopShell normalizes pinned /settings to /settings/diy-toolbar with tune_outlined / tune_rounded icon across sidebar and rail, and desktop + button ignores long-press voice',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final reminderScheduler = InMemoryReminderScheduler();
      final speechBridge = InMemorySpeechBridge(
        sttCapability: const SpeechSttCapability(
          supported: true,
          permissionGranted: true,
          offlineAvailable: true,
          statusLabel: '就绪',
        ),
      );
      final tempRoot = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('desk_shell_icon_'),
      ))!;

      await tester.runAsync(() async {
        final settingsSvc = AppSettingsService(db);
        await settingsSvc.saveSettings(
          commandId: 'pin-settings-1',
          settings: AppSettings.defaults.copyWith(
            sidebarPinnedRoutes: const ['/budget', '/settings'],
          ),
        );
      });

      var closed = false;
      Future<void> cleanUp() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(speechBridge.dispose);
        await tester.runAsync(reminderScheduler.dispose);
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      }

      addTearDown(cleanUp);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
            speechBridgeProvider.overrideWithValue(speechBridge),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => Directory(p.join(tempRoot.path, 'local')),
            ),
            backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
              () async => Directory(p.join(tempRoot.path, 'att')),
            ),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);

      final pinnedSettings = find.byKey(
        const Key('nav-pinned-/settings/diy-toolbar'),
      );
      expect(pinnedSettings, findsOneWidget);
      expect(find.byKey(const Key('nav-pinned-/settings')), findsNothing);
      expect(
        find.descendant(
          of: pinnedSettings,
          matching: find.byIcon(Icons.tune_outlined),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: pinnedSettings,
          matching: find.byIcon(Icons.display_settings_outlined),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: pinnedSettings,
          matching: find.byIcon(Icons.settings_outlined),
        ),
        findsNothing,
      );

      // Desktop long-press on add-record does NOT open VoiceRecordSheet
      await tester.longPress(find.byKey(const Key('add-record')));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);

      // Selecting pinned /settings/diy-toolbar switches icon to tune_rounded
      await tester.tap(pinnedSettings);
      await _settle(tester);
      expect(
        find.descendant(
          of: pinnedSettings,
          matching: find.byIcon(Icons.tune_rounded),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: pinnedSettings,
          matching: find.byIcon(Icons.settings_rounded),
        ),
        findsNothing,
      );

      // Compact rail (900x700) also renders tune_rounded when selected
      tester.view.physicalSize = const Size(900, 700);
      await _settle(tester);
      expect(
        find.descendant(
          of: find.byKey(const Key('nav-pinned-/settings/diy-toolbar')),
          matching: find.byIcon(Icons.tune_rounded),
        ),
        findsOneWidget,
      );

      await cleanUp();
    },
  );

  testWidgets(
    'Tablet touch sidebar (1180x820) and compact rail (800x1180) long-press Key("add-record") opens VoiceRecordSheet while respecting voiceLongPressQuickRecord & AppLock',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(1180, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final reminderScheduler = InMemoryReminderScheduler();
      final autoBridge = InMemoryAutoBillBridge();
      final widgetBridge = InMemoryAppWidgetBridge();
      final bio = InMemoryBiometricAuthenticator();
      final speechBridge = InMemorySpeechBridge(
        sttCapability: const SpeechSttCapability(
          supported: true,
          permissionGranted: true,
          offlineAvailable: true,
          statusLabel: '系统语音识别就绪',
        ),
      );
      final tempRoot = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('tablet_voice_shell_'),
      ))!;

      var closed = false;
      Future<void> cleanUp() async {
        if (closed) return;
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(speechBridge.dispose);
        await tester.runAsync(autoBridge.dispose);
        await tester.runAsync(widgetBridge.dispose);
        await tester.runAsync(reminderScheduler.dispose);
        await tester.runAsync(db.close);
        await tester.runAsync(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      }

      addTearDown(cleanUp);

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            reminderSchedulerProvider.overrideWithValue(reminderScheduler),
            autoBillBridgeProvider.overrideWithValue(autoBridge),
            appWidgetBridgeProvider.overrideWithValue(widgetBridge),
            biometricAuthenticatorProvider.overrideWithValue(bio),
            speechBridgeProvider.overrideWithValue(speechBridge),
            backupLocalDirectoryOverrideProvider.overrideWithValue(
              () async => Directory(p.join(tempRoot.path, 'local')),
            ),
            backupAttachmentsDirectoryOverrideProvider.overrideWithValue(
              () async => Directory(p.join(tempRoot.path, 'att')),
            ),
          ],
          child: const TallyIsleApp(),
        ),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('desktop-sidebar')), findsOneWidget);

      // 0) Default voiceLongPressQuickRecord is false (opt-in): holding add-record does NOT open VoiceRecordSheet
      final defaultHold = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('add-record'))),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);
      expect(speechBridge.isListening, isFalse);
      await defaultHold.cancel();
      await _settle(tester);

      final autoSvc = AutoBillService(db, bridge: autoBridge);
      // ignore: unawaited_futures
      autoSvc.saveSettings(
        commandId: 'enable-tablet-lp-1',
        settings: const AutoBillSettings(voiceLongPressQuickRecord: true),
      );
      await _settle(tester);

      // 1) Landscape tablet expanded sidebar (1180x820): continuous WeChat-style press-and-hold starts recording immediately in the concentric in-place overlay without onLongPressCancel interruption!
      final addBtnCenter = tester.getCenter(
        find.byKey(const Key('add-record')),
      );
      final holdSidebar = await tester.startGesture(addBtnCenter);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester);
      expect(
        find.byKey(const Key('voice_hold_inline_overlay')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
      expect(speechBridge.isListening, isTrue);
      // Concentric orb renders centered on the pressed '+' button (0px offset)
      final orbCenter = tester.getCenter(
        find.byKey(const Key('voice_record_hold_button')),
      );
      expect((orbCenter.dx - addBtnCenter.dx).abs(), lessThanOrEqualTo(1.0));
      expect((orbCenter.dy - addBtnCenter.dy).abs(), lessThanOrEqualTo(1.0));

      // Slide upward > 36dp while held -> switches to cancel state, and releasing cancels & closes dialog
      await holdSidebar.moveBy(const Offset(0, -60));
      await tester.pump();
      expect(find.text('松开手指取消本次语音'), findsOneWidget);
      await holdSidebar.up();
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);

      // 2) Portrait tablet compact rail (800x1180): continuous hold -> speak -> release stops & parses automatically
      tester.view.physicalSize = const Size(800, 1180);
      await _settle(tester);
      expect(find.byKey(const Key('desktop-nav-rail')), findsOneWidget);
      speechBridge.autoFinalTranscriptOnStop = '午饭吃面花了15块';
      final holdRail = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('add-record'))),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
      expect(speechBridge.isListening, isTrue);
      await holdRail.up();
      await _settle(tester);
      expect(speechBridge.isListening, isFalse);
      expect(find.byKey(const Key('voice_confirm_card')), findsOneWidget);
      // Promoted centered dialog renders CloseButton on the top-right
      final promotedSheetCenter = tester.getCenter(
        find.byKey(const Key('voice_record_sheet')),
      );
      final promotedCloseCenter = tester.getCenter(
        find.descendant(
          of: find.byKey(const Key('voice_record_sheet')),
          matching: find.byType(CloseButton),
        ),
      );
      expect(promotedCloseCenter.dx, greaterThan(promotedSheetCenter.dx));
      Navigator.of(
        tester.element(find.byKey(const Key('voice_record_sheet'))),
      ).pop();
      await _settle(tester);

      // 2b) VoiceLongPressMode.openSheetFirst on both compact rail (800x1180) and expanded sidebar (1180x820):
      //     triggers mediumImpact haptic feedback and opens standby VoiceRecordSheet without auto-opening mic
      final haptics = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (
            MethodCall call,
          ) async {
            if (call.method == 'HapticFeedback.vibrate') {
              haptics.add('${call.arguments}');
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      // ignore: unawaited_futures
      autoSvc.saveSettings(
        commandId: 'tablet-lp-open-sheet-first',
        settings: const AutoBillSettings(
          voiceLongPressQuickRecord: true,
          voiceLongPressMode: VoiceLongPressMode.openSheetFirst,
        ),
      );
      await _settle(tester);

      for (final size in const [Size(800, 1180), Size(1180, 820)]) {
        tester.view.physicalSize = size;
        await _settle(tester);
        haptics.clear();

        // Short tap opens regular record editor modal
        await tester.tap(find.byKey(const Key('add-record')));
        await _settle(tester);
        expect(find.byKey(const Key('editor-quick-save-btn')), findsOneWidget);
        expect(find.byKey(const Key('voice_record_sheet')), findsNothing);
        Navigator.of(
          tester.element(find.byKey(const Key('editor-quick-save-btn'))),
        ).pop();
        await _settle(tester);

        // Long-press opens standby VoiceRecordSheet without starting mic
        final standbyGesture = await tester.startGesture(
          tester.getCenter(find.byKey(const Key('add-record'))),
        );
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
        await _settle(tester);
        expect(haptics, contains('HapticFeedbackType.mediumImpact'));
        expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
        expect(speechBridge.isListening, isFalse);
        await standbyGesture.up();
        await _settle(tester);
        expect(find.byKey(const Key('voice_record_sheet')), findsOneWidget);
        expect(speechBridge.isListening, isFalse);
        expect(find.text('按住说话，或轻点开始录音'), findsOneWidget);

        // Tap mic button inside panel starts listening
        await tester.tap(find.byKey(const Key('voice_record_hold_button')));
        await _settle(tester);
        expect(speechBridge.isListening, isTrue);
        await tester.tap(find.byKey(const Key('voice_record_cancel_button')));
        await _settle(tester);
        expect(speechBridge.isListening, isFalse);

        Navigator.of(
          tester.element(find.byKey(const Key('voice_record_sheet'))),
        ).pop();
        await _settle(tester);
      }

      // 3) Disabling voiceLongPressQuickRecord suppresses long-press voice while keeping normal tap
      // ignore: unawaited_futures
      autoSvc.saveSettings(
        commandId: 'disable-tablet-lp-1',
        settings: const AutoBillSettings(voiceLongPressQuickRecord: false),
      );
      await _settle(tester);
      await tester.longPress(find.byKey(const Key('add-record')));
      await _settle(tester);
      expect(find.byKey(const Key('voice_record_sheet')), findsNothing);

      await cleanUp();
    },
  );
}
