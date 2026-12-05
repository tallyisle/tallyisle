import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/app_version.dart';

const List<String> _packagingFiles = <String>[
  'android/app/build.gradle.kts',
  'tool/build_android.sh',
  'tool/packaging/linux/com.tallyisle.app.desktop',
  'tool/packaging/linux/com.tallyisle.app.metainfo.xml',
  'tool/packaging/linux/com.tallyisle.app.flatpak.json',
  'tool/packaging/linux/package_linux.sh',
  'tool/packaging/windows/tallyisle.iss',
  'tool/packaging/windows/package_windows.ps1',
  'tool/packaging/macos/package_macos.sh',
  '.github/workflows/build.yml',
  '.github/workflows/build-ohos.yml',
];

const List<String> _expectedBuildYmlAssets = <String>[
  'TallyIsle-Android-arm64.apk',
  'TallyIsle-Android-x64.apk',
  'TallyIsle-Windows-x64-setup.exe',
  'TallyIsle-Windows-x64.msi',
  'TallyIsle-Windows-x64-portable.zip',
  'TallyIsle-Windows-arm64-setup.exe',
  'TallyIsle-Windows-arm64.msi',
  'TallyIsle-Windows-arm64-portable.zip',
  'TallyIsle-Linux-x64.deb',
  'TallyIsle-Linux-x64.rpm',
  'TallyIsle-Linux-x64.AppImage',
  'TallyIsle-Linux-x64.flatpak',
  'TallyIsle-Linux-x64-portable.tar.gz',
  'TallyIsle-Linux-arm64.deb',
  'TallyIsle-Linux-arm64.rpm',
  'TallyIsle-Linux-arm64.AppImage',
  'TallyIsle-Linux-arm64.flatpak',
  'TallyIsle-Linux-arm64-portable.tar.gz',
  'TallyIsle-macOS.dmg',
  'TallyIsle-macOS.pkg',
  'TallyIsle-macOS-portable.zip',
  'TallyIsle-iOS-unsigned.ipa',
  'SHA256SUMS.txt',
];

const List<String> _expectedOhosYmlAssets = <String>[
  'TallyIsle-HarmonyOS-arm64-unsigned.hap',
  'TallyIsle-HarmonyOS-x64-unsigned.hap',
  'TallyIsle-HarmonyOS-installer-kit.zip',
];

void main() {
  group('Release packaging manifests, scripts & CI workflows', () {
    test('all packaging scripts, manifests, and workflows exist', () {
      for (final path in _packagingFiles) {
        final file = File(path);
        expect(file.existsSync(), isTrue, reason: 'Missing $path');
        expect(file.lengthSync(), greaterThan(0), reason: 'Empty $path');
      }
    });

    test(
      'zero legacy yyjz references and zero hardcoded app versions in packaging files',
      () {
        for (final path in _packagingFiles) {
          final content = File(path).readAsStringSync();
          expect(
            content.toLowerCase(),
            isNot(contains('yyjz')),
            reason: 'Legacy scheme leaked into $path',
          );
          if (path.startsWith('tool/packaging/')) {
            final sanitized = content
                .replaceAll('PolyForm-Noncommercial-1.0.0', '')
                .replaceAll('licenses/noncommercial/1.0.0', '');
            expect(
              sanitized,
              isNot(contains(appVersionName)),
              reason: 'Hardcoded appVersionName ($appVersionName) in $path',
            );
          }
        }
      },
    );

    test(
      'bash -n syntax validation passes on Android, OHOS, Linux, macOS & release scripts',
      () {
        for (final script in const <String>[
          'tool/build_android.sh',
          'tool/ohos/install-hap-unix.sh',
          'tool/bump_version.sh',
          'tool/env_kit.sh',
          'tool/packaging/linux/package_linux.sh',
          'tool/packaging/macos/package_macos.sh',
        ]) {
          final result = Process.runSync('bash', <String>['-n', script]);
          expect(
            result.exitCode,
            0,
            reason: 'bash -n failed for $script:\n${result.stderr}',
          );
          if (!Platform.isWindows) {
            final mode = File(script).statSync().mode;
            expect(
              mode & 0x49,
              isNonZero,
              reason: '$script must be executable (chmod +x)',
            );
          }
        }
      },
    );

    test(
      'Android build.gradle.kts and build_android.sh support symmetric arm64 and x64 split APKs',
      () {
        final gradle = File('android/app/build.gradle.kts').readAsStringSync();
        expect(gradle, contains('abiFilters.clear()'));
        expect(gradle, contains('project.findProperty("target-platform")'));
        expect(gradle, contains('"android-arm64" -> "arm64-v8a"'));
        expect(gradle, contains('"android-x64" -> "x86_64"'));
        expect(gradle, contains('"android-arm" -> "armeabi-v7a"'));
        expect(gradle, contains('listOf("arm64-v8a", "x86_64")'));

        final buildAndroid = File('tool/build_android.sh').readAsStringSync();
        expect(buildAndroid, contains('--arch'));
        expect(buildAndroid, contains('arm64|x64|all'));
        expect(buildAndroid, contains('--target-platform android-arm64'));
        expect(buildAndroid, contains('--target-platform android-x64'));
        expect(buildAndroid, contains('TallyIsle-Android-arm64.apk'));
        expect(buildAndroid, contains('TallyIsle-Android-x64.apk'));
        expect(buildAndroid, isNot(contains('-debug.apk')));
        expect(
          buildAndroid.replaceAll('app-release.apk', ''),
          isNot(contains('-release.apk')),
        );
        expect(buildAndroid, isNot(contains('--debug')));
        expect(buildAndroid, contains('python3 -m zipfile'));
        expect(buildAndroid, contains('arm64-v8a'));
        expect(buildAndroid, contains('x86_64'));
      },
    );

    test('Linux desktop, MIME, AppStream, and Flatpak manifests follow specs', () {
      final desktop = File(
        'tool/packaging/linux/com.tallyisle.app.desktop',
      ).readAsStringSync();
      expect(desktop, contains('Name=TallyIsle'));
      expect(desktop, contains('Name[zh_CN]=帐屿'));
      expect(desktop, contains('Exec=tallyisle %u'));
      expect(desktop, contains('Icon=com.tallyisle.app'));
      expect(desktop, contains('Categories=Office;Finance;'));
      expect(desktop, contains('MimeType=x-scheme-handler/tallyisle;'));
      expect(desktop, isNot(contains('application/x-tallyisle-backup')));
      expect(desktop, contains('StartupWMClass=com.tallyisle.app'));
      expect(
        File('tool/packaging/linux/com.tallyisle.app.mime.xml').existsSync(),
        isFalse,
      );

      final metainfo = File(
        'tool/packaging/linux/com.tallyisle.app.metainfo.xml',
      ).readAsStringSync();
      expect(metainfo, contains('<id>com.tallyisle.app</id>'));
      expect(metainfo, contains('com.tallyisle.app.desktop'));
      expect(metainfo, contains('x-scheme-handler/tallyisle'));
      expect(metainfo, isNot(contains('application/x-tallyisle-backup')));

      final flatpak =
          jsonDecode(
                File(
                  'tool/packaging/linux/com.tallyisle.app.flatpak.json',
                ).readAsStringSync(),
              )
              as Map<String, Object?>;
      expect(flatpak['app-id'], 'com.tallyisle.app');
      expect(flatpak['runtime'], 'org.freedesktop.Platform');
      expect(flatpak['runtime-version'], '26.08');
      expect(flatpak['sdk'], 'org.freedesktop.Sdk');
      expect(flatpak['command'], 'tallyisle');
      final finishArgs = (flatpak['finish-args']! as List<Object?>)
          .cast<String>();
      expect(
        finishArgs,
        containsAll(const <String>[
          '--share=ipc',
          '--socket=fallback-x11',
          '--socket=wayland',
          '--socket=pulseaudio',
          '--device=dri',
          '--share=network',
          '--talk-name=org.freedesktop.Notifications',
          '--filesystem=xdg-download',
          '--filesystem=xdg-documents',
          '--env=LD_LIBRARY_PATH=/app/tallyisle/lib',
        ]),
      );
      expect(
        finishArgs.any((arg) => arg.contains('nosocket=wayland')),
        isFalse,
      );
      expect(finishArgs.any((arg) => arg.contains('GDK_BACKEND=x11')), isFalse);

      final modules = (flatpak['modules']! as List<Object?>)
          .cast<Map<String, Object?>>();
      final buildCommands = (modules.first['build-commands']! as List<Object?>)
          .cast<String>();
      expect(
        buildCommands,
        isNot(contains('ln -sf /app/tallyisle/tallyisle /app/bin/tallyisle')),
      );
      expect(buildCommands, contains('chmod +x /app/bin/tallyisle'));
      final wrapperCmd = buildCommands.singleWhere(
        (cmd) => cmd.contains('> /app/bin/tallyisle'),
      );
      expect(wrapperCmd, contains('#!/bin/sh'));
      expect(
        wrapperCmd,
        contains(
          r'export LD_LIBRARY_PATH="/app/tallyisle/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"',
        ),
      );
      expect(wrapperCmd, contains(r'exec /app/tallyisle/tallyisle "$@"'));

      if (Platform.isLinux) {
        final tempDir = Directory.systemTemp.createTempSync(
          'tallyisle_flatpak_wrapper_test_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final wrapperPath = '${tempDir.path}/tallyisle';
        final redirectedCmd = wrapperCmd.replaceAll(
          '/app/bin/tallyisle',
          wrapperPath,
        );
        final genRes = Process.runSync('/bin/sh', <String>[
          '-c',
          redirectedCmd,
        ]);
        expect(genRes.exitCode, 0, reason: '${genRes.stderr}');
        expect(
          File(wrapperPath).readAsStringSync(),
          '#!/bin/sh\n'
          'export LD_LIBRARY_PATH="/app/tallyisle/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"\n'
          'exec /app/tallyisle/tallyisle "\$@"\n',
        );
        final syntaxRes = Process.runSync('/bin/sh', <String>[
          '-n',
          wrapperPath,
        ]);
        expect(syntaxRes.exitCode, 0, reason: '${syntaxRes.stderr}');
      }

      for (final size in const <int>[16, 32, 64, 128, 256, 512]) {
        expect(
          File(
            'macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_$size.png',
          ).existsSync(),
          isTrue,
          reason: 'Missing multi-size PNG icon app_icon_$size.png',
        );
      }

      final linuxSh = File(
        'tool/packaging/linux/package_linux.sh',
      ).readAsStringSync();
      expect(linuxSh, isNot(contains('org.gnome.')));
      expect(linuxSh, isNot(contains('//47')));
      expect(linuxSh, contains('--arch'));
      expect(linuxSh, contains(r'DEB_ARCH="amd64"'));
      expect(linuxSh, contains(r'DEB_ARCH="arm64"'));
      expect(linuxSh, contains(r'RPM_ARCH="x86_64"'));
      expect(linuxSh, contains(r'RPM_ARCH="aarch64"'));
      expect(linuxSh, contains(r'APPIMAGE_ARCH="x86_64"'));
      expect(linuxSh, contains(r'APPIMAGE_ARCH="aarch64"'));
      expect(linuxSh, contains(r'rpmbuild -bb --target "$RPM_ARCH"'));
      expect(linuxSh, contains(r'appimagetool-${APPIMAGE_ARCH}.AppImage'));
      expect(
        linuxSh,
        contains(
          r'FLATPAK_MANIFEST_TEMPLATE="$SCRIPT_DIR/${APP_ID}.flatpak.json"',
        ),
      );
      expect(
        linuxSh,
        contains(r'FLATPAK_MANIFEST="$WORK_DIR/${APP_ID}.flatpak.json"'),
      );
      expect(linuxSh, contains('"runtime"'));
      expect(linuxSh, contains('"sdk"'));
      expect(linuxSh, contains('"runtime-version"'));
      expect(
        linuxSh,
        contains(
          r'if [[ -z "$RUNTIME" || -z "$SDK" || -z "$RUNTIME_VERSION" ]]',
        ),
      );
      expect(
        linuxSh,
        contains(
          r'error: failed to parse runtime/sdk/runtime-version from $FLATPAK_MANIFEST',
        ),
      );
      expect(
        linuxSh,
        contains(
          r'flatpak install --user -y --noninteractive flathub "${RUNTIME}//${RUNTIME_VERSION}" "${SDK}//${RUNTIME_VERSION}"',
        ),
      );
      expect(linuxSh, contains(r'"$FLATPAK_MANIFEST"'));
      expect(
        linuxSh,
        contains(
          r'flatpak build-bundle --runtime-repo=https://dl.flathub.org/repo/flathub.flatpakrepo "$FLATPAK_REPO" "$FLATPAK_OUT" "$APP_ID"',
        ),
      );
    });

    test(
      'Windows Inno Setup and WiX v5 scripts support x64 + arm64 & register tallyisle://',
      () {
        final iss = File(
          'tool/packaging/windows/tallyisle.iss',
        ).readAsStringSync();
        expect(iss, contains('#ifndef MyArch'));
        expect(iss, contains('#define MyArch "x64"'));
        expect(iss, contains('#if MyArch == "arm64"'));
        expect(iss, contains('ArchitecturesAllowed=arm64'));
        expect(iss, contains('ArchitecturesInstallIn64BitMode=arm64'));
        expect(
          iss,
          contains(
            '#if FileExists(AddBackslash(CompilerPath) + "Languages\\ChineseSimplified.isl")',
          ),
        );
        expect(iss, contains('PrivilegesRequired=lowest'));
        expect(iss, contains('PrivilegesRequiredOverridesAllowed=dialog'));
        expect(iss, contains('#if Ver >= EncodeVer(6, 3, 0, 0)'));
        expect(iss, contains('ArchitecturesAllowed=x64compatible'));
        expect(iss, contains(r'windows\runner\resources\app_icon.ico'));
        expect(iss, contains(r'Software\Classes\tallyisle'));
        expect(iss, isNot(contains(r'Software\Classes\.tally')));
        expect(iss, isNot(contains('TallyIsle.Backup')));
        expect(iss, isNot(contains('ChangesAssociations=yes')));
        expect(
          iss,
          contains('OutputBaseFilename=TallyIsle-Windows-{#MyArch}-setup'),
        );

        final ps1 = File(
          'tool/packaging/windows/package_windows.ps1',
        ).readAsStringSync();
        expect(ps1, contains('[ValidateSet("", "x64", "arm64")]'));
        expect(ps1, contains(r'$env:PROCESSOR_ARCHITECTURE -eq "ARM64"'));
        expect(ps1, contains(r'build\windows\$Arch\runner\Release'));
        expect(ps1, contains('pubspec.yaml'));
        expect(ps1, contains(r'TallyIsle-Windows-$Arch-portable.zip'));
        expect(ps1, contains(r'TallyIsle-Windows-$Arch-setup.exe'));
        expect(ps1, contains(r'TallyIsle-Windows-$Arch.msi'));
        expect(ps1, contains(r'"/DMyArch=$Arch"'));
        expect(
          ps1,
          contains('dotnet tool update --global wix --version 5.0.2'),
        );
        expect(ps1, contains('http://wixtoolset.org/schemas/v4/wxs'));
        expect(
          ps1,
          contains('UpgradeCode="6D8A4E72-9F31-4C5B-8A10-2E7B9C4D5F61"'),
        );
        expect(ps1, contains('Scope="perUser"'));
        expect(ps1, contains('New-DeterministicGuid'));
        expect(ps1, contains('CompFile_'));
        expect(ps1, contains(r'Software\Classes\tallyisle'));
        expect(ps1, isNot(contains(r'Software\Classes\.tally')));
        expect(ps1, isNot(contains('TallyIsle.Backup')));
        expect(
          ps1,
          contains(
            'Component Id="ProtocolAndAssoc" Guid="A3B8F2C1-4D5E-4F6A-9B7C-8D9E0F1A2B3C"',
          ),
        );
        expect(
          ps1,
          contains(
            'Component Id="ApplicationShortcut" Guid="B4C9E3D2-5E6F-4A7B-8C9D-0E1F2A3B4C5D"',
          ),
        );
        expect(ps1, contains('AllowSameVersionUpgrades="yes"'));
        expect(ps1, contains('EmbedCab="yes"'));
        expect(ps1, contains('ARPPRODUCTICON'));
        expect(ps1, contains(r'wix build -arch $Arch'));

        final macSh = File(
          'tool/packaging/macos/package_macos.sh',
        ).readAsStringSync();
        expect(macSh, contains('macos/Runner/Release.entitlements'));
        expect(macSh, contains('codesign --force --entitlements'));
        expect(macSh, isNot(contains('--deep')));
      },
    );

    test(
      'all expected pure-English Release assets are wired in build.yml & build-ohos.yml',
      () {
        final buildYml = File('.github/workflows/build.yml').readAsStringSync();
        final ohosYml = File(
          '.github/workflows/build-ohos.yml',
        ).readAsStringSync();

        expect(
          RegExp(r'^[\x09\x0A\x0D\x20-\x7E]*$').hasMatch(buildYml),
          isTrue,
          reason: '.github/workflows/build.yml must be 100% pure ASCII',
        );

        expect(_expectedBuildYmlAssets.length, 23);
        expect(_expectedOhosYmlAssets.length, 3);

        for (final asset in _expectedBuildYmlAssets) {
          expect(
            buildYml,
            contains(asset),
            reason: 'Missing $asset in build.yml',
          );
          expect(
            RegExp(r'^[\x20-\x7E]+$').hasMatch(asset),
            isTrue,
            reason: 'Non-ASCII release asset filename: $asset',
          );
        }
        expect(buildYml, isNot(contains('-debug.apk')));
        expect(
          buildYml.replaceAll('app-release.apk', ''),
          isNot(contains('-release.apk')),
        );
        expect(buildYml, isNot(contains('--debug')));
        expect(
          buildYml,
          contains('List and verify all 22 platform release assets'),
        );
        expect(buildYml, contains('runner: windows-latest'));
        expect(buildYml, contains('runner: windows-11-arm'));
        expect(buildYml, contains('runner: ubuntu-latest'));
        expect(buildYml, contains('runner: ubuntu-24.04-arm'));
        expect(buildYml, contains("if: matrix.arch == 'x64'"));
        expect(buildYml, contains("if: matrix.arch == 'arm64'"));
        expect(
          buildYml,
          contains('package_windows.ps1 -Arch \${{ matrix.arch }}'),
        );
        expect(
          buildYml,
          contains('package_linux.sh --arch \${{ matrix.arch }}'),
        );
        expect(buildYml, contains('package_macos.sh'));
        expect(buildYml, contains('Verify Android APK ABI isolation'));
        expect(
          buildYml,
          contains('rpm flatpak flatpak-builder file desktop-file-utils'),
        );
        expect(
          buildYml,
          contains(
            'sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0 || true',
          ),
        );
        expect(buildYml, contains('Merge and upload SHA256SUMS.txt'));
        expect(
          buildYml,
          contains(
            r'gh release upload "${GITHUB_REF_NAME}" SHA256SUMS.txt --clobber',
          ),
        );
        expect(buildYml, contains('softprops/action-gh-release@v2'));
        expect(buildYml, contains('ANDROID_KEYSTORE_BASE64'));
        expect(
          buildYml,
          contains(
            "github.repository == 'tallyisle/tallyisle' && github.event_name != 'pull_request'",
          ),
        );
        expect(
          buildYml,
          contains(
            '21:6E:EE:81:15:50:F8:7E:E3:0B:C1:88:C4:34:49:B4:67:75:5B:0A:EB:4E:3C:F6:03:EE:B4:BF:7E:ED:64:C3',
          ),
        );
        expect(buildYml, contains('apksigner'));

        for (final asset in _expectedOhosYmlAssets) {
          expect(
            ohosYml,
            contains(asset),
            reason: 'Missing $asset in build-ohos.yml',
          );
          expect(
            RegExp(r'^[\x20-\x7E]+$').hasMatch(asset),
            isTrue,
            reason: 'Non-ASCII release asset filename: $asset',
          );
        }
        expect(ohosYml, contains('TallyIsle-HarmonyOS-*.hap'));
        expect(ohosYml, contains('x86_64-linux-ohos'));
        expect(ohosYml, contains('ohos-x64'));
        expect(ohosYml, contains('Verify HarmonyOS HAP ABI isolation'));
        expect(ohosYml, isNot(contains('TallyIsle-HarmonyOS-unsigned.hap')));
        expect(
          ohosYml,
          isNot(contains('TallyIsle-HarmonyOS-signed-debug.hap')),
        );
        expect(
          ohosYml,
          contains(
            'zip -j dist-ohos/TallyIsle-HarmonyOS-installer-kit.zip dist-ohos/TallyIsle-HarmonyOS-*.hap dist-ohos/install-hap-windows.bat dist-ohos/install-hap-unix.sh',
          ),
        );
        expect(ohosYml, contains('Merge and upload SHA256SUMS.txt'));
        expect(
          ohosYml,
          contains(
            r'gh release upload "${GITHUB_REF_NAME}" SHA256SUMS.txt --clobber',
          ),
        );
      },
    );

    test(
      'build.yml and build-ohos.yml Notify tallyisle-site Python validators accept 25 unsigned and 27 signed binaries while rejecting partial/rogue states (P2-5)',
      () {
        final whichPy = Process.runSync('python3', const <String>['--version']);
        if (whichPy.exitCode != 0) return;

        final tempDir = Directory.systemTemp.createTempSync(
          'tallyisle_ci_notify_test_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));

        const base25Binaries = <String>[
          'TallyIsle-Android-arm64.apk',
          'TallyIsle-Android-x64.apk',
          'TallyIsle-Windows-x64-setup.exe',
          'TallyIsle-Windows-x64.msi',
          'TallyIsle-Windows-x64-portable.zip',
          'TallyIsle-Windows-arm64-setup.exe',
          'TallyIsle-Windows-arm64.msi',
          'TallyIsle-Windows-arm64-portable.zip',
          'TallyIsle-Linux-x64.deb',
          'TallyIsle-Linux-x64.rpm',
          'TallyIsle-Linux-x64.AppImage',
          'TallyIsle-Linux-x64.flatpak',
          'TallyIsle-Linux-x64-portable.tar.gz',
          'TallyIsle-Linux-arm64.deb',
          'TallyIsle-Linux-arm64.rpm',
          'TallyIsle-Linux-arm64.AppImage',
          'TallyIsle-Linux-arm64.flatpak',
          'TallyIsle-Linux-arm64-portable.tar.gz',
          'TallyIsle-macOS.dmg',
          'TallyIsle-macOS.pkg',
          'TallyIsle-macOS-portable.zip',
          'TallyIsle-iOS-unsigned.ipa',
          'TallyIsle-HarmonyOS-arm64-unsigned.hap',
          'TallyIsle-HarmonyOS-x64-unsigned.hap',
          'TallyIsle-HarmonyOS-installer-kit.zip',
        ];
        const signedHaps = <String>[
          'TallyIsle-HarmonyOS-arm64-signed-debug.hap',
          'TallyIsle-HarmonyOS-x64-signed-debug.hap',
        ];

        String deindentBlock(String rawBlock) {
          final lines = rawBlock.split('\n');
          var minIndent = 999;
          for (final l in lines) {
            if (l.trim().isEmpty) continue;
            final indent = l.length - l.trimLeft().length;
            if (indent < minIndent) minIndent = indent;
          }
          return lines
              .map(
                (l) => l.trim().isEmpty
                    ? ''
                    : l.substring(minIndent.clamp(0, l.length)),
              )
              .join('\n');
        }

        for (final wfPath in const <String>[
          '.github/workflows/build.yml',
          '.github/workflows/build-ohos.yml',
        ]) {
          final wf = File(wfPath).readAsStringSync();
          final readyMatch = RegExp(
            r'READY_COUNT="\$\(python3 - "\$RELEASE_JSON_FILE" <<\x27PY\x27\n([\s\S]*?)\n\s*PY\n',
          ).firstMatch(wf);
          final sumsMatch = RegExp(
            r'SUMS_OK="\$\(python3 - "\$LIVE_SUMS_FILE" "\$READY_COUNT" <<\x27PY\x27\n([\s\S]*?)\n\s*PY\n',
          ).firstMatch(wf);
          expect(
            readyMatch,
            isNotNull,
            reason: 'Missing READY_COUNT in $wfPath',
          );
          expect(sumsMatch, isNotNull, reason: 'Missing SUMS_OK in $wfPath');

          final readyPy = File('${tempDir.path}/ready.py')
            ..writeAsStringSync(deindentBlock(readyMatch!.group(1)!));
          final sumsPy = File('${tempDir.path}/sums.py')
            ..writeAsStringSync(deindentBlock(sumsMatch!.group(1)!));

          String runReady(List<String> assetNames) {
            final jsonFile = File('${tempDir.path}/release.json')
              ..writeAsStringSync(
                jsonEncode(<String, Object?>{
                  'assets': <Map<String, Object?>>[
                    for (final name in assetNames)
                      <String, Object?>{
                        'name': name,
                        'size': 1024,
                        'state': 'uploaded',
                      },
                  ],
                }),
              );
            final res = Process.runSync('python3', <String>[
              readyPy.path,
              jsonFile.path,
            ]);
            expect(res.exitCode, 0, reason: '$wfPath ready.py: ${res.stderr}');
            return (res.stdout as String).trim();
          }

          String runSums(List<String> binaryNames, String expectedCount) {
            final sumsFile = File('${tempDir.path}/SHA256SUMS.txt')
              ..writeAsStringSync(
                [
                  for (var i = 0; i < binaryNames.length; i++)
                    '${(i + 1).toRadixString(16).padLeft(64, '0')}  ${binaryNames[i]}',
                ].join('\n'),
              );
            final res = Process.runSync('python3', <String>[
              sumsPy.path,
              sumsFile.path,
              expectedCount,
            ]);
            expect(res.exitCode, 0, reason: '$wfPath sums.py: ${res.stderr}');
            return (res.stdout as String).trim();
          }

          // 1. Standard 25 unsigned binaries + SHA256SUMS.txt
          expect(
            runReady(<String>[...base25Binaries, 'SHA256SUMS.txt']),
            '25',
            reason: wfPath,
          );
          expect(runSums(base25Binaries, '25'), 'true', reason: wfPath);

          // 2. Signed HarmonyOS 27 binaries + SHA256SUMS.txt
          final all27 = <String>[...base25Binaries, ...signedHaps];
          expect(
            runReady(<String>[...all27, 'SHA256SUMS.txt']),
            '27',
            reason: wfPath,
          );
          expect(runSums(all27, '27'), 'true', reason: wfPath);

          // 3. Half-uploaded signed HAPs (1 of 2 present) -> waits ('false')
          expect(
            runReady(<String>[
              ...base25Binaries,
              signedHaps.first,
              'SHA256SUMS.txt',
            ]),
            'false',
            reason: wfPath,
          );

          // 4. Signed release (expected 27) with stale 25-entry SHA256SUMS.txt -> 'false'
          expect(runSums(base25Binaries, '27'), 'false', reason: wfPath);

          // 5. Unexpected rogue file on release -> 'invalid'
          expect(
            runReady(<String>[
              ...base25Binaries,
              'SHA256SUMS.txt',
              'TallyIsle-Rogue.exe',
            ]),
            'invalid',
            reason: wfPath,
          );
        }
      },
    );

    test(
      'dynamic version parsing matches pubspec.yaml and builds real Linux x64 + arm64 .deb + .tar.gz end-to-end',
      () {
        final pubspec = File('pubspec.yaml').readAsStringSync();
        final match = RegExp(
          r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+)',
          multiLine: true,
        ).firstMatch(pubspec);
        expect(match, isNotNull);
        expect(match!.group(1), appVersionName);
        expect(int.parse(match.group(2)!), appBuildNumber);

        if (!Platform.isLinux) return;
        final whichDpkg = Process.runSync('which', const <String>['dpkg-deb']);
        if (whichDpkg.exitCode != 0) return;

        final tempRoot = Directory.systemTemp.createTempSync(
          'tallyisle_linux_pkg_test_',
        );
        addTearDown(() => tempRoot.deleteSync(recursive: true));

        final bundleDir = Directory('${tempRoot.path}/bundle')..createSync();
        final outDir = Directory('${tempRoot.path}/out')..createSync();

        final exe = File('${bundleDir.path}/tallyisle')
          ..writeAsStringSync('#!/bin/sh\necho TallyIsle\n');
        Process.runSync('chmod', <String>['+x', exe.path]);
        Directory('${bundleDir.path}/lib').createSync();
        File(
          '${bundleDir.path}/lib/libdummy.so',
        ).writeAsBytesSync(const <int>[0x7f, 0x45, 0x4c, 0x46]);
        Directory(
          '${bundleDir.path}/data/flutter_assets',
        ).createSync(recursive: true);
        File(
          '${bundleDir.path}/data/flutter_assets/placeholder.txt',
        ).writeAsStringSync('ok');

        for (final entry in const <({String arch, String debArch})>[
          (arch: 'x64', debArch: 'amd64'),
          (arch: 'arm64', debArch: 'arm64'),
        ]) {
          final pkgRes = Process.runSync('bash', <String>[
            'tool/packaging/linux/package_linux.sh',
            '--arch',
            entry.arch,
            '--bundle-dir',
            bundleDir.path,
            '--out-dir',
            outDir.path,
            '--formats',
            'tar.gz,deb',
          ]);
          expect(
            pkgRes.exitCode,
            0,
            reason:
                'package_linux.sh --arch ${entry.arch} failed:\nstdout: ${pkgRes.stdout}\nstderr: ${pkgRes.stderr}',
          );

          final tarFile = File(
            '${outDir.path}/TallyIsle-Linux-${entry.arch}-portable.tar.gz',
          );
          final debFile = File(
            '${outDir.path}/TallyIsle-Linux-${entry.arch}.deb',
          );
          expect(tarFile.existsSync(), isTrue);
          expect(tarFile.lengthSync(), greaterThan(0));
          expect(debFile.existsSync(), isTrue);
          expect(debFile.lengthSync(), greaterThan(0));

          final controlRes = Process.runSync('dpkg-deb', <String>[
            '-f',
            debFile.path,
            'Package',
            'Version',
            'Architecture',
            'Depends',
          ]);
          expect(controlRes.exitCode, 0);
          final controlText = controlRes.stdout as String;
          expect(controlText, contains('Package: tallyisle'));
          expect(
            controlText,
            contains('Version: $appVersionName-$appBuildNumber'),
          );
          expect(controlText, contains('Architecture: ${entry.debArch}'));
          expect(
            controlText,
            contains(
              'Depends: libgtk-3-0 | libgtk-3-0t64, libglib2.0-0 | libglib2.0-0t64, xdg-utils',
            ),
          );

          final contentsRes = Process.runSync('dpkg-deb', <String>[
            '-c',
            debFile.path,
          ]);
          expect(contentsRes.exitCode, 0);
          final contentsText = contentsRes.stdout as String;
          expect(contentsText, contains('./opt/tallyisle/tallyisle'));
          expect(contentsText, contains('./usr/bin/tallyisle'));
          expect(
            contentsText,
            contains('./usr/share/applications/com.tallyisle.app.desktop'),
          );
          expect(
            contentsText,
            contains('./usr/share/metainfo/com.tallyisle.app.metainfo.xml'),
          );
          expect(
            contentsText,
            isNot(
              contains('./usr/share/mime/packages/com.tallyisle.app.mime.xml'),
            ),
          );
          for (final size in const <int>[16, 32, 64, 128, 256, 512]) {
            expect(
              contentsText,
              contains(
                './usr/share/icons/hicolor/${size}x$size/apps/com.tallyisle.app.png',
              ),
            );
          }
        }
      },
    );
  });
}
