import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/app_version.dart' as app_version;
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/platform/app_widgets.dart';
import 'package:tallyisle/platform/auto_bill_bridge.dart';
import 'package:tallyisle/platform/biometrics.dart';
import 'package:tallyisle/platform/files.dart';
import 'package:tallyisle/platform/notifications.dart';

Future<ByteData?> _sendNativeToFlutterCall(
  String channelName,
  MethodCall call,
) {
  final encoded = const StandardMethodCodec().encodeMethodCall(call);
  final completer = Completer<ByteData?>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(channelName, encoded, completer.complete);
  return completer.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel(biometricChannelName),
      null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel(automationChannelName),
      null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel(reminderChannelName),
      null,
    );
  });

  group('HarmonyOS BiometricAuthenticator (com.tallyisle/biometrics)', () {
    test(
      'selects MethodChannelBiometricAuthenticator on TargetPlatform.ohos and maps UserAuth statuses & outcomes',
      () async {
        final ohosTargets = TargetPlatform.values
            .where((p) => p.name == 'ohos')
            .toList();
        for (final target in ohosTargets) {
          debugDefaultTargetPlatformOverride = target;
          final detected = createBiometricAuthenticator();
          expect(detected, isA<MethodChannelBiometricAuthenticator>());
          expect(detected.capability.state, CapabilityState.available);
          expect(detected.capability.reason, contains('HarmonyOS'));
        }
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;

        const channel = MethodChannel(biometricChannelName);
        final calls = <MethodCall>[];
        Map<String, Object?> availabilityReply = <String, Object?>{
          'status': 'available',
          'reason': '可使用系统指纹或面容解锁',
          'deviceSecure': true,
        };
        Map<String, Object?> authReply = <String, Object?>{
          'outcome': 'authenticated',
          'message': '生物识别验证通过',
        };

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              calls.add(call);
              return switch (call.method) {
                'checkAvailability' => availabilityReply,
                'authenticate' => authReply,
                'cancelAuthentication' => null,
                _ => null,
              };
            });

        final auth = createBiometricAuthenticator(isOhosOverride: true);
        expect(auth.capability.state, CapabilityState.available);
        expect(auth.capability.reason, contains('HarmonyOS'));

        // 1. Available + enrolled
        final avail = await auth.checkAvailability();
        expect(avail.status, BiometricAvailabilityStatus.available);
        expect(avail.canAuthenticate, isTrue);
        expect(avail.deviceSecure, isTrue);

        // 2. Not enrolled (UserAuth 12500010)
        availabilityReply = <String, Object?>{
          'status': 'notEnrolled',
          'reason': '系统尚未录入指纹或面容，请先在系统设置中录入',
          'deviceSecure': true,
        };
        expect(
          (await auth.checkAvailability()).status,
          BiometricAvailabilityStatus.notEnrolled,
        );

        // 3. No hardware (UserAuth 12500005 / 12500006)
        availabilityReply = <String, Object?>{
          'status': 'noHardware',
          'reason': '当前设备无指纹或面容识别硬件',
          'deviceSecure': false,
        };
        expect(
          (await auth.checkAvailability()).status,
          BiometricAvailabilityStatus.noHardware,
        );

        // 4. Authenticate outcomes: authenticated, cancelled (CANCELED_FROM_WIDGET), lockout, failed
        final okRes = await auth.authenticate(
          title: '解锁帐屿',
          subtitle: '请验证指纹',
          negativeButtonText: '使用数字密码',
        );
        expect(okRes.isAuthenticated, isTrue);
        final authArgs =
            calls.lastWhere((c) => c.method == 'authenticate').arguments
                as Map<Object?, Object?>;
        expect(authArgs['title'], '解锁帐屿');
        expect(authArgs['negativeButtonText'], '使用数字密码');

        authReply = <String, Object?>{
          'outcome': 'cancelled',
          'message': '已切换为数字密码验证',
        };
        expect(
          (await auth.authenticate(
            title: '   ',
            negativeButtonText: '',
          )).outcome,
          BiometricAuthOutcome.cancelled,
        );
        final fallbackArgs =
            calls.lastWhere((c) => c.method == 'authenticate').arguments
                as Map<Object?, Object?>;
        expect(
          fallbackArgs['title'],
          anyOf('验证身份以解锁帐屿', 'Verify identity to unlock TallyIsle'),
        );
        expect(fallbackArgs['negativeButtonText'], anyOf('使用数字密码', 'Use PIN'));

        authReply = <String, Object?>{
          'outcome': 'lockout',
          'message': '生物识别尝试次数过多，请使用数字密码解锁',
        };
        expect(
          (await auth.authenticate()).outcome,
          BiometricAuthOutcome.lockout,
        );

        await auth.cancelAuthentication();
        expect(calls.last.method, 'cancelAuthentication');
      },
    );

    test(
      'resolves bilingual biometric default copy for zh and non-zh locales',
      () {
        const zhCn = Locale('zh', 'CN');
        const zhTw = Locale('zh', 'TW');
        const enUs = Locale('en', 'US');

        expect(defaultBiometricPromptTitle(zhCn), '验证身份以解锁帐屿');
        expect(defaultBiometricPromptTitle(zhTw), '验证身份以解锁帐屿');
        expect(
          defaultBiometricPromptTitle(enUs),
          'Verify identity to unlock TallyIsle',
        );
        expect(defaultBiometricNegativeButtonText(zhCn), '使用数字密码');
        expect(defaultBiometricNegativeButtonText(enUs), 'Use PIN');
        expect(defaultBiometricPromptSubtitle(zhCn), contains('指纹或面容'));
        expect(defaultBiometricPromptSubtitle(enUs), contains('fingerprint'));
        expect(defaultBiometricUnsupportedReason(zhCn), contains('数字密码'));
        expect(defaultBiometricUnsupportedReason(enUs), contains('PIN'));
      },
    );
  });

  group('HarmonyOS AutoBillBridge & AppWidgetBridge (com.tallyisle/automation)', () {
    test(
      'handles tallyisle:// deep links while honestly reporting AccessibilityService as unsupported and enabling HarmonyOS service cards (ADR-008)',
      () async {
        // HarmonyOS Form Kit service cards share the native widget pipeline.
        final ohosWidgetBridge = createAppWidgetBridge(isOhosOverride: true);
        expect(ohosWidgetBridge.capability.state, CapabilityState.available);
        expect(ohosWidgetBridge.capability.reason, contains('HarmonyOS'));
        // Missing native plugin never fakes a successful pin.
        expect(
          await ohosWidgetBridge.requestPinWidget(DesktopWidgetKind.smartQuick),
          isFalse,
        );
        await ohosWidgetBridge.dispose();
        final ohosTargets = TargetPlatform.values
            .where((p) => p.name == 'ohos')
            .toList();
        for (final target in ohosTargets) {
          debugDefaultTargetPlatformOverride = target;
          final widgetBridge = createAppWidgetBridge();
          expect(widgetBridge.capability.state, CapabilityState.available);
          await widgetBridge.dispose();
        }
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final desktopWidgetBridge = createAppWidgetBridge(
          isOhosOverride: false,
        );
        expect(
          desktopWidgetBridge.capability.state,
          CapabilityState.unsupported,
        );
        await desktopWidgetBridge.dispose();

        const channel = MethodChannel(automationChannelName);
        String? pendingUri = 'tallyisle://add?type=0&money=28.50&remark=早餐';
        var throwOnStatus = false;

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              switch (call.method) {
                case 'consumePendingDeepLink':
                  final out = pendingUri;
                  pendingUri = null;
                  return out;
                case 'getAccessibilityStatus':
                  if (throwOnStatus) {
                    throw PlatformException(code: 'ERR', message: 'unexpected');
                  }
                  return <String, Object?>{
                    'supported': false,
                    'enabled': false,
                    'statusLabel': '当前平台不支持',
                  };
                case 'openAccessibilitySettings':
                  return false;
                case 'consumeCapturedEvents':
                  return const <Object?>[];
                default:
                  return null;
              }
            });

        final bridge = createAutoBillBridge(isOhosOverride: true);
        addTearDown(bridge.dispose);

        expect(bridge.capability.state, CapabilityState.available);
        expect(bridge.capability.reason, contains('HarmonyOS'));
        expect(bridge.capability.reason, contains('tallyisle://'));
        expect(bridge.capability.reason.toLowerCase(), isNot(contains('yyjz')));

        // Cold-start deep link consumption
        expect(
          await bridge.consumePendingDeepLink(),
          'tallyisle://add?type=0&money=28.50&remark=早餐',
        );
        expect(await bridge.consumePendingDeepLink(), isNull);

        // Before listener attaches, native onDeepLink receives false so native keeps pendingDeepLinkUri
        final unhandledReply = await _sendNativeToFlutterCall(
          automationChannelName,
          const MethodCall('onDeepLink', 'tallyisle://add?money=15'),
        );
        expect(
          const StandardMethodCodec().decodeEnvelope(unhandledReply!),
          isFalse,
        );

        // Once listener attaches, native onDeepLink streams URI and receives true
        final receivedLinks = <String>[];
        final sub = bridge.onDeepLink.listen(receivedLinks.add);
        addTearDown(sub.cancel);

        final handledReply = await _sendNativeToFlutterCall(
          automationChannelName,
          const MethodCall('onDeepLink', 'tallyisle://add?money=15'),
        );
        expect(
          const StandardMethodCodec().decodeEnvelope(handledReply!),
          isTrue,
        );
        await Future<void>.delayed(Duration.zero);
        expect(receivedLinks, const <String>['tallyisle://add?money=15']);

        // Honest unsupported AccessibilityService status on HarmonyOS (both normal & error fallback)
        final status = await bridge.getAccessibilityStatus();
        expect(status, const AccessibilityBridgeStatus.unsupported());
        expect(status.statusLabel, accessibilityUnsupportedLabel);
        expect(await bridge.openAccessibilitySettings(), isFalse);
        expect(await bridge.consumeCapturedEvents(), isEmpty);

        throwOnStatus = true;
        expect(
          await bridge.getAccessibilityStatus(),
          const AccessibilityBridgeStatus.unsupported(),
        );

        // MissingPluginException fallback on OHOS also stays unsupported (never Android '未开启')
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        expect(
          await bridge.getAccessibilityStatus(),
          const AccessibilityBridgeStatus.unsupported(),
        );
      },
    );
  });

  group('HarmonyOS ReminderScheduler (com.tallyisle/reminders)', () {
    test(
      'synchronizes daily reminders, checks/requests notification permission, and dispatches launch routes',
      () async {
        const channel = MethodChannel(reminderChannelName);
        final calls = <MethodCall>[];
        var notificationsEnabled = false;
        String? pendingRoute = '/record/new';
        var failOpenSettings = false;

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              calls.add(call);
              switch (call.method) {
                case 'areNotificationsEnabled':
                  return notificationsEnabled;
                case 'requestPermission':
                  notificationsEnabled = true;
                  return true;
                case 'openNotificationSettings':
                  if (failOpenSettings) {
                    throw PlatformException(
                      code: 'SETTINGS_UNAVAILABLE',
                      message: '无法打开系统通知设置',
                    );
                  }
                  return null;
                case 'syncReminders':
                case 'cancelReminder':
                case 'cancelAll':
                  return null;
                case 'consumePendingLaunchRoute':
                  final r = pendingRoute;
                  pendingRoute = null;
                  return r;
                default:
                  return null;
              }
            });

        final scheduler = createReminderScheduler(isOhosOverride: true);
        addTearDown(scheduler.dispose);

        expect(scheduler.capability.state, CapabilityState.available);
        expect(scheduler.capability.reason, contains('HarmonyOS'));

        expect(await scheduler.areNotificationsEnabled(), isFalse);
        expect(await scheduler.requestPermission(), isTrue);
        expect(await scheduler.areNotificationsEnabled(), isTrue);

        const sample = ScheduledReminder(
          id: 7,
          hour: 21,
          minute: 30,
          title: '晚间记账提醒',
          body: '今天花了多少？快来记一笔吧',
          weekdays: <int>[1, 2, 3, 4, 5],
        );
        await scheduler.syncReminders(const <ScheduledReminder>[sample]);
        final syncCall = calls.lastWhere((c) => c.method == 'syncReminders');
        final syncArgs = syncCall.arguments as Map<Object?, Object?>;
        final list = syncArgs['reminders'] as List<Object?>;
        expect(list, hasLength(1));
        final sent = list.single as Map<Object?, Object?>;
        expect(sent['id'], 7);
        expect(sent['weekdays'], const <int>[1, 2, 3, 4, 5]);

        await scheduler.cancelReminder(7);
        expect(calls.last.method, 'cancelReminder');

        await scheduler.cancelAll();
        expect(calls.last.method, 'cancelAll');

        // Cold-start & warm-start launch routes
        expect(await scheduler.consumePendingLaunchRoute(), '/record/new');
        expect(await scheduler.consumePendingLaunchRoute(), isNull);

        final liveRoutes = <String>[];
        final sub = scheduler.onLaunchRoute.listen(liveRoutes.add);
        addTearDown(sub.cancel);

        final routeReply = await _sendNativeToFlutterCall(
          reminderChannelName,
          const MethodCall('onLaunchRoute', '/record/new'),
        );
        expect(const StandardMethodCodec().decodeEnvelope(routeReply!), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(liveRoutes, const <String>['/record/new']);

        // Defense-in-depth whitelist rejects unprivileged deep settings/MCP routes
        for (final rejected in const <String>[
          '/settings',
          '/backup',
          '/automation/mcp',
          '/record/new/edit',
        ]) {
          final badReply = await _sendNativeToFlutterCall(
            reminderChannelName,
            MethodCall('onLaunchRoute', rejected),
          );
          expect(
            const StandardMethodCodec().decodeEnvelope(badReply!),
            isFalse,
            reason: 'onLaunchRoute("$rejected") must be rejected',
          );
          pendingRoute = rejected;
          expect(
            await scheduler.consumePendingLaunchRoute(),
            isNull,
            reason: 'consumePendingLaunchRoute("$rejected") must return null',
          );
        }
        expect(liveRoutes, const <String>['/record/new']);

        // Whitelisted notification routes pass cleanly
        pendingRoute = '  /automation/auto-bill?draftId=9  ';
        expect(
          await scheduler.consumePendingLaunchRoute(),
          '/automation/auto-bill?draftId=9',
        );

        // Settings jump & error mapping
        await scheduler.openNotificationSettings();
        failOpenSettings = true;
        await expectLater(
          scheduler.openNotificationSettings(),
          throwsA(
            isA<Failure>().having(
              (f) => f.code,
              'code',
              FailureCode.unsupportedCapability,
            ),
          ),
        );
      },
    );
  });

  group('HarmonyOS native manifest, bilingual resources, and import bridges', () {
    test(
      'app.json5 version matches appVersionName+appBuildNumber and module.json5 exposes exclusive tallyisle:// & permissions',
      () {
        final appJson =
            jsonDecode(File('ohos/AppScope/app.json5').readAsStringSync())
                as Map<String, Object?>;
        final app = appJson['app']! as Map<String, Object?>;
        expect(app['versionName'], app_version.appVersionName);
        expect(app['versionCode'], app_version.appBuildNumber);

        final moduleRaw = File(
          'ohos/entry/src/main/module.json5',
        ).readAsStringSync();
        expect(moduleRaw.toLowerCase(), isNot(contains('yyjz')));
        final moduleJson = jsonDecode(moduleRaw) as Map<String, Object?>;
        final module = moduleJson['module']! as Map<String, Object?>;
        final abilities = module['abilities']! as List<Object?>;
        final entryAbility = abilities.single! as Map<String, Object?>;
        final skills = entryAbility['skills']! as List<Object?>;
        final deepLinkSchemes = <String>[];
        final shareUtds = <String>[];
        final schemeLessMimeTypes = <String>[];
        for (final skill in skills) {
          final skillMap = skill! as Map<String, Object?>;
          final actions =
              (skillMap['actions'] as List<Object?>?)?.cast<String>() ??
              const <String>[];
          final uris = skillMap['uris'] as List<Object?>?;
          if (uris == null) continue;
          for (final uri in uris) {
            final uriMap = uri! as Map<String, Object?>;
            final scheme = uriMap['scheme'] as String?;
            // Hvigor module.json5 uris[] anyOf schema: either 'scheme' is
            // present, or ONLY 'type' is allowed (utd/maxFileSupported require
            // 'scheme').
            if (scheme == null || scheme.isEmpty) {
              expect(
                uriMap.keys.toSet(),
                equals(const <String>{'type'}),
                reason:
                    'Hvigor schema requires scheme unless entry only specifies type: $uriMap',
              );
            }
            if (actions.contains('ohos.want.action.sendData')) {
              final utd = uriMap['utd'] as String?;
              final mimeType = uriMap['type'] as String?;
              if (utd != null) {
                expect(scheme, 'file');
                shareUtds.add(utd);
              } else if (mimeType != null) {
                expect(scheme, isNull);
                schemeLessMimeTypes.add(mimeType);
              }
            } else if (scheme != null) {
              deepLinkSchemes.add(scheme);
            }
          }
        }
        expect(deepLinkSchemes, const <String>['tallyisle']);
        expect(
          shareUtds,
          containsAll(const <String>[
            'general.image',
            'general.text',
            'general.plain-text',
          ]),
        );
        expect(schemeLessMimeTypes, contains('text/plain'));

        final permissionEntries =
            (module['requestPermissions']! as List<Object?>)
                .cast<Map<String, Object?>>();
        final permissions = permissionEntries
            .map((e) => e['name'] as String)
            .toSet();
        expect(
          permissions,
          containsAll(const <String>[
            'ohos.permission.INTERNET',
            'ohos.permission.ACCESS_BIOMETRIC',
            'ohos.permission.PUBLISH_AGENT_REMINDER',
            'ohos.permission.MICROPHONE',
          ]),
        );

        final micPerm = permissionEntries.singleWhere(
          (e) => e['name'] == 'ohos.permission.MICROPHONE',
        );
        expect(micPerm['reason'], r'$string:microphone_permission_reason');
        final usedScene = micPerm['usedScene']! as Map<String, Object?>;
        expect(usedScene['abilities'], const <String>['EntryAbility']);
        expect(usedScene['when'], 'inuse');

        final entryAbilityEts = File(
          'ohos/entry/src/main/ets/entryability/EntryAbility.ets',
        ).readAsStringSync();
        expect(entryAbilityEts, contains('new SpeechBridge(this.context)'));
        expect(
          entryAbilityEts,
          contains('this.speechBridge.attach(messenger)'),
        );
        expect(entryAbilityEts, contains('this.speechBridge.detach()'));
        expect(entryAbilityEts, contains('this.speechBridge.shutdown()'));

        final speechBridgeEts = File(
          'ohos/entry/src/main/ets/plugins/SpeechBridge.ets',
        ).readAsStringSync();
        expect(speechBridgeEts, contains('PermissionRequestResult'));
        expect(
          speechBridgeEts.contains('abilityAccessCtrl.PermissionRequestResult'),
          isFalse,
          reason:
              'PermissionRequestResult is a top-level export of @kit.AbilityKit, not nested under abilityAccessCtrl',
        );
      },
    );

    test(
      'bilingual AppScope and entry string.json cover base, en_US, zh_CN, zh_TW, zh_HK',
      () {
        String readStringEntry(String path, String key) {
          final raw =
              jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
          final entries = raw['string']! as List<Object?>;
          for (final item in entries) {
            final map = item! as Map<String, Object?>;
            if (map['name'] == key) {
              return map['value']! as String;
            }
          }
          fail('Missing key "$key" in $path');
        }

        const expectedLabels = <String, String>{
          'base': 'TallyIsle',
          'en_US': 'TallyIsle',
          'zh_CN': '帐屿',
          'zh_TW': '帐屿',
          'zh_HK': '帐屿',
        };
        for (final entry in expectedLabels.entries) {
          final qualifier = entry.key;
          final expectedLabel = entry.value;
          expect(
            readStringEntry(
              'ohos/AppScope/resources/$qualifier/element/string.json',
              'app_name',
            ),
            expectedLabel,
          );
          expect(
            readStringEntry(
              'ohos/entry/src/main/resources/$qualifier/element/string.json',
              'EntryAbility_label',
            ),
            expectedLabel,
          );
          expect(
            readStringEntry(
              'ohos/entry/src/main/resources/$qualifier/element/string.json',
              'microphone_permission_reason',
            ).trim(),
            isNotEmpty,
          );
        }
      },
    );

    test(
      'AutomationBridge.ets, BiometricBridge.ets, and file_selector_ohos enforce scheme, bilingual fallback, and third-party import extensions',
      () {
        final automationEts = File(
          'ohos/entry/src/main/ets/plugins/AutomationBridge.ets',
        ).readAsStringSync();
        expect(automationEts, contains("tallyisle://"));
        expect(automationEts.toLowerCase(), isNot(contains('yyjz')));

        final biometricEts = File(
          'ohos/entry/src/main/ets/plugins/BiometricBridge.ets',
        ).readAsStringSync();
        expect(biometricEts, contains('i18n.System.getSystemLanguage()'));
        expect(biometricEts, contains('验证身份以解锁帐屿'));
        expect(biometricEts, contains('Verify identity to unlock TallyIsle'));
        expect(biometricEts, contains('使用数字密码'));
        expect(biometricEts, contains('Use PIN'));

        final fileSelectorUtilEts = File(
          'third_party/ohos_packages/file_selector_ohos/ohos/src/main/ets/file_selector/FileSelectorUtil.ets',
        ).readAsStringSync();
        for (final expectedExt in const <String>[
          'csv',
          'tsv',
          'xlsx',
          'xls',
          'json',
          'zip',
          'db',
          'sqlite',
          'sqlite3',
        ]) {
          expect(fileSelectorUtilEts, contains("'$expectedExt'"));
        }
        expect(fileSelectorUtilEts, contains('MAX_FILE_SUFFIX_FILTERS'));

        final fileSelectorApiEts = File(
          'third_party/ohos_packages/file_selector_ohos/ohos/src/main/ets/file_selector/FileSelectorApiImpl.ets',
        ).readAsStringSync();
        expect(fileSelectorApiEts, contains('decodeURIComponent'));
        expect(fileSelectorApiEts, contains('file_selector-XXXXXX'));

        // A-02 & F-15: HarmonyOS card click params['params'] JSON parsing, 'home' action,
        // non-duplicating onUnhandled fallback queueing, and OCR mutex
        expect(automationEts, contains("params['params']"));
        expect(automationEts, contains('JSON.parse(nestedRaw)'));
        expect(automationEts, contains("action === 'home'"));
        expect(automationEts, contains('enqueueOfflineOcr'));
        expect(
          automationEts,
          contains('const unhandled: (() => void) | null = this.onUnhandled;'),
        );
        expect(automationEts, isNot(contains('removePending(')));

        // A-10 & F-12: HarmonyOS TallyWidgetCard renders currencySymbol, todayExpenseFormatted,
        // budgetRemainingFormatted, dark-mode resource colors, and posts 'home' on summary/bar
        final widgetCardEts = File(
          'ohos/entry/src/main/ets/widget/pages/TallyWidgetCard.ets',
        ).readAsStringSync();
        expect(widgetCardEts, contains('this.currencySymbol'));
        expect(
          widgetCardEts,
          contains('this.formatMoney(this.todayExpenseFormatted)'),
        );
        expect(
          widgetCardEts,
          contains('this.formatMoney(this.budgetRemainingFormatted)'),
        );
        expect(widgetCardEts, contains("this.post('home')"));
        expect(widgetCardEts, contains(r"$r('app.color.widget_card_bg')"));
        expect(
          File(
            'ohos/entry/src/main/resources/dark/element/color.json',
          ).existsSync(),
          isTrue,
        );

        // F-15 + Hvigor schema: module.json5 keeps "scheme": "file" on utd entries
        // and includes scheme-less { "type": "text/plain" } for direct text Wants.
        final moduleJson5 = File(
          'ohos/entry/src/main/module.json5',
        ).readAsStringSync();
        expect(
          RegExp(
            r'"scheme":\s*"file",\s*"utd":\s*"general\.plain-text"',
          ).hasMatch(moduleJson5),
          isTrue,
        );
        expect(
          RegExp(r'\{\s*"type":\s*"text/plain"\s*\}').hasMatch(moduleJson5),
          isTrue,
        );

        // Android & iOS native contracts (F-01..F-09, F-15..F-17)
        final androidInboxKt = File(
          'android/app/src/main/kotlin/com/tallyisle/app/AutoBillNativeInbox.kt',
        ).readAsStringSync();
        expect(
          androidInboxKt,
          contains('editor.remove(KEY_MONITORED_PACKAGES)'),
        );
        expect(androidInboxKt, contains('88888888888.00'));
        expect(androidInboxKt, contains('收款(?!方|人|码)'));
        expect(androidInboxKt, contains('stripPostCheckoutPromoLines'));

        final a11yXml = File(
          'android/app/src/main/res/xml/accessibility_service_config.xml',
        ).readAsStringSync();
        expect(a11yXml, contains('android:packageNames="com.tencent.mm'));

        final promptNotifierKt = File(
          'android/app/src/main/kotlin/com/tallyisle/app/AutoBillPromptNotifier.kt',
        ).readAsStringSync();
        expect(promptNotifierKt, contains('?draftId='));
        expect(promptNotifierKt, contains('cancelCaptureNotification'));

        final overlayKt = File(
          'android/app/src/main/kotlin/com/tallyisle/app/AutoBillOverlayManager.kt',
        ).readAsStringSync();
        expect(overlayKt, contains('转出账户'));
        expect(overlayKt, contains('转入账户'));
        expect(overlayKt, contains('pendingQueue'));

        final iosBridgeSwift = File(
          'ios/Runner/AutomationBridge.swift',
        ).readAsStringSync();
        expect(iosBridgeSwift, contains('boundingBox'));
        expect(iosBridgeSwift, contains('sortedByTop'));
      },
    );

    test(
      'TallyWidgetCard.ets separates sibling click targets (no ClickEvent bubbling) and fits MonthSummaryLayout inside 2*2 height',
      () {
        final src = File(
          'ohos/entry/src/main/ets/widget/pages/TallyWidgetCard.ets',
        ).readAsStringSync();

        String extractBuilderBody(String builderName) {
          final marker = '$builderName()';
          final start = src.indexOf(marker);
          expect(start, greaterThanOrEqualTo(0), reason: 'Missing $marker');
          final openBrace = src.indexOf('{', start);
          expect(openBrace, greaterThan(start));
          var depth = 0;
          for (var i = openBrace; i < src.length; i++) {
            final ch = src[i];
            if (ch == '{') {
              depth++;
            } else if (ch == '}') {
              depth--;
              if (depth == 0) {
                return src.substring(openBrace + 1, i);
              }
            }
          }
          fail('Unclosed builder block for $builderName');
        }

        // In HarmonyOS ArkUI, ClickEvent has no stopPropagation(): any Column/Row
        // whose chained modifiers bind `.onClick(...)` MUST NOT wrap a child that
        // also binds `.onClick(...)` or `this.ActionPill(...)`.
        final containerHead = RegExp(r'\b(Column|Row)\s*\([^)]*\)\s*\{');
        for (final match in containerHead.allMatches(src)) {
          final openIdx = src.indexOf('{', match.start);
          var depth = 0;
          var closeIdx = -1;
          for (var i = openIdx; i < src.length; i++) {
            if (src[i] == '{') {
              depth++;
            } else if (src[i] == '}') {
              depth--;
              if (depth == 0) {
                closeIdx = i;
                break;
              }
            }
          }
          expect(closeIdx, greaterThan(openIdx));
          final body = src.substring(openIdx + 1, closeIdx);

          // Scan chained `.modifier(...)` calls immediately attached to this container's `}`.
          var cursor = closeIdx + 1;
          final modifiersBuf = StringBuffer();
          while (cursor < src.length) {
            while (cursor < src.length &&
                (src[cursor] == ' ' ||
                    src[cursor] == '\t' ||
                    src[cursor] == '\r' ||
                    src[cursor] == '\n')) {
              cursor++;
            }
            if (cursor >= src.length || src[cursor] != '.') break;
            final modStart = cursor;
            cursor++; // skip '.'
            while (cursor < src.length &&
                RegExp(r'[A-Za-z0-9_]').hasMatch(src[cursor])) {
              cursor++;
            }
            if (cursor >= src.length || src[cursor] != '(') break;
            var parenDepth = 0;
            while (cursor < src.length) {
              if (src[cursor] == '(') {
                parenDepth++;
              } else if (src[cursor] == ')') {
                parenDepth--;
                if (parenDepth == 0) {
                  cursor++;
                  break;
                }
              }
              cursor++;
            }
            modifiersBuf.write(src.substring(modStart, cursor));
          }
          final chainedModifiers = modifiersBuf.toString();
          if (chainedModifiers.contains('.onClick(')) {
            expect(
              body.contains('.onClick(') || body.contains('this.ActionPill('),
              isFalse,
              reason:
                  'Container ${match.group(1)} at offset ${match.start} binds .onClick '
                  'while wrapping a clickable child, which causes ClickEvent bubbling',
            );
          }
        }

        // Verify both MonthSummaryLayout and MonthBarLayout expose sibling 'new_record'
        // and 'home' click regions with direct @LocalStorageProp Text(...) bindings.
        final summaryBody = extractBuilderBody('MonthSummaryLayout');
        expect(
          summaryBody,
          contains(
            "this.ActionPill(\$r('app.string.widget_add_record'), 'new_record')",
          ),
        );
        expect(
          RegExp(r"this\.post\('home'\)").allMatches(summaryBody).length,
          greaterThanOrEqualTo(2),
        );
        expect(summaryBody, contains('.layoutWeight(1)'));
        expect(
          summaryBody,
          contains('Text(this.formatMoney(this.expenseFormatted))'),
        );
        expect(
          summaryBody,
          contains('Text(this.formatMoney(this.incomeFormatted))'),
        );
        expect(
          summaryBody,
          contains('Text(this.formatMoney(this.budgetRemainingFormatted))'),
        );
        expect(
          summaryBody,
          contains('Text(this.formatMoney(this.balanceFormatted))'),
        );
        // Secondary metrics (income + budgetRemaining/balance) must use compact single-line
        // Row() items with vp-locked font sizes so the 2*2 card (150vp x 150vp) never
        // overflows vertically even under 1.3x-1.45x HarmonyOS system font scaling.
        expect(
          RegExp(r'\bRow\s*\(\s*\)\s*\{').allMatches(summaryBody).length,
          5,
          reason:
              'Expected 1 outer header Row + 1 sibling left-header Row + 3 single-line secondary metric Rows',
        );
        expect(
          summaryBody,
          contains("Text(\$r('app.string.EntryAbility_label'))"),
        );
        expect(
          RegExp(r'\.fontSize\(\s*\d+\s*\)').hasMatch(src),
          isFalse,
          reason:
              'All card Text.fontSize(...) calls must use explicit vp strings so fixed 1*2/2*2/2*4 cards never clip under system fontScale > 1.0',
        );

        final smartBody = extractBuilderBody('SmartQuickLayout');
        expect(
          RegExp(
            r'textOverflow\(\{\s*overflow:\s*TextOverflow\.Ellipsis\s*\}\)',
          ).allMatches(smartBody).length,
          greaterThanOrEqualTo(2),
        );

        final barBody = extractBuilderBody('MonthBarLayout');
        expect(
          barBody,
          contains(
            "this.ActionPill(\$r('app.string.widget_add_record'), 'new_record')",
          ),
        );
        expect(
          RegExp(r"this\.post\('home'\)").allMatches(barBody).length,
          greaterThanOrEqualTo(2),
        );
        expect(
          barBody,
          contains('Text(this.formatMoney(this.todayExpenseFormatted))'),
        );
      },
    );

    test(
      'HarmonyOS EntryAbility & ReminderBridge enforce launch_route whitelist, cancelAllReminders self-healing, and strict ArkTS typing',
      () {
        final entrySrc = File(
          'ohos/entry/src/main/ets/entryability/EntryAbility.ets',
        ).readAsStringSync();
        final reminderSrc = File(
          'ohos/entry/src/main/ets/plugins/ReminderBridge.ets',
        ).readAsStringSync();

        for (final entry in <String, String>{
          'EntryAbility.ets': entrySrc,
          'ReminderBridge.ets': reminderSrc,
        }.entries) {
          expect(
            RegExp(r':\s*(?:any|unknown)\b').hasMatch(entry.value),
            isFalse,
            reason: '${entry.key} must not use ArkTS-forbidden any/unknown',
          );
          expect(
            RegExp(r'\bas\s+(?:any|unknown)\b').hasMatch(entry.value),
            isFalse,
            reason: '${entry.key} must not cast to any/unknown',
          );
          expect(
            RegExp(r'\bimport\s*\(').hasMatch(entry.value),
            isFalse,
            reason: '${entry.key} must not use dynamic import()',
          );
        }

        expect(entrySrc, contains('sanitizeWantForFlutter(want)'));
        expect(entrySrc, contains('super.onCreate(safeWant, launchParam)'));
        expect(entrySrc, contains('super.onNewWant(safeWant, launchParams)'));
        expect(entrySrc, contains("uri: ''"));
        expect(reminderSrc, contains('sanitizeExternalLaunchRoute('));
        expect(
          reminderSrc,
          contains("route === '/automation/auto-bill?tab=drafts'"),
        );
        final syncIdx = reminderSrc.indexOf('private async syncAsync(');
        expect(syncIdx, greaterThan(0));
        final syncBody = reminderSrc.substring(
          syncIdx,
          reminderSrc.indexOf('private async cancelOneAsync('),
        );
        expect(
          syncBody,
          contains('await reminderAgentManager.cancelAllReminders()'),
          reason:
              'syncAsync must call cancelAllReminders() to sweep orphaned OS reminders after mid-sync force-kill',
        );
      },
    );
  });
}
