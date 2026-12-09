import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _readRepoFile(String relativePath) {
  final file = File(relativePath);
  expect(
    file.existsSync(),
    isTrue,
    reason: 'Expected repository file to exist: $relativePath',
  );
  return file.readAsStringSync();
}

String _stripCppComments(String source) {
  final withoutBlock = source.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
  return withoutBlock.replaceAll(RegExp(r'//.*$', multiLine: true), '');
}

void main() {
  group('Desktop native window size & position persistence guards', () {
    test('pubspec.yaml remains zero-plugin for desktop window management', () {
      final pubspec = _readRepoFile('pubspec.yaml');
      for (final forbidden in const <String>[
        'window_manager',
        'bitsdojo_window',
        'window_size',
      ]) {
        expect(
          pubspec.contains(forbidden),
          isFalse,
          reason: 'pubspec.yaml must not add $forbidden',
        );
      }
    });

    test(
      'Windows Win32Window persists normal bounds & maximized state safely under _HAS_EXCEPTIONS=0',
      () {
        final header = _readRepoFile('windows/runner/win32_window.h');
        final impl = _readRepoFile('windows/runner/win32_window.cpp');
        final strippedImpl = _stripCppComments(impl);
        final strippedHeader = _stripCppComments(header);

        // Zero C++ exceptions or throwing STL helpers (_HAS_EXCEPTIONS=0 + /W4 /WX).
        for (final forbiddenPattern in <RegExp>[
          RegExp(r'\btry\b'),
          RegExp(r'\bcatch\b'),
          RegExp(r'\bthrow\b'),
          RegExp(r'\bstd::sto[a-z]+\b'),
          RegExp(r'\bstd::filesystem\b'),
        ]) {
          expect(
            forbiddenPattern.hasMatch(strippedImpl),
            isFalse,
            reason:
                'win32_window.cpp must not match ${forbiddenPattern.pattern}',
          );
          expect(
            forbiddenPattern.hasMatch(strippedHeader),
            isFalse,
            reason: 'win32_window.h must not match ${forbiddenPattern.pattern}',
          );
        }

        // KnownFolder %APPDATA%\TallyIsle\TallyIsle\window_state.ini & linked Win32 libs.
        expect(impl, contains('SHGetKnownFolderPath'));
        expect(impl, contains('FOLDERID_RoamingAppData'));
        expect(impl, contains('CoTaskMemFree'));
        expect(impl, contains(r'L"\\TallyIsle"'));
        expect(impl, contains(r'L"\\window_state.ini"'));
        expect(impl, contains('#pragma comment(lib, "shell32.lib")'));
        expect(impl, contains('#pragma comment(lib, "ole32.lib")'));

        // Minimum 420x600 logical client bounds, DPI scaling, work-area clamping, maximized restore.
        expect(impl, contains('kMinClientWidth = 420'));
        expect(impl, contains('kMinClientHeight = 600'));
        expect(impl, contains('MonitorFromPoint'));
        expect(impl, contains('AdjustWindowRectExForDpi'));
        expect(impl, contains('rcWork'));
        expect(impl, contains('SW_SHOWMAXIMIZED'));
        expect(impl, contains('SW_SHOWNORMAL'));
        expect(impl, contains('!IsIconic(hwnd) && !IsZoomed(hwnd)'));

        // Persistence hooks on WM_CLOSE, WM_EXITSIZEMOVE, and WM_DESTROY BEFORE window_handle_ = nullptr.
        expect(impl, contains('case WM_CLOSE:'));
        expect(impl, contains('case WM_EXITSIZEMOVE:'));
        final destroyCaseMatch = RegExp(
          r'case WM_DESTROY:([\s\S]*?)return 0;',
        ).firstMatch(strippedImpl);
        expect(
          destroyCaseMatch,
          isNotNull,
          reason: 'WM_DESTROY handler must exist in win32_window.cpp',
        );
        final destroyBody = destroyCaseMatch!.group(1)!;
        final saveIndex = destroyBody.indexOf('SaveWindowState()');
        final nullHandleIndex = destroyBody.indexOf('window_handle_ = nullptr');
        expect(saveIndex, greaterThanOrEqualTo(0));
        expect(nullHandleIndex, greaterThan(saveIndex));
      },
    );

    test(
      'Linux GTK3 runner persists via GKeyFile, guards Wayland (0,0) & CSD shadows, and hooks delete-event before FlView realize',
      () {
        final linuxSrc = _readRepoFile('linux/runner/my_application.cc');
        final strippedLinux = _stripCppComments(linuxSrc);

        // Config path & GKeyFile persistence.
        expect(linuxSrc, contains('g_get_user_config_dir()'));
        expect(linuxSrc, contains('APPLICATION_ID'));
        expect(linuxSrc, contains('"window_state.ini"'));
        expect(linuxSrc, contains('g_key_file_load_from_file'));
        expect(linuxSrc, contains('g_key_file_save_to_file'));

        // 420x600 minimum & 1280x800 default bounds.
        expect(linuxSrc, contains('kMinWindowWidth = 420'));
        expect(linuxSrc, contains('kMinWindowHeight = 600'));
        expect(linuxSrc, contains('kDefaultWindowWidth = 1280'));
        expect(linuxSrc, contains('kDefaultWindowHeight = 800'));

        // Non-deprecated GTK 3.22+ monitor APIs (-Wall -Werror clean).
        expect(linuxSrc, contains('gdk_display_get_n_monitors'));
        expect(linuxSrc, contains('gdk_display_get_monitor'));
        expect(linuxSrc, contains('gdk_monitor_get_workarea'));
        expect(strippedLinux.contains('gdk_screen_get_n_monitors'), isFalse);
        expect(
          strippedLinux.contains('gdk_screen_get_monitor_workarea'),
          isFalse,
        );

        // X11 vs Wayland guard and CSD shadow-safe gtk_window_get_size.
        expect(linuxSrc, contains('#ifdef GDK_WINDOWING_X11'));
        expect(linuxSrc, contains('GDK_IS_X11_DISPLAY'));
        expect(linuxSrc, contains('gtk_window_move'));
        expect(linuxSrc, contains('gtk_window_maximize'));
        expect(linuxSrc, contains('gtk_window_get_size'));
        expect(linuxSrc, contains('GDK_WINDOW_STATE_MAXIMIZED'));
        expect(linuxSrc, contains('GDK_WINDOW_STATE_FULLSCREEN'));
        expect(linuxSrc, contains('GDK_WINDOW_STATE_ICONIFIED'));
        expect(linuxSrc, contains('GDK_WINDOW_STATE_TILED'));
        expect(strippedLinux.contains('event->width'), isFalse);
        expect(strippedLinux.contains('event->height'), isFalse);

        // Connect "delete-event" BEFORE gtk_widget_realize(GTK_WIDGET(view)).
        final activateIdx = strippedLinux.indexOf('my_application_activate(');
        expect(activateIdx, greaterThanOrEqualTo(0));
        final activateBody = strippedLinux.substring(activateIdx);
        final deleteConnectIdx = activateBody.indexOf('"delete-event"');
        final realizeIdx = activateBody.indexOf(
          'gtk_widget_realize(GTK_WIDGET(view))',
        );
        expect(deleteConnectIdx, greaterThan(0));
        expect(
          realizeIdx,
          greaterThan(deleteConnectIdx),
          reason:
              '"delete-event" must be connected before gtk_widget_realize(view)',
        );
        expect(linuxSrc, contains('my_application_shutdown'));

        // Bilingual brand title invariants preserved.
        expect(linuxSrc, contains('g_get_language_names'));
        expect(linuxSrc, contains('"帐屿"'));
        expect(linuxSrc, contains('"TallyIsle"'));
      },
    );

    test(
      'Linux Wayland Flatpak startup guards: DT_RPATH, epoxy_eglChooseConfig shim, software Impeller disable, and 2.5s first-frame fallback',
      () {
        final topCmake = _readRepoFile('linux/CMakeLists.txt');
        final runnerCmake = _readRepoFile('linux/runner/CMakeLists.txt');
        expect(topCmake, contains(r'set(CMAKE_INSTALL_RPATH "$ORIGIN/lib")'));
        expect(
          runnerCmake,
          contains(
            r'target_link_libraries(${BINARY_NAME} PRIVATE ${CMAKE_DL_LIBS})',
          ),
        );
        expect(
          runnerCmake,
          contains(
            r'target_link_options(${BINARY_NAME} PRIVATE "-Wl,--disable-new-dtags")',
          ),
        );

        final mainSrc = _readRepoFile('linux/runner/main.cc');
        final strippedMain = _stripCppComments(mainSrc);
        expect(strippedMain, contains('#include <dlfcn.h>'));
        expect(
          strippedMain,
          contains('dlopen("libepoxy.so.0", RTLD_LAZY | RTLD_GLOBAL)'),
        );
        expect(
          strippedMain,
          contains('dlopen("libEGL.so.1", RTLD_LAZY | RTLD_LOCAL)'),
        );
        expect(strippedMain, contains('"eglChooseConfig"'));
        expect(strippedMain, contains('"eglQueryAPI"'));
        expect(strippedMain, contains('"epoxy_eglChooseConfig"'));
        expect(strippedMain, contains('EGL_NONE = 0x3038'));
        expect(strippedMain, contains('EGL_RENDERABLE_TYPE = 0x3040'));
        expect(strippedMain, contains('EGL_OPENGL_ES2_BIT = 0x0004'));
        expect(strippedMain, contains('EGL_OPENGL_BIT = 0x0008'));
        expect(strippedMain, contains('EGL_OPENGL_API = 0x30A2'));
        expect(strippedMain, contains('EGL_TRUE = 1'));
        expect(strippedMain, contains('std::vector<EGLint>'));
        expect(strippedMain, contains('memcpy('));
        expect(
          RegExp(
            r'static_assert\(\s*sizeof\([^)]+\)\s*==\s*sizeof\(void\*\)\s*,',
          ).hasMatch(strippedMain),
          isTrue,
          reason:
              'main.cc must use 2-arg C++14 static_assert checking function pointer size == sizeof(void*)',
        );
        expect(strippedMain.contains('reinterpret_cast'), isFalse);

        final mainFnIdx = strippedMain.indexOf('int main(');
        expect(mainFnIdx, greaterThanOrEqualTo(0));
        final mainFnBody = strippedMain.substring(mainFnIdx);
        final installIdx = mainFnBody.indexOf(
          'install_epoxy_egl_choose_config_shim()',
        );
        final newAppIdx = mainFnBody.indexOf('my_application_new()');
        final runAppIdx = mainFnBody.indexOf('g_application_run(');
        expect(installIdx, greaterThan(0));
        expect(newAppIdx, greaterThan(installIdx));
        expect(runAppIdx, greaterThan(newAppIdx));

        final appSrc = _readRepoFile('linux/runner/my_application.cc');
        final strippedApp = _stripCppComments(appSrc);
        expect(strippedApp, contains('"FLUTTER_LINUX_RENDERER"'));
        expect(strippedApp, contains('"software"'));
        expect(strippedApp, contains('"TALLYISLE_DISABLE_IMPELLER"'));
        expect(strippedApp, contains('g_ascii_strcasecmp'));
        expect(
          strippedApp,
          contains('fl_dart_project_set_enable_impeller(project, FALSE)'),
        );

        final activateIdx = strippedApp.indexOf('my_application_activate(');
        expect(activateIdx, greaterThanOrEqualTo(0));
        final activateEndIdx = strippedApp.indexOf(
          'my_application_local_command_line(',
          activateIdx,
        );
        expect(activateEndIdx, greaterThan(activateIdx));
        final activateBody = strippedApp.substring(activateIdx, activateEndIdx);

        final projectNewIdx = activateBody.indexOf('fl_dart_project_new()');
        final disableImpellerIdx = activateBody.indexOf(
          'fl_dart_project_set_enable_impeller(project, FALSE)',
        );
        final viewNewIdx = activateBody.indexOf('fl_view_new(project)');
        expect(projectNewIdx, greaterThan(0));
        expect(disableImpellerIdx, greaterThan(projectNewIdx));
        expect(viewNewIdx, greaterThan(disableImpellerIdx));

        expect(strippedApp, contains('guint first_frame_timeout_source_id;'));
        expect(
          strippedApp,
          contains('self->first_frame_timeout_source_id = 0;'),
        );
        expect(
          strippedApp,
          contains('cancel_pending_first_frame_timeout(MyApplication* self)'),
        );
        expect(strippedApp, contains('gtk_widget_queue_draw('));

        final deleteIdx = activateBody.indexOf('"delete-event"');
        final realizeIdx = activateBody.indexOf(
          'gtk_widget_realize(GTK_WIDGET(view))',
        );
        final timeoutScheduleIdx = activateBody.indexOf(
          'g_timeout_add(2500, first_frame_timeout_cb, self)',
        );
        expect(deleteIdx, greaterThan(0));
        expect(realizeIdx, greaterThan(deleteIdx));
        expect(timeoutScheduleIdx, greaterThan(realizeIdx));

        for (final handlerPattern in <RegExp>[
          RegExp(r'first_frame_cb\s*\([^)]*\)\s*\{([\s\S]*?)\}'),
          RegExp(r'window_destroy_cb\s*\([^)]*\)\s*\{([\s\S]*?)\}'),
          RegExp(r'my_application_shutdown\s*\([^)]*\)\s*\{([\s\S]*?)\}'),
          RegExp(r'my_application_dispose\s*\([^)]*\)\s*\{([\s\S]*?)\}'),
        ]) {
          final match = handlerPattern.firstMatch(strippedApp);
          expect(
            match,
            isNotNull,
            reason: 'Missing handler matching ${handlerPattern.pattern}',
          );
          expect(
            match!.group(1)!,
            contains('cancel_pending_first_frame_timeout(self)'),
            reason:
                '${handlerPattern.pattern} must cancel first_frame_timeout_source_id',
          );
        }
      },
    );

    test(
      'macOS MainFlutterWindow disables AppKit restorable conflict, clamps visibleFrame, and persists normal/zoomed/fullscreen state',
      () {
        final macSrc = _readRepoFile('macos/Runner/MainFlutterWindow.swift');

        expect(macSrc, contains('self.isRestorable = false'));
        expect(macSrc, contains('UserDefaults.standard'));
        expect(macSrc, contains('minContentWidth: CGFloat = 420'));
        expect(macSrc, contains('minContentHeight: CGFloat = 600'));
        expect(macSrc, contains('defaultContentWidth: CGFloat = 1280'));
        expect(macSrc, contains('defaultContentHeight: CGFloat = 800'));

        // Multi-monitor & menu bar clamping against NSScreen.screens visibleFrame.
        expect(macSrc, contains('NSScreen.screens'));
        expect(macSrc, contains('visibleFrame'));
        expect(macSrc, contains('visibleFrame.maxY'));

        // Zoom & async fullscreen restore + observer hooks + normal-frame guard.
        expect(macSrc, contains('self.zoom(nil)'));
        expect(macSrc, contains('DispatchQueue.main.async'));
        expect(macSrc, contains('self.toggleFullScreen(nil)'));
        expect(macSrc, contains('NSWindow.didResizeNotification'));
        expect(macSrc, contains('NSWindow.didMoveNotification'));
        expect(macSrc, contains('NSWindow.didEnterFullScreenNotification'));
        expect(macSrc, contains('NSWindow.didExitFullScreenNotification'));
        expect(macSrc, contains('NSWindow.willCloseNotification'));
        // Guard against nonexistent AppKit NSWindow notification members
        // (windowDidFailToEnter/ExitFullScreen are NSWindowDelegate-only).
        expect(
          macSrc.contains('didFailToEnterFullScreenNotification'),
          isFalse,
        );
        expect(macSrc.contains('didFailToExitFullScreenNotification'), isFalse);
        expect(
          macSrc,
          contains(
            '!self.styleMask.contains(.fullScreen) && !self.isMiniaturized && !self.isZoomed',
          ),
        );

        // Bilingual brand title invariants preserved.
        expect(macSrc, contains('Locale.preferredLanguages'));
        expect(macSrc, contains('"帐屿"'));
        expect(macSrc, contains('"TallyIsle"'));
      },
    );

    test(
      'Desktop single-instance, tallyisle:// deep-link bridges, default Linux Impeller disable & CI SHA256SUMS guards (A-06, A-11)',
      () {
        // 1. Windows: _HAS_EXCEPTIONS=0 clean across main.cpp & flutter_window.*,
        //    single-instance mutex + WM_COPYDATA + automation channel.
        final winMain = _readRepoFile('windows/runner/main.cpp');
        final winFlutterH = _readRepoFile('windows/runner/flutter_window.h');
        final winFlutterCpp = _readRepoFile(
          'windows/runner/flutter_window.cpp',
        );
        for (final entry in <String, String>{
          'main.cpp': _stripCppComments(winMain),
          'flutter_window.h': _stripCppComments(winFlutterH),
          'flutter_window.cpp': _stripCppComments(winFlutterCpp),
        }.entries) {
          for (final forbiddenPattern in <RegExp>[
            RegExp(r'\btry\b'),
            RegExp(r'\bcatch\b'),
            RegExp(r'\bthrow\b'),
            RegExp(r'\bstd::sto[a-z]+\b'),
            RegExp(r'\bstd::filesystem\b'),
          ]) {
            expect(
              forbiddenPattern.hasMatch(entry.value),
              isFalse,
              reason:
                  '${entry.key} must not match ${forbiddenPattern.pattern} under _HAS_EXCEPTIONS=0',
            );
          }
        }
        expect(winMain, contains(r'Local\\TallyIsle_SingleInstance_Mutex'));
        expect(winMain, contains('CreateMutexW'));
        expect(winMain, contains('ERROR_ALREADY_EXISTS'));
        expect(winMain, contains('WM_COPYDATA'));
        expect(winFlutterCpp, contains('"com.tallyisle/automation"'));
        expect(winFlutterCpp, contains('"peekPendingDeepLink"'));
        expect(winFlutterCpp, contains('"consumePendingDeepLink"'));
        expect(winFlutterCpp, contains('"onDeepLink"'));
        expect(winFlutterCpp, contains('WM_COPYDATA'));

        // 2. macOS: FlutterDeepLinkingEnabled=false & AppDelegate automation bridge,
        //    zero .tally CFBundleDocumentTypes.
        final macPlist = _readRepoFile('macos/Runner/Info.plist');
        final macDelegate = _readRepoFile('macos/Runner/AppDelegate.swift');
        expect(
          RegExp(
            r'<key>FlutterDeepLinkingEnabled</key>\s*<false/>',
          ).hasMatch(macPlist),
          isTrue,
        );
        expect(macPlist.contains('CFBundleDocumentTypes'), isFalse);
        expect(macPlist.contains('*.tally'), isFalse);
        expect(macPlist.contains('x-tallyisle-backup'), isFalse);
        expect(macDelegate, contains('"com.tallyisle/automation"'));
        expect(macDelegate, contains('"peekPendingDeepLink"'));
        expect(macDelegate, contains('"consumePendingDeepLink"'));
        expect(macDelegate, contains('"onDeepLink"'));
        expect(
          macDelegate,
          contains('func application(_ application: NSApplication, open urls:'),
        );
        expect(macDelegate, contains('func attachChannelsIfNeeded('));
        final macMainWindow = _readRepoFile(
          'macos/Runner/MainFlutterWindow.swift',
        );
        expect(macMainWindow, contains('attachChannelsIfNeeded('));

        // 3. Linux: Impeller disabled by default unless TALLYISLE_DISABLE_IMPELLER=0/false,
        //    G_APPLICATION_HANDLES_OPEN + my_application_open + StartupWMClass=com.tallyisle.app.
        final linuxApp = _stripCppComments(
          _readRepoFile('linux/runner/my_application.cc'),
        );
        final shouldDisableMatch = RegExp(
          r'gboolean\s+should_disable_impeller\s*\(\s*\)\s*\{([\s\S]*?)\n\}',
        ).firstMatch(linuxApp);
        expect(shouldDisableMatch, isNotNull);
        final shouldDisableBody = shouldDisableMatch!.group(1)!;
        expect(shouldDisableBody, contains('"0"'));
        expect(shouldDisableBody, contains('"false"'));
        expect(
          RegExp(r'return\s+TRUE\s*;\s*$').hasMatch(shouldDisableBody.trim()),
          isTrue,
          reason:
              'should_disable_impeller() must default to returning TRUE on Linux GTK3',
        );
        expect(linuxApp, contains('G_APPLICATION_HANDLES_OPEN'));
        expect(linuxApp, contains('G_APPLICATION_CLASS(klass)->open ='));
        expect(linuxApp, contains('"com.tallyisle/automation"'));
        expect(linuxApp, contains('"peekPendingDeepLink"'));
        expect(linuxApp, contains('"consumePendingDeepLink"'));
        expect(linuxApp, contains('"onDeepLink"'));

        // 4. Dual CI SHA256SUMS.txt clobber verification, release-meta download guard & exact 25-entry gate.
        for (final wf in const <String>[
          '.github/workflows/build.yml',
          '.github/workflows/build-ohos.yml',
        ]) {
          final yml = _readRepoFile(wf);
          expect(yml, contains('VERIFY_SUMS='));
          expect(yml, contains('RELEASE_META='));
          expect(yml, contains('companion_pending_sums'));
          expect(yml, contains('Concurrent SHA256SUMS.txt clobber detected'));
          expect(
            yml,
            contains(
              'All 25 binary SHA-256 entries verified in SHA256SUMS.txt',
            ),
          );
          expect(yml, contains('len(lines) == 25 and len(parsed) == 25'));
        }
      },
    );

    test(
      'Six-platform reminder & speech native bridge wiring guards: _HAS_EXCEPTIONS=0, CMakeLists, main.cc --fire-due-reminders, Xcode project.pbxproj & macOS entitlements',
      () {
        // 1. Windows: reminder_bridge.* and speech_bridge.* must be 100% _HAS_EXCEPTIONS=0 safe,
        //    listed in windows/runner/CMakeLists.txt with Win32/WinRT libs, and attached/detached in FlutterWindow.
        final winReminderH = _readRepoFile('windows/runner/reminder_bridge.h');
        final winReminderCpp = _readRepoFile(
          'windows/runner/reminder_bridge.cpp',
        );
        final winSpeechH = _readRepoFile('windows/runner/speech_bridge.h');
        final winSpeechCpp = _readRepoFile('windows/runner/speech_bridge.cpp');
        for (final entry in <String, String>{
          'reminder_bridge.h': _stripCppComments(winReminderH),
          'reminder_bridge.cpp': _stripCppComments(winReminderCpp),
          'speech_bridge.h': _stripCppComments(winSpeechH),
          'speech_bridge.cpp': _stripCppComments(winSpeechCpp),
        }.entries) {
          for (final forbiddenPattern in <RegExp>[
            RegExp(r'\btry\b'),
            RegExp(r'\bcatch\b'),
            RegExp(r'\bthrow\b'),
            RegExp(r'\bstd::sto[a-z]+\b'),
            RegExp(r'\bstd::filesystem\b'),
          ]) {
            expect(
              forbiddenPattern.hasMatch(entry.value),
              isFalse,
              reason:
                  '${entry.key} must not match ${forbiddenPattern.pattern} under _HAS_EXCEPTIONS=0',
            );
          }
        }

        final winRunnerCmake = _readRepoFile('windows/runner/CMakeLists.txt');
        for (final token in const <String>[
          '"reminder_bridge.cpp"',
          '"speech_bridge.cpp"',
          '"runtimeobject.lib"',
          '"advapi32.lib"',
          '"ole32.lib"',
          '"winmm.lib"',
        ]) {
          expect(
            winRunnerCmake,
            contains(token),
            reason: 'windows/runner/CMakeLists.txt must contain $token',
          );
        }
        final winFlutterCpp = _stripCppComments(
          _readRepoFile('windows/runner/flutter_window.cpp'),
        );
        expect(winFlutterCpp, contains('reminder_bridge_.Attach('));
        expect(winFlutterCpp, contains('speech_bridge_.Attach('));
        expect(winFlutterCpp, contains('speech_bridge_.Detach()'));
        expect(winFlutterCpp, contains('reminder_bridge_.Detach()'));

        // Guard <windows.h> include order before <roapi.h>/<shellapi.h> and WinRT IScheduledToastNotification2 usage.
        final winReminderStripped = _stripCppComments(winReminderCpp);
        final winHIdx = winReminderStripped.indexOf('#include <windows.h>');
        final roapiIdx = winReminderStripped.indexOf('#include <roapi.h>');
        final shellapiIdx = winReminderStripped.indexOf(
          '#include <shellapi.h>',
        );
        expect(winHIdx, greaterThan(0));
        expect(roapiIdx, greaterThan(winHIdx));
        expect(shellapiIdx, greaterThan(winHIdx));
        expect(winReminderStripped, contains('IScheduledToastNotification2'));
        expect(winReminderStripped, contains('item2->get_Group('));
        expect(winReminderStripped, contains('toast2->put_Group('));
        expect(winReminderStripped.contains('item->get_Group('), isFalse);
        expect(winReminderStripped.contains('toast->put_Group('), isFalse);

        // 2. Linux: reminder_bridge.cc & speech_bridge.cc in CMakeLists.txt,
        //    --fire-due-reminders handled at top of main() before shim, and bridges wired/freed in my_application.cc.
        final linuxRunnerCmake = _readRepoFile('linux/runner/CMakeLists.txt');
        expect(linuxRunnerCmake, contains('"reminder_bridge.cc"'));
        expect(linuxRunnerCmake, contains('"speech_bridge.cc"'));

        final linuxMain = _stripCppComments(
          _readRepoFile('linux/runner/main.cc'),
        );
        final mainFnBody = linuxMain.substring(linuxMain.indexOf('int main('));
        final fireIdx = mainFnBody.indexOf('"--fire-due-reminders"');
        final callFireIdx = mainFnBody.indexOf(
          'tallyisle_fire_due_reminders()',
        );
        final installShimIdx = mainFnBody.indexOf(
          'install_epoxy_egl_choose_config_shim()',
        );
        expect(fireIdx, greaterThan(0));
        expect(callFireIdx, greaterThan(fireIdx));
        expect(installShimIdx, greaterThan(callFireIdx));

        final linuxApp = _stripCppComments(
          _readRepoFile('linux/runner/my_application.cc'),
        );
        expect(linuxApp, contains('tallyisle_reminder_bridge_new('));
        expect(linuxApp, contains('tallyisle_reminder_bridge_free'));
        expect(linuxApp, contains('speech_bridge_new('));
        expect(linuxApp, contains('speech_bridge_free'));

        // Guard -Werror=unused-result under -O3 on GLib / POSIX atomic file writes.
        final linuxReminderCc = _stripCppComments(
          _readRepoFile('linux/runner/reminder_bridge.cc'),
        );
        expect(linuxReminderCc, contains('g_mkstemp_full(tmp_path,'));
        expect(
          linuxReminderCc,
          contains('write_all_and_sync_fd(tmp_fd, raw_data, raw_len)'),
        );
        expect(linuxReminderCc, contains('g_chmod(tmp_path, 0600) != 0'));
        expect(linuxReminderCc, contains('g_rename(tmp_path, path) != 0'));
        expect(linuxReminderCc, contains('!g_file_set_contents(service_path,'));
        final linuxSpeechCc = _stripCppComments(
          _readRepoFile('linux/runner/speech_bridge.cc'),
        );
        expect(
          linuxSpeechCc,
          contains('!fl_method_call_respond(method_call, response, &error)'),
        );
        // Guard against LP64 gint64 (long) vs long long (LL) deduction failure
        // in untemplated std::min / std::max calls.
        for (final ccSrc in <String>[linuxReminderCc, linuxSpeechCc]) {
          expect(
            RegExp(r'std::(?:min|max)\s*\([^;]*\d+LL\b').hasMatch(ccSrc),
            isFalse,
            reason:
                'Untemplated std::min/max with LL literal fails on Linux LP64 where gint64 is long',
          );
        }

        // 3. iOS & macOS: Info.plist usage descriptions, macOS audio-input entitlements,
        //    AppDelegate attachments, and 4-section Xcode project.pbxproj registration.
        final iosPlist = _readRepoFile('ios/Runner/Info.plist');
        expect(iosPlist, contains('<key>NSMicrophoneUsageDescription</key>'));
        expect(
          iosPlist,
          contains('<key>NSSpeechRecognitionUsageDescription</key>'),
        );
        final iosDelegate = _readRepoFile('ios/Runner/AppDelegate.swift');
        expect(
          RegExp(
            r'ReminderBridge\.shared\.attach\(',
          ).allMatches(iosDelegate).length,
          greaterThanOrEqualTo(2),
        );
        expect(
          RegExp(
            r'SpeechBridge\.shared\.attach\(',
          ).allMatches(iosDelegate).length,
          greaterThanOrEqualTo(2),
        );
        expect(iosDelegate, contains('_ = ReminderBridge.shared'));
        final iosSceneDelegate = _readRepoFile(
          'ios/Runner/SceneDelegate.swift',
        );
        expect(
          iosSceneDelegate,
          contains('ReminderBridge.shared.attachIfNeeded('),
        );
        expect(
          iosSceneDelegate,
          contains('SpeechBridge.shared.attachIfNeeded('),
        );

        final macPlist = _readRepoFile('macos/Runner/Info.plist');
        expect(macPlist, contains('<key>NSMicrophoneUsageDescription</key>'));
        for (final entPath in const <String>[
          'macos/Runner/DebugProfile.entitlements',
          'macos/Runner/Release.entitlements',
        ]) {
          final ent = _readRepoFile(entPath);
          expect(
            RegExp(
              r'<key>com\.apple\.security\.device\.audio-input</key>\s*<true/>',
            ).hasMatch(ent),
            isTrue,
            reason:
                '$entPath must enable com.apple.security.device.audio-input',
          );
        }
        final macDelegate = _readRepoFile('macos/Runner/AppDelegate.swift');
        expect(macDelegate, contains('ReminderBridge.shared.attach('));
        expect(macDelegate, contains('SpeechBridge.shared.attach('));
        expect(
          RegExp(r'_ = ReminderBridge\.shared').allMatches(macDelegate).length,
          greaterThanOrEqualTo(2),
          reason:
              'macOS AppDelegate must register ReminderBridge.shared delegate in init() and applicationWillFinishLaunching',
        );
        for (final swiftPath in const <String>[
          'macos/Runner/ReminderBridge.swift',
          'ios/Runner/ReminderBridge.swift',
        ]) {
          final swiftSrc = _readRepoFile(swiftPath);
          expect(
            swiftSrc,
            contains('com.tallyisle.reminder.pendingLaunchRoute'),
          );
          expect(swiftSrc, contains('sanitizeExternalLaunchRoute('));
          expect(swiftSrc, contains('FlutterMethodNotImplemented'));
        }

        for (final pbxPath in const <String>[
          'ios/Runner.xcodeproj/project.pbxproj',
          'macos/Runner.xcodeproj/project.pbxproj',
        ]) {
          final pbx = _readRepoFile(pbxPath);
          for (final section in const <String>[
            'PBXBuildFile',
            'PBXFileReference',
            'PBXGroup',
            'PBXSourcesBuildPhase',
          ]) {
            final blockMatch = RegExp(
              'Begin $section section \\*/([\\s\\S]*?)/\\* End $section section',
            ).firstMatch(pbx);
            expect(
              blockMatch,
              isNotNull,
              reason: '$pbxPath missing $section section',
            );
            final block = blockMatch!.group(1)!;
            expect(
              block,
              contains('ReminderBridge.swift'),
              reason: '$pbxPath $section missing ReminderBridge.swift',
            );
            expect(
              block,
              contains('SpeechBridge.swift'),
              reason: '$pbxPath $section missing SpeechBridge.swift',
            );
          }
        }

        // 4. Android: AndroidManifest.xml RECORD_AUDIO + RecognitionService query & MainActivity wiring.
        final androidManifest = _readRepoFile(
          'android/app/src/main/AndroidManifest.xml',
        );
        expect(androidManifest, contains('android.permission.RECORD_AUDIO'));
        expect(androidManifest, contains('android.speech.RecognitionService'));
        final mainActivityKt = _readRepoFile(
          'android/app/src/main/kotlin/com/tallyisle/app/MainActivity.kt',
        );
        expect(
          mainActivityKt,
          contains('ReminderNativeScheduler.handleCommonMethodCall('),
        );
        expect(mainActivityKt, contains('SpeechBridge('));
        expect(
          mainActivityKt,
          contains('speechBridge?.onRequestPermissionsResult('),
        );
        final a11yServiceKt = _readRepoFile(
          'android/app/src/main/kotlin/com/tallyisle/app/AutoBillAccessibilityService.kt',
        );
        expect(
          a11yServiceKt,
          contains('AutoBillNativeInbox.matchesCustomRegexOnly('),
        );
        expect(
          a11yServiceKt.contains('config.customRegexRules.isEmpty()'),
          isFalse,
        );

        // 5. Release CI workflows: checkout-less site-dispatch step must set GH_REPO
        //    so `gh release download` resolves the repository when all 26 assets exist.
        for (final wfPath in const <String>[
          '.github/workflows/build.yml',
          '.github/workflows/build-ohos.yml',
        ]) {
          final wf = _readRepoFile(wfPath);
          expect(
            RegExp(
              r'name:\s*Notify tallyisle-site when all 25 release binaries are ready\s*'
              r'env:\s*'
              r'GH_TOKEN:\s*\$\{\{\s*github\.token\s*\}\}\s*'
              r'GH_REPO:\s*\$\{\{\s*github\.repository\s*\}\}',
            ).hasMatch(wf),
            isTrue,
            reason:
                '$wfPath Notify tallyisle-site step must export GH_REPO in env',
          );
        }

        // 6. [P2-1 / P2-2 / P2-6 / Linux Hardening]:
        //    - Android ReminderScheduler uses VISIBILITY_PRIVATE and MainActivity whitelists launch routes;
        //    - Linux `reminder_bridge.cc` checks APPIMAGE + SNAP, escapes `% -> %%` for systemd,
        //      and atomically writes `reminders_linux.ini` with `0600` permissions.
        final reminderSchedulerKt = _readRepoFile(
          'android/app/src/main/kotlin/com/tallyisle/app/ReminderScheduler.kt',
        );
        expect(
          reminderSchedulerKt,
          contains('.setVisibility(Notification.VISIBILITY_PRIVATE)'),
        );
        expect(
          reminderSchedulerKt.contains('Notification.VISIBILITY_PUBLIC'),
          isFalse,
        );
        expect(
          mainActivityKt,
          contains('override fun getInitialRoute(): String = "/"'),
        );
        expect(mainActivityKt, contains('sanitizeExternalLaunchRoute('));

        final macosReminderSwift = _readRepoFile(
          'macos/Runner/ReminderBridge.swift',
        );
        expect(
          macosReminderSwift,
          contains('NSApp.windows.first(where: { \$0 is MainFlutterWindow })'),
        );
        expect(
          macosReminderSwift,
          contains('"/automation/auto-bill?tab=drafts"'),
        );
        expect(
          _readRepoFile('ios/Runner/ReminderBridge.swift'),
          contains('"/automation/auto-bill?tab=drafts"'),
        );
        expect(mainActivityKt, contains('"/automation/auto-bill?tab=drafts"'));

        final reminderCc = _stripCppComments(
          _readRepoFile('linux/runner/reminder_bridge.cc'),
        );
        expect(reminderCc, contains('#include <glib/gstdio.h>'));
        expect(reminderCc, contains('#include <sys/stat.h>'));
        expect(reminderCc, contains('fchmod(fd, 0600)'));
        expect(reminderCc, contains('g_chmod(path, 0600);'));
        expect(reminderCc, contains('g_getenv("APPIMAGE")'));
        expect(reminderCc, contains('is_proc_exe_in_appimage_mount('));
        expect(reminderCc, contains('g_getenv("SNAP")'));
        expect(reminderCc, contains('escaped.append("%%")'));

        if (Platform.isLinux) {
          final whichGpp = Process.runSync('which', const <String>['g++']);
          if (whichGpp.exitCode == 0) {
            final tempDir = Directory.systemTemp.createTempSync(
              'tallyisle_linux_reminder_cpp_',
            );
            addTearDown(() => tempDir.deleteSync(recursive: true));

            final mountStart = reminderCc.indexOf(
              'bool is_proc_exe_in_appimage_mount(',
            );
            final mountEnd = reminderCc.indexOf(
              'gchar* resolve_self_executable_path(',
              mountStart,
            );
            final escapeStart = reminderCc.indexOf(
              'std::string escape_systemd_exec_path(',
            );
            final escapeEnd = reminderCc.indexOf(
              'void run_subprocess_argv(',
              escapeStart,
            );
            final writeStart = reminderCc.indexOf(
              'bool write_all_and_sync_fd(',
            );
            final writeEnd = reminderCc.indexOf(
              'void save_persisted_entries(',
              writeStart,
            );
            expect(mountStart, greaterThan(0));
            expect(escapeStart, greaterThan(0));
            expect(writeStart, greaterThan(0));

            final harnessCpp = File('${tempDir.path}/harness.cc')
              ..writeAsStringSync('''
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cstdio>
#include <cstring>
#include <string>

using gchar = char;
using gint = int;
using gsize = size_t;

${reminderCc.substring(writeStart, writeEnd)}
${reminderCc.substring(mountStart, mountEnd)}
${reminderCc.substring(escapeStart, escapeEnd)}

int main(int argc, char** argv) {
  if (argc < 3) return 2;
  if (!is_proc_exe_in_appimage_mount(
          "/tmp/.mount_TallyIabc/usr/opt/tallyisle/tallyisle",
          "/tmp/.mount_TallyIabc")) {
    return 10;
  }
  if (!is_proc_exe_in_appimage_mount(
          "/private/tmp/appimage_extracted_42/usr/opt/tallyisle/tallyisle",
          "/tmp/appimage_extracted_42")) {
    return 11;
  }
  if (is_proc_exe_in_appimage_mount(
          "/opt/tallyisle/tallyisle",
          "/tmp/.mount_WezTerm999")) {
    return 12;
  }
  if (is_proc_exe_in_appimage_mount(
          "/usr/bin/tallyisle",
          nullptr)) {
    return 13;
  }
  const std::string escaped = escape_systemd_exec_path(argv[1]);
  const std::string out_path = argv[2];
  const int fd = open(out_path.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0644);
  if (fd < 0) return 3;
  const bool ok = write_all_and_sync_fd(fd, escaped.c_str(), escaped.size());
  if (close(fd) != 0 || !ok) return 4;
  return 0;
}
''');
            final binPath = '${tempDir.path}/harness';
            final compileRes = Process.runSync('g++', <String>[
              '-std=c++14',
              '-O3',
              '-D_FORTIFY_SOURCE=2',
              '-Wall',
              '-Wextra',
              '-Werror',
              harnessCpp.path,
              '-o',
              binPath,
            ]);
            expect(
              compileRes.exitCode,
              0,
              reason: 'g++ -Wall -Werror -O3 failed:\n${compileRes.stderr}',
            );

            final weirdDir = Directory(
              '${tempDir.path}/AppImage Dir 100%u \${HOME} (帐屿)',
            )..createSync(recursive: true);
            final fakeAppImage = File('${weirdDir.path}/TallyIsle.AppImage')
              ..writeAsStringSync('#!/bin/sh\nexit 0\n');
            Process.runSync('chmod', <String>['0755', fakeAppImage.path]);

            final escapedOutPath = '${tempDir.path}/escaped.txt';
            final runRes = Process.runSync(binPath, <String>[
              fakeAppImage.path,
              escapedOutPath,
            ]);
            expect(runRes.exitCode, 0);
            final statMode = File(escapedOutPath).statSync().mode & 0x1ff;
            expect(statMode, 0x180, reason: 'Expected 0600 file permissions');
            final escapedExec = File(escapedOutPath).readAsStringSync();
            expect(escapedExec, contains('100%%u'));
            expect(escapedExec.contains(r'\$'), isFalse);

            final whichSystemdAnalyze = Process.runSync('which', const <String>[
              'systemd-analyze',
            ]);
            if (whichSystemdAnalyze.exitCode == 0) {
              final svcFile = File('${tempDir.path}/tallyisle-test.service')
                ..writeAsStringSync(
                  '[Unit]\n'
                  'Description=TallyIsle Test\n\n'
                  '[Service]\n'
                  'Type=oneshot\n'
                  'ExecStart=$escapedExec --fire-due-reminders\n',
                );
              final verifyRes = Process.runSync('systemd-analyze', <String>[
                'verify',
                svcFile.path,
              ]);
              expect(
                verifyRes.exitCode,
                0,
                reason:
                    'systemd-analyze verify failed for $escapedExec:\n${verifyRes.stderr}',
              );
            }
          }
        }
      },
    );

    test(
      'iOS & macOS LocalAuthentication BiometricBridge guards: Info.plist Face ID usage description, Swift 5 API signatures, main-thread FlutterResult, focus protection, and Xcode pbxproj registration',
      () {
        // 1. iOS Info.plist + localized InfoPlist.strings must declare NSFaceIDUsageDescription.
        final iosPlist = _readRepoFile('ios/Runner/Info.plist');
        expect(iosPlist, contains('<key>NSFaceIDUsageDescription</key>'));
        for (final lang in const <String>['en', 'zh-Hans', 'zh-Hant']) {
          final plistStrings = _readRepoFile(
            'ios/Runner/$lang.lproj/InfoPlist.strings',
          );
          expect(
            plistStrings,
            contains('"NSFaceIDUsageDescription" = "'),
            reason:
                'ios/Runner/$lang.lproj/InfoPlist.strings missing NSFaceIDUsageDescription',
          );
        }

        // 2. Swift LocalAuthentication API signatures, main-thread callback, and focus protection.
        final iosBio = _readRepoFile('ios/Runner/BiometricBridge.swift');
        final macBio = _readRepoFile('macos/Runner/BiometricBridge.swift');
        final iosBioStripped = _stripCppComments(iosBio);
        final macBioStripped = _stripCppComments(macBio);

        for (final entry in <String, String>{
          'ios/Runner/BiometricBridge.swift': iosBioStripped,
          'macos/Runner/BiometricBridge.swift': macBioStripped,
        }.entries) {
          final src = entry.value;
          expect(src, contains('import LocalAuthentication'));
          expect(src, contains('"com.tallyisle/biometrics"'));
          expect(src, contains('case "checkAvailability":'));
          expect(src, contains('case "authenticate":'));
          expect(src, contains('case "cancelAuthentication":'));
          expect(src, contains('FlutterMethodNotImplemented'));

          // LAContext.canEvaluatePolicy bridges with NSErrorPointer (NS_SWIFT_NOTHROW), never `try`.
          expect(
            RegExp(r'try\s+[A-Za-z0-9_.]*canEvaluatePolicy').hasMatch(src),
            isFalse,
            reason:
                '${entry.key} must not call canEvaluatePolicy with `try` (NS_SWIFT_NOTHROW)',
          );
          expect(src, contains('.deviceOwnerAuthenticationWithBiometrics'));
          expect(src, contains('.deviceOwnerAuthentication,'));
          expect(src, contains('error: &'));
          expect(src, contains('context.evaluatePolicy('));
          expect(src, contains('context.invalidate()'));
          expect(src, contains('context.localizedCancelTitle = negativeText'));
          expect(src, contains('context.localizedFallbackTitle = ""'));
          expect(src, contains('DispatchQueue.main.async'));
          expect(src, contains('Thread.isMainThread'));

          // System Face ID / Touch ID / SecurityAgent prompts trigger transient resign-active
          // notifications; native bridges must NEVER cancel LAContext on resign-active!
          expect(src.contains('willResignActiveNotification'), isFalse);
          expect(src.contains('didResignActiveNotification'), isFalse);
          expect(src.contains('willDeactivateNotification'), isFalse);
        }

        // iOS bridge must NOT reference macOS-only LAError.Code enum members (API_UNAVAILABLE(ios)).
        for (final macOnlySymbol in const <String>[
          'watchNotAvailable',
          'biometryNotPaired',
          'biometryDisconnected',
          'invalidDimensions',
          'touchIDNotAvailable',
          'touchIDNotEnrolled',
          'touchIDLockout',
        ]) {
          expect(
            iosBioStripped.contains('.$macOnlySymbol'),
            isFalse,
            reason:
                'ios/Runner/BiometricBridge.swift must not use macOS-only or deprecated LAError symbol .$macOnlySymbol',
          );
          expect(
            macBioStripped.contains('.$macOnlySymbol'),
            isFalse,
            reason:
                'macos/Runner/BiometricBridge.swift must avoid SDK-fragile/deprecated LAError symbol .$macOnlySymbol',
          );
        }

        // True background / sleep lifecycle cleanup hooks on each Apple OS:
        expect(
          iosBioStripped,
          contains('UIApplication.didEnterBackgroundNotification'),
        );
        expect(
          iosBioStripped.contains('@unknown default'),
          isFalse,
          reason:
              'ios/Runner/BiometricBridge.swift must use plain default on LABiometryType switches to avoid Xcode 15.2+/16 .opticID non-exhaustive diagnostics',
        );
        expect(
          iosBioStripped,
          contains('self.attachedMessenger !== (messenger as AnyObject)'),
        );
        expect(macBioStripped, contains('NSWorkspace.willSleepNotification'));
        expect(
          macBioStripped,
          contains('NSWorkspace.screensDidSleepNotification'),
        );
        expect(
          macBioStripped,
          contains('NSWorkspace.sessionDidResignActiveNotification'),
        );
        expect(
          macBioStripped,
          contains('NSWorkspace.shared.notificationCenter'),
        );
        expect(macBioStripped, contains('NSApplication.didHideNotification'));
        expect(macBioStripped, contains('NSWindow.didMiniaturizeNotification'));
        expect(
          macBioStripped,
          contains('notification.object is MainFlutterWindow'),
        );
        expect(
          RegExp(
            r'case\s+\.biometryNotAvailable:\s+if\s+biometryType\s*==\s*\.none',
          ).hasMatch(macBioStripped),
          isTrue,
          reason:
              'macos/Runner/BiometricBridge.swift must distinguish MacBook closed-clamshell (.touchID -> temporarilyUnavailable) from Macs without Touch ID (.none -> noHardware)',
        );

        // 3. AppDelegate & SceneDelegate wiring + Xcode 4-section pbxproj registration & unique IDs.
        final iosDelegate = _stripCppComments(
          _readRepoFile('ios/Runner/AppDelegate.swift'),
        );
        expect(
          RegExp(
            r'BiometricBridge\.shared\.attach\(',
          ).allMatches(iosDelegate).length,
          greaterThanOrEqualTo(2),
        );
        final iosScene = _stripCppComments(
          _readRepoFile('ios/Runner/SceneDelegate.swift'),
        );
        expect(iosScene, contains('BiometricBridge.shared.attachIfNeeded('));

        final macDelegate = _stripCppComments(
          _readRepoFile('macos/Runner/AppDelegate.swift'),
        );
        expect(macDelegate, contains('BiometricBridge.shared.attach('));
        expect(macDelegate, contains('BiometricBridge.shared.detach()'));

        for (final pbxPath in const <String>[
          'ios/Runner.xcodeproj/project.pbxproj',
          'macos/Runner.xcodeproj/project.pbxproj',
        ]) {
          final pbx = _readRepoFile(pbxPath);
          for (final section in const <String>[
            'PBXBuildFile',
            'PBXFileReference',
            'PBXGroup',
            'PBXSourcesBuildPhase',
          ]) {
            final blockMatch = RegExp(
              'Begin $section section \\*/([\\s\\S]*?)/\\* End $section section',
            ).firstMatch(pbx);
            expect(
              blockMatch,
              isNotNull,
              reason: '$pbxPath missing $section section',
            );
            expect(
              blockMatch!.group(1)!,
              contains('BiometricBridge.swift'),
              reason: '$pbxPath $section missing BiometricBridge.swift',
            );
          }

          // Verify every top-level 24-hex object definition ID in pbxproj is unique.
          final definedIds = <String>{};
          for (final m in RegExp(
            r'^\t\t([0-9A-F]{24})\b[^\n]*=\s*\{',
            multiLine: true,
          ).allMatches(pbx)) {
            final id = m.group(1)!;
            expect(
              definedIds.add(id),
              isTrue,
              reason: 'Duplicate 24-hex object UUID $id in $pbxPath',
            );
          }
          expect(definedIds, isNotEmpty);
        }
      },
    );
  });
}
