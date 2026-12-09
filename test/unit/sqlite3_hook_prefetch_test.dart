import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/prefetch_sqlite3_hook.dart';

String? _resolveDartCliExecutable() {
  final resolvedExe = Platform.resolvedExecutable;
  final resolvedName = File(
    resolvedExe,
  ).uri.pathSegments.lastWhere((s) => s.isNotEmpty, orElse: () => '');
  if (resolvedName == 'dart' || resolvedName == 'dart.exe') {
    return resolvedExe;
  }
  final exeSuffix = Platform.isWindows ? '.exe' : '';
  final batSuffix = Platform.isWindows ? '.bat' : '';
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  if (flutterRoot != null && flutterRoot.isNotEmpty) {
    final candidates = <String>[
      '$flutterRoot/bin/cache/dart-sdk/bin/dart$exeSuffix',
      '$flutterRoot/bin/dart$batSuffix',
      '$flutterRoot/bin/dart$exeSuffix',
    ];
    for (final path in candidates) {
      if (File(path).existsSync()) {
        return path;
      }
    }
  }
  final locator = Platform.isWindows ? 'where' : 'which';
  try {
    final res = Process.runSync(locator, const <String>['dart']);
    if (res.exitCode == 0) {
      final line = (res.stdout as String)
          .split(RegExp(r'\r?\n'))
          .map((s) => s.trim())
          .firstWhere((s) => s.isNotEmpty, orElse: () => '');
      if (line.isNotEmpty && File(line).existsSync()) {
        return line;
      }
    }
  } on ProcessException {
    // Locator utility missing on host; return null gracefully.
  }
  return null;
}

Sqlite3HookTarget? _detectCurrentHostTarget() {
  return switch (Abi.current()) {
    Abi.linuxX64 => Sqlite3HookTarget.parse('linux-x64'),
    Abi.linuxArm64 => Sqlite3HookTarget.parse('linux-arm64'),
    Abi.linuxIA32 => Sqlite3HookTarget.parse('linux-ia32'),
    Abi.linuxArm => Sqlite3HookTarget.parse('linux-arm'),
    Abi.linuxRiscv64 => Sqlite3HookTarget.parse('linux-riscv64'),
    Abi.macosX64 => Sqlite3HookTarget.parse('macos-x64'),
    Abi.macosArm64 => Sqlite3HookTarget.parse('macos-arm64'),
    Abi.windowsX64 => Sqlite3HookTarget.parse('windows-x64'),
    Abi.windowsArm64 => Sqlite3HookTarget.parse('windows-arm64'),
    Abi.windowsIA32 => Sqlite3HookTarget.parse('windows-ia32'),
    _ => null,
  };
}

Directory _createSyntheticWorkspace({
  required Directory parent,
  required String releaseTag,
  required Map<String, List<int>> payloadByAssetName,
  bool includePoisonHookPackage = false,
  String? poisonMarkerPath,
}) {
  final workspace = Directory.fromUri(
    parent.uri.resolve('workspace%20with%20spaces/'),
  )..createSync(recursive: true);
  final fakeSqlite = Directory.fromUri(parent.uri.resolve('fake_sqlite3/'))
    ..createSync(recursive: true);
  final hookDir = Directory.fromUri(fakeSqlite.uri.resolve('lib/src/hook/'))
    ..createSync(recursive: true);

  final entriesBuf = StringBuffer();
  for (final entry in payloadByAssetName.entries) {
    final digest = sha256.convert(entry.value).toString();
    entriesBuf.writeln("  '${entry.key}': '$digest',");
  }
  File.fromUri(hookDir.uri.resolve('asset_hashes.dart')).writeAsStringSync('''
const String? releaseTag = '$releaseTag';

const Map<String, String> assetNameToSha256Hash = {
$entriesBuf};
''');

  // Reuse real package_config entries (like package:crypto) while overriding
  // sqlite3 (and optionally adding a poison hook package).
  final realPkgCfg =
      jsonDecode(File('.dart_tool/package_config.json').readAsStringSync())
          as Map<String, Object?>;
  final realPackages = (realPkgCfg['packages']! as List<Object?>)
      .cast<Map<String, Object?>>();
  final realDartToolUri = Directory('.dart_tool').absolute.uri;

  final packages = <Map<String, Object?>>[];
  for (final pkg in realPackages) {
    final name = pkg['name'] as String?;
    if (name == 'sqlite3' || name == 'tallyisle') continue;
    final rawRoot = pkg['rootUri'] as String;
    final absRoot = realDartToolUri.resolveUri(Uri.parse(rawRoot)).toString();
    packages.add(<String, Object?>{...pkg, 'rootUri': absRoot});
  }
  packages.add(<String, Object?>{
    'name': 'sqlite3',
    'rootUri': fakeSqlite.absolute.uri.toString(),
    'packageUri': 'lib/',
    'languageVersion': '3.10',
  });

  if (includePoisonHookPackage && poisonMarkerPath != null) {
    final poisonPkg = Directory.fromUri(parent.uri.resolve('poison_hook_pkg/'))
      ..createSync(recursive: true);
    Directory.fromUri(poisonPkg.uri.resolve('lib/')).createSync();
    final poisonHookDir = Directory.fromUri(poisonPkg.uri.resolve('hook/'))
      ..createSync();
    File.fromUri(poisonPkg.uri.resolve('pubspec.yaml')).writeAsStringSync(
      'name: poison_hook_pkg\nenvironment:\n  sdk: ">=3.10.0 <4.0.0"\n',
    );
    final escapedMarker = jsonEncode(poisonMarkerPath);
    File.fromUri(poisonHookDir.uri.resolve('build.dart')).writeAsStringSync(
      "import 'dart:io';\n"
      'void main(List<String> args) {\n'
      '  File($escapedMarker).writeAsStringSync("triggered");\n'
      '  exit(99);\n'
      '}\n',
    );
    packages.add(<String, Object?>{
      'name': 'poison_hook_pkg',
      'rootUri': poisonPkg.absolute.uri.toString(),
      'packageUri': 'lib/',
      'languageVersion': '3.10',
    });
    File.fromUri(workspace.uri.resolve('pubspec.yaml')).writeAsStringSync(
      'name: synthetic_app\n'
      'environment:\n'
      '  sdk: ">=3.10.0 <4.0.0"\n'
      'dependencies:\n'
      '  poison_hook_pkg:\n'
      '    path: ../poison_hook_pkg\n',
    );
  }

  final dotDartTool = Directory.fromUri(workspace.uri.resolve('.dart_tool/'))
    ..createSync(recursive: true);
  File.fromUri(
    dotDartTool.uri.resolve('package_config.json'),
  ).writeAsStringSync(
    jsonEncode(<String, Object?>{'configVersion': 2, 'packages': packages}),
  );

  return workspace;
}

void main() {
  HttpOverrides? savedHttpOverrides;

  setUp(() {
    savedHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
  });

  tearDown(() {
    HttpOverrides.global = savedHttpOverrides;
  });

  group('sqlite3 build hook contract & prefetcher', () {
    test(
      'resolved pub-cache sqlite3 package matches expected hook directory & SHA-256 contract for all 17 targets',
      () {
        final manifest = Sqlite3ReleaseManifest.loadFromProjectRoot(
          Directory.current,
        );
        expect(manifest.releaseTag, startsWith('sqlite3-'));

        final seenSharedPaths = <String>{};
        for (final id in Sqlite3HookTarget.allSupportedIds) {
          final target = Sqlite3HookTarget.parse(id);
          final hash = manifest.expectedHashFor(target);
          expect(hash, matches(RegExp(r'^[0-9a-f]{64}$')));
          final dirName = Sqlite3HookTarget.downloadDirNameForHash(hash);
          expect(dirName, 'download-${hash.substring(0, 8)}');
          final relPath =
              '.dart_tool/hooks_runner/shared/sqlite3/build/$dirName/${target.bundledFileName}';
          expect(
            seenSharedPaths.add(relPath),
            isTrue,
            reason: 'Duplicate shared hook path: $relPath',
          );
        }

        for (final ciId in ciPresetTargetIds) {
          final target = Sqlite3HookTarget.parse(ciId);
          expect(manifest.expectedHashFor(target).length, 64);
        }

        // Cross-check upstream sqlite3 hook implementation in pub-cache so any
        // future sqlite3 upgrade that alters `download-<hash8>` or
        // `outputDirectoryShared` fails loudly in CI.
        final pkgCfg =
            jsonDecode(
                  File('.dart_tool/package_config.json').readAsStringSync(),
                )
                as Map<String, Object?>;
        final sqliteEntry = (pkgCfg['packages']! as List<Object?>)
            .cast<Map<String, Object?>>()
            .singleWhere((p) => p['name'] == 'sqlite3');
        final sqliteDir = Directory.fromUri(
          Directory('.dart_tool').absolute.uri.resolveUri(
            Uri.parse(sqliteEntry['rootUri']! as String),
          ),
        );
        final assetsDart = File.fromUri(
          sqliteDir.uri.resolve('lib/src/hook/assets.dart'),
        ).readAsStringSync();
        final descriptionDart = File.fromUri(
          sqliteDir.uri.resolve('lib/src/hook/compile/description.dart'),
        ).readAsStringSync();

        expect(
          assetsDart,
          contains("'download-\${contentSha256Hash.substring(0, 8)}'"),
        );
        expect(
          descriptionDart,
          contains('input.outputDirectoryShared.resolve(library.dirname)'),
        );
        expect(
          descriptionDart,
          contains('input.config.code.targetOS.libraryFileName('),
        );
      },
    );

    test(
      'local host cache hit verifies SHA-256 offline without instantiating HttpClient',
      () async {
        final hostTarget = _detectCurrentHostTarget();
        if (hostTarget == null) return;

        final manifest = Sqlite3ReleaseManifest.loadFromProjectRoot(
          Directory.current,
        );
        final expectedHash = manifest.expectedHashFor(hostTarget);
        final dirName = Sqlite3HookTarget.downloadDirNameForHash(expectedHash);
        final hostCachedFile = File(
          '.dart_tool/hooks_runner/shared/sqlite3/build/$dirName/${hostTarget.bundledFileName}',
        );
        if (!hostCachedFile.existsSync()) return;

        final result = await prefetchSqlite3Hook(
          projectRoot: Directory.current,
          targets: <Sqlite3HookTarget>[hostTarget],
          httpClientFactory: () => throw StateError(
            'HttpClient must not be created when all targets hit SHA-256 cache',
          ),
          logInfo: (_) {},
          logWarn: (_) {},
        );
        expect(result.cacheHits, contains(hostTarget));
        expect(result.downloaded, isEmpty);

        // End-to-end verification against the REAL upstream `sqlite3/hook/build.dart`
        // in pub-cache with outbound HTTP/HTTPS blocked via dead proxy: proves
        // our prefetched directory layout & filename hit `sqlite3`'s hook cache
        // with zero network requests.
        final dartExe = _resolveDartCliExecutable();
        if (dartExe == null) return;

        final tempDir = Directory.systemTemp.createTempSync(
          'tallyisle_real_sqlite_hook_e2e_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));

        final realPkgCfgFile = File('.dart_tool/package_config.json').absolute;
        final realPkgCfg =
            jsonDecode(realPkgCfgFile.readAsStringSync())
                as Map<String, Object?>;
        final sqliteEntry = (realPkgCfg['packages']! as List<Object?>)
            .cast<Map<String, Object?>>()
            .singleWhere((p) => p['name'] == 'sqlite3');
        final realSqliteDir = Directory.fromUri(
          Directory('.dart_tool').absolute.uri.resolveUri(
            Uri.parse(sqliteEntry['rootUri']! as String),
          ),
        );

        final e2eWorkspace = Directory.fromUri(tempDir.uri.resolve('e2e_app/'))
          ..createSync(recursive: true);
        final e2eDartTool = Directory.fromUri(
          e2eWorkspace.uri.resolve('.dart_tool/'),
        )..createSync(recursive: true);
        final normalizedPackages = <Map<String, Object?>>[
          for (final pkg
              in (realPkgCfg['packages']! as List<Object?>)
                  .cast<Map<String, Object?>>())
            if (pkg['name'] != 'tallyisle')
              <String, Object?>{
                ...pkg,
                'rootUri': Directory('.dart_tool').absolute.uri
                    .resolveUri(Uri.parse(pkg['rootUri']! as String))
                    .toString(),
              },
        ];
        final e2ePkgConfigFile =
            File.fromUri(e2eDartTool.uri.resolve('package_config.json'))
              ..writeAsStringSync(
                jsonEncode(<String, Object?>{
                  'configVersion': 2,
                  'packages': normalizedPackages,
                }),
              );

        final realBinaryBytes = hostCachedFile.readAsBytesSync();
        final localReleaseServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        localReleaseServer.listen((HttpRequest req) async {
          req.response.statusCode = HttpStatus.ok;
          req.response.add(realBinaryBytes);
          await req.response.close();
        });

        final prefetched = await prefetchSqlite3Hook(
          projectRoot: e2eWorkspace,
          targets: <Sqlite3HookTarget>[hostTarget],
          releaseDownloadBaseUri: Uri.parse(
            'http://127.0.0.1:${localReleaseServer.port}',
          ),
          logInfo: (_) {},
          logWarn: (_) {},
        );
        await localReleaseServer.close(force: true);
        final prefetchedFile = prefetched.filesByTarget[hostTarget]!;
        expect(prefetchedFile.existsSync(), isTrue);

        final hookWorkDir = Directory.fromUri(tempDir.uri.resolve('hook_work/'))
          ..createSync(recursive: true);
        final outDir = Directory.fromUri(hookWorkDir.uri.resolve('out/'))
          ..createSync(recursive: true);
        final sharedDir = Directory.fromUri(
          e2eWorkspace.uri.resolve(
            '.dart_tool/hooks_runner/shared/sqlite3/build/',
          ),
        );
        final outputJsonFile = File.fromUri(
          hookWorkDir.uri.resolve('output.json'),
        );
        final inputJsonFile =
            File.fromUri(
              hookWorkDir.uri.resolve('input.json'),
            )..writeAsStringSync(
              jsonEncode(<String, Object?>{
                'assets': const <String, Object?>{},
                'config': <String, Object?>{
                  'build_asset_types': const <String>['code_assets/code'],
                  'extensions': <String, Object?>{
                    'code_assets': <String, Object?>{
                      'link_mode_preference': 'dynamic',
                      'target_architecture': hostTarget.arch,
                      'target_os': hostTarget.os,
                      if (hostTarget.os == 'macos')
                        'macos': const <String, Object?>{'target_version': 13},
                    },
                  },
                  'linking_enabled': false,
                },
                'out_dir': outDir.path,
                'out_dir_shared': sharedDir.path,
                'out_file': outputJsonFile.path,
                'package_name': 'sqlite3',
                'package_root': realSqliteDir.path,
                'user_defines': const <String, Object?>{},
              }),
            );

        final realHookScript = File.fromUri(
          realSqliteDir.uri.resolve('hook/build.dart'),
        );
        final hookRes = await Process.run(
          dartExe,
          <String>[
            '--packages=${e2ePkgConfigFile.path}',
            realHookScript.path,
            '--config=${inputJsonFile.path}',
          ],
          environment: <String, String>{
            ...Platform.environment,
            // Force any attempted download inside sqlite3/hook/build.dart to
            // fail immediately (sqlite3 respects findProxyFromEnvironment).
            'HTTP_PROXY': 'http://127.0.0.1:1',
            'HTTPS_PROXY': 'http://127.0.0.1:1',
            'http_proxy': 'http://127.0.0.1:1',
            'https_proxy': 'http://127.0.0.1:1',
            'NO_PROXY': '',
            'no_proxy': '',
          },
        );
        expect(
          hookRes.exitCode,
          0,
          reason:
              'Real sqlite3/hook/build.dart failed against prefetched directory!\n'
              'stdout: ${hookRes.stdout}\nstderr: ${hookRes.stderr}',
        );
        expect(outputJsonFile.existsSync(), isTrue);
        final hookOutput =
            jsonDecode(outputJsonFile.readAsStringSync())
                as Map<String, Object?>;
        final assets = (hookOutput['assets']! as List<Object?>)
            .cast<Map<String, Object?>>();
        expect(assets, hasLength(1));
        final encoding = assets.single['encoding']! as Map<String, Object?>;
        expect(
          File(encoding['file']! as String).resolveSymbolicLinksSync(),
          prefetchedFile.resolveSymbolicLinksSync(),
        );
      },
    );

    test(
      'authenticated GitHub REST API download follows 302 redirect to storage host while stripping Authorization header and ignoring untrusted off-origin asset URLs',
      () async {
        final tempDir = Directory.systemTemp.createTempSync(
          'tallyisle_sqlite_prefetch_auth_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));

        final payloads = <String, List<int>>{
          'sqlite3.x64.windows.dll': utf8.encode('MZ-fake-win-x64-sqlite3'),
          'libsqlite3.arm64.macos.dylib': utf8.encode(
            'MACHO-fake-macos-arm64-sqlite3',
          ),
          'libsqlite3.arm64.android.so': utf8.encode(
            'ELF-fake-android-arm64-sqlite3',
          ),
          'libsqlite3.arm64.ios.dylib': utf8.encode(
            'MACHO-fake-ios-arm64-sqlite3',
          ),
        };
        final workspace = _createSyntheticWorkspace(
          parent: tempDir,
          releaseTag: 'sqlite3-3.7.1',
          payloadByAssetName: payloads,
        );

        final blobServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(() => blobServer.close(force: true));
        final apiServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(() => apiServer.close(force: true));

        var metadataCalls = 0;
        var apiAssetCalls = 0;
        var blobCalls = 0;

        blobServer.listen((HttpRequest req) async {
          blobCalls++;
          // Simulate objects.githubusercontent.com / S3 presigned URL rejecting
          // leaked Authorization or GitHub API headers.
          if (req.headers.value(HttpHeaders.authorizationHeader) != null ||
              req.headers.value('x-github-api-version') != null) {
            req.response.statusCode = HttpStatus.badRequest;
            req.response.write(
              'Only one auth mechanism allowed; Authorization header leaked!',
            );
            await req.response.close();
            return;
          }
          final name = req.uri.pathSegments.last;
          final bytes = payloads[name];
          if (bytes == null) {
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.ok;
          req.response.add(bytes);
          await req.response.close();
        });

        final assetNames = payloads.keys.toList();
        apiServer.listen((HttpRequest req) async {
          if (req.headers.value(HttpHeaders.authorizationHeader) !=
              'Bearer ghs_unit_test_token') {
            req.response.statusCode = HttpStatus.unauthorized;
            req.response.write('Missing or wrong Bearer token');
            await req.response.close();
            return;
          }
          if (req.uri.path ==
              '/repos/simolus3/sqlite3.dart/releases/tags/sqlite3-3.7.1') {
            metadataCalls++;
            expect(
              req.headers.value(HttpHeaders.acceptHeader),
              'application/vnd.github+json',
            );
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode(<String, Object?>{
                'tag_name': 'sqlite3-3.7.1',
                'assets': <Map<String, Object?>>[
                  for (var i = 0; i < assetNames.length; i++)
                    <String, Object?>{
                      'id': 1000 + i,
                      'name': assetNames[i],
                      // Intentionally point `url` to an untrusted external host
                      // to prove prefetcher binds strictly to apiBaseUri + id.
                      'url': 'https://evil.example.invalid/assets/${1000 + i}',
                    },
                  <String, Object?>{
                    'name': 'rogue-url-only.so',
                    'url': 'http://127.0.0.1:1/must-be-ignored',
                  },
                ],
              }),
            );
            await req.response.close();
            return;
          }
          final prefix = '/repos/simolus3/sqlite3.dart/releases/assets/';
          if (req.uri.path.startsWith(prefix)) {
            apiAssetCalls++;
            expect(
              req.headers.value(HttpHeaders.acceptHeader),
              'application/octet-stream',
            );
            final id = int.parse(req.uri.path.substring(prefix.length));
            final name = assetNames[id - 1000];
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              'http://127.0.0.1:${blobServer.port}/blob/$name?sig=presigned',
            );
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        final requestedTargets = <Sqlite3HookTarget>[
          Sqlite3HookTarget.parse('windows-x64'),
          Sqlite3HookTarget.parse('macos-arm64'),
          Sqlite3HookTarget.parse('android-arm64'),
          Sqlite3HookTarget.parse('ios-arm64'),
        ];

        final firstRun = await prefetchSqlite3Hook(
          projectRoot: workspace,
          targets: requestedTargets,
          authToken: 'ghs_unit_test_token',
          apiBaseUri: Uri.parse('http://127.0.0.1:${apiServer.port}'),
          releaseDownloadBaseUri: Uri.parse('http://127.0.0.1:1/unreachable'),
          logInfo: (_) {},
          logWarn: (_) {},
        );

        expect(metadataCalls, 1);
        expect(apiAssetCalls, 4);
        expect(blobCalls, 4);
        expect(firstRun.cacheHits, isEmpty);
        expect(firstRun.downloaded.length, 4);

        for (final target in requestedTargets) {
          final file = firstRun.filesByTarget[target]!;
          expect(file.existsSync(), isTrue);
          expect(file.readAsBytesSync(), payloads[target.sourceFilename]);
          expect(file.uri.pathSegments.last, target.bundledFileName);
          final expectedHash = sha256
              .convert(payloads[target.sourceFilename]!)
              .toString();
          expect(
            file.parent.uri.pathSegments.lastWhere((s) => s.isNotEmpty),
            'download-${expectedHash.substring(0, 8)}',
          );
        }

        // Second run must be a 100% offline cache hit with zero HTTP traffic.
        final secondRun = await prefetchSqlite3Hook(
          projectRoot: workspace,
          targets: requestedTargets,
          authToken: 'ghs_unit_test_token',
          httpClientFactory: () =>
              throw StateError('Unexpected HTTP call on warm cache'),
          logInfo: (_) {},
          logWarn: (_) {},
        );
        expect(secondRun.cacheHits.length, 4);
        expect(secondRun.downloaded, isEmpty);
        expect(metadataCalls, 1);
        expect(apiAssetCalls, 4);
        expect(blobCalls, 4);
      },
    );

    test(
      'recovers from HTTP 429 (Retry-After) & 503, heals corrupt cached binary, and cleans stale .tmp files',
      () async {
        final tempDir = Directory.systemTemp.createTempSync(
          'tallyisle_sqlite_prefetch_429_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));

        final linuxBytes = utf8.encode('ELF-valid-linux-x64-binary-payload');
        final expectedHash = sha256.convert(linuxBytes).toString();
        final workspace = _createSyntheticWorkspace(
          parent: tempDir,
          releaseTag: 'sqlite3-3.7.1',
          payloadByAssetName: <String, List<int>>{
            'libsqlite3.x64.linux.so': linuxBytes,
          },
        );

        // Pre-seed a corrupt target file, an old leftover .tmp file, an active
        // concurrent .tmp file, and an obsolete download-deadbeef dir from a
        // prior sqlite3 version restored via cache restore-keys.
        final sharedRoot = Directory.fromUri(
          workspace.uri.resolve(
            '.dart_tool/hooks_runner/shared/sqlite3/build/',
          ),
        )..createSync(recursive: true);
        final obsoleteDir = Directory.fromUri(
          sharedRoot.uri.resolve('download-deadbeef/'),
        )..createSync(recursive: true);
        File.fromUri(
          obsoleteDir.uri.resolve('libsqlite3.so'),
        ).writeAsStringSync('old-version');

        final targetDir = Directory.fromUri(
          sharedRoot.uri.resolve('download-${expectedHash.substring(0, 8)}/'),
        )..createSync(recursive: true);
        final corruptTarget = File.fromUri(
          targetDir.uri.resolve('libsqlite3.so'),
        )..writeAsStringSync('Too Many Requests');
        final staleTmp =
            File.fromUri(targetDir.uri.resolve('libsqlite3.so.tmp.99999.1'))
              ..writeAsStringSync('partial')
              ..setLastModifiedSync(
                DateTime.now().subtract(const Duration(minutes: 10)),
              );
        final freshConcurrentTmp = File.fromUri(
          targetDir.uri.resolve('libsqlite3.so.tmp.88888.2'),
        )..writeAsStringSync('in-flight');

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        var downloadAttempts = 0;
        server.listen((HttpRequest req) async {
          downloadAttempts++;
          if (downloadAttempts <= 2) {
            req.response.statusCode = HttpStatus.tooManyRequests;
            req.response.headers.set('retry-after', '1');
            req.response.write('429 Too Many Requests (shared runner IP)');
            await req.response.close();
            return;
          }
          if (downloadAttempts == 3) {
            req.response.statusCode = HttpStatus.serviceUnavailable;
            req.response.write('503 Backend unavailable');
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.ok;
          req.response.add(linuxBytes);
          await req.response.close();
        });

        final sleepDelays = <Duration>[];
        final result = await prefetchSqlite3Hook(
          projectRoot: workspace,
          targets: <Sqlite3HookTarget>[Sqlite3HookTarget.parse('linux-x64')],
          releaseDownloadBaseUri: Uri.parse(
            'http://127.0.0.1:${server.port}/releases/download',
          ),
          pruneUnlisted: true,
          initialBackoff: const Duration(milliseconds: 10),
          maxRetryDelay: const Duration(seconds: 2),
          sleepFn: (d) async => sleepDelays.add(d),
          logInfo: (_) {},
          logWarn: (_) {},
        );

        expect(downloadAttempts, 4);
        expect(sleepDelays.length, 3);
        expect(sleepDelays[0], const Duration(seconds: 1));
        expect(sleepDelays[1], const Duration(seconds: 1));
        expect(staleTmp.existsSync(), isFalse);
        expect(freshConcurrentTmp.existsSync(), isTrue);
        expect(obsoleteDir.existsSync(), isFalse);
        expect(targetDir.existsSync(), isTrue);
        expect(corruptTarget.readAsBytesSync(), linuxBytes);
        expect(
          result.downloaded,
          contains(Sqlite3HookTarget.parse('linux-x64')),
        );
      },
    );

    test(
      'falls back seamlessly from rejected/rate-limited GitHub API (403) to direct release download URL',
      () async {
        final tempDir = Directory.systemTemp.createTempSync(
          'tallyisle_sqlite_prefetch_fallback_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));

        final arm64Bytes = utf8.encode('ELF-linux-arm64-fallback-payload');
        final workspace = _createSyntheticWorkspace(
          parent: tempDir,
          releaseTag: 'sqlite3-3.7.1',
          payloadByAssetName: <String, List<int>>{
            'libsqlite3.arm64.linux.so': arm64Bytes,
          },
        );

        final apiServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(() => apiServer.close(force: true));
        final directServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(() => directServer.close(force: true));

        var apiAssetHits = 0;
        var directHits = 0;

        apiServer.listen((HttpRequest req) async {
          if (req.uri.path.endsWith('/releases/tags/sqlite3-3.7.1')) {
            req.response.statusCode = HttpStatus.ok;
            req.response.write(
              jsonEncode(<String, Object?>{
                'assets': <Map<String, Object?>>[
                  <String, Object?>{
                    'id': 42,
                    'name': 'libsqlite3.arm64.linux.so',
                  },
                ],
              }),
            );
            await req.response.close();
            return;
          }
          apiAssetHits++;
          req.response.statusCode = HttpStatus.forbidden;
          req.response.headers.set('x-ratelimit-remaining', '0');
          req.response.write('API rate limit exceeded');
          await req.response.close();
        });

        directServer.listen((HttpRequest req) async {
          directHits++;
          expect(req.headers.value(HttpHeaders.authorizationHeader), isNull);
          expect(
            req.uri.path,
            '/releases/download/sqlite3-3.7.1/libsqlite3.arm64.linux.so',
          );
          req.response.statusCode = HttpStatus.ok;
          req.response.add(arm64Bytes);
          await req.response.close();
        });

        final target = Sqlite3HookTarget.parse('linux-arm64');
        final result = await prefetchSqlite3Hook(
          projectRoot: workspace,
          targets: <Sqlite3HookTarget>[target],
          authToken: 'ghs_exhausted_token',
          apiBaseUri: Uri.parse('http://127.0.0.1:${apiServer.port}'),
          releaseDownloadBaseUri: Uri.parse(
            'http://127.0.0.1:${directServer.port}/releases/download',
          ),
          sleepFn: (_) async {},
          logInfo: (_) {},
          logWarn: (_) {},
        );

        expect(apiAssetHits, 1);
        expect(directHits, 1);
        expect(result.filesByTarget[target]!.readAsBytesSync(), arm64Bytes);
      },
    );

    test(
      'rejects tampered HTTP 200 payload on SHA-256 mismatch and leaves zero .tmp or partial target files',
      () async {
        final tempDir = Directory.systemTemp.createTempSync(
          'tallyisle_sqlite_prefetch_tamper_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));

        final expectedBytes = utf8.encode('authentic-binary-content');
        final expectedHash = sha256.convert(expectedBytes).toString();
        final workspace = _createSyntheticWorkspace(
          parent: tempDir,
          releaseTag: 'sqlite3-3.7.1',
          payloadByAssetName: <String, List<int>>{
            'sqlite3.arm64.windows.dll': expectedBytes,
          },
        );

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((HttpRequest req) async {
          req.response.statusCode = HttpStatus.ok;
          req.response.write('tampered-or-truncated-binary');
          await req.response.close();
        });

        await expectLater(
          () => prefetchSqlite3Hook(
            projectRoot: workspace,
            targets: <Sqlite3HookTarget>[
              Sqlite3HookTarget.parse('windows-arm64'),
            ],
            releaseDownloadBaseUri: Uri.parse(
              'http://127.0.0.1:${server.port}/download',
            ),
            maxAttempts: 2,
            sleepFn: (_) async {},
            logInfo: (_) {},
            logWarn: (_) {},
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('SHA-256 mismatch'),
            ),
          ),
        );

        final downloadDir = Directory.fromUri(
          workspace.uri.resolve(
            '.dart_tool/hooks_runner/shared/sqlite3/build/download-${expectedHash.substring(0, 8)}/',
          ),
        );
        if (downloadDir.existsSync()) {
          expect(
            downloadDir.listSync(),
            isEmpty,
            reason: 'No corrupt target or .tmp files may remain after failure',
          );
        }
      },
    );

    test(
      'CLI parser handles empty/invalid args, deduplication, PowerShell split tokens, and poison-hook subprocess isolation',
      () async {
        // Help returns 0.
        final helpOut = <String>[];
        expect(
          await runSqlite3PrefetchCli(
            const <String>['--help'],
            stdoutWriteln: helpOut.add,
            stderrWriteln: (_) {},
          ),
          0,
        );
        expect(helpOut.join('\n'), contains('--targets'));

        // Invalid CLI invocations return EX_USAGE (64).
        for (final badArgs in const <List<String>>[
          <String>[],
          <String>['--targets'],
          <String>['--targets', ' , '],
          <String>['--targets', 'ohos-arm64'],
          <String>['--preset', 'unknown'],
          <String>['--targets', 'linux-x64', '--max-attempts', '0'],
          <String>['--targets', 'linux-x64', '--api-base-url', 'ftp://bad'],
          <String>['--unknown-flag'],
        ]) {
          final code = await runSqlite3PrefetchCli(
            badArgs,
            stdoutWriteln: (_) {},
            stderrWriteln: (_) {},
          );
          expect(code, 64, reason: 'Expected exit 64 for args: $badArgs');
        }

        // PowerShell unquoted comma splitting (`--targets a b`) + deduplication.
        final parsed = Sqlite3CliOptions.parse(const <String>[
          '--targets',
          'windows-x64',
          'windows-arm64',
          'windows-x64,linux-x64',
        ]);
        expect(parsed.targets.map((t) => t.id).toList(), const <String>[
          'windows-x64',
          'windows-arm64',
          'linux-x64',
        ]);

        // Null releaseTag in asset_hashes.dart fails loudly.
        expect(
          () => Sqlite3ReleaseManifest.parseAssetHashesDart(
            'const String? releaseTag = null;\n'
            'const Map<String, String> assetNameToSha256Hash = {};\n',
          ),
          throwsStateError,
        );

        // Non-HTTP(S) redirect (e.g. Location: file:///etc/passwd) is rejected.
        final badRedirectTemp = Directory.systemTemp.createTempSync(
          'tallyisle_sqlite_bad_redir_',
        );
        addTearDown(() => badRedirectTemp.deleteSync(recursive: true));
        final badRedirectWorkspace = _createSyntheticWorkspace(
          parent: badRedirectTemp,
          releaseTag: 'sqlite3-3.7.1',
          payloadByAssetName: <String, List<int>>{
            'libsqlite3.x64.linux.so': utf8.encode('payload'),
          },
        );
        final badRedirectServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(() => badRedirectServer.close(force: true));
        badRedirectServer.listen((HttpRequest req) async {
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set(
            HttpHeaders.locationHeader,
            'file:///etc/passwd',
          );
          await req.response.close();
        });
        await expectLater(
          () => prefetchSqlite3Hook(
            projectRoot: badRedirectWorkspace,
            targets: <Sqlite3HookTarget>[Sqlite3HookTarget.parse('linux-x64')],
            releaseDownloadBaseUri: Uri.parse(
              'http://127.0.0.1:${badRedirectServer.port}',
            ),
            maxAttempts: 1,
            sleepFn: (_) async {},
            logInfo: (_) {},
            logWarn: (_) {},
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('Refusing invalid redirect target'),
            ),
          ),
        );

        // Subprocess invocation via `dart tool/prefetch_sqlite3_hook.dart` must
        // NOT trigger package build hooks (`hook/build.dart`).
        final dartExe = _resolveDartCliExecutable();
        if (dartExe == null) return;

        final tempDir = Directory.systemTemp.createTempSync(
          'tallyisle_sqlite_cli_subproc_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));

        final payload = utf8.encode('ELF-subprocess-verified-sqlite3');
        final markerFile = File.fromUri(
          tempDir.uri.resolve('POISON_HOOK_TRIGGERED'),
        );
        final workspace = _createSyntheticWorkspace(
          parent: tempDir,
          releaseTag: 'sqlite3-3.7.1',
          payloadByAssetName: <String, List<int>>{
            'libsqlite3.x64.linux.so': payload,
          },
          includePoisonHookPackage: true,
          poisonMarkerPath: markerFile.path,
        );

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((HttpRequest req) async {
          req.response.statusCode = HttpStatus.ok;
          req.response.add(payload);
          await req.response.close();
        });

        final scriptPath = File(
          'tool/prefetch_sqlite3_hook.dart',
        ).absolute.path;
        final proc = await Process.run(
          dartExe,
          <String>[
            scriptPath,
            '--project-root',
            workspace.path,
            '--targets',
            'linux-x64',
            '--download-base-url',
            'http://127.0.0.1:${server.port}',
          ],
          workingDirectory: workspace.path,
          environment: <String, String>{
            ...Platform.environment,
            'GH_TOKEN': '',
            'GITHUB_TOKEN': '',
          },
        );
        expect(
          proc.exitCode,
          0,
          reason: 'stdout: ${proc.stdout}\nstderr: ${proc.stderr}',
        );
        expect(
          markerFile.existsSync(),
          isFalse,
          reason:
              '`dart tool/prefetch_sqlite3_hook.dart` must never invoke hooks_runner!',
        );
        final expectedHash = sha256.convert(payload).toString();
        final outSo = File.fromUri(
          workspace.uri.resolve(
            '.dart_tool/hooks_runner/shared/sqlite3/build/download-${expectedHash.substring(0, 8)}/libsqlite3.so',
          ),
        );
        expect(outSo.existsSync(), isTrue);
        expect(outSo.readAsBytesSync(), payload);
      },
    );

    test(
      'enforces monotonic Authorization stripping across multi-hop redirects, recovers from secondary 403 rate limits & mid-stream socket resets, and switches back to GH_TOKEN API when direct CDN returns 429',
      () async {
        final tempDir = Directory.systemTemp.createTempSync(
          'tallyisle_sqlite_adversarial_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));

        final linuxBytes = utf8.encode(
          'ELF-adversarial-verified-linux-x64-sqlite3-payload',
        );
        final winBytes = utf8.encode(
          'MZ-adversarial-verified-win-x64-sqlite3-payload',
        );
        final workspace = _createSyntheticWorkspace(
          parent: tempDir,
          releaseTag: 'sqlite3-3.7.1',
          payloadByAssetName: <String, List<int>>{
            'libsqlite3.x64.linux.so': linuxBytes,
            'sqlite3.x64.windows.dll': winBytes,
          },
        );

        // Also verify relative `rootUri` without trailing slash in package_config.json.
        final pkgCfgFile = File.fromUri(
          workspace.uri.resolve('.dart_tool/package_config.json'),
        );
        final pkgJson =
            jsonDecode(pkgCfgFile.readAsStringSync()) as Map<String, Object?>;
        for (final entry
            in (pkgJson['packages']! as List<Object?>)
                .cast<Map<String, Object?>>()) {
          if (entry['name'] == 'sqlite3') {
            entry['rootUri'] = '../../fake_sqlite3';
          }
        }
        pkgCfgFile.writeAsStringSync(jsonEncode(pkgJson));
        expect(
          Sqlite3ReleaseManifest.loadFromProjectRoot(workspace).releaseTag,
          'sqlite3-3.7.1',
        );

        final apiServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(() => apiServer.close(force: true));
        final cdnServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(() => cdnServer.close(force: true));
        final directServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(() => directServer.close(force: true));

        var metadataHits = 0;
        var apiLinuxAssetHits = 0;
        var cdnLinuxHits = 0;
        var directLinuxHits = 0;
        var directWinHits = 0;

        apiServer.listen((HttpRequest req) async {
          if (req.uri.path ==
              '/repos/simolus3/sqlite3.dart/releases/tags/sqlite3-3.7.1') {
            metadataHits++;
            if (req.headers.value(HttpHeaders.authorizationHeader) !=
                'Bearer ghs_adversarial_token') {
              req.response.statusCode = HttpStatus.unauthorized;
              await req.response.close();
              return;
            }
            if (metadataHits == 1) {
              // Secondary rate limit 403 WITHOUT x-ratelimit-remaining: 0 or Retry-After.
              req.response.statusCode = HttpStatus.forbidden;
              req.response.headers.set('x-ratelimit-remaining', '942');
              req.response.write(
                '{"message":"You have exceeded a secondary rate limit. '
                'Please wait a few minutes before you try again."}',
              );
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.ok;
            req.response.write(
              jsonEncode(<String, Object?>{
                'assets': <Map<String, Object?>>[
                  <String, Object?>{
                    'id': 701,
                    'name': 'libsqlite3.x64.linux.so',
                  },
                  <String, Object?>{
                    'id': 702,
                    'name': 'sqlite3.x64.windows.dll',
                  },
                ],
              }),
            );
            await req.response.close();
            return;
          }

          // Multi-hop test for asset 702:
          // apiServer (/assets/702) -> 307 same-origin (/v2/assets/702)
          // -> 302 cross-origin cdnServer (/bounce-back)
          // -> 302 BACK to apiServer (/public-mirror/win.dll) where Authorization MUST remain stripped!
          if (req.uri.path ==
              '/repos/simolus3/sqlite3.dart/releases/assets/702') {
            if (req.headers.value(HttpHeaders.authorizationHeader) !=
                'Bearer ghs_adversarial_token') {
              req.response.statusCode = HttpStatus.unauthorized;
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.temporaryRedirect;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              '/v2/releases/assets/702',
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v2/releases/assets/702') {
            if (req.headers.value(HttpHeaders.authorizationHeader) !=
                'Bearer ghs_adversarial_token') {
              req.response.statusCode = HttpStatus.unauthorized;
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              'http://127.0.0.1:${cdnServer.port}/bounce-back-win',
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/public-mirror/win.dll') {
            if (req.headers.value(HttpHeaders.authorizationHeader) != null ||
                req.headers.value('x-github-api-version') != null) {
              req.response.statusCode = HttpStatus.badRequest;
              req.response.write(
                'Authorization re-attached after cross-origin redirect hop!',
              );
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.ok;
            req.response.add(winBytes);
            await req.response.close();
            return;
          }

          // Asset 701: redirects to cdnServer where transient failures occur.
          if (req.uri.path ==
              '/repos/simolus3/sqlite3.dart/releases/assets/701') {
            apiLinuxAssetHits++;
            if (req.headers.value(HttpHeaders.authorizationHeader) !=
                'Bearer ghs_adversarial_token') {
              req.response.statusCode = HttpStatus.unauthorized;
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              'http://127.0.0.1:${cdnServer.port}/cdn/linux.so',
            );
            await req.response.close();
            return;
          }

          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        cdnServer.listen((HttpRequest req) async {
          if (req.headers.value(HttpHeaders.authorizationHeader) != null ||
              req.headers.value('x-github-api-version') != null) {
            req.response.statusCode = HttpStatus.badRequest;
            await req.response.close();
            return;
          }
          if (req.uri.path == '/bounce-back-win') {
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              'http://127.0.0.1:${apiServer.port}/public-mirror/win.dll',
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/cdn/linux.so') {
            cdnLinuxHits++;
            if (cdnLinuxHits == 1) {
              // Mid-stream socket reset after partial HTTP 200 payload bytes.
              final socket = await req.response.detachSocket(
                writeHeaders: false,
              );
              socket.add(
                utf8.encode(
                  'HTTP/1.1 200 OK\r\n'
                  'Content-Length: ${linuxBytes.length * 4}\r\n'
                  'Connection: close\r\n\r\n',
                ),
              );
              socket.add(linuxBytes.sublist(0, 12));
              await socket.flush();
              socket.destroy();
              return;
            }
            if (cdnLinuxHits == 2) {
              // Transient CDN 403 (expired/glitchy edge node) — NOT an API token rejection!
              req.response.statusCode = HttpStatus.forbidden;
              req.response.write('CDN edge transient 403');
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.ok;
            req.response.add(linuxBytes);
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        directServer.listen((HttpRequest req) async {
          if (req.uri.path.endsWith('/libsqlite3.x64.linux.so')) {
            directLinuxHits++;
            // Anonymous direct GitHub release download is throttled with 429!
            req.response.statusCode = HttpStatus.tooManyRequests;
            req.response.write('429 Too Many Requests (anonymous IP limit)');
            await req.response.close();
            return;
          }
          if (req.uri.path.endsWith('/sqlite3.x64.windows.dll')) {
            directWinHits++;
            if (directWinHits == 1) {
              // Secondary rate limit 403 on anonymous direct download (no Retry-After, remaining > 0).
              req.response.statusCode = HttpStatus.forbidden;
              req.response.headers.set('x-ratelimit-remaining', '55');
              req.response.write(
                'You have exceeded a secondary rate limit. Please wait.',
              );
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.ok;
            req.response.add(winBytes);
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        final linuxTarget = Sqlite3HookTarget.parse('linux-x64');
        final winTarget = Sqlite3HookTarget.parse('windows-x64');

        final authResult = await prefetchSqlite3Hook(
          projectRoot: workspace,
          targets: <Sqlite3HookTarget>[linuxTarget, winTarget],
          authToken: 'ghs_adversarial_token',
          apiBaseUri: Uri.parse('http://127.0.0.1:${apiServer.port}'),
          releaseDownloadBaseUri: Uri.parse(
            'http://127.0.0.1:${directServer.port}/releases/download',
          ),
          maxAttempts: 5,
          initialBackoff: const Duration(milliseconds: 5),
          maxRetryDelay: const Duration(milliseconds: 20),
          sleepFn: (_) async {},
          logInfo: (_) {},
          logWarn: (_) {},
        );

        expect(
          metadataHits,
          2,
          reason: 'Metadata lookup must retry secondary rate-limit 403',
        );
        expect(apiLinuxAssetHits, 3);
        expect(cdnLinuxHits, 3);
        expect(directLinuxHits, 1);
        expect(
          authResult.filesByTarget[linuxTarget]!.readAsBytesSync(),
          linuxBytes,
        );
        expect(
          authResult.filesByTarget[winTarget]!.readAsBytesSync(),
          winBytes,
        );

        // Verify zero leftover .tmp files in linux target directory after mid-stream reset.
        final linuxDirEntries = authResult.filesByTarget[linuxTarget]!.parent
            .listSync();
        expect(linuxDirEntries, hasLength(1));

        // Now test anonymous direct download recovering from secondary rate-limit 403.
        authResult.filesByTarget[winTarget]!.deleteSync();
        final anonResult = await prefetchSqlite3Hook(
          projectRoot: workspace,
          targets: <Sqlite3HookTarget>[winTarget],
          releaseDownloadBaseUri: Uri.parse(
            'http://127.0.0.1:${directServer.port}/releases/download',
          ),
          maxAttempts: 3,
          initialBackoff: const Duration(milliseconds: 5),
          maxRetryDelay: const Duration(milliseconds: 20),
          sleepFn: (_) async {},
          logInfo: (_) {},
          logWarn: (_) {},
        );
        expect(directWinHits, 2);
        expect(
          anonResult.filesByTarget[winTarget]!.readAsBytesSync(),
          winBytes,
        );

        // Also verify a stalled HTTP 503 error-body tarpit is bounded by
        // requestTimeout during _drainPreview instead of hanging indefinitely.
        anonResult.filesByTarget[winTarget]!.deleteSync();
        final openTarpitSockets = <Socket>[];
        final tarpitServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(() async {
          for (final s in openTarpitSockets) {
            s.destroy();
          }
          await tarpitServer.close(force: true);
        });
        var tarpitHits = 0;
        tarpitServer.listen((HttpRequest req) async {
          tarpitHits++;
          if (tarpitHits == 1) {
            final socket = await req.response.detachSocket(writeHeaders: false);
            openTarpitSockets.add(socket);
            socket.add(
              utf8.encode(
                'HTTP/1.1 503 Service Unavailable\r\n'
                'Content-Length: 4096\r\n\r\n'
                'stalled-error-body-prefix',
              ),
            );
            await socket.flush();
            // Intentionally leave socket open without closing or sending remaining bytes!
            return;
          }
          req.response.statusCode = HttpStatus.ok;
          req.response.add(winBytes);
          await req.response.close();
        });

        final tarpitRecovered = await prefetchSqlite3Hook(
          projectRoot: workspace,
          targets: <Sqlite3HookTarget>[winTarget],
          releaseDownloadBaseUri: Uri.parse(
            'http://127.0.0.1:${tarpitServer.port}/releases/download',
          ),
          maxAttempts: 2,
          requestTimeout: const Duration(milliseconds: 80),
          initialBackoff: const Duration(milliseconds: 5),
          maxRetryDelay: const Duration(milliseconds: 20),
          sleepFn: (_) async {},
          logInfo: (_) {},
          logWarn: (_) {},
        );
        expect(tarpitHits, 2);
        expect(
          tarpitRecovered.filesByTarget[winTarget]!.readAsBytesSync(),
          winBytes,
        );
      },
    );

    test(
      'build.yml and build-ohos.yml wire actions/cache@v4 + authenticated `dart tool/prefetch_sqlite3_hook.dart` in every native test/build job',
      () {
        final scriptContent = File(
          'tool/prefetch_sqlite3_hook.dart',
        ).readAsStringSync();
        expect(
          RegExp(r'^[\x09\x0A\x0D\x20-\x7E]*$').hasMatch(scriptContent),
          isTrue,
          reason: 'tool/prefetch_sqlite3_hook.dart must be 100% pure ASCII',
        );

        final buildYml = File('.github/workflows/build.yml').readAsStringSync();
        final ohosYml = File(
          '.github/workflows/build-ohos.yml',
        ).readAsStringSync();

        for (final entry in <String, String>{
          '.github/workflows/build.yml': buildYml,
          '.github/workflows/build-ohos.yml': ohosYml,
        }.entries) {
          expect(
            entry.value,
            isNot(contains('dart run tool/prefetch_sqlite3_hook.dart')),
            reason:
                '${entry.key} must use `dart tool/prefetch_sqlite3_hook.dart` '
                '(never `dart run`, which triggers hooks_runner prematurely)',
          );
          expect(
            entry.value,
            contains('.dart_tool/hooks_runner/shared/sqlite3/build'),
            reason: '${entry.key} must cache sqlite3 shared hook build dir',
          );
        }

        expect(
          ohosYml,
          contains("hashFiles('tool/ohos/pubspec_ohos.lock')"),
          reason:
              'build-ohos.yml must key sqlite3 cache on tool/ohos/pubspec_ohos.lock',
        );

        // If Python + PyYAML are available on the runner, parse full YAML AST
        // and verify exact step ordering and env wiring in every job.
        String? pythonExe;
        for (final candidate in const <String>['python3', 'python']) {
          try {
            final check = Process.runSync(candidate, const <String>[
              '-c',
              'import yaml',
            ]);
            if (check.exitCode == 0) {
              pythonExe = candidate;
              break;
            }
          } on ProcessException {
            // Candidate python executable not installed on this host.
          }
        }
        if (pythonExe == null) return;

        final pyValidator = r'''
import json, pathlib, sys, yaml

expectations = {
    ".github/workflows/build.yml": (
        "hashFiles('pubspec.lock')",
        {
            "verify": ("linux-x64", "flutter test"),
            "build-android": ("android-arm64,android-x64", "flutter build apk"),
            "build-windows": ("windows-${{ matrix.arch }}", "flutter build windows"),
            "build-linux": ("linux-${{ matrix.arch }}", "flutter build linux"),
            "build-apple": ("macos-arm64,macos-x64,ios-arm64", "flutter build macos"),
        },
    ),
    ".github/workflows/build-ohos.yml": (
        "hashFiles('tool/ohos/pubspec_ohos.lock')",
        {
            "verify-ohos": ("linux-x64", "flutter test"),
            "build-hap": ("linux-arm64,linux-x64", "flutter build hap"),
        },
    ),
}

for wf_path, (expected_hash_expr, jobs_spec) in expectations.items():
    doc = yaml.safe_load(pathlib.Path(wf_path).read_text(encoding="utf-8"))
    assert isinstance(doc, dict) and "jobs" in doc, f"Malformed workflow: {wf_path}"
    jobs = doc["jobs"]
    for job_id, (expected_target, consumer_cmd) in jobs_spec.items():
        assert job_id in jobs, f"{wf_path} missing job {job_id}"
        steps = jobs[job_id]["steps"]
        pub_idx = cache_idx = prefetch_idx = consumer_idx = None
        for idx, step in enumerate(steps):
            run_cmd = step.get("run") or ""
            uses = step.get("uses") or ""
            with_cfg = step.get("with") or {}
            if "flutter pub get --enforce-lockfile" in run_cmd and pub_idx is None:
                pub_idx = idx
            if uses.startswith("actions/cache@v4") and with_cfg.get("path") == ".dart_tool/hooks_runner/shared/sqlite3/build":
                cache_idx = idx
                key = with_cfg.get("key") or ""
                assert "sqlite3-hooks-v1-" in key and expected_hash_expr in key, (
                    f"{wf_path}:{job_id} unexpected cache key: {key!r} (expected {expected_hash_expr!r})"
                )
            if "dart tool/prefetch_sqlite3_hook.dart" in run_cmd:
                prefetch_idx = idx
                assert "dart run " not in run_cmd, f"{wf_path}:{job_id} must not use dart run"
                assert "--prune-unlisted" in run_cmd, f"{wf_path}:{job_id} missing --prune-unlisted"
                assert expected_target in run_cmd, (
                    f"{wf_path}:{job_id} expected target {expected_target!r} in {run_cmd!r}"
                )
                env = step.get("env") or {}
                assert env.get("GH_TOKEN") == "${{ github.token }}", (
                    f"{wf_path}:{job_id} missing GH_TOKEN: ${{{{ github.token }}}}"
                )
            if consumer_cmd in run_cmd and consumer_idx is None:
                consumer_idx = idx

        assert pub_idx is not None, f"{wf_path}:{job_id} missing pub get"
        assert cache_idx is not None, f"{wf_path}:{job_id} missing sqlite3 actions/cache@v4"
        assert prefetch_idx is not None, f"{wf_path}:{job_id} missing sqlite3 prefetch step"
        assert consumer_idx is not None, f"{wf_path}:{job_id} missing {consumer_cmd}"
        assert pub_idx < cache_idx < prefetch_idx < consumer_idx, (
            f"{wf_path}:{job_id} bad step order: pub={pub_idx}, cache={cache_idx}, prefetch={prefetch_idx}, consumer={consumer_idx}"
        )

print("WORKFLOW_YAML_AST_OK")
''';
        final astRes = Process.runSync(pythonExe, <String>['-c', pyValidator]);
        expect(
          astRes.exitCode,
          0,
          reason: 'YAML AST validation failed:\n${astRes.stderr}',
        );
        expect((astRes.stdout as String).trim(), 'WORKFLOW_YAML_AST_OK');
      },
    );
  });
}
