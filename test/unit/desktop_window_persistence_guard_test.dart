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

    test(
      'Windows Hello & Linux fprintd native BiometricBridge guards: _HAS_EXCEPTIONS=0, include order, HWND interop, async GDBus state machine, and g++ -Wall -Wextra -Werror -O3 verification',
      () {
        // 1. Windows Hello WinRT ABI C++ bridge (`windows/runner/biometric_bridge.{h,cpp}`):
        //    strictly `_HAS_EXCEPTIONS=0` & `/W4 /WX` safe, exact header order, HWND interop,
        //    agile completion marshaling, and minimize/suspend/endsession cancellation.
        final winBioH = _readRepoFile('windows/runner/biometric_bridge.h');
        final winBioCpp = _readRepoFile('windows/runner/biometric_bridge.cpp');
        final winBioHStripped = _stripCppComments(winBioH);
        final winBioCppStripped = _stripCppComments(winBioCpp);

        for (final entry in <String, String>{
          'biometric_bridge.h': winBioHStripped,
          'biometric_bridge.cpp': winBioCppStripped,
        }.entries) {
          for (final forbiddenPattern in <RegExp>[
            RegExp(r'\btry\b'),
            RegExp(r'\bcatch\b'),
            RegExp(r'\bthrow\b'),
            RegExp(r'\bstd::sto[a-z]+\b'),
            RegExp(r'\bstd::filesystem\b'),
            RegExp(r'#include\s*<winrt/'),
            RegExp(r'\bwinrt::'),
          ]) {
            expect(
              forbiddenPattern.hasMatch(entry.value),
              isFalse,
              reason:
                  '${entry.key} must not match ${forbiddenPattern.pattern} under _HAS_EXCEPTIONS=0',
            );
          }
        }

        // Exact `<windows.h>` include precedence before WinRT / WRL headers.
        final winHeaderIdx = winBioCppStripped.indexOf('#include <windows.h>');
        expect(winHeaderIdx, greaterThan(0));
        for (final subsequentHeader in const <String>[
          '#include <roapi.h>',
          '#include <winstring.h>',
          '#include <windows.security.credentials.ui.h>',
          '#include <userconsentverifierinterop.h>',
          '#include <wrl/client.h>',
        ]) {
          final idx = winBioCppStripped.indexOf(subsequentHeader);
          expect(
            idx,
            greaterThan(winHeaderIdx),
            reason:
                '$subsequentHeader must appear after #include <windows.h> in biometric_bridge.cpp',
          );
        }

        for (final requiredToken in const <String>[
          '"com.tallyisle/biometrics"',
          'RuntimeClass_Windows_Security_Credentials_UI_UserConsentVerifier',
          'IUserConsentVerifierStatics',
          'CheckAvailabilityAsync',
          'IUserConsentVerifierInterop',
          'RequestVerificationForWindowAsync',
          'RequestVerificationAsync',
          'UserConsentVerifierAvailability_Available',
          'UserConsentVerifierAvailability_NotConfiguredForUser',
          'UserConsentVerifierAvailability_DeviceBusy',
          'UserConsentVerifierAvailability_DeviceNotPresent',
          'UserConsentVerifierAvailability_DisabledByPolicy',
          'UserConsentVerificationResult_Verified',
          'UserConsentVerificationResult_Canceled',
          'UserConsentVerificationResult_RetriesExhausted',
          'IAgileObject',
          'HWND_MESSAGE',
          'PostMessageW',
          'SIZE_MINIMIZED',
          'PBT_APMSUSPEND',
          'WM_ENDSESSION',
        ]) {
          expect(
            winBioCppStripped,
            contains(requiredToken),
            reason:
                'windows/runner/biometric_bridge.cpp missing $requiredToken',
          );
        }
        // Must NEVER cancel on transient CredentialUIBroker focus transfer.
        expect(winBioCppStripped.contains('WM_ACTIVATE'), isFalse);
        expect(winBioCppStripped.contains('WM_KILLFOCUS'), isFalse);

        final winCmake = _readRepoFile('windows/runner/CMakeLists.txt');
        expect(winCmake, contains('"biometric_bridge.cpp"'));
        expect(winCmake, contains('"runtimeobject.lib"'));

        final winFlutterH = _stripCppComments(
          _readRepoFile('windows/runner/flutter_window.h'),
        );
        final winFlutterCpp = _stripCppComments(
          _readRepoFile('windows/runner/flutter_window.cpp'),
        );
        expect(winFlutterH, contains('#include "biometric_bridge.h"'));
        expect(
          winFlutterCpp,
          contains(
            'biometric_bridge_.Attach(flutter_controller_->engine()->messenger()',
          ),
        );
        expect(
          winFlutterCpp,
          contains('biometric_bridge_.HandleWindowMessage('),
        );
        final detachIdx = winFlutterCpp.indexOf('biometric_bridge_.Detach()');
        final destroyCtrlIdx = winFlutterCpp.indexOf(
          'flutter_controller_ = nullptr',
        );
        expect(detachIdx, greaterThan(0));
        expect(
          destroyCtrlIdx,
          greaterThan(detachIdx),
          reason:
              'biometric_bridge_.Detach() must run before flutter_controller_ = nullptr',
        );

        // 2. Linux fprintd GDBus C++ bridge (`linux/runner/biometric_bridge.{h,cc}`):
        //    pure async GDBus, zero main-thread blocking, `-Wall -Werror -O3` clean.
        final linuxBioH = _stripCppComments(
          _readRepoFile('linux/runner/biometric_bridge.h'),
        );
        final linuxBioCc = _stripCppComments(
          _readRepoFile('linux/runner/biometric_bridge.cc'),
        );
        expect(linuxBioH, contains('biometric_bridge_new('));
        expect(linuxBioH, contains('biometric_bridge_free('));

        for (final requiredToken in const <String>[
          '"com.tallyisle/biometrics"',
          '"net.reactivated.Fprint"',
          '"/net/reactivated/Fprint/Manager"',
          '"net.reactivated.Fprint.Manager"',
          '"net.reactivated.Fprint.Device"',
          '"GetDefaultDevice"',
          '"ListEnrolledFingers"',
          '"NoEnrolledPrints"',
          '"Claim"',
          '"AlreadyInUse"',
          '"VerifyStatus"',
          '"VerifyStart"',
          '"any"',
          '"VerifyStop"',
          '"Release"',
          '"verify-match"',
          '"verify-no-match"',
          '"verify-retry-scan"',
          '"verify-swipe-too-short"',
          '"verify-finger-not-centered"',
          '"verify-remove-and-retry"',
          'G_BUS_TYPE_SYSTEM',
          'g_bus_get(',
          'g_dbus_connection_call(',
          'g_dbus_connection_signal_subscribe(',
          'g_dbus_connection_signal_unsubscribe(',
          'g_timeout_add_seconds(',
          'GDK_WINDOW_STATE_ICONIFIED',
          '!fl_method_call_respond(method_call, response, &error)',
        ]) {
          expect(
            linuxBioCc,
            contains(requiredToken),
            reason: 'linux/runner/biometric_bridge.cc missing $requiredToken',
          );
        }

        // Zero blocking D-Bus calls on GTK main thread and zero LP64 std::min/max LL bugs.
        for (final forbiddenSync in const <String>[
          'g_bus_get_sync',
          'g_dbus_connection_call_sync',
          'g_dbus_proxy_new_sync',
          'g_dbus_proxy_new_for_bus_sync',
        ]) {
          expect(
            linuxBioCc.contains(forbiddenSync),
            isFalse,
            reason: 'biometric_bridge.cc must not call blocking $forbiddenSync',
          );
        }
        expect(
          RegExp(r'std::(?:min|max)\s*\([^;]*\d+LL\b').hasMatch(linuxBioCc),
          isFalse,
        );

        final linuxCmake = _readRepoFile('linux/runner/CMakeLists.txt');
        expect(linuxCmake, contains('"biometric_bridge.cc"'));
        final linuxApp = _stripCppComments(
          _readRepoFile('linux/runner/my_application.cc'),
        );
        expect(linuxApp, contains('#include "biometric_bridge.h"'));
        expect(linuxApp, contains('biometric_bridge_new('));
        expect(
          RegExp(r'biometric_bridge_free').allMatches(linuxApp).length,
          greaterThanOrEqualTo(3),
        );

        // 3. Direct g++ -std=c++14 -O3 -Wall -Wextra -Werror compilation & execution
        //    of the real `linux/runner/biometric_bridge.cc` state machine!
        if (Platform.isLinux) {
          final whichGpp = Process.runSync('which', const <String>['g++']);
          if (whichGpp.exitCode == 0) {
            final tempDir = Directory.systemTemp.createTempSync(
              'tallyisle_linux_biometric_cpp_',
            );
            addTearDown(() => tempDir.deleteSync(recursive: true));

            final incDir = Directory('${tempDir.path}/inc')
              ..createSync(recursive: true);
            Directory('${incDir.path}/flutter_linux').createSync();
            Directory('${incDir.path}/gio').createSync();
            Directory('${incDir.path}/gtk').createSync();

            File('${incDir.path}/glib.h').writeAsStringSync(r'''
#ifndef STUB_GLIB_H_
#define STUB_GLIB_H_
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __cplusplus
#define G_BEGIN_DECLS extern "C" {
#define G_END_DECLS }
#else
#define G_BEGIN_DECLS
#define G_END_DECLS
#endif

typedef char gchar;
typedef int gint;
typedef unsigned int guint;
typedef unsigned long gulong;
typedef size_t gsize;
typedef int gboolean;
typedef void* gpointer;
typedef uint32_t GQuark;
#define TRUE 1
#define FALSE 0
#define G_SOURCE_REMOVE FALSE

typedef void (*GDestroyNotify)(gpointer data);
typedef gboolean (*GSourceFunc)(gpointer user_data);
typedef void (*GCallback)(void);
#define G_CALLBACK(f) (reinterpret_cast<GCallback>(f))

struct GError {
  GQuark domain;
  gint code;
  gchar* message;
};
void g_error_free(GError* err);
gboolean g_error_matches(const GError* error, GQuark domain, gint code);

struct GSList {
  gpointer data;
  GSList* next;
};
GSList* g_slist_prepend(GSList* list, gpointer data);
GSList* g_slist_remove(GSList* list, gpointer data);

#define g_new0(struct_type, n_structs) \
  static_cast<struct_type*>(calloc((n_structs), sizeof(struct_type)))
void g_free(gpointer mem);
gchar* g_strdup(const gchar* str);
int g_strcmp0(const char* str1, const char* str2);
const gchar* g_get_user_name();
#define g_warning(...) ((void)0)

void g_atomic_int_inc(volatile gint* atomic);
gboolean g_atomic_int_dec_and_test(volatile gint* atomic);

struct GObject {
  gint ref_count;
  GDestroyNotify destroy_fn;
};
#define G_OBJECT(o) (reinterpret_cast<GObject*>(o))
gpointer g_object_ref(gpointer obj);
void g_object_unref(gpointer obj);
template <typename T>
void g_clear_object(T** obj_ptr) {
  if (obj_ptr != nullptr && *obj_ptr != nullptr) {
    g_object_unref(*obj_ptr);
    *obj_ptr = nullptr;
  }
}
void g_object_add_weak_pointer(GObject* object, gpointer* weak_pointer_location);
void g_object_remove_weak_pointer(GObject* object, gpointer* weak_pointer_location);
gulong g_signal_connect_impl(gpointer instance, const gchar* detailed_signal,
                             GCallback c_handler, gpointer data);
#define g_signal_connect(inst, sig, cb, data) \
  g_signal_connect_impl((inst), (sig), (cb), (data))
void g_signal_handler_disconnect(gpointer instance, gulong handler_id);

guint g_timeout_add_seconds(guint interval, GSourceFunc function, gpointer data);
gboolean g_source_remove(guint tag);

struct GVariantType {};
const GVariantType* G_VARIANT_TYPE(const gchar* type_string);
struct GVariant {
  gint ref_count;
  char kind;
  gchar* str_val;
  gboolean bool_val;
  gsize array_len;
};
GVariant* g_variant_new(const gchar* format_string, ...);
void g_variant_get(GVariant* value, const gchar* format_string, ...);
gboolean g_variant_is_of_type(GVariant* value, const GVariantType* type);
GVariant* g_variant_get_child_value(GVariant* value, gsize index_);
gsize g_variant_n_children(GVariant* value);
void g_variant_unref(GVariant* value);

inline void glib_auto_free_gchar(gchar** p) {
  if (p && *p) g_free(*p);
}
inline void glib_autoptr_cleanup_GError(GError** p) {
  if (p && *p) g_error_free(*p);
}
inline void glib_autoptr_cleanup_GVariant(GVariant** p) {
  if (p && *p) g_variant_unref(*p);
}
#define g_autofree __attribute__((cleanup(glib_auto_free_gchar)))
#define g_autoptr(TypeName) \
  __attribute__((cleanup(glib_autoptr_cleanup_##TypeName))) TypeName*

#endif
''');

            File('${incDir.path}/gio/gio.h').writeAsStringSync(r'''
#ifndef STUB_GIO_H_
#define STUB_GIO_H_
#include <glib.h>

#define G_IO_ERROR (static_cast<GQuark>(1))
#define G_IO_ERROR_CANCELLED 19

struct GCancellable : GObject {
  gboolean cancelled;
};
GCancellable* g_cancellable_new();
void g_cancellable_cancel(GCancellable* cancellable);

struct GAsyncResult : GObject {};
typedef void (*GAsyncReadyCallback)(GObject* source_object,
                                    GAsyncResult* res,
                                    gpointer user_data);

enum GBusType { G_BUS_TYPE_SYSTEM = 1 };
enum GDBusCallFlags { G_DBUS_CALL_FLAGS_NONE = 0 };
enum GDBusSignalFlags { G_DBUS_SIGNAL_FLAGS_NONE = 0 };

struct GDBusConnection : GObject {};
#define G_DBUS_CONNECTION(o) (reinterpret_cast<GDBusConnection*>(o))

typedef void (*GDBusSignalCallback)(GDBusConnection* connection,
                                    const gchar* sender_name,
                                    const gchar* object_path,
                                    const gchar* interface_name,
                                    const gchar* signal_name,
                                    GVariant* parameters,
                                    gpointer user_data);

void g_bus_get(GBusType bus_type, GCancellable* cancellable,
               GAsyncReadyCallback callback, gpointer user_data);
GDBusConnection* g_bus_get_finish(GAsyncResult* res, GError** error);

void g_dbus_connection_call(GDBusConnection* connection,
                            const gchar* bus_name,
                            const gchar* object_path,
                            const gchar* interface_name,
                            const gchar* method_name,
                            GVariant* parameters,
                            const GVariantType* reply_type,
                            GDBusCallFlags flags,
                            gint timeout_msec,
                            GCancellable* cancellable,
                            GAsyncReadyCallback callback,
                            gpointer user_data);
GVariant* g_dbus_connection_call_finish(GDBusConnection* connection,
                                        GAsyncResult* res,
                                        GError** error);

guint g_dbus_connection_signal_subscribe(GDBusConnection* connection,
                                         const gchar* sender,
                                         const gchar* interface_name,
                                         const gchar* member,
                                         const gchar* object_path,
                                         const gchar* arg0,
                                         GDBusSignalFlags flags,
                                         GDBusSignalCallback callback,
                                         gpointer user_data,
                                         GDestroyNotify user_data_free_func);
void g_dbus_connection_signal_unsubscribe(GDBusConnection* connection,
                                          guint subscription_id);

gchar* g_dbus_error_get_remote_error(const GError* error);

#endif
''');

            File('${incDir.path}/gtk/gtk.h').writeAsStringSync(r'''
#ifndef STUB_GTK_H_
#define STUB_GTK_H_
#include <glib.h>

enum GdkWindowState {
  GDK_WINDOW_STATE_ICONIFIED = 1 << 1,
};
struct GdkEventWindowState {
  GdkWindowState new_window_state;
};
struct GtkWidget : GObject {};
struct GtkWindow : GtkWidget {};

#endif
''');

            File(
              '${incDir.path}/flutter_linux/flutter_linux.h',
            ).writeAsStringSync(r'''
#ifndef STUB_FLUTTER_LINUX_H_
#define STUB_FLUTTER_LINUX_H_
#include <glib.h>
#include <map>
#include <string>

struct FlBinaryMessenger : GObject {};
struct FlMethodCodec : GObject {};
struct FlStandardMethodCodec : FlMethodCodec {};
#define FL_METHOD_CODEC(o) (reinterpret_cast<FlMethodCodec*>(o))
FlStandardMethodCodec* fl_standard_method_codec_new();

struct FlValue {
  int type;
  std::string str_val;
  gboolean bool_val;
  std::map<std::string, FlValue*> map_val;
};
FlValue* fl_value_new_map();
FlValue* fl_value_new_string(const gchar* val);
FlValue* fl_value_new_bool(gboolean val);
void fl_value_set_string_take(FlValue* map, const gchar* key, FlValue* val);
void fl_value_unref(FlValue* val);

struct FlMethodResponse : GObject {
  gboolean is_not_implemented;
  FlValue* result;
};
#define FL_METHOD_RESPONSE(o) (reinterpret_cast<FlMethodResponse*>(o))
FlMethodResponse* fl_method_success_response_new(FlValue* result);
FlMethodResponse* fl_method_not_implemented_response_new();

struct FlMethodCall : GObject {
  std::string method;
  FlMethodResponse* responded;
};
#define FL_METHOD_CALL(o) (reinterpret_cast<FlMethodCall*>(o))
const gchar* fl_method_call_get_name(FlMethodCall* method_call);
gboolean fl_method_call_respond(FlMethodCall* method_call,
                                FlMethodResponse* response,
                                GError** error)
    __attribute__((warn_unused_result));

struct FlMethodChannel;
typedef void (*FlMethodChannelMethodCallHandler)(FlMethodChannel* channel,
                                                 FlMethodCall* method_call,
                                                 gpointer user_data);
struct FlMethodChannel : GObject {
  FlMethodChannelMethodCallHandler handler;
  gpointer user_data;
};
FlMethodChannel* fl_method_channel_new(FlBinaryMessenger* messenger,
                                       const gchar* name,
                                       FlMethodCodec* codec);
void fl_method_channel_set_method_call_handler(
    FlMethodChannel* channel,
    FlMethodChannelMethodCallHandler handler,
    gpointer user_data,
    GDestroyNotify destroy_notify);

inline void glib_autoptr_cleanup_FlValue(FlValue** p) {
  if (p && *p) fl_value_unref(*p);
}
inline void glib_autoptr_cleanup_FlMethodResponse(FlMethodResponse** p) {
  if (p && *p) g_object_unref(*p);
}
inline void glib_autoptr_cleanup_FlStandardMethodCodec(
    FlStandardMethodCodec** p) {
  if (p && *p) g_object_unref(*p);
}

#endif
''');

            final harnessFile = File('${tempDir.path}/biometric_harness.cc')
              ..writeAsStringSync(r'''
#include "biometric_bridge.h"

#include <gio/gio.h>
#include <stdarg.h>
#include <deque>
#include <functional>
#include <string>
#include <vector>

namespace {

enum class MockFprintMode {
  kNoDevice,
  kNotEnrolled,
  kAvailable,
  kAlreadyInUse,
};

MockFprintMode g_mode = MockFprintMode::kNoDevice;
int g_verify_stop_calls = 0;
int g_release_calls = 0;
gboolean g_device_claimed = FALSE;
std::deque<std::function<void()>> g_main_queue;

struct SignalSub {
  guint id;
  GDBusSignalCallback cb;
  gpointer user_data;
  GDestroyNotify destroy_fn;
};
guint g_next_sub_id = 1;
std::vector<SignalSub> g_subs;

typedef gboolean (*WinStateFn)(GtkWidget*, GdkEventWindowState*, gpointer);
WinStateFn g_win_state_cb = nullptr;
gpointer g_win_state_data = nullptr;

void DrainOne() {
  if (!g_main_queue.empty()) {
    auto fn = g_main_queue.front();
    g_main_queue.pop_front();
    fn();
  }
}

void DrainLoop() {
  while (!g_main_queue.empty()) {
    DrainOne();
  }
}

struct MockAsyncResult : GAsyncResult {
  GVariant* reply = nullptr;
  GError* err = nullptr;
};

void DestroyMockAsyncResult(gpointer p) {
  auto* r = static_cast<MockAsyncResult*>(p);
  if (r->reply) g_variant_unref(r->reply);
  if (r->err) g_error_free(r->err);
  free(r);
}

GError* MakeErr(const char* msg) {
  auto* e = static_cast<GError*>(calloc(1, sizeof(GError)));
  e->domain = 2;
  e->code = 1;
  e->message = g_strdup(msg);
  return e;
}

}  // namespace

void g_error_free(GError* err) {
  if (!err) return;
  free(err->message);
  free(err);
}
gboolean g_error_matches(const GError* error, GQuark domain, gint code) {
  return error && error->domain == domain && error->code == code;
}
GSList* g_slist_prepend(GSList* list, gpointer data) {
  auto* node = g_new0(GSList, 1);
  node->data = data;
  node->next = list;
  return node;
}
GSList* g_slist_remove(GSList* list, gpointer data) {
  GSList* prev = nullptr;
  for (GSList* cur = list; cur != nullptr; cur = cur->next) {
    if (cur->data == data) {
      if (prev) prev->next = cur->next;
      else list = cur->next;
      free(cur);
      break;
    }
    prev = cur;
  }
  return list;
}
void g_free(gpointer mem) { free(mem); }
gchar* g_strdup(const gchar* s) { return s ? strdup(s) : nullptr; }
int g_strcmp0(const char* a, const char* b) {
  if (!a) return -(a != b);
  if (!b) return a != b;
  return strcmp(a, b);
}
const gchar* g_get_user_name() { return "agi"; }
void g_atomic_int_inc(volatile gint* a) { *a += 1; }
gboolean g_atomic_int_dec_and_test(volatile gint* a) {
  *a -= 1;
  return *a == 0;
}
gpointer g_object_ref(gpointer obj) {
  if (obj) static_cast<GObject*>(obj)->ref_count += 1;
  return obj;
}
void g_object_unref(gpointer obj) {
  if (!obj) return;
  auto* o = static_cast<GObject*>(obj);
  o->ref_count -= 1;
  if (o->ref_count <= 0) {
    if (o->destroy_fn) o->destroy_fn(obj);
    else free(obj);
  }
}
void g_object_add_weak_pointer(GObject*, gpointer*) {}
void g_object_remove_weak_pointer(GObject*, gpointer*) {}
gulong g_signal_connect_impl(gpointer, const gchar*, GCallback cb, gpointer d) {
  g_win_state_cb = reinterpret_cast<WinStateFn>(cb);
  g_win_state_data = d;
  return 77;
}
void g_signal_handler_disconnect(gpointer, gulong) {
  g_win_state_cb = nullptr;
  g_win_state_data = nullptr;
}
guint g_timeout_add_seconds(guint, GSourceFunc, gpointer) { return 99; }
gboolean g_source_remove(guint) { return TRUE; }

const GVariantType* G_VARIANT_TYPE(const gchar*) {
  static GVariantType t;
  return &t;
}
GVariant* g_variant_new(const gchar* fmt, ...) {
  auto* v = g_new0(GVariant, 1);
  v->ref_count = 1;
  va_list ap;
  va_start(ap, fmt);
  if (strcmp(fmt, "(s)") == 0 || strcmp(fmt, "(o)") == 0) {
    v->kind = 's';
    v->str_val = g_strdup(va_arg(ap, const char*));
  } else if (strcmp(fmt, "(sb)") == 0) {
    v->kind = 'p';
    v->str_val = g_strdup(va_arg(ap, const char*));
    v->bool_val = va_arg(ap, int);
  }
  va_end(ap);
  return v;
}
void g_variant_get(GVariant* v, const gchar* fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  if (strcmp(fmt, "(&o)") == 0 || strcmp(fmt, "(&s)") == 0) {
    const gchar** out = va_arg(ap, const gchar**);
    *out = v ? v->str_val : nullptr;
  } else if (strcmp(fmt, "(&sb)") == 0) {
    const gchar** out_s = va_arg(ap, const gchar**);
    gboolean* out_b = va_arg(ap, gboolean*);
    *out_s = v ? v->str_val : nullptr;
    *out_b = v ? v->bool_val : FALSE;
  }
  va_end(ap);
}
gboolean g_variant_is_of_type(GVariant* v, const GVariantType*) {
  return v != nullptr;
}
GVariant* g_variant_get_child_value(GVariant* v, gsize) {
  auto* child = g_new0(GVariant, 1);
  child->ref_count = 1;
  child->array_len = v ? v->array_len : 0;
  return child;
}
gsize g_variant_n_children(GVariant* v) { return v ? v->array_len : 0; }
void g_variant_unref(GVariant* v) {
  if (!v) return;
  v->ref_count -= 1;
  if (v->ref_count <= 0) {
    free(v->str_val);
    free(v);
  }
}

GCancellable* g_cancellable_new() {
  auto* c = g_new0(GCancellable, 1);
  c->ref_count = 1;
  return c;
}
void g_cancellable_cancel(GCancellable* c) {
  if (c) c->cancelled = TRUE;
}
void g_bus_get(GBusType, GCancellable*, GAsyncReadyCallback cb, gpointer ud) {
  g_main_queue.push_back([cb, ud]() {
    auto* r = g_new0(MockAsyncResult, 1);
    r->ref_count = 1;
    r->destroy_fn = DestroyMockAsyncResult;
    cb(nullptr, r, ud);
    g_object_unref(r);
  });
}
GDBusConnection* g_bus_get_finish(GAsyncResult*, GError**) {
  auto* b = g_new0(GDBusConnection, 1);
  b->ref_count = 1;
  return b;
}
void g_dbus_connection_call(GDBusConnection* conn,
                            const gchar*,
                            const gchar*,
                            const gchar*,
                            const gchar* method,
                            GVariant* params,
                            const GVariantType*,
                            GDBusCallFlags,
                            gint,
                            GCancellable*,
                            GAsyncReadyCallback cb,
                            gpointer ud) {
  if (params) g_variant_unref(params);
  std::string m(method);
  g_object_ref(conn);
  g_main_queue.push_back([conn, m, cb, ud]() {
    auto* r = g_new0(MockAsyncResult, 1);
    r->ref_count = 1;
    r->destroy_fn = DestroyMockAsyncResult;
    if (m == "GetDefaultDevice") {
      if (g_mode == MockFprintMode::kNoDevice) {
        r->err = MakeErr("net.reactivated.Fprint.Error.NoSuchDevice");
      } else {
        r->reply = g_variant_new("(o)", "/net/reactivated/Fprint/Device/0");
      }
    } else if (m == "GetNameOwner") {
      r->reply = g_variant_new("(s)", ":1.88");
    } else if (m == "ListEnrolledFingers") {
      if (g_mode == MockFprintMode::kNotEnrolled) {
        r->err = MakeErr("net.reactivated.Fprint.Error.NoEnrolledPrints");
      } else {
        r->reply = g_new0(GVariant, 1);
        r->reply->ref_count = 1;
        r->reply->array_len = 2;
      }
    } else if (m == "Claim") {
      if (g_mode == MockFprintMode::kAlreadyInUse || g_device_claimed) {
        r->err = MakeErr("net.reactivated.Fprint.Error.AlreadyInUse");
      } else {
        g_device_claimed = TRUE;
        r->reply = g_new0(GVariant, 1);
        r->reply->ref_count = 1;
      }
    } else if (m == "VerifyStart") {
      r->reply = g_new0(GVariant, 1);
      r->reply->ref_count = 1;
    } else if (m == "VerifyStop") {
      g_verify_stop_calls += 1;
      r->reply = g_new0(GVariant, 1);
      r->reply->ref_count = 1;
    } else if (m == "Release") {
      g_release_calls += 1;
      g_device_claimed = FALSE;
      r->reply = g_new0(GVariant, 1);
      r->reply->ref_count = 1;
    }
    if (cb) cb(G_OBJECT(conn), r, ud);
    g_object_unref(r);
    g_object_unref(conn);
  });
}
GVariant* g_dbus_connection_call_finish(GDBusConnection*, GAsyncResult* res,
                                        GError** error) {
  auto* r = static_cast<MockAsyncResult*>(res);
  if (r->err) {
    if (error) *error = MakeErr(r->err->message);
    return nullptr;
  }
  if (r->reply) r->reply->ref_count += 1;
  return r->reply;
}
guint g_dbus_connection_signal_subscribe(GDBusConnection*, const gchar*,
                                         const gchar*, const gchar*,
                                         const gchar*, const gchar*,
                                         GDBusSignalFlags,
                                         GDBusSignalCallback cb, gpointer ud,
                                         GDestroyNotify df) {
  const guint id = g_next_sub_id++;
  g_subs.push_back(SignalSub{id, cb, ud, df});
  return id;
}
void g_dbus_connection_signal_unsubscribe(GDBusConnection*, guint id) {
  for (auto it = g_subs.begin(); it != g_subs.end(); ++it) {
    if (it->id == id) {
      GDestroyNotify df = it->destroy_fn;
      gpointer ud = it->user_data;
      g_subs.erase(it);
      if (df) df(ud);
      return;
    }
  }
}
gchar* g_dbus_error_get_remote_error(const GError* error) {
  return error && error->message ? g_strdup(error->message) : nullptr;
}

FlStandardMethodCodec* fl_standard_method_codec_new() {
  auto* c = g_new0(FlStandardMethodCodec, 1);
  c->ref_count = 1;
  return c;
}
FlValue* fl_value_new_map() { return new FlValue{3, "", FALSE, {}}; }
FlValue* fl_value_new_string(const gchar* s) {
  return new FlValue{1, s ? s : "", FALSE, {}};
}
FlValue* fl_value_new_bool(gboolean b) { return new FlValue{2, "", b, {}}; }
void fl_value_set_string_take(FlValue* m, const gchar* k, FlValue* v) {
  m->map_val[k] = v;
}
void fl_value_unref(FlValue* v) {
  if (!v) return;
  for (auto& kv : v->map_val) fl_value_unref(kv.second);
  delete v;
}
void DestroyMethodResponse(gpointer p) {
  auto* r = static_cast<FlMethodResponse*>(p);
  if (r->result) fl_value_unref(r->result);
  delete r;
}
FlMethodResponse* fl_method_success_response_new(FlValue* result) {
  auto* r = new FlMethodResponse();
  r->ref_count = 1;
  r->destroy_fn = DestroyMethodResponse;
  r->is_not_implemented = FALSE;
  if (result) {
    auto* copy = fl_value_new_map();
    for (auto& kv : result->map_val) {
      if (kv.second->type == 1) {
        fl_value_set_string_take(copy, kv.first.c_str(),
                                 fl_value_new_string(kv.second->str_val.c_str()));
      } else if (kv.second->type == 2) {
        fl_value_set_string_take(copy, kv.first.c_str(),
                                 fl_value_new_bool(kv.second->bool_val));
      }
    }
    r->result = copy;
  }
  return r;
}
FlMethodResponse* fl_method_not_implemented_response_new() {
  auto* r = new FlMethodResponse();
  r->ref_count = 1;
  r->destroy_fn = DestroyMethodResponse;
  r->is_not_implemented = TRUE;
  return r;
}
void DestroyMethodCall(gpointer p) {
  auto* c = static_cast<FlMethodCall*>(p);
  if (c->responded) g_object_unref(c->responded);
  delete c;
}
FlMethodCall* NewCall(const char* name) {
  auto* c = new FlMethodCall();
  c->ref_count = 1;
  c->destroy_fn = DestroyMethodCall;
  c->method = name;
  c->responded = nullptr;
  return c;
}
const gchar* fl_method_call_get_name(FlMethodCall* c) {
  return c->method.c_str();
}
gboolean fl_method_call_respond(FlMethodCall* c, FlMethodResponse* r,
                                GError**) {
  if (c->responded) return FALSE;
  c->responded = static_cast<FlMethodResponse*>(g_object_ref(r));
  return TRUE;
}
FlMethodChannel* g_last_channel = nullptr;
void DestroyChannel(gpointer p) {
  auto* ch = static_cast<FlMethodChannel*>(p);
  if (g_last_channel == ch) {
    g_last_channel = nullptr;
  }
  delete ch;
}
FlMethodChannel* fl_method_channel_new(FlBinaryMessenger*, const gchar*,
                                       FlMethodCodec*) {
  auto* ch = new FlMethodChannel();
  ch->ref_count = 1;
  ch->destroy_fn = DestroyChannel;
  g_last_channel = ch;
  return ch;
}
void fl_method_channel_set_method_call_handler(
    FlMethodChannel* ch, FlMethodChannelMethodCallHandler h, gpointer ud,
    GDestroyNotify) {
  ch->handler = h;
  ch->user_data = ud;
}

void EmitVerifyStatus(const char* status, gboolean done) {
  if (g_subs.empty()) return;
  auto sub = g_subs.front();
  GVariant* p = g_variant_new("(sb)", status, done);
  sub.cb(nullptr, ":1.88", "/net/reactivated/Fprint/Device/0",
         "net.reactivated.Fprint.Device", "VerifyStatus", p, sub.user_data);
  g_variant_unref(p);
}

int main() {
  FlBinaryMessenger messenger{};
  messenger.ref_count = 1;
  GtkWindow window{};
  window.ref_count = 1;

  BiometricBridge* bridge = biometric_bridge_new(&messenger, &window);
  if (!bridge || !g_last_channel || !g_last_channel->handler) return 10;

  // 1. checkAvailability: NoSuchDevice -> noHardware
  g_mode = MockFprintMode::kNoDevice;
  FlMethodCall* c1 = NewCall("checkAvailability");
  g_last_channel->handler(g_last_channel, c1, g_last_channel->user_data);
  DrainLoop();
  if (!c1->responded || c1->responded->result->map_val["status"]->str_val != "noHardware" ||
      c1->responded->result->map_val["deviceSecure"]->bool_val != FALSE) {
    return 11;
  }
  g_object_unref(c1);

  // 2. checkAvailability: NoEnrolledPrints -> notEnrolled
  g_mode = MockFprintMode::kNotEnrolled;
  FlMethodCall* c2 = NewCall("checkAvailability");
  g_last_channel->handler(g_last_channel, c2, g_last_channel->user_data);
  DrainLoop();
  if (!c2->responded || c2->responded->result->map_val["status"]->str_val != "notEnrolled") {
    return 12;
  }
  g_object_unref(c2);

  // 3. checkAvailability: enrolled fingers -> available & deviceSecure=TRUE
  g_mode = MockFprintMode::kAvailable;
  FlMethodCall* c3 = NewCall("checkAvailability");
  g_last_channel->handler(g_last_channel, c3, g_last_channel->user_data);
  DrainLoop();
  if (!c3->responded || c3->responded->result->map_val["status"]->str_val != "available" ||
      c3->responded->result->map_val["deviceSecure"]->bool_val != TRUE) {
    return 13;
  }
  g_object_unref(c3);

  // 4. authenticate: verify-retry-scan (done=false) keeps waiting -> verify-match -> authenticated + VerifyStop + Release
  FlMethodCall* auth1 = NewCall("authenticate");
  g_last_channel->handler(g_last_channel, auth1, g_last_channel->user_data);
  DrainLoop();
  if (auth1->responded != nullptr) return 14;
  EmitVerifyStatus("verify-retry-scan", FALSE);
  DrainLoop();
  if (auth1->responded != nullptr) return 15;
  EmitVerifyStatus("verify-match", TRUE);
  DrainLoop();
  if (!auth1->responded ||
      auth1->responded->result->map_val["outcome"]->str_val != "authenticated" ||
      g_verify_stop_calls != 1 || g_release_calls != 1 || !g_subs.empty()) {
    return 16;
  }
  g_object_unref(auth1);

  // 5. authenticate: verify-no-match -> failed + VerifyStop + Release
  FlMethodCall* auth2 = NewCall("authenticate");
  g_last_channel->handler(g_last_channel, auth2, g_last_channel->user_data);
  DrainLoop();
  EmitVerifyStatus("verify-no-match", TRUE);
  DrainLoop();
  if (!auth2->responded ||
      auth2->responded->result->map_val["outcome"]->str_val != "failed" ||
      g_verify_stop_calls != 2 || g_release_calls != 2) {
    return 17;
  }
  g_object_unref(auth2);

  // 6. authenticate: AlreadyInUse -> unavailable
  g_mode = MockFprintMode::kAlreadyInUse;
  FlMethodCall* auth3 = NewCall("authenticate");
  g_last_channel->handler(g_last_channel, auth3, g_last_channel->user_data);
  DrainLoop();
  if (!auth3->responded ||
      auth3->responded->result->map_val["outcome"]->str_val != "unavailable") {
    return 18;
  }
  g_object_unref(auth3);

  // 7. authenticate + cancelAuthentication -> cancelled + VerifyStop + Release
  g_mode = MockFprintMode::kAvailable;
  FlMethodCall* auth4 = NewCall("authenticate");
  g_last_channel->handler(g_last_channel, auth4, g_last_channel->user_data);
  DrainLoop();
  FlMethodCall* cancelCall = NewCall("cancelAuthentication");
  g_last_channel->handler(g_last_channel, cancelCall, g_last_channel->user_data);
  DrainLoop();
  if (!cancelCall->responded || !auth4->responded ||
      auth4->responded->result->map_val["outcome"]->str_val != "cancelled" ||
      g_verify_stop_calls != 3 || g_release_calls != 3) {
    return 19;
  }
  g_object_unref(cancelCall);
  g_object_unref(auth4);

  // 8. authenticate + GtkWindow iconify -> auto-cancel + VerifyStop + Release
  FlMethodCall* auth5 = NewCall("authenticate");
  g_last_channel->handler(g_last_channel, auth5, g_last_channel->user_data);
  DrainLoop();
  GdkEventWindowState ev{GDK_WINDOW_STATE_ICONIFIED};
  if (!g_win_state_cb || g_win_state_cb(&window, &ev, g_win_state_data) != FALSE) {
    return 20;
  }
  DrainLoop();
  if (!auth5->responded ||
      auth5->responded->result->map_val["outcome"]->str_val != "cancelled" ||
      g_verify_stop_calls != 4 || g_release_calls != 4) {
    return 21;
  }
  g_object_unref(auth5);

  // 8.5a. Preempt mid-Claim (`claim_in_flight == TRUE`) with a second `authenticate`:
  //       Session 1 finishes Claim -> Release BEFORE Session 2 runs Claim (no AlreadyInUse!).
  FlMethodCall* raceClaim1 = NewCall("authenticate");
  g_last_channel->handler(g_last_channel, raceClaim1, g_last_channel->user_data);
  DrainOne();  // g_bus_get -> GetDefaultDevice
  DrainOne();  // GetDefaultDevice -> GetNameOwner
  DrainOne();  // GetNameOwner -> StartAuthClaimCall (Claim is now in flight!)
  FlMethodCall* raceClaim2 = NewCall("authenticate");
  g_last_channel->handler(g_last_channel, raceClaim2, g_last_channel->user_data);
  if (!raceClaim1->responded ||
      raceClaim1->responded->result->map_val["outcome"]->str_val != "cancelled") {
    return 23;
  }
  DrainLoop();
  if (raceClaim2->responded != nullptr || !g_device_claimed) {
    return 24;
  }
  EmitVerifyStatus("verify-match", TRUE);
  DrainLoop();
  if (!raceClaim2->responded ||
      raceClaim2->responded->result->map_val["outcome"]->str_val != "authenticated" ||
      g_device_claimed) {
    return 25;
  }
  g_object_unref(raceClaim1);
  g_object_unref(raceClaim2);

  // 8.5b. Preempt mid-VerifyStart (`verify_start_in_flight == TRUE`) with a second `authenticate`:
  //       Session 1 finishes VerifyStart -> VerifyStop -> Release BEFORE Session 2 runs Claim!
  FlMethodCall* raceVs1 = NewCall("authenticate");
  g_last_channel->handler(g_last_channel, raceVs1, g_last_channel->user_data);
  DrainOne();  // g_bus_get -> GetDefaultDevice
  DrainOne();  // GetDefaultDevice -> GetNameOwner
  DrainOne();  // GetNameOwner -> Claim
  DrainOne();  // Claim -> VerifyStart (VerifyStart is now in flight!)
  FlMethodCall* raceVs2 = NewCall("authenticate");
  g_last_channel->handler(g_last_channel, raceVs2, g_last_channel->user_data);
  if (!raceVs1->responded ||
      raceVs1->responded->result->map_val["outcome"]->str_val != "cancelled") {
    return 26;
  }
  DrainLoop();
  if (raceVs2->responded != nullptr || !g_device_claimed) {
    return 27;
  }
  EmitVerifyStatus("verify-match", TRUE);
  DrainLoop();
  if (!raceVs2->responded ||
      raceVs2->responded->result->map_val["outcome"]->str_val != "authenticated" ||
      g_device_claimed) {
    return 28;
  }
  g_object_unref(raceVs1);
  g_object_unref(raceVs2);

  // 9. authenticate + biometric_bridge_free mid-session -> cancels cleanly
  const int stopsBefore9 = g_verify_stop_calls;
  const int releasesBefore9 = g_release_calls;
  FlMethodCall* auth6 = NewCall("authenticate");
  g_last_channel->handler(g_last_channel, auth6, g_last_channel->user_data);
  DrainLoop();
  biometric_bridge_free(bridge);
  DrainLoop();
  if (!auth6->responded ||
      auth6->responded->result->map_val["outcome"]->str_val != "cancelled" ||
      g_verify_stop_calls != stopsBefore9 + 1 ||
      g_release_calls != releasesBefore9 + 1 ||
      g_device_claimed || !g_subs.empty()) {
    return 22;
  }
  g_object_unref(auth6);
  delete g_last_channel;
  return 0;
}
''');

            final binPath = '${tempDir.path}/biometric_harness';
            final compileRes = Process.runSync('g++', <String>[
              '-std=c++14',
              '-O3',
              '-D_FORTIFY_SOURCE=2',
              '-Wall',
              '-Wextra',
              '-Werror',
              '-I${incDir.path}',
              '-Ilinux/runner',
              'linux/runner/biometric_bridge.cc',
              harnessFile.path,
              '-o',
              binPath,
            ]);
            expect(
              compileRes.exitCode,
              0,
              reason:
                  'g++ -std=c++14 -O3 -Wall -Wextra -Werror failed on linux/runner/biometric_bridge.cc:\n${compileRes.stderr}',
            );

            final runRes = Process.runSync(binPath, const <String>[]);
            expect(
              runRes.exitCode,
              0,
              reason:
                  'biometric_bridge.cc harness failed with exit code ${runRes.exitCode}',
            );
          }
        }
      },
    );
  });
}
