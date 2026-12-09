import 'dart:async' show Completer;

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/core/app_version.dart' show appVersionName;
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart';
import 'package:tallyisle/data/settings/app_lock_service.dart';
import 'package:tallyisle/data/settings/app_settings_service.dart';
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/app_lock_rules.dart';
import 'package:tallyisle/domain/rules/app_settings_rules.dart';
import 'package:tallyisle/features/common/common.dart';
import 'package:tallyisle/features/receipt/diy_toolbar_settings_page.dart';
import 'package:tallyisle/features/security/app_lock_gate.dart';
import 'package:tallyisle/features/security/app_lock_providers.dart';
import 'package:tallyisle/features/security/app_lock_settings_page.dart';
import 'package:tallyisle/features/settings/about_help_page.dart';
import 'package:tallyisle/features/settings/appearance_settings_sheet.dart';
import 'package:tallyisle/features/settings/data_health_page.dart';
import 'package:tallyisle/features/settings/settings_page.dart';
import 'package:tallyisle/platform/biometrics.dart';
import 'package:tallyisle/platform/files.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  (AppDatabase, Future<void> Function()) openTestDb(
    WidgetTester tester, {
    int Function()? nowMs,
  }) {
    final db = AppDatabase(NativeDatabase.memory(), nowMs: nowMs);
    var closed = false;
    Future<void> closeCleanly() async {
      if (closed) return;
      closed = true;
      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    }

    addTearDown(() async {
      if (!closed) {
        closed = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(db.close);
      }
    });
    return (db, closeCleanly);
  }

  Future<void> tapPinDigits(WidgetTester tester, String digits) async {
    for (final ch in digits.split('')) {
      await tester.tap(find.byKey(Key('app_lock_key_$ch')));
      await settle(tester);
    }
  }

  testWidgets(
    'AppLockGate hides ledger UI on cold start, enforces 5-failure 30s cooldown, unlocks via PIN & biometrics, and re-locks after background timeout (F-024)',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      var nowMs = 1730000000000;
      final (db, closeCleanly) = openTestDb(tester, nowMs: () => nowMs);
      final bio = InMemoryBiometricAuthenticator();

      await tester.runAsync(() async {
        final svc = AppLockService(db, authenticator: bio);
        await svc.enableAppLock(
          commandId: 'gate-seed-1',
          pin: '2580',
          biometricEnabled: true,
          timeoutSeconds: 30,
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            biometricAuthenticatorProvider.overrideWithValue(bio),
            appLockClockProvider.overrideWithValue(() => nowMs),
          ],
          child: const MaterialApp(
            home: AppLockGate(
              child: Scaffold(body: Center(child: Text('敏感净资产 ¥88,888.00'))),
            ),
          ),
        ),
      );
      await settle(tester);

      // Cold start: overlay shown, sensitive ledger text hidden by Visibility(visible: false)
      expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);
      expect(find.text('敏感净资产 ¥88,888.00'), findsNothing);

      // Enter 5 wrong PINs -> triggers 30s cooldown
      for (var i = 0; i < 5; i++) {
        await tapPinDigits(tester, '0000');
      }
      expect(find.byKey(const Key('app_lock_message')), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const Key('app_lock_message'))).data,
        contains('30'),
      );

      // Advance clock past 30s cooldown -> right PIN unlocks and reveals ledger
      nowMs += 31000;
      await tapPinDigits(tester, '2580');
      expect(find.byKey(const Key('app_lock_overlay')), findsNothing);
      expect(find.text('敏感净资产 ¥88,888.00'), findsOneWidget);

      // Simulate backgrounding for 10s (< 30s timeout) -> stays unlocked
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      nowMs += 10000;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsNothing);

      // Simulate backgrounding for 35s (>= 30s timeout) -> re-locks and hides ledger
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      nowMs += 35000;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);
      expect(find.text('敏感净资产 ¥88,888.00'), findsNothing);

      // Unlock via biometric button
      await tester.tap(find.byKey(const Key('app_lock_biometric_button')));
      await settle(tester);
      expect(bio.authenticateCount, 1);
      expect(find.byKey(const Key('app_lock_overlay')), findsNothing);
      expect(find.text('敏感净资产 ¥88,888.00'), findsOneWidget);

      await closeCleanly();
    },
  );

  testWidgets(
    'AppLockGate fails closed on cold-start and mid-session appLockConfigProvider AsyncError / corrupt app_lock_config, hiding ledger UI and recovering on repair',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final (db, closeCleanly) = openTestDb(tester);

      // 1. Seed corrupt `app_lock_config` BEFORE cold start -> fail-closed shield!
      await tester.runAsync(() async {
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: appLockPreferenceKey,
                value: '{corrupt-lock-json',
              ),
            );
      });

      late WidgetRef capturedRef;
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(
            home: AppLockGate(
              child: Consumer(
                builder: (context, ref, _) {
                  capturedRef = ref;
                  return const Scaffold(
                    body: Center(child: Text('绝密账本余额 ¥999,999.00')),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await settle(tester);

      expect(find.byKey(const Key('app_lock_error_shield')), findsOneWidget);
      expect(find.text('绝密账本余额 ¥999,999.00'), findsNothing);

      // Recovery help dialog opens cleanly inside AppLockGate's local Navigator
      await tester.tap(find.byKey(const Key('app_lock_error_help_button')));
      await settle(tester);
      expect(find.text('忘记安全锁密码？'), findsOneWidget);
      await tester.tap(find.text('知道了'));
      await settle(tester);

      // 2. Repair/delete corrupt `app_lock_config` -> reveals ledger (`initializedColdStart == true`)
      await tester.runAsync(() async {
        await (db.delete(
          db.preferences,
        )..where((t) => t.key.equals(appLockPreferenceKey))).go();
      });
      await settle(tester);

      expect(find.byKey(const Key('app_lock_error_shield')), findsNothing);
      expect(find.text('绝密账本余额 ¥999,999.00'), findsOneWidget);
      expect(
        capturedRef
            .read(appLockSessionProvider.notifier)
            .evaluateEffectiveLocked(),
        isFalse,
      );

      // 3. Corrupt `app_lock_config` mid-session AFTER `initializedColdStart == true` ->
      //    must immediately re-shield ledger and fail closed!
      await tester.runAsync(() async {
        await db
            .into(db.preferences)
            .insertOnConflictUpdate(
              PreferencesCompanion.insert(
                key: appLockPreferenceKey,
                value: '{"enabled":true,"pin":"1234"}',
              ),
            );
      });
      await settle(tester);

      expect(find.byKey(const Key('app_lock_error_shield')), findsOneWidget);
      expect(find.text('绝密账本余额 ¥999,999.00'), findsNothing);
      expect(capturedRef.read(appLockSessionProvider).isLocked, isTrue);
      expect(
        capturedRef
            .read(appLockSessionProvider.notifier)
            .evaluateEffectiveLocked(),
        isTrue,
      );

      // 4. Configure valid PIN, lock session, then invalidate `appLockConfigProvider`
      //    mid-session (`AsyncLoading` with `hasValue == false` while `initializedColdStart == true`) ->
      //    must NEVER flash open or reveal ledger on the reload frame!
      await tester.runAsync(() async {
        final svc = AppLockService(db);
        await svc.enableAppLock(commandId: 'enable-reload-test', pin: '2468');
      });
      await settle(tester);
      capturedRef.read(appLockSessionProvider.notifier).lockNow();
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);
      expect(find.text('绝密账本余额 ¥999,999.00'), findsNothing);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(AppLockGate)),
      );
      container.invalidate(appLockConfigProvider);
      await tester.pump();
      // Immediately on the post-invalidation frame (`!configAsync.hasValue`),
      // ledger MUST stay hidden and synchronous evaluateEffectiveLocked() MUST stay true!
      expect(find.text('绝密账本余额 ¥999,999.00'), findsNothing);
      expect(
        capturedRef
            .read(appLockSessionProvider.notifier)
            .evaluateEffectiveLocked(),
        isTrue,
      );
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);
      expect(find.text('绝密账本余额 ¥999,999.00'), findsNothing);

      await closeCleanly();
    },
  );

  testWidgets(
    'AppLockSettingsPage enables/disables 6-digit PIN and cleanly disables biometric toggle on unsupported platforms (ADR-008)',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final (db, closeCleanly) = openTestDb(tester);
      const unsupportedBio = UnsupportedBiometricAuthenticator();

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            biometricAuthenticatorProvider.overrideWithValue(unsupportedBio),
          ],
          child: const MaterialApp(home: AppLockSettingsPage()),
        ),
      );
      await settle(tester);

      // Enable 6-digit PIN
      await tester.tap(find.byKey(const Key('app_lock_enable_switch')));
      await settle(tester);
      await tester.tap(find.text('6 位密码'));
      await settle(tester);
      await tester.enterText(find.byKey(const Key('new_pin_input')), '147258');
      await tester.enterText(
        find.byKey(const Key('confirm_pin_input')),
        '147258',
      );
      await tester.tap(find.byKey(const Key('confirm_set_pin_button')));
      await settle(tester);

      expect(
        tester
            .widget<Switch>(find.byKey(const Key('app_lock_enable_switch')))
            .value,
        isTrue,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('app_lock_change_pin_tile')),
          matching: find.text('6 位'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('加盐哈希'), findsNothing);
      expect(find.textContaining('PBKDF2'), findsNothing);
      expect(
        find.text('密码仅加密保存在本机；连续输错 5 次将冷却 30 秒。请定期导出 .tally 备份。'),
        findsNothing,
      );

      // No leading decorative icons and '立即锁定' action row has no chevron.
      expect(find.byIcon(Icons.lock), findsNothing);
      expect(find.byIcon(Icons.lock_open), findsNothing);
      expect(find.byIcon(Icons.fingerprint), findsNothing);
      expect(find.byIcon(Icons.password_outlined), findsNothing);
      expect(find.byIcon(Icons.phonelink_lock_outlined), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const Key('app_lock_lock_now_button')),
          matching: find.byIcon(Icons.chevron_right_rounded),
        ),
        findsNothing,
      );

      // Biometric switch is disabled because platform reports unsupportedPlatform
      final bioSwitch = tester.widget<Switch>(
        find.byKey(const Key('app_lock_biometric_switch')),
      );
      expect(bioSwitch.onChanged, isNull);

      // Open timeout adaptive sheet/dialog via showTallyOptionSheetOrDialog, select 60s timeout.
      await tester.tap(find.byKey(const Key('app_lock_timeout_row')));
      await settle(tester);
      expect(find.byKey(kTallyInlineBackButtonKey), findsNothing);
      expect(find.byKey(const Key('app_lock_timeout_60')), findsOneWidget);
      await tester.tap(find.byKey(const Key('app_lock_timeout_60')));
      await settle(tester);
      expect(
        find.descendant(
          of: find.byKey(const Key('app_lock_timeout_row')),
          matching: find.text(lockTimeoutLabel(60)),
        ),
        findsOneWidget,
      );

      // Disable App Lock with current PIN verification
      await tester.tap(find.byKey(const Key('app_lock_enable_switch')));
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('verify_current_pin_input')),
        '147258',
      );
      await tester.tap(find.byKey(const Key('confirm_verify_pin_button')));
      await settle(tester);

      expect(
        tester
            .widget<Switch>(find.byKey(const Key('app_lock_enable_switch')))
            .value,
        isFalse,
      );
      expect(find.byKey(const Key('app_lock_change_pin_tile')), findsNothing);

      await closeCleanly();
    },
  );

  testWidgets(
    'DiyToolbarSettingsPage ("记账偏好") & backward-compatible SettingsPage persist default type, quick launch, balance-change display, budget hint, and selectively reset only recording prefs',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final (db, closeCleanly) = openTestDb(tester);
      final settingsService = AppSettingsService(db);
      await tester.runAsync(
        () => settingsService.saveSettings(
          commandId: 'seed-theme-and-banners',
          settings: AppSettings.defaults.copyWith(
            themeMode: AppThemeModePreference.dark,
            themeSeedHex: '2E7D32',
            showBadgeDots: false,
            showHomeAssetSummaryBanner: false,
            showHomeBudgetCard: false,
            showRecordBudgetHint: false,
            recordBudgetHintMode: RecordBudgetHintMode.yearly,
          ),
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: SettingsPage()),
        ),
      );
      await settle(tester);

      // Legacy SettingsPage delegates directly to DiyToolbarSettingsPage ("记账偏好").
      expect(find.byType(DiyToolbarSettingsPage), findsOneWidget);
      expect(find.text('记账偏好'), findsOneWidget);
      expect(find.text('系统与首页设置'), findsNothing);
      expect(find.text('默认与显示'), findsOneWidget);
      expect(find.text('记账辅助'), findsOneWidget);
      expect(find.text('工具栏项目'), findsOneWidget);

      // Toggle quick-launch ON & balance-change display ON
      final quickLaunchSwitchFinder = find.byKey(
        const Key('setting_launch_quick_record_switch'),
      );
      final balanceSwitchFinder = find.byKey(
        const Key('setting_show_balance_change_switch'),
      );
      expect(find.text('启动时直接打开记账页'), findsOneWidget);
      expect(find.text('冷启动直达记一笔，返回后回到明细'), findsOneWidget);
      expect(find.text('明细显示余额调整记录'), findsOneWidget);
      expect(tester.widget<Switch>(quickLaunchSwitchFinder).value, isFalse);
      expect(tester.widget<Switch>(balanceSwitchFinder).value, isFalse);

      await tester.tap(quickLaunchSwitchFinder);
      await settle(tester);
      await tester.tap(balanceSwitchFinder);
      await settle(tester);
      expect(tester.widget<Switch>(quickLaunchSwitchFinder).value, isTrue);
      expect(tester.widget<Switch>(balanceSwitchFinder).value, isTrue);

      // Default record type opens showTallyOptionSheetOrDialog -> select 收入
      await tester.tap(
        find.byKey(const Key('setting_default_record_type_segmented')),
      );
      await settle(tester);
      expect(find.byKey(kTallyInlineBackButtonKey), findsNothing);
      await tester.tap(find.byKey(const Key('default_record_type_income')));
      await settle(tester);
      expect(
        find.descendant(
          of: find.byKey(const Key('setting_default_record_type_segmented')),
          matching: find.text('收入'),
        ),
        findsOneWidget,
      );

      final persisted = await tester.runAsync(settingsService.getSettings);
      expect(persisted!.launchToQuickRecord, isTrue);
      expect(persisted.showBalanceChangeRecordOnHome, isTrue);
      expect(persisted.defaultRecordType, RecordType.income);

      // Top-right 恢复默认 resets recording prefs + budget hint while leaving theme, badge dots, and home banners untouched!
      await tester.tap(find.byKey(const Key('diy-toolbar-reset-btn')));
      await settle(tester);

      final afterReset = await tester.runAsync(settingsService.getSettings);
      expect(afterReset!.defaultRecordType, RecordType.expense);
      expect(afterReset.launchToQuickRecord, isFalse);
      expect(afterReset.showBalanceChangeRecordOnHome, isFalse);
      expect(afterReset.showRecordBudgetHint, isTrue);
      expect(afterReset.recordBudgetHintMode, RecordBudgetHintMode.auto);
      // Preserved unrelated settings:
      expect(afterReset.themeMode, AppThemeModePreference.dark);
      expect(afterReset.themeSeedHex, '2E7D32');
      expect(afterReset.showBadgeDots, isFalse);
      expect(afterReset.showHomeAssetSummaryBanner, isFalse);
      expect(afterReset.showHomeBudgetCard, isFalse);

      // Verify DiyToolbarSettingsPage renders zero overflow at 360x640 @ 1.2x text scale
      await tester.binding.setSurfaceSize(const Size(360, 640));
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(1.2)),
              child: child!,
            ),
            home: const DiyToolbarSettingsPage(),
          ),
        ),
      );
      await settle(tester);
      expect(tester.takeException(), isNull);

      await closeCleanly();
    },
  );

  testWidgets(
    'AboutHelpPage opens feedback mailto link, supports one-tap email copy, and falls back to clipboard when mail app launch fails',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      String clipboardText = '';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<Object?, Object?>;
              clipboardText = (args['text'] as String?) ?? '';
            } else if (call.method == 'Clipboard.getData') {
              return <String, Object?>{'text': clipboardText};
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final openedUrls = <String>[];
      var failMail = false;
      final fileAccess = FileAccess(
        onOpenExternalUrl: (url) async {
          if (failMail) {
            throw const Failure(FailureCode.unsupportedCapability, '无法调起邮件应用');
          }
          openedUrls.add(url);
        },
      );

      await tester.pumpWidget(
        MaterialApp(home: AboutHelpPage(fileAccess: fileAccess)),
      );
      await settle(tester);

      expect(find.text('本地优先、精确到分的个人记账与资产管理工具'), findsOneWidget);
      expect(
        find.text(
          '基于 Flutter 构建 · 支持 Android / iOS / HarmonyOS / Windows / Linux / macOS 全平台',
        ),
        findsOneWidget,
      );
      expect(find.text('反馈与许可'), findsOneWidget);
      expect(find.byKey(const Key('about_github_repo_tile')), findsNothing);
      expect(find.text('开源代码仓库'), findsNothing);
      expect(find.textContaining('https://github.com/tallyisle'), findsNothing);
      expect(find.text('问题反馈与建议'), findsOneWidget);
      expect(find.text(tallyIsleFeedbackEmail), findsOneWidget);
      expect(find.byKey(const Key('about_licenses_tile')), findsOneWidget);
      expect(find.text('第三方开源组件与图标许可'), findsOneWidget);
      expect(find.text('隐私与数据承诺'), findsOneWidget);
      expect(find.text('本地核心功能完整开放 · 无广告干扰'), findsOneWidget);
      expect(find.textContaining('一羽记账'), findsNothing);
      expect(find.textContaining('账屿'), findsNothing);
      expect(find.textContaining('PBKDF2'), findsNothing);
      expect(find.textContaining('首页'), findsNothing);

      // 1. Tap feedback email tile -> launches external mailto URI
      await tester.tap(find.byKey(const Key('about_feedback_email_tile')));
      await settle(tester);
      expect(openedUrls, const <String>[tallyIsleFeedbackMailto]);
      expect(clipboardText, isEmpty);

      // 2. Tap copy button -> copies support@tallyisle.com + shows SnackBar without launching mail app
      await tester.tap(
        find.byKey(const Key('about_copy_feedback_email_button')),
      );
      await settle(tester);
      expect(clipboardText, tallyIsleFeedbackEmail);
      expect(find.text('已复制反馈邮箱'), findsOneWidget);
      expect(openedUrls, hasLength(1));

      // 3. Mail app launch throws -> automatically copies email to Clipboard + fallback SnackBar
      failMail = true;
      clipboardText = '';
      await tester.tap(find.byKey(const Key('about_feedback_email_tile')));
      await settle(tester);
      expect(clipboardText, tallyIsleFeedbackEmail);
      expect(
        find.text('未检测到邮件应用，已复制反馈邮箱：$tallyIsleFeedbackEmail'),
        findsOneWidget,
      );

      // 4. Tap licenses tile -> opens LicensePage displaying pure semantic version without Build number and bundled brand logo
      await tester.tap(find.byKey(const Key('about_licenses_tile')));
      await settle(tester);
      expect(find.byType(LicensePage), findsOneWidget);
      expect(find.text(appVersionName), findsOneWidget);
      expect(find.textContaining('Build '), findsNothing);
      final licenseLogos = find.descendant(
        of: find.byType(LicensePage),
        matching: find.byType(Image),
      );
      expect(licenseLogos, findsOneWidget);
      final licenseLogoWidget = tester.widget<Image>(licenseLogos);
      expect(
        licenseLogoWidget.image,
        const AssetImage(kTallyIsleBundledLogoAsset),
      );
      expect(tester.takeException(), isNull);

      // 5. Verify zero RenderFlex overflow across 360x640, 390x844, 960x800 in Light & Dark @ 1.2x text scale
      for (final viewport in const <Size>[
        Size(360, 640),
        Size(390, 844),
        Size(960, 800),
      ]) {
        for (final brightness in const <Brightness>[
          Brightness.light,
          Brightness.dark,
        ]) {
          await tester.binding.setSurfaceSize(viewport);
          await tester.pumpWidget(
            MaterialApp(
              key: ValueKey<String>('$viewport-$brightness'),
              theme: ThemeData(
                colorScheme: ColorScheme.fromSeed(
                  seedColor: const Color(0xFF006972),
                  brightness: brightness,
                ),
                useMaterial3: true,
              ),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(1.2)),
                child: child!,
              ),
              home: const AboutHelpPage(),
            ),
          );
          await settle(tester);
          expect(tester.takeException(), isNull);
          expect(find.text(tallyIsleFeedbackEmail), findsOneWidget);
          expect(find.text('问题反馈与建议'), findsOneWidget);

          final scrollable = tester.state<ScrollableState>(
            find.byType(Scrollable).first,
          );
          scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
          await tester.pump(const Duration(milliseconds: 50));
          expect(tester.takeException(), isNull);
        }
      }

      // 6. On desktop platform, AboutHelpPage renders the 桌面键盘快捷键 card!
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.linux, useMaterial3: true),
          home: const AboutHelpPage(),
        ),
      );
      await settle(tester);
      expect(find.byKey(const Key('desktop_shortcuts_card')), findsOneWidget);
      expect(find.text('切换账期（明细 / 日历 / 预算 / 统计）'), findsOneWidget);
      expect(find.text('回到当期（明细 / 日历 / 预算 / 统计）'), findsOneWidget);
    },
  );

  testWidgets(
    'DataHealthPage repairs drifted non-credit balance & orphan tags while preserving credit card balance',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final nowMs = DateTime(2026, 11, 10, 12).millisecondsSinceEpoch;
      final (db, closeCleanly) = openTestDb(tester, nowMs: () => nowMs);

      late int cashId;
      late int creditId;
      await tester.runAsync(() async {
        cashId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '日常钱包',
                type: AssetType.normal,
                balanceMinor: BigInt.from(77777), // drifted! expected 6000
                initMoneyMinor: BigInt.from(10000),
                createDate: nowMs,
                currency: const Value('CNY'),
              ),
            );
        creditId = await db
            .into(db.assets)
            .insert(
              AssetsCompanion.insert(
                name: '工行信用卡',
                type: AssetType.credit,
                balanceMinor: BigInt.from(-25000),
                initMoneyMinor: BigInt.from(2000000),
                creditInfo: const Value('{"bill_day":15,"repayment_day":5}'),
                createDate: nowMs,
                currency: const Value('CNY'),
              ),
            );
        await db
            .into(db.records)
            .insert(
              RecordsCompanion.insert(
                recordId: 'w-exp-1',
                type: RecordType.expense,
                moneyMinor: BigInt.from(4000),
                recordTime: nowMs,
                recordCatId: const Value(1),
                assetId: Value(cashId),
                accountBookId: defaultBookId,
              ),
            );
        await db
            .into(db.tagRecords)
            .insert(
              TagRecordsCompanion.insert(
                tagId: 'missing-tag',
                recordId: 'w-exp-1',
              ),
            );
      });

      // 1. Verify DataHealthPage detects & repairs
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: const MaterialApp(home: DataHealthPage()),
        ),
      );
      await settle(tester);

      expect(
        find.byKey(const Key('data_health_repair_button')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('data_health_repair_button')));
      await settle(tester);
      await tester.tap(
        find.byKey(const Key('data_health_confirm_repair_button')),
      );
      await settle(tester);

      expect(find.text('账本数据健康'), findsOneWidget);

      final assetsAfter = await tester.runAsync(
        () => db.select(db.assets).get(),
      );
      final cashRow = assetsAfter!.firstWhere((a) => a.id == cashId);
      final creditRow = assetsAfter.firstWhere((a) => a.id == creditId);
      expect(cashRow.balanceMinor, BigInt.from(6000));
      expect(creditRow.balanceMinor, BigInt.from(-25000));
      expect(creditRow.initMoneyMinor, BigInt.from(2000000));

      await closeCleanly();
    },
  );

  testWidgets(
    'AppearanceSettingsSheet persists theme mode, 4x2 transparent swatch grid with selected outer ring in Light & Dark, live 38dp custom hex preview, badge dots switch, and modal Esc sub-page pop',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final (db, closeCleanly) = openTestDb(tester);
      final settingsService = AppSettingsService(db);

      bool hasSelectionRing(Finder swatchFinder, Color expectedColor) {
        final containers = tester.widgetList<Container>(
          find.descendant(of: swatchFinder, matching: find.byType(Container)),
        );
        return containers.any((c) {
          final dec = c.decoration;
          if (dec is! BoxDecoration || dec.shape != BoxShape.circle) {
            return false;
          }
          final border = dec.border;
          if (border is! Border) return false;
          return border.top.width == 2 && border.top.color == expectedColor;
        });
      }

      for (final brightness in const <Brightness>[
        Brightness.light,
        Brightness.dark,
      ]) {
        await tester.pumpWidget(
          ProviderScope(
            key: ValueKey<Brightness>(brightness),
            retry: (_, _) => null,
            overrides: [databaseProvider.overrideWith((ref) async => db)],
            child: MaterialApp(
              theme: ThemeData(
                colorScheme: ColorScheme.fromSeed(
                  seedColor: const Color(0xFF138EAA),
                  brightness: brightness,
                ),
                useMaterial3: true,
              ),
              home: const Scaffold(body: AppearanceSettingsSheet()),
            ),
          ),
        );
        await settle(tester);

        expect(find.text('外观与主题'), findsOneWidget);
        expect(find.text('外观'), findsOneWidget);
        expect(find.text('界面显示'), findsOneWidget);
        expect(
          find.byKey(const Key('setting_show_badge_dots_switch')),
          findsOneWidget,
        );
        expect(find.text('导航栏与待处理项展示数字或红点提示'), findsNothing);

        // Push into inline 主题配色 sub-page: all 8 theme swatches are transparent (no nested gray box fill).
        await tester.tap(find.byKey(const Key('setting_theme_color_row')));
        await settle(tester);
        expect(find.byKey(kTallyInlineBackButtonKey), findsOneWidget);
        expect(find.byKey(const Key('theme_swatch_grid')), findsOneWidget);
        expect(find.byIcon(Icons.palette_outlined), findsOneWidget);
        for (final preset in themeSeedPresets) {
          final swatch = find.byKey(Key('theme_preset_${preset.hex}'));
          final material = tester.widget<Material>(
            find.descendant(of: swatch, matching: find.byType(Material)).first,
          );
          expect(material.color, Colors.transparent);
        }
        final customSwatch = find.byKey(const Key('theme_custom_hex_chip'));
        final customMaterial = tester.widget<Material>(
          find
              .descendant(of: customSwatch, matching: find.byType(Material))
              .first,
        );
        expect(customMaterial.color, Colors.transparent);
        expect(tester.takeException(), isNull);
      }

      // Verify exclusive same-color outer ring moves across preset & inline custom selection.
      final defaultSwatch = find.byKey(const Key('theme_preset_138EAA'));
      final forestSwatch = find.byKey(const Key('theme_preset_2E7D32'));
      final customSwatch = find.byKey(const Key('theme_custom_hex_chip'));

      expect(hasSelectionRing(defaultSwatch, const Color(0xFF138EAA)), isTrue);
      expect(hasSelectionRing(forestSwatch, const Color(0xFF2E7D32)), isFalse);

      await tester.tap(forestSwatch);
      await settle(tester);

      expect(hasSelectionRing(defaultSwatch, const Color(0xFF138EAA)), isFalse);
      expect(hasSelectionRing(forestSwatch, const Color(0xFF2E7D32)), isTrue);
      final afterPreset = await tester.runAsync(settingsService.getSettings);
      expect(afterPreset!.themeSeedHex, '2E7D32');

      // Apply custom color #8E24AA inline -> 38dp preview updates & custom swatch gets #8E24AA outer ring.
      await tester.tap(customSwatch);
      await settle(tester);
      expect(find.byType(Dialog), findsNothing);
      await tester.enterText(
        find.byKey(const Key('theme_custom_hex_input')),
        '#8E24AA',
      );
      await tester.pump();
      final previewDecoration =
          tester
                  .widget<Container>(
                    find.byKey(const Key('theme_custom_hex_preview')),
                  )
                  .decoration!
              as BoxDecoration;
      expect(previewDecoration.color, const Color(0xFF8E24AA));
      await tester.tap(
        find.byKey(const Key('theme_custom_hex_confirm_button')),
      );
      await settle(tester);

      expect(hasSelectionRing(forestSwatch, const Color(0xFF2E7D32)), isFalse);
      expect(hasSelectionRing(customSwatch, const Color(0xFF8E24AA)), isTrue);
      final afterCustom = await tester.runAsync(settingsService.getSettings);
      expect(afterCustom!.themeSeedHex, '8E24AA');

      // Pop back to root, switch themeMode to dark & toggle showBadgeDots OFF.
      await tester.tap(find.byKey(kTallyInlineBackButtonKey));
      await settle(tester);
      expect(
        find.descendant(
          of: find.byKey(const Key('setting_theme_color_row')),
          matching: find.text('自定义 #8E24AA'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('setting_theme_mode_segmented')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('theme_mode_option_dark')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('setting_show_badge_dots_switch')));
      await settle(tester);
      final afterModeAndBadge = await tester.runAsync(
        settingsService.getSettings,
      );
      expect(afterModeAndBadge!.themeMode, AppThemeModePreference.dark);
      expect(afterModeAndBadge.showBadgeDots, isFalse);

      // Verify showAppearanceSettingsSheet on desktop centered modal: 1st Esc pops inline sub-page, 2nd Esc closes dialog.
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('appearance-modal-esc-scope'),
          retry: (_, _) => null,
          overrides: [databaseProvider.overrideWith((ref) async => db)],
          child: MaterialApp(
            theme: ThemeData(
              platform: TargetPlatform.linux,
              useMaterial3: true,
            ),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: TextButton(
                    key: const Key('open_appearance_sheet_btn'),
                    onPressed: () => showAppearanceSettingsSheet(ctx),
                    child: const Text('打开外观与主题'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('open_appearance_sheet_btn')));
      await settle(tester);
      expect(
        find.byKey(const Key('appearance_settings_sheet')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('setting_theme_color_row')));
      await settle(tester);
      expect(find.byKey(kTallyInlineBackButtonKey), findsOneWidget);

      // 1st Esc pops inline sub-page, keeping AppearanceSettingsSheet open.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byKey(kTallyInlineBackButtonKey), findsNothing);
      expect(
        find.byKey(const Key('appearance_settings_sheet')),
        findsOneWidget,
      );

      // 2nd Esc closes the centered dialog itself.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byKey(const Key('appearance_settings_sheet')), findsNothing);

      await closeCleanly();
    },
  );

  testWidgets(
    'iOS & macOS biometric unlock reuse single-row switch and lock-screen button (with macOS Touch ID hardware gating, post-cancel keyboard focus recovery, and Windows/Linux hiding)',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final (db, closeCleanly) = openTestDb(tester);
      final bio = InMemoryBiometricAuthenticator();
      final lockSvc = AppLockService(db, authenticator: bio);
      await tester.runAsync(
        () => lockSvc.enableAppLock(commandId: 'apple-bio-seed', pin: '2580'),
      );

      Widget buildApp({
        required TargetPlatform platform,
        required Widget home,
      }) => ProviderScope(
        key: ValueKey<String>('$platform-${home.runtimeType}-${bio.hashCode}'),
        retry: (_, _) => null,
        overrides: [
          databaseProvider.overrideWith((ref) async => db),
          biometricAuthenticatorProvider.overrideWithValue(bio),
        ],
        child: MaterialApp(
          theme: ThemeData(platform: platform, useMaterial3: true),
          home: home,
        ),
      );

      // 1. iOS: single-row biometric switch is visible; toggling ON runs live biometric check.
      await tester.pumpWidget(
        buildApp(
          platform: TargetPlatform.iOS,
          home: const AppLockSettingsPage(),
        ),
      );
      await settle(tester);
      final iosSwitchFinder = find.byKey(
        const Key('app_lock_biometric_switch'),
      );
      expect(iosSwitchFinder, findsOneWidget);
      expect(tester.widget<Switch>(iosSwitchFinder).value, isFalse);
      await tester.tap(iosSwitchFinder);
      await settle(tester);
      expect(bio.authenticateCount, 1);
      expect(tester.widget<Switch>(iosSwitchFinder).value, isTrue);

      // 2. Windows & Linux: switch and lock-screen biometric button stay hidden even when bio is available.
      for (final nonBioDesktop in const <TargetPlatform>[
        TargetPlatform.windows,
        TargetPlatform.linux,
      ]) {
        await tester.pumpWidget(
          buildApp(platform: nonBioDesktop, home: const AppLockSettingsPage()),
        );
        await settle(tester);
        expect(
          find.byKey(const Key('app_lock_biometric_switch')),
          findsNothing,
        );

        await tester.pumpWidget(
          buildApp(
            platform: nonBioDesktop,
            home: const AppLockGate(child: Scaffold(body: Text('桌面账本内容'))),
          ),
        );
        await settle(tester);
        expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);
        expect(
          find.byKey(const Key('app_lock_biometric_button')),
          findsNothing,
        );
      }

      // 3. macOS without Touch ID hardware (`noHardware`) while biometricEnabled is false -> hidden!
      await tester.runAsync(
        () => lockSvc.updateLockOptions(
          commandId: 'apple-bio-off-for-mac-nohw',
          biometricEnabled: false,
        ),
      );
      bio.availability = const BiometricAvailability(
        status: BiometricAvailabilityStatus.noHardware,
        reason: '当前 Mac 未配备触控 ID 硬件',
      );
      await tester.pumpWidget(
        buildApp(
          platform: TargetPlatform.macOS,
          home: const AppLockSettingsPage(),
        ),
      );
      await settle(tester);
      expect(find.byKey(const Key('app_lock_biometric_switch')), findsNothing);
      expect(find.text('当前 Mac 未配备触控 ID 硬件'), findsNothing);

      // 4. macOS with Touch ID hardware but not enrolled (`notEnrolled`) -> disabled switch + reason caption.
      bio.availability = const BiometricAvailability(
        status: BiometricAvailabilityStatus.notEnrolled,
        reason: '系统尚未录入触控 ID，请先在系统设置中录入指纹',
      );
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('macos-not-enrolled'),
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            biometricAuthenticatorProvider.overrideWithValue(bio),
          ],
          child: MaterialApp(
            theme: ThemeData(
              platform: TargetPlatform.macOS,
              useMaterial3: true,
            ),
            home: const AppLockSettingsPage(),
          ),
        ),
      );
      await settle(tester);
      expect(
        find.byKey(const Key('app_lock_biometric_switch')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Switch>(find.byKey(const Key('app_lock_biometric_switch')))
            .onChanged,
        isNull,
      );
      expect(find.text('系统尚未录入触控 ID，请先在系统设置中录入指纹'), findsOneWidget);

      // 5. macOS with Touch ID enrolled (`available`): enable in settings, then test AppLockGate
      //    Touch ID cancel -> immediate physical keyboard PIN unlock AND direct Touch ID unlock!
      bio.availability = const BiometricAvailability(
        status: BiometricAvailabilityStatus.available,
        reason: '可使用系统触控 ID 解锁',
        deviceSecure: true,
      );
      bio.nextResult = const BiometricAuthResult(
        outcome: BiometricAuthOutcome.authenticated,
        message: '生物识别验证通过',
      );
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('macos-touchid-available-settings'),
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            biometricAuthenticatorProvider.overrideWithValue(bio),
          ],
          child: MaterialApp(
            theme: ThemeData(
              platform: TargetPlatform.macOS,
              useMaterial3: true,
            ),
            home: const AppLockSettingsPage(),
          ),
        ),
      );
      await settle(tester);
      final macSwitchFinder = find.byKey(
        const Key('app_lock_biometric_switch'),
      );
      expect(macSwitchFinder, findsOneWidget);
      await tester.tap(macSwitchFinder);
      await settle(tester);
      expect(tester.widget<Switch>(macSwitchFinder).value, isTrue);

      // Mount AppLockGate on macOS: cancel Touch ID first, then type 2-5-8-0 directly on keyboard!
      bio.nextResult = const BiometricAuthResult(
        outcome: BiometricAuthOutcome.cancelled,
        message: '已切换为数字密码验证',
      );
      late WidgetRef macGateRef;
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey<String>('macos-touchid-gate'),
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            biometricAuthenticatorProvider.overrideWithValue(bio),
          ],
          child: MaterialApp(
            theme: ThemeData(
              platform: TargetPlatform.macOS,
              useMaterial3: true,
            ),
            home: AppLockGate(
              child: Consumer(
                builder: (context, ref, _) {
                  macGateRef = ref;
                  return const Scaffold(body: Text('macOS 私密账本净值'));
                },
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);
      expect(
        find.byKey(const Key('app_lock_biometric_button')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('app_lock_biometric_button')));
      await settle(tester);
      expect(find.text('已切换为数字密码验证'), findsOneWidget);

      // Without clicking the window, immediate keyboard digits unlock cleanly!
      await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit5);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit8);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit0);
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsNothing);
      expect(find.text('macOS 私密账本净值'), findsOneWidget);

      // Lock manually and unlock via macOS Touch ID button!
      bio.nextResult = const BiometricAuthResult(
        outcome: BiometricAuthOutcome.authenticated,
        message: '生物识别验证通过',
      );
      macGateRef.read(appLockSessionProvider.notifier).lockNow();
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);
      await tester.tap(find.byKey(const Key('app_lock_biometric_button')));
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsNothing);
      expect(find.text('macOS 私密账本净值'), findsOneWidget);

      await closeCleanly();
    },
  );

  testWidgets(
    'Biometric verification prompt in AppLockSettingsPage protects against false timeoutSeconds=0 auto-lock across transient OS focus/occlusion shifts',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final (db, closeCleanly) = openTestDb(tester);
      final promptCompleter = Completer<BiometricAuthResult>();
      final gatedBio = _CompleterBiometricAuthenticator(promptCompleter);
      await tester.runAsync(() async {
        final svc = AppLockService(db, authenticator: gatedBio);
        await svc.enableAppLock(
          commandId: 'focus-guard-seed',
          pin: '1357',
          biometricEnabled: false,
          timeoutSeconds: 0,
        );
      });

      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            databaseProvider.overrideWith((ref) async => db),
            biometricAuthenticatorProvider.overrideWithValue(gatedBio),
          ],
          child: MaterialApp(
            theme: ThemeData(
              platform: TargetPlatform.macOS,
              useMaterial3: true,
            ),
            home: const AppLockGate(child: AppLockSettingsPage()),
          ),
        ),
      );
      await settle(tester);

      // Unlock initial cold-start gate with PIN 1357
      await tapPinDigits(tester, '1357');
      expect(find.byKey(const Key('app_lock_overlay')), findsNothing);
      expect(find.byKey(const Key('app_lock_settings_page')), findsOneWidget);

      // Tap biometric switch -> system Touch ID dialog opens (promptCompleter in-flight)
      await tester.tap(find.byKey(const Key('app_lock_biometric_switch')));
      await tester.pump(const Duration(milliseconds: 50));

      // Simulate macOS SecurityAgent / iOS Face ID sheet transient focus & window occlusion transitions!
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      // Must NOT falsely lock over AppLockSettingsPage while biometric prompt is in-flight!
      expect(find.byKey(const Key('app_lock_overlay')), findsNothing);

      // Complete Touch ID verification -> switch turns ON and session remains unlocked!
      promptCompleter.complete(
        const BiometricAuthResult(
          outcome: BiometricAuthOutcome.authenticated,
          message: '验证通过',
        ),
      );
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsNothing);
      expect(
        tester
            .widget<Switch>(find.byKey(const Key('app_lock_biometric_switch')))
            .value,
        isTrue,
      );

      // Now that biometricInFlight has finished, a real background transition with timeoutSeconds=0 MUST lock immediately!
      final container = ProviderScope.containerOf(
        tester.element(find.byType(AppLockGate)),
      );
      expect(container.read(appLockSessionProvider).biometricInFlight, isFalse);
      expect(container.read(appLockSessionProvider).isLocked, isFalse);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      expect(container.read(appLockSessionProvider).isLocked, isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester);
      expect(find.byKey(const Key('app_lock_overlay')), findsOneWidget);

      await closeCleanly();
    },
  );
}

final class _CompleterBiometricAuthenticator implements BiometricAuthenticator {
  _CompleterBiometricAuthenticator(this._completer);

  final Completer<BiometricAuthResult> _completer;

  @override
  Capability get capability =>
      const Capability(CapabilityState.available, '测试异步生物识别');

  @override
  Future<BiometricAvailability> checkAvailability() async =>
      const BiometricAvailability(
        status: BiometricAvailabilityStatus.available,
        reason: '测试模拟触控 ID 可用',
        deviceSecure: true,
      );

  @override
  Future<BiometricAuthResult> authenticate({
    String? title,
    String? subtitle,
    String? negativeButtonText,
  }) => _completer.future;

  @override
  Future<void> cancelAuthentication() async {}
}
