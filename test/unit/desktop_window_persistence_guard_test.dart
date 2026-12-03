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
  });
}
