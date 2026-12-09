import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

// Prefetches and SHA-256-verifies prebuilt `package:sqlite3` native libraries
// into `.dart_tool/hooks_runner/shared/sqlite3/build/download-<hash8>/<lib>`
// before `flutter test` or `flutter build <target>` invokes hooks.
//
// IMPORTANT: Invoke directly via `dart tool/prefetch_sqlite3_hook.dart ...`
// (NOT `dart run tool/prefetch_sqlite3_hook.dart`), because `dart run` triggers
// `hooks_runner` (`sqlite3/hook/build.dart`) before running the target script.

const String defaultSqlite3RepoSlug = 'simolus3/sqlite3.dart';
final Uri defaultGitHubApiBaseUri = Uri.parse('https://api.github.com');
final Uri defaultReleaseDownloadBaseUri = Uri.parse(
  'https://github.com/simolus3/sqlite3.dart/releases/download',
);

const List<String> ciPresetTargetIds = <String>[
  'linux-x64',
  'linux-arm64',
  'android-arm64',
  'android-x64',
  'windows-x64',
  'windows-arm64',
  'macos-arm64',
  'macos-x64',
  'ios-arm64',
];

final class Sqlite3HookTarget {
  const Sqlite3HookTarget._({required this.os, required this.arch});

  final String os;
  final String arch;

  String get id => '$os-$arch';

  /// Exact asset filename uploaded to `simolus3/sqlite3.dart` GitHub Releases,
  /// matching `PrebuiltSqliteLibrary.sourceFilename` in
  /// `package:sqlite3/src/hook/assets.dart`.
  String get sourceFilename => switch (os) {
    'windows' => 'sqlite3.$arch.windows.dll',
    'macos' || 'ios' || 'ios_sim' => 'libsqlite3.$arch.$os.dylib',
    'linux' || 'android' => 'libsqlite3.$arch.$os.so',
    _ => throw StateError('Unsupported target OS: $os'),
  };

  /// Exact local filename inside `download-<hash8>/` under
  /// `BuildInput.outputDirectoryShared`, matching
  /// `OSLibraryNaming.libraryFileName('sqlite3', DynamicLoadingBundled())` in
  /// `package:code_assets`.
  String get bundledFileName => switch (os) {
    'windows' => 'sqlite3.dll',
    'macos' || 'ios' || 'ios_sim' => 'libsqlite3.dylib',
    'linux' || 'android' => 'libsqlite3.so',
    _ => throw StateError('Unsupported target OS: $os'),
  };

  static String downloadDirNameForHash(String sha256Hex) {
    if (sha256Hex.length < 8) {
      throw ArgumentError.value(sha256Hex, 'sha256Hex', 'Expected 64-char hex');
    }
    return 'download-${sha256Hex.substring(0, 8).toLowerCase()}';
  }

  static const Map<String, List<String>> supportedAbisByOs =
      <String, List<String>>{
        'linux': <String>['ia32', 'x64', 'riscv64', 'arm', 'arm64'],
        'windows': <String>['ia32', 'x64', 'arm64'],
        'macos': <String>['x64', 'arm64'],
        'ios': <String>['arm64'],
        'ios_sim': <String>['x64', 'arm64'],
        'android': <String>['ia32', 'x64', 'arm', 'arm64'],
      };

  static List<String> get allSupportedIds => <String>[
    for (final MapEntry<String, List<String>> entry
        in supportedAbisByOs.entries)
      for (final String abi in entry.value) '${entry.key}-$abi',
  ];

  static Sqlite3HookTarget parse(String raw) {
    final trimmed = raw.trim().toLowerCase();
    final dash = trimmed.lastIndexOf('-');
    if (dash <= 0 || dash == trimmed.length - 1) {
      throw ArgumentError(
        'Invalid sqlite3 hook target "$raw". '
        'Supported targets: ${allSupportedIds.join(', ')}',
      );
    }
    final os = trimmed.substring(0, dash);
    final arch = trimmed.substring(dash + 1);
    final abis = supportedAbisByOs[os];
    if (abis == null || !abis.contains(arch)) {
      throw ArgumentError(
        'Unsupported sqlite3 hook target "$raw". '
        'Supported targets: ${allSupportedIds.join(', ')}',
      );
    }
    return Sqlite3HookTarget._(os: os, arch: arch);
  }

  @override
  bool operator ==(Object other) =>
      other is Sqlite3HookTarget && other.os == os && other.arch == arch;

  @override
  int get hashCode => Object.hash(os, arch);

  @override
  String toString() => id;
}

final class Sqlite3ReleaseManifest {
  const Sqlite3ReleaseManifest({
    required this.releaseTag,
    required this.assetSha256ByName,
  });

  final String releaseTag;
  final Map<String, String> assetSha256ByName;

  String expectedHashFor(Sqlite3HookTarget target) {
    final hash = assetSha256ByName[target.sourceFilename];
    if (hash == null) {
      throw StateError(
        'No SHA-256 entry for ${target.sourceFilename} in sqlite3 '
        'asset_hashes.dart (releaseTag=$releaseTag).',
      );
    }
    return hash;
  }

  static final RegExp _releaseTagPattern = RegExp(
    r'''const\s+(?:String\??\s+)?releaseTag\s*=\s*['"]([^'"]+)['"]\s*;''',
  );
  static final RegExp _safeTagPattern = RegExp(r'^[A-Za-z0-9._+-]+$');
  static final RegExp _mapBlockPattern = RegExp(
    r'assetNameToSha256Hash\s*=\s*(?:<[^>]+>\s*)?\{([\s\S]*?)\};',
  );
  static final RegExp _entryPattern = RegExp(
    r'''['"]([^'"]+)['"]\s*:\s*['"]([0-9A-Fa-f]{64})['"]''',
  );

  static Sqlite3ReleaseManifest parseAssetHashesDart(String dartSource) {
    final tagMatch = _releaseTagPattern.firstMatch(dartSource);
    if (tagMatch == null) {
      throw StateError(
        'Failed to parse non-null releaseTag from sqlite3 asset_hashes.dart.',
      );
    }
    final releaseTag = tagMatch.group(1)!.trim();
    if (releaseTag.isEmpty || !_safeTagPattern.hasMatch(releaseTag)) {
      throw StateError(
        'Invalid releaseTag "$releaseTag" in sqlite3 asset_hashes.dart.',
      );
    }

    final blockMatch = _mapBlockPattern.firstMatch(dartSource);
    if (blockMatch == null) {
      throw StateError(
        'Failed to locate assetNameToSha256Hash map in sqlite3 asset_hashes.dart.',
      );
    }
    final hashes = <String, String>{};
    for (final match in _entryPattern.allMatches(blockMatch.group(1)!)) {
      hashes[match.group(1)!] = match.group(2)!.toLowerCase();
    }
    if (hashes.isEmpty) {
      throw StateError(
        'Parsed zero SHA-256 entries from sqlite3 asset_hashes.dart.',
      );
    }
    return Sqlite3ReleaseManifest(
      releaseTag: releaseTag,
      assetSha256ByName: Map<String, String>.unmodifiable(hashes),
    );
  }

  static Sqlite3ReleaseManifest loadFromProjectRoot(Directory projectRoot) {
    final rootUri = projectRoot.absolute.uri;
    final packageConfigFile = File.fromUri(
      rootUri.resolve('.dart_tool/package_config.json'),
    );
    if (!packageConfigFile.existsSync()) {
      throw StateError(
        'Missing ${packageConfigFile.path}; run `flutter pub get` first.',
      );
    }

    final Object? decoded = jsonDecode(packageConfigFile.readAsStringSync());
    if (decoded is! Map<String, Object?>) {
      throw StateError('Malformed JSON in ${packageConfigFile.path}.');
    }
    final packages = decoded['packages'];
    if (packages is! List<Object?>) {
      throw StateError('Missing "packages" list in ${packageConfigFile.path}.');
    }

    String? sqliteRootUriRaw;
    for (final entry in packages) {
      if (entry is Map<String, Object?> && entry['name'] == 'sqlite3') {
        sqliteRootUriRaw = entry['rootUri'] as String?;
        break;
      }
    }
    if (sqliteRootUriRaw == null || sqliteRootUriRaw.trim().isEmpty) {
      throw StateError(
        'Package "sqlite3" not found in ${packageConfigFile.path}.',
      );
    }

    final dartToolDirUri = Directory.fromUri(
      rootUri.resolve('.dart_tool/'),
    ).uri;
    final resolvedSqliteDir = Directory.fromUri(
      dartToolDirUri.resolveUri(Uri.parse(sqliteRootUriRaw)),
    );
    final assetHashesFile = File.fromUri(
      resolvedSqliteDir.uri.resolve('lib/src/hook/asset_hashes.dart'),
    );
    if (!assetHashesFile.existsSync()) {
      throw StateError(
        'Missing sqlite3 hook hashes at ${assetHashesFile.path}.',
      );
    }
    return parseAssetHashesDart(assetHashesFile.readAsStringSync());
  }
}

final class Sqlite3PrefetchResult {
  const Sqlite3PrefetchResult({
    required this.releaseTag,
    required this.filesByTarget,
    required this.cacheHits,
    required this.downloaded,
  });

  final String releaseTag;
  final Map<Sqlite3HookTarget, File> filesByTarget;
  final Set<Sqlite3HookTarget> cacheHits;
  final Set<Sqlite3HookTarget> downloaded;
}

final class Sqlite3CliOptions {
  const Sqlite3CliOptions({
    required this.targets,
    required this.projectRoot,
    this.apiBaseUri,
    this.releaseDownloadBaseUri,
    this.maxAttempts = 5,
    this.pruneUnlisted = false,
    this.showHelp = false,
  });

  final List<Sqlite3HookTarget> targets;
  final Directory projectRoot;
  final Uri? apiBaseUri;
  final Uri? releaseDownloadBaseUri;
  final int maxAttempts;
  final bool pruneUnlisted;
  final bool showHelp;

  static String get usage =>
      '''
Usage: dart tool/prefetch_sqlite3_hook.dart [options]

Options:
  --targets <t1,t2,...>         Target OS-ABI pairs (comma- or space-separated).
  --preset ci                   Prefetch all 9 CI targets (${ciPresetTargetIds.join(', ')}).
  --project-root <dir>          Flutter project root (defaults to current directory).
  --api-base-url <url>          Override GitHub REST API base URL.
  --download-base-url <url>     Override direct GitHub Release download base URL.
  --max-attempts <n>            Max download attempts per binary (default: 5).
  --prune-unlisted              Remove unrequested download-* dirs after prefetching.
  -h, --help                    Print this usage message.

Environment:
  GH_TOKEN / GITHUB_TOKEN       Optional GitHub token for authenticated REST API downloads.
''';

  static Sqlite3CliOptions parse(
    List<String> args, {
    Directory? defaultProjectRoot,
  }) {
    final targetTokens = <String>[];
    var projectRoot = defaultProjectRoot ?? Directory.current;
    Uri? apiBaseUri;
    Uri? downloadBaseUri;
    var maxAttempts = 5;
    var pruneUnlisted = false;
    var showHelp = false;

    void addRawTargets(String raw) {
      for (final part in raw.split(',')) {
        final trimmed = part.trim();
        if (trimmed.isNotEmpty) {
          targetTokens.add(trimmed);
        }
      }
    }

    for (var i = 0; i < args.length; i++) {
      final arg = args[i];
      if (arg == '-h' || arg == '--help') {
        showHelp = true;
      } else if (arg == '--targets' || arg == '--target') {
        if (i + 1 >= args.length || args[i + 1].startsWith('-')) {
          throw ArgumentError('$arg requires at least one target value.');
        }
        while (i + 1 < args.length && !args[i + 1].startsWith('-')) {
          i++;
          addRawTargets(args[i]);
        }
      } else if (arg.startsWith('--targets=')) {
        addRawTargets(arg.substring('--targets='.length));
      } else if (arg.startsWith('--target=')) {
        addRawTargets(arg.substring('--target='.length));
      } else if (arg == '--preset') {
        if (i + 1 >= args.length) {
          throw ArgumentError('--preset requires a value (e.g. "ci").');
        }
        i++;
        _applyPreset(args[i], targetTokens);
      } else if (arg.startsWith('--preset=')) {
        _applyPreset(arg.substring('--preset='.length), targetTokens);
      } else if (arg == '--project-root') {
        if (i + 1 >= args.length) {
          throw ArgumentError('--project-root requires a directory path.');
        }
        i++;
        projectRoot = Directory(args[i]);
      } else if (arg.startsWith('--project-root=')) {
        projectRoot = Directory(arg.substring('--project-root='.length));
      } else if (arg == '--api-base-url') {
        if (i + 1 >= args.length) {
          throw ArgumentError('--api-base-url requires a URL.');
        }
        i++;
        apiBaseUri = _parseHttpUri(args[i], '--api-base-url');
      } else if (arg.startsWith('--api-base-url=')) {
        apiBaseUri = _parseHttpUri(
          arg.substring('--api-base-url='.length),
          '--api-base-url',
        );
      } else if (arg == '--download-base-url') {
        if (i + 1 >= args.length) {
          throw ArgumentError('--download-base-url requires a URL.');
        }
        i++;
        downloadBaseUri = _parseHttpUri(args[i], '--download-base-url');
      } else if (arg.startsWith('--download-base-url=')) {
        downloadBaseUri = _parseHttpUri(
          arg.substring('--download-base-url='.length),
          '--download-base-url',
        );
      } else if (arg == '--max-attempts') {
        if (i + 1 >= args.length) {
          throw ArgumentError('--max-attempts requires a positive integer.');
        }
        i++;
        maxAttempts = _parsePositiveInt(args[i], '--max-attempts');
      } else if (arg.startsWith('--max-attempts=')) {
        maxAttempts = _parsePositiveInt(
          arg.substring('--max-attempts='.length),
          '--max-attempts',
        );
      } else if (arg == '--prune-unlisted') {
        pruneUnlisted = true;
      } else {
        throw ArgumentError('Unknown argument: "$arg".');
      }
    }

    if (showHelp) {
      return Sqlite3CliOptions(
        targets: const <Sqlite3HookTarget>[],
        projectRoot: projectRoot,
        apiBaseUri: apiBaseUri,
        releaseDownloadBaseUri: downloadBaseUri,
        maxAttempts: maxAttempts,
        pruneUnlisted: pruneUnlisted,
        showHelp: true,
      );
    }

    if (targetTokens.isEmpty) {
      throw ArgumentError(
        'No targets specified. Pass --targets <os-arch,...> or --preset ci.',
      );
    }

    final seen = <Sqlite3HookTarget>{};
    final targets = <Sqlite3HookTarget>[];
    for (final token in targetTokens) {
      final parsed = Sqlite3HookTarget.parse(token);
      if (seen.add(parsed)) {
        targets.add(parsed);
      }
    }

    return Sqlite3CliOptions(
      targets: List<Sqlite3HookTarget>.unmodifiable(targets),
      projectRoot: projectRoot,
      apiBaseUri: apiBaseUri,
      releaseDownloadBaseUri: downloadBaseUri,
      maxAttempts: maxAttempts,
      pruneUnlisted: pruneUnlisted,
    );
  }

  static void _applyPreset(String preset, List<String> outTokens) {
    if (preset.trim().toLowerCase() == 'ci') {
      outTokens.addAll(ciPresetTargetIds);
      return;
    }
    throw ArgumentError('Unknown --preset "$preset" (supported: ci).');
  }

  static int _parsePositiveInt(String raw, String flagName) {
    final parsed = int.tryParse(raw.trim());
    if (parsed == null || parsed < 1) {
      throw ArgumentError('$flagName must be a positive integer (got "$raw").');
    }
    return parsed;
  }

  static Uri _parseHttpUri(String raw, String flagName) {
    final trimmed = raw.trim();
    final parsed = Uri.tryParse(trimmed);
    final scheme = parsed?.scheme.toLowerCase();
    if (parsed == null ||
        (scheme != 'http' && scheme != 'https') ||
        parsed.host.isEmpty) {
      throw ArgumentError(
        '$flagName must be a valid http(s) URL (got "$raw").',
      );
    }
    return parsed;
  }
}

final class _SingleDigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

final class _HttpStatusFailure implements Exception {
  const _HttpStatusFailure({
    required this.uri,
    required this.statusCode,
    required this.retryable,
    required this.bodyPreview,
    this.retryAfterDelay,
    this.apiHardRejected = false,
    this.apiRateLimited = false,
  });

  final Uri uri;
  final int statusCode;
  final bool retryable;
  final String bodyPreview;
  final Duration? retryAfterDelay;
  final bool apiHardRejected;
  final bool apiRateLimited;

  @override
  String toString() {
    final detail = bodyPreview.isEmpty ? '' : ' ($bodyPreview)';
    return 'HTTP $statusCode from $uri$detail';
  }
}

Future<Sqlite3PrefetchResult> prefetchSqlite3Hook({
  required Directory projectRoot,
  required List<Sqlite3HookTarget> targets,
  String? authToken,
  String repoSlug = defaultSqlite3RepoSlug,
  Uri? apiBaseUri,
  Uri? releaseDownloadBaseUri,
  int maxAttempts = 5,
  bool pruneUnlisted = false,
  Duration staleTempAge = const Duration(minutes: 5),
  Duration initialBackoff = const Duration(seconds: 2),
  Duration maxRetryDelay = const Duration(seconds: 30),
  Duration requestTimeout = const Duration(seconds: 60),
  HttpClient Function()? httpClientFactory,
  Future<void> Function(Duration)? sleepFn,
  void Function(String)? logInfo,
  void Function(String)? logWarn,
}) async {
  if (targets.isEmpty) {
    throw ArgumentError('targets must not be empty.');
  }
  if (maxAttempts < 1) {
    throw ArgumentError.value(maxAttempts, 'maxAttempts', 'Must be >= 1.');
  }

  final void Function(String) info = logInfo ?? stdout.writeln;
  final void Function(String) warn = logWarn ?? stderr.writeln;
  final pause = sleepFn ?? Future<void>.delayed;
  final effectiveApiBase = apiBaseUri ?? defaultGitHubApiBaseUri;
  final effectiveDownloadBase =
      releaseDownloadBaseUri ?? defaultReleaseDownloadBaseUri;
  final normalizedToken = _normalizeToken(authToken);

  final manifest = Sqlite3ReleaseManifest.loadFromProjectRoot(projectRoot);
  final sharedBuildDir = Directory.fromUri(
    projectRoot.absolute.uri.resolve(
      '.dart_tool/hooks_runner/shared/sqlite3/build/',
    ),
  );

  // Verify destination (dirname, bundledFileName) pairs are unique and check
  // local cache before opening any network sockets.
  final destByTarget = <Sqlite3HookTarget, File>{};
  final expectedHashByTarget = <Sqlite3HookTarget, String>{};
  final seenDestPaths = <String, Sqlite3HookTarget>{};
  final retainedDirNames = <String>{};
  final cacheHits = <Sqlite3HookTarget>{};
  final missingTargets = <Sqlite3HookTarget>[];

  for (final target in targets) {
    final expectedHash = manifest.expectedHashFor(target);
    final dirName = Sqlite3HookTarget.downloadDirNameForHash(expectedHash);
    retainedDirNames.add(dirName);
    final targetDir = Directory.fromUri(
      sharedBuildDir.uri.resolve('$dirName/'),
    );
    final destFile = File.fromUri(
      targetDir.uri.resolve(target.bundledFileName),
    );

    final prevTarget = seenDestPaths[destFile.path];
    if (prevTarget != null && prevTarget != target) {
      throw StateError(
        'Destination path collision between $prevTarget and $target at '
        '${destFile.path}.',
      );
    }
    seenDestPaths[destFile.path] = target;
    destByTarget[target] = destFile;
    expectedHashByTarget[target] = expectedHash;

    _cleanupStaleTempFiles(
      targetDir,
      target.bundledFileName,
      staleTempAge: staleTempAge,
    );

    if (destFile.existsSync() && destFile.lengthSync() > 0) {
      final actualHash = await _sha256OfFile(destFile);
      if (actualHash == expectedHash) {
        cacheHits.add(target);
        info(
          '[sqlite3-prefetch] Cache hit ${target.id} '
          '(${manifest.releaseTag}, sha256=${expectedHash.substring(0, 8)}) '
          '-> ${destFile.path}',
        );
        continue;
      }
      warn(
        '[sqlite3-prefetch] Cached file hash mismatch for ${target.id} at '
        '${destFile.path} (got $actualHash, expected $expectedHash); '
        're-downloading.',
      );
    }
    missingTargets.add(target);
  }

  if (missingTargets.isEmpty) {
    if (pruneUnlisted) {
      _pruneUnlistedDownloadDirs(sharedBuildDir, retainedDirNames, info: info);
    }
    return Sqlite3PrefetchResult(
      releaseTag: manifest.releaseTag,
      filesByTarget: Map<Sqlite3HookTarget, File>.unmodifiable(destByTarget),
      cacheHits: Set<Sqlite3HookTarget>.unmodifiable(cacheHits),
      downloaded: const <Sqlite3HookTarget>{},
    );
  }

  final client = httpClientFactory != null
      ? httpClientFactory()
      : (HttpClient()
          ..findProxy = HttpClient.findProxyFromEnvironment
          ..connectionTimeout = const Duration(seconds: 20)
          ..idleTimeout = const Duration(seconds: 15));

  final downloaded = <Sqlite3HookTarget>{};
  final rng = Random();

  try {
    var assetApiUrls = const <String, Uri>{};
    if (normalizedToken != null) {
      assetApiUrls = await _fetchAuthenticatedReleaseAssetUrls(
        client: client,
        apiBaseUri: effectiveApiBase,
        repoSlug: repoSlug,
        releaseTag: manifest.releaseTag,
        token: normalizedToken,
        maxRetryDelay: maxRetryDelay,
        initialBackoff: initialBackoff,
        requestTimeout: requestTimeout,
        pause: pause,
        rng: rng,
        warn: warn,
      );
    }

    for (final target in missingTargets) {
      final destFile = destByTarget[target]!;
      final expectedHash = expectedHashByTarget[target]!;
      final apiAssetUri = normalizedToken != null
          ? assetApiUrls[target.sourceFilename]
          : null;
      final directAssetUri = _buildDirectDownloadUri(
        effectiveDownloadBase,
        manifest.releaseTag,
        target.sourceFilename,
      );

      await _downloadTargetWithRetries(
        client: client,
        target: target,
        releaseTag: manifest.releaseTag,
        destFile: destFile,
        expectedHash: expectedHash,
        apiAssetUri: apiAssetUri,
        directAssetUri: directAssetUri,
        token: normalizedToken,
        maxAttempts: maxAttempts,
        initialBackoff: initialBackoff,
        maxRetryDelay: maxRetryDelay,
        requestTimeout: requestTimeout,
        pause: pause,
        rng: rng,
        info: info,
        warn: warn,
      );
      downloaded.add(target);
    }
  } finally {
    client.close(force: false);
  }

  if (pruneUnlisted) {
    _pruneUnlistedDownloadDirs(sharedBuildDir, retainedDirNames, info: info);
  }

  return Sqlite3PrefetchResult(
    releaseTag: manifest.releaseTag,
    filesByTarget: Map<Sqlite3HookTarget, File>.unmodifiable(destByTarget),
    cacheHits: Set<Sqlite3HookTarget>.unmodifiable(cacheHits),
    downloaded: Set<Sqlite3HookTarget>.unmodifiable(downloaded),
  );
}

String? _normalizeToken(String? raw) {
  final trimmed = raw?.trim();
  if (trimmed == null || trimmed.isEmpty) {
    return null;
  }
  return trimmed;
}

void _cleanupStaleTempFiles(
  Directory targetDir,
  String bundledFileName, {
  required Duration staleTempAge,
}) {
  if (!targetDir.existsSync()) return;
  final prefix = '$bundledFileName.tmp.';
  final cutoff = DateTime.now().subtract(staleTempAge);
  for (final entity in targetDir.listSync(followLinks: false)) {
    if (entity is File) {
      final name = entity.uri.pathSegments.lastWhere(
        (s) => s.isNotEmpty,
        orElse: () => '',
      );
      if (name.startsWith(prefix)) {
        try {
          if (staleTempAge <= Duration.zero ||
              !entity.lastModifiedSync().isAfter(cutoff)) {
            entity.deleteSync();
          }
        } on FileSystemException {
          // Best-effort cleanup of stale temp files.
        }
      }
    }
  }
}

void _pruneUnlistedDownloadDirs(
  Directory sharedBuildDir,
  Set<String> retainedDirNames, {
  required void Function(String) info,
}) {
  if (!sharedBuildDir.existsSync()) return;
  for (final entity in sharedBuildDir.listSync(followLinks: false)) {
    if (entity is Directory) {
      final dirName = entity.uri.pathSegments.lastWhere(
        (s) => s.isNotEmpty,
        orElse: () => '',
      );
      if (dirName.startsWith('download-') &&
          !retainedDirNames.contains(dirName)) {
        try {
          entity.deleteSync(recursive: true);
          info('[sqlite3-prefetch] Pruned obsolete cache dir: ${entity.path}');
        } on FileSystemException {
          // Best-effort pruning of old cached download-* folders.
        }
      }
    }
  }
}

Future<String> _sha256OfFile(File file) async {
  final digest = await file.openRead().transform(sha256).first;
  return digest.toString().toLowerCase();
}

Uri _buildDirectDownloadUri(
  Uri downloadBaseUri,
  String releaseTag,
  String sourceFilename,
) {
  final baseText = downloadBaseUri.toString();
  final normalizedBase = baseText.endsWith('/')
      ? baseText.substring(0, baseText.length - 1)
      : baseText;
  return Uri.parse(
    '$normalizedBase/'
    '${Uri.encodeComponent(releaseTag)}/'
    '${Uri.encodeComponent(sourceFilename)}',
  );
}

Uri _buildApiEndpointUri(Uri apiBaseUri, String relativePath) {
  final baseText = apiBaseUri.toString();
  final normalizedBase = baseText.endsWith('/')
      ? baseText.substring(0, baseText.length - 1)
      : baseText;
  final normalizedRel = relativePath.startsWith('/')
      ? relativePath
      : '/$relativePath';
  return Uri.parse('$normalizedBase$normalizedRel');
}

bool _isSameOrigin(Uri a, Uri b) =>
    a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
    a.host.toLowerCase() == b.host.toLowerCase() &&
    a.port == b.port;

bool _isRedirectStatus(int statusCode) =>
    statusCode == HttpStatus.movedPermanently ||
    statusCode == HttpStatus.found ||
    statusCode == HttpStatus.seeOther ||
    statusCode == HttpStatus.temporaryRedirect ||
    statusCode == HttpStatus.permanentRedirect;

bool _isRateLimited403(HttpHeaders headers, {String bodyPreview = ''}) {
  final remaining = headers.value('x-ratelimit-remaining')?.trim();
  final retryAfter = headers.value('retry-after')?.trim();
  if (remaining == '0' || (retryAfter != null && retryAfter.isNotEmpty)) {
    return true;
  }
  if (bodyPreview.isNotEmpty) {
    final lower = bodyPreview.toLowerCase();
    if (lower.contains('rate limit') ||
        lower.contains('abuse detection') ||
        lower.contains('too many requests')) {
      return true;
    }
  }
  return false;
}

bool _isRetryableStatus(
  int statusCode,
  HttpHeaders headers, {
  String bodyPreview = '',
}) {
  if (statusCode == HttpStatus.tooManyRequests ||
      statusCode == HttpStatus.requestTimeout ||
      statusCode == HttpStatus.internalServerError ||
      statusCode == HttpStatus.badGateway ||
      statusCode == HttpStatus.serviceUnavailable ||
      statusCode == HttpStatus.gatewayTimeout) {
    return true;
  }
  if (statusCode == HttpStatus.forbidden &&
      _isRateLimited403(headers, bodyPreview: bodyPreview)) {
    return true;
  }
  return false;
}

Duration? _parseRetryDelayHeaders(
  HttpHeaders headers, {
  required Duration maxRetryDelay,
}) {
  final retryAfterRaw = headers.value('retry-after')?.trim();
  if (retryAfterRaw != null && retryAfterRaw.isNotEmpty) {
    final seconds = int.tryParse(retryAfterRaw);
    if (seconds != null && seconds >= 0) {
      final candidate = Duration(seconds: seconds);
      return candidate > maxRetryDelay ? maxRetryDelay : candidate;
    }
    try {
      final targetTime = HttpDate.parse(retryAfterRaw);
      final diff = targetTime.difference(DateTime.now().toUtc());
      if (!diff.isNegative) {
        return diff > maxRetryDelay ? maxRetryDelay : diff;
      }
    } on FormatException {
      // Ignore malformed Retry-After date and check x-ratelimit-reset.
    } on HttpException {
      // Ignore malformed Retry-After date and check x-ratelimit-reset.
    }
  }

  final resetRaw = headers.value('x-ratelimit-reset')?.trim();
  if (resetRaw != null && resetRaw.isNotEmpty) {
    final epochSeconds = int.tryParse(resetRaw);
    if (epochSeconds != null && epochSeconds > 0) {
      final resetAt = DateTime.fromMillisecondsSinceEpoch(
        epochSeconds * 1000,
        isUtc: true,
      );
      final diff = resetAt.difference(DateTime.now().toUtc());
      if (!diff.isNegative && diff <= maxRetryDelay) {
        return diff;
      }
    }
  }
  return null;
}

Duration _computeBackoff({
  required int attempt,
  required Duration initialBackoff,
  required Duration maxRetryDelay,
  required Random rng,
  Duration? retryAfterHint,
}) {
  if (retryAfterHint != null && retryAfterHint > Duration.zero) {
    return retryAfterHint > maxRetryDelay ? maxRetryDelay : retryAfterHint;
  }
  final multiplier = 1 << (attempt - 1).clamp(0, 6);
  final baseMs = initialBackoff.inMilliseconds * multiplier;
  final jitterMs = initialBackoff.inMilliseconds > 0
      ? rng.nextInt(max(1, initialBackoff.inMilliseconds ~/ 2))
      : 0;
  final candidate = Duration(milliseconds: baseMs + jitterMs);
  return candidate > maxRetryDelay ? maxRetryDelay : candidate;
}

Future<String> _drainPreview(
  HttpClientResponse response, {
  required Duration timeout,
  int maxBytes = 240,
}) async {
  final builder = BytesBuilder(copy: false);
  try {
    await for (final chunk in response.timeout(timeout)) {
      final remaining = maxBytes - builder.length;
      if (remaining > 0) {
        if (chunk.length <= remaining) {
          builder.add(chunk);
        } else {
          builder.add(chunk.sublist(0, remaining));
        }
      }
    }
  } on TimeoutException {
    // Return any preview bytes received before error-body stream stalled.
  }
  if (builder.isEmpty) return '';
  return utf8
      .decode(builder.takeBytes(), allowMalformed: true)
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

typedef _RedirectedResponse = ({
  HttpClientResponse response,
  Uri effectiveUri,
  bool stayedOnInitialOrigin,
});

/// Opens a `GET` request and follows up to [maxRedirects] HTTP redirects
/// manually so `Authorization` and `X-GitHub-Api-Version` headers are
/// monotonically stripped the moment any hop leaves [initialUri]'s origin
/// (never forwarded to presigned CDN/S3 hosts such as
/// `objects.githubusercontent.com`, and never re-attached if a cross-origin
/// hop redirects back).
Future<_RedirectedResponse> _getFollowingRedirects({
  required HttpClient client,
  required Uri initialUri,
  required String acceptHeader,
  required String userAgent,
  required Duration requestTimeout,
  String? bearerToken,
  int maxRedirects = 8,
}) async {
  var currentUri = initialUri;
  var stayedOnInitialOrigin = true;
  for (var hop = 0; hop <= maxRedirects; hop++) {
    stayedOnInitialOrigin =
        stayedOnInitialOrigin && _isSameOrigin(currentUri, initialUri);
    final request = await client.getUrl(currentUri).timeout(requestTimeout);
    request.followRedirects = false;
    request.headers.set(
      HttpHeaders.acceptHeader,
      stayedOnInitialOrigin ? acceptHeader : '*/*',
    );
    request.headers.set(HttpHeaders.userAgentHeader, userAgent);
    if (bearerToken != null && stayedOnInitialOrigin) {
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer $bearerToken',
      );
      request.headers.set('X-GitHub-Api-Version', '2022-11-28');
    }

    final response = await request.close().timeout(requestTimeout);
    if (!_isRedirectStatus(response.statusCode)) {
      return (
        response: response,
        effectiveUri: currentUri,
        stayedOnInitialOrigin: stayedOnInitialOrigin,
      );
    }

    final location = response.headers.value(HttpHeaders.locationHeader);
    await response.drain<void>().timeout(requestTimeout);
    if (location == null || location.trim().isEmpty) {
      throw HttpException(
        'Redirect HTTP ${response.statusCode} without Location header',
        uri: currentUri,
      );
    }

    final nextUri = currentUri.resolve(location.trim());
    final nextScheme = nextUri.scheme.toLowerCase();
    if ((nextScheme != 'https' && nextScheme != 'http') ||
        nextUri.host.isEmpty) {
      throw HttpException(
        'Refusing invalid redirect target: $nextUri',
        uri: currentUri,
      );
    }
    if (initialUri.scheme.toLowerCase() == 'https' && nextScheme != 'https') {
      throw HttpException(
        'Refusing insecure HTTPS -> ${nextUri.scheme} redirect',
        uri: currentUri,
      );
    }
    currentUri = nextUri;
  }

  throw HttpException(
    'Exceeded maximum redirects ($maxRedirects)',
    uri: initialUri,
  );
}

Future<Map<String, Uri>> _fetchAuthenticatedReleaseAssetUrls({
  required HttpClient client,
  required Uri apiBaseUri,
  required String repoSlug,
  required String releaseTag,
  required String token,
  required Duration initialBackoff,
  required Duration maxRetryDelay,
  required Duration requestTimeout,
  required Future<void> Function(Duration) pause,
  required Random rng,
  required void Function(String) warn,
}) async {
  final metadataUri = _buildApiEndpointUri(
    apiBaseUri,
    '/repos/$repoSlug/releases/tags/${Uri.encodeComponent(releaseTag)}',
  );
  const metadataAttempts = 3;
  for (var attempt = 1; attempt <= metadataAttempts; attempt++) {
    try {
      final redirected = await _getFollowingRedirects(
        client: client,
        initialUri: metadataUri,
        acceptHeader: 'application/vnd.github+json',
        userAgent: 'tallyisle-ci-sqlite3-prefetch/$releaseTag',
        bearerToken: token,
        requestTimeout: requestTimeout,
      );
      final response = redirected.response;

      if (response.statusCode == HttpStatus.ok) {
        final bodyBytes = await response
            .fold<BytesBuilder>(
              BytesBuilder(copy: false),
              (b, chunk) => b..add(chunk),
            )
            .timeout(requestTimeout);
        final Object? decoded = jsonDecode(
          utf8.decode(bodyBytes.takeBytes(), allowMalformed: true),
        );
        if (decoded is! Map<String, Object?>) {
          warn(
            '[sqlite3-prefetch] Unexpected non-object JSON from $metadataUri; '
            'falling back to direct release asset URLs.',
          );
          return const <String, Uri>{};
        }
        final assets = decoded['assets'];
        if (assets is! List<Object?>) {
          warn(
            '[sqlite3-prefetch] Missing "assets" array from $metadataUri; '
            'falling back to direct release asset URLs.',
          );
          return const <String, Uri>{};
        }
        final out = <String, Uri>{};
        for (final item in assets) {
          if (item is! Map<String, Object?>) continue;
          final name = item['name'];
          final id = item['id'];
          final url = item['url'];
          if (name is! String || name.isEmpty) continue;
          if (id is int) {
            out[name] = _buildApiEndpointUri(
              apiBaseUri,
              '/repos/$repoSlug/releases/assets/$id',
            );
          } else if (url is String && url.isNotEmpty) {
            final parsedUrl = Uri.tryParse(url);
            if (parsedUrl != null && _isSameOrigin(parsedUrl, apiBaseUri)) {
              out[name] = parsedUrl;
            }
          }
        }
        return out;
      }

      final retryHint = _parseRetryDelayHeaders(
        response.headers,
        maxRetryDelay: maxRetryDelay,
      );
      final preview = await _drainPreview(response, timeout: requestTimeout);
      final retryable = _isRetryableStatus(
        response.statusCode,
        response.headers,
        bodyPreview: preview,
      );
      if (!retryable || attempt == metadataAttempts) {
        warn(
          '[sqlite3-prefetch] GitHub API metadata lookup returned HTTP '
          '${response.statusCode}${preview.isEmpty ? '' : ' ($preview)'}; '
          'falling back to direct release asset URLs.',
        );
        return const <String, Uri>{};
      }

      final delay = _computeBackoff(
        attempt: attempt,
        initialBackoff: initialBackoff,
        maxRetryDelay: maxRetryDelay,
        rng: rng,
        retryAfterHint: retryHint,
      );
      warn(
        '[sqlite3-prefetch] GitHub API metadata HTTP ${response.statusCode} '
        '(attempt $attempt/$metadataAttempts); retrying in '
        '${delay.inMilliseconds}ms...',
      );
      await pause(delay);
    } on Object catch (error) {
      if (attempt == metadataAttempts) {
        warn(
          '[sqlite3-prefetch] GitHub API metadata lookup failed ($error); '
          'falling back to direct release asset URLs.',
        );
        return const <String, Uri>{};
      }
      final delay = _computeBackoff(
        attempt: attempt,
        initialBackoff: initialBackoff,
        maxRetryDelay: maxRetryDelay,
        rng: rng,
      );
      warn(
        '[sqlite3-prefetch] GitHub API metadata error on attempt '
        '$attempt/$metadataAttempts ($error); retrying in '
        '${delay.inMilliseconds}ms...',
      );
      await pause(delay);
    }
  }
  return const <String, Uri>{};
}

Future<void> _downloadTargetWithRetries({
  required HttpClient client,
  required Sqlite3HookTarget target,
  required String releaseTag,
  required File destFile,
  required String expectedHash,
  required Uri? apiAssetUri,
  required Uri directAssetUri,
  required String? token,
  required int maxAttempts,
  required Duration initialBackoff,
  required Duration maxRetryDelay,
  required Duration requestTimeout,
  required Future<void> Function(Duration) pause,
  required Random rng,
  required void Function(String) info,
  required void Function(String) warn,
}) async {
  var apiPermanentlyRejected = false;
  var fastFallbackAfterApiRateLimitUsed = false;
  var consecutiveApiFailures = 0;
  var useApi = apiAssetUri != null && token != null;
  Object? lastError;

  bool canUseApi() =>
      apiAssetUri != null && token != null && !apiPermanentlyRejected;

  for (var attempt = 1; attempt <= maxAttempts; attempt++) {
    if (useApi && !canUseApi()) {
      useApi = false;
    }
    final activeUri = (useApi && apiAssetUri != null)
        ? apiAssetUri
        : directAssetUri;
    final activeToken = useApi ? token : null;
    final usedApiThisAttempt = useApi && apiAssetUri != null;
    final channelLabel = usedApiThisAttempt
        ? 'authenticated GitHub API'
        : 'direct release';
    Duration? retryHint;

    try {
      await _downloadAndVerifyOnce(
        client: client,
        sourceUri: activeUri,
        bearerToken: activeToken,
        releaseTag: releaseTag,
        destFile: destFile,
        expectedHash: expectedHash,
        maxRetryDelay: maxRetryDelay,
        requestTimeout: requestTimeout,
      );
      info(
        '[sqlite3-prefetch] Downloaded ${target.id} via $channelLabel '
        '(${destFile.lengthSync()} bytes, sha256=${expectedHash.substring(0, 8)}) '
        '-> ${destFile.path}',
      );
      return;
    } on _HttpStatusFailure catch (failure) {
      lastError = failure;
      retryHint = failure.retryAfterDelay;

      if (usedApiThisAttempt && failure.apiHardRejected) {
        apiPermanentlyRejected = true;
        useApi = false;
        consecutiveApiFailures = 0;
        if (attempt < maxAttempts) {
          warn(
            '[sqlite3-prefetch] ${target.id}: $channelLabel returned HTTP '
            '${failure.statusCode}; switching permanently to direct release '
            'asset URL (attempt $attempt/$maxAttempts).',
          );
          continue;
        }
      }

      if (usedApiThisAttempt &&
          failure.apiRateLimited &&
          !fastFallbackAfterApiRateLimitUsed) {
        fastFallbackAfterApiRateLimitUsed = true;
        useApi = false;
        consecutiveApiFailures = 0;
        if (attempt < maxAttempts) {
          warn(
            '[sqlite3-prefetch] ${target.id}: $channelLabel rate-limited '
            '(HTTP ${failure.statusCode}); trying direct release asset URL '
            '(attempt $attempt/$maxAttempts).',
          );
          continue;
        }
      }

      if (!failure.retryable || attempt == maxAttempts) {
        break;
      }

      if (usedApiThisAttempt) {
        consecutiveApiFailures++;
        if (consecutiveApiFailures >= 2) {
          // Probe direct release channel for one attempt, but keep canUseApi()
          // eligible to switch back if direct release is throttled (e.g. 429).
          useApi = false;
          consecutiveApiFailures = 0;
        }
      } else if (canUseApi()) {
        useApi = true;
        consecutiveApiFailures = 0;
      }
    } on Object catch (error) {
      lastError = error;
      if (attempt == maxAttempts) {
        break;
      }
      if (usedApiThisAttempt) {
        consecutiveApiFailures++;
        if (consecutiveApiFailures >= 2) {
          useApi = false;
          consecutiveApiFailures = 0;
        }
      } else if (canUseApi()) {
        useApi = true;
        consecutiveApiFailures = 0;
      }
    }

    final delay = _computeBackoff(
      attempt: attempt,
      initialBackoff: initialBackoff,
      maxRetryDelay: maxRetryDelay,
      rng: rng,
      retryAfterHint: retryHint,
    );
    warn(
      '[sqlite3-prefetch] ${target.id} download attempt $attempt/$maxAttempts '
      'failed ($lastError); retrying in ${delay.inMilliseconds}ms...',
    );
    await pause(delay);
  }

  throw StateError(
    'Failed to prefetch sqlite3 native library for ${target.id} '
    '(${target.sourceFilename}, release $releaseTag) after '
    '$maxAttempts attempt(s): $lastError',
  );
}

Future<void> _downloadAndVerifyOnce({
  required HttpClient client,
  required Uri sourceUri,
  required String? bearerToken,
  required String releaseTag,
  required File destFile,
  required String expectedHash,
  required Duration maxRetryDelay,
  required Duration requestTimeout,
}) async {
  final redirected = await _getFollowingRedirects(
    client: client,
    initialUri: sourceUri,
    acceptHeader: 'application/octet-stream',
    userAgent: 'tallyisle-ci-sqlite3-prefetch/$releaseTag',
    bearerToken: bearerToken,
    requestTimeout: requestTimeout,
  );
  final response = redirected.response;

  if (response.statusCode != HttpStatus.ok) {
    final retryHint = _parseRetryDelayHeaders(
      response.headers,
      maxRetryDelay: maxRetryDelay,
    );
    final preview = await _drainPreview(response, timeout: requestTimeout);
    final rateLimited403 =
        response.statusCode == HttpStatus.forbidden &&
        _isRateLimited403(response.headers, bodyPreview: preview);
    final retryableStatus = _isRetryableStatus(
      response.statusCode,
      response.headers,
      bodyPreview: preview,
    );
    final fromApiOriginWithAuth =
        redirected.stayedOnInitialOrigin && bearerToken != null;
    final apiHardRejected =
        fromApiOriginWithAuth &&
        (response.statusCode == HttpStatus.unauthorized ||
            response.statusCode == HttpStatus.notFound ||
            (response.statusCode == HttpStatus.forbidden && !rateLimited403));
    final apiRateLimited =
        fromApiOriginWithAuth &&
        (response.statusCode == HttpStatus.tooManyRequests || rateLimited403);
    final crossOriginRedirectForbidden =
        !redirected.stayedOnInitialOrigin &&
        response.statusCode == HttpStatus.forbidden;
    throw _HttpStatusFailure(
      uri: redirected.effectiveUri,
      statusCode: response.statusCode,
      retryable:
          retryableStatus ||
          apiHardRejected ||
          apiRateLimited ||
          crossOriginRedirectForbidden,
      bodyPreview: preview,
      retryAfterDelay: retryHint,
      apiHardRejected: apiHardRejected,
      apiRateLimited: apiRateLimited,
    );
  }

  if (!destFile.parent.existsSync()) {
    destFile.parent.createSync(recursive: true);
  }

  final nonce = DateTime.now().microsecondsSinceEpoch;
  final tmpFile = File('${destFile.path}.tmp.$pid.$nonce');
  final fileSink = tmpFile.openWrite();
  final digestSink = _SingleDigestSink();
  final hasher = sha256.startChunkedConversion(digestSink);
  var closed = false;

  try {
    await for (final chunk in response.timeout(requestTimeout)) {
      fileSink.add(chunk);
      hasher.add(chunk);
    }
    hasher.close();
    await fileSink.flush();
    await fileSink.close();
    closed = true;

    final actualHash = digestSink.value?.toString().toLowerCase() ?? '';
    if (actualHash != expectedHash) {
      throw StateError(
        'SHA-256 mismatch for $sourceUri: got $actualHash, '
        'expected $expectedHash.',
      );
    }

    try {
      tmpFile.renameSync(destFile.path);
    } on FileSystemException {
      if (destFile.existsSync()) {
        destFile.deleteSync();
      }
      tmpFile.renameSync(destFile.path);
    }
  } on Object {
    if (!closed) {
      try {
        hasher.close();
      } on Object {
        // Ignore secondary close error.
      }
      try {
        await fileSink.close();
      } on Object {
        // Ignore secondary close error.
      }
    }
    if (tmpFile.existsSync()) {
      try {
        tmpFile.deleteSync();
      } on FileSystemException {
        // Best-effort temp file cleanup.
      }
    }
    rethrow;
  }
}

Future<int> runSqlite3PrefetchCli(
  List<String> args, {
  Map<String, String>? environment,
  Directory? defaultProjectRoot,
  void Function(String)? stdoutWriteln,
  void Function(String)? stderrWriteln,
}) async {
  final void Function(String) out = stdoutWriteln ?? stdout.writeln;
  final void Function(String) err = stderrWriteln ?? stderr.writeln;
  final env = environment ?? Platform.environment;

  final Sqlite3CliOptions options;
  try {
    options = Sqlite3CliOptions.parse(
      args,
      defaultProjectRoot: defaultProjectRoot,
    );
  } on ArgumentError catch (error) {
    err('error: ${error.message}');
    err(Sqlite3CliOptions.usage.trimRight());
    return 64;
  }

  if (options.showHelp) {
    out(Sqlite3CliOptions.usage.trimRight());
    return 0;
  }

  final token =
      _normalizeToken(env['GH_TOKEN']) ?? _normalizeToken(env['GITHUB_TOKEN']);

  try {
    await prefetchSqlite3Hook(
      projectRoot: options.projectRoot,
      targets: options.targets,
      authToken: token,
      apiBaseUri: options.apiBaseUri,
      releaseDownloadBaseUri: options.releaseDownloadBaseUri,
      maxAttempts: options.maxAttempts,
      pruneUnlisted: options.pruneUnlisted,
      logInfo: out,
      logWarn: err,
    );
    return 0;
  } on Object catch (error) {
    err('error: $error');
    return 1;
  }
}

Future<void> main(List<String> args) async {
  exitCode = await runSqlite3PrefetchCli(args);
}
